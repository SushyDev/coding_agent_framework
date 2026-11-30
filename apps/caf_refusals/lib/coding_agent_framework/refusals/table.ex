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
  """
  @columns ~w(refusal_id account session_id tool_use_id agent subagent tool_name tool_input
              tool_input_cut reason kind at)a

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path` with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema)

  @doc """
  Writes each row not yet written, in one transaction. Answers the `refusal_id`s it wrote that
  are not the framework's own, the ones a reader is told of.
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
    |> Enum.map(&%{&1 | tool_input_cut: &1.tool_input_cut && &1.tool_input_cut == 1})
  end
end
