defmodule CodingAgentFramework.Jobs.History do
  @moduledoc """
  `run_history`: one row per finished run of a heavy entry (F-369), which `Jobs` alone writes
  beside `jobs`. The pool's ranking (`CodingAgentFramework.Pool.Place.rank/3`)
  reads it to estimate how long a run of that entry takes on each host. It lives in the jobs
  file (`CodingAgentFramework.Jobs.Table.open/1` creates it).

  A row is `key` (the entry's history key, `Runs.heavy/1`'s: its `name`, else its pattern's
  source), `host`, `job` (the job's id), `duration` (ms from the start sent to the end read),
  `ended` (`exited` or `timedout`), `code` (the exit code, nil at a timeout) and `at` (when the
  end was read, wall-clock ms). Only the last `keep` rows of each key and host are kept, so the
  table stays bounded and old times age out.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "history.db")
      iex> alias CodingAgentFramework.Jobs.History
      iex> {:ok, db} = CodingAgentFramework.Store.open(path, History.schema())
      iex> for d <- [300, 200, 100], do: History.record(db, %{key: "suite", host: "a",
      ...>   job: "j\#{d}", duration: d, ended: "exited", code: 0, at: d}, 2)
      iex> Enum.map(History.of(db, "suite"), & &1.duration)
      [200, 100]
  """

  alias CodingAgentFramework.Store

  @columns ~w(key host job duration ended code at)a
  @schema """
  CREATE TABLE IF NOT EXISTS run_history (
    id INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT NOT NULL, host TEXT NOT NULL,
    job TEXT NOT NULL, duration INTEGER NOT NULL, ended TEXT NOT NULL, code INTEGER,
    at INTEGER NOT NULL);
  CREATE INDEX IF NOT EXISTS run_history_key ON run_history (key, host, id);
  """

  @doc "The table's schema, run where `Jobs` opens its file."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc """
  Writes `row` and trims its key and host to the last `keep` rows, in one transaction.
  Answers `:ok`.
  """
  @spec record(Store.db(), map, pos_integer) :: :ok
  def record(db, row, keep) do
    Store.transaction(db, fn ->
      Store.insert(db, "run_history", Enum.map(@columns, &{&1, Map.fetch!(row, &1)}))

      Store.query(
        db,
        """
        DELETE FROM run_history WHERE key = ?1 AND host = ?2 AND id NOT IN
          (SELECT id FROM run_history WHERE key = ?1 AND host = ?2 ORDER BY id DESC LIMIT ?3)
        """,
        [row.key, row.host, keep]
      )
    end)

    :ok
  end

  @doc "The rows of `key`, every host's, oldest first."
  @spec of(Store.db(), String.t()) :: [map]
  def of(db, key), do: Store.select(db, "run_history", @columns, "key = ?1 ORDER BY id", [key])
end
