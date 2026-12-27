defmodule CodingAgentFramework.MCP.HostCalls do
  @moduledoc """
  `host_calls`: the tool calls that agents on other hosts made, as each host's node told them (F-891,
  unit 8; `model/tla/HostCall.tla`). A table of the instance's store. Only the link's transaction
  writes it, through these functions, so a row is one commit with the cursor or with its order.
  `CodingAgentFramework.MCP.HostCaller` makes the calls.

  A call crosses as a fact `call`, its body `%{"call" => id, "tool" => name, "args" => object, "after" =>
  ids}`. The id is a uuid that the node made. `after` names the earlier calls of the agent that were
  answered `later`, and whose outcome the node did not have as it stored this one
  (`model/tla/CallOrder.tla`). The call begins once each of them has an outcome. One with no row here
  holds up nothing. While it is held, its row's `waits` has their ids. A call about the caller's branch
  has `"commit"` too, the commit that the branch was at.

  `age/1` adds the time that the node held the call, by its own clock, to the time that it is here, by
  this one. No clock is compared with another host's.

  The answer crosses as an order `answer`, its body `%{"call" => id,
  "outcome" => outcome}`, with the outcome as `CodingAgentFramework.MCP.json/1` says it.

  The states of a row:

  - `owed`: the call is to be made;
  - `answered`: its outcome is kept, and the order `answer` was written in the same commit;
  - `mail`: that answer was refused, or it is not known whether the agent read it. The outcome is owed
    as a message;
  - `told`: nothing is owed any more. Each call of a host that a person removed is so (`removed/2`).

  An `early` answer (`CodingAgentFramework.MCP.Later`) is never owed as a message. Its outcome comes as
  one by itself, under the same key, and the early answer would take that key.

      iex> alias CodingAgentFramework.MCP.HostCalls
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "host_calls.db")
      iex> {:ok, db} = HostCalls.open(path)
      iex> id = "0c5ed4b1-7d0f-4b0e-9a53-3a1f0c0a7a11"
      iex> body = %{"call" => id, "tool" => "agents", "args" => %{}, "after" => []}
      iex> fact = %{agent: "app-fix", kind: "call", fence: 2, age: 40, body: body}
      iex> HostCalls.apply_fact(db, "mac", 2, fact)
      {:ok, [], [%{topic: "host_calls:mac"}]}
      iex> [%{call: ^id, state: "owed"} = row] = HostCalls.due(db, ["mac"])
      iex> [%{kind: "answer", fence: 2}] = HostCalls.answered(db, row, %{"ok" => []}, false)
      iex> HostCalls.due(db, ["mac"])
      []
  """

  alias CodingAgentFramework.Store

  @columns ~w(host agent call fence tool args state outcome early at age head kept)a
  # The earlier calls that hold this one up. Only a row that came before it can, so none waits for itself.
  @waits """
  (SELECT json_group_array(e.call) FROM json_each(host_calls.behind) b JOIN host_calls e
    ON e.host = host_calls.host AND e.agent = host_calls.agent AND e.call = b.value
    WHERE e.state = 'owed' AND e.id < host_calls.id AND host_calls.state = 'owed')
  """
  @here "host = ?1 AND agent = ?2 AND call = ?3"
  # A uuid alone: the outcome's message has the key `mcp-call:<id>`, as that of a call made here, whose
  # id is a number.
  @id ~r/\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
  @commit ~r/\A([0-9a-f]{40}|[0-9a-f]{64})\z/
  # What an outcome may take of a line of the link, which holds 1,048,576 bytes.
  @longest 1_000_000

  # No row may go while a `kept` call can be asked again, at any age: its row is what answers with the
  # first outcome and makes no second call.
  @schema """
  CREATE TABLE IF NOT EXISTS host_calls (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    agent TEXT NOT NULL, call TEXT NOT NULL, fence INTEGER NOT NULL, tool TEXT NOT NULL,
    args TEXT NOT NULL, state TEXT NOT NULL, outcome TEXT, early INTEGER NOT NULL DEFAULT 0,
    at INTEGER NOT NULL, age INTEGER, behind TEXT, head TEXT, kept INTEGER,
    UNIQUE (host, agent, call));
  CREATE INDEX IF NOT EXISTS host_calls_due ON host_calls (id) WHERE state IN ('owed', 'mail');
  """
  @added [host_calls: ["age INTEGER", "behind TEXT", "head TEXT", "kept INTEGER"]]

  @type row :: map
  @type outcome :: %{String.t() => term}

  @doc "Opens the instance's store with the table, before a `Link` writes it."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc """
  Applies a fact `call`. `now` is the fence that the instance knows of the agent.

  An id that is known makes no second call: its answer's order is written again when it has an outcome,
  since the node may have lost the first one with its store. A call under an older fence is refused
  `{:old_fence, now}` and never made. A body out of shape, or one with no `after`, is
  `{:refused, {:bad_fact, "call"}}`. One whose body says `kept` has an id of the caller's own: its node
  keeps the outcome for whoever asks, so no message ever has it.
  """
  @spec apply_fact(Store.db(), String.t(), integer, map) ::
          {:ok, [map], [map]} | {:refused, term}
  def apply_fact(db, host, now, %{
        agent: agent,
        fence: fence,
        age: age,
        body: %{"call" => id, "tool" => tool, "args" => args, "after" => behind} = body
      })
      when is_binary(tool) and is_map(args) and is_list(behind) and is_integer(age) do
    call = %{host: host, agent: agent, call: id, fence: fence, tool: tool, args: args}
    call = Map.merge(call, %{age: age, behind: JSON.encode!(behind), head: body["commit"]})
    call = Map.put(call, :kept, if(body["kept"], do: 1))

    good? =
      Enum.all?([id | behind], &text?(&1, @id)) and body["kept"] in [nil, true] and
        (call.head == nil or text?(call.head, @commit))

    case good? and get(db, call) do
      false -> {:refused, {:bad_fact, "call"}}
      nil when fence < now -> {:ok, [settled(db, call, refused({:old_fence, now}))], []}
      nil -> {:ok, [], owed(db, call)}
      %{outcome: nil} -> {:ok, [], []}
      row -> {:ok, [order(row)], []}
    end
  end

  def apply_fact(_db, _host, _now, _fact), do: {:refused, {:bad_fact, "call"}}

  defp text?(text, shape), do: is_binary(text) and text =~ shape

  @doc "The outcome that says why a call was not made, as the agent reads it."
  @spec refused(tuple) :: outcome
  def refused(why), do: CodingAgentFramework.MCP.json({:refused, why})

  defp owed(db, call) do
    insert(db, call, "owed", nil)
    cues(call.host)
  end

  defp settled(db, call, outcome) do
    insert(db, call, "answered", JSON.encode!(outcome))
    order(%{call | args: nil} |> Map.put(:outcome, outcome))
  end

  defp insert(db, call, state, outcome) do
    row = %{call | args: JSON.encode!(call.args)}
    more = [state: state, outcome: outcome, at: System.system_time(:millisecond)]
    Store.insert(db, "host_calls", Map.to_list(row) ++ more, "")
  end

  defp order(%{agent: agent, fence: fence, call: id, outcome: outcome}),
    do: %{agent: agent, kind: "answer", fence: fence, body: %{"call" => id, "outcome" => outcome}}

  defp cues(host), do: [%{topic: "host_calls:#{host}"}]

  @doc """
  Keeps the outcome of an `owed` call and answers its order: `[]` when the row has an outcome already.
  An outcome too long for the link keeps its `ok`, `refused` or `unknown`, since the act was made. Its
  value is then `%{"too_large" => bytes, "call" => id}`, and the call log has the whole of it.
  """
  @spec answered(Store.db(), row, outcome, boolean) :: [map]
  def answered(db, row, outcome, early?) do
    {outcome, text} = fit(row.call, outcome, JSON.encode!(outcome))

    sql =
      "UPDATE host_calls SET state = 'answered', outcome = ?4, early = ?5 " <>
        "WHERE #{@here} AND state = 'owed' RETURNING id"

    case Store.query(db, sql, key(row) ++ [text, if(early?, do: 1, else: 0)]) do
      [_] -> [order(%{row | outcome: outcome})]
      [] -> []
    end
  end

  defp fit(id, outcome, text) when byte_size(text) > @longest do
    [kind] = Map.keys(outcome)
    short = %{kind => %{"too_large" => byte_size(text), "call" => id}}
    {short, JSON.encode!(short)}
  end

  defp fit(_id, outcome, text), do: {outcome, text}

  @doc """
  The order `answer` is over, as the word `done`, `refused` or `unknown` says. Any but `done` leaves
  the outcome owed as a message, but for a call that is `kept`. `order` is the row of the order.
  """
  @spec settle(Store.db(), String.t(), map, String.t()) :: {:ok, [], [map]}
  def settle(db, host, %{agent: agent, body: %{"call" => id}}, word) do
    sql =
      "UPDATE host_calls SET state = CASE WHEN ?4 = 'done' OR early = 1 OR kept = 1 THEN 'told' " <>
        "ELSE 'mail' END WHERE #{@here} AND state = 'answered'"

    Store.query(db, sql, [host, agent, id, word])
    {:ok, [], cues(host)}
  end

  @doc """
  A person passed over the fact of a call, so it is not made: its outcome is `unknown`, `passed`. The
  last value is the state of its row, as the link's `passed:` answers it. A fact whose id can't be read
  leaves no row, and its agent hears nothing.
  """
  @spec passed(Store.db(), String.t(), map) :: {:ok, [map], [], map}
  def passed(db, host, %{agent: agent, fence: fence, body: %{"call" => id} = body})
      when is_binary(id) do
    tool = if is_binary(body["tool"]), do: body["tool"], else: "unknown"
    call = %{host: host, agent: agent, call: id, fence: fence, tool: tool, args: %{}}
    # The fact may be one that could not be read, so nothing but `true` counts.
    call = Map.put(call, :kept, if(body["kept"] == true, do: 1))

    cond do
      not (id =~ @id) -> {:ok, [], [], %{call: nil}}
      row = get(db, call) -> {:ok, [], [], %{call: row.state}}
      true -> {:ok, [settled(db, call, %{"unknown" => "passed"})], [], %{call: "answered"}}
    end
  end

  def passed(_db, _host, _fact), do: {:ok, [], [], %{call: nil}}

  @doc """
  A person removed `host`, so each of its calls is `told`. One that had not begun is not made, and one that
  began keeps its row in the call log. Nobody is told an outcome, since the agents there are lost. One that had
  none is `unknown`, `removed`, should the host come back and tell its id again. In the transaction of
  `CodingAgentFramework.Link.remove/2`. Answers the cues.
  """
  @spec removed(Store.db(), String.t()) :: [map]
  def removed(db, host) do
    sql =
      "UPDATE host_calls SET state = 'told', outcome = coalesce(outcome, ?2) " <>
        "WHERE host = ?1 AND state != 'told'"

    Store.query(db, sql, [host, JSON.encode!(%{"unknown" => "removed"})])
    cues(host)
  end

  @doc "The outcome of `row`, which was `mail`, is stored as a message."
  @spec told(Store.db(), row) :: []
  def told(db, row) do
    sql = "UPDATE host_calls SET state = 'told' WHERE #{@here} AND state = 'mail'"
    Store.query(db, sql, key(row))
  end

  @doc """
  How many ms ago the agent made the call of `row`. Negative when a clock was set back since, the
  node's or this one: then it is not known.
  """
  @spec age(row) :: integer
  def age(%{age: there}) when there < 0, do: there
  def age(row), do: if((here = here(row)) < 0, do: here, else: row.age + here)

  @doc "How many ms `row` is here, by this host's clock."
  @spec here(row) :: integer
  def here(row), do: System.system_time(:millisecond) - row.at

  @doc """
  The ids of the calls of `agent` on `host`, under `fence`, whose outcome it does not have yet (`HostChain.tla`,
  rule 4): `owed`, `mail`, and `answered` while the order of the answer has no outcome, since that order may
  still be refused. An `early` answer is not here: its call is followed by its row in the call log.
  """
  @spec open(Store.db(), String.t(), String.t(), integer) :: [String.t()]
  def open(db, host, agent, fence) do
    sql =
      "SELECT call FROM host_calls WHERE host = ?1 AND agent = ?2 AND fence = ?3 AND " <>
        "(state IN ('owed', 'mail') OR (state = 'answered' AND early = 0)) ORDER BY id"

    for [id] <- Store.query(db, sql, [host, agent, fence]), do: id
  end

  @doc "The rows of `hosts` that are `owed` and held up by no other, or `mail`, oldest first."
  @spec due(Store.db(), [String.t()]) :: [row]
  def due(db, hosts) do
    where = "state IN ('owed', 'mail') AND host IN (SELECT value FROM json_each(?1)) ORDER BY id"
    db |> rows(where, [JSON.encode!(hosts)]) |> Enum.filter(&(&1.waits == []))
  end

  @doc "The row of a call, named by its `host`, `agent` and `call`, or nil."
  @spec get(Store.db(), map) :: row | nil
  def get(db, call), do: db |> rows(@here, key(call)) |> List.first()

  defp rows(db, where, args) do
    sql = "SELECT #{Enum.join(@columns, ", ")}, #{@waits} FROM host_calls WHERE #{where}"

    for values <- Store.query(db, sql, args) do
      row = Store.row(@columns ++ [:waits], values)
      outcome = row.outcome && JSON.decode!(row.outcome)
      row = %{row | args: JSON.decode!(row.args), waits: JSON.decode!(row.waits)}
      %{row | outcome: outcome, early: row.early == 1}
    end
  end

  defp key(call), do: [call.host, call.agent, call.call]
end
