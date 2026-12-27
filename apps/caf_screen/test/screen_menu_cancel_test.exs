defmodule CodingAgentFramework.ScreenMenuCancelTest do
  @moduledoc """
  F-993: a hook's ask draws Claude Code's permission menu, and Claude Code draws "Tab to amend"
  in its footer only while Yes or No is marked. With the marker on the option between them, the
  footer is the bare cancel line. Each screen here is made from the release's
  `permission-dialog.txt` fixture: the hook's three options, the marker on one, and its footer.
  The named form ends with the box's named rule, as a session started with `--name` draws it;
  that line is the last line of 2.1.322's `permission-read-outside.txt`.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  @options ["Yes", "Yes, and don't ask again for Bash commands in /work/repo", "No"]

  # Each release's footer while Yes or No is marked, and its bare cancel line.
  @footers %{
    "2.1.322" => {"Esc to cancel · Tab to amend", "Esc to cancel"},
    "2.1.354" => {"tab to amend · esc to cancel", "esc to cancel"}
  }

  for release <- ["2.1.322", "2.1.354"], {form, kind} <- [plain: :permission, named: :menu] do
    test "#{release}, #{form}: the menu reads as one #{kind} with the marker on each option" do
      readings = for n <- 1..3, do: read(unquote(release), n, unquote(form), @options)

      for {{:ok, reading}, n} <- Enum.with_index(readings, 1) do
        assert %{state: :dialog, kind: unquote(kind), options: @options} = reading
        assert reading.selected == Enum.at(@options, n - 1)
      end

      # One dialog whatever the marker: `Inlet`'s check that the pane still shows it holds.
      assert readings
             |> Enum.map(fn {:ok, r} -> Map.delete(r, :selected) end)
             |> Enum.uniq()
             |> length() == 1
    end

    test "#{release}, #{form}: a second option wider than the pane reads with the marker on it" do
      wrapped = [
        "Yes",
        "Yes, and don't ask again for Bash commands in\n      /work/repo/a/folder/deep/down",
        "No"
      ]

      assert {:ok, %{kind: unquote(kind), options: options, selected: selected}} =
               read(unquote(release), 2, unquote(form), wrapped)

      assert selected ==
               "Yes, and don't ask again for Bash commands in /work/repo/a/folder/deep/down"

      assert options == ["Yes", selected, "No"]
    end

    # 2.1.322's `:permission` kind reads its footer "Esc to cancel" by its start, as it always has.
    if {release, form} != {"2.1.322", :plain} do
      test "#{release}, #{form}: a last line that only begins with the cancel line is no footer" do
        {_, bare} = @footers[unquote(release)]
        screen = made(unquote(release), 2, unquote(form), @options, bare <> " · Tab to undo")
        refute match?({:ok, %{state: :dialog}}, Screen.read(screen, unquote(release)))
      end
    end
  end

  defp read(release, marker, form, options),
    do: Screen.read(made(release, marker, form, options), release)

  # The fixture's options and footer replaced: the marker on option `marker`, and the footer
  # Claude Code draws with it, unless `footer` is given.
  defp made(release, marker, form, options, footer \\ nil) do
    {full, bare} = @footers[release]
    footer = footer || if marker in [1, length(options)], do: full, else: bare
    text = fixture(release, "permission-dialog.txt") |> String.trim_trailing()
    [head, _options_and_footer] = String.split(text, "\n ❯ 1. Yes\n", parts: 2)

    drawn =
      for {option, n} <- Enum.with_index(options, 1),
          do: " #{if n == marker, do: "❯", else: " "} #{n}. #{option}"

    named = if form == :named, do: [named_rule()], else: []
    Enum.join([head | drawn] ++ [" " <> footer | named], "\n")
  end

  defp named_rule do
    line =
      fixture("2.1.322", "permission-read-outside.txt")
      |> String.trim_trailing()
      |> String.split("\n")
      |> List.last()

    assert line =~ ~r/\A─+ \S+ ─\z/u
    line
  end

  defp fixture(release, name),
    do: File.read!(Path.join([__DIR__, "fixtures", release, name]))
end
