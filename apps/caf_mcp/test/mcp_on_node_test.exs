defmodule CodingAgentFramework.MCPOnNodeTest do
  # Where a call of a node's agent is made, and what the agent reads when it can't be (F-891, unit 8c2).
  # The node's own `MCP` and `NodeCaller` are real. The test plays the link.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [await: 2, scaled: 1, state_of: 1, test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP}
  alias CodingAgentFramework.MCP.{NodeCaller, NodeCalls, OnNode}
  alias CodingAgentFramework.Store

  doctest CodingAgentFramework.MCP.OnNode

  defmodule Checker do
    @moduledoc false
    def prove(test, caller, target) do
      send(test, {:prove, caller, target})
      {:refused, :not_own}
    end
  end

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

    opts = [
      dir: test_dir(),
      port: 1,
      grants: grants,
      workstation: "mac",
      place: place,
      live: fn _ -> :ok end,
      last_run: fn _ -> nil end
    ]

    mcp =
      start_supervised!(
        {MCP, none ++ opts ++ timing ++ [extensions: bundles, own: {Checker, me}]}
      )

    {:ok, app} = MCP.extensions(bundles, 600_000, 60_000)

    path = Path.join(test_dir(), "node.db")
    {:ok, db} = NodeCalls.open(path)
    link = start_supervised!({Agent, fn -> %{up: true, orders: []} end})

    write = fn fun ->
      facts = Store.transaction(db, fn -> fun.(db) end)
      for fact <- facts, do: send(me, {:fact, fact})
      {:ok, facts}
    end

    up? = fn -> Agent.get(link, & &1.up) end

    given = [
      path: path,
      write: write,
      orders: fn -> {:ok, Agent.get(link, & &1.orders)} end,
      up?: up?
    ]

    caller = start_supervised!({NodeCaller, given ++ [down_after: @subject_down]})

    on = %OnNode{
      mcp: mcp,
      app: Map.new(app, &{&1.name, &1}),
      caller: fn -> caller end,
      fence: &if(&1 == "d1", do: 3),
      commit: fn _ -> {:ok, nil} end,
      bound: scaled(60_000)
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

  # A request of a command, with the token's own line, as `curl -H @<file>` sends it.
  defp post(c, path, body \\ "", opts \\ []) do
    [name, token] = c.header |> File.read!() |> String.trim() |> String.split(": ")
    opts = opts ++ [mcp: c.mcp, take: &OnNode.take(c.on, &1, &2, &3, &4, &5)]
    conn = :post |> Plug.Test.conn(path, body) |> Plug.Conn.put_req_header(name, token)
    conn = MCP.Plug.call(conn, MCP.Plug.init(opts))
    {conn.status, conn.resp_body}
  end

  defp answered(c, id, outcome) do
    order = %{
      # Each order has its own number, and is settled once.
      n: System.unique_integer([:positive, :monotonic]),
      agent: "d1",
      kind: "answer",
      fence: 3,
      body: %{"call" => id, "outcome" => outcome}
    }

    Agent.update(c.link, &%{&1 | orders: [order]})
    NodeCaller.look(c.caller)
  end

  describe "a command's call" do
    # An ask that ends with no outcome, in ms.
    @subject_wait 1

    setup c do
      {:ok, path} = MCP.issue(c.mcp, "d1")
      Map.put(c, :header, Path.rootname(path) <> ".header")
    end

    test "has an id from the node, and the listener answers it with its outcome", c do
      for {outcome, status} <- [
            {%{"ok" => 1}, 200},
            {%{"refused" => "no"}, 409},
            {%{"unknown" => "x"}, 410}
          ] do
        {200, id} = post(c, "/call")
        ask = Task.async(fn -> post(c, "/call/app_board?id=#{id}&wait=60000", ~s({"a":1})) end)
        assert_receive {:fact, %{agent: "d1", kind: "call", body: body}}, scaled(5_000)

        assert %{"call" => ^id, "tool" => "app_board", "args" => %{"a" => 1}, "kept" => true} =
                 body

        answered(c, id, outcome)
        assert {^status, json} = Task.await(ask, scaled(5_000))
        assert JSON.decode!(json) == outcome
        # Taken up again, with the id alone.
        assert post(c, "/call?id=#{id}&wait=#{@subject_wait}") == {status, json}
      end
    end

    test "is open past the ask's bound, and an id that is not known is refused", c do
      {200, id} = post(c, "/call")
      assert post(c, "/call/app_board?id=#{id}&wait=#{@subject_wait}", "{}") == {202, ""}
      # The run is gone now. The call is stored, so nothing may say that it was not made.
      gone = %{c | on: %{c.on | fence: fn _ -> nil end}}
      assert post(gone, "/call/app_board?id=#{id}&wait=#{@subject_wait}", "{}") == {202, ""}
      gone = %{c | on: %{c.on | caller: fn -> nil end}}
      assert {504, _} = post(gone, "/call/app_board?id=#{id}&wait=#{@subject_wait}", "{}")

      {200, other} = post(c, "/call")
      assert {409, json} = post(c, "/call?id=#{other}&wait=#{@subject_wait}")
      assert JSON.decode!(json) == %{"refused" => ["unknown_call", other]}
    end

    test "is stored while the link is down, and a read is not", c do
      down(c)
      {200, id} = post(c, "/call")
      assert {503, text} = post(c, "/call/agents?id=#{id}&wait=#{@subject_wait}", "{}")
      assert text =~ "Nothing was made"
      refute_received {:fact, _}
      assert {202, text} = post(c, "/call/app_board?id=#{id}&wait=#{@subject_wait}", "{}")
      assert text =~ "is stored"
      assert_received {:fact, %{kind: "call"}}
    end

    test "is refused before anything is stored when it may not or can't be made so", c do
      {200, id} = post(c, "/call")

      for {tool, why} <- [
            {"app_lint", "not_by_command"},
            {"reload_tools", "not_by_command"},
            {"test_db_reset", "not_by_command"},
            {"service_start", "not_on_this_host"},
            {"login_send", "operator_only"},
            {"no_such_tool", "unknown_tool"}
          ] do
        assert {409, json} = post(c, "/call/#{tool}?id=#{id}&wait=#{@subject_wait}", "{}")
        assert json =~ why
      end

      for {path, body} <- [
            {"/call/app_board?id=#{id}&wait=0", "{}"},
            {"/call/app_board?id=#{id}", "{}"},
            {"/call/app_board?id=x&wait=1", "{}"},
            {"/call/app_board?id=#{id}&wait=1", ""},
            {"/call/app_board?id=#{id}&wait=1", "[]"}
          ],
          do: assert({400, _} = post(c, path, body))

      gone = fn -> {:gone, :closed} end
      assert {:unmade, _} = OnNode.take(c.on, "d1", id, {"app_board", %{}}, 1, gone)
      refute_received {:fact, _}
      refute_received {"app_lint", _, _}
      # Only a node serves it.
      assert {404, _} = post(c, "/call", "", take: nil)
    end

    test "reads its token from a file of its user alone, made again when it is gone", c do
      assert Bitwise.band(File.stat!(c.header).mode, 0o777) == 0o600
      {:ok, _} = MCP.issue(c.mcp, "d1", start: "s1")
      File.rm!(c.header)
      {:ok, _} = MCP.issue(c.mcp, "d1", start: "s1")
      assert {200, _} = post(c, "/call")
    end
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

  # The names are the schema's own, so that the tool and this place can't differ.
  test "`kill_own` is made here, by each of the targets that its schema names", c do
    %{inputSchema: %{properties: named}} = Enum.find(MCP.tools(["low"]), &(&1.name == "kill_own"))
    targets = Map.keys(named) -- [:signal]
    assert Enum.sort(targets) == [:pid, :run_id]

    for target <- targets do
      value = if target == :pid, do: 7, else: "run-r1"
      assert call(c.on, "kill_own", %{Atom.to_string(target) => value}) == {:refused, :not_own}
      assert_received {:prove, "d1", {_pid_or_run, ^value}}
    end

    refute_received {:fact, _}
  end

  test "what a host can't do yet is refused by name, and nothing is stored", c do
    for {tool, args, what} <- [
          {"service_start", %{}, "service_start"},
          {"keep_background", %{}, "keep_background"},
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
