defmodule CodingAgentFramework.MCPExtensionsTest do
  # The app's own tools on the agents' endpoint (F-154), and the app's metadata a start
  # carries. The test is the MCP client, as in `MCPTest`; the delegates and mains are stand-ins
  # that tell the test what they were given.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [await: 2, scaled: 1, test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP, Operator}

  defmodule StandIn do
    @moduledoc false
    def start_wait(_test), do: 300_000

    def move(_test, "app-main", "app-main", to: nil), do: {:ok, %{moved: true}}

    # A `UnitGit`: what each caller's branch is at.
    def commit(test, caller) do
      send(test, {:commit, caller})

      case caller do
        "app-fix" -> {:ok, "c0ffee"}
        "app-main" -> {:ok, nil}
        "op" -> {:unknown, {:timeout, 5}}
      end
    end

    def start_delegate(test, parent, _project, branch, _model, _brief, opts) do
      send(test, {:start, parent, branch, opts[:meta]})
      {:ok, %{id: 9, name: "app-" <> branch, brief_uuid: "b9"}}
    end

    def start_main(test, _project, name, _brief, opts) do
      send(test, {:start_main, name, opts[:meta], opts[:effort]})
      {:ok, %{name: name}}
    end

    # A `Mailbox` that stores every outcome's message (F-709), each a `now` row (F-859).
    def notify(test, to, text, opts) do
      :now = Keyword.fetch!(opts, :mode)
      :now = opts[:mode]
      send(test, {:notify, to, text, opts[:key]})
      send(test, {:wake, opts[:key], Keyword.get(opts, :wake, true)})
      {:ok, {:queued, 1}}
    end
  end

  # A tool that answers what it was given, one that refuses, one that raises, one that answers
  # no outcome, and one that waits past its deadline, telling the test its process first.
  defp extensions(test) do
    [
      %{
        name: "board",
        scope: %{projects: ["app"]},
        tools: [
          tool("board_cards", [:main], fn caller, args -> {:ok, %{for: caller, args: args}} end),
          tool("board_move", [:main, :delegate], fn _, _ -> {:refused, :column_full} end),
          tool("board_boom", [:main, :delegate], fn _, _ -> raise "no board" end),
          tool("board_odd", [:main, :delegate], fn _, _ -> :done end),
          Map.put(
            tool("board_slow", [:delegate], fn _, _ ->
              send(test, {:slow, self()})
              receive(do: (:never -> {:ok, :late}))
            end),
            :timeout,
            200
          ),
          # F-709: a call for column `done` answers at once; the test gives its answer.
          Map.put(
            tool("board_land", [:main], fn _, %{"column" => column} ->
              if column == "done", do: landed(test), else: {:ok, column}
            end),
            :later,
            &(&1["column"] == "done")
          )
        ]
      },
      %{name: "kb", scope: %{projects: ["other"]}, tools: [tool("kb_find", [:main], &ok/2)]}
    ]
  end

  defp landed(test) do
    send(test, {:land, self()})

    receive do
      {:go, :raise} -> raise "no column"
      {:go, answer} -> answer
    after
      10_000 -> {:unknown, :no_go}
    end
  end

  defp ok(_caller, _args), do: {:ok, []}

  defp tool(name, roles, call) do
    schema = %{type: "object", properties: %{column: %{type: "string"}}}

    %{
      name: name,
      description: "The app's #{name}.",
      schema: schema,
      call: call,
      scope: %{roles: roles}
    }
  end

  setup do
    tree = fn ->
      [
        %{name: "app-main", project: "app", parent: nil},
        %{name: "app-fix", project: "app", parent: "app-main"}
      ]
    end

    opts = opts(tree) ++ [extensions: extensions(self())]
    mcp = start_supervised!({MCP, opts})
    tokens = for a <- ~w(app-main app-fix), into: %{}, do: {a, token(mcp, a)}
    %{mcp: mcp, tokens: tokens, tree: tree, opts: opts}
  end

  defp opts(tree) do
    [
      dir: test_dir(),
      port: 4791,
      grants: Grants.new(tree, operator: "op"),
      acts: :unused,
      mailbox: {StandIn, self()},
      delegates: {StandIn, self()},
      mains: {StandIn, self()},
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
      efforts: ~w(low medium high xhigh max)
    ]
  end

  defp token(mcp, agent) do
    {:ok, path} = MCP.issue(mcp, agent)
    %{"mcpServers" => %{"caf" => server}} = path |> File.read!() |> JSON.decode!()
    server["headers"]["x-caf-token"]
  end

  defp post(mcp, token, method, params) do
    body = JSON.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    conn = Plug.Test.conn(:post, "/mcp", body) |> Plug.Conn.put_req_header("x-caf-token", token)
    %{status: 200, resp_body: body} = MCP.Plug.call(conn, MCP.Plug.init(mcp: mcp))
    JSON.decode!(body)["result"]
  end

  defp listed(mcp, token) do
    for %{"name" => name} <- post(mcp, token, "tools/list", %{})["tools"],
        String.starts_with?(name, ["board_", "kb_"]),
        do: name
  end

  defp tool(mcp, token, name, args) do
    %{"content" => [%{"text" => text}]} =
      post(mcp, token, "tools/call", %{name: name, arguments: args})

    JSON.decode!(text)
  end

  # F-900: a list read every agent's row again for each of the app's tools.
  test "a list of tools, and a call that checks twice, read the tree once", ctx do
    test = self()

    tree = fn ->
      send(test, :tree)
      ctx.tree.()
    end

    grants = Grants.new(tree, operator: "op")
    own = [dir: Path.join(test_dir(), "once"), grants: grants, mover: {StandIn, self()}]
    opts = Keyword.merge(ctx.opts, own)
    mcp = start_supervised!(Supervisor.child_spec({MCP, opts}, id: :once))

    for agent <- ~w(app-main app-fix op none) do
      assert MCP.tools(mcp, agent) == MCP.tools(ctx.mcp, agent)
      assert_received :tree
      refute_received :tree
    end

    # A move asks whether the caller may, then who the target's parent is.
    assert MCP.call(mcp, "app-main", "move", %{"agent" => "app-main"}) == {:ok, %{moved: true}}
    assert_received :tree
    refute_received :tree
  end

  test "a tool scoped to one role is listed and callable there, and absent elsewhere",
       %{mcp: mcp, tokens: t} do
    assert listed(mcp, t["app-main"]) ==
             ~w(board_cards board_move board_boom board_odd board_land)

    assert listed(mcp, t["app-fix"]) == ~w(board_move board_boom board_odd board_slow)

    # Its schema is the app's, as the client is given it.
    [cards] =
      Enum.filter(
        post(mcp, t["app-main"], "tools/list", %{})["tools"],
        &(&1["name"] == "board_cards")
      )

    assert cards["inputSchema"] == %{
             "type" => "object",
             "properties" => %{"column" => %{"type" => "string"}}
           }

    # The caller is the token's agent, whatever the arguments say.
    args = %{"column" => "todo", "caller" => "app-fix"}

    assert tool(mcp, t["app-main"], "board_cards", args) ==
             %{"ok" => %{"for" => "app-main", "args" => args}}

    assert tool(mcp, t["app-fix"], "board_cards", args) == %{"refused" => "out_of_scope"}
    # A tool of a project the caller does not work on is neither listed nor callable.
    assert tool(mcp, t["app-main"], "kb_find", %{}) == %{"refused" => "out_of_scope"}

    assert [
             %{
               agent: "app-main",
               tool: "board_cards",
               state: "answered",
               outcome: ~s({"ok") <> _
             },
             %{agent: "app-fix", tool: "board_cards", outcome: ~s({"refused":"out_of_scope"})},
             %{agent: "app-main", tool: "kb_find", outcome: ~s({"refused":"out_of_scope"})}
           ] = MCP.calls(mcp)

    # The operator reaches every tool, as it reaches every agent.
    assert MCP.operate(mcp, "kb_find", %{}) == {:ok, []}
    assert MCP.tools(mcp, "op") |> Enum.map(& &1.name) |> Enum.take(-1) == ["kb_find"]
  end

  test "a tool's refusal, its crash, an answer of no outcome and its deadline are explicit, and logged",
       %{mcp: mcp, tokens: t} do
    assert tool(mcp, t["app-fix"], "board_move", %{}) == %{"refused" => "column_full"}
    assert tool(mcp, t["app-fix"], "board_boom", %{}) == %{"unknown" => ["crashed", "no board"]}
    assert tool(mcp, t["app-fix"], "board_odd", %{}) == %{"unknown" => ["bad_answer", ":done"]}
    assert tool(mcp, t["app-fix"], "board_slow", %{}) == %{"unknown" => ["timeout", 200]}

    # Nothing of a call past its deadline runs on.
    assert_received {:slow, slow}
    refute Process.alive?(slow)

    outcomes = for %{state: "answered", outcome: o} <- MCP.calls(mcp), do: JSON.decode!(o)

    assert outcomes == [
             %{"refused" => "column_full"},
             %{"unknown" => ["crashed", "no board"]},
             %{"unknown" => ["bad_answer", ":done"]},
             %{"unknown" => ["timeout", 200]}
           ]
  end

  # The names that a list marks, in the list's order.
  defp marked(tools) do
    for %{"name" => name, "_meta" => meta} <- tools do
      assert meta == %{"anthropic/alwaysLoad" => true}
      name
    end
  end

  test "`loaded:` marks a main's and a delegate's own tools, and none for the operator", ctx do
    loaded = %{
      main: ~w(board_cards message kb_find answer_startup),
      delegate: ~w(board_slow ask merge)
    }

    opts = Keyword.merge(ctx.opts, dir: test_dir(), loaded: loaded)
    mcp = start_supervised!(Supervisor.child_spec({MCP, opts}, id: :loaded))

    for {agent, names} <- [
          {"app-main", ~w(message board_cards)},
          {"app-fix", ~w(ask board_slow)}
        ] do
      listed = post(mcp, token(mcp, agent), "tools/list", %{})["tools"]
      plain = post(ctx.mcp, ctx.tokens[agent], "tools/list", %{})["tools"]

      assert marked(listed) == names
      assert marked(plain) == []
      # Nothing else differs: the same tools in the same order, and `kb_find` is not added.
      assert Enum.map(listed, &Map.delete(&1, "_meta")) == plain
      assert for(%{_meta: _, name: n} <- MCP.tools(mcp, agent), do: n) == names
    end

    assert MCP.tools(mcp, "op") == MCP.tools(ctx.mcp, "op")
  end

  test "`loaded:` with a name no tool has, or out of shape, stops the start by name", ctx do
    Process.flag(:trap_exit, true)

    for {bad, why} <- [
          {%{main: ["board_none"]}, {:loaded, "board_none", :no_tool}},
          {%{delegate: ["message", "stop"]}, {:loaded, "stop", {:renamed, "end"}}},
          {%{main: ["reload"]}, {:loaded, "reload", {:renamed, "reload_tools"}}},
          {%{main: [:message]}, {:loaded, :main, :not_names}},
          {%{delegate: "message"}, {:loaded, :delegate, :not_names}},
          {%{operator: []}, {:loaded, :operator, :unknown_key}},
          {["message"], {:loaded, ["message"], :not_a_map}}
        ] do
      opts = Keyword.merge(ctx.opts, dir: test_dir(), loaded: bad)
      assert MCP.start_link(opts) == {:error, why}
    end
  end

  test "an extension that clashes with the framework's tools, or is not well formed, is refused",
       %{tree: tree} do
    Process.flag(:trap_exit, true)

    for {bad, why} <- [
          {%{name: "service", tools: []}, {:extension, "service", :clashes}},
          # A renamed tool's old name stays the framework's (F-557).
          {%{name: "stop", tools: []}, {:extension, "stop", :clashes}},
          {%{name: "kb", tools: [tool("find", [:main], &ok/2)]},
           {:extension, "kb", {:tool, "find"}}},
          {%{name: "kb", guards: []}, {:extension, "kb", {:unknown_key, :guards}}},
          {%{name: "kb", tools: [Map.put(tool("kb_find", [:main], &ok/2), :timeout, 600_000)]},
           {:extension, "kb", {:timeout, "kb_find"}}}
        ] do
      dir = Path.join(test_dir(), why |> elem(1))
      opts = Keyword.merge(opts(tree), dir: dir, extensions: [bad])
      assert MCP.start_link(opts) == {:error, why}
    end
  end

  test "a start's metadata is the operator's to give, never an agent's", %{mcp: mcp, tokens: t} do
    start = %{"project" => "app", "branch" => "b", "model" => "m", "brief" => "Go."}
    meta = %{"ticket" => 41}

    assert tool(mcp, t["app-main"], "start_delegate", Map.put(start, "meta", meta)) ==
             %{"refused" => ["operator_only", "meta"]}

    assert {:ok, _} =
             MCP.operate(
               mcp,
               "start_delegate",
               Map.merge(start, %{"parent" => "app-main", "meta" => meta})
             )

    assert_received {:start, "app-main", "b", ^meta}

    assert tool(mcp, t["app-main"], "start_delegate", start) == %{
             "ok" => %{"delegate" => "app-b"}
           }

    assert_received {:start, "app-main", "b", nil}

    main = %{"project" => "app", "name" => "app-two", "brief" => "Go.", "meta" => meta}

    assert tool(mcp, t["app-main"], "start_main", main) == %{
             "refused" => ["operator_only", "meta"]
           }

    assert {:ok, %{main: "app-two"}} = MCP.operate(mcp, "start_main", main)
    assert_received {:start_main, "app-two", ^meta, nil}
  end

  # F-361 (F-357's new-2): the tool takes `effort`, offered as the app's `efforts:`, and hands it
  # to `Mains`, which checks the level; the operator's start names it as an option.
  test "a main's start takes its effort through the tool and the operator's start",
       %{mcp: mcp, tokens: t} do
    listed = post(mcp, t["app-main"], "tools/list", %{})["tools"]
    schema = Enum.find(listed, &(&1["name"] == "start_main"))["inputSchema"]
    assert schema["properties"]["effort"]["enum"] == ~w(low medium high xhigh max)

    main = %{"project" => "app", "name" => "app-two", "brief" => "Go."}

    assert tool(mcp, t["app-main"], "start_main", Map.put(main, "effort", "high")) ==
             %{"ok" => %{"main" => "app-two"}}

    assert_received {:start_main, "app-two", nil, "high"}

    assert tool(mcp, t["app-main"], "start_main", Map.put(main, "effort", 3)) ==
             %{"refused" => ["bad", "args"]}

    assert {:ok, %{main: "app-two"}} = Operator.start_main(mcp, "app", "app-two", "Go.")
    assert_received {:start_main, "app-two", nil, nil}

    assert {:ok, %{main: "app-two"}} =
             Operator.start_main(mcp, "app", "app-two", "Go.", "opus", effort: "max")

    assert_received {:start_main, "app-two", nil, "max"}

    assert {:refused, {:bad, {:option, :wait}}} =
             Operator.start_main(mcp, "app", "app-two", "Go.", nil, wait: false)

    refute_received {:start_main, _, _, _}
  end

  # F-709 (`Later.tla`): a call the tool's `later` picks answers at once with its id, once its
  # row is `later`, and its outcome comes as one message under the call's key. A call `later`
  # does not pick, and the operator's, answer their outcome as before.
  test "a later call answers at once, and its outcome, a crash too, comes as one message",
       %{mcp: mcp, tokens: t} do
    assert tool(mcp, t["app-main"], "board_land", %{"column" => "todo"}) == %{"ok" => "todo"}
    refute_received {:notify, _, _, _}

    assert %{"ok" => %{"call" => id, "outcome" => "message"}} =
             tool(mcp, t["app-main"], "board_land", %{"column" => "done"})

    # The work runs on after the answer: the row is `later`, with the early answer.
    assert_receive {:land, worker}, scaled(5_000)
    assert %{state: "later", outcome: early} = Enum.find(MCP.calls(mcp), &(&1.id == id))
    assert JSON.decode!(early) == %{"ok" => %{}}
    refute_received {:notify, _, _, _}

    send(worker, {:go, {:refused, :column_full}})
    key = "mcp-call:#{id}"
    assert_receive {:notify, "app-main", text, ^key}, scaled(5_000)
    assert text == ~s(Outcome of your board_land call #{id}: {"refused":"column_full"})
    assert_received {:wake, ^key, true}
    assert_answered(mcp, id, %{"refused" => "column_full"})

    # A crash after the answer is its outcome, told once.
    assert %{"ok" => %{"call" => crashed}} =
             tool(mcp, t["app-main"], "board_land", %{"column" => "done"})

    assert_receive {:land, worker}, scaled(5_000)
    send(worker, {:go, :raise})
    key = "mcp-call:#{crashed}"
    assert_receive {:notify, "app-main", text, ^key}, scaled(5_000)
    assert text =~ ~s({"unknown":["crashed")
    refute_receive {:notify, _, _, _}, 200

    # The operator's call is never later: no message reaches it.
    call = Task.async(fn -> MCP.operate(mcp, "board_land", %{"column" => "done"}) end)
    assert_receive {:land, worker}, scaled(5_000)
    send(worker, {:go, {:ok, :landed}})
    assert Task.await(call, scaled(5_000)) == {:ok, :landed}
  end

  defmodule Full do
    @moduledoc false
    # A `Mailbox` that stores nothing.
    def notify(test, _to, _text, opts) do
      :now = Keyword.fetch!(opts, :mode)
      send(test, {:not_stored, opts[:key], self()})
      {:unknown, {:timeout, 5}}
    end
  end

  test "a tool about the caller's branch gets its commit, and another costs no git", ctx do
    echo = fn _, args -> {:ok, args} end
    both = [:main, :delegate]
    prove = Map.put(tool("ci_prove", both, echo), :commit, true)
    land = Map.merge(prove, %{name: "ci_land", later: &(&1["caller_commit"] == nil)})
    ci = %{name: "ci", tools: [prove, land, tool("ci_plain", both, echo)]}
    own = [dir: Path.join(test_dir(), "ci"), extensions: [ci]]

    start = fn id, more ->
      opts = Keyword.merge(ctx.opts, own ++ more)
      start_supervised!(Supervisor.child_spec({MCP, opts}, id: id))
    end

    mcp = start.(:ci, unit_git: {StandIn, self()})

    # What the agent sends under the argument's name is dropped, and its own `commit` is not.
    sent = %{"caller_commit" => "f00d", "commit" => "mine"}

    assert MCP.call(mcp, "app-fix", "ci_prove", sent) ==
             {:ok, %{"caller_commit" => "c0ffee", "commit" => "mine"}}

    # A caller with no commit is not refused: the tool decides.
    assert MCP.call(mcp, "app-main", "ci_prove", sent) ==
             {:ok, %{"caller_commit" => nil, "commit" => "mine"}}

    assert MCP.operate(mcp, "ci_prove", sent) ==
             {:unknown, {:caller_commit, {:timeout, 5}}}

    # A late answer's tool gets it too, and does not see the agent's word when it is asked.
    assert {:ok, %{call: id}} = MCP.call(mcp, "app-fix", "ci_land", sent)
    key = "mcp-call:#{id}"
    assert_receive {:notify, "app-fix", text, ^key}, scaled(5_000)
    assert text =~ ~s("caller_commit":"c0ffee")

    for who <- ~w(app-fix app-main op app-fix), do: assert_received({:commit, ^who})
    assert MCP.call(mcp, "app-fix", "ci_plain", sent) == {:ok, sent}
    refute_received {:commit, _}

    :ok = stop_supervised(:ci)
    mcp = start.(:bare, [])

    assert MCP.call(mcp, "app-fix", "ci_prove", %{}) ==
             {:refused, {:caller_commit, :no_unit_git}}
  end

  defmodule Storing do
    @moduledoc false
    # A `Mailbox` that stores an outcome only once the test says so.
    def notify(test, _to, _text, opts) do
      :now = Keyword.fetch!(opts, :mode)
      send(test, {:storing, opts[:key], self()})
      bound = CodingAgentFramework.TestHost.scaled(5_000)
      receive(do: (:store -> {:ok, {:queued, 1}}), after: (bound -> {:unknown, :no_word}))
    end
  end

  # F-983, `Later.tla`'s OwedOrStored: a report that waits for the call reads this list first and
  # the stored messages after. So the call leaves the list only once its message is stored.
  test "a later call is open until its outcome's message is stored", ctx do
    stop_supervised!(MCP)
    mcp = start_supervised!({MCP, Keyword.put(ctx.opts, :mailbox, {Storing, self()})})
    assert MCP.later_calls(mcp, "app-main") == {:ok, []}

    assert {:ok, %{call: id}} = MCP.call(mcp, "app-main", "board_land", %{"column" => "done"})
    assert_receive {:land, worker}, scaled(5_000)
    assert MCP.later_calls(mcp, "app-main") == {:ok, [id]}
    assert MCP.later_calls(mcp, "app-fix") == {:ok, []}

    send(worker, {:go, {:ok, :landed}})
    key = "mcp-call:#{id}"
    assert_receive {:storing, ^key, teller}, scaled(5_000)
    assert MCP.later_calls(mcp, "app-main", timeout: scaled(5_000)) == {:ok, [id]}
    send(teller, :store)
    assert_answered(mcp, id, %{"ok" => "landed"})
    assert MCP.later_calls(mcp, "app-main") == {:ok, []}
  end

  # F-859: an outcome `Mailbox` did not store leaves its row `later`, for the next start, and
  # says so in the log, by its call's id.
  test "an outcome that is not stored is logged with its call, and its row stays later", ctx do
    stop_supervised!(MCP)
    mcp = start_supervised!({MCP, Keyword.put(ctx.opts, :mailbox, {Full, self()})})

    assert %{"ok" => %{"call" => id}} =
             tool(mcp, ctx.tokens["app-main"], "board_land", %{"column" => "done"})

    assert_receive {:land, worker}, scaled(5_000)
    key = "mcp-call:#{id}"

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        send(worker, {:go, {:ok, :landed}})
        assert_receive {:not_stored, ^key, teller}, scaled(5_000)
        # The process that told writes the line after `Mailbox`'s answer, then ends.
        ref = Process.monitor(teller)
        assert_receive {:DOWN, ^ref, :process, _, _}, scaled(5_000)
      end)

    assert log =~ "app-main's board_land call #{id} was not stored as a message"
    assert %{state: "later"} = Enum.find(MCP.calls(mcp), &(&1.id == id))
  end

  # `Later.tla`'s Start: a call still `later` when `MCP` starts, its worker cut or not by the restart,
  # and gets the outcome unknown under its key, which `Mailbox` stores once.
  test "a call still later at a restart gets the outcome unknown, under its key", ctx do
    %{mcp: mcp, tokens: t} = ctx

    assert %{"ok" => %{"call" => id}} =
             tool(mcp, t["app-main"], "board_land", %{"column" => "done"})

    assert_receive {:land, worker}, scaled(5_000)
    stop_supervised!(MCP)

    mcp = start_supervised!({MCP, ctx.opts})
    key = "mcp-call:#{id}"
    assert_receive {:notify, "app-main", text, ^key}, scaled(5_000)
    assert text == ~s(Outcome of your board_land call #{id}: {"unknown":"cut"})
    assert_received {:wake, ^key, true}
    assert_answered(mcp, id, %{"unknown" => "cut"})
    refute_receive {:notify, _, _, _}, 200

    # Only the MCP server restarted: the worker runs on, and its outcome comes under the same
    # key, which `Mailbox` stores once (its unique `reply_to`), so the agent gets one message.
    send(worker, {:go, {:ok, :landed}})
    assert_receive {:notify, "app-main", _late, ^key}, scaled(5_000)
  end

  # F-810: the start's write of the cut row meets a busy store. A trigger on the test's own
  # connection aborts it with SQLite's busy text, which `Store` waits out as a held lock. `MCP`
  # lives on, the row stays `later`, and once the trigger is gone the `:cut` timer writes it,
  # told again under the same key, which `Mailbox` stores once.
  test "a later row whose cut meets a busy store at a restart is cut by the timer", ctx do
    %{mcp: mcp, tokens: t} = ctx

    assert %{"ok" => %{"call" => id}} =
             tool(mcp, t["app-main"], "board_land", %{"column" => "done"})

    assert_receive {:land, _worker}, scaled(5_000)
    stop_supervised!(MCP)

    {:ok, db} =
      CodingAgentFramework.Store.open(Path.join(ctx.opts[:dir], "mcp.db"), """
      CREATE TRIGGER cut BEFORE UPDATE OF state ON mcp_calls WHEN NEW.state = 'answered'
      BEGIN SELECT RAISE(ABORT, 'database is locked'); END;
      """)

    mcp = start_supervised!({MCP, ctx.opts})
    key = "mcp-call:#{id}"
    assert_receive {:notify, "app-main", _text, ^key}, scaled(5_000)
    assert %{cut: [^id]} = :sys.get_state(mcp, scaled(10_000))
    assert %{state: "later"} = Enum.find(MCP.calls(mcp), &(&1.id == id))

    CodingAgentFramework.Store.query(db, "DROP TRIGGER cut", [])
    assert_receive {:notify, "app-main", text, ^key}, scaled(15_000)
    assert text == ~s(Outcome of your board_land call #{id}: {"unknown":"cut"})
    assert %{cut: []} = :sys.get_state(mcp, scaled(10_000))
    assert_answered(mcp, id, %{"unknown" => "cut"})
  end

  # F-810: another connection holds the lock through a restart. `MCP` starts, as its open no
  # longer writes; the cut of the row an earlier start left `called` waits for the lock, and
  # `calls/1` shows it `called` until the `:cut` timer writes it.
  test "a start under a held lock starts, and cuts the earlier start's called row after", ctx do
    stop_supervised!(MCP)
    path = Path.join(ctx.opts[:dir], "mcp.db")
    {:ok, db} = MCP.Table.open(path)
    id = MCP.Table.called(db, "app-main", "board_land", "{}")

    {:ok, lock} =
      await(fn -> CodingAgentFramework.Store.hold(path) end, scaled(10_000))

    mcp =
      CodingAgentFramework.TestLog.with_log(fn -> start_supervised!({MCP, ctx.opts}) end)
      |> elem(0)

    assert %{called: ^id} = :sys.get_state(mcp, scaled(10_000))
    assert %{state: "called"} = Enum.find(MCP.calls(mcp), &(&1.id == id))

    :ok = CodingAgentFramework.Store.let_go(lock)

    cut = fn ->
      if match?(%{state: "cut"}, Enum.find(MCP.calls(mcp), &(&1.id == id))), do: {:ok, :cut}
    end

    assert {:ok, :cut} = await(cut, scaled(15_000))
    assert %{called: nil} = :sys.get_state(mcp, scaled(10_000))
  end

  # F-810: `MCP` has a `handle_info/2` of its own for `:cut`, so it logs any other message and
  # keeps its state, as GenServer's default did.
  test "a stray message is logged, and a call still answers", ctx do
    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        send(ctx.mcp, :stray)
        assert is_list(MCP.calls(ctx.mcp))
      end)

    assert log =~ "MCP got an unexpected message"
  end

  # The row is written after the message is sent, so a test that heard the message waits for it.
  defp assert_answered(mcp, id, outcome) do
    answered = fn ->
      case Enum.find(MCP.calls(mcp), &(&1.id == id)) do
        %{state: "answered", outcome: o} -> {:ok, o}
        row -> {:not_yet, row}
      end
    end

    assert {:ok, o} = await(answered, scaled(5_000))
    assert JSON.decode!(o) == outcome
  end
end
