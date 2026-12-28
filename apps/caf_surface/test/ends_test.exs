defmodule CodingAgentFramework.EndsTest do
  @moduledoc """
  `Ends` (F-311): at its start, the tree's, and at each cue, every agent that ended has its
  owner's end acted on first, then its names are handed to the sweep. A cue of no ended agent
  sweeps nothing.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Ends

  test "the start and each cue act on the ended agents, then sweep their names" do
    me = self()

    ended = fn
      :all -> ["app-a", "app-b"]
      [4] -> ["app-c"]
      {:names, ["app-d", "app-e"]} -> ["app-d"]
      {:host, "mac"} -> ["app-d", "app-f"]
      _ -> []
    end

    ends =
      start_supervised!(
        {Ends,
         ended: ended,
         tokens: &send(me, {:tokens, &1}),
         act: &send(me, {:act, &1}),
         sweep: &send(me, {:sweep, &1})}
      )

    assert_receive {:tokens, ["app-a", "app-b"]}
    assert_receive {:act, "app-a"}
    assert_receive {:act, "app-b"}
    assert_receive {:sweep, ["app-a", "app-b"]}

    Ends.cue(ends, %{topic: "sessions:ws", ids: [4]})
    assert_receive {:tokens, ["app-c"]}
    assert_receive {:act, "app-c"}
    assert_receive {:sweep, ["app-c"]}

    Ends.cue(ends, %{topic: "sessions:ws", ids: [5]})
    Ends.cue(ends, %{topic: "sessions:ws", ids: [4]})
    # Cues are taken in order, so once the second's sweep came, the first's would have.
    assert_receive {:act, "app-c"}
    assert_receive {:sweep, ["app-c"]}
    refute_received {:sweep, _}

    # The cue of a host names its agents, or none when it may have lost some.
    Ends.cue(ends, %{topic: "host_agents:mac", ids: ["app-d", "app-e"]})
    assert_receive {:act, "app-d"}
    assert_receive {:sweep, ["app-d"]}
    Ends.cue(ends, %{topic: "host_agents:mac"})
    assert_receive {:sweep, ["app-d", "app-f"]}
  end
end
