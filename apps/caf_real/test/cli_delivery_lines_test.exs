defmodule CodingAgentFramework.Cli.DeliveryLinesTest do
  # The transcript lines the pinned Claude Code writes for each way a row reaches a session
  # (F-858): a `now` row in a tool call's context, rows handed to the waiter into an ended turn
  # (two at once, so one carries the other) and into a running one, a typed line, and a
  # `SessionStart` hook's context. It records the lines and checks only that each mark reached
  # the transcript. Tagged `cli: :record`, so `mix test.cli` leaves it out; run it with
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record apps/caf_real/test/cli_delivery_lines_test.exs
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.Mailbox
  alias CodingAgentFramework.MCP

  @moduletag cli: :record

  # Each turn's scenario is named by its last user text, `go <name>`. A text that a hook or the
  # framework adds to a turn names none, so it never picks a scenario.
  # The first call runs 40 s: long enough on a loaded host for the launch row to settle and the
  # `now` row to be stored while it runs.
  defp script do
    sleep = %{"command" => "sleep 8", "description" => "Wait eight seconds"}
    long = %{"command" => "sleep 40", "description" => "Wait forty seconds"}

    %{
      "lines" => [{:tool, "Bash", long}, {:text, "Ran."}],
      "woke" => [{:text, "Woke."}],
      "slow" => [{:tool, "Bash", sleep}, {:text, "Slept."}],
      "done" => [{:text, "Done."}]
    }
  end

  test "records the lines of each way a row reaches a running or an ended turn" do
    ctx = start_cli_tree!("lines", script())

    # The account's own `SessionStart` hook gives a context with a mark of its own.
    own = Path.join(config_dir(ctx, "one"), "settings.json")
    settings = JSON.decode!(File.read!(own))
    File.write!(own, JSON.encode!(Map.put(settings, "hooks", hooks())))

    await_checkout!(ctx)
    op(ctx, :start_main, [ctx.project, ctx.main, "go lines", "sonnet"])
    answer_trust(ctx, ctx.main)

    # A `now` row while the turn's Bash call runs: it goes in that call's `PostToolUse` context.
    # The take gives nothing while a row to the agent is in flight, so the launch's own row
    # must have settled first; the first recording sent it before and got the waiter instead.
    seen!(ctx, ~s("name":"Bash"), "the first Bash call")
    mailbox = Run.parts(ctx.run).mailbox
    launch = settled!(ctx, mailbox)
    record(ctx, "launch", inspect(launch))

    {:ok, {:queued, now}} =
      Mailbox.message(mailbox, "operator", ctx.main, "Now text.", mode: :now)

    # Two rows for the turn's end: the waiter takes both, one riding the other's mark.
    {:ok, _} = message(ctx, "Next one.", "next_turn")
    {:ok, _} = message(ctx, "Next two. go woke", "next_turn")
    shown!(ctx, "Woke.")
    status = Mailbox.status(mailbox, now)
    record(ctx, "now", inspect(status))
    assert {:ok, %{status: "delivered", via: "tool_context"}} = status

    # A person's turn while the waiter is held: a row handed to it goes into the running turn.
    type!(ctx, ctx.main, "go slow")
    seen!(ctx, "go slow", "the typed turn")
    {:ok, _} = message(ctx, "Busy text.", "next_turn")
    shown!(ctx, "Slept.")

    # A typed line with a mark at its end, as the `typed` transport writes it.
    type!(ctx, ctx.main, "go done [delivery rec-typed]")
    shown!(ctx, "Done.")

    lines = ctx |> transcript(ctx.main) |> String.split("\n")
    marked = Enum.filter(lines, &String.contains?(&1, "[delivery "))
    record(ctx, "marked", Enum.join(marked, "\n"))
    record(ctx, "kinds", Enum.map_join(lines, "\n", &kind/1))

    for text <- ["Now text.", "Next one.", "Next two.", "Busy text.", "rec-typed", "rec-start"],
        do: assert(Enum.any?(marked, &String.contains?(&1, text)), "no marked line holds #{text}")
  end

  defp message(ctx, text, mode),
    do: MCP.operate(ctx.mcp, "message", %{"to" => ctx.main, "text" => text, "mode" => mode})

  # Each line's type, and an attachment's or a system line's own type, for the record.
  defp kind(line) do
    case JSON.decode(line) do
      {:ok, %{"type" => "attachment", "attachment" => %{"type" => t}}} -> "attachment #{t}"
      {:ok, %{"type" => "system", "subtype" => t}} -> "system #{t}"
      {:ok, %{"type" => "queue-operation", "operation" => op}} -> "queue-operation #{op}"
      {:ok, %{"type" => t} = e} -> "#{t}#{if e["isMeta"], do: " meta"}"
      _ -> "-"
    end
  end

  # A `SessionStart` context with a mark, and a Bash `PreToolUse` hook that allows each call, so
  # no permission dialog asks (as in `cli_settings_test.exs`).
  defp hooks do
    context = "Start context.\n\n[delivery rec-start]"
    out = %{hookSpecificOutput: %{hookEventName: "SessionStart", additionalContext: context}}
    start = "printf '%s' '#{JSON.encode!(out)}'"
    allow = ~s|{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}|
    pre = [%{"type" => "command", "command" => "printf '%s' '#{allow}'"}]

    %{
      "SessionStart" => [%{"hooks" => [%{"type" => "command", "command" => start}]}],
      "PreToolUse" => [%{"matcher" => "Bash", "hooks" => pre}]
    }
  end

  # Waits, within the first call's 40 s, until no row to the main is still sending.
  defp settled!(ctx, mailbox) do
    await!(
      ctx,
      "the launch row settled while the first call runs",
      fn ->
        case Mailbox.open_to(mailbox, ctx.main, status: :sending) do
          {:ok, []} -> {:ok, Mailbox.pending(mailbox, ctx.main)}
          other -> {:not_yet, other}
        end
      end,
      25_000
    )
  end

  defp seen!(ctx, text, what) do
    await!(
      ctx,
      what,
      fn ->
        if String.contains?(transcript(ctx, ctx.main), text),
          do: {:ok, :seen},
          else: {:not_yet, :not_seen}
      end,
      180_000
    )
  end

  # Waits for `text` on the screen. Auto mode's check cannot reach the scripted server, so the
  # CLI may first offer to leave auto mode: Enter stays.
  defp shown!(ctx, text) do
    await!(
      ctx,
      "the screen shows #{text}",
      fn ->
        screen = capture(ctx, ctx.main)

        cond do
          screen =~ text -> {:ok, :shown}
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
