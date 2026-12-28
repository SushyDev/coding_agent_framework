defmodule CodingAgentFramework.Runs.RemotePoolTest do
  # F-388, `RemotePlace.tla`'s `PoolSpec` from the caller's side: the agent's wrapper asks the
  # plug for an unpinned heavy run, and the plug runs it as a job of the pool through
  # `Jobs.run/6`. Two pool hosts, each a test sshd of this test's own (TestSshd) whose "host" is
  # this machine, found by a `Hosts` of the test's own, as `caf_jobs`' pool test has them. The
  # beats the `Scheduler` grants from, and its clock, are stand-ins the test sets. Each test is
  # named for the step or rule of the model it checks.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Copies, Host, Hosts, Jobs, Runs, Scheduler, Shell}
  alias CodingAgentFramework.{TestHost, TestPostgres, TestSshd}

  @gb 1_000_000_000

  setup tags do
    dir = test_dir()
    secret = runs_secret()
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

    File.ln_s!(Path.join(Path.dirname(program!(:kill)), "uname"), Path.join(bin, "uname"))

    sshd = %{
      "a" => TestSshd.start(Path.join(dir, "sshd-a"), name: "a"),
      "b" => TestSshd.start(Path.join(dir, "sshd-b"), name: "b")
    }

    {:ssh, ssh, to} = sshd["b"].host.reach
    ssh = if tags[:no_reply], do: no_reply(ssh, dir), else: ssh
    sshd = put_in(sshd["b"].host.reach, {:ssh, ssh, to})

    pg = TestPostgres.start(Path.join(dir, "pg"))

    decl = fn name ->
      %{host: sshd[name].host, dir: Path.join(dir, name), env: [{"PATH", bin}], pool: true}
    end

    # Only b names a database server, so a run with `db:` can go only there.
    decls = %{"a" => decl.("a"), "b" => Map.put(decl.("b"), :postgres, pg.published)}
    hosts_dir = Path.join(dir, "hosts")

    hosts =
      start_supervised!(
        {Hosts, hosts: decls, dir: hosts_dir, pool: %{revision: "r1"}, retry: 200}
      )

    {:ok, world} = Agent.start_link(fn -> %{beats: %{}, now: System.os_time(:millisecond)} end)
    go = Path.join(dir, "go")
    {:ok, work} = Jobs.Work.open(Path.join(dir, "jobs"))

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(dir, "leases.db"),
         host: "ws",
         resources: %{"slot" => 1},
         holders: %{
           "job" => &Jobs.Work.states(work, &1),
           "until_go" => each_key(fn _ -> if File.exists?(go), do: :ended, else: :live end)
         },
         clock: fn -> Agent.get(world, & &1.now) end,
         interval: 100,
         pool: [
           hosts: ["a", "b"],
           beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
           lost: 600_000,
           whole_after: Map.get(tags, :whole_after, 1_800_000)
         ]}
      )

    # F-629: the own tree's setup step fails as the worktree's file says: `fail-exit` exits 3
    # with a line on its errors, and `fail-status` kills its host side, as a host that ran out of
    # memory does. F-647: `fail-cut` kills the side's outer shell, three parents up (the step's
    # shell, `flock`, the side), then its own shell, so ssh ends 255 with what was printed
    # before it and no verdict. F-651: `fail-ssh` kills only the outer shell, and notes it in
    # `outer-killed`; the step goes on, and ssh ends 255 after the side's verdict. With none, it
    # does nothing.
    ps = program!(:ps)
    up = "p=$PPID; for _ in 1 2; do p=$(#{ps} -o ppid= -p $p); done"
    killed = Path.join(dir, "outer-killed")

    step =
      "if [ -e fail-exit ]; then echo 'npm error 404 Not Found' >&2; exit 3; fi; " <>
        "if [ -e fail-status ]; then echo 'Killed: out of memory' >&2; kill -9 $PPID; fi; " <>
        "if [ -e fail-cut ]; then echo 'Connection to b closed'; #{up}; kill -9 $p; kill -9 $PPID; fi; " <>
        "if [ -e fail-ssh ]; then #{up}; kill -9 $p && : > '#{killed}'; fi"

    setups = %{
      "p" => %{
        timeout: 30_000,
        own: [%{dir: ".", argv: [program!(:sh), "-c", step], key: ["migrations/001.sql"]}]
      }
    }

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha"},
         setups: setups}
      )

    on = %{
      "a" => %{hosts: hosts, dir: Path.join(dir, "a")},
      "b" => %{hosts: hosts, dir: Path.join(dir, "b")}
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
         interval: 200,
         pool_lost: 600_000}
      )

    migrate = "for f in migrations/*.sql; do #{program!(:psql)} -X -q -f \"$f\" || exit 1; done"

    heavy = [
      %{match: ~r/^: suite\b/, class: :heavy, pool: true, name: "suite"},
      %{
        match: ~r/^: dbsuite\b/,
        class: :heavy,
        pool: true,
        db: %{template: ["migrations"], migrate: [program!(:sh), "-c", migrate]}
      },
      %{match: ~r/^: all\b/, class: :heavy, pool: true, needs: %{whole: true}},
      %{match: ~r/^: pinned\b/, class: :heavy, host: "a"},
      %{match: ~r/\A: light\b.*\z/, class: :light, pool: true, name: "light", timeout: 60_000},
      %{match: ~r/\A: short\b.*\z/, class: :light, pool: true, name: "short", timeout: 1_000},
      %{match: ~r/\A: local\b.*\z/, class: :light, name: "local", timeout: 60_000}
    ]

    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)

    plug = [
      scheduler: fn -> scheduler end,
      # The tree's units: a heavy run's slot, and none for a pool run (F-623) but a test's own.
      units: fn :heavy, _agent, _place -> {:ok, %{"slot" => 1}} end,
      pool_units: fn :heavy, _agent, _place -> {:ok, Map.get(tags, :pool_units, %{})} end,
      say: Map.get(tags, :say, 60_000),
      secret: secret,
      host: "ws",
      policy: runs,
      jobs: fn -> jobs end,
      where: fn "fix-1", _cwd -> {:ok, %{project: "p", name: "fix-1", worktree: wt}} end,
      away: 300,
      poll: 50,
      beat: 200,
      # The host ends a job at this bound by its own clock (`Jobs`' wrapper). Regrant's older job
      # waits for the test's `go`, written once the run went again on b, and a loaded host slows
      # those steps past 30 s (F-701).
      pool_timeout: scaled(30_000),
      lease_read: 300,
      start_timeout: scaled(5_000)
    ]

    follow =
      if tags[:follow],
        do: start_supervised!({Runs.Follow, dir: Path.join(dir, "follow"), jobs: jobs})

    plug = if follow, do: [follow: fn -> follow end] ++ plug, else: plug

    server =
      start_supervised!(
        {Bandit, plug: {Runs.Plug, plug}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    :ok = Runs.prepare(runs, programs(), port, secret)

    c = %{
      dir: dir,
      wt: wt,
      on: on,
      copies: copies,
      sshd: sshd,
      world: world,
      jobs: jobs,
      runs: runs,
      scheduler: scheduler,
      follow: follow
    }

    for name <- ["a", "b"], do: beat(c, name)
    c
  end

  # A fresh beat of `host` at the world's now: a Linux host of 4 free cores, or `more`.
  defp beat(c, host, more \\ []) do
    Agent.update(c.world, fn w ->
      row = %{
        host: host,
        os: :linux,
        cores: 8,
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

  defp no_beat(c, host), do: Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, host)})

  # Every beat goes past its expiry, and `host` alone is beaten again: the others' leases are
  # marked lost at the `Scheduler`'s next check.
  defp expire_all_but(c, host) do
    Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
    beat(c, host)
  end

  # The call as Claude Code runs it once the policy rewrote it, in the agent's worktree.
  # `env` goes before the wrapper's line, as a caller's `CAF_RUN_WAIT` or `CAF_RUN_PLACE` does.
  defp wrapped(c, id, command, env \\ "") do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    sh = "cd '#{c.wt}' && #{env} #{line}"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(90_000))
  end

  # F-894: a light run, asked for by its entry's name as a caller types it.
  defp light(c, id, options, command) do
    line = "'#{Runs.wrapper(c.runs)}' #{options} light #{id} fix-1 -- '#{command}'"

    {:ok, r} =
      Shell.run(host(), program!(:sh), ["-c", "cd '#{c.wt}' && #{line}"], timeout: scaled(90_000))

    {r.status, r.output}
  end

  test "a light run goes to a pool host, and its entry's history keeps its time", c do
    beat(c, "b", free_cores: 8)
    {status, out} = light(c, "toolu_s1", "--as light --pool", ~s(: light; echo "on $PWD"; exit 3))
    assert status == 3
    assert out =~ "caf-run: started on b (job run-toolu_s1-1)\n"
    assert out =~ "on #{c.dir}/b/"
    assert [%{host: "b"}] = Jobs.history(c.jobs, "light")
  end

  test "LightSaysChange: a light run that writes a synced file exits 73, the worktree's as it was",
       c do
    {status, out} =
      light(c, "toolu_s2", "--as light --pool", ": light; echo x > migrations/001.sql")

    assert status == 73
    assert out =~ "migrations/001.sql"
    assert out =~ "the command ended 0; a light run may change no file"
    assert File.read!(Path.join(c.wt, "migrations/001.sql")) =~ "CREATE TABLE"
  end

  test "Here: with no host free a light run says why, runs in the worktree and holds no lease",
       c do
    no_beat(c, "a")
    beat(c, "b", free_cores: 0)
    {status, out} = light(c, "toolu_s3", "--as light --pool", ~s(: light; echo "on $PWD"))
    assert status == 0
    assert out =~ "caf-run: no host takes it now: a no beat; b full; running here\n"
    assert out =~ "on #{c.wt}\n"
    assert %{state: "refused"} = row(c, "run-toolu_s3-1")
    assert %{outcome: "refused"} = lease(c, "job:run-toolu_s3-1")
  end

  test "a light run without --pool runs here, with no job and no lease", c do
    {status, out} = light(c, "toolu_s4", "--as local", ~s(: local; echo "on $PWD"))
    assert {status, out} == {0, "on #{c.wt}\n"}
    assert Jobs.rows(c.jobs) == []
  end

  test "a light run with no --timeout ends at its entry's, on the host", c do
    {status, out} = light(c, "toolu_s9", "--as short --pool", ": short; #{program!(:sleep)} 60")
    assert {status, out =~ "started on"} == {124, true}
  end

  test "a light run its entry does not allow is not run", c do
    for {id, options, command, why} <- [
          {"toolu_s5", "--as nothing --pool", ": light", "unlisted"},
          {"toolu_s6", "--as light --pool", "touch ran; : light", "unlisted"},
          {"toolu_s7", "--as local --pool", ": local; touch ran", "bad_pool"},
          {"toolu_s8", "--as light --pool --timeout 61", ": light; touch ran", "bad_timeout"}
        ] do
      {status, out} = light(c, id, options, command)
      assert {status, out =~ why} == {75, true}, "#{id}: #{status} #{out}"
    end

    refute File.exists?(Path.join(c.wt, "ran"))
    assert Jobs.rows(c.jobs) == []
  end

  # The job prints its copy's directory; on host a it first waits (bounded) for the test's `go`.
  defp waits_on_a(c, word) do
    wait = shell_until_file("#{c.dir}/go")
    ~s(: #{word}; case "$PWD" in '#{c.dir}/a/'*\) #{wait} ;; esac; echo "on $PWD")
  end

  defp row(c, id) do
    {:ok, row} = Jobs.row(c.jobs, id)
    row
  end

  defp await_row(c, id, wanted, timeout \\ scaled(20_000)),
    do: TestHost.await(fn -> Jobs.row(c.jobs, id) end, wanted, timeout)

  # STOP keeps the host's sshd listening while it answers nothing: a host gone quiet that comes
  # back at CONT. Only this test's own sshd, by the pid file it wrote.
  defp signal(c, host, sig) do
    pid = c.dir |> Path.join("sshd-#{host}/sshd.pid") |> File.read!() |> String.trim()
    {_, 0} = System.cmd(program!(:kill), ["-#{sig}", pid])
    :ok
  end

  # F-623, `Pool.tla`'s `WsUnitsOwn`: the plug asks with the app's `pool_units:`, not its
  # `units:` (the workstation's one slot here), so a run granted host a holds no unit of the
  # workstation's, and a local heavy run takes its one slot while the pool run runs.
  test "WsUnitsOwn: a pool run granted a remote member leaves the workstation's slot free", c do
    beat(c, "a", free_cores: 8)
    t = Task.async(fn -> wrapped(c, "toolu_u1", waits_on_a(c, "suite")) end)

    assert {:ok, _} = await_row(c, "run-toolu_u1-1", &(&1.state == "running"))
    assert %{host: "a", lease: fence} = row(c, "run-toolu_u1-1")

    assert %{host: "a", units: units} =
             Enum.find(Scheduler.leases(c.scheduler), &(&1.id == fence))

    assert units == %{}

    local = %{id: "l1", class: :heavy, module: "m", units: %{"slot" => 1}, holder: {"job", "l1"}}
    assert {:ok, %{units: %{"slot" => 1}}} = Scheduler.request(c.scheduler, local)

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "on #{c.dir}/a/"
  end

  test "PoolGrant, Place: an unpinned run goes to the host the ranking puts first, and the wrapper gets its end",
       c do
    beat(c, "b", free_cores: 8)

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_p1", ": suite; echo \"on $PWD\"")
    assert out =~ "caf-run: started on b (job run-toolu_p1-1)\n"
    assert out =~ "on #{c.dir}/b/"
    assert %{host: "b", state: "exited", run: "run-toolu_p1"} = row(c, "run-toolu_p1-1")
    assert {:ok, %{id: "run-toolu_p1-1"}} = Jobs.result(c.jobs, "run-toolu_p1")
    # F-369's new-1: a pool run is a job wherever it goes, so its time is kept.
    assert [%{host: "b", job: "run-toolu_p1-1", ended: "exited"}] = Jobs.history(c.jobs, "suite")
  end

  test "Refuse: a placement refused after the grant is asked again, and runs on the other host",
       c do
    beat(c, "b", free_cores: 8)
    TestSshd.stop(c.sshd["b"])
    t = Task.async(fn -> wrapped(c, "toolu_p2", ": suite; echo \"on $PWD\"") end)

    # The first grant goes to b, whose placement finds it away; once b's beat is gone the run
    # is granted a.
    assert {:ok, _} = await_row(c, "run-toolu_p2-1", &(&1.state == "refused"))
    assert %{host: "b", reason: "host_away"} = row(c, "run-toolu_p2-1")
    no_beat(c, "b")

    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    # F-629: the stage and the host are said before the ask again.
    assert out =~ "caf-run: run-toolu_p2-1 on b: ssh failed (placement:host_away); wait\n"
    assert out =~ "caf-run: run-toolu_p2-1 placement host_away; asking the pool again\n"
    assert out =~ ~r/caf-run: started on a \(job run-toolu_p2-\d+\)\n/
    assert out =~ "on #{c.dir}/a/"

    {:ok, %{id: last}} = Jobs.result(c.jobs, "run-toolu_p2")
    rows = Enum.filter(Jobs.rows(c.jobs), &(&1.run == "run-toolu_p2"))

    assert [%{id: ^last, host: "a", state: "exited"}] =
             Enum.reject(rows, &(&1.state == "refused"))

    assert Enum.all?(rows -- [row(c, last)], &(&1.host == "b" and &1.reason == "host_away"))
  end

  # F-1015: under the tag `no_reply`, no start of a job on b reaches it: ssh ends 255, with no reply.
  # It is cut at ssh, not at dtach: where the tests run as `caf`, `Hosts` takes the programs a pool
  # host publishes, and no program of the test's own `bin`.
  defp no_reply(ssh, dir) do
    path = Path.join(dir, "ssh-no-reply")

    File.write!(path, """
    #!#{program!(:sh)}
    case "$*" in *caf-job*) exit 255 ;; esac
    exec "#{ssh}" "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  @tag :no_reply
  test "PoolFence: a start with no reply never ran, and the run asks again and goes to the other host",
       c do
    beat(c, "b", free_cores: 8)
    command = ": suite; echo ran >> '#{c.dir}/ran'; echo \"on $PWD\""

    # b keeps its fresh beat: only the mark keeps the second grant off it.
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_n1", command)
    assert out =~ "caf-run: run-toolu_n1-1 on b: start failed (start); wait\n"
    assert out =~ "caf-run: run-toolu_n1-1 start not_held; asking the pool again\n"
    assert out =~ "caf-run: started on a (job run-toolu_n1-2)\n"
    refute out =~ " last b "
    assert File.read!(Path.join(c.dir, "ran")) == "ran\n"
    assert %{host: "b", state: "refused", lease: one} = row(c, "run-toolu_n1-1")
    assert %{host: "a", state: "exited", lease: two} = row(c, "run-toolu_n1-2")
    # KeepsTime: both asks carry the time of the run's first one.
    leases = Map.new(Scheduler.leases(c.scheduler), &{&1.id, &1.asked_at})
    assert leases[one] == leases[two]
  end

  @tag :no_reply
  test "a run whose last grant never started says so when its wait is over", c do
    no_beat(c, "a")
    wait = "CAF_RUN_WAIT=#{div(scaled(15_000), 1000)}"

    # b takes no grant after the first, since it has no newer beat, so the `Scheduler` ends the wait.
    assert {:ok, %{status: 75, output: out}} = wrapped(c, "toolu_n2", ": suite; echo no", wait)
    assert out =~ "caf-run: run-toolu_n2-1 start not_held; asking the pool again\n"
    assert out =~ ~r/^caf-run: run-toolu_n2-2 last b not started within \d+ ms$/m
    assert out =~ "caf-run: not run: the lease was refused (caller_gone)"
  end

  test "Regrant: a run whose host goes quiet and expires is asked again under its next job id, and the older job is stopped",
       c do
    beat(c, "a", free_cores: 8)
    on_exit(fn -> signal(c, "a", "CONT") end)
    t = Task.async(fn -> wrapped(c, "toolu_l1", waits_on_a(c, "suite")) end)

    assert {:ok, _} = await_row(c, "run-toolu_l1-1", &(&1.state == "running"))
    assert %{host: "a"} = row(c, "run-toolu_l1-1")
    signal(c, "a", "STOP")
    expire_all_but(c, "b")

    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "caf-run: run-toolu_l1-1 lost on a; asking the pool again\n"
    assert out =~ "caf-run: started on b (job run-toolu_l1-2)\n"
    assert out =~ "on #{c.dir}/b/"
    %{lease: newer} = row(c, "run-toolu_l1-2")
    assert {:ok, %{id: "run-toolu_l1-2"}} = Jobs.result(c.jobs, "run-toolu_l1")

    # The host comes back with the older job still running there: it is stopped, since the newer
    # was sent (F-913), and its end is its row's, stale.
    signal(c, "a", "CONT")
    assert {:ok, %{state: "canceled", stale: ^newer}} = await_row(c, "run-toolu_l1-1", & &1.stale)
    assert {:ok, %{id: "run-toolu_l1-2"}} = Jobs.result(c.jobs, "run-toolu_l1")
  end

  # F-913, `LostJob.tla`: a run on host a, which goes quiet and expires, so the run asks again as
  # its job 2. `finish` ends its command on a, once the test wrote `go`.
  defp lose_on_a(c, id, finish, env \\ "") do
    beat(c, "a", free_cores: 8)
    on_exit(fn -> signal(c, "a", "CONT") end)
    command = waits_on_a(c, "suite; echo first") <> "; " <> finish
    t = Task.async(fn -> wrapped(c, id, command, env) end)
    job = "run-#{id}-1"

    assert {:ok, %{host: "a"}} = await_row(c, job, &(&1.state == "running"))
    log = fn -> Jobs.log(c.jobs, job, 0) end
    assert {:ok, _} = TestHost.await(log, &(&1.text == "first\n"), scaled(20_000))
    signal(c, "a", "STOP")
    {t, job}
  end

  defp times(out, text), do: length(String.split(out, text)) - 1

  # F-969: host a is kept for the whole run, and the small one behind it hears so.
  @tag say: 200, whole_after: 1
  test "the waiting lines of a whole run and of one kept off its host name both", c do
    no_beat(c, "b")
    said = &Path.join(c.dir, "said-" <> &1)
    beat(c, "a", free_cores: 8)
    # Another agent's work, as the host of a run's own copy is passed over.
    other = %{id: "other", class: :heavy, module: "m", units: %{}, holder: {"until_go", "x"}}
    other = Map.merge(other, %{where: :pool, needs: %{}, key: nil})
    assert {:ok, %{host: "a"}} = Scheduler.request(c.scheduler, other)

    ask = fn id, command ->
      t = Task.async(fn -> wrapped(c, id, command, "exec >'#{said.(id)}' 2>&1;") end)
      assert {:ok, _} = queued(c, ["job:run-#{id}-1"])
      t
    end

    whole = ask.("toolu_t2", ": all; echo all")
    Agent.update(c.world, &%{&1 | now: &1.now + 1})
    small = ask.("toolu_t3", ": suite; echo small")

    for {id, why} <- [
          {"toolu_t2", "a full: takes no new run until this one starts"},
          {"toolu_t3", "a kept for job:run-toolu_t2-1, which needs the whole host"}
        ] do
      line = ~r/waited \d+ s: the queue read its request at position \d+; #{why}\n/
      read = fn -> File.read(said.(id)) end
      assert {:ok, _} = TestHost.await(read, &(&1 =~ line), scaled(20_000))
    end

    File.write!(Path.join(c.dir, "go"), "")
    for t <- [whole, small], do: assert({:ok, %{status: 0}} = Task.await(t, scaled(60_000)))
  end

  @tag pool_units: %{"slot" => 1}, say: 200
  test "Back: a run whose lost job holds the unit its request waits for says so, and follows that job again",
       c do
    # The wrapper writes to a file, so the test sees the line as soon as it is said.
    said = Path.join(c.dir, "said")
    {t, job} = lose_on_a(c, "toolu_g1", "exit 3", "exec >'#{said}' 2>&1;")
    expire_all_but(c, "b")

    # Host b is free, but the one slot is the lost job's own.
    assert {:ok, _} = await_row(c, "run-toolu_g1-2", &(&1.state == "asked"))
    assert {:ok, _} = queued(c, ["job:run-toolu_g1-2"])

    waits =
      ~r/caf-run: run-toolu_g1-2 waited \d+ s: the queue read its request at position 1; the run's own lost job #{job} on a holds slot\n/

    assert {:ok, _} = TestHost.await(fn -> File.read(said) end, &(&1 =~ waits), scaled(20_000))

    # The host answers its reads and still sends no beat: its lease keeps the lost mark.
    signal(c, "a", "CONT")
    assert {:ok, _} = await_row(c, "run-toolu_g1-2", &(&1.reason == "withdrawn"))
    assert {:ok, %{state: "running"}} = await_row(c, job, &(&1.late == nil))
    assert %{lost_at: at, released_at: nil} = lease(c, "job:" <> job)
    assert is_integer(at)
    File.write!(Path.join(c.dir, "go"), "")

    assert {:ok, %{status: 3}} = Task.await(t, scaled(60_000))
    out = File.read!(said)
    assert times(out, "caf-run: #{job} lost on a; asking the pool again\n") == 1
    assert times(out, "caf-run: following #{job} on a again\n") == 1

    # Its log goes on from where it stopped, and nothing ran on b.
    assert {times(out, "first\n"), times(out, "on #{c.dir}/a/")} == {1, 1}
    refute out =~ "started on b"
    assert {:refused, {:no_job, _}} = Jobs.row(c.jobs, "run-toolu_g1-3")
    assert {:ok, %{id: ^job, code: 3, stale: nil}} = Jobs.result(c.jobs, "run-toolu_g1")
  end

  # F-924, `ScriptCut.tla`'s Mark: the end of the wrapper would end the request's place.
  @tag pool_units: %{"slot" => 1}, follow: true
  test "PlaceIsKept: a run that asks the pool again reads queued and is not marked cut", c do
    {t, job} = lose_on_a(c, "toolu_g9", "exit 3")
    id = "run-toolu_g9"
    {:ok, %{caller: caller}} = Runs.Follow.row(c.follow, id)
    called = fn -> Runs.Follow.called(c.follow, [caller]) end
    assert {:ok, _} = TestHost.await(called, &match?([%{state: "sent"}], &1), scaled(20_000))
    expire_all_but(c, "b")

    assert {:ok, _} = queued(c, ["job:#{id}-2"])
    assert {:ok, [%{id: ^id, state: "queued", said: :open}]} = called.()
    assert {:ok, %{state: "sent", job: asked}} = Runs.Follow.row(c.follow, id)
    assert asked == id <> "-2"
    assert Runs.Follow.mark_cut(c.follow, [caller]) == {:refused, {:queued, [id]}}
    assert {:ok, %{cut_at: nil}} = Runs.Follow.row(c.follow, id)

    # The lost job is the run's again, so nothing waits in the queue for it.
    signal(c, "a", "CONT")
    assert {:ok, _} = TestHost.await(called, &match?([%{state: "sent"}], &1), scaled(20_000))
    assert {:ok, %{job: ^job}} = Runs.Follow.row(c.follow, id)
    assert :ok = Runs.Follow.mark_cut(c.follow, [caller])
    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 3}} = Task.await(t, scaled(60_000))
  end

  test "EndUnread: a lost job that ended while nobody listened gives its whole log and its exit",
       c do
    no_beat(c, "b")
    {t, job} = lose_on_a(c, "toolu_g2", "echo x > '#{c.dir}/ended'; exit 3")
    expire_all_but(c, "b")
    no_beat(c, "b")
    assert {:ok, _} = await_row(c, "run-toolu_g2-2", &(&1.state == "asked"))

    File.write!(Path.join(c.dir, "go"), "")
    ended = fn -> {:ok, File.exists?(Path.join(c.dir, "ended"))} end
    assert {:ok, true} = TestHost.await(ended, & &1, scaled(20_000))
    signal(c, "a", "CONT")

    assert {:ok, %{status: 3, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "caf-run: following #{job} on a again\n"
    assert {times(out, "first\n"), times(out, "on #{c.dir}/a/")} == {1, 1}
    refute out =~ "unread"
    assert %{state: "refused"} = row(c, "run-toolu_g2-2")
  end

  test "a run whose read of its lost job is killed reads it again, and follows that job", c do
    no_beat(c, "b")
    {t, job} = lose_on_a(c, "toolu_g5", "exit 3")
    expire_all_but(c, "b")
    no_beat(c, "b")
    assert {:ok, _} = await_row(c, "run-toolu_g5-2", &(&1.state == "asked"))

    # Host a answers nothing, so a read of it is under way for its whole bound.
    assert {:ok, reader} = TestHost.await(&lost_reader/0, &is_pid/1, scaled(20_000))
    ref = Process.monitor(reader)
    Process.exit(reader, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, scaled(5_000)

    signal(c, "a", "CONT")
    assert {:ok, _} = await_row(c, "run-toolu_g5-2", &(&1.reason == "withdrawn"))
    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 3, output: out}} = Task.await(t, scaled(60_000))
    assert times(out, "caf-run: following #{job} on a again\n") == 1
  end

  # The process that reads a lost job for its run, by the function it runs: it has no name.
  defp lost_reader do
    reader? = fn pid ->
      case Process.info(pid, :backtrace) do
        {:backtrace, text} -> text =~ "-read_lost/1-fun-"
        nil -> false
      end
    end

    {:ok, Enum.find(Process.list() -- [self()], reader?)}
  end

  test "a run that went back and lost its host once more asks the pool again", c do
    no_beat(c, "b")
    {t, job} = lose_on_a(c, "toolu_g3", "exit 3")
    expire_all_but(c, "b")
    no_beat(c, "b")
    assert {:ok, _} = await_row(c, "run-toolu_g3-2", &(&1.state == "asked"))
    signal(c, "a", "CONT")
    assert {:ok, _} = await_row(c, "run-toolu_g3-2", &(&1.reason == "withdrawn"))
    assert {:ok, _} = await_row(c, job, &(&1.late == nil))

    # Its lease still has the mark, so the first read that fails loses it.
    signal(c, "a", "STOP")
    assert {:ok, _} = await_row(c, "run-toolu_g3-3", &(&1.state == "asked"))
    beat(c, "b")

    assert {:ok, %{status: 3, output: out}} = Task.await(t, scaled(60_000))
    assert times(out, "caf-run: #{job} lost on a; asking the pool again\n") == 2
    assert times(out, "caf-run: following #{job} on a again\n") == 1
    assert out =~ "caf-run: started on b (job run-toolu_g3-3)\n"

    # Its newest job was sent, so the older one is stopped once its host is back.
    signal(c, "a", "CONT")
    assert {:ok, %{state: "canceled"}} = await_row(c, job, & &1.stale)
    assert {:ok, %{id: "run-toolu_g3-3"}} = Jobs.result(c.jobs, "run-toolu_g3")
  end

  # F-920, `LostJob.tla`'s `LostWaits`: the job died, so nothing of it runs beside the new one.
  test "a lost job that died with no exit is not gone back to: the run goes on with its new job",
       c do
    {t, job} = die_on_a(c, "toolu_g4")
    signal(c, "a", "CONT")
    assert {:ok, _} = await_row(c, job, &(&1.state == "lost"))
    goes_on_b(c, t, "toolu_g4")
  end

  test "LostIsGiven: a run whose new job is never sent ends lost, as its older job did", c do
    {t, job} = die_on_a(c, "toolu_g7")
    signal(c, "a", "CONT")
    assert {:ok, _} = await_row(c, job, &(&1.state == "lost"))
    assert {:ok, :none} = Jobs.result(c.jobs, "run-toolu_g7")
    assert {:ok, :withdrawn} = Jobs.withdraw(c.jobs, "run-toolu_g7-2")
    beat(c, "b")

    assert {:ok, %{status: 69, output: out}} = Task.await(t, scaled(60_000))
    refute out =~ "started on b"
    assert out =~ "caf-run: the run on pool has no end (lost)"
    assert {:ok, %{late: "told"}} = await_row(c, job, &(&1.late == "told"))
    assert {:ok, %{id: ^job}} = Jobs.result(c.jobs, "run-toolu_g7")
  end

  test "a lost job read `lost` before its run hears so is not gone back to either", c do
    {t, job} = die_on_a(c, "toolu_g6")

    # The run's own read is held, so the start of its new job is what it hears first.
    assert {:ok, reader} = TestHost.await(&lost_reader/0, &is_pid/1, scaled(20_000))
    :erlang.suspend_process(reader)
    signal(c, "a", "CONT")

    # `Jobs` may have read the job by itself already, and then refuses this read as ended.
    Jobs.settle(c.jobs, job)
    assert {:ok, _} = await_row(c, job, &(&1.state == "lost"))
    goes_on_b(c, t, "toolu_g6")
  end

  # A run whose job on the quiet host a died with no exit, while the run waits for its job 2.
  defp die_on_a(c, id) do
    no_beat(c, "b")
    kill = ~s(case "$PWD" in '#{c.dir}/a/'*\) kill -KILL 0 ;; esac; exit 3)
    {t, job} = lose_on_a(c, id, kill)
    socket = Path.join([c.dir, "a", "jobs", job <> ".sock"])
    assert File.exists?(socket)
    expire_all_but(c, "b")
    no_beat(c, "b")
    assert {:ok, _} = await_row(c, "run-#{id}-2", &(&1.state == "asked"))
    File.write!(Path.join(c.dir, "go"), "")

    # Host a may answer only once the job reads dead: its holder removes the socket a moment after
    # the job's processes died, and a job still read alive is gone back to, rightly.
    gone = fn -> if File.exists?(socket), do: :held, else: {:ok, :gone} end
    assert {:ok, :gone} = TestHost.await(gone, scaled(20_000))
    {t, job}
  end

  defp goes_on_b(c, t, id) do
    assert %{state: "asked"} = row(c, "run-#{id}-2")
    beat(c, "b")
    assert {:ok, %{status: 3, output: out}} = Task.await(t, scaled(60_000))
    refute out =~ "caf-run: following"
    assert out =~ "caf-run: started on b (job run-#{id}-2)\n"
    %{lease: newer} = row(c, "run-#{id}-2")
    assert %{state: "lost", late: "stale", stale: ^newer} = row(c, "run-#{id}-1")
    assert {:ok, %{id: last, code: 3}} = Jobs.result(c.jobs, "run-#{id}")
    assert last == "run-#{id}-2"
  end

  # Far past the plug's away bound of 300 ms, at which nothing may end.
  @subject_past_away 2_000

  test "a pool run is not ended at the away bound: it waits for its job's answer", c do
    no_beat(c, "b")
    t = Task.async(fn -> wrapped(c, "toolu_w1", waits_on_a(c, "suite")) end)

    assert {:ok, _} = await_row(c, "run-toolu_w1-1", &(&1.state == "running"))
    TestSshd.stop(c.sshd["a"])

    # Its log reads fail far past the plug's 300 ms away bound, and its lease holds: no end.
    assert Task.yield(t, @subject_past_away) == nil
    assert %{state: "running"} = row(c, "run-toolu_w1-1")

    # Its lease lost, it is asked again on b, and the wrapper gets that end.
    expire_all_but(c, "b")
    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    refute out =~ "host_away"
    assert out =~ "caf-run: run-toolu_w1-1 lost on a; asking the pool again\n"
    assert out =~ "caf-run: started on b (job run-toolu_w1-2)\n"
    File.write!(Path.join(c.dir, "go"), "")
  end

  # F-923: the runs' asks name no copy, so the grant looks at the host's room alone.
  test "two pool runs of one worktree and commit run on one host at once, in two copies", c do
    no_beat(c, "b")
    beat(c, "a", free_cores: 8)

    runs =
      for id <- ~w(toolu_w1 toolu_w2),
          do: Task.async(fn -> wrapped(c, id, waits_on_a(c, "suite")) end)

    for id <- ~w(run-toolu_w1-1 run-toolu_w2-1),
        do: assert({:ok, _} = await_row(c, id, &(&1.state == "running")))

    assert ["+copy-1", "+copy-2"] =
             for(id <- ~w(run-toolu_w1-1 run-toolu_w2-1), do: row(c, id).copy) |> Enum.sort()

    File.write!(Path.join(c.dir, "go"), "")
    for run <- runs, do: assert({:ok, %{status: 0}} = Task.await(run, scaled(60_000)))
  end

  # F-653, `Schedule.tla`'s shape "Pool" and `PooledKeepsPlace`: a pool run under a place key
  # whose wait ends keeps its place, as a local run does, and one with no key says it kept none.
  # No member beats, so each request waits for its lease; the clock moves between the asks, so
  # the later run first asked after the kept one.
  @tag pool_units: %{"slot" => 1}
  test "PooledKeepsPlace: a pool run's ended wait keeps its place, and its ask again goes first",
       c do
    no_beat(c, "a")
    no_beat(c, "b")
    key = "CAF_RUN_PLACE=fix-1.suite-1"

    assert {:ok, %{status: 75, output: none}} =
             wrapped(c, "toolu_k0", ": suite; echo k0", "CAF_RUN_WAIT=1")

    assert none =~
             "caf-run: not run: the lease was refused (caller_gone); its place was not kept " <>
               "(no --place); try again after "

    refute none =~ "its place is kept"

    assert {:ok, %{status: 75, output: out}} =
             wrapped(c, "toolu_k1", ": suite; echo k1", "#{key} CAF_RUN_WAIT=1")

    assert out =~ "caf-run: not run: the lease was refused (caller_gone); try again after "

    assert out =~
             ~r/caf-run: its place is kept until \S+Z for an ask with --place fix-1\.suite-1\n/

    assert %{place: "fix-1.suite-1", reason: "caller_gone"} = lease(c, "job:run-toolu_k1-1")
    assert %{state: "refused", reason: "caller_gone"} = row(c, "run-toolu_k1-1")

    tick(c)

    later =
      Task.async(fn -> wrapped(c, "toolu_k2", waits_on_a(c, "suite"), "CAF_RUN_WAIT=60") end)

    assert {:ok, _} = queued(c, ["job:run-toolu_k2-1"])
    tick(c)

    again =
      Task.async(fn ->
        wrapped(c, "toolu_k3", waits_on_a(c, "suite"), "#{key} CAF_RUN_WAIT=60")
      end)

    assert {:ok, _} = queued(c, ["job:run-toolu_k2-1", "job:run-toolu_k3-1"])

    # One member beats again. The one slot is one run's at a time, so the first grant tells the
    # order: the run asked again under the key, ordered by the first ask's time.
    beat(c, "a", free_cores: 8)
    assert {:ok, _} = await_row(c, "run-toolu_k3-1", &(&1.state == "running"))
    assert %{state: "asked"} = row(c, "run-toolu_k2-1")
    # It took the kept place: its row holds the count, one more.
    assert %{kept: 1, outcome: "granted"} = lease(c, "job:run-toolu_k3-1")

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 0, output: first}} = Task.await(again, scaled(60_000))
    assert first =~ "on #{c.dir}/a/"
    assert {:ok, %{status: 0}} = Task.await(later, scaled(60_000))
  end

  # F-653: the `Scheduler` ends a pool run's wait a little late, as under load, when its write
  # of the kept place is slow. The job waits for the lease past the wait, so the wrapper still
  # reads the `Scheduler`'s own refusal and kept place, not the job's `unanswered`.
  test "a pool run's wait that the Scheduler ends late still reads its refusal and kept place",
       c do
    no_beat(c, "a")
    no_beat(c, "b")

    t =
      Task.async(fn ->
        wrapped(c, "toolu_k4", ": suite", "CAF_RUN_PLACE=fix-1.suite-4 CAF_RUN_WAIT=4")
      end)

    assert {:ok, _} = queued(c, ["job:run-toolu_k4-1"])
    :ok = :sys.suspend(c.scheduler)

    assert {:ok, _} =
             TestHost.await(
               fn -> {:ok, elem(Process.info(c.scheduler, :messages), 1)} end,
               fn m -> Enum.any?(m, &match?({:deadline, _}, &1)) end,
               scaled(20_000)
             )

    # The wait is over and the `Scheduler` has not ended it. The hold is the lateness under
    # test, inside the job's 2 s past the wait; before F-653 the job answered by now.
    Process.sleep(500)
    :ok = :sys.resume(c.scheduler)

    assert {:ok, %{status: 75, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "caf-run: not run: the lease was refused (caller_gone); try again after "

    assert out =~
             ~r/caf-run: its place is kept until \S+Z for an ask with --place fix-1\.suite-4\n/

    refute out =~ "unanswered"
    assert %{state: "refused", reason: "caller_gone"} = row(c, "run-toolu_k4-1")
  end

  # The world's clock a second on, so a request asked now is asked after the earlier ones.
  defp tick(c), do: Agent.update(c.world, &%{&1 | now: &1.now + 1_000})

  defp lease(c, request),
    do: Enum.find(Scheduler.leases(c.scheduler), &(&1.request_id == request))

  # The `Scheduler` lists no queued pool request (its `waiting/1` counts units, and a pool
  # request holds none), so the test reads its queue until `ids` are all in it.
  defp queued(c, ids) do
    TestHost.await(
      fn -> {:ok, Enum.map(state_of(c.scheduler).entries, & &1.req.id)} end,
      fn queue -> Enum.all?(ids, &(&1 in queue)) end,
      scaled(20_000)
    )
  end

  # F-465: the operator holds the run's host and asks its work to end. The wrapper hears the
  # run's end as lost held, and the run is not asked again.
  test "a run whose host is held with end ends lost held, not asked again", c do
    no_beat(c, "b")
    t = Task.async(fn -> wrapped(c, "toolu_h1", waits_on_a(c, "suite")) end)

    assert {:ok, _} = await_row(c, "run-toolu_h1-1", &(&1.state == "running"))
    assert {:ok, :held} = Scheduler.hold_host(c.scheduler, "a", "the operator's", end: true)

    assert {:ok, %{status: 69, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "(lost held)"
    refute out =~ "asking the pool again"
    assert {:ok, %{state: "canceled"}} = await_row(c, "run-toolu_h1-1", &(&1.state == "canceled"))
    assert [_one] = Enum.filter(Jobs.rows(c.jobs), &(&1.run == "run-toolu_h1"))
  end

  test "a pool run with a database gets its clone on the granted host", c do
    no_beat(c, "a")
    sql = "SELECT current_database() FROM pg_tables WHERE tablename = 'one'"
    command = ~s(: dbsuite; #{program!(:psql)} -X -A -t -c "#{sql}")

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_d1", command)
    assert out =~ "caf-run: started on b (job run-toolu_d1-1)\n"
    assert out =~ ~r/^caf_[0-9a-f]{8}_job_run-toolu_d1-1$/m
  end

  # F-629, `RemotePlace.tla`'s `StatedEnd`: a job granted host b that ends before its command
  # ran there says at which stage, on which host, and how what that stage printed ends, before
  # the wrapper's own end line. Its row keeps the reason with that tail.
  for {stage, file, reason, tail} <- [
        {"setup", "fail-exit", "setup:app_alpha:exit_3", "npm error 404 Not Found"},
        {"setup", "fail-status", "setup:app_alpha:status_137", "Killed: out of memory"}
      ] do
    test "StatedEnd: #{file} in the setup step ends the run refused #{reason}, its tail said",
         c do
      File.write!(Path.join(c.wt, unquote(file)), "")
      stated(c, "toolu_f_#{unquote(file)}", unquote(stage), unquote(reason), unquote(tail))
    end
  end

  # F-647: the host side ends 255, as when ssh loses its connection, after a line of output and
  # with no verdict. The end line and the note carry the number, and the tail carries the line.
  # The cut keeps the copy's turn for the step's window. A run that has that copy waits for it
  # within its own wait (F-746), and once that runs out is refused `turn_held` with the run that
  # holds it and the time it is free by. A run that has no copy yet takes another one (F-923).
  test "StatedEnd: a setup side that ends 255 says its status and tail; a rerun names its until",
       c do
    File.write!(Path.join(c.wt, "fail-cut"), "")
    reason = "setup:app_alpha:status_255"
    stated(c, "toolu_f_ssh", "setup", reason, "Connection to b closed", "wait")

    File.rm!(Path.join(c.wt, "fail-cut"))
    job = "run-toolu_f_ssh2-1"
    assert {:ok, "+copy-1"} = has_copy(c, "run-toolu_f_ssh2", "+copy-1")
    asked = System.os_time(:millisecond)

    assert {:ok, %{status: 75, output: out}} =
             wrapped(c, "toolu_f_ssh2", ": suite", "CAF_RUN_WAIT=2")

    assert System.os_time(:millisecond) - asked >= 2_000
    held = ~r/^caf-run: not run \(turn_held by run-toolu_f_ssh-1 until (\S+)\)$/m
    assert [_, until] = Regex.run(held, out)

    assert out =~
             "caf-run: #{job} on b: sync failed (turn_held by run-toolu_f_ssh-1 until #{until}); wait\n"

    # The window is the step's timeout (30 s here) and its lock wait, from the cut step's send.
    {:ok, at, 0} = DateTime.from_iso8601(until)
    assert DateTime.to_unix(at, :millisecond) > asked + 20_000
    refute out =~ "started on"

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f_ssh3", ": suite")
    refute out =~ "turn_held"
    assert %{state: "exited", copy: "+copy-2"} = row(c, "run-toolu_f_ssh3-1")
  end

  # F-651, `CopySetup.tla`'s `LoseStatus`: the side's outer shell is killed on the host, and the
  # step goes on to write its marker and print `caf-setup: ran`. ssh ends 255 with that line
  # last. The step is done: the run starts, and the turn goes back, so a rerun at once is not
  # refused `turn_held`. Its marker holds the digest, so its step is skipped.
  test "a setup side whose status is lost after its verdict reads as ran; a rerun is not held",
       c do
    no_beat(c, "a")
    File.write!(Path.join(c.wt, "fail-ssh"), "")

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f_lost", ": suite")
    assert File.exists?(Path.join(c.dir, "outer-killed"))
    assert out =~ "caf-run: started on b (job run-toolu_f_lost-1)\n"
    refute out =~ "not run"

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f_lost2", ": suite")
    assert out =~ "caf-run: started on b (job run-toolu_f_lost2-1)\n"
    refute out =~ "turn_held"
  end

  # Run `run` picked `copy` on host b before its first job, once the run before it gave it back.
  defp has_copy(c, run, copy) do
    given = fn -> if Enum.all?(holds(c), &(&1.state in ~w(done ended))), do: {:ok, :given} end
    assert {:ok, :given} = TestHost.await(given, scaled(20_000))
    Jobs.hold(c.jobs, run, %{host: "b", project: "p"}, [copy])
  end

  defp holds(c) do
    db = state_of(c.jobs).db
    for r <- Jobs.rows(c.jobs), h = Jobs.Holds.get(db, r.run, r.host), do: h
  end

  # F-746: the turn of a run's own copy that another holds is waited on within the run's wait, on
  # `Copies`' answer when it frees, and the run asks the pool again and runs.
  test "a pool run whose copy's turn is held waits for its release, then runs", c do
    no_beat(c, "a")
    assert {:ok, "+copy-1"} = has_copy(c, "run-toolu_f_turn", "+copy-1")
    where = %{host: "b", project: "p", copy: "+copy-1", kind: "jobs", name: "hold", run: "hold"}
    {:ok, ctx} = Copies.Held.context(%{hosts: c.on, copies: c.copies}, where, 5_000)
    assert {:ok, :taken} = Copies.take(c.copies, ctx.copy, "hold")
    t = Task.async(fn -> wrapped(c, "toolu_f_turn", ": suite") end)
    waiting = fn -> if state_of(c.copies).waiters != %{}, do: {:ok, :waiting} end
    assert {:ok, :waiting} = TestHost.await(waiting, scaled(20_000))
    assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "hold")

    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "caf-run: run-toolu_f_turn-1 on b: sync failed (turn_held by hold); wait\n"
    assert out =~ "caf-run: run-toolu_f_turn-1 turn free; asking the pool again\n"
    assert out =~ "caf-run: started on b (job run-toolu_f_turn-2)\n"
  end

  # F-1000, `Copy.tla`'s `sideExit`: the sync's reset ended on the host with its own status (the
  # tree's folder is a file there), so its host side has exited and holds no lock. The turn
  # goes back with the job's end: the run's next job runs at once, never `turn_held`.
  test "F-1000: a sync whose host side ended with its own status gives the turn back", c do
    group = Path.join([c.dir, "b", "copies", "p", "+copy-1"])
    File.mkdir_p!(group)
    File.write!(Path.join(group, "app_alpha"), "")
    stated(c, "toolu_f_known", "sync", "sync:git_reset", "app_alpha")
    File.rm!(Path.join(group, "app_alpha"))

    assert {:ok, "+copy-1"} = has_copy(c, "run-toolu_f_known2", "+copy-1")
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f_known2", ": suite")
    assert out =~ "caf-run: started on b (job run-toolu_f_known2-1)\n"
    refute out =~ "turn_held"
  end

  test "StatedEnd: a sync that fails on the granted host says its stage and tail", c do
    # The own tree's folder is a file on b, so the reset there cannot make it.
    group = Path.join([c.dir, "b", "copies", "p", "+copy-1"])
    File.mkdir_p!(group)
    File.write!(Path.join(group, "app_alpha"), "")
    stated(c, "toolu_f_sync", "sync", "sync:git_reset", "app_alpha")
  end

  test "StatedEnd: a start whose job folder cannot be made says its stage and tail", c do
    File.mkdir_p!(Path.join(c.dir, "b"))
    File.write!(Path.join([c.dir, "b", "jobs"]), "")
    stated(c, "toolu_f_start", "start", "host", "jobs")
  end

  # Granted b alone, the run ends `refused <reason>` (75) with nothing run; the notes before it
  # name the stage and host, and the last lines of what the stage printed.
  defp stated(c, id, stage, reason, tail, class \\ "final") do
    no_beat(c, "a")
    job = "run-#{id}-1"
    ran = Path.join(c.dir, "ran")

    assert {:ok, %{status: 75, output: out}} = wrapped(c, id, ~s(: suite; : > "#{ran}"))
    assert out =~ "caf-run: not run (#{reason})\n"
    assert out =~ "caf-run: #{job} on b: #{stage} failed (#{reason}); #{class}\n"
    assert out =~ ~r/^caf-run: #{job} on b: \| .*#{Regex.escape(tail)}/m
    refute out =~ "started on"
    refute File.exists?(ran)
    assert %{state: "refused", host: "b", reason: why} = row(c, job)
    assert why =~ tail
    api_example(stage, reason, out, why)
    out
  end

  # One exchange as a line the proof's reader finds in the run's log: the wrapper's stream and
  # exit for a pool run refused at `stage`, and its job row's reason. It starts a line of its
  # own, since ExUnit's progress dots end with no newline.
  defp api_example(stage, reason, out, why) do
    exchange = %{
      "name" => "pool run refused at #{stage}: #{reason}",
      "request" => "caf-run --pool heavy <id> fix-1 -- ': suite', granted b, #{stage} failing",
      "response" => %{"exit" => 75, "stream" => out, "row_reason" => why},
      "at" => "apps/caf_runs/test/remote_pool_test.exs"
    }

    IO.puts("\napi_example: " <> JSON.encode!(exchange))
  end

  test "an entry with a host keeps its path; the pool's entry rules", c do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: "toolu_h1"}
    line = &pre.(Map.put(event, :tool_input, %{"command" => &1}))
    assert {:allow, updated_input: %{"command" => pinned}} = line.(": pinned")
    assert pinned =~ "--host 'a' heavy"
    refute pinned =~ "--pool"
    assert {:allow, updated_input: %{"command" => pooled}} = line.(": suite")
    assert pooled =~ "--pool heavy"

    # A wrapper's `--pool` for a command the list does not send to the pool is refused.
    wrapper = Runs.wrapper(c.runs)
    sh = "cd '#{c.wt}' && '#{wrapper}' --pool heavy toolu_h2 fix-1 -- ': pinned'"

    assert {:ok, %{status: 75, output: out}} =
             Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(30_000))

    assert out =~ "caf-run: not run (bad_pool)\n"

    for {entry, reason} <- [
          {%{pool: true, host: "a"}, :pool_and_host},
          {%{pool: "yes"}, :pool},
          {%{db: %{template: ["m"], migrate: ["/bin/true"]}}, :db},
          {%{pool: true, db: %{template: ["/abs"], migrate: ["/bin/true"]}}, :db}
        ] do
      e = Map.merge(%{match: "^x", class: :heavy}, entry)
      assert {:refused, {:bad, :heavy, {^reason, 0}}} = Runs.heavy([e])
    end

    fields = %{"class" => "heavy", "id" => "t", "agent" => "fix-1", "pid" => "1"}
    fields = Map.merge(fields, %{"start" => "x", "cmd" => ": x", "cwd" => "/w"})

    assert {:refused, {:bad, :pool}} =
             Runs.ask(Map.merge(fields, %{"host" => "a", "pool" => "1"}))

    assert {:ok, %{pool: true, host: nil}} = Runs.ask(Map.put(fields, "pool", "1"))
  end
end
