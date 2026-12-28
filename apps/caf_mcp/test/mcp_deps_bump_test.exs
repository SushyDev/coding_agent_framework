defmodule CodingAgentFramework.MCPDepsBumpTest do
  # The `deps_bump` tool's door (F-698): the worktree it hands the bumper is the caller's own.
  # The bumper is a stand-in that tells the test what it was given;
  # `CodingAgentFramework.DepsBumpTest` covers the bump itself.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP}

  defmodule StandIn do
    @moduledoc false
    def bump(test, caller, project, worktree, package, version) do
      send(test, {:bump, caller, project, worktree, package, version})
      {:ok, %{package: package, from: "1.0.0", to: "1.0.1", audit: %{}}}
    end
  end

  defp start(bump) do
    tree = fn ->
      [
        %{name: "app-main", project: "app", parent: nil},
        %{name: "app-fix", project: "app", parent: "app-main"}
      ]
    end

    place = fn
      "app-fix" -> {:ok, %{project: "app", name: "app-fix", worktree: "/w/app-fix"}}
      _ -> {:refused, :no_worktree}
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
      place: place,
      live: fn _ -> :ok end,
      last_run: fn _ -> nil end,
      tool_timeout: 600_000,
      margin: 60_000,
      efforts: ~w(low high)
    ]

    start_supervised!(Supervisor.child_spec({MCP, opts ++ bump}, id: make_ref()))
  end

  test "an agent bumps a package in its own worktree, named by the package alone" do
    mcp = start(deps_bump: {StandIn, self()})
    assert Enum.any?(MCP.tools(mcp, "app-fix"), &(&1.name == "deps_bump"))

    # A worktree in the arguments names nothing: the worktree is the caller's.
    args = %{"package" => "jason", "worktree" => "/elsewhere"}
    assert {:ok, %{package: "jason", to: "1.0.1"}} = MCP.call(mcp, "app-fix", "deps_bump", args)
    assert_received {:bump, "app-fix", "app", "/w/app-fix", "jason", nil}

    args = %{"package" => "jason", "version" => "1.0.1"}
    assert {:ok, _} = MCP.call(mcp, "app-fix", "deps_bump", args)
    assert_received {:bump, "app-fix", "app", "/w/app-fix", "jason", "1.0.1"}
  end

  test "a caller with no worktree, or a tree with no bumper, is refused" do
    mcp = start(deps_bump: {StandIn, self()})
    args = %{"package" => "jason"}
    assert MCP.call(mcp, "app-main", "deps_bump", args) == {:refused, :no_worktree}
    refute_received {:bump, _, _, _, _, _}

    mcp = start([])
    assert MCP.call(mcp, "app-fix", "deps_bump", args) == {:refused, :no_deps_bump}
  end
end
