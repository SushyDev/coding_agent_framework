defmodule CodingAgentFramework.MailboxUnspooledTest do
  @moduledoc """
  A message whose line's file can't be written, as on a full disk (F-1024): a real `Mailbox`,
  `Sessions` and `Stream`, where each cue of `Stream` goes to `Mailbox`, as in the app. A process
  between them counts the writes. The session's `out/` takes no file until the test lets it.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Grants, HeadlessStandIn, Mailbox, Sessions, SessionsSetup, Stream}
  alias CodingAgentFramework.Mailbox.Table

  # What the test is about: `Mailbox` writes the message once in this time, and `Stream`'s reads
  # alone try again. Its own timer for a refused row is 5 s, so a second write would show.
  @subject_watch 12_000

  defmodule Between do
    @moduledoc "Hands each request to the real `Stream`; tells the test of each message's write."
    use GenServer

    def start_link({stream, tell}), do: GenServer.start_link(__MODULE__, {stream, tell})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(
          {:write, session, {:message, uuid, _}, _} = request,
          _from,
          {stream, tell} = s
        ) do
      tell.(:before, session, uuid)
      answer = GenServer.call(stream, request, 30_000)
      tell.(answer, session, uuid)
      {:reply, answer, s}
    end

    def handle_call(request, _from, {stream, _} = s),
      do: {:reply, GenServer.call(stream, request, 30_000), s}
  end

  setup {SessionsSetup, :sessions}

  setup ctx do
    :ok = stop_supervised(Sessions)
    :ok = stop_supervised(Stream)
    test = self()
    # The mailbox's pid once it runs, and whether a write finds `out/` closed.
    box = start_supervised!(Supervisor.child_spec({Agent, fn -> {nil, false} end}, id: :box))

    cue = fn cue ->
      with {pid, _} when is_pid(pid) <- Agent.get(box, & &1), do: Mailbox.cue(pid, cue)
    end

    real = start_supervised!({Stream, Keyword.put(ctx.stream_opts, :notify, cue)})

    tell = fn
      :before, session, _uuid ->
        if Agent.get(box, &elem(&1, 1)), do: File.chmod!(out(ctx, session), 0o500)

      answer, _session, uuid ->
        send(test, {:written, uuid, System.monotonic_time(:millisecond), answer})
    end

    between = start_supervised!({Between, {real, tell}})
    sessions = start_supervised!({Sessions, Keyword.put(ctx.opts, :stream, between)})

    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    mopts = [db: db, grants: Grants.new(fn -> tree end), stream: between]
    mailbox = start_supervised!({Mailbox, mopts ++ [sessions_db: db, host: "test"]})
    Agent.update(box, fn {_, full} -> {mailbox, full} end)
    {:ok, mtable} = Table.open(db)

    on_exit(fn ->
      for dir <- Path.wildcard(Path.join(ctx.dir, "streams/*/out")), do: File.chmod(dir, 0o700)
    end)

    {:ok, stream: between, sessions: sessions, mailbox: mailbox, mtable: mtable, box: box}
  end

  test "Mailbox writes a message once, and it goes in once its file can be written", ctx do
    {:ok, %{session_id: sid}} = Task.await(start(ctx), scaled(60_000))
    {:ok, _} = await(fn -> if idle?(ctx, sid), do: {:ok, 1} end, scaled(10_000))
    full(ctx, true)

    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "second")
    %{uuid: uuid} = Table.get(ctx.mtable, id)
    writes = writes(uuid, System.monotonic_time(:millisecond) + @subject_watch, [])

    assert [{_, {:unknown, {:spool, :eacces}}}] = writes,
           "#{length(writes)} writes in #{@subject_watch} ms; the first answers: " <>
             inspect(Enum.take(writes, 3)) <> "; the row: " <> inspect(Table.get(ctx.mtable, id))

    assert %{status: "sending", attempt: attempt} = Table.get(ctx.mtable, id)
    assert JSON.decode!(attempt) == ["spool", "eacces"]

    open(ctx, sid)
    assert {:ok, _} = delivered(ctx, id)
    assert Enum.count(HeadlessStandIn.taken(ctx.dir), &(&1 == "message #{uuid}")) == 1
  end

  test "a start's first line goes in once its file can be written", ctx do
    full(ctx, true)
    start = start(ctx)
    assert_receive {:written, uuid, _, answer}, scaled(30_000)
    [dir] = Path.wildcard(Path.join(ctx.dir, "streams/*/out"))
    open(ctx, dir |> Path.dirname() |> Path.basename())

    assert {:ok, %{session_id: _}} = Task.await(start, scaled(120_000)),
           "the first write answered #{inspect(answer)}"

    assert writes(uuid, System.monotonic_time(:millisecond), []) == []
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{uuid}"]
  end

  # As `Delegates` does: the brief is marked for the start, which writes it as its first line.
  defp start(ctx) do
    {:ok, {:queued, _}} = Mailbox.brief(ctx.mailbox, "main", "d1", "Review it.", Stream.uuid())
    deadline = System.os_time(:millisecond) + 60_000
    launch = fn -> Mailbox.launch(ctx.mailbox, "d1", deadline, via: :stream) end
    {:ok, first} = await(launch, &match?(%{id: _}, &1))

    opts =
      Keyword.put(
        SessionsSetup.headless(ctx, :on_message),
        :first,
        Map.take(first, [:uuid, :text])
      )

    Task.async(fn ->
      answer = Sessions.start(ctx.sessions, "d1", ctx.account, opts)
      {:ok, _} = Mailbox.launched(ctx.mailbox, first.id, answer)
      answer
    end)
  end

  defp writes(uuid, until, seen) do
    receive do
      {:written, ^uuid, at, answer} -> writes(uuid, until, [{at, answer} | seen])
    after
      max(until - System.monotonic_time(:millisecond), 0) -> Enum.reverse(seen)
    end
  end

  defp full(ctx, full?), do: Agent.update(ctx.box, fn {pid, _} -> {pid, full?} end)

  defp open(ctx, session) do
    full(ctx, false)
    File.chmod!(out(ctx, session), 0o700)
  end

  defp out(ctx, session), do: Path.join([ctx.dir, "streams", session, "out"])

  defp idle?(ctx, sid) do
    {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
    Enum.any?(rows, &(&1.session == sid and &1.idle))
  end

  defp delivered(ctx, id) do
    check = fn ->
      row = Table.get(ctx.mtable, id)
      if row.status == "delivered", do: {:ok, row}, else: row
    end

    await(check, scaled(20_000))
  end
end
