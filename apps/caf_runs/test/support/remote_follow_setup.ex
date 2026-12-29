defmodule CodingAgentFramework.RemoteFollowSetup do
  @moduledoc """
  The setup the `RemoteFollow…Test` modules share (F-456, `RunFollow.tla`), and the steps more
  than one of them takes. The host is a test sshd of the test's own (`TestSshd`). The tree is the
  app's, in its order, with the follow right after `Jobs`, started again on the same port.

  The tests are in several modules, since the tests of one module run one after another (F-1018).

      setup {CodingAgentFramework.RemoteFollowSetup, :follow}
  """

  import CodingAgentFramework.TestHost
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised: 1]

  alias CodingAgentFramework.{Copies, Jobs, Programs, Runs, Scheduler, Shell, TestSshd}

  @subject_follow_wait 1_000
  @subject_drain_timeout 2_000

  @doc "An ExUnit setup: the test's folder, worktree, host and policy. The tree is not started."
  def follow(_tags) do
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
    @moduledoc false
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

  @doc "The process of the tree's part `key`, or nil."
  def part(tab, key) do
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
          follow_wait: @subject_follow_wait,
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
       thousand_island_options: [shutdown_timeout: scaled(20_000)]}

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
      child(c.tab, :drain, fn -> {Runs.Drain, timeout: @subject_drain_timeout} end, 8_000)
    ]

    start = {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    start_supervised(%{id: :tree, type: :supervisor, start: start})
  end

  @doc """
  The node again on its port, once the old listener's socket is closed.
  """
  def tree(c, port), do: {:ok, _sup} = await(fn -> start_tree(c, port) end, scaled(10_000))

  @doc """
  A port below the kernel's ephemeral range, so no outgoing connection takes it while the
  node is down; the wrapper is written for it.
  """
  def first_tree(c, tries \\ 10) do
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

  @doc """
  The call as Claude Code runs it once the policy rewrote it, with `--fetch out.txt`, in the
  agent's worktree, its errors to `err`.
  """
  def wrapped(c, id, command, err) do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

    {:allow, updated_input: %{"command" => line}} =
      pre.(Map.put(event, :tool_input, %{"command" => command}))

    line = String.replace(line, " --host ", " --fetch out.txt --host ", global: false)
    sh = "cd '#{c.wt}' && #{line} 2> '#{err}'"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(90_000))
  end

  @doc "A named pipe that a job's command reads, so it runs until the test writes to it."
  def gate(c) do
    gate = Path.join(c.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    gate
  end

  @doc "The wrapper's line for a job that started."
  def started(id), do: "caf-run: started on box (job run-#{id})\n"

  @doc "The wrapper's line for a run it follows by its row."
  def following(id), do: "caf-run: following run-#{id} on box to its end\n"

  @doc """
  F-559: a proxy in front of the listener, and the wrapper written for it, so a test can close
  one wrapper's connection for real. Each connection is a relay process of its own, which
  sends `{:marked, relay}` once the listener's side sent `marker`, and closes both its sockets
  when sent `:cut`.
  """
  def through_proxy(c, port, marker) do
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

  @doc """
  Cuts the wrapper's stream at the proxy, and waits for the listener's process that streamed
  it to end, which it does once a write to the wrapper fails. Only that stream is open then.
  """
  def cut(c, relay) do
    {:ok, [stream]} = ThousandIsland.connection_pids(part(c.tab, :listener))
    watch = Process.monitor(stream)
    send(relay, :cut)
    assert_receive {:DOWN, ^watch, :process, _, _}, scaled(10_000)
  end
end
