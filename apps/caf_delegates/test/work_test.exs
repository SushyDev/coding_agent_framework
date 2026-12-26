defmodule CodingAgentFramework.DelegatesWorkTest do
  @moduledoc """
  What `Delegates.Work` answers for many leases at once, and by how many statements (F-944). The
  rows are written straight to the tables, as many as a live instance has.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Delegates.{Table, Work}
  alias CodingAgentFramework.Sessions.Table, as: Sessions
  alias CodingAgentFramework.Store

  setup do
    path = Path.join(test_dir(), "caf.db")
    {:ok, agents} = Sessions.open(path)
    {:ok, db} = Table.open(path)
    {:ok, work} = Work.open(path, path, "h")
    %{db: db, agents: agents, work: work}
  end

  defp row(db, name, status, seat \\ "held") do
    first = [host: "h", name: name, status: status, seat: seat, report: "none", resumes: 0]
    start = [branch: "b", model: "opus", brief_uuid: "u", deadline: 0]
    times = [called_at: 0, created_at: 0, updated_at: 0]
    [[id]] = Store.insert(db, "delegates", first ++ start ++ times, "RETURNING id")
    "h:#{id}"
  end

  defp agent(db, name, status) do
    first = [host: "h", name: name, kind: "delegate", socket: "/none", status: status]
    Store.insert(db, "agents", first ++ [started_at: 0, updated_at: 0])
  end

  test "each key is answered by its row, its name's latest row and its agent", ctx do
    for name <- ["held", "free", "again"], do: agent(ctx.agents, name, "running")
    agent(ctx.agents, "gone", "ended")

    expected = %{
      # A newer start owns the name.
      row(ctx.db, "again", "finished") => :ended,
      row(ctx.db, "again", "running") => :live,
      row(ctx.db, "start", "starting") => :live,
      row(ctx.db, "held", "finished") => :live,
      row(ctx.db, "free", "finished", "free") => :ended,
      row(ctx.db, "gone", "failed") => :ended,
      row(ctx.db, "none", "refused") => :ended,
      "h:99999" => :ended,
      "other:1" => {:unknown, {:not_mine, "other:1"}},
      "odd" => {:unknown, {:not_mine, "odd"}}
    }

    assert Work.states(ctx.work, Map.keys(expected)) == expected
    assert Work.states(ctx.work, []) == %{}
  end

  test "30 leases take the statements of one, each by an index", ctx do
    Store.transaction(ctx.agents, fn ->
      for n <- 1..1_500,
          do: agent(ctx.agents, "d-#{n}", if(n > 1_400, do: "running", else: "ended"))
    end)

    # The first 300 names have a second row.
    rows =
      Store.transaction(ctx.db, fn ->
        for n <- 1..1_800, do: row(ctx.db, "d-#{rem(n - 1, 1_500) + 1}", "finished")
      end)

    held = Enum.slice(rows, 1_400, 30)

    {one, by_one} = calls_of({Store, :query, 4}, fn -> Work.states(ctx.work, [hd(held)]) end)
    {all, by_all} = calls_of({Store, :query, 4}, fn -> Work.states(ctx.work, held) end)
    assert one == %{hd(held) => :live}
    assert all == Map.new(held, &{&1, :live})
    assert {length(by_one), length(by_all)} == {3, 3}

    for [db, sql, args | _] <- by_all do
      plan = for [_, _, _, step] <- Store.query(db, "EXPLAIN QUERY PLAN " <> sql, args), do: step

      assert Enum.any?(plan, &(&1 =~ ~r/^SEARCH \w+ USING .*(rowid=\?|host=\? AND name=\?)/)),
             inspect(plan)

      refute Enum.any?(plan, &(&1 =~ "SCAN")), inspect(plan)
    end
  end
end
