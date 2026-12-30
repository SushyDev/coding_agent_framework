defmodule CodingAgentFramework.Link do
  @moduledoc """
  The instance's side of the link to one other host (`model/tla/Link.tla`;
  `docs/build-notes/F-891.md`, B.3): it stores the orders to the host's node until each has its
  outcome, and applies the node's facts, each once and in order.
  `CodingAgentFramework.Link.Side` says what a carrier is, the states and the events.

  Options: `host:`, its name; `path:`, the instance's store file; `commit:`, the app's build;
  `notify:`; `ask:` and `answer:`, 10 s and 30 s in ms, the bounds of the question to a node that
  says nothing (`Link.Side`, "A node that hangs"); and two functions that run inside this process's
  transaction, on its connection:

  - `apply:`, `fun.(db, fact)`, writes what a fact changes. The cursor over the facts moves in the
    same commit (rule 4). `fact` is `%{n, agent, kind, fence, body, age, order}`, `order` the row of the
    order it settles as it was before, or nil. `age` is how many ms the fact was stored when the node
    sent it, by the node's clock alone. It is negative when that clock was set back, and nil from a node
    that does not say it.
  - `lost:`, `fun.(db, orders)`, is called when the node comes back with another store (rule 8).
    `orders` are those with no outcome. Each is `unknown` now: the lost store may have carried it
    out.
  - `passed:`, `fun.(db, fact)`, is called when a person passes over a fact that `apply:` refused
    (rule 11). It writes what is not known any more. The order it was about is `unknown` now. It is
    not called for a fact with no agent, kind or fence. It answers one more value, `{:ok, orders,
    cues, reads}`: `reads`, a map, is what its rows say from then on, which is kept with the fact.

  Each answers `{:ok, orders, cues}`: the orders that follow, for `lost:` the first ones of the new
  numbering, and what to announce once all of it is saved. `{:refused, reason}` (a kind of fact
  this build does not know, for one), a raise or any other answer undoes it all, and the link is
  stuck there (`Link.Side`, "States").

  **What a callback may do.** `Link` names no other part's table: a callback calls the owning
  part's functions, with `db`. None of them opens a transaction: this one is open, SQLite refuses
  a second inside it, and the link is stuck with a `MatchError` of `Store`. Each write compares in
  the statement itself (the row's status or fence in its `WHERE`), or with a value read inside this
  same transaction, which holds the write lock. A value read before it is not safe: the owner may
  have written the same row on its own connection. An owner that keeps rows in memory reads them
  again on the cue. A callback calls no other process, no file and no host.

      {:ok, link} = Link.start_link(host: "mac", path: path, commit: c,
        apply: apply, lost: lost, passed: passed)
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
  CREATE TABLE IF NOT EXISTS link_passed (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    era INTEGER NOT NULL, n INTEGER NOT NULL, node TEXT NOT NULL, agent TEXT, kind TEXT,
    fact TEXT NOT NULL, reason TEXT NOT NULL, reads TEXT NOT NULL, who TEXT NOT NULL,
    at INTEGER NOT NULL,
    UNIQUE (host, era, n));
  CREATE TABLE IF NOT EXISTS link_removed (host TEXT PRIMARY KEY, at INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS link_replaced (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    era INTEGER NOT NULL, first INTEGER NOT NULL, last INTEGER NOT NULL, at INTEGER NOT NULL);
  """
  @node [:node, :era, :written, :acked, :applied]
  @order [:n, :agent, :kind, :fence, :body, :at, :outcome]
  @passed [:id, :node, :n, :agent, :kind, :fact, :reason, :reads, :who, :at]

  # `answer` is longer than the node may take over two lines: each may wait 2 s for its store.
  @quiet [ask: 10_000, answer: 30_000]
  # An attempt to open waits this long, then up to `Store.busy_bound/0` for its transaction: 3 s in
  # all, under the 5 s of a call that waits for it.
  @open [open: 1_000]

  @doc "Starts the instance's side for one host."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: Side.start_link(__MODULE__, Keyword.merge(@open ++ @quiet, opts))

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

  @doc """
  The connection that the link has, or nil while it carries nothing: `%{name, knows}`. `name` is what the
  instance named it, another one each time, and `knows` what the node's hello says that it knows.
  """
  @spec connection(GenServer.server()) ::
          {:ok, %{name: String.t(), knows: [String.t()]} | nil}
          | {:refused, term}
          | {:unknown, term}
  def connection(link), do: Side.call(link, :connection)

  @doc """
  The fact the link is stuck at, or nil: `%{node, n, row, reason, at}`. `row` is the whole fact as the
  node sent it, `reason` why it was refused, and `at` when, in ms.
  """
  @spec held(GenServer.server()) :: {:ok, map | nil} | {:refused, term} | {:unknown, term}
  def held(link), do: Side.call(link, :held)

  @doc """
  Passes over the fact the link is stuck at, for `who`, a person (rule 11). `fact` is `%{node, n}` of
  what `held/1` answered: a lost store numbers from 1 again, so the number alone may be another
  fact's by then. In one commit the act is kept, a row of `link_passed` with the whole fact and
  `who`, the fact's order is `unknown`, `passed:` is called and the cursor moves past the fact. Then
  the link lets its carrier go, and the facts behind that one come after the next hello.

  Answers `{:ok, n}`, and the same with no second act for a fact that was passed over before, so ask
  again after an `unknown`. `{:refused, :not_stuck}`, or `{:refused, {:stuck_at, %{node, n}}}` for
  another fact than the one it is stuck at now; or what `passed:` refused, and then nothing changed.

      {:ok, %{node: node, n: n}} = Link.held(link)
      {:ok, ^n} = Link.pass(link, %{node: node, n: n}, "sam")
  """
  @spec pass(GenServer.server(), %{node: String.t(), n: pos_integer}, String.t()) ::
          {:ok, pos_integer} | {:refused, term} | {:unknown, term}
  def pass(link, %{node: node, n: n}, who)
      when is_binary(node) and is_integer(n) and is_binary(who),
      do: Side.call(link, {:pass, node, n, who})

  @doc """
  The newest `limit` facts that were passed over, newest first, each `%{id, node, n, agent, kind,
  fact, reason, reads, who, at}`. `fact` is the whole of it, as the node sent it. `reads` is what the
  instance's rows said right after: `order`, the number and the outcome of the order it was about,
  and what `passed:` answered.
  """
  @spec passed(GenServer.server(), pos_integer) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def passed(link, limit) do
    Side.call(
      link,
      {:read,
       fn s ->
         where = "host = ?1 ORDER BY id DESC LIMIT ?2"
         rows = Store.select(s.db, "link_passed", @passed, where, [s.host, limit])
         for r <- rows, do: %{r | fact: JSON.decode!(r.fact), reads: JSON.decode!(r.reads)}
       end}
    )
  end

  @doc """
  A person removes the host (`model/tla/HostSeat.tla`, rule 9). In one commit each order with no outcome
  is `unknown` with the detail `removed`, and `fun.(db, orders)` writes what that means for its owner.
  `orders` are those, as they were. One that the node never said it stored is among them: that word may
  be what was lost, so it may still run there.

  Then the carrier is let go. From then on the link takes no carrier and no order, also after a
  restart: `{:refused, :removed}`. So a fact that comes later is not applied, and the node, which hears
  no word that it is stored, keeps it.

  `fun` answers `{:ok, answer, cues}`, and this `{:ok, answer}`. When it answers or throws
  `{:refused, reason}`, nothing has changed. After an `unknown`, `removed?/2` says whether it was done.

      {:ok, 2} = Link.remove(link, fn _db, orders -> {:ok, length(orders), []} end)
      {:refused, :removed} = Link.connect(link, carrier)
  """
  @spec remove(GenServer.server(), (Store.db(), [map] -> {:ok, term, list} | {:refused, term})) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def remove(link, fun) when is_function(fun, 2), do: Side.call(link, {:remove, fun})

  @doc """
  The orders of one kind for an agent on `host` whose id is over `id`, the oldest first, as `%{id, n, fence, body,
  at, outcome, detail}`. They are read in the store `db`, which a link has opened before. `outcome` is nil for an
  open one. `detail` is the body of the fact that settled it, or `%{"reason" => word}` when none did.
  """
  @spec orders(Store.db(), String.t(), String.t(), String.t(), non_neg_integer) :: [map]
  def orders(db, host, agent, kind, id) do
    columns = [:id, :n, :fence, :body, :at, :outcome, :detail]
    where = "host = ?1 AND agent = ?2 AND kind = ?3 AND id > ?4 ORDER BY id"

    for o <- Store.select(db, "link_orders", columns, where, [host, agent, kind, id]),
        do: %{o | body: JSON.decode!(o.body), detail: detail(o.detail)}
  end

  defp detail(nil), do: nil

  # `close/2` writes a bare word.
  defp detail(text) do
    case JSON.decode(text) do
      {:ok, %{} = body} -> body
      _ -> %{"reason" => text}
    end
  end

  @doc "Whether `host` was removed, by the instance's store `db`, which a link has opened before."
  @spec removed?(Store.db(), String.t()) :: boolean
  def removed?(db, host),
    do: Store.query(db, "SELECT 1 FROM link_removed WHERE host = ?1", [host]) != []

  @doc """
  Whether `take_back/3` replaced orders of `host` at `since` or later, in wall-clock ms. An order that `orders/5`
  does not have may be one of them, and the host may have had it.
  """
  @spec replaced?(Store.db(), String.t(), integer) :: boolean
  def replaced?(db, host, since) do
    sql = "SELECT 1 FROM link_replaced WHERE host = ?1 AND at >= ?2 LIMIT 1"
    Store.query(db, sql, [host, since]) != []
  end

  @doc """
  A person takes a removed host back (`model/tla/LinkReturn.tla`). In one commit:

  - each order that the node never confirmed keeps its number and is `instead`, `%{kind, body}`, from then on,
    for the agent and fence it had. So no number is missing, and what the host never got does not go out
    late. Its outcome stays `unknown` with the detail `removed`. What it said before is gone;
  - `fun.(db, first)` answers `{:ok, orders, answer, cues}`. Its orders go behind those, and `first` is the
    number of the first one. No number before it is new to the host for sure.

  The node may have had the first form of an order that was replaced. So its word on that number is taken,
  and no callback hears of it.

  The link takes a carrier again. Refused `:not_removed` for any other host. After `{:refused, reason}`,
  nothing has changed. After an `unknown`, `removed?/2` says whether it was done.

      {:ok, _} = Link.take_back(link, %{kind: "end", body: %{}}, fn _db, first -> {:ok, [], first, []} end)
  """
  @spec take_back(GenServer.server(), %{kind: String.t(), body: map}, (Store.db(), pos_integer ->
                                                                         {:ok, [map], term, [map]}
                                                                         | {:refused, term})) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def take_back(link, instead, fun), do: Side.call(link, {:take_back, instead, fun})

  @doc "The orders with no outcome yet, the oldest first, each `%{n, agent, kind, fence, body, at, outcome}`."
  @spec open_orders(GenServer.server()) :: {:ok, [map]} | {:refused, term} | {:unknown, term}
  def open_orders(link), do: Side.call(link, {:read, &unsettled_orders/1})

  @doc """
  Its state, the node's id and commit, the `runs_with` that its hello told or nil, and the cursors. `hello` is a
  reference of the hello that the state comes from, another for each, and nil with none. So a caller can tell a new
  hello from the one before.
  """
  @spec status(GenServer.server()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def status(link), do: Side.call(link, :status)

  @impl true
  def open(opts) do
    [host, path] = Enum.map([:host, :path], &Keyword.fetch!(opts, &1))

    with {:ok, db} <- Store.open(path, @schema, wait: Keyword.fetch!(opts, :open)),
         {:ok, node} <- joined(db, path, host) do
      given = Map.new([:commit, :apply, :lost, :passed], &{&1, Keyword.fetch!(opts, &1)})
      {:ok, node |> Map.merge(given) |> Map.merge(%{db: db, host: host})}
    end
  end

  # The host's row, made at its first open. One transaction, so one wait for the write lock.
  defp joined(db, path, host) do
    Store.transaction(db, fn ->
      first = [host: host, era: 1, written: 0, acked: 0, applied: 0]
      Store.insert(db, "link_nodes", first, "ON CONFLICT DO NOTHING")
      [node] = Store.select(db, "link_nodes", @node, "host = ?1", [host])
      {:ok, Map.put(node, :removed, removed?(db, host))}
    end)
  rescue
    busy in Store.Busy ->
      :ok = Store.let_go(db)
      {:refused, {:sqlite, {:busy, path, busy.waited}}}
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
        open = close(s, "store_lost")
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

  @impl true
  def close_for_good(s, fun) do
    Side.atomic(s.db, fn ->
      open = close(s, "removed")
      Store.insert(s.db, "link_removed", host: s.host, at: System.system_time(:millisecond))

      case fun.(s.db, open) do
        {:ok, answer, cues} when is_list(cues) -> {answer, %{s | removed: true}, cues}
        {:refused, reason} -> throw({:refused, reason})
        _ -> throw({:refused, :bad_answer})
      end
    end)
  end

  @impl true
  def open_again(s, instead, fun) do
    Side.atomic(s.db, fn ->
      if s.written > s.acked, do: replace(s, instead)
      Store.query(s.db, "DELETE FROM link_removed WHERE host = ?1", [s.host])

      case fun.(s.db, s.written + 1) do
        {:ok, orders, answer, cues} when is_list(orders) and is_list(cues) ->
          {_, s} = append(%{s | removed: false}, orders)
          {answer, keep(s, []), cues}

        {:refused, reason} ->
          throw({:refused, reason})

        _ ->
          throw({:refused, :bad_answer})
      end
    end)
  end

  defp replace(s, %{kind: kind, body: body}) do
    sql =
      "UPDATE link_orders SET kind = ?4, body = ?5 WHERE host = ?1 AND era = ?2 AND n > ?3"

    Store.query(s.db, sql, [s.host, s.era, s.acked, kind, Store.text(body)])
    row = [host: s.host, era: s.era, first: s.acked + 1, last: s.written]
    Store.insert(s.db, "link_replaced", row ++ [at: System.system_time(:millisecond)])
  end

  defp replaced?(_s, nil), do: false

  defp replaced?(s, n) do
    sql =
      "SELECT 1 FROM link_replaced WHERE host = ?1 AND era = ?2 AND ?3 BETWEEN first AND last LIMIT 1"

    Store.query(s.db, sql, [s.host, s.era, n]) != []
  end

  # Each order with no outcome is unknown from here. Answers them as they were.
  defp close(s, why) do
    open = unsettled_orders(s)
    Store.query(s.db, "UPDATE link_orders SET #{unsettled(3)}", [s.host, s.era, "unknown", why])
    open
  end

  defp unsettled_orders(s), do: orders(s, "outcome IS NULL ORDER BY n", [])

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

  @impl true
  def take(s, n, row) do
    with {:ok, fact, about} <- shaped(n, row) do
      Side.atomic(s.db, fn ->
        if replaced?(s, about) do
          {keep(s, applied: n), []}
        else
          order = if about, do: settle(s, about, fact.kind, fact.body)
          applied(s, s.apply, Map.put(fact, :order, order))
        end
      end)
    end
  end

  defp shaped(
         n,
         %{
           "agent" => a,
           "kind" => k,
           "fence" => f,
           "about" => about,
           "body" => %{} = body
         } = row
       )
       when is_binary(a) and is_binary(k) and is_integer(f) and
              (is_nil(about) or is_integer(about)) do
    case row["age"] do
      age when is_nil(age) or is_integer(age) ->
        {:ok, %{n: n, agent: a, kind: k, fence: f, body: body, age: age}, about}

      _ ->
        {:refused, :bad_row}
    end
  end

  defp shaped(_, _), do: {:refused, :bad_row}

  defp applied(s, fun, fact) do
    {orders, cues} = answer!(fun.(s.db, fact))
    {_, s} = append(s, orders)
    {keep(s, applied: fact.n), cues}
  end

  # Link.tla's Pass. What the fact said is not known here, whatever its kind claims.
  @impl true
  def pass_over(s, %{n: n, row: row} = held, who) do
    Side.atomic(s.db, fn ->
      {orders, cues, reads} =
        case shaped(n, row) do
          {:ok, fact, about} -> unknown(s, fact, about)
          {:refused, :bad_row} -> {[], [], %{}}
        end

      Store.insert(s.db, "link_passed", kept(s, held, reads, who))
      {_, s} = append(s, orders)
      {keep(s, applied: n), cues}
    end)
  end

  @impl true
  def passed_over?(s, node, n) do
    sql = "SELECT 1 FROM link_passed WHERE host = ?1 AND node = ?2 AND n = ?3"
    Store.query(s.db, sql, [s.host, node, n]) != []
  end

  defp unknown(s, fact, about) do
    order = if about, do: settle(s, about, "unknown", %{"reason" => "passed"})

    case s.passed.(s.db, Map.put(fact, :order, order)) do
      {:ok, orders, cues, %{} = reads} when is_list(orders) and is_list(cues) ->
        # An order that had its outcome before keeps it.
        now =
          if order, do: %{order: %{n: order.n, outcome: order.outcome || "unknown"}}, else: %{}

        {orders, cues, Map.merge(reads, now)}

      {:refused, reason} ->
        throw({:refused, reason})

      _ ->
        throw({:refused, :bad_answer})
    end
  end

  defp kept(s, held, reads, who) do
    named = for c <- [:agent, :kind], do: {c, text(held.row, Atom.to_string(c))}
    fact = [fact: Store.text(held.row), reason: inspect(held.reason), reads: Store.text(reads)]
    at = System.system_time(:millisecond)
    [host: s.host, era: s.era, n: held.n, node: s.node, who: who, at: at] ++ named ++ fact
  end

  defp text(%{} = row, key), do: if(is_binary(row[key]), do: row[key])
  defp text(_, _), do: nil

  defp settle(s, n, outcome, body) do
    order = s |> orders("n = ?3", [n]) |> List.first()
    args = [s.host, s.era, n, outcome, Store.text(body)]
    Store.query(s.db, "UPDATE link_orders SET #{unsettled(4)} AND n = ?3", args)
    order
  end

  @impl true
  def said(s, n), do: keep(s, acked: n)

  @impl true
  def rows(s, n, limit) do
    for o <- orders(s, "n > ?3 ORDER BY n LIMIT ?4", [n, limit]),
        do: {o.n, Map.take(o, [:agent, :kind, :fence, :body])}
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
