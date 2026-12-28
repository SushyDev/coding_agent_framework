defmodule CodingAgentFramework.PromptsEqualCallsTest do
  @moduledoc """
  A menu's card in the inbox while the session's calls are posted (F-1011, `Menu.tla`'s `OnRead`,
  `RefusedOnce` and `FreshCard`), over a real `Intake` whose callback passes every call, as most
  calls that draw a menu are. The screen stand-in draws the menu on a real tmux pane. The inbox
  shows one card at most at every read.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Grants, Inlet, Intake, Mailbox, Prompts, ScreenStandIn}
  alias CodingAgentFramework.{Sessions, SessionsSetup, Watch}
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}

  setup ctx do
    db = Path.join(ctx.dir, "caf.db")
    pass = [pre_tool_use: fn _ -> :pass end, notify: fn _ -> :ok end]
    intake = start_supervised!({Intake, [db: db, host: "test"] ++ pass})
    inlet = start_supervised!({Inlet, tmux: ctx.server})
    # A look comes only when the test asks for one.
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
    {:ok, intake: intake, sessions: sessions, prompts: prompts, agents: agents, session: session}
  end

  test "a subagent that posts other calls all the time gets no press refused", ctx do
    [_, two, _] = ScreenStandIn.menu()
    card = card_since(ctx, call(ctx, "ls"))

    me = self()
    subagent = Task.async(fn -> work(ctx, me, 1) end)
    assert_receive :working, scaled(5_000)

    looked(ctx)
    assert cards(ctx) == [card]
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, card, two, "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == two

    send(subagent.pid, :stop)
    # It posted on while the press went.
    assert Task.await(subagent, scaled(5_000)) > 20
  end

  test "an equal call refuses the press, and one fresh card takes the card's place", ctx do
    [yes, two, _] = ScreenStandIn.menu()
    card = card_since(ctx, call(ctx, "ls"))
    call(ctx, "pwd")
    equal = call(ctx, "ls")
    # A card's id has the time it opened, and the setup's clock moves only when told.
    Agent.update(ctx.clock, &(&1 + 1_000))

    # The inbox is read all the while the press is made.
    press = Task.async(fn -> Prompts.answer(ctx.prompts, card, yes, "sam") end)
    assert {:refused, :another_menu} = read_until(ctx, press)
    assert ScreenStandIn.menu_answer(ctx.dir) == nil

    fresh = card_since(ctx, equal)
    assert fresh != card
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, card, yes, "sam")
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, fresh, two, "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == two
  end

  # Posts a call as a session's hook does, and returns its row's id once `Intake` passed it.
  defp call(ctx, command, fields \\ %{}) do
    body = %{
      "hook_event_name" => "PreToolUse",
      "session_id" => ctx.session,
      "tool_use_id" => "call-#{System.unique_integer([:positive])}",
      "tool_name" => "Bash",
      "tool_input" => %{"command" => command}
    }

    body = JSON.encode!(Map.merge(body, fields))
    assert {:ok, {:held, id, ref, wait}} = Intake.post(ctx.intake, "work", body)

    receive do
      {^ref, :release} -> id
    after
      wait -> flunk("the call was not passed")
    end
  end

  # A subagent's calls, no two alike, until it is told to stop; answers how many it posted.
  defp work(ctx, test, n) do
    call(ctx, "echo #{n}", %{"agent_id" => "sub-1"})
    if n == 20, do: send(test, :working)

    receive do
      :stop -> n
    after
      0 -> work(ctx, test, n + 1)
    end
  end

  # The inbox's card, once it is of a read of the pane made after row `id` was written.
  defp card_since(ctx, id) do
    {:ok, card} =
      await(fn ->
        looked(ctx)

        case Agents.menu(Agents.get(ctx.agents, "alpha")) do
          %{"place" => [_, read], "at" => at} when read >= id -> {:ok, "dialog:alpha:#{at}:menu"}
          other -> other
        end
      end)

    assert cards(ctx) == [card]
    card
  end

  # Asks for a look at the pane, and waits until it has ended.
  defp looked(ctx) do
    send(ctx.sessions, :look)
    {:ok, _} = await(fn -> if state_of(ctx.sessions).menus == %{}, do: {:ok, :looked} end)
  end

  defp cards(ctx) do
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    {:ok, prompts} = Prompts.read(ctx.prompts)
    ids = Enum.map(prompts, & &1.id)
    assert length(ids) <= 1
    ids
  end

  # Reads the inbox until the press has answered, and returns its answer.
  defp read_until(ctx, press) do
    cards(ctx)

    case Task.yield(press, scaled(10)) do
      {:ok, answer} -> answer
      nil -> read_until(ctx, press)
    end
  end
end
