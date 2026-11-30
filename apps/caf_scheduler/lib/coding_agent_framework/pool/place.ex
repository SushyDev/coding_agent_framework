defmodule CodingAgentFramework.Pool.Place do
  @moduledoc """
  Where a pool run may go, best first (F-369; `model/tla/Pool.tla`, which leaves the ranking a
  choice among fitting hosts with room, so any order here keeps its rules). A pure module: the
  `Scheduler`'s grant (F-370) calls `rank/3` with the hosts' last beats and the run's history,
  and takes the first.

  **A run's needs** (`needs/1`, which `Runs.heavy/1` checks each heavy entry's `needs:` by):
  `%{os: "linux" | "darwin" | nil, host: name | nil, whole: boolean, cores: n, mem_per_core:
  bytes}`. Each is optional; by default any OS, any host, not whole, one core, and no memory.
  A `whole` run takes a host with nothing else of the pool on it.

  **A host** is a map with the fields of its last beat:

    * `name`, `os` (`"linux"` or `"darwin"`), `cores` and `mem` (bytes): what it has;
    * `free_cores` and `free_mem` (bytes): what its last beat measured free;
    * `veto`: nil or false, or why its pressure bars new work;
    * `granted` (optional, none by default): `%{cores: n, mem: bytes, runs: n, whole: boolean}`,
      the host's unreleased leases, lost ones included, counted against what it has;
    * `since` (optional, none by default): `%{cores: n, mem: bytes}`, what was granted there
      since its last beat, counted against what it measured, since a measure misses work
      granted but not yet running (F-366's new-2).

  The hosts given are the live ones: whether a beat is fresh, late or expired is the grant's
  read, not this module's.

  **A history row** is `%{host: name, duration: ms}` and may carry more (`Jobs.history/2`'s
  rows): the run's own entry's finished runs, one key.
  """

  @os ["linux", "darwin"]
  @defaults %{os: nil, host: nil, whole: false, cores: 1, mem_per_core: 0}
  @none %{cores: 0, mem: 0, runs: 0, whole: false}

  @type needs :: %{
          os: String.t() | nil,
          host: String.t() | nil,
          whole: boolean,
          cores: pos_integer,
          mem_per_core: non_neg_integer
        }
  @type host :: %{required(:name) => String.t(), optional(atom) => term}

  @doc """
  A run's needs with every default filled in, or `:bad` for a value out of shape or a key it
  does not know. nil is no needs.

      iex> CodingAgentFramework.Pool.Place.needs(%{os: "darwin", cores: 2})
      {:ok, %{os: "darwin", host: nil, whole: false, cores: 2, mem_per_core: 0}}
      iex> CodingAgentFramework.Pool.Place.needs(nil)
      {:ok, %{os: nil, host: nil, whole: false, cores: 1, mem_per_core: 0}}
      iex> CodingAgentFramework.Pool.Place.needs(%{os: "windows"})
      :bad
      iex> CodingAgentFramework.Pool.Place.needs(%{gpu: 1})
      :bad
  """
  @spec needs(term) :: {:ok, needs} | :bad
  def needs(nil), do: {:ok, @defaults}

  def needs(%{} = given) do
    needs = Map.merge(@defaults, given)

    if map_size(needs) == map_size(@defaults) and Enum.all?(needs, &field?/1),
      do: {:ok, needs},
      else: :bad
  end

  def needs(_), do: :bad

  defp field?({:os, os}), do: os == nil or os in @os
  defp field?({:host, host}), do: host == nil or (is_binary(host) and host != "")
  defp field?({:whole, whole}), do: is_boolean(whole)
  defp field?({:cores, n}), do: is_integer(n) and n > 0
  defp field?({:mem_per_core, n}), do: is_integer(n) and n >= 0

  @doc """
  The hosts run `needs` may go to, best first, each `{name, estimate}`, `estimate` the run's
  expected time there in ms, or nil with no history to go by.

  A host is out unless it fits the needs (its `os`, the named `host`, and the cores and memory
  it has), is not vetoed, keeps a `whole` run alone (nothing granted there for a whole run, and
  nothing beside a whole one), and has room: the cores and memory granted there and the run's
  within what it has, and the run's within what its beat measured free less what was granted
  since. The rest go by estimate: the median of the host's own durations; with none there,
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
  """
  @spec rank(needs, [host], [map]) :: [{String.t(), non_neg_integer | nil}]
  def rank(needs, hosts, history) do
    needs = Map.merge(@defaults, needs)
    cores = Map.new(hosts, &{&1.name, &1.cores})
    scaled = for %{host: h, duration: d} <- history, c = cores[h], do: d * c

    hosts
    |> Enum.filter(&takes?(needs, &1))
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
  def takes?(needs, host) do
    needs = Map.merge(@defaults, needs)
    fits?(needs, host) and not vetoed?(host) and alone?(needs, host) and room?(needs, host)
  end

  defp fits?(needs, host) do
    needs.os in [nil, host.os] and needs.host in [nil, host.name] and
      needs.cores <= host.cores and mem(needs) <= host.mem
  end

  defp vetoed?(host), do: Map.get(host, :veto) not in [nil, false]

  defp alone?(needs, host) do
    granted = granted(host)
    not granted.whole and (not needs.whole or granted.runs == 0)
  end

  # Room by what it declared, against its leases, and by what it measured, against the grants
  # since that beat (Pool.tla's DeclaredRoom and its measure).
  defp room?(needs, host) do
    granted = granted(host)
    since = since(host)

    granted.cores + needs.cores <= host.cores and granted.mem + mem(needs) <= host.mem and
      needs.cores <= host.free_cores - since.cores and mem(needs) <= host.free_mem - since.mem
  end

  defp estimate(host, history, scaled) do
    case for(%{host: h, duration: d} <- history, h == host.name, do: d) do
      [_ | _] = own -> round(median(own))
      [] when scaled != [] -> round(median(scaled) / host.cores)
      [] -> nil
    end
  end

  defp median(values) do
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
