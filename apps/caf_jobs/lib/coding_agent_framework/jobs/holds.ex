defmodule CodingAgentFramework.Jobs.Holds do
  @moduledoc """
  `holds`: which run has which numbered copy of a host (F-923, `model/tla/CopyPick.tla`), one row
  per run and host, in `Jobs`' file, which `Jobs` alone writes.

  A run picks its copy of a host once (`take/3`) and keeps it over all its jobs there, their
  compares and their fetches. `over` is 1 once somebody said that the run ended (`over/2`).
  `state` is `held`, or how the hold ended:

    * `done`: the run ended, and none of its processes or fetches was left;
    * `unfetched`: no process waited for the run any more, and the bound passed. A later fetch is
      refused by that name;
    * `lost`: the run ended while a job of it was still open, as on a host that does not answer.
      Its processes may write the copy, so the copy is not free yet;
    * `ended`: that job's end was read since, so the copy is free.

  A job's row leaves `asked`, `starting` and `running` only once nothing of it was sent or every
  process of it was read dead. So a copy is free only when no such row of its run names it.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "holds.db")
      iex> alias CodingAgentFramework.Jobs.{Holds, Table}
      iex> {:ok, db} = Table.open(path)
      iex> place = %{run: "r1", host: "h", project: "p"}
      iex> Holds.take(db, place, ["+copy-2", "+copy-1"])
      {:ok, "+copy-2"}
      iex> Holds.take(db, place, ["+copy-1"])
      {:ok, "+copy-2"}
      iex> Holds.take(db, %{place | run: "r2"}, ["+copy-2"])
      {:ok, "+copy-1"}
      iex> Holds.take(db, %{place | run: "r3"}, ["+copy-2", "+copy-1"])
      {:ok, "+copy-3"}
  """

  alias CodingAgentFramework.Jobs.Table
  alias CodingAgentFramework.Store

  @columns ~w(run host project copy state over until)a
  # The unique index is the rule itself: whatever the code above it checks, the store refuses a
  # second run in a copy that is not free.
  @schema """
  CREATE TABLE IF NOT EXISTS holds (
    run TEXT NOT NULL, host TEXT NOT NULL, project TEXT NOT NULL, copy TEXT NOT NULL,
    state TEXT NOT NULL, over INTEGER NOT NULL, until INTEGER, PRIMARY KEY (run, host));
  CREATE UNIQUE INDEX IF NOT EXISTS holds_live ON holds (host, project, copy)
    WHERE state IN ('held', 'lost');
  """

  @doc "The table's schema, run where `Jobs` opens its file."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc """
  The copy of `place`'s host for `place`'s run, as `{:ok, copy}`: the one it holds there, else
  the first of `order` that is free, else the lowest number that is neither held, nor in `order`,
  nor in `place`'s `busy`, the copies whose turn is not free. So no run waits for a copy. A run
  whose hold there ended is `{:refused, {:hold_ended, state}}`.
  """
  @spec take(Store.db(), map, [String.t()]) :: {:ok, String.t()} | {:refused, term}
  def take(db, place, order) do
    case get(db, place.run, place.host) do
      nil ->
        taken = for h <- live(db), h.host == place.host, h.project == place.project, do: h.copy
        busy = Map.get(place, :busy, [])
        copy = Enum.find(order, &(&1 not in taken)) || next(taken ++ order ++ busy)
        put(db, Map.merge(place, %{copy: copy, state: "held", over: 0, until: nil}))
        {:ok, copy}

      %{state: "held", over: 0, copy: copy} ->
        {:ok, copy}

      %{state: "held"} ->
        {:refused, {:hold_ended, "done"}}

      %{state: state} ->
        {:refused, {:hold_ended, state}}
    end
  end

  defp next(names),
    do:
      1
      |> Stream.iterate(&(&1 + 1))
      |> Stream.map(&"+copy-#{&1}")
      |> Enum.find(&(&1 not in names))

  @doc """
  Whether `run` may work in `copy` of `host`: `:ok`, `{:refused, :no_hold}`, or `{:refused,
  {:hold_ended, state}}`.
  """
  @spec check(Store.db(), String.t(), String.t(), String.t()) :: :ok | {:refused, term}
  def check(db, run, host, copy) do
    case get(db, run, host) do
      %{state: "held", copy: ^copy} -> :ok
      %{copy: ^copy, state: state} -> {:refused, {:hold_ended, state}}
      _none_or_another -> {:refused, :no_hold}
    end
  end

  @doc "Says that `run` ended. `settle/4` ends its holds."
  @spec over(Store.db(), String.t()) :: :ok
  def over(db, run) do
    for %{run: ^run} = hold <- live(db), do: put(db, %{hold | over: 1})
    :ok
  end

  @doc """
  Moves every hold as far as it can go at `now` (wall-clock ms). `claimed` names the runs a
  process works for. `bound` is how long a hold stays with no such process and no open job, in ms;
  it counts from the first settle that sees neither.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "settle.db")
      iex> alias CodingAgentFramework.Jobs.{Holds, Table}
      iex> {:ok, db} = Table.open(path)
      iex> Holds.take(db, %{run: "r1", host: "h", project: "p"}, [])
      iex> job = %{id: "j1", run: "r1", host: "h", project: "p", name: "w", copy: "+copy-1"}
      iex> Table.put(db, Map.put(job, :state, "running"))
      iex> Holds.over(db, "r1")
      iex> state = fn claimed ->
      ...>   Holds.settle(db, MapSet.new(claimed), 0, 1)
      ...>   Holds.get(db, "r1", "h").state
      ...> end
      iex> state.([])
      "lost"
      iex> Table.put(db, Map.put(job, :state, "exited"))
      iex> {state.(["r1"]), state.([])}
      {"lost", "ended"}
  """
  @spec settle(Store.db(), MapSet.t(String.t()), integer, pos_integer) :: :ok
  def settle(db, claimed, now, bound) do
    for hold <- live(db) do
      new = step(hold, open?(db, hold), hold.run in claimed, now, bound)
      if new != hold, do: put(db, new)
    end

    :ok
  end

  defp step(%{state: "lost"} = hold, open, claimed, _now, _bound),
    do: if(open or claimed, do: hold, else: %{hold | state: "ended"})

  defp step(%{over: 1} = hold, true, _claimed, _now, _bound), do: %{hold | state: "lost"}
  defp step(%{over: 1} = hold, false, false, _now, _bound), do: %{hold | state: "done"}

  defp step(hold, open, claimed, _now, _bound) when open or claimed, do: %{hold | until: nil}
  defp step(%{until: nil} = hold, _, _, now, bound), do: %{hold | until: now + bound}

  defp step(%{until: until} = hold, _, _, now, _bound),
    do: if(until <= now, do: %{hold | state: "unfetched"}, else: hold)

  defp open?(db, hold) do
    Enum.any?(Table.of_run(db, hold.run), fn row ->
      row.host == hold.host and Table.copy(row) == hold.copy and
        row.state in ~w(asked starting running)
    end)
  end

  @doc """
  Starts every bound again. `Jobs` calls it at its start: no process of this life claimed a hold
  yet, and the one that takes the run on needs its time.
  """
  @spec restart(Store.db()) :: :ok
  def restart(db) do
    for %{until: until} = hold when until != nil <- live(db), do: put(db, %{hold | until: nil})
    :ok
  end

  @doc """
  Removes the ended holds of `row`'s host and project but the newest `keep`. A run whose hold is
  gone may read its copy no more than before: `check/4` answers `:no_hold`.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "sweep.db")
      iex> alias CodingAgentFramework.Jobs.{Holds, Table}
      iex> {:ok, db} = Table.open(path)
      iex> place = %{host: "h", project: "p"}
      iex> for r <- ~w(r1 r2 r3), do: Holds.take(db, Map.put(place, :run, r), [])
      iex> for r <- ~w(r2 r3), do: Holds.over(db, r)
      iex> Holds.settle(db, MapSet.new(), 0, 1)
      iex> Holds.sweep(db, place, 1)
      iex> for r <- ~w(r1 r2 r3), hold = Holds.get(db, r, "h"), do: {r, hold.state}
      [{"r1", "held"}, {"r3", "done"}]
      iex> Holds.check(db, "r2", "h", "+copy-2")
      {:refused, :no_hold}
  """
  @spec sweep(Store.db(), map, pos_integer) :: :ok
  def sweep(db, %{host: host, project: project}, keep) do
    Store.query(
      db,
      """
      DELETE FROM holds WHERE rowid IN (SELECT rowid FROM holds
        WHERE host = ?1 AND project = ?2 AND state NOT IN ('held', 'lost')
        ORDER BY rowid DESC LIMIT -1 OFFSET ?3)
      """,
      [host, project, keep]
    )

    :ok
  end

  @doc "The row of `run` on `host`, or nil."
  @spec get(Store.db(), String.t(), String.t()) :: map | nil
  def get(db, run, host),
    do: List.first(Store.select(db, "holds", @columns, "run = ?1 AND host = ?2", [run, host]))

  @doc "The holds whose copy is not free, on every host."
  @spec live(Store.db()) :: [map]
  def live(db),
    do: Store.select(db, "holds", @columns, "state IN ('held', 'lost') ORDER BY rowid", [])

  # Not `Store.upsert/3`: its `OR REPLACE` would remove another run's row that is in the way of
  # `holds_live`, where the store must refuse the write.
  defp put(db, hold) do
    tail =
      "ON CONFLICT (run, host) DO UPDATE SET " <>
        "state = excluded.state, over = excluded.over, until = excluded.until"

    Store.insert(db, "holds", Enum.map(@columns, &{&1, Map.fetch!(hold, &1)}), tail)
    :ok
  end
end
