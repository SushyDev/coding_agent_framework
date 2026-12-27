defmodule CodingAgentFramework.HostSeats.Removals do
  @moduledoc """
  A person removes a host that does not come back (F-891, unit 7h; `model/tla/HostSeat.tla`, rule 9, and
  `HostGit.tla`, rule 12). No process: each function runs in the caller's, on the caller's `db`.

  - `shown/3`: what a removal would close, for the person to read first;
  - `remove/3`: it is done, if that is still what they read;
  - `list/1` and `close/2`: the hosts that were removed, each with the agents that may still run there, until a
    person closes that list;
  - `give_up/2`: a start whose last commit is on the removed host alone lets its branch go;
  - `take_back/2`: the host is back.

  A removal changes the instance's records and nothing else. The host may only be off: it goes on with each
  order that it has stored, and nobody here can say which those are. So an open order is `unknown`, an agent that
  had a seat is `noted`, and nothing of the host is called or deleted. A host that is quiet or asleep is never
  removed by itself.

  The starts it closes read `over` with the reason `removed`. Each keeps its branch while it may have a commit that
  is not here: `HostSeats.unsure/1` names it when its end was never told, else `HostSeats.stuck/1`. A noted agent
  holds no name, no seat and no branch.

  **A host that is taken back** gets one new end for each noted agent (`model/tla/LinkReturn.tla`). Only the answer
  to that end clears the agent: what the host tells of the time before proves nothing. Until each of them is
  cleared the host takes no start. If the host had lost its store, only a person's word clears one
  (`HostSeats.word/2`). No run from before the removal is opened again. Its last commit is fetched as ever, and the
  list says of each agent whether it is over and what it told.
  """

  alias CodingAgentFramework.{HostSeats, Link, Store}
  alias CodingAgentFramework.HostGit.Starts

  @schema """
  CREATE TABLE IF NOT EXISTS host_removals (host TEXT PRIMARY KEY, who TEXT NOT NULL,
    at INTEGER NOT NULL, closes TEXT NOT NULL, closed INTEGER, returned INTEGER);
  """

  @typedoc """
  What a removal closes: the starts that are not over, the agents that have a seat, and the orders with no
  outcome yet.
  """
  @type closes :: %{
          starts: [%{id: pos_integer, agent: String.t(), state: String.t()}],
          seats: [String.t()],
          orders: [%{n: pos_integer, agent: String.t(), kind: String.t()}]
        }
  @typedoc "The numbers of each that the person was shown."
  @type counts :: %{
          starts: non_neg_integer,
          seats: non_neg_integer,
          orders: non_neg_integer
        }

  @doc false
  def schema, do: @schema

  @doc "What a removal of `host` would close now. `link` is that of the host."
  @spec shown(Store.db(), GenServer.server(), String.t()) ::
          {:ok, closes} | {:refused, term} | {:unknown, term}
  def shown(db, link, host),
    do: with({:ok, orders} <- Link.open_orders(link), do: {:ok, closes(db, host, orders)})

  @doc """
  `who`, a person, removes `host`. `counts` are the numbers that they were shown. The answer has what was closed.
  Refused `{:changed, closes}`, with what there is now, when one of the numbers is another by then, and
  `:removed` for a host that is removed already. Then nothing has changed.

  All of it is one commit on the host's `link`, which takes no carrier and no order from then on
  (`Link.remove/2`). `calls` is a function of the store and the host that ends the tool calls and the permission
  requests of its agents in that commit, and answers the cues, as `CodingAgentFramework.MCP.HostCalls.removed/2`
  and `CodingAgentFramework.Prompts.Hosts.gone/2`. The link hands on
  those and the cue `host_agents:<host>`. After an `unknown`, `list/1` says whether it
  was done.

      {:ok, closes} = Removals.shown(db, link, "box")
      counts = Map.new(closes, fn {kind, items} -> {kind, length(items)} end)
      {:ok, ^closes} = Removals.remove(link, "box", counts: counts, who: "sam", calls: &HostCalls.removed/2)
  """
  @spec remove(GenServer.server(), String.t(),
          counts: counts,
          who: String.t(),
          calls: (Store.db(), String.t() -> [map])
        ) ::
          {:ok, closes} | {:refused, term} | {:unknown, term}
  def remove(link, host, opts) do
    [counts, who, calls] = for key <- [:counts, :who, :calls], do: Keyword.fetch!(opts, key)

    Link.remove(link, fn db, orders ->
      closes = closes(db, host, orders)

      if Map.new(closes, fn {kind, items} -> {kind, length(items)} end) == counts do
        row = [host: host, who: who, at: System.os_time(:millisecond), closes: Store.text(closes)]
        # The row of an earlier removal goes. The agents that it noted stay so.
        Store.upsert(db, "host_removals", row)
        # An answer is a call's or a request's, a `run` a command's, and no seat knows of them.
        seats = Enum.reject(orders, &(&1.kind in ~w(answer decide run)))
        {:ok, closes, HostSeats.removed(db, host, seats) ++ calls.(db, host)}
      else
        {:refused, {:changed, closes}}
      end
    end)
  end

  defp closes(db, host, orders) do
    rows = HostSeats.open_on(db, host)

    %{
      starts: Enum.map(rows, &Map.take(&1, [:id, :agent, :state])),
      seats: for(%{seat: true, agent: agent} <- rows, do: agent),
      orders: Enum.map(orders, &Map.take(&1, [:n, :agent, :kind]))
    }
  end

  @instead %{kind: "end", body: %{"how" => "now"}}

  @doc """
  A person takes `host` back. The answer names the agents that get a new end, and those that wait for a person's
  word since the host had lost its store. Refused `:not_removed`. The list of the host is open again, also
  when it was closed.

  All of it is one commit on the host's `link`, which takes a carrier again (`Link.take_back/3`). An order that the
  host never confirmed is an end from then on, and what it said before is gone: a message among them does not
  go out, and its sender was told so at the removal. After an `unknown`, `at/2` says whether it was done.

      {:ok, %{ends: ["a"], word: []}} = Removals.take_back(link, "box")
  """
  @spec take_back(GenServer.server(), String.t()) ::
          {:ok, %{ends: [String.t()], word: [String.t()]}} | {:refused, term} | {:unknown, term}
  def take_back(link, host) do
    Link.take_back(link, @instead, fn db, first ->
      sql = "UPDATE host_removals SET returned = ?2, closed = NULL WHERE host = ?1"
      Store.query(db, sql, [host, System.os_time(:millisecond)])
      {ends, cues} = HostSeats.take_back(db, host, first)
      word = for %{lost: true, cleared: nil, agent: agent} <- HostSeats.noted(db, host), do: agent
      {:ok, ends, %{ends: Enum.map(ends, & &1.agent), word: word}, cues}
    end)
  end

  @doc "When `host` was removed, or nil, also when it was taken back."
  @spec at(Store.db(), String.t()) :: integer | nil
  def at(db, host) do
    sql = "SELECT at FROM host_removals WHERE host = ?1 AND returned IS NULL"

    case Store.query(db, sql, [host]) do
      [[at]] -> at
      [] -> nil
    end
  end

  @doc """
  The removed hosts whose list no person has closed, the oldest first. `noted` has the agents that may still run
  there, each with its start. One that is `lost` waits for a person's word: its host had lost its store.

  A host that was taken back has `returned`. Then `cleared` says when an agent was over there. `tried` is why its new
  end did not prove it, `told` the last commit it told, and `fetched` the newest one that is here.
  """
  @spec list(Store.db()) :: [
          %{
            host: String.t(),
            who: String.t(),
            at: integer,
            returned: integer | nil,
            noted: [
              %{
                id: pos_integer,
                agent: String.t(),
                lost: boolean,
                tried: String.t() | nil,
                cleared: integer | nil,
                told: String.t() | nil,
                fetched: String.t() | nil
              }
            ]
          }
        ]
  def list(db) do
    sql =
      "SELECT host, who, at, returned FROM host_removals WHERE closed IS NULL ORDER BY at, host"

    for [host, who, at, returned] <- Store.query(db, sql, []) do
      noted =
        for row <- HostSeats.noted(db, host) do
          start = Starts.get(db, row.id)
          row = Map.take(row, [:id, :agent, :lost, :tried, :cleared])
          Map.merge(row, %{told: start.ended, fetched: start.got})
        end

      %{host: host, who: who, at: at, returned: returned, noted: noted}
    end
  end

  @doc """
  A person has read the list of `host`. It is shown no more, and that is all: the agents stay noted, since they may
  run there. Refused `:not_shown` when no such list is open.
  """
  @spec close(Store.db(), String.t()) :: :ok | {:refused, :not_shown}
  def close(db, host) do
    sql =
      "UPDATE host_removals SET closed = ?2 WHERE host = ?1 AND closed IS NULL RETURNING host"

    case Store.query(db, sql, [host, System.os_time(:millisecond)]) do
      [_] -> :ok
      [] -> {:refused, :not_shown}
    end
  end

  @doc """
  A person gives up start `id`, whose host was removed before its last commit was here. Its branch is free. The
  answer names what is given up: the commit that its end `told`, nil when no end was told, and the newest one that
  was `fetched`, which stays here under the start's own ref. Nothing on the host is deleted.

  Refused `{:not_removed, host}`: on any other host the commit can still be fetched. `:here` when it is, since
  the branch is let go then without this; `{:landing, id}` while its merge goes on; `:not_held` when it holds no
  branch.
  """
  @spec give_up(Store.db(), pos_integer) ::
          {:ok, %{told: String.t() | nil, fetched: String.t() | nil}} | {:refused, term}
  def give_up(db, id) do
    Store.transaction(db, fn ->
      with %{host: host} <- HostSeats.get(db, id) || {:refused, {:no_start, id}},
           true <- at(db, host) != nil || {:refused, {:not_removed, host}},
           {:ok, start} <- Starts.drop_within(db, id),
           do: {:ok, %{told: start.ended, fetched: start.got}}
    end)
  end
end
