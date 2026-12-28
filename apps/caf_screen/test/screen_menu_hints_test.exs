defmodule CodingAgentFramework.ScreenMenuHintsTest do
  @moduledoc """
  F-993: a permission menu's last line is hints between ` · `, and which ones are drawn changes
  with the marked option, the caller and the pane's width. Each screen here is a recording of
  the release (`Cli.MenuHintsTest`), `permission-menu-<case>-<what>.txt`:

    * `plain`: the session's own Bash call, four options, the marker on each;
    * `sub`: the same call by a subagent that runs in the background, which adds the hint that
      stops background agents;
    * `small-sub`: that call in a pane 60 columns wide, which cuts that hint with `…`;
    * `hook`: the call a PreToolUse hook answers `ask`, two options, the marker on each, then
      Tab on Yes and a comment typed; `plain-no`: Tab on No and a comment typed;
    * `unnumbered`: a background subagent's Write that auto mode can't check (F-996);
    * `sub-again`: a `sub` menu after the default key that stops background agents was pressed
      once, which says "again" in that hint.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  @releases ["2.1.322", "2.1.354"]

  for release <- @releases, {group, n} <- [plain: 4, sub: 4, small_sub: 4, hook: 2] do
    test "#{release}, #{group}: the menu reads as one permission dialog with the marker on each" do
      readings =
        for k <- 1..unquote(n) do
          screen = fixture(unquote(release), "#{unquote(group)}-marker-#{k}")

          assert {:ok, %{state: :dialog, kind: :permission} = r} =
                   Screen.read(screen, unquote(release))

          r
        end

      for {reading, k} <- Enum.with_index(readings, 1) do
        assert length(reading.options) == unquote(n)
        assert reading.selected == Enum.at(reading.options, k - 1)
      end

      # One dialog whatever the marker: `Inlet`'s check that the pane still shows it holds.
      assert readings |> Enum.map(&Map.delete(&1, :selected)) |> Enum.uniq() |> length() == 1
    end
  end

  for release <- @releases do
    test "#{release}: with a comment open, the marked option reads as its comment line" do
      for {what, line} <- [
            {"hook-tab", "Yes, and tell Claude what to do next"},
            {"hook-typed", "Yes, only here"},
            {"plain-no-tab", "No, and tell Claude what to do differently"},
            {"plain-no-typed", "No, only here"}
          ] do
        screen = fixture(unquote(release), what)

        assert {:ok, %{kind: :permission, selected: ^line}} =
                 Screen.read(screen, unquote(release)),
               what
      end
    end

    # Recorded after the default key that stops background agents was pressed once: the hint
    # says "again", the menu is the same (a hint it did not know would take the menu away).
    test "#{release}: the stop hint after one press of its key reads as the same menu" do
      assert {:ok, %{state: :dialog, kind: :permission, selected: "No"} = again} =
               Screen.read(fixture(unquote(release), "sub-again"), unquote(release))

      assert length(again.options) == 4
    end
  end

  # F-997: a press tells a menu by its title and detail too, so both must stay as they are while
  # one menu is shown. The box's named rule under it, as a named session draws it, makes it a
  # menu no rule names, whose detail is read.
  @one_menu [
    ~w(plain-marker-1 plain-marker-2 plain-marker-3 plain-marker-4 plain-no-tab plain-no-typed),
    ~w(sub-marker-1 sub-marker-2 sub-marker-3 sub-marker-4 sub-again),
    ~w(small-sub-marker-1 small-sub-marker-2 small-sub-marker-3 small-sub-marker-4),
    ~w(hook-marker-1 hook-marker-2 hook-tab hook-typed)
  ]

  for release <- @releases, [first | _] = screens <- @one_menu do
    test "#{release}, #{first}: the title and detail stay with the marker, a comment and the hints" do
      read =
        for screen <- unquote(screens) do
          named = String.trim_trailing(fixture(unquote(release), screen)) <> "\n──── alpha ─\n"
          assert {:ok, %{kind: :menu} = menu} = Screen.read(named, unquote(release))
          {menu.title, menu.detail}
        end

      assert [{"Bash command" <> _, [_ | _] = detail}] = Enum.uniq(read)
      assert "touch ran" in detail
    end
  end

  # F-996: the menu for a call auto mode can't check, No first and no numbers.
  describe "the menu with no numbers" do
    test "it reads as a menu with the marker on each option" do
      no = fixture("2.1.354", "unnumbered-marker-1")
      assert {:ok, menu} = Screen.read(no, "2.1.354")

      assert menu == %{
               state: :dialog,
               kind: :menu,
               title: "Create file · from the helper-fg agent",
               detail: [
                 "../../outside/fg.txt",
                 "1 note",
                 "Auto mode can't check actions in this session, so this one needs your approval",
                 "Do you want to create fg.txt?"
               ],
               options: ["No", "Yes"],
               selected: "No"
             }

      yes = options(no, ["   No", " ❯ Yes"])
      assert Screen.read(yes, "2.1.354") == {:ok, %{menu | selected: "Yes"}}
      assert Screen.option_keys(menu, "Yes") == {:ok, ["Down"]}
    end

    test "other labels, another order, no one marker or another option above are not read" do
      no = fixture("2.1.354", "unnumbered-marker-1")

      for drawn <- [
            [" ❯ Yes", "   No"],
            [" ❯ No", "   Yes, always"],
            ["   No", "   Yes"],
            [" ❯ No", " ❯ Yes"],
            [" ❯ No", "     Yes"],
            ["   Later", " ❯ No", "   Yes"],
            [" ❯ No", "   Yes", "   Later"]
          ] do
        assert {:unknown, {:unrecognized, _}} = Screen.read(options(no, drawn), "2.1.354"),
               inspect(drawn)
      end
    end

    # The notice above it has the words of the dialog a session draws before its first one.
    test "the main agent's own menu reads on each release, under its footer there" do
      yes = fixture("2.1.354", "unnumbered-main-marker-2")

      assert {:ok, %{kind: :menu, title: "Bash command", selected: "Yes"} = menu} =
               Screen.read(yes, "2.1.354")

      assert menu.options == ["No", "Yes"]

      old = fixture("2.1.322", "unnumbered-marker-1")

      assert {:ok, %{kind: :menu, title: "Bash command", selected: "No"} = menu} =
               Screen.read(old, "2.1.322")

      assert menu.options == ["No", "Yes"]
      assert Enum.any?(menu.detail, &(&1 =~ "exec </dev/null; A=b ./serve"))
    end

    # No recording had this menu with a count (F-1011), so the count is put into the capture.
    test "a count at its title's right is read apart from the title" do
      no = fixture("2.1.354", "unnumbered-marker-1")
      title = "Create file · from the helper-fg agent"
      assert {:ok, %{title: ^title} = menu} = Screen.read(no, "2.1.354")

      made = String.replace(no, ~r/#{title} *$/m, title <> String.duplicate(" ", 60) <> "1 of 2")
      assert Screen.read(made, "2.1.354") == {:ok, Map.put(menu, :count, "1 of 2")}
    end

    test "it is read under a permission menu's hints alone" do
      no = fixture("2.1.354", "unnumbered-marker-1")
      lines = no |> String.trim_trailing() |> String.split("\n")
      plain = lines |> List.replace_at(-1, " enter to confirm · esc to cancel") |> Enum.join("\n")
      assert {:unknown, {:unrecognized, _}} = Screen.read(plain, "2.1.354")
    end

    defp options(screen, drawn),
      do: String.replace(screen, " ❯ No\n   Yes\n", Enum.join(drawn, "\n") <> "\n")
  end

  # F-1007: the dialog a session draws before its main agent's first such menu.
  for release <- @releases do
    test "#{release}: the dialog that auto mode can't check reads as a menu of its Enter alone" do
      screen = notice(unquote(release))
      assert {:ok, %{state: :dialog, kind: :menu} = menu} = Screen.read(screen, unquote(release))
      assert menu.title == "Auto mode can't check actions in this session"
      assert {menu.options, menu.selected} == {["Stay in auto mode"], "Stay in auto mode"}
      assert "Auto mode's safety check runs on the server." <> _ = hd(menu.detail)
      refute Enum.any?(menu.detail, &(&1 =~ ~r/shift\+tab/i))
      assert Screen.option_keys(menu, "Stay in auto mode") == {:ok, []}
    end

    test "#{release}: that dialog with another title or last line is not read" do
      screen = notice(unquote(release))
      lines = screen |> String.trim_trailing() |> String.split("\n")
      last = List.last(lines)

      for made <- [
            String.replace(screen, "Auto mode can't check actions in this session", "Another"),
            Enum.join(List.replace_at(lines, -1, last <> " now"), "\n"),
            Enum.join(
              List.replace_at(lines, -1, String.replace(last, ~r/ · shift.*stop/i, "")),
              "\n"
            )
          ] do
        assert made != screen
        assert {:unknown, {:unrecognized, _}} = Screen.read(made, unquote(release))
      end
    end
  end

  # F-1007: 2.1.322's WebFetch menu draws no last line of keys.
  describe "2.1.322's menu with no footer" do
    @last "   3. No, and tell Claude what to do differently (esc)"

    test "it reads as a menu by its last option" do
      assert {:ok, %{kind: :menu, title: "Fetch", selected: "Yes"} = menu} =
               Screen.read(fixture("2.1.322", "fetch"), "2.1.322")

      assert menu.options == [
               "Yes",
               "Yes, and don't ask again for example.invalid",
               "No, and tell Claude what to do differently (esc)"
             ]

      assert "url: https://example.invalid/" in menu.detail
    end

    test "another last option, or a line under it, is not read" do
      screen = fixture("2.1.322", "fetch")

      for line <- ["   3. No", @last <> " now", @last <> "\n more"] do
        made = String.replace(screen, @last, line)
        assert made != screen
        refute match?({:ok, %{state: :dialog}}, Screen.read(made, "2.1.322")), line
      end
    end

    # A reply may end in the same list, under a rule of its own, with the box under it.
    test "the same lines in the agent's own output, the box drawn below, are no menu" do
      [output, _named] =
        fixture("2.1.322", "fetch") |> String.trim_trailing() |> String.split(@last)

      idle = File.read!(Path.join([__DIR__, "fixtures", "2.1.322", "idle-empty.txt"]))
      lines = idle |> String.trim_trailing() |> String.split("\n")
      box = Enum.find_index(lines, &String.starts_with?(&1, "────"))

      for blank <- [[], [""]] do
        made = Enum.join([output <> @last] ++ blank ++ Enum.drop(lines, box), "\n")
        assert {:ok, %{state: :idle}} = Screen.read(made, "2.1.322")
      end
    end
  end

  defp notice(release),
    do: File.read!(Path.join([__DIR__, "fixtures", release, "auto-mode-unchecked-dialog.txt"]))

  # Each a last line Claude Code does not draw, in place of a recorded `sub` menu's.
  @not_footers %{
    "2.1.322" => [
      "Esc to cancel · ctrl+y to undo",
      "Tab to amend · ctrl+x ctrl+k twice to stop background agents",
      "Esc… · ctrl+x ctrl+k twice to stop background agents",
      "Esc to cancel · Tab to… · ctrl+x ctrl+k twice to sto…",
      "Esc to cancel · Esc to cancel",
      "Esc to cancel · Tab to amend · ctrl+x ctrl+k twice to stop background agents now"
    ],
    "2.1.354" => [
      "esc to cancel · ctrl+y to undo",
      "tab to amend · ctrl+x ctrl+k twice to stop background agents",
      "tab to amend · ctrl+x ctrl+k tw… · esc…",
      "tab to… · ctrl+x ctrl+k tw… · esc to cancel",
      "esc to cancel · esc to cancel",
      "tab to amend · ctrl+x ctrl+k twice to stop background agents · esc to cancel now"
    ]
  }

  for release <- @releases do
    test "#{release}: a line of an unknown hint, no whole cancel, two cut hints or a hint twice is no footer" do
      screen = fixture(unquote(release), "sub-marker-1")
      lines = screen |> String.trim_trailing() |> String.split("\n")
      assert {:ok, %{state: :dialog}} = Screen.read(screen, unquote(release))

      for line <- @not_footers[unquote(release)] do
        made = Enum.join(List.replace_at(lines, -1, " " <> line), "\n")
        refute match?({:ok, %{state: :dialog}}, Screen.read(made, unquote(release))), line
      end
    end
  end

  # F-1011: the first of three equal calls that run side by side, recorded at 180 columns and
  # again after the pane was made 110 wide. Only the spaces before the count differ.
  for release <- @releases, what <- ["count", "count-110"] do
    test "#{release}, #{what}: the count is read apart from the title" do
      assert {:ok, %{kind: :menu} = menu} =
               Screen.read(fixture(unquote(release), unquote(what)), unquote(release))

      assert %{title: "Bash command", count: "1 of 3", options: ["Yes", "No"]} = menu
      assert ["Case count", "ls" | _] = menu.detail
    end

    test "#{release}, #{what}: a menu with no count, or a title that says one, has none" do
      screen = fixture(unquote(release), unquote(what))

      for title <- ["Bash command", "Step 1 of 3"] do
        made = String.replace(screen, ~r/Bash command +1 of 3/, title)
        assert {:ok, %{kind: :menu, title: ^title} = menu} = Screen.read(made, unquote(release))
        refute Map.has_key?(menu, :count)
      end
    end
  end

  defp fixture(release, what) do
    name = "permission-menu-#{String.replace(what, "_", "-")}.txt"
    File.read!(Path.join([__DIR__, "fixtures", release, name]))
  end
end
