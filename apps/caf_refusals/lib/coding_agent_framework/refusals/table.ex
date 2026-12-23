defmodule CodingAgentFramework.Refusals.Table do
  @moduledoc """
  `refusals`: one row per tool call Claude Code's permission check refused, keyed by `{host,
  refusal_id}` (F-381). `CodingAgentFramework.Refusals` is its one writer; this module is its
  SQL.

  A row is written once and never changed. Its `own` is 1 for a call a hold of the framework's
  refused (its `PreToolUse` deny, or a `PermissionRequest` answered deny): kept, so a fold read
  again from its file's start after `Intake` pruned that hold's row finds the call known, and
  never read as a refusal. `at` is the refusal's time from the transcript, or the row's own
  when the line had none.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "refusals.db")
      iex> {:ok, db} = CodingAgentFramework.Refusals.Table.open(path)
      iex> CodingAgentFramework.Refusals.Table.newest(db, "laptop", 50, nil)
      []
  """

  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS refusals (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, refusal_id TEXT NOT NULL,
    account TEXT NOT NULL, session_id TEXT NOT NULL, tool_use_id TEXT NOT NULL, agent TEXT,
    subagent TEXT, tool_name TEXT, tool_input TEXT, tool_input_cut INTEGER, reason TEXT,
    kind TEXT NOT NULL, at INTEGER NOT NULL, own INTEGER NOT NULL, written_at INTEGER NOT NULL,
    UNIQUE (host, refusal_id));
  CREATE INDEX IF NOT EXISTS refusals_newest ON refusals (host, own, at, id);
  CREATE INDEX IF NOT EXISTS refusals_agent ON refusals (host, agent, own, at, id);
  CREATE TABLE IF NOT EXISTS allowed (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, agent TEXT NOT NULL, account TEXT NOT NULL,
    session_id TEXT NOT NULL, cwd TEXT NOT NULL, file_path TEXT NOT NULL, rule TEXT NOT NULL,
    refusal_id TEXT NOT NULL, tool_name TEXT NOT NULL, tool_input TEXT, by TEXT NOT NULL,
    at INTEGER NOT NULL, deadline INTEGER NOT NULL, state TEXT NOT NULL, act INTEGER,
    read_at INTEGER, removed_at INTEGER, removed_by TEXT, remove_act INTEGER,
    remove_state TEXT, remove_deadline INTEGER);
  CREATE INDEX IF NOT EXISTS allowed_newest ON allowed (host, at, id);
  CREATE INDEX IF NOT EXISTS allowed_agent ON allowed (host, agent, at, id);
  """
  @allowed ~w(id host agent account session_id cwd file_path rule refusal_id tool_name tool_input
              by at deadline state act read_at removed_at removed_by remove_act remove_state
              remove_deadline hold)a
  @columns ~w(refusal_id account session_id tool_use_id agent subagent tool_name tool_input
              tool_input_cut reason kind at)a

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path` with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: [allowed: ["hold INTEGER"]])

  @written "SELECT refusal_id FROM refusals WHERE host = ?1 AND " <>
             "refusal_id IN (SELECT value FROM json_each(?2))"

  @doc """
  Which of `refusal_ids` are written for `host`, the framework's own too (F-826). One plain
  read, which takes no write lock: one lookup per id by the `(host, refusal_id)` key, the ids
  bound as one JSON array, so any number fits in the statement.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "written.db")
      iex> {:ok, db} = CodingAgentFramework.Refusals.Table.open(path)
      iex> CodingAgentFramework.Refusals.Table.written(db, "laptop", ["refusal:work:s1:tu-1"])
      MapSet.new()
  """
  @spec written(db, String.t(), [String.t()]) :: MapSet.t(String.t())
  def written(_db, _host, []), do: MapSet.new()

  def written(db, host, refusal_ids) do
    for [id] <- Store.query(db, @written, [host, JSON.encode!(refusal_ids)]),
        into: MapSet.new(),
        do: id
  end

  @doc "`written/3`'s statement, so a test reads its plan."
  @spec written_statement() :: String.t()
  def written_statement, do: @written

  @doc """
  Writes each row not yet written, in one transaction. Answers the `refusal_id`s it wrote that
  are not the framework's own, the ones a reader is told of. A row another writer wrote first
  is left as it is (`ON CONFLICT DO NOTHING`), so two reads of one refusal write it once.
  """
  @spec add(db, String.t(), [map], integer) :: [String.t()]
  def add(db, host, rows, now) do
    Store.transaction(db, fn ->
      for row <- rows,
          fields = [{:host, host} | fields(row, now)],
          [[id, 0]] <-
            [
              Store.insert(
                db,
                "refusals",
                fields,
                "ON CONFLICT DO NOTHING RETURNING refusal_id, own"
              )
            ],
          do: id
    end)
  end

  defp fields(row, now) do
    [
      refusal_id: row.refusal_id,
      account: row.account,
      session_id: row.session_id,
      tool_use_id: row.tool_use_id,
      agent: row.agent,
      subagent: row.subagent,
      tool_name: row.tool_name,
      tool_input: row.tool_input,
      tool_input_cut: flag(row.tool_input_cut),
      reason: row.reason,
      kind: row.kind,
      at: row.at || now,
      own: flag(row.own),
      written_at: now
    ]
  end

  defp flag(nil), do: nil
  defp flag(true), do: 1
  defp flag(false), do: 0

  @doc """
  The host's refusals, newest first, at most `limit`, not the framework's own; with `agent`
  (`{name, account, session_id}`) only that agent's: the rows written with its name, and those
  of its current session written with none.
  """
  @spec newest(db, String.t(), pos_integer, nil | {String.t(), term, term}) :: [map]
  def newest(db, host, limit, agent) do
    {where, args} =
      case agent do
        nil ->
          {"host = ?1 AND own = 0", [host, limit]}

        {name, account, session} ->
          {"host = ?1 AND own = 0 AND (agent = ?3 OR " <>
             "(agent IS NULL AND account = ?4 AND session_id = ?5))",
           [host, limit, name, account, session]}
      end

    db
    |> Store.select("refusals", @columns, where <> " ORDER BY at DESC, id DESC LIMIT ?2", args)
    |> Enum.map(&cut/1)
  end

  defp cut(row), do: %{row | tool_input_cut: row.tool_input_cut && row.tool_input_cut == 1}

  @doc "The host's refusal `refusal_id`, the framework's own too (with `own`), or nil."
  @spec get(db, String.t(), String.t()) :: map | nil
  def get(db, host, refusal_id) do
    case Store.select(db, "refusals", [:own | @columns], "host = ?1 AND refusal_id = ?2", [
           host,
           refusal_id
         ]) do
      [row] -> %{cut(row) | own: row.own == 1}
      [] -> nil
    end
  end

  @doc """
  `allowed`: one row per rule the operator's allow wrote (F-385, `Allow.tla`), never deleted.
  `state` is the allow act's: `waiting` once written, `ok` once read back and the notice
  stored, `unknown` at its deadline with no read-back. `hold` is the `Intake` row of a held
  classifier's denial the rule was written for (F-490d): its read-back answers that hold
  `retry`, in place of the notice. A removal sets `removed_at`,
  `removed_by`, `remove_act` and `remove_state` (the same three states). Answers the new id.
  """
  @spec add_allowed(db, map) :: integer
  def add_allowed(db, row) do
    fields = for key <- @allowed, key != :id, do: {key, Map.get(row, key)}
    [[id]] = Store.insert(db, "allowed", fields, "RETURNING id")
    id
  end

  @doc "Writes `fields` on allowed row `id`."
  @spec update_allowed(db, integer, keyword) :: :ok
  def update_allowed(db, id, fields), do: Store.update(db, "allowed", id, fields)

  @doc "Allowed row `id` of `host`, or nil."
  @spec allowed(db, String.t(), integer) :: map | nil
  def allowed(db, host, id) do
    case Store.select(db, "allowed", @allowed, "host = ?1 AND id = ?2", [host, id]) do
      [row] -> row
      [] -> nil
    end
  end

  @doc """
  The host's allowed rows, newest first, at most `limit`, with `agent` only that agent's;
  `limit` nil reads every one (the writer's own reads).
  """
  @spec allowed_rows(db, String.t(), pos_integer | nil, String.t() | nil) :: [map]
  def allowed_rows(db, host, limit, agent) do
    {where, args} =
      if agent, do: {"host = ?1 AND agent = ?2", [host, agent]}, else: {"host = ?1", [host]}

    tail = if limit, do: " LIMIT #{limit}", else: ""
    Store.select(db, "allowed", @allowed, where <> " ORDER BY at DESC, id DESC" <> tail, args)
  end
end
