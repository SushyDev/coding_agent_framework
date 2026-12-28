defmodule CodingAgentFramework.Own do
  @moduledoc """
  What an agent may stop of its own (F-697, `docs/design.md`'s `kill_own`; `model/tla/KillOwn.tla`).
  A pure module: the MCP's `kill_own` tool proves a target the caller's with `prove/3`, writes
  its act, then signals it with `signal/3`.

  **A pid is the caller's** only when the framework can prove it, on this host's `/proc`:

  - it is in the caller's scope unit (`Holder.unit/2`, `.scope`), read as the unit's
    `ControlGroup` and that group's `cgroup.procs`, or in the scope of a run of the caller's that
    holds a lease (`Holder.run_unit/3`, F-1004), a group beside it;
  - its start time, field 22 of `/proc/<pid>/stat` in clock ticks, reads the same before and
    after that read, so the member read is the process proved;
  - it is not the caller's own program (its record's pid, `<holder dir>/<name>.pid`), nor any
    ancestor of it (the record's wrapper, dtach), nor a framework shell (a `sh -c` whose `$0`
    starts `caf-`, as the hooks and the stream's wrapper are) or anything under one: those are
    refused `:self`.

  A pid in no such scope is refused `:not_own`, another agent's among them, and so is a pid
  whose start time changed: a reused pid is never taken. Nothing is found by its name.

  **A run** is the caller's when the framework proved it so at the run's first ask (F-879,
  `model/tla/RunOwner.tla`): `owner/2` reads which agent's scope holds the wrapper's process,
  and then its start time, and the run's row (`:runs`) and job rows keep that agent as `owner`.
  A job started by key is its `starter`'s. The agent typed on the wrapper's line and the name of
  the copy it runs in prove nothing. The run's cancel is written on its row first, so it holds
  through a restart and no rerun follows it; then `Jobs.cancel/2` ends each job on its host. A
  run whose wrapper is gone is ended the same way. A run on the workstation is a process in the
  caller's scope, killed by its pid.

  **The signal** (`signal/3`) is `:term` or `:kill`, never raised on its own. The start time and
  the scope are read again in the same shell that sends it, so a pid that changed hands, or went
  to another scope, since the proof is refused `:not_own` with nothing sent. The answer says whether
  the process is gone, read from `/proc` until `wait:` ms pass (a zombie is gone: it never runs
  again).

  **Hosts.** Only a host whose `scope` is `:systemd_user` has a cgroup per agent; on any other
  (macOS, or `scope: :none`) every call is refused `:unsupported`. A process group is no proof
  there: any process may start one of its own.

      {:ok, own} = Own.new(holder)
      {:ok, proof} = Own.prove(own, "app-fix", {:pid, 4242})
      Own.signal(own, proof, :term)
      #=> {:ok, %{pid: 4242, signal: :term, sent: true, gone: true}}
  """

  alias CodingAgentFramework.{Holder, Shell}

  @enforce_keys [:holder]
  defstruct [
    :holder,
    :control_group,
    :jobs,
    :runs,
    proc: "/proc",
    cgroups: "/sys/fs/cgroup",
    wait: 2_000
  ]

  @type t :: %__MODULE__{
          holder: Holder.t(),
          control_group:
            (String.t() -> {:ok, String.t()} | {:refused, term} | {:unknown, term})
            | nil,
          jobs: {module, GenServer.server()} | nil,
          runs: {module, GenServer.server()} | nil,
          proc: String.t(),
          cgroups: String.t(),
          wait: non_neg_integer
        }
  @type target :: {:pid, pos_integer} | {:run, String.t()}
  @type proof :: map

  @signals %{term: "TERM", kill: "KILL"}
  # How far a parent chain is walked: deeper than any agent's tree, short of a loop.
  @depth 64
  # The pause between reads of a signaled process's `/proc` entry, within its wait.
  @round 10
  # What an act keeps of a command line.
  @words 32
  @word 256

  # $1 the proc root, $2 the pid, $3 its start in ticks, $4 the scope's cgroup.procs, $5 the
  # signal. The proof read again and the signal in one process: a pid that changed hands, or
  # left the scope, is told apart from one that is gone.
  @signal ~S"""
  d=$1 p=$2 t=$3 f=$4 s=$5
  { read -r l < "$d/$p/stat"; } 2>/dev/null || { echo gone; exit 0; }
  set -- ${l##*)}
  shift 19
  [ "$1" = "$t" ] || { echo moved; exit 0; }
  m=
  { while read -r q; do [ "$q" = "$p" ] && { m=1; break; }; done < "$f"; } 2>/dev/null
  [ -n "$m" ] || { echo moved; exit 0; }
  out=$(kill -"$s" "$p" 2>&1) && { echo sent; exit 0; }
  { read -r l < "$d/$p/stat"; } 2>/dev/null || { echo gone; exit 0; }
  printf '%s\n' "$out"; exit 1
  """

  @doc """
  The checker for `holder`'s agents. Options: `:jobs` (`{CodingAgentFramework.Jobs, pid}`, for
  a run by id; without it a run is refused `:no_jobs`), `:runs` (`{CodingAgentFramework.Runs.Follow,
  pid}`, whose rows hold a run's owner and its cancel; without it the job rows alone say), `:wait` (ms a signal's answer waits for
  the process to be gone, 2 000 by default), `:proc` and `:cgroups` (the roots read, `/proc`
  and `/sys/fs/cgroup`), and `:control_group`, a function of a unit's name that answers its
  cgroup's path (`{:ok, "/user.slice/…/caf-….scope"}`), `{:refused, :no_scope}` for a unit not
  loaded, or `{:unknown, reason}`. By default it is `systemctl --user show` of the unit, the
  `systemctl` beside the holder's `systemd-run` (`:systemctl`, a list of words, names another
  command). Nothing runs.

      iex> host = CodingAgentFramework.Host.local("box", "/run/bin/kill")
      iex> paths = %{dtach: "/d", sh: "/s", env: "/e", rm: "/r"}
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, paths)
      iex> {:ok, holder} = CodingAgentFramework.Holder.new(programs, "/tmp/agents")
      iex> {:ok, own} = CodingAgentFramework.Own.new(holder)
      iex> CodingAgentFramework.Own.prove(own, "app-fix", {:pid, 4242})
      {:refused, :unsupported}
  """
  @spec new(Holder.t(), keyword) :: {:ok, t}
  def new(%Holder{} = holder, opts \\ []) do
    reader = Keyword.get_lazy(opts, :control_group, fn -> systemctl(holder, opts) end)
    fields = Keyword.take(opts, [:jobs, :runs, :proc, :cgroups, :wait])
    {:ok, struct!(__MODULE__, [holder: holder, control_group: reader] ++ fields)}
  end

  defp systemctl(%Holder{host: %{scope: :systemd_user}, systemd_run: run} = h, opts)
       when is_binary(run) do
    [program | words] = Keyword.get(opts, :systemctl, [Path.join(Path.dirname(run), "systemctl")])
    fn unit -> control_group(h, program, words, unit) end
  end

  defp systemctl(_holder, _opts), do: nil

  defp control_group(h, program, words, unit) do
    args = words ++ ["--user", "show", "--property=ControlGroup", "--value", unit <> ".scope"]

    case Shell.run(h.host, program, args, timeout: h.timeout) do
      {:ok, %{status: 0, output: "/" <> _ = out}} -> {:ok, String.trim(out)}
      {:ok, %{status: 0, output: out}} when out in ["", "\n"] -> {:refused, :no_scope}
      other -> {:unknown, {:control_group, other}}
    end
  end

  @doc """
  Proves `target` the caller's, as the module's doc says. Answers `{:ok, proof}`: for a pid,
  `%{pid, start, cgroup, args, cwd}` (`args` its command line, `cwd` its directory, for the act's
  record); for a run, `%{run, jobs, row}`, the ids of its jobs and whether it has a row in
  `:runs`. Refused `:unsupported`, `:no_scope` (the caller has no scope unit loaded),
  `:no_process`, `:not_own`, `:self`, `:no_record` (the caller's program has no record to tell
  it by), `:no_jobs`, `:no_owner` (a run nobody was proven to own) or `{:no_run, id}`;
  `{:unknown, reason}` for a read that failed, `{:unknown, :owner}` when the owner's own did.
  """
  @spec prove(t, String.t(), target) :: {:ok, proof} | {:refused, term} | {:unknown, term}
  def prove(%__MODULE__{control_group: nil}, _caller, {:pid, _}), do: {:refused, :unsupported}

  def prove(%__MODULE__{} = own, caller, {:pid, pid}) when is_integer(pid) and pid > 1 do
    with {:ok, cgroup} <- own.control_group.(Holder.unit(own.holder, caller)),
         {:ok, %{start: start}} <- stat(own.proc, pid),
         {:ok, cgroup} <- holding(own, caller, cgroup, pid),
         :ok <- same(own.proc, pid, start),
         :ok <- not_self(own, caller, pid) do
      {:ok,
       %{
         pid: pid,
         start: start,
         cgroup: cgroup,
         args: args(own.proc, pid),
         cwd: cwd(own.proc, pid)
       }}
    end
  end

  def prove(%__MODULE__{jobs: nil}, _caller, {:run, _}), do: {:refused, :no_jobs}

  def prove(%__MODULE__{jobs: {mod, server}} = own, caller, {:run, id}) when is_binary(id) do
    with {:ok, row} <- run_row(own.runs, id),
         {:ok, rows} <- run_rows(mod, server, id),
         true <- row != nil or rows != [] or {:refused, {:no_run, id}},
         :ok <- owned(if(row, do: [row.owner], else: Enum.map(rows, &job_owner/1)), caller) do
      # A rerun's job is not under its run's id in `Jobs`: the run's row names it.
      ids = if(row, do: List.wrap(row.job), else: []) ++ Enum.map(rows, & &1.id)
      {:ok, %{run: id, jobs: ids |> Enum.uniq() |> Enum.sort(), row: row != nil}}
    end
  end

  def prove(_own, _caller, _target), do: {:refused, {:bad, :target}}

  @doc """
  The agent whose scope holds the process `key` names, `"<pid> <start time>"` with `ps`' start
  time, as `Runs.ask/1`'s holder is: `{:ok, agent}`. The scope is read first and the start time
  after it (`RunOwner.tla`'s `Look` and `Store`), so a pid another process took since names
  nobody. `{:refused, :no_owner}` for a process in no agent's scope, for one that is gone, and
  on a host with no scopes; `{:unknown, reason}` for a read that failed, or a start time that is
  not the one read.

      iex> host = CodingAgentFramework.Host.local("box", "/run/bin/kill")
      iex> paths = %{dtach: "/d", sh: "/s", env: "/e", rm: "/r"}
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, paths)
      iex> {:ok, holder} = CodingAgentFramework.Holder.new(programs, "/tmp/agents")
      iex> {:ok, own} = CodingAgentFramework.Own.new(holder)
      iex> CodingAgentFramework.Own.owner(own, "4242 Thu Nov 19 01:00:00 2026")
      {:refused, :no_owner}
  """
  @spec owner(t, String.t()) :: {:ok, String.t()} | {:refused, :no_owner} | {:unknown, term}
  def owner(%__MODULE__{control_group: nil}, _key), do: {:refused, :no_owner}

  def owner(%__MODULE__{} = own, key) do
    with [pid, start] <- String.split(key, " ", parts: 2),
         {pid, ""} when pid > 1 <- Integer.parse(pid),
         {:ok, agent} <- agent(own, pid) do
      case Holder.Process.proc_liveness(own.proc, pid, start) do
        :live -> {:ok, agent}
        :gone -> {:refused, :no_owner}
        :unknown -> {:unknown, :start}
      end
    else
      {:refused, why} -> {:refused, why}
      {:unknown, why} -> {:unknown, why}
      _ -> {:unknown, {:bad_key, key}}
    end
  end

  # The unit of this holder in the process's cgroup path names its agent (`Holder.unit/2`), a
  # run's own unit too (`Holder.run_unit/3`).
  defp agent(own, pid) do
    case File.read(Path.join([own.proc, Integer.to_string(pid), "cgroup"])) do
      {:ok, text} ->
        unit = Regex.escape(Holder.unit(own.holder, ""))

        case Regex.run(
               ~r/\/#{unit}([A-Za-z0-9_-]+)(?:\.run-[A-Za-z0-9_-]+)?\.scope(?:\/|$)/m,
               text
             ) do
          [_, agent] -> {:ok, agent}
          nil -> {:refused, :no_owner}
        end

      {:error, reason} when reason in [:enoent, :esrch] ->
        {:refused, :no_owner}

      {:error, reason} ->
        {:unknown, {:cgroup, reason}}
    end
  end

  @doc """
  Sends `signal` (`:term` or `:kill`) to what `proof` names. A pid's answer: `{:ok, %{pid,
  signal, sent, gone}}`, `sent: false` when it was gone before the signal; `{:refused,
  :not_own}` when its start time or its scope changed since the proof, with nothing sent; or
  `{:unknown, reason}`. A run's: `{:ok, %{run, ended}}`, each job's `Jobs.cancel/2` answer, or
  `{:unknown, %{run, ended}}` when any was not `{:ok, _}`. A run with a row (`:runs`) has its
  cancel written there first, and `kept: true` says so: `Runs.Follow` asks it again until the
  run ends, so a job's unknown answer leaves the whole `:ok`. A cancel its row did not take is
  that refusal or unknown, with no job asked. A run takes `:term` alone (`{:refused, {:bad,
  :signal}}` else): `Jobs` ends a job on its host, TERM then KILL at its own grace.
  """
  @spec signal(t, proof, :term | :kill) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def signal(%__MODULE__{holder: h} = own, %{pid: pid, start: start, cgroup: cgroup}, signal)
      when is_map_key(@signals, signal) do
    procs = procs_path(own, cgroup)

    args = [
      "-c",
      @signal,
      "caf-kill-own",
      own.proc,
      "#{pid}",
      "#{start}",
      procs,
      @signals[signal]
    ]

    answer = %{pid: pid, signal: signal}

    case Shell.run(h.host, h.sh, args, timeout: h.timeout) do
      {:ok, %{status: 0, output: "sent\n"}} ->
        deadline = System.monotonic_time(:millisecond) + own.wait
        {:ok, Map.merge(answer, %{sent: true, gone: gone_by(own.proc, pid, start, deadline)})}

      {:ok, %{status: 0, output: "gone\n"}} ->
        {:ok, Map.merge(answer, %{sent: false, gone: true})}

      {:ok, %{status: 0, output: "moved\n"}} ->
        {:refused, :not_own}

      other ->
        {:unknown, {:signal, other}}
    end
  end

  def signal(%__MODULE__{runs: {follow, pid}} = own, %{run: run, jobs: jobs, row: true}, :term) do
    # `KeptCancel.tla`'s row write: before any job is ended, so no rerun follows it. An ended
    # row's job may still run (`not_stopped`), so its jobs are asked too.
    with {:ok, _kept_or_ended, _row} <- follow.cancel(pid, run, :owner) do
      {:ok, %{run: run, kept: true, ended: cancel(own.jobs, jobs)}}
    end
  end

  def signal(%__MODULE__{} = own, %{run: run, jobs: jobs}, :term) do
    ended = cancel(own.jobs, jobs)
    all_ok? = Enum.all?(ended, fn {_job, answer} -> match?({:ok, _}, answer) end)
    if all_ok?, do: {:ok, %{run: run, ended: ended}}, else: {:unknown, %{run: run, ended: ended}}
  end

  def signal(_own, _proof, _signal), do: {:refused, {:bad, :signal}}

  defp cancel({mod, server}, jobs), do: Map.new(jobs, &{&1, mod.cancel(server, &1)})

  # The run's own row, or nil for a job by its id and a run nothing follows.
  defp run_row(nil, _id), do: {:ok, nil}

  defp run_row({mod, server}, id) do
    case mod.row(server, id) do
      {:refused, {:no_run, _}} -> {:ok, nil}
      other -> other
    end
  end

  defp job_owner(row), do: row[:starter] || row[:owner]

  # `-` and nil say nobody was proven, and `?` that it was not read (`Runs.Table`).
  defp owned(owners, caller) do
    cond do
      Enum.all?(owners, &(&1 == caller)) -> :ok
      Enum.any?(owners, &(&1 not in [nil, "-", "?", caller])) -> {:refused, :not_own}
      "?" in owners -> {:unknown, :owner}
      true -> {:refused, :no_owner}
    end
  end

  # A run's rows: the row of that id, if any, and every job of the run by that id.
  defp run_rows(mod, server, id) do
    with own when is_list(own) <- one_row(mod.row(server, id)),
         rows when is_list(rows) <- mod.of_run(server, id) do
      {:ok, Enum.uniq_by(own ++ rows, & &1.id)}
    end
  end

  defp one_row({:ok, row}), do: [row]
  defp one_row({:refused, {:no_job, _}}), do: []
  defp one_row(other), do: other

  # The group that holds `pid`: the caller's own, or that of a run of the caller's, which systemd
  # makes beside it.
  defp holding(own, caller, cgroup, pid) do
    with {:refused, :not_own} <- member(own, cgroup, pid),
         {:ok, runs} <- run_groups(own, caller, Path.dirname(cgroup)) do
      Enum.reduce_while(runs, {:refused, :not_own}, fn run, none ->
        case member(own, run, pid) do
          {:refused, :not_own} -> {:cont, none}
          found_or_unread -> {:halt, found_or_unread}
        end
      end)
    end
  end

  defp run_groups(own, caller, slice) do
    case File.ls(Path.join(own.cgroups, slice)) do
      {:ok, names} ->
        run = Holder.run_unit(own.holder, caller, "")

        {:ok,
         for(
           name <- names,
           String.starts_with?(name, run) and String.ends_with?(name, ".scope"),
           do: Path.join(slice, name)
         )}

      {:error, reason} ->
        {:unknown, {:cgroup, reason}}
    end
  end

  defp member(own, cgroup, pid) do
    case File.read(procs_path(own, cgroup)) do
      {:ok, text} ->
        if Integer.to_string(pid) in String.split(text),
          do: {:ok, cgroup},
          else: {:refused, :not_own}

      # A scope that ended has no group left: nothing in it is anyone's.
      {:error, :enoent} ->
        {:refused, :not_own}

      {:error, reason} ->
        {:unknown, {:cgroup, reason}}
    end
  end

  defp procs_path(own, cgroup), do: Path.join([own.cgroups, cgroup, "cgroup.procs"])

  defp same(proc, pid, start) do
    case stat(proc, pid) do
      {:ok, %{start: ^start}} -> :ok
      {:ok, _other} -> {:refused, :not_own}
      other -> other
    end
  end

  defp not_self(own, caller, pid) do
    with {:ok, program} <- record(own.holder, caller) do
      cond do
        pid in chain(own.proc, program, nil) -> {:refused, :self}
        Enum.any?(chain(own.proc, pid, program), &framework?(own.proc, &1)) -> {:refused, :self}
        true -> :ok
      end
    end
  end

  # The caller's program, by the record its hold wrote (`Holder.Process`): `<pid> <start>`.
  defp record(holder, caller) do
    with {:ok, text} <- File.read(Path.join(holder.dir, caller <> ".pid")),
         [pid | _] <- String.split(text),
         {pid, ""} <- Integer.parse(pid) do
      {:ok, pid}
    else
      _ -> {:refused, :no_record}
    end
  end

  # `pid` and its parents, up to `stop` (not included), init, or `@depth`.
  defp chain(proc, pid, stop), do: chain(proc, pid, stop, @depth, [])

  defp chain(_proc, pid, stop, depth, acc) when pid == stop or pid <= 1 or depth == 0,
    do: Enum.reverse(acc)

  defp chain(proc, pid, stop, depth, acc) do
    case stat(proc, pid) do
      {:ok, %{ppid: ppid}} -> chain(proc, ppid, stop, depth - 1, [pid | acc])
      _ -> Enum.reverse([pid | acc])
    end
  end

  # A framework shell names itself `caf-…` as its `$0`: a hook's, the stream's wrapper's.
  defp framework?(proc, pid) do
    match?([_, "-c", _, "caf-" <> _ | _], cmdline(proc, pid))
  end

  defp cmdline(proc, pid) do
    case File.read(Path.join([proc, Integer.to_string(pid), "cmdline"])) do
      {:ok, text} -> text |> String.split(<<0>>) |> drop_last_empty()
      _ -> []
    end
  end

  defp drop_last_empty(words) do
    if List.last(words) == "", do: Enum.drop(words, -1), else: words
  end

  defp args(proc, pid) do
    proc |> cmdline(pid) |> Enum.take(@words) |> Enum.map(&String.slice(&1, 0, @word))
  end

  defp cwd(proc, pid) do
    case File.read_link(Path.join([proc, Integer.to_string(pid), "cwd"])) do
      {:ok, path} -> path
      _ -> nil
    end
  end

  # Fields are counted from after the name's last `)`: the state, the parent, …, the start (22).
  defp stat(proc, pid) do
    with {:ok, line} <- File.read(Path.join([proc, Integer.to_string(pid), "stat"])),
         [_, rest] <- Regex.run(~r/\)([^)]*)\z/s, String.trim_trailing(line)),
         [state, ppid | _] = fields when length(fields) >= 20 <- String.split(rest),
         {ppid, ""} <- Integer.parse(ppid),
         {start, ""} <- Integer.parse(Enum.at(fields, 19)) do
      {:ok, %{state: state, ppid: ppid, start: start}}
    else
      {:error, :enoent} -> {:refused, :no_process}
      other -> {:unknown, {:stat, other}}
    end
  end

  # Gone: no entry, another process at the pid, or a zombie, which never runs again.
  defp gone_by(proc, pid, start, deadline) do
    case stat(proc, pid) do
      {:ok, %{start: ^start, state: state}} when state not in ["Z", "X"] ->
        again(proc, pid, start, deadline)

      # A read that failed says nothing: it is read again until the deadline.
      {:unknown, _} ->
        again(proc, pid, start, deadline)

      _gone ->
        true
    end
  end

  defp again(proc, pid, start, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      false
    else
      Process.sleep(@round)
      gone_by(proc, pid, start, deadline)
    end
  end
end
