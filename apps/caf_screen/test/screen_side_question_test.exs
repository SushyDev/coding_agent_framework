defmodule CodingAgentFramework.ScreenSideQuestionTest do
  @moduledoc """
  F-1100: the panel of `/btw <question>` as 2.1.358 draws it, recorded with the pinned program
  against the scripted model (`side-question-*`): panes 120 and 60 columns wide, still answering
  and answered, an answer taller than the pane, a request that failed, and the screen once Escape
  closed the panel.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  @release "2.1.358"
  @fixtures Path.expand("fixtures/2.1.358", __DIR__)

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  for {state, answer, question} <- [
        {"answering-wide", :pending, "go side"},
        {"answering-narrow", :pending, "go side"},
        {"answered-wide", :drawn, "go side"},
        {"answered-narrow", :drawn, "go side"},
        {"answered-long", :drawn, "go long"},
        {"failed", :failed, "go wrong"}
      ],
      ext <- ["txt", "ansi"] do
    test "#{state}.#{ext} is the panel, and no screen `read/2` places" do
      screen = fixture("side-question-#{unquote(state)}.#{unquote(ext)}")

      assert Screen.side_question(screen, @release) ==
               {:ok, %{answer: unquote(answer), question: unquote(question)}}

      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end
  end

  test "once closed, the screen is an idle one with an empty box, and no panel" do
    for ext <- ["txt", "ansi"], screen = fixture("side-question-closed.#{ext}") do
      assert Screen.side_question(screen, @release) == :none
      assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: :empty}}
    end
  end

  test "no other fixture of the release reads as the panel" do
    for path <- Path.wildcard(Path.join(@fixtures, "*.{txt,ansi}")),
        not String.contains?(path, ["side-question-answer", "side-question-failed"]) do
      assert {path, :none} == {path, Screen.side_question(File.read!(path), @release)}
    end
  end

  # A half-drawn panel, or words the release was never seen to draw there, is no panel: the
  # caller closes only what it knows.
  test "a panel not drawn in full, or with other hints, is none" do
    screen = fixture("side-question-answered-wide.txt")
    lines = screen |> String.trim_trailing() |> String.split("\n")
    assert Screen.side_question(lines |> Enum.drop(-1) |> Enum.join("\n"), @release) == :none

    other = String.replace(screen, "f to fork", "f to keep")
    assert other != screen
    assert Screen.side_question(other, @release) == :none

    pending = fixture("side-question-answering-wide.txt")
    still = String.replace(pending, "Answering…", "Answering")
    assert still != pending
    assert Screen.side_question(still, @release) == :none
  end

  test "a release whose panel no capture shows is refused, and so is one with no reading" do
    screen = fixture("side-question-answered-wide.txt")

    for release <- ["2.1.322", "2.1.354"] do
      assert Screen.side_question(screen, release) == {:refused, {:unknown_command, "/btw"}}
    end

    assert Screen.side_question(screen, "0.0.1") == {:refused, {:unknown_release, "0.0.1"}}
    assert Screen.side_question(screen, nil) == {:refused, {:unknown_release, nil}}
  end
end
