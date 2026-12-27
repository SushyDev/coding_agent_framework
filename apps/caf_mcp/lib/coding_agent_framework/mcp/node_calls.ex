defmodule CodingAgentFramework.MCP.NodeCalls do
  @moduledoc """
  `node_calls` and `node_answers`: the tool calls of a node's agents that the instance makes (F-891, unit
  8; `model/tla/HostCall.tla`, the node's half). Two tables of the node's store. Only the function that
  `CodingAgentFramework.Link.Node.write/2` runs writes them, so a row and its fact are one commit.
  `CodingAgentFramework.MCP.NodeCaller` holds the connections. `MCP.HostCalls` is the other side.

  A row of `node_calls` is `open` while its agent waits, and `later` once the agent was told, or its
  connection broke. It goes when the answer came. A row of `node_answers` is an order `answer`: `writing`
  from before the answer is written to its connection, then `settled`. It goes once the order is gone.

  A call that its caller may take up again has an id of the caller's own (rule 8). Its row is `open` until
  the outcome is in it, also over a restart, and `answered` from then on. It goes `kept_for` ms after that.
  `kept` is the digest of its tool and arguments, so that the id names no other call.

      iex> alias CodingAgentFramework.MCP.NodeCalls
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "node_calls.db")
      iex> {:ok, db} = NodeCalls.open(path)
      iex> [first, second] = ["0c5ed4b1-7d0f-4b0e-9a53-3a1f0c0a7a11", "0c5ed4b1-7d0f-4b0e-9a53-3a1f0c0a7a12"]
      iex> call = %{agent: "app-fix", fence: 2, tool: "message", args: %{}, commit: nil}
      iex> [%{kind: "call", body: %{"after" => []}}] = NodeCalls.call(db, first, call, "open")
      iex> NodeCalls.later(db, first)
      iex> [%{body: %{"after" => [^first]}}] = NodeCalls.call(db, second, call, "open")
      iex> order = %{n: 7, agent: "app-fix", kind: "answer", fence: 2, body: %{"call" => first}}
      iex> NodeCalls.over(db, order, "refused")
      [%{agent: "app-fix", kind: "refused", fence: 2, about: 7, body: %{}}]
      iex> [%{body: %{"after" => []}}] = NodeCalls.call(db, first, call, "open")
  """

  alias CodingAgentFramework.Store

  # The answer of each waits for another agent's work, so a later call that waited for it would wait as
  # long. A later call may then begin before that agent has started.
  @holds_up_none ~w(run_delegate)
  # As `MCP.HostCalls` reads it. The link would stand still at a fact that is refused there.
  @id ~r/\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/

  @schema """
  CREATE TABLE IF NOT EXISTS node_calls (id TEXT PRIMARY KEY, agent TEXT NOT NULL,
    tool TEXT NOT NULL, state TEXT NOT NULL, at INTEGER NOT NULL, kept TEXT, outcome TEXT,
    over_at INTEGER);
  CREATE TABLE IF NOT EXISTS node_answers (n INTEGER PRIMARY KEY, agent TEXT NOT NULL,
    fence INTEGER NOT NULL, call TEXT NOT NULL, state TEXT NOT NULL);
  """

  @added [node_calls: ["kept TEXT", "outcome TEXT", "over_at INTEGER"]]

  @typedoc "A call as the agent made it. `commit` is what its branch was at, for a tool that needs it."
  @type call :: %{
          agent: String.t(),
          fence: pos_integer,
          tool: String.t(),
          args: map,
          commit: String.t() | nil
        }

  @doc "Opens the node's store with the tables."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc """
  Stores a call and answers its fact (rule 1). The fact's `after` has the earlier calls of the agent that
  are `later` still (`model/tla/CallOrder.tla`), but for those whose answer waits for another agent's work.
  """
  @spec call(Store.db(), String.t(), call, String.t()) :: [map]
  def call(db, id, call, state) when state in ~w(open later), do: call(db, id, call, state, nil)

  defp call(db, id, %{agent: agent} = call, state, kept) do
    sql =
      "SELECT id FROM node_calls WHERE agent = ?1 AND state = 'later' " <>
        "AND tool NOT IN (SELECT value FROM json_each(?2)) ORDER BY rowid"

    behind = for [id] <- Store.query(db, sql, [agent, JSON.encode!(@holds_up_none)]), do: id
    at = System.system_time(:millisecond)
    row = [id: id, agent: agent, tool: call.tool, state: state, at: at, kept: kept]
    Store.insert(db, "node_calls", row)
    body = %{"call" => id, "tool" => call.tool, "args" => call.args, "after" => behind}
    body = if call.commit, do: Map.put(body, "commit", call.commit), else: body
    body = if kept, do: Map.put(body, "kept", true), else: body
    [%{agent: agent, kind: "call", fence: call.fence, body: body}]
  end

  @doc "Stores a call under an id of the caller's own, and answers its fact."
  @spec keep_call(Store.db(), String.t(), call) :: [map]
  def keep_call(db, id, call), do: call(db, id, call, "open", digest(call))

  @doc """
  What the node has of call `id`, a uuid in small letters, for `agent`: `:open`, its outcome, or why it can't be taken up. `call` is
  the call as it is asked again, or nil when the id came alone. The commit may have moved since, so it is
  not compared.
  """
  @spec kept(Store.db(), String.t(), String.t(), call | nil) ::
          :none | :open | {:outcome, map} | {:refused, {:other_call | :bad_id, String.t()}}
  def kept(db, agent, id, call) do
    if id =~ @id, do: known(db, agent, id, call && digest(call)), else: {:refused, {:bad_id, id}}
  end

  defp known(db, agent, id, same) do
    case Store.select(db, "node_calls", [:agent, :kept, :outcome], "id = ?1", [id]) do
      [] ->
        :none

      [%{agent: ^agent, kept: kept, outcome: outcome}] when kept != nil and same in [nil, kept] ->
        if outcome, do: {:outcome, JSON.decode!(outcome)}, else: :open

      [_other] ->
        {:refused, {:other_call, id}}
    end
  end

  @doc "Of `orders`, those that answer a call which is kept."
  @spec to_keep(Store.db(), [map]) :: [map]
  def to_keep(db, orders) do
    ids = JSON.encode!(Enum.map(orders, & &1.body["call"]))
    where = "kept IS NOT NULL AND id IN (SELECT value FROM json_each(?1))"
    kept = MapSet.new(Store.select(db, "node_calls", [:id], where, [ids]), & &1.id)
    Enum.filter(orders, &(&1.body["call"] in kept))
  end

  @doc "The outcome that `order` has goes into its call's row, and the order is done: one commit."
  @spec keep_outcome(Store.db(), map) :: [map]
  def keep_outcome(db, %{body: %{"call" => id, "outcome" => outcome}} = order) do
    sql = "UPDATE node_calls SET state = 'answered', outcome = ?2, over_at = ?3 WHERE id = ?1"
    Store.query(db, sql, [id, JSON.encode!(outcome), System.system_time(:millisecond)])
    settled(db, order, "done")
  end

  @doc "Drops the kept calls whose outcome is older than `kept_for` ms. One with no outcome stays."
  @spec forget(Store.db(), pos_integer) :: []
  def forget(db, kept_for) do
    before = System.system_time(:millisecond) - kept_for
    Store.query(db, "DELETE FROM node_calls WHERE kept IS NOT NULL AND over_at < ?1", [before])
  end

  defp digest(%{tool: tool, args: args}) do
    text = :erlang.term_to_binary({tool, args}, [:deterministic])
    Base.encode16(:crypto.hash(:sha256, text), case: :lower)
  end

  @doc "The agent does not wait for call `id` any more: it is told so next, or its connection broke."
  @spec later(Store.db(), String.t()) :: []
  def later(db, id),
    do: Store.query(db, "UPDATE node_calls SET state = 'later' WHERE id = ?1", [id])

  @doc "The answer `order` is written to its connection next (rule 5)."
  @spec writing(Store.db(), map) :: []
  def writing(db, order), do: keep(db, order, "writing")

  @doc """
  The answer `order` is over, and its fact says how: `done`, it was written; `refused`, nobody waited;
  `unknown`, it may not have been read. After the last two the instance sends the outcome as a message.
  An answer that is settled already gets no second fact, so a write that may have been made is made again.
  """
  @spec over(Store.db(), map, String.t()) :: [map]
  def over(db, order, word) when word in ~w(done refused unknown) do
    if state(db, order) == "settled" do
      []
    else
      Store.query(db, "DELETE FROM node_calls WHERE id = ?1", [order.body["call"]])
      settled(db, order, word)
    end
  end

  defp settled(db, order, word) do
    keep(db, order, "settled")
    [%{agent: order.agent, kind: word, fence: order.fence, about: order.n, body: %{}}]
  end

  @doc "How the answer `order` is over when its connection broke: `unknown` if it was being written."
  @spec cut(Store.db(), map) :: String.t()
  def cut(db, order), do: if(state(db, order) == "writing", do: "unknown", else: "refused")

  defp state(db, %{n: n}) do
    case Store.query(db, "SELECT state FROM node_answers WHERE n = ?1", [n]) do
      [[state]] -> state
      [] -> nil
    end
  end

  defp keep(db, %{n: n, agent: agent, fence: fence, body: %{"call" => call}}, state) do
    row = [n: n, agent: agent, fence: fence, call: call, state: state]
    Store.insert(db, "node_answers", row, "ON CONFLICT (n) DO UPDATE SET state = excluded.state")
    []
  end

  @doc """
  The node started again, and every connection broke: each `open` call is `later`, and each answer that
  was being written is `unknown`. A call that is kept stays `open`: its caller asks again.
  """
  @spec restarted(Store.db()) :: [map]
  def restarted(db) do
    open = "state = 'open' AND kept IS NULL"
    Store.query(db, "UPDATE node_calls SET state = 'later' WHERE #{open}", [])
    columns = [:n, :agent, :fence, :call]

    for row <- Store.select(db, "node_answers", columns, "state = 'writing' ORDER BY n", []),
        fact <- over(db, Map.put(row, :body, %{"call" => row.call}), "unknown"),
        do: fact
  end

  @doc "Those of `orders` that are an `answer` which nothing was done about yet."
  @spec due(Store.db(), [map]) :: [map]
  def due(db, orders) do
    had = for [n] <- Store.query(db, "SELECT n FROM node_answers", []), into: MapSet.new(), do: n
    Enum.filter(orders, &(&1.kind == "answer" and &1.n not in had))
  end

  @doc "Drops the settled answers whose order is gone. `orders` are all that are there."
  @spec prune(Store.db(), [map]) :: []
  def prune(db, orders) do
    there = JSON.encode!(Enum.map(orders, & &1.n))
    where = "state = 'settled' AND n NOT IN (SELECT value FROM json_each(?1))"
    Store.query(db, "DELETE FROM node_answers WHERE #{where}", [there])
  end
end
