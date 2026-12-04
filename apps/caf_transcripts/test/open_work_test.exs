defmodule CodingAgentFramework.Transcripts.OpenWorkTest do
  # F-443: the background commands and subagents a session has open, read from its transcript
  # in the shapes Claude Code 2.1.322 writes.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Transcripts.Fold

  @t0 "2026-12-04T09:00:00.000Z"
  @at0 1_796_374_800_000

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp use_line(id, name, input, at \\ @t0) do
    line(%{
      "type" => "assistant",
      "timestamp" => at,
      "message" => %{
        "id" => "m-" <> id,
        "content" => [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}]
      }
    })
  end

  defp result_line(id, result, extra \\ %{}) do
    block = Map.merge(%{"type" => "tool_result", "tool_use_id" => id, "content" => "ok"}, extra)

    line(%{
      "type" => "user",
      "timestamp" => @t0,
      "toolUseResult" => result,
      "message" => %{"content" => [block]}
    })
  end

  defp notice(task, tool_use) do
    text =
      "<task-notification>\n<task-id>#{task}</task-id>\n<tool-use-id>#{tool_use}</tool-use-id>\n" <>
        "<status>completed</status>\n<summary>done</summary>\n</task-notification>"

    line(%{"type" => "user", "timestamp" => @t0, "message" => %{"content" => text}})
  end

  defp bash(id, command, extra \\ %{}),
    do:
      use_line(id, "Bash", Map.merge(%{"command" => command, "run_in_background" => true}, extra))

  defp started(id, task), do: result_line(id, %{"backgroundTaskId" => task})

  defp fold(bytes) do
    {:ok, fold} = Fold.take(Fold.new(), bytes)
    fold
  end

  test "a background command is open until its completion notification" do
    open = bash("tu-1", "mix test", %{"description" => "Run the tests"}) <> started("tu-1", "b1")

    assert %{"tu-1" => shell} = fold(open).shells
    assert shell == %{id: "b1", summary: "Run the tests", started_at: @at0, until: nil}

    assert fold(open <> notice("b1", "tu-1")).shells == %{}

    # A foreground call and a call whose result names no task open none.
    foreground = use_line("tu-2", "Bash", %{"command" => "ls"}) <> result_line("tu-2", %{})
    refused = bash("tu-3", "ls") <> result_line("tu-3", nil, %{"is_error" => true})
    assert fold(foreground <> refused).shells == %{}
  end

  test "a notification that names only the call closes the command whose result was not read" do
    assert fold(bash("tu-1", "make") <> notice("b9", "tu-1")).shells == %{}
  end

  # A foreground call that passes its timeout, or that a person backgrounds, runs on as a task.
  test "a foreground Bash call moved to the background is open until its notification" do
    call = %{"command" => "mix test --wait 300", "description" => "Tests", "timeout" => 120_000}
    moved = use_line("tu-1", "Bash", call) <> started("tu-1", "b1")

    assert %{"tu-1" => shell} = fold(moved).shells
    # Its timeout bounded only the foreground wait; the command's own bound stays.
    assert shell == %{id: "b1", summary: "Tests", started_at: @at0, until: @at0 + 300_000}

    by_person = use_line("tu-2", "Bash", %{"command" => "make"}) <> started("tu-2", "b2")
    assert %{"tu-2" => %{id: "b2", summary: "make", until: nil}} = fold(by_person).shells

    assert fold(moved <> notice("b1", "tu-1")).shells == %{}
    stop = use_line("tu-3", "TaskStop", %{"task_id" => "b2"}) <> result_line("tu-3", %{})
    assert fold(by_person <> stop).shells == %{}
  end

  test "a background command is closed by a TaskStop of its id that did not fail" do
    open = bash("tu-1", "tail -f build.log") <> started("tu-1", "b1")
    stop = use_line("tu-2", "TaskStop", %{"task_id" => "b1"})

    assert %{"tu-1" => %{summary: "tail -f build.log"}} = fold(open <> stop).shells
    failed = result_line("tu-2", nil, %{"is_error" => true})
    assert %{"tu-1" => _} = fold(open <> stop <> failed).shells
    assert fold(open <> stop <> failed).stops == %{}
    assert fold(open <> stop <> result_line("tu-2", %{})).shells == %{}

    # The older input names it `shell_id`.
    old = use_line("tu-2", "TaskStop", %{"shell_id" => "b1"}) <> result_line("tu-2", %{})
    assert fold(open <> old).shells == %{}
  end

  test "a subagent is open until its hand-back, and a TaskStop of its id ends it" do
    spawn = use_line("tu-1", "Agent", %{"description" => "Look around"})
    launched = result_line("tu-1", %{"status" => "async_launched", "agentId" => "ag1"})

    assert %{state: :background, agent_id: "ag1"} = fold(spawn <> launched).subagents["tu-1"]

    handed = notice("ag1", "tu-1")
    assert %{state: :ended} = fold(spawn <> launched <> handed).subagents["tu-1"]

    stop = use_line("tu-2", "TaskStop", %{"task_id" => "ag1"}) <> result_line("tu-2", %{})
    assert %{state: :ended, status: "stopped"} = fold(spawn <> launched <> stop).subagents["tu-1"]

    # A subagent run in the foreground ends with its call's result.
    done = result_line("tu-1", %{"status" => "completed", "agentId" => "ag1"})
    assert %{state: :ended} = fold(spawn <> done).subagents["tu-1"]
  end

  test "until comes from the call's timeout or a --timeout or --wait in its command, else nil" do
    until = fn id, command, extra ->
      fold(bash(id, command, extra) <> started(id, "b-" <> id)).shells[id].until
    end

    assert until.("a", "make", %{"timeout" => 90_000}) == @at0 + 90_000
    assert until.("b", "bin/check --timeout 30", %{}) == @at0 + 30_000
    assert until.("c", "gh run watch --wait=120", %{}) == @at0 + 120_000
    # The nearest bound.
    assert until.("d", "x --timeout 30", %{"timeout" => 10_000}) == @at0 + 10_000
    # No bound, or one that is not whole seconds: no hint.
    assert until.("e", "tail -n 60 build.log", %{}) == nil
    assert until.("f", "x --timeout 2h", %{}) == nil
    assert until.("g", "x --timeout 1.5", %{}) == nil
  end

  test "a summary without a description is the command's first 80 characters" do
    long = String.duplicate("a", 100)
    assert fold(bash("tu-1", long)).shells["tu-1"].summary == String.duplicate("a", 80)
  end

  test "a fold rebuilt from the whole file equals the fold read in pieces" do
    bytes =
      Enum.join([
        bash("tu-1", "mix test --timeout 60"),
        started("tu-1", "b1"),
        bash("tu-2", "tail -f build.log"),
        started("tu-2", "b2"),
        use_line("tu-3", "Agent", %{"description" => "Look"}),
        result_line("tu-3", %{"status" => "async_launched", "agentId" => "ag1"}),
        notice("b1", "tu-1"),
        use_line("tu-4", "TaskStop", %{"task_id" => "b9"})
      ])

    whole = fold(bytes)

    # Every cut, as a live read sees a file grow line by line or mid-line.
    for cut <- [1, 50, 300, div(byte_size(bytes), 2), byte_size(bytes) - 3] do
      {:ok, first} = Fold.take(Fold.new(), binary_part(bytes, 0, cut))
      from = Fold.read_from(first)
      {:ok, live} = Fold.take(first, binary_part(bytes, from, byte_size(bytes) - from))
      assert live == whole
    end

    assert Map.keys(whole.shells) == ["tu-2"]
    assert %{"tu-4" => {"b9", _}} = whole.stops
  end
end
