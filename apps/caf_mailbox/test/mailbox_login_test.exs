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
  alias CodingAgentFramework.{Sessions, SessionsSetup, Transcripts}
  alias CodingAgentFramework.Mailbox.Table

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
    inlet = start_supervised!({Inlet, tmux: ctx.server})
    lost = &Logins.lost(logins, &1, &2, session: &3, timeout: 5_000)

    pane = fn account, session ->
      send(me, {:pane_login, account, session})
      Logins.pane_login(logins, account, session, timeout: 5_000)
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
      marked: &Logins.marked(logins, &1, timeout: 5_000),
      take_bound: scaled(1_000),
      home: ctx.dir
    ]

    {:ok, mtable} = Table.open(db)
    mailbox = start_supervised!({Mailbox, mopts})
    {:ok, logins: logins, inlet: inlet, sessions: sessions, mailbox: mailbox, mtable: mtable}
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
    {:ok, transcript} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    %{pid: pid, transcript: transcript, session_id: sid}
  end

  defp record(ctx) do
    row = Sessions.Table.get(ctx.table, "test", "main")
    if field = Sessions.Agents.logged_out(row), do: {:ok, field}
  end

  # A login from the panel to `done`; its cue is handed to the Mailbox once it is announced.
  defp login_done(ctx, account) do
    assert {:ok, id} = Logins.login_start(ctx.logins, account)

    assert {:ok, :sent} =
             await(fn -> sent(Logins.send(ctx.logins, id, "good-code")) end, scaled(5_000))

    assert_receive {:logins, %{login: {:login, ^id, :done}} = cue}, scaled(5_000)
    cued(ctx.mailbox, cue)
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
    {:ok, _} = await(fn -> if :sys.get_state(mailbox).pass == nil, do: {:ok, :passed} end)
  end
end
