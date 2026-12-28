defmodule CodingAgentFramework.MCPMergeTest do
  # The `merge` tool's door (F-481): who sees it and calls it, and the project it hands the
  # merger. The merger is a stand-in that tells the test what it was given;
  # `CodingAgentFramework.MergeTest` covers the merge itself.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP}

  defmodule StandIn do
    @moduledoc false
    def merge(test, caller, project, pr) do
      send(test, {:merge, caller, project, pr})
      {:ok, %{sha: "m-#{pr}", pr: pr}}
    end
  end

  defp start(merge) do
    tree = fn ->
      [
        %{name: "app-main", project: "app", parent: nil},
        %{name: "app-fix", project: "app", parent: "app-main"}
      ]
    end

    opts = [
      dir: test_dir(),
      port: 4791,
      grants: Grants.new(tree, operator: "op"),
      acts: :unused,
      mailbox: {StandIn, self()},
      delegates: {StandIn, self()},
      services: {StandIn, self()},
      workstation: "ws",
      tracker: {StandIn, self()},
      stream: {StandIn, self()},
      transcripts: nil,
      place: fn _ -> {:refused, :no_worktree} end,
      live: fn _ -> :ok end,
      last_run: fn _ -> nil end,
      tool_timeout: 600_000,
      margin: 60_000,
      efforts: ~w(low high)
    ]

    start_supervised!({MCP, opts ++ merge})
  end

  defp listed?(mcp, agent), do: Enum.any?(MCP.tools(mcp, agent), &(&1.name == "merge"))

  test "a main session merges its own project's pull request, named by number alone" do
    mcp = start(merge: {StandIn, self()})
    assert listed?(mcp, "app-main")

    # A repository in the arguments names nothing: the project is the caller's.
    args = %{"pr" => 12, "repo" => "other/elsewhere"}
    assert MCP.call(mcp, "app-main", "merge", args) == {:ok, %{sha: "m-12", pr: 12}}
    assert_received {:merge, "app-main", "app", 12}
  end

  # F-710: the app's wake-up of the services that follow the trunk, after a merge that landed.
  test "a merge that lands calls the app's `merged` with the project; a refused one does not" do
    test = self()
    mcp = start(merge: {StandIn, self()}, merged: &send(test, {:merged, &1}))
    assert {:ok, _} = MCP.call(mcp, "app-main", "merge", %{"pr" => 12})
    assert_received {:merged, "app"}
    assert MCP.call(mcp, "app-fix", "merge", %{"pr" => 12}) == {:refused, :not_main}
    refute_received {:merged, _}
  end

  test "a delegate and the operator neither see nor call it" do
    mcp = start(merge: {StandIn, self()})
    refute listed?(mcp, "app-fix")
    refute listed?(mcp, "op")
    assert MCP.call(mcp, "app-fix", "merge", %{"pr" => 12}) == {:refused, :not_main}
    assert MCP.operate(mcp, "merge", %{"pr" => 12}) == {:refused, :not_main}
    refute_received {:merge, _, _, _}
  end

  test "without a merger every merge is refused, and a bad number is refused" do
    mcp = start([])
    assert MCP.call(mcp, "app-main", "merge", %{"pr" => 12}) == {:refused, :no_merge_check}
    assert MCP.call(mcp, "app-main", "merge", %{"pr" => "12"}) == {:refused, {:bad, :args}}
  end
end
