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
  - **Lander rows** (F-668). An entry with `lander` goes before the rest of its class, in the
    order of `front` (back at place 1), `asked_at` (its first ask, or its parent's) and `ins`
    (its row's insert order), with no rotation and no aging.
  - **A heavy run's turn** (F-648, bounded by F-668's streak; `Schedule.tla`'s `TurnBars`).
    `turn`, the seq of the oldest heavy run waiting when its turn is owed (the `Scheduler`
    says when: once a heavy run waiting here was passed by `landing_run` landing grants, as
    the lease rows say, F-675), ranks it just
    after a person's main session, before every landing and delegate. While a turn is owed no
    landing is granted, and a landing so held back holds no unit from anyone.
  - **A kept slot** (F-438). A request is checked by its `check` units when it has them, else
    its `units`: a long run's add the long runs' share of a kept resource
    (`Scheduler.Short`), so a short run may take a slot a long run may not.
  - **A slot kept for landings** (F-672). Every request but a landing adds the other classes'
    share, `{:not_landing, r}` (`Scheduler.Reserve`). A landing that fits in the kept units
    (`Scheduler.Reserve.kept?/3`) is not held back by a turn, and holds its units as before.

      iex> alias CodingAgentFramework.Scheduler.Queue
      iex> landing = %{seq: 1, asked_at: 0, req: %{class: :landing, module: "m", units: %{"slot" => 1, "lock" => 1}}}
      iex> heavy = %{seq: 2, asked_at: 0, req: %{class: :heavy, module: "n", units: %{"slot" => 1}}}
      iex> cap = %{"slot" => 2, "lock" => 1}
      iex> # The lock is held: the landing waits, and holds the free slot from the heavy run.
      iex> Queue.next([landing, heavy], %{}, %{"slot" => 1, "lock" => 1}, cap, fn _ -> nil end, 0, nil)
      :none
      iex> {:grant, ^heavy, _} = Queue.next([heavy], %{}, %{"slot" => 1, "lock" => 1}, cap, fn _ -> nil end, 0, nil)
  """

  alias CodingAgentFramework.Scheduler.Reserve

  @classes [:main, :landing, :delegate, :heavy]
  # The shares of a kept resource a request may be checked by besides the resource itself
  # (F-438, F-672, F-680, F-1101).
  @shares [:long, :not_landing, :long_not_landing, :lent]

  @type entry :: %{seq: integer, asked_at: integer, req: map}

  @doc "The classes, highest first."
  @spec classes() :: [atom]
  def classes, do: @classes

  @doc """
  The next request to grant, `{:grant, entry, reserved}` with the units its higher classes
  hold, or `:none`. `held` is what the unreleased leases hold, `capacity` each resource's,
  `why` the gates' reason that holds an entry, nil when none does (F-729), `rot` the module each
  class served last, `age` the wait (ms) after which a request goes first in its class, or nil
  for none, and `turn` the seq of the heavy run whose turn is owed, or nil (F-648).

      iex> alias CodingAgentFramework.Scheduler.Queue
      iex> landing = %{seq: 1, asked_at: 5, req: %{class: :landing, module: "m", units: %{"slot" => 1}}}
      iex> heavy = %{seq: 2, asked_at: 0, req: %{class: :heavy, module: "n", units: %{"slot" => 1}}}
      iex> yes = fn _ -> nil end
      iex> {:grant, ^landing, _} = Queue.next([landing, heavy], %{}, %{}, %{"slot" => 1}, yes, 9, nil)
      iex> {:grant, ^heavy, %{}} = Queue.next([landing, heavy], %{}, %{}, %{"slot" => 1}, yes, 9, nil, 2)
  """
  @spec next([entry], map, map, map, (entry -> term), integer, integer | nil, integer | nil) ::
          {:grant, entry, map} | :none
  def next(entries, rot, held, capacity, why, now, age, turn \\ nil) do
    Enum.reduce_while(tiers(turn), :none, fn tier, :none ->
      reserved = reserved(entries, tier, held, capacity, turn)

      fit =
        for e <- entries,
            in_tier?(e, tier, turn, {held, capacity}),
            blocked(e, held, reserved, capacity, why) == nil,
            do: e

      case pick(fit, rot[tier], now, age) do
        nil -> {:cont, :none}
        e -> {:halt, {:grant, e, reserved}}
      end
    end)
  end

  @doc """
  Why `next/8` does not grant entry `e` now, or nil when nothing holds it (F-729): the filter
  `next/8` grants by, so a view's reason is the grant's. Given the same `entries`, `held`,
  `capacity`, `why` and `turn` as `next/8`, in this order:

    * `{:turn, id}`: a landing held back while heavy run `id` has its turn (F-648);
    * `{:full, keys}`: its units do not fit beside `held` and what the waiting requests of
      higher classes hold; `keys` are the resources short, a share as `{:long, r}` or
      `{:not_landing, r}`, `{:long_not_landing, r}` or `{:lent, r}` (F-438, F-672, F-680, F-1101);
    * what `why` answers for it: a gate's reason.

  nil means the next pass may grant it: only a request of its tier picked first holds it.

      iex> alias CodingAgentFramework.Scheduler.Queue
      iex> e = %{seq: 1, asked_at: 0, req: %{class: :heavy, module: "m", units: %{"slot" => 1}}}
      iex> Queue.why_not(e, [e], %{"slot" => 2}, %{"slot" => 2}, fn _ -> nil end)
      {:full, ["slot"]}
      iex> Queue.why_not(e, [e], %{}, %{"slot" => 2}, fn _ -> {:memory, %{share: 0.1}} end)
      {:memory, %{share: 0.1}}
      iex> Queue.why_not(e, [e], %{}, %{"slot" => 2}, fn _ -> nil end)
      nil
  """
  @spec why_not(entry, [entry], map, map, (entry -> term), integer | nil) :: term
  def why_not(e, entries, held, capacity, why, turn \\ nil) do
    case Enum.find(tiers(turn), &in_tier?(e, &1, turn, {held, capacity})) do
      nil -> {:turn, Enum.find_value(entries, &(&1.seq == turn and &1.req.id))}
      tier -> blocked(e, held, reserved(entries, tier, held, capacity, turn), capacity, why)
    end
  end

  # The units first, then the gates, so a gate is read only for a request that fits.
  defp blocked(e, held, reserved, capacity, why) do
    short =
      for {r, n} <- Enum.sort(checked(e.req)),
          Map.get(held, r, 0) + Map.get(reserved, r, 0) + n > Map.get(capacity, r, 0),
          do: r

    if short == [], do: why.(e), else: {:full, short}
  end

  @doc """
  The units the waiting requests of a class higher than `class` need, beside `held` within
  `capacity`. With `turn` (F-648), the heavy run whose turn it is holds its units from the
  delegates and the other heavy runs, and a landing, held back, holds none. A landing that fits in
  the kept units (F-672) is not held back: it holds its units from the turn and the lower classes,
  and the turn holds none from it. While a kept unit is lent (F-1101) the two may want one free
  unit, and it is the landing's.

  A long request (F-438) holds no unit of a kept resource `r` while the long runs'
  share, `{:long, r}`, has no room for it: it cannot take one then, and holding it would keep
  the kept unit from the short runs (`ShortSlot.tla`'s `HoldLong`). The same goes for a
  request of any class but landing and the other classes' share, `{:not_landing, r}`: so the
  heavy run with the turn never holds a kept unit from a landing. With both reserves on one
  resource (F-680), a request holds none while any of its shares is full (`HigherNeed`).

      iex> alias CodingAgentFramework.Scheduler.Queue
      iex> e = %{req: %{class: :landing, units: %{"slot" => 1}}}
      iex> Queue.reserved([e, e], :heavy)
      %{"slot" => 2}
      iex> long = %{req: %{class: :delegate, units: %{"slot" => 1},
      ...>   check: %{"slot" => 1, {:long, "slot"} => 1}}}
      iex> Queue.reserved([long], :heavy, %{{:long, "slot"} => 2}, %{{:long, "slot"} => 2})
      %{}
  """
  @spec reserved([entry], atom | :turn, map, map, integer | nil) :: map
  def reserved(entries, class, held \\ %{}, capacity \\ %{}, turn \\ nil) do
    for %{req: req} = e <- entries, before?(e, class, turn, {held, capacity}), reduce: %{} do
      acc ->
        req
        |> checked()
        |> holding(held, acc, capacity)
        |> Enum.reduce(acc, fn {r, n}, acc -> Map.update(acc, r, n, &(&1 + n)) end)
    end
  end

  # A request's units less each kept resource whose share for it (the long runs', or every
  # class's but landing) has no room for it.
  defp holding(units, held, acc, capacity) do
    full =
      for {{share, r} = key, n} <- units,
          share in @shares,
          Map.get(held, key, 0) + Map.get(acc, key, 0) + n > Map.get(capacity, key, 0),
          do: r

    Map.drop(units, Enum.flat_map(full, fn r -> [r | for(s <- @shares, do: {s, r})] end))
  end

  @doc "Whether `units` fit beside `held` and `reserved` within `capacity`."
  @spec fits?(map, map, map, map) :: boolean
  def fits?(units, held, reserved, capacity) do
    Enum.all?(units, fn {r, n} ->
      Map.get(held, r, 0) + Map.get(reserved, r, 0) + n <= Map.get(capacity, r, 0)
    end)
  end

  # The tiers served in order: with a turn owed, the turn's one heavy run after `:main`.
  defp tiers(nil), do: @classes
  defp tiers(_turn), do: [:main, :turn | tl(@classes)]

  # Whether `e` is served in `tier`: the turn's heavy run in its own tier alone, and while a
  # turn is owed only a landing that fits in the kept units (F-672, `Schedule.tla`'s
  # `TurnBars`).
  defp in_tier?(e, :turn, turn, _read), do: e.seq == turn

  defp in_tier?(%{req: %{class: :landing} = req}, :landing, turn, {held, capacity})
       when turn != nil,
       do: Reserve.kept?(req, held, capacity)

  defp in_tier?(e, tier, turn, _read), do: e.req.class == tier and e.seq != turn

  # Whether `e` waits ahead of `tier` and so holds its units from it. While a turn is owed, a
  # landing held back holds none; one that fits in the kept units holds them as before.
  defp before?(e, tier, nil, _read), do: rank(e.req.class) < rank(tier)

  defp before?(%{req: %{class: :landing} = req}, tier, _turn, {held, capacity}),
    do: tier in [:turn, :delegate, :heavy] and Reserve.kept?(req, held, capacity)

  # The landings served in a turn are those in the kept units: the turn takes none from them.
  defp before?(%{seq: turn}, tier, turn, _read), do: tier not in [:main, :turn, :landing]
  defp before?(e, :turn, _turn, _read), do: e.req.class == :main
  defp before?(e, tier, _turn, _read), do: rank(e.req.class) < rank(tier)

  @doc "A class's rank, 1 the highest."
  @spec rank(atom) :: pos_integer
  def rank(class), do: Enum.find_index(@classes, &(&1 == class)) + 1

  @doc """
  An entry's place among its class's waiting requests, 1 the first, as `next/7` would order
  them were they all to fit now.
  """
  @spec position([entry], entry, map, integer, integer | nil) :: pos_integer
  def position(entries, entry, rot, now, age) do
    entries
    |> in_order(entry.req.class, rot, now, age)
    |> Enum.find_index(&(&1.seq == entry.seq))
    |> Kernel.+(1)
  end

  @doc """
  The `entries` served before `entry` were they all to fit now, in that order: those of the
  higher classes, then those before it in its own (F-904).

      iex> alias CodingAgentFramework.Scheduler.Queue
      iex> [a, b, c] = for {seq, class} <- [{1, :heavy}, {2, :heavy}, {3, :landing}],
      ...>   do: %{seq: seq, asked_at: 0, req: %{class: class, module: "m", units: %{}}}
      iex> Queue.ahead([a, b, c], b, %{}, 0, nil) |> Enum.map(& &1.seq)
      [3, 1]
  """
  @spec ahead([entry], entry, map, integer, integer | nil) :: [entry]
  def ahead(entries, entry, rot, now, age) do
    @classes
    |> Enum.flat_map(&in_order(entries, &1, rot, now, age))
    |> Enum.take_while(&(&1.seq != entry.seq))
  end

  defp in_order(entries, class, rot, now, age) do
    same = Enum.filter(entries, &(&1.req.class == class))

    Stream.unfold({same, rot[class]}, fn
      {[], _} ->
        nil

      {left, last} ->
        e = pick(left, last, now, age)
        {e, {List.delete(left, e), e.req.module}}
    end)
  end

  # The units a request is checked by: a long run's name the long runs' share of a kept
  # resource too (F-438, `Scheduler.Short.check/2`).
  defp checked(req), do: Map.get(req, :check, req.units)

  defp pick([], _last, _now, _age), do: nil

  # Lander rows go first in their class, outside the rotation and the aging: place 1 first,
  # then the first ask, then the insert order (F-668's new-6, `Lander.tla`'s FirstAskedFirst).
  defp pick(fit, last, now, age) do
    case Enum.filter(fit, &is_map_key(&1, :lander)) do
      [] -> rotate(fit, last, now, age)
      landers -> Enum.min_by(landers, &{not &1.front, &1.asked_at, &1.ins})
    end
  end

  defp rotate(fit, last, now, age) do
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
