defmodule CodingAgentFramework.Cli.CompactionRowTest do
  # A real session's compaction as its agent row tells it (F-884, `Compaction.tla`): the scripted
  # model holds the summary, so the pane draws the spinner until the test releases it, and
  # `Sessions`' own looks read that pane. Run by `mix test.cli`, never by the gates.
  # `CAF_CLAUDE=<path>` runs another release than the one devenv pins, so each reading here takes
  # the row's own release.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{Screen, ScriptedApi}
  alias CodingAgentFramework.Sessions.Compaction

  @script %{"ready" => [{:text, "Ready."}], "work" => [{:text, "Noted."}]}
  # Past every wait below, so only the test's release ends the summary.
  @hold 300_000

  test "the row says a compaction runs while its summary is held, and nothing once it ended" do
    ctx = start_cli_tree!("compaction-row", @script, compact: [{:hold, @hold, :summary}])
    start_main!(ctx, "go ready", "sonnet", "Ready.")
    type!(ctx, ctx.main, "go work")
    await_screen!(ctx, ctx.main, "Noted.", 180_000)
    await!(ctx, "the turn ended", fn -> idle(ctx) end, 60_000)
    assert %{status: "running", compacting: nil} = row(ctx, ctx.main)

    typed = System.os_time(:millisecond)
    type!(ctx, ctx.main, "/compact")
    await!(ctx, "the summary was asked for", fn -> asked?(ctx) end, 120_000)

    running = await!(ctx, "the row says it compacts", fn -> shown(ctx) end, 60_000)
    assert %{state: :running, since: since, trigger: nil, why: nil} = running
    # The spinner's clock counts whole seconds, so a start worked out from it may be one off.
    assert since in (typed - 1_000)..System.os_time(:millisecond)

    # Later looks read a later clock, and it is the same compaction still.
    clock = ~r/Compacting conversation… \((\d+m )?\d\ds/u
    seen = fn -> if capture(ctx, ctx.main) =~ clock, do: {:ok, true}, else: {:not_yet, nil} end
    await!(ctx, "the spinner's clock shows ten seconds", seen, 60_000)
    assert Compaction.of(row(ctx, ctx.main)) == running

    assert {:ok, %{compaction: ^running}} =
             CodingAgentFramework.conversation(ctx.config.instance, ctx.main)

    assert ScriptedApi.release(ctx.api) == 1

    ended = fn ->
      case row(ctx, ctx.main) do
        %{compacting: nil} = row -> {:ok, row}
        row -> {:not_yet, row.compacting}
      end
    end

    # The session still runs, and its transcript has the compaction: it ended by its success.
    assert %{status: "running"} = await!(ctx, "the row says it ended", ended, 120_000)
    await_transcript!(ctx, ctx.main, "compact_boundary", 30_000)

    assert {:ok, %{compaction: nil}} =
             CodingAgentFramework.conversation(ctx.config.instance, ctx.main)
  end

  defp idle(ctx) do
    case Screen.read(capture(ctx, ctx.main, true), row(ctx, ctx.main).release) do
      {:ok, %{state: :idle}} -> {:ok, :idle}
      other -> {:not_yet, other}
    end
  end

  defp asked?(ctx) do
    if Enum.any?(ScriptedApi.requests(ctx.api), &(&1.scenario == "compact")),
      do: {:ok, true},
      else: {:not_yet, nil}
  end

  defp shown(ctx) do
    case Compaction.of(row(ctx, ctx.main)) do
      nil -> {:not_yet, nil}
      compaction -> {:ok, compaction}
    end
  end
end
