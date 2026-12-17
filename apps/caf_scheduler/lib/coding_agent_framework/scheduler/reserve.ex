defmodule CodingAgentFramework.Scheduler.Reserve do
  @moduledoc """
  Slots kept for landings (F-672, `model/tla/Schedule.tla`'s `KeepsReserve` and `InReserve`): a
  pure module over the `Scheduler`'s `landing_reserve:` option, `%{resource: "slot", reserve:
  1}`.

  `reserve` units of `resource` (this host's) are kept for the landing class. A request of any
  other class takes a unit only while that class's leases, with it, hold no more than the
  capacity less `reserve`. A pool grant on the workstation is checked the same way. The
  `Scheduler` checks it as `Scheduler.Short` checks the long runs' share: one more resource,
  `{:not_landing, resource}` with that capacity, which every non-landing request's units name
  beside the resource itself (`check/3`), so the grant's one transaction checks both.

  A landing that fits in the kept units (`kept?/3`) takes no unit another class could take. So a
  heavy run's turn holds it back from none, and its grant leaves the streak as it is.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> keep = %{resource: "slot", reserve: 1}
      iex> {:ok, ^keep} = Reserve.new(keep, %{"slot" => 2}, nil)
      iex> cap = Reserve.capacity(%{"slot" => 2}, keep)
      %{"slot" => 2, {:not_landing, "slot"} => 1}
      iex> Reserve.check(%{"slot" => 1}, :heavy, keep)
      %{"slot" => 1, {:not_landing, "slot"} => 1}
      iex> Reserve.kept?(%{class: :landing, units: %{"slot" => 1}}, %{"slot" => 1, {:not_landing, "slot"} => 1}, cap)
      true
  """

  @type t :: %{resource: String.t(), reserve: pos_integer}

  @doc """
  The option checked against the capacities and the `short:` option: `{:ok, nil}` without one,
  `{:ok, reserve}`, or `:bad` when it is out of shape, names a resource not declared, keeps
  every unit of it, or names the resource `short:` keeps units of. The two reserves on one
  resource need a third check that is not modeled yet (F-672's new-2), so they are refused.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> Reserve.new(%{resource: "slot", reserve: 2}, %{"slot" => 2}, nil)
      :bad
      iex> Reserve.new(%{resource: "slot", reserve: 1}, %{"slot" => 3},
      ...>   %{resource: "slot", reserve: 1, under: 60_000})
      :bad
  """
  @spec new(term, map, map | nil) :: {:ok, t | nil} | :bad
  def new(nil, _capacity, _short), do: {:ok, nil}

  def new(%{resource: r, reserve: n} = keep, capacity, short)
      when map_size(keep) == 2 and is_binary(r) and is_integer(n) and n > 0 do
    if is_integer(capacity[r]) and n < capacity[r] and not same?(keep, short),
      do: {:ok, keep},
      else: :bad
  end

  def new(_keep, _capacity, _short), do: :bad

  @doc """
  Whether `keep` is the option's shape beside the `short:` option `short` (any value), before
  the capacities are known (the config's check).

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> Reserve.shape?(%{resource: "slot", reserve: 1}, nil)
      true
      iex> Reserve.shape?(%{resource: "slot", reserve: 1}, %{resource: "slot", reserve: 1, under: 9})
      false
  """
  @spec shape?(term, term) :: boolean
  def shape?(nil, _short), do: true

  def shape?(%{resource: r, reserve: n} = keep, short) when is_integer(n),
    do: new(keep, %{r => n + 1}, if(is_map(short), do: short)) != :bad

  def shape?(_keep, _short), do: false

  defp same?(%{resource: r}, %{resource: r}), do: true
  defp same?(_keep, _short), do: false

  @doc "The capacities with the other classes' share of the kept resource, `{:not_landing, resource}`."
  @spec capacity(map, t | nil) :: map
  def capacity(capacity, nil), do: capacity

  def capacity(capacity, %{resource: r, reserve: n}),
    do: Map.put(capacity, {:not_landing, r}, capacity[r] - n)

  @doc """
  The units a request of `class` is checked by, from `check` (its units, or `Short.check/2`'s):
  for any class but `:landing` that takes the kept resource, the same units of `{:not_landing,
  resource}` beside them.

      iex> keep = %{resource: "slot", reserve: 1}
      iex> CodingAgentFramework.Scheduler.Reserve.check(%{"slot" => 1, "lock" => 1}, :landing, keep)
      %{"slot" => 1, "lock" => 1}
  """
  @spec check(map, atom, t | nil) :: map
  def check(check, class, %{resource: r}) when class != :landing and is_map_key(check, r),
    do: Map.put(check, {:not_landing, r}, check[r])

  def check(check, _class, _keep), do: check

  @doc """
  Whether landing `req` fits in the kept units (`Schedule.tla`'s `InReserve`): it takes a kept
  resource, and for each one the landings' leases, with it, hold no more than the reserve. Read
  from `held` and `capacity` alone: the landings hold what every lease holds less what the
  other classes hold, and the reserve is the capacity less the other classes' share. Any other
  request is not.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> cap = %{"slot" => 3, {:not_landing, "slot"} => 2}
      iex> landing = %{class: :landing, units: %{"slot" => 1}}
      iex> # A landing holds the one kept unit: a second one does not fit in it.
      iex> Reserve.kept?(landing, %{"slot" => 1}, cap)
      false
      iex> Reserve.kept?(landing, %{"slot" => 2, {:not_landing, "slot"} => 2}, cap)
      true
  """
  @spec kept?(map, map, map) :: boolean
  def kept?(%{class: :landing, units: units}, held, capacity) do
    kept = for {{:not_landing, r}, share} <- capacity, is_map_key(units, r), do: {r, share}

    kept != [] and
      Enum.all?(kept, fn {r, share} ->
        landings = Map.get(held, r, 0) - Map.get(held, {:not_landing, r}, 0)
        landings + units[r] <= capacity[r] - share
      end)
  end

  def kept?(_req, _held, _capacity), do: false
end
