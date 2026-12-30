defmodule CodingAgentFramework.MailboxCopyTest do
  @moduledoc """
  A delegate's report and replies reach its parent once, and never after a later one naming
  another head (F-642, `Reply.tla`'s OneCopy, NamesItsCarrier and StaleNeverDelivered). The
  parent has no transport here, so a row it is due stays `queued` until a test settles it.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [await: 1, scaled: 1, state_of: 1]
  alias CodingAgentFramework.{Grants, Mailbox, SessionsSetup, Store, Stream}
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
    {:ok, mailbox: mailbox, mtable: mtable, brief: brief, mopts: mopts}
  end

  test "a line that the framework adds below a reply does not hide that the parent has it", ctx do
    m = ctx.mailbox
    {:ok, {:queued, said}} = Mailbox.message(m, "d1", "main", "Built.")
    reply = {:reply, "Built.", %{}}
    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", ctx.brief, reply, tail: "It is here.")
    text = "Built.\n\nIt is here."
    assert %{status: "carried", replaced_by: ^said, text: ^text} = Table.get(ctx.mtable, id)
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

  # F-950: a headless delegate's report names the messages its turn answered. Another turn's reply
  # with the same text is not the report, whose parent would then never hear that it came.
  test "a report that names its turn is carried by a reply of that turn alone", ctx do
    m = ctx.mailbox
    {:ok, {:queued, q}} = Mailbox.message(m, "main", "d1", "Green?")
    :ok = Table.update(ctx.mtable, q, status: "delivered")
    %{uuid: u} = Table.get(ctx.mtable, q)
    {:ok, {:queued, r}} = Mailbox.answered(m, "d1", u, {:reply, "Done."})
    again = Stream.uuid()

    report = fn key, turn ->
      {:ok, {:queued, id}} =
        Mailbox.report(m, "d1", "main", key, {:reply, "Done.", %{turn: turn}})

      Table.get(ctx.mtable, id)
    end

    assert %{status: "queued", replaced_by: nil} = report.(ctx.brief, [])
    assert Table.carrier(ctx.mtable, "d1", "main", "Done.", 0, [u]) == r
    assert Table.carrier(ctx.mtable, "d1", "main", "Done.", 0, [again]) == nil
    assert Table.carrier(ctx.mtable, "d1", "other", "Done.", 0, [u]) == nil
    assert Table.twin(ctx.mtable, [again, u], "main", " Done.") == r
    assert Table.twin(ctx.mtable, [u], "other", "Done.") == nil
    assert Table.twin(ctx.mtable, [u], "main", "Not done.") == nil
  end

  # F-950: the call takes the row that carries the report, so it neither waits to its deadline nor
  # leaves its caller the same text a second time.
  test "a call that waits for a carried report takes the row that carries it", ctx do
    m = ctx.mailbox
    {:ok, {:queued, said}} = Mailbox.message(m, "d1", "main", "Built.")
    wait = Task.async(fn -> Mailbox.await(m, "main", ctx.brief, scaled(10_000)) end)
    {:ok, _} = await(fn -> waiting(m, ctx.brief) end)
    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", ctx.brief, {:reply, "Built.", %{}})

    assert {:ok, %{id: ^said, kind: "reply", text: "Built."}} =
             Task.await(wait, scaled(15_000))

    assert %{status: "carried", replaced_by: ^said} = Table.get(ctx.mtable, id)
  end

  test "a call that waits for a report its caller has already is refused", ctx do
    m = ctx.mailbox
    {:ok, {:queued, said}} = Mailbox.message(m, "d1", "main", "Built.")
    :ok = Table.update(ctx.mtable, said, status: "delivered")
    wait = Task.async(fn -> Mailbox.await(m, "main", ctx.brief, scaled(10_000)) end)
    {:ok, _} = await(fn -> waiting(m, ctx.brief) end)
    {:ok, {:queued, _}} = Mailbox.report(m, "d1", "main", ctx.brief, {:reply, "Built.", %{}})
    %{uuid: uuid} = Table.get(ctx.mtable, said)
    carried = {:refused, {:carried, %{id: said, uuid: uuid, status: "delivered"}}}
    assert Task.await(wait, scaled(15_000)) == carried
    assert Mailbox.await(m, "main", ctx.brief, 0) == carried
  end

  # F-1076: an `end` takes the report, news or not, and a restart before its answer was written
  # makes it due again.
  test "a report taken at once is due again after a restart, and only its parent takes it", ctx do
    m = ctx.mailbox
    assert Mailbox.take_report(m, "main", "d1") == {:refused, :not_due}
    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", ctx.brief, {:reply, "Built.", %{}})
    :ok = Table.update(ctx.mtable, id, wake: 2)
    assert Mailbox.take_report(m, "other", "d1") == {:refused, :not_due}
    assert {:ok, %{id: ^id, text: "Built."}} = Mailbox.take_report(m, "main", "d1")
    assert %{status: "sending", via: "call"} = Table.get(ctx.mtable, id)

    :ok = stop_supervised(:mailbox)
    m = start_supervised!(Supervisor.child_spec({Mailbox, ctx.mopts}, id: :mailbox))
    {:ok, _} = await(fn -> if Table.get(ctx.mtable, id).status == "queued", do: {:ok, id} end)
    assert Mailbox.told(m, id, :written) == {:refused, {:not_taken, "queued"}}
    assert {:ok, %{id: ^id, text: "Built."}} = Mailbox.take_report(m, "main", "d1")
    assert Mailbox.told(m, id, :written) == {:ok, :delivered}
    assert Mailbox.take_report(m, "main", "d1") == {:refused, :not_due}
  end

  defp waiting(mailbox, key) do
    {:ok, keys} = Mailbox.awaited(mailbox, "main")
    if key in keys, do: {:ok, key}
  end

  # F-965, `Carried.tla`. No process of `main` runs here, so the deliver bound gives up on its rows.
  describe "a carrier that is not delivered" do
    setup ctx do
      {:ok, {:queued, said}} = Mailbox.message(ctx.mailbox, "d1", "main", "Built.")
      {:ok, said: said}
    end

    # NotLeft and OneDue (`Break_Carried_LeaveCarried`, `Break_Carried_FreeAll`).
    test "leaves one of its rows due, which carries the others and is the report", ctx do
      m = ctx.mailbox
      said = ctx.said
      report = report(ctx, "Built.", [])
      reply = reply(ctx, "Built.", [])

      for id <- [report, reply],
          do: assert(%{status: "carried", replaced_by: ^said} = row(ctx, id))

      gives_up(ctx, said)
      assert %{status: "queued", replaced_by: ^said} = row(ctx, reply)
      assert %{status: "carried", replaced_by: ^reply} = row(ctx, report)
      assert {:ok, %{id: ^reply, status: "queued"}} = Mailbox.answer_to(m, ctx.brief)
      assert {:ok, %{id: ^reply, text: "Built."}} = Mailbox.await(m, "main", ctx.brief, 1_000)
      assert {:ok, :delivered} = Mailbox.told(m, reply, :written)
      assert {:ok, %{status: "delivered"}} = Mailbox.answer_to(m, ctx.brief)
    end

    test "ends its rows with it when their agent is gone, and its sender is told once", ctx do
      rows = [ctx.said, report(ctx, "Built.", []), reply(ctx, "Built.", [])]
      assert {:ok, ended} = Mailbox.ended(ctx.mailbox, "main")
      assert Enum.sort(ended) == rows
      for id <- rows, do: assert(%{status: "ended"} = row(ctx, id))
      assert [%{to_agent: "d1", text: text}] = notices(ctx)
      assert text =~ "not delivered: message #{ctx.said} to main: its start was refused"
    end

    # A restart finds both rows as they were, never one without the other.
    @tag :capture_log
    test "ends in one write with what becomes of its rows", ctx do
      id = report(ctx, "Built.", [])

      Store.query(
        ctx.mtable,
        "CREATE TRIGGER cut BEFORE UPDATE ON messages WHEN NEW.id = #{id} " <>
          "BEGIN SELECT RAISE(ABORT, 'cut'); END",
        []
      )

      assert {:unknown, {:exit, _}} = Mailbox.ended(ctx.mailbox, "main")
      assert %{status: "queued"} = row(ctx, ctx.said)
      assert %{status: "carried"} = row(ctx, id)
    end

    # FreedIsNewest (`Break_Carried_FreeStale`).
    test "leaves no row due that names an older head than a later row", ctx do
      old = report(ctx, "Built.", head: "a1")
      new = reply(ctx, "Rebased.", head: "b2")
      gives_up(ctx, ctx.said)
      assert %{status: "superseded", replaced_by: ^new} = row(ctx, old)
      assert {:ok, %{id: ^new, status: "queued"}} = Mailbox.answer_to(ctx.mailbox, ctx.brief)
    end
  end

  # `Break_Carried_LeaveLoop`: each row named the other, and neither went.
  test "a reply that supersedes the row that carries it goes itself", ctx do
    old = report(ctx, "Done.", head: "a1")
    new = reply(ctx, "Done.", head: "b2")
    assert %{status: "superseded", replaced_by: ^new} = row(ctx, old)
    assert %{status: "queued", head: "b2"} = row(ctx, new)
    assert {:ok, %{id: ^new, status: "queued"}} = Mailbox.answer_to(ctx.mailbox, ctx.brief)
  end

  defp row(ctx, id), do: Table.get(ctx.mtable, id)

  defp report(ctx, text, opts) do
    reply = {:reply, text, %{}}
    {:ok, {:queued, id}} = Mailbox.report(ctx.mailbox, "d1", "main", ctx.brief, reply, opts)
    id
  end

  # The reply to a message of the parent's that went in before everything else was said.
  defp reply(ctx, text, opts) do
    {:ok, {:queued, q}} = Mailbox.message(ctx.mailbox, "main", "d1", "Well?")
    :ok = Table.update(ctx.mtable, q, status: "delivered", created_at: 0, delivered_at: 0)

    {:ok, {:queued, id}} =
      Mailbox.answered(ctx.mailbox, "d1", row(ctx, q).uuid, {:reply, text}, opts)

    id
  end

  # The deliver bound of row `id` passes.
  defp gives_up(ctx, id) do
    :ok = Table.update(ctx.mtable, id, created_at: 0)
    Mailbox.cue(ctx.mailbox, %{topic: "sessions:test", ids: []})

    {:ok, _} =
      await(fn -> if row(ctx, id).status == "undelivered", do: {:ok, id}, else: row(ctx, id) end)

    state_of(ctx.mailbox)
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

  # F-938, `Owed.tla`: the word a delegate owes its parent after the first reply to a message.
  describe "a word" do
    setup ctx do
      # The brief went in long ago.
      [brief] = Table.open_rows(ctx.mtable)
      :ok = Table.update(ctx.mtable, brief.id, status: "delivered")
    end

    test "is owed for the parent's newest answered message, and is told once", ctx do
      m = ctx.mailbox
      {old, _} = asked(ctx, "Green?", "It runs.")
      {id, uuid} = asked(ctx, "And the model?", "It runs too.")
      assert %{id: ^id, uuid: ^uuid, from: "main", answer: "reply"} = owed(ctx)

      word = &Mailbox.word(m, "d1", uuid, {:reply, "Both green."}, key: "word:1", rest: &1)
      # `Break_Owed_OverMail`: a message still to go in brings another turn.
      {:ok, {:queued, next}} = Mailbox.message(m, "main", "d1", "Now rebase.")
      assert {:refused, {:open, [^next]}} = word.(true)
      :ok = Table.update(ctx.mtable, next, status: "dropped")

      assert {:ok, {:queued, told}} = word.(true)

      assert %{kind: "notice", from_agent: "framework", to_agent: "main", wake: 1} =
               row = Table.get(ctx.mtable, told)

      assert row.text ==
               "Delegate d1 has ended the work your message #{id} asked for:\n\nBoth green."

      # `Break_Owed_KeepOlder`, `Break_Owed_ClearLater`: nothing is left, of the older one either.
      assert owed(ctx) == nil
      assert %{word_due: 0} = Table.get(ctx.mtable, old)
      assert {:refused, :not_due} = word.(true)
    end

    test "is owed for no quiet message, for none of the operator's, and before no answer", ctx do
      m = ctx.mailbox
      {:ok, {:queued, quiet}} = Mailbox.message(m, "main", "d1", "By the way.", wake: false)
      {:ok, {:queued, up}} = Mailbox.message(m, "d1", "main", "Started.")
      for id <- [quiet, up], do: assert(%{word_due: 0} = Table.get(ctx.mtable, id))

      {:ok, {:queued, id}} = Mailbox.message(m, "main", "d1", "Green?")
      assert owed(ctx) == nil
      :ok = Table.update(ctx.mtable, id, status: "delivered")
      assert %{answer: nil, uuid: uuid} = owed(ctx)
      assert {:refused, :not_answered} = Mailbox.word(m, "d1", uuid, :none)
    end

    test "closed with nothing to tell stores no row", ctx do
      {_id, uuid} = asked(ctx, "Green?", "Green.")
      assert {:ok, :closed} = Mailbox.word(ctx.mailbox, "d1", uuid, :none, rest: true)
      assert {owed(ctx), notices(ctx)} == {nil, []}
    end

    # `Break_Owed_SendBoth` and `Break_Owed_WakeTwice`.
    test "does not wake a parent that the last turn's own message woke", ctx do
      m = ctx.mailbox
      {:ok, {:queued, _}} = Mailbox.message(m, "d1", "main", "Before the last turn.")
      since = Enum.max(for id <- 1..9, r = Table.get(ctx.mtable, id), do: r.created_at)
      last = fn text -> [key: "word:#{text}", since: since] end

      {_id, uuid} = asked(ctx, "Green?", "It runs.")
      # Nothing sent in that turn: the older message does not count.
      {:ok, {:queued, id}} = Mailbox.word(m, "d1", uuid, {:reply, "All green."}, last.("a"))
      assert %{status: "queued", wake: 1} = Table.get(ctx.mtable, id)

      said = later(ctx, since, "All is green now.")
      {_id, uuid} = asked(ctx, "And now?", "It runs again.")
      {:ok, {:queued, id}} = Mailbox.word(m, "d1", uuid, {:reply, "All green."}, last.("b"))
      assert %{status: "queued", wake: 0} = Table.get(ctx.mtable, id)

      {_id, uuid} = asked(ctx, "And now?", "It still runs.")

      {:ok, {:queued, id}} =
        Mailbox.word(m, "d1", uuid, {:reply, "All is green now."}, last.("c"))

      assert %{status: "carried", replaced_by: ^said} = Table.get(ctx.mtable, id)
    end
  end

  defp owed(ctx) do
    {:ok, %{words: words}} = Mailbox.due(ctx.mailbox, ["d1"], [])
    words["d1"]
  end

  defp notices(ctx),
    do: for(id <- 1..20, r = Table.get(ctx.mtable, id), r.kind == "notice", do: r)

  # A message of the parent's that a turn took and answered.
  defp asked(ctx, text, reply) do
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", text)
    :ok = Table.update(ctx.mtable, id, status: "delivered")
    uuid = Table.get(ctx.mtable, id).uuid
    {:ok, {:queued, _}} = Mailbox.answered(ctx.mailbox, "d1", uuid, {:reply, reply})
    {id, uuid}
  end

  # The delegate's own message, stored after `since` whatever the clock's tick.
  defp later(ctx, since, text) do
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "d1", "main", text)
    :ok = Table.update(ctx.mtable, id, created_at: since + 1)
    id
  end
end
