defmodule CodingAgentFramework.SessionsRefreshStopTest do
  @moduledoc """
  A handover's stop of a main session (F-788, `Move.tla`'s RefreshRead), over a real
  `Sessions`, `Inlet`, `Registry`, dtach and tmux, with the screen stand-in drawing 2.1.322's
  screen. The stop reads once and never waits: a turn, a row sending or a draft in the input box
  refuses it at once, and the row runs on.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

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

    assert {:ok, :stopped} = Sessions.stop(sessions, "alpha", press: @press, for: :refresh)
    refute alive?(pid)
    assert status(ctx) == "stopped"
  end

  test "a draft in the input box refuses the stop, and the session runs on", ctx do
    sessions = sessions(ctx)
    pid = start(ctx, sessions)

    assert {:ok, :sent} = Tmux.write(ctx.server, pane(ctx), "alpha", {:text, "draft"})
    {:ok, _} = screen(ctx, &match?(%{box: {:text, "draft"}}, &1))

    assert {:refused, {:box, {:text, "draft"}}} =
             Sessions.stop(sessions, "alpha", press: @press, for: :refresh)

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

    task =
      Task.async(fn ->
        Sessions.stop(sessions, "alpha", press: @press, for: :refresh, timeout: 600_000)
      end)

    assert {:refused, {:sending, [7]}} = Task.await(task, scaled(10_000))
    assert alive?(pid)
    assert status(ctx) == "running"
  end

  # The stand-in started on one of its screens: `running` (a turn, its file `busy`) or `ask`
  # (Claude Code's own question, its file `waiting`, as a permission dialog's).
  defp on_screen(ctx, screen) do
    wrapper = Path.join(ctx.dir, "claude-#{screen}")
    claude = Keyword.fetch!(ctx.launch, :claude)
    File.write!(wrapper, "#!#{program!(:bash)}\nexec #{claude} --screen #{screen} \"$@\"\n")
    File.chmod!(wrapper, 0o755)
    Keyword.put(ctx.launch, :claude, wrapper)
  end

  test "a turn that runs refuses the stop", ctx do
    sessions = sessions(ctx)

    assert {:ok, %{pid: pid}} =
             Sessions.start(sessions, "alpha", ctx.account, on_screen(ctx, :running))

    assert {:refused, {:not_idle, "busy"}} =
             Sessions.stop(sessions, "alpha", press: @press, for: :refresh)

    assert alive?(pid)
    assert status(ctx) == "running"
  end

  # F-1086 (`Move.tla`'s StopAskedAgain): a move asks its stop at each reader's cue, so a refusal
  # writes no row. A refresh's row, read `stopping` and then `running`, is written.
  test "a move's stop refused while a turn runs leaves the row as it was", ctx do
    sessions = sessions(ctx)

    assert {:ok, %{pid: pid}} =
             Sessions.start(sessions, "alpha", ctx.account, on_screen(ctx, :running))

    {:ok, _} =
      await(fn ->
        refused = Sessions.stop(sessions, "alpha", press: @press, for: :move)
        if refused == {:refused, {:not_idle, "busy"}}, do: {:ok, refused}, else: refused
      end)

    # Every write of a row moves its `updated_at`.
    before = Table.get(ctx.table, "test", "alpha")

    for _ <- 1..3 do
      assert {:refused, {:not_idle, "busy"}} =
               Sessions.stop(sessions, "alpha", press: @press, for: :move)
    end

    assert Table.get(ctx.table, "test", "alpha") == before
    assert alive?(pid)
  end

  # A dialog the process itself waits on is part of its turn: the session file says `waiting`.
  test "an open dialog refuses the stop", ctx do
    sessions = sessions(ctx)

    assert {:ok, %{pid: pid}} =
             Sessions.start(sessions, "alpha", ctx.account, on_screen(ctx, :ask))

    assert {:refused, {:not_idle, "waiting"}} =
             Sessions.stop(sessions, "alpha", press: @press, for: :refresh)

    assert alive?(pid)
    assert status(ctx) == "running"
  end

  # Claude Code 2.1.322 writes `shell` while a background command of an ended turn runs. The
  # stand-in draws no such command, so its file is set as the real one writes it.
  test "a background command that runs refuses the stop", ctx do
    sessions = sessions(ctx)
    pid = start(ctx, sessions)
    file = session_file(ctx, pid)
    json = file |> File.read!() |> JSON.decode!()
    File.write!(file <> ".tmp", JSON.encode!(%{json | "status" => "shell"}))
    File.rename!(file <> ".tmp", file)

    assert {:refused, {:not_idle, "shell"}} =
             Sessions.stop(sessions, "alpha", press: @press, for: :refresh)

    assert alive?(pid)
    assert status(ctx) == "running"
  end

  defp session_file(ctx, pid) do
    dir = Path.join(ctx.account.config_dir, "sessions")

    {:ok, file} =
      await(fn ->
        dir
        |> File.ls!()
        |> Enum.map(&Path.join(dir, &1))
        |> Enum.find_value(fn file ->
          with true <- String.ends_with?(file, ".json"),
               {:ok, bytes} <- File.read(file),
               {:ok, %{"pid" => ^pid, "status" => "idle"}} <- JSON.decode(bytes),
               do: {:ok, file},
               else: (_ -> nil)
        end)
      end)

    file
  end

  test "with no Inlet the box is not read, and the stop is refused", ctx do
    sessions = sessions(ctx, inlet: nil)
    assert {:ok, %{pid: pid}} = Sessions.start(sessions, "alpha", ctx.account, ctx.launch)
    {:ok, _} = screen(ctx, &match?(%{state: :idle, box: :empty}, &1))

    assert {:refused, {:unread, :no_inlet}} =
             Sessions.stop(sessions, "alpha", press: @press, for: :refresh)

    assert alive?(pid)
    assert status(ctx) == "running"
  end
end
