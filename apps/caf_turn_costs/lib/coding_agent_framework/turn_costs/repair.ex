defmodule CodingAgentFramework.TurnCosts.Repair do
  @moduledoc """
  Brings a file whose turns are keyed by account too, as builds before F-892 made it, to one row
  per turn, while its writer works on (`model/tla/TurnCopy.tla`). A session that moved to another
  account has its older turns there twice. The oldest row of a turn stays, with its account, its
  cause and its agent, and takes the usage of the row read furthest, as
  `CodingAgentFramework.TurnCosts.write/5` would have written it.

  A key cannot be changed in place, and one statement over every row would hold the file's write
  lock for seconds. So:

    * `set_aside/1`, as the file is opened, renames both tables to `turn_costs_before` and
      `turn_tools_before` and makes empty ones, in one short transaction. A file of today's shape
      is found by a read alone, with no write lock.
    * `step/2` copies the next rows, oldest first, and stores how far it got in `turn_costs_copy`,
      in one transaction. So a restart goes on there. The last steps drop the old tables.
    * `bring/5`, in a write's own transaction, first brings over the old rows of the turns and
      calls it writes. They leave the old table, so the copy never puts an older cause back.

  A copied row gets a new id: a row written meanwhile may have taken its old one. Until the last
  step a read counts only the turns copied so far, and answers `partial: true`.

  A pure module: `Transcripts`, the writer of these tables, runs each step.

      iex> alias CodingAgentFramework.{Store, TurnCosts}
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "today.db")
      iex> {:ok, db} = Store.open(path, TurnCosts.schema(), finish: &TurnCosts.Repair.set_aside/1)
      iex> {TurnCosts.Repair.left?(db), TurnCosts.Repair.step(db)}
      {false, :done}
  """

  alias CodingAgentFramework.{Store, TurnCosts}

  require Logger

  @rows 1_000
  @indexes ~w(turn_costs_at turn_costs_newest turn_costs_agent turn_costs_project turn_tools_turn)

  @doc "Sets the tables of an older build aside, once; any other file is left as it is."
  @spec set_aside(Store.db()) :: :ok
  def set_aside(db) do
    if old?(db), do: write(db, fn -> if old?(db), do: rename(db) end)
    :ok
  end

  defp old?(db), do: "account" in columns(db, "turn_tools")

  defp rename(db) do
    for t <- ~w(turn_costs turn_tools),
        do: Store.query(db, "ALTER TABLE #{t} RENAME TO #{t}_before", [])

    # An index keeps its name when its table is renamed, and the new tables need the names.
    for index <- @indexes, do: Store.query(db, "DROP INDEX IF EXISTS #{index}", [])

    for sql <- String.split(TurnCosts.schema(), ";"),
        String.trim(sql) != "",
        do: Store.query(db, sql, [])

    # One row: the old rows' accounts, and the last rowid copied of each old table.
    Store.query(
      db,
      "CREATE TABLE turn_costs_copy (accounts TEXT NOT NULL, turn_costs INTEGER NOT NULL, " <>
        "turn_tools INTEGER NOT NULL)",
      []
    )

    accounts = db |> accounts("", "") |> Enum.uniq() |> JSON.encode!()
    Store.insert(db, "turn_costs_copy", accounts: accounts, turn_costs: 0, turn_tools: 0)
  end

  # One search of the key's index per account, where a DISTINCT would walk every row.
  defp accounts(db, host, account) do
    sql =
      "SELECT host, account FROM turn_costs_before WHERE (host, account) > (?1, ?2) " <>
        "ORDER BY host, account LIMIT 1"

    case Store.query(db, sql, [host, account]) do
      [] -> []
      [[host, account]] -> [account | accounts(db, host, account)]
    end
  end

  @doc "Whether old rows are still to be copied."
  @spec left?(Store.db()) :: boolean
  def left?(db), do: table?(db, "turn_costs_copy")

  @doc """
  Copies the next `rows:` old rows (#{@rows} by default), or drops a table that is copied, in one
  transaction. Answers `:done` when none is left. Raises as `Store.transaction/3` does, with
  nothing of the step kept.
  """
  @spec step(Store.db(), keyword) :: :more | :done
  def step(db, opts \\ []) do
    if left?(db) do
      # SQLite copies its log into the file inside every so many commits. Here the step's commit
      # does not, and the log is copied after it, while others may write.
      [[pages]] = Store.query(db, "PRAGMA wal_autocheckpoint", [])
      Store.query(db, "PRAGMA wal_autocheckpoint = 0", [])

      try do
        write(db, fn -> next(db, Keyword.get(opts, :rows, @rows)) end)
      after
        Store.query(db, "PRAGMA wal_autocheckpoint = #{pages}", [])
        Store.query(db, "PRAGMA wal_checkpoint(PASSIVE)", [])
      end
    else
      :done
    end
  end

  # The place is read under the lock: another host's writer may copy the same file.
  defp next(db, rows) do
    place = place(db)

    cond do
      place == nil -> :done
      copied?(db, "turn_costs", place, rows) -> :more
      copied?(db, "turn_tools", place, rows) -> :more
      table?(db, "turn_tools_before") -> drop(db, ["turn_tools_before"], :more)
      true -> drop(db, ["turn_costs_before", "turn_costs_copy"], :done)
    end
  end

  defp copied?(db, table, place, rows) do
    from = place[table]

    newest =
      "SELECT max(n) FROM (SELECT rowid AS n FROM #{table}_before WHERE rowid > ?1 " <>
        "ORDER BY rowid LIMIT ?2)"

    case table?(db, "#{table}_before") && Store.query(db, newest, [from, rows]) do
      [[last]] when is_integer(last) ->
        merge(db, table, "rowid > ?1 AND rowid <= ?2", [from, last])
        Store.query(db, "UPDATE turn_costs_copy SET #{table} = ?1", [last])
        true

      _ ->
        false
    end
  end

  defp drop(db, tables, answer) do
    for t <- tables, do: Store.query(db, "DROP TABLE #{t}", [])
    if answer == :done, do: Logger.notice("turn costs: every older row is copied, one per turn")
    answer
  end

  @doc """
  Brings over the old rows of a session's `messages` and `calls` (ids) that are not copied yet,
  inside the caller's open transaction, before it writes them. Nothing when no copy is under way.
  """
  @spec bring(Store.db(), String.t(), String.t(), [String.t()], [String.t()]) :: :ok
  def bring(db, host, session_id, messages, calls) do
    place = place(db)

    for {table, ids} <- [{"turn_costs", messages}, {"turn_tools", calls}],
        ids != [] and place != nil and table?(db, "#{table}_before") do
      args = [host, place["accounts"], session_id, JSON.encode!(ids), place[table]]
      merge(db, table, still_old(table), args)
      Store.query(db, "DELETE FROM #{table}_before WHERE #{still_old(table)}", args)
    end

    :ok
  end

  # The old key begins with host and account, so its index is used only when the accounts are
  # named. The `+` keeps SQLite from walking the rows by rowid instead.
  @doc false
  def still_old(table) do
    id = %{"turn_costs" => "message_id", "turn_tools" => "tool_use_id"}[table]

    "host = ?1 AND account IN (SELECT value FROM json_each(?2)) AND session_id = ?3 " <>
      "AND #{id} IN (SELECT value FROM json_each(?4)) AND +rowid > ?5"
  end

  # Old rows into today's table, oldest first.
  defp merge(db, table, where, args) do
    names = Enum.join(columns(db, table) -- ["id"], ", ")

    Store.query(
      db,
      "INSERT INTO #{table} (#{names}) SELECT #{names} FROM #{table}_before WHERE #{where} " <>
        "ORDER BY rowid #{on_conflict(table)}",
      args
    )
  end

  defp on_conflict("turn_costs"), do: TurnCosts.on_conflict()

  # A result read under one account only is kept.
  defp on_conflict("turn_tools"),
    do:
      "ON CONFLICT (host, session_id, tool_use_id) DO UPDATE SET " <>
        "result_bytes = excluded.result_bytes WHERE turn_tools.result_bytes IS NULL"

  defp place(db) do
    if left?(db) do
      names = ~w(accounts turn_costs turn_tools)
      [row] = Store.query(db, "SELECT #{Enum.join(names, ", ")} FROM turn_costs_copy", [])
      Map.new(Enum.zip(names, row))
    end
  end

  # The bound a step is made for, so the store's log names one that passed it.
  defp write(db, fun), do: Store.transaction(db, fun, long: 250, named_by: &step/2)

  defp table?(db, name), do: columns(db, name) != []

  defp columns(db, table),
    do: Enum.map(Store.query(db, "SELECT name FROM pragma_table_info(?1)", [table]), &hd/1)
end
