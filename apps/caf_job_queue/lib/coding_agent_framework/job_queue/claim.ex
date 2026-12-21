defmodule CodingAgentFramework.JobQueue.Claim do
  @moduledoc """
  The worker's three writes to a job's row: the claim, the beat and the finish (`docs/design.md`,
  "The claim and the beat"; `model/tla/JobQueue.tla`'s `Claim`, `End` and `Timeout`). Each is
  one `UPDATE` that compares the row's id, state and fence, so a grant withdrawn or made again
  refuses the worker that holds the old fence: `{:refused, :stale}`. At most one worker runs a
  job (`NoDoubleGrant`).

  A worker calls these on its own connection to the queue's file (`JobQueue.Table.open/1`).
  SQLite has one writer at a time, so two claims of one grant never both change the row. Each
  write stamps the worker's wall-clock ms.

  A pure module over `Store`: it starts no process.

      iex> alias CodingAgentFramework.JobQueue.{Claim, Table}
      iex> {:ok, db} = Table.open(Path.join(CodingAgentFramework.TestHost.test_dir(), "c.db"))
      iex> {:ok, job} = Table.ask(db, %{module: "Runs", kind: :light, key: "fmt", owner: %{},
      ...>   where: %{host: "w"}, units: 1, repeats: false, timeout: 60_000, payload: %{}}, 1)
      iex> {:ok, fence} = Table.grant(db, job.id, "w", 2)
      iex> Claim.claim(db, {job.id, fence}, "runs:w")
      {:ok, :running}
      iex> Claim.claim(db, {job.id, fence}, "runs:w")
      {:refused, :stale}
      iex> Claim.beat(db, {job.id, fence}, :live)
      {:ok, :live}
      iex> Claim.finish(db, {job.id, fence}, :failed, :timeout)
      {:ok, :failed}
      iex> Claim.finish(db, {job.id, fence}, :done, 0)
      {:refused, :stale}
  """

  alias CodingAgentFramework.Store

  @typedoc "A grant as its worker was told it: the job's id and the fence it was granted under."
  @type grant :: {id :: integer, fence :: pos_integer}

  @doc """
  The claim: the `granted` job goes `running` under `worker`, its first beat now. Answers
  `{:ok, :running}`, or `{:refused, :stale}` when the job was withdrawn or granted again, and
  then the worker runs nothing.
  """
  @spec claim(Store.db(), grant, String.t()) :: {:ok, :running} | {:refused, :stale}
  def claim(db, {id, fence}, worker) do
    sql = """
    UPDATE job_queue SET state = 'running', worker = ?3, beat_at = ?4
    WHERE id = ?1 AND state = 'granted' AND fence = ?2 RETURNING id
    """

    case Store.query(db, sql, [id, fence, worker, now()]) do
      [_] -> {:ok, :running}
      [] -> {:refused, :stale}
    end
  end

  @doc """
  The beat: the keeper's read of the running work. `:live` stamps `beat_at`; `:gone` marks
  the work read ended (`ended_at`), so the next sweep takes the job. Answers `{:ok, read}`,
  `{:ok, {:end_asked, why}}` when a cancel or a hold asked the work to end, and then the
  worker ends it and finishes `canceled`, or `{:refused, :stale}` when the claim is gone, and
  then the worker stops the work.
  """
  @spec beat(Store.db(), grant, :live | :gone) ::
          {:ok, :live | :gone | {:end_asked, String.t()}} | {:refused, :stale}
  def beat(db, {id, fence}, read) when read in [:live, :gone] do
    column = if read == :live, do: "beat_at", else: "ended_at"

    sql = """
    UPDATE job_queue SET #{column} = ?3 WHERE id = ?1 AND state = 'running' AND fence = ?2
    RETURNING end_asked
    """

    case Store.query(db, sql, [id, fence, now()]) do
      [[nil]] -> {:ok, read}
      [[why]] -> {:ok, {:end_asked, why}}
      [] -> {:refused, :stale}
    end
  end

  @doc """
  The finish: the running job ends `state`, with `reason` (stored by `Store.text/1`). `:done`
  takes any reason, such as an exit code; `:failed` and `:canceled` must give one, else `{:bad,
  :reason}`. At its run timeout the worker ends the work and calls `finish(db, grant, :failed,
  :timeout)`. Answers `{:ok, state}`, or `{:refused, :stale}` under an old fence.
  """
  @spec finish(Store.db(), grant, :done | :failed | :canceled, term) ::
          {:ok, :done | :failed | :canceled} | {:refused, :stale} | {:bad, :reason}
  def finish(_db, _grant, state, nil) when state in [:failed, :canceled], do: {:bad, :reason}

  def finish(db, {id, fence}, state, reason) when state in [:done, :failed, :canceled] do
    sql = """
    UPDATE job_queue SET state = ?3, reason = ?4, ended_at = ?5
    WHERE id = ?1 AND state = 'running' AND fence = ?2 RETURNING id
    """

    case Store.query(db, sql, [id, fence, Atom.to_string(state), Store.text(reason), now()]) do
      [_] -> {:ok, state}
      [] -> {:refused, :stale}
    end
  end

  defp now, do: System.os_time(:millisecond)
end
