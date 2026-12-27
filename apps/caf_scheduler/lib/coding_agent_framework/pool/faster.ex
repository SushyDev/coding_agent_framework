defmodule CodingAgentFramework.Pool.Faster do
  @moduledoc """
  Whether a pool run leaves a free host for a faster one that is full now (F-904,
  `model/tla/Pool.tla`'s shape "faster"). A pure module over what the `Scheduler` read.

  **A request** is `%{needs: needs, times: times, hosts: names}`: `times` its key's own time on
  each host it has history on (`Pool.Place.times/1`), and `hosts` the ones it may go to but for
  their room. **A host's leases** are maps with `ends`, when each is expected to end, and
  `next`, when that expectation next changes, both from `expect/3`. `takes?` says whether a host
  with only the leases given has room for some needs: `Pool.Place.takes?/2`, so room is counted
  by the grant's one filter.

  **The wait.** Leases leave a host in the order of their expected ends. The requests ahead take
  the first places, each where it is expected to end first, and hold them for their own times.
  The request waits for the host where it then ends first, while that is sooner than on the free
  host, and until the bound: the difference of the two times, from when it was first held back.
  """

  alias CodingAgentFramework.Pool.Place

  @type request :: %{
          needs: Place.needs(),
          times: %{String.t() => non_neg_integer},
          hosts: [String.t()]
        }
  @type lease :: %{required(:ends) => integer | nil, optional(atom) => term}

  @doc """
  `lease` with its expected end: its `decided_at` plus the median of those `durations`, its
  key's on its host, that are longer than it has run. nil for a lost lease, one with no
  history there, and one that has outlasted it. `next` is when the shortest of them passes.

      iex> alias CodingAgentFramework.Pool.Faster
      iex> Faster.expect(%{decided_at: 100}, [10, 20, 60], 100)
      %{decided_at: 100, ends: 120, next: 110}
      iex> Faster.expect(%{decided_at: 100}, [10, 20, 60], 120)
      %{decided_at: 100, ends: 160, next: 160}
      iex> Faster.expect(%{decided_at: 100}, [10, 20, 60], 160)
      %{decided_at: 100, ends: nil, next: nil}
  """
  @spec expect(map, [non_neg_integer], integer) :: lease
  def expect(%{decided_at: at} = lease, durations, now) do
    longer = if lease[:lost_at], do: [], else: Enum.filter(durations, &(at + &1 > now))

    {ends, next} =
      if longer == [],
        do: {nil, nil},
        else: {at + round(Place.median(longer)), at + Enum.min(longer)}

    Map.merge(lease, %{ends: ends, next: next})
  end

  @doc """
  The faster host `request` waits for rather than take a free host in `free` ms, or nil to take
  it now. `leases` is each host's, `ahead` the requests before it in their order, and `since`
  when it was first held back. Answers `host`, `until`, the earlier of the bound and the next
  expected end it counts on, and `again`, when to decide again at the latest, as time alone may
  change the answer then.

      iex> alias CodingAgentFramework.Pool.{Faster, Place}
      iex> {:ok, needs} = Place.needs(nil)
      iex> run = %{needs: needs, times: %{"host_a" => 20, "host_b" => 240}, hosts: ["host_a"]}
      iex> leases = %{"host_a" => [%{ends: 115, next: 110}]}
      iex> one = fn _needs, _host, leases -> leases == [] end
      iex> Faster.wait(run, 240, [], leases, one, 100, 100)
      %{host: "host_a", until: 115, again: 110}
      iex> Faster.wait(run, 240, [], leases, one, 320, 100)
      nil
      iex> Faster.wait(run, 30, [], leases, one, 100, 100)
      nil
  """
  @spec wait(request, non_neg_integer, [request], %{String.t() => [lease]}, fun, integer, integer) ::
          %{host: String.t(), until: integer, again: integer} | nil
  def wait(request, free, ahead, leases, takes?, now, since) do
    after_ahead = Enum.reduce(ahead, leases, &place(&1, &2, takes?, now))

    places =
      for host <- request.hosts,
          time = request.times[host],
          now < since + free - time,
          at = room(request, host, after_ahead, takes?, now),
          at + time < now + free,
          do: {at + time, host, at}

    case Enum.min(places, fn -> nil end) do
      nil ->
        nil

      {_end, host, at} ->
        bound = since + free - request.times[host]
        counted = for %{ends: ends} = l when ends != nil and ends <= at <- leases[host], do: l

        %{
          host: host,
          until: Enum.min([bound | Enum.map(counted, & &1.ends)]),
          again: Enum.min([bound | Enum.map(counted, & &1.next)])
        }
    end
  end

  # A request ahead takes the place where it ends first, one with no time there after the others.
  defp place(request, leases, takes?, now) do
    places =
      for host <- request.hosts, at = room(request, host, leases, takes?, now) do
        time = request.times[host]
        {time == nil, at + (time || 0), host, at}
      end

    case Enum.min(places, fn -> nil end) do
      nil ->
        leases

      {unknown, ends, host, at} ->
        lease = %{needs: request.needs, decided_at: at, ends: if(!unknown, do: ends)}
        Map.update!(leases, host, &[lease | &1])
    end
  end

  # The first time `host` has room for the request, as its leases end when expected, or nil.
  defp room(request, host, leases, takes?, now) do
    on = Map.fetch!(leases, host)
    times = for %{ends: ends} when ends != nil and ends > now <- on, uniq: true, do: ends

    Enum.find([now | Enum.sort(times)], fn t ->
      takes?.(request.needs, host, Enum.reject(on, &(&1.ends != nil and &1.ends <= t)))
    end)
  end
end
