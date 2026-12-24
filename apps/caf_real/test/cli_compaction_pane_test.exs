defmodule CodingAgentFramework.Cli.CompactionPaneTest do
  # What an interactive Claude Code draws, posts to its hooks and writes around a compaction
  # (F-884): typed with and without instructions, automatic, failed, interrupted with Escape,
  # blocked by a hook, retried, cut by the process's death, and a subagent's. It records the
  # screens (`docs/cli-screens.md` S-75 was never captured), the framework's own readings of them,
  # the session file, the row and the transcript's lines, and checks only that each case came.
  # Tagged `cli: :record`, so `mix test.cli` leaves it out; run it with
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record apps/caf_real/test/cli_compaction_pane_test.exs
  #
  # `CAF_CLAUDE=<path>` runs another release than the one devenv pins.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{Screen, ScriptedApi, TestHost, Timeline}

  @moduletag cli: :record

  @hold 120_000
  # Over the framework's own `autoCompactWindow`, 300 000, less what Claude Code keeps free.
  @full 290_000
  @compacting "Compacting conversation"

  test "records a typed compaction, with and without instructions" do
    ctx = start!("typed", [{:hold, @hold, :summary}, {:hold, @hold, :summary}])

    for {text, what} <- [{"/compact", "plain"}, {"/compact Keep the names.", "instructions"}] do
      turn!(ctx, "go work", "Noted.")
      type!(ctx, ctx.main, text)
      held(ctx, what)
      ScriptedApi.release(ctx.api)
      gone(ctx, what)
    end

    finish(ctx)
  end

  test "records an automatic compaction, and one that fails" do
    ctx = start!("auto", [{:hold, @hold, :summary}, {:hold, @hold, {:error, 400}}])

    for what <- ["done", "failed"] do
      turn!(ctx, "go full", "Full.")
      type!(ctx, ctx.main, "go after")
      held(ctx, what)
      ScriptedApi.release(ctx.api)
      gone(ctx, what)
    end

    finish(ctx)
  end

  test "records a compaction that fails, one Escape interrupts and one a hook blocks" do
    ctx = start!("ends", [{:hold, @hold, {:error, 400}}, {:hold, @hold, :summary}])
    turn!(ctx, "go work", "Noted.")
    type!(ctx, ctx.main, "/compact")
    held(ctx, "failed")
    ScriptedApi.release(ctx.api)
    gone(ctx, "failed")

    turn!(ctx, "go work", "Noted.")
    type!(ctx, ctx.main, "/compact")
    held(ctx, "escape")
    press(ctx, "Escape")
    gone(ctx, "escape")
    ScriptedApi.release(ctx.api)

    turn!(ctx, "go work", "Noted.")
    type!(ctx, ctx.main, "/compact BLOCKME")
    shown(ctx, "blocked", "locked by", 60_000)
    finish(ctx)
  end

  test "records a compaction whose request is retried" do
    ctx = start!("retried", [{:error, 529}, {:error, 529}, {:hold, @hold, :summary}])
    turn!(ctx, "go work", "Noted.")
    type!(ctx, ctx.main, "/compact")
    shown(ctx, "retrying", "etrying in", 60_000)
    held(ctx, "after-retries", 3)
    ScriptedApi.release(ctx.api)
    gone(ctx, "after-retries")
    finish(ctx)
  end

  test "records a compaction the process's death cuts" do
    ctx = start!("killed", [{:hold, @hold, :summary}])
    turn!(ctx, "go work", "Noted.")
    type!(ctx, ctx.main, "/compact")
    held(ctx, "before")
    pid = row(ctx, ctx.main).pid
    {_, 0} = System.cmd(TestHost.program!(:kill), ["-KILL", "#{pid}"])
    Timeline.add(ctx.timeline, :note, "killed", pid)

    ended =
      TestHost.await_or_timeout(
        fn ->
          case row(ctx, ctx.main) do
            %{status: "running"} -> {:not_yet, nil}
            row -> {:ok, Map.take(row, [:status, :reason])}
          end
        end,
        60_000
      )

    Timeline.add(ctx.timeline, :note, "the row after the kill", ended)
    note(ctx, "killed")
    finish(ctx)
  end

  test "records a subagent's compaction: what the main session's pane and hooks say" do
    ctx = start!("subagent", [{:hold, @hold, :summary}])
    type!(ctx, ctx.main, "go agent")
    held(ctx, "running")
    ScriptedApi.release(ctx.api)
    shown(ctx, "ended", "Main done.", 120_000)
    finish(ctx)
  end

  defp script do
    agent = %{description: "Read a file", prompt: "go sub", subagent_type: "general-purpose"}
    read = {:tool, "Bash", %{command: "echo sub", description: "Print one word"}}

    %{
      "ready" => [{:text, "Ready."}],
      "work" => [{:text, "Noted."}],
      "full" => [{:usage, @full, {:text, "Full."}}],
      "after" => [{:text, "After."}],
      "agent" => [{:tool, "Agent", agent}, {:text, "Main done."}],
      "sub" => [{:usage, @full, read}, {:text, "Sub done."}]
    }
  end

  # The example app's tree with a main session at an ended turn, its account's hooks posting to
  # the test beside the framework's own.
  defp start!(name, compact) do
    env = [{"CLAUDE_CODE_MAX_RETRIES", "3"}]
    ctx = start_cli_tree!("compaction-" <> name, script(), compact: compact, env: env)
    timeline = start_supervised!(Timeline)
    ctx = Map.put(ctx, :timeline, timeline)

    allow = ~s|{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}|
    pre = [%{matcher: "Bash", hooks: [%{type: "command", command: "printf '%s' '#{allow}'"}]}]
    hooks = Map.put(Timeline.hooks(Timeline.listen!(timeline), "BLOCKME"), "PreToolUse", pre)
    own = Path.join(config_dir(ctx, "one"), "settings.json")
    settings = if File.exists?(own), do: JSON.decode!(File.read!(own)), else: %{}
    File.write!(own, JSON.encode!(Map.put(settings, "hooks", hooks)))

    op(ctx, :start_main, [ctx.project, ctx.main, "go ready", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_screen!(ctx, ctx.main, "Ready.", 180_000)
    ctx
  end

  # A typed turn, waited for by its `Stop`: its text may be on the screen from an earlier turn.
  defp turn!(ctx, text, shown) do
    before = count(ctx, "Stop")
    type!(ctx, ctx.main, text)

    await!(
      ctx,
      "the turn #{inspect(text)} ended",
      fn -> if count(ctx, "Stop") > before, do: {:ok, true}, else: {:not_yet, nil} end,
      180_000
    )

    await_screen!(ctx, ctx.main, shown, 30_000)
  end

  defp count(ctx, event), do: Enum.count(Timeline.entries(ctx.timeline), &(&1.what == event))

  # Waits until the model was asked for the `more`-th summary since the last wait, then for the
  # spinner, and notes what each source says while the compaction runs. A spinner not seen within
  # its bound is recorded, not failed: that is a measured fact too.
  defp held(ctx, what, more \\ 1) do
    asked = fn -> Enum.count(ScriptedApi.requests(ctx.api), &(&1.scenario == "compact")) end
    wanted = Process.get(:asked, 0) + more

    await!(
      ctx,
      "the summary was asked for",
      fn -> if asked.() >= wanted, do: {:ok, true}, else: {:not_yet, asked.()} end,
      120_000
    )

    Process.put(:asked, wanted)
    shown(ctx, "#{what}-during", @compacting, 20_000)
  end

  # The spinner gone, and what the screen, the row and the transcript say then.
  defp gone(ctx, what) do
    ended =
      TestHost.await_or_timeout(
        fn ->
          if capture(ctx, ctx.main) =~ @compacting,
            do: {:not_yet, nil},
            else: idle(ctx)
        end,
        90_000
      )

    Timeline.add(ctx.timeline, :note, "#{what}: the spinner is gone and the box idle", ended)
    note(ctx, "#{what}-ended")
  end

  defp idle(ctx) do
    case read(ctx) do
      {:ok, %{state: :idle}} -> {:ok, :idle}
      other -> {:not_yet, other}
    end
  end

  defp shown(ctx, what, text, ms) do
    check = fn ->
      if capture(ctx, ctx.main) =~ text, do: {:ok, :shown}, else: {:not_yet, :not_shown}
    end

    seen = TestHost.await_or_timeout(check, ms)
    Timeline.add(ctx.timeline, :note, "#{what}: #{inspect(text)}", seen)
    note(ctx, what)
  end

  defp read(ctx), do: Screen.read(capture(ctx, ctx.main, true), row(ctx, ctx.main).release)

  # One moment as every source says it: the screen's two readings, the session file, the row and
  # the transcript's lines.
  defp note(ctx, what) do
    row = row(ctx, ctx.main)
    pane = capture(ctx, ctx.main, true)

    said = %{
      release: row.release,
      read: Screen.read(pane, row.release),
      activity: Screen.activity(pane, row.release),
      session_files: files(ctx),
      row: Map.take(row, [:status, :reason, :menu, :logged_out, :unreadable]),
      transcript: ctx |> transcript(ctx.main) |> kinds()
    }

    Timeline.add(ctx.timeline, :note, what, said)
    # Printed too, so a run on another host brings its screens back in its log.
    IO.puts("\nF-884 #{ctx.project} #{what}:\n" <> screen(ctx, ctx.main))
    record_screen!(ctx, ctx.main, what, inspect(said, limit: :infinity))
  end

  defp files(ctx) do
    for path <- Path.wildcard(Path.join(config_dir(ctx, "one"), "sessions/*.json")),
        {:ok, text} <- [File.read(path)],
        {:ok, %{} = file} <- [JSON.decode(text)],
        do: Map.take(file, ~w(pid sessionId status waitingFor updatedAt))
  end

  defp kinds(text) do
    for line <- String.split(text, "\n", trim: true),
        {:ok, %{} = e} <- [JSON.decode(line)],
        do:
          Enum.join(
            [e["type"] | List.wrap(e["subtype"] || get_in(e, ["attachment", "type"]))],
            "/"
          )
  end

  defp press(ctx, key) do
    Timeline.add(ctx.timeline, :note, "pressed", key)
    args = ["-S", Path.join(ctx.home, "tmux.sock"), "send-keys", "-t", "=#{ctx.main}:", key]
    {_, 0} = System.cmd(TestHost.program!(:tmux), args)
  end

  defp finish(ctx) do
    text = Timeline.text(ctx.timeline)
    path = record(ctx, "timeline", text)
    IO.puts("\nF-884 #{ctx.project}: #{path}\n#{text}")
  end
end
