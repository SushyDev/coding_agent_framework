defmodule CodingAgentFramework.TrackerStartMeasureTest do
  @moduledoc """
  What the `Tracker`'s first read of each large source costs on a made database (F-856): the
  tables that grow with use filled with many rows, each read as the tree's source reads it.
  The read is split into the query (the time inside SQLite's NIF, by call-time tracing) and
  the decode (the rest of the read: rows to maps, columns to terms), and the fold is
  `Tracker.Fold.read/4`. Run it with `mix test --only measure`, and scale the rows with
  `CAF_MEASURE_SCALE` (1 by default). It prints a table; it asserts only that each read is
  whole.
  """
  use ExUnit.Case, async: false

  @moduletag :measure
  @moduletag timeout: 1_800_000

  alias CodingAgentFramework.{Acts, Intake, Sessions, TestHost, TurnCosts}
  alias CodingAgentFramework.Tracker.{Fold, TableSource}
  alias CodingAgentFramework.Transcripts.Fold, as: TranscriptFold
  alias Exqlite.Sqlite3

  @host "ws"
  @account "a"
  @sessions 3_000

  defp scale do
    case Integer.parse(System.get_env("CAF_MEASURE_SCALE", "1")) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  test "the first read of each large source: rows, query, decode, fold" do
    s = scale()
    db_path = Path.join(TestHost.test_dir(), "caf.db")

    sizes = %{
      acts: 200_000 * s,
      sessions: 5_000 * s,
      turn_costs: 500_000 * s,
      intake: 500_000 * s,
      transcripts: @sessions * s
    }

    {fill_ms, blob} = fill(db_path, sizes)
    IO.puts("\nmade #{inspect(sizes)} in #{fill_ms} ms; a fold is #{byte_size(blob)} bytes")

    sources = [
      {:acts, [table: Acts.Table, instance: "i"]},
      {:sessions, [table: Sessions.Table]},
      {:turn_costs, [table: TurnCosts]},
      {:intake, [table: Intake.Table, account: @account]},
      {:transcripts, [table: CodingAgentFramework.Transcripts.Table, account: @account]}
    ]

    IO.puts("source        rows    read ms  query ms  decode ms  fold ms")

    for {name, opts} <- sources do
      opts = opts ++ [db: db_path, host: @host]
      m = measure(opts)
      assert m.rows > 0, inspect(name)

      IO.puts(
        String.pad_trailing("#{name}", 12) <>
          Enum.map_join(
            [m.rows, ms(m.read), ms(m.query), ms(m.read - m.query), ms(m.fold)],
            &String.pad_leading("#{&1}", 10)
          )
      )
    end
  end

  # One read as the `Tracker`'s first: untraced for its time, then again with SQLite's NIF
  # traced for the time spent inside it, then the fold of the first read's rows.
  defp measure(opts) do
    d = TableSource.describe(opts)
    {:ok, source} = TableSource.open(opts)

    {outcome, read} = timed(fn -> TableSource.read(source, :all) end)
    {:ok, %{rows: rows}} = outcome
    query = nif_time(fn -> TableSource.read(source, :all) end)

    fold = Fold.source(Fold.new(), d.topic, d.scope, d.kind)
    {_, folded} = timed(fn -> Fold.read(fold, d.topic, :all, outcome) end)
    %{rows: length(rows), read: read, query: query, fold: folded}
  end

  defp nif_time(fun) do
    pattern = {Exqlite.Sqlite3NIF, :_, :_}
    :erlang.trace_pattern(pattern, true, [:call_time])
    :erlang.trace(self(), true, [:call])
    fun.()
    :erlang.trace(self(), false, [:call])

    us =
      for {f, a} <- Exqlite.Sqlite3NIF.__info__(:functions), reduce: 0 do
        acc ->
          case :erlang.trace_info({Exqlite.Sqlite3NIF, f, a}, :call_time) do
            {:call_time, list} when is_list(list) ->
              acc + Enum.sum(for {_pid, _n, sec, us} <- list, do: sec * 1_000_000 + us)

            _ ->
              acc
          end
      end

    :erlang.trace_pattern(pattern, false, [:call_time])
    us
  end

  defp timed(fun) do
    began = System.monotonic_time(:microsecond)
    result = fun.()
    {result, System.monotonic_time(:microsecond) - began}
  end

  defp ms(us), do: div(us, 1_000)

  # Each table opened by its own module, so it has its own schema and indexes (`turn_costs`
  # is made by the transcripts' open), then filled in
  # one transaction per table.
  defp fill(path, sizes) do
    {:ok, _} = Acts.Table.open(path)
    {:ok, _} = Sessions.Table.open(path)
    {:ok, idb} = Intake.Table.open(path)
    {:ok, tdb} = CodingAgentFramework.Transcripts.Table.open(path)
    {:ok, db} = Sqlite3.open(path)
    now = System.os_time(:millisecond)

    {_, us} =
      timed(fn ->
        insert(db, "acts", sizes.acts, &act(&1, now))
        insert(db, "agents", sizes.sessions, &agent(&1, now))
        insert(db, "turn_costs", sizes.turn_costs, &turn_cost(&1, now))
        insert(db, "intake_events", sizes.intake, &intake_event(&1, now))
        Intake.Table.start(idb, @host, now, 0)
      end)

    blob = :erlang.term_to_binary(transcript_fold())

    {_, tus} =
      timed(fn ->
        for chunk <- Enum.chunk_every(1..sizes.transcripts, 500) do
          rows =
            for i <- chunk,
                do: {"s#{i}", %{path: "/p/s#{i}.jsonl", fold: blob, rewrites: 0, problem: nil}}

          CodingAgentFramework.Transcripts.Table.write(tdb, @host, [{@account, rows}], now)
        end
      end)

    {ms(us + tus), blob}
  end

  defp insert(db, table, n, row) do
    columns = Keyword.keys(row.(1))
    marks = Enum.map_join(1..length(columns), ",", &"?#{&1}")
    sql = "INSERT INTO #{table} (#{Enum.join(columns, ",")}) VALUES (#{marks})"
    :ok = Sqlite3.execute(db, "BEGIN")
    {:ok, stmt} = Sqlite3.prepare(db, sql)

    for i <- 1..n do
      :ok = Sqlite3.bind(stmt, Keyword.values(row.(i)))
      :done = Sqlite3.step(db, stmt)
      :ok = Sqlite3.reset(stmt)
    end

    :ok = Sqlite3.release(db, stmt)
    :ok = Sqlite3.execute(db, "COMMIT")
  end

  # The values are of the sizes and shapes the writers store: ids as text, terms as JSON.
  defp act(i, now) do
    agent = "agent-#{rem(i, 300)}"

    [
      actor: agent,
      target: "agent-#{rem(i * 7, 300)}",
      state: "#{i}",
      act: Enum.at(~w(answer interrupt start end reopen resume grant_end), rem(i, 7)),
      start_id: "start-#{div(i, 5_000)}",
      status: "ended",
      outcome: "ok",
      reason: nil,
      answer: ~s({"choice":"yes","by":"#{agent}"}),
      detail: ~s({"prompt":#{i},"pane":"%#{rem(i, 90)}","text":"#{String.duplicate("x", 80)}"}),
      claimed_at: now - i,
      acted_at: now - i + 5,
      ended_at: now - i + 9,
      cleared_at: nil
    ]
  end

  defp agent(i, now) do
    [
      host: @host,
      name: "agent-#{i}",
      kind: Enum.at(~w(delegate main run), rem(i, 3)),
      parent: "agent-#{rem(i, 40)}",
      project: "p#{rem(i, 6)}",
      socket: "/run/sockets/agent-#{i}.sock",
      account: @account,
      cwd: "/work/p#{rem(i, 6)}/agent-#{i}",
      status: if(i > 5_000 * scale() - 30, do: "running", else: "ended"),
      session_id: "s#{i}",
      started_at: now - i * 1_000,
      updated_at: now - i * 900,
      ended_at: now - i * 800,
      repo: "p#{rem(i, 6)}",
      branch: "unit/u-#{i}",
      worktree: "/work/p#{rem(i, 6)}/agent-#{i}",
      options: ~s({"model":"opus","effort":"high","mode":"auto"}),
      model: "opus",
      meta: ~s({"title":"Unit #{i}","note":"#{String.duplicate("n", 120)}"}),
      title: "Unit #{i}",
      version: 3
    ]
  end

  defp turn_cost(i, now) do
    [
      host: @host,
      account: @account,
      session_id: "s#{rem(i, @sessions)}",
      message_id: "m#{i}",
      at: now - i * 100,
      model: "opus",
      input: 1_200,
      output: 400,
      cache_read: 90_000,
      cache_write: 2_000,
      cause_kind: "prompt",
      cause_id: "u#{div(i, 10)}",
      tools: ~s(["Bash","Read","Edit"]),
      agent: "agent-#{rem(i, @sessions)}",
      project: "p#{rem(i, 6)}",
      partial: 0,
      written_at: now - i * 100
    ]
  end

  defp intake_event(i, now) do
    event =
      Enum.at(~w(PreToolUse PostToolUse PreToolUse PostToolUse Stop UserPromptSubmit), rem(i, 6))

    [
      host: @host,
      account: @account,
      key: "k#{i}",
      event: event,
      session_id: "s#{rem(i, @sessions)}",
      data: ~s({"tool_name":"Bash","tool_input":{"command":"#{String.duplicate("c", 200)}"}}),
      decision: "allow",
      written_at: now - i * 50
    ]
  end

  # A session of 60 turns, each a prompt, a tool call, its result and a reply, as a transcript
  # file holds them, folded as `Transcripts` folds it.
  defp transcript_fold do
    bytes =
      for t <- 1..60, into: "" do
        at = "2026-11-25T09:00:00.000Z"
        id = "tu-#{t}"

        line(%{type: "user", uuid: "u#{t}", timestamp: at, message: %{content: "Do #{t}."}}) <>
          line(%{
            type: "assistant",
            uuid: "a#{t}",
            timestamp: at,
            message: %{
              id: "m-a#{t}",
              content: [%{type: "tool_use", id: id, name: "Bash", input: %{command: "ls #{t}"}}]
            }
          }) <>
          line(%{
            type: "user",
            uuid: "r#{t}",
            timestamp: at,
            message: %{
              content: [
                %{type: "tool_result", tool_use_id: id, content: String.duplicate("o", 500)}
              ]
            }
          }) <>
          line(%{
            type: "assistant",
            uuid: "b#{t}",
            timestamp: at,
            message: %{
              id: "m-b#{t}",
              stop_reason: "end_turn",
              content: [%{type: "text", text: String.duplicate("r", 300)}]
            }
          })
      end

    {:ok, fold} = TranscriptFold.take(TranscriptFold.new(), bytes)
    fold
  end

  defp line(map), do: JSON.encode!(map) <> "\n"
end
