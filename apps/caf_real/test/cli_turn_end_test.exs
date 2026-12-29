defmodule CodingAgentFramework.Cli.TurnEndTest do
  # Which hooks say that a turn ended whose call was refused, and whether one of them is posted
  # while the main agent's permission menu stands (F-1011), on the pinned CLI against the scripted
  # model. Each case is a session of its own, whose `Bash` call draws a menu:
  #
  # - `esc`, `no`: Escape, or No, at the menu; then a new prompt, whose call draws a menu too.
  # - `queued`, `queued_esc`: a prompt typed while the model answers, so it is queued before the menu
  #   is drawn; then Yes, or Escape.
  # - `between`, `between_esc`: a prompt typed after the call's `PreToolUse` and before its menu, while
  #   that hook holds the call, as `Intake` does; then Yes, or Escape.
  # - `task`, `task_esc`: a background command that ends while the menu stands; then Yes, or Escape.
  # - `sub`: the call of a background subagent, whose menu stands after the main agent's turn ended;
  #   then Yes.
  # - `typed`: text typed at the menu, then Enter.
  # - `agent`: a background subagent that ends while the main agent's menu stands; then Yes.
  # - `compact`: Yes, and Claude Code compacts by itself before the turn's next call.
  # - `slash`: `/compact` typed while the model answers; then Yes.
  # - `resume`: the program ends while the menu stands, and the session is continued.
  # - `stream`: no pane; the call asks its host, and a message is written before the host answers.
  #
  # Command hooks keep each body as posted, in order, and answer nothing, but for the background
  # command, which they allow. A step that does not come within its bound is recorded, not failed.
  # Tagged `cli: :record`; `CAF_CLAUDE=<path>` runs another release than the one devenv pins:
  #
  #     CAF_CLI_RECORDS=<absolute dir> mix test --only cli:record apps/caf_real/test/cli_turn_end_test.exs
  use CodingAgentFramework.CliCase, async: false

  alias CodingAgentFramework.{ScriptedApi, TestHost}

  @events ~w(UserPromptSubmit PreToolUse PostToolUse PostToolUseFailure PermissionDenied
             PermissionRequest PostToolBatch Notification SubagentStop Stop StopFailure
             SessionStart SessionEnd PreCompact PostCompact)
  @cases ~w(esc no queued queued_esc between between_esc task task_esc sub typed agent compact
            slash resume)
  # Tokens over the window the `compact` case sets, so its next request compacts.
  @window 100_000
  @full 290_000
  # How long a menu is left standing for a hook that should not come: Claude Code's own time.
  @subject_quiet 20_000
  @menu "Do you want to proceed?"

  @tag cli: :record, timeout: 3_000_000
  test "what is posted at a refused call's end, and while a menu stands" do
    # A compaction's summary names the step the turn goes on with.
    summaries = for name <- ~w(compact slash), do: {:text, "<summary>go #{name}-2</summary>"}
    home = start_cli_home!(&script/1, compact: summaries)
    ctx = Map.merge(home, %{project: "f1011", main: "esc"})
    on_exit(fn -> end_tmux(ctx) end)

    if keep = System.get_env("CAF_CLI_RECORDS") do
      on_exit(fn ->
        File.mkdir_p!(keep)
        for dir <- ~w(hooks), do: File.cp_r(Path.join(home.home, dir), Path.join(keep, dir))
        File.cp_r(records_dir(ctx), Path.join(keep, "records"))
      end)
    end

    {version, 0} = System.cmd(ctx.claude, ["--version"], env: unset())
    IO.puts("\nrecorded on #{String.trim(version)}")
    works = for name <- ["stream" | @cases], do: Path.join([ctx.home, "work", name])
    trust!(ctx, works)

    # `CAF_CASES=<names>` runs those alone and prints their screens whole: a run on another host
    # leaves its records there, and only its log comes back.
    if only = System.get_env("CAF_CASES") do
      for name <- String.split(only, ","), true = name in @cases, do: interactive(ctx, name)

      for file <- Enum.sort(File.ls!(records_dir(ctx))) do
        whole = File.read!(Path.join(records_dir(ctx), file))
        IO.puts("file #{file} #{Base.encode64(:zlib.gzip(whole))}")
      end
    else
      lines = for name <- @cases, do: interactive(ctx, name)
      record(ctx, "summary", Enum.join([version | lines] ++ [stream(ctx)], "\n\n"))
    end
  end

  defp script(home) do
    later = for name <- @cases, do: {"#{name}-2", [touch(home, "#{name}-2"), {:text, "Done."}]}

    first =
      for name <- ["stream" | @cases] do
        case name do
          held when held in ~w(queued queued_esc slash) ->
            {name, [{:hold, 120_000, touch(home, name)}, {:text, "Done."}]}

          "agent" ->
            {name, [agent(name), touch(home, name), {:text, "Done."}]}

          # Claude Code compacts no conversation of one round.
          "compact" ->
            {name, [echo(), echo(), {:usage, @full, touch(home, name)}, {:text, "Done."}]}

          "sub" ->
            {name, [agent(name), {:text, "Parked."}]}

          "task" <> _ ->
            {name, [background(home, name), touch(home, name), {:text, "Done."}]}

          _ ->
            {name, [touch(home, name), {:text, "Done."}]}
        end
      end

    again = touch(home, "compact-2")

    own = %{
      "stream-2" => [{:text, "Taken."}],
      "agent-2" => [{:hold, 120_000, {:text, "Sub done."}}],
      "compact-2" => [again, again, again, again, {:text, "Done."}]
    }

    Map.merge(Map.new(first ++ later), own)
  end

  defp echo, do: {:tool, "Bash", %{"command" => "echo one", "description" => "Print one word"}}

  defp touch(home, name) do
    path = Path.join([home, "work", "#{name}-ran"])
    {:tool, "Bash", %{"command" => "touch '#{path}'", "description" => "Touch a file"}}
  end

  defp agent(name) do
    {:tool, "Agent",
     %{
       "description" => "Work of #{name}",
       "prompt" => "go #{name}-2",
       "subagent_type" => "general-purpose",
       "run_in_background" => true
     }}
  end

  defp background(home, name) do
    command = "'#{TestHost.program!(:cat)}' '#{fifo(home, name)}'"
    input = %{"command" => command, "description" => "Wait", "run_in_background" => true}
    {:tool, "Bash", input}
  end

  defp fifo(home, name), do: Path.join([home, "work", "#{name}.fifo"])

  defp interactive(ctx, name) do
    if String.starts_with?(name, ["task", "between"]) do
      File.mkdir_p!(Path.join(ctx.home, "work"))
      {_, 0} = System.cmd("mkfifo", [fifo(ctx.home, name)])
    end

    start!(ctx, name)

    if name in ~w(queued queued_esc slash) do
      true = come(ctx, name, 60_000, fn -> count(ctx, name, "UserPromptSubmit") == 1 end)
      typed = prompt!(ctx, name, if(name == "slash", do: "/compact", else: "go #{name}-2"))
      told(ctx, name, "typed while the model answers: #{typed}")
      held = come(ctx, name, 30_000, fn -> ScriptedApi.release(ctx.api) > 0 end)
      told(ctx, name, "the model's answer went on: #{held}")
    end

    if String.starts_with?(name, "between") do
      true = come(ctx, name, 60_000, fn -> count(ctx, name, "PreToolUse") == 1 end)
      typed = prompt!(ctx, name)
      come(ctx, name, 10_000, fn -> count(ctx, name, "UserPromptSubmit") == 2 end)
      told(ctx, name, "typed while the hook holds the call: #{typed}")
      told(ctx, name, "the hook answered: #{over(ctx, name)}")
    end

    told(ctx, name, "the menu came: #{came?(ctx, name)}")

    if String.starts_with?(name, "task"),
      do: told(ctx, name, "the background command ended: #{over(ctx, name)}")

    if name == "typed", do: key!(ctx, name, ["-l", "and then"])

    if name == "agent" do
      held = come(ctx, name, 30_000, fn -> ScriptedApi.release(ctx.api) > 0 end)
      told(ctx, name, "the subagent's answer went on: #{held}")
    end

    quiet(ctx, name)
    told(ctx, name, "the menu stood; still there: #{menu?(ctx, name)}")
    if name == "resume", do: continued(ctx, name), else: answered(ctx, name)
  end

  defp continued(ctx, name) do
    {_, 0} = tmux(ctx, ["kill-session", "-t", "=#{name}"])
    start!(ctx, name, ["--continue"], "go #{name}-2")
    told(ctx, name, "continued; its menu came: #{came?(ctx, name)}")
    quiet(ctx, name)
    told(ctx, name, "left alone")
  end

  defp answered(ctx, name) do
    if name == "no", do: mark_no(ctx, name, 4)
    key = if String.ends_with?(name, "esc"), do: "Escape", else: "Enter"
    key!(ctx, name, [key])
    gone = come(ctx, name, 15_000, fn -> not menu?(ctx, name) end)
    told(ctx, name, "answered #{key}; gone: #{inspect(gone)}")

    if name in ["esc", "no"] do
      quiet(ctx, name)
      told(ctx, name, "left alone")
      told(ctx, name, "a new prompt: #{prompt!(ctx, name)}")
      told(ctx, name, "its menu came: #{came?(ctx, name)}")
    else
      told(ctx, name, "another menu came: #{came?(ctx, name)}")
      quiet(ctx, name)
      told(ctx, name, "left alone")
    end
  end

  # Writes a line to the case's fifo, which ends its command or its hook. The write waits for the
  # reader.
  defp over(ctx, name) do
    write = Task.async(fn -> File.write(fifo(ctx.home, name), "over\n") end)
    wrote = Task.yield(write, TestHost.scaled(15_000)) || Task.shutdown(write, :brutal_kill)
    wrote == {:ok, :ok}
  end

  # Moves the marker down until it is on No.
  defp mark_no(_ctx, _name, 0), do: false

  defp mark_no(ctx, name, left) do
    marked = fn -> List.first(Regex.run(~r/❯ *\d\. .*/u, capture(ctx, name)) || [""]) end
    was = marked.()

    if was =~ ~r/\d\. No/ do
      true
    else
      key!(ctx, name, ["Down"])
      come(ctx, name, 10_000, fn -> marked.() != was end)
      mark_no(ctx, name, left - 1)
    end
  end

  # Types the case's second prompt, and says whether it was shown before its Enter.
  defp prompt!(ctx, name), do: prompt!(ctx, name, "go #{name}-2")

  defp prompt!(ctx, name, text) do
    key!(ctx, name, ["-l", text])
    shown = come(ctx, name, 15_000, fn -> capture(ctx, name) =~ text end)
    key!(ctx, name, ["Enter"])
    shown == true
  end

  # A headless run whose host is asked for the call, and writes a message before it answers.
  defp stream(ctx) do
    name = "stream"
    work = Path.join([ctx.home, "work", name])
    File.mkdir_p!(work)
    File.mkdir_p!(cli_home(ctx))

    flags =
      ~w(-p --input-format stream-json --output-format stream-json --verbose) ++
        ~w(--permission-mode default --permission-prompt-tool stdio --settings) ++
        [settings!(ctx, name)]

    port =
      Port.open({:spawn_executable, ctx.claude}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        args: flags,
        cd: work,
        env:
          for({key, nil} <- unset(), do: {String.to_charlist(key), false}) ++
            for({key, value} <- vars(ctx), do: {to_charlist(key), to_charlist(value)})
      ])

    say(port, %{type: "user", message: %{role: "user", content: "go stream"}})

    case line(port, &(&1["type"] == "control_request")) do
      %{"request_id" => id} ->
        told(ctx, name, "the host is asked")
        say(port, %{type: "user", message: %{role: "user", content: "go stream-2"}})
        quiet(ctx, name, false)
        told(ctx, name, "a message was written, and the host has not answered")
        answer = %{behavior: "deny", message: "Not this one."}
        response = %{subtype: "success", request_id: id, response: answer}
        say(port, %{type: "control_response", response: response})
        line(port, &(&1["type"] == "result"))
        quiet(ctx, name, false)

      nil ->
        :ok
    end

    Port.close(port)
    told(ctx, name, "the host said no")
  end

  defp say(port, message), do: Port.command(port, JSON.encode!(message) <> "\n")

  # The first line `check` takes, or nil at the bound or the program's end.
  defp line(port, check) do
    receive do
      {^port, {:data, {_, line}}} ->
        case JSON.decode(line) do
          {:ok, %{} = event} -> if check.(event), do: event, else: line(port, check)
          _ -> line(port, check)
        end

      {^port, {:exit_status, _}} ->
        nil
    after
      TestHost.scaled(60_000) -> nil
    end
  end

  # What was posted so far, printed at once and kept: the run on another host leaves its log alone.
  defp told(ctx, name, step) do
    text = "#{name}: #{step}\n  posted: #{Enum.join(events(ctx, name), ", ")}"
    IO.puts(text <> if(name == "stream", do: "", else: "\n" <> drawn(ctx, name)))

    # Named by the step too: two steps may come with no post between them.
    what = step |> String.replace(~r/[^A-Za-z]+/, "-") |> String.slice(0, 40)

    if name != "stream",
      do: record_screen!(ctx, name, "#{name}-#{length(events(ctx, name))}-#{what}", step)

    text
  end

  # Leaves the session alone for the time a hook that comes by itself would need. It ends early for
  # a prompt or a turn's end, which is what the case looks for.
  defp quiet(ctx, name, pane? \\ true) do
    ends = fn -> Enum.count(events(ctx, name), &(&1 =~ ~r/^(UserPromptSubmit|Stop)/)) end
    had = ends.()

    TestHost.await_or_timeout(
      fn ->
        if pane?, do: capture(ctx, name)
        if ends.() > had, do: {:ok, true}, else: {:not_yet, nil}
      end,
      @subject_quiet
    )
  end

  defp menu?(ctx, name), do: capture(ctx, name) =~ @menu

  defp came?(ctx, name), do: come(ctx, name, 30_000, fn -> menu?(ctx, name) end) == true

  defp come(ctx, name, ms, check) do
    case TestHost.await_or_timeout(
           fn ->
             capture(ctx, name)
             if check.(), do: {:ok, true}, else: {:not_yet, nil}
           end,
           TestHost.scaled(ms)
         ) do
      {:ok, true} -> true
      _ -> nil
    end
  end

  defp count(ctx, name, event),
    do: Enum.count(events(ctx, name), &String.starts_with?(&1, event))

  # The pane's last lines that are not blank.
  defp drawn(ctx, name) do
    capture(ctx, name)
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.take(-14)
    |> Enum.map_join("\n", &("     | " <> String.slice(&1, 0, 150)))
  end

  # Each hook posted, oldest first: the event, its tool, notification or prompt, the ms since the
  # first, and the first characters of the ids it carries.
  defp events(ctx, name) do
    dir = hook_dir(ctx, name)

    files = dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.sort()
    at = fn file -> file |> String.split("-") |> hd() |> String.to_integer() end

    for file <- files do
      body = JSON.decode!(File.read!(Path.join(dir, file)))
      named = ~w(tool_name notification_type prompt source trigger reason)
      said = Enum.find_value(named, &body[&1])
      said = said && String.slice(String.replace(said, ~r/\s+/, " "), 0, 40)

      ids =
        for key <- ~w(prompt_id tool_use_id agent_id),
            id = body[key],
            do: " #{hd(String.split(key, "_"))}=#{String.slice(id, -4, 4)}"

      "#{body["hook_event_name"]}:#{said} +#{at.(file) - at.(hd(files))}#{ids}"
    end
  end

  defp hook_dir(ctx, name), do: Path.join([ctx.home, "hooks", name])

  # One script for every event, kept in the session's own settings file.
  defp settings!(ctx, name) do
    dir = hook_dir(ctx, name)
    File.mkdir_p!(dir)
    [cat, mv] = for p <- [:cat, :mv], do: TestHost.program!(p)
    date = System.find_executable("date")
    held = if String.starts_with?(name, "between"), do: fifo(ctx.home, name), else: "/none"

    allow =
      JSON.encode!(%{
        hookSpecificOutput: %{hookEventName: "PreToolUse", permissionDecision: "allow"}
      })

    script = """
    #!#{TestHost.program!(:sh)}
    body=$('#{cat}')
    event=$1
    file='#{dir}'/$('#{date}' +%s%3N)-$event.$$
    printf '%s' "$body" > "$file.tmp"
    '#{mv}' "$file.tmp" "$file.json"
    case "$event:$body" in
      PreToolUse:*'"run_in_background":true'*) echo '#{allow}' ;;
      PreToolUse:*'/#{name}-ran'*) [ ! -p '#{held}' ] || '#{cat}' '#{held}' > '#{dir}/held' ;;
    esac
    """

    path = Path.join(dir, "hook.sh")
    File.write!(path, script)
    File.chmod!(path, 0o755)

    hooks =
      Map.new(@events, fn event ->
        command = %{"type" => "command", "command" => "'#{path}' #{event}", "timeout" => 300}
        {event, [%{"hooks" => [command]}]}
      end)

    settings = Path.join(dir, "settings")
    window = if name == "compact", do: %{"autoCompactWindow" => @window}, else: %{}
    File.write!(settings, JSON.encode!(Map.put(window, "hooks", hooks)))
    settings
  end

  defp vars(ctx) do
    [
      {"HOME", cli_home(ctx)},
      {"CLAUDE_CONFIG_DIR", config_dir(ctx, "one")},
      {"DISABLE_AUTOUPDATER", "1"}
    ]
  end

  # Starts the CLI in tmux session `name` of the test's own server.
  defp start!(ctx, name, more \\ [], prompt \\ nil) do
    work = Path.join([ctx.home, "work", name])
    File.mkdir_p!(work)
    File.mkdir_p!(cli_home(ctx))
    vars = for {key, value} <- vars(ctx), do: "#{key}=#{value}"
    # In auto mode a dialog about its check would stand before the menu.
    flags = ["--permission-mode", "default", "--settings", settings!(ctx, name)]

    words =
      [TestHost.program!(:env)] ++
        vars ++ [ctx.claude] ++ flags ++ more ++ [prompt || "go #{name}"]

    command = "exec " <> Enum.map_join(words, " ", &"'#{&1}'")
    size = ["-x", "200", "-y", "50"]
    {_, 0} = tmux(ctx, ["new-session", "-d", "-s", name] ++ size ++ ["-c", work, command])
  end

  # Every folder is trusted before any session starts: a session that runs writes the file again
  # from what it read.
  defp trust!(ctx, works) do
    path = Path.join(config_dir(ctx, "one"), ".claude.json")
    json = JSON.decode!(File.read!(path))
    trusted = Map.new(works, &{&1, %{"hasTrustDialogAccepted" => true}})
    projects = Map.merge(json["projects"] || %{}, trusted)
    File.write!(path, JSON.encode!(Map.put(json, "projects", projects)))
  end

  defp key!(ctx, name, keys), do: {_, 0} = tmux(ctx, ["send-keys", "-t", "=#{name}:" | keys])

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
