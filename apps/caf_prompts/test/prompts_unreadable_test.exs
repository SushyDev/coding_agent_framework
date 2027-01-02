defmodule CodingAgentFramework.PromptsUnreadableTest do
  @moduledoc """
  The unreadable prompt (F-503c, `Inlet.tla`'s Open, Look, Way and End) over a real `Sessions`
  and `Inlet`, a real tmux server and real dtach sockets, and `ScreenStandIn` drawing 2.1.322's
  garbled pane (F-548's capture) in place of Claude Code. `Mailbox` opens the prompt at a typed
  write's unknown answer (`MailboxTypedTest`); here `Sessions.unreadable/3` opens it as that
  step does. The inbox lists it, tells a delegate's parent once, and takes its ways out.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Grants, Inlet, Intake, Mailbox, Prompts, ScreenStandIn}
  alias CodingAgentFramework.{Registry, Sessions, SessionsSetup, Tmux, Watch}

  setup {SessionsSetup, :sessions}

  setup ctx do
    me = self()
    db = Path.join(ctx.dir, "caf.db")
    cue = &send(me, {:cue, &1})
    intake = start_supervised!({Intake, db: db, host: "test", notify: cue})

    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"},
      %{name: "alpha", project: "app", parent: nil}
    ]

    mopts = [db: db, grants: Grants.new(fn -> tree end, operator: "operator")]
    mopts = mopts ++ [stream: ctx.stream, sessions_db: db, host: "test", notify: cue]
    mailbox = start_supervised!({Mailbox, mopts})
    {:ok, mtable} = Mailbox.Table.open(db)

    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    opts = Keyword.merge(ctx.opts, inlet: inlet, look: 50)
    spec = Supervisor.child_spec({Sessions, opts}, id: :looks, restart: :temporary)
    sessions = start_supervised!(spec)

    watch = start_supervised!({Watch, db: db, remedies: Watch.default_remedies(), notify: cue})
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t"})
    popts = [host: "test", intake: intake, intake_db: db, sessions: sessions, sessions_db: db]
    popts = popts ++ [mailbox: mailbox, mailbox_db: db, watch: watch, watch_db: db]
    popts = popts ++ [acts: acts, acts_db: db, notify: &send(me, {:prompts, &1})]

    {:ok, mtable: mtable, sessions: sessions, acts: acts, popts: popts}
  end

  defp prompts(ctx, extra \\ []),
    do: start_supervised!({Prompts, ctx.popts ++ extra})

  # The parent's interrupt of `d1` as MCP's tool takes it (`Acts.fix/6`).
  defp interrupt(delegates) do
    alias CodingAgentFramework.Delegates, as: Real

    %{
      state: fn -> Real.fix_state(delegates, "main", "d1") end,
      check: &Real.fix_check(:interrupt, &1),
      fix: &Real.fix(delegates, "main", "d1", :interrupt, &1)
    }
  end

  # A session whose stand-in draws `stand_in` (the garbled pane, or the unknown dialog), its
  # unreadable prompt opened as `Mailbox` opens it; its id once the inbox lists it.
  defp unreadable(ctx, prompts, name, stand_in, launch \\ []) do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), stand_in)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.merge([claude: claude] ++ launch)
    assert {:ok, _} = Sessions.start(ctx.sessions, name, ctx.account, launch)
    assert {:ok, :opened} = Sessions.unreadable(ctx.sessions, name)
    {:ok, [%{id: id}]} = listed(prompts, &match?([_], &1))
    id
  end

  # The inbox's unreadable prompts read until `done?` holds. A look of `Sessions` closes one,
  # which load lengthens.
  defp listed(prompts, done?) do
    await(
      fn ->
        Prompts.cue(prompts, %{topic: "sessions:test"})

        case Prompts.read(prompts, kind: "unreadable") do
          {:ok, ps} -> if done?.(ps), do: {:ok, ps}, else: ps
          other -> other
        end
      end,
      scaled(5_000)
    )
  end

  # OnePromptPerAgent: a second open keeps the first. A main session's prompt is listed in the
  # inbox beside its limit prompt, the app's one read of a main's prompts, and no one is told.
  test "a main's unreadable prompt opens once and is listed where its limit prompt is", ctx do
    prompts = prompts(ctx)
    id = unreadable(ctx, prompts, "alpha", garbled: true)
    assert {:ok, :open} = Sessions.unreadable(ctx.sessions, "alpha")

    assert {:ok, [p]} = Prompts.read(prompts, kind: "unreadable")
    assert %{id: ^id, agent: "alpha", parent: nil, status: "open", deadline: nil} = p
    assert id =~ ~r/^unreadable:alpha:\d+$/
    assert p.options == ~w(redraw interrupt end)
    assert p.text =~ "screen unreadable: the screen of alpha still reads unrecognized"

    # What Escape does to a waiting call (F-1014), the agent's own and a subagent's, as F-996's
    # note records it.
    assert p.text =~ "interrupt refuses the call it asks about"
    assert p.text =~ "the agent's own call, and its turn ends too"
    assert p.text =~ "a subagent's call, and only that call"

    asked = %{"until" => 9, "step" => "prompt", "window" => "five_hour", "away" => 9}
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "alpha", asked)
    Prompts.cue(prompts, %{topic: "sessions:test"})
    assert {:ok, ps} = Prompts.read(prompts, agent: "alpha")
    assert Enum.sort(Enum.map(ps, & &1.kind)) == ["limit", "unreadable"]
    assert for(%{kind: "prompt"} = r <- Mailbox.Table.rows(ctx.mtable), do: r) == []
  end

  # A delegate's prompt is told to its parent once, naming the prompt and its ways out.
  test "a delegate's unreadable prompt is told to its parent once, with its ways out", ctx do
    prompts = prompts(ctx)
    id = unreadable(ctx, prompts, "d1", [garbled: true], kind: :delegate, parent: "main")

    assert {:ok, [notice]} =
             await(
               fn ->
                 Prompts.cue(prompts, %{topic: "sessions:test"})
                 rows = for %{kind: "prompt"} = r <- Mailbox.Table.rows(ctx.mtable), do: r
                 if rows != [], do: {:ok, rows}, else: rows
               end,
               scaled(5_000)
             )

    # F-1069: the parent can redraw it, so this one wakes.
    assert %{from_agent: "d1", to_agent: "main", text: text, wake: 1} = notice
    assert text =~ "waiting on unreadable: screen unreadable"
    assert text =~ "(prompt #{id})"
    assert text =~ "interrupt (Escape, a person's only)"
    assert text =~ "interrupt refuses the call it asks about"
    assert text =~ "answer(agent: d1, request: #{id}, label: redraw)"
    assert text =~ "end(agent: d1)"
  end

  # Way, redraw: one key over the unrecognized read; a pane it mends closes the prompt.
  test "redraw sends one key; a mended pane closes the prompt", ctx do
    prompts = prompts(ctx)
    id = unreadable(ctx, prompts, "alpha", garbled: :mends)
    assert {:ok, :mended} = Prompts.answer(prompts, id, "redraw", "sam")
    assert ScreenStandIn.redraws(ctx.dir) == 1
    assert {:ok, []} = listed(prompts, &(&1 == []))
    assert {:refused, _} = Prompts.answer(prompts, id, "redraw", "sam")
    assert ScreenStandIn.redraws(ctx.dir) == 1
  end

  # Way, redraw: a pane its key leaves garbled has a new prompt in the old one's place.
  test "redraw over a pane that stays garbled opens a new prompt in the old one's place", ctx do
    prompts = prompts(ctx)
    id = unreadable(ctx, prompts, "alpha", garbled: true)
    assert {:unknown, {:screen, :unrecognized}} = Prompts.answer(prompts, id, "redraw", "sam")
    assert ScreenStandIn.redraws(ctx.dir) == 1
    assert {:ok, [%{id: other}]} = listed(prompts, &match?([%{id: other}] when other != id, &1))
    assert other =~ ~r/^unreadable:alpha:\d+$/
    assert {:refused, _} = Prompts.answer(prompts, id, "redraw", "sam")
    assert ScreenStandIn.redraws(ctx.dir) == 1
  end

  # Way, interrupt: Escape over the unrecognized read. It leaves an unknown dialog, which closes
  # the prompt; over a pane that stays garbled it ends the spell and closes the prompt too.
  test "interrupt sends Escape: it leaves an unknown dialog, or ends the spell", ctx do
    prompts = prompts(ctx)
    id = unreadable(ctx, prompts, "alpha", unknown_dialog: true)
    assert {:ok, :mended} = Prompts.answer(prompts, id, "interrupt", "sam")
    assert ScreenStandIn.escapes(ctx.dir) == 1
    assert {:ok, []} = listed(prompts, &(&1 == []))

    id = unreadable(ctx, prompts, "main", garbled: true)

    assert {:unknown, {:screen, :unrecognized}} =
             Prompts.answer(prompts, id, "interrupt", "sam")

    assert ScreenStandIn.escapes(ctx.dir) == 2
    assert {:ok, []} = listed(prompts, &(&1 == []))
    assert ScreenStandIn.redraws(ctx.dir) == 0
  end

  # Way, end, of a main session: the operator's end through `Mains`, here a stand-in that ends
  # the row through `Sessions` as `Mains.end_main/3` does. NoPromptForEnded: once the row ended
  # the inbox lists no prompt of it. A choice that is no way out is refused.
  test "end ends the agent, and an ended agent has no prompt", ctx do
    mains = start_supervised!({__MODULE__.Mains, ctx.sessions})
    prompts = prompts(ctx, mains: mains)
    id = unreadable(ctx, prompts, "alpha", garbled: true)
    assert {:refused, {:bad, :choice}} = Prompts.answer(prompts, id, "esc", "sam")
    assert {:ok, _} = Prompts.answer(prompts, id, "end", "operator")
    assert {:ok, []} = listed(prompts, &(&1 == []))
    assert {:refused, {:not_running, _}} = Sessions.unreadable(ctx.sessions, "alpha")
    assert ScreenStandIn.redraws(ctx.dir) == 0 and ScreenStandIn.escapes(ctx.dir) == 0
  end

  # F-561 (`Claim.tla`'s NoClaim): a person's end of a delegate claims the state it read, as the
  # `end` tool does. While its stop runs, a second end through the prompt and another act on
  # that state are refused `{:claimed, by}`, and only one stop reaches `Delegates`. F-569
  # (`DelegateClaim.tla`'s OneInFlight): so are the prompt's other ways out and the parent's
  # interrupt, which claim that one state too.
  test "an end through the prompt is claimed: a second end or act meanwhile is refused", ctx do
    delegates = start_supervised!({__MODULE__.Delegates, self()})
    prompts = prompts(ctx, delegates: delegates)
    id = unreadable(ctx, prompts, "d1", [garbled: true], kind: :delegate, parent: "main")

    first = Task.async(fn -> Prompts.answer(prompts, id, "end", "sam") end)
    assert_receive {:fixing, from, state}, scaled(5_000)

    assert {:refused, {:claimed, "sam"}} = Prompts.answer(prompts, id, "end", "kim")
    assert {:refused, {:claimed, "sam"}} = Prompts.answer(prompts, id, "interrupt", "kim")
    assert {:refused, {:claimed, "sam"}} = Prompts.answer(prompts, id, "redraw", "kim")
    by = interrupt(delegates)
    assert {:refused, {:claimed, "sam"}} = Acts.fix(ctx.acts, "main", "d1", "interrupt", by)
    assert {:refused, {:claimed, "sam"}} = Acts.claim(ctx.acts, "main", "d1", state, "resume")

    :ok = __MODULE__.Delegates.stopped(delegates, from)
    assert {:ok, :stopped} = Task.await(first, scaled(5_000))
    refute_received {:fixing, _, _}

    assert {:ok, [row]} = Acts.rows(ctx.acts, target: "d1", act: "end")
    assert %{actor: "sam", status: "settled", outcome: "verified"} = row
    assert {:refused, {:already_claimed, "sam"}} = Acts.claim(ctx.acts, "kim", "d1", state, "end")
  end

  # An end whose state another act holds acts on nothing and says so; the prompt stays open.
  test "an end through the prompt while another act holds the claim is refused", ctx do
    delegates = start_supervised!({__MODULE__.Delegates, self()})
    prompts = prompts(ctx, delegates: delegates)
    id = unreadable(ctx, prompts, "d1", [garbled: true], kind: :delegate, parent: "main")

    state = __MODULE__.Delegates.running()
    assert {:ok, _} = Acts.claim(ctx.acts, "main", "d1", state, "interrupt")
    assert {:refused, {:claimed, "main"}} = Prompts.answer(prompts, id, "end", "sam")
    refute_received {:fixing, _, _}
    assert {:ok, [%{id: ^id, status: "open"}]} = listed(prompts, &match?([_], &1))
  end

  # F-1095 (`Inlet.tla`'s LookUnread): the same card and ways out, with no message typed.
  test "a dialog with an unknown hint is asked about from the looks alone", ctx do
    prompts = prompts(ctx)
    stand_in = [permission: {:hint, "n to add a note"}]
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), stand_in)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    assert {:ok, _} = Sessions.start(ctx.sessions, "alpha", ctx.account, launch)
    {:ok, _} = Registry.read(ctx.registry)

    assert {:ok, [p]} = listed(prompts, &match?([_], &1))
    assert %{status: "open", options: ~w(redraw interrupt end)} = p
    assert p.text =~ "screen unreadable: the screen of alpha still reads unrecognized"
    assert ScreenStandIn.redraws(ctx.dir) == 0

    assert {:ok, :mended} = Prompts.answer(prompts, p.id, "interrupt", "sam")
    assert ScreenStandIn.menu_answer(ctx.dir) == "esc"
    assert {:ok, []} = listed(prompts, &(&1 == []))
  end

  # Look: the pane drawn whole again on its own closes the prompt, with no key from us.
  test "the prompt closes on its own once the pane reads again", ctx do
    prompts = prompts(ctx)
    id = unreadable(ctx, prompts, "alpha", garbled: true)
    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == "alpha" && &1.pane))
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:keys, ["C-o"]})
    assert {:ok, []} = listed(prompts, &(&1 == []))
    assert {:refused, _} = Prompts.answer(prompts, id, "redraw", "sam")
    assert ScreenStandIn.redraws(ctx.dir) == 0
  end

  defmodule Mains do
    @moduledoc "Answers `Mains.end_main/3`'s two calls by ending the row through `Sessions`."
    use GenServer

    # A stop's exit press bound, the tree's `press:` (F-828b). An outer module's attribute is
    # not visible here.
    @press 60_000

    def start_link(sessions), do: GenServer.start_link(__MODULE__, sessions)

    @impl true
    def init(sessions), do: {:ok, sessions}

    @impl true
    def handle_call(:end_wait, _from, sessions), do: {:reply, {:ok, 30_000}, sessions}

    def handle_call({:end_main, name, _force, _bound}, _from, sessions),
      do: {:reply, Sessions.end_main(sessions, name, press: @press), sessions}
  end

  defmodule Delegates do
    @moduledoc """
    Answers `Delegates.fix_state/3` and `fix/5` for one running delegate whose report was
    taken. A stop is held open, as the real one's runs in a task after its call returns, and
    announced to the test as `{:fixing, from, state}`. The state reads running until the
    test ends the stop with `stopped/2`.
    """
    use GenServer

    @doc "The state of the running delegate, as `fix_state/3` answers it."
    def running,
      do: %{status: "running", report: "taken", interactive: true, ended: false, offset: 1}

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @doc "Ends the stop held for `from`: the state reads finished, then the stop answers."
    def stopped(delegates, from), do: GenServer.call(delegates, {:stopped, from})

    @impl true
    def init(test), do: {:ok, {test, running()}}

    @impl true
    def handle_call({:fix_state, "main", "d1", _ends}, _from, {_, state} = s),
      do: {:reply, {:ok, state}, s}

    def handle_call({:fix, "main", "d1", _fix, state, _ends}, from, {test, state} = s) do
      send(test, {:fixing, from, state})
      {:noreply, s}
    end

    def handle_call({:stopped, stop}, _from, {test, state}) do
      GenServer.reply(stop, {:ok, :stopped})
      {:reply, :ok, {test, %{state | status: "finished", ended: true}}}
    end
  end
end
