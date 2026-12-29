defmodule CodingAgentFramework.MCPLeasesTest do
  # The `leases` tool's door (F-729): who reads what, its arguments, and its bound. The view is a
  # stand-in that tells the test what it was given; `CodingAgentFramework.SchedulerViewTest`
  # covers the view itself on a real `Scheduler`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP}

  @subject_step 5_000

  defmodule StandIn do
    @moduledoc false
    def view(test, opts) do
      send(test, {:view, opts})
      {:ok, %{hosts: [], leases: [], waiting: [], left: %{leases: 0, waiting: 0}}}
    end
  end

  defp start(scheduler) do
    tree = fn ->
      [%{name: "app-main", project: "app", parent: nil}, %{name: "app-fix", parent: "app-main"}]
    end

    dir = Path.join(test_dir(), "mcp-#{System.unique_integer([:positive])}")

    opts =
      [dir: dir, port: 4795, grants: Grants.new(tree, operator: "op"), acts: :unused] ++
        Enum.map(~w(mailbox delegates services tracker stream)a, &{&1, {StandIn, self()}}) ++
        [
          workstation: "ws",
          transcripts: nil,
          live: fn _ -> :ok end,
          last_run: fn _ -> nil end,
          place: fn _ -> {:refused, :no_worktree} end
        ] ++
        [tool_timeout: 600_000, margin: 60_000, efforts: ~w(low high)] ++ scheduler

    start_supervised!(Supervisor.child_spec({MCP, opts}, id: make_ref()))
  end

  test "a main and the operator read the whole view; a delegate its own runs" do
    mcp = start(scheduler: {StandIn, self()})
    whole = [owner: nil, timeout: @subject_step, host: nil, class: nil, limit: 25]

    assert {:ok, %{leases: []}} = MCP.call(mcp, "app-main", "leases", %{})
    assert_received {:view, ^whole}
    assert {:ok, _} = MCP.operate(mcp, "leases", %{"class" => "heavy", "limit" => 100})

    assert_received {:view,
                     [owner: nil, timeout: @subject_step, host: nil, class: :heavy, limit: 100]}

    assert {:ok, _} = MCP.call(mcp, "app-fix", "leases", %{"host" => "host_a"})

    assert_received {:view,
                     [
                       owner: "app-fix",
                       timeout: @subject_step,
                       host: "host_a",
                       class: nil,
                       limit: 25
                     ]}

    assert "leases" in Enum.map(MCP.tools(mcp, "app-fix"), & &1.name)
  end

  test "bad arguments, an agent the tree does not hold, and no Scheduler are refused" do
    mcp = start(scheduler: {StandIn, self()})

    for args <- [%{"class" => "bulk"}, %{"limit" => 0}, %{"limit" => 101}, %{"host" => ""}] do
      assert MCP.call(mcp, "app-main", "leases", args) == {:refused, {:bad, :args}}
    end

    assert {:refused, {:unknown_agent, "stranger"}} = MCP.call(mcp, "stranger", "leases", %{})
    refute_received {:view, _}
    assert MCP.call(start([]), "app-main", "leases", %{}) == {:refused, :no_scheduler}
  end
end
