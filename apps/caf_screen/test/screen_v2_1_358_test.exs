defmodule CodingAgentFramework.Screen.V2_1_358Test do
  # Each 2.1.358 fixture reads as the screen it holds. The fixtures are captures of the pinned
  # program against the scripted server; their manifest names each one's state. A state that
  # 2.1.354 was captured in too reads as there, where `screen_v2_1_354_test.exs` states each
  # reading in full. Only what differs from one capture to the next is set aside.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Screen

  @release "2.1.358"
  @before "2.1.354"
  @fixtures Path.expand("fixtures/2.1.358", __DIR__)
  @fixtures_before Path.expand("fixtures/2.1.354", __DIR__)

  @external_resource Path.join(@fixtures, "manifest.json")
  @manifest JSON.decode!(File.read!(Path.join(@fixtures, "manifest.json")))
  @manifest_before JSON.decode!(File.read!(Path.join(@fixtures_before, "manifest.json")))

  @states @manifest["fixtures"] |> Enum.map(& &1["state"]) |> Enum.uniq()
  @states_before @manifest_before["fixtures"] |> Enum.map(& &1["state"]) |> Enum.uniq()
  # 2.1.354's captures of these name another folder, so they have a test of their own.
  @apart ~w(permission-menu-text-before-enter permission-menu-text-after-enter add-dir-dialog)
  @shared Enum.filter(@states, &(&1 in @states_before and &1 not in @apart))

  defp fixture(name, dir \\ @fixtures), do: File.read!(Path.join(dir, name))

  defp read!(name) do
    assert {:ok, screen} = Screen.read(fixture(name), @release)
    screen
  end

  # The scripted server's port, the clock, and where a long path is cut differ from capture to
  # capture.
  defp steady(text) when is_binary(text) do
    text
    |> String.replace(~r/127\.0\.0\.1:\d+/, "127.0.0.1:0")
    |> String.replace(~r/([A-Z][a-z]{2} \d+, (\d{4}, )?)?\d+(:\d\d)?[ap]m/, "<time>")
    |> String.replace(~r/[a-z-]+…/, "…")
  end

  defp steady(list) when is_list(list), do: Enum.map(list, &steady/1)
  defp steady(%{} = map), do: Map.new(map, fn {k, v} -> {steady(k), steady(v)} end)
  defp steady({tag, value}), do: {tag, steady(value)}
  defp steady(other), do: other

  test "the manifest names this release, and each fixture with escapes and without" do
    assert @manifest["claude_version"] == @release
    fixtures = @manifest["fixtures"]
    assert Enum.count(fixtures, & &1["escapes"]) == Enum.count(fixtures, &(!&1["escapes"]))
  end

  for state <- @shared, form <- ["txt", "ansi"] do
    test "#{state}.#{form} reads as 2.1.354's" do
      file = "#{unquote(state)}.#{unquote(form)}"
      assert {:ok, before} = Screen.read(fixture(file, @fixtures_before), @before)
      assert steady(read!(file)) == steady(before)
    end
  end

  # F-1097: the dialog of a directory given by `--add-dir`, with that directory. Its first option
  # ends a start that carries a prompt, and on any other goes on without the directory. A path
  # wider than the pane wraps, and reads whole.
  for {state, no, path} <- [
        {"add-dir-dialog", "No, start without it", "/work/added"},
        {"add-dir-dialog-prompt", "No, exit", "/work/added"},
        {"add-dir-dialog-wrapped", "No, exit",
         "/work/added/long/#{String.duplicate("abcdefghi-", 7)}/#{String.duplicate("klmnopqrs-", 7)}"}
      ],
      ext <- ["txt", "ansi"] do
    test "#{state}.#{ext} names the directory it asks about" do
      assert read!("#{unquote(state)}.#{unquote(ext)}") == %{
               state: :dialog,
               kind: :add_dir,
               paths: [unquote(path)],
               shortened: [],
               options: [unquote(no), "Yes, add it"],
               selected: unquote(no)
             }
    end
  end

  @yes "Yes"
  @always "Yes, and always allow access to /work/repo from this project"
  @auto "Yes, and switch to auto mode · auto mode handles these prompts for you"
  @options [@yes, @always, @auto, "No"]

  # A session with a name draws the box's rule under a menu, and then the menu's title is read too.
  for {form, more} <- [
        plain: %{kind: :permission},
        named: %{
          kind: :menu,
          title: "Bash command",
          detail: ["Touch a file", "touch ran", "Do you want to proceed?"]
        }
      ],
      {selected, at} <- Enum.with_index(@options, 1),
      ext <- ["txt", "ansi"] do
    @more more
    test "the #{form} Bash menu with its marker on option #{at} (#{ext})" do
      menu = Map.merge(%{state: :dialog, options: @options, selected: unquote(selected)}, @more)
      name = "permission-menu-#{unquote(form)}-marker-#{unquote(at)}.#{unquote(ext)}"
      assert read!(name) == menu
    end
  end

  test "tab on Yes turns it into the option that takes a text, and Esc leaves an idle box" do
    amended = "Yes, and tell Claude what to do next"

    assert %{selected: ^amended, options: [^amended | _]} =
             read!("permission-menu-plain-tab.ansi")

    assert read!("permission-menu-refused.ansi") == %{state: :idle, box: :empty}
  end

  test "a menu over a box that holds a person's text has no option marked, and none has keys" do
    assert %{options: @options, selected: nil, text_in_box: true} =
             menu = read!("permission-menu-text-before-enter.ansi")

    assert Screen.option_keys(menu, @yes) == {:refused, :text_in_box}
    assert %{options: @options, selected: @yes} = read!("permission-menu-text-after-enter.ansi")
  end

  test "auto mode's dialog for a check it cannot make, and the menu with no numbers after it" do
    assert %{title: "Auto mode can't check actions in this session"} =
             read!("auto-mode-unchecked-dialog.ansi")

    for {at, selected} <- [{1, "No"}, {2, "Yes"}] do
      assert %{options: ["No", "Yes"], selected: ^selected} =
               read!("permission-menu-unnumbered-main-marker-#{at}.ansi")
    end
  end

  test "the result lines of /model, /reload-plugins and /mcp reconnect all" do
    assert {:ok, %{result: "Set model to Haiku 5.5" <> _}} =
             Screen.result(fixture("model-switched.ansi"), @release, "/model haiku")

    assert {:ok, %{result: "Reloaded" <> _}} =
             Screen.result(fixture("reload-plugins.ansi"), @release, "/reload-plugins")

    assert {:ok, %{result: :none_needed}} =
             Screen.reconnect(fixture("mcp-reconnect-all.ansi"), @release, :all)
  end

  test "a menu taller than its pane is cut, and what stands of it is read" do
    for {what, last, question} <- [
          {"bash", " │ touch line-40-of-a-long-command", "Do you want to proceed?"},
          {"write", "  60 line 60", "Do you want to create long.txt?"}
        ] do
      screen = fixture("permission-cut-#{what}.ansi")
      assert {:unknown, {:unrecognized, @release}} = Screen.read(screen, @release)
      assert {:ok, menu} = Screen.cut_menu(screen, @release)
      assert %{question: ^question, selected: @yes} = menu
      assert List.last(menu.rows) == last
    end
  end

  # F-1091: the menu of an MCP tool that asks before each call. No capture has the hint that reports an
  # unwanted prompt: a live 2.1.358 screen had it, so the tests put it into the captures' last line.
  @amend "tab to amend · "
  @report "ctrl+x r to report unwanted prompt"
  @mcp ~w(wide narrow long narrow-long)

  defp reported(screen, hint \\ @report),
    do: String.replace(screen, @amend, @amend <> hint <> " · ")

  test "an MCP tool's menu reads alike with that hint and without, in each pane and input" do
    for what <- @mcp, ext <- ~w(txt ansi), file = "permission-mcp-#{what}.#{ext}" do
      menu = read!(file)
      assert %{kind: :menu, title: "Tool use", options: [@yes, "No"], selected: @yes} = menu
      assert ["shelf — Read this page Tool: (MCP)", "limit: 3", "slug:" <> _ | _] = menu.detail
      assert List.last(menu.detail) == "Do you want to proceed?"
      refute Map.has_key?(menu, :withheld)
      if what =~ "long", do: assert(Enum.join(menu.detail, " ") =~ ~r{words\s+end\b})
      assert fixture(file) =~ @amend
      assert Screen.read(reported(fixture(file)), @release) == {:ok, menu}
    end
  end

  test "that hint is this release's alone, and no other hint is read in its place" do
    screen = fixture("permission-mcp-wide.txt")
    assert {:ok, _} = Screen.read(reported(screen), @release)
    assert {:unknown, {:unrecognized, @before}} = Screen.read(reported(screen), @before)

    for other <- ["ctrl+x r to allow this prompt", @report <> " now", @report <> " · " <> @report],
        do:
          assert({:unknown, {:unrecognized, _}} = Screen.read(reported(screen, other), @release))
  end

  # F-1091: auto mode's confirm after three blocked calls counts down to a denial, and takes that line
  # away at the first key that moves the marker.
  test "auto mode's confirm reads with its reason, with the reporting hint too" do
    for what <- ["", "-narrow", "-moved"], file = "auto-confirm#{what}.txt" do
      menu = read!(file)
      assert %{kind: :menu, title: "Bash command", options: [@yes, _, "No"]} = menu
      detail = Enum.join(menu.detail, " ")
      assert detail =~ "3 consecutive actions were blocked."
      assert detail =~ "Latest blocked action: Scripted verdict"
      assert detail =~ "automatically block this request in" == (what != "-moved")
      assert Screen.read(reported(fixture(file)), @release) == {:ok, menu}
    end
  end

  test "its clock is no change to a settle, also where a narrow pane starts a line with it" do
    for what <- ["", "-narrow"], file = "auto-confirm#{what}.txt" do
      later = file |> fixture() |> String.replace(~r{\b\d:\d\d, to avoid}, "0:07, to avoid")
      assert {:ok, later} = Screen.read(later, @release)
      assert later != read!(file)
      assert Screen.still(later, @release) == Screen.still(read!(file), @release)
    end
  end

  # F-1094: the first key that moves the marker takes the countdown's sentence away.
  test "the confirm without its countdown is the same dialog, and another call's is not" do
    counted = read!("auto-confirm.txt")
    moved = %{read!("auto-confirm-moved.txt") | selected: @yes}
    assert Screen.same?(counted, moved, @release)
    assert Screen.same?(counted, counted, @release)
    # The sentence never comes back, so a dialog that has it again is another one.
    refute Screen.same?(moved, counted, @release)
    refute Screen.same?(counted, moved, @before)

    for other <- [
          %{moved | detail: List.replace_at(moved.detail, 0, "touch 4")},
          %{moved | options: [@yes, "No"]},
          %{moved | title: "Edit file"}
        ],
        do: refute(Screen.same?(counted, other, @release))
  end

  test "a narrow pane's wrapped countdown is left out whole" do
    narrow = read!("auto-confirm-narrow.txt")
    {note, rest} = Enum.split_with(narrow.detail, &(&1 =~ "automatically block" or &1 =~ "1:54"))
    assert [_, _] = note
    assert Screen.same?(narrow, %{narrow | detail: rest}, @release)
    refute Screen.same?(narrow, %{narrow | detail: rest -- ["touch 3"]}, @release)
    # Half of it gone is a draw caught in the middle, not the dialog.
    refute Screen.same?(narrow, %{narrow | detail: narrow.detail -- [hd(note)]}, @release)
  end

  test "a command that holds the countdown's sentence is not taken for one without it" do
    %{detail: detail} = counted = read!("auto-confirm.txt")
    moved = read!("auto-confirm-moved.txt")
    note = Enum.find(detail, &(&1 =~ "automatically block"))
    within = &%{&1 | detail: List.insert_at(&1.detail, 1, note)}
    refute Screen.same?(%{within.(moved) | selected: @yes}, %{moved | selected: @yes}, @release)
    refute Screen.same?(within.(counted), %{moved | selected: @yes}, @release)
    # A plain menu whose command ends in it.
    plain = %{counted | detail: ["cat a", note, "Do you want to proceed?"]}
    refute Screen.same?(plain, %{plain | detail: ["cat a", "Do you want to proceed?"]}, @release)
  end

  test "only the confirm that still counts down is announced to end" do
    for file <- ~w(auto-confirm.txt auto-confirm-narrow.txt),
        do: assert(Screen.announced?(read!(file), @release))

    for file <- ~w(auto-confirm-moved.txt permission-mcp-wide.txt permission-mcp-narrow.txt),
        do: refute(Screen.announced?(read!(file), @release))

    refute Screen.announced?(read!("auto-confirm.txt"), @before)
    refute Screen.announced?(%{state: :idle}, @release)
  end
end
