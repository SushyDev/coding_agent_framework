defmodule CodingAgentFramework.Waits.Table do
  @moduledoc """
  `waits`: one row per wait the framework holds for an agent of a host, which
  `CodingAgentFramework.Waits` alone writes (`model/tla/HeldWait.tla`'s `row` and `told`).

  `kind` and `key` say what is waited on: `key` is the text the kind's `take` made, and
  `awaited` is the ask's `on`, as JSON. `mark` is what the kind's last read asked to have kept.
  `asked_at`, `until` and `ended_at` are wall-clock ms.

  `state` is `waiting`, then once `ended`, `expired`, `unknown` or `canceled`, with its `text`.
  `told` is nil while a wake is owed, then `told`, `quiet` (the agent's own cancel) or `lost`
  (its agent ended for good).

  `holder` is the part that asked for the agent, such as `mover`, and nil for the agent's own ask.

  An `id` is never given again, even once its row is removed: `Mailbox` keeps each wake's key.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "waits.db")
      iex> alias CodingAgentFramework.Waits.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{host: "laptop", agent: "app-main", kind: "run", key: "run-7",
      ...>   awaited: ~s({"run":"run-7"}), asked_at: 5, until: 10}
      iex> id = Table.add(db, row)
      iex> [%{id: ^id, state: "waiting", told: nil}] = Table.open_rows(db, "laptop")
      iex> ended = [state: "ended", text: "ended. Exit 0.", ended_at: 9]
      iex> {Table.finish(db, id, ended), Table.finish(db, id, ended)}
      {true, false}
      iex> [%{id: ^id, text: "ended. Exit 0."}] = Table.owed(db, "laptop")
      iex> Table.told(db, id, "told")
      iex> {Table.open_rows(db, "laptop"), Table.owed(db, "laptop")}
      {[], []}
  """

  alias CodingAgentFramework.Store

  @columns ~w(id host agent kind key awaited note mark asked_at until state text ended_at told
              holder)a
  @schema """
  CREATE TABLE IF NOT EXISTS waits (
    id INTEGER PRIMARY KEY AUTOINCREMENT, host TEXT NOT NULL, agent TEXT NOT NULL,
    kind TEXT NOT NULL, key TEXT NOT NULL, awaited TEXT NOT NULL, note TEXT, mark TEXT,
    asked_at INTEGER NOT NULL, until INTEGER NOT NULL, state TEXT NOT NULL DEFAULT 'waiting',
    text TEXT, ended_at INTEGER, told TEXT, holder TEXT);
  CREATE UNIQUE INDEX IF NOT EXISTS waits_open ON waits (host, agent, kind, key)
    WHERE state = 'waiting';
  CREATE INDEX IF NOT EXISTS waits_ended ON waits (host, ended_at);
  """

  @added [waits: ["holder TEXT"]]

  @type db :: Store.db()

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source: a writer's table,
  read now; topic `waits` (one topic for every host), scope `{host, "waits"}`, rows of kind
  `:waits`. It answers the open rows alone, so a wait that ended leaves the view at its cue. Each
  row has `on`, the ask's own map, beside `awaited`.

      iex> alias CodingAgentFramework.{Reader, Waits.Table}
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "waits.db")
      iex> {:ok, db} = Table.open(path)
      iex> row = %{host: "laptop", agent: "app-main", kind: "run", key: "run-7",
      ...>   awaited: ~s({"run":"run-7"}), asked_at: 5, until: 10}
      iex> id = Table.add(db, row)
      iex> Table.add(db, %{row | host: "box"})
      iex> read = &Reader.source_read(Table.meta(), db, [host: "laptop"], &1)
      iex> {:ok, %{rows: [%{id: ^id, on: %{"run" => "run-7"}}]}} = read.(:all)
      iex> Table.finish(db, id, state: "ended", ended_at: 9)
      iex> {:ok, %{rows: rows}} = read.([id])
      iex> rows
      []
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      table: "waits",
      reads: nil,
      columns: @columns,
      scope: [],
      filter: [:host],
      load: &Map.put(&1, :on, JSON.decode!(&1.awaited)),
      view: fn rows, _opts -> Enum.filter(rows, &(&1.state == "waiting")) end,
      topic: "waits",
      host_topic: false,
      group: "waits",
      kind: :waits,
      name: nil
    }
  end

  @doc "Opens (and creates) the file at `path`, with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc "Writes a new open row and answers its id."
  @spec add(db, map) :: pos_integer
  def add(db, row) do
    [[id]] = Store.insert(db, "waits", Map.to_list(row), "RETURNING id")
    id
  end

  @doc "The row `id` of the host, or nil."
  @spec row(db, String.t(), integer) :: map | nil
  def row(db, host, id),
    do: db |> Store.select("waits", @columns, "host = ?1 AND id = ?2", [host, id]) |> List.first()

  @doc "The host's open rows, oldest first."
  @spec open_rows(db, String.t()) :: [map]
  def open_rows(db, host),
    do: Store.select(db, "waits", @columns, "host = ?1 AND state = 'waiting' ORDER BY id", [host])

  @doc "The host's ended rows whose wake is not known to be stored, oldest first."
  @spec owed(db, String.t()) :: [map]
  def owed(db, host) do
    where = "host = ?1 AND state <> 'waiting' AND told IS NULL ORDER BY id"
    Store.select(db, "waits", @columns, where, [host])
  end

  @doc """
  Ends row `id` with `fields` when it is still open, and answers whether it was. So a wait ends
  once, whichever of a read and a cancel comes first.
  """
  @spec finish(db, pos_integer, keyword) :: boolean
  def finish(db, id, fields) do
    sets =
      fields |> Enum.with_index(2) |> Enum.map_join(",", fn {{k, _}, i} -> "#{k} = ?#{i}" end)

    sql = "UPDATE waits SET #{sets} WHERE id = ?1 AND state = 'waiting' RETURNING id"
    Store.query(db, sql, [id | Keyword.values(fields)]) != []
  end

  @doc "Keeps `mark` for the next read of row `id`."
  @spec mark(db, pos_integer, String.t()) :: :ok
  def mark(db, id, mark), do: Store.update(db, "waits", id, mark: mark)

  @doc "Makes the open row `id` the agent's own, with its `note` and `until`."
  @spec take(db, pos_integer, String.t() | nil, integer) :: :ok
  def take(db, id, note, until),
    do: Store.update(db, "waits", id, holder: nil, note: note, until: until)

  @doc "Notes on row `id` that its wake is `told`, unless the row says already what became of it."
  @spec told(db, pos_integer, String.t()) :: :ok
  def told(db, id, told) do
    Store.query(db, "UPDATE waits SET told = ?2 WHERE id = ?1 AND told IS NULL", [id, told])
    :ok
  end

  @doc """
  Closes what is left of an agent that ended for good, at `now`: its open rows are canceled, and
  each wake it is owed is `lost`. Answers the ids of the rows it changed.
  """
  @spec lose(db, String.t(), String.t(), integer) :: [pos_integer]
  def lose(db, host, agent, now) do
    sql = """
    UPDATE waits SET told = 'lost', ended_at = COALESCE(ended_at, ?3),
      text = COALESCE(text, 'canceled: its agent ended.'),
      state = CASE state WHEN 'waiting' THEN 'canceled' ELSE state END
    WHERE host = ?1 AND agent = ?2 AND told IS NULL RETURNING id
    """

    db |> Store.query(sql, [host, agent, now]) |> List.flatten()
  end

  @doc "Deletes the host's rows that ended before `before`. One whose wake is still owed stays."
  @spec prune(db, String.t(), integer) :: :ok
  def prune(db, host, before) do
    sql = "DELETE FROM waits WHERE host = ?1 AND ended_at < ?2 AND told IS NOT NULL"
    Store.query(db, sql, [host, before])
    :ok
  end
end
