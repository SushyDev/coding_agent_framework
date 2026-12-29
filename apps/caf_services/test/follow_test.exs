defmodule CodingAgentFramework.Services.FollowTest do
  # A service that follows a branch (`model/tla/Follow.tla`), on a real git repository, tmux-free
  # dtach and this machine's copies. Each test is named for the property it checks. A merge is a
  # push to the test's bare `origin`; the worktree is a clone of it.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Copies, Grants, Services}

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  setup context do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    File.mkdir_p!(Path.join(dir, "pids"))
    bash = program!(:bash)
    cat = program!(:cat)

    origin = Path.join(dir, "origin.git")
    git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    dev = Path.join(dir, "dev")
    git!(dir, ["clone", "-q", origin, dev])
    git!(dev, ["checkout", "-q", "-b", "main"])
    first = merge(dev, "one")
    wt = Path.join(dir, "wt")
    git!(dir, ["clone", "-q", origin, wt])

    # The program says the commit it serves, the page its copy holds and what prepare built.
    # Started while the test's `stubborn` file is there, it ignores TERM.
    File.write!(Path.join(dir, "svc"), """
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    [ -e "#{dir}/stubborn" ] && trap '' TERM
    echo "serving $CAF_SERVICE_COMMIT $(#{cat} page.txt) built=$(#{cat} built.txt)"
    exec #{bash} -c 'read -r -t #{stand_in_idle()} l; exit 0' "$0"
    """)

    # Prepare builds from the page; a commit with a `fail` file breaks it; with the test's `hold`
    # file it waits until that file is gone.
    File.write!(Path.join(dir, "prep"), """
    : > "#{dir}/prepared-$CAF_SERVICE_COMMIT"
    #{shell_while_file("#{dir}/hold")}
    [ -e fail ] && { echo "build broke at $(#{cat} page.txt)"; exit 3; }
    #{cat} page.txt > built.txt
    """)

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"), programs: programs(), checkouts: %{"web" => "/src/web"}}
      )

    tree = [
      %{name: "web-main", project: "web", parent: nil},
      %{name: "web-a", project: "web", parent: "web-main"}
    ]

    test = self()
    acts_db = Path.join(dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "s1", host: "test", instance: "a"})

    opts = [
      dir: Path.join(dir, "services"),
      copies: copies,
      hosts: %{"test" => %{programs: programs(), dir: Path.join(dir, "ws")}},
      workstation: "test",
      grants: Grants.new(fn -> tree end),
      ended: fn _ -> false end,
      # The app's answer to a tell is the test's `tell` file, when there is one (F-732).
      tell: fn owner, text ->
        send(test, {:told, owner, text})
        told_answer(dir)
      end,
      follow_env: @git_env,
      # The poll runs in the settle, so a polled test settles at that interval too.
      follow_poll: context[:poll],
      interval: context[:poll],
      acts: acts
    ]

    %{
      dir: dir,
      dev: dev,
      wt: wt,
      bash: bash,
      first: first,
      acts: acts,
      services: start_supervised!({Services, opts})
    }
  end

  defp told_answer(dir) do
    case File.read(Path.join(dir, "tell")) do
      {:ok, "refused"} -> {:refused, {:unknown_agent, "web-a"}}
      _ -> :ok
    end
  end

  defp untold(c), do: Acts.rows(c.acts, actor: "services", act: "untold")

  defp git!(dir, args) do
    {out, 0} =
      System.cmd(program!(:git), ["-c", "user.name=t", "-c", "user.email=t@t" | args],
        cd: dir,
        env: @git_env,
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  # A merge to main: a commit of the page (and `fail` with `fail: true`), pushed to origin.
  defp merge(dev, page, fail \\ false) do
    File.write!(Path.join(dev, "page.txt"), page <> "\n")
    fail_file = Path.join(dev, "fail")
    if fail, do: File.write!(fail_file, ""), else: File.rm(fail_file)
    git!(dev, ["add", "-A"])
    git!(dev, ["commit", "-q", "-m", page])
    git!(dev, ["push", "-q", "origin", "main"])
    git!(dev, ["rev-parse", "HEAD"])
  end

  defp start(c) do
    Services.start(c.services, "web-a", "demo", [c.bash, Path.join(c.dir, "svc")],
      host: "test",
      project: "web",
      copy: "wt",
      worktree: c.wt,
      start_timeout: scaled(2_000),
      follow: "main",
      prepare: [c.bash, Path.join(c.dir, "prep")]
    )
  end

  defp log(c, text), do: read_when(Path.join([c.dir, "ws", "services", "demo.log"]), text)

  test "ServedForward: a merge moves the service to the branch's new head, prepared", c do
    assert {:ok, %{state: "running", served: first, slot: "a", pid: pid}} = start(c)
    assert first == c.first
    assert {:ok, _} = log(c, "serving #{first} one built=one")

    second = merge(c.dev, "two")

    assert {:ok, %{state: "running", served: ^second, slot: "b"} = row} =
             Services.follow(c.services, "demo")

    assert row.pid != pid
    assert_received {:told, "web-a", text}
    assert text == "Service demo now serves #{second}."
    assert {:ok, _} = log(c, "serving #{second} two built=two")
    refute alive?(pid)
    assert {:ok, :current} = Services.follow(c.services, "demo")

    assert %{served: ^second, claim: nil} =
             Enum.find(Services.list(c.services), &(&1.name == "demo"))

    assert {:ok, []} = untold(c)
  end

  # F-732: the app's refusal of a notice never reads as told.
  test "SwapTold: a notice the app does not deliver is an untold act on the service", c do
    assert {:ok, _} = start(c)
    File.write!(Path.join(c.dir, "tell"), "refused")
    second = merge(c.dev, "two")

    assert {:ok, %{state: "running", served: ^second}} = Services.follow(c.services, "demo")
    assert_received {:told, "web-a", "Service demo now serves " <> _}

    assert {:ok, [act]} = untold(c)
    assert %{target: "service:demo", outcome: "not_verified"} = act
    assert act.reason =~ "unknown_agent" and act.detail =~ "now serves #{second}"
  end

  # F-732: a swap whose end has no answer is told as such; the row stands as it was, and the
  # next follow takes the commit. Services' process is held still through the swap's first call.
  test "SwapTold: a swap with no answer tells the owner so, and the next follow swaps", c do
    assert {:ok, %{served: first, pid: pid}} = start(c)
    second = merge(c.dev, "two")
    File.write!(Path.join(c.dir, "hold"), "")
    services = c.services
    task = Task.async(fn -> Services.follow(services, "demo") end)
    assert {:ok, _} = read_when(Path.join(c.dir, "prepared-#{second}"), "")

    :ok = :sys.suspend(services)
    File.rm!(Path.join(c.dir, "hold"))
    assert_receive {:told, "web-a", text}, scaled(30_000)
    :ok = :sys.resume(services)

    assert text =~ "swap to #{second} answered {:unknown, {:services,"
    assert {:unknown, {:services, _}} = Task.await(task, scaled(30_000))

    assert %{state: "running", served: ^first, pid: ^pid, claim: nil} =
             Enum.find(Services.list(c.services), &(&1.name == "demo"))

    assert {:ok, %{served: ^second}} = Services.follow(c.services, "demo")
  end

  # F-732: the settle leaves a swap's `restarting` row to the follow that holds it (`Follow.tla`'s
  # `Settle`). It once ended the row under the swap, whose start then ran a program no one
  # owned, so the notice had no one to go to. The old program ignores TERM, so the swap's end
  # waits; the test ends it, holds the follow still, and settles.
  test "SwapTold: a settle during a swap's end leaves the row to its follow", c do
    File.write!(Path.join(c.dir, "stubborn"), "")
    assert {:ok, %{pid: pid}} = start(c)
    # The start answers once the wrapper ran, before the program reads `stubborn`. Its first
    # line comes after its trap, so only then may the file go (F-846, seen on a loaded host).
    assert {:ok, _} = log(c, "serving #{c.first}")
    File.rm!(Path.join(c.dir, "stubborn"))
    second = merge(c.dev, "two")
    services = c.services
    task = Task.async(fn -> Services.follow(services, "demo", timeout: scaled(60_000)) end)
    demo = fn -> {:ok, Enum.find(Services.list(services), &(&1.name == "demo"))} end
    assert {:ok, _} = await(demo, &match?(%{state: "restarting"}, &1), scaled(30_000))

    true = :erlang.suspend_process(task.pid)
    {_, 0} = System.cmd(program!(:kill), ["-KILL", "#{pid}"])
    :ok = Services.cue(services, %{topic: "test"})
    assert {:ok, %{state: "restarting", owner: "web-a", served: ^second}} = demo.()
    true = :erlang.resume_process(task.pid)

    assert {:ok, %{state: "running", served: ^second, owner: "web-a"}} =
             Task.await(task, scaled(30_000))

    assert_received {:told, "web-a", "Service demo now serves " <> _}
  end

  test "FailKeepsServed: a failed prepare keeps the old commit served and tells the owner", c do
    assert {:ok, %{served: first, pid: pid}} = start(c)
    broken = merge(c.dev, "three", true)

    assert {:refused, {:prepare, ^broken, {:exit, 3, tail}}} = Services.follow(c.services, "demo")
    assert tail =~ "build broke at three"
    assert_received {:told, "web-a", text}
    assert text =~ "still serves #{first}" and text =~ broken and text =~ "build broke"

    assert %{state: "running", served: ^first, pid: ^pid, failed: ^broken} =
             Enum.find(Services.list(c.services), &(&1.name == "demo"))

    assert alive?(pid)
    # A failed commit is not tried again; a newer head is.
    assert {:ok, :current} = Services.follow(c.services, "demo")
    fixed = merge(c.dev, "four")
    assert {:ok, %{served: ^fixed}} = Services.follow(c.services, "demo")
    assert {:ok, _} = log(c, "serving #{fixed} four built=four")
  end

  # F-732: a follow the poll woke has no caller, so its refusal is an act on the service.
  @tag poll: 200
  test "a polled follow's refusal is a follow act on the service", c do
    assert {:ok, %{served: first}} = start(c)
    broken = merge(c.dev, "three", true)
    assert_receive {:told, "web-a", text}, scaled(30_000)
    assert text =~ "still serves #{first}" and text =~ broken

    {:ok, [act]} =
      await(fn -> Acts.rows(c.acts, act: "follow") end, &match?([_], &1), scaled(30_000))

    assert %{actor: "services", target: "service:demo", outcome: "failed"} = act
    assert act.reason =~ "prepare" and act.reason =~ broken
  end

  test "OneFollow: a second follow is refused while one runs", c do
    assert {:ok, %{served: first}} = start(c)
    second = merge(c.dev, "two")
    File.write!(Path.join(c.dir, "hold"), "")
    services = c.services
    task = Task.async(fn -> Services.follow(services, "demo") end)
    assert {:ok, _} = read_when(Path.join(c.dir, "prepared-#{second}"), "")

    assert {:refused, {:following, _}} = Services.follow(c.services, "demo")
    assert %{served: ^first} = Enum.find(Services.list(c.services), &(&1.name == "demo"))
    File.rm!(Path.join(c.dir, "hold"))
    assert {:ok, %{served: ^second}} = Task.await(task, scaled(30_000))
  end
end
