defmodule CodingAgentFramework.Real.MCPListenerGapTest do
  # F-407a: how the real Claude Code's HTTP MCP client meets a gap in its server's listener, the
  # gap an embedding app's node restart leaves. The tree's own listener (`mcp_http`) is stopped
  # and, on the same port, the framework's own `MCP.Plug` is served by a listener of the test's,
  # which logs every request with its time, its connection and the JSON-RPC answer it got. That
  # listener is then stopped for a held gap and started again, and the main session calls the
  # caf server's `agents` tool after each gap. A measure: what each call did, the request log,
  # and `/mcp`'s screens go to the records folder; only what the measure needs is asserted.
  use CodingAgentFramework.RealCase, async: false

  alias CodingAgentFramework.{MCP, TestHost, Tmux}

  @model "haiku"

  defmodule Logged do
    @moduledoc """
    A plug that logs each request it passes to `inner` into the `Agent` `log`: its time from
    `t0` (monotonic ms), its method, its client port (a new connection or a kept one), the MCP
    headers it sent, and the answer's status and JSON-RPC kind, read from the answer's body.
    """
    @behaviour Plug
    import Plug.Conn

    @headers ~w(mcp-protocol-version mcp-session-id accept)

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      {mod, inner} = Keyword.fetch!(opts, :inner)
      at = System.monotonic_time(:millisecond) - Keyword.fetch!(opts, :t0)
      peer = get_peer_data(conn).port
      headers = for h <- @headers, [v | _] <- [get_req_header(conn, h)], do: "#{h}=#{v}"

      conn =
        register_before_send(conn, fn c ->
          line =
            "#{at} ms #{conn.method} #{conn.request_path} from :#{peer} " <>
              "#{Enum.join(headers, " ")} -> #{c.status} #{kind(c)}"

          Agent.update(Keyword.fetch!(opts, :log), &[line | &1])
          c
        end)

      mod.call(conn, mod.init(inner))
    end

    # The answer's last JSON-RPC message, named by what its result holds.
    defp kind(%{resp_body: body}) when body in [nil, ""], do: "(empty)"

    defp kind(%{resp_body: body}) do
      text = IO.iodata_to_binary(body)

      json =
        case Regex.scan(~r/^data: (.*)$/m, text, capture: :all_but_first) do
          [] -> text
          lines -> lines |> List.last() |> hd()
        end

      case JSON.decode(json) do
        {:ok, %{"id" => id, "result" => %{"protocolVersion" => v}}} -> "initialize id=#{id} #{v}"
        {:ok, %{"id" => id, "result" => %{"tools" => t}}} -> "tools/list id=#{id} #{length(t)}"
        {:ok, %{"id" => id, "result" => %{"content" => _} = r}} -> "tools/call id=#{id} #{err(r)}"
        {:ok, %{"id" => id, "result" => r}} when r == %{} -> "ping id=#{id}"
        {:ok, %{"id" => id, "error" => e}} -> "error id=#{id} #{inspect(e)}"
        _ -> "body #{byte_size(text)} bytes"
      end
    end

    defp err(%{"isError" => true}), do: "isError"
    defp err(_), do: "ok"
  end

  test "the main session's caf server across a gap in its listener" do
    ctx = start_tree!("real-f407")
    port = ctx.config.ports.mcp
    t0 = System.monotonic_time(:millisecond)
    # Unlinked, so the exit hook still reads them when a step fails: the record is written
    # whatever the run did, before the tree's own exit hook ends the main session.
    {:ok, log} = Agent.start(fn -> [] end)
    {:ok, notes} = Agent.start(fn -> [] end)
    on_exit(fn -> write_record(ctx, log, notes) end)
    note = fn text -> Agent.update(notes, &[text | &1]) end
    up = fn -> up(ctx, port, log, t0) end
    down = fn -> down(port, log, t0) end

    step("0, the test's listener takes the tree's port", fn ->
      sup = TestHost.state_of(ctx.run).sup
      assert :ok = Supervisor.terminate_child(sup, :mcp_http)
      up.()
    end)

    start_main!(
      ctx,
      "You are the main session of a framework test. Reply in one line: ready.",
      @model,
      ~r/ready/i
    )

    first = call(ctx, 1, log)
    note.(render(first))
    assert first.reply =~ ~r/CALL1 ok/i, "the first call did not work"
    note.(mcp_screen(ctx, "after-1"))

    recovered =
      Enum.reduce([{2, 3_000}, {3, 15_000}], true, fn
        {n, gap}, true ->
          refused = down.()
          # The gap is the measured quantity, held by the clock; nothing is awaited in it.
          Process.sleep(gap)
          up.()
          note.("gap #{gap} ms, a connect while down: #{inspect(refused)}")
          r = call(ctx, n, log)
          note.(render(r))
          note.(mcp_screen(ctx, "after-#{n}"))
          ok? = r.reply =~ ~r/CALL#{n} ok/i
          if not ok?, do: recover(ctx, n, log, note)
          ok?

        _, false ->
          false
      end)

    # A call made while the listener is down: the case a node restart meets in a turn.
    if recovered do
      refused = down.()
      note.("a call while down, a connect while down: #{inspect(refused)}")
      note.(render(call(ctx, 4, log)))
      up.()
      after_up = call(ctx, 5, log)
      note.(render(after_up))
      note.(mcp_screen(ctx, "after-5"))
      if not (after_up.reply =~ ~r/CALL5 ok/i), do: recover(ctx, 5, log, note)
    end

    end_main!(ctx)
  end

  defp write_record(ctx, log, notes) do
    version =
      Regex.run(~r/"version":"([^"]+)"/, transcript(ctx, ctx.main), capture: :all_but_first)

    config =
      case File.read(Path.join([ctx.home, "parts/mcp/agents", ctx.main <> ".json"])) do
        {:ok, text} -> String.replace(text, ~r/"x-caf-token":"[^"]+"/, ~s("x-caf-token":"…"))
        other -> inspect(other)
      end

    requests = Agent.get(log, & &1) |> Enum.reverse() |> Enum.join("\n")
    text = Agent.get(notes, & &1) |> Enum.reverse() |> Enum.join("\n\n")

    path =
      record(ctx, "mcp-gap", """
      claude code: #{inspect(version)}
      mcp config: #{config}

      #{text}

      requests (ms from the test's start):
      #{requests}
      """)

    IO.puts("F-407 record: #{path}")
    Agent.stop(log)
    Agent.stop(notes)
  end

  # Serves the framework's own plug on `port` from a listener the test owns, logged.
  defp up(ctx, port, log, t0) do
    plug = {Logged, inner: {MCP.Plug, mcp: ctx.mcp}, log: log, t0: t0}
    opts = [plug: plug, ip: {127, 0, 0, 1}, port: port, startup_log: false]
    pid = start_supervised!(Supervisor.child_spec({Bandit, opts}, id: :f407_listener))
    Agent.update(log, &["#{System.monotonic_time(:millisecond) - t0} ms listener up" | &1])
    pid
  end

  # Stops the listener, and answers what a connect to its port then reads.
  defp down(port, log, t0) do
    :ok = stop_supervised(:f407_listener)
    Agent.update(log, &["#{System.monotonic_time(:millisecond) - t0} ms listener down" | &1])
    :gen_tcp.connect({127, 0, 0, 1}, port, [], 1_000)
  end

  # Asks the main to call the tool once, and waits for its reply line.
  defp call(ctx, n, log) do
    before = length(Agent.get(log, & &1))
    t = System.monotonic_time(:millisecond)

    text =
      "Call the caf MCP server's agents tool (mcp__caf__agents) exactly once, with all set to " <>
        "false. Do not retry it and call no other tool. Then reply in one line: CALL#{n} ok if " <>
        "it answered, or CALL#{n} failed and the error text word for word if it did not or if " <>
        "the tool is not available."

    assert {:ok, _} = op(ctx, :message, [ctx.main, text])

    reply =
      await!(
        ctx,
        "the reply to call #{n}",
        fn ->
          allow_all(ctx, ctx.main)

          case Enum.find(assistant_texts(ctx), &(&1 =~ ~r/CALL#{n}\s+(ok|failed)/i)) do
            nil -> {:not_yet, nil}
            reply -> {:ok, reply}
          end
        end,
        240_000
      )

    await_state!(ctx, ctx.main, "idle", 120_000)

    %{
      n: n,
      ms: System.monotonic_time(:millisecond) - t,
      reply: reply,
      tools: tool_results(ctx),
      requests: Agent.get(log, & &1) |> Enum.reverse() |> Enum.drop(before)
    }
  end

  defp render(r) do
    """
    call #{r.n} (#{r.ms} ms): #{r.reply}
      tool results so far: #{inspect(r.tools, limit: :infinity, printable_limit: 400)}
      requests in it:
        #{Enum.join(r.requests, "\n    ")}\
    """
  end

  # After a call that did not work: a 60 s wait and a call, then `/mcp` as it shows, then
  # `/mcp`'s reconnect and a call.
  defp recover(ctx, n, log, note) do
    # The wait is the measure: whether the client comes back by itself within 60 s.
    Process.sleep(60_000)
    waited = call(ctx, n * 10 + 1, log)
    note.("after 60 s more:\n" <> render(waited))

    if not (waited.reply =~ ~r/CALL#{n * 10 + 1} ok/i) do
      note.(mcp_screen(ctx, "failed-#{n}-60s"))
      note.(reconnect(ctx, n))
      note.("after the reconnect:\n" <> render(call(ctx, n * 10 + 2, log)))
    end
  end

  # Opens `/mcp`, records its screen and what the inbox shows, and closes it.
  defp mcp_screen(ctx, what) do
    shown = open_mcp(ctx)
    path = record_screen!(ctx, ctx.main, "mcp-#{what}")
    inbox = prompts(ctx, agent: ctx.main)
    close(ctx)
    "/mcp #{what}: #{path}\n#{tail(shown)}\ninbox: #{inspect(inbox)}"
  end

  # Types `/mcp` and its Enter, and answers the screen once it has changed and holds still.
  defp open_mcp(ctx) do
    keys(ctx, {:text, "/mcp"})
    await_screen!(ctx, ctx.main, "/mcp", 10_000)
    press_and_settle(ctx, "Enter")
  end

  # Presses `key` and answers the screen once it differs from the one before and two reads
  # 300 ms apart agree. Claude Code draws its dialogs in steps.
  defp press_and_settle(ctx, key) do
    before = screen(ctx, ctx.main)
    keys(ctx, {:keys, [key]})

    await!(
      ctx,
      "the screen after #{key}",
      fn ->
        a = screen(ctx, ctx.main)
        Process.sleep(300)
        b = screen(ctx, ctx.main)
        if a == b and a != before, do: {:ok, a}, else: {:not_yet, nil}
      end,
      30_000
    )
  end

  # Escape until the main reads idle again: once from a list, twice from a server's menu.
  defp close(ctx) do
    Enum.find_value(1..3, fn _ ->
      keys(ctx, {:keys, ["Escape"]})

      case TestHost.await_or_timeout(
             fn ->
               case agent(ctx, ctx.main) do
                 %{state: "idle"} = a ->
                   if screen(ctx, ctx.main) =~ "/mcp", do: {:not_yet, a}, else: {:ok, a}

                 other ->
                   {:not_yet, other}
               end
             end,
             TestHost.scaled(5_000)
           ) do
        {:ok, _} -> true
        _ -> nil
      end
    end) || await_state!(ctx, ctx.main, "idle", 60_000)
  end

  # In `/mcp`: the caf server's own menu, then down to its reconnect, then Enter. Each screen is
  # recorded, so the menu's text is F-407b's.
  defp reconnect(ctx, n) do
    open_mcp(ctx)
    list = record_screen!(ctx, ctx.main, "mcp-reconnect-#{n}-list")
    menu = press_and_settle(ctx, "Enter")
    menu_path = record_screen!(ctx, ctx.main, "mcp-reconnect-#{n}-menu")

    downs =
      Enum.find(0..6, fn i ->
        marked = screen(ctx, ctx.main) =~ ~r/❯\s*(\d+\.\s*)?Reconnect/u
        if not marked, do: press_and_settle(ctx, "Down")
        marked && i
      end)

    t = System.monotonic_time(:millisecond)
    shown = press_and_settle(ctx, "Enter")
    ms = System.monotonic_time(:millisecond) - t
    done = record_screen!(ctx, ctx.main, "mcp-reconnect-#{n}-done", "after #{ms} ms")
    close(ctx)

    """
    reconnect after call #{n}: list #{list}, menu #{menu_path}, done #{done}
    downs to Reconnect: #{inspect(downs)}; settled #{ms} ms after its Enter
    menu:
    #{tail(menu)}
    after:
    #{tail(shown)}\
    """
  end

  defp tail(text),
    do:
      text
      |> String.split("\n")
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.take(-20)
      |> Enum.join("\n")

  defp keys(ctx, input) do
    {:ok, server} =
      Tmux.CLI.new(TestHost.programs(), {:socket, Path.join(ctx.home, "tmux.sock")})

    {:ok, panes} = Tmux.list_panes(server)
    %{pane: pane, tag: tag} = Enum.find(panes, &(&1.session == ctx.main))
    assert {:ok, :sent} = Tmux.write(server, pane, tag, input)
  end

  defp entries(ctx) do
    for line <- String.split(transcript(ctx, ctx.main), "\n", trim: true),
        {:ok, %{} = e} <- [JSON.decode(line)],
        do: e
  end

  defp assistant_texts(ctx) do
    for %{"type" => "assistant", "message" => %{"content" => [_ | _] = content}} <- entries(ctx),
        %{"type" => "text", "text" => text} <- content,
        do: text
  end

  # Each call of the caf agents tool so far, with its result's error flag and first text.
  defp tool_results(ctx) do
    es = entries(ctx)

    uses =
      for %{"type" => "assistant", "message" => %{"content" => [_ | _] = c}} <- es,
          %{"type" => "tool_use", "name" => "mcp__caf__" <> _, "id" => id} <- c,
          do: id

    for %{"type" => "user", "message" => %{"content" => [_ | _] = c}} <- es,
        %{"type" => "tool_result", "tool_use_id" => id} = r <- c,
        id in uses do
      text =
        case r["content"] do
          t when is_binary(t) -> t
          [%{"text" => t} | _] -> t
          other -> inspect(other)
        end

      {r["is_error"] == true, String.slice(text, 0, 200)}
    end
  end
end
