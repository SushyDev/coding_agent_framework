defmodule CodingAgentFramework.MainsWorkTest do
  @moduledoc "What `Mains.Work` answers for many leases at once, and by how many statements (F-944)."
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Mains.{Starts, Work}
  alias CodingAgentFramework.Sessions.Table, as: Sessions
  alias CodingAgentFramework.Store

  setup do
    path = Path.join(test_dir(), "caf.db")
    {:ok, agents} = Sessions.open(path)
    {:ok, db} = Starts.open(path)
    {:ok, work} = Work.open(path, path, "h")
    %{db: db, agents: agents, work: work}
  end

  defp row(db, name, status) do
    start = %{
      host: "h",
      project: "app",
      name: name,
      account: "work",
      brief_uuid: "u",
      deadline: 0
    }

    %{id: id} = Starts.starting(db, start)
    Starts.update(db, id, status: status)
    "h:#{id}"
  end

  defp agent(db, name, status, move \\ nil) do
    first = [host: "h", name: name, kind: "main", socket: "/none", status: status, move: move]
    Store.insert(db, "agents", first ++ [started_at: 0, updated_at: 0])
  end

  test "each key is answered by its row, its name's latest row, its agent and a move", ctx do
    agent(ctx.agents, "up", "running")
    agent(ctx.agents, "down", "stopped")
    agent(ctx.agents, "moves", "stopped", "draining")

    expected = %{
      row(ctx.db, "up", "started") => :ended,
      row(ctx.db, "up", "started") => :live,
      row(ctx.db, "down", "started") => :ended,
      row(ctx.db, "moves", "started") => :live,
      row(ctx.db, "none", "starting") => :live,
      row(ctx.db, "none", "refused") => :ended,
      "h:99999" => :ended,
      "other:1" => {:unknown, {:not_mine, "other:1"}}
    }

    assert Work.states(ctx.work, Map.keys(expected)) == expected
  end

  # F-1074: what a delegate's pick leaves out while the app keeps the mains' accounts for them.
  test "the mains' accounts: from a start until the end, both in a move, on every host", ctx do
    assert Work.accounts(ctx.work) == []

    for {name, status, more} <- [
          {"rests", "stopped", [account: "a"]},
          {"moves", "running", [account: "b", move: "draining", move_from: "b", move_to: "c"]},
          {"far", "running", [account: "d", host: "other"]},
          {"over", "ended", [account: "x"]},
          {"declared", "declared", [account: "x"]},
          {"delegate", "running", [account: "x", kind: "delegate"]}
        ] do
      first = [host: "h", name: name, kind: "main", socket: "/none", status: status]
      row = Keyword.merge(first ++ [started_at: 0, updated_at: 0], more)
      Store.insert(ctx.agents, "agents", row)
    end

    assert Enum.sort(Work.accounts(ctx.work)) == ~w(a b c d)

    # A start whose lease is not granted yet has its account, and a refused one has none.
    row(ctx.db, "refused", "refused")
    refute "work" in Work.accounts(ctx.work)
    row(ctx.db, "starts", "starting")
    assert "work" in Work.accounts(ctx.work)
  end

  test "30 leases take the statements of one, each by an index", ctx do
    held =
      for n <- 1..30 do
        agent(ctx.agents, "m-#{n}", "running")
        row(ctx.db, "m-#{n}", "started")
      end

    {_, by_one} = calls_of({Store, :query, 4}, fn -> Work.states(ctx.work, [hd(held)]) end)
    {all, by_all} = calls_of({Store, :query, 4}, fn -> Work.states(ctx.work, held) end)
    assert all == Map.new(held, &{&1, :live})
    assert {length(by_one), length(by_all)} == {3, 3}

    for [db, sql, args | _] <- by_all do
      plan = for [_, _, _, step] <- Store.query(db, "EXPLAIN QUERY PLAN " <> sql, args), do: step
      refute Enum.any?(plan, &(&1 =~ "SCAN")), inspect(plan)
    end
  end
end
