defmodule CodingAgentFramework.Cli.AutoModeConfirmTest do
  # Auto mode's confirm after three blocked calls in a row, on the pinned CLI against the scripted
  # model (F-1094). Claude Code takes its countdown away at the first key that moves the marker, and
  # loses an Enter for about 150 ms from then. So "No" and "Yes, and always allow" must each reach the
  # agent at the card's first press.
  use CodingAgentFramework.CliCase, async: true

  @script %{
    "ready" => [{:text, "Ready."}],
    "no" =>
      for(
        n <- 1..3,
        do:
          {:judged, :flagged,
           {:tool, "Bash", %{command: "touch no-#{n}", description: "Touch a file"}}}
      ) ++ [{:text, "Not told."}],
    "always" =>
      for(
        n <- 1..3,
        do:
          {:judged, :flagged,
           {:tool, "Bash", %{command: "touch always-#{n}", description: "Touch a file"}}}
      ) ++ [{:text, "Ran."}]
  }

  # `Intake`'s bound on a held denial, short: nobody answers the calls blocked before the dialog.
  @subject_deadline 1_000

  # Each on an agent of its own: only the first confirm after three blocked calls counts down.
  test "a no at the confirm reaches the agent at the first press" do
    {ctx, name} = agent!("confirmno")
    card = asked!(ctx, name, "no")
    assert ["Yes", "Yes, and always allow" <> _, "No", "esc"] = card.options
    press!(ctx, name, card.id, "No")

    # The dialog is gone with the answer, so nothing of it is asked again.
    refute screen(ctx, name) =~ "Do you want to proceed?"
    await_state!(ctx, name, "idle", 60_000)
    assert open(ctx, name) == []
    refute File.exists?(made(ctx, "no-3"))
  end

  test "an always allow at the confirm reaches the agent at the first press" do
    {ctx, name} = agent!("confirmalways")
    card = asked!(ctx, name, "always")
    press!(ctx, name, card.id, Enum.at(card.options, 1))
    await_screen!(ctx, name, "Ran.", 120_000)
    assert File.exists?(made(ctx, "always-3"))
  end

  defp agent!(name) do
    parts = %{intake: %{deadline: @subject_deadline}}
    ctx = start_cli_tree!(name, @script, adjust: &%{&1 | parts: Map.merge(&1.parts, parts)})
    start_main!(ctx, "go ready", "sonnet", "Ready.")
    args = [ctx.main, ctx.project, "unit/pages", "sonnet", "go ready", [interactive: true]]
    answer = op(ctx, :start_delegate, args)
    assert match?({:ok, _}, answer) or match?({:unknown, {:dialog, :trust}}, answer)
    name = ctx.project <> "-unit-pages"
    answer_trust(ctx, name)
    await_state!(ctx, name, "idle", 180_000)
    {ctx, name}
  end

  # Sends `go <scenario>` to the idle agent: the card of its dialog, which counts down.
  defp asked!(ctx, name, scenario) do
    assert {:ok, _} = op(ctx, :message, [name, "go #{scenario}"])
    look = fn -> if card = List.first(open(ctx, name)), do: {:ok, card}, else: {:not_yet, 0} end
    card = await!(ctx, "the card of #{scenario}", look, 120_000, name)
    assert card.text =~ "3 consecutive actions were blocked"
    assert card.text =~ "Claude Code will automatically block this request in"
    card
  end

  defp open(ctx, name),
    do: Enum.filter(prompts(ctx, agent: name, kind: "dialog"), &(&1.status == "open"))

  # The file a call makes, in whichever checkout the agent works in.
  defp made(ctx, file),
    do: ctx.home |> Path.join("**/#{file}") |> Path.wildcard() |> List.first() || "none"
end
