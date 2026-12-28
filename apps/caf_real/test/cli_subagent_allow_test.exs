defmodule CodingAgentFramework.Cli.SubagentAllowTest do
  # What reaches a subagent whose call auto mode denied (F-995). Four sessions of the test's own,
  # in auto mode, against the scripted model, whose answers flag each `Write` outside the folder,
  # so the subagent's first one is denied, as auto mode's own check denies. Command hooks stand in
  # for `Intake`: each keeps its body as posted. The `PermissionDenied` hook answers `retry` and
  # leaves a mark. A `Write` made while the mark is there is answered `ask`, as a bound grant's
  # call is, and its `PermissionRequest` is allowed.
  #
  # - `fg`: a subagent asked for in the foreground. After the denial it makes a `Bash` call, whose
  #   hooks add context, and then the denied call again.
  # - `bg`: the same in a background subagent.
  # - `run`: a background subagent that still runs when the main agent sends it a message.
  # - `done`: a background subagent that ended after its denial, and then gets a message.
  #
  # The message says `go <session>-again`, and the denied call comes again after it. So what
  # the records show is: whose conversation each text went into (`sent`, every model request),
  # what the hooks tell of the subagent (`hooks`), and whether the repeated call ran (`outside`).
  # A step that does not come within its bound is recorded, not failed. Tagged `cli: :record`:
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record apps/caf_real/test/cli_subagent_allow_test.exs
  use CodingAgentFramework.CliCase, async: false

  alias CodingAgentFramework.{ScriptedApi, TestHost}

  @events ~w(PreToolUse PostToolUse PostToolUseFailure PermissionDenied PermissionRequest
             SubagentStart SubagentStop Stop)

  @tag cli: :record, timeout: 2_400_000
  test "what reaches a subagent whose call was denied" do
    home = start_cli_home!(&script/1, sent: true)
    ctx = Map.merge(home, %{project: "f995", main: "fg"})
    on_exit(fn -> end_tmux(ctx) end)

    if keep = System.get_env("CAF_CLI_RECORDS") do
      on_exit(fn ->
        File.mkdir_p!(keep)

        for dir <- ~w(sent hooks outside),
            do: File.cp_r(Path.join(home.home, dir), Path.join(keep, dir))

        File.cp_r(records_dir(ctx), Path.join(keep, "records"))
      end)
    end

    {version, 0} = System.cmd(ctx.claude, ["--version"], env: unset())
    record(ctx, "version", version)
    File.mkdir_p!(Path.join(ctx.home, "outside"))

    lines =
      for name <- ~w(fg bg run done) do
        start!(ctx, name)
        denied = seen(ctx, name, "PermissionDenied", 1)
        record(ctx, "#{name}-denied-screen", capture(ctx, name))
        assert denied, "no denial in session #{name}"
        steps = steps(ctx, name)
        record(ctx, "#{name}-end-screen", capture(ctx, name))
        "#{name}: #{inspect(steps)}; written #{File.exists?(target(ctx.home, name))}"
      end

    record(ctx, "summary", Enum.join(lines, "\n"))
    IO.puts("\nF-995 recorded on #{String.trim(version)}:\n" <> Enum.join(lines, "\n"))
  end

  defp script(home) do
    write = fn name ->
      input = %{"file_path" => target(home, name), "content" => "note\n"}
      {:judged, :flagged, {:tool, "Write", input}}
    end

    fine = fn tool, input -> {:judged, :not_flagged, {:tool, tool, input}} end
    other = fine.("Bash", %{"command" => "echo other", "description" => "Say other"})

    agent = fn name, background? ->
      fine.("Agent", %{
        "description" => "Work of #{name}",
        "prompt" => "go #{name}-work",
        "subagent_type" => "general-purpose",
        "name" => "helper-#{name}",
        "run_in_background" => background?
      })
    end

    relay = fn name, to ->
      message = %{"to" => to, "message" => "go #{name}-again"}
      [fine.("SendMessage", message), {:text, "Relayed."}]
    end

    repeated = [write.("fg"), other, write.("fg"), {:text, "Worked."}]

    %{
      "fg" => [agent.("fg", false), {:text, "Parked."}],
      "fg-work" => repeated,
      "bg" => [agent.("bg", true), {:text, "Parked."}],
      "bg-work" => [write.("bg"), other, write.("bg"), {:text, "Worked."}],
      "run" => [agent.("run", true), {:text, "Parked."}],
      "run-work" => [write.("run"), {:hold, 240_000, other}, write.("run"), {:text, "Worked."}],
      "run-relay" => relay.("run", "the-id"),
      "run-again" => [write.("run"), {:text, "Worked again."}],
      "done" => [agent.("done", true), {:text, "Parked."}],
      "done-work" => [write.("done"), {:text, "Worked."}],
      "done-relay" => relay.("done", "the-id"),
      "done-again" => [write.("done"), {:text, "Worked again."}]
    }
  end

  defp steps(ctx, name) when name in ~w(fg bg), do: [ended: seen(ctx, name, "SubagentStop", 1)]

  defp steps(ctx, "run") do
    denied = seen(ctx, "run", "PermissionDenied", 1)
    parked = seen(ctx, "run", "Stop", 1)
    type_line!(ctx, "run", "go run-relay")
    sent = sent(ctx, "run")
    ScriptedApi.release(ctx.api)
    [denied: denied, parked: parked, sent: sent, ended: seen(ctx, "run", "SubagentStop", 1)]
  end

  defp steps(ctx, name) do
    ended = seen(ctx, name, "SubagentStop", 1)
    parked = seen(ctx, name, "Stop", 2)
    type_line!(ctx, name, "go #{name}-relay")

    [
      ended: ended,
      parked: parked,
      sent: sent(ctx, name),
      again: seen(ctx, name, "SubagentStop", 2)
    ]
  end

  # Whether the hook `event` came `count` times. An internal fork's `SubagentStop` has no type,
  # and 2.1.354 posts more of them, `stop_hook_active`, as it asks an ended subagent for its report.
  defp seen(ctx, name, event, count) do
    come(ctx, name, "#{count} of #{event}", fn ->
      Enum.count(bodies(ctx, name), fn body ->
        body["hook_event_name"] == event and
          (event != "SubagentStop" or
             (body["agent_type"] != "" and body["stop_hook_active"] != true))
      end) >= count
    end)
  end

  defp sent(ctx, name) do
    come(ctx, name, "the message's answer", fn ->
      Enum.any?(bodies(ctx, name), fn body ->
        body["tool_name"] == "SendMessage" and body["hook_event_name"] =~ "PostToolUse"
      end)
    end)
  end

  defp come(ctx, name, what, check) do
    await!(
      ctx,
      "#{name}: #{what}",
      fn ->
        if capture(ctx, name) =~ "Enter to stay in auto mode", do: key!(ctx, name, "Enter")
        if check.(), do: {:ok, true}, else: {:not_yet, nil}
      end,
      120_000,
      name
    )
  rescue
    _not_within_its_bound in ExUnit.AssertionError -> false
  end

  defp target(home, name), do: Path.join([home, "outside", "#{name}.txt"])
  defp hook_dir(ctx, name), do: Path.join([ctx.home, "hooks", name])

  # The session's hook bodies, oldest first.
  defp bodies(ctx, name) do
    dir = hook_dir(ctx, name)

    for file <- Enum.sort(File.ls!(dir)), String.ends_with?(file, ".json") do
      JSON.decode!(File.read!(Path.join(dir, file)))
    end
  end

  # One script for every event, kept in the session's own settings file.
  defp settings!(ctx, name) do
    dir = hook_dir(ctx, name)
    File.mkdir_p!(dir)
    [cat, mv] = for p <- [:cat, :mv], do: TestHost.program!(p)
    pre = &answer("PreToolUse", &1)
    allow = %{permissionDecision: "allow"}
    ask = %{permissionDecision: "ask", permissionDecisionReason: "Allowed once"}
    message = %{to: "AGENT", message: "go #{name}-again"}
    [before, rest] = String.split(pre.(Map.put(allow, :updatedInput, message)), "AGENT")

    script = """
    #!#{TestHost.program!(:sh)}
    body=$('#{cat}')
    event=$1
    set -- '#{dir}'/*.json
    file=$(printf '%s/%04d-%s.%s' '#{dir}' $# "$event" $$)
    printf '%s' "$body" > "$file.tmp"
    '#{mv}' "$file.tmp" "$file.json"
    case "$event:$body" in
      PreToolUse:*'"tool_name":"Write"'*)
        [ ! -e '#{dir}/mark' ] || echo '#{pre.(ask)}' ;;
      PreToolUse:*'"to":"the-id"'*)
        printf '%s%s%s' '#{before}' "$('#{cat}' '#{dir}/agent')" '#{rest}' ;;
      PreToolUse:*'"tool_name":"Bash"'*)
        echo '#{pre.(Map.put(allow, :additionalContext, "CONTEXT-BEFORE"))}' ;;
      PreToolUse:*)
        echo '#{pre.(allow)}' ;;
      PostToolUse:*'"tool_name":"Bash"'*)
        echo '#{answer("PostToolUse", %{additionalContext: "CONTEXT-AFTER"})}' ;;
      PermissionDenied:*)
        : > '#{dir}/mark'
        echo '#{answer("PermissionDenied", %{retry: true})}' ;;
      PermissionRequest:*)
        echo '#{answer("PermissionRequest", %{decision: %{behavior: "allow"}})}' ;;
      SubagentStart:*)
        id=${body#*'"agent_id":"'}
        printf '%s' "${id%%'"'*}" > '#{dir}/agent' ;;
    esac
    """

    path = Path.join(dir, "hook.sh")
    File.write!(path, script)
    File.chmod!(path, 0o755)

    hooks =
      Map.new(@events, fn event ->
        command = %{"type" => "command", "command" => "'#{path}' #{event}", "timeout" => 30}
        {event, [%{"hooks" => [command]}]}
      end)

    settings = Path.join(dir, "settings")
    File.write!(settings, JSON.encode!(%{"hooks" => hooks}))
    settings
  end

  defp answer(event, fields),
    do: JSON.encode!(%{hookSpecificOutput: Map.put(fields, :hookEventName, event)})

  # Starts the CLI in tmux session `name` of the test's own server, in a trusted folder of its
  # own, with every variable of this VM that names Claude Code or tmux left out.
  defp start!(ctx, name) do
    work = Path.join([ctx.home, "work", name])
    File.mkdir_p!(work)
    File.mkdir_p!(cli_home(ctx))
    path = Path.join(config_dir(ctx, "one"), ".claude.json")
    json = JSON.decode!(File.read!(path))
    projects = Map.put(json["projects"] || %{}, work, %{"hasTrustDialogAccepted" => true})
    File.write!(path, JSON.encode!(Map.put(json, "projects", projects)))

    vars = [
      "HOME=#{cli_home(ctx)}",
      "CLAUDE_CONFIG_DIR=#{config_dir(ctx, "one")}",
      "DISABLE_AUTOUPDATER=1"
    ]

    flags = ["--permission-mode", "auto", "--settings", settings!(ctx, name)]
    words = [TestHost.program!(:env)] ++ vars ++ [ctx.claude] ++ flags ++ ["go #{name}"]
    command = "exec " <> Enum.map_join(words, " ", &"'#{&1}'")
    size = ["-x", "200", "-y", "50"]
    {_, 0} = tmux(ctx, ["new-session", "-d", "-s", name] ++ size ++ ["-c", work, command])
  end

  defp type_line!(ctx, name, text) do
    {_, 0} = tmux(ctx, ["send-keys", "-t", "=#{name}:", "-l", text])
    key!(ctx, name, "Enter")
  end

  defp key!(ctx, name, key), do: {_, 0} = tmux(ctx, ["send-keys", "-t", "=#{name}:", key])

  defp tmux(ctx, args) do
    args = ["-S", Path.join(ctx.home, "tmux.sock") | args]
    System.cmd(TestHost.program!(:tmux), args, env: unset(), stderr_to_stdout: true)
  end

  # Ends the test's own tmux server, and with it each session's CLI.
  defp end_tmux(ctx) do
    if File.exists?(Path.join(ctx.home, "tmux.sock")), do: tmux(ctx, ["kill-server"])
  end

  defp unset do
    for {key, _} <- System.get_env(),
        String.starts_with?(key, ["CLAUDE", "ANTHROPIC", "TMUX"]),
        do: {key, nil}
  end
end
