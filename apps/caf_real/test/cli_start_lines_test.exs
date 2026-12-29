defmodule CodingAgentFramework.Cli.StartLinesTest do
  # What a headless session's stream says of its hooks and servers at its start (F-893). A start
  # whose hooks are off is to be ended by what these lines say, so a wrong reading would end a
  # healthy agent. Each test checks the reading for one case: with a `SessionStart` hook
  # configured, that hook's line comes before the process's first `init`; and each server passed
  # is named in that `init`, whatever became of it. Each also checks that its case happened (the
  # hook failed, was slow, the session was compacted), so none passes without showing anything.
  # The controls are a session with no such hook and one under `--bare`.
  #
  # Every stream is kept with its times, and a short form is printed however the test ends.
  # Tagged `cli: :record`, so `mix test.cli` leaves it out; run it with
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record apps/caf_real/test/cli_start_lines_test.exs
  #
  # `CAF_CLAUDE=<path>` runs another release than the one devenv pins.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{StreamSession, TestHost, Timeline}

  @subject_shutdown 100

  @moduletag cli: :record
  @moduletag timeout: 600_000

  # A loaded host's bound for one turn.
  @turn 120_000
  @slow_s 8
  @passes "cat >/dev/null; echo '{}'"

  defmodule Servers do
    # Three MCP servers by path: `/up` answers, `/login` wants a login, `/slow` answers nothing
    # while a start would wait for it.
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{method: "POST", request_path: "/up"} = conn, _opts) do
      {:ok, body, conn} = read_body(conn)

      case JSON.decode!(body) do
        %{"id" => id, "method" => method} = call ->
          answer = %{jsonrpc: "2.0", id: id, result: result(method, call["params"])}

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, JSON.encode!(answer))

        _notification ->
          send_resp(conn, 202, "")
      end
    end

    def call(%{method: "POST", request_path: "/login"} = conn, _opts),
      do: conn |> put_resp_header("www-authenticate", "Bearer") |> send_resp(401, "")

    def call(%{request_path: "/slow"} = conn, _opts) do
      receive do
        :never -> :ok
      after
        90_000 -> send_resp(conn, 504, "")
      end
    end

    def call(%{request_path: "/up"} = conn, _opts), do: send_resp(conn, 405, "")
    def call(conn, _opts), do: send_resp(conn, 404, "")

    defp result("initialize", params) do
      %{
        protocolVersion: params["protocolVersion"],
        capabilities: %{tools: %{}},
        serverInfo: %{name: "up", version: "1"}
      }
    end

    defp result("tools/list", _params), do: %{tools: []}
    defp result(_method, _params), do: %{}
  end

  test "a new start, its second turn, and a resume" do
    record!("resume", [hook: @passes], fn ctx ->
      start!(ctx, [])
      turn!(ctx, "go one")
      turn!(ctx, "go two")
      id = init!(ctx)["session_id"]
      stop!(ctx)

      start!(ctx, ["--resume", id])
      turn!(ctx, "go one")
      assert init!(ctx)["session_id"] == id, "the resume has another session id"
      assert_hook_first(ctx, 2)
    end)
  end

  test "a resume after a compaction" do
    record!("compacted", [hook: @passes], fn ctx ->
      start!(ctx, [])
      turn!(ctx, "go one")
      turn!(ctx, "/compact")
      assert Enum.any?(stdout(ctx), &(&1.what == "system/compact_boundary")), "no compaction"
      turn!(ctx, "go two")
      id = init!(ctx)["session_id"]
      stop!(ctx)

      start!(ctx, ["--resume", id])
      turn!(ctx, "go one")
      assert_hook_first(ctx, 2)
    end)
  end

  for {name, code} <- [{"failed", 1}, {"refused", 2}] do
    test "a hook that exits #{code}" do
      code = unquote(code)

      record!("hook-" <> unquote(name), [hook: "echo no >&2; exit #{code}"], fn ctx ->
        start!(ctx, [])
        turn!(ctx, "go one")
        assert response!(ctx).data["exit_code"] == code, "the hook did not exit #{code}"
        assert_hook_first(ctx, 1)
      end)
    end
  end

  test "a slow hook" do
    record!("hook-slow", [hook: "sleep #{@slow_s}; echo '{}'"], fn ctx ->
      start!(ctx, [])
      turn!(ctx, "go one")
      took = response!(ctx).ms - started!(ctx).ms
      assert took >= @slow_s * 1_000 - 500, "the hook took #{took} ms, so it was not slow"
      assert_hook_first(ctx, 1)
    end)
  end

  test "a hook that passes its own timeout" do
    record!("hook-timeout", [hook: "sleep 60", hook_timeout: 3], fn ctx ->
      start!(ctx, [])
      turn!(ctx, "go one")
      took = response!(ctx).ms - started!(ctx).ms
      assert took in 2_500..50_000, "the hook took #{took} ms, so its timeout did not end it"
      assert_hook_first(ctx, 1)
    end)
  end

  test "a session with no such hook has no such line" do
    record!("no-hook", [], fn ctx ->
      start!(ctx, [])
      turn!(ctx, "go one")
      init!(ctx)
      assert hook_lines(stdout(ctx)) == [], "a hook's line with no hook configured"
    end)
  end

  # The start the check is for. How its turn ends is recorded, not checked.
  test "a session under --bare has no such line, and names its servers" do
    record!("bare", [hook: @passes, servers: [:up]], fn ctx ->
      start!(ctx, ["--bare"])
      turn!(ctx, "go one")
      init!(ctx)
      assert hook_lines(stdout(ctx)) == [], "a hook ran under --bare"
      assert_named(ctx, ~w(up))
    end)
  end

  test "each server passed is named, whatever became of it" do
    record!("servers", [hook: @passes, servers: ~w(up login slow down gone)a], fn ctx ->
      start!(ctx, [])
      turn!(ctx, "go one")
      assert_named(ctx, ~w(up login slow down gone))
      assert_hook_first(ctx, 1)
      status = Map.new(init!(ctx)["mcp_servers"], &{&1["name"], &1["status"]})
      assert status["up"] in ~w(connected pending), "the healthy server reads #{status["up"]}"

      for name <- ~w(login slow down gone),
          do: assert(status[name] != "connected", "#{name} connected, so it shows nothing")
    end)
  end

  test "a server whose config is skipped is named" do
    record!("server-skipped", [hook: @passes, servers: ~w(up untyped)a], fn ctx ->
      start!(ctx, [])
      turn!(ctx, "go one")
      assert_named(ctx, ~w(up untyped))
    end)
  end

  # Runs `fun` on a home of its own. The streams are kept and shown however it ends.
  defp record!(name, opts, fun) do
    script = %{"one" => [{:text, "One."}], "two" => [{:text, "Two."}]}
    ctx = start_cli_home!(script, compact: [:summary])
    ctx = Map.merge(ctx, %{name: name, timeline: start_supervised!(Timeline)})
    ctx = Map.put(ctx, :args, args(ctx, opts))

    try do
      fun.(ctx)
    after
      save(ctx)
    end
  end

  # The flags of `ClaudeCLI.headless/2` that decide what the stream says at a start.
  defp args(ctx, opts) do
    hook = %{type: "command", command: opts[:hook], timeout: opts[:hook_timeout] || 60}
    hooks = if opts[:hook], do: %{SessionStart: [%{hooks: [hook]}]}, else: %{}
    settings = Path.join(ctx.home, "settings.json")
    File.write!(settings, JSON.encode!(%{hooks: hooks}))
    mcp = Path.join(ctx.home, "mcp.json")
    File.write!(mcp, JSON.encode!(%{mcpServers: servers(opts[:servers] || [])}))

    ~w(-p --verbose --model sonnet --input-format stream-json --output-format stream-json) ++
      ["--settings", settings, "--mcp-config", mcp, "--strict-mcp-config"]
  end

  defp servers([]), do: %{}

  defp servers(names) do
    port = TestHost.free_port()

    opts = [
      plug: Servers,
      ip: {127, 0, 0, 1},
      port: port,
      startup_log: false,
      thousand_island_options: [shutdown_timeout: @subject_shutdown]
    ]

    start_supervised!(Supervisor.child_spec({Bandit, opts}, id: :servers))
    url = "http://127.0.0.1:#{port}"
    Map.new(names, &{&1, server(&1, url)})
  end

  # `down` is a port nobody listens on, `gone` a program that ends at once, and `untyped` an
  # entry with a URL and no type, which Claude Code skips.
  defp server(name, url) when name in ~w(up login slow)a,
    do: %{type: "http", url: "#{url}/#{name}"}

  defp server(:down, _), do: %{type: "http", url: "http://127.0.0.1:#{TestHost.free_port()}/down"}
  defp server(:gone, _), do: %{command: TestHost.program!(:sh), args: ["-c", "exit 1"]}
  defp server(:untyped, url), do: %{url: url <> "/up"}

  # One process. A `:process` entry parts the timeline: `stdout/1` reads the newest one's lines.
  defp start!(ctx, more) do
    cwd = Path.join(ctx.home, "work")
    File.mkdir_p!(cwd)
    wrapper = Path.join(ctx.home, "bin/session")
    vars = "'CLAUDE_CONFIG_DIR=#{config_dir(ctx, "one")}' 'HOME=#{cwd}'"

    File.write!(
      wrapper,
      "#!/bin/sh\nexec #{TestHost.program!(:env)} #{vars} '#{ctx.claude}' \"$@\"\n"
    )

    File.chmod!(wrapper, 0o755)
    Timeline.add(ctx.timeline, :process, "start", %{"more_args" => more})
    opts = [claude: wrapper, args: ctx.args ++ more, cwd: cwd, timeline: ctx.timeline]
    start_supervised!(Supervisor.child_spec({StreamSession, opts}, id: :session))
  end

  # The port's end closes the program's stdin; a resume waits until the program is gone.
  defp stop!(ctx) do
    pid = StreamSession.os_pid(session())
    :ok = stop_supervised(:session)

    gone = fn ->
      case System.cmd(TestHost.program!(:kill), ["-0", "#{pid}"], stderr_to_stdout: true) do
        {_, 0} -> {:not_yet, pid}
        _ -> {:ok, true}
      end
    end

    assert {:ok, true} = TestHost.await_or_timeout(gone, TestHost.scaled(60_000))
    Timeline.add(ctx.timeline, :note, "the process is gone", nil)
  end

  defp session do
    {:ok, sup} = ExUnit.fetch_test_supervisor()

    Enum.find_value(Supervisor.which_children(sup), fn {id, pid, _, _} ->
      if id == :session, do: pid
    end)
  end

  defp turn!(ctx, text) do
    before = count(ctx, "result")
    line = %{type: "user", message: %{role: "user", content: [%{type: "text", text: text}]}}
    Timeline.add(ctx.timeline, :stdin, "user", line)
    StreamSession.write(session(), line)
    ended = fn -> count(ctx, "result") > before or exited?(ctx) end
    assert await(ended, @turn), "no result within #{@turn} ms\n#{short(ctx)}"
    assert count(ctx, "result") > before, "the program exited with no result\n#{short(ctx)}"
  end

  defp count(ctx, what),
    do: Enum.count(stdout(ctx), &(&1.what == what or String.starts_with?(&1.what, what <> "/")))

  defp exited?(ctx), do: Enum.any?(newest(ctx), &(&1.from == :exit))

  defp await(done?, ms) do
    check = fn -> if done?.(), do: {:ok, true}, else: {:not_yet, nil} end
    match?({:ok, true}, TestHost.await_or_timeout(check, ms))
  end

  defp processes(ctx) do
    ctx.timeline
    |> Timeline.entries()
    |> Enum.chunk_while(
      [],
      fn
        %{from: :process} = e, [] -> {:cont, [e]}
        %{from: :process} = e, part -> {:cont, Enum.reverse(part), [e]}
        e, part -> {:cont, [e | part]}
      end,
      fn part -> {:cont, Enum.reverse(part), []} end
    )
  end

  defp newest(ctx), do: List.last(processes(ctx))
  defp stdout(ctx), do: Enum.filter(newest(ctx), &(&1.from == :stdout))

  # The newest process's first init.
  defp init!(ctx) do
    init = Enum.find(stdout(ctx), &init?/1)
    assert init, "no init\n#{short(ctx)}"
    init.data
  end

  defp init?(entry), do: entry.what == "system/init"

  defp hook_lines(entries),
    do: Enum.filter(entries, &(is_map(&1.data) and &1.data["hook_event"] == "SessionStart"))

  defp started!(ctx), do: hook_line!(ctx, "system/hook_started")
  defp response!(ctx), do: hook_line!(ctx, "system/hook_response")

  # A hook that holds nothing up may answer after the turn's result.
  defp hook_line!(ctx, what) do
    find = fn -> Enum.find(hook_lines(stdout(ctx)), &(&1.what == what)) end
    assert await(fn -> find.() != nil end, 60_000), "no #{what} line\n#{short(ctx)}"
    find.()
  end

  # The reading the check rests on, for each of the `count` processes.
  defp assert_hook_first(ctx, count) do
    processes = processes(ctx)
    assert length(processes) == count

    for {entries, n} <- Enum.with_index(processes, 1) do
      before = Enum.take_while(entries, &(not init?(&1)))
      assert length(before) < length(entries), "process #{n} has no init\n#{short(ctx)}"

      assert Enum.any?(hook_lines(before), &(&1.what == "system/hook_started")),
             "process #{n}: its hook has no line before its init\n#{short(ctx)}"
    end
  end

  defp assert_named(ctx, names) do
    init = init!(ctx)
    listed = List.wrap(init["mcp_servers"]) ++ List.wrap(init["mcp_server_errors"])
    missing = names -- Enum.map(listed, & &1["name"])
    assert missing == [], "servers named nowhere: #{inspect(missing)}\n#{short(ctx)}"
  end

  # What a reader needs of the streams: each line's kind and time, a hook's outcome, an init's
  # servers and a result's text.
  defp short(ctx) do
    Enum.map_join(Timeline.entries(ctx.timeline), "\n", fn e ->
      keys = ~w(hook_event hook_name outcome exit_code session_id claude_code_version mcp_servers
                mcp_server_errors plugin_errors more_args is_error result)

      said = if is_map(e.data), do: Map.take(e.data, keys), else: e.data
      "#{e.ms} ms #{e.from} #{e.what} #{inspect(said, limit: :infinity)}"
    end)
  end

  defp save(ctx) do
    IO.puts("\nF-893 start lines, #{ctx.name}:\n#{short(ctx)}")

    if dir = System.get_env("CAF_CLI_RECORDS") do
      File.mkdir_p!(dir)
      lines = Enum.map(Timeline.entries(ctx.timeline), &[JSON.encode!(&1), "\n"])
      File.write!(Path.join(dir, "start-lines-#{ctx.name}.jsonl"), lines)
    end
  end
end
