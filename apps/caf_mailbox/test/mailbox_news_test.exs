defmodule CodingAgentFramework.MailboxNewsTest do
  @moduledoc """
  News (F-1033): a row that needs no answer waits for the next row that wakes its addressee, or
  for its bound (`Delivery.tla`'s NewsDue), and which rows are news (`Owed.tla`'s FailureWakes,
  ReplyNewsHasEnd and SilentEndWakes). The parent has no transport here, so a row to it stays
  `queued`; `MailboxTypedTest` shows one that rides.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [await: 1, scaled: 1, state_of: 1]
  alias CodingAgentFramework.{Grants, Mailbox, SessionsSetup, Stream}
  alias CodingAgentFramework.Mailbox.{Quoted, Table}

  # The bound whose timer one test waits for.
  @subject_news_bound 200

  doctest Quoted

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    grants = Grants.new(fn -> tree end)
    mopts = [db: db, grants: grants, stream: ctx.stream, sessions_db: db, host: "test"]
    {:ok, mtable} = Table.open(db)
    ctx = Map.merge(ctx, %{mopts: mopts, mtable: mtable, brief: Stream.uuid()})
    ctx = Map.put(ctx, :mailbox, start(mopts))
    {:ok, {:queued, id}} = Mailbox.brief(ctx.mailbox, "main", "d1", "Build it.", ctx.brief)
    :ok = Table.update(mtable, id, status: "delivered")
    {:ok, ctx}
  end

  describe "a reply" do
    test "whose turn ended with work open is news, and an end with no answer never is", ctx do
      assert %{status: "queued", wake: 2} = row(ctx, reply(ctx, "It runs.", open: true))
      assert %{status: "queued", wake: 1} = row(ctx, reply(ctx, "Done.", []))
      {:ok, {:queued, id}} = answered(ctx, asked(ctx), :ended, open: true)
      assert %{kind: "notice", wake: 1} = row(ctx, id)
    end

    # `Break_Owed_ReplyWaits`: with no debt, no later word tells the end.
    test "with no word owed for its message wakes at once", ctx do
      m = asked(ctx)
      :ok = Table.word_paid(ctx.mtable, "d1", m.id)
      {:ok, {:queued, id}} = answered(ctx, m, {:reply, "It runs."}, open: true)
      assert %{wake: 1} = row(ctx, id)
    end
  end

  # F-1084 (`Owed.tla`'s End and CarriedIsHeld): the parent ended the delegate.
  describe "the parent's own end" do
    # The reply to the message is delivered, and the word names it, not the report: it wakes.
    setup ctx do
      m = asked(ctx)
      {:ok, {:queued, held}} = answered(ctx, m, {:reply, "It runs."}, [])
      :ok = Table.update(ctx.mtable, held, status: "delivered")
      %{m: m, held: held}
    end

    test "carries a queued word whose reply the parent has, across restarts", ctx do
      id = word(ctx, ctx.m, {:reply, "It runs."})
      assert %{status: "queued", wake: 1} = row(ctx, id)
      :ok = stop_supervised(:mailbox)
      ctx = %{ctx | mailbox: start(ctx.mopts)}
      assert {:ok, :carried} = had(ctx, "It runs.")
      :ok = stop_supervised(:mailbox)
      start(ctx.mopts)
      held = ctx.held
      assert %{status: "carried", replaced_by: ^held} = row(ctx, id)
    end

    for {what, reply} <- [{"a reply the parent has not got", "Landed."}, {"no reply", nil}] do
      test "leaves a word with #{what}", ctx do
        id = word(ctx, ctx.m, {:reply, unquote(reply)})
        assert {:ok, :left} = had(ctx, unquote(reply) || "Landed.")
        assert %{status: "queued", wake: 1} = row(ctx, id)
      end
    end

    test "leaves a word that has gone in", ctx do
      id = word(ctx, ctx.m, {:reply, "It runs."})
      :ok = Table.update(ctx.mtable, id, status: "delivered")
      assert {:ok, :left} = had(ctx, "It runs.")
      assert %{status: "delivered"} = row(ctx, id)
    end
  end

  describe "the end of the work" do
    test "is news once the delegate's own message woke its parent since it was asked", ctx do
      m = asked(ctx)
      {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
      {:ok, {:queued, said}} = Mailbox.message(ctx.mailbox, "d1", "main", "Built at 9f3c.")
      :ok = Table.update(ctx.mtable, said, created_at: m.delivered_at + 1)
      assert %{wake: 2, status: "queued"} = row(ctx, word(ctx, m, {:reply, "All is well."}))
    end

    test "names the delivered report that holds its text, and is news", ctx do
      m = asked(ctx)
      {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
      report = report(ctx, "Built at 9f3c.", [])
      :ok = Table.update(ctx.mtable, report, status: "delivered")
      told = row(ctx, word(ctx, m, {:reply, "Built at 9f3c.\n"}))
      assert %{status: "queued", wake: 2} = told

      assert told.text ==
               "Delegate d1 has ended the work your message #{m.id} asked for. " <>
                 "Its last reply is the text of delivery #{row(ctx, report).uuid}."
    end

    # `Break_Owed_NameDue`: the parent would have the name of a row it never gets.
    for how <- [:undelivered, :superseded] do
      test "goes with its text when the report that carried it ends #{how}", ctx do
        m = asked(ctx)
        {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
        report = report(ctx, "Built at 9f3c.", head: "a1")
        told = word(ctx, m, {:reply, "Built at 9f3c."})
        assert %{status: "carried", replaced_by: ^report} = row(ctx, told)

        ends(ctx, report, unquote(how))
        assert %{status: "queued", wake: 1, text: text} = row(ctx, told)
        assert text =~ "asked for:\n\nBuilt at 9f3c."
      end
    end

    test "is not carried by the reply to its own request, which says no end", ctx do
      m = asked(ctx)
      {:ok, {:queued, reply}} = answered(ctx, m, {:reply, "Green."}, open: true)
      told = word(ctx, m, {:reply, "Green."})
      assert %{status: "queued", wake: 1, text: text} = row(ctx, told)
      assert text =~ "asked for:\n\nGreen."

      # Delivered, it is named, and the end still wakes.
      m = asked(ctx)
      :ok = Table.update(ctx.mtable, reply, created_at: 0)
      {:ok, {:queued, reply}} = answered(ctx, m, {:reply, "Green."}, open: true)
      :ok = Table.update(ctx.mtable, reply, status: "delivered")
      assert %{wake: 1, text: text} = row(ctx, word(ctx, m, {:reply, "Green."}))
      assert text =~ "the text of delivery #{row(ctx, reply).uuid}"
    end

    # A quiet row may wait for good, so what it holds would wake nobody.
    test "is not carried by a quiet message, and nor is the report", ctx do
      m = asked(ctx)
      {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
      {:ok, {:queued, quiet}} = Mailbox.message(ctx.mailbox, "d1", "main", "Green.", wake: false)
      told = row(ctx, word(ctx, m, {:reply, "Green."}))
      assert %{status: "queued", wake: 1, text: text} = told
      assert text =~ "asked for:\n\nGreen."
      assert %{status: "queued", wake: 1} = row(ctx, report(ctx, "Green.", []))
      assert %{status: "queued", wake: 0} = row(ctx, quiet)
    end

    test "makes news that carries it wake", ctx do
      [first, m] = [asked(ctx), asked(ctx)]
      {:ok, {:queued, news}} = answered(ctx, first, {:reply, "Green."}, open: true)
      assert %{status: "queued", wake: 2} = row(ctx, news)
      {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
      assert %{status: "carried", replaced_by: ^news} = row(ctx, word(ctx, m, {:reply, "Green."}))
      assert %{status: "queued", wake: 1} = row(ctx, news)
    end

    # `Break_Owed_WordWaits` and `Break_Owed_FailureWaits`.
    test "wakes a parent that heard nothing since, and one told of a failure", ctx do
      {:ok, {:queued, said}} = Mailbox.message(ctx.mailbox, "d1", "main", "Started.")
      m = asked(ctx)
      :ok = Table.update(ctx.mtable, said, created_at: m.delivered_at - 1)
      {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
      assert %{wake: 1} = row(ctx, word(ctx, m, {:reply, "All is well."}))

      for what <- [{:notice, "Its process is gone."}, {:reply, nil}] do
        m = asked(ctx)
        {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
        {:ok, {:queued, said}} = Mailbox.message(ctx.mailbox, "d1", "main", "Note.")
        :ok = Table.update(ctx.mtable, said, created_at: m.delivered_at + 1)
        assert %{wake: 1} = row(ctx, word(ctx, m, what))
      end
    end
  end

  # F-1070, `Carried.tla`'s Report. The brief's work ended in the turn of the parent's own message.
  describe "a reply that the report quotes whole" do
    for status <- ["queued", "delivered"] do
      test "is carried by the report, #{status}, and is due when the report is lost", ctx do
        m = asked(ctx)
        report = report(ctx, Quoted.text("It runs.", "Green."), [])
        :ok = Table.update(ctx.mtable, report, status: unquote(status))
        {:ok, {:queued, id}} = answered(ctx, m, {:reply, "Green.\n"}, [])
        assert %{status: "carried", replaced_by: ^report} = row(ctx, id)
        assert {:ok, %{id: ^report}} = Mailbox.answer_to(ctx.mailbox, m.uuid)

        if unquote(status) == "queued" do
          ends(ctx, report, :undelivered)
          assert %{status: "queued", wake: 1, text: "Green.\n"} = row(ctx, id)
        end
      end
    end

    test "wakes with any other text, and when its message came after the report", ctx do
      m = asked(ctx)
      report = report(ctx, Quoted.text("It runs.", "Green."), [])
      {:ok, {:queued, id}} = answered(ctx, m, {:reply, "Green. One test is new."}, [])
      assert %{status: "queued", wake: 1} = row(ctx, id)
      :ok = Table.update(ctx.mtable, report, created_at: 1)
      assert %{status: "queued", wake: 1} = row(ctx, reply(ctx, "Green.", []))
    end

    test "is named by the word for an older message too, which is news", ctx do
      m = asked(ctx)
      {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
      report = report(ctx, Quoted.text("It runs.", "Green."), [])
      :ok = Table.update(ctx.mtable, report, status: "delivered")
      assert %{wake: 2, text: text} = row(ctx, word(ctx, m, {:reply, "Green."}))
      assert text =~ "Its last reply is in the text of delivery #{row(ctx, report).uuid}."
    end
  end

  describe "a report that quotes a reply the parent" do
    setup ctx do
      m = asked(ctx)
      {:ok, {:queued, id}} = answered(ctx, m, {:reply, "Green."}, [])
      {:ok, m: m, reply: id}
    end

    test "has is news that names it", ctx do
      :ok = Table.update(ctx.mtable, ctx.reply, status: "delivered")
      assert %{status: "queued", wake: 2, text: text} = row = quoting(ctx, "It runs.")
      assert text == Quoted.named("It runs.", row(ctx, ctx.reply).uuid)
      refute text =~ "Green."
      # It is still the answer to the brief, for a stop and for a call that waits.
      id = row.id
      assert {:ok, %{id: ^id, status: "queued"}} = Mailbox.answer_to(ctx.mailbox, ctx.brief)

      assert {:ok, %{id: ^id, text: ^text}} =
               Mailbox.await(ctx.mailbox, "main", ctx.brief, scaled(5_000))
    end

    # `Break_Carried_NameQueued`.
    test "is still to get is news with its whole text", ctx do
      assert %{status: "queued", wake: 2, text: text} = quoting(ctx, "It runs.")
      assert text == Quoted.text("It runs.", "Green.")
    end

    test "has is carried when it tells nothing else, and is due when the reply is lost", ctx do
      reply = ctx.reply
      assert %{id: id, status: "carried", replaced_by: ^reply} = quoting(ctx, nil)
      ends(ctx, reply, :undelivered)
      assert %{status: "queued", wake: 1, text: text} = row(ctx, id)
      assert text == Quoted.text(nil, "Green.")
    end

    # `Break_Carried_NewsOnNews`: neither of the two would wake.
    test "is still to get as news wakes", ctx do
      :ok = Table.update(ctx.mtable, ctx.reply, wake: 2)
      assert %{status: "queued", wake: 1} = quoting(ctx, "It runs.")
    end

    for {title, reply, more} <- [
          {"is of another turn", [], [outside_of: ["another"]]},
          {"is of a turn that is not known", [], [outside_of: nil]},
          {"ended with an error", [is_error: 1], []},
          {"is told by a report with an error", [], [is_error: true]}
        ] do
      test "has wakes when the reply #{title}", ctx do
        :ok = Table.update(ctx.mtable, ctx.reply, [status: "delivered"] ++ unquote(reply))
        assert %{status: "queued", wake: 1, text: text} = quoting(ctx, "It runs.", unquote(more))
        assert text == Quoted.text("It runs.", "Green.")
      end
    end
  end

  test "a notice is news when its sender says so", ctx do
    notify = &Mailbox.notify(ctx.mailbox, "main", "It has started.", wake: &1, mode: :next_turn)
    assert {:ok, {:queued, id}} = notify.(:news)
    assert %{status: "queued", wake: 2} = row(ctx, id)
    assert {:refused, {:bad, :wake}} = notify.(:later)
    # F-1069: `message/5` takes it for the operator; `MCP` refuses an agent's "news".
    assert {:ok, {:queued, said}} =
             Mailbox.message(ctx.mailbox, "d1", "main", "Hi.", wake: :news)

    assert %{status: "queued", wake: 2} = row(ctx, said)
  end

  describe "the bound" do
    # NewsSeen (`Break_Delivery_NewsWaits`), through a restart.
    test "makes news a waking row, by its own timer, after a restart too", ctx do
      id = reply(ctx, "It runs.", open: true)
      cue(ctx)
      assert %{status: "queued", wake: 2} = row(ctx, id)

      :ok = stop_supervised(:mailbox)
      start(ctx.mopts ++ [news_bound: @subject_news_bound])
      assert {:ok, _} = await(fn -> if row(ctx, id).wake == 1, do: {:ok, id} end)
    end

    test "is counted from the row's store, and gives no row up", ctx do
      [young, old] = for text <- ["It runs.", "It runs on."], do: reply(ctx, text, open: true)
      now = System.os_time(:millisecond)
      :ok = Table.update(ctx.mtable, young, created_at: now - 600_000)
      :ok = Table.update(ctx.mtable, old, created_at: now - 900_000)
      cue(ctx)
      assert {:ok, _} = await(fn -> if row(ctx, old).wake == 1, do: {:ok, old} end)
      assert %{status: "queued"} = row(ctx, old)
      assert %{status: "queued", wake: 2} = row(ctx, young)
    end
  end

  # F-1104 (`ReportWaits.tla`): the app said that what one turn hands up may wait until its time.
  describe "a turn whose report may wait" do
    setup do
      {:ok, until: System.os_time(:millisecond) + 7_200_000}
    end

    test "hands up its report, a reply and a word as news until then", ctx do
      report = report(ctx, "Done.", until: ctx.until)
      reply = reply(ctx, "Yes.", until: ctx.until)
      m = asked(ctx)
      {:ok, _} = answered(ctx, m, {:reply, "It runs."}, [])
      word = word(ctx, m, {:reply, "Landed."}, until: ctx.until)
      until = ctx.until

      for id <- [report, reply, word] do
        row = row(ctx, id)
        assert %{status: "queued", wake: 2, news_until: ^until, news_of: "d1"} = row
      end

      assert row(ctx, report).text == "Done."
    end

    # `Break_ReportWaits_FailureWaits` and `Break_ReportWaits_GoneWaits`.
    test "wakes with an error, a notice, an end with no reply and its own message", ctx do
      opts = [until: ctx.until]

      for {result, n} <- Enum.with_index([%{is_error: true}, %{subtype: "error_max_turns"}]) do
        key = "brief-#{n}"
        reply = {:reply, "Stopped #{n}.", result}
        {:ok, {:queued, id}} = Mailbox.report(ctx.mailbox, "d1", "main", key, reply, opts)
        assert %{wake: 1, news_until: nil} = row(ctx, id)
      end

      notice = {:notice, "It was killed twice."}
      {:ok, {:queued, id}} = Mailbox.report(ctx.mailbox, "d1", "main", ctx.brief, notice, opts)
      assert %{wake: 1, news_until: nil} = row(ctx, id)
      {:ok, {:queued, id}} = answered(ctx, asked(ctx), :ended, opts)
      assert %{kind: "notice", wake: 1} = row(ctx, id)
      {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "d1", "main", "Look at this.")
      assert %{wake: 1} = row(ctx, id)
    end

    # `Break_ReportWaits_CommonBound`: the report waits past the bound of all other news.
    test "wakes its parent at its own time, not at the common bound, after a restart too", ctx do
      report = report(ctx, "Done.", until: ctx.until)
      news = reply(ctx, "It runs.", open: true)
      for id <- [report, news], do: :ok = Table.update(ctx.mtable, id, created_at: 1)
      cue(ctx)
      assert {:ok, _} = await(fn -> if row(ctx, news).wake == 1, do: {:ok, news} end)
      assert %{status: "queued", wake: 2} = row(ctx, report)

      :ok = stop_supervised(:mailbox)
      soon = System.os_time(:millisecond) + @subject_news_bound
      :ok = Table.update(ctx.mtable, report, news_until: soon)
      ctx = %{ctx | mailbox: start(ctx.mopts)}
      assert {:ok, _} = await(fn -> if row(ctx, report).wake == 1, do: {:ok, report} end)
      # It is older than the deliver bound, which counts from its latest time.
      cue(ctx)
      assert %{status: "queued"} = row(ctx, report)
      :ok = Table.update(ctx.mtable, report, news_until: 1)
      cue(ctx)
      assert {:ok, _} = await(fn -> ok?(row(ctx, report).status == "undelivered") end)
    end

    test "wakes its parent at once when the word is taken back, and answers the same again",
         ctx do
      [report, reply] = [
        report(ctx, "Done.", until: ctx.until),
        reply(ctx, "Yes.", until: ctx.until)
      ]

      other = reply(ctx, "It runs.", open: true)
      later = reply(ctx, "Later.", until: ctx.until + 1)
      taken = {:ok, %{due: [report, reply], in: false}}
      for _ <- 1..2, do: assert(taken == Mailbox.wake_news(ctx.mailbox, "d1", ctx.until))
      for id <- [report, reply], do: assert(%{status: "queued", wake: 1} = row(ctx, id))
      for id <- [other, later], do: assert(%{status: "queued", wake: 2} = row(ctx, id))
    end

    test "says of a word taken back late that its rows are in, or that there are none", ctx do
      wake = &Mailbox.wake_news(ctx.mailbox, "d1", ctx.until, &1)
      assert {:ok, %{due: [], in: false}} = wake.([])
      report = report(ctx, "Done.", until: ctx.until)
      :ok = Table.update(ctx.mtable, report, status: "delivered")
      assert {:ok, %{due: [], in: true}} = wake.([])
      assert {:ok, %{due: [], in: false}} = wake.(since: row(ctx, report).created_at + 1)
      assert {:ok, %{due: [], in: false}} = Mailbox.wake_news(ctx.mailbox, "d2", ctx.until)
    end

    # `Break_ReportWaits_EndDrops`: the parent's end takes it in its answer, once.
    test "gives its waiting report to the parent's end", ctx do
      report = report(ctx, "Done.", until: ctx.until)
      assert {:ok, %{id: ^report, text: "Done."}} = Mailbox.take_report(ctx.mailbox, "main", "d1")
      assert {:ok, :delivered} = Mailbox.told(ctx.mailbox, report, :written)
      assert %{status: "delivered"} = row(ctx, report)
      assert {:ok, %{due: [], in: true}} = Mailbox.wake_news(ctx.mailbox, "d1", ctx.until)
    end

    # What another row carries goes in with that one, which then wakes.
    test "wakes the row that carries its report when the word is taken back", ctx do
      news = reply(ctx, "Built.", open: true)
      :ok = Table.update(ctx.mtable, news, created_at: System.os_time(:millisecond) + 1)
      report = report(ctx, "Built.", until: ctx.until)
      assert %{status: "carried", replaced_by: ^news, wake: 2} = row(ctx, report)
      assert %{wake: 2} = row(ctx, news)
      assert {:ok, %{due: [], in: true}} = Mailbox.wake_news(ctx.mailbox, "d1", ctx.until)
      assert %{status: "queued", wake: 1} = row(ctx, news)
    end
  end

  # A row that wakes is never hidden in one that waits.
  describe "news that stands for a waking row wakes" do
    test "when it carries the report's text", ctx do
      news = reply(ctx, "Built.", open: true)
      :ok = Table.update(ctx.mtable, news, created_at: System.os_time(:millisecond) + 1)
      id = report(ctx, "Built.", [])
      assert %{status: "carried", replaced_by: ^news} = row(ctx, id)
      assert %{status: "queued", wake: 1} = row(ctx, news)
    end

    test "when it supersedes a report not delivered yet, and not when it supersedes news", ctx do
      first = reply(ctx, "It runs at a0.", head: "a0", open: true)
      news = reply(ctx, "It runs at a1.", head: "a1", open: true)
      assert %{status: "superseded", replaced_by: ^news} = row(ctx, first)
      assert %{status: "queued", wake: 2} = row(ctx, news)

      report = report(ctx, "Built at b2.", head: "b2")
      new = reply(ctx, "Rebased, and it runs.", head: "c3", open: true)
      assert %{status: "superseded", replaced_by: ^new} = row(ctx, report)
      assert %{status: "queued", wake: 1} = row(ctx, new)
    end

    test "when it is due in the place of a row that is not delivered", ctx do
      {:ok, {:queued, said}} = Mailbox.message(ctx.mailbox, "d1", "main", "Built.")
      report = report(ctx, "Built.", [])
      m = asked(ctx)
      :ok = Table.update(ctx.mtable, m.id, delivered_at: 0)
      {:ok, {:queued, news}} = answered(ctx, m, {:reply, "Built."}, open: true)
      assert %{status: "carried", wake: 2, replaced_by: ^said} = row(ctx, news)
      Table.free(ctx.mtable, said)
      assert %{status: "carried", replaced_by: ^news} = row(ctx, report)
      assert %{status: "queued", wake: 1} = row(ctx, news)
    end
  end

  # As a waking row: it goes in by itself in the end, so it holds its addressee's end, and it does
  # not hold a call that waits for another row.
  test "news holds its addressee's end, and is shown as a row that wakes", ctx do
    id = reply(ctx, "It runs.", open: true)
    assert {:ok, [%{id: ^id, wake: true}]} = Mailbox.pending(ctx.mailbox, "main")
    assert Table.open_to?(ctx.mtable, "main")
  end

  defp start(mopts),
    do: start_supervised!(Supervisor.child_spec({Mailbox, mopts}, id: :mailbox))

  defp row(ctx, id), do: Table.get(ctx.mtable, id)

  defp ok?(true), do: {:ok, true}
  defp ok?(false), do: nil

  defp cue(ctx) do
    Mailbox.cue(ctx.mailbox, %{topic: "sessions:test", ids: []})
    state_of(ctx.mailbox)
  end

  # A message of the parent's that went in to the delegate.
  defp asked(ctx) do
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "Green?")
    now = System.os_time(:millisecond)
    :ok = Table.update(ctx.mtable, id, status: "delivered", delivered_at: now)
    row(ctx, id)
  end

  defp answered(ctx, m, answer, opts),
    do: Mailbox.answered(ctx.mailbox, "d1", m.uuid, answer, opts)

  defp reply(ctx, text, opts) do
    {:ok, {:queued, id}} = answered(ctx, asked(ctx), {:reply, text}, opts)
    id
  end

  defp report(ctx, text, opts) do
    reply = {:reply, text, %{}}
    {:ok, {:queued, id}} = Mailbox.report(ctx.mailbox, "d1", "main", ctx.brief, reply, opts)
    id
  end

  # The report of a delegate whose work ended in the turn of the message `ctx.m`.
  defp quoting(ctx, own, more \\ []) do
    result = Map.merge(%{outside_of: [ctx.m.uuid]}, Map.new(more))
    reply = {:reply, Quoted.text(own, "Green."), result}
    {:ok, {:queued, id}} = Mailbox.report(ctx.mailbox, "d1", "main", ctx.brief, reply)
    row(ctx, id)
  end

  # No process of the parent's runs here, so the deliver bound gives its row up.
  defp ends(ctx, id, :undelivered) do
    :ok = Table.update(ctx.mtable, id, created_at: 0)
    cue(ctx)
    {:ok, _} = await(fn -> if row(ctx, id).status == "undelivered", do: {:ok, id} end)
    state_of(ctx.mailbox)
  end

  defp ends(ctx, id, :superseded) do
    reply(ctx, "Rebased.", head: "b2")
    assert %{status: "superseded"} = row(ctx, id)
  end

  # The last turn began after everything the delegate said.
  defp had(ctx, reply),
    do: Mailbox.word_had(ctx.mailbox, "d1", ctx.m.uuid, reply, "word:#{ctx.m.id}")

  defp word(ctx, m, what, more \\ []) do
    opts = [key: "word:#{m.id}", since: System.os_time(:millisecond) + 60_000] ++ more
    {:ok, {:queued, id}} = Mailbox.word(ctx.mailbox, "d1", m.uuid, what, opts)
    id
  end
end
