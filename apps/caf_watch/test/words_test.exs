defmodule CodingAgentFramework.Watch.WordsTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Watch
  alias CodingAgentFramework.Watch.Words

  doctest Words

  # 2026-12-12 12:30 UTC.
  @noon_half 1_797_078_600_000

  # Each kind a healer records (`Watch.default_remedies/0`) has its own sentence, never the
  # generic one.
  test "every kind on the default list has its own sentence" do
    for kind <- Map.keys(Watch.default_remedies()) do
      text = Words.symptom(kind, "d1")
      assert text =~ "d1", kind
      refute text =~ kind, kind
    end
  end

  # The reason column holds the healer's term as `Store.text/1` wrote it, so each case below
  # stores the term the healer asks with, as the healers do.
  defp said(kind, remedy, why),
    do: Words.remedy(%{kind: kind, target: "d1", remedy: remedy, reason: Store.text(why)})

  test "each reason shape a healer asks with reads as a sentence, never as the raw term" do
    cases = [
      {"lost_viewer", "reopen", :not_on_list, "off the allowed list"},
      {"lost_viewer", "reopen", {:cap, 10, 3_600_000}, "10 times within an hour"},
      {"lost_viewer", "reopen", :interrupted, "A restart of the framework cut reopening"},
      {"lost_viewer", "reopen", :repeating, "stopped reopening its viewer"},
      {"lost_viewer", "reopen", {:verify_failed, :not_viewed}, "no viewer shows it"},
      {"lost_viewer", "reopen", {:refused, {:no_viewer_command, :timeout}},
       "the command that opens its viewer"},
      {"lost_viewer", "reopen", {:unknown, :stale}, "too old to tell"},
      {"lost_viewer", "reopen", {:unknown, {:open, "maybe"}}, "no clear answer"},
      {"end_owed", "end", {:unknown, {:timeout, 5_000}}, "within 5 seconds"},
      {"end_owed", "end", {:ended, "failed"}, "Ending its process failed."},
      {"end_owed", "end", {:ended, "unknown"}, "unknown outcome"},
      {"end_owed", "end", {:ended, "not_verified"}, "did not help"},
      {"end_owed", "end", {:ended, "interrupted"}, "cut ending its process"},
      {"absent_main", "resume", {:again_within, 1_800_000}, "within 30 minutes"},
      {"absent_main", "resume", {:verify_failed, "stopped"}, "it still reads stopped"},
      {"absent_main", "resume", {:verify_failed, nil}, "no agent row"},
      {"absent_main", "resume", {:refused, :no_session}, "no session to resume"},
      {"absent_main", "resume", {:refused, {:not_stopped, "running"}}, "it read running"},
      {"absent_main", "resume", {:refused, {:account, "work", :no_room}}, "account work"},
      {"absent_main", "resume", {:refused, {:checkout, "absent"}}, "reads absent"},
      {"absent_main", "resume", {:refused, {:lease, :scheduler_ended}}, "Scheduler ended"},
      {"absent_main", "resume", {:refused, {:lease, {:stopping, nil}}}, "was stopping"},
      {"absent_main", "resume", {:refused, {:lease, {{:pressure, :severe, %{at: 1}}, 5}}},
       "under severe pressure"},
      {"absent_main", "resume", {:refused, {:lease, {:deadline, @noon_half, %{place: "p"}}}},
       "12:30 UTC on Dec 12"},
      {"absent_main", "resume", {:unknown, {:exit, :killed}}, "the process it asked stopped"},
      {"absent_main", "resume", {:waited, "left"}, "a person left it"},
      {"absent_main", "resume", {:waited, Store.text({:lease, {:queue_full, @noon_half}})},
       "queue was full; it may ask again after 12:30 UTC on Dec 12"},
      {"stuck_background", "end", {:refused, :group_gone}, "process group was already gone"},
      {"stuck_background", "end", {:unknown, :agent_gone}, "the agent is gone"},
      {"stuck_background", "end", {:verify_failed, :still_listed}, "still lists"},
      {"limit_menu", "press_stop", :not_on_list, "pressing stop"},
      {"limit_reset", "go_on", {:cap, 1, 60_000},
       "once within a minute, its cap, so telling it to go on"},
      {"limit_far", "move", {:cap, 20, 7_200_000},
       "20 times within 2 hours, its cap, so moving it"}
    ]

    for {kind, remedy, why, part} <- cases do
      text = said(kind, remedy, why)
      assert text =~ part, inspect({why, text})
      refute text =~ "[", text
      refute text =~ "these words do not name", text
    end
  end

  test "a lease refused at its deadline names the time as a UTC clock time" do
    text = said("absent_main", "resume", {:refused, {:lease, {:deadline, @noon_half}}})

    assert text ==
             "d1 is not running. Resuming it was refused: the Scheduler had no free slot " <>
               "before its wait ran out at 12:30 UTC on Dec 12."

    refute text =~ Integer.to_string(@noon_half)
  end

  test "a reason the words do not know reads as a generic sentence, never the raw term" do
    for why <- [{:shrug, 1}, :brand_new, %{odd: true}, nil] do
      text = said("absent_main", "resume", why)
      assert text == "d1 is not running. " <> generic(), inspect(why)
    end

    # A known outer shape with an unknown inner reason keeps the outer's words.
    assert said("absent_main", "resume", {:refused, {:brand_new, 7}}) ==
             "d1 is not running. Resuming it was refused, for a reason these words do not name yet."

    assert said("absent_main", "resume", {:unknown, :brand_new}) ==
             "d1 is not running. Resuming it has an unknown outcome."

    assert said("absent_main", "resume", {:refused, {:lease, {:brand_new, 7}}}) ==
             "d1 is not running. Resuming it was refused: the Scheduler refused its lease."

    assert said("absent_main", "resume", {:refused, {:lease, {{:held, "disk full"}, 7}}}) ==
             "d1 is not running. Resuming it was refused: the host was still held (disk full) " <>
               "when its wait ran out."

    # A kind and a remedy no healer has yet still read as sentences.
    assert said("mcp_dropped", "redial", :not_on_list) ==
             "d1 shows a symptom of kind mcp_dropped. Its remedy, its remedy redial, is off " <>
               "the allowed list, so the healer does not take it alone."
  end

  test "a person's act reads by how far its row in Acts went" do
    sym = %{kind: "lost_viewer", target: "d1", remedy: "reopen", answered_by: "sam"}

    assert Words.acting(sym, nil) =~ "sam chose to act once: the healer takes it"
    assert Words.acting(sym, "claimed") =~ "reopening its viewer is under way."
    assert Words.acting(sym, "acted") =~ "the healer checks whether it helped."
  end

  defp generic, do: "The healer left it to a person, for a reason these words do not name yet."
end
