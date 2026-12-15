defmodule CodingAgentFramework.MailboxCopyTest do
  @moduledoc """
  A delegate's report and replies reach its parent once, and never after a later one naming
  another head (F-642, `Reply.tla`'s OneCopy, NamesItsCarrier and StaleNeverDelivered). The
  parent has no transport here, so a row it is due stays `queued` until a test settles it.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Grants, Mailbox, SessionsSetup, Stream}
  alias CodingAgentFramework.Mailbox.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test"
    ]

    {:ok, mtable} = Table.open(db)
    mailbox = start_supervised!(Supervisor.child_spec({Mailbox, mopts}, id: :mailbox))
    {:ok, {:queued, _}} = Mailbox.brief(mailbox, "main", "d1", "Build it.", brief = Stream.uuid())
    {:ok, mailbox: mailbox, mtable: mtable, brief: brief}
  end

  test "a report whose text the delegate's own message holds is carried, never delivered", ctx do
    m = ctx.mailbox
    {:ok, {:queued, said}} = Mailbox.message(m, "d1", "main", "Built at 9f3c.\n")

    {:ok, {:queued, id}} =
      Mailbox.report(m, "d1", "main", ctx.brief, {:reply, "  Built at 9f3c.", %{}}, head: "9f3c")

    assert %{status: "carried", replaced_by: ^said, head: "9f3c"} = Table.get(ctx.mtable, id)
    refute Enum.any?(Table.open_rows(ctx.mtable), &(&1.id == id))
    # The report reads as the row that carried it: delivered once that row is.
    assert {:ok, %{id: ^said, status: "queued"}} = Mailbox.answer_to(m, ctx.brief)
    :ok = Table.update(ctx.mtable, said, status: "delivered")
    assert {:ok, %{id: ^said, status: "delivered"}} = Mailbox.answer_to(m, ctx.brief)
  end

  test "a report that says something else than the delegate's message goes as before", ctx do
    m = ctx.mailbox
    {:ok, {:queued, _}} = Mailbox.message(m, "d1", "main", "Started.")
    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", ctx.brief, {:reply, "Built.", %{}})
    assert %{status: "queued", replaced_by: nil, head: nil} = Table.get(ctx.mtable, id)
  end

  test "a reply whose text an earlier reply of its turn holds is carried by that one", ctx do
    m = ctx.mailbox
    {:ok, {:queued, q1}} = Mailbox.message(m, "main", "d1", "Green?")
    {:ok, {:queued, q2}} = Mailbox.message(m, "main", "d1", "And the model?")
    for q <- [q1, q2], do: :ok = Table.update(ctx.mtable, q, status: "delivered")
    [u1, u2] = for q <- [q1, q2], do: Table.get(ctx.mtable, q).uuid

    {:ok, {:queued, r1}} = Mailbox.answered(m, "d1", u1, {:reply, "Both green."}, head: "a1")
    {:ok, {:queued, r2}} = Mailbox.answered(m, "d1", u2, {:reply, "Both green."}, head: "a1")
    assert %{status: "queued", head: "a1"} = Table.get(ctx.mtable, r1)
    assert %{status: "carried", replaced_by: ^r1} = Table.get(ctx.mtable, r2)
  end

  test "a reply naming a newer head supersedes the earlier ones not yet delivered", ctx do
    m = ctx.mailbox

    {:ok, {:queued, old}} =
      Mailbox.report(m, "d1", "main", ctx.brief, {:reply, "Green at a1.", %{}}, head: "a1")

    {:ok, {:queued, q}} = Mailbox.message(m, "main", "d1", "Rebased?")
    :ok = Table.update(ctx.mtable, q, status: "delivered")
    uuid = Table.get(ctx.mtable, q).uuid

    {:ok, {:queued, new}} =
      Mailbox.answered(m, "d1", uuid, {:reply, "Rebased at b2."}, head: "b2")

    assert %{status: "superseded", replaced_by: ^new} = Table.get(ctx.mtable, old)
    assert %{status: "queued", head: "b2"} = Table.get(ctx.mtable, new)
    # The report reads as the newer row that holds its word.
    assert {:ok, %{id: ^new, status: "queued"}} = Mailbox.answer_to(m, ctx.brief)

    # The same head supersedes nothing, and a row already delivered stays delivered.
    :ok = Table.update(ctx.mtable, new, status: "delivered")
    {:ok, {:queued, q2}} = Mailbox.message(m, "main", "d1", "Model?")
    :ok = Table.update(ctx.mtable, q2, status: "delivered")
    uuid2 = Table.get(ctx.mtable, q2).uuid

    {:ok, {:queued, last}} =
      Mailbox.answered(m, "d1", uuid2, {:reply, "Model green."}, head: "c3")

    assert %{status: "delivered"} = Table.get(ctx.mtable, new)
    assert %{status: "queued", head: "c3"} = Table.get(ctx.mtable, last)
  end

  test "a row with no head, or the delegate's own message, is never superseded", ctx do
    m = ctx.mailbox
    {:ok, {:queued, plain}} = Mailbox.report(m, "d1", "main", ctx.brief, {:reply, "Done.", %{}})
    {:ok, {:queued, said}} = Mailbox.message(m, "d1", "main", "Note.")
    {:ok, {:queued, q}} = Mailbox.message(m, "main", "d1", "More?")
    :ok = Table.update(ctx.mtable, q, status: "delivered")
    uuid = Table.get(ctx.mtable, q).uuid
    {:ok, {:queued, _}} = Mailbox.answered(m, "d1", uuid, {:reply, "More at b2."}, head: "b2")
    assert %{status: "queued"} = Table.get(ctx.mtable, plain)
    assert %{status: "queued"} = Table.get(ctx.mtable, said)
  end
end
