defmodule CodingAgentFramework.Jobs.PoolTest do
  # A job that asks the pool: its placement, its refusals and its waits.
  # `CodingAgentFramework.Jobs.PoolSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.PoolSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Scheduler, TestSshd}

  @subject_lease_wait 10_000

  setup {CodingAgentFramework.Jobs.PoolSetup, :pool_hosts}

  test "PoolGrant, Place: the row names the granted host, and the job runs there", c do
    assert {:ok, %{exit: 0, log: log}} = run(c, "p1", pool())
    %{host: host, lease: fence, state: "exited"} = row(c, "p1")
    assert %{id: ^fence, host: ^host} = lease_of(c, "p1")
    assert host in ["a", "b"]
    assert String.starts_with?(log, Path.join(c.dir, host) <> "/")
    assert {:ok, _} = released(c, "p1")
  end

  # F-891. The caller is a wrapper on host a, which the pool may grant it to run the command itself.
  test "OwnIsHome: a grant of the caller's own host sends nothing; one elsewhere runs the job",
       c do
    holder = {"host_run", "a r1"}
    own = pool(local: %{host: "a", holder: holder})

    # Its link is down: the run goes to b, as a job.
    assert {:ok, %{exit: 0}} = run(c, "o1", own)
    assert %{state: "exited", host: "b"} = row(c, "o1")
    assert %{host: "b", holder: {"job", "o1"}} = lease_of(c, "o1")

    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b"), links: ["a"]})
    assert {:ok, %{local: %{id: id, host: "a", holder: ^holder}}} = run(c, "o2", own)
    assert %{state: "refused", reason: "local"} = row(c, "o2")
    assert %{id: ^id, released_at: nil} = lease_of(c, "o2")
    refute ran?(c, "o2")
  end

  # F-874: one clock from the ask. A stand-in `Scheduler` answers the request `queued` only once
  # 9 s of its 10 s wait passed, then never again, so the job ends 2 s past its wait, `unanswered`,
  # and not a whole wait after the late answer. Nothing was sent, so `:sending` was never told.
  test "a lease queued late is waited for only for what is left of its wait", c do
    test = self()

    late =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from,
           {:request, %{id: id, wait: @subject_lease_wait}, _pid, {asked, by}}} ->
            Process.send_after(self(), :answer, max(asked + 9_000 - mono(), 0))
            receive do: (:answer -> GenServer.reply(from, {:queued, %{id: id, position: 1}}))
            send(test, {:bound, by - asked})
            receive do: (:stop -> :ok)
        end
      end)

    opts = [
      dir: Path.join(c.dir, "jobs-late"),
      copies: c.copies,
      hosts: c.on,
      on_late_end: fn _ -> :ok end,
      scheduler: late,
      pool_lost: 600_000
    ]

    jobs = start_supervised!(Supervisor.child_spec({Jobs, opts}, id: :late_jobs))
    from = mono()
    tell = &send(test, {:told, &1})
    ran = run(%{c | jobs: jobs}, "q1", pool(lease_wait: @subject_lease_wait, tell: tell))
    waited = mono() - from

    assert {:refused, {:lease, {:unanswered, _at}}} = ran
    # The request's own call is bound at the whole wait, and both waits together are one.
    assert_received {:bound, 10_000}
    assert waited in 12_000..18_999
    assert_received {:told, {:queued, %{position: 1}}}
    refute_received {:told, :sending}
    refute ran?(c, "q1")
  end

  defp mono, do: System.monotonic_time(:millisecond)

  test "the caller is told the lease before its job is sent", c do
    test = self()
    assert {:ok, _} = run(c, "g1", pool(tell: &send(test, {:told, &1})))
    assert {:messages, told} = Process.info(test, :messages)

    assert [{:granted, %{host: "a", request_id: "job:g1"}}, :sending] =
             for({:told, w} <- told, do: w)
  end

  test "Refuse: a placement that finds its host away is refused, its lease released, nothing sent",
       c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    TestSshd.stop(c.sshd["a"])

    assert {:refused, {:placement, :host_away}} = run(c, "r1", pool())
    assert %{state: "refused", reason: "host_away", host: "a"} = row(c, "r1")
    assert {:ok, %{host: "a"}} = released(c, "r1")
    refute ran?(c, "r1")
  end

  test "MovedOnlyWhenLost: a job whose host goes away waits on its lease, and ends once it is lost",
       c do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})

    spawn_link(fn -> send(me, {:answer, run(c, "wait-l1", pool(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-l1")
    %{lease: fence} = row(c, "wait-l1")
    TestSshd.stop(c.sshd["a"])

    # Its reads fail and its lease holds: no end, however many reads.
    refute_receive {:answer, _}, 2_000
    assert %{state: "running"} = row(c, "wait-l1")

    # The host's beat expires: the Scheduler marks the lease lost at its next check.
    Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
    assert_receive {:answer, {:unknown, {:lost, ^fence}}}, scaled(10_000)
    assert %{state: "running", late: "owed"} = row(c, "wait-l1")
    assert %{lost_at: lost, released_at: nil} = lease_of(c, "wait-l1")
    assert is_integer(lost)
    File.write!(Path.join(c.dir, "go"), "")
  end

  # F-465's new-2, `Pool.tla`'s `Place` of a marked lease: the hold comes after the grant and
  # before the start (the template's migration waits for the test), so the start is refused
  # `held` and nothing runs on the host.
  @tag :postgres
  test "Place: a lease marked to end before its start refuses the placement held", c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "a")})
    me = self()
    gate = Path.join(c.dir, "go-migrate")
    began = Path.join(c.dir, "migrating")

    migrate =
      ~s|: > "#{began}"; #{shell_until_file(gate)}; | <>
        "for f in migrations/*.sql; do #{program!(:psql)} -X -q -f \"$f\" || exit 1; done"

    db = %{template: ["migrations"], migrate: [program!(:sh), "-c", migrate]}
    spawn_link(fn -> send(me, {:answer, run(c, "m1", pool(db: db))}) end)
    await(fn -> if File.exists?(began), do: {:ok, :migrating} end, scaled(10_000))

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "b", "the operator's", end: true)
    File.write!(gate, "")

    assert_receive {:answer, {:refused, {:placement, :held}}}, scaled(20_000)
    assert %{state: "refused", reason: "held", host: "b"} = row(c, "m1")
    assert {:ok, %{end_asked: "held"}} = released(c, "m1")
    refute ran?(c, "m1")
  end

  test "AwayOncePerBeat: a host found away is not granted again before its next beat", c do
    # The ranking puts a first (more free cores); a's sshd is gone while its beat stays fresh.
    beat(c, "b", free_cores: 1)
    TestSshd.stop(c.sshd["a"])

    assert {{:ok, %{exit: 0}}, 2} = ask(c, "aw", 1, 5, pool())
    assert rows_on(c, "a", "aw") == ["aw-1"]
    assert %{state: "refused", reason: "host_away"} = row(c, "aw-1")
    assert %{host: "b", state: "exited"} = row(c, "aw-2")
  end

  test "AwayOncePerBeat: with no other host the run waits for the host's next beat, then runs",
       c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    signal(c, "a", "STOP")
    # A shared unit makes the queued request visible in `Scheduler.waiting/1`.
    opts = pool(start_timeout: scaled(2_000), lease: %{pool()[:lease] | units: %{"slot" => 1}})

    assert {:refused, {:placement, :host_away}} = run(c, "q-1", opts)
    assert {:ok, _} = released(c, "q-1")

    me = self()
    spawn_link(fn -> send(me, {:answer, run(c, "q-2", opts)}) end)

    await(
      fn -> if Scheduler.waiting(c.scheduler)["slot"] == 1, do: {:ok, :queued} end,
      scaled(5_000)
    )

    # A check of the Scheduler's (a cue, then a call it answers after) grants nothing: a's beat
    # is fresh, but it is marked away.
    Scheduler.cue(c.scheduler, %{topic: "jobs"})
    assert %{"slot" => 1} = Scheduler.waiting(c.scheduler)
    assert rows_on(c, "a", "q") == ["q-1"]
    assert lease_of(c, "q-2") == nil

    # The host comes back and is beaten after the mark: the queued run is granted it and runs.
    signal(c, "a", "CONT")
    Agent.update(c.world, &%{&1 | now: &1.now + 1_000})
    beat(c, "a")
    Scheduler.cue(c.scheduler, %{topic: "jobs"})
    assert_receive {:answer, {:ok, %{exit: 0}}}, scaled(20_000)
    assert Enum.sort(rows_on(c, "a", "q")) == ["q-1", "q-2"]
  end

  test "too long for the pool: refused before any row", c do
    assert {:refused, :too_long_for_pool} = run(c, "t1", pool(timeout: 600_000))
    assert {:refused, {:no_job, "t1"}} = Jobs.row(c.jobs, "t1")
    assert lease_of(c, "t1") == nil
  end

  @tag :postgres
  test "a pool job with a database gets its clone on the granted host", c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "a")})
    migrate = "for f in migrations/*.sql; do #{program!(:psql)} -X -q -f \"$f\" || exit 1; done"
    db = %{template: ["migrations"], migrate: [program!(:sh), "-c", migrate]}
    sql = "SELECT current_database() FROM pg_tables WHERE tablename = 'one'"
    script = ~s(#{program!(:psql)} -X -A -t -c "#{sql}")
    where = %{project: "p", name: "w-d1"}
    argv = [program!(:sh), "-c", script]

    assert {:ok, %{exit: 0, log: log}} = Jobs.run(c.jobs, "d1", where, c.wt, argv, pool(db: db))
    assert %{host: "b"} = row(c, "d1")
    assert String.trim(log) =~ ~r/\Acaf_[0-9a-f]{8}_job_d1\z/
  end

  test "a slot job is unchanged: placed on its named host before its row", c do
    lease = %{class: :heavy, module: "p", units: %{"slot" => 1}}
    where = %{host: "test", project: "p", name: "w-s1"}

    assert {:ok, %{exit: 0}} = run(c, "s1", lease: lease, timeout: scaled(30_000), where: where)
    assert %{host: "test", state: "exited"} = row(c, "s1")
    assert %{host: nil} = lease_of(c, "s1")
  end
end
