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
    more = %{branch: "b", model: "opus", brief_uuid: "u", deadline: 0}
    id = Table.starting(db, Map.merge(%{host: "h", name: name}, more))
    Table.update(db, id, status: status, seat: seat)
    "h:#{id}"
  end

  defp agent(db, name, status) do
    first = [host: "h", name: name, kind: "delegate", socket: "/none", status: status]
    Store.insert(db, "agents", first ++ [started_at: 0, updated_at: 0])
  end

  test "each key is answered by its row, its name's latest row and its agent", ctx do
    for {name, status} <- [{"held", "running"}, {"gone", "ended"}, {"again", "running"}],
        do: agent(ctx.agents, name, status)

    older = row(ctx.db, "again", "finished")

    expected = %{
      older => :ended,
      row(ctx.db, "again", "running") => :live,
      row(ctx.db, "start", "starting") => :live,
      row(ctx.db, "held", "finished") => :live,
      row(ctx.db, "held", "finished", "free") => :ended,
      row(ctx.db, "gone", "failed") => :ended,
      row(ctx.db, "none", "refused") => :ended,
      "h:99999" => :ended,
      "other:1" => {:unknown, {:not_mine, "other:1"}},
      "odd" => {:unknown, {:not_mine, "odd"}}
    }

    # The first of the two `held` rows is not its name's latest, so it has ended.
    first = "h:" <> Integer.to_string(String.to_integer(String.trim_leading(older, "h:")) + 3)
    assert Work.states(ctx.work, Map.keys(expected)) == %{expected | first => :ended}
    assert Work.states(ctx.work, []) == %{}
  end

  test "30 leases take the statements of one, each by an index", ctx do
    held =
      Store.transaction(ctx.db, fn ->
        for n <- 1..1_800 do
          name = "d-#{rem(n, 1_500)}"
          if n <= 1_500, do: agent(ctx.db, name, if(n > 1_400, do: "running", else: "ended"))
          row(ctx.db, name, "finished")
        end
      end)
      |> Enum.slice(1_400, 30)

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
