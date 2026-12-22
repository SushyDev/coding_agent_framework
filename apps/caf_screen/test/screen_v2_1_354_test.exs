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

  @expected %{
    "trust-dialog" => %{
      state: :dialog,
      kind: :trust,
      options: ["No, exit", "Yes, I trust this folder"],
      selected: "No, exit"
    },
    "add-dir-dialog" => %{
      state: :dialog,
      kind: :add_dir,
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
    "api-retrying" => %{state: :running},
    "api-retrying-529" => %{state: :running},
    "api-retrying-timeout" => %{state: :running},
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
end
