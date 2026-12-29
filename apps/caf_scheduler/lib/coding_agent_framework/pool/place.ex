defmodule CodingAgentFramework.Pool.Place do
  @moduledoc """
  Where a pool run may go, best first (F-369; `model/tla/Pool.tla`, which leaves the ranking a
  choice among fitting hosts with room, so any order here keeps its rules). A pure module: the
  `Scheduler`'s grant (F-370) calls `rank/3` with the hosts' last beats and the run's history,
  and takes the first.

  **A run's needs** (`needs/1`, which `Runs.heavy/1` checks each heavy entry's `needs:` by):
  `%{os: "linux" | "darwin" | nil, host: name | nil, whole: boolean, cores: n, mem_per_core:
  bytes, has: [label]}`. Each is optional; by default any OS, any host, not whole, one core, no
  memory and no label. A `whole` run takes a host with nothing else of the pool on it. A label
  is a non-empty string, such as `"browser"` or `"postgres"`, and a run goes only to a host
  that declares every label it names (F-613, `Pool.tla`'s `Covers`).

  **A share instead of a whole host** (F-1030). A `whole` run may add `share: %{cores: n,
  mem_per_core: bytes}`, what it takes instead while no host can be closed to the other runs
  (`Pool.Turn`). Both keys are given, and the share is no larger than the run's own `cores` and
  memory, so a host that fits the whole run fits its share. By default `cores` is one and the
  memory none, so such a run names its own. Without a share, nil, it takes a whole host or none.

  **A host** is a map with the fields of its last beat:

    * `name`, `os` (`"linux"` or `"darwin"`), `cores` and `mem` (bytes): what it has;
    * `has` (optional, none by default): the labels its config entry declares;
    * `runs` (optional, nil by default for no limit): the most runs its config entry lets it
      hold at once (F-820, `Pool.tla`'s `DeclaredRoom`), against `granted.runs`. On a host that
      names it, `free_cores` bars no run and only orders (F-902, `MeasureOnlyOrders`);
    * `free_cores` and `free_mem` (bytes): what its last beat measured free;
    * `veto`: nil or false, or why its pressure bars new work;
    * `granted` (optional, none by default): `%{cores: n, mem: bytes, runs: n, whole: boolean}`,
      the host's unreleased leases, lost ones included, counted against what it has;
    * `needs` (optional): what the run takes on this very host, in place of its needs, when it
      accepts a share (F-1030);
    * `since` (optional, none by default): `%{cores: n, mem: bytes}`, what was granted there
      since its last beat, counted against what it measured, since a measure misses work
      granted but not yet running (F-366's new-2).

  The hosts given are the live ones: whether a beat is fresh, late or expired is the grant's
  read, not this module's. A member the grant already passed over (held, quiet, no fresh beat)
  is a map with its `name`, its `has` and `out`, the reason (`why_not/2`, F-635).

  **A history row** is `%{host: name, duration: ms}` and may carry more (`Jobs.history/2`'s
  rows): the run's own entry's finished runs, one key.
  """

  @os ["linux", "darwin"]
  @defaults %{os: nil, host: nil, whole: false, cores: 1, mem_per_core: 0, has: [], share: nil}
  @none %{cores: 0, mem: 0, runs: 0, whole: false}

  @type needs :: %{
          os: String.t() | nil,
          host: String.t() | nil,
          whole: boolean,
          cores: pos_integer,
          mem_per_core: non_neg_integer,
          has: [String.t()],
          share: %{cores: pos_integer, mem_per_core: non_neg_integer} | nil
        }
  @type host :: %{required(:name) => String.t(), optional(atom) => term}

  @doc """
  A run's needs with every default filled in, `:bad` for a value out of shape or a key it does
  not know, or `{:bad, :share}` for a share out of shape, larger than the whole need, or of a run
  that is not whole. nil is no needs.

      iex> CodingAgentFramework.Pool.Place.needs(%{os: "darwin", cores: 2})
      {:ok, %{os: "darwin", host: nil, whole: false, cores: 2, mem_per_core: 0, has: [], share: nil}}
      iex> CodingAgentFramework.Pool.Place.needs(nil)
      {:ok, %{os: nil, host: nil, whole: false, cores: 1, mem_per_core: 0, has: [], share: nil}}
      iex> CodingAgentFramework.Pool.Place.needs(%{has: ["browser"]}) |> elem(1) |> Map.get(:has)
      ["browser"]
      iex> CodingAgentFramework.Pool.Place.needs(%{os: "windows"})
      :bad
      iex> CodingAgentFramework.Pool.Place.needs(%{gpu: 1})
      :bad
      iex> CodingAgentFramework.Pool.Place.needs(%{has: [""]})
      :bad
      iex> share = %{cores: 4, mem_per_core: 0}
      iex> {:ok, _} = CodingAgentFramework.Pool.Place.needs(%{whole: true, cores: 8, share: share})
      iex> CodingAgentFramework.Pool.Place.needs(%{whole: true, share: share})
      {:bad, :share}
  """
  @spec needs(term) :: {:ok, needs} | :bad | {:bad, :share}
  def needs(nil), do: {:ok, @defaults}

  def needs(%{} = given) do
    needs = Map.merge(@defaults, given)

    cond do
      map_size(needs) != map_size(@defaults) -> :bad
      not Enum.all?(Map.delete(needs, :share), &field?/1) -> :bad
      not share?(needs) -> {:bad, :share}
      true -> {:ok, needs}
    end
  end

  def needs(_), do: :bad

  defp field?({:os, os}), do: os == nil or os in @os
  defp field?({:host, host}), do: host == nil or (is_binary(host) and host != "")
  defp field?({:whole, whole}), do: is_boolean(whole)
  defp field?({:cores, n}), do: is_integer(n) and n > 0
  defp field?({:mem_per_core, n}), do: is_integer(n) and n >= 0
  defp field?({:has, labels}), do: labels?(labels)

  defp share?(%{share: nil}), do: true

  defp share?(%{whole: true, share: %{cores: _, mem_per_core: _} = share} = needs),
    do:
      map_size(share) == 2 and Enum.all?(share, &field?/1) and share.cores <= needs.cores and
        mem(share) <= mem(needs)

  defp share?(_needs), do: false

  @doc """
  The least a run takes: its share when it accepts one, else its needs as they are (F-1030). The
  `share` stays beside it, so a lease's needs say that its run accepted one, and `whole` which of
  the two it got.

      iex> alias CodingAgentFramework.Pool.Place
      iex> whole = %{whole: true, cores: 8, mem_per_core: 2}
      iex> {:ok, needs} = Place.needs(Map.put(whole, :share, %{cores: 4, mem_per_core: 2}))
      iex> Place.share(needs) |> Map.take([:whole, :cores, :mem_per_core])
      %{whole: false, cores: 4, mem_per_core: 2}
  """
  @spec share(needs) :: needs
  def share(%{share: %{} = share} = needs), do: Map.merge(%{needs | whole: false}, share)
  def share(needs), do: needs

  @doc """
  Whether `host` has what a run needs, its room aside: nothing is `{:lacks, _}` of it.

      iex> alias CodingAgentFramework.Pool.Place
      iex> {:ok, needs} = Place.needs(%{cores: 4})
      iex> for n <- [2, 4], do: Place.fits?(needs, %{name: "a", os: "linux", cores: n, mem: 8})
      [false, true]
  """
  @spec fits?(needs, host) :: boolean
  def fits?(needs, host), do: lacks(Map.merge(@defaults, needs), host) == []

  @doc """
  Whether `labels` is a list of labels, each a non-empty string: the shape of a need's `has`
  and of a pool host's (F-613).

      iex> CodingAgentFramework.Pool.Place.labels?(["browser", "postgres"])
      true
      iex> CodingAgentFramework.Pool.Place.labels?(["browser", ""])
      false
      iex> CodingAgentFramework.Pool.Place.labels?("browser")
      false
  """
  @spec labels?(term) :: boolean
  def labels?(labels),
    do: is_list(labels) and Enum.all?(labels, &(is_binary(&1) and &1 != ""))

  @doc """
  The hosts run `needs` may go to, best first, each `{name, estimate}`, `estimate` the run's
  expected time there in ms, or nil with no history to go by.

  A host is out unless it fits the needs (its `os`, the named `host`, the cores and memory it
  has, and every label the needs name among its `has`), is not vetoed, keeps a `whole` run alone (nothing granted there for a whole run, and
  nothing beside a whole one), holds fewer leases than its `runs` (F-820), and has room: the
  cores and memory granted there and the run's within what it has, and the run's within what
  its beat measured free less what was granted since (the memory alone on a host that names its
  `runs`, F-902). The rest go by estimate: the median of the host's own durations; with none there,
  the median over every host's runs, each scaled by its host's cores against this host's
  (rows of a host not given are left out, as their cores are unknown); with none at all, by free
  cores, most first. Ties go by name.

      iex> alias CodingAgentFramework.Pool.Place
      iex> linux = %{name: "a", os: "linux", cores: 8, mem: 32, free_cores: 8, free_mem: 32, veto: nil}
      iex> mac = %{name: "b", os: "darwin", cores: 4, mem: 16, free_cores: 4, free_mem: 16, veto: nil}
      iex> {:ok, needs} = Place.needs(%{})
      iex> Place.rank(needs, [mac, linux], [])
      [{"a", nil}, {"b", nil}]
      iex> Place.rank(needs, [mac, linux], [%{host: "a", duration: 800}, %{host: "b", duration: 300}])
      [{"b", 300}, {"a", 800}]
      iex> Place.rank(%{needs | os: "darwin"}, [mac, linux], [])
      [{"b", nil}]
      iex> Place.rank(needs, [mac, %{linux | veto: :cpu}], [])
      [{"b", nil}]
      iex> Place.rank(%{needs | has: ["browser"]}, [Map.put(mac, :has, ["browser"]), linux], [])
      [{"b", nil}]
  """
  @spec rank(needs, [host], [map]) :: [{String.t(), non_neg_integer | nil}]
  def rank(needs, hosts, history) do
    needs = Map.merge(@defaults, needs)
    # A member the grant marked out is not given for its history, as before F-635.
    cores = for h <- hosts, h[:out] == nil, into: %{}, do: {h.name, h.cores}
    scaled = for %{host: h, duration: d} <- history, c = cores[h], do: d * c

    hosts
    |> Enum.filter(&(why_not(needs, &1) == nil))
    |> Enum.map(fn host -> {host, estimate(host, history, scaled)} end)
    |> Enum.sort_by(fn {host, est} -> {est == nil, est || 0, -free_cores(host), host.name} end)
    |> Enum.map(fn {host, est} -> {host.name, est} end)
  end

  @doc """
  Whether a run with `needs` may go to `host`: it fits, is not vetoed, keeps a whole run alone
  and has room, as `rank/3` reads them.

      iex> host = %{name: "a", os: "linux", cores: 2, mem: 8, free_cores: 2, free_mem: 8,
      ...>   veto: nil, granted: %{cores: 1, mem: 2, runs: 1, whole: false}}
      iex> {:ok, needs} = CodingAgentFramework.Pool.Place.needs(%{whole: true})
      iex> CodingAgentFramework.Pool.Place.takes?(needs, host)
      false
  """
  @spec takes?(needs, host) :: boolean
  def takes?(needs, host), do: why_not(needs, host) == nil

  @doc """
  Why `host` cannot take a run with `needs`, or nil when it can (F-635). The one filter: `rank/3`
  and `takes?/2` keep a host exactly when this is nil, so the reasons a waiting request names
  are the ones the ranking passed it over for. In this order:

    * `{:lacks, what}`: what it lacks of the needs, each of `:host` (another host is named),
      `:os`, `:cores`, `:mem` and the labels it does not declare. A member with no beat is
      read for the named host and the labels alone;
    * the member's `out`, which the grant set before (`{:held, why}`, `{:quiet, until_ms}`,
      `:no_beat`, `:no_reply`, `:refused`, `:no_link`, `:busy`, `:full`, `{:kept, id}`,
      `:needed`, `:last`, `{:lacks, [:local]}`);
    * `{:vetoed, veto}` for a veto that names `{:revision, read, expected}`, which no time
      clears, or `{:pressure, veto}` for any other veto;
    * `:full`: no room by its leases or its measure, a whole run's rule, or as many leases as
      its `runs` (F-820), whatever its measure says.

      iex> alias CodingAgentFramework.Pool.Place
      iex> {:ok, needs} = Place.needs(%{has: ["browser"]})
      iex> host = %{name: "a", os: "linux", cores: 2, mem: 8, free_cores: 2, free_mem: 8,
      ...>   veto: nil, has: ["browser"]}
      iex> Place.why_not(needs, host)
      nil
      iex> Place.why_not(needs, %{host | has: []})
      {:lacks, ["browser"]}
      iex> Place.why_not(needs, %{host | veto: [{:revision, nil, "abc"}]})
      {:vetoed, [{:revision, nil, "abc"}]}
      iex> Place.why_not(needs, %{host | veto: [{:cpu, 40.0, 25.0}]})
      {:pressure, [{:cpu, 40.0, 25.0}]}
      iex> Place.why_not(needs, %{host | free_cores: 0})
      :full
      iex> runs = %{cores: 1, mem: 0, runs: 1, whole: false}
      iex> Place.why_not(needs, host |> Map.put(:runs, 1) |> Map.put(:granted, runs))
      :full
      iex> Place.why_not(needs, %{host | free_cores: 0} |> Map.put(:runs, 1))
      nil
      iex> Place.why_not(needs, %{name: "b", has: ["browser"], out: :no_beat})
      :no_beat
  """
  @spec why_not(needs, host) :: term | nil
  def why_not(needs, host) do
    needs = Map.merge(@defaults, host[:needs] || needs)

    cond do
      (lacks = lacks(needs, host)) != [] -> {:lacks, lacks}
      out = host[:out] -> out
      vetoed?(host) -> veto(host.veto)
      not (alone?(needs, host) and runs?(host) and room?(needs, host)) -> :full
      true -> nil
    end
  end

  @doc """
  Whether a member out for `why` (`why_not/2`) cannot take the run before `deadline`, wall-clock
  ms or nil for none (F-635). With a deadline: a window that opens after it, a revision
  veto, a hold and a lack. Without one, only what no time clears: a revision veto and a lack.
  Full, busy, pressure, no fresh beat, no reply, a refusal of the run and no link never:
  room frees, pressure falls, and the next beat,
  the app's start or a `Scheduler` restart may bring a member back. Nor is `{:slower,
  faster_host, until_ms}` (F-904), a free host the `Scheduler` passes over for a faster one, nor
  `{:kept, id}` and `{:full, _}` (F-969), a host kept for a whole run until it starts, nor
  `:needed` or `:last` (F-1030), one that stays open to the other runs.

      iex> alias CodingAgentFramework.Pool.Place
      iex> Place.final?({:quiet, 2_000}, 1_000)
      true
      iex> Place.final?({:quiet, 500}, 1_000)
      false
      iex> Place.final?({:held, "the operator works on it"}, nil)
      false
      iex> Place.final?(:full, 1_000)
      false
      iex> Place.final?(:no_beat, 1_000)
      false
      iex> Place.final?(:no_link, 1_000)
      false
      iex> Place.final?({:slower, "host_a", 500}, 1_000)
      false
  """
  @spec final?(term, integer | nil) :: boolean
  def final?({:quiet, until}, deadline),
    do: deadline != nil and (until == nil or until > deadline)

  def final?({kind, _}, _deadline) when kind in [:vetoed, :lacks], do: true
  def final?({:held, _}, deadline), do: deadline != nil
  def final?({:slower, _faster, _until}, _deadline), do: false
  def final?(_why, _deadline), do: false

  # Pool.tla's Fits: the declared needs, then those a beat measures, when the member has one.
  defp lacks(needs, host) do
    has = Map.get(host, :has) || []
    measured = if Map.has_key?(host, :os), do: measured(needs, host), else: []
    named = if needs.host in [nil, host.name], do: [], else: [:host]
    named ++ measured ++ Enum.reject(needs.has, &(&1 in has))
  end

  defp measured(needs, host) do
    for {what, false} <- [
          os: needs.os in [nil, host.os],
          cores: needs.cores <= host.cores,
          mem: mem(needs) <= host.mem
        ],
        do: what
  end

  # Only a revision outlasts any wait: the host runs behind until its owner updates it.
  defp veto(veto) when is_list(veto) do
    if Enum.any?(veto, &match?({:revision, _, _}, &1)),
      do: {:vetoed, veto},
      else: {:pressure, veto}
  end

  defp veto(veto), do: {:pressure, veto}

  @doc """
  Whether a host's declared fields meet a run's needs: the named `host` is its `name`, and its
  `has` holds every needed label (F-618). The rest of a fit, the OS, cores and memory, comes
  from a host's beat, so only the grant can read it.

  The grant (through `rank/3` and `takes?/2`) and the config check (which asks whether any one
  configured pool host meets a heavy entry's needs) both ask this one function, so what the
  config refuses and what the grant would never grant cannot drift apart. `host` needs only
  `name` and, optionally, `has`.

      iex> alias CodingAgentFramework.Pool.Place
      iex> {:ok, needs} = Place.needs(%{host: "box", has: ["browser", "postgres"]})
      iex> Place.declared?(needs, %{name: "box", has: ["browser", "postgres"]})
      true
      iex> Place.declared?(needs, %{name: "box", has: ["browser"]})
      false
      iex> Place.declared?(needs, %{name: "mac", has: ["browser", "postgres"]})
      false
  """
  @spec declared?(needs, host) :: boolean
  def declared?(needs, host) do
    needs = Map.merge(@defaults, needs)
    needs.host in [nil, host.name] and covers?(needs, host)
  end

  # Pool.tla's Covers: the host declares every label the run needs.
  defp covers?(needs, host) do
    has = Map.get(host, :has) || []
    Enum.all?(needs.has, &(&1 in has))
  end

  defp vetoed?(host), do: Map.get(host, :veto) not in [nil, false]

  defp alone?(needs, host) do
    granted = granted(host)
    not granted.whole and (not needs.whole or granted.runs == 0)
  end

  # F-820: a host whose entry names `runs` takes a run only while its leases are fewer. The
  # count is the leases', never the measure's, which moves only at the next beat.
  defp runs?(host), do: host[:runs] == nil or granted(host).runs < host.runs

  # Room by what it declared, against its leases, and by what it measured, against the grants
  # since that beat (Pool.tla's DeclaredRoom and MeasuredRoom).
  defp room?(needs, host) do
    granted = granted(host)
    since = since(host)

    granted.cores + needs.cores <= host.cores and granted.mem + mem(needs) <= host.mem and
      cores_free?(needs, host) and mem(needs) <= host.free_mem - since.mem
  end

  # F-902: free cores come from the load, which counts each process that waits a moment, so one
  # run can take the measure to none on a host that is mostly idle. Where the entry names `runs`,
  # that limit and the pressure veto hold the host instead.
  defp cores_free?(needs, host), do: host[:runs] != nil or needs.cores <= free_cores(host)

  defp estimate(host, history, scaled) do
    case for(%{host: h, duration: d} <- history, h == host.name, do: d) do
      [_ | _] = own -> round(median(own))
      [] when scaled != [] -> round(median(scaled) / host.cores)
      [] -> nil
    end
  end

  @doc """
  Each host's own time in `history`: the median of its durations, in ms (F-904).

      iex> CodingAgentFramework.Pool.Place.times([%{host: "a", duration: 2}, %{host: "a", duration: 6}])
      %{"a" => 4}
  """
  @spec times([map]) :: %{String.t() => non_neg_integer}
  def times(history) do
    for {host, own} <- Enum.group_by(history, & &1.host, & &1.duration),
        into: %{},
        do: {host, round(median(own))}
  end

  @doc "The median of a list of at least one number."
  @spec median([number, ...]) :: number
  def median(values) do
    sorted = Enum.sort(values)
    n = length(sorted)
    mid = div(n, 2)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, mid),
      else: (Enum.at(sorted, mid - 1) + Enum.at(sorted, mid)) / 2
  end

  defp free_cores(host), do: host.free_cores - since(host).cores

  defp mem(needs), do: needs.cores * needs.mem_per_core

  defp granted(host), do: Map.merge(@none, Map.get(host, :granted) || %{})
  defp since(host), do: Map.merge(%{cores: 0, mem: 0}, Map.get(host, :since) || %{})
end
