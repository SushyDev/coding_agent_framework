defmodule CodingAgentFramework.Records.Table do
  @moduledoc """
  The records' tables and their SQL. `CodingAgentFramework.Records` is their one writer.

  - `records`: one row per record, never removed. `kind` (`feature`, `knowledge`, `proof`,
    `release`) and `number` are its key (`FEAT-12`), unique together; `project`, `title`,
    `body`; a feature's `status`, `blocked_from` and `priority` (a small integer, lower first);
    `meta`, a JSON object the app keeps for fields of its own (an imported record's state,
    date or files), read back as it was written; `created_by`, `created_at`, `updated_at` (ms)
    and `deleted_at` (ms, a tombstone; nil while live).
  - `records_facts`: the records' history, one row per create, status move, priority change
    and delete: `record`, `fact`, `from_status`, `to_status`, `priority`, `mover` (on a status
    move only, one of `Records.Status.movers/0`), `by` (who asked), `reason` and `at`.
  - `record_links`: `from_id`, `to_id`, `type`, `by`, `at`, unique on the first three.
  - `record_aliases`: `alias` (unique), `record`, `at`: an imported key of another form.
  - `record_sequences`: each kind's `next` number, which only grows.
  - `record_marks` (F-430b): a request's mark, by its `source` (`prompt:<host>:<intake id>` or
    `delivery:<uuid>`, `CodingAgentFramework.Records.Requests`): the `record` it is filed to, or
    `no_request` with the reason, `by` whom, and `held_at`, when its turn's `Stop` was held once.
  - `record_places` (F-430b): how far the request reader has read `Intake`'s prompts and
    `Mailbox`'s rows (`intake`, `mailbox`).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "records.db")
      iex> {:ok, db} = CodingAgentFramework.Records.Table.open(path)
      iex> CodingAgentFramework.Records.Table.next_number(db, "feature")
      1
  """

  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS records (
    id INTEGER PRIMARY KEY, kind TEXT NOT NULL, number INTEGER NOT NULL, project TEXT,
    title TEXT NOT NULL, body TEXT, status TEXT, blocked_from TEXT, priority INTEGER, meta TEXT,
    created_by TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
    deleted_at INTEGER, UNIQUE (kind, number));
  CREATE TABLE IF NOT EXISTS records_facts (
    id INTEGER PRIMARY KEY, record INTEGER NOT NULL, fact TEXT NOT NULL, from_status TEXT,
    to_status TEXT, priority INTEGER, mover TEXT, by TEXT NOT NULL, reason TEXT,
    at INTEGER NOT NULL);
  CREATE INDEX IF NOT EXISTS records_facts_record ON records_facts (record);
  CREATE TABLE IF NOT EXISTS record_links (
    id INTEGER PRIMARY KEY, from_id INTEGER NOT NULL, to_id INTEGER NOT NULL, type TEXT NOT NULL,
    by TEXT NOT NULL, at INTEGER NOT NULL, UNIQUE (from_id, to_id, type));
  CREATE INDEX IF NOT EXISTS record_links_to ON record_links (to_id);
  CREATE TABLE IF NOT EXISTS record_aliases (
    alias TEXT PRIMARY KEY, record INTEGER NOT NULL, at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_sequences (kind TEXT PRIMARY KEY, next INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_marks (
    source TEXT PRIMARY KEY, agent TEXT NOT NULL, record INTEGER, no_request TEXT, by TEXT,
    held_at INTEGER, marked_at INTEGER);
  CREATE TABLE IF NOT EXISTS record_places (source TEXT PRIMARY KEY, place INTEGER NOT NULL);
  """

  @columns ~w(id kind number project title body status blocked_from priority meta created_by
              created_at updated_at deleted_at)a

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path` with the tables."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema)

  @doc "The columns of a record's row."
  @spec columns() :: [atom]
  def columns, do: @columns

  @doc "The rows `where` selects, with `args`."
  @spec rows(db, String.t(), [term]) :: [map]
  def rows(db, where, args), do: Store.select(db, "records", @columns, where, args)

  @doc "The row of `id`, or nil."
  @spec row(db, integer) :: map | nil
  def row(db, id), do: List.first(rows(db, "id = ?1", [id]))

  @doc "The row of `kind` and `number`, or nil."
  @spec by_key(db, String.t(), integer) :: map | nil
  def by_key(db, kind, number),
    do: List.first(rows(db, "kind = ?1 AND number = ?2", [kind, number]))

  @doc "The record an alias names, or nil."
  @spec by_alias(db, String.t()) :: map | nil
  def by_alias(db, name) do
    case Store.query(db, "SELECT record FROM record_aliases WHERE alias = ?1", [name]) do
      [[id]] -> row(db, id)
      [] -> nil
    end
  end

  @doc """
  The next number of `kind`'s sequence, read in the writer's transaction: past every number
  written, tombstones included, so a key is never handed out twice.
  """
  @spec next_number(db, String.t()) :: pos_integer
  def next_number(db, kind) do
    [[seq]] = Store.query(db, "SELECT MAX(next) FROM record_sequences WHERE kind = ?1", [kind])
    [[max]] = Store.query(db, "SELECT MAX(number) FROM records WHERE kind = ?1", [kind])
    max(seq || 1, (max || 0) + 1)
  end

  @doc "Writes a record of the fields given and moves its kind's sequence past it; its id."
  @spec insert(db, [{atom, term}]) :: integer
  def insert(db, fields) do
    [[id]] = Store.insert(db, "records", fields, "RETURNING id")
    kind = fields[:kind]
    next = fields[:number] + 1

    Store.query(
      db,
      "INSERT INTO record_sequences (kind, next) VALUES (?1, ?2) " <>
        "ON CONFLICT (kind) DO UPDATE SET next = MAX(next, excluded.next)",
      [kind, next]
    )

    id
  end

  @doc "Runs `fun` in one immediate transaction: what it writes is saved together or not at all."
  @spec transaction(db, (-> result)) :: result when result: term
  def transaction(db, fun), do: Store.transaction(db, fun)

  @doc "Writes `fields` into record `id`'s row."
  @spec update(db, integer, [{atom, term}]) :: :ok
  def update(db, id, fields), do: Store.update(db, "records", id, fields)

  @doc "Appends a row to the records' history."
  @spec fact(db, [{atom, term}]) :: :ok
  def fact(db, fields) do
    Store.insert(db, "records_facts", fields)
    :ok
  end

  @doc "A record's history, oldest first."
  @spec facts(db, integer) :: [map]
  def facts(db, id) do
    cols = ~w(id fact from_status to_status priority mover by reason at)a
    Store.select(db, "records_facts", cols, "record = ?1 ORDER BY id", [id])
  end

  @doc "Every link to or from `id`, as `{from_id, to_id, type}`."
  @spec links_of(db, integer) :: [{integer, integer, String.t()}]
  def links_of(db, id) do
    for [f, t, ty] <-
          Store.query(
            db,
            "SELECT from_id, to_id, type FROM record_links WHERE from_id = ?1 OR to_id = ?1 " <>
              "ORDER BY type, id",
            [id]
          ),
        do: {f, t, ty}
  end

  @doc "Every `contains` link, as a map of each container's id to the ids it contains."
  @spec contains(db) :: %{integer => [integer]}
  def contains(db) do
    Store.query(db, "SELECT from_id, to_id FROM record_links WHERE type = 'contains'", [])
    |> Enum.group_by(&hd/1, &List.last/1)
  end

  @doc "Writes a link; `:already` when it is there."
  @spec link(db, integer, integer, String.t(), String.t(), integer) :: :written | :already
  def link(db, from, to, type, by, at) do
    rows =
      Store.insert(
        db,
        "record_links",
        [from_id: from, to_id: to, type: type, by: by, at: at],
        "ON CONFLICT DO NOTHING RETURNING id"
      )

    if rows == [], do: :already, else: :written
  end

  @doc "Removes a link; `:gone` when it was not there."
  @spec unlink(db, integer, integer, String.t()) :: :removed | :gone
  def unlink(db, from, to, type) do
    rows =
      Store.query(
        db,
        "DELETE FROM record_links WHERE from_id = ?1 AND to_id = ?2 AND type = ?3 RETURNING id",
        [from, to, type]
      )

    if rows == [], do: :gone, else: :removed
  end

  @doc "Adds an alias of record `id`: `:ok`, or `{:taken, id}` when another record has it."
  @spec add_alias(db, String.t(), integer, integer) :: :ok | {:taken, integer}
  def add_alias(db, name, id, at) do
    case Store.query(db, "SELECT record FROM record_aliases WHERE alias = ?1", [name]) do
      [[^id]] ->
        :ok

      [[other]] ->
        {:taken, other}

      [] ->
        Store.insert(db, "record_aliases", alias: name, record: id, at: at)
        :ok
    end
  end

  @doc "The marks of `sources`, each source to its row (`record`, `no_request`, `held_at`)."
  @spec marks(db, [String.t()]) :: %{String.t() => map}
  def marks(_db, []), do: %{}

  def marks(db, sources) do
    holes = Enum.map_join(1..length(sources), ",", &"?#{&1}")
    cols = ~w(source agent record no_request by held_at marked_at)a

    db
    |> Store.select("record_marks", cols, "source IN (#{holes})", sources)
    |> Map.new(&{&1.source, &1})
  end

  @doc "Writes a source's mark, or its hold: the fields given replace the row's."
  @spec put_mark(db, String.t(), String.t(), [{atom, term}]) :: :ok
  def put_mark(db, source, agent, fields) do
    sets = Enum.map_join(fields, ", ", fn {k, _} -> "#{k} = excluded.#{k}" end)

    Store.insert(
      db,
      "record_marks",
      [source: source, agent: agent] ++ fields,
      "ON CONFLICT (source) DO UPDATE SET #{sets}"
    )

    :ok
  end

  @doc "The place the request reader stored for `source` (`intake`, `mailbox`), or nil."
  @spec place(db, String.t()) :: integer | nil
  def place(db, source) do
    case Store.query(db, "SELECT place FROM record_places WHERE source = ?1", [source]) do
      [[place]] -> place
      [] -> nil
    end
  end

  @doc "Stores the request reader's place in `source`."
  @spec put_place(db, String.t(), integer) :: :ok
  def put_place(db, source, place) do
    Store.query(
      db,
      "INSERT INTO record_places (source, place) VALUES (?1, ?2) " <>
        "ON CONFLICT (source) DO UPDATE SET place = excluded.place",
      [source, place]
    )

    :ok
  end
end
