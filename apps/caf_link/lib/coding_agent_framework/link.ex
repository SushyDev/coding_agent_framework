defmodule CodingAgentFramework.Link do
  @moduledoc """
  The instance's side of the link to one other host (`model/tla/Link.tla`;
  `docs/build-notes/F-891.md`, B.3): it stores the orders to the host's node, and judges the
  node's store at each hello. Rows do not cross yet.

  `CodingAgentFramework.Link.Side` says what a carrier is, the states and the events.

  Options: `host:`, its name; `path:`, the instance's store file; `commit:`, the app's build;
  `notify:`; and `lost:`, `fun.(db, orders)`, which runs inside this process's transaction, on its
  connection, when the node comes back with another store (rule 8). `orders` are those with no
  outcome. Each is `unknown` now: the lost store may have carried it out.

  It answers `{:ok, orders, cues}`: the first orders of the new numbering, and what to announce
  once all of it is saved. `{:refused, reason}`, a raise or any other answer undoes it all, and the
  link is stuck there (`Link.Side`, "States").

  **What a callback may do.** `Link` names no other part's table: a callback calls the owning
  part's functions, with `db`. The owner may be writing the same row on its own connection, so each
  write compares in the statement itself (the row's status or fence in its `WHERE`), and never uses
  a value read earlier in memory. An owner that keeps rows in memory reads them again on the cue.
  A callback calls no other process, no file and no host: it holds the store's write lock.

      {:ok, link} = Link.start_link(host: "mac", path: path, commit: c, lost: lost)
      {:ok, [1]} = Link.write(link, [%{agent: "a", kind: "start", fence: 1, body: %{}}])
      :ok = Link.connect(link, carrier)

  Orders are numbered over the whole host. `era` counts the numberings: a lost store begins the
  next one, and the rows of the one before stay with their outcomes.
  """

  @behaviour CodingAgentFramework.Link.Side

  alias CodingAgentFramework.Link.{Side, Wire}
  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS link_nodes (host TEXT PRIMARY KEY, node TEXT, era INTEGER NOT NULL,
    written INTEGER NOT NULL, acked INTEGER NOT NULL, applied INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS link_orders (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    era INTEGER NOT NULL, n INTEGER NOT NULL, agent TEXT NOT NULL, kind TEXT NOT NULL,
    fence INTEGER NOT NULL, body TEXT NOT NULL, at INTEGER NOT NULL, outcome TEXT, detail TEXT,
    UNIQUE (host, era, n));
  """
  @node [:node, :era, :written, :acked, :applied]
  @order [:n, :agent, :kind, :fence, :body, :at, :outcome]

  @doc "Starts the instance's side for one host."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: Side.start_link(__MODULE__, opts)

  @doc "Gives it a carrier, in place of the one it has."
  @spec connect(GenServer.server(), pid) :: :ok | {:refused, term} | {:unknown, term}
  def connect(link, carrier), do: Side.call(link, {:connect, carrier})

  @doc """
  Stores orders, `%{agent, kind, fence, body}`, and answers their numbers; the host may be
  unheard. A function gets the store and answers the orders, so what it writes and its orders are
  one commit: a give-up moves the fence and writes its end at once (rule 7).
  """
  @spec write(GenServer.server(), [map] | (Store.db() -> [map])) ::
          {:ok, [pos_integer]} | {:refused, term} | {:unknown, term}
  def write(link, orders) when is_list(orders), do: write(link, fn _ -> orders end)
  def write(link, fun) when is_function(fun, 1), do: Side.call(link, {:write, fun})

  @doc "Its state, the node's id and commit, and the cursors."
  @spec status(GenServer.server()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def status(link), do: Side.call(link, :status)

  @impl true
  def open(opts) do
    host = Keyword.fetch!(opts, :host)

    with {:ok, db} <- Store.open(Keyword.fetch!(opts, :path), @schema) do
      first = [host: host, era: 1, written: 0, acked: 0, applied: 0]
      Store.insert(db, "link_nodes", first, "ON CONFLICT DO NOTHING")
      [node] = Store.select(db, "link_nodes", @node, "host = ?1", [host])
      given = Map.new([:commit, :lost], &{&1, Keyword.fetch!(opts, &1)})
      {:ok, node |> Map.merge(given) |> Map.merge(%{db: db, host: host})}
    end
  end

  @impl true
  def first?, do: false

  @impl true
  def hello(s, state) do
    word = if is_atom(state), do: state, else: elem(state, 0)
    said = Map.take(s, [:commit, :node, :era, :applied])
    Map.merge(said, %{v: Wire.version(), state: word})
  end

  @impl true
  def greeted(s, %{"node" => node, "era" => era} = hello) when is_binary(node) do
    [stored, written, dropped] = Enum.map(["stored", "written", "dropped"], &hello[&1])

    if Enum.all?([era, stored, written, dropped], &is_integer/1),
      do: judge(s, node, %{era: era, stored: stored, written: written, dropped: dropped}),
      else: {:refused, :bad_hello}
  end

  def greeted(_, _), do: {:refused, :bad_hello}

  defp judge(s, node, theirs) do
    numbers = %{theirs: theirs, ours: Map.take(s, [:era, :written, :acked, :applied])}

    cond do
      # A store made anew has joined no numbering. One that has holds another instance's orders,
      # or those this store had before it was put back.
      node != s.node and theirs.era > 0 -> {{:ahead, numbers}, s, []}
      node != s.node and s.node != nil -> renumber(s, node)
      theirs.era > s.era or theirs.stored > s.written -> {{:ahead, numbers}, s, []}
      theirs.dropped > s.applied -> {{:ahead, numbers}, s, []}
      theirs.era not in [0, s.era] or theirs.stored < s.acked -> {{:behind, numbers}, s, []}
      theirs.written < s.applied -> {{:behind, numbers}, s, []}
      true -> {:up, keep(s, node: node, acked: theirs.stored), []}
    end
  end

  # Link.tla's Connect, with a new id: what the lost store had been sent is settled in the
  # transaction that starts the numbers again, or nobody would ever hear of it.
  defp renumber(s, node) do
    renumbered =
      Side.atomic(s.db, fn ->
        open = orders(s, "outcome IS NULL ORDER BY n", [])
        lost = [s.host, s.era, "unknown", "store_lost"]
        Store.query(s.db, "UPDATE link_orders SET #{unsettled(3)}", lost)
        {orders, cues} = answer!(s.lost.(s.db, open))
        s = %{s | node: node, era: s.era + 1, written: 0, acked: 0, applied: 0}
        {_, s} = append(s, orders)
        {keep(s, []), cues}
      end)

    case renumbered do
      {:ok, {s, cues}} -> {:up, s, cues}
      {:refused, reason} -> {{:stuck, :lost, reason}, s, []}
    end
  end

  # Only an order with no outcome gets one.
  defp unsettled(i),
    do: "outcome = ?#{i}, detail = ?#{i + 1} WHERE host = ?1 AND era = ?2 AND outcome IS NULL"

  defp answer!({:ok, orders, cues}) when is_list(orders) and is_list(cues), do: {orders, cues}
  defp answer!({:refused, reason}), do: throw({:refused, reason})
  defp answer!(_), do: throw({:refused, :bad_answer})

  @impl true
  def store(s, fun) do
    Side.atomic(s.db, fn ->
      {numbers, s} = append(s, fun.(s.db))
      {numbers, keep(s, [])}
    end)
  end

  defp append(s, orders) do
    {numbers, last} =
      Enum.map_reduce(orders, s.written, fn o, last ->
        Side.fits!(last + 1, o)
        key = [host: s.host, era: s.era, n: last + 1, at: System.system_time(:millisecond)]
        order = [agent: o.agent, kind: o.kind, fence: o.fence, body: Store.text(o.body)]
        Store.insert(s.db, "link_orders", key ++ order)
        {last + 1, last + 1}
      end)

    {numbers, %{s | written: last}}
  end

  # The host's cursors, after `changes`.
  defp keep(s, changes) do
    s = Map.merge(s, Map.new(changes))
    Store.upsert(s.db, "link_nodes", [host: s.host] ++ Enum.map(@node, &{&1, s[&1]}))
    s
  end

  defp orders(s, where, args) do
    where = "host = ?1 AND era = ?2 AND " <> where

    for o <- Store.select(s.db, "link_orders", @order, where, [s.host, s.era | args]),
        do: %{o | body: JSON.decode!(o.body)}
  end

  @impl true
  def since(s, n) do
    sql = "SELECT min(at) FROM link_orders WHERE host = ?1 AND era = ?2 AND n > ?3"
    [[at]] = Store.query(s.db, sql, [s.host, s.era, n])
    at
  end

  @impl true
  def cursors(s), do: %{written: s.written, said: s.acked, taken: s.applied}
end
