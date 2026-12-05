defmodule CodingAgentFramework.IntakeInjectedTest do
  @moduledoc """
  The blocks Claude Code 2.1.322 writes into a turn itself (F-430c), removed from a prompt to
  leave what a person typed.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.InjectedTurns
  alias CodingAgentFramework.Intake.Injected

  doctest Injected
  doctest InjectedTurns

  test "each turn of the pinned release leaves nothing typed" do
    turns = InjectedTurns.all()
    assert map_size(turns) == 7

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
end
