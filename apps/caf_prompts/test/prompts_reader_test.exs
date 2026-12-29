defmodule CodingAgentFramework.PromptsReaderTest do
  # F-785 (`Inbox.tla`): the inbox's reads run outside its process. No owner holds a prompt
  # here, so each prompt is the ledger's: an `opened` fact, and an `answer` row or none.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Acts, Intake, Mailbox, Prompts, Sessions, Store, Watch}

  setup do
    db = Path.join(test_dir(), "caf.db")
    {:ok, _} = Intake.Table.open(db)
    {:ok, _} = Sessions.Agents.open(db, "test")
    {:ok, _} = Mailbox.Table.open(db)
    {:ok, _} = Watch.Table.open(db)
    {:ok, adb} = Acts.Table.open(db)
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t"})
    paths = for key <- ~w(intake_db sessions_db mailbox_db watch_db acts_db)a, do: {key, db}
    %{db: db, adb: adb, acts: acts, paths: paths}
  end

  # The test is every owner: no prompt is open, so none is asked, `Intake` included (point 6).
  defp inbox(c) do
    me = self()
    opts = [host: "test", intake: me, sessions: me, mailbox: me, watch: me, acts: c.acts]
    start_supervised!({Prompts, opts ++ c.paths})
  end

  # `prompts:` is the test unless named: a page's late close comes to it, and waits for it.
  defp reader(c, opts \\ []) do
    opts = Keyword.merge([prompts: self(), host: "test", intake: self()], opts)
    start_supervised!({Prompts.Reader, opts ++ c.paths}, id: make_ref())
  end

  defp fact(c, act, prompt, fields \\ []) do
    {actor, state} =
      if act == "answer", do: {"sam", nil}, else: {"prompts:test", "#{act}:test:#{prompt}"}

    detail = JSON.encode!(%{prompt: prompt, kind: "ask", agent: "app-unit", opened_at: 1})
    # Of the running start: `Acts` closes another start's claims as interrupted at any time.
    row = [actor: actor, target: "app-unit", state: state, act: act, start_id: "s1"]
    row = row ++ [status: "settled", detail: detail, claimed_at: 1]
    [[id]] = Store.insert(c.adb, "acts", Keyword.merge(row, fields), "RETURNING id")
    id
  end

  defp closed?(c, prompt),
    do: Acts.Table.select(c.adb, "state = ?1", ["closed:test:#{prompt}"]) != []

  # Point 1: the same answers as the inbox's own, for a list and for a page.
  test "a read and a page answer as the inbox's", c do
    fact(c, "opened", "ask:1")
    fact(c, "answer", "ask:1", outcome: "verified", answer: "yes")
    fact(c, "closed", "ask:1")
    fact(c, "opened", "ask:2")
    fact(c, "answer", "ask:2", status: "claimed")
    inbox = inbox(c)
    reader = reader(c, prompts: inbox)

    assert {:ok, [%{id: "ask:2", status: "answering"}]} = Prompts.read(reader)
    assert Prompts.read(reader, kind: "ask") == Prompts.read(inbox, kind: "ask")
    assert {:ok, %{prompts: [%{id: "ask:1"}]}} = Prompts.answered(reader)
    assert Prompts.answered(reader) == Prompts.answered(inbox)
  end

  # Point 3: a reader knows no prompt; the ledger's open answer row makes it `answering`, and
  # once that row settles the prompt is gone from the list.
  test "a prompt whose answer row is open is answering, read from the ledger", c do
    fact(c, "opened", "ask:3")
    row = fact(c, "answer", "ask:3", status: "claimed")
    reader = reader(c)

    assert {:ok, [%{id: "ask:3", status: "answering", agent: "app-unit"}]} = Prompts.read(reader)

    Store.query(c.adb, "UPDATE acts SET status = 'settled', outcome = 'verified' WHERE id = ?1", [
      row
    ])

    assert {:ok, []} = Prompts.read(reader)
  end

  # Point 2: past the slots and the queue, a refusal; a waiting read whose caller ended never
  # starts. The page's late close holds the one slot until the test answers it.
  test "a full queue refuses, and a dropped caller's read never starts", c do
    fact(c, "opened", "ask:4")
    reader = reader(c, reads: 1, queue: 1)
    page = Task.async(fn -> Prompts.answered(reader) end)
    assert_receive {:"$gen_call", held, {:close_late, [%{id: "ask:4"}]}}, scaled(5_000)

    gone = spawn(fn -> Prompts.answered(reader) end)
    await(fn -> if queued(reader) == 1, do: {:ok, 1}, else: {:not_yet, 0} end)
    assert {:refused, :reads_full} = Prompts.read(reader)

    Process.exit(gone, :kill)
    await(fn -> if queued(reader) == 0, do: {:ok, 0}, else: {:not_yet, 1} end)
    GenServer.reply(held, :ok)
    assert {:ok, %{prompts: [%{id: "ask:4"}]}} = Task.await(page, scaled(5_000))
    # A started read of the dead caller would ask for the same close again, and hold the slot.
    assert {:ok, []} = Prompts.read(reader)
    refute_received {:"$gen_call", _, {:close_late, _}}
  end

  defp queued(reader), do: :queue.len(state_of(reader).queue)

  # Point 5: the inbox writes a late close only for a prompt whose answer row is neither open
  # nor taken when it writes. The rows come after the inbox's first read, which would close a
  # taken one itself (`rebuild/1`).
  test "the inbox writes a late close only when the answer row allows it", c do
    inbox = inbox(c)
    assert {:ok, []} = Prompts.read(inbox)
    for p <- ["ask:5", "ask:6", "ask:7"], do: fact(c, "opened", p)
    fact(c, "answer", "ask:6", status: "claimed")
    fact(c, "answer", "ask:7", outcome: "verified", answer: "yes")
    late = for p <- ["ask:5", "ask:6", "ask:7"], do: %{id: p, kind: "ask", agent: "app-unit"}

    assert :ok = Prompts.close_late(inbox, late)
    assert closed?(c, "ask:5")
    refute closed?(c, "ask:6")
    refute closed?(c, "ask:7")
  end

  # Point 7: a read that fails answers `unknown`, never an empty list, and frees its slot.
  test "a read that fails answers unknown", c do
    reader = reader(c, reads: 1)
    Store.query(c.adb, "DROP TABLE acts", [])

    capture_log(fn -> assert {:unknown, {:exit, _}} = Prompts.answered(reader) end)
    capture_log(fn -> assert {:unknown, {:exit, _}} = Prompts.read(reader) end)
  end
end
