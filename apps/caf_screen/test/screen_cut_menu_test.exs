defmodule CodingAgentFramework.ScreenCutMenuTest do
  @moduledoc """
  F-1014: a permission menu taller than its pane, as 2.1.322 and 2.1.354 drew it in a pane of 80 by
  24, recorded with the real program (`permission-cut-*.ansi`): a command, a new file, an edit, a
  command a hook asked about, an agent's own text in the shape of a menu, and a named session's menu.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  @auto "Yes, and switch to auto mode · auto mode handles these prompts for you"
  @edits "Yes, and switch to accept edits (auto-approve file edits and common file commands) " <>
           "for this session (shift+tab)"

  for release <- ["2.1.322", "2.1.354"] do
    test "#{release}: what stands of a cut menu is its text's end, its question and options" do
      assert {:ok, bash} = cut(unquote(release), "bash")
      assert List.last(bash.rows) == " │ touch made # one 80"
      assert Enum.all?(bash.rows, &String.starts_with?(&1, " │ touch made # one "))
      assert bash.question == "Do you want to proceed?"
      assert bash.options == ["Yes", "Yes, and don’t ask again for: touch made *", @auto, "No"]
      assert bash.selected == "Yes"
      refute Map.has_key?(bash, :withheld)

      assert {:ok, write} = cut(unquote(release), "write")
      assert List.last(write.rows) == "  80 text line 80"
      assert write.question == "Do you want to create long.txt?"
      assert write.options == ["Yes", @edits, "No"]

      assert {:ok, edit} = cut(unquote(release), "edit")
      assert List.last(edit.rows) =~ "No newline at end of file"
      assert edit.question == "Do you want to make this edit to edit.txt?"
    end

    test "#{release}: a hook's reason is no text of the call" do
      assert {:ok, menu} = cut(unquote(release), "hook")
      assert List.last(menu.rows) == " │ touch made # one 80"
      assert menu.question == "Do you want to proceed?" and menu.options == ["Yes", "No"]

      # Its reason so long that the text's lower rule is above the screen too.
      [_text, under] = String.split(fixture(unquote(release), "hook"), ~r/╌+\n/u)

      assert {:ok, %{rows: [], question: "Do you want to proceed?"}} =
               Screen.cut_menu(under, unquote(release))
    end

    # In a pane of 200 by 50. The framework gives each agent it starts a name.
    test "#{release}: a session with a name draws its rule under the hints" do
      assert {:ok, menu} = cut(unquote(release), "named")
      assert List.last(menu.rows) == " │ ls # one 80"
      assert menu.question == "Do you want to proceed?" and menu.options == ["Yes", "No"]
    end

    test "#{release}: `read/2` places no cut menu, and an agent's own text is none" do
      for what <- ["bash", "write", "edit", "hook"] do
        assert {:unknown, {:unrecognized, _}} =
                 Screen.read(fixture(unquote(release), what), unquote(release))
      end

      assert cut(unquote(release), "talk") == :none
    end

    test "#{release}: a menu whose rule stands is not cut" do
      whole = String.duplicate("─", 80) <> "\n" <> fixture(unquote(release), "bash")
      assert Screen.cut_menu(whole, unquote(release)) == :none
    end
  end

  test "2.1.354 counts the lines above, and a menu that does not is not known to be cut" do
    counted = fixture("2.1.354", "bash")
    bare = String.replace(counted, ~r/^.*more lines.*\n/m, "")
    assert bare != counted
    assert Screen.cut_menu(bare, "2.1.354") == :none
  end

  test "a release with no reading is refused" do
    assert {:refused, {:unknown_release, "0.0.1"}} = Screen.cut_menu("x", "0.0.1")
  end

  defp cut(release, what), do: release |> fixture(what) |> Screen.cut_menu(release)

  defp fixture(release, what),
    do: File.read!(Path.join([__DIR__, "fixtures", release, "permission-cut-#{what}.ansi"]))
end
