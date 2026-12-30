defmodule CodingAgentFramework.MCPCostTest do
  # `cost` (F-487): read-only token costs over a store this test writes, scoped by the caller.
  # The tree is a stand-in, as the `Tracker` would answer it.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Grants, MCP, Store, TurnCosts}

  @tree [
    %{name: "main", kind: "main", project: "app", parent: nil},
    %{name: "lmain", kind: "main", project: "lib", parent: nil},
    %{name: "app-one", kind: "delegate", project: "app", parent: "main"}
  ]

  @rows %{"rows" => true}

  defmodule Tree do
    @moduledoc false
    def agents(tree, _opts), do: {:ok, %{agents: tree}}
  end

  setup do
    dir = test_dir()
    path = Path.join(dir, "caf.db")
    {:ok, db} = Store.open(path, TurnCosts.schema() <> agents())

    for {name, project, session} <- [{"main", "app", "s1"}, {"lmain", "lib", "s2"}] do
      Store.insert(db, "agents",
        host: "ws",
        name: name,
        project: project,
        account: "a",
        session_id: session
      )

      Store.transaction(db, fn ->
        TurnCosts.write(db, "ws", "a", session, %{rows: [row("m-" <> name)], results: []})
      end)
    end

    %{mcp: start(dir, {TurnCosts, path}), dir: dir, db: db, path: path}
  end

  defp agents,
    do:
      "CREATE TABLE IF NOT EXISTS agents (id INTEGER PRIMARY KEY, host TEXT, name TEXT, " <>
        "parent TEXT, project TEXT, account TEXT, session_id TEXT, branch TEXT, worktree TEXT);"

  defp row(id),
    do: %{
      message_id: id,
      at: 1,
      model: "opus",
      input: 1,
      output: 2,
      cache_read: 0,
      cache_write: 0,
      subagent: nil,
      chain: nil,
      cause_kind: "start",
      cause_id: nil,
      tools: [],
      calls: [],
      partial: false
    }

  defp start(dir, costs) do
    grants = Grants.new(fn -> @tree end, operator: "op")

    start_supervised!(
      {MCP,
       dir: Path.join(dir, "mcp-#{System.unique_integer([:positive])}"),
       port: 4791,
       grants: grants,
       acts: :unused,
       mailbox: {__MODULE__, :unused},
       delegates: {__MODULE__, :unused},
       services: {__MODULE__, :unused},
       workstation: "ws",
       tracker: {Tree, @tree},
       stream: {__MODULE__, :unused},
       transcripts: nil,
       place: fn _ -> {:refused, :none} end,
       live: fn _ -> :ok end,
       last_run: fn _ -> nil end,
       tool_timeout: 600_000,
       margin: 60_000,
       efforts: ~w(low high),
       costs: costs},
      id: make_ref()
    )
  end

  defp agents_of({:ok, %{rows: rows}}), do: Enum.map(rows, & &1.agent)

  test "the operator reads every project's turns", ctx do
    assert agents_of(MCP.operate(ctx.mcp, "cost", @rows)) |> Enum.sort() == ["lmain", "main"]

    assert {:ok, %{groups: [_, _]}} =
             MCP.operate(ctx.mcp, "cost", %{"group_by" => ["project"]})
  end

  test "a main reads only its own project's turns, and is refused another's", ctx do
    assert agents_of(MCP.call(ctx.mcp, "main", "cost", @rows)) == ["main"]

    assert agents_of(MCP.call(ctx.mcp, "lmain", "cost", Map.put(@rows, "project", "lib"))) == [
             "lmain"
           ]

    assert MCP.call(ctx.mcp, "main", "cost", %{"project" => "lib"}) ==
             {:refused, :own_project_only}
  end

  test "a delegate is refused", ctx do
    assert MCP.call(ctx.mcp, "app-one", "cost", %{}) == {:refused, :mains_only}
  end

  test "arguments out of shape are refused by their key", ctx do
    assert MCP.operate(ctx.mcp, "cost", %{"price" => 1}) == {:refused, {:bad, "price"}}

    assert MCP.operate(ctx.mcp, "cost", %{"group_by" => ["vendor"]}) ==
             {:refused, {:bad, :group_by}}

    assert MCP.operate(ctx.mcp, "cost", %{"limit" => 5_000}) == {:refused, {:bad, :limit}}

    assert {:ok, %{rows: [_]}} =
             MCP.operate(
               ctx.mcp,
               "cost",
               Map.merge(@rows, %{"agent" => "main", "include" => "delegates"})
             )
  end

  test "with no group_by it answers totals and 20 agents, no rows", ctx do
    for i <- 1..30 do
      name = "unit-#{i}"

      Store.insert(ctx.db, "agents",
        host: "ws",
        name: name,
        parent: "main",
        project: "app",
        account: "a",
        session_id: name
      )

      rows = for j <- 1..5, do: %{row("#{name}-#{j}") | cache_read: i}

      Store.transaction(ctx.db, fn ->
        TurnCosts.write(ctx.db, "ws", "a", name, %{rows: rows, results: []})
      end)
    end

    assert {:ok, %{groups: groups, totals: totals, next: next} = short} =
             MCP.operate(ctx.mcp, "cost", %{})

    refute Map.has_key?(short, :rows)
    assert length(groups) == 20 and totals.turns == 152
    assert hd(groups).key == %{agent: "unit-30"}
    assert {:ok, %{groups: rest}} = MCP.operate(ctx.mcp, "cost", %{"next" => next})
    assert length(rest) == 12

    assert {:ok, %{rows: rows} = long} = MCP.operate(ctx.mcp, "cost", @rows)
    assert length(rows) == 100

    if System.get_env("CAF_F1057_SIZES") do
      size = &byte_size(JSON.encode!(MCP.json({:ok, &1})))
      IO.puts("cost: before #{size.(long)} bytes, now #{size.(short)} bytes")
    end

    for bad <- [%{"rows" => 1}, %{"rows" => true, "group_by" => ["agent"]}] do
      assert MCP.operate(ctx.mcp, "cost", bad) == {:refused, {:bad, :rows}}
    end
  end

  test "with no store it is refused", ctx do
    mcp = start(ctx.dir, nil)
    assert MCP.operate(mcp, "cost", %{}) == {:refused, :no_costs}
  end
end
