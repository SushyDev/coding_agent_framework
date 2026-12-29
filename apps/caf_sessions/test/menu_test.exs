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
end
