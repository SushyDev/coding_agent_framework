defmodule CodingAgentFramework.RemotePoolSetup do
  @moduledoc """
  The setup the `RemotePool…Test` modules share (F-388), and the steps more than one of them
  takes: the agent's wrapper asks the plug for an unpinned heavy run, and the plug runs it as a
  job of the pool through `Jobs.run/6`. Two pool hosts, `a` and `b`, each a test sshd of the
  test's own (`TestSshd`) whose "host" is this machine, found by a `Hosts` of the test's own. The
  beats the `Scheduler` grants from, and its clock, are stand-ins the test sets.

  The tests are in several modules, since the tests of one module run one after another (F-1018).

      setup {CodingAgentFramework.RemotePoolSetup, :pool}
  """

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias CodingAgentFramework.{Copies, Host, Hosts, Jobs, Runs, Scheduler, Shell}

  @subject_short_timeout 1_000
  @subject_light_timeout 60_000
  alias CodingAgentFramework.{TestHost, TestPostgres, TestSshd}

  @gb 1_000_000_000

  @doc """
  An ExUnit setup. Tags: `no_reply`, no start of a job on b is answered; `start_timeout`, the
  plug's bound of a start in ms, before `scaled/1`; `no_facts`, no host's facts can be read;
  `copy_name`, the name of the run's copy; `follow`, `pool_units`, `say` and `whole_after`
  as the parts take them.
  """
  def pool(tags) do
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

    sshd =
      Map.new(sshd, fn {name, d} ->
        {name, update_in(d.host.reach, &gated(&1, dir, name, tags[:no_facts]))}
      end)

    if tags[:no_reply], do: File.write!(Path.join(dir, "no-reply-b"), "")

    pg = TestPostgres.start(Path.join(dir, "pg"))

    decl = fn name ->
      %{host: sshd[name].host, dir: Path.join(dir, name), env: [{"PATH", bin}], pool: true}
    end

    # Only b names a database server, so a run with `db:` can go only there.
    decls = %{"a" => decl.("a"), "b" => Map.put(decl.("b"), :postgres, pg.published)}
    hosts_dir = Path.join(dir, "hosts")

    hosts =
      start_supervised!(
        {Hosts,
         [hosts: decls, dir: hosts_dir, pool: %{revision: "r1"}, retry: 200] ++
           if(tags[:no_facts], do: [facts: Path.join(dir, "no-facts")], else: [])}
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
           lost: scaled(600_000),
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
        timeout: scaled(30_000),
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
         pool_lost: scaled(600_000)}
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
      %{
        match: ~r/^: either\b/,
        class: :heavy,
        pool: true,
        needs: %{whole: true, cores: 8, share: %{cores: 8, mem_per_core: 0}}
      },
      %{match: ~r/^: pinned\b/, class: :heavy, host: "a"},
      %{
        match: ~r/\A: light\b.*\z/,
        class: :light,
        pool: true,
        name: "light",
        timeout: @subject_light_timeout
      },
      %{
        match: ~r/\A: short\b.*\z/,
        class: :light,
        pool: true,
        name: "short",
        timeout: @subject_short_timeout
      },
      %{match: ~r/\A: local\b.*\z/, class: :light, name: "local", timeout: @subject_light_timeout}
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
      where: fn "fix-1", _cwd ->
        {:ok, %{project: "p", name: Map.get(tags, :copy_name, "fix-1"), worktree: wt}}
      end,
      away: 300,
      poll: 50,
      beat: 200,
      # The host ends a job at this bound by its own clock (`Jobs`' wrapper). Regrant's older job
      # waits for the test's `go`, written once the run went again on b, and a loaded host slows
      # those steps past 30 s (F-701).
      pool_timeout: scaled(30_000),
      lease_read: 300,
      start_timeout: scaled(Map.get(tags, :start_timeout, 5_000))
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

  # Each host's ssh goes through a program of the test's own, which cuts a call with ssh's own 255
  # while a file says so. `refuses-<host>`: every call. `no-reply-<host>` (F-1015, the tag
  # `no_reply` for b): the start of a job alone, so none reaches the host and none is answered. It
  # is cut at ssh, not at dtach: where the tests run as `caf`, `Hosts` takes the programs a pool
  # host publishes, and no program of the test's own `bin`.
  # Only a host reached as `caf` is asked for its facts. So with `no_facts` the entry names `caf`,
  # and the call logs in as this user all the same: ssh takes the first user it is given.
  defp gated({:ssh, ssh, to}, dir, name, no_facts) do
    path = Path.join(dir, "ssh-#{name}")
    [user, address] = String.split(to, "@", parts: 2)

    File.write!(path, """
    #!#{program!(:sh)}
    if [ -e '#{dir}/refuses-#{name}' ]; then exit 255; fi
    if [ -e '#{dir}/no-reply-#{name}' ]; then case "$*" in *caf-job*) exit 255 ;; esac; fi
    exec "#{ssh}" -l "#{user}" "$@"
    """)

    File.chmod!(path, 0o755)
    {:ssh, path, if(no_facts, do: "caf@" <> address, else: to)}
  end

  @doc """
  `host` answers nothing until `answers/2`. `:refuses`: each new call of it ends at once, as when
  its network refuses. `:hangs`: its sshd is stopped by STOP and still listens, so each call waits
  out its own bound, 10 s and more for a run to hear of its loss. One test in a module at most
  hangs, since those bounds add up.
  """
  def go_quiet(c, host, :refuses), do: File.write!(Path.join(c.dir, "refuses-#{host}"), "")

  def go_quiet(c, host, :hangs) do
    on_exit(fn -> signal(c, host, "CONT") end)
    signal(c, host, "STOP")
  end

  @doc "`host`, gone quiet either way, answers again."
  def answers(c, host) do
    File.rm(Path.join(c.dir, "refuses-#{host}"))
    signal(c, host, "CONT")
  end

  # Only this test's own sshd, by the pid file it wrote.
  defp signal(c, host, sig) do
    pid = c.dir |> Path.join("sshd-#{host}/sshd.pid") |> File.read!() |> String.trim()
    {_, 0} = System.cmd(program!(:kill), ["-#{sig}", pid])
    :ok
  end

  @doc """
  A fresh beat of `host` at the world's now: a Linux host of 4 free cores, or `more`.
  """
  def beat(c, host, more \\ []) do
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

  @doc "`host` has no beat any more."
  def no_beat(c, host), do: Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, host)})

  @doc """
  Every beat goes past its expiry, and `host` alone is beaten again: the others' leases are
  marked lost at the `Scheduler`'s next check.
  """
  def expire_all_but(c, host) do
    Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
    beat(c, host)
  end

  @doc """
  The call as Claude Code runs it once the policy rewrote it, in the agent's worktree.
  `env` goes before the wrapper's line, as a caller's `CAF_RUN_WAIT` or `CAF_RUN_PLACE` does.
  """
  def wrapped(c, id, command, env \\ "") do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    sh = "cd '#{c.wt}' && #{env} #{line}"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(90_000))
  end

  @doc """
  The job prints its copy's directory; on host a it first waits (bounded) for the test's `go`.
  """
  def waits_on_a(c, word) do
    wait = shell_until_file("#{c.dir}/go")
    ~s(: #{word}; case "$PWD" in '#{c.dir}/a/'*\) #{wait} ;; esac; echo "on $PWD")
  end

  @doc "The row of the job `id`."
  def row(c, id) do
    {:ok, row} = Jobs.row(c.jobs, id)
    row
  end

  @doc "Waits until the row of the job `id` is as `wanted` says."
  def await_row(c, id, wanted, timeout \\ scaled(20_000)),
    do: TestHost.await(fn -> Jobs.row(c.jobs, id) end, wanted, timeout)

  @doc """
  F-913, `LostJob.tla`: a run on host a, which goes quiet and expires, so the run asks again as
  its job 2. `finish` ends its command on a, once the test wrote `go`.
  """
  def lose_on_a(c, id, finish, quiet, env \\ "") do
    beat(c, "a", free_cores: 8)
    command = waits_on_a(c, "suite; echo first") <> "; " <> finish
    t = Task.async(fn -> wrapped(c, id, command, env) end)
    job = "run-#{id}-1"

    assert {:ok, %{host: "a"}} = await_row(c, job, &(&1.state == "running"))
    log = fn -> Jobs.log(c.jobs, job, 0) end
    assert {:ok, _} = TestHost.await(log, &(&1.text == "first\n"), scaled(20_000))
    go_quiet(c, "a", quiet)
    {t, job}
  end

  @doc """
  The process that reads a lost job for its run, by the function it runs: it has no name.
  """
  def lost_reader do
    reader? = fn pid ->
      case Process.info(pid, :backtrace) do
        {:backtrace, text} -> text =~ "-read_lost/1-fun-"
        nil -> false
      end
    end

    {:ok, Enum.find(Process.list() -- [self()], reader?)}
  end

  @doc "The lease row of `request`, or nil."
  def lease(c, request),
    do: Enum.find(Scheduler.leases(c.scheduler), &(&1.request_id == request))

  @doc """
  The `Scheduler` lists no queued pool request (its `waiting/1` counts units, and a pool
  request holds none), so the test reads its queue until `ids` are all in it.
  """
  def queued(c, ids) do
    TestHost.await(
      fn -> {:ok, Enum.map(state_of(c.scheduler).entries, & &1.req.id)} end,
      fn queue -> Enum.all?(ids, &(&1 in queue)) end,
      scaled(20_000)
    )
  end

  @doc """
  Granted b alone, the run ends `refused <reason>` (75) with nothing run; the notes before it
  name the stage and host, and the last lines of what the stage printed.
  """
  def stated(c, id, stage, reason, tail, class \\ "final") do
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
      "at" => "apps/caf_runs/test/support/remote_pool_setup.ex"
    }

    IO.puts("\napi_example: " <> JSON.encode!(exchange))
  end
end
