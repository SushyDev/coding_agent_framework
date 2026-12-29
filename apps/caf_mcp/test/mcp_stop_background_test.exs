defmodule CodingAgentFramework.MCPStopBackgroundTest do
  # The doors of `stop_background` and `keep_background` (F-888): who may, the arguments, each act's
  # row, and the part's answer passed through. The part is a stand-in that tells the test what it was asked;
  # `CodingAgentFramework.BackgroundsStopTest` covers the stop on real processes.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Acts, Grants, MCP, Operator}

  @subject_keep 9_000

  defmodule StandIn do
    @moduledoc false
    def keep(test, agent, task, by, ask) do
      send(test, {:keep, agent, task, by, ask})
      {:ok, %{kept: task, until: 1_795_266_000_000}}
    end

    def stop(test, agent, task, by, opts) do
      send(test, {:stop, agent, task, by, opts})

      case task do
        "b1" -> {:ok, %{stopped: true, runs: [], spared: []}}
        "m1" -> {:refused, {:no_pid, %{unread: "monitor", works: :task_stop, by: agent}}}
      end
    end
  end

  defp start(more) do
    dir = test_dir()

    tree = fn ->
      [
        %{name: "app-main", project: "app", parent: nil},
        %{name: "app-fix", project: "app", parent: "app-main"}
      ]
    end

    acts =
      start_supervised!(
        {Acts, db: Path.join(dir, "acts.db"), start_id: "t", host: "ws", instance: "k"}
      )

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

    {start_supervised!({MCP, opts ++ more}), acts}
  end

  test "a parent stops its delegate's command, and the operator any agent's, each as an act" do
    {mcp, acts} = start(backgrounds: {StandIn, self()})
    args = %{"agent" => "app-fix", "task" => "b1"}
    stopped = {:ok, %{stopped: true, runs: [], spared: []}}
    assert MCP.call(mcp, "app-main", "stop_background", args) == stopped
    assert_received {:stop, "app-fix", "b1", "app-main", [ask: false]}

    assert {:ok, [%{act: "stop_background", actor: "app-main", outcome: "verified"} = act]} =
             Acts.rows(acts)

    assert act.detail =~ "b1"

    assert {:refused, {:no_pid, %{works: :task_stop}}} =
             Operator.stop_background(mcp, "app-main", "m1", ask: true)

    assert_received {:stop, "app-main", "m1", "op", [ask: true]}
  end

  test "an agent asks for its own command only as one its session's earlier process left" do
    {mcp, acts} = start(backgrounds: {StandIn, self()})

    for agent <- ["app-main", "app-fix"] do
      assert {:ok, _} =
               MCP.call(mcp, agent, "stop_background", %{"agent" => agent, "task" => "b1"})

      assert_received {:stop, ^agent, "b1", ^agent, [ask: false, left: true]}
    end

    assert {:ok, [%{act: "stop_background"}, %{act: "stop_background"}]} = Acts.rows(acts)
  end

  test "an agent keeps its own command and the operator any agent's, each as an act" do
    {mcp, acts} = start(backgrounds: {StandIn, self()})
    args = %{"task" => "b1", "timeout" => @subject_keep, "why" => "a soak"}
    kept = {:ok, %{kept: "b1", until: ~U[2026-11-21 13:00:00.000Z]}}
    assert MCP.call(mcp, "app-fix", "keep_background", args) == kept
    assert_received {:keep, "app-fix", "b1", "app-fix", [timeout: @subject_keep, why: "a soak"]}
    assert Operator.keep_background(mcp, "app-main", "b1", @subject_keep, "a soak") == kept
    assert_received {:keep, "app-main", "b1", "op", [timeout: @subject_keep, why: "a soak"]}

    others = Map.put(args, "agent", "app-fix")
    assert MCP.call(mcp, "app-main", "keep_background", others) == {:refused, :only_own}
    refute_received {:keep, _, _, _, _}

    assert {:ok, rows} = Acts.rows(acts)
    assert ["app-fix", "op"] = rows |> Enum.map(& &1.actor) |> Enum.sort()
    assert Enum.all?(rows, &(&1.act == "keep_background" and &1.detail =~ "a soak"))
  end

  test "no right, a wrong argument and no part are refused, and nothing is asked" do
    {mcp, _acts} = start(backgrounds: {StandIn, self()})

    assert {:refused, _} =
             MCP.call(mcp, "app-fix", "stop_background", %{"agent" => "app-main", "task" => "b1"})

    args = %{"agent" => "app-fix", "task" => "b1", "ask" => "yes"}
    assert MCP.call(mcp, "app-main", "stop_background", args) == {:refused, {:bad, :args}}
    refute_received {:stop, _, _, _, _}
  end

  test "without the part it is refused" do
    {mcp, _acts} = start([])

    assert MCP.call(mcp, "app-main", "stop_background", %{"agent" => "app-fix", "task" => "b1"}) ==
             {:refused, :no_backgrounds}
  end
end
