defmodule CodingAgentFramework.Backgrounds.Table do
  @moduledoc """
  `backgrounds`: one row per background command of a host's sessions, keyed by its session and
  Claude Code's task id, which `CodingAgentFramework.Backgrounds` alone writes
  (`model/tla/BackgroundOwner.tla`'s `owner`, `noted` and `woke`, durable).

  `agent` is the agent's name, so a row outlives its session. `owner` is the `agent_id` of the
  subagent that started the command, nil for the session itself, and `owner_type` its type.
  `kind` is `bash` or `monitor`, and `output` the file a `bash` command writes to. `pid` and
  `proc_start` are the command's process, or `unread` says why none is known: `monitor`,
  `not_read` (no read yet), `no_output` (its call named no output file), `not_found` (no process has the output file as its stdout), `many`
  or `no_lsof` (a host with neither `/proc` nor `lsof`). None of them says that it ended. `session_pid` and `session_start` are the session's
  process. `boot` is when the host had started as `pid` was read, and `cancels_run` whether a
  `caf-run` client ran below it at the last look (1 or 0).

  `stop` is where its last stop is: `asked`, `termed` (TERM was sent to all), `killed` (KILL was,
  `stop_round` times), then `stopped`, `gone` or `unknown`. Of a cut it is `stilling` (each process
  may be stopped where it stands) and then `cut` (all were, and it is to be ended). `stop_by` asked it at `stop_at`.
  `stop_found` is what it found and stored before it signaled (`Backgrounds.Stop.stored/1`).

  `parked_at` is when the owner last ended its turn, nil while it works. `noted` and
  `woke` are when the agent was told of the park, and woken for it. Times are wall-clock ms.

  `found` is `call` for a row its call's hook made (nil in rows from before the column), or
  `listed` for one a `Stop` listed first, whose `started_at` is when it was listed. `left_at` is
  when its session's process was first read gone while it ran, or when the row was made, if an
  earlier process of the session posted its hook. `own_told` is when the agent was
  told that such a command counts as the session's own.

  `named` is how often it was named, last at `named_at`, nil before the first. `kept_until` is when
  its last keep ends, asked by `kept_by` for `kept_why`.

  `run` is what the last look read of the runs its `caf-run` clients asked for: `open`, `unread`
  (no answer), `over`, or nil while none was ever read open or unread. `run_at` is when that last
  changed, from which its bound counts (`BackgroundOwner.tla`'s `row` and `base`).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "backgrounds.db")
      iex> {:ok, db} = CodingAgentFramework.Backgrounds.Table.open(path)
      iex> alias CodingAgentFramework.Backgrounds.Table
      iex> row = %{host: "laptop", agent: "app-main", session: "s1", task: "b1", kind: "bash",
      ...>   started_at: 5}
      iex> {Table.add(db, row), Table.add(db, row)}
      {1, nil}
      iex> [%{id: 1, task: "b1", owner: nil, ended_at: nil}] = Table.open_rows(db, "laptop")
      iex> Table.update(db, 1, ended_at: 9)
      iex> Table.open_rows(db, "laptop")
      []
  """

  alias CodingAgentFramework.Store

  @columns ~w(id host agent session task owner owner_type tool_use_id kind command output pid
              proc_start unread session_pid session_start started_at parked_at noted woke
              ended_at boot cancels_run stop stop_by stop_at stop_round stop_found found left_at
              own_told named named_at kept_until kept_by kept_why run run_at)a
  @added [
    backgrounds: [
      "boot TEXT",
      "cancels_run INTEGER",
      "stop TEXT",
      "stop_by TEXT",
      "stop_at INTEGER",
      "stop_round INTEGER",
      "stop_found TEXT",
      "found TEXT",
      "left_at INTEGER",
      "own_told INTEGER",
      "named INTEGER",
      "named_at INTEGER",
      "kept_until INTEGER",
      "kept_by TEXT",
      "kept_why TEXT",
      "run TEXT",
      "run_at INTEGER"
    ]
  ]
  @schema """
  CREATE TABLE IF NOT EXISTS backgrounds (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, agent TEXT NOT NULL, session TEXT NOT NULL,
    task TEXT NOT NULL, owner TEXT, owner_type TEXT, tool_use_id TEXT, kind TEXT NOT NULL,
    command TEXT, output TEXT, pid INTEGER, proc_start TEXT, unread TEXT, session_pid INTEGER,
    session_start TEXT, started_at INTEGER NOT NULL, parked_at INTEGER, noted INTEGER,
    woke INTEGER, ended_at INTEGER, UNIQUE (host, session, task));
  CREATE INDEX IF NOT EXISTS backgrounds_ended ON backgrounds (host, ended_at);
  """

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path`, with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc "Writes a new row and answers its id, or nil when its session's task has one already."
  @spec add(db, map) :: pos_integer | nil
  def add(db, row) do
    fields = for c <- @columns, c != :id, do: {c, Map.get(row, c)}

    case Store.insert(db, "backgrounds", fields, "ON CONFLICT DO NOTHING RETURNING id") do
      [[id]] -> id
      [] -> nil
    end
  end

  @doc "The host's rows of commands not known to have ended, oldest first."
  @spec open_rows(db, String.t()) :: [map]
  def open_rows(db, host) do
    where = "host = ?1 AND ended_at IS NULL ORDER BY id"
    Store.select(db, "backgrounds", @columns, where, [host])
  end

  @doc "The rows of a session's commands, ended ones too."
  @spec session_rows(db, String.t(), String.t()) :: [map]
  def session_rows(db, host, session),
    do: Store.select(db, "backgrounds", @columns, "host = ?1 AND session = ?2", [host, session])

  @doc "Sets `fields` on row `id`."
  @spec update(db, pos_integer, keyword) :: :ok
  def update(db, id, fields), do: Store.update(db, "backgrounds", id, fields)

  @doc "Deletes the host's rows whose command ended before `before`."
  @spec prune(db, String.t(), integer) :: :ok
  def prune(db, host, before) do
    Store.query(db, "DELETE FROM backgrounds WHERE host = ?1 AND ended_at < ?2", [host, before])
    :ok
  end
end
