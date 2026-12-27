defmodule CodingAgentFramework.SubagentEndMeasureTest do
  # How much sooner a background subagent's row ends from its meta's `finished` than from its
  # end notice (F-594). A stand-in plays Claude Code's order: the subagent's last entry and the
  # flag, then the notice in the parent's file `@notice_after` ms later. A `Transcripts` reads on
  # its interval, and the test reads the row on each cue it announces.
  # Not a gate: `mix test --only measure test/subagent_end_measure_test.exs`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Transcripts

  @moduletag :measure
  @moduletag timeout: 120_000

  @interval 250
  @notice_after 3_000
  @rounds 5

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp side(map), do: line(Map.merge(%{isSidechain: true, agentId: "g1"}, map))

  defp meta(finished),
    do:
      line(
        Map.merge(
          %{toolUseId: "t1", agentType: "Explore"},
          if(finished, do: %{finished: true}, else: %{})
        )
      )

  # One run: ms from the flag's write to the row's end, read from the cues alone.
  defp run(dir, round, flag?) do
    path = Path.join(dir, "s#{round}.jsonl")
    sub = Path.join([dir, "s#{round}", "subagents"])
    File.mkdir_p!(sub)

    call = %{type: "tool_use", id: "t1", name: "Agent", input: %{description: "look"}}

    File.write!(
      path,
      line(%{type: "assistant", message: %{id: "m1", content: [call]}}) <>
        line(%{
          type: "user",
          toolUseResult: %{status: "async_launched", agentId: "g1"},
          message: %{content: [%{type: "tool_result", tool_use_id: "t1", content: "ok"}]}
        })
    )

    File.write!(Path.join(sub, "agent-g1.meta.json"), meta(false))

    File.write!(
      Path.join(sub, "agent-g1.jsonl"),
      side(%{type: "user", message: %{content: "go"}})
    )

    me = self()
    db = Path.join(dir, "t#{round}.db")
    opts = [programs: programs(), accounts: ["a"], db: db, interval: @interval]
    {:ok, t} = Transcripts.start_link(Keyword.put(opts, :notify, &send(me, {:cue, &1})))
    {:ok, _} = Transcripts.read(t, [{"a", "s#{round}", path}])

    last = %{
      type: "assistant",
      timestamp: "2026-12-12T10:00:00.000Z",
      message: %{id: "m9", content: []}
    }

    File.write!(Path.join(sub, "agent-g1.jsonl"), side(last), [:append])
    if flag?, do: File.write!(Path.join(sub, "agent-g1.meta.json"), meta(true))
    flagged = System.monotonic_time(:millisecond)

    notice =
      "<task-notification>\n<task-id>g1</task-id>\n<status>completed</status>\n</task-notification>"

    {:ok, writer} =
      Task.start(fn ->
        receive do
        after
          @notice_after ->
            File.write!(path, line(%{type: "user", message: %{content: notice}}), [:append])
        end
      end)

    ended = wait_end(t, round)
    Process.exit(writer, :kill)
    GenServer.stop(t)
    ended - flagged
  end

  defp wait_end(t, round) do
    assert_receive {:cue, _}, scaled(10_000)
    {:ok, row} = Transcripts.session(t, "a", "s#{round}")

    case row.subagents["t1"] do
      %{state: :ended} -> System.monotonic_time(:millisecond)
      _ -> wait_end(t, round)
    end
  end

  test "a row ends from the meta's flag, not the notice #{@notice_after} ms after it" do
    dir = test_dir()
    from_flag = for round <- 1..@rounds, do: run(dir, round, true)
    from_notice = for round <- 1..@rounds, do: run(dir, round + @rounds, false)

    IO.puts(
      "F-594 end after the flag, ms (interval #{@interval}, notice #{@notice_after} later): " <>
        "from the flag #{inspect(from_flag)}, from the notice alone #{inspect(from_notice)}"
    )

    assert Enum.max(from_flag) < @notice_after
    assert Enum.min(from_notice) >= @notice_after
  end
end
