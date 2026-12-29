defmodule CodingAgentFramework.RecordsRequestsTest do
  @moduledoc """
  The request rule (F-430b; `Records.tla`'s StopPass, Fallback, Sweep): `Intake` rows as
  `UserPromptSubmit`, `Stop` and `SessionEnd` posts leave them and `Mailbox` rows as it stores
  them, in this test's own files. The clock is the test's.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Mailbox.Table, as: MailboxTable
  alias CodingAgentFramework.Mailbox.Transport
  alias CodingAgentFramework.Records
  alias CodingAgentFramework.InjectedTurns
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Records.{Requests, Table}
  alias CodingAgentFramework.Records.Extension, as: Verb

  doctest Requests

  @t0 1_795_251_600_000
  @roles %{"operator" => "operator", "app-main" => "main", "app-unit" => "delegate"}
  @sessions %{"s1" => "app-main", "s2" => "app-unit"}

  setup do
    db = Path.join(test_dir(), "caf.db")
    clock = start_supervised!({Agent, fn -> @t0 end})
    {:ok, intake} = IntakeTable.open(db)
    {:ok, mailbox} = MailboxTable.open(db)
    ctx = %{db: db, clock: clock, intake: intake, mailbox: mailbox}
    Map.put(ctx, :records, start(ctx, :first))
  end

  defp start_only(ctx, id, more) do
    opts =
      more ++
        [
          db: ctx.db,
          intake_db: ctx.db,
          mailbox_db: ctx.db,
          host: "test",
          clock: fn -> Agent.get(ctx.clock, & &1) end,
          role: &Map.get(@roles, &1, "delegate"),
          agent: fn "work", sid -> @sessions[sid] end
        ]

    start_supervised!(Supervisor.child_spec({Records, opts}, id: id))
  end

  # Started, with its start's work behind it.
  defp start(ctx, id, more \\ []) do
    records = start_only(ctx, id, more)
    # Its start's sweep runs before this call, and sends it a `:place` that can still wait in
    # its mailbox when the call answers. The second call answers after that `:place`, so no
    # sweep of the start runs on into the test (a hold met it under load, F-666).
    {:ok, _} = Records.list(records, %{})
    _ = state_of(records)
    records
  end

  defp tick(ctx), do: Agent.get_and_update(ctx.clock, &{&1 + 1_000, &1 + 1_000})

  defp event(ctx, sid, name, data) do
    row = %{key: "#{name}:#{sid}:#{tick(ctx)}", event: name, session_id: sid}
    row = Map.merge(row, %{data: JSON.encode!(data), problem: nil, hold: nil})
    row = Map.put(row, :prompt_id, data["prompt_id"])
    {:new, id} = IntakeTable.insert(ctx.intake, "test", "work", row, Agent.get(ctx.clock, & &1))
    id
  end

  defp prompt(ctx, sid, text), do: event(ctx, sid, "UserPromptSubmit", %{"prompt" => text})

  defp row(ctx, from, to, text, kind \\ "msg") do
    uuid = "u-#{tick(ctx)}"
    row = %{from: from, to: to, text: text, uuid: uuid, kind: kind, status: "delivered"}
    id = MailboxTable.store(ctx.mailbox, row)

    MailboxTable.update(ctx.mailbox, id,
      session_id: "s1",
      delivered_at: Agent.get(ctx.clock, & &1)
    )

    uuid
  end

  # A `Stop` as `Intake` holds it: its row held while the rule is asked, then answered with what
  # the rule said, as the response that went out.
  defp stop(ctx, records, sid \\ "s1") do
    row = %{key: "Stop:#{sid}:#{tick(ctx)}", event: "Stop", session_id: sid, data: "{}"}
    row = Map.merge(row, %{problem: nil, hold: true})
    at = Agent.get(ctx.clock, & &1)
    {:new, id} = IntakeTable.insert(ctx.intake, "test", "work", row, at)
    event = %{agent: @sessions[sid], account: "work", session_id: sid, blocks: 0, input: %{}}
    answer = Records.stop_rule(event, [], fn :records -> records end)

    decision =
      case answer do
        {:block, reason} -> JSON.encode!(%{"decision" => "block", "reason" => reason})
        :pass -> ""
      end

    true = IntakeTable.move(ctx.intake, id, "held", "answered", decision, at)
    answer
  end

  defp features(records) do
    {:ok, %{records: rows}} = Records.list(records, %{kind: "feature"})
    rows
  end

  # F-917: each reader of one session's events searches an index of `intake_events` and never
  # scans the table. With no account, no index that starts `(host, account, …)` serves, so the
  # host's own session index does.
  test "each session read of intake_events searches by an index, none scans it", ctx do
    for {name, account, sql} <- Requests.statements() do
      marks = Regex.scan(~r/\?(\d+)/, sql) |> Enum.map(fn [_, n] -> String.to_integer(n) end)
      args = List.duplicate(1, Enum.max(marks))
      plan = Enum.map(Store.query(ctx.intake, "EXPLAIN QUERY PLAN " <> sql, args), &List.last/1)
      on_table = Enum.filter(plan, &(&1 =~ "intake_events"))
      what = "#{name}, account #{inspect(account)}: #{inspect(plan)}"

      assert on_table != [], what

      for step <- on_table do
        refute step =~ ~r/^SCAN( TABLE)? intake_events/, what
        assert step =~ ~r/^SEARCH .* USING (COVERING )?INDEX intake_events_/, what
      end

      if account == nil,
        do: assert(Enum.any?(on_table, &(&1 =~ "INDEX intake_events_host_session ")), what)
    end
  end

  test "an unmarked prompt is held once, then filed as a triage feature from its text", ctx do
    prompt(ctx, "s1", "Add dark mode.\nWith a toggle in the header.")

    assert {:block, reminder} = stop(ctx, ctx.records)
    assert reminder =~ "asked: true"
    assert features(ctx.records) == []

    assert :pass = stop(ctx, ctx.records)
    assert [%{key: key, title: "Add dark mode.", status: "triage"} = f] = features(ctx.records)
    assert f.body == "Add dark mode.\nWith a toggle in the header."
    assert %{created_by: "records", meta: %{"agent" => "app-main", "session_id" => "s1"}} = f

    assert {:ok, [%{fact: "created", mover: "records", reason: "unrecorded_request"}]} =
             Records.history(ctx.records, key)

    # Filed once: the next turn's Stop holds nothing.
    assert :pass = stop(ctx, ctx.records)
    assert [_one] = features(ctx.records)
  end

  test "a request marked in its turn is not held", ctx do
    prompt(ctx, "s1", "Add dark mode.")

    assert {:ok, %{key: "FEAT-1", marked: "prompt:test:" <> _}} =
             Records.create(ctx.records, "app-main", %{
               kind: "feature",
               title: "Dark mode",
               asked: true
             })

    assert :pass = stop(ctx, ctx.records)

    prompt(ctx, "s1", "Thanks.")

    assert {:refused, {:no_reason, "none"}} =
             Records.mark(ctx.records, "app-main", %{key: "none"})

    assert {:ok, "marked: none"} =
             Verb.call(ctx.records, "app-main", %{
               "act" => "mark",
               "key" => "none",
               "reason" => "a thanks"
             })

    assert :pass = stop(ctx, ctx.records)

    prompt(ctx, "s1", "Also the footer.")

    assert {:ok, %{record: "FEAT-1"}} =
             Records.mark(ctx.records, "app-main", %{key: "FEAT-1"})

    assert :pass = stop(ctx, ctx.records)
    assert [%{key: "FEAT-1"}] = features(ctx.records)
    assert {:refused, :no_open_request} = Records.mark(ctx.records, "app-main", %{key: "FEAT-1"})
  end

  # F-578: an alias word of the feature kind marks a request as its FEAT key does.
  test "a request is marked by WORK-n as by FEAT-n", ctx do
    stop_supervised!(:first)
    records = start(ctx, :work, key_word: "WORK", aliases: ["WORK"])
    {:ok, %{key: "WORK-1"}} = Records.create(records, "app-main", %{kind: "feature", title: "T"})

    prompt(ctx, "s1", "Also the footer.")
    assert {:ok, %{record: "WORK-1"}} = Records.mark(records, "app-main", %{key: "FEAT-1"})
    prompt(ctx, "s1", "And the header.")

    assert {:ok, "marked: WORK-1"} =
             Verb.call(records, "app-main", %{"act" => "mark", "key" => "WORK-1"})

    assert :pass = stop(ctx, records)
  end

  test "a peer's message, a brief, a report and the framework's own turns are never counted",
       ctx do
    peer = row(ctx, "app-unit", "app-main", "Done with the tests.")
    prompt(ctx, "s1", "From app-unit (message): Done with the tests. [delivery #{peer}]")
    row(ctx, "app-unit", "app-main", "The report.", "reply")
    row(ctx, "operator", "app-unit", "Build F-9.", "brief")
    row(ctx, "operator", "app-unit", "A word to a delegate.")
    woke = row(ctx, "app-unit", "app-main", "A long text.")
    %{id: woke_id} = MailboxTable.by_uuid(ctx.mailbox, woke)
    MailboxTable.update(ctx.mailbox, woke_id, woke_at: Agent.get(ctx.clock, & &1))
    prompt(ctx, "s1", Transport.Typed.wake(woke))
    prompt(ctx, "s1", InjectedTurns.read("task_notification"))
    # A delegate's own prompt is not a main session's.
    prompt(ctx, "s2", "Typed into a delegate.")

    assert :pass = stop(ctx, ctx.records)
    assert :pass = stop(ctx, ctx.records, "s2")
    assert features(ctx.records) == []
  end

  test "Claude Code's own turns are never counted: each shape of the pinned release", ctx do
    # Each shape of 2.1.322 (`caf_test`'s `priv/injected/SOURCES.md`).
    for {name, text} <- InjectedTurns.all() do
      refute Requests.person?(text, fn _kind, _uuid -> false end), name
      prompt(ctx, "s1", text)
    end

    assert :pass = stop(ctx, ctx.records)
    assert features(ctx.records) == []
  end

  test "a turn mixing a person's text and an injected block is a request of that text", ctx do
    notification = InjectedTurns.read("task_notification")
    peer = InjectedTurns.read("cross_session_message")
    handback = InjectedTurns.read("subagent_handback")

    # A person's text before a notification, and after a peer's frame and its guidance.
    prompt(ctx, "s1", "Fix the footer too.\n" <> notification)
    prompt(ctx, "s1", peer <> "\n\nAnd rename the button.")
    prompt(ctx, "s1", "Add a changelog entry.\n<system-reminder>\nA note.\n</system-reminder>")
    prompt(ctx, "s1", handback <> "\n\nThen ship it.")

    assert {:block, _} = stop(ctx, ctx.records)
    assert :pass = stop(ctx, ctx.records)

    assert [
             "Add a changelog entry.",
             "And rename the button.",
             "Fix the footer too.",
             "Then ship it."
           ] =
             ctx.records |> features() |> Enum.map(& &1.body) |> Enum.sort()
  end

  test "the operator's message to a main is one request, titled from the row's text", ctx do
    uuid = row(ctx, "operator", "app-main", "Ship the release notes.\nBy Friday.")
    # However it reached the pane, its prompt carries the row's mark: not counted twice.
    prompt(ctx, "s1", "From operator (message): Ship the release notes. [delivery #{uuid}]")

    assert {:block, _} = stop(ctx, ctx.records)
    assert :pass = stop(ctx, ctx.records)
    assert [%{title: "Ship the release notes."} = f] = features(ctx.records)
    assert f.meta["request"] == "delivery:#{uuid}"
    assert :pass = stop(ctx, ctx.records)
  end

  test "the sweep after a restart files a cut request turn once", ctx do
    # A turn cut while the framework was down: no Stop was posted, and the session ended.
    prompt(ctx, "s1", "Fix the login page.")
    event(ctx, "s1", "SessionEnd", %{"reason" => "other"})
    # A turn still running at the restart is its Stop's, not the sweep's.
    prompt(ctx, "s1", "And the signup page.")
    stop_supervised!(:first)

    records = start(ctx, :second)
    assert [%{title: "Fix the login page.", status: "triage"}] = features(records)
    stop_supervised!(:second)

    records = start(ctx, :third)
    assert [_one] = features(records)
    assert {:block, _} = stop(ctx, records)
    assert :pass = stop(ctx, records)
    assert [_, %{title: "And the signup page."}] = features(records)
  end

  # F-1011: a prompt typed while a turn runs posts at once, with that turn's `prompt_id`.
  test "a prompt queued into a running turn does not end it: the sweep files nothing", ctx do
    for text <- ["Fix the login page.", "And the signup page."],
        do: event(ctx, "s1", "UserPromptSubmit", %{"prompt" => text, "prompt_id" => "p1"})

    stop_supervised!(:first)
    assert features(start(ctx, :second)) == []
  end

  test "a message queued into a running turn is not ended by a prompt of that turn", ctx do
    event(ctx, "s1", "UserPromptSubmit", %{
      "prompt" => InjectedTurns.read("task_notification"),
      "prompt_id" => "p1"
    })

    row(ctx, "operator", "app-main", "Ship the release notes.")

    event(ctx, "s1", "UserPromptSubmit", %{
      "prompt" => InjectedTurns.read("task_notification"),
      "prompt_id" => "p1"
    })

    stop_supervised!(:first)
    assert features(start(ctx, :second)) == []
    stop_supervised!(:second)

    event(ctx, "s1", "UserPromptSubmit", %{
      "prompt" => InjectedTurns.read("task_notification"),
      "prompt_id" => "p2"
    })

    assert [%{title: "Ship the release notes."}] = features(start(ctx, :third))
  end

  test "a prompt of the next turn ends a cut turn: the sweep files its request alone", ctx do
    for {text, turn} <- [{"Fix the login page.", "p1"}, {"And the signup page.", "p2"}],
        do: event(ctx, "s1", "UserPromptSubmit", %{"prompt" => text, "prompt_id" => turn})

    stop_supervised!(:first)
    assert [%{title: "Fix the login page."}] = features(start(ctx, :second))
  end

  test "a later prompt ends nothing while the turn of either is not known", ctx do
    prompt(ctx, "s1", "Fix the login page.")

    event(ctx, "s1", "UserPromptSubmit", %{
      "prompt" => "And the signup page.",
      "prompt_id" => "p2"
    })

    prompt(ctx, "s1", "Then the footer.")
    stop_supervised!(:first)
    assert features(start(ctx, :second)) == []
    stop_supervised!(:second)

    event(ctx, "s1", "Stop", %{})
    assert [_, _, _] = features(start(ctx, :third))
  end

  # F-469: another connection holds the file's write lock past `Store.busy_bound/0`. The
  # daily sweep is skipped and counted, Records lives on, and its next tick files the request.
  describe "a busy store (F-469)" do
    test "a sweep is skipped, a call answers store_busy, and the next tick files", ctx do
      prompt(ctx, "s1", "Fix the login page.")
      event(ctx, "s1", "SessionEnd", %{"reason" => "other"})
      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(ctx.db) end)

      log =
        CodingAgentFramework.TestLog.capture_log(
          [format: "$metadata$message\n", metadata: [:pid]],
          fn ->
            send(ctx.records, :place)
            send(ctx.records, :place)
            assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(ctx.records, scaled(10_000))
          end
        )

      assert skips(log, ctx.records, "Records") == 1

      assert Records.create(ctx.records, "app-main", %{kind: "feature", title: "B"}) ==
               {:unknown, :store_busy}

      :ok = CodingAgentFramework.Store.let_go(held)
      send(ctx.records, :place)
      assert [%{title: "Fix the login page.", status: "triage"}] = features(ctx.records)
      assert %{busy: %{skipped: 2, streak: 0}} = state_of(ctx.records)
    end

    # F-787: the start's sweep crashed the part, and with it every part after it in the tree.
    test "a start skips its sweep and lives, and its next tick files", ctx do
      stop_supervised!(:first)
      prompt(ctx, "s1", "Fix the login page.")
      event(ctx, "s1", "SessionEnd", %{"reason" => "other"})

      records = start_held(ctx)
      send(records, :place)
      assert [%{title: "Fix the login page.", status: "triage"}] = features(records)
      assert %{busy: %{skipped: 2, streak: 0}} = state_of(records)
    end

    test "a first start that was skipped still files no request asked before it", ctx do
      stop_supervised!(:first)
      CodingAgentFramework.Store.query(ctx.intake, "DELETE FROM record_places", [])
      prompt(ctx, "s1", "An old prompt.")
      event(ctx, "s1", "SessionEnd", %{"reason" => "other"})

      # The first read after the skip is a call's, not a tick's.
      records = start_held(ctx)
      assert :pass = stop(ctx, records)
      send(records, :place)
      assert features(records) == []

      prompt(ctx, "s1", "A new prompt.")
      event(ctx, "s1", "SessionEnd", %{"reason" => "other"})
      send(records, :place)
      assert [%{title: "A new prompt."}] = features(records)
    end
  end

  # Records started while another connection holds the write lock, which is let go after both
  # reads of its start were skipped.
  defp start_held(ctx) do
    {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(ctx.db) end)

    {records, log} =
      CodingAgentFramework.TestLog.with_log(
        [format: "$metadata$message\n", metadata: [:pid]],
        fn ->
          records = start_only(ctx, :held, [])
          assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(records, scaled(10_000))
          records
        end
      )

    assert skips(log, records, "Records") == 1
    :ok = CodingAgentFramework.Store.let_go(held)
    records
  end

  test "requests asked before the part first started are not filed", ctx do
    stop_supervised!(:first)
    db = Path.join(test_dir(), "caf.db")
    {:ok, intake} = IntakeTable.open(db)
    ctx = %{ctx | db: db, intake: intake}
    prompt(ctx, "s1", "An old prompt.")

    records = start(ctx, :fresh)
    assert :pass = stop(ctx, records)
    assert features(records) == []
  end

  test "each transport's delivery mark, read as the rule reads it" do
    pointer = Transport.pointer_line("/h/due/main/7.md")

    for text <- [
          Transport.Typed.text("From operator (message): hi", "u1"),
          Transport.Typed.pointer("From operator (message): " <> pointer, "u1"),
          Transport.Waiter.text("From operator (message): hi", "u1"),
          Transport.Launch.text("Build it.", "u1"),
          Transport.Launch.pointer(Transport.pointer_line("/h/due/d1/7.md", false), "u1"),
          Transport.Typed.wake("u1")
        ] do
      refute Requests.person?(text, fn _kind, "u1" -> true end), text
    end

    # `stream` and `call` reach no prompt: a headless delegate's line and a tool's result.
    assert Requests.person?("Add dark mode.", fn _kind, _uuid -> true end)
  end

  # A held turn is not an ended one (`Records.tla`'s Sweep needs the turn ended): a restart
  # between the block and the agent's create files nothing, and the create is the one feature.
  test "a restart between the hold and the create gives exactly one feature", ctx do
    prompt(ctx, "s1", "Add dark mode.")
    assert {:block, _} = stop(ctx, ctx.records)
    stop_supervised!(:first)

    records = start(ctx, :second)
    assert features(records) == []

    assert {:ok, %{marked: "prompt:" <> _}} =
             Records.create(records, "app-main", %{kind: "feature", title: "Dark", asked: true})

    assert :pass = stop(ctx, records)
    assert [%{title: "Dark"}] = features(records)
  end

  test "a turn is blocked at most once: a request after the block is filed at the next Stop",
       ctx do
    prompt(ctx, "s1", "Add dark mode.")
    assert {:block, _} = stop(ctx, ctx.records)

    assert {:ok, _} =
             Records.create(ctx.records, "app-main", %{
               kind: "feature",
               title: "Dark",
               asked: true
             })

    # The operator's message, queued into the turn the block kept running.
    row(ctx, "operator", "app-main", "And the footer.")

    assert :pass = stop(ctx, ctx.records)
    assert [%{title: "Dark"}, %{title: "And the footer."}] = features(ctx.records)
  end

  test "an open request holds no place, and a read takes at most a batch of rows", ctx do
    first = prompt(ctx, "s1", "Add dark mode.")
    assert {:block, _} = stop(ctx, ctx.records)
    {:ok, table} = Table.open(ctx.db)
    assert Table.place(table, "intake") >= first

    # A delegate's prompts, which are no requests, more than one read takes.
    ids = for i <- 1..(Requests.batch() + 10), do: prompt(ctx, "s2", "step #{i}")
    asked = prompt(ctx, "s1", "And the footer.")

    # One read: the first request is marked, and the place stops at the batch's last row.
    assert {:ok, %{source: one}} =
             Records.mark(ctx.records, "app-main", %{key: "none", reason: "a thanks"})

    assert one == "prompt:test:#{first}"
    assert Table.place(table, "intake") == Enum.at(ids, Requests.batch() - 1)

    # The next read goes on from there, and finds the request past it.
    assert {:ok, %{source: source}} =
             Records.mark(ctx.records, "app-main", %{key: "none", reason: "a thanks"})

    assert source == "prompt:test:#{asked}"
    assert Table.place(table, "intake") == asked
  end

  # F-836: `agent:` runs while the sources are read. Another connection takes the write lock
  # there and lets it go, which it cannot do while the read is inside a write's transaction.
  test "a mark and an asked create read the requests with no write lock held", ctx do
    me = self()

    agent = fn "work", sid ->
      case Store.hold(ctx.db) do
        {:ok, held} -> send(me, {:lock, Store.let_go(held)})
        other -> send(me, {:lock, other})
      end

      @sessions[sid]
    end

    stop_supervised!(:first)
    records = start(ctx, :probed, agent: agent)

    asked = prompt(ctx, "s1", "Add dark mode.")
    change = %{key: "none", reason: "a thanks"}
    assert {:ok, %{source: source}} = Records.mark(records, "app-main", change)
    assert source == "prompt:test:#{asked}"
    assert_received {:lock, :ok}

    asked = prompt(ctx, "s1", "And the footer.")
    fields = %{kind: "feature", title: "The footer", asked: true}
    assert {:ok, %{marked: marked}} = Records.create(records, "app-main", fields)
    assert marked == "prompt:test:#{asked}"
    assert_received {:lock, :ok}
    refute_received {:lock, _}
  end

  # The lines of `part`'s skip warning that `pid` logged (F-469): one per streak.
  defp skips(log, pid, part) do
    from = "pid=#{:erlang.pid_to_list(pid)}"
    log |> String.split("\n") |> Enum.count(&(&1 =~ from and &1 =~ "#{part} skipped a tick"))
  end
end
