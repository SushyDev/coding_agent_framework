defmodule CodingAgentFramework.PromptsPlanTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Acts, Prompts, Store, TestHost}

  # F-900: the sweep of answers past their `until`, and its timer, walked every act.
  test "the answers still claimed are read by an index on the open acts" do
    {:ok, db} = Acts.Table.open(Path.join(TestHost.test_dir(), "acts.db"))

    for select <- ["id", "min(json_extract(detail, '$.until'))"] do
      sql = "EXPLAIN QUERY PLAN SELECT #{select} FROM acts WHERE #{Prompts.claimed_where()}"
      assert [[_, _, _, plan]] = Store.query(db, sql, [])
      assert plan =~ "SEARCH acts USING INDEX acts_unsettled (act=?)"
    end
  end
end
