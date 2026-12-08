defmodule CodingAgentFramework.SessionsFirstRunTest do
  @moduledoc """
  A new account's onboarding screens (F-499, `Dialog.tla`'s Rule with `FirstRunKinds`): the
  theme picker and the security notes, which 2.1.322 draws before the trust dialog. The
  operator's rule presses each one's selected default in any folder, so no person waits on
  them. Over a real `Sessions`, `Inlet`, `Acts`, dtach and tmux, with the screen stand-in
  drawing the captured screens.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Inlet, ScreenStandIn, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.{Agents, Dialog}

  setup {SessionsSetup, :sessions}

  setup ctx do
    see = scaled(2_000)
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: see})
    {:ok, agents} = Agents.open(Path.join(ctx.dir, "caf.db"), "test")

    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
      )

    opts = ctx.opts ++ [inlet: inlet, look: 50, acts: acts]
    spec = Supervisor.child_spec({Sessions, opts}, id: make_ref(), restart: :temporary)
    sessions = start_supervised!(spec)
    {:ok, agents: agents, acts: acts, sessions: sessions}
  end

  defp launch(ctx, dialogs) do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: dialogs)
    SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
  end

  # RulePasses: a folder no rule names for trust still has its onboarding pressed, each screen
  # by its default with Enter alone, one act each by the framework; the start then runs.
  test "the theme picker and the security notes pass with no person", ctx do
    launch = launch(ctx, [:theme, :security_notes])

    assert {:ok, _} = Sessions.start(ctx.sessions, "alpha", ctx.account, launch)
    assert %{status: "running", trust: nil} = Agents.get(ctx.agents, "alpha")
    assert ScreenStandIn.onboarding(ctx.dir) == ["theme", "security_notes"]

    # The press's answer comes back as a message, which may be after the start's.
    sent = fn -> {:ok, Dialog.answers(Agents.get(ctx.agents, "alpha"))} end

    assert {:ok,
            %{
              theme: %{label: "Dark mode", mark: "sent"},
              security_notes: %{label: "Press Enter to continue…", mark: "sent"}
            }} = await(sent, &Enum.all?(&1, fn {_, answer} -> answer.mark == "sent" end))

    acts = settled_acts(ctx.acts, "alpha", 2)

    assert Enum.map(acts, &JSON.decode!(&1.state)["dialog"]) |> Enum.sort() ==
             ["security_notes", "theme"]

    for act <- acts do
      assert %{actor: "framework", outcome: "verified", detail: detail} = act
      assert detail =~ "operator_rule" and detail =~ "first_run"
    end
  end

  # OnlyAsked: the rule names the onboarding screens and nothing else here, so the trust dialog
  # of a folder it does not name still waits on a person after them.
  test "past the onboarding, the trust dialog of another folder waits on a person", ctx do
    launch = launch(ctx, [:theme, :security_notes, :trust])

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(ctx.sessions, "beta", ctx.account, launch)

    assert ScreenStandIn.onboarding(ctx.dir) == ["theme", "security_notes"]
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
    assert %{status: "dialog"} = Agents.get(ctx.agents, "beta")
  end

  defp settled_acts(acts, name, count) do
    {:ok, rows} =
      await(fn ->
        with {:ok, rows} <- Acts.rows(acts, act: "answer_startup", target: name),
             true <- length(rows) == count,
             true <- Enum.all?(rows, &(&1.status == "settled")) do
          {:ok, rows}
        else
          _ -> nil
        end
      end)

    rows
  end
end
