defmodule CodingAgentFramework.HostSeats.Symptoms do
  @moduledoc """
  What a person has to see of the starts on other hosts, as symptoms for `CodingAgentFramework.Watch`
  (F-891, unit 7e). Each is shown only, and nothing acts on it. No process: `HostSeats.Moves` calls `write/2`.

  Its target is the agent. Its `evidence` has the start, the agent, the host, the project, the branch, the parent,
  `why`, whether a person `removed` the host (`HostSeats.Removals`), and the commits that are known: `base`, where the start began, `told`, its end, and `fetched`, the newest one
  that is here. The kinds:

  - `host_unsure`: nobody can say whether the process still runs there (`HostSeats.unsure/1`): `store_lost`,
    `["passed", what]` or `["left", tries, reason]`. A person looks there and gives their word;
  - `host_no_head`: the start is over, and no host will tell its last commit. That is a person's word too;
  - `host_head_held`: the last commit is late. `why` has the processes that hold it, or what the node could not
    read. It comes once they are gone;
  - `host_work`: the start is over, and what it did can't be taken in or cleared away. `why` is the row's `stuck`:
    `lost`, `moved` or `kept`. `Acts.ask_again/3` asks the host once more, and `Acts.choose/5` takes one of the two
    commits of a `moved`;
  - `host_tree_gone`: the worktree was gone when the agent was to go on. It was not done, and what it had not
    committed is lost. It passes once a person read it (`Acts.seen/3`), or a later start has its name or its branch.
  - `host_busy`: the agent is finished, and something has kept it from ending by itself for long. `why` has the names
    of its commands that do, `login` for a lost login, and nil where its host does not say. Nothing ends it but its
    parent or a person. It passes once the agent has new work or is over.

  Of a removed host a start shows only while it holds its branch: as `host_no_head`, or as `host_work` with
  `["lost", "removed"]`. It asks for `Acts.give_up/4`, the one act that such a host allows.

  A branch that is lost while its agent still runs is no symptom: the agent may have left it for a moment, and
  the fetch after its next turn settles that. A step that failed is none either: it is tried again, and its row says
  so.

  A state is one occurrence, by the start and the time it began, since the `Watch` never opens a state twice.
  """

  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.{HostSeats, Store, Watch}

  @source "host_seats"
  @kinds ~w(host_unsure host_no_head host_head_held host_work host_tree_gone host_busy)

  @doc "The kinds it writes, each on the default list of the `Watch`."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  Records what is there now, and passes what is not any more. Answers `:ok`, or what the `Watch` answered instead.
  Then nothing was passed, and the next call makes up for it.
  """
  @spec write(Store.db(), GenServer.server()) :: :ok | {:refused, term} | {:unknown, term}
  def write(db, watch) do
    symptoms = read(db)

    with :ok <- each(symptoms, &Watch.record(watch, &1)) do
      each(@kinds, fn kind ->
        mine = Enum.filter(symptoms, &(&1.kind == kind))
        present = %{targets: Enum.map(mine, & &1.target), states: Enum.map(mine, & &1.state)}
        Watch.pass(watch, {@source, kind}, present)
      end)
    end
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        {:ok, _} -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  @doc "The symptoms of all starts now."
  @spec read(Store.db()) :: [map]
  def read(db) do
    unsure =
      for {row, why} <- HostSeats.unsure(db) do
        kind = if why == "no_head", do: "host_no_head", else: "host_unsure"
        symptom(db, kind, row, row.doubted || row.at, why)
      end

    held =
      for row <- HostSeats.held(db) do
        held = JSON.decode!(row.held)
        symptom(db, "host_head_held", row, held["since"] || row.at, held)
      end

    work =
      for %{stuck: stuck} = row <- HostSeats.stuck(db),
          do: symptom(db, "host_work", row, row.stuck_since, stuck)

    gone =
      for row <- HostSeats.trees_gone(db),
          do: symptom(db, "host_tree_gone", row, row.at, "tree_gone")

    busy =
      for row <- HostSeats.busy(db) do
        {since, names} = HostSeats.Busy.shown(row.busy)
        symptom(db, "host_busy", row, since, names)
      end

    unsure ++ held ++ work ++ gone ++ busy
  end

  defp symptom(db, kind, row, since, why) do
    start = Starts.get(db, row.id)
    # `at` moves with each write to the row, and a tree goes once.
    began = if kind == "host_tree_gone", do: "", else: ":#{since}"

    %{
      kind: kind,
      target: row.agent,
      state: "#{kind}:#{row.id}#{began}",
      source: @source,
      since: since,
      evidence:
        row
        |> Map.take(~w(agent host project branch parent)a)
        |> Map.merge(%{start: row.id, why: plain(why)})
        |> Map.put(:removed, HostSeats.Removals.at(db, row.host) != nil)
        |> Map.merge(%{base: start.base, told: start.ended, fetched: start.got})
    }
  end

  # The row's columns hold JSON, and `unsure/1` has words of its own too.
  defp plain(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, value} -> value
      {:error, _} -> text
    end
  end

  defp plain(value), do: value
end
