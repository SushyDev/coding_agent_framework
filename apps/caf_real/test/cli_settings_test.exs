defmodule CodingAgentFramework.Cli.SettingsTest do
  # Which settings reach the CLI tier's Claude Code (F-586, from F-575's new-4). Each place a
  # setting may come from gets a hook that writes its own marker in the test's directory: the
  # test's account config directory (its own), the CLI's `HOME`, and a folder above the session's
  # working directory. Run by `mix test.cli`, never by the gates.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.Example.Run

  @script %{
    "hooked" => [
      {:tool, "Bash", %{"command" => "true", "description" => "Run nothing"}},
      {:text, "Ran."}
    ]
  }

  test "only the test's own settings reach the CLI: its own hooks run, no other does" do
    ctx = start_cli_tree!("settings", @script)
    marks = Path.join(ctx.home, "marks")
    File.mkdir_p!(marks)

    # Own: the account's user settings, which caf already wrote; the hooks join its keys.
    own = Path.join(config_dir(ctx, "one"), "settings.json")
    settings = JSON.decode!(File.read!(own))
    File.write!(own, JSON.encode!(Map.put(settings, "hooks", hooks(marks, "own", true))))

    # Outside: the CLI's home, and a folder above the checkout that the test owns.
    for {where, dir} <- [{"home", cli_home(ctx)}, {"above", ctx.home}] do
      File.mkdir_p!(Path.join(dir, ".claude"))
      settings = JSON.encode!(%{hooks: hooks(marks, where, false)})
      File.write!(Path.join([dir, ".claude", "settings.json"]), settings)
    end

    checkout = await_checkout!(ctx)
    assert checkout =~ ctx.home
    # Above the test's home, no folder holds settings the test does not own.
    assert [] = for(dir <- ancestors(ctx.home), File.exists?(Path.join(dir, ".claude")), do: dir)

    op(ctx, :start_main, [ctx.project, ctx.main, "go hooked", "sonnet"])
    answer_trust(ctx, ctx.main)
    ran!(ctx)

    found = marks |> File.ls!() |> Enum.sort()
    record(ctx, "marks", Enum.join(found, "\n"))
    record(ctx, "env", File.read!(Path.join(marks, "own-env")))

    assert "own-start" in found
    assert "own-pre" in found
    assert [] = Enum.reject(found, &String.starts_with?(&1, "own-"))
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
