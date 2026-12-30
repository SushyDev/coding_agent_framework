defmodule CodingAgentFramework.Mains.Work do
  @moduledoc """
  Whether a main session's start has ended its work, as its owner answers the `Scheduler` about
  the lease that admitted it (`model/tla/Schedule.tla`'s `work`, as `Delegates.Work` answers for
  a delegate). The lease names the start's row in `Mains.Starts`, written `starting` before the
  lease is asked for, as `{"main", "<host>:<id>"}`. A pure module over connections of its own,
  so the `Scheduler` never waits on `Mains`' process, which may be waiting on it.

  The work is `:live` while the start is under way (`starting`) and while its agent row may hold
  a process or a move of it is under way. It has `:ended` once the start was `refused`, once its
  agent row is free of a process with no move under way (`Sessions.Agents.free?/1`), or once a
  newer start owns its name. A row that does not exist never runs anything: ended.

      {:ok, work} = Mains.Work.open(path, path, "ws")
      Mains.Work.states(work, ["ws:3"])
      #=> %{"ws:3" => :live}
  """

  alias CodingAgentFramework.Mains.Starts
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Store

  @enforce_keys [:db, :agents, :host]
  defstruct [:db, :agents, :host]

  @type t :: %__MODULE__{}

  @doc "Opens its own connections: `Mains`' file and `Sessions`' file, for `host`."
  @spec open(String.t(), String.t(), String.t()) :: {:ok, t} | {:refused, term}
  def open(db, sessions_db, host) do
    with {:ok, conn} <- Starts.open(db),
         {:ok, agents} <- Agents.open(sessions_db, host),
         do: {:ok, %__MODULE__{db: conn, agents: agents, host: host}}
  end

  @doc "The holder key of row `id` on `host`, as a lease names it."
  @spec key(String.t(), integer) :: String.t()
  def key(host, id), do: "#{host}:#{id}"

  @doc """
  Whether the work of the row each of `keys` names is `:live` or has `:ended`, by key. However
  many keys, it reads at most three times, as `Delegates.Work.states/2` does (F-944).
  """
  @spec states(t, [String.t()]) :: %{String.t() => :live | :ended | {:unknown, term}}
  def states(%__MODULE__{} = work, keys) do
    ids = for key <- keys, {:ok, id} <- [parse(work, key)], into: %{}, do: {key, id}
    rows = ids |> Map.values() |> Store.in_parts(&Starts.standings(work.db, &1))
    names = for row <- rows, by_row(row) == nil, do: row.name
    latest = names |> Store.in_parts(&Starts.latest_ids(work.db, work.host, &1)) |> Map.new()
    agents = names |> Store.in_parts(&Agents.named(work.agents, &1)) |> Map.new(&{&1.name, &1})
    rows = Map.new(rows, &{&1.id, &1})

    Map.new(keys, fn key ->
      case ids do
        %{^key => id} -> {key, by_row(rows[id]) || by_agent(rows[id], latest, agents)}
        _ -> {key, {:unknown, {:not_mine, key}}}
      end
    end)
  end

  @doc """
  The accounts that main sessions have now, each once: of every one that started and did not end,
  on any host, both accounts while it moves (`Sessions.Agents.main_accounts/1`), and of each start
  whose account is picked and whose lease or launch is still under way (F-1074). The starts are
  read first: one that leaves them meanwhile has its agent row by then.

      Mains.Work.accounts(work)
      #=> ["work"]
  """
  @spec accounts(t) :: [String.t()]
  def accounts(%__MODULE__{} = work) do
    starting = for row <- Starts.starting_rows(work.db, work.host), do: row.account
    Enum.uniq(starting ++ Agents.main_accounts(work.agents))
  end

  defp parse(work, key) do
    # The id follows the last colon: a host's name may hold one.
    with [_, host, n] <- Regex.run(~r/\A(.*):(\d+)\z/, key),
         true <- host == work.host,
         do: {:ok, String.to_integer(n)}
  end

  # What the row alone says, or nil.
  defp by_row(nil), do: :ended
  defp by_row(%{status: "starting"}), do: :live
  defp by_row(%{status: "refused"}), do: :ended
  defp by_row(_row), do: nil

  defp by_agent(row, latest, agents) do
    agent = agents[row.name]

    cond do
      latest[row.name] != row.id -> :ended
      Agents.moving?(agent) -> :live
      Agents.free?(agent) -> :ended
      true -> :live
    end
  end
end
