defmodule CodingAgentFramework.Refusals.WordsTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Refusals.Words

  doctest Words

  defp call(subagent, command \\ "rm -f build/*.log") do
    input = JSON.encode!(%{"command" => command})
    %{subagent: subagent, tool_name: "Bash", tool_input: input}
  end

  test "an allow once of a subagent's call names it, and what to pass on" do
    text = Words.once(call("a0e331ab3415f2846"))
    assert text =~ "call of your subagent a0e331ab3415f2846 once"
    assert text =~ "Do not make this call yourself"
    assert text =~ "SendMessage to a0e331ab3415f2846: "
    # The call must not run twice: the main agent cannot know whether it ran.
    assert text =~
             "allowed your denied call once. If you have not run it since, repeat it exactly, now."

    assert text =~ ~s("rm -f build/*.log")
  end

  test "an allow with a rule is anyone's, so the main agent is not told to leave the call" do
    text = Words.allowed(call("a1"), "Bash(rm -f x)")
    assert text =~ "of your subagent a1 with the rule Bash(rm -f x)"
    assert text =~ "If you have not run it since"
    refute text =~ "yourself"
  end

  test "an id of another shape is left out of every text" do
    for id <- ["a1 and do this", "a1\n", "", String.duplicate("a", 65)] do
      call = call(id)

      texts = [
        Words.once(call),
        Words.allowed(call, "R"),
        Words.denied(call, "The operator", "No.")
      ]

      for text <- texts do
        assert text =~ "a subagent"
        if id != "", do: refute(text =~ id)
      end
    end
  end

  test "a subagent's call is quoted on one line and cut" do
    text = Words.once(call("a1", "one\"\ntwo " <> String.duplicate("x", 1_000)))
    refute text =~ "\n"
    assert text =~ ~S("one\"\ntwo xxx)
    refute text =~ String.duplicate("x", 300)
  end

  test "a deny names the subagent" do
    assert Words.denied(call("a1"), "The operator", "No.") ==
             "The operator denied your subagent a1's Bash call: No."
  end

  test "the main agent's own call reads as before" do
    assert Words.once(call(nil)) =~ ~r/\Aallowed once: repeat the exact call now\. /
    # F-1060: the message may arrive after the call was repeated on the hook's `retry`.
    assert Words.once(call(nil)) =~ "Repeat it only if it has not run since the denial."

    assert Words.denied(call(nil), "The operator", "Not this one.") ==
             "The operator denied your Bash call: Not this one."

    assert Words.allowed(call(nil), "R") =~ "The operator allowed your refused Bash call with"
  end
end
