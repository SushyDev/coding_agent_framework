defmodule CodingAgentFramework.Prompts.Hosts do
  @moduledoc """
  `host_prompts`: what agents on other hosts ask of a person, as each host's node told it (F-891, unit 9;
  `model/tla/HostPrompt.tla`). A table of the instance's store. Only the link's transaction writes it, through
  these functions, so a row is one commit with the link's cursor and orders.
  `CodingAgentFramework.Prompts` lists the rows and hands the answers here.

  **The facts.** `asked` is an agent's permission request: its `request` id, the `tool`, the `input` as JSON
  text that the node cut at its bound, whether it is `cut`, and the `subagent`. `over` says that a `request`
  ended there with no answer from here. `allow_unknown` says that a person's allow of one call is used up,
  and that nobody knows whether the call ran (`CodingAgentFramework.Refusals.OnceEnds`). That one names no
  order, and it may name no agent.

  **The answer** is one order `decide` with the `request`, `by`, and either `allow: true` or `deny:` and the
  text for the agent. It never has the input: the node answers with the one it holds. The order's outcome says
  what became of the answer.

  | State | The request | Ends as |
  | --- | --- | --- |
  | `open` | waits for a person | `answering` by `decide/4`, `closed` by an `over` |
  | `answering` | its answer is on the way, and an `over` changes nothing | `answered` (`done`), `stale` (`refused`), `unknown` |
  | `answered`, `closed` | is over | |
  | `stale` | was over before the answer came, which changed nothing | |
  | `unknown` | nobody knows whether the agent read the answer | |

  A person is shown a `stale` and an `unknown` row until they hide it. An open row whose agent was given up,
  so whose fence is behind, is not shown and takes no answer.

  **A row is made once.** Its key is the host, the agent and the request, so a fact that is told again
  changes nothing, whatever became of the row. So a node must never use the id of a request again, also not
  after its store was lost: the agent of the second request would wait for ever. A number of the node's store
  is no such id. `CodingAgentFramework.Prompts.Node` tells the session with Claude Code's own id. A row that is
  over goes 30 days later, as another one of its host is written. An open row of a given-up agent is closed then.

      iex> alias CodingAgentFramework.Prompts.Hosts
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "host_prompts.db")
      iex> {:ok, _} = CodingAgentFramework.Sessions.Hosts.open(path)
      iex> {:ok, db} = Hosts.open(path)
      iex> body = %{"request" => "r1", "tool" => "Bash", "input" => ~s({"command":"ls"}), "cut" => false}
      iex> fact = %{agent: "app-fix", kind: "asked", fence: 1, age: 40, body: body}
      iex> Hosts.apply_fact(db, "mac", fact)
      {:ok, [], [%{topic: "host_prompts:mac"}]}
      iex> [%{id: id, state: "open"}] = Hosts.shown(db)
      iex> [order] = Hosts.decide(db, id, :allow, "sam")
      iex> order
      %{agent: "app-fix", kind: "decide", fence: 1, body: %{"request" => "r1", "by" => "sam", "allow" => true}}
      iex> Hosts.decide(db, id, :allow, "kim")
      []
      iex> Hosts.settle(db, "mac", order, "refused")
      {:ok, [], [%{topic: "host_prompts:mac"}]}
      iex> [%{state: "stale"}] = Hosts.shown(db)
  """

  alias CodingAgentFramework.{Sessions, Store}

  @columns ~w(id host agent request fence kind tool input cut subagent state opened_at settled_at)a
  @kept_for 30 * 86_400_000
  @shown "state IN ('open', 'answering', 'stale', 'unknown')"

  # The id is part of a prompt's id, so no later row may have it again.
  @schema """
  CREATE TABLE IF NOT EXISTS host_prompts (id INTEGER PRIMARY KEY AUTOINCREMENT, host TEXT NOT NULL,
    agent TEXT NOT NULL, request TEXT NOT NULL, fence INTEGER NOT NULL, kind TEXT NOT NULL,
    tool TEXT, input TEXT, cut INTEGER NOT NULL DEFAULT 0, subagent TEXT, state TEXT NOT NULL,
    opened_at INTEGER NOT NULL, settled_at INTEGER, UNIQUE (host, agent, request));
  CREATE INDEX IF NOT EXISTS host_prompts_shown ON host_prompts (id) WHERE #{@shown};
  """

  @type row :: map

  @doc "Opens the instance's store with the table, before a `Link` writes it."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, term}
  def open(path), do: Store.open(path, @schema)

  @doc """
  Applies a fact of `host`. One out of shape is `{:refused, {:bad_fact, kind}}`, without its text: a tool's
  input may hold a secret. An `over` of a request that has no row is taken, and changes nothing.
  """
  @spec apply_fact(Store.db(), String.t(), map) :: {:ok, [], [map]} | {:refused, term}
  def apply_fact(db, host, %{kind: kind, agent: agent, body: body} = fact) do
    case {kind, body} do
      {"asked", %{"request" => id, "tool" => tool, "input" => input, "cut" => cut}}
      when is_binary(id) and is_binary(tool) and is_binary(input) and is_boolean(cut) ->
        {:ok, [], add(db, host, fact, request(id, body))}

      {"over", %{"request" => id}} when is_binary(id) ->
        {:ok, [], move(db, host, agent, id, "open", "closed")}

      {"allow_unknown", %{"call" => call, "tool" => tool}}
      when is_binary(call) and is_binary(tool) ->
        {:ok, [], add(db, host, fact, unknown_grant(call, tool))}

      _ ->
        {:refused, {:bad_fact, kind}}
    end
  end

  @doc """
  A person passed over a fact that `apply_fact/3` refused. The agent of an `asked` still waits, so the
  request has its row with what can be read of it. One whose input can't be read may only be denied. Without
  its id nobody can answer it, and the row is `unknown`. Answers as the link's `passed:` does, which runs it.
  """
  @spec passed(Store.db(), String.t(), map) :: {:ok, [], [map], map}
  def passed(db, host, %{kind: "asked", body: body} = fact) do
    row =
      case text(body["request"]) do
        nil -> %{request("passed:#{now()}", body) | state: "unknown", settled_at: now()}
        id -> request(id, body)
      end

    {:ok, [], add(db, host, fact, row), %{prompt: row.state}}
  end

  # Its request is not known, so the row stays open. An answer to it is refused there, and it is stale then.
  def passed(_db, _host, %{kind: "over"}), do: {:ok, [], [], %{prompt: nil}}

  def passed(db, host, %{kind: "allow_unknown", body: body} = fact) do
    call = text(body["call"]) || "passed:#{now()}"
    {:ok, [], add(db, host, fact, unknown_grant(call, text(body["tool"]))), %{prompt: "unknown"}}
  end

  defp request(id, body) do
    %{
      request: id,
      kind: "permission",
      tool: text(body["tool"]),
      input: text(body["input"]),
      cut: if(body["cut"] == false, do: 0, else: 1),
      subagent: text(body["subagent"]),
      state: "open",
      settled_at: nil
    }
  end

  # The id of a grant starts again with the node's store, so the call names the row.
  defp unknown_grant(call, tool) do
    row = %{request: "once:" <> call, kind: "denied", tool: tool}
    Map.merge(row, %{state: "unknown", settled_at: now()})
  end

  defp text(value), do: if(is_binary(value), do: value)

  defp add(db, host, %{agent: agent, fence: fence} = fact, fields) do
    old = "DELETE FROM host_prompts WHERE host = ?1 AND settled_at < ?2"
    Store.query(db, old, [host, now() - @kept_for])

    # Nobody tells the end of such a request, so its row would stay for ever. It is not shown, so no cue.
    for row <- select(db, "#{@shown} AND host = ?1 AND state = 'open'", [host]),
        given_up?(db, row),
        do: move(db, host, row.agent, row.request, "open", "closed")

    # No clock is compared with another host's: the age is by the node's own.
    opened_at = now() - max(fact[:age] || 0, 0)
    row = [host: host, agent: agent, fence: fence, opened_at: opened_at] ++ Map.to_list(fields)
    tail = "ON CONFLICT DO NOTHING RETURNING id"
    cues(host, Store.insert(db, "host_prompts", row, tail))
  end

  @doc """
  The order that answers the open request `id`, for `who`, in the transaction of `Link.write/2` that stores
  it. `decision` is `:allow` or `{:deny, text}`. Answers `[]`, and changes nothing, when the request takes no
  answer any more.
  """
  @spec decide(Store.db(), integer, :allow | {:deny, String.t()}, String.t()) :: [map]
  def decide(db, id, decision, who) do
    with %{state: "open"} = row <- get(db, id), false <- given_up?(db, row) do
      Store.query(db, "UPDATE host_prompts SET state = 'answering' WHERE id = ?1", [id])
      body = Map.merge(%{"request" => row.request, "by" => who}, answer(decision))
      [%{agent: row.agent, kind: "decide", fence: row.fence, body: body}]
    else
      _ -> []
    end
  end

  defp answer(:allow), do: %{"allow" => true}
  defp answer({:deny, text}), do: %{"deny" => text}

  @settles %{"done" => "answered", "refused" => "stale", "unknown" => "unknown"}

  @doc "The outcome `word` of an order `decide` of `host`. Answers as the link's `apply:` does."
  @spec settle(Store.db(), String.t(), map, String.t()) :: {:ok, [], [map]}
  def settle(db, host, %{agent: agent, body: %{"request" => request}}, word),
    do: {:ok, [], move(db, host, agent, request, "answering", @settles[word])}

  defp move(db, host, agent, request, from, to) do
    sql =
      "UPDATE host_prompts SET state = ?5, settled_at = ?6 " <>
        "WHERE host = ?1 AND agent = ?2 AND request = ?3 AND state = ?4 RETURNING id"

    cues(host, Store.query(db, sql, [host, agent, request, from, to, now()]))
  end

  @doc """
  The store of `host`'s node was lost, or a person removed `host`: no request there takes an answer any more.
  An answer on its way may have been read. In the link's transaction. Answers the cues.
  """
  @spec gone(Store.db(), String.t()) :: [map]
  def gone(db, host) do
    sql =
      "UPDATE host_prompts SET state = CASE state WHEN 'open' THEN 'closed' ELSE 'unknown' END, " <>
        "settled_at = ?2 WHERE host = ?1 AND state IN ('open', 'answering') RETURNING id"

    cues(host, Store.query(db, sql, [host, now()]))
  end

  defp cues(_host, []), do: []
  defp cues(host, _changed), do: [%{topic: "host_prompts:#{host}"}]

  defp now, do: System.system_time(:millisecond)

  @doc "The rows that a person is shown, oldest first."
  @spec shown(Store.db()) :: [row]
  def shown(db) do
    rows = select(db, "#{@shown} ORDER BY id", [])
    Enum.reject(rows, &(&1.state == "open" and given_up?(db, &1)))
  end

  @doc "The row `id`, or nil."
  @spec get(Store.db(), integer) :: row | nil
  def get(db, id), do: db |> select("id = ?1", [id]) |> List.first()

  # An agent with no row here was never ordered: a person passed over its fact, and it still waits.
  defp given_up?(db, row) do
    case Sessions.Hosts.agent(db, row.host, row.agent) do
      %{fence: fence} -> fence > row.fence
      nil -> false
    end
  end

  defp select(db, where, args) do
    for row <- Store.select(db, "host_prompts", @columns, where, args),
        do: %{row | cut: row.cut == 1}
  end
end
