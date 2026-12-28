defmodule CodingAgentFramework.MCP.Table do
  @moduledoc """
  `MCP`'s two tables, which `CodingAgentFramework.MCP` alone writes.

  - `mcp_tokens`: one row per agent, the SHA-256 of its token. Only the hash is kept, so the
    file never holds a token a reader could use; a new token for an agent replaces the old. Its
    `past` is the start that the agent's row named when the token was given, 0 for no row (F-988).
    It is nil in a row written before F-988.
  - `mcp_calls`: one row per tool call, written `called` with its caller, tool and arguments
    before it acts, then `answered` with its outcome. A row still `called` when `MCP` starts is
    marked `cut` (`cut/2`): a restart ended its call, and what it did is unknown. A call that
    answered at once is `later` (F-709) until its outcome's message is stored, so its agent is owed
    that message for as long (`laters/2`, F-983). `MCP` sends each row still `later` at its start
    the outcome unknown (`laters/1`). Its `client` is what the endpoint read of the caller's
    connection just before the act (F-853): `waiting`, `gone: closed`, `gone: reset`, or
    `unknown: ` and why. It is nil for a call with no connection
    (the operator's) and for a row written before F-853. Its `key` is the id of a call that an agent on
    another host made (F-891), unique for the agent, and nil for any other. So its row is written once.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.MCP.Table.open(path)
      iex> CodingAgentFramework.MCP.Table.agent(db, "no-such-token")
      nil
  """

  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS mcp_tokens (agent TEXT PRIMARY KEY, hash BLOB NOT NULL UNIQUE,
    start TEXT, past INTEGER);
  CREATE TABLE IF NOT EXISTS mcp_calls (
    id INTEGER PRIMARY KEY AUTOINCREMENT, agent TEXT NOT NULL, tool TEXT NOT NULL,
    args TEXT NOT NULL, state TEXT NOT NULL, outcome TEXT, called_at INTEGER NOT NULL,
    answered_at INTEGER, client TEXT, key TEXT);
  """

  # F-853, F-891 and F-988: a file made before them gains their columns.
  @added [mcp_calls: ["client TEXT", "key TEXT"], mcp_tokens: ["start TEXT", "past INTEGER"]]
  @indexes """
  CREATE UNIQUE INDEX IF NOT EXISTS mcp_calls_key ON mcp_calls (agent, key) WHERE key IS NOT NULL;
  CREATE INDEX IF NOT EXISTS mcp_calls_later ON mcp_calls (agent, id) WHERE state = 'later';
  """

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path`."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added, then: @indexes)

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

  @doc """
  Keeps `token`'s hash as `agent`'s, in place of any earlier one, the start it is for, and `past`, the
  start that the agent's row names now.
  """
  @spec put_token(db, String.t(), String.t(), String.t() | nil, integer) :: :ok
  def put_token(db, agent, token, start, past) do
    sql = "INSERT OR REPLACE INTO mcp_tokens (agent, hash, start, past) VALUES (?1, ?2, ?3, ?4)"
    Store.query(db, sql, [agent, {:blob, hash(token)}, start, past])

    :ok
  end

  @doc "Marks that `agent`'s token was given again, while its row names the start `past`."
  @spec given_again(db, String.t(), integer) :: :ok
  def given_again(db, agent, past) do
    Store.query(db, "UPDATE mcp_tokens SET past = ?2 WHERE agent = ?1", [agent, past])
    :ok
  end

  @doc """
  Removes, in one commit, the token of each `{agent, began}`, unless it was given while the agent's row named
  the start `began`, as it does now: then it is that of a later start. One with no `past` goes. Answers the
  agents that have no token now, also those that had none.
  """
  @spec drop_tokens(db, [{String.t(), integer}]) :: [String.t()]
  def drop_tokens(_db, []), do: []

  def drop_tokens(db, over) do
    drop = "DELETE FROM mcp_tokens WHERE agent = ?1 AND past IS NOT ?2"
    kept = "SELECT 1 FROM mcp_tokens WHERE agent = ?1"

    Store.transaction(db, fn ->
      for {agent, began} <- over,
          _ = Store.query(db, drop, [agent, began]),
          Store.query(db, kept, [agent]) == [],
          do: agent
    end)
  end

  @doc "The agents that have a token."
  @spec token_agents(db) :: [String.t()]
  def token_agents(db),
    do: for([agent] <- Store.query(db, "SELECT agent FROM mcp_tokens", []), do: agent)

  @doc "The start that `agent`'s token is for, or nil."
  @spec started(db, String.t()) :: String.t() | nil
  def started(db, agent) do
    case Store.query(db, "SELECT start FROM mcp_tokens WHERE agent = ?1", [agent]) do
      [[start]] -> start
      [] -> nil
    end
  end

  @doc "The agent whose token is `token`, or nil."
  @spec agent(db, String.t()) :: String.t() | nil
  def agent(db, token) do
    case Store.query(db, "SELECT agent FROM mcp_tokens WHERE hash = ?1", [{:blob, hash(token)}]) do
      [[agent]] -> agent
      [] -> nil
    end
  end

  @doc """
  Writes a call's row `called` and answers its id. For a `key` that the agent has a row of already, it
  writes nothing and answers `{:had, state, outcome}` of that row.
  """
  @spec called(db, String.t(), String.t(), String.t(), String.t() | nil) ::
          integer | {:had, String.t(), String.t() | nil}
  def called(db, agent, tool, args, key \\ nil) do
    sql =
      "INSERT INTO mcp_calls (agent, tool, args, state, called_at, key) " <>
        "VALUES (?1, ?2, ?3, 'called', ?4, ?5) ON CONFLICT DO NOTHING RETURNING id"

    case Store.query(db, sql, [agent, tool, args, now(), key]) do
      [[id]] ->
        id

      [] ->
        sql = "SELECT state, outcome FROM mcp_calls WHERE agent = ?1 AND key = ?2"
        [[state, outcome]] = Store.query(db, sql, [agent, key])
        {:had, state, outcome}
    end
  end

  @doc """
  Writes the outcome of call `id`, and its `client` unless that is nil. A later call's outcome
  keeps what its early answer wrote there.
  """
  @spec answered(db, integer, String.t(), String.t() | nil) :: :ok
  def answered(db, id, outcome, client) do
    Store.query(
      db,
      "UPDATE mcp_calls SET state = 'answered', outcome = ?2, answered_at = ?3, " <>
        "client = COALESCE(?4, client) WHERE id = ?1",
      [id, outcome, now(), client]
    )

    :ok
  end

  @doc """
  Writes call `id` `later` with its early answer (F-709): it answered at once, and its outcome
  is owed as a message. Only a row still `called` moves, so an outcome written first stays.
  """
  @spec later(db, integer, String.t(), String.t() | nil) :: :ok
  def later(db, id, answer, client) do
    Store.query(
      db,
      "UPDATE mcp_calls SET state = 'later', outcome = ?2, answered_at = ?3, client = ?4 " <>
        "WHERE id = ?1 AND state = 'called'",
      [id, answer, now(), client]
    )

    :ok
  end

  @doc "The calls still `later`, oldest first: each one's id, agent, tool and `name`, the id its agent knows."
  @spec laters(db) :: [
          %{id: integer, agent: String.t(), tool: String.t(), name: integer | String.t()}
        ]
  def laters(db) do
    for [id, agent, tool, key] <-
          Store.query(
            db,
            "SELECT id, agent, tool, key FROM mcp_calls WHERE state = 'later' ORDER BY id",
            []
          ),
        do: %{id: id, agent: agent, tool: tool, name: key || id}
  end

  @doc "The calls of `agent` still `later`, oldest first, by the ids that it knows them by (F-983)."
  @spec laters(db, String.t()) :: [integer | String.t()]
  def laters(db, agent) do
    sql = "SELECT id, key FROM mcp_calls WHERE agent = ?1 AND state = 'later' ORDER BY id"
    for [id, key] <- Store.query(db, sql, [agent]), do: key || id
  end

  @doc "Every call's row, oldest first, for a view or a test."
  @spec calls(db) :: [map]
  def calls(db) do
    sql = "SELECT id, agent, tool, args, state, outcome, client FROM mcp_calls ORDER BY id"

    for [id, agent, tool, args, state, outcome, client] <- Store.query(db, sql, []) do
      %{id: id, agent: agent, tool: tool, args: args, state: state, outcome: outcome}
      |> Map.put(:client, client)
    end
  end

  defp hash(token), do: :crypto.hash(:sha256, token)
  defp now, do: System.system_time(:millisecond)
end
