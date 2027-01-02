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
      lost ones included (`Pool.tla`'s `DeclaredRoom` and `Alone`); a lease with no `needs`
      counts as one run with `Pool.Place.needs/1`'s defaults (F-820);
    * `since`: the cores and memory of those granted at or after the row's `beat_at`, which its
      measure cannot have seen (F-366's new-2).

  `members/6` gives each host the `Scheduler` was told is the pool's, and marks `out` the ones
  the grant passes over, so `Pool.Place.why_not/2` names why (F-635). A host is `:no_beat`
  without a fresh beat, before its `late_at` (F-368's new-3), or when a placement found it away
  since (`away`, each host's name to the ms of its mark; F-394, `Pool.tla`'s `away`): a host
  marked at `t` counts again only with a beat whose `beat_at` is after `t`, as a late beat does.
  A host is `:refused` when it refused this run since that beat (`own`'s `refused`, each host's
  name to the ms of its refusal; F-891, `Pool.tla`'s `tried`).
  Given the request's `run`, `copy` and `alone` (`own`; F-399, F-400, F-402, `Pool.tla`'s
  `NoGrantBesideOwn`), a host is `:busy` where an unreleased lease of that run is, and, for a
  request alone, where an unreleased lease of that copy is, alone or not: its job there, the
  run's older one or another run's in the same copy, running or not yet read ended, holds the
  copy, so a placement alone there would be refused `copy_busy`. The host counts again once
  that lease is released. A nil `run` or `copy` matches no lease.

      iex> alias CodingAgentFramework.Scheduler.Pool
      iex> beat = %{host: "a", os: :linux, cores: 4, memory: 8, free_cores: 3, free_memory: 6,
      ...>   veto: [], beat_at: 100, late_at: 200, expires_at: 300}
      iex> lease = %{host: "a", decided_at: 150, needs: %{cores: 1, mem_per_core: 2, whole: false}}
      iex> Pool.host(beat, [lease])
      %{name: "a", os: "linux", cores: 4, mem: 8, free_cores: 3, free_mem: 6, veto: nil,
        granted: %{cores: 1, mem: 2, runs: 1, whole: false}, since: %{cores: 1, mem: 2}}
      iex> out = fn members -> Enum.map(members, &(&1[:out])) end
      iex> Pool.members([beat], [lease], ["a", "b"], 200) |> out.()
      [:no_beat, :no_beat]
      iex> Pool.members([beat], [], ["a"], 150, %{"a" => 120}) |> out.()
      [:no_beat]
      iex> Pool.members([beat], [], ["a"], 150, %{"a" => 90}) |> out.()
      [nil]
      iex> Pool.members([beat], [], ["a"], 150, %{}, %{refused: %{"a" => 120}}) |> out.()
      [:refused]
      iex> Pool.members([beat], [Map.put(lease, :run, "r")], ["a"], 150, %{}, %{run: "r"})
      ...> |> out.()
      [:busy]
      iex> copied = Map.put(lease, :copy, "p/w")
      iex> Pool.members([beat], [copied], ["a"], 150, %{}, %{copy: "p/w", alone: true}) |> out.()
      [:busy]
      iex> Pool.members([beat], [copied], ["a"], 150, %{}, %{copy: "p/w"}) |> out.()
      [nil]
  """

  alias CodingAgentFramework.Pool.Place

  @none %{cores: 0, mem: 0, runs: 0, whole: false}

  @typedoc """
  The request's run and copy, each nil or a string, whether it is alone, and the hosts that
  refused its run, each to the ms of that refusal.
  """
  @type own :: %{
          optional(:run) => String.t() | nil,
          optional(:copy) => String.t() | nil,
          optional(:alone) => boolean,
          optional(:refused) => %{String.t() => integer}
        }

  @doc """
  Each pool host named in `pool`, in its order, as `host/2` reads its beat, or `%{name: name,
  out: why}`: `:no_beat` without a fresh beat at `now` (ms) or with an `away` mark that beat is
  not after, `:refused` with such a refusal of `own`'s run,
  `:busy` with an unreleased lease of `own`'s run, or, when `own` is alone, of its
  copy (each nil: not read).
  """
  @spec members([map], [map], [String.t()], integer, %{String.t() => integer}, own) :: [map]
  def members(beats, leases, pool, now, away \\ %{}, own \\ %{}) do
    busy = for %{host: host} = l <- leases, mine?(l, own), do: host
    beats = Map.new(beats, &{&1.host, &1})
    refused = Map.get(own, :refused, %{})

    for name <- pool do
      beat = beats[name]
      since? = &(beat.beat_at <= Map.get(&1, name, beat.beat_at - 1))

      cond do
        beat == nil or now >= beat.late_at -> %{name: name, out: :no_beat}
        since?.(away) -> %{name: name, out: :no_beat}
        since?.(refused) -> %{name: name, out: :refused}
        name in busy -> %{name: name, out: :busy}
        true -> host(beat, Enum.filter(leases, &(&1[:host] == name)))
      end
    end
  end

  @doc """
  The workstation as a member (F-619), as `Pool.Place.rank/3` reads it, marked `out: :busy`
  where an unreleased lease of `own`'s run or copy is (as `members/6` reads them). `ws` is what
  it offers: its `os`, `cores`, `mem` and `has`. It has no beat: its room is its slots, which
  the `Scheduler` checks, so nothing else here bars it but `veto`, its pressure's reasons or nil.

      iex> ws = %{os: "linux", cores: 8, mem: 32, has: ["postgres"], units: %{"slot" => 1}}
      iex> CodingAgentFramework.Scheduler.Pool.member("ws", ws, nil, [], %{})
      %{name: "ws", os: "linux", cores: 8, mem: 32, free_cores: 8, free_mem: 32, veto: nil,
        has: ["postgres"]}
      iex> lease = %{host: "ws", run: "r"}
      iex> CodingAgentFramework.Scheduler.Pool.member("ws", ws, nil, [lease], %{run: "r"}).out
      :busy
  """
  @spec member(String.t(), map, [term] | nil, [map], own) :: map
  def member(name, ws, veto, leases, own) do
    member = %{
      name: name,
      os: ws.os,
      cores: ws.cores,
      mem: ws.mem,
      free_cores: ws.cores,
      free_mem: ws.mem,
      veto: veto,
      has: ws.has
    }

    if Enum.any?(leases, &(&1[:host] == name and mine?(&1, own))),
      do: Map.put(member, :out, :busy),
      else: member
  end

  @doc """
  What a run that accepts a share was granted (F-1030), as its caller is told it; nil for every
  other lease, which got what it asked for. The form is stable, as apps may read it.

      iex> needs = %{share: %{cores: 4, mem_per_core: 0}, whole: true, cores: 8, mem_per_core: 0}
      iex> CodingAgentFramework.Scheduler.Pool.got(%{host: "host_a", needs: needs})
      "has the whole host host_a"
      iex> share = %{needs | whole: false, cores: 4, mem_per_core: 2_147_483_648}
      iex> CodingAgentFramework.Scheduler.Pool.got(%{host: "host_a", needs: share})
      "has a share of host_a: 4 cores, 2048 MiB per core"
      iex> CodingAgentFramework.Scheduler.Pool.got(%{host: "host_a", needs: %{needs | share: nil}})
      nil
  """
  @spec got(map) :: String.t() | nil
  def got(%{host: host, needs: %{share: %{}, whole: true}}), do: "has the whole host #{host}"

  def got(%{host: host, needs: %{share: %{}} = needs}) do
    "has a share of #{host}: #{needs.cores} cores, #{div(needs.mem_per_core, 1_048_576)} MiB per core"
  end

  def got(_lease), do: nil

  @doc """
  Each member's reason (`Pool.Place.why_not/2`, nil for one that takes the request) said in one
  line, for a waiting run's note (F-635). A quiet member's time is UTC, to the minute.

      iex> at = DateTime.to_unix(~U[2026-12-15 07:30:00Z], :millisecond)
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_b", {:quiet, at}}, {"ws", :full}])
      "host_b quiet until 07:30Z; ws full"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_a", {:lacks, [:os, "browser"]}}])
      "host_a lacks os, browser"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_b", {:slower, "host_a", at}}])
      "host_b free but slower: waiting for host_a until 07:30Z"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_a", {:full, :kept}}])
      "host_a full: takes no new run until this one starts"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_a", {:kept, "run:t1"}}])
      "host_a kept for run:t1, which needs the whole host"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_a", :refused}, {"ws", :no_reply}])
      "host_a refused this run; ws no reply"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_a", {:full, :kept_landing}}])
      "host_a full: takes no new run until this one starts, but a landing runs there"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_a", {:full, :share}}, {"b", :needed}])
      "host_a full: this run waits for its share there; b is kept for a run that no other host takes"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"host_b", :last}])
      "host_b stays open, as too few other hosts take runs"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"ws", {:full, {:lent, [41]}}}])
      "ws full: waits for lease 41, which is lent a slot kept for landings"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"ws", {:full, :long}}])
      "ws full: its free slot is kept for landings, and this run is not short"
      iex> CodingAgentFramework.Scheduler.Pool.line([{"ws", {:full, {:waits, "land:a"}}}])
      "ws full: its free slot is kept for land:a, which waits"
  """
  @spec line([{String.t(), term}]) :: String.t()
  def line(whys), do: Enum.map_join(whys, "; ", fn {name, why} -> name <> " " <> said(why) end)

  @doc """
  Why the pool takes a run nowhere now, for the caller to end with what it does instead: a light
  run runs here (F-894). One line, whatever a hold's why holds.

      iex> CodingAgentFramework.Scheduler.Pool.none_now([{"a", :no_beat}, {"b", {:held, "a\\nb"}}])
      "no host takes it now: a no beat; b held: a b"
      iex> CodingAgentFramework.Scheduler.Pool.none_now([])
      "no host takes it now: the pool has none"
  """
  @spec none_now([{String.t(), term}]) :: String.t()
  def none_now(whys) do
    line = if whys == [], do: "the pool has none", else: line(whys)
    "no host takes it now: " <> String.replace(line, ~r/\s+/, " ")
  end

  defp said(nil), do: "takes it"
  defp said({:quiet, nil}), do: "quiet"
  defp said({:quiet, at}), do: "quiet until " <> clock(at)

  defp said({:slower, faster, until}),
    do: "free but slower: waiting for #{faster} until " <> clock(until)

  defp said({:full, :kept}), do: "full: takes no new run until this one starts"
  defp said({:full, :kept_landing}), do: said({:full, :kept}) <> ", but a landing runs there"
  defp said({:full, :share}), do: "full: this run waits for its share there"

  # F-1101: the loans of the slots kept for landings.
  defp said({:full, {:lent, ids}}),
    do: "full: waits for lease #{Enum.join(ids, ", ")}, which is lent a slot kept for landings"

  defp said({:full, :long}),
    do: "full: its free slot is kept for landings, and this run is not short"

  defp said({:full, {:waits, id}}), do: "full: its free slot is kept for #{id}, which waits"
  defp said(:needed), do: "is kept for a run that no other host takes"
  defp said(:last), do: "stays open, as too few other hosts take runs"
  defp said({:kept, id}), do: "kept for #{id}, which needs the whole host"
  defp said({:held, why}), do: "held: #{why}"
  defp said({:lacks, what}), do: "lacks " <> Enum.map_join(what, ", ", &to_string/1)
  defp said({:vetoed, veto}), do: "vetoed " <> inspect(veto)
  # F-982: a reason this build does not know is named, as "pressure" would hide it.
  defp said({:pressure, veto}) do
    unknown? = &(match?({:unknown, _}, &1) or match?({:unread, {:unknown, _}}, &1))
    if Enum.any?(List.wrap(veto), unknown?), do: said({:vetoed, veto}), else: "under pressure"
  end

  defp said(:refused), do: "refused this run"
  defp said(why) when is_atom(why), do: why |> Atom.to_string() |> String.replace("_", " ")

  defp clock(ms), do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%H:%MZ")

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
      os: with({:unknown, text} <- beat.os, do: text) |> to_string(),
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
  What the beats at `now` say of the pool leases, `{lose, clear, release}`: `lose` the unreleased
  ones on an expired host not yet marked lost, `clear` those marked lost whose host has a good
  beat again (F-913), `release` those whose host has been expired for `bound` ms (`host_lost`).
  A lease on a host with no beat row is in none, and one of a host's own run is never in `release`.

      iex> beat = %{host: "a", expires_at: 300}
      iex> l = %{id: 1, host: "a", lost_at: nil}
      iex> CodingAgentFramework.Scheduler.Pool.lost([beat], [l], 299, 1_000)
      {[], [], []}
      iex> CodingAgentFramework.Scheduler.Pool.lost([beat], [l], 300, 1_000)
      {[l], [], []}
      iex> CodingAgentFramework.Scheduler.Pool.lost([beat], [l], 1_300, 1_000)
      {[l], [], [l]}
      iex> marked = %{l | lost_at: 200}
      iex> CodingAgentFramework.Scheduler.Pool.lost([beat], [marked], 299, 1_000)
      {[], [marked], []}
      iex> own = Map.put(l, :holder, {"host_run", "a r1"})
      iex> CodingAgentFramework.Scheduler.Pool.lost([beat], [own], 1_300, 1_000)
      {[own], [], []}
  """
  @spec lost([map], [map], integer, pos_integer) :: {[map], [map], [map]}
  def lost(beats, leases, now, bound) do
    expires = Map.new(beats, &{&1.host, &1.expires_at})
    known = for l <- leases, at = expires[l[:host]], do: {l, at}
    {expired, good} = Enum.split_with(known, fn {_l, at} -> now >= at end)

    {for({l, _} <- expired, l.lost_at == nil, do: l),
     for({l, _} <- good, l.lost_at != nil, do: l),
     for({l, at} <- expired, now >= at + bound, not own?(l), do: l)}
  end

  @doc """
  Whether a lease is of a command that an agent on its host runs itself (F-891). It has no timeout, so
  the host's silence never says that it ended.

      iex> CodingAgentFramework.Scheduler.Pool.own?(%{holder: {"host_run", "mac toolu_1"}})
      true
      iex> CodingAgentFramework.Scheduler.Pool.own?(%{holder: {"job", "r1"}})
      false
  """
  @spec own?(map) :: boolean
  def own?(lease), do: match?(%{holder: {"host_run", _}}, lease)

  # F-820: a lease with no needs (one a slot request named the host by, before the host joined
  # the pool) counts as one run with the default needs, so the count never stops on it.
  defp granted(leases) do
    for lease <- leases, n = needs(lease), reduce: @none do
      acc ->
        %{
          cores: acc.cores + n.cores,
          mem: acc.mem + n.cores * n.mem_per_core,
          runs: acc.runs + 1,
          whole: acc.whole or n.whole
        }
    end
  end

  defp needs(%{needs: %{} = needs}), do: needs

  defp needs(_lease) do
    {:ok, needs} = Place.needs(%{})
    needs
  end
end
