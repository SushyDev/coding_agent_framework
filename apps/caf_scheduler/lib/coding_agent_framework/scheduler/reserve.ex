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

  **The classes it serves** (F-970). `classes: [:landing, :delegate]` in the option lets the kept
  units serve delegates too, for an app whose landing asks for its test parts as delegates. A
  served class is in no share of the others, and its leases count in none. Left out, the option
  serves `[:landing]` alone. The order among the served stays that of the classes: a waiting
  landing goes before a delegate. A heavy run whose share is full holds no unit
  (`Queue.reserved/5`), so its turn keeps no kept unit from a served delegate.

  Beside `short:` on the same resource (F-680, `Schedule.tla`'s shapes `Reserves` and
  `ReservesLand`), the two reserves are separate units. A long run that is no landing is
  checked a third time, by `{:long_not_landing, resource}`: the capacity less both reserves.
  So the short units hold only short runs and the landing units only landings
  (`ReservesApart`).

  A landing that fits in the kept units (`kept?/3`) takes no unit another class could take. So a
  heavy run's turn holds it back from none, and its grant leaves the streak as it is.

  **A kept unit lent** (F-1101, `Schedule.tla`'s `MayLend`). With `lend: %{under: 600_000}` a
  heavy run whose estimate (`Scheduler.Short.estimate/3`) is under `under` ms may take a free
  kept unit, while no request of a served class waits and the run fits no ordinary unit. A loan is
  checked by `loan/2`'s units: the other classes' shares left out, `{:lent, resource}` beside
  the resource, whose capacity is `reserve`. So its lease takes nothing of the other classes'
  room. Left out, nothing is lent.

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

  alias CodingAgentFramework.Scheduler.Queue

  @type t :: %{
          required(:resource) => String.t(),
          required(:reserve) => pos_integer,
          optional(:classes) => [atom],
          optional(:lend) => %{under: pos_integer}
        }

  @doc """
  The classes the kept units serve (F-970): the option's `classes`, or `[:landing]`.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> Reserve.served(%{resource: "slot", reserve: 1, classes: [:landing, :delegate]})
      [:landing, :delegate]
      iex> {Reserve.served(%{resource: "slot", reserve: 1}), Reserve.served(nil)}
      {[:landing], [:landing]}
  """
  @spec served(t | nil) :: [atom]
  def served(%{classes: classes}), do: classes
  def served(_keep), do: [:landing]

  @doc """
  The option checked against the capacities and the `short:` option: `{:ok, nil}` without one,
  `{:ok, reserve}`, or `:bad` when it is out of shape, names a resource not declared, or keeps
  every unit of it. Beside a `short:` option on the same resource, the two reserves together
  must leave a unit for a long run of another class (F-680, `Schedule.tla`'s `RoomLeft`).
  `classes` (F-970) names `:landing`, each class once, only classes of `Queue.classes/0`, and
  not all of them. `lend` (F-1101) is `%{under: ms}`, and `classes` then leaves out `:heavy`,
  whose runs it lends to.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> Reserve.new(%{resource: "slot", reserve: 1, lend: %{under: 0}}, %{"slot" => 2}, nil)
      :bad
      iex> Reserve.new(%{resource: "slot", reserve: 2}, %{"slot" => 2}, nil)
      :bad
      iex> short = %{resource: "slot", reserve: 1, under: 60_000}
      iex> Reserve.new(%{resource: "slot", reserve: 1}, %{"slot" => 3}, short)
      {:ok, %{resource: "slot", reserve: 1}}
      iex> Reserve.new(%{resource: "slot", reserve: 1}, %{"slot" => 2}, short)
      :bad
      iex> Reserve.new(%{resource: "slot", reserve: 1, classes: [:delegate]}, %{"slot" => 2}, nil)
      :bad
  """
  @spec new(term, map, map | nil) :: {:ok, t | nil} | :bad
  def new(nil, _capacity, _short), do: {:ok, nil}

  def new(%{resource: r, reserve: n} = keep, capacity, short)
      when is_binary(r) and is_integer(n) and n > 0 do
    if Map.keys(keep) -- [:resource, :reserve, :classes, :lend] == [] and classes?(served(keep)) and
         lend?(keep) and is_integer(capacity[r]) and n + shorts(keep, short) < capacity[r],
       do: {:ok, keep},
       else: :bad
  end

  def new(_keep, _capacity, _short), do: :bad

  defp classes?(classes) when is_list(classes) do
    :landing in classes and Enum.uniq(classes) == classes and classes -- Queue.classes() == [] and
      Queue.classes() -- classes != []
  end

  defp classes?(_classes), do: false

  defp lend?(%{lend: %{under: under} = lend} = keep),
    do: map_size(lend) == 1 and is_integer(under) and under > 0 and :heavy not in served(keep)

  defp lend?(keep), do: not is_map_key(keep, :lend)

  @doc """
  Whether `keep` leaves its resource a class it does not serve (F-970), among `leases`, each
  `{class, units}` the config has that class ask for. A resource none of them takes, and an
  option with no `classes`, pass.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> keep = %{resource: "slot", reserve: 1, classes: [:landing, :delegate]}
      iex> slot = %{"slot" => 1}
      iex> Reserve.others?(keep, landing: slot, delegate: slot, heavy: slot)
      true
      iex> Reserve.others?(keep, landing: slot, delegate: slot, heavy: %{})
      false
  """
  @spec others?(t | nil, [{atom, map}]) :: boolean
  def others?(%{resource: r, classes: classes}, leases) do
    takers = for {class, %{^r => _}} <- leases, do: class
    takers == [] or Enum.any?(takers, &(&1 not in classes))
  end

  def others?(_keep, _leases), do: true

  @doc """
  Whether `keep` is the option's shape beside the `short:` option `short` (any value), checked
  against `capacity`, the declared resources (the config's check). A resource not in
  `capacity` is taken as large enough: the `Scheduler` checks it at its start.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> short = %{resource: "slot", reserve: 1, under: 9}
      iex> Reserve.shape?(%{resource: "slot", reserve: 1}, short, %{"slot" => 3})
      true
      iex> Reserve.shape?(%{resource: "slot", reserve: 1}, short, %{"slot" => 2})
      false
  """
  @spec shape?(term, term, map) :: boolean
  def shape?(keep, short, capacity \\ %{})
  def shape?(nil, _short, _capacity), do: true

  def shape?(%{resource: r, reserve: n} = keep, short, capacity) when is_integer(n) do
    short = if is_map(short), do: short
    least = n + shorts(keep, short) + 1
    new(keep, %{r => Map.get(capacity, r, least)}, short) != :bad
  end

  def shape?(_keep, _short, _capacity), do: false

  # The units `short:` keeps of the landing reserve's resource: none on another resource.
  defp shorts(%{resource: r}, %{resource: r, reserve: n}) when is_integer(n), do: n
  defp shorts(_keep, _short), do: 0

  @doc """
  The capacities with the other classes' share of the kept resource, `{:not_landing,
  resource}`. With `short` on the same resource (F-680), also the share of the long runs of
  the other classes, `{:long_not_landing, resource}`: the capacity less both reserves. With
  `lend` (F-1101), also the loans' share, `{:lent, resource}`: the reserve.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> short = %{resource: "slot", reserve: 1, under: 60_000}
      iex> Reserve.capacity(%{"slot" => 3}, %{resource: "slot", reserve: 1}, short)
      %{"slot" => 3, {:not_landing, "slot"} => 2, {:long_not_landing, "slot"} => 1}
  """
  @spec capacity(map, t | nil, map | nil) :: map
  def capacity(capacity, keep, short \\ nil)
  def capacity(capacity, nil, _short), do: capacity

  def capacity(capacity, %{resource: r, reserve: n} = keep, short) do
    capacity = Map.put(capacity, {:not_landing, r}, capacity[r] - n)
    capacity = if keep[:lend], do: Map.put(capacity, {:lent, r}, n), else: capacity

    case shorts(keep, short) do
      0 -> capacity
      m -> Map.put(capacity, {:long_not_landing, r}, capacity[r] - n - m)
    end
  end

  @doc """
  The units a request of `class` is checked by, from `check` (its units, or `Short.check/2`'s):
  for any class not served (`served/1`) that takes the kept resource, the same units of `{:not_landing,
  resource}` beside them. When `check` also names the long runs' share `{:long, resource}` (a
  long run, F-680), the same units of `{:long_not_landing, resource}` too. A served class, short
  or long, names neither.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> keep = %{resource: "slot", reserve: 1}
      iex> Reserve.check(%{"slot" => 1, "lock" => 1}, :landing, keep)
      %{"slot" => 1, "lock" => 1}
      iex> Reserve.check(%{"slot" => 1, {:long, "slot"} => 1}, :heavy, keep)
      %{"slot" => 1, {:long, "slot"} => 1, {:not_landing, "slot"} => 1,
        {:long_not_landing, "slot"} => 1}
  """
  @spec check(map, atom, t | nil) :: map
  def check(check, class, %{resource: r} = keep) when is_map_key(check, r) do
    cond do
      class in served(keep) ->
        check

      is_map_key(check, {:long, r}) ->
        Map.merge(check, %{{:not_landing, r} => check[r], {:long_not_landing, r} => check[r]})

      true ->
        Map.put(check, {:not_landing, r}, check[r])
    end
  end

  def check(check, _class, _keep), do: check

  @doc """
  The units a loan to `req` is checked by (F-1101), from its `check`: a heavy run that takes the
  resource `keep` lends, else nil. The long runs' share `{:long, resource}` stays, so a run long
  by `short:` takes no short unit by a loan. Whether `req` may have the loan is not asked here.

      iex> alias CodingAgentFramework.Scheduler.Reserve
      iex> keep = %{resource: "slot", reserve: 1, lend: %{under: 600_000}}
      iex> check = Reserve.check(%{"slot" => 1}, :heavy, keep)
      iex> Reserve.loan(%{class: :heavy, check: check}, keep)
      %{"slot" => 1, {:lent, "slot"} => 1}
      iex> Reserve.loan(%{class: :delegate, check: check}, keep)
      nil
  """
  @spec loan(map, t | nil) :: map | nil
  def loan(%{class: :heavy, check: check}, %{resource: r, lend: _}) when is_map_key(check, r) do
    check
    |> Map.drop([{:not_landing, r}, {:long_not_landing, r}])
    |> Map.put({:lent, r}, check[r])
  end

  def loan(_req, _keep), do: nil

  @doc """
  Whether landing `req` fits in the kept units (`Schedule.tla`'s `InReserve`): it takes a kept
  resource, and for each one the served classes' leases, with it, hold no more than the reserve.
  Read from `held` and `capacity` alone: the served classes hold what every lease holds less
  what the others hold and what is lent (F-1101), and the reserve is the capacity less the others' share. It is asked to
  say whether a turn holds a landing back and whether its grant counts in a streak. Neither
  touches any other class, a served delegate among them (F-970), so any other request is not.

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
        served = Map.get(held, r, 0) - Map.get(held, {:not_landing, r}, 0)
        served = served - Map.get(held, {:lent, r}, 0)
        served + units[r] <= capacity[r] - share
      end)
  end

  def kept?(_req, _held, _capacity), do: false
end
