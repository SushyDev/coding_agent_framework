defmodule CodingAgentFramework.MCPEndedTokenTest do
  # F-988, `ToolToken.tla`: a token works only while its agent's row says that a process may live.
  # The rows are `Sessions`' own, in its file; the test is the MCP client, by the endpoint's plug.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP, Store}
  alias CodingAgentFramework.Sessions.{Agents, Table}

  defmodule StandIn do
    @moduledoc false
    # A message `end me` ends its sender before it answers.
    def message(%{test: test, ending: ending}, from, _to, text, _opts) do
      send(test, {:message, from, text})
      if text == "end me", do: ending.()
      {:ok, {:queued, 7}}
    end
  end

  setup do
    dir = test_dir()
    db_path = Path.join(dir, "caf.db")
    {:ok, db} = Table.open(db_path)
    {:ok, agents} = Agents.open(db_path, "ws")

    row = %{
      host: "ws",
      name: "app-fix",
      account: "a",
      session_id: "s",
      role: "main",
      socket: "/s"
    }

    id = Table.starting(db, row)
    ending = fn -> Table.update(db, id, status: "ended") end

    tree = fn ->
      [
        %{name: "app-main", project: "app", parent: nil},
        %{name: "app-fix", project: "app", parent: "app-main"}
      ]
    end

    opts = [
      dir: dir,
      port: 4791,
      grants: Grants.new(tree),
      acts: :unused,
      mailbox: {StandIn, %{test: self(), ending: ending}},
      delegates: {StandIn, self()},
      services: {StandIn, self()},
      workstation: "ws",
      tracker: {StandIn, self()},
      stream: {StandIn, self()},
      transcripts: nil,
      place: fn _ -> {:refused, :no_worktree} end,
      live: &Agents.live(agents, &1),
      tool_timeout: 600_000,
      margin: 60_000,
      efforts: ~w(low high)
    ]

    %{db: db, id: id, row: row, opts: opts}
  end

  defp token(mcp) do
    {:ok, path} = MCP.issue(mcp, "app-fix")
    JSON.decode!(File.read!(path))["mcpServers"]["caf"]["headers"]["x-caf-token"]
  end

  defp post(mcp, token, method, params \\ %{}) do
    body = JSON.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})

    Plug.Test.conn(:post, "/mcp", body)
    |> Plug.Conn.put_req_header("x-caf-token", token)
    |> MCP.Plug.call(MCP.Plug.init(mcp: mcp))
  end

  # A message by the agent's token: the answer's JSON and whether it is an error.
  defp say(mcp, token, text) do
    params = %{name: "message", arguments: %{to: "app-main", text: text}}
    conn = post(mcp, token, "tools/call", params)
    assert conn.status == 200

    %{"result" => %{"content" => [%{"text" => json}], "isError" => error?}} =
      JSON.decode!(conn.resp_body)

    {JSON.decode!(json), error?}
  end

  test "the token of an agent that ended or stopped is refused by name, and nothing acts", c do
    mcp = start_supervised!({MCP, c.opts})
    token = token(mcp)

    for status <- ~w(starting dialog running stopping unknown orphan) do
      Table.update(c.db, c.id, status: status)
      assert {%{"ok" => _}, false} = say(mcp, token, status)
      assert_received {:message, "app-fix", ^status}
    end

    calls = MCP.calls(mcp)

    for {status, reason, word} <- [
          {"stopped", "agent_stopped", "stopped"},
          {"ended", "agent_ended", "ended"},
          {"refused", "agent_ended", "ended"}
        ] do
      Table.update(c.db, c.id, status: status)
      assert {%{"refused" => refused}, true} = say(mcp, token, "late")
      assert %{"reason" => ^reason, "agent" => "app-fix", "text" => text} = refused
      assert text =~ "has the agent `app-fix` as #{word}"
      assert text =~ "A person can resume it"
    end

    refute_received {:message, _, _}
    assert MCP.calls(mcp) == calls
  end

  test "a resume's new token works, and the old run's stays dead", c do
    mcp = start_supervised!({MCP, c.opts})
    old = token(mcp)
    Table.update(c.db, c.id, status: "stopped")

    # Made before the row is live, as every start does: no call is taken yet.
    new = token(mcp)
    assert {%{"refused" => %{"reason" => "agent_stopped"}}, true} = say(mcp, new, "early")

    Table.starting(c.db, c.row)
    assert {%{"ok" => _}, false} = say(mcp, new, "back")
    assert post(mcp, old, "tools/call").status == 403
  end

  test "a call that ends its own agent still gets its answer", c do
    mcp = start_supervised!({MCP, c.opts})
    token = token(mcp)

    assert {%{"ok" => _}, false} = say(mcp, token, "end me")
    assert [%{state: "answered"}] = MCP.calls(mcp)
    assert {%{"refused" => %{"reason" => "agent_ended"}}, true} = say(mcp, token, "again")
  end

  test "a row that cannot be read refuses nothing by name, and nothing acts", c do
    busy = fn _ -> raise Store.Busy, waited: 5 end
    mcp = start_supervised!({MCP, Keyword.put(c.opts, :live, busy)})
    token = token(mcp)

    assert say(mcp, token, "hello") == {%{"unknown" => "store_busy"}, true}
    refute_received {:message, _, _}
    assert MCP.calls(mcp) == []

    # The client keeps its server: these need no row.
    assert post(mcp, token, "initialize").status == 200
    assert post(mcp, token, "ping").status == 200
    assert post(mcp, token, "tools/list").status == 503
  end

  test "an ended agent's client reads why it has no tools", c do
    mcp = start_supervised!({MCP, c.opts})
    token = token(mcp)
    Table.update(c.db, c.id, status: "ended")

    conn = post(mcp, token, "tools/list")
    assert conn.status == 200
    assert %{"error" => %{"message" => text}} = JSON.decode!(conn.resp_body)
    assert text =~ "has the agent `app-fix` as ended"
  end
end
