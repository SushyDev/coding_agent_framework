defmodule CodingAgentFramework.Jobs.PoolTest do
  # F-387: a job that asks the pool (`RemotePlace.tla`'s `PoolSpec`). Two pool hosts, each a
  # test sshd of this test's own (TestSshd) whose "host" is this machine, found by a `Hosts` of
  # the test's own over ssh, with their programs on a directory of links. The beats the
  # `Scheduler` grants from, and its clock, are stand-ins the test sets. Each test is named
  # for the step or rule of the model it checks.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Hosts, Jobs, Scheduler, TestPostgres, TestSshd}

  @gb 1_000_000_000
  # How long a run waits that no host may take.
  @subject_no_beat 500

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(Path.join(wt, "migrations"))
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: env)
    File.write!(Path.join(wt, "migrations/001.sql"), "CREATE TABLE one (n int);\n")

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- Hosts.needs(Host.local("x", "/bin/kill")),
        do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    # `Programs.find/3` names the kernel with `uname -s`, which coreutils has beside kill.
    File.ln_s!(Path.join(Path.dirname(program!(:kill)), "uname"), Path.join(bin, "uname"))

    sshd = %{
      "a" => TestSshd.start(Path.join(dir, "sshd-a"), name: "a"),
      "b" => TestSshd.start(Path.join(dir, "sshd-b"), name: "b")
    }

    pg = TestPostgres.start(Path.join(dir, "pg"))

    decl = fn name ->
      %{host: sshd[name].host, dir: Path.join(dir, name), env: [{"PATH", bin}], pool: true}
    end

    # Host b's entry names this test's server; a's names none, so it is the host module's.
    decls = %{"a" => decl.("a"), "b" => Map.put(decl.("b"), :postgres, pg.published)}
    pool = %{revision: "r1"}
    hosts = start_supervised!({Hosts, hosts: decls, dir: Path.join(dir, "hosts"), pool: pool})

    now = System.os_time(:millisecond)
    {:ok, world} = Agent.start_link(fn -> %{beats: %{}, links: [], now: now} end)
    {:ok, work} = Jobs.Work.open(Path.join(dir, "jobs"))

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(dir, "leases.db"),
         host: "test",
         resources: %{"slot" => 1},
         holders: %{
           "job" => &Jobs.Work.states(work, &1),
           "host_run" => each_key(fn _key -> :live end)
         },
         clock: fn -> Agent.get(world, & &1.now) end,
         interval: 100,
         pool: [
           hosts: ["a", "b"],
           beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
           links: fn -> Agent.get(world, & &1.links) end,
           lost: 600_000
         ]}
      )

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha"}}
      )

    on = %{
      "a" => %{hosts: hosts, dir: Path.join(dir, "a")},
      "b" => %{hosts: hosts, dir: Path.join(dir, "b")},
      "test" => %{programs: programs(), dir: Path.join(dir, "ws")}
    }

    jobs =
      start_supervised!(
        {Jobs,
         dir: Path.join(dir, "jobs"),
         copies: copies,
         hosts: on,
         on_late_end: fn _ -> :ok end,
         scheduler: scheduler,
         notify: &Scheduler.cue(scheduler, &1),
         pool_lost: 600_000}
      )

    c = %{dir: dir, wt: wt, sshd: sshd, pg: pg, world: world, scheduler: scheduler, jobs: jobs}
    c = Map.merge(c, %{copies: copies, on: on})
    for name <- ["a", "b"], do: beat(c, name)
    c
  end

  # A fresh beat of `host` at the world's now: a Linux host of 4 free cores, or `more`.
  defp beat(c, host, more \\ []) do
    Agent.update(c.world, fn w ->
      row = %{
        host: host,
        os: :linux,
        cores: 4,
        memory: 16 * @gb,
        free_cores: 4,
        free_memory: 16 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + 60_000,
        expires_at: w.now + 120_000
      }

      put_in(w.beats[host], Map.merge(row, Map.new(more)))
    end)
  end

  defp pool(more \\ []) do
    lease = %{where: :pool, needs: %{}, key: nil, class: :heavy, module: "p", units: %{}}
    # A job that waits for the test ends at this too, so it grows, below the pool's `lost`.
    Keyword.merge([lease: lease, timeout: min(scaled(30_000), 500_000)], more)
  end

  # The job prints its copy's directory, then, as `wait-*`, waits (bounded) for the test's `go`;
  # its mark says it ran.
  defp run(c, id, opts) do
    script = """
    echo "$PWD"
    case $1 in wait*) #{shell_until_file("#{c.dir}/go")} ;; esac
    : > "#{c.dir}/ran-$1"
    """

    {where, opts} = Keyword.pop(opts, :where, %{project: "p", name: "w-" <> id})
    Jobs.run(c.jobs, id, where, c.wt, [program!(:sh), "-c", script, "caf-test", id], opts)
  end

  defp ran?(c, id), do: File.exists?(Path.join(c.dir, "ran-" <> id))

  defp row(c, id) do
    {:ok, row} = Jobs.row(c.jobs, id)
    row
  end

  defp lease_of(c, id),
    do: Enum.find(Scheduler.leases(c.scheduler), &(&1.request_id == "job:" <> id))

  defp released(c, id),
    do: await(fn -> if lease_of(c, id).released_at, do: {:ok, lease_of(c, id)} end, scaled(5_000))

  defp running(c, id),
    do:
      await(
        fn ->
          if match?({:ok, %{state: "running"}}, Jobs.row(c.jobs, id)), do: {:ok, :running}
        end,
        scaled(5_000)
      )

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
          {:"$gen_call", from, {:request, %{id: id, wait: 10_000}, _pid, {asked, by}}} ->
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
    ran = run(%{c | jobs: jobs}, "q1", pool(lease_wait: 10_000, tell: tell))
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

  test "Refuse: a placement that finds its host away is refused, its lease released, nothing sent",
       c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    TestSshd.stop(c.sshd["a"])

    assert {:refused, {:placement, :host_away}} = run(c, "r1", pool())
    assert %{state: "refused", reason: "host_away", host: "a"} = row(c, "r1")
    assert {:ok, %{host: "a"}} = released(c, "r1")
    refute ran?(c, "r1")
  end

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
    {:ok, _} = await(fn -> if row(c, "wait-o1").state == "exited", do: {:ok, :read} end)

    # a's beat is fresh, and the run is not granted a before the next one.
    short = Keyword.put(agent("o2"), :lease_wait, @subject_no_beat)
    assert {:refused, {:lease, {:caller_gone, _}}} = run(c, "o2-2", short)

    Agent.update(c.world, &%{&1 | now: &1.now + 1})
    beat(c, "a")
    assert {:ok, %{exit: 0}} = run(c, "o2-3", agent("o2"))
    assert %{host: "a", state: "exited"} = row(c, "o2-3")
    assert %{state: "exited"} = row(c, "wait-o1")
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

  # F-465, `Pool.tla`'s Hold with `end` and Tell: the operator holds the job's host and asks its
  # work to end. The job reads live at its next slice, its lease reads marked, and it is ended
  # on its host as a cancel ends it; its lease is released once that end is read.
  test "Tell: a hold that asks end ends a running job through its lease, and it answers held",
       c do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:answer, run(c, "wait-h1", pool(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-h1")
    %{lease: fence} = row(c, "wait-h1")

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "the operator's", end: true)
    assert_receive {:answer, {:unknown, {:held, ^fence}}}, scaled(10_000)

    await(
      fn ->
        Jobs.cue(c.jobs, %{topic: "jobs"})
        if row(c, "wait-h1").state == "canceled", do: {:ok, :ended}
      end,
      scaled(5_000)
    )

    assert {:ok, %{end_asked: "held"}} = released(c, "wait-h1")
    refute ran?(c, "wait-h1")

    # The host stays held: the next run waits in the queue and is refused at its wait, unplaced.
    assert {:refused, {:lease, _}} = run(c, "h2", pool(lease_wait: 300))
    refute ran?(c, "h2")
  end

  # F-465, `Pool.tla`'s `End` for any marked lease (`StopEnds`): the job's waiter is gone, so
  # its row is owed and no wait reads its lease. The settle reads it, and ends the job.
  test "StopEnds: a hold that asks end ends a running job whose waiter is gone", c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    waiter = spawn(fn -> run(c, "wait-g1", pool(lease_read: 300)) end)
    {:ok, _} = running(c, "wait-g1")
    Process.exit(waiter, :kill)
    await(fn -> if row(c, "wait-g1").late == "owed", do: {:ok, :owed} end, scaled(5_000))

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "the operator's", end: true)

    await(
      fn ->
        Jobs.cue(c.jobs, %{topic: "jobs"})
        if row(c, "wait-g1").state == "canceled", do: {:ok, :ended}
      end,
      scaled(5_000)
    )

    assert {:ok, %{end_asked: "held"}} = released(c, "wait-g1")
    refute ran?(c, "wait-g1")
  end

  # F-716: the operator holds a host with `end` that answers nothing, as one powered off: its
  # sshd is stopped, so ssh connects and never gets an answer. No read of it blocks: each is
  # bounded, the waiter is told lost once the beat expires, and the lease is released
  # `host_lost` past the pool's bound. Then the host reads drained.
  test "a held host that answers nothing: its marked lease ends lost, then released, drained",
       c do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:answer, run(c, "wait-p1", pool(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-p1")
    %{lease: fence} = row(c, "wait-p1")
    # A failed assertion still lets the stopped sshd go on, so its end at exit is not held.
    pid = c.dir |> Path.join("sshd-a/sshd.pid") |> File.read!() |> String.trim()
    on_exit(fn -> System.cmd(program!(:kill), ["-CONT", pid]) end)

    # A session that sshd had only just started waits for its stopped parent, and never ends. So
    # an sshd stopped with a session goes on until it is stopped with none.
    await(fn ->
      signal(c, "a", "STOP")

      with [_ | _] = open <- sessions(pid) do
        signal(c, "a", "CONT")
        {:not_yet, open}
      else
        [] -> {:ok, :quiet}
      end
    end)

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "power off", end: true)
    assert {:ok, [%{host: "a", state: :draining, open: 1}]} = Scheduler.held_hosts(c.scheduler)

    # The host cannot end the job, so the mark waits; the beat expires and the lease is lost.
    refute_receive {:answer, _}, 1_000
    Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
    assert_receive {:answer, {:unknown, {:lost, ^fence}}}, scaled(10_000)

    # Past the pool's bound the lease is released `host_lost`: the host is drained.
    Agent.update(c.world, &%{&1 | now: &1.now + 600_000})
    assert {:ok, %{released_by: "host_lost", end_asked: "held"}} = released(c, "wait-p1")
    assert {:ok, [%{host: "a", state: :drained, open: 0}]} = Scheduler.held_hosts(c.scheduler)
    File.write!(Path.join(c.dir, "go"), "")
  end

  # `Pool.tla`'s `KeptUnlessEnded`: a hold that does not ask end marks nothing, and the job
  # running on the host goes on to its own end.
  test "KeptUnlessEnded: a hold that keeps the work lets a running job finish", c do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:answer, run(c, "wait-k1", pool(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-k1")

    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "the operator's")
    # Several slices read the lease, unmarked: the job goes on.
    refute_receive {:answer, _}, 1_000
    assert %{state: "running", late: nil} = row(c, "wait-k1")

    File.write!(Path.join(c.dir, "go"), "")
    assert_receive {:answer, {:ok, %{exit: 0}}}, scaled(10_000)
    assert ran?(c, "wait-k1")
    assert {:ok, %{end_asked: nil}} = released(c, "wait-k1")
  end

  # F-465's new-2, `Pool.tla`'s `Place` of a marked lease: the hold comes after the grant and
  # before the start (the template's migration waits for the test), so the start is refused
  # `held` and nothing runs on the host.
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

  # The caller's side of `PoolSpec`'s Refuse (F-388's plug): a refused placement asks again as
  # the next job of the run, at most `left` more times.
  # F-728: a placement refusal's settle is `Jobs`' host work, so the ask again waits for it.
  defp ask(c, run, n, left, opts) do
    case {run(c, "#{run}-#{n}", opts), left} do
      {{:refused, {:placement, _}}, left} when left > 0 ->
        {:ok, _} = await(fn -> Jobs.host_work(c.jobs) end, &match?(%{work: nil, queued: []}, &1))
        ask(c, run, n + 1, left - 1, opts)

      {answer, _} ->
        {answer, n}
    end
  end

  defp rows_on(c, host, run) do
    for %{id: id, host: ^host} <- Jobs.rows(c.jobs), String.starts_with?(id, run <> "-"), do: id
  end

  # STOP keeps the host's sshd listening while it answers nothing: a host gone quiet that comes
  # back at CONT. Only this test's own sshd, by the pid file it wrote.
  defp signal(c, host, sig) do
    pid = c.dir |> Path.join("sshd-#{host}/sshd.pid") |> File.read!() |> String.trim()
    {_, 0} = System.cmd(program!(:kill), ["-#{sig}", pid])
    :ok
  end

  # The connections a stopped sshd had taken before its STOP: each is a process of its own, which
  # goes on and can still answer a read. The stopped sshd reaps none, so an ended one stays `Z`.
  defp sessions(pid) do
    # Every process, picked by its parent here: macOS's ps has no `--ppid` (F-822).
    {out, 0} = System.cmd(program!(:ps), ["-A", "-o", "ppid=,stat="])

    for line <- String.split(out, "\n"),
        [^pid, stat] <- [String.split(line)],
        not String.starts_with?(stat, "Z"),
        do: stat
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
    opts = pool(start_timeout: 2_000, lease: %{pool()[:lease] | units: %{"slot" => 1}})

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

  # F-399: run `cb`'s first job, alone in its copy, runs on a until its host stops answering and
  # its lease is lost; the host then answers and beats again, its job still running there.
  defp lost_on_a(c, opts) do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:old, run(c, "wait-cb-1", opts.(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-cb-1")
    %{lease: fence} = row(c, "wait-cb-1")
    signal(c, "a", "STOP")
    Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
    assert_receive {:old, {:unknown, {:lost, ^fence}}}, scaled(10_000)
    signal(c, "a", "CONT")
    beat(c, "a")
  end

  defp of_run(c, host, run),
    do: for(%{id: id, host: ^host, run: ^run} <- Jobs.rows(c.jobs), do: id)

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

  # F-400: two runs of one agent, both alone in its one copy.
  defp agent(run, more \\ []),
    do: pool([where: %{project: "p", name: "agent"}, alone: true, run: run] ++ more)

  test "NoGrantBesideOwn: a second run of the copy waits with no row on a until the first ends",
       c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    first = Task.async(fn -> run(c, "wait-k1", agent("k1")) end)
    {:ok, _} = running(c, "wait-k1")

    # A shared unit makes the queued request visible in `Scheduler.waiting/1`.
    opts = agent("k2", lease: %{pool()[:lease] | units: %{"slot" => 1}})
    me = self()
    spawn_link(fn -> send(me, {:answer, ask(c, "k2", 1, 5, opts)}) end)

    await(
      fn -> if Scheduler.waiting(c.scheduler)["slot"] == 1, do: {:ok, :queued} end,
      scaled(5_000)
    )

    # A check of the Scheduler's grants nothing: a's beat is fresh, but the copy's lease holds it.
    Scheduler.cue(c.scheduler, %{topic: "jobs"})
    assert %{"slot" => 1} = Scheduler.waiting(c.scheduler)
    assert rows_on(c, "a", "k2") == []
    assert lease_of(c, "k2-1") == nil

    # The first ends and its lease is released: the second is granted a and runs, at its first ask.
    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(40_000))
    assert {:ok, _} = released(c, "wait-k1")
    assert_receive {:answer, {{:ok, %{exit: 0}}, 1}}, scaled(20_000)
    assert rows_on(c, "a", "k2") == ["k2-1"]
    assert of_run(c, "a", "k2") == ["k2-1"]
  end

  test "NoGrantBesideOwn: with two hosts, a second run of the copy is granted the other", c do
    # a ranks first (more free cores) and has room; only the copy's lease there keeps it off.
    beat(c, "b", free_cores: 1)
    first = Task.async(fn -> run(c, "wait-m1", agent("m1")) end)
    {:ok, _} = running(c, "wait-m1")
    assert %{host: "a"} = row(c, "wait-m1")

    assert {{:ok, %{exit: 0}}, 1} = ask(c, "m2", 1, 5, agent("m2"))
    assert %{host: "b", state: "exited"} = row(c, "m2-1")
    assert rows_on(c, "a", "m2") == []

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(40_000))
  end

  # F-913, `LostJob.tla`: a run's lost job whose host is back while the newer job is not sent.
  describe "a lost job that comes back" do
    # Its job on b waits in the template's migration for the test's `go-migrate`: granted, its
    # host written on its row, and nothing sent.
    defp gated(c) do
      gate = Path.join(c.dir, "go-migrate")

      migrate =
        ~s|: > "#{c.dir}/migrating"; #{shell_until_file(gate)}; | <>
          "for f in migrations/*.sql; do #{program!(:psql)} -X -q -f \"$f\" || exit 1; done"

      %{template: ["migrations"], migrate: [program!(:sh), "-c", migrate]}
    end

    defp granted_on_b(c) do
      cb = fn more ->
        pool([where: %{project: "p", name: "cb"}, alone: true, run: "cb"] ++ more)
      end

      lost_on_a(c, cb)
      beat(c, "b", free_cores: 1)
      me = self()
      spawn_link(fn -> send(me, {:new, run(c, "cb-2", cb.(db: gated(c)))}) end)
      migrating = Path.join(c.dir, "migrating")
      {:ok, _} = await(fn -> if File.exists?(migrating), do: {:ok, :granted} end, scaled(10_000))
      assert %{state: "asked", host: "b", lease: lease} = row(c, "cb-2")
      assert is_integer(lease)
    end

    defp settled(c, id) do
      ended = fn ->
        Jobs.cue(c.jobs, %{topic: "jobs"})
        with %{state: state} = row when state != "running" <- row(c, id), do: {:ok, row}
      end

      {:ok, row} = await(ended, scaled(5_000))
      row
    end

    test "Back, Found: the newer job is withdrawn, and the older one's end is waited for", c do
      granted_on_b(c)
      assert {:ok, :withdrawn} = Jobs.withdraw(c.jobs, "cb-2")
      assert {:ok, :withdrawn} = Jobs.withdraw(c.jobs, "cb-2")
      assert %{state: "refused", reason: "withdrawn", late: nil} = row(c, "cb-2")
      assert {:ok, %{host: "b"}} = released(c, "cb-2")
      assert {:refused, {:not_sent, "cb-2"}} = Jobs.await(c.jobs, "cb-2", [])

      # Its send comes too late: refused by the row, and nothing runs on b.
      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:refused, _}}, scaled(20_000)

      # The older one was held all along, its mark cleared by its host's good beat.
      cleared = fn -> if lease_of(c, "wait-cb-1").lost_at == nil, do: {:ok, :cleared} end
      assert {:ok, _} = await(cleared, scaled(5_000))
      assert lease_of(c, "wait-cb-1").released_at == nil

      me = self()
      spawn_link(fn -> send(me, {:old, Jobs.await(c.jobs, "wait-cb-1", lease_read: 300)}) end)
      waited = fn -> if row(c, "wait-cb-1").late == nil, do: {:ok, :waited} end
      {:ok, _} = await(waited, scaled(5_000))
      assert {:refused, {:awaited, "wait-cb-1"}} = Jobs.await(c.jobs, "wait-cb-1", [])
      File.write!(Path.join(c.dir, "go"), "")
      assert_receive {:old, {:ok, %{exit: 0, log: log}}}, scaled(20_000)
      assert String.starts_with?(log, Path.join(c.dir, "a") <> "/")

      assert %{state: "exited", late: nil, stale: nil} = row(c, "wait-cb-1")
      assert {:ok, %{id: "wait-cb-1"}} = Jobs.result(c.jobs, "cb")
      assert {:ok, %{released_by: by}} = released(c, "wait-cb-1")
      assert by != "host_lost"
      refute ran?(c, "cb-2")

      # A row that holds its end answers from it.
      assert {:ok, %{exit: 0, log: ^log}} = Jobs.await(c.jobs, "wait-cb-1", [])
    end

    test "FenceAtGrant, SendAfterEnd: the older job's end is the run's while the newer is not sent, and the send is refused",
         c do
      granted_on_b(c)
      File.write!(Path.join(c.dir, "go"), "")
      assert %{state: "exited", stale: nil} = settled(c, "wait-cb-1")

      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:refused, {:run_ended, "wait-cb-1"}}}, scaled(20_000)
      assert %{state: "refused", reason: "run_ended", began: nil} = row(c, "cb-2")
      assert {:ok, _} = released(c, "cb-2")
      refute ran?(c, "cb-2")
      assert {:ok, %{id: "wait-cb-1"}} = Jobs.result(c.jobs, "cb")
    end

    # The older job dies with no exit while the newer one is not sent, and its host says so.
    defp dies_on_a(c) do
      granted_on_b(c)
      record = Path.join([c.dir, "a", "jobs", "wait-cb-1.pid"])
      [wrapper | _] = record |> File.read!() |> String.split()
      {_, 0} = System.cmd(program!(:kill), ["-KILL", "--", "-" <> wrapper])
      assert %{state: "lost", late: "owed", stale: nil} = settled(c, "wait-cb-1")
      assert {:ok, _} = released(c, "wait-cb-1")
      assert {:ok, :none} = Jobs.result(c.jobs, "cb")
    end

    test "LostWaits: an older job read lost is no end of the run while the newer is not sent, and is stale from its send",
         c do
      dies_on_a(c)
      # Further settles hand nothing on.
      :ok = Jobs.cue(c.jobs, %{topic: "jobs"})
      assert %{late: "owed"} = row(c, "wait-cb-1")

      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:ok, %{exit: 0}}}, scaled(20_000)
      %{lease: newer} = row(c, "cb-2")
      assert %{state: "lost", late: "stale", stale: ^newer} = row(c, "wait-cb-1")
      assert {:ok, %{id: "cb-2"}} = Jobs.result(c.jobs, "cb")
      refute ran?(c, "wait-cb-1")
    end

    test "LostIsGiven: an older job read lost is the run's end once the newer one ended unsent",
         c do
      dies_on_a(c)
      assert {:ok, :withdrawn} = Jobs.withdraw(c.jobs, "cb-2")

      told = fn ->
        Jobs.cue(c.jobs, %{topic: "jobs"})
        with %{late: "told"} = row <- row(c, "wait-cb-1"), do: {:ok, row}
      end

      assert {:ok, %{state: "lost", stale: nil}} = await(told, scaled(5_000))
      assert {:ok, %{id: "wait-cb-1"}} = Jobs.result(c.jobs, "cb")
      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:refused, _}}, scaled(20_000)
      refute ran?(c, "cb-2")
    end

    test "OldStops: once the newer job is sent, it is not withdrawn, and the older one is stopped",
         c do
      granted_on_b(c)
      assert %{state: "running", cancel: nil} = row(c, "wait-cb-1")

      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:ok, %{exit: 0}}}, scaled(20_000)
      %{lease: newer} = row(c, "cb-2")
      assert {:refused, {:sent, "exited"}} = Jobs.withdraw(c.jobs, "cb-2")

      assert %{state: "canceled", stale: ^newer} = settled(c, "wait-cb-1")
      assert {:ok, _} = released(c, "wait-cb-1")
      refute ran?(c, "wait-cb-1")
      assert {:ok, %{id: "cb-2"}} = Jobs.result(c.jobs, "cb")
      assert {:refused, {:no_job, "cb-3"}} = Jobs.withdraw(c.jobs, "cb-3")
    end

    # A host that answers reads while its beats fail: the lease is marked, and the run stays.
    test "a job whose host answers is not lost by its lease's mark, which a good beat clears",
         c do
      me = self()
      Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
      spawn_link(fn -> send(me, {:answer, run(c, "wait-m1", pool(lease_read: 200))}) end)
      {:ok, _} = running(c, "wait-m1")

      Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
      marked = fn -> if lease_of(c, "wait-m1").lost_at, do: {:ok, :marked} end
      assert {:ok, _} = await(marked, scaled(5_000))
      # Several slices read the job live under the marked lease.
      refute_receive {:answer, _}, 1_000
      assert lease_of(c, "wait-m1").lost_at
      assert %{state: "running", late: nil} = row(c, "wait-m1")

      beat(c, "a")
      cleared = fn -> if lease_of(c, "wait-m1").lost_at == nil, do: {:ok, :cleared} end
      assert {:ok, _} = await(cleared, scaled(5_000))
      File.write!(Path.join(c.dir, "go"), "")
      assert_receive {:answer, {:ok, %{exit: 0}}}, scaled(10_000)
    end
  end

  test "too long for the pool: refused before any row", c do
    assert {:refused, :too_long_for_pool} = run(c, "t1", pool(timeout: 600_000))
    assert {:refused, {:no_job, "t1"}} = Jobs.row(c.jobs, "t1")
    assert lease_of(c, "t1") == nil
  end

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

    assert {:ok, %{exit: 0}} = run(c, "s1", lease: lease, timeout: 30_000, where: where)
    assert %{host: "test", state: "exited"} = row(c, "s1")
    assert %{host: nil} = lease_of(c, "s1")
  end
end
