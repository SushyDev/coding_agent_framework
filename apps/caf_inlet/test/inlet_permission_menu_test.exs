defmodule CodingAgentFramework.InletPermissionMenuTest.Pane do
  @moduledoc """
  A `Tmux` of one pane, `alpha`, that draws a permission menu from its own state: the marker
  where the keys sent moved it, and the idle screen once an Enter is taken. With `drop` Enters
  to drop, it drops that many, as a program that missed them would. With `next: {key, screens}`
  it draws another menu, its marker on the first option, once `key` was taken, and with `next:
  {key, screens, width}` on a pane of that width. It tells the test each write.

  With `counts: %{screens: screens, lag: n, deaf: ms}` it is auto mode's confirm (F-1094). Its
  countdown goes at the first key that moves the marker: after `n` more captures it draws
  `screens`, and for `ms` from then an Enter only moves the marker one option down.
  """
  @behaviour CodingAgentFramework.Tmux

  defstruct [:state, :test]

  @impl true
  def key(_s), do: {"laptop", "permission-menu"}
  @impl true
  def bound(_s), do: 1_000
  @impl true
  def new_session(_s, _session, _argv, _opts), do: {:refused, :not_here}
  @impl true
  def list_panes(_s), do: {:ok, [%{pane: "%1", session: "alpha", tag: "alpha", start: "0"}]}
  @impl true
  def list_clients(_s), do: {:ok, []}

  @impl true
  def capture(s, _pane, _session) do
    Agent.get_and_update(s.state, fn state ->
      state = drawn(state)

      text =
        if state.answered == nil, do: elem(state.screens, state.marker - 1), else: state.idle

      {{:ok, %{text: text, width: state.width}}, state}
    end)
  end

  defp drawn(%{counts: %{moved: true, lag: 0} = counts} = s),
    do: %{s | screens: counts.screens, counts: %{gone: now(), deaf: counts.deaf}}

  defp drawn(%{counts: %{moved: true, lag: n}} = s) when is_integer(n),
    do: put_in(s.counts.lag, n - 1)

  defp drawn(s), do: s

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def write(s, _pane, _session, {:keys, keys} = input) do
    send(s.test, {:write, input})
    Agent.update(s.state, fn state -> Enum.reduce(keys, state, &next(&1, key(&1, &2))) end)
    {:ok, :sent}
  end

  @impl true
  def kill_pane(_s, _pane, _session), do: {:refused, :not_here}
  @impl true
  def respawn_pane(_s, _pane, _session, _argv), do: {:refused, :not_here}
  @impl true
  def resize_pane(_s, _pane, _session, _size), do: {:refused, :not_here}
  @impl true
  def kill_session(_s, _session), do: {:refused, :not_here}
  @impl true
  def kill_server(_s), do: {:refused, :not_here}

  defp key(key, %{counts: %{screens: _} = counts} = s)
       when key in ["Down", "Up"] and not is_map_key(counts, :moved),
       do: key(key, %{s | counts: Map.put(counts, :moved, true)})

  defp key("Down", s), do: %{s | marker: min(s.marker + 1, tuple_size(s.screens))}
  defp key("Up", s), do: %{s | marker: max(s.marker - 1, 1)}
  defp key("Enter", %{drop: n} = s) when n > 0, do: %{s | drop: n - 1}

  defp key("Enter", %{counts: %{gone: gone, deaf: deaf}} = s) do
    if now() - gone < deaf, do: key("Down", s), else: %{s | answered: s.marker}
  end

  defp key("Enter", s), do: %{s | answered: s.marker}
  defp key("Escape", s), do: %{s | answered: :esc}

  defp next(key, %{next: {key, screens, width}} = s),
    do: next(key, %{s | next: {key, screens}, width: width})

  defp next(key, %{next: {key, screens}} = s),
    do: %{s | screens: screens, marker: 1, answered: nil, next: nil}

  defp next(_key, s), do: s
end

defmodule CodingAgentFramework.InletPermissionMenuTest do
  @moduledoc """
  F-993: a person's answer to a hook's permission menu, pressed by `Inlet`. The menu is made
  from 2.1.322's `permission-dialog.txt` fixture, as `ScreenMenuCancelTest` makes it: the
  hook's three options, under the box's named rule from `permission-read-outside.txt`, and the
  footer Claude Code draws with the marker on each, its bare cancel line on the second.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Inlet, Screen}
  alias CodingAgentFramework.InletPermissionMenuTest.Pane

  @release "2.1.322"
  @options ["Yes", "Yes, and don't ask again for Bash commands in /work/repo", "No"]
  # The fixture's command, and the next call's.
  @command "touch capture-screen.txt"
  @another "rm -r notes"

  setup do
    screens = for(n <- 1..3, do: made(n)) |> List.to_tuple()
    idle = fixture("idle-empty.txt")

    {:ok, state} =
      Agent.start_link(fn ->
        %{
          marker: 1,
          answered: nil,
          drop: 0,
          next: nil,
          counts: nil,
          screens: screens,
          idle: idle,
          width: 110
        }
      end)

    inlet = start_supervised!({Inlet, tmux: %Pane{state: state, test: self()}, see: 1_000})
    {:ok, state: state, inlet: inlet, menu: menu(made(1))}
  end

  test "the second option is pressed: the marker moved to it, read back, then Enter", ctx do
    yes_always = Enum.at(@options, 1)
    assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, yes_always, press(ctx.inlet))
    assert_received {:write, {:keys, ["Down"]}}
    assert_received {:write, {:keys, ["Enter"]}}
    assert Agent.get(ctx.state, & &1.answered) == 2
  end

  test "after a press that moved the marker and failed, Yes still goes", ctx do
    Agent.update(ctx.state, &%{&1 | drop: 1})
    yes_always = Enum.at(@options, 1)

    assert {:unknown, {:still_shown, {:ok, %{selected: ^yes_always}}}} =
             Inlet.choose(ctx.inlet, "alpha", ctx.menu, yes_always, press(ctx.inlet))

    assert_received {:write, {:keys, ["Down"]}}
    assert_received {:write, {:keys, ["Enter"]}}

    assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, "Yes", press(ctx.inlet))
    assert_received {:write, {:keys, ["Up"]}}
    assert_received {:write, {:keys, ["Enter"]}}
    assert Agent.get(ctx.state, & &1.answered) == 1
  end

  # F-997, `Menu.tla`'s Check: two calls' menus share their title and options, and only the
  # detail names the call. The first was answered at the viewer, and the second is drawn in its
  # place: an answer to the first types nothing on it.
  test "a press for one call's menu types nothing on the next call's", ctx do
    Agent.update(ctx.state, &%{&1 | screens: another()})

    for label <- @options ++ [:esc] do
      assert {:refused, {:screen, %{kind: :menu, detail: detail}}} =
               Inlet.choose(ctx.inlet, "alpha", ctx.menu, label, press(ctx.inlet))

      assert Enum.any?(detail, &(&1 =~ @another))
    end

    refute_received {:write, _}
  end

  # `Menu.tla`'s Back: the second menu is drawn between the marker's keys and the Enter.
  test "a menu drawn after the marker moved gets no Enter", ctx do
    Agent.update(ctx.state, &%{&1 | next: {"Down", another(2)}})
    yes_always = Enum.at(@options, 1)

    assert {:unknown, {:not_selected, {:ok, %{selected: ^yes_always}}}} =
             Inlet.choose(ctx.inlet, "alpha", ctx.menu, yes_always, press(ctx.inlet))

    assert_received {:write, {:keys, ["Down"]}}
    refute_received {:write, _}
  end

  test "a menu whose Enter draws the next call's has left", ctx do
    Agent.update(ctx.state, &%{&1 | next: {"Enter", another()}})
    assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, "Yes", press(ctx.inlet))
    assert_received {:write, {:keys, ["Enter"]}}
    refute_received {:write, _}
  end

  # F-1014, `Menu.tla`'s Left: a menu taller than its pane, with the same rows for two calls. The pane
  # may show other rows of the same menu after the Enter. So its caller alone says whose it is.
  test "a cut menu has left after its Enter only when its caller says so", ctx do
    {screens, menu} = cut(& &1)
    {other, _} = cut(&String.replace(&1, "# one", "# two"))
    test = self()

    for drawn <- [screens, other], gone? <- [true, false] do
      state = %{marker: 1, answered: nil, screens: screens, next: {"Enter", drawn}}
      Agent.update(ctx.state, &Map.merge(&1, state))

      another = fn step, screen ->
        send(test, {step, screen.kind})
        {:ok, step == :left and gone?}
      end

      answer =
        Inlet.choose(ctx.inlet, "alpha", menu, "Yes", [another: another] ++ press(ctx.inlet))

      if gone?,
        do: assert(answer == {:ok, :sent}),
        else: assert({:unknown, {:still_shown, {:ok, %{kind: :cut_menu}}}} = answer)

      # Before the first key, and again before the Enter.
      assert_received {:press, :cut_menu}
      assert_received {:press, :cut_menu}
      assert_received {:left, :cut_menu}
      assert_received {:write, {:keys, ["Enter"]}}
      refute_received {:press, _}
    end
  end

  test "a cut menu with other rows, or that its caller says is another's, gets no key", ctx do
    {screens, menu} = cut(& &1)
    {other, _} = cut(&String.replace(&1, "# one", "# two"))
    Agent.update(ctx.state, &%{&1 | screens: other})
    same = [another: fn _step, _screen -> {:ok, false} end] ++ press(ctx.inlet)

    assert {:refused, {:screen, %{kind: :cut_menu}}} =
             Inlet.choose(ctx.inlet, "alpha", menu, "Yes", same)

    Agent.update(ctx.state, &%{&1 | screens: screens})
    next = [another: fn _step, _screen -> {:ok, true} end] ++ press(ctx.inlet)

    for label <- ["Yes", "No", :esc],
        do:
          assert({:refused, :another_menu} = Inlet.choose(ctx.inlet, "alpha", menu, label, next))

    refute_received {:write, _}
    assert {:unknown, {:unrecognized, _}} = Inlet.look(ctx.inlet, "alpha", @release)
    assert {:ok, %{kind: :cut_menu}} = Inlet.look(ctx.inlet, "alpha", @release, cut: true)
  end

  # `Inlet.tla`'s `cut`: it is a menu to them, not a screen that a redraw may mend (F-1014).
  test "a write, an interrupt and a way out read a cut menu, and send it no key", ctx do
    {screens, _menu} = cut(& &1)
    Agent.update(ctx.state, &%{&1 | screens: screens})
    opts = [release: @release, turn: fn -> :ok end, buffer: "b"]

    for {:refused, reason} <- [
          Inlet.type(ctx.inlet, "alpha", "hello", opts),
          Inlet.type(ctx.inlet, "alpha", "hello", opts),
          Inlet.interrupt(ctx.inlet, "alpha", release: @release)
        ] do
      assert {:screen, %{state: :dialog, kind: :cut_menu}} = reason
      send(self(), :refused)
    end

    for _ <- 1..3, do: assert_received(:refused)

    for way <- [:redraw, :interrupt],
        do: assert({:ok, :readable} = Inlet.mend(ctx.inlet, "alpha", way, release: @release))

    refute_received {:write, _}
  end

  # The recorded menu's screens, the marker on Yes and on No, and its name for a press.
  defp cut(change) do
    yes = "permission-cut-hook.ansi" |> fixture() |> String.replace(~r/\e\[[0-9;:]*m/, "")
    yes = change.(yes)
    no = yes |> String.replace("❯ 1. Yes", "  1. Yes") |> String.replace("  2. No", "❯ 2. No")
    {:ok, menu} = Screen.cut_menu(yes, @release)
    {{yes, no}, {:cut_menu, menu.question, menu.rows, menu.options}}
  end

  # F-1014: a person attaches with a narrower terminal as the key is dropped. The menu still stands,
  # its lines wrapped anew. `another()` stands for the next call's menu at that width: no read tells
  # it from the first, so it is not told sent either.
  test "after the Enter or Escape a menu on a pane of another width has not left", ctx do
    narrow = for(n <- 1..3, do: made(n, "touch\n   capture-screen.txt")) |> List.to_tuple()
    assert menu(elem(narrow, 0)) != ctx.menu

    for {label, key} <- [{"Yes", "Enter"}, {:esc, "Escape"}], drawn <- [narrow, another()] do
      whole = for(n <- 1..3, do: made(n)) |> List.to_tuple()
      state = %{marker: 1, screens: whole, width: 110, next: {key, drawn, 60}}
      Agent.update(ctx.state, &Map.merge(&1, state))

      assert {:unknown, {:still_shown, {:ok, %{kind: :menu}}}} =
               Inlet.choose(ctx.inlet, "alpha", ctx.menu, label, press(ctx.inlet))

      assert_received {:write, {:keys, [^key]}}
      refute_received {:write, _}
    end
  end

  test "a menu that left has left at any width, and the caller's word for another one counts",
       ctx do
    whole = for(n <- 1..3, do: made(n)) |> List.to_tuple()
    Agent.update(ctx.state, &%{&1 | next: {"Enter", another(), 60}})
    opts = [another: after_key(ctx, "Enter")] ++ press(ctx.inlet)
    assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, "Yes", opts)

    idle = fixture("idle-empty.txt")
    Agent.update(ctx.state, &%{&1 | screens: whole, width: 110, next: {"Enter", {idle}, 60}})
    assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, "Yes", press(ctx.inlet))
  end

  # F-1011: two equal calls that run side by side draw equal menus but for the count.
  test "a press for one of two equal calls' menus types nothing on the other's", ctx do
    menu = menu(elem(counted("1 of 2"), 0))
    assert {:menu, "Bash command", _, _, "1 of 2"} = menu

    # Another count, a menu with none, and a card with none on a menu that has one.
    for {named, drawn} <- [
          {menu, counted("2 of 2")},
          {menu, List.to_tuple(for n <- 1..3, do: made(n))},
          {ctx.menu, counted("1 of 2")}
        ],
        label <- ["Yes", :esc] do
      Agent.update(ctx.state, &%{&1 | screens: drawn})

      assert {:refused, {:screen, %{kind: :menu, title: "Bash command"}}} =
               Inlet.choose(ctx.inlet, "alpha", named, label, press(ctx.inlet))
    end

    refute_received {:write, _}
  end

  test "the other's menu drawn after the marker moved gets no Enter, and after Enter is sent",
       ctx do
    [yes, yes_always, _] = @options
    menu = menu(elem(counted("1 of 2"), 0))
    second = counted("2 of 2", 2)
    Agent.update(ctx.state, &%{&1 | screens: counted("1 of 2"), next: {"Down", second}})

    assert {:unknown, {:not_selected, {:ok, %{count: "2 of 2"}}}} =
             Inlet.choose(ctx.inlet, "alpha", menu, yes_always, press(ctx.inlet))

    assert_received {:write, {:keys, ["Down"]}}
    refute_received {:write, _}

    first = counted("1 of 2")
    Agent.update(ctx.state, &%{&1 | screens: first, marker: 1, next: {"Enter", second}})
    assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", menu, yes, press(ctx.inlet))
    assert_received {:write, {:keys, ["Enter"]}}
    refute_received {:write, _}
  end

  # F-1011, `Menu.tla`'s Sign: an equal call's menu reads the same, and only the caller can tell.
  test "nothing is typed once the caller says that the menu is another one", ctx do
    for {says, why} <- [
          {{:ok, true}, :another_menu},
          {{:unread, :busy}, {:unread_calls, :busy}}
        ],
        label <- ["Yes", Enum.at(@options, 1), :esc] do
      opts = [another: fn -> says end] ++ press(ctx.inlet)
      assert {:refused, ^why} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, label, opts)
    end

    refute_received {:write, _}
  end

  test "the caller is asked again right before the Enter", ctx do
    opts = [another: after_key(ctx, "Down")] ++ press(ctx.inlet)

    assert {:unknown, {:not_selected, :another_menu}} =
             Inlet.choose(ctx.inlet, "alpha", ctx.menu, Enum.at(@options, 1), opts)

    assert_received {:write, {:keys, ["Down"]}}
    refute_received {:write, _}
  end

  test "after the Enter or Escape an equal menu has left once the caller says so", ctx do
    for {label, key} <- [{"Yes", "Enter"}, {:esc, "Escape"}] do
      same = for(n <- 1..3, do: made(n)) |> List.to_tuple()
      Agent.update(ctx.state, &%{&1 | marker: 1, next: {key, same}})
      opts = [another: after_key(ctx, key)] ++ press(ctx.inlet)
      assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, label, opts)
      assert_received {:write, {:keys, [^key]}}
      refute_received {:write, _}
    end
  end

  # The next equal call is posted as the pane takes `key`: its menu is drawn, or its marker moved.
  defp after_key(ctx, key) do
    fn ->
      state = Agent.get(ctx.state, & &1)
      {:ok, if(key == "Down", do: state.marker > 1, else: state.next == nil)}
    end
  end

  # A row written before the detail was kept names a menu with none: nothing is pressed blindly.
  test "a menu named with no detail is refused", ctx do
    menu = put_elem(ctx.menu, 2, nil)

    assert {:refused, {:screen, %{kind: :menu}}} =
             Inlet.choose(ctx.inlet, "alpha", menu, "Yes", press(ctx.inlet))

    refute_received {:write, _}
  end

  # F-996: 2.1.354's menu with no numbers draws No first, so the marker must be read on Yes
  # before the Enter: an Enter with the marker still on No would refuse the call.
  describe "the menu with no numbers" do
    setup ctx do
      [no, yes] = screens = unnumbered()
      idle = fixture("idle-empty.txt", "2.1.354")
      Agent.update(ctx.state, &%{&1 | screens: List.to_tuple(screens), idle: idle})
      {:ok, no: no, yes: yes, menu: menu(no, "2.1.354")}
    end

    test "Yes moves the marker, is read back, then Enter; No is Enter alone", ctx do
      press = press(ctx.inlet, "2.1.354")
      assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, "Yes", press)
      assert_received {:write, {:keys, ["Down"]}}
      assert_received {:write, {:keys, ["Enter"]}}
      assert Agent.get(ctx.state, & &1.answered) == 2

      Agent.update(ctx.state, &%{&1 | answered: nil, marker: 1})
      assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, "No", press)
      assert_received {:write, {:keys, ["Enter"]}}
      refute_received {:write, _}
      assert Agent.get(ctx.state, & &1.answered) == 1
    end

    test "a marker that stays on No gets no Enter for a Yes", ctx do
      Agent.update(ctx.state, &%{&1 | next: {"Down", {ctx.no, ctx.no}}})
      press = press(ctx.inlet, "2.1.354")

      assert {:unknown, {:not_selected, {:ok, %{selected: "No"}}}} =
               Inlet.choose(ctx.inlet, "alpha", ctx.menu, "Yes", press)

      assert_received {:write, {:keys, ["Down"]}}
      refute_received {:write, _}
    end

    # An unreadable prompt opened over it on an older reading: the look before the key reads it.
    test "a way out of an unreadable screen sends no key over it", ctx do
      for way <- [:redraw, :interrupt] do
        assert Inlet.mend(ctx.inlet, "alpha", way, release: "2.1.354") == {:ok, :readable}
      end

      refute_received {:write, _}
    end
  end

  # F-1007: the waiting call's own menu takes the dialog's place, and it gets no key.
  test "the dialog that auto mode can't check takes one Enter, and the next menu none", ctx do
    dialog = fixture("auto-mode-unchecked-dialog.txt", "2.1.354")
    next = {"Enter", List.to_tuple(unnumbered())}
    Agent.update(ctx.state, &%{&1 | screens: {dialog}, next: next})
    menu = menu(dialog, "2.1.354")
    press = press(ctx.inlet, "2.1.354")

    assert {:refused, {:no_option, "Leave auto mode"}} =
             Inlet.choose(ctx.inlet, "alpha", menu, "Leave auto mode", press)

    refute_received {:write, _}
    assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", menu, "Stay in auto mode", press)
    assert_received {:write, {:keys, ["Enter"]}}
    refute_received {:write, _}
    assert Agent.get(ctx.state, & &1.answered) == nil
  end

  # F-1091: the menu of an MCP tool that asks before each call. The capture has the hint added that a live
  # screen had, which keeps the menu unread on a release whose reading lacks it.
  describe "an MCP tool's menu with the hint that reports it" do
    setup ctx do
      hint = "tab to amend · ctrl+x r to report unwanted prompt · "

      yes =
        "permission-mcp-wide.txt" |> fixture("2.1.358") |> String.replace("tab to amend · ", hint)

      no = yes |> String.replace("❯ 1. Yes", "  1. Yes") |> String.replace("  2. No", "❯ 2. No")
      idle = fixture("idle-empty.txt", "2.1.358")
      Agent.update(ctx.state, &%{&1 | screens: {yes, no}, idle: idle, width: 180})
      {:ok, press: press(ctx.inlet, "2.1.358"), yes: yes}
    end

    test "its yes, no and esc each reach the agent", ctx do
      menu = menu(ctx.yes, "2.1.358")

      for {choice, keys, answered} <- [
            {"Yes", [["Enter"]], 1},
            {"No", [["Down"], ["Enter"]], 2},
            {:esc, [["Escape"]], :esc}
          ] do
        Agent.update(ctx.state, &%{&1 | answered: nil, marker: 1})
        assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", menu, choice, ctx.press)
        for sent <- keys, do: assert_received({:write, {:keys, ^sent}})
        refute_received {:write, _}
        assert Agent.get(ctx.state, & &1.answered) == answered
      end
    end

    test "an interrupt is refused with the menu, as at any other, and sends no key", ctx do
      assert {:refused, {:screen, %{kind: :menu, title: "Tool use", options: ["Yes", "No"]}}} =
               Inlet.interrupt(ctx.inlet, "alpha", release: "2.1.358")

      refute_received {:write, _}
    end
  end

  # F-1091: auto mode's confirm after three blocked calls, with that hint. It closes itself at the end of
  # its countdown.
  test "auto mode's confirm takes a yes in a narrow pane, and after it closed itself no key",
       ctx do
    hint = "tab to amend · ctrl+x r to report unwanted prompt · "

    screen =
      "auto-confirm-narrow.txt" |> fixture("2.1.358") |> String.replace("tab to amend · ", hint)

    later = String.replace(screen, ~r/\b\d:\d\d, to avoid/, "0:07, to avoid")
    idle = fixture("idle-empty.txt", "2.1.358")
    menu = menu(screen, "2.1.358")
    press = press(ctx.inlet, "2.1.358")

    # The clock the press reads is not the one the card was read with.
    Agent.update(ctx.state, &%{&1 | screens: {later}, idle: idle, width: 60})
    assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", menu, "Yes", press)
    assert_received {:write, {:keys, ["Enter"]}}

    assert {:refused, {:screen, %{state: :idle}}} =
             Inlet.choose(ctx.inlet, "alpha", menu, "Yes", press)

    refute_received {:write, _}
  end

  # F-1094, `Press.tla`'s Again. Measured: 2.1.358 loses an Enter for about 150 ms after the draw
  # that takes the countdown away, and may draw the marker on its option before that one.
  describe "auto mode's confirm, which counts down" do
    setup ctx do
      screens = confirm("auto-confirm.txt")
      counts = %{screens: confirm("auto-confirm-moved.txt"), lag: 1, deaf: 150}
      idle = fixture("idle-empty.txt", "2.1.358")
      state = %{screens: screens, counts: counts, idle: idle, width: 180}
      Agent.update(ctx.state, &Map.merge(&1, state))

      {:ok,
       menu: menu(elem(screens, 0), "2.1.358"), press: press(ctx.inlet, "2.1.358"), up: state}
    end

    test "its no and its always allow each reach the agent at the first press", ctx do
      {:menu, _, _, [yes, always, no], _} = ctx.menu

      for {choice, keys, answered} <- [
            {yes, [["Enter"]], 1},
            {always, [["Down"], ["Enter"]], 2},
            {no, [["Down", "Down"], ["Enter"]], 3}
          ] do
        Agent.update(ctx.state, &Map.merge(&1, Map.merge(ctx.up, %{answered: nil, marker: 1})))
        assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, choice, ctx.press)
        for sent <- keys, do: assert_received({:write, {:keys, ^sent}})
        refute_received {:write, _}
        assert Agent.get(ctx.state, & &1.answered) == answered
      end
    end

    test "sent is not answered while it stands, and no second Enter goes", ctx do
      {:menu, _, _, [_, always, no], _} = ctx.menu

      # The lost Enter moved the marker from "always allow" to "No".
      for choice <- [always, no] do
        counts = %{ctx.up.counts | deaf: :timer.hours(1)}
        up = Map.merge(ctx.up, %{counts: counts, marker: 1})
        Agent.update(ctx.state, &Map.merge(&1, up))

        assert {:unknown, {:still_shown, {:ok, %{kind: :menu, selected: ^no}}}} =
                 Inlet.choose(ctx.inlet, "alpha", ctx.menu, choice, ctx.press)

        assert_received {:write, {:keys, ["Down" | _]}}
        assert_received {:write, {:keys, ["Enter"]}}
        refute_received {:write, _}
        assert Agent.get(ctx.state, & &1.answered) == nil
      end
    end

    test "one whose countdown stays after the key gets no Enter", ctx do
      Agent.update(ctx.state, &put_in(&1.counts.lag, :never))

      assert {:unknown, {:not_selected, {:unsettled, %{selected: "No"}}}} =
               Inlet.choose(ctx.inlet, "alpha", ctx.menu, "No", ctx.press)

      assert_received {:write, {:keys, ["Down", "Down"]}}
      refute_received {:write, _}
    end

    test "another call's confirm drawn as the countdown goes gets no Enter", ctx do
      other =
        for s <- Tuple.to_list(ctx.up.counts.screens), do: String.replace(s, "touch 3", "rm 3")

      Agent.update(ctx.state, &put_in(&1.counts.screens, List.to_tuple(other)))

      assert {:unknown, {:not_selected, {:screen, %{kind: :menu, detail: detail}}}} =
               Inlet.choose(ctx.inlet, "alpha", ctx.menu, "No", ctx.press)

      assert "rm 3" in detail
      assert_received {:write, {:keys, ["Down", "Down"]}}
      refute_received {:write, _}
    end

    test "a person who moved its marker took the countdown away, and the card's yes goes", ctx do
      Agent.update(ctx.state, &%{&1 | screens: ctx.up.counts.screens, counts: nil, marker: 3})
      assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", ctx.menu, "Yes", ctx.press)
      assert_received {:write, {:keys, ["Up", "Up"]}}
      assert_received {:write, {:keys, ["Enter"]}}
      assert Agent.get(ctx.state, & &1.answered) == 1
    end
  end

  # A capture's screens, the marker on each of its three options.
  defp confirm(file) do
    off = file |> fixture("2.1.358") |> String.replace(~r/ ❯ (\d)\. /u, "   \\1. ")
    for(n <- 1..3, do: String.replace(off, "   #{n}. ", " ❯ #{n}. ")) |> List.to_tuple()
  end

  # F-1025: 2.1.354's menu takes no key while the box under it holds a person's text.
  describe "a menu while the box holds a person's text" do
    setup ctx do
      # The recorded session had no name; each the framework starts has one, in the box's rule.
      name =
        fixture("permission-read-outside.txt") |> String.split("\n", trim: true) |> List.last()

      drawn = fixture("permission-menu-text-after-enter.txt", "2.1.354")
      drawn = String.trim_trailing(drawn) <> "\n" <> name <> "\n"
      text = fixture("permission-menu-text-before-enter.txt", "2.1.354")
      off = String.replace(drawn, " ❯ 1. ", "   1. ")
      marked = for n <- 1..4, do: String.replace(off, "   #{n}. ", " ❯ #{n}. ")
      idle = fixture("idle-empty.txt", "2.1.354")
      Agent.update(ctx.state, &%{&1 | screens: List.to_tuple(marked), idle: idle, width: 200})
      {:ok, text: text, menu: menu(drawn, "2.1.354"), press: press(ctx.inlet, "2.1.354")}
    end

    test "no press sends a key", ctx do
      Agent.update(ctx.state, &%{&1 | screens: {ctx.text}})

      for choice <- ["Yes", "No", :esc] do
        assert {:refused, :text_in_box} =
                 Inlet.choose(ctx.inlet, "alpha", ctx.menu, choice, ctx.press)
      end

      # Another call's menu is told as that, whatever its box holds.
      other = put_elem(ctx.menu, 2, ["ls"])

      assert {:refused, {:screen, %{text_in_box: true}}} =
               Inlet.choose(ctx.inlet, "alpha", other, "Yes", ctx.press)

      refute_received {:write, _}
    end

    test "text that comes after the marker moved gets no Enter", ctx do
      Agent.update(ctx.state, &%{&1 | next: {"Down", {ctx.text}}})

      assert {:unknown, {:not_selected, :text_in_box}} =
               Inlet.choose(ctx.inlet, "alpha", ctx.menu, "No", ctx.press)

      assert_received {:write, {:keys, ["Down", "Down", "Down"]}}
      refute_received {:write, _}
    end

    # The text came between the last read before the key and the key: the menu has not left.
    test "a menu that stands with text after the key is not told as sent", ctx do
      for {choice, key} <- [{"Yes", "Enter"}, {:esc, "Escape"}] do
        drawn = Agent.get(ctx.state, & &1.screens)
        Agent.update(ctx.state, &%{&1 | next: {key, {ctx.text}}})

        assert {:unknown, {:still_shown, {:ok, %{text_in_box: true}}}} =
                 Inlet.choose(ctx.inlet, "alpha", ctx.menu, choice, ctx.press)

        assert_received {:write, {:keys, [^key]}}
        refute_received {:write, _}
        Agent.update(ctx.state, &%{&1 | screens: drawn})
      end
    end

    test "nothing is typed into that box", ctx do
      Agent.update(ctx.state, &%{&1 | screens: {ctx.text}})
      opts = [release: "2.1.354", buffer: "caf-t", turn: fn -> :ok end]

      assert {:refused, {:screen, %{kind: :menu, text_in_box: true}}} =
               Inlet.type(ctx.inlet, "alpha", "hello", opts)

      refute_received {:write, _}
    end

    test "2.1.322 shows nothing of the text, and its menu takes the Enter", ctx do
      drawn = made(1)
      after_enter = fixture("permission-menu-text-after-enter.txt")
      Agent.update(ctx.state, &%{&1 | screens: {drawn}, idle: after_enter})
      assert {:ok, :sent} = Inlet.choose(ctx.inlet, "alpha", menu(drawn), "Yes", press(ctx.inlet))
      assert_received {:write, {:keys, ["Enter"]}}
    end
  end

  # The capture, its marker on No, and the same with the marker on Yes.
  defp unnumbered do
    no = fixture("permission-menu-unnumbered-marker-1.txt", "2.1.354")
    [no, String.replace(no, " ❯ No\n   Yes\n", "   No\n ❯ Yes\n")]
  end

  # The next call's menu, its marker drawn on option `first` until a key moves it.
  defp another(first \\ 1) do
    for(n <- [first, 2, 3], do: made(n, @another)) |> List.to_tuple()
  end

  defp menu(screen, release \\ @release) do
    {:ok, %{title: title, detail: detail, options: options} = read} =
      Screen.read(screen, release)

    {:menu, title, detail, options, read[:count]}
  end

  # The menu of one of several calls that run side by side: its count at the title's right.
  defp counted(count, first \\ 1) do
    for(n <- [first, 2, 3], do: String.replace(made(n), ~r/Bash command *$/m, title(count)))
    |> List.to_tuple()
  end

  defp title(count), do: "Bash command#{String.duplicate(" ", 80)}#{count}"

  defp press(inlet, release \\ @release) do
    {:ok, bound} = Inlet.press_bound(inlet)
    [release: release, timeout: Inlet.press_timeout(bound)]
  end

  # The fixture's options and footer replaced, the box's named rule under them.
  defp made(marker, command \\ @command) do
    footer = if marker == 2, do: "Esc to cancel", else: "Esc to cancel · Tab to amend"

    [head, _] =
      String.split(String.trim_trailing(fixture("permission-dialog.txt")), "\n ❯ 1. Yes\n")

    drawn =
      for {option, n} <- Enum.with_index(@options, 1),
          do: " #{if n == marker, do: "❯", else: " "} #{n}. #{option}"

    head = String.replace(head, @command, command)

    named = fixture("permission-read-outside.txt") |> String.trim_trailing() |> String.split("\n")
    Enum.join([head | drawn] ++ [" " <> footer, List.last(named)], "\n")
  end

  defp fixture(name, release \\ @release) do
    path = Path.expand("../../caf_screen/test/fixtures/#{release}/#{name}", __DIR__)
    File.read!(path)
  end
end
