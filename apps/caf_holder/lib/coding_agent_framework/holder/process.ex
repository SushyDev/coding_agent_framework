defmodule CodingAgentFramework.Holder.Process do
  @moduledoc """
  A held program's record, read and ended by it alone (`docs/design.md`, "The parts";
  `model/tla/Start.tla`'s `Held`, `Signal` and `Kill`).

  **The record** is the program's pid, its start time as `LC_ALL=C TZ=UTC ps -o lstart=` prints
  it, and its socket. `hold/4` holds the program under a wrapper that writes `<pid> <start>` to
  `<dir>/<name>.pid` before it execs the program, so the pid stays the program's, and every hold
  has a record: dtach itself reports no pid. A hold first removes the record an earlier hold of
  the name left, only while that socket is not live. A start time compares with its runs of
  spaces made one (`normal/1`), since `ps` pads a day of one digit and a shell's word splitting
  does not keep that. The record's second line names the host's boot (`group_sh/0`): the kernel's
  boot id on Linux, the start time of pid 1 elsewhere.

  **A reading** (`read/3`) of several names runs in one shell on the host: each socket's state
  (`:live`, `:stale`, `:absent`), then its record and whether that pid still runs with that
  start time (`:live`, `:replaced` when the pid is another program's now, `:gone`, `:none` with
  no record). A program is **dead** (`dead?/1`) when its process is not live and its socket is
  absent or stale; a read that failed is neither. `await_dead/3` waits for that on the host, in
  one shell, and `push/5` writes input to the program's terminal only while the record's process
  is the held one.

  **Its group.** A program killed alone can leave processes of its group running, such as a
  job's command that ignores the terminal's hang-up. A reading with `group: true` says so, and
  its program is dead only once nothing of its group runs (F-921, `model/tla/LostJob.tla`'s
  `Orphan`). It is for a caller whose program is its whole group, as a job or a service is. A
  session's children may outlive it, so `Sessions` reads the program alone.

  **An end** (`end_held/4`) sends TERM, waits until the program is dead, and sends KILL at its
  deadline. Each signal reaches only the process that still has the record's pid and start
  time, or the group it left when it is ended with `group: true` (F-1048): the check and the
  signal run in one shell, so a pid another program took is never signaled. A process is never
  found by its name. `Sessions`' stop sends one TERM (`signal/4`);
  `Recoveries`, `Services` and the forward end a program with `end_held/4`.

  **A scope** an ended program's children keep loaded is stopped by `settle_scope/3`, only when
  the record's process is provably gone (F-695, `model/tla/Scope.tla`).

      iex> CodingAgentFramework.Holder.Process.normal(" Sat Nov  7 09:00:00 2026\\n")
      "Sat Nov 7 09:00:00 2026"
      iex> CodingAgentFramework.Holder.Process.dead?(%{socket: :stale, process: :gone})
      true
      iex> CodingAgentFramework.Holder.Process.dead?(%{socket: :absent, process: :live})
      false
  """

  alias CodingAgentFramework.{Holder, Host, Programs, Shell}

  @enforce_keys [:holder, :ps, :kill, :sleep]
  defstruct [:holder, :ps, :kill, :sleep, :nice]

  @type t :: %__MODULE__{
          holder: Holder.t(),
          ps: String.t(),
          kill: String.t(),
          sleep: String.t(),
          nice: String.t() | nil
        }
  @type held :: %{pid: pos_integer, start: String.t()}
  @type process :: :live | :replaced | :gone | :none | :unknown
  @typedoc """
  What runs of a gone program's group: `:unread` when it was not asked for, or not read since the
  process or the socket already decides; `:unrecorded` when the record names no boot, as an older
  hold's.
  """
  @type group :: :live | :gone | :unrecorded | :unread | :unknown
  @type reading :: %{
          name: String.t(),
          socket: Holder.state() | :unknown,
          record: held | nil,
          process: process,
          group: group
        }

  # `caf_boot_id <ps>` prints what tells this boot of the host from another. Linux's `ps` adds a
  # start to a boot time that a clock step moves, so its boot id is read there; macOS keeps the
  # start of pid 1 as it was written.
  @boot_sh ~S"""
  caf_boot_id() {
    if [ -r /proc/sys/kernel/random/boot_id ]; then
      read -r caf_i < /proc/sys/kernel/random/boot_id && echo "$caf_i"
    else
      caf_i=$(LC_ALL=C TZ=UTC "$1" -o lstart= -p 1 2>/dev/null) && echo $caf_i
    fi
  }
  """
  # `caf_start <ps> <pid>` prints the pid's start time, or `gone`. `ps` ends with 1 and no text
  # for a pid that is not there. Any other end, such as a `ps` that was killed, is no answer: it
  # is printed, and 1 returned (F-1048).
  @start_sh ~S"""
  caf_start() {
    caf_t=$(LC_ALL=C TZ=UTC "$1" -o lstart= -p "$2" 2>&1); caf_x=$?
    if [ "$caf_x" = 0 ]; then echo $caf_t
    elif [ "$caf_x$caf_t" = 1 ]; then echo gone
    else printf 'ps ended with %s: %s\n' "$caf_x" "$caf_t"; return 1; fi
  }
  """
  # `caf_group <ps> <kill> <pid> <record>` is asked once `ps` no longer lists the pid. The kernel
  # gives no new process a number that a group still has, so a group with that number and no
  # leader is the record's own in the same boot. `kill -0` asks the kernel for the whole group at
  # once, and `ps`, which reads one process after another, only which members are zombies. A
  # group that `kill` finds and `ps` does not is a failed read, not an empty group.
  # The list is read to its end: a reader that stops has the shell report a broken pipe in the answer (F-1039).
  @group_sh @boot_sh <>
              @start_sh <>
              ~S"""
              caf_group() {
                caf_r= caf_b= caf_k=
                { read -r caf_r; read -r caf_b; } 2>/dev/null < "$4"
                [ -n "$caf_r" ] || { echo failed; return; }
                [ -n "$caf_b" ] || { echo old; return; }
                caf_n=$(caf_boot_id "$1")
                [ -n "$caf_n" ] || { echo failed; return; }
                [ "$caf_n" = "$caf_b" ] || { echo gone; return; }
                ! "$2" -0 -- "-$3" 2>/dev/null || caf_k=found
                caf_m=$(LC_ALL=C "$1" -A -o pgid=,stat= 2>/dev/null) || { echo failed; return; }
                caf_s=$(printf '%s\n' "$caf_m" | while read -r caf_g caf_z; do
                  [ "$caf_g" = "$3" ] || continue
                  case $caf_z in (Z*) echo zombie ;; (*) echo live ;; esac
                done)
                case $caf_s$caf_k in
                  *live*) echo live ;;
                  found) echo failed ;;
                  *) echo gone ;;
                esac
              }
              """

  # The wrapper: $1 the record's file, $2 ps, $3 the niceness the program runs at (or empty),
  # $4 nice; then the program. The start time is read with the wrapper's own pid, which exec
  # keeps (nice execs too); the assignments reach ps alone, not the program. `nice -n` adds to
  # the wrapper's own niceness, so it is given the difference (F-312); a wrapper already at or
  # past the value keeps its own, since raising a priority needs a privilege.
  @wrapper @boot_sh <>
             ~S"""
             f=$1 p=$2 n=$3 c=$4; shift 4
             t=$(LC_ALL=C TZ=UTC "$p" -o lstart= -p $$) || exit 1
             b=$(caf_boot_id "$p")
             { echo $$ $t; echo "$b"; } > "$f"
             [ -n "$n" ] || exec "$@"
             o=$("$p" -o nice= -p $$) || exit 1
             o=$((n - o))
             [ "$o" -gt 0 ] || exec "$@"
             exec "$c" -n "$o" "$@"
             """
  # $0 dtach; $1 the socket, $2 the record, $3 rm. An earlier hold's record goes only while its
  # socket does not answer.
  @clear ~S"""
  if [ -e "$1" ] && "$0" -p "$1" </dev/null >/dev/null 2>&1; then echo live; exit 0; fi
  "$3" -f -- "$2" && echo cleared
  """
  # $0 dtach; $1 ps, $2 sleep, $3 the wait in seconds, $4 what a name waits for: `record` (its
  # record, while its socket lives, as just after a hold), `dead`, or `none`; $5 kill, $6 `group`
  # to read a gone program's group; then pairs of a socket and its record. One line per pair: the
  # socket's state, the record (or -), what ps prints for its pid (gone, failed, or the start
  # time), and what `caf_group` prints (or -). The socket is read first.
  #
  # The wait is bounded by the clock, not by a count of reads (F-217): one sleep of the whole
  # wait runs beside the reads, and a name is read again, 0.1 s apart, only while that sleep
  # lives. A count of short sleeps overshoots, since each wakes late under load. Every name's
  # wait ends at that one deadline. The timer is this shell's own child, so its pid is no other
  # program's until this shell reaps it, and it is ended only while `kill -0` finds it.
  @read @group_sh <>
          ~S"""
          p=$1 z=$2 w=$3 m=$4 k=$5 n=$6; shift 6
          d=
          [ "$m" = none ] || { "$z" "$w" </dev/null >/dev/null 2>&1 & d=$!; }
          timer() { [ -n "$d" ] && kill -0 "$d" 2>/dev/null; }
          look() {
            if [ ! -e "$1" ]; then st=absent
            elif out=$("$0" -p "$1" </dev/null 2>&1); then st=live
            else case $out in *"Connection refused"*) st=stale ;; *) st=unknown ;; esac
            fi
            r=- t=- x=-
            if [ -s "$2" ] && read -r r < "$2"; then
              q=${r%% *}
              case $q in
                ''|*[!0-9]*) t=failed ;;
                *) t=$(caf_start "$p" "$q") || t=failed ;;
              esac
            fi
            case $n$t$st in groupgoneabsent|groupgonestale) x=$(caf_group "$p" "$k" "$q" "$2") ;; esac
          }
          waiting() {
            case $m in
              record) [ "$r" = - ] && [ "$st" = live ] ;;
              dead)
                case $st in absent|stale) ;; *) return 0 ;; esac
                case $x in live|failed) return 0 ;; esac
                [ "$r" != - ] && [ "$t" != gone ] && { [ "$t" = failed ] || [ "$t" = "${r#* }" ]; } ;;
              *) return 1 ;;
            esac
          }
          while [ "$#" -ge 2 ]; do
            s=$1 f=$2; shift 2
            look "$s" "$f"
            while waiting && timer; do "$z" 0.1; look "$s" "$f"; done
            printf '%s\t%s\t%s\t%s\n' "$st" "$r" "$t" "$x"
          done
          ! timer || kill "$d" 2>/dev/null
          exit 0
          """
  # $1 ps, $2 the pid, $3 its start time, $4 dtach, $5 the socket, $6 the input. The same check
  # as a signal's, in the process that pushes, so input never reaches a program put in its place.
  @push @start_sh <>
          ~S"""
          t=$(caf_start "$1" "$2") || { printf '%s\n' "$t"; exit 1; }
          [ "$t" = "$3" ] || { echo gone; exit 0; }
          out=$(printf '%s' "$6" | "$4" -p "$5" 2>&1) && { echo sent; exit 0; }
          case $out in *"Connection refused"*|*"No such file"*) echo gone ;; *) echo "unknown $out" ;; esac
          """
  # $1 ps, $2 kill, $3 the pid, $4 its start time, $5 the signal, $6 the target (the pid, or
  # the group as -pid). The check and the signal in one process. When a group's signal fails,
  # its members are listed: macOS answers EPERM, not ESRCH, for a group whose members are all
  # zombies not yet reaped, and such a group never runs again, so it is gone. A failure while any
  # member is not a zombie, or a list that failed, is printed as it came. $7 is empty, or the
  # record's file: then a group whose leader is gone is signaled too, once `caf_group` reads it
  # as that record's own (F-1048).
  @signal @group_sh <>
            ~S"""
            t=$(caf_start "$1" "$3") || { printf '%s\n' "$t"; exit 1; }
            if [ "$t" != "$4" ]; then
              r=
              [ "$t" != gone ] || [ -z "$7" ] || { read -r r; } 2>/dev/null < "$7"
              [ "$(echo $r)" = "$3 $4" ] || { echo gone; exit 0; }
              case $(caf_group "$1" "$2" "$3" "$7") in
                live) ;;
                gone|old) echo gone; exit 0 ;;
                *) echo 'group not read'; exit 1 ;;
              esac
            fi
            out=$("$2" -"$5" -- "$6" 2>&1) && { echo sent; exit 0; }
            case $6 in -*) ;; *) printf '%s\n' "$out"; exit 1 ;; esac
            m=$(LC_ALL=C "$1" -A -o pgid=,stat= 2>&1) || { printf '%s\n' "$out"; exit 1; }
            live=$(printf '%s\n' "$m" | while read -r g s; do
              if [ "$g" = "$3" ]; then case $s in Z*) ;; *) echo live ;; esac; fi
            done)
            [ -z "$live" ] && { echo gone; exit 0; }
            printf '%s\n' "$out"; exit 1
            """
  # $1 ps, $2 kill; then the groups. The groups that the kernel finds, and then every process.
  @left ~S"""
  p=$1 k=$2; shift 2
  for g; do if "$k" -0 -- "-$g" 2>/dev/null; then echo "found $g"; fi; done
  LC_ALL=C TZ=UTC exec "$p" -A -o pgid=,pid=,stat=,lstart=,comm=
  """
  # The wait between reads while an end waits for the program to be dead.
  @round 100
  # How long, after KILL, an end waits for the socket to read dead. Like the grace, it is a
  # deadline that lives in one call, so it is taken from the monotonic clock (F-218).
  @kill_wait 2_000

  @doc """
  The records of `holder`'s programs, with the host's `ps`, `kill` and `sleep` from `programs`,
  and its `nice` when `programs` names it (a hold with `nice:` needs it). Nothing runs.
  """
  @spec new(Programs.t(), Holder.t()) :: {:ok, t} | {:refused, {:no_program, list}}
  def new(%Programs{} = programs, %Holder{} = holder) do
    nice = Map.get(programs.paths, :nice)

    with {:ok, paths} <- Programs.take(programs, [:ps, :kill, :sleep]),
         do: {:ok, struct!(__MODULE__, [holder: holder, nice: nice] ++ Map.to_list(paths))}
  end

  @doc "The file of `name`'s record: `<dir>/<name>.pid`."
  @spec record_path(t, String.t()) :: String.t()
  def record_path(%__MODULE__{holder: h}, name), do: Path.join(h.dir, name <> ".pid")

  @doc """
  Holds `argv` as `CodingAgentFramework.Holder.hold/4` does, under the wrapper that writes its
  record first. An earlier hold's record is removed first, only while its socket is not live
  (a live one is refused, as `Holder.hold/4` refuses it). Answers what `Holder.hold/4` answers.

  Option `nice:` (0 to 19, or nil, the default) is the CPU niceness the program runs at from
  its first instruction, so every process it starts inherits it (F-312). The wrapper reads its
  own niceness with `ps` and runs the program under `nice -n` with the difference, so the
  value is the same whatever the host's launcher runs at, on this host or over ssh. A wrapper
  already at that niceness or above keeps its own: nothing is raised, and nothing running is
  reniced. The pid stays the wrapper's, since nice execs the program. A `nice:` with no `nice`
  program is refused `{:no_program, :nice}`, and one out of range `{:bad, :nice}`, before
  anything runs. The other options are `Holder.hold/4`'s.
  """
  @spec hold(t, String.t(), [String.t()], keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def hold(%__MODULE__{holder: h} = p, name, argv, opts \\ []) do
    {nice, opts} = Keyword.pop(opts, :nice)

    with {:ok, n} <- niceness(p, nice),
         {:ok, _} <- Holder.hold_argv(h, name, argv, []),
         socket = Path.join(h.dir, name <> ".sock"),
         :ok <- clear(p, name, socket) do
      Holder.hold(
        h,
        name,
        [h.sh, "-c", @wrapper, "caf-held", record_path(p, name), p.ps, n, nice_path(p) | argv],
        opts
      )
    end
  end

  defp nice_path(%{nice: nil}), do: ""
  defp nice_path(%{nice: nice}), do: nice

  defp niceness(_p, nil), do: {:ok, ""}
  defp niceness(%{nice: nil}, _n), do: {:refused, {:no_program, :nice}}
  defp niceness(_p, n) when is_integer(n) and n in 0..19, do: {:ok, Integer.to_string(n)}
  defp niceness(_p, _n), do: {:refused, {:bad, :nice}}

  defp clear(%{holder: h} = p, name, socket) do
    case Shell.run(h.host, h.sh, ["-c", @clear, h.dtach, socket, record_path(p, name), h.rm],
           timeout: h.timeout
         ) do
      {:ok, %{status: 0, output: "cleared\n"}} -> :ok
      {:ok, %{status: 0, output: "live\n"}} -> {:refused, {:live, name}}
      other -> {:unknown, {:clear, other}}
    end
  end

  # $0 dtach; $1 systemctl, $2 the unit's file name, $3 the socket, $4 the record, $5 ps, $6 the
  # cgroup root. One line per read, the unit's first: a unit not loaded ends the read. The socket
  # is read as `@read` reads it, the record's pid by `ps`, then the cgroup's pids and, for each
  # that still runs, its command line. A read that fails prints `failed` and ends the read.
  @scope @start_sh <>
           ~S"""
           c=$1 u=$2 s=$3 f=$4 p=$5 g=$6
           show() { "$c" --user show -p "$1" --value -- "$u" 2>&1; }
           v=$(show LoadState) || { printf 'failed load %s\n' "$v"; exit 0; }
           printf 'load %s\n' "$v"
           [ "$v" = loaded ] || exit 0
           v=$(show ActiveState) || { printf 'failed active %s\n' "$v"; exit 0; }
           printf 'active %s\n' "$v"
           cg=$(show ControlGroup) || { printf 'failed cgroup %s\n' "$cg"; exit 0; }
           if [ ! -e "$s" ]; then echo 'socket absent'
           elif out=$("$0" -p "$s" </dev/null 2>&1); then echo 'socket live'
           else case $out in *"Connection refused"*) echo 'socket stale' ;; *) echo 'socket unknown' ;; esac
           fi
           r=-
           if [ -e "$f" ]; then { read -r r < "$f"; } 2>/dev/null || r=failed; fi
           printf 'record %s\n' "$r"
           q=${r%% *}
           case $q in
             ''|*[!0-9]*) ;;
             *) t=$(caf_start "$p" "$q") || t=failed; printf 'ps %s\n' "$t" ;;
           esac
           case $cg in /*) ;; *) echo 'failed cgroup'; exit 0 ;; esac
           [ -r "$g$cg/cgroup.procs" ] || { echo 'failed procs'; exit 0; }
           l=
           while read -r q; do l="$l${l:+,}$q"; done < "$g$cg/cgroup.procs"
           printf 'pids %s\n' "$l"
           [ -n "$l" ] || exit 0
           if o=$(LC_ALL=C "$p" -ww -o pid=,args= -p "$l" 2>&1); then
             printf '%s\n' "$o" | while read -r q a; do printf 'proc %s %s\n' "$q" "$a"; done
           elif [ -n "$o" ]; then printf 'failed args %s\n' "$o"
           fi
           """
  # How long `systemctl --user stop` may take before the stop is an unknown: systemd sends TERM
  # to the scope's processes and waits for them before it answers.
  @stop_timeout 15_000

  @doc """
  Settles `name`'s scope unit before a start or a resume holds it again (F-695,
  `model/tla/Scope.tla`). On a host whose `scope` is `:none` there is no unit:
  `{:ok, :unscoped}`.

  An agent can start children that outlive it, such as a dev server. They keep its scope
  loaded after the agent ended, and `Holder.hold/4` then refuses every start of the name
  `{:scope_loaded, unit}`. This step stops such a unit, and only when all of these hold, each
  read in one shell on the host:

    1. the unit is this holder's unit of `name` (`Holder.unit/2`), loaded and `active`;
    2. `name`'s socket is not live (`:absent` or `:stale`), so no dtach of the name answers;
    3. the holder's record of the name's last program (`<dir>/<name>.pid`: its pid and start
       time) is there, and that process is gone: `ps` lists no such pid, or lists it with another
       start time while the pid is not in the unit's cgroup;
    4. the unit's cgroup (`systemctl --user show -p ControlGroup`, then its `cgroup.procs`)
       holds neither the record's pid nor a dtach master of the name's socket.

  What is left in the unit is then the ended session's children. It is stopped with
  `systemctl --user stop`, bounded by `:stop_timeout` (ms, default 15 s), and the answer names
  what was in it, read before the stop: `{:ok, {:stopped, %{unit: unit, procs: [%{pid: pid,
  args: command}]}}}`. A unit not loaded is `{:ok, :not_loaded}`, and then nothing is stopped.

  A live socket is `{:refused, {:live, name}}`, as the hold refuses it. A live agent, a dtach
  master in the unit, a unit already stopping, or one loaded and `inactive` (a unit that is
  bound to it is still ending) is `{:refused, {:scope_loaded, unit}}`, and nothing is stopped. A read that fails or reads anything else (no record, a cgroup that cannot
  be read) is `{:unknown, reason}`, and nothing is stopped; so is a stop that failed or did not
  answer in time, which may still end the unit. The record is the holder's own: it is not
  removed until a hold goes on (`hold/4`), so a refused start keeps it for the next.

  Option `:cgroup`: the cgroup file system's root, `"/sys/fs/cgroup"` by default.
  """
  @spec settle_scope(t, String.t(), keyword) ::
          {:ok, :unscoped | :not_loaded | {:stopped, map}}
          | {:refused, term}
          | {:unknown, term}
  def settle_scope(p, name, opts \\ [])

  def settle_scope(%__MODULE__{holder: %{host: %Host{scope: :none}}}, _name, _opts),
    do: {:ok, :unscoped}

  def settle_scope(%__MODULE__{holder: h} = p, name, opts) do
    with {:ok, _} <- Holder.hold_argv(h, name, [], []) do
      socket = Path.join(h.dir, name <> ".sock")
      ctx = %{unit: Holder.unit(h, name), name: name, dtach: h.dtach, socket: socket}

      case judge_scope(scope_read(p, name, opts), ctx) do
        {:stop, stopped} ->
          stop_scope(h, stopped, Keyword.get(opts, :stop_timeout, @stop_timeout))

        other ->
          other
      end
    end
  end

  @doc """
  Ends what the ended session `name` left in its scope unit (F-1016, `Scope.tla`'s SettleStop):
  `settle_scope/3`, and when that did not empty the unit, one read of what is still in it.

  Answers `{:ok, procs}`, the processes it stopped, `[]` when the unit was gone or the host has
  none. Otherwise `{:unknown, {:left, left}}`. `left` holds the `unit`, the `count` of processes
  in it, and the `pids` of the first five. `count` is nil when they could not be read. `says` is
  a text for a person or an agent.

      Holder.Process.empty_scope(p, "alpha")
      #=> {:ok, [%{pid: 9, args: "node serve.js"}]}
      #=> {:unknown, {:left, %{unit: "caf-0a1b2c3d4e5f-alpha", count: 1, pids: [9], says: "…"}}}
  """
  @spec empty_scope(t, String.t(), keyword) :: {:ok, [map]} | {:unknown, {:left, map}}
  def empty_scope(%__MODULE__{} = p, name, opts \\ []) do
    case settle_scope(p, name, opts) do
      {:ok, {:stopped, %{procs: procs}}} -> {:ok, procs}
      {:ok, _} -> {:ok, []}
      _refused_or_unknown -> left_in(Holder.unit(p.holder, name), scope_read(p, name, opts))
    end
  end

  defp left_in(unit, read) do
    case scope_fields(read) do
      %{load: "not-found"} ->
        {:ok, []}

      fields ->
        pids = fields[:pids]
        left = %{unit: unit, count: pids && length(pids), pids: Enum.take(pids || [], 5)}
        {:unknown, {:left, Map.put(left, :says, left_text(left))}}
    end
  end

  @doc """
  What a person or a parent reads about a scope that is not empty after its session's stop.

      iex> CodingAgentFramework.Holder.Process.left_text(%{unit: "caf-1-alpha", count: 1, pids: [9]})
      "The session's program ended, but 1 process it started still runs in caf-1-alpha.scope " <>
        "(pid 9). The framework tries again to end it, at most a minute apart, until the scope " <>
        "is gone. Until then the row stays stopping and the name can't start."
  """
  @spec left_text(map) :: String.t()
  def left_text(%{unit: unit, count: count, pids: pids}) do
    {what, them} =
      case count do
        n when n in [nil, 0] -> {"its scope #{unit}.scope is not gone", "it"}
        1 -> {"1 process it started still runs in #{unit}.scope (pid #{hd(pids)})", "it"}
        n -> {"#{n} processes it started still run in #{unit}.scope (#{some(pids, n)})", "them"}
      end

    "The session's program ended, but #{what}. The framework tries again to end #{them}, at " <>
      "most a minute apart, until the scope is gone. Until then the row stays stopping and the " <>
      "name can't start."
  end

  defp some(pids, n) when n > length(pids), do: "pids #{Enum.join(pids, ", ")} and others"
  defp some(pids, _n), do: "pids #{Enum.join(pids, ", ")}"

  defp scope_read(%{holder: h} = p, name, opts) do
    socket = Path.join(h.dir, name <> ".sock")
    cgroup = Keyword.get(opts, :cgroup, "/sys/fs/cgroup")
    unit = Holder.unit(h, name) <> ".scope"
    args = [h.systemctl, unit, socket, record_path(p, name), p.ps, cgroup]
    Shell.run(h.host, h.sh, ["-c", @scope, h.dtach | args], timeout: h.timeout)
  end

  defp stop_scope(h, %{unit: unit} = stopped, timeout) do
    case Shell.run(h.host, h.systemctl, ["--user", "stop", "--", unit <> ".scope"],
           timeout: timeout
         ) do
      {:ok, %{status: 0}} ->
        {:ok, {:stopped, stopped}}

      # Its last children ended between the read and the stop, and the unit was collected.
      {:ok, %{status: 5, output: out}} ->
        if out =~ "not loaded", do: {:ok, :not_loaded}, else: {:unknown, {:scope_stop, 5, out}}

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:scope_stop, status, out}}

      other ->
        {:unknown, {:scope_stop, other}}
    end
  end

  @doc """
  Judges the read `settle_scope/3` runs, a `Shell` outcome, for the unit, name, dtach and
  socket in `ctx`. Pure. Answers `{:stop, %{unit: unit, procs: procs}}` when the unit may be
  stopped, else what `settle_scope/3` answers.

      iex> ctx = %{unit: "caf-0a1b2c3d4e5f-alpha", name: "alpha", dtach: "/bin/dtach",
      ...>   socket: "/d/alpha.sock"}
      iex> read = fn lines -> {:ok, %{status: 0, output: Enum.join(lines, "\\n") <> "\\n"}} end
      iex> left = ["load loaded", "active active", "socket stale", "record 7 Sat Nov 7 09:00:00 2026",
      ...>   "ps gone", "pids 9", "proc 9 node serve.js"]
      iex> CodingAgentFramework.Holder.Process.judge_scope(read.(left), ctx)
      {:stop, %{unit: "caf-0a1b2c3d4e5f-alpha", procs: [%{pid: 9, args: "node serve.js"}]}}
      iex> CodingAgentFramework.Holder.Process.judge_scope(read.(["load not-found"]), ctx)
      {:ok, :not_loaded}
      iex> bound = ["load loaded", "active inactive", "socket absent", "record -"]
      iex> CodingAgentFramework.Holder.Process.judge_scope(read.(bound), ctx)
      {:refused, {:scope_loaded, "caf-0a1b2c3d4e5f-alpha"}}
      iex> live = List.replace_at(left, 4, "ps Sat Nov 7 09:00:00 2026")
      iex> CodingAgentFramework.Holder.Process.judge_scope(read.(live), ctx)
      {:refused, {:scope_loaded, "caf-0a1b2c3d4e5f-alpha"}}
      iex> CodingAgentFramework.Holder.Process.judge_scope(read.(List.replace_at(left, 3, "record -")), ctx)
      {:unknown, {:scope_record, "-"}}
  """
  @spec judge_scope(Shell.outcome(), map) ::
          {:stop, map} | {:ok, :not_loaded} | {:refused, term} | {:unknown, term}
  def judge_scope({:ok, %{status: 0}} = answer, ctx) do
    read = scope_fields(answer)
    record = parse(Map.get(read, :record, ""))

    cond do
      Map.has_key?(read, :failed) ->
        {:unknown, {:scope_read, read.failed}}

      read[:load] == "not-found" ->
        {:ok, :not_loaded}

      read[:load] != "loaded" ->
        {:unknown, {:scope_load, read[:load]}}

      read[:active] in ["deactivating", "inactive"] ->
        {:refused, {:scope_loaded, ctx.unit}}

      read[:active] != "active" ->
        {:unknown, {:scope_active, read[:active]}}

      read[:socket] == "live" ->
        {:refused, {:live, ctx.name}}

      read[:socket] not in ["absent", "stale"] ->
        {:unknown, {:scope_socket, read[:socket]}}

      record == nil ->
        {:unknown, {:scope_record, read[:record]}}

      not is_list(read[:pids]) ->
        {:unknown, {:scope_pids, read[:pids]}}

      record.pid in read.pids or Enum.any?(read.procs, &master?(&1, ctx)) ->
        {:refused, {:scope_loaded, ctx.unit}}

      gone?(read[:ps], record) ->
        {:stop, %{unit: ctx.unit, procs: Enum.reverse(read.procs)}}

      read[:ps] == record.start ->
        {:refused, {:scope_loaded, ctx.unit}}

      true ->
        {:unknown, {:scope_ps, read[:ps]}}
    end
  end

  def judge_scope(other, _ctx), do: {:unknown, {:scope_read, other}}

  defp scope_fields({:ok, %{status: 0, output: out}}),
    do: out |> String.split("\n", trim: true) |> Enum.reduce(%{procs: []}, &scope_line/2)

  defp scope_fields(_unread), do: %{}

  defp scope_line("failed " <> what, read), do: Map.put(read, :failed, what)
  defp scope_line("load " <> v, read), do: Map.put(read, :load, v)
  defp scope_line("load", read), do: Map.put(read, :load, "")
  defp scope_line("active " <> v, read), do: Map.put(read, :active, v)
  defp scope_line("socket " <> v, read), do: Map.put(read, :socket, v)
  defp scope_line("record " <> v, read), do: Map.put(read, :record, v)
  defp scope_line("ps " <> v, read), do: Map.put(read, :ps, normal(v))
  defp scope_line("pids", read), do: Map.put(read, :pids, [])
  defp scope_line("pids " <> v, read), do: Map.put(read, :pids, pids(v))

  defp scope_line("proc " <> v, read) do
    with [pid, args] <- String.split(v, " ", parts: 2),
         {pid, ""} <- Integer.parse(pid) do
      %{read | procs: [%{pid: pid, args: args} | read.procs]}
    else
      _ -> Map.put(read, :failed, {:proc, v})
    end
  end

  defp scope_line(line, read), do: Map.put(read, :failed, {:line, line})

  defp pids(text) do
    parsed = for pid <- String.split(text, ","), do: Integer.parse(pid)
    if Enum.all?(parsed, &match?({_, ""}, &1)), do: Enum.map(parsed, &elem(&1, 0)), else: text
  end

  # The record's process is gone: `ps` lists no such pid, or lists it with another start time.
  # The second is a pid another program took since; `judge_scope/2` has already seen that the pid
  # is not in the unit, where the record's program would be.
  defp gone?("gone", _record), do: true
  defp gone?(nil, _record), do: false
  defp gone?("failed", _record), do: false
  defp gone?(start, %{start: start}), do: false
  defp gone?(_other, _record), do: true

  # dtach's master keeps the words it was started with: `<dtach> -n <socket> …`.
  defp master?(%{args: args}, %{dtach: dtach, socket: socket}),
    do: String.starts_with?(args <> " ", "#{dtach} -n #{socket} ")

  @doc """
  Reads each of `names` in one shell on the host: `{:ok, %{name => reading}}`. Option
  `:wait` (ms, default 0): how long a name whose socket lives waits for its record, as just
  after a hold, when the wrapper may not have run yet. The wait is one deadline for all the
  names, by the host's clock: a name is read again 0.1 s apart until it is met or the wait has
  passed, so the answer comes within one read of the wait. Option `:timeout` (ms) bounds the
  shell, by default the holder's plus the wait. Option `group: true` also reads whether anything
  of a gone program's group runs, which costs one more `ps` for such a program.
  """
  @spec read(t, [String.t()], keyword) :: {:ok, %{String.t() => reading}} | {:unknown, term}
  def read(%__MODULE__{} = p, names, opts \\ []) do
    wait = Keyword.get(opts, :wait, 0)
    run_read(p, names, if(wait > 0, do: "record", else: "none"), wait, opts)
  end

  @doc """
  Waits on the host, in one shell, until `name`'s program reads dead or `wait` ms pass by the
  host's clock (as `read/3`'s wait), and answers the last reading: `{:ok, reading}`, dead or not
  (`dead?/1` says which), or `{:unknown, reason}`. A job's end is waited for this way, so a host
  reached over ssh is asked once, not every few hundred ms. Option `group: true` as `read/3`'s:
  the wait is then for the program's whole group.
  """
  @spec await_dead(t, String.t(), non_neg_integer, keyword) ::
          {:ok, reading} | {:unknown, term}
  def await_dead(%__MODULE__{} = p, name, wait, opts \\ []) do
    with {:ok, %{^name => reading}} <- run_read(p, [name], "dead", wait, opts),
         do: {:ok, reading}
  end

  defp run_read(%{holder: h} = p, names, mode, wait, opts) do
    timeout = Keyword.get(opts, :timeout, h.timeout + wait)
    pairs = Enum.flat_map(names, &[Path.join(h.dir, &1 <> ".sock"), record_path(p, &1)])
    mode = if wait > 0, do: mode, else: "none"
    secs = :erlang.float_to_binary(max(wait, 0) / 1000, decimals: 3)
    group = if Keyword.get(opts, :group, false), do: "group", else: ""
    args = ["-c", @read, h.dtach, p.ps, p.sleep, secs, mode, p.kill, group | pairs]

    case Shell.run(h.host, h.sh, args, timeout: timeout) do
      {:ok, %{status: 0, output: out}} -> readings(names, String.split(out, "\n", trim: true))
      other -> {:unknown, {:read, other}}
    end
  end

  @doc """
  Writes `input` to `name`'s terminal (`dtach -p`), only while the process with `record`'s pid
  and start time runs: the check and the write run in one shell. Answers `{:ok, :sent}`, `{:ok,
  :gone}` when the program is not the record's and nothing went in, or `{:unknown, reason}` when
  some of it may have. Option: `:timeout` (ms).
  """
  @spec push(t, String.t(), held, String.t(), keyword) :: {:ok, :sent | :gone} | {:unknown, term}
  def push(%__MODULE__{holder: h} = p, name, %{pid: pid, start: start}, input, opts \\ []) do
    socket = Path.join(h.dir, name <> ".sock")
    args = ["-c", @push, "caf-push", p.ps, "#{pid}", normal(start), h.dtach, socket, input]

    case Shell.run(h.host, h.sh, args, timeout: Keyword.get(opts, :timeout, h.timeout)) do
      {:ok, %{status: 0, output: "sent\n"}} -> {:ok, :sent}
      {:ok, %{status: 0, output: "gone\n"}} -> {:ok, :gone}
      other -> {:unknown, {:push, other}}
    end
  end

  defp readings(names, lines) when length(names) == length(lines) do
    {:ok,
     names
     |> Enum.zip(lines)
     |> Map.new(fn {name, line} -> {name, reading(name, String.split(line, "\t", parts: 4))} end)}
  end

  defp readings(_names, lines), do: {:unknown, {:read, lines}}

  defp reading(name, [socket, recorded, ps, group]) do
    record = parse(recorded)

    %{
      name: name,
      socket: socket_state(socket),
      record: record,
      process: process(record, recorded, ps),
      group: group(group)
    }
  end

  defp reading(name, _),
    do: %{name: name, socket: :unknown, record: nil, process: :unknown, group: :unknown}

  defp group("-"), do: :unread
  defp group("live"), do: :live
  defp group("gone"), do: :gone
  defp group("old"), do: :unrecorded
  defp group(_), do: :unknown

  defp socket_state("live"), do: :live
  defp socket_state("stale"), do: :stale
  defp socket_state("absent"), do: :absent
  defp socket_state(_), do: :unknown

  defp parse(recorded) do
    with [pid, start] <- String.split(recorded, " ", parts: 2),
         {pid, ""} when pid > 0 <- Integer.parse(pid),
         start when start != "" <- normal(start) do
      %{pid: pid, start: start}
    else
      _ -> nil
    end
  end

  defp process(nil, "-", _ps), do: :none
  defp process(nil, _recorded, _ps), do: :unknown
  defp process(_record, _recorded, "gone"), do: :gone
  defp process(_record, _recorded, "failed"), do: :unknown

  defp process(%{start: start}, _recorded, ps),
    do: if(normal(ps) == start, do: :live, else: :replaced)

  @doc """
  Whether a reading says the program is dead: its process not live (gone, replaced, or no
  record) and its socket absent or stale. A part of the reading that failed is not dead. When the
  reading was made with `group: true`, nothing of the program's group runs either. A pid that
  another process has now says that by itself: the kernel gives no pid that a group still has. A
  record that names no boot (`:unrecorded`) is read by its process and socket alone.

      iex> gone = %{socket: :absent, process: :gone}
      iex> dead? = &CodingAgentFramework.Holder.Process.dead?(Map.put(gone, :group, &1))
      iex> {dead?.(:gone), dead?.(:unrecorded), dead?.(:live), dead?.(:unknown)}
      {true, true, false, false}
  """
  @spec dead?(map) :: boolean
  def dead?(%{socket: socket, process: process} = reading) do
    socket in [:absent, :stale] and process in [:gone, :replaced, :none] and
      Map.get(reading, :group, :unread) not in [:live, :unknown]
  end

  @doc """
  Three sh functions for a script that reads a gone program's group: `caf_boot_id <ps>` prints
  what names the host's boot, `caf_start <ps> <pid>` a pid's start time or `gone` (it returns 1
  when `ps` failed), and `caf_group <ps> <kill> <pid> <record's file>` prints `live`,
  `gone`, `old` (the record names no boot) or `failed`. Ask `caf_group` only for a pid that `ps`
  does not list: one that another process has says that the group is gone.
  """
  @spec group_sh() :: String.t()
  def group_sh, do: @group_sh

  @doc """
  Sends `signal` (`"TERM"`, `"KILL"`, `"STOP"` or `"CONT"`) to the process with `record`'s pid and start time, or,
  with `group: true`, to the group it leads (a held program leads its own: dtach's child starts
  a session). Answers `{:ok, :sent}`, `{:ok, :gone}` when no process has that pid and start time
  (nothing was sent), or `{:unknown, reason}`. A group's signal that fails while every member of
  the group is a zombie not yet reaped, or none is left, is `{:ok, :gone}` too: macOS answers
  EPERM for such a group, and nothing in it can run again. It stays `{:unknown, reason}` while
  any member is not a zombie. Linux sends the signal to such a group, and `kill` succeeds, so
  there the answer is `{:ok, :sent}`.

  A group may outlive its leader. With `group: true` and `name:`, the program's name, such a group
  is signaled too, while `name`'s record is `record` and the group is read as its own (F-1048,
  `model/tla/GroupEnd.tla`). Without `name:` it is `{:ok, :gone}`. A `ps` that failed is
  `{:unknown, reason}`, never `gone`.
  """
  @spec signal(t, held, String.t(), keyword) :: {:ok, :sent | :gone} | {:unknown, term}
  def signal(%__MODULE__{holder: h} = p, %{pid: pid, start: start}, signal, opts \\ [])
      when signal in ["TERM", "KILL", "STOP", "CONT"] do
    target = if Keyword.get(opts, :group, false), do: "-#{pid}", else: "#{pid}"
    name = if Keyword.get(opts, :group, false), do: opts[:name]
    file = if name, do: record_path(p, name), else: ""
    args = ["-c", @signal, "caf-signal", p.ps, p.kill, "#{pid}", normal(start), signal, target]
    args = args ++ [file]

    case Shell.run(h.host, h.sh, args, timeout: Keyword.get(opts, :timeout, h.timeout)) do
      {:ok, %{status: 0, output: "sent\n"}} -> {:ok, :sent}
      {:ok, %{status: 0, output: "gone\n"}} -> {:ok, :gone}
      other -> {:unknown, {:signal, other}}
    end
  end

  @doc """
  Ends `name`'s program by `record` (`nil`: nothing to signal, the socket alone is waited on):
  TERM, a wait until it is dead within `grace` ms, then KILL and a short wait. With `group: true`
  the end is the whole group's: a child that the leader left gets the KILL too, and is waited for
  (F-1048). Answers `{:ok, :ended}` once it reads dead, or `{:unknown, reason}`:
  `{:not_dead, reading}` when it still lives after KILL, or a signal or read that failed.
  """
  @spec end_held(t, String.t(), held | nil, non_neg_integer, keyword) ::
          {:ok, :ended} | {:unknown, term}
  def end_held(%__MODULE__{} = p, name, record, grace, opts \\ []) do
    opts = Keyword.put(opts, :name, name)
    group = Keyword.take(opts, [:group])

    with :ok <- send_signal(p, record, "TERM", opts) do
      case dead_by(p, name, now() + grace, group) do
        {:unknown, {:not_dead, _}} ->
          with :ok <- send_signal(p, record, "KILL", opts),
               do: dead_by(p, name, now() + @kill_wait, group)

        done ->
          done
      end
    end
  end

  defp send_signal(_p, nil, _signal, _opts), do: :ok

  defp send_signal(p, record, signal, opts) do
    case signal(p, record, signal, opts) do
      {:ok, _sent_or_gone} -> :ok
      other -> other
    end
  end

  @doc """
  Waits until `name`'s program reads dead, reading again every 100 ms until `deadline`
  (`System.monotonic_time(:millisecond)`, F-218: a deadline that lives in one call is not moved
  by a step of the OS clock). Answers `{:ok, :ended}`, or `{:unknown, {:not_dead, last}}` at the deadline, where
  `last` is the last reading or the read that failed. Option `group: true` as `read/3`'s: dead is
  then the program's whole group.
  """
  @spec dead_by(t, String.t(), integer, keyword) :: {:ok, :ended} | {:unknown, term}
  def dead_by(%__MODULE__{} = p, name, deadline, opts \\ []) do
    read = read(p, [name], opts)

    case read do
      {:ok, %{^name => reading}} ->
        if dead?(reading), do: {:ok, :ended}, else: again(p, name, deadline, reading, opts)

      other ->
        again(p, name, deadline, other, opts)
    end
  end

  defp again(p, name, deadline, last, opts) do
    if now() >= deadline do
      {:unknown, {:not_dead, last}}
    else
      pause(min(@round, deadline - now()))
      dead_by(p, name, deadline, opts)
    end
  end

  @doc """
  The processes that programs left in their groups, with one `ps` on the host of `programs`. `groups`
  has each program's pid and start time, of this boot and dead by now: a caller that kept them asks
  here, since the next hold of a name writes over its record. A zombie is not one, and neither is a
  process of a group whose leader is another program: the kernel gives no new process the number of a
  group that still has members. Answers `{:ok, [%{pid, name}]}`, its name being the program's file
  alone, since its arguments may hold anything; or `{:unknown, reason}`, also when `kill` finds a
  group that `ps` does not list. Option: `timeout:` (ms, required).
  """
  @spec left(Programs.t(), [{pos_integer, String.t()}], keyword) ::
          {:ok, [%{pid: pos_integer, name: String.t()}]} | {:refused, term} | {:unknown, term}
  def left(_programs, [], _opts), do: {:ok, []}

  def left(programs, groups, opts) do
    with {:ok, paths} <- Programs.take(programs, [:sh, :ps, :kill]) do
      pids = for {pid, _start} <- groups, do: Integer.to_string(pid)
      args = ["-c", @left, "caf-left", paths.ps, paths.kill | pids]

      case Shell.run(programs.host, paths.sh, args, timeout: Keyword.fetch!(opts, :timeout)) do
        {:ok, %{status: 0, output: out}} -> judge_left(out, groups)
        other -> {:unknown, {:left, other}}
      end
    end
  end

  @doc """
  What `left/3` makes of the shell's lines.

      iex> alias CodingAgentFramework.Holder.Process
      iex> old = {7, "Sat Nov 7 09:00:00 2026"}
      iex> Process.judge_left("found 7\\n 7  9 S Sat Nov  7 09:00:01 2026 /bin/make\\n", [old])
      {:ok, [%{pid: 9, name: "make"}]}
      iex> Process.judge_left(" 7  9 Z Sat Nov  7 09:00:01 2026 make\\n", [old])
      {:ok, []}
      iex> Process.judge_left("found 7\\n 7  7 S Sat Nov  7 10:00:00 2026 vi\\n", [old])
      {:ok, []}
      iex> Process.judge_left("found 7\\n 1  1 S Sat Nov  7 08:00:00 2026 init\\n", [old])
      {:unknown, {:group, 7}}
  """
  @spec judge_left(String.t(), [{pos_integer, String.t()}]) ::
          {:ok, [%{pid: pos_integer, name: String.t()}]} | {:unknown, {:group, pos_integer}}
  def judge_left(out, groups) do
    lines = String.split(out, "\n", trim: true)
    found = for "found " <> pid <- lines, do: String.to_integer(pid)

    procs =
      for line <- lines,
          [group, pid, stat, d, m, day, time, year, name] <- [
            String.split(line, ~r/\s+/, parts: 9, trim: true)
          ] do
        start = Enum.join([d, m, day, time, year], " ")
        name = name |> String.trim() |> Path.basename()

        %{
          group: String.to_integer(group),
          pid: String.to_integer(pid),
          stat: stat,
          start: start,
          name: name
        }
      end

    Enum.reduce_while(groups, {:ok, []}, fn {leader, start}, {:ok, left} ->
      all = Enum.filter(procs, &(&1.group == leader))
      other? = Enum.any?(all, &(&1.pid == leader and &1.start != start))

      live =
        for %{stat: stat} = p <- all,
            not String.starts_with?(stat, "Z"),
            do: Map.take(p, [:pid, :name])

      cond do
        other? -> {:cont, {:ok, left}}
        all == [] and leader in found -> {:halt, {:unknown, {:group, leader}}}
        true -> {:cont, {:ok, left ++ live}}
      end
    end)
  end

  @doc """
  Whether each `{pid, start}` still runs, by its pid and start time, with one `ps` on `host`:
  `:live`, `:replaced` (`ps` lists the pid with another start time: it was reused), `:gone` (a
  `ps` that ran cleanly does not list it), or `:unknown` (`ps` failed or answered something
  unreadable, or no start time is known). A failed `ps` under load never counts a live process
  as gone. A pid over `largest_pid/1` is `:unknown` and not asked for, since `ps` can fail for its
  whole list over one such pid (F-957). Every start is in this module's one form, as `ps -o lstart=` prints it: a session
  file's start in clock ticks is turned into it when it is read (`from_ticks/3`). Options, all
  required: `:env` and `:ps` (the host's programs; `ps` runs under `env LC_ALL=C TZ=UTC`) and
  `:timeout` (ms).
  """
  @spec liveness(Host.t(), [{pos_integer, String.t() | nil}], keyword) :: %{
          {pos_integer, String.t() | nil} => :live | :replaced | :gone | :unknown
        }
  def liveness(_host, [], _opts), do: %{}

  def liveness(%Host{} = host, procs, opts) do
    largest = largest_pid(if host.reach == :local, do: :os.type())
    {never, asked} = Enum.split_with(procs, &(elem(&1, 0) > largest))

    read =
      if asked == [],
        do: %{},
        else: host |> starts(Enum.map(asked, &elem(&1, 0)), opts) |> judge(asked)

    Map.merge(read, Map.new(never, &{&1, :unknown}))
  end

  @doc """
  The largest pid the kernel of a host of this `:os.type/0` ever gives. For a kind that is not
  known it is Linux's, the larger one.

      iex> CodingAgentFramework.Holder.Process.largest_pid({:unix, :darwin})
      99_999
      iex> CodingAgentFramework.Holder.Process.largest_pid({:unix, :linux})
      4_194_304
  """
  @spec largest_pid({atom, atom} | nil) :: pos_integer
  def largest_pid({:unix, :darwin}), do: 99_999
  # The kernel's own bound: `/proc/sys/kernel/pid_max` may be lower, and set lower at any time
  # while a process with a larger pid runs.
  def largest_pid(_type), do: 4_194_304

  defp starts(host, pids, opts) do
    pids = pids |> Enum.uniq() |> Enum.join(",")
    args = ["LC_ALL=C", "TZ=UTC", Keyword.fetch!(opts, :ps), "-o", "pid=,lstart=", "-p", pids]
    Shell.run(host, Keyword.fetch!(opts, :env), args, timeout: Keyword.fetch!(opts, :timeout))
  end

  @doc """
  The start time of the process that has `pid` now, in this module's form: `{:ok, start}`, `:gone`
  when no process has it, or `:unknown` when `ps` failed. Options as `liveness/3`'s.

      Holder.Process.started(host, 4242, env: env, ps: ps, timeout: 4_000)
      #=> {:ok, "Sat Nov 7 09:00:00 2026"}
  """
  @spec started(Host.t(), pos_integer, keyword) :: {:ok, String.t()} | :gone | :unknown
  def started(%Host{} = host, pid, opts) do
    case host |> starts([pid], opts) |> read_starts() do
      {:ok, %{^pid => start}} -> {:ok, start}
      {:ok, _none} -> :gone
      :unknown -> :unknown
    end
  end

  @doc """
  As `liveness/3`, and on a host of this machine it reads `proc:` (the directory that stands for
  `/proc`) first, as `proc_liveness/3` does. So a clock that NTP stepped since boot takes no live
  process for a replaced one, and `ps` runs only for what that read leaves unknown.
  """
  @spec running(Host.t(), [{pos_integer, String.t()}], keyword) :: %{
          {pos_integer, String.t()} => :live | :replaced | :gone | :unknown
        }
  def running(%Host{} = host, procs, opts) do
    {proc, opts} = Keyword.pop!(opts, :proc)

    read =
      for {pid, start} <- procs, host.reach == :local, into: %{} do
        {{pid, start}, proc_liveness(proc, pid, start)}
      end

    known = Map.reject(read, &match?({_, :unknown}, &1))
    Map.merge(liveness(host, procs -- Map.keys(known), opts), known)
  end

  @doc """
  Whether `{pid, start}` runs, read from `proc` (the directory that stands for `/proc` on this
  machine) with no program run, so load cannot make it fail as it makes `ps` fail (F-442):
  `:gone` when `<proc>/<pid>` is not there, `:live` when its start time, the boot time in
  `<proc>/stat` plus its start in ticks at 100 a second (Linux's `USER_HZ`), is `start` in this
  module's form within a second (`ps`'s own sum, or a clock that NTP stepped since boot, can
  give a second apart), and `:unknown` for anything else: a read that failed, or a start that
  differs more,
  which `ps` then judges (a reused pid, or a start this sum does not give as `ps` does). So
  this read alone never takes a live process for gone. For a process of this machine only.

      Holder.Process.proc_liveness("/proc", 4242, "Sat Nov 7 09:00:00 2026")
      #=> :gone
  """
  @spec proc_liveness(String.t(), pos_integer, String.t()) :: :live | :gone | :unknown
  def proc_liveness(proc, pid, start) do
    with {:ok, boot} <- boot_time(proc),
         {:ok, line} <- stat_line(proc, pid),
         {:ok, ticks} <- start_ticks(line) do
      secs = boot + div(ticks, 100)
      start = normal(start)
      # procps' boot-time sum, and a clock stepped by NTP since boot, can give a second apart.
      if Enum.any?(-1..1, &(lstart(secs + &1) == start)), do: :live, else: :unknown
    else
      :gone -> :gone
      _ -> :unknown
    end
  end

  defp boot_time(proc) do
    with {:ok, text} <- File.read(Path.join(proc, "stat")),
         [_, secs] <- Regex.run(~r/^btime (\d+)$/m, text),
         do: {:ok, String.to_integer(secs)},
         else: (_ -> :unknown)
  end

  defp stat_line(proc, pid) do
    case File.read(Path.join([proc, Integer.to_string(pid), "stat"])) do
      {:ok, line} -> {:ok, line}
      {:error, :enoent} -> :gone
      _ -> :unknown
    end
  end

  # The start is field 22; fields are counted from after the name's last `)`, as `stat/1`
  # counts them.
  defp start_ticks(line) do
    with [_, rest] <- Regex.run(~r/\)([^)]*)\z/s, String.trim_trailing(line)),
         fields when length(fields) >= 20 <- String.split(rest),
         {ticks, ""} <- Integer.parse(Enum.at(fields, 19)),
         do: {:ok, ticks},
         else: (_ -> :unknown)
  end

  # `ps -o lstart=` under TZ=UTC, its runs of spaces made one.
  defp lstart(secs) do
    t = DateTime.from_unix!(secs)
    day = ~w(Mon Tue Wed Thu Fri Sat Sun) |> Enum.at(Date.day_of_week(t) - 1)
    month = ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec) |> Enum.at(t.month - 1)
    clock = t |> DateTime.to_time() |> Time.to_string()
    "#{day} #{month} #{t.day} #{clock} #{t.year}"
  end

  @doc """
  The parent pid of each of `pids` that runs, with one `ps -o pid=,ppid=` on `host` (F-427b):
  `{:ok, %{pid => parent}}`, a pid that does not run left out, or `{:unknown, outcome}` when
  `ps` failed or answered something unreadable. Options as `liveness/3`'s.
  """
  @spec parents(Host.t(), [pos_integer], keyword) ::
          {:ok, %{pos_integer => non_neg_integer}} | {:unknown, term}
  def parents(_host, [], _opts), do: {:ok, %{}}

  def parents(%Host{} = host, pids, opts) do
    list = pids |> Enum.uniq() |> Enum.join(",")
    args = ["LC_ALL=C", Keyword.fetch!(opts, :ps), "-o", "pid=,ppid=", "-p", list]

    case Shell.run(host, Keyword.fetch!(opts, :env), args,
           timeout: Keyword.fetch!(opts, :timeout)
         ) do
      {:ok, %{status: 0, output: out}} -> pairs(String.split(out, "\n", trim: true), %{})
      # ps exits 1 with no output when none of the pids exists.
      {:ok, %{status: 1, output: ""}} -> {:ok, %{}}
      other -> {:unknown, other}
    end
  end

  defp pairs([], acc), do: {:ok, acc}

  defp pairs([line | rest], acc) do
    with [pid, ppid] <- String.split(line),
         {pid, ""} <- Integer.parse(pid),
         {ppid, ""} <- Integer.parse(ppid) do
      pairs(rest, Map.put(acc, pid, ppid))
    else
      _ -> {:unknown, {:unreadable, line}}
    end
  end

  @doc """
  Whether `start` is a start in clock ticks since boot, all digits, as Claude Code 2.1.322
  writes a session file's `procStart` on Linux (F-246), and not the `ps` form.

      iex> CodingAgentFramework.Holder.Process.ticks?("653385178")
      true
      iex> CodingAgentFramework.Holder.Process.ticks?("Sat Nov 7 09:00:00 2026")
      false
  """
  @spec ticks?(term) :: boolean
  def ticks?(start), do: is_binary(start) and start =~ ~r/\A\d+\z/

  # A process's stat line and the host's boot time, by sh's builtins alone, so any number of
  # them starts no program. A stat file that is not there is `gone`; one that is there and
  # cannot be read, `failed`.
  @stat_sh ~S"""
  caf_stat() {
    if [ ! -e "$1/$2/stat" ]; then printf gone
    elif { IFS= read -r caf_l <"$1/$2/stat"; } 2>/dev/null; then printf 'stat %s' "$caf_l"
    else printf failed; fi
  }
  caf_boot() {
    caf_b=
    { while read -r caf_k caf_v; do
        case $caf_k in btime) caf_b=$caf_v; break ;; esac
      done <"$1/stat"; } 2>/dev/null
    printf %s "$caf_b"
  }
  """

  @doc """
  Two sh functions for a script that reads starts in clock ticks without starting a program:
  `caf_stat <proc> <pid>` prints what `stat/1` takes, `caf_boot <proc>` what `boot/1` takes.
  """
  @spec stat_sh() :: String.t()
  def stat_sh, do: @stat_sh

  @doc """
  What `caf_stat` (`stat_sh/0`) printed: the pid's start in clock ticks, `:gone` when it has no
  stat file, or `:unknown` when the file could not be read. A stat line's second field is the
  program's name in parentheses, which may itself hold spaces and parentheses, so its fields are
  counted from after the line's last `)`: the start is the 20th of them (field 22 of the line).

      iex> CodingAgentFramework.Holder.Process.stat(
      ...>   "stat 7 (a) (b c) S 1 7 7 0 -1 0 1 0 0 0 0 0 0 0 20 0 1 0 90 1")
      "90"
      iex> CodingAgentFramework.Holder.Process.stat("failed")
      :unknown
  """
  @spec stat(String.t()) :: String.t() | :gone | :unknown
  def stat("stat " <> line), do: started(line)
  def stat("gone"), do: :gone
  def stat(_), do: :unknown

  @doc """
  What `caf_boot` (`stat_sh/0`) printed: the host's boot time, or nil when it could not be read.
  `ps` adds a start in ticks to it, so a pid and its ticks have one `ps` form only while the
  boot time stays. A stepped clock moves it.

      iex> CodingAgentFramework.Holder.Process.boot("1798000000")
      "1798000000"
      iex> CodingAgentFramework.Holder.Process.boot("")
      nil
  """
  @spec boot(String.t()) :: String.t() | nil
  def boot(text), do: if(text =~ ~r/\A\d+\z/, do: text)

  @doc """
  Judges a pid by its `stat/1` readings against the start `ticks` it should have, exactly:
  `:live` when every reading holds them, `:replaced` when one holds another start (the pid was
  reused), `:gone` when one found no process, and `:unknown` otherwise, with no reading too.

      iex> judge = &CodingAgentFramework.Holder.Process.judge_stats(&1, "90")
      iex> {judge.(["90", "90"]), judge.(["90", "91"]), judge.([:gone]), judge.([:unknown]), judge.([])}
      {:live, :replaced, :gone, :unknown, :unknown}
  """
  @spec judge_stats([String.t() | :gone | :unknown], String.t()) ::
          :live | :replaced | :gone | :unknown
  def judge_stats(readings, ticks) do
    cond do
      Enum.any?(readings, &(is_binary(&1) and &1 != ticks)) -> :replaced
      :gone in readings -> :gone
      readings != [] and Enum.all?(readings, &(&1 == ticks)) -> :live
      true -> :unknown
    end
  end

  # $1 ps, $2 the directory that stands for /proc; then the pids. The boot time and every pid's
  # stat line, one ps for all the pids, then the stat lines and the boot time again. The stat
  # reads around the ps show that it read the processes the ticks name, not ones that took their
  # pids between; the boot times, that no clock step came while it ran. The ps is asked only for
  # pids with a stat file: a pid it finds out of range would fail it for all the others.
  @from_ticks @stat_sh <>
                ~S"""
                p=$1 d=$2; shift 2
                stats() { for q in "$@"; do printf '%s ' "$q"; caf_stat "$d" "$q"; echo; done; }
                caf_boot "$d"; echo
                stats "$@"
                l=; for q in "$@"; do [ ! -e "$d/$q/stat" ] || l="$l${l:+,}$q"; done
                echo ps
                [ -n "$l" ] && LC_ALL=C TZ=UTC "$p" -o pid=,lstart= -p "$l" 2>&1
                echo "status $?"
                stats "$@"
                caf_boot "$d"
                """

  @doc """
  Turns each `{pid, ticks}`, a start in clock ticks (`ticks?/1`), into this module's one form,
  with one shell and one `ps` on `host`, however many there are. It reads each start time in
  `<proc>/<pid>/stat`, then `ps -o lstart=`, then the stat files again. When both stat reads
  hold `ticks`, the answer is `{:live, start}`, the `ps` text with its runs of spaces made one
  (`normal/1`). Otherwise it is `:replaced` (a stat read holds another start: the pid was
  reused), `:gone` (no stat file, or `ps` does not list it), or `:unknown` (a read failed). A
  start in ticks never leaves the part that reads it: every check and signal compares the `ps`
  form.

  Answers `{boot, judged}`. `boot` is the host's boot time (`boot/1`), the same before and after
  the `ps`, else nil. A caller may use a form again while it reads that same boot time and the
  pid's stat file still holds those ticks; with nil it may keep none.

  Options, all required: `:sh` and `:ps` (the host's programs), `:proc` (the directory that
  stands for `/proc`, `"/proc"` on a Linux host) and `:timeout` (ms).
  """
  @spec from_ticks(Host.t(), [{pos_integer, String.t()}], keyword) ::
          {String.t() | nil,
           %{
             {pos_integer, String.t()} => {:live, String.t()} | :replaced | :gone | :unknown
           }}
  def from_ticks(_host, [], _opts), do: {nil, %{}}

  def from_ticks(%Host{} = host, procs, opts) do
    pids = procs |> Enum.map(&Integer.to_string(elem(&1, 0))) |> Enum.uniq()
    script = [@from_ticks, "caf-ticks", Keyword.fetch!(opts, :ps), Keyword.fetch!(opts, :proc)]

    host
    |> Shell.run(Keyword.fetch!(opts, :sh), ["-c" | script] ++ pids,
      timeout: Keyword.fetch!(opts, :timeout)
    )
    |> judge_ticks(procs)
  end

  @doc """
  Judges each `{pid, ticks}` from a `Shell` outcome of `from_ticks/3`'s shell, as it answers.
  Pure.

      iex> stat = fn pid, start -> "\#{pid} stat \#{pid} (a) S 1 7 7 0 -1 0 1 0 0 0 0 0 0 0 20 0 1 0 \#{start} 1\\n" end
      iex> ps = "ps\\n  7 Sat Nov  7 09:00:00 2026\\n  8 Sat Nov  7 09:00:00 2026\\nstatus 0\\n"
      iex> out = "5\\n" <> stat.(7, 90) <> stat.(8, 90) <> ps <> stat.(7, 90) <> stat.(8, 91) <> "5"
      iex> CodingAgentFramework.Holder.Process.judge_ticks({:ok, %{status: 0, output: out}},
      ...>   [{7, "90"}, {8, "90"}, {9, "90"}])
      {"5", %{{7, "90"} => {:live, "Sat Nov 7 09:00:00 2026"}, {8, "90"} => :replaced, {9, "90"} => :unknown}}
  """
  @spec judge_ticks(Shell.outcome(), [{pos_integer, String.t()}]) ::
          {String.t() | nil,
           %{
             {pos_integer, String.t()} => {:live, String.t()} | :replaced | :gone | :unknown
           }}
  def judge_ticks(outcome, procs) do
    with {:ok, %{status: 0, output: out}} <- outcome,
         lines = String.split(out, "\n"),
         {[before | first], ["ps" | rest]} <- Enum.split_while(lines, &(&1 != "ps")),
         {ps, ["status " <> status | rest]} <-
           Enum.split_while(rest, &(not String.starts_with?(&1, "status "))) do
      {again, last} = Enum.split(rest, -1)
      stats = Enum.group_by(first ++ again, &line_pid/1, &line_stat/1)
      listed = ticks_ps(status, Enum.join(ps, "\n"))

      {if(last == [before], do: boot(before)),
       Map.new(procs, fn {pid, ticks} ->
         {{pid, ticks}, ticked(stats[pid], listed, pid, ticks)}
       end)}
    else
      _ -> {nil, Map.new(procs, &{&1, :unknown})}
    end
  end

  # A line `<pid> <what caf_stat printed>`.
  defp line_pid(line), do: with({pid, _} <- Integer.parse(line), do: pid)
  defp line_stat(line), do: line |> String.split(" ", parts: 2) |> List.last() |> stat()

  # ps exits 1 with no output when none of the pids exists.
  defp ticks_ps("0", out), do: listed(out)
  defp ticks_ps("1", ""), do: {:ok, %{}}
  defp ticks_ps(_status, _out), do: :unknown

  # Two readings, one on each side of the ps.
  defp ticked([_, _] = readings, listed, pid, ticks) do
    case {judge_stats(readings, ticks), listed} do
      {:live, {:ok, %{^pid => start}}} -> {:live, start}
      {:live, {:ok, _}} -> :gone
      {:live, :unknown} -> :unknown
      {other, _} -> other
    end
  end

  defp ticked(_readings, _listed, _pid, _ticks), do: :unknown

  # `<pid> (<comm>) <state> …`: the start time, the 20th field after the line's last `)`.
  defp started(line) do
    with [_head, tail] <- split_last(line, ")"),
         fields when length(fields) >= 20 <- String.split(tail),
         start = Enum.at(fields, 19),
         true <- start =~ ~r/\A\d+\z/ do
      start
    else
      _ -> :unknown
    end
  end

  defp split_last(line, sep) do
    case :binary.matches(line, sep) do
      [] -> [line]
      matches -> [binary_part(line, 0, elem(List.last(matches), 0)), tail_after(line, matches)]
    end
  end

  defp tail_after(line, matches) do
    {at, len} = List.last(matches)
    binary_part(line, at + len, byte_size(line) - at - len)
  end

  @doc """
  Judges each `{pid, start}` from a `Shell` outcome of the `ps` that `liveness/3` runs. Pure.

      iex> CodingAgentFramework.Holder.Process.judge(
      ...>   {:ok, %{status: 0, output: "  7 Sat Nov 14 09:00:00 2026\\n  9 Sat Nov 14 09:00:00 2026\\n"}},
      ...>   [{7, "Sat Nov 14 09:00:00 2026"}, {8, "Sat Nov 14 09:00:00 2026"}, {9, nil}])
      %{{7, "Sat Nov 14 09:00:00 2026"} => :live, {8, "Sat Nov 14 09:00:00 2026"} => :gone, {9, nil} => :unknown}
  """
  @spec judge(Shell.outcome(), [{pos_integer, String.t() | nil}]) :: %{
          {pos_integer, String.t() | nil} => :live | :replaced | :gone | :unknown
        }
  def judge(outcome, procs) do
    listed = read_starts(outcome)
    Map.new(procs, fn {pid, start} -> {{pid, start}, judge_one(listed, pid, start)} end)
  end

  defp read_starts({:ok, %{status: 0, output: out}}), do: listed(out)
  # ps exits 1 with no output when none of the pids exists.
  defp read_starts({:ok, %{status: 1, output: ""}}), do: {:ok, %{}}
  defp read_starts(_outcome), do: :unknown

  defp judge_one(:unknown, _, _), do: :unknown
  defp judge_one({:ok, listed}, pid, start), do: judge_one(Map.get(listed, pid), start)

  defp judge_one(nil, _), do: :gone
  defp judge_one(_, nil), do: :unknown
  defp judge_one(listed, start), do: if(listed == normal(start), do: :live, else: :replaced)

  defp listed(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, %{}}, fn line, {:ok, acc} ->
      with [pid, start] <- String.split(String.trim(line), ~r/\s+/, parts: 2),
           {pid, ""} <- Integer.parse(pid) do
        {:cont, {:ok, Map.put(acc, pid, normal(start))}}
      else
        _ -> {:halt, :unknown}
      end
    end)
  end

  @doc "A start time with its runs of whitespace made one space, trimmed."
  @spec normal(String.t()) :: String.t()
  def normal(start), do: start |> String.split() |> Enum.join(" ")

  defp pause(ms) when ms > 0 do
    receive do
    after
      ms -> :ok
    end
  end

  defp pause(_), do: :ok

  defp now, do: System.monotonic_time(:millisecond)
end
