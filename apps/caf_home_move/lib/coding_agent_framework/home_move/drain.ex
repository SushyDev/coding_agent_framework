defmodule CodingAgentFramework.HomeMove.Drain do
  @moduledoc """
  Whether a framework home is drained, so its move may start (`model/tla/HomeMove.tla`'s
  `Check`): no tree holds it, nothing of it runs, and nothing of it may start.

  Each table is read in the file the app keeps it in (`CodingAgentFramework.Store.Places`):
  the agents, their moves and the starts in `caf.db`, the services and the jobs in their parts'
  own files. A file that is not there holds nothing only when the directory it would be in
  holds no other database (a part that never ran); otherwise the move looked in the wrong
  place, and the answer is `{:unknown, {:no_database, path, found}}` (F-817). A table a file
  lacks holds nothing (an older file).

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
    * **Moves**: an `agents` row whose `move` is set is `{:move, name, phase}`: the `Mover`
      holds its rows and may resume it on another account.
    * **Starts not settled**: a `main_starts` row in `Mains.Starts.pending/0` (`waiting`,
      `starting`) or a `delegates` row in `Delegates.Table.pending/0` (`waiting` and the calls
      under way) is `{:start, :main | :delegate, id, name, status}`: a restart takes it up and
      starts a process.

      CodingAgentFramework.HomeMove.Drain.check("/home/me/agents", "/run/current-system/sw/bin/ps")
      #=> :ok, or {:refused, {:not_drained, [{:agent, "builder", 4242}]}}
  """

  alias CodingAgentFramework.{Delegates, Store}
  alias CodingAgentFramework.HomeMove.Files
  alias CodingAgentFramework.Holder.Process, as: Held
  alias CodingAgentFramework.Mains.Starts
  alias CodingAgentFramework.Store.Places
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
  Whether anything of `home` runs or may start: an agent, service or job, judged with `ps`; an
  agent's move not ended; a main or delegate start not settled. Each table is read in the file
  the app keeps it in (`CodingAgentFramework.Store.Places`). Answers `:ok`, `{:refused,
  {:not_drained, running}}`, or `{:unknown, reason}`, `{:no_database, path, found}` among them.
  """
  @spec running(String.t(), String.t()) :: :ok | {:refused, term} | {:unknown, term}
  def running(home, ps) do
    with {:ok, rows} <- rows(home) do
      case judged(rows, ps) do
        [] -> :ok
        running -> {:refused, {:not_drained, running}}
      end
    end
  end

  defp rows(home) do
    skip = lock_files(home)

    with {:ok, caf} <- place(home, "", Places.caf_db(), skip, &caf/1),
         {:ok, services} <-
           place(home, Places.part(:services), Places.file(:services), [], &services/1),
         {:ok, jobs} <- place(home, Places.part(:jobs), Places.file(:jobs), [], &jobs/1) do
      {:ok, Map.merge(caf, %{services: services, jobs: jobs})}
    end
  end

  # A file that is not there holds nothing that runs only when its directory holds no database
  # either: the part never ran. A directory that holds another database means the app keeps
  # the table elsewhere than the move looks, which the move cannot judge (F-817).
  defp place(home, dir, file, skip, read) do
    path = Path.join([home, dir, file])

    if File.exists?(path) do
      open(path, read)
    else
      case databases(Path.join(home, dir), skip) do
        [] -> read.(nil)
        found -> {:unknown, {:no_database, path, found}}
      end
    end
  end

  defp databases(dir, skip) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            path = Path.join(dir, name),
            path not in skip,
            match?({:ok, %File.Stat{type: :regular}}, File.lstat(path)),
            Files.kind(path) == :sqlite,
            do: path

      {:error, _} ->
        []
    end
  end

  defp open(path, read) do
    case Sqlite3.open(path, mode: :readonly) do
      {:ok, db} ->
        try do
          case read.(db) do
            {:error, reason} -> {:unknown, {:sqlite, path, reason}}
            other -> other
          end
        after
          Sqlite3.close(db)
        end

      {:error, reason} ->
        {:unknown, {:sqlite, path, reason}}
    end
  end

  defp caf(nil), do: {:ok, %{agents: [], moves: [], starts: []}}

  defp caf(db) do
    with {:ok, agents} <-
           select(
             db,
             "agents",
             "SELECT name, pid, proc_start FROM agents WHERE pid IS NOT NULL",
             []
           ),
         {:ok, moves} <- moves(db),
         {:ok, mains} <- pending(db, "main_starts", Starts.pending()),
         {:ok, delegates} <- pending(db, "delegates", Delegates.Table.pending()) do
      starts =
        for([id, name, status] <- mains, do: {:start, :main, id, name, status}) ++
          for [id, name, status] <- delegates, do: {:start, :delegate, id, name, status}

      {:ok, %{agents: agents, moves: moves, starts: starts}}
    end
  end

  # A move not ended holds the agent's rows and may resume it on another account (`Mover`).
  defp moves(db) do
    with {:ok, columns} <- query(db, "SELECT name FROM pragma_table_info('agents')", []) do
      if ["move"] in columns,
        do: select(db, "agents", "SELECT name, move FROM agents WHERE move IS NOT NULL", []),
        else: {:ok, []}
    end
  end

  # A start not settled starts a process once its lease or reset comes, or a restart takes it up.
  defp pending(db, table, statuses) do
    marks = Enum.map_join(1..length(statuses), ", ", &"?#{&1}")
    sql = "SELECT id, name, status FROM #{table} WHERE status IN (#{marks}) ORDER BY id"
    select(db, table, sql, statuses)
  end

  defp services(nil), do: {:ok, []}

  defp services(db),
    do:
      select(db, "services", "SELECT name, pid, started FROM services WHERE pid IS NOT NULL", [])

  defp jobs(nil), do: {:ok, []}

  defp jobs(db),
    do: maps(db, "jobs", "SELECT * FROM jobs WHERE state IN (?1, ?2, ?3)", @open_jobs)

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

  defp judged(%{agents: agents, services: services, jobs: jobs} = rows, ps) do
    held = for [name, pid, start] <- agents, do: {:agent, name, pid, start}
    held = held ++ for [name, pid, start] <- services, do: {:service, name, pid, start}
    procs = Enum.map(held, fn {_, _, pid, start} -> {pid, start} end)
    liveness = liveness(procs, ps)

    running =
      for {kind, name, pid, start} <- held,
          state = Map.fetch!(liveness, {pid, start}),
          state in [:live, :unknown],
          do: if(state == :live, do: {kind, name, pid}, else: {kind, name, pid, :unknown})

    moves = for [name, phase] <- rows.moves, do: {:move, name, phase}
    running ++ Enum.map(jobs, &job/1) ++ moves ++ rows.starts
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
