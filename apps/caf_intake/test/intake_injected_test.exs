defmodule CodingAgentFramework.IntakeInjectedTest do
  @moduledoc """
  The blocks Claude Code 2.1.322 writes into a turn itself (F-430c), removed from a prompt to
  leave what a person typed, and only those: a person's words are never lost.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [scaled: 1]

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
    open = &String.duplicate("<system-reminder>\n<task-notification>\n", &1)
    assert byte_size(open.(6_000)) < Injected.limit()
    assert Injected.typed(open.(6_000)) == String.trim(open.(6_000))
    assert_linear(open, 6_000)

    closed = &String.duplicate("<system-reminder>x</system-reminder>", &1)
    assert Injected.typed(closed.(7_000)) == ""
    assert_linear(closed, 7_000)

    huge = closed.(8_000)
    assert byte_size(huge) > Injected.limit()
    assert Injected.typed(huge) == huge
  end

  # Four times the text costs about four times the work, where a scan of the rest at each opening
  # costs sixteen. The work is counted in reductions, since a time says how busy the machine is.
  defp assert_linear(text, n) do
    [part, whole] = for n <- [div(n, 4), n], do: work(text.(n))
    assert whole < 8 * part, "#{part} reductions for a quarter, #{whole} for the whole"
  end

  defp work(text) do
    task =
      Task.async(fn ->
        {:reductions, before} = Process.info(self(), :reductions)
        Injected.typed(text)
        {:reductions, now} = Process.info(self(), :reductions)
        now - before
      end)

    Task.await(task, scaled(20_000))
  end

  describe "split/1 (F-449)" do
    test "a notification, a hand-back and a reminder are three widgets beside the typed text" do
      prompt =
        Enum.join(
          [
            InjectedTurns.read("task_notification"),
            "Fix the footer too.",
            InjectedTurns.read("subagent_handback"),
            "<system-reminder>\nThe date changed.\n</system-reminder>"
          ],
          "\n"
        )

      %{typed: typed, injected: [note, handback, reminder]} = Injected.split(prompt)
      assert typed == "Fix the footer too."
      assert typed == Injected.typed(prompt)

      assert %{v: 1, kind: "injected.task_notification", source: "framework", ref: nil} = note

      assert note.data == %{
               task_id: "b7q2x9",
               status: "completed",
               summary: ~s|Background command "mix test" completed (exit code 0)|,
               usage: nil,
               result: nil
             }

      assert %{kind: "injected.subagent_handback", data: data} = handback
      assert {data.agent_id, data.description} == {"local:7f3a", "Explore"}
      assert data.report =~ ~r/\AFound three call sites\.\nFix the third one next\./

      assert %{kind: "injected.system_reminder", data: %{text: "The date changed."}} = reminder
    end

    test "a finished agent's result is its text as it is, and its tags are not the notice's" do
      result =
        "Two calls:\n\n  <result>a</result>\n<usage><tool_uses>99</tool_uses></usage> done "

      notice =
        "<task-notification>\n<task-id>a1</task-id>\n<status>completed</status>\n" <>
          "<summary>finished</summary>\n<note>one</note>\n<result>#{result}</result>\n" <>
          "<usage><tool_uses>3</tool_uses></usage>\n</task-notification>"

      assert %{typed: "Go on.", injected: [%{data: data}]} = Injected.split(notice <> "\nGo on.")
      assert data.result == result
      assert %{task_id: "a1", status: "completed", summary: "finished"} = data
      assert data.usage.tool_uses == 3
    end

    test "a notification's usage, a bare hand-back and a hook's feedback" do
      usage =
        "<task-notification>\n<task-id>a1</task-id>\n<status>completed</status>\n" <>
          "<summary>finished</summary>\n<usage>\n  <subagent_tokens>120</subagent_tokens>\n" <>
          "  <tool_uses>3</tool_uses>\n  <duration_ms>900</duration_ms>\n</usage>\n" <>
          "</task-notification>"

      assert %{injected: [%{data: %{usage: counts}}]} = Injected.split(usage)

      assert counts == %{subagent_tokens: 120, total_tokens: nil, tool_uses: 3, duration_ms: 900}

      %{injected: [bare]} = Injected.split(InjectedTurns.read("subagent_handback_bare"))
      assert %{kind: "injected.subagent_handback", data: %{agent_id: nil}} = bare

      %{typed: "", injected: [note, hook]} =
        Injected.split(InjectedTurns.read("stop_hook_feedback"))

      assert note.data.summary == "Stop hook feedback"

      assert hook == %{
               v: 1,
               kind: "injected.hook_feedback",
               ref: nil,
               at: nil,
               source: "framework",
               data: %{hook: "Stop", command: "Stop", text: "Add the test before you stop."}
             }

      fed = "<system-reminder>\nTaskCompleted hook feedback:\nRun the gate.\n</system-reminder>"
      assert %{injected: [%{data: %{hook: "TaskCompleted", command: nil}}]} = Injected.split(fed)
    end

    test "an unknown block stays typed, and another envelope is a widget with its text" do
      unknown = "<build-log>\nok\n</build-log>"
      assert Injected.split(unknown) == %{typed: unknown, injected: []}

      tick = "<tick>\n09:00\n</tick>"

      assert %{typed: "", injected: [%{kind: "injected.tick", data: %{text: "09:00"}}]} =
               Injected.split(tick)

      peer = InjectedTurns.read("cross_session_message")

      assert %{typed: "", injected: [%{kind: "injected.cross_session_message"}]} =
               Injected.split(peer)
    end

    test "two blocks side by side, with nothing between them, are two widgets" do
      two =
        "<system-reminder>\nOne.\n</system-reminder><system-reminder>\nTwo.\n</system-reminder>"

      assert %{typed: "Typed.", injected: [one, other]} = Injected.split(two <> "\nTyped.")
      assert {one.data.text, other.data.text} == {"One.", "Two."}
      assert Injected.typed(two <> "\nTyped.") == "Typed."
    end
  end
end
