defmodule CodingAgentFramework.MCPCommandTest do
  # `caf-call` as an agent's shell runs it, against a real listener (F-891, unit 8d2). The test plays the link.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [programs: 0, scaled: 1, test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP, Store}
  alias CodingAgentFramework.MCP.{Command, NodeCaller, NodeCalls, OnNode}

  doctest CodingAgentFramework.MCP.Command

  # How long the script waits for an outcome that does not come, in seconds.
  @subject_timeout "1"

  setup do
    me = self()
    dir = test_dir()
    grants = Grants.new(fn -> [%{name: "d1", project: "app", parent: "main"}] end, operator: "op")

    none =
      for key <- ~w(mailbox delegates services tracker stream transcripts acts)a, do: {key, nil}

    row = start_supervised!({Agent, fn -> :ok end}, id: :row)
    opts = [dir: dir, port: 1, grants: grants, workstation: "mac"]

    opts =
      opts ++
        [
          live: fn _ -> live(row) end,
          last_run: fn _ -> {:over, 1} end,
          place: fn _ -> {:refused, :no_worktree} end,
          extensions: []
        ]

    timing = [tool_timeout: 600_000, margin: 60_000, efforts: ["low"]]
    mcp = start_supervised!({MCP, none ++ opts ++ timing})
    {:ok, _} = MCP.issue(mcp, "d1")

    path = Path.join(dir, "node.db")
    {:ok, db} = NodeCalls.open(path)
    link = start_supervised!({Agent, fn -> %{up: true, orders: []} end})

    write = fn fun ->
      facts = Store.transaction(db, fn -> fun.(db) end)
      for fact <- facts, do: send(me, {:fact, fact})
      {:ok, facts}
    end

    read = &Agent.get(link, fn state -> state[&1] end)
    given = [path: path, write: write, orders: fn -> {:ok, read.(:orders)} end]
    caller = start_supervised!({NodeCaller, given ++ [up?: fn -> read.(:up) end]})

    on = %OnNode{
      mcp: mcp,
      app: %{},
      caller: fn -> caller end,
      fence: fn _ -> 3 end,
      commit: fn _ -> {:ok, nil} end,
      bound: scaled(60_000)
    }

    c = %{dir: dir, on: on, link: link, row: row, caller: caller, header: MCP.header(dir, "d1")}
    port = serve(c, 0)
    :ok = Command.prepare(dir, programs(), port)
    Map.put(c, :port, port)
  end

  defp live(row) do
    with :busy <- Agent.get(row, & &1), do: raise(Store.Busy, waited: 5)
  end

  defp serve(c, port) do
    plug = {MCP.Plug, mcp: c.on.mcp, take: &OnNode.take(c.on, &1, &2, &3, &4, &5)}
    opts = [plug: plug, ip: {127, 0, 0, 1}, port: port, startup_log: false]
    server = start_supervised!({Bandit, opts}, id: :listener)
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    port
  end

  # The script's words, with its standard error in a file. `input` comes through a pipe.
  defp run(c, words, input \\ "", header \\ nil) do
    said = Path.join(c.dir, "said-#{System.unique_integer([:positive])}")
    line = ~S(printf '%s' "$input" | "$@" 2>"$said")
    env = [{"CAF_CALL_HEADER", header || c.header}, {"input", input}, {"said", said}]
    words = ["-c", line, "sh", Command.path(c.dir)] ++ words
    {out, status} = System.cmd(programs().paths.sh, words, env: env)
    {status, out, File.read!(said)}
  end

  defp answered(c, id, outcome) do
    body = %{"call" => id, "outcome" => outcome}
    # Each order has its own number, and is settled once.
    n = System.unique_integer([:positive, :monotonic])
    order = %{n: n, agent: "d1", kind: "answer", fence: 3, body: body}
    Agent.update(c.link, &%{&1 | orders: [order]})
    NodeCaller.look(c.caller)
  end

  defp stored do
    assert_receive {:fact, %{kind: "call", body: %{"call" => id} = body}}, scaled(10_000)
    {id, body}
  end

  test "prints the outcome alone, and its status says which it is", c do
    args = ~s({"to":"main","text":"it's \\"here\\""})

    for {outcome, status} <- [
          {%{"ok" => %{"n" => 1}}, 0},
          {%{"refused" => "no"}, 1},
          {%{"unknown" => "x"}, 69}
        ] do
      ask = Task.async(fn -> run(c, ["message", "-"], args) end)
      {id, body} = stored()
      assert %{"tool" => "message", "args" => %{"text" => ~s(it's "here")}, "kept" => true} = body
      answered(c, id, outcome)
      assert {^status, json, said} = Task.await(ask, scaled(20_000))
      assert JSON.decode!(json) == outcome
      # A loaded host may be slower than the bound at which it names the id.
      assert said == "" or said =~ "--id #{id}"
    end
  end

  # F-988: the ask for an id is refused already, and so is a call or a take-up under an id it had.
  test "says that its agent ended, and that a row was not read, with nothing made", c do
    id = NodeCaller.new_id()
    Agent.update(c.row, fn _ -> {:refused, :agent_ended} end)

    for words <- [["message", "{}"], ["--id", id, "message", "{}"], ["--id", id]] do
      assert {1, json, ""} = run(c, words)
      assert %{"refused" => %{"reason" => "agent_ended", "text" => text}} = JSON.decode!(json)
      assert text =~ "A person can resume it"
    end

    Agent.update(c.row, fn _ -> :busy end)
    assert {75, "", said} = run(c, ["message", "{}"])
    assert said =~ "Nothing was made"
    refute_received {:fact, %{kind: "call"}}
  end

  # F-988: `MCP.tidy/2` takes the header file, which `curl` would look for until the script's timeout.
  test "ends at its next ask when its token goes while it waits, and says that the end is unknown",
       c do
    # With an id of its own the script skips the ask for one: that has 5 s, too few on a loaded host.
    words = ["--id", NodeCaller.new_id(), "--timeout", "99999", "message", "{}"]
    ask = Task.async(fn -> run(c, words) end)
    assert_receive {:fact, %{kind: "call"}}, scaled(20_000)
    File.rm!(c.header)

    assert {69, "", said} = Task.await(ask, scaled(60_000))
    assert said =~ "the token is gone"
  end

  test "names its id when no outcome came, and a second run with the id alone has it", c do
    {69, "", said} = run(c, ["--timeout", @subject_timeout, "message", ~s({"to":"main"})])
    {id, _} = stored()
    assert said =~ "'#{Command.path(c.dir)}' --id #{id}\n"
    assert said =~ "may still be made"
    answered(c, id, %{"ok" => 1})
    assert {0, ~s({"ok":1}\n), ""} = run(c, ["--id", id])

    # An id that is not known is refused, and is no reason to call again.
    other = NodeCaller.new_id()
    assert {1, json, ""} = run(c, ["--id", other])
    assert JSON.decode!(json) == %{"refused" => ["unknown_call", other]}
    refute_received {:fact, %{kind: "call"}}
  end

  test "goes on under its id when the listener starts again, and the call is made once", c do
    ask = Task.async(fn -> run(c, ["message", "{}"]) end)
    {id, _} = stored()
    stop_supervised!(:listener)
    serve(c, c.port)
    answered(c, id, %{"ok" => 1})
    assert {0, ~s({"ok":1}\n), _} = Task.await(ask, scaled(30_000))
    refute_received {:fact, %{kind: "call"}}
  end

  test "says that nothing was made only when it knows that", c do
    stop_supervised!(:listener)
    assert {75, "", said} = run(c, ["message"])
    assert said =~ "Nothing was made"
    # Under an id that was used before, nobody can say.
    id = NodeCaller.new_id()
    words = ["--timeout", @subject_timeout, "--id", id]
    assert {69, "", said} = run(c, words ++ ["message"])
    assert said =~ "--id #{id}"
    refute_received {:fact, %{kind: "call"}}
  end

  test "is refused as a command, and nothing is stored, when it is wrong or has no token", c do
    for words <- [
          [],
          ["--id", ""],
          ["--id"],
          ["--id", "a b"],
          ["--timeout", "0", "message"],
          ["--timeout", "1s", "message"],
          ["--what", "message"],
          ["message/x"],
          ["message", "{}", "more"],
          ["message", "[]"],
          # A pipe that gave nothing is not a call with no arguments.
          ["message", "-"]
        ],
        do: assert({64, "", "caf-call: " <> _} = run(c, words))

    assert {64, "", _} = run(c, ["message"], "", "/none")
    bad = Path.join(c.dir, "bad.header")
    File.write!(bad, "x-caf-token: none\n")
    assert {64, "", said} = run(c, ["message"], "", bad)
    assert said =~ "token"
    assert {1, json, ""} = run(c, ["reload_tools"])
    assert json =~ "not_by_command"
    refute_received {:fact, %{kind: "call"}}
  end

  test "is a file of its user alone, and a program that is missing is named", c do
    assert Bitwise.band(File.stat!(Command.path(c.dir)).mode, 0o777) == 0o700
    none = %{programs() | paths: Map.delete(programs().paths, :curl)}
    assert Command.prepare(c.dir, none, 1) == {:refused, {:no_program, [:curl]}}
  end
end
