defmodule CodingAgentFramework.DelegatesInteractiveTest do
  @moduledoc """
  What an interactive delegate's parent and brief do to it, and which turn's end gives its report.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Acts, Delegates, Intake, Mailbox}
  alias CodingAgentFramework.ScreenStandIn
  alias CodingAgentFramework.{Sessions, SessionsSetup, Transcripts}
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.{Agents, Dialog}

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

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

    body = %{"hook_event_name" => "PermissionRequest", "session_id" => sid, "tool_name" => "Bash"}
    me = self()

    hold = fn call, input ->
      body = Map.merge(body, %{"tool_use_id" => call, "tool_input" => input})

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
    end

    # F-1050: a call that no card shows whole takes a deny alone, on the state of the allow.
    long = hold.("t0", %{"command" => String.duplicate("a", 70_000)})
    assert_receive :held, scaled(5_000)
    assert {:ok, %{held: [id]} = state} = Delegates.fix_state(ctx.delegates, "main", name)
    allow = {:answer, id, "allow"}
    assert {:refused, {:withheld, why}} = withheld = Delegates.fix_check(allow, state)
    assert why =~ "too long"
    assert Delegates.fix(ctx.delegates, "main", name, allow, state) == withheld
    deny = {:answer, id, "deny"}
    assert Delegates.fix_check(deny, state) == :ok
    assert {:ok, :sent} = Delegates.fix(ctx.delegates, "main", name, deny, state)
    assert {:decision, decision} = Task.await(long, scaled(5_000))
    assert decision =~ "Denied by its parent."

    hold = hold.("t1", %{"command" => "ls"})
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

  # F-1070: as above, in the turn of the parent's own message. The report quotes that turn's reply,
  # so the reply to the message does not wake the parent again.
  test "work that ends in the turn of the parent's message wakes it once", ctx do
    {id, name, u, path} = open_turn(ctx)
    open_seen(ctx, id)
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "Send your report now.")
    # No waiter runs here: the test's lines are the message's turn.
    now = System.os_time(:millisecond)
    :ok = Mailbox.Table.update(mtable, m, status: "delivered", delivered_at: now)
    %{uuid: mu} = Mailbox.Table.get(mtable, m)
    queued = %{"type" => "queued_command", "prompt" => task_done("b-1", "tu-1")}

    lines(path, [
      user("Send your report now.\n\n[delivery #{mu}]"),
      %{"type" => "attachment", "attachment" => queued},
      reply("m2", "Green: all 12 tests pass."),
      turn_end()
    ])

    assert {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))

    {:ok, reply} =
      await(fn ->
        settle(ctx)
        with %{} = row <- Mailbox.Table.answer(mtable, mu), do: {:ok, row}
      end)

    report = Mailbox.Table.answer(mtable, u)
    assert %{wake: 1, status: "queued"} = report
    assert report.text =~ reply.text
    assert %{status: "carried", text: "Green: all 12 tests pass."} = reply
    assert reply.replaced_by == report.id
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
end
