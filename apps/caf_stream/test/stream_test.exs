defmodule CodingAgentFramework.StreamTest do
  @moduledoc """
  `Stream` against a stand-in for headless Claude Code (`CodingAgentFramework.HeadlessStandIn`),
  held by real dtach through `ClaudeCLI`'s wrapper, in this test's own directory. Each test
  waits on what the stand-in writes to its log, read through `Stream.read/2`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{ClaudeCLI, HeadlessStandIn, Holder, Host, Store, Stream}
  alias CodingAgentFramework.Accounts.Account

  @subject_write_deadline 2_000
  @subject_read_cut 3_000
  alias CodingAgentFramework.Stream.{Fold, Interrupt, Line, Table}

  doctest Stream
  doctest Line
  doctest Fold
  doctest Table

  setup do
    dir = test_dir()
    {:ok, holder} = Holder.new(programs(), dir, timeout: scaled(5_000))
    {:ok, procs} = Holder.Process.new(programs(), holder)
    stand_in = HeadlessStandIn.write!(dir)
    on_exit(fn -> end_recorded(dir) end)
    ctx = %{dir: dir, holder: holder, procs: procs, stand_in: stand_in}
    ctx = Map.put(ctx, :db, Path.join(dir, "s.db"))
    {:ok, Map.put(ctx, :stream, start!(ctx))}
  end

  test "a message written after a result is replayed and settled", ctx do
    s = hold!(ctx, "d1")
    # Claude Code 2.1.322 writes its init only after it read a line (F-152): none yet.
    assert %{session_id: nil, idle: true} = row!(ctx, s, &(&1.session == "d1"))

    {:ok, %{uuid: u1}} = Stream.write(s, "d1", {:message, "first"})
    assert {:refused, :turn_running} = Stream.write(s, "d1", {:message, "early"})

    assert %{idle: true, session_id: "d1"} =
             row!(ctx, s, &(&1.messages[u1].state == :delivered and &1.idle))

    {:ok, %{uuid: u2}} = Stream.write(s, "d1", {:message, "second"})

    assert %{last_result: %{user_message_uuids: [^u2]}} =
             row!(ctx, s, &(&1.messages[u2].state == :delivered and &1.idle))

    assert %{rate_limit: %{"status" => "allowed"}} = row!(ctx, s, & &1.idle)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u1}", "message #{u2}"]
  end

  test "a write while no delegate reads is refused within its deadline", ctx do
    {:ok, _} = Stream.follow(ctx.stream, "d2", "d2", "/none")
    started = System.monotonic_time(:millisecond)

    assert {:refused, {:not_live, :absent}} =
             Stream.write(ctx.stream, "d2", {:message, "hi"}, timeout: @subject_write_deadline)

    assert System.monotonic_time(:millisecond) - started < @subject_write_deadline

    s = hold!(ctx, "d3")
    assert {:ok, _} = Stream.end_session(s, "d3")
    # Once an end is marked, a message is refused, before its exit is seen (new-5).
    assert {:refused, :ending} = Stream.write(s, "d3", {:message, "after the end"})
    assert %{gone: true} = row!(ctx, s, & &1.gone)
    assert {:refused, :gone} = Stream.write(s, "d3", {:message, "late"})
    assert HeadlessStandIn.taken(ctx.dir) == ["end"]
  end

  test "a restart after the claim, or after the mark, settles once from the log", ctx do
    s = hold!(ctx, "d4")
    {:ok, %{uuid: u1}} = Stream.write(s, "d4", {:message, "before the restart"})
    :ok = GenServer.stop(s)
    s = start!(ctx)
    row!(ctx, s, &(&1.messages[u1].state == :delivered and &1.idle))

    # A Stream that died between Mark and Claim left this row; the next run claims it.
    :ok = GenServer.stop(s)
    {:ok, db} = Table.open(ctx.db)
    %{"d4" => d} = Table.delegates(db, "test")
    {:ok, line} = Line.encode({:message, "u-marked", "marked only"})

    Table.write(
      db,
      "test",
      [{"d4", %{d | fold: Fold.mark(d.fold, {:message, "u-marked", ""}, line, 0)}}],
      nil
    )

    s = start!(ctx)
    row!(ctx, s, &(&1.messages["u-marked"].state == :delivered and &1.lines == %{}))

    :ok = GenServer.stop(s)
    s = start!(ctx)
    row!(ctx, s, & &1.idle)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u1}", "message u-marked"]
  end

  # Stream.tla: a claim that ended at its bound changed nothing, and the line is claimed later. A
  # process that waits for its first line prints nothing, so only `Stream`'s own timer looks again.
  test "a line whose process opens its FIFO after the write's bound goes in by the timer", ctx do
    :ok = GenServer.stop(ctx.stream)
    s = start!(ctx, interval: 50)
    gate = Path.join(ctx.dir, "gate")
    {_, 0} = System.cmd(program!(:mkfifo), [gate])
    {:ok, %{dir: dir, fifo: fifo}} = Stream.follow(s, "g1", "g1", "/none")
    %{argv: argv, env: env} = stand_in(ctx, session_id: "g1")
    slow = [program!(:sh), "-c", ~S(read _ < "$1"; shift; exec "$@"), "sh", gate]
    argv = slow ++ ClaudeCLI.wrapper(wrap(), dir, fifo, argv)
    {:ok, _} = Holder.Process.hold(ctx.procs, "g1", argv, env: env)
    {:ok, :seen} = Stream.held(s, "g1")

    # On a loaded host the write's own deadline may come before the claim's last look. Both say the
    # same of the line: its file is still there, and nothing went in.
    assert {:unknown, why} = Stream.write(s, "g1", {:message, "u1", "hi"}, timeout: scaled(1_000))
    assert why == :pipe_not_open or match?({:timeout, _}, why)

    assert File.exists?(Path.join([dir, "out", "u1.0.json"]))
    assert HeadlessStandIn.taken(ctx.dir) == []

    File.write!(gate, "go\n")

    {:ok, _} =
      await(fn ->
        {:ok, %{rows: rows}} = Stream.rows(s)

        case Enum.find(rows, &(&1.session == "g1")) do
          %{messages: %{"u1" => %{state: :delivered}}, idle: true} = row -> {:ok, row}
          row -> {:waiting, row}
        end
      end)

    assert HeadlessStandIn.taken(ctx.dir) == ["message u1"]
  end

  # F-1024: Linux takes at most 131,072 bytes in one argument of a program, and a message's line may
  # have 262,144.
  test "a message longer than one argument of a program goes in", ctx do
    s = hold!(ctx, "l1")
    {:ok, empty} = Line.encode({:message, Stream.uuid(), ""})

    sent =
      for size <- [150_000, 262_144 - byte_size(empty)] do
        text = String.duplicate("x", size)
        assert {:ok, %{uuid: u}} = Stream.write(s, "l1", {:message, text})
        row!(ctx, s, &(&1.messages[u].state == :delivered and &1.idle))
        "message #{u}"
      end

    assert HeadlessStandIn.taken(ctx.dir) == sent
  end

  # A folder that takes no new file stands for a full disk. The line stays marked, and each read
  # tries again (Stream.tla's Claim, which comes later).
  test "an answer whose file can't be written goes in later, once", ctx do
    {s, req, out} = asked!(ctx, "f1")
    File.chmod!(out, 0o500)
    assert Stream.write(s, "f1", {:answer, req, :allow}) == {:unknown, {:spool, :eacces}}
    row!(ctx, s, &(&1.requests[req].state == :answering))
    File.chmod!(out, 0o700)

    row!(ctx, s, &(&1.requests[req].state == :answered and &1.idle))
    {:ok, _} = Stream.read(s)
    assert ["message " <> _, "answer " <> ^req] = HeadlessStandIn.taken(ctx.dir)
  end

  # Stream.tla's AnswerClaimed: only while the request's answer is under way.
  test "an answer that waits for its file never goes in once its request is canceled", ctx do
    {s, req, out} = asked!(ctx, "f2")
    File.chmod!(out, 0o500)
    assert Stream.write(s, "f2", {:answer, req, :allow}) == {:unknown, {:spool, :eacces}}

    cancel = JSON.encode!(%{type: "control_cancel_request", request_id: req})
    File.write!(Path.join(Stream.dir(ctx.dir, "f2"), "events.jsonl"), cancel <> "\n", [:append])
    File.chmod!(out, 0o700)

    assert row!(ctx, s, &(&1.requests[req].state == :canceled)).lines == %{}
    {:ok, _} = Stream.read(s)
    assert ["message " <> _] = HeadlessStandIn.taken(ctx.dir)
  end

  test "an end whose file can't be written goes in later", ctx do
    s = hold!(ctx, "f6")
    out = Path.join(Stream.dir(ctx.dir, "f6"), "out")
    File.chmod!(out, 0o500)
    assert Stream.end_session(s, "f6") == {:unknown, {:spool, :eacces}}
    assert Stream.write(s, "f6", {:message, "hi"}) == {:refused, :ending}
    refute row!(ctx, s, & &1.ending).gone
    File.chmod!(out, 0o700)
    row!(ctx, s, & &1.gone)
  end

  test "a message whose file can't be written is taken back once there is room", ctx do
    s = hold!(ctx, "f7")
    out = Path.join(Stream.dir(ctx.dir, "f7"), "out")
    File.chmod!(out, 0o500)
    assert Stream.write(s, "f7", {:message, "u1", "hi"}) == {:unknown, {:spool, :eacces}}
    assert {:unknown, {:sh, _, _}} = Stream.take_back(s, "f7", "u1")
    row!(ctx, s, &(&1.messages["u1"].state == :writing))

    File.chmod!(out, 0o700)
    assert Stream.take_back(s, "f7", "u1") == {:ok, :back}
    row = row!(ctx, s, &(&1.messages["u1"].state == :undelivered))
    assert row.lines == %{}
    assert HeadlessStandIn.taken(ctx.dir) == []
  end

  test "a marked line whose file two reads can't write goes in at the third, once", ctx do
    s = marked!(ctx, "f3", "hi")
    out = Path.join(Stream.dir(ctx.dir, "f3"), "out")
    File.chmod!(out, 0o500)

    log = capture_log(fn -> for _ <- 1..2, do: {:ok, _} = Stream.read(s) end)
    assert [_, _] = String.split(log, "line u1 to f3 waits: its file can't be written (:eacces)")
    assert HeadlessStandIn.taken(ctx.dir) == []

    File.chmod!(out, 0o700)

    log =
      capture_log(fn -> row!(ctx, s, &(&1.messages["u1"].state == :delivered and &1.idle)) end)

    assert [_, _] = String.split(log, "line u1 to f3, whose file could not be written, went in")
    assert HeadlessStandIn.taken(ctx.dir) == ["message u1"]
  end

  # The build before F-1024 marked such a line, and could not write its file.
  test "a long line the build before left marked goes in at the next read, once", ctx do
    s = marked!(ctx, "f4", String.duplicate("x", 150_000))
    row!(ctx, s, &(&1.messages["u1"].state == :delivered and &1.idle))
    {:ok, _} = Stream.read(s)
    assert HeadlessStandIn.taken(ctx.dir) == ["message u1"]
  end

  test "a long line left marked by a process that is gone is sent again, and goes in once", ctx do
    text = String.duplicate("x", 150_000)
    s = marked!(ctx, "f5", text)
    kill_held!(ctx, "f5")
    row!(ctx, s, & &1.gone)
    assert %{messages: %{"u1" => %{state: :undelivered}}, lines: lines} = row!(ctx, s, & &1.gone)
    assert lines == %{}

    :ok = GenServer.stop(s)
    s = hold!(%{ctx | stream: start!(ctx)}, "f5")
    assert {:ok, _} = Stream.write(s, "f5", {:message, "u1", text})
    row!(ctx, s, &(&1.messages["u1"].state == :delivered and &1.idle))
    assert HeadlessStandIn.taken(ctx.dir) == ["message u1"]
  end

  # Stream.tla's StaleMark: a store that was lost, or a folder used again.
  test "a follow removes the mark an earlier FIFO of that name left", ctx do
    dir = Stream.dir(ctx.dir, "m1")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "in.0.open"), "")
    {:ok, %{fifo: fifo}} = Stream.follow(ctx.stream, "m1", "m1", "/none")
    assert fifo == Path.join(dir, "in.0")
    refute File.exists?(fifo <> ".open")
  end

  test "a line the release before spooled goes in to its process, which left no mark", ctx do
    s = hold!(ctx, "o1")
    :ok = GenServer.stop(s)
    {:ok, db} = Table.open(ctx.db)
    %{"o1" => d} = Table.delegates(db, "test")
    {:ok, line} = Line.encode({:message, "u1", "hi"})
    fold = Fold.mark(%{d.fold | marks: false}, {:message, "u1", "hi"}, line, 0)
    Table.write(db, "test", [{"o1", %{d | fold: Fold.phase(fold, "u1", :spooled)}}], nil)
    dir = Stream.dir(ctx.dir, "o1")
    File.write!(Path.join([dir, "out", "u1.json"]), line)
    # Its socket is live before the wrapper has opened the FIFO.
    mark = Path.join(dir, "in.0.open")
    {:ok, :open} = await(fn -> if File.exists?(mark), do: {:ok, :open}, else: :waiting end)
    File.rm!(mark)

    s = start!(ctx)
    row!(ctx, s, &(&1.messages["u1"].state == :delivered and &1.idle))
    {:ok, %{uuid: u2}} = Stream.write(s, "o1", {:message, "second"})
    row!(ctx, s, &(&1.messages[u2].state == :delivered and &1.idle))
    assert HeadlessStandIn.taken(ctx.dir) == ["message u1", "message #{u2}"]
  end

  # F-891, StreamLink.tla's rule 5: `Stream` died after the rename and before it saved the row.
  test "a restart after a take-back's rename writes nothing and reads the message back", ctx do
    s = hold!(ctx, "b1")
    :ok = GenServer.stop(s)
    {:ok, db} = Table.open(ctx.db)
    %{"b1" => d} = Table.delegates(db, "test")
    {:ok, line} = Line.encode({:message, "u1", "hi"})
    fold = Fold.mark(d.fold, {:message, "u1", "hi"}, line, 0) |> Fold.phase("u1", :spooled)
    Table.write(db, "test", [{"b1", %{d | fold: fold}}], nil)
    File.write!(Path.join([ctx.dir, "streams", "b1", "out", "u1.0.json.back"]), line)

    s = start!(ctx)
    row!(ctx, s, &(&1.messages["u1"].state == :undelivered and &1.lines == %{}))
    assert Stream.take_back(s, "b1", "u1") == {:ok, :back}
    assert HeadlessStandIn.taken(ctx.dir) == []
  end

  # F-221: without `--permission-prompt-tool stdio`, the pinned Claude Code denies what would
  # prompt and sends no `can_use_tool`, so nothing reaches the inbox. The stand-in does the same,
  # so a launch that loses the flag fails here.
  test "without the stdio prompt tool, a permission is denied and none is held", ctx do
    %{argv: argv} = launch = stand_in(ctx, session_id: "d9")

    assert ["--permission-prompt-tool", "stdio"] ==
             argv -- (argv -- ["--permission-prompt-tool", "stdio"])

    s = hold!(ctx, "d9", %{launch | argv: argv -- ["--permission-prompt-tool", "stdio"]})
    {:ok, %{uuid: u}} = Stream.write(s, "d9", {:message, "ask once"})
    row = row!(ctx, s, &(&1.idle and &1.messages[u] != nil))
    assert row.requests == %{}

    {:ok, %{bytes: bytes}} = Stream.log(s, "d9", 0)
    assert bytes =~ ~s("subtype":"permission_denied")
    refute bytes =~ "can_use_tool"
  end

  test "a permission request is answered once, by its id; an interrupt cancels one", ctx do
    s = hold!(ctx, "d5")
    {:ok, %{uuid: u}} = Stream.write(s, "d5", {:message, "ask once"})
    req = "req-" <> u

    assert %{tool_name: "Bash", state: :held} =
             row!(ctx, s, &(&1.requests[req] != nil)).requests[req]

    assert {:refused, :no_request} = Stream.write(s, "d5", {:answer, "req-other", :allow})
    assert {:refused, {:bad, :label}} = Stream.answer(s, "d5", req, "maybe")
    assert {:ok, _} = Stream.answer(s, "d5", req, "deny")
    assert {:refused, {:request, :answering}} = Stream.write(s, "d5", {:answer, req, :allow})
    row!(ctx, s, &(&1.requests[req].state == :answered and &1.idle))
    assert {:refused, {:request, :answered}} = Stream.write(s, "d5", {:answer, req, :allow})

    {:ok, %{uuid: u2}} = Stream.write(s, "d5", {:message, "ask again"})
    row!(ctx, s, &(&1.requests["req-" <> u2] != nil))
    assert {:ok, _} = Stream.interrupt(s, "d5")
    row!(ctx, s, &(&1.requests["req-" <> u2].state == :canceled and &1.idle))

    assert HeadlessStandIn.taken(ctx.dir) == [
             "message #{u}",
             "answer #{req}",
             "message #{u2}",
             "interrupt"
           ]
  end

  test "a partial last line is read only once whole", ctx do
    s = hold!(ctx, "d6")
    {:ok, %{uuid: u}} = Stream.write(s, "d6", {:message, "half a line"})
    row = row!(ctx, s, &(&1.messages[u].state == :delivered and &1.idle))
    log = File.read!(Path.join([ctx.dir, "streams", "d6", "events.jsonl"]))

    assert row.offset < byte_size(log) and
             binary_part(log, row.offset, byte_size(log) - row.offset) =~ ~r/\A[^\n]+\z/

    {:ok, %{uuid: u2}} = Stream.write(s, "d6", {:message, "next"})
    after_ = row!(ctx, s, &(&1.messages[u2].state == :delivered and &1.idle))
    # The finished line, the replay, assistant, rate limit and result: each once, none broken.
    assert {after_.events - row.events, after_.problems} == {5, 0}
  end

  test "a message found undelivered goes again, first, to the resumed process's own FIFO",
       ctx do
    # A process that never reads its stdin: the line waits in its pipe and dies with it, during
    # the turn the write started (new-6).
    deaf = %{stand_in(ctx, session_id: "r1") | argv: [program!(:sleep), "#{stand_in_idle()}"]}
    s = hold!(ctx, "r1", deaf)
    {:ok, %{uuid: u}} = Stream.write(s, "r1", {:message, "lost"})
    kill_held!(ctx, "r1")
    assert %{idle: false} = gone = row!(ctx, s, &(&1.session == "r1" and &1.gone))
    assert gone.messages[u].state == :undelivered

    # A claim command left waiting at the exit, on the old FIFO (new-1).
    in0 = Path.join([ctx.dir, "streams", "r1", "in.0"])
    {:ok, stale} = Line.encode({:message, "stale", "from before the exit"})
    on_exit(fn -> System.cmd(program!(:sh), ["-c", ~S(exec 3<>"$1"), "sh", in0]) end)

    waiting =
      Task.async(fn ->
        System.cmd(program!(:sh), ["-c", ~S(printf '%s' "$1" > "$2"), "sh", stale, in0])
      end)

    hold!(ctx, "r1", stand_in(ctx, resume: "r1"))
    assert File.exists?(Path.join([ctx.dir, "streams", "r1", "in.1"]))

    # The undelivered one goes first, under its own uuid; an end waits for it (new-5).
    assert {:refused, {:undelivered, ^u}} = Stream.write(s, "r1", {:message, "other"})
    assert {:refused, {:undelivered, ^u}} = Stream.end_session(s, "r1")
    assert {:ok, %{uuid: ^u}} = Stream.write(s, "r1", {:message, u, "lost"})
    row!(ctx, s, &(&1.session == "r1" and &1.messages[u].state == :delivered and &1.idle))

    # The resumed process took the resend once, and nothing from the old FIFO (new-4: the
    # stand-in has no drop of a known uuid, and none is needed).
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}"]
    assert Task.yield(waiting, 0) == nil
    assert {^stale, 0} = System.cmd(program!(:cat), [in0])
    assert {"", 0} = Task.await(waiting, scaled(5_000))
  end

  test "a follow again ends the line a death cut, so the resumed process's init is read",
       ctx do
    s = hold!(ctx, "c1")
    {:ok, %{uuid: u}} = Stream.write(s, "c1", {:message, "half a line"})
    row!(ctx, s, &(&1.session == "c1" and &1.messages[u].state == :delivered and &1.idle))
    {:ok, _} = Stream.end_session(s, "c1")
    row!(ctx, s, &(&1.session == "c1" and &1.gone))
    log = Path.join([ctx.dir, "streams", "c1", "events.jsonl"])
    refute File.read!(log) |> String.ends_with?("\n")

    hold!(ctx, "c1", stand_in(ctx, resume: "c1"))
    # The resumed process writes its init once it read its first line (F-152).
    {:ok, _} = Stream.write(s, "c1", {:message, "go on"})
    resumed = row!(ctx, s, &(&1.session == "c1" and &1.session_id == "c1"))
    assert resumed.problems == 1
  end

  # F-974, `StreamCut.tla`'s PowerLost: the processes end, and the log keeps less than was read.
  test "a log a loss of power cut below its offset is read on from its end after a resume", ctx do
    {s, log, row} = settled!(ctx, "p1")
    kill_held!(ctx, "p1")
    :ok = GenServer.stop(s)
    cut!(log, div(row.offset, 2))

    s = start!(ctx)
    exited = row!(ctx, s, & &1.gone)
    assert exited.cuts == %{count: 1, offset: row.offset, open: true}
    assert {exited.offset, exited.events} == {row.offset, row.events}

    ctx = %{ctx | stream: s}
    hold!(ctx, "p1", stand_in(ctx, resume: "p1"))
    from = row!(ctx, s, & &1.live_seen)
    assert from.cuts == %{count: 1, offset: row.offset, open: false}
    assert from.offset < row.offset
    assert binary_part(File.read!(log), from.offset - 1, 1) == "\n"

    {:ok, %{uuid: u}} = Stream.write(s, "p1", {:message, "go on"})
    after_ = row!(ctx, s, &(&1.messages[u].state == :delivered and &1.idle))
    # Every line the resumed process wrote, once, and none from before.
    lines = log |> File.read!() |> binary_part(from.offset, after_.offset - from.offset)
    assert after_.events - row.events == lines |> String.split("\n", trim: true) |> length()
    assert {after_.problems, after_.cuts} == {row.problems, from.cuts}
  end

  # `StreamCut.tla`'s PersonCuts and CutIsRead.
  test "a live process's log cut below its offset is unknown until its place stands", ctx do
    {s, log, %{offset: offset, events: events}} = settled!(ctx, "p2")
    whole = File.read!(log)
    gone = {:unknown, {:log_place_gone, offset}}
    cut!(log, div(offset, 2))

    said =
      capture_log(fn ->
        assert Stream.read_session(s, "p2") == gone
        # Longer than the offset again, with other lines: the place is no newline.
        File.write!(log, String.duplicate("x", offset) <> "\n", [:append])
        assert Stream.read_session(s, "p2") == gone
        assert {:ok, %{failed: [{"p2", ^gone}]}} = Stream.read(s)
        assert Stream.hook(s, "p2", ["n1"], timeout: scaled(5_000)) == gone
        assert Stream.end_session(s, "p2") == {:refused, elem(gone, 1)}
        File.rm!(log)
        assert Stream.read_session(s, "p2") == gone
      end)

    assert said |> String.split("event log of p2") |> length() == 2
    {:ok, %{rows: [row]}} = Stream.rows(s)
    assert row.cuts == %{count: 1, offset: offset, open: true}
    assert {row.offset, row.events, row.gone} == {offset, events, false}

    File.write!(log, whole)
    assert {:ok, %{offset: ^offset} = back} = Stream.read_session(s, "p2")
    assert back.cuts == %{count: 1, offset: offset, open: false}
  end

  test "a row of a build that knew no cuts, whose log's last line is still written, is read on",
       ctx do
    {s, log, %{offset: offset}} = settled!(ctx, "p3", "half a line")
    refute File.read!(log) |> String.ends_with?("\n")
    :ok = GenServer.stop(s)

    host = host().name
    {:ok, db} = Table.open(ctx.db)
    %{"p3" => d} = Table.delegates(db, host)
    old = %{d | fold: Map.delete(d.fold, :cuts)}
    [_id] = Table.write(db, host, [{"p3", old}], 1_000)

    s = start!(ctx)
    assert {:ok, %{offset: ^offset, cuts: cuts}} = Stream.read_session(s, "p3")
    assert cuts == %{count: 0, offset: nil, open: false}
  end

  # F-978: a new fold in its place would read the log from byte 0 and take each message again.
  test "a row that can't be read is left alone, said once, and the others are read on", ctx do
    {s, _log, %{messages: messages}} = settled!(ctx, "bad")
    {^s, _log, _row} = settled!(ctx, "good")
    :ok = GenServer.stop(s)
    [took] = Map.keys(messages)

    {:ok, db} = Table.open(ctx.db)
    sql = "UPDATE stream_delegates SET fold = ?1 WHERE session = 'bad'"
    Store.query(db, sql, [{:blob, "not a term"}])
    stored = fn -> Store.query(db, "SELECT * FROM stream_delegates WHERE session = 'bad'", []) end
    before = stored.()
    unknown = {:unknown, {:row_unreadable, "bad"}}

    said =
      capture_log(fn ->
        s = start!(ctx)
        assert {:ok, %{failed: [{"bad", ^unknown}]}} = Stream.read(s)
        {:ok, %{uuid: u}} = Stream.write(s, "good", {:message, "second"})
        # Each read of it is a pass that meets the other one too.
        row!(ctx, s, &(&1.session == "good" and &1.messages[u].state == :delivered and &1.idle))
        assert {:ok, %{rows: [%{session: "good"}], unreadable: ["bad"]}} = Stream.rows(s)

        for call <- [
              &Stream.follow(&1, "bad", "bad", "/none"),
              &Stream.held(&1, "bad"),
              &Stream.write(&1, "bad", {:message, took, "first"}),
              &Stream.interrupt(&1, "bad"),
              &Stream.answer(&1, "bad", "r1", "allow"),
              &Stream.end_session(&1, "bad"),
              &Stream.take_back(&1, "bad", took),
              &Stream.pass_over(&1, "bad", took),
              &Stream.hook(&1, "bad", ["n1"], timeout: scaled(5_000)),
              &Stream.unhook(&1, "bad", ["n1"]),
              &Stream.read_session(&1, "bad"),
              &Stream.log(&1, "bad", {:last, 100})
            ],
            do: assert(call.(s) == unknown)
      end)

    assert said |> String.split("the stored row of bad can't be read") |> length() == 2
    assert stored.() == before
    assert Enum.count(HeadlessStandIn.taken(ctx.dir), &(&1 == "message #{took}")) == 1
  end

  test "a stream of a host over ssh does not start", ctx do
    Process.flag(:trap_exit, true)
    far = Host.ssh("far", "/none/ssh", "far", "/none/kill")
    opts = [programs: programs(far), holder: ctx.holder, home: ctx.dir, db: ctx.db]
    assert Stream.start_link(opts) == {:error, {:not_local, "far"}}
  end

  test "a process that exits before a read sees it live is seen gone once its hold is told",
       ctx do
    {:ok, %{dir: dir, fifo: fifo}} = Stream.follow(ctx.stream, "e1", "e1", "/none")
    argv = ClaudeCLI.wrapper(wrap(), dir, fifo, [program!(true)])
    {:ok, _} = Holder.hold(ctx.holder, "e1", argv, env: [])
    {:ok, :absent} = await(fn -> absent(Holder.state(ctx.holder, "e1")) end)

    {:ok, _} = Stream.read(ctx.stream)
    assert %{gone: false, live_seen: false} = row!(ctx, ctx.stream, &(&1.session == "e1"))
    assert {:ok, :seen} = Stream.held(ctx.stream, "e1")
    row!(ctx, ctx.stream, &(&1.session == "e1" and &1.gone))
    assert {:refused, :gone} = Stream.held(ctx.stream, "e1")
  end

  # Remedies.tla's Unwake (F-204): past `wake:` with no init read, a background command's end
  # reads the turn ended again, counted in `unwoken`. The bound here is 0, so the read that sees
  # the end passes it; the stand-in then waits for an init that never comes.
  test "a background command's end with no init past the bound reads the turn ended", ctx do
    fifo = Path.join(ctx.dir, "bg.fifo")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])
    s = start!(%{ctx | db: Path.join(ctx.dir, "w.db")}, wake: 0)
    hold!(%{ctx | stream: s}, "w1")

    {:ok, %{uuid: u}} = Stream.write(s, "w1", {:message, "bg go"})
    row!(ctx, s, &(&1.messages[u].state == :delivered and &1.idle and &1.tasks != %{}))
    File.write!(fifo, "end\n")

    assert %{idle: true, waking: nil, unwoken: 1, tasks: %{}} =
             row!(ctx, s, &(&1.background.changes == 2))

    assert {:ok, _} = Stream.write(s, "w1", {:message, "after"})
  end

  # F-322: every read wrote its time, so an idle host held the file's write lock each interval.
  # `data_version` moves on this connection only when another one commits, so it counts writes
  # without a clock.
  test "a read that finds nothing new writes nothing; one that finds a line still does", ctx do
    {:ok, db} = Table.open(ctx.db)
    assert {:ok, []} = Stream.read(ctx.stream) |> ids()
    # The first read is recorded, so the rows are no longer `:unread`.
    assert {:ok, %{read_at: first, rows: []}} = Table.rows(db, "test")

    s = hold!(ctx, "q1")
    {:ok, %{uuid: u}} = Stream.write(s, "q1", {:message, "then idle"})
    row!(ctx, s, &(&1.messages[u].state == :delivered and &1.idle))
    {:ok, %{read_at: at, rows: [row]}} = Table.rows(db, "test")
    assert at >= first

    version = version(db)
    for _ <- 1..20, do: assert({:ok, []} = Stream.read(s) |> ids())
    assert version(db) == version
    assert {:ok, %{read_at: ^at, rows: [^row]}} = Table.rows(db, "test")

    # A restarted Stream on a file read before writes nothing on its idle reads either.
    :ok = GenServer.stop(s)
    me = self()
    s = start!(ctx, read_mark: &send(me, {:mark, &1}))
    for _ <- 1..5, do: assert({:ok, []} = Stream.read(s) |> ids())
    assert version(db) == version
    # Each idle read still tells its time, though the table's stays (F-712).
    for _ <- 1..5, do: assert_received({:mark, %{topic: "stream:test", read_at: m}} when m >= at)

    {:ok, %{uuid: u2}} = Stream.write(s, "q1", {:message, "a new line"})
    assert version(db) != version
    row!(ctx, s, &(&1.messages[u2].state == :delivered and &1.idle))
    assert {:ok, %{read_at: later}} = Table.rows(db, "test")
    assert later > at
  end

  # F-884, Compaction.tla's Break_Compaction_KeepAtFailed and Break_Compaction_KeepAtBoot: a read
  # that failed, or none since a start, never ends it and never leaves it running.
  test "a compaction is unknown after a failed read and a restart, until the log is read", ctx do
    {:ok, db} = Table.open(ctx.db)
    s = hold!(ctx, "c1")
    {:ok, %{uuid: u}} = Stream.write(s, "c1", {:message, "then idle"})
    row!(ctx, s, &(&1.messages[u].state == :delivered and &1.idle))
    log = Path.join([ctx.dir, "streams", "c1", "events.jsonl"])
    status = &(JSON.encode!(Map.merge(%{type: "system", subtype: "status"}, &1)) <> "\n")
    shown = fn -> with({:ok, %{rows: [row]}} <- Table.rows(db, "test"), do: row.compacting) end

    # The stand-in ends its log with half a line, which this one's newline ends.
    File.write!(log, "\n" <> status.(%{status: "compacting"}), [:append])
    assert {:ok, [_]} = Stream.read(s) |> ids()
    assert %{state: :running, since: since, why: nil} = shown.()

    File.chmod!(log, 0o000)
    assert {:ok, %{ids: [_], failed: [{"c1", _}]}} = Stream.read(s)
    assert shown.() == %{state: :unknown, since: since, why: "unread"}
    assert {:ok, %{ids: [], failed: [{"c1", _}]}} = Stream.read(s)

    File.chmod!(log, 0o600)
    assert {:ok, [id]} = Stream.read(s) |> ids()
    assert shown.() == %{state: :running, since: since, why: nil}

    :ok = GenServer.stop(s)
    me = self()
    s = start!(ctx, notify: &send(me, {:cue, &1}))
    assert_receive {:cue, %{topic: "stream:test", ids: [^id]}}, scaled(5_000)
    assert shown.() == %{state: :unknown, since: since, why: "restart"}
    assert {:ok, [^id]} = Stream.read(s) |> ids()
    assert shown.() == %{state: :running, since: since, why: nil}

    File.write!(log, status.(%{status: nil, compact_result: "success"}), [:append])
    assert {:ok, [^id]} = Stream.read(s) |> ids()
    assert shown.() == nil
    assert Table.compacting(db, "test", "c1") == nil
  end

  # F-355's new-2: a stop reads its session's log alone just before it acts. A turn the
  # delegate began by itself since the last read (a later `init` while idle) is in the row it
  # answers, saved, and every other session is left unread.
  test "a read of one session folds that log alone and answers its row", ctx do
    s = hold!(ctx, "o1")
    {:ok, %{uuid: u}} = Stream.write(s, "o1", {:message, "then idle"})
    idle = row!(ctx, s, &(&1.messages[u].state == :delivered and &1.idle))
    hold!(ctx, "o2")
    {:ok, %{rows: rows}} = Stream.rows(s)
    other = Enum.find(rows, &(&1.session == "o2"))

    init = &(JSON.encode!(%{type: "system", subtype: "init", session_id: &1}) <> "\n")
    File.write!(Path.join([ctx.dir, "streams", "o1", "events.jsonl"]), init.("o1"), [:append])
    File.write!(Path.join([ctx.dir, "streams", "o2", "events.jsonl"]), init.("o2"), [:append])

    assert {:ok, %{session: "o1", idle: false, offset: offset}} = Stream.read_session(s, "o1")
    assert offset == idle.offset + byte_size(init.("o1"))
    {:ok, %{rows: rows}} = Stream.rows(s)
    assert %{idle: false, offset: ^offset} = Enum.find(rows, &(&1.session == "o1"))
    assert Enum.find(rows, &(&1.session == "o2")).offset == other.offset
    assert {:refused, :not_followed} = Stream.read_session(s, "nobody")
  end

  # F-363's new-2: a session read's shell runs take what is left of its caller's bound. Here
  # the holder's check never ends (its dtach is a program that waits for ever), so with a
  # 3 s bound the run is ended inside it, and `Stream` answers its next call at once rather
  # than staying in the check for its own 5 s after the caller gave up.
  test "a read of one session runs within its caller's bound", ctx do
    s = hold!(ctx, "o1")
    GenServer.stop(s)
    hung = Path.join(ctx.dir, "dtach-hung")
    File.write!(hung, "#!#{program!(:sh)}\nexec #{program!(:tail)} -f /dev/null\n")
    File.chmod!(hung, 0o755)
    s = start!(%{ctx | holder: %{ctx.holder | dtach: hung}})

    began = System.monotonic_time(:millisecond)
    assert {:unknown, {:timeout, run}} = Stream.read_session(s, "o1", timeout: @subject_read_cut)
    took = System.monotonic_time(:millisecond) - began
    assert run < @subject_read_cut and took < @subject_read_cut
    assert {:ok, %{rows: [%{session: "o1"}]}} = Stream.rows(s, timeout: scaled(1_000))
  end

  # HostNow.tla's FoldLags: a result that is written and not read yet is of the turn before.
  test "a hook's message goes into the turn that runs, once the log is read to its end", ctx do
    s = hold!(ctx, "h1")
    log = Path.join([ctx.dir, "streams", "h1", "events.jsonl"])
    result = &(JSON.encode!(%{type: "result", result: &1, user_message_uuids: [&2]}) <> "\n")
    {:ok, %{uuid: u}} = Stream.write(s, "h1", {:message, "retry"})
    row!(ctx, s, &(&1.messages[u].state == :delivered))

    assert Stream.hook(s, "h1", ["n1"], timeout: scaled(5_000)) == {:ok, :in}
    assert Stream.unhook(s, "h1", ["n1"]) == {:ok, :out}
    assert Stream.unhook(s, "nobody", ["n1"]) == {:ok, :out}
    assert Stream.hook(s, "h1", ["n2"], timeout: scaled(5_000)) == {:ok, :in}
    File.write!(log, result.("one", u), [:append])
    assert Stream.hook(s, "h1", ["n3"], timeout: scaled(5_000)) == {:refused, :no_turn}
    assert Stream.hook(s, "nobody", ["n3"], timeout: scaled(1_000)) == {:refused, :not_followed}

    {:ok, _} = Stream.read(s)
    {:ok, %{rows: [row]}} = Stream.rows(s)
    assert %{result: %{text: "one"}} = row.messages["n2"]
    refute is_map_key(row.messages, "n1") or is_map_key(row.messages, "n3")
  end

  test "a hook's message waits for the log no longer than its caller's bound", ctx do
    s = hold!(ctx, "h2")
    {:ok, %{uuid: u}} = Stream.write(s, "h2", {:message, "retry"})
    row!(ctx, s, &(&1.messages[u].state == :delivered))
    GenServer.stop(s)
    hung = Path.join(ctx.dir, "dtach-hung")
    File.write!(hung, "#!#{program!(:sh)}\nexec #{program!(:tail)} -f /dev/null\n")
    File.chmod!(hung, 0o755)

    # The program never ends, and the bounds of `Stream` and of its holder are far off, so the answer
    # names the bound that ended the read: one inside the caller's. No clock is read here.
    bound = scaled(3_000)
    holder = %{ctx.holder | dtach: hung, timeout: bound * 100}
    s = start!(%{ctx | holder: holder}, timeout: bound * 100)

    ends = System.monotonic_time(:millisecond) + bound
    answer = GenServer.call(s, {:hook, "h2", ["n1"], ends}, 10 * bound)
    assert {:unknown, {:timeout, run}} = answer
    assert run < bound
    # A request that waited past its bound in the mailbox does nothing either.
    past = System.monotonic_time(:millisecond) - 1
    assert GenServer.call(s, {:hook, "h2", ["n1"], past}) == {:refused, :late}
    {:ok, %{rows: [row]}} = Stream.rows(s, timeout: scaled(1_000))
    refute is_map_key(row.messages, "n1")
  end

  # HostInterrupt.tla. The test plays what the log says of the line.
  test "an interrupt that names its turn looks and writes one line, and its log says the rest",
       ctx do
    s = hold!(ctx, "i1")
    {:ok, %{uuid: u}} = Stream.write(s, "i1", {:message, "retry"})
    row!(ctx, s, &(&1.messages[u].state == :delivered))
    bound = [timeout: scaled(5_000)]
    assert Stream.interrupt_turn(s, "i1", "k1", "u0", bound) == {:refused, :no_message}
    assert Stream.interrupt_turn(s, "nobody", "k1", u, bound) == {:refused, :not_followed}
    # One that waited past its bound does nothing.
    past = System.monotonic_time(:millisecond) - 1
    assert GenServer.call(s, {:interrupt_turn, "i1", "k1", u, past}) == {:refused, :late}

    assert Stream.interrupt_turn(s, "i1", "k2", u, bound) == {:ok, :asked}
    assert Stream.interrupt_turn(s, "i1", "k2", u, bound) == {:ok, :asked}
    log = Path.join([ctx.dir, "streams", "i1", "events.jsonl"])
    answer = %{type: "control_response", response: %{subtype: "success", request_id: "k2"}}
    said = %{type: "user", message: %{content: "[Request interrupted by user]"}}
    result = %{type: "result", result: "", user_message_uuids: [u]}
    File.write!(log, for(e <- [answer, said, result], do: [JSON.encode!(e), "\n"]), [:append])
    row = row!(ctx, s, & &1.idle)
    assert {:done, %{interrupted: :turn}} = Interrupt.outcome(row, "k2")

    # Its next line is read once it is taken, so the interrupts before it are counted then.
    {:ok, %{uuid: next}} = Stream.write(s, "i1", {:message, "go on"})
    row!(ctx, s, &(&1.messages[next].state == :delivered))
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "interrupt", "message #{next}"]

    # OldLook: the log has the turn's end, and the row does not yet. The stand-in writes one `init` only.
    row!(ctx, s, & &1.idle)
    {:ok, %{uuid: last}} = Stream.write(s, "i1", {:message, "retry"})
    init = %{type: "system", subtype: "init", session_id: "i1"}
    File.write!(log, [JSON.encode!(init), "\n"], [:append])
    row!(ctx, s, &(&1.messages[last].state == :delivered and &1.began != nil))
    File.write!(log, [JSON.encode!(%{result | user_message_uuids: [last]}), "\n"], [:append])
    assert Stream.interrupt_turn(s, "i1", "k3", last, bound) == {:refused, :turn_ended}
  end

  # The caller told `late` once its bound was over and it found no row.
  test "an interrupt whose row came after the bound writes no line", ctx do
    s = hold!(ctx, "i3")
    {:ok, %{uuid: u}} = Stream.write(s, "i3", {:message, "retry"})
    row!(ctx, s, &(&1.messages[u].state == :delivered))
    :ok = GenServer.stop(s)
    {:ok, db} = Table.open(ctx.db)
    test = self()

    # `Stream` calls it after each write of a row. It holds the one that marks the interrupt.
    notify = fn _cue ->
      with %{"i3" => %{fold: %{lines: %{"k1" => %{phase: :marked}}}}} <-
             Table.delegates(db, "test") do
        send(test, {:marked, self()})
        receive(do: (:go -> :ok), after: (scaled(30_000) -> :ok))
      end
    end

    s = start!(ctx, notify: notify)
    pid = marked_late(s, "i3", "k1", u, 250)
    send(pid, :go)

    # Taken back in the step that marked it. `row!` would read the log first, and that takes back a line
    # that is still marked.
    {:ok, %{rows: [row]}} = Stream.rows(s)
    assert row.lines == %{}
    assert Interrupt.outcome(row, "k1") == {:refused, :not_written}

    log = Path.join([ctx.dir, "streams", "i3", "events.jsonl"])
    result = %{type: "result", result: "", user_message_uuids: [u]}
    File.write!(log, [JSON.encode!(result), "\n"], [:append])
    row!(ctx, s, & &1.idle)
    {:ok, %{uuid: next}} = Stream.write(s, "i3", {:message, "go on"})
    row!(ctx, s, &(&1.messages[next].state == :delivered))
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{next}"]
  end

  # The call ends with its bound, so the bound is over when it answers. On a slow host the look itself
  # may take longer than that: it is late, or a program of it had only the rest of the bound. Then nothing
  # was marked, and a longer bound is tried.
  defp marked_late(s, session, id, uuid, bound) do
    case Stream.interrupt_turn(s, session, id, uuid, timeout: bound) do
      {:unknown, {:timeout, run}} -> assert run <= bound
      answer -> assert answer == {:refused, :late}
    end

    receive do
      {:marked, pid} -> pid
    after
      0 -> marked_late(s, session, id, uuid, 2 * bound)
    end
  end

  # HostInterrupt.tla's TakesBack: `Stream` died between the mark and the claim, or after the claim.
  test "a line that a restart left marked is never written later, and one that went in is awaited",
       ctx do
    s = hold!(ctx, "i2")
    {:ok, %{uuid: u}} = Stream.write(s, "i2", {:message, "retry"})
    row!(ctx, s, &(&1.messages[u].state == :delivered))
    :ok = GenServer.stop(s)
    {:ok, db} = Table.open(ctx.db)
    %{"i2" => d} = Table.delegates(db, "test")

    # Marked only, spooled with its file still there, and spooled with its file claimed.
    for {phase, id, outcome} <- [
          {:marked, "k1", {:refused, :not_written}},
          {:spooled, "k2", {:refused, :not_written}},
          {:spooled, "k3", :open}
        ] do
      {:ok, line} = Line.encode({:interrupt, id})
      out = Path.join([ctx.dir, "streams", "i2", "out", id <> ".0.json"])
      if id == "k2", do: File.write!(out, line)
      {:ok, fold} = Interrupt.ask(d.fold, id, u)
      fold = Fold.mark(fold, {:interrupt, id}, line, 0)
      fold = if phase == :spooled, do: Fold.phase(fold, id, :spooled), else: fold
      Table.write(db, "test", [{"i2", %{d | fold: fold}}], nil)
      s = start!(ctx)
      row = row!(ctx, s, &(&1.lines == %{}))
      assert Interrupt.outcome(row, id) == outcome
      refute File.exists?(out)
      :ok = GenServer.stop(s)
    end

    # One more start claims none of them again: the next line that goes in is the message.
    s = start!(ctx)
    log = Path.join([ctx.dir, "streams", "i2", "events.jsonl"])
    answer = %{type: "control_response", response: %{subtype: "success", request_id: "k3"}}
    result = %{type: "result", result: "", user_message_uuids: [u]}
    File.write!(log, for(e <- [answer, result], do: [JSON.encode!(e), "\n"]), [:append])
    row = row!(ctx, s, & &1.idle)
    assert Interrupt.outcome(row, "k3") == {:refused, :turn_ended}
    {:ok, %{uuid: next}} = Stream.write(s, "i2", {:message, "go on"})
    row!(ctx, s, &(&1.messages[next].state == :delivered))
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{next}"]
  end

  defp start!(ctx, opts \\ []) do
    {:ok, s} =
      Stream.start_link(
        [programs: programs(), holder: ctx.holder, home: ctx.dir, db: ctx.db] ++ opts
      )

    s
  end

  # A live delegate whose request waits for an answer, and its folder of spool files.
  defp asked!(ctx, session) do
    s = hold!(ctx, session)
    {:ok, %{uuid: u}} = Stream.write(s, session, {:message, "ask once"})
    req = "req-" <> u
    row!(ctx, s, &(&1.requests[req] != nil))
    {s, req, Path.join(Stream.dir(ctx.dir, session), "out")}
  end

  # A live delegate, and a `Stream` started on what one that died between the mark of message u1 and
  # its file left.
  defp marked!(ctx, session, text) do
    :ok = GenServer.stop(hold!(ctx, session))
    {:ok, db} = Table.open(ctx.db)
    %{^session => d} = Table.delegates(db, "test")
    {:ok, line} = Line.encode({:message, "u1", text})
    fold = Fold.mark(d.fold, {:message, "u1", text}, line, 0)
    Table.write(db, "test", [{session, %{d | fold: fold}}], nil)
    start!(ctx)
  end

  # The stand-in's argv and environment for a start (`session_id:`) or a resume (`resume:`).
  defp stand_in(ctx, start) do
    account = Account.at("work", Path.join(ctx.dir, "claude"))
    env = %{home: ctx.dir, path: "/nowhere", term: "dumb", lang: "C.UTF-8"}

    {:ok, launch} =
      ClaudeCLI.headless(
        account,
        [claude: ctx.stand_in, model: "m", env: env, tool_timeout: scaled(60_000)] ++ start
      )

    launch
  end

  # Follows `session`, holds `launch` (the stand-in's start by default) through the wrapper on
  # the FIFO the follow answered, and waits for a read to see it live.
  defp hold!(ctx, session, launch \\ nil) do
    s = ctx.stream
    %{argv: argv, env: env} = launch || stand_in(ctx, session_id: session)
    transcript = Path.join(ctx.dir, "#{session}.jsonl")
    {:ok, %{dir: dir, fifo: fifo}} = Stream.follow(s, session, session, transcript)
    argv = ClaudeCLI.wrapper(wrap(), dir, fifo, argv)
    {:ok, _} = Holder.Process.hold(ctx.procs, session, argv, env: env)
    row!(ctx, s, &(&1.session == session and &1.live_seen))
    s
  end

  # Holds `session` and has one turn of it read to its end: the stream, its log and its row.
  defp settled!(ctx, session, text \\ "first") do
    s = hold!(ctx, session)
    {:ok, %{uuid: u}} = Stream.write(s, session, {:message, text})
    row = row!(ctx, s, &(&1.messages[u].state == :delivered and &1.idle))
    {s, Path.join([ctx.dir, "streams", session, "events.jsonl"]), row}
  end

  # The same file, with its first `size` bytes.
  defp cut!(log, size), do: File.write!(log, binary_part(File.read!(log), 0, size))

  # Ends the process `Holder.Process` recorded for `session`, by its pid, and waits for its
  # socket. The record is `<pid> <start time>`.
  defp kill_held!(ctx, session) do
    # On a loaded host the record may come after the socket.
    record = Holder.Process.record_path(ctx.procs, session)
    read = fn -> with {:ok, text} when text != "" <- File.read(record), do: {:ok, text} end
    {:ok, text} = await(read, scaled(10_000))
    [pid | _] = String.split(text, " ")
    kill(pid)
    {:ok, :absent} = await(fn -> absent(Holder.state(ctx.holder, session)) end, scaled(10_000))
  end

  # The host's programs the wrapper runs: its shell, and the keeper's `ps` and `sleep`.
  defp wrap, do: %{sh: program!(:sh), ps: program!(:ps), sleep: program!(:sleep)}

  defp ids({:ok, %{ids: ids, failed: []}}), do: {:ok, ids}
  defp ids(other), do: other

  defp version(db), do: Store.query(db, "PRAGMA data_version", [])

  defp absent({:ok, :absent}), do: {:ok, :absent}
  defp absent(other), do: {:not_yet, other}

  # Reads until a row satisfies `ok?`, and answers it.
  defp row!(_ctx, s, ok?) do
    {:ok, row} =
      await(fn ->
        {:ok, _} = Stream.read(s)
        {:ok, %{rows: rows}} = Stream.rows(s)

        case Enum.find(rows, &safe(ok?, &1)) do
          nil -> {:waiting, rows}
          row -> {:ok, row}
        end
      end)

    row
  end

  defp safe(ok?, row) do
    ok?.(row) == true
  rescue
    _ -> false
  end
end
