defmodule CodingAgentFramework.HomeMove.Drain do
  @moduledoc """
  Whether a framework home is drained, so its move may start (`model/tla/HomeMove.tla`'s
  `Check`): no tree holds it, and no agent, service or job of its `caf.db` runs.

    * **The tree.** `<home>/home.lock`'s write lock (`CodingAgentFramework.Store.hold/1`): a
      run takes it with `hold/1` and keeps it to its end, so no app starts under the move; the
      dry run takes it and gives it back. Held by another, it is `{:home_held, lock}`.
    * **Agents and services**, by pid and start time: each `agents` row with a `pid` and its
      `proc_start`, and each `services` row with a `pid` and its `started`, is judged with one
      `ps` on this machine (`CodingAgentFramework.Holder.Process.judge/2`). A process that runs
      is `{:agent, name, pid}` or `{:service, name, pid}`; one `ps` cannot judge (no start time,
      a failed read) is the same with `:unknown` added, as it may run. A pid another program
      took since is not the row's.
    * **Jobs**, by their row: a job `asked`, `starting` or `running` is `{:job, id, state,
      facts}`, as a job's row names no pid, and it may run on another host. `facts` holds the
      row's `host`, `run` and `deadline` (wall-clock ms), and `ends`, what ends it: `:app_start`
      for a job `asked`, as nothing of it reached a host and an app's start marks the row
      `interrupted`; `:cancel` for one `starting` or `running`, which an app ends by
      `CodingAgentFramework.Jobs.cancel/2` (a run's own cancel, `cancel=run-<id>`), or which
      ends at its deadline, its end read from its host by an app. The move ends no job itself.

      CodingAgentFramework.HomeMove.Drain.check("/home/me/agents", "/run/current-system/sw/bin/ps")
      #=> :ok, or {:refused, {:not_drained, [{:agent, "builder", 4242}]}}
  """

  alias CodingAgentFramework.Holder.Process, as: Held
  alias CodingAgentFramework.Store
  alias Exqlite.Sqlite3

  @open_jobs ~w(asked starting running)

  @doc """
  Checks `home` with `ps`, the path of the `ps` program, taking its lock and giving it back at
  once (the dry run's check). A lock file that is not there is not made: no app holds it. Answers `:ok`, `{:refused, {:not_drained, running}}` naming each
  one that runs, or `{:unknown, reason}` when the lock or `caf.db` cannot be read.
  """
  @spec check(String.t(), String.t()) :: :ok | {:refused, term} | {:unknown, term}
  def check(home, ps) do
    held = if File.exists?(lock_path(home)), do: hold(home), else: {:ok, nil}

    with {:ok, held} <- held do
      try do
        running(home, ps)
      after
        if held, do: Store.let_go(held)
      end
    end
  end

  @doc """
  Takes `home`'s `home.lock` (`CodingAgentFramework.Store.hold/1`) for the caller to keep, so no
  app starts under it while the caller holds it. It makes the file when it is not there, as an app does. The lock is the file's inode's: it follows the
  file through a rename. Answers `{:ok, held}` (`{:ok, nil}` when `home` is not there), `{:refused,
  {:not_drained, [{:home_held, lock}]}}`, or `{:unknown, {:home_lock, lock, reason}}`.

  A holder never opens the lock file through any other means while it holds it: the operating
  system gives a process's lock back when the process closes any descriptor of that file.
  """
  @spec hold(String.t()) :: {:ok, nil | Store.db()} | {:refused, term} | {:unknown, term}
  def hold(home) do
    path = lock_path(home)

    if File.dir?(home) do
      case Store.hold(path) do
        {:ok, db} -> {:ok, db}
        {:refused, :held} -> {:refused, {:not_drained, [{:home_held, path}]}}
        {:refused, reason} -> {:unknown, {:home_lock, path, reason}}
      end
    else
      {:ok, nil}
    end
  end

  @doc "The path of `home`'s lock."
  @spec lock_path(String.t()) :: String.t()
  def lock_path(home), do: Path.join(home, "home.lock")

  @doc """
  The lock's files in `home`: the lock, and the files SQLite keeps beside it while a
  connection holds it (its `-journal`, `-wal` and `-shm`), whether there or not.

      iex> CodingAgentFramework.HomeMove.Drain.lock_files("/h")
      ["/h/home.lock", "/h/home.lock-journal", "/h/home.lock-wal", "/h/home.lock-shm"]
  """
  @spec lock_files(String.t()) :: [String.t()]
  def lock_files(home) do
    lock = lock_path(home)
    [lock | for(suffix <- ~w(-journal -wal -shm), do: lock <> suffix)]
  end

  @doc """
  Whether an agent, service or job of `home`'s `caf.db` runs, judged with `ps`. Answers `:ok`,
  `{:refused, {:not_drained, running}}`, or `{:unknown, reason}`.
  """
  @spec running(String.t(), String.t()) :: :ok | {:refused, term} | {:unknown, term}
  def running(home, ps) do
    with {:ok, rows} <- rows(Path.join(home, "caf.db")) do
      case judged(rows, ps) do
        [] -> :ok
        running -> {:refused, {:not_drained, running}}
      end
    end
  end

  defp rows(path) do
    if File.exists?(path) do
      case Sqlite3.open(path, mode: :readonly) do
        {:ok, db} ->
          try do
            read(db)
          after
            Sqlite3.close(db)
          end

        {:error, reason} ->
          {:unknown, {:sqlite, path, reason}}
      end
    else
      {:ok, %{agents: [], services: [], jobs: []}}
    end
  end

  defp read(db) do
    with {:ok, agents} <-
           select(
             db,
             "agents",
             "SELECT name, pid, proc_start FROM agents WHERE pid IS NOT NULL",
             []
           ),
         {:ok, services} <-
           select(
             db,
             "services",
             "SELECT name, pid, started FROM services WHERE pid IS NOT NULL",
             []
           ),
         {:ok, jobs} <-
           maps(
             db,
             "jobs",
             "SELECT * FROM jobs WHERE state IN (?1, ?2, ?3)",
             @open_jobs
           ) do
      {:ok, %{agents: agents, services: services, jobs: jobs}}
    else
      {:error, reason} -> {:unknown, {:sqlite, reason}}
    end
  end

  # A job's rows as maps by their columns, as an older file lacks some of them.
  defp maps(db, table, sql, args) do
    case select(db, table, sql, args) do
      {:ok, []} ->
        {:ok, []}

      {:ok, rows} ->
        with {:ok, stmt} <- Sqlite3.prepare(db, sql) do
          try do
            with {:ok, columns} <- Sqlite3.columns(db, stmt),
                 do: {:ok, Enum.map(rows, &Map.new(Enum.zip(columns, &1)))}
          after
            Sqlite3.release(db, stmt)
          end
        end

      error ->
        error
    end
  end

  # A table an older file lacks holds nothing that runs.
  defp select(db, table, sql, args) do
    with {:ok, [[n]]} <-
           query(db, "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?1", [
             table
           ]) do
      if n == 0, do: {:ok, []}, else: query(db, sql, args)
    end
  end

  defp query(db, sql, args) do
    with {:ok, stmt} <- Sqlite3.prepare(db, sql) do
      try do
        with :ok <- Sqlite3.bind(stmt, args), do: Sqlite3.fetch_all(db, stmt)
      after
        Sqlite3.release(db, stmt)
      end
    end
  end

  defp judged(%{agents: agents, services: services, jobs: jobs}, ps) do
    held = for [name, pid, start] <- agents, do: {:agent, name, pid, start}
    held = held ++ for [name, pid, start] <- services, do: {:service, name, pid, start}
    procs = Enum.map(held, fn {_, _, pid, start} -> {pid, start} end)
    liveness = liveness(procs, ps)

    running =
      for {kind, name, pid, start} <- held,
          state = Map.fetch!(liveness, {pid, start}),
          state in [:live, :unknown],
          do: if(state == :live, do: {kind, name, pid}, else: {kind, name, pid, :unknown})

    running ++ for job <- jobs, do: job(job)
  end

  defp job(%{"id" => id, "state" => state} = row) do
    facts = %{
      host: row["host"],
      run: row["run"],
      deadline: row["deadline"],
      ends: if(state == "asked", do: :app_start, else: :cancel)
    }

    {:job, id, state, facts}
  end

  defp liveness([], _ps), do: %{}

  defp liveness(procs, ps) do
    pids = procs |> Enum.map(&Integer.to_string(elem(&1, 0))) |> Enum.uniq() |> Enum.join(",")
    env = [{"LC_ALL", "C"}, {"TZ", "UTC"}]

    {out, status} =
      System.cmd(ps, ["-o", "pid=,lstart=", "-p", pids], env: env, stderr_to_stdout: true)

    Held.judge({:ok, %{status: status, output: out}}, procs)
  end
end
