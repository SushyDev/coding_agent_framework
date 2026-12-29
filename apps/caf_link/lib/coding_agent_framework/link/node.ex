defmodule CodingAgentFramework.Link.Node do
  @moduledoc """
  The node's side of the link (`model/tla/Link.tla`; `docs/build-notes/F-891.md`, B.3): it stores
  the instance's orders, and writes the facts of its host until the instance has applied them.
  What an order does is not its work. `CodingAgentFramework.Link.Side` says what a carrier is,
  the states and the events.

  Its store has an id of its own, made with it, so a store that was lost is seen at the next
  hello (rule 8). `era` is the instance's count of the numberings, 0 before the first hello.

  A fact goes once the instance said it applied it, and with it the order it settled: the
  `stored` cursor refuses that order's number from then on.

  Options: `path:`, the node's store file; `commit:`, the app's build; `notify:`.

      {:ok, node} = Link.Node.start_link(path: path, commit: commit)
      :ok = Link.Node.connect(node, carrier)
      {:ok, [1]} = Link.Node.write(node, [%{agent: "a", kind: "gone", fence: 1, body: %{}}])

  A fact is `%{agent, kind, fence, body}`, and `about:`, an order's number, when it settles one:
  then its kind is the order's outcome.
  """

  @behaviour CodingAgentFramework.Link.Side

  alias CodingAgentFramework.Link.{Side, Wire}
  alias CodingAgentFramework.Store

  @schema """
  CREATE TABLE IF NOT EXISTS node_self (one INTEGER PRIMARY KEY CHECK (one = 1),
    node TEXT NOT NULL, era INTEGER NOT NULL, stored INTEGER NOT NULL,
    written INTEGER NOT NULL, dropped INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS node_orders (n INTEGER PRIMARY KEY, agent TEXT NOT NULL,
    kind TEXT NOT NULL, fence INTEGER NOT NULL, body TEXT NOT NULL, at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS node_facts (n INTEGER PRIMARY KEY, agent TEXT NOT NULL,
    kind TEXT NOT NULL, fence INTEGER NOT NULL, about INTEGER, body TEXT NOT NULL,
    at INTEGER NOT NULL);
  """
  @order [:n, :agent, :kind, :fence, :body, :at]
  @fact [:n, :agent, :kind, :fence, :about, :body, :at]

  @doc """
  Starts the node's side. `knows:` (default `[]`) are the names of what this node can do besides the version, for
  its hello. `runs_with:` (default nil) is what an instance must have the same to start an agent here. With nil the
  hello has none, as that of an older release, and the instance compares the commits.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: Side.start_link(__MODULE__, opts)

  @doc "Gives it a carrier, in place of the one it has."
  @spec connect(GenServer.server(), pid) :: :ok | {:refused, term} | {:unknown, term}
  def connect(node, carrier), do: Side.call(node, {:connect, carrier})

  @doc """
  Stores facts and answers their numbers. A function gets the store and answers the facts, so
  what it writes and its facts are one commit: an offset in an agent's log, for one.
  A function of two gets the connection too (`connection/1`), as it is in that commit.
  """
  @spec write(
          GenServer.server(),
          [map] | (Store.db() -> [map]) | (Store.db(), map | nil -> [map])
        ) ::
          {:ok, [pos_integer]} | {:refused, term} | {:unknown, term}
  def write(node, facts) when is_list(facts), do: write(node, fn _ -> facts end)

  def write(node, fun) when is_function(fun, 1) or is_function(fun, 2),
    do: Side.call(node, {:write, fun})

  @doc "The orders stored past number `n` and not gone yet, oldest first."
  @spec orders(GenServer.server(), non_neg_integer) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def orders(node, n), do: Side.call(node, {:read, &stored(&1.db, n)})

  @doc """
  The orders of `order`'s agent that are stored behind it, oldest first. It reads `db`, so a function
  that `write/2` runs can look in its own transaction, where a call to the node would wait for itself.
  """
  @spec behind(Store.db(), %{:n => pos_integer, :agent => String.t(), optional(any) => any}) ::
          [map]
  def behind(db, %{n: n, agent: agent}), do: db |> stored(n) |> Enum.filter(&(&1.agent == agent))

  @doc """
  The connection that the node has, or nil while it carries nothing: `%{name, knows}`, as `Link.connection/1`.
  `name` is nil when the instance is of a release that names none, and `knows` is what the instance knows.
  """
  @spec connection(GenServer.server()) ::
          {:ok, %{name: String.t() | nil, knows: [String.t()]} | nil}
          | {:refused, term}
          | {:unknown, term}
  def connection(node), do: Side.call(node, :connection)

  @doc "Its state, its store's id, the instance's commit and the cursors."
  @spec status(GenServer.server()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def status(node), do: Side.call(node, :status)

  defp stored(db, n) do
    for order <- Store.select(db, "node_orders", @order, "n > ?1 ORDER BY n", [n]),
        do: %{order | body: JSON.decode!(order.body)}
  end

  @impl true
  def open(opts) do
    with {:ok, db} <- Store.open(Keyword.fetch!(opts, :path), @schema) do
      id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      first = [one: 1, node: id, era: 0, stored: 0, written: 0, dropped: 0]
      Store.insert(db, "node_self", first, "ON CONFLICT DO NOTHING")
      columns = [:node, :era, :stored, :written, :dropped]
      [self] = Store.select(db, "node_self", columns, "one = 1", [])
      own = %{db: db, commit: Keyword.fetch!(opts, :commit), runs_with: opts[:runs_with]}
      {:ok, Map.merge(self, own)}
    end
  end

  @impl true
  def first?, do: true

  @impl true
  def hello(s, _state) do
    s
    |> Map.take([:commit, :node, :era, :stored, :written, :dropped])
    |> Map.put(:v, Wire.version())
    |> Map.merge(if s.runs_with, do: %{runs_with: s.runs_with}, else: %{})
  end

  # The instance judged the two stores and says how. What it applied may be dropped here.
  @impl true
  def greeted(s, %{"state" => "up", "node" => node, "era" => era, "applied" => applied})
      when node == s.node and s.era in [0, era] and applied in s.dropped..s.written//1,
      do: {:up, s |> keep(era: era) |> said(applied), []}

  def greeted(s, %{"state" => word}) when word in ["ahead", "behind", "stuck"],
    do: {String.to_existing_atom(word), s, []}

  def greeted(_, _), do: {:refused, :bad_hello}

  @impl true
  def store(s, fun) do
    Side.atomic(s.db, fn ->
      {numbers, last} =
        Enum.map_reduce(fun.(s.db), s.written, fn fact, last ->
          # The longest age that the row can be sent with.
          Side.fits!(last + 1, fact |> Map.put_new(:about, nil) |> Map.put(:age, -now()))
          fields = [about: fact[:about], body: Store.text(fact.body), at: now()]
          Store.insert(s.db, "node_facts", [n: last + 1] ++ head(fact) ++ fields)
          {last + 1, last + 1}
        end)

      {numbers, keep(s, written: last)}
    end)
  end

  defp head(row), do: [agent: row.agent, kind: row.kind, fence: row.fence]

  @impl true
  def take(s, n, %{"agent" => a, "kind" => k, "fence" => f, "body" => %{} = body})
      when is_binary(a) and is_binary(k) and is_integer(f) do
    Side.atomic(s.db, fn ->
      order = [n: n, agent: a, kind: k, fence: f, body: Store.text(body), at: now()]
      Store.insert(s.db, "node_orders", order)
      {keep(s, stored: n), []}
    end)
  end

  def take(_, _, _), do: {:refused, :bad_row}

  @impl true
  def said(s, n) when n == s.dropped, do: s

  def said(s, n) do
    Store.transaction(s.db, fn ->
      settled = "SELECT about FROM node_facts WHERE n <= ?1 AND about IS NOT NULL"
      Store.query(s.db, "DELETE FROM node_orders WHERE n IN (#{settled})", [n])
      Store.query(s.db, "DELETE FROM node_facts WHERE n <= ?1", [n])
      keep(s, dropped: n)
    end)
  end

  defp keep(s, [{column, n}]) do
    Store.query(s.db, "UPDATE node_self SET #{column} = ?1", [n])
    Map.put(s, column, n)
  end

  @impl true
  def rows(s, n, limit) do
    for fact <- Store.select(s.db, "node_facts", @fact, "n > ?1 ORDER BY n LIMIT ?2", [n, limit]) do
      {%{n: n, at: at}, row} = Map.split(fact, [:n, :at])
      # Read as it is sent, so a row that is sent again says its age then.
      {n, Map.merge(row, %{body: JSON.decode!(fact.body), age: now() - at})}
    end
  end

  @impl true
  def since(s, n) do
    [[at]] = Store.query(s.db, "SELECT min(at) FROM node_facts WHERE n > ?1", [n])
    at
  end

  @impl true
  def cursors(s), do: %{written: s.written, said: s.dropped, taken: s.stored}

  defp now, do: System.system_time(:millisecond)
end
