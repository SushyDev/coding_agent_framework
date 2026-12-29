defmodule CodingAgentFramework.RemoteRestartSetup do
  @moduledoc """
  The setup the `RemoteRestart…Test` modules share (F-414, `RemoteRun.tla`), and the steps more
  than one of them takes. The tree is the app's, in its order (the listener, the `Scheduler`,
  `Copies`, `Jobs`, the drain, under `rest_for_one`), started again on the same port and ledgers.
  Each host is a test sshd of the test's own (`TestSshd`): `box` takes the `--host` runs under its
  slot, and `a` is the one pool host, found by a `Hosts` of the test's own. Its beats are a
  stand-in the test sets.

  The tests are in several modules, since the tests of one module run one after another (F-1018).

      setup {CodingAgentFramework.RemoteRestartSetup, :restart}
  """

  import CodingAgentFramework.TestHost
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised: 1, start_supervised!: 1]

  alias CodingAgentFramework.{
    Copies,
    Host,
    Hosts,
    Jobs,
    Programs,
    Runs,
    Scheduler,
    Shell,
    TestSshd
  }

  @subject_drain_timeout 2_000

  @gb 1_000_000_000

  @doc "An ExUnit setup: the test's folder, worktree, hosts and policy. The tree is not started."
  def restart(_tags) do
    dir = test_dir()
    secret = runs_secret()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: git)
    File.write!(Path.join(wt, "a.txt"), "one\n")

    # The pool host's PATH holds what `Hosts` needs of it, as `caf_jobs`' pool test has it.
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- Hosts.needs(Host.local("x", "/bin/kill")),
        do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    File.ln_s!(Path.join(Path.dirname(program!(:kill)), "uname"), Path.join(bin, "uname"))

    box = TestSshd.start(Path.join(dir, "sshd-box"))
    a = TestSshd.start(Path.join(dir, "sshd-a"), name: "a")
    {:ok, remote} = Programs.new(box.host, programs().paths)
    decl = %{host: a.host, dir: Path.join(dir, "a"), env: [{"PATH", bin}], pool: true}

    hosts =
      start_supervised!(
        {Hosts,
         hosts: %{"a" => decl}, dir: Path.join(dir, "hosts"), pool: %{revision: "r1"}, retry: 200}
      )

    heavy = [
      %{match: ~r/^: pinned\b/, class: :heavy, host: "box"},
      %{match: ~r/^: suite\b/, class: :heavy, pool: true, name: "suite"}
    ]

    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)
    {:ok, work} = Jobs.Work.open(Path.join(dir, "jobs"))
    {:ok, world} = Agent.start_link(fn -> %{} end)
    tab = :ets.new(:parts, [:public])

    on = %{
      "box" => %{programs: remote, dir: Path.join(dir, "box")},
      "a" => %{hosts: hosts, dir: Path.join(dir, "a")}
    }

    %{dir: dir, wt: wt, runs: runs, work: work, world: world, tab: tab, on: on, secret: secret}
  end

  @doc "The process of the tree's part `key`, or nil."
  def part(tab, key) do
    case :ets.lookup(tab, key) do
      [{^key, pid}] -> pid
      [] -> nil
    end
  end

  # The node, its listener on `port`.
  defp start_tree(c, port) do
    find = &part(c.tab, &1)

    plug = [
      scheduler: fn -> find.(:scheduler) end,
      # The tree's units: a run on `box` takes its slot, and a pool run none (F-623).
      units: fn :heavy, _agent, _place -> {:ok, %{"slot" => 1}} end,
      pool_units: fn :heavy, _agent, _place -> {:ok, %{}} end,
      secret: c.secret,
      host: "ws",
      policy: c.runs,
      jobs: fn -> find.(:jobs) end,
      where: fn "fix-1", _cwd -> {:ok, %{project: "p", name: "fix-1", worktree: c.wt}} end,
      # `follow: false`: the plug follows no drain (F-418's test).
      drain: if(Map.get(c, :follow, true), do: fn -> find.(:drain) end),
      poll: 50,
      beat: 200,
      pool_timeout: scaled(30_000),
      say: Map.get(c, :say, 60_000),
      lease_read: 300
    ]

    listener =
      {Bandit,
       plug: {Runs.Plug, plug},
       ip: {127, 0, 0, 1},
       port: port,
       startup_log: false,
       thousand_island_options: [shutdown_timeout: scaled(20_000)]}

    scheduler = [
      db: Path.join(c.dir, "leases.db"),
      host: "ws",
      resources: %{"slot" => 1, {"slot", "box"} => 1},
      # "hold": the test's own lease on `box`'s slot, live while the table says so.
      holders: %{
        "job" => &Jobs.Work.states(c.work, &1),
        "hold" => each_key(fn _ -> if :ets.member(c.tab, :hold), do: :live, else: :ended end)
      },
      interval: 50,
      notify: Map.get(c, :notify, fn _cue -> :ok end),
      pool: [hosts: ["a"], beats: fn -> Agent.get(c.world, &Map.values/1) end, lost: 600_000]
    ]

    jobs = fn ->
      {Jobs,
       dir: Path.join(c.dir, "jobs"),
       copies: find.(:copies),
       hosts: c.on,
       on_late_end: fn _late -> :ok end,
       scheduler: find.(:scheduler),
       notify: &Scheduler.cue(find.(:scheduler), &1),
       interval: 100,
       pool_lost: 600_000}
    end

    copies = fn ->
      {Copies,
       dir: Path.join(c.dir, "copies"),
       programs: programs(),
       checkouts: %{"p" => "/src/app_alpha"}}
    end

    children = [
      # Its stop waits for its connections, so the port is free once the tree is stopped.
      child(c.tab, :listener, fn -> listener end, 25_000),
      child(c.tab, :scheduler, fn -> {Scheduler, scheduler} end),
      child(c.tab, :copies, copies),
      child(c.tab, :jobs, jobs),
      child(c.tab, :drain, fn -> {Runs.Drain, timeout: @subject_drain_timeout} end, 8_000)
    ]

    start = {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}

    with {:ok, sup} <- start_supervised(%{id: :tree, type: :supervisor, start: start}) do
      :ets.insert(c.tab, {:sup, sup})
      {:ok, sup}
    end
  end

  @doc """
  The node again on its port, once the old listener's socket is closed: a stopped listener's
  socket may close a moment after its supervisor reads it ended.
  """
  def tree(c, port), do: {:ok, _sup} = await(fn -> start_tree(c, port) end, scaled(10_000))

  @doc """
  The first start takes a port below the kernel's ephemeral range (32768 and up), so no
  outgoing connection of the test (an ssh, a curl) takes it while the node is down; one in
  use is tried again with another. The wrapper is written for it.
  """
  def first_tree(c, tries \\ 10) do
    port = 20_000 + :rand.uniform(12_000)

    case start_tree(c, port) do
      {:ok, _sup} ->
        :ok = Runs.prepare(c.runs, programs(), port, c.secret, say: Map.get(c, :say, 60_000))
        port

      {:error, _} when tries > 1 ->
        first_tree(c, tries - 1)
    end
  end

  defp child(tab, key, build, shutdown \\ 5_000),
    do: %{id: key, start: {__MODULE__, :start_part, [tab, key, build]}, shutdown: shutdown}

  @doc false
  def start_part(tab, key, build) do
    {module, opts} = build.()

    with {:ok, pid} <- module.start_link(opts) do
      :ets.insert(tab, {key, pid})
      {:ok, pid}
    end
  end

  @doc """
  A fresh beat of the pool host: a Linux host of 4 free cores.
  """
  def beat(c) do
    now = System.os_time(:millisecond)

    row = %{
      host: "a",
      os: :linux,
      cores: 8,
      memory: 16 * @gb,
      free_cores: 4,
      free_memory: 16 * @gb,
      veto: [],
      beat_at: now,
      late_at: now + 60_000,
      expires_at: now + 120_000
    }

    Agent.update(c.world, &Map.put(&1, "a", row))
  end

  @doc """
  The wrapper itself, in the agent's worktree, its errors to `<id>.err`.
  """
  def wrapper(c, id, where, command) do
    err = Path.join(c.dir, id <> ".err")
    w = Runs.wrapper(c.runs)
    sh = ~s(cd '#{c.wt}' && '#{w}' #{where} heavy #{id} fix-1 -- '#{command}' 2> '#{err}')

    task =
      Task.async(fn -> Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(90_000)) end)

    {task, err}
  end

  @doc """
  The wrapper's end, or a failure that shows what it wrote.
  """
  def finish(run, err) do
    case Task.yield(run, scaled(60_000)) || Task.shutdown(run) do
      {:ok, result} ->
        result

      _ ->
        flunk("the wrapper did not end; it wrote:\n" <> File.read!(err))
    end
  end

  @doc "The row of the job `id`."
  def row(c, id), do: Jobs.row(part(c.tab, :jobs), id)

  @doc "The leases that were granted for `request`, released or not."
  def granted(c, request) do
    {:ok, db} = Scheduler.Table.open(Path.join(c.dir, "leases.db"))
    for %{request_id: ^request, outcome: "granted"} = l <- Scheduler.Table.all(db), do: l
  end

  @doc """
  A job's call that waits for its queued request's answer: it monitors the `Scheduler` from
  `Jobs`' wait for the lease, entered only once the request was queued. A row `asked` alone
  may come before the request reached the `Scheduler`.
  """
  def queued(scheduler) do
    {:monitored_by, pids} = Process.info(scheduler, :monitored_by)
    waiting = {Jobs, :await_lease, 3}

    case Enum.find(
           pids,
           &match?({:current_function, ^waiting}, Process.info(&1, :current_function))
         ) do
      nil -> {:waiting, pids}
      pid -> {:ok, pid}
    end
  end

  @doc """
  A job's call still in its lease request's call to the `Scheduler` (F-419): it monitors the
  `Scheduler` while it waits for the reply, inside `Jobs`' lease step (which no other call
  to the `Scheduler` passes through).
  """
  def requesting(scheduler) do
    {:monitored_by, pids} = Process.info(scheduler, :monitored_by)

    in_request = fn pid ->
      case Process.info(pid, :current_stacktrace) do
        {:current_stacktrace, frames} ->
          Enum.any?(frames, &match?({Jobs, :lease, 6, _}, &1))

        nil ->
          false
      end
    end

    case Enum.find(pids, in_request) do
      nil -> {:waiting, pids}
      pid -> {:ok, pid}
    end
  end

  @doc "Whether the one lease granted for `request` is released, for `await/2`."
  def released(c, request) do
    case granted(c, request) do
      [%{released_at: at}] when at != nil -> {:ok, :released}
      held -> {:waiting, held}
    end
  end
end
