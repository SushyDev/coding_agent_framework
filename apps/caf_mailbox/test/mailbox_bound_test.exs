defmodule CodingAgentFramework.MailboxBoundTest do
  @moduledoc """
  The deliver bound (F-440, `Delivery.tla`'s `Expire`, `OpenSettles`): every row still `queued`
  past `deliver_bound:` to an addressee with no process is undelivered, and its sender gets one
  notice per pass. A row to an addressee whose process runs never is (F-458,
  `AliveNeverExpires`). A launch row of a brief settles by its report, whatever its window shows. Over a real
  `Sessions` and `Stream`, real dtach and tmux in this test's own directory, and the headless
  stand-in for Claude Code.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Grants, HeadlessStandIn, Mailbox, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.Stream
  alias CodingAgentFramework.Mailbox.Table

  # Long enough for a delegate's start and its brief's replay on a loaded host.
  @bound 8_000

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    {:ok, seat} = Agent.start_link(fn -> true end)
    delegate = fn _name -> %{seated: Agent.get(seat, & &1)} end

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      deliver_bound: @bound,
      delegate: delegate
    ]

    {:ok, mtable} = Table.open(db)
    spec = Supervisor.child_spec({Mailbox, mopts}, id: make_ref(), restart: :temporary)
    {:ok, mtable: mtable, mailbox: start_supervised!(spec), seat: seat}
  end

  # Two rows from one sender a pass gives up on are named in one notice, with a key of its own:
  # no `reply_to`, so a reply that comes later still lands. An attempt a refusal stored as JSON
  # is kept as that value.
  test "rows no transport takes are undelivered at the bound, one notice per sender", ctx do
    # With no `intake:` a main session has no transport (`no_delivery`).
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "d1", "main", "report")
    assert {:ok, row} = until(ctx, id, &(&1.status == "undelivered"))

    assert ["deliver_bound", %{"attempt" => "no_delivery", "status" => "queued"}] =
             JSON.decode!(row.attempt)

    assert [notice] = notices(ctx, "d1")
    assert %{from_agent: "framework", kind: "notice", reply_to: nil} = notice
    assert notice.text == "undelivered after 8 s: message #{id} to main"

    # A late reply to it lands under its uuid.
    {:ok, _} = Mailbox.report(ctx.mailbox, "main", "d1", row.uuid, {:reply, "Late.", %{}})
    assert [%{kind: "reply", text: "Late."}] = answers(ctx, row.uuid)

    old = System.os_time(:millisecond) - @bound - 1

    # In one transaction: a pass that reads a row before its attempt is stored writes its own over it.
    [one, two] =
      Store.transaction(ctx.mtable, fn ->
        for text <- ["one", "two"] do
          row = %{from: "d1", to: "main", text: text, uuid: Stream.uuid(), kind: "msg"}
          id = Table.store(ctx.mtable, row)
          :ok = Table.update(ctx.mtable, id, created_at: old, attempt: {:too_long, :no_home})
          id
        end
      end)

    assert {:ok, row} = until(ctx, two, &(&1.status == "undelivered"))

    assert ["deliver_bound", %{"attempt" => ["too_long", "no_home"], "status" => "queued"}] =
             JSON.decode!(row.attempt)

    assert [_, grouped] = notices(ctx, "d1")
    assert grouped.text == "undelivered after 8 s: message #{one} to main, message #{two} to main"
  end

  # F-458: the delegate's process runs, so the bound never gives up on its rows; the seat or
  # the limit holds them until it lets them go.
  test "a row to a live delegate whose seat is not held, or whose limit holds, waits", ctx do
    {_sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])

    Agent.update(ctx.seat, fn _ -> false end)
    assert {:ok, {:queued, unseated}} = Mailbox.message(ctx.mailbox, "main", "d1", "go on")
    assert {:ok, %{status: "queued"}} = past_bound(ctx, unseated)
    assert notices(ctx, "main") == []

    Agent.update(ctx.seat, fn _ -> true end)
    assert {:ok, %{uuid: on}} = until(ctx, unseated, &(&1.status == "delivered"))
    until_taken(ctx, ["message #{brief}", "message #{on}"])

    limit = %{
      "until" => System.os_time(:second) + 3600,
      "window" => "five_hour",
      "step" => "idle"
    }

    {:ok, _} = Sessions.put_limit(ctx.sessions, "d1", limit)
    assert {:ok, {:queued, limited}} = Mailbox.message(ctx.mailbox, "main", "d1", "later")
    assert {:ok, %{status: "queued"}} = past_bound(ctx, limited)
    assert notices(ctx, "main") == []
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{brief}", "message #{on}"]
  end

  # Rows 139 and 140 of the live store: a brief marked by launch whose held offset is past its
  # transcript's end. Its report settles it delivered, as the only answer.
  test "a brief's launch row settles by its report, whatever its window", ctx do
    reported = launch_row(ctx, "Review it.")
    {:ok, _} = Mailbox.report(ctx.mailbox, "d1", "main", reported.uuid, {:reply, "Done.", %{}})
    assert {:ok, %{via: "launch"}} = until(ctx, reported.id, &(&1.status == "delivered"))
    assert [%{kind: "reply"}] = answers(ctx, reported.uuid)
    assert notices(ctx, "main") == []
  end

  test "a row delivered before the bound is never also undelivered", ctx do
    {_sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "and this")
    assert {:ok, %{uuid: u}} = until(ctx, id, &(&1.status == "delivered"))
    until_taken(ctx, ["message #{brief}", "message #{u}"])

    # Its reply, to a main with no transport, is undelivered at the bound; the row stays
    # delivered, and the expiry tells no one of a reply.
    assert {:ok, [reply]} =
             await(fn -> match?([_], answers(ctx, u)) && {:ok, answers(ctx, u)} end)

    assert {:ok, _} = until(ctx, reply.id, &(&1.status == "undelivered"))
    assert %{status: "delivered"} = Table.get(ctx.mtable, id)
    assert [%{kind: "reply"}] = answers(ctx, u)
    assert notices(ctx, "d1") == [] and notices(ctx, "main") == []
  end

  # A brief to d1 stored and marked `sending` by launch, as Delegates' start marks it, with an
  # offset no transcript reaches.
  defp launch_row(ctx, text) do
    uuid = Stream.uuid()
    {:ok, {:queued, id}} = Mailbox.brief(ctx.mailbox, "main", "d1", text, uuid)
    fields = [status: "sending", via: "launch", session_id: Stream.uuid(), at: 4_000_000]
    :ok = Table.update(ctx.mtable, id, fields ++ [from_byte: 1_000_000_000])
    %{id: id, uuid: uuid}
  end

  defp answers(ctx, uuid), do: Enum.filter(all(ctx), &(&1.reply_to == uuid))

  # The framework's notices to `to` that the bound gave up on its rows, oldest first.
  defp notices(ctx, to) do
    Enum.filter(all(ctx), &(&1.kind == "notice" and &1.to_agent == to and &1.reply_to == nil))
  end

  defp all(ctx), do: Enum.map(1..50, &Table.get(ctx.mtable, &1)) |> Enum.reject(&is_nil/1)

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

  defp until_taken(ctx, taken) do
    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          HeadlessStandIn.taken(ctx.dir) == taken && {:ok, 1}
        end,
        scaled(10_000)
      )
  end

  defp cue(ctx) do
    {:ok, _} = Stream.read(ctx.stream)
    Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
    {:ok, _} = await(fn -> if state_of(ctx.mailbox).pass == nil, do: {:ok, 1} end, scaled(10_000))
  end

  # The row once a second more than the bound has passed since it was stored, read by a pass.
  defp past_bound(ctx, id) do
    until(ctx, id, &(System.os_time(:millisecond) > &1.created_at + @bound + 1_000))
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
