defmodule CodingAgentFramework.Cli.WaitingTest do
  # What runs while Claude Code's session file says `waiting` (F-1092). A tool reads a fifo, so a
  # write to it finds a reader only while the tool runs. Each case brings up a dialog beside it:
  #
  # - `beside`: one answer calls two tools. One runs, and the other asks a person.
  # - `subagent`: a background subagent's tool runs, and the main turn's own call asks a person.
  # - `panel`: a person opens the side question's panel over a turn whose tool runs. The file goes
  #   on saying `busy` there; over an ended turn it says `waiting` (F-1087).
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.TestHost

  test "a permission dialog beside a running tool of the same turn" do
    ctx = start!("beside")
    type!(ctx, ctx.main, "go beside")
    measure!(ctx, "beside", "waiting")
  end

  test "a permission dialog beside a background subagent's running tool" do
    ctx = start!("subagent")
    type!(ctx, ctx.main, "go subagent")
    measure!(ctx, "subagent", "waiting")
  end

  test "a side question's panel over a turn whose tool runs" do
    ctx = start!("panel")
    type!(ctx, ctx.main, "go panel")
    await!(ctx, "the tool runs", fn -> started(ctx) end, 180_000)
    type!(ctx, ctx.main, "/btw go side")
    await_screen!(ctx, ctx.main, "Side answer.", 60_000)
    measure!(ctx, "panel", "busy")
  end

  # The file says `status` before the tool is let go and after, so the tool ran under it.
  defp measure!(ctx, name, status) do
    await!(ctx, "the tool runs", fn -> started(ctx) end, 180_000)
    await!(ctx, "the file says #{status}", fn -> says(ctx, status) end, 120_000)
    before = files(ctx)
    screen = capture(ctx, ctx.main)
    write = Task.async(fn -> File.write(fifo(ctx.home), "over\n", [:raw]) end)
    wrote = Task.await(write, TestHost.scaled(30_000))
    afterwards = files(ctx)

    report =
      "before the write #{inspect(before)}; write #{inspect(wrote)}; after #{inspect(afterwards)}\n" <>
        "read #{inspect(reading(ctx, ctx.main), limit: 12)}\n#{screen}"

    record(ctx, "waiting-#{name}", report)
    IO.puts("\nF-1092 #{name}, #{row(ctx, ctx.main).release}: #{report}")

    # The turn had not ended, so the tool was its own and not a background command.
    refute screen =~ "Done."
    assert wrote == :ok
    assert [%{"status" => ^status}] = before
    assert [%{"status" => ^status}] = afterwards
  end

  defp start!(name) do
    ctx = start_cli_tree!("waiting-" <> name, &script/1)
    {_, 0} = System.cmd("mkfifo", [fifo(ctx.home)])

    # Auto mode's check of a tool runs on a server the stand-in is not, so a hook decides: a
    # `WebFetch` asks a person, and the rest run.
    pre =
      for {tools, decision} <- [{"WebFetch", "ask"}, {"Bash|Agent", "allow"}] do
        answer = %{hookEventName: "PreToolUse", permissionDecision: decision}
        command = "printf '%s' '#{JSON.encode!(%{hookSpecificOutput: answer})}'"
        %{matcher: tools, hooks: [%{type: "command", command: command}]}
      end

    own = Path.join(config_dir(ctx, "one"), "settings.json")
    settings = if File.exists?(own), do: JSON.decode!(File.read!(own)), else: %{}
    File.write!(own, JSON.encode!(Map.put(settings, "hooks", %{"PreToolUse" => pre})))
    start_main!(ctx, "go ready", "sonnet", "Ready.")
    ctx
  end

  defp script(home) do
    # Both may run beside another call. Past its `timeout`, a command goes to the background.
    runs = %{command: "cat '#{fifo(home)}'", description: "Wait for a line", timeout: 600_000}
    asks = %{url: "https://example.invalid/", prompt: "What is this?"}

    agent = %{
      description: "Work beside",
      prompt: "go work",
      subagent_type: "general-purpose",
      run_in_background: true
    }

    %{
      "ready" => [{:text, "Ready."}],
      "beside" => [{:tools, [{"Bash", runs}, {"WebFetch", asks}]}, {:text, "Done."}],
      "subagent" => [{:tool, "Agent", agent}, {:tool, "WebFetch", asks}, {:text, "Done."}],
      "work" => [{:tool, "Bash", runs}, {:text, "Worked."}],
      "panel" => [{:tool, "Bash", runs}, {:text, "Done."}],
      "side" => [{:text, "Side answer."}]
    }
  end

  defp fifo(home), do: Path.join(home, "command.fifo")

  # A process of the test's own names the fifo only while the tool runs.
  defp started(ctx) do
    case System.cmd("pgrep", ["-f", "cat.*" <> fifo(ctx.home)]) do
      {_, 0} -> {:ok, true}
      _ -> {:not_yet, nil}
    end
  end

  defp says(ctx, status) do
    case files(ctx) do
      [%{"status" => ^status}] -> {:ok, true}
      other -> {:not_yet, other}
    end
  end

  defp files(ctx) do
    for path <- Path.wildcard(Path.join(config_dir(ctx, "one"), "sessions/*.json")),
        {:ok, text} <- [File.read(path)],
        {:ok, file} <- [JSON.decode(text)],
        do: Map.take(file, ~w(status waitingFor))
  end
end
