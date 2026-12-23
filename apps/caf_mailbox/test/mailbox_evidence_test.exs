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
  What a settle pass reads of the other parts (F-767). Each row's evidence asks the
  transcripts' reader with a 5 s bound of its own, so while the reader is busy a pass over N
  rows waits about N times 5 s, every row reads `:unread`, and the pass's warning names the
  calls that timed out. The pass's looks and its `now` rows' turns share one registry read,
  and a hand-on reads its own, so a turn that starts after the pass's read is refused there
  (`Delivery.tla`'s `Mark` asks for `Ended(a)` in the hand-on's step).
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Accounts, Grants, Mailbox, Store, Transcripts}
  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.MailboxEvidenceTest.{Inlet, Parts, Registry}
  alias CodingAgentFramework.Sessions.Table, as: Agents

  # `Mailbox`'s own bound on each evidence call: fixed, not scaled, since it is the claim.
  @step 5_000

  test "a busy reader costs each row's evidence its own 5 s, and the warning names the call" do
    now = System.os_time(:millisecond)

    # Two `now` rows unknown, their bound passed and their grace far off; one waiter's row.
    rows = [
      [status: "unknown", via: "tool_context", sent_at: now - 11_000],
      [status: "unknown", via: "tool_context", sent_at: now - 11_000],
      [status: "sending", via: "waiter", sent_at: now, from_byte: 0]
    ]

    c = start(rows, [])
    before = open_now(c.mt)

    # The reader is held: every call to it waits until its caller's bound.
    :ok = :sys.suspend(c.transcripts)

    {ms, log} =
      try do
        with_log(fn -> pass(c.mailbox) end)
      after
        :sys.resume(c.transcripts)
      end

    assert ms >= 3 * @step, "the pass took #{ms} ms"
    assert log =~ "3 rows' evidence"
    assert log =~ "(3 calls timed out: Transcripts.read 3)"
    # Unread, each row decided nothing.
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
  # with `[]`, else with those fields. `typed` given a registry adds the typed transport, with
  # its `inlet:` or else the parts' stand-in, which nothing reaches while no turn reads ended.
  defp start(rows, typed) do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work"])
    {:ok, config} = Accounts.config_dir(accounts, "work")
    cwd = Path.join(dir, "work")
    File.mkdir_p!(cwd)
    {:ok, sessions} = Agents.open(db)

    recipients =
      for n <- 1..length(rows) do
        r = %{name: "r#{n}", sid: "sid-r#{n}", pid: 4_000_000 + n}
        agent(sessions, cwd, r)
        {:ok, path} = Transcripts.path(config, cwd, r.sid)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, ~s({"type":"user","message":{"content":"hello"}}\n))
        Map.put(r, :path, path)
      end

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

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
      if typed[:registry],
        do: [inlet: typed[:inlet] || parts, registry: typed[:registry]],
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
           intake: parts,
           transcripts: transcripts,
           accounts: accounts,
           take_bound: 600_000
         ] ++ typed}
      )

    idle(mailbox)
    %{mailbox: mailbox, mt: mt, transcripts: transcripts, ids: ids}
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
