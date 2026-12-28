defmodule CodingAgentFramework.MCPKillOwnTest do
  # The `kill_own` tool's door (F-697): its arguments, its act's row, and the checker's answers
  # passed through. The checker is a stand-in that tells the test what it was given;
  # `CodingAgentFramework.OwnTest` covers the proof and the signal on real processes.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Acts, Grants, MCP}

  defmodule StandIn do
    @moduledoc false
    def prove(test, caller, {:pid, 7}) do
      send(test, {:prove, caller, {:pid, 7}})
      {:ok, %{pid: 7, start: 99, cgroup: "/fix.scope", args: ["sleep", "60"], cwd: "/w"}}
    end

    def prove(test, caller, target) do
      send(test, {:prove, caller, target})
      {:refused, :not_own}
    end

    def signal(test, proof, signal) do
      send(test, {:signal, proof.pid, signal})
      {:ok, %{pid: proof.pid, signal: signal, sent: true, gone: true}}
    end
  end

  defp start(own) do
    dir = test_dir()
    tree = fn -> [%{name: "app-main", project: "app", parent: nil}] end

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

    {start_supervised!({MCP, opts ++ own}), acts}
  end

  test "a proved pid is signaled once, after its act is written with what was proved" do
    {mcp, acts} = start(own: {StandIn, self()})

    assert MCP.call(mcp, "app-main", "kill_own", %{"pid" => 7}) ==
             {:ok, %{pid: 7, signal: :term, sent: true, gone: true}}

    assert_received {:prove, "app-main", {:pid, 7}}
    assert_received {:signal, 7, :term}

    assert {:ok, [%{act: "kill_own", actor: "app-main", outcome: "verified", detail: detail}]} =
             Acts.rows(acts)

    assert detail =~ "sleep" and detail =~ "/w" and detail =~ "term"
  end

  test "a refused proof sends nothing and writes no act; kill is the caller's own choice" do
    {mcp, acts} = start(own: {StandIn, self()})

    assert MCP.call(mcp, "app-main", "kill_own", %{"pid" => 8, "signal" => "kill"}) ==
             {:refused, :not_own}

    assert MCP.call(mcp, "app-main", "kill_own", %{"run_id" => "run-t1"}) == {:refused, :not_own}
    assert_received {:prove, "app-main", {:run, "run-t1"}}
    refute_received {:signal, _, _}
    assert {:ok, []} = Acts.rows(acts)

    assert MCP.call(mcp, "app-main", "kill_own", %{"pid" => 7, "signal" => "kill"}) ==
             {:ok, %{pid: 7, signal: :kill, sent: true, gone: true}}
  end

  test "a pattern, two targets, none, or another signal is refused before any proof" do
    {mcp, _acts} = start(own: {StandIn, self()})

    for args <- [
          %{"pattern" => "sleep"},
          %{"pid" => "7"},
          %{"pid" => 7, "run_id" => "run-t1"},
          %{}
        ] do
      assert MCP.call(mcp, "app-main", "kill_own", args) == {:refused, {:bad, :target}}
    end

    assert MCP.call(mcp, "app-main", "kill_own", %{"pid" => 7, "signal" => "hup"}) ==
             {:refused, {:bad, :signal}}

    refute_received {:prove, _, _}
  end

  test "without a checker the tool is refused :no_own" do
    {mcp, _acts} = start([])
    assert MCP.call(mcp, "app-main", "kill_own", %{"pid" => 7}) == {:refused, :no_own}
  end
end
