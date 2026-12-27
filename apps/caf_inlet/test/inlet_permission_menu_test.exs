defmodule CodingAgentFramework.InletPermissionMenuTest.Pane do
  @moduledoc """
  A `Tmux` of one pane, `alpha`, that draws a permission menu from its own state: the marker
  where the keys sent moved it, and the idle screen once an Enter is taken. With `drop` Enters
  to drop, it drops that many, as a program that missed them would. It tells the test each write.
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
    Agent.get(s.state, fn
      %{answered: nil, marker: n, screens: screens} ->
        {:ok, %{text: elem(screens, n - 1), width: 110}}

      %{idle: idle} ->
        {:ok, %{text: idle, width: 110}}
    end)
  end

  @impl true
  def write(s, _pane, _session, {:keys, keys} = input) do
    send(s.test, {:write, input})
    Agent.update(s.state, fn state -> Enum.reduce(keys, state, &key/2) end)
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

  defp key("Down", s), do: %{s | marker: min(s.marker + 1, tuple_size(s.screens))}
  defp key("Up", s), do: %{s | marker: max(s.marker - 1, 1)}
  defp key("Enter", %{drop: n} = s) when n > 0, do: %{s | drop: n - 1}
  defp key("Enter", s), do: %{s | answered: s.marker}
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

  setup do
    screens = for(n <- 1..3, do: made(n)) |> List.to_tuple()
    idle = fixture("idle-empty.txt")

    {:ok, state} =
      Agent.start_link(fn ->
        %{marker: 1, answered: nil, drop: 0, screens: screens, idle: idle}
      end)

    inlet = start_supervised!({Inlet, tmux: %Pane{state: state, test: self()}, see: 1_000})
    {:ok, %{title: title}} = Screen.read(made(1), @release)
    {:ok, state: state, inlet: inlet, menu: {:menu, title, @options}}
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

  defp press(inlet) do
    {:ok, bound} = Inlet.press_bound(inlet)
    [release: @release, timeout: Inlet.press_timeout(bound)]
  end

  # The fixture's options and footer replaced, the box's named rule under them.
  defp made(marker) do
    footer = if marker == 2, do: "Esc to cancel", else: "Esc to cancel · Tab to amend"

    [head, _] =
      String.split(String.trim_trailing(fixture("permission-dialog.txt")), "\n ❯ 1. Yes\n")

    drawn =
      for {option, n} <- Enum.with_index(@options, 1),
          do: " #{if n == marker, do: "❯", else: " "} #{n}. #{option}"

    named = fixture("permission-read-outside.txt") |> String.trim_trailing() |> String.split("\n")
    Enum.join([head | drawn] ++ [" " <> footer, List.last(named)], "\n")
  end

  defp fixture(name) do
    path = Path.expand("../../caf_screen/test/fixtures/#{@release}/#{name}", __DIR__)
    File.read!(path)
  end
end
