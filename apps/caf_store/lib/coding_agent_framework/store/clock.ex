defmodule CodingAgentFramework.Store.Clock do
  @moduledoc """
  A store file's feed clock (`docs/design.md`, "Feeds"): one version per file, bumped in the
  same transaction as each change of a fed row, the tombstones of deleted rows, and each
  table's floor, the newest version pruned.

  A pure module: it starts no process. A part that writes fed rows adds `schema/0` to its own
  schema and calls `ensure/1` after its open. Then, inside its own `Store.transaction/3`, it
  calls `stamp/3` after it writes a row and `gone/3` after it deletes one. Every writer of the file shares the one clock row. SQLite
  lets one transaction write a file at a time, so the shared row adds no wait. A call outside a
  transaction is a bug and raises, since its version could be seen apart from its change.

  `born` is a random id made with the file, so a file made again starts a new epoch.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "clock.db")
      iex> alias CodingAgentFramework.Store
      iex> alias CodingAgentFramework.Store.Clock
      iex> schema = "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, version INTEGER);"
      iex> {:ok, db} = Store.open(path, schema <> Clock.schema())
      iex> Clock.ensure(db)
      :ok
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
  The statements that make the tables of the clock, the tombstones and the floors, for a
  part's schema. They write no row, so an open of an up-to-date file takes no write lock here.
  """
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc """
  Makes the clock row, at version 0 with a new `born`, when the file has none, and answers
  `:ok`. A part calls it after its open. It reads first and writes only when the row is
  absent, so on a file that has its clock it takes no write lock, and answers while another
  connection holds that lock. Two parts that make the row at once make one, since the write
  is `INSERT OR IGNORE`. Raises `Store.Busy` only when it must write and the lock stays held.
  """
  @spec ensure(Store.db()) :: :ok
  def ensure(db) do
    if read(db) == [] do
      Store.query(
        db,
        "INSERT OR IGNORE INTO feed_clock (one, version, born) " <>
          "VALUES (1, 0, lower(hex(randomblob(16))))",
        []
      )
    end

    :ok
  end

  @doc """
  The file's clock now: its version and its `born`. Before `ensure/1` has made the row it
  raises `ArgumentError`, and so do `stamp/3` and `gone/3`, which rolls their transaction back.
  """
  @spec clock(Store.db()) :: %{version: version, born: String.t()}
  def clock(db) do
    case read(db) do
      [[version, born]] -> %{version: version, born: born}
      [] -> no_clock!()
    end
  end

  defp read(db), do: Store.query(db, "SELECT version, born FROM feed_clock WHERE one = 1", [])

  defp no_clock!, do: raise(ArgumentError, "the file has no feed clock: call ensure/1 first")

  @doc """
  Bumps the clock and stamps the new version in the `version` column of the row of `table`
  that `key` names, as equal columns such as `[id: 7]` or `[host: "h", name: "a"]`. Answers
  the new version. Call it after writing the row, inside the same `Store.transaction/3`.
  Raises outside a transaction, or when no row has that key.
  """
  @spec stamp(Store.db(), String.t(), [{atom, term}, ...]) :: version
  def stamp(db, table, [_ | _] = key) do
    version = bump!(db)
    {where, args} = where(key, 2)
    sql = "UPDATE #{table} SET version = ?1 WHERE #{where} RETURNING 1"

    if Store.query(db, sql, [version | args]) == [],
      do: raise(ArgumentError, "no row of #{table} has #{inspect(key)} to stamp")

    version
  end

  @doc """
  Runs `write`, a writer's change of the row of `table` that `key` names, and stamps the row
  only when one of its `fed` columns changed. A write that changes nothing a feed sends, such
  as a tick that sets only `updated_at`, bumps no clock, so it wakes no feed. Answers what
  `write` answers.

  It joins the writer's transaction when one is open, so one act stays one transaction.
  Otherwise it runs `write` and the stamp in one `Store.transaction/3` of their own, so no
  stamp ever comes after its change's commit, where a busy store could lose it.
  `opts` go to that transaction (`long:`, `every:`, `share:`), and its log of a long hold names
  the function `write` was written in, the writer, not this module.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "clock_write.db")
      iex> alias CodingAgentFramework.Store
      iex> alias CodingAgentFramework.Store.Clock
      iex> schema = "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a TEXT, at INTEGER, version INTEGER);"
      iex> {:ok, db} = Store.open(path, schema <> Clock.schema())
      iex> Clock.ensure(db)
      iex> Store.insert(db, "t", id: 1, a: "x")
      iex> Clock.write(db, "t", [id: 1], [:a], fn -> Store.update(db, "t", 1, a: "y") end)
      :ok
      iex> Clock.write(db, "t", [id: 1], [:a], fn -> Store.update(db, "t", 1, at: 5) end)
      :ok
      iex> Clock.clock(db).version
      1
  """
  @spec write(Store.db(), String.t(), [{atom, term}, ...], [atom], (-> result), keyword) ::
          result
        when result: term
  def write(db, table, [_ | _] = key, [_ | _] = fed, write, opts \\ []) do
    joined(db, [named_by: write] ++ opts, fn ->
      before = fed(db, table, key, fed)
      result = write.()
      if fed(db, table, key, fed) != before, do: stamp(db, table, key)
      result
    end)
  end

  defp joined(db, opts, fun) do
    case Sqlite3.transaction_status(db) do
      {:ok, :transaction} -> fun.()
      {:ok, :idle} -> Store.transaction(db, fun, opts)
    end
  end

  defp fed(db, table, key, fed) do
    {where, args} = where(key, 1)
    Store.query(db, "SELECT #{Enum.join(fed, ",")} FROM #{table} WHERE #{where}", args)
  end

  defp where(key, from) do
    where =
      key
      |> Enum.with_index(from)
      |> Enum.map_join(" AND ", fn {{column, _}, i} -> "#{column} = ?#{i}" end)

    {where, Keyword.values(key)}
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

    case Store.query(db, "UPDATE feed_clock SET version = version + 1 RETURNING version", []) do
      [[version]] -> version
      [] -> no_clock!()
    end
  end

  defp in_transaction!(db) do
    if Sqlite3.transaction_status(db) != {:ok, :transaction},
      do: raise(ArgumentError, "a feed change is written inside the writer's own transaction")
  end
end
