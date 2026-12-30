defmodule CodingAgentFramework.Usage.HistoryTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Usage.{History, Table}

  @hour 3_600_000

  setup do
    path = Path.join(TestHost.test_dir(), "usage.db")
    {:ok, db} = Table.open(path)
    %{path: path, db: db}
  end

  defp put(account, fields) do
    reading = %{used: 10.0, resets_at: 900, five_used: 20.0, five_resets_at: 800}
    base = Map.new(Table.data_columns(), &{&1, nil})
    {:put, account, base |> Map.merge(reading) |> Map.merge(Map.new(fields))}
  end

  defp write(db, fields, at), do: {:ok, _} = Table.write(db, [put("a", fields)], at)

  defp rows(path, query \\ []) do
    {:ok, %{rows: rows}} = History.read(path, query)
    rows
  end

  test "a row is written only for a change that matters", %{db: db, path: path} do
    write(db, [seen_at: 1, source: "stream"], 1)
    write(db, [seen_at: 2, source: "stream"], 2)
    write(db, [seen_at: 3, source: "stream", used: 10.9, five_used: 24.9], 3)
    assert [%{account: "a", at: 1, used: 10.0, seen_at: 1}] = rows(path)

    # Small steps add up against the last row, not the last reading.
    write(db, [source: "stream", used: 11.0], 4)
    write(db, [source: "stream", used: 11.0, five_used: 25.0], 5)
    write(db, [source: "stream", used: 11.0, five_used: 25.0, resets_at: 90_000], 6)
    last = [source: "stream", used: 11.0, five_used: 25.0, resets_at: 90_000]
    write(db, last ++ [limited_until: 950, limit_window: "seven_day"], 7)

    assert Enum.map(rows(path), & &1.at) == [1, 4, 5, 6, 7]
  end

  test "a change of source alone writes at most one row an hour", %{db: db, path: path} do
    write(db, [source: "stream"], 0)
    write(db, [source: "statusline"], 1)
    write(db, [source: "stream"], 2)
    write(db, [source: "statusline"], @hour)
    assert Enum.map(rows(path), &{&1.at, &1.source}) == [{0, "stream"}, {@hour, "statusline"}]
  end

  test "rounded resets write no row, and drift does not hide a new window",
       %{db: db, path: path} do
    write(db, [source: "stream"], 1)
    write(db, [source: "statusline", resets_at: 901, five_resets_at: 801], 2)
    write(db, [source: "stream"], 3)
    for at <- 4..6, do: write(db, [source: "stream", resets_at: 900 + (at - 3) * 200], at)
    assert Enum.map(rows(path), & &1.at) == [1]

    write(db, [source: "stream", resets_at: 1501], 7)
    write(db, [source: "stream", resets_at: 1501, five_resets_at: 18_800], 8)
    assert Enum.map(rows(path), & &1.at) == [1, 7, 8]
  end

  test "reads by time and account, a page at a time", %{db: db, path: path} do
    for at <- 1..3,
        do: {:ok, _} = Table.write(db, [put("a", used: at * 1.0), put("b", used: at * 1.0)], at)

    assert [%{at: 2}] = rows(path, account: "b", from: 2, until: 3)

    assert {:ok, %{rows: [_, _, _, _] = first, next: next}} = History.read(path, limit: 4)
    assert {:ok, %{rows: [_, _] = rest, next: nil}} = History.read(path, limit: 4, next: next)
    assert Enum.map(first ++ rest, & &1.at) == [1, 1, 2, 2, 3, 3]

    assert History.read(path, next: "x") == {:refused, {:bad, :next}}
    assert History.read(path, limit: 0) == {:refused, {:bad, :limit}}
  end

  test "a file made before the history opens and gains it" do
    path = Path.join(TestHost.test_dir(), "old.db")

    old =
      Table.meta().schema |> String.split("CREATE TABLE IF NOT EXISTS usage_history") |> hd()

    {:ok, _before} = Store.open(path, old)
    assert History.read(path, []) == {:ok, %{rows: [], next: nil}}

    {:ok, db} = Table.open(path)
    write(db, [], 1)
    assert [%{account: "a"}] = rows(path)
  end
end
