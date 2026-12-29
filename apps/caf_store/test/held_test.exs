defmodule CodingAgentFramework.Store.HeldTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Store, TestHost}

  @schema "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a TEXT);"

  setup do
    path = Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")
    {:ok, db} = Store.open(path, @schema)
    on_exit(fn -> Exqlite.Sqlite3.close(db) end)
    %{db: db}
  end

  # The body's sleep is the long work the line measures, not a wait for an event.
  test "a transaction held past its bound logs its ms, split, rows, bytes, caller and part", %{
    db: db
  } do
    name = :"held_#{System.unique_integer([:positive])}"
    Process.register(self(), name)

    log = capture_log(fn -> write_held(db) end)

    # Another file's write may log in the same moment: only this process's line counts.
    [line] = for l <- String.split(log, "\n"), l =~ "held the write lock", l =~ "#{name}", do: l
    [_, ms, body, commit] = Regex.run(~r/lock (\d+) ms \(body (\d+) ms, commit (\d+) ms\)/, line)
    assert String.to_integer(body) >= 150
    assert String.to_integer(ms) == String.to_integer(body) + String.to_integer(commit)
    assert line =~ "2 rows changed, 6 bytes bound"
    assert line =~ "by CodingAgentFramework.Store.HeldTest.write_held/1"
    assert line =~ "in #{inspect(name)}"
  end

  # Not a tail call, so its frame is on the stack when the line is written.
  defp write_held(db) do
    result =
      Store.transaction(
        db,
        fn ->
          Store.insert(db, "t", a: "abcd")
          Store.insert(db, "t", a: "ef")
          Process.sleep(150)
        end,
        long: 100
      )

    result
  end

  # A bound no test reaches, and only this process's lines: capture_log hears other tests too.
  test "a quick transaction and a quick bare write log nothing", %{db: db} do
    log =
      capture_log(fn ->
        Store.transaction(db, fn -> Store.insert(db, "t", a: "x") end, long: 600_000)
        Store.query(db, "DELETE FROM t", [], long: 600_000)
      end)

    refute own(log) =~ "store:"
  end

  # The lines that name this test's process: with no registered name, its part is its pid.
  defp own(log),
    do: log |> String.split("\n") |> Enum.filter(&(&1 =~ inspect(self()))) |> Enum.join("\n")

  test "a bare write is timed on its own, its commit inside", %{db: db} do
    Store.insert(db, "t", a: "x")
    Store.insert(db, "t", a: "y")

    log = capture_log(fn -> Store.query(db, "UPDATE t SET a = ?1", ["zz"], long: 0) end)

    assert log =~ ~r/held the write lock \d+ ms \(one statement, its commit inside\), 2 rows/
    assert log =~ "2 rows changed, 2 bytes bound"
  end

  test "a read is not timed as a write", %{db: db} do
    log = capture_log(fn -> Store.query(db, "SELECT a FROM t", [], long: 0) end)
    refute own(log) =~ "write lock"
  end

  test "a process whose writes held a large share of a window logs their sum", %{db: db} do
    opts = [long: 60_000, every: 0, share: 0]

    log =
      capture_log(fn ->
        Store.transaction(db, fn -> Store.insert(db, "t", a: "x") end, opts)
        Store.transaction(db, fn -> Store.insert(db, "t", a: "y") end, opts)
      end)

    assert log =~ ~r/writes held the write lock \d+ ms of the last \d+ ms \(\d+ %\), 2 writes/
  end

  test "a transaction that raises is rolled back and counts nothing into the next", %{db: db} do
    assert_raise RuntimeError, fn ->
      Store.transaction(db, fn ->
        Store.insert(db, "t", a: "lost")
        raise "no"
      end)
    end

    log = capture_log(fn -> Store.transaction(db, fn -> :none end, long: 0) end)
    assert log =~ "0 rows changed, 0 bytes bound"
  end
end
