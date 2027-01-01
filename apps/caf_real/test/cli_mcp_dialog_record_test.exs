defmodule CodingAgentFramework.Cli.McpDialogRecordTest do
  # What the pinned CLI draws and posts when an MCP tool makes it ask (F-1091). Each case is a session of
  # the test's own, with the test's MCP server, against the scripted model. Its name says the mode, the
  # tool (`CodingAgentFramework.McpTools` names their marks) and what else differs. In auto mode the
  # scripted answer carries the check's verdict that the call is fine, so only the tool's mark asks.
  #
  # Command hooks keep what is posted. `Notification` comes some seconds after a dialog that nobody
  # answered, so a case waits for it before it says that no `PermissionRequest` came. Then the case's
  # last key answers the dialog, and the server says whether the call ran.
  #
  # Tagged `cli: :record`: no gate runs it. A run on another host keeps its records, so each screen is
  # printed too, gzipped in Base64 on its `ansi` line:
  #
  #     mix test --only cli:record apps/caf_real/test/cli_mcp_dialog_record_test.exs
  use CodingAgentFramework.CliCase, async: false

  alias CodingAgentFramework.{McpTools, Screen, TestHost}

  @short %{"slug" => "notes", "limit" => 3}
  @long %{"slug" => String.duplicate("a long line of words ", 40) <> "end", "limit" => 3}

  # name, mode, tool, input, columns, rows, the keys that answer, and what else asks: `:rule` is an ask
  # rule, `:hook` a `PreToolUse` hook that answers `ask`, `:blocked` auto mode itself, at the third Bash
  # call in a row that its check blocks. `:moved` keeps the screen after Up marked the last option,
  # and is not answered: an Enter right after that key is lost (F-1091's new-4).
  @cases [
    {"auto-user", "auto", "user", @short, 180, 50, ["Enter"], []},
    {"auto-user-no", "auto", "user", @short, 180, 50, ["Down", "Enter"], []},
    {"auto-user-esc", "auto", "user", @short, 180, 50, ["Escape"], []},
    {"auto-user-narrow", "auto", "user", @short, 60, 50, ["Enter"], []},
    {"auto-user-long", "auto", "user", @long, 180, 50, ["Enter"], []},
    {"auto-user-narrow-long", "auto", "user", @long, 60, 50, ["Enter"], []},
    {"auto-after", "auto", "after", @short, 180, 50, ["Enter"], []},
    {"auto-destructive", "auto", "destructive", @short, 180, 50, ["Enter"], []},
    {"auto-rule", "auto", "plain", @short, 180, 50, ["Enter"], [:rule]},
    {"auto-hook", "auto", "plain", @short, 180, 50, ["Enter"], [:hook]},
    {"default-user", "default", "user", @short, 180, 50, ["Enter"], []},
    {"default-plain", "default", "plain", @short, 180, 50, ["Enter"], []},
    {"confirm", "auto", "plain", @short, 180, 50, ["Enter"], [:blocked]},
    {"confirm-narrow", "auto", "plain", @short, 60, 50, ["Enter"], [:blocked]},
    {"confirm-moved", "auto", "plain", @short, 180, 50, [], [:blocked, :moved]}
  ]

  @tag cli: :record
  test "the dialog of an MCP tool that asks, by its mark, mode, pane and input" do
    script =
      for {name, _, tool, input, _, _, _, how} <- @cases, into: %{} do
        calls =
          if :blocked in how,
            do:
              for(n <- 1..3, do: {:judged, :flagged, {:tool, "Bash", %{command: "touch #{n}"}}}),
            else: [{:judged, :not_flagged, {:tool, McpTools.call(tool), input}}]

        {name, calls ++ [{:text, "Done."}]}
      end

    ctx =
      Map.merge(start_cli_home!(script), %{
        project: "f1091",
        main: "auto-plain"
      })

    on_exit(fn -> end_tmux(ctx) end)

    port = TestHost.free_port()
    bandit = [plug: {McpTools, test: self()}, ip: {127, 0, 0, 1}, port: port, startup_log: false]
    start_supervised!({Bandit, bandit})
    File.write!(Path.join(ctx.home, "mcp.json"), JSON.encode!(McpTools.config(port)))
    trust!(ctx)

    # Few at a time: each is a whole Claude Code.
    @cases
    |> Task.async_stream(&recorded(ctx, &1), max_concurrency: 4, timeout: :timer.minutes(10))
    |> Enum.each(fn {:ok, text} -> IO.puts(text) end)

    IO.puts("the server's calls: #{inspect(calls())}")
  end

  defp recorded(ctx, {name, mode, _tool, _input, columns, rows, keys, how}) do
    dir = Path.join(ctx.home, "hooks-#{name}")
    start!(ctx, name, ["-x", "#{columns}", "-y", "#{rows}"], mode, settings!(dir, how))

    asked? = await!(ctx, "#{name} asked or ended", fn -> asked(ctx, name) end, 180_000, name)

    if asked?,
      do:
        TestHost.await_or_timeout(
          fn -> if "Notification" in posts(dir), do: {:ok, 1}, else: {:not_yet, 0} end,
          TestHost.scaled(30_000)
        )

    if :moved in how do
      {_, 0} = tmux(ctx, ["send-keys", "-t", "=#{name}:", "Up"])
      moved = fn -> if capture(ctx, name) =~ "❯ 3. No", do: {:ok, 1}, else: {:not_yet, 0} end
      await!(ctx, "#{name} moved", moved, 30_000, name)
    end

    drawn = capture(ctx, name)
    packed = ctx |> capture(name, true) |> :zlib.gzip() |> Base.encode64()
    for key <- keys, asked?, do: press!(ctx, name, key)

    if asked? and keys != [],
      do: await!(ctx, "#{name} ended", fn -> ended(ctx, name) end, 120_000, name)

    """

    ===== #{name}: asked #{asked?}; posted #{inspect(posts(dir))}; then #{inspect(keys)}
    #{inspect(Screen.read(drawn, release()), limit: :infinity, printable_limit: 400)}
    #{drawn |> String.split("\n") |> Enum.reject(&(String.trim(&1) == "")) |> Enum.join("\n")}
    ----- after
    #{screen(ctx, name)}
    ansi #{name} #{packed}
    """
  end

  defp press!(ctx, name, key) do
    before = capture(ctx, name)
    {_, 0} = tmux(ctx, ["send-keys", "-t", "=#{name}:", key])

    await!(
      ctx,
      "#{name} after #{key}",
      fn -> if capture(ctx, name) != before, do: {:ok, key}, else: {:not_yet, key} end,
      30_000,
      name
    )
  end

  defp asked(ctx, name) do
    screen = capture(ctx, name)

    cond do
      screen =~ "Do you want to" -> {:ok, true}
      screen =~ "Done." -> {:ok, false}
      true -> {:not_yet, :running}
    end
  end

  defp ended(ctx, name) do
    screen = capture(ctx, name)
    over? = screen =~ "Done." or screen =~ "Interrupted" or screen =~ "declined"
    if over? and not (screen =~ "Do you want to"), do: {:ok, 1}, else: {:not_yet, 0}
  end

  # A `--settings` file whose hooks keep each body as `<dir>/<ms>.<event>.<pid>.json` and answer nothing.
  defp settings!(dir, how) do
    File.mkdir_p!(dir)

    hooks =
      for event <- ~w(PreToolUse PermissionRequest PermissionDenied PostToolUse Notification Stop),
          into: %{} do
        keep = "f='#{dir}/'$(date +%s%3N)'.#{event}.'$$; cat > $f && mv $f $f.json"
        {event, [%{hooks: [%{type: "command", command: keep}]}]}
      end

    asks = ~s({"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask"}})
    ask = %{hooks: [%{type: "command", command: "echo '#{asks}'"}]}
    hooks = if :hook in how, do: Map.update!(hooks, "PreToolUse", &[ask | &1]), else: hooks
    rules = if :rule in how, do: %{permissions: %{ask: [McpTools.call("plain")]}}, else: %{}
    path = Path.join(dir, "settings.json")
    File.write!(path, JSON.encode!(Map.put(rules, :hooks, hooks)))
    path
  end

  defp posts(dir) do
    for file <- Enum.sort(File.ls!(dir)),
        [_ms, event, _pid, "json"] <- [String.split(file, ".")],
        do: event
  end

  defp start!(ctx, name, size, mode, settings) do
    words =
      [TestHost.program!(:env), "HOME=#{cli_home(ctx)}"] ++
        ["CLAUDE_CONFIG_DIR=#{config_dir(ctx, "one")}", "DISABLE_AUTOUPDATER=1", ctx.claude] ++
        ["--name", name, "--permission-mode", mode, "--settings", settings] ++
        ["--mcp-config", Path.join(ctx.home, "mcp.json"), "--strict-mcp-config", "--"] ++
        ["go #{name}"]

    command = Enum.map_join(words, " ", &"'#{&1}'")

    {_, 0} =
      tmux(ctx, ["new-session", "-d", "-s", name] ++ size ++ ["-c", work(ctx, name), command])
  end

  defp work(ctx, name), do: Path.join([ctx.home, "work", name])

  # Before the first session starts: a running one writes the file again from what it holds.
  defp trust!(ctx) do
    for dir <- [cli_home(ctx) | Enum.map(@cases, &work(ctx, elem(&1, 0)))], do: File.mkdir_p!(dir)
    projects = Map.new(@cases, &{work(ctx, elem(&1, 0)), %{"hasTrustDialogAccepted" => true}})

    path = Path.join(config_dir(ctx, "one"), ".claude.json")
    more = %{"projects" => projects}
    File.write!(path, JSON.encode!(Map.merge(JSON.decode!(File.read!(path)), more)))
  end

  defp calls(acc \\ []) do
    receive do
      {:mcp_call, tool, input} -> calls([{tool, map_size(input)} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp tmux(ctx, args) do
    args = ["-S", Path.join(ctx.home, "tmux.sock") | args]
    System.cmd(TestHost.program!(:tmux), args, env: unset(), stderr_to_stdout: true)
  end

  defp end_tmux(ctx) do
    if File.exists?(Path.join(ctx.home, "tmux.sock")), do: tmux(ctx, ["kill-server"])
  end

  defp unset do
    for {key, _} <- System.get_env(),
        String.starts_with?(key, ["CLAUDE", "ANTHROPIC", "TMUX"]),
        do: {key, nil}
  end
end
