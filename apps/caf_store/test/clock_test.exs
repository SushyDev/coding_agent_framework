defmodule CodingAgentFramework.Store.ClockTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Store.Clock

  doctest Clock

  @schema "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a TEXT, version INTEGER);"

  defp path, do: Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")

  defp open(path \\ path()) do
    {:ok, db} = Store.open(path, @schema <> Clock.schema())
    :ok = Clock.ensure(db)
    db
  end

  # The file's write lock, from another connection. A connection that closes holds the lock
  # for a moment too (F-327), so the hold waits that out, to a bound.
  defp hold(path) do
    hold = fn ->
      case Store.hold(path) do
        {:ok, _} = ok -> ok
        other -> {:not_yet, other}
      end
    end

    {:ok, held} = TestHost.await(hold, TestHost.scaled(10_000))
    held
  end

  test "with the clock row there, ensure answers while another connection holds the lock" do
    path = path()
    db = open(path)
    put(db, 1, "x")
    held = hold(path)

    try do
      assert Clock.ensure(db) == :ok
      assert Clock.clock(db).version == 1
    after
      Store.let_go(held)
    end
  end

  test "before ensure, the clock and a stamp raise, and the stamp's transaction rolls back" do
    {:ok, db} = Store.open(path(), @schema <> Clock.schema())

    assert_raise ArgumentError, ~r/call ensure\/1 first/, fn -> Clock.clock(db) end

    assert_raise ArgumentError, ~r/call ensure\/1 first/, fn ->
      Store.transaction(db, fn ->
        Store.insert(db, "t", id: 1, a: "x")
        Clock.stamp(db, "t", id: 1)
      end)
    end

    assert Store.query(db, "SELECT id FROM t", []) == []
    assert Clock.ensure(db) == :ok
    assert Clock.clock(db).version == 0
  end

  defp put(db, id, a) do
    Store.transaction(db, fn ->
      Store.upsert(db, "t", id: id, a: a)
      Clock.stamp(db, "t", id: id)
    end)
  end

  defp delete(db, id) do
    Store.transaction(db, fn ->
      Store.query(db, "DELETE FROM t WHERE id = ?1", [id])
      Clock.gone(db, "t", id)
    end)
  end

  defp tombs(db), do: Store.query(db, "SELECT tbl, key, version FROM feed_gone ORDER BY key", [])

  test "a stamp bumps the clock and stamps the row, in the writer's transaction" do
    db = open()
    assert Clock.clock(db).version == 0
    assert put(db, 1, "x") == 1
    assert put(db, 2, "y") == 2
    assert put(db, 1, "z") == 3
    assert Clock.clock(db).version == 3

    assert Store.query(db, "SELECT id, a, version FROM t ORDER BY id", []) == [
             [1, "z", 3],
             [2, "y", 2]
           ]
  end

  test "a rolled-back transaction leaves the clock and the row as they were" do
    db = open()
    put(db, 1, "x")

    assert_raise RuntimeError, fn ->
      Store.transaction(db, fn ->
        Store.update(db, "t", 1, a: "lost")
        Clock.stamp(db, "t", id: 1)
        raise "the writer fails after its stamp"
      end)
    end

    assert Clock.clock(db).version == 1
    assert Store.query(db, "SELECT a, version FROM t", []) == [["x", 1]]
  end

  test "a stamp, a tombstone or a prune outside a transaction raises and bumps nothing" do
    db = open()
    Store.insert(db, "t", id: 1, a: "x")

    assert_raise ArgumentError, ~r/inside the writer's own transaction/, fn ->
      Clock.stamp(db, "t", id: 1)
    end

    assert_raise ArgumentError, ~r/inside/, fn -> Clock.gone(db, "t", 1) end
    assert_raise ArgumentError, ~r/inside/, fn -> Clock.prune(db, "t", 0) end
    assert Clock.clock(db).version == 0
  end

  test "a stamp of a key with no row raises, and its transaction is rolled back" do
    db = open()

    assert_raise ArgumentError, ~r/no row of t has \[id: 9\]/, fn ->
      Store.transaction(db, fn -> Clock.stamp(db, "t", id: 9) end)
    end

    assert Clock.clock(db).version == 0
  end

  test "a delete writes its tombstone at the new version, and a second one moves it" do
    db = open()
    put(db, 1, "x")
    put(db, 2, "y")
    assert delete(db, 1) == 3
    assert tombs(db) == [["t", "1", 3]]
    put(db, 1, "back")
    assert delete(db, 1) == 5
    assert tombs(db) == [["t", "1", 5]]
  end

  test "a prune drops the tombstones at or below it and raises the floor, never lowering it" do
    db = open()
    for id <- 1..3, do: put(db, id, "x")
    for id <- 1..3, do: delete(db, id)
    assert Clock.floor(db, "t") == 0

    Store.transaction(db, fn -> Clock.prune(db, "t", 5) end)
    assert tombs(db) == [["t", "3", 6]]
    assert Clock.floor(db, "t") == 5

    Store.transaction(db, fn -> Clock.prune(db, "t", 2) end)
    assert tombs(db) == [["t", "3", 6]]
    assert Clock.floor(db, "t") == 5
    assert Clock.floor(db, "other") == 0
  end

  test "a prune above the clock raises" do
    db = open()
    put(db, 1, "x")

    assert_raise ArgumentError, ~r/above the clock, 1/, fn ->
      Store.transaction(db, fn -> Clock.prune(db, "t", 2) end)
    end

    assert Clock.floor(db, "t") == 0
  end

  test "a new file gets a new born, and opening the file again keeps its clock" do
    path = path()
    db = open(path)
    put(db, 1, "x")
    %{born: born} = Clock.clock(db)
    assert born =~ ~r/\A[0-9a-f]{32}\z/

    assert Clock.clock(open(path)) == %{version: 1, born: born}
    assert Clock.clock(open()).born != born
  end

  test "a write that changes a fed column stamps the row, and one that changes none bumps nothing" do
    db = open()
    put(db, 1, "x")
    change = &Clock.write(db, "t", [id: 1], [:a], fn -> Store.update(db, "t", 1, &1) end)

    assert change.(a: "y") == :ok
    assert Store.query(db, "SELECT a, version FROM t", []) == [["y", 2]]
    assert change.(a: "y") == :ok
    assert Clock.clock(db).version == 2
    # A write of no row changes nothing either.
    Clock.write(db, "t", [id: 9], [:a], fn -> Store.update(db, "t", 9, a: "z") end)
    assert Clock.clock(db).version == 2
  end

  test "a write joins the writer's open transaction, and its rollback takes the stamp too" do
    db = open()
    put(db, 1, "x")

    assert Store.transaction(db, fn ->
             Clock.write(db, "t", [id: 1], [:a], fn -> Store.update(db, "t", 1, a: "y") end)
             Clock.clock(db).version
           end) == 2

    assert_raise RuntimeError, fn ->
      Store.transaction(db, fn ->
        Clock.write(db, "t", [id: 1], [:a], fn -> Store.update(db, "t", 1, a: "lost") end)
        raise "the act fails after its write"
      end)
    end

    assert Store.query(db, "SELECT a, version FROM t", []) == [["y", 2]]
    assert Clock.clock(db).version == 2
  end

  test "a long write's log names the writer's own function, not the clock's" do
    db = open()
    put(db, 1, "x")
    log = CodingAgentFramework.TestLog.capture_log(fn -> write_named(db) end)

    assert [line] =
             for(l <- String.split(log, "\n"), l =~ "ClockTest.write_named/1", do: l)

    assert line =~ "held the write lock"
    refute line =~ "Store.Clock.write"
  end

  defp write_named(db) do
    write = fn -> Store.update(db, "t", 1, a: "y") end
    Clock.write(db, "t", [id: 1], [:a], write, long: 0)
  end
end
