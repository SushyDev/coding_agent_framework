defmodule CodingAgentFramework.Intake.Table do
  @moduledoc """
  `Intake`'s tables, in one SQLite file the caller names: `intake_events`, one row per hook
  event by `{host, account, key}`; `intake_starts`, when each host's `Intake` last started;
  `intake_stops`, each session's count of `Stop` blocks in a row; `intake_pauses`, the
  pauses the `Stop` hold reads, per agent and per project; and `intake_places`, the place each
  reader that keeps one has read up to, which the prune (`prune/4`, F-341) never passes while
  the place is written within its bound (F-351).

  `CodingAgentFramework.Intake` is the one writer. A host whose `Intake` never started is
  `:unread`, never an empty list. A row's `hold` is nil for an event that is not held, and
  otherwise one of `held`, `deciding`, `answered`, `expired`, `passed`, `lost` and `unknown`
  (`model/tla/Hold.tla`'s rows). A decided row's `decision` is the response, and its `actor`
  who decided (`app` for the app's callback, `pause` for a pause's word, `person` for a
  person's answer, or the name the answer gave, `capped` for a `Stop` let pass at Claude Code's
  cap). On another host's node the actor `nobody` says that only a person could decide and that
  none was asked (F-891): its row has no `hold`, or is a `Stop`'s that `passed`. A held `Stop` that waits on a person has `prompt` `stop_cap`. A held row's `deadline`
  is the wall-clock ms at which its hold ends with no decision (F-179). Its `held_at` is when
  it was held (F-202, from F-194's new-4): written once with the row, while `written_at` moves
  with each step of the hold and is its settle's time once it settles. A row written before
  F-202 has none.

  Every read is by an index (F-314): by hold for `waiting/2`, `holds/2` and `start/3`; by
  session for `session/4`, `newest/4` and `config_changes/6`; by event for `events/4`; by
  `written_at` for `last_read/3`'s newest time; by session and time for `shown/3`'s newest
  rows (F-318); by host, session and time for a reader that names no account, such as
  `Records.Requests`' session reads (F-917b); by key or id for the rest. A file made before
  gains the indexes at its next open, since the schema makes them `IF NOT EXISTS`.

  A row carries marks that `shown/3` reads in place of its body (F-321): a post-tool row that
  reports a call's own time has its `tool_use_id` and `duration_ms` as columns, and a `Stop`
  whose input lists a shell task has `shells` 1. A trigger writes them with the row; a file
  made before gains them once, at the open that adds the columns.

  A `PreToolUse`'s row has `menu_hash`, a hash of what the call's menu draws, written with the row
  (F-1011, `CodingAgentFramework.Intake.MenuHash`). Only `calls/6` and `not_ended/5` return
  it, for a comparison, so that no view or log shows it. A decision that gives the call another input writes the hash of that
  one with it. A row written before F-1011 has none. `menu_end` (F-1014,
  `CodingAgentFramework.Intake.MenuEnd`) is written with it in each of these places: what the end of
  the call's text looks like on a menu that shows only a part of it.

  Each row has its post's `prompt_id` (the turn), `agent_id` (the subagent; none for the main agent)
  and `tool_name`, when the post carries them. They tell which calls have ended (`not_ended/5`). A
  row written before these columns has none, and no `prompt_id` means that nothing is known of its
  turn: such a call has not ended. A call whose menu a press refused has `refused_after`, the id of
  the newest row at that time (`refused/5`).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.rows(db, "laptop", "work")
      :unread
  """

  alias CodingAgentFramework.Intake.{Once, OwedCalls}
  alias CodingAgentFramework.Store

  @columns ~w(id host account key event session_id data problem hold decision written_at actor
              prompt deadline held_at)a

  @scopes %{"agent" => :agent, "project" => :project}

  @schema """
  CREATE TABLE IF NOT EXISTS intake_events (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, account TEXT NOT NULL, key TEXT NOT NULL,
    event TEXT, session_id TEXT, data TEXT, problem TEXT, hold TEXT, decision TEXT,
    written_at INTEGER NOT NULL, actor TEXT, UNIQUE (host, account, key));
  CREATE INDEX IF NOT EXISTS intake_events_hold ON intake_events (host, hold);
  CREATE INDEX IF NOT EXISTS intake_events_session
    ON intake_events (host, account, session_id, id);
  CREATE INDEX IF NOT EXISTS intake_events_event ON intake_events (host, event, id);
  CREATE INDEX IF NOT EXISTS intake_events_written ON intake_events (host, account, written_at);
  CREATE INDEX IF NOT EXISTS intake_events_newest
    ON intake_events (host, account, session_id, written_at);
  CREATE INDEX IF NOT EXISTS intake_events_host_session
    ON intake_events (host, session_id, written_at);
  CREATE TABLE IF NOT EXISTS intake_starts (host TEXT PRIMARY KEY, started_at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS intake_stops (
    host TEXT NOT NULL, account TEXT NOT NULL, session_id TEXT NOT NULL,
    blocks INTEGER NOT NULL, written_at INTEGER NOT NULL,
    PRIMARY KEY (host, account, session_id));
  CREATE TABLE IF NOT EXISTS intake_pauses (
    host TEXT NOT NULL, scope TEXT NOT NULL, name TEXT NOT NULL, how TEXT NOT NULL,
    reason TEXT, set_by TEXT, set_at INTEGER NOT NULL, PRIMARY KEY (host, scope, name));
  CREATE TABLE IF NOT EXISTS intake_places (
    host TEXT NOT NULL, reader TEXT NOT NULL, event TEXT, place INTEGER NOT NULL,
    written_at INTEGER NOT NULL, PRIMARY KEY (host, reader));
  """

  # A post-tool row that reports a call's own time (`Tracker.Tree`'s durations), and a `Stop`
  # whose input lists a shell task (`Tracker.Background`'s rule), over the row's `data`. The
  # guards are `CASE`s, since SQLite does not promise to stop an `AND` early, and a JSON
  # function raises on text that is not JSON.
  @reports "CASE WHEN json_valid(data) THEN json_type(data, '$.tool_use_id') = 'text' " <>
             "AND json_type(data, '$.duration_ms') = 'integer' " <>
             "AND data ->> 'duration_ms' >= 0 ELSE 0 END"

  @lists_shell "CASE WHEN json_valid(data) " <>
                 "AND json_type(data, '$.background_tasks') = 'array' " <>
                 "THEN EXISTS (SELECT 1 FROM json_each(data, '$.background_tasks') t " <>
                 "WHERE CASE WHEN t.type = 'object' THEN t.value ->> 'type' = 'shell' " <>
                 "AND json_type(t.value, '$.id') = 'text' ELSE 0 END) ELSE 0 END"

  # The marks `shown/3` reads in place of the body (F-321): a post-tool row's `tool_use_id` and
  # `duration_ms` when it reports a time, and `shells` 1 for a `Stop` that lists a shell task.
  # One statement per column set: the backfill runs each on every row, the trigger on its row.
  @durations "UPDATE intake_events SET tool_use_id = data ->> 'tool_use_id', " <>
               "duration_ms = data ->> 'duration_ms' " <>
               "WHERE event IN ('PostToolUse', 'PostToolUseFailure') AND #{@reports}"

  # The most calls and the most rows of requests `menu_calls/5` reads (F-1014).
  @menu_calls 2_000
  @menu_requests 200

  # Whether the row's decision gives the call another input. When nobody knows whether Claude Code
  # read it, nobody knows which input the menu draws, so the row loses its hash and end (F-1011).
  @redrawn ~s[coalesce(instr(decision, '"updatedInput"'), 0) > 0]

  # Whether the decision of row `e` is a deny, a call's or a permission request's.
  @denies "CASE WHEN json_valid(e.decision) THEN coalesce(" <>
            "e.decision ->> '$.hookSpecificOutput.permissionDecision', " <>
            "e.decision ->> '$.hookSpecificOutput.decision.behavior') = 'deny' ELSE 0 END"

  @shells "UPDATE intake_events SET shells = 1 WHERE event = 'Stop' AND #{@lists_shell}"

  # The marks' indexes and trigger come after the columns are added: a file made before has no
  # such columns when the schema runs. The trigger marks a row as it is written, whatever
  # statement writes it, so a row is never written without its marks. `intake_events_calls`
  # holds only the rows that report a call's time, each session's by id, with what the read
  # takes (F-917b); it replaces `intake_events_durations`, which held them by account alone.
  @then """
  DROP INDEX IF EXISTS intake_events_durations;
  CREATE INDEX IF NOT EXISTS intake_events_calls
    ON intake_events (host, account, session_id, id, event, tool_use_id, duration_ms)
    WHERE duration_ms IS NOT NULL;
  CREATE INDEX IF NOT EXISTS intake_events_prompts
    ON intake_events (host, account, session_id, prompt_id, id, held_at, written_at)
    WHERE prompt_id IS NOT NULL;
  CREATE INDEX IF NOT EXISTS intake_events_stops
    ON intake_events (host, account, event, session_id, written_at, shells);
  CREATE TRIGGER IF NOT EXISTS intake_events_marks AFTER INSERT ON intake_events
    WHEN NEW.event IN ('PostToolUse', 'PostToolUseFailure', 'Stop')
  BEGIN
    #{@durations} AND id = NEW.id;
    #{@shells} AND id = NEW.id;
  END;
  """

  # `duration_ms`'s statement fills `tool_use_id` too: F-321 added both in one transaction, so a
  # file has both or neither. Each statement reads only the row's `data`, not the other's marks.
  @open [
    added: [
      intake_events:
        ["actor TEXT", "prompt TEXT", "deadline INTEGER", "held_at INTEGER"] ++
          ["tool_use_id TEXT", {"duration_ms INTEGER", @durations}, {"shells INTEGER", @shells}] ++
          ["menu_hash TEXT", "prompt_id TEXT", "agent_id TEXT", "tool_name TEXT"] ++
          ["refused_after INTEGER", "menu_end TEXT"]
    ],
    then: @then
  ]

  @type db :: Store.db()

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source (F-120's new-2): a
  writer's table, read per `{host, account}`, `:unread` until the host's `Intake` has started
  once (its `intake_starts` row) and read now after that, as every writer's table is; topic
  `intake:<host>:<account>`, scope `{host, account}`, rows of kind `:events`. A read of every
  row answers `shown/3`'s rows, not every row (F-318); a read by id answers those rows whole.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      open: @open,
      table: "intake_events",
      reads: "intake_starts",
      read: [:started_at],
      load_read: &read_now/1,
      all: &shown/2,
      columns: @columns,
      scope: [:host],
      filter: [:account],
      topic: "intake",
      kind: :events,
      name: :account
    }
  end

  # The writer has started on the host: its rows are as fresh as the table, read now.
  defp read_now(%{started_at: at}) when is_integer(at),
    do: %{read_at: System.os_time(:millisecond)}

  defp read_now(_), do: %{read_at: nil}

  defp shown(db, filter), do: shown(db, filter[:host], filter[:account])

  @list Enum.map_join(@columns, ", ", &"s.#{&1}")

  # A post-tool row as the tree reads it: what the calls index holds.
  @cut ~w(id host account event tool_use_id duration_ms)a

  # How many of a session's newest calls the read keeps (F-917b): the transcript fold keeps 200
  # calls an agent, and a view shows fewer. Per session, so a busy one never crowds out another.
  @calls 200

  # Each reads the marks by their index, with no JSON function (F-321). `stops` is each
  # session's newest `Stop`, by the stops index, and every `Stop` marked as listing a shell.
  @shown [
    newest:
      "SELECT #{@list} FROM (SELECT session_id, max(written_at) AS at FROM intake_events " <>
        "WHERE host = ?1 AND account = ?2 AND session_id IS NOT NULL GROUP BY session_id) m " <>
        "CROSS JOIN intake_events s ON s.host = ?1 AND s.account = ?2 " <>
        "AND s.session_id = m.session_id AND s.written_at = m.at",
    stops:
      "SELECT #{@list} FROM (SELECT session_id, max(written_at) AS at FROM intake_events " <>
        "WHERE host = ?1 AND account = ?2 AND event = 'Stop' AND session_id IS NOT NULL " <>
        "GROUP BY session_id) m CROSS JOIN intake_events s ON s.host = ?1 " <>
        "AND s.account = ?2 AND s.session_id = m.session_id AND s.written_at = m.at " <>
        "AND s.event = 'Stop' UNION ALL SELECT #{@list} FROM intake_events s " <>
        "WHERE s.host = ?1 AND s.account = ?2 AND s.event = 'Stop' AND s.shells = 1 " <>
        "AND s.session_id IS NOT NULL",
    # `duration_ms IS NOT NULL` is the calls index's own condition: SQLite takes a partial
    # index only for a statement whose WHERE says it. A row is kept when fewer than `@calls`
    # of its session's rows come after it: the window counts forward in the index's own order,
    # where a count of newest first would sort every row again.
    durations:
      "SELECT #{Enum.join(@cut, ", ")} FROM (SELECT #{Enum.join(@cut, ", ")}, " <>
        "count(*) OVER (PARTITION BY session_id ORDER BY id ROWS BETWEEN 1 FOLLOWING " <>
        "AND UNBOUNDED FOLLOWING) AS later FROM intake_events " <>
        "WHERE host = ?1 AND account = ?2 AND duration_ms IS NOT NULL " <>
        "AND event IN ('PostToolUse', 'PostToolUseFailure')) WHERE later < #{@calls}"
  ]

  @doc """
  The rows of a host's account that the `Tracker`'s views take (F-318), oldest first: what its
  source reads in place of every row. `Tracker.Tree` reads, of these rows, each session's
  newest time (`last_event_at`), its `Stop` rows (`background`: the newest, and each that lists
  a shell task, since the oldest of those that lists one the newest lists is `since`), and each
  call's own time from its post-tool row (`tool_calls`' `duration_ms`). So the answer is each
  session's newest row, those `Stop` rows, and each session's 200 newest post-tool rows that
  report a time (F-917b), with their `data` cut to `tool_use_id` and `duration_ms`; a row in
  two of these is read whole. An older call shows no time, as a call with no such row does.
  Nothing a view shows counts every row. Each statement reads by an index.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "shown.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.shown(db, "laptop", "work")
      []
  """
  @spec shown(db, String.t(), String.t()) :: [map]
  def shown(db, host, account) do
    @shown
    |> Enum.flat_map(fn {name, sql} ->
      for row <- Store.query(db, sql, [host, account]), do: shown_row(name, row)
    end)
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(& &1.id)
  end

  # A post-tool row's `data` is made from its marks, so the row has the shape F-318's cut row
  # had; the columns the durations index does not hold are nil.
  defp shown_row(:durations, row) do
    {marks, cut} = @cut |> Enum.zip(row) |> Map.new() |> Map.split([:tool_use_id, :duration_ms])
    data = JSON.encode!(%{"tool_use_id" => marks.tool_use_id, "duration_ms" => marks.duration_ms})
    @columns |> Map.new(&{&1, nil}) |> Map.merge(cut) |> Map.put(:data, data)
  end

  defp shown_row(_name, row), do: Map.new(Enum.zip(@columns, row))

  # A fix asks this for each agent many times a minute, and a session has thousands of rows with
  # their bodies (F-963). So one seek finds the newest id, and the held rows are read by their own
  # index, named here: few rows are held, while the planner would read each request the session made.
  @session "SELECT 0 AS held, coalesce(max(id), 0) AS id FROM intake_events " <>
             "WHERE host = ?1 AND account = ?2 AND session_id = ?3 UNION ALL " <>
             "SELECT 1, id FROM intake_events INDEXED BY intake_events_hold " <>
             "WHERE host = ?1 AND hold = 'held' AND event = 'PermissionRequest' " <>
             "AND account = ?2 AND session_id = ?3 ORDER BY held, id"

  @doc "The statements `shown/3` runs, by name: what a test reads the plans of."
  @spec shown_statements() :: keyword(String.t())
  def shown_statements, do: @shown

  @doc "Opens (and creates) the file at `path`, with the tables. A reader opens its own."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path) do
    # A problem an earlier build stored as `inspect` text (F-130's new-2).
    finish = &Store.convert(&1, "intake_events", [:problem])
    Store.open(path, @schema <> Once.schema(), @open ++ [finish: finish])
  end

  @doc """
  Records a start of `host`'s `Intake`, and settles the holds the last one left: a `held` row
  becomes `lost` and a `deciding` one `unknown`. Returns the settled rows' ids and accounts.
  A row an older build left `answering`, the earlier name of `deciding`, settles as one.

  Only rows up to `upto`, the highest id when the start began (`last_id/1`), are settled, so a
  settle that waited for a busy store never settles a hold the new `Intake` made (F-808). Both
  writes are one transaction.
  """
  @spec start(db, String.t(), integer, non_neg_integer) :: [{integer, String.t()}]
  def start(db, host, at, upto) do
    Store.transaction(db, fn ->
      Store.query(db, "INSERT OR REPLACE INTO intake_starts VALUES (?1, ?2)", [host, at])

      # Spec action HoldSettled: the requests ended with the process that held them.
      db
      |> Store.query(
        "UPDATE intake_events SET hold = CASE hold WHEN 'held' THEN 'lost' ELSE 'unknown' END, " <>
          "menu_hash = CASE WHEN #{@redrawn} THEN NULL ELSE menu_hash END, " <>
          "menu_end = CASE WHEN #{@redrawn} THEN NULL ELSE menu_end END, " <>
          "written_at = ?2 WHERE host = ?1 AND id <= ?3 " <>
          "AND hold IN ('held', 'deciding', 'answering') RETURNING id, account",
        [host, at, upto]
      )
      |> Enum.map(fn [id, account] -> {id, account} end)
    end)
  end

  @doc """
  The highest id in the table, or 0. It is a read, which a busy store does not stop. It has no
  host term: SQLite then reads only the last row of the table, where a host's highest id may
  mean walking that host's rows. The bound stays as right, since `start/4` settles one host.
  """
  @spec last_id(db) :: non_neg_integer
  def last_id(db) do
    [[id]] = Store.query(db, "SELECT coalesce(max(id), 0) FROM intake_events", [])
    id
  end

  @doc """
  Writes an event's row, unless a row with its key is there. Returns `{:new, id}` or
  `{:seen, id, hold, decision}`, the row a post before wrote.
  """
  @spec insert(db, String.t(), String.t(), map, integer) ::
          {:new, integer} | {:seen, integer, String.t() | nil, String.t() | nil}
  def insert(db, host, account, row, at) do
    values =
      [host, account, row.key, row.event, row.session_id, row.data] ++
        [Store.text(row.problem), if(row.hold, do: "held"), at, row[:deadline]] ++
        [if(row.hold, do: at), row[:actor], row[:menu_hash]] ++
        [row[:prompt_id], row[:agent_id], row[:tool_name], row[:menu_end]]

    sql =
      "INSERT INTO intake_events (host, account, key, event, session_id, data, problem, hold, " <>
        "written_at, deadline, held_at, actor, menu_hash, prompt_id, agent_id, tool_name, " <>
        "menu_end) " <>
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17) " <>
        "ON CONFLICT (host, account, key) DO NOTHING RETURNING id"

    case Store.query(db, sql, values) do
      [[id]] ->
        {:new, id}

      [] ->
        sql =
          "SELECT id, hold, decision FROM intake_events " <>
            "WHERE host = ?1 AND account = ?2 AND key = ?3"

        [[id, hold, decision]] = Store.query(db, sql, [host, account, row.key])
        {:seen, id, hold, decision}
    end
  end

  # `model/tla/Prune.tla`'s Prune, each guard a clause: written before the kept span (`?4` for
  # a post-tool row, `?2` for the rest: F-351 folded the post-tool sweep in); never held, or
  # settled, and not a hold a metric reads (`holds/2`: the design prunes no metric's fact); at
  # or before the place of every reader of its event whose place was written at or after `?5`
  # (a place older is stale, the spec's Stale); and not its session's newest row, by id or by
  # time (`session/4`'s `last`, `newest/4` and `shown/3` read those). `+e.host` keeps the
  # planner off the hold index, by which it read every row of the host and sorted them.
  @guards "+e.host = ?1 AND e.written_at < CASE WHEN e.event IN " <>
            "('PostToolUse', 'PostToolUseFailure') THEN ?3 ELSE ?2 END " <>
            "AND (e.hold IS NULL OR " <>
            "(e.hold IN ('answered', 'expired', 'passed', 'lost', 'unknown') " <>
            "AND e.event IS NOT 'PermissionRequest' AND e.event IS NOT 'PermissionDenied' " <>
            "AND e.prompt IS NOT 'stop_cap')) " <>
            "AND NOT EXISTS (SELECT 1 FROM intake_places p WHERE p.host = ?1 " <>
            "AND (p.event IS NULL OR p.event = e.event) AND p.place < e.id " <>
            "AND p.written_at >= ?4) " <>
            "AND (e.session_id IS NULL OR (EXISTS (SELECT 1 FROM intake_events n " <>
            "WHERE n.host = ?1 AND n.account = e.account AND n.session_id = e.session_id " <>
            "AND n.id > e.id) AND EXISTS (SELECT 1 FROM intake_events n " <>
            "WHERE n.host = ?1 AND n.account = e.account AND n.session_id = e.session_id " <>
            "AND n.written_at > e.written_at)))"

  # F-811: the walk's window, the next `?2` rows after id `?1` of any host, read by id alone.
  @window "SELECT count(*), max(id) FROM " <>
            "(SELECT id FROM intake_events WHERE id > ?1 ORDER BY id LIMIT ?2)"

  # The rows of the window, ids `?5` to `?6`, that may go now, oldest first, at most `?7`.
  @candidates "SELECT e.id FROM intake_events e WHERE e.id > ?5 AND e.id <= ?6 AND " <>
                @guards <> " ORDER BY e.id LIMIT ?7"

  @doc """
  Deletes those of `ids` that may go now, and answers their ids and accounts (F-341, F-811,
  `model/tla/Prune.tla`). A row may go when it is `host`'s, was written before `before` (ms),
  its hold is settled or it was never held, it is not a hold a metric reads (`holds/2`'s,
  kept as the design keeps every fact), its id is at or before the place of every reader of
  its event (`put_place/6`), and a later row of its session is there by id and by time, so a
  session's newest row stays.

  The ids come from `prune_candidates/4`, a read made before. Every guard is checked again
  here, row by row, in the one statement that deletes, so a row whose guard changed since
  that read stays. With no ids it writes nothing.

  `before` is one time for every row, or a map: `rows:` for every row, `tool_rows:` for a
  `PostToolUse` or `PostToolUseFailure` row (F-351: the post-tool rows have a kept span of
  their own), and `places:`, the time a place must have been written at or after to hold the
  prune (an older one is stale, `stale/3`); with an integer, or without `places:`, every place
  holds.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "prune.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.prune(db, "laptop", 1_000, [3, 4])
      []
      iex> CodingAgentFramework.Intake.Table.prune(db, "laptop", %{rows: 1_000, tool_rows: 500}, [])
      []
  """
  @spec prune(db, String.t(), integer | map, [integer]) :: [{integer, String.t()}]
  def prune(_db, _host, _before, []), do: []

  def prune(db, host, before, ids) do
    sql = prune_statement({:delete, length(ids)})

    for [id, account] <- Store.query(db, sql, guard_values(host, before) ++ ids),
        do: {id, account}
  end

  @doc """
  One step of the prune's walk (F-811): a plain read, which takes no write lock, of the next
  `scan` rows after id `after`, and of those of them that may go now, as `prune/4` would
  delete them, oldest first, at most `batch`. `before` is `prune/4`'s.

  Answers `%{ids: ids, next: id}`, where `next` is the `after` of the next step. It is the
  last id found when `batch` were found, so the rest of the window is read again; else the
  window's last id; and 0 once the window reached the table's end, so the walk starts over.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "walk.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> walk = %{after: 0, scan: 10_000, batch: 200}
      iex> CodingAgentFramework.Intake.Table.prune_candidates(db, "laptop", 1_000, walk)
      %{ids: [], next: 0}
  """
  @spec prune_candidates(db, String.t(), integer | map, map) :: %{ids: [integer], next: integer}
  def prune_candidates(db, host, before, %{after: from, scan: scan, batch: batch}) do
    [[count, upto]] = Store.query(db, @window, [from, scan])

    ids =
      if count == 0,
        do: [],
        else:
          Enum.concat(
            Store.query(db, @candidates, guard_values(host, before) ++ [from, upto, batch])
          )

    next =
      cond do
        length(ids) == batch -> List.last(ids)
        count < scan -> 0
        true -> upto
      end

    %{ids: ids, next: next}
  end

  # The guards' values: `?1` host, `?2` the kept span's time, `?3` a post-tool row's, `?4` the
  # time a place must have been written at or after to hold the prune. `before` is one time
  # for every row and no stale place, or a map: `rows:`, `tool_rows:` (F-351) and `places:`.
  defp guard_values(host, before) when is_integer(before),
    do: guard_values(host, %{rows: before})

  defp guard_values(host, %{rows: rows} = before) do
    # No `places:` is the lowest integer, which every place's time is at or after.
    places = Map.get(before, :places) || -9_223_372_036_854_775_808
    [host, rows, Map.get(before, :tool_rows, rows), places]
  end

  @doc """
  The readers of `host` whose place was last written before `since` (ms): stale places, which
  no longer hold the prune (F-351). Their rows stay; a place written again holds once more.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "stale.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> alias CodingAgentFramework.Intake.Table
      iex> Table.put_place(db, "laptop", "gone", nil, 3, 10)
      iex> Table.put_place(db, "laptop", "interventions", "UserPromptSubmit", 7, 50)
      iex> Table.stale(db, "laptop", 20)
      ["gone"]
  """
  @spec stale(db, String.t(), integer) :: [String.t()]
  def stale(db, host, since) do
    sql = "SELECT reader FROM intake_places WHERE host = ?1 AND written_at < ?2 ORDER BY reader"
    for [reader] <- Store.query(db, sql, [host, since]), do: reader
  end

  @doc """
  The statements of the prune's walk, by name: what a test reads the plans of. `:window` and
  `:candidates` are `prune_candidates/4`'s reads; `{:delete, n}` is `prune/4`'s for `n` ids.
  """
  @spec prune_statement(:window | :candidates | {:delete, pos_integer}) :: String.t()
  def prune_statement(:window), do: @window
  def prune_statement(:candidates), do: @candidates

  # The ids are bound as `?5` and on, after the guards' four values.
  def prune_statement({:delete, n}) do
    places = Enum.map_join(5..(n + 4), ", ", &"?#{&1}")

    "DELETE FROM intake_events WHERE id IN (SELECT e.id FROM intake_events e " <>
      "WHERE e.id IN (#{places}) AND #{@guards}) RETURNING id, account"
  end

  @doc """
  Stores the place `reader` has read `host`'s rows of `event` up to (nil: every event), which
  the prune never passes. A place never moves back: a lower one keeps the stored one.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "places.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> alias CodingAgentFramework.Intake.Table
      iex> Table.put_place(db, "laptop", "interventions", "UserPromptSubmit", 7, 1)
      iex> Table.put_place(db, "laptop", "interventions", "UserPromptSubmit", 3, 2)
      iex> Table.place(db, "laptop", "interventions")
      7
  """
  @spec put_place(db, String.t(), String.t(), String.t() | nil, non_neg_integer, integer) :: :ok
  def put_place(db, host, reader, event, place, at) do
    Store.query(
      db,
      "INSERT INTO intake_places VALUES (?1, ?2, ?3, ?4, ?5) ON CONFLICT (host, reader) " <>
        "DO UPDATE SET event = excluded.event, place = max(place, excluded.place), " <>
        "written_at = excluded.written_at",
      [host, reader, event, place, at]
    )

    :ok
  end

  @doc "The place `reader` stored for `host`, or nil when it stored none."
  @spec place(db, String.t(), String.t()) :: non_neg_integer | nil
  def place(db, host, reader) do
    sql = "SELECT place FROM intake_places WHERE host = ?1 AND reader = ?2"

    case Store.query(db, sql, [host, reader]) do
      [[place]] -> place
      [] -> nil
    end
  end

  @doc """
  Moves row `id` from hold `from` to `to`, with `decision` when given, and the options
  `actor:`, `data:`, `prompt:` and `problem:` when given (a tool call's row gets its input only
  with a decision; a callback's answer out of shape is the problem of the row it passes), and
  `menu_hash:` and `menu_end:` when the decision gives the call another input. False when it was not `from`.
  """
  @spec move(db, integer, String.t(), String.t(), String.t() | nil, integer, keyword) :: boolean
  def move(db, id, from, to, decision, at, opts \\ []) do
    sql =
      "UPDATE intake_events SET hold = ?3, decision = coalesce(?4, decision), written_at = ?5, " <>
        "actor = coalesce(?6, actor), data = coalesce(?7, data), prompt = coalesce(?8, prompt), " <>
        "problem = coalesce(?9, problem), " <>
        "menu_hash = CASE WHEN ?3 = 'unknown' AND #{@redrawn} THEN NULL " <>
        "ELSE coalesce(?10, menu_hash) END, " <>
        "menu_end = CASE WHEN ?3 = 'unknown' AND #{@redrawn} THEN NULL " <>
        "ELSE coalesce(?11, menu_end) END WHERE id = ?1 AND hold = ?2 RETURNING id"

    values =
      [
        id,
        from,
        to,
        decision,
        at,
        opts[:actor],
        opts[:data],
        opts[:prompt],
        Store.text(opts[:problem]),
        opts[:menu_hash],
        opts[:menu_end]
      ]

    Store.query(db, sql, values) != []
  end

  @doc """
  A session's count of `Stop` blocks in a row, as `Intake` last wrote it: 0 when it has none.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.put_blocks(db, "h", "work", "s1", 3, 1)
      iex> CodingAgentFramework.Intake.Table.blocks(db, "h", "work", "s1")
      3
  """
  @spec blocks(db, String.t(), String.t(), String.t()) :: non_neg_integer
  def blocks(db, host, account, session_id) do
    sql = "SELECT blocks FROM intake_stops WHERE host = ?1 AND account = ?2 AND session_id = ?3"

    case Store.query(db, sql, [host, account, session_id]) do
      [[n]] -> n
      [] -> 0
    end
  end

  @doc "Writes a session's count of `Stop` blocks in a row."
  @spec put_blocks(db, String.t(), String.t(), String.t(), non_neg_integer, integer) :: :ok
  def put_blocks(db, host, account, session_id, n, at) do
    row = [host: host, account: account, session_id: session_id, blocks: n, written_at: at]
    Store.upsert(db, "intake_stops", row)
    :ok
  end

  @doc "Sets a session's count to 0 after a tool call; true when it was more."
  @spec reset_blocks(db, String.t(), String.t(), String.t(), integer) :: boolean
  def reset_blocks(db, host, account, session_id, at) do
    sql =
      "UPDATE intake_stops SET blocks = 0, written_at = ?4 " <>
        "WHERE host = ?1 AND account = ?2 AND session_id = ?3 AND blocks > 0 RETURNING blocks"

    Store.query(db, sql, [host, account, session_id, at]) != []
  end

  @doc """
  A host's pauses, each `%{scope: :agent | :project, name, how, reason, set_by, set_at}`; `how`
  is `hold`, `pass` or `block` (with its `reason`). A scope that is not in `@scopes`, which a
  later build wrote, is `{:unknown, text}` (F-982): a new scope is added there.
  """
  @spec pauses(db, String.t()) :: [map]
  def pauses(db, host) do
    columns = [:scope, :name, :how, :reason, :set_by, :set_at]

    for row <- Store.select(db, "intake_pauses", columns, "host = ?1 ORDER BY set_at", [host]),
        do: %{row | scope: Map.get(@scopes, row.scope, {:unknown, row.scope})}
  end

  @doc "Writes a pause in place of the one of the same scope and name."
  @spec put_pause(db, String.t(), map, integer) :: :ok
  def put_pause(db, host, pause, at) do
    row = [host: host, scope: Atom.to_string(pause.scope), name: pause.name, how: pause.how]

    Store.upsert(
      db,
      "intake_pauses",
      row ++ [reason: pause[:reason], set_by: pause[:set_by], set_at: at]
    )

    :ok
  end

  @doc "Removes a pause, its scope as `pauses/2` reads it; true when there was one."
  @spec delete_pause(db, String.t(), :agent | :project | {:unknown, String.t()}, String.t()) ::
          boolean
  def delete_pause(db, host, scope, name) do
    scope = with {:unknown, text} <- scope, do: text
    sql = "DELETE FROM intake_pauses WHERE host = ?1 AND scope = ?2 AND name = ?3 RETURNING name"
    Store.query(db, sql, [host, to_string(scope), name]) != []
  end

  @doc "A host's account's rows, and `read_at`: its last start or newest row; `:unread` before a start."
  @spec rows(db, String.t(), String.t()) :: :unread | {:ok, map}
  def rows(db, host, account) do
    with {:ok, read} <- last_read(db, host, account) do
      where = "host = ?1 AND account = ?2 ORDER BY id"

      {:ok,
       Map.put(read, :rows, Store.select(db, "intake_events", @columns, where, [host, account]))}
    end
  end

  @doc "When a host's account's rows last changed, or its `Intake` last started; `:unread` before."
  @spec last_read(db, String.t(), String.t()) :: :unread | {:ok, %{read_at: integer}}
  def last_read(db, host, account) do
    sql =
      "SELECT max(started_at, coalesce((SELECT max(written_at) FROM intake_events " <>
        "WHERE host = ?1 AND account = ?2), 0)) FROM intake_starts WHERE host = ?1"

    case Store.query(db, sql, [host, account]) do
      [] -> :unread
      [[at]] -> {:ok, %{read_at: at}}
    end
  end

  @doc """
  What a fix reads of an interactive session (a main session, or an interactive delegate):
  `last`, the id of the newest row of its session (0 for none), and `held`, the ids of its
  `PermissionRequest` rows still `held`, in order; `:unread` before a start.
  """
  @spec session(db, String.t(), String.t(), String.t()) ::
          :unread | {:ok, %{last: non_neg_integer, held: [integer]}}
  def session(db, host, account, session_id) do
    with {:ok, _} <- last_read(db, host, account) do
      # The first row is the newest id, which sorts before the held ones.
      [[0, last] | held] = Store.query(db, @session, [host, account, session_id])
      {:ok, %{last: last, held: for([1, id] <- held, do: id)}}
    end
  end

  @doc false
  @spec session_statement() :: String.t()
  def session_statement, do: @session

  @doc """
  What moves `session/4`'s answer, for many sessions in two reads by the indexes (F-877): for
  each `{account, session_id}` of `sessions` with a row, its newest row's id and the ids of its
  `PermissionRequest` rows still `held`. A session with no row is left out.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "marks.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.marks(db, "laptop", [{"work", "s1"}])
      %{}
  """
  @spec marks(db, String.t(), [{String.t(), String.t()}]) ::
          %{{String.t(), String.t()} => {pos_integer, [integer]}}
  def marks(_db, _host, []), do: %{}

  def marks(db, host, sessions) do
    accounts = sessions |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    ids = sessions |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    held =
      db
      |> Store.query(
        "SELECT account, session_id, id FROM intake_events WHERE host = ?1 AND hold = 'held' " <>
          "AND event = 'PermissionRequest' ORDER BY id",
        [host]
      )
      |> Enum.group_by(fn [a, sid, _] -> {a, sid} end, fn [_, _, id] -> id end)

    newest =
      "SELECT account, session_id, max(id) FROM intake_events WHERE host = ?1 AND account IN " <>
        "(#{Store.marks(length(accounts), 2)}) AND session_id IN " <>
        "(#{Store.marks(length(ids), 2 + length(accounts))}) GROUP BY account, session_id"

    for [a, sid, last] <- Store.query(db, newest, [host | accounts] ++ ids),
        into: %{},
        do: {{a, sid}, {last, Map.get(held, {a, sid}, [])}}
  end

  @doc """
  When the newest row of a session was written (ms), or nil for none: whether its hooks spoke
  since a tool call (`HooksSilent`, F-184); `:unread` before a start.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "newest.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.newest(db, "laptop", "work", "s1")
      :unread
  """
  @spec newest(db, String.t(), String.t(), String.t()) :: :unread | {:ok, integer | nil}
  def newest(db, host, account, session_id) do
    with {:ok, _} <- last_read(db, host, account) do
      sql =
        "SELECT max(written_at) FROM intake_events " <>
          "WHERE host = ?1 AND account = ?2 AND session_id = ?3"

      [[at]] = Store.query(db, sql, [host, account, session_id])
      {:ok, at}
    end
  end

  @doc """
  The host's holds that wait on a person (F-179, `Prompts`), oldest first: each
  `PermissionRequest` row, each `PermissionDenied` row (F-490d), and each `Stop` row at Claude
  Code's cap (`prompt` `stop_cap`) whose hold is `held`, or `deciding` (an answer on its way
  out).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "intake.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.waiting(db, "laptop")
      []
  """
  @spec waiting(db, String.t()) :: [map]
  def waiting(db, host) do
    where =
      "host = ?1 AND hold IN ('held', 'deciding') AND " <>
        "(event IN ('PermissionRequest', 'PermissionDenied') OR prompt = 'stop_cap') ORDER BY id"

    Store.select(db, "intake_events", @columns, where, [host])
  end

  @doc """
  The host's holds that could wait on a person, as `waiting/2`'s, in every hold, decided ones
  too, oldest first: what the metrics read (F-199). A row opened at its `held_at` (F-202); a
  decided row's `written_at` is when it settled.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "holds.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.holds(db, "laptop")
      []
  """
  @spec holds(db, String.t()) :: [map]
  def holds(db, host) do
    where =
      "host = ?1 AND hold IS NOT NULL AND " <>
        "(event IN ('PermissionRequest', 'PermissionDenied') OR prompt = 'stop_cap') ORDER BY id"

    Store.select(db, "intake_events", @columns, where, [host])
  end

  @doc """
  The host's rows of hook event `event` whose id is past `past`, oldest first: what a reader
  that keeps its place reads next (`Interventions`' prompts, F-194).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "events.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.events(db, "laptop", "UserPromptSubmit", 0)
      []
  """
  @spec events(db, String.t(), String.t(), integer) :: [map]
  def events(db, host, event, past),
    do:
      Store.select(
        db,
        "intake_events",
        @columns,
        "host = ?1 AND event = ?2 AND id > ?3 ORDER BY id",
        [host, event, past]
      )

  @doc """
  The `ConfigChange` posts of `account`'s session `session_id` written after `since` (ms, by
  `written_at`), oldest first, at most `limit` (1 to 200, 50 by default): each `%{id,
  session_id, source, file_path, at}`, `source` and `file_path` as Claude Code posted them
  (`source` `local_settings` for a `.claude/settings.local.json`), or nil when the post had
  none. A post is a session's read-back of a settings file it watches (F-382): it comes once the
  file has been still for 1 s, before the session applies it. `:unread` before a start; a limit
  out of range is refused.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "changes.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.config_changes(db, "laptop", "work", "s1", 0)
      :unread
      iex> CodingAgentFramework.Intake.Table.config_changes(db, "laptop", "work", "s1", 0, 0)
      {:refused, {:bad, :limit}}
  """
  @spec config_changes(db, String.t(), String.t(), String.t(), integer, pos_integer) ::
          :unread | {:ok, [map]} | {:refused, {:bad, :limit | :since}}
  def config_changes(db, host, account, session_id, since, limit \\ 50)

  def config_changes(db, host, account, session_id, since, limit)
      when is_integer(since) and is_integer(limit) and limit in 1..200 do
    with {:ok, _} <- last_read(db, host, account) do
      # By the session's index, its rows in time order; the event narrows them.
      sql =
        "SELECT id, session_id, written_at, " <>
          "CASE WHEN json_valid(data) THEN data ->> 'source' END, " <>
          "CASE WHEN json_valid(data) THEN data ->> 'file_path' END " <>
          "FROM intake_events WHERE host = ?1 AND account = ?2 AND session_id = ?3 " <>
          "AND written_at > ?4 AND event = 'ConfigChange' ORDER BY written_at, id LIMIT ?5"

      {:ok,
       for [id, session, at, source, file] <-
             Store.query(db, sql, [host, account, session_id, since, limit]) do
         %{id: id, session_id: session, source: text(source), file_path: text(file), at: at}
       end}
    end
  end

  def config_changes(_db, _host, _account, _session_id, since, _limit) when not is_integer(since),
    do: {:refused, {:bad, :since}}

  def config_changes(_db, _host, _account, _session_id, _since, _limit),
    do: {:refused, {:bad, :limit}}

  # A field Claude Code posts as text; a post of another shape reads nil, never a guess.
  defp text(value) when is_binary(value), do: value
  defp text(_), do: nil

  @doc """
  The tool calls of `account`'s session `session_id` around a read of its pane (F-1011,
  `Menu.tla`'s Sign), each `{id, menu_hash}`, oldest first. The read began once row `from` was the
  table's last and ended when row `read` was. `posted` are the calls posted past `from`, up to `upto`. `asked` are those posted by `read`
  that had neither run nor ended by `from` (`not_ended/5`): a menu the pane showed is of one of
  them. With nothing posted, `asked` is not read.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "calls.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.calls(db, "laptop", "work", "s1", {4, 5}, 9)
      %{posted: [], asked: []}
  """
  @spec calls(db, String.t(), String.t(), String.t(), {integer, integer}, integer) ::
          %{posted: [{integer, String.t() | nil}], asked: [{integer, String.t() | nil}]}
  def calls(db, host, account, session_id, {from, read}, upto) do
    session = [host, account, session_id]

    of =
      "SELECT e.id, e.menu_hash FROM intake_events e WHERE e.host = ?1 AND e.account = ?2 " <>
        "AND e.session_id = ?3 AND e.event = 'PreToolUse' AND e.id "

    posted = Store.query(db, of <> "> ?4 AND e.id <= ?5 ORDER BY e.id", session ++ [from, upto])

    asked =
      if posted == [],
        do: [],
        else:
          Store.query(
            db,
            turns("?5") <> of <> "<= ?4 AND NOT (#{over("?5")}) ORDER BY e.id",
            session ++ [read, from]
          )

    %{posted: Enum.map(posted, &List.to_tuple/1), asked: Enum.map(asked, &List.to_tuple/1)}
  end

  @doc """
  The calls of `account`'s session `session_id` that had neither run nor ended by row `upto`, of
  every agent and every tool, by id: the row's `id`, `tool_use_id`, `agent` (`"main"`, a subagent's
  id, or nil for a row written before its turn was kept), `tool_name` and `menu_hash`, each nil when
  not known.

  A call that ran posts its `PostToolUse` or `PostToolUseFailure`. One that never ran posts nothing
  more, so another post says that it has ended (`model/tla/Menu.tla`):

    - the `pre_tool_use:` callback denied it, so its menu is never drawn;
    - a press of the framework's refused it at its menu (`refused/5`), before row `upto` was written;
    - a subagent's call: that subagent's `SubagentStop`;
    - the main agent's call: a `Stop` that was not blocked, the `SessionEnd`, or a `PreToolUse` or
      `UserPromptSubmit` of the main agent with another `prompt_id`, when every post stored with
      that id is later than the call.

  A busy store may have a post written after one that came later (F-805). So a post is later than a
  call only when both its row and its arrival are. When the two disagree the call has not ended.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "not_ended.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.not_ended(db, "laptop", "work", "s1", 9)
      []
  """
  @spec not_ended(db, String.t(), String.t(), String.t(), integer) :: [map]
  def not_ended(db, host, account, session_id, upto) do
    for [id, tool_use_id, agent, tool, hash] <-
          Store.query(db, not_ended_statement(), [host, account, session_id, upto]),
        do: %{id: id, tool_use_id: tool_use_id, agent: agent, tool_name: tool, menu_hash: hash}
  end

  @doc """
  Marks the call `tool_use_id` as refused by a press at its menu (`Menu.tla`'s MarkRefused), with the
  id of the newest row, in one statement. False when no such call is stored. The first mark stays.

  The mark counts for a read that began at a later row alone. One under way may have had the menu on
  its pane still (`Menu.tla`'s EndAfter), and an equal call posted since has a later row.
  """
  @spec refused(db, String.t(), String.t(), String.t(), String.t()) :: boolean
  def refused(db, host, account, session_id, tool_use_id) do
    Store.query(
      db,
      "UPDATE intake_events SET refused_after = " <>
        "coalesce(refused_after, (SELECT max(id) FROM intake_events)) " <>
        "WHERE host = ?1 AND account = ?2 AND key = ?3 RETURNING id",
      [host, account, "PreToolUse:#{session_id}:#{tool_use_id}"]
    ) != []
  end

  @doc "The statement `not_ended/5` runs: what a test reads the plan of."
  @spec not_ended_statement() :: String.t()
  def not_ended_statement do
    turns("?4") <>
      "SELECT e.id, substr(e.key, length('PreToolUse:' || e.session_id || ':') + 1), " <>
      "CASE WHEN e.agent_id IS NOT NULL THEN e.agent_id WHEN e.prompt_id IS NOT NULL THEN 'main' END, " <>
      "e.tool_name, e.menu_hash FROM intake_events e WHERE e.host = ?1 AND e.account = ?2 " <>
      "AND e.session_id = ?3 AND e.event = 'PreToolUse' AND e.id <= ?4 " <>
      "AND NOT (#{over("?4")}) ORDER BY e.id"
  end

  @doc """
  What a menu of `account`'s session `session_id` that shows only a part of its text may be of
  (F-1014, `Menu.tla`'s `Tall`). The read of its pane began once row `from` was the table's last and
  ended when row `upto` was: a call counts as ended by `from`, and as posted by `upto`.

    - `calls`, those not ended and, since a request names no call, each one posted since the turn of
      the oldest of these began, by id: the row's `id`, `tool_use_id`, `agent` (nil for the main one), `tool`, `end`
      (`Intake.MenuEnd`) and `ended`, by the rule of `not_ended/5`;
    - `requests`, the `PermissionRequest`s posted since that turn began, by id: `id`, `agent`, `tool`
      and `input`. Claude Code's own have no `tool_use_id`, so their rows name no event and no
      session (F-994), and the ids are read from the post;
    - `all?`, false when there are more than #{@menu_calls} such calls or #{@menu_requests} rows that
      may be such requests on the host, or when one has no tool or input. Then the newest are read.

  With no call open there is nothing to read, and both lists are empty.
  """
  @spec menu_calls(db, String.t(), String.t(), String.t(), {integer, integer}) ::
          %{calls: [map], requests: [map], all?: boolean}
  def menu_calls(db, host, account, session_id, {from, upto}) do
    session = [host, account, session_id]
    sql = menu_calls_statement()

    case Store.query(db, sql, session ++ [upto, @menu_calls + 1, from]) do
      [] ->
        %{calls: [], requests: [], all?: true}

      [[_id, _use_id, _agent, _tool, _end, _ended, low] | _] = rows ->
        posts = Store.query(db, requests_statement(), session ++ [upto, low, @menu_requests + 1])
        requests = for [id, "" <> data] <- posts, do: request(id, JSON.decode!(data))

        %{
          calls: rows |> Enum.take(@menu_calls) |> Enum.reverse() |> Enum.map(&menu_call/1),
          requests: requests |> Enum.reject(&is_nil/1) |> Enum.reverse(),
          all?:
            length(rows) <= @menu_calls and length(posts) <= @menu_requests and
              nil not in requests
        }
    end
  end

  defp menu_call([id, use_id, agent, tool, made, ended, _low]),
    do: %{id: id, tool_use_id: use_id, agent: agent, tool: tool, end: made, ended: ended == 1}

  defp request(id, %{"tool_name" => "" <> tool, "tool_input" => %{} = input} = post) do
    agent = with "" <- post["agent_id"], do: nil
    %{id: id, agent: agent, tool: tool, input: input}
  end

  defp request(_id, _post), do: nil

  @doc "The first statement `menu_calls/5` runs: what a test reads the plan of."
  @spec menu_calls_statement() :: String.t()
  def menu_calls_statement do
    calls =
      "FROM intake_events e WHERE e.host = ?1 AND e.account = ?2 AND e.session_id = ?3 " <>
        "AND e.event = 'PreToolUse' AND e.id <= ?4 "

    first =
      "SELECT min(f.id) FROM intake_events f WHERE f.host = ?1 AND f.account = ?2 " <>
        "AND f.session_id = ?3 AND f.prompt_id = e.prompt_id"

    turns("?6") <>
      ", low AS MATERIALIZED (SELECT min(coalesce((#{first}), e.id)) AS id #{calls}" <>
      "AND NOT (#{over("?6")})) " <>
      "SELECT e.id, substr(e.key, length('PreToolUse:' || e.session_id || ':') + 1), " <>
      "e.agent_id, e.tool_name, e.menu_end, " <>
      "CASE WHEN #{over("?6")} THEN 1 ELSE 0 END, (SELECT id FROM low) #{calls}" <>
      "AND e.id >= (SELECT id FROM low) ORDER BY e.id DESC LIMIT ?5"
  end

  @doc "The second statement `menu_calls/5` runs: what a test reads the plan of."
  @spec requests_statement() :: String.t()
  def requests_statement do
    own =
      "CASE WHEN json_valid(data) THEN json_extract(data, '$.session_id') = ?3 " <>
        "AND json_extract(data, '$.hook_event_name') = 'PermissionRequest' END"

    rows = fn event ->
      "SELECT * FROM (SELECT id, account, data FROM intake_events WHERE host = ?1 " <>
        "AND event #{event} AND id > ?5 AND id <= ?4 ORDER BY id DESC LIMIT ?6)"
    end

    "SELECT id, CASE WHEN account = ?2 AND #{own} THEN data END FROM " <>
      "(#{rows.("IS NULL")} UNION ALL #{rows.("= 'PermissionRequest'")}) ORDER BY id DESC LIMIT ?6"
  end

  # What ends the main agent's calls by row `upto`, read once for the whole statement: a session has
  # far fewer turns than calls. `turns` are those the main agent posted a call or prompt in, each
  # with its first post's row and arrival. `ends` are the posts that end a turn, but for a `Stop`
  # that is held or was blocked. The statement's first three parameters are the session.
  defp turns(upto) do
    session = "host = ?1 AND account = ?2 AND session_id = ?3"

    "WITH turns AS MATERIALIZED (SELECT * FROM (" <>
      "SELECT f.prompt_id AS prompt_id, min(f.id) AS id, min(#{arrived("f")}) AS at " <>
      "FROM intake_events f WHERE #{session} AND f.prompt_id IS NOT NULL GROUP BY f.prompt_id) t " <>
      "WHERE EXISTS (SELECT 1 FROM intake_events d WHERE #{session} " <>
      "AND d.prompt_id = t.prompt_id AND d.event IN ('PreToolUse', 'UserPromptSubmit') " <>
      "AND d.agent_id IS NULL AND d.id <= #{upto} AND #{known("d")})), " <>
      "ends AS MATERIALIZED (SELECT d.id AS id, #{arrived("d")} AS at FROM intake_events d " <>
      "WHERE #{session} AND d.event IN ('Stop', 'SessionEnd') AND d.id <= #{upto} " <>
      "AND #{known("d")} AND (d.hold IS NULL OR (d.hold IN " <>
      "('answered', 'expired', 'passed', 'lost', 'unknown') AND " <>
      "instr(coalesce(d.decision, ''), '\"decision\":\"block\"') = 0))) "
  end

  # Whether call `e` ran or ended by row `upto`: the one definition of it, for every read, in a
  # statement that begins with `turns/1`.
  defp over(upto) do
    # A call's rows share the end of their key, `:<session>:<tool_use_id>` (`Intake.Event`).
    ran =
      "SELECT 1 FROM intake_events d WHERE d.host = e.host AND d.account = e.account AND " <>
        "d.key IN ('PostToolUse' || substr(e.key, 11), " <>
        "'PostToolUseFailure' || substr(e.key, 11)) AND d.id <= #{upto}"

    subagent =
      "SELECT 1 FROM intake_events d WHERE d.host = e.host AND d.account = e.account AND " <>
        "d.key = 'SubagentStop:' || e.session_id || ':' || e.agent_id AND " <> later("d", upto)

    turn =
      "SELECT 1 FROM ends t WHERE t.id > e.id AND t.at > #{arrived("e")}"

    next =
      "SELECT 1 FROM turns t WHERE t.prompt_id <> e.prompt_id AND t.id > e.id " <>
        "AND t.at > #{arrived("e")}"

    "EXISTS (#{ran}) " <>
      "OR (e.hold = 'answered' AND #{@denies}) " <>
      "OR (e.refused_after IS NOT NULL AND e.refused_after < #{upto}) " <>
      "OR (e.agent_id IS NOT NULL AND EXISTS (#{subagent})) " <>
      "OR (e.agent_id IS NULL AND e.prompt_id IS NOT NULL AND " <>
      "(EXISTS (#{turn}) OR EXISTS (#{next})))"
  end

  @doc """
  Whether the call of `entry` (`Intake.OwedCalls`), which has no row, has ended by row `upto`: by the
  same rule as `not_ended/5`. Its place is the table's last row when its post came.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "entry_over.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> row = %{event: "PreToolUse", session_id: "s", key: "PreToolUse:s:t", prompt_id: "p"}
      iex> entry = CodingAgentFramework.Intake.OwedCalls.entry("work", row, 5, 0)
      iex> CodingAgentFramework.Intake.Table.entry_over?(db, "laptop", entry, 9)
      false
  """
  @spec entry_over?(db, String.t(), OwedCalls.entry(), integer) :: boolean
  def entry_over?(db, host, entry, upto) do
    call =
      "SELECT ?1 AS host, ?2 AS account, ?3 AS session_id, ?4 AS key, ?5 AS agent_id, " <>
        "?6 AS prompt_id, ?7 AS id, ?8 AS held_at, NULL AS written_at, NULL AS hold, " <>
        "NULL AS decision, NULL AS refused_after"

    of = for field <- ~w(account session key agent prompt after at), do: entry[field]

    sql = turns("?9") <> "SELECT 1 FROM (#{call}) e WHERE #{over("?9")}"
    Store.query(db, sql, [host | of] ++ [upto]) != []
  end

  @doc "Whether `account`'s row with this key is in the table."
  @spec stored?(db, String.t(), String.t(), String.t()) :: boolean
  def stored?(db, host, account, key) do
    sql = "SELECT 1 FROM intake_events WHERE host = ?1 AND account = ?2 AND key = ?3"
    Store.query(db, sql, [host, account, key]) != []
  end

  # Whether row `t` came after call `e`, by row `upto`: stored after it, and arrived after it. A row
  # held before `held_at` was kept has lost its arrival, so it is after nothing.
  defp later(t, upto) do
    "#{t}.id > e.id AND #{t}.id <= #{upto} AND #{arrived(t)} > #{arrived("e")} AND #{known(t)}"
  end

  # Whether row `t`'s arrival is known.
  defp known(t), do: "(#{t}.hold IS NULL OR #{t}.held_at IS NOT NULL)"

  # When row `t`'s post reached `Intake`, also when a busy store had its row written later: a held
  # row's `written_at` moves as its hold ends, its `held_at` does not.
  defp arrived(t), do: "coalesce(#{t}.held_at, #{t}.written_at)"

  @doc "The rows with these ids; an id with no row is absent."
  @spec rows_by_id(db, [integer]) :: [map]
  def rows_by_id(db, ids), do: Store.rows_by_id(db, "intake_events", @columns, ids)

  @doc """
  The input of each held call of `ids`, the ids as an answer names them: `{id, input}`, `input` nil for one
  whose row or input is not there (F-1050).

      Table.inputs(db, ["41"])
      #=> [{"41", %{"command" => "ls"}}]
  """
  @spec inputs(db, [String.t()]) :: [{String.t(), term}]
  def inputs(_db, []), do: []

  def inputs(db, ids) do
    rows = Map.new(rows_by_id(db, Enum.map(ids, &String.to_integer/1)), &{&1.id, &1.data})

    for id <- ids do
      data = rows[String.to_integer(id)]

      case is_binary(data) && JSON.decode(data) do
        {:ok, %{"tool_input" => input}} -> {id, input}
        _ -> {id, nil}
      end
    end
  end

  @doc """
  The calls of `account`'s session `session_id`, of these `tool_use_ids`, that a hold of ours
  refused (F-381): a `PreToolUse` row whose decision is the app's `deny`, or a
  `PermissionRequest` row whose decision is a `deny` an answer gave. The decision is the row's
  from `deciding` on, written before the response goes (`Hold.tla`), so before Claude Code can
  write the call's result. Answers the ids, by the row's key.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "denied.db")
      iex> {:ok, db} = CodingAgentFramework.Intake.Table.open(path)
      iex> CodingAgentFramework.Intake.Table.denied(db, "laptop", "work", "s1", ["tu-1"])
      MapSet.new()
  """
  @spec denied(db, String.t(), String.t(), String.t(), [String.t()]) :: MapSet.t(String.t())
  def denied(_db, _host, _account, _session_id, []), do: MapSet.new()

  def denied(db, host, account, session_id, tool_use_ids) do
    ids =
      for id <- tool_use_ids,
          e <- ~w(PreToolUse PermissionRequest),
          into: %{},
          do: {"#{e}:#{session_id}:#{id}", id}

    keys = Map.keys(ids)

    sql =
      "SELECT key FROM intake_events e WHERE host = ?1 AND account = ?2 AND " <>
        "key IN (#{Store.marks(length(keys), 3)}) AND decision IS NOT NULL AND #{@denies}"

    for [key] <- Store.query(db, sql, [host, account | keys]),
        into: MapSet.new(),
        do: ids[key]
  end
end
