defmodule CodingAgentFramework.Cli.SettingsTest do
  # Which settings reach the CLI tier's Claude Code (F-586, from F-575's new-4). Each place a
  # setting may come from gets a hook that writes its own marker in the test's directory: the
  # test's account config directory (its own), the CLI's `HOME`, and a folder above the session's
  # working directory. The hook F-575 saw is caf's own background check, which the test shows.
  # Run by `mix test.cli`, never by the gates.
  use CodingAgentFramework.CliCase, async: true

  import CodingAgentFramework.TestHost, only: [scaled: 1]
  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.Intake.Background

  # A foreground call, then F-575's background command twice: as written, which caf's own
  # `PreToolUse` check (`Intake.Background`) refuses, and as that check asks, after
  # `exec </dev/null; `. The command writes `ran-background` when it runs.
  defp background(marks),
    do: "touch '#{Path.join(marks, "ran-background")}'; timeout 5 tail -f /dev/null"

  defp script(marks) do
    background = background(marks)
    call = &%{"command" => &1, "description" => "Wait five seconds", "run_in_background" => true}

    %{
      "hooked" => [
        {:tool, "Bash", %{"command" => "true", "description" => "Run nothing"}},
        {:tool, "Bash", call.(background)},
        {:tool, "Bash", call.("exec </dev/null; " <> background)},
        {:text, "Ran."}
      ]
    }
  end

  test "only the test's own settings reach the CLI: its own hooks run, no other does" do
    marks = CodingAgentFramework.TestHost.test_dir()
    ctx = start_cli_tree!("settings", script(marks))

    # Own: the account's user settings, which caf already wrote; the hooks join its keys.
    own = Path.join(config_dir(ctx, "one"), "settings.json")
    settings = JSON.decode!(File.read!(own))
    File.write!(own, JSON.encode!(Map.put(settings, "hooks", hooks(marks, "own", true))))

    # Outside: each file under the CLI's home that holds settings when no config directory is
    # set, and a folder above the checkout. The test owns them all.
    outside = [
      {"home", [cli_home(ctx), ".claude", "settings.json"]},
      {"homelocal", [cli_home(ctx), ".claude", "settings.local.json"]},
      {"homejson", [cli_home(ctx), ".claude.json"]},
      {"above", [ctx.home, ".claude", "settings.json"]},
      {"abovelocal", [ctx.home, ".claude", "settings.local.json"]}
    ]

    for {where, parts} <- outside do
      path = Path.join(parts)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(%{hooks: hooks(marks, where, false)}))
    end

    checkout = await_checkout!(ctx)
    assert checkout =~ ctx.home
    # Above the test's home, no folder holds settings the test does not own.
    assert [] = for(dir <- ancestors(ctx.home), File.exists?(Path.join(dir, ".claude")), do: dir)

    op(ctx, :start_main, [ctx.project, ctx.main, "go hooked", "sonnet"])
    answer_trust(ctx, ctx.main)
    ran!(ctx)
    record_screen!(ctx, ctx.main, "ran", "after the turn")

    # A background command starts apart from the turn, so its marker may come after the text.
    background = Path.join(marks, "ran-background")

    CodingAgentFramework.TestHost.await(
      fn -> if File.exists?(background), do: {:ok, true}, else: {:not_yet, nil} end,
      scaled(15_000)
    )

    found = marks |> File.ls!() |> Enum.sort()
    record(ctx, "marks", Enum.join(found, "\n"))
    record(ctx, "env", File.read!(Path.join(marks, "own-env")))
    cwd = String.trim(File.read!(Path.join(marks, "own-cwd")))
    record(ctx, "cwd", cwd)

    assert "own-start" in found
    assert "own-pre" in found
    assert "ran-background" in found
    assert [] = Enum.reject(found, &(&1 == "ran-background" or String.starts_with?(&1, "own-")))
    # The session runs in the test's own checkout, so no project settings come from elsewhere.
    assert String.starts_with?(cwd, ctx.home)
    # The one refusal is caf's own (F-512), not a hook of the host (F-575's new-4).
    screen = capture(ctx, ctx.main)
    assert length(String.split(screen, "permission denied")) == 2
    assert screen =~ "Send exactly this command: exec </dev/null; touch"

    # The session's transcript, in the test's own config directory, holds the whole reason:
    # word for word the one this build's `Intake.Background` gives, from the test's own intake.
    reason = background(marks) |> Background.reason() |> JSON.encode!() |> String.trim("\"")
    pattern = Path.join([config_dir(ctx, "one"), "projects", "*", "*.jsonl"])
    transcripts = Enum.map_join(Path.wildcard(pattern), &File.read!/1)
    assert String.contains?(transcripts, reason)
  end

  # A `SessionStart` and a Bash `PreToolUse` hook that each write `<where>-<event>`. The test's
  # own `PreToolUse` hook allows the call, so no permission dialog asks, and writes the names
  # (never the values) of the variables the CLI passes its hooks.
  defp hooks(marks, where, own?) do
    mark = &"touch '#{Path.join(marks, "#{where}-#{&1}")}'"

    pre =
      if own?,
        do:
          mark.("pre") <>
            "; env | cut -d= -f1 | sort > '#{Path.join(marks, "own-env")}'" <>
            "; pwd -P > '#{Path.join(marks, "own-cwd")}'" <>
            ~s|; printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}'|,
        else: mark.("pre")

    %{
      "SessionStart" => [%{"hooks" => [%{"type" => "command", "command" => mark.("start")}]}],
      "PreToolUse" => [
        %{"matcher" => "Bash", "hooks" => [%{"type" => "command", "command" => pre}]}
      ]
    }
  end

  defp ancestors(dir) do
    case Path.dirname(dir) do
      ^dir -> []
      up -> [up | ancestors(up)]
    end
  end

  # Waits for the turn's last text. Auto mode's check cannot reach the scripted server, so the
  # CLI may first offer to leave auto mode: Enter stays.
  defp ran!(ctx) do
    await!(
      ctx,
      "the turn ran its Bash call",
      fn ->
        screen = capture(ctx, ctx.main)

        cond do
          screen =~ "Ran." -> {:ok, :ran}
          screen =~ "Enter to stay in auto mode" -> {:not_yet, type_key(ctx, "Enter")}
          true -> {:not_yet, :running}
        end
      end,
      180_000
    )
  end

  defp await_checkout!(ctx) do
    mains = Run.parts(ctx.run).mains

    await!(
      ctx,
      "the checkout",
      fn ->
        case CodingAgentFramework.Mains.checkout(mains, ctx.project) do
          {:ok, %{branch: "main"} = row} -> {:ok, inspect(row)}
          other -> {:not_yet, other}
        end
      end,
      120_000
    )
  end

  defp type_key(ctx, key) do
    sock = Path.join(ctx.home, "tmux.sock")
    args = ["-S", sock, "send-keys", "-t", "=#{ctx.main}:", key]
    {_, 0} = System.cmd(CodingAgentFramework.TestHost.program!(:tmux), args)
    :sent
  end
end
