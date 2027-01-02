defmodule CodingAgentFramework.Delegates.Work do
  @moduledoc """
  Whether a delegate's work has ended, as its owner answers the `Scheduler` about the lease
  that admitted it (`model/tla/Schedule.tla`'s `work`; F-134's new-1). The lease names the
  delegate's row in `Delegates`' table, written `starting` before the lease is asked for, as
  `{"delegate", "<host>:<id>"}`. A pure module over connections of its own to `Delegates`'
  table and, through `Sessions.Agents`, to the agent rows, so the `Scheduler` never waits on
  `Delegates`' process, which may be waiting on it.

  The work is `:live` while the row may still start or run a process: `starting`, `resuming`,
  `going_on` (the word to go on after a usage limit), and `running` (a running delegate whose process is gone may be resumed once, under the same
  lease). It has `:ended` once it is `refused`, `finished` or `failed` and its agent row is free
  of a process (`Sessions.Agents.free?/1`), or a newer start owns its name. A refused start is
  read as a finished one is: a start may reach `Sessions` after its row was refused, and its
  process then lives under that row (`Delegate.tla`'s WorkEndedIsFree; F-163's new-1). A row
  that does not exist never runs anything: ended.

  A finished row whose seat is `free` has ended too, though its process idles (F-301,
  `Delegate.tla`'s `seat`): its report is delivered and nothing is due to it, and no row goes in
  to it until a lease is granted again for its next turn (`delegate/2`, which `Mailbox` reads).
  Every lease of the row is then released; one asked for its next turn is live while the seat
  is `asking`, and after.

      {:ok, work} = Delegates.Work.open(path, path, "ws")
      Delegates.Work.states(work, ["ws:12"])
      #=> %{"ws:12" => :live}
  """

  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Store

  @enforce_keys [:db, :agents, :host]
  defstruct [:db, :agents, :host]

  @type t :: %__MODULE__{}

  # The seats `Mailbox` puts nothing in through: closed for its check, free, or asked for.
  @unseated ~w(closing free asking)

  @doc "Opens its own connections: `Delegates`' file and `Sessions`' file, for `host`."
  @spec open(String.t(), String.t(), String.t()) :: {:ok, t} | {:refused, term}
  def open(db, sessions_db, host) do
    with {:ok, conn} <- Table.open_read(db),
         {:ok, agents} <- Agents.open(sessions_db, host),
         do: {:ok, %__MODULE__{db: conn, agents: agents, host: host}}
  end

  @doc "The holder key of row `id` on `host`, as a lease names it."
  @spec key(String.t(), integer) :: String.t()
  def key(host, id), do: "#{host}:#{id}"

  @doc """
  Whether the work of the row each of `keys` names is `:live` or has `:ended`, by key. However
  many keys, it reads at most three times: the rows, then, for those whose own row does not say
  it, the latest row of each name and the agent rows (F-944).
  """
  @spec states(t, [String.t()]) :: %{String.t() => :live | :ended | {:unknown, term}}
  def states(%__MODULE__{} = work, keys) do
    ids = for key <- keys, {:ok, id} <- [parse(work, key)], into: %{}, do: {key, id}
    rows = ids |> Map.values() |> Store.in_parts(&Table.standings(work.db, &1))
    names = for row <- rows, by_row(row) == nil, do: row.name
    latest = names |> Store.in_parts(&Table.latest_ids(work.db, work.host, &1)) |> Map.new()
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
  The latest `Delegates` row of agent `name`, as `Mailbox` reads it (its `delegate:` function):
  its `status`, its report's state `report` (`held`, `taken` or `unreported`), its `seat`, and
  `seated`, whether a row may go in to it now (F-301, `Delegate.tla`'s `Gated`): false while it
  is finished and its seat is not held (`closing`, `free` or `asking`). `waits` is the app's word
  that a turn's replies may wait (F-1104): `{turn, until}`, the turn by when it began, or nil. Nil
  for a name that is no delegate here. `Mailbox` reads it in the step that marks a row or stores a
  headless delegate's reply, and at a send (F-639).

      Delegates.Work.delegate(work, "app-unit-review")
      #=> %{status: "finished", report: "taken", seat: "free", seated: false, waits: nil}
  """
  @spec delegate(t, String.t()) :: map | nil
  def delegate(%__MODULE__{} = work, name) do
    case Table.latest_of(work.db, work.host, name) do
      nil ->
        nil

      row ->
        waits = if row.word_turn && row.word_until, do: {row.word_turn, row.word_until}
        row = Map.put(row, :seated, seated?(row))
        row |> Map.take([:status, :report, :seat, :seated]) |> Map.put(:waits, waits)
    end
  end

  defp seated?(%{status: "finished", seat: seat}) when seat in @unseated, do: false
  defp seated?(_row), do: true

  # What the row alone says, or nil.
  defp by_row(nil), do: :ended
  defp by_row(%{status: s}) when s in ~w(starting resuming going_on running), do: :live
  defp by_row(%{status: "finished", seat: "free"}), do: :ended
  defp by_row(_row), do: nil

  # Refused, finished, failed or ended: no process of it may live once its agent row is free.
  defp by_agent(row, latest, agents) do
    if latest[row.name] != row.id or Agents.free?(agents[row.name]), do: :ended, else: :live
  end

  defp parse(work, key) do
    # The id follows the last colon: a host's name may hold one.
    with [_, host, n] <- Regex.run(~r/\A(.*):(\d+)\z/, key),
         true <- host == work.host do
      {:ok, String.to_integer(n)}
    else
      _ -> {:unknown, {:not_mine, key}}
    end
  end
end
