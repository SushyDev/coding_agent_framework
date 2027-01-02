defmodule CodingAgentFramework.DelegatesInteractiveReadsTest do
  @moduledoc """
  What a settle's step reads, how long it may take, and the reads its rows share.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  @wake "<task-notification>\n<status>completed</status>\n</task-notification>"

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  @subject_row_budget 1_000
  @subject_finished_budget 200
  @subject_read_bound 200
  @subject_end_bound 60_000

  # The running rows of a settle that reads what each grew by.
  @grown 6
  @subject_tell_reserve 1_500

  alias CodingAgentFramework.DelegatesInteractiveSetup
  alias CodingAgentFramework.{Accounts, Delegates, Mailbox}
  alias CodingAgentFramework.{Registry, Sessions, SessionsSetup, Transcripts}
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

  # F-839: a finished delegate's transcript read shares one budget with every other finished
  # row's in a settle, and a process just started knows no read of it, so it shares. One whose
  # session had an event since its last read is read within its whole row budget, so a reply
  # it gave is told as soon as before.
  test "a finished delegate with an event since its last read is read in its whole budget",
       ctx do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    done? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, done?)
    assert {:ok, []} = told_after_read(ctx, path, 0)
    sid = Path.basename(path, ".jsonl")
    # Its session's key: the rest and the read stand on it.
    hook!(ctx, sid)

    # The read all rows share is answered; the row's own, its chunk, never is.
    slow = slow_reader(ctx)
    {:ok, %{failed: []}} = Transcripts.read(slow)
    hold_tail(ctx)

    opts = [
      row_budget: @subject_row_budget,
      finished_budget: @subject_finished_budget,
      end_bound: 86_400_000,
      transcripts: slow
    ]

    {ctx, shared} =
      own_log(fn ->
        ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
        assert %{ms: 60_000} = settle_only(ctx).rests[id]
        ctx
      end)

    assert [_ | _] = given = given(own(shared, ctx.delegates))
    assert Enum.all?(given, &(&1 <= 200))

    hold_tail(ctx)

    {_, whole} =
      own_log(fn ->
        hook!(ctx, sid)
        assert %{ms: 60_000} = settle_only(ctx).rests[id]
      end)

    assert Enum.any?(given(own(whole, ctx.delegates)), &(&1 > 500))
  end

  # F-842: the calls that hand on what a step read had 5 s of their own, outside its budget.
  # They now share a reserve per step. Here `Mailbox` holds a turn's notice past it: the step
  # ends within its budget plus the reserve, an end sent meanwhile is answered, the log line
  # names the call and the rest, and a later settle, which the timer brings, tells it once.
  test "a turn's notice held past the step's reserve ends the step, and is told later once",
       ctx do
    projects = ctx.dopts[:projects]
    projects = %{projects | "app" => %{projects["app"] | cap: 2}}
    ctx = restart_with(ctx, Keyword.put(ctx.dopts, :projects, projects))
    done? = &(&1.status == "finished" and &1.report == "taken")
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    assert {:ok, _} = cue_until(ctx, id, done?)
    {other, other_id} = running(ctx, "unit/two", 1)
    lines(other, [reply("m9", "Done.")])
    assert {:ok, %{name: name, brief_uuid: u}} = cue_until(ctx, other_id, done?)
    assert {:ok, %{status: "delivered"}} = settled(ctx, u)
    parent_takes(ctx, u)

    standin = start_supervised!({DelegatesInteractiveSetup.HeldNotice, {ctx.mailbox, self()}})

    opts = [
      projects: projects,
      mailbox: standin,
      row_budget: @subject_row_budget,
      tell_reserve: @subject_tell_reserve
    ]

    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts ++ [end_bound: 86_400_000]))

    # F-854: the session's last event is read before the turn is there, so no event after the
    # held step ends a rest that step began: it must begin none.
    {:ok, before} = await(fn -> read_at(ctx, id) end)
    hook!(ctx, Path.basename(path, ".jsonl"))

    {:ok, _} =
      await(fn ->
        case read_at(ctx, id) do
          {:ok, ^before} -> :not_yet
          answer -> answer
        end
      end)

    lines(path, [
      user(@wake),
      Map.put(reply("m2", "It passed."), "uuid", "r-own"),
      user("And now?"),
      Map.put(reply("m3", "Other."), "uuid", "r-person")
    ])

    {ms, log} =
      own_log(fn ->
        {:ok, _} =
          await(fn ->
            Transcripts.read(ctx.dopts[:transcripts])
            Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})

            receive do
              {:holding, "turn:test:r-own"} -> {:ok, :held}
            after
              100 -> :not_yet
            end
          end)

        # F-834 (`TurnPlace.tla`'s WriteFirst): the turn is told before the place is written,
        # so with its notice held the place stays where the read began.
        assert place_of(ctx, id).read.offset < File.stat!(path).size

        # The end's state read waits for the held step only.
        {ms, {:ok, state}} =
          :timer.tc(fn -> Delegates.fix_state(ctx.delegates, "main", name) end, :millisecond)

        assert {:ok, :stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
        # The timer's settle tells it: no cue from here on.
        assert {:ok, [_]} = await(fn -> nonempty(turn_notices(ctx)) end)
        ms
      end)

    # The state read waited for no more than what was left of the held step's reserve.
    assert ms < @subject_tell_reserve + scaled(500)
    log = own(log, ctx.delegates)
    assert log =~ "its call mailbox_notify ran out of the"
    line = ~r/row #{id} \(.*\) took (\d+) ms of its 1000 ms budget; .*: (.*)/
    assert [_, took, spent] = Regex.run(line, log)
    assert String.to_integer(took) < 2_500 + scaled(500)
    assert [_, notify] = Regex.run(~r/\Amailbox_notify (\d+) ms, /, spent)
    assert String.to_integer(notify) >= 1_400
    assert spent =~ ~r/, unbounded \d+ ms$/m

    for _ <- 1..3, do: settle(ctx)
    assert [%{reply_to: "key:turn:test:r-own"}] = turn_notices(ctx)
  end

  # F-842: a read that takes nearly all of its step's budget and answers still has its turn told
  # in that step: the telling has a reserve of its own, not what the reads left.
  test "a read that takes nearly all of its step's budget has its turn told in that step", ctx do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    done? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, _} = cue_until(ctx, id, done?)
    slow = slow_reader(ctx)
    {:ok, %{failed: []}} = Transcripts.read(slow)
    opts = [row_budget: scaled(3_000), end_bound: 86_400_000, transcripts: slow]
    ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
    assert [] = settle(ctx).turns |> Map.values() |> Enum.flat_map(&MapSet.to_list/1)

    :ok = :sys.suspend(ctx.delegates)

    lines(path, [
      user(@wake),
      Map.put(reply("m2", "It passed."), "uuid", "r-own"),
      user("And now?"),
      Map.put(reply("m3", "Other."), "uuid", "r-person")
    ])

    {:ok, %{failed: []}} = Transcripts.read(slow)
    held = hold_tail(ctx)
    # An event of its session: the row is read within its whole budget (F-839).
    hook!(ctx, Path.basename(path, ".jsonl"))
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    :ok = :sys.resume(ctx.delegates)

    {_, log} =
      own_log(fn ->
        # The step's chunk is answered a scaled 1,200 ms before the step's end, less what its
        # `tail` took to start; budget and margin alike grow with the host's load.
        {:ok, _} = await(fn -> if File.exists?(held), do: {:ok, held} end)

        receive do
        after
          scaled(3_000) - scaled(1_200) -> :ok
        end

        # Opened for both: a `tail` its step's end cut reads no more, and an open for writing
        # alone would then wait for a reader for ever, past the test's own bound.
        pipe = File.open!(held, [:read, :write, :raw])
        :ok = :file.write(pipe, "\n")
        :sys.get_state(ctx.delegates, scaled(10_000))
        File.close(pipe)
      end)

    refute own(log, ctx.delegates) =~ "ran out of the"
    assert [%{reply_to: "key:turn:test:r-own"}] = turn_notices(ctx)
  end

  # A second reader of the test's transcripts, whose `tail` waits once for each `hold_tail/1`.
  # A finished row's step reads its own chunk with it, in `Delegates`, and nothing else does once
  # this reader has read the files.
  defp slow_reader(ctx) do
    [tail, held] = for f <- ~w(slow-tail held), do: Path.join(ctx.dir, f)

    File.write!(tail, """
    #!/bin/sh
    '#{program!(:mv)}' '#{held}' '#{held}.taken' 2>/dev/null && read -r _ < '#{held}.taken'
    exec '#{program!(:tail)}' "$@"
    """)

    File.chmod!(tail, 0o755)
    opts = [accounts: ["work"], db: Path.join(ctx.dir, "caf.db"), interval: 3_600_000]

    # The reader ends each program at this bound, 10 s by default. A test holds a `tail` for a time
    # that grows with the host's load, so the bound grows too.
    opts = [programs: programs(host(), %{tail: tail}), timeout: scaled(10_000)] ++ opts
    start_supervised!(Supervisor.child_spec({Transcripts, opts}, id: :slow_reader))
  end

  # The next `tail` of `slow_reader/1` waits on a pipe. Answers the pipe's path once it does: a
  # line written there lets it go on. On a loaded host a read's budget may end before its `tail`
  # began: the pipe it did not take then holds the next one.
  defp hold_tail(ctx) do
    held = Path.join(ctx.dir, "held")
    File.rm(held <> ".taken")
    unless File.exists?(held), do: {_, 0} = System.cmd(program!(:mkfifo), [held])
    held <> ".taken"
  end

  # The ms each read that ran out was given, as the log names them.
  defp given(log) do
    for [_, ms] <- Regex.scan(~r/ran out of the (\d+) ms it was given/, log),
        do: String.to_integer(ms)
  end

  # F-758 (`TurnKept.tla`): a running delegate's turn was read from its brief's mark to the end of
  # its transcript at every settle. It is kept while the reader's offset stands.
  test "a running delegate's turn is read again only once its transcript moved", ctx do
    {path, _id} = running(ctx, "unit/one", 1)
    assert {:ok, _} = turn_kept(ctx)

    # A `:deadline` of the row's own may settle among the cues.
    calls = settles(ctx, 3)
    assert Enum.count(calls, &(&1 == :settle)) >= 3
    assert Enum.count(calls, &(&1 == :text)) == 0

    # Counted from before the write: a settle between the write and the cue would keep the turn.
    calls = settles(ctx, 1, fn -> lines(path, [tool_line(2)]) end)
    assert Enum.count(calls, &(&1 == :text)) > 0
    assert Enum.count(settles(ctx, 1), &(&1 == :text)) == 0
  end

  # F-1096 (`TurnKept.tla`'s GoesOn): what a transcript grew by is read once, with the reading's own
  # seam before it, however long the transcript is. Counted in bytes, since a time would measure
  # the host's load.
  test "a running delegate's transcript that grew costs only its new bytes", ctx do
    {path, _id} = running(ctx, "unit/one", 400)
    assert {:ok, _} = turn_kept(ctx)

    for n <- 1..3 do
      size = File.stat!(path).size
      assert size > 150_000
      calls = settles(ctx, 2, fn -> lines(path, [tool_line(1_000 + n)]) end)
      assert text_bytes(calls) == [File.stat!(path).size - size + 64]
    end
  end

  # The same over many rows: each settle reads of each row only what it grew by.
  test "a settle of many grown transcripts reads only their new bytes", ctx do
    ctx = restart_with(ctx, put_in(ctx.dopts, [:projects, "app", :cap], @grown))
    paths = for n <- 1..@grown, do: elem(running(ctx, "unit/g#{n}", 200), 0)
    assert {:ok, _} = turn_kept(ctx, @grown)
    before = Map.new(paths, &{&1, File.stat!(&1).size})

    calls = settles(ctx, 1, fn -> for p <- paths, do: lines(p, [tool_line(1_000)]) end)

    assert Enum.sort(text_bytes(calls)) ==
             Enum.sort(for p <- paths, do: File.stat!(p).size - before[p] + 64)
  end

  # `TurnKept.tla`'s NoPlaceSeam: a file rewritten past the kept reading, which the reader read anew
  # with its table wiped, is read whole. Its offset moved on and its count of rewrites stands, so
  # only the reading's own seam tells it from the file that reading was of.
  test "a transcript rewritten under a wiped reader is read whole, not gone on with", ctx do
    {path, id} = running(ctx, "unit/one", 3)
    assert {:ok, _} = turn_kept(ctx)
    sid = Path.basename(path, ".jsonl")
    size = File.stat!(path).size

    :ok = :sys.suspend(ctx.delegates)
    brief = path |> File.stream!() |> Enum.at(0)
    File.write!(path, brief)
    lines(path, for(n <- 11..20, do: tool_line(n)))

    :sys.replace_state(ctx.dopts[:transcripts], fn state ->
      update_in(state.folds[{"work", sid}].fold, fn _ -> Transcripts.Fold.new() end)
    end)

    {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts], [{"work", sid, path}])
    {:ok, %{rewrites: 0}} = Transcripts.reached(ctx.dopts[:transcripts], "work", sid)
    :ok = :sys.resume(ctx.delegates)

    calls = settles(ctx, 1)
    # The seam's read, which finds another file, then the whole of it.
    assert text_bytes(calls) == [File.stat!(path).size - size + 64, File.stat!(path).size]
    assert %{status: "running"} = Table.get(ctx.dtable, id)
  end

  defp text_bytes(calls), do: for({:bytes, n} <- Enum.reverse(calls), do: n)

  # F-758 (`TurnKept.tla`'s KeepUnfolded): a text read while the reader is blind to a rewrite (a
  # new file at its fold's size) is not of the file the reader folded. It is used, never kept:
  # a later rewrite after a settle's sizing would leave a kept turn in neither file nor fold.
  test "a turn read from a file the reader has not folded is not kept", ctx do
    {path, _id} = running(ctx, "unit/one", 1)
    assert {:ok, _} = turn_kept(ctx)

    :ok = :sys.suspend(ctx.delegates)
    lines(path, [tool_line(2)])
    session = [{"work", Path.basename(path, ".jsonl"), path}]
    {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts], session)
    # The same size, with other bytes where the reader's fold ends.
    File.write!(path, String.replace(File.read!(path), ~s("id":"m2"), ~s("id":"m3")))
    :ok = :sys.resume(ctx.delegates)

    assert Enum.count(settles(ctx, 1), &(&1 == :text)) > 0
    # The next event of its session walks its row again (F-877): a kept turn would not be read.
    hook!(ctx, Path.basename(path, ".jsonl"))
    assert Enum.count(settles(ctx, 1), &(&1 == :text)) > 0
  end

  # Not a gate: `mix test --only measure test/delegates_interactive_test.exs`. One settle with
  # @measured running rows, each with a transcript of about 1 MB after its brief.
  @measured 12
  @tag :measure
  @tag timeout: 1_800_000
  test "one settle with running rows", ctx do
    ctx = restart_with(ctx, put_in(ctx.dopts, [:projects, "app", :cap], @measured))

    for n <- 1..@measured, do: running(ctx, "unit/m#{n}", 2000)

    cue_read(ctx)
    :sys.get_state(ctx.delegates, scaled(600_000))

    # Each settle twice, at the same load: as built, and with nothing kept, as before F-758.
    runs =
      for keep <- [true, false], _ <- 1..5 do
        if not keep, do: :sys.replace_state(ctx.delegates, &%{&1 | own: %{}}, scaled(5_000))
        {us, calls} = :timer.tc(fn -> settles(ctx, 1) end)
        bytes = for {:bytes, n} <- calls, reduce: 0, do: (sum -> sum + n)
        {keep, div(us, 1000), Enum.count(calls, &(&1 == :text)), bytes}
      end

    %{load: load} = read_load!()

    for {keep, label} <- [{true, "kept"}, {false, "nothing kept"}] do
      IO.puts(
        "F-758 measure at load #{load}, one settle with #{@measured} running rows, #{label}: " <>
          Enum.map_join(for({^keep, ms, texts, bytes} <- runs, do: {ms, texts, bytes}), ", ", fn
            {ms, texts, bytes} -> "#{ms} ms (#{texts} texts, #{bytes} bytes)"
          end)
      )
    end
  end

  # Cues until the turns of `n` running delegates are kept (F-758), whichever settle read them.
  defp turn_kept(ctx, n \\ 1) do
    await(fn ->
      cue_read(ctx)
      own = Map.values(:sys.get_state(ctx.delegates, scaled(600_000)).own)
      kept = for %{} = kept <- own, {{:reading, _}, {_, %{turn: %{}}}} <- kept, do: kept
      if length(kept) == n, do: {:ok, kept}
    end)
  end

  # `n` settles, one cue each, and the calls of `settle/1` and `Transcripts.text/5` made since
  # just before `change`.
  defp settles(ctx, n, change \\ fn -> :ok end) do
    session = trace_calls(ctx.delegates, [{Delegates, :settle, 1}])
    returns = [{:_, [], [{:return_trace}]}]
    1 = :trace.function(session, {Transcripts, :text, 5}, returns, [:local])
    change.()

    for _ <- 1..n do
      cue_read(ctx)
      :sys.get_state(ctx.delegates, scaled(600_000))
    end

    trace_over(session, ctx.delegates)
    traced(ctx.delegates, [])
  end

  # F-927 (`model/tla/RowMoves.tla`'s PassReplies, PassFiles, PassMail and StepAct): a settle
  # asks each part once for all the rows it walks, and again only for a row it acts on. Counted
  # by the calls `Delegates` makes, not by time.
  describe "the reads a settle's rows share (F-927)" do
    test "are one a part, for 30 rows that decide nothing", ctx do
      ctx = restart_with(ctx, ctx.dopts ++ [end_bound: 86_400_000])
      made = made_rows(ctx, 30)
      rested!(ctx)
      {asked, walked} = one_settle(ctx, fn -> move_rows(ctx, made) end)
      assert length(walked) == 30

      assert asked[{:transcripts, :read}] == 1
      assert asked[{:registry, :read}] == 1
      assert asked[{:mailbox, :due}] == 1
      refute asked[{:mailbox, :open_to}]
      refute asked[{:mailbox, :answer_to}]
    end

    test "are one a part, and one transcript more for the one of 31 that reports", ctx do
      {id, sid} = idle_delegate(ctx, "unit/one")
      ctx = restart_with(ctx, ctx.dopts ++ [end_bound: 86_400_000])
      made = made_rows(ctx, 30)
      rested!(ctx)

      {asked, walked} =
        one_settle(ctx, fn ->
          move_rows(ctx, made)
          lines(transcript_path(ctx, sid), [reply("m1", "Built.")])
        end)

      assert length(walked) == 31
      assert %{status: "finished", text: "Built."} = Table.get(ctx.dtable, id)
      assert asked[{:transcripts, :read}] == 2
      assert asked[{:registry, :read}] == 1
      assert asked[{:mailbox, :due}] == 1
      refute asked[{:mailbox, :open_to}]
    end

    # PassCut for one row: the read answers, and says which transcript it could not read.
    test "leave owed only the row whose transcript was not read", ctx do
      ctx = restart_with(ctx, ctx.dopts ++ [end_bound: 86_400_000])
      [bad | _] = made = made_rows(ctx, 3)
      rested!(ctx)
      File.chmod!(bad.path, 0)
      on_exit(fn -> File.chmod(bad.path, 0o644) end)
      {_asked, walked} = one_settle(ctx, fn -> move_rows(ctx, made) end)
      assert length(walked) == 3
      %{owed: owed, shared: nil} = state_of(ctx.delegates)
      assert for(m <- made, MapSet.member?(owed, {:row, m.id}), do: m.id) == [bad.id]

      # Its rest over, the next settle reads it anew.
      File.chmod!(bad.path, 0o644)
      Agent.update(ctx.clock, &(&1 + 60_000))
      {asked, walked} = one_settle(ctx, fn -> :ok end)
      assert walked == [bad.id]
      assert asked[{:transcripts, :read}] == 1
      refute MapSet.member?(state_of(ctx.delegates).owed, {:row, bad.id})
    end

    # PassCut for the part: no answer at all, once, twice and a third time.
    test "leave all their rows owed when a part does not answer, and say so once", ctx do
      ctx =
        restart_with(ctx, ctx.dopts ++ [read_bound: @subject_read_bound, end_bound: 86_400_000])

      made = made_rows(ctx, 3)
      rested!(ctx)
      reader = GenServer.whereis(ctx.dopts[:transcripts])
      :ok = :sys.suspend(reader)
      on_exit(fn -> if Process.alive?(reader), do: :sys.resume(reader) end)

      logs =
        for _ <- 1..3 do
          {s, log} =
            own_log(fn ->
              move_rows(ctx, made)
              settle_only(ctx)
            end)

          for m <- made, do: assert(MapSet.member?(s.owed, {:row, m.id}))
          assert is_integer(s.again_at)
          # Past any rest a cut read began.
          Agent.update(ctx.clock, &(&1 + 300_000))
          own(log, ctx.delegates) =~ "the transcripts was not answered twice in a row"
        end

      assert logs == [false, true, false]
    end

    # A row the settle's budget did not reach keeps nothing of what that settle shared.
    test "are made anew for a row the last settle did not reach", ctx do
      ctx = restart_with(ctx, ctx.dopts ++ [finished_budget: 0, end_bound: 86_400_000])
      made = made_rows(ctx, 3)

      for _ <- 1..2 do
        {asked, walked} = one_settle(ctx, fn -> move_rows(ctx, made) end)
        assert length(walked) == 3
        assert asked[{:transcripts, :read}] == 1
        s = state_of(ctx.delegates)
        assert s.shared == nil
        for m <- made, do: assert(MapSet.member?(s.owed, {:row, m.id}))
      end
    end

    # TrustReply: the turn goes on after its reply was read, and the session file says idle.
    test "do not report a turn that went on after them", ctx do
      alias DelegatesInteractiveSetup.Hold
      registry = start_supervised!({Hold, {ctx.registry, self()}})
      ctx = restart_with(ctx, Keyword.put(ctx.dopts, :registry, registry))
      {id, sid} = idle_delegate(ctx, "unit/one")
      still!(ctx)
      path = transcript_path(ctx, sid)
      lines(path, [reply("m1", "I look first.")])
      {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts])
      :ok = Hold.arm(registry, &(&1 == :read))
      Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
      assert_receive {:holding, :read}, scaled(10_000)
      lines(path, [tool_line(2), reply("m3", "Built.")])
      :ok = Hold.release(registry)

      assert %{owed: owed} = state_of(ctx.delegates)
      assert MapSet.member?(owed, {:row, id})
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
      assert {:ok, %{text: "Built."}} = cue_until(ctx, id, &(&1.status == "finished"))
    end

    # TrustGone: the shared read found no place of the transcript, and the second look has no
    # answer. Both were nil once, so the process gone was settled on a reply no look confirmed.
    test "do not settle a process gone when the second look has no answer", ctx do
      {path, id} = running(ctx, "unit/one", 1)
      %{name: name} = Table.get(ctx.dtable, id)
      settled!(ctx, name)
      :ok = :sys.suspend(ctx.delegates)
      lines(path, [reply("m9", "Done.")])
      assert {:ok, _} = Sessions.stop(ctx.dopts[:sessions], name, press: @press)

      lost = start_supervised!({DelegatesInteractiveSetup.PlaceLost, ctx.dopts[:transcripts]})
      ctx = restart_with(ctx, Keyword.put(ctx.dopts, :transcripts, lost))
      assert %{owed: owed} = :sys.get_state(ctx.delegates, scaled(20_000))
      assert %{table: nil} = state_of(lost)
      assert MapSet.member?(owed, {:row, id})
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

      # A look that answers settles it.
      ctx = restart_with(ctx, ctx.dopts)
      assert {:ok, %{text: "Done."}} = cue_until(ctx, id, &(&1.status == "finished"))
    end

    # EndFromPass: a message stored after the shared read of `Mailbox` keeps its delegate.
    test "do not end a delegate a message came to after them", ctx do
      alias DelegatesInteractiveSetup.Hold
      {_path, id} = finished_taken(ctx)
      %{name: name, brief_uuid: u} = Table.get(ctx.dtable, id)
      # Only a delegate whose report was delivered is quiet.
      assert {:ok, %{status: "delivered"}} = settled(ctx, u)
      parent_takes(ctx, u)
      registry = start_supervised!({Hold, {ctx.registry, self()}})
      opts = [registry: registry, end_bound: @subject_end_bound]
      ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
      {:ok, _} = await(fn -> if settle(ctx).quiet[id], do: {:ok, :quiet} end)

      Agent.update(ctx.clock, &(&1 + 60_000))
      :ok = Hold.arm(registry, &(&1 == :read))
      Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
      assert_receive {:holding, :read}, scaled(10_000)
      # The next read of the session files is the end's own, after the settle's of `Mailbox`.
      :ok = Hold.arm(registry, &(&1 == :read))
      :ok = Hold.release(registry)
      assert_receive {:holding, :read}, scaled(10_000)
      assert {:ok, _} = Mailbox.message(ctx.mailbox, "main", name, "One thing more.")
      :ok = Hold.release(registry)

      refute Map.has_key?(state_of(ctx.delegates).quiet, id)
      assert Agents.get(ctx.agents, name).status == "running"
    end

    test "ask for a waiting row's open runs at most once a rest", ctx do
      {id, name, _u, path} = open_turn(ctx)
      sid = Path.basename(path, ".jsonl")

      runs =
        start_supervised!(
          {DelegatesInteractiveSetup.Waits, {self(), {:ok, %{open: [], ended: nil}}}}
        )

      asks = &DelegatesInteractiveSetup.Waits.agent(runs, &1, &2)
      ctx = restart_with(ctx, ctx.dopts ++ [runs: asks])

      # A new process asks at its first step of the row, and then not at each.
      {:ok, _} = await(fn -> if settle(ctx).open_work[id], do: {:ok, true} end)
      assert_received {:asked, ^name}

      for ms <- [0, 30_000, 29_999] do
        Agent.update(ctx.clock, &(&1 + ms))
        hook!(ctx, sid)
        settle(ctx)
      end

      refute_received {:asked, ^name}

      Agent.update(ctx.clock, &(&1 + 1))
      hook!(ctx, sid)
      settle(ctx)
      assert_received {:asked, ^name}
      refute_received {:asked, ^name}
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    end
  end

  # `n` finished interactive delegates whose reports were taken and whose processes read as
  # running, each with a transcript of its brief's turn, written as such ones leave them.
  defp made_rows(ctx, n) do
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    base = %{host: "test", kind: "delegate", parent: "main", project: "app", role: "parent"}
    base = Map.merge(base, %{account: "work", cwd: ctx.dir, deadline: 0})

    for i <- 1..n do
      name = "app-made-#{i}"
      sid = "00000000-0000-4000-9000-#{String.pad_leading("#{i}", 12, "0")}"
      agent = Map.merge(base, %{name: name, session_id: sid, socket: name})
      agent_id = Sessions.Table.starting(ctx.table, agent)
      :ok = Sessions.Table.update(ctx.table, agent_id, status: "running")

      uuid = CodingAgentFramework.Stream.uuid()
      row = %{host: "test", name: name, branch: "unit/x", model: "opus", brief_uuid: uuid}
      id = Table.starting(ctx.dtable, Map.put(row, :deadline, 0))
      :ok = Table.update(ctx.dtable, id, status: "finished", report: "taken", text: "Done.")

      {:ok, path} = Transcripts.path(dir, ctx.dir, sid)
      lines(path, [user("Look.\n\n[delivery #{uuid}]"), reply("m1", "Done.")])
      %{id: id, path: path}
    end
  end

  # Another writer changed each of these rows, so the next settle walks them.
  defp move_rows(ctx, made) do
    moved = "moved #{System.unique_integer([:positive])}"
    for m <- made, do: :ok = Table.update(ctx.dtable, m.id, reason: moved)
  end

  # The first settle after `change`: what it asked of the readers and `Mailbox`, counted by the
  # part and the request, and the rows it walked. A trace session of its own, as other files'
  # tests trace too.
  defp one_settle(ctx, change) do
    pid = ctx.delegates
    :ok = :sys.suspend(pid)
    change.()
    Transcripts.read(ctx.dopts[:transcripts])
    Registry.read(ctx.registry)
    returns = [{:_, [], [{:return_trace}]}]
    session = :trace.session_create(:one_settle, self(), [])
    1 = :trace.process(session, pid, true, [:call])
    1 = :trace.function(session, {GenServer, :call, 3}, true, [:local])
    1 = :trace.function(session, {Delegates, :settle, 1}, returns, [:local])
    1 = :trace.function(session, {Delegates, :settle_row, 3}, true, [:local])
    Delegates.cue(pid, %{topic: "transcripts:test:work"})
    :ok = :sys.resume(pid)
    :sys.get_state(pid, scaled(20_000))
    ref = :trace.delivered(session, pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
    :trace.session_destroy(session)

    parts = %{ctx.dopts[:transcripts] => :transcripts, ctx.registry => :registry}
    parts = Map.put(parts, ctx.mailbox, :mailbox)
    calls = first_settle([])

    asked =
      for {GenServer, :call, [server, request, _]} <- calls,
          part = parts[server],
          do: {part, request_name(request)}

    rows = for {Delegates, :settle_row, [_s, row, _agent]} <- calls, do: row.id
    {Enum.frequencies(asked), Enum.uniq(rows)}
  end

  defp request_name({:by, _deadline, request}), do: request_name(request)

  defp request_name(request) when is_tuple(request), do: elem(request, 0)

  defp request_name(request), do: request

  # The calls up to the first settle's end; those after it are taken from the mailbox too.
  defp first_settle(calls) do
    receive do
      {:trace, _, :call, mfa} -> first_settle([mfa | calls])
      {:trace, _, :return_from, {Delegates, :settle, 1}, _} -> traced([]) && calls
    after
      0 -> flunk("no settle ended")
    end
  end

  # As `still!/1`, with no read that ran out on the way left behind: such a one lets its row
  # rest, and a resting row's next step asks no transcript.
  defp rested!(ctx) do
    {:ok, _} =
      await(
        fn ->
          Agent.update(ctx.clock, &(&1 + 300_000))

          case steps(ctx, "transcripts:test:work") do
            {[], %{rests: rests, silent: silent}} when rests == %{} and silent == %{} ->
              {:ok, :rested}

            {ids, s} ->
              {:not_yet, ids, s.rests, s.silent}
          end
        end,
        scaled(60_000)
      )
  end

  # The session state a settle last read row `id`'s later turns at.
  defp read_at(ctx, id) do
    case settle(ctx).reads[id] do
      %{key: key} when key != nil -> {:ok, key}
      _ -> :not_yet
    end
  end
end
