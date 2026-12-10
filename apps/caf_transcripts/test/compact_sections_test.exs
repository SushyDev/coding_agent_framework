defmodule CodingAgentFramework.Transcripts.CompactSectionsTest do
  # A compact summary's sections (FEAT-162): any headings numbered 1 to n in order split it,
  # whatever their titles; anything else leaves `sections` nil and the text whole.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Transcripts.Fold

  @trailer "\n\nIf you need specific details from before compaction (like exact code snippets, " <>
             "error messages, or content you generated), read the full transcript at: /t/s.jsonl"

  defp sections(body),
    do: Fold.compact("Intro.\n\nSummary:\n" <> body <> @trailer, nil).data.sections

  test "headings numbered 1 to n split the summary, whatever their titles and count" do
    assert sections("1. Goal:\n   Ship.\n\n2. Next Step:\n   Test it.\n   Twice.") == [
             %{title: "Goal", text: "Ship."},
             %{title: "Next Step", text: "Test it.\n   Twice."}
           ]

    assert [%{title: "Only", text: "One."}] = sections("1. Only:\n   One.")
    ten = Enum.map_join(1..10, "\n", &"#{&1}. Part #{&1}:\n   S#{&1}.")
    assert length(sections(ten)) == 10
    assert List.last(sections(ten)) == %{title: "Part 10", text: "S10."}
  end

  test "text before the first heading is no section, and the trailer ends the last one" do
    assert [%{title: "Goal", text: "Ship."}] = sections("Analysis first.\n\n1. Goal:\n   Ship.")
  end

  test "no headings, a broken sequence, or no Summary line leave the text whole" do
    for body <- [
          "Just prose.",
          "2. Goal:\n   Ship.",
          "1. Goal:\n   Ship.\n3. Next:\n   Test.",
          "1. Goal:\n   Ship.\n1. Again:\n   Ship."
        ] do
      assert sections(body) == nil, body
    end

    assert Fold.compact("1. Goal:\n   Ship.", nil).data.sections == nil
  end

  test "a numbered line inside a section without a colon heading stays in its text" do
    assert [%{title: "Goal", text: "Steps:\n   1) run\n   2) test"}] =
             sections("1. Goal:\n   Steps:\n   1) run\n   2) test")
  end
end
