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
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    # A look comes only when the test asks for one.
    opts = Keyword.merge(ctx.opts, inlet: inlet, intake: intake, look: 3_600_000)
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

    menu = ctx[:menu] || [menu: true]
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), menu)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)
    {:ok, agents} = Agents.open(db, "test")
    session = Agents.get(agents, "alpha").session_id

    {:ok,
     inlet: inlet,
     intake: intake,
     sessions: sessions,
     prompts: prompts,
     agents: agents,
     session: session}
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

  # `Menu.tla`'s MarkRefused: the call never runs and posts nothing more. The other tests' menu has no
  # No, so it may be no call's, and a press on it marks none.
  @tag menu: [permission: true]
  test "a No to the menu of one call ends that call for later reads", ctx do
    card = card_since(ctx, call(ctx, "ls"))
    assert [refused] = open(ctx)
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, card, "No", "sam")

    # The mark is written after the answer, and counts for a read that began at a later row.
    assert {:ok, :ended} =
             await(fn ->
               call(ctx, "pwd")
               if refused not in open(ctx), do: {:ok, :ended}
             end)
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

  @mcp %{"tool_name" => "mcp__notes__add", "tool_input" => %{"text" => "one"}}
  @mcp_next %{"tool_name" => "mcp__notes__add", "tool_input" => %{"text" => "two"}}

  # A call that was denied or interrupted posts nothing more, so it may be the menu's for as long as
  # its session runs. The next call's card takes the first press all the same, also when that call is
  # posted while the pane is read. The number is how often the pane is then read.
  for {name, first, stop?, next, reads} <- [
        {"an MCP call denied, one more in the same turn", @mcp, false, @mcp_next, 2},
        {"an MCP call denied, one more in a later turn", @mcp, true, @mcp_next, 2},
        {"a Bash call interrupted, another command", %{}, true,
         %{"tool_input" => %{"command" => "pwd"}}, 1},
        {"a subagent's MCP call denied, then the main agent's",
         Map.put(@mcp, "agent_id", "sub-1"), false, @mcp_next, 2}
      ],
      during? <- [false, true] do
    @tag never_ran: {first, stop?, next, if(during?, do: reads, else: 1), during?}
    test "#{name}: the first press goes (posted during the read: #{during?})", ctx do
      {first, stop?, next, reads, during?} = ctx.never_ran
      quiet(ctx)
      call(ctx, "ls", first)
      stop = %{"hook_event_name" => "Stop", "session_id" => ctx.session}
      if stop?, do: Intake.post(ctx.intake, "work", JSON.encode!(stop))

      post = fn -> call(ctx, "ls", next) end
      unless during?, do: post.()
      at_each_read(ctx, if(during?, do: [post], else: []))
      looked(ctx)
      assert reads() == reads

      [card] = cards(ctx)
      [_, two, _] = ScreenStandIn.menu()
      assert {:ok, :sent} = Prompts.answer(ctx.prompts, card, two, "sam")
      assert ScreenStandIn.menu_answer(ctx.dir) == two
    end
  end

  test "a subagent's other calls posted while the pane is read cost no second read", ctx do
    quiet(ctx)
    call(ctx, "ls")
    at_each_read(ctx, [fn -> for n <- 1..20, do: call(ctx, "echo #{n}") end])
    looked(ctx)
    assert reads() == 1
    assert [_] = cards(ctx)
  end

  test "when both reads meet an equal call one card opens, and the next look mends it", ctx do
    [yes, two, _] = ScreenStandIn.menu()
    quiet(ctx)
    post = fn -> call(ctx, "ls", @mcp) end
    post.()
    at_each_read(ctx, [post, post])
    looked(ctx)
    assert reads() == 2
    [card] = cards(ctx)

    Agent.update(ctx.clock, &(&1 + 1_000))
    assert {:refused, :another_menu} = Prompts.answer(ctx.prompts, card, yes, "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == nil

    looked(ctx)
    [fresh] = cards(ctx)
    assert fresh != card
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, fresh, two, "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == two
  end

  # Tells the test of each read of the pane, and runs the next of `funs` as it reaches the Inlet: the
  # look has read the calls by then, and waits for the pane.
  defp at_each_read(ctx, funs) do
    me = self()

    note = fn
      funs, {:in, {:"$gen_call", _from, {{:look, _, _, _}, _, _}}}, _ ->
        send(me, :pane_read)
        {now, later} = Enum.split(funs, 1)
        Enum.each(now, & &1.())
        later

      funs, _event, _ ->
        funs
    end

    :ok = :sys.install(ctx.inlet, {note, funs})
  end

  # How often the pane was read since the last count.
  defp reads do
    receive do
      :pane_read -> 1 + reads()
    after
      0 -> 0
    end
  end

  # Posts a call as a session's hook does, and returns its row's id once `Intake` passed it.
  # The calls of the session that no post and no press has ended yet, by their `tool_use_id`.
  defp open(ctx) do
    {:ok, db} = Intake.Table.open(Path.join(ctx.dir, "caf.db"))
    calls = Intake.Table.not_ended(db, "test", "work", ctx.session, Intake.Table.last_id(db))
    Enum.map(calls, & &1.tool_use_id)
  end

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
    quiet(ctx)
  end

  # Waits until no look at the pane is under way.
  defp quiet(ctx) do
    {:ok, _} = await(fn -> if state_of(ctx.sessions).menus == %{}, do: {:ok, :quiet} end)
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
