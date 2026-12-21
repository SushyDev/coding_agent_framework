defmodule CodingAgentFramework.JobQueue.Table do
  @moduledoc """
  `job_queue`: one row per job, in the queue's own SQLite file (`docs/design.md`, "The job
  queue"; `model/tla/JobQueue.tla`). A waiting job is a row, never a process, so a restart
  keeps every job and its place. This module holds the ask by key, the grant's write, the
  withdraw, the sweep and the lost release. The worker's writes, the claim, the beat and the
  finish, are `JobQueue.Claim`'s.

  A pure module over `Store`: it starts no process. Every time is wall-clock ms the caller
  passes, so the rows' times mean the same after a restart.

  A row reads back as a map of its columns. `state` and `kind` are atoms; `reason` is text as
  `Store.text/1` stores it; `owner`, `where` and `payload` are the JSON they were stored as.

  **The run timeout.** Every job states `timeout:`, its run timeout in ms, counted from the
  claim. An ask with none is refused `{:bad, :timeout}` before any row. `caf-run --timeout S`
  is `timeout: S * 1000`, the same ms `Runs.ask/1` reads and `Jobs.run/6` takes.

      iex> alias CodingAgentFramework.JobQueue.Table
      iex> {:ok, db} = Table.open(Path.join(CodingAgentFramework.TestHost.test_dir(), "q.db"))
      iex> ask = %{module: "Runs", kind: :heavy, key: "wt:mix test", owner: %{pid: "<0.1.0>"},
      ...>        where: %{host: "w"}, units: 1, repeats: true, timeout: 600_000, payload: %{command: "mix test"}}
      iex> {:ok, job} = Table.ask(db, ask, 1_000)
      iex> {job.state, job.class, job.priority, job.first, job.fence}
      {:queued, "slot", 3, 1_000, 0}
      iex> {:ok, again} = Table.ask(db, ask, 2_000)
      iex> {again.id, again.first}
      {job.id, 1_000}
      iex> Table.ask(db, Map.delete(ask, :timeout), 3_000)
      {:bad, :timeout}
  """

  alias CodingAgentFramework.Store

  @columns ~w(id module kind key owner where class units priority repeats state reason first
              fence host granted_at worker beat_at lost_at end_asked ended_at timeout payload)a

  # `where` is an SQL keyword, so the column is quoted wherever it is named.
  @schema """
  CREATE TABLE IF NOT EXISTS job_queue (
    id INTEGER PRIMARY KEY, module TEXT NOT NULL, kind TEXT NOT NULL, key TEXT NOT NULL,
    owner TEXT NOT NULL, "where" TEXT NOT NULL, class TEXT NOT NULL, units INTEGER NOT NULL,
    priority INTEGER NOT NULL, repeats INTEGER NOT NULL, state TEXT NOT NULL, reason TEXT,
    first INTEGER NOT NULL, fence INTEGER NOT NULL DEFAULT 0, host TEXT, granted_at INTEGER,
    worker TEXT, beat_at INTEGER, lost_at INTEGER, end_asked TEXT, ended_at INTEGER,
    timeout INTEGER NOT NULL, payload TEXT NOT NULL);
  CREATE UNIQUE INDEX IF NOT EXISTS job_queue_live ON job_queue (module, kind, key)
    WHERE state IN ('queued', 'granted', 'running');
  CREATE INDEX IF NOT EXISTS job_queue_host ON job_queue (state, host);
  """

  # The kinds' slot class and priority (the design's "Kinds"). A smaller priority goes first.
  @kinds %{
    landing: {"slot", 1, false},
    start: {"seat", 2, false},
    heavy: {"slot", 3, true},
    light: {"light", 3, true}
  }

  @live "state IN ('queued', 'granted', 'running')"

  # Each stored name, read back as its atom.
  @atoms Map.new(
           ~w(queued granted running done failed canceled landing start heavy light)a,
           &{Atom.to_string(&1), &1}
         )

  @type job :: %{atom => term}
  @type ask :: %{
          module: String.t(),
          kind: :landing | :start | :heavy | :light,
          key: String.t(),
          owner: map,
          where: map,
          units: pos_integer,
          repeats: boolean,
          timeout: pos_integer,
          payload: map
        }

  @doc "Opens (and creates) the queue's file at `path` with its table, as `Store.open/3` does."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, {:sqlite, term}}
  def open(path), do: Store.open(path, @schema)

  @doc """
  Asks for a job by its key `{module, kind, key}`, at `now`. A live job under the key is the
  answer, with its place, fence and grant, and the asker becomes its owner. Otherwise a new row
  is written `queued` with `first` at `now`. Answers `{:ok, job}`, or `{:bad, field}` for the
  first field out of shape, before any row: `:timeout` for a job with no run timeout, and
  `:repeats` for a landing or start that says it repeats.
  """
  @spec ask(Store.db(), ask, integer) :: {:ok, job} | {:bad, atom}
  def ask(db, ask, now) do
    with :ok <- check(ask) do
      {class, priority, _} = @kinds[ask.kind]

      Store.transaction(db, fn ->
        case live(db, ask) do
          [id] ->
            Store.update(db, "job_queue", id, owner: ask.owner)
            {:ok, get(db, id)}

          [] ->
            fields = [
              module: ask.module,
              kind: ask.kind,
              key: ask.key,
              owner: ask.owner,
              where: ask.where,
              class: class,
              units: ask.units,
              priority: priority,
              repeats: if(ask.repeats, do: 1, else: 0),
              state: :queued,
              first: now,
              timeout: ask.timeout,
              payload: ask.payload
            ]

            names = Enum.map_join(fields, ",", &~s("#{elem(&1, 0)}"))
            values = Enum.map(fields, &Store.text(elem(&1, 1)))
            sql = "INSERT INTO job_queue (#{names}) VALUES (#{Store.marks(length(fields))})"
            [[id]] = Store.query(db, sql <> " RETURNING id", values)
            {:ok, get(db, id)}
        end
      end)
    end
  end

  defp check(ask) do
    cond do
      not match?(t when is_integer(t) and t > 0, ask[:timeout]) -> {:bad, :timeout}
      not Map.has_key?(@kinds, ask[:kind]) -> {:bad, :kind}
      not is_binary(ask[:key]) or not is_binary(ask[:module]) -> {:bad, :key}
      not is_map(ask[:owner]) -> {:bad, :owner}
      not is_map(ask[:where]) -> {:bad, :where}
      not is_map(ask[:payload]) -> {:bad, :payload}
      not match?(u when is_integer(u) and u > 0, ask[:units]) -> {:bad, :units}
      not is_boolean(ask[:repeats]) -> {:bad, :repeats}
      ask.repeats and not elem(@kinds[ask.kind], 2) -> {:bad, :repeats}
      true -> :ok
    end
  end

  defp live(db, ask) do
    sql = "SELECT id FROM job_queue WHERE module = ?1 AND kind = ?2 AND key = ?3 AND #{@live}"
    db |> Store.query(sql, [ask.module, Store.text(ask.kind), ask.key]) |> List.flatten()
  end

  @doc "The job with this id: `{:ok, job}`, or `{:refused, :none}`."
  @spec fetch(Store.db(), integer) :: {:ok, job} | {:refused, :none}
  def fetch(db, id) do
    case get(db, id) do
      nil -> {:refused, :none}
      job -> {:ok, job}
    end
  end

  defp get(db, id) do
    names = Enum.map_join(@columns, ",", &~s("#{&1}"))

    case Store.query(db, "SELECT #{names} FROM job_queue WHERE id = ?1", [id]) do
      [values] -> @columns |> Store.row(values) |> load()
      [] -> nil
    end
  end

  defp load(row) do
    %{
      row
      | kind: @atoms[row.kind],
        state: @atoms[row.state],
        repeats: row.repeats == 1,
        owner: JSON.decode!(row.owner),
        where: JSON.decode!(row.where),
        payload: JSON.decode!(row.payload)
    }
  end

  @doc """
  The grant's one write (the order that picks the job is the grant's, not this module's): a
  `queued` job goes `granted` on `host` at `now`, its fence raised by one. Answers `{:ok,
  fence}`, the fence its worker claims under, or `{:refused, :not_queued}`.
  """
  @spec grant(Store.db(), integer, String.t(), integer) ::
          {:ok, pos_integer} | {:refused, :not_queued}
  def grant(db, id, host, now) do
    sql = """
    UPDATE job_queue SET state = 'granted', host = ?2, granted_at = ?3, fence = fence + 1
    WHERE id = ?1 AND state = 'queued' RETURNING fence
    """

    case Store.query(db, sql, [id, host, now]) do
      [[fence]] -> {:ok, fence}
      [] -> {:refused, :not_queued}
    end
  end

  @doc """
  The withdraw: each `granted` job with no claim `claim_bound` ms after its grant, or after
  `since` (the queue's start) when that is later, goes back to `queued` with its `first`, so
  it keeps its place. A late claim under its fence is then refused `stale`. Answers the ids.
  """
  @spec withdraw(Store.db(), integer, pos_integer, integer) :: [integer]
  def withdraw(db, now, claim_bound, since) do
    back(db, "state = 'granted' AND max(granted_at, ?1) <= ?2", [since, now - claim_bound])
  end

  defp back(db, where, args) do
    sql = """
    UPDATE job_queue SET state = 'queued', host = NULL, granted_at = NULL WHERE #{where}
    RETURNING id
    """

    db |> Store.query(sql, args) |> List.flatten() |> Enum.sort()
  end

  @doc """
  The sweep: each `running` job on a host not lost whose keeper read its work gone, or whose
  newest beat is `beat_bound` ms old, counted from `since` (the queue's start) when that is
  later. A job that repeats goes back to `queued` with its `first`; any other fails
  `worker_gone`. Answers `[{id, state}]`.
  """
  @spec sweep(Store.db(), integer, pos_integer, integer) :: [{integer, :queued | :failed}]
  def sweep(db, now, beat_bound, since) do
    where = "state = 'running' AND lost_at IS NULL AND (ended_at IS NOT NULL OR
             max(beat_at, ?1) <= ?2)"

    release(db, where, [since, now - beat_bound], "worker_gone", now)
  end

  # A job that repeats goes back to `queued`, keeping `first`; any other fails with `reason`.
  defp release(db, where, args, reason, now) do
    n = length(args)

    sql = """
    UPDATE job_queue SET
      state = CASE repeats WHEN 1 THEN 'queued' ELSE 'failed' END,
      reason = CASE repeats WHEN 1 THEN NULL ELSE ?#{n + 1} END,
      ended_at = CASE repeats WHEN 1 THEN NULL ELSE ?#{n + 2} END,
      host = NULL, granted_at = NULL, worker = NULL, beat_at = NULL, lost_at = NULL
    WHERE #{where} RETURNING id, state
    """

    db
    |> Store.query(sql, args ++ [reason, now])
    |> Enum.map(fn [id, state] -> {id, @atoms[state]} end)
    |> Enum.sort()
  end

  @doc """
  A host's beat expired at `now`: its `granted` jobs go back to `queued` at once, since nothing
  was sent, and its `running` jobs are marked `lost_at` and keep their units. The sweep does
  not take a marked job. Answers `%{withdrawn: ids, marked: ids}`.
  """
  @spec host_lost(Store.db(), String.t(), integer) :: %{withdrawn: [integer], marked: [integer]}
  def host_lost(db, host, now) do
    Store.transaction(db, fn ->
      withdrawn = back(db, "state = 'granted' AND host = ?1", [host])

      sql = """
      UPDATE job_queue SET lost_at = ?2 WHERE state = 'running' AND host = ?1 AND lost_at IS NULL
      RETURNING id
      """

      marked = db |> Store.query(sql, [host, now]) |> List.flatten() |> Enum.sort()
      %{withdrawn: withdrawn, marked: marked}
    end)
  end

  @doc """
  The lost release: each `running` job marked lost on `host` `lost` ms ago or more, by which
  its own run timeout has ended it there, goes back to `queued` when it repeats and fails
  `host_lost` otherwise. Its units are then free. A host that beat again before this clears
  its marks with `host_back/2`. Answers `[{id, state}]`.
  """
  @spec release_lost(Store.db(), String.t(), integer, pos_integer) :: [
          {integer, :queued | :failed}
        ]
  def release_lost(db, host, now, lost) do
    where = "state = 'running' AND host = ?1 AND lost_at <= ?2"
    release(db, where, [host, now - lost], "host_lost", now)
  end

  @doc "A lost host beats again: its running jobs' marks are cleared. Answers their ids."
  @spec host_back(Store.db(), String.t()) :: [integer]
  def host_back(db, host) do
    sql =
      "UPDATE job_queue SET lost_at = NULL WHERE host = ?1 AND lost_at IS NOT NULL RETURNING id"

    db |> Store.query(sql, [host]) |> List.flatten() |> Enum.sort()
  end
end
