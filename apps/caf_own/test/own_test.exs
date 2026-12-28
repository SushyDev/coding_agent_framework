defmodule CodingAgentFramework.OwnTest do
  # `Own` on real processes this test starts. The scopes are an injected cgroup reader: a
  # `cgroup.procs` file per scope under the test's directory, named by an injected
  # `control_group`. The test tagged `:systemd_user` runs a real scope instead.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Own, SystemdUser}

  @moduletag :linux_proc

  setup do
    dir = test_dir()
    {:ok, holder} = Holder.new(programs(), Path.join(dir, "holders"), timeout: scaled(5_000))
    File.mkdir_p!(holder.dir)
    on_exit(fn -> end_recorded(dir) end)
    %{dir: dir, holder: holder}
  end

  # A process that waits up to 90 s and records its pid, so the VM ends it if a test does not.
  # Its command line names the test's directory, and `zero` is its `$0`.
  defp start(dir, name, zero \\ nil) do
    File.mkdir_p!(Path.join(dir, "pids"))
    fifo = Path.join(dir, name <> ".fifo")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])
    wait = ~s(: > "#{dir}/pids/$$"; read -r -t #{stand_in_idle()} l <> "$1")
    words = Enum.map_join([wait, zero || fifo, fifo], " ", &"'#{&1}'")
    line = "#{program!(:bash)} -c #{words} </dev/null >/dev/null 2>&1 & echo $!"
    {out, 0} = System.cmd(program!(:sh), ["-c", line])
    pid = out |> String.trim() |> String.to_integer()
    {:ok, _} = await(fn -> if File.exists?("#{dir}/pids/#{pid}"), do: {:ok, pid}, else: :none end)
    pid
  end

  # Two scopes: the caller's, `app-fix`, holding `pids`, and `app-other`'s, holding `others`.
  defp own(%{dir: dir, holder: holder}, pids, others, opts \\ []) do
    cgroups = Path.join(dir, "cgroups")
    write_scope(cgroups, "/app.slice/fix.scope", pids)
    write_scope(cgroups, "/app.slice/other.scope", others)
    fix = Holder.unit(holder, "app-fix")
    other = Holder.unit(holder, "app-other")

    reader = fn
      ^fix -> {:ok, "/app.slice/fix.scope"}
      ^other -> {:ok, "/app.slice/other.scope"}
      _ -> {:refused, :no_scope}
    end

    {:ok, own} = Own.new(holder, [control_group: reader, cgroups: cgroups] ++ opts)
    own
  end

  defp write_scope(cgroups, path, pids) do
    dir = Path.join(cgroups, path)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "cgroup.procs"), Enum.map_join(pids, &"#{&1}\n"))
  end

  # The caller's program, as its hold records it.
  defp record(%{holder: holder}, name, pid),
    do: File.write!(Path.join(holder.dir, name <> ".pid"), "#{pid} Sat Nov 7 09:00:00 2026\n")

  test "a stray process in the caller's scope is stopped, and the answer says it is gone", ctx do
    claude = start(ctx.dir, "claude")
    stray = start(ctx.dir, "stray")
    record(ctx, "app-fix", claude)
    own = own(ctx, [claude, stray], [])

    assert {:ok, proof} = Own.prove(own, "app-fix", {:pid, stray})
    assert proof.cwd != nil and Enum.any?(proof.args, &(&1 =~ "stray.fifo"))

    assert Own.signal(own, proof, :term) ==
             {:ok, %{pid: stray, signal: :term, sent: true, gone: true}}

    assert not alive?(stray) or zombie?(stray)
    assert alive?(claude)
  end

  test "another agent's process is refused, and nothing is sent", ctx do
    claude = start(ctx.dir, "claude")
    theirs = start(ctx.dir, "theirs")
    record(ctx, "app-fix", claude)
    own = own(ctx, [claude], [theirs])

    assert Own.prove(own, "app-fix", {:pid, theirs}) == {:refused, :not_own}
    assert alive?(theirs)
  end

  test "the caller's own program and a framework shell in its scope are refused :self", ctx do
    claude = start(ctx.dir, "claude")
    hook = start(ctx.dir, "hook", "caf-waiter")
    record(ctx, "app-fix", claude)
    own = own(ctx, [claude, hook], [])

    assert Own.prove(own, "app-fix", {:pid, claude}) == {:refused, :self}
    assert Own.prove(own, "app-fix", {:pid, hook}) == {:refused, :self}
    assert alive?(claude) and alive?(hook)
  end

  test "a reused pid, the same pid with another start time, is refused with nothing sent", ctx do
    claude = start(ctx.dir, "claude")
    stray = start(ctx.dir, "stray")
    record(ctx, "app-fix", claude)
    own = own(ctx, [claude, stray], [])

    {:ok, proof} = Own.prove(own, "app-fix", {:pid, stray})
    assert Own.signal(own, %{proof | start: proof.start - 1}, :kill) == {:refused, :not_own}
    assert alive?(stray)
  end

  test "a process that left the scope after its proof is refused with nothing sent", ctx do
    claude = start(ctx.dir, "claude")
    stray = start(ctx.dir, "stray")
    record(ctx, "app-fix", claude)
    own = own(ctx, [claude, stray], [])

    {:ok, proof} = Own.prove(own, "app-fix", {:pid, stray})
    write_scope(own.cgroups, "/app.slice/fix.scope", [claude])
    assert Own.signal(own, proof, :term) == {:refused, :not_own}
    assert alive?(stray)
  end

  test "a run in a scope of its own is its agent's alone, as RunWeight.tla has it", ctx do
    claude = start(ctx.dir, "claude")
    mine = start(ctx.dir, "mine")
    theirs = start(ctx.dir, "theirs")
    record(ctx, "app-fix", claude)
    own = own(ctx, [claude], [])
    run = "/app.slice/#{Holder.run_unit(ctx.holder, "app-fix", "7")}.scope"
    write_scope(own.cgroups, run, [mine])

    # The name of the other agent starts with the caller's.
    other = "/app.slice/#{Holder.run_unit(ctx.holder, "app-fix-2", "8")}.scope"
    write_scope(own.cgroups, other, [theirs])

    assert Own.prove(own, "app-fix", {:pid, theirs}) == {:refused, :not_own}
    assert {:ok, %{cgroup: ^run} = proof} = Own.prove(own, "app-fix", {:pid, mine})

    # A process that went back to its agent's scope since the proof is not signaled.
    write_scope(own.cgroups, run, [])
    assert Own.signal(own, proof, :term) == {:refused, :not_own}

    write_scope(own.cgroups, run, [mine])
    assert {:ok, %{sent: true, gone: true}} = Own.signal(own, proof, :term)
    assert alive?(claude) and alive?(theirs)
  end

  test "no scope, no record, no process, and a bad signal are each refused by name", ctx do
    claude = start(ctx.dir, "claude")
    stray = start(ctx.dir, "stray")
    own = own(ctx, [claude, stray], [])

    assert Own.prove(own, "app-gone", {:pid, stray}) == {:refused, :no_scope}
    assert Own.prove(own, "app-fix", {:pid, stray}) == {:refused, :no_record}
    record(ctx, "app-fix", claude)
    assert Own.prove(own, "app-fix", {:pid, 1}) == {:refused, {:bad, :target}}
    {:ok, proof} = Own.prove(own, "app-fix", {:pid, stray})
    assert Own.signal(own, proof, :hup) == {:refused, {:bad, :signal}}
    assert alive?(stray)
  end

  defmodule Jobs do
    @moduledoc false
    def row(rows, id) do
      case Enum.find(rows, &(&1.id == id)) do
        nil -> {:refused, {:no_job, id}}
        row -> {:ok, row}
      end
    end

    def of_run(rows, run), do: Enum.filter(rows, &(&1[:run] == run))
    def cancel(_rows, _id), do: {:ok, :asked}
  end

  defmodule Follow do
    # The runs' rows, each cancel of one told to the test before it is answered.
    @moduledoc false
    def row({_test, rows, _answer}, id) do
      case Enum.find(rows, &(&1.id == id)) do
        nil -> {:refused, {:no_run, id}}
        row -> {:ok, row}
      end
    end

    def cancel({test, _rows, answer}, id, by) do
      send(test, {:kept, id, by})
      answer
    end
  end

  test "a run its row says the caller owns has its cancel kept there, its rerun's job too", ctx do
    # The rerun's job, run-t1-2, is not under its run's id in `Jobs`.
    jobs = [
      %{id: "run-t1", name: "app-other", starter: nil, owner: "app-fix"},
      %{id: "run-t1-2", name: "app-other", starter: nil, owner: "app-fix"}
    ]

    runs = [
      %{id: "run-t1", owner: "app-fix", agent: "typed", job: "run-t1-2"},
      %{id: "run-queued", owner: "app-fix", agent: "typed", job: nil},
      %{id: "run-old", owner: nil, agent: "app-fix", job: nil},
      %{id: "run-none", owner: "-", agent: "app-fix", job: nil},
      %{id: "run-unread", owner: "?", agent: "app-fix", job: nil}
    ]

    follow = {self(), runs, {:ok, :kept, %{}}}
    own = own(ctx, [], [], jobs: {Jobs, jobs}, runs: {Follow, follow})
    assert {:ok, proof} = Own.prove(own, "app-fix", {:run, "run-t1"})
    refute_received {:kept, _, _}

    assert Own.signal(own, proof, :term) ==
             {:ok,
              %{
                run: "run-t1",
                kept: true,
                ended: %{"run-t1" => {:ok, :asked}, "run-t1-2" => {:ok, :asked}}
              }}

    assert_received {:kept, "run-t1", :owner}
    assert {:ok, %{jobs: [], row: true}} = Own.prove(own, "app-fix", {:run, "run-queued"})

    # Neither the copy's name nor the typed agent proves an owner.
    assert Own.prove(own, "app-other", {:run, "run-t1"}) == {:refused, :not_own}
    assert Own.prove(own, "typed", {:run, "run-t1"}) == {:refused, :not_own}
    assert Own.prove(own, "app-fix", {:run, "run-old"}) == {:refused, :no_owner}
    assert Own.prove(own, "app-fix", {:run, "run-none"}) == {:refused, :no_owner}
    assert Own.prove(own, "app-fix", {:run, "run-unread"}) == {:unknown, :owner}

    # A cancel the row did not take is the answer, and no job is asked.
    own = %{own | runs: {Follow, {self(), runs, {:unknown, :busy}}}}
    assert Own.signal(own, proof, :term) == {:unknown, :busy}
  end

  test "a wrapper's owner is the agent whose scope holds it, while it is the process that asked",
       ctx do
    proc = Path.join(ctx.dir, "proc")
    unit = Holder.unit(ctx.holder, "app-fix")
    key = "4242 Thu Nov 19 01:00:00 2026"
    boot = DateTime.to_unix(~U[2026-11-19 00:00:00Z])
    # Started one hour after the boot, in ticks at 100 a second.
    line = "4242 (sh (x)) S 1 " <> String.duplicate("0 ", 17) <> "360000 0\n"
    File.mkdir_p!(Path.join(proc, "4242"))
    File.write!(Path.join(proc, "stat"), "cpu 1\nbtime #{boot}\n")
    File.write!(Path.join(proc, "4242/stat"), line)
    scope = fn path -> File.write!(Path.join(proc, "4242/cgroup"), "0::#{path}\n") end
    own = own(ctx, [], [], proc: proc)

    scope.("/user.slice/app.slice/#{unit}.scope")
    assert Own.owner(own, key) == {:ok, "app-fix"}
    scope.("/user.slice/app.slice/#{unit}.scope/inner")
    assert Own.owner(own, key) == {:ok, "app-fix"}

    # A run in a scope of its own (F-1004).
    scope.("/user.slice/app.slice/#{Holder.run_unit(ctx.holder, "app-fix", "7")}.scope")
    assert Own.owner(own, key) == {:ok, "app-fix"}

    # A pid used again: the scope is another process's than the one that asked.
    assert Own.owner(own, "4242 Thu Nov 19 00:30:00 2026") == {:unknown, :start}
    assert Own.owner(own, "4243 Thu Nov 19 01:00:00 2026") == {:refused, :no_owner}
    assert {:unknown, {:bad_key, _}} = Own.owner(own, "x")

    # Another instance's agent, and a process in no agent's scope.
    scope.("/user.slice/caf-000000000000-app-fix.scope")
    assert Own.owner(own, key) == {:refused, :no_owner}
    scope.("/user.slice/session-3.scope")
    assert Own.owner(own, key) == {:refused, :no_owner}
  end

  test "a run whose every job is the caller's is canceled through Jobs; another's is refused",
       ctx do
    rows = [
      %{id: "run-t1-1", run: "run-t1", name: "typed", starter: nil, owner: "app-fix"},
      %{id: "run-t1-2", run: "run-t1", name: "typed", starter: nil, owner: "app-fix"},
      %{id: "job-9", name: "+checkout", starter: "app-fix", owner: nil},
      %{id: "run-t2", name: "app-fix", starter: nil, owner: "app-other"},
      %{id: "run-t3", name: "app-fix", starter: nil, owner: nil}
    ]

    own = own(ctx, [], [], jobs: {Jobs, rows})

    assert {:ok, %{jobs: ["run-t1-1", "run-t1-2"]} = proof} =
             Own.prove(own, "app-fix", {:run, "run-t1"})

    assert Own.signal(own, proof, :kill) == {:refused, {:bad, :signal}}

    assert Own.signal(own, proof, :term) ==
             {:ok,
              %{run: "run-t1", ended: %{"run-t1-1" => {:ok, :asked}, "run-t1-2" => {:ok, :asked}}}}

    assert {:ok, %{jobs: ["job-9"]}} = Own.prove(own, "app-fix", {:run, "job-9"})
    assert Own.prove(own, "app-fix", {:run, "run-t2"}) == {:refused, :not_own}
    assert Own.prove(own, "app-fix", {:run, "run-t3"}) == {:refused, :no_owner}
    assert Own.prove(own, "app-fix", {:run, "run-none"}) == {:refused, {:no_run, "run-none"}}
  end

  @tag :systemd_user
  test "on a real user scope, its stray process is stopped and the scope's main is refused",
       ctx do
    {:ok, systemd} = SystemdUser.find()
    unit = Holder.unit(ctx.holder, "app-fix")
    claude_fifo = Path.join(ctx.dir, "claude.fifo")
    File.mkdir_p!(Path.join(ctx.dir, "pids"))
    {_, 0} = System.cmd(program!(:mkfifo), [claude_fifo])

    # The scope's main is the "claude", and it starts the stray, so both are in its group.
    script =
      ~s(: > "#{ctx.dir}/pids/$$"; #{program!(:bash)} -c 'read -r -t #{stand_in_idle()} l <> "$0"' "$0" & ) <>
        ~s(echo $! > "$0.child"; read -r -t #{stand_in_idle()} l <> "$0")

    args =
      ["--user", "--scope", "--collect", "--quiet", "--expand-environment=no", "--unit=" <> unit] ++
        [program!(:bash), "-c", script, claude_fifo]

    spawn(fn -> SystemdUser.run(systemd, systemd.run, args) end)
    on_exit(fn -> SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", unit <> ".scope"]) end)

    {:ok, child} =
      await(fn ->
        case File.read(claude_fifo <> ".child") do
          {:ok, text} when text != "" -> {:ok, text |> String.trim() |> String.to_integer()}
          _ -> :none
        end
      end)

    [claude] = for name <- File.ls!(Path.join(ctx.dir, "pids")), do: String.to_integer(name)
    record(ctx, "app-fix", claude)
    words = [program!(:env), "XDG_RUNTIME_DIR=" <> systemd.runtime, systemd.ctl]

    holder = %{
      ctx.holder
      | systemd_run: systemd.run,
        host: %{ctx.holder.host | scope: :systemd_user}
    }

    {:ok, own} = Own.new(holder, systemctl: words)

    # F-879: the scope a process of the agent is in names its owner, with its start by `ps`.
    env = [{"LC_ALL", "C"}, {"TZ", "UTC"}]
    {start, 0} = System.cmd(program!(:ps), ["-o", "lstart=", "-p", "#{child}"], env: env)
    assert Own.owner(own, "#{child} #{String.trim(start)}") == {:ok, "app-fix"}

    assert Own.prove(own, "app-fix", {:pid, claude}) == {:refused, :self}
    assert {:ok, proof} = Own.prove(own, "app-fix", {:pid, child})
    assert {:ok, %{sent: true, gone: true}} = Own.signal(own, proof, :term)
    assert Own.prove(own, "app-other", {:pid, claude}) == {:refused, :no_scope}
  end

  defp zombie?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, line} ->
        line |> String.split(")") |> List.last() |> String.trim() |> String.starts_with?("Z")

      _ ->
        false
    end
  end
end
