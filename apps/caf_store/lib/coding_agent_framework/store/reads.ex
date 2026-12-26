defmodule CodingAgentFramework.Store.Reads do
  @moduledoc """
  Names a slow read of a store file (F-897), so a statement that walks whole tables is found
  from the log. `CodingAgentFramework.Store.query/4` calls it; it starts no process.

  Each process sums its reads by file and statement. A statement logs one line for either cause:

  - one read took `long:` ms or more (100 by default);
  - its reads took `share:` percent (5) of `every:` ms (60,000) together, so many reads of 20 ms
    are named as one long read is.

  After a line, the statement logs no other for `every:` ms. What it reads in that time is
  counted, and if that is a cause too, the first read after that time logs it.

  That does not bound processes that live for one read, such as a request's. So until `every:` ms
  after a process's first read, a cause with no read of `sure:` ms (500) logs for about one in 20
  only, and its line says so. `draw:` decides it, by default from a hash of the pid and the time.
  A cause not drawn stays counted: a process that lasts logs it at the statement's first read
  after that time.

      store: slow reads, 3 in 61204.0 ms: 301.5 ms in all, the longest 120.2 ms, 12 rows, of
      /srv/caf.db, in CodingAgentFramework.Acts: SELECT id FROM acts WHERE act = ?

  A read is a statement that begins with SELECT or WITH, in a transaction or not, on any
  connection. Its time runs from the start of the try that SQLite did not refuse as busy to its
  last row, so a wait for a lock does not count. It is time by the clock: a loaded host makes
  it longer. A read that raises is not counted.

  The line holds the statement's SQL text and never a bound value: this module is not given
  them. A value a part writes into the SQL itself would show, so parts bind every value. In the
  text each run of white space is one space, and each `?1`, or list of them, is one `?`, so `IN`
  lists of any length are one statement. It is cut to 300 characters.

  The counts are in the reading process's own dictionary, for at most 64 statements. When they
  are full, those whose `every:` has passed go; if none has, the new statement joins one shared
  count, whose line gives the statement of its longest read. Two connections to one file share
  their counts, so a part that opens the file for each read is counted as one that keeps it
  open. No connection is kept referred to, since one that is dropped closes when it is collected.
  """

  require Logger

  alias CodingAgentFramework.Store.Held
  alias Exqlite.Sqlite3

  @long 100
  @every 60_000
  @share 5
  @sure 500
  # In a process's first `every:`, one cause in this many logs.
  @one_in 20
  # Statements counted, texts and files remembered, and the longest SQL text remembered.
  @most 64
  @most_files 16
  @most_bytes 2_000
  @cut 300

  @doc false
  # A read of `sql` on `db` answered `rows` rows, from `at` to `done` in microseconds.
  def read(db, sql, rows, at, done, opts) do
    {first, files, texts, counts} = Process.get(__MODULE__, {at, %{}, %{}, %{}})
    {file, files} = file(files, db)
    {{text, _} = statement, texts} = statement(texts, sql)

    every = Keyword.get(opts, :every, @every)

    bounds = %{
      long: 1000 * Keyword.get(opts, :long, @long),
      every: 1000 * every,
      share: 10 * every * Keyword.get(opts, :share, @share),
      sure: 1000 * Keyword.get(opts, :sure, @sure),
      young: done - first < 1000 * every,
      draw: Keyword.get(opts, :draw, &draw/1)
    }

    {key, counts} = place(counts, {file, statement}, done, bounds)
    entry = counts |> Map.get(key) |> add(done - at, rows, at, {file, text})

    Process.put(
      __MODULE__,
      {first, files, texts, Map.put(counts, key, settle(entry, key, done, bounds))}
    )

    :ok
  end

  @doc false
  # Whether a cause of a young process logs: true for about one in 20 of `{pid, microseconds}`.
  def draw(at), do: :erlang.phash2(at, @one_in) == 0

  # {since, reads, sum, longest, rows, state, the longest's name}. The state is `:said` when a
  # line was logged at `since`, `:kept` when a cause was not drawn, else `:new`.
  defp add(nil, us, rows, at, name), do: {at, 1, us, us, rows, :new, name}

  defp add({from, n, sum, top, all, state, named}, us, rows, _at, name),
    do:
      {from, n + 1, sum + us, max(top, us), all + rows, state,
       if(us > top, do: name, else: named)}

  defp settle({from, _, _, _, _, _, name} = entry, key, done, bounds) do
    over = done - from >= bounds.every

    case if(slow?(entry, bounds), do: turn(entry, over, done, bounds), else: :none) do
      :none when over ->
        {done, 0, 0, 0, 0, :new, name}

      :none ->
        entry

      :kept ->
        put_elem(entry, 5, :kept)

      line ->
        say(entry, key, done, line)
        {done, 0, 0, 0, 0, :said, name}
    end
  end

  # What a cause does now: a line, a line that stands for others, nothing yet (`:kept`), or, in
  # the time after a line, `:none`. A cause is drawn once, or each later read would draw again.
  defp turn({_, _, _, top, _, state, _}, over, done, bounds) do
    cond do
      state == :said and not over -> :none
      not bounds.young or top >= bounds.sure -> :line
      state == :kept -> :kept
      bounds.draw.({self(), done}) -> :drawn
      true -> :kept
    end
  end

  defp slow?({_, n, sum, top, _, _, _}, bounds),
    do: n > 0 and (top >= bounds.long or sum >= bounds.share)

  # Where a statement counts. Full counts let go of those whose time has passed, and log what one
  # of them still held back.
  defp place(counts, key, _done, _bounds)
       when is_map_key(counts, key) or map_size(counts) < @most,
       do: {key, counts}

  defp place(counts, key, done, bounds) do
    {over, kept} = Map.split_with(counts, fn {_, e} -> done - elem(e, 0) >= bounds.every end)
    for {k, entry} <- over, slow?(entry, bounds), do: say(entry, k, done, :line)
    {if(map_size(kept) < @most, do: key, else: :others), kept}
  end

  defp say({from, n, sum, top, rows, _, {file, text}}, key, done, line) do
    others = if key == :others, do: "(statements past the #{@most} counted; the longest) "
    drawn = if line == :drawn, do: " (one of about #{@one_in} such lines)"

    Logger.warning(
      "store: slow reads#{drawn}, #{n} in #{ms(done - from)} ms: #{ms(sum)} ms in all, the longest " <>
        "#{ms(top)} ms, #{rows} rows, of #{file}, in #{Held.part()}: #{others}#{text}"
    )
  end

  defp ms(us), do: :erlang.float_to_binary(us / 1000, decimals: 1)

  # The connection's file, asked of SQLite once. The key is its reference as text, which cannot keep
  # the connection open as the reference itself would. A hash of the reference is no key: `phash2`
  # takes a part of it only, so connections opened at once often hash alike (F-942).
  defp file(files, db) do
    id = :erlang.ref_to_list(db)

    case files do
      %{^id => file} -> {file, files}
      _ -> remember(files, id, path(db), @most_files)
    end
  end

  defp path(db) do
    with {:ok, stmt} <- Sqlite3.prepare(db, "PRAGMA database_list") do
      try do
        case Sqlite3.fetch_all(db, stmt) do
          {:ok, [[_, _, file] | _]} when file not in [nil, ""] -> file
          {:ok, _} -> ":memory:"
          _ -> "an unknown file"
        end
      after
        Sqlite3.release(db, stmt)
      end
    else
      _ -> "an unknown file"
    end
  end

  # A long text is most often a long list, seldom seen twice, so it is folded each time.
  defp statement(texts, sql) when byte_size(sql) > @most_bytes, do: {fold(sql), texts}

  defp statement(texts, sql) do
    case texts do
      %{^sql => statement} -> {statement, texts}
      _ -> remember(texts, sql, fold(sql), @most)
    end
  end

  # A full memory starts again: it only saves the work of finding its values.
  defp remember(known, key, value, most) when map_size(known) < most,
    do: {value, Map.put(known, key, value)}

  defp remember(_known, key, value, _most), do: {value, %{key => value}}

  # The text as the line shows it, and a hash that keeps apart two that differ past the cut.
  defp fold(sql) do
    text =
      sql
      |> String.replace(~r/\?\d*(?:\s*,\s*\?\d*)*/, "?")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    {if(byte_size(text) > @cut, do: String.slice(text, 0, @cut) <> "…", else: text),
     :erlang.phash2(text)}
  end
end
