defmodule CodingAgentFramework.MailboxWidgetsTest do
  @moduledoc """
  Each delivered row read back as its widget (F-449), and a message's `ref` and `quiet`, over a
  real `Mailbox` and its table, as `MailboxAskTest`'s are.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Grants, Mailbox, SessionsSetup}
  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.Sessions.Table, as: Agents

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    grants = Grants.new(fn -> tree end, operator: "operator")
    db = Path.join(ctx.dir, "caf.db")
    {:ok, sessions} = Agents.open(db)

    Agents.starting(sessions, %{
      host: "test",
      name: "d1",
      role: "delegate",
      account: "work",
      cwd: ctx.dir,
      project: "app",
      socket: "d1",
      # No process runs for this row. Its deadline lies ahead, or any `Sessions` pass that comes
      # (a cue, a poll) finds a starting row past its deadline with a dead socket and refuses it.
      deadline: System.os_time(:millisecond) + 3_600_000
    })

    mopts = [db: db, grants: grants, stream: ctx.stream, sessions_db: db, host: "test"]
    {:ok, mtable} = Table.open(db)
    {:ok, mtable: mtable, mailbox: start_supervised!({Mailbox, mopts})}
  end

  # The row as a transport leaves it once delivered.
  defp delivered(ctx, id) do
    :ok =
      Table.update(ctx.mtable, id, status: "delivered", via: "waiter", delivered_at: 1_000 + id)

    Table.get(ctx.mtable, id).uuid
  end

  # The widget of the row to agent `to` stored under `uuid`.
  defp widget(ctx, to, uuid) do
    {:ok, %{^uuid => widget}} = Mailbox.widgets(ctx.mailbox, to, [uuid])
    widget
  end

  test "a report, a reply, a notice and a quiet message read back as their widgets", ctx do
    m = ctx.mailbox
    {:ok, {:queued, _}} = Mailbox.brief(m, "main", "d1", "Fix the footer.", "brief-1")
    {:ok, {:queued, report}} = Mailbox.report(m, "d1", "main", "brief-1", {:reply, "Done.", %{}})
    uuid = delivered(ctx, report)

    assert %{v: 1, kind: "delivery.report", ref: ^uuid, source: "framework", data: data} =
             widget(ctx, "main", uuid)

    assert data == %{
             uuid: uuid,
             from: "d1",
             host: "test",
             account: "work",
             via: "waiter",
             body: "Done.",
             delivered_at: 1_000 + report,
             quiet: false,
             reply_to: "brief-1"
           }

    # A message with a key, a ref and quiet: its key is no reply.
    assert {:ok, {:queued, sent}} =
             Mailbox.message(m, "main", "d1", "Tests pass.", key: "k", ref: "F-12", quiet: true)

    sent_uuid = delivered(ctx, sent)
    assert %{kind: "delivery.msg", ref: "F-12", data: data} = widget(ctx, "d1", sent_uuid)
    # The uuid is there whatever the ref, so a reply threads to it.
    assert {data.uuid, data.from, data.host, data.quiet} == {sent_uuid, "main", nil, true}
    refute Map.has_key?(data, :reply_to)
    assert %{ref: "F-12", quiet: 1} = Table.get(ctx.mtable, sent)

    # A reply to it names the message it answers.
    Table.store(
      ctx.mtable,
      %{from: "d1", to: "main", text: "Yes.", uuid: "r1", kind: "reply"}
      |> Map.put(:reply_to, sent_uuid)
    )

    assert %{kind: "delivery.reply", ref: "r1", data: %{reply_to: ^sent_uuid, body: "Yes."}} =
             widget(ctx, "main", "r1")

    {:ok, {:queued, notice}} =
      Mailbox.notify(m, "d1", "Job 7 ended.", kind: :notice, mode: :next_turn)

    notice_uuid = delivered(ctx, notice)

    assert %{kind: "delivery.notice", data: %{from: "framework", body: "Job 7 ended."}} =
             widget(ctx, "d1", notice_uuid)

    # A uuid no row has, or a row to another agent, is left out; a list too long is refused.
    assert {:ok, found} = Mailbox.widgets(m, "main", ["none", uuid, sent_uuid, notice_uuid])
    assert Map.keys(found) == [uuid]
    assert {:ok, %{}} == Mailbox.widgets(m, "d1", [uuid])
    too_many = for n <- 1..1_001, do: "u#{n}"
    assert {:refused, {:bad, :uuids}} = Mailbox.widgets(m, "main", too_many)
  end

  test "an answer carries its ask's id and fields", ctx do
    question = %{
      "header" => "Base",
      "question" => "Rebase or merge?",
      "multiSelect" => false,
      "options" => [
        %{"label" => "Rebase", "description" => "linear"},
        %{"label" => "Merge", "description" => "keeps the merge"}
      ]
    }

    {:ok, {:asked, ask}} = Mailbox.ask(ctx.mailbox, "d1", [question])
    answer = [%{"labels" => ["Rebase"], "text" => "Keep it short."}]
    {:ok, {:queued, id}} = Mailbox.answer(ctx.mailbox, ask, answer)
    uuid = delivered(ctx, id)
    ask_uuid = Table.get(ctx.mtable, ask).uuid

    assert %{kind: "delivery.answer", data: data} = widget(ctx, "d1", uuid)
    assert {data.ask, data.ask_id, data.header} == {ask_uuid, ask, "Base"}
    assert {data.picked, data.notes, data.from} == {["Rebase"], "Keep it short.", "operator"}
    assert data.answers == [%{header: "Base", picked: ["Rebase"], notes: "Keep it short."}]
    # Who answered and when: with `ask_id` and `uuid`, what the marker names (F-468).
    assert {data.answered_by, data.answered_at} ==
             {"operator", Table.get(ctx.mtable, id).created_at}

    refute Map.has_key?(data, :reply_to)
  end

  test "a bad ref or quiet is refused by name, and nothing is stored", ctx do
    m = ctx.mailbox

    for ref <- ["", "has space", "-lead", String.duplicate("a", 65), 12] do
      assert {:refused, {:bad, :ref}} = Mailbox.message(m, "main", "d1", "Hi.", ref: ref)
    end

    assert {:refused, {:bad, :quiet}} = Mailbox.message(m, "main", "d1", "Hi.", quiet: "yes")
    assert Table.rows(ctx.mtable) == []

    # Left out, a message is not quiet and has no ref: its widget's ref is its uuid.
    {:ok, {:queued, id}} = Mailbox.message(m, "main", "d1", "Hi.", ref: String.duplicate("a", 64))
    assert %{quiet: 0} = Table.get(ctx.mtable, id)
    {:ok, {:queued, plain}} = Mailbox.message(m, "main", "d1", "Hi again.")
    uuid = delivered(ctx, plain)
    assert %{ref: ^uuid, data: %{quiet: false}} = widget(ctx, "d1", uuid)
  end
end
