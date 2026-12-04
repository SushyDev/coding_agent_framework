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
  alias CodingAgentFramework.Records.Requests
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

  defp start(ctx, id) do
    opts = [
      db: ctx.db,
      intake_db: ctx.db,
      mailbox_db: ctx.db,
      host: "test",
      clock: fn -> Agent.get(ctx.clock, & &1) end,
      role: &Map.get(@roles, &1, "delegate"),
      agent: fn "work", sid -> @sessions[sid] end
    ]

    records = start_supervised!(Supervisor.child_spec({Records, opts}, id: id))
    # Its sweep has run once this call answers.
    {:ok, _} = Records.list(records, %{})
    records
  end

  defp tick(ctx), do: Agent.get_and_update(ctx.clock, &{&1 + 1_000, &1 + 1_000})

  defp event(ctx, sid, name, data) do
    row = %{key: "#{name}:#{sid}:#{tick(ctx)}", event: name, session_id: sid}
    row = Map.merge(row, %{data: JSON.encode!(data), problem: nil, hold: nil})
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

  defp stop(records, sid \\ "s1") do
    event = %{agent: @sessions[sid], account: "work", session_id: sid, blocks: 0, input: %{}}
    Records.stop_rule(event, [], fn :records -> records end)
  end

  defp features(records) do
    {:ok, %{records: rows}} = Records.list(records, %{kind: "feature"})
    rows
  end

  test "an unmarked prompt is held once, then filed as a triage feature from its text", ctx do
    prompt(ctx, "s1", "Add dark mode.\nWith a toggle in the header.")

    assert {:block, reminder} = stop(ctx.records)
    assert reminder =~ "asked: true"
    assert features(ctx.records) == []

    assert :pass = stop(ctx.records)
    assert [%{key: key, title: "Add dark mode.", status: "triage"} = f] = features(ctx.records)
    assert f.body == "Add dark mode.\nWith a toggle in the header."
    assert %{created_by: "records", meta: %{"agent" => "app-main", "session_id" => "s1"}} = f

    assert {:ok, [%{fact: "created", mover: "records", reason: "unrecorded_request"}]} =
             Records.history(ctx.records, key)

    # Filed once: the next turn's Stop holds nothing.
    assert :pass = stop(ctx.records)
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

    assert :pass = stop(ctx.records)

    prompt(ctx, "s1", "Thanks.")

    assert {:refused, {:no_reason, "none"}} =
             Records.mark(ctx.records, "app-main", %{key: "none"})

    assert {:ok, "marked: none"} =
             Verb.call(ctx.records, "app-main", %{
               "act" => "mark",
               "key" => "none",
               "reason" => "a thanks"
             })

    assert :pass = stop(ctx.records)

    prompt(ctx, "s1", "Also the footer.")

    assert {:ok, %{record: "FEAT-1"}} =
             Records.mark(ctx.records, "app-main", %{key: "FEAT-1"})

    assert :pass = stop(ctx.records)
    assert [%{key: "FEAT-1"}] = features(ctx.records)
    assert {:refused, :no_open_request} = Records.mark(ctx.records, "app-main", %{key: "FEAT-1"})
  end

  test "a peer's message, a brief, a report and the framework's own turns are never counted",
       ctx do
    peer = row(ctx, "app-unit", "app-main", "Done with the tests.")
    prompt(ctx, "s1", "From app-unit (message): Done with the tests. [delivery #{peer}]")
    row(ctx, "app-unit", "app-main", "The report.", "reply")
    row(ctx, "operator", "app-unit", "Build F-9.", "brief")
    row(ctx, "operator", "app-unit", "A word to a delegate.")
    prompt(ctx, "s1", Transport.Typed.wake("u-9"))
    prompt(ctx, "s1", "<task-notification>\n<status>completed</status>")
    # A delegate's own prompt is not a main session's.
    prompt(ctx, "s2", "Typed into a delegate.")

    assert :pass = stop(ctx.records)
    assert :pass = stop(ctx.records, "s2")
    assert features(ctx.records) == []
  end

  test "the operator's message to a main is one request, titled from the row's text", ctx do
    uuid = row(ctx, "operator", "app-main", "Ship the release notes.\nBy Friday.")
    # However it reached the pane, its prompt carries the row's mark: not counted twice.
    prompt(ctx, "s1", "From operator (message): Ship the release notes. [delivery #{uuid}]")

    assert {:block, _} = stop(ctx.records)
    assert :pass = stop(ctx.records)
    assert [%{title: "Ship the release notes."} = f] = features(ctx.records)
    assert f.meta["request"] == "delivery:#{uuid}"
    assert :pass = stop(ctx.records)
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
    assert {:block, _} = stop(records)
    assert :pass = stop(records)
    assert [_, %{title: "And the signup page."}] = features(records)
  end

  test "requests asked before the part first started are not filed", ctx do
    stop_supervised!(:first)
    db = Path.join(test_dir(), "caf.db")
    {:ok, intake} = IntakeTable.open(db)
    ctx = %{ctx | db: db, intake: intake}
    prompt(ctx, "s1", "An old prompt.")

    records = start(ctx, :fresh)
    assert :pass = stop(records)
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
      refute Requests.person?(text), text
    end

    # `stream` and `call` reach no prompt: a headless delegate's line and a tool's result.
    assert Requests.person?("Add dark mode.")
  end
end
