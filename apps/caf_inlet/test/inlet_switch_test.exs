defmodule CodingAgentFramework.InletSwitchTest do
  @moduledoc """
  The "Switch model?" press of `Inlet.command/4` (F-796, `model/tla/Reload.tla`'s Press), on a
  real tmux server and the 2.1.354 screen stand-in, which draws the captured dialog
  (`model-switch`, naming Haiku 5.5) at a `/model` to another model when written with
  `switch_asks: true`. Each test names the property it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Inlet, Screen, ScreenStandIn, Tmux}
  alias CodingAgentFramework.Tmux.CLI

  @release "2.1.354"

  setup do
    dir = test_dir()
    {:ok, server} = CLI.new(programs(), {:socket, Path.join(dir, "tmux.sock")})
    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(dir) end)
    {:ok, dir: dir, server: server, inlet: start_supervised!({Inlet, tmux: server})}
  end

  # PressNamesAsked: the dialog names the model asked for, so it gets one Enter, and the model
  # moves; the answer says it was pressed, and the caller still reads the switch back.
  test "a /model's dialog that names the model is pressed once, then leaves", ctx do
    open(ctx, "alpha", switch_asks: true)

    assert {:ok, :pressed} = command(ctx, "alpha", "/model haiku")
    assert ScreenStandIn.switch_answers(ctx.dir) == ["yes"]
    assert ScreenStandIn.submitted(ctx.dir) == ["/model haiku"]
    {:ok, _} = screen(ctx, "alpha", &(&1.state == :idle))

    # The full id names the same dialog.
    open(ctx, "beta", switch_asks: true)
    assert {:ok, :pressed} = command(ctx, "beta", "/model claude-haiku-5-5")
  end

  # PressNamesAsked: a dialog that names another model is never pressed; the command went in,
  # so the answer is unknown and names the dialog's model.
  test "a dialog that names another model is not pressed", ctx do
    open(ctx, "alpha", switch_asks: true)

    assert {:unknown, {:model_switch, "Haiku 5.5"}} = command(ctx, "alpha", "/model sonnet")
    assert ScreenStandIn.switch_answers(ctx.dir) == []
    {:ok, _} = screen(ctx, "alpha", &match?(%{state: :dialog, kind: :model_switch}, &1))
    assert Inlet.switch_shown(ctx.inlet, "alpha", @release) == {:shown, "Haiku 5.5"}
  end

  # With no dialog within `press:`, the command answers sent as before: a cold cache switches at
  # once, and the read-back decides.
  test "a /model that draws no dialog answers sent once the press's look ends", ctx do
    open(ctx, "alpha")

    assert {:ok, :sent} = command(ctx, "alpha", "/model haiku")
    assert ScreenStandIn.switch_answers(ctx.dir) == []
    assert ScreenStandIn.submitted(ctx.dir) == ["/model haiku"]
    assert Inlet.switch_shown(ctx.inlet, "alpha", @release) == :none
  end

  # 2.1.322's reading knows no `/model` result, so its `/model` is typed as before, with no look.
  test "a release that knows no /model result types it as any command", ctx do
    script = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle())
    {:ok, _} = Tmux.new_session(ctx.server, "old", [script], size: {200, 50})
    {:ok, _} = screen(ctx, "old", &(&1.state == :idle), "2.1.322")
    opts = [release: "2.1.322", turn: fn -> :ok end, press: 60_000]

    {micros, answer} = :timer.tc(fn -> Inlet.command(ctx.inlet, "old", "/model haiku", opts) end)
    assert answer == {:ok, :sent}
    assert micros < 30_000_000
  end

  test "Screen.switch_to/2 maps the shown name to an alias or an id, and nothing else" do
    screen = Screen.read(File.read!(fixture("model-switch.txt")), @release) |> elem(1)
    assert {:ok, "Haiku 5.5"} = Screen.switch_to(screen, "haiku")
    assert {:ok, "Haiku 5.5"} = Screen.switch_to(screen, "claude-haiku-5-5")
    assert {:refused, {:model_switch, "Haiku 5.5"}} = Screen.switch_to(screen, "claude-haiku-4-5")
    assert {:refused, {:model_switch, "Haiku 5.5"}} = Screen.switch_to(screen, "default")
    assert {:ok, "Haiku 5.5"} = Screen.switch_to(screen, "claude-haiku-5-5-20261001")
    no = %{screen | selected: "No, go back"}
    assert {:refused, {:model_switch, "Haiku 5.5"}} = Screen.switch_to(no, "haiku")

    # An id names one version, in either direction; an alias names any version.
    opus5 = shows(screen, "Opus 5")
    assert {:refused, {:model_switch, "Opus 5"}} = Screen.switch_to(opus5, "claude-opus-5-6")
    assert {:ok, "Opus 5"} = Screen.switch_to(opus5, "claude-opus-5")
    opus56 = shows(screen, "Opus 5.6")
    assert {:refused, {:model_switch, "Opus 5.6"}} = Screen.switch_to(opus56, "claude-opus-5")
    assert {:ok, "Opus 5.6"} = Screen.switch_to(opus56, "claude-opus-5-6")
    assert {:ok, "Opus 5.6"} = Screen.switch_to(opus56, "opus")
    assert {:refused, {:model_switch, "Opus 5.6"}} = Screen.switch_to(opus56, "op")
  end

  defp shows(screen, name) do
    yes = "Yes, switch to #{name}"
    %{screen | options: [yes, "No, go back"], selected: yes}
  end

  defp command(ctx, name, text) do
    base = [release: @release, turn: fn -> :ok end, press: scaled(2_000)]
    Inlet.command(ctx.inlet, name, text, base ++ [timeout: scaled(30_000)])
  end

  defp open(ctx, name, opts \\ []) do
    script = ScreenStandIn.write!(ctx.dir, @release, stand_in_idle(), opts)
    {:ok, _} = Tmux.new_session(ctx.server, name, [script], size: {200, 50})
    {:ok, _} = screen(ctx, name, &(&1.state == :idle))
  end

  defp fixture(name), do: Path.join(ScreenStandIn.fixtures(@release), name)

  defp screen(ctx, name, ready?, release \\ @release) do
    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == name && &1.pane))

    await(fn ->
      with {:ok, %{text: text}} <- Tmux.capture(ctx.server, pane, name),
           {:ok, reading} <- Screen.read(text, release),
           true <- ready?.(reading) do
        {:ok, reading}
      end
    end)
  end
end
