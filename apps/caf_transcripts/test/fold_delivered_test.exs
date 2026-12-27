defmodule CodingAgentFramework.FoldDeliveredTest do
  # F-858: every line the framework handed in with a mark is a prompt in the conversation, with
  # its text and its marks, and joins the turn it went into. One test per route of the build
  # note's table, then the marks a line quotes, then the turn's readers. The waiter's lines are
  # `WaiterStandIn`'s, 2.1.322's as F-114 measured them; the hook's line is made by hand, its
  # shape not yet recorded.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Transcripts.Fold
  alias CodingAgentFramework.WaiterStandIn

  doctest Fold, only: [marks: 1, typed_marks: 1]

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp user(content, more \\ %{}),
    do: line(Map.merge(%{type: "user", message: %{content: content}}, more))

  defp queued(text),
    do: line(%{type: "attachment", attachment: %{type: "queued_command", prompt: text}})

  defp hook(type, content),
    do: line(%{type: "attachment", attachment: %{type: type, content: content}})

  defp called(id),
    do:
      line(%{
        type: "assistant",
        message: %{
          id: "m-" <> id,
          content: [%{type: "tool_use", id: id, name: "Bash", input: %{}}]
        }
      })

  defp result(id, text),
    do: user([%{type: "tool_result", tool_use_id: id, content: text}])

  defp reply(uuid, text),
    do:
      line(%{
        type: "assistant",
        uuid: uuid,
        message: %{
          id: "m-" <> uuid,
          stop_reason: "end_turn",
          content: [%{type: "text", text: text}]
        }
      })

  # The waiter's lines for `text` in `shape`, as the stand-in writes them.
  defp waiter(text, shape) do
    path = Path.join(test_dir(), "#{System.unique_integer([:positive])}.jsonl")
    WaiterStandIn.take(path, "s1", text, shape)
    File.read!(path)
  end

  defp entries(bytes), do: Fold.entries(bytes, limit: 100).entries
  defp prompts(bytes), do: for(%{kind: "prompt"} = e <- entries(bytes), do: e)

  # Table row 1: the waiter into an ended turn, a user line inside a task notification.
  test "the waiter's text into an ended turn is a prompt of the message alone" do
    bytes = waiter("From d1 (message): Done.\n\n[delivery u1]", :idle)

    assert [%{kind: "prompt", text: text, message: "u1", messages: ["u1"]} = e] = prompts(bytes)
    assert text == "From d1 (message): Done."
    assert e.typed == text and e.injected == []
    refute Enum.any?(entries(bytes), &(&1.kind == "notice"))
    assert Fold.contains?(bytes, "[delivery u1]", "Done.")
  end

  # Table row 2: the waiter into a running turn, a `queued_command` attachment.
  test "the waiter's text into a running turn is a prompt of the message alone" do
    bytes = waiter("From d1 (message): Busy.\n\n[delivery u1]", :busy)
    assert [%{text: "From d1 (message): Busy.", message: "u1", messages: ["u1"]}] = prompts(bytes)
    # Evidence reads the attachment, not only user lines.
    assert Fold.contains?(bytes, "[delivery u1]", "Busy.")
    assert Fold.marked_at(bytes, "[delivery u1]") != nil
  end

  # Table row 3: rows riding a waiter's text, each with its own mark, the carrier's last.
  test "rides in one waiter text are one entry with every mark in order" do
    text = "From d1 (message): one\n\n[delivery u2]\n\nFrom d1 (message): two\n\n[delivery u1]"

    for shape <- [:idle, :busy] do
      assert [%{text: shown, message: "u1", messages: ["u2", "u1"]}] =
               prompts(waiter(text, shape))

      assert shown == "From d1 (message): one\n\nFrom d1 (message): two"
    end
  end

  # Table row 4: a `now` row in a tool call's context, an attachment `hook_additional_context`
  # whose content is a list of strings. Other hooks write the same kinds: no mark, no entry.
  test "a hook's text with a mark is a prompt; one without stays as before" do
    marked = hook("hook_additional_context", ["From d1 (message): Stop.\n\n[delivery u1]"])
    assert [%{text: text, message: "u1", messages: ["u1"]}] = prompts(marked)
    assert text == "From d1 (message): Stop.\n\n[delivery u1]"

    assert entries(hook("hook_additional_context", ["Run the tests first."])) == []
    assert entries(hook("hook_success", "ok")) == []
    assert Fold.contains?(marked, "[delivery u1]", "Stop.")
  end

  # The waiter's texts as 2.1.322 and 2.1.354 recorded them, the same on both: a blank line
  # before `</system-reminder>`, which the stand-in does not write, and two rows' marks after
  # both their texts.
  test "the recorded waiter lines are prompts of the message alone" do
    wrap =
      &("<task-notification>\n<summary>Stop hook feedback</summary>\n</task-notification>\n" <>
          "<system-reminder>\nStop hook blocking error from command \"Stop\": #{&1}\n\n" <>
          "</system-reminder>")

    one = wrap.("From operator (message): Now text.\n\n[delivery 7eafda2e]")

    two =
      wrap.(
        "From operator (message): Next one.\n\nFrom operator (message): Next two. go woke" <>
          "\n\n[delivery 2c86776b]\n\n[delivery f2d748c0]"
      )

    for bytes <- [user(one), queued(one)] do
      assert [%{text: "From operator (message): Now text.", messages: ["7eafda2e"]}] =
               prompts(bytes)
    end

    for bytes <- [user(two), queued(two)] do
      assert [%{text: text, message: "f2d748c0", messages: ["2c86776b", "f2d748c0"]}] =
               prompts(bytes)

      assert text ==
               "From operator (message): Next one.\n\nFrom operator (message): Next two. go woke"
    end
  end

  # A `SessionStart` context as 2.1.322 and 2.1.354 recorded it (F-858's recording): the hook's
  # `hook_success`, its mark only in `stdout`, then the context, a list of strings, 2.1.354
  # adding `isStartup`. The message shows once, from the context.
  test "a start's context and its hook's success show the message once" do
    text = "Start context.\n\n[delivery rec-start]"

    out =
      JSON.encode!(%{
        hookSpecificOutput: %{hookEventName: "SessionStart", additionalContext: text}
      })

    for startup <- [%{}, %{isStartup: true}] do
      success = %{
        type: "hook_success",
        hookName: "SessionStart:startup",
        hookEvent: "SessionStart",
        content: "",
        stdout: out,
        stderr: "",
        exitCode: 0
      }

      context =
        Map.merge(
          %{type: "hook_additional_context", content: [text], hookName: "SessionStart"},
          startup
        )

      bytes =
        line(%{type: "attachment", attachment: success}) <>
          line(%{type: "attachment", attachment: context})

      assert [%{text: ^text, message: "rec-start", messages: ["rec-start"]}] = prompts(bytes)
      assert length(entries(bytes)) == 1
    end
  end

  # The recording's other lines that hold a mark: the CLI's `last-prompt`, the request it sent
  # (`api-request-blob`, as a user's and a system's message) and its queue. None is an entry, and
  # none is evidence of a delivery.
  test "a mark in a last prompt, a request blob or a queue operation is no entry" do
    mark = "[delivery u1]"
    blob = fn role -> %{role: role, content: [%{type: "text", text: "Go.\n\n#{mark}"}]} end

    bytes =
      line(%{type: "last-prompt", lastPrompt: "go  #{mark}", leafUuid: "l1", sessionId: "s1"}) <>
        line(%{type: "api-request-blob", hash: "h1", sessionId: "s1", message: blob.("user")}) <>
        line(%{type: "api-request-blob", hash: "h2", sessionId: "s1", message: blob.("system")}) <>
        line(%{type: "queue-operation", operation: "enqueue", content: "Go. #{mark}"}) <>
        line(%{type: "queue-operation", operation: "dequeue"})

    assert %{entries: [], queue: []} = Fold.entries(bytes, limit: 10)
    assert Fold.marked_at(bytes, mark) == nil
    refute Fold.contains?(bytes, mark, "Go.")
    # Lines before any turn opens are one nameless turn, as before: it holds no mark.
    assert [%{marks: [], own: false, text: nil}] = Fold.turns(bytes, &Fold.marks/1)
  end

  # Table row 5: the typed line, its mark after a space; a pointer line with the marks of the
  # rows riding it; a long paste in `<pasted_content>`, its mark inside.
  test "a typed line's marks, space-joined, are its messages" do
    assert [%{message: "u1", messages: ["u1"]}] =
             prompts(user("From d1 (message): one [delivery u1]"))

    pointer =
      "From d1 (message): a message for you is in `/d/1.md`; read it. [delivery r1] [delivery u1]"

    assert [%{message: "u1", messages: ["r1", "u1"]}] = prompts(user(pointer))

    pasted =
      ~s|<pasted_content id="p1">From d1 (message): long [delivery u1]</pasted_content id="p1">|

    assert [%{message: "u1", messages: ["u1"]}] = prompts(user(pasted))
  end

  # Table row 6: a launch's or a resume's prompt, its mark on a last line, as before.
  test "a launch's prompt names its message as before" do
    bytes = user("Review it.\n\n[delivery b1]")

    assert [%{text: "Review it.\n\n[delivery b1]", message: "b1", messages: ["b1"]}] =
             prompts(bytes)
  end

  # Table rows 7 and 8: a call's answer is a tool's result; a headless row has no mark.
  test "a call's answer and a headless row name no message" do
    bytes = called("t1") <> result("t1", ~s({"text":"Go.\\n\\n[delivery c1]"}))
    assert prompts(bytes) == []
    assert Fold.marked_at(bytes, "[delivery c1]") == nil
    assert [%{message: nil, messages: []}] = prompts(user("From d1 (message): Go."))
  end

  # A notification with a mark whose wrapper is not the waiter's known one shows as it is.
  test "a marked notification of another shape shows whole, not lost" do
    text =
      "<task-notification>\n<summary>Other</summary>\n</task-notification>\nGo.\n\n[delivery u1]"

    assert [%{text: ^text, message: "u1"}] = prompts(user(text))
    # A task's own notification, no mark, stays a notice.
    assert [%{kind: "notice"}] = entries(user("<task-notification>\n<task-id>T1</task-id>"))
  end

  # Rule 4: a mark quoted in a tool's result, an assistant's text, a compact summary, a
  # subagent's prompt, or a row's text that `Mailbox` quoted, is no delivery.
  describe "a quoted mark" do
    test "in a tool's result" do
      bytes = called("t1") <> result("t1", "It said: [delivery x1]")
      assert prompts(bytes) == []
      assert Fold.reply_to(bytes, "[delivery x1]") == :absent
    end

    test "in an assistant's text" do
      bytes = reply("r1", "You sent [delivery x1].")
      assert prompts(bytes) == [] and Fold.marked_at(bytes, "[delivery x1]") == nil
      assert Fold.turns(bytes, &Fold.marks/1) |> Enum.flat_map(& &1.marks) == []
    end

    test "in a compact summary" do
      bytes = user("Summary:\n1. Asked: Go.\n\n[delivery x1]", %{isCompactSummary: true})
      assert [%{message: nil, messages: []}] = prompts(bytes)
      assert Fold.marked_at(bytes, "[delivery x1]") == nil
      assert Fold.turns(bytes, &Fold.marks/1) |> Enum.flat_map(& &1.marks) == []
    end

    test "in a subagent's prompt" do
      got = Fold.entries(user("Check: Go.\n\n[delivery x1]"), limit: 10, agent: "a1").entries
      assert [%{kind: "prompt", message: nil, messages: []}] = got
    end

    test "in a row's text, as Mailbox hands it on" do
      text = "From d1 (report):\n\nIt said [quoted delivery x1].\n\n[delivery u1]"
      assert [%{messages: ["u1"]}] = prompts(waiter(text, :idle))
      assert Fold.marked_at(waiter(text, :busy), "[delivery x1]") == nil
    end
  end

  # F-864: a line the framework did not wrap counts its marks only when it ends with one, since
  # the typed transport always puts the row's own mark last. A person's words that quote a mark
  # mid-text are theirs: a prompt with no message, shown as typed.
  describe "a typed line that quotes a mark mid-text" do
    @quoting "quoting [delivery u2] mid-text"

    test "as a user line" do
      assert [%{text: @quoting, typed: @quoting, message: nil, messages: []}] =
               prompts(user(@quoting))

      blocks = [%{type: "text", text: @quoting}, %{type: "image", source: %{}}]
      assert [%{message: nil, messages: [], images: 1}] = prompts(user(blocks))
    end

    test "queued into a running turn" do
      assert [%{message: nil, messages: []}] = prompts(queued(@quoting))
      enqueue = line(%{type: "queue-operation", operation: "enqueue", content: @quoting})
      assert %{queue: [%{message: nil, messages: []}]} = Fold.entries(enqueue, limit: 10)
    end

    test "inside a long paste, or after a paste's end" do
      pasted = ~s|<pasted_content id="p1">#{@quoting}</pasted_content id="p1">|
      assert [%{message: nil, messages: []}] = prompts(user(pasted))
      after_paste = ~s|<pasted_content id="p1">Go. [delivery u1]</pasted_content id="p1"> ok|
      assert [%{message: nil, messages: []}] = prompts(user(after_paste))
    end

    # The typed rule cannot tell a person's mark at the end from the transport's (finding 1).
    test "a person's words that end with a mark still count" do
      assert [%{message: "u2", messages: ["u2"]}] = prompts(user("see [delivery u2]"))
      assert [%{message: "u2", messages: ["u2"]}] = prompts(user("see [delivery u2]\n\n "))
    end

    # The wrapped shapes keep their rule: the waiter's text quotes each mark of a row's own, so
    # each mark it carries is the transport's, and the riders' come before the row's own.
    test "the wrapped shapes count each mark" do
      text = "From d1 (message): one\n\n[delivery u2]\n\nFrom d1 (message): two\n\n[delivery u1]"
      assert [%{message: "u1", messages: ["u2", "u1"]}] = prompts(waiter(text, :idle))
      hooked = hook("hook_additional_context", ["Go.\n\n[delivery u1]\n\nThen stop."])
      assert [%{message: "u1", messages: ["u1"]}] = prompts(hooked)
    end
  end

  # F-865: a mark is the first line's that carries it, wherever it stands in that line, as
  # `TurnPlace.tla` has one line per mark. A later line that carries it again quotes it.
  describe "a mark a later line carries again" do
    # u2's real turn, a person's turn that quotes it, a pointer line with a rider's mark before
    # its own, and a last prompt that closes it.
    defp quoted_later do
      user("From d1 (message): Go. [delivery u2]") <>
        reply("r1", "Done.") <>
        user("about [delivery u2] earlier") <>
        reply("r2", "Seen.") <>
        user("From d1 (message): read `/d/1.md`. [delivery u3] [delivery u4]") <>
        reply("r3", "Read.") <> user("Next.")
    end

    test "gives the mark to no later turn, in turns/2 and in the place" do
      bytes = quoted_later()
      turns = Fold.turns(bytes, &Fold.marks/1)

      assert Enum.map(turns, &{&1.marks, &1.own}) == [
               {["u2"], false},
               {[], false},
               {["u3", "u4"], false},
               {[], false}
             ]

      place = Fold.place("[delivery u2]")
      {placed, closed} = Fold.fold_place(place, bytes, 0, &Fold.marks/1)
      assert Enum.map(closed, &{&1.i, &1.marks}) == [{0, ["u2"]}, {1, []}, {2, ["u3", "u4"]}]
      assert %{marks: []} = Fold.open_turn(placed)

      # The same, read in chunks: the place keeps the marks of the turns it closed.
      [first, rest] = String.split(bytes, "\n", parts: 2)
      {half, []} = Fold.fold_place(place, first <> "\n", 0, &Fold.marks/1)
      {:ok, half} = half |> Fold.place_binary() |> Fold.place_from_binary()
      {_, closed} = Fold.fold_place(half, rest, byte_size(first) + 1, &Fold.marks/1)
      assert Enum.map(closed, & &1.marks) == [["u2"], [], ["u3", "u4"]]
    end

    test "leaves reply_to/2 and marked_at/2 at the real line" do
      bytes = quoted_later()
      assert {:ok, %{reply: "Done."}} = Fold.reply_to(bytes, "[delivery u2]")
      assert Fold.marked_at(bytes, "[delivery u2]") == 0
    end

    # A person's keys can land between the paste and its Enter: the line is still u1's.
    test "a line with words after its mark is still that mark's turn" do
      bytes =
        user("Go. [delivery b1]") <>
          reply("r1", "Ok.") <>
          user("From d1 (message): Go. [delivery u1] and some words") <> reply("r2", "Done.")

      assert Enum.map(Fold.turns(bytes, &Fold.marks/1), & &1.marks) == [["b1"], ["u1"]]
      {place, [_]} = Fold.fold_place(Fold.place("[delivery b1]"), bytes, 0, &Fold.marks/1)
      assert %{marks: ["u1"], reply: %{uuid: "r2"}} = Fold.open_turn(place)
      assert {:ok, %{reply: "Done."}} = Fold.reply_to(bytes, "[delivery u1]")
    end
  end

  # Rule 5: a text queued or handed into a running turn joins it: it ends no turn, begins none
  # and changes no turn's owner; the reply after its mark is that turn's.
  test "a queued or hooked text joins the running turn" do
    queue = waiter("From d1 (message): Busy.\n\n[delivery m1]", :busy)
    context = hook("hook_additional_context", ["From d1 (message): Stop.\n\n[delivery m2]"])

    bytes =
      user("Review it. [delivery b1]") <>
        called("t1") <> context <> result("t1", "ok") <> queue <> reply("r1", "Reviewed.")

    assert [turn] = Fold.turns(bytes, &Fold.marks/1)
    assert %{marks: ["b1", "m2", "m1"], own: false, text: "Reviewed."} = turn

    for mark <- ["[delivery m1]", "[delivery m2]"] do
      assert {:ok, %{reply: "Reviewed.", at: nil}} = Fold.reply_to(bytes, mark)
    end

    kinds = for e <- entries(bytes), do: {e.kind, e[:message]}

    assert kinds == [
             {"prompt", "b1"},
             {"tool_call", nil},
             {"prompt", "m2"},
             {"prompt", "m1"},
             {"assistant", nil}
           ]
  end

  # Rule 5: two lines that carry one mark show it once; each line keeps its entry.
  test "a message two lines carry shows once" do
    text = "From d1 (message): Busy.\n\n[delivery m1]"
    bytes = hook("hook_additional_context", [text]) <> waiter(text, :busy)
    assert [%{message: "m1", messages: ["m1"]}, %{message: nil, messages: []}] = prompts(bytes)

    joined = Fold.join(entries(bytes), %{"m1" => %{kind: "delivery.msg"}})
    assert 1 == Enum.count(joined, &Map.has_key?(&1, :widget))
  end

  # The queue's entries carry their marks too.
  test "a queued entry names its marks" do
    bytes =
      waiter(
        "From d1 (message): one\n\n[delivery u2]\n\nFrom d1 (message): two\n\n[delivery u1]",
        :enqueued
      )

    assert %{queue: [%{message: "u1", messages: ["u2", "u1"]}]} = Fold.entries(bytes, limit: 10)
  end

  # F-834's place: a hook's mark in the open turn is that turn's, and a place of the version
  # before these marks counted is folded again from its mark.
  test "a stored place counts a hook's mark, and the old version is read again" do
    context = hook("hook_additional_context", ["From d1 (message): Stop.\n\n[delivery m2]"])
    bytes = user("Review it. [delivery b1]") <> called("t1") <> context <> result("t1", "ok")
    {place, []} = Fold.fold_place(Fold.place("[delivery b1]"), bytes, 0, &Fold.marks/1)
    assert %{marks: ["b1", "m2"]} = Fold.open_turn(place)

    old = :erlang.term_to_binary({3, place})
    assert Fold.place_version() == 5
    assert {:refused, :other_version} = Fold.place_from_binary(old)
  end

  # F-960 (`Delegate.tla`'s ClosedWithNothingOpen): the chain waits for the turns that take these
  # ends, and is closed by the last.
  test "a chain stays open until each end given is in a turn" do
    end_line = &user("caf-run #{&1}: ended [delivery #{&1}]")
    done = ~s({"type":"system","subtype":"turn_duration","durationMs":9}\n)
    brief = user("Go. [delivery b1]") <> reply("r1", "Both run.") <> done
    first = end_line.("e1") <> reply("r2", "One is green.") <> done
    ends = [["e1"], ["e2", "carrier"]]
    mark = "[delivery b1]"

    assert {:ok, %{reply: "Both run.", at: 0, due: []}} = Fold.reply_to(brief, mark)
    assert {:ok, %{at: nil, due: [["e2", "carrier"]]}} = Fold.reply_to(brief <> first, mark, ends)

    # By its own mark, or by the mark of the row it rode in on.
    for u <- ["e2", "carrier"] do
      both = brief <> first <> end_line.(u) <> reply("r3", "Both are green.") <> done

      assert {:ok, %{reply: "Both are green.", outside: nil, at: 2, due: [], uuid: "r3"}} =
               Fold.reply_to(both, mark, ends)
    end

    # A message's turn that goes by takes none; one that an end rode into closes the chain.
    asked = user("Well? [delivery m1]") <> reply("r4", "Wait.") <> done
    assert {:ok, %{at: nil, due: [["e1"]]}} = Fold.reply_to(brief <> asked, mark, [["e1"]])
    rode = user("Well? [delivery m1] [delivery e1]") <> reply("r5", "Green.") <> done

    assert {:ok, %{reply: "Both run.", outside: "Green.", at: 2}} =
             Fold.reply_to(brief <> asked <> rode, mark, [["e1"]])
  end
end
