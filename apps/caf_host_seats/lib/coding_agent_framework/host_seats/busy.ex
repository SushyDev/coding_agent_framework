defmodule CodingAgentFramework.HostSeats.Busy do
  @moduledoc """
  What keeps a finished agent on another host from ending by itself (F-891; `model/tla/HostIdle.tla`, rule 10).
  No process: `HostSeats` and `Delegates.HostReports` call it.

  The node refuses an own end as `stale`, and its `cause` says whether that lasts:

    * `commands`: a command of the agent runs, and `commands` names the open ones. That is normal for an agent that
      waits for its own run. One that hangs would keep the agent for good;
    * `login`: the agent's last turn found its account's login lost. Only a new turn changes that;
    * `passing`: another connection, a message behind the end, or a turn that runs. The next end finds it over, or
      there is new work by then.

  Each command has a time, and so has the login: from the first refusal that names it to the last. Once that is a
  bound, it is *due*. The parent is told then, and `HostSeats.Symptoms` shows it. A `passing` refusal is no part of
  that time and changes nothing here, so cuts of the link never add up to a notice, nor do they put one off.

  The time begins again with a refusal that names another lasting cause and not this one, and with new work of the
  agent, which gives it another `key` (`Delegates.HostIdle`). A node of an older build has no `cause`. There all
  refusals count for one thing with no name, those of a cut too, and the notice says that the host gives no reason.

  It is JSON in the start's column `busy`: the `key`, and `of`, each thing by its id with `name`, `since`, `at`
  and `due`.
  """

  alias CodingAgentFramework.{HostSeats, Store}

  # What is no command, by its id in the column. A command has its own id there, after a `c`.
  @login "login"
  @unsaid "unsaid"

  @doc """
  The column once an own end is ordered for what the agent is at, `key`.

      iex> alias CodingAgentFramework.HostSeats.Busy
      iex> busy = Busy.asked(nil, "7:") |> Busy.refused(%{"commands" => [["t1", "mix test"]]}, 1_000)
      iex> Busy.asked(busy, "7:") == busy
      true
      iex> busy |> Busy.asked("8:") |> Busy.due(0)
      []
  """
  @spec asked(String.t() | nil, String.t()) :: String.t()
  def asked(busy, key) do
    if key(busy) == key, do: busy, else: JSON.encode!(%{"key" => key, "of" => %{}})
  end

  @doc """
  The column once the node refused that end with `body`, at `now`.

      iex> alias CodingAgentFramework.HostSeats.Busy
      iex> body = %{"cause" => "commands", "commands" => [["t1", "mix test"]]}
      iex> busy = Busy.asked(nil, "7:") |> Busy.refused(body, 1_000) |> Busy.refused(body, 5_000)
      iex> {Busy.due(busy, 4_000), Busy.due(busy, 4_001)}
      {[%{id: "t1", name: "mix test", since: 1_000}], []}
      iex> Busy.refused(busy, %{"cause" => "passing"}, 9_000) == busy
      true
      iex> login = Busy.refused(busy, %{"cause" => "login"}, 6_000)
      iex> login |> Busy.refused(body, 9_000) |> Busy.due(1)
      []
      iex> login |> Busy.refused(%{"cause" => "login"}, 9_000) |> Busy.due(3_000)
      [%{id: :login, name: "login", since: 6_000}]
      iex> Busy.asked(nil, "7:") |> Busy.refused(%{}, 1_000) |> Busy.refused(%{}, 5_000) |> Busy.due(4_000)
      [%{id: :unsaid, name: nil, since: 1_000}]
  """
  @spec refused(String.t() | nil, map, integer) :: String.t() | nil
  def refused(nil, _body, _now), do: nil

  def refused(busy, %{"cause" => "passing"}, _now), do: busy

  def refused(busy, body, now) do
    %{"of" => before} = busy = JSON.decode!(busy)

    of =
      for {id, name} <- causes(body), into: %{} do
        was = before[id] || %{"since" => now, "due" => false}
        {id, Map.merge(was, %{"name" => name, "at" => now})}
      end

    JSON.encode!(%{busy | "of" => of})
  end

  defp causes(%{"cause" => "commands", "commands" => named}),
    do: for([id, name] <- named, do: {"c" <> id, name})

  defp causes(%{"cause" => "login"}), do: [{@login, "login"}]
  defp causes(_body), do: [{@unsaid, nil}]

  @typedoc "What holds an end: a command by its id, the lost login, or a node that does not say."
  @type id :: String.t() | :login | :unsaid

  @doc "What has held the end for `bound` ms, and the parent was not told of."
  @spec due(String.t() | nil, pos_integer) :: [
          %{id: id, name: String.t() | nil, since: integer}
        ]
  def due(busy, bound) do
    for {id, %{"due" => false, "since" => since, "at" => at} = command} <- of(busy),
        at - since >= bound,
        do: %{id: id(id), name: command["name"], since: since}
  end

  defp id("c" <> id), do: id
  defp id(@login), do: :login
  defp id(@unsaid), do: :unsaid

  defp stored(id) when is_atom(id), do: Atom.to_string(id)
  defp stored(id), do: "c" <> id

  @doc "What is due in a row, for its symptom: `{since, names}`, or nil. A nil name: its host does not say."
  @spec shown(String.t() | nil) :: {integer, [String.t() | nil]} | nil
  def shown(busy) do
    case for {_, %{"due" => true} = command} <- of(busy), do: {command["since"], command["name"]} do
      [] -> nil
      due -> {due |> Enum.map(&elem(&1, 0)) |> Enum.min(), Enum.map(due, &elem(&1, 1))}
    end
  end

  @doc "The parent was told of `ids` of start `id`, so its symptom begins."
  @spec told(Store.db(), pos_integer, [id]) :: :ok
  def told(_db, _id, []), do: :ok

  def told(db, id, ids) do
    ids = Enum.map(ids, &stored/1)

    change(db, id, fn %{busy: busy} ->
      busy = JSON.decode!(busy)
      due = fn {id, command} -> {id, %{command | "due" => command["due"] or id in ids}} end
      JSON.encode!(%{busy | "of" => Map.new(busy["of"], due)})
    end)
  end

  @doc """
  The agent of start `id` is at `key` now, nil when it is not at rest. What was refused for another one is over. An
  end that is on its way keeps it: its refusal is still to come.
  """
  @spec at(Store.db(), pos_integer, String.t() | nil) :: :ok
  def at(db, id, key) do
    change(db, id, fn %{busy: busy, ending: ending} ->
      if ending != nil or key(busy) == key, do: busy
    end)
  end

  # The link writes this column too, in its own process, so what is changed is read again in the transaction. A look
  # that changes nothing takes no write lock.
  defp change(db, id, fun) do
    if changed(db, id, fun) do
      Store.transaction(db, fn ->
        with {:ok, busy} <- changed(db, id, fun),
             do: Store.update(db, "host_seats", id, busy: busy)
      end)
    end

    :ok
  end

  defp changed(db, id, fun) do
    with %{} = row <- HostSeats.get(db, id),
         busy when busy != row.busy <- fun.(row),
         do: {:ok, busy},
         else: (_same_or_none -> nil)
  end

  defp key(nil), do: nil
  defp key(busy), do: JSON.decode!(busy)["key"]

  defp of(nil), do: %{}
  defp of(busy), do: JSON.decode!(busy)["of"]
end
