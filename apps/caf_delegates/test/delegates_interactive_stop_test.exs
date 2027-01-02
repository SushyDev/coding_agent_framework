defmodule CodingAgentFramework.DelegatesInteractiveStopTest do
  @moduledoc """
  What a parent's stop does with a report that is not taken yet, and what refuses it.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Delegates, Intake, Mailbox}
  alias CodingAgentFramework.{ScreenStandIn, Store}
  alias CodingAgentFramework.{SessionsSetup, Transcripts}
  alias CodingAgentFramework.Transcripts.Fold
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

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

  # F-1092, `StopClaim.tla`'s DialogIsForced and ForcedStops: the delegate waits at a permission
  # dialog, its request held for an answer. Its parent can't end it. The operator's forced end
  # does, and the request closes as its hook's connection does, with no decision written.
  test "the operator's forced end alone ends a delegate at a dialog, its request open", ctx do
    {id, sid} = idle_delegate(ctx, "unit/one")
    name = Table.get(ctx.dtable, id).name
    pid = Agents.get(ctx.agents, name).pid
    me = self()

    body = %{"hook_event_name" => "PermissionRequest", "session_id" => sid, "tool_name" => "Bash"}
    body = Map.merge(body, %{"tool_use_id" => "t1", "tool_input" => %{"command" => "ls"}})

    # The hook's connection, as `Intake.Plug` is: it lives as long as the process that made it.
    hook =
      spawn(fn ->
        {:ok, {:held, held, ref, _wait}} = Intake.post(ctx.intake, "work", JSON.encode!(body))
        send(me, {:held, held})

        receive do
          {^ref, decided} -> send(me, {:decided, decided})
          :process_ended -> :ok
        end
      end)

    assert_receive {:held, held}, scaled(5_000)
    shell!(ctx, sid, "waiting", %{"waitingFor" => "permission prompt"})
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    for fix <- [:end, {:end, :unreported}] do
      assert {:refused, _} = Delegates.fix(ctx.delegates, "main", name, fix, state)
      assert alive?(pid)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    end

    assert :ok = Delegates.fix_check({:end, :force}, state)

    assert {:ok, {:stopped, at}} =
             Delegates.fix(ctx.delegates, "main", name, {:end, :force}, state)

    assert %{session_file: "waiting", waiting_for: "permission prompt", report: :unreported} = at
    refute alive?(pid)
    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)

    send(hook, :process_ended)
    {:ok, db} = Store.open_read_only(ctx.dopts[:intake_db])
    sql = "SELECT hold, decision FROM intake_events WHERE id = ?1"

    {:ok, row} =
      await(fn ->
        case Store.query(db, sql, [held]) do
          [["held", _]] -> nil
          [row] -> {:ok, row}
        end
      end)

    assert ["lost", nil] = row
    refute_received {:decided, _}
    assert ScreenStandIn.escapes(ctx.dir) == 0
  end

  # F-1092, `StopClaim.tla`'s NoCutTurn: the same end is refused while the turn runs, and its row
  # keeps its report. Once the file says `waiting`, it goes through.
  test "a forced end is refused while the turn runs, and goes through at its dialog", ctx do
    {id, sid} = idle_delegate(ctx, "unit/one")
    name = Table.get(ctx.dtable, id).name
    shell!(ctx, sid, "busy")
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    force = fn -> Delegates.fix(ctx.delegates, "main", name, {:end, :force}, state) end

    assert {:refused, {:not_idle, "busy"}} = force.()
    assert alive?(Agents.get(ctx.agents, name).pid)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    shell!(ctx, sid, "waiting", %{}, "busy")
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)

    assert {:ok, {:stopped, %{session_file: "waiting", report: :unreported}}} =
             Delegates.fix(ctx.delegates, "main", name, {:end, :force}, state)

    assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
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
end
