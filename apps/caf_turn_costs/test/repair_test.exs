defmodule CodingAgentFramework.TurnCosts.RepairTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Store, TestHost, TurnCosts}
  alias CodingAgentFramework.TurnCosts.Repair

  doctest Repair

  # Both tables as builds before F-892 made them.
  @before File.read!(Path.join(__DIR__, "fixtures/keyed_by_account.sql"))

  defp old_file(name) do
    path = Path.join(TestHost.test_dir(), name)
    {:ok, db} = Store.open(path, @before)
    {path, db}
  end

  # As `Transcripts` opens it.
  defp open_writer(path) do
    {:ok, db} = Store.open(path, TurnCosts.schema(), finish: &Repair.set_aside/1)
    db
  end

  defp finish(db, opts),
    do: if(Repair.step(db, opts) == :more, do: finish(db, opts), else: :ok)

  defp count(db, table) do
    [[n]] = Store.query(db, "SELECT count(*) FROM #{table}", [])
    n
  end

  defp turn(db, account, message, output, opts \\ []) do
    tools = Keyword.get(opts, :tools, [])

    Store.insert(db, "turn_costs",
      host: "h",
      account: account,
      session_id: "s1",
      message_id: message,
      at: 1_000,
      input: 1,
      output: output,
      cache_read: 0,
      cache_write: 0,
      cause_kind: Keyword.get(opts, :cause, "operator"),
      tools: JSON.encode!(for {_, name, _} <- tools, do: name),
      agent: "app-#{account}",
      partial: Keyword.get(opts, :partial, 0),
      written_at: 1
    )

    for {id, name, bytes} <- tools do
      Store.insert(db, "turn_tools",
        host: "h",
        account: account,
        session_id: "s1",
        message_id: message,
        tool_use_id: id,
        name: name,
        result_bytes: bytes
      )
    end
  end

  # m1 whole under both accounts, m2 cut under the first, m3 of the second only.
  defp moved_session(db) do
    turn(db, "a", "m1", 4, tools: [{"t1", "Read", 5}])
    turn(db, "a", "m2", 2, tools: [{"t2", "Read", nil}])
    turn(db, "b", "m1", 4, tools: [{"t1", "Read", 5}], cause: "unknown", partial: 1)
    turn(db, "b", "m2", 9, tools: [{"t2", "Read", 7}, {"t3", "Bash", 6}], cause: "unknown")
    turn(db, "b", "m3", 5)
  end

  defp turns(path) do
    {:ok, %{rows: rows, partial: partial}} = TurnCosts.read(path, [])

    rows =
      rows
      |> Enum.sort_by(& &1.message_id)
      |> Enum.map(
        &{&1.message_id, &1.account, &1.agent, &1.output, &1.tools, &1.result_bytes,
         &1.cause_kind, &1.partial}
      )

    {rows, partial}
  end

  defp shape(db) do
    Store.query(
      db,
      "SELECT name, sql FROM sqlite_master WHERE name LIKE 'turn_%' ORDER BY name",
      []
    )
  end

  test "a turn stored under two accounts becomes its oldest row, with the furthest usage" do
    {path, db} = old_file("doubled.db")
    moved_session(db)
    db = open_writer(path)
    assert {[], true} = turns(path)

    finish(db, rows: 2)

    assert turns(path) ==
             {[
                {"m1", "a", "app-a", 4, ["Read"], 5, "operator", false},
                {"m2", "a", "app-a", 9, ["Read", "Bash"], 13, "operator", false},
                {"m3", "b", "app-b", 5, [], nil, "operator", false}
              ], false}

    {:ok, fresh} = Store.open(Path.join(TestHost.test_dir(), "fresh.db"), TurnCosts.schema())
    assert shape(db) == shape(fresh)
    assert Repair.step(open_writer(path)) == :done
  end

  defp write(db, account, message, output, opts) do
    calls = Keyword.get(opts, :calls, [])

    row = %{
      message_id: message,
      at: 2_000,
      model: "x",
      input: 1,
      output: output,
      cache_read: 0,
      cache_write: 0,
      subagent: nil,
      chain: nil,
      cause_kind: Keyword.fetch!(opts, :cause),
      cause_id: nil,
      tools: for({_, name} <- calls, do: name),
      calls: calls,
      partial: Keyword.get(opts, :partial, false)
    }

    taken = %{rows: [row], results: Keyword.get(opts, :results, [])}
    Store.transaction(db, fn -> TurnCosts.write(db, "h", account, "s1", taken) end)
  end

  test "a write between two steps finds the old rows of its turns and calls, also over a restart" do
    {path, db} = old_file("between.db")
    moved_session(db)
    db = open_writer(path)

    # m2 and its calls are not copied yet, nor is t1, whose result is read again.
    write(db, "b", "m2", 12,
      calls: [{"t2", "Read"}, {"t3", "Bash"}],
      results: [{"t1", 99}],
      cause: "unknown",
      partial: true
    )

    m2 = {"m2", "a", "app-a", 12, ["Read", "Bash"], 13, "operator", false}
    assert turns(path) == {[m2], true}
    assert {count(db, "turn_costs_before"), count(db, "turn_tools_before")} == {3, 0}

    # One step copies m1 as the first account stored it; its double is still in the old table.
    assert Repair.step(db, rows: 1) == :more
    m1 = {"m1", "a", "app-a", 4, ["Read"], 99, "operator", false}
    assert turns(path) == {[m1, m2], true}

    # The next start goes on from the stored place, and an older cause never comes back.
    db = open_writer(path)
    write(db, "a", "m1", 4, calls: [{"t1", "Read"}], cause: "hook")
    write(db, "b", "m1", 4, calls: [{"t1", "Read"}], cause: "unknown")
    m1 = put_elem(m1, 6, "hook")
    assert turns(path) == {[m1, m2], true}

    finish(db, rows: 1)
    assert turns(path) == {[m1, m2, {"m3", "b", "app-b", 5, [], nil, "operator", false}], false}
  end

  test "a write searches the old tables by their keys" do
    {path, db} = old_file("plan.db")
    moved_session(db)
    db = open_writer(path)

    for {table, id} <- [{"turn_costs", "message_id"}, {"turn_tools", "tool_use_id"}] do
      plan =
        Store.query(
          db,
          "EXPLAIN QUERY PLAN SELECT * FROM #{table}_before WHERE #{Repair.still_old(table)}",
          ["h", ~s(["a","b"]), "s1", ~s(["m1"]), 0]
        )

      assert Enum.any?(plan, fn row ->
               List.last(row) =~
                 "SEARCH #{table}_before USING INDEX sqlite_autoindex_#{table}_before_1 " <>
                   "(host=? AND account=? AND session_id=? AND #{id}=?)"
             end),
             inspect(plan)
    end
  end
end
