defmodule CodingAgentFramework.Scheduler.Pool do
  @moduledoc """
  What the `Scheduler`'s grant of a pool request reads (F-370; `model/tla/Pool.tla`'s `Grant`,
  `Expire`, `Gone` and `ReleaseLost`). A pure module over the pool hosts' beat rows
  (`Hosts.Beats`' shape) and the unreleased lease rows (`Scheduler.Table`'s).

  **A host's room** (`host/2`) is the one map from a beat row and its host's leases onto the
  fields `CodingAgentFramework.Pool.Place.rank/3` reads (F-369's new-3):

    * `name` is the row's `host`; `os` its OS as a string (`"linux"`, `"darwin"`), as needs
      name it; `cores` and `mem` its `cores` and `memory`;
    * `free_cores` and `free_mem` its measured `free_cores` and `free_memory`. On Linux the beat
      already takes the lesser of the host's free memory and its `caf` slice's room (F-368's
      new-2, `Hosts.Measure`);
    * `veto` nil for an empty list, else the row's reasons;
    * `granted`: the cores, memory, count and `whole` of every unreleased lease on the host,
      lost ones included (`Pool.tla`'s `DeclaredRoom` and `Alone`);
    * `since`: the cores and memory of those granted at or after the row's `beat_at`, which its
      measure cannot have seen (F-366's new-2).

  `hosts/5` passes only fresh beats, before their `late_at` (F-368's new-3), of the hosts the
  `Scheduler` was told are the pool's, and none a placement found away since (`away`, each
  host's name to the ms of its mark; F-394, `Pool.tla`'s `away`): a host marked at `t` counts
  again only with a beat whose `beat_at` is after `t`, as a late beat does. Given the request's
  `run`, `copy` and `alone` (`own`; F-399, F-400, F-402, `Pool.tla`'s `NoGrantBesideOwn`), it
  passes over every host where an unreleased lease of that run is, and, for a request alone,
  every host where an unreleased lease of that copy is, alone or not: its job there, the run's
  older one or another run's in the same copy, running or not yet read ended, holds the copy,
  so a placement alone there would be refused `copy_busy`. The host counts again once that
  lease is released. A nil `run` or `copy` matches no lease.

      iex> alias CodingAgentFramework.Scheduler.Pool
      iex> beat = %{host: "a", os: :linux, cores: 4, memory: 8, free_cores: 3, free_memory: 6,
      ...>   veto: [], beat_at: 100, late_at: 200, expires_at: 300}
      iex> lease = %{host: "a", decided_at: 150, needs: %{cores: 1, mem_per_core: 2, whole: false}}
      iex> Pool.host(beat, [lease])
      %{name: "a", os: "linux", cores: 4, mem: 8, free_cores: 3, free_mem: 6, veto: nil,
        granted: %{cores: 1, mem: 2, runs: 1, whole: false}, since: %{cores: 1, mem: 2}}
      iex> Pool.hosts([beat], [lease], ["a"], 200)
      []
      iex> Pool.hosts([beat], [], ["a"], 150, %{"a" => 120}) |> length()
      0
      iex> Pool.hosts([beat], [], ["a"], 150, %{"a" => 90}) |> length()
      1
      iex> Pool.hosts([beat], [Map.put(lease, :run, "r")], ["a"], 150, %{}, %{run: "r"})
      []
      iex> copied = Map.put(lease, :copy, "p/w")
      iex> Pool.hosts([beat], [copied], ["a"], 150, %{}, %{copy: "p/w", alone: true})
      []
      iex> Pool.hosts([beat], [copied], ["a"], 150, %{}, %{copy: "p/w"}) |> length()
      1
      iex> Pool.hosts([beat], [Map.put(lease, :run, "r")], ["a"], 150, %{}, %{run: "q"})
      ...> |> length()
      1
  """

  @none %{cores: 0, mem: 0, runs: 0, whole: false}

  @typedoc "The request's run and copy, each nil or a string, and whether it is alone."
  @type own :: %{
          optional(:run) => String.t() | nil,
          optional(:copy) => String.t() | nil,
          optional(:alone) => boolean
        }

  @doc """
  The pool hosts among `beats` with a fresh beat at `now` (ms), no `away` mark that beat is
  not after, no unreleased lease of `own`'s run, and, when `own` is alone, none of its copy
  (each nil: not read), each as `host/2` reads it.
  """
  @spec hosts([map], [map], [String.t()], integer, %{String.t() => integer}, own) :: [map]
  def hosts(beats, leases, pool, now, away \\ %{}, own \\ %{}) do
    busy = for %{host: host} = l <- leases, mine?(l, own), do: host

    for %{host: name} = beat <- beats,
        name in pool,
        now < beat.late_at,
        beat.beat_at > Map.get(away, name, beat.beat_at - 1),
        name not in busy do
      host(beat, Enum.filter(leases, &(&1[:host] == name)))
    end
  end

  @doc """
  The workstation as a member (F-619), `[host]` as `Pool.Place.rank/3` reads it, or `[]` where
  an unreleased lease of `own`'s run or copy is (as `hosts/6` reads them). `ws` is what it
  offers: its `os`, `cores`, `mem` and `has`. It has no beat: its room is its slots, which the
  `Scheduler` checks, so nothing here bars it but `veto`, its pressure's reasons or nil.

      iex> ws = %{os: "linux", cores: 8, mem: 32, has: ["postgres"], units: %{"slot" => 1}}
      iex> CodingAgentFramework.Scheduler.Pool.member("ws", ws, nil, [], %{})
      [%{name: "ws", os: "linux", cores: 8, mem: 32, free_cores: 8, free_mem: 32, veto: nil,
         has: ["postgres"]}]
      iex> lease = %{host: "ws", run: "r"}
      iex> CodingAgentFramework.Scheduler.Pool.member("ws", ws, nil, [lease], %{run: "r"})
      []
  """
  @spec member(String.t(), map, [term] | nil, [map], own) :: [map]
  def member(name, ws, veto, leases, own) do
    if Enum.any?(leases, &(&1[:host] == name and mine?(&1, own))) do
      []
    else
      [
        %{
          name: name,
          os: ws.os,
          cores: ws.cores,
          mem: ws.mem,
          free_cores: ws.cores,
          free_mem: ws.mem,
          veto: veto,
          has: ws.has
        }
      ]
    end
  end

  # The run's own lease (F-399), or, for a request alone, one of its copy (F-400, F-402), as
  # one job per copy refuses only a job alone. The run's check stays beside the copy's: it keeps
  # a run not alone, which reads no copy, off its older job's host, and reads a lease written
  # before F-400, which names no copy.
  defp mine?(lease, own) do
    keys = if own[:alone], do: [:run, :copy], else: [:run]
    Enum.any?(keys, fn k -> own[k] != nil and lease[k] == own[k] end)
  end

  @doc "A beat row and its host's unreleased leases as `Pool.Place.rank/3` reads a host."
  @spec host(map, [map]) :: map
  def host(beat, leases) do
    since = Enum.filter(leases, &(&1.decided_at >= beat.beat_at))

    %{
      name: beat.host,
      os: Atom.to_string(beat.os),
      cores: beat.cores,
      mem: beat.memory,
      free_cores: beat.free_cores,
      free_mem: beat.free_memory,
      veto: if(beat.veto == [], do: nil, else: beat.veto),
      granted: granted(leases),
      since: Map.take(granted(since), [:cores, :mem])
    }
  end

  @doc """
  The leases on an expired pool host at `now`, `{lose, release}`: `lose` the unreleased ones not
  yet marked lost, `release` those whose host has been expired for `bound` ms (`host_lost`). A
  lease on a host with no beat row is in neither.

      iex> beat = %{host: "a", expires_at: 300}
      iex> l = %{id: 1, host: "a", lost_at: nil}
      iex> CodingAgentFramework.Scheduler.Pool.lost([beat], [l], 299, 1_000)
      {[], []}
      iex> CodingAgentFramework.Scheduler.Pool.lost([beat], [l], 300, 1_000)
      {[l], []}
      iex> CodingAgentFramework.Scheduler.Pool.lost([beat], [l], 1_300, 1_000)
      {[l], [l]}
  """
  @spec lost([map], [map], integer, pos_integer) :: {[map], [map]}
  def lost(beats, leases, now, bound) do
    expires = Map.new(beats, &{&1.host, &1.expires_at})
    expired = for l <- leases, at = expires[l[:host]], now >= at, do: {l, at}

    {for({l, _} <- expired, l.lost_at == nil, do: l),
     for({l, at} <- expired, now >= at + bound, do: l)}
  end

  defp granted(leases) do
    for %{needs: n} <- leases, reduce: @none do
      acc ->
        %{
          cores: acc.cores + n.cores,
          mem: acc.mem + n.cores * n.mem_per_core,
          runs: acc.runs + 1,
          whole: acc.whole or n.whole
        }
    end
  end
end
