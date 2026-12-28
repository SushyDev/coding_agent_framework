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
      last_run: &Agents.last_run(agents, &1, :ended),
      tool_timeout: 600_000,
      margin: 60_000,
      efforts: ~w(low high)
    ]

    %{db: db, id: id, row: row, opts: opts, dir: dir, agents: agents}
  end

  # The config and the header file of the agent that are there.
  defp files(c) do
    config = Path.join([c.dir, "agents", "app-fix.json"])
    Enum.filter([config, MCP.header(c.dir, "app-fix")], &File.exists?/1)
  end

  # A next start's row, as `Sessions` writes it, with the time that names the start.
  defp starts(c, at) do
    Table.starting(c.db, c.row)
    Table.update(c.db, c.id, started_at: at)
  end

  # What came of the one agent.
  defp tidy(mcp) do
    assert [{"app-fix", outcome}] = MCP.tidy(mcp, ["app-fix"])
    outcome
  end

  # A node's listener: there a stopped row is over.
  defp on_node(c),
    do: Keyword.put(c.opts, :last_run, &Agents.last_run(c.agents, &1, :stopped))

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

  describe "the tidying of a run that is over" do
    # The setup's row is the first start. Its token is made before the second, as every start does.
    setup c do
      Table.update(c.db, c.id, status: "stopped", started_at: 1_000)
      :ok
    end

    test "removes the token and its files once the row reads ended, and a new start has its own",
         c do
      mcp = start_supervised!({MCP, c.opts})
      old = token(mcp)
      starts(c, 2_000)
      File.write!(MCP.header(c.dir, "app-fix") <> ".tmp", "cut")

      for status <- ~w(running unknown orphan stopped) do
        Table.update(c.db, c.id, status: status)
        assert tidy(mcp) == :kept
      end

      assert [_, _] = files(c)
      Table.update(c.db, c.id, status: "ended")
      assert tidy(mcp) == :removed
      assert File.ls!(Path.join(c.dir, "agents")) == []
      assert MCP.who(mcp, old) == {:refused, :unknown_token}
      # An end may be told twice.
      assert tidy(mcp) == :removed

      new = token(mcp)
      starts(c, 3_000)
      assert MCP.who(mcp, new) == {:ok, "app-fix"}
    end

    test "keeps the token of a start under way, also when the clock stepped back", c do
      mcp = start_supervised!({MCP, c.opts})
      _old = token(mcp)
      starts(c, 2_000)
      Table.update(c.db, c.id, status: "ended")

      # The next start made its token, and the removal for the end comes only now.
      new = token(mcp)
      assert tidy(mcp) == :kept
      starts(c, 500)
      assert MCP.who(mcp, new) == {:ok, "app-fix"}
      assert [_, _] = files(c)

      Table.update(c.db, c.id, status: "ended")
      assert tidy(mcp) == :removed
    end

    test "on a node comes at the stop, and keeps a token that was given again", c do
      mcp = start_supervised!({MCP, on_node(c)})
      {:ok, _} = MCP.issue(mcp, "app-fix", start: "s1")
      starts(c, 2_000)
      Table.update(c.db, c.id, status: "stopped")

      # The same start once more: the same token, for a run that has no row yet.
      {:ok, path} = MCP.issue(mcp, "app-fix", start: "s1")
      assert tidy(mcp) == :kept
      assert File.exists?(path)

      starts(c, 3_000)
      assert tidy(mcp) == :kept
      Table.update(c.db, c.id, status: "stopped")
      assert tidy(mcp) == :removed
      assert files(c) == []
    end

    test "takes a token from before F-988, but not once a start was given one", c do
      mcp = start_supervised!({MCP, c.opts})
      {:ok, tokens} = MCP.Table.open(Path.join(c.dir, "mcp.db"))
      before = fn -> Store.query(tokens, "UPDATE mcp_tokens SET past = NULL", []) end
      Table.update(c.db, c.id, status: "ended")

      {:ok, _} = MCP.issue(mcp, "app-fix", start: "s1")
      before.()
      # The agent is started again right after the update, with a new start or the same one.
      for start <- ["s1", "s2"] do
        {:ok, _} = MCP.issue(mcp, "app-fix", start: start)
        assert tidy(mcp) == :kept
      end

      before.()
      assert tidy(mcp) == :removed
      assert files(c) == []
    end

    test "says unknown, and removes nothing, when the store is busy", c do
      busy = fn _ -> raise Store.Busy, waited: 5 end
      start = fn opts -> start_supervised!({MCP, opts}, id: :mcp) end
      token(start.(c.opts))
      :ok = stop_supervised(:mcp)

      mcp = start.(Keyword.put(c.opts, :last_run, busy))
      assert tidy(mcp) == {:unknown, :store_busy}
      assert [_, _] = files(c)
    end

    test "takes many agents, and says for each what came of it", c do
      mcp = start_supervised!({MCP, c.opts})

      # More than one step takes. The last of them runs.
      names = for i <- 1..101, do: "d#{i}"

      for name <- names do
        {:ok, _} = MCP.issue(mcp, name)
        id = Table.starting(c.db, %{c.row | name: name})
        Table.update(c.db, id, status: if(name == "d101", do: "running", else: "ended"))
      end

      # Its token is gone, and a cut left its file. The other has neither.
      File.write!(MCP.header(c.dir, "cut"), "x")
      Table.update(c.db, Table.starting(c.db, %{c.row | name: "cut"}), status: "ended")
      assert MCP.tidy(mcp, ["clean", "cut"]) == [{"clean", :removed}, {"cut", :removed}]

      bad = "../app-fix"
      outcomes = Map.new(MCP.tidy(mcp, ["app-fix", bad | names]))
      assert map_size(outcomes) == 103
      assert outcomes[bad] == {:refused, {:bad, :agent}}
      assert for({name, :kept} <- outcomes, do: name) == ["d101"]
      # The setup's own never had a token.
      assert Enum.count(outcomes, &(elem(&1, 1) == :removed)) == 101
      assert Enum.sort(File.ls!(Path.join(c.dir, "agents"))) == ["d101.header", "d101.json"]
    end
  end
end
