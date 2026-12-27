defmodule CodingAgentFramework.SessionsSetup do
  @moduledoc """
  The setup `SessionsTest` and `AgentsSourceTest` share: a `Sessions` on a real tmux server
  and real dtach sockets in the test's own directory, with its tmux server, a `Registry` of one
  prepared account, a `Stream` for its delegates, a `Shell.Reaper` for its worktrees' commands,
  and a clock the test moves; and the launches
  of stand-ins for Claude Code: interactive (`CodingAgentFramework.ClaudeStandIn`) and headless
  (`CodingAgentFramework.HeadlessStandIn`).

  It compiles only for tests. It lives in `caf_sessions`, not `caf_test`, because it uses
  `Sessions`, and `caf_test` may not use an app above it.

      setup {CodingAgentFramework.SessionsSetup, :sessions}
  """

  import CodingAgentFramework.TestHost
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1, stop_supervised!: 1]

  alias CodingAgentFramework.{Accounts, ClaudeStandIn, HeadlessStandIn, Holder, Registry}
  alias CodingAgentFramework.{Inlet, ScreenStandIn, Sessions, Shell, Store, Stream, Tmux}
  alias CodingAgentFramework.Sessions.{Table, Turn}
  alias CodingAgentFramework.Stream.Fold
  alias CodingAgentFramework.Tmux.CLI

  @doc """
  An ExUnit setup. Its `opts` start another `Sessions` on the same table; its cues, and
  `Stream`'s, which reads every 100 ms, come to the test as `{:cue, cue}`. The test's `clock` is an `Agent` holding ms, `open` an `Agent` holding
  the `Mailbox` rows `open_to:` answers (`%{{name, :open | :sending} => ids}`), and `server` its
  tmux server.
  """
  def sessions(_context) do
    dir = test_dir()
    {:ok, server} = CLI.new(programs(), {:socket, Path.join(dir, "tmux.sock")})
    on_exit(fn -> Tmux.kill_server(server) end)

    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work"])
    {:ok, account} = Accounts.prepare(accounts, "work", %{})
    File.mkdir_p!(Path.join(account.config_dir, "sessions"))
    db = Path.join(dir, "caf.db")

    registry =
      start_supervised!(
        {Registry,
         programs: programs(),
         accounts: %{"work" => account.config_dir},
         db: db,
         interval: 3_600_000,
         follow: 3_600_000}
      )

    dtach = Path.join(dir, "d")
    File.mkdir_p!(dtach)
    {:ok, holder} = Holder.new(programs(), dtach, timeout: scaled(5_000))
    me = self()
    clock = start_supervised!({Agent, fn -> System.os_time(:millisecond) end})
    # Stream reads on its own and cues the test, so a test waits on its announced read.
    stream_opts = [
      programs: programs(),
      holder: holder,
      home: dir,
      db: db,
      interval: 100,
      notify: &send(me, {:cue, &1})
    ]

    stream = start_supervised!(Supervisor.child_spec({Stream, stream_opts}, id: Stream))
    reaper = start_supervised!({Shell.Reaper, programs: programs()})
    # Mailbox's open rows as the test sets them: `{name, :open | :sending}` to ids.
    open = start_supervised!(Supervisor.child_spec({Agent, fn -> %{} end}, id: :open))

    opts = [
      open_to: fn name, which -> {:ok, Agent.get(open, &Map.get(&1, {name, which}, []))} end,
      reaper: reaper,
      programs: programs(),
      dir: dtach,
      tmux: server,
      registry: registry,
      stream: stream,
      home: dir,
      db: db,
      notify: &send(me, {:cue, &1}),
      poll: 50,
      clock: fn -> Agent.get(clock, & &1) end,
      # The tree's press bound, for an `Inlet` on this server at the tests' `see:` (F-828b).
      press: press(scaled(2_000), server)
    ]

    {:ok, table} = Table.open(db)
    # A start can answer before its stand-in records its pid; the seal makes that one exit.
    on_exit(fn -> end_recorded(dir) end)

    {:ok,
     dir: dir,
     account: account,
     server: server,
     holder: holder,
     table: table,
     opts: opts,
     press: opts[:press],
     clock: clock,
     open: open,
     registry: registry,
     stream: stream,
     stream_opts: stream_opts,
     sessions: start_supervised!(Supervisor.child_spec({Sessions, opts}, restart: :temporary))}
  end

  @doc """
  Puts bytes that are no term where `session`'s fold was stored, as nothing in the framework does,
  and starts this setup's `Stream` on them (F-978); with nil, starts it again as it is. Answers
  `ctx` with the new `Stream`, which its `Sessions` has from here on.

      ctx = SessionsSetup.unreadable(ctx, sid)
  """
  def unreadable(ctx, session) do
    stop_supervised!(Stream)
    {:ok, db} = Stream.Table.open(ctx.stream_opts[:db])
    sql = "UPDATE stream_delegates SET fold = ?1 WHERE session = ?2"
    if session, do: Store.query(db, sql, [{:blob, "not a term"}, session])
    stream = start_supervised!(Supervisor.child_spec({Stream, ctx.stream_opts}, id: Stream))
    :sys.replace_state(ctx.sessions, &%{&1 | stream: stream}, scaled(5_000))
    %{ctx | stream: stream}
  end

  @doc """
  The press's `timeout:` the tree gives every caller of a press (F-828b), for an `Inlet` whose
  `see:` is `see` on tmux server `server`: `Inlet.press_timeout/1` of `Inlet.press_bound_at/2`.
  This setup's `opts` and `press` hold it for `see` `scaled(2_000)`; a test whose `Inlet` reads
  longer passes its own.

      Keyword.put(ctx.opts, :press, SessionsSetup.press(10_000, ctx.server))
  """
  def press(see, server), do: Inlet.press_timeout(Inlet.press_bound_at(see, Tmux.bound(server)))

  @doc """
  Starts session `name` by `Sessions.start/4` on `ctx.account`, for a test that waits on the
  start's startup dialog (F-404's new-2). This setup's clock moves only when a test moves it,
  so a start that never reads its pane has no deadline of its own and would answer the
  caller's bare 60 s timeout. Once `bound` ms pass with no answer (`scaled(15_000)`, at most
  40 s, by default), this moves the clock past the start's deadline, so the start answers as
  its deadline makes it, and answers `{:late, answer, row}`: `row` holds the agent row's
  `status`, `reason`, `release` and `viewer`, so a failure says which step left the pane
  unread. In time, it answers the start's own answer.

      assert {:unknown, {:dialog, :trust}} = SessionsSetup.start_on_dialog(ctx, sessions, "main", launch)
  """
  def start_on_dialog(ctx, sessions, name, launch, bound \\ nil) do
    bound = bound || min(scaled(15_000), 40_000)
    late = scaled(20_000)
    # The call outlasts both waits here: a scaled `bound` can pass its own default of 60 s, and
    # the call would then answer its timeout before the clock moves.
    opts = [timeout: bound + late]
    task = Task.async(fn -> Sessions.start(sessions, name, ctx.account, launch, opts) end)

    case Task.yield(task, bound) do
      {:ok, answer} ->
        answer

      nil ->
        # Past any start's deadline: its timeout and a worktree's budget are far less.
        Agent.update(ctx.clock, &(&1 + 3_600_000))

        answer =
          case Task.yield(task, late) || Task.shutdown(task, :brutal_kill) do
            {:ok, answer} -> answer
            _ -> {:unknown, :no_answer_past_the_deadline}
          end

        row = Table.get(ctx.table, "test", name) || %{}
        {:late, answer, Map.take(row, [:status, :reason, :release, :viewer])}
    end
  end

  @doc """
  Waits on `Stream`'s cue until session `id`'s fold satisfies `ok?`, and answers it (F-183's
  new-6). `Stream` reads on its own interval here and announces each read that wrote; the fold
  is checked first and again at each cue, so one that came before the wait is not missed.
  Raises when no cue makes it true within `timeout` ms.
  """
  def stream_until(ctx, id, ok?, timeout \\ scaled(10_000)),
    do: wait_stream(ctx, id, ok?, System.monotonic_time(:millisecond) + timeout)

  @doc """
  Waits on `Stream`'s cue until session `id`'s turn reads ended (`Sessions.Turn.stream/1`) with
  no line of it still waiting for its replay: what a stop of it needs.
  """
  def turn_ended(ctx, id, timeout \\ scaled(10_000)),
    do: stream_until(ctx, id, &(Turn.stream(&1) == :ended and Fold.writing(&1) == []), timeout)

  defp wait_stream(ctx, id, ok?, deadline) do
    {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
    row = Enum.find(rows, &(&1.session == id))

    if row && holds?(ok?, row) do
      row
    else
      receive do
        {:cue, %{topic: "stream:" <> _}} -> wait_stream(ctx, id, ok?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise ExUnit.AssertionError, message: "no Stream cue made it so: #{inspect(row)}"
      end
    end
  end

  defp holds?(ok?, row) do
    ok?.(row) == true
  rescue
    _ -> false
  end

  @doc """
  Types `line` and Enter into the viewer pane of session `name`, as a person would: the
  interactive stand-in reads it as a line.
  """
  def type(ctx, name, line) do
    {:ok, panes} = Tmux.list_panes(ctx.server)
    %{pane: pane} = Enum.find(panes, &(&1.tag == name))
    Tmux.write(ctx.server, pane, name, {:line, line})
  end

  @doc """
  The launch options of an interactive stand-in in the test's directory that writes its file in
  `mode`. It runs as a parent: a delegate is headless (`headless/2`).
  """
  def launch(ctx, mode) do
    claude = ClaudeStandIn.write!(ctx.dir, mode)

    [
      role: :parent,
      cwd: ctx.dir,
      claude: claude,
      model: "opus",
      env: env(ctx),
      prompt: "brief",
      tool_timeout: 3_600_000
    ]
  end

  @doc """
  Waits until the `Registry` stored the session of `pid` as `idle`, its start prompt's turn over.

  A pass of `Mailbox` looks at the rows the `Registry` stored at its last read, and this one reads
  only when asked: its interval is an hour and it sends no `registry` cue. A start may have read the
  file `busy`, inside its prompt's turn. Every later look then finds a turn running, which no
  timer reads again, and no row is typed (F-881). So a test that types into a session it just
  started calls this first. `pid` is the session of `ScreenStandIn`.
  """
  def stored_idle(ctx, pid) do
    {:ok, _} = await(fn -> ScreenStandIn.settled(ctx.dir, pid) end, scaled(10_000))

    {:ok, _} =
      await(
        fn ->
          {:ok, _} = Registry.read(ctx.registry)
          {:ok, %{rows: rows}} = Registry.rows(ctx.registry, "work")
          row = Enum.find(rows, &(&1.pid == pid))
          if match?(%{status: "idle"}, row), do: {:ok, row}, else: row
        end,
        scaled(10_000)
      )

    :ok
  end

  @doc """
  The launch options of a delegate of main session `main`: a headless stand-in that writes its
  init in `mode`. In `:on_message`, the real release's shape (F-152), the launch carries the
  first line the start writes right after its hold, `first:` (`first/1`), as `Delegates` hands
  it the row `Mailbox` marked; without it such a start is never confirmed.
  """
  def headless(ctx, mode) do
    claude = HeadlessStandIn.write!(ctx.dir, mode)

    [
      role: :delegate,
      parent: "main",
      cwd: ctx.dir,
      claude: claude,
      model: "opus",
      env: env(ctx),
      tool_timeout: 3_600_000
    ] ++ if(mode == :on_message, do: [first: first()], else: [])
  end

  @doc "A first line for a headless start: the text `brief` under a uuid of its own."
  def first, do: %{uuid: CodingAgentFramework.Stream.uuid(), text: "brief"}

  @doc """
  A program that runs the stand-in `claude` only once the test opens its gate, and the gate's
  path. A start then holds its process and writes its first line, and no init can come until
  `File.write!(gate, "")`, so a test acts between the hold and the check's confirm (F-818). The
  program waits by `exec`, so the held record's pid is the stand-in's. It polls for the gate by
  `TestHost.shell_until_file/2`, and exits 1 when none came: its test is over, and its directory
  gone. With no bound, such a program ran for ever (F-984). Only for a role that reads no
  release, as a delegate: `claude --version` would wait for the gate too.

      {claude, gate} = SessionsSetup.gated(ctx, HeadlessStandIn.write!(ctx.dir, :on_message))
  """
  def gated(ctx, claude) do
    gate = Path.join(ctx.dir, "gate-#{System.unique_integer([:positive])}")
    path = gate <> ".sh"
    wait = ~s(#{shell_until_file(gate)}\n[ -e "#{gate}" ] || exit 1)
    File.write!(path, ~s(#!#{program!(:sh)}\n#{wait}\nexec "#{claude}" "$@"\n))
    File.chmod!(path, 0o755)
    {path, gate}
  end

  defp env(ctx),
    do: %{home: ctx.dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"}
end
