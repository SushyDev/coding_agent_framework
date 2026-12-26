defmodule CodingAgentFramework.Backgrounds.Processes do
  @moduledoc """
  A host's processes, in one read, as the background commands need them (F-888).

  Claude Code runs a background `Bash` command as the leader of a process group of its own, and
  its stdout is the task's own output file (recorded on 2.1.354). So the group leader whose
  file descriptor 1 is that file is the command, with no wrapper and no guess from its text.
  A program that is not a recorded command, such as the framework's own waiter hook, never
  has a task's file there, so it is never taken for one.

  The read is one shell on the host, with a form per system, which the shell picks:

  | | Linux (`:proc`) | macOS (`:no_proc`) |
  |---|---|---|
  | Parent, group, state, start time | `ps` | `ps` |
  | Session | `ps` | Not given: `sid` is nil |
  | The processes whose stdout is a command's output file | `/proc/<pid>/fd/1` | `lsof -d 1` |
  | A tmux or dtach server | `/proc/<pid>/exe`, or its name in `ps` | Its file or its name in `ps` |

  `ps` still lists a process for a moment after it ended, with its old group. `ended` marks one: a
  zombie, and on macOS one whose arguments are only its name in parentheses, such as `(bash)`
  (recorded there). So a live process of the reader's own user that names itself in parentheses is
  taken for ended on macOS. The mark only takes that one pid out of the live ones: `Tree` still
  follows its group and its children, so a stop is never done while another member lives.

  `stopped` marks one that a SIGSTOP or a terminal's stop holds still (state `T`).

  A server is known by its name too, since one that an earlier release's program started runs
  from another file. `clients` are the shells whose script is the framework's `caf-run` file, by
  its path or a link to it. One started by a relative path is not seen as a client. With no `lsof` on
  a host that needs it, each file answers `no_lsof`. `lsof` escapes a path's unusual characters, so a
  command whose output file has one is `not_found` there.

      iex> alias CodingAgentFramework.Backgrounds.Processes
      iex> ps = "  9     7     9     9 Ss   Sat Nov 21 09:01:00 2026\\n" <>
      ...>      " 10     9     9     9 S    Sat Nov 21 09:01:00 2026\\n"
      iex> marks = "client 10\\nout 1 9\\nout 1 10\\n"
      iex> out = "proc\\n" <> ps <> "--\\n" <> marks
      iex> {:ok, read} = Processes.parse(out, ["/t/b1.output", "/t/b2.output"])
      iex> read.leaders
      %{"/t/b1.output" => {:ok, %{pid: 9, start: "Sat Nov 21 09:01:00 2026"}},
        "/t/b2.output" => {:none, "not_found"}}
      iex> {read.procs[10].ppid, read.procs[10].sid, read.clients, read.servers}
      {9, 9, [10], %{}}
      iex> {Processes.runs?(read, 9, "Sat Nov 21 09:01:00 2026"),
      ...>  Processes.runs?(read, 9, "Sat Nov 21 08:00:00 2026"), Processes.runs?(read, 8, "x")}
      {true, false, false}
  """

  alias CodingAgentFramework.{Holder, Shell}

  @type proc :: %{
          pid: pos_integer,
          ppid: non_neg_integer,
          pgid: non_neg_integer,
          sid: non_neg_integer | nil,
          ended: boolean,
          stopped: boolean,
          start: String.t()
        }
  @type t :: %{
          form: :proc | :no_proc,
          procs: %{pos_integer => proc},
          leaders: %{String.t() => {:ok, Holder.Process.held()} | {:none, String.t()}},
          clients: [pos_integer],
          servers: %{pos_integer => :tmux | :dtach}
        }

  # $1 ps, $2 the caf-run file, $3 tmux, $4 dtach, $5 lsof (all but ps may be empty), then the
  # output files. `-ef` is the shell's own test, so no program runs per process, and a file named
  # through a link is the same file. A command line is only compared: no more than a pid is printed.
  # `ps -x` lists the reader's own processes: another user's may hide its arguments while it runs.
  # `lsof` always prints the pid. It exits 1 when one file is missing or has no process, so its
  # status says nothing.
  @read ~S"""
  ps=$1 run=$2 tmux=$3 dtach=$4 lsof=$5; shift 5
  if [ -r /proc/self/stat ]; then proc=1 f=pid=,ppid=,pgid=,sid=,stat=,lstart=; echo proc
  else proc= f=pid=,ppid=,pgid=,stat=,lstart=; echo no-proc; fi
  LC_ALL=C TZ=UTC "$ps" -A -o "$f" || exit 1
  echo --
  [ -z "$run" ] || "$ps" -A -ww -o pid=,args= | while read -r p i s; do
    case ${i##*/} in sh|bash|dash|zsh|ksh) ;; *) continue ;; esac
    case $s in
      "$run"|"$run "*) echo "client $p" ;;
      /*) [ "${s%% *}" -ef "$run" ] && echo "client $p" ;;
    esac
  done
  "$ps" -A -o pid=,comm= | while read -r p c; do
    case ${c##*/} in
      tmux|tmux:*) echo "tmux $p"; continue ;;
      dtach) echo "dtach $p"; continue ;;
    esac
    [ -n "$proc" ] || case $c in /*)
      if [ "$c" -ef "$tmux" ]; then echo "tmux $p"
      elif [ "$c" -ef "$dtach" ]; then echo "dtach $p"; fi ;;
    esac
  done
  if [ -z "$proc" ]; then
    "$ps" -x -ww -o pid=,args= | while read -r p a; do
      case $a in \(*\)) echo "ended $p" ;; esac
    done
    [ $# -gt 0 ] || exit 0
    [ -x "$lsof" ] || { echo no-lsof; exit 0; }
    "$lsof" -w -a -d 1 -Fn -- "$@" 2>/dev/null | while read -r l; do
      case $l in
        p*) p=${l#p} ;;
        n*) i=0; for f; do i=$((i + 1)); [ "${l#n}" -ef "$f" ] && echo "out $i $p"; done ;;
      esac
    done
    exit 0
  fi
  for p in /proc/[0-9]*; do
    if [ "$p/exe" -ef "$tmux" ]; then echo "tmux ${p##*/}"
    elif [ "$p/exe" -ef "$dtach" ]; then echo "dtach ${p##*/}"; fi
    i=0
    for f; do
      i=$((i + 1))
      [ "$p/fd/1" -ef "$f" ] && echo "out $i ${p##*/}"
    done
  done
  exit 0
  """

  @doc """
  Reads `procs`' host, with the leaders of the commands that write to `outputs`. `files` names the
  host's `caf_run:` file and its `tmux:` and `lsof:` programs; one left out is not used.
  Answers `{:ok, read}`, or `{:unknown, reason}` when it failed.
  """
  @spec read(Holder.Process.t(), [String.t()], map) :: {:ok, t} | {:unknown, term}
  def read(%Holder.Process{holder: h, ps: ps}, outputs, files \\ %{}) do
    named = [files[:caf_run] || "", files[:tmux] || "", h.dtach, files[:lsof] || ""]
    args = ["-c", @read, "caf-backgrounds", ps] ++ named ++ outputs

    case Shell.run(h.host, h.sh, args, timeout: h.timeout) do
      {:ok, %{status: 0, output: out}} -> parse(out, outputs)
      other -> {:unknown, {:read, other}}
    end
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # `ps` exits 1 when none of the pids runs.
  @args ~S"""
  LC_ALL=C TZ=UTC "$1" -ww -o pid=,lstart=,args= -p "$2"; [ $? -le 1 ]
  """

  @doc """
  The arguments of each of `held` that still runs with its start time, as `ps` prints them in the C
  locale: `{:ok, %{pid => args}}`, or `{:unknown, reason}`. Nothing the framework decides reads them.
  """
  @spec args(Holder.Process.t(), [Holder.Process.held(), ...]) ::
          {:ok, %{pos_integer => String.t()}} | {:unknown, term}
  def args(%Holder.Process{holder: h, ps: ps}, held) do
    pids = Enum.map_join(held, ",", & &1.pid)

    case Shell.run(h.host, h.sh, ["-c", @args, "caf-backgrounds", ps, pids], timeout: h.timeout) do
      {:ok, %{status: 0, output: out}} -> {:ok, parse_args(out, held)}
      other -> {:unknown, {:args, other}}
    end
  end

  @doc """
  Parses what `args/2`'s `ps` printed for `held`. Pure.

      iex> alias CodingAgentFramework.Backgrounds.Processes
      iex> held = [%{pid: 9, start: "Sat Nov 21 09:01:00 2026"}, %{pid: 10, start: "t"}]
      iex> Processes.parse_args("  9 Sat Nov 21 09:01:00 2026 sh  -c x\\n 10 Sat Nov 21 09:01:00 2026 y\\n", held)
      %{9 => "sh  -c x"}
  """
  @spec parse_args(String.t(), [Holder.Process.held()]) :: %{pos_integer => String.t()}
  def parse_args(out, held) do
    for line <- String.split(out, "\n", trim: true),
        [pid, d, m, day, time, year, args] <- [String.split(line, ~r/\s+/, parts: 7, trim: true)],
        %{pid: number, start: start} <- held,
        pid == Integer.to_string(number) and start == Enum.join([d, m, day, time, year], " "),
        into: %{},
        do: {number, args}
  end

  @doc """
  When a process started, in ms, from its start time as `ps` prints it in UTC, or nil for no such
  text.

      iex> CodingAgentFramework.Backgrounds.Processes.started_ms("Sat Nov 21 09:01:00 2026")
      1_795_251_660_000
      iex> CodingAgentFramework.Backgrounds.Processes.started_ms("none")
      nil
  """
  @spec started_ms(String.t()) :: integer | nil
  def started_ms(start) do
    with [_weekday, month, day, time, year] <- String.split(start),
         month when is_integer(month) <- Enum.find_index(@months, &(&1 == month)),
         day = String.pad_leading(day, 2, "0"),
         month = String.pad_leading("#{month + 1}", 2, "0"),
         {:ok, at, 0} <- DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}Z") do
      DateTime.to_unix(at, :millisecond)
    else
      _ -> nil
    end
  end

  @doc "Parses what `read/3`'s shell printed for `outputs`. Pure."
  @spec parse(String.t(), [String.t()]) :: {:ok, t} | {:unknown, term}
  def parse(out, outputs) do
    with [ps, marks] <- String.split(out, "--\n", parts: 2),
         [form, ps] when form in ~w(proc no-proc) <- String.split(ps, "\n", parts: 2),
         form = if(form == "proc", do: :proc, else: :no_proc),
         procs when map_size(procs) > 0 <- procs(ps, form) do
      marks =
        marks |> String.split("\n", trim: true) |> Enum.map(&String.split(&1, " ", parts: 2))

      servers = %{"tmux" => :tmux, "dtach" => :dtach}
      number = &String.to_integer/1
      ended = for ["ended", pid] <- marks, do: number.(pid)
      procs = Map.new(procs, fn {pid, p} -> {pid, %{p | ended: p.ended or pid in ended}} end)

      {:ok,
       %{
         form: form,
         procs: procs,
         leaders: leaders(marks, outputs, procs),
         clients: for(["client", pid] <- marks, do: number.(pid)),
         servers: for([k, pid] <- marks, kind = servers[k], into: %{}, do: {number.(pid), kind})
       }}
    else
      _ -> {:unknown, {:unreadable, String.slice(out, 0, 200)}}
    end
  end

  @doc "Whether the process `pid` that started at `start` ran at the read."
  @spec runs?(t, pos_integer, String.t()) :: boolean
  def runs?(read, pid, start) do
    start = Holder.Process.normal(start)
    match?(%{ended: false, start: ^start}, read.procs[pid])
  end

  @doc """
  When the host itself started, as its first process says, or nil when that was not listed. A
  pid stored before then says nothing now.
  """
  @spec boot(t | map) :: String.t() | nil
  def boot(read), do: read.procs[1][:start]

  defp procs(ps, form) do
    ids = if form == :proc, do: 4, else: 3

    for line <- String.split(ps, "\n", trim: true),
        {numbers, [stat | start]} when start != [] <- [Enum.split(String.split(line), ids)],
        [pid, ppid, pgid | sid] <- [Enum.map(numbers, &String.to_integer/1)],
        into: %{} do
      proc = %{pid: pid, ppid: ppid, pgid: pgid, sid: List.first(sid)}
      state = %{ended: stat =~ ~r/^Z/, stopped: stat =~ ~r/^T/, start: Enum.join(start, " ")}
      {pid, Map.merge(proc, state)}
    end
  end

  defp leaders(marks, outputs, procs) do
    found = for ["out", at] <- marks, do: at |> String.split() |> Enum.map(&String.to_integer/1)
    by_file = Enum.group_by(found, &hd/1, &List.last/1)

    for {file, i} <- Enum.with_index(outputs, 1), into: %{} do
      none = if ["no-lsof"] in marks, do: "no_lsof", else: "not_found"
      {file, leader(Map.get(by_file, i, []), procs, none)}
    end
  end

  # A child that made a group of its own keeps the file too, so the command is the leader whose
  # parent has not that file. One that started after `ps` listed the host is found by the next read.
  defp leader(pids, procs, none) do
    leads =
      for pid <- pids,
          %{pgid: ^pid, ppid: ppid, ended: false} = proc <- [procs[pid]],
          ppid not in pids,
          do: Map.take(proc, [:pid, :start])

    case leads do
      [held] -> {:ok, held}
      [] -> {:none, none}
      _more -> {:none, "many"}
    end
  end
end
