defmodule CodingAgentFramework.Records.Table do
  @moduledoc """
  The records' tables and their SQL. `CodingAgentFramework.Records` is their one writer.

  - `records`: one row per record, never removed. `kind` (`feature`, `knowledge`, `proof`,
    `release`) and `number` are its key (`FEAT-12`), unique together; `project`, `title`,
    `body`; a feature's `status`, `blocked_from` and `priority` (a small integer, lower first);
    `meta`, a JSON object the app keeps for fields of its own (an imported record's state,
    date or files), read back as it was written; a feature's `type` (F-578: one of the
    instance's `types`, or nil, as every row made before it is); `created_by`, `created_at`, `updated_at` (ms)
    and `deleted_at` (ms, a tombstone; nil while live).
  - `records_facts`: the records' history, one row per write to a record: `record`, `fact`
    (`created`, `moved`, `event_not_moved`, `prioritized`, `typed`, `edited`, `linked`,
    `unlinked`, `placed`, `released`, `aliased`, `deleted`), `from_status`, `to_status`, `priority`, `mover` (on a
    status move only, one of `Records.Status.movers/0`), `by` (who asked), `reason` and `at`.
    Since F-883 also `project`, the record's at that write; on `linked` and `unlinked`, whose
    `record` is the one the link goes from, `other` (the record it goes to), `other_project`
    and `link_type`; on `placed` and `released` the member as `record` and its container as `other`; on
    `linked` and `placed` the member it was put `before`; and on `edited` the record's whole `old_title` and `old_body`. A row
    written before has its record's project, filled in at the first open, and none of the rest.
  - `record_links`: `from_id`, `to_id`, `type`, `by`, `at`, unique on the first three, and on a
    `contains` its member's `place` in the list (F-883, `CodingAgentFramework.Records.Order`)
    and `placed_by`: `operator` when the operator set that place, else nil.
  - `record_slots` (F-883): the `place` a `member` left in a `container`, unique on the two, kept
    while the operator's place of another member stands there.
  - `record_plans` (F-883): each plan applied, once, by its `key`: `by` whom, a `digest` of its
    steps, and what it answered: `refs` (JSON, each name to its key), its `first` and `last` fact
    (null when it wrote none) and `seen`.
  - `record_aliases`: `alias` (unique), `record`, `at`: an imported key of another form.
  - `record_sequences`: each kind's `next` number, which only grows.
  - `record_marks` (F-430b): each request as it was first read, by its `source`
    (`prompt:<host>:<intake id>` or `delivery:<uuid>`, `CodingAgentFramework.Records.Requests`),
    with its `agent`, `account` (a prompt's), `session_id`, `text` and `at`; and its mark: the `record` it is filed to,
    or `no_request` with the reason, `by` whom and when. Open while it has neither.
  - `record_places` (F-430b): how far the request reader has read `Intake`'s prompts and
    `Mailbox`'s rows (`intake`, `mailbox`), and the event reader `Delegates`' rows
    (`delegates`, F-431).
  - `record_events` (F-431): each event read, once, by its `source` (`start:<host>:<id>`,
    `CodingAgentFramework.Records.Events`), with what came of it (`outcome`: `pending`,
    `never`, `stale`, `gone`, `untied`, `no_feature`, `moved` or `not_moved`), the `record` it
    named and `at`.
    An event kept here is never applied again.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "records.db")
      iex> {:ok, db} = CodingAgentFramework.Records.Table.open(path)
      iex> CodingAgentFramework.Records.Table.next_number(db, "feature")
      1
  """

  alias CodingAgentFramework.Records.Order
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
  CREATE TABLE IF NOT EXISTS record_slots (
    container INTEGER NOT NULL, member INTEGER NOT NULL, place INTEGER NOT NULL,
    PRIMARY KEY (container, member));
  CREATE TABLE IF NOT EXISTS record_plans (
    key TEXT PRIMARY KEY, by TEXT NOT NULL, digest BLOB NOT NULL, refs TEXT NOT NULL,
    first INTEGER, last INTEGER, seen INTEGER NOT NULL, at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_aliases (
    alias TEXT PRIMARY KEY, record INTEGER NOT NULL, at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_sequences (kind TEXT PRIMARY KEY, next INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_marks (
    source TEXT PRIMARY KEY, agent TEXT NOT NULL, account TEXT, session_id TEXT, text TEXT,
    at INTEGER NOT NULL,
    record INTEGER, no_request TEXT, by TEXT, marked_at INTEGER);
  CREATE INDEX IF NOT EXISTS record_marks_open ON record_marks (agent, at)
    WHERE record IS NULL AND no_request IS NULL;
  CREATE TABLE IF NOT EXISTS record_places (source TEXT PRIMARY KEY, place INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS record_events (
    source TEXT PRIMARY KEY, outcome TEXT NOT NULL, record INTEGER, at INTEGER NOT NULL);
  CREATE INDEX IF NOT EXISTS record_events_pending ON record_events (source)
    WHERE outcome = 'pending';
  """

  @columns ~w(id kind number project title body status blocked_from priority meta type
              created_by created_at updated_at deleted_at)a

  # The columns a later version added: a file made before gains them at its open (F-578, F-883).
  @added [
    records: ["type TEXT"],
    records_facts: [
      "project TEXT",
      "other INTEGER",
      "other_project TEXT",
      "link_type TEXT",
      "old_title TEXT",
      "old_body TEXT",
      "before INTEGER"
    ],
    record_links: ["place INTEGER", "placed_by TEXT"]
  ]

  # A fact written before F-883 belongs to its record's project, which no act changes.
  @when_added "UPDATE records_facts SET project = (SELECT r.project FROM records r " <>
                "WHERE r.id = records_facts.record) WHERE project IS NULL"

  # The last two are what a page of `changes/4` reads.
  @indexes """
  CREATE INDEX IF NOT EXISTS records_facts_other ON records_facts (other)
    WHERE other IS NOT NULL;
  CREATE INDEX IF NOT EXISTS records_facts_project ON records_facts (project, id);
  CREATE INDEX IF NOT EXISTS records_facts_other_project ON records_facts (other_project, id)
    WHERE other IS NOT NULL;
  """

  # A fact as `changes/4` reads it: without the old body, which only the history gives.
  @change ~w(id record fact from_status to_status priority mover by reason at project other
             other_project link_type before old_title)a

  @type db :: Store.db()

  @doc """
  Opens (and creates) the file at `path` with the tables. Each `contains` link with no place gets
  one here: at the open that adds the column, or at the next when that one stopped half-way.
  """
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path) do
    opts = [added: @added, when_added: @when_added, then: @indexes, finish: &Order.seal/1]
    Store.open(path, @schema, opts)
  end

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

  @doc "The facts that name record `id`, as their record or as a link's other end, oldest first."
  @spec facts(db, integer) :: [map]
  def facts(db, id) do
    where = "record = ?1 OR other = ?1 ORDER BY id"
    Store.select(db, "records_facts", @change ++ [:old_body], where, [id])
  end

  @doc """
  At most `limit` facts past id `since`, oldest first: those of `project` (nil: of no project),
  on either end of a link, or every one for `:all`.
  """
  @spec changes(db, String.t() | nil | :all, non_neg_integer, pos_integer) :: [map]
  def changes(db, :all, since, limit),
    do: Store.select(db, "records_facts", @change, "id > ?1 ORDER BY id LIMIT ?2", [since, limit])

  # Each end by its own index and no further than `limit`, so a page costs its own size and not
  # the file's. The union gives a fact with both ends in the project once.
  def changes(db, project, since, limit) do
    page = fn cond ->
      "SELECT * FROM (SELECT id FROM records_facts WHERE #{cond} AND id > ?2 " <>
        "ORDER BY id LIMIT ?3)"
    end

    ends = [page.("project IS ?1"), page.("other IS NOT NULL AND other_project IS ?1")]
    where = "id IN (#{Enum.join(ends, " UNION ")}) ORDER BY id LIMIT ?3"
    Store.select(db, "records_facts", @change, where, [project, since, limit])
  end

  @doc "The newest fact's id, 0 when there is none."
  @spec newest_fact(db) :: non_neg_integer
  def newest_fact(db) do
    [[id]] = Store.query(db, "SELECT MAX(id) FROM records_facts", [])
    id || 0
  end

  @doc """
  The newest fact past id `since` that changed `part` of a record, or nil: its `:text`, `:status`,
  `:priority` or `:type`, the `:members` of a container and their order, or the one `{:link, type}`
  between two.
  """
  @spec newest_of(db, {atom | {:link, String.t()}, [integer]}, non_neg_integer) :: integer | nil
  def newest_of(db, {part, ids}, since) do
    {conds, more} =
      case part do
        :text -> {["record = ?2 AND fact = 'edited'"], []}
        :status -> {["record = ?2 AND fact = 'moved'"], []}
        :priority -> {["record = ?2 AND priority IS NOT NULL"], []}
        :type -> {["record = ?2 AND fact = 'typed'"], []}
        :members -> {[linked("'contains'"), "other = ?2 AND fact IN ('placed', 'released')"], []}
        {:link, type} -> {[linked("?4") <> " AND other = ?3"], [type]}
      end

    newest = fn cond ->
      sql = "SELECT MAX(id) FROM records_facts WHERE id > ?1 AND #{cond}"
      [[id]] = Store.query(db, sql, [since | ids] ++ more)
      id
    end

    conds |> Enum.map(newest) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
  end

  defp linked(type), do: "record = ?2 AND fact IN ('linked', 'unlinked') AND link_type = #{type}"

  @doc "The plan applied under `key`, or nil."
  @spec plan(db, String.t()) :: map | nil
  def plan(db, key) do
    columns = ~w(by digest refs first last seen)a
    List.first(Store.select(db, "record_plans", columns, "key = ?1", [key]))
  end

  @doc "Keeps a plan that was applied."
  @spec put_plan(db, [{atom, term}]) :: :ok
  def put_plan(db, fields) do
    fields = Keyword.update!(fields, :digest, &{:blob, &1})
    Store.insert(db, "record_plans", fields)
    :ok
  end

  @doc "Each of `ids`, as a map to its record's `{kind, number}`."
  @spec numbers(db, [integer]) :: %{integer => {String.t(), integer}}
  def numbers(db, ids) do
    marks = Enum.map_join(1..length(ids)//1, ",", &"?#{&1}")
    sql = "SELECT id, kind, number FROM records WHERE id IN (#{marks})"
    for [id, kind, number] <- Store.query(db, sql, ids), into: %{}, do: {id, {kind, number}}
  end

  @doc "Every link to or from `id`, as `{from_id, to_id, type}`, its own members in their order."
  @spec links_of(db, integer) :: [{integer, integer, String.t()}]
  def links_of(db, id) do
    for [f, t, ty] <-
          Store.query(
            db,
            "SELECT from_id, to_id, type FROM record_links WHERE from_id = ?1 OR to_id = ?1 " <>
              "ORDER BY type, CASE WHEN from_id = ?1 THEN place END, id",
            [id]
          ),
        do: {f, t, ty}
  end

  @doc "Every link of `type`, as a map of each source's id to the ids it links to."
  @spec links_by_type(db, String.t()) :: %{integer => [integer]}
  def links_by_type(db, type) do
    Store.query(db, "SELECT from_id, to_id FROM record_links WHERE type = ?1", [type])
    |> Enum.group_by(&hd/1, &List.last/1)
  end

  @doc "Whether links of `type` lead from `from` to `to`, however indirectly."
  @spec reaches?(db, integer, integer, String.t()) :: boolean
  def reaches?(db, from, to, type) do
    sql =
      "WITH RECURSIVE r(id) AS (VALUES (?1) UNION SELECT l.to_id FROM r JOIN record_links l " <>
        "ON l.from_id = r.id AND l.type = ?3) SELECT 1 FROM r WHERE id = ?2 LIMIT 1"

    Store.query(db, sql, [from, to, type]) != []
  end

  @doc "Whether the link is there."
  @spec linked?(db, integer, integer, String.t()) :: boolean
  def linked?(db, from, to, type) do
    where = "from_id = ?1 AND to_id = ?2 AND type = ?3"
    Store.query(db, "SELECT 1 FROM record_links WHERE #{where}", [from, to, type]) != []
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

  @doc """
  Adds an alias of record `id`: `:written`, `:already` when it has it, or `{:taken, id}` when
  another record has it.
  """
  @spec add_alias(db, String.t(), integer, integer) :: :written | :already | {:taken, integer}
  def add_alias(db, name, id, at) do
    case Store.query(db, "SELECT record FROM record_aliases WHERE alias = ?1", [name]) do
      [[^id]] ->
        :already

      [[other]] ->
        {:taken, other}

      [] ->
        Store.insert(db, "record_aliases", alias: name, record: id, at: at)
        :written
    end
  end

  @doc "Keeps each request read, once: a request read again is left as it is."
  @spec add_requests(db, [map]) :: :ok
  def add_requests(db, requests) do
    for r <- requests do
      fields = [source: r.source, agent: r.agent, account: r.account, session_id: r.session_id]
      fields = fields ++ [text: r.text, at: r.at]
      Store.insert(db, "record_marks", fields, "ON CONFLICT (source) DO NOTHING")
    end

    :ok
  end

  @doc "The open requests of `agent` (of every agent, for nil), oldest first."
  @spec open_requests(db, String.t() | nil) :: [map]
  def open_requests(db, agent) do
    cols = ~w(source agent account session_id text at)a
    open = "record IS NULL AND no_request IS NULL"

    if agent,
      do:
        Store.select(db, "record_marks", cols, "#{open} AND agent = ?1 ORDER BY at, source", [
          agent
        ]),
      else: Store.select(db, "record_marks", cols, "#{open} ORDER BY at, source", [])
  end

  @doc "Marks an open request with `fields` (`record` or `no_request`, `by`, `marked_at`)."
  @spec mark(db, String.t(), [{atom, term}]) :: :ok
  def mark(db, source, fields) do
    sets =
      fields |> Enum.with_index(2) |> Enum.map_join(", ", fn {{k, _}, i} -> "#{k} = ?#{i}" end)

    Store.query(db, "UPDATE record_marks SET #{sets} WHERE source = ?1", [
      source | Keyword.values(fields)
    ])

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

  @doc "What came of the event `source`, or nil when it was never read."
  @spec event(db, String.t()) :: String.t() | nil
  def event(db, source) do
    case Store.query(db, "SELECT outcome FROM record_events WHERE source = ?1", [source]) do
      [[outcome]] -> outcome
      [] -> nil
    end
  end

  @doc "Keeps what came of the event `source`, over a `pending` one."
  @spec put_event(db, String.t(), String.t(), integer | nil, integer) :: :ok
  def put_event(db, source, outcome, record, at) do
    Store.query(
      db,
      "INSERT INTO record_events (source, outcome, record, at) VALUES (?1, ?2, ?3, ?4) " <>
        "ON CONFLICT (source) DO UPDATE SET outcome = excluded.outcome, " <>
        "record = excluded.record, at = excluded.at",
      [source, outcome, record, at]
    )

    :ok
  end

  @doc "The events read that are still `pending` whose source begins with `prefix`, oldest first."
  @spec pending_events(db, String.t()) :: [String.t()]
  def pending_events(db, prefix) do
    for [source] <-
          Store.query(
            db,
            "SELECT source FROM record_events WHERE outcome = 'pending' " <>
              "AND substr(source, 1, length(?1)) = ?1 ORDER BY at, source",
            [prefix]
          ),
        do: source
  end
end
