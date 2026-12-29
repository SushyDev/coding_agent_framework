defmodule CodingAgentFramework.ConvertMarkTest do
  @moduledoc """
  F-917: a file remembers that a table is converted, so an open reads no row of it again, and no
  stale value stays behind that mark (`model/tla/ConvertMark.tla`). Each test makes its own file.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Store, TestHost}

  @schema "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a TEXT, b TEXT);"

  defp open do
    path = Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")
    {:ok, db} = Store.open(path, @schema)
    db
  end

  defp a(db), do: Enum.map(Store.query(db, "SELECT a FROM t ORDER BY id", []), &hd/1)
  defp state(db), do: Store.query(db, "SELECT state FROM converted WHERE tbl = 't'", [])

  # A stale value written past the triggers, with the mark put back by hand: a scan would convert
  # it, so while it stays, no open read the table's rows.
  defp plant_behind_mark(db, value) do
    Store.insert(db, "t", a: value)
    Store.query(db, "INSERT OR REPLACE INTO converted (tbl, state) VALUES ('t', 'mark')", [])
  end

  test "the first open converts and marks; the next reads no row of the table" do
    db = open()
    Store.insert(db, "t", a: ":old")
    assert Store.convert(db, "t", [:a]) == 1
    assert state(db) == [["mark"]]

    plant_behind_mark(db, ":planted")
    assert Store.convert(db, "t", [:a]) == 0
    assert a(db) == ["old", ":planted"]
  end

  test "a stale write after the mark takes it away, and the next open converts it" do
    db = open()
    assert Store.convert(db, "t", [:a]) == 0
    assert state(db) == [["mark"]]

    Store.insert(db, "t", a: "{:exit, 3}")
    assert state(db) == []
    assert Store.convert(db, "t", [:a]) == 1
    assert a(db) == [~s(["exit",3])]
    assert state(db) == [["mark"]]
  end

  test "an update of a stale value takes the mark away too; JSON and plain text keep it" do
    db = open()
    Store.insert(db, "t", a: "plain", b: "x")
    Store.convert(db, "t", [:a, :b])
    Store.update(db, "t", 1, a: {:ok, 1}, b: "[not json")
    assert state(db) == []
    Store.convert(db, "t", [:a, :b])

    Store.insert(db, "t", a: ~s({"a":1}), b: "plain")
    Store.query(db, "UPDATE t SET b = ':x'", [])
    assert state(db) == []
    Store.convert(db, "t", [:a, :b])
    Store.query(db, "UPDATE t SET a = '[1]', b = 'still plain'", [])
    assert state(db) == [["mark"]]
  end

  test "a trigger missing or made by another build's rule means no mark" do
    db = open()
    Store.convert(db, "t", [:a])

    Store.query(db, "DROP TRIGGER converted_t_insert", [])
    plant_behind_mark(db, ":planted")
    assert Store.convert(db, "t", [:a]) == 1

    # Another build's rule: the same names, another text.
    Store.query(db, "DROP TRIGGER converted_t_update", [])

    Store.query(
      db,
      "CREATE TRIGGER converted_t_update AFTER UPDATE OF a ON t BEGIN SELECT 1; END",
      []
    )

    plant_behind_mark(db, ":again")
    assert Store.convert(db, "t", [:a]) == 1

    # More columns than the triggers watch.
    plant_behind_mark(db, "plain")
    Store.query(db, "UPDATE t SET b = ':b'", [])
    assert Store.convert(db, "t", [:a, :b]) == 3
    assert {a(db), state(db)} == {["planted", "again", "plain"], [["mark"]]}
  end

  # F-319 stays: an up-to-date file's open never waits for a lock another connection holds. The
  # claim is tried once; given up, the table stays unmarked and the line names it.
  test "with the write lock held, an up-to-date file stays unmarked, said once; the next marks" do
    path = Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")
    {:ok, db} = Store.open(path, @schema)
    Store.insert(db, "t", a: "plain")
    {:ok, held} = Store.hold(path)

    log =
      try do
        capture_log(fn -> assert Store.convert(db, "t", [:a]) == 0 end)
      after
        Store.let_go(held)
      end

    assert log =~ "store: table t stays unmarked as converted: another connection held"
    assert log =~ ~r"so the next open scans it again, which cost \d+ ms now"
    no_table = "SELECT name FROM sqlite_master WHERE name = 'converted'"
    assert Store.query(db, no_table, []) == []

    assert Store.convert(db, "t", [:a]) == 0
    assert state(db) == [["mark"]]
  end

  # A value to convert: the claim waits for the lock, as any write does, and is refused busy at
  # the open's bound, as before (reader_test.exs covers the refusal).
  test "a value to convert claims under the lock and converts" do
    db = open()
    Store.insert(db, "t", a: ":old")
    assert Store.convert(db, "t", [:a]) == 1
    assert state(db) == [["mark"]]
  end

  test "a rewrite keeps a value written between the scan's read and its write" do
    db = open()
    Store.insert(db, "t", a: ":old")
    Store.update(db, "t", 1, a: :newer)
    assert Store.rewrite(db, "t", :a, 1, ":old", "old") == 0
    assert a(db) == ["newer"]
    assert Store.rewrite(db, "t", :a, 1, "newer", "x") == 1
  end

  test "a claim checks again: an open that lost the race scans nothing" do
    db = open()
    Store.insert(db, "t", a: ":old")
    {:claimed, token} = Store.claim(db, "t", [:a])
    assert state(db) == [[token]]

    # Another open's claim takes over the row; the first one's finish no longer marks.
    {:claimed, other} = Store.claim(db, "t", [:a])
    assert other != token
    Store.query(db, "UPDATE converted SET state = 'mark' WHERE state = ?1", [token])
    assert state(db) == [[other]]

    # Once marked, a claim finds the mark and stops.
    Store.query(db, "UPDATE converted SET state = 'mark'", [])
    assert Store.claim(db, "t", [:a]) == :marked
  end

  test "a stale write while an open converts leaves no mark" do
    db = open()
    Store.insert(db, "t", a: ":old")
    {:claimed, token} = Store.claim(db, "t", [:a])
    Store.insert(db, "t", a: ":between")
    Store.query(db, "UPDATE converted SET state = 'mark' WHERE tbl = 't' AND state = ?1", [token])
    assert state(db) == []
    assert Store.convert(db, "t", [:a]) == 2
  end

  # Point 3 of the review: whatever `from_inspect/1` would change, the trigger's condition sees,
  # or a stale value could stay behind the mark.
  property "the trigger's condition holds for every value from_inspect/1 changes" do
    db = open()
    sql = "SELECT substr(?1, 1, 1) IN (':', '{', '[', '%', '\"') AND NOT json_valid(?1)"

    check all text <- texts(), max_runs: 1_000 do
      if Store.from_inspect(text) != text do
        assert Store.query(db, sql, [text]) == [[1]],
               "missed: #{inspect(text, binaries: :as_binaries)}"
      end
    end
  end

  defp text_or_nil(term) do
    Store.text(term)
  rescue
    ErlangError -> nil
  end

  defp texts do
    deep = fn n -> String.duplicate("[", n) <> String.duplicate("]", n) end

    one_of([
      map(resize(term(), 24), &inspect/1),
      # `text/1` raises on a term holding bytes that are not UTF-8 (the note's new-3).
      map(resize(term(), 24), &text_or_nil/1) |> filter(&is_binary/1),
      map(resize(term(), 24), &(" " <> inspect(&1))),
      map(string(:printable), &inspect/1),
      map(binary(), &inspect/1),
      map(binary(), &("\"" <> &1 <> "\"")),
      map(binary(), &(":" <> &1)),
      map(binary(), &("{" <> &1 <> "}")),
      map(string(:printable), &("\"" <> &1 <> <<0>> <> "\"")),
      map(integer(990..1_010), deep),
      map(integer(990..1_010), &("{:a, " <> deep.(&1) <> "}")),
      member_of([~s("\\u0000"), ~s("a\\0b"), <<?", 0xFF, ?">>, ~s([1,]), ~s({"a":1,}), "[NaN]"])
    ])
  end
end
