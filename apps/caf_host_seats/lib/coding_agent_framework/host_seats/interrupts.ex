defmodule CodingAgentFramework.HostSeats.Interrupts do
  @moduledoc """
  The interrupt of an agent's turn on another host, as the instance's store has it (F-891;
  `model/tla/InterruptAsk.tla`, and `HostInterrupt.tla` for the node). It starts no process and writes no table
  but the link's orders.

  Each call has a row in `Acts`, whose detail is what `named/4` answers: the `host`, the agent's `fence`, the
  `turn` by the message that began it, `after`, the last order for that turn that had an outcome then, and
  `until`, the end of the call's bound in ms. Several calls for one turn share one order, the first one past
  `after`. So each row finds its order and its outcome without a column for it, also after a restart.

  `order/5` stores nothing once `until` is over. So a call that has no order then never gets one, and `due/4`
  says `not_sent`.

  An answer is `{:ok, %{host, interrupted, subagents, count}}`, or `{:refused | :unknown, {:interrupt, host, why}}`
  with a `why` of `reasons/0`. `interrupted` is `:turn`, `:own_turn` for a turn that the agent began by itself after
  the named one, or `:subagents` when no turn was stopped. `subagents` has the names of the background subagents
  that it ended, at most 20, and `count` counts them all. `CodingAgentFramework.MCP.text/1` has the words.
  """

  alias CodingAgentFramework.{Link, Store}
  alias CodingAgentFramework.Sessions.Hosts

  @kind "interrupt"
  @within 5_000

  # Before anything is sent, then what a node says.
  @refused ~w(no_turn other_release host_off host_cut host_removed not_sent)a ++
             ~w(stale no_process ended late not_written turn_ended other_turn message_waiting)a ++
             ~w(commands_open no_message interrupt_open gone not_followed bad)a
  # What the instance says, then what a node says.
  @unknown ~w(late given_up store_lost removed passed)a ++ ~w(exited row_unreadable)a
  @words %{
    refused: Map.new(@refused, &{Atom.to_string(&1), &1}),
    unknown: Map.new(@unknown, &{Atom.to_string(&1), &1})
  }
  @stopped %{"turn" => :turn, "own_turn" => :own_turn, "subagents" => :subagents}

  @type asked :: %{String.t() => String.t() | integer}
  @type answer :: {:ok, map} | {:refused | :unknown, {:interrupt, String.t(), term}}

  @doc "How long a call waits for the outcome, in ms."
  @spec within() :: pos_integer
  def within, do: @within

  @doc """
  Each reason of an answer, as `{:refused | :unknown, word}`. Three have more: `{:host_off, since}`,
  `{:commands_open, names, count}` and `{:bad, field}`. A word of a node that is not here is `{:other, text}`.
  """
  @spec reasons() :: [{:refused | :unknown, atom}]
  def reasons,
    do: for(why <- @refused, do: {:refused, why}) ++ for(why <- @unknown, do: {:unknown, why})

  @doc """
  The turn that an interrupt of `agent` on `host` names now, for the row of the call. Refused `no_turn` when no
  message to it has a turn open, as far as its node told. The call waits `within` ms. Read all of it in one
  snapshot.
  """
  @spec named(Store.db(), String.t(), String.t(), integer) :: {:ok, asked} | answer
  def named(db, host, agent, within \\ @within) do
    with %{fence: fence} <- Hosts.agent(db, host, agent),
         turn when turn != nil <- Hosts.open_turn(db, host, agent) do
      until = now() + within
      asked = %{"host" => host, "fence" => fence, "turn" => turn, "after" => 0, "until" => until}
      over = for %{id: id, outcome: outcome} <- all(db, agent, asked), outcome != nil, do: id
      {:ok, %{asked | "after" => Enum.max(over, fn -> 0 end)}}
    else
      nil -> refused(host, :no_turn)
    end
  end

  @doc """
  The order of a call, for the function of `Link.write/2`: none when it has one already. `connection` is the
  name of the link's connection, which the node compares. It throws the refusal `not_sent` once the call's
  bound is over. `Sessions.Hosts.orders/3` throws its own when the agent was given up meanwhile.

      Link.write(link, &Interrupts.order(&1, "app-fix", asked, name))
  """
  @spec order(Store.db(), String.t(), asked, String.t(), integer) :: [map]
  def order(db, agent, %{"host" => host} = asked, connection, now \\ now()) do
    cond do
      now > asked["until"] ->
        throw(refused(host, :not_sent))

      all(db, agent, asked) != [] ->
        []

      true ->
        body = %{"turn" => asked["turn"], "connection" => connection}
        Hosts.orders(db, host, [%{agent: agent, kind: @kind, fence: asked["fence"], body: body}])
    end
  end

  @doc """
  What came of a call: nil while it has no order, `:open` while its order has no outcome, else the answer. The
  give-up of an agent ends the wait for an order that is open: its node may never say more.
  """
  @spec outcome(Store.db(), String.t(), asked) :: nil | :open | answer
  def outcome(db, agent, asked),
    do: db |> all(agent, asked) |> List.first() |> said(db, agent, asked["host"])

  @doc """
  The answer that settles the row of a call whose process may be gone, or nil when it is too early. Once the
  bound is over it looks again under the store's write lock: an order that was being stored is there then, and
  none comes later.
  """
  @spec due(Store.db(), String.t(), asked, integer) :: nil | answer
  def due(db, agent, asked, now \\ now()) do
    late? = now > asked["until"]

    case outcome(db, agent, asked) do
      :open ->
        nil

      nil when late? ->
        Store.transaction(db, fn -> outcome(db, agent, asked) || none(db, asked) end) |> settled()

      answer ->
        answer
    end
  end

  # When its host was removed and taken back meanwhile, the call may have had an order that is another one now.
  defp none(db, %{"host" => host, "until" => until}) do
    if Link.replaced?(db, host, until - @within),
      do: unknown(host, :removed),
      else: refused(host, :not_sent)
  end

  defp settled(:open), do: nil
  defp settled(answer), do: answer

  @doc """
  The answer of the last interrupt that was ordered for the agent that `host` has under this name now, also of
  one that a call was told `late` for; nil when there was none. While its order is open it is `late`.
  """
  @spec last(Store.db(), String.t(), String.t()) :: nil | answer
  def last(db, host, agent) do
    with %{fence: fence} <- Hosts.agent(db, host, agent),
         %{fence: ^fence} = order <- db |> Link.orders(host, agent, @kind, 0) |> List.last() do
      case said(order, db, agent, host) do
        :open -> unknown(host, :late)
        answer -> answer
      end
    else
      _ -> nil
    end
  end

  @doc """
  A refusal with a reason of `reasons/0`.

      iex> CodingAgentFramework.HostSeats.Interrupts.refused("box", :no_turn)
      {:refused, {:interrupt, "box", :no_turn}}
  """
  @spec refused(String.t(), term) :: answer
  def refused(host, why), do: {:refused, {:interrupt, host, why}}

  @doc "An unknown outcome with a reason of `reasons/0`."
  @spec unknown(String.t(), term) :: answer
  def unknown(host, why), do: {:unknown, {:interrupt, host, why}}

  # The orders of a call's turn that are its own or came after it.
  defp all(db, agent, %{"host" => host, "fence" => fence, "turn" => turn} = asked) do
    for %{fence: ^fence, body: %{"turn" => ^turn}} = order <-
          Link.orders(db, host, agent, @kind, asked["after"]),
        do: order
  end

  defp said(nil, _db, _agent, _host), do: nil

  defp said(%{outcome: nil, fence: fence}, db, agent, host) do
    if match?(%{fence: ^fence}, Hosts.agent(db, host, agent)),
      do: :open,
      else: unknown(host, :given_up)
  end

  defp said(%{outcome: "done", detail: %{"interrupted" => what} = body}, _db, _agent, host)
       when is_map_key(@stopped, what) do
    said = %{subagents: body["subagents"] || [], count: body["count"] || 0}
    {:ok, Map.merge(said, %{host: host, interrupted: @stopped[what]})}
  end

  defp said(%{outcome: "refused", detail: body}, _db, _agent, host),
    do: refused(host, why(:refused, body))

  defp said(%{detail: body}, _db, _agent, host), do: unknown(host, why(:unknown, body))

  defp why(:refused, %{"reason" => "commands_open"} = body),
    do: {:commands_open, body["open"] || [], body["count"] || 0}

  defp why(kind, %{"reason" => reason}) when is_binary(reason) do
    case {@words[kind], JSON.decode(reason)} do
      {_, {:ok, ["bad", field]}} -> {:bad, field}
      {%{^reason => word}, _} -> word
      _ -> {:other, reason}
    end
  end

  defp why(_kind, _body), do: {:other, "no reason"}

  defp now, do: System.os_time(:millisecond)
end
