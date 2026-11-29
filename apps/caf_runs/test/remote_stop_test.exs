defmodule CodingAgentFramework.Runs.RemoteStopTest do
  # F-354, `RemoteRun.tla`'s `Drain` and `StopDrained`: a stop while a run on another host
  # streams ends its stream `ended unknown stopping` before the listener goes, and the job runs
  # on, as a restart leaves it, for the next start to settle. The host is a test sshd of this
  # test's own (TestSshd). The tree is the app's, in its order: the listener first, then the
  # `Scheduler`, `Copies`, `Jobs` and the drain right after `Jobs`, under `rest_for_one`; the
  # plug finds the parts the way the app's tree does, from a table of their pids.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Jobs, Programs, Runs, Scheduler, Shell, TestSshd}

  @secret "s3cret"
  # The listener's own bound at a stop: the stop must end well inside it.
  @bound 20_000

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: git)
    File.write!(Path.join(wt, "a.txt"), "one\n")

    sshd = TestSshd.start(Path.join(dir, "sshd"))
    {:ok, remote} = Programs.new(sshd.host, programs().paths)
    heavy = [%{match: ~r/^: mix test\b/, class: :heavy, host: "box"}]
    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)
    {:ok, work} = Jobs.Work.open(Path.join(dir, "jobs"))
    tab = :ets.new(:parts, [:public])
    hosts = %{"box" => %{programs: remote, dir: Path.join(dir, "box")}}
    %{dir: dir, wt: wt, runs: runs, work: work, tab: tab, hosts: hosts}
  end

  defp part(tab, key) do
    case :ets.lookup(tab, key) do
      [{^key, pid}] -> pid
      [] -> nil
    end
  end

  defp tree(c) do
    find = &part(c.tab, &1)

    plug = [
      scheduler: fn -> find.(:scheduler) end,
      units: fn :heavy, _agent, _place -> {:ok, %{"slot" => 1}} end,
      secret: @secret,
      host: "ws",
      policy: c.runs,
      jobs: fn -> find.(:jobs) end,
      where: fn "fix-1", _cwd -> {:ok, %{project: "p", name: "fix-1", worktree: c.wt}} end,
      drain: fn -> find.(:drain) end,
      poll: 50,
      beat: 200
    ]

    listener =
      {Bandit,
       plug: {Runs.Plug, plug},
       ip: {127, 0, 0, 1},
       port: 0,
       startup_log: false,
       thousand_island_options: [shutdown_timeout: @bound]}

    scheduler = [
      db: Path.join(c.dir, "leases.db"),
      host: "ws",
      resources: %{"slot" => 1, {"slot", "box"} => 1},
      # "hold": a test's own lease on the host's slot, live until the test ends (F-359).
      holders: %{"job" => &Jobs.Work.state(c.work, &1), "hold" => fn _ -> :live end},
      interval: 50
    ]

    jobs = fn ->
      {Jobs,
       dir: Path.join(c.dir, "jobs"),
       copies: find.(:copies),
       hosts: c.hosts,
       on_late_end: fn _late -> :ok end,
       scheduler: find.(:scheduler),
       notify: &Scheduler.cue(find.(:scheduler), &1),
       interval: 100}
    end

    copies = fn -> {Copies, dir: Path.join(c.dir, "copies"), programs: programs()} end

    children = [
      child(c.tab, :listener, fn -> listener end, @bound + 5_000),
      child(c.tab, :scheduler, fn -> {Scheduler, scheduler} end),
      child(c.tab, :copies, copies),
      child(c.tab, :jobs, jobs),
      child(c.tab, :drain, fn -> {Runs.Drain, timeout: 2_000} end, 8_000)
    ]

    start = {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    sup = start_supervised!(%{id: :tree, type: :supervisor, start: start})
    {:ok, {_, port}} = ThousandIsland.listener_info(part(c.tab, :listener))
    :ok = Runs.prepare(c.runs, programs(), port, @secret)
    sup
  end

  # Each part is built when it starts, from the parts before it as they are then, and its pid
  # is kept in the table, as the app's tree does: a stopped part's pid stays there.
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

  defp stop_tree do
    began = System.monotonic_time(:millisecond)
    :ok = stop_supervised(:tree)
    System.monotonic_time(:millisecond) - began
  end

  # The call as Claude Code runs it once the policy rewrote it, in the agent's worktree, its
  # errors to `err`.
  defp wrapped(c, id, command, err) do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    sh = "cd '#{c.wt}' && #{line} 2> '#{err}'"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: 60_000)
  end

  defp lease(c, id) do
    Enum.find(Scheduler.leases(part(c.tab, :scheduler)), &(&1.request_id == "job:" <> id))
  end

  test "StopDrained: a stop ends a run on another host unknown, and the next start settles its job",
       c do
    tree(c)
    gate = Path.join(c.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: 5_000)
    err = Path.join(c.dir, "s1.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after)
    run = Task.async(fn -> wrapped(c, "toolu_s1", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held", 30_000)
    {:ok, _} = read_when(err, "caf-run: started on box (job run-toolu_s1)\n", 10_000)

    took = stop_tree()

    assert {:ok, %{status: 69, output: ""}} = Task.await(run, 30_000)

    assert File.read!(err) ==
             "caf-run: started on box (job run-toolu_s1)\n" <>
               "caf-run: run on box not followed to its end (stopping); " <>
               "job run-toolu_s1 may still be running\n"

    assert took < @bound, "the stop took #{took} ms: the listener waited out its bound"

    # The job was not canceled: it runs on, its row `running` with no cancel and its slot held,
    # as a restart leaves them. Whether `Jobs` read the end of the run's process before it
    # stopped too (`late: "owed"`) or not, its next start owes the row its end either way.
    {:ok, db} = Jobs.Table.open(Path.join([c.dir, "jobs", "jobs.db"]))
    assert %{state: "running", cancel: nil, late: late} = Jobs.Table.get(db, "run-toolu_s1")
    assert late in [nil, "owed"]
    assert {:ok, "held\n"} = File.read(gate <> ".ran")
    {:ok, leases} = Scheduler.Table.open(Path.join(c.dir, "leases.db"))

    assert [%{released_at: nil}] =
             Enum.filter(Scheduler.Table.all(leases), &(&1.request_id == "job:run-toolu_s1"))

    # The next start settles the row from the host once the job ends, which frees its slot.
    tree(c)
    File.write!(gate, "go\n")

    assert {:ok, %{state: "exited", code: 0}} =
             await(
               fn ->
                 case Jobs.row(part(c.tab, :jobs), "run-toolu_s1") do
                   {:ok, %{state: "exited"} = row} -> {:ok, row}
                   other -> {:running, other}
                 end
               end,
               20_000
             )

    assert {:ok, %{released_at: at}} =
             await(
               fn ->
                 case lease(c, "run-toolu_s1") do
                   %{released_at: at} = l when is_integer(at) -> {:ok, l}
                   other -> {:held, other}
                 end
               end,
               20_000
             )

    assert is_integer(at)
  end

  test "a stop with no run on another host drains nothing and is as before", c do
    tree(c)
    leases = Scheduler.leases(part(c.tab, :scheduler))
    took = stop_tree()
    assert took < 5_000
    {:ok, db} = Scheduler.Table.open(Path.join(c.dir, "leases.db"))
    assert Scheduler.Table.all(db) == leases
  end

  # F-359, `StopRefusesQueued`: a run whose job still waits for its lease inside `Jobs.run/6`
  # at a stop was never sent; the drain ends it `refused stopping -`, not unknown.
  test "StopRefusesQueued: a stop ends a run still queued for its lease refused, and nothing ran",
       c do
    tree(c)
    scheduler = part(c.tab, :scheduler)

    hold = %{
      id: "hold",
      class: :heavy,
      module: "test",
      units: %{"slot" => 1},
      holder: {"hold", "h1"},
      where: %{host: "box"},
      wait: 60_000
    }

    assert {:ok, _} = Scheduler.request(scheduler, hold)
    marker = Path.join(c.dir, "ran")
    err = Path.join(c.dir, "q1.err")
    run = Task.async(fn -> wrapped(c, "toolu_q1", ~s(: mix test; : > '#{marker}'), err) end)

    queued = fn ->
      case {Jobs.row(part(c.tab, :jobs), "run-toolu_q1"), Scheduler.waiting(scheduler)} do
        {{:ok, %{state: "asked"}}, %{"slot@box" => 1}} -> {:ok, :queued}
        other -> {:waiting, other}
      end
    end

    assert {:ok, :queued} = await(queued, 30_000)

    took = stop_tree()

    assert {:ok, %{status: 75, output: ""}} = Task.await(run, 30_000)
    assert File.read!(err) == "caf-run: not run (stopping)\n"
    assert took < @bound, "the stop took #{took} ms: the listener waited out its bound"
    refute File.exists?(marker)

    # Nothing was sent: the row is `asked` or `interrupted` (whether `Jobs` read the end of the
    # run's process before it stopped too or not), never started, and it was granted no lease.
    {:ok, db} = Jobs.Table.open(Path.join([c.dir, "jobs", "jobs.db"]))
    assert %{state: state, cancel: nil} = Jobs.Table.get(db, "run-toolu_q1")
    assert state in ["asked", "interrupted"]
    {:ok, leases} = Scheduler.Table.open(Path.join(c.dir, "leases.db"))

    granted =
      for %{request_id: "job:run-toolu_q1", outcome: "granted"} = l <- Scheduler.Table.all(leases),
          do: l

    assert granted == []
  end

  test "a run on another host asked with no live drain is refused stopping, and nothing runs",
       c do
    sup = tree(c)
    :ok = Supervisor.terminate_child(sup, :drain)
    marker = Path.join(c.dir, "ran")
    err = Path.join(c.dir, "s2.err")

    assert {:ok, %{status: 75}} = wrapped(c, "toolu_s2", ~s(: mix test; : > '#{marker}'), err)
    assert File.read!(err) == "caf-run: not run (stopping)\n"
    refute File.exists?(marker)
    assert {:refused, {:no_job, _}} = Jobs.row(part(c.tab, :jobs), "run-toolu_s2")
  end
end
