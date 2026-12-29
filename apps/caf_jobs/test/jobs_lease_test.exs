defmodule CodingAgentFramework.JobsLeaseTest do
  # A job under a lease, and the fence of its run.
  # `CodingAgentFramework.JobsSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.JobsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Scheduler}

  @subject_dropped_timeout 1_000

  setup {CodingAgentFramework.JobsSetup, :hosts}

  # Schedule.tla: `Jobs` under a `Scheduler` of `resources`, which reads the job rows through
  # `Jobs.Work` and is cued by each write of a row, as the embedding app wires them.
  defp leased(c, resources, more \\ []) do
    stop_supervised!(Jobs)
    {:ok, work} = Jobs.Work.open(c.opts[:dir])
    db = Path.join(c.dir, "leases.db")
    holders = %{"job" => &Jobs.Work.states(work, &1)}
    opts = [db: db, host: "test", resources: resources, holders: holders] ++ more
    scheduler = start_supervised!({Scheduler, opts})
    notify = &Scheduler.cue(scheduler, &1)
    jobs = start_supervised!({Jobs, c.opts ++ [scheduler: scheduler, notify: notify]})
    %{c | jobs: jobs} |> Map.put(:scheduler, scheduler)
  end

  defp lease_of(c, id),
    do: Enum.find(Scheduler.leases(c.scheduler), &(&1.request_id == "job:" <> id))

  defp released(c, id) do
    await(fn -> if lease_of(c, id).released_at, do: {:ok, lease_of(c, id)} end, scaled(5_000))
  end

  test "NoRunUnleased: a job asks for its lease first, runs under it, and its end releases it",
       c do
    c = leased(c, %{"slot" => 1})
    assert {:refused, {:bad, :lease}} = run(c, "jl0", "test", ~w(exit 0))
    assert row(c, "jl0") == nil

    assert {:ok, %{exit: 0}} = run(c, "jl", "test", ~w(exit 0), heavy())
    lease = lease_of(c, "jl")
    assert %{outcome: "granted", class: "heavy", holder: {"job", "jl"}} = lease
    assert %{state: "exited", lease: id} = row(c, "jl")
    assert id == lease.id
    assert {:ok, %{released_by: "monitor"}} = released(c, "jl")
  end

  # F-921, LostJob.tla's `Orphan`: the wrapper of a job is killed alone, and its command ignores
  # the terminal's hang-up. Answers once the wrapper's socket is gone, with the command's pid.
  # The pid file comes before the command's trap, and a hang-up between the two ends it. So this
  # waits for the file that comes after the trap.
  defp orphaned(c, id) do
    deaf = Path.join(c.dir, "deaf")
    {:ok, _} = await(fn -> if File.exists?(deaf), do: {:ok, :deaf} end, scaled(5_000))
    {:ok, [pid]} = pid(c, 1)
    base = Path.join(c.dir, "ws/jobs/#{id}")
    [wrapper | _] = (base <> ".pid") |> File.read!() |> String.split()
    kill(wrapper, "-KILL")
    {:ok, _} = await(fn -> if not File.exists?(base <> ".sock"), do: {:ok, :gone} end)
    pid
  end

  test "RunningHoldsRoom: a job whose wrapper died alone holds its lease while its command runs",
       c do
    c = leased(c, %{"slot" => 1})
    job = Task.async(fn -> run(c, "jo", "test", ["deaf"], heavy()) end)
    pid = orphaned(c, "jo")

    assert {:ok, %{state: "running"}} = settled_as(c.jobs, "jo", "running")
    assert lease_of(c, "jo").released_at == nil
    assert alive?(pid)

    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:unknown, :no_exit} = Task.await(job, scaled(15_000))
    assert %{state: "lost"} = row(c, "jo")
    assert {:ok, _} = released(c, "jo")
  end

  test "OldStops: a cancel ends the command of a job whose wrapper died alone", c do
    c = leased(c, %{"slot" => 1})
    job = Task.async(fn -> run(c, "jk", "test", ["deaf"], heavy()) end)
    pid = orphaned(c, "jk")

    # The command ignores TERM too, so the KILL after it is what ends it.
    assert {:ok, :asked} = Jobs.cancel(c.jobs, "jk")
    assert {:unknown, _canceled} = Task.await(job, scaled(15_000))
    # A stop is cut at a fixed bound, and on a busy host that may be before its KILL (F-1042). A
    # settle tries it again, as one does on every tick where `Jobs` has an `interval:`.
    assert {:ok, :gone} = await(fn -> settled_or_gone(c, pid) end, scaled(15_000))
    assert {:ok, _} = settled_as(c.jobs, "jk", "canceled")
    assert {:ok, _} = released(c, "jk")
  end

  defp settled_or_gone(c, pid) do
    case {alive?(pid), Jobs.host_work(c.jobs)} do
      {false, _} -> {:ok, :gone}
      {true, {:ok, %{work: nil, queued: []}}} -> {:alive, Jobs.cue(c.jobs, %{topic: :host})}
      {true, _under_way} -> :alive
    end
  end

  # How long a list of every process takes on the slow host, in seconds. The stop reads it before
  # its TERM and again before its KILL, and has 3 s for one shell (F-1042).
  @subject_slow_list "1.2"

  # `c` with a host "slow", this machine with a `ps` that takes that long once `slow` exists.
  defp slow_lists(c) do
    ps = Path.join(c.dir, "slow-ps")

    File.write!(ps, """
    #!#{program!(:sh)}
    case "$1" in -A) [ ! -e "#{c.dir}/slow" ] || #{program!(:sleep)} #{@subject_slow_list} ;; esac
    exec #{program!(:ps)} "$@"
    """)

    File.chmod!(ps, 0o755)
    slow = %{programs: programs(host(), %{ps: ps}), dir: Path.join(c.dir, "ws")}
    hosts = Map.put(c.opts[:hosts], "test", slow)
    %{c | opts: Keyword.merge(c.opts, hosts: hosts, interval: 200)}
  end

  test "OldStops: a stop gets to its KILL on a host whose list of processes is slow", c do
    c = c |> slow_lists() |> leased(%{"slot" => 1})
    job = Task.async(fn -> run(c, "js", "test", ["deaf"], heavy()) end)
    pid = orphaned(c, "js")
    File.write!(Path.join(c.dir, "slow"), "")

    assert {:ok, :asked} = Jobs.cancel(c.jobs, "js")
    assert {:unknown, _canceled} = Task.await(job, scaled(30_000))
    assert {:ok, :gone} = await(fn -> if not alive?(pid), do: {:ok, :gone} end, scaled(20_000))
    assert {:ok, _} = settled_as(c.jobs, "js", "canceled")
    assert {:ok, _} = released(c, "js")
  end

  test("OrphanEnds: a job whose wrapper died alone is ended at its timeout, not before", c,
    do: c |> leased(%{"slot" => 1}) |> orphan_ends()
  )

  test("OrphanEnds: the same on a host whose list of processes is slow", c,
    do: c |> slow_lists() |> leased(%{"slot" => 1}) |> orphan_ends()
  )

  defp orphan_ends(c) do
    # The test gives the row its passed deadline, so its own is one that no load reaches before.
    opts = [timeout: min(scaled(60_000), 500_000)] ++ heavy()
    job = Task.async(fn -> run(c, "jt", "test", ["deaf"], opts) end)
    pid = orphaned(c, "jt")
    # The call ends, as with a restart, so the row is owed and the settle reads it.
    Task.shutdown(job, :brutal_kill)
    {:ok, _} = await(fn -> if row(c, "jt").late == "owed", do: {:ok, :owed} end)

    settle = fn ->
      Jobs.cue(c.jobs, %{topic: :host})
      idle = &match?({:ok, %{work: nil, queued: []}}, &1)
      await(fn -> if idle.(Jobs.host_work(c.jobs)), do: {:ok, :done} end, scaled(20_000))
    end

    assert {:ok, :done} = settle.()
    assert %{state: "running", cancel: nil} = row(c, "jt")
    assert alive?(pid)

    # Its deadline has passed, by more than the grace. Only a host of `slow_lists/1` reads `slow`.
    File.write!(Path.join(c.dir, "slow"), "")
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    :ok = Jobs.Table.put(db, %{Jobs.Table.get(db, "jt") | deadline: 0})
    assert {:ok, %{job: "jt", end: {:unknown, :timeout}}} = late(c.jobs)
    assert {:ok, :gone} = gone(pid)
    assert %{state: "timedout", cancel: nil} = row(c, "jt")
    assert {:ok, _} = released(c, "jt")
  end

  test "RefusedIsNotFailed: a refused lease is a row that says why and when, and nothing runs",
       c do
    c = leased(c, %{"slot" => 1}, queue_bound: 0)
    assert {:refused, {:lease, {:queue_full, at}}} = run(c, "jq", "test", ~w(exit 0), heavy())
    assert %{state: "refused", reason: "queue_full", retry_at: ^at, lease: nil} = row(c, "jq")
    assert File.ls!(Path.join(c.dir, "pids")) == []
    # A refusal is answered, not owed: nothing is handed on later.
    no_second(c.jobs)
  end

  test "CapacityHolds: a second heavy run waits for the slot, and runs once the first ends", c do
    c = leased(c, %{"slot" => 1})
    first = Task.async(fn -> run(c, "jh1", "test", ["wait"], heavy("a")) end)
    {:ok, _} = pid(c, 1)
    second = Task.async(fn -> run(c, "jh2", "test", ~w(exit 0), heavy("b")) end)
    {:ok, _} = await(fn -> if row(c, "jh2"), do: {:ok, :asked} end, scaled(5_000))
    assert %{state: "asked"} = row(c, "jh2")
    assert lease_of(c, "jh2") == nil

    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(15_000))
    assert {:ok, %{exit: 0}} = Task.await(second, scaled(15_000))
    assert lease_of(c, "jh2").id > lease_of(c, "jh1").id
  end

  test "GangAtomic: a landing takes its slot and its lock in one lease, or none of them", c do
    c = leased(c, %{"slot" => 1, "land:p" => 1})
    heavy = Task.async(fn -> run(c, "jg1", "test", ["wait"], heavy()) end)
    {:ok, _} = pid(c, 1)
    units = %{"slot" => 1, "land:p" => 1}
    landing = [lease: %{class: :landing, module: "p", units: units}]
    land = Task.async(fn -> run(c, "jg2", "test", ~w(exit 0), landing) end)
    {:ok, _} = await(fn -> if row(c, "jg2"), do: {:ok, :asked} end, scaled(5_000))

    # The lock is free, but the slot is not: the landing holds neither while it waits.
    held = fn -> Enum.filter(Scheduler.leases(c.scheduler), &is_nil(&1.released_at)) end
    assert [%{request_id: "job:jg1", units: %{"slot" => 1}}] = held.()

    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:ok, %{exit: 0}} = Task.await(heavy, scaled(15_000))
    assert {:ok, %{exit: 0}} = Task.await(land, scaled(15_000))
    assert %{class: "landing", units: ^units} = lease_of(c, "jg2")
  end

  test "NoRunUnleased: a wrapper that finds its fence taken runs nothing", c do
    c = leased(c, %{"slot" => 1})
    # A late start's stand-in: `Jobs` took the fence before the wrapper came to it.
    File.mkdir_p!(Path.join(c.dir, "ws/jobs"))
    File.touch!(Path.join(c.dir, "ws/jobs/jf.exit.fence"))
    assert {:unknown, :no_exit} = run(c, "jf", "test", ~w(exit 0), heavy())
    assert File.ls!(Path.join(c.dir, "pids")) == []
    assert %{state: "lost"} = row(c, "jf")
    assert {:ok, _} = released(c, "jf")
  end

  test "NoRunUnleased: a cut start is settled never run only once Jobs took its fence", c do
    c = leased(c, %{"slot" => 2})
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    base = %{host: "test", project: "p", name: "w", worktree: c.wt, late: "owed", start_until: 0}
    # Neither start landed: `Jobs` takes the fence, so a start landing later runs nothing.
    :ok = Jobs.Table.put(db, Map.merge(base, %{id: "jn", state: "starting", lease: 1}))
    # The wrapper took the fence, and left no exit file: the job ran, and was lost.
    :ok = Jobs.Table.put(db, Map.merge(base, %{id: "jt", state: "starting", lease: 2}))
    File.mkdir_p!(Path.join(c.dir, "ws/jobs/jt.exit.fence"))

    jobs = start_supervised!({Jobs, c.opts})
    assert {:ok, %{state: "refused"}} = settled_as(jobs, "jn", "refused")
    assert File.regular?(Path.join(c.dir, "ws/jobs/jn.exit.fence"))
    assert {:ok, %{state: "lost"}} = await(fn -> settled(jobs, "jt") end, scaled(5_000))
  end

  # A cut start is read only once its `start_timeout:` has passed, so these tests wait all of it.
  @subject_start 2_000

  # F-922, RemotePlace.tla's `Fence`: the first read that takes a cut start's fence ends the run.
  # Read once more, the fence would say that the job started, or be read until the run's bound.
  test "a cut start is refused by the first read that takes its fence", c do
    c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
    File.touch!(Path.join(c.dir, "cut-start"))
    opts = Keyword.merge(heavy(), timeout: scaled(10_000), start_timeout: @subject_start)

    assert {:refused, {:start, :not_held}} = run(c, "jq", "box", ~w(exit 0), opts)
    assert File.read!(Path.join(c.dir, "revokes")) == "0\n"
    assert %{state: "refused"} = row(c, "jq")
    assert File.ls!(Path.join(c.dir, "pids")) == []
    assert {:ok, _} = released(c, "jq")
  end

  # F-922, RemotePlace.tla's `FenceCut`: on a loaded host the answer of the read that took the
  # fence may be cut. The next read finds a fence, and it is `Jobs`' own.
  test "StartedRan: a cut start whose fence was taken unheard is read as never run", c do
    c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
    File.touch!(Path.join(c.dir, "cut-start"))
    File.touch!(Path.join(c.dir, "cut-revoke"))

    opts = Keyword.merge(heavy(), timeout: scaled(10_000), start_timeout: @subject_start)
    assert {:refused, {:start, :not_held}} = run(c, "jo", "box", ~w(exit 0), opts)
    assert File.exists?(Path.join(c.dir, "revoke-cut"))
    assert File.read!(Path.join(c.dir, "revokes")) == "0\n"
    assert %{state: "refused"} = row(c, "jo")
    assert File.ls!(Path.join(c.dir, "pids")) == []
    assert {:ok, _} = released(c, "jo")

    # The start lands after all: its wrapper is kept out by the fence, as by its own kind.
    fence = Path.join(c.dir, "box/jobs/jo.exit.fence")
    assert {_, 1} = System.cmd(program!(:mkdir), [fence], stderr_to_stdout: true)
  end

  # F-728, Job.tla's ReadsAnswered: the settle reads an owed row's job on its host in a work of
  # its own, so `Jobs` answers a read while that work waits on the host, and records the end the
  # work read once the host answers.
  test "ReadsAnswered: a read answers while the host work waits, and the end it read is recorded",
       c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    row = %{id: "jh", host: "box", project: "p", name: "w", state: "running", worktree: c.wt}
    :ok = Jobs.Table.put(db, Map.put(row, :late, "owed"))
    File.mkdir_p!(Path.join(c.dir, "box/jobs"))
    File.write!(Path.join(c.dir, "box/jobs/jh.exit"), "3\n")
    File.write!(Path.join(c.dir, "hold"), "")
    jobs = start_supervised!({Jobs, c.opts})

    held = fn -> if File.exists?(Path.join(c.dir, "held")), do: {:ok, :held} end
    {:ok, :held} = await(held, scaled(5_000))
    assert {:ok, %{work: :settle}} = Jobs.host_work(jobs)
    assert {:ok, %{id: "jh", state: "running"}} = Jobs.read(jobs, "jh")
    # The read answered before the work's own bound ended its wait on the host.
    refute File.exists?(Path.join(c.dir, "cut"))

    File.rm!(Path.join(c.dir, "hold"))
    assert {:ok, %{job: "jh", end: {:exit, 3}}} = late(jobs)
    assert {:ok, %{state: "exited", code: 3, late: "told"}} = Jobs.row(jobs, "jh")
  end

  defp settled(jobs, id) do
    case Jobs.settle(jobs, id) do
      {:ok, %{state: "lost"}} = lost -> lost
      _ -> nil
    end
  end

  test "JobSettles: a caller that ends while its lease is queued leaves its row interrupted", c do
    c = leased(c, %{"slot" => 1})
    first = Task.async(fn -> run(c, "jc1", "test", ["wait"], heavy()) end)
    {:ok, _} = pid(c, 1)
    caller = Task.async(fn -> run(c, "jc2", "test", ~w(exit 0), heavy()) end)
    {:ok, _} = await(fn -> if row(c, "jc2"), do: {:ok, :asked} end, scaled(5_000))
    Task.shutdown(caller, :brutal_kill)

    assert {:ok, %{job: "jc2", end: {:refused, :interrupted}}} = late(c.jobs)
    File.write!(Path.join(c.dir, "fifo"), "0\n")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(15_000))
    # Its request was refused once its caller died, and never granted (F-276): a row when it
    # was queued first, none when the Scheduler read the call after the kill (F-306).
    case lease_of(c, "jc2") do
      nil -> :ok
      row -> assert %{outcome: "refused", reason: "caller_gone"} = row
    end
  end

  describe "a run's fence (F-371, RemoteRun.tla's ResultIsNewest)" do
    # The run's first grant on box (fence 1) waits on the fifo; box stops answering; the run is
    # granted again on the workstation's host (fence 2) and its job there ends; then box
    # answers again and its job ends. Answers the first call's answer.
    defp regrant(c, first, second, opts) do
      c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
      run = [run: "r", timeout: scaled(30_000)] ++ opts
      a = Task.async(fn -> run(c, "ra", "box", first, heavy() ++ run) end)
      {:ok, _} = pid(c, 1)

      {:ok, _} =
        await(fn -> if row(c, "ra").state == "running", do: {:ok, :running} end, scaled(5_000))

      File.write!(Path.join(c.dir, "down"), "")

      assert {:ok, %{exit: 0} = b} = run(c, "rb", "test", second, heavy() ++ run)
      assert lease_of(c, "rb").id > lease_of(c, "ra").id

      File.rm!(Path.join(c.dir, "down"))
      File.write!(Path.join(c.dir, "fifo"), "0\n")
      {c, Task.await(a, scaled(30_000)), b}
    end

    test "the older grant's late end is its own row's, stale, and the run's end is the newer's",
         c do
      {c, a, _b} = regrant(c, ["wait"], ~w(exit 0), [])
      fence = lease_of(c, "rb").id
      assert {:unknown, {:stale, ^fence}} = a
      assert %{state: "exited", code: 0, stale: ^fence, run: "r"} = row(c, "ra")
      assert %{state: "exited", stale: nil} = row(c, "rb")
      assert {:ok, %{id: "rb", lease: ^fence}} = Jobs.result(c.jobs, "r")
      # The stale end still releases its lease.
      assert {:ok, _} = released(c, "ra")
      no_second(c.jobs)
    end

    test "the older grant's fetch writes nothing into the run's worktree", c do
      fetch = [fetch: ["a.txt"]]
      {_c, a, b} = regrant(c, ~w(writewait a.txt from-a), ~w(write a.txt from-b), fetch)
      assert %{fetch: :done} = b
      assert {:unknown, {:stale, _}} = a
      assert File.read!(Path.join(c.wt, "a.txt")) == "from-b\n"
      assert leftovers(c) == []
    end

    test "an older grant's owed end is not handed on; the newer grant's is the run's", c do
      c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
      run = [run: "r"] ++ heavy()

      a =
        Task.async(fn ->
          run(c, "ra", "box", ["wait"], [timeout: @subject_dropped_timeout] ++ run)
        end)

      {:ok, _} = pid(c, 1)
      File.write!(Path.join(c.dir, "down"), "")
      assert {:unknown, :dropped} = Task.await(a, scaled(15_000))

      assert {:ok, %{exit: 0}} = run(c, "rb", "test", ~w(exit 0), run)
      File.rm!(Path.join(c.dir, "down"))
      # A cue settles the owed row once box answers again, as a host's reader cues `Jobs`.
      stale = fn ->
        Jobs.cue(c.jobs, %{topic: :host})
        with %{late: "stale"} <- row(c, "ra"), do: {:ok, :stale}
      end

      {:ok, _} = await(stale)
      assert %{state: "timedout", stale: stale} = row(c, "ra")
      assert stale == lease_of(c, "rb").id
      refute_received {:late, _}
      assert {:ok, %{id: "rb"}} = Jobs.result(c.jobs, "r")
    end

    test "a run's late end under its current fence is the run's, and a grant after it is refused",
         c do
      c = leased(c, %{"slot" => 1, {"slot", "box"} => 1})
      run = [run: "r"] ++ heavy()

      a =
        Task.async(fn ->
          run(c, "ra", "box", ["wait"], [timeout: @subject_dropped_timeout] ++ run)
        end)

      {:ok, _} = pid(c, 1)
      File.write!(Path.join(c.dir, "down"), "")
      assert {:unknown, :dropped} = Task.await(a, scaled(15_000))
      assert {:ok, :none} = Jobs.result(c.jobs, "r")
      File.rm!(Path.join(c.dir, "down"))

      # Nothing newer was granted: the late end is the run's, and is handed on as the run's.
      assert {:ok, %{job: "ra", run: "r", end: {:unknown, :timeout}}} = late(c.jobs)
      assert {:ok, %{id: "ra", stale: nil}} = Jobs.result(c.jobs, "r")

      # A grant that comes after the run's end (one asked while the run waited in the queue
      # again) is refused, and its lease released; nothing runs.
      assert {:refused, {:run_ended, "ra"}} = run(c, "rb", "test", ~w(exit 0), run)
      assert %{state: "refused", reason: "run_ended"} = row(c, "rb")
      assert {:ok, _} = released(c, "rb")
      # Only the first job ever started.
      assert [_] = File.ls!(Path.join(c.dir, "pids"))
    end

    test "a single run is its own: its end is the run's, as before", c do
      c = leased(c, %{"slot" => 1})
      assert {:ok, %{exit: 0}} = run(c, "j1", "test", ~w(exit 0), heavy())
      assert %{run: nil, stale: nil, lease: lease} = row(c, "j1")
      assert {:ok, %{id: "j1", lease: ^lease}} = Jobs.result(c.jobs, "j1")
      assert {:refused, {:no_run, "nope"}} = Jobs.result(c.jobs, "nope")
      assert {:refused, {:bad, :run}} = run(c, "j2", "test", ~w(exit 0), [run: ""] ++ heavy())
      assert row(c, "j2") == nil
    end
  end
end
