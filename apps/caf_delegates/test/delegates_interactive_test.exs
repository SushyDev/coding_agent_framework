defmodule CodingAgentFramework.DelegatesInteractiveTest.NoWaiter do
  @moduledoc false
  # Plays `Intake` with no waiter held: the brief goes by launch, and the report waits.
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:waiter?, _account, _session}, _from, s), do: {:reply, {:ok, false}, s}
end

defmodule CodingAgentFramework.DelegatesInteractiveTest.HeldCut do
  @moduledoc false
  # Plays `Mailbox` for a settle's walk (F-622): every call goes to the real `Mailbox` but
  # `launch_lost`, the call a cut start's step makes, which it refuses itself, so that row stays
  # as it is. Armed with a name, it holds that name's call and tells the test, which releases it.
  use GenServer

  def start_link({mailbox, test}), do: GenServer.start_link(__MODULE__, {mailbox, test})

  def arm(standin, name), do: GenServer.call(standin, {:arm, name})
  def release(standin), do: GenServer.call(standin, :release)

  @impl true
  def init({mailbox, test}), do: {:ok, %{mailbox: mailbox, test: test, hold: nil, held: nil}}

  @impl true
  def handle_call({:arm, name}, _from, s), do: {:reply, :ok, %{s | hold: name}}

  def handle_call(:release, _from, s) do
    GenServer.reply(s.held, {:refused, :stand_in})
    {:reply, :ok, %{s | held: nil}}
  end

  def handle_call({:launch_lost, name, _deadline}, from, %{hold: name} = s) do
    send(s.test, {:holding, name})
    {:noreply, %{s | hold: nil, held: from}}
  end

  def handle_call({:launch_lost, _name, _deadline}, _from, s),
    do: {:reply, {:refused, :stand_in}, s}

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}
end

defmodule CodingAgentFramework.DelegatesInteractiveTest.HeldNotice do
  @moduledoc false
  # Plays `Mailbox` for a row's step (F-842): every call and cast goes to the real `Mailbox` but
  # the first notice of a turn of its own, which it holds unanswered, never passes on, and names
  # to the test. So that turn is stored only by a later call.
  use GenServer

  def start_link({mailbox, test}), do: GenServer.start_link(__MODULE__, {mailbox, test})

  @impl true
  def init({mailbox, test}), do: {:ok, %{mailbox: mailbox, test: test, held: nil}}

  @impl true
  def handle_call({:notify, _, _, "turn:" <> _ = key, _, _, _, _, _}, from, %{held: nil} = s) do
    send(s.test, {:holding, key})
    {:noreply, %{s | held: from}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveTest.LateMarkMailbox do
  @moduledoc false
  # Plays a `Mailbox` that has not marked the row of an end yet, though its turn may be over
  # (F-975): until `mark/1` it answers each notice's row with the status it was started with, and
  # it counts those asks. Every other request goes to the real `Mailbox`.
  use GenServer

  def start_link({mailbox, status}), do: GenServer.start_link(__MODULE__, {mailbox, status})
  def mark(standin), do: GenServer.call(standin, :mark)
  def asks(standin), do: GenServer.call(standin, :asks)

  @impl true
  def init({mailbox, status}),
    do: {:ok, %{mailbox: mailbox, status: status, marked: false, asks: 0}}

  @impl true
  def handle_call(:mark, _from, s), do: {:reply, :ok, %{s | marked: true}}
  def handle_call(:asks, _from, s), do: {:reply, s.asks, s}

  def handle_call(request, _from, s) do
    answer = GenServer.call(s.mailbox, request, 30_000)
    ask? = is_tuple(request) and elem(request, 0) == :notices
    s = if ask?, do: update_in(s.asks, &(&1 + 1)), else: s
    {:reply, if(ask? and not s.marked, do: unmarked(answer, s.status), else: answer), s}
  end

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end

  defp unmarked({:ok, rows}, status), do: {:ok, Enum.map(rows, &%{&1 | status: status})}
  defp unmarked(unread, _status), do: unread
end

defmodule CodingAgentFramework.DelegatesInteractiveTest.NotTakenStall do
  @moduledoc false
  # Plays `Mailbox` for a stall notice (F-860b): every call and cast goes to the real `Mailbox`
  # but the first stall notice, which it answers with `answer`, stores nothing for, and names
  # to the test. A later one passes on.
  use GenServer

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({mailbox, test, answer}),
    do: {:ok, %{mailbox: mailbox, test: test, answer: answer, refused: false}}

  @impl true
  def handle_call(
        {:notify, _, _, "stall:" <> _ = key, _, _, _, _, _},
        _from,
        %{refused: false} = s
      ) do
    send(s.test, {:not_taken, key})
    {:reply, s.answer, %{s | refused: true}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveTest.Hold do
  @moduledoc false
  # Plays a server (`Mailbox`, `Sessions`) for the idle pass (F-627): every call goes to the real
  # one in a task of its own, so a slow call holds no other, and every cast goes as it is. Armed
  # with a test of a request, it holds the first call that passes it and tells the test, which
  # releases it to the real server. Told to lose a request's answer, it answers `{:unknown, :lost}`
  # to each that passes the test, `:sent` to the real server first or `:unsent`.
  use GenServer

  def start_link({server, test}), do: GenServer.start_link(__MODULE__, {server, test})

  def lose(standin, wanted, how), do: GenServer.call(standin, {:hold_lose, {wanted, how}})
  def arm(standin, wanted), do: GenServer.call(standin, {:hold_arm, wanted})
  def release(standin), do: GenServer.call(standin, :hold_release)

  @impl true
  def init({server, test}),
    do:
      {:ok, %{server: server, test: test, wanted: nil, held: nil, lost: {fn _ -> false end, nil}}}

  @impl true
  def handle_call({:hold_arm, wanted}, _from, s), do: {:reply, :ok, %{s | wanted: wanted}}

  def handle_call({:hold_lose, lost}, _from, s), do: {:reply, :ok, %{s | lost: lost}}

  def handle_call(:hold_release, _from, %{held: {request, from}} = s) do
    pass(s.server, request, from)
    {:reply, :ok, %{s | held: nil}}
  end

  def handle_call(request, from, s) do
    {lost, how} = s.lost

    cond do
      s.wanted && s.wanted.(request) ->
        send(s.test, {:holding, request})
        {:noreply, %{s | wanted: nil, held: {request, from}}}

      lost.(request) and how == :unsent ->
        {:reply, {:unknown, :lost}, s}

      lost.(request) ->
        lose_answer(s.server, request, from)
        {:noreply, s}

      true ->
        pass(s.server, request, from)
        {:noreply, s}
    end
  end

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.server, request)
    {:noreply, s}
  end

  defp pass(server, request, from),
    do: Task.start(fn -> GenServer.reply(from, GenServer.call(server, request, 120_000)) end)

  defp lose_answer(server, request, from) do
    Task.start(fn ->
      GenServer.call(server, request, 120_000)
      GenServer.reply(from, {:unknown, :lost})
    end)
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveTest.Waits do
  @moduledoc false
  # Plays `Runs.Open.agent/3` for a delegate's runs (F-877, F-918): it answers `waits` as set, and
  # tells the test of each ask.
  use GenServer

  def start_link({test, waits}), do: GenServer.start_link(__MODULE__, {test, waits})
  def set(standin, waits), do: GenServer.call(standin, {:set, waits})
  def agent(standin, name, ms), do: GenServer.call(standin, {:agent, name}, ms)

  @impl true
  def init({test, waits}), do: {:ok, %{test: test, waits: waits}}

  @impl true
  def handle_call({:set, waits}, _from, s), do: {:reply, :ok, %{s | waits: waits}}

  def handle_call({:agent, name}, _from, s) do
    send(s.test, {:asked, name})
    {:reply, s.waits, s}
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveTest.Held do
  @moduledoc false
  # Plays `Intake` with a waiter held: each text handed to it goes to the test, which writes the
  # lines Claude Code 2.1.322 writes for it (`WaiterStandIn.take/4`).
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  @impl true
  def init(test), do: {:ok, test}

  @impl true
  def handle_call({:waiter?, _account, _session}, _from, test), do: {:reply, {:ok, true}, test}

  def handle_call({:deliver, _account, _session, text}, _from, test) do
    send(test, {:waiter, text})
    {:reply, {:ok, :sent}, test}
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveTest.PlaceLost do
  @moduledoc false
  # Plays a `Transcripts` that has no place of any session, and whose places are gone once it
  # answered a session's row: the last read a step makes before its second look at the place.
  use GenServer

  def start_link(reader), do: GenServer.start_link(__MODULE__, reader)

  @impl true
  def init(reader) do
    table = :ets.new(CodingAgentFramework.Transcripts.Offsets, [:set, :protected])
    # What `Transcripts.interval/1` answers, which a `Delegates` reads at its start.
    true = :ets.insert(table, {:interval, 3_600_000})
    {:ok, %{reader: reader, table: table}}
  end

  @impl true
  def handle_call({:by, _deadline, request} = call, _from, s) do
    answer = GenServer.call(s.reader, call)
    lost? = s.table != nil and is_tuple(request) and elem(request, 0) == :session
    if lost?, do: :ets.delete(s.table)
    {:reply, answer, if(lost?, do: %{s | table: nil}, else: s)}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.reader, request), s}
end

defmodule CodingAgentFramework.DelegatesInteractiveTest do
  @moduledoc """
  An interactive delegate (`interactive: true`, F-137) over a real `Sessions`, `Inlet`,
  `Registry`, `Transcripts` and `Mailbox`, real dtach and tmux, a real git repository in this
  test's own directory, and the screen stand-in for Claude Code, which draws 2.1.322's trust
  dialog first, which the operator's rule presses in the delegate's worktree (F-286). The test
  writes the transcript lines Claude Code would. Each test names the
  `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Acts, Delegates, Grants, Holder, Inlet, Intake, Mailbox}
  alias CodingAgentFramework.{Scheduler, ScreenStandIn, WaiterStandIn}
  alias CodingAgentFramework.{Registry, Sessions, SessionsSetup, Tmux, Transcripts, Usage}
  alias CodingAgentFramework.Transcripts.Fold
  alias CodingAgentFramework.Delegates.{Table, Turn}
  alias CodingAgentFramework.Sessions.{Agents, Dialog}
  alias CodingAgentFramework.Sessions.Turn, as: SessionsTurn

  setup {SessionsSetup, :sessions}

  setup ctx do
    repo = Path.join(ctx.dir, "repo")
    git!(ctx, ["init", "-q", "-b", "main", repo])
    commit = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"]
    git!(ctx, commit ++ ["--allow-empty"])

    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, file} = Accounts.usage_file(accounts, "work")
    File.mkdir_p!(Path.dirname(file))
    week = %{"seven_day" => %{"used_percentage" => 25, "resets_at" => 4_000_000_000}}
    File.write!(file, JSON.encode!(%{"rate_limits" => week}))
    db = Path.join(ctx.dir, "caf.db")
    usage = start_supervised!({Usage, accounts: accounts, host: "test", db: db})
    {:ok, _} = Usage.read(usage)

    transcripts =
      start_supervised!(
        {Transcripts, programs: programs(), accounts: ["work"], db: db, interval: 3_600_000}
      )

    # A Sessions whose app answers no dialog: the trust dialog of the delegate's worktree is the
    # operator's rule's, which the framework presses (F-286).
    inlet = start_supervised!({Inlet, tmux: ctx.server})
    trusting = ctx.opts ++ [inlet: inlet]
    sessions = start_supervised!(Supervisor.child_spec({Sessions, trusting}, id: :trusting))

    project = %{
      name: "app",
      repo: repo,
      trunk: "main",
      remote: nil,
      setup: [],
      setup_timeout: 10_000,
      env: %{"HOME" => ctx.dir},
      branches: ~r/\Aunit\//,
      cap: 1
    }

    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), trust: true)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.take([:env, :tool_timeout])

    {:ok, agents} = Agents.open(db, "test")
    tree = fn -> [%{name: "main", project: "app", parent: nil} | Agents.read_tree(agents)] end

    mopts = [
      db: db,
      grants: Grants.new(tree),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      intake: start_supervised!(CodingAgentFramework.DelegatesInteractiveTest.NoWaiter),
      transcripts: transcripts,
      accounts: accounts
    ]

    # The new tables are made while Stream is quiet; `Delegates`' own open then finds them.
    {mailbox, intake, dtable} =
      quiet_stream(ctx, fn ->
        mailbox = start_supervised!(mailbox_spec(mopts))
        intake = start_supervised!({Intake, db: db, host: "test"})
        {:ok, dtable} = Table.open(db)
        {mailbox, intake, dtable}
      end)

    opts = [
      host: "test",
      db: db,
      sessions_db: db,
      sessions: sessions,
      stream: ctx.stream,
      usage: usage,
      accounts: accounts,
      transcripts: transcripts,
      registry: ctx.registry,
      mailbox: mailbox,
      launch: [claude: claude] ++ launch,
      clock: fn -> Agent.get(ctx.clock, & &1) end,
      projects: %{"app" => project},
      inlet: inlet,
      press: ctx.press,
      intake: intake,
      intake_db: db
    ]

    delegates = start_supervised!(Supervisor.child_spec({Delegates, opts}, restart: :temporary))

    {:ok,
     delegates: delegates,
     dopts: opts,
     dtable: dtable,
     agents: agents,
     mailbox: mailbox,
     accounts: accounts,
     intake: opts[:intake],
     mopts: mopts}
  end

  @wake "<task-notification>\n<status>completed</status>\n</task-notification>"

  # F-137's new-3: a parent's fixes reach an interactive delegate as they reach a main session.
  # Its permission request is the PermissionRequest Intake holds, and the answer goes there;
  # its interrupt is Escape through the Inlet, which presses nothing while no turn runs.
  test "a parent's answer and interrupt reach an interactive delegate", ctx do
    assert {:ok, %{name: name, session_id: sid}} =
             Delegates.start_delegate(
               ctx.delegates,
               "main",
               "app",
               "unit/two",
               "opus",
               "Review it.",
               interactive: true
             )

    {:ok, _} = await(fn -> if ScreenStandIn.prompts(ctx.dir) != [], do: {:ok, 1} end)
    {:ok, %{held: []}} = Delegates.fix_state(ctx.delegates, "main", name)

    body = %{"hook_event_name" => "PermissionRequest", "session_id" => sid, "tool_use_id" => "t1"}
    me = self()

    hold =
      Task.async(fn ->
        # The holder, as `Intake.Plug` is: it writes the decision, then says so.
        {:ok, {:held, held, ref, _wait}} = Intake.post(ctx.intake, "work", JSON.encode!(body))
        send(me, :held)

        receive do
          {^ref, {:decision, text}} ->
            Intake.written(ctx.intake, held, ref)
            {:decision, text}
        after
          10_000 -> :none
        end
      end)

    assert_receive :held, scaled(5_000)
    assert {:ok, %{held: [id]} = state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:refused, {:not_held, "0"}} =
             Delegates.fix(ctx.delegates, "main", name, {:answer, "0", "allow"}, state)

    assert {:ok, :sent} =
             Delegates.fix(ctx.delegates, "main", name, {:answer, id, "allow"}, state)

    assert {:decision, decision} = Task.await(hold, scaled(5_000))
    assert decision =~ "allow"

    # The answer moved its state: a fix of the old one acts nothing.
    assert {:refused, {:moved, _}} = Delegates.fix(ctx.delegates, "main", name, :interrupt, state)
    {:ok, now} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:refused, {:screen, %{state: :idle}}} =
             Delegates.fix(ctx.delegates, "main", name, :interrupt, now)
  end

  # F-294; Team.tla's FixActs and InterruptRetryOpen, as a main session's (F-270): an interrupt
  # whose Escape reached a screen that went on running moves no hook event, yet once its claim
  # settled the next one is a new state. The claims are taken and settled as `MCP`'s fix does.
  test "an interactive delegate's second interrupt is claimed once the first settled", ctx do
    Process.exit(ctx.delegates, :kill)
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle())
    wrapper = Path.join(ctx.dir, "claude-stubborn")
    run = "exec #{claude} --screen running --ignore-escapes 1 \"$@\"\n"
    File.write!(wrapper, "#!#{program!(:bash)}\n" <> run)
    File.chmod!(wrapper, 0o755)

    acts =
      start_supervised!(
        {Acts,
         db: Path.join(ctx.dir, "acts.db"),
         start_id: "s1",
         host: "test",
         instance: "t",
         clock: ctx.dopts[:clock]}
      )

    launch = Keyword.put(ctx.dopts[:launch], :claude, wrapper)
    opts = Keyword.merge(ctx.dopts, launch: launch, acts: acts)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)

    # As `MCP`'s `act/5` settles a fix: acted unless refused, and a refused one's state let go.
    settle = fn id, outcome ->
      acted = not match?({:refused, _}, outcome)

      {:ok, _} =
        Acts.settle(acts, id, :not_verified, answer: outcome, acted: acted, free: not acted)
    end

    assert {:ok, %{name: name}} =
             Delegates.start_delegate(delegates, "main", "app", "unit/two", "opus", "Review it.",
               interactive: true
             )

    assert {:ok, %{interrupted: nil} = first} =
             Delegates.fix_state(delegates, "main", name)

    # The first: the key goes, and the screen goes on running.
    {:ok, one} = Acts.claim(acts, "main", name, first, :interrupt)

    # While it is under way the state is the same, and a second claim of it is refused.
    assert {:ok, ^first} = Delegates.fix_state(delegates, "main", name)
    assert {:refused, {:claimed, "main"}} = Acts.claim(acts, "main", name, first, :interrupt)

    assert {:unknown, {:still_running, _}} =
             Delegates.fix(delegates, "main", name, :interrupt, first)

    assert File.read!(Path.join(ctx.dir, "escapes")) == "esc\n"
    refute File.exists?(Path.join(ctx.dir, "interrupted"))
    settle.(one, {:unknown, :still_running})

    # Settled, it moved the state: no hook event came, and the retry is claimed and acts. The
    # operator's claim of a state is the parent's: one claim per state, whoever takes it.
    assert {:refused, {:already_claimed, "main"}} =
             Acts.claim(acts, "operator", name, first, :interrupt)

    assert {:ok, %{interrupted: ^one} = second} =
             Delegates.fix_state(delegates, "main", name)

    assert second.offset == first.offset

    assert {:refused, {:moved, ^second}} =
             Delegates.fix(delegates, "main", name, :interrupt, first)

    {:ok, two} = Acts.claim(acts, "operator", name, second, :interrupt)
    assert {:ok, :sent} = Delegates.fix(delegates, "main", name, :interrupt, second)
    assert File.exists?(Path.join(ctx.dir, "interrupted"))
    settle.(two, {:ok, :sent})

    # The turn ended: the next is claimed on a new state and finds no turn, its claim let go.
    assert {:ok, %{interrupted: ^two} = third} =
             Delegates.fix_state(delegates, "main", name)

    {:ok, three} = Acts.claim(acts, "main", name, third, :interrupt)

    assert {:refused, {:screen, %{state: :idle}}} =
             Delegates.fix(delegates, "main", name, :interrupt, third)

    settle.(three, {:refused, :screen})
    assert File.read!(Path.join(ctx.dir, "escapes")) == "esc\n"

    # A claim let go moved nothing: the state is the same, and free for the next.
    assert {:ok, ^third} = Delegates.fix_state(delegates, "main", name)
    assert {:ok, _} = Acts.claim(acts, "main", name, third, :interrupt)
  end

  # StartAsked with the brief marked by launch, the start carrying it as its prompt, the trust
  # dialog of its worktree pressed by the operator's rule with no person (F-286); then
  # ReportAnswersTheBrief: the report is the reply of the turn the brief began, not a later
  # turn's, which a person's prompt gave.
  test "its brief is its start's prompt, and its report the reply to the brief", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(
               ctx.delegates,
               "main",
               "app",
               "unit/one",
               "opus",
               "Review it.",
               interactive: true
             )

    # Interactive: the terminal interface (role parent), a delegate of its parent.
    assert %{role: "parent", kind: "delegate", parent: "main", cwd: cwd} =
             Agents.get(ctx.agents, name)

    assert File.exists?(Path.join(ctx.dir, "trusted"))
    assert %{trust: "worktree"} = Agents.get(ctx.agents, name)

    # The press's answer may come back after the start's.
    assert {:ok, _} =
             await(fn ->
               case Dialog.answers(Agents.get(ctx.agents, name)) do
                 %{trust: %{mark: "sent"}} = sent -> {:ok, sent}
                 _ -> nil
               end
             end)

    text = "Review it.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    assert {:ok, %{kind: "brief", via: "launch"}} = brief(ctx, u)

    # Claude Code's lines: the brief's turn and its reply, then a person's turn and its reply.
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, cwd, sid)

    before = %{"type" => "summary", "summary" => "A line before the brief."}

    lines(path, [
      before,
      user(text),
      reply("m1", "Done."),
      user("And something else?"),
      reply("m2", "Other.")
    ])

    # Its turn was read ended, closed by the next, its process still running (F-202).
    assert {:ok, %{status: "finished", text: "Done.", report: "taken", taken_by: "turn_end"}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    # F-137's new-4: the brief's marked line, once found, is read from its offset.
    at = byte_size(JSON.encode!(before)) + 1
    assert %{{^sid, ^u} => ^at} = state_of(ctx.delegates).marks

    assert {:ok, %{status: "delivered"}} = brief(ctx, u)
    assert {:ok, %{kind: "reply", from: ^name, to: "main"}} = Mailbox.answer_to(ctx.mailbox, u)
  end

  # F-914, `Reply.tla`'s ReportArrives: Claude Code compacts in the brief's turn and goes on. The
  # summary's line, which quotes the brief, begins no turn. The second delegate's lines are first
  # read by a new `Delegates`, over a row an older one left running with nothing found.
  test "a delegate that compacted in its brief's turn has its report delivered", ctx do
    # Room for the second delegate: the first may still read busy after its report.
    projects = ctx.dopts[:projects]
    projects = %{projects | "app" => %{projects["app"] | cap: 2}}
    dopts = Keyword.put(ctx.dopts, :projects, projects)
    ctx = restart_with(ctx, dopts)
    {path, id} = running(ctx, "unit/one", 1)
    brief = "Look.\n\n[delivery #{Table.get(ctx.dtable, id).brief_uuid}]"
    lines(path, compacted(brief) ++ [reply("m9", "Done."), turn_end()])
    taken? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{text: "Done.", brief_uuid: u}} = cue_until(ctx, id, taken?)

    assert {:ok, %{kind: "reply", to: "main"}} = Mailbox.answer_to(ctx.mailbox, u)

    {path, id} = running(ctx, "unit/two", 1)
    :ok = :sys.suspend(ctx.delegates)
    brief = "Look.\n\n[delivery #{Table.get(ctx.dtable, id).brief_uuid}]"
    lines(path, compacted(brief) ++ [reply("m9", "Done too."), turn_end()])
    assert %{status: "running", place: nil} = Table.get(ctx.dtable, id)
    ctx = restart_with(ctx, dopts)
    assert {:ok, %{text: "Done too.", brief_uuid: u}} = cue_until(ctx, id, taken?)
    assert {:ok, %{kind: "reply", to: "main"}} = Mailbox.answer_to(ctx.mailbox, u)
  end

  # F-269, `Delegate.tla`'s ReportTurnEnded: the report's turn started a background command
  # that runs on, so its session file reads `shell`. Claude Code writes the reply and its Stop
  # hooks' summary, and the report waits while the turn may still run: a stop is refused at
  # once, the report not yet taken. Then it writes its turn-end line, posts `Stop` and, about
  # 3 s later, a `SubagentStop`; the turn-end line ends the turn whatever the file reads.
  test "a report turn whose background command runs on is taken at its turn-end line", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    shell!(ctx, sid)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    summary = %{"type" => "system", "subtype" => "stop_hook_summary", "hookCount" => 3}
    lines(path, [user(text), reply("m1", "Built."), summary])

    # The settle found the brief's line and read the reply, and took no report.
    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    state_of(ctx.delegates)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    # F-454: a running row passes the check; the act reads the reply not yet taken and refuses.
    assert :ok = Delegates.fix_check(:end, state)

    assert {:refused, {:report, "none", %{why: "turn", turn: "background"}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    lines(path, [%{"type" => "system", "subtype" => "turn_duration", "durationMs" => 4_000}])

    for {event, extra} <- [{"Stop", %{}}, {"SubagentStop", %{"agent_id" => "bg-1"}}] do
      body = Map.merge(%{"hook_event_name" => event, "session_id" => sid}, extra)
      assert {:ok, _} = Intake.post(ctx.intake, "work", JSON.encode!(body))
    end

    assert {:ok, %{text: "Built.", report: "taken", taken_by: "turn_end"}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    assert {:ok, %{kind: "reply", from: ^name, to: "main"}} = Mailbox.answer_to(ctx.mailbox, u)
  end

  # F-543, `Delegate.tla`'s ReportReady and NoReportFromOpenTurn: the brief's turn started a
  # background command and ended, waiting on it, with its turn-end line. That turn is not the
  # report. The command's end began a turn of the chain, which started a second command and
  # ended waiting too; the second command's end began the turn whose reply is the report.
  # F-673, `Watchdog.tla`'s NothingOnOpenTurn: a turn that ended with work open sends the parent
  # nothing, before the report or after it, and the report goes as before (ReportSent).
  test "a turn that ended with background work open sends nothing; the report comes after",
       ctx do
    {id, name, u, path} = open_turn(ctx)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).open_work, id), do: {:ok, true}
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert turn_notices(ctx) == []
    input = %{"command" => "mix dialyzer", "run_in_background" => true}
    call = %{"type" => "tool_use", "id" => "tu-2", "name" => "Bash", "input" => input}
    result = %{"type" => "tool_result", "tool_use_id" => "tu-2", "content" => "Started."}

    lines(path, [
      user(task_done("b-1", "tu-1")),
      %{"type" => "assistant", "message" => %{"id" => "m2", "content" => [call]}},
      %{
        "type" => "user",
        "toolUseResult" => %{"backgroundTaskId" => "b-2"},
        "message" => %{"content" => [result]}
      },
      Map.put(reply("m3", "Tests pass; dialyzer runs."), "uuid", "r-wait-2"),
      turn_end(),
      user(task_done("b-2", "tu-2")),
      Map.put(reply("m4", "All 12 tests pass. Report: done."), "uuid", "r-report"),
      turn_end()
    ])

    assert {:ok, %{text: "All 12 tests pass. Report: done.", taken_by: "turn_end"}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    assert {:ok, %{kind: "reply", from: ^name, to: "main"}} = Mailbox.answer_to(ctx.mailbox, u)
    # The chain's second waiting turn is not told as a turn of its own after the report.
    assert {:ok, []} = told_after_read(ctx, path, 0)
  end

  # F-543, `Delegate.tla`'s OpenBound: the command never ends, so no turn closes the chain. Past
  # `open_bound:` from the first read of that turn, the row is settled with the framework's
  # notice, which names the open work and holds the last reply, never as the report.
  test "a chain open past its bound is settled with a notice, never as the report", ctx do
    {id, name, _u, _path} = open_turn(ctx)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).open_work, id), do: {:ok, true}
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    Agent.update(ctx.clock, &(&1 + 14_400_000))

    assert {:ok, %{taken_by: "open_work", text: text}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    assert text =~ "Delegate #{name} has no report: its turn ended with background work"
    assert text =~ "(mix test)"
    assert text =~ "which is not a report:\n\nThe suite is still running"
    # F-673: the waiting turn told the parent nothing.
    assert turn_notices(ctx) == []
  end

  # F-543: its process gone while the work its turn left open ran, no turn will close the chain:
  # the row is settled at once with the notice, never with the waiting turn's reply as report.
  test "a process gone with background work open is settled with a notice", ctx do
    {id, name, _u, _path} = open_turn(ctx)
    settled!(ctx, name)
    assert {:ok, _} = Sessions.stop(ctx.dopts[:sessions], name, press: @press)

    # F-981: a caller that asks before a settle reads the end is told so too.
    assert {:ok, %{open: [_ | _], reply: reply, gone: true}} =
             Delegates.open_work(ctx.delegates, "main", name)

    assert reply =~ "The suite is still running"

    assert {:ok, %{taken_by: "open_work", text: text}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    assert text =~ "its process is gone while background work it started was still open"
    assert text =~ "The suite is still running; I'll continue when it ends."
  end

  # F-641, `Delegate.tla`'s StopTakes and EndTakesReport. The brief's turn ended with its reply
  # and the session file reads idle, but no walk has read the report yet (no cue came). The
  # parent's stop was refused `{:report, "none"}` until a walk did; now it takes the report
  # itself and ends the delegate at once. Its agent row ends once the report is delivered.
  test "a parent's stop takes a report the walk has not read, and ends the delegate", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    # The start's answer cues this process (F-620) before the call answers, and that cue's walk
    # would take the report if it ran after the reply below, as it can on a loaded host. The
    # state read runs it first; no other walk comes before the parent's stop (no cue is sent).
    :sys.get_state(ctx.delegates, scaled(30_000))
    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)
    lines(path, [reply("m1", "Done: all green."), turn_end()])

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, :report_taken}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert %{status: "finished", report: "taken", taken_by: "turn_end", text: "Done: all green."} =
             Table.get(ctx.dtable, id)

    assert {:ok, %{kind: "reply", from: ^name, to: "main"}} = Mailbox.answer_to(ctx.mailbox, u)
    assert {:ok, _} = await(fn -> if Agents.free?(Agents.get(ctx.agents, name)), do: {:ok, 1} end)

    # A cue reads the row again: it is not resumed, and its report stays as the stop took it.
    cue_read(ctx)
    state_of(ctx.delegates)
    assert %{status: "finished", report: "taken", resumes: 0} = Table.get(ctx.dtable, id)
  end

  # F-943, `Delegate.tla`'s AbsorbedReports. The brief's turn leaves work open, a person writes,
  # and the work ends inside the person's turn. That turn's end closes the chain: the report has
  # the chain's last reply and that turn's, and a later chat is no part of it.
  for kind <- [:command, :subagent] do
    test "a #{kind} that ends in a person's turn brings the report at that turn's end", ctx do
      {id, name, u, path} = open_turn(ctx, unquote(kind))
      open_seen(ctx, id)

      # A person's turn that ends with the work still open closes nothing.
      lines(path, [user("How far?"), reply("m2", "Half way."), turn_end()])
      for _ <- 1..3, do: cue_read(ctx)
      state_of(ctx.delegates)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

      queued = %{"type" => "queued_command", "prompt" => task_done("b-1", "tu-1")}

      lines(path, [
        user("Is it green?"),
        %{"type" => "attachment", "attachment" => queued},
        reply("m3", "Green: all 12 tests pass."),
        turn_end(),
        user("Thanks."),
        reply("m4", "You are welcome."),
        turn_end()
      ])

      assert {:ok, %{taken_by: "turn_end", text: text}} =
               cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

      assert text ==
               "Its last reply to its brief:\n\n" <>
                 "The suite is still running; I'll continue when it ends.\n\n" <>
                 "Its work then ended in a turn that another message began. That turn's reply:" <>
                 "\n\nGreen: all 12 tests pass."

      assert {:ok, %{kind: "reply", from: ^name, to: "main"}} =
               Mailbox.answer_to(ctx.mailbox, u)

      assert turn_notices(ctx) == []
    end
  end

  # F-943: a row an earlier build settled at the bound, its transcript as above. It stays as it
  # is: no second report, and the turn that would now close its chain is told nowhere.
  test "a row settled before the closing turn counted gets no second report", ctx do
    {id, _name, u, path} = open_turn(ctx)
    open_seen(ctx, id)
    Agent.update(ctx.clock, &(&1 + 14_400_000))

    assert {:ok, %{taken_by: "open_work", text: text} = row} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    {:ok, %{id: report}} = Mailbox.answer_to(ctx.mailbox, u)
    queued = %{"type" => "queued_command", "prompt" => task_done("b-1", "tu-1")}

    lines(path, [
      user("Is it green?"),
      %{"type" => "attachment", "attachment" => queued},
      reply("m2", "Green: all 12 tests pass."),
      turn_end()
    ])

    for _ <- 1..3, do: cue_read(ctx)
    state_of(ctx.delegates)
    assert %{text: ^text, taken_by: "open_work"} = Table.get(ctx.dtable, row.id)
    assert {:ok, %{id: ^report}} = Mailbox.answer_to(ctx.mailbox, u)
    assert turn_notices(ctx) == []
  end

  # F-960 (`Delegate.tla`'s ClosedWithNothingOpen): a delegate that waits only for a run reports
  # once, after the run has ended, with what it said about it. An idle notice is not told either.
  test "a report waits for a run, and is the reply to the run's end", ctx do
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]}, idle_bound: 60_000)
    held(ctx, w, ["run run-1"])
    Agent.update(ctx.clock, &(&1 + 18_000_000))
    held(ctx, w, ["run run-1"])
    assert idle_notices(ctx) == []

    # The stop is refused, and names what the report waits for.
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", w.name)

    assert {:refused, {:report, "none", %{why: "work", work: ["run run-1"]}}} =
             Delegates.fix(ctx.delegates, "main", w.name, :end, state)

    # Its end is told before its part forgets it, so between the two it is named by its row.
    m = told(ctx, w, "run:run-1:ended", "caf-run run-1: ended, exit 0")
    work(w, %{open: []})
    Agent.update(ctx.clock, &(&1 + 60_000))
    held(ctx, w, ["run run-1"])
    taken_in(ctx, w, m, :idle, [reply("m2", "Green: it landed."), turn_end()])

    assert %{taken_by: "turn_end", text: "Green: it landed."} = reported(ctx, w)
    assert idle_notices(ctx) == []
  end

  # `Delegate.tla`'s LastStands (Break_Delegate_GoneHolds): a waiter of its own read the end, so
  # no notice comes, and its last reply is the report.
  test "a run that ends with nothing to tell leaves the last reply as the report", ctx do
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]})
    held(ctx, w, ["run run-1"])
    work(w, %{open: []})
    Agent.update(ctx.clock, &(&1 + 60_000))
    assert %{taken_by: "turn_end", text: "It runs; I'll report."} = reported(ctx, w)
  end

  # `Delegate.tla`'s RerunCloses: the notice of a rerun begins a turn, and the run goes on.
  test "a rerun's notice closes nothing", ctx do
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]})
    held(ctx, w, ["run run-1"])
    m = told(ctx, w, "run:run-1:rerun", "caf-run run-1: rerun, rerun j-2")
    taken_in(ctx, w, m, :idle, [reply("m2", "It runs again."), turn_end()])
    Agent.update(ctx.clock, &(&1 + 60_000))
    held(ctx, w, ["run run-1"])

    m = told(ctx, w, "run:run-1:ended", "caf-run run-1: ended, exit 0")
    work(w, %{open: []})
    taken_in(ctx, w, m, :idle, [reply("m3", "Green."), turn_end()])
    assert %{text: "Green."} = reported(ctx, w)
  end

  # F-622's case for a run: its notice goes into a person's turn, whose end is the chain's.
  test "a run's end told in a person's turn brings the report at that turn's end", ctx do
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]})
    held(ctx, w, ["run run-1"])
    m = told(ctx, w, "run:run-1:ended", "caf-run run-1: ended, exit 0")
    work(w, %{open: []})
    lines(w.path, [user("Is it green?")])
    taken_in(ctx, w, m, :busy, [reply("m2", "Green: it landed."), turn_end()])

    assert %{text: text} = reported(ctx, w)
    assert text =~ "It runs; I'll report."
    assert text =~ "Green: it landed."
  end

  # `Delegate.tla`'s RowMarked and MarkUncued, as in the headless test: the clock stands still, so
  # only the cue of the row's mark brings the report.
  test "an end's row marked after its turn brings the report by that cue", ctx do
    late = &start_supervised!({__MODULE__.LateMarkMailbox, {&1, "sending"}})
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]}, late: late)
    held(ctx, w, ["run run-1"])
    m = told(ctx, w, "run:run-1:ended", "caf-run run-1: ended, exit 0")
    work(w, %{open: []})
    taken_in(ctx, w, m, :idle, [reply("m2", "Green: it landed."), turn_end()])
    held(ctx, w, ["run run-1"])

    :ok = __MODULE__.LateMarkMailbox.mark(w.late)

    {:ok, row} =
      await(fn ->
        Delegates.cue(ctx.delegates, %{topic: "mailbox", ids: []})
        state_of(ctx.delegates)
        row = Table.get(ctx.dtable, w.id)
        if row.report == "taken", do: {:ok, row}, else: row
      end)

    assert row.text == "Green: it landed."
  end

  # As in the headless test: a delegate at its limit keeps the row of its end `queued` for hours.
  test "an end's row that stays queued brings no ask before the rest is over", ctx do
    late = &start_supervised!({__MODULE__.LateMarkMailbox, {&1, "queued"}})
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]}, late: late)
    held(ctx, w, ["run run-1"])
    m = told(ctx, w, "run:run-1:ended", "caf-run run-1: ended, exit 0")
    work(w, %{open: []})
    taken_in(ctx, w, m, :idle, [reply("m2", "Green: it landed."), turn_end()])
    held(ctx, w, ["run run-1"])

    cue = fn ->
      Delegates.cue(ctx.delegates, %{topic: "mailbox", ids: []})
      state_of(ctx.delegates)
    end

    cue.()
    asks = __MODULE__.LateMarkMailbox.asks(w.late)
    for _ <- 1..3, do: cue.()
    assert __MODULE__.LateMarkMailbox.asks(w.late) == asks
  end

  # As in the headless test: the operator's forced stop takes no report, and the last reply that
  # waited for the run goes to the parent in a notice.
  test "a forced stop hands over the last reply that is held", ctx do
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]})
    held(ctx, w, ["run run-1"])
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", w.name)

    assert Delegates.fix(ctx.delegates, "main", w.name, {:end, :force}, state) ==
             {:ok, {:stopped, :last_reply}}

    row = reported(ctx, w)
    assert row.text =~ "the operator ended it while its report waited for open work (run run-1)"
    assert row.text =~ "It runs; I'll report."
  end

  # F-983: a tool call that was told its outcome comes later is held work, and the message with
  # its outcome is its end.
  test "a report waits for a call's later outcome, and is the reply to it", ctx do
    {ctx, w} = framework_turn(ctx, %{ends: ["call:42"]})
    held(ctx, w, ["call 42"])
    m = told(ctx, w, "mcp-call:42", "Outcome of your records call 42: {}", :msg)
    work(w, %{ends: []})
    Agent.update(ctx.clock, &(&1 + 60_000))
    held(ctx, w, ["call 42"])
    taken_in(ctx, w, m, :idle, [reply("m2", "It is pushed: done."), turn_end()])
    assert %{taken_by: "turn_end", text: "It is pushed: done."} = reported(ctx, w)
  end

  # A held wait's end is told as a message, not a notice, and it is an end all the same.
  test "a report waits for a held wait, and is the reply to its end", ctx do
    {ctx, w} = framework_turn(ctx, %{ends: ["wait:7"]})
    held(ctx, w, ["wait 7"])
    m = told(ctx, w, "wait:test:7", "Wait 7 on main landed", :msg)
    work(w, %{ends: []})
    Agent.update(ctx.clock, &(&1 + 60_000))
    held(ctx, w, ["wait 7"])
    taken_in(ctx, w, m, :idle, [reply("m2", "It landed: done."), turn_end()])
    assert %{taken_by: "turn_end", text: "It landed: done."} = reported(ctx, w)
  end

  # `Delegate.tla`'s WaitUncounted: a held wait may last for days, so its time counts.
  test "a held wait holds the report to the bound, which names it", ctx do
    {ctx, w} = framework_turn(ctx, %{ends: ["wait:7"]})
    held(ctx, w, ["wait 7"])
    Agent.update(ctx.clock, &(&1 + 14_400_000))
    assert %{taken_by: "open_work", text: text} = reported(ctx, w)
    assert text =~ "(wait 7)"
    assert text =~ "It runs; I'll report."
  end

  # `Delegate.tla`'s RestHolds: a notice's row may rest `unknown` for good. No work is open then,
  # so at the bound the last reply is the report.
  test "a notice that rests unknown holds the report to the bound only", ctx do
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]})
    held(ctx, w, ["run run-1"])
    m = told(ctx, w, "run:run-1:ended", "caf-run run-1: ended, exit 0")
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    Mailbox.Table.update(mtable, m.id, status: "unknown", attempt: "ended_while_sending")
    work(w, %{open: []})
    Agent.update(ctx.clock, &(&1 + 60_000))
    held(ctx, w, ["run run-1"])
    Agent.update(ctx.clock, &(&1 + 14_400_000))
    assert %{taken_by: "turn_end", text: "It runs; I'll report."} = reported(ctx, w)
  end

  # At a start the parts come up after `Delegates`, and an idle delegate brings no cue. So its
  # first ask has no answer, and the report must not wait a whole rest for the next one (F-975).
  test "a report comes soon after the parts answer, with no cue", ctx do
    {ctx, w} = framework_turn(ctx, %{down: true}, again_after: 50)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        entry = state_of(ctx.delegates).open_work[w.id]
        if entry && entry.asked, do: {:ok, entry}, else: {:not_yet, entry}
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, w.id)
    work(w, %{down: false})
    Agent.update(ctx.clock, &(&1 + 50))

    {:ok, %{taken_by: "turn_end", text: "It runs; I'll report."}} =
      await(fn ->
        row = Table.get(ctx.dtable, w.id)
        if row.report == "taken", do: {:ok, row}, else: row
      end)
  end

  # Its turn ended with a command open, and a run of its is open too: its parent's end had no
  # answer for that state, and the whole part went down with the call.
  for how <- [:end, {:end, :unreported}] do
    test "an #{inspect(how)} is refused while a command and a run are open", ctx do
      open = fn _name, _ms -> {:ok, %{open: ["run-1"], ended: nil}} end
      ctx = restart_with(ctx, ctx.dopts ++ [runs: open])
      {id, name, u, _path} = open_turn(ctx)
      {:ok, _} = await(fn -> delivered(ctx, u) end)
      shell!(ctx, Agents.get(ctx.agents, name).session_id)
      open_seen(ctx, id)
      {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

      assert {:refused, {:report, "none", %{why: "work", work: ["run run-1"]}}} =
               Delegates.fix(ctx.delegates, "main", name, unquote(Macro.escape(how)), state)

      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    end
  end

  # The end that comes by itself asks only of a delegate whose report is taken, and waits too.
  test "a reported delegate with a command and a run open does not end by itself", ctx do
    runs = start_supervised!({Agent, fn -> [] end}, id: :open_runs)
    open = fn _name, _ms -> {:ok, %{open: Agent.get(runs, & &1), ended: nil}} end
    w = with_waiter(%{ctx | dopts: ctx.dopts ++ [runs: open, end_bound: 60_000]})
    Agent.update(runs, fn _ -> ["run-1"] end)
    shell!(ctx, w.sid)

    for _ <- 1..3 do
      Agent.update(ctx.clock, &(&1 + 60_000))
      walk(ctx, w)
    end

    assert %{status: "running"} = Agents.get(ctx.agents, w.name)
    assert Process.alive?(w.delegates)
  end

  # An interactive delegate whose brief's turn has ended with no work of its own open, while the
  # framework has `work` of it: `open` runs, and `ends` still to be told. While `down`, the part
  # that knows its runs does not answer.
  defp framework_turn(ctx, work, opts \\ []) do
    work = Map.merge(%{open: [], ends: [], down: false}, work)
    work = start_supervised!({Agent, fn -> work end}, id: :work)

    runs = fn _name, _ms ->
      case Agent.get(work, & &1) do
        %{down: true} -> {:unknown, :down}
        %{open: open} -> {:ok, %{open: open, ended: nil}}
      end
    end

    ends = fn _name, _ms -> {:ok, Agent.get(work, & &1.ends)} end
    held = start_supervised!({CodingAgentFramework.DelegatesInteractiveTest.Held, self()})
    mopts = Keyword.put(ctx.mopts, :intake, held)
    mailbox = quiet_stream(ctx, fn -> start_supervised!(mailbox_spec(mopts)) end)
    {late, opts} = Keyword.pop(opts, :late, & &1)
    late = late.(mailbox)
    opts = [runs: runs, run_ends: ends, mailbox: late] ++ opts
    ctx = %{restart_with(ctx, Keyword.merge(ctx.dopts, opts)) | mailbox: mailbox}

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text), reply("m1", "It runs; I'll report."), turn_end()])
    {:ok, _} = await(fn -> delivered(ctx, u) end)
    {ctx, %{id: id, name: name, sid: sid, brief: u, path: path, work: work, late: late}}
  end

  defp work(w, work), do: Agent.update(w.work, &Map.merge(&1, work))

  # The report waits, and `look` names what for.
  defp held(ctx, w, names) do
    {:ok, _} =
      await(fn ->
        cue_read(ctx)

        case Delegates.open_work(ctx.delegates, "main", w.name) do
          {:ok, %{open: ^names}} = ok -> ok
          other -> {:not_yet, other}
        end
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, w.id)
  end

  # The framework's notice, handed to the delegate's waiter.
  defp told(ctx, w, key, text, kind \\ :notice) do
    {:ok, {:queued, id}} = Mailbox.notify(ctx.mailbox, w.name, text, key: key, kind: kind)
    Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
    assert_receive {:waiter, handed}, scaled(10_000)
    %{id: id, text: handed}
  end

  # Claude Code takes it in `shape`, in the turn that `rest` goes on with.
  defp taken_in(ctx, w, m, shape, rest) do
    WaiterStandIn.take(w.path, w.sid, m.text, shape)
    lines(w.path, rest)

    {:ok, _} =
      await(fn ->
        Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})

        case Mailbox.status(ctx.mailbox, m.id) do
          {:ok, %{status: "delivered"}} = ok -> ok
          other -> {:not_yet, other}
        end
      end)
  end

  defp reported(ctx, w) do
    taken? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, row} = cue_until(ctx, w.id, taken?)
    kind = if row.taken_by == "open_work", do: "notice", else: "reply"
    assert {:ok, %{kind: ^kind}} = Mailbox.answer_to(ctx.mailbox, w.brief)
    row
  end

  # F-622, F-943: the brief's turn ended with its work open, then the work ended while a turn
  # outside the chain ran (a typed message's or a person's prompt). That turn's end closed the
  # chain, so the parent's stop takes the report from it (`Delegate.tla`'s StopTakes), and
  # never ends the delegate unreported.
  test "a parent's stop takes the report of a chain a message's turn closed", ctx do
    {id, name, u, path} = open_turn(ctx)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).open_work, id), do: {:ok, true}
      end)

    # Its brief settled delivered, so no row to it is open when its stop reads it idle.
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    # Its work runs on, and its end will wake a turn of the chain: the stop is refused.
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:refused, {:report, "none", %{why: "reply"}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    queued = %{"type" => "attachment", "attachment" => %{"type" => "queued_command"}}

    lines(path, [
      user("Is it green?"),
      put_in(queued, ["attachment", "prompt"], task_done("b-1", "tu-1")),
      reply("m2", "Green: all 12 tests pass."),
      turn_end()
    ])

    # No cue is sent, so the stop comes before any walk reads that turn.
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, :report_taken}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert %{status: "finished", report: "taken", text: text} = Table.get(ctx.dtable, id)
    assert text =~ "The suite is still running"
    assert text =~ "Green: all 12 tests pass."
    assert {:ok, %{kind: "reply", from: ^name}} = Mailbox.answer_to(ctx.mailbox, u)
  end

  # F-688, `StopClaim.tla`'s UnreportedChecks and UnreportedStops. The brief's turn ended with
  # its work open, and the delegate gave its answer in a message's turn. No line ever ends the
  # work (it was stopped outside Claude Code's own `TaskStop`), so the chain could still wake
  # and report, and the parent's plain stop is refused `{:report, "none"}` for good. The
  # parent's word, `unreported: true`, ends it unreported under the same claim.
  test "a parent's unreported stop ends a delegate that answered by a message", ctx do
    {id, name, u, _path} = answered_by_message(ctx)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert :ok = Delegates.fix_check({:end, :unreported}, state)

    assert {:refused, {:report, "none", %{why: "reply"}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, {:end, :unreported}, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
    assert {:refused, :no_answer} = Mailbox.answer_to(ctx.mailbox, u)
    assert_already_stopped(ctx, id, name)
  end

  # F-688: a message to the delegate still open refuses the parent's word too, as it refuses a
  # plain stop: the message would start a turn the stop cuts. F-738: the refusal names the row,
  # so the parent knows what holds the end; before, it read `{:report, "none"}` alone.
  test "a parent's unreported stop is refused naming the message open to the delegate", ctx do
    {id, name, _u, _path} = answered_by_message(ctx)
    {:ok, {:queued, open}} = Mailbox.message(ctx.mailbox, "main", name, "One more thing.")
    assert {:ok, %{status: status}} = Mailbox.status(ctx.mailbox, open)
    assert status in ~w(queued sending)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:refused, {:report, "none", %{why: "open", rows: [%{id: ^open, from: "main"}]}}} =
             Delegates.fix(ctx.delegates, "main", name, {:end, :unreported}, state)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
  end

  # F-738, the field case: ten idle delegates that answered by message, each with its parent's
  # own `wake: false` message queued to it. A quiet row still queued waits for a waking row,
  # holds no stop and ends with its addressee (F-488): the parent's word ends the delegate, and
  # the row is ended and its sender told it was not delivered (F-556).
  test "a parent's unreported stop ends a delegate with the parent's quiet message queued", ctx do
    {id, name, _u, _path} = answered_by_message(ctx)
    {:ok, {:queued, quiet}} = Mailbox.message(ctx.mailbox, "main", name, "FYI.", wake: false)
    assert {:ok, []} = Mailbox.open_to(ctx.mailbox, name)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, {:end, :unreported}, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
    assert_already_stopped(ctx, id, name)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        Mailbox.cue(ctx.mailbox, %{topic: "sessions", ids: []})

        case Mailbox.status(ctx.mailbox, quiet) do
          {:ok, %{status: "ended"}} -> {:ok, :ended}
          _ -> nil
        end
      end)
  end

  # F-738: a background command of its last turn still runs, so the session file never reads
  # idle and the turn never ends. The refusal says so and what the parent can do.
  test "a parent's unreported stop is refused naming the background command", ctx do
    {id, name, _u, _path} = answered_by_message(ctx)
    shell!(ctx, Agents.get(ctx.agents, name).session_id)

    {:ok, _} =
      await(fn ->
        with {:ok, %{interactive: true} = state} <-
               Delegates.fix_state(ctx.delegates, "main", name),
             {:refused, {:report, "none", %{why: "turn", turn: "background"} = why}} <-
               Delegates.fix(ctx.delegates, "main", name, {:end, :unreported}, state),
             do: {:ok, why},
             else: (_ -> nil)
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
  end

  # F-738: a plain stop of an idle delegate whose brief's turn may still give its report names
  # that turn, and the parent's way on: `unreported: true` once the answer reached it.
  test "a parent's plain stop names the turn that may still give the report", ctx do
    {_id, name, _u, _path} = answered_by_message(ctx)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:refused, {:report, "none", %{why: "reply", next: next}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert next =~ "unreported: true"
  end

  # F-738, the field's timeouts: `Mailbox` was slow, and each stop's act called it inline for up
  # to 5 s a call, in `Delegates`' one process, so every end queued behind the others and ran
  # out. With `Mailbox` stalled, which holds `Delegates`' own walk too, the end of an idle
  # delegate that answered by message still answers within its bound, saying what it could not
  # read, and nothing is ended. Once `Mailbox` answers again, the same end stops it.
  test "an end while Mailbox stalls answers within its bound, and ends it after", ctx do
    {id, name, _u, _path} = answered_by_message(ctx)
    :ok = :sys.suspend(ctx.mailbox)
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})

    try do
      t0 = System.monotonic_time(:millisecond)

      answer =
        with {:ok, state} <- Delegates.fix_state(ctx.delegates, "main", name),
             do: Delegates.fix(ctx.delegates, "main", name, {:end, :unreported}, state)

      # The state read's 15 s, then the fix's 15 s, each with its call's slack.
      assert System.monotonic_time(:millisecond) - t0 < 31_000
      assert {:unknown, reason} = answer
      assert match?({:timeout, :mailbox}, reason) or match?({:busy, ms} when ms > 0, reason)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    after
      :sys.resume(ctx.mailbox)
    end

    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, {:end, :unreported}, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
  end

  # F-738: a fix's call that reaches `Delegates` after its bound waited behind other work there.
  # It reads and acts on nothing, and answers how long it waited, not a read that never waited.
  test "a fix served after its bound answers busy and acts on nothing", ctx do
    {id, name, _u, _path} = answered_by_message(ctx)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    late = System.monotonic_time(:millisecond) - 1

    assert {:unknown, {:busy, waited}} =
             GenServer.call(ctx.delegates, {:fix_state, "main", name, late})

    assert waited >= 14_500

    assert {:unknown, {:busy, _}} =
             GenServer.call(ctx.delegates, {:fix, "main", name, {:end, :unreported}, state, late})

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
  end

  # F-688, `Break_StopClaim_UnreportedInFlight`: a report taken but not delivered is never
  # dropped by the parent's word. One on its way refuses it, as it refuses a plain stop, and so
  # does one `Mailbox` gave up on (`undelivered`): that report exists, and is not the parent's
  # to drop by saying none came.
  test "a parent's unreported stop is refused while its report is not delivered", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)
    lines(path, [reply("m1", "Done: all green."), turn_end()])
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    {:ok, %{id: report, status: status}} = Mailbox.answer_to(ctx.mailbox, u)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))

    for status <- [status, "undelivered"] do
      Mailbox.Table.update(mtable, report, status: status)
      {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

      assert {:refused, {:report, ^status}} =
               Delegates.fix(ctx.delegates, "main", name, {:end, :unreported}, state)

      assert %{status: "finished", report: "taken"} = Table.get(ctx.dtable, id)
    end
  end

  # The brief's turn left `mix test` open; a message's turn gave the answer, and no line ever
  # ends the command. Idle, nothing due to it, report `none`.
  defp answered_by_message(ctx) do
    {id, name, u, path} = open_turn(ctx)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).open_work, id), do: {:ok, true}
      end)

    {:ok, _} = await(fn -> delivered(ctx, u) end)
    lines(path, [user("Is it green?"), reply("m2", "Green: all 12 tests pass."), turn_end()])
    assert {:ok, turn} = Fold.reply_to(File.read!(path), "[delivery #{u}]")
    assert %{open: ["mix test"], closed: true, outside: nil} = turn
    cue_read(ctx)
    state_of(ctx.delegates)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {id, name, u, path}
  end

  # F-622: a stop that cannot read the brief's turn answers why, as unknown, never a refusal
  # that lasts. Here the transcript was written again after the brief was delivered, and holds
  # no line with the brief's mark.
  test "a parent's stop of a delegate whose brief's line is not read is unknown", ctx do
    assert {:ok, %{name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)
    File.write!(path, "")
    lines(path, [user("Hello."), reply("m1", "Hi."), turn_end()])
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:unknown, {:turn_unread, :no_line}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)
  end

  # The start's first turn has ended (F-401): a stop before that is refused `not_idle`.
  defp settled!(ctx, name) do
    pid = Agents.get(ctx.agents, name).pid
    assert {:ok, _} = await(fn -> ScreenStandIn.settled(ctx.dir, pid) end, scaled(30_000))
  end

  # The brief's turn of an interactive delegate: a `Bash` call in the background, its result
  # naming its task, and a reply that waits on it, then the turn-end line. With `:subagent`, the
  # work is a subagent in the background.
  defp open_turn(ctx, kind \\ :command) do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    input = %{"command" => "mix test", "description" => "mix test", "run_in_background" => true}

    {tool, started} =
      case kind do
        :command -> {"Bash", %{"backgroundTaskId" => "b-1"}}
        :subagent -> {"Agent", %{"status" => "async_launched", "agentId" => "b-1"}}
      end

    call = %{"type" => "tool_use", "id" => "tu-1", "name" => tool, "input" => input}
    result = %{"type" => "tool_result", "tool_use_id" => "tu-1", "content" => "Started."}

    lines(path, [
      user(text),
      %{"type" => "assistant", "message" => %{"id" => "m0", "content" => [call]}},
      %{
        "type" => "user",
        "toolUseResult" => started,
        "message" => %{"content" => [result]}
      },
      Map.put(
        reply("m1", "The suite is still running; I'll continue when it ends."),
        "uuid",
        "r-wait"
      ),
      turn_end()
    ])

    {id, name, u, path}
  end

  # `Delegates` has read the brief's turn as one that ended with work open.
  defp open_seen(ctx, id) do
    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).open_work, id), do: {:ok, true}
      end)
  end

  defp turn_end, do: %{"type" => "system", "subtype" => "turn_duration", "durationMs" => 900}

  defp task_done(task, call) do
    "<task-notification>\n<task-id>#{task}</task-id>\n<tool-use-id>#{call}</tool-use-id>\n" <>
      "<status>completed</status>\n</task-notification>"
  end

  # F-200: an interactive delegate is run as a main session is (role `parent`), but it is a
  # delegate: its launch line has `--effort`, and its settings file says no git instructions.
  # F-275: and no Remote Control, neither the flag nor in its overlay.
  test "an interactive delegate has its effort, no git instructions, no Remote Control", ctx do
    start = &Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.", &1)
    assert {:refused, {:effort, "ultra"}} = start.(interactive: true, effort: "ultra")
    assert Table.rows(ctx.dtable, "test") == []
    assert ScreenStandIn.argvs(ctx.dir) == []

    assert {:ok, %{id: id, name: name}} = start.(interactive: true, effort: "max")
    assert %{effort: "max"} = Table.get(ctx.dtable, id)
    assert {:ok, [argv]} = await(fn -> nonempty(ScreenStandIn.argvs(ctx.dir)) end)
    assert ["--model", "opus", "--name", name, "--effort", "max"] == Enum.slice(argv, 0, 6)
    # F-227: an interactive delegate's mode is pinned, `auto` unless the config says otherwise.
    assert ["--permission-mode", "auto"] == Enum.slice(argv, 6, 2)
    refute "--remote-control" in argv

    file = argv |> Enum.drop_while(&(&1 != "--settings")) |> Enum.at(1)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    assert file == Path.join(dir, "framework/agents/#{name}.settings.json")

    assert %{"includeGitInstructions" => false, "remoteControlAtStartup" => false} =
             JSON.decode!(File.read!(file))

    # What a resume launches with (its own, or a move's) is the row's effort again.
    assert {:ok, launch} = Delegates.launch(ctx.delegates, name)
    assert launch[:effort] == "max"
  end

  # Delegate.tla's OwnWakes, OwnTurnEnds and TurnTold for an interactive delegate (F-155): a turn
  # a background command of its own began is told to its parent once, by its reply's uuid; a
  # row the framework delivered and a person's turn are not its own, and none is the report.
  test "an interactive delegate's turn of its own after its report is told once", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    wake = "<task-notification>\n<status>completed</status>\n</task-notification>"
    waiter = "<task-notification>\n<summary>Stop hook feedback</summary>\n[delivery x-1]"

    lines(path, [
      user(text),
      reply("m1", "Done."),
      user(wake),
      Map.put(reply("m2", "It passed."), "uuid", "r-own"),
      user(waiter),
      Map.put(reply("m3", "A reply."), "uuid", "r-waiter"),
      user("And now?"),
      Map.put(reply("m4", "Other."), "uuid", "r-person")
    ])

    assert {:ok, %{text: "Done.", report: "taken"}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    {:ok, [notice]} =
      await(fn ->
        cue_read(ctx)
        nonempty(turn_notices(ctx))
      end)

    assert %{to_agent: "main", reply_to: "key:turn:test:r-own", text: told, wake: 0} = notice
    assert told == "Delegate #{name}, in a turn of its own after its report:\n\nIt passed."
    cue_read(ctx)
    state_of(ctx.delegates)
    assert [_] = turn_notices(ctx)

    # F-222: after a restart its marks are new, so reading the report's turn changes the state;
    # the end-to-end run's restart crashed here on every tick and took the tree down.
    ref = Process.monitor(ctx.delegates)
    Process.exit(ctx.delegates, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    child = Supervisor.child_spec({Delegates, ctx.dopts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)
    cue_read(ctx, delegates)
    state_of(delegates)
    assert Process.alive?(delegates)
    assert [_] = turn_notices(ctx)
  end

  # F-261: on a busy host a finished delegate's own turns were read from its report to the end of
  # its transcript at every cue, and each queued cue ran a settle of its own, so a fix's call
  # waited past its bound. Queued cues now settle once, and an unchanged transcript is not read.
  test "queued cues settle once, and a finished delegate's unchanged transcript is not read",
       ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    wake = "<task-notification>\n<status>completed</status>\n</task-notification>"

    lines(path, [user(text), reply("m1", "Done."), user(wake)])
    lines(path, [Map.put(reply("m2", "It passed."), "uuid", "r-own")])

    assert {:ok, %{report: "taken"}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    assert {:ok, [_]} = told_after_read(ctx, path, 1)
    # The read's last cue may still be queued: its settle is over before the count starts.
    state_of(ctx.delegates)

    # Settled, with the transcript read to its end: count what a burst of cues costs now.
    :erlang.trace_pattern({CodingAgentFramework.Delegates, :settle, 1}, true, [:local])
    :erlang.trace_pattern({Transcripts, :text, 5}, true, [:local])
    :erlang.trace(ctx.delegates, true, [:call])
    on_exit(fn -> :erlang.trace_pattern({:_, :_, :_}, false, [:local]) end)

    :ok = :sys.suspend(ctx.delegates)
    for _ <- 1..50, do: Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    :ok = :sys.resume(ctx.delegates)
    state_of(ctx.delegates)
    :erlang.trace(ctx.delegates, false, [:call])

    calls = traced(ctx.delegates, [])
    assert Enum.count(calls, &(&1 == :settle)) == 1
    assert Enum.count(calls, &(&1 == :text)) == 0

    # The transcript grows: the next own turn is read and told, once.
    lines(path, [user(wake), Map.put(reply("m3", "Still green."), "uuid", "r-own-2")])
    assert {:ok, [_, _]} = told_after_read(ctx, path, 2)
    assert [_, _] = turn_notices(ctx)
  end

  # F-834a: a finished delegate whose transcript read ran out of its row's budget was read again at
  # every settle, each time for the whole budget. It rests: a later settle asks the reader nothing
  # until the rest is over or its session has an event. A turn it took meanwhile is told after.
  test "a finished delegate whose transcript read was cut rests before the next read", ctx do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    done? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, done?)
    assert {:ok, []} = told_after_read(ctx, path, 0)
    sid = Path.basename(path, ".jsonl")
    wake = "<task-notification>\n<status>completed</status>\n</task-notification>"

    reader = GenServer.whereis(ctx.dopts[:transcripts])
    :ok = :sys.suspend(reader)
    on_exit(fn -> if Process.alive?(reader), do: :sys.resume(reader) end)
    # Turns it has kept are answered while the reader's offset stands, with no read. A new start
    # has none, so it reads, and is cut.
    opts = [read_bound: 1_000, row_budget: 1_000, end_bound: 86_400_000]
    ctx = restart_with(ctx, ctx.dopts ++ opts)
    # The event makes any rest its first settle gave it void.
    hook!(ctx, sid)
    lines(path, [user(wake), Map.put(reply("m10", "It passed."), "uuid", "r-own")])
    settle_only(ctx)
    assert %{ms: 60_000} = settle_only(ctx).rests[id]
    cut = asked(ctx, reader)
    assert cut > 0

    for _ <- 1..3, do: settle_only(ctx)
    assert asked(ctx, reader) == cut

    # An event of its session, a turn begun or ended, has it read at the next settle.
    hook!(ctx, sid)
    assert %{ms: 60_000} = settle_only(ctx).rests[id]
    again = asked(ctx, reader)
    assert again > cut

    # The rest over, it is read again, and cut again it rests twice as long, up to the most.
    waits =
      for ms <- [60_000, 120_000, 240_000, 300_000] do
        Agent.update(ctx.clock, &(&1 + ms))
        settle_only(ctx).rests[id].ms
      end

    assert waits == [120_000, 240_000, 300_000, 300_000]
    assert asked(ctx, reader) > again
    assert turn_notices(ctx) == []

    :ok = :sys.resume(reader)
    Agent.update(ctx.clock, &(&1 + 300_000))
    assert {:ok, [%{text: told}]} = told_after_read(ctx, path, 1)
    assert told =~ "It passed."
    assert settle(ctx).rests == %{}
  end

  # F-834 (`TurnPlace.tla`): a finished delegate's later turns are read a chunk per settle from
  # the place its row stores. A read that took a chunk goes on from that place at the next
  # settle, with no rest, and a timer brings that settle. A new process goes on from it too.
  test "a finished delegate's long transcript is read a chunk a settle from its place", ctx do
    {path, id} = finished_taken(ctx)
    ctx = restart_with(ctx, ctx.dopts ++ [chunk: 400, end_bound: 86_400_000])
    stored = place_of(ctx, id).read.offset
    assert stored == File.stat!(path).size
    # The new process at the file's end, with what its start may have queued served first.
    assert settle(ctx).rests[id] == nil

    # One turn's reply is an API message of two lines, each too long to share a chunk: its
    # text is read again from its bytes, both lines, when it is told.
    {one, two} = {String.duplicate("a", 300), String.duplicate("b", 300)}

    first = %{
      "type" => "assistant",
      "message" => %{"id" => "m40", "content" => [%{"type" => "text", "text" => one}]}
    }

    split = [user(@wake), first, Map.put(reply("m40", two), "uuid", "o-split")]
    lines(path, own_turns(1..3) ++ split ++ own_turns(4..6))
    chunks = trace_chunks(ctx)
    s = settle(ctx)
    assert s.rests[id] == nil
    assert is_integer(s.again_at) and is_integer(Process.read_timer(s.wake.ref))
    assert place_of(ctx, id).read.offset in (stored + 1)..(File.stat!(path).size - 1)

    assert {:ok, notices} = told_after_read(ctx, path, 7)
    assert Enum.count(notices, &(&1.text =~ "Pass")) == 6
    assert Enum.any?(notices, &String.ends_with?(&1.text, one <> "\n\n" <> two))
    offsets = chunks.()
    # Never from 0: the new process's first read starts at the stored place, each later one
    # at the place the last one stored.
    assert hd(offsets) == stored
    assert offsets == Enum.sort(offsets)
    assert length(Enum.uniq(offsets)) >= 4
  end

  # F-834: a read that took no chunk, its reader held, rests as F-834a's did, and asks the
  # reader nothing before the rest is over. A read that took one does not rest.
  test "a finished delegate's read that took no chunk rests, then goes on from its place", ctx do
    {path, id} = finished_taken(ctx)
    reader = GenServer.whereis(ctx.dopts[:transcripts])
    opts = [chunk: 400, read_bound: 1_000, row_budget: 1_000, end_bound: 86_400_000]
    ctx = restart_with(ctx, ctx.dopts ++ opts)
    settle(ctx)
    # Enough turns that the settles the 1 s timer may bring before the reader is held, a chunk
    # each, do not reach the file's end.
    lines(path, own_turns(1..12))
    assert settle(ctx).rests[id] == nil

    # The reader held first, and the place taken once no settle that could still read is left.
    :ok = :sys.suspend(reader)
    on_exit(fn -> if Process.alive?(reader), do: :sys.resume(reader) end)
    :sys.get_state(ctx.delegates, scaled(10_000))
    stored = place_of(ctx, id).read.offset
    assert stored < File.stat!(path).size
    assert %{ms: 60_000} = settle_only(ctx).rests[id]
    cut = asked(ctx, reader)

    for _ <- 1..3, do: settle_only(ctx)
    assert asked(ctx, reader) == cut
    assert place_of(ctx, id).read.offset == stored

    :ok = :sys.resume(reader)
    chunks = trace_chunks(ctx)
    Agent.update(ctx.clock, &(&1 + 60_000))
    # Every turn told once, those of the chunks read before the reader was held among them.
    assert {:ok, _} = told_after_read(ctx, path, 12)
    assert hd(chunks.()) == stored
    assert settle(ctx).rests == %{}
  end

  # F-834: a place another build stored, or bytes that are no place, are read again from the
  # report's mark, chunk by chunk: never a row that rests for good.
  test "a finished delegate's place of another version is folded again from its mark", ctx do
    {path, id} = finished_taken(ctx)
    place = place_of(ctx, id)
    stored = [:erlang.term_to_binary({Fold.place_version() + 1, place}), "no place"]

    ctx =
      Enum.reduce(stored, ctx, fn bytes, ctx ->
        :ok = :sys.suspend(ctx.delegates)
        :ok = Table.update(ctx.dtable, id, place: bytes)
        ctx = restart_with(ctx, ctx.dopts ++ [chunk: 400, end_bound: 86_400_000])

        # Each settle takes a chunk from byte 0, with no rest, until the place is where it was.
        assert {:ok, _} =
                 await(fn ->
                   assert settle(ctx).rests[id] == nil

                   if match?({:ok, %{read: r}} when r == place.read, stored_place(ctx, id)),
                     do: {:ok, :read}
                 end)

        ctx
      end)

    lines(path, own_turns(1..1))
    assert {:ok, [_]} = told_after_read(ctx, path, 1)
  end

  # F-943: an earlier build took a turn of its own as the report, though the work had ended in a
  # person's turn before it. Its place names that turn, so nothing old is told after the upgrade.
  # Read again from the mark, as a raised version makes it, the report is told as a later turn.
  test "a place an earlier build stored keeps its report's turn, so it is not told again", ctx do
    {id, _name, _u, path} = open_turn(ctx)
    queued = %{"type" => "queued_command", "prompt" => task_done("b-0", "tu-0")}

    lines(path, [
      user("Is it green?"),
      %{"type" => "attachment", "attachment" => queued},
      reply("m2", "Not yet."),
      user(task_done("b-1", "tu-1")),
      Map.put(reply("m3", "All pass."), "uuid", "o1"),
      user("Thanks.")
    ])

    done? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{text: "All pass."}} = cue_until(ctx, id, done?)
    {:ok, _} = await(fn -> with({:ok, %{at: 2}} <- stored_place(ctx, id), do: {:ok, 2}) end)

    # The transcript as that build read it: the command's end is in the person's turn. Each id
    # keeps its length, so the place is where it was.
    :ok = :sys.suspend(ctx.delegates)
    text = path |> File.read!() |> String.replace("b-0", "b-1") |> String.replace("tu-0", "tu-1")
    File.write!(path, text)
    ctx = restart_with(ctx, ctx.dopts)

    # One turn after it is told, and nothing before that one.
    lines(path, own_turns(2..2) ++ [user("Bye.")])
    assert {:ok, [%{text: told}]} = told_after_read(ctx, path, 1)
    assert told =~ "Pass 2."

    :ok = :sys.suspend(ctx.delegates)
    :ok = Table.update(ctx.dtable, id, place: "no place")
    ctx = restart_with(ctx, ctx.dopts)
    assert {:ok, notices} = told_after_read(ctx, path, 2)
    assert Enum.any?(notices, &(&1.text =~ "All pass."))
  end

  # F-952: a late stop's agent row set back to `running`, as `Sessions` leaves one whose process
  # runs on. The test writes the row by hand, so it holds whatever `Sessions` does with a late
  # stop. The own end is claimed again on the state its first claim kept.
  test "an own end whose stop was late is claimed again once its row runs", ctx do
    clock = ctx.dopts[:clock]
    db = Path.join(ctx.dir, "acts.db")

    acts =
      start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t", clock: clock})

    {_path, id} = finished_taken(ctx)
    %{name: name, brief_uuid: u} = Table.get(ctx.dtable, id)
    parent_takes(ctx, u)
    %{id: agent, pid: pid, proc_start: start} = Agents.get(ctx.agents, name)
    procs = state_of(ctx.sessions).procs
    signal = &Holder.Process.signal(procs, %{pid: pid, start: start}, &1)
    on_exit(fn -> signal.("CONT") end)
    # The process lives on through each SIGTERM.
    {:ok, :sent} = signal.("STOP")
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, acts: acts, end_bound: 1_000))

    # The first end is due past `end_bound:`, the second at its retry time, 60 s after the first.
    claimed = fn n, ms ->
      Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
      Agent.update(ctx.clock, &(&1 + ms))
      settle(ctx)
      {:ok, rows} = Acts.rows(acts, target: name, act: "end")
      if length(rows) == n, do: {:ok, rows}, else: rows
    end

    {:ok, [%{state: state}]} = await(fn -> claimed.(1, 1_000) end, scaled(20_000))

    late = fn ->
      Agent.update(ctx.clock, &(&1 + 60_000))
      send(ctx.sessions, {:check, name})
      {:ok, rows} = Acts.rows(acts, target: name, act: "end")
      if match?([%{outcome: "unknown"}], rows), do: {:ok, rows}, else: rows
    end

    {:ok, [%{reason: why}]} = await(late, scaled(20_000))
    assert why =~ "no_exit"
    {:ok, table} = Sessions.Table.open(Path.join(ctx.dir, "caf.db"))
    Sessions.Table.update(table, agent, status: "running", reason: nil)

    assert {:ok, [first, second]} = await(fn -> claimed.(2, 60_000) end, scaled(20_000))
    assert %{outcome: "unknown", state: nil} = first
    assert second.state == state
  end

  # A finished interactive delegate whose report was taken, its transcript read to its end and
  # its place stored there.
  defp finished_taken(ctx) do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    done? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, done?)
    assert {:ok, []} = told_after_read(ctx, path, 0)
    size = File.stat!(path).size

    assert {:ok, _} =
             await(fn ->
               settle(ctx)

               with {:ok, %{read: %{offset: ^size}}} <- stored_place(ctx, id),
                    do: {:ok, size}
             end)

    {path, id}
  end

  # Turns of its own, each begun by a background command's notification, with a reply.
  defp own_turns(range) do
    wake = "<task-notification>\n<status>completed</status>\n</task-notification>"

    Enum.flat_map(
      range,
      &[user(wake), Map.put(reply("m2#{&1}", "Pass #{&1}."), "uuid", "o#{&1}")]
    )
  end

  defp place_of(ctx, id) do
    {:ok, place} = stored_place(ctx, id)
    place
  end

  defp stored_place(ctx, id) do
    case Table.get(ctx.dtable, id) do
      %{place: bytes} when is_binary(bytes) -> Fold.place_from_binary(bytes)
      _row -> :none
    end
  end

  # From now, the offsets this `Delegates` reads chunks from; the function answers them so far.
  defp trace_chunks(ctx) do
    :erlang.trace_pattern({Transcripts, :chunk, 4}, true, [:local])
    :erlang.trace(ctx.delegates, true, [:call])
    on_exit(fn -> :erlang.trace_pattern({Transcripts, :chunk, 4}, false, [:local]) end)
    pid = ctx.delegates

    fn ->
      state_of(pid)

      Stream.repeatedly(fn ->
        receive do
          {:trace, ^pid, :call, {Transcripts, :chunk, [_, _, %{offset: o}, _]}} -> o
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(&(&1 != nil))
    end
  end

  # F-839: a finished delegate's transcript read shares one budget with every other finished
  # row's in a settle, and a process just started knows no read of it, so it shares. One whose
  # session had an event since its last read is read within its whole row budget, so a reply
  # it gave is told as soon as before.
  test "a finished delegate with an event since its last read is read in its whole budget",
       ctx do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    done? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, done?)
    assert {:ok, []} = told_after_read(ctx, path, 0)
    sid = Path.basename(path, ".jsonl")
    # Its session's key: the rest and the read stand on it.
    hook!(ctx, sid)

    # The read all rows share is answered; the row's own, its chunk, never is.
    slow = slow_reader(ctx)
    {:ok, %{failed: []}} = Transcripts.read(slow)
    hold_tail(ctx)
    opts = [row_budget: 1_000, finished_budget: 200, end_bound: 86_400_000, transcripts: slow]

    {ctx, shared} =
      own_log(fn ->
        ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
        assert %{ms: 60_000} = settle_only(ctx).rests[id]
        ctx
      end)

    assert [_ | _] = given = given(own(shared, ctx.delegates))
    assert Enum.all?(given, &(&1 <= 200))

    hold_tail(ctx)

    {_, whole} =
      own_log(fn ->
        hook!(ctx, sid)
        assert %{ms: 60_000} = settle_only(ctx).rests[id]
      end)

    assert Enum.any?(given(own(whole, ctx.delegates)), &(&1 > 500))
  end

  # F-842: the calls that hand on what a step read had 5 s of their own, outside its budget.
  # They now share a reserve per step. Here `Mailbox` holds a turn's notice past it: the step
  # ends within its budget plus the reserve, an end sent meanwhile is answered, the log line
  # names the call and the rest, and a later settle, which the timer brings, tells it once.
  test "a turn's notice held past the step's reserve ends the step, and is told later once",
       ctx do
    projects = ctx.dopts[:projects]
    projects = %{projects | "app" => %{projects["app"] | cap: 2}}
    ctx = restart_with(ctx, Keyword.put(ctx.dopts, :projects, projects))
    done? = &(&1.status == "finished" and &1.report == "taken")
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    assert {:ok, _} = cue_until(ctx, id, done?)
    {other, other_id} = running(ctx, "unit/two", 1)
    lines(other, [reply("m9", "Done.")])
    assert {:ok, %{name: name, brief_uuid: u}} = cue_until(ctx, other_id, done?)
    assert {:ok, %{status: "delivered"}} = settled(ctx, u)
    parent_takes(ctx, u)

    standin = start_supervised!({__MODULE__.HeldNotice, {ctx.mailbox, self()}})
    opts = [projects: projects, mailbox: standin, row_budget: 1_000, tell_reserve: 1_500]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts ++ [end_bound: 86_400_000]))

    # F-854: the session's last event is read before the turn is there, so no event after the
    # held step ends a rest that step began: it must begin none.
    {:ok, before} = await(fn -> read_at(ctx, id) end)
    hook!(ctx, Path.basename(path, ".jsonl"))

    {:ok, _} =
      await(fn ->
        case read_at(ctx, id) do
          {:ok, ^before} -> :not_yet
          answer -> answer
        end
      end)

    lines(path, [
      user(@wake),
      Map.put(reply("m2", "It passed."), "uuid", "r-own"),
      user("And now?"),
      Map.put(reply("m3", "Other."), "uuid", "r-person")
    ])

    {ms, log} =
      own_log(fn ->
        {:ok, _} =
          await(fn ->
            Transcripts.read(ctx.dopts[:transcripts])
            Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})

            receive do
              {:holding, "turn:test:r-own"} -> {:ok, :held}
            after
              100 -> :not_yet
            end
          end)

        # F-834 (`TurnPlace.tla`'s WriteFirst): the turn is told before the place is written,
        # so with its notice held the place stays where the read began.
        assert place_of(ctx, id).read.offset < File.stat!(path).size

        # The end's state read waits for the held step only.
        {ms, {:ok, state}} =
          :timer.tc(fn -> Delegates.fix_state(ctx.delegates, "main", name) end, :millisecond)

        assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
        # The timer's settle tells it: no cue from here on.
        assert {:ok, [_]} = await(fn -> nonempty(turn_notices(ctx)) end)
        ms
      end)

    # The state read waited for no more than what was left of the held step's reserve.
    assert ms < 1_500 + scaled(500)
    log = own(log, ctx.delegates)
    assert log =~ "its call mailbox_notify ran out of the"
    line = ~r/row #{id} \(.*\) took (\d+) ms of its 1000 ms budget; .*: (.*)/
    assert [_, took, spent] = Regex.run(line, log)
    assert String.to_integer(took) < 2_500 + scaled(500)
    assert [_, notify] = Regex.run(~r/\Amailbox_notify (\d+) ms, /, spent)
    assert String.to_integer(notify) >= 1_400
    assert spent =~ ~r/, unbounded \d+ ms$/m

    for _ <- 1..3, do: settle(ctx)
    assert [%{reply_to: "key:turn:test:r-own"}] = turn_notices(ctx)
  end

  # F-842: a read that takes nearly all of its step's budget and answers still has its turn told
  # in that step: the telling has a reserve of its own, not what the reads left.
  test "a read that takes nearly all of its step's budget has its turn told in that step", ctx do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    done? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, _} = cue_until(ctx, id, done?)
    slow = slow_reader(ctx)
    {:ok, %{failed: []}} = Transcripts.read(slow)
    opts = [row_budget: scaled(3_000), end_bound: 86_400_000, transcripts: slow]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    assert [] = settle(ctx).turns |> Map.values() |> Enum.flat_map(&MapSet.to_list/1)

    :ok = :sys.suspend(ctx.delegates)

    lines(path, [
      user(@wake),
      Map.put(reply("m2", "It passed."), "uuid", "r-own"),
      user("And now?"),
      Map.put(reply("m3", "Other."), "uuid", "r-person")
    ])

    {:ok, %{failed: []}} = Transcripts.read(slow)
    held = hold_tail(ctx)
    # An event of its session: the row is read within its whole budget (F-839).
    hook!(ctx, Path.basename(path, ".jsonl"))
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    :ok = :sys.resume(ctx.delegates)

    {_, log} =
      own_log(fn ->
        # The step's chunk is answered a scaled 1,200 ms before the step's end, less what its
        # `tail` took to start; budget and margin alike grow with the host's load.
        {:ok, _} = await(fn -> if File.exists?(held), do: {:ok, held} end)

        receive do
        after
          scaled(3_000) - scaled(1_200) -> :ok
        end

        # Opened for both: a `tail` its step's end cut reads no more, and an open for writing
        # alone would then wait for a reader for ever, past the test's own bound.
        pipe = File.open!(held, [:read, :write, :raw])
        :ok = :file.write(pipe, "\n")
        :sys.get_state(ctx.delegates, scaled(10_000))
        File.close(pipe)
      end)

    refute own(log, ctx.delegates) =~ "ran out of the"
    assert [%{reply_to: "key:turn:test:r-own"}] = turn_notices(ctx)
  end

  # A second reader of the test's transcripts, whose `tail` waits once for each `hold_tail/1`.
  # A finished row's step reads its own chunk with it, in `Delegates`, and nothing else does once
  # this reader has read the files.
  defp slow_reader(ctx) do
    [tail, held] = for f <- ~w(slow-tail held), do: Path.join(ctx.dir, f)

    File.write!(tail, """
    #!/bin/sh
    '#{program!(:mv)}' '#{held}' '#{held}.taken' 2>/dev/null && read -r _ < '#{held}.taken'
    exec '#{program!(:tail)}' "$@"
    """)

    File.chmod!(tail, 0o755)
    opts = [accounts: ["work"], db: Path.join(ctx.dir, "caf.db"), interval: 3_600_000]

    # The reader ends each program at this bound, 10 s by default. A test holds a `tail` for a time
    # that grows with the host's load, so the bound grows too.
    opts = [programs: programs(host(), %{tail: tail}), timeout: scaled(10_000)] ++ opts
    start_supervised!(Supervisor.child_spec({Transcripts, opts}, id: :slow_reader))
  end

  # The next `tail` of `slow_reader/1` waits on a pipe. Answers the pipe's path once it does: a
  # line written there lets it go on. On a loaded host a read's budget may end before its `tail`
  # began: the pipe it did not take then holds the next one.
  defp hold_tail(ctx) do
    held = Path.join(ctx.dir, "held")
    File.rm(held <> ".taken")
    unless File.exists?(held), do: {_, 0} = System.cmd(program!(:mkfifo), [held])
    held <> ".taken"
  end

  # The capture holds every process's lines, and the other files' tests run a `Delegates` of
  # their own at the same time, so a test that counts lines or refuses one reads only its own's.
  defp own_log(fun),
    do: ExUnit.CaptureLog.with_log([format: "$metadata$message\n", metadata: [:pid]], fun)

  defp own(log, delegates) do
    from = "pid=#{:erlang.pid_to_list(delegates)} "
    log |> String.split("\n") |> Enum.filter(&(&1 =~ from)) |> Enum.join("\n")
  end

  # The ms each read that ran out was given, as the log names them.
  defp given(log) do
    for [_, ms] <- Regex.scan(~r/ran out of the (\d+) ms it was given/, log),
        do: String.to_integer(ms)
  end

  # The calls of this `Delegates` that wait in the suspended reader's mailbox.
  defp asked(ctx, reader) do
    {:messages, messages} = Process.info(reader, :messages)
    Enum.count(messages, &match?({:"$gen_call", {pid, _}, _} when pid == ctx.delegates, &1))
  end

  # F-758 (`TurnKept.tla`): a running delegate's turn was read from its brief's mark to the end of
  # its transcript at every settle. It is kept while the reader's offset stands. A settle reads a
  # running row's text twice once it moved: for its turn and for its own turns (`turns_read/4`).
  test "a running delegate's turn is read again only once its transcript moved", ctx do
    {path, _id} = running(ctx, "unit/one", 1)
    assert {:ok, _} = turn_kept(ctx)

    # A `:deadline` of the row's own may settle among the cues.
    calls = settles(ctx, 3)
    assert Enum.count(calls, &(&1 == :settle)) >= 3
    assert Enum.count(calls, &(&1 == :text)) == 0

    # Counted from before the write: a settle between the write and the cue would keep the turn.
    calls = settles(ctx, 1, fn -> lines(path, [tool_line(2)]) end)
    assert Enum.count(calls, &(&1 == :text)) > 0
    assert Enum.count(settles(ctx, 1), &(&1 == :text)) == 0
  end

  # F-758 (`TurnKept.tla`'s KeepUnfolded): a text read while the reader is blind to a rewrite (a
  # new file at its fold's size) is not of the file the reader folded. It is used, never kept:
  # a later rewrite after a settle's sizing would leave a kept turn in neither file nor fold.
  test "a turn read from a file the reader has not folded is not kept", ctx do
    {path, _id} = running(ctx, "unit/one", 1)
    assert {:ok, _} = turn_kept(ctx)

    :ok = :sys.suspend(ctx.delegates)
    lines(path, [tool_line(2)])
    session = [{"work", Path.basename(path, ".jsonl"), path}]
    {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts], session)
    # The same size, with other bytes where the reader's fold ends.
    File.write!(path, String.replace(File.read!(path), ~s("id":"m2"), ~s("id":"m3")))
    :ok = :sys.resume(ctx.delegates)

    assert Enum.count(settles(ctx, 1), &(&1 == :text)) > 0
    # The next event of its session walks its row again (F-877): a kept turn would not be read.
    hook!(ctx, Path.basename(path, ".jsonl"))
    assert Enum.count(settles(ctx, 1), &(&1 == :text)) > 0
  end

  # Not a gate: `mix test --only measure test/delegates_interactive_test.exs`. One settle with
  # @measured running rows, each with a transcript of about 1 MB after its brief.
  @measured 12
  @tag :measure
  @tag timeout: 1_800_000
  test "one settle with running rows", ctx do
    ctx = restart_with(ctx, put_in(ctx.dopts, [:projects, "app", :cap], @measured))

    for n <- 1..@measured, do: running(ctx, "unit/m#{n}", 2000)

    cue_read(ctx)
    :sys.get_state(ctx.delegates, scaled(600_000))

    # Each settle twice, at the same load: as built, and with nothing kept, as before F-758.
    runs =
      for keep <- [true, false], _ <- 1..5 do
        if not keep, do: :sys.replace_state(ctx.delegates, &%{&1 | own: %{}}, scaled(5_000))
        {us, calls} = :timer.tc(fn -> settles(ctx, 1) end)
        bytes = for {:bytes, n} <- calls, reduce: 0, do: (sum -> sum + n)
        {keep, div(us, 1000), Enum.count(calls, &(&1 == :text)), bytes}
      end

    %{load: load} = read_load!()

    for {keep, label} <- [{true, "kept"}, {false, "nothing kept"}] do
      IO.puts(
        "F-758 measure at load #{load}, one settle with #{@measured} running rows, #{label}: " <>
          Enum.map_join(for({^keep, ms, texts, bytes} <- runs, do: {ms, texts, bytes}), ", ", fn
            {ms, texts, bytes} -> "#{ms} ms (#{texts} texts, #{bytes} bytes)"
          end)
      )
    end
  end

  # A running interactive delegate on `branch`: its brief's line and `tools` tool calls in its
  # transcript, no reply, its process alive.
  defp running(ctx, branch, tools) do
    before = length(ScreenStandIn.prompts(ctx.dir))

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", branch, "opus", "Look.",
               interactive: true
             )

    await(fn -> if length(ScreenStandIn.prompts(ctx.dir)) > before, do: {:ok, 1} end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user("Look.\n\n[delivery #{u}]") | Enum.map(1..tools, &tool_line/1)])
    {path, id}
  end

  defp tool_line(n) do
    input = %{"command" => "mix test #{String.duplicate("x", 400)}"}
    tool = %{"type" => "tool_use", "id" => "t#{n}", "name" => "Bash", "input" => input}
    %{"type" => "assistant", "message" => %{"id" => "m#{n}", "content" => [tool]}}
  end

  # Cues until the one running delegate's turn is kept (F-758), whichever settle read it.
  defp turn_kept(ctx) do
    await(fn ->
      cue_read(ctx)
      own = Map.values(:sys.get_state(ctx.delegates, scaled(600_000)).own)
      keys = Enum.flat_map(own, &Map.keys/1)
      if Enum.any?(keys, &match?({:turn, _, _}, &1)), do: {:ok, keys}
    end)
  end

  # `n` settles, one cue each, and the calls of `settle/1` and `Transcripts.text/5` made since
  # just before `change`.
  defp settles(ctx, n, change \\ fn -> :ok end) do
    :erlang.trace_pattern({CodingAgentFramework.Delegates, :settle, 1}, true, [:local])
    :erlang.trace_pattern({Transcripts, :text, 5}, [{:_, [], [{:return_trace}]}], [:local])
    :erlang.trace(ctx.delegates, true, [:call])
    change.()

    for _ <- 1..n do
      cue_read(ctx)
      :sys.get_state(ctx.delegates, scaled(600_000))
    end

    :erlang.trace(ctx.delegates, false, [:call])
    :erlang.trace_pattern({:_, :_, :_}, false, [:local])
    traced(ctx.delegates, [])
  end

  # Reply.tla's orders (F-257): a parent's message handed to the waiter is answered once, by the
  # reply of the turn it went into, under its key, and that turn is never told as its own.
  # Into a turn of its own still running, the message is queued into that turn.
  test "a message queued into a turn of its own is answered, and that turn is not told", ctx do
    w = with_waiter(ctx)
    lines(w.path, [user(@wake)])
    m = message(w, "Is it green?", :busy)
    lines(w.path, [Map.put(reply("m2", "Yes, green."), "uuid", "r-own"), user("Thanks.")])

    assert {:ok, %{kind: "reply", from: from, to: "main", text: "Yes, green."}} =
             answered(w, m)

    assert from == w.name
    assert turn_notices(ctx) == []
  end

  # Into an idle session just after its turn of its own ended: that turn is told, its own; the
  # message's turn is its reply.
  test "a message just after a turn of its own: the turn is told, and the message answered",
       ctx do
    w = with_waiter(ctx)
    lines(w.path, [user(@wake), Map.put(reply("m2", "It passed."), "uuid", "r-own")])
    m = message(w, "Is it green?", :idle)
    lines(w.path, [Map.put(reply("m3", "Yes, green."), "uuid", "r-msg"), user("Thanks.")])

    assert {:ok, %{kind: "reply", text: "Yes, green."}} = answered(w, m)
    assert {:ok, [%{reply_to: "key:turn:test:r-own"}]} = told(ctx, w)
  end

  # After the parent was told of the turn of its own, as on the live tree: the message's turn is
  # its reply, and the turn is told once.
  test "a message after its parent was told of a turn of its own is answered", ctx do
    w = with_waiter(ctx)
    lines(w.path, [user(@wake), Map.put(reply("m2", "It passed."), "uuid", "r-own")])
    lines(w.path, [user("Thanks.")])
    assert {:ok, [_]} = told(ctx, w)
    m = message(w, "Is it green?", :idle)
    lines(w.path, [Map.put(reply("m3", "Yes, green."), "uuid", "r-msg"), user("Thanks.")])

    assert {:ok, %{kind: "reply", text: "Yes, green."}} = answered(w, m)
    assert [_] = turn_notices(ctx)
    # Read again, nothing more is stored.
    Delegates.cue(w.delegates, %{topic: "transcripts:test:work"})
    state_of(w.delegates)
    assert {:ok, %{text: "Yes, green."}} = Mailbox.reply(w.mailbox, m)
    assert [_] = turn_notices(ctx)
  end

  # F-914: a message's turn is compacted before its reply. The build before read the summary as
  # another turn, stored a place past the message's, closed with no reply, and never came back.
  # Its place is of another version, so the turns are read again from the mark, and answered.
  test "a message whose turn was compacted is answered, past an older build's place too", ctx do
    w = with_waiter(ctx)
    m = message(w, "Is it green?", :idle)
    lines(w.path, compacted("Look.") ++ [Map.put(reply("m3", "Yes."), "uuid", "r-msg")])
    assert {:ok, %{kind: "reply", text: "Yes."}} = answered(w, m)

    m = message(w, "And now?", :idle)
    :ok = :sys.suspend(w.delegates)
    lines(w.path, compacted("Look.") ++ [Map.put(reply("m4", "Still."), "uuid", "r-two")])
    lines(w.path, [user("Thanks.")])
    :ok = Table.update(ctx.dtable, w.id, place: older_place(ctx, w))
    ctx = restart_with(%{ctx | delegates: w.delegates}, w.dopts)
    assert {:ok, %{kind: "reply", text: "Still."}} = answered(%{w | delegates: ctx.delegates}, m)
  end

  # The place of version 3 at the transcript's end: a summary's line read as any prompt's is, its
  # mark hidden from the fold by a name of the same length.
  defp older_place(ctx, w) do
    bytes = File.read!(w.path)
    read = String.replace(bytes, ~s("isCompactSummary"), ~s("hidden_from_fold"))
    mark = "[delivery #{Table.get(ctx.dtable, w.id).brief_uuid}]"
    marks = &Mailbox.Transport.Waiter.marks/1
    {place, _closed} = Fold.fold_place(Fold.place(mark), read, 0, marks)
    seam = binary_part(bytes, byte_size(bytes), -64)
    place = Map.put(place, :read, %{offset: byte_size(bytes), seam: seam})
    :erlang.term_to_binary({3, place})
  end

  # The process ends in the message's turn with no reply: the notice in its place, under its key.
  test "a message whose turn the process's end cut is answered by a notice", ctx do
    w = with_waiter(ctx)
    m = message(w, "Is it green?", :idle)
    assert {:ok, :stopped} = Sessions.stop(ctx.dopts[:sessions], w.name, press: @press)

    assert {:ok, %{kind: "notice", from: "framework", text: text}} = answered(w, m)
    assert text =~ "its process ended before it answered"
  end

  # TurnEndsBare and IdleTold, by an interactive delegate's rule: the brief's turn ended with no
  # reply, its session file reads idle, and nothing is due to it.
  test "an interactive delegate idle with no report is told to its parent once", ctx do
    Process.exit(ctx.delegates, :kill)
    opts = ctx.dopts ++ [idle_bound: 60_000]
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx, delegates)
        if state_of(delegates).idle[id], do: {:ok, 1}
      end)

    Agent.update(ctx.clock, &(&1 + 60_000))
    cue_read(ctx, delegates)
    cue_read(ctx, delegates)
    state_of(delegates)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)

    assert [%{to_agent: "main", text: notice}] =
             Enum.filter(rows, &(&1.from_agent == "framework" and &1.kind == "msg"))

    assert notice =~ "Delegate #{name} is idle with no report"
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
  end

  # F-960, `Watchdog.tla`'s WorkNotStall (Break WorkCounts): the open bound ends the wait for
  # work a turn left open, and its notice tells the parent. No stall is told before it.
  test "a delegate that waits for its background command is not stalled", ctx do
    ctx = restart_with(ctx, ctx.dopts ++ [stall_bound: 60_000, open_bound: 300_000])
    {id, name, _u, _path} = open_turn(ctx)
    shell!(ctx, Agents.get(ctx.agents, name).session_id)
    open_seen(ctx, id)

    for _ <- 1..4 do
      Agent.update(ctx.clock, &(&1 + 60_000))
      settle(ctx)
    end

    assert stalls(ctx) == []
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    Agent.update(ctx.clock, &(&1 + 60_000))
    taken? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{taken_by: "open_work"}} = cue_until(ctx, id, taken?)
    assert stalls(ctx) == []
  end

  # F-673, `Watchdog.tla`: a delegate's turn runs with no tool call and no turn end. Past the
  # stall bound its parent is told once (StallToldOnce), a restart included; an event starts
  # the time again (StallOnlyPastBound); a later stall is a new one, told too.
  test "a stalled delegate is told to its parent once per stall", ctx do
    opts = ctx.dopts ++ [stall_bound: 60_000]
    ctx = restart_with(ctx, opts)
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    first = stall_seen(ctx, id, :none)

    # 59 s in, a tool call: 60 s from the first read is only 59 s from the call.
    Agent.update(ctx.clock, &(&1 + 59_000))
    hook!(ctx, sid)
    second = stall_seen(ctx, id, first)
    Agent.update(ctx.clock, &(&1 + 59_000))
    settle(ctx)
    assert stalls(ctx) == []

    Agent.update(ctx.clock, &(&1 + 1_000))
    settle(ctx)
    assert [%{to_agent: "main", wake: 1, text: text}] = stalls(ctx)
    assert text =~ "Delegate #{name} has stalled: no tool call and no turn end for at least 60 s"
    assert text =~ "its turn reads running"

    settle(ctx)
    ctx = restart_with(ctx, opts)
    ^second = stall_seen(ctx, id, :none)
    Agent.update(ctx.clock, &(&1 + 60_000))
    settle(ctx)
    assert [_] = stalls(ctx)

    hook!(ctx, sid)
    stall_seen(ctx, id, second)
    Agent.update(ctx.clock, &(&1 + 60_000))
    settle(ctx)
    assert [_, _] = stalls(ctx)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
  end

  # F-860b, `OneWake.tla`: each new offset of a working delegate that a settle reads replaces
  # its stall time, so ten offsets leave one pending `:deadline` timer, not one each. F-860,
  # `CueMerge.tla`: one settle answers every cue and every `:deadline` queued before it starts.
  # The trace session is this test's own: it collects the timers the process arms and counts
  # the settles it runs.
  test "ten offsets of a working delegate leave one timer, and one settle answers the queue",
       ctx do
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, stall_bound: 60_000))
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    first = stall_seen(ctx, id, :none)

    %{wake: %{ref: before}} = state_of(ctx.delegates)
    session = :trace.session_create(:one_wake, self(), [])
    1 = :trace.process(session, ctx.delegates, true, [:call, :arity])
    armed = [{[:_, :_, :deadline, :_], [], [{:return_trace}]}]
    1 = :trace.function(session, {:erlang, :send_after, 4}, armed, [])
    1 = :trace.function(session, {Delegates, :settle, 1}, true, [:local])

    # Each offset a second later on the app's clock, so each stall time is a new one.
    Enum.reduce(1..10, first, fn _, offset ->
      Agent.update(ctx.clock, &(&1 + 1_000))
      hook!(ctx, sid)
      stall_seen(ctx, id, offset)
    end)

    trace_delivered(ctx.delegates)
    %{wake: %{ref: last}} = state_of(ctx.delegates)
    refs = armed_refs([before])
    assert length(refs) > 1
    assert Enum.filter(refs, &is_integer(Process.read_timer(&1))) == [last]
    trace_count({Delegates, :settle, 1})

    :sys.suspend(ctx.delegates)

    for _ <- 1..100 do
      send(ctx.delegates, :deadline)
      Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    end

    :sys.resume(ctx.delegates)
    state_of(ctx.delegates)
    trace_delivered(ctx.delegates)
    # One for all two hundred; a wake of `again/1` that fires after its read brings one more.
    assert trace_count({Delegates, :settle, 1}) in 1..2
    :trace.session_destroy(session)
  end

  # F-860b: a stall is told at its bound by the one wake alone. 59 s in on the app's clock, a
  # settle arms the wake at the bound, the least wait from now; no cue comes after it.
  test "a stall is told at its bound by the one wake, with no cue", ctx do
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, stall_bound: 60_000))
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    stall_seen(ctx, id, :none)
    %{idle: %{^id => %{since: since}}} = state_of(ctx.delegates)

    Agent.update(ctx.clock, &(&1 + 59_000))
    assert %{wake: %{at: at}} = settle(ctx)
    assert at <= since + 60_000
    assert stalls(ctx) == []
    Agent.update(ctx.clock, &(&1 + 1_000))
    assert {:ok, [_]} = await(fn -> nonempty(stalls(ctx)) end)
  end

  # F-860b: a stall notice `Mailbox` did not answer at its bound is owed. The settle that tried
  # it keeps `again_at`, so the next settle tells it, with no cue after the first try.
  test "a stall notice not answered at its bound is told by the next wake, with no cue", ctx do
    ctx = stall_at_bound(ctx, {:unknown, :stand_in})
    assert %{again_at: again, wake: %{ref: ref}} = settle(ctx)
    assert_receive {:not_taken, "stall:" <> _}, scaled(5_000)
    assert is_integer(again) and is_integer(Process.read_timer(ref))
    assert {:ok, [_]} = await(fn -> nonempty(stalls(ctx)) end)
  end

  # F-860b: a refused stall notice, as for a parent that has ended, does not change at the next
  # try. It is tried again after the rest of 60 s on the app's clock, not at each least wait.
  test "a stall notice refused at its bound is tried again after the rest", ctx do
    ctx = stall_at_bound(ctx, {:refused, :stand_in})
    assert %{again_at: nil, wake: %{ref: ref, at: at}} = settle(ctx)
    assert_receive {:not_taken, "stall:" <> _}, scaled(5_000)
    assert at == Agent.get(ctx.clock, & &1) + 60_000
    assert is_integer(Process.read_timer(ref))
  end

  # A working delegate under a stand-in `Mailbox` that answers its first stall notice with
  # `answer`, its stall seen, and the app's clock at the stall bound of 60 s.
  defp stall_at_bound(ctx, answer) do
    standin = start_supervised!({__MODULE__.NotTakenStall, {ctx.mailbox, self(), answer}})
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, stall_bound: 60_000, mailbox: standin))
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    stall_seen(ctx, id, :none)
    Agent.update(ctx.clock, &(&1 + 60_000))
    ctx
  end

  # F-722, F-918, `Watchdog.tla`'s WaitNotStall (Breaks WaitCounts and QueueOnly): the delegate's
  # turn ended with a heavy run open whose lease ask the `Scheduler` holds queued, the one slot
  # held by other work. It waits; it is not stalled. Past both bounds while queued, and again
  # while its job goes on, its parent is told nothing and its row stays running. Once the lease
  # is released, the stall and open bounds count from there.
  test "a delegate whose run waits or goes on is not stalled, and its bounds count after",
       ctx do
    {id, name, _u, _path} = open_turn(ctx)
    %{session_id: sid} = Agents.get(ctx.agents, name)
    {:ok, work} = Agent.start_link(fn -> %{} end)
    # A day: longer than the eight hours of the test's run.
    max_wait = 86_400_000

    sched =
      start_supervised!({
        Scheduler,
        db: Path.join(ctx.dir, "leases.db"),
        host: "test",
        resources: %{"slot" => 1},
        holders: %{"run" => each_key(&Agent.get(work, fn m -> Map.get(m, &1, :live) end))},
        max_wait: max_wait,
        clock: ctx.dopts[:clock]
      })

    run = fn id, module ->
      %{id: id, class: :heavy, module: module, account: nil, units: %{"slot" => 1}}
      |> Map.put(:holder, {"run", id})
    end

    assert {:ok, _} = Scheduler.request(sched, run.("run:other", "other"))
    assert {:queued, %{position: 1}} = Scheduler.request(sched, run.("run:tu-1", name))
    held = &Scheduler.open_runs(sched, module: &1, timeout: &2)
    assert {:ok, %{open: [%{id: "run:tu-1", state: :queued}]}} = held.(name, 5_000)

    # As `Runs.Open.agent/3` answers: the runs' ids.
    runs = fn name, ms ->
      with {:ok, %{open: open} = read} <- held.(name, ms),
           do: {:ok, %{read | open: Enum.map(open, & &1.id)}}
    end

    opts = [stall_bound: 60_000, open_bound: 100_000, scheduler: sched, runs: runs]
    opts = ctx.dopts ++ opts
    ctx = restart_with(ctx, opts)
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)

    {:ok, _} = await(fn -> if Map.has_key?(settle(ctx).open_work, id), do: {:ok, true} end)
    offset = stall_seen(ctx, id, :none)

    # Four hours in the queue: no stall told, and the open bound does not settle the row.
    Agent.update(ctx.clock, &(&1 + 14_400_000))
    settle(ctx)
    assert stalls(ctx) == []
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert %{key: {:stall, ^offset}, told: false} = settle(ctx).idle[id]

    # The slot's holder ends; the queued ask is granted now.
    Agent.update(work, &Map.put(&1, "run:other", :ended))
    Scheduler.cue(sched, %{topic: "jobs"})
    assert_receive {:lease, "run:tu-1", {:ok, _}}, scaled(5_000)
    assert {:ok, %{open: [%{id: "run:tu-1", state: :held}]}} = held.(name, 5_000)

    # Four hours of its job: the same.
    Agent.update(ctx.clock, &(&1 + 14_400_000))
    settle(ctx)
    assert stalls(ctx) == []
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    # Its job ends, and its lease is released now.
    Agent.update(work, &Map.put(&1, "run:tu-1", :ended))
    Scheduler.cue(sched, %{topic: "jobs"})
    now = ctx.dopts[:clock].()
    over = {:ok, %{open: [], ended: now}}
    assert {:ok, _} = await(fn -> if runs.(name, 5_000) == over, do: {:ok, over} end)
    settle(ctx)

    Agent.update(ctx.clock, &(&1 + 59_000))
    settle(ctx)
    assert stalls(ctx) == []

    # The ask is made again a rest after the last one, at the stall's bound here.
    Agent.update(ctx.clock, &(&1 + 1_000))
    settle(ctx)
    assert [%{text: text}] = stalls(ctx)
    assert text =~ "Delegate #{name} has stalled: no tool call and no turn end for at least 60 s"
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    # 100 s from the run's end, not from the turn's first read hours ago, the open bound is
    # reached. Its row's runs were asked 40 s before, so it ends at the next ask (F-927).
    Agent.update(ctx.clock, &(&1 + 40_000))
    settle(ctx)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    Agent.update(ctx.clock, &(&1 + 20_000))

    assert {:ok, %{taken_by: "open_work", text: notice}} =
             cue_until(ctx, id, &(&1.status == "finished" and &1.report == "taken"))

    assert notice =~ "no turn closed it within 100 s"
  end

  # F-877, `Watchdog.tla`'s WaitNotStall: the pass asks for a row's runs only once its stall
  # bound is due, again a rest later while one is open, and tells no stall for it.
  test "the pass asks for a row's open runs only once its stall bound is due", ctx do
    # No work open after its turn, so the open bound asks for no runs: only the pass does.
    {id, sid} = idle_delegate(ctx, "unit/one")
    %{name: name} = Table.get(ctx.dtable, id)
    open = {:ok, %{open: ["run:tu-1"], ended: nil}}
    runs = start_supervised!({__MODULE__.Waits, {self(), open}})
    opts = [stall_bound: 60_000, runs: &__MODULE__.Waits.agent(runs, &1, &2)]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    shell!(ctx, sid, "busy")
    hook!(ctx, sid)
    stall_seen(ctx, id, :none)
    Agent.update(ctx.clock, &(&1 + 59_000))
    settle(ctx)
    refute_received {:asked, ^name}

    Agent.update(ctx.clock, &(&1 + 1_000))
    settle(ctx)
    assert_received {:asked, ^name}
    settle(ctx)
    refute_received {:asked, ^name}
    assert stalls(ctx) == []

    # Over 30 s on: the next ask, a rest after the last, starts the bound at the run's end.
    ended = Agent.get_and_update(ctx.clock, &{&1 + 30_000, &1 + 60_000})
    :ok = __MODULE__.Waits.set(runs, {:ok, %{open: [], ended: ended}})
    assert %{idle: %{^id => %{since: ^ended}}} = settle(ctx)
    assert_received {:asked, ^name}
    assert stalls(ctx) == []

    Agent.update(ctx.clock, &(&1 + 30_000))
    settle(ctx)
    assert_received {:asked, ^name}
    assert [_] = stalls(ctx)
  end

  # F-877, `Watchdog.tla`'s FirstRead: the pass's first read has the delegate idle at its idle
  # bound, and a turn of it runs by the row's own read just before the notice.
  test "a delegate idle in the pass's first read and busy at its second is told nothing", ctx do
    alias __MODULE__.Hold
    registry = start_supervised!({Hold, {ctx.registry, self()}})
    opts = [idle_bound: 60_000, registry: registry]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    {id, sid} = idle_delegate(ctx, "unit/one")
    {:ok, _} = await(fn -> if settle(ctx).idle[id], do: {:ok, 1} end)

    Agent.update(ctx.clock, &(&1 + 60_000))
    :ok = Hold.arm(registry, &(&1 == :read))
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    assert_receive {:holding, :read}, scaled(10_000)
    :ok = Hold.arm(registry, &(&1 == :read))
    :ok = Hold.release(registry)
    assert_receive {:holding, :read}, scaled(10_000)
    shell!(ctx, sid, "busy")
    :ok = Hold.release(registry)

    refute Map.has_key?(state_of(ctx.delegates).idle, id)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert idle_notices(ctx) == []
  end

  # F-877, `OneWake.tla`'s Need: a pass whose first read is not answered decides nothing for any
  # of its rows, and the one wake makes it again a rest later. The clock is moved to just before
  # that rest's end while the read is held; no cue comes after it.
  test "a pass whose first read is not answered is made again by the wake, with no cue", ctx do
    alias __MODULE__.Hold
    projects = %{"app" => %{ctx.dopts[:projects]["app"] | cap: 2}}
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, projects: projects))
    ids = for branch <- ~w(unit/one unit/two), do: elem(idle_delegate(ctx, branch), 0)

    registry = start_supervised!({Hold, {ctx.registry, self()}})
    :ok = Hold.arm(registry, &(&1 == :read))
    held = [projects: projects, idle_bound: 60_000, registry: registry, read_bound: 1_000]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, held))
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    assert_receive {:holding, :read}, scaled(10_000)
    Agent.update(ctx.clock, &(&1 + 59_500))

    # The read is never answered: the pass ends with no row's state.
    assert %{idle: idle, again_at: again} = :sys.get_state(ctx.delegates, scaled(10_000))
    assert idle == %{}
    assert again == Agent.get(ctx.clock, & &1) + 500

    {:ok, _} =
      await(fn ->
        idle = state_of(ctx.delegates).idle
        if Enum.all?(ids, &match?(%{key: {:idle, _}}, idle[&1])), do: {:ok, idle}
      end)

    assert idle_notices(ctx) == []
  end

  # F-877: one read of the session files for all the pass's rows, and one of each account's.
  test "a pass over two delegates reads the session files once", ctx do
    projects = %{"app" => %{ctx.dopts[:projects]["app"] | cap: 2}}
    opts = [projects: projects, idle_bound: 60_000]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    two = for branch <- ~w(unit/one unit/two), do: idle_delegate(ctx, branch)

    {:ok, _} =
      await(fn -> if Enum.all?(two, &settle(ctx).idle[elem(&1, 0)]), do: {:ok, 1} end)

    # An event of each session, so the pass takes in both.
    for {_id, sid} <- two, do: hook!(ctx, sid)

    session = :trace.session_create(:one_read, self(), [])
    1 = :trace.process(session, ctx.delegates, true, [:call, :arity])
    1 = :trace.function(session, {CodingAgentFramework.Registry, :read, 2}, true, [])
    1 = :trace.function(session, {CodingAgentFramework.Registry, :rows, 3}, true, [])
    1 = :trace.function(session, {Delegates, :settle, 1}, true, [:local])
    settle(ctx)
    trace_delivered(ctx.delegates)
    :trace.session_destroy(session)
    calls = traced([])
    settles = Enum.count(calls, &(&1 == {Delegates, :settle, 1}))
    # F-927: that one read is the walk's too, so a settle that picks the rows makes one in all.
    passes = Enum.count(calls, &(&1 == {CodingAgentFramework.Registry, :read, 2}))
    assert passes in 1..settles
    # The settle's look at every row's signs reads the account's files once too.
    rows = Enum.count(calls, &(&1 == {CodingAgentFramework.Registry, :rows, 3}))
    assert rows == settles + passes
  end

  # F-877: the budget's line names the calls, folds and store writes `unbounded` once held.
  test "a slow report's line names its folds and store writes", ctx do
    alias __MODULE__.Hold
    {path, id} = running(ctx, "unit/one", 1)
    mailbox = start_supervised!({Hold, {ctx.mailbox, self()}})
    opts = [mailbox: mailbox, row_budget: 1_000, tell_reserve: 1_500]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    :ok = Hold.arm(mailbox, &match?({:report, _, _}, &1))

    {_, log} =
      own_log(fn ->
        lines(path, [reply("m9", "Done.")])
        assert {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
      end)

    line = ~r/row #{id} \(.*\) took \d+ ms of its 1000 ms budget; .*: (mailbox_report .*)/
    assert [_, spent] = Regex.run(line, own(log, ctx.delegates))
    assert spent =~ ~r/, fold_\w+ \d+ ms/
    assert spent =~ ~r/, store_write \d+ ms/
    assert spent =~ ~r/, unbounded \d+ ms$/m
  end

  # F-903: the line of a long settle says where its time went, and nothing of a file or a text.
  test "a long settle's line says where its time went; an ordinary one logs none", ctx do
    {path, id} = running(ctx, "unit/one", 1)
    name = Table.get(ctx.dtable, id).name
    {_, log} = own_log(fn -> settle(ctx) end)
    refute own(log, ctx.delegates) =~ "Delegates' settle took"

    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, long_settle: 0, stall_bound: 86_400_000))
    settle(ctx)
    lines(path, [tool_line(2)])
    {_, log} = own_log(fn -> settle(ctx) end)

    # The settle that walked the row: a cue of its readers may have brought more.
    row = Enum.find(String.split(own(log, ctx.delegates), "\n"), &(&1 =~ " 1 walked, 1 idle"))
    assert row, log

    line =
      ~r/Delegates' settle took (\d+) ms and left \d+ messages queued: 1 rows looked at, 1 walked, 1 idle steps; the look (\d+) ms \((.*)\); asked (.*); left over (\d+) ms; slowest row (\S+) \d+ ms$/

    assert [_, total, look, signs, asked, left, ^name] = Regex.run(line, row)
    # The reads with no bound of their own are in it too, each under its name.
    for part <- ~w(transcript_places intake_marks registry_rows),
        do: assert(signs =~ "#{part} 1x")

    assert asked =~ "rows_moving 1x"
    assert asked =~ "store_read "
    assert asked =~ "transcript_read "
    refute row =~ Path.basename(path, ".jsonl") or row =~ "Look."

    # Nothing is counted twice: the times add up to the whole, but for each one's part of a ms.
    parts = for [_, ms] <- Regex.scan(~r/x (\d+) ms/, asked), do: String.to_integer(ms)
    sum = Enum.sum([String.to_integer(look), String.to_integer(left) | parts])
    assert_in_delta sum, String.to_integer(total), length(parts) + 2
  end

  # An interactive delegate whose brief's turn ended with no reply: its id and session.
  # F-877 (`model/tla/RowMoves.tla`): a settle walks only the rows that moved. Two delegates run
  # idle, and nothing moves until a test moves it.
  describe "the rows a settle walks (F-877)" do
    setup ctx do
      projects = %{"app" => %{ctx.dopts[:projects]["app"] | cap: 2}}
      registry = start_supervised!({__MODULE__.Hold, {ctx.registry, self()}})
      opts = [projects: projects, registry: registry, idle_bound: 60_000]
      ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
      [one, two] = for branch <- ~w(unit/one unit/two), do: idle_delegate(ctx, branch)
      Map.merge(ctx, %{held: registry, one: one, two: two})
    end

    test "are none once nothing moved, and else the one that did", %{one: {one, sid}} = ctx do
      still!(ctx)

      # NoPlace: its transcript has a new line.
      path = transcript_path(ctx, sid)
      lines(path, [%{"type" => "system", "subtype" => "note"}])
      assert walked(ctx) == [one]
      still!(ctx)

      # NoHook: `Intake` holds a new event of its session.
      hook!(ctx, sid)
      assert walked(ctx) == [one]
      still!(ctx)

      # NoFile: its session file says something else.
      shell!(ctx, sid, "busy")
      assert walked(ctx) == [one]
      still!(ctx)

      # NoRow: another writer changed its row.
      Table.update(ctx.dtable, one, reason: "moved")
      assert walked(ctx) == [one]
    end

    # Without one no cue says that a process ended, so its row would stay open.
    test "need a Registry with an interval: one with none stops Delegates by name", ctx do
      still = [programs: programs(), accounts: %{}, db: Path.join(ctx.dir, "still.db")]
      still = start_supervised!(Supervisor.child_spec({Registry, still}, id: :still))
      assert {:ok, nil} = Registry.interval(still)
      assert {:ok, 3_600_000} = Registry.interval(ctx.registry)

      opts = Keyword.put(ctx.dopts, :registry, still)
      assert {:ok, {_, ref}} = :gen_server.start_monitor(Delegates, opts, [])
      assert_receive {:DOWN, ^ref, :process, _, {:bad, :registry_interval}}, scaled(5_000)
    end

    # NoTopic.
    test "are found by the cues of every part a sign is read from" do
      topics = Delegates.reads().topics
      assert Enum.all?(~w(stream transcripts sessions mailbox registry intake), &(&1 in topics))
    end

    # NoMail: only its cue tells what `Mailbox` answers, so the rows that asked it are walked.
    test "are those whose step asked Mailbox when a mailbox cue came", ctx do
      %{mailed: mailed} = still!(ctx)
      asked = Enum.sort(for {:row, id} <- mailed, do: id)
      {steps, s} = steps(ctx, "mailbox")
      assert steps == asked
      refute s.mail

      # One of any other topic walks none of them.
      assert walked(ctx) == []
    end

    # RestartTrusts: what an earlier process walked is nothing a new one may stand on.
    test "are all of them at a start", %{one: {one, _}, two: {two, _}} = ctx do
      still!(ctx)
      ctx = restart_with(ctx, Keyword.put(ctx.dopts, :registry, ctx.held))
      %{looked: looked} = state_of(ctx.delegates)
      assert Map.has_key?(looked, {:row, one}) and Map.has_key?(looked, {:row, two})
    end

    # SignAfter: a line that comes while the row's step is under way is not in the sign kept.
    test "take in one that moved again during its own step", %{one: {one, sid}} = ctx do
      still!(ctx)
      path = transcript_path(ctx, sid)
      hook!(ctx, sid)
      :ok = __MODULE__.Hold.arm(ctx.held, &(&1 == :read))
      Delegates.cue(ctx.delegates, %{topic: "intake:test:work"})
      assert_receive {:holding, :read}, scaled(10_000)
      lines(path, [%{"type" => "system", "subtype" => "note"}])
      {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts])
      :ok = __MODULE__.Hold.release(ctx.held)
      state_of(ctx.delegates)
      assert walked(ctx) == [one]
      still!(ctx)
    end

    # CutForgets: its step's read was not answered, so it is owed, with the timer to bring it.
    test "take in one whose step was cut, though nothing moved since", ctx do
      %{one: {one, sid}} = ctx
      opts = [registry: ctx.held, read_bound: 1_000]
      ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
      still!(ctx)
      reader = GenServer.whereis(ctx.dopts[:transcripts])
      :ok = :sys.suspend(reader)
      on_exit(fn -> if Process.alive?(reader), do: :sys.resume(reader) end)
      hook!(ctx, sid)
      s = settle_only(ctx)
      assert MapSet.member?(s.owed, {:row, one})
      assert is_integer(s.again_at)
      :ok = :sys.resume(reader)

      # Its rest is over: the time alone brings nothing of what the parts hold.
      Agent.update(ctx.clock, &(&1 + 300_000))
      assert one in walked(ctx)
      refute MapSet.member?(state_of(ctx.delegates).owed, {:row, one})
    end

    # LookAll and SkipForgets: a busy store stops the settle at its first row, so neither row
    # was walked, though the look has read the signs of both.
    test "take in those a busy store left unwalked, though nothing moved since", ctx do
      %{one: {one, sid}, two: {two, other}} = ctx
      still!(ctx)

      CodingAgentFramework.Store.query(
        ctx.dtable,
        "CREATE TRIGGER cut BEFORE UPDATE OF status ON delegates " <>
          "BEGIN SELECT RAISE(ABORT, 'database is locked'); END",
        []
      )

      lines(transcript_path(ctx, sid), [reply("m1", "Built.")])
      hook!(ctx, other)
      cue_read(ctx)
      %{owed: owed} = :sys.get_state(ctx.delegates, scaled(20_000))
      assert MapSet.member?(owed, {:row, one}) and MapSet.member?(owed, {:row, two})
      assert %{status: "running"} = Table.get(ctx.dtable, one)

      CodingAgentFramework.Store.query(ctx.dtable, "DROP TRIGGER cut", [])
      assert walked(ctx) == Enum.sort([one, two])
      assert %{status: "finished", report: "taken"} = Table.get(ctx.dtable, one)
    end

    # FileFromLook: the look read the session file idle, and the step decides on a newer one.
    test "are decided on the session file as it is after their reply", ctx do
      %{one: {one, sid}} = ctx
      still!(ctx)
      lines(transcript_path(ctx, sid), [reply("m1", "Built.")])
      {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts])
      :ok = __MODULE__.Hold.arm(ctx.held, &(&1 == :read))
      Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
      assert_receive {:holding, :read}, scaled(10_000)
      shell!(ctx, sid)
      :ok = __MODULE__.Hold.release(ctx.held)
      state_of(ctx.delegates)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, one)
    end

    # UnreadSame: a sign not read is not a sign that did not move.
    test "take in one whose sign was not read when it moved", %{one: {one, sid}} = ctx do
      still!(ctx)
      shell!(ctx, sid, "busy")
      {:ok, _} = Registry.read(ctx.registry)
      :ok = __MODULE__.Hold.arm(ctx.held, &(&1 == {:rows, "work"}))
      Delegates.cue(ctx.delegates, %{topic: "registry:test:work"})
      assert_receive {:holding, _}, scaled(10_000)
      # The look's own bound ends its wait.
      s = :sys.get_state(ctx.delegates, scaled(20_000))
      :ok = __MODULE__.Hold.release(ctx.held)
      assert is_integer(s.again_at)
      assert walked(ctx) == [one]
    end
  end

  # F-927 (`model/tla/RowMoves.tla`'s PassReplies, PassFiles, PassMail and StepAct): a settle
  # asks each part once for all the rows it walks, and again only for a row it acts on. Counted
  # by the calls `Delegates` makes, not by time.
  describe "the reads a settle's rows share (F-927)" do
    test "are one a part, for 30 rows that decide nothing", ctx do
      ctx = restart_with(ctx, ctx.dopts ++ [end_bound: 86_400_000])
      made = made_rows(ctx, 30)
      still!(ctx)
      {asked, walked} = one_settle(ctx, fn -> move_rows(ctx, made) end)
      assert length(walked) == 30

      assert asked[{:transcripts, :read}] == 1
      assert asked[{:registry, :read}] == 1
      assert asked[{:mailbox, :due}] == 1
      refute asked[{:mailbox, :open_to}]
      refute asked[{:mailbox, :answer_to}]
    end

    test "are one a part, and one transcript more for the one of 31 that reports", ctx do
      {id, sid} = idle_delegate(ctx, "unit/one")
      ctx = restart_with(ctx, ctx.dopts ++ [end_bound: 86_400_000])
      made = made_rows(ctx, 30)
      still!(ctx)

      {asked, walked} =
        one_settle(ctx, fn ->
          move_rows(ctx, made)
          lines(transcript_path(ctx, sid), [reply("m1", "Built.")])
        end)

      assert length(walked) == 31
      assert %{status: "finished", text: "Built."} = Table.get(ctx.dtable, id)
      assert asked[{:transcripts, :read}] == 2
      assert asked[{:registry, :read}] == 1
      assert asked[{:mailbox, :due}] == 1
      refute asked[{:mailbox, :open_to}]
    end

    # PassCut for one row: the read answers, and says which transcript it could not read.
    test "leave owed only the row whose transcript was not read", ctx do
      ctx = restart_with(ctx, ctx.dopts ++ [end_bound: 86_400_000])
      [bad | _] = made = made_rows(ctx, 3)
      still!(ctx)
      File.chmod!(bad.path, 0)
      on_exit(fn -> File.chmod(bad.path, 0o644) end)
      {_asked, walked} = one_settle(ctx, fn -> move_rows(ctx, made) end)
      assert length(walked) == 3
      %{owed: owed, shared: nil} = state_of(ctx.delegates)
      assert for(m <- made, MapSet.member?(owed, {:row, m.id}), do: m.id) == [bad.id]

      # Its rest over, the next settle reads it anew.
      File.chmod!(bad.path, 0o644)
      Agent.update(ctx.clock, &(&1 + 60_000))
      {asked, walked} = one_settle(ctx, fn -> :ok end)
      assert walked == [bad.id]
      assert asked[{:transcripts, :read}] == 1
      refute MapSet.member?(state_of(ctx.delegates).owed, {:row, bad.id})
    end

    # PassCut for the part: no answer at all, once, twice and a third time.
    test "leave all their rows owed when a part does not answer, and say so once", ctx do
      ctx = restart_with(ctx, ctx.dopts ++ [read_bound: 200, end_bound: 86_400_000])
      made = made_rows(ctx, 3)
      rested!(ctx)
      reader = GenServer.whereis(ctx.dopts[:transcripts])
      :ok = :sys.suspend(reader)
      on_exit(fn -> if Process.alive?(reader), do: :sys.resume(reader) end)

      logs =
        for _ <- 1..3 do
          {s, log} =
            own_log(fn ->
              move_rows(ctx, made)
              settle_only(ctx)
            end)

          for m <- made, do: assert(MapSet.member?(s.owed, {:row, m.id}))
          assert is_integer(s.again_at)
          # Past any rest a cut read began.
          Agent.update(ctx.clock, &(&1 + 300_000))
          own(log, ctx.delegates) =~ "the transcripts was not answered twice in a row"
        end

      assert logs == [false, true, false]
    end

    # A row the settle's budget did not reach keeps nothing of what that settle shared.
    test "are made anew for a row the last settle did not reach", ctx do
      ctx = restart_with(ctx, ctx.dopts ++ [finished_budget: 0, end_bound: 86_400_000])
      made = made_rows(ctx, 3)

      for _ <- 1..2 do
        {asked, walked} = one_settle(ctx, fn -> move_rows(ctx, made) end)
        assert length(walked) == 3
        assert asked[{:transcripts, :read}] == 1
        s = state_of(ctx.delegates)
        assert s.shared == nil
        for m <- made, do: assert(MapSet.member?(s.owed, {:row, m.id}))
      end
    end

    # TrustReply: the turn goes on after its reply was read, and the session file says idle.
    test "do not report a turn that went on after them", ctx do
      alias __MODULE__.Hold
      registry = start_supervised!({Hold, {ctx.registry, self()}})
      ctx = restart_with(ctx, Keyword.put(ctx.dopts, :registry, registry))
      {id, sid} = idle_delegate(ctx, "unit/one")
      still!(ctx)
      path = transcript_path(ctx, sid)
      lines(path, [reply("m1", "I look first.")])
      {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts])
      :ok = Hold.arm(registry, &(&1 == :read))
      Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
      assert_receive {:holding, :read}, scaled(10_000)
      lines(path, [tool_line(2), reply("m3", "Built.")])
      :ok = Hold.release(registry)

      assert %{owed: owed} = state_of(ctx.delegates)
      assert MapSet.member?(owed, {:row, id})
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
      assert {:ok, %{text: "Built."}} = cue_until(ctx, id, &(&1.status == "finished"))
    end

    # TrustGone: the shared read found no place of the transcript, and the second look has no
    # answer. Both were nil once, so the process gone was settled on a reply no look confirmed.
    test "do not settle a process gone when the second look has no answer", ctx do
      {path, id} = running(ctx, "unit/one", 1)
      %{name: name} = Table.get(ctx.dtable, id)
      settled!(ctx, name)
      :ok = :sys.suspend(ctx.delegates)
      lines(path, [reply("m9", "Done.")])
      assert {:ok, _} = Sessions.stop(ctx.dopts[:sessions], name, press: @press)

      lost = start_supervised!({__MODULE__.PlaceLost, ctx.dopts[:transcripts]})
      ctx = restart_with(ctx, Keyword.put(ctx.dopts, :transcripts, lost))
      assert %{owed: owed} = :sys.get_state(ctx.delegates, scaled(20_000))
      assert %{table: nil} = state_of(lost)
      assert MapSet.member?(owed, {:row, id})
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

      # A look that answers settles it.
      ctx = restart_with(ctx, ctx.dopts)
      assert {:ok, %{text: "Done."}} = cue_until(ctx, id, &(&1.status == "finished"))
    end

    # EndFromPass: a message stored after the shared read of `Mailbox` keeps its delegate.
    test "do not end a delegate a message came to after them", ctx do
      alias __MODULE__.Hold
      {_path, id} = finished_taken(ctx)
      %{name: name, brief_uuid: u} = Table.get(ctx.dtable, id)
      # Only a delegate whose report was delivered is quiet.
      assert {:ok, %{status: "delivered"}} = settled(ctx, u)
      parent_takes(ctx, u)
      registry = start_supervised!({Hold, {ctx.registry, self()}})
      opts = [registry: registry, end_bound: 60_000]
      ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
      {:ok, _} = await(fn -> if settle(ctx).quiet[id], do: {:ok, :quiet} end)

      Agent.update(ctx.clock, &(&1 + 60_000))
      :ok = Hold.arm(registry, &(&1 == :read))
      Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
      assert_receive {:holding, :read}, scaled(10_000)
      # The next read of the session files is the end's own, after the settle's of `Mailbox`.
      :ok = Hold.arm(registry, &(&1 == :read))
      :ok = Hold.release(registry)
      assert_receive {:holding, :read}, scaled(10_000)
      assert {:ok, _} = Mailbox.message(ctx.mailbox, "main", name, "One thing more.")
      :ok = Hold.release(registry)

      refute Map.has_key?(state_of(ctx.delegates).quiet, id)
      assert Agents.get(ctx.agents, name).status == "running"
    end

    test "ask for a waiting row's open runs at most once a rest", ctx do
      {id, name, _u, path} = open_turn(ctx)
      sid = Path.basename(path, ".jsonl")
      runs = start_supervised!({__MODULE__.Waits, {self(), {:ok, %{open: [], ended: nil}}}})
      asks = &__MODULE__.Waits.agent(runs, &1, &2)
      ctx = restart_with(ctx, ctx.dopts ++ [runs: asks])

      # A new process asks at its first step of the row, and then not at each.
      {:ok, _} = await(fn -> if settle(ctx).open_work[id], do: {:ok, true} end)
      assert_received {:asked, ^name}

      for ms <- [0, 30_000, 29_999] do
        Agent.update(ctx.clock, &(&1 + ms))
        hook!(ctx, sid)
        settle(ctx)
      end

      refute_received {:asked, ^name}

      Agent.update(ctx.clock, &(&1 + 1))
      hook!(ctx, sid)
      settle(ctx)
      assert_received {:asked, ^name}
      refute_received {:asked, ^name}
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    end
  end

  # `n` finished interactive delegates whose reports were taken and whose processes read as
  # running, each with a transcript of its brief's turn, written as such ones leave them.
  defp made_rows(ctx, n) do
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    base = %{host: "test", kind: "delegate", parent: "main", project: "app", role: "parent"}
    base = Map.merge(base, %{account: "work", cwd: ctx.dir, deadline: 0})

    for i <- 1..n do
      name = "app-made-#{i}"
      sid = "00000000-0000-4000-9000-#{String.pad_leading("#{i}", 12, "0")}"
      agent = Map.merge(base, %{name: name, session_id: sid, socket: name})
      agent_id = Sessions.Table.starting(ctx.table, agent)
      :ok = Sessions.Table.update(ctx.table, agent_id, status: "running")

      uuid = CodingAgentFramework.Stream.uuid()
      row = %{host: "test", name: name, branch: "unit/x", model: "opus", brief_uuid: uuid}
      id = Table.starting(ctx.dtable, Map.put(row, :deadline, 0))
      :ok = Table.update(ctx.dtable, id, status: "finished", report: "taken", text: "Done.")

      {:ok, path} = Transcripts.path(dir, ctx.dir, sid)
      lines(path, [user("Look.\n\n[delivery #{uuid}]"), reply("m1", "Done.")])
      %{id: id, path: path}
    end
  end

  # Another writer changed each of these rows, so the next settle walks them.
  defp move_rows(ctx, made) do
    moved = "moved #{System.unique_integer([:positive])}"
    for m <- made, do: :ok = Table.update(ctx.dtable, m.id, reason: moved)
  end

  # The first settle after `change`: what it asked of the readers and `Mailbox`, counted by the
  # part and the request, and the rows it walked. A trace session of its own, as other files'
  # tests trace too.
  defp one_settle(ctx, change) do
    pid = ctx.delegates
    :ok = :sys.suspend(pid)
    change.()
    Transcripts.read(ctx.dopts[:transcripts])
    Registry.read(ctx.registry)
    returns = [{:_, [], [{:return_trace}]}]
    session = :trace.session_create(:one_settle, self(), [])
    1 = :trace.process(session, pid, true, [:call])
    1 = :trace.function(session, {GenServer, :call, 3}, true, [:local])
    1 = :trace.function(session, {Delegates, :settle, 1}, returns, [:local])
    1 = :trace.function(session, {Delegates, :settle_row, 3}, true, [:local])
    Delegates.cue(pid, %{topic: "transcripts:test:work"})
    :ok = :sys.resume(pid)
    :sys.get_state(pid, scaled(20_000))
    ref = :trace.delivered(session, pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
    :trace.session_destroy(session)

    parts = %{ctx.dopts[:transcripts] => :transcripts, ctx.registry => :registry}
    parts = Map.put(parts, ctx.mailbox, :mailbox)
    calls = first_settle([])

    asked =
      for {GenServer, :call, [server, request, _]} <- calls,
          part = parts[server],
          do: {part, request_name(request)}

    rows = for {Delegates, :settle_row, [_s, row, _agent]} <- calls, do: row.id
    {Enum.frequencies(asked), Enum.uniq(rows)}
  end

  defp request_name({:by, _deadline, request}), do: request_name(request)
  defp request_name(request) when is_tuple(request), do: elem(request, 0)
  defp request_name(request), do: request

  # The calls up to the first settle's end; those after it are taken from the mailbox too.
  defp first_settle(calls) do
    receive do
      {:trace, _, :call, mfa} -> first_settle([mfa | calls])
      {:trace, _, :return_from, {Delegates, :settle, 1}, _} -> traced([]) && calls
    after
      0 -> flunk("no settle ended")
    end
  end

  # The settles go on until one walks no row; its state.
  defp still!(ctx) do
    {:ok, s} =
      await(
        fn ->
          case steps(ctx, "transcripts:test:work") do
            {[], s} -> {:ok, s}
            {ids, _} -> {:not_yet, ids}
          end
        end,
        scaled(60_000)
      )

    s
  end

  # As `still!/1`, with no read that ran out on the way left behind: such a one lets its row
  # rest, and a resting row's next step asks no transcript.
  defp rested!(ctx) do
    {:ok, _} =
      await(
        fn ->
          Agent.update(ctx.clock, &(&1 + 300_000))

          case steps(ctx, "transcripts:test:work") do
            {[], %{rests: rests, silent: silent}} when rests == %{} and silent == %{} ->
              {:ok, :rested}

            {ids, s} ->
              {:not_yet, ids, s.rests, s.silent}
          end
        end,
        scaled(60_000)
      )
  end

  defp walked(ctx), do: elem(steps(ctx, "transcripts:test:work"), 0)

  # The rows one cue of `topic` had walked, once the readers have read, and the state after it.
  defp steps(ctx, topic) do
    pid = ctx.delegates
    Transcripts.read(ctx.dopts[:transcripts])
    Registry.read(ctx.registry)
    state_of(pid)
    row = {Delegates, :settle_row, 3}
    :erlang.trace_pattern(row, true, [:local])
    :erlang.trace(pid, true, [:call])
    Delegates.cue(pid, %{topic: topic})
    s = state_of(pid)
    :erlang.trace(pid, false, [:call])
    trace_delivered(pid)
    :erlang.trace_pattern(row, false, [:local])
    {Enum.sort(for {_, :settle_row, [_, row, _]} <- traced([]), do: row.id), s}
  end

  defp transcript_path(ctx, sid) do
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    [path] = Path.wildcard(Path.join([dir, "projects", "*", sid <> ".jsonl"]))
    path
  end

  defp idle_delegate(ctx, branch) do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", branch, "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    {:ok, _} = await(fn -> if text in ScreenStandIn.prompts(ctx.dir), do: {:ok, text} end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered_among(ctx, u) end)
    {id, sid}
  end

  defp idle_notices(ctx) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    Enum.filter(rows, &String.starts_with?(&1.reply_to || "", "key:idle:"))
  end

  defp traced(calls) do
    receive do
      {:trace, _, :call, mfa} -> traced([mfa | calls])
    after
      0 -> calls
    end
  end

  # F-454, `Delegate.tla`'s StopUnreported: the brief's turn ended with no reply text, so the
  # delegate has no report and never will by that turn. Its parent's stop ends it, its row
  # `finished` with report `unreported`, instead of refusing `{:report, "none"}` for ever.
  test "a parent's stop ends an interactive delegate idle with no report", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert :ok = Delegates.fix_check(:end, state)

    # The session file reads idle, but no later turn has closed the brief's: its reply may
    # still come, so the stop is refused as before. A refusal means it still runs (F-461).
    assert {:refused, {:report, "none", %{why: "reply"}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    # Its work went on in a later turn (a message, a run's notice), which closed the brief's
    # with no reply. Now the stop ends it.
    lines(path, [user("Is it green?"), reply("m1", "Green.")])
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)

    assert {:ok, _} =
             await(fn -> if Agents.free?(Agents.get(ctx.agents, name)), do: {:ok, 1} end)

    # F-461: a second stop answers that it is already stopped, and writes nothing.
    assert_already_stopped(ctx, id, name)

    # Its process gone, a cue reads the row again: it is not resumed, and stays as it ended.
    cue_read(ctx)
    state_of(ctx.delegates)
    assert %{status: "finished", report: "unreported", resumes: 0} = Table.get(ctx.dtable, id)

    # Its agent row ends, so it no longer holds its parent's place under the cap.
    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Agents.ended?(Agents.get(ctx.agents, name)), do: {:ok, true}
      end)

    # F-461: a stop after it ended is answered the same way.
    assert_already_stopped(ctx, id, name)
  end

  # F-622, `Delegate.tla`'s EndedStays: a settle serves a stop between two of its rows (F-344),
  # and the stop of a delegate with no report writes its row `finished` there. The settle then
  # walked the row as it read it at its start, `running`; its process gone, it read as killed,
  # and the delegate its parent had ended was resumed. Here two starts a restart cut come first
  # in the walk: the stop is served after the first, and the second's step is held until the
  # stop has answered and the process is gone.
  test "a parent's stop served within a settle is not resumed by that settle", ctx do
    standin = start_supervised!({__MODULE__.HeldCut, {ctx.mailbox, self()}})
    :ok = stop_supervised(Delegates)
    opts = Keyword.merge(ctx.dopts, mailbox: standin, start_id: "now")
    child = Supervisor.child_spec({Delegates, opts}, id: :held_cut, restart: :temporary)
    ctx = Map.put(ctx, :delegates, start_supervised!(child))

    for name <- ["cut-1", "cut-2"] do
      start = %{host: "test", name: name, branch: "unit/" <> name, model: "opus"}

      start =
        Map.merge(start, %{
          brief_uuid: CodingAgentFramework.Stream.uuid(),
          # An hour past the test's clock, which moves only when the test moves it: the deadline
          # never comes. A deadline past the 2^32 - 1 ms a timer takes stopped the new process
          # whenever its first settle read these rows.
          deadline: ctx.dopts[:clock].() + 3_600_000,
          start_id: "then"
        })

      Table.starting(ctx.dtable, start)
    end

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text), user("Is it green?"), reply("m1", "Green.")])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert :ok = Delegates.fix_check(:end, state)

    # The cue first, then the stop, so the stop waits in the settle's queue.
    :ok = __MODULE__.HeldCut.arm(standin, "cut-2")
    :ok = :sys.suspend(ctx.delegates)
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    {:ok, _} = await(fn -> queued(ctx.delegates, 1) end)
    stop = Task.async(fn -> Delegates.fix(ctx.delegates, "main", name, :end, state) end)
    {:ok, _} = await(fn -> queued(ctx.delegates, 2) end)
    :ok = :sys.resume(ctx.delegates)

    assert_receive {:holding, "cut-2"}, scaled(10_000)
    assert {:ok, {:stopped, :unreported}} = Task.await(stop, scaled(60_000))
    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)

    assert {:ok, _} =
             await(fn -> if Agents.free?(Agents.get(ctx.agents, name)), do: {:ok, 1} end)

    # The settle walks the delegate's row next, its process gone: it is not resumed.
    :ok = __MODULE__.HeldCut.release(standin)
    state_of(ctx.delegates)
    assert %{status: "finished", report: "unreported", resumes: 0} = Table.get(ctx.dtable, id)
    assert Agents.free?(Agents.get(ctx.agents, name))
    assert {:ok, [^text]} = {:ok, ScreenStandIn.prompts(ctx.dir)}
  end

  # F-627, `Delegate.tla`'s IdleToldRunning: the idle pass after the walk serves a stop between
  # two of its rows (F-360), and the stop of a delegate with no report writes its row `finished`
  # there while its process still runs idle. The pass stepped the row as it read it at its
  # start, `running`, and told the parent that its ended delegate was idle with no report.
  # Here the pass is held at an earlier delegate's row until the stop is queued, and the stop's
  # end of the process is held until the pass is done.
  test "a parent's stop served within the idle pass is not told idle by that pass", ctx do
    alias __MODULE__.Hold
    mailbox = start_supervised!({Hold, {ctx.mailbox, self()}}, id: :hold_mailbox)
    sessions = start_supervised!({Hold, {ctx.dopts[:sessions], self()}}, id: :hold_sessions)
    :ok = stop_supervised(Delegates)
    projects = %{"app" => %{ctx.dopts[:projects]["app"] | cap: 2}}
    held = [mailbox: mailbox, sessions: sessions, idle_bound: 60_000, projects: projects]

    child =
      Supervisor.child_spec({Delegates, Keyword.merge(ctx.dopts, held)},
        id: :held,
        restart: :temporary
      )

    delegates = start_supervised!(child)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")

    # The first only idles; the second's brief turn was closed by a prompt's, with no report.
    [first, last] =
      for {branch, later} <- [
            {"unit/one", []},
            {"unit/two", [user("Green?"), reply("m1", "Yes.")]}
          ] do
        assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
                 Delegates.start_delegate(delegates, "main", "app", branch, "opus", "Look.",
                   interactive: true
                 )

        text = "Look.\n\n[delivery #{u}]"
        {:ok, _} = await(fn -> if text in ScreenStandIn.prompts(ctx.dir), do: {:ok, text} end)
        {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
        lines(path, [user(text) | later])
        {:ok, _} = await(fn -> delivered_among(ctx, u) end)
        %{id: id, name: name}
      end

    {:ok, _} =
      await(fn ->
        cue_read(ctx, delegates)
        idle = state_of(delegates).idle
        if idle[first.id] && idle[last.id], do: {:ok, idle}
      end)

    {:ok, state} = Delegates.fix_state(delegates, "main", last.name)
    assert :ok = Delegates.fix_check(:end, state)

    # Past the idle bound, the pass reaches the first row and is held there.
    {one, two} = {first.name, last.name}
    :ok = Hold.arm(mailbox, &match?({:open_to, ^one, _}, &1))
    Agent.update(ctx.clock, &(&1 + 60_000))
    Delegates.cue(delegates, %{topic: "transcripts:test:work"})
    assert_receive {:holding, {:open_to, ^one, _}}, scaled(10_000)

    # The stop waits in the pass's queue; served after the first row, its end is held.
    :ok = Hold.arm(sessions, &match?({{:stop, ^two, _, _, _, _, _}, _}, &1))
    stop = Task.async(fn -> Delegates.fix(delegates, "main", two, :end, state) end)
    {:ok, _} = await(fn -> queued_stop(delegates, two) end)
    :ok = Hold.release(mailbox)
    assert_receive {:holding, {{:stop, ^two, _, _, _, _, _}, _}}, scaled(10_000)

    # The pass steps the second row with its process still idle: it was ended, so no notice.
    state_of(delegates)
    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, last.id)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    told = for %{from_agent: "framework", kind: "msg", text: text} <- rows, do: text
    assert Enum.any?(told, &(&1 =~ "Delegate #{one} is idle with no report"))
    refute Enum.any?(told, &(&1 =~ "Delegate #{two} is idle"))

    :ok = Hold.release(sessions)
    assert {:ok, {:stopped, :unreported}} = Task.await(stop, scaled(60_000))
  end

  defp queued_stop(pid, name) do
    {:messages, messages} = Process.info(pid, :messages)

    if Enum.any?(messages, &match?({:"$gen_call", _, {:fix, _, ^name, :end, _, _}}, &1)),
      do: {:ok, name}
  end

  defp queued(pid, n) do
    with {:message_queue_len, len} when len >= n <- Process.info(pid, :message_queue_len),
         do: {:ok, len}
  end

  # F-516, `StopClaim.tla`'s ForcedStops and StopChecks: the brief's turn holds no reply and no
  # later turn closed it, so the delegate may never report. A parent's stop is still refused
  # report `none`; the operator's forced stop ends it, its row `finished` and `unreported`.
  test "the operator's forced stop ends an interactive delegate with report none", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:refused, {:report, "none", %{why: "reply"}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert :ok = Delegates.fix_check({:end, :force}, state)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, {:end, :force}, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)

    # Its process gone, it is not resumed, and its agent row ends: its place under the cap is
    # free.
    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Agents.ended?(Agents.get(ctx.agents, name)), do: {:ok, true}
      end)

    assert %{status: "finished", report: "unreported", resumes: 0} = Table.get(ctx.dtable, id)
  end

  # F-503b, fact 1 (`Stall.tla`'s Stop at an unreadable screen): a delegate with no report
  # whose screen no fixture matches cannot be told idle, so its brief's turn is never closed
  # and the stop was refused `{:report, "none"}` for hours. Its parent's stop now ends it; its
  # branch and worktree stay.
  test "a parent's stop ends a delegate with no report whose screen is unreadable", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    cwd = Agents.get(ctx.agents, name).cwd
    {:ok, path} = Transcripts.path(dir, cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered(ctx, u) end)

    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).marks, {sid, u}), do: {:ok, true}
      end)

    # Ctrl-G makes the stand-in draw its garbled pane, which no fixture matches.
    {:ok, panes} = Tmux.list_panes(ctx.server)
    %{pane: pane} = Enum.find(panes, &match?(%{tag: ^name}, &1))
    assert {:ok, :sent} = Tmux.write(ctx.server, pane, name, {:keys, ["C-g"]})

    {:ok, _} =
      await(fn ->
        case Tmux.capture(ctx.server, pane, name) do
          {:ok, %{text: screen}} -> if screen =~ "Background shell command", do: {:ok, screen}
          _ -> nil
        end
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, :unreported}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
    assert File.dir?(cwd)
    assert {_, 0} = System.cmd("git", ["-C", cwd, "rev-parse", "--verify", "unit/one"])
  end

  # F-461: a stop of a delegate already stopped answers ok and writes nothing. Until its agent
  # row has ended, the first stop's own cue may still end it, so only an ended one is compared
  # whole; before, the delegate row keeps its status and report.
  defp assert_already_stopped(ctx, id, name) do
    {row, agent} = {Table.get(ctx.dtable, id), Agents.get(ctx.agents, name)}
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert {:ok, :already_stopped} = Delegates.fix_check(:end, state)
    assert {:ok, :already_stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
    after_stop = {Table.get(ctx.dtable, id), Agents.get(ctx.agents, name)}

    if Agents.ended?(agent),
      do: assert(after_stop == {row, agent}),
      else: assert(%{status: "finished", report: "unreported"} = elem(after_stop, 0))

    assert Agents.free?(elem(after_stop, 1))
  end

  # F-180: a builder waiting on a startup dialog that nothing answers is `dialog` by its turn,
  # never idle with no report, past its idle bound too: no session file exists while the dialog
  # is shown, and its row is the evidence. (The prompt and its parent's one notice are
  # `Prompts`', F-179.)
  test "an interactive delegate on a dialog is `dialog`, never idle with no report", ctx do
    Process.exit(ctx.delegates, :kill)
    # A Sessions whose app answers no dialog, so a person must: a start's menu (F-203) after
    # the trust dialog, which the operator's rule presses in the worktree (F-286; the imports
    # dialog too, F-313).
    asking =
      Supervisor.child_spec({Sessions, ctx.opts ++ [inlet: ctx.dopts[:inlet]]}, id: :asking)

    sessions = start_supervised!(asking)

    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust, :menu])

    launch = Keyword.put(ctx.dopts[:launch], :claude, claude)
    opts = Keyword.merge(ctx.dopts, sessions: sessions, idle_bound: 60_000, launch: launch)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)

    started =
      Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Look.",
        interactive: true
      )

    # The start answers unknown while the dialog waits, and the delegate row stays starting: its
    # turn has not begun, so nothing reads it idle.
    assert started == {:unknown, {:dialog, :start_menu}}

    {:ok, %{name: name} = row} =
      await(fn ->
        case Agents.read_tree(ctx.agents) do
          [%{name: name}] ->
            with %{status: "dialog"} = row <- Agents.get(ctx.agents, name), do: {:ok, row}

          _ ->
            :none
        end
      end)

    assert SessionsTurn.of(row, %{files: [], waiter: false}) == :dialog

    # Past the bound, nothing tells the parent it is idle.
    for _ <- 1..2 do
      cue_read(ctx, delegates)
      state_of(delegates)
      Agent.update(ctx.clock, &(&1 + 60_000))
    end

    Delegates.cue(delegates, %{topic: "registry:test:work"})
    assert state_of(delegates).idle == %{}
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    refute Enum.any?(rows, &(&1.text =~ "idle with no report"))
    assert ScreenStandIn.prompts(ctx.dir) == []
    assert Agents.get(ctx.agents, name).status == "dialog"
    assert [%{status: "starting", report: "none"}] = Table.latest(ctx.dtable, "test")
  end

  # A brief longer than a launch carries goes as a pointer to its file in the due directory
  # (F-155); a Mailbox with no home has nowhere to write it, so the start is refused and
  # nothing starts.
  test "a brief longer than a launch carries, with no home for its file, starts nothing", ctx do
    long = String.duplicate("a", 600_000)

    assert {:refused, {:launch, {:refused, {:too_long, :no_home}}}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", long,
               interactive: true
             )

    assert [%{status: "refused"}] = Table.latest(ctx.dtable, "test")
    assert ScreenStandIn.prompts(ctx.dir) == []
  end

  # Limit.tla's Report and Deliver for an interactive delegate (F-187's new-2): a turn whose
  # transcript ends with the limit's line is neither a finish nor a kill, its process gone or
  # not; the healer's word is its word to go on (`go_on/5`), its resume by launch with the word
  # as its prompt, not counted, and its report the reply of the word's turn.
  test "an interactive delegate's limit is no kill; its word resumes it, and its reply reports",
       ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)

    hit = %{
      "type" => "assistant",
      "uuid" => "a-limit",
      "isApiErrorMessage" => true,
      "apiError" => "usage_limit_reached",
      "quotaLimits" => %{"status" => "rejected", "resetsAt" => 1_800_000_000},
      "message" => %{"id" => "m0", "stop_reason" => "stop_sequence", "content" => []}
    }

    lines(path, [user(text), hit])
    # The process ends at its limit (a person's exit, say): no kill, no report.
    settled!(ctx, name)
    assert {:ok, :stopped} = Sessions.stop(ctx.dopts[:sessions], name, press: @press)

    for _ <- 1..3, do: cue_until(ctx, id, fn _ -> true end)
    assert %{status: "running", resumes: 0, report: "none"} = Table.get(ctx.dtable, id)
    assert length(ScreenStandIn.prompts(ctx.dir)) == 1

    key = "limit:#{name}:1800000000"
    w = Turn.word_uuid(key)
    assert {:ok, %{session_id: ^sid}} = Delegates.go_on(ctx.delegates, name, "Go on.", key)
    word = "Go on.\n\n[delivery #{w}]"

    assert {:ok, prompts} =
             await(fn ->
               if length(ScreenStandIn.prompts(ctx.dir)) == 2,
                 do: {:ok, ScreenStandIn.prompts(ctx.dir)}
             end)

    assert word in prompts

    lines(path, [user(word), reply("m1", "Done after the limit.")])

    assert {:ok, %{text: "Done after the limit.", resumes: 0, resume_uuid: ^w}} =
             cue_until(ctx, id, &(&1.status == "finished"))

    # The resume's row, launched into the same session, settles by its line too (F-282).
    assert {:ok, %{status: "delivered", via: "launch"}} = settled(ctx, w)
  end

  # Limit.tla's Hold (F-415): an interactive delegate whose report was taken keeps its session,
  # and a later turn of it stops at a limit. Its word to go on before a move is stored, as a
  # notice under the limit's key, once: the row stays finished, its report and its turn as they
  # were. At the reset a live session takes it; a gone one is not resumed for it.
  test "a finished interactive delegate's later turn at a limit takes its word, once", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text), reply("m1", "Done.")])
    assert {:ok, finished} = cue_until(ctx, id, &(&1.status == "finished"))

    hit = %{
      "type" => "assistant",
      "uuid" => "a-limit",
      "isApiErrorMessage" => true,
      "apiError" => "usage_limit_reached",
      "quotaLimits" => %{"status" => "rejected", "resetsAt" => 1_800_000_000},
      "message" => %{"id" => "m2", "stop_reason" => "stop_sequence", "content" => []}
    }

    lines(path, [user("One more thing."), hit])
    Transcripts.read(ctx.dopts[:transcripts])
    key = "limit:#{name}:1800000000"

    assert {:ok, :stored} = Delegates.go_on(ctx.delegates, name, "Go on.", key, resume: false)
    assert {:ok, :live} = Delegates.go_on(ctx.delegates, name, "Go on.", key)

    # Its report goes to its parent as any report does; the word moves no turn to it.
    assert %{status: "finished", text: "Done.", resume_uuid: resume_uuid} =
             Table.get(ctx.dtable, id)

    assert resume_uuid == finished.resume_uuid

    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    under = "key:" <> key

    assert [%{kind: "notice", to_agent: ^name, reply_to: ^under}] =
             Enum.filter(rows, &(&1.text == "Go on."))

    assert {:ok, :stopped} = Sessions.stop(ctx.dopts[:sessions], name, press: @press)
    assert {:refused, {:finished, :gone}} = Delegates.go_on(ctx.delegates, name, "Go on.", key)
  end

  # F-927: a start right after a stop is refused until the settle's step that ends the stopped
  # session. That settle's reads for all its rows come first, and the start is not served between
  # them. Here the first of them is held until the start is asked.
  test "a start right after a stop is served once the stopped session has ended", ctx do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    assert {:ok, row} = cue_until(ctx, id, &(&1.report == "taken"))
    %{name: name, brief_uuid: u} = row
    assert {:ok, %{status: "delivered"}} = settled(ctx, u)
    parent_takes(ctx, u)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    reader = GenServer.whereis(ctx.dopts[:transcripts])
    :ok = :sys.suspend(reader)
    on_exit(fn -> if Process.alive?(reader), do: :sys.resume(reader) end)
    assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
    {:ok, _} = await(fn -> if asked(ctx, reader) > 0, do: {:ok, :held} end)

    again =
      Task.async(fn ->
        Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Again.",
          interactive: true
        )
      end)

    {:ok, _} = await(fn -> queued(ctx.delegates, 1) end)
    :ok = :sys.resume(reader)
    assert {:ok, %{id: two, name: ^name}} = Task.await(again, scaled(60_000))
    assert two != id
  end

  # F-282: a branch's second delegate, started once its first is stopped. Its agent row named the
  # first's session, whose transcript is long by then, when its brief was marked; its start
  # made a new session, whose first line is the brief's. The brief settles delivered by it, and
  # the parent's stop is not refused for a row still open.
  test "a branch's second interactive delegate has its brief settled, and its stop goes", ctx do
    start = fn brief ->
      Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", brief,
        interactive: true
      )
    end

    assert {:ok, %{id: one, name: name, brief_uuid: u1, session_id: sid1}} = start.("First.")
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    cwd = Agents.get(ctx.agents, name).cwd
    {:ok, path1} = Transcripts.path(dir, cwd, sid1)
    pad = %{"type" => "summary", "summary" => String.duplicate("x", 4_000)}
    lines(path1, [user("First.\n\n[delivery #{u1}]"), reply("m1", "Done.")])
    lines(path1, List.duplicate(pad, 50))
    assert {:ok, %{report: "taken"}} = cue_until(ctx, one, &(&1.report == "taken"))
    assert {:ok, %{status: "delivered"}} = settled(ctx, u1)
    parent_takes(ctx, u1)

    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert {:ok, %{id: two, name: ^name, brief_uuid: u2, session_id: sid2}} = start.("Again.")
    assert two != one and sid2 != sid1
    {:ok, path2} = Transcripts.path(dir, cwd, sid2)
    lines(path2, [user("Again.\n\n[delivery #{u2}]"), reply("m2", "Done again.")])

    assert {:ok, %{report: "taken", text: "Done again."}} =
             cue_until(ctx, two, &(&1.report == "taken"))

    assert {:ok, %{status: "delivered"}} = settled(ctx, u2)
    parent_takes(ctx, u2)
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
  end

  # F-513, StopClaim.tla's InteractiveStops: a finished delegate whose report was taken still
  # gets writes, such as a hook's row or a relayed notice. Its parent's stop, claimed before
  # them, is not refused moved: an interactive stop compares its state without the offset.
  test "a stop of a finished interactive delegate goes though its log grew since the claim",
       ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user("Go.\n\n[delivery #{u}]"), reply("m1", "Done.")])
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, &(&1.report == "taken"))
    assert {:ok, %{status: "delivered"}} = settled(ctx, u)
    parent_takes(ctx, u)

    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert %{status: "finished", report: "taken", held: [], moving: false} = state

    lines(path, [%{"type" => "system", "subtype" => "away_summary", "content" => "Idle."}])
    body = %{"hook_event_name" => "Notification", "session_id" => sid, "message" => "Idle."}
    assert {:ok, :stored} = Intake.post(ctx.intake, "work", JSON.encode!(body))

    {:ok, now} = Delegates.fix_state(ctx.delegates, "main", name)
    assert now.offset > state.offset
    assert Map.delete(now, :offset) == Map.delete(state, :offset)

    assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
  end

  # F-284, Delivery.tla's MarkLost: the Mailbox makes the brief's mark later than the start's
  # call waits for it (a loaded host). The start is refused, and starts nothing; the mark is
  # undone and the brief ended before its answer, so the branch's next start goes, its own brief
  # its prompt.
  test "a start whose mark outlived its call leaves no row sending, and starts again", ctx do
    {delegates, mtable} = slow_mark(ctx, 6_000)

    start = fn brief ->
      Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", brief,
        interactive: true
      )
    end

    assert {:refused, {:launch, {:unknown, {:timeout, 5_000}}}} = start.("First.")
    assert [%{status: "refused", name: name, brief_uuid: u1}] = Table.rows(ctx.dtable, "test")
    assert Agents.get(ctx.agents, name) == nil
    assert %{status: "ended"} = Mailbox.Table.by_uuid(mtable, u1)
    assert ScreenStandIn.argvs(ctx.dir) == []

    assert {:ok, %{name: ^name, brief_uuid: u2, session_id: sid}} = start.("Again.")
    assert is_binary(sid)
    text = "Again.\n\n[delivery #{u2}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    assert %{status: "ended"} = Mailbox.Table.by_uuid(mtable, u1)
  end

  # F-284: a brief left queued to a name no process of which runs (an earlier start's, made due
  # again by a restart after that start was refused) is ended by the name's next start, which
  # carries its own brief, never the old one.
  test "a new start ends an earlier start's brief left queued, and carries its own", ctx do
    name = Turn.name(ctx.dopts[:projects]["app"], "unit/one")
    old = CodingAgentFramework.Stream.uuid()
    {:ok, {:queued, id}} = Mailbox.brief(ctx.mailbox, "main", name, "Stale.", old)
    Mailbox.cue(ctx.mailbox, %{topic: "sessions", ids: []})
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))

    # The cue's pass reads in a task, so its mark comes after the cast, not with the next call.
    assert {:ok, %{status: "queued"}} =
             await(fn ->
               case Mailbox.Table.get(mtable, id) do
                 %{attempt: "no_delivery"} = row -> {:ok, row}
                 _ -> nil
               end
             end)

    assert {:ok, %{name: ^name, brief_uuid: u}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    assert %{status: "ended"} = Mailbox.Table.get(mtable, id)
  end

  # A start whose own work outlives its caller's bound goes on, and its brief follows it: the
  # caller is answered unknown, the start runs, and its brief settles delivered by its line.
  test "a start that outlives its caller's bound runs, and its brief settles by its line", ctx do
    assert {:unknown, {:timeout, 1}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true,
               timeout: 1
             )

    assert {:ok, [%{id: id, brief_uuid: u}]} =
             await(
               fn ->
                 with [%{status: "running"}] = rows <- Table.rows(ctx.dtable, "test"),
                      do: {:ok, rows}
               end,
               scaled(30_000)
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    %{name: name} = Table.get(ctx.dtable, id)
    %{session_id: sid, cwd: cwd} = Agents.get(ctx.agents, name)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, cwd, sid)
    lines(path, [user(text)])
    assert {:ok, %{status: "delivered", via: "launch"}} = settled(ctx, u)
  end

  # A Delegates over a Mailbox whose write of a launch's mark is slow: its notify of the first
  # mark waits `ms` in the Mailbox's process, past the 5 s its caller waits for the mark.
  defp slow_mark(ctx, ms) do
    Process.exit(ctx.delegates, :kill)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    once = :atomics.new(1, [])

    notify = fn %{ids: [id]} ->
      with %{status: "sending", via: "launch"} <- Mailbox.Table.get(mtable, id),
           :ok <- :atomics.compare_exchange(once, 1, 0, 1),
           do: Process.sleep(ms)

      :ok
    end

    mopts = Keyword.put(ctx.mopts, :notify, notify)
    mailbox = quiet_stream(ctx, fn -> start_supervised!(mailbox_spec(mopts)) end)
    opts = Keyword.put(ctx.dopts, :mailbox, mailbox)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    {start_supervised!(child), mtable}
  end

  defp mailbox_spec(mopts), do: Supervisor.child_spec({Mailbox, mopts}, id: make_ref())

  # Runs `fun` while `Stream` takes no step (F-320). Stream reads every 100 ms here and writes
  # each read's time in one write; at a load of 59 on 12 cores that write held the file's write
  # lock 200 ms to 1 s many times a run, so a Mailbox's open, whose schema and conversion each
  # take that lock, could meet it held past its 2 s bound and refuse its start
  # `{:sqlite, :busy}`. The suspend answers once
  # Stream's step under way has ended, its write committed; it reads again at the resume.
  defp quiet_stream(ctx, fun) do
    :ok = :sys.suspend(ctx.stream)

    try do
      fun.()
    after
      :sys.resume(ctx.stream)
    end
  end

  # A delegate whose Mailbox has a waiter held for it, its report taken.
  defp with_waiter(ctx) do
    Process.exit(ctx.delegates, :kill)
    held = start_supervised!({CodingAgentFramework.DelegatesInteractiveTest.Held, self()})
    mopts = Keyword.put(ctx.mopts, :intake, held)
    mailbox = quiet_stream(ctx, fn -> start_supervised!(mailbox_spec(mopts)) end)
    opts = Keyword.put(ctx.dopts, :mailbox, mailbox)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text), reply("m1", "Done.")])
    w = %{id: id, name: name, sid: sid, path: path, mailbox: mailbox, delegates: delegates}
    w = Map.merge(w, %{transcripts: ctx.dopts[:transcripts], dopts: opts, brief: u})

    assert {:ok, %{report: "taken"}} =
             cue_until(
               %{ctx | delegates: delegates, mailbox: mailbox},
               id,
               &(&1.report == "taken")
             )

    w
  end

  # F-938, `Owed.tla`'s AnswerNow (`Break_Owed_AnswerWaits`): the session file reads `shell`
  # while a command of the ended turn runs, and the reply to a message waited for that command.
  test "a message is answered at its turn's end, with background work still open", ctx do
    w = with_waiter(ctx)
    m = message(w, "Run the suite.", :idle)
    # Before the reply, so no settle reads the reply with the file still idle.
    shell!(ctx, w.sid)
    Registry.read(ctx.registry)
    lines(w.path, [reply("m2", "It runs; I'll tell you."), turn_end()])
    assert {:ok, %{kind: "reply", text: "It runs; I'll tell you."}} = answered(w, m)
  end

  # F-938 (`Owed.tla`), in the order it was found in: the parent's message is answered with a
  # command still open; a person's turn begins, the command ends inside it, and that turn ends
  # the work. The parent is told its reply, once, also when `Delegates` restarts between.
  for restart? <- [false, true] do
    test "a parent hears once of the end that a person's turn gave, restart: #{restart?}", ctx do
      w = with_waiter(ctx)
      m = message(w, "Run the suite and land it.", :idle)
      session!(ctx, w.sid, "shell")
      lines(w.path, [reply("m2", "It runs; I'll land it."), turn_end()])
      assert {:ok, %{kind: "reply", text: "It runs; I'll land it."}} = answered(w, m)
      walk(ctx, w)
      assert framework(ctx) == []

      w = if unquote(restart?), do: Map.merge(w, restart_with(w, w.dopts)), else: w
      session!(ctx, w.sid, "busy")
      going = put_in(reply("m3", "Landing."), ["message", "stop_reason"], "tool_use")
      lines(w.path, [user("Is it done?"), going])
      walk(ctx, w)
      assert framework(ctx) == []

      lines(w.path, [reply("m4", "Landed."), turn_end()])
      session!(ctx, w.sid, "idle")
      assert [%{wake: 1, to_agent: "main", text: text}] = heard(ctx, w)

      assert text ==
               "Delegate #{w.name} has ended the work your message #{m} asked for:\n\nLanded."

      # The person's chat goes on, and nothing is owed: it wakes nobody.
      lines(w.path, [user("Thanks."), reply("m5", "Any time."), turn_end()])
      w = if unquote(restart?), do: Map.merge(w, restart_with(w, w.dopts)), else: w
      walk(ctx, w)
      assert [%{text: ^text}] = framework(ctx)
    end
  end

  # `Break_Owed_LastQuiet`: the turn its command's end began is told by the word alone.
  test "a word holds the reply of a turn of its own, which is not told quietly too", ctx do
    w = with_waiter(ctx)
    m = message(w, "Run the suite.", :idle)
    session!(ctx, w.sid, "shell")
    lines(w.path, [reply("m2", "It runs."), turn_end()])
    assert {:ok, %{kind: "reply"}} = answered(w, m)
    # The turn ended, and work of its is open again: told neither way yet.
    lines(w.path, [user(@wake), Map.put(reply("m3", "Green."), "uuid", "r-own"), turn_end()])
    walk(ctx, w)
    assert framework(ctx) == []
    session!(ctx, w.sid, "idle")
    assert [%{wake: 1, reply_to: "key:turn:test:r-own", text: text}] = heard(ctx, w)
    assert text =~ "asked for:\n\nGreen."
    walk(ctx, w)
    assert [_one] = framework(ctx)
  end

  test "a message whose turn ended the work brings no word, and later turns stay quiet", ctx do
    w = with_waiter(ctx)
    m = message(w, "Is it green?", :idle)
    lines(w.path, [reply("m2", "Yes."), turn_end()])
    assert {:ok, %{kind: "reply"}} = answered(w, m)
    {:ok, _} = await(fn -> settled_word(ctx, w, m) end)
    lines(w.path, [user(@wake), Map.put(reply("m3", "Cleaned up."), "uuid", "r-own"), turn_end()])
    assert [%{wake: 0, reply_to: "key:turn:test:r-own"}] = heard(ctx, w)
  end

  # `Break_Owed_OverRun` and `Break_Owed_OverUntold`: either brings it another turn.
  test "a word waits for an open run, and for the end it is still to be told", ctx do
    none = {:ok, %{open: [], ended: nil}}
    runs = start_supervised!({__MODULE__.Waits, {self(), none}})
    ends = start_supervised!({Agent, fn -> [] end}, id: :run_ends)
    opts = [runs: &__MODULE__.Waits.agent(runs, &1, &2)]
    opts = opts ++ [run_ends: fn _name, _ms -> {:ok, Agent.get(ends, & &1)} end]
    w = with_waiter(%{ctx | dopts: ctx.dopts ++ opts})
    # From here on: its report waits for a run as well (F-960).
    __MODULE__.Waits.set(runs, {:ok, %{open: ["run-1"], ended: nil}})
    Agent.update(ends, fn _ -> ["run-1"] end)
    went_on(ctx, w)
    assert framework(ctx) == []

    __MODULE__.Waits.set(runs, none)
    Agent.update(ctx.clock, &(&1 + 60_000))
    walk(ctx, w)
    assert framework(ctx) == []

    Agent.update(ends, fn _ -> [] end)
    Agent.update(ctx.clock, &(&1 + 60_000))
    assert [%{wake: 1, text: text}] = heard(ctx, w)
    assert text =~ "asked for:\n\nLanded."
  end

  # `Break_Owed_NoBound`.
  test "with work open past its bound, a notice stands in the word's place", ctx do
    w = with_waiter(ctx)
    m = message(w, "Run the suite.", :idle)
    session!(ctx, w.sid, "shell")
    lines(w.path, [reply("m2", "It runs."), turn_end()])
    assert {:ok, %{kind: "reply"}} = answered(w, m)

    {:ok, _} =
      await(fn -> after_walk(ctx, w, fn -> nonempty(Map.keys(state(w).open_work)) end) end)

    assert framework(ctx) == []
    Agent.update(ctx.clock, &(&1 + 14_400_000))
    assert [%{wake: 1, text: text}] = heard(ctx, w)
    assert text =~ "has not ended the work your message #{m} asked for: background work of its"
    assert text =~ "Its last reply:\n\nIt runs."
  end

  # `Break_Owed_ExitSilent` and `Break_Owed_EndWakes`.
  test "a process gone before its end is told by a notice, with its last reply", ctx do
    w = with_waiter(ctx)
    m = went_on(ctx, w, "busy")
    report_delivered(ctx, w)
    session!(ctx, w.sid, "idle")
    assert {:ok, _} = Sessions.stop(ctx.dopts[:sessions], w.name, press: @press)
    assert [%{wake: 1, text: text}] = heard(ctx, w)
    assert text =~ "has not ended the work your message #{m} asked for: its process is gone."
    assert text =~ "Its last reply:\n\nLanded."
    {:ok, _} = await(fn -> after_walk(ctx, w, fn -> ended(ctx, w) end) end)
  end

  test "a parent that ends its delegate is told nothing of what it owed", ctx do
    w = with_waiter(ctx)
    went_on(ctx, w, "busy")
    session!(ctx, w.sid, "idle")
    report_delivered(ctx, w)
    {:ok, state} = Delegates.fix_state(w.delegates, "main", w.name)
    assert {:ok, _} = Delegates.fix(w.delegates, "main", w.name, :end, state)
    {:ok, _} = await(fn -> after_walk(ctx, w, fn -> ended(ctx, w) end) end)
    assert framework(ctx) == []
  end

  # A stop whose answer is lost: its process ended by it all the same, or it runs on.
  test "an end the parent asked for stays its own when the stop could not tell", ctx do
    {w, sessions} = ending_unknown(ctx, :sent)
    refute Agents.running?(Agents.get(ctx.agents, w.name))
    {:ok, _} = await(fn -> after_walk(ctx, w, fn -> ended(ctx, w) end) end)
    assert framework(ctx) == []
    assert Process.alive?(sessions)
  end

  test "a delegate that runs on after a stop that could not tell is told of as before", ctx do
    {w, _sessions} = ending_unknown(ctx, :unsent)
    assert Agents.running?(Agents.get(ctx.agents, w.name))
    assert [%{wake: 1, text: text}] = heard(ctx, w)
    assert text =~ "has ended the work"
  end

  # Its transcript cannot be read for a while, with the debt one that closes with nothing told.
  test "a cut read of a gone delegate's last turn is read again before a notice", ctx do
    {w, m, away} = gone_unread(ctx)
    walk(ctx, w)
    assert framework(ctx) == []
    File.rename!(away, w.path)
    {:ok, _} = await(fn -> settled_word(ctx, w, m) end)
    assert framework(ctx) == []
  end

  test "a gone delegate's last turn that stays unread is told of at a bound", ctx do
    {w, m, _away} = gone_unread(ctx)
    walk(ctx, w)
    Agent.update(ctx.clock, &(&1 + 59_000))
    walk(ctx, w)
    assert framework(ctx) == []
    Agent.update(ctx.clock, &(&1 + 1_000))
    assert [%{wake: 1, text: text}] = heard(ctx, w)
    assert text =~ "your message #{m} asked for: its process is gone. Its last reply could not be"
  end

  # The parent asks for its end, and the stop answers unknown, `:sent` or `:unsent`.
  defp ending_unknown(ctx, how) do
    alias __MODULE__.Hold
    sessions = start_supervised!({Hold, {ctx.dopts[:sessions], self()}})
    w = with_waiter(%{ctx | dopts: Keyword.put(ctx.dopts, :sessions, sessions)})
    went_on(ctx, w, "busy")
    session!(ctx, w.sid, "idle")
    report_delivered(ctx, w)
    stop? = &match?({request, _steps} when elem(request, 0) == :stop, &1)
    :ok = Hold.lose(sessions, stop?, how)
    {:ok, state} = Delegates.fix_state(w.delegates, "main", w.name)
    assert {:unknown, _} = Delegates.fix(w.delegates, "main", w.name, :end, state)
    {w, sessions}
  end

  # A message answered in its last turn; while `Delegates` is down its process ends and its
  # transcript goes `away`.
  defp gone_unread(ctx) do
    w = with_waiter(ctx)
    m = message(w, "Run the suite.", :idle)
    session!(ctx, w.sid, "shell")
    lines(w.path, [reply("m2", "Green."), turn_end()])
    assert {:ok, %{kind: "reply"}} = answered(w, m)
    ref = Process.monitor(w.delegates)
    Process.exit(w.delegates, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, scaled(5_000)
    session!(ctx, w.sid, "idle")
    assert {:ok, _} = Sessions.stop(ctx.dopts[:sessions], w.name, press: @press)
    away = w.path <> ".away"
    File.rename!(w.path, away)
    {Map.merge(w, restart_with(w, w.dopts)), m, away}
  end

  # `Break_Owed_SendBoth`: the turn's begin is read from the transcript's own times.
  test "a word the delegate sent itself in its last turn is not sent again", ctx do
    w = with_waiter(ctx)
    m = message(w, "Land it.", :idle)
    session!(ctx, w.sid, "busy")
    lines(w.path, [reply("m2", "On it."), turn_end()])
    began = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -1, :second))
    lines(w.path, [Map.put(user("Go on."), "timestamp", began)])
    assert {:ok, %{kind: "reply"}} = answered(w, m)
    {:ok, {:queued, sent}} = Mailbox.message(w.mailbox, w.name, "main", "Landed.")
    lines(w.path, [reply("m3", "Landed."), turn_end()])
    session!(ctx, w.sid, "idle")
    assert [%{status: "carried", replaced_by: ^sent}] = heard(ctx, w)
  end

  # A message answered, then a person's turn whose session file reads `status`.
  defp went_on(ctx, w, status \\ "idle") do
    m = message(w, "Land it.", :idle)
    session!(ctx, w.sid, "busy")
    lines(w.path, [reply("m2", "On it."), turn_end()])
    lines(w.path, [user("Go on."), reply("m3", "Landed."), turn_end()])
    assert {:ok, %{kind: "reply", text: "On it."}} = answered(w, m)
    session!(ctx, w.sid, status)
    walk(ctx, w)
    m
  end

  # Two settles, each after `Mailbox`'s cue: the first may store what the second acts on.
  defp walk(ctx, w) do
    for _ <- 1..2 do
      cue_read(ctx, w.delegates)
      Delegates.cue(w.delegates, %{topic: "mailbox:test"})
      state(w)
    end
  end

  defp after_walk(ctx, w, read) do
    walk(ctx, w)
    read.()
  end

  defp state(w), do: :sys.get_state(w.delegates, scaled(30_000))

  # What the framework told the parent of its delegate.
  defp framework(ctx) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = for id <- 1..20, row = Mailbox.Table.get(mtable, id), do: row
    Enum.filter(rows, &(&1.kind == "notice" and &1.to_agent == "main"))
  end

  defp heard(ctx, w) do
    {:ok, rows} =
      await(fn -> after_walk(ctx, w, fn -> nonempty(framework(ctx)) end) end, scaled(10_000))

    rows
  end

  defp settled_word(ctx, w, m) do
    walk(ctx, w)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    if Mailbox.Table.get(mtable, m).word_due == 0, do: {:ok, m}
  end

  # The parent has no transport here. Once its report is delivered, a free delegate ends.
  defp report_delivered(ctx, w) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))

    :ok =
      Mailbox.Table.update(mtable, Mailbox.Table.answer(mtable, w.brief).id, status: "delivered")
  end

  defp ended(ctx, w) do
    agent = Agents.get(ctx.agents, w.name)
    if Agents.ended?(agent), do: {:ok, agent}
  end

  # The session file reads `status`, whatever it read.
  defp session!(ctx, sid, status) do
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")

    {:ok, {file, json}} =
      await(fn ->
        Enum.find_value(Path.wildcard(Path.join([dir, "sessions", "*.json"])), fn file ->
          with {:ok, bytes} <- File.read(file),
               {:ok, %{"sessionId" => ^sid} = json} <- JSON.decode(bytes),
               do: {:ok, {file, json}},
               else: (_ -> nil)
        end)
      end)

    File.write!(file <> ".tmp", JSON.encode!(%{json | "status" => status}))
    File.rename!(file <> ".tmp", file)
    Registry.read(ctx.registry)
  end

  # The parent's message, handed to the waiter, and Claude Code's take of it in `shape`.
  defp message(w, text, shape) do
    {:ok, {:queued, id}} = Mailbox.message(w.mailbox, "main", w.name, text)
    Mailbox.cue(w.mailbox, %{topic: "transcripts:test:work", ids: []})
    # The hand-on comes after a pass, which reads in a task (F-289); a loaded host takes seconds.
    assert_receive {:waiter, handed}, scaled(10_000)
    WaiterStandIn.take(w.path, w.sid, handed, shape)

    {:ok, _} =
      await(
        fn ->
          Mailbox.cue(w.mailbox, %{topic: "transcripts:test:work", ids: []})

          # The cue's pass reads in a task (F-289): the status call may answer before it settles.
          case Mailbox.status(w.mailbox, id) do
            {:ok, %{status: "delivered"}} = ok -> ok
            _ -> nil
          end
        end,
        scaled(10_000)
      )

    id
  end

  # A timeout shows the row and the marks Delegates holds answered, so a failure says which side
  # held the answer back (F-293). Delegates reads a delegate's turns again only once the
  # transcript's reader has moved (F-261), and this test's `Transcripts` reads on no interval:
  # each try reads it first, as a host's interval would (F-320). Had a cue come between the
  # reader's last read and the reply's lines, the turns read without the reply stood for good.
  defp answered(w, id) do
    await(
      fn ->
        Transcripts.read(w.transcripts)
        Delegates.cue(w.delegates, %{topic: "transcripts:test:work"})
        %{answered: done, own: own} = state_of(w.delegates)

        case Mailbox.reply(w.mailbox, id) do
          {:ok, _} = ok ->
            ok

          other ->
            read = {Transcripts.offset(w.transcripts, "work", w.sid), File.stat!(w.path).size}
            {:not_yet, other, Mailbox.status(w.mailbox, id), done, read, own}
        end
      end,
      scaled(10_000)
    )
  end

  defp told(ctx, w) do
    await(
      fn ->
        Transcripts.read(w.transcripts)
        Delegates.cue(w.delegates, %{topic: "transcripts:test:work"})
        state_of(w.delegates)
        nonempty(turn_notices(ctx))
      end,
      scaled(5_000)
    )
  end

  defp brief(ctx, u) do
    await(fn ->
      Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})

      case Enum.find(
             Enum.map(1..20, &Mailbox.status(ctx.mailbox, &1)),
             &match?({:ok, %{kind: "brief"}}, &1)
           ) do
        {:ok, %{}} = found -> if uuid_of(ctx, found) == u, do: found, else: :other
        nil -> :none
      end
    end)
  end

  # Brief `u` once delivered. `brief/2` answers `{:ok, row}` for the row in any state, so every
  # other state is a not-yet answer, never passed through (F-568).
  defp delivered(ctx, u) do
    case brief(ctx, u) do
      {:ok, %{status: "delivered"}} = ok -> ok
      other -> {:not_yet, other}
    end
  end

  # The parent's `run_delegate` takes the report to brief `u` (the call transport): delivered.
  defp parent_takes(ctx, u) do
    assert {:ok, %{id: id, kind: "reply"}} = Mailbox.await(ctx.mailbox, "main", u, 5_000)
    assert {:ok, :delivered} = Mailbox.told(ctx.mailbox, id, :written)
  end

  # The row stored under `u`, once it is no longer `sending`.
  defp settled(ctx, u) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))

    await(fn ->
      Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
      state_of(ctx.mailbox)

      case Mailbox.Table.by_uuid(mtable, u) do
        %{status: "sending"} -> :sending
        %{} = row -> {:ok, row}
        nil -> :none
      end
    end)
  end

  # Brief `u` among several, once delivered.
  defp delivered_among(ctx, u) do
    Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})

    Enum.find_value(1..20, fn id ->
      case Mailbox.status(ctx.mailbox, id) do
        {:ok, %{kind: "brief", status: "delivered"}} = found ->
          if uuid_of(ctx, found) == u, do: found

        _other ->
          nil
      end
    end)
  end

  defp uuid_of(ctx, {:ok, %{id: id}}) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    Mailbox.Table.get(mtable, id).uuid
  end

  # Session `sid`'s file, once its first turn reads idle, says `shell` from now on, as 2.1.322's
  # does while a background command of an ended turn runs. Renamed into place, as Claude Code
  # writes it.
  defp shell!(ctx, sid, status \\ "shell") do
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    sessions = Path.join(dir, "sessions")

    {:ok, {file, json}} =
      await(fn ->
        with {:ok, names} <- File.ls(sessions) do
          Enum.find_value(names, fn name ->
            file = Path.join(sessions, name)

            with true <- String.ends_with?(name, ".json"),
                 {:ok, bytes} <- File.read(file),
                 {:ok, %{"sessionId" => ^sid, "status" => "idle"} = json} <- JSON.decode(bytes),
                 do: {:ok, {file, json}},
                 else: (_ -> nil)
          end)
        end
      end)

    tmp = file <> ".shell.tmp"
    File.write!(tmp, JSON.encode!(%{json | "status" => status}))
    File.rename!(tmp, file)
  end

  defp user(text), do: %{"type" => "user", "message" => %{"content" => text}}

  # What Claude Code writes when it compacts (F-449): the boundary, and the summary as a user line.
  defp compacted(quoted) do
    boundary = %{"trigger" => "auto", "preTokens" => 9}
    summary = user("Summary:\n1. Primary Request:\n   #{quoted}")

    [
      %{"type" => "system", "subtype" => "compact_boundary", "compactMetadata" => boundary},
      Map.put(summary, "isCompactSummary", true)
    ]
  end

  defp reply(id, text) do
    content = [%{"type" => "text", "text" => text}]

    %{
      "type" => "assistant",
      "message" => %{"id" => id, "stop_reason" => "end_turn", "content" => content}
    }
  end

  defp lines(path, entries) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map(entries, &[JSON.encode!(&1), "\n"]), [:append])
  end

  # A `Delegates` of `opts` in place of the test's, the old one gone first.
  defp restart_with(ctx, opts) do
    ref = Process.monitor(ctx.delegates)
    Process.exit(ctx.delegates, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, scaled(5_000)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    %{ctx | delegates: start_supervised!(child)}
  end

  # An event of the session that `Intake` stores, so the delegate's offset moves.
  defp hook!(ctx, sid) do
    # `Intake` takes a body it has stored once as seen, so each is its own.
    message = "Working #{System.unique_integer([:positive])}."
    body = %{"hook_event_name" => "Notification", "session_id" => sid, "message" => message}
    assert {:ok, :stored} = Intake.post(ctx.intake, "work", JSON.encode!(body))
  end

  # F-877: a settle walks the rows whose readers read something new, and the tests' readers read
  # only when asked. So what a test wrote is read, and the reads answered, before the cue.
  defp cue_read(ctx, delegates \\ nil) do
    Transcripts.read(ctx.dopts[:transcripts])
    Registry.read(ctx.registry)
    Delegates.cue(delegates || ctx.delegates, %{topic: "transcripts:test:work"})
  end

  defp settle(ctx) do
    cue_read(ctx)
    state_of(ctx.delegates)
  end

  # As `settle/1`, with no reader asked: one a test holds would not answer.
  defp settle_only(ctx) do
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    state_of(ctx.delegates)
  end

  # The session state a settle last read row `id`'s later turns at.
  defp read_at(ctx, id) do
    case settle(ctx).reads[id] do
      %{key: key} when key != nil -> {:ok, key}
      _ -> :not_yet
    end
  end

  # Cues until the watchdog reads a stall state at an offset other than `before`; its offset.
  # Every trace message the process made so far has come.
  defp trace_delivered(pid) do
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
  end

  # The timers the traced process armed, with `before`, oldest first.
  defp armed_refs(refs) do
    receive do
      {:trace, _, :return_from, {:erlang, :send_after, 4}, ref} -> armed_refs(refs ++ [ref])
    after
      0 -> refs
    end
  end

  defp trace_count(mfa, n \\ 0) do
    receive do
      {:trace, _, :call, ^mfa} -> trace_count(mfa, n + 1)
    after
      0 -> n
    end
  end

  defp stall_seen(ctx, id, before) do
    {:ok, offset} =
      await(fn ->
        case settle(ctx).idle[id] do
          %{key: {:stall, offset}} when offset != before and offset != nil -> {:ok, offset}
          other -> {:not_yet, other}
        end
      end)

    offset
  end

  defp stalls(ctx) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    Enum.filter(rows, &String.starts_with?(&1.reply_to || "", "key:stall:"))
  end

  defp turn_notices(ctx) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    Enum.filter(rows, &(&1.kind == "notice" and String.starts_with?(&1.reply_to, "key:turn:")))
  end

  # Cues until the transcript reader has read `path` to its end and `n` turn notices are told.
  defp told_after_read(ctx, path, n) do
    await(fn ->
      size = File.stat!(path).size
      cue_read(ctx)

      # An offset short of the end is also `{:ok, offset}`: a not-yet answer (F-568).
      with {:ok, ^size} <- offset_of(ctx, path),
           notices when length(notices) == n <- turn_notices(ctx) do
        {:ok, notices}
      else
        other -> {:not_yet, other}
      end
    end)
  end

  defp offset_of(ctx, path) do
    sid = Path.basename(path, ".jsonl")
    Transcripts.offset(ctx.dopts[:transcripts], "work", sid)
  end

  defp traced(pid, acc) do
    receive do
      {:trace, ^pid, :call, {_, :settle, _}} ->
        traced(pid, [:settle | acc])

      {:trace, ^pid, :call, {_, :text, _}} ->
        traced(pid, [:text | acc])

      {:trace, ^pid, :return_from, {_, :text, _}, {:ok, %{bytes: b}}} ->
        traced(pid, [{:bytes, byte_size(b)} | acc])

      {:trace, ^pid, :return_from, {_, :text, _}, _} ->
        traced(pid, acc)
    after
      0 -> acc
    end
  end

  defp nonempty([]), do: :empty
  defp nonempty(list), do: {:ok, list}

  defp cue_until(ctx, id, ready?) do
    await(
      fn ->
        cue_read(ctx)
        Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
        row = Table.get(ctx.dtable, id)
        if row && ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  defp git!(ctx, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end
end
