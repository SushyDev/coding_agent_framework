defmodule CodingAgentFramework.Cli.LimitsTest do
  # The limit group of the account lifecycle in `docs/cli-screens.md` (L-7, L-8, L-9 with L-21,
  # L-11): the pinned CLI hits a scripted limit, and each test asserts what caf reads of it.
  # Each test has its own home, server and tmux server, so they run together.
  use CodingAgentFramework.CliCase, async: true

  # The healer's go-on, which it types when it reads a limit's end as an ended turn.
  @go_on "Your turn stopped at a usage limit"
  # The limit menu's title; the box's footer, which the menu replaces, shows it gone.
  @menu {"What do you want to do?", "shift+tab to cycle"}

  # The 5-hour limit, its reset minutes away (L-7).
  @minutes [{:limit, "five_hour", 600}]
  # The weekly limit, its reset days away, extra usage refused (L-9, L-21).
  @days [{:limit, "seven_day", 4 * 86_400}]
  # The 5-hour limit, its reset hours away (L-8).
  @hours [{:limit, "five_hour", 3 * 3600}]
  # The 5-hour limit, its reset four minutes after the server starts, past a loaded host's
  # start of the tree; then an answer (L-11).
  @short [{:limit, "five_hour", 240}, {:text, "Back after the reset."}]

  test "the 5-hour limit, minutes away: caf reads it onto the agent and the account" do
    {ctx, t0} = start_limited!("limmin", @minutes)
    mark = await_marked!(ctx, "five_hour")
    assert_in_delta mark["until"], t0 + 600, 60
    # Ten minutes is short of a move: nothing is asked of a person.
    assert prompts(ctx) == []
  end

  test "the 5-hour limit, minutes away: caf reads Claude Code's own wait" do
    {ctx, _t0} = start_limited!("limwait", @minutes)
    await_marked!(ctx, "five_hour")

    await_reading!(
      ctx,
      ctx.main,
      "the wait read, its step own",
      fn ->
        case {reading(ctx, ctx.main), mark(ctx, ctx.main)} do
          {{:ok, %{state: :usage_limit_wait}}, %{"step" => "own"}} = both -> {:ok, both}
          other -> {:not_yet, other}
        end
      end,
      60_000
    )
  end

  # The allowed answers before the limit say 95 % used, and in some runs the CLI draws that
  # warning in the menu's rule; the menu reads either way (F-554).
  test "the weekly limit, days away: caf stops the menu's wait and offers the move" do
    {ctx, t0} = start_limited!("limweek", @days)
    # The far limit opens the menu at once (S-70). The healer may press it within moments, so
    # the screen is no witness (F-554): its first capture is recorded when a poll sees it, and
    # read as the menu.
    menu = record_shown(ctx, ctx.main, @menu, "limit-days-menu-drawn", 60_000)
    assert match?({:not_seen, _}, menu) or match?({:ok, {:ok, %{kind: :usage_limit_menu}}}, menu)
    mark = await_marked!(ctx, "seven_day")
    assert_in_delta mark["until"], t0 + 4 * 86_400, 60
    # Read as the limit's own: the healer keeps its options on the mark.
    await_menu_read!(ctx)
    record_screen!(ctx, ctx.main, "limit-days-menu", inspect(reading(ctx, ctx.main)))

    # The healer presses "Stop and wait", since extra usage is refused,
    # and asks the person about the move: one `limit` prompt, no `dialog` prompt.
    prompt = await_limit_prompt!(ctx, 480_000)
    assert prompt.id == "limit:account:one:#{mark["until"]}"
    assert prompt.text =~ "(seven_day)"

    assert %{"step" => "prompt", "label" => "Stop and wait for limit to reset"} =
             mark(ctx, ctx.main)

    assert {:ok, %{state: :idle}} = reading(ctx, ctx.main)
    assert prompts(ctx, kind: "dialog") == []
  end

  test "the 5-hour limit, hours away: caf offers the move to the account with room" do
    {ctx, t0} = start_limited!("limlong", @hours)
    mark = await_marked!(ctx, "five_hour")
    assert_in_delta mark["until"], t0 + 3 * 3600, 60

    prompt = await_limit_prompt!(ctx, 60_000)
    assert prompt.id == "limit:account:one:#{mark["until"]}"
    assert prompt.text =~ "#{ctx.main} to two"
    assert %{"step" => "prompt", "move_to" => "two"} = mark(ctx, ctx.main)
  end

  test "the 5-hour limit resets within minutes: the session goes on and caf clears its mark" do
    {ctx, t0} = start_limited!("limshort", @short)
    mark = await_marked!(ctx, "five_hour")
    assert_in_delta mark["until"], t0 + 240, 60

    # Claude Code goes on by itself within about 90 s of the reset (F-506).
    await_screen!(ctx, ctx.main, "Back after the reset.", 420_000)

    await_reading!(
      ctx,
      ctx.main,
      "the mark and the account's limit cleared",
      fn ->
        case {mark(ctx, ctx.main), usage(ctx, "one")} do
          {nil, %{limited_until: nil}} = cleared -> {:ok, cleared}
          other -> {:not_yet, other}
        end
      end,
      60_000
    )

    refute transcript(ctx, ctx.main) =~ @go_on
    assert prompts(ctx) == []
  end

  # The tree with `steps` as scenario `name`, its main started with `go <name>`, waited on until
  # Claude Code shows the limit. Answers the context and a time no later than the server's start.
  defp start_limited!(name, steps) do
    t0 = System.os_time(:second)
    ctx = start_cli_tree!(name, %{name => steps})
    op(ctx, :start_main, [ctx.project, ctx.main, "go #{name}", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_screen!(ctx, ctx.main, "You've hit your", 120_000)
    {ctx, t0}
  end

  # Waits until the agent's mark and the account's row both hold the limit of `window`, with
  # one reset; answers the mark.
  defp await_marked!(ctx, window) do
    await_reading!(
      ctx,
      ctx.main,
      "the #{window} limit read",
      fn ->
        with %{"until" => until, "window" => ^window} = mark <- mark(ctx, ctx.main),
             %{limited_until: ^until, limit_window: ^window} <- usage(ctx, "one") do
          {:ok, mark}
        else
          other -> {:not_yet, other}
        end
      end,
      60_000
    )
  end

  # Waits for account one's `limit` prompt, its main ticked for the move.
  defp await_limit_prompt!(ctx, ms) do
    main = ctx.main

    await!(
      ctx,
      "account one's limit prompt",
      fn ->
        case prompts(ctx, kind: "limit") do
          [%{ticked: [^main]} = prompt] -> {:ok, prompt}
          other -> {:not_yet, other}
        end
      end,
      ms
    )
  end
end
