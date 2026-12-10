defmodule CodingAgentFramework.Scheduler.Queue do
  @moduledoc """
  The order in which waiting requests are granted (`model/tla/Schedule.tla`'s `Insert`): a
  pure module over the `Scheduler`'s queue, which is in memory.

  - **Classes**, four and fixed, in this order: `:main` (a person's main session), `:landing`
    (a landing's gates), `:delegate`, `:heavy`. A class is served only when no waiting request
    of a higher class can be granted.
  - **The hold.** A grant takes no unit a waiting request of a higher class needs: the units
    those requests need are reserved beside the held ones, so a waiting landing holds the next
    free unit of each resource it needs.
  - **Inside a class**, a request that has waited `age` ms or more goes first, oldest first
    (aging reorders only inside its class, so it never passes the next class); otherwise the
    modules take turns, from the one after the module served last, and one module's requests go
    in the order they first asked (`asked_at`, then the order they came; F-412).
  - **A kept slot** (F-438). A request is checked by its `check` units when it has them, else
    its `units`: a long run's add the long runs' share of a kept resource
    (`Scheduler.Short`), so a short run may take a slot a long run may not.

      iex> alias CodingAgentFramework.Scheduler.Queue
      iex> landing = %{seq: 1, asked_at: 0, req: %{class: :landing, module: "m", units: %{"slot" => 1, "lock" => 1}}}
      iex> heavy = %{seq: 2, asked_at: 0, req: %{class: :heavy, module: "n", units: %{"slot" => 1}}}
      iex> cap = %{"slot" => 2, "lock" => 1}
      iex> # The lock is held: the landing waits, and holds the free slot from the heavy run.
      iex> Queue.next([landing, heavy], %{}, %{"slot" => 1, "lock" => 1}, cap, fn _ -> true end, 0, nil)
      :none
      iex> {:grant, ^heavy, _} = Queue.next([heavy], %{}, %{"slot" => 1, "lock" => 1}, cap, fn _ -> true end, 0, nil)
  """

  @classes [:main, :landing, :delegate, :heavy]

  @type entry :: %{seq: integer, asked_at: integer, req: map}

  @doc "The classes, highest first."
  @spec classes() :: [atom]
  def classes, do: @classes

  @doc """
  The next request to grant, `{:grant, entry, reserved}` with the units its higher classes
  hold, or `:none`. `held` is what the unreleased leases hold, `capacity` each resource's,
  `admitted?` the gates' word on an entry, `rot` the module each class served last, and `age`
  the wait (ms) after which a request goes first in its class, or nil for none.
  """
  @spec next([entry], map, map, map, (entry -> boolean), integer, integer | nil) ::
          {:grant, entry, map} | :none
  def next(entries, rot, held, capacity, admitted?, now, age) do
    Enum.reduce_while(@classes, :none, fn class, :none ->
      reserved = reserved(entries, class, held, capacity)

      fit =
        for %{req: %{class: ^class}} = e <- entries,
            fits?(checked(e.req), held, reserved, capacity),
            admitted?.(e),
            do: e

      case pick(fit, rot[class], now, age) do
        nil -> {:cont, :none}
        e -> {:halt, {:grant, e, reserved}}
      end
    end)
  end

  @doc """
  The units the waiting requests of a class higher than `class` need, beside `held` within
  `capacity`. A long request (F-438) holds no unit of a kept resource `r` while the long runs'
  share, `{:long, r}`, has no room for it: it cannot take one then, and holding it would keep
  the kept unit from the short runs (`ShortSlot.tla`'s `HoldLong`).

      iex> alias CodingAgentFramework.Scheduler.Queue
      iex> e = %{req: %{class: :landing, units: %{"slot" => 1}}}
      iex> Queue.reserved([e, e], :heavy)
      %{"slot" => 2}
      iex> long = %{req: %{class: :delegate, units: %{"slot" => 1},
      ...>   check: %{"slot" => 1, {:long, "slot"} => 1}}}
      iex> Queue.reserved([long], :heavy, %{{:long, "slot"} => 2}, %{{:long, "slot"} => 2})
      %{}
  """
  @spec reserved([entry], atom, map, map) :: map
  def reserved(entries, class, held \\ %{}, capacity \\ %{}) do
    for %{req: req} <- entries, rank(req.class) < rank(class), reduce: %{} do
      acc ->
        req
        |> checked()
        |> holding(held, acc, capacity)
        |> Enum.reduce(acc, fn {r, n}, acc -> Map.update(acc, r, n, &(&1 + n)) end)
    end
  end

  # A long request's units less each kept resource whose long share has no room for it.
  defp holding(units, held, acc, capacity) do
    full =
      for {{:long, r}, n} <- units,
          Map.get(held, {:long, r}, 0) + Map.get(acc, {:long, r}, 0) + n >
            Map.get(capacity, {:long, r}, 0),
          do: r

    Map.drop(units, full ++ Enum.map(full, &{:long, &1}))
  end

  @doc "Whether `units` fit beside `held` and `reserved` within `capacity`."
  @spec fits?(map, map, map, map) :: boolean
  def fits?(units, held, reserved, capacity) do
    Enum.all?(units, fn {r, n} ->
      Map.get(held, r, 0) + Map.get(reserved, r, 0) + n <= Map.get(capacity, r, 0)
    end)
  end

  @doc "A class's rank, 1 the highest."
  @spec rank(atom) :: pos_integer
  def rank(class), do: Enum.find_index(@classes, &(&1 == class)) + 1

  @doc """
  An entry's place among its class's waiting requests, 1 the first, as `next/7` would order
  them were they all to fit now.
  """
  @spec position([entry], entry, map, integer, integer | nil) :: pos_integer
  def position(entries, entry, rot, now, age) do
    same = Enum.filter(entries, &(&1.req.class == entry.req.class))

    Stream.unfold({same, rot[entry.req.class]}, fn
      {[], _} ->
        nil

      {left, last} ->
        e = pick(left, last, now, age)
        {e, {List.delete(left, e), e.req.module}}
    end)
    |> Enum.find_index(&(&1.seq == entry.seq))
    |> Kernel.+(1)
  end

  # The units a request is checked by: a long run's name the long runs' share of a kept
  # resource too (F-438, `Scheduler.Short.check/2`).
  defp checked(req), do: Map.get(req, :check, req.units)

  defp pick([], _last, _now, _age), do: nil

  defp pick(fit, last, now, age) do
    aged = if age, do: Enum.filter(fit, &(now - &1.asked_at >= age)), else: []

    case aged do
      [] ->
        modules = fit |> Enum.map(& &1.req.module) |> Enum.uniq() |> Enum.sort()
        module = Enum.find(modules, hd(modules), &(last == nil or &1 > last))
        # A module's requests in the order they first asked (F-412): one asked again after a
        # stop keeps its place by its first ask's time.
        fit |> Enum.filter(&(&1.req.module == module)) |> Enum.min_by(&{&1.asked_at, &1.seq})

      aged ->
        Enum.min_by(aged, &{&1.asked_at, &1.seq})
    end
  end
end
