defmodule CodingAgentFramework.PromptsUnseenCallTest do
  @moduledoc """
  A press while the call whose menu stands has no row yet: its post waited its whole deadline for a
  busy store, so its menu is drawn, and the row is still owed. The card is of an equal call before
  it (F-1031, `Menu.tla`'s `Owes`). The press is refused by name, the card stays, and a look opens no
  other.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Acts, Grants, Inlet, Intake, Mailbox, Prompts, ScreenStandIn, Store}
  alias CodingAgentFramework.{Sessions, SessionsSetup, Watch}
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}

  setup ctx do
    db = Path.join(ctx.dir, "caf.db")
    pass = [pre_tool_use: fn _ -> :pass end, notify: fn _ -> :ok end]
    # No repay runs in the test: the row stays owed.
    pass = pass ++ [tool_deadline: 3_000, repay: 600_000]
    pass = Keyword.merge(pass, Keyword.new(Map.take(ctx, [:owed_cap, :repay])))
    intake = start_supervised!({Intake, [db: db, host: "test"] ++ pass})
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    opts = Keyword.merge(ctx.opts, inlet: inlet, look: 3_600_000)
    spec = Supervisor.child_spec({Sessions, opts}, id: :dialogs, restart: :temporary)
    sessions = start_supervised!(spec)

    grants = Grants.new(fn -> [] end, operator: "operator")
    mopts = [db: db, grants: grants, stream: ctx.stream, sessions_db: db, host: "test"]
    mailbox = start_supervised!({Mailbox, mopts})
    watch = start_supervised!({Watch, db: db, remedies: Watch.default_remedies()})
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t"})
    popts = [host: "test", intake: intake, intake_db: db, sessions: sessions, sessions_db: db]
    popts = popts ++ [mailbox: mailbox, mailbox_db: db, watch: watch, watch_db: db]
    prompts = start_supervised!({Prompts, popts ++ [acts: acts, acts_db: db, press: 60_000]})

    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), menu: true)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)
    {:ok, agents} = Agents.open(db, "test")
    session = Agents.get(agents, "alpha").session_id

    {:ok,
     db: db,
     intake: intake,
     sessions: sessions,
     prompts: prompts,
     agents: agents,
     session: session}
  end

  for held? <- [true, false] do
    @tag held?: held?
    test "a card is not pressed onto an equal call's menu (store held: #{held?})", ctx do
      [_, two, _] = ScreenStandIn.menu()
      assert {:ok, {:held, id, ref, wait}} = Intake.post(ctx.intake, "work", call(ctx, "c1"))
      assert_receive {^ref, :release}, wait
      card = card_since(ctx, id)

      {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
      assert {:ok, {:waiting, ref, wait}} = Intake.post(ctx.intake, "work", call(ctx, "c2"))
      assert_receive {^ref, :release}, wait
      unless ctx.held?, do: :ok = Store.let_go(held)

      answer = Prompts.answer(ctx.prompts, card, two, "sam")
      pressed = ScreenStandIn.menu_answer(ctx.dir)
      if ctx.held?, do: :ok = Store.let_go(held)
      assert pressed == nil, "the key went to a call nobody saw: #{inspect({answer, pressed})}"

      if not ctx.held? do
        assert answer == {:refused, :store_busy}
        assert looked(ctx) == [card]

        # Its row is written: the card's menu is another call's now.
        repay = fn -> send(ctx.intake, :repay) end
        repaid = fn -> {:ok, state_of(ctx.intake).owed} end
        assert {:ok, []} = await_cued(ctx.intake, repay, repaid, &(&1 == []), scaled(10_000))
        assert {:refused, :another_menu} = Prompts.answer(ctx.prompts, card, two, "sam")
      end
    end
  end

  # No owed write is kept, so the row of a call that waited its deadline is dropped.
  # `Intake` takes the store as busy for one `repay:`, and the Stop is to be written.
  @tag owed_cap: 0, repay: 100
  test "a call whose row was dropped refuses the press until its turn has ended", ctx do
    [_, two, _] = ScreenStandIn.menu()
    assert {:ok, {:held, id, ref, wait}} = Intake.post(ctx.intake, "work", call(ctx, "c1"))
    assert_receive {^ref, :release}, wait
    card = card_since(ctx, id)

    {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
    assert {:ok, {:waiting, ref, wait}} = Intake.post(ctx.intake, "work", call(ctx, "c2"))
    assert_receive {^ref, :release}, wait
    :ok = Store.let_go(held)

    assert {:refused, :call_not_stored} = Prompts.answer(ctx.prompts, card, two, "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == nil
    assert looked(ctx) == [card]

    stop = %{"hook_event_name" => "Stop", "session_id" => ctx.session, "prompt_id" => "p1"}

    # Until `Intake` takes the store as free again, this write is dropped too.
    post = fn -> Intake.post(ctx.intake, "work", JSON.encode!(stop)) end
    assert {:ok, :stored} = await(post, &(&1 == :stored), scaled(10_000))
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, card, two, "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == two
  end

  test "a file nobody can read refuses the press, with one error for its looks", ctx do
    [_, two, _] = ScreenStandIn.menu()
    assert {:ok, {:held, id, ref, wait}} = Intake.post(ctx.intake, "work", call(ctx, "c1"))
    assert_receive {^ref, :release}, wait
    card = card_since(ctx, id)
    File.write!(Intake.OwedCalls.path(ctx.db, "test"), "[{")

    log =
      capture_log(fn ->
        assert looked(ctx) == [card]
        assert looked(ctx) == [card]
        assert {:refused, :store_busy} = Prompts.answer(ctx.prompts, card, two, "sam")
      end)

    assert ScreenStandIn.menu_answer(ctx.dir) == nil
    assert [_, _] = String.split(log, "Sessions can't read the calls whose rows are owed")
  end

  defp call(ctx, id) do
    JSON.encode!(%{
      "hook_event_name" => "PreToolUse",
      "session_id" => ctx.session,
      "tool_use_id" => id,
      "prompt_id" => "p1",
      "tool_name" => "Bash",
      "tool_input" => %{"command" => "ls"}
    })
  end

  # The cards' ids after one more look at the pane.
  defp looked(ctx) do
    %{menus: %{}} = state_of(ctx.sessions)
    send(ctx.sessions, :look)
    {:ok, _} = await(fn -> if state_of(ctx.sessions).menus == %{}, do: {:ok, :quiet} end)
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    {:ok, cards} = Prompts.read(ctx.prompts)
    Enum.map(cards, & &1.id)
  end

  defp card_since(ctx, id) do
    {:ok, card} =
      await(fn ->
        send(ctx.sessions, :look)
        {:ok, _} = await(fn -> if state_of(ctx.sessions).menus == %{}, do: {:ok, :quiet} end)

        case Agents.menu(Agents.get(ctx.agents, "alpha")) do
          %{"place" => [_, read], "at" => at} when read >= id -> {:ok, "dialog:alpha:#{at}:menu"}
          other -> other
        end
      end)

    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    assert {:ok, [%{id: ^card}]} = Prompts.read(ctx.prompts)
    card
  end
end
