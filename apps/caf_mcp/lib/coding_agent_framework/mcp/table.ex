defmodule CodingAgentFramework.MCP.Table do
  @moduledoc """
  `MCP`'s two tables, which `CodingAgentFramework.MCP` alone writes.

  - `mcp_tokens`: one row per agent, the SHA-256 of its token. Only the hash is kept, so the
    file never holds a token a reader could use; a new token for an agent replaces the old.
  - `mcp_calls`: one row per tool call, written `called` with its caller, tool and arguments
    before it acts, then `answered` with its outcome. A row still `called` when `MCP` starts is
    marked `cut` (`cut/2`): a restart ended its call, and what it did is unknown. A call that
    answered at once is `later` (F-709) until its outcome's message is stored; `MCP` sends each
    row still `later` at its start the outcome unknown (`laters/1`).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.MCP.Table.open(path)
      iex> CodingAgentFramework.MCP.Table.agent(db, "no-such-token")
      nil
  """

  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS mcp_tokens (agent TEXT PRIMARY KEY, hash BLOB NOT NULL UNIQUE);
  CREATE TABLE IF NOT EXISTS mcp_calls (
    id INTEGER PRIMARY KEY AUTOINCREMENT, agent TEXT NOT NULL, tool TEXT NOT NULL,
    args TEXT NOT NULL, state TEXT NOT NULL, outcome TEXT, called_at INTEGER NOT NULL,
    answered_at INTEGER);
  """

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path`."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema)

  @doc """
  The highest call id written so far, 0 for none: a start reads it before its first call, so
  every row at or below it is an earlier start's (F-810).
  """
  @spec last(db) :: non_neg_integer
  def last(db) do
    [[id]] = Store.query(db, "SELECT COALESCE(MAX(id), 0) FROM mcp_calls", [])
    id
  end

  @doc "Marks `cut` each row still `called` whose id is at or below `last`: its start ended."
  @spec cut(db, non_neg_integer) :: :ok
  def cut(db, last) do
    Store.query(db, "UPDATE mcp_calls SET state = 'cut' WHERE state = 'called' AND id <= ?1", [
      last
    ])

    :ok
  end

  @doc "Keeps `token`'s hash as `agent`'s, in place of any earlier one."
  @spec put_token(db, String.t(), String.t()) :: :ok
  def put_token(db, agent, token) do
    Store.query(db, "INSERT OR REPLACE INTO mcp_tokens (agent, hash) VALUES (?1, ?2)", [
      agent,
      {:blob, hash(token)}
    ])

    :ok
  end

  @doc "The agent whose token is `token`, or nil."
  @spec agent(db, String.t()) :: String.t() | nil
  def agent(db, token) do
    case Store.query(db, "SELECT agent FROM mcp_tokens WHERE hash = ?1", [{:blob, hash(token)}]) do
      [[agent]] -> agent
      [] -> nil
    end
  end

  @doc "Writes a call's row `called` and answers its id."
  @spec called(db, String.t(), String.t(), String.t()) :: integer
  def called(db, agent, tool, args) do
    [[id]] =
      Store.query(
        db,
        "INSERT INTO mcp_calls (agent, tool, args, state, called_at) VALUES (?1, ?2, ?3, 'called', ?4) RETURNING id",
        [agent, tool, args, now()]
      )

    id
  end

  @doc "Writes the outcome of call `id`."
  @spec answered(db, integer, String.t()) :: :ok
  def answered(db, id, outcome) do
    Store.query(
      db,
      "UPDATE mcp_calls SET state = 'answered', outcome = ?2, answered_at = ?3 WHERE id = ?1",
      [id, outcome, now()]
    )

    :ok
  end

  @doc """
  Writes call `id` `later` with its early answer (F-709): it answered at once, and its outcome
  is owed as a message. Only a row still `called` moves, so an outcome written first stays.
  """
  @spec later(db, integer, String.t()) :: :ok
  def later(db, id, answer) do
    Store.query(
      db,
      "UPDATE mcp_calls SET state = 'later', outcome = ?2, answered_at = ?3 WHERE id = ?1 AND state = 'called'",
      [id, answer, now()]
    )

    :ok
  end

  @doc "The calls still `later`, oldest first: each one's id, agent and tool."
  @spec laters(db) :: [%{id: integer, agent: String.t(), tool: String.t()}]
  def laters(db) do
    for [id, agent, tool] <-
          Store.query(
            db,
            "SELECT id, agent, tool FROM mcp_calls WHERE state = 'later' ORDER BY id",
            []
          ),
        do: %{id: id, agent: agent, tool: tool}
  end

  @doc "Every call's row, oldest first, for a view or a test."
  @spec calls(db) :: [map]
  def calls(db) do
    for [id, agent, tool, args, state, outcome] <-
          Store.query(
            db,
            "SELECT id, agent, tool, args, state, outcome FROM mcp_calls ORDER BY id",
            []
          ),
        do: %{id: id, agent: agent, tool: tool, args: args, state: state, outcome: outcome}
  end

  defp hash(token), do: :crypto.hash(:sha256, token)
  defp now, do: System.system_time(:millisecond)
end
