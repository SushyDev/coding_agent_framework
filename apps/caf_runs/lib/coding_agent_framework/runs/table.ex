defmodule CodingAgentFramework.Runs.Table do
  @moduledoc """
  `runs`: one row per run on another host, keyed by its run id (`run-<ask id>`), which
  `CodingAgentFramework.Runs.Follow` alone writes (`model/tla/RunFollow.tla`'s `row`, `fence`,
  `reruns`, `told` and `dl`, durable).

  `state` is `queued` (asked, nothing sent), `sent` (a job of it may run on its host), then
  `ended`, `lost`, `refused` or `unknown` (its job not read stopped by the end of its kill). `line` is
  the end the wrapper reads once the row ends, as `Runs.Remote` streams it (`ended exit 0 fetch done`, `ended unknown lost`, `refused deadline
  -`). `agent` is the waiter, `first_at` the first ask (wall-clock ms) and `deadline_at` when
  the framework checks the host. `job` is the id of the run's current job, and `fence` its
  lease id once read started. `key` is the heavy entry's key, which its declared bound and its
  past times go by, and `safe` is 1 when the run's kind may be run again. `spec` is how its job
  is sent again (Erlang terms, Base64). `reruns` counts the times it was run again,
  `missing_at` is when the host first had no record of its job, and `told` is 1 once its waiter
  was told its end. `cut` says why its stream last ended before the run did: the failed
  write's reason (`timeout` for the listener's write bound, `closed` for a wrapper gone), or
  `host_away`. F-715: `quiet_at` is when a read past the deadline first went unanswered,
  `kill_at` when the follow then asked its job's cancel, and `host` the host its job was last
  read live on, which an end `unknown not_stopped` names. F-879: `caller` is the wrapper that
  asked for the run, its pid and start time. `cancel` is who asked the run's cancel, `wrapper` or
  `owner`, or nil: a row that holds one starts nothing and is never run again. `owner` is the
  agent whose scope held that wrapper, `-` when it was in no agent's, `?` when that could not be
  read, or nil for a row written before F-879. F-888: `cut_at` is when a move cut the command that
  waited for the run (wall-clock ms), or nil. `data` is the text of the wrapper's `--data`, or nil.
  `results` is `owed`, `written` or `unwritten` for a cut run that gave data, else nil. `results_by`
  is until when they are owed (wall-clock ms), `results_text` the app's line for the agent, and
  `results_why` says why they are unwritten, or why that line was left out (`line_too_long`,
  `line_break`, `not_text`). `unsent` is 1 from a request for a job until that job, or the one before
  it, is read running, else nil. A run whose job was lost asks again and stays `sent` meanwhile.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "runs.db")
      iex> {:ok, db} = CodingAgentFramework.Runs.Table.open(path)
      iex> CodingAgentFramework.Runs.Table.get(db, "run-toolu_1")
      nil
  """

  alias CodingAgentFramework.Store

  @columns ~w(id agent first_at deadline_at state line job fence key safe spec reruns missing_at
              told cut quiet_at kill_at host caller cancel owner cut_at data results results_by
              results_text results_why unsent)a
  @schema """
  CREATE TABLE IF NOT EXISTS runs (
    id TEXT PRIMARY KEY, agent TEXT, first_at INTEGER NOT NULL, deadline_at INTEGER NOT NULL,
    state TEXT NOT NULL, line TEXT, job TEXT, fence INTEGER, key TEXT, safe INTEGER NOT NULL,
    spec TEXT, reruns INTEGER NOT NULL, missing_at INTEGER, told INTEGER NOT NULL, cut TEXT,
    quiet_at INTEGER, kill_at INTEGER, host TEXT, caller TEXT, cancel TEXT, owner TEXT,
    cut_at INTEGER, data TEXT, results TEXT, results_by INTEGER, results_text TEXT,
    results_why TEXT, unsent INTEGER);
  """
  # F-562, F-715, F-879, F-888, F-924: a file made before them gains the columns.
  @added [
    runs: [
      "cut TEXT",
      "quiet_at INTEGER",
      "kill_at INTEGER",
      "host TEXT",
      "caller TEXT",
      "cancel TEXT",
      "owner TEXT",
      "cut_at INTEGER",
      "data TEXT",
      "results TEXT",
      "results_by INTEGER",
      "results_text TEXT",
      "results_why TEXT",
      "unsent INTEGER"
    ]
  ]

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path`, with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc "The row of run `id`, or nil."
  @spec get(db, String.t()) :: map | nil
  def get(db, id), do: List.first(Store.select(db, "runs", @columns, "id=?1", [id]))

  @doc "The columns, in order: a row is a map with each."
  @spec columns() :: [atom]
  def columns, do: @columns

  @doc "Every row."
  @spec all(db) :: [map]
  def all(db), do: Store.select(db, "runs", @columns, "1 = 1", [])

  @doc "The rows not yet ended: `queued` or `sent`."
  @spec open_rows(db) :: [map]
  def open_rows(db),
    do: Store.select(db, "runs", @columns, "state IN ('queued', 'sent')", [])

  @doc "The rows ended whose waiter was not told yet: `told` is 0."
  @spec untold(db) :: [map]
  def untold(db),
    do: Store.select(db, "runs", @columns, "state NOT IN ('queued', 'sent') AND told = 0", [])

  @doc "The rows whose results are owed."
  @spec owed(db) :: [map]
  def owed(db), do: Store.select(db, "runs", @columns, "results = 'owed'", [])

  @doc "Writes the row (a map with every column)."
  @spec put(db, map) :: :ok
  def put(db, row), do: Store.upsert(db, "runs", Enum.map(@columns, &{&1, Map.get(row, &1)}))

  @doc "Writes the rows in one transaction, so all of them are written or none."
  @spec put_all(db, [map]) :: :ok
  def put_all(db, rows), do: Store.transaction(db, fn -> Enum.each(rows, &put(db, &1)) end)

  @doc """
  A run's spec as the row's `spec` keeps it: the term in base64, which a home move declares and
  decodes (`HomeMove.Encoded`). `spec/1` reads it back.

      iex> alias CodingAgentFramework.Runs.Table
      iex> Table.spec(Table.spec_text(%{worktree: "/w/a"}))
      %{worktree: "/w/a"}
  """
  @spec spec_text(term) :: String.t()
  def spec_text(spec), do: Base.encode64(:erlang.term_to_binary(spec))

  @doc """
  A row's `spec`, read; it raises on a text this table did not write. Not `:safe`: a later
  build's option has a name this one may not know, and the raise would end `Runs`.
  """
  @spec spec(String.t()) :: term
  def spec(text), do: :erlang.binary_to_term(Base.decode64!(text))
end
