defmodule CodingAgentFramework.MailboxSteerTest do
  @moduledoc """
  Steer rows (F-458) over a real `Sessions`, `Intake`, `Transcripts`, real dtach and tmux in
  this test's own directory, the interactive stand-in for Claude Code, and `WaiterStandIn` for
  its waiter. The test plays `Intake.Plug` for a tool call's `PreToolUse` hook: it posts the
  hook's body and reads the response `Intake` hands it. `Intake`'s `steer:` asks the `Mailbox`
  of the moment, as the app's tree wires it. Each test names the `Delivery.tla` step or
  property it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Grants, Intake, Mailbox, Sessions, SessionsSetup}
  alias CodingAgentFramework.{Transcripts, WaiterStandIn}
  alias CodingAgentFramework.Mailbox.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"},
      %{name: "d2", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    route = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: :route))

    notify = fn cue ->
      with pid when is_pid(pid) <- Agent.get(route, & &1), do: Mailbox.cue(pid, cue)
    end

    steer = fn %{agent: name, session_id: sid, room: room, timeout: t} ->
      Mailbox.steer(Agent.get(route, & &1), name, sid, room, timeout: t)
    end

    secret = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    intake =
      start_supervised!(
        {Intake,
         db: db, host: "test", notify: notify, steer: steer, agent: fn "work", _ -> "main" end}
      )

    plug = {Intake.Plug, intake: intake, secret: secret}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    opts = ctx.opts ++ [waiter: %{port: port, secret: secret}]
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
      take_bound: 1_000
    ]

    spec = Supervisor.child_spec({Mailbox, mopts}, id: :mailbox, restart: :temporary)
    mailbox = start_supervised!(spec)
    Agent.update(route, fn _ -> mailbox end)
    {:ok, mtable} = Table.open(db)
    {:ok, mailbox: mailbox, mtable: mtable, intake: intake, waiting: sessions}
  end

  # Hooked: a steer row to a session whose turn runs goes in with its next tool call's answer,
  # marked delivered once; a later tool call's answer carries nothing.
  test "a steer row reaches a running turn at its next tool call, delivered once", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Stop.", mode: :steer)
    # No turn has ended, so no waiter: the row waits, queued.
    assert {:ok, %{status: "queued"}} = until(ctx, one, &(&1.attempt == "no_waiter"))

    %{uuid: uuid} = Table.get(ctx.mtable, one)
    assert tool_call(ctx, main, "t1") == "From d1 (message): Stop.\n\n[delivery #{uuid}]"

    assert %{status: "delivered", via: "steer", session_id: sid, at: at} =
             Table.get(ctx.mtable, one)

    assert {sid, at} == {main.sid, main.pid}
    assert tool_call(ctx, main, "t2") == nil
    assert %{status: "delivered", via: "steer"} = Table.get(ctx.mtable, one)
  end

  # Hooked takes every steer row open to the session, in order, in one answer.
  test "two steer rows in one turn go in together, in order", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "First.", mode: :steer)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d2", "main", "Second.", mode: :steer)
    {:ok, {:queued, plain}} = Mailbox.message(ctx.mailbox, "d1", "main", "Later.")
    %{uuid: u1} = Table.get(ctx.mtable, one)
    %{uuid: u2} = Table.get(ctx.mtable, two)

    assert tool_call(ctx, main, "t1") ==
             "From d1 (message): First.\n\n[delivery #{u1}]\n\n" <>
               "From d2 (message): Second.\n\n[delivery #{u2}]"

    assert %{status: "delivered"} = Table.get(ctx.mtable, one)
    assert %{status: "delivered"} = Table.get(ctx.mtable, two)
    # A queued row waits for the turn's end, as it always did.
    assert %{status: "queued"} = Table.get(ctx.mtable, plain)
  end

  # A turn that ends with no tool call: the steer row is still due, and the next turn's
  # delivery takes it, the waiter here. It goes in once.
  test "a turn that ends with no tool call delivers it at the next turn", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Turn.", mode: :steer)
    assert {:ok, _} = until(ctx, one, &(&1.attempt == "no_waiter"))
    %{uuid: uuid} = Table.get(ctx.mtable, one)

    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)
    assert {2, "From d1 (message): Turn.\n\n[delivery " <> rest} = Task.await(turn, 10_000)
    assert rest == uuid <> "]"
    assert {:ok, %{via: "waiter"}} = until(ctx, one, &(&1.status == "delivered"))
    assert tool_call(ctx, main, "t1") == nil
  end

  # An idle session with a waiter: a steer row goes as any row, at once.
  test "an idle target gets a steer row as a normal message", ctx do
    main = main(ctx)
    turn = WaiterStandIn.turn_end(main.settings, main.sid, main.transcript, :idle)

    {:ok, true} =
      await(fn ->
        if Intake.waiter?(ctx.intake, "work", main.sid) == {:ok, true}, do: {:ok, true}
      end)

    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Idle.", mode: :steer)
    assert {2, "From d1 (message): Idle.\n\n[delivery " <> _} = Task.await(turn, 10_000)
    assert {:ok, %{via: "waiter"}} = until(ctx, one, &(&1.status == "delivered"))
  end

  test "a bad mode is refused by name, and no row is stored", ctx do
    for mode <- [:later, "steer", nil] do
      assert {:refused, {:bad, :mode}} =
               Mailbox.message(ctx.mailbox, "d1", "main", "x", mode: mode)
    end

    assert Table.rows(ctx.mtable) == []
    assert {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "d1", "main", "x", mode: :queue)
  end

  # `steer/5` takes no row for a session that is not the agent's now, and none past `room`.
  test "a steer takes only the agent's session, and only what fits", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "Fits.", mode: :steer)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "Too.", mode: :steer)
    assert {:ok, :none} = Mailbox.steer(ctx.mailbox, "main", "another-session", 10_000)

    %{uuid: u1} = Table.get(ctx.mtable, one)
    first = "From d1 (message): Fits.\n\n[delivery #{u1}]"
    assert {:ok, :none} = Mailbox.steer(ctx.mailbox, "main", main.sid, String.length(first) - 1)

    assert {:ok, %{text: ^first, ids: [^one]}} =
             Mailbox.steer(ctx.mailbox, "main", main.sid, String.length(first) + 3)

    assert %{status: "queued"} = Table.get(ctx.mtable, two)
  end

  # The test as `Intake.Plug`: posts a PreToolUse of the session and answers the context its
  # response carries, or nil for none.
  defp tool_call(ctx, main, id) do
    body =
      JSON.encode!(%{
        "hook_event_name" => "PreToolUse",
        "session_id" => main.sid,
        "tool_use_id" => id,
        "tool_name" => "Bash",
        "tool_input" => %{"command" => "true"}
      })

    {:ok, {:held, hold, ref, wait}} = Intake.post(ctx.intake, "work", body)

    receive do
      {^ref, {:decision, response}} ->
        Intake.written(ctx.intake, hold, ref)
        JSON.decode!(response)["hookSpecificOutput"]["additionalContext"]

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
      10_000
    )
  end

  defp cued(mailbox, cue) do
    Mailbox.cue(mailbox, cue)
    {:ok, _} = await(fn -> if :sys.get_state(mailbox).pass == nil, do: {:ok, :passed} end)
  end
end
