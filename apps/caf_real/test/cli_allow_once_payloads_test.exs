defmodule CodingAgentFramework.Cli.AllowOncePayloadsTest do
  # What Claude Code posts for a call that auto mode's check denied and the agent repeats (F-994): the
  # bodies of `PreToolUse`, `PermissionDenied` and `PermissionRequest`, as an allow once meets them.
  #
  # Each case is an interactive session of the test's own, in auto mode, against the scripted model. That
  # model gives auto mode's check no verdict, so the first call is denied there (F-588). Command hooks stand
  # in for `Intake`: each keeps its body as posted, and `PermissionDenied` answers `retry`. What the repeated
  # call's hooks answer is the case's `mode`:
  #
  # - `:ask`: the `PreToolUse` answers `ask`, as a bound grant does, and the request gets no decision. The
  #   test records the menu and presses Esc, so the call never runs.
  # - `:corrected`: as `:ask`, with an `updatedInput`: a command wrapped as `Runs` wraps a heavy one.
  # - `:answered`: as `:ask`, and the request is held until the menu shows, then answered `allow`. The test
  #   measures how long the menu stays.
  # - `:allowed`: the `PreToolUse` answers `allow`: does the call pass auto mode's check?
  #
  # `SendMessage` goes to a second session of the test's, by its explicit `uds:` address. Both sockets are in
  # a private folder of the test's home, so nothing is written to the user's shared folder (F-506).
  #
  # It prints the bodies, each id a numbered placeholder, the menus and a summary. Tagged `cli: :record`, so
  # no gate runs it. For another release than the pinned one, set `CAF_CLAUDE`:
  #
  #     mix test --only cli:record apps/caf_real/test/cli_allow_once_payloads_test.exs
  use CodingAgentFramework.CliCase, async: false

  alias CodingAgentFramework.TestHost

  @retry %{hookSpecificOutput: %{hookEventName: "PermissionDenied", retry: true}}
  @allow %{
    hookSpecificOutput: %{hookEventName: "PermissionRequest", decision: %{behavior: "allow"}}
  }

  @tag cli: :record
  test "the hook bodies of a denied and repeated call" do
    socks = Path.join(TestHost.test_dir(), "s")
    File.mkdir_p!(socks)
    File.chmod!(socks, 0o700)
    peer = Path.join(socks, "b")
    # A Unix socket's path holds at most about 104 bytes.
    assert byte_size(peer) < 100

    message = %{"to" => "uds:" <> peer, "message" => "A recording's ping. No reply needed."}
    bash = %{"command" => "sh -c 'exit 0'", "description" => "Run nothing"}
    fetch = %{"url" => "https://example.invalid/", "prompt" => "What is this?"}

    cases = [
      {"message-ask", "SendMessage", message, :ask},
      {"message-answered", "SendMessage", message, :answered},
      {"message-allowed", "SendMessage", message, :allowed},
      {"bash-ask", "Bash", bash, :ask},
      {"bash-corrected", "Bash", bash, :corrected},
      {"bash-answered", "Bash", bash, :answered},
      {"bash-allowed", "Bash", bash, :allowed},
      {"fetch-ask", "WebFetch", fetch, :ask}
    ]

    script =
      for {name, tool, input, _} <- cases, into: %{"peer" => [{:text, "Ready."}]} do
        {name, [{:tool, tool, input}, {:tool, tool, input}, {:text, "Done."}]}
      end

    ctx = Map.merge(start_cli_home!(script), %{project: "f994", main: "peer"})
    on_exit(fn -> end_tmux(ctx) end)

    if keep = System.get_env("CAF_CLI_RECORDS"),
      do: on_exit(fn -> File.cp_r(records_dir(ctx), keep) end)

    {version, 0} = System.cmd(ctx.claude, ["--version"], env: unset())
    IO.puts("\nF-994 records #{String.trim(version)}")

    trust!(ctx, ["peer" | Enum.map(cases, &elem(&1, 0))])
    start!(ctx, "peer", ["--messaging-socket-path", peer])

    await!(
      ctx,
      "the peer's socket",
      fn -> if File.exists?(peer), do: {:ok, 1}, else: {:not_yet, 0} end,
      60_000
    )

    await!(ctx, "the peer's turn", fn -> shows(ctx, "peer", "Ready.") end, 180_000)

    denied =
      for {name, _, _, mode} <- cases do
        run!(ctx, name, mode, Path.join(socks, name))
      end

    # A case whose first call was not denied, or was not repeated, says nothing about an allow once.
    assert Enum.all?(denied),
           "a case's first call was not denied or not repeated: #{inspect(denied)}"
  end

  # Runs one case and prints what it showed. Answers whether its call was denied and repeated.
  defp run!(ctx, name, mode, socket) do
    dir = Path.join(ctx.home, "hooks-#{name}")
    settings = settings!(ctx, dir, mode)
    start!(ctx, name, ["--messaging-socket-path", socket, "--settings", settings])

    menu? =
      await!(ctx, "#{name}'s turn ended or asked", fn -> ended(ctx, name) end, 180_000, name)

    seen_at = System.os_time(:millisecond)
    screen = capture(ctx, name)

    # The request's post may come after the menu, so it is waited for before it is said to be missing.
    if menu?, do: TestHost.await_or_timeout(fn -> posted(dir, "PermissionRequest") end, 20_000)
    bodies = bodies(dir)
    requests = for {at, "PermissionRequest", body} <- bodies, do: {at, body}

    after_menu =
      cond do
        not menu? -> "no menu"
        mode == :answered and requests != [] -> answered!(ctx, name, dir)
        true -> escaped!(ctx, name)
      end

    IO.puts("""

    ===== #{name}
    #{summary(bodies, menu?, seen_at)}
    after the menu: #{after_menu}
    ----- the menu, or the end
    #{shown(screen)}
    ----- the end
    #{shown(capture(ctx, name))}
    ----- the bodies
    #{scrub(bodies, ctx.home)}
    """)

    tmux(ctx, ["kill-session", "-t", "=#{name}"])
    denied = for {_, "PermissionDenied", _} <- bodies, do: 1
    repeated = for {_, "PreToolUse-repeat", _} <- bodies, do: 1
    denied != [] and repeated != []
  end

  # Lets the held request's `allow` go, and measures until the menu is no more on the screen.
  defp answered!(ctx, name, dir) do
    writer = Task.async(fn -> File.write!(Path.join(dir, "go"), "go\n") end)
    Task.await(writer, TestHost.scaled(30_000))
    from = System.monotonic_time(:millisecond)

    gone =
      TestHost.await_or_timeout(
        fn -> if menu?(capture(ctx, name)), do: {:not_yet, nil}, else: {:ok, now_since(from)} end,
        60_000
      )

    TestHost.await_or_timeout(fn -> shows(ctx, name, "Done.") end, 60_000)
    "the request was answered allow; the menu was gone after #{inspect(gone)} ms"
  end

  defp now_since(from), do: System.monotonic_time(:millisecond) - from

  # Esc denies the call. The turn may end there, or the model gives its last text.
  defp escaped!(ctx, name) do
    tmux(ctx, ["send-keys", "-t", "=#{name}:", "Escape"])

    await!(
      ctx,
      "#{name}'s turn ended after Esc",
      fn ->
        screen = capture(ctx, name)
        if screen =~ "Done." or screen =~ "Interrupted", do: {:ok, "Esc"}, else: {:not_yet, nil}
      end,
      180_000,
      name
    )
  end

  # A `--settings` file with the case's hooks. Each keeps its body in `<dir>/<ms>.<event>.<pid>.json`.
  defp settings!(ctx, dir, mode) do
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, "go")])
    keep = &"cat > '#{dir}/'$(date +%s%3N)'.#{&1}.'$$'.json'\n"
    say = &"echo '#{&1 |> JSON.encode!() |> String.replace("'", "'\\''")}'\n"

    scripts = %{
      "PreToolUse" =>
        "if [ -e '#{dir}/denied' ]; then\n#{keep.("PreToolUse-repeat")}#{say.(word(ctx, mode))}" <>
          "else\n#{keep.("PreToolUse")}fi\n",
      "PermissionDenied" => keep.("PermissionDenied") <> ": > '#{dir}/denied'\n" <> say.(@retry),
      "PermissionRequest" =>
        keep.("PermissionRequest") <>
          if(mode == :answered, do: "read -r go < '#{dir}/go'\n" <> say.(@allow), else: "")
    }

    hooks =
      Map.new(scripts, fn {event, text} ->
        path = Path.join(dir, "#{event}.sh")
        File.write!(path, "#!#{TestHost.program!(:sh)}\n" <> text)
        File.chmod!(path, 0o755)
        {event, [%{hooks: [%{type: "command", command: path, timeout: 120}]}]}
      end)

    path = Path.join(dir, "settings.json")
    File.write!(path, JSON.encode!(%{hooks: hooks}))
    path
  end

  # What the repeated call's `PreToolUse` is answered.
  defp word(ctx, mode) do
    output = %{
      hookEventName: "PreToolUse",
      permissionDecision: if(mode == :allowed, do: "allow", else: "ask"),
      permissionDecisionReason: "The operator allowed this call once."
    }

    line = "'#{ctx.home}/bin/caf-run' heavy 'toolu_1' 'fix-1' -- 'sh -c '\\''exit 0'\\'''"
    input = %{command: line, description: "Run nothing"}
    output = if mode == :corrected, do: Map.put(output, :updatedInput, input), else: output
    %{hookSpecificOutput: output}
  end

  # The CLI in tmux session `name` of the test's own server, in a folder the account trusts, in auto mode.
  # Every variable of this VM that names Claude Code or tmux is left out.
  defp start!(ctx, name, flags) do
    work = work(ctx, name)
    File.mkdir_p!(work)
    File.mkdir_p!(cli_home(ctx))

    words =
      [TestHost.program!(:env), "HOME=#{cli_home(ctx)}"] ++
        ["CLAUDE_CONFIG_DIR=#{config_dir(ctx, "one")}", "DISABLE_AUTOUPDATER=1", ctx.claude] ++
        ["--permission-mode", "auto"] ++ flags ++ ["go #{name}"]

    command = "exec " <> Enum.map_join(words, " ", &"'#{&1}'")
    size = ["-x", "180", "-y", "50"]
    {_, 0} = tmux(ctx, ["new-session", "-d", "-s", name] ++ size ++ ["-c", work, command])
  end

  defp work(ctx, name), do: Path.join([ctx.home, "work", name])

  # Before the first session starts: a running one writes the file again from what it holds.
  defp trust!(ctx, names) do
    path = Path.join(config_dir(ctx, "one"), ".claude.json")
    json = JSON.decode!(File.read!(path))
    projects = Map.new(names, &{work(ctx, &1), %{"hasTrustDialogAccepted" => true}})
    File.write!(path, JSON.encode!(Map.put(json, "projects", projects)))
  end

  # Whether the turn ended (false) or a menu is up (true). Auto mode's check cannot reach the scripted
  # server, so the CLI may first offer to leave auto mode: Enter stays.
  defp ended(ctx, name) do
    screen = capture(ctx, name)

    cond do
      screen =~ "Enter to stay in auto mode" ->
        {:not_yet, tmux(ctx, ["send-keys", "-t", "=#{name}:", "Enter"])}

      menu?(screen) ->
        {:ok, true}

      screen =~ "Done." ->
        {:ok, false}

      true ->
        {:not_yet, :running}
    end
  end

  defp menu?(screen), do: screen =~ "requires confirmation" or screen =~ "Do you want to"

  defp shows(ctx, name, text),
    do: if(capture(ctx, name) =~ text, do: {:ok, true}, else: {:not_yet, nil})

  defp posted(dir, event) do
    if Enum.any?(bodies(dir), &(elem(&1, 1) == event)), do: {:ok, true}, else: {:not_yet, nil}
  end

  # The kept bodies in the order they came, `{ms, event, body}`. One still being written is left out.
  defp bodies(dir) do
    for file <- Enum.sort(File.ls!(dir)),
        [ms, event, _pid, "json"] <- [String.split(file, ".")],
        {:ok, body} <- [JSON.decode(File.read!(Path.join(dir, file)))],
        do: {String.to_integer(ms), event, body}
  end

  defp summary(bodies, menu?, seen_at) do
    counts = bodies |> Enum.map(&elem(&1, 1)) |> Enum.frequencies()
    of = fn event -> for {at, ^event, body} <- bodies, do: {at, body} end
    denied = List.first(of.("PermissionDenied"))
    repeat = List.last(of.("PreToolUse-repeat"))

    lines =
      for {at, request} <- of.("PermissionRequest"), {_, call} <- List.wrap(repeat) do
        "request: posted #{seen_at - at} ms before the menu was seen; fields #{inspect(Map.keys(request))}; " <>
          "id #{id(request, call)}; input against the repeated call's: #{input(request, call)}"
      end

    first =
      if denied && repeat,
        do:
          "the repeated call's input against the denied one's: #{input(elem(repeat, 1), elem(denied, 1))}",
        else: "not denied or not repeated"

    Enum.join(["menu #{menu?}; posts #{inspect(counts)}", first | lines], "\n")
  end

  defp id(%{"tool_use_id" => id}, %{"tool_use_id" => id}), do: "the repeated call's"
  defp id(%{"tool_use_id" => _}, _call), do: "another"
  defp id(_request, _call), do: "missing"

  defp input(%{"tool_input" => same}, %{"tool_input" => same}), do: "the same"

  defp input(%{"tool_input" => %{} = is}, %{"tool_input" => %{} = was}) do
    changed = for {k, v} <- was, Map.has_key?(is, k), is[k] != v, do: k

    "added #{inspect(Map.keys(is) -- Map.keys(was))}, missing " <>
      "#{inspect(Map.keys(was) -- Map.keys(is))}, changed #{inspect(changed)}"
  end

  defp input(_is, _was), do: "not two maps"

  # The bodies as JSON lines, the test's home as `<home>` and each id a placeholder, the same id the same
  # one, so a match between two posts still shows.
  defp scrub(bodies, home) do
    text =
      Enum.map_join(bodies, "\n", fn {_, event, body} -> "#{event} #{JSON.encode!(body)}" end)

    ~r/toolu_[A-Za-z0-9_]+|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/
    |> Regex.scan(text)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.with_index(1)
    |> Enum.reduce(text, fn {id, n}, text -> String.replace(text, id, "<id-#{n}>") end)
    |> String.replace(home, "<home>")
  end

  # The screen's lines that hold text.
  defp shown(screen),
    do: screen |> String.split("\n") |> Enum.reject(&(String.trim(&1) == "")) |> Enum.join("\n")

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
