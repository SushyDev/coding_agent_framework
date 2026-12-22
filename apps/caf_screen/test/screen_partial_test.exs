defmodule CodingAgentFramework.ScreenPartialTest do
  @moduledoc """
  `Screen.Partial.read/3` on the captures of 2.1.322 and 2.1.354, all 120 columns wide, and on
  2.1.322's `turn-ended-after-tool` with its reply drawn again: a reply that wraps, one of two
  paragraphs, and a tool call drawn after it. No capture shows a reply while it is written
  (F-751's new-1), so these are finished replies.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen.Partial

  doctest Partial

  @width 120

  defp fixtures(release), do: Path.expand("fixtures/#{release}", __DIR__)

  defp read(release, name, ext \\ "ansi") do
    File.read!(Path.join(fixtures(release), "#{name}.#{ext}"))
    |> Partial.read(release, @width)
  end

  test "a finished reply above the done line is read whole, on both releases" do
    assert {:ok, %{text: text, clipped: false}} = read("2.1.322", "turn-ended-after-tool")

    assert text ==
             "I ran touch capture-screen.txt, which created an empty capture-screen.txt " <>
               "in the working directory."

    assert read("2.1.354", "turn-ended-after-tool") ==
             {:ok, %{text: "Created.", clipped: false}}

    assert read("2.1.354", "turn-ended") == {:ok, %{text: "A reply.", clipped: false}}
    # An interrupted turn's last block is still its reply.
    assert read("2.1.354", "interrupted") == {:ok, %{text: "A reply.", clipped: false}}
  end

  test "a reply taller than the screen is its visible lines, clipped" do
    assert {:ok, %{text: text, clipped: true}} = read("2.1.322", "turn-ended")
    lines = String.split(text, "\n")
    assert hd(lines) =~ ~r/\A8\. The terminal keeps a grid/
    assert List.last(lines) =~ ~r/\A40\. Underneath it all/
    assert length(lines) == 33
  end

  test "a prompt's echo, an error, a dialog and the logo are no reply" do
    for {release, name} <- [
          {"2.1.322", "turn-running"},
          {"2.1.354", "turn-running"},
          {"2.1.322", "api-error-500"},
          {"2.1.354", "api-error-500"},
          {"2.1.322", "permission-dialog"},
          {"2.1.354", "idle-empty"}
        ],
        do: assert(read(release, name) == {:ok, :past}, "#{release} #{name}")
  end

  test "a screen it cannot place, or a release it has no reading of, is unknown" do
    assert read("2.1.322", "garbled-pane", "txt") == {:unknown, "unrecognized"}
    capture = File.read!(Path.join(fixtures("2.1.322"), "turn-ended.ansi"))
    assert Partial.read(capture, "0.0.1", @width) == {:unknown, "unknown_release"}
  end

  # 2.1.322's `turn-ended-after-tool`, its reply's line replaced by `lines`.
  defp drawn(lines) do
    capture =
      File.read!(Path.join(fixtures("2.1.322"), "turn-ended-after-tool.ansi"))

    rows = String.split(capture, "\n")
    i = Enum.find_index(rows, &String.contains?(&1, "⏺"))
    {above, [_reply | below]} = Enum.split(rows, i)
    Partial.read(Enum.join(above ++ lines ++ below, "\n"), "2.1.322", @width)
  end

  @mark "\e[38;5;231m⏺\e[39m "

  test "lines Claude Code wrapped are joined, and real line ends and paragraphs kept" do
    # The first line is 119 columns: "wrapped" would not have fit, so the line was wrapped.
    first = @mark <> String.duplicate("word ", 22) <> "endings"
    assert String.length(String.replace(first, ~r/\e\[[0-9;]*m/, "")) == 119

    lines = [
      first,
      "  wrapped here.",
      "  A short line, then a real end.",
      "",
      "  A second \e[38;5;153m`paragraph`\e[39m."
    ]

    assert {:ok, %{text: text, clipped: false}} = drawn(lines)

    assert text ==
             String.duplicate("word ", 22) <>
               "endings wrapped here.\nA short line, then a real end.\n\nA second `paragraph`."
  end

  test "a background's or an underline's color numbers are no foreground" do
    for color <- ["48;5;0", "48;5;39", "48;5;38;5;1", "48;2;0;0;39", "58;5;0"] do
      assert drawn(["\e[38;5;231;#{color}m⏺\e[49m Shaded."]) ==
               {:ok, %{text: "Shaded.", clipped: false}},
             color
    end
  end

  test "a tool call drawn after the reply makes the block no reply" do
    tool = "  \e[38;5;246mRan \e[1m1\e[0m\e[38;5;246m shell command \e[39m"
    assert drawn([@mark <> "Calling the tool.", "", tool]) == {:ok, :past}
    # A tool's result line under its call is no reply either.
    assert drawn(["\e[38;5;114m⏺\e[39m Bash(ls)", "  ⎿  a.txt"]) == {:ok, :past}
  end
end
