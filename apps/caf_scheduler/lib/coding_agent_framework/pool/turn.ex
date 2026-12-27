defmodule CodingAgentFramework.Pool.Turn do
  @moduledoc """
  Which pool host is kept for which `whole` run (F-969, `model/tla/Pool.tla`'s shape "turn").

  A whole run needs a host with no lease at all. On a busy host runs that ask later may overlap
  for ever, so it would never start. Once it has waited past a bound, one host takes no new run
  until it is granted, refused, canceled or gone. A landing still goes there. In the whole pool
  one host is kept for one request at a time.

  A pure module, and nothing it answers is stored: the `Scheduler` asks it again at each pass
  and in each grant, with the requests that wait, the unreleased leases and the time. So nothing
  stays when a request is gone, and a restart loses nothing but the requests themselves, until
  their callers ask again.

  **The host** (`Kept`, `Pick`) is one the run fits and that is out for its room alone
  (`Pool.Place.why_not/2`'s `:full`), or not out at all. Of these it is the one whose newest
  grant, landings aside, is oldest, whether that lease is released or not. It is not the one
  expected to end first: estimates move, so the choice could go back and forth while each host is
  filled again. A kept host gets no newer grant and every other host only newer ones, so the
  choice stays while the hosts stay open. Reading the unreleased leases alone would not do: a
  host with outside load that takes small runs would look oldest again at each end there.

  **A host with load from outside the pool.** A host that has had no lease for longer than
  `outside/0` and is still `:full` is so by its measure alone. No lease's end makes room there, so
  it is passed over.
  """

  # Longer than a beat's period, so the measure no longer shows the last run that ended there.
  @outside 600_000

  @typedoc "A whole request past its bound, and each host's reason for it, nil for none."
  @type request :: %{id: String.t(), whys: [{String.t(), term}]}

  @doc "How long (ms) a host with no lease may stay full before its load is not the pool's."
  @spec outside() :: pos_integer
  def outside, do: @outside

  @doc """
  The turn at `now`, `%{id: request_id, host: name, landing: only}`, or nil: `only` says that
  landings alone still run there. `requests` are in their order, the oldest first: the first that
  has a host gets it. `leases` are the unreleased ones, and `last` each host's `%{id: newest,
  ended: at}`: the id of its newest lease but a landing's, released or not, 0 for none, and the
  time of its last release, nil for none.

      iex> alias CodingAgentFramework.Pool.Turn
      iex> run = %{id: "r1", whys: [{"a", :full}, {"b", :full}]}
      iex> leases = [%{id: 1, host: "b", class: "heavy"}, %{id: 2, host: "a", class: "heavy"}]
      iex> last = %{"a" => %{id: 2, ended: 0}, "b" => %{id: 1, ended: nil}}
      iex> Turn.of([run], leases, last, 0)
      %{id: "r1", host: "b", landing: false}
      iex> # A landing's lease does not count, and a host out for more than its room is passed over.
      iex> Turn.of([run], [%{id: 3, host: "b", class: "landing"}], last, 0)
      %{id: "r1", host: "b", landing: true}
      iex> Turn.of([%{run | whys: [{"a", :full}, {"b", :no_beat}]}], leases, last, 0)
      %{id: "r1", host: "a", landing: false}
      iex> # Host b has no lease: its measure may show the run that ended there, but not for long.
      iex> {on_a, last} = {[List.last(leases)], put_in(last["b"].ended, 0)}
      iex> for now <- [1_000, Turn.outside()], do: Turn.of([run], on_a, last, now).host
      ["b", "a"]
  """
  @spec of([request], [map], %{String.t() => %{id: integer, ended: integer | nil}}, integer) ::
          %{id: String.t(), host: String.t(), landing: boolean} | nil
  def of(requests, leases, last, now) do
    on = Enum.group_by(leases, & &1.host)

    Enum.find_value(requests, fn %{id: id, whys: whys} ->
      hosts =
        for {host, why} <- whys,
            why in [nil, :full],
            why == nil or is_map_key(on, host) or recent?(last[host].ended, now),
            do: {newest(on[host] || [], last[host].id), host}

      if hosts != [] do
        {_newest, host} = Enum.min(hosts)
        %{id: id, host: host, landing: landings?(on[host])}
      end
    end)
  end

  defp recent?(ended, now), do: ended != nil and now - ended < @outside

  # A lease's id only goes up, so the greatest is the newest. `last` was read when the pass began,
  # and `leases` may hold one granted since.
  defp newest(leases, last) do
    leases
    |> Enum.reject(&(&1.class == "landing"))
    |> Enum.reduce(last, &max(&1.id, &2))
  end

  defp landings?(leases), do: leases != nil and Enum.all?(leases, &(&1.class == "landing"))
end
