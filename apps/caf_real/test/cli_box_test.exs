defmodule CodingAgentFramework.Cli.BoxTest do
  # The input box's states on the pinned CLI (F-544): a text wrapped across lines, a text with a
  # newline, a paste folded and a short text, each read by `Screen`, then the same box after
  # Ctrl-L, which keeps the text and sends nothing. Run by `mix test.cli`, never by the gates.
  # Each pane is written to the records folder, or to `CAF_BOX_OUT` when it is set: the
  # `caf_screen` fixtures `box-*` are these panes, the checkout's path scrubbed.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{ScriptedApi, TestHost}

  @script %{"boxes" => [{:text, "Ready for the box."}]}

  # Wider than any pane the tree draws, in words, so the box wraps at word ends.
  @long Enum.map_join(1..40, " ", &"word#{&1}") <> " wrapend"

  test "the box's states read as text, and Ctrl-L keeps the text and sends nothing" do
    ctx = start_cli_tree!("boxes", @script)
    op(ctx, :start_main, [ctx.project, ctx.main, "go boxes", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_state!(ctx, ctx.main, "idle", 180_000)
    await_screen!(ctx, ctx.main, "Ready for the box.", 60_000)
    asked = messages(ctx)

    out = System.get_env("CAF_BOX_OUT") || records_dir(ctx)
    File.mkdir_p!(out)

    # `send-keys -l` sends the text as keys; the pane wraps it at a word's end.
    keys(ctx, ["-l", @long])
    wrapped = box!(ctx, "the wrapped text", &match?({:lines, [_, _ | _]}, &1))
    assert {:lines, lines} = wrapped
    assert Enum.join(lines, " ") == @long
    step!(ctx, out, "box-wrapped", wrapped)

    keys(ctx, ["-l", "short text"])
    step!(ctx, out, "box-short", box!(ctx, "the short text", &(&1 == {:text, "short text"})))

    # Ctrl-J is 2.1.322's `chat:newline` (its default keymap).
    keys(ctx, ["-l", "first line"])
    keys(ctx, ["C-j"])
    keys(ctx, ["-l", "second line"])
    newline = {:lines, ["first line", "second line"]}
    step!(ctx, out, "box-newline", box!(ctx, "the two lines", &(&1 == newline)))

    # A bracketed paste of many lines, as `Inlet` pastes a text: folded on one line.
    text = Enum.map_join(1..12, "\n", &"pasted line #{&1}")
    {_, 0} = tmux!(ctx, ["set-buffer", "-b", "f544", text])
    {_, 0} = tmux!(ctx, ["paste-buffer", "-p", "-d", "-b", "f544", "-t", "=#{ctx.main}:"])
    fold = {:text, "[Pasted text #1 +11 lines]"}
    step!(ctx, out, "box-paste-fold", box!(ctx, "the paste's fold", &(&1 == fold)))

    # Nothing typed here was sent: no request reached the model, and no prompt the transcript.
    assert messages(ctx) == asked
    refute transcript(ctx, ctx.main) =~ "wrapend"
    refute transcript(ctx, ctx.main) =~ "pasted line"
    IO.puts("box captures in #{out}")
  end

  # One box state: its pane written, then Ctrl-L and the sentinel key Q. Keys are taken in
  # order, so the box reading its text with Q after it means Ctrl-L was taken and kept the
  # text. That pane is written too, then the box is emptied.
  defp step!(ctx, out, what, box) do
    write!(ctx, out, what)
    keys(ctx, ["C-l"])
    keys(ctx, ["-l", "Q"])
    kept = with_q(box)
    box!(ctx, "#{what} after Ctrl-L", &(&1 == kept))
    write!(ctx, out, what <> "-ctrl-l")
    clear!(ctx)
  end

  defp with_q({:text, text}), do: {:text, text <> "Q"}
  defp with_q({:lines, lines}), do: {:lines, List.update_at(lines, -1, &(&1 <> "Q"))}

  # Waits until the idle box's reading passes `check`, and answers it.
  defp box!(ctx, what, check) do
    await_reading!(
      ctx,
      ctx.main,
      what,
      fn ->
        case reading(ctx, ctx.main) do
          {:ok, %{state: :idle, box: box}} = r ->
            if check.(box), do: {:ok, box}, else: {:not_yet, r}

          other ->
            {:not_yet, other}
        end
      end,
      30_000
    )
  end

  # Erases the box with Backspace, more than any text here holds, until it reads empty.
  defp clear!(ctx) do
    keys(ctx, ["-N", "700", "BSpace"])
    box!(ctx, "the box empty", &(&1 == :empty))
  end

  defp write!(ctx, out, what) do
    {width, 0} = tmux!(ctx, ["display-message", "-p", "-t", "=#{ctx.main}:", "\#{pane_width}"])
    File.write!(Path.join(out, what <> ".txt"), capture(ctx, ctx.main))
    File.write!(Path.join(out, what <> ".ansi"), capture(ctx, ctx.main, true))
    File.write!(Path.join(out, what <> ".meta"), "width: #{String.trim(width)}\n")
  end

  defp keys(ctx, args), do: {_, 0} = tmux!(ctx, ["send-keys", "-t", "=#{ctx.main}:" | args])

  defp tmux!(ctx, args) do
    args = ["-S", Path.join(ctx.home, "tmux.sock") | args]
    System.cmd(TestHost.program!(:tmux), args, stderr_to_stdout: true)
  end

  defp messages(ctx),
    do: ctx.api |> ScriptedApi.requests() |> Enum.filter(&is_nil(&1.host))
end
