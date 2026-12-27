defmodule CodingAgentFramework.MCP.NodeCalls do
  @moduledoc """
  `node_calls` and `node_answers`: the tool calls of a node's agents that the instance makes (F-891, unit
  8; `model/tla/HostCall.tla`, the node's half). Two tables of the node's store. Only the function that
  `CodingAgentFramework.Link.Node.write/2` runs writes them, so a row and its fact are one commit.
  `CodingAgentFramework.MCP.NodeCaller` holds the connections. `MCP.HostCalls` is the other side.

  A row of `node_calls` is `open` while its agent waits, and `later` once the agent was told, or its
  connection broke. It goes when the answer came. A row of `node_answers` is an order `answer`: `writing`
  from before the answer is written to its connection, then `settled`. It goes once the order is gone.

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

  @schema """
  CREATE TABLE IF NOT EXISTS node_calls (id TEXT PRIMARY KEY, agent TEXT NOT NULL,
    tool TEXT NOT NULL, state TEXT NOT NULL, at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS node_answers (n INTEGER PRIMARY KEY, agent TEXT NOT NULL,
    fence INTEGER NOT NULL, call TEXT NOT NULL, state TEXT NOT NULL);
  """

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
  def open(path), do: Store.open(path, @schema)

  @doc """
  Stores a call and answers its fact (rule 1). The fact's `after` has the earlier calls of the agent that
  are `later` still (`model/tla/CallOrder.tla`), but for those whose answer waits for another agent's work.
  """
  @spec call(Store.db(), String.t(), call, String.t()) :: [map]
  def call(db, id, %{agent: agent} = call, state) when state in ~w(open later) do
    sql =
      "SELECT id FROM node_calls WHERE agent = ?1 AND state = 'later' " <>
        "AND tool NOT IN (SELECT value FROM json_each(?2)) ORDER BY rowid"

    behind = for [id] <- Store.query(db, sql, [agent, JSON.encode!(@holds_up_none)]), do: id
    at = System.system_time(:millisecond)
    Store.insert(db, "node_calls", id: id, agent: agent, tool: call.tool, state: state, at: at)
    body = %{"call" => id, "tool" => call.tool, "args" => call.args, "after" => behind}
    body = if call.commit, do: Map.put(body, "commit", call.commit), else: body
    [%{agent: agent, kind: "call", fence: call.fence, body: body}]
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
      keep(db, order, "settled")
      Store.query(db, "DELETE FROM node_calls WHERE id = ?1", [order.body["call"]])
      [%{agent: order.agent, kind: word, fence: order.fence, about: order.n, body: %{}}]
    end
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
  was being written is `unknown`.
  """
  @spec restarted(Store.db()) :: [map]
  def restarted(db) do
    Store.query(db, "UPDATE node_calls SET state = 'later' WHERE state = 'open'", [])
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
