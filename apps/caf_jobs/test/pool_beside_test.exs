defmodule CodingAgentFramework.Jobs.PoolBesideTest do
  # A job alone in its copy beside another job of that copy or run.
  # `CodingAgentFramework.Jobs.PoolSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.PoolSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Scheduler}

  setup {CodingAgentFramework.Jobs.PoolSetup, :pool_hosts}

  # How long a run waits that no host may take.
  @subject_no_beat 500

  # F-402: the first job is not alone, and its lease carries its copy all the same, so the
  # second, alone, is not granted a while it holds it: no `copy_busy` refusal, no row there.
  test "NoGrantBesideOwn: a job alone behind a job not alone of its copy waits, then runs", c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    where = %{project: "p", name: "shared"}
    first = Task.async(fn -> run(c, "wait-c1", pool(where: where, run: "c1")) end)
    {:ok, _} = running(c, "wait-c1")

    # A shared unit makes the queued request visible in `Scheduler.waiting/1`.
    lease = %{pool()[:lease] | units: %{"slot" => 1}}
    opts = pool(where: where, alone: true, run: "c2", lease: lease)
    me = self()
    spawn_link(fn -> send(me, {:answer, ask(c, "c2", 1, 5, opts)}) end)

    await(
      fn -> if Scheduler.waiting(c.scheduler)["slot"] == 1, do: {:ok, :queued} end,
      scaled(5_000)
    )

    Scheduler.cue(c.scheduler, %{topic: "jobs"})
    assert %{"slot" => 1} = Scheduler.waiting(c.scheduler)
    assert rows_on(c, "a", "c2") == []
    assert lease_of(c, "c2-1") == nil

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(40_000))
    assert_receive {:answer, {{:ok, %{exit: 0}}, 1}}, scaled(20_000)
    assert rows_on(c, "a", "c2") == ["c2-1"]
  end

  # F-402's one copy refusal left: the old job's lease is released `host_lost` past the pool's
  # bound while its row is still open (owed, its end not yet read), so the grant sees no lease
  # of the copy on a and gives it; the placement's own check refuses it there. F-403: that
  # refusal settles the owed rows at once, so the ask again runs, with no cue of `Jobs`'. The
  # refusal bars the run from a until a's next beat (F-891).
  test "Refuse: a job alone whose copy's lease was released past the bound is refused there",
       c do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:old, run(c, "wait-o1", agent("o1", lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-o1")
    %{lease: fence} = row(c, "wait-o1")
    signal(c, "a", "STOP")
    # Past a's expiry and the pool's 600 s bound: lost and released at the same check.
    Agent.update(c.world, &%{&1 | now: &1.now + 800_000})
    assert_receive {:old, {:unknown, {:lost, ^fence}}}, scaled(10_000)
    assert {:ok, %{released_by: "host_lost"}} = released(c, "wait-o1")
    signal(c, "a", "CONT")
    beat(c, "a")

    # The old job ends on a (the bound's promise), its row still owed: nothing reads it yet.
    File.write!(Path.join(c.dir, "go"), "")
    await(fn -> if ran?(c, "wait-o1"), do: {:ok, :ended} end, scaled(5_000))
    assert %{state: "running", late: "owed"} = row(c, "wait-o1")

    # The run's first ask is refused there, and that refusal reads the owed row.
    assert {:refused, {:placement, :copy_busy}} = run(c, "o2-1", agent("o2"))
    assert %{state: "refused", reason: "copy_busy", host: "a"} = row(c, "o2-1")
    # A read that a busy host cut is made again at the next cue.
    exited = fn -> if row(c, "wait-o1").state == "exited", do: {:ok, :read} end
    {:ok, _} = await_cued(c.jobs, fn -> Jobs.cue(c.jobs, %{topic: :host}) end, exited)

    # a's beat is fresh, and the run is not granted a before the next one.
    short = Keyword.put(agent("o2"), :lease_wait, @subject_no_beat)
    assert {:refused, {:lease, {:caller_gone, _}}} = run(c, "o2-2", short)

    Agent.update(c.world, &%{&1 | now: &1.now + 1})
    beat(c, "a")
    assert {:ok, %{exit: 0}} = run(c, "o2-3", agent("o2"))
    assert %{host: "a", state: "exited"} = row(c, "o2-3")
    assert %{state: "exited"} = row(c, "wait-o1")
  end

  test "NoGrantBesideOwn: a run whose old job still holds a is granted b, not a", c do
    cb = fn more -> pool([where: %{project: "p", name: "cb"}, alone: true, run: "cb"] ++ more) end
    lost_on_a(c, cb)
    # a ranks first (more free cores) and has room; only the run's lease there keeps it off.
    beat(c, "b", free_cores: 1)

    assert {{:ok, %{exit: 0}}, 2} = ask(c, "cb", 2, 5, cb.([]))
    assert %{host: "b", state: "exited"} = row(c, "cb-2")
    assert of_run(c, "a", "cb") == ["wait-cb-1"]
    File.write!(Path.join(c.dir, "go"), "")
  end

  test "NoGrantBesideOwn: with only a, the ask waits with no row there until the old job ends",
       c do
    cb = fn more -> pool([where: %{project: "p", name: "cb"}, alone: true, run: "cb"] ++ more) end
    lost_on_a(c, cb)
    # A shared unit makes the queued request visible in `Scheduler.waiting/1`.
    opts = cb.(lease: %{pool()[:lease] | units: %{"slot" => 1}})
    me = self()
    spawn_link(fn -> send(me, {:answer, run(c, "cb-2", opts)}) end)

    await(
      fn -> if Scheduler.waiting(c.scheduler)["slot"] == 1, do: {:ok, :queued} end,
      scaled(5_000)
    )

    # A check of the Scheduler's grants nothing: a's beat is fresh, but the run's lease holds it.
    Scheduler.cue(c.scheduler, %{topic: "jobs"})
    assert %{"slot" => 1} = Scheduler.waiting(c.scheduler)
    assert of_run(c, "a", "cb") == ["wait-cb-1"]
    assert lease_of(c, "cb-2") == nil

    # The old job ends and its row is read ended: its lease is released, and the ask is granted
    # a. That end is under the run's current fence, so it is the run's (F-371): the grant is
    # refused `run_ended`, and nothing more runs on a.
    File.write!(Path.join(c.dir, "go"), "")

    await(
      fn ->
        Jobs.cue(c.jobs, %{topic: "jobs"})
        if row(c, "wait-cb-1").state == "exited", do: {:ok, :ended}
      end,
      scaled(5_000)
    )

    assert_receive {:answer, {:refused, {:run_ended, "wait-cb-1"}}}, scaled(20_000)
    assert {:ok, %{host: "a"}} = released(c, "cb-2")
    assert of_run(c, "a", "cb") == ["wait-cb-1"]
    assert {:ok, %{id: "wait-cb-1", state: "exited"}} = Jobs.result(c.jobs, "cb")
  end
end
