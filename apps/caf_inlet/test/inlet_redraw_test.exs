defmodule CodingAgentFramework.Screen.Reading.V9_9_9 do
  @moduledoc """
  A release for this test alone: 2.1.322's reading with no redraw key, as a release whose
  captures never showed one (F-548).
  """
  def reading, do: %{CodingAgentFramework.Screen.Reading.V2_1_322.reading() | redraw: nil}
end

defmodule CodingAgentFramework.InletRedrawTest do
  @moduledoc """
  The typed write's redraw (F-548, `model/tla/Inlet.tla`), on the `Tmux` fake: each screen is
  a captured 2.1.322 fixture the test sets, and the fake keeps every write a pane received, so
  the test counts the keys. The fake's screen never changes by itself, so a redraw on it
  mends nothing: the stand-in tests (`Mailbox`'s typed test) play a pane that a redraw mends.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Inlet, ScreenStandIn, Tmux}
  alias CodingAgentFramework.Tmux.Fake

  @release "2.1.322"

  setup do
    {:ok, fake} = Fake.start_link(key: {"laptop", "fake"})
    server = Fake.new(fake, {"laptop", "fake"})
    {:ok, pane} = Tmux.new_session(server, "alpha", [program!(:cat)], size: {200, 50})
    {:ok, server: server, pane: pane, inlet: start_supervised!({Inlet, tmux: server, see: 200})}
  end

  # OneKeyPerSpell and OneNoticePerSpell's first half: the garbled capture reads unrecognized
  # while the turn check passes, so one Ctrl-L goes and the screen is read again. Still
  # unrecognized, the write is unknown and nothing is pasted. The next write in the spell is
  # refused with no key, and so is the one after.
  test "a garbled pane gets one redraw key, then unknown, then refusals with no key", ctx do
    Fake.set_screen(ctx.server, ctx.pane, fixture("garbled-pane.txt"))

    assert {:unknown, {:screen, :unrecognized}} = type(ctx, @release)
    assert Fake.received(ctx.server, ctx.pane) == [{:keys, ["C-l"]}]

    for _ <- 1..2, do: assert({:refused, {:screen, :unrecognized}} = type(ctx, @release))
    assert Fake.received(ctx.server, ctx.pane) == [{:keys, ["C-l"]}]
  end

  # A recognized read closes the spell: a box that holds text refuses, with no key (NoKeyOverText),
  # and a pane that goes garbled again after it gets one key more.
  test "a recognized read ends the spell, and a box with text gets no key", ctx do
    Fake.set_screen(ctx.server, ctx.pane, fixture("garbled-pane.txt"))
    assert {:unknown, {:screen, :unrecognized}} = type(ctx, @release)

    Fake.set_screen(ctx.server, ctx.pane, fixture("box-wrapped.txt"))
    assert {:refused, {:screen, %{state: :idle, box: {:lines, _}}}} = type(ctx, @release)
    assert Fake.received(ctx.server, ctx.pane) == [{:keys, ["C-l"]}]

    Fake.set_screen(ctx.server, ctx.pane, fixture("garbled-pane.txt"))
    assert {:unknown, {:screen, :unrecognized}} = type(ctx, @release)
    assert Fake.received(ctx.server, ctx.pane) == [{:keys, ["C-l"]}, {:keys, ["C-l"]}]
  end

  # A release whose reading names no redraw key sends nothing, and is unknown at once; the spell
  # it opens refuses the next write.
  test "a release with no redraw key sends nothing and answers unknown", ctx do
    Fake.set_screen(ctx.server, ctx.pane, fixture("garbled-pane.txt"))
    assert {:unknown, {:screen, :unrecognized}} = type(ctx, "9.9.9")
    assert {:refused, {:screen, :unrecognized}} = type(ctx, "9.9.9")
    assert Fake.received(ctx.server, ctx.pane) == []
  end

  # The turn is read before the screen: a turn that runs refuses, no read, no key.
  test "a turn running gets no key, whatever the screen", ctx do
    Fake.set_screen(ctx.server, ctx.pane, fixture("garbled-pane.txt"))
    turn = fn -> {:refused, :running} end
    opts = [release: @release, buffer: "caf-t", turn: turn]

    assert {:refused, {:turn, :running}} = Inlet.type(ctx.inlet, "alpha", "hi", opts)
    assert Fake.received(ctx.server, ctx.pane) == []
  end

  defp type(ctx, release),
    do:
      Inlet.type(ctx.inlet, "alpha", "hi", release: release, buffer: "caf-t", turn: fn -> :ok end)

  defp fixture(name), do: File.read!(Path.join(ScreenStandIn.fixtures(@release), name))
end
