defmodule CodingAgentFramework.MailboxLoginTest do
  @moduledoc """
  A row to a session whose screen shows its login lost (F-582, `Login.tla`'s Type and Pickup),
  over a real `Sessions`, `Inlet`, `Logins` and `Mailbox`, on this test's own tmux server and
  dtach sockets. `ScreenStandIn` plays the session: its turns end on the logged-out line until
  its config directory's `.credentials.json` changes. A shell script plays the panel's
  `claude auth login`, which writes that file for the code `good-code`. The test hands
  `Mailbox` each `logins:` cue, as `Cues` does in the tree. Nothing starts the real Claude Code.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Grants, Inlet, Logins, Mailbox, ScreenStandIn, Tmux}
  alias CodingAgentFramework.{Registry, Sessions, SessionsSetup, Store, Transcripts}
  alias CodingAgentFramework.Mailbox.{Table, Transport}

  @logged_in ~s({"loggedIn": true, "authMethod": "claude.ai", "loginExpiresAt": null})

  @login """
  dir=$1
  printf 'Paste code here if prompted > '
  read -r code
  if [ "$code" = good-code ]; then
    printf '{"claudeAiOauth":{"accessToken":"new"}}' > "$dir/.credentials.json"
    printf 'Login successful.\\n'
    exit 0
  fi
  exit 1
  """

  # The Mailbox's Inlet in the tests of a refusal: it refuses the first typed write for
  # `why`, and hands every other call on to the real one.
  defmodule RefusesOnce do
    use GenServer

    def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

    @impl true
    def init({inlet, why}), do: {:ok, %{inlet: inlet, why: why, refused: 0}}

    @impl true
    def handle_call({{:type, _, _, _, _}, _, _}, _from, %{refused: 0} = s),
      do: {:reply, {:refused, s.why}, %{s | refused: 1}}

    def handle_call(:refused, _from, s), do: {:reply, s.refused, s}
    def handle_call(request, _from, s), do: {:reply, GenServer.call(s.inlet, request, 15_000), s}
  end

  setup {SessionsSetup, :sessions}

  setup ctx do
    me = self()
    db = Path.join(ctx.dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ~w(work spare))
    script = Path.join(ctx.dir, "claude-login.sh")
    File.write!(script, @login)

    login = fn name ->
      {:ok, config} = Accounts.config_dir(accounts, name)
      {:ok, [program!(:sh), script, config]}
    end

    lopts = [
      accounts: accounts,
      host: "test",
      db: db,
      run: fn _ -> {:ok, %{status: 0, output: @logged_in}} end,
      notify: &send(me, {:logins, &1}),
      tmux: ctx.server,
      sh: program!(:sh),
      login: login,
      tick: 50
    ]

    logins = start_supervised!({Logins, lopts})
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    lost = &Logins.lost(logins, &1, &2, session: &3, timeout: scaled(5_000))

    pane = fn account, session ->
      send(me, {:pane_login, account, session})
      Logins.pane_login(logins, account, session, timeout: scaled(5_000))
    end

    :ok = stop_supervised(Sessions)
    opts = Keyword.merge(ctx.opts, inlet: inlet, look: 50, logged_out: lost, pane_login: pane)
    sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :lost))

    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      inlet: inlet,
      registry: ctx.registry,
      transcripts: transcripts,
      accounts: accounts,
      marked: &Logins.marked(logins, &1, timeout: scaled(5_000)),
      take_bound: scaled(1_000),
      home: ctx.dir
    ]

    # While `unread` is 1, the account's mark does not answer (`Logins` busy or gone); while it is
    # 2, it is refused. With `silent`, the test ends each wait for the answer itself.
    unread = :atomics.new(1, [])
    marked = mopts[:marked]

    mark = fn account ->
      case :atomics.get(unread, 1) do
        0 -> marked.(account)
        1 -> no_answer(me, account, ctx[:silent])
        2 -> {:refused, :no_marked}
      end
    end

    why = ctx[:refuses_once]
    typed = if why, do: start_supervised!({RefusesOnce, {inlet, why}}), else: inlet
    mopts = Keyword.merge(mopts, marked: mark, inlet: typed)

    {:ok, mtable} = Table.open(db)
    mailbox = start_supervised!({Mailbox, mopts})

    {:ok,
     logins: logins,
     inlet: inlet,
     typed: typed,
     sessions: sessions,
     mailbox: mailbox,
     mtable: mtable,
     unread: unread,
     db: db}
  end

  # Type's guard and Pickup: no row goes into the logged-out screen while the mark is set; the
  # panel's `done` clears it and is cued, the row goes in, and its turn runs on the new login.
  # The look then reads the turn's screen and clears the session's record (Clear).
  test "a row waits while the mark is set and goes in after the panel's login is done", ctx do
    main = lost_session(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, one)
    assert ScreenStandIn.submitted(ctx.dir) == ["hello"]
    assert {:ok, %{"main" => %{id: ^one, why: why}}} = Mailbox.held(ctx.mailbox)
    assert why =~ "account work lost its login"

    login_done(ctx, "work")

    %{uuid: uuid} = Table.get(ctx.mtable, one)
    line = "From d1 (message): go on [delivery #{uuid}]"
    assert {:ok, ["hello", ^line]} = submitted(ctx, 2)
    user_line(main, line)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))

    assert {:ok, :cleared} =
             await(fn -> if record(ctx) == nil, do: {:ok, :cleared} end, scaled(10_000))
  end

  # TypeOther: another account's `done` clears only that account's mark; this session's row
  # stays queued and nothing is typed into it.
  test "another account's done login leaves a lost session's row queued", ctx do
    lost_session(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    # Both accounts marked; only spare is logged in again.
    assert :ok = Logins.lost(ctx.logins, "spare", :expired)
    login_done(ctx, "spare")

    assert %{status: "queued"} = Table.get(ctx.mtable, one)
    assert ScreenStandIn.submitted(ctx.dir) == ["hello"]
    assert {:ok, true} = Logins.marked(ctx.logins, "work")
    assert {:ok, false} = Logins.marked(ctx.logins, "spare")
  end

  # F-857, `Login.tla`'s PaneRead: a person types `/login` into the pane, whose success line the
  # look reads. The session failed under the mark, so the login is checked once for that line;
  # the check reads it logged in and clears the mark, and the held row goes in. Each look reads
  # the line until the row's turn draws under it, so a second check would show here.
  test "a pane login's success line checks the login once and lets the held row in", ctx do
    main = lost_session(ctx)
    sid = main.session_id
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, one)

    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == "main" && &1.pane))
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "main", {:text, "/login"})
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "main", {:keys, ["Enter"]})

    assert_receive {:pane_login, "work", ^sid}, scaled(10_000)
    assert {:ok, false} = await(fn -> unmarked(ctx) end, scaled(10_000))
    cued(ctx.mailbox, %{topic: "logins:test", ids: []})

    %{uuid: uuid} = Table.get(ctx.mtable, one)
    line = "From d1 (message): go on [delivery #{uuid}]"
    assert {:ok, ["hello", "/login", ^line]} = submitted(ctx, 3)
    refute_received {:pane_login, _, _}
  end

  # F-881: the one cue of the login's end meets a mark that does not answer. No later cue comes,
  # as in a quiet tree, so only the Mailbox's own timer can hand the row in.
  test "a row goes in after a login whose cue met a mark that did not answer", ctx do
    lost_session(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    unread(ctx)
    login_done(ctx, "work")
    assert ScreenStandIn.submitted(ctx.dir) == ["hello"]
    assert {:ok, %{"main" => %{id: ^one, why: why}}} = Mailbox.held(ctx.mailbox)
    assert why =~ "account work's login could not be read yet"
    refute why =~ "lost its login"
    answers(ctx)
    goes_in(ctx, one)
  end

  # F-881: a mark that is refused stays so until a cue: the row is held, and no timer is armed.
  test "a mark that is refused holds the row and arms no timer", ctx do
    lost_session(ctx)
    :atomics.put(ctx.unread, 1, 2)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    login_done(ctx, "work")
    assert %{status: "queued", attempt: nil} = Table.get(ctx.mtable, one)
    assert %{pass_timer: nil} = state_of(ctx.mailbox)
    assert {:ok, %{"main" => %{why: why}}} = Mailbox.held(ctx.mailbox)
    assert why =~ "account work lost its login"
  end

  # F-881: `Logins` stays silent. The pass asks for the mark once, in its task, though two rows
  # wait: the Mailbox answers meanwhile, and later passes do not ask again until the timer's.
  @tag :silent
  test "a silent mark is asked once per pass, and never stops the Mailbox", ctx do
    lost_session(ctx)
    unread(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    assert_receive {:asked, "work", task}, scaled(5_000)
    assert %{pass: pass} = state_of(ctx.mailbox)
    assert is_reference(pass)

    # The pass waits for the mark here. A send and a read are answered, and ask nothing.
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "and on")
    assert {:ok, %{"main" => %{id: ^one}}} = Mailbox.held(ctx.mailbox)
    refute_received {:asked, _, _}
    send(task, :no_answer)

    # The pass the second row asked for, and one more, find the answer still young.
    cue(ctx)
    assert %{pass_timer: timer} = state_of(ctx.mailbox)
    assert is_reference(timer)
    refute_received {:asked, _, _}

    # The timer's pass asks again, once.
    assert_receive {:asked, "work", task}, scaled(10_000)
    send(task, :no_answer)
    cue(ctx)
    refute_received {:asked, _, _}
    assert for(id <- [one, two], do: Table.get(ctx.mtable, id).status) == ~w(queued queued)
  end

  # F-881: the first write after the login meets a dialog. A screen's refusal is final for the
  # text (F-540): one wake line goes in its place at once, and the row stays queued behind it.
  @tag refuses_once: {:screen, %{state: :dialog, kind: :menu, options: ["Yes"], selected: "Yes"}}
  test "a row a dialog refused after the login gets one wake line and stays queued", ctx do
    lost_session(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    login_done(ctx, "work")

    %{uuid: uuid} = Table.get(ctx.mtable, one)
    wake = Transport.Typed.wake(uuid)
    assert {:ok, ["hello", ^wake]} = submitted(ctx, 2)
    cue(ctx)

    assert %{status: "queued", attempt: ~s(["screen",) <> _, woke_at: at} =
             Table.get(ctx.mtable, one)

    assert is_integer(at)
    assert ScreenStandIn.submitted(ctx.dir) == ["hello", wake]
    assert GenServer.call(ctx.typed, :refused) == 1
  end

  # F-881: the store's write lock is held for the whole of the cue's pass. The pass writes the
  # row's mark, so it is skipped, and the Mailbox's timer makes it again (F-810).
  test "a row goes in after a login whose cue met a busy store", ctx do
    lost_session(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    cue = login_ended(ctx, "work")
    {:ok, held} = await(fn -> with({:refused, :held} <- Store.hold(ctx.db), do: nil) end)
    cued(ctx.mailbox, cue)
    Store.let_go(held)
    assert %{busy: %{skipped: skipped}} = state_of(ctx.mailbox)
    assert skipped > 0
    goes_in(ctx, one)
  end

  # F-881: the Inlet refuses the row once after the login; the timer hands it on again (F-844).
  @tag refuses_once: {:logged_out, :expired}
  test "a row the Inlet refused once after the login goes in", ctx do
    lost_session(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    login_done(ctx, "work")
    goes_in(ctx, one)
    assert GenServer.call(ctx.typed, :refused) == 1
  end

  # F-881: the Registry's stored row still says `busy` from a read inside a turn that ended
  # since. The pass looks at stored rows only, so this row waits for the Registry's next read.
  test "a row held by a stale busy session row goes in at the Registry's next read", ctx do
    main = lost_session(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "go on")
    file = Path.join([ctx.account.config_dir, "sessions", "#{main.pid}.json"])
    idle = File.read!(file)
    assert idle =~ ~s("idle")
    File.write!(file, String.replace(idle, ~s("idle"), ~s("busy")))
    assert {:ok, _} = Registry.read(ctx.registry)
    File.write!(file, idle)

    login_done(ctx, "work")
    assert %{status: "queued", attempt: "running"} = Table.get(ctx.mtable, one)
    assert %{pass_timer: nil} = state_of(ctx.mailbox)

    assert {:ok, _} = Registry.read(ctx.registry)
    cued(ctx.mailbox, %{topic: "registry:test:work", ids: []})
    goes_in(ctx, one)
  end

  defp goes_in(ctx, one) do
    %{uuid: uuid} = Table.get(ctx.mtable, one)
    line = "From d1 (message): go on [delivery #{uuid}]"
    assert {:ok, ["hello", ^line]} = submitted(ctx, 2)
  end

  defp unread(ctx), do: :atomics.put(ctx.unread, 1, 1)
  defp answers(ctx), do: :atomics.put(ctx.unread, 1, 0)

  defp no_answer(me, account, silent) do
    if silent do
      send(me, {:asked, account, self()})

      receive do
        :no_answer -> :ok
      after
        scaled(10_000) -> :ok
      end
    end

    {:unknown, {:timeout, 5_000}}
  end

  defp unmarked(ctx) do
    case Logins.marked(ctx.logins, "work") do
      {:ok, false} -> {:ok, false}
      {:ok, true} -> {:not_yet, true}
      other -> other
    end
  end

  # Starts `main`, whose first typed turn ends on the logged-out line, and waits until the
  # account is marked and the look recorded the line on the row.
  defp lost_session(ctx) do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), logged_out: :expired)
    launch = Keyword.put(SessionsSetup.launch(ctx, :at_start), :claude, claude)

    {:ok, %{pid: pid, session_id: sid}} =
      Sessions.start(ctx.sessions, "main", ctx.account, launch)

    type = [release: "2.1.322", buffer: "caf-t", turn: fn -> :ok end]
    assert {:ok, :sent} = Inlet.type(ctx.inlet, "main", "hello", type)
    assert {:ok, %{"reason" => "expired"}} = await(fn -> record(ctx) end, scaled(10_000))
    assert {:ok, true} = Logins.marked(ctx.logins, "work")
    SessionsSetup.stored_idle(ctx, pid)
    {:ok, transcript} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    %{pid: pid, transcript: transcript, session_id: sid}
  end

  defp record(ctx) do
    row = Sessions.Table.get(ctx.table, "test", "main")
    if field = Sessions.Agents.logged_out(row), do: {:ok, field}
  end

  # A login from the panel to `done`; its cue is handed to the Mailbox once it is announced.
  defp login_done(ctx, account), do: cued(ctx.mailbox, login_ended(ctx, account))

  # Its cue, once it is announced.
  defp login_ended(ctx, account) do
    assert {:ok, id} = Logins.login_start(ctx.logins, account)

    assert {:ok, :sent} =
             await(fn -> sent(Logins.send(ctx.logins, id, "good-code")) end, scaled(5_000))

    assert_receive {:logins, %{login: {:login, ^id, :done}} = cue}, scaled(5_000)
    cue
  end

  # The login's window may not read its line yet; a send before it is refused, not lost.
  defp sent({:ok, :sent}), do: {:ok, :sent}
  defp sent(other), do: other

  defp user_line(main, text) do
    File.mkdir_p!(Path.dirname(main.transcript))
    line = JSON.encode!(%{type: "user", message: %{role: "user", content: text}})
    File.write!(main.transcript, line <> "\n", [:append])
  end

  defp submitted(ctx, n) do
    await(
      fn ->
        lines = ScreenStandIn.submitted(ctx.dir)
        if length(lines) >= n, do: {:ok, lines}, else: lines
      end,
      scaled(10_000)
    )
  end

  defp cue(ctx), do: cued(ctx.mailbox, %{topic: "sessions:test:work", ids: []})

  defp until(ctx, id, ready?) do
    await(
      fn ->
        cue(ctx)
        row = Table.get(ctx.mtable, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  # A cue's pass runs in a task (F-289): it is handled once the Mailbox runs no pass.
  defp cued(mailbox, cue) do
    Mailbox.cue(mailbox, cue)
    {:ok, _} = await(fn -> if state_of(mailbox).pass == nil, do: {:ok, :passed} end)
  end
end
