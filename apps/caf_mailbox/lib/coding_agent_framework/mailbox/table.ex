defmodule CodingAgentFramework.Mailbox.Table do
  @moduledoc """
  `messages`: one row per delivery, keyed by its id, which `Mailbox` alone writes; anyone may
  open the file and read (`model/tla/Delivery.tla`: `row`).

  `kind` is `msg` (a message, or the app's word), `brief`, `resume` (a resumed delegate's word to
  go on with its brief), `reply`, `notice`, `prompt` (an agent's wait on a person, told to its
  parent), `notify` (the framework's word to a main session to push an ask to the operator's
  phone, F-483), `ask` (an agent's questions to the operator, as JSON, kept for the app),
  `answer` (the operator's answer to an ask, `reply_to` its uuid, and the answers themselves,
  labels and text, as JSON in `answer`, F-138's new-3, and who answered in `answered_by`,
  F-468) or `withdrawn`
  (the ask withdrawn in its answer's place, with the reason in its text, F-172). `status` is
  `queued` (due), `sending` (marked
  before it goes, with its transport `via`, `stream`, `waiter` or `call`, the `session_id` and
  the process `at` it is for), then `delivered` or `ended`, or `unknown` (still `sending` when
  the operator forced its addressee's end, F-170: never resent, never counted delivered), or
  `undelivered` (never typed or read: no waiter came within the wait bound, F-240, or a quiet
  notice of progress its report replaced, attempt `["replaced", <brief uuid>]`, F-644), or
  `withdrawn` (its sender took it back while it was `queued`, F-1099; never sent, and final), or
  `queued` again if it did not go
  in, under the `uuid` it was stored with; `again` says it was made due again, so it goes first.
  `wake` is 0 for a quiet row (F-488): it never goes by itself, and rides the next waking row
  to its addressee, `sending` with `via` `ride` and `at` that row's id while it is in flight.
  It is 2 for news (F-1033), which rides the same way until `news_due/2` makes it 1, a waking row.
  A row to the operator (a reply, a notice or an ask) is `kept` from its store: it is no
  session's, and no settle reads it (F-138's new-1, `Delivery.tla`'s `StoreRow`).
  A `waiter` row keeps `sent_at`, the wall-clock ms its text was handed on (the take bound runs
  from it), and `from_byte`, how much of the session's transcript was read before its mark.
  `attempt` is why the last delivery did not go in. `delivered_at` is the wall-clock ms it was
  delivered, written once with `delivered` (F-202); a row delivered before F-202 has none.
  `woke_at` is the wall-clock ms its wake line was marked, before its keys went (F-240): a row
  has one wake line at most, across restarts. A reply or a notice names the uuid of the
  row it answers in `reply_to` (the report is the reply to the brief's uuid), with a result's
  `subtype` and `is_error`. A message keeps the `ref` its sender gave (a unit or record key)
  and `quiet`, 1 when its sender marked it quiet (F-449), and its `mode`, `now` or `next_turn`
  (F-458): a `now` row may go into a running turn by its next tool call's hook, and is then
  `delivered` with `via` `tool_context`. `reply_to` and `uuid` are unique, so
  one row has one answer, and a
  row stored twice under one uuid is stored once.

  A delegate's report or reply names the `head` its worktree had as it was stored (F-642). It
  is `carried` from its store when a row of the delegate's to the same agent already holds its
  text, and `superseded` once a later one naming another head is stored before it went. Both
  are never delivered, and `replaced_by` names the row that holds the word in their place. When a
  carrier ends without being delivered, the newest of its rows is `queued` again and keeps the
  carrier's id in `replaced_by` (F-965, `free/2`, `retake/2`).

  A row to an agent on another host (F-929, `Transport.Host`) is `sending` with `via` `host`, and so
  is each row that goes in its text, `at` that row's id. It keeps the mark it had last: `host`, the
  agent's `fence` there and the `run` of the agent then, and `hand`, the number of the mark, 0 with
  none. Its `sent_at` is no time: `Transport.Host.held/0` says what it is for. Once delivered, it
  has `owed` 1 while its sender waits for an answer (F-931).
  A reply that was read from such an agent's turn names the turn in `host_turn`, its id in `host_turns`: the
  same turn goes to one agent once (`of_host_turn/3`).

  `messages_cursor` has, by name, the last id that `Mailbox` read of a table another part writes:
  `host_turns`, the turns told by other hosts. A turn it passed was looked at, not told to anyone:
  one that answers no message here is left for its own reader.

  `messages_version` holds the table's version in one row; a file an earlier build made has
  none. `open/1` brings the file to this build's version before it reads or writes a row
  (`rename_reset/1`). Version 1 is a one-time reset of the values an earlier build stored under
  the old names: `mode` `steer` becomes `now`, `via` `steer` becomes `tool_context`, and
  `attempt` `steer_bound` becomes `tool_context_bound`. It rewrites the stored values once and
  never runs again. No read maps an old value, by the design's rule of breaking changes over
  compatibility (`docs/research/taxonomy.md`, 7.2).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.Mailbox.Table.open(path)
      iex> CodingAgentFramework.Mailbox.Table.get(db, 1)
      nil
  """

  alias CodingAgentFramework.Mailbox.Quoted
  alias CodingAgentFramework.Store

  require Logger

  @columns ~w(id from_agent to_agent text uuid status session_id attempt reply_to subtype
              is_error kind via at again sent_at from_byte answer created_at updated_at
              delivered_at woke_at ref quiet answered_by mode wake head replaced_by host fence run
              hand owed word_due host_turn news_until news_of)a

  @schema """
  CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY, from_agent TEXT NOT NULL, to_agent TEXT NOT NULL,
    text TEXT NOT NULL, uuid TEXT NOT NULL, status TEXT NOT NULL, session_id TEXT,
    attempt TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS messages_version (version INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS messages_cursor (name TEXT PRIMARY KEY, id INTEGER NOT NULL);
  """

  # Decisions: F-547. The file's `PRAGMA user_version` is not used: every part's table shares
  # `caf.db`, and each part writes its own table only.
  @version 1
  # Version 1's reset, F-518's renames: each column, its old value and its new one.
  @renamed [
    mode: {"steer", "now"},
    via: {"steer", "tool_context"},
    attempt: {"steer_bound", "tool_context_bound"}
  ]

  # Added after a file's table may have been made (F-79, F-81, R7, F-142, F-202, F-240, F-449,
  # F-458, F-468, F-488, F-642, F-929, F-931, F-938, F-1104), so each is added if missing.
  @added [
    "reply_to TEXT",
    "subtype TEXT",
    "is_error INTEGER",
    "kind TEXT",
    "via TEXT",
    "at INTEGER",
    "again INTEGER NOT NULL DEFAULT 0",
    "sent_at INTEGER",
    "from_byte INTEGER",
    "answer TEXT",
    "delivered_at INTEGER",
    "woke_at INTEGER",
    "ref TEXT",
    "quiet INTEGER NOT NULL DEFAULT 0",
    "answered_by TEXT",
    "mode TEXT NOT NULL DEFAULT 'next_turn'",
    "wake INTEGER NOT NULL DEFAULT 1",
    "head TEXT",
    "replaced_by INTEGER",
    "host TEXT",
    "fence INTEGER",
    "run TEXT",
    "hand INTEGER NOT NULL DEFAULT 0",
    "owed INTEGER",
    "word_due INTEGER NOT NULL DEFAULT 0",
    "host_turn INTEGER",
    "news_until INTEGER",
    "news_of TEXT"
  ]
  # F-767: a settle pass reads the open rows about ten times, and the rides once per fold.
  # Without these, each such read scans every row the store keeps. F-900: nor does a read of the
  # asks, a delegate's brief, the rows not delivered or the rows from one agent to another.
  @indexes """
  CREATE UNIQUE INDEX IF NOT EXISTS messages_reply_to ON messages (reply_to);
  CREATE UNIQUE INDEX IF NOT EXISTS messages_uuid ON messages (uuid);
  CREATE INDEX IF NOT EXISTS messages_open ON messages (status)
    WHERE status IN ('queued', 'sending', 'unknown');
  CREATE INDEX IF NOT EXISTS messages_ride ON messages (at) WHERE via = 'ride';
  CREATE INDEX IF NOT EXISTS messages_host_ride ON messages (at) WHERE via = 'host';
  CREATE INDEX IF NOT EXISTS messages_owed ON messages (owed) WHERE owed = 1;
  CREATE INDEX IF NOT EXISTS messages_undelivered ON messages (status)
    WHERE status = 'undelivered';
  CREATE INDEX IF NOT EXISTS messages_replaced ON messages (replaced_by)
    WHERE replaced_by IS NOT NULL;
  CREATE INDEX IF NOT EXISTS messages_ask ON messages (kind) WHERE kind = 'ask';
  CREATE INDEX IF NOT EXISTS messages_brief ON messages (to_agent) WHERE kind = 'brief';
  CREATE INDEX IF NOT EXISTS messages_pair ON messages (from_agent, to_agent, created_at);
  CREATE INDEX IF NOT EXISTS messages_host_turn ON messages (host_turn) WHERE host_turn IS NOT NULL;
  CREATE INDEX IF NOT EXISTS messages_news ON messages (news_of, news_until)
    WHERE news_of IS NOT NULL;
  CREATE INDEX IF NOT EXISTS messages_word ON messages (to_agent) WHERE word_due = 1;
  CREATE INDEX IF NOT EXISTS messages_told ON messages (to_agent, id) WHERE from_agent = 'framework';
  """

  @type db :: Store.db()

  @doc """
  Opens (and creates) the file at `path`, with the table: the open of `Mailbox`, the writer. It
  first brings the file to this build's version (`rename_reset/1`) and logs each column's count
  when that changed a row. Then an `attempt` an earlier build stored as `inspect` text is
  converted to `Store.text/1`'s rule.
  """
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path) do
    finish = fn db ->
      with {:reset, counts} <- rename_reset(db),
           true <- Enum.any?(counts, fn {_column, count} -> count > 0 end) do
        by_column =
          Enum.map_join(@renamed, ", ", fn {column, _} -> "#{column} #{counts[column]}" end)

        Logger.notice("messages: reset rows of the old names, by column: #{by_column}")
      end

      Store.convert(db, "messages", [:attempt])
    end

    Store.open(path, @schema, added: [messages: @added], then: @indexes, finish: finish)
  end

  @doc """
  Brings the file to version 1, once. In one transaction it rewrites `mode` `steer` to `now`,
  `via` `steer` to `tool_context` and `attempt` `steer_bound` to `tool_context_bound`, and stores
  the version. Answers `{:reset, counts}`, the rows changed by column, or `:current` for a file
  at this version, which it reads but neither scans nor writes.

      iex> alias CodingAgentFramework.Mailbox.Table
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "reset.db")
      iex> {:ok, db} = Table.open(path)
      iex> Table.rename_reset(db)
      :current
  """
  @spec rename_reset(db) :: :current | {:reset, %{atom => non_neg_integer}}
  def rename_reset(db) do
    # A read first, with no write lock (F-319): a current file's open takes no lock here.
    if version(db) >= @version do
      :current
    else
      Store.transaction(db, fn ->
        # Another open may have reset the file between that read and this lock.
        if version(db) >= @version, do: :current, else: {:reset, reset(db)}
      end)
    end
  end

  defp reset(db) do
    counts =
      Map.new(@renamed, fn {column, {old, new}} ->
        sql = "UPDATE messages SET #{column} = ?1 WHERE #{column} = ?2 RETURNING id"
        {column, length(Store.query(db, sql, [new, old]))}
      end)

    Store.query(db, "DELETE FROM messages_version", [])
    Store.query(db, "INSERT INTO messages_version (version) VALUES (?1)", [@version])
    counts
  end

  defp version(db) do
    case Store.query(db, "SELECT max(version) FROM messages_version", []) do
      [[version]] when is_integer(version) -> version
      _none -> 0
    end
  end

  @doc """
  Opens the file at `path` for a reader of its own (`Prompts`, F-541). It converts and resets
  nothing, so it writes no row, and a read through it never waits on the `Mailbox` process.
  """
  @spec open_read(String.t()) :: {:ok, db} | {:refused, term}
  def open_read(path), do: Store.open(path, @schema, added: [messages: @added], then: @indexes)

  @doc """
  Stores a row as `queued` (or as its `status`, `kept` for one to the operator) and returns its
  id; or nil, storing nothing, when a row with its `uuid`, or an answer with its `reply_to`, is
  stored already. `row` holds `from`, `to`, `text`, `uuid` and `kind`, and may hold `ref`,
  `quiet`, `mode`, `wake`, `status`, `reply_to`, `again`, `answer`, `answered_by`, `head`,
  `replaced_by`, `word_due` (`words/2`) and a result's `subtype` and `is_error`. `wake` is true
  (the default), false for a quiet row, or `:news` (F-1033), which may name its own latest time
  `news_until` and the delegate `news_of` whose turn handed it up (F-1104). A waking row that the row
  `replaced_by` carries is not to wait in it, so that one wakes, if it was news.
  """
  @spec store(db, map) :: integer | nil
  def store(db, row) do
    now = System.os_time(:millisecond)
    error = %{true => 1, false => 0}[row[:is_error]]
    wake = Map.get(%{false => 0, :news => 2}, row[:wake], 1)
    if row[:replaced_by], do: hand_wake(db, wake, row.replaced_by)

    fields = [
      from_agent: row.from,
      to_agent: row.to,
      text: row.text,
      uuid: row.uuid,
      kind: row.kind,
      status: row[:status] || "queued",
      reply_to: row[:reply_to],
      answer: row[:answer],
      answered_by: row[:answered_by],
      subtype: row[:subtype],
      is_error: error,
      again: if(row[:again], do: 1, else: 0),
      ref: row[:ref],
      quiet: if(row[:quiet], do: 1, else: 0),
      mode: row[:mode] || "next_turn",
      wake: wake,
      head: row[:head],
      replaced_by: row[:replaced_by],
      word_due: if(row[:word_due], do: 1, else: 0),
      host_turn: row[:host_turn],
      news_until: row[:news_until],
      news_of: row[:news_of],
      created_at: now,
      updated_at: now
    ]

    case Store.insert(db, "messages", fields, "ON CONFLICT DO NOTHING RETURNING id") do
      [[id]] -> id
      [] -> nil
    end
  end

  @doc """
  Each `queued` news row that is due at `now` (wall-clock ms) is a waking row from now on
  (F-1033, `Delivery.tla`'s `NewsDue`): at its own `news_until`, else `bound` ms after its store.
  One that rides is on its way: it is read again once it is due. Answers the ids of the rows it
  changed.
  """
  @spec news_due(db, integer, integer) :: [integer]
  def news_due(db, now, bound) do
    sql =
      "UPDATE messages SET wake = 1 WHERE status = 'queued' AND wake = 2 AND " <>
        "coalesce(news_until, created_at + ?2) <= ?1 RETURNING id"

    for [id] <- Store.query(db, sql, [now, bound]), do: id
  end

  @doc """
  The rows that delegate `name`'s turn handed up as news until `until`, stored at or after `since`:
  each still waiting wakes from now on (F-1104, `ReportWaits.tla`'s `Woken`). One that another
  row carries wakes by that row. Answers `{ids, in?}`: the ids now `queued`, and whether any other
  is there, which went in or goes in with another row.
  """
  @spec wake_news(db, String.t(), integer, integer) :: {[integer], boolean}
  def wake_news(db, name, until, since) do
    sql = "news_of = ?1 AND news_until = ?2 AND created_at >= ?3 ORDER BY id"
    rows = select(db, sql, [name, until, since])

    for %{wake: 2, status: status} = m when status in ~w(queued carried) <- rows do
      Store.query(db, "UPDATE messages SET wake = 1 WHERE id = ?1", [m.id])
      if status == "carried", do: hand_wake(db, 1, m.replaced_by)
    end

    {queued, others} = Enum.split_with(rows, &(&1.status == "queued"))
    {Enum.map(queued, & &1.id), others != []}
  end

  # Row `id` stands for a row whose `wake` is given: news that stands for a waking one wakes.
  defp hand_wake(db, 1, id),
    do: Store.query(db, "UPDATE messages SET wake = 1 WHERE id = ?1 AND wake = 2", [id])

  defp hand_wake(_db, _wake, _id), do: []

  @doc "Sets `fields` on row `id`."
  @spec update(db, integer, keyword) :: :ok
  def update(db, id, fields) do
    fields = Keyword.put(fields, :updated_at, System.os_time(:millisecond))
    Store.update(db, "messages", id, fields)
  end

  @doc "Row `id`, when it is still `queued`, is `carried` by row `by`, in one write (F-1084)."
  @spec carry_queued(db, integer, integer) :: :ok
  def carry_queued(db, id, by) do
    sql =
      "UPDATE messages SET status = 'carried', replaced_by = ?2, updated_at = ?3 " <>
        "WHERE id = ?1 AND status = 'queued'"

    Store.query(db, sql, [id, by, System.os_time(:millisecond)])
    :ok
  end

  @doc """
  A row's `from_byte` after a home move rewrote its session's transcript (F-815): 0 for a row
  not settled (`queued`, `sending`, `unknown`) that has one, so its settle reads the file from
  its first byte, which reads more, never less. nil stays nil, which a `launch` row's write
  back waits on, and a settled row keeps its own. Running it twice gives the same value.

      iex> alias CodingAgentFramework.Mailbox.Table
      iex> {Table.moved_from_byte(812, "sending"), Table.moved_from_byte(812, "delivered"),
      ...>  Table.moved_from_byte(nil, "queued"), Table.moved_from_byte(0, "unknown")}
      {0, 812, nil, 0}
  """
  @spec moved_from_byte(nil | integer, String.t()) :: nil | integer
  def moved_from_byte(from_byte, status)
      when is_integer(from_byte) and status in ~w(queued sending unknown),
      do: 0

  def moved_from_byte(from_byte, _status), do: from_byte

  @doc """
  The open rows: `queued`, `sending`, or a `now` row `unknown` until its marker settles it
  (F-458); a row made due again first, then oldest first.
  """
  @spec open_rows(db) :: [map]
  # The first term is `messages_open`'s own, word for word: SQLite uses a partial index only
  # for a query that names its condition.
  def open_rows(db),
    do:
      select(
        db,
        "status IN ('queued', 'sending', 'unknown') AND " <>
          "(status != 'unknown' OR via = 'tool_context') ORDER BY again DESC, id",
        []
      )

  @doc """
  The rows that a word from another host may still change (F-929, `HostMail.tla`), in the order of
  `open_rows/1`: each `sending` or `unknown` by `via` `host`, and each `queued` or `undelivered` that
  was on its way to a host before. The list only grows, so the mail reads it once, at its start.
  """
  @spec host_rows(db) :: [map]
  # Each side of the OR is one partial index's condition, word for word, as in `open_rows/1`.
  def host_rows(db) do
    where =
      "(status IN ('queued', 'sending', 'unknown') OR status = 'undelivered') AND " <>
        "host IS NOT NULL AND (via = 'host' OR status IN ('queued', 'undelivered')) " <>
        "ORDER BY again DESC, id"

    select(db, where, [])
  end

  @doc """
  Those of `host_rows/1` that each pass looks at (F-972): the `queued` and `sending` ones. A fence that
  moved, or an order that was not written, changes such a row with no new word.
  """
  @spec host_due(db) :: [map]
  # The first term is `messages_open`'s own, as in `open_rows/1`.
  def host_due(db) do
    where =
      "status IN ('queued', 'sending', 'unknown') AND host IS NOT NULL AND " <>
        "(status = 'queued' OR (status = 'sending' AND via = 'host')) ORDER BY again DESC, id"

    select(db, where, [])
  end

  @doc "The rows whose sender waits for an answer from another host (F-931), oldest first."
  @spec owed_rows(db) :: [map]
  def owed_rows(db), do: select(db, "owed = 1 ORDER BY id", [])

  @doc "The rows that went to another host in the text of row `id` (F-929), oldest first."
  @spec host_riders(db, integer) :: [map]
  def host_riders(db, id), do: select(db, "via = 'host' AND at = ?1 ORDER BY id", [id])

  @doc "The last id that was read of the table `name`, 0 before the first (F-931)."
  @spec cursor(db, String.t()) :: non_neg_integer
  def cursor(db, name) do
    case Store.query(db, "SELECT id FROM messages_cursor WHERE name = ?1", [name]) do
      [[id]] -> id
      [] -> 0
    end
  end

  @doc "Stores `id` as the last one that was read of the table `name`."
  @spec cursor(db, String.t(), non_neg_integer) :: :ok
  def cursor(db, name, id), do: Store.upsert(db, "messages_cursor", name: name, id: id)

  @doc """
  The rows not delivered, whatever holds them, oldest first: `queued`, `sending`, `unknown`,
  or `undelivered` (F-683), each with its `attempt` as stored. A row `ended`, `kept`, `delivered`,
  `withdrawn` or `superseded` is not here, nor an `undelivered` one a report replaced (attempt
  `replaced`).
  Read-only; `open_rows/1` stays what the `Mailbox` acts on.
  """
  @spec not_delivered_rows(db) :: [map]
  # Each side of the OR is one partial index's condition, word for word, as in `open_rows/1`.
  def not_delivered_rows(db) do
    where = "status IN ('queued', 'sending', 'unknown') OR status = 'undelivered' ORDER BY id"

    db
    |> select(where, [])
    |> Enum.reject(&(&1.status == "undelivered" and attempt_reason(&1.attempt) == "replaced"))
  end

  @doc """
  Why a row waits, from its stored `attempt`: the name that leads it (`"wait_bound"` for
  `["wait_bound", refusal]`), the value itself when it is no list, nil when none was recorded.

      iex> CodingAgentFramework.Mailbox.Table.attempt_reason(~s(["wait_bound",{"a":1}]))
      "wait_bound"
      iex> CodingAgentFramework.Mailbox.Table.attempt_reason(nil)
      nil
  """
  @spec attempt_reason(String.t() | nil) :: term
  def attempt_reason(nil), do: nil

  def attempt_reason(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, [name | _]} -> name
      {:ok, value} -> value
      {:error, _} -> json
    end
  end

  @doc """
  The newest row's id (0 with none) and the addressees of the rows above `above` up to it, each
  once. With `above` nil, only the id. No row is ever deleted, so ids only grow.
  """
  @spec stored_after(db, non_neg_integer | nil) :: {non_neg_integer, [String.t()]}
  def stored_after(db, above) do
    [[last]] = Store.query(db, "SELECT coalesce(max(id), 0) FROM messages", [])
    sql = "SELECT DISTINCT to_agent FROM messages WHERE id > ?1 AND id <= ?2"
    to = if above, do: for([name] <- Store.query(db, sql, [above, last]), do: name), else: []
    {last, to}
  end

  @doc """
  The rows `delivered` into session `session_id` under one of `uuids`, of a kind that a turn
  answers (`msg`; a row an earlier build stored has no kind and is one), that have no reply or notice yet, oldest first.
  """
  @spec unanswered(db, String.t(), [String.t()]) :: [map]
  def unanswered(_db, _session_id, []), do: []

  def unanswered(db, session_id, uuids) do
    where =
      "status = 'delivered' AND IFNULL(kind, 'msg') = 'msg' AND session_id = ?1 AND " <>
        "uuid IN (#{Store.marks(length(uuids), 2)}) AND NOT EXISTS " <>
        "(SELECT 1 FROM messages a WHERE a.reply_to = messages.uuid) ORDER BY id"

    select(db, where, [session_id | uuids])
  end

  @doc """
  The waking messages `delivered` riding a row that went into session `session_id` under one of
  `uuids` (F-638), with no reply or notice yet, oldest first. A ride's `at` names its carrier,
  whose turn answers it too.
  """
  @spec unanswered_rides(db, String.t(), [String.t()]) :: [map]
  def unanswered_rides(_db, _session_id, []), do: []

  def unanswered_rides(db, session_id, uuids) do
    where =
      "status = 'delivered' AND IFNULL(kind, 'msg') = 'msg' AND via = 'ride' AND " <>
        "IFNULL(wake, 1) != 0 AND at IN (SELECT c.id FROM messages c WHERE c.session_id = ?1 " <>
        "AND c.uuid IN (#{Store.marks(length(uuids), 2)})) AND NOT EXISTS " <>
        "(SELECT 1 FROM messages a WHERE a.reply_to = messages.uuid) ORDER BY id"

    select(db, where, [session_id | uuids])
  end

  @doc "The latest brief to `to`, or nil: its sender is `to`'s parent."
  @spec brief(db, String.t()) :: map | nil
  def brief(db, to),
    do: List.first(select(db, "kind = 'brief' AND to_agent = ?1 ORDER BY id DESC LIMIT 1", [to]))

  @doc "The answer (a reply or a notice) to the row stored under `uuid`, or nil."
  @spec answer(db, String.t()) :: map | nil
  def answer(db, uuid), do: List.first(select(db, "reply_to = ?1", [uuid]))

  @doc """
  The asks not settled yet, by an answer or a withdrawal, oldest first, each as `shown_ask/2`
  shows one: what `Mailbox.open_asks/2` answers, and what `Prompts` reads from the file (F-541).
  One statement finds the asks with no answer row, so an ask whose answer row is stored is never
  in it.
  """
  @spec open_asks(db) :: [map]
  def open_asks(db) do
    where =
      "kind = 'ask' AND NOT EXISTS (SELECT 1 FROM messages a WHERE a.reply_to = messages.uuid) " <>
        "ORDER BY id"

    Enum.map(select(db, where, []), &shown_ask(db, &1))
  end

  @doc """
  Ask row `m` for the app: `%{id, from, questions, asked_at, answer}`, `answer` nil until it is
  settled, then `%{id, kind, text, status, answers}` from its answer row (`Mailbox.asked/3`).
  """
  @spec shown_ask(db, map) :: map
  def shown_ask(db, m) do
    answer =
      case answer(db, m.uuid) do
        nil ->
          nil

        a ->
          answers = a.answer && JSON.decode!(a.answer)
          %{id: a.id, kind: a.kind, text: a.text, status: a.status, answers: answers}
      end

    %{
      id: m.id,
      from: m.from_agent,
      questions: JSON.decode!(m.text),
      asked_at: m.created_at,
      answer: answer
    }
  end

  @doc """
  The id of the first row from `from` to `to` stored at or after `since` (wall-clock ms) that
  holds `text`, whitespace aside, and that went or may still go: a message or a reply, `queued`,
  `sending` or `delivered`. Nil for none (F-642). With `turn`, a list of messages' uuids, a reply
  counts only when it answers one of them (F-950). A quiet row counts once it is delivered: until
  then it may wait for good, and what it carried would wake nobody (F-1033). A report that quotes
  `text` whole holds it too (F-1070, `Quoted.holds?/2`).
  """
  @spec carrier(db, String.t(), String.t(), String.t(), integer, [String.t()] | nil) ::
          integer | nil
  def carrier(db, from, to, text, since, turn \\ nil) do
    where =
      "from_agent = ?1 AND to_agent = ?2 AND created_at >= ?3 AND " <>
        "IFNULL(kind, 'msg') IN ('msg', 'reply') AND " <>
        "(status = 'delivered' OR (status IN ('queued', 'sending') AND wake != 0)) ORDER BY id"

    Enum.find_value(select(db, where, [from, to, since]), fn m ->
      if Quoted.holds?(m.text, text) and of_turn?(m, turn), do: m.id
    end)
  end

  defp of_turn?(%{kind: "reply", reply_to: uuid}, turn) when is_list(turn), do: uuid in turn
  defp of_turn?(_m, _turn), do: true

  @doc """
  The id of a reply to one of the messages `uuids` that holds `text`, as in `carrier/6`, and went to
  `to` or may still go. Nil for none (F-950).
  """
  @spec twin(db, [String.t()], String.t(), String.t()) :: integer | nil
  def twin(db, uuids, to, text) do
    Enum.find_value(uuids, fn uuid ->
      with %{kind: "reply", to_agent: ^to, status: status} = m <- answer(db, uuid),
           true <- status in ["queued", "sending", "delivered"],
           true <- Quoted.holds?(m.text, text),
           do: m.id,
           else: (_ -> nil)
    end)
  end

  @doc """
  The id of the first reply to `to` that was read from the turn `turn` of another host, and that went or may still
  go. Nil for none (F-891). A report of that turn says at least what an answer of it does.
  """
  @spec of_host_turn(db, integer, String.t()) :: integer | nil
  def of_host_turn(db, turn, to) do
    where =
      "host_turn = ?1 AND to_agent = ?2 AND kind = 'reply' AND " <>
        "status IN ('queued', 'sending', 'delivered') ORDER BY id LIMIT 1"

    with [m] <- select(db, where, [turn, to]), do: m.id, else: (_ -> nil)
  end

  @doc """
  Whether a row to `to` is `queued` or `sending`, but for a quiet one that is `queued`: what `Mailbox.open_to/3`
  answers, for a look in another one's transaction on this store.
  """
  @spec open_to?(db, String.t()) :: boolean
  def open_to?(db, to) do
    sql =
      "SELECT 1 FROM messages WHERE status IN ('queued', 'sending') AND to_agent = ?1 " <>
        "AND NOT (status = 'queued' AND wake = 0) LIMIT 1"

    Store.query(db, sql, [to]) != []
  end

  @doc """
  The framework's rows to `to` stored after the row `uuid` names, oldest first (F-960), of any
  kind: a held wait's end is a `msg`, a run's a `notice`. None when no row has that uuid.
  With `{:since, ms}` they are those stored from that time on.
  """
  @spec notices(db, String.t(), String.t() | {:since, integer}) :: [map]
  def notices(db, to, {:since, at}) do
    where = "from_agent = 'framework' AND to_agent = ?1 AND created_at >= ?2 ORDER BY id"
    select(db, where, [to, at])
  end

  def notices(db, to, uuid) do
    where =
      "from_agent = 'framework' AND to_agent = ?1 AND " <>
        "id > (SELECT id FROM messages WHERE uuid = ?2) ORDER BY id"

    select(db, where, [to, uuid])
  end

  @doc """
  For each delegate of `names` that may still owe its parent a word (F-938, `Owed.tla`'s `owed`),
  the newest message that asks for it: its `id`, `uuid` and sender `from`, the `answer`'s kind
  (`reply`, `notice`, or nil while it has none), the `marks` its turn may carry: its own uuid
  and that of the row it rode in on, and `given`, when it went in (wall-clock ms). A message is in
  it from its delivery on.
  """
  @spec words(db, [String.t()]) :: %{String.t() => map}
  def words(_db, []), do: %{}

  def words(db, names) do
    where =
      "word_due = 1 AND status = 'delivered' AND to_agent IN (#{Store.marks(length(names), 1)}) " <>
        "ORDER BY id"

    newest = Map.new(select(db, where, names), &{&1.to_agent, &1})

    Map.new(newest, fn {name, m} ->
      carrier = if m.via == "ride", do: get(db, m.at)
      marks = for %{uuid: uuid} <- [m, carrier], do: uuid
      kind = with %{kind: kind} <- answer(db, m.uuid), do: kind
      given = m.delivered_at || m.created_at
      word = %{id: m.id, uuid: m.uuid, from: m.from_agent, answer: kind}
      {name, Map.merge(word, %{marks: marks, given: given})}
    end)
  end

  @doc "The word delegate `name` owes for its messages up to `id` is paid."
  @spec word_paid(db, String.t(), integer) :: :ok
  def word_paid(db, name, id) do
    sql = "UPDATE messages SET word_due = 0 WHERE word_due = 1 AND to_agent = ?1 AND id <= ?2"
    Store.query(db, sql, [name, id])
    :ok
  end

  @doc """
  The messages of `from` to `to` stored after `since` (wall-clock ms) that woke it or still may:
  none sent with `wake: false` (F-938).
  """
  @spec woke(db, String.t(), String.t(), integer) :: [map]
  def woke(db, from, to, since) do
    where =
      "from_agent = ?1 AND to_agent = ?2 AND created_at > ?3 AND wake = 1 AND " <>
        "IFNULL(kind, 'msg') = 'msg' AND status IN ('queued', 'sending', 'delivered') ORDER BY id"

    select(db, where, [from, to, since])
  end

  @doc """
  Writes `superseded`, replaced by row `id`, each row from `from` to `to` stored before it,
  still `queued`, that names a head other than `head` (F-642). Answers their ids. News that
  replaces a waking row wakes in its place (F-1033).
  """
  @spec supersede(db, String.t(), String.t(), String.t(), integer) :: [integer]
  def supersede(db, from, to, head, id) do
    sql =
      "UPDATE messages SET status = 'superseded', replaced_by = ?5, updated_at = ?6 " <>
        "WHERE from_agent = ?1 AND to_agent = ?2 AND status = 'queued' AND " <>
        "head IS NOT NULL AND head != ?3 AND id < ?4 RETURNING id, wake"

    now = System.os_time(:millisecond)

    for [superseded, wake] <- Store.query(db, sql, [from, to, head, id, id, now]) do
      hand_wake(db, wake, id)
      superseded
    end
  end

  @doc """
  Takes up the rows that row `id` carried, once it will not be delivered (F-965, `Carried.tla`'s
  `Free`). One that a later row naming another head replaces is `superseded` by it. The newest of
  the rest is `queued`, and carries the others. Answers the ids of the rows it changed. The caller
  runs it in the transaction that writes row `id`.
  """
  @spec free(db, integer) :: [integer]
  def free(db, id) do
    rows = select(db, "replaced_by = ?1 AND status = 'carried' ORDER BY id DESC", [id])

    Enum.reduce(rows, nil, fn m, due ->
      case {newer(db, m), due} do
        {nil, nil} ->
          update(db, m.id, status: "queued")
          m.id

        {nil, due} ->
          update(db, m.id, replaced_by: due)
          hand_wake(db, m.wake, due)
          due

        {newer, due} ->
          update(db, m.id, status: "superseded", replaced_by: newer)
          hand_wake(db, m.wake, newer)
          due
      end
    end)

    Enum.map(rows, & &1.id)
  end

  # The newest row stored after `m` that names another head and did not end badly.
  defp newer(_db, %{head: nil}), do: nil

  defp newer(db, m) do
    where =
      "from_agent = ?1 AND to_agent = ?2 AND id > ?3 AND head IS NOT NULL AND head != ?4 AND " <>
        "status NOT IN ('undelivered', 'ended', 'withdrawn') ORDER BY id DESC LIMIT 1"

    case select(db, where, [m.from_agent, m.to_agent, m.id, m.head]) do
      [n] -> n.id
      [] -> nil
    end
  end

  @doc """
  Row `id` was read after all, once it had ended `undelivered` (F-965, `Carried.tla`'s `Retake`):
  each row that was due in its place and did not go is `carried` by it again. Answers their ids.
  The caller runs it in the transaction that writes row `id`.
  """
  @spec retake(db, integer) :: [integer]
  def retake(db, id) do
    sql =
      "UPDATE messages SET status = 'carried', updated_at = ?2 WHERE replaced_by = ?1 AND " <>
        "status IN ('queued', 'undelivered', 'ended') RETURNING id"

    ids = for [m] <- Store.query(db, sql, [id, System.os_time(:millisecond)]), do: m
    ids ++ Enum.flat_map(ids, &retake(db, &1))
  end

  @doc "The row stored under `uuid`, or nil."
  @spec by_uuid(db, String.t()) :: map | nil
  def by_uuid(db, uuid), do: List.first(select(db, "uuid = ?1", [uuid]))

  @doc "The rows stored under `uuids`, oldest first."
  @spec by_uuids(db, [String.t()]) :: [map]
  def by_uuids(_db, []), do: []

  def by_uuids(db, uuids),
    do: select(db, "uuid IN (#{Store.marks(length(uuids), 1)}) ORDER BY id", uuids)

  @doc "Row `id`, or nil."
  @spec get(db, integer) :: map | nil
  def get(db, id), do: List.first(select(db, "id = ?1", [id]))

  @doc "Every row, oldest first: what the metrics read (F-199)."
  @spec rows(db) :: [map]
  def rows(db), do: select(db, "1 = 1 ORDER BY id", [])

  defp select(db, where, args), do: Store.select(db, "messages", @columns, where, args)
end
