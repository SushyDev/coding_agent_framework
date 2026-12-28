defmodule CodingAgentFramework.MailboxPassMeasureTest.Parts do
  @moduledoc false
  # Plays `Intake` and `Stream`: no waiter is held, so a `now` row's turn has not ended, and
  # Stream holds the delegates' folds. A request it does not play is refused, and named.
  use GenServer

  def start_link(folds), do: GenServer.start_link(__MODULE__, folds)

  @impl true
  def init(folds), do: {:ok, folds}

  @impl true
  def handle_call({:waiter?, _account, _session}, _from, s), do: {:reply, {:ok, false}, s}
  def handle_call(:read, _from, s), do: {:reply, {:ok, %{ids: []}}, s}
  def handle_call(:rows, _from, s), do: {:reply, {:ok, %{rows: s, unreadable: []}}, s}
  def handle_call(other, _from, s), do: {:reply, {:refused, {:not_played, other}}, s}
end

defmodule CodingAgentFramework.MailboxPassMeasureTest do
  # One settle pass of `Mailbox` over a store like the field's (F-767): many settled rows, a few
  # dozen open ones, long transcripts and several addressees. It cues passes as a transcripts
  # cue does, and traces each: its read in a task and its apply in `Mailbox`, every
  # `Store.query/3` in either, and every `Transcripts` call with the bytes it moved.
  # Not a gate: `mix test --only measure apps/caf_mailbox/test/mailbox_pass_measure_test.exs`.
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Grants, Mailbox, Store, Transcripts}
  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.MailboxPassMeasureTest.Parts
  alias CodingAgentFramework.Sessions.Table, as: Agents
  alias CodingAgentFramework.Stream.Fold

  @moduletag :measure
  @moduletag timeout: 3_600_000

  # Interactive addressees, each with a transcript of `@transcript_mb` MB. The first half have
  # an unknown `now` row, the rest a waiter's row sending; `@queued` more wait behind each.
  @recipients 8
  @transcript_mb 8
  @queued 3
  # Headless delegates whose folds Stream holds, each with `@turns` ended turns, all answered.
  @delegates 8
  @turns 300
  # Settled rows in all, the delegates' messages and replies among them.
  @settled 20_000
  @passes 3

  @traced [{Store, :query, 3}, {Mailbox, :reads, 4}, {Mailbox, :applied, 2}] ++
            for(
              f <- [read: 3, text: 5, session: 4, offset: 4],
              do: {Transcripts, elem(f, 0), elem(f, 1)}
            )

  test "one settle pass over a store like the field's" do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work"])
    {:ok, config} = Accounts.config_dir(accounts, "work")
    cwd = Path.join(dir, "work")
    File.mkdir_p!(cwd)
    {:ok, sessions} = Agents.open(db)

    recipients =
      for n <- 1..@recipients do
        name = "r#{n}"
        sid = "sid-" <> name
        pid = 4_000_000 + n
        agent(sessions, cwd, name, "running", pid, sid)
        {:ok, path} = Transcripts.path(config, cwd, sid)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, transcript(@transcript_mb))
        %{name: name, sid: sid, pid: pid, path: path, size: File.stat!(path).size}
      end

    agent(sessions, cwd, "idle", "stopped", nil, "sid-idle")

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    {:ok, %{failed: []}} =
      Transcripts.read(transcripts, Enum.map(recipients, &{"work", &1.sid, &1.path}),
        timeout: 600_000
      )

    {:ok, mt} = Table.open(db)
    {build_ms, open} = ms(fn -> build(mt, recipients) end)

    folds =
      for d <- 1..@delegates do
        messages =
          Map.new(1..@turns, &{"d#{d}-u#{&1}", %{state: :delivered, result: %{text: "done"}}})

        Map.merge(Fold.new(), %{session: "sid-d#{d}", session_id: "sid-d#{d}", messages: messages})
      end

    parts = start_supervised!({Parts, folds})
    tree = for n <- ["lead", "idle" | Enum.map(recipients, & &1.name)], do: tree_row(n)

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

    # The start's own pass, and any it asked for, end before a pass is measured.
    idle(mailbox)
    before = open_now(mt)
    assert length(before) == open

    IO.puts(
      "\nF-767 measure: #{count(mt)} rows (#{open} open, built in #{build_ms} ms), " <>
        "#{@recipients} addressees with #{@transcript_mb} MB transcripts, " <>
        "#{@delegates} folds of #{@turns} ended turns"
    )

    for k <- 1..@passes do
      events = traced_pass(mailbox)
      IO.puts(report(k, events))
      idle(mailbox)
    end

    # The passes measured changed no row: each read the same store.
    assert open_now(mt) == before
  end

  defp agent(sessions, cwd, name, status, pid, sid) do
    id =
      Agents.starting(sessions, %{
        host: "test",
        name: name,
        role: "parent",
        account: "work",
        cwd: cwd,
        project: "app",
        socket: name
      })

    :ok = Agents.update(sessions, id, status: status, pid: pid, session_id: sid)
  end

  defp tree_row("lead"), do: %{name: "lead", project: "app", parent: nil}
  defp tree_row(name), do: %{name: name, project: "app", parent: "lead"}

  # About `mb` MB of a session's lines, none of them a row's marker.
  defp transcript(mb) do
    text = String.duplicate("work goes on. ", 70)

    line =
      JSON.encode!(%{type: "assistant", message: %{content: [%{type: "text", text: text}]}}) <>
        "\n"

    :binary.copy(line, div(mb * 1_000_000, byte_size(line)))
  end

  # The settled rows, then the open ones; answers the count of open rows.
  defp build(mt, recipients) do
    Store.transaction(mt, fn ->
      for d <- 1..@delegates, t <- 1..@turns do
        uuid = "d#{d}-u#{t}"
        settled(mt, "lead", "d#{d}", uuid, "sid-d#{d}")
        reply(mt, "d#{d}", "lead", uuid)
      end

      filler = div(@settled - 2 * @delegates * @turns, 2)

      for i <- 1..filler do
        r = Enum.at(recipients, rem(i, @recipients))
        uuid = "f-#{i}"
        settled(mt, "lead", r.name, uuid, r.sid)
        reply(mt, r.name, "lead", uuid)
      end
    end)

    now = System.os_time(:millisecond)
    {nows, waiters} = Enum.split(recipients, div(@recipients, 2))

    # Its bound passed before the start, its grace (the take bound) far from passing: unknown.
    for r <- nows,
        do:
          open(mt, r, "now-" <> r.name,
            status: "unknown",
            via: "tool_context",
            session_id: r.sid,
            at: r.pid,
            sent_at: now - 11_000
          )

    for r <- waiters,
        do:
          open(mt, r, "wait-" <> r.name,
            status: "sending",
            via: "waiter",
            session_id: r.sid,
            at: r.pid,
            sent_at: now,
            from_byte: r.size
          )

    for r <- recipients, q <- 1..@queued, do: open(mt, r, "q-#{r.name}-#{q}", [])
    for q <- 1..4, do: open(mt, %{name: "idle"}, "q-idle-#{q}", [])
    @recipients + @recipients * @queued + 4
  end

  defp settled(mt, from, to, uuid, sid) do
    id = Table.store(mt, %{from: from, to: to, text: "go on", uuid: uuid, kind: "msg"})
    Table.update(mt, id, status: "delivered", session_id: sid, via: "waiter")
  end

  defp reply(mt, from, to, uuid) do
    row = %{from: from, to: to, text: "done", uuid: uuid <> "-a", kind: "reply"}
    Table.store(mt, Map.merge(row, %{reply_to: uuid, status: "delivered"}))
  end

  defp open(mt, r, uuid, fields) do
    id = Table.store(mt, %{from: "lead", to: r.name, text: "go on", uuid: uuid, kind: "msg"})
    if fields != [], do: Table.update(mt, id, fields)
  end

  defp open_now(mt), do: Enum.map(Table.open_rows(mt), &Map.take(&1, [:id, :status, :via]))

  defp count(mt), do: length(Table.rows(mt))

  defp idle(mailbox) do
    {:ok, _} =
      await(
        fn -> if match?(%{pass: nil, again: nil}, state_of(mailbox)), do: {:ok, true} end,
        scaled(600_000)
      )
  end

  # One pass, cued as a transcripts cue does, traced from the cue to its apply's end.
  defp traced_pass(mailbox) do
    spec = [{:_, [], [{:return_trace}]}]
    for mfa <- @traced, do: :erlang.trace_pattern(mfa, spec, [:local])
    :erlang.trace(mailbox, true, [:call, :monotonic_timestamp, :set_on_spawn])
    started = System.monotonic_time()
    Mailbox.cue(mailbox, %{topic: "transcripts:test:work"})
    events = collect(mailbox, [])
    :erlang.trace(mailbox, false, [:all])
    for mfa <- @traced, do: :erlang.trace_pattern(mfa, false, [:local])
    [{:started, started} | Enum.reverse(events)]
  end

  defp collect(mailbox, events) do
    receive do
      {:trace_ts, ^mailbox, :return_from, {Mailbox, :applied, 2}, _, ts} = e ->
        [e | events] |> then(&[{:ended, ts} | &1])

      {:trace_ts, _, _, _, _} = e ->
        collect(mailbox, [e | events])

      {:trace_ts, _, _, _, _, _} = e ->
        collect(mailbox, [e | events])
    after
      600_000 -> flunk("no pass ended within 10 minutes")
    end
  end

  # Each traced call, paired with its return on its own process: {mfa, process, us, args, value}.
  defp calls(events) do
    {done, _stacks} =
      Enum.reduce(events, {[], %{}}, fn
        {:trace_ts, pid, :call, {m, f, args}, ts}, {done, stacks} ->
          {done,
           Map.update(
             stacks,
             pid,
             [{{m, f, length(args)}, args, ts}],
             &[{{m, f, length(args)}, args, ts} | &1]
           )}

        {:trace_ts, pid, :return_from, mfa, value, ts}, {done, stacks} ->
          case Map.get(stacks, pid, []) do
            [{^mfa, args, at} | rest] ->
              {[{mfa, pid, us(ts - at), args, value} | done], Map.put(stacks, pid, rest)}

            _ ->
              {done, stacks}
          end

        _, acc ->
          acc
      end)

    Enum.reverse(done)
  end

  defp report(k, [{:started, started} | events]) do
    {:ended, ended} = List.last(events)
    calls = calls(events)
    pass = fn f -> Enum.find(calls, &match?({{Mailbox, ^f, _}, _, _, _, _}, &1)) end
    {_, reader, read_us, _, _} = pass.(:reads)
    {_, _, apply_us, _, _} = pass.(:applied)
    queries = for {{Store, :query, 3}, pid, us, [_db, sql, _], _} <- calls, do: {pid, us, sql}
    {in_read, in_apply} = Enum.split_with(queries, &(elem(&1, 0) == reader))

    "pass #{k}: #{ms_of(us(ended - started))} ms from the cue; read #{ms_of(read_us)} ms " <>
      "in its task, apply #{ms_of(apply_us)} ms in Mailbox\n" <>
      "  store in the read: #{store(in_read)}\n  store in the apply: #{store(in_apply)}\n" <>
      top(in_read ++ in_apply) <> transcripts(calls)
  end

  defp store(queries) do
    {writes, reads} = Enum.split_with(queries, fn {_, _, sql} -> not select?(sql) end)

    "#{length(reads)} reads #{ms_of(sum(reads))} ms, #{length(writes)} writes #{ms_of(sum(writes))} ms"
  end

  defp select?(sql), do: String.starts_with?(sql, "SELECT")

  defp top(queries) do
    queries
    |> Enum.group_by(fn {_, _, sql} -> shape(sql) end)
    |> Enum.map(fn {shape, qs} -> {sum(qs), length(qs), shape} end)
    |> Enum.sort(:desc)
    |> Enum.take(6)
    |> Enum.map_join(fn {us, n, shape} -> "    #{ms_of(us)} ms in #{n}: #{shape}\n" end)
  end

  # A statement's shape: its columns and its marks left out, so each call of one counts once.
  defp shape(sql) do
    sql
    |> String.replace(~r/^SELECT .*? FROM/, "SELECT … FROM")
    |> String.replace(~r/\?\d+(,\?\d+)*/, "?")
    |> String.slice(0, 150)
  end

  defp transcripts(calls) do
    for f <- [:read, :text, :session, :offset], reduce: "" do
      acc ->
        cs = for {{Transcripts, ^f, _}, _, us, _, value} <- calls, do: {us, value}
        bytes = for {_, {:ok, %{bytes: b}}} <- cs, reduce: 0, do: (n -> n + byte_size(b))
        more = if f == :text, do: ", #{bytes} bytes", else: ""

        if cs == [],
          do: acc,
          else: acc <> "  Transcripts.#{f}: #{length(cs)} calls, #{ms_of(sum(cs))} ms#{more}\n"
    end
  end

  defp sum(items), do: items |> Enum.map(&us_of/1) |> Enum.sum()
  defp us_of({_, us, _}), do: us
  defp us_of({us, _}), do: us
  defp us(native), do: System.convert_time_unit(native, :native, :microsecond)
  defp ms_of(us), do: Float.round(us / 1000, 1)

  defp ms(fun) do
    started = System.monotonic_time(:millisecond)
    value = fun.()
    {System.monotonic_time(:millisecond) - started, value}
  end
end
