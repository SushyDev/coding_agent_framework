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
    {:ok, holder} = Holder.new(programs(), Path.join(dir, "holders"))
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

  test "a run whose every job is the caller's is canceled through Jobs; another's is refused",
       ctx do
    rows = [
      %{id: "run-t1-1", run: "run-t1", name: "app-fix", starter: nil},
      %{id: "run-t1-2", run: "run-t1", name: "app-fix", starter: nil},
      %{id: "job-9", name: "+checkout", starter: "app-fix"},
      %{id: "run-t2", name: "app-other", starter: nil}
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
      ~s(: > "#{ctx.dir}/pids/$$"; #{program!(:bash)} -c 'read -r -t 90 l <> "$0"' "$0" & ) <>
        ~s(echo $! > "$0.child"; read -r -t 90 l <> "$0")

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
