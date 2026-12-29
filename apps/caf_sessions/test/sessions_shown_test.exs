defmodule CodingAgentFramework.SessionsShownTest do
  @moduledoc """
  F-1014: whether a menu taller than its pane shows a stored request's text. The rows are as 2.1.322 and
  2.1.354 drew them in a pane of 80 by 24, recorded with the real program.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.Shown

  doctest CodingAgentFramework.Sessions.Shown

  @proceed "Do you want to proceed?"

  test "a command, a file and a diff fit at 80 by 24, on both releases" do
    command = Enum.map_join(1..80, "\n", &"touch made # one #{&1}")
    rows = for n <- 65..80, do: " │ touch made # one #{n}"
    assert compare(rows, @proceed, "Bash", %{"command" => command}) == :fits

    text = Enum.map_join(1..80, "\n", &"text line #{&1}")
    rows = for n <- 65..80, do: "  #{n} text line #{n}"
    write = %{"file_path" => "/w/long.txt", "content" => text}
    assert compare(rows, "Do you want to create long.txt?", "Write", write) == :fits

    new = Enum.map_join(1..80, "\n", &"new line #{&1}")
    edit = %{"file_path" => "/w/edit.txt", "old_string" => "old", "new_string" => new}
    asks = "Do you want to make this edit to edit.txt?"

    for last <- ["  82   No newline at end of file", "     \\ No newline at end of file"] do
      rows = for(n <- 67..80, do: "  #{n} +new line #{n}") ++ [last]
      assert compare(rows, asks, "Edit", edit) == :fits
    end
  end

  test "any width shows the same text" do
    text = Enum.map_join(1..30, " ", &"word#{&1}")

    for width <- [20, 33, 78] do
      rows = text |> String.to_charlist() |> Enum.chunk_every(width) |> Enum.map(&" │ #{&1}")
      assert compare(rows, @proceed, "Bash", %{"command" => "x\n" <> text}) == :fits
      assert compare(rows, @proceed, "Bash", %{"command" => text <> "1"}) == :other
    end

    # A part of a line that itself starts with a number, as a line of the file does.
    rows = ["  2 one two", "    3 four"]
    write = %{"file_path" => "/w/a", "content" => "zero\none two 3 four"}
    assert compare(rows, "Do you want to create a?", "Write", write) == :fits
  end

  test "a question that wraps names its file, and one that is cut names none" do
    write = &%{"file_path" => "/w/" <> &1, "content" => "a"}
    rows = ["  1 a"]

    assert compare(
             rows,
             "Do you want to create a long\nname.txt?",
             "Write",
             write.("a longname.txt")
           ) == :fits

    assert compare(rows, "Do you want to create a lo…?", "Write", write.("a longname.txt")) ==
             :fits

    assert compare(rows, "Do you want to create b.txt?", "Write", write.("a.txt")) == :other
  end

  test "what no recording shows is not known, never another" do
    bash = &%{"command" => &1}

    for {rows, asks, tool, input} <- [
          # Characters a menu may draw as others.
          {[" │ ls"], @proceed, "Bash", bash.("ls​")},
          {[" │ ls"], @proceed, "Bash", bash.("ls\e[0m")},
          # The release's own cut.
          {[" │ ls … [+995 chars]"], @proceed, "Bash", bash.("ls -la")},
          {[" │ ls"], "Do you want to go on?", "Bash", bash.("pwd")},
          {["  1 a"], "Do you want to create a?", "Edit", %{"file_path" => "/w/a"}},
          {["  1 +a"], "Do you want to make this edit to a?", "Write", %{"file_path" => "/w/a"}},
          {["  1 a"], "Do you want to create a?", "Write",
           %{"file_path" => "/w/a", "content" => "b\n\n\n"}},
          {[" x: 1"], @proceed, "mcp__a__b", %{"x" => 2}}
        ],
        do: assert({input, compare(rows, asks, tool, input)} == {input, :unknown})
  end

  test "an edit fits by the lines it takes out when it adds none, but for the last" do
    edit = %{"file_path" => "/w/a", "old_string" => "b\nc\nd", "new_string" => ""}
    rows = ["  2 -b", "  3 -c", "  4 -d rest of the file's line", "  5  e"]
    assert compare(rows, "Do you want to make this edit to a?", "Edit", edit) == :fits
  end

  defp compare(rows, question, tool, input),
    do: Shown.compare(%{rows: rows, question: question}, tool, input)
end
