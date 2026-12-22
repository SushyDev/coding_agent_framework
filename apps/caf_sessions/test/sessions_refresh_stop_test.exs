defmodule CodingAgentFramework.SessionsRefreshStopTest do
  @moduledoc """
  A handover's stop of a main session (F-788, `Move.tla`'s RefreshRead), over a real
  `Sessions`, `Inlet`, `Registry`, dtach and tmux, with the screen stand-in drawing 2.1.322's
  screen. The stop reads once and never waits: a turn, a row sending or a draft in the input box
  refuses it at once, and the row runs on.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Inlet, ScreenStandIn, Screen, Sessions, SessionsSetup, Tmux}
  alias CodingAgentFramework.Sessions.Table

  @release "2.1.322"

  setup {SessionsSetup, :sessions}

  setup ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    claude = ScreenStandIn.write!(ctx.dir, @release)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    {:ok, inlet: inlet, launch: Keyword.delete(launch, :prompt)}
  end

  defp sessions(ctx, extra \\ []) do
    # `extra` overrides: a key in it twice over the defaults would read the default first.
    opts = Keyword.merge(ctx.opts, Keyword.merge([inlet: ctx.inlet, look: 50], extra))

    start_supervised!(
      Supervisor.child_spec({Sessions, opts}, id: make_ref(), restart: :temporary)
    )
  end

  defp start(ctx, sessions, launch \\ nil) do
    assert {:ok, %{pid: pid}} =
             Sessions.start(sessions, "alpha", ctx.account, launch || ctx.launch)

    {:ok, _} = screen(ctx, &match?(%{state: :idle, box: :empty}, &1))
    pid
  end

  defp pane(ctx) do
    {:ok, panes} = Tmux.list_panes(ctx.server)
    %{pane: pane} = Enum.find(panes, &match?(%{tag: "alpha"}, &1))
    pane
  end

  defp screen(ctx, ready?) do
    pane = pane(ctx)

    await(fn ->
      with {:ok, %{text: text}} <- Tmux.capture(ctx.server, pane, "alpha"),
           {:ok, reading} <- Screen.read(text, @release),
           true <- ready?.(reading) do
        {:ok, reading}
      end
    end)
  end

  defp status(ctx), do: Table.get(ctx.table, "test", "alpha").status

  test "an ended turn with an empty box and no row sending is stopped", ctx do
    sessions = sessions(ctx)
    pid = start(ctx, sessions)

    assert {:ok, :stopped} = Sessions.stop(sessions, "alpha", for: :refresh)
    refute alive?(pid)
    assert status(ctx) == "stopped"
  end

  test "a draft in the input box refuses the stop, and the session runs on", ctx do
    sessions = sessions(ctx)
    pid = start(ctx, sessions)

    assert {:ok, :sent} = Tmux.write(ctx.server, pane(ctx), "alpha", {:text, "draft"})
    {:ok, _} = screen(ctx, &match?(%{box: {:text, "draft"}}, &1))

    assert {:refused, {:box, {:text, "draft"}}} = Sessions.stop(sessions, "alpha", for: :refresh)
    assert alive?(pid)
    assert status(ctx) == "running"
    # The draft is the person's: the stop leaves it in the box.
    {:ok, _} = screen(ctx, &match?(%{box: {:text, "draft"}}, &1))
  end

  # A move's stop waits for a row sending until its deadline (F-122's new-1); a refresh's read
  # is made once, so it answers at once, long before its own deadline.
  test "a row sending refuses the stop at once", ctx do
    sessions = sessions(ctx)
    pid = start(ctx, sessions)
    Agent.update(ctx.open, &Map.put(&1, {"alpha", :sending}, [7]))

    task = Task.async(fn -> Sessions.stop(sessions, "alpha", for: :refresh, timeout: 600_000) end)
    assert {:refused, {:sending, [7]}} = Task.await(task, scaled(10_000))
    assert alive?(pid)
    assert status(ctx) == "running"
  end

  test "a turn that runs refuses the stop", ctx do
    sessions = sessions(ctx)
    wrapper = Path.join(ctx.dir, "claude-running")
    claude = Keyword.fetch!(ctx.launch, :claude)
    File.write!(wrapper, "#!#{program!(:bash)}\nexec #{claude} --screen running \"$@\"\n")
    File.chmod!(wrapper, 0o755)

    assert {:ok, %{pid: pid}} =
             Sessions.start(
               sessions,
               "alpha",
               ctx.account,
               Keyword.put(ctx.launch, :claude, wrapper)
             )

    assert {:refused, {:not_idle, "busy"}} = Sessions.stop(sessions, "alpha", for: :refresh)
    assert alive?(pid)
    assert status(ctx) == "running"
  end

  test "with no Inlet the box is not read, and the stop is refused", ctx do
    sessions = sessions(ctx, inlet: nil)
    assert {:ok, %{pid: pid}} = Sessions.start(sessions, "alpha", ctx.account, ctx.launch)
    {:ok, _} = screen(ctx, &match?(%{state: :idle, box: :empty}, &1))

    assert {:refused, {:unread, :no_inlet}} = Sessions.stop(sessions, "alpha", for: :refresh)
    assert alive?(pid)
    assert status(ctx) == "running"
  end
end
