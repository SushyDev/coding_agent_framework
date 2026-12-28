defmodule CodingAgentFramework.Runs.RemoteRestartTest do
  # F-414, `RemoteRun.tla`'s `Reask` and `RestartEndsNoWaiter`: a run on another host or the
  # pool, still waiting for its lease when the node stops, is told `retry stopping …`, and its
  # wrapper asks again once the node is back, as a new job of its run (the job id's next `n`);
  # it is granted once and runs once. A run whose job was sent is never started again: its end
  # is the run's, as F-371 reads it. The tree is the app's, in its order (the listener, the
  # `Scheduler`, `Copies`, `Jobs`, the drain, under `rest_for_one`), started again on the same
  # port and ledgers. Each host is a test sshd of this test's own (TestSshd): `box` takes the
  # `--host` runs under its slot, and `a` is the one pool host, found by a `Hosts` of the test's
  # own, its beats a stand-in the test sets. F-418 (`SchedulerEnds`): the `Scheduler` alone
  # ending is told `retry scheduler_gone …` the same way, and so (F-419) is one that ended
  # before the request was queued.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Hosts, Jobs, Programs, Runs, Scheduler, Shell}
  alias CodingAgentFramework.TestSshd

  @gb 1_000_000_000

  setup do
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

  defp part(tab, key) do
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
      pool_timeout: 30_000,
      say: Map.get(c, :say, 60_000),
      lease_read: 300
    ]

    listener =
      {Bandit,
       plug: {Runs.Plug, plug},
       ip: {127, 0, 0, 1},
       port: port,
       startup_log: false,
       thousand_island_options: [shutdown_timeout: 20_000]}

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
      child(c.tab, :drain, fn -> {Runs.Drain, timeout: 2_000} end, 8_000)
    ]

    start = {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}

    with {:ok, sup} <- start_supervised(%{id: :tree, type: :supervisor, start: start}) do
      :ets.insert(c.tab, {:sup, sup})
      {:ok, sup}
    end
  end

  # The node again on its port, once the old listener's socket is closed: a stopped listener's
  # socket may close a moment after its supervisor reads it ended.
  defp tree(c, port), do: {:ok, _sup} = await(fn -> start_tree(c, port) end, scaled(10_000))

  # The first start takes a port below the kernel's ephemeral range (32768 and up), so no
  # outgoing connection of the test (an ssh, a curl) takes it while the node is down; one in
  # use is tried again with another. The wrapper is written for it.
  defp first_tree(c, tries \\ 10) do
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

  # A fresh beat of the pool host: a Linux host of 4 free cores.
  defp beat(c) do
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

  # The wrapper itself, in the agent's worktree, its errors to `<id>.err`.
  defp wrapper(c, id, where, command) do
    err = Path.join(c.dir, id <> ".err")
    w = Runs.wrapper(c.runs)
    sh = ~s(cd '#{c.wt}' && '#{w}' #{where} heavy #{id} fix-1 -- '#{command}' 2> '#{err}')

    task =
      Task.async(fn -> Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(90_000)) end)

    {task, err}
  end

  # The wrapper's end, or a failure that shows what it wrote.
  defp finish(run, err) do
    case Task.yield(run, scaled(60_000)) || Task.shutdown(run) do
      {:ok, result} ->
        result

      _ ->
        flunk("the wrapper did not end; it wrote:\n" <> File.read!(err))
    end
  end

  defp row(c, id), do: Jobs.row(part(c.tab, :jobs), id)

  defp granted(c, request) do
    {:ok, db} = Scheduler.Table.open(Path.join(c.dir, "leases.db"))
    for %{request_id: ^request, outcome: "granted"} = l <- Scheduler.Table.all(db), do: l
  end

  # Waits for the run's first job to be asked of the `Scheduler`.
  defp asked(c, job) do
    asked = fn ->
      case row(c, job) do
        {:ok, %{state: "asked"}} -> {:ok, :asked}
        other -> {:waiting, other}
      end
    end

    assert {:ok, :asked} = await(asked, scaled(30_000))
  end

  # A job's call that waits for its queued request's answer: it monitors the `Scheduler` from
  # `Jobs`' wait for the lease, entered only once the request was queued. A row `asked` alone
  # may come before the request reached the `Scheduler`.
  defp queued(scheduler) do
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

  # A job's call still in its lease request's call to the `Scheduler` (F-419): it monitors the
  # `Scheduler` while it waits for the reply, inside `Jobs`' lease step (which no other call
  # to the `Scheduler` passes through).
  defp requesting(scheduler) do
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

  # The wrapper's first line after the `Scheduler`'s end: told to ask again, never refused
  # (`not run: …`). Answers the wall-clock time it was read, after the first ask.
  defp told(err) do
    assert {:ok, said} = await(fn -> File.read(err) end, &(&1 =~ "caf-run: not "), scaled(30_000))
    assert said =~ "caf-run: not granted yet (scheduler_gone)"
    System.os_time(:millisecond)
  end

  # The run told to ask again ran once, as its next job, granted once with its first ask's time.
  defp ran_once(c, id, {run, err, marker}, told) do
    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    log = File.read!(err)
    retry = ~r/caf-run: not granted yet \(scheduler_gone\); asking again for up to \d+ s\n/
    assert [_once] = Regex.scan(retry, log)
    refute log =~ "(stopping)"
    assert log =~ "caf-run: started on a (job run-#{id}-2)\n"
    assert File.read!(marker) == "x\n"

    # The first job sent nothing: its call wrote it `refused`, or the next `Jobs` read it
    # `interrupted` when its own `Jobs` was stopping. It holds no grant.
    assert {:ok, %{state: state}} = row(c, "run-#{id}-1")
    assert state in ~w(refused interrupted)
    assert {:ok, %{id: second}} = Jobs.result(part(c.tab, :jobs), "run-#{id}")
    assert second == "run-#{id}-2"
    assert granted(c, "job:run-#{id}-1") == []
    assert [%{host: "a", asked_at: first}] = granted(c, "job:run-#{id}-2")
    assert first < told
  end

  # Waits for the run's first job to be asked of the `Scheduler`, then stops the node.
  defp stop_while_asked(c, job) do
    asked(c, job)
    :ok = stop_supervised(:tree)
  end

  test "Reask: a pool run waiting for its grant through a stop asks again, is granted once and runs once",
       c do
    port = first_tree(c)
    marker = Path.join(c.dir, "ran")
    # No beat of the pool host yet: the run waits in the queue for its grant.
    {run, err} = wrapper(c, "toolu_r1", "--pool", ": suite; echo x >> #{marker}; echo ran")
    stop_while_asked(c, "run-toolu_r1-1")
    stopped = System.os_time(:millisecond)

    tree(c, port)
    beat(c)

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    log = File.read!(err)
    assert log =~ ~r/caf-run: not granted yet \(stopping\); asking again for up to \d+ s\n/
    assert log =~ "caf-run: started on a (job run-toolu_r1-2)\n"
    assert File.read!(marker) == "x\n"

    # The first job sent nothing and held no lease; the second is the run's one grant and end.
    assert {:ok, %{state: "interrupted"}} = row(c, "run-toolu_r1-1")
    assert {:ok, %{id: "run-toolu_r1-2"}} = Jobs.result(part(c.tab, :jobs), "run-toolu_r1")
    assert granted(c, "job:run-toolu_r1-1") == []
    assert [%{host: "a", asked_at: first}] = granted(c, "job:run-toolu_r1-2")
    assert first < stopped
  end

  test "Reask: a --host run waiting for its slot through a stop asks again, in its first ask's place",
       c do
    :ets.insert(c.tab, {:hold, true})
    port = first_tree(c)

    hold = %{
      id: "hold",
      class: :heavy,
      module: "test",
      units: %{"slot" => 1},
      holder: {"hold", "h1"},
      where: %{host: "box"},
      wait: 60_000
    }

    assert {:ok, _} = Scheduler.request(part(c.tab, :scheduler), hold)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r2", "--host box", ": pinned; echo x >> #{marker}; echo ran")
    stop_while_asked(c, "run-toolu_r2")
    stopped = System.os_time(:millisecond)

    tree(c, port)
    :ets.delete(c.tab, :hold)

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    assert File.read!(err) =~ "caf-run: started on box (job run-toolu_r2-2)\n"
    assert File.read!(marker) == "x\n"
    assert {:ok, %{state: "interrupted"}} = row(c, "run-toolu_r2")
    assert {:ok, %{state: "exited", run: "run-toolu_r2"}} = row(c, "run-toolu_r2-2")
    assert granted(c, "job:run-toolu_r2") == []
    # The ask again carried the first ask's time, so the Scheduler queued it from then.
    assert [%{asked_at: first}] = granted(c, "job:run-toolu_r2-2")
    assert first < stopped
  end

  # F-418, `RemoteRun.tla`'s `SchedulerEnds`. In the app's tree the `Scheduler`'s end and the
  # drain that `rest_for_one` stops after it race for a waiting run; here the plug follows no
  # drain, so the run's own call reads the end first, as when it wins that race.
  test "SchedulerEnds: a pool run waiting for its grant when only the Scheduler ends asks again, once",
       c do
    c = Map.put(c, :follow, false)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    # No beat of the pool host yet: the run waits in the queue for its grant.
    {run, err} = wrapper(c, "toolu_r5", "--pool", ": suite; echo x >> #{marker}; echo ran")
    asked(c, "run-toolu_r5-1")
    scheduler = part(c.tab, :scheduler)
    {:ok, _call} = await(fn -> queued(scheduler) end, scaled(30_000))
    killed = System.os_time(:millisecond)
    Process.exit(scheduler, :kill)

    # Its first line after the end: told to ask again, never refused (`not run: …`).
    assert {:ok, said} = await(fn -> File.read(err) end, &(&1 =~ "caf-run: not "), scaled(30_000))
    assert said =~ "caf-run: not granted yet (scheduler_gone)"
    beat(c)

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    log = File.read!(err)
    assert log =~ ~r/caf-run: not granted yet \(scheduler_gone\); asking again for up to \d+ s\n/
    refute log =~ "(stopping)"
    assert log =~ "caf-run: started on a (job run-toolu_r5-2)\n"
    assert File.read!(marker) == "x\n"

    # The first job sent nothing: its call wrote it `refused`, or, when `Jobs` was already
    # stopping with the `Scheduler`'s end, the next `Jobs` read it `interrupted`. The second is
    # the run's one grant and end, asked with the first ask's time.
    assert {:ok, %{state: state}} = row(c, "run-toolu_r5-1")
    assert state in ~w(refused interrupted)
    assert {:ok, %{id: "run-toolu_r5-2"}} = Jobs.result(part(c.tab, :jobs), "run-toolu_r5")
    assert granted(c, "job:run-toolu_r5-1") == []
    assert [%{host: "a", asked_at: first}] = granted(c, "job:run-toolu_r5-2")
    assert first < killed
  end

  # F-419: the `Scheduler` ends during the job's lease request's call, before the request is
  # queued; the call exits, `{:unknown, {:exit, :killed}}`. The `Scheduler` is held still
  # (`:sys.suspend/1`) so the call is surely in it when it ends. No drain is followed, as above.
  test "a pool run whose Scheduler ends during its lease request asks again, once", c do
    c = Map.put(c, :follow, false)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    scheduler = part(c.tab, :scheduler)
    :ok = :sys.suspend(scheduler)
    {run, err} = wrapper(c, "toolu_r6", "--pool", ": suite; echo x >> #{marker}; echo ran")
    {:ok, _call} = await(fn -> requesting(scheduler) end, scaled(30_000))
    Process.exit(scheduler, :kill)

    told = told(err)
    beat(c)
    ran_once(c, "toolu_r6", {run, err, marker}, told)
  end

  # F-419: the `Scheduler` is already gone when the job asks for its lease: `Jobs` still holds
  # its pid, as in the moment before `rest_for_one` restarts `Jobs` after it. Only the
  # `Scheduler` is stopped, so `Jobs` answers `no_scheduler`; then both come back.
  test "a pool run asked while its Scheduler is already gone asks again, once", c do
    first_tree(c)
    sup = part(c.tab, :sup)
    :ok = Supervisor.terminate_child(sup, :scheduler)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r7", "--pool", ": suite; echo x >> #{marker}; echo ran")

    told = told(err)
    {:ok, _} = Supervisor.restart_child(sup, :scheduler)
    # `Jobs` again, with the new `Scheduler`'s pid (`rest_for_one` restarts the drain after it).
    Process.exit(part(c.tab, :jobs), :kill)
    beat(c)
    ran_once(c, "toolu_r7", {run, err, marker}, told)
  end

  test "a pool run whose job was sent is not asked again: its end is the run's, as F-371 reads it",
       c do
    beat(c)
    port = first_tree(c)
    gate = Path.join(c.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    command = ": suite; echo x >> #{gate}.ran; read -r x < #{gate}; echo after"
    {run, err} = wrapper(c, "toolu_r3", "--pool", command)
    {:ok, _} = read_when(gate <> ".ran", "x\n", scaled(30_000))
    :ok = stop_supervised(:tree)

    # Sent, its end line lost at the stop: unknown (69), never 0 and never `retry`.
    assert {:ok, %{status: 69}} = Task.await(run, scaled(60_000))
    refute File.read!(err) =~ "asking again"
    assert File.read!(err) =~ "not followed to its end (stopping)"

    tree(c, port)
    File.write!(gate, "go\n")
    jobs = part(c.tab, :jobs)
    ended = &match?(%{id: "run-toolu_r3-1", state: "exited"}, &1)
    assert {:ok, _} = await(fn -> Jobs.result(jobs, "run-toolu_r3") end, ended, scaled(20_000))

    # F-759: the job's row keeps the wrapper that asked, its pid and start time.
    assert {:ok, %{caller: caller}} = row(c, "run-toolu_r3-1")
    assert [_pid, _start] = String.split(caller, " ", parts: 2)

    # Another wrapper's ask again under the id is refused, never handed the run's end.
    assert ask_again(c, port, "toolu_r3", command, "1 x") == "refused run_exists -"

    # The same wrapper asked again (`again=1`) starts nothing: it reads the run's end late,
    # with none of its log, so the line says `unread` (69), never the code as the exit.
    assert ask_again(c, port, "toolu_r3", command, caller) ==
             "ended unread 0 fetch not_fetched late"

    assert File.read!(gate <> ".ran") == "x\n"
    assert {:refused, {:no_job, _}} = row(c, "run-toolu_r3-2")
  end

  # F-745, `RemoteRun.tla`'s `Reuse`: another caller's first ask under that id never started a
  # job, so it is refused (75), never handed the older run's exit 0.
  test "NoCodeUnstarted: a first ask under an id whose run ended exit 0 is refused, nothing run",
       c do
    beat(c)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    command = ": suite; echo x >> #{marker}"
    {run, _err} = wrapper(c, "toolu_r8", "--pool", command)
    assert {:ok, %{status: 0}} = Task.await(run, scaled(60_000))
    assert File.read!(marker) == "x\n"

    {reused, err} = wrapper(c, "toolu_r8", "--pool --fetch out.txt", command)
    assert {:ok, %{status: 75, output: ""}} = Task.await(reused, scaled(60_000))
    assert File.read!(err) == "caf-run: not run (run_exists)\n"
    assert File.read!(marker) == "x\n"
    assert {:refused, {:no_job, _}} = row(c, "run-toolu_r8-2")
  end

  # The wrapper's ask again, as it sends one after an ask with no answer: `again=1`, from the
  # wrapper `holder` names, its pid and start time.
  defp ask_again(c, port, id, command, holder) do
    [pid, start] = String.split(holder, " ", parts: 2)

    fields = [
      class: "heavy",
      id: id,
      agent: "fix-1",
      pid: pid,
      start: start,
      again: "1",
      pool: "1",
      cmd: command,
      cwd: c.wt
    ]

    form = Enum.flat_map(fields, fn {k, v} -> ["--data-urlencode", "#{k}=#{v}"] end)
    header = ["-H", "x-caf-secret: #{c.secret}", "http://127.0.0.1:#{port}/runs"]
    args = ["-sN", "--max-time", "30"] ++ form ++ header
    {:ok, %{output: out}} = Shell.run(host(), program!(:curl), args, timeout: scaled(40_000))
    # The stream's last line is its answer; a beat before it is a bare newline.
    out |> String.split("\n", trim: true) |> List.last()
  end

  test "a run on another host asked with no live drain is told to ask again, and ends at its wait",
       c do
    first_tree(c)
    :ok = Supervisor.terminate_child(part(c.tab, :sup), :drain)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r4", "--host box --wait 3", ": pinned; : > #{marker}")

    assert {:ok, %{status: 75}} = Task.await(run, scaled(60_000))
    log = File.read!(err)
    assert log =~ "caf-run: not granted yet (stopping)"
    # F-653: a run on a named host sends no place key, and its wait's end says none was kept.
    assert log =~
             "caf-run: not run: the lease was refused (caller_gone); its place was not kept " <>
               "(no --place); try again after"

    refute File.exists?(marker)
    assert {:refused, {:no_job, _}} = row(c, "run-toolu_r4")
  end

  # A busy store met after a grant's commit (F-706): the `Scheduler`'s call answers `store_busy`,
  # though the lease's row stands. It is raised from `notify:`, at the first cue of each lease,
  # for the first `times` leases; a lease's later cue, its release, passes.
  defp busy_grants(c, times) do
    {:ok, seen} = Agent.start_link(fn -> [] end)

    notify = fn cue ->
      new =
        Agent.get_and_update(seen, &{Map.get(cue, :ids, []) -- &1, Map.get(cue, :ids, []) ++ &1})

      met = Agent.get(seen, &length(Enum.uniq(&1)))
      if new != [] and met <= times, do: raise(CodingAgentFramework.Store.Busy, waited: 2_001)
      :ok
    end

    Map.put(c, :notify, notify)
  end

  # F-825, `RemoteRun.tla`'s `LeaseUnknown`: the lease request answers unknown before anything
  # was sent, here from a store busy as its grant was told.
  @tag :capture_log
  test "LeaseUnknown: a pool run whose lease request answers unknown asks again, and runs once",
       c do
    c = c |> Map.put(:follow, false) |> busy_grants(1)
    first_tree(c)
    beat(c)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r8", "--pool", ": suite; echo x >> #{marker}; echo ran")

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    # Told to ask again under the real reason, never refused (`not run: …`).
    log = File.read!(err)
    assert [_once] = Regex.scan(~r/caf-run: not granted yet \(store_busy\); asking again/, log)
    refute log =~ "caf-run: not run"
    assert log =~ ~r/caf-run: started on a \(job run-toolu_r8-\d+\)\n/
    # One job ran in all.
    assert File.read!(marker) == "x\n"
    assert {:ok, %{state: "refused"}} = row(c, "run-toolu_r8-1")
    # The grant nobody was told of is held by the refused row, so it is released.
    assert {:ok, :released} = await(fn -> released(c, "job:run-toolu_r8-1") end, scaled(30_000))
  end

  defp released(c, request) do
    case granted(c, request) do
      [%{released_at: at}] when at != nil -> {:ok, :released}
      held -> {:waiting, held}
    end
  end

  # F-825: the lease request answers unknown at every ask. The wrapper's wait is one clock over
  # all its asks (each ask again sends its first ask's time), so it ends 75 at that one wait,
  # with nothing run, and says why it last waited and for how long (F-874).
  @tag :capture_log
  test "LeaseUnknown: a run whose every lease request answers unknown ends 75 at its one wait",
       c do
    c = c |> Map.merge(%{follow: false, say: 2_000}) |> busy_grants(1_000)
    first_tree(c)
    beat(c)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_r9", "--pool --wait 12", ": suite; : > #{marker}")

    assert {:ok, %{status: 75}} = Task.await(run, scaled(90_000))
    log = File.read!(err)
    assert log =~ "caf-run: not granted yet (store_busy); asking again for up to"
    assert log =~ "caf-run: not run: the lease was refused (caller_gone)"
    assert log =~ ~r/caf-run: still waiting after \d+ s \(store_busy\)\n/

    assert [_, waited] =
             Regex.run(~r/caf-run: waited (\d+) s; the last reason: .*store_busy/, log)

    assert String.to_integer(waited) >= 11
    refute File.exists?(marker)

    # It asked more than once (each ask is a new job of the run), every ask under its first
    # ask's time: one clock, never started again by an ask.
    assert {:ok, %{state: "refused"}} = row(c, "run-toolu_r9-1")
    assert {:ok, %{state: "refused"}} = row(c, "run-toolu_r9-2")
    assert [%{asked_at: first}] = granted(c, "job:run-toolu_r9-1")
    assert [%{asked_at: ^first}] = granted(c, "job:run-toolu_r9-2")
  end

  # Waits until `ms` passed by the clock, for a test whose cause is a bound that passes.
  defp passes(ms) do
    at = System.monotonic_time(:millisecond) + ms

    left = fn ->
      left = at - System.monotonic_time(:millisecond)
      if left <= 0, do: {:ok, :passed}, else: {:waiting, left}
    end

    assert {:ok, :passed} = await(left, scaled(ms + 10_000))
  end

  # F-874, `RemoteRun.tla`'s `LateStands`: a `Scheduler` that reads its mailbox later than 5 s,
  # held still (`:sys.suspend/1`) until the request is 6 s old. The run's one request keeps its
  # place there and stands once it is read. Given up at 5 s, it would be read as nobody's, and
  # the run's next request would start at the mailbox's end.
  test "LateStands: a pool run's request read late stands in the queue, and is the one that runs",
       c do
    c = Map.merge(c, %{follow: false, say: 1_000})
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    scheduler = part(c.tab, :scheduler)
    :ok = :sys.suspend(scheduler)
    {run, err} = wrapper(c, "toolu_l1", "--pool", ": suite; echo x >> #{marker}; echo ran")
    {:ok, _call} = await(fn -> requesting(scheduler) end, scaled(30_000))
    passes(6_000)

    # It says why it waits, and how long, as notes that are no start and no end.
    unread = ~r/caf-run: run-toolu_l1-1 waited \d+ s: the queue has not read its request\n/
    assert {:ok, said} = await(fn -> File.read(err) end, &(&1 =~ unread), scaled(30_000))
    refute said =~ "not granted yet"
    refute said =~ "started on"
    :ok = :sys.resume(scheduler)

    # No host beats yet, so a request that was read and stands is in the queue.
    {:ok, %{open: open}} = Scheduler.open_runs(scheduler, module: "fix-1")
    queued = for run <- open, do: {run.id, run.state}
    said = "queued: #{inspect(queued)}; said: #{File.read!(err)}"
    assert queued == [{"job:run-toolu_l1-1", :queued}], said
    read = ~r/caf-run: run-toolu_l1-1 waited \d+ s: the queue read its request at position 1\n/
    assert {:ok, _} = await(fn -> File.read(err) end, &(&1 =~ read), scaled(30_000))

    beat(c)
    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    assert File.read!(err) =~ "caf-run: started on a (job run-toolu_l1-1)\n"
    assert File.read!(marker) == "x\n"
    assert [_one] = granted(c, "job:run-toolu_l1-1")
  end

  # F-874: a request never read ends at the run's own wait, 75, as one job and one request; it is
  # not told to ask again with a new one.
  test "a pool run whose request is never read ends 75 at its wait, with one request", c do
    c = Map.put(c, :follow, false)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    scheduler = part(c.tab, :scheduler)
    :ok = :sys.suspend(scheduler)
    {run, err} = wrapper(c, "toolu_l2", "--pool --wait 8", ": suite; : > #{marker}")
    assert {:ok, %{status: 75}} = Task.await(run, scaled(90_000))

    {:messages, calls} = Process.info(scheduler, :messages)
    asks = for {:"$gen_call", _, {:request, %{id: "job:" <> id}, _, _}} <- calls, do: id
    :ok = :sys.resume(scheduler)
    assert asks == ["run-toolu_l2-1"]

    log = File.read!(err)
    assert log =~ "caf-run: not run: the lease was refused (caller_gone)"
    assert log =~ ~r/caf-run: waited \d+ s; the last reason: caller_gone\n/
    refute log =~ "not granted yet"
    refute File.exists?(marker)
    assert {:ok, %{state: "refused", reason: "caller_gone"}} = row(c, "run-toolu_l2-1")
    # Read after it all, it holds nothing.
    assert {:ok, %{open: []}} = Scheduler.open_runs(scheduler, module: "fix-1")
    assert granted(c, "job:run-toolu_l2-1") == []
  end

  # F-874, `RemoteRun.tla`'s `JobsUnknown` and `NoSecondStart`: the grant's call to `Jobs` gives
  # up at 5 s, and `Jobs` reads it only later. The run's process has ended by then, so the old
  # job never starts, its lease is released, and the run's next job runs alone.
  test "JobsUnknown: a grant Jobs reads after its call gave up is released, and the next job runs once",
       c do
    c = Map.put(c, :follow, false)
    first_tree(c)
    marker = Path.join(c.dir, "ran")
    {run, err} = wrapper(c, "toolu_l3", "--pool", ": suite; echo x >> #{marker}; echo ran")
    scheduler = part(c.tab, :scheduler)
    {:ok, call} = await(fn -> queued(scheduler) end, scaled(30_000))
    ended = Process.monitor(call)
    jobs = part(c.tab, :jobs)
    :ok = :sys.suspend(jobs)
    beat(c)

    # Its call gave up with the grant in hand, and its process ended: nothing can send the job.
    assert_receive {:DOWN, ^ended, :process, _, _}, scaled(30_000)
    {:messages, calls} = Process.info(jobs, :messages)
    assert Enum.any?(calls, &match?({:"$gen_call", _, {:lease, "run-toolu_l3-1", _, _}}, &1))
    :ok = :sys.resume(jobs)

    assert {:ok, %{status: 0, output: "ran\n"}} = finish(run, err)
    log = File.read!(err)
    assert log =~ "caf-run: not granted yet (jobs); asking again"
    refute log =~ "following"
    refute log =~ "(job run-toolu_l3-1)"
    assert log =~ "caf-run: started on a (job run-toolu_l3-2)\n"
    assert File.read!(marker) == "x\n"
    assert {:ok, %{state: "interrupted"}} = row(c, "run-toolu_l3-1")
    assert {:ok, :released} = await(fn -> released(c, "job:run-toolu_l3-1") end, scaled(30_000))
  end
end
