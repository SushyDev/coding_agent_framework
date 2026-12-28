defmodule CodingAgentFramework.Store do
  @moduledoc """
  The table code every writer shares, over SQLite: open a file with WAL and a bounded busy wait,
  create its schema, add the columns a later version added, run a statement, read rows as maps,
  write rows, and load a stored map with the fields a newer build added.

  A pure module: it starts no process and owns no table. Each part keeps its own table, its own
  schema and its own functions, and is the one writer of that table (`docs/design.md`, "The
  parts"). The SQL a part passes names its own table and columns; values are always bound.

  A statement's error is a bug or a broken file, so `query/3` and the functions on it raise,
  and the writer's supervisor restarts the writer, which reads its rows again from the file.
  Only `open/3` answers `{:refused, reason}`.

  **A busy file is waited for by the clock** (F-216). When another connection holds the file's
  write lock, a statement tries again, sleeping 1 ms and then twice as long each time up to
  5 ms, until `busy_bound/0` (2 s) has passed on the monotonic clock since its first try. Then
  it is busy: `write/4`, `read_only/4` and `snapshot/2` answer `{:refused, {:sqlite,
  :busy}}`, and `query/3`, `transaction/2` and the functions on them raise `Store.Busy`, as any
  statement's error raises. A busy answer never comes before the bound. After it, `Store` waits
  no more: the last sleep ends at the deadline and one try follows it. The sleeps are short
  because a longer sleep wakes later on a loaded host. What the answer takes past the bound is
  that try's own run and the scheduler's, which `Store` does not hold: about 100 ms on an idle
  host, under 500 ms at a normal load (F-224), and more on a host loaded past its cores (F-701).
  `open/3` and `write/4` run several statements under one deadline. SQLite's own busy wait is
  off, because exqlite's handler waits about four times its bound (F-215's new-2).

  **An open waits longer** (F-855). A part opens its store as it starts, and a start that fails
  ends the whole tree's start. So `open/3` waits `start_bound/0` (30 s) for a busy file, not
  `busy_bound/0`. Past it the refusal names the file and the time: `{:sqlite, {:busy, path,
  ms}}`. An open that took `busy_bound/0` or more logs one line with its file and its time.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> alias CodingAgentFramework.Store
      iex> {:ok, db} = Store.open(path, "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a TEXT);")
      iex> [[id]] = Store.insert(db, "t", [a: "x"], "RETURNING id")
      iex> Store.update(db, "t", id, a: "y")
      :ok
      iex> Store.rows_by_id(db, "t", [:id, :a], [id])
      [%{id: 1, a: "y"}]
  """

  require Logger

  alias CodingAgentFramework.Store.{Held, Reads}
  alias Exqlite.Sqlite3

  defmodule Busy do
    @moduledoc """
    Raised by a statement that found the file's write lock held by another connection for
    all of `CodingAgentFramework.Store.busy_bound/0`. `waited` is how long it waited, in ms by
    the monotonic clock.
    """
    defexception waited: 0

    @impl true
    def message(%{waited: ms}), do: "database is busy: its write lock was held for #{ms} ms"
  end

  # Every part's call timeout over a write is at least 5 s, and a call may run two writes, so
  # the bound and its slack fit twice under it (F-216).
  @busy_bound 2_000
  # Later parts need the same file, so a start that waits for it loses nothing (F-855).
  @start_bound 30_000
  # A sleep of 25 ms woke up to 70 ms late on a loaded macOS host, one of 5 ms up to 33 ms.
  @busy_poll 5
  # What each kind of statement answers when SQLite refuses it busy.
  @busy ["database is locked", "Database busy"]

  @type db :: Sqlite3.db()
  @type row :: %{atom => term}

  @doc """
  How long, in ms by the monotonic clock, a statement waits for a write lock another connection
  holds before it is busy. A busy answer comes after this, and past it only by its last try and
  the scheduler (the module doc says how much).

      iex> CodingAgentFramework.Store.busy_bound()
      2000
  """
  @spec busy_bound() :: pos_integer
  def busy_bound, do: @busy_bound

  @doc """
  How long, in ms by the monotonic clock, `open/3` waits for a busy file unless its `wait:` says
  otherwise (F-855).

      iex> CodingAgentFramework.Store.start_bound()
      30000
  """
  @spec start_bound() :: pos_integer
  def start_bound, do: @start_bound

  @doc """
  Opens (and creates) the file at `path` with WAL and a bounded busy wait, and runs `schema`.
  Answers `{:refused, {:sqlite, {:busy, path, ms}}}`, `ms` the time it waited, when another
  connection holds the file's write lock for all of `wait:`, over every statement it runs.

  Options:

    * `:added`: the columns a later version added, by table, such as
      `[jobs: ["worktree TEXT"]]`. A file made before a column gains it; a newer file already
      has it. A column may carry the statement that fills it, `{"worktree TEXT", "UPDATE …"}`
      (F-1011). It runs only on the open that adds that column, once every missing column is
      there, in the list's order. The columns an open adds and their statements are one immediate
      transaction (F-319): an error in any leaves the file as it was, and the next open adds them
      and runs them. An up-to-date file's open finds every column by a read and begins no
      transaction, so it takes no write lock there.
    * `:when_added`: a statement run on every open that adds any column of `:added`, also one the
      statement has nothing to do with, after the columns' own and in their transaction. So it
      runs again with each column a later version adds. Prefer a column's own statement.
    * `:then`: a statement run after the columns are added, such as an index on one of them.
    * `:finish`: a function of the connection, run last: what a writer brings to this build in
      the rows an earlier one wrote. A statement in it waits `busy_bound/0`, as everywhere; one
      that is busy runs the whole function again, until `wait:` has passed. So it must be safe
      to run twice, and a refusal may come up to `busy_bound/0` after `wait:`.
    * `:wait`: how long, in ms, to wait for a busy file: `start_bound/0` by default.
  """
  @spec open(String.t(), String.t(), keyword) :: {:ok, db} | {:refused, {:sqlite, term}}
  def open(path, schema, opts \\ []) do
    wait = Keyword.get(opts, :wait, @start_bound)
    began = now()

    case open(path, schema, opts, began + wait) do
      {:refused, {:sqlite, :busy}} ->
        {:refused, {:sqlite, {:busy, path, now() - began}}}

      answer ->
        waited(path, wait, began)
        answer
    end
  end

  # One line for a start a busy file held up. A wait bounded as a running part's is none.
  defp waited(path, wait, began) do
    took = now() - began

    if wait > @busy_bound and took >= @busy_bound do
      Logger.warning(
        "store: a start waited #{took} ms for #{path}: another connection held it, or the " <>
          "disk is slow (a start waits up to #{wait} ms for a busy file)"
      )
    end
  end

  defp open(path, schema, opts, deadline) do
    with {:ok, db} <- Sqlite3.open(path) do
      with :ok <- Sqlite3.set_busy_timeout(db, 0),
           :ok <- execute(db, "PRAGMA journal_mode = WAL;", deadline),
           :ok <- execute(db, schema, deadline),
           :ok <- add_columns(db, Keyword.get(opts, :added, []), opts[:when_added], deadline),
           :ok <- after_added(db, opts[:then], deadline),
           :ok <- finish(db, opts[:finish], deadline) do
        {:ok, db}
      else
        {:error, reason} ->
          Sqlite3.close(db)
          {:refused, {:sqlite, reason}}
      end
    else
      {:error, reason} -> {:refused, {:sqlite, reason}}
    end
  end

  @doc """
  Opens the existing file at `path` read-only and keeps it open (F-785), for a part that reads
  others' files often. It makes no file and no schema. SQLite's own busy wait is 0, but
  `query/3` on it still tries again up to the store's busy bound, then raises `Store.Busy`; the
  inbox's reader answers that `{:unknown, :store_busy}`. Answers
  `{:refused, {:sqlite, reason}}` for a file it cannot open.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "kept.db")
      iex> CodingAgentFramework.Store.open_read_only(path)
      {:refused, {:sqlite, :database_open_failed}}
  """
  @spec open_read_only(String.t()) :: {:ok, db} | {:refused, {:sqlite, term}}
  def open_read_only(path) do
    case Sqlite3.open(path, mode: :readonly) do
      {:ok, db} ->
        :ok = Sqlite3.set_busy_timeout(db, 0)
        {:ok, db}

      {:error, reason} ->
        {:refused, {:sqlite, reason}}
    end
  end

  @doc """
  Reads the existing file at `path` read-only (F-195): opens it so it can write nothing and
  makes no file, answers `{:ok, fun.(db)}`, or `{:ok, empty}` when the file has no table
  `table` yet, and closes it. A reader outside the tree uses it, so it never takes a writer's
  lock or adds a writer's schema. Answers `{:refused, {:sqlite, reason}}` for a file it cannot
  open, a missing one included.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "ro.db")
      iex> alias CodingAgentFramework.Store
      iex> Store.read_only(path, "t", [], &Store.query(&1, "SELECT a FROM t", []))
      {:refused, {:sqlite, :database_open_failed}}
      iex> {:ok, db} = Store.open(path, "CREATE TABLE IF NOT EXISTS t (a TEXT);")
      iex> Store.insert(db, "t", [a: "x"], "")
      iex> Store.read_only(path, "t", [], &Store.query(&1, "SELECT a FROM t", []))
      {:ok, [["x"]]}
      iex> Store.read_only(path, "u", [], &Store.query(&1, "SELECT a FROM u", []))
      {:ok, []}
  """
  @spec read_only(String.t(), String.t(), term, (db -> term)) ::
          {:ok, term} | {:refused, {:sqlite, term}}
  def read_only(path, table, empty, fun) do
    case Sqlite3.open(path, mode: :readonly) do
      {:ok, db} ->
        try do
          :ok = Sqlite3.set_busy_timeout(db, 0)

          tables =
            query(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1", [table])

          if tables == [], do: {:ok, empty}, else: {:ok, fun.(db)}
        rescue
          Busy -> {:refused, {:sqlite, :busy}}
        after
          Sqlite3.close(db)
        end

      {:error, reason} ->
        {:refused, {:sqlite, reason}}
    end
  end

  @doc """
  Opens (and creates) the file at `path` as `open/3` does, runs `fun.(db)` in one immediate
  transaction as `transaction/2` does, and closes the file (F-214): for a writer that is no
  process, which reads and writes once and keeps no connection. Answers `{:ok, fun.(db)}`, or
  `{:refused, {:sqlite, reason}}` for a file it cannot open. What `fun` writes is saved together
  or not at all, and a statement's error raises, as it does everywhere else in this module.
  `wait:` is how long, in ms, it waits for a busy file: `busy_bound/0` by default, and
  `start_bound/0` for a write a tree's start needs (F-855).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "write.db")
      iex> alias CodingAgentFramework.Store
      iex> schema = "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a TEXT);"
      iex> Store.write(path, schema, &Store.insert(&1, "t", [a: "x"], "RETURNING id"))
      {:ok, [[1]]}
      iex> Store.read_only(path, "t", [], &Store.query(&1, "SELECT a FROM t", []))
      {:ok, [["x"]]}
  """
  @spec write(String.t(), String.t(), (db -> result), wait: pos_integer) ::
          {:ok, result} | {:refused, {:sqlite, term}}
        when result: term
  def write(path, schema, fun, opts \\ []) do
    wait = Keyword.get(opts, :wait, @busy_bound)
    began = now()
    deadline = began + wait

    with {:ok, db} <- open(path, schema, [], deadline) do
      try do
        result = in_transaction(db, fn -> fun.(db) end, deadline, [])
        waited(path, wait, began)
        {:ok, result}
      rescue
        Busy -> {:refused, {:sqlite, :busy}}
      after
        Sqlite3.close(db)
      end
    end
  end

  @doc """
  Reads the existing file at `path` read-only, as `read_only/4` does, in one read transaction,
  so every table `fun` reads is of one instant (F-199). `fun.(db, tables)` gets the names of the
  file's tables, so it reads only the ones made. Answers `{:ok, fun.(db, tables)}`, or
  `{:refused, {:sqlite, reason}}` for a file it cannot open, a missing one included.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "snap.db")
      iex> alias CodingAgentFramework.Store
      iex> {:ok, db} = Store.open(path, "CREATE TABLE IF NOT EXISTS t (a TEXT);")
      iex> Store.insert(db, "t", [a: "x"], "")
      iex> Store.snapshot(path, fn db, tables ->
      ...>   {MapSet.to_list(tables), Store.query(db, "SELECT a FROM t", [])}
      ...> end)
      {:ok, {["t"], [["x"]]}}
  """
  @spec snapshot(String.t(), (db, MapSet.t(String.t()) -> term)) ::
          {:ok, term} | {:refused, {:sqlite, term}}
  def snapshot(path, fun) do
    case Sqlite3.open(path, mode: :readonly) do
      {:ok, db} ->
        try do
          :ok = Sqlite3.set_busy_timeout(db, 0)
          # A deferred transaction takes its snapshot at its first read, and ends with the close.
          :ok = Sqlite3.execute(db, "BEGIN")
          names = query(db, "SELECT name FROM sqlite_master WHERE type = 'table'", [])
          {:ok, fun.(db, MapSet.new(names, &hd/1))}
        rescue
          Busy -> {:refused, {:sqlite, :busy}}
        after
          Sqlite3.close(db)
        end

      {:error, reason} ->
        {:refused, {:sqlite, reason}}
    end
  end

  @doc """
  Takes the file at `path` as a lock, for as long as the caller keeps the answer (F-215): opens
  (and creates) it, empty, and begins an immediate transaction that is never committed, so the
  file's write lock stays with this connection. SQLite takes that lock from the operating
  system, which gives it back when the process that holds it dies, and keeps it apart between
  two connections in one process as between two processes. The take is one try with no busy
  wait: `{:ok, held}`, or `{:refused, :held}` when another connection holds it now, or
  `{:refused, {:sqlite, reason}}` for a file it cannot open or lock. It writes nothing to the
  file, which stays empty, and runs no statement that would.

  A connection that closes holds the lock too, for a moment (F-327): the close of a WAL file's
  last connection copies the log into the file under its exclusive lock, and a hold then is
  `{:refused, :held}`. A connection no process refers to is closed when it is collected, at a
  moment no one chooses, so a caller that holds a file it also opened keeps that connection
  referred to, or closes it first.

  `let_go/1` gives the lock back. A connection no process refers to is closed when it is
  collected, so the lock outlives its holder's process only until then: a holder keeps the
  answer in one process only, and lets go of it before it ends.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "hold.lock")
      iex> alias CodingAgentFramework.Store
      iex> {:ok, held} = Store.hold(path)
      iex> Store.hold(path)
      {:refused, :held}
      iex> Store.let_go(held)
      :ok
      iex> {:ok, again} = Store.hold(path)
      iex> Store.let_go(again)
      :ok
  """
  @spec hold(String.t()) :: {:ok, db} | {:refused, :held | {:sqlite, term}}
  def hold(path) do
    with {:ok, db} <- Sqlite3.open(path) do
      # No busy wait: a held file is refused now (SQLite's wait overshoots its bound, F-215).
      with :ok <- Sqlite3.set_busy_timeout(db, 0),
           :ok <- Sqlite3.execute(db, "BEGIN IMMEDIATE") do
        {:ok, db}
      else
        {:error, reason} ->
          Sqlite3.close(db)
          # SQLITE_BUSY's text: another connection holds the write lock.
          if reason == "database is locked",
            do: {:refused, :held},
            else: {:refused, {:sqlite, reason}}
      end
    else
      {:error, reason} -> {:refused, {:sqlite, reason}}
    end
  end

  @doc "Gives back a lock `hold/1` took, closing its connection. Answers `:ok`."
  @spec let_go(db) :: :ok
  def let_go(db) do
    Sqlite3.close(db)
    :ok
  end

  # The missing columns are found by a read first, so an up-to-date file takes no write lock.
  # Another opener may add one between that read and the lock, so a duplicate is skipped.
  defp add_columns(db, added, when_added, deadline) do
    case missing_columns(db, added, deadline) do
      {:ok, []} -> :ok
      {:ok, missing} -> add_in_transaction(db, missing, when_added, deadline)
      error -> error
    end
  end

  # Each missing column as `{sql that adds it, its own statement or nil}`.
  defp missing_columns(db, added, deadline) do
    Enum.reduce_while(added, {:ok, []}, fn {table, columns}, {:ok, acc} ->
      case column_names(db, table, deadline) do
        {:ok, names} ->
          missing =
            for entry <- columns,
                {column, fill} = if(is_tuple(entry), do: entry, else: {entry, nil}),
                column_name(column) not in names,
                do: {"ALTER TABLE #{table} ADD COLUMN #{column}", fill}

          {:cont, {:ok, acc ++ missing}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp column_names(db, table, deadline) do
    {:ok, stmt} = Sqlite3.prepare(db, "SELECT lower(name) FROM pragma_table_info(?1)")

    try do
      :ok = Sqlite3.bind(stmt, [to_string(table)])

      case until_free(fn -> Sqlite3.fetch_all(db, stmt) end, deadline) do
        {:ok, rows} -> {:ok, Enum.map(rows, &hd/1)}
        :busy -> {:error, :busy}
        error -> error
      end
    after
      Sqlite3.release(db, stmt)
    end
  end

  defp column_name(column),
    do: column |> String.split(" ", parts: 2) |> hd() |> String.trim(~s("`)) |> String.downcase()

  # Every added column, its statement and `when_added` are saved together or not at all (F-319).
  # `fills` are the statements of the columns this open added, the last one first.
  defp add_in_transaction(db, missing, when_added, deadline) do
    with :ok <- execute(db, "BEGIN IMMEDIATE", deadline) do
      added =
        Enum.reduce_while(missing, {:ok, []}, fn {sql, fill}, {:ok, fills} ->
          case execute(db, sql, deadline) do
            :ok -> {:cont, {:ok, [fill | fills]}}
            {:error, "duplicate column name" <> _} -> {:cont, {:ok, fills}}
            error -> {:halt, error}
          end
        end)

      result =
        case added do
          {:ok, []} -> :ok
          {:ok, fills} -> fill(db, Enum.reverse([when_added | fills]), deadline)
          error -> error
        end

      case result do
        :ok ->
          execute(db, "COMMIT", deadline)

        error ->
          Sqlite3.execute(db, "ROLLBACK")
          error
      end
    end
  end

  defp fill(db, statements, deadline) do
    Enum.reduce_while(statements, :ok, fn sql, :ok ->
      case after_added(db, sql, deadline) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp after_added(_db, sql, _deadline) when sql in [nil, false], do: :ok
  defp after_added(db, sql, deadline), do: execute(db, sql, deadline)

  # Each try's statements wait `busy_bound/0` on their own; a try begins only before `deadline`.
  defp finish(_db, nil, _deadline), do: :ok

  defp finish(db, fun, deadline) do
    fun.(db)
    :ok
  rescue
    Busy -> if now() < deadline, do: finish(db, fun, deadline), else: {:error, :busy}
  end

  defp deadline, do: now() + @busy_bound
  defp now, do: System.monotonic_time(:millisecond)
  defp micros, do: System.monotonic_time(:microsecond)

  # `{:error, :busy}` once the deadline has passed with the lock still held.
  defp execute(db, sql, deadline) do
    case until_free(fn -> Sqlite3.execute(db, sql) end, deadline) do
      :busy -> {:error, :busy}
      answer -> answer
    end
  end

  # Tries `try` again while SQLite answers it busy, until `deadline`: the one wait in this
  # module, bounded by the monotonic clock. The last sleep ends at the deadline.
  defp until_free(try, deadline, sleep \\ 1) do
    case try.() do
      {:error, reason} when reason in @busy ->
        case deadline - now() do
          left when left > 0 ->
            Process.sleep(min(sleep, left))
            until_free(try, deadline, min(2 * sleep, @busy_poll))

          _ ->
            :busy
        end

      answer ->
        answer
    end
  end

  defp busy!(:busy, deadline), do: raise(Busy, waited: now() - deadline + @busy_bound)
  defp busy!(answer, _deadline), do: answer

  @doc """
  Runs `sql` with `args` bound to `?1`, `?2`, … and answers its rows as lists. Raises
  `Store.Busy` when the file's write lock stays held for all of `busy_bound/0`.

  A write outside a transaction that held the lock `long:` ms or more logs it, as
  `transaction/3` says; `opts` are the same.

  A read is timed too (F-897). One that took `long:` ms or more (100 by default), or a statement
  whose reads took a large share of a minute, logs its SQL text and never a bound value: see
  `CodingAgentFramework.Store.Reads` for the line, `every:` and `share:`. `clock:` is the clock
  a read is timed by, a function that answers microseconds: the monotonic clock by default.
  """
  @spec query(db, String.t(), [term], keyword) :: [[term]]
  def query(db, sql, args, opts \\ []) do
    deadline = deadline()
    kind = Held.kind(db, sql)
    {:ok, stmt} = busy!(until_free(fn -> Sqlite3.prepare(db, sql) end, deadline), deadline)

    try do
      :ok = Sqlite3.bind(stmt, args)
      clock = if kind == :read, do: Keyword.get(opts, :clock, &micros/0), else: &now/0

      {:ok, rows, at} =
        busy!(until_free(fn -> fetch(db, stmt, kind, clock) end, deadline), deadline)

      case kind do
        :other -> :ok
        :read -> Reads.read(db, sql, length(rows), at, clock.(), opts)
        :counted -> Held.count(db, args)
        :timed -> Held.statement(db, args, at, now(), opts)
      end

      rows
    after
      Sqlite3.release(db, stmt)
    end
  end

  # The clock starts again at each try, so the wait for a lock is not in it.
  defp fetch(db, stmt, kind, clock) when kind in [:timed, :read] do
    at = clock.()
    with {:ok, rows} <- Sqlite3.fetch_all(db, stmt), do: {:ok, rows, at}
  end

  defp fetch(db, stmt, _kind, _clock) do
    with {:ok, rows} <- Sqlite3.fetch_all(db, stmt), do: {:ok, rows, nil}
  end

  @doc """
  Runs `fun` in one immediate transaction and answers what it answers: what it writes is saved
  together or not at all. When `fun` raises, throws or exits, the transaction is rolled back
  and the same error goes on to the caller, so the connection is never left inside an open
  transaction that the next write would join. Raises `Store.Busy` when another connection holds
  the write lock for all of `busy_bound/0`; then nothing has begun.

  A transaction that held the write lock `long:` ms or more (500 by default) logs one line,
  and so does a process whose writes held it a large share of a minute: see
  `CodingAgentFramework.Store.Held` for the line, `every:` and `share:`. The time waited for
  the lock does not count.
  The line names the function `fun` was written in, or the one `named_by:` was, for a helper
  that runs a writer's function in a transaction of its own, as `Store.Clock.write/6` does.

      iex> {:ok, db} = Exqlite.Sqlite3.open(":memory:")
      iex> Store.transaction(db, fn -> Store.query(db, "CREATE TABLE t (a)", []) end, long: 50)
      []
  """
  @spec transaction(db, (-> result), keyword) :: result when result: term
  def transaction(db, fun, opts \\ []), do: in_transaction(db, fun, deadline(), opts)

  defp in_transaction(db, fun, deadline, opts) do
    :ok = busy!(until_free(fn -> Sqlite3.execute(db, "BEGIN IMMEDIATE") end, deadline), deadline)
    begun(db, fun, opts)
  end

  # One try of the lock, with no wait: `:busy` while another connection holds it (F-917).
  defp try_transaction(db, fun) do
    case until_free(fn -> Sqlite3.execute(db, "BEGIN IMMEDIATE") end, now()) do
      :busy -> :busy
      :ok -> begun(db, fun, [])
    end
  end

  defp begun(db, fun, opts) do
    at = now()
    Held.begin(db)

    try do
      result = fun.()
      body = now()
      :ok = Sqlite3.execute(db, "COMMIT")
      Held.transaction(db, Keyword.get(opts, :named_by, fun), at, body, now(), opts)
      result
    catch
      kind, reason ->
        Held.abort(db)
        Sqlite3.execute(db, "ROLLBACK")
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  @doc """
  The rows of `table` where `where` holds, each a map of `columns`. `where` may end with an
  `ORDER BY`.
  """
  @spec select(db, String.t(), [atom], String.t(), [term]) :: [row]
  def select(db, table, columns, where, args) do
    db
    |> query("SELECT #{Enum.join(columns, ",")} FROM #{table} WHERE #{where}", args)
    |> Enum.map(&row(columns, &1))
  end

  @doc """
  The rows of `table` with these ids, oldest first; an id with no row is absent. `scope` narrows
  them by equal columns, such as `[host: "laptop"]`.
  """
  @spec rows_by_id(db, String.t(), [atom], [integer | String.t()], keyword) :: [row]
  def rows_by_id(db, table, columns, ids, scope \\ [])
  def rows_by_id(_db, _table, _columns, [], _scope), do: []

  def rows_by_id(db, table, columns, ids, scope) do
    equal = scope |> Enum.with_index(1) |> Enum.map(fn {{k, _}, i} -> "#{k} = ?#{i} AND " end)
    where = "#{equal}id IN (#{marks(length(ids), length(scope) + 1)}) ORDER BY id"
    select(db, table, columns, where, Keyword.values(scope) ++ ids)
  end

  # SQLite binds at most 32 766 values in one statement.
  @part 1_000

  @doc """
  Runs `read` once for each part of `values`, each value once, and joins what it answers. A part
  has at most 1 000, so a statement that binds one for each stays far under SQLite's limit of
  32 766. No values, no read.

      iex> CodingAgentFramework.Store.in_parts([3, 1, 3], &[Enum.sum(&1)])
      [4]
  """
  @spec in_parts([value], ([value] -> [answer])) :: [answer] when value: term, answer: term
  def in_parts(values, read),
    do: values |> Enum.uniq() |> Enum.chunk_every(@part) |> Enum.flat_map(read)

  @doc """
  Inserts a row of `fields` into `table`, with `tail` after its values (an `ON CONFLICT` clause,
  a `RETURNING`), and answers the rows it returns.
  """
  @spec insert(db, String.t(), [{atom, term}], String.t()) :: [[term]]
  def insert(db, table, fields, tail \\ "") do
    names = Enum.map_join(fields, ",", &elem(&1, 0))
    sql = "INSERT INTO #{table} (#{names}) VALUES (#{marks(length(fields))}) #{tail}"
    query(db, sql, Enum.map(fields, &elem(&1, 1)))
  end

  @doc "Writes a row of `fields` into `table` in place of any row with its key."
  @spec upsert(db, String.t(), [{atom, term}]) :: :ok
  def upsert(db, table, fields) do
    names = Enum.map_join(fields, ",", &elem(&1, 0))
    sql = "INSERT OR REPLACE INTO #{table} (#{names}) VALUES (#{marks(length(fields))})"
    query(db, sql, Enum.map(fields, &elem(&1, 1)))
    :ok
  end

  @doc """
  Sets `fields` on row `id` of `table`. Each value is stored by `text/1`'s one rule: an atom as
  its name, a tuple, list or map as JSON, never `inspect` text.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "update.db")
      iex> alias CodingAgentFramework.Store
      iex> {:ok, db} = Store.open(path, "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a TEXT);")
      iex> [[id]] = Store.insert(db, "t", [a: "x"], "RETURNING id")
      iex> Store.update(db, "t", id, a: {:refused, :no_waiter})
      iex> Store.rows_by_id(db, "t", [:a], [id])
      [%{a: ~s(["refused","no_waiter"])}]
  """
  @spec update(db, String.t(), term, [{atom, term}]) :: :ok
  def update(db, table, id, fields) do
    sets =
      fields |> Enum.with_index(2) |> Enum.map_join(",", fn {{k, _}, i} -> "#{k} = ?#{i}" end)

    query(db, "UPDATE #{table} SET #{sets} WHERE id = ?1", [id | Enum.map(fields, &dump/1)])
    :ok
  end

  # A blob is bound as it is.
  defp dump({_, {:blob, _} = v}), do: v
  defp dump({_, v}), do: text(v)

  @doc """
  A term as a column stores it, by one rule (F-117's new-2): text and integers as they are, nil
  as nil, an atom as its name, and anything else as canonical JSON, with a tuple as an array, an
  atom inside as its name (`true`, `false` and `nil` as JSON's), and a map's keys sorted, so
  equal terms give equal text. Never `inspect` text, except for a pid, a reference, a port or a
  function, which have no other: they name a process, not data; and a struct that is not a
  time (F-771), whose inspect hides what the struct hides. A time is its ISO text.

      iex> CodingAgentFramework.Store.text(%{at: ~D[2026-12-22]})
      ~s({"at":"2026-12-22"})
      iex> CodingAgentFramework.Store.text(:repeating)
      "repeating"
      iex> CodingAgentFramework.Store.text({:sample_too_old, 31_001})
      ~s(["sample_too_old",31001])
      iex> CodingAgentFramework.Store.text(%{b: [1, nil], a: true})
      ~s({"a":true,"b":[1,null]})
  """
  @spec text(term) :: String.t() | integer | nil
  def text(nil), do: nil
  def text(v) when is_binary(v) or is_integer(v), do: v
  def text(v) when is_atom(v), do: Atom.to_string(v)
  def text(v), do: json(v)

  defp json(v) when is_boolean(v) or is_nil(v) or is_number(v) or is_binary(v),
    do: JSON.encode!(v)

  defp json(v) when is_atom(v), do: JSON.encode!(Atom.to_string(v))
  defp json(v) when is_tuple(v), do: json(Tuple.to_list(v))
  defp json(v) when is_list(v), do: "[" <> Enum.map_join(v, ",", &json/1) <> "]"

  # A struct is no map to walk (F-771): a time is its ISO text, any other its inspect, which
  # hides what the struct hides (`Logins.Secret`), as `MCP.json/1` does.
  defp json(%time{} = v) when time in [DateTime, NaiveDateTime, Date, Time, Duration],
    do: JSON.encode!(time.to_iso8601(v))

  defp json(%_{} = v), do: JSON.encode!(inspect(v))

  defp json(%{} = v) do
    pairs = v |> Enum.map(fn {k, x} -> {key(k), json(x)} end) |> Enum.sort()
    "{" <> Enum.map_join(pairs, ",", fn {k, x} -> JSON.encode!(k) <> ":" <> x end) <> "}"
  end

  defp json(v), do: JSON.encode!(inspect(v))

  defp key(k) when is_binary(k), do: k
  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: json(k)

  @doc """
  A value an earlier build stored as `inspect` text, by `text/1`'s rule: the literal's text, or
  the value as it is when it is no literal or is already JSON. So it may run on a column more
  than once: what it answers, it answers again unchanged.

      iex> CodingAgentFramework.Store.from_inspect(":repeating")
      "repeating"
      iex> CodingAgentFramework.Store.from_inspect("{:sample_too_old, 31001}")
      ~s(["sample_too_old",31001])
      iex> CodingAgentFramework.Store.from_inspect(~s({"a":true}))
      ~s({"a":true})
      iex> CodingAgentFramework.Store.from_inspect("ok")
      "ok"
      iex> CodingAgentFramework.Store.from_inspect(<<?", 0x80, ?">>)
      <<?", 0x80, ?">>
  """
  @spec from_inspect(term) :: term
  def from_inspect(text) when is_binary(text) do
    with true <- String.starts_with?(text, [":", "{", "[", "%", "\""]),
         # Bytes that are no UTF-8 are no text an earlier build wrote by `inspect`, and the
         # parser raises on them (F-917).
         true <- String.valid?(text),
         {:error, _} <- JSON.decode(text),
         # An atom comes back as its name, which `text/1` stores the same way, and no atom is
         # made from what a file holds.
         {:ok, ast} <-
           Code.string_to_quoted(text, static_atoms_encoder: fn name, _ -> {:ok, name} end),
         {:ok, term} <- literal(ast) do
      text(term)
    else
      _ -> text
    end
  end

  def from_inspect(other), do: other

  defp literal(v) when is_atom(v) or is_number(v) or is_binary(v), do: {:ok, v}
  defp literal({a, b}), do: literal({:{}, [], [a, b]})

  defp literal({:{}, _, items}),
    do: with({:ok, l} <- literal(items), do: {:ok, List.to_tuple(l)})

  defp literal({:%{}, _, pairs}),
    do:
      with(
        {:ok, l} <- literal(Enum.map(pairs, &Tuple.to_list/1)),
        do: {:ok, Map.new(l, &List.to_tuple/1)}
      )

  defp literal(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn x, {:ok, acc} ->
      case literal(x) do
        {:ok, v} -> {:cont, {:ok, acc ++ [v]}}
        no -> {:halt, no}
      end
    end)
  end

  defp literal(_), do: :not_literal

  @doc """
  Converts what an earlier build stored as `inspect` text in `columns` of `table` to `text/1`'s
  rule (`from_inspect/1`), and answers how many values changed. A writer runs it when it opens
  its file; a second run changes nothing (F-117's new-2). Rows are found by `rowid`, so a table
  keyed by other columns (a reader's reads table) converts too.

  A file remembers that a table is converted (F-917, `model/tla/ConvertMark.tla`), so an open
  reads no row of it again. The mark is a row of the table `converted`. Two triggers on `table`,
  for insert and update, delete that row when a value that looks like `inspect` text is written:
  one that begins with `:`, `{`, `[`, `%` or `"` and is no JSON. An earlier build that writes
  such text so takes the mark away, and the next open converts again.

  1. **Check**, with no lock: the mark is there and the triggers' stored SQL is what this build
     makes for `columns`. Then it is done: it reads no row of `table` and takes no write lock.
  2. **First scan**, with no lock: whether any value needs converting. So an up-to-date file's
     open takes no write lock it must wait for (F-319).
  3. **Claim**, one short transaction: it checks again and stops if another open marked it
     meanwhile. Otherwise it makes the triggers and writes this open's own token in the row.
     When the first scan found a value to convert, the claim waits for the lock as any write
     does. When it found none, the claim is tried once: if another connection holds the lock,
     the open answers 0, leaves the table unmarked, logs a line that names the table and what
     its scan cost, and the next open scans again. Nothing tries the mark again sooner: at a
     table of 1,810 rows with texts of a few KB, a scan costs about 8 ms (F-917b).
  4. **Convert**, a second scan with no lock held: each value is rewritten only while it still
     holds the text that was read (`rewrite/6`), so a newer write is never undone.
  5. **Finish**: the token becomes the mark only if the row still holds this open's token. A
     stale write since the claim deleted it, so the next open converts again.

  An open that ends between the claim and the finish leaves its token, which no open takes as
  the mark: the next one claims again.
  """
  @spec convert(db, String.t(), [atom]) :: non_neg_integer
  def convert(db, table, columns) do
    if marked?(db, table, triggers(table, columns)) do
      0
    else
      began = System.monotonic_time(:microsecond)
      found = Enum.any?(columns, &(stale(db, table, &1) != []))
      scan_ms = div(System.monotonic_time(:microsecond) - began, 1000)

      if found,
        do: claimed(db, table, columns, claim(db, table, columns)),
        else: try_claim(db, table, columns, scan_ms)
    end
  end

  # No mark is tried again later (F-917b): at today's sizes the next open's scan costs a few ms,
  # which the line states, so a mark lost at a busy start costs no more than that.
  defp try_claim(db, table, columns, scan_ms) do
    case claim(db, table, columns, try: true) do
      :busy ->
        Logger.warning(
          "store: table #{table} stays unmarked as converted: another connection held " <>
            "the write lock, so the next open scans it again, which cost #{scan_ms} ms now"
        )

        0

      answer ->
        claimed(db, table, columns, answer)
    end
  end

  defp claimed(_db, _table, _columns, :marked), do: 0

  defp claimed(db, table, columns, {:claimed, token}) do
    changed = Enum.sum_by(columns, &convert_column(db, table, &1))
    sql = "UPDATE converted SET state = 'mark' WHERE tbl = ?1 AND state = ?2"
    query(db, sql, [table, token])
    changed
  end

  @doc """
  The claim of `convert/3`'s second step, in one transaction: `:marked` when the table is marked
  with this build's triggers already, or else `{:claimed, token}` once the triggers are made and
  the mark's row holds this open's `token`. With `try: true` it tries the write lock once, with
  no wait, and answers `:busy` while another connection holds it.
  """
  @spec claim(db, String.t(), [atom], try: boolean) ::
          :marked | {:claimed, String.t()} | :busy
  def claim(db, table, columns, opts \\ []) do
    triggers = triggers(table, columns)
    run = if opts[:try], do: &try_transaction(db, &1), else: &transaction(db, &1)

    run.(fn ->
      query(db, "CREATE TABLE IF NOT EXISTS converted (tbl TEXT PRIMARY KEY, state TEXT)", [])

      if marked?(db, table, triggers) do
        :marked
      else
        for {name, sql} <- triggers do
          query(db, "DROP TRIGGER IF EXISTS #{name}", [])
          query(db, sql, [])
        end

        token = "open " <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

        query(db, "INSERT OR REPLACE INTO converted (tbl, state) VALUES (?1, ?2)", [
          table,
          token
        ])

        {:claimed, token}
      end
    end)
  end

  @doc """
  Writes `new` in `column` of the row `id` of `table` only while it still holds `old`, the text
  `convert/3` read with no lock, and answers 1 when it did, 0 when a newer write came between.
  """
  @spec rewrite(db, String.t(), atom, integer, String.t(), String.t()) :: 0 | 1
  def rewrite(db, table, column, id, old, new) do
    sql = "UPDATE #{table} SET #{column} = ?3 WHERE rowid = ?1 AND #{column} = ?2 RETURNING 1"
    length(query(db, sql, [id, old, new]))
  end

  defp convert_column(db, table, column) do
    for {id, old, new} <- stale(db, table, column),
        reduce: 0,
        do: (n -> n + rewrite(db, table, column, id, old, new))
  end

  # Each row whose value in `column` `from_inspect/1` changes, with its old and new value.
  defp stale(db, table, column) do
    sql =
      "SELECT rowid, #{column} FROM #{table} WHERE substr(#{column}, 1, 1) IN " <>
        ~s{(':', '{', '[', '%', '"')}

    for [id, old] <- query(db, sql, []), (new = from_inspect(old)) != old, do: {id, old, new}
  end

  # The mark is there, and each trigger's stored SQL is the text this build makes.
  defp marked?(db, table, triggers) do
    names = Enum.map(triggers, &elem(&1, 0))

    stored =
      query(
        db,
        "SELECT type, name, sql FROM sqlite_master WHERE (type = 'trigger' AND name IN " <>
          "(#{marks(length(names))})) OR (type = 'table' AND name = 'converted')",
        names
      )

    has_table = Enum.any?(stored, &match?(["table", _, _], &1))
    found = for ["trigger", name, sql] <- stored, into: %{}, do: {name, sql}

    has_table and found == Map.new(triggers) and
      query(db, "SELECT state FROM converted WHERE tbl = ?1", [table]) == [["mark"]]
  end

  @doc """
  The triggers `convert/3` makes on `table` for `columns`, as `{name, sql}`: the SQL is the text
  SQLite stores, which an open compares.

      iex> [{insert, _}, {update, sql}] = CodingAgentFramework.Store.triggers("t", [:a])
      iex> {insert, update}
      {"converted_t_insert", "converted_t_update"}
      iex> sql =~ "AFTER UPDATE OF a ON t"
      true
  """
  @spec triggers(String.t(), [atom]) :: [{String.t(), String.t()}]
  def triggers(table, columns) do
    looks_inspect =
      Enum.map_join(columns, " OR ", fn c ->
        "(substr(NEW.#{c}, 1, 1) IN (':', '{', '[', '%', '\"') AND NOT json_valid(NEW.#{c}))"
      end)

    body = "WHEN #{looks_inspect} BEGIN DELETE FROM converted WHERE tbl = '#{table}'; END"
    on = Enum.join(columns, ", ")

    [
      {"converted_#{table}_insert",
       "CREATE TRIGGER converted_#{table}_insert AFTER INSERT ON #{table} #{body}"},
      {"converted_#{table}_update",
       "CREATE TRIGGER converted_#{table}_update AFTER UPDATE OF #{on} ON #{table} #{body}"}
    ]
  end

  @doc """
  `count` placeholders, numbered from `from`.

      iex> CodingAgentFramework.Store.marks(3, 2)
      "?2,?3,?4"
  """
  @spec marks(non_neg_integer, pos_integer) :: String.t()
  def marks(count, from \\ 1), do: Enum.map_join(from..(from + count - 1)//1, ",", &"?#{&1}")

  @doc """
  A row's values as a map of `columns`.

      iex> CodingAgentFramework.Store.row([:id, :a], [1, "x"])
      %{id: 1, a: "x"}
  """
  @spec row([atom], [term]) :: row
  def row(columns, values), do: columns |> Enum.zip(values) |> Map.new()

  @doc """
  Loads a map stored as a term by this build or another, total: a field this build added takes
  its value in `fresh`, and a field it does not know is dropped and named. Bytes that are not a
  map load as `fresh`. Answers the map and its problems, `[]` when none.

  The bytes are read without `:safe`, which would refuse a whole row for one name that only a
  later build has (F-978). So give it only bytes that the framework itself stored: the names in
  them are the few that its builds use.

      iex> bytes = :erlang.term_to_binary(%{a: 1, old: 2})
      iex> CodingAgentFramework.Store.load(bytes, %{a: 0, b: 0})
      {%{a: 1, b: 0}, [{:unknown_fields, [:old]}]}
  """
  @spec load(term, map) :: {map, list}
  def load(bytes, fresh) when is_binary(bytes) do
    case :erlang.binary_to_term(bytes) do
      %{} = stored ->
        unknown = Map.keys(stored) -- Map.keys(fresh)
        problems = if unknown == [], do: [], else: [{:unknown_fields, Enum.sort(unknown)}]
        {Map.merge(fresh, Map.take(stored, Map.keys(fresh))), problems}

      _ ->
        {fresh, [:not_a_map]}
    end
  rescue
    ArgumentError -> {fresh, [:unreadable]}
  end

  def load(_, fresh), do: {fresh, [:unreadable]}
end
