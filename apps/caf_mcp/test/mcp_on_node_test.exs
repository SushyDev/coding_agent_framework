defmodule CodingAgentFramework.MCPOnNodeTest do
  # Where a call of a node's agent is made, and what the agent reads when it can't be (F-891, unit 8c2).
  # The node's own `MCP` and `NodeCaller` are real. The test plays the link.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [await: 2, scaled: 1, state_of: 1, test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP}
  alias CodingAgentFramework.MCP.{NodeCaller, NodeCalls, OnNode}
  alias CodingAgentFramework.Store

  doctest CodingAgentFramework.MCP.OnNode

  # How long the link is down before a call is told so.
  @subject_down 1

  setup do
    me = self()
    grants = Grants.new(fn -> [%{name: "d1", project: "app", parent: "main"}] end, operator: "op")

    none =
      for key <- ~w(mailbox delegates services tracker stream transcripts acts)a, do: {key, nil}

    timing = [tool_timeout: 600_000, margin: 60_000, efforts: ["low"]]
    bundles = [%{name: "app", scope: %{projects: ["app"]}, tools: tools(me)}]
    place = fn _ -> {:refused, :no_worktree} end

    opts = [dir: test_dir(), port: 1, grants: grants, workstation: "mac", place: place]
    mcp = start_supervised!({MCP, none ++ opts ++ timing ++ [extensions: bundles]})
    {:ok, app} = MCP.extensions(bundles, 600_000, 60_000)

    path = Path.join(test_dir(), "node.db")
    {:ok, db} = NodeCalls.open(path)
    link = start_supervised!({Agent, fn -> %{up: true} end})

    write = fn fun ->
      facts = Store.transaction(db, fn -> fun.(db) end)
      for fact <- facts, do: send(me, {:fact, fact})
      {:ok, facts}
    end

    up? = fn -> Agent.get(link, & &1.up) end
    given = [path: path, write: write, orders: fn -> {:ok, []} end, up?: up?]
    caller = start_supervised!({NodeCaller, given ++ [down_after: @subject_down]})

    on = %OnNode{
      mcp: mcp,
      app: Map.new(app, &{&1.name, &1}),
      caller: fn -> caller end,
      fence: &if(&1 == "d1", do: 3),
      commit: fn _ -> {:ok, nil} end,
      bound: 60_000
    }

    %{on: on, link: link, caller: caller, mcp: mcp, db: db}
  end

  defp tools(me) do
    act = fn name -> fn caller, args -> {:ok, tap(name, &send(me, {&1, caller, args}))} end end

    for {name, more} <- [
          lint: %{place: :node},
          board: %{place: :instance},
          press: %{place: :instance, moment: true},
          land: %{place: :instance, commit: true},
          old: %{}
        ] do
      name = "app_#{name}"
      tool = %{name: name, description: "A tool.", schema: %{type: "object"}, call: act.(name)}
      Map.merge(tool, more)
    end
  end

  defp call(on, tool, args \\ %{}, agent \\ "d1"),
    do: OnNode.call(on, agent, tool, args, & &1, fn -> :waiting end)

  defp down(c) do
    Agent.update(c.link, &%{&1 | up: false})
    NodeCaller.link(c.caller)
    # Its own timer says when that is long ago.
    late? = fn -> if state_of(c.caller).late, do: {:ok, :late}, else: {:not_yet, :early} end
    {:ok, :late} = await(late?, scaled(5_000))
  end

  test "an app's tool of the node runs here, link or not, and has a row in the node's call log",
       c do
    down(c)
    assert call(c.on, "app_lint", %{"a" => 1}) == {:ok, "app_lint"}
    assert_received {"app_lint", "d1", %{"a" => 1}}
    assert [%{agent: "d1", tool: "app_lint", state: "answered"}] = MCP.calls(c.mcp)
    assert {:ok, %{tools: tools}} = call(c.on, "reload_tools")
    assert "app_lint" in tools and "message" in tools
    refute_received {:fact, _}
    # A name that is no tool is refused as on the workstation.
    assert {:refused, _} = call(c.on, "no_such_tool")
  end

  test "what a host can't do yet is refused by name, and nothing is stored", c do
    for {tool, args, what} <- [
          {"service_start", %{}, "service_start"},
          {"keep_background", %{}, "keep_background"},
          {"test_db_reset", %{}, "test_db_reset"},
          {"kill_own", %{"run" => "r1"}, "kill_own by run"},
          {"stop_background", %{"task" => "b1"}, "your own stop_background"},
          {"stop_background", %{"agent" => "d1", "task" => "b1"}, "your own stop_background"},
          {"unit_git", %{"op" => "sync"}, "unit_git sync"}
        ] do
      assert {:refused, %{reason: :not_on_this_host, what: ^what, text: text}} =
               call(c.on, tool, args)

      assert text == "caf can't do `#{what}` for an agent on this host yet. Nothing was done."
    end

    assert call(c.on, "app_old") == {:refused, {:no_place, "app_old"}}
    assert call(c.on, "message", %{}, "gone") == {:refused, {:no_run, "gone"}}
    assert call(%{c.on | caller: fn -> nil end}, "message") == {:refused, :no_link}
    refute_received {:fact, _}
  end

  test "a tool of the operator alone is refused here, and its arguments are stored nowhere", c do
    tools = MCP.operator_tools()
    assert "login_send" in tools
    args = %{"login" => "l1", "text" => "the-code"}

    for tool <- tools,
        do: assert({tool, call(c.on, tool, args)} == {tool, {:refused, :operator_only}})

    refute_received {:fact, _}
    assert Store.query(c.db, "SELECT tool FROM node_calls", []) == []
    assert MCP.calls(c.mcp) == []
  end

  test "with no link a read and a call of the moment are refused, and any other is stored", c do
    down(c)
    since = "This host has no link to caf since "

    for tool <- ~w(agents look transcript screen waits leases cost services service_logs) do
      assert {:refused, %{reason: :link_down, since: at, text: text}} = call(c.on, tool)
      assert text == "#{since}#{at}. Nothing was read. Ask again later."
      assert {:ok, _, 0} = DateTime.from_iso8601(at)
    end

    for {tool, args} <- [
          {"interrupt", %{}},
          {"app_press", %{}},
          {"unit_git", %{"op" => "remove_worktree"}}
        ] do
      assert {:refused, %{reason: :link_down, text: text}} = call(c.on, tool, args)
      assert text =~ "Nothing was done, and nothing will be. Look at how things are before"
    end

    refute_received {:fact, _}

    for tool <- ~w(message app_board) do
      assert {:ok, %{call: id, outcome: :message, text: text}} = call(c.on, tool, %{"a" => 1})
      assert text =~ since
      assert text =~ "Your call `#{id}` is stored and is made once the link is back. Its outcome"
      assert_received {:fact, %{agent: "d1", kind: "call", fence: 3, body: body}}
      assert %{"call" => ^id, "tool" => ^tool, "args" => %{"a" => 1}} = body
      refute is_map_key(body, "commit")
    end
  end

  test "a call about the branch's commit brings it, and one with no commit is refused", c do
    down(c)
    commit = String.duplicate("a", 40)
    assert {:ok, %{}} = call(%{c.on | commit: fn "d1" -> {:ok, commit} end}, "app_land")
    assert_received {:fact, %{body: %{"commit" => ^commit}}}

    assert call(c.on, "app_land") == {:refused, {:caller_commit, :none}}
    unread = %{c.on | commit: fn _ -> {:unknown, :timeout} end}
    assert call(unread, "app_land") == {:unknown, {:caller_commit, :timeout}}
    refute_received {:fact, _}
  end

  test "one start has one token, and the next start's replaces it", c do
    token = fn key ->
      {:ok, path} = MCP.issue(c.mcp, "d1", start: key)
      server = JSON.decode!(File.read!(path))["mcpServers"]["caf"]
      server["headers"]["x-caf-token"]
    end

    first = token.("s:1:1")
    assert token.("s:1:1") == first
    next = token.("s:2:2")
    assert next != first
    assert MCP.who(c.mcp, first) == {:refused, :unknown_token}
    assert MCP.who(c.mcp, next) == {:ok, "d1"}
  end
end
