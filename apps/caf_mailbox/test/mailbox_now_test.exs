defmodule CodingAgentFramework.MailboxNowTest do
  @moduledoc """
  `now` rows (F-458) over a real `Sessions`, `Intake`, `Transcripts`, real dtach and tmux in
  this test's own directory, the interactive stand-in for Claude Code, and `WaiterStandIn` for
  its waiter. The test plays `Intake.Plug` for a tool call's `PostToolUse` hook: it posts the
  hook's body and reads the response `Intake` hands it. `Intake`'s `tool_context:` asks the
  `Mailbox` of the moment, as the app's tree wires it. Each test names the `Delivery.tla` step or
  property it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Grants, Intake, Mailbox, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.{Stream, Transcripts, WaiterStandIn}
  alias CodingAgentFramework.Mailbox.{Table, Transport}
  alias CodingAgentFramework.Sessions.Table, as: Agents
  alias CodingAgentFramework.Transcripts.Fold

  doctest Transport.ToolContext

  setup {SessionsSetup, :sessions}

  # The hold's deadline: a take is asked only while 500 ms of it are left.
  @tool_deadline 2_000
  # The tool context bound, past the hold's deadline as the app's must be.
  @tool_context_bound 3_000

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"},
      %{name: "d2", project: "app", parent: "main"},
      %{name: "h1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    test = self()
    route = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: :route))

    notify = fn cue ->
      with pid when is_pid(pid) <- Agent.get(route, & &1), do: Mailbox.cue(pid, cue)
    end

    tool_context = %{
      take: fn %{agent: name, session_id: sid, room: room, until: until, timeout: t} ->
        took = Mailbox.tool_context(Agent.get(route, & &1), name, sid, room, until, timeout: t)
        send(test, {:took, took})
        took
      end,
      # It tells the test what it settled, once Mailbox answered.
      settle: fn ids, outcome ->
        settled = Mailbox.settle_tool_context(Agent.get(route, & &1), ids, outcome)
        send(test, {:settled, outcome, settled})
      end
    }

    # The waiter's command reads the secret from its file (F-863).
    secret_file = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.secret")
    {:ok, secret} = Intake.secret(secret_file)
    agent = fn "work", sid -> if sid == "hs", do: "h1", else: "main" end
    iopts = [db: db, host: "test", notify: notify, tool_context: tool_context, agent: agent]
    tool_deadline = ctx[:tool_deadline] || @tool_deadline
    intake = start_supervised!({Intake, iopts ++ [tool_deadline: tool_deadline]})
    plug = {Intake.Plug, intake: intake, secret: secret}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    opts = ctx.opts ++ [waiter: %{port: port, secret_file: secret_file}]
    sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :waiting))
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      intake: intake,
      transcripts: transcripts,
      accounts: accounts,
      take_bound: scaled(1_000),
      tool_context_bound: max(@tool_context_bound, tool_deadline + 1_000)
    ]

    spec = Supervisor.child_spec({Mailbox, mopts}, id: :mailbox, restart: :temporary)
    mailbox = start_supervised!(spec)
    Agent.update(route, fn _ -> mailbox end)
    {:ok, mtable} = Table.open(db)

    {:ok,
     mailbox: mailbox,
     mtable: mtable,
     intake: intake,
     waiting: sessions,
     db: db,
     route: route,
     spec: spec}
  end

  # ToolContextTake, then ToolContextSettle: a `now` row to a session whose turn runs goes in
  # with its next tool call's answer, sending until the plug wrote it, then delivered once; a later
  # tool call's answer carries nothing.
  test "a `now` row reaches a running turn at its next tool call, delivered once", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Stop.", mode: :now)
    # No turn has ended, so no waiter: the row waits, queued.
    assert {:ok, %{status: "queued"}} = until(ctx, one, &(&1.attempt == "no_waiter"))
    %{uuid: uuid} = Table.get(ctx.mtable, one)

    {hold, ref, context} = held_call(ctx, main, "t1")
    assert context == "From d1 (message): Stop.\n\n[delivery #{uuid}]"

    assert %{status: "sending", via: "tool_context", session_id: sid, at: at} =
             Table.get(ctx.mtable, one)

    assert {sid, at} == {main.sid, main.pid}

    Intake.written(ctx.intake, hold, ref)
    assert {:ok, %{via: "tool_context"}} = until(ctx, one, &(&1.status == "delivered"))
    assert tool_call(ctx, main, "t2") == nil
    assert %{status: "delivered", via: "tool_context"} = Table.get(ctx.mtable, one)
  end

  # F-1069: news waits to wake its addressee, not to reach a turn that runs.
  test "a `now` row that is news reaches a running turn at its next tool call", ctx do
    main = main(ctx)
    opts = [mode: :now, wake: :news]
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "FYI.", opts)
    assert %{status: "queued", wake: 2} = Table.get(ctx.mtable, one)

    {hold, ref, context} = held_call(ctx, main, "t1")
    assert context =~ "From d1 (message): FYI."
    Intake.written(ctx.intake, hold, ref)
    assert {:ok, %{via: "tool_context"}} = until(ctx, one, &(&1.status == "delivered"))
  end

  # F-950: only a headless target's fold is told of a hook's message. An interactive one's reply is
  # read from its transcript, by the mark, so `Stream` is not asked, neither at the take nor at a put back.
  test "an interactive target's `now` row never asks Stream", ctx do
    test = self()

    seen = fn
      s, {:in, {:"$gen_call", _from, request}}, _state ->
        send(test, {:asked, if(is_tuple(request), do: elem(request, 0), else: request)})
        s

      s, _event, _state ->
        s
    end

    :ok = :sys.install(ctx.stream, {seen, nil})
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Stop.", mode: :now)

    take = fn ->
      assert {:ok, %{ids: [^one]}} =
               Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())
    end

    take.()
    assert {:ok, [^one]} = Mailbox.settle_tool_context(ctx.mailbox, [one], :put_back)
    take.()
    assert {:ok, [^one]} = Mailbox.settle_tool_context(ctx.mailbox, [one], :delivered)
    assert %{status: "delivered"} = Table.get(ctx.mtable, one)

    {:ok, %{rows: _}} = Stream.rows(ctx.stream)
    assert_received {:asked, :rows}
    refute_received {:asked, :hook}
    refute_received {:asked, :unhook}
  end

  # F-859: the framework's own word may be a `now` row; without the mode it waits for the turn's end.
  test "a `now` notify reaches a running turn at its next tool call, a plain one does not", ctx do
    main = main(ctx)
    {:ok, {:queued, plain}} = Mailbox.notify(ctx.mailbox, "main", "Later.", mode: :next_turn)
    assert tool_call(ctx, main, "t1") == nil
    {:ok, {:queued, now}} = Mailbox.notify(ctx.mailbox, "main", "Done.", key: "k", mode: :now)
    %{uuid: uuid} = Table.get(ctx.mtable, now)

    {hold, ref, context} = held_call(ctx, main, "t2")
    assert context =~ "Done.\n\n[delivery #{uuid}]"
    refute context =~ "Later."
    Intake.written(ctx.intake, hold, ref)
    assert {:ok, %{via: "tool_context"}} = until(ctx, now, &(&1.status == "delivered"))
    assert %{status: "queued", mode: "next_turn"} = Table.get(ctx.mtable, plain)

    for opts <- [[], [mode: :later], [mode: nil]] do
      assert Mailbox.notify(ctx.mailbox, "main", "No.", opts) == {:refused, {:bad, :mode}}
    end
  end

  test "a `now` notify of every kind reaches a running turn", ctx do
    main = main(ctx)

    for {kind, i} <- Enum.with_index([:notice, :notify, :prompt]) do
      opts = [key: "k:#{kind}", kind: kind, from: "main", mode: :now]
      {:ok, {:queued, id}} = Mailbox.notify(ctx.mailbox, "main", "Word of a #{kind}.", opts)
      %{uuid: uuid} = Table.get(ctx.mtable, id)

      {hold, ref, context} = held_call(ctx, main, "k#{i}")
      assert context =~ "Word of a #{kind}.\n\n[delivery #{uuid}]"
      Intake.written(ctx.intake, hold, ref)
      assert {:ok, %{via: "tool_context"}} = until(ctx, id, &(&1.status == "delivered"))
    end
  end

  # F-1060, `AllowOnce.tla`'s TakeBack: the framework's message goes in or is taken back, never both.
  test "a message taken back reaches no tool call, and one taken by a tool call stays", ctx do
    main = main(ctx)
    back = &Mailbox.take_back(ctx.mailbox, &1, "it is over")
    {:ok, {:queued, one}} = Mailbox.notify(ctx.mailbox, "main", "One.", key: "k1", mode: :now)
    assert back.("k1") == {:ok, :taken_back}
    assert %{status: "undelivered", attempt: attempt} = Table.get(ctx.mtable, one)
    assert attempt =~ "taken_back"
    assert tool_call(ctx, main, "t1") == nil
    assert back.("k1") == {:ok, :taken_back}

    {:ok, {:queued, two}} = Mailbox.notify(ctx.mailbox, "main", "Two.", key: "k2", mode: :now)
    {hold, ref, context} = held_call(ctx, main, "t2")
    assert context =~ "Two."
    assert back.("k2") == {:refused, :on_its_way}
    Intake.written(ctx.intake, hold, ref)
    assert {:ok, _} = until(ctx, two, &(&1.status == "delivered"))
    assert back.("k2") == {:refused, :delivered}
    assert back.("none") == {:refused, :no_message}
  end

  # F-858: Mailbox, Intake and the fold together. A `now` row goes in a running turn's tool call
  # context. Once it is delivered, the line Claude Code writes for that context shows it in the
  # conversation, once, in the turn it went into. The line is made by hand: its shape is not
  # recorded yet.
  test "a `now` message into a running turn is in the conversation once delivered", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Stop.", mode: :now)
    %{uuid: uuid} = Table.get(ctx.mtable, one)
    {hold, ref, context} = held_call(ctx, main, "t1")
    Intake.written(ctx.intake, hold, ref)
    assert {:ok, _} = until(ctx, one, &(&1.status == "delivered"))

    call = %{type: "tool_use", id: "t1", name: "Bash", input: %{}}
    done = %{type: "tool_result", tool_use_id: "t1", content: ""}

    turn =
      Enum.map_join(
        [
          %{type: "user", message: %{content: "Fix the build."}},
          %{type: "assistant", message: %{id: "m1", content: [call]}},
          %{
            type: "attachment",
            attachment: %{type: "hook_additional_context", content: [context]}
          },
          %{type: "user", message: %{content: [done]}},
          %{
            type: "assistant",
            uuid: "r1",
            message: %{
              id: "m2",
              stop_reason: "end_turn",
              content: [%{type: "text", text: "Stopped."}]
            }
          }
        ],
        &(JSON.encode!(&1) <> "\n")
      )

    File.write!(main.transcript, turn, [:append])
    entries = Fold.entries(File.read!(main.transcript), limit: 1_000).entries

    assert [%{messages: [^uuid]} = shown] =
             for(%{kind: "prompt", message: ^uuid} = e <- entries, do: e)

    assert shown.text =~ "From d1 (message): Stop."
    assert [%{marks: [^uuid], own: false, text: "Stopped."}] = Fold.turns(turn, &Fold.marks/1)
    assert %{status: "delivered", via: "tool_context"} = Table.get(ctx.mtable, one)
  end

  # ToolContextTake takes every `now` row open to the session, in order, in one answer.
  test "two `now` rows in one turn go in together, in order", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "First.", mode: :now)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d2", "main", "Second.", mode: :now)

    {:ok, {:queued, plain}} =
      Mailbox.message(ctx.mailbox, "d1", "main", "Later.", mode: :next_turn)

    %{uuid: u1} = Table.get(ctx.mtable, one)
    %{uuid: u2} = Table.get(ctx.mtable, two)

    assert tool_call(ctx, main, "t1") ==
             "From d1 (message): First.\n\n[delivery #{u1}]\n\n" <>
               "From d2 (message): Second.\n\n[delivery #{u2}]"

    assert {:ok, _} = until(ctx, one, &(&1.status == "delivered"))
    assert {:ok, _} = until(ctx, two, &(&1.status == "delivered"))
    # A queued row waits for the turn's end, as it always did.
    assert %{status: "queued"} = Table.get(ctx.mtable, plain)
  end

  # A turn that ends with no tool call: the `now` row is still due, and the next turn's
  # delivery takes it, the waiter here. It goes in once.
  test "a turn that ends with no tool call delivers it at the next turn", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Turn.", mode: :now)
    assert {:ok, _} = until(ctx, one, &(&1.attempt == "no_waiter"))
    %{uuid: uuid} = Table.get(ctx.mtable, one)

    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)

    assert {2, "From d1 (message): Turn.\n\n[delivery " <> rest} =
             Task.await(turn, scaled(10_000))

    assert rest == uuid <> "]"
    assert {:ok, %{via: "waiter"}} = until(ctx, one, &(&1.status == "delivered"))
    assert tool_call(ctx, main, "t1") == nil
  end

  # An idle session with a waiter: a `now` row goes as any row, at once.
  test "an idle target gets a `now` row as a normal message", ctx do
    main = main(ctx)
    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)

    {:ok, true} =
      await(fn ->
        if Intake.waiter?(ctx.intake, "work", main.sid) == {:ok, true}, do: {:ok, true}
      end)

    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Idle.", mode: :now)
    assert {2, "From d1 (message): Idle.\n\n[delivery " <> _} = Task.await(turn, scaled(10_000))
    assert {:ok, %{via: "waiter"}} = until(ctx, one, &(&1.status == "delivered"))
  end

  # `:steer`, the old name of `:now` (F-518), has no alias: it is refused as any unknown mode.
  test "a bad mode is refused by name, and no row is stored", ctx do
    for mode <- [:later, :queue, :steer, "now", nil] do
      assert {:refused, {:bad, :mode}} =
               Mailbox.message(ctx.mailbox, "d1", "main", "x", mode: mode)
    end

    assert Table.rows(ctx.mtable) == []
    assert {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "d1", "main", "x", mode: :next_turn)
  end

  # `tool_context/6` takes no row for a session that is not the agent's now, and none past `room`.
  test "a take takes only the agent's session, and only what fits", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Fits.", mode: :now)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "Too.", mode: :now)

    assert {:ok, :none} =
             Mailbox.tool_context(ctx.mailbox, "main", "another-session", 10_000, later())

    %{uuid: u1} = Table.get(ctx.mtable, one)
    first = "From d1 (message): Fits.\n\n[delivery #{u1}]"
    room = String.length(first)
    assert {:ok, :none} = Mailbox.tool_context(ctx.mailbox, "main", main.sid, room - 1, later())

    assert {:ok, %{text: ^first, ids: [^one]}} =
             Mailbox.tool_context(ctx.mailbox, "main", main.sid, room + 3, later())

    assert %{status: "sending"} = Table.get(ctx.mtable, one)
    assert %{status: "queued"} = Table.get(ctx.mtable, two)
  end

  # Delivery.tla's QuietByToolCall (F-591): a quiet `now` row goes into a running turn at its
  # next tool call, as any `now` row, though no waking row ever comes; the turn need not be one
  # Mailbox started. It goes in once and asks for no answer. A quiet `next_turn` row still waits
  # for a waking row.
  test "a quiet `now` row goes in at a running turn's next tool call", ctx do
    main = main(ctx)

    {:ok, {:queued, quiet}} =
      Mailbox.message(ctx.mailbox, "d1", "main", "Quiet.", mode: :now, wake: false)

    {:ok, {:queued, later}} =
      Mailbox.message(ctx.mailbox, "d1", "main", "Later.", mode: :next_turn, wake: false)

    %{uuid: uuid} = Table.get(ctx.mtable, quiet)
    assert tool_call(ctx, main, "t1") == "From d1 (message): Quiet.\n\n[delivery #{uuid}]"
    assert {:ok, %{via: "tool_context"}} = until(ctx, quiet, &(&1.status == "delivered"))
    assert tool_call(ctx, main, "t2") == nil
    assert %{status: "queued", via: nil, wake: 0} = Table.get(ctx.mtable, later)

    assert {:refused, :not_a_message} =
             Mailbox.answered(ctx.mailbox, "main", uuid, {:reply, "Ok."})
  end

  # ToolContextTake's guard: no row to the agent in flight, a `now` row taken or a queued row a
  # transport marked, so `now` rows keep their order.
  test "a row in flight to the agent blocks the take", ctx do
    main = main(ctx)

    {:ok, {:queued, plain}} =
      Mailbox.message(ctx.mailbox, "d1", "main", "Queued.", mode: :next_turn)

    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Now.", mode: :now)
    # The queued row in flight, as the waiter's mark leaves it until its take bound.
    :ok = Table.update(ctx.mtable, plain, status: "sending", via: "waiter", sent_at: later())
    assert {:ok, :none} = Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())
    assert %{status: "queued"} = Table.get(ctx.mtable, one)

    :ok = Table.update(ctx.mtable, plain, status: "delivered")

    assert {:ok, %{ids: [^one]}} =
             Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())

    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "Next.", mode: :now)
    assert {:ok, :none} = Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())
    assert %{status: "queued"} = Table.get(ctx.mtable, two)
  end

  # Two hooks of one session at once: Mailbox takes for one; the other finds the rows taken.
  test "two tool calls at once: one takes the row, the other none", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Once.", mode: :now)
    me = self()

    for id <- ["t1", "t2"],
        do: spawn_link(fn -> send(me, {:context, id, tool_call(ctx, main, id)}) end)

    contexts = for id <- ["t1", "t2"], do: receive_context(id)
    assert Enum.count(contexts, &is_binary/1) == 1
    assert Enum.count(contexts, &is_nil/1) == 1
    assert {:ok, %{via: "tool_context"}} = until(ctx, one, &(&1.status == "delivered"))
  end

  # MUST 1: a take that reaches Mailbox after `until`, its caller's call timed out, writes
  # nothing, so no row is left taken that no hold knows of. The hold's row names the take's
  # unknown as its problem, unless the hold's own deadline ended it first, as on a busy host.
  test "a take that reaches Mailbox past its until takes nothing", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Late.", mode: :now)
    assert {:ok, _} = until(ctx, one, &(&1.attempt == "no_waiter"))
    :ok = :sys.suspend(ctx.mailbox)
    task = Task.async(fn -> tool_call(ctx, main, "t1") end)
    # The answer goes with no row, by the take's timeout or by the hold's deadline.
    assert Task.await(task, scaled(10_000)) == nil
    assert_receive {:took, {:unknown, {:timeout, _}}}, scaled(5_000)
    :ok = :sys.resume(ctx.mailbox)
    _ = state_of(ctx.mailbox)
    assert %{status: "queued"} = Table.get(ctx.mtable, one)

    {:ok, idb} = Intake.Table.open(ctx.db)
    # Intake sends the response before it writes the row (F-805): its callback ends first.
    _ = state_of(ctx.intake)
    {:ok, %{rows: [row]}} = Intake.Table.rows(idb, "test", "work")

    case row.hold do
      "passed" -> assert row.problem =~ ~r/tool_context.*timeout/
      "expired" -> assert row.problem == nil
    end
  end

  # A headless session's tool call takes its `now` rows as an interactive one's does, once they are
  # in the fold of the turn that runs, whose result answers them (F-950). The deadline is `Intake`'s
  # default: `Shell` may take 1.5 s past a run's timeout, so 2 s leave `Stream`'s read no time.
  @tag tool_deadline: 5_000
  test "a headless target's `now` row goes with its session's tool call", ctx do
    {:ok, agents} = Agents.open(ctx.db)

    id =
      Agents.starting(agents, %{
        host: "test",
        name: "h1",
        role: "delegate",
        account: "work",
        cwd: ctx.dir,
        project: "app",
        socket: "h1",
        session_id: "hs"
      })

    :ok = Agents.update(agents, id, status: "running", pid: 4_242)
    {:ok, _} = Stream.follow(ctx.stream, "hs", "h1", "/none")
    init = JSON.encode!(%{type: "system", subtype: "init", session_id: "hs"}) <> "\n"
    # The second init begins a turn: before its first message a session reads idle.
    File.write!(Stream.log(ctx.dir, "hs"), init <> init, [:append])
    # `Mailbox` writes a message to an idle session as a line at once, so the turn is read first.
    SessionsSetup.stream_until(ctx, "hs", &(not &1.idle))
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "main", "h1", "Turn.", mode: :now)
    %{uuid: uuid} = Table.get(ctx.mtable, one)

    assert tool_call(ctx, %{sid: "hs"}, "t1") ==
             "From main (message): Turn.\n\n[delivery #{uuid}]"

    assert {:ok, %{via: "tool_context", at: 4_242}} = until(ctx, one, &(&1.status == "delivered"))
    {:ok, %{rows: [%{messages: messages}]}} = Stream.rows(ctx.stream)
    assert %{hook: true} = messages[uuid]
  end

  # ToolContextPlugGone, then MarkerSettle: the plug ended before it said the answer was written, so
  # the row is unknown. Its turn ends with no mark in the transcript: due again, first, and the
  # next turn's waiter takes it, once.
  test "a plug that ends unwritten leaves its row unknown; no mark at the turn's end sends it again",
       ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Back.", mode: :now)
    assert {:ok, _} = until(ctx, one, &(&1.attempt == "no_waiter"))
    me = self()

    spawn(fn ->
      {:ok, {:held, _hold, ref, _wait}} = Intake.post(ctx.intake, "work", hook(main.sid, "t1"))

      receive do
        {^ref, {:decision, response}} -> send(me, {:decided, response})
      end
    end)

    assert_receive {:decided, response}, scaled(10_000)
    assert response =~ "Back."
    assert_receive {:settled, :unknown, {:ok, [^one]}}, scaled(5_000)

    assert %{status: "unknown", via: "tool_context", attempt: "plug_gone"} =
             Table.get(ctx.mtable, one)

    # Unknown, it is in flight: no take carries it, and the turn runs, so it stays unknown.
    assert tool_call(ctx, main, "t2") == nil
    _ = cued(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
    assert %{status: "unknown"} = Table.get(ctx.mtable, one)

    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)
    assert {2, "From d1 (message): Back.\n\n[delivery " <> _} = Task.await(turn, scaled(10_000))
    assert {:ok, %{via: "waiter", again: 1}} = until(ctx, one, &(&1.status == "delivered"))
  end

  # MarkerSettle: an unknown `now` row whose mark is in its session's transcript is delivered,
  # whatever line carries it, and the next turn's waiter carries nothing.
  test "an unknown `now` row with its mark in the transcript is delivered", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Mark.", mode: :now)

    assert {:ok, %{ids: [^one]}} =
             Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())

    assert {:ok, [^one]} = Mailbox.settle_tool_context(ctx.mailbox, [one], :unknown)
    %{uuid: uuid} = Table.get(ctx.mtable, one)

    line = %{
      "type" => "attachment",
      "attachment" => %{"type" => "hook_additional_context", "content" => ["[delivery #{uuid}]"]}
    }

    File.write!(main.transcript, JSON.encode!(line) <> "\n", [:append])
    assert {:ok, %{via: "tool_context"}} = until(ctx, one, &(&1.status == "delivered"))
  end

  # MarkerSettle in a turn that never ends: past the tool context bound and the take bound since its
  # take, no write of an unknown row can still come, so with no mark it is due again, first,
  # and the turn's next tool call takes it (`Delivery.tla`'s WorkingGets).
  test "an unknown `now` row with no mark is due again past its bounds, in the same turn", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Again.", mode: :now)

    assert {:ok, %{ids: [^one]}} =
             Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())

    assert {:ok, [^one]} = Mailbox.settle_tool_context(ctx.mailbox, [one], :unknown)
    %{sent_at: taken} = Table.get(ctx.mtable, one)

    assert {:ok, %{again: 1}} = until(ctx, one, &(&1.status == "queued"))
    assert System.os_time(:millisecond) >= taken + @tool_context_bound + scaled(1_000)
    assert tool_call(ctx, main, "t2") =~ "Again."
    assert {:ok, %{via: "tool_context"}} = until(ctx, one, &(&1.status == "delivered"))
  end

  # ToolContextPutBack on each of Intake's other ends: a drain while the take runs finds no hold
  # for its answer, as a late answer does, and puts the rows back.
  test "a drain while the take runs puts its rows back", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Drain.", mode: :now)
    assert {:ok, _} = until(ctx, one, &(&1.attempt == "no_waiter"))
    :ok = :sys.suspend(ctx.mailbox)
    me = self()

    spawn(fn ->
      {:ok, {:held, hold, ref, _wait}} = Intake.post(ctx.intake, "work", hook(main.sid, "t1"))
      send(me, :held)

      receive do
        {^ref, :drain} -> Intake.drained(ctx.intake, hold, ref)
      end
    end)

    assert_receive :held, scaled(5_000)
    assert {:ok, %{passed: 1}} = Intake.drain(ctx.intake)
    :ok = :sys.resume(ctx.mailbox)
    # The take came once Mailbox resumed, before its until; its answer found no hold.
    assert_receive {:settled, :put_back, {:ok, [^one]}}, scaled(5_000)
    assert %{status: "queued", via: nil} = Table.get(ctx.mtable, one)
    assert {:ok, :open} = Intake.reopen(ctx.intake)
  end

  # MailboxRestart, then ToolContextTimeout and MarkerSettle: a `now` row the last Mailbox left
  # sending may have gone in, so it stays sending; past its bound with no hold settling it, it
  # is unknown, and at its turn's end with no mark it is due again.
  test "a restart keeps a `now` row sending; its bound makes it unknown", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Kept.", mode: :now)

    assert {:ok, %{ids: [^one]}} =
             Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())

    stop_supervised!(:mailbox)

    mailbox = start_supervised!(ctx.spec)
    Agent.update(ctx.route, fn _ -> mailbox end)
    _ = state_of(mailbox)
    assert %{status: "sending", via: "tool_context"} = Table.get(ctx.mtable, one)
    ctx = %{ctx | mailbox: mailbox}
    assert {:ok, %{attempt: "tool_context_bound"}} = until(ctx, one, &(&1.status == "unknown"))

    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)
    assert {2, "From d1 (message): Kept.\n\n[delivery " <> _} = Task.await(turn, scaled(10_000))
    assert {:ok, %{via: "waiter"}} = until(ctx, one, &(&1.status == "delivered"))
  end

  # Mailbox's settle moves only a row still sending by tool context, or one unknown: an unknown one
  # by a written answer or a put back, never by a second unknown.
  test "a settle moves only rows a take left sending or unknown", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "One.", mode: :now)

    {:ok, {:queued, plain}} =
      Mailbox.message(ctx.mailbox, "d1", "main", "Plain.", mode: :next_turn)

    assert {:ok, []} = Mailbox.settle_tool_context(ctx.mailbox, [one, plain], :delivered)

    assert {:ok, %{ids: [^one]}} =
             Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())

    assert {:ok, [^one]} = Mailbox.settle_tool_context(ctx.mailbox, [one, plain], :put_back)
    assert %{status: "queued"} = Table.get(ctx.mtable, one)
    assert {:ok, []} = Mailbox.settle_tool_context(ctx.mailbox, [one], :unknown)

    assert {:ok, %{ids: [^one]}} =
             Mailbox.tool_context(ctx.mailbox, "main", main.sid, 10_000, later())

    assert {:ok, [^one]} = Mailbox.settle_tool_context(ctx.mailbox, [one], :unknown)
    assert {:ok, []} = Mailbox.settle_tool_context(ctx.mailbox, [one], :unknown)
    assert {:ok, [^one]} = Mailbox.settle_tool_context(ctx.mailbox, [one], :delivered)
    assert %{status: "delivered"} = Table.get(ctx.mtable, one)

    assert {:refused, {:bad, :settle_tool_context}} =
             Mailbox.settle_tool_context(ctx.mailbox, [one], :maybe)
  end

  # F-547: rows an earlier build stored under F-518's old names, in a file with no version,
  # as the Mailbox that wrote them left it. The restarted Mailbox's open resets them, and
  # they settle and go by the `tool_context` path: MailboxRestart, ToolContextTimeout,
  # MarkerSettle, then ToolContextTake and ToolContextSettle.
  test "rows stored under the old names `steer` settle and go as `now` rows", ctx do
    main = main(ctx)
    stop_supervised!(:mailbox)
    Store.query(ctx.mtable, "DROP TABLE messages_version", [])
    now = System.os_time(:millisecond)
    taken = [session_id: main.sid, at: main.pid, via: "steer"]
    unknown = old_row(ctx, "Unknown.", [status: "unknown", attempt: "steer_bound"] ++ taken)
    :ok = Table.update(ctx.mtable, unknown, sent_at: now - 60_000)
    # Taken a tool context bound ago: the restart's first pass finds its bound passed.
    sending =
      old_row(ctx, "Sending.", [status: "sending", sent_at: now - @tool_context_bound] ++ taken)

    queued = old_row(ctx, "Queued.", [])
    %{uuid: uuid} = Table.get(ctx.mtable, unknown)

    line = %{
      "type" => "attachment",
      "attachment" => %{"type" => "hook_additional_context", "content" => ["[delivery #{uuid}]"]}
    }

    File.write!(main.transcript, JSON.encode!(line) <> "\n", [:append])
    mailbox = start_supervised!(ctx.spec)
    Agent.update(ctx.route, fn _ -> mailbox end)
    ctx = %{ctx | mailbox: mailbox}

    assert [
             %{id: ^unknown, mode: "now", via: "tool_context"},
             %{id: ^sending, mode: "now", via: "tool_context"},
             %{id: ^queued, mode: "now", via: nil}
           ] = Table.rows(ctx.mtable)

    # The unknown row's mark is in the transcript: delivered by its marker.
    assert {:ok, %{via: "tool_context"}} = until(ctx, unknown, &(&1.status == "delivered"))
    # The sending row's bound made it unknown; with no mark past its grace, it is due again.
    assert {:ok, %{again: 1}} = until(ctx, sending, &(&1.status == "queued"))

    assert tool_call(ctx, main, "t1") ==
             "From d1 (message): Sending.\n\n[delivery #{Table.get(ctx.mtable, sending).uuid}]" <>
               "\n\nFrom d1 (message): Queued.\n\n[delivery #{Table.get(ctx.mtable, queued).uuid}]"

    for id <- [sending, queued],
        do: assert({:ok, %{via: "tool_context"}} = until(ctx, id, &(&1.status == "delivered")))

    # A second open is current: it changes nothing.
    assert Table.rename_reset(ctx.mtable) == :current
  end

  defp old_row(ctx, text, fields) do
    uuid = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    row = %{from: "d1", to: "main", text: text, uuid: uuid, kind: "msg", mode: "steer"}
    id = Table.store(ctx.mtable, row)
    if fields != [], do: :ok = Table.update(ctx.mtable, id, fields)
    id
  end

  defp later, do: System.os_time(:millisecond) + 60_000

  defp hook(sid, id) do
    JSON.encode!(%{
      "hook_event_name" => "PostToolUse",
      "session_id" => sid,
      "tool_use_id" => id,
      "tool_name" => "Bash",
      "tool_input" => %{"command" => "true"},
      "tool_response" => %{
        "stdout" => "",
        "stderr" => "",
        "interrupted" => false,
        "isImage" => false
      }
    })
  end

  defp receive_context(id) do
    receive do
      {:context, ^id, context} -> context
    after
      10_000 -> flunk("no answer to the tool call #{id}")
    end
  end

  # The test as `Intake.Plug`: posts a PostToolUse of the session, writes the answer, and
  # answers the context its response carries, or nil for none.
  defp tool_call(ctx, main, id) do
    case held_call(ctx, main, id) do
      {hold, ref, context} ->
        Intake.written(ctx.intake, hold, ref)
        context

      nil ->
        nil
    end
  end

  # The post and the answer, not yet written: `{hold, ref, context}`, or nil for a release.
  defp held_call(ctx, main, id) do
    {:ok, {:held, hold, ref, wait}} = Intake.post(ctx.intake, "work", hook(main.sid, id))

    receive do
      {^ref, {:decision, response}} ->
        {hold, ref, JSON.decode!(response)["hookSpecificOutput"]["additionalContext"]}

      {^ref, :release} ->
        nil
    after
      wait -> flunk("no answer to the tool call #{id}")
    end
  end

  defp main(ctx) do
    {:ok, %{pid: pid, session_id: sid}} =
      Sessions.start(ctx.waiting, "main", ctx.account, SessionsSetup.launch(ctx, :at_start))

    settings = Path.join(ctx.account.config_dir, "framework/agents/main.settings.json")
    {:ok, transcript} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    %{pid: pid, sid: sid, settings: settings, transcript: transcript}
  end

  defp until(ctx, id, ready?) do
    await(
      fn ->
        cued(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
        row = Table.get(ctx.mtable, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  defp cued(mailbox, cue) do
    Mailbox.cue(mailbox, cue)
    {:ok, _} = await(fn -> if state_of(mailbox).pass == nil, do: {:ok, :passed} end)
  end
end
