defmodule CodingAgentFramework.Store.Reads do
  @moduledoc """
  Names a slow read of a store file (F-897), so a statement that walks whole tables is found
  from the log. `CodingAgentFramework.Store.query/4` calls it; it starts no process.

  Each process sums its reads by file and statement. A statement logs one line for either cause:

  - one read took `long:` ms or more (50 by default);
  - its reads took `share:` percent (5) of `every:` ms (60,000) together, so many reads of 20 ms
    are named as one of 60 ms is.

  After a line, the statement logs no other for `every:` ms. What it reads in that time is
  counted, and if that is a cause too, the first read after that time logs it.

      store: slow reads, 3 in 61204.0 ms: 181.5 ms in all, the longest 70.2 ms, 12 rows, of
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

  @long 50
  @every 60_000
  @share 5
  # Statements counted, texts and files remembered, and the longest SQL text remembered.
  @most 64
  @most_files 16
  @most_bytes 2_000
  @cut 300

  @doc false
  # A read of `sql` on `db` answered `rows` rows, from `at` to `done` in microseconds.
  def read(db, sql, rows, at, done, opts) do
    {files, texts, counts} = Process.get(__MODULE__, {%{}, %{}, %{}})
    {file, files} = file(files, db)
    {{text, _} = statement, texts} = statement(texts, sql)

    bounds = %{
      long: 1000 * Keyword.get(opts, :long, @long),
      every: 1000 * Keyword.get(opts, :every, @every),
      share: 10 * Keyword.get(opts, :every, @every) * Keyword.get(opts, :share, @share)
    }

    {key, counts} = place(counts, {file, statement}, done, bounds)
    entry = counts |> Map.get(key) |> add(done - at, rows, at, {file, text})

    Process.put(
      __MODULE__,
      {files, texts, Map.put(counts, key, settle(entry, key, done, bounds))}
    )

    :ok
  end

  # {since, reads, sum, longest, rows, whether a line was logged at `since`, the longest's name}
  defp add(nil, us, rows, at, name), do: {at, 1, us, us, rows, false, name}

  defp add({from, n, sum, top, all, said, named}, us, rows, _at, name),
    do:
      {from, n + 1, sum + us, max(top, us), all + rows, said, if(us > top, do: name, else: named)}

  defp settle({from, _, _, _, _, said, name} = entry, key, done, bounds) do
    over = done - from >= bounds.every

    cond do
      slow?(entry, bounds) and (over or not said) ->
        say(entry, key, done)
        {done, 0, 0, 0, 0, true, name}

      over ->
        {done, 0, 0, 0, 0, false, name}

      true ->
        entry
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
    for {k, entry} <- over, slow?(entry, bounds), do: say(entry, k, done)
    {if(map_size(kept) < @most, do: key, else: :others), kept}
  end

  defp say({from, n, sum, top, rows, _, {file, text}}, key, done) do
    others = if key == :others, do: "(statements past the #{@most} counted; the longest) "

    Logger.warning(
      "store: slow reads, #{n} in #{ms(done - from)} ms: #{ms(sum)} ms in all, the longest " <>
        "#{ms(top)} ms, #{rows} rows, of #{file}, in #{Held.part()}: #{others}#{text}"
    )
  end

  defp ms(us), do: :erlang.float_to_binary(us / 1000, decimals: 1)

  # The connection's file, asked of SQLite once. The key is a hash of its reference, which cannot
  # keep the connection open as the reference itself would.
  defp file(files, db) do
    id = :erlang.phash2(db, 4_294_967_296)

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
