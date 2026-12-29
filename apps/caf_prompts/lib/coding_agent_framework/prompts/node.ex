defmodule CodingAgentFramework.Prompts.Node do
  @moduledoc """
  Tells the instance what the headless agents of a node ask of a person, and gives them the answers (F-891,
  unit 9; `model/tla/HostPrompt.tla`, the node's half). It runs on a node only. `CodingAgentFramework.Prompts.Hosts`
  is the other half.

  A request is a `can_use_tool` line in the agent's log, which `CodingAgentFramework.Stream` folds. This process
  reads the folds and the orders `decide`. It writes two tables in the node's store, each in one commit with the
  facts that tell it (`CodingAgentFramework.Link.Node.write/2`):

  - `node_asked`: the requests that the instance was told of and that still wait. The row goes with the fact `over`.
  - `node_decides`: the answers that were taken. `marked` until the fold says what ended the request, then `over`.

  | The request in the fold | The outcome of its answer |
  | --- | --- |
  | `answered`: the process read the answer | `done` |
  | `canceled`: something else ended it | `refused` |
  | `lost`: the process ended and said nothing | `unknown` |

  **An answer is refused** when its request waits no more, or when the agent has an open end `now`. The look is in
  the transaction that marks the answer, so none is taken for an agent that nobody wants. An end that is stored
  after the mark refuses nothing. An end `after_messages` does not refuse either: it waits for the turn, and the
  turn waits for this answer.

  **A marked answer goes to `Stream` once.** `Stream` marks the request `answering` before it writes the line, and
  refuses an answer to one that is not `held`. So after a restart an answer whose request is still `held` was never
  given, and is given now.

  **The `request` that is told** is `<session>:<id>`, with the id that Claude Code gave. The instance keeps a row for
  each request that it was told of, and opens none twice. So what is told is never a number of the node's store, which
  starts again when that store is lost.

  The input crosses as JSON text for the eye, cut at `input_bound:`. `Stream` answers with the whole input that
  the fold holds. An input may hold a secret, so no log line has any of it.

  It reads at its start, at `look/1` (an order came), at each cue of `Stream`, and `again_after:` ms after a
  step that failed.

      {:ok, asks} = Prompts.Node.start_link(db: path, host: "linux-1", agents: agents, stream: stream,
        orders: fn -> Link.Node.orders(link, 0) end, behind: &Link.Node.behind/2,
        write: &Link.Node.write(link, &1))
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.{Store, Stream}
  alias CodingAgentFramework.Sessions.{Agents, Orders}
  alias CodingAgentFramework.Store.{Queued, Skip}

  @again 5_000
  # The most JSON that an input takes which a card shows whole (`Sessions.Menu.input/1`): twice the card's
  # 65,536 bytes, for quotes, and the braces.
  @input_bound 131_074
  @waits [:held, :answering]
  @schema """
  CREATE TABLE IF NOT EXISTS node_asked (session TEXT NOT NULL, request TEXT NOT NULL, agent TEXT NOT NULL,
    fence INTEGER NOT NULL, PRIMARY KEY (session, request));
  CREATE TABLE IF NOT EXISTS node_decides (n INTEGER PRIMARY KEY, session TEXT, request TEXT,
    state TEXT NOT NULL);
  """

  @doc """
  Starts it. Options: `db:`, the node's store; `host:`, the host its rows name; `agents:`, its agents' rows
  (`CodingAgentFramework.Sessions.Agents`); `stream:`; `orders:`, a function that answers `{:ok, orders}`, every
  order not gone yet; `behind:`, as `CodingAgentFramework.Link.Node.behind/2`, which reads the store it is given;
  `write:`, a function of a function of the store that answers facts, which runs it in one transaction and answers
  `{:ok, numbers}` or why not; and optionally `again_after:` (ms, #{@again} by default) and `input_bound:` (bytes,
  #{@input_bound} by default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The bytes of a request's input that a node sends by default: each input that a card shows whole."
  @spec input_bound() :: pos_integer
  def input_bound, do: @input_bound

  @doc "What it reads, for `Cues`: `stream:<host>`."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(stream:*), cue: &cue/2}

  @doc "Hands it a cue: the folds with these ids are read again. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(asks, %{ids: ids}), do: GenServer.cast(asks, {:cue, ids})

  @doc "Tells it that an order came. Answers `:ok` at once."
  @spec look(GenServer.server()) :: :ok
  def look(asks), do: GenServer.cast(asks, :look)

  @impl true
  def init(opts) do
    with {:ok, _} <- Stream.Table.open(Keyword.fetch!(opts, :db)),
         {:ok, db} <- Store.open(opts[:db], @schema) do
      given =
        Map.new(~w(host agents stream orders behind write)a, &{&1, Keyword.fetch!(opts, &1)})

      own = %{
        db: db,
        again: Keyword.get(opts, :again_after, @again),
        bound: Keyword.get(opts, :input_bound, @input_bound),
        timer: nil,
        # Whether a step of this look failed, so that another look must follow.
        owed: false
      }

      {:ok, Map.merge(given, own), {:continue, :all}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:all, s), do: {:noreply, look_at(s, :all)}

  @impl true
  def handle_cast({:cue, ids}, s), do: {:noreply, look_at(s, ids)}
  # An order changes no fold, and `Stream` cues each that changed.
  def handle_cast(:look, s), do: {:noreply, look_at(s, [])}

  @impl true
  def handle_info(:again, s) do
    Queued.take(:again)
    {:noreply, look_at(%{s | timer: nil}, :all)}
  end

  # A look that an earlier failure asked for still comes: this one may not have read that fold.
  defp look_at(s, what) do
    s = Skip.tick(__MODULE__, %{s | owed: false}, &steps(&1, what))
    late? = s.owed or s.busy.streak > 0
    if late? and s.timer == nil, do: again(s), else: s
  end

  defp again(s), do: %{s | timer: Process.send_after(self(), :again, s.again)}

  defp steps(s, what) do
    s = s |> folds(what) |> Enum.reduce(s, &tell/2)

    case s.orders.() do
      {:ok, orders} -> orders |> Enum.filter(&(&1.kind == "decide")) |> decide(s)
      no -> owe(s, "the orders are not read", no)
    end
  end

  # Each session with its requests by id. A fold that can't be read says nothing, so its requests stay.
  defp folds(s, :all) do
    case Stream.Table.rows(s.db, s.host) do
      {:ok, %{rows: rows, unreadable: unreadable}} ->
        there = unreadable ++ Enum.map(rows, & &1.session)
        # A session that is followed no more ended, and nothing says what became of its requests.
        gone = "SELECT DISTINCT session FROM node_asked"
        gone = for [session] <- Store.query(s.db, gone, []), session not in there, do: session
        Enum.map(rows, &{&1.session, &1.requests}) ++ Enum.map(gone, &{&1, %{}})

      :unread ->
        []
    end
  end

  defp folds(s, ids) do
    for %{unreadable: false} = row <- Stream.Table.rows_by_id(s.db, s.host, ids),
        do: {row.session, row.requests}
  end

  # HostPrompt.tla's Read and Settle, for one session.
  defp tell({session, requests}, s) do
    asked = asked(s.db, session)
    waits = for {id, %{state: state}} = r <- requests, state in @waits, id not in asked, do: r
    ended = Enum.reject(asked, &waits?(requests[&1]))

    with true <- waits != [] or ended != [],
         {:ok, run} <- run(s, session, waits) do
      facts = fn db ->
        Enum.flat_map(waits, &ask(db, session, run, &1, s.bound)) ++
          Enum.flat_map(ended, &over(db, session, &1, outcome(requests[&1])))
      end

      wrote(s, s.write.(facts), "a request of session #{session} is not told")
    else
      false -> s
      no -> owe(s, "session #{session} has no agent's run", no)
    end
  end

  defp asked(db, session) do
    sql = "SELECT request FROM node_asked WHERE session = ?1"
    for [id] <- Store.query(db, sql, [session]), do: id
  end

  defp waits?(request), do: match?(%{state: state} when state in @waits, request)

  # The agent and the fence that the request is told under.
  defp run(_s, _session, []), do: {:ok, nil}

  defp run(s, session, _waits) do
    with [row | _] <- Agents.in_sessions(s.agents, [session]),
         fence when is_integer(fence) <- Orders.fence(row) do
      {:ok, %{agent: row.name, fence: fence}}
    else
      _ -> {:refused, :no_run}
    end
  end

  defp ask(db, session, run, {id, request}, bound) do
    row = [session: session, request: id, agent: run.agent, fence: run.fence]
    Store.insert(db, "node_asked", row)
    input = JSON.encode!(request[:input])
    text = whole(binary_part(input, 0, min(byte_size(input), bound)))
    body = %{"request" => name(session, id), "tool" => request[:tool_name] || "", "input" => text}
    [Map.merge(run, %{kind: "asked", body: Map.put(body, "cut", text != input)})]
  end

  defp name(session, id), do: session <> ":" <> id

  # The longest valid prefix: a cut inside a character drops that character's bytes.
  defp whole(text) do
    if String.valid?(text), do: text, else: whole(binary_part(text, 0, byte_size(text) - 1))
  end

  # The request's end first, then what became of its answer.
  defp over(db, session, id, outcome) do
    gone = "DELETE FROM node_asked WHERE session = ?1 AND request = ?2 RETURNING agent, fence"
    [[agent, fence]] = Store.query(db, gone, [session, id])

    settled =
      "UPDATE node_decides SET state = 'over' WHERE session = ?1 AND request = ?2 RETURNING n"

    fact = %{agent: agent, fence: fence, kind: "over", body: %{"request" => name(session, id)}}

    [fact] ++
      for [n] <- Store.query(db, settled, [session, id]),
          do: %{agent: agent, fence: fence, kind: outcome, about: n, body: %{}}
  end

  defp outcome(%{state: :answered}), do: "done"
  defp outcome(%{state: :canceled}), do: "refused"
  defp outcome(_lost_or_not_there), do: "unknown"

  defp decide(orders, s) do
    taken = Map.new(Store.query(s.db, "SELECT n, state FROM node_decides", []), &List.to_tuple/1)
    there = for order <- orders, do: order.n
    drop = for {n, "over"} <- taken, n not in there, do: n
    new = for order <- orders, not is_map_key(taken, order.n), do: order
    s = if drop == [], do: s, else: forget(s, drop)
    s = Enum.reduce(new, s, &take/2)
    # Read again, since `new` was marked or refused just now.
    marked = "SELECT n, session, request FROM node_decides WHERE state = 'marked'"
    by_n = Map.new(orders, &{&1.n, &1})

    for [n, session, id] <- Store.query(s.db, marked, []), order = by_n[n], reduce: s do
      s -> put(s, session, id, order)
    end
  end

  # The order of such a row is gone, so nobody asks for its outcome any more.
  defp forget(s, numbers) do
    sql = "DELETE FROM node_decides WHERE n IN (SELECT value FROM json_each(?1))"

    drop = fn db ->
      Store.query(db, sql, [JSON.encode!(numbers)])
      []
    end

    wrote(s, s.write.(drop), "the settled answers are kept")
  end

  # HostPrompt.tla's Mark and Refuse: the looks and the mark are one transaction.
  defp take(order, s) do
    mark = fn db ->
      found = if label(order.body) && not ending?(s, db, order), do: waiting(db, order)
      {session, id} = found || {nil, nil}
      state = if found, do: "marked", else: "over"
      Store.insert(db, "node_decides", n: order.n, session: session, request: id, state: state)
      if found, do: [], else: [refused(order)]
    end

    wrote(s, s.write.(mark), "the answer #{order.n} of #{order.agent} is not taken")
  end

  defp refused(order),
    do: %{agent: order.agent, fence: order.fence, kind: "refused", about: order.n, body: %{}}

  # A stop `now` leaves the agent's fence as it is, so the end may be ahead of the answer too.
  defp ending?(s, db, order) do
    Enum.any?(
      s.behind.(db, %{n: 0, agent: order.agent}),
      &(Orders.now?(&1) and &1.fence >= order.fence)
    )
  end

  # The session and the id of the request that an order names, while it waits.
  defp waiting(db, %{agent: agent, fence: fence, body: %{"request" => name}}) do
    sql =
      "SELECT 1 FROM node_asked WHERE session = ?1 AND request = ?2 AND agent = ?3 AND fence = ?4"

    with [session, id] <- String.split(name, ":", parts: 2),
         [_] <- Store.query(db, sql, [session, id, agent, fence]),
         do: {session, id},
         else: (_ -> nil)
  end

  defp label(%{"request" => id, "allow" => true}) when is_binary(id), do: "allow"

  defp label(%{"request" => id, "deny" => text})
       when is_binary(id) and is_binary(text) and text != "",
       do: {"deny", text}

  defp label(_), do: nil

  # HostPrompt.tla's Put. A fold that says `answering` has it already, and one that says more is told next.
  defp put(s, session, id, order) do
    with %{unreadable: false, requests: %{^id => %{state: :held}}} <-
           Stream.Table.get(s.db, s.host, session),
         {no, _} = answer when no in [:refused, :unknown] <-
           Stream.answer(s.stream, session, id, label(order.body)) do
      owe(s, "the answer #{order.n} of #{order.agent} is not in yet", answer)
    else
      _ -> s
    end
  end

  defp wrote(s, {:ok, _numbers}, _what), do: s
  defp wrote(s, no, what), do: owe(s, what, no)

  defp owe(s, what, no) do
    Logger.warning("prompts: #{what}, and is tried again: #{inspect(no)}")
    %{s | owed: true}
  end
end
