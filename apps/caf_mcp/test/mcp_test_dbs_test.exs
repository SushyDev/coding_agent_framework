defmodule CodingAgentFramework.MCPTestDbsTest do
  # The `test_db_reset` tool's door (F-699): the caller it hands the reset, its arguments, and
  # the act it records. The reset is a stand-in that tells the test what it was given;
  # `CodingAgentFramework.TestDbsTest` covers the reset itself on a real PostgreSQL server.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Acts, Grants, MCP}

  defmodule StandIn do
    @moduledoc false
    def reset(test, caller, target) do
      send(test, {:reset, caller, target})

      case target do
        "caf_0a1b2c3d_ab0000000_" <> _ ->
          {:ok, %{prefix: "caf_0a1b2c3d_ab0000000_", reset: [target]}}

        :all_own ->
          {:ok, %{prefix: "caf_0a1b2c3d_ab0000000_", reset: []}}

        other ->
          {:refused, {:not_own, other}}
      end
    end
  end

  defp start(test_dbs) do
    dir = test_dir()
    tree = fn -> [%{name: "app-main", project: "app", parent: nil}] end

    {:ok, acts} =
      Acts.start_link(db: Path.join(dir, "acts.db"), start_id: "s1", host: "ws", instance: "a")

    opts = [
      dir: dir,
      port: 4791,
      grants: Grants.new(tree, operator: "op"),
      acts: acts,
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

    {start_supervised!(Supervisor.child_spec({MCP, opts ++ test_dbs}, id: make_ref())), acts}
  end

  test "the reset is the caller's, and its act names the caller and what was reset" do
    {mcp, acts} = start(test_dbs: {StandIn, self()})
    name = "caf_0a1b2c3d_ab0000000_app_test"

    assert MCP.call(mcp, "app-main", "test_db_reset", %{"name" => name}) ==
             {:ok, %{prefix: "caf_0a1b2c3d_ab0000000_", reset: [name]}}

    assert_received {:reset, "app-main", ^name}
    assert {:ok, [row]} = Acts.rows(acts)
    assert %{actor: "app-main", target: "app-main", act: "test_db_reset"} = row
    assert row.outcome == "verified"
    assert row.answer =~ name
  end

  test "another's name is refused, and the refusal is recorded" do
    {mcp, acts} = start(test_dbs: {StandIn, self()})

    assert MCP.call(mcp, "app-main", "test_db_reset", %{"name" => "postgres"}) ==
             {:refused, {:not_own, "postgres"}}

    assert {:ok, [%{outcome: "failed"}]} = Acts.rows(acts)
  end

  test "exactly one of name and all_own, and nothing without the part" do
    {mcp, _acts} = start(test_dbs: {StandIn, self()})
    assert {:ok, %{reset: []}} = MCP.call(mcp, "app-main", "test_db_reset", %{"all_own" => true})
    assert_received {:reset, "app-main", :all_own}

    for args <- [%{}, %{"all_own" => false}, %{"name" => "x", "all_own" => true}, %{"name" => 1}] do
      assert MCP.call(mcp, "app-main", "test_db_reset", args) == {:refused, {:bad, :args}}
    end

    {bare, _acts} = start([])

    assert MCP.call(bare, "app-main", "test_db_reset", %{"all_own" => true}) ==
             {:refused, :no_test_dbs}
  end
end
