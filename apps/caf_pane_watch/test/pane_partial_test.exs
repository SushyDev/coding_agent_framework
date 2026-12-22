defmodule CodingAgentFramework.PanePartialTest do
  @moduledoc """
  `PanePartial`'s rules, one test each, on transcript lines and screens the test writes: each
  is a guard of `model/tla/PanePartial.tla` whose break TLC fails.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.PanePartial

  doctest PanePartial

  defp prompt(uuid), do: line(%{type: "user", uuid: uuid, message: %{content: "Go."}})

  defp reply(uuid, text),
    do:
      line(%{
        type: "assistant",
        uuid: uuid,
        message: %{id: "m-" <> uuid, content: [%{type: "text", text: text}]}
      })

  defp tool(uuid) do
    call = %{type: "tool_use", id: "tu-" <> uuid, name: "Bash", input: %{command: "ls"}}
    line(%{type: "assistant", uuid: uuid, message: %{id: "m-" <> uuid, content: [call]}})
  end

  defp ended, do: line(%{type: "system", subtype: "turn_duration", durationMs: 900})
  defp line(map), do: JSON.encode!(map) <> "\n"

  defp text(text), do: {:ok, %{text: text, clipped: false}}

  # One read: the transcript's new bytes, then the screen, as `PaneWatch` runs it.
  defp read(s, bytes, screen, grew \\ false),
    do: PanePartial.step(PanePartial.take(s, bytes), screen, grew)

  # A watch whose first read is of `bytes` and `screen`, by default a prompt's echo.
  defp watched(bytes, screen \\ {:ok, :past}) do
    {s, nil} = read(PanePartial.new(nil), bytes, screen)
    s
  end

  test "partials of the reply as it grows, then its final with the transcript's text" do
    s = watched(prompt("u1"))

    assert {s, %{index: 0, seq: 1, text: "Hello", final: false, message_uuid: nil} = e} =
             read(s, "", text("Hello"))

    assert %{event: "pane.partial", turn: "u1", clipped: false} = e
    # Changes only.
    assert {s, nil} = read(s, "", text("Hello"))
    assert {s, %{seq: 2, text: "Hello there."}} = read(s, "", text("Hello there."))

    assert {s, %{index: 0, seq: 3, final: true, message_uuid: "a1", text: "Hello **there**."}} =
             read(s, reply("a1", "Hello **there**."), text("Hello there."))

    # Fresh text only: the reply whole on the screen is not the next one.
    assert {s, nil} = read(s, "", text("Hello there."))
    assert {s, nil} = read(s, tool("t1"), {:ok, :past})
    assert {_s, %{index: 1, seq: 4, text: "Next"}} = read(s, "", text("Next"))
  end

  test "a read across which the transcript grew sends nothing" do
    s = watched(prompt("u1"))
    {s, %{seq: 1}} = read(s, "", text("Hello"))
    assert {s2, nil} = read(s, reply("a1", "Hello."), text("Hello."), true)
    # The next read sends the final first.
    assert {_s, %{final: true, message_uuid: "a1"}} = read(s2, "", text("Hello."))
  end

  test "a reply whose turn ended before its line was written gets a final with no uuid" do
    s = watched(prompt("u1"))
    {s, %{seq: 1}} = read(s, "", text("Half a rep"))
    {s, %{state: :unreadable, why: "unrecognized"}} = read(s, "", {:unknown, "unrecognized"})
    # An unreadable screen is said once a spell.
    assert {s, nil} = read(s, "", {:unknown, "unrecognized"})

    assert {_s, %{index: 0, final: true, message_uuid: nil, text: "Half a rep", seq: 3}} =
             read(
               s,
               line(%{
                 type: "user",
                 uuid: "i1",
                 message: %{content: [%{type: "text", text: "[Request interrupted by user]"}]}
               }) <> ended(),
               {:ok, :past}
             )
  end

  test "a watch's first read sends no reply already whole, and a new turn starts index and seq" do
    s = watched(prompt("u1") <> reply("a1", "Old."), text("Old."))
    # The reply is whole, and no block that is no reply was read since: it is not sent.
    assert {s, nil} = read(s, "", text("Old."))
    assert {s, nil} = read(s, ended() <> prompt("u2"), {:ok, :past})
    assert {s, %{turn: "u2", index: 0, seq: 1, text: "New"}} = read(s, "", text("New"))

    # A later watch of the agent goes on with the turn's seq.
    again = PanePartial.new(PanePartial.seq(s))

    {again, nil} =
      read(again, prompt("u1") <> reply("a1", "Old.") <> ended() <> prompt("u2"), {:ok, :past})

    assert PanePartial.at(again) > 0
    assert {_again, %{turn: "u2", seq: 2}} = read(again, "", text("New text"))
  end

  test "a read longer than one slice of the fold reads as the same bytes read in two" do
    turns =
      Enum.map_join(1..2_000, &(prompt("u#{&1}") <> reply("a#{&1}", "Reply #{&1}.") <> ended()))

    cut = String.slice(reply("a-last", "Cut"), 0..20)
    bytes = turns <> prompt("u-last") <> cut
    assert byte_size(bytes) > 300_000

    whole = PanePartial.take(PanePartial.new(nil), bytes)
    first = PanePartial.take(PanePartial.new(nil), binary_part(bytes, 0, 1_000))
    rest = binary_part(bytes, PanePartial.at(first), byte_size(bytes) - PanePartial.at(first))
    two = PanePartial.take(first, rest)

    # The cut line is left for the next read; the newest turn is the one kept.
    assert PanePartial.at(whole) == byte_size(bytes) - byte_size(cut)
    assert PanePartial.at(two) == PanePartial.at(whole)
    assert {whole, nil} = PanePartial.step(whole, {:ok, :past}, false)
    assert {_, %{turn: "u-last", index: 0, seq: 1}} = PanePartial.step(whole, text("Cu"), false)
    assert {two, nil} = PanePartial.step(two, {:ok, :past}, false)
    assert {_, %{turn: "u-last", index: 0, seq: 1}} = PanePartial.step(two, text("Cu"), false)
  end
end
