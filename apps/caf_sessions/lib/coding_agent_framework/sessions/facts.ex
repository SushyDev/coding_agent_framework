defmodule CodingAgentFramework.Sessions.Facts do
  @moduledoc """
  What a node tells the instance of one agent (F-891; `model/tla/StartLink.tla` and
  `StreamLink.tla`). Pure: `Sessions.Node` reads the rows, and stores the facts and what was told in
  one transaction (`CodingAgentFramework.Link.Node.write/2`), so each is told once.

  `outcome/3` is the fact that settles an order, the only one with `about`. `due/2` gives the others,
  in the order they are stored:

  - `agent`: the agent's row, when what it says changed;
  - `late`: a message whose order was `refused` or `unknown` reads as delivered after all
    (`model/tla/PassedOver.tla`);
  - `turn`: one for each turn of the session that ended, with its report. None is told while a tool
    call's hook has a message (`hooked?`): it is not known yet which turn that one went into
    (`model/tla/HostNow.tla`, rule 5);
  - a `turn` of a start's first message, or of a message whose order says `chain`, waits for the commands
    that it left (`model/tla/HostChain.tla`). It is told once its chain is closed
    (`CodingAgentFramework.Stream.Fold.chain/2`), with the chain's last reply, and as `outside` that of the
    turn of another message that closed it. When the process is gone or the node's bound is over first,
    `open` names the commands. A turn that ended at a usage limit or with the login lost is told at once,
    with `stopped`, `limit` or `logged_out`. So is one that waits, once a later turn ends so: nothing on a
    node goes on by itself after that. The agent's own turns are told as they end;
  - `gone`: once for each run, after the report of its last turn. It is due when the process is over
    and its log is read to the end, and each order that was begun has its outcome. A run whose start
    was `refused` has none: that outcome said all, and the instance resumes nothing for it.

  The outcome `done` of a `now` order says the `way` its text went in: `tool_call`, by the answer to
  a tool call's hook, or `line`, at a turn's end.

  The outcome `done` of an `interrupt` says what was `interrupted`: `turn`, `own_turn` or `subagents`
  (`CodingAgentFramework.Stream.Interrupt.outcome/2`), and names the `subagents` that it ended, with their
  `count`. Its refusal `commands_open` has the names and the count of what is `open`.

  The refusal `stale` of an `end` has a `cause`: `commands`, those of the agent that run, each with its id and its
  name or nil; `login`, which its last turn found lost; or `passing` for anything else.

  `CodingAgentFramework.Sessions.Heads` makes one more, `head`, which needs an answer of the host.

  `agent` and `gone` name the `run` they are of, by the key of the order that began it.

  A body has string keys, so its JSON is the same in every VM and a restart tells nothing anew. A
  text that would not fit in a row of the link is cut, and the body says so: `cut` and the whole
  `size` in bytes. Without that the node could store no fact after it.

      iex> alias CodingAgentFramework.Sessions.Facts
      iex> Facts.outcome(%{n: 7, agent: "app-fix", fence: 1}, :refused, {:ran, "exit 1"})
      %{agent: "app-fix", about: 7, kind: "refused", fence: 1,
        body: %{"reason" => "exit 1", "ran" => true}}
  """

  alias CodingAgentFramework.Sessions.Orders
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Stream.Fold

  # The most names of open commands that a turn has, and the bytes of each.
  @names 20
  @name 200
  # In JSON a byte takes 6 at most, so a report of this size fits in the link's 1 MiB.
  @report 131_072
  @reason 4_096

  @type fact :: %{
          :agent => String.t(),
          :kind => String.t(),
          :fence => integer,
          :body => map,
          optional(:about) => pos_integer
        }
  @typedoc """
  What was told of an agent: the last `agent` body, the session whose turns were told with their
  ids, the run (`start_order`) that was told gone, and `unsure`, the messages with another outcome
  than `done`, which `Sessions.Node` stores with that outcome, and `chains`, the messages whose turn waits
  for its commands. JSON, as its row in the node's store.
  """
  @type told :: %{optional(String.t()) => term}

  @doc "The fact that settles `order`. A reason that is no text is written as `Store.text/1` does."
  @spec outcome(map, :done | :refused | :unknown, term) :: fact
  def outcome(order, outcome, reason) do
    {more, reason} =
      case {order, outcome, reason} do
        {%{kind: "now"}, :done, :tool_call} -> {%{"way" => "tool_call"}, nil}
        {%{kind: "now"}, :done, reason} -> {%{"way" => "line"}, reason}
        {_, _, {:ran, reason}} -> {%{"ran" => true}, reason}
        {%{kind: "end"}, :refused, {:stale, cause}} -> {cause(cause), :stale}
        {%{kind: "end"}, :refused, :stale} -> {%{"cause" => "passing"}, :stale}
        {_, _, {:commands_open, open}} -> {named(open, "open"), :commands_open}
        {_, :done, %{interrupted: what} = i} -> {interrupted(what, i), nil}
        {_, _, reason} -> {%{}, reason}
      end

    %{
      agent: order.agent,
      about: order.n,
      kind: Atom.to_string(outcome),
      fence: order.fence,
      body: Map.put(more, "reason", reason(reason))
    }
  end

  # `HostIdle.tla`, rule 10. Without this key the node is of an older build.
  defp cause(:login), do: %{"cause" => "login"}

  defp cause(tasks) do
    named = for {id, name} <- Enum.sort(tasks), do: [id, name && first(name, @name)]
    %{"cause" => "commands", "commands" => Enum.take(named, @names)}
  end

  defp interrupted(what, i),
    do: Map.put(named(i, "subagents"), "interrupted", Atom.to_string(what))

  defp named(%{names: names, count: count}, key),
    do: %{key => Enum.map(names, &first(&1, @name)), "count" => count}

  @doc """
  The facts of an agent that are due, and what is told once they are stored. `now` is what the
  agent's rows say: its `row`, the `fold` of its session or nil, `start`, the outcome of the order
  that made the row or nil while it has none, `open?`, whether an order that was begun has no
  outcome yet, and optionally `hooked?`, whether a tool call's hook has one. An agent with no row that
  an order made has nothing to tell.
  """
  @spec due(told, %{
          :row => map | nil,
          :fold => map | nil,
          :start => atom,
          :open? => boolean,
          optional(:hooked?) => boolean
        }) :: {[fact], told}
  def due(told, now) do
    case Orders.fence(now.row) do
      nil ->
        {[], told}

      fence ->
        {bodies, told} =
          Enum.flat_map_reduce([&agent/2, &late/2, &turns/2, &gone/2], told, fn due, told ->
            due.(told, now)
          end)

        {for({kind, body} <- bodies, do: fact(now.row.name, kind, fence, body)), told}
    end
  end

  defp fact(agent, kind, fence, body), do: %{agent: agent, kind: kind, fence: fence, body: body}

  defp agent(told, %{row: row}) do
    body = %{
      "run" => row.start_order,
      "status" => row.status,
      "reason" => reason(row.reason),
      "session" => row.session_id,
      "account" => row.account,
      "model" => row.model,
      "started_at" => row.started_at,
      "ended_at" => row.ended_at
    }

    if told["agent"] == body,
      do: {[], told},
      else: {[{"agent", body}], Map.put(told, "agent", body)}
  end

  defp late(told, %{hooked?: true}), do: {[], told}

  defp late(told, now) do
    case Enum.split_with(told["unsure"] || [], &Orders.delivered?(now, &1)) do
      {[], _} ->
        {[], told}

      {late, unsure} ->
        {for(uuid <- late, do: {"late", %{"message" => uuid}}), Map.put(told, "unsure", unsure)}
    end
  end

  defp turns(told, %{fold: nil}), do: {[], told}
  defp turns(told, %{hooked?: true}), do: {[], told}

  # A resume keeps the session, so its turns count on. A new session has turns of its own.
  defp turns(told, %{row: row, fold: fold} = now) do
    ids = if told["session"] == row.session_id, do: told["turns"] || [], else: []
    new = Enum.reject(ended(fold), fn {id, _, _} -> id in ids end)

    due =
      for {id, uuids, result} <- new,
          chain = chain(told, uuids, result, now),
          chain != :held,
          do: {id, uuids, result, chain}

    facts =
      for {{id, uuids, result, chain}, i} <- Enum.with_index(due, length(ids) + 1),
          do:
            {"turn", turn(i, id, uuids, chain[:reply] || result, fold) |> Map.merge(more(chain))}

    ids = ids ++ Enum.map(due, &elem(&1, 0))
    told = Map.merge(told, %{"session" => row.session_id, "turns" => ids})
    {facts, over(told, Enum.flat_map(due, &elem(&1, 1)))}
  end

  defp over(%{"chains" => chains} = told, uuids), do: %{told | "chains" => chains -- uuids}
  defp over(told, _uuids), do: told

  @doc "The messages whose turn has ended and waits for the commands that it left, of those in `told`."
  @spec held(told, map) :: [String.t()]
  def held(_told, %{fold: nil}), do: []

  def held(told, now) do
    for {_id, uuids, result} <- ended(now.fold),
        chain(told, uuids, result, now) == :held,
        uuid <- uuids,
        uuid in told["chains"],
        do: uuid
  end

  # What a turn's chain adds to it, or `:held` while it has a command open. Rules 1 and 2.
  defp chain(told, uuids, result, now) do
    mine = Enum.filter(uuids, &(&1 in (told["chains"] || [])))
    chains = for uuid <- mine, chain = Fold.chain(now.fold, uuid), do: chain
    open = Enum.find(chains, &(&1.closed == false))

    cond do
      mine == [] ->
        %{}

      why = stopped(result) ->
        %{stopped: why}

      chains == [] ->
        %{}

      open == nil ->
        Map.take(hd(chains), [:reply, :outside])

      why = stopped(now.fold.last_result) ->
        %{reply: open.reply, stopped: why}

      over?(now) or Enum.any?(mine, &(&1 in (now[:late] || []))) ->
        Map.take(open, [:reply, :work])

      true ->
        :held
    end
  end

  # Rule 9: when the latest turn ended so, nothing on a node goes on by itself.
  defp stopped(result) do
    cond do
      Fold.limited?(result) -> "limit"
      Fold.logged_out(result) != nil -> "logged_out"
      true -> nil
    end
  end

  defp more(%{stopped: why}), do: %{"stopped" => why}

  defp more(%{work: work}) do
    names = for {id, name} <- Enum.sort(work), do: first(name || id, @name)
    %{"open" => Enum.take(names, @names)}
  end

  # Two texts share the room of one.
  defp more(%{reply: reply, outside: %{text: text}}) when text not in [nil, ""] do
    report = cut(reply.text, div(@report, 2))
    outside = cut(text, div(@report, 2))

    if report["cut"] || outside["cut"],
      do:
        Map.merge(report, %{
          "outside" => outside["report"],
          "cut" => true,
          "size" => byte_size(reply.text || "") + byte_size(text)
        }),
      else: Map.put(report, "outside", text)
  end

  defp more(_chain), do: %{}

  # The turns that ended, each with an id that stays: the least uuid of the messages its result
  # answers, or the result's own uuid when it answers none. The fold keeps no order between the
  # two kinds, so of the turns one read finds together those of messages come first.
  defp ended(fold) do
    answered =
      for {uuid, %{result: %{} = result, at: at}} <- fold.messages,
          do: {uuid, at, result}

    of_messages =
      answered
      |> Enum.group_by(fn {_, _, result} -> result end)
      |> Enum.map(fn {result, group} ->
        uuids = group |> Enum.map(&elem(&1, 0)) |> Enum.sort()
        {group |> Enum.map(&elem(&1, 1)) |> Enum.min(), {hd(uuids), uuids, result}}
      end)
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))

    # A turn of the agent's own that a hook brought a message into is that message's.
    taken = MapSet.new(answered, &elem(&1, 2))
    of_messages ++ for(r <- fold.own, r not in taken, do: {r.uuid, [], r})
  end

  defp turn(n, id, uuids, result, fold) do
    Map.merge(cut(result[:text], @report), %{
      "turn" => n,
      "id" => id,
      "messages" => uuids,
      "subtype" => result[:subtype],
      "is_error" => result[:is_error],
      "error" => reason(result[:error]),
      "offset" => fold.offset
    })
  end

  @doc "Whether the run of an agent's row is over, and its log read to the end."
  @spec over?(map) :: boolean
  def over?(%{row: nil}), do: false

  def over?(%{row: row} = now),
    do: row.status in ["stopped", "ended", "refused"] and Orders.over?(now)

  defp gone(told, %{row: row, fold: fold, start: start, open?: open?} = now) do
    if over?(now) and not open? and start in [:done, :unknown] and told["gone"] != row.start_order do
      body = %{
        "run" => row.start_order,
        "reason" => reason(row.reason),
        "exited" => uuids(fold, &(&1.state == :delivered and &1.exited))
      }

      {[{"gone", body}], Map.put(told, "gone", row.start_order)}
    else
      {[], told}
    end
  end

  defp uuids(nil, _which), do: []
  defp uuids(fold, which), do: Enum.sort(for {uuid, m} <- fold.messages, which.(m), do: uuid)

  defp cut(nil, _most), do: %{"report" => nil}
  defp cut(text, most) when byte_size(text) <= most, do: %{"report" => text}

  defp cut(text, most),
    do: %{"report" => first(text, most), "cut" => true, "size" => byte_size(text)}

  defp reason(nil), do: nil
  defp reason(term), do: term |> Store.text() |> to_string() |> first(@reason)

  # The first bytes of a text, cut before a character that would not be whole.
  defp first(text, most) when byte_size(text) <= most, do: text

  defp first(text, most) do
    case :unicode.characters_to_binary(binary_part(text, 0, most)) do
      whole when is_binary(whole) -> whole
      {_, whole, _rest} -> whole
    end
  end
end
