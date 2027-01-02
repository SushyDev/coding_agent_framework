defmodule CodingAgentFramework.SessionsForcedDialogTest do
  @moduledoc """
  The operator's forced end of a session at a dialog (F-1092, `StopClaim.tla`'s ForcedStops,
  NoCutTurn and DialogIsForced), over a real `Sessions`, `Inlet`, `Registry`, dtach and tmux, with
  the screen stand-in for Claude Code. Its session file says `waiting`, as 2.1.358's does.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Inlet, Screen, ScreenStandIn, Sessions, SessionsSetup, Tmux}
  alias CodingAgentFramework.Sessions.Table

  @release "2.1.322"

  setup {SessionsSetup, :sessions}

  setup ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    opts = ctx.opts ++ [inlet: inlet, look: 50]
    spec = Supervisor.child_spec({Sessions, opts}, id: :dialog, restart: :temporary)
    {:ok, sessions: start_supervised!(spec)}
  end

  # The stand-in written with `stand_in` and started as `alpha`; its pid.
  defp start(ctx, stand_in, screen \\ nil) do
    claude = ScreenStandIn.write!(ctx.dir, @release, stand_in_idle(), stand_in)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.delete(:prompt)
    launch = Keyword.put(launch, :claude, if(screen, do: on(ctx, claude, screen), else: claude))
    assert {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, "alpha", ctx.account, launch)
    pid
  end

  defp on(ctx, claude, screen) do
    wrapper = Path.join(ctx.dir, "claude-#{screen}")
    File.write!(wrapper, "#!#{program!(:bash)}\nexec #{claude} --screen #{screen} \"$@\"\n")
    File.chmod!(wrapper, 0o755)
    wrapper
  end

  # The pane as `Screen` reads it, once `ready?` holds of it.
  defp screen(ctx, ready?) do
    await(fn ->
      with {:ok, panes} <- Tmux.list_panes(ctx.server),
           %{pane: pane} <- Enum.find(panes, &match?(%{tag: "alpha"}, &1)),
           {:ok, %{text: text}} <- Tmux.capture(ctx.server, pane, "alpha"),
           reading = Screen.read(text, @release),
           true <- ready?.(reading),
           do: {:ok, reading}
    end)
  end

  # The session file says `fields` from now on, as Claude Code writes it: renamed into place.
  defp says!(ctx, pid, fields) do
    path = Path.join([ctx.account.config_dir, "sessions", "#{pid}.json"])

    {:ok, json} =
      await(fn ->
        with {:ok, bytes} <- File.read(path),
             {:ok, %{"status" => _} = json} <- JSON.decode(bytes),
             do: {:ok, json}
      end)

    File.write!(path <> ".tmp", JSON.encode!(Map.merge(json, fields)))
    File.rename!(path <> ".tmp", path)
  end

  # Every stop but the operator's forced end is refused at a dialog, and the session runs on.
  defp refused_unforced(ctx, pid) do
    for opts <- [[], [for: :move], [for: :refresh], [for: :move, force: true]] do
      assert {:refused, {:not_idle, "waiting"}} =
               Sessions.stop(ctx.sessions, "alpha", [press: ctx.press] ++ opts)
    end

    assert {:refused, {:not_idle, "waiting"}} =
             Sessions.end_main(ctx.sessions, "alpha", press: ctx.press)

    assert alive?(pid)
    assert Table.get(ctx.table, "test", "alpha").status == "running"
  end

  # No key reached the dialog, so it got no answer.
  defp unanswered(ctx) do
    assert ScreenStandIn.menu_answer(ctx.dir) == nil
    assert ScreenStandIn.escapes(ctx.dir) == 0
  end

  test "a forced end at a dialog the framework reads ends it, and no other stop does", ctx do
    pid = start(ctx, [], :ask)
    {:ok, {:ok, %{state: state}}} = screen(ctx, &match?({:ok, %{state: _}}, &1))
    refute match?({:unknown, _}, state)
    refused_unforced(ctx, pid)

    assert {:ok, {:stopped, %{session_file: "waiting", waiting_for: "dialog open", cut: cut}}} =
             Sessions.stop(ctx.sessions, "alpha", press: ctx.press, force: true)

    assert cut =~ "any tool, subagent or background command"
    refute alive?(pid)
    assert Table.get(ctx.table, "test", "alpha").status == "stopped"
    unanswered(ctx)
  end

  test "a forced end of a main at a dialog the framework can't read ends it", ctx do
    pid = start(ctx, unknown_dialog: true)
    {:ok, _} = screen(ctx, &unread?/1)
    says!(ctx, pid, %{"status" => "waiting", "waitingFor" => "permission prompt"})
    refused_unforced(ctx, pid)

    assert {:ok, {:ended, %{session_file: "waiting", waiting_for: "permission prompt"}}} =
             Sessions.end_main(ctx.sessions, "alpha", press: ctx.press, force: true)

    refute alive?(pid)
    assert Table.get(ctx.table, "test", "alpha").status == "ended"
    unanswered(ctx)
  end

  # `busy` and `shell` say that something runs, so a forced end cuts neither. A file with no
  # `waitingFor` is answered as it is.
  test "a forced end is refused while the file says busy or shell, and ends it at waiting", ctx do
    pid = start(ctx, [])

    for status <- ["busy", "shell"] do
      says!(ctx, pid, %{"status" => status})

      assert {:refused, {:not_idle, ^status}} =
               Sessions.stop(ctx.sessions, "alpha", press: ctx.press, force: true)

      assert alive?(pid)
    end

    says!(ctx, pid, %{"status" => "waiting"})

    assert {:ok, {:stopped, %{session_file: "waiting", waiting_for: nil}}} =
             Sessions.stop(ctx.sessions, "alpha", press: ctx.press, force: true)

    refute alive?(pid)
  end

  defp unread?({:unknown, _}), do: true
  defp unread?({:ok, %{state: {:unknown, _}}}), do: true
  defp unread?(_reading), do: false
end
