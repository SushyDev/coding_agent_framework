defmodule CodingAgentFramework.Mailbox.TableTest do
  @moduledoc "`Mailbox.Table`: one answer per row, one row per uuid, a file F-77 made, and the reset of F-518's old names."
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.{Store, TestHost}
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

  # The read runs in a task that this process traces: a process gets no trace of itself.
  defp plan(db, read) do
    reader = Task.async(fn -> receive(do: (:read -> read.())) end)
    pid = reader.pid
    :erlang.trace_pattern({Store, :query, 3}, true, [:local])
    :erlang.trace(pid, true, [:call])
    send(pid, :read)
    Task.await(reader)
    :erlang.trace_pattern({Store, :query, 3}, false, [:local])

    # Trace messages arrive on their own time: every one sent is in once this answer is.
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, 5_000
    assert_received {:trace, ^pid, :call, {Store, :query, [_, sql, args]}}

    db
    |> Store.query("EXPLAIN QUERY PLAN " <> sql, args)
    |> Enum.map_join("\n", &List.last/1)
  end

  defp reply(from, uuid, key),
    do: %{from: from, to: "main", text: "done", uuid: uuid, kind: "reply", reply_to: key}
end
