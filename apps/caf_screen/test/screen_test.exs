defmodule CodingAgentFramework.ScreenTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  doctest Screen

  @fixtures Path.expand("fixtures/2.1.322", __DIR__)
  @manifest @fixtures |> Path.join("manifest.json") |> File.read!() |> JSON.decode!()
  @release @manifest["claude_version"]

  @trust ["No, exit", "Yes, I trust this folder"]
  @imports ["No, disable external imports", "Yes, allow external imports"]
  @long "/work/shared-notes-with-a-deliberately-…e-path-onto-another-line/" <>
          "outside-file-with-a-long-name.md"
  @permission [
    "Yes",
    "Yes, and always allow access to /work/repo from this project",
    "Yes, and switch to auto mode · auto mode handles these prompts for you",
    "No"
  ]
  @menu [
    "Stop and wait for limit to reset",
    "Wait here, then continue automatically at Nov 22 at 11:58pm",
    "Upgrade your plan"
  ]
  @ask %{
    state: :dialog,
    kind: :menu,
    title: "Go on, yes or no?",
    detail: ["Yes: Continue the session.", "No: Stop here and wait."],
    options: ["Yes", "No", "Chat about this"],
    selected: "Yes",
    numbers: %{"Yes" => 1, "No" => 2, "Type something." => 3, "Chat about this" => 4}
  }
  @teach %{
    state: :dialog,
    kind: :menu,
    title: "Teach auto mode about your environment?",
    detail: ["Auto mode works better when it knows your environment. Takes about a minute."],
    options: ["Yes", "Not now", "Don't show again"]
  }

  # The text `cli_box_test.exs` types, wrapped at 200 columns at a word's end.
  @wrapped [
    Enum.map_join(1..29, " ", &"word#{&1}"),
    Enum.map_join(30..40, " ", &"word#{&1}") <> " wrapend"
  ]

  # The 500's line after the last retry, as `api-error-500` draws it (F-545's capture).
  @error_500 "API Error: 500 Internal server error. This is a server-side issue, usually " <>
               "temporary — try again in a moment. If it persists, check your inference " <>
               "gateway (127.0.0.1:32363)."

  @themes [
    "Auto (match terminal)",
    "Dark mode",
    "Light mode",
    "Dark mode (colorblind-friendly)",
    "Light mode (colorblind-friendly)",
    "Dark mode (ANSI colors only)",
    "Light mode (ANSI colors only)"
  ]

  # What each state the capture script records reads as. A state the manifest names and this
  # map does not fails the test below, so a new capture is read before it is trusted.
  @expected %{
    "trust-dialog" => %{state: :dialog, kind: :trust, options: @trust, selected: "No, exit"},
    "idle-empty" => %{state: :idle, box: :empty},
    "text-typed" => %{state: :idle, box: {:text, "hello from the capture script"}},
    "turn-running" => %{state: :running},
    "turn-ended" => %{state: :idle, box: :empty},
    "permission-dialog" => %{
      state: :dialog,
      kind: :permission,
      options: @permission,
      selected: "Yes"
    },
    "turn-ended-after-tool" => %{state: :idle, box: :empty},
    "exited" => %{state: :exited},
    "imports-dialog" => %{
      state: :dialog,
      kind: :imports,
      options: @imports,
      selected: "No, disable external imports",
      paths: ["/work/outside.md"],
      shortened: []
    },
    # A path wider than the pane, shortened in the middle on one line (F-144's capture).
    "imports-long-path" => %{
      state: :dialog,
      kind: :imports,
      options: @imports,
      selected: "No, disable external imports",
      paths: [@long],
      shortened: [@long]
    },
    # A main session as the framework launches it, its name in the rule above the box (F-153).
    "main-idle" => %{state: :idle, box: :empty},
    "main-text" => %{state: :idle, box: {:text, "a short draft"}},
    # A usage limit's two screens and what each leaves (F-181's captures).
    "usage-limit-menu" => %{
      state: :dialog,
      kind: :usage_limit_menu,
      options: @menu,
      selected: "Stop and wait for limit to reset"
    },
    "usage-limit-wait" => %{state: :usage_limit_wait, at: "7:57am"},
    "usage-limit-stopped" => %{state: :idle, box: :empty},
    "usage-limit-went-on" => %{state: :idle, box: :empty},
    # A menu no rule names, above the box (F-198), with the marker on 1 and, after Down, on 2.
    "menu" => Map.put(@teach, :selected, "Yes"),
    "menu-down" => Map.put(@teach, :selected, "Not now"),
    # A permission dialog no reading names, drawn in the box's place (F-228): a menu to a person,
    # its tool and its question in the detail, the `╌` rules around the tool left out.
    "permission-read-outside" => %{
      state: :dialog,
      kind: :menu,
      title: "Read outside the working directories",
      detail: [
        "Read(/home/user/notes/hand-off.md)",
        "Auto mode and the sandbox read outside the working directories without asking. Yes or No " <>
          "answers for this read; the rest is for later reads. Block: the file tools",
        "refuse reads outside the working directories in every project. The sandbox doesn't " <>
          "enforce it on this machine (off, filesystem rules relaxed, managed read-path lock",
        "on, or working directory name has glob characters). Auto mode asks before each shell " <>
          "command it can't check. To undo, remove",
        "permissions.blockReadsOutsideWorkingDirectories from your user settings; file tools " <>
          "follow next session, sandboxed commands at once.",
        "Allow this read outside the working directories?"
      ],
      options: [
        "Yes, and keep allowing any reads outside the working directories",
        "No, and block reads outside the working directories from now on",
        "No, and ask again next time",
        "Yes, but ask again next time"
      ],
      selected: "Yes, and keep allowing any reads outside the working directories"
    },
    # Claude Code's own question (F-230): a menu of its labels, the descriptions in the detail,
    # "Type something." left out (no press answers it) and each option's number as drawn.
    "ask-question" => @ask,
    # A dim prompt suggestion is no typed text; without its colors nothing says it is one.
    "suggestion" => %{state: :idle, box: :empty},
    "suggestion-plain" => %{state: :idle, box: {:text, "yes, run the end-to-end rerun"}},
    # A new account's onboarding, before the trust dialog (F-499): the theme picker, its marker
    # on the theme in use, and the security notes, answered by Enter.
    "theme-picker" => %{state: :dialog, kind: :theme, options: @themes, selected: "Dark mode"},
    "security-notes" => %{
      state: :dialog,
      kind: :security_notes,
      options: ["Press Enter to continue…"],
      selected: "Press Enter to continue…"
    },
    # The box's states on the CLI tier (F-544): a wrap and a newline draw alike, each further
    # line two columns in; a paste of 12 lines folds on one line. Each after Ctrl-L, then the
    # sentinel Q: the text kept, Q after it.
    "box-wrapped" => %{state: :idle, box: {:lines, @wrapped}},
    "box-wrapped-ctrl-l" => %{
      state: :idle,
      box: {:lines, List.update_at(@wrapped, 1, &(&1 <> "Q"))}
    },
    "box-newline" => %{state: :idle, box: {:lines, ["first line", "second line"]}},
    "box-newline-ctrl-l" => %{state: :idle, box: {:lines, ["first line", "second lineQ"]}},
    "box-paste-fold" => %{state: :idle, box: {:text, "[Pasted text #1 +11 lines]"}},
    "box-paste-fold-ctrl-l" => %{state: :idle, box: {:text, "[Pasted text #1 +11 lines]Q"}},
    "box-short-ctrl-l" => %{state: :idle, box: {:text, "short textQ"}},
    # The CLI tier's captures (F-545). The wait reads with its subscription suffix, and past
    # its reset with no time (F-554). The menu reads under a rule that holds the usage warning,
    # and a request the CLI tries again is a turn that runs, as is one whose Stop hooks run.
    # An error after the last retry is an ended turn with its error (F-555). A login lost, or
    # its credentials removed, reads logged out (F-563).
    "usage-limit-wait-credits" => %{state: :usage_limit_wait, at: "12:21am"},
    "usage-limit-continuing-shortly" => %{state: :usage_limit_wait, at: nil},
    "usage-limit-menu-warning" => %{
      state: :dialog,
      kind: :usage_limit_menu,
      options: [
        "Stop and wait for limit to reset",
        "Wait here, then continue automatically at Dec 14, 12:24am",
        "Switch to usage credits"
      ],
      selected: "Stop and wait for limit to reset"
    },
    "usage-limit-stop-hooks" => %{state: :running},
    "login-expired" => %{state: :logged_out, reason: :expired},
    "not-logged-in" => %{state: :logged_out, reason: :logged_out},
    "login-interrupted" => %{state: :idle, box: :empty},
    "api-error-500" => %{state: :idle, box: :empty, error: @error_500},
    "api-retrying" => %{state: :running, retrying: true},
    "api-retrying-529" => %{state: :running, retrying: true},
    "api-error-529" => %{
      state: :idle,
      box: :empty,
      error:
        String.replace(
          String.replace(@error_500, "500 Internal server error", "529 Overloaded"),
          "32363",
          "26127"
        )
    },
    "api-error-timeout" => %{
      state: :idle,
      box: :empty,
      error: "Request timed out (API_TIMEOUT_MS=4000ms, try increasing it)"
    }
  }

  @suggested "yes, run the end-to-end rerun"

  # F-857: a person's `/login` in a pane whose login expired, recorded on 2.1.322 by
  # `apps/caf_real/test/cli_pane_login_test.exs`, at 200 columns. Out of the manifest, which
  # the capture script writes.
  test "a pane login's success line is read only while it is the last line drawn" do
    success = fixture("pane-login-success.ansi")
    assert {:ok, %{state: :running, login: :success}} = Screen.read(success, @release)

    # Another result under the echo is no success.
    other = edit("pane-login-success.ansi", "Login successful", "Login interrupted")
    assert {:ok, %{state: :running} = running} = Screen.read(other, @release)
    refute Map.has_key?(running, :login)

    # A reply after it: the next turn ran, and the line is no longer read.
    next = fixture("pane-login-next-turn.ansi")
    assert {:ok, %{state: :idle, box: :empty} = idle} = Screen.read(next, @release)
    refute Map.has_key?(idle, :login)

    # The turn Claude Code sent again after the login lost it again, its line drawn under the
    # success line: read as lost, never as a success.
    lines = String.split(next, "\n")
    from = Enum.find_index(lines, &String.contains?(&1, "go plback"))
    to = Enum.find_index(lines, &String.contains?(&1, "Crunched for"))
    again = Enum.join(Enum.take(lines, from) ++ Enum.drop(lines, to + 1), "\n")
    assert Screen.read(again, @release) == {:ok, %{state: :logged_out, reason: :expired}}
  end

  # F-857: a lost login while a background agent runs, recorded by the same file: the `Agent`
  # block and the line that waits for it are drawn under the logged-out line, which still reads.
  test "a recorded lost login with a background agent's notices under it reads lost" do
    screen = fixture("pane-bg-lost.ansi")
    # The count is drawn bold, so the line holds escapes in its middle.
    assert screen =~ "background agent to finish"
    assert Screen.read(screen, @release) == {:ok, %{state: :logged_out, reason: :expired}}
  end

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  # The fixture `api-error-500` with its error line replaced by `drawn`.
  defp replace_error(screen, drawn) do
    replaced = String.replace(screen, ~r/^● API Error: 500 .*$/mu, drawn)
    assert replaced != screen
    replaced
  end

  # One change to a fixture; the change must apply, or the test would read the fixture itself.
  defp edit(name, from, to) do
    text = fixture(name)
    assert String.contains?(text, from), "#{name} has no #{inspect(from)}"
    String.replace(text, from, to)
  end

  test "the manifest names each fixture with escapes and without" do
    shown = Enum.reject(@manifest["fixtures"], &(&1["shown"] == false))
    assert Enum.count(shown, & &1["escapes"]) == Enum.count(shown, &(!&1["escapes"]))
    assert shown != []
  end

  for %{"file" => file, "state" => state} = entry <- @manifest["fixtures"],
      entry["shown"] != false do
    test "#{file} reads as #{state}" do
      assert Map.has_key?(@expected, unquote(state)), "no reading expected for #{unquote(state)}"
      assert Screen.read(fixture(unquote(file)), @release) == {:ok, @expected[unquote(state)]}
    end
  end

  # A viewer's window takes the size of whoever attaches, so a person's attach redraws the
  # screen at their width (F-153's new-2): each fixture reads the same with its rules redrawn
  # at 80 and at 400 columns, and with the session's name in the rule above its box.
  describe "at any width" do
    for %{"file" => file, "state" => state} = entry <- @manifest["fixtures"],
        entry["shown"] != false,
        width <- [80, 400] do
      test "#{file} reads as #{state} at #{width} columns" do
        screen = redraw(fixture(unquote(file)), unquote(width))
        assert Screen.read(screen, @release) == {:ok, @expected[unquote(state)]}
      end
    end

    test "a session's name in the rule above the box, at each width" do
      for width <- [80, 120, 400], file <- ["turn-ended.txt", "text-typed.ansi"] do
        screen = file |> fixture() |> redraw(width) |> name_rule("demo-main", width)
        assert {:ok, %{state: :idle}} = Screen.read(screen, @release), "#{file} at #{width}"
      end

      running = edit("main-idle-120.txt", "· ← for agents", "· esc to interrupt · ← for agents")
      assert Screen.read(running, @release) == {:ok, %{state: :running}}
    end

    test "a name in the rule under the box, or a rule with words and no name's shape, is not the box" do
      under = edit("main-idle-120.txt", "\n" <> String.duplicate("─", 120), "\n" <> named(120))
      assert Screen.read(under, @release) == {:unknown, {:unrecognized, @release}}

      loose = edit("main-idle-120.txt", " capture-main ─\n", " capture-main\n")
      assert Screen.read(loose, @release) == {:unknown, {:unrecognized, @release}}
    end
  end

  # Every rule of the screen drawn `width` columns wide, as Claude Code redraws at that width.
  defp redraw(screen, width) do
    rule = String.duplicate("─", width)

    screen
    |> String.split("\n")
    |> Enum.map_join("\n", fn line ->
      case Regex.run(~r/\A((?:\e\[[0-9;]*m)*)─+((?:\e\[[0-9;]*m)*) *\z/u, line) do
        [_, pre, post] -> pre <> rule <> post
        nil -> String.replace(line, ~r/─+ capture-main ─/u, named(width))
      end
    end)
  end

  defp named(width, name \\ "capture-main"),
    do: String.duplicate("─", width - String.length(name) - 3) <> " #{name} ─"

  # The rule above the box made a named one: the last rule but one.
  defp name_rule(screen, name, width) do
    lines = String.split(screen, "\n")
    rules = for {l, i} <- Enum.with_index(lines), Regex.match?(~r/\A(\e\[[0-9;]*m)*─+/u, l), do: i
    at = Enum.at(rules, -2)

    lines
    |> List.update_at(at, &String.replace(&1, ~r/─+/u, named(width, name)))
    |> Enum.join("\n")
  end

  describe "a fixture with one change" do
    # F-499: the theme picker's marker moved reads that option, with the `✔` on the theme in use.
    test "the theme picker with its marker on another theme" do
      screen =
        "theme-picker.txt"
        |> edit(" ❯ ✔ Dark mode", "   ✔ Dark mode")
        |> String.replace("     Light mode\n", " ❯   Light mode\n")

      assert {:ok, %{kind: :theme, selected: "Light mode"}} = Screen.read(screen, @release)
    end

    test "a theme picker with no option marked, or with no intro, is unrecognized" do
      unmarked = edit("theme-picker.txt", " ❯ ✔ Dark mode", "   ✔ Dark mode")
      assert Screen.read(unmarked, @release) == {:unknown, {:unrecognized, @release}}

      # /theme on a running session draws its own title; only the onboarding's is a start's.
      bare = edit("theme-picker.txt", "Let's get started.", "Theme")
      assert Screen.read(bare, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "an onboarding screen the agent printed above the box is not one" do
      for file <- ["theme-picker.txt", "security-notes.txt"] do
        screen = fixture(file) <> fixture("idle-empty.txt")
        assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: :empty}}, file
      end
    end

    test "security notes with another last line are unrecognized" do
      screen = edit("security-notes.txt", "Press Enter to continue…", "Press Enter to go on…")
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    # F-548: a live session's pane, garbled on 2.1.322 for hours, paths scrubbed. No escaped
    # form was taken, so it stays out of the manifest, whose fixtures each read as a state.
    test "the garbled pane captured on 2.1.322 is unrecognized" do
      screen = fixture("garbled-pane.txt")
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
      assert Screen.redraw_key(@release) == {:ok, "C-l"}
    end

    # F-228: a permission dialog whose question no reading names is a menu to a person, not an
    # unrecognized screen that leaves the agent reading as idle.
    test "a permission dialog with an unknown question is a menu to a person" do
      screen = edit("permission-dialog.txt", "Do you want to proceed?", "Do you want to edit?")
      assert {:ok, %{state: :dialog, kind: :menu, detail: detail}} = Screen.read(screen, @release)
      assert List.last(detail) == "Do you want to edit?"
    end

    # F-664: 2.1.322's auto mode confirm, once its classifier blocked three actions in a row,
    # counts down to an automatic denial on a line it draws again every second. A live one read
    # as a menu, the line in its detail; its layout was not captured, so the line goes under the
    # menu fixture's detail, in the CLI's own words. The reading keeps the line as drawn, and
    # what a settle compares leaves its clock out, in both of the CLI's forms.
    test "a menu's countdown is read in its detail, and still/2 leaves its clock out" do
      line =
        &"  ⚠ Claude Code will automatically block this request in #{&1}, to avoid holding up an unattended session"

      detail = "  Auto mode works better when it knows your environment. Takes about a minute."

      read = fn clock ->
        {:ok, screen} =
          Screen.read(edit("menu.txt", detail, detail <> "\n" <> line.(clock)), @release)

        screen
      end

      at_156 = read.("1:56")
      assert List.last(at_156.detail) == String.trim(line.("1:56"))
      assert at_156 != read.("1:26")

      for clock <- ["1:26", "0:05", "about 2 minutes", "about 30 seconds"],
          do: assert(Screen.still(at_156, @release) == Screen.still(read.(clock), @release))

      other = %{at_156 | detail: ["Another command" | at_156.detail]}
      assert Screen.still(other, @release) != Screen.still(at_156, @release)

      assert Screen.still(%{state: :idle, box: :empty}, @release) ==
               {:ok, %{state: :idle, box: :empty}}

      assert Screen.still(at_156, "0.0.1") == {:refused, {:unknown_release, "0.0.1"}}
    end

    test "a dialog with an unknown footer is unrecognized" do
      screen = edit("trust-dialog.ansi", "Enter", "Space")
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "a dialog with no option selected is unrecognized" do
      screen = edit("permission-dialog.txt", " ❯ 1. Yes", "   1. Yes")
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "a dialog whose options are out of order is unrecognized" do
      screen = edit("permission-dialog.txt", "   2. Yes, and always", "   5. Yes, and always")
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "a line above the options that may be a wrapped option is unrecognized" do
      screen =
        edit("permission-dialog.txt", "   4. No", "        an option's second line\n   4. No")

      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    # F-679's capture: an option wider than the dialog goes on at its label's column.
    test "a line at an option's label column is that option's wrap" do
      screen = edit("permission-dialog.txt", "   4. No", "      second line\n   4. No")
      wrapped = List.update_at(@permission, 2, &(&1 <> " second line"))

      assert Screen.read(screen, @release) ==
               {:ok, %{state: :dialog, kind: :permission, options: wrapped, selected: "Yes"}}
    end

    test "text that starts like the placeholder is text" do
      screen = edit("idle-empty.txt", ~s(Try "how does <filepath> work?"), "Try the build again")

      assert Screen.read(screen, @release) ==
               {:ok, %{state: :idle, box: {:text, "Try the build again"}}}
    end

    test "the prompt mark alone is an empty box" do
      screen = edit("turn-ended.txt", "❯ \n", "❯\n")
      assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: :empty}}
    end

    test "a typed prompt mark is text" do
      screen = edit("turn-ended.txt", "❯ \n", "❯ ❯\n")
      assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: {:text, "❯"}}}
    end

    test "a box of two lines is read line by line while no turn runs" do
      screen = edit("text-typed.txt", "capture script\n", "capture script\n  and more\n")

      assert Screen.read(screen, @release) ==
               {:ok,
                %{state: :idle, box: {:lines, ["hello from the capture script", "and more"]}}}
    end

    test "a blank line inside a box of many lines is an empty line of its text" do
      screen = edit("box-newline.txt", "  second line\n", "\n  second line\n")

      assert Screen.read(screen, @release) ==
               {:ok, %{state: :idle, box: {:lines, ["first line", "", "second line"]}}}
    end

    test "a further line of the box not at the release's indent is unrecognized" do
      screen = edit("box-newline.txt", "  second line\n", " second line\n")
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "a done line above a running footer is a running turn" do
      screen =
        edit(
          "turn-ended.txt",
          "⏸ manual mode on · ? for shortcuts",
          "⏸ manual mode on · esc to interrupt"
        )

      assert screen =~ "· done"
      assert Screen.read(screen, @release) == {:ok, %{state: :running}}
    end

    # While its Stop hooks run, a turn's footer does not say it runs; its spinner does (F-555).
    test "a spinner line with no running footer is a running turn, and its done line is not" do
      screen = edit("turn-running.ansi", " · esc to interrupt", "")
      assert screen =~ "Ionizing"
      assert Screen.read(screen, @release) == {:ok, %{state: :running}}

      hooks = edit("turn-running.txt", " · esc to interrupt", "")
      hooks = String.replace(hooks, "✳ Ionizing…", "✢ Roosting… (running Stop hooks… 1/2 · 0s)")
      assert Screen.read(hooks, @release) == {:ok, %{state: :running}}

      done =
        edit(
          "usage-limit-stop-hooks.txt",
          "✢ Roosting… (running Stop hooks… 1/2 · 0s)",
          "✻ Roosted for 3s · done 12:31 AM"
        )

      assert Screen.read(done, @release) == {:ok, %{state: :idle, box: :empty}}
    end

    test "a line of the agent's own that ends in … is no spinner" do
      for line <- ["● Looking into it…", "❯ go on…", "Roosting…"] do
        screen =
          edit("usage-limit-stop-hooks.txt", "✢ Roosting… (running Stop hooks… 1/2 · 0s)", line)

        assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: :empty}}, line
      end
    end

    test "an error after the last retry ends the turn with the error's text" do
      # Another status's line, as the CLI tier shows it, and a line that wraps.
      for {drawn, text} <- [
            {"● API Error: 529 Overloaded.", "API Error: 529 Overloaded."},
            {"⏺ API Error: 529 Overloaded. This is a server-side issue,\n  usually temporary.",
             "API Error: 529 Overloaded. This is a server-side issue, usually temporary."}
          ] do
        screen = replace_error(fixture("api-error-500.txt"), drawn)
        assert {:ok, %{state: :idle, box: :empty, error: ^text}} = Screen.read(screen, @release)

        # With no done line under it, the error is still the turn's last message.
        bare = String.replace(screen, "✻ Worked for 2s · done 12:31 AM\n", "")
        assert {:ok, %{state: :idle, box: :empty, error: ^text}} = Screen.read(bare, @release)

        # The effort hint drawn under it is no part of its text.
        hint = String.duplicate(" ", 100) <> "◐ medium · /effort\n─"
        hinted = String.replace(bare, "\n─", "\n" <> hint, global: false)
        assert hinted =~ "/effort"
        assert {:ok, %{state: :idle, box: :empty, error: ^text}} = Screen.read(hinted, @release)
      end

      # Text typed into the box after the error keeps the error.
      typed = edit("api-error-500.txt", "❯ \n", "❯ try again\n")
      assert {:ok, %{box: {:text, "try again"}, error: @error_500}} = Screen.read(typed, @release)
    end

    test "the timeout's error is the result line under the prompt, wrapped or not" do
      timeout = "Request timed out (API_TIMEOUT_MS=4000ms, try increasing it)"
      line = "  ⎿  " <> timeout

      wrapped =
        edit(
          "api-error-timeout.txt",
          line,
          "  ⎿  Request timed out (API_TIMEOUT_MS=4000ms,\n     try increasing it)"
        )

      assert {:ok, %{error: ^timeout}} = Screen.read(wrapped, @release)

      # Another result under the prompt, or the error under a reply's tool call, is no error.
      other = edit("api-error-timeout.txt", line, "  ⎿  Interrupted by user")
      assert Screen.read(other, @release) == {:ok, %{state: :idle, box: :empty}}

      echo = "❯ From operator (message): go stall [delivery e1942324-3609-4fc1-a2b2-7ed2c2c7331e]"
      tool = edit("api-error-timeout.txt", echo, "● Bash(curl it)")
      assert Screen.read(tool, @release) == {:ok, %{state: :idle, box: :empty}}
    end

    test "an error that is not the last message, or a reply naming one, is no error" do
      later =
        edit(
          "api-error-500.txt",
          "✻ Worked for 2s · done 12:31 AM",
          "✻ Worked for 2s · done 12:31 AM\n\n❯ go on\n\n● Done.\n\n✻ Worked for 1s · done 12:32 AM"
        )

      assert Screen.read(later, @release) == {:ok, %{state: :idle, box: :empty}}

      quoted =
        replace_error(fixture("api-error-500.txt"), "● The log shows API Error: 500 twice.")

      assert Screen.read(quoted, @release) == {:ok, %{state: :idle, box: :empty}}
    end

    # F-563: either line as a reply or as a result line, with no done line under it or with
    # one; text a person typed into the box over it reads as typed.
    test "a logged-out line is the turn's last message, as a reply or a result" do
      expired = "● Login expired · Please run /login"
      as_result = "● Stop hook feedback\n  ⎿  Login expired · Please run /login"

      assert {:ok, %{reason: :expired}} =
               Screen.read(edit("login-expired.txt", expired, as_result), @release)

      no_done = edit("login-expired.txt", "✻ Baked for 0s · done 12:29 AM\n", "")
      assert {:ok, %{state: :logged_out, reason: :expired}} = Screen.read(no_done, @release)

      as_reply = edit("login-expired.txt", "● Login expired", "● Not logged in")
      assert {:ok, %{reason: :logged_out}} = Screen.read(as_reply, @release)

      typed = edit("not-logged-in.txt", "❯ \n", "❯ /login\n")
      assert Screen.read(typed, @release) == {:ok, %{state: :idle, box: {:text, "/login"}}}
    end

    test "a logged-out line that is not the last message, or not whole, is none" do
      later =
        edit(
          "login-expired.txt",
          "✻ Baked for 0s · done 12:29 AM",
          "✻ Baked for 0s · done 12:29 AM\n\n❯ /login\n\n  ⎿  Login successful\n"
        )

      # The pane login's success line is the last block, so the screen reads it (F-857).
      assert Screen.read(later, @release) == {:ok, %{state: :idle, box: :empty, login: :success}}

      for line <- ["● Run /login: Login expired · Please run /login", "● Login expired"] do
        quoted = edit("login-expired.txt", "● Login expired · Please run /login", line)
        assert Screen.read(quoted, @release) == {:ok, %{state: :idle, box: :empty}}, line
      end
    end

    # F-857: helpers' notices (`docs/cli-screens.md` S-35's text) drawn under the turn's last
    # line hide nothing; a line under a later prompt's echo or a later reply is an older turn's.
    test "a logged-out line is read past helpers' notices, and only this turn's" do
      done = "✻ Baked for 0s · done 12:29 AM\n"
      agent = "● Agent(fix tests)\n  ⎿  Backgrounded agent (↓ to manage · ctrl+o to expand)\n"
      waiting = "✻ Waiting for 2 background agents to finish\n"

      for under <- [waiting, agent, agent <> "\n" <> waiting, waiting <> "\n" <> agent] do
        screen = edit("login-expired.txt", done, done <> "\n" <> under)
        assert {:ok, %{state: :logged_out, reason: :expired}} = Screen.read(screen, @release)

        no_done = edit("login-expired.txt", done, under)
        assert {:ok, %{state: :logged_out, reason: :expired}} = Screen.read(no_done, @release)
      end

      for later <- [
            "❯ go on\n\n" <> agent,
            "● Working on it.\n\n" <> agent,
            agent <> "\n● Working on it.\n\n" <> waiting,
            "● Agent(fix tests)\n  ⎿  Done (3 tool uses)\n"
          ] do
        screen = edit("login-expired.txt", done, done <> "\n" <> later)
        assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: :empty}}, later
      end

      for line <- [
            "Login reached its time limit · Please run /login",
            "OAuth token revoked · Please run /login"
          ] do
        screen = edit("login-expired.txt", "Login expired · Please run /login", line)
        assert {:ok, %{state: :logged_out, reason: :expired}} = Screen.read(screen, @release)
      end
    end

    test "the imports dialog lists each external path, and needs one" do
      two =
        edit("imports-dialog.txt", "    /work/outside.md\n", "    /work/a.md\n    /work/b.md\n")

      assert {:ok, %{kind: :imports, paths: ["/work/a.md", "/work/b.md"]}} =
               Screen.read(two, @release)

      none = edit("imports-dialog.txt", "    /work/outside.md\n", "")
      assert Screen.read(none, @release) == {:unknown, {:unrecognized, @release}}

      flush = edit("imports-dialog.txt", "    /work/outside.md", "  /work/outside.md")
      assert Screen.read(flush, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "of several paths, only one drawn with an ellipsis is shortened" do
      both =
        edit("imports-long-path.txt", "    /work/shared", "    /work/short.md\n    /work/shared")

      assert {:ok, %{paths: ["/work/short.md", @long], shortened: [@long]}} =
               Screen.read(both, @release)
    end

    test "a dialog's options at another dialog's indent are unrecognized" do
      screen =
        edit(
          "imports-dialog.txt",
          "Allow external CLAUDE.md file imports?",
          "Accessing workspace:"
        )

      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "the wait's notice makes no empty box an ended turn, and its time is read" do
      screen = edit("usage-limit-wait.txt", "at 7:57am · Esc", "at Nov 22 at 11:58pm · Esc")

      assert Screen.read(screen, @release) ==
               {:ok, %{state: :usage_limit_wait, at: "Nov 22 at 11:58pm"}}

      gone =
        edit(
          "usage-limit-wait.txt",
          "    Continuing automatically at 7:57am · Esc to cancel\n",
          ""
        )

      assert Screen.read(gone, @release) == {:ok, %{state: :idle, box: :empty}}
    end

    test "past its reset the wait names no time, and is still no ended turn" do
      screen =
        edit(
          "usage-limit-wait.txt",
          "Continuing automatically at 7:57am · Esc to cancel",
          "Continuing shortly · Esc to cancel · /usage-credits to keep going"
        )

      assert Screen.read(screen, @release) == {:ok, %{state: :usage_limit_wait, at: nil}}
    end

    # The spinner's lines as F-884 recorded them on both releases, its marks and its tokens too.
    test "a compaction is a turn that runs, with its clock" do
      for release <- [@release, "2.1.354"],
          {drawn, elapsed} <- [
            {"✢ Compacting conversation… (0s)", 0},
            {"* Compacting conversation… (0s · ↓ 2 tokens)", 0},
            {"✽ Compacting conversation… (1m 5s)", 65},
            {"✻ Compacting conversation…", nil}
          ] do
        screen = edit("turn-running.txt", "✳ Ionizing…", drawn)

        assert Screen.read(screen, release) ==
                 {:ok, %{state: :running, compacting: %{elapsed_s: elapsed}}},
               "#{release} #{drawn}"
      end

      # Its hooks' spinner, and the words in a reply, are not one.
      for other <- ["✢ Running PreCompact hooks… (0s)", "● Compacting conversation… (0s)"] do
        screen = edit("turn-running.txt", "✳ Ionizing…", other)
        assert Screen.read(screen, @release) == {:ok, %{state: :running}}, other
      end
    end

    test "a request tried again is a turn that runs, only while its line is above the box" do
      retry = "✻ Request timed out. · Retrying in 2s · attempt 2/2"
      other = "✻ API Error: 529 Overloaded. · Retrying in 8s · attempt 3/10"

      assert Screen.read(edit("api-retrying.txt", retry, other), @release) ==
               {:ok, %{state: :running, retrying: true}}

      # A 529's later tries, as F-555 sampled them on the CLI tier with four retries.
      later = "✻ 529 Overloaded · Retrying in 2s · attempt 3/4"

      assert Screen.read(edit("api-retrying.txt", retry, later), @release) ==
               {:ok, %{state: :running, retrying: true}}

      # A compaction's retry, as F-884 recorded it.
      compaction = "✻ API error · Retrying in 1s · attempt 1/3"

      assert Screen.read(edit("api-retrying.txt", retry, compaction), @release) ==
               {:ok, %{state: :running, retrying: true}}

      # The turn ended: its `done` line is under the retry line, the last above the box.
      ended = edit("api-retrying.txt", retry, retry <> "\n✻ Worked for 9s · done 12:31 AM")
      assert Screen.read(ended, @release) == {:ok, %{state: :idle, box: :empty}}
    end

    test "the menu's rule holds the warning in either capture, and a rule of ─ stays bare" do
      for file <- ["usage-limit-menu-warning.txt", "usage-limit-menu-warning.ansi"] do
        assert {:ok, %{kind: :usage_limit_menu, options: [_, _, "Switch to usage credits"]}} =
                 Screen.read(fixture(file), @release)
      end

      # The trust dialog under a `─` line with text after it: no rule of its own, so no dialog.
      rule = String.duplicate("─", 120)
      screen = edit("trust-dialog.txt", rule, rule <> " a notice")
      refute match?({:ok, %{kind: :trust}}, Screen.read(screen, @release))
    end

    test "the menu's third option is read by its label, whatever it is" do
      screen = edit("usage-limit-menu.ansi", "Upgrade your plan", "Use usage credits")

      assert {:ok, %{kind: :usage_limit_menu, options: [_, _, "Use usage credits"]}} =
               Screen.read(screen, @release)
    end

    test "the usage limit menu's options under a rule of ─ are a menu no rule names" do
      screen =
        edit("usage-limit-menu.txt", String.duplicate("▔", 120), String.duplicate("─", 120))

      assert {:ok, %{kind: :menu, title: "What do you want to do?", options: @menu}} =
               Screen.read(screen, @release)
    end

    test "a menu with blank lines around its parts reads the same" do
      screen =
        "menu.ansi"
        |> edit("  Auto mode works", "\n  Auto mode works")
        |> String.replace("    3. Don't show again\n", "    3. Don't show again\n\n")
        |> String.replace("Esc to cancel\n", "Esc to cancel\n\n")

      assert Screen.read(screen, @release) == {:ok, Map.put(@teach, :selected, "Yes")}
    end

    test "a numbered list with no menu footer is the agent's output, not a menu" do
      screen = edit("menu.txt", "  Enter to confirm · Esc to cancel\n", "")
      assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: {:text, @suggested}}}

      assert {:ok, %{state: :idle, box: :empty}} =
               Screen.read(fixture("suggestion.ansi"), @release)
    end

    test "a menu needs two numbered options in a row, from 1, one marked, one indent" do
      for {from, to} <- [
            {"    2. Not now\n    3. Don't show again\n", ""},
            {"    3. Don't show again", "    4. Don't show again"},
            {"    2. Not now", "      an option's second line\n    2. Not now"},
            {"  ❯ 1. Yes", "    1. Yes"},
            {"    2. Not now", "  ❯ 2. Not now"},
            {"    3. Don't show again", "     3. Don't show again"},
            {"    3. Don't show again\n", "    3. Don't show again\n  More words\n"}
          ] do
        screen = edit("menu.txt", from, to)

        assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}},
               "#{inspect(from)} -> #{inspect(to)}"
      end
    end

    test "a menu the agent's output prints, rules and all, above the box is not a menu" do
      printed = "menu.txt" |> fixture() |> String.split("\n") |> Enum.take(8) |> Enum.join("\n")
      screen = printed <> "\n  and the agent goes on\n" <> fixture("idle-empty.txt")
      assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: :empty}}
    end

    test "a menu footer with more under it than the box is not a menu's" do
      screen =
        edit(
          "menu.txt",
          "  Enter to confirm · Esc to cancel\n",
          "  Enter to confirm · Esc to cancel\n  and more\n"
        )

      assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: {:text, @suggested}}}
    end

    test "Claude Code's own question with the marker on the option left out still reads" do
      screen =
        "ask-question.txt"
        |> edit("❯ 1. Yes", "  1. Yes")
        |> String.replace("  3. Type something.", "❯ 3. Type something.")

      assert Screen.read(screen, @release) ==
               {:ok, %{@ask | selected: "Type something."}}
    end

    test "Claude Code's own question reads only in its own shape" do
      for {from, to} <- [
            # A form of several questions, one tab at a time.
            {" ☐ Go on", " ☐ Go on  ☐ Scope  ✔ Submit"},
            # A question that takes more than one answer.
            {"❯ 1. Yes", "❯ 1. [ ] Yes"},
            {"  2. No", "  5. No"},
            {"     Stop here and wait.", " Stop here and wait."},
            {"Go on, yes or no?\n", ""},
            {"  4. Chat about this\n", ""}
          ] do
        screen = edit("ask-question.txt", from, to)

        assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}},
               "#{inspect(from)} -> #{inspect(to)}"
      end
    end

    test "a dim run only on the box's line is dropped, up to its reset" do
      dim = "\e[39m❯ \e[2myes, run the end-to-end rerun\e[0m"
      typed = "\e[39m❯ ye\e[2ms, run the end-to-end rerun\e[22m"
      truecolor = "\e[39m❯ \e[38;2;1;2;3mhello\e[0m"

      for {line, box} <- [{dim, :empty}, {typed, {:text, "ye"}}, {truecolor, {:text, "hello"}}] do
        screen = edit("suggestion.ansi", dim, line)
        assert Screen.read(screen, @release) == {:ok, %{state: :idle, box: box}}
      end

      assert Screen.read(fixture("exited.ansi"), @release) == {:ok, %{state: :exited}}
    end

    test "a resume line with more under it is not an exit" do
      screen = fixture("exited.txt") <> "$ \n"
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end
  end

  test "a release with no reading is refused" do
    for release <- ["0.0.1", "2.1.999", "latest", "2.1", "../2.1.322", nil] do
      assert Screen.read(fixture("idle-empty.txt"), release) ==
               {:refused, {:unknown_release, release}}
    end
  end

  # F-233: a typed command's result line is read only under its own echo, the last prompt above
  # an empty box; nothing is read off another screen.
  describe "result/3" do
    @reloaded "  ⎿  Reloaded: 1 plugin · 0 skills"

    test "reads the result under the last echo, and none under another prompt" do
      above = ["❯ /reload-plugins", @reloaded]

      assert {:ok, %{result: "Reloaded: 1 plugin · 0 skills", above: ^above}} =
               Screen.result(boxed(above), @release, "/reload-plugins")

      later = above ++ ["", "❯ say hi", "  ⎿  hi"]

      assert {:ok, %{result: nil}} = Screen.result(boxed(later), @release, "/reload-plugins")

      echo = ["❯ /reload-plugins", "", "  ⎿  Reloaded"]
      assert {:ok, %{result: nil}} = Screen.result(boxed(echo), @release, "/reload-plugins")
    end

    test "refuses a screen that is not idle with an empty box" do
      assert {:refused, {:screen, %{state: :running}}} =
               Screen.result(fixture("turn-running.txt"), @release, "/reload-plugins")

      assert {:refused, {:screen, %{state: :idle, box: {:text, _}}}} =
               Screen.result(fixture("text-typed.txt"), @release, "/reload-plugins")

      assert {:refused, {:unknown_release, "0.0.1"}} =
               Screen.result(fixture("idle-empty.txt"), "0.0.1", "/reload-plugins")
    end
  end

  # A Bash permission dialog beside a side panel (F-679's capture, its paths and names
  # replaced): the panel is cut off, the command and its symlink note are the detail, and
  # option 2 is read with its second line.
  describe "beside a side panel" do
    @always "Yes, and always allow access to /home/user/work/projects/sample_suite/agents/" <>
              "worktrees/alpha/alpha-alpha x-100-shared-node-modules-copy/apps/demo_alpha/test/" <>
              "browser/node_modules from this project"
    @side_panel %{
      state: :dialog,
      kind: :menu,
      title: "Bash command",
      detail: [
        "Run shell command",
        "rm test_placeholder 2>/dev/null; rm apps/demo_alpha/test/browser/node_modules; " <>
          "git status --short; sed -i",
        "'s/^## What was built/- The demo app'\"'\"'s marks section, the long-label row, " <>
          "at 1440 px, on main and on",
        "this branch: screenshot desktop\\n\\n&/' docs/build-notes/X-101.md; sed -n 6,13p " <>
          "docs/build-notes/X-101.md",
        "/home/user/work/projects/sample_suite/agents/worktrees/alpha/alpha-alpha-x-101-" <>
          "demo-alpha-red-tests/apps/d",
        "emo_alpha/test/browser/node_modules resolves through a symlink to " <>
          "/home/user/work/projects/sample_suite/ag",
        "ents/worktrees/alpha/alpha-alpha-x-100-shared-node-modules-copy/apps/demo_alpha/" <>
          "test/browser/node_modules,",
        "which is outside the allowed working directories",
        "Do you want to proceed?"
      ],
      options: ["Yes", @always, "No"],
      selected: "Yes"
    }

    defp side_panel, do: fixture("permission-side-panel.txt")

    # Each line of the fixture with `fun` applied to the line at `index`.
    defp panel_line(index, fun) do
      side_panel() |> String.split("\n") |> List.update_at(index, fun) |> Enum.join("\n")
    end

    test "permission-side-panel.txt reads as the Bash dialog, its symlink note in the detail" do
      assert Screen.read(side_panel(), @release) == {:ok, @side_panel}
    end

    test "the main column reads the same with no panel drawn" do
      cut =
        side_panel()
        |> String.split("\n")
        |> Enum.map_join("\n", &(&1 |> String.slice(0, 110) |> String.trim_trailing()))

      assert Screen.read(cut, @release) == {:ok, @side_panel}
    end

    # 1 allows once, 2 always allows (a directory access rule here), 3 denies.
    test "each option's keys from the selected one, the wrapped one second" do
      {:ok, screen} = Screen.read(side_panel(), @release)

      assert for(label <- ["Yes", @always, "No"], do: Screen.option_keys(screen, label)) ==
               [{:ok, []}, {:ok, ["Down"]}, {:ok, ["Down", "Down"]}]
    end

    test "the panel's own text is never read" do
      screen =
        String.replace(side_panel(), "No changes this session", "❯ 1. Yes · Esc to cancel")

      assert Screen.read(screen, @release) == {:ok, @side_panel}
    end

    test "an edge out of its column on one line is unrecognized" do
      screen = panel_line(40, &String.replace(&1, "directories  ", "directories ", global: false))
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "a close mark with no source picker under it is unrecognized" do
      screen = String.replace(side_panel(), "source: Current ▾", "Current")
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "an option's second line at another column is unrecognized" do
      # Two columns further in, the panel's edge kept in its column.
      screen =
        panel_line(
          45,
          &(&1
            |> String.replace_prefix("      ", "        ")
            |> String.replace("project  ", "project"))
        )

      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end
  end

  # An idle main session beside a side panel (F-682's capture, its session names replaced): the
  # box's rules, its line and the footer are drawn at the full width under the panel.
  describe "idle beside a side panel" do
    defp idle_panel(index, fun) do
      "idle-side-panel.txt"
      |> fixture()
      |> String.split("\n")
      |> List.update_at(index, fun)
      |> Enum.join("\n")
    end

    test "idle-side-panel.txt and .ansi read as idle with an empty box" do
      for file <- ["idle-side-panel.txt", "idle-side-panel.ansi"] do
        assert Screen.read(fixture(file), @release) == {:ok, %{state: :idle, box: :empty}}, file
      end
    end

    test "text typed in the full-width box reads as the box's text" do
      screen = idle_panel(46, &(&1 <> "send the report"))

      assert Screen.read(screen, @release) ==
               {:ok, %{state: :idle, box: {:text, "send the report"}}}
    end

    test "a line above the box that breaks the edge is unrecognized" do
      screen = idle_panel(6, &String.replace(&1, "│", " "))
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "full-width rows that do not start with the box's upper rule are unrecognized" do
      screen = idle_panel(45, &String.replace(&1, "─ alpha", "x alpha"))
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "full-width rows with no lower rule are unrecognized" do
      screen = idle_panel(47, fn _ -> "" end)
      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end

    test "a box whose rules end at the edge, and no edge on them, is unrecognized" do
      short = String.duplicate("─", 110)

      screen =
        idle_panel(45, fn _ -> short end)
        |> String.split("\n")
        |> List.update_at(47, fn _ -> short end)
        |> Enum.join("\n")

      assert Screen.read(screen, @release) == {:unknown, {:unrecognized, @release}}
    end
  end

  describe "option_keys/2" do
    test "moves from the trust dialog's selected option to each one" do
      {:ok, screen} = Screen.read(fixture("trust-dialog.txt"), @release)
      assert Screen.option_keys(screen, "No, exit") == {:ok, []}
      assert Screen.option_keys(screen, "Yes, I trust this folder") == {:ok, ["Down"]}
    end

    test "moves from the permission dialog's selected option to each one" do
      {:ok, screen} = Screen.read(fixture("permission-dialog.ansi"), @release)

      keys = for label <- @permission, do: Screen.option_keys(screen, label)

      assert keys == [
               {:ok, []},
               {:ok, ["Down"]},
               {:ok, ["Down", "Down"]},
               {:ok, ["Down", "Down", "Down"]}
             ]
    end

    test "moves up from a selection below" do
      screen =
        "permission-dialog.txt"
        |> edit(" ❯ 1. Yes", "   1. Yes")
        |> String.replace("   4. No", " ❯ 4. No")

      {:ok, %{selected: "No"} = screen} = Screen.read(screen, @release)
      assert Screen.option_keys(screen, "Yes") == {:ok, ["Up", "Up", "Up"]}
    end

    test "moves from the imports dialog's selected option to each one" do
      {:ok, screen} = Screen.read(fixture("imports-dialog.ansi"), @release)
      assert Screen.option_keys(screen, "No, disable external imports") == {:ok, []}
      assert Screen.option_keys(screen, "Yes, allow external imports") == {:ok, ["Down"]}
    end

    test "moves from the usage limit menu's selected option to its stop" do
      {:ok, screen} = Screen.read(fixture("usage-limit-menu.ansi"), @release)
      assert Screen.option_keys(screen, "Stop and wait for limit to reset") == {:ok, []}
      assert Screen.option_keys(screen, "Upgrade your plan") == {:ok, ["Down", "Down"]}
    end

    test "moves from a menu's marker to each option" do
      {:ok, screen} = Screen.read(fixture("menu-down.ansi"), @release)
      assert Screen.option_keys(screen, "Yes") == {:ok, ["Up"]}
      assert Screen.option_keys(screen, "Don't show again") == {:ok, ["Down"]}
    end

    test "counts the option Claude Code's own question leaves out, and refuses it" do
      {:ok, screen} = Screen.read(fixture("ask-question.ansi"), @release)
      assert Screen.option_keys(screen, "No") == {:ok, ["Down"]}
      assert Screen.option_keys(screen, "Chat about this") == {:ok, ["Down", "Down", "Down"]}

      assert Screen.option_keys(screen, "Type something.") ==
               {:refused, {:no_option, "Type something."}}

      assert Screen.option_keys(%{screen | selected: "Chat about this"}, "Yes") ==
               {:ok, ["Up", "Up", "Up"]}
    end

    test "refuses a label the dialog does not show, and a screen with no dialog" do
      {:ok, dialog} = Screen.read(fixture("trust-dialog.txt"), @release)
      {:ok, idle} = Screen.read(fixture("idle-empty.txt"), @release)
      assert Screen.option_keys(dialog, "Yes") == {:refused, {:no_option, "Yes"}}
      assert Screen.option_keys(idle, "Yes") == {:refused, :no_dialog}
    end
  end

  @rule String.duplicate("─", 20)

  # An idle screen with an empty box under the lines `above`.
  defp boxed(above), do: Enum.join(above ++ [@rule, "❯\u00a0", @rule, ""], "\n")
end
