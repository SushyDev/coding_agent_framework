defmodule CodingAgentFramework.IntakeInjectedTest do
  @moduledoc """
  The blocks Claude Code 2.1.322 writes into a turn itself (F-430c), removed from a prompt to
  leave what a person typed, and only those: a person's words are never lost.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.InjectedTurns
  alias CodingAgentFramework.Intake.Injected
  alias CodingAgentFramework.Intake.Injected.Release

  doctest Injected
  doctest Release
  doctest InjectedTurns

  test "each turn of the pinned release leaves nothing typed" do
    turns = InjectedTurns.all()
    assert map_size(turns) == 8

    for {name, text} <- turns, do: assert(Injected.typed(text) == "", name)
  end

  test "a person's text mixed with an injected block is kept" do
    note = "Add a changelog entry.\n<system-reminder>\nA note.\n</system-reminder>"
    assert Injected.typed(note) == "Add a changelog entry."

    before = "Fix the footer too.\n" <> InjectedTurns.read("task_notification")
    assert Injected.typed(before) == "Fix the footer too."

    peer = InjectedTurns.read("cross_session_while_working") <> "\n\nAnd rename the button."
    assert Injected.typed(peer) == "And rename the button."

    handback = InjectedTurns.read("subagent_handback_bare") <> "\n\nThen ship it."
    assert Injected.typed(handback) == "Then ship it."
  end

  test "text after a notification is kept unless it is the release's own" do
    for name <- ~w(task_notification task_notification_checkin task_notification_stall) do
      text = InjectedTurns.read(name) <> "\nNow deploy it."
      assert Injected.typed(text) == "Now deploy it.", name
    end

    # A trailing text that only begins like the release's is kept whole.
    cut = InjectedTurns.read("task_notification") <> "\nThis is a check-in, not a completion."
    assert Injected.typed(cut) == "This is a check-in, not a completion."
  end

  test "a peer's frame is removed only as the release writes it" do
    peer = InjectedTurns.read("cross_session_message")

    # The person's text right after the frame, with no guidance between.
    [lead_and_envelope, _guidance] = String.split(peer, "\n\n", parts: 2)
    assert Injected.typed(lead_and_envelope <> "\n\nPlease review it.") == "Please review it."

    # A paragraph after the envelope that is not the release's guidance is kept.
    unknown = lead_and_envelope <> "\n\nThis came from me, not a peer."
    assert Injected.typed(unknown) == "This came from me, not a peer."

    # A person quoting the lead line, with no envelope under it, keeps all of it.
    quoted = "Another Claude session sent a message:\nwhy does this show up?"
    assert Injected.typed(quoted) == quoted

    # Line endings written as CRLF.
    assert Injected.typed(String.replace(peer, "\n", "\r\n")) == ""
  end

  test "a typed hand-back line with no indented report under it is kept" do
    line = Release.handback() <> "\nwhat does this line mean?"
    assert Injected.typed(line) == line
  end

  test "nested envelopes go with the outer one, and an opening with no close is kept" do
    nested = "<system-reminder>a<system-reminder>b</system-reminder>c</system-reminder>Typed"
    assert Injected.typed(nested) == "Typed"

    unclosed = "<system-reminder>\nKeep this."
    assert Injected.typed(unclosed) == unclosed
  end

  test "the read is linear: many unclosed openings, and a prompt past the limit kept whole" do
    many = String.duplicate("<system-reminder>\n<task-notification>\n", 6_000)
    assert byte_size(many) < Injected.limit()

    {micros, kept} = :timer.tc(fn -> Injected.typed(many) end)
    assert kept == String.trim(many)
    assert micros < 500_000, "#{micros} µs"

    closed = String.duplicate("<system-reminder>x</system-reminder>", 7_000)
    {micros, kept} = :timer.tc(fn -> Injected.typed(closed) end)
    assert kept == ""
    assert micros < 500_000, "#{micros} µs"

    huge = String.duplicate("<system-reminder>x</system-reminder>", 8_000)
    assert byte_size(huge) > Injected.limit()
    assert Injected.typed(huge) == huge
  end
end
