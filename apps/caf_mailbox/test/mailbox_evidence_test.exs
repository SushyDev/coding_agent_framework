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

defmodule CodingAgentFramework.MailboxEvidenceTest.Registry do
  @moduledoc false
  # Plays `Registry`. Each read is told to the test, and makes the next session files the test
  # set (`set/2`) the ones its rows answer, as a real read refreshes them; the last set stays.
  # Until the test sets any, there is no session file, so no turn reads ended.
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  def set(registry, reads), do: GenServer.call(registry, {:set, reads})

  @impl true
  def init(test), do: {:ok, %{test: test, files: [], next: []}}

  @impl true
  def handle_call({:set, reads}, _from, s), do: {:reply, :ok, %{s | next: reads}}

  def handle_call(:read, _from, s) do
    send(s.test, :registry_read)
    s = with %{next: [files | next]} <- s, do: %{s | files: files, next: next}
    {:reply, {:ok, %{files: length(s.files), problems: 0, ids: []}}, s}
  end

  def handle_call({:rows, _account}, _from, s), do: {:reply, {:ok, %{rows: s.files}}, s}
end

defmodule CodingAgentFramework.MailboxEvidenceTest.Inlet do
  @moduledoc false
  # Plays `Inlet`'s typed write as far as its turn check, read in its own step as the real one
  # reads it, and tells the test the check's answer. It types nothing.
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  @impl true
  def init(test), do: {:ok, test}

  @impl true
  def handle_call({{:type, _session, _text, {_release, turn, _logged_out}, _buffer}, _, _}, _, t) do
    checked = turn.()
    send(t, {:turn_checked, checked})

    case checked do
      {:refused, why} -> {:reply, {:refused, {:turn, why}}, t}
      _ -> {:reply, {:refused, :not_played}, t}
    end
  end
end

defmodule CodingAgentFramework.MailboxEvidenceTest do
  @moduledoc """
  What a settle pass reads of the other parts (F-767). A row's transcript is read in the
  pass's own task, so a busy transcripts reader costs the pass nothing. A call to another
  part has a 5 s bound of its own, so while that part is busy a pass over N rows waits about
  N times 5 s, those rows decide nothing, and the pass's warning names the calls that timed
  out. The pass's looks and its `now` rows' turns share one registry read,
  and a hand-on reads its own, so a turn that starts after the pass's read is refused there
  (`Delivery.tla`'s `Mark` asks for `Ended(a)` in the hand-on's step).
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Accounts, Grants, Mailbox, Store, Transcripts}
  alias CodingAgentFramework.Mailbox.{Table, Transport}
  alias CodingAgentFramework.MailboxEvidenceTest.{Inlet, Parts, Registry}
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
  # again.
  test "a row is read in its own session's file after a move to another session" do
    now = System.os_time(:millisecond)
    c = start([[status: "sending", via: "waiter", sent_at: now, from_byte: 0]], [])
    [w] = c.ids
    [old] = c.paths
    [agent] = c.agents

    # r1's turn took its row in its session, sid-r1.
    File.write!(old, took("m-r1"), [:append])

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

  # The pass's transcript reads share 10 s, and each has its own 5 s. Two files that never
  # answer: r1's read has its 5 s and keeps its place; r3's is not reached, and the next pass
  # reads it first.
  test "a row the transcript total did not reach is read first in the next pass" do
    now = System.os_time(:millisecond)
    row = [status: "sending", via: "waiter", sent_at: now, from_byte: 0]
    c = start([row, row, row], [])
    [w1, _w2, w3] = c.ids
    [p1, p2, p3] = c.paths
    hang([p1, p2])
    File.write!(p3, took("m-r3"), [:append])

    with_log(fn -> pass(c.mailbox) end)
    unreached = :sys.get_state(c.mailbox).unreached
    assert MapSet.member?(unreached, w3)
    refute MapSet.member?(unreached, w1)
    assert %{status: "sending"} = Table.get(c.mt, w3)

    with_log(fn -> pass(c.mailbox) end)
    assert %{status: "delivered"} = Table.get(c.mt, w3)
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

  test "a busy Intake costs each now row's turn its own 5 s, and the warning names the call" do
    now = System.os_time(:millisecond)
    row = [status: "unknown", via: "tool_context", sent_at: now - 11_000]
    intake = start_supervised!(Supervisor.child_spec({Parts, nil}, id: :intake))
    c = start([row, row], intake: intake)
    before = open_now(c.mt)

    # Intake is held: each `now` row's turn asks it whether a waiter is held, and waits 5 s.
    :ok = :sys.suspend(intake)

    {ms, log} =
      try do
        with_log(fn -> pass(c.mailbox) end)
      after
        :sys.resume(intake)
      end

    assert ms >= 2 * @step, "the pass took #{ms} ms"
    assert log =~ "2 rows' evidence"
    assert log =~ "(2 calls timed out: Intake.waiter? 2)"
    # A turn not read ended decides nothing.
    assert open_now(c.mt) == before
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

    pass(c.mailbox)

    assert flush_reads() == 1
    # No turn read ended: nothing was marked.
    assert open_now(c.mt) == before
  end

  test "a turn that starts after the pass's registry read is refused at the hand-on" do
    registry = start_supervised!({Registry, self()})
    inlet = start_supervised!({Inlet, self()})
    c = start([[]], registry: registry, inlet: inlet)
    [id] = c.ids

    # r1's session file reads idle at the pass's read, and busy at every read after it: its
    # turn started between the pass's read and the hand-on's.
    file = %{pid: 4_000_001, alive: :live}

    :ok =
      Registry.set(registry, [[Map.put(file, :status, "idle")], [Map.put(file, :status, "busy")]])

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
  # `registry:` adds the typed transport, with `inlet:` or else the parts' stand-in.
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
         ] ++ typed}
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

  # One pass, cued as a transcripts cue does: its time from the cue to its end.
  defp pass(mailbox) do
    started = System.monotonic_time(:millisecond)
    Mailbox.cue(mailbox, %{topic: "transcripts:test:work"})
    await(fn -> if busy?(mailbox), do: {:ok, true} end, scaled(5_000))
    idle(mailbox)
    System.monotonic_time(:millisecond) - started
  end

  defp flush_reads(n \\ 0) do
    receive do
      :registry_read -> flush_reads(n + 1)
    after
      0 -> n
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
  # is there (at most 60 s), as a file that never answers.
  defp hanging_tail(dir) do
    tail = Path.join(dir, "hanging-tail")

    File.write!(tail, """
    #!#{program!(:sh)}
    for a; do p=$a; done
    i=0
    while [ -e "$p.hang" ] && [ $i -lt 1200 ]; do sleep 0.05; i=$((i + 1)); done
    exec #{program!(:tail)} "$@"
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
