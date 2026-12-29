defmodule CodingAgentFramework.PromptsCutMenuTest do
  @moduledoc """
  The card of a permission menu taller than its pane, and its press (F-1014, `Menu.tla`'s `Tall`),
  over a real `Intake` and a real tmux pane of few rows. The screen stand-in draws the menu of a long
  command, so the pane shows only its end, and two commands that differ at their start look the same.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Grants, Inlet, Intake, Mailbox, Prompts, ScreenStandIn}
  alias CodingAgentFramework.{Sessions, SessionsSetup, Tmux, Watch}
  alias CodingAgentFramework.Sessions.Agents

  @release "2.1.322"
  @rows 24
  @tail Enum.map_join(1..60, "\n", &"echo line #{&1}")
  @one "touch one\n" <> @tail
  @two "touch two\n" <> @tail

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

    menu = [permission: {:command, @one}]
    claude = ScreenStandIn.write!(ctx.dir, @release, stand_in_idle(), menu)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    assert {:ok, _} = Sessions.start(sessions, "alpha", ctx.account, launch)
    {:ok, agents} = Agents.open(db, "test")
    session = Agents.get(agents, "alpha").session_id

    ctx =
      Map.merge(ctx, %{intake: intake, sessions: sessions, prompts: prompts, session: session})

    resize(ctx, @rows, @one)
    {:ok, Map.take(ctx, [:intake, :sessions, :prompts, :session])}
  end

  test "a card with the one stored text is whole, and its Yes goes", ctx do
    call(ctx, "t1", @one)
    request(ctx, @one)
    card = card(ctx, &("Yes" in &1.options))
    assert card.text =~ "command: " <> String.replace(@one, "\n", "\n  ")
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, card.id, "Yes", "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == "Yes"
  end

  test "the card comes before its text, says so, and gets it in place", ctx do
    call(ctx, "t1", @one)
    early = card(ctx, & &1)
    assert early.options == ["No", "esc"]
    assert early.text =~ "The text of its call is not known"
    refute early.text =~ "touch one"
    assert {:refused, {:withheld, _}} = Prompts.answer(ctx.prompts, early.id, "Yes", "sam")

    Agent.update(ctx.clock, &(&1 + 1_000))
    request(ctx, @one)
    late = card(ctx, &("Yes" in &1.options))
    assert late.id == early.id
    assert late.text =~ "touch one"
    assert ScreenStandIn.menu_answer(ctx.dir) == nil
  end

  test "a Yes to the first call's card never answers the next, whose menu looks the same", ctx do
    call(ctx, "t1", @one)
    request(ctx, @one)
    old = card(ctx, &("Yes" in &1.options))

    # A person answers the first at the terminal, whose pane is smaller, and the next one is drawn.
    post(ctx, "PostToolUse", %{"tool_use_id" => "t1"})
    call(ctx, "t2", @two)
    request(ctx, @two)
    resize(ctx, @rows, @two)
    Agent.update(ctx.clock, &(&1 + 1_000))

    assert {:refused, :another_menu} = Prompts.answer(ctx.prompts, old.id, "Yes", "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == nil

    fresh = card(ctx, &(&1.id != old.id and "Yes" in &1.options))
    assert fresh.text =~ "touch two"
    assert {:refused, :settled} = Prompts.answer(ctx.prompts, old.id, "Yes", "sam")
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, fresh.id, "Yes", "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == "Yes"
  end

  test "a pane that shrank since the card's read takes no Yes until it is read again", ctx do
    call(ctx, "t1", @one)
    request(ctx, @one)
    card = card(ctx, &("Yes" in &1.options))
    resize(ctx, @rows - 4, @one)

    assert {:refused, {:screen, _}} = Prompts.answer(ctx.prompts, card.id, "Yes", "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == nil

    # The same call's menu, so the same card. A look that finds the store busy leaves the old rows,
    # and a press of those sends no key, so the next look is awaited.
    pressed = fn ->
      looked(ctx)
      assert [%{id: id}] = cards(ctx)
      assert id == card.id
      Prompts.answer(ctx.prompts, id, "Yes", "sam")
    end

    assert {:ok, :sent} = await(pressed)
  end

  test "of two calls that may be the menu's none takes a Yes, and a No goes", ctx do
    call(ctx, "t1", @one)
    call(ctx, "t2", @two)
    request(ctx, @one)
    request(ctx, @two)
    card = card(ctx, &(&1.text =~ "More than one call may be this menu's"))
    assert card.options == ["No", "esc"]
    assert {:refused, {:withheld, _}} = Prompts.answer(ctx.prompts, card.id, "Yes", "sam")
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, card.id, "No", "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == "No"
  end

  # F-1011: the call never runs and posts nothing more, so the press alone says that it has ended.
  test "a No to the card of one call ends that call for later reads", ctx do
    call(ctx, "t1", @one)
    request(ctx, @one)
    card = card(ctx, &("Yes" in &1.options))
    assert open(ctx) == ["t1"]
    assert {:ok, :sent} = Prompts.answer(ctx.prompts, card.id, "No", "sam")

    # The mark is written after the answer, and counts for a read that began at a later row.
    assert {:ok, :ended} =
             await(fn ->
               call(ctx, "later-#{System.unique_integer([:positive])}", @two)
               if "t1" not in open(ctx), do: {:ok, :ended}
             end)
  end

  test "a No to a card is refused once a call it was not read with may be the menu's", ctx do
    call(ctx, "t1", @one)
    request(ctx, @one)
    card = card(ctx, &("Yes" in &1.options))
    call(ctx, "t2", @two)

    for choice <- ["No", "esc"] do
      looked = card(ctx, & &1)
      call(ctx, "more-#{choice}", @two)
      assert {:refused, :another_menu} = Prompts.answer(ctx.prompts, looked.id, choice, "sam")
      Agent.update(ctx.clock, &(&1 + 1_000))
    end

    assert {:refused, :settled} = Prompts.answer(ctx.prompts, card.id, "No", "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == nil
  end

  # A delivery reads the menu too, so none opens it again.
  test "a look at a cut menu closes the unreadable prompt", ctx do
    call(ctx, "t1", @one)
    assert {:ok, :opened} = Sessions.unreadable(ctx.sessions, "alpha")

    # A look that finds the store busy leaves both for the next one.
    {:ok, _} =
      await(fn ->
        looked(ctx)
        Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
        {:ok, prompts} = Prompts.read(ctx.prompts)
        if Enum.map(prompts, & &1.kind) == ["dialog"], do: {:ok, :closed}, else: prompts
      end)

    assert {:ok, :opened} = Sessions.unreadable(ctx.sessions, "alpha")
  end

  # The calls of the session that no post and no press has ended yet, by their `tool_use_id`.
  defp open(ctx) do
    {:ok, db} = Intake.Table.open(Path.join(ctx.dir, "caf.db"))
    calls = Intake.Table.not_ended(db, "test", "work", ctx.session, Intake.Table.last_id(db))
    Enum.map(calls, & &1.tool_use_id)
  end

  # Posts as a session's hook does. A held call is passed at once.
  defp post(ctx, event, fields) do
    body = %{"hook_event_name" => event, "session_id" => ctx.session, "prompt_id" => "p1"}
    body = Map.merge(body, %{"tool_name" => "Bash", "tool_input" => %{"command" => @one}})

    case Intake.post(ctx.intake, "work", JSON.encode!(Map.merge(body, fields))) do
      {:ok, {:held, _id, ref, wait}} -> assert_receive {^ref, :release}, wait
      {:ok, _} -> :ok
    end
  end

  defp call(ctx, id, command),
    do: post(ctx, "PreToolUse", %{"tool_use_id" => id, "tool_input" => %{"command" => command}})

  defp request(ctx, command),
    do: post(ctx, "PermissionRequest", %{"tool_input" => %{"command" => command}})

  # The one card of the inbox once `wanted` says that it is the one, a look at each try.
  defp card(ctx, wanted) do
    {:ok, card} =
      await(fn ->
        looked(ctx)

        case cards(ctx) do
          [card] -> if wanted.(card), do: {:ok, card}, else: {:not_yet, card}
          none -> none
        end
      end)

    card
  end

  defp looked(ctx) do
    send(ctx.sessions, :look)
    {:ok, _} = await(fn -> if state_of(ctx.sessions).menus == %{}, do: {:ok, :quiet} end)
  end

  defp cards(ctx) do
    Prompts.cue(ctx.prompts, %{topic: "sessions:test"})
    {:ok, prompts} = Prompts.read(ctx.prompts)
    assert length(prompts) <= 1
    prompts
  end

  # Gives the pane `rows` rows, the stand-in's menu asking about `command`, and waits until it is
  # drawn whole. Another command is drawn at another size first, so what the pane showed before
  # is never taken for the new drawing.
  defp resize(ctx, rows, command) do
    drawn(ctx, rows - 2, @tail <> "\nresizing", &(&1 =~ "resizing"))
    drawn(ctx, rows, command, &(not (&1 =~ "resizing")))
  end

  # The menu's last line is the rule with the session's name, which the stand-in draws apart.
  defp drawn(ctx, rows, command, wanted) do
    :ok = ScreenStandIn.ask_command!(ctx.dir, @release, command)
    {:ok, [%{pane: pane}]} = Tmux.list_panes(ctx.server)
    {:ok, %{width: width}} = Tmux.capture(ctx.server, pane, "alpha")
    assert {:ok, :resized} = Tmux.resize_pane(ctx.server, pane, "alpha", {width, rows})

    {:ok, _} =
      await(fn ->
        {:ok, %{text: text}} = Tmux.capture(ctx.server, pane, "alpha")
        whole = text =~ ~r/Esc to cancel[^\n]*\n[^\n]*─[^\n]*\s*\z/
        if whole and wanted.(text), do: {:ok, :drawn}, else: text
      end)
  end
end
