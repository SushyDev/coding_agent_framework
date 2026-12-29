defmodule CodingAgentFramework.MCPWaitsTest do
  # The door of `hold_wait`, `waits` and `cancel_wait` (F-888): who may, the answers, and the
  # operator's cancel as an act. The part is a stand-in that tells the test what it was asked.
  # `CodingAgentFramework.WaitsTest` covers the waits themselves.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Acts, Grants, MCP, Operator}

  @subject_hold 60_000

  @at 1_795_251_600_000
  @on %{"run" => "run-7"}

  defmodule StandIn do
    @moduledoc false
    @row %{id: 7, agent: "app-main", on: %{"run" => "run-7"}, note: nil}
    @row Map.merge(@row, %{asked_at: 1_795_251_600_000, until: 1_795_251_600_000})

    def ask(test, agent, ask, _opts) do
      send(test, {:ask, agent, ask})

      case ask.on do
        %{"run" => "run-7"} = on -> {:ok, {:held, %{id: 7, on: on, until: 1_795_251_600_000}}}
        %{"run" => _} = on -> {:ok, {:ended, %{on: on, text: "Its end: ended exit 0."}}}
        _ -> {:refused, {:no_kind, ["job", "pid", "run"]}}
      end
    end

    def list(test, agent, _opts) do
      send(test, {:list, agent})
      read = %{at: 1_795_251_600_000, said: "open"}
      {:ok, [Map.put(@row, :last_read, read), %{@row | id: 8} |> Map.put(:last_read, nil)]}
    end

    def cancel(test, id, by, _opts) do
      send(test, {:cancel, id, by})
      if id in [7, 8], do: {:ok, {:canceled, id}}, else: {:refused, :no_wait}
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

  test "a main session holds a wait, lists its own and cancels it with no act" do
    {mcp, acts} = start(waits: {StandIn, self()})
    at = DateTime.from_unix!(@at, :millisecond)
    args = %{"on" => @on, "timeout" => @subject_hold, "note" => "then land"}

    assert MCP.call(mcp, "app-main", "hold_wait", args) ==
             {:ok, %{held: %{id: 7, on: @on, until: at}}}

    assert_received {:ask, "app-main", %{on: @on, timeout: @subject_hold, note: "then land"}}

    ended = %{"on" => %{"run" => "run-1"}, "timeout" => @subject_hold}

    assert {:ok, %{ended: %{text: "Its end: ended exit 0."}}} =
             MCP.call(mcp, "app-main", "hold_wait", ended)

    assert {:refused, {:no_kind, _}} =
             MCP.call(mcp, "app-main", "hold_wait", %{ended | "on" => %{"x" => 1}})

    assert {:ok, [%{asked_at: ^at, until: ^at, last_read: %{at: ^at, said: "open"}}, other]} =
             MCP.call(mcp, "app-main", "waits", %{})

    assert other.last_read == nil
    assert_received {:list, "app-main"}

    assert MCP.call(mcp, "app-main", "cancel_wait", %{"id" => 7}) == {:ok, {:canceled, 7}}
    assert_received {:cancel, 7, {:agent, "app-main"}}
    assert Acts.rows(acts) == {:ok, []}
  end

  test "a delegate is refused, with what it does instead, and nothing is asked" do
    {mcp, _acts} = start(waits: {StandIn, self()})

    assert {:refused, %{why: :not_main, next: next}} =
             MCP.call(mcp, "app-fix", "hold_wait", %{"on" => @on, "timeout" => 60_000})

    assert next =~ "run_in_background"
    refute_received {:ask, _, _}
  end

  test "the operator's cancel is an act on the wait's agent, and it lists every agent's" do
    {mcp, acts} = start(waits: {StandIn, self()})
    assert {:ok, [_, _]} = MCP.operate(mcp, "waits", %{})
    assert_received {:list, nil}

    assert Operator.cancel_wait(mcp, 7) == {:ok, {:canceled, 7}}
    assert_received {:cancel, 7, {:operator, "op"}}

    row = %{act: "cancel_wait", actor: "op", target: "app-main", outcome: "verified"}
    assert {:ok, [act]} = Acts.rows(acts)
    assert Map.take(act, Map.keys(row)) == row
    assert act.detail =~ "run-7"

    # A wait that is not open: the part says why, and no act is written.
    assert Operator.cancel_wait(mcp, 9) == {:refused, :no_wait}
    assert {:ok, [_one]} = Acts.rows(acts)
  end

  test "without the part, and with an argument out of shape, each is refused" do
    {mcp, _acts} = start([])

    for {tool, args} <- [
          {"hold_wait", %{"on" => @on, "timeout" => 1}},
          {"waits", %{}},
          {"cancel_wait", %{"id" => 7}}
        ],
        do: assert(MCP.call(mcp, "app-main", tool, args) == {:refused, :no_waits})

    :ok = stop_supervised(MCP)
    :ok = stop_supervised(Acts)
    {mcp, _acts} = start(waits: {StandIn, self()})
    bad = {:refused, {:bad, :args}}
    assert MCP.call(mcp, "app-main", "hold_wait", %{"on" => @on}) == bad
    assert MCP.call(mcp, "app-main", "cancel_wait", %{"id" => "7"}) == bad
  end
end
