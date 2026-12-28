defmodule CodingAgentFramework.Sessions.Hosts do
  @moduledoc """
  What an instance keeps of its agents on other hosts, as each host's node told it (F-891;
  `model/tla/HostAgents.tla` and `PassedOver.tla`). Three tables of the instance's store. Their one
  writer is the link's transaction: `apply_fact/4` is a function for the `apply:` of
  `CodingAgentFramework.Link`, `lost/3` one for its `lost:`, and `orders/3` one for
  `CodingAgentFramework.Link.write/2`. So a row and the link's cursor are one commit, and no row
  needs the number of its fact. The instance's own agents stay in `agents`, which
  `CodingAgentFramework.Sessions` alone writes.

  **`host_agents`**, one row for each host and agent:

  - `fence`: the agent's fence. A fact of an older one changes nothing here;
  - `status`, `reason`, `session`, `account`, `model`, `started_at`, `ended_at`: the state, from
    `agent` facts alone;
  - `run` and `run_n`: the key and the number of the start that made the run
    (`CodingAgentFramework.Sessions.Orders.key/2`). `run_n` is 0 once the node's store was lost,
    since the numbers begin again;
  - `gone`: that run was told gone. `exited` has the messages whose turn it left with no result;
  - `lost`: the node lost its store while a run of the agent may have lived, or a person passed over
    a fact of the agent (`passed/3`). The next `agent` fact ends it;
  - `start_outcome`, `start_reason`: how the last start under this fence went. It changes no state:
    a start is refused while an earlier run lives, too. `began_n` is the number of the last one that
    was not refused;
  - `end_outcome`, `end_reason`, `end_fence`: how the last end went, under any fence. After an
    `unknown` the process may still run on that host until its node ended it
    (`CodingAgentFramework.Recoveries.Ends`). A start that is done, or the run's `gone`, clears it. A
    later end that is refused does not. A node that could not end it tells `left`: the end stays
    `unknown`, with `["left", tries, reason]` as its reason, and a person ends the process there or
    orders another end.

  A lost store makes the last end of such an agent `unknown`, with the reason `store_lost`: its
  process may live there, and the node knows nothing of it. Neither an end nor a `gone` of that node
  says anything of it, so they leave it. A start that is done clears it, since a node refuses a start
  while a process answers under the agent's name.

  **`host_turns`**, one row for each turn that ended, with its report. A turn is kept whenever it
  comes. `mine` is false for one of an older fence: it is not the agent's any more. A node with a new
  store may tell a turn again, which changes nothing. The turn of a start's first message, or of an end, comes
  once its commands are over. `outside` is then the reply of another message's turn that closed it. `open` names
  the commands that were still open when the process was gone or the node's bound over. `stopped` is `limit` or
  `logged_out` for a turn that ended so: it is no report (`CodingAgentFramework.Sessions.Facts`).
  A turn's number, `turn`, says in which order the node told its turns, not in which they ended: a turn that
  waited comes after later ones. So read a turn by the `messages` it names.

  **`host_messages`**, one row for each message and host it was ordered to, with the link's last
  `word` on it: `done`, `refused`, `unknown`, `late` (it went in after all), or nil while an order for
  it is open. Of the outcomes, only `done` replaces `late`. `hand` is the number of the mark that the
  order was written for (`model/tla/HostMail.tla`): `CodingAgentFramework.Mailbox` reads a word for
  its own hand only. `carrier` is the message whose order had this one in its text. It has the same
  word, from the same commits. `n` is a number that only grows: each write of an order or a word gives
  its row the highest one plus 1, so `words_after/3` reads what is new. A row from before F-972 has
  none until then.

  A turn that names a message says that it went in, so it gives it the word `late` when no word says
  so (`model/tla/HostReply.tla`). `run_over` is why no answer is waited for any more, written once on
  each message that went in, in the commit of what ended its run: `exited` (its process ended in the
  middle of its turn), `gone`, `given_up`, `store_lost`, `passed` (a turn or a `gone` was passed
  over) or `lost`. After any but `exited` its turn may still be told.

  **`host_heads`**, one row for each host and agent: the `head` fact of its newest run (`Heads`), the
  commit its branch was left at or why none came yet. `head/3` answers it only while that run is still
  the agent's.

  Each change answers the cue `host_agents:<host>`, its `ids` the agents' names: the integer ids of a
  node never cross.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "hosts.db")
      iex> alias CodingAgentFramework.Sessions.Hosts
      iex> {:ok, db} = Hosts.open(path)
      iex> Hosts.fence(db, "mac", "app-fix", 1)
      iex> body = %{"status" => "running", "run" => "5f:1:1"}
      iex> fact = %{n: 1, agent: "app-fix", kind: "agent", fence: 1, body: body, order: nil}
      iex> Hosts.apply_fact(db, "ws", "mac", fact)
      {:ok, [], [%{topic: "host_agents:mac", ids: ["app-fix"]}]}
      iex> %{status: "running", gone: false, lost: false} = Hosts.agent(db, "mac", "app-fix")
      iex> Hosts.apply_fact(db, "ws", "mac", %{fact | fence: 2})
      {:refused, {:not_ordered, "app-fix", 2}}
  """

  alias CodingAgentFramework.Sessions.Orders
  alias CodingAgentFramework.Store

  require Logger

  @state ~w(status reason session account model started_at ended_at)a
  @agent [:host, :agent, :fence] ++
           @state ++
           ~w(run run_n gone exited lost start_outcome start_reason began_n)a ++
           ~w(end_outcome end_reason end_fence)a
  @turn_body ~w(turn report cut size subtype is_error error outside stopped)a
  @turn ~w(id host agent turn_id fence mine messages)a ++ @turn_body ++ ~w(open log_offset at)a
  @message ~w(message host agent word reason at hand carrier run_over way)a
  # The orders that carry a message.
  @messages ~w(message now)

  @outcomes ~w(done refused unknown)
  # The words that say that a message went in.
  @went_in ~w(done late)
  @here "host = ?1 AND agent = ?2"
  # A message that went in, whose run is not over, and that no turn names yet, nor the message it went in with.
  # The turns are read once, not once for each message.
  @turned "(SELECT j.value FROM host_turns t, json_each(t.messages) j WHERE t.host = ?1 AND t.agent = ?2)"
  @no_turn "word IN ('done', 'late') AND run_over IS NULL AND message NOT IN #{@turned} " <>
             "AND (carrier IS NULL OR carrier NOT IN #{@turned})"
  # The reason of an `unknown` that only a start that is done clears.
  @left "store_lost"

  # `Mailbox` keeps the last id of `host_turns` that it read (F-931). The table has no AUTOINCREMENT,
  # so an id is used twice once the newest row is removed. Nothing removes a row. A sweep that comes
  # later must leave the newest one, and the row of `host_messages` with the highest `n`.
  @schema """
  CREATE TABLE IF NOT EXISTS host_agents (host TEXT NOT NULL, agent TEXT NOT NULL,
    fence INTEGER NOT NULL, status TEXT, reason TEXT, session TEXT, account TEXT, model TEXT,
    started_at INTEGER, ended_at INTEGER, run TEXT, run_n INTEGER NOT NULL DEFAULT 0,
    gone INTEGER NOT NULL DEFAULT 0, exited TEXT, lost INTEGER NOT NULL DEFAULT 0,
    start_outcome TEXT, start_reason TEXT, began_n INTEGER, end_outcome TEXT, end_reason TEXT,
    end_fence INTEGER, PRIMARY KEY (host, agent));
  CREATE TABLE IF NOT EXISTS host_turns (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    agent TEXT NOT NULL, turn_id TEXT NOT NULL, fence INTEGER NOT NULL, mine INTEGER NOT NULL,
    messages TEXT NOT NULL, turn INTEGER NOT NULL, report TEXT, cut INTEGER, size INTEGER,
    subtype TEXT, is_error INTEGER, error TEXT, log_offset INTEGER, at INTEGER NOT NULL,
    UNIQUE (host, agent, turn_id));
  CREATE INDEX IF NOT EXISTS host_turns_in_order ON host_turns (host, agent, id);
  CREATE TABLE IF NOT EXISTS host_messages (message TEXT NOT NULL, host TEXT NOT NULL,
    agent TEXT NOT NULL, word TEXT, reason TEXT, at INTEGER NOT NULL, PRIMARY KEY (message, host));
  CREATE INDEX IF NOT EXISTS host_messages_by_agent ON host_messages (host, agent);
  CREATE TABLE IF NOT EXISTS host_heads (host TEXT NOT NULL, agent TEXT NOT NULL, run TEXT NOT NULL,
    body TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (host, agent));
  """
  # F-929, F-931, F-937 and F-972, for a store that has the table already.
  @added [
    host_messages: ["hand INTEGER", "carrier TEXT", "run_over TEXT", "way TEXT", "n INTEGER"],
    host_turns: ["outside TEXT", "open TEXT", "stopped TEXT"]
  ]
  @indexes """
  CREATE INDEX IF NOT EXISTS host_messages_carried ON host_messages (host, carrier)
    WHERE carrier IS NOT NULL;
  CREATE INDEX IF NOT EXISTS host_messages_new ON host_messages (n) WHERE n IS NOT NULL;
  """

  @doc "Opens the instance's store with the three tables, before a `Link` writes them."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added, then: @indexes)

  @doc """
  Moves the agent's fence to `fence`, in the transaction that writes the first order under it. A
  fence that moves clears the state: the run before is not the agent's any more. A give-up
  calls it too, and writes an end under the old fence. The same fence changes nothing.
  """
  @spec fence(Store.db(), String.t(), String.t(), integer) ::
          :ok | {:refused, {:old_fence, integer}}
  def fence(db, host, agent, fence) do
    case agent(db, host, agent) do
      %{fence: ^fence} ->
        :ok

      %{fence: now} when now > fence ->
        {:refused, {:old_fence, now}}

      # What is known of the last end is of the run before, and stays.
      row ->
        run_over(db, host, agent, "given_up")
        ended = Map.take(row || %{}, [:end_outcome, :end_reason, :end_fence])

        Store.upsert(
          db,
          "host_agents",
          [host: host, agent: agent, fence: fence] ++ Map.to_list(ended)
        )
    end
  end

  @doc """
  Prepares orders for `host`, in the transaction that stores them, and answers them:

      Link.write(link, &Hosts.orders(&1, "mac", [order]))

  A `start` brings the agent's fence. A message, also the first one of a start, has no word from
  then on (`PassedOver.tla`, rule 7). A message may bring two more, which its order does not keep
  (`HostMail.tla`, rule 2): `hand`, the number of its mark, and `rides`, `{uuid, hand}` of each
  message that its text has besides its own. It throws a refusal, which `Link.write/2` answers, and
  nothing is stored:

  - `{:hand_taken, message, hand}`: an order for that hand, or a later one, was written before.
  - `{:went_in, message, host}`: the word on that message is `late` or `done`, on this host or
    another. The caller's look at the word may be older than the fact that said so.
  - `{:old_fence, now}`: a start, a message or an interrupt under an older fence. The node may still run the agent
    that was given up, and would take it. An end under one goes out.
  - `{:not_ordered, agent, fence}`: no start was ordered for that agent and fence.
  """
  @spec orders(Store.db(), String.t(), [map]) :: [map]
  def orders(db, host, orders) do
    for order <- orders do
      message = message(order)
      rides = Map.get(order, :rides, [])

      with :ok <- not_in(db, [message | Enum.map(rides, &elem(&1, 0))]),
           :ok <- not_taken(db, host, message, order[:hand]),
           :ok <- under(db, host, order) do
        if message, do: opened(db, host, order.agent, {message, order[:hand]}, rides)
        Map.drop(order, [:hand, :rides])
      else
        refused -> throw(refused)
      end
    end
  end

  defp not_in(db, messages) do
    Enum.find_value(messages, :ok, fn message ->
      with %{host: host} <- Enum.find(words(db, message), &(&1.word in @went_in)),
           do: {:refused, {:went_in, message, host}}
    end)
  end

  defp not_taken(_db, _host, _message, nil), do: :ok

  defp not_taken(db, host, message, hand) do
    taken? = Enum.any?(words(db, message), &(&1.host == host and (&1.hand || 0) >= hand))
    if taken?, do: {:refused, {:hand_taken, message, hand}}, else: :ok
  end

  # What this message carried under an earlier hand follows it no more.
  defp opened(db, host, agent, {message, hand}, rides) do
    sql = "UPDATE host_messages SET carrier = NULL WHERE host = ?1 AND carrier = ?2"
    Store.query(db, sql, [host, message])

    for {m, hand, carrier} <- [{message, hand, nil} | for({m, h} <- rides, do: {m, h, message})] do
      # The write replaces the row, and the number it had goes with it. If that was the highest, the
      # next word would get a number that a reader has passed. So an order takes a new one too.
      row = [message: m, host: host, agent: agent, at: now(), hand: hand, carrier: carrier]
      Store.upsert(db, "host_messages", [n: last_word(db) + 1] ++ row)
    end
  end

  defp under(db, host, %{kind: "start"} = order), do: fence(db, host, order.agent, order.fence)

  defp under(db, host, %{kind: kind, fence: fence} = order) do
    case known(db, host, order) do
      {:ok, %{fence: now}} when kind in ["interrupt" | @messages] and now > fence ->
        {:refused, {:old_fence, now}}

      {:ok, _} ->
        :ok

      refused ->
        refused
    end
  end

  @doc """
  Writes what a node's fact changes, on the link's connection and in its transaction. `own` is the
  instance's own host, whose agents are `Sessions`' rows: a fact of it is refused. So is a kind that
  is not known here, a body out of shape, an outcome with no order, and a fact of an agent or a fence
  that no order was written for. Then the link is stuck in sight, and nothing is lost.
  """
  @spec apply_fact(Store.db(), String.t(), String.t(), map) ::
          {:ok, [], [map]} | {:refused, term}
  def apply_fact(_db, own, own, _fact), do: {:refused, {:own_host, own}}

  def apply_fact(db, _own, host, fact) do
    with :ok <- shape(fact),
         {:ok, row} <- known(db, host, fact) do
      write(db, host, fact, fact.fence == row.fence)
      {:ok, [], cues(host, [fact.agent])}
    end
  end

  defp known(db, host, %{agent: agent, fence: fence}) do
    case agent(db, host, agent) do
      %{fence: now} = row when now >= fence -> {:ok, row}
      _ -> {:refused, {:not_ordered, agent, fence}}
    end
  end

  defp cues(_host, []), do: []
  defp cues(host, agents), do: [%{topic: "host_agents:#{host}", ids: agents}]

  defp shape(%{kind: kind, order: nil}) when kind in @outcomes, do: {:refused, :no_order}
  defp shape(%{kind: kind}) when kind in @outcomes, do: :ok

  defp shape(%{kind: kind, body: body}) when kind in ~w(agent turn gone late head left),
    do: if(shape?(kind, body), do: :ok, else: {:refused, {:bad_fact, kind}})

  defp shape(%{kind: kind}), do: {:refused, {:unknown_kind, kind}}

  defp shape?("agent", %{"status" => status} = body),
    do: is_binary(status) and (body["run"] == nil or Orders.number(body["run"]) != nil)

  defp shape?("turn", %{"id" => id, "turn" => turn, "messages" => messages}),
    do: is_binary(id) and is_integer(turn) and is_list(messages)

  defp shape?("gone", %{"exited" => exited}), do: is_list(exited)
  defp shape?("late", %{"message" => message}), do: is_binary(message)

  defp shape?("head", %{"run" => run} = body) do
    said = Enum.any?([body["commit"], body["reason"]], &is_binary/1) or is_list(body["held"])
    Orders.number(run) != nil and said
  end

  defp shape?("left", %{"tries" => n, "reason" => why}), do: is_integer(n) and is_binary(why)
  defp shape?(_kind, _body), do: false

  # `now?`: the fact is of the agent's fence.
  defp write(db, host, %{kind: kind, order: order, body: body}, _now?) when kind in @outcomes,
    do: settle(db, host, order, kind, body)

  defp write(db, host, %{kind: "agent", agent: agent, body: body}, true) do
    run = body["run"]

    # A run that is not named may be a new one, so nothing says that it is gone.
    Store.query(
      db,
      "UPDATE host_agents SET gone = CASE WHEN run = ?3 THEN gone ELSE 0 END, " <>
        "exited = CASE WHEN run = ?3 THEN exited END, run = ?3, run_n = ?4, lost = 0 WHERE #{@here}",
      [host, agent, run, (run && Orders.number(run)) || 0]
    )

    set(db, host, agent, for(c <- @state, do: {c, body[Atom.to_string(c)]}))
  end

  defp write(db, host, %{kind: "gone", agent: agent, fence: fence, body: body}, now?) do
    if now?, do: set(db, host, agent, gone: 1, exited: Store.text(body["exited"]))

    # A run is told gone before the next one starts, so each message that went in is of this run or
    # of one before it, under any fence.
    run_over(db, host, agent, "gone", exited: body["exited"])
    unknown = "end_outcome = 'unknown' AND end_fence = ?3 AND end_reason IS NOT ?4"

    Store.query(db, "UPDATE host_agents SET #{no_end()} WHERE #{@here} AND #{unknown}", [
      host,
      agent,
      fence,
      @left
    ])
  end

  defp write(db, host, %{kind: "turn", agent: agent, fence: fence, body: body}, now?) do
    key = [host: host, agent: agent, turn_id: body["id"], fence: fence, mine: bit(now?)]
    told = for c <- @turn_body, do: {c, flat(body[Atom.to_string(c)])}
    open = body["open"] && Store.text(body["open"])
    more = [messages: Store.text(body["messages"]), log_offset: body["offset"], at: now()]
    more = [open: open] ++ more
    Store.insert(db, "host_turns", key ++ told ++ more, "ON CONFLICT DO NOTHING")

    for m when is_binary(m) <- body["messages"],
        %{host: ^host, agent: ^agent, word: word} when word not in @went_in <- words(db, m),
        do: word(db, host, agent, m, "late", nil)
  end

  defp write(db, host, %{kind: "late", body: %{"message" => message}} = fact, _now?),
    do: late(db, host, fact, message)

  defp write(db, host, %{kind: "head", agent: agent, body: body}, true) do
    row = [host: host, agent: agent, run: body["run"], body: Store.text(body), at: now()]
    Store.upsert(db, "host_heads", row)
  end

  # Of any fence, as the outcome of an end is.
  defp write(db, host, %{kind: "left", agent: agent, fence: fence, body: body}, _now?) do
    why = Store.text(["left", body["tries"], body["reason"]])
    row = agent(db, host, agent)

    if row.end_reason != @left,
      do: set(db, host, agent, end_outcome: "unknown", end_reason: why, end_fence: fence)
  end

  defp write(_db, _host, _fact, false), do: :ok

  # An outcome tells the word on the order's message, and stands beside the agent's state.
  defp settle(db, host, %{kind: "start"} = order, outcome, body) do
    word(db, host, order.agent, message(order), outcome, body["reason"])
    current? = agent(db, host, order.agent).fence == order.fence
    began = if outcome == "refused", do: [], else: [began_n: order.n]
    sets = [start_outcome: outcome, start_reason: body["reason"]] ++ began

    if current?, do: set(db, host, order.agent, sets)
    # The node starts nothing while an earlier process of the agent may live.
    if outcome == "done",
      do:
        Store.query(db, "UPDATE host_agents SET #{no_end()} WHERE #{@here}", [host, order.agent])
  end

  # An own end that came too late (`HostIdle.tla`): it says nothing of the agent.
  defp settle(_db, _host, %{kind: "end"}, "refused", %{"reason" => "stale"}), do: :ok

  defp settle(db, host, %{kind: "end"} = order, outcome, body) do
    row = agent(db, host, order.agent)
    # `HostAgents.tla`, rule 7: such an end says nothing of the process that may live.
    stays? = row.end_outcome == "unknown" and (outcome == "refused" or row.end_reason == @left)
    ended = [end_outcome: outcome, end_reason: body["reason"], end_fence: order.fence]
    if not stays?, do: set(db, host, order.agent, ended)
  end

  # `way` says how a `now` message went in: `tool_call` or `line`.
  defp settle(db, host, %{kind: kind} = order, outcome, body) when kind in @messages do
    word(db, host, order.agent, message(order), outcome, body["reason"], body["way"])
    # The give-up came first, so it did not find this message in.
    if outcome == "done" and given_up?(agent(db, host, order.agent), order),
      do: run_over(db, host, order.agent, "given_up", message: message(order))
  end

  # It changes no row: the link's order keeps it, and `HostSeats.Interrupts` reads it there. A word that comes
  # after the give-up freed the claim is only here (`HostInterrupt.tla`, rule 8).
  defp settle(db, host, %{kind: "interrupt"} = order, outcome, body) do
    after_it = if given_up?(agent(db, host, order.agent), order), do: ", after its give-up"
    said = body["interrupted"] || "#{outcome}, #{body["reason"]}"

    Logger.info(
      "the interrupt of #{order.agent} on #{host}, order #{order.n}: #{said}#{after_it}"
    )
  end

  # `HostReply.tla`, rule 4. With no run shown, nothing that comes later ends this message's run.
  defp late(db, host, %{agent: agent} = fact, message) do
    word(db, host, agent, message, "late", nil)
    row = agent(db, host, agent)

    why =
      cond do
        row == nil -> "lost"
        given_up?(row, fact) -> "given_up"
        row.gone -> "gone"
        row.lost -> "lost"
        true -> nil
      end

    if why, do: run_over(db, host, agent, why, message: message)
  end

  defp given_up?(row, %{fence: fence}), do: row != nil and row.fence > fence

  # Each message that went in and has no `run_over` yet, or `message:` alone, with those that its text
  # carried. `exited:` are those whose process ended in the middle of their turn. A node names the
  # message of an order, never one in its text.
  defp run_over(db, host, agent, why, opts \\ []) do
    exited = "(SELECT value FROM json_each(?4))"

    sql =
      "UPDATE host_messages SET run_over = " <>
        "CASE WHEN message IN #{exited} OR carrier IN #{exited} THEN 'exited' ELSE ?3 END " <>
        "WHERE #{@here} AND run_over IS NULL AND word IN ('done', 'late') " <>
        "AND (?5 IS NULL OR message = ?5 OR carrier = ?5) RETURNING message"

    Store.query(db, sql, [host, agent, why, Store.text(opts[:exited] || []), opts[:message]])
  end

  defp no_end, do: "end_outcome = NULL, end_reason = NULL, end_fence = NULL"

  defp message(%{kind: "start", body: %{"first" => %{"uuid" => uuid}}}), do: uuid
  defp message(%{kind: kind, body: %{"uuid" => uuid}}) when kind in @messages, do: uuid
  defp message(_order), do: nil

  defp word(db, host, agent, message, word, reason, way \\ nil)
  defp word(_db, _host, _agent, nil, _word, _reason, _way), do: :ok

  defp word(db, host, agent, message, word, reason, way) do
    carried = "SELECT message FROM host_messages WHERE host = ?1 AND carrier = ?2"
    # `PassedOver.tla`, rule 8.
    stays = if word in ~w(refused unknown), do: " WHERE word IS NOT 'late'", else: ""

    for m <- [message | List.flatten(Store.query(db, carried, [host, message]))] do
      said = [word: word, reason: reason, way: way, n: last_word(db) + 1]
      row = [message: m, host: host, agent: agent, at: now()] ++ said

      Store.insert(
        db,
        "host_messages",
        row,
        "ON CONFLICT (message, host) DO UPDATE SET agent = excluded.agent, word = excluded.word, " <>
          "reason = excluded.reason, way = excluded.way, at = excluded.at, n = excluded.n" <>
          stays
      )
    end
  end

  defp set(db, host, agent, sets) do
    names =
      sets |> Enum.with_index(3) |> Enum.map_join(", ", fn {{c, _}, i} -> "#{c} = ?#{i}" end)

    args = [host, agent | Keyword.values(sets)]
    Store.query(db, "UPDATE host_agents SET #{names} WHERE #{@here}", args)
  end

  @doc """
  A person removed `host`: `orders` are the ones that were open, and each is `unknown` now, with the reason
  `removed`. The node may have stored any of them, so what it asks for may still be done there. A message that
  was read and not answered has the same word. In the transaction of `Link.remove/2`.
  """
  @spec removed(Store.db(), String.t(), [map]) :: :ok
  def removed(db, host, orders) do
    for order <- orders, do: settle(db, host, order, "unknown", %{"reason" => "removed"})
    for row <- agents(db, host), do: run_over(db, host, row.agent, "removed")
    :ok
  end

  @doc """
  `host`'s node came back with a new store: `orders` are the ones that were open, and each is
  `unknown` now. An agent that may still have a process there reads as `lost`, and an end `now` goes
  out for it under its fence: the first orders of the new numbering. Answers as the link's `lost:`
  does, which runs it.

  The last end of such an agent is `unknown` from then on, and so is one that was unknown before.
  """
  @spec lost(Store.db(), String.t(), [map]) :: {:ok, [map], [map]}
  def lost(db, host, orders) do
    for order <- orders, do: settle(db, host, order, "unknown", %{"reason" => @left})
    rows = agents(db, host)
    for row <- rows, do: run_over(db, host, row.agent, @left)
    lost = Enum.filter(rows, &may_live?/1)

    for row <- lost,
        do: set(db, host, row.agent, [lost: 1, end_outcome: "unknown"] ++ left(row.fence))

    # The run of an older fence, whose end was unknown, is left there too.
    for %{end_outcome: "unknown"} = row <- rows -- lost,
        do: set(db, host, row.agent, left(row.end_fence))

    Store.query(db, "UPDATE host_agents SET run_n = 0, began_n = NULL WHERE host = ?1", [host])

    ends =
      for row <- lost,
          do: %{agent: row.agent, kind: "end", fence: row.fence, body: %{"how" => "now"}}

    {:ok, ends, cues(host, for(row <- rows, do: row.agent))}
  end

  @doc """
  A person passed over a fact of `host` that `apply_fact/4` refused, so what it said is not known
  (`HostAgents.tla`, rule 8). Answers as the link's `passed:` does, which runs it. The last value is
  what the agent's row says from then on, nil when it has none, and the message's word if it
  changed one.

  - The outcome of an order is `unknown`, with the reason `passed`: that of a start or an end on the
    agent's row, and that of a message as its word.
  - `late` is still the word on the message that the fact names, or the mail would give it to the
    agent once more.
  - After any other fact under the agent's fence, a `gone` too, the row keeps what it last said and
    reads as `lost`. It never reads as over because of a pass. A report that was passed over is with
    the link's passed facts alone. After a turn or a `gone`, no answer is waited for any more to a
    message that went in (`run_over`).
  - An agent, or a fence, that no order was written for has no row to change.

  None of these holds up a person. An end goes out for such an agent, also after an end that is
  `unknown`, and so do a start and a message whose word is `unknown`. The node's next `agent` fact
  ends `lost`. A `gone`, or a start that is done, clears an end that is `unknown`.
  """
  @spec passed(Store.db(), String.t(), map) :: {:ok, [], [map], map}
  def passed(db, host, %{order: %{} = order}) do
    if agent(db, host, order.agent),
      do: settle(db, host, order, "unknown", %{"reason" => "passed"}),
      else: word(db, host, order.agent, message(order), "unknown", "passed")

    {:ok, [], cues(host, [order.agent]), reads(db, host, order.agent, message(order))}
  end

  def passed(db, host, %{kind: kind, agent: agent}) when kind in @outcomes,
    do: {:ok, [], [], reads(db, host, agent, nil)}

  def passed(db, host, %{kind: "late", agent: agent, body: %{"message" => message}} = fact)
      when is_binary(message) do
    late(db, host, fact, message)
    {:ok, [], cues(host, [agent]), reads(db, host, agent, message)}
  end

  def passed(db, host, %{kind: kind, agent: agent, fence: fence}) do
    sql = "UPDATE host_agents SET lost = 1 WHERE #{@here} AND fence = ?3 RETURNING agent"
    changed = Store.query(db, sql, [host, agent, fence])
    over = if kind in ["turn", "gone"], do: run_over(db, host, agent, "passed"), else: []
    agents = if changed ++ over == [], do: [], else: [agent]
    {:ok, [], cues(host, agents), reads(db, host, agent, nil)}
  end

  defp reads(db, host, agent, message) do
    said = ~w(fence status gone lost start_outcome end_outcome)a
    row = agent(db, host, agent)
    words = for w <- words(db, message), w.host == host, do: %{id: message, word: w.word}
    Map.merge(%{agent: row && Map.take(row, said)}, Map.new(words, &{:message, &1}))
  end

  defp left(fence), do: [end_reason: @left, end_fence: fence]

  # `HostAgents.tla`, `NotOver`: the row's run may live, or a start after it began one that was
  # never told. Numbers of one store compare. An agent that reads as lost stays so.
  defp may_live?(row) do
    by_row? = row.status not in [nil, "refused"] and not row.gone

    by_start? =
      row.began_n != nil and
        (row.began_n > row.run_n or (row.began_n == row.run_n and not row.gone))

    row.lost or by_row? or by_start?
  end

  @doc "The row of an agent on `host`, or nil when no start was ever ordered for it."
  @spec agent(Store.db(), String.t(), String.t()) :: map | nil
  def agent(db, host, agent),
    do:
      db
      |> Store.select("host_agents", @agent, @here, [host, agent])
      |> Enum.map(&row/1)
      |> List.first()

  @doc """
  What the node told of the branch of an agent's run, or nil: the `head` fact's body (`Heads`), with
  string keys. One of an earlier run counts for nothing (`HostGit.tla`, rule 8), so it is nil again
  from the first word of a new run on.
  """
  @spec head(Store.db(), String.t(), String.t()) :: map | nil
  def head(db, host, agent) do
    sql =
      "SELECT h.body FROM host_heads h JOIN host_agents a USING (host, agent, run) " <>
        "WHERE h.host = ?1 AND h.agent = ?2"

    case Store.query(db, sql, [host, agent]) do
      [[body]] -> JSON.decode!(body)
      [] -> nil
    end
  end

  @doc """
  Whether a turn of the agent on `host` is open, as far as its node told: a message of an order went in, its
  run is not over, and no turn that ended names it. One that went in with another has that one's turn.
  """
  @spec turn_open?(Store.db(), String.t(), String.t()) :: boolean
  def turn_open?(db, host, agent) do
    sql = "SELECT 1 FROM host_messages WHERE #{@here} AND #{@no_turn} LIMIT 1"
    Store.query(db, sql, [host, agent]) != []
  end

  @doc """
  The message that began the turn of the agent on `host` that is open (`turn_open?/3`), the newest one of several,
  or nil. A message that went in with another names that one.
  """
  @spec open_turn(Store.db(), String.t(), String.t()) :: String.t() | nil
  def open_turn(db, host, agent) do
    sql =
      "SELECT COALESCE(carrier, message) FROM host_messages WHERE #{@here} AND #{@no_turn} " <>
        "ORDER BY n DESC LIMIT 1"

    case Store.query(db, sql, [host, agent]) do
      [[message]] -> message
      [] -> nil
    end
  end

  @doc "The rows of the agents on `host`, by name."
  @spec agents(Store.db(), String.t()) :: [map]
  def agents(db, host),
    do:
      db
      |> Store.select("host_agents", @agent, "host = ?1 ORDER BY agent", [host])
      |> Enum.map(&row/1)

  @doc """
  The oldest `limit` turns of an agent on `host` that came after the row `id`, 0 for all. The order
  is that in which they came, so a reader that keeps the last id it read misses none.
  """
  @spec turns(Store.db(), String.t(), String.t(), integer, pos_integer) :: [map]
  def turns(db, host, agent, id, limit),
    do: turns(db, "#{@here} AND id > ?3 ORDER BY id LIMIT ?4", [host, agent, id, limit])

  @doc """
  The oldest `limit` turns of every agent on every host that came after the row `id`, as `turns/5`
  has them. One writer at a time gives each row its id, so none comes later with a lower one.
  """
  @spec turns_after(Store.db(), integer, pos_integer) :: [map]
  def turns_after(db, id, limit), do: turns(db, "id > ?1 ORDER BY id LIMIT ?2", [id, limit])

  defp turns(db, where, args) do
    for t <- Store.select(db, "host_turns", @turn, where, args) do
      flags = Map.new([:mine, :cut, :is_error], &{&1, t[&1] == 1})
      open = if t.open, do: JSON.decode!(t.open), else: []
      t |> Map.merge(flags) |> Map.merge(%{messages: JSON.decode!(t.messages), open: open})
    end
  end

  @doc """
  The turns of one agent, as `turns/5` has them, in the shape of a `Stream` fold's `messages`: each message that
  a turn named, by its uuid. So `CodingAgentFramework.Delegates.Turn.ends/4` reads an agent on a host as it reads
  one here. Pure.

  - A turn that is told has its report as the `result`. Its `user_message_uuids` are the messages it names.
  - One that another message's turn closed has that reply in a closed `chain`, as `outside`.
  - One with commands still `open` has a chain that is not closed, with their names as its `work`. No later turn
    closes it, since the node tells a turn once: its reader decides what to do then.
  - One that `stopped` has no result, as it is no report.

  A turn of an older fence is left out: it is not the agent's any more.

      iex> turn = %{turn_id: "b1", mine: true, messages: ["b1"], report: "It runs.", open: [],
      ...>   outside: nil, stopped: nil, subtype: "success", is_error: false, error: nil, cut: false, size: nil}
      iex> held = %{turn | turn_id: "e1", messages: ["e1"], open: ["the tests"]}
      iex> %{"b1" => one, "e1" => two} = CodingAgentFramework.Sessions.Hosts.messages([turn, held])
      iex> {one.result.text, one[:chain], two.chain.closed, Map.values(two.chain.work)}
      {"It runs.", nil, false, ["the tests"]}
  """
  @spec messages([map]) :: %{String.t() => map}
  def messages(turns) do
    for %{mine: true} = turn <- turns, uuid <- turn.messages, into: %{} do
      {uuid, Map.merge(%{state: :delivered}, said(turn))}
    end
  end

  defp said(%{stopped: why}) when why != nil, do: %{result: nil}

  defp said(turn) do
    result = %{
      text: turn.report || "",
      subtype: turn.subtype,
      is_error: turn.is_error,
      error: turn.error,
      cut: turn.cut,
      size: turn.size,
      uuid: turn.turn_id,
      user_message_uuids: turn.messages
    }

    chain = %{work: %{}, reply: result, own: [], closed: true, outside: nil}

    cond do
      turn.open != [] ->
        work = for {name, n} <- Enum.with_index(turn.open), into: %{}, do: {"#{n}", name}
        %{result: result, chain: %{chain | work: work, closed: false}}

      turn.outside ->
        %{result: result, chain: %{chain | outside: %{text: turn.outside}}}

      true ->
        %{result: result}
    end
  end

  @doc "The link's last word on a message, one row for each host it was ordered to."
  @spec words(Store.db(), String.t()) :: [map]
  def words(db, message),
    do: Store.select(db, "host_messages", @message, "message = ?1 ORDER BY at, host", [message])

  @doc """
  Whether a message to `agent` on `host` is on its way there, or went in with no turn that says so yet. One whose
  run is over is waited for no more (`run_over`).
  """
  @spec unread?(Store.db(), String.t(), String.t()) :: boolean
  def unread?(db, host, agent) do
    sql =
      "SELECT 1 FROM host_messages WHERE #{@here} AND (word IS NULL OR (#{@no_turn})) LIMIT 1"

    Store.query(db, sql, [host, agent]) != []
  end

  @doc "The numbers of the last turn and of the last order or word on a message of `agent` on `host`, 0 for none."
  @spec newest(Store.db(), String.t(), String.t()) :: {integer, integer}
  def newest(db, host, agent) do
    sql =
      "SELECT COALESCE((SELECT max(id) FROM host_turns WHERE #{@here}), 0), " <>
        "COALESCE((SELECT max(n) FROM host_messages WHERE #{@here}), 0)"

    [[turn, word]] = Store.query(db, sql, [host, agent])
    {turn, word}
  end

  @doc """
  The messages to `agent` on `host` that went in before the message `than` was last ordered or got a word: with
  the first message of a resume, those that an earlier run took. Each order and each word has a number of its own,
  so no clock is compared.
  """
  @spec went_in_before(Store.db(), String.t(), String.t(), String.t()) :: [String.t()]
  def went_in_before(db, host, agent, than) do
    sql =
      "SELECT message FROM host_messages WHERE #{@here} AND word IN ('done', 'late') AND " <>
        "n < (SELECT n FROM host_messages WHERE host = ?1 AND message = ?3)"

    for [message] <- Store.query(db, sql, [host, agent, than]), do: message
  end

  @doc """
  The highest number of an order or a word on any host (`HostMail.tla`, rule 10), 0 with none.
  """
  @spec last_word(Store.db()) :: non_neg_integer
  def last_word(db) do
    [[n]] = Store.query(db, "SELECT MAX(n) FROM host_messages WHERE n IS NOT NULL", [])
    n || 0
  end

  @doc """
  The oldest `limit` changes past the number `n`, each `%{n: number, message: uuid}`: an order or a
  word that was written. One writer at a time gives the numbers, so none comes later with a lower one.
  A message that changed twice on a host is there once, under its last number.
  """
  @spec words_after(Store.db(), non_neg_integer, pos_integer) :: [map]
  def words_after(db, n, limit),
    do:
      Store.select(db, "host_messages", [:n, :message], "n > ?1 ORDER BY n LIMIT ?2", [n, limit])

  defp row(row) do
    %{row | gone: row.gone == 1, lost: row.lost == 1, exited: JSON.decode!(row.exited || "[]")}
  end

  defp flat(value) when is_boolean(value), do: bit(value)
  defp flat(value), do: value

  defp bit(true), do: 1
  defp bit(false), do: 0

  defp now, do: System.system_time(:millisecond)
end
