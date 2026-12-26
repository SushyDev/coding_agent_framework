defmodule CodingAgentFramework.Sessions.Setups do
  @moduledoc """
  The process groups of setups on a node, one row for each agent, in the node's own store (F-891, unit 7g;
  `model/tla/HostSeat.tla`, rules 11 and 12). No process: `Sessions.Node` calls it.

  A row is there from before a setup command runs until its group is gone. While the start is open, the
  start itself ends that group. Once the start is settled, the row says that something of it may still run,
  and the node ends it by the rule of `CodingAgentFramework.Recoveries.Ends`: `tries/0` tries, then the fact
  `left` once, and from then on it only looks. An end that is ordered later gives it new tries. When the
  group is gone, the fact is `gone` with `ran: false`, as no agent ever ran.
  """

  alias CodingAgentFramework.Sessions.Orders
  alias CodingAgentFramework.Store

  @tries 3
  @columns [:agent, :run, :boot, :pid, :start, :tries, :at, :asked, :told]
  @schema """
  CREATE TABLE IF NOT EXISTS node_setups (agent TEXT PRIMARY KEY, run TEXT NOT NULL,
    boot TEXT NOT NULL, pid INTEGER NOT NULL, start TEXT NOT NULL, tries INTEGER NOT NULL DEFAULT 0,
    at INTEGER NOT NULL DEFAULT 0, asked INTEGER NOT NULL DEFAULT 0, told INTEGER NOT NULL DEFAULT 0);
  """

  @typedoc """
  A row: the start's key (`run`), the boot, the leader's `pid` and `start` time, the `tries` to end the
  group since the start was settled, when the last one began (`at`), the number of the last end that gave
  new tries (`asked`), and whether `left` was `told` since.
  """
  @type row :: %{atom => term}

  @doc "Its table, for the node's store."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc "How often a group is ended before a person is told."
  @spec tries() :: pos_integer
  def tries, do: @tries

  @doc "Every row, or the one of `agent`, or nil."
  @spec all(Store.db()) :: [row]
  def all(db), do: Store.select(db, "node_setups", @columns, "1 ORDER BY agent", [])

  @spec get(Store.db(), String.t()) :: row | nil
  def get(db, agent),
    do: db |> Store.select("node_setups", @columns, "agent = ?1", [agent]) |> List.first()

  @doc "Keeps the group that a setup of `run` begins now, or forgets it with nil."
  @spec keep(Store.db(), String.t(), String.t(), String.t(), {pos_integer, String.t()} | nil) ::
          term
  def keep(db, agent, _run, _boot, nil),
    do: Store.query(db, "DELETE FROM node_setups WHERE agent = ?1", [agent])

  def keep(db, agent, run, boot, {pid, start}) do
    fresh = [tries: 0, at: 0, asked: 0, told: 0]

    Store.upsert(
      db,
      "node_setups",
      [agent: agent, run: run, boot: boot, pid: pid, start: start] ++ fresh
    )
  end

  @doc """
  What to do with a row whose start is settled, at `now`. `ends` has the numbers of the agent's ends that are
  open, and `every` is the time between two tries in ms.

    * `:over`: the host booted since, so nothing of it runs;
    * `{:end, row}`: a try, with the row to `mark/2` before it;
    * `:look`: the tries are used up, so it is only read;
    * `:wait`: the last try was a moment ago.

      iex> alias CodingAgentFramework.Sessions.Setups
      iex> row = %{boot: "b", tries: 1, at: 0, asked: 0, told: 0}
      iex> Setups.next(%{row | boot: "a"}, [], "b", 10, 60)
      :over
      iex> Setups.next(row, [], "b", 10, 60)
      :wait
      iex> Setups.next(row, [], "b", 60, 60)
      {:end, %{row | tries: 2, at: 60}}
      iex> Setups.next(%{row | tries: 3}, [], "b", 60, 60)
      :look
      iex> Setups.next(%{row | tries: 3, told: 1}, [9], "b", 10, 60)
      {:end, %{row | tries: 1, at: 10, asked: 9}}
  """
  @spec next(row, [pos_integer], String.t(), integer, pos_integer) ::
          :over | {:end, row} | :look | :wait
  def next(%{boot: other}, _ends, boot, _now, _every) when other != boot, do: :over

  def next(row, ends, _boot, now, every) do
    newest = Enum.max(ends, fn -> 0 end)
    # A clock that was set back holds nothing up.
    early? = row.tries > 0 and now >= row.at and now - row.at < every

    cond do
      newest > row.asked -> {:end, %{row | tries: 1, at: now, asked: newest, told: 0}}
      early? -> :wait
      row.tries >= @tries -> :look
      true -> {:end, %{row | tries: row.tries + 1, at: now}}
    end
  end

  @doc "Writes the row before the try that it counts, so one that a restart cuts is used."
  @spec mark(Store.db(), row) :: term
  def mark(db, row), do: Store.upsert(db, "node_setups", Map.to_list(row))

  @doc """
  What the host answered about the group of `row`, read again in the caller's transaction: the row is changed,
  and the facts are answered. `ends` are the agent's open ends that this answer settles as unknown.
  """
  @spec answered(Store.db(), row, :ok | {:unknown, term}, [map], integer) :: [map]
  def answered(db, %{agent: agent, run: run}, reply, ends, now) do
    case get(db, agent) do
      %{run: ^run} = row -> told(db, row, reply, ends, now)
      # An answer that was written before.
      _ -> []
    end
  end

  defp told(db, row, :ok, _ends, _now) do
    keep(db, row.agent, row.run, row.boot, nil)
    [fact(row, "gone", %{"reason" => "setup", "exited" => [], "ran" => false})]
  end

  defp told(db, row, {:unknown, why}, ends, now) do
    left? = row.tries >= @tries and row.told == 0
    # A look is no try, and the next one waits as long.
    at = if row.tries >= @tries, do: now, else: row.at
    mark(db, %{row | at: at, told: if(left?, do: 1, else: row.told)})

    body = %{
      "pid" => row.pid,
      "start" => row.start,
      "tries" => row.tries,
      "reason" => reason(why)
    }

    for(order <- ends, do: unknown(order, why)) ++
      if(left?, do: [fact(row, "left", body)], else: [])
  end

  defp unknown(order, why), do: CodingAgentFramework.Sessions.Facts.outcome(order, :unknown, why)

  defp fact(row, kind, body) do
    fence = Orders.fence(%{start_order: row.run})
    %{agent: row.agent, kind: kind, fence: fence, body: Map.put(body, "run", row.run)}
  end

  defp reason({:setup_left, processes}) when is_list(processes), do: "not_dead"
  defp reason(_unread), do: "read_failed"
end
