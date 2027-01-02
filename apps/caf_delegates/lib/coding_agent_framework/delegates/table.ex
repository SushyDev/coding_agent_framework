defmodule CodingAgentFramework.Delegates.Table do
  @moduledoc """
  `delegates`: one row per start of a delegate, keyed by its id, which `Delegates` alone writes.
  It keeps only the protocol's own facts (`docs/design.md`, "What `Delegates` holds"); the
  agent's parent, project, account, session, launch options and whether it has ended are its
  agent row in `Sessions`, read through `Sessions.Agents`.

  `status` is `waiting` while a start refused at a usage limit waits for the soonest reset
  (F-196): `until` is that reset (wall-clock ms, kept after as the reset it waited for), and one that
  waits since the accounts are kept for the main sessions has `{:kept_for_mains, retry_at}` as its
  `reason` and `retry_at`, perhaps nil, as `until` (F-1074),
  `deadline` the time its owner picks its account again (the reset plus the margin), `start`
  the start's request (its parent, project, options, metadata, brief and kind, as a term), and
  `waited` the person who answered its prompt `wait` for this reset, nil while it is open.
  A `starting` row keeps `start` too while its lease is queued (F-646), with the account it
  asked on: the request is cleared just before `Sessions` is called, so a starting row that
  still keeps one never had its call made, and a restart asks its lease again.
  Then, or at once, `starting`, `resuming` (after a kill) and `going_on` (with the word to go on
  after a usage limit, F-187, not counted in `resumes`) while a call of `Sessions` is under way (`called_at`,
  in wall-clock ms, tells that call's agent row from an earlier one; `deadline` is the
  wall-clock time it is settled by, and once a stop is asked, the time after which `Sessions`
  takes no such stop, F-1098), then `running`, then `finished` (a reply is its report) or
  `failed` (a notice is) once, or `refused` with its `reason` (`left` for a waiting start a
  person left, `stopped` for one its parent stopped, F-503b). `brief_uuid` and `resume_uuid`
  are the uuids of `Mailbox`'s rows of the brief and of the word to go on, chosen before they
  are stored. `report` is `none`, then `held` with its `text` until `Mailbox` takes it, then
  `taken`; how it is delivered is `Mailbox`'s row, the reply to `brief_uuid`. `model` is what
  its start and its resume launch with. `effort` is how hard that model thinks (`--effort`, one
  of `ClaudeCLI.efforts/0`), which a resume launches with again, or NULL when its start named
  none and no flag goes in (F-200). `tell` names the parent while it is owed the outcome of
  a start that answered queued at once (F-170), and is cleared once `Mailbox` has its notice.
  `taken_by` says how a finished row's report was taken, written with it (F-202): `result` (a
  headless turn's `result` named the brief), `transcript` (the transcript's last reply, read
  once the process was gone with no `result` or no turn's end: a recovery's path), or
  `turn_end` (an interactive delegate's turn read ended), or, for a notice in a reply's place,
  `open_work` (its work outlasted the bound) or `forced` (the operator's forced stop, which the
  parent gets only once the process is gone, F-1098). It is NULL for a failure's notice,
  which is the framework's, and for a row written before F-202.
  `seat` is a finished row's seat (F-301, `Delegate.tla`'s `seat`): NULL while it holds its
  lease, then `closing`, `free`, `asking`, and NULL again once a lease is granted for its next
  turn. `seats` counts its asks for a seat (each asks under a request id of its number), and
  `asked_for` is the id of the newest `Mailbox` row to it when it last asked. `keep` is 1 for
  an interactive delegate its start kept (F-437): it never ends by itself once finished.
  `start_id` is the framework's start id a start's call of `Sessions` was made under (F-593), or
  NULL when `Delegates` was given none. `place` is where a finished interactive delegate's later
  turns were read to, as `Transcripts.Fold.place_binary/1` stores it (F-834), or NULL before.

  **Migration** (F-129): a file an earlier build made also has `parent`, `project`, `account`,
  `brief`, `session_id`, `mark` and `options`, and the status `ended`. `old_tree/1` reads what
  `Sessions` must take of them (`Sessions.adopt_tree/3`), and `rebuild/1` then rebuilds the
  table with this build's columns, an `ended` row being `finished`, in one transaction.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.Delegates.Table.open(path)
      iex> CodingAgentFramework.Delegates.Table.rows(db, "laptop")
      []
  """

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Clock
  require Logger

  @columns ~w(id host name branch model brief_uuid resume_uuid status reason resumes report
              text called_at deadline created_at updated_at tell effort until waited start taken_by
              seat seats asked_for keep start_id place word_turn word_until report_until)a

  # What a feed of delegates sends (F-755), so a write that changes none of it stamps nothing.
  # Left out: `id`, the key; `updated_at`, the last write's time; `start`, the whole request as a
  # term, brief included, which no feed sends; `text`, a held report, a turn's text (rule 7);
  # `called_at`, which tells one call of `Sessions` from another and moves with `status`; `place`,
  # where a finished delegate's later turns were read to (F-834), which moves with no fact of it;
  # and the app's word that a turn's report may wait (F-1104), which no feed shows.
  @fed @columns --
         ~w(id updated_at start text called_at place word_turn word_until report_until)a

  @create """
  (id INTEGER PRIMARY KEY, host TEXT NOT NULL, name TEXT NOT NULL, branch TEXT NOT NULL,
    model TEXT NOT NULL, brief_uuid TEXT NOT NULL, resume_uuid TEXT, status TEXT NOT NULL,
    reason TEXT, resumes INTEGER NOT NULL, report TEXT NOT NULL, text TEXT,
    called_at INTEGER NOT NULL, deadline INTEGER NOT NULL, created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL, tell TEXT, effort TEXT, until INTEGER, waited TEXT, start BLOB,
    taken_by TEXT, seat TEXT, seats INTEGER, asked_for INTEGER, keep INTEGER, start_id TEXT,
    place BLOB, word_turn INTEGER, word_until INTEGER, report_until INTEGER,
    version INTEGER NOT NULL DEFAULT 0)
  """
  # F-860c: each name's rows by id, so `latest/2` reads the index, not the table. An index
  # changes no row: an earlier build that opens the file reads and writes as before, and SQLite
  # keeps the index on its writes too. `rebuild/1` makes it again on the table it makes.
  @index "CREATE INDEX IF NOT EXISTS delegates_name ON delegates (host, name, id)"
  # F-900: what a feed's wake asks, the host's rows past a version. Made after `@added`, since an
  # earlier build's table has no `version` before it.
  @version_index "CREATE INDEX IF NOT EXISTS delegates_version ON delegates (host, version)"
  @schema "CREATE TABLE IF NOT EXISTS delegates #{@create}; #{@index};" <> Clock.schema()
  # Added after a file's table may have been made (`tell`, F-170; `effort`, F-200; the wait at
  # a limit, F-196; `taken_by`, F-202; the seat, F-301; `keep`, F-437; `start_id`, F-593; the
  # feed clock's `version`, F-755, 0 on a row an earlier build wrote; `place`, F-834; the word that
  # a report may wait, F-1104).
  @added [
    delegates: [
      "tell TEXT",
      "effort TEXT",
      "until INTEGER",
      "waited TEXT",
      "start BLOB",
      "taken_by TEXT",
      "seat TEXT",
      "seats INTEGER",
      "asked_for INTEGER",
      "keep INTEGER",
      "start_id TEXT",
      "version INTEGER NOT NULL DEFAULT 0",
      "place BLOB",
      "word_turn INTEGER",
      "word_until INTEGER",
      "report_until INTEGER"
    ]
  ]

  # Every status, once, and the lists read from it, checked when the module compiles.
  @statuses ~w(waiting starting resuming going_on running finished failed refused)
  # A call of `Sessions` is under way, or was when a restart cut it.
  @calling ~w(starting resuming going_on)
  # Rows that may still move.
  @open ~w(starting resuming going_on running finished failed)
  # The report is the row's: a reply for `finished`, a notice for `failed`.
  @reported ~w(finished failed)

  for list <- [@calling, @open, @reported], status <- list do
    unless status in @statuses,
      do: raise(CompileError, description: "#{status} is not a status of delegates")
  end

  @request %{
    parent: nil,
    project: nil,
    options: nil,
    brief: nil,
    how: :headless,
    meta: nil,
    account: nil
  }

  # Each name's latest row on host `?1`, read on the index `delegates_name` alone (F-860c).
  @latest "id IN (SELECT max(id) FROM delegates WHERE host = ?1 GROUP BY name)"

  @type db :: Store.db()

  @doc "The columns a feed of delegates sends: a write that changes none of them stamps nothing."
  @spec fed() :: [atom]
  def fed, do: @fed

  @doc "The statuses of a call of `Sessions` under way."
  @spec calling() :: [String.t()]
  def calling, do: @calling

  @doc """
  The statuses of a start not settled yet, which a restart takes up: `waiting` for its lease,
  or a call of `Sessions` under way (`calling/0`). The home move refuses while one is (F-817).
  """
  @spec pending() :: [String.t()]
  def pending, do: ["waiting" | @calling]

  @doc "The statuses of a row that may still move."
  @spec open() :: [String.t()]
  def open, do: @open

  @doc "The statuses of a row whose report is its own."
  @spec reported() :: [String.t()]
  def reported, do: @reported

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source: a writer's table,
  read now; topic `delegates:<host>`, scope `{host, "delegates"}`, rows of kind `:delegates`.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      table: "delegates",
      reads: nil,
      columns: @columns,
      scope: [],
      filter: [:host],
      topic: "delegates",
      group: "delegates",
      kind: :delegates,
      name: nil
    }
  end

  @doc """
  Opens (and creates) the file at `path`, with the table. A `reason` an earlier build stored as
  `inspect` text is converted to `Store.text/1`'s rule.
  """
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path) do
    finish = fn db ->
      Store.convert(db, "delegates", [:reason])
      :ok = Clock.ensure(db)
    end

    Store.open(path, @schema, added: @added, then: @version_index, finish: finish)
  end

  @doc "Opens the file at `path` for a reader of its own (`Delegates.Work`): it converts nothing."
  @spec open_read(String.t()) :: {:ok, db} | {:refused, term}
  def open_read(path), do: Store.open(path, @schema, added: @added, then: @version_index)

  @doc """
  What an earlier build's table holds that `Sessions` keeps now: per name, from its latest row,
  `%{name, parent, project, ended}`. `[]` for a table of this build.
  """
  @spec old_tree(db) :: [map]
  def old_tree(db) do
    if old?(db) do
      db
      |> Store.query(
        "SELECT name, parent, project, status FROM delegates WHERE id IN " <>
          "(SELECT max(id) FROM delegates GROUP BY host, name)",
        []
      )
      |> Enum.map(fn [n, p, pr, s] -> %{name: n, parent: p, project: pr, ended: s == "ended"} end)
    else
      []
    end
  end

  @doc "Rebuilds an earlier build's table with this build's columns; one of this build stays."
  @spec rebuild(db) :: :ok
  def rebuild(db) do
    if old?(db) do
      kept = Enum.map_join(@columns, ",", &if(&1 == :status, do: status_sql(), else: &1))

      Store.transaction(db, fn ->
        Store.query(db, "CREATE TABLE delegates_f129 #{@create}", [])

        Store.query(
          db,
          "INSERT INTO delegates_f129 (#{Enum.join(@columns, ",")}) SELECT #{kept} FROM delegates",
          []
        )

        Store.query(db, "DROP TABLE delegates", [])
        Store.query(db, "ALTER TABLE delegates_f129 RENAME TO delegates", [])
        for index <- [@index, @version_index], do: Store.query(db, index, [])
      end)
    end

    :ok
  end

  defp status_sql, do: "CASE status WHEN 'ended' THEN 'finished' ELSE status END"

  defp old?(db),
    do:
      Store.query(db, "SELECT 1 FROM pragma_table_info('delegates') WHERE name = 'parent'", []) !=
        []

  @doc """
  Writes a start's row, as `starting`, and returns its id. `claim` runs first, in the same
  transaction: what it answers but `:ok` is the answer, and no row is written then.
  """
  @spec starting(db, map, (db -> :ok | refused)) :: integer | refused when refused: term
  def starting(db, start, claim \\ fn _db -> :ok end) do
    now = System.os_time(:millisecond)
    keys = ~w(host name branch model effort brief_uuid deadline keep start_id)a
    first = [status: "starting", resumes: 0, report: "none", called_at: now, created_at: now]
    fields = Enum.map(keys, &{&1, start[&1]}) ++ first ++ [updated_at: now]
    inserted(db, fields, claim)
  end

  @doc """
  Writes a start refused at a usage limit (F-196) as `waiting`, for the reset `until`, its owner
  picking again at `deadline`, its request `start` kept as a term, and its parent owed the
  outcome (`tell`). Returns its id. `claim` is as in `starting/3`.
  """
  @spec waiting(db, map, (db -> :ok | refused)) :: integer | refused when refused: term
  def waiting(db, start, claim \\ fn _db -> :ok end) do
    now = System.os_time(:millisecond)
    keys = ~w(host name branch model effort brief_uuid deadline until tell keep reason)a
    first = [status: "waiting", resumes: 0, report: "none", called_at: now, created_at: now]
    blob = {:start, {:blob, :erlang.term_to_binary(start.start)}}
    fields = Enum.map(keys, &{&1, start[&1]}) ++ first ++ [blob, updated_at: now]
    inserted(db, fields, claim)
  end

  @doc """
  The start's request a `waiting` or queued row keeps (`waiting/2`), read back as a term:
  `%{parent, project, options, brief, how, meta, account}`, each nil (`how` `:headless`) for a
  key the kept term lacks. A waiting row's has no account; a queued row's names it (F-646). A key the term holds that is not one of these is dropped with one warning naming the
  keys and the row's id, not refused: an older row may hold a key a newer build no longer keeps.

  Kept bytes that do not read as a map (a term that is not one, or none) answer `{:refused,
  :unreadable}`, not a request of nils, so the caller refuses the row for what it is (F-391)
  and logs it. This function logs nothing for them: a reader that only shows the row, as
  `Prompts` does, reads it on every pass.

      iex> bytes = :erlang.term_to_binary(%{project: "app", brief: "Do it."})
      iex> {:ok, request} = CodingAgentFramework.Delegates.Table.request(%{id: 3, start: bytes})
      iex> {request.project, request.brief, request.how}
      {"app", "Do it.", :headless}
      iex> bytes = :erlang.term_to_binary([:not, :a, :map])
      iex> CodingAgentFramework.Delegates.Table.request(%{id: 4, start: bytes})
      {:refused, :unreadable}
  """
  @spec request(map) :: {:ok, map} | {:refused, :unreadable}
  def request(row) do
    {request, problems} = Store.load(row[:start], @request)

    if Enum.any?(problems, &(&1 in [:unreadable, :not_a_map])) do
      {:refused, :unreadable}
    else
      for {:unknown_fields, keys} <- problems do
        Logger.warning("delegates: start #{row[:id]}'s kept request drops keys #{inspect(keys)}")
      end

      {:ok, request}
    end
  end

  @doc "Sets `fields` on row `id`."
  @spec update(db, integer, keyword) :: :ok
  def update(db, id, fields) do
    fields = Keyword.put(fields, :updated_at, System.os_time(:millisecond))

    Clock.write(db, "delegates", [id: id], @fed, fn ->
      Store.update(db, "delegates", id, fields)
    end)
  end

  # A new row is always a change: it is stamped in its insert's own transaction.
  # `claim` runs first, in the same transaction. What it answers but `:ok` is the answer, with no row.
  defp inserted(db, fields, claim) do
    Store.transaction(db, fn ->
      with :ok <- claim.(db) do
        [[id]] = Store.insert(db, "delegates", fields, "RETURNING id")
        Clock.stamp(db, "delegates", id: id)
        id
      end
    end)
  end

  @doc "The host's rows whose status is one of `statuses`."
  @spec with_status(db, String.t(), [String.t()]) :: [map]
  def with_status(db, host, statuses),
    do:
      select(db, "host = ?1 AND status IN (#{Store.marks(length(statuses), 2)})", [
        host | statuses
      ])

  @doc """
  Each name's latest row on the host, oldest first: the delegate each name is now. The inner
  read is on the index `delegates_name` alone (F-860c).
  """
  @spec latest(db, String.t()) :: [map]
  def latest(db, host),
    do: select(db, @latest, [host])

  @doc """
  The rows of `latest/2` that may still move (F-877): one open or refused whose name is in
  `live` (the agents that have not ended), one with a call of `Sessions` under way or running,
  and one whose report is still owed. An ended agent's settled row is not read, so a host's
  history costs a settle the names' index and no row.
  """
  @spec moving(db, String.t(), [String.t()]) :: [map]
  def moving(db, host, live) do
    statuses = ["running" | @calling]
    {from, reported} = {2 + length(live), 2 + length(live) + length(statuses)}

    select(
      db,
      @latest <>
        " AND status != 'waiting' AND (name IN (#{Store.marks(length(live), 2)}) OR " <>
        "status IN (#{Store.marks(length(statuses), from)}) OR " <>
        "(status IN (#{Store.marks(length(@reported), reported)}) AND " <>
        "report NOT IN ('taken', 'unreported')))",
      [host | live] ++ statuses ++ @reported
    )
  end

  @doc "The latest row of each of `names` on the host, oldest first; a name with none is left out."
  @spec latest_among(db, String.t(), [String.t()]) :: [map]
  def latest_among(_db, _host, []), do: []

  def latest_among(db, host, names) do
    among = "name IN (#{Store.marks(length(names), 2)})"

    select(
      db,
      "id IN (SELECT max(id) FROM delegates WHERE host = ?1 AND #{among} GROUP BY name)",
      [host | names]
    )
  end

  @doc "The rows of `latest/2` that are finished with their seat free."
  @spec free_seats(db, String.t()) :: [map]
  def free_seats(db, host),
    do: select(db, @latest <> " AND status = 'finished' AND seat = 'free'", [host])

  @doc "The latest row of `name` on the host, or nil."
  @spec latest_of(db, String.t(), String.t()) :: map | nil
  def latest_of(db, host, name),
    do: db |> select("host = ?1 AND name = ?2", [host, name]) |> List.last()

  @doc "The host's rows whose parent is owed a queued start's outcome (`tell` names it)."
  @spec owed(db, String.t()) :: [map]
  def owed(db, host), do: select(db, "host = ?1 AND tell IS NOT NULL", [host])

  @doc "Row `id`, or nil."
  @spec get(db, integer) :: map | nil
  def get(db, id), do: List.first(select(db, "id = ?1", [id]))

  @doc "What `Work` answers by, of each row with one of `ids`: its id, name, status and seat."
  @spec standings(db, [integer]) :: [map]
  def standings(db, ids),
    do: Store.rows_by_id(db, "delegates", [:id, :name, :status, :seat], ids)

  @doc "Each of `names` that has a row on the host, with its latest row's id, by `delegates_name`."
  @spec latest_ids(db, String.t(), [String.t()]) :: [{String.t(), integer}]
  def latest_ids(db, host, names) do
    sql =
      "SELECT name, max(id) FROM delegates WHERE host = ?1 AND " <>
        "name IN (#{Store.marks(length(names), 2)}) GROUP BY name"

    for [name, id] <- Store.query(db, sql, [host | names]), do: {name, id}
  end

  @doc "The host's rows, every status, oldest first."
  @spec rows(db, String.t()) :: [map]
  def rows(db, host), do: select(db, "host = ?1", [host])

  @doc """
  The host's rows in the file at `path`, read once through a read-only connection that is
  closed after (F-195), for a reader outside the tree; `{:ok, []}` before `Delegates` made its
  table.
  """
  @spec read_only(String.t(), String.t()) :: {:ok, [map]} | {:refused, term}
  def read_only(path, host), do: Store.read_only(path, "delegates", [], &rows(&1, host))

  defp select(db, where, args),
    do: Store.select(db, "delegates", @columns, where <> " ORDER BY id", args)
end
