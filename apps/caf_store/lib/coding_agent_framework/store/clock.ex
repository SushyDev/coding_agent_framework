defmodule CodingAgentFramework.Store.Clock do
  @moduledoc """
  A store file's feed clock (`docs/design.md`, "Feeds"): one version per file, bumped in the
  same transaction as each change of a fed row, the tombstones of deleted rows, and each
  table's floor, the newest version pruned.

  A pure module: it starts no process. A part that writes fed rows adds `schema/0` to its own
  schema. Then, inside its own `Store.transaction/3`, it calls `stamp/3` after it writes a row
  and `gone/3` after it deletes one. Every writer of the file shares the one clock row. SQLite
  lets one transaction write a file at a time, so the shared row adds no wait. A call outside a
  transaction is a bug and raises, since its version could be seen apart from its change.

  `born` is a random id made with the file, so a file made again starts a new epoch.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "clock.db")
      iex> alias CodingAgentFramework.Store
      iex> alias CodingAgentFramework.Store.Clock
      iex> schema = "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, version INTEGER);"
      iex> {:ok, db} = Store.open(path, schema <> Clock.schema())
      iex> Store.transaction(db, fn ->
      ...>   Store.insert(db, "t", [id: 1])
      ...>   Clock.stamp(db, "t", id: 1)
      ...> end)
      1
      iex> Store.transaction(db, fn ->
      ...>   Store.query(db, "DELETE FROM t WHERE id = 1", [])
      ...>   Clock.gone(db, "t", 1)
      ...> end)
      2
      iex> Clock.clock(db).version
      2
  """

  alias CodingAgentFramework.Store
  alias Exqlite.Sqlite3

  @schema """
  CREATE TABLE IF NOT EXISTS feed_clock (
    one INTEGER PRIMARY KEY CHECK (one = 1),
    version INTEGER NOT NULL,
    born TEXT NOT NULL
  );
  INSERT OR IGNORE INTO feed_clock (one, version, born) VALUES (1, 0, lower(hex(randomblob(16))));
  CREATE TABLE IF NOT EXISTS feed_gone (
    tbl TEXT NOT NULL,
    key TEXT NOT NULL,
    version INTEGER NOT NULL,
    PRIMARY KEY (tbl, key)
  );
  CREATE INDEX IF NOT EXISTS feed_gone_version ON feed_gone (tbl, version);
  CREATE TABLE IF NOT EXISTS feed_floor (tbl TEXT PRIMARY KEY, floor INTEGER NOT NULL);
  """

  @typedoc "The file's clock: a version bumped once per fed change."
  @type version :: non_neg_integer

  @doc """
  The statements that make the clock, the tombstones and the floors, for a part's schema. The
  clock row is made once, at version 0 with a new `born`; opening the file again keeps it.
  """
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc """
  The file's clock now: its version and its `born`.
  """
  @spec clock(Store.db()) :: %{version: version, born: String.t()}
  def clock(db) do
    [[version, born]] = Store.query(db, "SELECT version, born FROM feed_clock WHERE one = 1", [])
    %{version: version, born: born}
  end

  @doc """
  Bumps the clock and stamps the new version in the `version` column of the row of `table`
  whose `column` equals `key`, given as `[{column, key}]`. Answers the new version. Call it
  after writing the row, inside the same `Store.transaction/3`. Raises outside a transaction,
  or when no row has that key.
  """
  @spec stamp(Store.db(), String.t(), [{atom, term}]) :: version
  def stamp(db, table, [{column, key}]) do
    version = bump!(db)
    sql = "UPDATE #{table} SET version = ?1 WHERE #{column} = ?2 RETURNING 1"

    if Store.query(db, sql, [version, key]) == [],
      do: raise(ArgumentError, "no row of #{table} has #{column} #{inspect(key)} to stamp")

    version
  end

  @doc """
  Bumps the clock and writes the tombstone of `key` in `table` at the new version, in place of
  an older one. Answers the new version. Call it after deleting the row, inside the same
  `Store.transaction/3`. Raises outside a transaction. `key` is stored as `Store.text/1` does.
  """
  @spec gone(Store.db(), String.t(), term) :: version
  def gone(db, table, key) do
    version = bump!(db)

    Store.insert(db, "feed_gone", [tbl: table, key: Store.text(key), version: version], """
    ON CONFLICT (tbl, key) DO UPDATE SET version = excluded.version
    """)

    version
  end

  @doc """
  Drops the tombstones of `table` at or below `below` and raises its floor to `below`. A floor
  is never lowered: a `below` under it drops nothing more. Raises outside a transaction, or
  for a `below` above the clock, whose versions no change has had yet.
  """
  @spec prune(Store.db(), String.t(), version) :: :ok
  def prune(db, table, below) when is_integer(below) and below >= 0 do
    in_transaction!(db)
    %{version: now} = clock(db)

    if below > now,
      do: raise(ArgumentError, "prune below #{below} is above the clock, #{now}")

    Store.query(db, "DELETE FROM feed_gone WHERE tbl = ?1 AND version <= ?2", [table, below])

    Store.insert(db, "feed_floor", [tbl: table, floor: below], """
    ON CONFLICT (tbl) DO UPDATE SET floor = max(floor, excluded.floor)
    """)

    :ok
  end

  @doc """
  The floor of `table`: the newest version whose tombstones were pruned, or 0 when none were.
  """
  @spec floor(Store.db(), String.t()) :: version
  def floor(db, table) do
    case Store.query(db, "SELECT floor FROM feed_floor WHERE tbl = ?1", [table]) do
      [[floor]] -> floor
      [] -> 0
    end
  end

  defp bump!(db) do
    in_transaction!(db)

    [[version]] =
      Store.query(db, "UPDATE feed_clock SET version = version + 1 RETURNING version", [])

    version
  end

  defp in_transaction!(db) do
    if Sqlite3.transaction_status(db) != {:ok, :transaction},
      do: raise(ArgumentError, "a feed change is written inside the writer's own transaction")
  end
end
