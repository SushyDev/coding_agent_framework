defmodule CodingAgentFramework.Scheduler.Mark do
  @moduledoc """
  What the `Scheduler`'s last pass of its queue decided by, so a check may skip a pass that would
  decide the same (F-941, `PassSkip.tla`). Pure: it reads nothing and keeps nothing.

  A pass decides by one value: the facts it read and the process's own. `keep/4` keeps that very
  value, never one read later, with:

    * `edge`: the first time (ms) at which an answer changes though no fact does, or nil;
    * `heal_at`: the monotonic ms from which the next check passes whatever it read, or nil;
    * `said`: each waiting request's id to why it waits, which a full pass is compared with.

      iex> alias CodingAgentFramework.Scheduler.Mark
      iex> mark = Mark.keep(%{leases: []}, %{"r1" => :full}, 50, 900)
      iex> Mark.verdict(mark, %{leases: []}, 49, 899)
      :skip
      iex> # Another fact, the edge, the heal's time, and no mark at all.
      iex> [Mark.verdict(mark, %{leases: [1]}, 49, 899), Mark.verdict(mark, %{leases: []}, 50, 899),
      ...>  Mark.verdict(mark, %{leases: []}, 49, 900), Mark.verdict(nil, %{leases: []}, 49, 899)]
      [:pass, :pass, :heal, :pass]
  """

  @type t :: %{facts: map, said: map, edge: integer | nil, heal_at: integer | nil}

  @doc "The mark of a pass that decided by `facts` (see the module's doc)."
  @spec keep(map, map, integer | nil, integer | nil) :: t
  def keep(facts, said, edge, heal_at),
    do: %{facts: facts, said: said, edge: edge, heal_at: heal_at}

  @doc """
  What a check that read `facts` at `now` (wall-clock ms) and `mono` (monotonic ms) does:
  `:skip` its pass, `:pass`, or `:heal`, a full pass though nothing it knows of has changed.
  """
  @spec verdict(t | nil, map, integer, integer) :: :skip | :pass | :heal
  def verdict(%{facts: facts, edge: edge, heal_at: heal_at}, facts, now, mono)
      when edge == nil or now < edge,
      do: if(heal_at != nil and mono >= heal_at, do: :heal, else: :skip)

  def verdict(_mark, _facts, _now, _mono), do: :pass

  @doc """
  The first of `times` after `now`, or nil: an edge already passed was read by this pass.

      iex> CodingAgentFramework.Scheduler.Mark.edge([5, nil, 30, 10, 20], 10)
      20
  """
  @spec edge([integer | nil], integer) :: integer | nil
  def edge(times, now),
    do: times |> Enum.filter(&(&1 != nil and &1 > now)) |> Enum.min(fn -> nil end)

  @doc """
  What a full pass changed though its check read nothing new, as text for one log line: `before`
  and `later` are each request's id to why it waits, and `lapsed` the ids whose caller died or
  whose wait passed, which is no fact a check missed. `[]` when nothing was missed.

      iex> alias CodingAgentFramework.Scheduler.Mark
      iex> Mark.missed(%{"r1" => :full, "r2" => :full, "r3" => :full}, %{"r2" => :busy}, ["r3"])
      ["r1 left the queue", "r2 waited for :full and now for :busy"]
      iex> Mark.missed(%{"r1" => :full}, %{"r1" => :full}, [])
      []
  """
  @spec missed(map, map, [String.t()]) :: [String.t()]
  def missed(before, later, lapsed) do
    for {id, why} <- Enum.sort(before),
        id not in lapsed,
        later[id] != why or not is_map_key(later, id) do
      if is_map_key(later, id),
        do: "#{id} waited for #{inspect(why)} and now for #{inspect(later[id])}",
        else: "#{id} left the queue"
    end
  end
end
