defmodule CodingAgentFramework.ActsPromptRowsTest do
  # The rows that answered a prompt or ended its grant are read by the prompt's id (F-785): the
  # index is used, and nothing in a row's `detail` keeps the table from being opened or read.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Acts.Table
  alias CodingAgentFramework.Store

  @indexes %{answer: "acts_answer", grant_end: "acts_grant_end"}

  setup do
    path = Path.join(test_dir(), "acts.db")
    {:ok, db} = Table.open(path)
    {:ok, path: path, db: db}
  end

  defp insert(db, act, target, detail) do
    sql = """
    INSERT INTO acts (actor, target, act, start_id, status, detail, claimed_at)
    VALUES ('sam', ?1, ?2, 's1', 'claimed', ?3, 1) RETURNING id
    """

    [[id]] = Store.query(db, sql, [target, act, detail])
    id
  end

  test "each act's rows are found by its own index", %{db: db} do
    for {act, index} <- @indexes do
      sql = "SELECT * FROM acts WHERE #{Table.prompt_where(act, 2)} ORDER BY id"
      plan = Enum.map(Store.query(db, "EXPLAIN QUERY PLAN " <> sql, ["a", "b"]), &List.last/1)
      assert Enum.any?(plan, &(&1 =~ "SEARCH acts USING INDEX #{index} ")), inspect(plan)
      refute Enum.any?(plan, &(&1 =~ "SCAN")), inspect(plan)
    end
  end

  test "only the asked act's rows of the asked prompts, oldest first", %{db: db} do
    first = insert(db, "answer", "alpha", ~s({"prompt":"ask:1"}))
    insert(db, "answer", "alpha", ~s({"prompt":"ask:3"}))
    ended = insert(db, "grant_end", "alpha", ~s({"prompt":"ask:1"}))
    second = insert(db, "answer", "beta", ~s({"prompt":"ask:2"}))
    again = insert(db, "answer", "alpha", ~s({"prompt":"ask:1"}))

    ids = &for(row <- Table.prompt_rows(db, &1, &2), do: row.id)
    assert ids.(:answer, ["ask:2", "ask:1"]) == [first, second, again]
    assert ids.(:grant_end, ["ask:1", "ask:2"]) == [ended]
    assert ids.(:answer, []) == []
  end

  test "a file from before the indexes gains them, whatever its rows' details hold", ctx do
    for index <- Map.values(@indexes), do: Store.query(ctx.db, "DROP INDEX #{index}", [])
    for detail <- [nil, "a pane", "[1]", "{}"], do: insert(ctx.db, "answer", "alpha", detail)
    id = insert(ctx.db, "answer", "alpha", ~s({"prompt":"ask:1"}))

    assert {:ok, db} = Table.open(ctx.path)
    assert [%{id: ^id}] = Table.prompt_rows(db, :answer, ["ask:1"])
    insert(db, "answer", "alpha", "another pane")
  end
end
