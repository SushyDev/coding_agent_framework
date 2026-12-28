defmodule CodingAgentFramework.Runs.RemoteFollowTest do
  # F-456, `RunFollow.tla`: a run on another host is a durable row that `Runs.Follow` follows
  # after every start. A stop while its job runs no longer ends its wrapper 69: the wrapper reads
  # its run's row by run id through the restart, and ends with the job's exit and its fetched
  # files, whether the job ended after the restart or during it. A job its host has no record of
  # is run again once, under a new fence, only when its kind is safe to repeat; otherwise the run
  # is lost, its waiter told. A passed deadline with the job alive moves the deadline on. The
  # host is a test sshd of this test's own (TestSshd); the tree is the app's, in its order, with
  # the follow right after `Jobs`, started again on the same port.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Jobs, Programs, Runs, Scheduler, Shell, TestSshd}

  setup do
    dir = test_dir()
    secret = runs_secret()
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
    me = self()

    tell = fn told ->
      send(me, {:told, told})
      :ok
    end

    follow = [interval: 100, grace: 300, tell: tell]

    %{
      dir: dir,
      wt: wt,
      runs: runs,
      work: work,
      tab: tab,
      hosts: hosts,
      follow: follow,
      secret: secret,
      me: me
    }
  end

  # F-715: a stand-in for `Jobs` in front of the follow, which `answer.(request, state)` drives:
  # `{:reply, reply, state}`, `{:forward, state}` to the real `Jobs`, or `{:silent, state}`, no
  # reply, so the call times out as one to a busy `Jobs` does. Each request goes to the test as
  # `{:asked, request, ms}`.
  defmodule StandIn do
    use GenServer

    def start(real, answer, test), do: GenServer.start(__MODULE__, {real, answer, test})

    @impl true
    def init({real, answer, test}),
      do: {:ok, %{real: real, answer: answer, test: test, at: :start}}

    @impl true
    def handle_call(request, from, s) do
      send(s.test, {:asked, request, System.monotonic_time(:millisecond)})

      case s.answer.(request, s.at) do
        {:reply, reply, at} ->
          {:reply, reply, %{s | at: at}}

        {:forward, at} ->
          real = s.real
          spawn(fn -> GenServer.reply(from, GenServer.call(real, request, 10_000)) end)
          {:noreply, %{s | at: at}}

        {:silent, at} ->
          {:noreply, %{s | at: at}}
      end
    end
  end

  defp follow_jobs(%{stand_in: answer, me: test}, jobs) do
    {:ok, stand_in} = StandIn.start(jobs, answer, test)
    stand_in
  end

  defp follow_jobs(_c, jobs), do: jobs

  defp part(tab, key) do
    case :ets.lookup(tab, key) do
      [{^key, pid}] -> pid
      [] -> nil
    end
  end

  defp start_tree(c, port) do
    find = &part(c.tab, &1)

    # A test's own options replace these, `follow: nil` included.
    plug =
      Keyword.merge(
        [
          scheduler: fn -> find.(:scheduler) end,
          units: fn :heavy, _agent, _place -> {:ok, %{"slot" => 1}} end,
          secret: c.secret,
          host: "ws",
          policy: c.runs,
          jobs: fn -> find.(:jobs) end,
          where: fn "fix-1", _cwd -> {:ok, %{project: "p", name: "fix-1", worktree: c.wt}} end,
          drain: fn -> find.(:drain) end,
          follow: fn -> find.(:follow) end,
          follow_wait: 1_000,
          poll: 50,
          beat: 200
        ],
        Map.get(c, :plug, [])
      )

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
      holders: %{"job" => &Jobs.Work.states(c.work, &1)},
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

    copies = fn ->
      {Copies,
       dir: Path.join(c.dir, "copies"),
       programs: programs(),
       checkouts: %{"p" => "/src/app_alpha"}}
    end

    follow = fn ->
      {Runs.Follow,
       [
         dir: Path.join(c.dir, "follow"),
         jobs: follow_jobs(c, find.(:jobs)),
         cancels: Runs.cancels(c.runs)
       ] ++ c.follow}
    end

    children = [
      child(c.tab, :listener, fn -> listener end, 25_000),
      child(c.tab, :scheduler, fn -> {Scheduler, scheduler} end),
      child(c.tab, :copies, copies),
      child(c.tab, :jobs, jobs),
      child(c.tab, :follow, follow),
      child(c.tab, :drain, fn -> {Runs.Drain, timeout: 2_000} end, 8_000)
    ]

    start = {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    start_supervised(%{id: :tree, type: :supervisor, start: start})
  end

  # The node again on its port, once the old listener's socket is closed.
  defp tree(c, port), do: {:ok, _sup} = await(fn -> start_tree(c, port) end, scaled(10_000))

  # A port below the kernel's ephemeral range, so no outgoing connection takes it while the
  # node is down; the wrapper is written for it.
  defp first_tree(c, tries \\ 10) do
    port = 20_000 + :rand.uniform(12_000)

    case start_tree(c, port) do
      {:ok, _sup} ->
        :ok = Runs.prepare(c.runs, programs(), port, c.secret)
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

  # The call as Claude Code runs it once the policy rewrote it, with `--fetch out.txt`, in the
  # agent's worktree, its errors to `err`.
  defp wrapped(c, id, command, err) do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    line = String.replace(line, " --host ", " --fetch out.txt --host ", global: false)
    sh = "cd '#{c.wt}' && #{line} 2> '#{err}'"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(90_000))
  end

  defp gate(c) do
    gate = Path.join(c.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    gate
  end

  defp started(id), do: "caf-run: started on box (job run-#{id})\n"
  defp following(id), do: "caf-run: following run-#{id} on box to its end\n"

  # F-559: a proxy in front of the listener, and the wrapper written for it, so a test can close
  # one wrapper's connection for real. Each connection is a relay process of its own, which
  # sends `{:marked, relay}` once the listener's side sent `marker`, and closes both its sockets
  # when sent `:cut`.
  defp through_proxy(c, port, marker) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, through} = :inet.port(listen)
    test = self()
    acceptor = spawn_link(fn -> accept(listen, port, marker, test) end)
    :ok = :gen_tcp.controlling_process(listen, acceptor)
    :ok = Runs.prepare(c.runs, programs(), through, c.secret)
  end

  defp accept(listen, port, marker, test) do
    {:ok, down} = :gen_tcp.accept(listen)
    relay = spawn_link(fn -> relay(port, marker, test) end)
    :ok = :gen_tcp.controlling_process(down, relay)
    send(relay, {:down, down})
    accept(listen, port, marker, test)
  end

  defp relay(port, marker, test) do
    receive do
      {:down, down} ->
        {:ok, up} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: true])
        :ok = :inet.setopts(down, active: true)
        pump(down, up, marker, test, "")
    end
  end

  defp pump(down, up, marker, test, seen) do
    receive do
      {:tcp, ^down, data} ->
        :gen_tcp.send(up, data)
        pump(down, up, marker, test, seen)

      {:tcp, ^up, data} ->
        :gen_tcp.send(down, data)
        seen = seen <> data

        if marker && String.contains?(seen, marker) do
          send(test, {:marked, self()})
          pump(down, up, nil, test, "")
        else
          pump(down, up, marker, test, seen)
        end

      :cut ->
        :gen_tcp.close(down)
        :gen_tcp.close(up)

      {:tcp_closed, _socket} ->
        :gen_tcp.close(down)
        :gen_tcp.close(up)
    end
  end

  # Cuts the wrapper's stream at the proxy, and waits for the listener's process that streamed
  # it to end, which it does once a write to the wrapper fails. Only that stream is open then.
  defp cut(c, relay) do
    {:ok, [stream]} = ThousandIsland.connection_pids(part(c.tab, :listener))
    watch = Process.monitor(stream)
    send(relay, :cut)
    assert_receive {:DOWN, ^watch, :process, _, _}, scaled(10_000)
  end

  test "a cut of a followed run's stream keeps its job, and the follow reads its real end", c do
    port = first_tree(c)
    :ok = through_proxy(c, port, "followed\n")
    gate = gate(c)
    err = Path.join(c.dir, "f9.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; exit 3)

    run = Task.async(fn -> wrapped(c, "toolu_f9", command, err) end)
    assert_receive {:marked, relay}, scaled(30_000)
    cut(c, relay)

    # The stream's process ended with no cancel: the job runs on under its lease.
    jobs = part(c.tab, :jobs)
    assert {:ok, %{state: "running", cancel: nil}} = Jobs.row(jobs, "run-toolu_f9")
    # F-562: the row keeps why the write failed: the wrapper's side closed.
    assert {:ok, %{cut: "closed"}} = Runs.Follow.row(part(c.tab, :follow), "run-toolu_f9")
    File.write!(gate, "go\n")

    # The wrapper's follow asks read the run's real end, which the follow read from the host.
    assert {:ok, %{status: 3, output: ""}} = Task.await(run, scaled(60_000))
    assert File.read!(Path.join(c.wt, "out.txt")) == "result\n"

    assert File.read!(err) ==
             started("toolu_f9") <> following("toolu_f9") <> "caf-run: fetch done\n"

    assert {:ok, %{state: "exited", code: 3, cancel: nil}} = Jobs.row(jobs, "run-toolu_f9")

    assert {:ok, %{state: "ended", line: "ended exit 3 fetch done"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f9")
  end

  test "a cut of a run nobody follows still cancels its job", c do
    c = Map.put(c, :plug, follow: nil)
    port = first_tree(c)
    :ok = through_proxy(c, port, "started on box")
    gate = gate(c)
    err = Path.join(c.dir, "f10.err")
    command = ~s(: mix test; read -r x < '#{gate}'; echo after > '#{gate}.after')
    run = Task.async(fn -> wrapped(c, "toolu_f10", command, err) end)
    assert_receive {:marked, relay}, scaled(30_000)
    cut(c, relay)

    jobs = part(c.tab, :jobs)
    assert {:ok, %{cancel: "asked"}} = Jobs.row(jobs, "run-toolu_f10")
    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))

    assert File.read!(err) ==
             started("toolu_f10") <>
               "caf-run: the run on box was cut off; its job may still run there\n" <>
               "caf-run: fetch not_fetched\n"

    assert {:ok, %{state: "canceled"}} =
             await(
               fn ->
                 case Jobs.row(jobs, "run-toolu_f10") do
                   {:ok, %{state: "canceled"} = row} -> {:ok, row}
                   other -> {:running, other}
                 end
               end,
               scaled(15_000)
             )

    refute File.exists?(gate <> ".after")
  end

  # F-562: the host's ssh through a stand-in that exits 255, as ssh does for a host it cannot
  # reach, while the test's `down` file exists, and runs the real ssh otherwise.
  defp with_down(c) do
    sshd = TestSshd.start(Path.join(c.dir, "sshd-down"))
    {:ssh, ssh, dest} = sshd.host.reach
    down = Path.join(c.dir, "down")
    stand_in = Path.join(c.dir, "ssh")

    File.write!(
      stand_in,
      "#!#{program!(:sh)}\n[ -e '#{down}' ] && exit 255\nexec #{ssh} \"$@\"\n"
    )

    File.chmod!(stand_in, 0o755)
    {:ok, remote} = Programs.new(%{sshd.host | reach: {:ssh, stand_in, dest}}, programs().paths)
    hosts = %{"box" => %{programs: remote, dir: Path.join(c.dir, "box-down")}}
    Map.merge(c, %{hosts: hosts, down: down})
  end

  # F-562: the wrapper as Claude Code runs it, in a process group of its own, so the test can
  # send the group an INT, as a person's Ctrl-C does. Answers the task and the group's file.
  defp grouped(c, id, command, err, more \\ "") do
    pre = Runs.pre_tool_use(c.runs, nil)

    event = %{
      agent: "fix-1",
      tool_name: "Bash",
      tool_use_id: id,
      tool_input: %{"command" => command}
    }

    {:allow, updated_input: %{"command" => line}} = pre.(event)
    line = String.replace(line, " --host ", "#{more} --host ", global: false)
    group = Path.join(c.dir, id <> ".group")
    sh = "cd '#{c.wt}' || exit 1; set -m; #{line} 2> '#{err}' & echo $! > '#{group}'; wait $!"

    task =
      Task.async(fn ->
        Shell.run(host(), program!(:bash), ["-c", sh], timeout: scaled(60_000))
      end)

    {task, group}
  end

  defp job_state(jobs, id, state) do
    await(
      fn ->
        case Jobs.row(jobs, id) do
          {:ok, %{state: ^state} = row} -> {:ok, row}
          other -> {:waiting, other}
        end
      end,
      scaled(15_000)
    )
  end

  test "a followed run whose host goes away keeps its job, and reads its end once it is back",
       c do
    c = c |> with_down() |> Map.put(:plug, away: 500)
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f11.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; exit 3)

    run = Task.async(fn -> wrapped(c, "toolu_f11", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f11"), scaled(10_000))
    File.write!(c.down, "")

    # The stream gave up at the away bound with no cancel: the wrapper follows the run's row.
    {:ok, _} = read_when(err, started("toolu_f11") <> following("toolu_f11"), scaled(15_000))
    jobs = part(c.tab, :jobs)
    assert {:ok, %{state: "running", cancel: nil}} = Jobs.row(jobs, "run-toolu_f11")
    follow = part(c.tab, :follow)
    assert {:ok, %{state: "sent", cut: "host_away"}} = Runs.Follow.row(follow, "run-toolu_f11")

    File.write!(gate, "go\n")
    File.rm!(c.down)

    assert {:ok, %{status: 3, output: ""}} = Task.await(run, scaled(60_000))
    assert File.read!(Path.join(c.wt, "out.txt")) == "result\n"

    assert File.read!(err) ==
             started("toolu_f11") <> following("toolu_f11") <> "caf-run: fetch done\n"

    assert {:ok, %{state: "exited", code: 3, cancel: nil}} = Jobs.row(jobs, "run-toolu_f11")
  end

  test "the wrapper's INT asks its followed run's cancel, and the job reads canceled", c do
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f12.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after > '#{gate}.after')

    {run, group} = grouped(c, "toolu_f12", command, err)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f12"), scaled(10_000))

    # Only the run's own agent cancels it.
    plug =
      Runs.Plug.init(
        scheduler: fn -> nil end,
        units: fn _, _, _ -> {:ok, %{}} end,
        secret: c.secret,
        follow: fn -> part(c.tab, :follow) end,
        jobs: fn -> part(c.tab, :jobs) end
      )

    other =
      Plug.Test.conn(:post, "/runs", "cancel=run-toolu_f12&agent=fix-2")
      |> Plug.Conn.put_req_header("x-caf-secret", c.secret)
      |> Runs.Plug.call(plug)

    assert other.resp_body == "refused not_yours -\n"
    assert {:ok, %{state: "running", cancel: nil}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f12")

    {:ok, pgid} = await(fn -> whole_line(group) end)

    {:ok, %{status: 0}} =
      Shell.run(host(), program!(:kill), ["-INT", "--", "-" <> pgid], timeout: scaled(5_000))

    assert {:ok, %{status: 130}} = Task.await(run, scaled(30_000))

    assert File.read!(err) ==
             started("toolu_f12") <> "caf-run: interrupted; cancel asked run-toolu_f12\n"

    jobs = part(c.tab, :jobs)
    assert {:ok, %{cancel: "asked"}} = job_state(jobs, "run-toolu_f12", "canceled")

    assert {:ok, %{state: "ended", line: "ended unknown canceled"}} =
             await(
               fn ->
                 case Runs.Follow.row(part(c.tab, :follow), "run-toolu_f12") do
                   {:ok, %{state: "ended"} = row} -> {:ok, row}
                   other -> {:open, other}
                 end
               end,
               scaled(15_000)
             )

    refute File.exists?(gate <> ".after")
  end

  test "an INT after the stream was cut cancels the job the follow reads", c do
    port = first_tree(c)
    :ok = through_proxy(c, port, "followed\n")
    gate = gate(c)
    err = Path.join(c.dir, "f13.err")
    command = ~s(: mix test; read -r x < '#{gate}'; echo after > '#{gate}.after')
    {run, group} = grouped(c, "toolu_f13", command, err)
    assert_receive {:marked, relay}, scaled(30_000)
    cut(c, relay)
    {:ok, _} = read_when(err, started("toolu_f13") <> following("toolu_f13"), scaled(10_000))

    {:ok, pgid} = await(fn -> whole_line(group) end)
    kill = ["-INT", "--", "-" <> pgid]
    {:ok, %{status: 0}} = Shell.run(host(), program!(:kill), kill, timeout: scaled(5_000))
    assert {:ok, %{status: 130}} = Task.await(run, scaled(30_000))

    assert File.read!(err) ==
             started("toolu_f13") <>
               following("toolu_f13") <> "caf-run: interrupted; cancel asked run-toolu_f13\n"

    jobs = part(c.tab, :jobs)
    assert {:ok, %{cancel: "asked"}} = job_state(jobs, "run-toolu_f13", "canceled")
    refute File.exists?(gate <> ".after")
  end

  # F-879, `KeptCancel.tla`: the ask meets a framework that is down, and the wrapper's mark is
  # taken at the next start.
  test "an INT while the framework is down cancels the job at its next start", c do
    port = first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f14.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after > '#{gate}.after')

    {run, group} = grouped(c, "toolu_f14", command, err)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f14"), scaled(10_000))
    :ok = stop_supervised(:tree)
    text = started("toolu_f14") <> following("toolu_f14")
    {:ok, _} = read_when(err, text, scaled(10_000))

    signal(group, "-INT")
    assert {:ok, %{status: 130}} = Task.await(run, scaled(30_000))
    assert File.read!(err) == text <> "caf-run: interrupted; unknown no_answer\n"
    assert [_mark] = File.ls!(Runs.cancels(c.runs))

    tree(c, port)
    line = "ended unknown canceled"
    assert_receive {:told, %{run: "run-toolu_f14", line: ^line}}, scaled(30_000)
    assert {:ok, %{state: "canceled"}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f14")
    assert File.ls!(Runs.cancels(c.runs)) == []
    refute File.exists?(gate <> ".after")
  end

  # F-879: a wrapper that vanished asked no cancel. The run goes on, and its owner ends it.
  test "a KILL of the wrapper alone cancels nothing, and the run's owner then ends it", c do
    test = self()

    owner = fn caller ->
      send(test, {:owner_of, caller})
      {:ok, "app-fix"}
    end

    c = Map.put(c, :plug, owner: owner)
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f15.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after > '#{gate}.after')

    {run, group} = grouped(c, "toolu_f15", command, err)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f15"), scaled(10_000))
    {follow, jobs} = {part(c.tab, :follow), part(c.tab, :jobs)}
    {:ok, [stream]} = ThousandIsland.connection_pids(part(c.tab, :listener))
    watch = Process.monitor(stream)

    signal(group, "-KILL")
    assert {:ok, %{status: 137}} = Task.await(run, scaled(30_000))
    assert_receive {:DOWN, ^watch, :process, _, _}, scaled(10_000)
    assert File.ls!(Runs.cancels(c.runs)) == []
    assert {:ok, %{state: "running", cancel: nil}} = Jobs.row(jobs, "run-toolu_f15")

    # The wrapper's own process is what the owner is read by, and the copy's name is another.
    assert_received {:owner_of, caller}
    row = Runs.Follow.row(follow, "run-toolu_f15")
    assert {:ok, %{owner: "app-fix", agent: "fix-1", caller: ^caller, cancel: nil}} = row
    assert {:ok, %{owner: "app-fix", name: "fix-1"}} = Jobs.row(jobs, "run-toolu_f15")

    assert {:ok, :kept, _} = Runs.Follow.cancel(follow, "run-toolu_f15", :owner)
    line = "ended unknown canceled"
    assert_receive {:told, %{run: "run-toolu_f15", line: ^line}}, scaled(30_000)
    assert {:ok, %{state: "canceled"}} = Jobs.row(jobs, "run-toolu_f15")
    refute File.exists?(gate <> ".after")
  end

  # F-888, `ScriptCut.tla`: the command that waited is gone, and the run goes on to its end.
  test "a cut run's results are owed at its end, and the app reads the job's whole log", c do
    c = Map.put(c, :follow, c.follow ++ [owes: 60_000])
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "c1.err")
    go = "read -r x < '#{gate}'; echo after; echo made > out.txt; exit 2"
    command = ": mix test; echo held; echo held > '#{gate}.ran'; #{go}"
    more = " --data 'suite 7' --fetch out.txt"
    {run, group} = grouped(c, "toolu_c1", command, err, more)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_c1"), scaled(10_000))
    {follow, jobs} = {part(c.tab, :follow), part(c.tab, :jobs)}
    {:ok, %{caller: caller}} = Runs.Follow.row(follow, "run-toolu_c1")
    called = Runs.Follow.called(follow, [caller])
    assert {:ok, [%{state: "sent", data: "suite 7", said: :open}]} = called
    {:ok, [stream]} = ThousandIsland.connection_pids(part(c.tab, :listener))
    watch = Process.monitor(stream)

    :ok = Runs.Follow.mark_cut(follow, [caller])
    signal(group, "-KILL")
    assert {:ok, %{status: 137}} = Task.await(run, scaled(30_000))
    assert_receive {:DOWN, ^watch, :process, _, _}, scaled(10_000)
    test = self()

    results = fn run ->
      {:ok, path} = run.log
      send(test, {:results, run, File.read!(path)})
      {:ok, "1 of 2 tests failed"}
    end

    opts = [follow: follow, dir: Path.join(c.dir, "results"), results: results, interval: 100]
    # In pieces shorter than the log.
    start_supervised!({Runs.Results, opts ++ [log: &Jobs.log(jobs, &1, &2, max: 4)]})
    File.write!(gate, "go\n")
    assert_receive {:results, run, "held\nafter\n"}, scaled(60_000)
    assert %{id: "run-toolu_c1", exit: 2, fetched: ["out.txt"], data: "suite 7"} = run
    assert File.read!(Path.join(c.wt, "out.txt")) == "made\n"

    written = fn ->
      case Runs.Follow.row(follow, "run-toolu_c1") do
        {:ok, %{results: "written"} = row} -> {:ok, row}
        other -> {:waiting, other}
      end
    end

    {:ok, row} = await(written, scaled(10_000))
    assert %{results_text: "1 of 2 tests failed", job: "run-toolu_c1", host: "box"} = row
    refute_received {:told, _}
  end

  test "an owner's cancel of a run whose wrapper still reads ends that wrapper too", c do
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f16.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo after > '#{gate}.after')

    run = Task.async(fn -> wrapped(c, "toolu_f16", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f16"), scaled(10_000))
    assert {:ok, :kept, _} = Runs.Follow.cancel(part(c.tab, :follow), "run-toolu_f16", :owner)
    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))

    assert File.read!(err) ==
             started("toolu_f16") <>
               following("toolu_f16") <>
               "caf-run: the run on box has no end (canceled); its job may still run there\n" <>
               "caf-run: fetch not_fetched\n"

    refute File.exists?(gate <> ".after")
  end

  defp signal(group, name) do
    {:ok, pgid} = await(fn -> whole_line(group) end)
    args = [name, "--", "-" <> pgid]
    {:ok, %{status: 0}} = Shell.run(host(), program!(:kill), args, timeout: scaled(5_000))
  end

  defp whole_line(path) do
    case File.read(path) do
      {:ok, text} -> if String.ends_with?(text, "\n"), do: {:ok, String.trim(text)}, else: :short
      other -> other
    end
  end

  test "a restart while a sent job runs: the wrapper ends with the job's exit and fetched files",
       c do
    port = first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f1.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; exit 3)

    run = Task.async(fn -> wrapped(c, "toolu_f1", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f1"), scaled(10_000))

    :ok = stop_supervised(:tree)
    # The drain ends the stream `follow`, never 69: the wrapper reads its run's row.
    {:ok, _} = read_when(err, started("toolu_f1") <> following("toolu_f1"), scaled(10_000))
    tree(c, port)
    File.write!(gate, "go\n")

    assert {:ok, %{status: 3, output: ""}} = Task.await(run, scaled(90_000))
    assert File.read!(Path.join(c.wt, "out.txt")) == "result\n"

    assert File.read!(err) ==
             started("toolu_f1") <> following("toolu_f1") <> "caf-run: fetch done\n"

    assert {:ok, %{state: "ended", line: "ended exit 3 fetch done"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f1")
  end

  test "ChangeTold: the wrapper names what the run changed, and keeps the command's exit", c do
    first_tree(c)
    err = Path.join(c.dir, "f20.err")
    command = ~s(: mix test; echo lost > lost.txt; echo result > out.txt; exit 3)

    assert {:ok, %{status: 3, output: ""}} = wrapped(c, "toolu_f20", command, err)
    refute File.exists?(Path.join(c.wt, "lost.txt"))

    assert File.read!(err) ==
             started("toolu_f20") <>
               "caf-run: the run changed 1 file(s) on box, not brought back: lost.txt\n" <>
               "caf-run: fetch done\n"
  end

  test "a restart after the job ended: the end is adopted at boot", c do
    port = first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f2.err")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; ) <>
        ~s(echo lost > lost.txt; echo ended > '#{gate}.done'; exit 4)

    run = Task.async(fn -> wrapped(c, "toolu_f2", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f2"), scaled(10_000))

    :ok = stop_supervised(:tree)
    # The job ends on its host while the framework is down.
    File.write!(gate, "go\n")
    {:ok, _} = read_when(gate <> ".done", "ended\n", scaled(10_000))
    tree(c, port)

    assert {:ok, %{status: 4, output: ""}} = Task.await(run, scaled(90_000))
    assert File.read!(Path.join(c.wt, "out.txt")) == "result\n"
    line = "ended exit 4 fetch done changed 1 lost.txt"
    assert_receive {:told, %{run: "run-toolu_f2", what: :ended, line: ^line}}, scaled(5_000)
    assert File.read!(err) =~ "the run changed 1 file(s) on box, not brought back: lost.txt\n"
  end

  test "a job its host has no record of, of a kind safe to repeat, is run again once under a new fence",
       c do
    c = %{c | follow: c.follow ++ [safe: fn _class, cmd -> cmd =~ ~r/^: mix test/ end]}
    first_tree(c)
    once = Path.join(c.dir, "once")
    err = Path.join(c.dir, "f3.err")

    # The first job ends its own process group, its wrapper included: no pid, no status file.
    command =
      ~s(: mix test; if [ -e '#{once}' ]; then echo second > out.txt; exit 0; fi; ) <>
        ~s(echo > '#{once}'; kill -KILL 0)

    assert {:ok, %{status: 0, output: ""}} = wrapped(c, "toolu_f3", command, err)
    assert File.read!(Path.join(c.wt, "out.txt")) == "second\n"
    assert_receive {:told, %{run: "run-toolu_f3", what: :rerun, line: "rerun run-toolu_f3-2"}}
    assert_receive {:told, %{run: "run-toolu_f3", what: :ended, line: "ended exit 0 fetch done"}}

    jobs = part(c.tab, :jobs)
    assert {:ok, %{state: "lost", lease: first}} = Jobs.row(jobs, "run-toolu_f3")
    assert {:ok, %{state: "exited", code: 0, lease: second}} = Jobs.row(jobs, "run-toolu_f3-2")
    assert is_integer(first) and is_integer(second) and second != first

    assert {:ok, %{reruns: 1, job: "run-toolu_f3-2", state: "ended"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f3")

    # The rerun is a run of its own in `Jobs`, and its copy is free too (F-923).
    for run <- ["run-toolu_f3", "run-toolu_f3-2"] do
      ended = fn ->
        hold = Jobs.Holds.get(state_of(jobs).db, run, "box")
        if hold.state in ~w(done ended), do: {:ok, hold}, else: hold
      end

      assert {:ok, %{copy: "+copy-" <> _}} = await(ended)
    end
  end

  test "a run of a kind not safe to repeat is never run again: it is lost, its waiter told", c do
    first_tree(c)
    err = Path.join(c.dir, "f4.err")
    command = ~s(: mix test; kill -KILL 0)

    assert {:ok, %{status: 69, output: ""}} = wrapped(c, "toolu_f4", command, err)

    assert File.read!(err) ==
             started("toolu_f4") <>
               following("toolu_f4") <>
               "caf-run: the run on box has no end (lost); its job may still run there\n" <>
               "caf-run: fetch not_fetched\n"

    assert_receive {:told, %{run: "run-toolu_f4", what: :lost, line: "ended unknown lost"}}
    refute_received {:told, %{what: :rerun}}
    assert {:refused, {:no_job, _}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f4-2")

    assert {:ok, %{reruns: 0, state: "lost"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f4")
  end

  # F-920, `LostJob.tla`'s `LostIsGiven`: the run had asked again when it was cut. A restart ended
  # that request, unsent, so the run's end is its lost job's.
  test "a run whose job was lost and whose next request was never sent ends lost", c do
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f8.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; kill -KILL 0)
    run = Task.async(fn -> wrapped(c, "toolu_f8", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))

    {:ok, db} = Jobs.Table.open(Path.join([c.dir, "jobs", "jobs.db"]))
    job = Jobs.Table.get(db, "run-toolu_f8")
    next = %{id: "run-toolu_f8-2", run: "run-toolu_f8", state: "interrupted", late: "told"}
    :ok = Jobs.Table.put(db, Map.merge(job, Map.merge(next, %{lease: nil, began: nil})))
    File.write!(gate, "go\n")

    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))
    assert_receive {:told, %{run: "run-toolu_f8", what: :lost, line: "ended unknown lost"}}
    assert {:ok, %{state: "lost"}} = Runs.Follow.row(part(c.tab, :follow), "run-toolu_f8")
  end

  test "a passed deadline with the job alive moves the deadline on", c do
    c = %{c | follow: c.follow ++ [floor: 300]}
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f5.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; exit 0)
    run = Task.async(fn -> wrapped(c, "toolu_f5", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    follow = part(c.tab, :follow)

    # Until its row reads sent, its deadline counts the run's own wait (F-874).
    sent = fn ->
      case Runs.Follow.row(follow, "run-toolu_f5") do
        {:ok, %{state: "sent"} = row} -> {:ok, row}
        other -> {:waiting, other}
      end
    end

    {:ok, %{deadline_at: first}} = await(sent, scaled(10_000))

    assert {:ok, %{state: "sent", deadline_at: later}} =
             await(
               fn ->
                 case Runs.Follow.row(follow, "run-toolu_f5") do
                   {:ok, %{deadline_at: at} = row} when at > first -> {:ok, row}
                   other -> {:same, other}
                 end
               end,
               scaled(10_000)
             )

    assert later > first
    File.write!(gate, "go\n")
    assert {:ok, %{status: 0}} = Task.await(run, scaled(60_000))
  end

  test "a rerun is never sent while a start of the run may still land: the run is lost", c do
    # A second host that never answers holds an older start of the run, written as `Jobs` would.
    # The follow reads the last job sent (F-913), so a newer start would be waited for instead.
    far = TestSshd.start(Path.join(c.dir, "far"))
    {:ok, far_programs} = Programs.new(far.host, programs().paths)
    TestSshd.stop(far)
    hosts = Map.put(c.hosts, "far", %{programs: far_programs, dir: Path.join(c.dir, "far-box")})
    safe = [safe: fn _class, cmd -> cmd =~ ~r/^: mix test/ end]
    c = %{c | hosts: hosts, follow: c.follow ++ safe}
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f6.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; kill -KILL 0)
    run = Task.async(fn -> wrapped(c, "toolu_f6", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))

    {:ok, db} = Jobs.Table.open(Path.join([c.dir, "jobs", "jobs.db"]))
    job = Jobs.Table.get(db, "run-toolu_f6")
    later = System.os_time(:millisecond) + 600_000
    other = Path.join(c.dir, "other")
    pending = %{job | id: "run-toolu_f6-0", host: "far", state: "starting", run: "run-toolu_f6"}
    :ok = Jobs.Table.put(db, %{pending | worktree: other, start_until: later, deadline: later})
    File.write!(gate, "go\n")

    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))
    assert_receive {:told, %{run: "run-toolu_f6", what: :lost, line: "ended unknown lost"}}
    refute_received {:told, %{what: :rerun}}
    assert {:refused, {:no_job, _}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f6-2")

    assert {:ok, %{reruns: 0, state: "lost"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f6")
  end

  test "a tell that failed is told again at the next read of the rows", c do
    tries = :counters.new(1, [])
    me = self()

    tell = fn told ->
      :counters.add(tries, 1, 1)

      if :counters.get(tries, 1) == 1 do
        {:unknown, :busy}
      else
        send(me, {:told, told})
        :ok
      end
    end

    c = %{c | follow: Keyword.put(c.follow, :tell, tell)}
    first_tree(c)
    err = Path.join(c.dir, "f7.err")

    assert {:ok, %{status: 0}} = wrapped(c, "toolu_f7", ": mix test; echo ok > out.txt", err)
    assert_receive {:told, %{run: "run-toolu_f7", what: :ended}}, scaled(5_000)
    assert :counters.get(tries, 1) == 2
    follow = part(c.tab, :follow)

    assert {:ok, %{told: 1}} =
             await(
               fn ->
                 case Runs.Follow.row(follow, "run-toolu_f7") do
                   {:ok, %{told: 1} = row} -> {:ok, row}
                   other -> {:untold, other}
                 end
               end,
               scaled(5_000)
             )
  end

  # F-715: the follow reads again through the quiet, asks the cancel through the kill, and then
  # names what a person must stop.
  test "a host that never answers again ends the run unknown, naming its job, host and lease",
       c do
    sshd = TestSshd.start(Path.join(c.dir, "sshd-away"))
    {:ok, remote} = Programs.new(sshd.host, programs().paths)
    hosts = %{"box" => %{programs: remote, dir: Path.join(c.dir, "box-away")}}
    c = %{c | hosts: hosts, follow: c.follow ++ [floor: 300, quiet: 300]}
    c = Map.put(c, :plug, away: 500)
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f8.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; exit 0)
    run = Task.async(fn -> wrapped(c, "toolu_f8", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f8"), scaled(10_000))
    TestSshd.stop(sshd)

    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))
    assert_receive {:told, %{run: "run-toolu_f8", what: :unknown, line: line}}
    assert {:ok, %{lease: lease}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f8")
    assert line =~ ~r/^ended unknown not_stopped \w+ job run-toolu_f8 host box lease #{lease}$/
    assert File.read!(err) =~ "(not_stopped "
    assert {:ok, %{cancel: "asked"}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f8")

    assert {:ok, %{state: "unknown"}} = Runs.Follow.row(part(c.tab, :follow), "run-toolu_f8")
    File.write!(gate, "go\n")
  end

  test "a followed run its Jobs leaves unanswered past the deadline is stopped and ends killed",
       c do
    # No read of the run is answered until the follow asks its cancel of the real `Jobs`.
    answer = fn
      {:cancel, _}, _ -> {:forward, :asked}
      {kind, _}, :start when kind in [:of_run, :result] -> {:reply, {:unknown, :stand_in}, :start}
      _, at -> {:forward, at}
    end

    # F-728: the kill's cancel is settled by `Jobs`' host work, a host round trip.
    c = Map.put(%{c | follow: c.follow ++ [floor: 300, quiet: scaled(3_000)]}, :stand_in, answer)
    port = first_tree(c)
    :ok = through_proxy(c, port, "followed\n")
    gate = gate(c)
    err = Path.join(c.dir, "f11.err")
    command = ~s(: mix test; read -r x < '#{gate}'; echo after > '#{gate}.after')
    run = Task.async(fn -> wrapped(c, "toolu_f11", command, err) end)
    assert_receive {:marked, relay}, scaled(30_000)
    cut(c, relay)

    assert {:ok, %{status: 137, output: ""}} = Task.await(run, scaled(60_000))

    assert File.read!(err) ==
             started("toolu_f11") <>
               following("toolu_f11") <>
               "caf-run: the run on box gave no answer past its deadline; its job was stopped there\n" <>
               "caf-run: fetch not_fetched\n"

    assert {:ok, %{state: "canceled"}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f11")

    assert {:ok, %{line: "ended killed no_answer"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f11")

    refute File.exists?(gate <> ".after")
  end

  # F-715: the follow alone, before a stand-in `Jobs`, for a run already past its deadline.
  defp quiet_follow(c, id, answer) do
    {:ok, jobs} = StandIn.start(nil, answer, self())
    opts = [dir: Path.join(c.dir, "follow"), jobs: jobs, floor: 300, quiet: 300] ++ c.follow
    follow = start_supervised!({Runs.Follow, opts})
    run = %{id: id, agent: "fix-1", key: nil, class: :heavy, command: "mix test", first: 0}
    {:ok, _} = Runs.Follow.ask(follow, run)
    spec = %{where: %{host: "box"}, worktree: c.wt, argv: ["mix", "test"], opts: []}
    :ok = Runs.Follow.job(follow, id, id, spec)
    :ok = Runs.Follow.sent(follow, id, id, 7)
    follow
  end

  test "a Jobs read that does not answer once, then answers the end, gives that end", c do
    ended = %{id: "run-t1", state: "exited", code: 0, lease: 7, host: "box", stale: nil}

    answer = fn
      {:of_run, _}, :start -> {:silent, :answered}
      {:of_run, _}, at -> {:reply, [ended], at}
      {:result, _}, at -> {:reply, {:ok, ended}, at}
      _get, at -> {:reply, nil, at}
    end

    quiet_follow(c, "run-t1", answer)
    assert_receive {:told, %{run: "run-t1", what: what, line: line}}, scaled(15_000)
    assert {what, line} == {:ended, "ended exit 0 fetch not_fetched unknown"}
  end

  test "a run whose Jobs never answers is canceled once the quiet passed, and ends killed", c do
    canceled = %{id: "run-t2", state: "canceled", code: nil, lease: 7, host: "box", stale: nil}

    answer = fn
      {:cancel, _}, _ -> {:reply, {:ok, :asked}, :canceled}
      {:of_run, _}, :canceled -> {:reply, [canceled], :canceled}
      {:result, _}, :canceled -> {:reply, {:ok, canceled}, :canceled}
      _, at -> {:reply, {:unknown, {:jobs, :timeout}}, at}
    end

    quiet_follow(c, "run-t2", answer)

    assert_receive {:told, %{run: "run-t2", what: :ended, line: "ended killed no_answer"}},
                   scaled(10_000)

    assert_received {:asked, {:of_run, _}, first}
    assert_received {:asked, {:cancel, "run-t2"}, asked}
    # The quiet, then the kill: never a cancel at the first unanswered read.
    assert asked - first >= 300
  end

  # F-913, `LostJob.tla`'s `Adopt`: the row names a request that was withdrawn, or cut with its
  # stream, before the row was written again.
  test "AdoptRequest: the follow reads the last job sent, not the request its row names", c do
    job = %{lease: 7, host: "box", stale: nil, code: nil}
    sent = Map.merge(job, %{id: "run-t4-1", state: "running", began: 1})
    asked = Map.merge(job, %{id: "run-t4-2", state: "refused", began: nil})

    answer = fn
      {:of_run, _}, at -> {:reply, [sent, asked], at}
      {:result, id}, at -> {:reply, {:refused, {:no_result, id}}, at}
      _get, at -> {:reply, {:unknown, :stand_in}, at}
    end

    follow = quiet_follow(c, "run-t4", answer)
    spec = %{where: %{host: "box"}, worktree: c.wt, argv: ["mix", "test"], opts: []}
    :ok = Runs.Follow.job(follow, "run-t4", "run-t4-2", spec)
    assert {:ok, %{job: "run-t4-2", unsent: 1}} = Runs.Follow.row(follow, "run-t4")

    assert_receive {:asked, {:get, "run-t4-1"}, _}, scaled(10_000)
    refute_received {:asked, {:get, "run-t4-2"}, _}
  end

  # F-920: the older job was lost, and the newer one was sent before the restart.
  test "LostIsGiven: the follow reads the newer job of a run whose older job was lost", c do
    job = %{lease: 7, host: "box", stale: nil, code: nil, began: 1}
    lost = Map.merge(job, %{id: "run-t5-1", state: "lost", stale: 8, late: "stale"})
    sent = Map.merge(job, %{id: "run-t5-2", state: "running", lease: 8})

    answer = fn
      {:of_run, _}, at -> {:reply, [lost, sent], at}
      {:result, _}, at -> {:reply, {:ok, :none}, at}
      _get, at -> {:reply, {:unknown, :stand_in}, at}
    end

    quiet_follow(c, "run-t5", answer)
    assert_receive {:asked, {:get, "run-t5-2"}, _}, scaled(10_000)
    refute_received {:asked, {:get, "run-t5-1"}, _}
    refute_received {:told, _}
  end

  # F-933, `RunFollow.tla`'s StartingIsSent: read as sent, such a run ended lost.
  test "LostRan: a run whose start never landed is refused, also when read past its deadline",
       c do
    first_tree(c)
    job = %{id: "run-t6", lease: 7, host: "box", project: "p", name: "fix-1", began: 1}
    job = Map.merge(job, %{stale: nil, code: nil})
    never = Map.put(job, :state, "refused")

    # `starting` while the stream follows the run, and the host's proof once it is cut.
    answer = fn
      {:get, _}, :start -> {:reply, Map.put(job, :state, "starting"), :start}
      {:get, _}, :cut -> {:reply, never, :cut}
      {:of_run, _}, _ -> {:reply, [never], :cut}
      {:result, id}, at -> {:reply, {:refused, {:no_result, id}}, at}
      _config, at -> {:forward, at}
    end

    {:ok, jobs} = StandIn.start(part(c.tab, :jobs), answer, self())
    # Its own table: the tree's follow reads every open row of its own, and would end this run.
    opts = [dir: Path.join(c.dir, "follow-t6"), jobs: jobs, floor: 300, quiet: 300] ++ c.follow
    follow = start_supervised!({Runs.Follow, opts})
    run = %{id: "run-t6", agent: "fix-1", key: nil, class: :heavy, command: "mix test", first: 0}
    {:ok, _} = Runs.Follow.ask(follow, run)
    :ok = Runs.Follow.attach(follow, "run-t6", self())
    spec = %{where: %{host: "box"}, worktree: c.wt, argv: ["mix", "test"], opts: []}
    :ok = Runs.Follow.job(follow, "run-t6", "run-t6", spec)

    # Only a run past its deadline is read while its stream follows it. The second read says
    # that the first one was taken.
    assert_receive {:asked, {:get, "run-t6"}, _}, scaled(10_000)
    assert_receive {:asked, {:get, "run-t6"}, _}, scaled(10_000)
    assert {:ok, %{state: "queued"}} = Runs.Follow.row(follow, "run-t6")

    :ok = Runs.Follow.detach(follow, "run-t6")
    assert_receive {:told, %{run: "run-t6", what: what, line: line}}, scaled(10_000)
    assert {what, line} == {:refused, "refused deadline -"}
  end

  test "a job whose cancel is never answered ends unknown, naming its job, host and lease", c do
    answer = fn _, at -> {:reply, {:unknown, {:jobs, :timeout}}, at} end
    follow = quiet_follow(c, "run-t3", answer)
    line = "ended unknown not_stopped jobs job run-t3 host box lease 7"
    assert_receive {:told, %{run: "run-t3", what: :unknown, line: ^line}}, scaled(10_000)
    assert_received {:asked, {:cancel, "run-t3"}, _}
    assert {:ok, %{state: "unknown", kill_at: at}} = Runs.Follow.row(follow, "run-t3")
    assert is_integer(at)
  end
end
