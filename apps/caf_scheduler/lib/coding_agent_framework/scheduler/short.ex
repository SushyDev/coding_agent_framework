defmodule CodingAgentFramework.Scheduler.Short do
  @moduledoc """
  One heavy slot a long run cannot take (F-438, `model/tla/ShortSlot.tla`): a pure module over
  the `Scheduler`'s `short:` option, `%{resource: "slot", reserve: 1, under: 1_800_000}`.

  `reserve` units of `resource` (this host's) are kept for short runs: a run whose estimate is
  under `under` ms takes any free unit; a long run takes one only while the long runs' leases
  hold fewer than the capacity less `reserve`. The `Scheduler` checks that as one more resource,
  `{:long, resource}` with that capacity, which every long request's units name beside the
  resource itself (`check/2`), so the grant's one transaction checks both.

  **The estimate** is read when the request is received, and again before each grant while it
  waits taken as short: its `key:`'s times on this host, the median of the last 20, never
  under the newest; its own declared `bound:` (ms) when larger, or when the key has no times;
  else none, which is long. So a bound never hides the key's overrun. A time is a lease
  released by its holder's end (`released_by` `monitor`: not the reclaimer's, which reads an
  end late, nor `host_lost`), or, for a lease still held that has passed its estimate, its
  time so far: an overrun counts at once, so the next ask of its key is long while it runs
  (`ShortSlot.tla`'s `LearnsOverrun`). A run is never ended for its overrun. `landing_reserve:`'s
  `lend:` (F-1101, `Scheduler.Reserve`) reads the same estimate against its own bound.

      iex> alias CodingAgentFramework.Scheduler.Short
      iex> rows = [%{decided_at: 0, released_at: 600_000, estimate: nil},
      ...>         %{decided_at: 0, released_at: 900_000, estimate: nil}]
      iex> Short.estimate(nil, rows, 0)
      750_000
      iex> Short.estimate(nil, [], 0)
      nil
      iex> # A bound under the key's times does not lower them.
      iex> Short.estimate(120_000, rows, 0)
      750_000
      iex> Short.estimate(120_000, [], 0)
      120_000
  """

  @keep 20

  @type t :: %{resource: String.t(), reserve: pos_integer, under: pos_integer}

  @doc """
  The option checked against the capacities: `{:ok, nil}` without one, `{:ok, short}`, or
  `:bad` when it is out of shape, names a resource not declared, or keeps every unit of it.

      iex> CodingAgentFramework.Scheduler.Short.new(%{resource: "slot", reserve: 1, under: 60_000},
      ...>   %{"slot" => 3})
      {:ok, %{resource: "slot", reserve: 1, under: 60_000}}
      iex> CodingAgentFramework.Scheduler.Short.new(%{resource: "slot", reserve: 3, under: 60_000},
      ...>   %{"slot" => 3})
      :bad
  """
  @spec new(term, map) :: {:ok, t | nil} | :bad
  def new(nil, _capacity), do: {:ok, nil}

  def new(%{resource: r, reserve: n, under: under} = short, capacity)
      when map_size(short) == 3 and is_binary(r) and is_integer(n) and n > 0 and
             is_integer(under) and under > 0 do
    if is_integer(capacity[r]) and n < capacity[r], do: {:ok, short}, else: :bad
  end

  def new(_short, _capacity), do: :bad

  @doc "Whether `short` is the option's shape, before the capacities are known (the config's check)."
  @spec shape?(term) :: boolean
  def shape?(nil), do: true

  def shape?(%{resource: r, reserve: n} = short) when is_integer(n),
    do: new(short, %{r => n + 1}) != :bad

  def shape?(_short), do: false

  @doc "The capacities with the long runs' share of the kept resource, `{:long, resource}`."
  @spec capacity(map, t | nil) :: map
  def capacity(capacity, nil), do: capacity

  def capacity(capacity, %{resource: r, reserve: n}),
    do: Map.put(capacity, {:long, r}, capacity[r] - n)

  @doc """
  The units a request is checked by: its own, and for a long one that takes the kept resource
  the same units of `{:long, resource}`.

      iex> short = %{resource: "slot", reserve: 1, under: 60_000}
      iex> CodingAgentFramework.Scheduler.Short.check(%{units: %{"slot" => 1}, short: false}, short)
      %{"slot" => 1, {:long, "slot"} => 1}
  """
  @spec check(map, t | nil) :: map
  def check(%{units: units, short: false}, %{resource: r}) when is_map_key(units, r),
    do: Map.put(units, {:long, r}, units[r])

  def check(%{units: units}, _short), do: units

  @doc "Whether an estimate is short: known and under the bound, this option's or `lend:`'s."
  @spec short?(%{:under => pos_integer, optional(atom) => term}, integer | nil) :: boolean
  def short?(%{under: under}, estimate), do: is_integer(estimate) and estimate < under

  @doc """
  The estimate, ms or nil (see the module's doc): from `rows`, the key's leases newest first,
  each `%{decided_at, released_at, estimate}`, or `bound` when given and larger or the rows
  give none.

      iex> # The newest took 40 minutes: the median of 10 is not enough.
      iex> rows = [%{decided_at: 0, released_at: 2_400_000, estimate: 600_000},
      ...>         %{decided_at: 0, released_at: 600_000, estimate: nil},
      ...>         %{decided_at: 0, released_at: 600_000, estimate: nil}]
      iex> CodingAgentFramework.Scheduler.Short.estimate(nil, rows, 0)
      2_400_000
      iex> # One still held, past its estimate of 10 minutes for 50: it counts by its time so far.
      iex> held = %{decided_at: 0, released_at: nil, estimate: 600_000}
      iex> CodingAgentFramework.Scheduler.Short.estimate(nil, [held | tl(rows)], 3_000_000)
      3_000_000
  """
  @spec estimate(pos_integer | nil, [map], integer) :: non_neg_integer | nil
  def estimate(bound, rows, now) do
    history =
      case rows |> Enum.map(&time(&1, now)) |> Enum.reject(&is_nil/1) |> Enum.take(@keep) do
        [] -> nil
        [newest | _] = times -> max(median(times), newest)
      end

    # A declared bound never lowers the key's times: an overrun would hide behind it.
    cond do
      is_integer(bound) and is_integer(history) -> max(bound, history)
      is_integer(bound) -> bound
      true -> history
    end
  end

  @doc "How many of the key's leases, newest first, `estimate/3` reads."
  @spec keep() :: pos_integer
  def keep, do: @keep

  defp time(%{released_at: r, decided_at: d}, _now) when is_integer(r), do: max(r - d, 0)

  # A lease still held counts only once it has passed its estimate: before, its time says
  # nothing about the run's length.
  defp time(%{estimate: e, decided_at: d}, now) when is_integer(e) and now - d > e, do: now - d
  defp time(_row, _now), do: nil

  defp median(times) do
    sorted = Enum.sort(times)
    n = length(sorted)
    mid = div(n, 2)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, mid),
      else: div(Enum.at(sorted, mid - 1) + Enum.at(sorted, mid), 2)
  end
end
