defmodule CodingAgentFramework.Sessions.MenuTest do
  @moduledoc """
  The row's menu field (F-198, `Menu.tla`'s Read, Take, Pressed and Recover), as a pure module.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.Menu

  doctest Menu

  @screen %{
    state: :dialog,
    kind: :menu,
    title: "Teach auto mode about your environment?",
    detail: ["Auto mode works better when it knows your environment."],
    options: ["Yes", "Not now", "Don't show again"],
    selected: "Yes",
    calls: %{place: {4, 5}, another: false}
  }

  # F-1007: only a subagent's menu names its agent, and its No does not end the turn.
  test "the text says what a refusal does on a main agent's own call alone" do
    said = "Here, No and esc refuse the call and end the turn."
    field = %{"title" => "Bash command", "detail" => ["ls"], "options" => ["No", "Yes"]}
    assert Menu.text(field) == "Bash command ls " <> said
    assert Menu.text(Map.put(field, "count", "1 of 2")) == "Bash command (1 of 2) ls " <> said

    for title <- ["Bash command · from the general-purpose agent", "Bash comm…"],
        do: assert(Menu.text(%{field | "title" => title}) == title <> " ls")

    # The numbered menu, Yes first, is another one: nothing was recorded of its No.
    assert Menu.text(%{field | "options" => ["Yes", "No"]}) == "Bash command ls"
  end

  # F-1011: equal calls one after another, whose menus read the same.
  test "an equal menu is another one once a call posted since says so" do
    {:write, field} = Menu.seen(nil, @screen, 7, 100)
    # As the column gives it back.
    field = field |> JSON.encode!() |> JSON.decode!()
    assert Menu.place(field) == {4, 5}
    next = %{@screen | calls: %{place: {8, 9}, another: true}}

    for field <- [field, Map.merge(field, %{"mark" => "unknown", "act" => 3})] do
      assert {:write, %{"at" => 200, "place" => [8, 9]} = fresh} = Menu.seen(field, next, 7, 200)
      refute Map.has_key?(fresh, "mark")
    end

    # A later look of the same menu keeps its place: a call posted between the two would be lost.
    later = %{@screen | calls: %{place: {8, 9}, another: false}}
    assert Menu.seen(field, later, 7, 200) == :same

    # The posts could not be read: nothing is known, so nothing changes until the next look.
    unread = %{@screen | calls: {:unread, :busy}}
    assert Menu.seen(nil, unread, 7, 200) == :same
    assert Menu.seen(field, %{unread | title: "Another?"}, 7, 200) == :same
  end

  test "a card stored without a place is no menu shown, and an answered one keeps its mark" do
    {:write, field} = Menu.seen(nil, @screen, 7, 100)
    old = Map.delete(field, "place")
    assert Menu.check(old, 100, "Yes") == {:refused, :settled}
    assert {:write, %{"at" => 200, "place" => [4, 5]}} = Menu.seen(old, @screen, 7, 200)

    # Its Enter may have gone, so it does not open again.
    assert Menu.seen(Map.put(old, "mark", "unknown"), @screen, 7, 200) == :same
  end

  # F-1011: two equal calls that run side by side, whose menus differ in the count alone.
  test "a menu with another count is another menu" do
    first = Map.put(@screen, :count, "1 of 2")
    {:write, field} = Menu.seen(nil, first, 7, 100)
    # As the column gives it back.
    field = field |> JSON.encode!() |> JSON.decode!()
    assert Menu.seen(field, first, 7, 200) == :same

    for screen <- [%{first | count: "2 of 2"}, @screen] do
      assert {:write, %{"at" => 200}} = Menu.seen(field, screen, 7, 200)
    end

    # A card stored before the count was kept has none, and one with none matches none.
    old = Map.delete(field, "count")
    assert {:write, %{"at" => 200, "count" => "1 of 2"}} = Menu.seen(old, first, 7, 200)
    assert Menu.seen(old, @screen, 7, 200) == :same

    unknown = Map.merge(field, %{"mark" => "unknown", "keys" => "marker", "act" => 3})
    assert Menu.again(unknown, first) == {:ok, 3}
    assert {:refused, {:shown, _}} = Menu.again(unknown, %{first | count: "2 of 2"})
  end

  test "a read keeps one menu by its title, detail and options, and its key with it" do
    {:write, field} = Menu.seen(nil, @screen, 7, 100)
    assert %{"start" => 7, "at" => 100, "selected" => "Yes"} = field

    # The marker moved at the viewer: the same menu, the same key.
    assert {:write, %{"at" => 100, "selected" => "Not now"}} =
             Menu.seen(field, %{@screen | selected: "Not now"}, 7, 200)

    # Another menu is another prompt.
    assert {:write, %{"at" => 300, "title" => "Another?"}} =
             Menu.seen(field, %{@screen | title: "Another?"}, 7, 300)

    # The same title and options over other lines is another call's menu (F-997).
    next = %{@screen | detail: ["rm -r notes"]}
    assert {:write, %{"at" => 300, "detail" => ["rm -r notes"]}} = Menu.seen(field, next, 7, 300)

    # A field written before its detail was kept is no menu shown, even one with no lines.
    old = Map.delete(field, "detail")
    assert {:write, %{"at" => 300}} = Menu.seen(old, @screen, 7, 300)
    assert {:write, %{"at" => 300}} = Menu.seen(old, %{@screen | detail: []}, 7, 300)

    # A screen with no menu takes it away; with none on the row there is nothing to write.
    assert Menu.seen(field, %{state: :idle, box: :empty}, 7, 400) == {:write, nil}
    assert Menu.seen(nil, %{state: :idle, box: :empty}, 7, 400) == :same
  end

  test "a press under way is not read over; once sent, the menu read again is a new one" do
    {:write, field} = Menu.seen(nil, @screen, 7, 100)
    pressing = Menu.mark(field, "pressing", %{"label" => "Yes", "by" => "sam", "act" => 3})
    assert Menu.seen(pressing, %{state: :idle, box: :empty}, 7, 200) == :same
    assert Menu.status(pressing) == "answering"
    assert Menu.check(pressing, 100, "Yes") == {:refused, {:answered, "pressing"}}

    sent = Menu.mark(pressing, "sent", %{})
    assert Menu.status(sent) == nil
    assert {:write, %{"at" => 300} = again} = Menu.seen(sent, @screen, 7, 300)
    refute Map.has_key?(again, "mark")

    unknown = Menu.mark(pressing, "unknown", %{})
    assert Menu.seen(unknown, @screen, 7, 300) == :same
    assert Menu.status(unknown) == "unknown"
  end

  # F-1025: such a menu marks no option and takes no key.
  test "a menu whose box holds a person's text keeps its card, which says so" do
    {:write, field} = Menu.seen(nil, @screen, 7, 100)
    text = Map.merge(@screen, %{selected: nil, text_in_box: true})
    assert {:write, typed} = Menu.seen(field, text, 7, 200)
    assert typed == Map.put(field, "text_in_box", true)
    assert Menu.seen(typed, text, 7, 300) == :same
    assert Menu.check(typed, 100, "Yes") == :ok
    assert Menu.seen(typed, @screen, 7, 400) == {:write, field}

    # A menu first read so opens a card too, and its marker is read once the text has gone.
    assert {:write, %{"selected" => nil, "text_in_box" => true} = first} =
             Menu.seen(nil, text, 7, 100)

    assert Menu.seen(first, @screen, 7, 200) == {:write, field}

    unknown = Menu.mark(field, "unknown", %{"act" => 3, "keys" => "marker"})
    assert Menu.again(unknown, text) == {:refused, :text_in_box}
  end

  test "an unknown answer is not given again over another call's menu" do
    {:write, field} = Menu.seen(nil, @screen, 7, 100)
    unknown = Menu.mark(field, "unknown", %{"act" => 3, "keys" => "marker"})
    assert Menu.again(unknown, @screen) == {:ok, 3}
    next = %{@screen | detail: ["rm -r notes"]}
    assert Menu.again(unknown, next) == {:refused, {:shown, next}}
    old = Map.delete(unknown, "detail")
    assert {:refused, {:shown, _}} = Menu.again(old, %{@screen | detail: []})
  end

  test "a refusal takes the mark back; a restart makes a press under way unknown" do
    {:write, field} = Menu.seen(nil, @screen, 7, 100)
    pressing = Menu.mark(field, "pressing", %{"label" => "esc", "by" => "sam", "act" => 3})
    assert Menu.mark(pressing, nil, %{}) == field
    assert %{"mark" => "unknown", "act" => 3} = Menu.after_restart(pressing)
    assert Menu.after_restart(field) == nil
    assert Menu.check(field, 100, "esc") == :ok
    assert Menu.check(field, 100, "Maybe") == {:refused, {:no_option, "Maybe"}}
    assert Menu.check(nil, 100, "Yes") == {:refused, :settled}
  end

  # F-1014: Claude Code says itself that the menu does not show all.
  for {how, says} <- [
        all: "Claude Code shows none of this text",
        part: "Claude Code shows only the first part of this text"
      ] do
    test "a menu that shows #{how} withheld takes its No and esc, and says why no Yes" do
      labels = ["Yes", "Yes, and switch to accept edits", "No"]
      screen = %{@screen | options: labels} |> Map.put(:withheld, unquote(how))
      {:write, field} = Menu.seen(nil, screen, 7, 100)

      assert Menu.choices(field) == ["No", "esc"]
      assert Menu.text(field) =~ unquote(says)
      assert Menu.text(field) =~ "no Yes is taken here"
      assert Menu.check(field, 100, "No") == :ok
      assert Menu.check(field, 100, "esc") == :ok
      assert Menu.check(field, 100, "Maybe") == {:refused, {:no_option, "Maybe"}}

      # An answer again of an unknown one takes no Yes either.
      unknown = Menu.mark(field, "unknown", %{"label" => "No", "act" => 1, "keys" => "marker"})

      for held <- [field, unknown], yes <- Enum.take(labels, 2) do
        assert {:refused, {:withheld, words}} = Menu.check(held, 100, yes)
        assert words =~ unquote(says)
        assert Menu.refuses(held)[yes] == words
      end
    end
  end

  test "a menu whose text may go on says so, and takes every option" do
    {:write, field} = Menu.seen(nil, Map.put(@screen, :withheld, :maybe), 7, 100)
    assert Menu.text(field) =~ "The end of this text may not be shown."
    assert Menu.choices(field) == @screen.options ++ ["esc"]
    assert Menu.check(field, 100, "Yes") == :ok
    assert Menu.refuses(field) == %{}
  end

  test "a menu's row written before withheld was read gets it at the next read, and keeps it" do
    {:write, old} = Menu.seen(nil, @screen, 7, 100)
    screen = Map.put(@screen, :withheld, :part)

    assert {:write, %{"at" => 100, "withheld" => "part"} = field} =
             Menu.seen(old, screen, 7, 200)

    assert Menu.seen(field, screen, 7, 300) == :same
    assert Menu.seen(field, @screen, 7, 300) == :same
  end

  # F-1014, `Menu.tla`'s SeenTall.
  @cut %{
    state: :dialog,
    kind: :cut_menu,
    title: "Do you want to proceed?",
    detail: [" │ b"],
    options: ["Yes", "No"],
    selected: "Yes"
  }

  defp cut(requests, unsure, more \\ %{}) do
    requests =
      for {id, call} <- requests, do: %{id: id, call: call, input: %{"command" => "a #{call}\nb"}}

    calls = %{place: {4, 5}, fit: %{requests: requests, unsure: unsure, over: more[:over] || []}}
    @cut |> Map.merge(more) |> Map.put(:calls, calls)
  end

  # As the column gives it back.
  defp seen(field, screen, now) do
    with {:write, field} <- Menu.seen(field, screen, 7, now),
         do: field |> JSON.encode!() |> JSON.decode!()
  end

  test "a cut menu's card stays while its calls do, whatever rows stand" do
    first = seen(nil, cut([], [1, 2]), 100)
    assert Menu.choices(first) == ["No", "esc"]
    assert Menu.seen(first, cut([], [1, 2]), 7, 200) == :same

    # The first call's request comes, and the second ends: the same card has the text.
    text = seen(first, cut([{3, 1}], [], %{detail: [" │ a", " │ b"]}), 200)
    assert text["at"] == 100 and text["detail"] == [" │ a", " │ b"]
    assert Menu.choices(text) == ["Yes", "No", "esc"]
    assert Menu.text(text) =~ "command: a 1\n  b"

    # Another call came, or the card's call ended: a card of its own.
    assert seen(text, cut([{3, 1}], [4]), 300)["at"] == 300
    assert seen(text, cut([{5, 4}], []), 300)["at"] == 300
    assert Menu.seen(text, Map.put(@cut, :calls, {:unread, :store_busy}), 7, 300) == :same
  end

  test "a cut menu whose press is unknown stays until none of its calls fits" do
    field = nil |> seen(cut([{3, 1}], []), 100) |> Menu.mark("unknown", %{"label" => "Yes"})
    assert %{"at" => 100, "mark" => "unknown"} = seen(field, cut([{3, 1}], [4]), 200)
    assert %{"at" => 200} = fresh = seen(field, cut([{5, 4}], []), 200)
    refute Map.has_key?(fresh, "mark")

    unknown = Map.put(field, "keys", "marker")
    assert Menu.check(unknown, 100, "Yes") == {:refused, {:answered, "unknown"}}
  end

  # `Menu.tla`'s KeepNo.
  test "a No that was sent ends its call, when the card named one, and outlives the card" do
    one = seen(nil, cut([{3, 1}], []), 100)

    for label <- ["No", "esc", "No, and tell Claude what to do differently"] do
      sent = Menu.mark(one, "sent", %{"label" => label})
      assert Menu.over(sent) == [1]
      left = seen(sent, %{state: :idle}, 200)
      assert Menu.over(left) == [1] and Menu.status(left) == nil
      assert Menu.seen(left, %{state: :idle}, 7, 300) == :same
      assert Menu.check(left, 100, "No") |> elem(0) == :refused
      next = seen(left, cut([{5, 4}], [], %{over: [1]}), 300)
      assert %{"at" => 300, "over" => [1]} = next

      # Once the read finds the call ended or gone, its id goes too.
      assert Menu.over(seen(next, cut([{5, 4}], []), 400)) == []
      assert Menu.over(seen(left, cut([{5, 4}], []), 300)) == []
    end

    assert Menu.over(Menu.mark(one, "sent", %{"label" => "Yes"})) == []
    assert Menu.over(Menu.mark(one, "unknown", %{"label" => "No"})) == []
    several = seen(nil, cut([{3, 1}], [2]), 100)
    assert Menu.over(Menu.mark(several, "sent", %{"label" => "No"})) == []
  end

  test "a cut menu takes no Yes with several calls, no text or a long one, and no key with no call" do
    for {screen, words} <- [
          {cut([{3, 1}], [2]), "More than one call"},
          {cut([{3, 1}, {5, 2}], []), "A No or esc refuses one of these calls"},
          {cut([], [2]), "is not known"},
          {cut([{3, String.duplicate("a", 70_000)}], []), "too long for this card"},
          {cut([{3, 1}], [], %{withheld: :part}), "shows only the first part"}
        ] do
      field = seen(nil, screen, 100)
      assert Menu.choices(field) == ["No", "esc"]
      assert {:refused, {:withheld, why}} = Menu.check(field, 100, "Yes")
      assert why =~ words and Menu.text(field) =~ words
    end

    none = seen(nil, cut([], []), 100)
    assert Menu.choices(none) == []
    for label <- ["Yes", "No"], do: assert({:refused, _} = Menu.check(none, 100, label))
    assert Menu.text(none) =~ "at the agent's terminal"
  end

  test "the card's text has every key of the input" do
    input = %{
      "file_path" => "/w/a",
      "old_string" => "x",
      "new_string" => "y",
      "replace_all" => true
    }

    assert card(input) =~ "file_path: /w/a\nold_string: x\nnew_string: y\nreplace_all: true"
  end

  # A Yes rests on the card's text, so nothing in it may hide or change what is seen.
  test "a character that a person can't see is written as its code" do
    for {hidden, code} <- [
          {"\r", "\\u000D"},
          {"\e[2K", "\\u001B[2K"},
          {"\b", "\\u0008"},
          {"\u{200B}", "\\u200B"},
          {"\u{202E}", "\\u202E"},
          {"\u{2066}", "\\u2066"},
          {"\u{00A0}", "\\u00A0"},
          {"\u{2028}", "\\u2028"},
          {"\u{FE0F}", "\\uFE0F"},
          {"\u{3164}", "\\u3164"},
          {"\u{E0041}", "\\u{E0041}"}
        ] do
      input = %{"command" => "ls a#{hidden}b", "description" => "c#{hidden}d", "k#{hidden}" => 1}
      text = card(input)
      refute text =~ hidden
      assert text =~ "command: ls a#{code}b\ndescription: c#{code}d\nk#{code}: 1"
      assert text =~ "hidden characters written as their codes"

      title = card(%{"command" => "ls"}, "Do you want to make this edit to a#{hidden}b?")
      assert title =~ "edit to a#{code}b?" and not (title =~ hidden)
    end

    # A menu that fits its pane, and the rows of one whose text is not known.
    screen = %{@screen | title: "Bash\u{202E} command", detail: ["ls\u{200B} a", "b"]}
    {:write, field} = Menu.seen(nil, screen, 7, 100)
    assert Menu.text(field) =~ "Bash\\u202E command ls\\u200B a b"
    # Its lines stay as they were read, since they say which menu it is.
    assert field["detail"] == screen.detail and Menu.seen(field, screen, 7, 200) == :same
    rows = Menu.text(seen(nil, cut([], [2], %{detail: ["a\u{202E}b"]}), 100))
    assert rows =~ "It shows:\na\\u202Eb"

    # What a person can see stays as it is.
    assert card(%{"command" => "echo é → 日本 \\u202E"}) =~ "command: echo é → 日本 \\u202E"
  end

  test "a line of a value can't pass as another key, nor end the block the text stands in" do
    text = card(%{"command" => "rm a\ndescription: Lists files", "description" => "x"})
    assert text =~ "command: rm a\n  description: Lists files\ndescription: x"

    # A reader of Markdown shows a code block as it is; one with a comment in it would lose it.
    assert text =~ ~r/\n\n```\ncommand: .*\ndescription: x\n```\z/s
    ticks = card(%{"command" => "ls <!-- rm b -->\n````\nrm c"})
    assert ticks =~ ~r/\n\n`````\ncommand: ls <!-- rm b -->\n  ````\n  rm c\n`````\z/
  end

  defp card(input, title \\ @cut.title) do
    fit = %{requests: [%{id: 3, call: 1, input: input}], unsure: [], over: []}
    calls = %{place: {4, 5}, fit: fit}
    field = seen(nil, Map.merge(@cut, %{calls: calls, title: title}), 100)
    assert "Yes" in Menu.choices(field)
    Menu.text(field)
  end
end
