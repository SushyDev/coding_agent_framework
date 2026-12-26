defmodule CodingAgentFramework.Backgrounds.Tree do
  @moduledoc """
  Which of a host's processes are one background command's, and how a stop may signal them
  (F-888, `model/tla/BackgroundStop.tla`'s `Step`, `Closure` and `Targets`). Pure.

  A process is the command's when one of these holds, and none of them passes through a
  protected process:

  - it is a **known** one, by pid and start time: the command, or one a stop stored;
  - its parent is the command's;
  - it is in the process group or the session of a known one, whose own process may have ended;
  - it is in the group or the session of one found in this same read.

  A known number is not followed when its pid is another program's now. It is also not followed
  when its process ended and the host started again since, or that is not known: a daemon's group
  may then have it. A found process's number is not followed while a process that is not the
  command's leads it, nor when it is the session the command was started in.

  **Protected** (`guards`, and each tmux or dtach server) is never a target, and neither is what
  runs below one. A group with one of them in it is signaled member by member.

      iex> alias CodingAgentFramework.Backgrounds.Tree
      iex> proc = fn pid, ppid, pgid -> {pid, %{pid: pid, ppid: ppid, pgid: pgid, sid: 9,
      ...>   ended: false, start: "t"}} end
      iex> read = %{procs: Map.new([proc.(9, 1, 9), proc.(10, 9, 10), proc.(11, 9, 9)]),
      ...>   clients: [10], servers: %{11 => :dtach}}
      iex> tree = Tree.find(read, [%{pid: 9, start: "t"}], nil, [])
      iex> {tree.found, tree.targets}
      {[9, 10], [{:one, %{pid: 9, start: "t"}}, {:group, %{pid: 10, start: "t"}}]}
      iex> {tree.clients, tree.spared}
      {[%{pid: 10, start: "t"}], [%{pid: 11, what: :dtach}]}
  """

  alias CodingAgentFramework.Backgrounds.Processes
  alias CodingAgentFramework.Holder

  @type held :: Holder.Process.held()
  @type guard :: %{
          :pid => pos_integer,
          :what => atom,
          optional(:start) => String.t() | nil,
          optional(atom) => term
        }
  @type t :: %{
          found: [pos_integer],
          down: [held],
          targets: [{:group | :one, held}],
          clients: [held],
          spared: [map]
        }

  # No chain of parents is longer; a read taken while pids change could show a ring.
  @deep 200

  @doc """
  The command's processes in `read`. `known` is the command itself, first, then what its stop
  stored, and `boot` when the host had started as they were read (`Processes.boot/1`). `guards`
  are the protected processes; one with a `start` counts only while its pid still has it.

  A process marked `ended` is never in `found`, and hides nothing: its group, its session and what
  runs below it are still followed. So a stop is done only when no live member is left.

  `targets` are what to signal: a group by its leader, or one process alone. `down` is each of
  `found` by itself, from the top down: a parent before its children. `spared` names the
  protected processes that were met, without their `start`.

  `clients` are the `caf-run` clients of `found`. A client waits in a `$(…)`, whose shells are copies
  of it with the same arguments, so one whose parent is a client is not another client.
  """
  @spec find(Processes.t() | map, [held, ...], String.t() | nil, [guard]) :: t
  def find(read, [root | _] = known, boot, guards) do
    live = for {pid, %{ended: false} = proc} <- read.procs, into: %{}, do: {pid, proc}
    servers = for {pid, kind} <- read.servers, do: %{pid: pid, what: kind}

    # A guard given by its record says more than a server's kind, so it wins.
    guards =
      for %{pid: pid} = guard <- servers ++ guards,
          proc = live[pid],
          guard[:start] in [nil, proc.start],
          into: %{},
          do: {pid, Map.delete(guard, :start)}

    same = is_binary(boot) and boot == Processes.boot(read)

    s = %{
      all: read.procs,
      live: live,
      guards: guards,
      numbers: for(k <- known, number?(read.procs[k.pid], k, same), do: k.pid),
      outside: outside(live[root.pid], root)
    }

    first = MapSet.new(for k <- known, proc = s.all[k.pid], proc.start == k.start, do: k.pid)
    spared = MapSet.filter(first, &is_map_key(guards, &1))
    {found, spared} = walk(s, MapSet.difference(first, spared), spared)
    found = MapSet.filter(found, &is_map_key(live, &1))

    %{
      found: Enum.sort(found),
      down: found |> Enum.sort_by(&{depth(live, &1, 0), &1}) |> Enum.map(&held(live[&1])),
      targets: targets(live, found),
      clients:
        for(
          pid <- read.clients,
          pid in found and live[pid].ppid not in read.clients,
          do: held(live[pid])
        ),
      spared: spared |> Enum.sort() |> Enum.map(&guards[&1])
    }
  end

  # Whether a known pid still means its group and its session.
  defp number?(nil, _known, same), do: same
  defp number?(proc, known, _same), do: proc.start == known.start

  # The session the command was started in, when it leads none itself: its starter's.
  defp outside(%{pid: pid, sid: sid, start: start}, %{start: start}) when sid != pid, do: [sid]
  defp outside(_none, _root), do: []

  defp walk(s, found, spared) do
    groups = MapSet.new(s.numbers ++ proved(s, found, :pgid))
    sessions = MapSet.new(s.numbers ++ (proved(s, found, :sid) -- s.outside))

    near =
      for {pid, p} <- s.all,
          pid not in found and pid not in spared,
          p.ppid in found or p.pgid in groups or p.sid in sessions,
          do: {pid, guard(s, found, pid, @deep)}

    new = MapSet.new(for {pid, nil} <- near, do: pid)
    met = MapSet.new(for {_, guard} when guard != nil <- near, guard not in spared, do: guard)

    # What runs below a protected one stays near, so only growth goes on.
    if MapSet.size(new) + MapSet.size(met) == 0,
      do: {found, spared},
      else: walk(s, MapSet.union(found, new), MapSet.union(spared, met))
  end

  # A member proves its number, unless a process that is not the command's leads it. The
  # kernel's own number, 0, and a host that gives none prove nothing.
  defp proved(s, found, key) do
    for pid <- found,
        number = s.all[pid][key],
        number != 0,
        not is_map_key(s.live, number) or number in found,
        uniq: true,
        do: number
  end

  # The protected process that `pid` is, or runs below, before a process of the command's.
  defp guard(_s, _found, _pid, 0), do: nil

  defp guard(s, found, pid, deep) do
    cond do
      pid in found -> nil
      is_map_key(s.guards, pid) -> pid
      is_map_key(s.all, pid) -> guard(s, found, s.all[pid].ppid, deep - 1)
      true -> nil
    end
  end

  # How many live parents it has.
  defp depth(_live, _pid, @deep), do: @deep

  defp depth(live, pid, n),
    do: if(proc = live[pid], do: depth(live, proc.ppid, n + 1), else: n)

  # A group is signaled as one only when its leader runs and all of it is the command's.
  defp targets(live, found) do
    members = Enum.group_by(Map.values(live), & &1.pgid, & &1.pid)

    found
    |> Enum.group_by(&live[&1].pgid)
    |> Enum.sort()
    |> Enum.flat_map(fn {group, pids} ->
      if group in pids and Enum.all?(members[group], &(&1 in found)),
        do: [{:group, held(live[group])}],
        else: for(pid <- Enum.sort(pids), do: {:one, held(live[pid])})
    end)
  end

  defp held(proc), do: Map.take(proc, [:pid, :start])
end
