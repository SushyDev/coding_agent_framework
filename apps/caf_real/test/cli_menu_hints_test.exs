defmodule CodingAgentFramework.Cli.MenuHintsTest do
  # What a permission menu's last line holds, on the pinned CLI against the scripted model
  # (F-993). Each Bash call in the default permission mode draws the menu "Do you want to
  # proceed?". Claude Code builds its last line from hints: the cancel, "tab to amend" while an
  # option that takes a comment is marked and its comment is not being typed, and, for a call of
  # a subagent that runs in the background, the hint that stops background agents. The cases,
  # each in a session, pane size and folder of its own:
  #
  # - `plain`: the session's own call. The marker on each option, then Tab on Yes, a comment
  #   typed, and Escape. `plain_no`: Tab on the last option, a comment typed, and Escape.
  # - `hook`: the same call, which a PreToolUse hook answers `ask` with a reason, as caf's hook
  #   does when a person is to decide. The marker on each option, then Tab on Yes.
  # - `sub` and `hook_sub`: the call made by a subagent the session started in the background,
  #   with no hook and with the hook. The marker on each option. `sub_again`: then the key that
  #   stops background agents, pressed once, which changes its hint.
  # - `small_plain` and `small_sub`: 60 columns wide, so a line wider than the pane is cut or
  #   wrapped; `tiny_sub`: 50 columns and 16 rows, for a frame fitted to a small pane. The marker
  #   on each option.
  #
  # Every screen is read from the pane once the marker shows where it was sent, or, after any
  # other key, once the pane changed. Each case ends with Escape until no menu is shown, which
  # refuses the call. Each file is named `f993-<case>-<what>`.
  #
  # Tagged `cli: :record`, as F-813's recording: `mix test.cli` leaves it out, and it runs only by
  # `mix test <this file> --only cli:record`, against the pinned CLI, or another release by
  # `CAF_CLAUDE`. With `CAF_CLI_RECORDS` set, the records folder is copied there at the end.
  use CodingAgentFramework.CliCase, async: false

  alias CodingAgentFramework.TestHost

  @touch {:tool, "Bash", %{"command" => "touch ran", "description" => "Touch a file"}}
  @agent {:tool, "Agent",
          %{
            "description" => "Touch in background",
            "prompt" => "go work",
            "subagent_type" => "general-purpose",
            "run_in_background" => true
          }}
  @ask ~s({"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask",) <>
         ~s("permissionDecisionReason":"A person decides"}})
  @header "Do you want to proceed?"
  @option ~r/^\s*(❯)?\s*(\d+)\.\s+(.*?)\s*$/u

  # name, columns, rows, whether the hook asks, whether a background subagent makes the call,
  # and what is done once the marker was on each option.
  @cases [
    {"plain", 200, 50, false, false, {:amend, :first}},
    {"plain_no", 200, 50, false, false, {:amend, :last}},
    {"hook", 200, 50, true, false, {:amend, :first}},
    {"sub", 200, 50, false, true, nil},
    {"hook_sub", 200, 50, true, true, nil},
    {"sub_again", 200, 50, false, true, :again},
    {"small_plain", 60, 40, false, false, nil},
    {"small_sub", 60, 40, false, true, nil},
    {"tiny_sub", 50, 16, false, true, nil}
  ]

  @tag cli: :record
  test "the last line of a permission menu, by option, caller and pane size" do
    script =
      for {name, _, _, _, sub, _} <- @cases,
          into: %{"work" => [@touch, {:text, "Done."}]},
          do: {name, [if(sub, do: @agent, else: @touch), {:text, "Done."}]}

    home = start_cli_home!(script)
    ctx = Map.merge(home, %{project: "f993", main: "plain"})
    on_exit(fn -> end_tmux(ctx) end)

    if keep = System.get_env("CAF_CLI_RECORDS"),
      do: on_exit(fn -> File.cp_r(records_dir(ctx), keep) end)

    settings = Path.join(ctx.home, "ask.json")
    hook = %{type: "command", command: "printf '%s' '#{@ask}'"}

    File.write!(
      settings,
      JSON.encode!(%{hooks: %{PreToolUse: [%{matcher: "Bash", hooks: [hook]}]}})
    )

    trust!(ctx, for({name, _, _, _, _, _} <- @cases, do: Path.join([ctx.home, "work", name])))

    {version, 0} = System.cmd(ctx.claude, ["--version"], env: unset())
    record(ctx, "version", version)

    lines =
      for {name, columns, rows, ask, _, then} <- @cases do
        size = %{columns: columns, rows: rows, settings: if(ask, do: settings)}
        recorded(ctx, name, size, then)
      end

    summary = Enum.join(lines, "\n")
    record(ctx, "summary", summary)
    IO.puts("\nF-993 recorded on #{String.trim(version)}:\n#{summary}")
  end

  defp recorded(ctx, name, size, then) do
    step(name, fn ->
      menu = open!(ctx, name, size)
      n = length(menu.options)
      marked = markers(ctx, name, n)

      amended =
        case then do
          {:amend, at} -> amend(ctx, name, if(at == :first, do: 1, else: n))
          :again -> again(ctx, name)
          nil -> ""
        end

      leave!(ctx, name, 3)
      "#{name}: #{n} options; #{marked}#{amended}"
    end)
  end

  # Records the menu with the marker on each option, Down one at a time, and answers each
  # option's last line.
  defp markers(ctx, name, n) do
    record_screen!(ctx, name, "#{name}-marker-1", "")
    first = last(capture(ctx, name))

    rest =
      for k <- 2..n//1 do
        key!(ctx, name, ["Down"])
        screen = marker!(ctx, name, k)
        record_screen!(ctx, name, "#{name}-marker-#{k}", "")
        last(screen)
      end

    [first | rest]
    |> Enum.with_index(1)
    |> Enum.map_join("; ", fn {line, k} -> "#{k}: #{line}" end)
  end

  # From the marker on the last option, moves it to option `k`, then Tab, a comment, and Escape.
  defp amend(ctx, name, k) do
    for _ <- k..(length(menu(capture(ctx, name)).options) - 1)//1, do: key!(ctx, name, ["Up"])
    marker!(ctx, name, k)
    tab = keyed!(ctx, name, ["Tab"], "#{name}-tab")
    typed = keyed!(ctx, name, ["-l", "only here"], "#{name}-typed")
    escaped = keyed!(ctx, name, ["Escape"], "#{name}-escape")

    "\n  Tab on #{k}: #{option(tab, k)} / #{last(tab)}" <>
      "\n  typed: #{option(typed, k)} / #{last(typed)}" <>
      "\n  Escape: #{option(escaped, k)} / #{last(escaped)}"
  end

  # The default key that stops background agents, once: Claude Code asks for it again first.
  defp again(ctx, name) do
    pressed = keyed!(ctx, name, ["C-x", "C-k"], "#{name}-again")
    "\n  ctrl+x ctrl+k once: #{last(pressed)}"
  end

  # Sends `keys`, waits for the pane to change, records it as `what`, and answers it.
  defp keyed!(ctx, name, keys, what) do
    before = capture(ctx, name)
    key!(ctx, name, keys)

    screen =
      await!(
        ctx,
        "#{name}'s pane after #{inspect(keys)}",
        fn ->
          s = capture(ctx, name)
          if s != before, do: {:ok, s}, else: {:not_yet, :same}
        end,
        30_000,
        name
      )

    record_screen!(ctx, name, what, "after #{inspect(keys)}")
    screen
  end

  # Escape, then a wait for no menu, at most `tries` times: an Escape may first close a comment.
  defp leave!(ctx, name, tries) do
    key!(ctx, name, ["Escape"])

    gone =
      TestHost.await_or_timeout(
        fn ->
          if menu(capture(ctx, name)) == nil, do: {:ok, :gone}, else: {:not_yet, :shown}
        end,
        TestHost.scaled(10_000)
      )

    case gone do
      {:ok, :gone} -> :gone
      _ when tries > 1 -> leave!(ctx, name, tries - 1)
      other -> flunk("#{name}'s menu still shown after Escape: #{inspect(other)}")
    end
  end

  defp option(screen, k) do
    case menu(screen) do
      %{options: options} -> options |> List.keyfind(k, 0, {k, nil}) |> elem(1) |> inspect()
      nil -> "no menu"
    end
  end

  # Starts session `name` and waits for its menu with the marker on option 1.
  defp open!(ctx, name, size) do
    start!(ctx, name, size)
    menu = await!(ctx, "#{name}'s menu", fn -> shown(capture(ctx, name)) end, 180_000, name)
    assert menu.marker == 1, "#{name}: the marker starts on option #{menu.marker}"
    assert length(menu.options) >= 2, "#{name}: the options are #{inspect(menu.options)}"
    menu
  end

  defp shown(screen) do
    case menu(screen) do
      %{marker: m} = menu when is_integer(m) -> {:ok, menu}
      other -> {:not_yet, other}
    end
  end

  defp marker!(ctx, name, k) do
    await!(
      ctx,
      "#{name}'s marker on option #{k}",
      fn ->
        screen = capture(ctx, name)
        if match?(%{marker: ^k}, menu(screen)), do: {:ok, screen}, else: {:not_yet, :moving}
      end,
      30_000,
      name
    )
  end

  # The menu under its header, `%{marker:, options:}`, or nil when none is shown. Its options are
  # the numbered lines before the first blank line; a wrapped option's further lines are skipped.
  defp menu(screen) do
    case String.split(screen, @header, parts: 2) do
      [_, below] ->
        rows =
          below
          |> String.split("\n")
          |> Enum.drop(1)
          |> Enum.take_while(&(String.trim(&1) != ""))
          |> Enum.map(&Regex.run(@option, &1, capture: :all_but_first))
          |> Enum.reject(&is_nil/1)

        marker = Enum.find_value(rows, fn [m, n, _] -> if m == "❯", do: String.to_integer(n) end)
        %{marker: marker, options: Enum.map(rows, fn [_, n, l] -> {String.to_integer(n), l} end)}

      _ ->
        nil
    end
  end

  # The pane's last line that is not blank.
  defp last(screen) do
    screen
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) == ""))
    |> List.last()
    |> inspect()
  end

  # Starts the CLI in tmux session `name`, at `size`, in a folder of its own that
  # account `one` trusts, in the default permission mode, with `size.settings` when given, on
  # `go <name>`.
  defp start!(ctx, name, size) do
    work = Path.join([ctx.home, "work", name])
    File.mkdir_p!(work)

    vars = [
      "HOME=#{cli_home(ctx)}",
      "CLAUDE_CONFIG_DIR=#{config_dir(ctx, "one")}",
      "DISABLE_AUTOUPDATER=1"
    ]

    settings = if size.settings, do: ["--settings", size.settings], else: []
    flags = ["--permission-mode", "default"] ++ settings
    words = [TestHost.program!(:env)] ++ vars ++ [ctx.claude] ++ flags ++ ["go #{name}"]
    command = "exec " <> Enum.map_join(words, " ", &"'#{&1}'")
    File.mkdir_p!(cli_home(ctx))
    dims = ["-x", "#{size.columns}", "-y", "#{size.rows}"]
    {_, 0} = tmux(ctx, ["new-session", "-d", "-s", name] ++ dims ++ ["-c", work, command])
    work
  end

  # Marks every case's folder trusted at once, before any session starts: a session that runs
  # writes the file again from what it read, so a folder added later can be lost (2.1.322).
  defp trust!(ctx, works) do
    path = Path.join(config_dir(ctx, "one"), ".claude.json")
    json = JSON.decode!(File.read!(path))
    trusted = Map.new(works, &{&1, %{"hasTrustDialogAccepted" => true}})
    projects = Map.merge(json["projects"] || %{}, trusted)
    File.write!(path, JSON.encode!(Map.put(json, "projects", projects)))
  end

  defp key!(ctx, name, keys) do
    {_, 0} = tmux(ctx, ["send-keys", "-t", "=#{name}:" | keys])
    :sent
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
