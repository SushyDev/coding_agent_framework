defmodule CodingAgentFramework.MCPHostReadsTest do
  # `look` and `transcript` of an agent on another host (F-891, unit 11). The test plays the host: it
  # answers the questions. `node_test.exs` has the tools with a real node.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.{Acts, Grants, MCP}

  @off {:refused, {:host_off, "box", 5_000}}
  @all %{"agent" => "app-far", "events" => true, "raw" => true}

  # The parts of the instance that hold what it knows of the agent. Each is given the agent's row.
  defmodule Known do
    def agents(far, _opts) do
      main = %{name: "app-main", kind: "main", session_id: "s0", state: "idle", host_state: nil}
      {:ok, %{agents: [main, Map.merge(%{name: "app-far", kind: "delegate"}, far)]}}
    end

    def read(_far, [agent: "app-far"], _opts) do
      held = %{id: "permission:host:7", kind: "permission", text: "on host box: Bash ls"}
      {:ok, [held, %{id: "ask:3", kind: "ask", text: "Which?"}]}
    end

    def pending(_far, "app-far", _opts), do: {:ok, [%{id: 4, wake: true}]}
    def held(_far, _opts), do: {:ok, %{}}
    def widgets(_far, "app-far", _uuids, _opts), do: {:ok, %{}}
  end

  defp start(far \\ %{}, more \\ []) do
    row = %{session_id: "s1", account: "work", state: "idle", host_state: %{why: nil, since: nil}}
    known = {Known, Map.merge(row, far)}

    tree = fn ->
      [
        %{name: "app-main", project: "app", parent: nil},
        %{name: "app-other", project: "app", parent: "app-main"},
        %{name: "app-far", project: "app", parent: "app-main", on_host: "box"},
        %{name: "app-near", project: "app", parent: "app-far", on_host: "box"}
      ]
    end

    test = self()

    reads = fn host, agent, questions ->
      send(test, {:asked, host, agent, questions})
      # A tool runs in its caller's process, so each test puts its answers there.
      for question <- questions, do: Process.get(elem(question, 0), @off)
    end

    opts = [
      dir: Path.join(test_dir(), "mcp"),
      port: 4791,
      grants: Grants.new(tree, operator: "op"),
      acts: :unused,
      mailbox: known,
      delegates: known,
      services: known,
      workstation: "ws",
      tracker: known,
      prompts: known,
      stream: known,
      transcripts: nil,
      place: fn _ -> {:refused, :none} end,
      live: fn _ -> :ok end,
      last_run: fn _ -> nil end,
      tool_timeout: 600_000,
      margin: 60_000,
      efforts: ["low"],
      host_reads: reads
    ]

    start_supervised!({MCP, Keyword.merge(opts, more)}, id: make_ref())
  end

  defp entry(text), do: %{kind: "reply", text: text, at: 1, uuid: "u", offset: 0}
  defp call(mcp, tool, args), do: MCP.call(mcp, "app-main", tool, args)

  test "an agent there: its end is of its own, and `agents` and `look` show it as finished" do
    test = self()

    {:ok, acts} =
      Acts.start_link(
        db: Path.join(test_dir(), "acts.db"),
        host: "ws",
        start_id: "s1",
        instance: "i"
      )

    at = System.os_time(:millisecond) - 120_000
    state = %{start: 1, ending: nil}

    ends = %{
      by: fn agent ->
        %{
          state: fn -> {:ok, state} end,
          check: fn fix, ^state ->
            send(test, {:check, agent, fix})
            :ok
          end,
          fix: fn _fix, _state -> {:ok, %{end: :ordered, host: "box"}} end
        }
      end,
      finished: fn ->
        [%{agent: "app-far", since: at, ending: nil}, %{agent: "app-main", since: 1, ending: nil}]
      end,
      told: fn "box", "app-far" -> %{brief: "Fix it.", word: nil} end
    }

    mcp = start(%{host: "box", kind: "delegate"}, acts: acts, host_ends: ends)
    assert {:ok, %{agents: [far, main]}} = call(mcp, "agents", %{})
    assert far == "app-far delegate idle account=work host=box finished=2m"
    refute main =~ "finished="

    Process.put(:page, {:ok, %{entries: []}})
    assert {:ok, look} = call(mcp, "look", %{"agent" => "app-far"})
    assert %{brief: "Fix it.", word: nil, finished: %{since: ^at, ending: nil}} = look

    assert {:ok, %{done: %{end: :ordered}}} = MCP.operate(mcp, "end", %{"agent" => "app-far"})
    assert_received {:check, "app-far", {:end, :unreported}}
    # Who may end it is as for an agent here, and no other fix goes there.
    assert MCP.call(mcp, "app-other", "end", %{"agent" => "app-far"}) ==
             {:refused, :only_parent_fixes}

    assert MCP.operate(mcp, "interrupt", %{"agent" => "app-far"}) == {:refused, {:on_host, "box"}}
    refute_received {:check, _, _}

    none = start()
    assert MCP.operate(none, "end", %{"agent" => "app-far"}) == {:refused, {:on_host, "box"}}
  end

  test "look asks for all it shows at once, and has what this host knows beside it" do
    mcp = start()
    Process.put(:page, {:ok, %{entries: [entry("one"), entry("two")], queue: [%{text: "later"}]}})
    # It began inside a line, whose end is left out.
    Process.put(:bytes, {:ok, %{bytes: "end of a\nwhole\n", from: 9}})

    assert {:ok, look} = call(mcp, "look", @all)

    assert look == %{
             host: "box",
             state: "idle",
             requests: [%{request: "permission:host:7", text: "on host box: Bash ls"}],
             pending: [%{id: 4, wake: true}],
             entries: [%{kind: "reply", text: "one"}, %{kind: "reply", text: "two"}],
             queue: ["later"],
             events: "whole\n",
             transcript: "whole\n"
           }

    assert_received {:asked, "box", "app-far",
                     [
                       {:page, limit: 10},
                       {:bytes, "events", {:last, 16_384}},
                       {:bytes, "transcript", {:last, 16_384}}
                     ]}

    refute_received {:asked, _, _, _}
    assert {:ok, look} = call(mcp, "look", %{"agent" => "app-far"})
    refute is_map_key(look, :events) or is_map_key(look, :transcript)
    assert_received {:asked, "box", "app-far", [{:page, limit: 10}]}

    Process.put(:bytes, {:refused, :not_followed})
    assert {:ok, %{events: "not followed (interactive)"}} = call(mcp, "look", @all)
  end

  test "look answers for a host that is off, and says why the rest is not there" do
    host_state = %{why: nil, since: 5_000, last: "working"}
    mcp = start(%{state: "unheard", host_state: host_state})
    assert {:ok, look} = call(mcp, "look", @all)

    assert %{state: "unheard", host_state: %{since: 5_000, last: "working"}} = look
    assert %{entries: @off, events: @off, transcript: @off} = look
    assert [%{request: "permission:host:7"}] = look.requests
    assert [%{id: 4}] = look.pending
    assert call(mcp, "transcript", %{"agent" => "app-far"}) == @off
  end

  test "an agent whose start still waits has a state, and no session to refuse it for" do
    starting = %{session_id: nil, state: "starting", host_state: %{why: "no_room", since: 3}}
    mcp = start(starting)
    Process.put(:page, {:unknown, :starting})

    assert {:ok, %{state: "starting", host_state: %{why: "no_room", since: 3}} = look} =
             call(mcp, "look", %{"agent" => "app-far"})

    assert look.entries == {:unknown, :starting}
    assert call(mcp, "transcript", %{"agent" => "app-far"}) == {:unknown, :starting}
  end

  test "transcript reads a page by its cursors, or bytes from an offset" do
    mcp = start()
    Process.put(:page, {:ok, %{entries: [entry("one")], next: "n", older: "o", reset: nil}})
    page = %{"agent" => "app-far", "before" => "c", "limit" => 3}

    assert call(mcp, "transcript", page) ==
             {:ok,
              %{host: "box", entries: [%{kind: "reply", text: "one"}], next: "n", older: "o"}}

    assert_received {:asked, "box", "app-far", [{:page, opts}]}
    assert [limit: 3, before: "c", widgets: widgets] = opts
    assert widgets.(["u"]) == {:ok, %{}}

    # From inside a character: the offset is the one read at, and the next one counts bytes.
    <<_, second>> = "é"
    Process.put(:bytes, {:ok, %{bytes: <<second, "x\nand", 10>>, from: 41}})
    raw = %{"agent" => "app-far", "raw" => true, "from" => 41}
    assert {:ok, %{host: "box", from: 41, next: 48} = read} = call(mcp, "transcript", raw)
    assert read.text == <<second, "x\nand\n">>
    assert %{"ok" => %{"text" => "�x\nand\n", "next" => 48}} = MCP.json({:ok, read})
    assert_received {:asked, "box", "app-far", [{:bytes, "transcript", 41}]}

    # Past the end there is nothing, and the next read is from the same place.
    Process.put(:bytes, {:ok, %{bytes: "", from: 900}})

    assert call(mcp, "transcript", %{raw | "from" => 900}) ==
             {:ok, %{host: "box", text: "", from: 900, next: 900}}

    assert call(mcp, "transcript", %{page | "limit" => 0}) == {:refused, {:bad, :limit}}
  end

  test "who may not read the agent asks no host" do
    mcp = start()

    for tool <- ["look", "transcript"] do
      assert {tool, MCP.call(mcp, "app-other", tool, %{"agent" => "app-far"})} ==
               {tool, {:refused, :close_read_along_edges}}
    end

    refute_received {:asked, _, _, _}
  end

  test "the call log says that a host was read, and not what" do
    mcp = start(%{}, tracker: {Known, %{session_id: "s1", state: "idle", host_state: %{}}})
    Process.put(:page, {:ok, %{entries: [entry("a secret")], queue: [%{text: "a secret"}]}})
    Process.put(:bytes, {:ok, %{bytes: "a secret\n", from: 0}})

    assert {:ok, %{events: "a secret\n"}} = call(mcp, "look", @all)
    assert {:ok, _} = call(mcp, "transcript", %{"agent" => "app-far"})
    assert {:ok, _} = call(mcp, "transcript", %{"agent" => "app-far", "raw" => true})

    calls = MCP.calls(mcp)
    assert length(calls) == 3
    refute inspect(calls) =~ "a secret"
    for call <- calls, do: assert(inspect(call) =~ "(not kept)")
  end

  # `HostCaller` makes the calls of agents on hosts, and stores each outcome.
  test "an agent on a host reads no agent on a host, nor itself, and no host is asked" do
    mcp = start()
    Process.put(:page, {:ok, %{entries: [entry("a secret")]}})
    refused = {:ok, %{"refused" => ["read_from_host", "box"]}, false}

    for tool <- ["look", "transcript"], agent <- ["app-far", "app-near"] do
      once = fn ->
        args = %{"agent" => agent}
        MCP.call_once(mcp, "app-far", "id-#{tool}-#{agent}", tool, args, age: fn -> 0 end)
      end

      assert {tool, agent, once.()} == {tool, agent, refused}
      # From its row, when it is asked again.
      assert {tool, agent, once.()} == {tool, agent, refused}
    end

    refute_received {:asked, _, _, _}
    outcomes = for call <- MCP.calls(mcp), do: JSON.decode!(call.outcome)
    assert outcomes == List.duplicate(elem(refused, 1), 4)
  end

  # `host_interrupts_test.exs` of the surface has what comes of it.
  test "interrupt is of the agent's parent and a person, and look shows what came of the last one" do
    test = self()
    stopped = {:ok, %{interrupted: :turn, host: "box", subagents: [], count: 0}}
    late = {:unknown, {:interrupt, "box", :late}}

    ask = fn host, agent, caller ->
      send(test, {:interrupt, host, agent, caller})
      stopped
    end

    last = fn "box", "app-far" -> Process.get(:last) end
    mcp = start(%{}, host_interrupts: %{ask: ask, last: last})
    args = %{"agent" => "app-far"}

    assert call(mcp, "interrupt", args) == stopped
    assert_received {:interrupt, "box", "app-far", "app-main"}

    refused = {:refused, :only_parent_fixes}
    assert MCP.call(mcp, "app-other", "interrupt", args) == refused
    assert MCP.call(mcp, "app-near", "interrupt", args) == refused
    refute_received {:interrupt, _, _, _}

    # Every other tool that acts on an agent still refuses it.
    assert call(mcp, "end", args) == {:refused, {:on_host, "box"}}

    Process.put(:page, {:ok, %{entries: [], queue: []}})
    assert {:ok, look} = call(mcp, "look", args)
    refute is_map_key(look, :interrupt)

    Process.put(:last, late)
    assert {:ok, %{interrupt: said}} = call(mcp, "look", args)
    assert said == %{outcome: late, text: MCP.text(late)}
    assert said.text =~ "may still come"
  end

  test "with nothing that interrupts there, interrupt refuses it as each other tool does" do
    assert call(start(), "interrupt", %{"agent" => "app-far"}) == {:refused, {:on_host, "box"}}
  end

  test "the words for an answer that a host did not give come after it" do
    mcp = start()
    {:ok, path} = MCP.issue(mcp, "app-main")
    %{"mcpServers" => %{"caf" => server}} = path |> File.read!() |> JSON.decode!()
    test = self()

    words = fn json ->
      send(test, {:words_of, json})
      "The host box is off."
    end

    plug = MCP.Plug.init(mcp: mcp, words: words)

    texts = fn tool, args ->
      params = %{name: tool, arguments: args}
      body = JSON.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/call", params: params})

      conn =
        Plug.Test.conn(:post, "/mcp", body)
        |> Plug.Conn.put_req_header("x-caf-token", server["headers"]["x-caf-token"])
        |> MCP.Plug.call(plug)

      for %{"text" => text} <- JSON.decode!(conn.resp_body)["result"]["content"], do: text
    end

    off = %{"refused" => ["host_off", "box", 5_000]}
    assert [json, "The host box is off."] = texts.("transcript", %{agent: "app-far"})
    assert JSON.decode!(json) == off
    assert_received {:words_of, ^off}

    assert [json, "The host box is off."] = texts.("look", %{agent: "app-far"})
    assert %{"ok" => %{"entries" => ^off}} = JSON.decode!(json)

    # No other tool has these words.
    assert [_, on_host] = texts.("screen", %{agent: "app-far"})
    assert on_host == MCP.text({:refused, {:on_host, "box"}})
    assert [_json] = texts.("interrupt", %{agent: "nobody"})
  end
end
