defmodule CodingAgentFramework.HostActs do
  @moduledoc """
  What a person does about the agents on other hosts, for an instance's tree (F-891, unit 7f): about one start that a
  symptom names (`CodingAgentFramework.HostSeats.Acts`), and about a host that does not come back
  (`CodingAgentFramework.HostSeats.Removals`). Those decide. This module finds the parts that they need.

  No process: each act runs in the caller, on a connection of its own. Each is a row of `Acts` on `host:<host>`, with
  the person's name, claimed before the act and settled by its answer. Every ask is a row of its own, so one whose
  caller died blocks no later one. What may be done twice is for the store to say, in the act's own transaction.

  `on` has the instance's parts: the `path` of its store, `acts`, `cues`, `links`, and `moves`, which is nil when no host
  of the config has a node. A removed host can then still be read, and its starts given up.
  """

  alias CodingAgentFramework.{Acts, Cues, HostLinks, HostSeats, Store}
  alias CodingAgentFramework.HostSeats.{Moves, Removals}

  @type on :: %{
          path: Path.t(),
          acts: pid,
          cues: pid,
          links: pid | nil,
          moves: pid | nil
        }

  @typedoc "What a person does about a start: `CodingAgentFramework.host_start/4` says what each is."
  @type act :: :ask_again | :seen | :word | :give_up | {:choose, HostSeats.Acts.choice()}

  @doc "Does `act` about start `id`, for `who`."
  @spec start(on, pos_integer, act, String.t()) ::
          {:ok, :done | map} | {:refused, term} | {:unknown, term}
  def start(on, id, act, who) do
    stored(on, "host_seats", {:refused, {:no_start, id}}, fn db ->
      with %{} = row <- HostSeats.get(db, id) || {:refused, {:no_start, id}} do
        {name, detail} = named(act)
        about = Map.merge(detail, %{start: id, agent: row.agent})

        answer =
          recorded(on, who, row.host, name, about, fn -> done(on, db, row, act) end)

        # The step that is due now begins at once, also when it is not known whether the act was done.
        if elem(answer, 0) != :refused and on.moves != nil, do: Moves.look(on.moves, row.host)
        answer
      end
    end)
  end

  defp named({:choose, choice}), do: {:choose, choice}
  defp named(act), do: {act, %{}}

  defp done(on, db, row, :ask_again), do: only(HostSeats.Acts.ask_again(db, row.id, cue(on)))
  defp done(on, db, row, :seen), do: only(HostSeats.Acts.seen(db, row.id, cue(on)))

  defp done(on, db, row, :word) do
    with {:ok, _} = answer <- HostSeats.word(db, row.id) do
      cue(on).(%{topic: "host_agents:#{row.host}", ids: [row.agent]})
      only(answer)
    end
  end

  defp done(on, db, row, {:choose, choice}) do
    with {:ok, at, timeout} <- place(on, row) do
      HostSeats.Acts.choose(db, at, row.id, choice, notify: cue(on), timeout: timeout)
    end
  end

  # The link of a removed host takes nothing, and there is none once the host has left the config.
  defp done(on, db, row, :give_up) do
    if Removals.at(db, row.host) != nil do
      HostSeats.Acts.give_up(db, nil, row.id, cue(on))
    else
      link(on, row.host, &only(HostSeats.Acts.give_up(db, &1, row.id, cue(on))))
    end
  end

  defp only({:ok, _}), do: {:ok, :done}
  defp only(answer), do: answer

  defp place(%{moves: nil}, row), do: {:refused, {:no_node, row.host}}
  defp place(%{moves: moves}, row), do: Moves.place(moves, row.host, row.project)

  @doc "What a removal of `host` would close now."
  @spec removal(on, String.t()) :: {:ok, Removals.closes()} | {:refused, term} | {:unknown, term}
  def removal(on, host) do
    opened(on, fn db -> link(on, host, &Removals.shown(db, &1, host)) end)
  end

  @doc "`who` removes `host`, as they were shown it: `counts` are the numbers of what `removal/2` answered."
  @spec remove(on, String.t(), Removals.counts(), String.t()) ::
          {:ok, Removals.closes()} | {:refused, term} | {:unknown, term}
  def remove(on, host, counts, who) do
    opts = [counts: counts, who: who, calls: &HostLinks.removed/2]

    recorded(on, who, host, :remove, counts, fn ->
      link(on, host, &Removals.remove(&1, host, opts))
    end)
  end

  @doc "`who` takes the removed `host` back."
  @spec take_back(on, String.t(), String.t()) ::
          {:ok, %{ends: [String.t()], word: [String.t()]}} | {:refused, term} | {:unknown, term}
  def take_back(on, host, who) do
    recorded(on, who, host, :take_back, %{}, fn ->
      link(on, host, &Removals.take_back(&1, host))
    end)
  end

  @doc "The removed hosts whose list is open, in the store at `path`. A store with no such table is left as it is."
  @spec removed(Path.t()) :: {:ok, [map]} | {:refused, term}
  def removed(path), do: Store.read_only(path, "host_removals", [], &Removals.list/1)

  @doc "`who` has read the list of the removed `host`."
  @spec close(on, String.t(), String.t()) :: {:ok, :done} | {:refused, term} | {:unknown, term}
  def close(on, host, who) do
    stored(on, "host_removals", {:refused, :not_shown}, fn db ->
      recorded(on, who, host, :close_removed, %{}, fn ->
        with :ok <- Removals.close(db, host), do: {:ok, :done}
      end)
    end)
  end

  defp link(%{links: nil}, host, _ask), do: {:refused, {:no_node, host}}
  defp link(%{links: links}, host, ask), do: HostLinks.ask(links, host, ask)

  defp cue(on), do: &Cues.cue(on.cues, &1)

  defp recorded(on, who, host, name, about, fun) do
    asked = [System.os_time(:millisecond), System.unique_integer([:positive])]
    state = Map.put(about, :asked, asked)

    with {:ok, act} <- Acts.claim(on.acts, who, "host:#{host}", state, name) do
      answer = kept(fun)
      Acts.answered(on.acts, act, answer)
      answer
    end
  end

  # An instance that never had such a row gets no table of them by an ask.
  defp stored(on, table, none, fun) do
    case Store.read_only(on.path, table, false, fn _ -> true end) do
      {:ok, true} -> opened(on, fun)
      {:ok, false} -> none
      refused -> refused
    end
  end

  defp opened(on, fun) do
    kept(fn -> with({:ok, db} <- HostSeats.open(on.path), do: fun.(db)) end)
  end

  # The transaction that found the store busy wrote nothing.
  defp kept(fun) do
    fun.()
  rescue
    Store.Busy -> {:refused, {:sqlite, :busy}}
  end
end
