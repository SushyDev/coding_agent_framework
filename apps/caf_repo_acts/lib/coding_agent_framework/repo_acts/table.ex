defmodule CodingAgentFramework.RepoActs.Table do
  @moduledoc """
  The next numbers handed out on a records repo (F-492), in `repo_reservations`: the `repo`,
  `folder`, `prefix` and `number`, `by` whom, `at` and `until` (ms on the part's clock, which
  must outlive a restart), and once it ends, `ended_at` and `ended_by` (`land` or
  `deadline`). A row with no end is live, and one live row holds a number (`RepoActs.tla`'s
  `ReservedOnce`). Each repo's process writes only its own repo's rows, and the rows stay as
  a record.

  `landing` (F-804) is the blob of the file a land of the number pushes, written before its
  push: a land whose end was not written is still known as its holder's by that blob.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "repo.db")
      iex> {:ok, db} = CodingAgentFramework.RepoActs.Table.open(path)
      iex> CodingAgentFramework.RepoActs.Table.highest(db, "kb", "facts", "K-", 0)
      0
  """

  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS repo_reservations (
    id INTEGER PRIMARY KEY, repo TEXT NOT NULL, folder TEXT NOT NULL, prefix TEXT NOT NULL,
    number INTEGER NOT NULL, by TEXT NOT NULL, at INTEGER NOT NULL, until INTEGER NOT NULL,
    ended_at INTEGER, ended_by TEXT);
  CREATE UNIQUE INDEX IF NOT EXISTS repo_reservations_live
    ON repo_reservations (repo, folder, prefix, number) WHERE ended_at IS NULL;
  """

  @columns ~w(id repo folder prefix number by at until ended_at ended_by landing)a

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path` with the table; an older file gains `landing`."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: [repo_reservations: ["landing TEXT"]])

  @doc "Ends `repo`'s live rows whose `until` is at or before `now`, by `deadline`."
  @spec expire(db, String.t(), integer) :: :ok
  def expire(db, repo, now) do
    Store.query(
      db,
      "UPDATE repo_reservations SET ended_at = ?2, ended_by = 'deadline' " <>
        "WHERE repo = ?1 AND ended_at IS NULL AND until <= ?2",
      [repo, now]
    )

    :ok
  end

  @doc """
  The highest number ever handed out in `folder` with `prefix`, an ended row's included, or
  `floor` when it is higher: numbers only grow, so none is handed out twice (`HeldOnce`).
  """
  @spec highest(db, String.t(), String.t(), String.t(), non_neg_integer) :: non_neg_integer
  def highest(db, repo, folder, prefix, floor) do
    [[n]] =
      Store.query(
        db,
        "SELECT MAX(number) FROM repo_reservations " <>
          "WHERE repo = ?1 AND folder = ?2 AND prefix = ?3",
        [repo, folder, prefix]
      )

    max(n || 0, floor)
  end

  @doc "Writes a live row of `number`."
  @spec reserve(db, map) :: :ok
  def reserve(db, %{} = row) do
    Store.insert(db, "repo_reservations", row |> Map.take(@columns) |> Map.to_list())
    :ok
  end

  @doc """
  Writes each `{id, blob}` of one land as its row's `landing`, in one transaction: all of
  them or none (`RepoActs.tla`'s `Mark`). Raises `Store.Busy` when the store stays held.
  """
  @spec mark(db, [{integer, String.t()}]) :: :ok
  def mark(_db, []), do: :ok

  def mark(db, marks) do
    Store.transaction(db, fn ->
      for {id, blob} <- marks, do: Store.update(db, "repo_reservations", id, %{landing: blob})
    end)

    :ok
  end

  @doc """
  `by`'s rows in `repo`'s `folder` that a land of `names` (each a path's last part) ends: those
  whose prefix and number begin a name, live or ended by their deadline. `K-12` begins `K-12.md`
  and `K-12-title.md`, not `K-123.md`. Another caller's rows are not among them, so an edit of
  a record never ends a reservation.
  """
  @spec ending(db, String.t(), String.t(), [String.t()], String.t()) :: [map]
  def ending(db, repo, folder, names, by) do
    db
    |> Store.select(
      "repo_reservations",
      @columns,
      "repo = ?1 AND folder = ?2 AND by = ?3 AND (ended_by IS NULL OR ended_by = 'deadline')",
      [repo, folder, by]
    )
    |> Enum.filter(fn r -> Enum.any?(names, &begins?(&1, key(r))) end)
  end

  @doc """
  Ends `rows` by `land` at `now`, in one transaction: all of them or none (`RepoActs.tla`'s
  `Record`). A live row ends now; one its deadline ended is landed late, and its end becomes
  the land's. Raises `Store.Busy` when the store stays held.
  """
  @spec land(db, [map], integer) :: :ok
  def land(_db, [], _now), do: :ok

  def land(db, rows, now) do
    Store.transaction(db, fn ->
      for r <- rows,
          do: Store.update(db, "repo_reservations", r.id, %{ended_at: now, ended_by: "land"})
    end)

    :ok
  end

  @doc """
  The row of `repo` in `folder` whose key begins `name`, live or ended, or nil when no number
  was ever handed out for it. A land checks it before it runs (`RepoActs.tla`'s `LandsOwn`).
  """
  @spec holding(db, String.t(), String.t(), String.t()) :: map | nil
  def holding(db, repo, folder, name) do
    db
    |> Store.select("repo_reservations", @columns, "repo = ?1 AND folder = ?2 ORDER BY id", [
      repo,
      folder
    ])
    |> Enum.filter(&begins?(name, key(&1)))
    |> List.last()
  end

  @doc """
  A row's key, its prefix and number: `K-12`.

      iex> CodingAgentFramework.RepoActs.Table.key(%{prefix: "K-", number: 12})
      "K-12"
  """
  @spec key(map) :: String.t()
  def key(row), do: row.prefix <> Integer.to_string(row.number)

  @doc """
  Whether a path's last part `name` begins with `key`, and no digit follows it: `K-12` begins
  `K-12.md` and `K-12-title.md`, not `K-123.md`.

      iex> CodingAgentFramework.RepoActs.Table.begins?("K-12-title.md", "K-12")
      true
      iex> CodingAgentFramework.RepoActs.Table.begins?("K-123.md", "K-12")
      false
  """
  @spec begins?(String.t(), String.t()) :: boolean
  def begins?(name, held) do
    case String.split_at(name, String.length(held)) do
      {^held, <<next, _::binary>>} -> next not in ?0..?9
      {^held, ""} -> true
      _ -> false
    end
  end

  @doc "The rows of `repo`, oldest first."
  @spec rows(db, String.t()) :: [map]
  def rows(db, repo),
    do: Store.select(db, "repo_reservations", @columns, "repo = ?1 ORDER BY id", [repo])

  @doc """
  `repo`'s rows with no mark that no land ended, oldest first: those a confirm may take, once
  their key is at origin (F-804b).
  """
  @spec unmarked(db, String.t()) :: [map]
  def unmarked(db, repo) do
    Store.select(
      db,
      "repo_reservations",
      @columns,
      "repo = ?1 AND landing IS NULL AND (ended_by IS NULL OR ended_by = 'deadline') ORDER BY id",
      [repo]
    )
  end
end
