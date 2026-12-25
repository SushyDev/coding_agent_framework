defmodule CodingAgentFramework.MailboxEvidenceTest.Parts do
  @moduledoc false
  # Plays `Intake` and `Stream`: no waiter is held, and Stream follows no session.
  use GenServer

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl true
  def init(arg), do: {:ok, arg}

  @impl true
  def handle_call({:waiter?, _account, _session}, _from, s), do: {:reply, {:ok, false}, s}
  def handle_call(:read, _from, s), do: {:reply, {:ok, %{ids: []}}, s}
  def handle_call(:rows, _from, s), do: {:reply, {:ok, %{rows: []}}, s}
end

defmodule CodingAgentFramework.MailboxEvidenceTest.Intake do
  @moduledoc false
  # Plays `Intake`: each `waiter?` is told to the test and answered with the answer the test set
  # (`answer/2`). Each hand-on's text is told to the test as `:deliver`, and answered sent, or
  # with what the test set (`deliver/2`).
  use GenServer

  def start_link({test, answer}), do: GenServer.start_link(__MODULE__, {test, answer})

  def answer(intake, answer), do: GenServer.call(intake, {:answer, answer})
  def deliver(intake, answer), do: GenServer.call(intake, {:deliver, answer})

  @impl true
  def init({test, answer}), do: {:ok, %{test: test, answer: answer, deliver: {:ok, :sent}}}

  @impl true
  def handle_call({:answer, answer}, _from, s), do: {:reply, :ok, %{s | answer: answer}}
  def handle_call({:deliver, answer}, _from, s), do: {:reply, :ok, %{s | deliver: answer}}

  def handle_call({:waiter?, _account, _session}, _from, s) do
    send(s.test, :waiter?)
    {:reply, s.answer, s}
  end

  def handle_call({:deliver, _account, _session, _text}, _from, s) do
    send(s.test, :deliver)
    {:reply, s.deliver, s}
  end
end

defmodule CodingAgentFramework.MailboxEvidenceTest.Registry do
  @moduledoc false
  # Plays `Registry`. Each read is told to the test, and makes the next session files the test
  # set (`set/2`) the ones its rows answer, as a real read refreshes them; the last set stays.
  # Until the test sets any, there is no session file, so no turn reads ended. Each read of the
  # rows is told to the test too. `refresh/1` is the read the real `Registry` makes on its own
  # before its `registry` cue. `fail_rows/2` makes the next read of the rows answer what it is
  # given, once, as a call that timed out answers.
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  def set(registry, reads), do: GenServer.call(registry, {:set, reads})

  def fail_rows(registry, answer), do: GenServer.call(registry, {:fail_rows, answer})

  def refresh(registry) do
    {:ok, _} = GenServer.call(registry, :read)
    :ok
  end

  @impl true
  def init(test), do: {:ok, %{test: test, files: [], next: [], fail: nil}}

  @impl true
  def handle_call({:set, reads}, _from, s), do: {:reply, :ok, %{s | next: reads}}
  def handle_call({:fail_rows, answer}, _from, s), do: {:reply, :ok, %{s | fail: answer}}

  def handle_call(:read, _from, s) do
    send(s.test, :registry_read)
    s = with %{next: [files | next]} <- s, do: %{s | files: files, next: next}
    {:reply, {:ok, %{files: length(s.files), problems: 0, ids: []}}, s}
  end

  def handle_call({:rows, _account}, _from, s) do
    send(s.test, :registry_rows)
    answer = s.fail || {:ok, %{rows: s.files}}
    {:reply, answer, %{s | fail: nil}}
  end
end

defmodule CodingAgentFramework.MailboxEvidenceTest.Inlet do
  @moduledoc false
  # Plays `Inlet`'s typed write as far as its turn check, read in its own step as the real one
  # reads it, and tells the test the check's answer. It types nothing: past the check it answers
  # `{:refused, :not_played}`, a refusal not for good, or what the test set (`answer/2`).
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  def answer(inlet, answer), do: GenServer.call(inlet, {:answer, answer})

  @impl true
  def init(test), do: {:ok, %{test: test, answer: {:refused, :not_played}}}

  @impl true
  def handle_call({:answer, answer}, _from, s), do: {:reply, :ok, %{s | answer: answer}}

  def handle_call({{:type, _session, _text, {_release, turn, _logged_out}, _buffer}, _, _}, _, s) do
    checked = turn.()
    send(s.test, {:turn_checked, checked})

    case checked do
      {:refused, why} -> {:reply, {:refused, {:turn, why}}, s}
      _ -> {:reply, s.answer, s}
    end
  end
end

defmodule CodingAgentFramework.MailboxEvidenceTest do
  @moduledoc """
  What a settle pass reads of the other parts (F-767, F-835). A row's transcript is read in the
  pass's own task, so a busy transcripts reader costs the pass nothing. The rows' evidence and
  the addressees' looks are read in parallel, four at once, each call within its own 5 s: while
  a part is busy, a pass over a few rows waits about 5 s, not 5 s a row. Those rows decide
  nothing, and the pass's warning names the calls that timed out. A read past its own bound is
  killed, and one that raises is caught: either decides nothing for its row alone. The pass
  applies its reads once all have ended, in the order it always had.

  Looks read the session files the `Registry` stored at its own last read, and its `registry`
  cue starts a pass that only looks. A pass with a `now` row reads the registry first, once,
  and its turns share that read. A hand-on reads its own, so a turn that starts after the
  pass's read is refused there (`Delivery.tla`'s `Mark` asks for `Ended(a)` in the hand-on's
  step). A mark's place in its transcript is the reader's offset, read from its table.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Accounts, Grants, Mailbox, Store, Transcripts}
  alias CodingAgentFramework.Mailbox.{Table, Transport}
  alias CodingAgentFramework.MailboxEvidenceTest.{Inlet, Intake, Parts, Registry}
  alias CodingAgentFramework.Sessions.Table, as: Agents

  # `Mailbox`'s own bound on each evidence call: fixed, not scaled, since it is the claim.
  @step 5_000

  test "a busy transcripts reader costs the pass nothing: it reads in its own task" do
    now = System.os_time(:millisecond)

    # Two `now` rows unknown, their bound passed and their grace far off; one waiter's row.
    rows = [
      [status: "unknown", via: "tool_context", sent_at: now - 11_000],
      [status: "unknown", via: "tool_context", sent_at: now - 11_000],
      [status: "sending", via: "waiter", sent_at: now, from_byte: 0]
    ]

    c = start(rows, [])
    [n1, n2, w] = c.ids

    # The reader is held: a call to it would wait until its caller's bound.
    :ok = :sys.suspend(c.transcripts)

    {ms, log} =
      try do
        # r3's turn took its row: the user line with the row's mark is in its transcript now.
        File.write!(Enum.at(c.paths, 2), took("m-r3"), [:append])
        with_log(fn -> pass(c.mailbox) end)
      after
        :sys.resume(c.transcripts)
      end

    assert ms < @step, "the pass took #{ms} ms"
    refute log =~ "settle pass read"
    # Each row was read: r3's mark settles it; the `now` rows have none, and are kept.
    assert %{status: "delivered"} = Table.get(c.mt, w)
    assert [%{id: ^n1, status: "unknown"}, %{id: ^n2, status: "unknown"}] = open_now(c.mt)
  end

  # Before F-767 the pass read the agent row's session file now, from the row's own session's
  # offset: after a move the row's mark was not found, its process was gone, and it was sent
  # again. Since F-835 the copy is read from its first byte: the mark's place was of the old
  # account's file, and here lies past the mark.
  test "a row is read in its own session's file after a move to another session" do
    now = System.os_time(:millisecond)
    c = start([[status: "sending", via: "waiter", sent_at: now, from_byte: 0]], [])
    [w] = c.ids
    [old] = c.paths
    [agent] = c.agents

    # r1's turn took its row in its session, sid-r1.
    File.write!(old, took("m-r1"), [:append])
    Table.update(c.mt, w, from_byte: File.stat!(old).size)

    # The move: the transcript copied to the other account, and resumed there by a new process
    # in a new session.
    {:ok, config} = Accounts.config_dir(c.accounts, "next")
    {:ok, copy} = Transcripts.path(config, c.cwd, "sid-r1")
    {:ok, new} = Transcripts.path(config, c.cwd, "sid-r1-new")
    File.mkdir_p!(Path.dirname(copy))
    File.cp!(old, copy)
    File.write!(new, ~s({"type":"user","message":{"content":"hello"}}\n))
    update = [account: "next", session_id: "sid-r1-new", pid: 4_100_001]
    :ok = Agents.update(c.sessions, agent, update)

    pass(c.mailbox)

    assert %{status: "delivered"} = Table.get(c.mt, w)
  end

  # A home move sets a row's `from_byte` to 0 (`Table.moved_from_byte/2`, F-815), so the settle
  # reads the whole transcript. That read has no byte bound: a mark near the end of a transcript
  # four times the transcripts reader's first read (1 MiB) still settles the row.
  test "a row read from byte 0 finds its mark at the end of a long transcript" do
    now = System.os_time(:millisecond)
    c = start([[status: "sending", via: "waiter", sent_at: now, from_byte: 0]], [])
    [w] = c.ids
    [path] = c.paths
    line = ~s({"type":"assistant","message":{"content":"#{String.duplicate("x", 1_000)}"}}\n)
    File.write!(path, String.duplicate(line, 4_200), [:append])
    File.write!(path, took("m-r1"), [:append])
    assert File.stat!(path).size > 4 * 1_048_576

    pass(c.mailbox)

    assert %{status: "delivered"} = Table.get(c.mt, w)
  end

  test "a mark's place holds in its process's file until the reader finds it rewritten" do
    now = System.os_time(:millisecond)
    c = start([[status: "sending", via: "waiter", sent_at: now, from_byte: 0]], [])
    [w] = c.ids
    [path] = c.paths

    read = fn ->
      Transcripts.read(c.transcripts, [{"work", "sid-r1", path}], timeout: scaled(30_000))
    end

    # A place past the mark: the same process's file is read from there, and the mark is missed.
    File.write!(path, took("m-r1"), [:append])
    {:ok, %{failed: []}} = read.()
    Table.update(c.mt, w, from_byte: File.stat!(path).size)
    pass(c.mailbox)
    assert %{status: "sending"} = Table.get(c.mt, w)

    # The file is rewritten shorter, and the reader finds it so: it is read from its first byte.
    File.write!(path, took("m-r1"))
    {:ok, %{failed: []}} = read.()
    assert {:ok, %{rewrites: rewrites}} = Transcripts.reached(c.transcripts, "work", "sid-r1")
    assert rewrites > 0
    pass(c.mailbox)
    assert %{status: "delivered"} = Table.get(c.mt, w)
  end

  # Before F-835 a `now` row's place was none, so its whole file was read at every pass.
  test "a now row's take keeps the reader's offset, read from its table with the reader busy" do
    c = start([[]], [])
    [id] = c.ids
    [path] = c.paths
    Table.update(c.mt, id, mode: "now")
    until = System.os_time(:millisecond) + scaled(60_000)
    :ok = :sys.suspend(c.transcripts)

    took =
      try do
        Mailbox.tool_context(c.mailbox, "r1", "sid-r1", 10_000, until, timeout: scaled(5_000))
      after
        :sys.resume(c.transcripts)
      end

    assert {:ok, %{ids: [^id]}} = took
    assert %{via: "tool_context", from_byte: from} = Table.get(c.mt, id)
    assert from == File.stat!(path).size
  end

  # Before F-835 the hand-on asked the reader to read the file: a busy reader gave 0 after 5 s.
  test "a hand-on keeps the reader's offset, read from its table with the reader busy" do
    intake = start_supervised!({Intake, {self(), {:ok, true}}})
    c = start([[status: "delivered"]], intake: intake)
    [path] = c.paths
    :ok = :sys.suspend(c.transcripts)

    from =
      try do
        row = %{from: "lead", to: "r1", text: "go on", uuid: "m-r1-next", kind: "msg"}
        id = Table.store(c.mt, row)
        Mailbox.cue(c.mailbox, %{topic: "intake:test:work:waiters"})

        await(
          fn ->
            with %{from_byte: from} when is_integer(from) <- Table.get(c.mt, id), do: {:ok, from}
          end,
          scaled(10_000)
        )
      after
        :sys.resume(c.transcripts)
      end

    assert from == {:ok, File.stat!(path).size}
  end

  # Before F-835 the pass's transcript reads ran one after another and shared 10 s: two files
  # that never answered used it up, and r3 waited for the next pass.
  test "two files that never answer leave the third read and settled in the same pass" do
    now = System.os_time(:millisecond)
    row = [status: "sending", via: "waiter", sent_at: now, from_byte: 0]
    c = start([row, row, row], [])
    [w1, w2, w3] = c.ids
    [p1, p2, p3] = c.paths
    hang([p1, p2])
    File.write!(p3, took("m-r3"), [:append])

    {ms, _log} = with_log(fn -> pass(c.mailbox) end)

    assert %{status: "delivered"} = Table.get(c.mt, w3)
    # Each read had its own 5 s, at once: none was cut, and the pass took one 5 s, not two.
    assert :sys.get_state(c.mailbox).unreached == MapSet.new()
    assert ms < @step + scaled(4_000), "the pass took #{ms} ms"

    assert [%{status: "sending"}, %{status: "sending"}] = [
             Table.get(c.mt, w1),
             Table.get(c.mt, w2)
           ]
  end

  test "one file that never answers leaves the other rows read in every pass" do
    now = System.os_time(:millisecond)
    row = [status: "sending", via: "waiter", sent_at: now, from_byte: 0]
    c = start([row, row, row], [])
    [w1, w2, w3] = c.ids
    [p1, p2, p3] = c.paths
    hang([p1])

    for {path, w, uuid} <- [{nil, nil, nil}, {p2, w2, "m-r2"}, {p3, w3, "m-r3"}] do
      if path, do: File.write!(path, took(uuid), [:append])
      with_log(fn -> pass(c.mailbox) end)
      if w, do: assert(%{status: "delivered"} = Table.get(c.mt, w))
      # r1's read had its 5 s each time: it keeps its place, first by id.
      assert :sys.get_state(c.mailbox).unreached == MapSet.new()
    end

    assert %{status: "sending"} = Table.get(c.mt, w1)
  end

  # Before F-835 each row's 5 s came one after another: 15 s for three rows.
  test "a busy Intake costs a pass of three now rows one 5 s, and the warning names the call" do
    now = System.os_time(:millisecond)
    row = [status: "unknown", via: "tool_context", sent_at: now - 11_000]
    intake = start_supervised!(Supervisor.child_spec({Parts, nil}, id: :intake))
    c = start([row, row, row], intake: intake)
    before = open_now(c.mt)

    # Intake is held: each `now` row's turn asks it whether a waiter is held, and waits 5 s.
    :ok = :sys.suspend(intake)

    {ms, log} =
      try do
        with_log(fn -> pass(c.mailbox) end)
      after
        :sys.resume(intake)
      end

    assert ms >= @step, "the pass took #{ms} ms"
    assert ms < @step + scaled(4_000), "the pass took #{ms} ms"
    assert log =~ "3 rows' evidence and 0 addressees' looks"
    assert log =~ "(3 calls timed out: Intake.waiter? 3)"
    # A turn not read ended decides nothing.
    assert open_now(c.mt) == before
  end

  test "a read past its own bound is killed, and decides nothing for its row alone" do
    now = System.os_time(:millisecond)
    intake = start_supervised!(Supervisor.child_spec({Parts, nil}, id: :intake))

    rows = [
      [status: "unknown", via: "tool_context", sent_at: now - 11_000],
      [status: "sending", via: "waiter", sent_at: now, from_byte: 0]
    ]

    # One read may run 3 s: r1's asks the held Intake, which would answer in 5 s.
    c = start(rows, intake: intake, read_bound: 3_000)
    [n1, w2] = c.ids
    File.write!(Enum.at(c.paths, 1), took("m-r2"), [:append])
    :ok = :sys.suspend(intake)

    ms =
      try do
        pass(c.mailbox)
      after
        :sys.resume(intake)
      end

    assert ms < @step, "the pass took #{ms} ms"
    assert %{status: "delivered"} = Table.get(c.mt, w2)
    assert %{status: "unknown", via: "tool_context"} = Table.get(c.mt, n1)
    assert MapSet.member?(:sys.get_state(c.mailbox).unreached, n1)
  end

  test "a read that raises decides nothing for its addressee, and the pass and Mailbox go on" do
    registry = start_supervised!({Registry, self()})
    now = System.os_time(:millisecond)

    c =
      start([[], [status: "sending", via: "waiter", sent_at: now, from_byte: 0]],
        registry: registry
      )

    [q1, w2] = c.ids
    File.write!(Enum.at(c.paths, 1), took("m-r2"), [:append])

    # One of the registry's rows is no row: r1's look raises when its turn is read.
    :ok = Registry.set(registry, [[:bad]])
    :ok = Registry.refresh(registry)
    pass(c.mailbox)

    assert Process.alive?(c.mailbox)
    assert %{status: "delivered"} = Table.get(c.mt, w2)
    assert %{status: "queued", via: nil} = Table.get(c.mt, q1)
    # A cut look asks no pass at once, which would loop: its timer brings the next one.
    idle(c.mailbox)
    assert is_reference(:sys.get_state(c.mailbox).pass_timer)
  end

  test "the pass applies its reads once all have ended, in row order, after a slow first read" do
    now = System.os_time(:millisecond)
    row = [status: "sending", via: "waiter", sent_at: now, from_byte: 0]
    test = self()
    c = start([row, row], notify: &send(test, {:cue, &1}))
    [w1, w2] = c.ids
    [p1, p2] = c.paths
    for {p, uuid} <- [{p1, "m-r1"}, {p2, "m-r2"}], do: File.write!(p, took(uuid), [:append])
    hang([p1])
    File.rm(p2 <> ".read")

    Mailbox.cue(c.mailbox, %{topic: "transcripts:test:work"})
    # r2's read has ended while r1's hangs: nothing is applied yet.
    {:ok, _} = await(fn -> if File.exists?(p2 <> ".read"), do: {:ok, true} end, scaled(5_000))
    assert busy?(c.mailbox)
    assert %{status: "sending"} = Table.get(c.mt, w2)
    flush_cues()

    File.rm!(p1 <> ".hang")
    idle(c.mailbox)

    assert [%{status: "delivered"}, %{status: "delivered"}] = [
             Table.get(c.mt, w1),
             Table.get(c.mt, w2)
           ]

    assert Enum.uniq(flush_cues()) == [w1, w2]
  end

  test "one waiter? call per look and per now row, and an unknown answer reads no turn" do
    registry = start_supervised!({Registry, self()})
    inlet = start_supervised!({Inlet, self()})
    intake = start_supervised!({Intake, {self(), {:unknown, :test}}})
    now = System.os_time(:millisecond)
    rows = [[], [status: "unknown", via: "tool_context", sent_at: now - 11_000]]
    c = start(rows, registry: registry, inlet: inlet, intake: intake)
    [_q1, n2] = c.ids

    # Both turns ended by their session files: only Intake's unknown answer keeps r2's row.
    files = for pid <- [4_000_001, 4_000_002], do: %{pid: pid, alive: :live, status: "idle"}
    :ok = Registry.set(registry, [files])
    :ok = Registry.refresh(registry)
    flush(:waiter?)
    flush_reads()
    flush(:registry_rows)

    pass(c.mailbox)

    # r1's look and r2's turn asked once each, and read no turn on an unknown answer.
    assert flush(:waiter?) == 2
    assert %{status: "unknown", via: "tool_context"} = Table.get(c.mt, n2)
    refute_received {:turn_checked, _}
    # The `now` row's pass read the registry once, and each account's rows once.
    assert flush_reads() == 1
    assert flush(:registry_rows) == 1

    # None held: the look and the turn take that one answer, and read the turn.
    busy = for f <- files, do: %{f | status: "busy"}
    :ok = Registry.set(registry, [busy])
    :ok = Registry.refresh(registry)
    :ok = Intake.answer(intake, {:ok, false})
    flush(:waiter?)

    pass(c.mailbox)

    assert flush(:waiter?) == 2
    assert %{status: "unknown", via: "tool_context"} = Table.get(c.mt, n2)
  end

  test "one registry read serves a pass's looks and its now rows' turns" do
    now = System.os_time(:millisecond)
    queued = []

    # One `now` row unknown, whose turn is read; three addressees with a row due, each looked at.
    rows = [
      [status: "unknown", via: "tool_context", sent_at: now - 11_000],
      queued,
      queued,
      queued
    ]

    registry = start_supervised!({Registry, self()})
    c = start(rows, registry: registry)
    before = open_now(c.mt)
    flush_reads()

    flush(:registry_rows)

    pass(c.mailbox)

    assert flush_reads() == 1
    # One account: its rows are read once for the four.
    assert flush(:registry_rows) == 1
    # No turn read ended: nothing was marked.
    assert open_now(c.mt) == before
  end

  # F-840: a look that decided nothing for lack of an answer. No cue comes after it here, and
  # none may in the field: the Registry cues only when its rows change. The `:pass` timer's
  # pass looks again, and the row is typed.
  test "a look whose waiter? answered unknown is looked at again by the timer" do
    registry = start_supervised!({Registry, self()})
    inlet = start_supervised!({Inlet, self()})
    intake = start_supervised!({Intake, {self(), {:unknown, :test}}})
    c = start([[]], registry: registry, inlet: inlet, intake: intake)
    :ok = Registry.set(registry, [[%{pid: 4_000_001, alive: :live, status: "idle"}]])
    :ok = Registry.refresh(registry)

    pass(c.mailbox)
    refute_received {:turn_checked, _}
    assert is_reference(:sys.get_state(c.mailbox).pass_timer)

    :ok = Intake.answer(intake, {:ok, false})
    assert_receive {:turn_checked, :ok}, scaled(10_000)
  end

  test "a look whose registry rows' read timed out is looked at again by the timer" do
    registry = start_supervised!({Registry, self()})
    inlet = start_supervised!({Inlet, self()})
    c = start([[]], registry: registry, inlet: inlet)
    :ok = Registry.set(registry, [[%{pid: 4_000_001, alive: :live, status: "idle"}]])
    :ok = Registry.refresh(registry)
    :ok = Registry.fail_rows(registry, {:unknown, {:timeout, @step}})

    pass(c.mailbox)
    refute_received {:turn_checked, _}
    assert is_reference(:sys.get_state(c.mailbox).pass_timer)

    assert_receive {:turn_checked, :ok}, scaled(10_000)
  end

  # A turn running is an answer: its end cues, and no timer is asked for.
  test "a look that reads the turn running asks no timer" do
    registry = start_supervised!({Registry, self()})
    inlet = start_supervised!({Inlet, self()})
    c = start([[]], registry: registry, inlet: inlet)
    :ok = Registry.set(registry, [[%{pid: 4_000_001, alive: :live, status: "busy"}]])
    :ok = Registry.refresh(registry)

    pass(c.mailbox)
    refute_received {:turn_checked, _}
    assert :sys.get_state(c.mailbox).pass_timer == nil
  end

  test "a registry cue alone moves a row once its busy addressee's session file reads idle" do
    registry = start_supervised!({Registry, self()})
    inlet = start_supervised!({Inlet, self()})
    c = start([[]], registry: registry, inlet: inlet)
    file = %{pid: 4_000_001, alive: :live}

    # r1's turn runs: a pass reads it so, and types nothing.
    :ok = Registry.set(registry, [[Map.put(file, :status, "busy")]])
    :ok = Registry.refresh(registry)
    pass(c.mailbox)
    refute_received {:turn_checked, _}

    # The Registry reads the file idle, stores it, and cues: no other cue comes.
    :ok = Registry.set(registry, [[Map.put(file, :status, "idle")]])
    :ok = Registry.refresh(registry)
    flush_reads()
    pass(c.mailbox, "registry:test:work")

    # The pass read the stored rows; the one read of the registry before the hand-on's check
    # was the hand-on's own. That hand-on's refusal starts the next pass at once, which reads
    # again after the check, so those reads are not counted.
    assert reads_before_check() == 1
  end

  test "registry cues during a pass cost one more pass, which reads after the last" do
    registry = start_supervised!({Registry, self()})
    c = start([[]], registry: registry)
    flush(:registry_rows)
    :ok = :sys.suspend(registry)

    try do
      # The pass waits on the held Registry for the rows; five more cues come meanwhile.
      Mailbox.cue(c.mailbox, %{topic: "registry:test:work"})
      {:ok, _} = await(fn -> if busy?(c.mailbox), do: {:ok, true} end, scaled(5_000))
      for _ <- 1..5, do: Mailbox.cue(c.mailbox, %{topic: "registry:test:work"})
      # Each looks only, and they share one pass after this one.
      assert %{again: :looks} = :sys.get_state(c.mailbox)
    after
      :sys.resume(registry)
    end

    idle(c.mailbox)
    assert flush(:registry_rows) == 2
  end

  # F-844: a refused hand-on is not settled at once. Before, the settle read the stored rows as
  # idle and handed the row on again, for as long as the part refused. The `:pass` timer's pass
  # tries it again, with no other cue.
  test "a typed write the Inlet keeps refusing is tried once a pass, and goes once it takes it" do
    registry = start_supervised!({Registry, self()})
    inlet = start_supervised!({Inlet, self()})
    c = start([[]], registry: registry, inlet: inlet)
    [id] = c.ids
    :ok = Registry.set(registry, [[%{pid: 4_000_001, alive: :live, status: "idle"}]])
    :ok = Registry.refresh(registry)

    pass(c.mailbox)
    assert_receive {:turn_checked, :ok}, scaled(10_000)
    rests(c, id, Store.text(:not_played))

    # The Inlet takes it now: the timer's pass types it, and no cue comes.
    :ok = Inlet.answer(inlet, {:ok, :sent})
    assert {:ok, _} = await(fn -> sent(c, id, "typed") end, scaled(10_000))
  end

  test "a waiter's hand-on that Intake refuses is tried once a pass, and goes once it takes it" do
    intake = start_supervised!({Intake, {self(), {:ok, true}}})
    :ok = Intake.deliver(intake, {:refused, :no_waiter})
    c = start([[]], intake: intake)
    [id] = c.ids

    pass(c.mailbox)
    assert_receive :deliver, scaled(10_000)
    rests(c, id, Store.text(:no_waiter))

    :ok = Intake.deliver(intake, {:ok, :sent})
    assert {:ok, _} = await(fn -> sent(c, id, "waiter") end, scaled(10_000))
  end

  test "a turn that starts after the pass's registry read is refused at the hand-on" do
    registry = start_supervised!({Registry, self()})
    inlet = start_supervised!({Inlet, self()})
    c = start([[]], registry: registry, inlet: inlet)
    [id] = c.ids

    # r1's session file reads idle at the Registry's own read, which the pass's look reads, and
    # busy at every read after it: its turn started between that read and the hand-on's.
    file = %{pid: 4_000_001, alive: :live}

    :ok =
      Registry.set(registry, [[Map.put(file, :status, "idle")], [Map.put(file, :status, "busy")]])

    :ok = Registry.refresh(registry)
    pass(c.mailbox)

    # The pass read the turn ended and marked the row; the hand-on read it running, and typed
    # nothing.
    assert_receive {:turn_checked, {:refused, :running}}, scaled(10_000)
    # A later pass reads the turn running itself, and may note so before the row is looked at.
    noted = [Store.text({:turn, :running}), "running"]

    assert {:ok, %{status: "queued", via: nil}} =
             await(
               fn ->
                 row = Table.get(c.mt, id)
                 if row.attempt in noted, do: {:ok, row}, else: row
               end,
               scaled(10_000)
             )
  end

  # Addressees r1, r2, …, one per entry of `rows`, each with a transcript and one row: queued
  # with `[]`, else with those fields. `opts`: `intake:` in place of the parts' stand-in, and
  # `registry:` adds the typed transport, with `inlet:` or else the parts' stand-in;
  # `read_bound:` and `notify:` go to `Mailbox`.
  defp start(rows, opts) do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work", "next"])
    {:ok, config} = Accounts.config_dir(accounts, "work")
    cwd = Path.join(dir, "work")
    File.mkdir_p!(cwd)
    {:ok, sessions} = Agents.open(db)

    recipients =
      for n <- 1..length(rows) do
        r = %{name: "r#{n}", sid: "sid-r#{n}", pid: 4_000_000 + n}
        r = Map.put(r, :agent, agent(sessions, cwd, r))
        {:ok, path} = Transcripts.path(config, cwd, r.sid)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, ~s({"type":"user","message":{"content":"hello"}}\n))
        Map.put(r, :path, path)
      end

    tail = hanging_tail(dir)
    programs = programs(host(), %{tail: tail})

    transcripts =
      start_supervised!({Transcripts, programs: programs, accounts: ["work"], db: db})

    {:ok, %{failed: []}} =
      Transcripts.read(transcripts, Enum.map(recipients, &{"work", &1.sid, &1.path}),
        timeout: scaled(30_000)
      )

    {:ok, mt} = Table.open(db)
    ids = for {r, fields} <- Enum.zip(recipients, rows), do: open(mt, r, fields)
    parts = start_supervised!({Parts, nil})

    tree =
      [%{name: "lead", project: "app", parent: nil}] ++
        for(r <- recipients, do: %{name: r.name, project: "app", parent: "lead"})

    typed =
      if opts[:registry],
        do: [inlet: opts[:inlet] || parts, registry: opts[:registry]],
        else: []

    mailbox =
      start_supervised!(
        {Mailbox,
         [
           db: db,
           grants: Grants.new(fn -> tree end),
           stream: parts,
           sessions_db: db,
           host: "test",
           intake: opts[:intake] || parts,
           transcripts: transcripts,
           accounts: accounts,
           take_bound: 600_000
         ] ++ typed ++ Keyword.take(opts, [:read_bound, :notify])}
      )

    idle(mailbox)

    %{
      mailbox: mailbox,
      mt: mt,
      transcripts: transcripts,
      ids: ids,
      paths: Enum.map(recipients, & &1.path),
      agents: Enum.map(recipients, & &1.agent),
      sessions: sessions,
      accounts: accounts,
      cwd: cwd
    }
  end

  # One pass, cued as a transcripts cue does, or as `topic`'s: its time from the cue to its end.
  defp pass(mailbox, topic \\ "transcripts:test:work") do
    started = System.monotonic_time(:millisecond)
    Mailbox.cue(mailbox, %{topic: topic})
    await(fn -> if busy?(mailbox), do: {:ok, true} end, scaled(5_000))
    idle(mailbox)
    System.monotonic_time(:millisecond) - started
  end

  defp flush_reads, do: flush(:registry_read)

  # Row `id`'s hand-on was refused with `attempt`, and the Mailbox rests: the row is due again,
  # no pass and no hand-on runs, and the `:pass` timer is armed. A settle at once never lets it
  # rest. The answer's write, its settle and that settle's next hand-on each start before the
  # `:sys` call is taken, so such a Mailbox always shows a pass or a hand-on under way. The
  # timer's own pass may run meanwhile, on a slow host: the check then holds after its refusal.
  defp rests(c, id, attempt) do
    {:ok, _} =
      await(
        fn ->
          row = Table.get(c.mt, id)
          state = :sys.get_state(c.mailbox)

          rests =
            match?(%{status: "queued", attempt: ^attempt}, row) and state.hands == %{} and
              state.pass == nil and is_reference(state.pass_timer)

          if rests, do: {:ok, row}, else: {row, Map.take(state, [:hands, :pass, :pass_timer])}
        end,
        scaled(10_000)
      )
  end

  # Row `id` handed on by `via`, and the write answered sent: its attempt is cleared. A refused
  # try's mark shows `sending` too, with its last attempt still on it.
  defp sent(c, id, via) do
    row = Table.get(c.mt, id)

    if match?(%{status: "sending", via: ^via, attempt: nil}, row),
      do: {:ok, row},
      else: row
  end

  # The registry reads told before the first `{:turn_checked, :ok}`, in the order they came:
  # the Inlet's check reads in the Inlet's step, so its read is told before its answer.
  defp reads_before_check(n \\ 0) do
    receive do
      :registry_read -> reads_before_check(n + 1)
      {:turn_checked, :ok} -> n
    after
      scaled(10_000) -> flunk("no turn check came; #{n} registry reads before")
    end
  end

  # How many `message`s are in the test's mailbox now, each taken out.
  defp flush(message, n \\ 0) do
    receive do
      ^message -> flush(message, n + 1)
    after
      0 -> n
    end
  end

  # The rows `Mailbox` announced, in order, each taken out.
  defp flush_cues(ids \\ []) do
    receive do
      {:cue, %{topic: "mailbox", ids: more}} -> flush_cues(ids ++ more)
      {:cue, _other} -> flush_cues(ids)
    after
      0 -> ids
    end
  end

  defp agent(sessions, cwd, r) do
    id =
      Agents.starting(sessions, %{
        host: "test",
        name: r.name,
        role: "parent",
        account: "work",
        cwd: cwd,
        project: "app",
        socket: r.name
      })

    :ok = Agents.update(sessions, id, status: "running", pid: r.pid, session_id: r.sid)
    id
  end

  # The host's tail, except that a read of a file with a `.hang` file beside it waits while that
  # is there (at most 60 s), as a file that never answers. Each read that ended leaves a `.read`
  # file beside its file.
  defp hanging_tail(dir) do
    tail = Path.join(dir, "hanging-tail")

    File.write!(tail, """
    #!#{program!(:sh)}
    for a; do p=$a; done
    i=0
    while [ -e "$p.hang" ] && [ $i -lt 1200 ]; do sleep 0.05; i=$((i + 1)); done
    #{program!(:tail)} "$@"
    status=$?
    : > "$p.read"
    exit $status
    """)

    File.chmod!(tail, 0o755)
    tail
  end

  defp hang(paths) do
    for path <- paths, do: File.write!(path <> ".hang", "")
    on_exit(fn -> for path <- paths, do: File.rm(path <> ".hang") end)
  end

  # The user line a turn starts with when it takes the row stored under `uuid`.
  defp took(uuid) do
    content = "go on\\n\\n" <> Transport.Waiter.mark(uuid)
    ~s({"type":"user","message":{"role":"user","content":"#{content}"}}\n)
  end

  defp open(mt, r, fields) do
    row = %{from: "lead", to: r.name, text: "go on", uuid: "m-" <> r.name, kind: "msg"}
    id = Table.store(mt, row)
    if fields != [], do: Table.update(mt, id, [session_id: r.sid, at: r.pid] ++ fields)
    id
  end

  defp open_now(mt), do: Enum.map(Table.open_rows(mt), &Map.take(&1, [:id, :status, :via]))

  defp busy?(mailbox), do: :sys.get_state(mailbox).pass != nil

  defp idle(mailbox) do
    {:ok, _} =
      await(
        fn -> if match?(%{pass: nil, again: nil}, :sys.get_state(mailbox)), do: {:ok, true} end,
        scaled(60_000)
      )
  end
end
