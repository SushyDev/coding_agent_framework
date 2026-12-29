defmodule CodingAgentFramework.DelegatesInteractiveFinishedTest do
  @moduledoc """
  How a finished delegate's transcript is read on, from its place, and its own turns told once.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  @wake "<task-notification>\n<status>completed</status>\n</task-notification>"

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  @subject_read_bound 1_000
  @subject_row_budget 1_000
  @subject_end_bound 1_000

  alias CodingAgentFramework.{Accounts, Acts, Delegates, Holder, Mailbox}
  alias CodingAgentFramework.ScreenStandIn
  alias CodingAgentFramework.{Sessions, SessionsSetup, Transcripts}
  alias CodingAgentFramework.Transcripts.Fold
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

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
    session = trace_calls(ctx.delegates, [{Delegates, :settle, 1}, {Transcripts, :text, 5}])

    :ok = :sys.suspend(ctx.delegates)
    for _ <- 1..50, do: Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    :ok = :sys.resume(ctx.delegates)
    state_of(ctx.delegates)
    trace_over(session, ctx.delegates)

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
    opts = [
      read_bound: @subject_read_bound,
      row_budget: @subject_row_budget,
      end_bound: 86_400_000
    ]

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

    opts = [
      chunk: 400,
      read_bound: @subject_read_bound,
      row_budget: @subject_row_budget,
      end_bound: 86_400_000
    ]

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
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, acts: acts, end_bound: @subject_end_bound))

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

  # Turns of its own, each begun by a background command's notification, with a reply.
  defp own_turns(range) do
    wake = "<task-notification>\n<status>completed</status>\n</task-notification>"

    Enum.flat_map(
      range,
      &[user(wake), Map.put(reply("m2#{&1}", "Pass #{&1}."), "uuid", "o#{&1}")]
    )
  end

  # From now, the offsets this `Delegates` reads chunks from; the function answers them so far.
  defp trace_chunks(ctx) do
    session = trace_calls(ctx.delegates, [{Transcripts, :chunk, 4}])
    on_exit(fn -> :trace.session_destroy(session) end)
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
end
