defmodule CodingAgentFramework.ScreenActivityTest do
  @moduledoc """
  `Screen.activity/2` (F-750) on 2.1.322's and 2.1.354's captures, and on captures with one line changed
  where no capture shows what is read: a spinner's time and tokens, and a tool's line as it
  runs above the spinner.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  @fixtures Path.expand("fixtures/2.1.322", __DIR__)
  @fixtures_354 Path.expand("fixtures/2.1.354", __DIR__)
  @release "2.1.322"
  @none %{verb: nil, elapsed_s: nil, tokens_down: nil, tool: nil, compacting: false}

  test "a turn that runs is working, with its spinner's verb" do
    assert activity("turn-running.txt") ==
             {:ok, %{@none | verb: "Ionizing"} |> Map.merge(%{state: :working, why: nil})}

    # The spinner while Stop hooks run: its time is the last part of the parentheses.
    assert {:ok, %{state: :working, verb: "Roosting", elapsed_s: 0, tokens_down: nil}} =
             activity("usage-limit-stop-hooks.txt")

    # A retry draws no spinner: working, and nothing more is read.
    assert activity("api-retrying.txt") == {:ok, Map.merge(@none, %{state: :working, why: nil})}
  end

  # F-884: the words are the release's, so an app never compares the verb.
  test "a compaction's spinner says so, and a verb of its own does not" do
    rule = String.duplicate("─", 20)
    screen = &"✳ #{&1}… (2m 5s · ↓ 1.2k tokens)\n#{rule}\n❯ \n#{rule}\n"

    for release <- ["2.1.322", "2.1.354"] do
      assert {:ok, %{state: :working, compacting: true, elapsed_s: 125, tokens_down: 1_200}} =
               Screen.activity(screen.("Compacting conversation"), release)

      assert {:ok, %{state: :working, compacting: false, verb: "Compacting"}} =
               Screen.activity(screen.("Compacting"), release)
    end
  end

  test "an ended turn is idle, and why says what holds it" do
    for {file, why} <- [
          {"turn-ended.txt", nil},
          {"idle-empty.ansi", nil},
          {"api-error-500.txt", "error"},
          {"permission-dialog.txt", "dialog"},
          {"usage-limit-wait.txt", "usage_limit_wait"},
          {"login-expired.txt", "expired"},
          {"not-logged-in.txt", "logged_out"},
          {"exited.txt", "exited"}
        ] do
      assert activity(file) == {:ok, Map.merge(@none, %{state: :idle, why: why})}, file
    end
  end

  # 2.1.354 draws the spinner as 2.1.322 does, so its reading keeps 2.1.322's `activity`. Its
  # retry line, "✻ API error · retrying in 1s · attempt 1/10", has no `…`: working, no verb.
  test "2.1.354's captures" do
    for {file, state, why, verb} <- [
          {"turn-running.txt", :working, nil, "Effecting"},
          {"api-retrying.txt", :working, nil, nil},
          {"api-error-500.txt", :idle, "error", nil},
          {"permission-dialog.txt", :idle, "dialog", nil},
          {"idle-empty.txt", :idle, nil, nil}
        ] do
      screen = File.read!(Path.join(@fixtures_354, file))

      assert Screen.activity(screen, "2.1.354") ==
               {:ok, Map.merge(@none, %{state: state, why: why, verb: verb})},
             file
    end
  end

  test "a screen the release cannot place answers as read/2 does" do
    assert activity("garbled-pane.txt") == {:unknown, {:unrecognized, @release}}
    assert Screen.activity("", "0.0.1") == {:refused, {:unknown_release, "0.0.1"}}
  end

  # Not captured: the spinner's time in minutes or hours and its tokens, as the CLI's own text draws them.
  test "a spinner's time and tokens, in any order inside its parentheses" do
    for {drawn, elapsed, tokens} <- [
          {"✳ Ionizing… (12s · ↓ 340 tokens)", 12, 340},
          {"✳ Ionizing… (↓ 1.2k tokens · 2m 5s)", 125, 1200},
          {"✳ Ionizing… (1h 2m 3s)", 3723, nil},
          {"✳ Ionizing… (1h 4s · ↓ 9 tokens)", 3604, 9},
          {"✳ Ionizing… (esc to interrupt)", nil, nil}
        ] do
      assert {:ok, %{verb: "Ionizing", elapsed_s: ^elapsed, tokens_down: ^tokens}} =
               "turn-running.txt" |> fixture() |> replace("✳ Ionizing…", drawn) |> activity(),
             drawn
    end
  end

  # Not captured while a turn runs: F-679's capture draws the line in a dialog's turn, two
  # columns in under the last message. A tool's line under the spinner's block is not read.
  test "a tool's line as it runs, in the block above the spinner" do
    running = "  Running mix test apps/caf_screen…"

    screen =
      fixture("turn-running.txt") |> replace("✳ Ionizing…", "⏺ Bash\n#{running}\n\n✳ Ionizing…")

    assert {:ok, %{state: :working, verb: "Ionizing", tool: "Running mix test apps/caf_screen…"}} =
             activity(screen)

    ended = fixture("turn-ended.txt") |> String.replace("\n\n", "\n#{running}\n\n", global: false)
    assert {:ok, %{state: :idle, tool: nil}} = activity(ended)
  end

  defp activity(name_or_screen) do
    screen =
      if String.contains?(name_or_screen, "\n"), do: name_or_screen, else: fixture(name_or_screen)

    Screen.activity(screen, @release)
  end

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  defp replace(screen, from, to) do
    true = String.contains?(screen, from)
    String.replace(screen, from, to)
  end
end
