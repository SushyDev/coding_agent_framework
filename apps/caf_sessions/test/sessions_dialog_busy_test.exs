defmodule CodingAgentFramework.SessionsDialogBusyTest do
  @moduledoc """
  A dialog's answer when the store is busy (F-792, `Dialog.tla`'s busy store), over a real
  `Sessions`, `Inlet`, `Acts`, dtach and tmux, with the screen stand-in drawing the trust dialog.
  Another connection holds a file's write lock, as on a loaded host. The look runs only when the
  test sends it, so each test decides when an owed message is sent again. Each test names the
  `Dialog.tla` step or rule it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Inlet, ScreenStandIn, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.Sessions.Agents

  # The press bound a press's caller holds (F-828); the tree gives each caller the Inlet's.
  @press 60_000

  @moduletag :capture_log

  @trust "Yes, I trust this folder"

  setup {SessionsSetup, :sessions}

  setup ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust])
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    {:ok, agents} = Agents.open(Path.join(ctx.dir, "caf.db"), "test")
    acts_db = Path.join(ctx.dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "t", host: "test", instance: "a"})

    {:ok,
     inlet: inlet,
     launch: launch,
     agents: agents,
     acts: acts,
     acts_db: acts_db,
     db: Path.join(ctx.dir, "caf.db"),
     opts: ctx.opts ++ [inlet: inlet, acts: acts, look: 600_000]}
  end

  # TakeUnmarked and FreeOwed: the claim is made, its mark meets the busy store, and the claim
  # is freed as a refusal's. Nothing was pressed, so the dialog may be answered again.
  test "a mark that meets the busy store presses nothing and frees its claim", ctx do
    sessions = on_trust(ctx)
    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))

    try do
      assert {:unknown, :store_busy} =
               Sessions.answer_dialog(sessions, "alpha", :trust, @trust, press: @press)

      assert {:ok, [%{outcome: "failed"}]} =
               await(fn -> answers(ctx, "failed") end, scaled(10_000))
    after
      Store.let_go(held)
    end

    refute File.exists?(Path.join(ctx.dir, "trusted"))
    assert %{answers: answers} = Agents.dialog(Agents.get(ctx.agents, "alpha"))
    assert answers == %{}

    assert {:ok, :sent} = Sessions.answer_dialog(sessions, "alpha", :trust, @trust, press: @press)
    assert File.exists?(Path.join(ctx.dir, "trusted"))
  end

  # Pressed with the store busy: the press's answer is a fact once its task ends, so the caller
  # is told at once. The mark and the act's answer are owed, and the row reads `pressing`.
  test "a press's caller is told at once, and its mark is written once the store is free", ctx do
    sessions = on_trust(ctx)
    {answer, held} = pressed_on_busy(ctx, sessions)

    assert {:ok, :sent} = Task.await(answer, scaled(30_000))
    assert {:ok, owed} = owed(sessions)
    assert Enum.any?(owed, &match?({:press_marked, %{name: "alpha"}, {:ok, :sent}}, &1))
    assert {:ok, _} = marked(ctx, "pressing")

    :ok = Store.let_go(held)
    send(sessions, :look)
    assert {:ok, _} = await(fn -> marked(ctx, "sent") end, scaled(10_000))

    assert {:ok, [%{outcome: "verified"}]} =
             await(fn -> answers(ctx, "verified") end, scaled(10_000))

    assert %{owed: []} = :sys.get_state(sessions, scaled(10_000))
  end

  # Restart between the reply and the mark: the row still reads `pressing`, so the restart cuts
  # it, and its act is settled unknown. The mark names that act, so adopt never frees it as
  # unmarked: a free would let it be pressed again. The press went, so the start may go on
  # before the next answer: that answer is refused as cut, or as no longer on the dialog. In
  # both cases the stand-in took one press and `Acts` holds one.
  test "a restart between a press's reply and its mark leaves the press cut", ctx do
    sessions = on_trust(ctx)
    {answer, held} = pressed_on_busy(ctx, sessions)
    assert {:ok, :sent} = Task.await(answer, scaled(30_000))
    assert {:ok, _} = owed(sessions)

    Process.exit(sessions, :kill)
    :ok = Store.let_go(held)
    second = sessions(ctx)

    # The cut is read from `Acts`: the row's dialog, with its mark, is gone once the start goes on.
    assert {:ok, :adopted} = await(fn -> adopted(second) end, scaled(20_000))
    assert {:ok, [cut]} = Acts.rows(ctx.acts, act: "answer_startup")
    assert %{status: "settled", outcome: "unknown", reason: "cut"} = cut

    assert {:refused, why} =
             Sessions.answer_dialog(second, "alpha", :trust, @trust, press: @press)

    assert why in [{:answered, "cut"}, {:not_on_dialog, "running"}]
    assert ScreenStandIn.dialog_keys(ctx.dir) == ["down", "enter"]
    assert {:ok, [^cut]} = Acts.rows(ctx.acts, act: "answer_startup")
  end

  # Adopt and UnmarkedFreed: a claim whose owed free a restart lost, on the very state the next
  # answer takes, is freed by the next life's adopt, by its id. Adopt met `Acts`' busy store
  # first, so it was owed, and it frees the claim once the look sends it again.
  test "a claim no mark names, left by a restart, is freed at adopt", ctx do
    first = on_trust(ctx)
    row = Agents.get(ctx.agents, "alpha")
    Process.exit(first, :kill)
    {:ok, lost} = claim(ctx, row)

    assert {:ok, held} = await(fn -> Store.hold(ctx.acts_db) end, scaled(10_000))
    second = sessions(ctx)

    try do
      assert {:ok, owed} = owed(second)
      assert :unmarked in owed
      assert {:ok, %{status: "claimed"}} = Acts.get(ctx.acts, lost)
    after
      Store.let_go(held)
    end

    send(second, :look)
    assert {:ok, _} = await(fn -> outcome(ctx, lost, "failed") end, scaled(10_000))
    assert {:ok, :sent} = Sessions.answer_dialog(second, "alpha", :trust, @trust, press: @press)
  end

  # EndPress with the exit answer already claimed (its free still owed): the press would be
  # refused, so the end sends SIGTERM, as for a marked one (EndEnds).
  test "a stop whose exit answer is claimed ends the process by SIGTERM", ctx do
    sessions = on_trust(ctx)
    {:ok, _} = claim(ctx, Agents.get(ctx.agents, "alpha"))

    assert {:ok, :stopped} = Sessions.stop(sessions, "alpha", press: @press)
    assert %{status: "stopped"} = Agents.get(ctx.agents, "alpha")
    refute File.exists?(Path.join(ctx.dir, "trusted"))
  end

  # The same when `Acts` is too busy to claim the exit answer; a person's answer then reads the
  # busy store, with nothing pressed.
  test "a stop whose exit answer Acts is too busy to claim ends the process by SIGTERM", ctx do
    sessions = on_trust(ctx)
    assert {:ok, held} = await(fn -> Store.hold(ctx.acts_db) end, scaled(10_000))

    try do
      assert {:unknown, :store_busy} =
               Sessions.answer_dialog(sessions, "alpha", :trust, @trust, press: @press)

      assert {:ok, :stopped} = Sessions.stop(sessions, "alpha", press: @press)
    after
      Store.let_go(held)
    end

    assert %{status: "stopped"} = Agents.get(ctx.agents, "alpha")
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
  end

  defp sessions(ctx) do
    spec =
      Supervisor.child_spec({Sessions, ctx.opts}, id: make_ref(), restart: :temporary)

    start_supervised!(spec)
  end

  defp on_trust(ctx) do
    sessions = sessions(ctx)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(sessions, "alpha", ctx.account, ctx.launch)

    sessions
  end

  # A person's press that waits on the held Inlet, past its mark, then the store held: the
  # press goes once the Inlet runs again, and its answer comes back on the busy store.
  defp pressed_on_busy(ctx, sessions) do
    :sys.suspend(ctx.inlet)

    answer =
      Task.async(fn ->
        Sessions.answer_dialog(sessions, "alpha", :trust, @trust, press: @press)
      end)

    assert {:ok, _} = await(fn -> marked(ctx, "pressing") end, scaled(30_000))
    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
    :sys.resume(ctx.inlet)
    {answer, held}
  end

  # A claim on the state the trust dialog's next answer takes, as a busy take leaves it.
  defp claim(ctx, row) do
    taken = %{start: row.started_at, dialog: :trust, mark: "none"}
    Acts.claim(ctx.acts, "person", "alpha", taken, :answer_startup)
  end

  defp owed(sessions) do
    await(
      fn ->
        case :sys.get_state(sessions, scaled(10_000)).owed do
          [] -> nil
          owed -> {:ok, owed}
        end
      end,
      scaled(20_000)
    )
  end

  # A loaded host's store may be busy as `Sessions` adopts. The adopt is then owed until the next
  # look, which these tests put off, so it is sent again here.
  defp adopted(sessions) do
    if :adopt in state_of(sessions).owed do
      send(sessions, :adopt)
      {:not_yet, :owed}
    else
      {:ok, :adopted}
    end
  end

  defp marked(ctx, mark) do
    case Agents.dialog(Agents.get(ctx.agents, "alpha")) do
      %{answers: %{trust: %{mark: ^mark}}} = d -> {:ok, d}
      other -> other
    end
  end

  defp answers(ctx, outcome) do
    case Acts.rows(ctx.acts, act: "answer_startup") do
      {:ok, [%{outcome: ^outcome}]} = ok -> ok
      _ -> nil
    end
  end

  defp outcome(ctx, id, outcome) do
    case Acts.get(ctx.acts, id) do
      {:ok, %{outcome: ^outcome}} = ok -> ok
      _ -> nil
    end
  end
end
