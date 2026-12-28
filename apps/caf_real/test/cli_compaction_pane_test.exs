defmodule CodingAgentFramework.Cli.CompactionPaneTest do
  # What an interactive Claude Code draws, posts to its hooks and writes around a compaction
  # (F-884): typed with and without instructions, automatic, failed, interrupted with Escape,
  # blocked by a hook, retried, cut by the process's death, and a subagent's. It records the
  # screens (`docs/cli-screens.md` S-75), the framework's own readings of them, the session file,
  # the row and the transcript's lines, and checks only that each case came, by the count of
  # `PostCompact`, which only a success posts. Each way to end has a session of its own, so a case
  # that goes otherwise than planned spoils no other.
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
    record!("typed", [{:hold, @hold, :summary}, {:hold, @hold, :summary}], fn ctx ->
      turn!(ctx, "go work", "Noted.")
      type!(ctx, ctx.main, "/compact")
      held(ctx, "plain")
      # The spinner once its clock shows tens of seconds: what `since` is worked out from.
      shown(ctx, "plain-later", ~r/#{@compacting}… \(\d\ds/u, 30_000)
      ScriptedApi.release(ctx.api)
      gone(ctx, "plain")

      turn!(ctx, "go work", "Noted.")
      type!(ctx, ctx.main, "/compact Keep the names.")
      held(ctx, "instructions")
      ScriptedApi.release(ctx.api)
      gone(ctx, "instructions")
      succeeded!(ctx, 2)
    end)
  end

  test "records an automatic compaction" do
    record!("auto", [{:hold, @hold, :summary}], fn ctx ->
      turn!(ctx, "go full", "Full.")
      type!(ctx, ctx.main, "go after")
      held(ctx, "auto")
      ScriptedApi.release(ctx.api)
      gone(ctx, "auto")
      succeeded!(ctx, 1)
    end)
  end

  test "records an automatic compaction that fails" do
    record!("auto-failed", failing(), fn ctx ->
      turn!(ctx, "go full", "Full.")
      type!(ctx, ctx.main, "go after")
      held(ctx, "auto-failed")
      ScriptedApi.release(ctx.api)
      gone(ctx, "auto-failed")
      succeeded!(ctx, 0)
    end)
  end

  test "records a typed compaction that fails" do
    record!("failed", failing(), fn ctx ->
      turn!(ctx, "go work", "Noted.")
      type!(ctx, ctx.main, "/compact")
      held(ctx, "failed")
      ScriptedApi.release(ctx.api)
      gone(ctx, "failed")
      succeeded!(ctx, 0)
    end)
  end

  test "records a compaction Escape interrupts" do
    record!("escape", [{:hold, @hold, :summary}], fn ctx ->
      turn!(ctx, "go work", "Noted.")
      type!(ctx, ctx.main, "/compact")
      held(ctx, "escape")
      press(ctx, "Escape")
      gone(ctx, "escape")
      succeeded!(ctx, 0)
    end)
  end

  test "records a compaction a hook blocks" do
    record!("blocked", [], fn ctx ->
      turn!(ctx, "go work", "Noted.")
      type!(ctx, ctx.main, "/compact BLOCKME")
      shown(ctx, "blocked", "locked by", 60_000)
    end)
  end

  test "records a compaction whose request is retried" do
    record!("retried", [{:error, 529}, {:error, 529}, {:hold, @hold, :summary}], fn ctx ->
      turn!(ctx, "go work", "Noted.")
      type!(ctx, ctx.main, "/compact")
      shown(ctx, "retrying", "etrying in", 60_000)
      held(ctx, "after-retries", 3)
      ScriptedApi.release(ctx.api)
      gone(ctx, "after-retries")
      succeeded!(ctx, 1)
    end)
  end

  test "records a compaction the process's death cuts" do
    record!("killed", [{:hold, @hold, :summary}], fn ctx ->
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
          TestHost.scaled(60_000)
        )

      Timeline.add(ctx.timeline, :note, "the row after the kill", ended)
      note(ctx, "killed")
    end)
  end

  test "records a subagent's compaction: what the main session's pane and hooks say" do
    record!("subagent", [{:hold, @hold, :summary}], fn ctx ->
      type!(ctx, ctx.main, "go agent")
      held(ctx, "running")
      ScriptedApi.release(ctx.api)
      shown(ctx, "ended", "Main done.", 120_000)
    end)
  end

  # The first request is held, so the spinner is seen; every later one fails at once.
  defp failing, do: [{:hold, @hold, {:error, 400}}, {:always, {:error, 400}}]

  defp script do
    agent = %{description: "Read a file", prompt: "go sub", subagent_type: "general-purpose"}
    read = {:tool, "Bash", %{command: "echo sub", description: "Print one word"}}

    %{
      "ready" => [{:text, "Ready."}],
      "work" => [{:text, "Noted."}],
      "full" => [{:usage, @full, {:text, "Full."}}],
      "after" => [{:text, "After."}],
      "agent" => [{:tool, "Agent", agent}, {:text, "Main done."}],
      # Two rounds before the full one: Claude Code compacts no conversation of one round.
      "sub" => [read, read, {:usage, @full, read}, {:text, "Sub done."}]
    }
  end

  # Runs `fun` on a session of its own, and prints the timeline however it ends.
  defp record!(name, compact, fun) do
    ctx = start!(name, compact)

    try do
      fun.(ctx)
    after
      finish(ctx)
    end
  end

  # The example app's tree with a main session at an ended turn, its account's hooks posting to
  # the test beside the framework's own. Auto mode's check of a tool runs on a server the
  # stand-in is not, so a hook allows the tools the script calls.
  defp start!(name, compact) do
    env = [{"CLAUDE_CODE_MAX_RETRIES", "3"}]
    ctx = start_cli_tree!("compaction-" <> name, script(), compact: compact, env: env)
    timeline = start_supervised!(Timeline)
    ctx = Map.put(ctx, :timeline, timeline)

    allow = ~s|{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}|

    pre = [
      %{matcher: "Bash|Agent", hooks: [%{type: "command", command: "printf '%s' '#{allow}'"}]}
    ]

    hooks = Map.put(Timeline.hooks(Timeline.listen!(timeline), "BLOCKME"), "PreToolUse", pre)
    own = Path.join(config_dir(ctx, "one"), "settings.json")
    settings = if File.exists?(own), do: JSON.decode!(File.read!(own)), else: %{}
    File.write!(own, JSON.encode!(Map.put(settings, "hooks", hooks)))

    # It waits for the checkout first: a start is refused while the project is still cloned.
    start_main!(ctx, "go ready", "sonnet", "Ready.")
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

  # Claude Code waits for this hook before it takes the spinner away, so the count is final here.
  defp succeeded!(ctx, n), do: assert(count(ctx, "PostCompact") == n)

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
        TestHost.scaled(90_000)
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
      transcript: ctx |> transcript(ctx.main) |> kinds(),
      subagent_files:
        for(
          path <- Path.wildcard(Path.join(config_dir(ctx, "one"), "projects/*/*/subagents/*")),
          do: {Path.basename(path), File.stat!(path).size}
        )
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

  # Each line's type, with a system line's or an attachment's own; a boundary's with the names of
  # what it says of the compaction.
  defp kinds(text) do
    for line <- String.split(text, "\n", trim: true),
        {:ok, %{} = e} <- [JSON.decode(line)],
        do:
          Enum.join(
            [e["type"] | List.wrap(e["subtype"] || get_in(e, ["attachment", "type"]))] ++
              Map.keys(e["compactMetadata"] || %{}),
            "/"
          )
  end

  defp press(ctx, key) do
    Timeline.add(ctx.timeline, :note, "pressed", key)
    args = ["-S", Path.join(ctx.home, "tmux.sock"), "send-keys", "-t", "=#{ctx.main}:", key]
    {_, 0} = System.cmd(TestHost.program!(:tmux), args)
  end

  defp finish(ctx) do
    text = Timeline.text(ctx.timeline) <> "\n\n" <> asked(ctx)
    path = record(ctx, "timeline", text)
    IO.puts("\nF-884 #{ctx.project}: #{path}\n#{text}")
  end
end
