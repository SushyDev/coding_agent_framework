defmodule CodingAgentFramework.MoverSetup do
  @moduledoc """
  The setup `MoverTest` uses: two prepared accounts, `work` and `spare`, and over them, on a real
  tmux server and real dtach sockets in the test's own directory, a `Sessions` that puts
  `Intake`'s waiter hook into a main session's overlay, `Intake` behind Bandit, one `Registry`
  and one `Transcripts` over both accounts, a `Stream`, `Mailbox` with the waiter transport,
  `Acts` and the `Mover`, every cue routed by `Cues` from the parts' own declarations, as the
  embedding app routes them. The `Registry` and the `Stream` read on an interval, so a session
  file or an event log that changes is a cue; the `Transcripts` reads only when asked, so a test
  says when a waiter row's lines are read (`transcript_cue/1`).

  The `Mover`'s launch is the test's (`set_launch/2`): by default the interactive stand-in for a
  main session and the headless one for a delegate, each in the test's directory. The test's
  `clock` (an `Agent` holding ms) is the wall clock of `Sessions` and the `Mover`.

      setup {CodingAgentFramework.MoverSetup, :mover}
  """

  import CodingAgentFramework.TestHost

  # The mover's own bound runs on the test's clock, so it stays a number.
  @subject_timeout 60_000
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias CodingAgentFramework.{Accounts, Acts, ClaudeStandIn, Cues, Grants}

  alias CodingAgentFramework.{
    HeadlessStandIn,
    Holder,
    Host,
    Inlet,
    Intake,
    Mailbox,
    Mover,
    ScopeStandIn
  }

  alias CodingAgentFramework.{Registry, Sessions, Shell, Stream, Tmux, Transcripts}
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Tmux.CLI

  @doc """
  An ExUnit setup; `take_bound:` in the test's tags sets `Mailbox`'s (1 s by default). With
  `scope: true`, `Sessions` holds each process on a scoped host through `scope_stand_in/1`.
  Its `systemctl` is `CodingAgentFramework.ScopeStandIn`'s, whose `left/1` keeps a stopped agent's
  scope loaded, and a settle tries such a one again after 50 ms, then up to 200 ms.
  With `inlet: true`, `Sessions` has an `Inlet`, so it reads a start's pane and its dialogs.
  """
  def mover(ctx) do
    dir = test_dir()
    {:ok, server} = CLI.new(programs(), {:socket, Path.join(dir, "tmux.sock")})
    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(dir) end)

    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work", "spare"])

    dirs =
      for a <- ~w(work spare), into: %{} do
        {:ok, account} = Accounts.prepare(accounts, a, %{})
        File.mkdir_p!(Path.join(account.config_dir, "sessions"))
        # F-831: a move or a switch reads the target's trust of the agents' folder, `dir`.
        trust!(account.config_dir, dir)
        {a, account.config_dir}
      end

    db = Path.join(dir, "caf.db")
    parts = [sessions: Sessions.reads(), mailbox: Mailbox.reads(), mover: Mover.reads()]
    cues = start_supervised!({Cues, parts: parts})
    notify = &Cues.cue(cues, &1)
    read = [programs: programs(), db: db, notify: notify]

    registry = start_supervised!({Registry, [accounts: dirs, interval: 100] ++ read})
    transcripts = start_supervised!({Transcripts, [accounts: ~w(work spare)] ++ read})

    dtach = Path.join(dir, "d")
    File.mkdir_p!(dtach)
    {:ok, holder} = Holder.new(programs(), dtach, timeout: scaled(5_000))
    stream = start_supervised!({Stream, [holder: holder, home: dir, interval: 100] ++ read})
    reaper = start_supervised!({Shell.Reaper, programs: programs()})
    clock = start_supervised!({Agent, fn -> System.os_time(:millisecond) end})
    now = fn -> Agent.get(clock, & &1) end

    # The waiter's command reads the secret from its file (F-863).
    secret_file = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.secret")
    {:ok, secret} = Intake.secret(secret_file)
    intake = start_supervised!({Intake, db: db, host: "test", notify: notify})
    plug = {Intake.Plug, intake: intake, secret: secret}

    http =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(http)

    {:ok, agents} = Agents.open(db, "test")
    tree = fn -> [%{name: "d0", project: "app", parent: "main"} | Agents.read_tree(agents)] end

    mailbox =
      start_supervised!(
        {Mailbox,
         db: db,
         grants: Grants.new(tree, operator: "operator"),
         stream: stream,
         sessions_db: db,
         host: "test",
         intake: intake,
         transcripts: transcripts,
         accounts: accounts,
         take_bound: ctx[:take_bound] || scaled(1_000),
         notify: notify}
      )

    # Only for the tests that ask: the others run on a `Sessions` that cannot read a pane.
    inlet = if ctx[:inlet], do: start_supervised!({Inlet, tmux: server, see: scaled(2_000)})
    # The tree's press bound for that `Inlet`, which `Sessions` and each stop hold (F-828b).
    press = Inlet.press_timeout(Inlet.press_bound_at(scaled(2_000), Tmux.bound(server)))

    sessions =
      start_supervised!(
        {Sessions,
         programs: held_programs(ctx, dir),
         dir: dtach,
         tmux: server,
         registry: registry,
         stream: stream,
         home: dir,
         db: db,
         reaper: reaper,
         notify: notify,
         poll: 50,
         wake: if(ctx[:scope], do: {50, 200}, else: {5_000, 60_000}),
         clock: now,
         inlet: inlet,
         press: press,
         open_to: &Mailbox.open_to(mailbox, &1, status: &2),
         waiter: %{port: port, secret_file: secret_file}}
      )

    acts =
      start_supervised!(
        {Acts, db: Path.join(dir, "acts.db"), start_id: "s1", host: "test", instance: "a"}
      )

    launches = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: :launch))
    facts = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: :facts))

    mover_opts = [
      host: "test",
      sessions: sessions,
      sessions_db: db,
      mailbox: mailbox,
      accounts: accounts,
      usage: nil,
      acts: acts,
      launch: fn row, opts -> launch_with(Agent.get(launches, & &1), dir, row, opts) end,
      facts: fn row -> facts_with(Agent.get(facts, & &1), row) end,
      programs: fn _program -> :ok end,
      clock: now,
      timeout: @subject_timeout,
      stop: 5_000,
      press: press
    ]

    for {key, pid} <- [sessions: sessions, mailbox: mailbox], do: Cues.started(cues, key, pid)

    ctx = %{dir: dir, cues: cues, mover_opts: mover_opts}

    {:ok,
     dir: dir,
     dirs: dirs,
     accounts: accounts,
     server: server,
     cues: cues,
     registry: registry,
     transcripts: transcripts,
     stream: stream,
     sessions: sessions,
     mailbox: mailbox,
     acts: acts,
     clock: clock,
     agents: agents,
     launches: launches,
     facts: facts,
     mover_opts: mover_opts,
     mover: restart(ctx)}
  end

  @doc "Starts a `Mover` with the setup's options, named to `Cues`, in place of any earlier one."
  def restart(ctx) do
    spec = Supervisor.child_spec({Mover, ctx.mover_opts}, id: make_ref(), restart: :temporary)
    pid = start_supervised!(spec)
    Cues.started(ctx.cues, :mover, pid)
    Process.put(:mover, pid)
    pid
  end

  @doc """
  Writes `line` into the pane of agent `name` as one checked write, which the interactive
  stand-in reads as a line.
  """
  def type(ctx, name, line) do
    {:ok, panes} = Tmux.list_panes(ctx.server)
    %{pane: pane} = Enum.find(panes, &(&1.tag == name))
    Tmux.write(ctx.server, pane, name, {:line, line})
  end

  @doc """
  Writes the `.claude.json` of the account at `config_dir` with `folder` trusted, as a person's
  answer to the trust dialog would (F-831), and nothing else.
  """
  def trust!(config_dir, folder) do
    state = %{"projects" => %{folder => %{"hasTrustDialogAccepted" => true}}}
    File.write!(Path.join(config_dir, ".claude.json"), JSON.encode!(state))
  end

  @doc """
  The `Mover`'s launch from now on: a function of the agent row, or of the row and the options
  the `Mover` gives it (`[timeout: ms]`, F-581).
  """
  def set_launch(ctx, fun), do: Agent.update(ctx.launches, fn _ -> fun end)

  @doc """
  The `Mover`'s `facts:` from now on (F-788): a function of the agent row. Until one
  is set, every read is `{:not_read, :no_facts}`.
  """
  def set_facts(ctx, fun), do: Agent.update(ctx.facts, fn _ -> fun end)

  defp facts_with(nil, _row), do: {:not_read, :no_facts}
  defp facts_with(fun, row), do: fun.(row)

  defp launch_with(nil, dir, row, _opts), do: launch(dir, row)
  defp launch_with(fun, _dir, row, _opts) when is_function(fun, 1), do: fun.(row)
  defp launch_with(fun, _dir, row, opts), do: fun.(row, opts)

  @doc "The default launch: the interactive stand-in for a main session, the headless for a delegate."
  def launch(dir, %{kind: "delegate"}), do: {:ok, headless(dir)}
  def launch(dir, _row), do: {:ok, interactive(dir)}

  @doc "An interactive stand-in's launch in `dir`, which writes its session file at its start."
  def interactive(dir) do
    [role: :parent, cwd: dir, claude: ClaudeStandIn.write!(dir, :at_start)] ++ shared(dir)
  end

  @doc """
  A headless stand-in's launch in `dir`, as a delegate of `main`, in the real release's shape:
  it writes its init only after it read a first line (F-152), so a start carries one (`first/0`)
  and every `Mover` resume of it does (F-193).
  """
  def headless(dir) do
    [role: :delegate, parent: "main", cwd: dir, claude: HeadlessStandIn.write!(dir)] ++
      shared(dir)
  end

  @doc "A headless start's first line, as `Delegates` writes its brief: `first:` for `Sessions`."
  def first, do: [first: %{uuid: "b0000000-0000-4000-8000-000000000001", text: "begin"}]

  @doc """
  The path of the file that makes `scope_stand_in/1` answer as `systemd-run` does for a unit
  still loaded. Each refusal it answers adds a line to `<dir>/scope-refused`.
  """
  def scope_loaded(dir), do: Path.join(dir, "scope-loaded")

  # `systemd-run --scope` for a test: while `scope_loaded/1`'s file exists it fails with
  # systemd's own words for a unit still loaded; else it runs the command after its options.
  defp scope_stand_in(dir) do
    path = Path.join(dir, "systemd-run")
    refused = Path.join(dir, "scope-refused")

    File.write!(path, """
    #!#{program!(:sh)}
    if [ -e "#{scope_loaded(dir)}" ]; then
      echo "$6" >> "#{refused}"
      echo "Failed to start transient scope unit: Unit ${6#--unit=}.scope was already loaded or has a fragment file." >&2
      exit 1
    fi
    while [ "${1#--}" != "$1" ]; do shift; done
    exec "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp held_programs(%{scope: true}, dir),
    do:
      programs(Host.local("test", program!(:kill), scope: :systemd_user), %{
        systemd_run: scope_stand_in(dir),
        systemctl: ScopeStandIn.systemctl(dir)
      })

  defp held_programs(_ctx, _dir), do: programs()

  defp shared(dir) do
    env = %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"}
    [model: "opus", env: env, tool_timeout: 3_600_000]
  end
end
