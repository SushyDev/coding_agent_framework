defmodule CodingAgentFramework.DelegatesInteractivePartsTest do
  @moduledoc """
  A report that waits: for a run, a call's outcome, a held wait, a notice or a background command.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  @subject_idle_bound 60_000
  @subject_end_bound 60_000
  @press 60_000

  alias CodingAgentFramework.DelegatesInteractiveSetup
  alias CodingAgentFramework.{Accounts, Delegates, Mailbox}
  alias CodingAgentFramework.{ScreenStandIn, WaiterStandIn}
  alias CodingAgentFramework.{SessionsSetup, Transcripts}
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

  # F-960 (`Delegate.tla`'s ClosedWithNothingOpen): a delegate that waits only for a run reports
  # once, after the run has ended, with what it said about it. An idle notice is not told either.
  test "a report waits for a run, and is the reply to the run's end", ctx do
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]}, idle_bound: @subject_idle_bound)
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

  # F-1088: as F-1070's reply-first case, but a second wait holds the report, so the parent has had
  # the reply to its message long before the report quotes it. The report is news, with no copy.
  # It comes after that wait's end, or after the delegate's process has gone.
  for late <- [:wait, :gone] do
    test "a report late by a #{late} does not wake with a reply its parent has", ctx do
      report_after(ctx, unquote(late))
    end
  end

  defp report_after(ctx, late) do
    {ctx, w} = framework_turn(ctx, %{ends: ["wait:7", "wait:8"]})
    held(ctx, w, ["wait 7", "wait 8"])
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", w.name, "Status?")
    Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
    assert_receive {:waiter, asked}, scaled(10_000)
    taken_in(ctx, w, %{id: m, text: asked}, :idle, [])
    e = told(ctx, w, "wait:test:7", "Wait 7 on main landed", :msg)
    work(w, %{ends: ["wait:8"]})
    taken_in(ctx, w, e, :busy, [reply("m2", "Green: it landed."), turn_end()])
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    %{uuid: mu} = Mailbox.Table.get(mtable, m)

    {:ok, answer} =
      await(fn ->
        cue_read(ctx)
        with %{} = row <- Mailbox.Table.answer(mtable, mu), do: {:ok, row}
      end)

    held(ctx, w, ["wait 8"])
    :ok = Mailbox.Table.update(mtable, answer.id, status: "delivered")

    case late do
      :wait -> work(w, %{ends: []})
      :gone -> assert {:ok, _} = Sessions.stop(ctx.dopts[:sessions], w.name, press: @press)
    end

    Agent.update(ctx.clock, &(&1 + 60_000))
    reported(ctx, w)
    report = Mailbox.Table.answer(mtable, w.brief)
    refute report.text =~ answer.text
    assert report.text =~ "delivery #{answer.uuid}"
    assert %{wake: 2} = report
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
    late = &start_supervised!({DelegatesInteractiveSetup.LateMarkMailbox, {&1, "sending"}})
    {ctx, w} = framework_turn(ctx, %{open: ["run-1"]}, late: late)
    held(ctx, w, ["run run-1"])
    m = told(ctx, w, "run:run-1:ended", "caf-run run-1: ended, exit 0")
    work(w, %{open: []})
    taken_in(ctx, w, m, :idle, [reply("m2", "Green: it landed."), turn_end()])
    held(ctx, w, ["run run-1"])

    :ok = DelegatesInteractiveSetup.LateMarkMailbox.mark(w.late)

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
    late = &start_supervised!({DelegatesInteractiveSetup.LateMarkMailbox, {&1, "queued"}})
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
    asks = DelegatesInteractiveSetup.LateMarkMailbox.asks(w.late)
    for _ <- 1..3, do: cue.()
    assert DelegatesInteractiveSetup.LateMarkMailbox.asks(w.late) == asks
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
    w = with_waiter(%{ctx | dopts: ctx.dopts ++ [runs: open, end_bound: @subject_end_bound]})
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
    held = start_supervised!({CodingAgentFramework.DelegatesInteractiveSetup.Held, self()})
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
    kind = if row.taken_by in ~w(open_work forced), do: "notice", else: "reply"
    assert {:ok, %{kind: ^kind}} = Mailbox.answer_to(ctx.mailbox, w.brief)
    row
  end
end
