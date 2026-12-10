defmodule CodingAgentFramework.Cli.RedrawTest do
  # The redraw key on the pinned CLI (F-548), sent as the `Inlet` sends it: the key the release's
  # reading names (`Screen.redraw_key/1`), by `Tmux.write/4` under the session's tag check. Run
  # by `mix test.cli`, never by the gates. Each pane is written to the records folder.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{Screen, ScriptedApi, TestHost, Tmux}

  @script %{"redraw" => [{:text, "Ready for the redraw."}]}

  # F-544 measured Ctrl-L on a box with text by `send-keys`; this sends it by caf's own key
  # path. The sentinel key Q comes after it: keys are taken in order, so the box reading its
  # text with Q after it means the key was taken and kept the text.
  test "caf's redraw key keeps a box's text and sends nothing" do
    ctx = ready!()
    asked = messages(ctx)

    keys(ctx, ["-l", "kept text"])
    box!(ctx, "the typed text", &(&1 == {:text, "kept text"}))
    assert {:ok, :sent} = redraw!(ctx)
    keys(ctx, ["-l", "Q"])
    box!(ctx, "the text after the redraw", &(&1 == {:text, "kept textQ"}))

    assert messages(ctx) == asked
    refute transcript(ctx, ctx.main) =~ "kept text"
  end

  # Garbles the pane as the real one was: the screen cleared and written over from outside
  # Claude Code, through the pane's terminal. `Screen` reads it unrecognized, and one redraw key
  # sent by caf's key path draws it whole again, its box empty. Each pane and its reading is
  # written to the records folder and printed.
  test "a pane written over from outside reads unrecognized, and caf's one redraw mends it" do
    ctx = ready!()
    out = records_dir(ctx)
    File.mkdir_p!(out)

    tty = ctx |> tmux!(["display-message", "-p", "-t", "=#{ctx.main}:", "\#{pane_tty}"])
    tty = tty |> elem(0) |> String.trim()
    File.write!(tty, overwrite())
    write!(ctx, out, "written-over", await_unrecognized!(ctx))

    assert {:ok, :sent} = redraw!(ctx)
    after_key = box!(ctx, "the pane after the redraw", &(&1 == :empty))
    write!(ctx, out, "written-over-redrawn", after_key)
  end

  # A storm of resizes did not garble the pane: Claude Code draws it whole at its last size,
  # and it reads idle before the redraw key as after it.
  test "a storm of resizes leaves the pane readable, before and after caf's redraw key" do
    ctx = ready!()
    out = records_dir(ctx)
    File.mkdir_p!(out)

    for n <- 1..60 do
      width = if rem(n, 2) == 0, do: 200, else: 60 + rem(n * 7, 100)
      tmux!(ctx, ["resize-window", "-t", "=#{ctx.main}:", "-x", "#{width}", "-y", "50"])
    end

    tmux!(ctx, ["resize-window", "-t", "=#{ctx.main}:", "-x", "200", "-y", "50"])
    write!(ctx, out, "resize-storm", box!(ctx, "the pane after the storm", &(&1 == :empty)))
    assert {:ok, :sent} = redraw!(ctx)
    write!(ctx, out, "resize-storm-redrawn", box!(ctx, "the pane redrawn", &(&1 == :empty)))
  end

  defp ready! do
    ctx = start_cli_tree!("redraw", @script)
    op(ctx, :start_main, [ctx.project, ctx.main, "go redraw", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_state!(ctx, ctx.main, "idle", 180_000)
    await_screen!(ctx, ctx.main, "Ready for the redraw.", 60_000)
    ctx
  end

  # The screen cleared from outside Claude Code, then lines drawn over every row and words one
  # to a row at the right edge, as the real garbled pane showed: no box and no footer.
  defp overwrite do
    over = for row <- 1..50, do: "\e[#{row};#{rem(row * 13, 90) + 1}Hdrawn over line #{row} "
    edge = for row <- 10..50, do: "\e[#{row};196Hw#{row}"
    IO.iodata_to_binary(["\e[2J", over, edge])
  end

  defp redraw!(ctx) do
    {:ok, key} = Screen.redraw_key("2.1.322")
    {:ok, server} = Tmux.CLI.new(TestHost.programs(), {:socket, Path.join(ctx.home, "tmux.sock")})
    {:ok, panes} = Tmux.list_panes(server)
    %{pane: pane} = Enum.find(panes, &match?(%{tag: tag} when tag == ctx.main, &1))
    Tmux.write(server, pane, ctx.main, {:keys, [key]})
  end

  defp await_unrecognized!(ctx) do
    await_reading!(
      ctx,
      ctx.main,
      "the pane unrecognized",
      fn ->
        case reading(ctx, ctx.main) do
          {:unknown, {:unrecognized, _}} = r -> {:ok, r}
          other -> {:not_yet, other}
        end
      end,
      30_000
    )
  end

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

  defp write!(ctx, out, what, reading) do
    File.write!(Path.join(out, what <> ".txt"), capture(ctx, ctx.main))
    File.write!(Path.join(out, what <> ".ansi"), capture(ctx, ctx.main, true))
    File.write!(Path.join(out, what <> ".reading"), inspect(reading) <> "\n")
    IO.puts("#{what}: #{inspect(reading)}")
  end

  defp keys(ctx, args), do: {_, 0} = tmux!(ctx, ["send-keys", "-t", "=#{ctx.main}:" | args])

  defp tmux!(ctx, args) do
    args = ["-S", Path.join(ctx.home, "tmux.sock") | args]
    System.cmd(TestHost.program!(:tmux), args, stderr_to_stdout: true)
  end

  defp messages(ctx),
    do: ctx.api |> ScriptedApi.requests() |> Enum.filter(&is_nil(&1.host))
end
