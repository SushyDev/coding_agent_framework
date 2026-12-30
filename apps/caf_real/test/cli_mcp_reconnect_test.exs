defmodule CodingAgentFramework.Cli.McpReconnectTest.Slow do
  @moduledoc """
  An MCP server over HTTP that keeps no session, as caf's own `MCP.Plug` keeps none, with the
  tool `hold`, whose answer waits `ms` milliseconds, and with `extra: true` a second tool,
  `hold2`. Each request it takes, and each answer it sends or fails to send, is told to the test
  as `{:mcp, name, what, id, ms}`, so the test sees each `initialize` and `tools/list` and
  whether a reconnect cut a call that was open.
  """
  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "POST"} = conn, opts) do
    {:ok, body, conn} = read_body(conn)
    msg = JSON.decode!(body)
    tell(opts, msg["method"], msg["id"])

    if Map.has_key?(msg, "id"), do: answer(conn, msg, opts), else: send_resp(conn, 202, "")
  end

  # No stream: the client goes on without one, as it does with caf's endpoint (F-407).
  def call(conn, _opts), do: send_resp(conn, 405, "")

  defp answer(conn, %{"method" => "initialize", "id" => id, "params" => params}, opts) do
    json(conn, id, %{
      protocolVersion: params["protocolVersion"],
      capabilities: %{tools: %{}},
      serverInfo: %{name: opts[:name], version: "1"}
    })
  end

  defp answer(conn, %{"method" => "tools/list", "id" => id}, opts) do
    tool = fn name ->
      %{
        name: name,
        description: "Holds its answer for ms milliseconds, then answers held.",
        inputSchema: %{type: "object", properties: %{ms: %{type: "number"}}}
      }
    end

    tools = if opts[:extra], do: [tool.("hold"), tool.("hold2")], else: [tool.("hold")]
    json(conn, id, %{tools: tools})
  end

  defp answer(conn, %{"method" => "tools/call", "id" => id, "params" => params}, opts) do
    ms = get_in(params, ["arguments", "ms"]) || 20_000

    receive do
    after
      ms -> :held
    end

    result =
      try do
        json(conn, id, %{content: [%{type: "text", text: "#{opts[:name]} held #{ms} ms"}]})
      rescue
        e -> {:raised, Exception.message(e)}
      catch
        kind, reason -> {kind, reason}
      end

    tell(opts, {:answered, if(match?(%Plug.Conn{}, result), do: :sent, else: result)}, id)
    if match?(%Plug.Conn{}, result), do: result, else: conn
  end

  defp answer(conn, %{"id" => id}, _opts) do
    error = %{code: -32_601, message: "Method not found"}
    body = JSON.encode!(%{jsonrpc: "2.0", id: id, error: error})
    conn |> put_resp_content_type("application/json") |> send_resp(200, body)
  end

  defp json(conn, id, result) do
    body = JSON.encode!(%{jsonrpc: "2.0", id: id, result: result})
    conn |> put_resp_content_type("application/json") |> send_resp(200, body)
  end

  defp tell(opts, what, id),
    do: send(opts[:test], {:mcp, opts[:name], what, id, System.monotonic_time(:millisecond)})
end

defmodule CodingAgentFramework.Cli.McpReconnectTest do
  # What `/mcp reconnect` does on the pinned CLI (F-781), before an act types it. The main has
  # caf's own server and four of the test's (above): `slow` up from the start, and `late`, `gone`
  # and `spare` down at the start, so the client marks them failed. Each case types a command
  # into the idle main and reads the line it prints, the model requests and transcript lines it
  # brought, what each server was asked, and the main's state. `all` and the name form are
  # measured on failed, connected and unknown servers, on a server whose listener was stopped
  # and started again with a new tool, and with calls open on two servers from background
  # subagents. Each case is printed as it is measured. The test asserts only that each command
  # was taken. Run by `mix test.cli`, never by the gates.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.Cli.McpReconnectTest.Slow
  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.{ScriptedApi, TestHost}

  @servers ~w(slow late gone spare)
  @bg %{description: "hold in the background", run_in_background: true}

  @script %{
    "ready" => [{:text, "Ready."}],
    "new" => [{:tool, "mcp__slow__hold2", %{ms: 10}}, {:text, "New done."}],
    "bg" => [
      {:tool, "Agent", Map.put(@bg, :prompt, "go suba")},
      {:tool, "Agent", Map.put(@bg, :prompt, "go subb")},
      {:text, "Started both."},
      {:text, "Noted one."},
      {:text, "Noted two."},
      {:text, "Noted more."}
    ],
    "suba" => [{:tool, "mcp__slow__hold", %{ms: 20_000}}, {:text, "Sub a done."}],
    "subb" => [{:tool, "mcp__late__hold", %{ms: 20_000}}, {:text, "Sub b done."}]
  }

  test "what /mcp reconnect prints, asks and cuts" do
    ctx = start_cli_tree!("reconnect", @script)
    ports = Map.new(@servers, &{&1, TestHost.free_port()})
    settled!(ctx)
    allow!(ctx, ports)

    up(ports, "slow", "slow-1", [])
    start_main!(ctx, "go ready", "sonnet", "Ready.")
    allow_all(ctx, ctx.main)
    note(ctx, "start", %{screen: tail(screen(ctx, ctx.main)), mcp: mcp_log()})

    all = "/mcp reconnect all"
    note(ctx, "all, late gone spare down", typed(ctx, all))
    up(ports, "late", "late-1", [])
    note(ctx, "all, late up", typed(ctx, all))
    up(ports, "gone", "gone-1", [])
    note(ctx, "gone by name, failed and up", typed(ctx, "/mcp reconnect gone"))
    note(ctx, "spare by name, failed and down", typed(ctx, "/mcp reconnect spare"))
    note(ctx, "an unknown name", typed(ctx, "/mcp reconnect nosuch"))
    up(ports, "spare", "spare-1", [])
    note(ctx, "all, spare up", typed(ctx, all))
    note(ctx, "all, all connected", typed(ctx, all))
    note(ctx, "slow by name, connected", typed(ctx, "/mcp reconnect slow"))

    stop_supervised!("slow-1")
    up(ports, "slow", "slow-2", extra: true)
    note(ctx, "all, slow stopped and up with hold2", typed(ctx, all))
    note(ctx, "slow by name, stopped and up with hold2", typed(ctx, "/mcp reconnect slow"))
    note(ctx, "hold2 called", called(ctx, "go new", ~r/New done/))

    note(ctx, "calls open on slow and late, slow by name", open_calls(ctx))
  end

  # The `Settings` part writes every account's files again in a first pass that begins once the
  # tree is up. Servers written before its end would be lost, so its end is waited for.
  defp settled!(ctx) do
    await!(
      ctx,
      "the settings' first pass",
      fn ->
        case TestHost.state_of(Run.parts(ctx.run).settings).pass do
          nil -> {:ok, :done}
          pass -> {:not_yet, pass}
        end
      end,
      60_000
    )
  end

  # Writes each account's own `mcp.json`, which goes with caf's file of the agent at its start,
  # and its own `settings.json` with a `PreToolUse` hook that allows the test's tools and
  # `Agent`: auto mode's check would stop them, and sets a broad allow rule aside (F-588).
  defp allow!(ctx, ports) do
    servers =
      Map.new(ports, fn {name, port} ->
        {name, %{type: "http", url: "http://127.0.0.1:#{port}/mcp"}}
      end)

    answer = %{
      hookSpecificOutput: %{
        hookEventName: "PreToolUse",
        permissionDecision: "allow",
        permissionDecisionReason: "the F-781 test allows its own tools"
      }
    }

    script = Path.join(ctx.home, "allow.sh")
    body = "#!#{TestHost.program!(:sh)}\ncat >/dev/null\necho '#{JSON.encode!(answer)}'\n"
    File.write!(script, body)
    File.chmod!(script, 0o755)
    hook = [%{"type" => "command", "command" => script, "timeout" => 30}]
    matcher = "Agent|mcp__slow__.*|mcp__late__.*"

    for account <- ~w(one two) do
      dir = config_dir(ctx, account)
      File.write!(Path.join([dir, "framework", "mcp.json"]), JSON.encode!(%{mcpServers: servers}))
      settings = Path.join(dir, "settings.json")
      old = if File.exists?(settings), do: JSON.decode!(File.read!(settings)), else: %{}
      pre = get_in(old, ["hooks", "PreToolUse"]) || []
      entry = %{"matcher" => matcher, "hooks" => hook}
      new = put_in(old, [Access.key("hooks", %{}), "PreToolUse"], pre ++ [entry])
      File.write!(settings, JSON.encode!(new))
    end
  end

  defp up(ports, name, id, opts) do
    plug = {Slow, Keyword.merge(opts, name: name, test: self())}
    opts = [plug: plug, ip: {127, 0, 0, 1}, port: ports[name], startup_log: false]
    start_supervised!(Supervisor.child_spec({Bandit, opts}, id: id))
  end

  # Prints one case's readings at once, so a later failure keeps them, and records them.
  defp note(ctx, what, readings) do
    text = "== #{what}\n#{render(readings)}\n"
    IO.puts("\nF-781 " <> text)
    record(ctx, "mcp-reconnect-" <> String.replace(what, ~r/\W+/, "-"), text)
  end

  # `command` typed into the idle main: the screen once it holds still, the model's requests and
  # the transcript lines it brought, what each server was asked meanwhile, and the main's state.
  defp typed(ctx, command) do
    requests = messages(ctx)
    lines = transcript_lines(ctx)
    mcp_log()
    type!(ctx, ctx.main, command)
    shown = settle!(ctx, command)
    record_screen!(ctx, ctx.main, "mcp-reconnect-" <> String.replace(command, ~r/\W+/, "-"))

    %{
      line: result_line(shown, command),
      requests: length(Enum.drop(messages(ctx), length(requests))),
      transcript: Enum.drop(transcript_lines(ctx), length(lines)),
      mcp: mcp_log(),
      state: agent(ctx, ctx.main).state
    }
  end

  # `prompt` sent to the idle main; its last tool result once the screen shows `done`.
  defp called(ctx, prompt, done) do
    mcp_log()
    type!(ctx, ctx.main, prompt)
    ended = TestHost.await_or_timeout(fn -> allowed(ctx, done) end, TestHost.scaled(120_000))
    %{ended: ended, tool_results: Enum.take(tool_results(ctx), -1), mcp: mcp_log()}
  end

  # The main starts two subagents in the background, one calling `slow`'s `hold` and one
  # `late`'s; once both servers have their call and the main is idle, `/mcp reconnect slow` is
  # typed. Then what each server did with its call, and what each subagent read.
  defp open_calls(ctx) do
    mcp_log()
    type!(ctx, ctx.main, "go bg")

    calls =
      await!(
        ctx,
        "both hold calls",
        fn ->
          allow_all(ctx, ctx.main)
          seen = open(mcp_peek())
          if map_size(seen) == 2, do: {:ok, seen}, else: {:not_yet, seen}
        end,
        180_000
      )

    await_state!(ctx, ctx.main, "idle", 60_000)
    command = typed(ctx, "/mcp reconnect slow")

    answers =
      TestHost.await_or_timeout(
        fn ->
          # `typed/2` took the events that came while it ran.
          events = command.mcp ++ Enum.map(mcp_peek(), fn {:mcp, n, w, i, _} -> {n, w, i} end)
          answered = for {name, {:answered, r}, id} <- events, calls[name] == id, do: {name, r}

          if length(answered) == 2, do: {:ok, answered}, else: {:not_yet, answered}
        end,
        TestHost.scaled(60_000)
      )

    # Not the main's second "Noted": both ends may reach it in one turn, which draws only one.
    ended =
      TestHost.await_or_timeout(
        fn ->
          allow_all(ctx, ctx.main)
          results = subagent_results(ctx)

          if length(results) == 2,
            do: {:ok, tail(screen(ctx, ctx.main))},
            else: {:not_yet, results}
        end,
        TestHost.scaled(60_000)
      )

    record_screen!(ctx, ctx.main, "mcp-reconnect-open-calls-after")

    %{
      calls: calls,
      command: command,
      answers: answers,
      ended: ended,
      subagent_results: subagent_results(ctx),
      mcp: mcp_log()
    }
  end

  # The first `tools/call` id each server took, in the events not yet taken.
  defp open(events) do
    for {:mcp, name, "tools/call", id, _} <- events, reduce: %{} do
      acc -> Map.put_new(acc, name, id)
    end
  end

  defp allowed(ctx, text) do
    allow_all(ctx, ctx.main)
    s = screen(ctx, ctx.main)
    if s =~ text, do: {:ok, tail(s)}, else: {:not_yet, nil}
  end

  # The screen once it shows something after the typed command's echo and two reads half a
  # second apart agree: Claude Code draws a command's answer in steps. Past 60 s, the screen as
  # it is: what a command shows is what this test measures, so none fails it.
  defp settle!(ctx, typed) do
    TestHost.await_or_timeout(
      fn ->
        a = screen(ctx, ctx.main)

        receive do
        after
          500 -> :read_again
        end

        b = screen(ctx, ctx.main)
        after_echo = a |> String.split(typed) |> List.last()

        if a == b and String.contains?(a, typed) and after_echo =~ "⎿",
          do: {:ok, a},
          else: {:not_yet, b}
      end,
      TestHost.scaled(60_000)
    )
    |> case do
      {:ok, a} -> a
      _ -> "(not settled in 60 s)\n" <> screen(ctx, ctx.main)
    end
  end

  # The lines under the last echo of `typed`, up to the box's rule.
  defp result_line(screen, typed) do
    screen
    |> String.split("❯ " <> typed)
    |> List.last()
    |> String.split("\n")
    |> Enum.take_while(&(not String.starts_with?(&1, "──")))
    |> Enum.reject(&(String.trim(&1) == ""))
  end

  defp messages(ctx), do: Enum.filter(ScriptedApi.requests(ctx.api), &(&1.path == "/v1/messages"))

  defp transcript_lines(ctx), do: String.split(transcript(ctx, ctx.main), "\n", trim: true)

  # The text of each tool result in the main's transcript, in order.
  defp tool_results(ctx) do
    for line <- transcript_lines(ctx),
        {:ok, %{"type" => "user", "message" => %{"content" => [_ | _] = blocks}}} <- [
          JSON.decode(line)
        ],
        %{"type" => "tool_result"} = block <- blocks,
        do: "#{block["is_error"] && "error: "}#{text(block["content"])}" |> String.slice(0, 300)
  end

  # The tool results in every subagent transcript of the test's own home.
  defp subagent_results(ctx) do
    pattern = Path.join([ctx.home, "accounts", "*", "claude/projects/*/*/subagents/*.jsonl"])

    for path <- Path.wildcard(pattern),
        line <- String.split(File.read!(path), "\n", trim: true),
        {:ok, %{"type" => "user", "message" => %{"content" => [_ | _] = blocks}}} <-
          [JSON.decode(line)],
        %{"type" => "tool_result"} = block <- blocks,
        do: String.slice("#{block["is_error"] && "error: "}#{text(block["content"])}", 0, 300)
  end

  defp text(text) when is_binary(text), do: text
  defp text(blocks) when is_list(blocks), do: Enum.map_join(blocks, "", &(&1["text"] || ""))
  defp text(_), do: ""

  # The servers' events not yet taken, taken: `{server, what, id}`, in order.
  defp mcp_log(acc \\ []) do
    receive do
      {:mcp, name, what, id, _} -> mcp_log([{name, what, id} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The servers' events so far, left in the mailbox for a later `mcp_log/0`.
  defp mcp_peek do
    {:messages, all} = Process.info(self(), :messages)
    Enum.filter(all, &match?({:mcp, _, _, _, _}, &1))
  end

  defp tail(screen), do: screen |> String.split("\n") |> Enum.take(-14) |> Enum.join("\n")

  defp render(r) when is_map(r) do
    Enum.map_join(r, "\n", fn
      {:screen, v} ->
        "screen:\n#{v}"

      {:transcript, lines} ->
        "transcript (#{length(lines)} new):\n" <>
          Enum.map_join(lines, "\n", &("  " <> String.slice(&1, 0, 300)))

      {k, v} ->
        "#{k}: #{inspect(v, limit: 40, printable_limit: 800)}"
    end)
  end

  defp render(other), do: inspect(other, limit: 40, printable_limit: 1200)
end
