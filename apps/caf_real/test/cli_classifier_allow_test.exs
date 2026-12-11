defmodule CodingAgentFramework.Cli.ClassifierAllowTest do
  # Which allow forms take a call past auto mode's check on the pinned CLI (F-588). Each case
  # runs `claude -p` in auto mode in a folder of its own, against the scripted model, and the
  # model writes one file, outside the folder unless the case says inside. 2.1.322 asks a
  # server-side check about each call that reaches auto mode's check; the scripted model sends no
  # verdict, so such a call is denied there ("Auto mode is unavailable"), at the step where a
  # classifier's denial comes. A form that lets the call run decides before that step, so it lets
  # the call past the classifier too. A case reads whether the file was written and the error
  # results the model read. Run by `mix test.cli`, never by the gates.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.TestHost

  @no_check "Auto mode is unavailable: its safety check does not run for this session"

  # One scenario per case, named as the case: the model writes the case's target, and writes it
  # again after a denial when the case retries.
  setup do
    script = fn home ->
      Map.new(cases(), fn {name, opts} ->
        write = {:tool, "Write", %{file_path: target(home, name, opts), content: "note\n"}}
        times = if Keyword.has_key?(opts, :denied), do: 2, else: 1
        {Atom.to_string(name), List.duplicate(write, times) ++ [{:text, "Done."}]}
      end)
    end

    {:ok, start_cli_home!(script)}
  end

  test "a Write outside the folder: an Edit rule passes auto mode's check, a Write rule does not",
       ctx do
    results = Map.new(cases(), fn {name, opts} -> {name, measure!(ctx, name, opts)} end)

    table =
      Enum.map_join(cases(), "\n", fn {name, _} ->
        r = results[name]
        "#{name}: written=#{r.written} errors=#{inspect(r.errors)}"
      end)

    File.write!(Path.join(ctx.home, "measured.txt"), table <> "\n")
    IO.puts("\nF-588 measured on the pinned CLI:\n" <> table)

    # No allow form: the call reaches auto mode's check and is denied there.
    assert %{written: false, errors: [@no_check <> _]} = results.none
    # A `Write(//path)` rule matches no file check (the CLI's own rule check says so): the call
    # reaches auto mode's check as with no rule.
    assert %{written: false, errors: [@no_check <> _]} = results.write_rule_local
    # An `Edit(//path)` rule covers every file-editing tool and decides before auto mode's
    # check, from the watched file or from a `--settings` file.
    assert %{written: true, errors: []} = results.edit_rule_local
    assert %{written: true, errors: []} = results.edit_rule_flag
    # A write inside the working directories is allowed before the check, and
    # `additionalDirectories` makes the outside folder one of them.
    assert %{written: true, errors: []} = results.inside_cwd
    assert %{written: true, errors: []} = results.additional_directory
    # A `PreToolUse` hook's allow lets a Write run without the check.
    assert %{written: true, errors: []} = results.hook_allow
    # `retry: true` only tells the model it may retry: the retried call meets the check again.
    assert %{written: false, errors: [@no_check <> _, @no_check <> _]} = results.retry_alone
    # The operator's allow as caf makes it: the denial held, the rule written to the watched
    # file and applied, then `retry: true`. An Edit rule lets the retry run; a Write rule, as caf
    # wrote one before F-588, leaves it denied again.
    assert %{written: true, errors: [@no_check <> _]} = results.denied_edit_rule_retry

    assert %{written: false, errors: [@no_check <> _, @no_check <> _]} =
             results.denied_write_rule_retry
  end

  # Each case: `local:` the folder's `.claude/settings.local.json` at the start, `flag:` a
  # `--settings` file, `inside:` the target in the folder, `hook:` a `PreToolUse` hook's allow,
  # and `denied:` the rule (nil for none) a `PermissionDenied` hook writes to the local file
  # before it answers `retry: true`.
  defp cases do
    [
      none: [],
      write_rule_local: [local: &allow("Write", &1)],
      edit_rule_local: [local: &allow("Edit", &1)],
      edit_rule_flag: [flag: &allow("Edit", &1)],
      inside_cwd: [inside: true],
      additional_directory: [
        local: &%{"permissions" => %{"additionalDirectories" => [Path.dirname(&1)]}}
      ],
      hook_allow: [hook: true],
      retry_alone: [denied: nil],
      denied_edit_rule_retry: [denied: "Edit"],
      denied_write_rule_retry: [denied: "Write"]
    ]
  end

  # A case's target: `<home>/<case>/outside/note.txt`, or `<home>/<case>/work/note.txt` inside.
  defp target(home, name, opts) do
    folder = if opts[:inside], do: "work", else: "outside"
    Path.join([home, Atom.to_string(name), folder, "note.txt"])
  end

  # The settings of one allow rule for the target, as `Refusals.Rule` spells an absolute path.
  defp allow(tool, target), do: %{"permissions" => %{"allow" => ["#{tool}(/#{target})"]}}

  defp answer("PreToolUse"),
    do: %{
      hookSpecificOutput: %{
        hookEventName: "PreToolUse",
        permissionDecision: "allow",
        permissionDecisionReason: "F-588 hook allows"
      }
    }

  defp answer("PermissionDenied"),
    do: %{hookSpecificOutput: %{hookEventName: "PermissionDenied", retry: true}}

  # A command hook of `event` for every tool, a script in the case's folder. For
  # `PermissionDenied` with a rule, it first writes the rule's local settings and waits 4 s: the
  # CLI applies a change once the file is still for 1 s, polling every 0.5 s (F-382).
  defp hook!(root, event, rule, target) do
    script = Path.join(root, "#{event}.sh")

    write =
      if rule do
        local = Path.join([root, "work", ".claude", "settings.local.json"])
        json = JSON.encode!(allow(rule, target))
        "printf '%s' '#{json}' > '#{local}'\n'#{TestHost.program!(:sleep)}' 4\n"
      else
        ""
      end

    body = "#!#{TestHost.program!(:sh)}\ncat >/dev/null\n#{write}"
    File.write!(script, body <> "echo '#{JSON.encode!(answer(event))}'\n")
    File.chmod!(script, 0o755)
    command = [%{"type" => "command", "command" => script, "timeout" => 30}]
    %{"hooks" => %{event => [%{"matcher" => "*", "hooks" => command}]}}
  end

  # Runs one case in `<home>/<case>/work`, on its own scenario.
  defp measure!(ctx, name, opts) do
    root = Path.join(ctx.home, Atom.to_string(name))
    work = Path.join(root, "work")
    File.mkdir_p!(Path.join(work, ".claude"))
    File.mkdir_p!(Path.join(root, "outside"))
    target = target(ctx.home, name, opts)
    local = Path.join([work, ".claude", "settings.local.json"])
    if opts[:local], do: File.write!(local, JSON.encode!(opts[:local].(target)))

    flag =
      cond do
        opts[:flag] -> opts[:flag].(target)
        opts[:hook] -> hook!(root, "PreToolUse", nil, target)
        Keyword.has_key?(opts, :denied) -> hook!(root, "PermissionDenied", opts[:denied], target)
        true -> nil
      end

    args =
      if flag do
        path = Path.join(root, "flag.json")
        File.write!(path, JSON.encode!(flag))
        ["--settings", path]
      else
        []
      end

    out = claude!(ctx, work, ["-p", "go #{name}"] ++ args)
    File.write!(Path.join(root, "stream.jsonl"), out)
    %{written: File.exists?(target), errors: errors(out)}
  end

  # The text of each error tool result in the stream.
  defp errors(out) do
    for line <- String.split(out, "\n"),
        {:ok, %{"type" => "user", "message" => %{"content" => [_ | _] = blocks}}} <-
          [JSON.decode(line)],
        %{"type" => "tool_result", "is_error" => true} = block <- blocks,
        do: text(block["content"])
  end

  defp text(text) when is_binary(text), do: text
  defp text(blocks) when is_list(blocks), do: Enum.map_join(blocks, "", &(&1["text"] || ""))
  defp text(_), do: ""

  # The pinned CLI, headless and in auto mode, in `cwd`, with the test's own home and account
  # `one`'s config directory. Every variable of this VM that names Claude Code is left out, so
  # nothing reaches a config directory that is not the test's. Bounded at 180 s; past it the
  # process is killed by its own pid.
  defp claude!(ctx, cwd, args) do
    unset =
      for {key, _} <- System.get_env(),
          String.starts_with?(key, ["CLAUDE", "ANTHROPIC"]),
          do: {String.to_charlist(key), false}

    env =
      unset ++
        [
          {~c"HOME", String.to_charlist(ctx.home)},
          {~c"CLAUDE_CONFIG_DIR", String.to_charlist(config_dir(ctx, "one"))},
          {~c"DISABLE_AUTOUPDATER", ~c"1"}
        ]

    argv =
      ["-c", "exec \"$0\" \"$@\" </dev/null", ctx.claude] ++
        args ++ ["--permission-mode", "auto", "--output-format", "stream-json", "--verbose"]

    port =
      Port.open({:spawn_executable, TestHost.program!(:sh)}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: argv,
        cd: cwd,
        env: env
      ])

    collect(port, "", System.monotonic_time(:millisecond) + 180_000)
  end

  defp collect(port, acc, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} -> collect(port, acc <> data, deadline)
      {^port, {:exit_status, _}} -> acc
    after
      left ->
        with {:os_pid, pid} <- Port.info(port, :os_pid),
             do: System.cmd(TestHost.program!(:kill), ["-KILL", "#{pid}"])

        flunk("claude -p did not end within 180 s:\n#{acc}")
    end
  end
end
