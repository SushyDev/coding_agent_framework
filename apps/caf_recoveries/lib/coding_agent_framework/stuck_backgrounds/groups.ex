defmodule CodingAgentFramework.StuckBackgrounds.Groups do
  @moduledoc """
  The process groups a delegate's process started, with the CPU time each used, read on its
  host from `/proc` (`docs/design.md`, "Metrics and healing"; F-184).

  Claude Code 2.1.322 spawns each shell command `detached`, so a background command leads a
  process group of its own, a descendant of the delegate's process (read from the bundle of
  the pinned release; no event names its pid). A group here is one led by a descendant of the
  delegate's process, other than the delegate's own group: its record is the leader's pid and
  start time (as `ps -o lstart=` prints it, `Holder.Process`' record), and its CPU time is the
  sum of `utime`, `stime`, `cutime` and `cstime` of its members, in clock ticks. Each group
  also names its leader's command line, cut to 120 characters (`command`), and its start as
  wall-clock ms (`started_at`), so a move's drain can say what it waits on and for how long
  (F-690). `above` has the pids between the leader and the delegate's process, so a group that a
  command's own runner made can be told from a command. `waiter` is true for the framework's own
  waiter hook (`Intake.waiter_hook/5`), which is no command of the session's (F-888).

  It is read in one shell on the host: every `/proc/<pid>/stat`, then `ps` of every process's
  start time. A host with no `/proc` (macOS) answers `{:unknown, :no_proc}`, so no command of
  it is ever read as stuck.

      iex> alias CodingAgentFramework.StuckBackgrounds.Groups
      iex> stat = "7 (claude) S 1 7 7 0 -1 0 0 0 0 0 30 4 0 0 20 0 1 0 900 0\\n" <>
      ...>   "9 (bash) S 7 9 9 0 -1 0 0 0 0 0 1 1 2 0 20 0 1 0 950 0\\n" <>
      ...>   "10 (sleep) S 9 9 9 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 951 0\\n"
      iex> ps = "  7 Sat Nov 21 09:00:00 2026 claude\\n  9 Sat Nov 21 09:01:00 2026 bash -c serve\\n"
      iex> Groups.parse(stat <> "--\\n" <> ps, %{pid: 7, start: "Sat Nov 21 09:00:00 2026"})
      {:ok, [%{pid: 9, start: "Sat Nov 21 09:01:00 2026", cpu: 4, command: "bash -c serve",
        started_at: 1_795_251_660_000, above: [], waiter: false}]}
  """

  alias CodingAgentFramework.{Holder, Shell}

  @type group :: %{
          pid: pos_integer,
          start: String.t(),
          cpu: non_neg_integer,
          command: String.t(),
          started_at: integer | nil,
          above: [pos_integer],
          waiter: boolean
        }

  # A command line longer than this is cut, so a long one does not fill a reader's context.
  @command 120

  # $1 ps. Each stat file in one read; a process gone between the list and the read is skipped.
  @read ~S"""
  [ -r /proc/self/stat ] || { echo no-proc; exit 0; }
  for f in /proc/[0-9]*/stat; do { read -r l < "$f"; } 2>/dev/null && printf '%s\n' "$l"; done
  echo --
  LC_ALL=C TZ=UTC "$1" -A -o pid=,lstart=,args=
  """

  @doc """
  Reads the groups of the process with `record`'s pid and start time on `procs`' host. Answers
  `{:ok, groups}` (none when that process is gone or another one has its pid), or `{:unknown,
  reason}`: `:no_proc` on a host with no `/proc`, or a read that failed.
  """
  @spec read(Holder.Process.t(), Holder.Process.held(), keyword) ::
          {:ok, [group]} | {:unknown, term}
  def read(%Holder.Process{holder: h} = procs, record, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, h.timeout)

    case Shell.run(h.host, h.sh, ["-c", @read, "caf-groups", procs.ps], timeout: timeout) do
      {:ok, %{status: 0, output: out}} -> parse(out, record)
      other -> {:unknown, {:read, other}}
    end
  end

  @doc "Parses what `read/3`'s shell printed, for the delegate's `record`. Pure."
  @spec parse(String.t(), Holder.Process.held()) :: {:ok, [group]} | {:unknown, term}
  def parse("no-proc\n", _record), do: {:unknown, :no_proc}

  def parse(out, %{pid: pid, start: start}) do
    with [stat, ps] <- String.split(out, "--\n", parts: 2),
         {:ok, starts} <- starts(ps) do
      procs = stat |> String.split("\n", trim: true) |> Enum.flat_map(&stat_line/1)
      by_pid = Map.new(procs, &{&1.pid, &1})

      case by_pid[pid] do
        %{pgrp: own} when is_map_key(starts, pid) ->
          if elem(starts[pid], 0) == Holder.Process.normal(start),
            do: {:ok, groups(procs, by_pid, starts, pid, own)},
            else: {:ok, []}

        _gone ->
          {:ok, []}
      end
    else
      _ -> {:unknown, {:unreadable, out}}
    end
  end

  defp groups(procs, by_pid, starts, pid, own) do
    leaders =
      for p <- procs,
          p.pgrp == p.pid,
          p.pgrp != own,
          above = above(by_pid, p.pid, pid, 64),
          do: {p.pid, above}

    for {leader, above} <- Enum.sort(leaders), is_map_key(starts, leader) do
      cpu = procs |> Enum.filter(&(&1.pgrp == leader)) |> Enum.map(& &1.cpu) |> Enum.sum()
      {start, command} = starts[leader]

      %{
        pid: leader,
        start: start,
        cpu: cpu,
        command: String.slice(command, 0, @command),
        started_at: started_at(start),
        above: above,
        # Its name, curl and the URL come after its whole script, so they are read before the cut.
        waiter: command =~ ~r{ caf-waiter \S+ http://\S+/waiter\s*$}
      }
    end
  end

  # Its parents up to the delegate's process, nearest first, or nil when it is not below that one;
  # a bounded walk, since a read is not atomic.
  defp above(_by_pid, _p, _root, 0), do: nil

  defp above(by_pid, p, root, n) do
    case by_pid[p] do
      %{ppid: ^root} -> []
      %{ppid: up} when up > 1 -> (more = above(by_pid, up, root, n - 1)) && [up | more]
      _ -> nil
    end
  end

  # `pid (comm) state ppid pgrp …`: the name may hold spaces and parentheses, so the fields are
  # read after its last `)`.
  defp stat_line(line) do
    with [head, rest] <- split_last(line),
         {pid, ""} <- Integer.parse(String.trim(String.trim_trailing(head))),
         [_state, ppid, pgrp | more] <- String.split(rest),
         [ut, st, cut, cst | _] <- Enum.drop(more, 8),
         nums when length(nums) == 6 <- ints([ppid, pgrp, ut, st, cut, cst]) do
      [ppid, pgrp | ticks] = nums
      [%{pid: pid, ppid: ppid, pgrp: pgrp, cpu: Enum.sum(ticks)}]
    else
      _ -> []
    end
  end

  defp split_last(line) do
    case :binary.matches(line, ")") do
      [] ->
        :none

      matches ->
        {at, 1} = List.last(matches)

        [
          hd(String.split(binary_part(line, 0, at), " (", parts: 2)),
          binary_part(line, at + 1, byte_size(line) - at - 1)
        ]
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # `ps -o lstart=` under `TZ=UTC`, as wall-clock ms; nil when it reads otherwise.
  defp started_at(start) do
    with [_day, mon, d, time, y] <- String.split(start),
         m when is_integer(m) <- Enum.find_index(@months, &(&1 == mon)),
         {:ok, date} <- Date.new(String.to_integer(y), m + 1, String.to_integer(d)),
         {:ok, time} <- Time.from_iso8601(time),
         {:ok, at} <- DateTime.new(date, time, "Etc/UTC") do
      DateTime.to_unix(at, :millisecond)
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp ints(words) do
    for w <- words, {n, ""} <- [Integer.parse(w)], do: n
  end

  defp starts(ps) do
    ps
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, %{}}, fn line, {:ok, acc} ->
      # `lstart` is five words; the command line follows it, and may be empty.
      with [pid | rest] <- String.split(String.trim(line), ~r/\s+/, parts: 7),
           true <- length(rest) >= 5,
           {pid, ""} <- Integer.parse(pid) do
        {start, args} = Enum.split(rest, 5)
        start = Holder.Process.normal(Enum.join(start, " "))
        {:cont, {:ok, Map.put(acc, pid, {start, Enum.join(args, " ")})}}
      else
        _ -> {:halt, :unreadable}
      end
    end)
  end
end
