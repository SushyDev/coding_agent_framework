defmodule CodingAgentFramework.Jobs.Table do
  @moduledoc """
  `jobs`: one row per job, keyed by its id, which `Jobs` alone writes (`model/tla/Copy.tla`'s
  `row` and `rcode`, durable).

  `state` is `asked`, `starting` (its start is being sent, until `start_until`, wall-clock ms),
  `running`, then the end read from the host: `exited` with its `code`, `timedout`, `canceled`
  (`Jobs.cancel/2` ended it there), or `lost`
  (a dead socket with no exit file); or `refused` (nothing ran), or `interrupted` (a restart, or
  the end of its caller, left it `asked`: nothing was sent). `worktree` is the path its fetch
  writes into. `lease` is the id of the `Scheduler`'s lease it runs under (its fencing token),
  if it asked for one. A job its lease refused is `refused` with `reason` (`queue_full`,
  `deadline`, `pressure`, `allowance`, or the framework's own, such as `scheduler_ended`) and
  `retry_at` (wall-clock ms): not a failed run, and when to ask again, under a new id. `host`, `project` and `name`
  name the copy it runs in; `argv` is the command, as JSON, written with the row; `deadline` is the call's, wall-clock ms. `late` is `owed` once its
  call answered unknown or was cut by a restart, and `told` once its end was handed on. `cancel`
  is `asked` once a caller asked `Jobs` to end the job on its host (F-308). `history` is the
  heavy entry's key its run's time is kept under (F-369, `CodingAgentFramework.Jobs.History`),
  and `began` when its start was sent, wall-clock ms. `clone` is the name of the run's own
  database on its host (F-372, `CodingAgentFramework.Jobs.Database`) while it may be there, and
  empty once it was dropped. `run` is the run the job is a grant of, when its caller named one
  (F-371; else the job is its own run), and `stale` the run's current fence, the greatest
  lease of its jobs sent, when the job's end
  was read under an older one: the end is the row's own, never the run's. `late` is then
  `stale`: the end is not handed on.
  `record` is what the sync recorded of the paths the run fetches (F-456): the fetch of an end
  read late, `Jobs.fetch/3`, checks the worktree against it.
  A job started by key (F-576, `Jobs.start/6`) has `key`, the client's opaque string, unique
  among the rows `asked`, `starting` or `running` (the index `jobs_live_key`); `starter`, the
  agent that started it; `log`, its log's path on its host; `fetched`, its fetch's outcome as
  JSON once its end was read (`{"fetched": paths}` or `{"not_fetched": why}`); and `woke`,
  `told` once its starter was woken by its end. `caller` is the wrapper that asked for a run's job
  (F-759, `Runs.Remote`), its pid and start time, or nil for a job no wrapper asked for. `owner`
  is the agent that may end the job by its id (F-879), as `Runs.Follow`'s row names it, or nil.
  `changed` (F-894) is `owed` for a job alone in its copy until its end is written, and then what
  the compare of its copy said, as JSON: `{"count": n, "paths": paths}` or `{"unknown": why}`. It is
  nil for a job never compared.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.Jobs.Table.open(path)
      iex> CodingAgentFramework.Jobs.Table.get(db, "j1")
      nil

  `copy` names the copy the job runs in on its host (F-923). A row without one runs in the copy
  its `name` names, as every row did before: `copy/1` reads either.
  """

  alias CodingAgentFramework.Jobs.{History, Holds}
  alias CodingAgentFramework.Store

  @columns ~w(id host project name state code start_until deadline late worktree lease reason
              retry_at argv cancel history began clone run stale record key starter log fetched
              woke caller owner changed copy)a
  # A file made before a column gains it; a newer file already has it.
  @added [
    "copy TEXT",
    "worktree TEXT",
    "lease INTEGER",
    "reason TEXT",
    "retry_at INTEGER",
    "argv TEXT",
    "cancel TEXT",
    "history TEXT",
    "began INTEGER",
    "clone TEXT",
    "run TEXT",
    "stale INTEGER",
    "record TEXT",
    "key TEXT",
    "starter TEXT",
    "log TEXT",
    "fetched TEXT",
    "woke TEXT",
    "caller TEXT",
    "owner TEXT",
    "changed TEXT"
  ]
  # One live row per key (F-576, `model/tla/Job.tla`'s `OneLivePerKey`): the store refuses a
  # second, whatever the code above it checks.
  @live_key """
  CREATE UNIQUE INDEX IF NOT EXISTS jobs_live_key ON jobs(key)
    WHERE key IS NOT NULL AND state IN ('asked', 'starting', 'running');
  """
  # The two reads of `Jobs`' start (F-868): the first reads no ended row, and the second reads
  # its index alone: `state` is in it because SQLite checks it again for each entry.
  @start_reads """
  CREATE INDEX IF NOT EXISTS jobs_cut ON jobs(state)
    WHERE late IS NULL AND state IN ('asked', 'starting', 'running');
  CREATE INDEX IF NOT EXISTS jobs_ended_worktree ON jobs(worktree, state)
    WHERE worktree IS NOT NULL AND state IN ('exited', 'timedout');
  """
  # The reads of each settle, and of a run `alone` (F-869). Each index holds only the rows its
  # read answers, or a copy's few open ones, so a settled row is in none of them. Each but
  # `jobs_cloned` is on columns its read compares with `=` or `IS NULL`, so the rows come in the
  # table's order.
  @settle_reads """
  CREATE INDEX IF NOT EXISTS jobs_owed ON jobs(late) WHERE late = 'owed';
  CREATE INDEX IF NOT EXISTS jobs_unwoken ON jobs(woke)
    WHERE woke IS NULL AND key IS NOT NULL
      AND state IN ('exited', 'timedout', 'canceled', 'lost', 'refused', 'interrupted');
  CREATE INDEX IF NOT EXISTS jobs_cloned ON jobs(clone) WHERE clone IS NOT NULL;
  DROP INDEX IF EXISTS jobs_open_copy;
  CREATE INDEX IF NOT EXISTS jobs_open_in_copy ON jobs(host, project, COALESCE(copy, name))
    WHERE state IN ('asked', 'starting', 'running');
  """
  # A run's jobs (F-905), by the text `of_run/2` compares, so SQLite finds a job with no `run` too.
  # The rows of one run come in the table's order, as they did from a walk of it.
  @run_read "CREATE INDEX IF NOT EXISTS jobs_run ON jobs(COALESCE(run, id));"
  @schema """
  CREATE TABLE IF NOT EXISTS jobs (
    id TEXT PRIMARY KEY, host TEXT NOT NULL, project TEXT NOT NULL, name TEXT NOT NULL,
    state TEXT NOT NULL, code INTEGER, start_until INTEGER, deadline INTEGER,
    late TEXT);
  """

  @type db :: Store.db()

  # How many other ended jobs the `Tracker`'s whole read keeps (F-917b), until the app says what
  # its panel shows.
  @ended 200

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source (F-171): a
  writer's table, read now; topic `jobs` (`Jobs` cues one topic for every host), scope
  `{host, "jobs"}` (the source's `host:` option), rows of kind `:jobs`, every host's.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      open: [added: [jobs: @added]],
      table: "jobs",
      reads: nil,
      columns: @columns,
      scope: [],
      topic: "jobs",
      host_topic: false,
      group: "jobs",
      kind: :jobs,
      name: nil,
      all: fn db, _filter -> shown(db, @ended) end,
      bounded: true
    }
  end

  @doc """
  The jobs the `Tracker`'s views take, by id (F-917b): every job `asked`, `starting` or
  `running`; every ended job of a run that has one of those (`COALESCE(run, id)`); every job
  whose end is still owed to its caller (`late` is `owed`); and the `ended` newest of the
  others. The table keeps every job of every host, so a read of every row grew without end.
  A run that waits between two jobs has no live job, so its last job is kept only while it is
  among the `ended` newest: the runs are in a file of their own (`Runs`), which this read does
  not join.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "shown.db")
      iex> {:ok, db} = CodingAgentFramework.Jobs.Table.open(path)
      iex> CodingAgentFramework.Jobs.Table.shown(db, 200)
      []
  """
  @spec shown(db, pos_integer) :: [map]
  def shown(db, ended) do
    live = "state IN ('asked', 'starting', 'running')"

    # Each by an index: `jobs_run` for every job of a run with a live job, the live ones among
    # them, and `jobs_owed`. One statement with `OR` would scan the table.
    runs = "COALESCE(run, id) IN (SELECT COALESCE(run, id) FROM jobs WHERE #{live})"

    # By the table's own order, newest first: the read stops at the `ended`-th row that matches.
    newest = "NOT (#{live}) ORDER BY rowid DESC LIMIT ?1"

    (Store.select(db, "jobs", @columns, runs, []) ++
       Store.select(db, "jobs", @columns, "late = 'owed'", []) ++
       Store.select(db, "jobs", @columns, newest, [ended]))
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(& &1.id)
  end

  @doc "Opens (and creates) the file at `path`, with the table, `run_history` (F-369) and `holds` (F-923)."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path),
    do:
      Store.open(path, @schema <> History.schema() <> Holds.schema(),
        added: [jobs: @added],
        then: @live_key <> @start_reads <> @settle_reads <> @run_read
      )

  @doc "The row of `id`, or nil."
  @spec get(db, String.t()) :: map | nil
  def get(db, id), do: List.first(Store.select(db, "jobs", @columns, "id=?1", [id]))

  @doc "Every row."
  @spec all(db) :: [map]
  def all(db), do: Store.select(db, "jobs", @columns, "1 = 1", [])

  @doc """
  The rows a restart cut: `asked`, `starting` or `running`, and not `late` yet, in the order
  they were last written (F-868). `Jobs` reads them once, at its start, and marks each.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "cut.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "j1", host: "h", project: "p", name: "w", state: "running"}
      iex> Table.put(db, row)
      iex> Table.put(db, Map.merge(row, %{id: "j2", late: "owed"}))
      iex> Table.put(db, %{row | id: "j3", state: "exited"})
      iex> Enum.map(Table.cut(db), & &1.id)
      ["j1"]
  """
  @spec cut(db) :: [map]
  def cut(db) do
    where = "late IS NULL AND state IN ('asked', 'starting', 'running') ORDER BY rowid"
    Store.select(db, "jobs", @columns, where, [])
  end

  @doc """
  The worktrees of the rows `exited` or `timedout`, each once (F-868). A fetch starts once such
  an end is written, so only these can hold the temporary folder of a fetch a restart cut.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "ended.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "j1", host: "h", project: "p", name: "w", worktree: "/w", state: "exited"}
      iex> Table.put(db, row)
      iex> Table.put(db, %{row | id: "j2", state: "timedout"})
      iex> Table.put(db, %{row | id: "j3", worktree: "/v", state: "running"})
      iex> Table.ended_worktrees(db)
      ["/w"]
  """
  @spec ended_worktrees(db) :: [String.t()]
  def ended_worktrees(db) do
    sql =
      "SELECT DISTINCT worktree FROM jobs " <>
        "WHERE worktree IS NOT NULL AND state IN ('exited', 'timedout')"

    for [worktree] <- Store.query(db, sql, []), do: worktree
  end

  @doc """
  The rows with `late` `owed`, in every state, in the order they were last written (F-869): an
  ended one's end is to be handed on, and an open one's job is to be read on its host.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "owed.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "j1", host: "h", project: "p", name: "w", state: "exited", late: "owed"}
      iex> Table.put(db, row)
      iex> Table.put(db, %{row | id: "j2", state: "running"})
      iex> Table.put(db, %{row | id: "j3", late: "told"})
      iex> Enum.map(Table.owed(db), & &1.id)
      ["j1", "j2"]
  """
  @spec owed(db) :: [map]
  def owed(db), do: Store.select(db, "jobs", @columns, "late = 'owed' ORDER BY rowid", [])

  @doc """
  The ids of the ended rows started by key whose starter was not woken yet, in the order they
  were last written (F-576, F-869).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "unwoken.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "j1", host: "h", project: "p", name: "w", state: "exited", key: "k"}
      iex> Table.put(db, row)
      iex> Table.put(db, Map.merge(row, %{id: "j2", woke: "told"}))
      iex> Table.put(db, %{row | id: "j3", key: nil})
      iex> Table.unwoken(db)
      ["j1"]
  """
  @spec unwoken(db) :: [String.t()]
  def unwoken(db) do
    where =
      "woke IS NULL AND key IS NOT NULL AND state IN " <>
        "('exited', 'timedout', 'canceled', 'lost', 'refused', 'interrupted') ORDER BY rowid"

    for r <- Store.select(db, "jobs", [:id], where, []), do: r.id
  end

  @doc """
  The name of the copy a job's row, or its place, names: its `copy`, else its `name` (F-923).

      iex> alias CodingAgentFramework.Jobs.Table
      iex> {Table.copy(%{name: "w", copy: "+copy-1"}), Table.copy(%{name: "w", copy: nil})}
      {"+copy-1", "w"}
      iex> Table.copy(%{name: "w"})
      "w"
  """
  @spec copy(map) :: String.t()
  def copy(%{copy: copy}) when is_binary(copy), do: copy
  def copy(%{name: name}), do: name

  @doc """
  The id of another row of `row`'s copy that may still start, runs, or ran with its end not yet
  read (`asked`, `starting` or `running`), or nil (F-869). Of several, it is the one whose last
  write is the oldest. A run `alone` is refused while there is one.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "beside.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "j1", host: "h", project: "p", name: "w", state: "running"}
      iex> Table.put(db, row)
      iex> {Table.open_beside(db, row), Table.open_beside(db, %{row | id: "j2"})}
      {nil, "j1"}
  """
  @spec open_beside(db, map) :: String.t() | nil
  def open_beside(db, row) do
    where =
      "host = ?1 AND project = ?2 AND COALESCE(copy, name) = ?3 AND id <> ?4 " <>
        "AND state IN ('asked', 'starting', 'running') ORDER BY rowid LIMIT 1"

    case Store.select(db, "jobs", [:id], where, [row.host, row.project, copy(row), row.id]) do
      [%{id: id}] -> id
      [] -> nil
    end
  end

  @doc """
  The rows of run `run` (F-371): each job that names it, and the job whose id it is when that
  job names none, in the order they were last written, by the index `jobs_run` (F-905).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "run.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "r1", host: "a", project: "p", name: "w", state: "running", lease: 1}
      iex> Table.put(db, row)
      iex> Table.put(db, %{row | id: "r1-2", host: "b", lease: 2} |> Map.put(:run, "r1"))
      iex> db |> Table.of_run("r1") |> Enum.map(& &1.lease) |> Enum.sort()
      [1, 2]
  """
  @spec of_run(db, String.t()) :: [map]
  def of_run(db, run),
    do: Store.select(db, "jobs", @columns, "COALESCE(run, id) = ?1 ORDER BY rowid", [run])

  @doc """
  The jobs that may still run in a copy of `worktree`, or fetch into it: `asked`, `starting`
  or `running`. While one is, the worktree is not swept (F-311).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "live.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "j1", host: "h", project: "p", name: "w", worktree: "/w", state: "running"}
      iex> Table.put(db, row)
      iex> Table.put(db, %{row | id: "j2", state: "exited"})
      iex> Enum.map(Table.live(db, "/w"), & &1.id)
      ["j1"]
  """
  @spec live(db, String.t()) :: [map]
  def live(db, worktree),
    do:
      Store.select(
        db,
        "jobs",
        @columns,
        "worktree = ?1 AND state IN ('asked', 'starting', 'running')",
        [worktree]
      )

  @doc """
  The copies of `host` a job may still run in, or fetch from, as `{project, copy}`: those of
  its rows `asked`, `starting` or `running`, and those a run holds (F-923). Eviction keeps each
  (F-667).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "copies.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "j1", host: "h", project: "p", name: "w", worktree: "/w", state: "asked"}
      iex> Table.put(db, row)
      iex> Table.put(db, %{row | id: "j2", name: "v", state: "exited"})
      iex> Table.put(db, Map.merge(row, %{id: "j3", copy: "+copy-1"}))
      iex> db |> Table.live_copies("h") |> Enum.sort()
      [{"p", "+copy-1"}, {"p", "w"}]
  """
  @spec live_copies(db, String.t()) :: [{String.t(), String.t()}]
  def live_copies(db, host) do
    where = "host = ?1 AND state IN ('asked', 'starting', 'running')"
    rows = Store.select(db, "jobs", [:project, :name, :copy], where, [host])
    held = for %{host: ^host} = hold <- Holds.live(db), do: {hold.project, hold.copy}
    Enum.uniq(for(r <- rows, do: {r.project, copy(r)}) ++ held)
  end

  @doc """
  The row of key `key` that is not ended, or nil (F-576).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "key.db")
      iex> alias CodingAgentFramework.Jobs.Table
      iex> {:ok, db} = Table.open(path)
      iex> row = %{id: "j1", host: "h", project: "p", name: "w", state: "exited", key: "k"}
      iex> Table.put(db, row)
      iex> Table.live_key(db, "k")
      nil
  """
  @spec live_key(db, String.t()) :: map | nil
  def live_key(db, key) do
    where = "key = ?1 AND state IN ('asked', 'starting', 'running')"
    List.first(Store.select(db, "jobs", @columns, where, [key]))
  end

  @doc """
  The rows that name a clone (F-372), in the order they were last written: one that may still be
  on its host.
  """
  @spec cloned(db) :: [map]
  def cloned(db) do
    # The index is named: SQLite would scan the table rather than sort the few rows by `rowid`.
    where = "clone IS NOT NULL ORDER BY rowid"
    Store.select(db, "jobs INDEXED BY jobs_cloned", @columns, where, [])
  end

  # Not `Store.upsert/3`: its `OR REPLACE` would remove another job's row that is in the way of
  # `jobs_live_key`, where the store must refuse the write. The new `rowid` puts the row last, as
  # the reads "in the order they were last written" need.
  @put "ON CONFLICT (id) DO UPDATE SET rowid = (SELECT max(rowid) + 1 FROM jobs), " <>
         Enum.map_join(@columns -- [:id], ", ", &"#{&1} = excluded.#{&1}")

  @doc """
  Writes the row (a map with every column) in place of the one with its id. A second row of a
  live key raises, and changes nothing.
  """
  @spec put(db, map) :: :ok
  def put(db, row) do
    Store.insert(db, "jobs", Enum.map(@columns, &{&1, Map.get(row, &1)}), @put)
    :ok
  end

  @doc """
  A sync's record as the row's `record` keeps it (F-456): the term in base64, which a home
  move declares and decodes (`HomeMove.Encoded`). `record/1` reads it back.

      iex> alias CodingAgentFramework.Jobs.Table
      iex> Table.record(Table.record_text(%{paths: ["/w/a"]}))
      {:ok, %{paths: ["/w/a"]}}
  """
  @spec record_text(term) :: String.t()
  def record_text(record), do: Base.encode64(:erlang.term_to_binary(record))

  @doc "A row's `record`, read: `{:ok, term}`, or `:error` for a text this table did not write."
  @spec record(String.t()) :: {:ok, term} | :error
  def record(text) do
    # Not `:safe`: a later build's record may hold a name this one does not know.
    {:ok, :erlang.binary_to_term(Base.decode64!(text))}
  rescue
    ArgumentError -> :error
  end
end
