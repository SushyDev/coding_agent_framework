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

defmodule CodingAgentFramework.MailboxEvidenceTest do
  @moduledoc """
  A settle pass while the transcripts' reader is busy (F-767). Each row's evidence asks the
  reader with a 5 s bound of its own, so a pass over N rows waits about N times 5 s, and
  every row reads `:unread` and decides nothing. The pass's warning names the calls that
  timed out.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Accounts, Grants, Mailbox, Transcripts}
  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.MailboxEvidenceTest.Parts
  alias CodingAgentFramework.Sessions.Table, as: Agents

  # `Mailbox`'s own bound on each evidence call: fixed, not scaled, since it is the claim.
  @step 5_000

  test "a busy reader costs each row's evidence its own 5 s, and the warning names the call" do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work"])
    {:ok, config} = Accounts.config_dir(accounts, "work")
    cwd = Path.join(dir, "work")
    File.mkdir_p!(cwd)
    {:ok, sessions} = Agents.open(db)

    recipients =
      for n <- 1..3 do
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
    [r1, r2, r3] = recipients
    now = System.os_time(:millisecond)
    # Two `now` rows unknown, their bound passed and their grace far off; one waiter's row.
    for r <- [r1, r2],
        do: open(mt, r, status: "unknown", via: "tool_context", sent_at: now - 11_000)

    open(mt, r3, status: "sending", via: "waiter", sent_at: now, from_byte: 0)

    parts = start_supervised!({Parts, nil})

    tree =
      [%{name: "lead", project: "app", parent: nil}] ++
        for(r <- recipients, do: %{name: r.name, project: "app", parent: "lead"})

    mailbox =
      start_supervised!(
        {Mailbox,
         db: db,
         grants: Grants.new(fn -> tree end),
         stream: parts,
         sessions_db: db,
         host: "test",
         intake: parts,
         transcripts: transcripts,
         accounts: accounts,
         take_bound: 600_000}
      )

    idle(mailbox)
    before = open_now(mt)

    # The reader is held: every call to it waits until its caller's bound.
    :ok = :sys.suspend(transcripts)

    {ms, log} =
      try do
        with_log(fn ->
          started = System.monotonic_time(:millisecond)
          Mailbox.cue(mailbox, %{topic: "transcripts:test:work"})
          await(fn -> if busy?(mailbox), do: {:ok, true} end, scaled(5_000))
          idle(mailbox)
          System.monotonic_time(:millisecond) - started
        end)
      after
        :sys.resume(transcripts)
      end

    assert ms >= 3 * @step, "the pass took #{ms} ms"
    assert log =~ "3 rows' evidence"
    assert log =~ "(3 calls timed out: Transcripts.read 3)"
    # Unread, each row decided nothing.
    assert open_now(mt) == before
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
    Table.update(mt, id, [session_id: r.sid, at: r.pid] ++ fields)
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
