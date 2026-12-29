defmodule CodingAgentFramework.Mailbox.TableTest do
  @moduledoc "`Mailbox.Table`: one answer per row, one row per uuid, a file F-77 made, and the reset of F-518's old names."
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.{Store, TestHost, TestPlan}
  alias Exqlite.Sqlite3

  doctest Table

  test "one reply per answered row, one row per uuid: a second one stores nothing" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "m.db"))
    id = Table.store(db, reply("app-unit-a", "r1", "m1"))
    assert is_integer(id)
    assert Table.store(db, reply("app-unit-a", "r2", "m1")) == nil
    assert Table.store(db, %{reply("app-unit-a", "r1", "m9") | text: "again"}) == nil
    assert %{reply_to: "m1", text: "done", status: "queued", again: 0} = Table.get(db, id)
    assert [%{id: ^id}] = Table.open_rows(db)
  end

  # Delivery.tla's ReplyOrNotice: one key on the answered row, so the table keeps "never both".
  test "a notice and a reply to one row: the first in keeps it, either way" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "both.db"))
    notice = Table.store(db, %{reply("framework", "n1", "m1") | kind: "notice"})
    assert Table.store(db, Map.put(reply("app-unit-a", "r1", "m1"), :subtype, "success")) == nil
    reply = Table.store(db, Map.put(reply("app-unit-a", "r2", "m2"), :is_error, true))
    assert Table.store(db, %{reply("framework", "n2", "m2") | kind: "notice"}) == nil

    assert [%{id: ^notice, from_agent: "framework", subtype: nil}, %{id: ^reply, is_error: 1}] =
             Table.open_rows(db)
  end

  # A row made due again goes first among the open rows.
  test "open rows: a row made due again first, then the oldest" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "order.db"))
    a = Table.store(db, reply("x", "u1", nil))
    b = Table.store(db, reply("x", "u2", nil))
    c = Table.store(db, Map.put(reply("x", "u3", nil), :again, true))
    assert Enum.map(Table.open_rows(db), & &1.id) == [c, a, b]
  end

  test "a file whose table F-77 made opens with its rows and gains its later columns" do
    path = Path.join(TestHost.test_dir(), "old.db")
    {:ok, old} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(old, """
      CREATE TABLE messages (
        id INTEGER PRIMARY KEY, from_agent TEXT NOT NULL, to_agent TEXT NOT NULL,
        text TEXT NOT NULL, uuid TEXT NOT NULL, status TEXT NOT NULL, session_id TEXT,
        attempt TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
      INSERT INTO messages VALUES (1, 'main', 'app-unit-a', 'hi', 'm1', 'delivered', 's1', NULL,
        0, 0);
      """)

    :ok = Sqlite3.close(old)
    {:ok, db} = Table.open(path)
    assert %{uuid: "m1", reply_to: nil, kind: nil, again: 0} = Table.get(db, 1)
    assert [%{id: 1}] = Table.unanswered(db, "s1", ["m1", "m2"])
    assert is_integer(Table.store(db, reply("app-unit-a", "r1", "m1")))
    # A second open finds the columns and the indexes there.
    assert {:ok, _} = Table.open(path)
  end

  # F-547: a file whose rows F-518's renames left under the old names, as an earlier build made
  # it, with no `messages_version`. The writer's open resets them once, in every state.
  test "the writer's open resets the old names' rows once, and logs each column's count" do
    path = Path.join(TestHost.test_dir(), "steer.db")
    {:ok, old} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(old, """
      CREATE TABLE messages (
        id INTEGER PRIMARY KEY, from_agent TEXT NOT NULL, to_agent TEXT NOT NULL,
        text TEXT NOT NULL, uuid TEXT NOT NULL, status TEXT NOT NULL, session_id TEXT,
        attempt TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, kind TEXT,
        via TEXT, mode TEXT NOT NULL DEFAULT 'next_turn');
      INSERT INTO messages (id, from_agent, to_agent, text, uuid, status, attempt, via, mode,
        created_at, updated_at) VALUES
        (1, 'd1', 'main', 'q', 'u1', 'queued', 'no_waiter', NULL, 'steer', 0, 0),
        (2, 'd1', 'main', 's', 'u2', 'sending', NULL, 'steer', 'steer', 0, 0),
        (3, 'd1', 'main', 'u', 'u3', 'unknown', 'steer_bound', 'steer', 'steer', 0, 0),
        (4, 'd1', 'main', 'd', 'u4', 'delivered', NULL, 'steer', 'steer', 0, 0),
        (5, 'd1', 'main', 'n', 'u5', 'delivered', NULL, 'waiter', 'next_turn', 0, 0);
      """)

    :ok = Sqlite3.close(old)

    # The reader's open resets nothing.
    {:ok, reader} = Table.open_read(path)
    assert %{mode: "steer", via: "steer", attempt: "steer_bound"} = Table.get(reader, 3)

    log = capture_log(fn -> assert {:ok, _} = Table.open(path) end)
    assert log =~ "reset rows of the old names, by column: mode 4, via 3, attempt 1"

    {:ok, db} = Table.open(path)

    assert [
             %{id: 1, status: "queued", mode: "now", via: nil, attempt: "no_waiter"},
             %{id: 2, status: "sending", mode: "now", via: "tool_context"},
             %{id: 3, status: "unknown", mode: "now", via: "tool_context"},
             %{id: 4, status: "delivered", mode: "now", via: "tool_context"},
             %{id: 5, mode: "next_turn", via: "waiter"}
           ] = Table.rows(db)

    assert %{attempt: "tool_context_bound"} = Table.get(db, 3)
    assert Enum.map(Table.open_rows(db), & &1.id) == [1, 2, 3]

    # The version is stored: a later open neither scans nor writes, so an old value written
    # after the reset stays as it is, and nothing is logged.
    :ok = Table.update(db, 5, mode: "steer")
    assert Table.rename_reset(db) == :current
    log = capture_log(fn -> assert {:ok, _} = Table.open(path) end)
    # Only its own line: another test of this VM may log meanwhile.
    refute log =~ "reset rows of the old names"
    assert %{mode: "steer"} = Table.get(db, 5)
  end

  # F-767: the SQL each read runs is caught as it runs, so a later change to either query
  # that loses its index fails here.
  test "the open rows and the rides read through their indexes, not a scan of every row" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "plan.db"))

    assert plan(db, fn -> Table.open_rows(db) end) =~ "INDEX messages_open"

    assert plan(db, fn -> Table.unanswered_rides(db, "s1", ["u1", "u2"]) end) =~
             "INDEX messages_ride"
  end

  # F-900: each of these walked every message, with its text.
  test "the asks, a brief, a carrier, a supersede and the rows not delivered walk no table" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "plans.db"))

    for {read, index} <- [
          {fn -> Table.open_asks(db) end, "messages_ask (kind=?)"},
          {fn -> Table.brief(db, "d1") end, "messages_brief (to_agent=?)"},
          {fn -> Table.carrier(db, "d1", "main", "done", 5) end,
           "messages_pair (from_agent=? AND to_agent=? AND created_at>?)"},
          {fn -> Table.supersede(db, "d1", "main", "h", 9) end,
           "messages_pair (from_agent=? AND to_agent=?)"},
          {fn -> Table.not_delivered_rows(db) end, "messages_undelivered (status=?)"}
        ] do
      plan = plan(db, read)
      assert plan =~ "INDEX #{index}"
      refute plan =~ "SCAN"
    end
  end

  test "the indexed reads answer what a walk of every row does, a row with no kind too" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "same.db"))
    statuses = ~w(queued sending unknown undelivered delivered superseded ended kept)
    kinds = ["msg", "reply", "brief", "ask", nil]

    for {{kind, status}, n} <- Enum.with_index(for(s <- statuses, k <- kinds, do: {k, s})) do
      [from, to] = if rem(n, 3) == 0, do: ["d2", "d1"], else: ["d1", "main"]

      row = %{
        reply(from, "u#{n}", nil)
        | kind: kind || "msg",
          to: to,
          text: ~s(["q#{rem(n, 2)}"])
      }

      id = Table.store(db, row)
      # An undelivered row whose report replaced it is left out of the rows not delivered.
      attempt = if status == "undelivered" and rem(n, 2) == 1, do: ~s(["replaced","b"])

      Store.query(
        db,
        "UPDATE messages SET kind = ?1, status = ?2, created_at = ?3, attempt = ?4 WHERE id = ?5",
        [kind, status, n, attempt, id]
      )
    end

    # Two asks are settled: one by an answer, one by a withdrawal.
    [first, second | open] = for %{kind: "ask"} = m <- Table.rows(db), do: m
    Table.store(db, %{reply("op", "a1", first.uuid) | kind: "answer"})
    Table.store(db, %{reply("op", "a2", second.uuid) | kind: "withdrawn"})
    all = Table.rows(db)

    assert Enum.map(Table.open_asks(db), & &1.id) == Enum.map(open, & &1.id)

    for to <- ["d1", "main", "none"] do
      briefs = Enum.filter(all, &(&1.kind == "brief" and &1.to_agent == to))
      assert Table.brief(db, to) == List.last(briefs)
    end

    waiting = ~w(queued sending unknown undelivered)
    waits = Enum.filter(all, &(&1.status in waiting and &1.attempt != ~s(["replaced","b"])))
    assert Table.not_delivered_rows(db) == waits
    assert Enum.any?(waits, &(&1.status == "undelivered"))

    for since <- [0, 17, 33, 99], text <- [~s(["q0"]), ~s( ["q1"]\n), "none"] do
      found =
        Enum.find(all, fn m ->
          m.from_agent == "d1" and m.to_agent == "main" and m.created_at >= since and
            m.kind in ["msg", "reply", nil] and m.status in ~w(queued sending delivered) and
            m.text == String.trim(text)
        end)

      assert Table.carrier(db, "d1", "main", text, since) == (found && found.id)
    end
  end

  defp plan(db, read) do
    assert [plan] = TestPlan.plans(Store, db, read)
    plan
  end

  defp reply(from, uuid, key),
    do: %{from: from, to: "main", text: "done", uuid: uuid, kind: "reply", reply_to: key}
end
