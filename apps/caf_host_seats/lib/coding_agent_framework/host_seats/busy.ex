defmodule CodingAgentFramework.HostSeats.Busy do
  @moduledoc """
  What keeps a finished agent on another host from ending by itself (F-891; `model/tla/HostIdle.tla`, rule 10).
  No process: `HostSeats` and `Delegates.HostReports` call it.

  The node refuses an own end while a command of the agent runs, and names the open commands. That is normal for
  an agent that waits for its own run. A command that hangs would keep the agent for good, so each one has a time:
  from the first refusal that names it to the last. Once that is a bound, the command is *due*. The parent is told
  then, and `HostSeats.Symptoms` shows it.

  The time begins again with a refusal that does not name the command, and with new work of the agent, which gives
  it another `key` (`Delegates.HostIdle`). A node of an older build names nothing. There all refusals count for one
  command with no name.

  It is JSON in the start's column `busy`: the `key`, and `of`, each command by its id with `name`, `since`, `at`
  and `due`.
  """

  alias CodingAgentFramework.{HostSeats, Store}

  # The command of a node that does not say which.
  @unsaid ""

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
      iex> body = %{"commands" => [["t1", "mix test"]]}
      iex> busy = Busy.asked(nil, "7:") |> Busy.refused(body, 1_000) |> Busy.refused(body, 5_000)
      iex> {Busy.due(busy, 4_000), Busy.due(busy, 4_001)}
      {[%{id: "t1", name: "mix test", since: 1_000}], []}
      iex> busy |> Busy.refused(%{"commands" => []}, 6_000) |> Busy.refused(body, 9_000) |> Busy.due(1)
      []
      iex> Busy.asked(nil, "7:") |> Busy.refused(%{}, 1_000) |> Busy.refused(%{}, 5_000) |> Busy.due(4_000)
      [%{id: "", name: nil, since: 1_000}]
  """
  @spec refused(String.t() | nil, map, integer) :: String.t() | nil
  def refused(nil, _body, _now), do: nil

  def refused(busy, body, now) do
    %{"of" => before} = busy = JSON.decode!(busy)

    of =
      for [id, name] <- commands(body), into: %{} do
        was = before[id] || %{"since" => now, "due" => false}
        {id, Map.merge(was, %{"name" => name, "at" => now})}
      end

    JSON.encode!(%{busy | "of" => of})
  end

  defp commands(%{"commands" => commands}) when is_list(commands), do: commands
  defp commands(_body), do: [[@unsaid, nil]]

  @doc "The commands that have held the end for `bound` ms, and that the parent was not told of."
  @spec due(String.t() | nil, pos_integer) :: [
          %{id: String.t(), name: String.t() | nil, since: integer}
        ]
  def due(busy, bound) do
    for {id, %{"due" => false, "since" => since, "at" => at} = command} <- of(busy),
        at - since >= bound,
        do: %{id: id, name: command["name"], since: since}
  end

  @doc "The commands of a row that are due, for its symptom: `{since, names}`, or nil. A nil name is not said."
  @spec shown(String.t() | nil) :: {integer, [String.t() | nil]} | nil
  def shown(busy) do
    case for {_, %{"due" => true} = command} <- of(busy), do: {command["since"], command["name"]} do
      [] -> nil
      due -> {due |> Enum.map(&elem(&1, 0)) |> Enum.min(), Enum.map(due, &elem(&1, 1))}
    end
  end

  @doc "The parent was told of the commands `ids` of start `id`, so its symptom begins."
  @spec told(Store.db(), pos_integer, [String.t()]) :: :ok
  def told(_db, _id, []), do: :ok

  def told(db, id, ids) do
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

  # The link writes this column too, in its own process.
  defp change(db, id, fun) do
    Store.transaction(db, fn ->
      with %{} = row <- HostSeats.get(db, id),
           busy when busy != row.busy <- fun.(row),
           do: Store.update(db, "host_seats", id, busy: busy)

      :ok
    end)
  end

  defp key(nil), do: nil
  defp key(busy), do: JSON.decode!(busy)["key"]

  defp of(nil), do: %{}
  defp of(busy), do: JSON.decode!(busy)["of"]
end
