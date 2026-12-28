defmodule CodingAgentFramework.ScreenWithheldTest do
  @moduledoc """
  F-1014: Claude Code does not draw a text with one very long line whole, and its permission menu
  says so. Each screen here is a recording of the release at 200 columns and 50 rows
  (`permission-withheld-<tool>-<length of the line>.txt`), a session started with `--name`:

    * `bash-5000`, `write-5000`, `edit-5000`: a sentence stands in place of the text;
    * `write-3000`, `edit-3000`: the line is cut at 2,000 characters, and says how many it lacks.
      2.1.354 adds a hint to the menu's last line, 2.1.322 does not;
    * `web-1900`, `web-2100`: a WebFetch prompt of one line, whole, and cut with only a `…`;
    * `web-url-5100`, on 2.1.322: a WebFetch address with a sentence in its place.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  @releases ["2.1.322", "2.1.354"]
  @accept "Yes, and switch to accept edits"

  for release <- @releases,
      {what, title, says} <- [
        {"bash-5000", "Bash command", "(value cannot be shown in full — approval withheld"},
        {"write-5000", "Create file", "Proposed content cannot be shown in full"},
        {"edit-5000", "Edit file", "Proposed edit cannot be shown in full"}
      ] do
    test "#{release}, #{what}: none of the text is shown, and the sentence stays in the detail" do
      assert {:ok, %{kind: :menu, title: unquote(title), withheld: :all} = read} =
               Screen.read(fixture(unquote(release), unquote(what)), unquote(release))

      assert read.options == ["Yes", "No"]
      assert Enum.any?(read.detail, &String.starts_with?(&1, unquote(says)))
    end
  end

  for release <- @releases,
      {what, title} <- [{"write-3000", "Create file"}, {"edit-3000", "Edit file"}] do
    test "#{release}, #{what}: the first part is shown" do
      assert {:ok, %{kind: :menu, title: unquote(title), withheld: :part} = read} =
               Screen.read(fixture(unquote(release), unquote(what)), unquote(release))

      assert ["Yes", @accept <> _, "No"] = read.options
    end
  end

  for release <- @releases do
    test "#{release}: a WebFetch prompt that ends in `…` may go on, and a whole one does not" do
      release = unquote(release)
      assert {:ok, %{title: "Fetch"} = whole} = Screen.read(fixture(release, "web-1900"), release)
      refute Map.has_key?(whole, :withheld)

      cut = fixture(release, "web-2100")
      assert {:ok, %{title: "Fetch", withheld: :maybe}} = Screen.read(cut, release)

      # A hook's own note is no text of the call.
      note = String.replace(fixture(release, "web-1900"), "about this call.", "about this…")
      note = String.replace(note, "this… [settings]", "this…")
      assert note =~ ~r/this…$/m
      assert {:ok, read} = Screen.read(note, release)
      refute Map.has_key?(read, :withheld)
    end
  end

  test "2.1.322: a WebFetch address too long to draw is withheld, in the menu with no last line" do
    assert {:ok, %{title: "Fetch", withheld: :all, options: options}} =
             Screen.read(fixture("2.1.322", "web-url-5100"), "2.1.322")

    assert options == ["Yes", "No, and tell Claude what to do differently (esc)"]
  end

  test "2.1.354: the hint alone says it, whole or cut by the pane" do
    screen = "2.1.354" |> fixture("edit-3000") |> String.replace("[+995 chars]", "")
    assert {:ok, %{withheld: :part}} = Screen.read(screen, "2.1.354")

    cut = String.replace(screen, "One-time Yes only: places not shown ·", "One-time Yes on… ·")
    assert {:ok, %{withheld: :part}} = Screen.read(cut, "2.1.354")
  end

  test "2.1.322: only the whole mark at a line's end, under a Write's or an Edit's title" do
    screen = fixture("2.1.322", "edit-3000")

    for {old, new} <- [
          {"[+995 chars]", "[+ chars]"},
          {"[+995 chars]", "[+995 chars] more"},
          {" Edit file", " Bash command"}
        ] do
      assert screen =~ old
      assert {:ok, read} = Screen.read(String.replace(screen, old, new), "2.1.322")
      refute Map.has_key?(read, :withheld), new
    end
  end

  for release <- @releases do
    test "#{release}: a sentence broken by a narrow pane is one, and a command's own is none" do
      screen = fixture(unquote(release), "bash-5000")
      says = "(value cannot be shown in full"
      broken = String.replace(screen, says, "(value cannot be\n shown in full")
      assert {:ok, %{withheld: :all}} = Screen.read(broken, unquote(release))

      own = String.replace(screen, says, "│ " <> says)
      assert {:ok, read} = Screen.read(own, unquote(release))
      refute Map.has_key?(read, :withheld)
    end
  end

  defp fixture(release, what) do
    File.read!(Path.join([__DIR__, "fixtures", release, "permission-withheld-#{what}.txt"]))
  end
end
