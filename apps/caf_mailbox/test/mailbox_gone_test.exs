defmodule CodingAgentFramework.MailboxGoneTest do
  @moduledoc """
  A message no process of its addressee will take is refused at send, and a row open to it is
  answered at once (F-639, `Delegate.tla`'s MessageRefused, RowsEnded and NeverUnreached): a
  delegate finished whose process its stop ended, and a quiet message to a finished delegate
  whose seat is free with no waking row to carry it. Over a real `Sessions` and `Stream`, real
  dtach and tmux in this test's own directory, and the headless stand-in for Claude Code. The
  delegate's `Delegates` row is played by the `delegate:` function.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Grants, HeadlessStandIn, Mailbox, Sessions, SessionsSetup, Stream}
  alias CodingAgentFramework.Mailbox.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    {:ok, row} = Agent.start_link(fn -> nil end)

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      deliver_bound: 600_000,
      delegate: fn _name -> Agent.get(row, & &1) end
    ]

    {:ok, mtable} = Table.open(db)
    spec = Supervisor.child_spec({Mailbox, mopts}, id: make_ref(), restart: :temporary)
    {:ok, mtable: mtable, mailbox: start_supervised!(spec), row: row}
  end

  # Field case of 15 Dec: two quiet messages to a finished delegate whose seat was free were
  # stored, never carried, and answered only when the delegate's row ended two hours later.
  test "a quiet message to a finished delegate's free seat is refused, a waking one is stored",
       ctx do
    {_sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    # The refusal below reads the Mailbox's open rows, not the stand-in: the brief's row must be
    # marked delivered there too, or it is a waking row open to d1 (F-666).
    {:ok, []} = until_closed(ctx)

    # Still running: a quiet message is stored, as before.
    Agent.update(ctx.row, fn _ -> %{status: "running", report: nil, seat: nil, seated: true} end)
    assert {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "main", "d1", "fyi", wake: false)

    # Finished, its report taken and its seat free: nothing would carry a quiet message.
    finished(ctx, seat: "free")

    assert {:refused, {:finished, said}} =
             Mailbox.message(ctx.mailbox, "main", "d1", "landed", wake: false)

    assert %{status: "finished", report: "taken", session: "running", next: next} = said
    assert next =~ "send it with wake true to take d1 up again"
    refute Enum.any?(all(ctx), &(&1.text == "landed"))

    # A waking message is stored, and takes it up again once its seat is held. A quiet one sent
    # after it is stored too, and rides in the waking one's turn (F-638).
    assert {:ok, {:queued, waking}} = Mailbox.message(ctx.mailbox, "main", "d1", "rebase")

    assert {:ok, {:queued, quiet}} =
             Mailbox.message(ctx.mailbox, "main", "d1", "fyi", wake: false)

    assert %{status: "queued"} = Table.get(ctx.mtable, waking)

    finished(ctx, seat: nil)
    {:ok, _} = until(ctx, waking, &(&1.status == "delivered"))
    assert %{status: "delivered", via: "ride", wake: 0} = Table.get(ctx.mtable, quiet)
  end

  # Field case of 15 Dec: a finished delegate's own end stopped its process, and its agent row
  # was written ended ten minutes later; a message sent in between was stored and waited.
  test "a finished delegate whose process is gone refuses a message, and its rows end at once",
       ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    finished(ctx, seat: "free")
    assert {:ok, {:queued, held}} = Mailbox.message(ctx.mailbox, "main", "d1", "rebase")

    # The stop ends its process; its agent row is stopped, not ended.
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: @press)
    assert %{status: "stopped"} = Sessions.Table.get(ctx.table, "test", "d1")

    assert {:refused, {:ended, said}} = Mailbox.message(ctx.mailbox, "main", "d1", "later")
    assert %{status: "finished", report: "taken", session: "stopped", next: next} = said
    assert next =~ "start d1 again"
    refute Enum.any?(all(ctx), &(&1.text == "later"))

    # The row stored before the stop is answered now, while the agent row is still stopped.
    {:ok, %{uuid: uuid}} = until(ctx, held, &(&1.status == "ended"))

    assert %{from_agent: "framework", to_agent: "main", kind: "notice", text: text} =
             Table.answer(ctx.mtable, "key:ended:" <> uuid)

    assert text =~ "not delivered: message #{held} to d1: its session #{sid} stopped"
    assert %{status: "stopped"} = Sessions.Table.get(ctx.table, "test", "d1")

    # Its agent row ended: the refusal names the end, and the delegate's last row.
    {:ok, _} = await(fn -> ok_ended(Sessions.ended(ctx.sessions, "d1")) end)

    assert {:refused, {:ended, %{status: "finished", report: "taken", session: "ended"}}} =
             Mailbox.message(ctx.mailbox, "main", "d1", "later")
  end

  defp finished(ctx, seat: seat) do
    seated = seat not in ~w(closing free asking)
    row = %{status: "finished", report: "taken", seat: seat, seated: seated}
    Agent.update(ctx.row, fn _ -> row end)
  end

  # Every row stored in this test, by id: a refused send stores none.
  defp all(ctx), do: Enum.map(1..50, &Table.get(ctx.mtable, &1)) |> Enum.reject(&is_nil/1)

  defp ok_ended({:ok, :ended} = ok), do: ok
  defp ok_ended(_), do: nil

  # Taken, and its turn's end read: until the stream reads the stand-in's result, its fold holds
  # the turn as running, and a stop is refused `:turn_running` (F-838, seen on a loaded host).
  defp until_taken(ctx, taken) do
    idle? = fn ->
      {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
      Enum.all?(rows, & &1.idle)
    end

    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          if HeadlessStandIn.taken(ctx.dir) == taken and idle?.(), do: {:ok, 1}
        end,
        scaled(10_000)
      )
  end

  # No row open in the Mailbox: each one the stand-in took is marked delivered from the stream.
  defp until_closed(ctx) do
    await(fn ->
      cue(ctx)
      if Table.open_rows(ctx.mtable) == [], do: {:ok, []}, else: {:not_yet, :open}
    end)
  end

  # A delegate's session, started as Delegates starts one, its brief stored first and marked by
  # stream for the start (F-152).
  defp started(ctx, name) do
    brief = Stream.uuid()
    {:ok, {:queued, _}} = Mailbox.brief(ctx.mailbox, "main", name, "Review it.", brief)
    deadline = System.os_time(:millisecond) + 60_000

    {:ok, first} =
      await(
        fn ->
          cue(ctx)
          Mailbox.launch(ctx.mailbox, name, deadline, via: :stream)
        end,
        &match?(%{id: _}, &1)
      )

    launch = SessionsSetup.headless(ctx, :on_message)
    launch = Keyword.put(launch, :first, Map.take(first, [:uuid, :text]))
    {:ok, %{session_id: sid}} = answer = Sessions.start(ctx.sessions, name, ctx.account, launch)
    {:ok, _} = Mailbox.launched(ctx.mailbox, first.id, answer)
    {sid, brief}
  end

  defp cue(ctx) do
    {:ok, _} = Stream.read(ctx.stream)
    Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
    await(fn -> if state_of(ctx.mailbox).pass == nil, do: {:ok, 1} end, scaled(10_000))
  end

  defp until(ctx, id, ready?) do
    await(
      fn ->
        cue(ctx)
        row = Table.get(ctx.mtable, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(30_000)
    )
  end
end
