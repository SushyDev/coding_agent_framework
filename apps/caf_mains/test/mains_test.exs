defmodule CodingAgentFramework.MainsTest.NoWaiter do
  @moduledoc false
  # Plays `Intake` with no waiter held: the brief goes by launch.
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:waiter?, _account, _session}, _from, s), do: {:reply, {:ok, false}, s}
end

defmodule CodingAgentFramework.MainsTest.Answers do
  @moduledoc false
  # Plays `Sessions` or `Scheduler` to `Mains`: tells the test each request, and gives the next
  # of its answers; `:wait` is the one the test then sends it, as `{:answer, answer}`.
  use GenServer

  def start_link({test, answers}), do: GenServer.start_link(__MODULE__, {test, answers})

  @impl true
  def init(s), do: {:ok, s}

  @impl true
  def handle_call(request, _from, {test, [answer | rest]}) do
    send(test, {:asked, elem(request, 0), elem(request, 1)})
    {:reply, if(answer == :wait, do: told(), else: answer), {test, rest}}
  end

  defp told do
    receive do
      {:answer, answer} -> answer
    after
      60_000 -> {:unknown, :test_waited}
    end
  end
end

defmodule CodingAgentFramework.MainsTest do
  @moduledoc """
  `Mains` over a real `Sessions`, `Inlet`, `Registry`, `Mailbox` and `Scheduler`, real dtach,
  tmux and git, a project's repository in this test's own directory, and the screen stand-in
  for Claude Code, which draws 2.1.322's trust dialog first: a new checkout is a folder Claude
  Code has not seen, then the imports dialog. The checkout is the one the app configured, so
  the operator's rule has the framework press both (F-286, F-313), and a start goes on with no
  person. Each test names the `Checkout.tla` steps or properties it checks.
  """
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Mains, only: [project: 3]
  doctest CodingAgentFramework.Mains.Checkout
  doctest CodingAgentFramework.Mains.Table
  doctest CodingAgentFramework.Mains.Starts
  doctest CodingAgentFramework.Mains.Question
  doctest CodingAgentFramework.Mains.Import

  import CodingAgentFramework.TestHost
  @subject_hold_check_wait 60_000
  @subject_short_check_wait 500
  @subject_second_check_wait 1_000

  alias CodingAgentFramework.{Accounts, Acts, Grants, HttpRemote, Inlet, Intake, Mailbox, Mains}
  alias CodingAgentFramework.Registry
  alias CodingAgentFramework.Scheduler
  alias CodingAgentFramework.{ScreenStandIn, Sessions, SessionsSetup, Transcripts, Usage}
  alias CodingAgentFramework.Mains.{Checkout, Import, Question, Starts, Work}
  alias CodingAgentFramework.Sessions.{Agents, Dialog, Memory}

  # The press bound a press's caller holds (F-828); the tree gives each caller the Inlet's.
  @press 60_000

  @imports "Yes, allow external imports"

  setup {SessionsSetup, :sessions}

  setup ctx do
    origin = Path.join(ctx.dir, "origin")
    git!(ctx, ["init", "-q", "-b", "main", origin])
    commit!(ctx, origin, "init")

    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, file} = Accounts.usage_file(accounts, "work")
    File.mkdir_p!(Path.dirname(file))
    week = %{"seven_day" => %{"used_percentage" => 25, "resets_at" => 4_000_000_000}}
    File.write!(file, JSON.encode!(%{"rate_limits" => week}))
    db = Path.join(ctx.dir, "caf.db")
    usage = start_supervised!({Usage, accounts: accounts, host: "test", db: db})
    {:ok, _} = Usage.read(usage)

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    # A Sessions that reads a start's pane for its startup dialogs, and answers none itself.
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    reading = ctx.opts ++ [inlet: inlet, look: 50]
    sessions = start_supervised!(Supervisor.child_spec({Sessions, reading}, id: :reading))

    {:ok, agents} = Agents.open(db, "test")

    mailbox_opts = [
      db: db,
      grants: Grants.new(fn -> Agents.read_tree(agents) end, operator: "op"),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      intake: start_supervised!(CodingAgentFramework.MainsTest.NoWaiter),
      transcripts: transcripts,
      accounts: accounts
    ]

    mailbox = start_supervised!(Supervisor.child_spec({Mailbox, mailbox_opts}, id: :mailbox))
    {:ok, work} = Work.open(db, db, "test")

    scheduler =
      start_supervised!(
        {Scheduler,
         db: db,
         host: "test",
         resources: %{"seat" => 2},
         holders: %{"main" => &Work.states(work, &1)}}
      )

    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust, :imports])

    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.take([:env, :tool_timeout, :model])
    project = %{origin: origin, trunk: "main", setup: [], setup_timeout: scaled(10_000)}
    project = Map.put(project, :env, %{"HOME" => ctx.dir})

    opts = [
      host: "test",
      home: ctx.dir,
      db: db,
      sessions_db: db,
      programs: programs(),
      reaper: ctx.opts[:reaper],
      sessions: sessions,
      mailbox: mailbox,
      usage: usage,
      accounts: accounts,
      projects: %{"app" => project},
      mains: %{"app-main" => "app"},
      launch: [claude: claude] ++ launch,
      scheduler: scheduler,
      operator: "op",
      interval: 100,
      press: ctx.press
    ]

    {:ok, starts} = Starts.open(db)

    {:ok,
     origin: origin,
     project: project,
     checkout: Mains.project(ctx.dir, "app", project).repo,
     mains_opts: opts,
     sessions: sessions,
     agents: agents,
     accounts: accounts,
     scheduler: scheduler,
     starts: starts,
     mailbox_db: db}
  end

  defp mains(ctx) do
    spec = Supervisor.child_spec({Mains, ctx.mains_opts}, id: make_ref(), restart: :temporary)
    start_supervised!(spec)
  end

  # CloneStart, CloneDone and Rename after a cut clone's Recover (`WholeCheckout`); then Land,
  # Fetch, Check and Merge; an edit holds the pull back, owed (`ClearOnDirty`'s guard), and is
  # never lost (`NoLostEdit`); the read after the person cleans it pulls (`CaughtUp`).
  test "the checkout is made once, whole, and pulled after a landing only while clean", ctx do
    # A clone a restart cut, as its temporary directory: the start removes it and clones anew.
    cut = Checkout.clone_path(ctx.dir, "origin")
    File.mkdir_p!(Path.join(cut, "half"))
    mains = mains(ctx)

    assert {:ok, %{state: "ready", branch: "main", clean: "true"}} = level(ctx, mains)
    refute File.exists?(cut)
    assert head(ctx, ctx.checkout) == head(ctx, ctx.origin)

    # A landing: the pull fast-forwards trunk.
    commit!(ctx, ctx.origin, "one")
    assert :ok = Mains.landed(mains, "app")
    assert {:ok, _} = level(ctx, mains)

    # An edit in the checkout: the next landing's pull is held back, owed, and fetches nothing.
    # (Read once first: an edit made between a pull's clean check and its merge is carried.)
    edit = Path.join(ctx.checkout, "edit.txt")
    File.write!(edit, "mine")
    assert {:ok, _} = await(fn -> state(mains, "dirty") end)
    commit!(ctx, ctx.origin, "two")
    assert :ok = Mains.landed(mains, "app")

    assert {:ok, %{state: "dirty", owed: "true", reason: ~s(["held","dirty"])}} =
             await(fn -> state(mains, "dirty", owed: "true", reason: ~s(["held","dirty"])) end)

    refute head(ctx, ctx.checkout) == head(ctx, ctx.origin)
    assert File.read!(edit) == "mine"

    # Cleaned by the person, it is pulled at the next read, with no landing.
    File.rm!(edit)
    assert {:ok, %{owed: "false"}} = level(ctx, mains)

    # A commit on trunk in the checkout: ahead, and git's fast-forward is never forced. It goes
    # in as a person's would while Mains reads every 100 ms: a read takes no index lock (F-145),
    # and the row just read, ready and owing nothing, was written once the pull's merge, the one
    # git command of Mains that takes the lock, had ended; none starts until the next landing.
    commit!(ctx, ctx.checkout, "local")
    commit!(ctx, ctx.origin, "three")
    assert :ok = Mains.landed(mains, "app")
    assert {:ok, %{state: "ahead", ahead: 1}} = await(fn -> state(mains, "ahead") end)
  end

  # Restart and Recover: a landing while Mains was down told nobody, so its start owes a pull
  # (`NoPullAtStart`'s guard).
  test "a start of Mains pulls what landed while it was down", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    GenServer.stop(mains)

    commit!(ctx, ctx.origin, "while down")
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
  end

  # The start: its name checked, its agent row declared, its own row the lease's holder, the
  # brief from its sender carried by launch, and the trust and imports dialogs of the new
  # checkout pressed by the operator's rule with no person (F-286, F-313); the row runs once
  # the agent row does.
  test "start_main leases and starts a main session in the checkout, through its dialogs", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)

    # The declared main session is a root of the tree, with no process yet.
    assert %{kind: "main", parent: nil, project: "app", status: "declared"} =
             Agents.get(ctx.agents, "app-main")

    # The reserved names: the framework's own, and the operator's.
    for reserved <- ["framework", "op"] do
      assert {:refused, {:running, ^reserved}} = Mains.start_main(mains, "app", reserved, "Go.")
    end

    assert {:refused, {:unknown_project, "web"}} = Mains.start_main(mains, "web", "web-a", "Go.")

    assert {:ok, _} =
             Mains.start_main(mains, "app", "app-epic", "Plan the epic.", from: "app-main")

    # A name whose start went on is in use.
    assert {:refused, {:running, "app-epic"}} =
             Mains.start_main(mains, "app", "app-epic", "Again.")

    assert %{kind: "main", parent: nil, project: "app", cwd: cwd} =
             row = Agents.get(ctx.agents, "app-epic")

    assert cwd == ctx.checkout
    # Both dialogs went by the rule, with no person: the checkout is the app's.
    assert %{trust: "checkout"} = row

    # The last press's answer may come back after the start's confirm: its mark is then written.
    sent = fn ->
      case Dialog.answers(Agents.get(ctx.agents, "app-epic")) do
        %{trust: %{mark: "sent"}, imports: %{label: @imports, mark: "sent"}} = a -> {:ok, a}
        _ -> nil
      end
    end

    assert {:ok, _} = await(sent)

    assert File.exists?(Path.join(ctx.dir, "trusted"))
    assert File.read!(Path.join(ctx.dir, "imports")) == "yes"
    assert [%{id: id, brief_uuid: uuid}] = Starts.rows(ctx.starts, "test")

    # The lease of a person's main session, held by the start's row while its session lives.
    key = Work.key("test", id)

    assert [%{class: class, holder: {"main", ^key}, released_at: nil}] =
             Scheduler.leases(ctx.scheduler)

    assert to_string(class) == "main"

    # Past the dialogs the session runs, and the brief was its prompt.
    assert {:ok, _} = await(fn -> running(ctx, "app-epic") end)
    Mains.cue(mains, %{topic: "sessions:test", ids: []})
    assert {:ok, %{status: "running"}} = await(fn -> start_row(ctx, id, "running") end)

    text = "Plan the epic.\n\n[delivery #{uuid}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, mtable} = Mailbox.Table.open(ctx.mailbox_db)

    assert %{from_agent: "app-main", to_agent: "app-epic", via: "launch"} =
             Mailbox.Table.brief(mtable, "app-epic")

    # A name that runs is in use.
    assert {:refused, {:running, "app-epic"}} = Mains.start_main(mains, "app", "app-epic", "Go.")
  end

  # F-258; Team.tla's FixActs for the operator's interrupt of a main session: Escape through the
  # Inlet, only on the state the caller claimed, answered once the screen shows the turn ended.
  # With no turn running no key goes, and the refusal is a delegate's (`{:screen, reading}`).
  test "the operator's interrupt of a main session ends its running turn", ctx do
    # The stand-in started mid-turn, with no trust dialog, which would end on the idle screen.
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle())
    wrapper = Path.join(ctx.dir, "claude-running")
    File.write!(wrapper, "#!#{program!(:bash)}\nexec #{claude} --screen running \"$@\"\n")
    File.chmod!(wrapper, 0o755)

    inlet =
      start_supervised!(
        Supervisor.child_spec({Inlet, tmux: ctx.server, see: scaled(2_000)}, id: :press)
      )

    launch = Keyword.put(ctx.mains_opts[:launch], :claude, wrapper)
    opts = Keyword.merge(ctx.mains_opts, launch: launch, inlet: inlet)
    mains = mains(%{ctx | mains_opts: opts})
    assert {:ok, _} = level(ctx, mains)

    # A declared main session has no process: refused before any key, as a gone delegate is.
    assert {:ok, declared} = Mains.fix_state(mains, "app-main", fix: :interrupt)
    assert {:refused, :gone} = Mains.fix_check(:interrupt, declared)
    assert {:refused, :gone} = Mains.interrupt(mains, "app-main", state: declared)

    assert {:ok, %{name: "app-epic"}} =
             Mains.start_main(mains, "app", "app-epic", "Plan it.", from: "app-main")

    assert {:ok, _} = await(fn -> running(ctx, "app-epic") end)

    assert {:ok, %{status: "running", offset: nil} = state} =
             Mains.fix_state(mains, "app-epic", fix: :interrupt)

    assert :ok = Mains.fix_check(:interrupt, state)

    # A state that is no longer the session's presses nothing.
    assert {:refused, {:moved, ^state}} =
             Mains.interrupt(mains, "app-epic", state: %{state | pid: -1})

    refute File.exists?(Path.join(ctx.dir, "interrupted"))
    assert {:ok, :sent} = Mains.interrupt(mains, "app-epic", state: state)
    assert File.exists?(Path.join(ctx.dir, "interrupted"))

    # The turn ended: a second interrupt finds none, and sends no key.
    assert {:ok, now} = Mains.fix_state(mains, "app-epic", fix: :interrupt)
    assert {:refused, {:screen, %{state: :idle}}} = Mains.interrupt(mains, "app-epic", state: now)
  end

  # F-270; Team.tla's FixActs and InterruptRetryOpen: an interrupt whose Escape reached a screen
  # that went on running moves no hook event, yet once its claim settled the next one is a new
  # state. The claims are taken and settled here as `MCP`'s fix does (`act/5`).
  test "a main session's second interrupt is claimed once the first settled, refused once idle",
       ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle())
    wrapper = Path.join(ctx.dir, "claude-stubborn")
    run = "exec #{claude} --screen running --ignore-escapes 1 \"$@\"\n"
    File.write!(wrapper, "#!#{program!(:bash)}\n" <> run)
    File.chmod!(wrapper, 0o755)

    inlet =
      start_supervised!(
        Supervisor.child_spec({Inlet, tmux: ctx.server, see: scaled(2_000)}, id: :press)
      )

    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "s1", host: "test", instance: "t"}
      )

    launch = Keyword.put(ctx.mains_opts[:launch], :claude, wrapper)
    opts = Keyword.merge(ctx.mains_opts, launch: launch, inlet: inlet, acts: acts)
    mains = mains(%{ctx | mains_opts: opts})
    assert {:ok, _} = level(ctx, mains)

    assert {:ok, %{name: "app-epic"}} =
             Mains.start_main(mains, "app", "app-epic", "Plan it.", from: "app-main")

    assert {:ok, _} = await(fn -> running(ctx, "app-epic") end)

    assert {:ok, %{interrupted: nil} = first} =
             Mains.fix_state(mains, "app-epic", fix: :interrupt)

    # The first: the key goes, and the screen goes on running.
    {:ok, one} = Acts.claim(acts, "op", "app-epic", first, :interrupt)

    # While it is under way the state is the same, and a second claim of it is refused.
    assert {:ok, ^first} = Mains.fix_state(mains, "app-epic", fix: :interrupt)
    assert {:refused, {:claimed, "op"}} = Acts.claim(acts, "op", "app-epic", first, :interrupt)

    assert {:unknown, {:still_running, _}} = Mains.interrupt(mains, "app-epic", state: first)
    assert File.read!(Path.join(ctx.dir, "escapes")) == "esc\n"
    refute File.exists?(Path.join(ctx.dir, "interrupted"))
    settle(acts, one, {:unknown, :still_running})

    # Settled, it moved the state: no hook event came, and the retry is claimed and acts.
    assert {:refused, {:already_claimed, "op"}} =
             Acts.claim(acts, "op", "app-epic", first, :interrupt)

    assert {:ok, %{interrupted: ^one} = second} =
             Mains.fix_state(mains, "app-epic", fix: :interrupt)

    assert second.offset == first.offset
    assert {:refused, {:moved, ^second}} = Mains.interrupt(mains, "app-epic", state: first)
    {:ok, two} = Acts.claim(acts, "op", "app-epic", second, :interrupt)
    assert {:ok, :sent} = Mains.interrupt(mains, "app-epic", state: second)
    assert File.exists?(Path.join(ctx.dir, "interrupted"))
    settle(acts, two, {:ok, :sent})

    # The turn ended: the next is claimed on a new state and finds no turn, its claim let go.
    assert {:ok, %{interrupted: ^two} = third} =
             Mains.fix_state(mains, "app-epic", fix: :interrupt)

    {:ok, three} = Acts.claim(acts, "op", "app-epic", third, :interrupt)

    assert {:refused, {:screen, %{state: :idle}}} =
             Mains.interrupt(mains, "app-epic", state: third)

    settle(acts, three, {:refused, :screen})
    assert File.read!(Path.join(ctx.dir, "escapes")) == "esc\n"

    # A claim let go moved nothing: the state is the same, and free for the next.
    assert {:ok, ^third} = Mains.fix_state(mains, "app-epic", fix: :interrupt)
    assert {:ok, _} = Acts.claim(acts, "op", "app-epic", third, :interrupt)
  end

  # As `MCP`'s `act/5` settles a fix: acted unless refused, and a refused one's state let go.
  defp settle(acts, id, outcome) do
    acted = not match?({:refused, _}, outcome)

    {:ok, _} =
      Acts.settle(acts, id, :not_verified, answer: outcome, acted: acted, free: not acted)
  end

  # F-258: only an interrupt's state has the newest hook event. An answer's state is as before,
  # so a hook event between the answer's read and its act moves the interrupt's state only, and
  # the answer is still taken (Team.tla's AnswerClaimed, then FixActs).
  test "a main session's answer is taken though a hook event came after its read", ctx do
    intake = start_supervised!({Intake, db: ctx.mailbox_db, host: "test"})
    opts = ctx.mains_opts ++ [intake: intake, intake_db: ctx.mailbox_db]
    mains = mains(%{ctx | mains_opts: opts})
    assert {:ok, _} = level(ctx, mains)

    assert {:ok, _} =
             Mains.start_main(mains, "app", "app-epic", "Plan it.", from: "app-main")

    assert {:ok, %{session_id: sid}} = await(fn -> running(ctx, "app-epic") end)
    post = &Intake.post(intake, "work", JSON.encode!(Map.put(&1, "session_id", sid)))
    me = self()

    hold =
      Task.async(fn ->
        # The holder, as `Intake.Plug` is: it writes the decision, then says so.
        body = %{"hook_event_name" => "PermissionRequest", "tool_use_id" => "t1"}
        body = Map.merge(body, %{"tool_name" => "Bash", "tool_input" => %{"command" => "ls"}})
        {:ok, {:held, held, ref, _wait}} = post.(body)
        send(me, :held)

        receive do
          {^ref, {:decision, text}} ->
            Intake.written(intake, held, ref)
            {:decision, text}
        after
          10_000 -> :none
        end
      end)

    assert_receive :held, scaled(5_000)
    assert {:ok, %{held: [id]} = state} = Mains.fix_state(mains, "app-epic")
    refute Map.has_key?(state, :offset)
    assert {:ok, before} = Mains.fix_state(mains, "app-epic", fix: :interrupt)

    # A hook event after the read: the interrupt's state moved, the answer's did not.
    assert {:ok, :stored} = post.(%{"hook_event_name" => "Notification", "message" => "Waiting"})
    assert {:ok, later} = Mains.fix_state(mains, "app-epic", fix: :interrupt)
    assert later.offset > before.offset
    assert {:ok, ^state} = Mains.fix_state(mains, "app-epic")

    assert {:ok, :sent} = Mains.answer(mains, "app-epic", id, "allow", state: state)
    assert {:decision, decision} = Task.await(hold, scaled(5_000))
    assert decision =~ "allow"
  end

  # F-932 (`Limit.tla`'s PickUnsure and StartBound): at its deadline a waiting start whose account
  # checks cannot tell asks again at each later pass. Usage not yet read, after a restart, takes
  # the same bound, which the row keeps. Past the row's deadline plus `check_wait:` the row is
  # refused, its accounts unchecked, and nothing starts.
  test "a main's waiting start whose checks cannot tell asks again until its bound", ctx do
    more = [clock: fn -> Agent.get(ctx.clock, & &1) end, check_wait: @subject_hold_check_wait]
    ctx = %{ctx | mains_opts: ctx.mains_opts ++ more}
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    until = limit(ctx, 3_600)

    assert {:ok, %{id: id, waiting: ^until}} =
             Mains.start_main(mains, "app", "app-epic", "Plan it.", from: "app-main")

    bound = until + 120_000 + 60_000
    Process.exit(mains, :kill)
    busy = fn _ -> {:unknown, :store_busy} end
    mains = mains(%{ctx | mains_opts: Keyword.put(ctx.mains_opts, :usable, busy)})
    Agent.update(ctx.clock, fn _ -> until + 120_000 end)
    passed(mains)
    assert %{status: "waiting"} = Starts.get(ctx.starts, id)

    Process.exit(mains, :kill)
    db = Path.join(ctx.dir, "unread.db")
    usage = {Usage, accounts: ctx.mains_opts[:accounts], host: "test", db: db}
    unread = start_supervised!(usage, id: make_ref())
    mains = mains(%{ctx | mains_opts: Keyword.put(ctx.mains_opts, :usage, unread)})
    Agent.update(ctx.clock, fn _ -> bound - 1 end)
    passed(mains)
    assert %{status: "waiting"} = Starts.get(ctx.starts, id)

    Agent.update(ctx.clock, fn _ -> bound end)
    passed(mains)
    assert %{status: "refused", reason: reason} = Starts.get(ctx.starts, id)
    assert reason == CodingAgentFramework.Store.text({:unchecked, bound})
    assert Agents.get(ctx.agents, "app-epic") == nil
  end

  # F-932: with no cue from outside, the row's own wakes do it: at its deadline it is picked
  # again and cannot tell, and at its bound it is given up. The clock moves with real time from
  # the test's offset, as the wakes' timers do.
  test "a main's waiting start whose checks cannot tell is given up at its bound with no cue",
       ctx do
    t0 = System.monotonic_time(:millisecond)
    moving = fn -> Agent.get(ctx.clock, & &1) + System.monotonic_time(:millisecond) - t0 end

    ctx = %{
      ctx
      | mains_opts: ctx.mains_opts ++ [clock: moving, check_wait: @subject_short_check_wait]
    }

    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    until = limit(ctx, 3_600)
    assert {:ok, %{id: id}} = Mains.start_main(mains, "app", "app-epic", "Plan it.")

    Process.exit(mains, :kill)
    to_deadline = until + 120_000 - moving.()
    Agent.update(ctx.clock, &(&1 + to_deadline))
    busy = fn _ -> {:unknown, :store_busy} end
    _mains = mains(%{ctx | mains_opts: Keyword.put(ctx.mains_opts, :usable, busy)})

    refused = fn ->
      case Starts.get(ctx.starts, id) do
        %{status: "refused"} = row -> {:ok, row}
        row -> {:waiting, row.status}
      end
    end

    assert {:ok, %{reason: reason}} = await(refused, scaled(10_000))
    assert reason == CodingAgentFramework.Store.text({:unchecked, until + 120_000 + 500})
  end

  # F-932: a row's second bound has its own wake. The row cannot tell at its deadline, and its
  # bound's wake is armed. At that wake a newer limit gives it a new deadline. At that one it
  # cannot tell again, and with no cue it is still given up at its new bound.
  test "a main's waiting start that cannot tell at a second deadline is given up at its bound",
       ctx do
    t0 = System.monotonic_time(:millisecond)
    moving = fn -> Agent.get(ctx.clock, & &1) + System.monotonic_time(:millisecond) - t0 end
    more = [clock: moving, check_wait: @subject_second_check_wait, limit_margin: 1_000]
    ctx = %{ctx | mains_opts: ctx.mains_opts ++ more}
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    until = limit(ctx, 3_600)
    assert {:ok, %{id: id}} = Mains.start_main(mains, "app", "app-epic", "Plan it.")

    Process.exit(mains, :kill)
    deadline = until + 1_000
    to_deadline = deadline - moving.()
    Agent.update(ctx.clock, &(&1 + to_deadline))
    # The newer limit, read at the first bound's wake: its reset comes after that wake.
    # A loaded host takes that wake late.
    resets = div(deadline + 1_000 + scaled(2_000), 1000) + 1
    limit = %{"status" => "rejected", "resetsAt" => resets, "rateLimitType" => "five_hour"}
    fact = %{at: System.os_time(:millisecond), evidence: %{"source" => "test"}, limit: limit}
    {:ok, _} = Usage.take(ctx.mains_opts[:usage], "work", fact)
    second = resets * 1000 + 1_000

    # The first check cannot tell; later ones can, up to the second deadline.
    {:ok, asked} = Agent.start_link(fn -> 0 end)

    usable = fn _ ->
      case Agent.get_and_update(asked, &{&1, &1 + 1}) do
        0 -> {:unknown, :store_busy}
        _ -> if moving.() >= second, do: {:unknown, :store_busy}, else: :ok
      end
    end

    _mains = mains(%{ctx | mains_opts: Keyword.put(ctx.mains_opts, :usable, usable)})

    row = fn ->
      case Starts.get(ctx.starts, id) do
        %{status: "waiting", deadline: ^second} = row -> {:ok, row}
        %{status: "refused"} = row -> {:ok, row}
        row -> {:other, row.status, row.deadline}
      end
    end

    assert {:ok, %{status: "waiting"}} = await(row, scaled(10_000))

    refused = fn ->
      case row.() do
        {:ok, %{status: "refused"}} = ok -> ok
        other -> {:waiting, other}
      end
    end

    assert {:ok, %{reason: reason}} = await(refused, scaled(10_000))
    assert reason == CodingAgentFramework.Store.text({:unchecked, second + 1_000})
  end

  # Limit.tla's StartRefusedAtLimit, AnswerWait, a restart that keeps the row, and StartAtReset
  # (F-196): a main's start at a limit is its own row, waiting, and its sender is told once.
  test "a main's start refused at a usage limit waits as its row, and starts at its reset", ctx do
    clock = [clock: fn -> Agent.get(ctx.clock, & &1) end]
    ctx = %{ctx | mains_opts: ctx.mains_opts ++ clock}
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    until = limit(ctx, 3_600)
    # F-361: the request the row keeps has every key the start named, its title among them.
    named = [from: "app-main", title: "Acme - app", effort: "high"]

    assert {:ok, %{id: id, name: "app-epic", account: nil, session_id: nil, waiting: ^until}} =
             Mains.start_main(mains, "app", "app-epic", "Plan it.", named)

    assert %{status: "waiting", account: "", until: ^until, tell: "app-main"} =
             row = Starts.get(ctx.starts, id)

    assert row.deadline == until + 120_000
    assert Agents.get(ctx.agents, "app-epic") == nil
    assert {:refused, {:waiting, "app-epic"}} = Mains.start_main(mains, "app", "app-epic", "Go.")
    assert {:refused, {:waiting, "app-epic"}} = Mains.end_main(mains, "app-epic")
    assert {:ok, :waiting} = Mains.answer_wait(mains, id, "wait", "sam")
    assert {:refused, :settled} = Mains.answer_wait(mains, id, "leave", "sam")

    # A restart keeps the row; at its deadline the pick finds room, and the start goes on under
    # its own row, the lease's holder.
    Process.exit(mains, :kill)
    mains = mains(ctx)
    Agent.update(ctx.clock, fn _ -> until + 120_000 end)
    Mains.cue(mains, %{topic: "sessions:test", ids: []})
    # Its dialogs go by the rule (F-313), so the row may be past `starting` when it is read.
    gone_on = fn ->
      case Starts.get(ctx.starts, id) do
        %{status: status} = row when status in ["starting", "running"] -> {:ok, row}
        row -> row
      end
    end

    assert {:ok, %{account: "work"}} = await(gone_on)

    # The row says `starting` before the start asks `Scheduler` for its lease: wait for the lease.
    assert {:ok, [%{holder: {"main", _}}]} = await(fn -> leases(ctx, fn _ -> true end) end)

    assert {:ok, %{title: "Acme - app", effort: "high"}} =
             await(fn -> running(ctx, "app-epic") end)

    assert {:ok, [argv]} = await(fn -> nonempty(ScreenStandIn.argvs(ctx.dir)) end)
    assert {flag(argv, "--name"), flag(argv, "--effort")} == {"Acme - app", "high"}

    told = fn ->
      Mains.cue(mains, %{topic: "sessions:test", ids: []})

      case Starts.get(ctx.starts, id) do
        %{status: "running", tell: nil} = row -> {:ok, row}
        row -> row
      end
    end

    assert {:ok, %{account: "work"}} = await(told)

    {:ok, mtable} = Mailbox.Table.open(ctx.mailbox_db)
    notices = for n <- 1..20, %{kind: "notice"} = m <- [Mailbox.Table.get(mtable, n)], do: m
    assert [%{to_agent: "app-main", from_agent: "framework", text: text, wake: 2}] = notices
    assert text =~ "start of main session app-epic, which waited for a usage limit's reset"
    assert text =~ "has started on work"
  end

  # F-365 (F-361's new-1): the request a waiting row keeps is the one `Mains` built, with every
  # option `start_main/5` and `resume_main/3` keep set, and `Starts.request/1` reads it whole.
  test "a start's and a resume's kept requests read back whole", ctx do
    room = start_supervised!(Supervisor.child_spec({Agent, fn -> :room end}, id: :room))
    more = [allowance: fn _ -> Agent.get(room, & &1) end]
    mains = mains(%{ctx | mains_opts: Keyword.merge(ctx.mains_opts, more)})
    assert {:ok, _} = level(ctx, mains)

    whole = fn id, want ->
      row = Starts.get(ctx.starts, id)
      kept = :erlang.binary_to_term(row.start)
      assert kept == want

      log =
        CodingAgentFramework.TestLog.capture_log(fn ->
          assert {:ok, request} = Starts.request(row)
          assert Map.take(request, Map.keys(kept)) == kept
        end)

      refute log =~ "drops keys"
    end

    # A stopped main with a model and an effort on its row; its account spent, it resumes with
    # every option set, and waits.
    assert {:ok, _} =
             Mains.start_main(mains, "app", "app-epic", nil, model: "sonnet", effort: "low")

    assert {:ok, %{session_id: sid}} = await(fn -> running(ctx, "app-epic") end)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "app-epic", press: @press)
    assert {:ok, :none} = await(fn -> held(ctx) end)
    Agent.update(room, fn _ -> {:spent, 4_000_000_000_000} end)
    assert {:ok, state} = Mains.fix_state(mains, "app-epic")
    opts = [model: "opus", effort: "high", title: "Acme - app 2", state: state]
    assert {:ok, %{id: id, waiting: _}} = Mains.resume_main(mains, "app-epic", opts)
    want = %{project: "app", brief: nil, from: nil, model: "opus", kept: "sonnet", resume: sid}
    whole.(id, Map.merge(want, %{title: "Acme - app 2", effort: "high", kept_effort: "low"}))
    assert {:ok, :left} = Mains.answer_wait(mains, id, "leave", "sam")

    # A start at a limit, with every option it keeps.
    limit(ctx, 3_600)
    meta = %{"ticket" => "7"}
    opts = [from: "app-epic", model: "opus", effort: "max", meta: meta, title: "Acme - main"]
    assert {:ok, %{id: id, waiting: _}} = Mains.start_main(mains, "app", "app-main", "Go.", opts)
    want = %{project: "app", brief: "Go.", from: "app-epic", model: "opus", meta: meta}
    whole.(id, Map.merge(want, %{title: "Acme - main", effort: "max", resume: nil}))
  end

  # F-365: a kept request with a key this build does not list keeps its known keys, and names
  # the ones it dropped, with the row's id.
  test "a kept request's unknown key is dropped with a warning naming it" do
    bytes = :erlang.term_to_binary(%{project: "app", title: "Acme - app", gone: 1})

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        assert {:ok, %{project: "app", title: "Acme - app", brief: nil} = request} =
                 Starts.request(%{id: 41, start: bytes})

        refute Map.has_key?(request, :gone)
      end)

    assert log =~ "start 41's kept request drops keys [:gone]"
  end

  # F-390 (F-365's new-1): a waiting row whose kept bytes do not read as a request is refused
  # `{:request, :unreadable}` at its repick, with one warning naming its id, not
  # `{:unknown_project, nil}`. Two such rows: a term that is not a map, and bytes that are no
  # term. A request with a key only a later build knows is read without that key (F-978).
  test "a waiting start whose kept request does not read is refused for that", ctx do
    {later, _name} = unseen(%{project: "app", later: 1}, :later)
    assert {:ok, %{project: "app", title: nil}} = Starts.request(%{id: 3, start: later})
    bad = [:erlang.term_to_binary([:not, :a, :map]), "not a term"]
    rows = for bytes <- bad, do: kept(ctx, bytes)

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        mains = mains(ctx)

        for id <- rows do
          assert {:ok, row} = await(fn -> start_row(ctx, id, "refused") end)
          assert row.reason == CodingAgentFramework.Store.text({:request, :unreadable})
        end

        GenServer.stop(mains)
      end)

    for id <- rows do
      assert [_] = Regex.scan(~r/start #{id}'s kept request is unreadable/, log)
    end
  end

  # A waiting row due now whose `start` column holds `bytes` as they are.
  defp kept(ctx, bytes) do
    now = System.os_time(:millisecond)
    keys = [host: "test", project: "app", name: "app-epic-#{now}", account: "", deadline: 0]
    times = [called_at: now, created_at: now, updated_at: now, until: 0]
    fields = keys ++ times ++ [status: "waiting", start: {:blob, bytes}]
    [[id]] = CodingAgentFramework.Store.insert(ctx.starts, "main_starts", fields, "RETURNING id")
    id
  end

  # `Delegate.tla`'s CallerLate and Called past the deadline, for `Mains`' start (F-166's new-1,
  # F-172): a request that waited in `Sessions`' queue past its caller's deadline is refused
  # there and makes nothing, so no session runs under a row `Mains` refuses at its own deadline.
  test "a start Sessions takes past its caller's deadline is refused and makes nothing", ctx do
    clock = fn -> Agent.get(ctx.clock, & &1) end
    me = self()

    # The start's MCP config is made in its task right before its call of `Sessions`: held
    # there, the test suspends `Sessions` after the declare and before the start's request.
    mcp = fn _name ->
      send(me, {:mcp, self()})
      receive do: (:go -> {:ok, nil})
    end

    mains = mains(%{ctx | mains_opts: ctx.mains_opts ++ [clock: clock, mcp: mcp]})
    assert {:ok, _} = level(ctx, mains)

    late = Task.async(fn -> Mains.start_main(mains, "app", "app-epic", "Plan.") end)
    assert_receive {:mcp, task}, scaled(10_000)
    :ok = :sys.suspend(ctx.sessions)
    send(task, :go)
    assert {:ok, _} = await(fn -> start_queued(ctx.sessions, "app-epic") end)

    # The caller's deadline is the row's less its slack, 60 s: the row's own has not passed.
    [%{id: id, status: "starting", deadline: deadline}] = Starts.rows(ctx.starts, "test")
    Agent.update(ctx.clock, fn _ -> deadline - 60_000 end)
    :ok = :sys.resume(ctx.sessions)

    assert {:refused, :caller_gone} = Task.await(late, scaled(10_000))
    assert {:ok, %{status: "refused"}} = await(fn -> start_row(ctx, id, "refused") end)
    assert %{status: "declared", pid: nil} = Agents.get(ctx.agents, "app-epic")
    assert ScreenStandIn.prompts(ctx.dir) == []
  end

  # F-143 (`Team.tla`'s `MainEnds`): the end is refused while a delegate of the main session has
  # not ended (`NoDelegateWithoutParent`); then the session is stopped while idle and its row is
  # ended, so it owns nothing more; no delegate starts under it, and its name never runs again.
  # The model it was started with is the caller's (F-141's new-8).
  test "end_main ends a main session once its delegates have ended, for good", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)

    assert {:ok, _} =
             Mains.start_main(mains, "app", "app-epic", "Plan.", model: "sonnet")

    assert {:ok, %{model: "sonnet"}} = await(fn -> running(ctx, "app-epic") end)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)

    # A delegate of it waits on its own dialog: it has not ended.
    assert {:unknown, {:dialog, :trust}} = delegate(ctx, "app-epic-api", "app-epic")

    assert {:refused, {:delegates, ["app-epic-api"]}} = Mains.end_main(mains, "app-epic")
    assert %{status: "running"} = Agents.get(ctx.agents, "app-epic")

    assert {_, _} =
             Sessions.answer_dialog(ctx.sessions, "app-epic-api", :trust, "No, exit",
               press: @press
             )

    assert {:ok, _} = await(fn -> status(ctx, "app-epic-api", "stopped") end)
    assert {:ok, :ended} = Sessions.ended(ctx.sessions, "app-epic-api")

    # Idle, it is stopped by SIGTERM, and its row is ended: Agents.ended?/1 now holds.
    assert {:ok, :ended} = Mains.end_main(mains, "app-epic")
    assert Agents.ended?(Agents.get(ctx.agents, "app-epic"))
    assert {:ok, :ended} = Mains.end_main(mains, "app-epic")

    assert {:refused, {:parent_ended, "app-epic"}} = delegate(ctx, "app-epic-web", "app-epic")
    assert {:refused, {:running, "app-epic"}} = Mains.start_main(mains, "app", "app-epic", "Go.")
    assert {:refused, {:not_stopped, "ended"}} = Mains.resume_main(mains, "app-epic")

    assert {:refused, {:ended, "app-epic"}} =
             Sessions.resume(ctx.sessions, "app-epic", ctx.account, "s", role: :parent)

    # A declared main session with no process is ended at once.
    assert {:ok, :ended} = Mains.end_main(mains, "app-main")
    assert {:refused, {:not_main, "delegate"}} = Mains.end_main(mains, "app-epic-api")
  end

  # Dialog.tla's AskEnd, EndTerm and EndDone (F-231's new-3): a main session whose start waits
  # on a startup dialog is ended by the operator, forced or not, with no answer first. Past the
  # trust and imports dialogs the rule pressed (F-286, F-313), a start's menu (F-203) waits on a
  # person and has no exit option, so its held program gets SIGTERM; its agent row is ended,
  # and the start that waited is refused, `ended`. It ran no turn. The exit option's press is
  # `Sessions`' own test of `end_main/3`.
  test "end_main ends a main session whose start waits on a startup dialog", ctx do
    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(),
        dialogs: [:trust, :imports, :menu]
      )

    launch = Keyword.put(ctx.mains_opts[:launch], :claude, claude)
    mains = mains(%{ctx | mains_opts: Keyword.put(ctx.mains_opts, :launch, launch)})
    assert {:ok, _} = level(ctx, mains)

    assert {:unknown, {:dialog, :start_menu}} =
             Mains.start_main(mains, "app", "app-epic", "Plan.")

    assert [%{status: "starting", id: id}] = Starts.rows(ctx.starts, "test")

    assert {:ok, :ended} = Mains.end_main(mains, "app-epic", force: true)
    assert Agents.ended?(Agents.get(ctx.agents, "app-epic"))
    assert ScreenStandIn.prompts(ctx.dir) == []

    Mains.cue(mains, %{topic: "sessions:test", ids: []})
    assert {:ok, %{reason: reason}} = await(fn -> start_row(ctx, id, "refused") end)
    assert reason =~ "ended"
    assert {:ok, [_]} = await(fn -> leases(ctx, &(&1.released_at != nil)) end)
    assert {:refused, {:running, "app-epic"}} = Mains.start_main(mains, "app", "app-epic", "Go.")
  end

  # F-141's new-5: a resume is new work, with a lease of its own, class main session; the first
  # start's lease went once its process ended.
  test "resume_main resumes a stopped main session under a lease of its own", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)

    assert {:refused, {:not_stopped, "declared"}} = Mains.resume_main(mains, "app-main")
    assert {:ok, _} = Mains.start_main(mains, "app", "app-main", nil)
    assert {:ok, %{session_id: sid}} = await(fn -> running(ctx, "app-main") end)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)

    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "app-main", press: @press)
    assert {:ok, [_]} = await(fn -> leases(ctx, & &1.released_at) end)

    # A fix's resume acts only on the state its claim holds (F-143's new-1).
    assert {:ok, %{status: "stopped", session_id: ^sid} = dead} =
             Mains.fix_state(mains, "app-main")

    assert {:refused, {:moved, ^dead}} =
             Mains.resume_main(mains, "app-main", state: %{dead | pid: -1})

    assert {:ok, _} = Mains.resume_main(mains, "app-main", state: dead)

    # The start's row says which session it resumed (F-143's new-5).
    assert [%{resume: nil}, %{id: id, resume: ^sid}] =
             Starts.rows(ctx.starts, "test")

    key = Work.key("test", id)

    assert {:ok, [%{holder: {"main", ^key}}]} =
             await(fn -> leases(ctx, &is_nil(&1.released_at)) end)

    assert {:ok, %{session_id: ^sid}} = await(fn -> running(ctx, "app-main") end)
  end

  # F-275: a main is shown under the app's title, in `--name` and `--remote-control`, while its
  # agent name stays its address; the start is confirmed by the session file with the title.
  test "a main's title goes to both flags, stays on its row, and a resume may change it", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    flags = fn argv, title -> {flag(argv, "--name"), flag(argv, "--remote-control"), title} end

    assert {:refused, {:bad, :title}} =
             Mains.start_main(mains, "app", "app-epic", "Plan.", title: "two\nlines")

    assert {Starts.rows(ctx.starts, "test"), Agents.get(ctx.agents, "app-epic")} == {[], nil}
    assert ScreenStandIn.argvs(ctx.dir) == []

    title = "Acme - app"

    assert {:ok, _} =
             Mains.start_main(mains, "app", "app-epic", "Plan.", title: title)

    assert {:ok, %{title: ^title, session_id: sid, pid: pid}} =
             await(fn -> running(ctx, "app-epic") end)

    # A stop is refused while the turn of the start's prompt still runs.
    assert {:ok, _} = await(fn -> ScreenStandIn.settled(ctx.dir, pid) end, scaled(10_000))
    assert {:ok, [argv]} = await(fn -> nonempty(ScreenStandIn.argvs(ctx.dir)) end)
    assert {title, title, title} == flags.(argv, title)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)

    # A resume that names no title keeps the row's; one that names one changes it.
    for {given, shown} <- [{[], title}, {[title: "Acme - app 2"], "Acme - app 2"}] do
      assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "app-epic", press: @press)
      free = fn -> if leases(ctx, &is_nil(&1.released_at)) == :none, do: {:ok, :free} end
      assert {:ok, :free} = await(free)
      File.rm_rf!(Path.join(ctx.dir, "argv"))
      File.mkdir_p!(Path.join(ctx.dir, "argv"))
      assert {:refused, {:bad, :title}} = Mains.resume_main(mains, "app-epic", title: "-x")
      assert {:ok, _} = Mains.resume_main(mains, "app-epic", given)
      assert {:ok, %{title: ^shown, session_id: ^sid}} = await(fn -> running(ctx, "app-epic") end)
      assert {:ok, [argv]} = await(fn -> nonempty(ScreenStandIn.argvs(ctx.dir)) end)
      assert {shown, shown, shown} == flags.(argv, shown)
      assert {:ok, _} = await(fn -> settled(ctx, mains) end)
    end

    # The agent name is still the address: a main without a title launches under it.
    assert {:ok, _} = Mains.start_main(mains, "app", "app-main", nil)
    assert {:ok, %{title: nil}} = await(fn -> running(ctx, "app-main") end)

    assert {:ok, argvs} =
             await(fn ->
               if length(ScreenStandIn.argvs(ctx.dir)) == 2,
                 do: {:ok, ScreenStandIn.argvs(ctx.dir)}
             end)

    assert Enum.any?(argvs, &(flags.(&1, nil) == {"app-main", "app-main", nil}))
  end

  # F-357: a main's effort is the caller's, checked before any row, on `--effort` and its row; a
  # resume that names none keeps the row's, and one that names one writes it.
  test "a main's effort goes to its launch and row, and a resume keeps or changes it", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)

    assert {:refused, {:bad, :effort}} =
             Mains.start_main(mains, "app", "app-epic", "Plan.", effort: "extreme")

    assert {Starts.rows(ctx.starts, "test"), Agents.get(ctx.agents, "app-epic")} == {[], nil}

    assert {:ok, _} = Mains.start_main(mains, "app", "app-epic", "Plan.", effort: "high")

    assert {:ok, %{effort: "high", effort_source: "launch"}} =
             await(fn -> running(ctx, "app-epic") end)

    assert {:ok, [argv]} = await(fn -> nonempty(ScreenStandIn.argvs(ctx.dir)) end)
    assert flag(argv, "--effort") == "high"
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)

    for {given, level} <- [{[], "high"}, {[effort: "low"], "low"}] do
      assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "app-epic", press: @press)
      free = fn -> if leases(ctx, &is_nil(&1.released_at)) == :none, do: {:ok, :free} end
      assert {:ok, :free} = await(free)
      File.rm_rf!(Path.join(ctx.dir, "argv"))
      File.mkdir_p!(Path.join(ctx.dir, "argv"))
      assert {:refused, {:bad, :effort}} = Mains.resume_main(mains, "app-epic", effort: "x")
      assert {:ok, _} = Mains.resume_main(mains, "app-epic", given)
      assert {:ok, %{effort: ^level}} = await(fn -> running(ctx, "app-epic") end)
      assert {:ok, [argv]} = await(fn -> nonempty(ScreenStandIn.argvs(ctx.dir)) end)
      assert flag(argv, "--effort") == level
      assert {:ok, _} = await(fn -> settled(ctx, mains) end)
    end
  end

  # F-915: judged on the model the launch will run: the caller's, else the row's, else the
  # instance's. A stored one that is refused leaves the row, and a resume that names another runs.
  test "a refused model starts no main session, and a stored one is resumed only on another",
       ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    assert {:ok, _} = Mains.start_main(mains, "app", "app-epic", "Plan.", model: "m-Old-1")
    assert {:ok, %{session_id: sid}} = await(fn -> running(ctx, "app-epic") end)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "app-epic", press: @press)
    free = fn -> if leases(ctx, &is_nil(&1.released_at)) == :none, do: {:ok, :free} end
    assert {:ok, :free} = await(free)
    GenServer.stop(mains)

    refusing = &%{ctx | mains_opts: Keyword.put(ctx.mains_opts, :refused_models, &1)}
    mains = mains(refusing.(["old"]))
    assert {:ok, _} = level(ctx, mains)

    refused = {:refused, {:model_refused, "m-old-2"}}
    assert Mains.start_main(mains, "app", "app-two", "Go.", model: "m-old-2") == refused
    # Its start wrote no row: the one there is the other session's.
    assert [%{name: "app-epic"}] = Starts.rows(ctx.starts, "test")
    assert Agents.get(ctx.agents, "app-two") == nil

    assert Mains.resume_main(mains, "app-epic", model: "m-old-2") == refused
    assert Mains.resume_main(mains, "app-epic") == {:refused, {:model_refused, "m-Old-1"}}

    assert %{status: "stopped", model: "m-Old-1", session_id: ^sid} =
             Agents.get(ctx.agents, "app-epic")

    assert {:ok, _} = Mains.resume_main(mains, "app-epic", model: "sonnet")
    assert {:ok, %{model: "sonnet"}} = await(fn -> running(ctx, "app-epic") end)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)
    GenServer.stop(mains)

    # With no model named, the instance's own is judged.
    mains = mains(refusing.(["opus"]))
    assert {:ok, _} = level(ctx, mains)
    refused = {:refused, {:model_refused, "opus"}}
    assert Mains.start_main(mains, "app", "app-two", "Go.") == refused
  end

  # F-1054: an old id that is given is refused with the one to use; the row's own goes on, and
  # `Sessions` launches the new one.
  test "a replaced model is refused when given, and a stored one resumes on the new", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    assert {:ok, _} = Mains.start_main(mains, "app", "app-epic", "Plan.", model: "m-old-1")
    assert {:ok, _} = await(fn -> running(ctx, "app-epic") end)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "app-epic", press: @press)
    free = fn -> if leases(ctx, &is_nil(&1.released_at)) == :none, do: {:ok, :free} end
    assert {:ok, :free} = await(free)
    GenServer.stop(mains)

    # The new id is no refused word, though the old one's is.
    replaced = %{"m-old-1" => "m-new-2"}
    :sys.replace_state(ctx.sessions, &%{&1 | replaced_models: replaced}, scaled(5_000))
    more = [refused_models: ["old"], replaced_models: replaced]
    mains = mains(%{ctx | mains_opts: Keyword.merge(ctx.mains_opts, more)})
    assert {:ok, _} = level(ctx, mains)

    refused = {:refused, {:model_replaced, "M-old-1", "m-new-2"}}
    assert Mains.start_main(mains, "app", "app-two", "Go.", model: "M-old-1") == refused
    assert Agents.get(ctx.agents, "app-two") == nil
    assert Mains.resume_main(mains, "app-epic", model: "M-old-1") == refused
    assert %{status: "stopped", model: "m-old-1"} = Agents.get(ctx.agents, "app-epic")

    assert {:ok, _} = Mains.resume_main(mains, "app-epic")
    assert {:ok, %{model: "m-new-2"}} = await(fn -> running(ctx, "app-epic") end)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)
  end

  defp flag(argv, name), do: argv |> Enum.drop_while(&(&1 != name)) |> Enum.at(1)

  # F-146's new-5: the operator answers a main session's held PermissionRequest through
  # Intake, on the state its claim holds (Team.tla's CanAct), as an interactive delegate's.
  test "answer sends a main session's held permission request its decision, once", ctx do
    db = Path.join(ctx.dir, "intake.db")
    intake = start_supervised!({Intake, db: db, host: "test"})
    mains = start_supervised!({Mains, ctx.mains_opts ++ [intake: intake, intake_db: db]})
    assert {:ok, _} = level(ctx, mains)

    assert {:ok, %{held: []}} = Mains.fix_state(mains, "app-main")
    assert {:refused, {:not_held, "1"}} = Mains.answer(mains, "app-main", "1", "allow")
    assert {:ok, _} = Mains.start_main(mains, "app", "app-main", nil)
    assert {:ok, %{session_id: sid}} = await(fn -> running(ctx, "app-main") end)

    me = self()

    hold = fn tool, input ->
      body = %{
        "hook_event_name" => "PermissionRequest",
        "session_id" => sid,
        "tool_use_id" => tool,
        "tool_name" => "Bash",
        "tool_input" => input
      }

      Task.async(fn ->
        # The holder, as `Intake.Plug` is: it writes the decision, then says so.
        {:ok, {:held, held, ref, _}} = Intake.post(intake, "work", JSON.encode!(body))
        send(me, {:held, tool})

        receive do
          {^ref, {:decision, text}} ->
            :ok = Intake.written(intake, held, ref)
            JSON.decode!(text)
        after
          10_000 -> :none
        end
      end)
    end

    first = hold.("t1", %{"command" => "ls"})
    assert_receive {:held, "t1"}, scaled(5_000)
    assert {:ok, %{held: [id]} = state} = Mains.fix_state(mains, "app-main")
    assert {:refused, {:bad, :label}} = Mains.answer(mains, "app-main", id, "yes", state: state)

    assert {:refused, {:moved, ^state}} =
             Mains.answer(mains, "app-main", id, "allow", state: %{state | held: []})

    assert {:ok, :sent} = Mains.answer(mains, "app-main", id, "allow", state: state)

    assert %{"hookSpecificOutput" => %{"decision" => %{"behavior" => "allow"}}} =
             Task.await(first, scaled(5_000))

    # The answer moved the state: the old one acts nothing, and a second request is its own.
    assert {:refused, {:moved, %{held: []}}} =
             Mains.answer(mains, "app-main", id, "allow", state: state)

    # F-1050: its card can't show all of it, so it takes a deny alone, on the state of the allow.
    second = hold.("t2", %{"command" => String.duplicate("a", 70_000)})
    assert_receive {:held, "t2"}, scaled(5_000)
    assert {:ok, %{held: [two]} = state} = Mains.fix_state(mains, "app-main")
    withheld = Mains.fix_check({:answer, two, "allow"}, state)
    assert {:refused, {:withheld, why}} = withheld
    assert why =~ "too long"
    assert Mains.fix_check({:answer, two, "deny"}, state) == :ok
    assert Mains.answer(mains, "app-main", two, "allow", state: state) == withheld
    assert Mains.answer(mains, "app-main", two, "allow") == withheld
    assert {:ok, :sent} = Mains.answer(mains, "app-main", two, "deny", state: state)

    assert %{"hookSpecificOutput" => %{"decision" => %{"behavior" => "deny", "message" => _}}} =
             Task.await(second, scaled(5_000))

    # Without an Intake, Mains answers none.
    assert {:refused, :no_intake} = Mains.answer(mains(ctx), "app-main", two, "allow")
  end

  # F-141's new-4: a start refused once its brief was stored settles that one row, ended.
  test "a refused start's brief is settled ended", ctx do
    mains =
      mains(%{ctx | mains_opts: ctx.mains_opts ++ [mcp: fn _ -> {:refused, :no_config} end]})

    assert {:ok, _} = level(ctx, mains)

    assert {:refused, :no_config} = Mains.start_main(mains, "app", "app-epic", "Plan.")
    assert [%{status: "refused", brief_uuid: uuid}] = Starts.rows(ctx.starts, "test")
    {:ok, mtable} = Mailbox.Table.open(ctx.mailbox_db)
    assert %{status: "ended"} = Mailbox.Table.by_uuid(mtable, uuid)
  end

  # F-141's new-6: a stale lock is a state the view shows, never removed here; once a person
  # clears it, the pull it held back goes.
  test "a checkout's stale index.lock shows as locked until a person clears it", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)

    lock = Path.join([ctx.checkout, ".git", "index.lock"])
    File.write!(lock, "")
    commit!(ctx, ctx.origin, "while locked")
    assert :ok = Mains.landed(mains, "app")

    assert {:ok, %{owed: "true"}} = await(fn -> state(mains, "locked", owed: "true") end)
    assert File.exists?(lock)

    File.rm!(lock)
    assert {:ok, _} = level(ctx, mains)
  end

  # F-156: an app's conversations copied in by `bin/caf-import`'s work, two projects each with
  # its own checkout directory, resumed by name in the right checkout; a second import copies
  # nothing; an import while a session of the account runs is refused.
  test "an imported conversation resumes by name in its project's checkout", ctx do
    web = Path.join(ctx.dir, "web_repo")
    git!(ctx, ["init", "-q", "-b", "main", web])
    commit!(ctx, web, "init")
    projects = Map.put(ctx.mains_opts[:projects], "web", %{ctx.project | origin: web})
    ctx = %{ctx | mains_opts: Keyword.put(ctx.mains_opts, :projects, projects)}
    web_checkout = Mains.project(ctx.dir, "web", projects["web"]).repo
    assert Path.basename(web_checkout) == "web_repo"

    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    assert {:ok, _} = await(fn -> ready(mains, "web") end, scaled(15_000))

    # The person's own config directory: two conversations under two old cwds, memory, settings
    # and a login that must stay behind.
    source = Path.join(ctx.dir, "old-claude")
    {:ok, app_dir} = Transcripts.project_dir(source, "/old/app")
    {:ok, web_dir} = Transcripts.project_dir(source, "/old/web")
    write!(Path.join(app_dir, "s-app.jsonl"), ~s({"type":"user"}\n))
    write!(Path.join([app_dir, "s-app", "subagents", "a.jsonl"]), "{}\n")
    write!(Path.join([app_dir, "memory", "MEMORY.md"]), "kept from before")
    write!(Path.join(web_dir, "s-web.jsonl"), ~s({"type":"user"}\n))
    # A setting naming a path this host lacks is kept, and named (F-177).
    dirs = %{"additionalDirectories" => [ctx.dir, "/old/docs"]}
    settings = JSON.encode!(%{"model" => "opus", "permissions" => dirs})
    write!(Path.join(source, "settings.json"), settings)
    write!(Path.join(source, ".credentials.json"), "secret")

    # The import's home is the framework's; its accounts are the Sessions' account's own.
    File.ln_s!(Path.join(ctx.dir, "home/accounts"), Path.join(ctx.dir, "accounts"))

    run = %{
      home: ctx.dir,
      account: "work",
      source: source,
      maps: [{"/old/app", "app"}, {"/old/web", "web"}],
      names: %{"s-app" => "app-epic", "s-web" => "web-epic"},
      metas: %{"s-app" => %{"epic" => 7}},
      programs: programs()
    }

    # The app's tables named by `--db` (F-177): none there, so it never started on this host.
    elsewhere = Path.join(ctx.dir, "elsewhere.db")
    assert {:refused, {:no_app_start, ^elsewhere}} = Import.run(Map.put(run, :db, elsewhere))

    # A Claude Code run by hand on the source or the account is no row, but its session file
    # names a live process, by its pid and start time (F-177): nothing is copied.
    me = String.to_integer(System.pid())
    live = JSON.encode!(%{pid: me, sessionId: "by-hand", procStart: lstart(me)})
    config = ctx.account.config_dir

    for dir <- [source, config] do
      file = Path.join([dir, "sessions", "#{me}.json"])
      write!(file, live)
      assert {:refused, {:running, [^me]}} = Import.run(run)
      write!(file, ~s({"pid": #{me}, "sess))
      assert {:refused, {:may_run, [^me]}} = Import.run(run)
      File.rm!(file)
    end

    # A prepare made the account's settings with only its rules (F-447): not the person's own.
    assert %{"permissions" => _} = JSON.decode!(File.read!(Path.join(config, "settings.json")))

    assert {:ok, lines} = Import.run(run)
    assert Enum.any?(lines, &(&1 =~ "s-app: imported (main session app-epic"))

    assert ("settings: settings.json keeps permissions.additionalDirectories[1], naming " <>
              "/old/docs, not on this host") in lines

    refute Enum.any?(lines, &(&1 =~ "naming #{ctx.dir}"))
    {:ok, transcript} = Transcripts.path(config, ctx.checkout, "s-app")
    assert File.read!(transcript) == ~s({"type":"user"}\n)
    assert File.exists?(Path.join([Path.rootname(transcript), "subagents", "a.jsonl"]))
    assert {:ok, _} = Transcripts.path(config, web_checkout, "s-web") |> then(&exists/1)
    {:ok, memory} = Memory.dir(ctx.dir, ctx.checkout)
    assert File.read!(Path.join(memory, "MEMORY.md")) == "kept from before"
    # The person's settings, with the rules the prepare had written kept (F-447).
    copied = JSON.decode!(File.read!(Path.join(config, "settings.json")))
    assert %{"model" => "opus", "permissions" => %{"additionalDirectories" => _}} = copied
    assert ["Artifact", "mcp__caf__screen"] -- copied["permissions"]["allow"] == []
    refute File.exists?(Path.join(config, ".credentials.json"))

    # A second run copies nothing, and says so.
    assert {:ok, again} = Import.run(run)
    assert Enum.any?(again, &(&1 =~ "s-app: imported already"))
    assert Enum.any?(again, &(&1 =~ "memory: 0 file(s) copied, 1 there already"))

    # At its next start Mains has Sessions write each named one, stopped, to be resumed.
    GenServer.stop(mains)
    mains = mains(ctx)
    # Declared after the start (F-739), before any message is read.
    _ = state_of(mains)

    assert %{kind: "main", status: "stopped", session_id: "s-app", project: "app"} =
             app = Agents.get(ctx.agents, "app-epic")

    assert app.cwd == ctx.checkout and Agents.meta(app) == %{"epic" => 7}

    assert %{status: "stopped", session_id: "s-web", cwd: ^web_checkout} =
             Agents.get(ctx.agents, "web-epic")

    # The app's start-or-resume: a start is refused, as for any session to resume; the resume
    # takes it up in the app's checkout, with the memory it had.
    assert {:refused, {:running, "app-epic"}} = Mains.start_main(mains, "app", "app-epic", "Go.")
    assert {:ok, _} = Mains.resume_main(mains, "app-epic")
    assert {:ok, %{session_id: "s-app", cwd: cwd}} = await(fn -> running(ctx, "app-epic") end)
    assert cwd == ctx.checkout
    {:ok, account_dir} = Transcripts.project_dir(config, ctx.checkout)
    assert File.read!(Path.join([account_dir, "memory", "MEMORY.md"])) == "kept from before"

    # While a session of the account runs, nothing is imported.
    assert {:refused, {:running, ["app-epic"]}} = Import.run(run)
  end

  # F-177 (`Move.tla`'s Resume): a conversation is only in the account it ran on or was imported
  # into, so a resume runs there, even with another account's allowance larger; only when that
  # account is refused does it go to another, which first takes a copy (ResumeCopy); a copy
  # refused leaves the row on its own account (CopyRefused). `TranscriptKept`.
  # F-692: a move's resume the hold refused left the row `refused`, its `session_id` empty and
  # the id in `resume` alone, which no act could take up. The operator's resume takes it up from
  # the `resume` column, on the row's account, where the transcript is.
  test "a main a refused resume left with no session id resumes from its resume column", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    imported(ctx, "app-epic", "s-epic")
    left_refused(ctx, "app-epic", "s-epic", ~s(["scope_loaded","caf-0a1b-app-epic"]))

    assert {:ok, %{status: "refused", session_id: "s-epic"} = state} =
             Mains.fix_state(mains, "app-epic")

    assert :ok = Mains.fix_check(:resume, state)
    assert {:ok, _} = Mains.resume_main(mains, "app-epic", state: state)
    assert [%{account: "work", resume: "s-epic"}] = Starts.rows(ctx.starts, "test")
    assert {:ok, %{session_id: "s-epic"}} = await(fn -> running(ctx, "app-epic") end)
  end

  # F-692: such a row is taken up only where its transcript is, and only for a refusal that ran
  # no process: one whose socket a process holds (`{:live, name}`) is not.
  test "a refused main whose transcript is not on its account is not resumed", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    transcript = imported(ctx, "app-epic", "s-epic")
    left_refused(ctx, "app-epic", "s-epic", ~s(["scope","Failed to start"]))
    File.rename!(transcript, transcript <> ".away")

    assert {:refused, {:no_transcript, "work"}} = Mains.resume_main(mains, "app-epic")
    assert %{status: "refused"} = Agents.get(ctx.agents, "app-epic")
    assert Starts.rows(ctx.starts, "test") == []

    File.rename!(transcript <> ".away", transcript)
    left_refused(ctx, "app-epic", "s-epic", ~s(["live","app-epic"]))
    assert {:ok, %{session_id: nil} = state} = Mains.fix_state(mains, "app-epic")
    assert {:refused, {:not_stopped, "refused"}} = Mains.fix_check(:resume, state)
    assert {:refused, {:not_stopped, "refused"}} = Mains.resume_main(mains, "app-epic")
  end

  # A stopped main session of `work` with a transcript there, as an import leaves one.
  defp imported(ctx, name, sid) do
    {:ok, transcript} = Transcripts.path(ctx.account.config_dir, ctx.checkout, sid)
    write!(transcript, ~s({"type":"user"}\n))
    entry = %{session_id: sid, account: "work", project: "app", meta: nil}
    entry = Map.merge(entry, %{name: name, cwd: ctx.checkout})
    assert {:ok, _} = Sessions.import_main(ctx.sessions, name, entry)
    transcript
  end

  # The row as a resume the hold refused writes it (seen live, F-692): `refused` with the hold's
  # reason, no session id, the id only in `resume`.
  defp left_refused(ctx, name, sid, reason) do
    %{id: id} = Agents.get(ctx.agents, name)
    fields = [status: "refused", reason: reason, session_id: nil, resume: sid, pid: nil]
    Sessions.Table.update(ctx.agents.db, id, fields)
  end

  # Two accounts more than the one the test's sessions run on, `spare` and `third`, each with
  # room, and a `Mains` whose reads of an account's room and login the test sets (`room!/3`,
  # `login!/3`). The stopped main `app-epic` of `work` is one an import leaves.
  defp accounts!(ctx, more \\ []) do
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work", "spare", "third"])

    for {name, used} <- [{"spare", 5}, {"third", 15}] do
      {:ok, _} = Accounts.prepare(accounts, name, %{})
      {:ok, file} = Accounts.usage_file(accounts, name)
      week = %{"seven_day" => %{"used_percentage" => used, "resets_at" => 4_000_000_000}}
      File.write!(file, JSON.encode!(%{"rate_limits" => week}))
    end

    usage_opts = [accounts: accounts, host: "test", db: Path.join(ctx.dir, "usage2.db")]
    usage = start_supervised!(Supervisor.child_spec({Usage, usage_opts}, id: :usage2))
    {:ok, _} = Usage.read(usage)
    reads = start_supervised!(Supervisor.child_spec({Agent, fn -> %{} end}, id: :reads))
    acts_db = Path.join(ctx.dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "s1", host: "test", instance: "t"})
    allowance = fn account -> Agent.get(reads, &Map.get(&1, {:room, account}, :room)) end

    # The login as `Logins.check/3` answers it (F-181).
    usable = fn account ->
      with {:ok, a} <- Accounts.ready(accounts, account),
           :ok <- Agent.get(reads, &Map.get(&1, {:login, account}, :ok)),
           do: {:ok, a}
    end

    opts = [accounts: accounts, usage: usage, allowance: allowance, acts: acts, usable: usable]
    ctx = %{ctx | mains_opts: Keyword.merge(ctx.mains_opts, opts ++ more)}
    ctx = Map.merge(ctx, %{reads: reads, acts: acts, accounts: accounts})
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    {ctx, mains}
  end

  defp room!(ctx, account, answer),
    do: Agent.update(ctx.reads, &Map.put(&1, {:room, account}, answer))

  defp login!(ctx, account, answer),
    do: Agent.update(ctx.reads, &Map.put(&1, {:login, account}, answer))

  @logged_out {:refused, {:login, :logged_out}}

  # The copies `Mains` made for a resume on another account.
  defp copies(ctx), do: for(%{act: "copy"} = row <- elem(Acts.rows(ctx.acts), 1), do: row)

  # A resume that goes on under row `id` on `account`. A start on another account than `work` is
  # never confirmed by this Registry, so the row alone shows it.
  defp goes_on(ctx, id, account) do
    case Starts.get(ctx.starts, id) do
      %{status: status, account: ^account} = row when status in ["starting", "running"] ->
        {:ok, row}

      row ->
        row
    end
  end

  # A pass that answered a cue of an account's login.
  defp pass(mains) do
    Mains.cue(mains, %{topic: "logins:test", ids: []})
    state_of(mains)
  end

  test "a resume runs on its row's account, and on another only after a yes and a copy", ctx do
    {ctx, mains} = accounts!(ctx)
    for name <- ["spare", "third"], do: login!(ctx, name, @logged_out)

    # A stopped main session of `work`, as an import leaves one: its conversation is there alone.
    transcript = imported(ctx, "app-epic", "s-epic")
    write!(Path.join([Path.rootname(transcript), "subagents", "a.jsonl"]), "{}\n")

    # `spare` has more allowance left; the resume runs where the conversation is (ResumeHere).
    login!(ctx, "spare", :ok)
    assert {:ok, started} = Mains.resume_main(mains, "app-epic")
    refute Map.has_key?(started, :asked)
    assert [%{account: "work", resume: "s-epic"}] = Starts.rows(ctx.starts, "test")
    assert {:ok, %{account: "work"}} = await(fn -> running(ctx, "app-epic") end)
    assert {:ok, _} = await(fn -> settled(ctx, mains) end)
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "app-epic", press: @press)
    assert {:ok, :none} = await(fn -> held(ctx) end)

    # `work`'s windows spent, and no other logged in: no usable account has room, so the resume
    # waits for the reset (F-196), until a person leaves it.
    login!(ctx, "spare", @logged_out)
    room!(ctx, "work", {:spent, 4_000_000_000_000})

    assert {:ok, %{id: waiting, waiting: 4_000_000_000_000}} =
             Mains.resume_main(mains, "app-epic")

    assert %{status: "waiting", resume: "s-epic", tell: nil, reason: nil} =
             Starts.get(ctx.starts, waiting)

    assert {:refused, {:waiting, "app-epic"}} = Mains.resume_main(mains, "app-epic")

    assert {:refused, {:bad, :choice}} =
             Mains.answer_wait(mains, waiting, {"resume", "spare"}, "sam")

    assert {:ok, :left} = Mains.answer_wait(mains, waiting, "leave", "sam")
    assert %{status: "refused", reason: "left"} = Starts.get(ctx.starts, waiting)

    # `spare` logged in: the resume asks for it, and nothing is copied before the yes. The copy
    # refused, the row stays on `work`, stopped (CopyRefused).
    login!(ctx, "spare", :ok)
    File.rename!(transcript, transcript <> ".away")
    assert {:ok, %{id: id, asked: "spare"}} = Mains.resume_main(mains, "app-epic")
    assert copies(ctx) == []
    assert {:ok, :resuming} = Mains.answer_wait(mains, id, {"resume", "spare"}, "sam")

    assert {:ok, %{account: "spare", reason: reason}} =
             await(fn -> start_row(ctx, id, "refused") end)

    assert reason == ~s(["copy",["no_transcript","enoent"]])
    assert %{account: "work", status: "stopped"} = Agents.get(ctx.agents, "app-epic")
    File.rename!(transcript <> ".away", transcript)
    assert {:ok, :none} = await(fn -> held(ctx) end)

    # The yes again: the copy, then the resume on `spare` under the same session id.
    assert {:ok, %{id: id, asked: "spare"}} = Mains.resume_main(mains, "app-epic")
    assert {:ok, :resuming} = Mains.answer_wait(mains, id, {"resume", "spare"}, "sam")
    {:ok, spare} = Accounts.config_dir(ctx.accounts, "spare")
    {:ok, copy} = Transcripts.path(spare, ctx.checkout, "s-epic")
    subagent = Path.join([Path.rootname(copy), "subagents", "a.jsonl"])

    # The copy's act is recorded `verified` only after its files (F-477, F-599).
    copied = fn -> if match?([_, %{outcome: "verified"}], copies(ctx)), do: {:ok, :copied} end
    assert {:ok, _} = await(copied)
    assert File.read!(copy) == File.read!(transcript)
    assert File.exists?(subagent)
    assert {:ok, %{waited: "sam", resume: "s-epic"}} = await(fn -> goes_on(ctx, id, "spare") end)
    assert {:refused, :settled} = Mains.answer_wait(mains, id, {"resume", "spare"}, "sam")
  end

  # Move.tla's Asked, AskedOnce, WaitGoesOn and its restart (F-1093).
  test "a resume whose account is refused asks once, and resumes there once it works", ctx do
    {ctx, mains} = accounts!(ctx)
    imported(ctx, "app-epic", "s-epic")
    login!(ctx, "work", @logged_out)

    assert {:ok, %{id: id, account: nil, session_id: nil, waiting: nil, asked: "spare"}} =
             Mains.resume_main(mains, "app-epic")

    assert %{status: "waiting", account: "", until: nil, waited: nil} =
             row = Starts.get(ctx.starts, id)

    question = Question.of(row)
    assert %{"own" => "work", "to" => "spare", "why" => ["login", "logged_out"]} = question
    assert {:refused, {:waiting, "app-epic"}} = Mains.resume_main(mains, "app-epic")

    # A restart and its passes keep the one question as it is.
    Process.exit(mains, :kill)
    mains = mains(ctx)
    pass(mains)
    assert [^row] = Starts.rows(ctx.starts, "test")

    # `wait` holds for this refusal: no pass asks again, and no yes is taken.
    assert {:refused, {:bad, :choice}} = Mains.answer_wait(mains, id, "resume", "sam")
    assert {:ok, :waiting} = Mains.answer_wait(mains, id, "wait", "sam")
    pass(mains)
    assert %{status: "waiting", waited: "sam"} = row = Starts.get(ctx.starts, id)
    assert Question.of(row) == question
    assert {:refused, :settled} = Mains.answer_wait(mains, id, {"resume", "spare"}, "sam")

    # Nor once the other accounts are spent: the refusal is the main's own account's, not theirs.
    spent = %{"seven_day" => %{"used_percentage" => 100, "resets_at" => 4_000_000_000}}

    for name <- ["spare", "third"] do
      {:ok, file} = Accounts.usage_file(ctx.accounts, name)
      File.write!(file, JSON.encode!(%{"rate_limits" => spent}))
    end

    {:ok, _} = Usage.read(ctx.mains_opts[:usage])
    pass(mains)
    assert Starts.get(ctx.starts, id) == row

    # A check that cannot tell is no refusal and no room: the row waits on.
    login!(ctx, "work", {:unknown, :timeout})
    pass(mains)
    assert %{status: "waiting", waited: "sam"} = Starts.get(ctx.starts, id)

    # Its own account logged in again: the resume goes on there, with no copy.
    login!(ctx, "work", :ok)
    pass(mains)
    assert {:ok, _} = await(fn -> goes_on(ctx, id, "work") end)
    assert {:ok, %{account: "work"}} = await(fn -> running(ctx, "app-epic") end)
    assert copies(ctx) == []
  end

  # Limit.tla's StartAtReset for a resume (`again_account/3`), and Move.tla's Asked at it.
  test "a resume that waited for a reset asks there, and a newer limit asks anew", ctx do
    clock = [clock: fn -> Agent.get(ctx.clock, & &1) end, check_wait: @subject_hold_check_wait]
    {ctx, mains} = accounts!(ctx, clock)
    imported(ctx, "app-epic", "s-epic")
    now = Agent.get(ctx.clock, & &1)
    {first, second, third} = {now + 3_600_000, now + 7_200_000, now + 10_800_000}
    at! = fn ms -> Agent.update(ctx.clock, fn _ -> ms end) && pass(mains) end

    # Every account spent: a plain wait. At its reset `work` is limited anew and `spare` has room.
    for name <- ["work", "spare", "third"], do: room!(ctx, name, {:spent, first})
    assert {:ok, %{id: id, waiting: ^first} = plain} = Mains.resume_main(mains, "app-epic")
    refute Map.has_key?(plain, :asked)
    room!(ctx, "work", {:spent, second})
    room!(ctx, "spare", :room)
    at!.(first + 120_000)
    assert %{status: "waiting", until: ^second} = row = Starts.get(ctx.starts, id)
    assert row.deadline == second + 120_000
    assert %{"to" => "spare", "why" => ["allowance", ^second]} = Question.of(row)
    assert {:ok, :waiting} = Mains.answer_wait(mains, id, "wait", "sam")

    # A later limit of `work` at that reset is another refusal: a new question.
    room!(ctx, "work", {:spent, third})
    at!.(second + 120_000 - 1)
    assert %{until: ^second, waited: "sam"} = Starts.get(ctx.starts, id)
    at!.(second + 120_000)
    assert %{until: ^third, waited: nil} = later = Starts.get(ctx.starts, id)
    assert Question.id(later, Question.of(later)) != Question.id(row, Question.of(row))

    # Unanswered at the reset, with room again: it resumes on its own account.
    room!(ctx, "work", :room)
    at!.(third + 120_000)
    assert {:ok, _} = await(fn -> goes_on(ctx, id, "work") end)
    assert copies(ctx) == []
  end

  # Move.tla's AnswerYes: the room of the named account is read at the yes, and no other goes.
  test "a yes for an account with no room is refused, says why, and picks no other", ctx do
    {ctx, mains} = accounts!(ctx)
    imported(ctx, "app-epic", "s-epic")
    login!(ctx, "work", @logged_out)
    assert {:ok, %{id: id, asked: "spare"}} = Mains.resume_main(mains, "app-epic")
    assert {:refused, :settled} = Mains.answer_wait(mains, id, {"resume", "third"}, "sam")

    room!(ctx, "spare", {:spent, 4_000_000_000_000})
    why = {:allowance, 4_000_000_000_000}

    assert Mains.answer_wait(mains, id, {"resume", "spare"}, "sam") ==
             {:refused, {:no_room, "spare", why}}

    pass(mains)
    assert %{status: "waiting", waited: nil} = row = Starts.get(ctx.starts, id)
    assert %{"to" => "spare", "no_room" => ["allowance", _]} = Question.of(row)
    assert copies(ctx) == []

    # The refusal changes while no account has room: the resume waits and asks nothing.
    room!(ctx, "third", {:spent, 4_000_000_000_000})
    login!(ctx, "work", {:refused, {:not_prepared, "work"}})
    pass(mains)
    assert %{"to" => nil} = Question.of(Starts.get(ctx.starts, id))

    # Then one has: it asks for that one, and the yes is followed.
    room!(ctx, "third", :room)
    pass(mains)
    assert %{"to" => "third", "no_room" => nil} = Question.of(Starts.get(ctx.starts, id))
    assert {:ok, :resuming} = Mains.answer_wait(mains, id, {"resume", "third"}, "sam")
    assert {:ok, _} = await(fn -> goes_on(ctx, id, "third") end)
  end

  # Move.tla's Named: who names the account has said yes. F-692's row is one a failed move left.
  test "a main a failed move left asks; a resume that names its account goes there", ctx do
    {ctx, mains} = accounts!(ctx)
    imported(ctx, "app-epic", "s-epic")
    left_refused(ctx, "app-epic", "s-epic", ~s(["scope","Failed to start"]))
    login!(ctx, "work", @logged_out)
    assert {:ok, %{id: id, asked: "spare"}} = Mains.resume_main(mains, "app-epic")

    assert Mains.resume_main(mains, "app-epic", account: "work") ==
             {:refused, {:account, "work", {:login, :logged_out}}}

    assert {:refused, {:account, "none", _}} =
             Mains.resume_main(mains, "app-epic", account: "none")

    assert %{status: "waiting"} = Starts.get(ctx.starts, id)

    # It takes up the row that waits, so the prompt closes with it.
    resume = Task.async(fn -> Mains.resume_main(mains, "app-epic", account: "third") end)
    assert {:ok, _} = await(fn -> goes_on(ctx, id, "third") end)
    assert [_] = Starts.rows(ctx.starts, "test")
    Task.shutdown(resume, :brutal_kill)
  end

  test "a resume's question ends with its main: ended, left, or running by another act", ctx do
    {ctx, mains} = accounts!(ctx)
    login!(ctx, "work", @logged_out)

    [ended, left, runs] =
      for name <- ["app-one", "app-two", "app-three"] do
        imported(ctx, name, "s-" <> name)
        assert {:ok, %{id: id, asked: "spare"}} = Mains.resume_main(mains, name)
        id
      end

    assert {:ok, :ended} = Mains.end_main(mains, "app-one")
    pass(mains)
    assert %{status: "refused", reason: "ended"} = Starts.get(ctx.starts, ended)

    # `leave` is taken after `wait` too: only it frees a waiting row for a home move.
    assert {:ok, :waiting} = Mains.answer_wait(mains, left, "wait", "sam")
    assert {:ok, :left} = Mains.answer_wait(mains, left, "leave", "sam")
    assert %{status: "refused", reason: "left"} = Starts.get(ctx.starts, left)

    %{id: agent} = Agents.get(ctx.agents, "app-three")
    Sessions.Table.update(ctx.agents.db, agent, status: "running", account: "work")
    pass(mains)
    assert %{status: "running", account: "work", reason: nil} = Starts.get(ctx.starts, runs)
    Sessions.Table.update(ctx.agents.db, agent, status: "stopped")
  end

  # F-156: a checkout an earlier build made under the project's name goes to its directory
  # once, with the accounts' conversations, the home's memory and its worktrees' links
  # (`Checkout.tla`'s RenameOld and Repair); while a session of the project may run, the rename
  # waits, and says which (`NoSessionMoved`).
  test "a checkout under the project's name is renamed once no session runs in it", ctx do
    old = Checkout.path(ctx.dir, "app")
    git!(ctx, ["clone", "-q", "--branch", "main", "--origin", "origin", ctx.origin, old])
    tree = Path.join(ctx.dir, "tree")
    git!(ctx, ["-C", old, "worktree", "add", "-q", "-b", "unit/a", tree, "main"])

    config = ctx.account.config_dir
    {:ok, transcript} = Transcripts.path(config, old, "s-old")
    write!(transcript, "{}\n")
    {:ok, old_memory} = Memory.dir(ctx.dir, old)
    write!(Path.join(old_memory, "MEMORY.md"), "the old memory")
    File.ln_s!(old_memory, Path.join(Path.dirname(transcript), "memory"))

    # A session of the project on a dialog in the old checkout: its process may live.
    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    claude = ctx.mains_opts[:launch][:claude]
    launch = [role: :parent, cwd: old, project: "app", claude: claude]
    launch = launch ++ Keyword.delete(ctx.mains_opts[:launch], :claude)

    assert {:unknown, {:dialog, :trust}} =
             Sessions.start(ctx.sessions, "app-old", account, launch)

    acts_db = Path.join(ctx.dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "s1", host: "test", instance: "t"})
    mains = mains(%{ctx | mains_opts: ctx.mains_opts ++ [acts: acts]})

    assert {:ok, %{state: "old", reason: reason}} = await(fn -> state(mains, "old") end)
    assert reason =~ "app-old"
    assert File.dir?(old) and not File.exists?(ctx.checkout)
    assert {:refused, {:checkout, "old"}} = Mains.start_main(mains, "app", "app-epic", "Go.")

    # Once it ended, the next read renames it.
    assert {_, _} =
             Sessions.answer_dialog(ctx.sessions, "app-old", :trust, "No, exit", press: @press)

    assert {:ok, _} = level(ctx, mains)
    refute File.exists?(old)
    {:ok, moved} = Transcripts.path(config, ctx.checkout, "s-old")
    assert File.read!(moved) == "{}\n"
    refute File.exists?(Path.join(Path.dirname(moved), "memory"))
    {:ok, new_memory} = Memory.dir(ctx.dir, ctx.checkout)
    assert File.read!(Path.join(new_memory, "MEMORY.md")) == "the old memory"
    assert git!(ctx, ["-C", tree, "rev-parse", "--abbrev-ref", "HEAD"]) == "unit/a\n"

    assert [%{outcome: "failed"}, %{outcome: "verified"}] =
             for(%{act: "rename"} = row <- elem(Acts.rows(acts), 1), do: row)
  end

  # F-156: two projects in one checkout directory are refused before anything starts.
  test "two projects naming one directory are refused", ctx do
    projects = Map.put(ctx.mains_opts[:projects], "web", Map.put(ctx.project, :dir, "origin"))
    Process.flag(:trap_exit, true)

    assert {:error, {:same_dir, "origin", ["app", "web"]}} =
             Mains.start_link(Keyword.put(ctx.mains_opts, :projects, projects))
  end

  # F-229: two origins of one name, each a repository with its own trunk.
  defp other_origin(ctx) do
    other = Path.join([ctx.dir, "elsewhere", "origin"])
    git!(ctx, ["init", "-q", "-b", "main", other])
    commit!(ctx, other, "elsewhere")
    other
  end

  # F-229: in one config, two origins of one name default to one directory, which is refused;
  # `dir:` gives each its own.
  test "two projects whose origins share a name are refused, and dir: gives each its own", ctx do
    web = %{ctx.project | origin: other_origin(ctx)}
    projects = Map.put(ctx.mains_opts[:projects], "web", web)
    Process.flag(:trap_exit, true)

    assert {:error, {:same_dir, "origin", ["app", "web"]}} =
             Mains.start_link(Keyword.put(ctx.mains_opts, :projects, projects))

    projects = Map.put(projects, "web", Map.put(web, :dir, "web_origin"))
    mains = mains(%{ctx | mains_opts: Keyword.put(ctx.mains_opts, :projects, projects)})
    assert {:ok, _} = level(ctx, mains)
    assert {:ok, %{path: path}} = await(fn -> ready(mains, "web") end, scaled(15_000))
    assert path == Checkout.path(ctx.dir, "web_origin")
    assert head(ctx, path) == head(ctx, web.origin)
  end

  # F-229 (`Checkout.tla`'s `OwnCheckout`, `Break_Checkout_NoOwner`): a later config on the same
  # home names a new project whose origin has the name of an earlier project's; the earlier
  # one's row holds the directory, so `Mains` is refused, and the earlier clone is untouched.
  test "a project whose path another project's row holds is refused by Mains", ctx do
    mains = mains(ctx)
    assert {:ok, _} = level(ctx, mains)
    GenServer.stop(mains)
    before = head(ctx, ctx.checkout)

    fresh = %{ctx.project | origin: other_origin(ctx)}
    opts = Keyword.merge(ctx.mains_opts, projects: %{"fresh" => fresh}, mains: %{})
    Process.flag(:trap_exit, true)

    assert {:error, {:checkout_taken, path, "app"}} = Mains.start_link(opts)
    assert path == ctx.checkout
    assert head(ctx, ctx.checkout) == before

    # Its own directory, by `dir:`, is its own; the earlier project's row stays its own too.
    opts = Keyword.put(opts, :projects, %{"fresh" => Map.put(fresh, :dir, "fresh_origin")})
    mains = mains(%{ctx | mains_opts: opts})
    assert {:ok, %{path: path}} = await(fn -> ready(mains, "fresh") end, scaled(15_000))
    assert path == Checkout.path(ctx.dir, "fresh_origin")
    assert head(ctx, path) == head(ctx, fresh.origin)
    GenServer.stop(mains)
    assert {:ok, _} = level(ctx, mains(ctx))
  end

  # F-229 (`Checkout.tla`'s `OriginOK`, `Break_Checkout_NoOriginCheck`): a directory at the
  # project's path whose `origin` is another repository is never taken: it reads `failed`,
  # refuses a start, and is neither pulled nor changed.
  test "a directory whose origin is another repository reads failed, origin_mismatch", ctx do
    other = other_origin(ctx)
    git!(ctx, ["clone", "-q", "--branch", "main", "--origin", "origin", other, ctx.checkout])
    before = head(ctx, ctx.checkout)
    mains = mains(ctx)

    assert {:ok, %{reason: reason}} = await(fn -> state(mains, "failed") end)
    assert reason =~ "origin_mismatch" and reason =~ other

    assert {:refused, {:origin_mismatch, path, ^other}} =
             Mains.start_main(mains, "app", "app-epic", "Go.")

    assert path == ctx.checkout

    # A landing owes a pull; the read it starts reads the origin first, and goes no further.
    commit!(ctx, ctx.origin, "landed")
    {:ok, %{updated_at: at}} = Mains.checkout(mains, "app")
    assert :ok = Mains.landed(mains, "app")

    assert {:ok, _} =
             await(fn ->
               case state(mains, "failed") do
                 {:ok, %{updated_at: now}} = ok when now > at -> ok
                 other -> {:not_yet, other}
               end
             end)

    assert head(ctx, ctx.checkout) == before
    assert File.exists?(Path.join(ctx.checkout, ".git"))
  end

  # F-553: an origin over http behind basic auth, as an https remote is. The clone and the pull
  # reach it through the project's environment and its credential helper; with no credential
  # each fails at once with git's reason, never a wait on a terminal prompt.
  test "an http origin is cloned and pulled with the project's environment", ctx do
    server = start_supervised!(HttpRemote.child_spec(Path.join(ctx.origin, ".git")))
    url = HttpRemote.url(server)
    home = Path.join(ctx.dir, "http_home")
    web = %{ctx.project | origin: url, env: HttpRemote.env(home, url, HttpRemote.credential())}
    web = Map.put(web, :dir, "web_http")
    opts = Keyword.merge(ctx.mains_opts, projects: %{"web" => web}, mains: %{})
    mains = mains(%{ctx | mains_opts: opts})

    assert {:ok, %{path: path}} = await(fn -> ready(mains, "web") end, scaled(15_000))
    assert head(ctx, path) == head(ctx, ctx.origin)

    commit!(ctx, ctx.origin, "one")
    HttpRemote.info!(Path.join(ctx.origin, ".git"))
    assert :ok = Mains.landed(mains, "web")
    assert {:ok, _} = await(fn -> same_head(ctx, path, ctx.origin) end, scaled(15_000))
    GenServer.stop(mains)

    # No credential: the pull at the start fails, and a new project's clone fails.
    commit!(ctx, ctx.origin, "two")
    HttpRemote.info!(Path.join(ctx.origin, ".git"))
    bare = %{web | env: HttpRemote.env(Path.join(ctx.dir, "bare_home"), url, "")}
    fresh = Map.put(bare, :dir, "fresh_http")
    opts = Keyword.put(opts, :projects, %{"web" => bare, "fresh" => fresh})
    mains = mains(%{ctx | mains_opts: opts})

    # A failed pull reads `failed`; a failed clone leaves the checkout `absent`, with its reason.
    for {project, state, step} <- [{"web", "failed", "pull"}, {"fresh", "absent", "clone"}] do
      assert {:ok, %{reason: reason}} =
               await(fn -> reason(mains, project, state) end, scaled(15_000))

      assert reason =~ step
      assert reason =~ "could not read Username for 'http://127.0.0.1:"
      assert reason =~ "terminal prompts disabled"
    end

    refute head(ctx, path) == head(ctx, ctx.origin)
  end

  defp same_head(ctx, path, origin),
    do: if(head(ctx, path) == head(ctx, origin), do: {:ok, path}, else: :behind)

  defp reason(mains, project, state) do
    case Mains.checkout(mains, project) do
      {:ok, %{state: ^state, reason: reason} = row} when is_binary(reason) -> {:ok, row}
      other -> {:not_yet, other}
    end
  end

  defp ready(mains, project) do
    case Mains.checkout(mains, project) do
      {:ok, %{state: "ready"} = row} -> {:ok, row}
      other -> {:not_ready, other}
    end
  end

  defp exists({:ok, path}), do: if(File.exists?(path), do: {:ok, path}, else: {:missing, path})

  defp write!(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp delegate(ctx, name, parent) do
    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    claude = ctx.mains_opts[:launch][:claude]
    launch = [role: :parent, kind: :delegate, parent: parent, cwd: ctx.dir, claude: claude]

    Sessions.start(
      ctx.sessions,
      name,
      account,
      launch ++ Keyword.delete(ctx.mains_opts[:launch], :claude)
    )
  end

  defp status(ctx, name, want) do
    case Agents.get(ctx.agents, name) do
      %{status: ^want} = row -> {:ok, row}
      row -> row
    end
  end

  # F-469: another connection holds the file's write lock past `Store.busy_bound/0`. Mains'
  # reads every 100 ms meet it; Mains lives on, and the
  # read after the hold writes its reading as usual.
  describe "a busy store (F-469)" do
    test "a read under a held store skips, Mains lives, and the next read writes", ctx do
      mains = mains(ctx)
      assert {:ok, %{read_at: before}} = level(ctx, mains)
      ref = Process.monitor(mains)
      # The file is written by this test's Mains, Mailbox and Scheduler, and `hold/1` tries
      # once; under load one try can meet their transaction, so it tries until it takes it.
      assert {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(ctx.mailbox_db) end)

      CodingAgentFramework.TestLog.capture_log(fn ->
        send(mains, :read)

        # The read's write comes with its task's answer, after the `:read` itself.
        assert {:ok, _} =
                 await(
                   fn ->
                     case :sys.get_state(mains, scaled(10_000)) do
                       %{busy: %{streak: streak}} when streak >= 1 -> {:ok, streak}
                       other -> {:not_yet, Map.get(other, :busy)}
                     end
                   end,
                   scaled(20_000)
                 )
      end)

      :ok = CodingAgentFramework.Store.let_go(held)
      refute_received {:DOWN, ^ref, _, _, _}

      assert {:ok, _} =
               await(fn ->
                 case Mains.checkout(mains, "app") do
                   {:ok, %{read_at: at}} when at > before -> {:ok, at}
                   other -> {:not_yet, other}
                 end
               end)

      assert %{busy: %{streak: 0}} = state_of(mains)
    end

    # F-936 (`Checkout.tla`'s Busy, Ask and Declare): the hold covers the declare of the start.
    # Mains stays up, answers each call unknown, and declares once the store is free.
    test "a start whose declare meets a held store stays up, and declares after it", ctx do
      # Its table is made first, so the open in Mains' init takes no write lock (F-810).
      {:ok, table} = Mains.Table.open(ctx.mailbox_db)
      opts = Keyword.merge(ctx.mains_opts, interval: 600_000, again_after: 50)
      assert {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(ctx.mailbox_db) end)

      {mains, log} =
        CodingAgentFramework.TestLog.with_log(
          [format: "$metadata$message\n", metadata: [:pid]],
          fn ->
            mains = mains(%{ctx | mains_opts: opts})
            ref = Process.monitor(mains)
            wait = [timeout: scaled(20_000)]

            # The declared main has no row yet: unknown, never `:no_session`.
            assert {:unknown, :store_busy} = Mains.fix_state(mains, "app-main", wait)

            assert {:unknown, :store_busy} =
                     Mains.start_main(mains, "app", "app-main", "Go.", wait)

            assert Agents.get(ctx.agents, "app-main") == nil

            # A second timer comes only after a second try met the held store.
            :erlang.trace(mains, true, [:receive])

            for _ <- 1..2,
                do: assert_receive({:trace, ^mains, :receive, :declare}, scaled(20_000))

            :erlang.trace(mains, false, [:receive])

            :ok = CodingAgentFramework.Store.let_go(held)

            assert {:ok, %{status: "declared"}} =
                     await(fn -> Mains.fix_state(mains, "app-main", wait) end, scaled(20_000))

            refute_received {:DOWN, ^ref, _, _, _}
            mains
          end
        )

      # What the start owes after the declare is done too, with no `:read`: its clone.
      assert {:ok, _} = level(ctx, mains)
      said = log |> String.split("\n") |> Enum.filter(&(&1 =~ "pid=#{pid_text(mains)} "))
      assert [line] = Enum.filter(said, &(&1 =~ "rows are not written"))
      assert line =~ ":store_busy"
      assert Mains.Table.get(table, "test", "app")
    end

    # A later try asks only for what is owed, an import before the declare; a refusal then ends
    # the start by its name.
    test "an owed import is tried again alone, and a refused declare ends the start", ctx do
      file = Path.join(ctx.dir, "imports/work/s-epic.json")
      entry = %{session_id: "s-epic", account: "work", project: "app", name: "app-epic"}
      write!(file, JSON.encode!(entry))

      answers = [
        {:unknown, :store_busy},
        {:ok, %{}},
        {:unknown, {:timeout, 5_000}},
        {:refused, {:not_main, "delegate"}}
      ]

      sessions = start_supervised!({CodingAgentFramework.MainsTest.Answers, {self(), answers}})
      opts = Keyword.merge(ctx.mains_opts, sessions: sessions, again_after: 50)

      CodingAgentFramework.TestLog.capture_log(fn ->
        ref = Process.monitor(mains(%{ctx | mains_opts: opts}))
        assert_receive {:DOWN, ^ref, _, _, {:not_main, "delegate"}}, scaled(10_000)
      end)

      asked = for _ <- 1..4, do: assert_received({:asked, _, _})

      assert asked ==
               for(
                 {kind, name} <- [import_main: "app-epic", declare: "app-main"],
                 _ <- 1..2,
                 do: {:asked, kind, name}
               )

      refute_received {:asked, _, _}
    end

    # F-945 (`MainAnswers.tla`'s Busy and Answered): the answer waits for the store, and the
    # caller for the answer. `store_busy` leaves nothing of the start, its lease neither.
    test "a call's answer that meets a held store is written after it, then given", ctx do
      answers = List.flatten([{:ok, %{}} | List.duplicate([{:ok, %{}}, :wait], 2)])
      {mains, sessions} = played(ctx, answers, ctx.scheduler)
      ref = Process.monitor(mains)

      for {name, given, status} <- [
            {"app-one", {:unknown, :store_busy}, "refused"},
            {"app-two", {:ok, %{session_id: "s-two"}}, "running"}
          ] do
        caller = Task.async(fn -> Mains.start_main(mains, "app", name, nil) end)
        assert_receive {:asked, {:start, ^name, _, _, _, _}, _}, scaled(20_000)

        under_hold(ctx, mains, fn ->
          send(sessions, {:answer, given})
          skipped(mains)
          assert Task.yield(caller, 0) == nil
          assert [%{name: ^name}] = Starts.starting_rows(ctx.starts, "test")
        end)

        answer = Task.await(caller, scaled(20_000))
        assert elem(answer, 0) == elem(given, 0)
        assert [%{name: ^name} = row] = Starts.with_status(ctx.starts, "test", status)

        if status == "refused" do
          assert row.reason == "store_busy"
          assert {:ok, :none} = await(fn -> held(ctx) end)
        end
      end

      refute_received {:DOWN, ^ref, _, _, _}
    end

    # `MainAnswers.tla`'s Grant after a Busy, and Refusal and Drop: the Scheduler's end, read
    # while a grant waits for the store, takes the start, and the grant put back starts nothing.
    test "a grant that meets a held store starts after it, but not once the Scheduler ended",
         ctx do
      queued = for id <- ~w(q1 q2), do: {:queued, %{id: id}}
      scheduler = start_supervised!({CodingAgentFramework.MainsTest.Answers, {self(), queued}})
      ran = {:ok, %{session_id: "s-one"}}
      {mains, _} = played(ctx, [{:ok, %{}}, {:ok, %{}}, ran, {:ok, %{}}], scheduler)

      first = Task.async(fn -> Mains.start_main(mains, "app", "app-one", nil) end)
      assert_receive {:asked, :request, _}, scaled(20_000)

      under_hold(ctx, mains, fn ->
        send(mains, {:lease, "q1", {:ok, %{}}})
        skipped(mains)
        refute_received {:asked, {:start, _, _, _, _, _}, _}
      end)

      assert {:ok, %{session_id: "s-one"}} = Task.await(first, scaled(20_000))
      assert_received {:asked, {:start, "app-one", _, _, _, _}, _}

      second = Task.async(fn -> Mains.start_main(mains, "app", "app-two", nil) end)
      assert_receive {:asked, :request, _}, scaled(20_000)

      under_hold(ctx, mains, fn ->
        send(mains, {:lease, "q2", {:ok, %{}}})
        skipped(mains)
        GenServer.stop(scheduler)

        assert {:ok, _} =
                 await(fn ->
                   case :sys.get_state(mains, scaled(10_000)) do
                     %{waiting: none} when none == %{} -> {:ok, :taken}
                     s -> s.waiting
                   end
                 end)
      end)

      assert {:refused, {:lease, :scheduler_ended}} = Task.await(second, scaled(20_000))
      assert [%{name: "app-two"}] = Starts.with_status(ctx.starts, "test", "refused")
      refute_received {:asked, {:start, _, _, _, _, _}, _}
    end
  end

  # Mains with its checkout made, `Sessions` played by `answers` and no read by its interval.
  defp played(ctx, answers, scheduler) do
    played = {CodingAgentFramework.MainsTest.Answers, {self(), answers}}
    sessions = start_supervised!(Supervisor.child_spec(played, id: :played))
    opts = [sessions: sessions, scheduler: scheduler, interval: 600_000, again_after: 50]
    mains = mains(%{ctx | mains_opts: Keyword.merge(ctx.mains_opts, opts)})
    assert {:ok, _} = level(ctx, mains)
    {mains, sessions}
  end

  # Once Mains owes no write, the store is held for `work`.
  defp under_hold(ctx, mains, work) do
    _ = state_of(mains)
    assert {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(ctx.mailbox_db) end)
    CodingAgentFramework.TestLog.capture_log(work)
    :ok = CodingAgentFramework.Store.let_go(held)
  end

  # A write of Mains met the held store.
  defp skipped(mains) do
    assert {:ok, _} =
             await(
               fn ->
                 case :sys.get_state(mains, scaled(10_000)) do
                   %{busy: %{streak: streak}} when streak >= 1 -> {:ok, streak}
                   other -> Map.get(other, :busy)
                 end
               end,
               scaled(20_000)
             )
  end

  defp pid_text(pid), do: pid |> :erlang.pid_to_list() |> to_string()

  # The cues the app's `Cues` would hand on: `Mains` settles its starts by the agent rows.
  defp settled(ctx, mains) do
    Mains.cue(mains, %{topic: "sessions:test", ids: []})

    case Starts.starting_rows(ctx.starts, "test") do
      [] -> {:ok, :settled}
      rows -> rows
    end
  end

  # No lease held: each start's went once its work ended.
  defp held(ctx) do
    case leases(ctx, &is_nil(&1.released_at)) do
      :none -> {:ok, :none}
      {:ok, found} -> {:held, found}
    end
  end

  defp lstart(pid) do
    {out, 0} =
      System.cmd(program!(:ps), ["-o", "lstart=", "-p", "#{pid}"],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    String.trim(out)
  end

  # The Scheduler reads its holders again on a cue, as on the app's.
  defp leases(ctx, keep) do
    Scheduler.cue(ctx.scheduler, %{topic: "sessions:test"})

    case Enum.filter(Scheduler.leases(ctx.scheduler), keep) do
      [] -> :none
      found -> {:ok, found}
    end
  end

  defp level(ctx, mains) do
    await(
      fn ->
        case Mains.checkout(mains, "app") do
          {:ok, %{state: "ready"} = row} ->
            if head(ctx, ctx.checkout) == head(ctx, ctx.origin), do: {:ok, row}, else: :behind

          other ->
            {:not_ready, other}
        end
      end,
      scaled(15_000)
    )
  end

  defp state(mains, want, also \\ []) do
    with {:ok, %{state: ^want} = row} = ok <- Mains.checkout(mains, "app"),
         true <- Enum.all?(also, fn {k, v} -> row[k] == v end) do
      ok
    else
      other -> {:not_yet, other}
    end
  end

  # A pass of Mains' waiting rows, as a cue runs one; the call after the cast answers once it ran.
  defp passed(mains) do
    Mains.cue(mains, %{topic: "sessions:test", ids: []})
    state_of(mains)
  end

  # The account's record of a usage limit `s` seconds from the test's clock, read by `Usage`:
  # its reset in ms.
  defp limit(ctx, s) do
    resets = div(Agent.get(ctx.clock, & &1), 1000) + s
    limit = %{"status" => "rejected", "resetsAt" => resets, "rateLimitType" => "five_hour"}
    fact = %{at: System.os_time(:millisecond), evidence: %{"source" => "test"}, limit: limit}
    {:ok, _} = Usage.take(ctx.mains_opts[:usage], "work", fact)
    resets * 1000
  end

  defp running(ctx, name) do
    {:ok, _} = Registry.read(ctx.registry)
    Sessions.cue(ctx.sessions, %{topic: "registry:test:work", ids: []})

    case Agents.get(ctx.agents, name) do
      %{status: "running"} = row -> {:ok, row}
      row -> row.status
    end
  end

  defp start_row(ctx, id, want) do
    case Starts.get(ctx.starts, id) do
      %{status: ^want} = row -> {:ok, row}
      row -> row
    end
  end

  defp start_queued(sessions, name) do
    {:messages, messages} = Process.info(sessions, :messages)

    if Enum.any?(messages, &match?({:"$gen_call", _, {{:start, ^name, _, _, _, _}, _}}, &1)),
      do: {:ok, :queued}
  end

  defp nonempty([]), do: :none
  defp nonempty(list), do: {:ok, list}

  defp head(ctx, repo), do: git!(ctx, ["-C", repo, "rev-parse", "refs/heads/main"])

  defp commit!(ctx, repo, message) do
    as = ["-c", "user.name=t", "-c", "user.email=t@t"]
    git!(ctx, ["-C", repo | as] ++ ["commit", "-qm", message, "--allow-empty"])
  end

  defp git!(ctx, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end

  # The trace messages `pid` gave, once the runtime has delivered them all.
  defp traced(pid) do
    :erlang.trace(pid, false, [:call])
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
    traces([])
  end

  defp traces(seen) do
    receive do
      {:trace, _pid, _kind, _what} = t -> traces(seen ++ [t])
      {:trace, _pid, _kind, _what, _value} = t -> traces(seen ++ [t])
    after
      0 -> seen
    end
  end

  # F-860 (`CueMerge.tla`): the cues queued before a settle are that one settle, and it reads
  # the starts as they are at the last cue. A call trace on the part's own process counts its
  # settles and shows what its read of the waiting starts answered; no interval read comes.
  test "a thousand queued cues are one settle, which reads the last cue's waiting start", ctx do
    mains = mains(%{ctx | mains_opts: Keyword.put(ctx.mains_opts, :interval, 600_000)})
    _ = state_of(mains)
    :erlang.trace_pattern({Mains, :settle, 1}, true, [:local])
    :erlang.trace_pattern({Starts, :with_status, 3}, [{:_, [], [{:return_trace}]}], [:local])
    1 = :erlang.trace(mains, true, [:call])

    :sys.suspend(mains)
    for _ <- 1..999, do: Mains.cue(mains, %{topic: "sessions:test", ids: []})
    # A start that waits past every test's end, so the settle reads it and acts on nothing.
    row = [host: "test", project: "app", name: "app-later", account: "work", status: "waiting"]
    times = [called_at: 1, deadline: 4_000_000_000_000, created_at: 1, updated_at: 1]
    CodingAgentFramework.Store.insert(ctx.starts, "main_starts", row ++ times)
    Mains.cue(mains, %{topic: "sessions:test", ids: []})
    :sys.resume(mains)
    _ = state_of(mains)

    traces = traced(mains)
    assert length(for {:trace, _, :call, {Mains, :settle, _}} <- traces, do: 1) == 1

    assert [["app-later"]] =
             for(
               {:trace, _, :return_from, {Starts, :with_status, 3}, rows} <- traces,
               do: Enum.map(rows, & &1.name)
             )
  end

  # F-860: the cue is taken, so a settle that a busy store skipped is brought again by a
  # bounded timer (`again_after:`), with no cue. The start's call was cut long ago and its agent
  # never came, so the settle writes it `refused`, and that write meets the held store.
  test "a settle a busy store skipped is settled again by a timer, with no cue", ctx do
    opts = ctx.mains_opts |> Keyword.put(:interval, 600_000) |> Keyword.put(:again_after, 50)
    mains = mains(%{ctx | mains_opts: opts})
    _ = state_of(mains)
    row = [host: "test", project: "app", name: "app-never", account: "work", status: "starting"]

    CodingAgentFramework.Store.insert(
      ctx.starts,
      "main_starts",
      row ++ [called_at: 1, deadline: 0, created_at: 1, updated_at: 1]
    )

    assert {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(ctx.mailbox_db) end)

    CodingAgentFramework.TestLog.capture_log(fn ->
      Mains.cue(mains, %{topic: "sessions:test", ids: []})

      assert {:ok, _} =
               await(
                 fn ->
                   case :sys.get_state(mains, scaled(10_000)) do
                     %{busy: %{streak: streak}} when streak >= 1 -> {:ok, streak}
                     other -> {:not_yet, Map.get(other, :busy)}
                   end
                 end,
                 scaled(20_000)
               )
    end)

    :ok = CodingAgentFramework.Store.let_go(held)

    assert {:ok, _} =
             await(fn ->
               case Starts.with_status(ctx.starts, "test", "refused") do
                 [%{name: "app-never"}] = rows -> {:ok, rows}
                 other -> {:not_yet, other}
               end
             end)
  end
end
