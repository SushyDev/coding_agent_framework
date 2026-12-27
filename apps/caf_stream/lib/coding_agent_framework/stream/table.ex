defmodule CodingAgentFramework.Stream.Table do
  @moduledoc """
  `stream_delegates`, one row per headless delegate a host's `Stream` follows, with its fold
  (`CodingAgentFramework.Stream.Fold`) and so its offset, its message and request rows and its
  lines not yet claimed; and `stream_reads`, one row per host read at least once, with the time
  of the last read that wrote: the first, or one that changed a row. A read that changed nothing
  writes no time (F-322), so `read_at` is not a sign that `Stream` still reads. `Stream` is the
  one writer; any process may open the file and read.

  `compacting` is the fold's own field again (F-884), as JSON (`state`, `since`, `why`), NULL when
  no compaction runs: it stands apart so that a reader of it alone decodes no fold. A row an
  earlier build wrote has none until `Stream` writes it again.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.Stream.Table.open(path)
      iex> CodingAgentFramework.Stream.Table.rows(db, "laptop")
      :unread
  """

  alias CodingAgentFramework.Stream.Fold
  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS stream_delegates (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, session TEXT NOT NULL, socket TEXT NOT NULL,
    transcript TEXT NOT NULL, fold BLOB NOT NULL, written_at INTEGER NOT NULL, compacting TEXT,
    UNIQUE (host, session));
  CREATE TABLE IF NOT EXISTS stream_reads (host TEXT PRIMARY KEY, read_at INTEGER NOT NULL);
  """
  # `compacting` is not read here: `to_row/1` gives the fold's own.
  @columns ~w(id session socket transcript fold written_at)a
  @added [stream_delegates: ["compacting TEXT"]]

  @type db :: Store.db()

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source (F-120's new-2):
  read per host, with `stream_reads` as its reads table; topic `stream:<host>`, scope `{host,
  "stream"}`, rows of kind `:stream`, each loaded as `rows/2` answers it.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      table: "stream_delegates",
      reads: "stream_reads",
      read: [:read_at],
      columns: @columns,
      scope: [:host],
      topic: "stream",
      group: "stream",
      kind: :stream,
      name: nil,
      load: &to_row/1
    }
  end

  @doc "Opens (and creates) the file at `path`, with the tables."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc """
  The `compacting` of `host`'s `session` as its column holds it (F-884): the fold's field as JSON,
  or nil. One read by the unique key, for a reader that wants no more of the row.
  """
  @spec compacting(db, String.t(), String.t()) :: String.t() | nil
  def compacting(db, host, session) do
    sql = "SELECT compacting FROM stream_delegates WHERE host = ?1 AND session = ?2"

    case Store.query(db, sql, [host, session]) do
      [[text]] -> text
      [] -> nil
    end
  end

  @doc """
  A host's rows and the time of the last read that wrote (the first, or one that changed a
  row); `:unread` before the first. Each row holds its fold's fields
  beside `id`, `session`, `socket` and `transcript`, the lines' text left out, and
  `load_problems`: what was wrong with the stored fold (`[]` when nothing), as `load/1` says.

  A session whose stored bytes are no fold at all is in no row, since nothing is known of it: it
  is named in `unreadable` (F-978). It is followed, so it never reads as one that is not.
  """
  @spec rows(db, String.t()) ::
          :unread | {:ok, %{read_at: integer, rows: [map], unreadable: [String.t()]}}
  def rows(db, host) do
    with {:ok, at} <- last_read(db, host) do
      rows = for row <- select(db, "host = ?1 ORDER BY id", [host]), do: to_row(row)
      {unreadable, rows} = Enum.split_with(rows, & &1.unreadable)
      {:ok, %{read_at: at, rows: rows, unreadable: Enum.map(unreadable, & &1.session)}}
    end
  end

  @doc """
  The rows of `host` with these ids. One whose bytes are no fold is here too, with `unreadable:
  true` and the fields of a new fold, which say nothing of its session (F-978).
  """
  @spec rows_by_id(db, String.t(), [integer]) :: [map]
  def rows_by_id(db, host, ids) do
    db
    |> Store.rows_by_id("stream_delegates", @columns, ids, host: host)
    |> Enum.map(&to_row/1)
  end

  @doc """
  The row of `host`'s `session`, as `rows_by_id/3` gives it, or nil. One read by the unique key.
  """
  @spec get(db, String.t(), String.t()) :: map | nil
  def get(db, host, session) do
    case select(db, "host = ?1 AND session = ?2", [host, session]) do
      [row] -> to_row(row)
      [] -> nil
    end
  end

  @doc "The time of `host`'s last read that wrote, as `rows/2` gives it, or `:unread`."
  @spec last_read(db, String.t()) :: :unread | {:ok, integer}
  def last_read(db, host) do
    case Store.query(db, "SELECT read_at FROM stream_reads WHERE host = ?1", [host]) do
      [] -> :unread
      [[at]] -> {:ok, at}
    end
  end

  @doc """
  The writer's own view at its start: each session's socket, transcript and whole fold, or
  `:unreadable` for one whose stored bytes are no fold (F-978).
  """
  @spec delegates(db, String.t()) :: %{String.t() => map | :unreadable}
  def delegates(db, host) do
    for row <- select(db, "host = ?1", [host]), into: %{} do
      {fold, problems} = load(row.fold)
      delegate = %{socket: row.socket, transcript: row.transcript, fold: fold}
      {row.session, if(unreadable?(problems), do: :unreadable, else: delegate)}
    end
  end

  @doc """
  Writes each `{session, delegate}` and, when `read_at` is given, records the read, in one
  transaction: an event's handling and its offset are saved together. Returns the ids written.
  Each fold is encoded before the transaction begins (F-812), so a large one never holds the
  write lock while it is encoded, and an encoding that raises leaves nothing written.
  """
  @spec write(db, String.t(), [{String.t(), map}], integer | nil) :: [integer]
  def write(db, host, puts, read_at) do
    at = read_at || System.os_time(:millisecond)

    rows =
      for {session, d} <- puts do
        fold = {:blob, :erlang.term_to_binary(stored(d.fold))}
        compacting = d.fold[:compacting] && Store.text(d.fold.compacting)
        [host, session, d.socket, d.transcript, fold, at, compacting]
      end

    Store.transaction(db, fn ->
      ids =
        Enum.flat_map(rows, fn row ->
          db
          |> Store.query(
            "INSERT INTO stream_delegates (host, session, socket, transcript, fold, written_at, " <>
              "compacting) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT (host, session) DO " <>
              "UPDATE SET fold = excluded.fold, written_at = excluded.written_at, " <>
              "compacting = excluded.compacting RETURNING id",
            row
          )
          |> List.flatten()
        end)

      if read_at,
        do: Store.query(db, "INSERT OR REPLACE INTO stream_reads VALUES (?1, ?2)", [host, at])

      ids
    end)
  end

  # F-974: `cuts` only once a place was lost; a load fills it in. A release from before the field
  # may not know its name, and `Store.load/2` there would take the whole row for a new one.
  defp stored(%{cuts: %{count: 0}} = fold), do: Map.delete(fold, :cuts)
  defp stored(fold), do: fold

  # Total, and a row an earlier or later build wrote is never taken for a new one
  # (`Store.load/2`): a message's field this build added is filled too (`Fold.upgrade/1`), so the
  # offset, messages and requests stay.
  defp load(bytes) do
    {fold, problems} = Store.load(bytes, Fold.new())
    {Fold.upgrade(fold), problems}
  end

  # Bytes that are no term, or a term that is no map: the offset and the messages are not known.
  defp unreadable?(problems), do: Enum.any?(problems, &(&1 in [:unreadable, :not_a_map]))

  defp to_row(row) do
    {fold, problems} = load(row.fold)
    lines = Map.new(fold.lines, fn {k, l} -> {k, Map.delete(l, :line)} end)
    said = %{load_problems: problems, unreadable: unreadable?(problems)}
    %{fold | lines: lines} |> Map.merge(Map.delete(row, :fold)) |> Map.merge(said)
  end

  defp select(db, where, args), do: Store.select(db, "stream_delegates", @columns, where, args)
end
