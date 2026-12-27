defmodule CodingAgentFramework.Store.QueuedTest do
  @moduledoc """
  `Store.Queued` (F-860): `take/1` takes every copy of a message queued and leaves the rest in
  their order, and a copy that comes after the take stays for the next check. `again/4` keeps
  one bounded timer pending at a time.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [scaled: 1]
  alias CodingAgentFramework.Store.Queued

  doctest Queued

  defp left do
    receive do
      m -> [m | left()]
    after
      0 -> []
    end
  end

  test "a thousand copies queued are taken at once, and the other messages keep their order" do
    for n <- 1..1_000 do
      send(self(), :check)
      if rem(n, 250) == 0, do: send(self(), {:other, n})
    end

    send(self(), {:"$gen_cast", :cue})
    assert Queued.take(:check) == 1_000
    assert Queued.take(:check) == 0
    assert Queued.take({:"$gen_cast", :cue}) == 1
    assert left() == for(n <- [250, 500, 750, 1_000], do: {:other, n})
  end

  test "a copy that comes after the take stays queued for the next check" do
    send(self(), :check)
    assert Queued.take(:check) == 1
    send(self(), :check)
    assert_received :check
  end

  test "a timer fired is no longer pending, so a failed check arms a new one" do
    ref = Queued.again({:unknown, :timeout}, nil, :check, 1)
    assert_receive :check, scaled(5_000)
    again = Queued.again({:unknown, :timeout}, ref, :check, 1)
    assert is_reference(again) and again != ref
    assert_receive :check, scaled(5_000)
  end
end
