defmodule CodingAgentFramework.MailboxRestartTest do
  @moduledoc """
  F-240: messages to an interactive delegate that is idle after the tree restarted. A real
  `Sessions`, `Registry`, `Transcripts`, `Inlet` and `Stream`, real dtach and tmux in this test's
  own directory, and `ScreenStandIn` in place of Claude Code, its pane 200 columns wide as the
  live one was. A restart cut the waiter's connection, and an idle session starts no other until
  a turn of it ends. The `Mailbox` has no framework home, so a row past the paste's bound has
  no file to write and no pointer line to paste (`Delivery.tla`'s `Wide`). Where a waiter
  comes, `Intake` runs behind Bandit and `WaiterStandIn` plays Claude Code's side of it.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Grants, Inlet, Intake, Mailbox, ScreenStandIn}
  alias CodingAgentFramework.Sessions
  alias CodingAgentFramework.{SessionsSetup, Stream, Tmux, Transcripts, WaiterStandIn}
  alias CodingAgentFramework.Mailbox.{Table, Transport}

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      registry: ctx.registry,
      transcripts: transcripts,
      accounts: accounts,
      # After the waiter is answered, the stand-in's hook process exits and the stand-in writes
      # its transcript line: work a loaded host slows past a fixed 1 s (F-770).
      take_bound: scaled(1_000),
      # The test reads a row's state before its bound, and a waiter must come within it: both
      # are work a loaded host slows, so the bound grows with the load (F-701).
      wait_bound: scaled(1_500)
    ]

    {:ok, mtable} = Table.open(db)
    {:ok, mtable: mtable, mopts: mopts, db: db}
  end

  # Arrives, InOrder, Wake, WaitBound, UndeliveredTold: the long row has no pointer line to
  # paste; the wake line goes once in its place; the session ignores it, so no turn
  # ends and no waiter comes. At the bound the row is undelivered, its sender gets a notice, and
  # the row behind it, from the same sender and short enough to type, goes in.
  test "after a restart, a wake line no turn answers: undelivered at the bound, sender told",
       ctx do
    d1 = d1(ctx, ctx.sessions)

    # Stream follows headless delegates only: an interactive one is never followed, before a
    # restart or after it, and nothing in its delivery reads Stream for it.
    assert {:refused, :not_followed} = Stream.log(ctx.stream, d1.sid, {:last, 10})

    # The tree restarts: the Mailbox and the Inlet are new processes; the session runs on.
    first = start_mailbox(ctx, :before)
    stop_supervised!(:before)
    stop_supervised!(:before_inlet)
    assert Process.alive?(ctx.sessions)
    mailbox = start_mailbox(ctx, :after)
    assert {:refused, :not_followed} = Stream.log(ctx.stream, d1.sid, {:last, 10})
    refute Process.alive?(first)

    {:ok, {:queued, one}} =
      Mailbox.message(mailbox, "main", "d1", String.duplicate("x", Transport.Typed.bound()))

    {:ok, {:queued, two}} = Mailbox.message(mailbox, "main", "d1", "hi")

    # Refused: no home to write its file in. The wake line goes in its place, and the row stays
    # due, the one behind it too.
    wake = wake(ctx, one)
    assert {:ok, [^wake]} = submitted(ctx, 1)

    assert %{status: "queued", attempt: ~s(["too_long","no_home"]), woke_at: at} =
             Table.get(ctx.mtable, one)

    assert is_integer(at)
    assert %{status: "queued"} = Table.get(ctx.mtable, two)

    # The bound: no waiter came, so the long row is undelivered, never typed.
    assert {:ok,
            %{status: "undelivered", attempt: ~s(["wait_bound",["too_long","no_home"]])} = row} =
             until(ctx, mailbox, one, &(&1.status == "undelivered"))

    assert [notice] = for(r <- Table.rows(ctx.mtable), r.kind == "notice", do: r)

    assert %{from_agent: "framework", to_agent: "main", reply_to: reply_to, text: text} = notice
    assert reply_to == row.uuid
    assert text == "undelivered: message #{one} to d1, after #{div(scaled(1_500), 1_000)} s"

    %{uuid: u2} = Table.get(ctx.mtable, two)
    line2 = "From main (message): hi [delivery #{u2}]"
    assert {:ok, [^wake, ^line2]} = submitted(ctx, 2)
    user_line(d1, line2)
    assert {:ok, %{status: "delivered"}} = until(ctx, mailbox, two, &(&1.status == "delivered"))
    assert {:ok, []} = Mailbox.open_to(mailbox, "d1")
  end

  # F-1099: while the wake line is typed the row is in a hand, and the withdrawal is refused. After
  # it, the row is taken back, and the one behind it goes at once: this Mailbox's wait bound is long.
  test "a row that waits after its wake line is withdrawn, and the next one goes", ctx do
    d1(ctx, ctx.sessions)
    mailbox = start_mailbox(%{ctx | mopts: Keyword.delete(ctx.mopts, :wait_bound)}, :wake)
    long = String.duplicate("x", Transport.Typed.bound())
    {:ok, {:queued, one}} = Mailbox.message(mailbox, "main", "d1", long)
    {:ok, {:queued, two}} = Mailbox.message(mailbox, "main", "d1", "hi")
    wake = wake(ctx, one)
    assert {:ok, [^wake]} = submitted(ctx, 1)

    # The stand-in logs a line before it draws its empty box. A row typed between the two is refused
    # by the screen and waits for its bound (F-240).
    assert {:ok, :drawn} = await(fn -> if not shows?(ctx, wake), do: {:ok, :drawn} end)

    assert {:ok, %{text: ^long}} =
             await(fn ->
               case Mailbox.withdraw_message(mailbox, "main", one) do
                 {:refused, {:already_sent, "sending"}} -> nil
                 {:ok, back} -> {:ok, back}
               end
             end)

    line = "From main (message): hi [delivery #{Table.get(ctx.mtable, two).uuid}]"
    assert {:ok, [^wake, ^line]} = submitted(ctx, 2)
    assert %{status: "withdrawn"} = Table.get(ctx.mtable, one)
  end

  # WakeOnce (Break_Delivery_WakeInMemory): the wake line's mark is in the table, written before
  # its keys, so a Mailbox started between the line and a waiter types no second one. The
  # bound runs from the same mark.
  test "a restart between the wake line and the waiter types no second wake line", ctx do
    d1(ctx, ctx.sessions)
    mailbox = start_mailbox(ctx, :before, wait_bound: scaled(3_000))

    {:ok, {:queued, one}} =
      Mailbox.message(mailbox, "main", "d1", String.duplicate("x", Transport.Typed.bound()))

    wake = wake(ctx, one)
    assert {:ok, [^wake]} = submitted(ctx, 1)
    %{woke_at: at} = Table.get(ctx.mtable, one)
    stop_supervised!(:before)
    stop_supervised!(:before_inlet)

    mailbox = start_mailbox(ctx, :after, wait_bound: scaled(3_000))

    assert {:ok, %{status: "undelivered", woke_at: ^at}} =
             until(ctx, mailbox, one, &(&1.status == "undelivered"))

    assert ScreenStandIn.submitted(ctx.dir) == [wake]
  end

  # Wake, then the waiter (SettleSeen): the wake line's turn ends, its waiter comes, and the
  # waiter carries the long row whole, as it carries any row, and the short one behind it rides.
  test "the waiter the wake line's turn brings carries the row", ctx do
    {intake, sessions, route} = waiting(ctx)
    d1 = d1(ctx, sessions)
    settings = Path.join(ctx.account.config_dir, "framework/agents/d1.settings.json")
    assert WaiterStandIn.command(settings) =~ "caf-waiter"

    mailbox = start_mailbox(ctx, :after, intake: intake)
    Agent.update(route, fn _ -> mailbox end)
    long = String.duplicate("x", Transport.Typed.bound())
    {:ok, {:queued, one}} = Mailbox.message(mailbox, "main", "d1", long)
    {:ok, {:queued, two}} = Mailbox.message(mailbox, "main", "d1", "hi")
    wake = wake(ctx, one)
    assert {:ok, [^wake]} = submitted(ctx, 1)

    # Claude Code takes the line, and the turn it starts ends: the Stop hook's waiter connects.
    user_line(d1, wake)
    # The wake line carries the row's uuid in a wake mark, never a delivery's: it settles nothing.
    assert Transport.Typed.seen(File.read!(d1.transcript), Table.get(ctx.mtable, one).uuid) ==
             :none

    turn = WaiterStandIn.turn_end(settings, d1.sid, d1.transcript, :idle)
    %{uuid: u1} = Table.get(ctx.mtable, one)
    %{uuid: u2} = Table.get(ctx.mtable, two)
    assert {2, text} = Task.await(turn, scaled(10_000))

    # The short row rides the long one, behind it, with its own mark (F-638).
    assert text ==
             "From main (message): #{long}\n\nFrom main (message): hi\n\n" <>
               "[delivery #{u2}]\n\n[delivery #{u1}]"

    assert {:ok, %{status: "delivered", via: "waiter"}} =
             until(ctx, mailbox, one, &(&1.status == "delivered"))

    assert {:ok, %{via: "ride", at: ^one}} = until(ctx, mailbox, two, &(&1.status == "delivered"))
    assert ScreenStandIn.submitted(ctx.dir) == [wake]
  end

  defp wake(ctx, id), do: Transport.Typed.wake(Table.get(ctx.mtable, id).uuid)

  defp shows?(ctx, line) do
    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == "d1" && &1.pane))
    {:ok, %{text: text}} = Tmux.capture(ctx.server, pane, "d1")
    text =~ line
  end

  # An Intake behind Bandit, its cues to the Mailbox of the moment, and a Sessions that puts the
  # waiter hook into a session's overlay, as `MailboxWaiterTest` sets them up.
  defp waiting(ctx) do
    route = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: :route))

    notify = fn cue ->
      with pid when is_pid(pid) <- Agent.get(route, & &1), do: Mailbox.cue(pid, cue)
    end

    # The waiter's command reads the secret from its file (F-863).
    secret_file = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.secret")
    {:ok, secret} = Intake.secret(secret_file)
    intake = start_supervised!({Intake, db: ctx.db, host: "test", notify: notify})
    plug = {Intake.Plug, intake: intake, secret: secret}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    opts = ctx.opts ++ [waiter: %{port: port, secret_file: secret_file}]
    sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :waiting))
    {intake, sessions, route}
  end

  defp start_mailbox(ctx, id, opts \\ []) do
    inlet =
      start_supervised!(
        Supervisor.child_spec({Inlet, tmux: ctx.server, see: scaled(2_000)}, id: :"#{id}_inlet")
      )

    start_supervised!(
      Supervisor.child_spec({Mailbox, [inlet: inlet] ++ Keyword.merge(ctx.mopts, opts)}, id: id)
    )
  end

  defp d1(ctx, sessions) do
    launch =
      Keyword.put(SessionsSetup.launch(ctx, :at_start), :claude, ScreenStandIn.write!(ctx.dir))

    {:ok, %{pid: pid, session_id: sid}} = Sessions.start(sessions, "d1", ctx.account, launch)
    SessionsSetup.stored_idle(ctx, pid)
    {:ok, transcript} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    %{pid: pid, sid: sid, transcript: transcript}
  end

  # The user line Claude Code writes for a prompt typed into an ended turn.
  defp user_line(d1, text) do
    File.mkdir_p!(Path.dirname(d1.transcript))
    line = JSON.encode!(%{type: "user", message: %{role: "user", content: text}})
    File.write!(d1.transcript, line <> "\n", [:append])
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

  defp until(ctx, mailbox, id, ready?) do
    await(
      fn ->
        Mailbox.cue(mailbox, %{topic: "transcripts:test:work", ids: []})
        Mailbox.status(mailbox, 0)
        row = Table.get(ctx.mtable, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end
end
