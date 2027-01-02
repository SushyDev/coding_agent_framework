defmodule CodingAgentFramework.Screen.V2_1_354Test do
  # Each 2.1.354 fixture reads as the screen it holds (F-749). The fixtures are hand captures
  # of the devenv binary against the scripted server; their manifest names each one's state.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  @fixtures Path.expand("fixtures/2.1.354", __DIR__)
  @manifest @fixtures |> Path.join("manifest.json") |> File.read!() |> JSON.decode!()
  @release @manifest["claude_version"]

  @imports ["No, disable external imports", "Yes, allow external imports"]
  @long "/work/shared-notes-with-a-deliberately-l…e-path-onto-another-line/" <>
          "outside-file-with-a-long-name.md"
  @gateway "This is a server-side issue, usually temporary — try again in a moment. " <>
             "If it persists, check your inference gateway (127.0.0.1:26376)."
  @wrapped [
    Enum.map_join(1..29, " ", &"word#{&1}"),
    Enum.map_join(30..40, " ", &"word#{&1}") <> " wrapend"
  ]

  # F-1025: one Bash call's menu, first with a person's text in the box, then as Enter sent it.
  @typed_menu %{
    state: :dialog,
    kind: :menu,
    title: "Bash command",
    detail: [
      "Touch a file",
      "touch '/dev/shm/caf-1012916/t29378/work/typed-ran'",
      "Do you want to proceed?"
    ],
    options: [
      "Yes",
      "Yes, and always allow access to /dev/shm/caf-1012916/t29378/work from this project",
      "Yes, and switch to auto mode · auto mode handles these prompts for you",
      "No"
    ],
    selected: "Yes"
  }

  @expected %{
    "permission-menu-text-before-enter" =>
      Map.merge(@typed_menu, %{selected: nil, text_in_box: true}),
    # With no name to the session, a menu in the box's place is of the kind its question names.
    "permission-menu-text-after-enter" =>
      @typed_menu |> Map.drop([:title, :detail]) |> Map.put(:kind, :permission),
    "trust-dialog" => %{
      state: :dialog,
      kind: :trust,
      options: ["No, exit", "Yes, I trust this folder"],
      selected: "No, exit"
    },
    "add-dir-dialog" => %{
      state: :dialog,
      kind: :add_dir,
      paths: ["/work/due/agent-a"],
      shortened: [],
      options: ["No, start without it", "Yes, add it"],
      selected: "No, start without it"
    },
    "idle-empty" => %{state: :idle, box: :empty},
    "text-typed" => %{state: :idle, box: {:text, "hello from the capture script"}},
    "turn-running" => %{state: :running},
    "turn-ended" => %{state: :idle, box: :empty},
    "permission-dialog" => %{
      state: :dialog,
      kind: :permission,
      options: [
        "Yes",
        "Yes, and always allow access to /work/repo from this project",
        "Yes, and switch to auto mode · auto mode handles these prompts for you",
        "No"
      ],
      selected: "Yes"
    },
    "turn-ended-after-tool" => %{state: :idle, box: :empty},
    "permission-read-outside" => %{
      state: :dialog,
      kind: :permission,
      options: ["Yes", "Yes, allow reading from /etc during this session", "No"],
      selected: "Yes"
    },
    "ask-question" => %{
      state: :dialog,
      kind: :menu,
      title: "Go on, yes or no?",
      detail: ["Yes: Continue the session.", "No: Stop here and wait."],
      options: ["Yes", "No"],
      selected: "Yes",
      numbers: %{"Yes" => 1, "No" => 2, "Type something else" => 3}
    },
    "exited" => %{state: :exited},
    "interrupted" => %{state: :idle, box: {:text, "go stall now"}},
    "box-short-ctrl-l" => %{state: :idle, box: {:text, "hello from the capture script"}},
    "box-wrapped" => %{state: :idle, box: {:lines, @wrapped}},
    "box-wrapped-ctrl-l" => %{
      state: :idle,
      box: {:lines, List.update_at(@wrapped, 1, &(&1 <> "Q"))}
    },
    "box-newline" => %{state: :idle, box: {:lines, ["first line", "second line"]}},
    "box-newline-ctrl-l" => %{state: :idle, box: {:lines, ["first line", "second lineQ"]}},
    "box-paste-fold" => %{state: :idle, box: {:text, "[Pasted text #1 +11 lines]"}},
    "box-paste-fold-ctrl-l" => %{state: :idle, box: {:text, "[Pasted text #1 +11 lines]Q"}},
    "api-retrying" => %{state: :running, retrying: true},
    "api-retrying-529" => %{state: :running, retrying: true},
    "api-retrying-timeout" => %{state: :running, retrying: true},
    "api-error-500" => %{
      state: :idle,
      box: :empty,
      error: "API Error: 500 Internal server error. " <> @gateway
    },
    "api-error-529" => %{
      state: :idle,
      box: :empty,
      error: "API Error: 529 Overloaded. " <> @gateway
    },
    "api-error-timeout" => %{
      state: :idle,
      box: :empty,
      error:
        "Request timed out. If the API is slow to answer, or a proxy or gateway holds " <>
          "responses, set API_TIMEOUT_MS above 4000."
    },
    "not-logged-in" => %{state: :logged_out, reason: :logged_out},
    "login-expired" => %{state: :logged_out, reason: :expired},
    "login-on-hold" => %{state: :logged_out, reason: :expired},
    # The last block is the line, not a usable box's turn: the login is not fixed (F-563).
    "login-expired-again" => %{state: :logged_out, reason: :expired},
    "usage-limit-five-hour-past" => %{state: :usage_limit_wait, at: nil},
    "model-switch" => %{
      state: :dialog,
      kind: :model_switch,
      options: ["Yes, switch to Haiku 5.5", "No, go back"],
      selected: "Yes, switch to Haiku 5.5"
    },
    "usage-limit-menu" => %{
      state: :dialog,
      kind: :usage_limit_menu,
      options: [
        "Stop and wait for limit to reset",
        "Wait here, then continue automatically at Dec 26, 1:29pm",
        "Switch to usage credits"
      ],
      selected: "Stop and wait for limit to reset"
    },
    "usage-limit-wait" => %{state: :usage_limit_wait, at: "11:17pm"},
    "usage-limit-continuing-shortly" => %{state: :usage_limit_wait, at: nil},
    "usage-limit-went-on" => %{state: :idle, box: :empty},
    "usage-limit-off" => %{state: :idle, box: :empty},
    "theme-picker" => %{
      state: :dialog,
      kind: :theme,
      options: [
        "Auto (match terminal)",
        "Dark mode",
        "Light mode",
        "Dark mode (colorblind-friendly)",
        "Light mode (colorblind-friendly)",
        "Dark mode (ANSI colors only)",
        "Light mode (ANSI colors only)"
      ],
      selected: "Auto (match terminal)"
    },
    "security-notes" => %{
      state: :dialog,
      kind: :security_notes,
      options: ["Press Enter to continue"],
      selected: "Press Enter to continue"
    },
    "imports-dialog" => %{
      state: :dialog,
      kind: :imports,
      options: @imports,
      selected: hd(@imports),
      paths: ["/work/outside.md"],
      shortened: []
    },
    "imports-long-path" => %{
      state: :dialog,
      kind: :imports,
      options: @imports,
      selected: hd(@imports),
      paths: [@long],
      shortened: [@long]
    },
    "main-idle-120" => %{state: :idle, box: :empty},
    "main-idle-400" => %{state: :idle, box: :empty},
    "main-text-400" => %{state: :idle, box: {:text, "a draft typed and not sent"}}
  }

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  test "the manifest names each fixture with escapes and without" do
    fixtures = @manifest["fixtures"]
    assert Enum.count(fixtures, & &1["escapes"]) == Enum.count(fixtures, &(!&1["escapes"]))
    assert @release == "2.1.354"
  end

  for %{"file" => file, "state" => state} <- @manifest["fixtures"] do
    test "#{file} reads as #{state}" do
      assert Map.has_key?(@expected, unquote(state)), "no reading expected for #{unquote(state)}"
      assert Screen.read(fixture(unquote(file)), @release) == {:ok, @expected[unquote(state)]}
    end
  end

  # F-857's recordings (`apps/caf_real/test/cli_pane_login_test.exs`) at 200 columns, out of the
  # manifest. The turn sent again after the login draws its retry line under the success line.
  test "a pane login's success line reads past the retry line, and only while it is last" do
    success = fixture("pane-login-success.ansi")
    assert success =~ "retrying in 1s"
    assert {:ok, %{state: :running, login: :success}} = Screen.read(success, @release)

    next = fixture("pane-login-next-turn.ansi")
    assert {:ok, %{state: :idle, box: :empty} = idle} = Screen.read(next, @release)
    refute Map.has_key?(idle, :login)

    # The turn sent again was refused too ("OAuth token revoked" under "Login successful"):
    # with the next turn cut away, that line is the last result, and it reads lost.
    lines = String.split(next, "\n")
    from = Enum.find_index(lines, &String.contains?(&1, "go plback"))
    to = Enum.find_index(lines, &String.contains?(&1, "Crunched for"))
    again = Enum.join(Enum.take(lines, from) ++ Enum.drop(lines, to + 1), "\n")
    assert again =~ "Login successful"
    assert Screen.read(again, @release) == {:ok, %{state: :logged_out, reason: :expired}}
  end

  test "a recorded lost login with a background agent's notices under it reads lost" do
    screen = fixture("pane-bg-lost.ansi")
    # The count is drawn bold, so the line holds escapes in its middle.
    assert screen =~ "background agent to finish"
    assert Screen.read(screen, @release) == {:ok, %{state: :logged_out, reason: :expired}}
  end

  test "the placeholder drawn dim with the cursor on its first letter is an empty box" do
    screen = fixture("api-error-500.ansi")
    assert screen =~ "\e[7mS\e[0;2mend a message to try again"
    assert {:ok, %{box: :empty}} = Screen.read(screen, @release)
  end

  test "text typed after the cursor cell is the box's text, not a placeholder" do
    # The cursor on a letter the person typed is not dim after it, so the text stays.
    screen =
      String.replace(
        fixture("text-typed.ansi"),
        "hello from the capture script",
        "\e[7mh\e[0mello from the capture script"
      )

    assert {:ok, %{box: {:text, "hello from the capture script"}}} = Screen.read(screen, @release)
  end

  test "2.1.322's question, with its rule inside the dialog, is not read by 2.1.354's reading" do
    old = File.read!(Path.expand("fixtures/2.1.322/ask-question.txt", __DIR__))
    refute match?({:ok, %{kind: :menu}}, Screen.read(old, @release))
  end

  describe "a menu while the box holds a person's text (F-1025)" do
    @said "Send or clear your message to answer · ctrl+s to stash"
    @typed_pane "permission-menu-text-before-enter.txt"

    defp typed(from, to) do
      text = fixture(@typed_pane)
      assert text =~ from
      String.replace(text, from, to)
    end

    # The framework names every session it starts, and the box's upper rule then holds the name.
    test "in a session with a name the menu reads the same with the text and without" do
      named = String.duplicate("─", 180) <> " app-main ─"
      after_enter = fixture("permission-menu-text-after-enter.txt")
      alone = String.trim_trailing(after_enter) <> "\n" <> named <> "\n"
      assert Screen.read(alone, @release) == {:ok, @typed_menu}

      rule = String.duplicate("─", 200)
      over = typed(rule <> "\n❯ and then", named <> "\n❯ and then")
      assert Screen.read(over, @release) == {:ok, @expected["permission-menu-text-before-enter"]}
    end

    test "text of more than one line, and a last line cut by the pane, read as the same menu" do
      for screen <- [
            typed("❯ and then\n", "❯ and then\n  one more\n"),
            typed(@said, "Send or clear your message to answer"),
            typed(@said, "Send or clear your message to answer · ctrl+s…"),
            typed(@said, "Send or clear your mess…")
          ] do
        assert Screen.read(screen, @release) ==
                 {:ok, @expected["permission-menu-text-before-enter"]}
      end
    end

    test "with an empty box the line is the agent's own, and no menu" do
      empty = typed("❯ and then", "❯ ")
      assert {:ok, %{state: :idle, box: :empty}} = Screen.read(empty, @release)
    end

    test "a marked option, or a line that says more, is not taken for that menu" do
      assert {:unknown, _} = Screen.read(typed("   1. Yes\n", " ❯ 1. Yes\n"), @release)

      more = typed(@said, @said <> " · or not")
      assert {:ok, %{state: :idle, box: {:text, "and then"}}} = Screen.read(more, @release)
    end

    test "no option has keys" do
      {:ok, menu} = Screen.read(fixture(@typed_pane), @release)
      assert Screen.option_keys(menu, "Yes") == {:refused, :text_in_box}
    end
  end

  # F-781: the result lines of `/mcp reconnect` as the CLI tier measured them
  # (`cli_mcp_reconnect_test.exs`): `⎿`, a space and a no-break space, then the text.
  describe "reconnect/3" do
    @rule String.duplicate("─", 40)

    defp line(text), do: "  ⎿  " <> text

    defp boxed(above), do: Enum.join(above ++ [@rule, "❯ ", @rule, ""], "\n")

    defp reconnect(server, text) do
      typed = if server == :all, do: "all", else: server

      {:ok, %{result: result}} =
        Screen.reconnect(boxed(["❯ /mcp reconnect #{typed}", line(text)]), @release, server)

      result
    end

    test "each measured line reads as its outcome" do
      assert reconnect("slow", "Reconnected to slow") == {:reconnected, "slow"}
      assert reconnect("spare", "Couldn't reconnect to spare") == {:failed, "spare"}
      assert reconnect("nosuch", ~s|MCP server "nosuch" not found|) == {:no_server, "nosuch"}
      assert reconnect(:all, "No MCP servers need reconnecting") == :none_needed
      assert reconnect(:all, "Reconnected 1 of 1 MCP server") == :reconnected

      assert reconnect(
               :all,
               "Reconnected 1 of 3 MCP servers (2 still not connected · run /mcp to check)"
             ) ==
               {:failed, 1, 3}

      assert reconnect(
               :all,
               "Reconnected 0 of 1 MCP server (1 still not connected · run /mcp to check)"
             ) ==
               {:failed, 0, 1}
    end

    test "a line that names another server, or that the wording does not know, is not a guess" do
      assert reconnect("slow", "Reconnected to late") == {:line, line("Reconnected to late")}
      assert reconnect(:all, "Reconnected to slow") == {:line, line("Reconnected to slow")}

      assert reconnect("slow", "Reconnected 1 of 1 MCP server") ==
               {:line, line("Reconnected 1 of 1 MCP server")}

      assert reconnect(:all, "Reconnected some MCP servers") ==
               {:line, line("Reconnected some MCP servers")}

      # Two plain spaces, as 2.1.322 draws a result line: not 2.1.354's.
      plain = boxed(["❯ /mcp reconnect all", "  ⎿  No MCP servers need reconnecting"])
      assert {:ok, %{result: {:line, _}}} = Screen.reconnect(plain, @release, :all)
    end

    test "only the line under this command's own echo is read" do
      done = ["❯ /mcp reconnect slow", line("Reconnected to slow")]
      later = done ++ ["", "❯ /mcp reconnect all"]
      assert {:ok, %{result: nil, above: ^later}} = Screen.reconnect(boxed(later), @release, :all)
      assert {:ok, %{result: nil}} = Screen.reconnect(boxed(done), @release, "late")
      blank = ["❯ /mcp reconnect all", "", line("No MCP servers need reconnecting")]
      assert {:ok, %{result: nil}} = Screen.reconnect(boxed(blank), @release, :all)
    end

    test "a release with no measured wording, or a screen not idle with an empty box, is refused" do
      capture = boxed(["❯ /mcp reconnect all", line("No MCP servers need reconnecting")])

      assert Screen.reconnect(capture, "2.1.322", :all) ==
               {:refused, {:unknown_command, "/mcp reconnect"}}

      assert {:refused, {:screen, %{state: :running}}} =
               Screen.reconnect(fixture("turn-running.txt"), @release, :all)

      assert Screen.reconnect(capture, "0.0.1", :all) == {:refused, {:unknown_release, "0.0.1"}}
    end
  end

  # The menu's indent is each release's own (F-774): 2.1.322 draws it three columns in.
  test "each release reads only its own limit menu" do
    old = File.read!(Path.expand("fixtures/2.1.322/usage-limit-menu.txt", __DIR__))
    assert {:ok, %{kind: :usage_limit_menu}} = Screen.read(old, "2.1.322")
    refute match?({:ok, %{kind: :usage_limit_menu}}, Screen.read(old, @release))

    refute match?(
             {:ok, %{kind: :usage_limit_menu}},
             Screen.read(fixture("usage-limit-menu.txt"), "2.1.322")
           )
  end

  # F-774's new-5: 2.1.354 draws a space and a no-break space after a result line's mark.
  test "a /reload-plugins result with a no-break space after the mark is read" do
    rule = String.duplicate("─", 20)
    line = "  ⎿ \u00a0Reloaded: 1 plugin"
    capture = "❯ /reload-plugins\n#{line}\n#{rule}\n❯ \n#{rule}\n"

    assert {:ok, %{result: "Reloaded: 1 plugin"}} =
             Screen.result(capture, @release, "/reload-plugins")
  end

  # F-796: the dialog is 2.1.354's alone, and a `/model`'s result is known by the command's
  # first word, with the no-break space 2.1.354 draws after the mark.
  test "the switch dialog and the /model result line" do
    refute match?(
             {:ok, %{kind: :model_switch}},
             Screen.read(fixture("model-switch.txt"), "2.1.322")
           )

    rule = String.duplicate("─", 20)
    line = "  ⎿  Set model to Haiku 5.5 and saved as your default for new sessions"
    capture = "❯ /model haiku\n#{line}\n#{rule}\n❯ \n#{rule}\n"

    assert {:ok, %{result: "Set model to Haiku 5.5" <> _}} =
             Screen.result(capture, @release, "/model haiku")

    assert {:ok, %{result: nil}} = Screen.result(capture, @release, "/model opus")

    assert {:refused, {:unknown_command, "/model haiku"}} =
             Screen.result(capture, "2.1.322", "/model haiku")
  end
end
