defmodule CodingAgentFramework.PanePartialWatchTest do
  @moduledoc """
  `pane.partial` events from `PaneWatch` on a real tmux server this test owns. The pane runs
  `ScreenStandIn.drawer!/2`, which draws 2.1.322's captures (`turn-running`, and
  `turn-ended-after-tool`'s idle bottom) with a reply's lines put above the spinner, escapes and
  all. The transcript is a file the test writes, as Claude Code writes its lines.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{PaneWatch, ScreenStandIn, Tmux}
  alias CodingAgentFramework.Tmux.CLI

  @release "2.1.322"
  @mark "\e[38;5;231m⏺\e[39m "

  setup do
    dir = test_dir()

    {:ok, server} =
      CLI.new(programs(), {:socket, Path.join(dir, "tmux.sock")}, timeout: scaled(5_000))

    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(dir) end)
    path = Path.join(dir, "s-alpha.jsonl")
    File.write!(path, line(%{type: "user", uuid: "u1", message: %{content: "Go."}}))
    locate = fn "alpha" -> {:ok, %{release: @release, session: "s-alpha", transcript: path}} end
    panes = Path.join(dir, "alpha")
    File.mkdir_p!(panes)
    ScreenStandIn.draw!(panes, running([]))
    {:ok, _} = Tmux.new_session(server, "alpha", [ScreenStandIn.drawer!(panes)], size: {120, 40})
    assert {:ok, _} = await(fn -> if ScreenStandIn.draws(panes) > 0, do: {:ok, :drawn} end)
    watch = start_supervised!({PaneWatch, tmux: server, locate: locate})
    {:ok, server: server, path: path, panes: panes, watch: watch}
  end

  defp rows(name),
    do:
      File.read!(Path.join(ScreenStandIn.fixtures(@release), name))
      |> String.trim_trailing("\n")
      |> String.split("\n")

  # `turn-running`: the prompt's echo on row 6, the spinner from row 34; the reply between.
  defp running(reply) do
    rows = rows("turn-running.ansi")
    screen(Enum.take(rows, 7) ++ [""] ++ reply, Enum.drop(rows, 34), length(rows))
  end

  # The same, with `turn-ended-after-tool`'s bottom: the done line, the box and the idle mode
  # line.
  defp ended(reply) do
    rows = rows("turn-running.ansi")
    bottom = rows("turn-ended-after-tool.ansi") |> Enum.drop(34)
    screen(Enum.take(rows, 7) ++ [""] ++ reply ++ [""], bottom, length(rows))
  end

  defp screen(top, bottom, height),
    do:
      Enum.join(top ++ List.duplicate("", height - length(top) - length(bottom)) ++ bottom, "\n")

  # Draws `screen` and waits for the drawer to say it drew.
  defp show(ctx, screen) do
    n = ScreenStandIn.draws(ctx.panes)
    ScreenStandIn.draw!(ctx.panes, screen)
    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == "alpha" && &1.pane))
    {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:keys, ["Enter"]})
    assert {:ok, _} = await(fn -> if ScreenStandIn.draws(ctx.panes) > n, do: {:ok, :drawn} end)
  end

  defp write(ctx, lines), do: File.write!(ctx.path, lines, [:append])
  defp line(map), do: JSON.encode!(map) <> "\n"

  defp reply(uuid, text),
    do:
      line(%{
        type: "assistant",
        uuid: uuid,
        message: %{id: "m-" <> uuid, content: [%{type: "text", text: text}]}
      })

  defp turn_ended, do: line(%{type: "system", subtype: "turn_duration", durationMs: 900})

  # The next reply text of `turn`. The drawer clears the screen before it draws, so a read between
  # the two finds no known screen, and `PaneWatch` rightly says so once. Such an event takes a
  # `seq` of its own: each one is checked to follow `seq`, and passed over.
  defp next_partial(turn, seq) do
    assert_receive %{event: "pane.partial", turn: ^turn} = e, scaled(5_000)
    assert e.seq == seq + 1
    if e[:state] == :unreadable, do: next_partial(turn, e.seq), else: e
  end

  test "a reply is sent as it is drawn, then once written, its final with the transcript's text",
       ctx do
    assert {:ok, _} = PaneWatch.watch(ctx.watch, "alpha")
    assert_receive %{event: "pane.activity", state: :working}, scaled(5_000)

    show(ctx, running([@mark <> "Hello"]))

    e = next_partial("u1", 0)
    assert %{agent: "alpha", session: "s-alpha", index: 0, text: "Hello"} = e
    assert %{clipped: false, final: false, message_uuid: nil} = e
    assert is_integer(e.at)

    show(ctx, running([@mark <> "Hello", "  world."]))

    e = next_partial("u1", e.seq)
    assert %{text: "Hello\nworld.", final: false} = e

    write(ctx, reply("a1", "Hello\n**world**."))

    f = next_partial("u1", e.seq)
    assert %{index: 0, final: true, message_uuid: "a1", text: "Hello\n**world**."} = f

    # The turn ends: the reply is whole, so nothing more is sent of it.
    write(ctx, turn_ended())
    show(ctx, ended([@mark <> "Hello", "  world."]))
    assert_receive %{event: "pane.activity", state: :idle}, scaled(5_000)
    refute_received %{event: "pane.partial", text: _}
  end

  test "a reply whose turn ended before its line was written gets a final with no uuid", ctx do
    assert {:ok, _} = PaneWatch.watch(ctx.watch, "alpha")
    assert_receive %{event: "pane.activity", state: :working}, scaled(5_000)
    show(ctx, running([@mark <> "Half a rep"]))
    e = next_partial("u1", 0)
    assert %{text: "Half a rep", final: false} = e

    interrupt = %{type: "text", text: "[Request interrupted by user]"}

    write(
      ctx,
      line(%{type: "user", uuid: "i1", message: %{content: [interrupt]}}) <> turn_ended()
    )

    show(ctx, ended([@mark <> "Half a rep"]))

    f = next_partial("u1", e.seq)
    assert %{index: 0, text: "Half a rep", final: true, message_uuid: nil} = f
  end

  test "an agent with no transcript known gets no partial", ctx do
    locate = fn _ -> {:ok, %{release: @release, session: nil, transcript: nil}} end
    bare = start_supervised!({PaneWatch, tmux: ctx.server, locate: locate}, id: :bare)
    show(ctx, running([@mark <> "Hello"]))
    assert {:ok, _} = PaneWatch.watch(bare, "alpha")
    assert_receive %{event: "pane.activity", state: :working}, scaled(5_000)
    # A second change of the pane, and its read: still no partial.
    show(ctx, running([@mark <> "Hello", "  again"]))
    show(ctx, ended([@mark <> "Hello", "  again"]))
    assert_receive %{event: "pane.activity", state: :idle}, scaled(5_000)
    refute_received %{event: "pane.partial"}
  end

  # `locate` tells the test each read it starts, so the test knows when a read began after the
  # path changed: of two such reads, the first has ended before the second starts.
  test "a transcript that changes under a watch is read again from its start", ctx do
    test = self()
    {:ok, where} = start_supervised({Agent, fn -> ctx.path end})

    locate = fn "alpha" ->
      path = Agent.get(where, & &1)
      send(test, {:located, path})
      {:ok, %{release: @release, session: Path.basename(path, ".jsonl"), transcript: path}}
    end

    moving = start_supervised!({PaneWatch, tmux: ctx.server, locate: locate}, id: :moving)
    assert {:ok, _} = PaneWatch.watch(moving, "alpha")
    # The first read has seen the screen with no reply, so the next text is a new one.
    assert_receive %{event: "pane.activity", state: :working}, scaled(5_000)
    show(ctx, running([@mark <> "First"]))
    assert %{text: "First", final: false} = next_partial("u1", 0)

    # A new session's transcript, shorter than the old one's place, under the same watch.
    show(ctx, running([]))
    path = Path.join(Path.dirname(ctx.path), "s-beta.jsonl")
    File.write!(path, line(%{type: "user", uuid: "u2", message: %{content: "Go"}}))
    assert File.stat!(path).size < File.stat!(ctx.path).size
    Agent.update(where, fn _ -> path end)
    assert_receive {:located, ^path}, scaled(5_000)
    assert_receive {:located, ^path}, scaled(5_000)

    show(ctx, running([@mark <> "Second"]))

    # The new turn's `seq` starts again at 1.
    e = next_partial("u2", 0)
    assert %{session: "s-beta", index: 0, text: "Second", final: false} = e

    File.write!(path, reply("b1", "Second."), [:append])

    f = next_partial("u2", e.seq)
    assert %{index: 0, final: true, message_uuid: "b1", text: "Second."} = f
  end
end
