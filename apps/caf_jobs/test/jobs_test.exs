defmodule CodingAgentFramework.JobsTest do
  # What a run answers: its end, its log, its files and what its command leaves.
  # `CodingAgentFramework.JobsSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.JobsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Jobs, Programs, ScopeStandIn, Shell}

  @subject_cut_timeout 500
  @subject_dropped_timeout 1_000

  setup {CodingAgentFramework.JobsSetup, :hosts}

  doctest CodingAgentFramework.Jobs.Table
  doctest CodingAgentFramework.Jobs.History
  doctest CodingAgentFramework.Jobs.Holds
  doctest CodingAgentFramework.Jobs.Work
  doctest CodingAgentFramework.Jobs, only: [refusal_class: 1, refused_by: 1, changed: 1]

  test "the table is a Tracker source of every host's jobs, on the topic Jobs cues" do
    alias CodingAgentFramework.{Jobs.Table, Reader}
    meta = Table.meta()

    assert %{topic: "jobs", scope: {"ws", "jobs"}, kind: :jobs} =
             Reader.describe(meta, host: "ws")

    path = Path.join(test_dir(), "jobs.db")
    {:ok, jobs} = Table.open(path)
    row = %{id: "j1", host: "box", project: "web", name: "fix", state: "running"}
    :ok = Table.put(jobs, row)
    {:ok, db} = Reader.open(meta, path)

    {:ok, %{rows: [%{id: "j1", host: "box", state: "running"}]}} =
      Reader.source_read(meta, db, [host: "ws"], ["j1"])
  end

  for host <- ["test", "box"] do
    test "AnswerIsReal: a job on #{host} answers its own exit code and its log", c do
      assert {:ok, %{exit: 0, log: "job exit in one\n", fetch: :none}} =
               run(c, "j0", unquote(host), ~w(exit 0))

      assert {:ok, %{exit: 3, log: log}} = run(c, "j3", unquote(host), ~w(exit 3))
      assert log =~ "job exit"
      assert {:ok, %{text: "exit in one\n", next: 16}} = Jobs.log(c.jobs, "j3", 4)
      assert %{state: "exited", code: 3} = Enum.find(Jobs.rows(c.jobs), &(&1.id == "j3"))
      assert {:refused, {:job_exists, "j3"}} = run(c, "j3", unquote(host), ~w(exit 0))
    end
  end

  for host <- ["test", "box"] do
    test "BoundedRead: a log read on #{host} from an offset answers at most the bound", c do
      assert {:ok, %{exit: 0}} = run(c, "jc", unquote(host), ~w(chatty))
      # The log is written by dtach's own process, and may still be coming when the exit is known.
      # A read short of the last byte is also `{:ok, log}`: a not-yet answer (F-568).
      assert {:ok, :whole} =
               await(
                 fn ->
                   case Jobs.log(c.jobs, "jc", 150_000, max: 1) do
                     {:ok, %{text: <<_>>}} -> {:ok, :whole}
                     other -> {:not_yet, other}
                   end
                 end,
                 scaled(5_000)
               )

      assert {:ok, %{text: first, next: 100}} = Jobs.log(c.jobs, "jc", 0, max: 100)
      assert byte_size(first) == 100
      assert {:ok, %{text: second, next: 250}} = Jobs.log(c.jobs, "jc", 100, max: 150)
      assert byte_size(second) == 150

      # The log is over 16 KiB (and over a pipe's buffer), so a read with no bound given stops at the default.
      assert {:ok, %{text: text, next: 16_484}} = Jobs.log(c.jobs, "jc", 100)
      assert byte_size(text) == 16_384
      assert String.starts_with?(first <> second, "job chatty in one\nline 0 of")
    end
  end

  for host <- ["test", "box"] do
    test "FetchOnlyNamed: a fetch on #{host} brings back the named paths, and nothing else", c do
      args = ~w(write a.txt changed d/b.txt two c.txt three)
      fetch = ["a.txt", "d/b.txt"]
      assert {:ok, %{exit: 0, fetch: :done}} = run(c, "jf", unquote(host), args, fetch: fetch)
      assert File.read!(Path.join(c.wt, "a.txt")) == "changed\n"
      assert File.read!(Path.join(c.wt, "d/b.txt")) == "two\n"
      refute File.exists?(Path.join(c.wt, "c.txt"))
      assert leftovers(c) == []
    end
  end

  test "ChangeSaid: a run alone in its copy answers what it changed, and its row keeps it", c do
    args = ~w(write a.txt changed d/b.txt two c.txt three)
    opts = [alone: true, fetch: ["d/b.txt"]]
    lost = {:ok, %{count: 2, paths: ["a.txt", "c.txt"]}}
    assert {:ok, %{exit: 0, fetch: :done, changed: ^lost}} = run(c, "j1", "box", args, opts)
    assert Jobs.changed(row(c, "j1")) == lost

    # A job that ran beside others is not compared, and one that changed nothing says so.
    assert {:ok, %{changed: :not_compared}} = run(c, "j2", "box", args)
    assert Jobs.changed(row(c, "j2")) == :not_compared
    assert {:ok, %{changed: {:ok, %{count: 0}}}} = run(c, "j3", "box", ~w(exit 0), alone: true)
  end

  test "ChangeSaid: a run ended at its timeout answers what it changed", c do
    opts = [alone: true, timeout: scaled(500)]

    assert {:unknown, {:timeout, %{changed: {:ok, %{paths: ["a.txt"]}}}}} =
             run(c, "j1", "box", ~w(writewait a.txt job), opts)
  end

  test "NoEditLost: an edit made in the worktree during the job is kept, as a conflict", c do
    args = ~w(writewait a.txt job)
    task = Task.async(fn -> run(c, "je", "box", args, fetch: ["a.txt", "n.txt"]) end)
    {:ok, _} = pid(c, 1)
    File.write!(Path.join(c.wt, "a.txt"), "edit\n")
    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:ok, %{exit: 0, fetch: {:conflict, ["a.txt"]}}} = Task.await(task, scaled(15_000))
    assert File.read!(Path.join(c.wt, "a.txt")) == "edit\n"
    assert File.read!(Path.join(c.dir, "box/copies/p/w/app_alpha/a.txt")) == "job\n"
    assert leftovers(c) == []
  end

  test "AnswerIsReal: a fetch cut by a drop answers unknown and leaves no temporary file", c do
    File.write!(Path.join(c.dir, "cut-fetch"), "")

    assert {:ok, %{exit: 0, fetch: {:unknown, {:fetch, {:ok, %{status: _}}}}}} =
             run(c, "jx", "box", ["big"], fetch: ["big.bin"], sync_timeout: scaled(5_000))

    assert File.exists?(Path.join(c.dir, "down"))
    refute File.exists?(Path.join(c.wt, "big.bin"))
    assert leftovers(c) == []
  end

  # F-1016: only an agent's scope has a stop bound. A job's words stay what they were.
  test "a job runs in a scope of its own, with no stop bound", c do
    stop_supervised!(Jobs)
    hosts = %{"test" => %{programs: ScopeStandIn.programs(c.dir), dir: Path.join(c.dir, "ws")}}
    c = %{c | jobs: start_supervised!({Jobs, Keyword.put(c.opts, :hosts, hosts)})}
    assert {:ok, %{exit: 0}} = run(c, "s1", "test", ~w(exit 0))
    assert [options] = ScopeStandIn.options(c.dir)

    assert ["--user", "--scope", "--collect", "--quiet", "--expand-environment=no", unit] =
             options

    assert unit =~ ~r/^--unit=caf-[0-9a-f]+-s1$/
  end

  # F-312: a job starts at its lease's class's niceness, here and through the ssh host, else at
  # the default; the VM keeps its own.
  @tag :linux_proc
  test "a job runs at its class's niceness, or the default with none", c do
    vm = niceness(System.pid())
    stop_supervised!(Jobs)
    # A host whose programs name no nice still runs its jobs, at its launcher's niceness, and an
    # act says so.
    {:ok, bare} = Programs.new(host(), Map.delete(programs().paths, :nice))
    hosts = Map.put(c.opts[:hosts], "bare", %{programs: bare, dir: Path.join(c.dir, "bare")})
    acts_db = Path.join(c.dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "s1", host: "test", instance: "t"})
    opts = Keyword.put(c.opts, :hosts, hosts) ++ [nice: %{heavy: 12, default: 6}, acts: acts]
    c = %{c | jobs: start_supervised!({Jobs, opts})}

    # Each job's pid file is removed once it is read, so the next job's is the only one.
    for {id, host, opts, n} <- [
          {"n1", "test", heavy(), launched_nice(12)},
          {"n2", "box", [], launched_nice(6)},
          {"n3", "bare", heavy(), vm}
        ] do
      task = Task.async(fn -> run(c, id, host, ["wait"], opts) end)
      {:ok, [pid]} = pid(c, 1)
      assert niceness(pid) == n
      File.rm!(Path.join([c.dir, "pids", pid]))
      File.write!(Path.join(c.dir, "fifo"), "0\n")
      assert {:ok, %{exit: 0}} = Task.await(task, scaled(15_000))
    end

    assert {:ok, [%{target: "job:n3", act: "unlowered", outcome: "not_verified"}]} =
             Acts.rows(acts, actor: "jobs")

    assert niceness(System.pid()) == vm
  end

  test "JobEndsAtTimeout: the host ends a job at its timeout", c do
    assert {:unknown, {:timeout, %{fetch: :none}}} =
             run(c, "jt", "box", ["wait"], timeout: @subject_cut_timeout)

    {:ok, [pid]} = pid(c, 1)
    assert {:ok, :gone} = gone(pid)
  end

  test "JobEndsAtTimeout: with the connection down, the call answers dropped and the host still ends the job",
       c do
    task = Task.async(fn -> run(c, "jd", "box", ["wait"], timeout: @subject_dropped_timeout) end)
    {:ok, [pid]} = pid(c, 1)
    File.write!(Path.join(c.dir, "down"), "")
    assert {:unknown, :dropped} = Task.await(task, scaled(15_000))
    assert {:ok, :gone} = gone(pid)
    assert File.read!(Path.join(c.dir, "box/jobs/jd.exit")) == "timeout\n"
    File.rm!(Path.join(c.dir, "down"))
    assert {:ok, %{job: "jd", end: {:unknown, :timeout}, fetch: :not_fetched}} = late(c.jobs)
    assert %{state: "timedout", late: "told"} = Enum.find(Jobs.rows(c.jobs), &(&1.id == "jd"))
    no_second(c.jobs)
  end

  test "JobGoneAtEnd: a child the command left in its group is ended at the command's exit",
       c do
    assert {:ok, %{exit: 0}} = run(c, "jc", "box", ["child"])
    child = c.dir |> Path.join("child") |> File.read!() |> String.trim()
    assert {:ok, :gone} = gone(child)
  end

  test "AnswerIsReal: a dead socket with no exit file answers no_exit, never a code", c do
    task = Task.async(fn -> run(c, "jn", "box", ["wait"]) end)
    {:ok, [pid]} = pid(c, 1)
    ps = ["-o", "pgid=", "-p", pid]

    {:ok, %{status: 0, output: pgid}} =
      Shell.run(host(), program!(:ps), ps, timeout: scaled(5_000))

    # The wrapper leads the group, and its command line names this test's directory.
    {:ok, %{status: 0}} =
      Shell.run(host(), program!(:kill), ["-KILL", "--", "-" <> String.trim(pgid)],
        timeout: scaled(5_000)
      )

    assert {:unknown, :no_exit} = Task.await(task, scaled(15_000))
    assert %{state: "lost", code: nil} = Enum.find(Jobs.rows(c.jobs), &(&1.id == "jn"))
  end

  test "StartsOnSyncedCopy: a cut sync refuses the run, and nothing runs", c do
    File.write!(Path.join(c.dir, "down"), "")
    assert {:refused, {:sync, _}} = run(c, "js", "box", ~w(exit 0))
    assert File.ls!(Path.join(c.dir, "pids")) == []
    assert %{state: "refused"} = Enum.find(Jobs.rows(c.jobs), &(&1.id == "js"))
  end
end
