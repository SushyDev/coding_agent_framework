defmodule CodingAgentFramework.ActsPlanTest do
  # Which index a filter of `Acts.rows/3` reads by (F-900), and that it answers what a walk of
  # every row does.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Acts.Table
  alias CodingAgentFramework.Store

  setup do
    {:ok, db} = Table.open(Path.join(test_dir(), "acts.db"))
    {:ok, db: db}
  end

  defp plan(db, filter) do
    {where, args} = Table.where(filter)
    sql = "EXPLAIN QUERY PLAN SELECT * FROM acts WHERE #{where} ORDER BY id"
    Enum.map_join(Store.query(db, sql, args), "\n", &List.last/1)
  end

  test "a filter by act of the open rows never walks the table", %{db: db} do
    for filter <- [
          [act: ~w(move refresh), status: "acted"],
          [act: "resume", status: "acted"],
          [status: "acted", act: "reopen"],
          [act: "end", status: ~w(acted claimed), since: 5]
        ] do
      assert plan(db, filter) =~ "SEARCH acts USING INDEX acts_unsettled (act=?)", inspect(filter)
    end
  end

  # The index on the open rows must not take these from the one that finds fewer rows.
  test "a target, a state, or an actor with a status is still read by its own index", %{db: db} do
    for {filter, index} <- [
          {[target: "a", act: "move"], "acts_state"},
          {[act: "interrupt", target: "a"], "acts_state"},
          {[target: "a", act: "move", status: ~w(settled interrupted)], "acts_state"},
          {[target: "a", act: "move", status: "acted"], "acts_state"},
          {[actor: "sam", act: "end", status: "acted"], "acts_open"},
          {[actor: "sam", act: "end"], "acts_actor"}
        ] do
      assert plan(db, filter) =~ "SEARCH acts USING INDEX #{index} ", inspect(filter)
    end
  end

  test "each filter answers what a walk of every row does, a NULL column too", %{db: db} do
    # A state is one per target, so each row has its own, or none.
    for {n, act, status, actor} <-
          for(
            a <- ~w(move resume),
            s <- ~w(claimed acted settled),
            w <- ~w(sam kim),
            do: {a, s, w}
          )
          |> Enum.with_index(fn {a, s, w}, n -> {n, a, s, w} end) do
      Store.insert(db, "acts",
        actor: actor,
        target: "t#{rem(n, 2)}",
        state: if(rem(n, 3) > 0, do: "s#{n}"),
        act: act,
        start_id: "s",
        status: status,
        claimed_at: n,
        acted_at: if(status != "claimed", do: n + 3)
      )
    end

    all = Table.select(db, "1 = 1", [])
    assert length(all) == 12

    for filter <- [
          [act: "resume", status: "acted"],
          [act: ~w(move resume), status: ~w(acted settled)],
          [act: ~w(move resume), status: ~w(claimed acted), since: 6],
          [act: "move", status: []],
          [act: "move", status: nil],
          [act: ["move", "none"]],
          [act: []],
          [target: "t1", act: "move"],
          [actor: "sam", act: "move", status: "claimed"],
          [state: nil, act: "move"],
          [act: "move", since: 5],
          [act: "resume", acted_at: nil]
        ] do
      {where, args} = Table.where(filter)

      holds? = fn row ->
        Enum.all?(filter, fn
          {:since, at} -> row.claimed_at >= at or (row.acted_at || 0) >= at
          {k, nil} -> row[k] == nil
          {k, v} -> row[k] in List.wrap(v)
        end)
      end

      assert Table.select(db, where, args) == Enum.filter(all, holds?), inspect(filter)
    end
  end
end
