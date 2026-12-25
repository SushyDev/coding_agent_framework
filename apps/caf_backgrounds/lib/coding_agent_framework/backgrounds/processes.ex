defmodule CodingAgentFramework.Backgrounds.Processes do
  @moduledoc """
  The processes of a host's background commands, in one read (F-888).

  Claude Code runs a background `Bash` command as the leader of a process group of its own, and
  its stdout is the task's own output file (recorded on 2.1.354). So the group leader whose
  file descriptor 1 is that file is the command, with no wrapper and no guess from its text.
  A program that is not a recorded command, such as the framework's own waiter hook, never
  has a task's file there, so it is never taken for one.

  The read is one shell on the host: `ps` of every process's start time, then each
  `/proc/<pid>/fd/1` compared with each output file by the shell itself, with no program run
  per process. A host with no `/proc` (macOS) answers `:no_proc` for each file.

      iex> alias CodingAgentFramework.Backgrounds.Processes
      iex> ps = "  9 Sat Nov 21 09:01:00 2026\\n 10 Sat Nov 21 09:01:00 2026\\n"
      iex> found = "1 9 (bash) S 7 9 9 0 -1\\n1 10 (sleep) S 9 9 9 0 -1\\n"
      iex> {:ok, read} = Processes.parse(ps <> "--\\n" <> found, ["/t/b1.output", "/t/b2.output"])
      iex> read.leaders
      %{"/t/b1.output" => {:ok, %{pid: 9, start: "Sat Nov 21 09:01:00 2026"}},
        "/t/b2.output" => {:none, "not_found"}}
      iex> {Processes.runs?(read, 9, "Sat Nov 21 09:01:00 2026"),
      ...>  Processes.runs?(read, 9, "Sat Nov 21 08:00:00 2026"), Processes.runs?(read, 8, "x")}
      {true, false, false}
  """

  alias CodingAgentFramework.{Holder, Shell}

  @type t :: %{
          starts: %{pos_integer => String.t()},
          leaders: %{String.t() => {:ok, Holder.Process.held()} | {:none, String.t()}}
        }

  # $1 ps, then the output files. `-ef` is the shell's own test, so no program runs per process.
  # A process gone between the list and its read is skipped.
  @read ~S"""
  ps=$1; shift
  LC_ALL=C TZ=UTC "$ps" -A -o pid=,lstart= || exit 1
  echo --
  [ $# -eq 0 ] && exit 0
  [ -r /proc/self/stat ] || { echo no-proc; exit 0; }
  for p in /proc/[0-9]*; do
    i=0
    for f; do
      i=$((i + 1))
      if [ "$p/fd/1" -ef "$f" ]; then
        { read -r l < "$p/stat"; } 2>/dev/null && printf '%s %s\n' "$i" "$l"
      fi
    done
  done
  exit 0
  """

  @doc "Reads `procs`' host for the commands that write to `outputs`. `{:unknown, reason}` when it failed."
  @spec read(Holder.Process.t(), [String.t()]) :: {:ok, t} | {:unknown, term}
  def read(%Holder.Process{holder: h, ps: ps}, outputs) do
    args = ["-c", @read, "caf-backgrounds", ps | outputs]

    case Shell.run(h.host, h.sh, args, timeout: h.timeout) do
      {:ok, %{status: 0, output: out}} -> parse(out, outputs)
      other -> {:unknown, {:read, other}}
    end
  end

  @doc "Parses what `read/2`'s shell printed for `outputs`. Pure."
  @spec parse(String.t(), [String.t()]) :: {:ok, t} | {:unknown, term}
  def parse(out, outputs) do
    with [ps, found] <- String.split(out, "--\n", parts: 2),
         starts when map_size(starts) > 0 <- starts(ps) do
      {:ok, %{starts: starts, leaders: leaders(found, outputs, starts)}}
    else
      _ -> {:unknown, {:unreadable, String.slice(out, 0, 200)}}
    end
  end

  @doc "Whether the process `pid` that started at `start` ran at the read."
  @spec runs?(t, pos_integer, String.t()) :: boolean
  def runs?(read, pid, start), do: read.starts[pid] == Holder.Process.normal(start)

  defp starts(ps) do
    for line <- String.split(ps, "\n", trim: true),
        [pid, start] <- [String.split(String.trim(line), ~r/\s+/, parts: 2)],
        {pid, ""} <- [Integer.parse(pid)],
        into: %{},
        do: {pid, Holder.Process.normal(start)}
  end

  defp leaders("no-proc\n", outputs, _starts), do: Map.new(outputs, &{&1, {:none, "no_proc"}})

  defp leaders(found, outputs, starts) do
    by_file = found |> String.split("\n", trim: true) |> Enum.flat_map(&line/1)
    by_file = Enum.group_by(by_file, &elem(&1, 0), &elem(&1, 1))

    for {file, i} <- Enum.with_index(outputs, 1), into: %{} do
      {file, leader(Map.get(by_file, i, []), starts)}
    end
  end

  # A child that made a group of its own keeps the file too, so the command is the leader whose
  # parent has not that file.
  defp leader(procs, starts) do
    pids = Enum.map(procs, & &1.pid)

    case for(%{pid: pid, pgrp: pid, ppid: ppid} <- procs, ppid not in pids, do: pid) do
      [pid] when is_map_key(starts, pid) -> {:ok, %{pid: pid, start: starts[pid]}}
      [_, _ | _] -> {:none, "many"}
      _none -> {:none, "not_found"}
    end
  end

  # `<file> <pid> (<name>) <state> <ppid> <pgrp> …`: the name may hold spaces and parentheses,
  # so the fields are read after its last `)`.
  defp line(line) do
    case Regex.run(~r/^(\d+) (\d+) \(.*\) \S (\d+) (\d+) /, line, capture: :all_but_first) do
      nil ->
        []

      numbers ->
        [file, pid, ppid, pgrp] = Enum.map(numbers, &String.to_integer/1)
        [{file, %{pid: pid, ppid: ppid, pgrp: pgrp}}]
    end
  end
end
