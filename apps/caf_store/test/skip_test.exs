defmodule CodingAgentFramework.Store.SkipTest do
  @moduledoc """
  `Store.Skip.owe/4` and `repay/1` (F-790): owed messages are sent again one at a time, oldest
  first, and one that meets the busy store again stays first and ends the round.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Skip

  @moduletag :capture_log

  test "two owed: the oldest meets the busy store again, stays first, and the round ends" do
    me = self()

    work = fn busy? ->
      fn state ->
        send(me, :tried)
        if busy?, do: raise(Store.Busy, waited: 2001), else: state
      end
    end

    state = %{owed: [], repaying: nil}
    state = Skip.owe(Example, state, :first, work.(true))
    state = Skip.owe(Example, state, :second, work.(true))
    assert state.owed == [:first, :second]
    flush(:tried)

    # A round: only the oldest is sent, and it meets the busy store again.
    state = Skip.repay(state)
    assert_received :first
    refute_received :second
    state = Skip.owe(Example, state, :first, work.(true))
    assert state.owed == [:first, :second]
    assert state.repaying == nil
    assert_received :tried
    refute_received :tried
    refute_received _

    # The next round: the oldest runs and sends the next, which runs in its turn.
    state = Skip.repay(state)
    assert_received :first
    state = Skip.owe(Example, state, :first, work.(false))
    assert {state.owed, state.repaying} == {[:second], :second}
    assert_received :second
    state = Skip.owe(Example, state, :second, work.(false))
    assert {state.owed, state.repaying} == {[], nil}
    refute_received :first
    refute_received :second
  end

  test "a message the work owes itself is kept when the message runs" do
    state = Skip.owe(Example, %{owed: [:mine]}, :mine, &%{&1 | owed: &1.owed ++ [:more]})
    assert state.owed == [:more]
  end

  defp flush(message) do
    receive do
      ^message -> flush(message)
    after
      0 -> :ok
    end
  end
end
