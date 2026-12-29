defmodule CodingAgentFramework.DelegatesInteractiveWordTest do
  @moduledoc """
  The answer to a message it took, and the word that tells its parent of the work's end.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  @wake "<task-notification>\n<status>completed</status>\n</task-notification>"

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.DelegatesInteractiveSetup
  alias CodingAgentFramework.{Accounts, Delegates, Mailbox}
  alias CodingAgentFramework.WaiterStandIn
  alias CodingAgentFramework.{Registry, Sessions, SessionsSetup, Transcripts}
  alias CodingAgentFramework.Transcripts.Fold
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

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
    # F-1033: its parent asks nothing of it, and the end of that work is told by the word.
    assert reply_wake(ctx, m) == 2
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
    assert reply_wake(ctx, m) == 1
    {:ok, _} = await(fn -> settled_word(ctx, w, m) end)
    lines(w.path, [user(@wake), Map.put(reply("m3", "Cleaned up."), "uuid", "r-own"), turn_end()])
    assert [%{wake: 0, reply_to: "key:turn:test:r-own"}] = heard(ctx, w)
  end

  # `Break_Owed_OverRun` and `Break_Owed_OverUntold`: either brings it another turn.
  test "a word waits for an open run, and for the end it is still to be told", ctx do
    none = {:ok, %{open: [], ended: nil}}
    runs = start_supervised!({DelegatesInteractiveSetup.Waits, {self(), none}})
    ends = start_supervised!({Agent, fn -> [] end}, id: :run_ends)
    opts = [runs: &DelegatesInteractiveSetup.Waits.agent(runs, &1, &2)]
    opts = opts ++ [run_ends: fn _name, _ms -> {:ok, Agent.get(ends, & &1)} end]
    w = with_waiter(%{ctx | dopts: ctx.dopts ++ opts})
    # From here on: its report waits for a run as well (F-960).
    DelegatesInteractiveSetup.Waits.set(runs, {:ok, %{open: ["run-1"], ended: nil}})
    Agent.update(ends, fn _ -> ["run-1"] end)
    went_on(ctx, w)
    assert framework(ctx) == []

    DelegatesInteractiveSetup.Waits.set(runs, none)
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
    alias DelegatesInteractiveSetup.Hold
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

  defp reply_wake(ctx, m) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    Mailbox.Table.answer(mtable, Mailbox.Table.get(mtable, m).uuid).wake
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

  defp after_walk(ctx, w, read) do
    walk(ctx, w)
    read.()
  end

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
end
