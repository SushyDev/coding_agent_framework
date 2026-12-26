defmodule CodingAgentFramework.Transcripts.OpenWorkTest do
  # F-443: the background commands and subagents a session has open, read from its transcript
  # in the shapes Claude Code 2.1.322 writes.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Transcripts.{Fold, Table}

  @t0 "2026-12-04T09:00:00.000Z"
  @at0 1_796_374_800_000

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp stamp(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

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

  defp notice_text(task, tool_use, status) do
    "<task-notification>\n<task-id>#{task}</task-id>\n<tool-use-id>#{tool_use}</tool-use-id>\n" <>
      "<status>#{status}</status>\n<summary>done</summary>\n</task-notification>"
  end

  defp notice(task, tool_use, status \\ "completed") do
    text = notice_text(task, tool_use, status)
    line(%{"type" => "user", "timestamp" => @t0, "message" => %{"content" => text}})
  end

  # A notification queued into a running turn: an attachment, not a user line.
  defp queued_notice(task, tool_use, status) do
    attachment = %{"type" => "queued_command", "prompt" => notice_text(task, tool_use, status)}
    line(%{"type" => "attachment", "timestamp" => @t0, "attachment" => attachment})
  end

  defp bash(id, command, extra \\ %{}, at \\ @t0) do
    input = Map.merge(%{"command" => command, "run_in_background" => true}, extra)
    use_line(id, "Bash", input, at)
  end

  defp started(id, task), do: result_line(id, %{"backgroundTaskId" => task})

  defp fold(bytes) do
    {:ok, fold} = Fold.take(Fold.new(), bytes)
    fold
  end

  test "a background command is open until its completion notification" do
    open = bash("tu-1", "mix test", %{"description" => "Run the tests"}) <> started("tu-1", "b1")

    assert %{"tu-1" => shell} = fold(open).shells

    assert shell == %{
             id: "b1",
             summary: "Run the tests",
             command: "mix test",
             started_at: @at0,
             until: nil
           }

    assert fold(open <> notice("b1", "tu-1")).shells == %{}

    # A foreground call and a call whose result names no task open none.
    foreground = use_line("tu-2", "Bash", %{"command" => "ls"}) <> result_line("tu-2", %{})
    refused = bash("tu-3", "ls") <> result_line("tu-3", nil, %{"is_error" => true})
    assert fold(foreground <> refused).shells == %{}
  end

  test "a notification that names only the call closes the command, and its later result does not reopen it" do
    closed = bash("tu-1", "make") <> notice("b9", "tu-1")
    assert fold(closed).shells == %{}
    assert fold(closed <> started("tu-1", "b1")).shells == %{}
  end

  test "a failed or killed end closes a command, from a user line or a queued attachment" do
    open = bash("tu-1", "make") <> started("tu-1", "b1")

    for status <- ["completed", "failed", "killed"],
        ending <- [notice("b1", "tu-9", status), queued_notice("b1", "tu-9", status)] do
      assert fold(open <> ending).shells == %{}
    end
  end

  # A foreground call that passes its timeout, or that a person backgrounds, runs on as a task.
  test "a foreground Bash call moved to the background is open until its notification" do
    call = %{"command" => "mix test", "description" => "Tests", "timeout" => 120_000}
    moved = use_line("tu-1", "Bash", call) <> started("tu-1", "b1")

    assert %{"tu-1" => shell} = fold(moved).shells
    # Its timeout bounded only the foreground wait.
    assert %{id: "b1", summary: "Tests", started_at: @at0, until: nil} = shell

    by_person = use_line("tu-2", "Bash", %{"command" => "make"}) <> started("tu-2", "b2")
    assert %{"tu-2" => %{id: "b2", summary: "make", command: "make"}} = fold(by_person).shells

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

  test "a subagent is open until its hand-back, and a TaskStop of its id or name ends it" do
    spawn = use_line("tu-1", "Agent", %{"description" => "Look around", "name" => "scout"})
    launched = result_line("tu-1", %{"status" => "async_launched", "agentId" => "ag1"})

    assert %{state: :background, agent_id: "ag1"} = fold(spawn <> launched).subagents["tu-1"]

    handed = notice("ag1", "tu-1")
    assert %{state: :ended} = fold(spawn <> launched <> handed).subagents["tu-1"]

    for target <- ["ag1", "scout"] do
      stop = use_line("tu-2", "TaskStop", %{"task_id" => target}) <> result_line("tu-2", %{})
      stopped = fold(spawn <> launched <> stop).subagents["tu-1"]
      assert %{state: :ended, status: "stopped", ended_at: @t0} = stopped

      # The killed notification that follows keeps the stop's end.
      later =
        line(%{
          "type" => "user",
          "timestamp" => stamp(@at0 + 5_000),
          "message" => %{
            "content" => notice_text("ag1", "tu-1", "killed")
          }
        })

      assert fold(spawn <> launched <> stop <> later).subagents["tu-1"] == stopped
    end

    # A subagent run in the foreground ends with its call's result.
    done = result_line("tu-1", %{"status" => "completed", "agentId" => "ag1"})
    assert %{state: :ended} = fold(spawn <> done).subagents["tu-1"]
  end

  test "until is the call's own timeout, and nil without one; the fold reads no flag" do
    until = fn id, command, extra ->
      fold(bash(id, command, extra) <> started(id, "b-" <> id)).shells[id].until
    end

    assert until.("a", "make", %{"timeout" => 90_000}) == @at0 + 90_000
    assert until.("b", "mix test --timeout 30", %{}) == nil
    assert until.("c", "make", %{"timeout" => 0}) == nil
  end

  test "a summary without a description is the command's first 80 characters" do
    long = String.duplicate("a", 100)
    assert fold(bash("tu-1", long)).shells["tu-1"].summary == String.duplicate("a", 80)
    assert fold(bash("tu-1", String.duplicate("a", 5_000))).shells["tu-1"].command == nil
  end

  test "at most 50 commands are kept, the oldest dropped" do
    bytes =
      for i <- 1..51, into: "" do
        bash("tu-#{i}", "make #{i}", %{}, stamp(@at0 + i * 1_000))
      end

    shells = fold(bytes).shells
    assert map_size(shells) == 50
    refute Map.has_key?(shells, "tu-1")
    assert Map.has_key?(shells, "tu-51")
  end

  test "a fold read in pieces through the table, stored and reloaded each time, equals the whole read" do
    bytes =
      Enum.join([
        bash("tu-1", "mix test", %{"timeout" => 60_000}),
        started("tu-1", "b1"),
        bash("tu-2", "tail -f build.log"),
        started("tu-2", "b2"),
        use_line("tu-3", "Agent", %{"description" => "Look"}),
        result_line("tu-3", %{"status" => "async_launched", "agentId" => "ag1"}),
        notice("b1", "tu-1"),
        use_line("tu-4", "TaskStop", %{"task_id" => "b9"}),
        use_line("tu-5", "Bash", %{"command" => "make"}),
        started("tu-5", "b5")
      ])

    whole = fold(bytes)
    path = Path.join(CodingAgentFramework.TestHost.test_dir(), "open-work.db")
    {:ok, db} = Table.open(path)
    size = byte_size(bytes)

    # Cuts mid-line and at a line's end, in up to five reads.
    for cuts <- [[1, size], [50, 300, size], [17, 400, 900, size - 3, size]] do
      live =
        Enum.reduce(cuts, Fold.new(), fn cut, fold ->
          from = Fold.read_from(fold)
          {:ok, fold} = Fold.take(fold, binary_part(bytes, from, cut - from))
          row = %{path: "/t/s0.jsonl", fold: fold, rewrites: 0, problem: nil}
          Table.write(db, "h", [{"w", [{"s0", row}]}], cut)
          Table.folds(db, "h")[{"w", "s0"}].fold
        end)

      assert live == whole
    end

    assert Enum.sort(Map.keys(whole.shells)) == ["tu-2", "tu-5"]
    assert %{"tu-4" => {"b9", _}} = whole.stops
    assert {:ok, %{rows: [row]}} = Table.rows(db, "h", "w")
    assert row.shells == whole.shells and not Map.has_key?(row, :stops)
  end

  describe "reply_to/2 with background work (F-543)" do
    defp brief, do: line(%{"type" => "user", "message" => %{"content" => "Go. [delivery b-1]"}})

    defp said(id, text, uuid) do
      content = [%{"type" => "text", "text" => text}]
      message = %{"id" => id, "stop_reason" => "end_turn", "content" => content}
      line(%{"type" => "assistant", "uuid" => uuid, "message" => message})
    end

    defp turn_end, do: line(%{"type" => "system", "subtype" => "turn_duration"})

    defp waited do
      brief() <>
        bash("tu-1", "mix test") <>
        started("tu-1", "b1") <>
        said("m1", "Still running.", "r-1") <> turn_end()
    end

    test "a turn that ended with a command open is progress, never the report" do
      assert {:ok, turn} = Fold.reply_to(waited(), "[delivery b-1]")
      assert %{reply: "Still running.", ended: true, at: nil, open: [_]} = turn
      assert turn.progress == [%{uuid: "r-1", text: "Still running."}]
    end

    test "the turn the command's end began, ended with none open, is the report" do
      bytes = waited() <> notice("b1", "tu-1") <> said("m2", "All pass.", "r-2") <> turn_end()
      assert {:ok, turn} = Fold.reply_to(bytes, "[delivery b-1]")
      assert %{reply: "All pass.", ended: true, open: [], at: 1} = turn
      assert turn.progress == [%{uuid: "r-1", text: "Still running."}]
    end

    test "a notification queued into the turn closes the work before its end" do
      bytes =
        brief() <>
          bash("tu-1", "mix test") <>
          started("tu-1", "b1") <>
          queued_notice("b1", "tu-1", "completed") <> said("m1", "All pass.", "r-1") <> turn_end()

      assert {:ok, %{reply: "All pass.", open: [], at: 0, progress: []}} =
               Fold.reply_to(bytes, "[delivery b-1]")
    end

    test "a person's turn is not the report, and the chain goes on after it" do
      person = line(%{"type" => "user", "message" => %{"content" => "How is it going?"}})

      bytes =
        waited() <>
          person <>
          said("m2", "Still waiting.", "r-p") <>
          turn_end() <>
          notice("b1", "tu-1") <> said("m3", "All pass.", "r-3") <> turn_end()

      assert {:ok, %{reply: "All pass.", at: 2, open: [], outside: nil}} =
               Fold.reply_to(bytes, "[delivery b-1]")
    end

    # F-622: the command ended while a person's turn ran, so its notification joined that turn.
    # No turn of the chain wakes for it, so that turn's end closes the chain (F-943).
    test "a turn outside the chain that its work ended in closes it, with both replies" do
      person = line(%{"type" => "user", "message" => %{"content" => "How is it going?"}})

      bytes =
        waited() <>
          person <>
          queued_notice("b1", "tu-1", "completed") <> said("m2", "All pass.", "r-p") <> turn_end()

      assert {:ok, turn} = Fold.reply_to(bytes, "[delivery b-1]")
      assert %{reply: "Still running.", outside: "All pass.", at: 1, open: []} = turn
      assert %{ended: true, closed: false, progress: [%{uuid: "r-1"}]} = turn

      # A later chat changes nothing: the first turn that closed the chain is the report's.
      later = bytes <> person <> said("m3", "You are welcome.", "r-l") <> turn_end()
      assert {:ok, now} = Fold.reply_to(later, "[delivery b-1]")
      assert now == %{turn | closed: true}

      # While that turn runs, nothing is open and the chain is not closed.
      runs = waited() <> person <> queued_notice("b1", "tu-1", "completed")

      assert {:ok, %{reply: "Still running.", outside: nil, open: [], ended: false, at: nil}} =
               Fold.reply_to(runs, "[delivery b-1]")

      # A turn that ends with the work still open closes nothing: a turn of the chain will wake.
      assert {:ok, %{outside: nil, open: ["mix test"], at: nil}} =
               Fold.reply_to(
                 waited() <> person <> said("m2", "Soon.", "r-p") <> turn_end(),
                 "[delivery b-1]"
               )
    end

    test "a turn of the chain that closes it with no text has the chain's last reply" do
      bytes = waited() <> notice("b1", "tu-1") <> turn_end()

      assert {:ok, %{reply: "Still running.", outside: nil, ended: true, open: [], at: 1}} =
               Fold.reply_to(bytes, "[delivery b-1]")
    end

    # F-627 (F-622's new-2): the waiter's text begins a turn with a `<task-notification>`, as a
    # command's end does, but its mark makes the turn that row's, and its reply answers the row.
    # Its work ended in that turn, which closes the chain, its reply apart from the chain's.
    test "a row's turn the waiter began is not the chain's, so its reply stands apart" do
      waiter =
        "<task-notification>\n<summary>Stop hook feedback</summary>\n</task-notification>\n" <>
          "<system-reminder>\nIs it green?\n\n[delivery m-1]\n</system-reminder>"

      row = line(%{"type" => "user", "message" => %{"content" => waiter}})

      bytes =
        waited() <>
          row <>
          queued_notice("b1", "tu-1", "completed") <> said("m2", "Green.", "r-m") <> turn_end()

      assert {:ok, %{reply: "Still running.", at: 1, outside: "Green."}} =
               Fold.reply_to(bytes, "[delivery b-1]")
    end

    test "a row queued into the delegate's own report turn leaves that turn the chain's" do
      queued = %{"type" => "queued_command", "prompt" => "Is it green?\n\n[delivery m-2]"}
      into = line(%{"type" => "attachment", "attachment" => queued})

      bytes =
        waited() <> notice("b1", "tu-1") <> into <> said("m2", "Green.", "r-m") <> turn_end()

      assert {:ok, turn} = Fold.reply_to(bytes, "[delivery b-1]")
      assert %{reply: "Green.", ended: true, open: [], at: 1, outside: nil} = turn
    end
  end
end
