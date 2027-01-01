defmodule CodingAgentFramework.MoverTest.UnsureSessions do
  @moduledoc false
  # Plays `Sessions` for a call whose answer is lost: every call goes to the real `Sessions`,
  # but one that `unsure?` names answers `{:unknown, :stand_in}` and does nothing (F-580: a
  # move's begin; F-581: a resume on one account). One it names `:lost` is done first, and only
  # its answer is lost (F-687: a start that comes up after its caller's bound).
  use GenServer

  def start_link({sessions, unsure?}), do: GenServer.start_link(__MODULE__, {sessions, unsure?})

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(request, _from, {sessions, unsure?} = state) do
    case unsure?.(request) do
      true ->
        {:reply, {:unknown, :stand_in}, state}

      :lost ->
        GenServer.call(sessions, request, 60_000)
        {:reply, {:unknown, :stand_in}, state}

      false ->
        {:reply, GenServer.call(sessions, request, 60_000), state}
    end
  end
end

defmodule CodingAgentFramework.MoverTest.LateSessions do
  @moduledoc false
  # Plays a busy `Sessions` (F-687): the first call `late?` names answers `{:unknown,
  # :stand_in}` at once and waits here, as a call in `Sessions`' mailbox would, and `held` runs.
  # At the next call `late?` names, the waiting one goes to the real `Sessions` first, its
  # answer sent to `test` as `{:late_answer, answer}`, then the new one.
  use GenServer

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({sessions, late?, held, test}),
    do: {:ok, %{sessions: sessions, late?: late?, held: held, test: test, waiting: nil}}

  @impl true
  def handle_call(request, _from, s) do
    cond do
      s.waiting == :taken or not s.late?.(request) ->
        {:reply, GenServer.call(s.sessions, request, 60_000), s}

      s.waiting == nil ->
        s.held.()
        {:reply, {:unknown, :stand_in}, %{s | waiting: request}}

      true ->
        send(s.test, {:late_answer, GenServer.call(s.sessions, s.waiting, 60_000)})
        {:reply, GenServer.call(s.sessions, request, 60_000), %{s | waiting: :taken}}
    end
  end
end

defmodule CodingAgentFramework.MoverTest.StopSessions do
  @moduledoc false
  # Plays `Sessions` for a move's stop (F-827). Each move's stop is counted, sent to the test as
  # `{:stop_asked, n}`, and takes the next of the test's plans: `:pass` (the default) goes to the
  # real `Sessions`; `{:answer, a}` answers `a` and does nothing, as a stop whose first write met
  # the busy store does; `:lost` goes to the real `Sessions` and answers `{:unknown, :stand_in}`;
  # `{:taken, write}` runs `write` (the test's own write of the row) and answers `{:unknown,
  # :stand_in}`, as a stop `Sessions` took whose answer was lost;
  # `{:late, ms}` answers `{:unknown, {:timeout, 0}}` at once, as a caller whose bound passed
  # reads, then moves the clock `ms` on and hands the request to the real `Sessions`, its answer
  # sent to the test as `{:late_answer, answer}`. Every other call goes to the real `Sessions`.
  use GenServer

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({sessions, plans, clock, test}),
    do: {:ok, %{sessions: sessions, plans: plans, clock: clock, test: test, asked: 0}}

  @impl true
  def handle_call({{:stop, _, :move, _, _, _, _}, _} = request, from, s) do
    s = %{s | asked: s.asked + 1}
    send(s.test, {:stop_asked, s.asked})

    case Agent.get_and_update(s.plans, &next/1) do
      :pass ->
        {:reply, GenServer.call(s.sessions, request, 60_000), s}

      {:answer, answer} ->
        {:reply, answer, s}

      :lost ->
        GenServer.call(s.sessions, request, 60_000)
        {:reply, {:unknown, :stand_in}, s}

      {:taken, write} ->
        write.()
        {:reply, {:unknown, :stand_in}, s}

      {:late, ms} ->
        GenServer.reply(from, {:unknown, {:timeout, 0}})
        Agent.update(s.clock, &(&1 + ms))
        send(s.test, {:late_answer, GenServer.call(s.sessions, request, 60_000)})
        {:noreply, s}
    end
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.sessions, request, 60_000), s}

  defp next([plan | rest]), do: {plan, rest}
  defp next([]), do: {:pass, []}
end

defmodule CodingAgentFramework.MoverTest do
  @moduledoc """
  `Mover` against `model/tla/Move.tla`, over a real `Sessions`, `Mailbox`, `Intake` behind
  Bandit, `Registry`, `Transcripts`, `Stream` and `Acts`, real dtach and tmux in this test's own
  directory, the stand-ins for Claude Code (interactive and headless) and `WaiterStandIn` for
  Claude Code's side of a main session's waiter, two accounts, and every cue routed by `Cues`.
  Each test names the `Move.tla` property or Break it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  # A refused stop and a move that goes back are logged; the rows say the same.
  @moduletag :capture_log

  import CodingAgentFramework.TestHost
  @subject_take_bound 3_000
  @subject_launch_timeout 1_234

  alias CodingAgentFramework.{Accounts, Acts, Mailbox, MailboxGate, Mover, MoverSetup, Sessions}
  alias CodingAgentFramework.{HeadlessStandIn, Holder, Stream, Transcripts, WaiterStandIn, Watch}
  alias CodingAgentFramework.{ScopeStandIn, ScreenStandIn, Usage}
  alias CodingAgentFramework.StuckBackgrounds.Groups
  alias CodingAgentFramework.Sessions.Agents

  setup {MoverSetup, :mover}

  setup ctx do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    {:ok, mtable: mtable}
  end

  # F-982: `Mover` steps each moving row at its start.
  test "a Mover that starts on a phase a later build wrote leaves the row, and goes on", ctx do
    main(ctx)
    sql = "UPDATE agents SET move = 'f982 packing' WHERE name = 'main'"
    CodingAgentFramework.Store.query(ctx.mtable, sql, [])

    mover = MoverSetup.restart(ctx)
    state_of(mover)
    assert {:refused, {:moving, "f982 packing"}} = move(ctx, "main")
    assert mover() == mover and Process.alive?(mover)
    assert {:ok, %{move: "f982 packing"}} = row_when(ctx, "main", &is_binary(&1.move))
  end

  # NoIdleRead, OneAccountAtATime (ResumeBeforeEnd), TranscriptKept (CopyBeforeEnd),
  # LateEndNeverEndsMoved, DrainedParentMoves.
  test "a main session moves: ended once idle, copied after its exit, resumed on the other",
       ctx do
    main = main(ctx)
    # F-155: what the session keeps in its memory on one account.
    memory = Path.join(Path.dirname(main.transcript), "memory")
    File.write!(Path.join(memory, "MEMORY.md"), "- the trunk is main\n")
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "busy")
    assert {:ok, _} = file_says(ctx, "work", "busy")
    # What a turn the SIGTERM cuts writes goes into its transcript as the process ends.
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "cut #{main.transcript}")

    assert {:ok, %{act: act, from: "work", to: "spare"}} = move(ctx, "main")
    assert {:refused, {:moving, _}} = move(ctx, "main")

    # NoIdleRead: a turn runs, so the stop is refused at each reading and nothing is sent.
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == "stopping"))
    {:ok, _} = CodingAgentFramework.Registry.read(ctx.registry)
    state_of(mover())
    assert alive?(main.pid)
    assert %{account: "work", pid: pid} = row(ctx, "main")
    assert pid == main.pid

    # The turn ends: the SIGTERM, the exit, the copy, and the resume on the other account.
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, moved} = row_when(ctx, "main", &moved?(&1, "spare"))

    # OneAccountAtATime: the old process ended before the new one started, under one session.
    refute alive?(main.pid)
    assert moved.session_id == main.sid and moved.pid != main.pid

    # TranscriptKept: the copy is the old transcript as its exit left it, the cut turn's line
    # in it, with what Claude Code keeps beside it.
    spare = paths(ctx, "spare", main.sid)
    assert File.read!(spare.transcript) == File.read!(main.transcript)
    assert File.read!(spare.transcript) =~ ~s({"type":"cut"}\n)

    assert File.read!(Path.join([Path.rootname(spare.transcript), "subagents", "a.jsonl"])) ==
             "{}\n"

    # F-155: the memory is the checkout's one, in the home, on the other account too.
    moved_memory = Path.join(Path.dirname(spare.transcript), "memory")
    assert File.read!(Path.join(moved_memory, "MEMORY.md")) == "- the trunk is main\n"
    assert {:ok, shared} = File.read_link(moved_memory)
    assert {:ok, ^shared} = File.read_link(memory)
    assert String.starts_with?(shared, Path.join(ctx.dir, "memory"))

    # Its name, Remote Control and its waiter, on the new account.
    {args, 0} = System.cmd(program!(:ps), ["-ww", "-o", "args=", "-p", "#{moved.pid}"])
    assert args =~ "--resume #{main.sid}" and args =~ "--remote-control main"
    assert WaiterStandIn.command(spare.settings) =~ "caf-waiter"

    assert {:ok, %{status: "settled", outcome: "verified", actor: "operator"}} =
             Acts.get(ctx.acts, act)

    # LateEndNeverEndsMoved: a settle reads the row's own process, never the one that ended.
    Sessions.cue(ctx.sessions, %{topic: "tmux:test:caf", ids: []})
    {:ok, _} = Sessions.viewer_argv(ctx.sessions, "main")
    assert %{status: "running", account: "spare", pid: pid} = row(ctx, "main")
    assert pid == moved.pid
  end

  # F-685, SelfMoves and ActOpenUntilMoveEnds (ClaimDiesWithCaller): the session moves itself
  # from inside its turn. The call answers at once with the act, the turn then ends, and the
  # move's SIGTERM ends the caller; the act stays open past that end and settles verified once
  # the session runs on the other account.
  test "a main session moves itself: its call answers in its turn, and the act outlives it",
       ctx do
    main = main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "busy")
    assert {:ok, _} = file_says(ctx, "work", "busy")

    # The call is the session's own, made while its turn runs.
    assert {:ok, %{act: act, from: "work", to: "spare"}} =
             begun(ctx, "main", Mover.move(mover(), "main", "main", to: "spare"))

    assert {:ok, %{status: "acted", actor: "main"}} = Acts.get(ctx.acts, act)
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == "stopping"))
    assert alive?(main.pid)

    # Its turn ends after the answer; the move ends the caller and resumes it on the other.
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, moved} = row_when(ctx, "main", &moved?(&1, "spare"))
    refute alive?(main.pid)
    assert moved.session_id == main.sid and moved.pid != main.pid

    assert {:ok, %{status: "settled", outcome: "verified", actor: "main"}} =
             Acts.get(ctx.acts, act)

    assert {:ok, []} = open_moves(ctx)
  end

  # F-685: two main sessions move the same one. The first call's act holds the session's state:
  # a second move while it runs is refused as under way, and another act on that state as
  # claimed by the first caller. A peer's move settles as the operator's does.
  test "two main sessions move one: the second is refused, the first moves it", ctx do
    main(ctx)
    key = %{id: 1, offset: 20}
    launch = hold_launch(ctx)

    assert {:ok, %{act: act}} =
             Mover.move(mover(), "web-main", "main", to: "spare", key: key)

    assert {:refused, {:moving, _}} = Mover.move(mover(), "main", "main", to: "spare", key: key)

    assert {:refused, {:claimed, "web-main"}} =
             Acts.claim(ctx.acts, "ops-main", "main", key, :move)

    assert_receive {:launch_held, ^launch, resume}, scaled(20_000)
    assert {:refused, {:moving, "resuming"}} = Mover.move(mover(), "main", "main", to: "spare")
    send(resume, {:launch_go, launch})

    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified", actor: "web-main"}} = ended(ctx, act)
    assert {:ok, [%{id: ^act}]} = Acts.rows(ctx.acts, target: "main", act: "move")
  end

  # F-915: its resume would be refused after the stop, so nothing is begun.
  test "a move of a session on a refused model is refused, and the session runs on", ctx do
    %{pid: pid} = main(ctx)
    GenServer.stop(mover(), :shutdown)
    opts = Keyword.put(ctx.mover_opts, :refused_models, ["opus"])
    MoverSetup.restart(%{ctx | mover_opts: opts})

    assert Mover.move(mover(), "web-main", "main", to: "spare") ==
             {:refused, {:model_refused, "opus"}}

    assert %{move: nil, status: "running", pid: ^pid} = Agents.get(ctx.agents, "main")
  end

  # F-1054: the row's model is stored, so the move goes on, and its resume runs the new one.
  test "a move of a session on a replaced model resumes on the new one", ctx do
    main(ctx)
    replaced = %{"opus" => "claude-opus-5-6"}
    GenServer.stop(mover(), :shutdown)

    MoverSetup.restart(%{
      ctx
      | mover_opts: Keyword.put(ctx.mover_opts, :replaced_models, replaced)
    })

    :sys.replace_state(ctx.sessions, &%{&1 | replaced_models: replaced}, scaled(5_000))

    assert {:ok, %{act: act}} = Mover.move(mover(), "web-main", "main", to: "spare")
    assert {:ok, %{model: "claude-opus-5-6"}} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
  end

  # StopWhileSending, MarkWhileEnding, OnceAcrossMove, RowsArrive (NoResumeLaunch): a row
  # sending holds the end; no row is marked while the move is under way; each goes once, to the
  # new process, first the one made due again, as the resume's prompt, since the resumed
  # process has no waiter until a turn of it ends.
  @tag take_bound: @subject_take_bound
  test "rows to the session wait through the move and go once, to the new process", ctx do
    main = main(ctx)
    # Row one leaves `sending` at its take bound, whatever the test's pace, and the drain ends at
    # the `Mover`'s next step. So the test holds the `Mover` at the step its drain reads clear,
    # to read the session while it still drains (F-565).
    held = hold_drain(ctx, "main")
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d0", "main", "report one")

    # The old process's waiter is handed row one, and the text never reached a turn.
    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :lost)
    assert {2, _} = Task.await(turn, scaled(10_000))
    assert %{status: "sending", uuid: u1} = mrow(ctx, one)

    assert {:ok, _} = move(ctx, "main")
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d0", "main", "report two")
    assert {:ok, held_by} = await(fn -> held_by(ctx, "main") end, scaled(20_000))

    # StopWhileSending: the drain read row one sending, and nothing ended the old process until
    # it read no row sending, past the take bound that made row one due again.
    assert_receive {:drain_held, ^held, gate, seen}, scaled(20_000)
    assert [{:ok, [_ | _]} | _] = seen
    assert %{move: "draining"} = row(ctx, "main")
    assert alive?(main.pid)
    assert %{status: "queued", again: 1} = mrow(ctx, one)

    # F-798: while the drain waited, the row named the message it waited on, without its text.
    assert [%{"kind" => "sending", "ids" => [^one], "rows" => [waited]}] = held_by
    assert %{"id" => ^one, "from" => "d0"} = waited
    refute Map.has_key?(waited, "text")

    # Released, the move goes on.
    send(gate, {:drain_go, held})
    assert {:ok, moved} = row_when(ctx, "main", &moved?(&1, "spare"))

    # MarkWhileEnding: neither row was marked during the move; row one, made due again, went
    # by launch as the resume's prompt, for the new process, under its uuid; row two rode it,
    # behind it, with its own mark (F-638).
    assert %{status: "sending", via: "launch", again: 1, uuid: ^u1, at: at} = mrow(ctx, one)
    assert at == moved.pid
    assert %{status: "sending", via: "ride", at: ^one, again: 0, uuid: u2} = mrow(ctx, two)
    {args, 0} = System.cmd(program!(:ps), ["-ww", "-o", "args=", "-p", "#{moved.pid}"])
    assert args =~ "report one" and args =~ "[delivery #{u1}]"
    assert args =~ "report two" and args =~ "[delivery #{u2}]"

    # Claude Code writes the prompt as the first turn's user line, in the transcript the agent
    # row names now, which settles row one, and row two with it.
    spare = paths(ctx, "spare", main.sid)

    user = %{
      "type" => "user",
      "message" => %{
        "content" =>
          "From d0 (message): report one\n\nFrom d0 (message): report two\n\n" <>
            "[delivery #{u2}]\n\n[delivery #{u1}]"
      }
    }

    File.write!(spare.transcript, [JSON.encode!(user), "\n"], [:append])
    assert {:ok, _} = mrow_when(ctx, one, &(&1.status == "delivered"))
    assert {:ok, %{via: "ride"}} = mrow_when(ctx, two, &(&1.status == "delivered"))

    # OnceAcrossMove: one take of row one, in the new transcript; none in the old.
    refute File.read!(main.transcript) =~ "[delivery #{u1}]"
    assert lines_with(spare.transcript, "[delivery #{u1}]") == 1
  end

  # ShellIsIdle, NothingLost: the session file says `shell` while a background command runs
  # after the turn ended, and the SIGTERM waits for `idle`; then the copy takes the session's
  # `session-env` beside its transcript.
  test "the end waits for background commands, and the copy takes the session's env", ctx do
    main = main(ctx)
    env = Path.join([ctx.dirs["work"], "session-env", main.sid])
    File.mkdir_p!(env)
    File.write!(Path.join(env, "hook-1.sh"), "export A=1\n")

    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, _} = move(ctx, "main")

    # A background command runs: the stop is refused at each reading, and nothing is sent.
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == "stopping"))

    # NoDrain: while the row has a move phase, the framework's PreToolUse callback denies a new
    # background command or monitor; any other call goes to the app's callback.
    pre = Mover.pre_tool_use(ctx.agents, fn _event -> :allow end)
    bash = fn input -> %{agent: "main", tool_name: "Bash", tool_input: input} end
    assert {:deny, why} = pre.(bash.(%{"command" => "make", "run_in_background" => true}))
    assert why =~ "moving"
    assert {:deny, _} = pre.(%{agent: "main", tool_name: "Monitor", tool_input: %{}})
    assert pre.(bash.(%{"command" => "make"})) == :allow
    assert Mover.pre_tool_use(ctx.agents).(bash.(%{"command" => "make"})) == :pass
    {:ok, _} = CodingAgentFramework.Registry.read(ctx.registry)
    state_of(mover())
    assert alive?(main.pid)

    # It ends: the file says idle, and the move goes on.
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    refute alive?(main.pid)

    # Moved: background commands start again.
    background = %{"command" => "make", "run_in_background" => true}
    assert pre.(bash.(background)) == :allow

    copy = Path.join([ctx.dirs["spare"], "session-env", main.sid, "hook-1.sh"])
    assert File.read!(copy) == "export A=1\n"
  end

  # SettleOnTarget, DeliveredIsKept: the old process ends by itself with a row in flight whose
  # take it wrote; the move goes on from the copy, and the resume waits for the row to settle
  # (no launch while a row is sending), from the transcript the agent row names, so it is
  # delivered once and never carried again as the resume's prompt.
  @tag take_bound: scaled(60_000)
  test "a row in flight when the old process ends by itself settles before the resume", ctx do
    main = main(ctx)
    # `Mailbox` settles the row at any cue it is routed, the `Registry`'s every 100 ms among
    # them, and the resume launches at its next step. So the test holds the `Mover` in its own
    # launch hook, which `resuming` calls before `Mailbox.launch/4`, to read the rows in a known
    # order whatever the host's load (F-560).
    held = hold_launch(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d0", "main", "report one")
    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :lost)
    assert {2, text} = Task.await(turn, scaled(10_000))
    assert %{status: "sending"} = mrow(ctx, one)
    assert {:ok, _} = move(ctx, "main")

    # Claude Code takes the text a moment after the waiter's exit, then the process dies.
    WaiterStandIn.take(main.transcript, main.sid, String.trim_trailing(text), :idle)
    assert {:ok, %{status: 0}} = kill(main.pid, "-KILL")

    # Copied, and the resume asks for its launch: the session is still stopped on its own
    # account, and the row is sending, or delivered if a routed cue settled it already.
    assert_receive {:launch_held, ^held, step}, scaled(20_000)
    assert %{move: "resuming", account: "work", status: "stopped"} = row(ctx, "main")
    assert %{status: status, via: "waiter"} = mrow(ctx, one)
    assert status in ["sending", "delivered"]

    assert {:ok, %{again: 0}} =
             mrow_when(ctx, one, &(&1.status == "delivered"), "transcripts:test:work")

    # Released after the settle, as a loaded host orders it: the resume launches with no prompt.
    MoverSetup.set_launch(ctx, &MoverSetup.launch(ctx.dir, &1))
    send(step, {:launch_go, held})
    assert {:ok, moved} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert %{status: "delivered", again: 0} = mrow(ctx, one)
    {args, 0} = System.cmd(program!(:ps), ["-ww", "-o", "args=", "-p", "#{moved.pid}"])
    refute args =~ "report one"
  end

  # How a move refused or cut settles: on one account, never two; never none unless both
  # accounts refuse the resume, which the fault ledger shows.
  test "a move given up, or refused on the other account, leaves the session on its own", ctx do
    main = main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "busy")
    assert {:ok, _} = file_says(ctx, "work", "busy")
    assert {:ok, %{act: act}} = move(ctx, "main")
    # Once the stop answered: a clock moved under its call makes it late, `caller_gone`.
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == "stopping" and blockers(&1) != []))

    # Past the move's deadline while a turn still runs: given up before any SIGTERM.
    Agent.update(ctx.clock, &(&1 + 120_000))
    Mover.cue(mover(), %{topic: "registry:test:work", ids: []})
    assert {:ok, row} = row_when(ctx, "main", &(&1.move == nil))
    assert %{status: "running", account: "work"} = row
    assert row.pid == main.pid and alive?(main.pid)
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    # F-798: the reason names what the stop waited on, as data.
    assert ["timeout", "stopping", [%{"kind" => "turn", "status" => "busy"}]] = JSON.decode!(why)

    # The other account refuses the resume: the act failed, and it resumes on its own account.
    MoverSetup.set_launch(ctx, fn row ->
      if row.move_to == "spare", do: {:refused, :no_room}, else: MoverSetup.launch(ctx.dir, row)
    end)

    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = file_says(ctx, "work", "idle")
    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, back} = row_when(ctx, "main", &(moved?(&1, "work") and &1.pid != main.pid))
    assert back.session_id == main.sid
    refute alive?(main.pid)
    # F-581: the act names the account that refused it.
    assert {:ok, %{outcome: "failed", reason: why, answer: "spare"}} = Acts.get(ctx.acts, act)
    assert why =~ "no_room"

    # Both refuse: no process of it runs, its row says so, and the fault ledger shows it. A main
    # session's word is that row: `Mailbox` delivers nothing to the operator.
    MoverSetup.set_launch(ctx, fn _row -> {:refused, :no_room} end)
    assert {:ok, %{act: _}} = move(ctx, "main")
    assert {:ok, %{status: "stopped"}} = row_when(ctx, "main", &(&1.move == nil))
    refute alive?(back.pid)

    assert {:ok, [%{outcome: "failed", reason: why, detail: detail}]} =
             Acts.rows(ctx.acts, actor: "mover:test", act: "move")

    assert why =~ "stranded"
    assert detail == ~s({"told":"ledger"})
  end

  # F-827, Move.tla's StopUnanswered and StopAskedAgain (NoStopAgain): an idle session gives no
  # cue, so a stop whose first write met the busy store, or whose read was refused, is asked
  # again by the Mover's own timer while the row still runs. The row names each answer meanwhile.
  test "a stop answered unknown or refused while the row runs is asked again with no cue", ctx do
    main = main(ctx)
    assert {:ok, _} = file_says(ctx, "work", "idle")
    stops(ctx, [{:answer, {:unknown, :store_busy}}, {:answer, {:refused, {:unread, :no_inlet}}}])

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert_receive {:stop_asked, 1}, scaled(10_000)
    assert {:ok, held} = row_when(ctx, "main", &(&1.move == "stopping" and blockers(&1) != []))
    assert [%{"kind" => "stop", "unknown" => "store_busy"}] = blockers(held)
    assert %{status: "running"} = held
    assert alive?(main.pid)

    assert_receive {:stop_asked, 2}, scaled(15_000)

    assert {:ok, held} =
             row_when(
               ctx,
               "main",
               &(&1.move == "stopping" and match?([%{"refused" => _}], blockers(&1)))
             )

    assert [%{"kind" => "stop", "refused" => "{:unread, :no_inlet}"}] = blockers(held)

    assert_receive {:stop_asked, 3}, scaled(15_000)
    assert {:ok, moved} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert moved.session_id == main.sid
    refute alive?(main.pid)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
  end

  # F-827: a stop refused by a reading of the turn waits for the reader's cue at the turn's end,
  # the step that enables IdleRead in Move.tla, so no timer stands and the row is not written
  # every step. The registry's cue asks it again, and the move goes on.
  test "a stop refused while a turn runs keeps no timer, and the turn's end cue asks again",
       ctx do
    main = main(ctx)
    assert {:ok, _} = file_says(ctx, "work", "idle")
    stops(ctx, [{:answer, {:refused, {:not_idle, "busy"}}}])

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert_receive {:stop_asked, 1}, scaled(10_000)
    assert {:ok, held} = row_when(ctx, "main", &(&1.move == "stopping" and blockers(&1) != []))
    assert [%{"kind" => "turn", "status" => "busy"}] = blockers(held)

    assert {:ok, state} =
             await(fn ->
               state = state_of(mover())
               if state.calls == %{}, do: {:ok, state}, else: state
             end)

    assert state.asks == %{}

    Mover.cue(mover(), %{topic: "registry:test:work", ids: []})
    assert_receive {:stop_asked, 2}, scaled(10_000)
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    refute alive?(main.pid)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
  end

  # F-827, Move.tla's StopGivesUp (GivenUpRuns): a stop that stays unanswered while the row runs
  # is given up at the move's deadline. No SIGTERM went, the session runs on, and the act names
  # the answer.
  test "a stop unanswered until the move's deadline gives the move up, the session running",
       ctx do
    main = main(ctx)
    assert {:ok, _} = file_says(ctx, "work", "idle")
    stops(ctx, List.duplicate({:answer, {:unknown, :store_busy}}, 20))

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert_receive {:stop_asked, 1}, scaled(10_000)
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == "stopping" and blockers(&1) != []))

    Agent.update(ctx.clock, &(&1 + 120_000))
    assert {:ok, row} = row_when(ctx, "main", &(&1.move == nil))
    assert %{status: "running", account: "work"} = row
    assert row.pid == main.pid and alive?(main.pid)
    assert {:ok, %{outcome: "failed", reason: why}} = ended(ctx, act)

    assert ["timeout", "stopping", [%{"kind" => "stop", "unknown" => "store_busy"}]] =
             JSON.decode!(why)
  end

  # F-827, Move.tla's LateStopRead (LateStop): a stop `Sessions` reads after its caller's bound
  # passed is refused `caller_gone` and writes nothing, so the row still runs and the Mover asks
  # it again; that one ends the session.
  test "a stop Sessions reads past its caller's deadline is refused, and asked again", ctx do
    main = main(ctx)
    assert {:ok, _} = file_says(ctx, "work", "idle")
    stops(ctx, [{:late, 5_001}])

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert_receive {:late_answer, {:refused, :caller_gone}}, scaled(10_000)
    assert %{status: "running"} = row(ctx, "main")
    assert alive?(main.pid)

    assert_receive {:stop_asked, 2}, scaled(15_000)
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    refute alive?(main.pid)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
  end

  # F-827, Move.tla's OneTermPerProc (TermAgain): a stop whose answer is lost after `Sessions`
  # took it leaves the row stopping. The row decides, so the stop is never asked again, and the
  # move goes on once the process is gone.
  test "a stop whose answer is lost after Sessions took it is never asked again", ctx do
    main = main(ctx)
    assert {:ok, _} = file_says(ctx, "work", "idle")
    stops(ctx, [:lost])

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    refute alive?(main.pid)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert_received {:stop_asked, 1}
    refute_received {:stop_asked, 2}
  end

  # F-827, Move.tla's StopAskedAgain: a stop whose answer was lost leaves the row stopping, so
  # the Mover asks nothing; `Sessions` then ends that stop refused and writes the row running
  # again, with only its `sessions` cue. That step finds the row running in phase stopping and
  # leaves the timer standing, so the move ends with no reader's cue. `Sessions` refuses a busy
  # move's stop in one handler, writing stopping and then running before it answers, so the
  # test writes the two states of the row itself, as a held stop and its refusal would.
  test "a row written running again after a lost stop is asked again with no reader's cue",
       ctx do
    main = main(ctx)
    assert {:ok, _} = file_says(ctx, "work", "idle")
    {:ok, db} = Sessions.Table.open(Path.join(ctx.dir, "caf.db"))
    status = fn status -> Sessions.Table.update(db, row(ctx, "main").id, status: status) end
    stops(ctx, [{:taken, fn -> status.("stopping") end}])

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert_receive {:stop_asked, 1}, scaled(10_000)
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == "stopping" and &1.status == "stopping"))
    state_of(mover())

    status.("running")
    Mover.cue(mover(), %{topic: "sessions:test", ids: []})

    assert_receive {:stop_asked, 2}, scaled(15_000)
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    refute alive?(main.pid)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
  end

  # F-798, Move.tla's Cleared: a call of the session that waits for a delegate's report holds the
  # drain. The row names it while the move waits, the act when it is given up. The wait ends with
  # the process that serves it, so the next move goes.
  test "a drain names the call it waits on, and goes on once its caller is gone", ctx do
    main = main(ctx)
    assert {:ok, _} = file_says(ctx, "work", "idle")
    key = Stream.uuid()
    caller = spawn(fn -> Mailbox.await(ctx.mailbox, "main", key, 600_000) end)

    held = fn -> if Mailbox.awaited(ctx.mailbox, "main") == {:ok, [key]}, do: {:ok, key} end
    assert {:ok, _} = await(held, scaled(10_000))
    call = fn -> held_by(ctx, "main") end

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, [%{"kind" => "call", "keys" => [^key]}]} = await(call, scaled(20_000))
    assert %{move: "draining"} = row(ctx, "main")

    Agent.update(ctx.clock, &(&1 + 120_000))
    Mover.cue(mover(), %{topic: "registry:test:work", ids: []})
    assert {:ok, %{account: "work"}} = row_when(ctx, "main", &(&1.move == nil))
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert ["timeout", "draining", [%{"kind" => "call", "keys" => [^key]}]] = JSON.decode!(why)
    assert alive?(main.pid)

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, [%{"kind" => "call"}]} = await(call, scaled(20_000))
    Process.exit(caller, :kill)
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = Acts.get(ctx.acts, act)
  end

  # F-798: a read `Mailbox` did not answer clears nothing, and the row names it by one word.
  test "a drain whose read of the waits fails holds, and names the reason", ctx do
    main = main(ctx)
    assert {:ok, _} = file_says(ctx, "work", "idle")
    failing = start_supervised!({Agent, fn -> true end}, id: :failing)

    answer = fn
      {:awaited, "main"} ->
        if Agent.get(failing, & &1), do: {:answer, {:unknown, {:sqlite, :busy}}}, else: :pass

      _request ->
        :pass
    end

    gate = start_supervised!({MailboxGate, mailbox: ctx.mailbox, answer: answer})
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :mailbox, gate)})

    assert {:ok, _} = move(ctx, "main")
    held_by = fn -> held_by(ctx, "main") end
    assert {:ok, [%{"kind" => "call", "unread" => "sqlite"}]} = await(held_by, scaled(20_000))
    assert %{move: "draining"} = row(ctx, "main")
    assert alive?(main.pid)

    Agent.update(failing, fn _ -> false end)
    Mover.cue(mover(), %{topic: "registry:test:work", ids: []})
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
  end

  # Move.tla's restart: the phase is a row, so a new Mover goes on from it; an act cut before
  # its row began nothing, and is settled at the next start.
  # Share.tla's PickBelow (F-1058): `Limits` takes no account at 90 % of its week, so the pick
  # names one below it, though the other's reset is so near that a start would go there.
  test "a move's account is one with over 10 % of its week left, however soon another resets",
       ctx do
    {:ok, three} = Accounts.new(ctx.accounts.home, ["work", "spare", "third"])

    for {name, used, hours} <- [{"work", 91, 90}, {"spare", 92, 6}, {"third", 50, 120}] do
      {:ok, file} = Accounts.usage_file(three, name)
      File.mkdir_p!(Path.dirname(file))
      reset = System.os_time(:second) + hours * 3_600
      week = %{"seven_day" => %{"used_percentage" => used, "resets_at" => reset}}
      File.write!(file, JSON.encode!(%{"rate_limits" => week}))
    end

    db = Path.join(ctx.dir, "usage.db")
    usage = start_supervised!({Usage, accounts: three, host: "test", db: db})
    assert {:ok, _} = Usage.read(usage)
    {:ok, %{readings: readings}} = Usage.readings(usage)
    assert Usage.pick(readings, ["spare", "third"]) == {:ok, "spare"}

    GenServer.stop(mover(), :shutdown)
    opts = Keyword.merge(ctx.mover_opts, accounts: three, usage: usage, usable: fn _ -> :ok end)
    MoverSetup.restart(%{ctx | mover_opts: opts})
    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, _} = headless(ctx, "d1", account)
    assert Mover.room(mover(), "d1") == {:ok, "third"}
  end

  # F-1074: an account kept for the mains is no pick for a delegate, and one for a main. A person
  # may name it. The healer's act names a pick made earlier, so that one is read again.
  test "a delegate's move picks no account kept for the mains, and a person may name one", ctx do
    GenServer.stop(mover(), :shutdown)
    kept = start_supervised!({Agent, fn -> {:ok, ["spare"]} end}, id: :kept)
    usage = {Usage, accounts: ctx.accounts, host: "test", db: Path.join(ctx.dir, "usage.db")}
    usage = start_supervised!(usage)
    assert {:ok, _} = Usage.read(usage)
    opts = [usage: usage, kept: fn -> Agent.get(kept, & &1) end]
    MoverSetup.restart(%{ctx | mover_opts: Keyword.merge(ctx.mover_opts, opts)})
    main(ctx)
    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, %{session_id: sid}} = headless(ctx, "d1", account)
    write_transcript(ctx, "work", sid)
    assert {:ok, _} = stream_when(ctx, sid, & &1.idle)

    assert Mover.room(mover(), "d1") == {:refused, {:kept_for_mains, nil}}
    assert Mover.room(mover(), "main") == {:ok, "spare"}

    {:ok, %{act: act}} = Mover.move(mover(), "operator", "d1")
    assert failed(ctx, act) == ~s(["kept_for_mains",null])

    detail = %{from: "work", to: "spare"}
    {:ok, healed} = Acts.claim(ctx.acts, "healer", "d1", "f-1074", "move", detail: detail)
    assert {:ok, _} = Mover.move(mover(), "healer", "d1", to: "spare", act: healed)
    assert failed(ctx, healed) == ~s(["kept_for_mains",null])

    Agent.update(kept, fn _ -> {:unknown, :down} end)
    assert Mover.room(mover(), "d1") == {:unknown, {:usable, :down}}
    assert %{account: "work", move: nil} = row(ctx, "d1")

    {:ok, %{act: _}} = begun(ctx, "d1", Mover.move(mover(), "operator", "d1", to: "spare"))
    assert {:ok, _} = row_when(ctx, "d1", &moved?(&1, "spare"))
  end

  # NoResumeOnRefused for a move (F-210), PickOnly: the app flags the target while the move waits
  # for the delegate's turn to end, so its resume reads `usable:` again and goes back to its own
  # account; with that one flagged too, it is left down with the app's reason.
  test "a target the app flags during the drain sends the delegate back, or leaves it down",
       ctx do
    flags = start_supervised!(Supervisor.child_spec({Agent, fn -> [] end}, id: :flags))

    usable = fn a ->
      if a in Agent.get(flags, & &1),
        do: {:refused, {:app, "flagged #{a}"}},
        else: Accounts.ready(ctx.accounts, a)
    end

    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :usable, usable)})

    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, %{pid: pid, session_id: sid}} = headless(ctx, "d1", account)
    write_transcript(ctx, "work", sid)

    # A turn that waits for a permission's answer holds the stop.
    held = fn ->
      assert {:ok, _} = stream_when(ctx, sid, & &1.idle)
      {:ok, %{uuid: u}} = Stream.write(ctx.stream, sid, {:message, "ask first"})
      assert {:ok, _} = stream_when(ctx, sid, &(&1.requests["req-" <> u][:state] == :held))
      "req-" <> u
    end

    req = held.()
    assert {:ok, %{act: act, to: "spare"}} = move(ctx, "d1")
    assert {:ok, _} = row_when(ctx, "d1", &(&1.move == "stopping"))
    Agent.update(flags, fn _ -> ["spare"] end)
    assert {:ok, _} = Stream.write(ctx.stream, sid, {:answer, req, :allow})

    assert {:ok, back} = row_when(ctx, "d1", &(moved?(&1, "work") and &1.pid != pid))
    assert back.session_id == sid
    refute alive?(pid)
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "flagged spare"
    assert HeadlessStandIn.argv(ctx.dir, sid) |> Enum.member?("--resume")

    # Both flagged by the time of the resume: no process of it runs, and the fault ledger says
    # why.
    Agent.update(flags, fn _ -> [] end)
    req = held.()
    assert {:ok, %{to: "spare"}} = move(ctx, "d1")
    assert {:ok, _} = row_when(ctx, "d1", &(&1.move == "stopping"))
    Agent.update(flags, fn _ -> ["spare", "work"] end)
    assert {:ok, _} = Stream.write(ctx.stream, sid, {:answer, req, :allow})

    assert {:ok, %{status: "stopped", account: "work"}} = row_when(ctx, "d1", &(&1.move == nil))
    refute alive?(back.pid)

    assert {:ok, [%{outcome: "failed", reason: why}]} =
             Acts.rows(ctx.acts, actor: "mover:test", act: "move")

    assert why =~ "stranded" and why =~ "flagged work"
  end

  # F-211 (F-210's new-2): a `usable:` that cannot tell holds a move's resume only to the
  # resume's own deadline; past it the unknown is taken as a refusal, whose reason names it.
  test "a resume whose usable: stays unknown goes back at its deadline, or leaves the row down",
       ctx do
    untold = start_supervised!(Supervisor.child_spec({Agent, fn -> {[], []} end}, id: :untold))

    usable = fn a ->
      {accounts, _} = Agent.get(untold, & &1)

      if a in accounts do
        Agent.update(untold, fn {accounts, asked} -> {accounts, [a | asked]} end)
        {:unknown, {:auth_status, "cannot tell #{a}"}}
      else
        Accounts.ready(ctx.accounts, a)
      end
    end

    opts = ctx.mover_opts |> Keyword.put(:usable, usable) |> Keyword.put(:resume_wait, 1_000)
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: opts})

    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, %{pid: pid, session_id: sid}} = headless(ctx, "d1", account)
    write_transcript(ctx, "work", sid)

    # A turn that waits for a permission's answer holds the stop, so the check can turn unknown
    # after the pick and before the resume.
    held = fn ->
      assert {:ok, _} = stream_when(ctx, sid, & &1.idle)
      {:ok, %{uuid: u}} = Stream.write(ctx.stream, sid, {:message, "ask first"})
      assert {:ok, _} = stream_when(ctx, sid, &(&1.requests["req-" <> u][:state] == :held))
      "req-" <> u
    end

    req = held.()
    assert {:ok, %{act: act, to: "spare"}} = move(ctx, "d1")
    assert {:ok, _} = row_when(ctx, "d1", &(&1.move == "stopping"))
    Agent.update(untold, fn _ -> {["spare"], []} end)
    assert {:ok, _} = Stream.write(ctx.stream, sid, {:answer, req, :allow})

    # It waits, its process gone, asking again; past the deadline it goes back to `work`.
    assert {:ok, waiting} = row_when(ctx, "d1", &(&1.move == "resuming"))
    assert waiting.account == "work" and is_integer(waiting.move_deadline)

    past_deadline = fn ->
      Agent.update(ctx.clock, &(&1 + 2_000))
      Mover.cue(mover(), %{topic: "sessions"})
    end

    # Asked again on a cue before the deadline: wait for that second ask, so passing the deadline
    # cannot race it (it once came first under load, F-227).
    assert {:ok, _} =
             await(fn ->
               Mover.cue(mover(), %{topic: "sessions"})
               {_, asked} = Agent.get(untold, & &1)
               if length(asked) >= 2, do: {:ok, asked}, else: {:not_yet, asked}
             end)

    past_deadline.()
    assert {:ok, back} = row_when(ctx, "d1", &(moved?(&1, "work") and &1.pid != pid))
    assert back.session_id == sid
    refute alive?(pid)
    assert {_, asked} = Agent.get(untold, & &1)
    assert length(asked) >= 2 and Enum.all?(asked, &(&1 == "spare"))
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "unknown_past_deadline" and why =~ "cannot tell spare"

    # Neither account can be told: past the deadline, and past the way back's own (F-581), no
    # process of it runs, and the fault ledger names the unknown that ran out.
    Agent.update(untold, fn _ -> {[], []} end)
    req = held.()
    assert {:ok, %{to: "spare"}} = move(ctx, "d1")
    assert {:ok, _} = row_when(ctx, "d1", &(&1.move == "stopping"))
    Agent.update(untold, fn _ -> {["spare", "work"], []} end)
    assert {:ok, _} = Stream.write(ctx.stream, sid, {:answer, req, :allow})
    assert {:ok, _} = row_when(ctx, "d1", &(&1.move == "resuming"))
    past_deadline.()
    past_way_back(ctx, "d1")

    assert {:ok, %{status: "stopped", account: "work"}} = row_when(ctx, "d1", &(&1.move == nil))
    refute alive?(back.pid)

    assert {:ok, [%{outcome: "failed", reason: why}]} =
             Acts.rows(ctx.acts, actor: "mover:test", act: "move")

    assert why =~ "stranded" and why =~ "unknown_past_deadline" and why =~ "cannot tell work"
  end

  # F-212 (F-211's new-1; `Move.tla`'s ResumeRefused, ResumeEnds, FlagOnlyWait): the app's
  # `launch:` answering unknown holds a move's resume only to the resume's deadline, as
  # `usable:`'s unknown does; past it the move goes back, and with the own account's launch
  # unknown too the row is left down, each reason naming the app's launch.
  test "a resume whose app launch stays unknown goes back at its deadline, or leaves the row down",
       ctx do
    asked = start_supervised!(Supervisor.child_spec({Agent, fn -> [] end}, id: :asked))

    unknown_on = fn accounts ->
      MoverSetup.set_launch(ctx, fn row ->
        if row.move_to in accounts do
          Agent.update(asked, &[row.move_to | &1])
          {:unknown, {:not_started, "no tool host for #{row.move_to}"}}
        else
          MoverSetup.launch(ctx.dir, row)
        end
      end)
    end

    # The delegate's parent runs, so the notice below has someone to reach.
    main(ctx)
    d1 = moving_with(ctx, &Keyword.put(&1, :resume_wait, 1_000))
    unknown_on.(["spare"])
    assert {:ok, %{act: act, to: "spare"}} = move(ctx, "d1")
    assert {:ok, waiting} = row_when(ctx, "d1", &(&1.move == "resuming"))
    assert waiting.account == "work"
    assert {:ok, _} = some(fn -> Agent.get(asked, & &1) end)

    past_deadline(ctx)
    assert {:ok, back} = row_when(ctx, "d1", &(moved?(&1, "work") and &1.pid != d1.pid))
    assert back.session_id == d1.sid
    refute alive?(d1.pid)
    assert length(Agent.get(asked, & &1)) >= 2
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "unknown_past_deadline" and why =~ "app_launch" and why =~ "for spare"

    # F-581, `Move.tla`'s MoveEndsKnown: both accounts' launches unknown, as a loaded host's
    # `MCP.issue/2` was. Past the target's deadline the move goes back under a deadline of its
    # own, so the own account's first unknown waits; past that one, no process of it runs and
    # its parent is told.
    assert {:ok, _} = stream_when(ctx, d1.sid, & &1.idle)
    unknown_on.(["spare", "work"])
    assert {:ok, %{act: act, to: "spare"}} = move(ctx, "d1")
    assert {:ok, first} = row_when(ctx, "d1", &(&1.move == "resuming"))
    Agent.update(asked, fn _ -> [] end)
    past_deadline(ctx)

    assert {:ok, way_back} = row_when(ctx, "d1", &(&1.move_to == "work"))
    assert way_back.move_deadline > first.move_deadline and way_back.move_act == act
    assert {:ok, _} = await(fn -> if "work" in Agent.get(asked, & &1), do: {:ok, :asked} end)
    assert %{move: "resuming", move_to: "work"} = row(ctx, "d1")
    past_deadline(ctx)

    assert {:ok, %{status: "stopped", account: "work"}} = row_when(ctx, "d1", &(&1.move == nil))
    refute alive?(back.pid)

    assert {:ok, [%{outcome: "failed", reason: why, detail: detail}]} =
             Acts.rows(ctx.acts, actor: "mover:test", act: "move")

    assert why =~ "stranded" and why =~ "app_launch" and why =~ "for work"
    assert detail == ~s({"told":"main"})

    assert [notice] = Enum.filter(Mailbox.Table.rows(ctx.mtable), &(&1.to_agent == "main"))
    assert notice.kind == "notice"
    assert notice.text =~ "Delegate d1 runs on no account"
    assert notice.text =~ "from work to spare" and notice.text =~ "for spare"
    assert notice.text =~ "back on work failed" and notice.text =~ "for work"
  end

  # F-212: `Mailbox`'s unknowns at a headless resume with nothing due, each held to the resume's
  # deadline and then taken as a refusal that names it: `Mailbox.launch/4` cannot mark, the own
  # word cannot be stored, or the word was stored before and no row is due for the first line.
  # Each account answers the same, so the move goes back and is left down past the way back's
  # own deadline (F-581), the gate asked again before the first.
  for {kind, request, reply, named} <- [
        {"Mailbox.launch/4", :launch, {:unknown, {:timeout, 5_000}}, "launch\\W+timeout"},
        {"the own word", :notify, {:refused, :cannot_store}, "word\\W+cannot_store"},
        {"the first line", :notify, {:ok, :stored_before}, "no_first_line"}
      ] do
    test "a resume #{kind} cannot answer leaves the row down at its deadline, naming it",
         ctx do
      {request, reply} = {unquote(request), unquote(Macro.escape(reply))}
      named = Regex.compile!(unquote(named))

      answer = fn
        req when is_tuple(req) and tuple_size(req) > 1 and elem(req, 0) == request ->
          if elem(req, 1) == "d1", do: {:answer, reply}, else: :pass

        _req ->
          :pass
      end

      gate = start_supervised!({MailboxGate, mailbox: ctx.mailbox, answer: answer})

      d1 =
        moving_with(ctx, fn opts ->
          opts |> Keyword.put(:resume_wait, 1_000) |> Keyword.put(:mailbox, gate)
        end)

      assert {:ok, %{act: act, to: "spare"}} = move(ctx, "d1")
      assert {:ok, _} = row_when(ctx, "d1", &(&1.move == "resuming"))
      # Asked again on each cue before the deadline: wait for the asks the end counts, so passing
      # the deadline cannot race them (it came first under load, F-227 and F-228).
      assert {:ok, _} =
               await(fn ->
                 Mover.cue(mover(), %{topic: "sessions"})
                 n = length(MailboxGate.answered(gate))
                 if n >= 3, do: {:ok, n}, else: {:not_yet, n}
               end)

      past_deadline(ctx)
      past_way_back(ctx, "d1")

      assert {:ok, %{status: "stopped", account: "work"}} =
               row_when(ctx, "d1", &(&1.move == nil))

      refute alive?(d1.pid)
      assert length(MailboxGate.answered(gate)) >= 3
      assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
      assert why =~ "unknown_past_deadline" and why =~ named

      assert {:ok, [%{outcome: "failed", reason: why}]} =
               Acts.rows(ctx.acts, actor: "mover:test", act: "move")

      assert why =~ "stranded" and why =~ named
    end
  end

  # F-581 (`Move.tla`'s MoveBack): `Sessions` answers the resume on the target unknown and the
  # row reads free, so no process of it runs there. It is asked again up to the deadline, then
  # the move goes back and the session runs on its own account; the act names the target.
  test "a resume unknown and not running on the target goes back to its own account", ctx do
    main = main(ctx)
    asked = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :asked))

    unsure? = fn
      {{:start, "main", %{name: "spare"}, _launch, sid, _by}, _timeout} when is_binary(sid) ->
        Agent.update(asked, &(&1 + 1))
        true

      _request ->
        false
    end

    sessions = start_supervised!({__MODULE__.UnsureSessions, {ctx.sessions, unsure?}})
    opts = ctx.mover_opts |> Keyword.put(:sessions, sessions) |> Keyword.put(:resume_wait, 1_000)
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: opts})

    assert {:ok, %{act: act}} = move(ctx, "main")

    assert {:ok, _} =
             await(fn ->
               Mover.cue(mover(), %{topic: "sessions"})
               if Agent.get(asked, & &1) >= 2, do: {:ok, :asked}
             end)

    assert %{move: "resuming", move_to: "spare"} = waiting = row(ctx, "main")
    assert Agents.free?(waiting)
    past_deadline(ctx)

    assert {:ok, back} = row_when(ctx, "main", &(moved?(&1, "work") and &1.pid != main.pid))
    assert back.session_id == main.sid
    refute alive?(main.pid)
    assert {:ok, %{outcome: "failed", reason: why, answer: "spare"}} = Acts.get(ctx.acts, act)
    assert why =~ "unknown_past_deadline" and why =~ "resume" and why =~ "stand_in"
  end

  # F-581: the app's launch is given the `Mover`'s bound, `launch_timeout:`, 30 s by default.
  test "the app's launch is given the Mover's launch bound", ctx do
    assert state_of(mover()).launch_timeout == 30_000
    test = self()
    main(ctx)
    GenServer.stop(mover(), :shutdown)

    MoverSetup.restart(%{
      ctx
      | mover_opts: Keyword.put(ctx.mover_opts, :launch_timeout, @subject_launch_timeout)
    })

    MoverSetup.set_launch(ctx, fn row, opts ->
      send(test, {:launch_opts, opts})
      MoverSetup.launch(ctx.dir, row)
    end)

    assert {:ok, _} = move(ctx, "main")
    assert_receive {:launch_opts, [timeout: @subject_launch_timeout]}, scaled(20_000)
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
  end

  # F-687 (`Move.tla`'s Slow, StrandedIsDown, StrandedResumes): on a busy host the app's launch
  # outlasts its bound on the target and again on the way back. The row is left down free, with
  # no move phase and its conversation on its own account, and a plain resume there takes it.
  test "a launch slower than its bound on both accounts leaves the row down, and a resume takes it",
       ctx do
    main(ctx)

    d1 =
      moving_with(ctx, fn opts ->
        opts |> Keyword.put(:resume_wait, 1_000) |> Keyword.put(:launch_timeout, 50)
      end)

    MoverSetup.set_launch(ctx, fn _row, [timeout: bound] ->
      receive do
        :never -> :ok
      after
        bound -> {:unknown, {:timeout, bound}}
      end
    end)

    assert {:ok, %{act: act, to: "spare"}} = move(ctx, "d1")
    assert {:ok, _} = row_when(ctx, "d1", &(&1.move == "resuming"))
    past_deadline(ctx)
    past_way_back(ctx, "d1")

    assert {:ok, down} = row_when(ctx, "d1", &(&1.move == nil))
    assert Agents.free?(down) and down.account == "work"
    refute alive?(d1.pid)
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "app_launch" and why =~ "timeout"
    assert {:ok, [%{reason: left}]} = Acts.rows(ctx.acts, actor: "mover:test", act: "move")
    assert left =~ "stranded"
    assert File.exists?(paths(ctx, "work", d1.sid).transcript)

    {:ok, work} = Accounts.ready(ctx.accounts, "work")
    first = [first: %{uuid: "b0000000-0000-4000-8000-000000000002", text: "go on"}]
    launch = MoverSetup.headless(ctx.dir) ++ first
    assert {:ok, %{pid: pid}} = Sessions.resume(ctx.sessions, "d1", work, d1.sid, launch)
    assert {:ok, %{pid: ^pid, session_id: sid}} = row_when(ctx, "d1", &moved?(&1, "work"))
    assert sid == d1.sid
  end

  # F-687 (`Move.tla`'s LateUp, NoSecondLaunch): `Sessions` answers the resume on the target
  # unknown, but it took the start and the process comes up. The row is not free, so the Mover
  # waits for it and adopts it: one start asked, and the move done.
  test "a resume answered unknown whose process comes up is adopted, not launched again", ctx do
    main = main(ctx)
    asked = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :asked))

    unsure? = fn
      {{:start, "main", %{name: "spare"}, _launch, sid, _by}, _timeout} when is_binary(sid) ->
        Agent.update(asked, &(&1 + 1))
        :lost

      _request ->
        false
    end

    sessions = start_supervised!({__MODULE__.UnsureSessions, {ctx.sessions, unsure?}})
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :sessions, sessions)})

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, moved} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert Agent.get(asked, & &1) == 1
    refute alive?(main.pid)
    assert alive?(moved.pid)
  end

  # F-829 (`Move.tla`'s StartBound, MoveEndsKnown, OneStartAtATime): the resume on the target
  # stands at its trust dialog and never comes up. At the resume's deadline the move ends: its
  # act fails, naming the row's status, its account and its dialog, nothing else is started,
  # and the row keeps no move, so the session can be stopped and resumed again.
  @tag inlet: true
  test "a resume that stands at a dialog past its deadline ends the move, and starts nothing",
       ctx do
    main = main(ctx)
    screen = Path.join(ctx.dir, "screen")
    File.mkdir_p!(screen)
    claude = ScreenStandIn.write!(screen, "2.1.322", stand_in_idle(), dialogs: [:trust])

    MoverSetup.set_launch(ctx, fn row ->
      {:ok, launch} = MoverSetup.launch(ctx.dir, row)
      {:ok, Keyword.put(launch, :claude, claude)}
    end)

    assert {:ok, %{act: act, to: "spare"}} = move(ctx, "main")
    assert {:ok, _} = row_when(ctx, "main", &(&1.status == "dialog" and &1.account == "spare"))

    # Past the start's own deadline and the resume's: the start stands, unanswered.
    Agent.update(ctx.clock, &(&1 + 3_600_000))
    Mover.cue(mover(), %{topic: "sessions"})

    assert {:ok, standing} = row_when(ctx, "main", &(&1.move == nil))
    assert %{status: "dialog", account: "spare"} = standing
    assert {:ok, %{outcome: "failed", reason: why, answer: "spare"}} = ended(ctx, act)
    assert why =~ "standing" and why =~ "dialog" and why =~ "spare"
    assert why =~ "dialog:main:"
    assert {:ok, [%{id: ^act}]} = Acts.rows(ctx.acts, target: "main", act: "move")
    refute alive?(main.pid)

    # Its move cleared, the session is the operator's again: stopped, then resumed at home.
    assert {:ok, _} = Sessions.stop(ctx.sessions, "main", press: @press)
    {:ok, work} = Accounts.ready(ctx.accounts, "work")

    assert {:ok, _} =
             Sessions.resume(
               ctx.sessions,
               "main",
               work,
               main.sid,
               MoverSetup.interactive(ctx.dir)
             )

    assert {:ok, %{session_id: sid}} = row_when(ctx, "main", &moved?(&1, "work"))
    assert sid == main.sid
  end

  # F-687 (`Move.tla`'s NoCallerDeadline): `Sessions` answers the resume unknown while the call
  # still waits in its mailbox, and takes it only as the Mover asks again. The call carries the
  # Mover's deadline, past by then, so `Sessions` starts nothing for it, and the second ask
  # moves the session. With no deadline the late call would start it, and the second ask,
  # refused, would send the move back.
  test "a resume call Sessions takes past its caller deadline starts nothing", ctx do
    main = main(ctx)
    late? = &match?({{:start, "main", %{name: "spare"}, _, sid, _}, _} when is_binary(sid), &1)
    held = fn -> Agent.update(ctx.clock, &(&1 + 31_000)) end
    late = start_supervised!({__MODULE__.LateSessions, {ctx.sessions, late?, held, self()}})
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :sessions, late)})

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert_receive {:late_answer, {:refused, :caller_gone}}, scaled(30_000)
    assert {:ok, moved} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    refute alive?(main.pid)
    assert alive?(moved.pid)
  end

  # F-687: moves at once on one host launch at most `launches:` at a time. The others wait their
  # turn, in order, and each moves once its turn comes.
  test "moves at once launch at most launches: at a time, the others waiting their turn", ctx do
    main(ctx)
    moving_with(ctx, &Keyword.put(&1, :launches, 1))
    {:ok, work} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, %{session_id: sid2}} = headless(ctx, "d2", work)
    write_transcript(ctx, "work", sid2)
    assert {:ok, _} = stream_when(ctx, sid2, & &1.idle)
    test = self()

    MoverSetup.set_launch(ctx, fn row ->
      send(test, {:launching, row.name, self()})

      receive do
        :go -> MoverSetup.launch(ctx.dir, row)
      after
        scaled(60_000) -> {:unknown, :held}
      end
    end)

    for name <- ~w(main d1 d2), do: assert({:ok, _} = move(ctx, name))
    assert_receive {:launching, first, hook}, scaled(30_000)

    # The other two wait their turn, and neither launches meanwhile.
    assert {:ok, 2} =
             await(fn ->
               n = length(state_of(mover()).queue)
               if n == 2, do: {:ok, n}, else: {:not_yet, n}
             end)

    refute_received {:launching, _, _}
    send(hook, :go)
    assert {:ok, _} = row_when(ctx, first, &moved?(&1, "spare"))

    for _turn <- 2..3 do
      assert_receive {:launching, name, hook}, scaled(30_000)
      refute_received {:launching, _, _}
      send(hook, :go)
      assert {:ok, _} = row_when(ctx, name, &moved?(&1, "spare"))
    end
  end

  # A headless delegate on `work`, idle, under a `Mover` restarted with `opts` changed.
  defp moving_with(ctx, opts) do
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: opts.(ctx.mover_opts)})
    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, %{pid: pid, session_id: sid}} = headless(ctx, "d1", account)
    write_transcript(ctx, "work", sid)
    assert {:ok, _} = stream_when(ctx, sid, & &1.idle)
    %{pid: pid, sid: sid}
  end

  # Once `list` answers a list that is not empty: the Mover asks in its own step.
  defp some(list), do: await(fn -> if list.() != [], do: {:ok, list.()} end)

  # The test's clock past a 1 s resume deadline, and a cue for the Mover to read it.
  defp past_deadline(ctx) do
    Agent.update(ctx.clock, &(&1 + 2_000))
    Mover.cue(mover(), %{topic: "sessions"})
  end

  # F-581: past the target's deadline the move goes back to `work` under a deadline of its own,
  # which the test's clock then passes too, once the row shows it.
  defp past_way_back(ctx, name) do
    assert {:ok, _} = row_when(ctx, name, &(&1.move == "resuming" and &1.move_to == "work"))
    past_deadline(ctx)
  end

  # F-189's new-3: a named account is read by `usable:` before the move begins, as the pick
  # reads one; one not logged in settles the move's act failed, and nothing begins. Since F-573
  # the read is the move's first step, so the answer is the act.
  test "a move to a named account usable: refuses begins nothing", ctx do
    main(ctx)
    usable = fn a -> if a == "spare", do: {:refused, {:not_logged_in, a}}, else: {:ok, a} end
    ctx = %{ctx | mover_opts: Keyword.put(ctx.mover_opts, :usable, usable)}
    MoverSetup.restart(ctx)

    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")

    assert {:ok, %{status: "settled", outcome: "failed", reason: reason}} =
             await(fn ->
               case Acts.get(ctx.acts, act) do
                 {:ok, %{status: "settled"}} = settled -> settled
                 open -> {:open, open}
               end
             end)

    assert reason =~ "not_logged_in"
    assert %{account: "work", move: nil, status: "running"} = row(ctx, "main")

    assert {:refused, {:unknown_account, "nine"}} =
             Mover.move(mover(), "operator", "main", to: "nine")
  end

  # F-932: a named account whose check could not tell moves nothing and refuses nothing. Its act
  # ran nothing, so its state is free and the same move can be claimed again.
  test "a move to a named account usable: cannot check begins nothing, and can be asked again",
       ctx do
    main(ctx)
    answer = start_supervised!({Agent, fn -> {:unknown, :store_busy} end}, id: make_ref())
    usable = fn a -> if a == "spare", do: Agent.get(answer, & &1), else: {:ok, a} end
    ctx = %{ctx | mover_opts: Keyword.put(ctx.mover_opts, :usable, usable)}
    MoverSetup.restart(ctx)

    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")

    assert {:ok, %{status: "settled", outcome: "failed", reason: reason}} =
             await(fn ->
               case Acts.get(ctx.acts, act) do
                 {:ok, %{status: "settled"}} = settled -> settled
                 open -> {:open, open}
               end
             end)

    assert reason =~ "unknown" and reason =~ "store_busy"
    assert %{account: "work", move: nil, status: "running"} = row(ctx, "main")

    Agent.update(answer, fn _ -> {:refused, {:not_logged_in, "spare"}} end)
    assert {:ok, %{act: again}} = Mover.move(mover(), "operator", "main", to: "spare")
    assert again != act
  end

  # F-831, Move.tla's PickRefused: a target account that has not trusted the agent's folder
  # fails the move before its stop, and the old process is never touched.
  test "a move to an account that has not trusted the folder begins nothing", ctx do
    main(ctx)
    %{pid: pid, cwd: cwd} = row(ctx, "main")
    File.write!(Path.join(ctx.dirs["spare"], ".claude.json"), ~s({"projects":{}}))

    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")
    assert ["trust", "spare", ["not_trusted", ^cwd]] = JSON.decode!(failed(ctx, act))
    assert %{account: "work", move: nil, status: "running", pid: ^pid} = row(ctx, "main")
  end

  # F-831: a trust that cannot be read refuses as one not given, with nothing touched.
  test "a move whose target's trust cannot be read begins nothing", ctx do
    main(ctx)
    %{pid: pid} = row(ctx, "main")
    file = Path.join(ctx.dirs["spare"], ".claude.json")
    File.rm!(file)
    File.mkdir!(file)

    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")
    assert ["trust", "spare", ["unknown", [^file, "eisdir"]]] = JSON.decode!(failed(ctx, act))
    assert %{account: "work", move: nil, status: "running", pid: ^pid} = row(ctx, "main")
  end

  # F-849, Move.tla's NoStopOnUnfit: the app's account check refuses the target at the move's
  # begin, so the act fails before the stop, and the old process is never touched.
  test "a move the app's account check refuses fails before its stop, nothing touched", ctx do
    main(ctx)
    %{pid: pid} = row(ctx, "main")
    checking(ctx, [{:refused, "lacks a feature"}])

    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")
    assert ["check", "spare", ["app", "lacks a feature"]] = JSON.decode!(failed(ctx, act))
    assert %{account: "work", move: nil, status: "running", pid: ^pid} = row(ctx, "main")

    dir = ctx.dirs["spare"]
    assert_received {:checked, %{account: "spare", config_dir: ^dir, agent: "main", act: :move}}
  end

  # F-849, Break BrokenIsYes: a check past its bound is a refusal with its own reason, never a
  # yes; the Mover answers meanwhile, since the check runs in the step's task.
  test "a check past its bound refuses the move as a timeout", ctx do
    main(ctx)
    %{pid: pid} = row(ctx, "main")
    checking(ctx, [{:sleep, 60_000}], 200)

    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")
    assert ["check", "spare", ["timeout", 200]] = JSON.decode!(failed(ctx, act))
    assert %{account: "work", move: nil, status: "running", pid: ^pid} = row(ctx, "main")
  end

  # F-849, Move.tla's StopDeclined (Break BeginOnly): the check is asked again right before the
  # stop. A no there gives the move up, and the session runs on on its own account.
  test "a check that says no right before the stop gives the move up", ctx do
    main(ctx)
    %{pid: pid} = row(ctx, "main")
    checking(ctx, [:ok, {:refused, "lost the feature"}])

    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")
    assert ["check", "spare", ["app", "lost the feature"]] = JSON.decode!(failed(ctx, act))
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == nil))
    assert %{account: "work", status: "running", pid: ^pid} = row(ctx, "main")
    assert alive?(pid)
    assert {:ok, %{detail: detail}} = Acts.get(ctx.acts, act)
    assert %{"checked" => ["spare"]} = JSON.decode!(detail)
  end

  # F-849, Break CheckAfterStop: the check is asked at the begin and before the stop, and
  # never once the stop went: not at the resume on the target.
  test "a move the check allows asks it at its begin and before its stop, never after", ctx do
    main(ctx)
    checking(ctx, [:ok])

    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert [%{account: "spare", act: :move}, %{account: "spare", act: :move}] = checks()
  end

  # Move.tla's CallerKnowsMove and MoveCallAnswered (F-573; Break StepInCall): a step the test
  # holds, the account's `usable:` check here (Logins' `claude auth status` in the app), runs
  # outside the call, so the move answers its act at once and the Mover answers other calls
  # meanwhile. Released, the move goes on and settles verified.
  test "a move answers its act while a step of it is held", ctx do
    main(ctx)
    test = self()
    ref = make_ref()
    once = start_supervised!(Supervisor.child_spec({Agent, fn -> true end}, id: :once))

    usable = fn
      "spare" = account ->
        if Agent.get_and_update(once, &{&1, false}) do
          send(test, {:usable_held, ref, self()})

          receive do
            {:usable_go, ^ref} -> :ok
          after
            scaled(60_000) -> :ok
          end
        end

        Accounts.ready(ctx.accounts, account)

      account ->
        Accounts.ready(ctx.accounts, account)
    end

    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :usable, usable)})
    mover = mover()
    call = Task.async(fn -> Mover.move(mover, "operator", "main", to: "spare") end)
    assert_receive {:usable_held, ^ref, holder}, scaled(10_000)

    # The call answers while the check is held, well within its own bound.
    assert {:ok, %{act: act, from: "work"}} = Task.await(call, scaled(2_000))
    assert {:ok, %{status: "acted"}} = Acts.get(ctx.acts, act)
    assert {:refused, {:moving, :begin}} = Mover.move(mover(), "operator", "main", to: "spare")

    send(holder, {:usable_go, ref})
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{status: "settled", outcome: "verified"}} = Acts.get(ctx.acts, act)
  end

  # F-580 (`DelegateClaim.tla`'s MoveClaim, HeldByMove and MoveEnds): a move given the agent's
  # key claims it as its act, so another act's claim of that key, a stop's, is refused with the
  # move's actor from the answer, through the drain, the stop and the copy, to the resume. The
  # act ends however the move ends: refused at its pick, unknown at its begin, and moved.
  test "a move holds the key it is given until it ends, refused, unknown or moved", ctx do
    main(ctx)
    test = self()
    mode = start_supervised!(Supervisor.child_spec({Agent, fn -> :refuse end}, id: :mode))

    usable = fn
      "spare" = account ->
        case Agent.get(mode, & &1) do
          :refuse ->
            {:refused, {:not_logged_in, account}}

          :hold ->
            send(test, {:usable_held, self()})
            assert_receive :usable_go, scaled(60_000)
            Accounts.ready(ctx.accounts, account)

          :ok ->
            Accounts.ready(ctx.accounts, account)
        end

      account ->
        Accounts.ready(ctx.accounts, account)
    end

    opts = Keyword.put(ctx.mover_opts, :usable, usable)
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: opts})

    # Refused at the pick: the act claimed the key and ends failed.
    refused = %{id: 1, offset: 10}
    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare", key: refused)
    assert {:ok, %{state: state}} = Acts.get(ctx.acts, act)
    assert state == ~s({"id":1,"offset":10})
    assert {:ok, %{outcome: "failed"}} = ended(ctx, act)
    assert {:ok, []} = open_moves(ctx)

    # Unknown at the begin: `Sessions` gives no answer to the phase's write, nothing begins. The
    # act stays open to the begin's deadline, then the sweep settles it as not begun (F-788).
    begin? = &match?({:begin_move, _name, _move}, &1)
    sessions = start_supervised!({__MODULE__.UnsureSessions, {ctx.sessions, begin?}})
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(opts, :sessions, sessions)})
    Agent.update(mode, fn _ -> :ok end)
    unsure = %{id: 1, offset: 11}
    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare", key: unsure)
    Agent.update(ctx.clock, &(&1 + 60_001))
    send(mover(), :deadline)
    assert {:ok, %{outcome: "failed", reason: "not_begun"}} = ended(ctx, act)
    assert {:ok, []} = open_moves(ctx)
    assert %{account: "work", move: nil, status: "running"} = row(ctx, "main")

    # Moved: the key is held while the pick is held, and still while the resume's launch is.
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: opts})
    Agent.update(mode, fn _ -> :hold end)
    launch = hold_launch(ctx)
    key = %{id: 1, offset: 12}
    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare", key: key)
    assert_receive {:usable_held, pick}, scaled(10_000)
    assert {:refused, {:claimed, "operator"}} = Acts.claim(ctx.acts, "sam", "main", key, :end)

    Agent.update(mode, fn _ -> :ok end)
    send(pick, :usable_go)
    assert_receive {:launch_held, ^launch, resume}, scaled(20_000)
    assert %{move: "resuming", move_act: ^act} = row(ctx, "main")
    assert {:refused, {:claimed, "operator"}} = Acts.claim(ctx.acts, "sam", "main", key, :end)
    assert {:ok, [%{id: ^act}]} = open_moves(ctx)

    send(resume, {:launch_go, launch})
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert {:ok, []} = open_moves(ctx)
  end

  # F-573: the resume's scope unit is still loaded, a process of the name's last start left in
  # it. `Holder` refuses it by name, and the Mover waits it out as it does the launch's unknown
  # (`Move.tla`'s ResumeWaitEnds), never taking it as the other account's refusal.
  @tag scope: true
  test "a resume whose scope unit is still loaded is asked again, and moves once it is gone",
       ctx do
    main(ctx)
    File.write!(MoverSetup.scope_loaded(ctx.dir), "")
    assert {:ok, %{act: act}} = move(ctx, "main")

    refused = Path.join(ctx.dir, "scope-refused")
    assert {:ok, _} = await(fn -> File.read(refused) end, scaled(20_000))
    assert %{move: "resuming", move_to: "spare"} = row(ctx, "main")

    # F-589: while it waits, the act names the unit it waits on, the one `systemd-run` refused.
    assert {:ok, %{"scope_loaded" => unit}} =
             await(fn -> waits_on(ctx, act) end, scaled(20_000))

    assert "--unit=" <> ^unit = refused |> File.read!() |> String.split("\n") |> hd()
    assert {:ok, %{status: "acted"}} = Acts.get(ctx.acts, act)

    File.rm!(MoverSetup.scope_loaded(ctx.dir))
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))

    # The wait ended: the act settled with no wait left on it.
    assert {:ok, %{status: "settled", outcome: "verified", detail: detail}} =
             Acts.get(ctx.acts, act)

    refute detail && Map.has_key?(JSON.decode!(detail), "waits_on")
  end

  # F-1016: a move waits first for the session's background work, then for what is left in its
  # scope. The settle of the scope never cuts the first wait short. A scope not empty at the
  # stop's deadline, nor at the move's, ends no move: it goes on once the scope is gone, as a
  # child of a scope from before the 10 s bound may take 90 s.
  @tag scope: true
  test "a move waits for its background work, then for the old scope, and never fails for it",
       ctx do
    main = main(ctx)
    before = ScopeStandIn.reads(ctx.dir)
    File.write!(ScopeStandIn.left(ctx.dir), "")
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == "stopping"))
    {:ok, _} = CodingAgentFramework.Registry.read(ctx.registry)
    state_of(mover())
    assert alive?(main.pid)
    assert ScopeStandIn.reads(ctx.dir) == before

    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    reads = fn -> if ScopeStandIn.reads(ctx.dir) != before, do: {:ok, :read} end
    assert {:ok, :read} = await(reads, scaled(20_000))
    refute alive?(main.pid)

    # Past the stop's deadline, then past the move's.
    Agent.update(ctx.clock, &(&1 + 6_000))
    assert {:ok, _} = row_when(ctx, "main", &(&1.reason == "left"))
    Agent.update(ctx.clock, &(&1 + 120_000))
    Mover.cue(mover(), %{topic: "sessions"})
    state_of(mover())
    # The move's own view names what holds it.
    scope? = &match?([%{"kind" => "scope"}], Agents.move(&1).waits["blockers"])
    assert {:ok, %{status: "stopping"} = row} = row_when(ctx, "main", scope?)
    assert %{move: "stopping", move_to: "spare"} = row
    assert [%{"started_at" => since}] = Agents.move(row).waits["blockers"]
    assert since == row.deadline
    assert {:ok, %{status: status}} = Acts.get(ctx.acts, act)
    assert status != "settled"

    File.rm!(ScopeStandIn.left(ctx.dir))
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))

    settled = fn ->
      with {:ok, %{status: "acted"}} = open <- Acts.get(ctx.acts, act), do: {:open, open}
    end

    assert {:ok, %{outcome: "verified"}} = await(settled, scaled(20_000))
  end

  # F-692 (`Move.tla`'s ResumeRowRefused, Stranded, MoveLeavesResumable, ClearsSession): the
  # refused hold writes the resume's row with its `session_id` empty, the id in `resume` only.
  # Each resume asked again takes that id, so none goes out as a new start, which the app's
  # launch, naming no model, was refused `{:missing, :model}` for. Its scope still loaded past
  # both deadlines, the row is left `stopped` with its session on the target, where the copy
  # is, and a resume there takes it up.
  @tag scope: true
  test "a move whose resume fails leaves the row stopped with its session, and a resume takes it",
       ctx do
    opts = Keyword.put(ctx.mover_opts, :resume_wait, 1_000)
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: opts})

    no_model = fn row ->
      {:ok, Keyword.delete(elem(MoverSetup.launch(ctx.dir, row), 1), :model)}
    end

    MoverSetup.set_launch(ctx, no_model)

    main = main(ctx)
    File.write!(MoverSetup.scope_loaded(ctx.dir), "")
    assert {:ok, %{act: act, to: "spare"}} = move(ctx, "main")

    # The refused hold's row: no session id, the id in `resume`.
    assert {:ok, refused} = row_when(ctx, "main", &(&1.status == "refused"))
    assert refused.session_id == nil and refused.resume == main.sid

    # Asked again with that id, the hold is refused again for its scope, never for a model.
    refusals = Path.join(ctx.dir, "scope-refused")

    lines = fn ->
      case File.read(refusals) do
        {:ok, text} -> length(String.split(text, "\n", trim: true))
        {:error, _} -> 0
      end
    end

    assert {:ok, _} = await(fn -> if lines.() >= 2, do: {:ok, :again} end, scaled(20_000))
    past_deadline(ctx)
    past_way_back(ctx, "main")

    assert {:ok, left} = row_when(ctx, "main", &(&1.move == nil))
    assert %{status: "stopped", account: "work", session_id: sid, reason: nil} = left
    assert sid == main.sid
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "scope_loaded" and not (why =~ "missing")

    # The operator's resume runs on the row's account with its session id.
    File.rm!(MoverSetup.scope_loaded(ctx.dir))
    {:ok, spare} = Accounts.ready(ctx.accounts, "work")
    {:ok, launch} = no_model.(left)
    assert {:ok, %{session_id: ^sid}} = Sessions.resume(ctx.sessions, "main", spare, sid, launch)
    assert %{status: "running", account: "work", model: "opus"} = row(ctx, "main")
  end

  # The act's `waits_on`, `{:ok, wait}` once its detail holds one, else nil (for `await`).
  defp waits_on(ctx, act) do
    with {:ok, %{detail: detail}} when is_binary(detail) <- Acts.get(ctx.acts, act),
         {:ok, %{"waits_on" => wait}} <- JSON.decode(detail) do
      {:ok, wait}
    else
      _ -> nil
    end
  end

  test "a restart of the Mover goes on from the phase on the row", ctx do
    main = main(ctx)
    me = self()

    MoverSetup.set_launch(ctx, fn row ->
      send(me, {:launch, self()})

      receive do
        :go -> MoverSetup.launch(ctx.dir, row)
      after
        10_000 -> {:unknown, :no_go}
      end
    end)

    assert {:ok, %{act: act}} = move(ctx, "main")
    assert_receive {:launch, old}, scaled(15_000)
    assert %{move: "resuming", status: "stopped", account: "work"} = row(ctx, "main")

    # The Mover ends, its step with it, while it asks for the launch; the next one takes the
    # row's step again.
    Process.exit(mover(), :kill)
    assert {:ok, :down} = await(fn -> if Process.alive?(old), do: :alive, else: {:ok, :down} end)
    MoverSetup.set_launch(ctx, &MoverSetup.launch(ctx.dir, &1))
    MoverSetup.restart(ctx)
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = Acts.get(ctx.acts, act)

    {:ok, cut} = Acts.claim(ctx.acts, "operator", "main", %{cut: 1}, :move)
    {:ok, :acted} = Acts.acted(ctx.acts, cut)
    GenServer.stop(mover(), :shutdown)
    state_of(MoverSetup.restart(ctx))

    assert {:ok, %{status: "settled", outcome: "failed", reason: "not_begun"}} =
             Acts.get(ctx.acts, cut)

    refute alive?(main.pid)
  end

  # A delegate: SIGTERM once Stream's fold reads its turn ended, resumed with the same session
  # id on the other account; what came for it during the move goes once, to the new process.
  test "a delegate moves by SIGTERM once its turn ended, and takes what waited, once", ctx do
    {:ok, account} = Accounts.ready(ctx.accounts, "work")

    assert {:ok, %{session_id: sid}} = headless(ctx, "d1", account)
    write_transcript(ctx, "work", sid)
    me = self()

    MoverSetup.set_launch(ctx, fn row ->
      send(me, {:launch, self()})

      receive do
        :go -> MoverSetup.launch(ctx.dir, row)
      after
        10_000 -> {:unknown, :no_go}
      end
    end)

    assert {:ok, _} = move(ctx, "d1")
    assert_receive {:launch, step}, scaled(15_000)
    {:ok, {:queued, id}} = Mailbox.notify(ctx.mailbox, "d1", "go on", mode: :next_turn)
    assert %{status: "queued", uuid: uuid} = mrow(ctx, id)
    assert HeadlessStandIn.taken(ctx.dir) == [first_taken()]

    send(step, :go)
    assert {:ok, moved} = row_when(ctx, "d1", &moved?(&1, "spare"))
    assert moved.session_id == sid
    assert "--resume" in HeadlessStandIn.argv(ctx.dir, sid)
    assert {:ok, _} = mrow_when(ctx, id, &(&1.status == "delivered"))
    assert HeadlessStandIn.taken(ctx.dir) == [first_taken(), "message #{uuid}"]
    # The start asks Claude Code's account question; the moved launch has it off (F-1066).
    assert HeadlessStandIn.no_question(ctx.dir) == [sid]
  end

  # Move.tla's OwnWord and HeadlessResumeHasLine (F-193): a headless delegate moved with nothing
  # due gets a word of the move's own, a notice from `framework` stored first, as its resume's
  # first line, so Claude Code writes its init and the resume is confirmed. Under BareHeadless
  # the stand-in, in the real release's shape, would never write one.
  test "a headless delegate moved with nothing due resumes with the move's own word", ctx do
    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, %{session_id: sid}} = headless(ctx, "d1", account)
    write_transcript(ctx, "work", sid)
    assert {:ok, _} = row_when(ctx, "d1", &Agents.running?/1)

    assert {:ok, %{act: act}} = move(ctx, "d1")
    assert {:ok, moved} = row_when(ctx, "d1", &moved?(&1, "spare"))
    assert moved.session_id == sid
    assert {:ok, %{outcome: "verified"}} = Acts.get(ctx.acts, act)

    assert [_, "message " <> word] = HeadlessStandIn.taken(ctx.dir)

    assert %{kind: "notice", from_agent: "framework", text: text} =
             Mailbox.Table.by_uuid(ctx.mtable, word)

    assert text =~ "moved between Claude accounts"
  end

  # Move.tla's LimitMove, Back and WordStored (F-191): a delegate whose process is gone at its
  # usage limit moves with no drain and no stop, the claim its caller made taken as the move's
  # own. Refused on the other account, it stays gone (NoResumeIntoLimit): never resumed on its
  # own account. Moved, its resume carries the word stored before it as its first line
  # (LimitResumeCarriesRow).
  test "a delegate gone at its limit moves with no stop, its word first; refused, it stays gone",
       ctx do
    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, %{session_id: sid}} = headless(ctx, "d1", account)
    write_transcript(ctx, "work", sid)
    reset = System.os_time(:second) + 3 * 3600
    File.write!(Path.join(ctx.dir, "limit"), "#{reset}")
    {:ok, _} = Mailbox.notify(ctx.mailbox, "d1", "work on", mode: :next_turn)
    assert {:ok, gone} = row_when(ctx, "d1", &Agents.free?/1)
    File.rm!(Path.join(ctx.dir, "limit"))
    limit = %{"until" => reset, "step" => "move", "line" => "stream:x", "goes" => 1}
    limit = Map.merge(limit, %{"session" => sid, "read_on" => "work"})
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "d1", limit, from: nil)
    word = "5e1f0c2a-7b3d-5a4e-9c1b-2d3e4f5a6b7c"
    assert {:ok, {:queued, wid}} = Mailbox.go_on(ctx.mailbox, "d1", "go on", word)

    # Refused there: the act failed, the process still gone, its row on its own account.
    MoverSetup.set_launch(ctx, fn _row -> {:refused, :no_room} end)
    {:ok, act} = Acts.claim(ctx.acts, "limits:test", "d1", %{limit: reset}, :move)

    assert {:ok, %{act: ^act}} =
             begun(ctx, "d1", Mover.move(mover(), "limits:test", "d1", to: "spare", act: act))

    assert {:ok, left} = row_when(ctx, "d1", &(&1.move == nil))
    assert %{status: "stopped", account: "work", pid: pid} = left
    assert pid == gone.pid
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "no_room"
    assert %{status: "queued"} = mrow(ctx, wid)
    assert length(HeadlessStandIn.taken(ctx.dir)) == 2
    step_taken("d1")

    # A second move, a claim of its own: its resume's first line is the word.
    MoverSetup.set_launch(ctx, &MoverSetup.launch(ctx.dir, &1))
    {:ok, act} = Acts.claim(ctx.acts, "sam", "d1", %{limit: reset, by: "sam"}, :move)

    assert {:ok, %{act: ^act}} =
             begun(ctx, "d1", Mover.move(mover(), "sam", "d1", to: "spare", act: act))

    assert {:ok, moved} = row_when(ctx, "d1", &moved?(&1, "spare"))
    assert moved.session_id == sid
    assert {:ok, %{outcome: "verified", actor: "sam"}} = Acts.get(ctx.acts, act)
    assert {:ok, _} = mrow_when(ctx, wid, &(&1.status == "delivered"))
    assert List.last(HeadlessStandIn.taken(ctx.dir)) == "message #{word}"

    # F-573 (`Limit.tla`'s Foreign): the limit read on the account it left is cleared as the
    # move ends, its counts kept.
    assert Sessions.Limit.of(row(ctx, "d1")) == %{"goes" => 1}
  end

  # A step's task writes the row's end and settles the act, then answers the Mover, which
  # takes that answer later. Until it does, a move of the agent is refused `{:moving, :begin}`.
  # The step has ended once the Mover holds no call of the agent.
  defp step_taken(name) do
    {:ok, _} =
      await(fn -> if not Map.has_key?(state_of(mover()).calls, name), do: {:ok, name} end)
  end

  # F-690 (`Move.tla`'s Move_Drain: DrainBounded, NoMoveOverBlocker). A real long-lived child
  # stands for the session's background command: a shell held as the session's process would be,
  # with a `sleep` in a process group of its own, read by the host's own `Groups.read/3`. The
  # Mover's `Mailbox` is gated, so the drain's word is read and does not wake the stand-in.
  defp drain_mover(ctx, more \\ fn _child -> [] end) do
    hold_dir = Path.join(ctx.dir, "bg")
    File.mkdir_p!(hold_dir)
    {:ok, holder} = Holder.new(programs(), hold_dir, timeout: scaled(5_000))
    {:ok, procs} = Holder.Process.new(programs(), holder)
    sleep = program!(:sleep)

    {:ok, _} =
      Holder.Process.hold(procs, "server", [program!(:sh), "-c", "set -m; #{sleep} 600 & wait"])

    {:ok, %{"server" => %{record: record}}} =
      Holder.Process.read(procs, ["server"], wait: scaled(5_000))

    on_exit(fn -> Holder.Process.signal(procs, record, "KILL", group: true) end)

    # `{:ok, []}` is a shell that has not forked yet, and any `{:ok, _}` would end the wait.
    {:ok, [child]} =
      await(fn ->
        with {:ok, groups} when length(groups) != 1 <- Groups.read(procs, record), do: nil
      end)

    on_exit(fn -> kill(child.pid, "-KILL") end)
    remedies = Watch.default_remedies()
    watch = start_supervised!({Watch, db: Path.join(ctx.dir, "watch.db"), remedies: remedies})

    gate =
      start_supervised!(
        {MailboxGate,
         mailbox: ctx.mailbox,
         answer: fn
           {:notify, _, _, "drain:" <> _, _, _, _, _, _} -> {:answer, {:ok, {:queued, 0}}}
           _ -> :pass
         end}
      )

    GenServer.stop(mover(), :shutdown)

    opts =
      Keyword.merge(ctx.mover_opts,
        mailbox: gate,
        drain: 10_000,
        watch: watch,
        groups: fn _session -> Groups.read(procs, record) end,
        commands: fn "main" -> {:ok, [command(child.pid, started_at: child.started_at)]} end
      )
      |> Keyword.merge(more.(child))

    MoverSetup.restart(%{ctx | mover_opts: opts})
    %{gate: gate, watch: watch, child: child}
  end

  # A background command's row, as `Backgrounds.running/3` answers it.
  defp command(pid, more) do
    row = %{pid: pid, task: "b1", owner: "a1", command: "sleep 600", started_at: 1, unread: nil}
    row |> Map.merge(%{looks_like: "wait"}) |> Map.merge(Map.new(more))
  end

  # The `Mover` again, with these reads of the session's groups and commands.
  defp reads(ctx, groups, commands) do
    GenServer.stop(mover(), :shutdown)
    more = [groups: fn _session -> groups end, commands: fn "main" -> commands end]
    MoverSetup.restart(%{ctx | mover_opts: Keyword.merge(ctx.mover_opts, more)})
  end

  defp blockers(row), do: Agents.move(row).waits["blockers"] || []

  # The Mover asks its stops of `StopSessions`, which takes `plans` in turn (F-827).
  defp stops(ctx, plans) do
    plans = start_supervised!(Supervisor.child_spec({Agent, fn -> plans end}, id: :stops))
    sessions = {__MODULE__.StopSessions, {ctx.sessions, plans, ctx.clock, self()}}
    sessions = start_supervised!(sessions)
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :sessions, sessions)})
  end

  # What agent `name`'s move waits on, `{:ok, blockers}` once its row names some (for `await`).
  defp held_by(ctx, name) do
    case Agents.move(row(ctx, name)) do
      %{waits: %{"blockers" => [_ | _] = blockers}} -> {:ok, blockers}
      _none -> nil
    end
  end

  defp names_child?(row, child),
    do: Enum.any?(blockers(row), &(&1["pid"] == child.pid and &1["command"] =~ "600"))

  defp tick(ctx, ms) do
    Agent.update(ctx.clock, &(&1 + ms))
    Mover.cue(mover(), %{topic: "registry:test:work", ids: []})
  end

  # As `tick/2`, but with no step of the `Mover` under way. A stop asked before the time jumps
  # past its caller's deadline is refused for that, and the act would name it and not the turn.
  defp tick_between_steps(ctx, ms) do
    {:ok, pid} =
      await(fn ->
        pid = mover()
        :ok = :sys.suspend(pid, scaled(5_000))
        calls = state_of(pid).calls
        if calls != %{}, do: :ok = :sys.resume(pid, scaled(5_000))
        if calls == %{}, do: {:ok, pid}, else: {:not_yet, Map.keys(calls)}
      end)

    tick(ctx, ms)
    :ok = :sys.resume(pid, scaled(5_000))
  end

  # DrainBounded, NoMoveOverBlocker; a long run is named, and not stale, before the bound.
  # The background command is read from `/proc` (`Groups.read/3`), which a macOS host has not.
  @tag :linux_proc
  test "the drain names its background command, escalates once past its bound, and goes on at its end",
       ctx do
    d = drain_mover(ctx)
    main = main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, %{act: act, blockers: [asked]}} = move(ctx, "main")

    # The answer has what a stop of the command takes, and whose it is (F-888).
    pid = d.child.pid
    assert %{"task" => "b1", "owner" => "a1", "pid" => ^pid} = asked
    assert %{"looks_like" => "wait"} = asked

    # Named on the row with its pid, its command and its start, before the bound: no word yet.
    assert {:ok, row} =
             row_when(ctx, "main", &(&1.move == "stopping" and names_child?(&1, d.child)))

    assert is_integer(row.move_deadline)
    assert Agents.move(row).waits["escalated"] == nil
    now = Agent.get(ctx.clock, & &1)
    assert [%{"kind" => "background", "started_at" => at}] = blockers(row)
    assert is_integer(at) and Agents.move(row).waits["bound"] > now
    assert MailboxGate.answered(d.gate) == []

    # Past the bound: one word to the agent naming it, and one `drain_blocked` symptom.
    tick(ctx, 11_000)
    assert {:ok, row} = row_when(ctx, "main", &is_integer(Agents.move(&1).waits["escalated"]))
    assert %{"told" => "agent", "recorded" => "drain_blocked"} = Agents.move(row).waits
    tick(ctx, 1_000)
    tick(ctx, 1_000)
    state_of(mover())

    assert [{:notify, "main", text, "drain:main:" <> _, :notice, "framework", _, _, :now}] =
             MailboxGate.answered(d.gate)

    assert text =~ "b1 pid #{d.child.pid}" and text =~ "sleep" and text =~ "of subagent a1"
    assert {:ok, [symptom]} = Watch.read(d.watch, kind: "drain_blocked")
    assert %{target: "main", status: "open"} = symptom

    # Past the move's deadline it still waits on the command, which no one ended: not given up.
    tick(ctx, 60_000)
    state_of(mover())
    assert %{move: "stopping"} = row(ctx, "main")
    assert alive?(d.child.pid) and alive?(main.pid)

    # The command ends, the session reads idle, and the move goes on; the symptom passes.
    assert {:ok, %{status: 0}} = kill(d.child.pid, "-KILL")
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = Acts.get(ctx.acts, act)
    assert {:ok, [%{status: "passed"}]} = Watch.read(d.watch, kind: "drain_blocked")
    assert length(MailboxGate.answered(d.gate)) == 1
  end

  # The functions `Mover.Cuts` takes. `answer` is the cut's, of the command's process.
  defp cuts(answer) do
    me = self()
    on = %{"run" => "run-7"}

    fn child ->
      parts = %{
        waiting: fn "main", ["b1"], _ms -> {:ok, %{"b1" => {:waits, on}}} end,
        hold: fn "main", %{on: ^on} -> {:ok, {:held, %{id: 7, on: on, until: 1}}} end,
        open: fn "main" -> {:ok, [%{id: 7}]} end,
        drop: fn 7, "mover" ->
          send(me, :dropped)
          {:ok, {:canceled, 7}}
        end,
        cut: fn "main", "b1", "mover:" <> _, look ->
          send(me, {:cut, look.(%{processes: [], clients: []}), self()})
          assert_receive :go_on, scaled(30_000)
          answer.(child)
        end
      }

      [cuts: parts]
    end
  end

  # `ScriptCut.tla`: past the bound a command that only waits is ended, and the move goes on.
  @tag :linux_proc
  test "a command that only waits is ended past the bound, and nobody is asked to", ctx do
    answer = fn child ->
      {:ok, %{status: 0}} = kill(child.pid, "-KILL")
      {:ok, %{stopped: true, runs: [], spared: []}}
    end

    d = drain_mover(ctx, cuts(answer))
    main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, %{act: act}} = move(ctx, "main")

    assert {:ok, _} =
             row_when(ctx, "main", &(&1.move == "stopping" and names_child?(&1, d.child)))

    refute_received {:cut, _, _}

    # While it is cut, the row and a cancel's answer say so.
    tick(ctx, 11_000)
    assert_receive {:cut, :waits, cut}, scaled(10_000)
    assert [%{"cut" => "cutting"}] = blockers(row(ctx, "main"))
    assert Mover.cancel(mover(), "operator", "main") == {:refused, {:step, :cutting}}
    send(cut, :go_on)
    assert {:ok, row} = row_when(ctx, "main", &(Agents.move(&1).waits["cuts"] != nil))
    assert %{"cuts" => %{"b1" => ["ended"]}, "blockers" => []} = Agents.move(row).waits
    assert Agents.move(row).waits["escalated"] == nil

    assert [{:notify, "main", text, key, :notice, "framework", _, _, :now}] =
             MailboxGate.answered(d.gate)

    assert text =~ "b1 (waits for run run-7)" and key =~ ~r/^drain:main:\d+:cut:b1$/
    assert {:ok, []} = Watch.read(d.watch, kind: "drain_blocked")

    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = Acts.get(ctx.acts, act)
    refute_received :dropped
  end

  @tag :linux_proc
  test "a command whose cut is refused holds the move, is named, and is not tried again", ctx do
    d = drain_mover(ctx, cuts(fn _child -> {:refused, {:works, {:not_stopped, []}}} end))
    main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, _} = move(ctx, "main")
    assert {:ok, _} = row_when(ctx, "main", &names_child?(&1, d.child))

    tick(ctx, 11_000)
    assert_receive {:cut, :waits, cut}, scaled(10_000)
    send(cut, :go_on)
    assert {:ok, row} = row_when(ctx, "main", &is_integer(Agents.move(&1).waits["escalated"]))
    assert_received :dropped
    assert Agents.move(row).waits["cuts"] == %{"b1" => ["works: not_stopped"]}
    assert [%{"task" => "b1", "cut" => "works: not_stopped"}] = blockers(row)
    assert {:ok, [_symptom]} = Watch.read(d.watch, kind: "drain_blocked")
    assert length(MailboxGate.answered(d.gate)) == 2

    # The later steps keep what became of it, and ask for no second cut.
    tick(ctx, 1_000)
    step_taken("main")
    assert [%{"cut" => "works: not_stopped"}] = blockers(row(ctx, "main"))
    refute_received {:cut, _, _}
    assert alive?(d.child.pid)
  end

  # Neither answer escalates at once, and none does so for ever: a cut of an earlier life may be
  # under way, and a look with no answer is tried once more.
  for {name, answer, tries} <- [
        {"that is being cut already", {:refused, {:stop, "cut"}}, ["stopping: cut"]},
        {"whose look had no answer", {:refused, {:works, {:look, {:unknown, :timeout}}}},
         ["unknown: look timeout", "unknown: look timeout"]}
      ] do
    @tag :linux_proc
    test "a command #{name} is named to a person after #{length(tries)} tries", ctx do
      {answer, tries} = {unquote(Macro.escape(answer)), unquote(tries)}
      d = drain_mover(ctx, cuts(fn _child -> answer end))
      main(ctx)
      assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
      assert {:ok, _} = file_says(ctx, "work", "shell")
      assert {:ok, _} = move(ctx, "main")
      assert {:ok, _} = row_when(ctx, "main", &names_child?(&1, d.child))
      tick(ctx, 11_000)

      for _try <- tries do
        assert_receive {:cut, :waits, cut}, scaled(20_000)
        assert Agents.move(row(ctx, "main")).waits["escalated"] == nil
        send(cut, :go_on)
      end

      assert {:ok, row} = row_when(ctx, "main", &is_integer(Agents.move(&1).waits["escalated"]))
      assert Agents.move(row).waits["cuts"] == %{"b1" => tries}
      assert [%{"cut" => word}] = blockers(row)
      assert word == List.last(tries)
      assert {:ok, [_symptom]} = Watch.read(d.watch, kind: "drain_blocked")
      refute_received {:cut, _, _}
    end
  end

  # Its report is taken from a turn that ends, so no wait is held for it. No function of `cuts` is
  # there to call.
  test "a delegate's command is never cut, and the move's answer says so", ctx do
    group = %{pid: 9, command: "sh -c", started_at: 1, above: [], waiter: false}

    more = [
      groups: fn _session -> {:ok, [group]} end,
      commands: fn "d1" -> {:ok, [command(9, [])]} end,
      drain: 0,
      cuts: %{}
    ]

    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.merge(ctx.mover_opts, more)})

    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    assert {:ok, %{session_id: sid}} = headless(ctx, "d1", account)
    write_transcript(ctx, "work", sid)

    # A turn that waits for a permission's answer holds the stop.
    assert {:ok, _} = stream_when(ctx, sid, & &1.idle)
    {:ok, %{uuid: u}} = Stream.write(ctx.stream, sid, {:message, "ask first"})
    assert {:ok, _} = stream_when(ctx, sid, &(&1.requests["req-" <> u][:state] == :held))

    assert {:ok, %{act: act, blockers: held}} = move(ctx, "d1")
    assert %{"task" => "b1", "cut" => "not_main"} = Enum.find(held, & &1["task"])

    assert {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-" <> u, :allow})
    assert {:ok, _} = row_when(ctx, "d1", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = Acts.get(ctx.acts, act)
  end

  # F-888's new-4: the framework's own waiter hook runs below each idle main session.
  test "a session with only the framework's waiter running drains, and it is named nowhere",
       ctx do
    waiter = %{pid: 9, command: "sh -c", started_at: 1, above: [], waiter: true}
    reads(ctx, {:ok, [waiter]}, {:ok, []})
    main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "busy")
    assert {:ok, _} = file_says(ctx, "work", "busy")
    assert {:ok, %{act: act, blockers: held}} = move(ctx, "main")
    refute Enum.any?(held, &(&1["kind"] == "background"))
    assert {:ok, [%{"kind" => "turn"}]} = await(fn -> held_by(ctx, "main") end)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified"}} = Acts.get(ctx.acts, act)
  end

  # As on macOS, which has no `/proc`: the rows alone name what may run.
  test "with its groups not read, a move's answer names each command's row and says so", ctx do
    monitor = command(nil, task: "m1", owner: nil, unread: "monitor")
    reads(ctx, {:unknown, :no_proc}, {:ok, [command(9, []), monitor]})
    main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, %{blockers: [one, two]}} = move(ctx, "main")
    assert %{"task" => "b1", "pid" => 9, "unread" => "no_proc"} = one
    assert %{"task" => "m1", "owner" => nil, "no_pid" => "monitor", "unread" => "no_proc"} = two
    assert {:ok, [^one, ^two]} = await(fn -> held_by(ctx, "main") end)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
  end

  # F-954: where no group can be read, as on macOS, only the stop's idle read knows of the command.
  # Each step reads the groups before it writes the row, so a read sees what the step before wrote.
  test "a command that only the idle read knows of stays on the row over steps that ask no stop",
       ctx do
    test = self()

    groups = fn _session ->
      row = row(ctx, "main")
      if row.move == "stopping", do: send(test, {:row_names, blockers(row)})
      {:unknown, :no_proc}
    end

    again(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :groups, groups)})
    main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, _} = move(ctx, "main")
    unnamed = [%{"kind" => "background", "unread" => "no_proc"}]
    # In turn, so that no reading from before the first stop is left for the loop.
    names_once(unnamed)

    for _ <- 1..4 do
      tick(ctx, 0)
      assert_receive {:row_names, named}, scaled(20_000)
      assert named == unnamed
    end

    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
  end

  defp names_once(blockers) do
    assert_receive {:row_names, named}, scaled(20_000)
    if named != blockers, do: names_once(blockers)
  end

  # An escalated move of `main` past its deadline, held by a command only: the session file says
  # `shell`. Each turn after it has 20 s. Answers `ctx` with the `Mover`'s options, the act and
  # the process.
  defp past_escalation(ctx, more \\ []) do
    answer = fn
      {:notify, _, _, "drain:" <> _, _, _, _, _, _} -> {:answer, {:ok, {:queued, 0}}}
      _ -> :pass
    end

    gate = start_supervised!({MailboxGate, mailbox: ctx.mailbox, answer: answer})
    own = [mailbox: gate, drain: 10_000, late_turn: 20_000, transcripts: ctx.transcripts]
    ctx = %{ctx | mover_opts: ctx.mover_opts |> Keyword.merge(own) |> Keyword.merge(more)}
    again(ctx)

    main = main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, _} = row_when(ctx, "main", &(&1.move == "stopping" and blockers(&1) != []))
    tick(ctx, 11_000)
    assert {:ok, _} = row_when(ctx, "main", &is_integer(Agents.move(&1).waits["escalated"]))
    tick(ctx, 60_000)
    assert late(row(ctx, "main")) == nil
    Map.merge(ctx, %{act: act, main: main})
  end

  # As its supervisor stops it: after `:normal` the step under way would live on, and ask its stop
  # beside the next one's.
  defp again(ctx) do
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(ctx)
  end

  defp late(row), do: Agents.move(row).waits["late"]

  # The command's end begins a turn: the row once it names the bound that turn has.
  defp turn_begins(ctx) do
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "busy")
    assert {:ok, _} = file_says(ctx, "work", "busy")
    tick(ctx, 1_000)
    assert {:ok, row} = row_when(ctx, "main", &(late(&1) != nil))
    row
  end

  # The line of a turn's last reply, which ends it.
  defp replied(ctx, uuid) do
    message = %{
      id: "m-" <> uuid,
      role: "assistant",
      stop_reason: "end_turn",
      content: [%{type: "text", text: "Done."}],
      usage: %{input_tokens: 1, output_tokens: 1}
    }

    line = %{type: "assistant", uuid: uuid, timestamp: "2026-12-26T10:00:00.000Z"}
    line = JSON.encode!(Map.put(line, :message, message))
    File.write!(ctx.main.transcript, line <> "\n", [:append])
  end

  defp given_up(ctx) do
    assert {:ok, row} = row_when(ctx, "main", &(&1.move == nil))
    assert %{status: "running", account: "work"} = row
    assert alive?(ctx.main.pid)
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, ctx.act)
    assert ["timeout", "stopping", held] = JSON.decode!(why)
    held
  end

  # F-926, Move.tla's TurnBound and DrainGivesUp: a command's end begins a turn past the deadline
  # of an escalated move. The move is not given up at once: the turn has a bound of its own on
  # the row, which a restart reads, and at that the act names the turn and how long it held.
  test "a turn past an escalated move's deadline has a bound of its own, kept over a restart",
       ctx do
    ctx = past_escalation(ctx)
    row = turn_begins(ctx)
    assert %{"turn" => "first", "since" => since, "until" => until} = late(row)
    assert until == since + 20_000
    # The row says what holds the move, and since when.
    assert [%{"kind" => "turn", "status" => "busy", "started_at" => ^since}] = blockers(row)

    again(ctx)
    tick(ctx, 10_000)
    state_of(mover())
    assert %{"since" => ^since, "until" => ^until} = late(row(ctx, "main"))

    tick_between_steps(ctx, 10_000)
    assert [%{"kind" => "turn", "status" => "busy", "held_ms" => ms}] = given_up(ctx)
    assert ms >= 20_000
  end

  # Move.tla's TurnBoundUnnamed and TurnBoundOnce: the first command's turn ends and the second
  # one's begins with no step between them. The second has a bound of its own, not what the
  # first one left. Then only a command holds the move, with no bound, and it goes on at the end.
  test "each turn after an escalated move's deadline has its own bound, and the act counts them",
       ctx do
    ctx = past_escalation(ctx)
    %{"until" => first} = late(turn_begins(ctx))
    Agent.update(ctx.clock, &(&1 + 15_000))
    replied(ctx, "r1")
    tick(ctx, 6_000)
    assert {:ok, row} = row_when(ctx, "main", &(&1.move == nil or late(&1)["turn"] == "r1"))
    assert %{"until" => second} = late(row)
    assert Agent.get(ctx.clock, & &1) > first and second > first
    assert %{"count" => 1} = Agents.move(row).waits["late_turns"]

    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    tick(ctx, 1_000)
    assert {:ok, row} = row_when(ctx, "main", &(late(&1) == nil))
    assert [%{"kind" => "background"}] = blockers(row)
    tick(ctx, 60_000)

    # Nothing holds the move now, so the agent leaves `work` at once and its file there goes: the
    # row says that it moved, and a wait for `idle` in that file could look too late (F-1017).
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
    assert {:ok, %{outcome: "verified", detail: detail}} = Acts.get(ctx.acts, ctx.act)
    assert %{"late_turns" => %{"count" => 2, "longest_ms" => longest}} = JSON.decode!(detail)
    assert longest >= 15_000
  end

  # A dialog that opens in such a turn waits on a person, and has no more than the turn's bound.
  test "a dialog in a turn past an escalated move's deadline ends at that turn's bound", ctx do
    plans = start_supervised!(Supervisor.child_spec({Agent, fn -> [] end}, id: :stops))
    sessions = {__MODULE__.StopSessions, {ctx.sessions, plans, ctx.clock, self()}}
    ctx = past_escalation(ctx, sessions: start_supervised!(sessions))
    %{"since" => since, "until" => until} = late(turn_begins(ctx))

    dialog = {:answer, {:refused, {:not_idle, "waiting"}}}
    Agent.update(plans, fn _ -> List.duplicate(dialog, 100) end)
    tick(ctx, 1_000)
    assert {:ok, row} = row_when(ctx, "main", &match?([%{"kind" => "dialog"}], blockers(&1)))
    assert %{"since" => ^since, "until" => ^until} = late(row)

    tick_between_steps(ctx, 20_000)
    assert [%{"kind" => "dialog", "held_ms" => ms}] = given_up(ctx)
    assert ms >= 20_000
  end

  # Nobody was told of this move, so its deadline ends it as before, with no bound for the turn.
  test "a turn ends a move that did not escalate at its deadline", ctx do
    ctx = %{ctx | mover_opts: Keyword.merge(ctx.mover_opts, drain: 600_000, late_turn: 20_000)}
    again(ctx)
    main = main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "busy")
    assert {:ok, _} = file_says(ctx, "work", "busy")
    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, row} = row_when(ctx, "main", &match?([%{"kind" => "turn"}], blockers(&1)))
    assert late(row) == nil
    tick(ctx, 61_000)

    held = given_up(Map.merge(ctx, %{act: act, main: main}))
    assert [%{"kind" => "turn", "status" => "busy"} = turn] = held
    refute Map.has_key?(turn, "held_ms")
  end

  # Canceled: the operator's cancel ends the move refused, and nothing is killed.
  # The background command is read from `/proc` (`Groups.read/3`), which a macOS host has not.
  @tag :linux_proc
  test "the operator cancels a move held by a background command, and it ends refused", ctx do
    d = drain_mover(ctx)
    main = main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, %{act: act}} = move(ctx, "main")
    assert {:ok, _} = row_when(ctx, "main", &names_child?(&1, d.child))
    tick(ctx, 11_000)
    assert {:ok, _} = row_when(ctx, "main", &is_integer(Agents.move(&1).waits["escalated"]))

    assert {:ok, :canceled} =
             await(fn ->
               case Mover.cancel(mover(), "operator", "main") do
                 {:refused, {:step, :running}} -> :running
                 other -> other
               end
             end)

    assert %{move: nil, status: "running", account: "work"} = row(ctx, "main")
    assert {:ok, %{outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "canceled" and why =~ "operator"
    assert alive?(d.child.pid) and alive?(main.pid)
    assert {:ok, [%{status: "passed"}]} = Watch.read(d.watch, kind: "drain_blocked")
    assert {:refused, {:not_draining, nil}} = Mover.cancel(mover(), "operator", "main")
  end

  # F-1090: on a busy host a cue waits at each step's end, so the steps follow with no gap.
  @tag :linux_proc
  test "a cancel during a step is taken as it ends, before the step a cue asked for", ctx do
    {act, step} = held_step(ctx)
    mover = mover()
    cancel = Task.async(fn -> Mover.cancel(mover, "operator", "main") end)
    cancel_asked(cancel)
    Mover.cue(mover(), %{topic: "registry:test"})
    send(step, :go_on)

    assert {:ok, :canceled} = Task.await(cancel, scaled(20_000))
    assert %{move: nil, status: "running", account: "work"} = row(ctx, "main")
    assert failed(ctx, act) =~ "canceled"
    assert state_of(mover()).calls == %{}
  end

  @tag :linux_proc
  test "a cancel whose step does not end in time is refused, and the move goes on", ctx do
    {_act, step} = held_step(ctx)
    by = System.monotonic_time(:millisecond) + 50
    request = {{:cancel, "operator", "main"}, by}
    assert {:refused, {:step, :running}} = GenServer.call(mover(), request, scaled(10_000))
    send(step, :go_on)
    # The step has ended, and the refused cancel was not taken then.
    assert {:ok, :ended} =
             await(fn -> if state_of(mover()).calls == %{}, do: {:ok, :ended} end)

    assert %{move: "stopping"} = row(ctx, "main")
  end

  # The process has ended, so a cancel would leave the session down.
  test "a cancel that waited while the stop ended the process is refused", ctx do
    main(ctx)
    test = self()

    check = fn _request ->
      if row(ctx, "main").move == "stopping" do
        send(test, {:step_held, self()})
        receive do: (:go_on -> :ok)
      end

      :ok
    end

    GenServer.stop(mover(), :shutdown)
    opts = Keyword.merge(ctx.mover_opts, account_check: check, check_bound: scaled(60_000))
    MoverSetup.restart(%{ctx | mover_opts: opts})
    assert {:ok, %{act: act}} = move(ctx, "main")
    assert_receive {:step_held, step}, scaled(10_000)
    mover = mover()
    cancel = Task.async(fn -> Mover.cancel(mover, "operator", "main") end)
    cancel_asked(cancel)
    send(step, :go_on)

    assert {:refused, {:not_draining, "stopping"}} = Task.await(cancel, scaled(20_000))
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert {:ok, _} = row_when(ctx, "main", &moved?(&1, "spare"))
  end

  # A move in `stopping`, held by a command, with its next step held open by the test: answers
  # the move's act and that step's process, which goes on at `:go_on`.
  defp held_step(ctx) do
    test = self()
    hold = start_supervised!(Supervisor.child_spec({Agent, fn -> false end}, id: :hold))

    d =
      drain_mover(ctx, fn child ->
        commands = fn "main" ->
          # One read is held: a step may read the commands more than once.
          if Agent.get_and_update(hold, &{&1, false}) do
            send(test, {:step_held, self()})
            receive do: (:go_on -> :ok)
          end

          {:ok, [command(child.pid, started_at: child.started_at)]}
        end

        [commands: commands]
      end)

    main(ctx)
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    assert {:ok, _} = file_says(ctx, "work", "shell")
    assert {:ok, %{act: act}} = move(ctx, "main")
    held? = &(&1.move == "stopping" and names_child?(&1, d.child))
    assert {:ok, _} = row_when(ctx, "main", held?)
    Agent.update(hold, fn _ -> true end)
    Mover.cue(mover(), %{topic: "registry:test"})
    assert_receive {:step_held, step}, scaled(10_000)
    {act, step}
  end

  # Once the `Mover` has the cancel, or has answered it.
  defp cancel_asked(task) do
    mover = mover()

    {:ok, _} =
      await(fn ->
        waiting = Map.get(state_of(mover), :cancels, %{})
        if waiting != %{} or not Process.alive?(task.pid), do: {:ok, :asked}
      end)
  end

  defp move(ctx, name),
    do: begun(ctx, name, Mover.move(mover(), "operator", name, to: other(ctx, name)))

  # A move answers its act at once and begins in its first step (F-573): once the row names the
  # act, or the act is settled (refused, or already done), the move has begun or ended.
  defp begun(ctx, name, {:ok, %{act: act}} = answer) do
    {:ok, _} =
      await(fn ->
        row = row(ctx, name)

        case Acts.get(ctx.acts, act) do
          {:ok, %{status: "settled"}} -> {:ok, row}
          _open -> if row.move_act == act, do: {:ok, row}, else: row
        end
      end)

    answer
  end

  defp begun(_ctx, _name, answer), do: answer

  # A headless delegate's start, its first line written after the hold, as `Delegates`' is.
  defp headless(ctx, name, account),
    do:
      Sessions.start(
        ctx.sessions,
        name,
        account,
        MoverSetup.headless(ctx.dir) ++ MoverSetup.first()
      )

  defp first_taken, do: "message " <> MoverSetup.first()[:first].uuid

  defp other(ctx, name) do
    if row(ctx, name).account == "work", do: "spare", else: "work"
  end

  defp mover, do: Process.get(:mover)

  # F-849: the `Mover` started again with an account check the test plays. Each request goes to
  # the test as `{:checked, request}`, and the answers are taken in order, the last one
  # standing. `{:sleep, ms}` answers nothing for that long.
  defp checking(ctx, answers, bound \\ scaled(5_000)) do
    test = self()
    plan = start_supervised!(Supervisor.child_spec({Agent, fn -> answers end}, id: :check))

    check = fn request ->
      send(test, {:checked, request})

      case Agent.get_and_update(plan, fn
             [last] -> {last, [last]}
             [next | rest] -> {next, rest}
           end) do
        {:sleep, ms} -> Process.sleep(ms)
        answer -> answer
      end
    end

    GenServer.stop(mover(), :shutdown)
    opts = Keyword.merge(ctx.mover_opts, account_check: check, check_bound: bound)
    MoverSetup.restart(%{ctx | mover_opts: opts})
  end

  # Every request the check was asked so far, oldest first.
  defp checks do
    receive do
      {:checked, request} -> [request | checks()]
    after
      0 -> []
    end
  end

  # The reason of act `act` once it settled failed.
  defp failed(ctx, act) do
    {:ok, %{outcome: "failed", reason: reason}} =
      await(fn ->
        case Acts.get(ctx.acts, act) do
          {:ok, %{status: "settled"}} = settled -> settled
          open -> {:open, open}
        end
      end)

    reason
  end

  # Act `id` once it is settled.
  defp ended(ctx, id) do
    await(fn ->
      case Acts.get(ctx.acts, id) do
        {:ok, %{status: "settled"}} = settled -> settled
        open -> {:open, open}
      end
    end)
  end

  # The moves of the main session whose act is still open in `Acts`.
  defp open_moves(ctx),
    do: Acts.rows(ctx.acts, target: "main", act: "move", status: ~w(claimed acted))

  defp moved?(row, account),
    do: row.move == nil and row.status == "running" and row.account == account

  # Makes the `Mover`'s launch hook wait for the test: at its first call the hook, which runs in
  # the move's step, a task of the `Mover`, announces `{:launch_held, ref, step}` and waits for
  # `{:launch_go, ref}`. A hook never released answers unknown, so the wait is bounded. Answers
  # `ref`.
  defp hold_launch(ctx) do
    test = self()
    ref = make_ref()
    bound = scaled(60_000)

    MoverSetup.set_launch(ctx, fn row ->
      send(test, {:launch_held, ref, self()})

      receive do
        {:launch_go, ^ref} -> MoverSetup.launch(ctx.dir, row)
      after
        bound -> {:unknown, :held}
      end
    end)

    ref
  end

  # Holds the `Mover`'s drain of agent `name` at the step that would end it. The `Mover` is
  # started again with a `MailboxGate` as its `mailbox:`, which passes every request on. At the
  # first answer that no row to `name` is sending, the gate announces `{:drain_held, ref, gate,
  # seen}`, `seen` the earlier answers to that read, oldest first. It answers only after
  # `{:drain_go, ref}`. The `Mover`'s own call gives up at its step bound and reads the drain not
  # clear, so a hold never released keeps the drain, and the wait is bounded. Answers `ref`.
  defp hold_drain(ctx, name) do
    test = self()
    ref = make_ref()

    answer = fn
      {:open_to, ^name, :sending} = request ->
        reply = GenServer.call(ctx.mailbox, request, 15_000)
        seen = Process.get(ref, [])

        cond do
          seen == :released ->
            {:answer, reply}

          reply == {:ok, []} ->
            send(test, {:drain_held, ref, self(), Enum.reverse(seen)})

            receive do
              {:drain_go, ^ref} -> :ok
            after
              scaled(60_000) -> :ok
            end

            Process.put(ref, :released)
            {:answer, reply}

          true ->
            Process.put(ref, [reply | seen])
            {:answer, reply}
        end

      _request ->
        :pass
    end

    gate = start_supervised!({MailboxGate, mailbox: ctx.mailbox, answer: answer})
    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :mailbox, gate)})
    ref
  end

  # The main session on `work`, with a transcript as Claude Code keeps it, and beside it a
  # directory of its own.
  defp main(ctx) do
    {:ok, account} = Accounts.ready(ctx.accounts, "work")

    {:ok, %{pid: pid, session_id: sid}} =
      Sessions.start(ctx.sessions, "main", account, MoverSetup.interactive(ctx.dir))

    Map.merge(%{pid: pid, sid: sid}, write_transcript(ctx, "work", sid))
  end

  defp write_transcript(ctx, account, sid) do
    p = paths(ctx, account, sid)
    File.mkdir_p!(Path.join(Path.rootname(p.transcript), "subagents"))
    File.write!(Path.join([Path.rootname(p.transcript), "subagents", "a.jsonl"]), "{}\n")
    File.write!(p.transcript, ~s({"type":"user","message":{"content":"go"}}\n))
    p
  end

  defp paths(ctx, account, sid) do
    dir = ctx.dirs[account]
    {:ok, transcript} = Transcripts.path(dir, ctx.dir, sid)
    %{transcript: transcript, settings: Path.join(dir, "framework/agents/main.settings.json")}
  end

  defp row(ctx, name), do: Agents.get(ctx.agents, name)

  defp row_when(ctx, name, ready?) do
    await(
      fn ->
        row = row(ctx, name)
        if row && ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(20_000)
    )
  end

  # The `Stream`'s row of the session's latest process, once `ready?` holds; the `Stream` reads
  # each log on its interval.
  defp stream_when(ctx, sid, ready?) do
    await(fn ->
      {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
      row = rows |> Enum.filter(&(&1.session == sid)) |> List.last()
      if row && ready?.(row) == true, do: {:ok, row}, else: row
    end)
  end

  defp mrow(ctx, id), do: Mailbox.Table.get(ctx.mtable, id)

  defp mrow_when(ctx, id, ready?, topic \\ "transcripts:test:spare") do
    await(
      fn ->
        transcript_cue(ctx, topic)
        row = mrow(ctx, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(15_000)
    )
  end

  # A transcript's cue, the one a waiter row's lines are read on; a call after the cast answers
  # once it is handled.
  defp transcript_cue(ctx, topic) do
    cued(ctx.mailbox, %{topic: topic, ids: []})
  end

  defp file_says(ctx, account, status) do
    dir = Path.join(ctx.dirs[account], "sessions")

    await(fn ->
      Enum.find_value(File.ls!(dir), fn file ->
        case File.read(Path.join(dir, file)) do
          {:ok, text} -> if text =~ ~s("status": "#{status}"), do: {:ok, status}
          _ -> nil
        end
      end)
    end)
  end

  defp lines_with(path, text),
    do: path |> File.read!() |> String.split("\n") |> Enum.count(&String.contains?(&1, text))

  # A cue's pass reads in a task and applies its answer after later calls have answered
  # (F-289), so no call after the cue shows its effect. The cue is handled once the Mailbox
  # runs no pass: a cue that came during one starts the next before this one ends.
  defp cued(mailbox, cue) do
    Mailbox.cue(mailbox, cue)
    {:ok, _} = await(fn -> if passed?(mailbox), do: {:ok, :passed} end, scaled(10_000))
  end

  # A Mailbox the test stopped or restarted runs no pass of this cue: its successor settles on
  # its own start.
  defp passed?(mailbox) do
    state_of(mailbox).pass == nil
  catch
    :exit, {:noproc, _} -> true
  end
end
