defmodule CodingAgentFramework.DelegatesEndAtRestTest do
  @moduledoc """
  A delegate at rest can always be ended by its parent (F-1102, `model/tla/EndAtRest.tla`): an idle
  one with the parent's own message still queued to it, and one whose process is gone while its row
  still runs. The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and
  what is a stand-in.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.DelegatesInteractiveSetup

  alias CodingAgentFramework.{Accounts, Acts, Delegates, Mailbox, Sessions, SessionsSetup}
  alias CodingAgentFramework.Transcripts
  alias CodingAgentFramework.DelegatesInteractiveSetup.Hold
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

  @press 60_000
  # Of a reader that answers nothing: each read of the end runs out of it.
  @subject_read_bound 500
  # `Delegates`' own default.
  @open_bound 14_400_000

  describe "the parent's own queued message" do
    # `EndAtRest.tla`'s OwnNeverHolds and Named: the report is delivered, and a later message of the
    # parent never went in. Before, the end was refused `{:open, [id]}` for ever.
    test "is settled by the end of a finished delegate, and named", ctx do
      {id, name} = finished(ctx)
      {:ok, {:queued, mine}} = Mailbox.message(ctx.mailbox, "main", name, "One more thing.")
      assert {:ok, %{status: "queued"}} = Mailbox.status(ctx.mailbox, mine)

      assert {:ok, {:stopped, %{settled: [^mine]}}} = end_it(ctx, name)
      assert {:ok, %{status: "ended"}} = Mailbox.status(ctx.mailbox, mine)
      assert Agents.free?(Agents.get(ctx.agents, name))
      assert %{status: "finished", report: "taken"} = Table.get(ctx.dtable, id)
      # The answer named it, so no notice tells it a second time.
      assert notices(ctx, "key:ended:") == []
    end

    test "is settled by the end of a running one whose answer came by message", ctx do
      {id, name} = answered(ctx)
      {:ok, {:queued, mine}} = Mailbox.message(ctx.mailbox, "main", name, "One more thing.")

      assert {:ok, {:stopped, %{report: :unreported, settled: [^mine]}}} =
               end_it(ctx, name, {:end, :unreported})

      assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
    end

    # OthersStay: another sender's message refuses the end as before, and nothing is settled.
    test "is not settled beside another sender's, which refuses the end", ctx do
      {_id, name} = finished(ctx)
      {:ok, {:queued, mine}} = Mailbox.message(ctx.mailbox, "main", name, "One more thing.")
      {:ok, {:queued, other}} = run_ended(ctx, name)

      assert {:refused, {:open, [^other]}} = end_it(ctx, name)

      for row <- [mine, other],
          do: assert({:ok, %{status: "queued"}} = Mailbox.status(ctx.mailbox, row))
    end

    # SendingStays: a message being sent may still go in.
    test "refuses the end while it is being sent", ctx do
      {_id, name} = finished(ctx)
      {:ok, {:queued, mine}} = Mailbox.message(ctx.mailbox, "main", name, "One more thing.")
      sending(ctx, mine)
      assert {:refused, {:open, [^mine]}} = end_it(ctx, name)
      assert {:ok, %{status: "sending"}} = Mailbox.status(ctx.mailbox, mine)
    end

    # RefusedKeeps: `Sessions` refuses the stop, so the delegate goes on and its message waits on.
    test "stays queued when the stop is refused", ctx do
      hold = start_supervised!({Hold, {ctx.dopts[:sessions], self()}})
      dopts = Keyword.put(ctx.dopts, :sessions, hold)
      ctx = restart_with(%{ctx | dopts: dopts}, dopts)
      {_id, name} = finished(ctx)
      {:ok, {:queued, mine}} = Mailbox.message(ctx.mailbox, "main", name, "One more thing.")
      stop? = &match?({{:stop, _, _, _, _, _, _}, _}, &1)
      :ok = Hold.lose(hold, stop?, {:answer, {:refused, {:not_idle, "busy"}}})

      assert {:refused, {:not_idle, "busy"}} = end_it(ctx, name)
      assert {:ok, %{status: "queued"}} = Mailbox.status(ctx.mailbox, mine)
    end
  end

  describe "a delegate whose process is gone, its row still running" do
    # Claim: a row to it was being sent when its resume was claimed, so the launch was refused. The
    # claim was spent, and every later cue found it so and left the row as it was.
    test "is resumed once the launch that refused its resume may run", ctx do
      {ctx, _acts} = with_acts(ctx)
      {id, name} = gone(ctx)
      {:ok, {:queued, mine}} = Mailbox.message(ctx.mailbox, "main", name, "One more thing.")
      sending(ctx, mine)
      settle(ctx)
      assert %{status: "running", resumes: 0} = Table.get(ctx.dtable, id)

      back(ctx, mine)
      assert {:ok, %{resumes: 1}} = cue_until(ctx, id, &(&1.resumes == 1))
    end

    # Lost: a restart cut the claim of its resume. The row ran for ever, and no cue settled it.
    test "is settled failed when a restart cut its resume, its parent told once", ctx do
      {ctx, acts} = with_acts(ctx)
      {id, name} = gone(ctx)
      cut_claim(ctx, acts, id, name)

      assert {:ok, %{status: "failed", text: text}} = cue_until(ctx, id, &(&1.report == "taken"))
      assert text =~ "its one resume was cut"
      for _ <- 1..3, do: settle(ctx)
      assert [%{to_agent: "main", kind: "notice"}] = reports(ctx, id)
      assert {:ok, :already_stopped} = end_it(ctx, name)
    end

    # Bound: nothing says whether its account may run, at any cue.
    test "is settled failed past the bound when nothing decides it, its parent told once", ctx do
      ctx = undecided(ctx)
      {id, _name} = gone(ctx)
      for _ <- 1..2, do: settle(ctx)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

      Agent.update(ctx.clock, &(&1 + @open_bound))
      assert {:ok, %{status: "failed", text: text}} = cue_until(ctx, id, &(&1.report == "taken"))
      assert text =~ "has no process"
      for _ <- 1..3, do: settle(ctx)
      assert [_one] = reports(ctx, id)
    end

    # GoneNeverHolds: the end was refused for its session, "the next cue resumes or settles it".
    test "is ended by its parent's plain end, with the parent's message named", ctx do
      ctx = undecided(ctx)
      {id, name} = gone(ctx)
      settle(ctx)
      {:ok, {:queued, mine}} = Mailbox.message(ctx.mailbox, "main", name, "One more thing.")

      assert {:ok, {:stopped, %{report: :unreported, settled: [^mine]}}} = end_it(ctx, name)
      assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
      assert {:ok, %{status: "ended"}} = Mailbox.status(ctx.mailbox, mine)
      assert {:ok, :already_stopped} = end_it(ctx, name)
      assert reports(ctx, id) == []
    end

    # Its last reply is the report, which an end never drops.
    test "gives its report at its parent's end", ctx do
      {id, name} = gone(ctx, [reply("m1", "Done: all green."), turn_end()])

      assert {:ok, {:stopped, :report_taken}} = end_it(ctx, name)

      assert %{status: "finished", report: "taken", text: "Done: all green."} =
               Table.get(ctx.dtable, id)

      assert [%{kind: "reply"}] = reports(ctx, id)
    end

    # NoReplyLost: a read that did not come in time says nothing of a reply. The parent's word that
    # no report is owed ends it all the same.
    test "answers a plain end unknown while its transcript is not read", ctx do
      {id, name} = gone(ctx, [reply("m1", "Done: all green."), turn_end()], false)
      ctx = restart_with(ctx, Keyword.put(ctx.dopts, :read_bound, @subject_read_bound))
      assert {:unknown, {:turn_unread, _why}} = end_it(ctx, name)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

      assert {:ok, {:stopped, :unreported}} = end_it(ctx, name, {:end, :unreported})
      assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
    end

    test "is not ended past another sender's message", ctx do
      ctx = undecided(ctx)
      {id, name} = gone(ctx)
      {:ok, {:queued, other}} = run_ended(ctx, name)
      assert {:refused, {:open, [^other]}} = end_it(ctx, name)
      assert %{status: "running"} = Table.get(ctx.dtable, id)
    end
  end

  defp end_it(ctx, name, how \\ :end) do
    with {:ok, state} <- Delegates.fix_state(ctx.delegates, "main", name),
         :ok <- Delegates.fix_check(how, state),
         do: Delegates.fix(ctx.delegates, "main", name, how, state)
  end

  # Idle, its report delivered to its parent.
  defp finished(ctx) do
    {id, sid} = idle_delegate(ctx, "unit/one")
    %{name: name, brief_uuid: u} = Table.get(ctx.dtable, id)
    settled!(ctx, name)
    lines(transcript_path(ctx, sid), [reply("m1", "Done: all green."), turn_end()])
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    {:ok, %{id: report}} = Mailbox.answer_to(ctx.mailbox, u)
    Mailbox.Table.update(mtable(ctx), report, status: "delivered")
    {id, name}
  end

  # Idle, its brief's turn closed with no reply, and its answer given in a message's turn.
  defp answered(ctx) do
    {id, sid} = idle_delegate(ctx, "unit/one")
    %{name: name} = Table.get(ctx.dtable, id)
    settled!(ctx, name)
    lines(transcript_path(ctx, sid), message_turn())
    settle(ctx)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {id, name}
  end

  defp message_turn, do: [user("Is it green?"), reply("m2", "Green."), turn_end()]

  # As a move that failed on both accounts leaves it: its process gone, its agent row `stopped`, and
  # its worktree removed since. With `read?` false its transcript's reader answers nothing more.
  defp gone(ctx, entries \\ message_turn(), read? \\ true) do
    {id, sid} = idle_delegate(ctx, "unit/one")
    %{name: name} = Table.get(ctx.dtable, id)
    settled!(ctx, name)
    # No cue of the stop comes before the lines are there.
    :ok = :sys.suspend(ctx.delegates)
    lines(transcript_path(ctx, sid), entries)
    assert {:ok, _} = Sessions.stop(ctx.dopts[:sessions], name, press: @press)
    reader = ctx.dopts[:transcripts]
    if read?, do: Transcripts.read(reader), else: :sys.suspend(reader)
    agent = Agents.get(ctx.agents, name)
    assert %{status: "stopped", move: nil, session_id: ^sid} = agent
    File.rm_rf!(agent.cwd)
    if ctx[:told], do: Agent.update(ctx.told, fn _ -> false end)
    :sys.resume(ctx.delegates)
    {id, name}
  end

  # The app's check of the account can't tell, so the settle decides no resume.
  defp undecided(ctx) do
    told = start_supervised!(Supervisor.child_spec({Agent, fn -> true end}, id: :told))

    usable = fn account ->
      if Agent.get(told, & &1),
        do: Accounts.ready(ctx.accounts, account),
        else: {:unknown, :unread}
    end

    dopts = Keyword.put(ctx.dopts, :usable, usable)
    Map.put(restart_with(%{ctx | dopts: dopts}, dopts), :told, told)
  end

  # Another sender's message, which wakes.
  defp run_ended(ctx, name),
    do: Mailbox.notify(ctx.mailbox, name, "A run ended.", key: "run:1", mode: :now)

  defp with_acts(ctx) do
    spec = [db: Path.join(ctx.dir, "acts.db"), start_id: "s1", host: "test", instance: "t"]
    acts = start_supervised!({Acts, spec ++ [clock: ctx.dopts[:clock]]})
    dopts = Keyword.put(ctx.dopts, :acts, acts)
    {restart_with(%{ctx | dopts: dopts}, dopts), acts}
  end

  # The claim a restart of `Delegates` closes as cut, before the row counted the resume.
  defp cut_claim(ctx, acts, id, name) do
    :ok = :sys.suspend(ctx.delegates)
    {:ok, _} = Acts.claim(acts, "delegates:test", name, %{delegate: id, resumes: 0}, :resume)
    {:ok, [_]} = Acts.interrupt(acts, "delegates:test")
    :sys.resume(ctx.delegates)
  end

  # As a start marks its first row: until `sent_at` a settle pass of `Mailbox` leaves it so.
  defp sending(ctx, id) do
    ahead = System.os_time(:millisecond) + 600_000
    Mailbox.Table.update(mtable(ctx), id, status: "sending", via: "stream", sent_at: ahead)
  end

  defp back(ctx, id),
    do: Mailbox.Table.update(mtable(ctx), id, status: "queued", via: nil, sent_at: nil)

  defp mtable(ctx) do
    {:ok, table} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    table
  end

  defp stored(ctx),
    do: Enum.reject(Enum.map(1..30, &Mailbox.Table.get(mtable(ctx), &1)), &is_nil/1)

  defp notices(ctx, key),
    do: Enum.filter(stored(ctx), &String.starts_with?(&1.reply_to || "", key))

  # What its parent was given for the report it owed.
  defp reports(ctx, id) do
    u = Table.get(ctx.dtable, id).brief_uuid
    Enum.filter(stored(ctx), &(&1.reply_to == u))
  end
end
