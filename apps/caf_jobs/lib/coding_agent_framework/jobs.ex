defmodule CodingAgentFramework.Jobs do
  @moduledoc """
  One-off commands on a host, in a copy of a worktree: held by dtach, logged, ended by their
  exit or their timeout (see "Hosts" in `docs/design.md` and `model/tla/Copy.tla`). One
  process with no name, started by the embedding app, which owns the `jobs` table
  (`CodingAgentFramework.Jobs.Table`). A run's call works in the caller's process.

  **A run** (`run/6`) takes the copy's turn and syncs it (`CodingAgentFramework.Copies`), then
  holds the job on the host under a wrapper, settles the start and gives the turn back, waits
  for the job's end, and answers:

    * `{:ok, %{exit: code, log: tail, fetch: fetch, changed: changed}}`: the command exited with
      `code`; `changed` is what it changed in its copy that no fetch named (`changed/1`, F-894);
    * `{:unknown, {:timeout, %{fetch: fetch, changed: changed}}}`: the host ended the job at its
      timeout;
    * `{:unknown, :canceled}`: `cancel/2` ended the job on its host; nothing is fetched;
    * `{:unknown, {:settled, state}}`: the row already held an end, `state`, when this call
      read the job's (`Jobs` settled it first); the row keeps that one;
    * `{:unknown, {:stale, fence}}`: a newer job of the run was sent, under `fence`, before
      this call read the job's end: the end is the row's own, not the run's, and nothing is
      fetched (F-371, below);
    * `{:unknown, :no_exit}`: the socket is dead and there is no exit file; nothing is fetched;
    * `{:unknown, :dropped}`: the call's deadline (the job's timeout) passed with the host
      unread; its end comes later, as a late end;
    * `{:unknown, {:lost, fence}}`: a pool job's host stopped answering and the `Scheduler`
      marked its lease, `fence`, lost; the job may still run there, and its end comes later,
      as a late end (F-387, below);
    * `{:unknown, {:held, fence}}`: an operator held a pool job's host and asked its work to
      end (`Scheduler.hold_host/4`, F-465): at a slice of its wait the job read live and its
      lease, `fence`, marked, so `Jobs` ends it on its host as `cancel/2` does, and the row is
      owed its end, which releases its lease once read. A job whose call is gone has its owed
      row's lease read at each settle, and is ended the same way;
    * `{:refused, {:sync, reason}}`: the sync was cut, and nothing ran;
    * `{:refused, {:lease, why}}`: the lease was refused, and nothing ran (below);
    * `{:refused, {:run_ended, job}}`: the job's run already held its end, job `job`'s, at the
      grant or at the send, and nothing ran (F-371, below);
    * `{:refused, {:copy_busy, other}}`: with `alone: true`, the copy has job `other` not yet
      read ended, and nothing ran (below);
    * `{:refused, {:placement, reason}}`: a pool job's placement on its granted host was
      refused (`:host_away`, `:copy_busy`, `:held` when a hold marked its lease before the
      start (F-465), or the host's own refusal), and nothing ran (F-387,
      below).

  A job refused after its row was written keeps the refusal on the row's `reason` column, with
  what the refusing stage printed in it (F-629): `{:sync, {:git, :reset, 1, "mkdir: …"}}`, or
  `{:setup, "app_alpha", {:exit, 3, "npm error 404 Not Found\\ncaf-setup: failed 3\\n"}}`.

  **A pool job** (F-387, `model/tla/RemotePlace.tla`'s `PoolSpec`). A lease `where: :pool`
  names no host: the row is written `asked` with none (an empty `host`), the request asks the
  `Scheduler` for the pool, and the grant's host is written on the row with the lease, in the
  one step that compares against the run's end (below). The placement then runs on that host:
  the host found, its copy synced, the job started there. A placement refused there (the host
  away, or with `alone: true` its copy busy on that host, checked in that same step) sent
  nothing: the row is `refused` with that reason, so its lease is released, and the caller,
  which may ask again, hears `{:refused, {:placement, reason}}`. Before it answers it tells the
  grant what `refused_by/1` says of the reason (F-891). A host that did not answer is marked away
  to every run (`Scheduler.away/3`, F-394), also after `{:refused, {:start, :not_held}}`, a start
  with no reply whose fence it took (F-1015). Any other reason of the host's bars this run alone
  from it (`Scheduler.bar/3`). Both hold until the host's next beat.
  The request names the job's `run:`, its
  copy (`copy:`, its project and name, on every pool request, F-402) and whether it is
  `alone:`, so the `Scheduler` grants no host where an older job of the same run still holds
  its lease (lost, its end not yet read, F-399), nor, to a job alone, one where another job of
  the same copy, alone or not, runs or is not yet read ended (F-400, F-402): that job holds the
  copy, and the placement there would be refused `copy_busy` at once, a row and a lease for
  every ask again. With no other host the ask waits in the queue, with no row on that host,
  until that lease is released. For the run's own older job, with no newer grant, that end is
  the run's own (its fence is the run's current one), so the grant then given is refused
  `run_ended` ("A run's fence" below); behind another run's job, it then runs. The placement's
  own check still refuses `copy_busy` where the grant does not see the copy: a lease released
  `host_lost` past the pool's bound while its row is still open, its end not yet read. That
  refusal queues the settle of the owed rows (F-403; F-728, `host_work/1`), so an ask again
  after that work ended most likely finds the copy free: about one refusal, not one per ask.
  Once the job runs, a wait on
  its host lasts at most `:lease_read` ms; while its host does not answer, its lease is read,
  and the job keeps its call until the lease is marked lost (`{:unknown, {:lost, fence}}`,
  the row owed) or the host answers again. The `Scheduler` marks a lease lost at its checks,
  so a pool app gives it an `interval:`. A pool job whose start bound and timeout together
  pass the pool's `:pool_lost` would run past its lease's release `host_lost`: it is refused
  `{:refused, :too_long_for_pool}` before any row.

  **One job per copy** (F-308, `model/tla/RemoteRun.tla`'s `OneJobPerCopy`). A run with
  `alone: true` is refused `{:copy_busy, other}` before its row and its lease while its copy
  (`where`'s host, project and name) has a row `asked`, `starting` or `running`: a job that may
  still start, or runs, or ran and is not yet read ended. The check and the row's write are one
  step in `Jobs`' process, so two such runs never share a copy. It is refused, not queued: the
  answer is explicit and at once, and the caller asks again.

  **A cancel** (`cancel/2`, F-308): a caller that will not read a job's end any more asks
  `Jobs` to end it on its host. The row is owed, and `Jobs` itself, once it reads the job live
  there, takes the exit file's turn as the timeout's timer does (`mkdir <exit>.won`), writes
  `canceled` to it and kills the job's group, the wrapper's own pid and start time checked in
  the same shell. When the wrapper died alone, the group it left is read as the job's own in
  that shell, sent TERM, read again, and sent KILL after a second. A TERM leaves a mark beside
  the exit file, so a try after one that a busy host cut goes on to the KILL. The row reads `canceled` only once the job reads dead, so its lease is
  released only then (`NoRunUnleased`). A job that ended by itself first keeps its own end. An
  end is written to a row only while the row holds none: a call's write still on its way when
  `Jobs` has settled the row is refused, so the end is the row's once (`EndOnce`).

  **The lease** (`docs/design.md`, "A lease"; `model/tla/Schedule.tla`). With a `scheduler:`,
  a run asks it for a lease before the copy's turn, in the class its caller names (`lease:`,
  `%{class: :heavy | :delegate | :landing, module: m, units: units}`): one request for every
  unit the job needs, so a landing's slot and lock come in one gang lease or not at all. It
  names the job's host (`where: %{host: host}`), so a slot is that host's (F-292); a pool
  lease names none ("A pool job" above). The
  holder is the job's row, written `asked` first; `Jobs.Work` answers for it, and the lease
  lasts until the row holds the job's end. Queued, the run waits in the caller's process for
  the one more answer, at most `:lease_wait` ms, which the request carries, so no lease is
  granted after it (F-276). A refusal, by the `Scheduler` or the
  framework (`scheduler_ended`, `unanswered`, `unknown`), is a row `refused` with its
  `reason` and `retry_at`, never a failed run: `{:refused, {:lease, {reason, retry_at}}}`.

  **The fence.** Under a lease, `Jobs` writes the lease id beside the job on its host
  (`<job>.exit.lease`) before it sends the start, and the wrapper hands it the same id. The
  wrapper takes the fence (`mkdir <job>.exit.fence`) before it runs anything, and runs only
  when it took it and the id is its own. A start whose reply was cut is settled as never run
  only once `Jobs` took the fence itself; when the wrapper has it, the job ran. So a start
  that lands late, after its lease was released, runs nothing (`Schedule.tla`'s
  `NoRunUnleased`). `Jobs` takes it as a file, not a directory. So when the answer to that read
  is cut, the next read knows the fence as its own (F-922, `RemotePlace.tla`'s `StartedRan`).

  **A run's fence** (F-371, `model/tla/RemoteRun.tla`'s `ResultIsNewest`, as `Pool.tla`'s). A
  run granted again (its host lost, F-370) is a new job of the same run (`run:`), under a newer
  lease. Each row keeps its lease id, and the run's current fence is the greatest of its jobs
  sent: a grant with nothing sent does not count (F-913), and a grant on the workstation does.
  A job's end read from the host is the run's only while its fence is the run's current
  one; under an older one it is written to the job's own row with `stale` (the newer fence),
  so its lease is still released, and the call hears `{:unknown, {:stale, fence}}` and fetches
  nothing; an owed row's stale end is not handed on (`late` reads `stale`). The other half of
  the compare: a grant is written on its row, and its job sent, only while the run holds no
  end, else the row is refused `run_ended`. Each is one step in `Jobs`' process, so whichever
  comes first wins: an end under the current fence, and the fetch after it, are never followed
  by a newer job. So a late end under the current fence (its caller gone, the run waiting in
  the queue again, or its new request refused at its deadline) is the run's: it is the newest,
  and as any late end it is handed to `:on_late_end`. `result/2` reads the run's end.

  **A lost job that comes back** (F-913, `model/tla/LostJob.tla`). While the run's newer job is
  not sent, its caller may `withdraw/2` it and `await/3` the older one again. Once it is sent,
  the step that writes so asks each older job of the run to stop, as `cancel/2` does: it is
  stopped once its host answers, and its lease is released then. An older job read `lost` while
  the newer one is not sent is no end of the run yet (F-920): its row stays owed, the send makes
  it stale, and it is handed on as the run's end when the newer job ended unsent.

  **The fetch** (`fetch: paths`) begins once the end is read, and brings back only the named
  paths, each only while the worktree's file is still what the sync recorded
  (`CodingAgentFramework.Copies.fetch/5`). `fetch` is `:done`, `:none` (nothing named),
  `{:conflict, paths}` (the worktree's edits kept, the copy's versions left on the host), or
  `{:unknown, reason}` (cut).

  **A late end**: a job whose call answered `{:unknown, :dropped}`, or whose call a restart
  cut (a row `starting` or `running` when `Jobs` starts), is owed its end. `Jobs` settles such
  rows from the host when it starts, on its `interval:` and at `cue/2`, and hands each end, once, to the
  embedding app's `:on_late_end` function, in `Jobs`' process:
  `%{job: id, run: run, end: {:exit, code} | {:unknown, :timeout} | {:unknown, :canceled} | {:unknown,
  :no_exit} | {:refused,
  {:start, :not_held} | {:refused, :interrupted}}, fetch: :not_fetched}`. Nothing is fetched for a late end, and a later
  run fetches nothing for it. `Jobs` sends no message itself: the embedding app routes the end
  to the job's caller. The function answers `:ok` once the end is stored, and the row
  is then marked told; it answers `{:unknown, reason}` when it could not store it, and the row
  stays owed and is handed again at the next cue. One that raises is handed again at the next
  start. `{:refused, :interrupted}` is for a row a restart, or the end of its caller's process,
  left `asked`: nothing reached the host, so it is never run or retried. A caller's process
  that ends during its start or run leaves the row owed, as a restart does. It and `{:refused,
  {:start, :not_held}}` are not an end: the job never ran.

  **Its history** (F-369, `CodingAgentFramework.Jobs.History`). A run given `history: key`, a
  heavy entry's key, writes one `run_history` row when its own call reads its end: the key,
  the host, the time from its start sent to its end read, and the exit (`exited` with its code,
  or `timedout`). A canceled or lost job, one never run, and an end read late (owed, after a
  restart or a call that gave up) write none, since none says how long the run took. Only the
  last `:history_keep` rows (20 by default) of each key and host are kept. `history/2` reads
  them.

  **Its database** (F-372, `run/6`'s `:db`, `model/tla/Clone.tla`): a run may clone a
  database of its own from its migrations' template on its host's server before its start;
  the clone, and every database the job made under its prefix (`CAF_DB_PREFIX`, F-408), are
  dropped once its row holds the job's end. Every name it makes there holds the
  instance's own (F-386), and a template unused for `:template_keep` goes at a start.

  At its start, `Jobs` also removes the temporary folder of a fetch a restart cut
  (`CodingAgentFramework.Copies.sweep_fetch/1`), under the worktree of each row whose job had
  ended, and nowhere else.

  **The wrapper** runs on the host as dtach's child, so it leads its own process group, and the
  job runs in that group. At the job's timeout a timer in the group writes `timeout` to the
  exit file and ends the group. When the command exits, the wrapper writes its code and ends
  the group, itself included: the group's id is the wrapper's own pid, alive until then, so the
  kill never reaches a reused id. Whichever comes first wins the exit file, by `mkdir`; the
  other leaves it to the winner. dtach removes the socket once the wrapper is gone, so a job is
  read dead first, then its exit file, and nothing of its group is left by then. "Dead" is
  `Holder.Process`'s: the wrapper's pid, recorded with its start time as it was held, gone,
  the socket absent or stale, and nothing of the group running (F-921): a command that ignores
  the hang-up outlives a wrapper killed alone, and its job is live. The timer does not outlive
  it, so past the row's deadline the settle ends that group itself, with the end `timeout`. A
  run's wait for the end runs on the host (`Holder.Process.await_dead/4`), one shell for the
  whole wait.

      {:ok, jobs} = Jobs.start_link(dir: dir, copies: copies, on_late_end: &route/1,
        hosts: %{"box" => %{programs: p, dir: "/srv/caf"}})
      Jobs.run(jobs, "j7", %{host: "box", project: "web", name: "fix-login"}, worktree,
        ["/usr/bin/make", "test"], timeout: 600_000, fetch: ["coverage.json"])
      #=> {:ok, %{exit: 0, log: "...", fetch: :done}}
  """

  use GenServer
  require Logger

  alias CodingAgentFramework.Store.{Places, Skip}
  alias CodingAgentFramework.{Acts, Copies, Holder, Programs, Reader, Scheduler, Shell, Store}
  alias CodingAgentFramework.Copies.{Held, Keep}
  alias CodingAgentFramework.Jobs.{Database, Forwards, History, Holds, Table}

  @call 5_000
  @log_max 16_384
  # How long past the call's deadline a read waits for the host to end the job itself.
  @grace 5_000
  # $1..$9: the copy, the log, the exit file, the timeout in seconds, kill, sleep, mkdir, mv,
  # the lease id (empty with no lease); then the job's argv. Under a lease, `mkdir` of
  # `<exit>.fence` picks who decides the start: this wrapper, which then runs only with its own
  # id, or `Jobs`, which settles it never run. `mkdir` of `<exit>.won` picks the one writer of
  # the exit file. It is written to `<exit>.tmp` and moved into place, so no reader sees it
  # half written (F-456).
  @wrapper ~S"""
  c=$1 l=$2 e=$3 t=$4 k=$5 s=$6 m=$7 v=$8 f=$9; shift 9
  if [ -n "$f" ]; then
    "$m" "$e.fence" 2>/dev/null || exit 0
    read -r x < "$e.lease" && [ "$x" = "$f" ] || exit 0
  fi
  ( "$s" "$t"; "$m" "$e.won" 2>/dev/null || exit 0
    echo timeout > "$e.tmp"; "$v" -f "$e.tmp" "$e"; "$k" -KILL -- "-$$" ) \
    </dev/null >/dev/null 2>&1 &
  ( cd "$c" && exec "$@" ) </dev/null >>"$l" 2>&1
  x=$?
  "$m" "$e.won" 2>/dev/null || { wait; exit 0; }
  echo "$x" > "$e.tmp"
  "$v" -f "$e.tmp" "$e"
  "$k" -KILL -- "-$$"
  exit "$x"
  """
  # How long a read of `Jobs`' host work (its start's sweep, a settle) waits on the host.
  @settle_read 2_000
  # How long the server may take to make, drop or list a job's databases (F-906). Each writes
  # files, so a host whose disk is loaded takes far longer than for a read. None runs in `Jobs`.
  @database 30_000
  # How long the compare of a job's copy may take when its end is read late (F-894).
  @late_compare 15_000
  # How long a run keeps its numbered copy with nobody at work for it (F-923).
  @hold_bound 30 * 60_000
  @ended ~w(exited timedout canceled lost refused interrupted)
  # The ends read from the host: the job ran.
  @host_ends ~w(exited timedout canceled lost)
  # A row in one of these may still start, or runs, or ran with its end not yet read.
  @open ~w(asked starting running)
  # $1 ps, $2 kill, $3 mkdir, $4 the exit file, $5 the wrapper's pid, $6 its start time, $7 its
  # record's file, $8 sleep, $9 the wait between TERM and KILL in seconds, $10 the end it writes:
  # `canceled`, or `timeout` for a job whose own timer died with its wrapper (F-921). A wrapper
  # that runs has its timer, so the second does nothing to it (`live`).
  #
  # While the wrapper runs: it takes the exit file's turn and writes `canceled`, as the
  # timeout's timer writes `timeout`, then kills the group the wrapper leads. A turn the job's
  # own end took first is left to it (`ended`); one this cancel took earlier is killed again.
  #
  # Once the wrapper is gone, only a group read as the job's own is signaled, and it is read
  # again before the KILL (F-921). No wrapper is left to end that group, so it is signaled
  # whoever took the turn. A busy host may cut this shell at any step (F-1042). So a TERM that
  # went leaves `<exit>.term`, and a try that finds it sends no TERM again: it goes on to the
  # KILL. When the TERM went is not known, so that try gives the whole wait too, beside its
  # first read. `sent` is printed once a signal went, and never after a read that failed.
  @cancel Holder.Process.group_sh() <>
            ~S"""
            p=$1 k=$2 e=$4 q=$5 f=$7 z=$8 w=${10} d=
            if [ -d "$e.term" ]; then "$z" "$9" </dev/null >/dev/null 2>&1 & d=$!; fi
            t=$(caf_start "$p" "$q") || { printf '%s\n' "$t"; exit 1; }
            if [ "$t" = "$6" ]; then
              [ "$w" = canceled ] || { echo live; exit 0; }
              if "$3" "$e.won" 2>/dev/null; then
                echo canceled > "$e" || exit 1
              else
                x=; read -r x < "$e" 2>/dev/null
                [ "$x" = canceled ] || { echo ended; exit 0; }
              fi
              "$k" -KILL -- "-$q" && echo sent
              exit
            fi
            [ "$t" = gone ] || { echo gone; exit 0; }
            ours() {
              case $(caf_group "$p" "$k" "$q" "$f") in
                live) ;;
                gone|old) echo "$1"; exit 0 ;;
                *) echo 'group not read'; exit 1 ;;
              esac
            }
            if [ -z "$d" ]; then
              ours gone
              ! "$3" "$e.won" 2>/dev/null || echo "$w" > "$e" || exit 1
              "$k" -TERM -- "-$q" && "$3" "$e.term" || exit 1
              "$z" "$9"
            else
              wait "$d"
            fi
            ours sent
            "$k" -KILL -- "-$q" && echo sent
            """
  # How long a group whose wrapper is gone has between a cancel's TERM and its KILL.
  @term_wait 1_000
  # $1 the exit file, read once the job is dead (`Holder.Process`): its process gone and its
  # socket dead, so nothing of the job writes it after.
  @exit ~S"""
  if [ -e "$1" ]; then read -r x < "$1"; echo "end $x"; else echo 'end none'; fi
  """
  # $1 the lease file, $2 the lease id: written whole before the start is sent, in the
  # directory the copy's start made, so the wrapper reads it whole.
  @fence ~S"""
  echo "$2" > "$1"
  """
  # $1 the fence: `Jobs` takes it, or finds the wrapper took it first. The wrapper makes a
  # directory and `Jobs` a file, each only where nothing is, so the fence itself says whose it
  # is. A read whose answer was cut is asked again, and must find its own mark (F-922).
  @revoke ~S"""
  (set -C; : > "$1") 2>/dev/null
  if [ -f "$1" ]; then echo revoked; elif [ -d "$1" ]; then echo taken; fi
  """
  @lease_wait 300_000
  # How long past its wait a queued lease is waited for (F-653): the `Scheduler` ends the request
  # at the wait, so its refusal, which may keep the run's place, is what the caller reads.
  @lease_slack 2_000
  # The longest one wait on a pool job's host lasts (F-387): a host gone quiet is found within it.
  @lease_read 15_000
  @history_keep 20
  # A week, in ms (F-386).
  @template_keep 7 * 24 * 3_600_000
  # A day, in ms (F-576): `start/6`'s longest timeout.
  @max_timeout 24 * 3_600_000

  @typedoc "A job's place. `copy` names its copy; without it, `name` does (F-923)."
  @type where :: %{
          required(:host) => String.t(),
          required(:project) => String.t(),
          required(:name) => String.t(),
          optional(:copy) => String.t() | nil
        }

  @doc """
  Starts the part. Options: `:dir`, a directory of this machine of its own (the table);
  `:copies`, the `Copies` server; `:hosts`, each host's name to `%{programs: programs, dir:
  dir}`, its `Programs` (with `dtach`, `sh`, `env`, `rm`, `kill`, `sleep`, `mkdir`, `tail`, `ps`,
  and for the copy `flock`, `rsync` and `git`) and its framework directory, and on a pool host
  with a database `postgres:`, the file that names its server (`run/6`'s `:db`; F-372); `:on_late_end`, a function
  of one argument that is handed each late end and answers `:ok` or `{:unknown, reason}`; and
  optionally `:interval` (ms between settles of the owed rows; without it, they settle only at
  its start and at `cue/2`), `:notify`, a function of one cue: after each write of a row it
  gets `%{topic: "jobs", ids: [id]}`, and once at the end of its start, `%{topic: "jobs"}`, which
  names every row; `:scheduler`, the instance's `Scheduler`, which every
  run then asks for a lease first, and `:nice`, the CPU niceness by lease class and `:default`
  (`%{heavy: 15, default: 10}`): each job starts at its lease's class's, or the default, under
  `Holder.Process.hold/4`'s `nice:`, on its own host (F-312). None by default: a job runs at
  what its host's launcher runs at. A host whose programs name no `nice` runs the job so too,
  and with `:acts`, the instance's `Acts`, that start is a row, actor `jobs`, target
  `job:<id>`, act `unlowered`, outcome `not_verified`, reason `{:no_program, :nice}`. And
  `:history_keep`, how many `run_history` rows each key and host keeps (20 by default, F-369),
  and how many ended holds of numbered copies each project and host keeps (F-923);
  one that is not a positive integer stops the start with `{:bad, :history_keep}`. And
  `:template_keep`, the ms a database template no clone was made from for is kept past, unless
  it is the newest of its migrations (a week by default, F-386); one that is not a positive
  integer stops the start with `{:bad, :template_keep}`. And `:hold_bound`, how long a run keeps
  its numbered copy with no process at work for it and no open job, in ms (30 minutes by default,
  F-923); one that is not a positive integer stops the start with `{:bad, :hold_bound}`. And `:pool_lost`, the pool's `lost`
  (ms, `CodingAgentFramework.Hosts.pool/1`'s, as the `Scheduler` has it), without which no pool
  job runs (F-387); one that is not a positive integer stops the start with `{:bad,
  :pool_lost}`. The instance's name, which every
  database it makes holds, is in the file `instance` under `:dir` (F-386).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `jobs`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(jobs)

  @doc """
  Runs `argv` as job `id` (a socket name: letters, digits, `-`, `_`) in the copy `where` names
  of `worktree`. Options: `:timeout` (ms), the job's, kept on the host and the call's deadline;
  `:sync_timeout` and `:lock_wait` (ms) for the sync, and `:first_sync_timeout` (ms) for a sync
  to a copy with none completed on its host (`Copies.Held.ready/4`, F-711); `:start_timeout`
  (ms) for dtach's reply;
  `:env`, the job's whole environment as `{name, value}` pairs; `:reaper`; `:interval` (ms)
  between reads that failed; `:log_bytes`, the tail's size; `:fetch`, the paths to bring back,
  relative to the worktree. The fetch's rsync has the sync's timeout and lock wait. With a
  `scheduler:`, `:lease` (`%{class: class, module: module, units: units}`, the class one of
  `:landing`, `:delegate`, `:heavy`) and `:lease_wait` (ms a queued lease is waited for, 300 000
  by default); without `:lease` the run is refused `{:bad, :lease}` before any row is written.
  `:first` (F-414): the wall-clock ms of the first ask of the run this job asks again for, after
  a stop told its caller to ask again; the request carries it, so the `Scheduler` keeps the
  run's place among its module's requests (`Scheduler`'s `first`). One that is not an integer
  is refused by the `Scheduler`, `{:refused, {:lease, {{:bad, :first}, at}}}`.
  A pool lease (F-387, "A pool job" above) is `%{where: :pool, needs: needs, key: key, class:
  class, module: module, units: units}`, `needs` as `CodingAgentFramework.Pool.Place.needs/1`
  reads them and `key` the run's history key or nil; `where` then names no host (one it names
  is not read). It may name `place:`, its run's place key (F-653, the `Scheduler`'s `place`): a
  wait that ends under it keeps the run's place for the next job's request under the key,
  and answers `{:refused, {:lease, {reason, at, %{place: key, until: ms}}}}`. A queued lease is
  waited for 2 s past `:lease_wait`, so that refusal is what the call answers, not
  `unanswered`. That wait is one clock from the ask (F-874): the request stays in the mailbox of
  a `Scheduler` that reads late, and one not read within the whole wait is refused
  `{:refused, {:lease, {:caller_gone, at}}}`. `:lease_read` (ms, 15 000 by default) bounds each wait on its host. Without a
  `scheduler:` or a `:pool_lost` it is refused `:no_pool`, and one too long for the pool
  `:too_long_for_pool`, before any row:

      Jobs.run(jobs, "run-toolu_7-1", %{project: "web", name: "fix-login"}, worktree,
        ["/usr/bin/mix", "test"], timeout: 600_000, run: "run-toolu_7",
        lease: %{where: :pool, needs: %{cores: 4}, key: "^mix test", class: :heavy,
                 module: "web", units: %{}})
      #=> {:refused, {:placement, :host_away}}
  `:alone` (default false): refused `{:copy_busy, other}` while the copy has another job not
  yet read ended (one job per copy, above). `:history` (F-369): the heavy entry's key the run's
  time is kept under once its call reads its end ("Its history" above); a key that is not a
  non-empty string is `{:refused, {:bad, :history}}` before any row. `:run` (F-371): the run the
  job is a grant of, a non-empty string, when its caller grants a run again as a new job ("A
  run's fence" above); without it the job is its own run. One that is not is `{:refused, {:bad,
  :run}}` before any row. `:caller` (F-759): who asked for the job, a string kept on its row as
  `caller`, such as a wrapper's pid and start time. `:owner` (F-879): the agent proven to own the
  run, a string kept on its row as `owner`, which `Own.prove/3` reads. `:tell` (F-874): a function of one term,
  called in the caller's process: `{:queued, queued}` with the `Scheduler`'s answer once the
  lease request was read and waits, `{:granted, lease}` once the job has its lease, and `:sending`
  right before the first act that may start the job. An unknown answer with no `:sending` told before it sent nothing and never will. `:local` (F-619): for a pool lease, the holder `{kind, key}` its
  caller holds a run on the workstation by. The pool may then grant the workstation, under
  that holder: nothing is placed or sent, the row ends `refused` with reason `local` (it took
  the run's fence), and the call answers `{:ok, %{local: lease}}`, for its caller to run. A caller
  on a pool host names that host too (F-891), `%{host: name, holder: {"host_run", key}}`: the same
  holds for a grant there, and on any other host the job runs as ever.

  `:beside` (F-611, F-615, `model/tla/Beside.tla`): absolute paths of sibling checkouts on
  this machine, which a build in the copy reads beside its own top level. The job's copy is a
  group, `<dir>/copies/<project>/<copy>` on its host, and the job runs in its own tree there,
  named as the project's checkout folder (`CodingAgentFramework.Copies.own_tree/2`). Each
  sibling is synced into the tree of the group named by its last folder, before the job's own
  tree, under the group's turn (`CodingAgentFramework.Copies.Held.ready/4`). One out of shape,
  named as the project's own tree, or named twice is `{:refused, {:bad_beside, path, why}}`
  before any row (`CodingAgentFramework.Copies.beside/2`), and so is a project with no
  checkout, `{:refused, {:no_checkout, project}}`; a sibling whose sync is refused refuses the
  job `{:refused, {:beside, name, reason}}`, and nothing ran.

  `:forwards` (F-330, `CodingAgentFramework.Jobs.Forwards`): sockets of this machine the job
  reaches on its host, each `%{unix: path, env: env}` or `%{tcp: {host, port}, env: env}`,
  `env` the `{name, value}` pairs the job reads it from (`:path`, `:dir`, `:host`, `:port`, or
  a string as it is). They come up, over the job's own ssh, before the start is sent, and end
  with the job. One that does not is `{:refused, {:forward, reason}}`, and nothing ran; a shape
  it cannot read is `{:refused, {:bad, :forwards}}` before any row. A database the job finds
  by a directory and a port, whose socket is `/run/user/1000/x/.s.PGSQL.55434`:

      Jobs.run(jobs, "j8", where, worktree, ["/usr/bin/mix", "test"], timeout: 600_000,
        forwards: [%{unix: "/run/user/1000/x/.s.PGSQL.55434",
                     env: [{"PGHOST", :dir}, {"PGPORT", "55434"}]}])

  `:db` (F-372, `CodingAgentFramework.Jobs.Database`, `model/tla/Clone.tla`): `%{template:
  paths, migrate: argv}`, a database of the job's own on its host's PostgreSQL server, which
  the host's entry names as `postgres:` (the file the host module writes,
  `/etc/caf-host/postgres`). `paths` are the files in the worktree the migrations are (a
  directory is every file under it), and `argv` the app's migrate command. Their digest names
  a template, `caf_<instance>_tpl_<digest>`, built on the host once if missing: once the copy
  is synced, `argv` runs in it, with the job's `:env` and a fresh database's `PGHOST`, `PGPORT`
  and `PGDATABASE`, for at most `:timeout`; then the database is marked a template and takes
  its name. The job's clone, `caf_<instance>_job_<id>`, is made from it before the start is
  sent, and the job gets its `PGHOST` (the socket's directory), `PGPORT` and `PGDATABASE`.
  `<instance>` is this `Jobs`' own name (`start_link/1`), so two instances on one server share
  no database (F-386); an `id` is then at most 46 bytes.

  `%{template: [], migrate: []}` asks for an empty clone (F-411): the same
  `caf_<instance>_job_<id>`, made fresh from the server's `template0`, with no tables. No
  template is built, kept or retired for it, so it is never refused `template_busy`; its
  variables, its prefix, its drop and the sweep are as any clone's. Half of it, paths with no
  command or a command with no paths, is `{:refused, {:bad, :db}}`.

  Either shape may add `when: :host_has_server` (F-713, `Clone.tla`'s shape Hosts), for a pool
  job whose grant may name a host with no server: there, the server's file not being there,
  the job runs with no clone and none of the variables below, so its own config reads its
  database elsewhere or does without. On a host with a server it is as without `when`. Any
  other answer of the host's read refuses it as it refuses any `db:`.

  The job also gets `CAF_DB_PREFIX` (F-408): `caf_<instance>_x<hash>_`, 23 bytes, the hash
  the first 8 hex digits of a SHA-256 of `id`. It connects as the server's one role, its
  bootstrap superuser, so it may make and drop databases; one it makes for itself (a fresh
  database per test run, say) is named with the prefix, followed by at most 40 bytes. A job
  that ends sessions should end only those of its own database, `WHERE datname =
  current_database()`, as another run's are on the same server. Two ids may hash alike: a
  job whose prefix another row naming a clone has is refused `{:refused, {:db,
  {:prefix_taken, other_id}}}` before its clone, nothing having run. `other_id` is `:sweep` while
  a late sweep drops what an earlier job of that prefix left.

  The clone, and every database whose name begins with the prefix, are dropped once the row
  holds the job's end, whatever ended it, and tried again at each settle. At its start `Jobs`
  sweeps each such host, only its own names: every clone and every prefix whose job is not
  open, every cut build, and every template no clone was made from for `:template_keep` that
  is not the one
  last used of its project's `paths`. Until that sweep ended, a run is refused `{:refused,
  :sweeping}` before anything of it is written, so the sweep never drops what a run makes. A new
  digest makes a new template and leaves the old one to that sweep. A server too busy to answer
  the start's sweep is named in the log, and a later settle drops there each clone and prefix that
  no row names (F-1048). The names of before F-386 (`caf_job_<id>`, `caf_tpl_<digest>`) are swept
  at a start the same way, by the job's id for a clone, and none is made again. Before any row, a
  shape it cannot read is `{:refused, {:bad, :db}}` and a path not there `{:refused, {:db, {:no_files,
  paths}}}`. After the sync, nothing having run: `{:refused, {:db, :no_server}}` (the entry
  names no file, or the host has none; never for `when: :host_has_server`), `{:refused, {:db, :template_busy}}` (another run builds
  the template now: decided, it is refused at once, not waited for), `{:refused, {:db,
  {:migrate, status, tail}}}`, `{:refused, {:db, {:clone, output}}}`, or `{:unknown, {:db,
  reason}}` when the host did not answer a step; the row is then `refused`.

      Jobs.run(jobs, "j9", where, worktree, ["/usr/bin/mix", "test"], timeout: 600_000,
        db: %{template: ["priv/repo/migrations"], migrate: ["/usr/bin/mix", "ecto.migrate"]})
  """
  @spec run(GenServer.server(), String.t(), where, String.t(), [String.t()], keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def run(jobs, id, where, worktree, argv, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    start = Keyword.get(opts, :start_timeout, 5_000)
    paths = Keyword.get(opts, :fetch, [])

    forwards = Keyword.get(opts, :forwards, [])

    history = Keyword.get(opts, :history)

    db = Keyword.get(opts, :db)

    run = Keyword.get(opts, :run)

    tell = Keyword.get(opts, :tell, fn _what -> :ok end)

    with :ok <- named(paths),
         :ok <- Forwards.check(forwards),
         :ok <- Database.check(db),
         :ok <- history_key(history),
         :ok <- run_name(run),
         {:ok, config} <- call(jobs, {:config, :run}),
         {:ok, beside} <- beside(config, where, Keyword.get(opts, :beside, [])),
         {:ok, digest} <- digest(db, config.instance, id, worktree),
         {:ok, ask} <- lease_request(config, id, where, opts),
         :ok <- pool_bound(config, ask, start + timeout),
         {:ok, ctx} <- before_row(config, id, where, start, ask),
         alone = Keyword.get(opts, :alone, false),
         numbered = Keyword.get(opts, :numbered, false),
         # A numbered copy is the run's own, so no other run's job makes it busy (F-923).
         shared = alone and not numbered,
         caller = Keyword.get(opts, :caller),
         row = row(id, where, worktree, argv, ctx),
         row = Map.merge(row, %{history: history, run: run, caller: caller}),
         row = Map.put(row, :owner, Keyword.get(opts, :owner)),
         row = if(alone, do: Map.put(row, :changed, "owed"), else: row),
         # A pool job's copy is known only once the grant names its host: checked there.
         :ok <- call(jobs, {:ask, row, self(), shared and ctx != nil}),
         {:ok, lease} <- lease(jobs, id, config.scheduler, ask, opts, shared),
         :ok <- not_local(jobs, id, ask, lease),
         {:ok, where, ctx} <- placed(jobs, config, {id, where, start}, ctx, lease),
         {:ok, where, ctx} <-
           if(numbered,
             do: picked(jobs, config, {id, run || id, worktree, start}, where, lease),
             else: {:ok, where, ctx}
           ) do
      # F-629: the row keeps why, with the end of what the stage printed.
      refused = fn {_, why} = answer ->
        put(jobs, id, refused_row(why))
        answer
      end

      claimed(jobs, run || id, where, id, refused, fn ->
        with ready = Keyword.put(opts, :beside, beside),
             {:ok, %{record: record}} <- Held.ready(ctx, worktree, ready, refused),
             :ok <- keep_record(jobs, id, record),
             {:ok, db_env} <- database(jobs, config, ctx, {id, where}, {db, digest}, opts),
             :ok <- fence(jobs, ctx, id, lease),
             {:ok, fwd} <- forward(jobs, ctx, id, forwards, start, opts) do
          now = now()
          deadline = now + start + timeout
          # The call's own reads wait on the monotonic clock; the row keeps `deadline` on OS time,
          # which outlives a restart (F-218).
          bound = mono() + start + timeout
          secs = :erlang.float_to_binary(timeout / 1000, decimals: 3)
          %{kill: k, sleep: s, mkdir: m, mv: v} = ctx.programs.paths
          args = ["caf-job", ctx.path, ctx.log, ctx.exit, secs, k, s, m, v, lease_id(lease)]
          put = &put(jobs, id, &1)
          interval = Keyword.get(opts, :interval, 200)

          check = lease_check(config.scheduler, lease)

          # dtach's held reply: the job is live. Its reply cut: the host is read until the deadline.
          read = fn
            :reply -> {:ok, :live}
            :cut -> retry(bound, interval, fn -> cut_read(ctx, lease, @call) end, check)
          end

          # The row leaves `asked` only while it is still `asked`: a restart, or the end of this
          # process, that made it `interrupted` ended its lease, so nothing is sent.
          starting = %{
            state: "starting",
            start_until: now + start,
            deadline: deadline,
            began: now
          }

          starting = Map.put(starting, :log, ctx.log)

          nice =
            lowered(config, ctx, id, where.host, nice(config.nice, Keyword.get(opts, :lease)))

          env = Keyword.get(opts, :env, []) ++ fwd.env ++ db_env

          answer =
            with :ok <- still_up(jobs, ctx, id, fwd),
                 :ok <- not_held(jobs, ctx, id, check),
                 :ok <- unsent(put, advance(jobs, ctx, id, starting)),
                 :ok <- unsent(put, Held.starting(ctx, &started(put, &1))),
                 _told = tell.(:sending),
                 held = Held.hold(ctx, @wrapper, args, argv, env, nice),
                 {:ok, :running} <- Held.settle(ctx, held, now + start, read, &started(put, &1)),
                 job = %{alone: alone, record: record, worktree: worktree} do
              to_end(ctx, job, {bound, interval, check}, put, opts)
            end

          told(config.scheduler, lease, answer)

          # The call's hold of the forward ends before it answers (F-330): a job whose end it read
          # has its forward ended now; one that may still run keeps it, ended on the host with it.
          Forwards.close(fwd.conn, ctx, settled?(answer))
          owe(answer, jobs, id)
        end
      end)
    end
  end

  # The job's end, waited for on its host and written, then its answer: `run/6`'s, and
  # `await/3`'s.
  defp to_end(ctx, job, {bound, interval, check}, put, opts) do
    slice = Keyword.get(opts, :lease_read, @lease_read)

    with {:ok, value} <- wait_end(ctx, bound, interval, check && {check, slice}),
         except = Map.keys(job.record),
         changed = changed(ctx, job.alone and value, except, Held.copy_opts(opts)),
         :ok <- put_end(ctx, put, value, changed),
         do: ctx |> given(ended(value), job, opts) |> with_changed(changed)
  end

  defp given(ctx, ended, job, opts) do
    fetch = fn -> fetch(ctx, job.worktree, job.record, opts) end
    answer(ctx, ended, fetch, Keyword.get(opts, :log_bytes, 16_384))
  end

  @doc """
  Withdraws job `id` while nothing of it was sent (F-913, `model/tla/LostJob.tla`'s `Back`): a
  run that goes back to its older job gives up the newer one it asked for. The check and the
  write are one step in `Jobs`' process, as the send is, so of the two the first wins.

  `{:ok, :withdrawn}`: the row is `refused` `withdrawn`, or it held a refusal already, and
  nothing of it is sent any more; a lease it held is released. No end is handed on, since the
  run goes on. `{:refused, {:sent, state}}`: its start was sent, or it was granted the
  workstation, so it is the run's job. `{:refused, {:no_job, id}}`, or `{:unknown, reason}`.

      Jobs.withdraw(jobs, "run-toolu_7-2")
      #=> {:ok, :withdrawn}
  """
  @spec withdraw(GenServer.server(), String.t()) ::
          {:ok, :withdrawn} | {:refused, term} | {:unknown, term}
  def withdraw(jobs, id), do: call(jobs, {:withdraw, id})

  @doc """
  Waits for the end of job `id` again, as the call that sent it did, once that call answered
  `{:unknown, {:lost, fence}}` or gave up (F-913). It answers as `run/6` does, its fetch
  included, and the row's end is no longer owed while it waits. A row that holds its end
  already is answered from it. It sends nothing. Options, as `run/6`'s: `:interval`,
  `:lease_read`, `:log_bytes`, `:sync_timeout` and `:lock_wait`.

  It is refused `{:not_sent, id}` for a job whose start was not sent, `{:cancel_asked, id}`
  for one asked to stop, `{:awaited, id}` while another call waits for it, `{:no_job, id}`,
  and as a host that cannot be reached is.

      Jobs.await(jobs, "run-toolu_7-1", sync_timeout: 60_000)
      #=> {:ok, %{exit: 0, log: "...", fetch: :done, changed: :not_compared}}
  """
  @spec await(GenServer.server(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def await(jobs, id, opts) do
    # The host comes first: one not reached leaves the row owed, as it was.
    with {:ok, config} <- call(jobs, {:config, :run}),
         {:ok, row} <- row_of(jobs, id),
         :ok <- if(sent?(row), do: :ok, else: {:refused, {:not_sent, id}}),
         {:ok, ctx} <- context_of(config, id, row, @call, :reach),
         {:ok, row} <- call(jobs, {:await, id, self()}) do
      claimed(jobs, row.run || id, row, nil, & &1, fn ->
        case await_row(jobs, config, ctx, row, opts) do
          # `Jobs` read the end first: the row holds it.
          {:unknown, {:settled, _state}} ->
            with {:ok, row} <- row_of(jobs, id), do: held(ctx, row, opts)

          answer ->
            owe(answer, jobs, id)
        end
      end)
    end
  end

  defp await_row(jobs, config, ctx, %{state: state} = row, opts) when state in @open do
    # The row's deadline is on OS time, as it outlives a restart (F-218).
    bound = mono() + max(row.deadline - now(), 0)

    check =
      if config.scheduler && row.lease, do: fn -> Scheduler.lease(config.scheduler, row.lease) end

    wait = {bound, Keyword.get(opts, :interval, 200), check}
    put = &put(jobs, row.id, &1)

    with {:ok, :running} <- await_start(ctx, row, wait, put),
         do: to_end(ctx, kept_job(row), wait, put, opts)
  end

  defp await_row(_jobs, _config, ctx, row, opts), do: held(ctx, row, opts)

  # A start whose reply was cut is settled first, as a restart settles it.
  defp await_start(_ctx, %{state: "running"}, _wait, _put), do: {:ok, :running}

  defp await_start(ctx, row, {bound, interval, check}, put) do
    read = fn ->
      case settle_row(ctx, row, @call, put) do
        {:unknown, _} = unread -> unread
        settled -> {:ok, settled}
      end
    end

    with {:ok, settled} <- retry(bound, interval, read, check), do: settled
  end

  # The answer of a row that holds its end.
  defp held(_ctx, %{stale: fence}, _opts) when is_integer(fence), do: {:unknown, {:stale, fence}}
  defp held(_ctx, %{state: "refused", reason: why}, _opts), do: {:refused, why}

  defp held(ctx, row, opts),
    do: ctx |> given(row, kept_job(row), opts) |> with_changed(changed(row))

  # What the call that sent the job knew of it, from its row.
  defp kept_job(row) do
    record = with {:refused, _no_record} <- record(row), do: {:ok, %{}}
    {:ok, record} = record
    %{alone: row.changed == "owed", record: record, worktree: row.worktree}
  end

  @doc """
  Starts `argv` as a job of key `key` and answers its id at once, before anything is sent
  (F-576, `model/tla/Job.tla`). The job then runs as `run/6` runs it, in a process of this
  part's own, under a new id, `job-` and 16 hex digits.

  `key` is the client's opaque string, a non-empty one: while a row of it is not ended the start
  is refused `{:refused, {:live, id}}`, so one key has at most one live job, and once that row
  ends the key starts again. The check and the row's write are one step in `Jobs`' process, and
  the table's index refuses a second live row of a key as well.

  `:timeout` (ms) is required, at most a day (`max_timeout/0`): a day holds the longest checks
  a client runs, and bounds how long a hung job keeps its key. One out of range is `{:refused,
  {:bad, :timeout}}`, and a key that is not a non-empty string `{:refused, {:bad, :key}}`.
  `:starter`, the agent that started it, is kept on the row and handed to `:on_end`. Every
  other option is `run/6`'s.

  `read/2` reads the job; `cancel/2` ends it. Its end wakes its starter once, through the
  embedding app's `:on_end` (`start_link/1`).

      Jobs.start(jobs, "check-42", %{host: "box", project: "web", name: "fix-login"}, worktree,
        ["/usr/bin/make", "check"], timeout: 7_200_000, fetch: ["report.json"],
        starter: "app-main")
      #=> {:ok, "job-5f0c3a9e12b4d7c6"}
  """
  @spec start(GenServer.server(), String.t(), where, String.t(), [String.t()], keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def start(jobs, key, where, worktree, argv, opts) do
    timeout = Keyword.get(opts, :timeout)

    cond do
      not (is_binary(key) and key != "") -> {:refused, {:bad, :key}}
      not (is_integer(timeout) and timeout in 1..@max_timeout) -> {:refused, {:bad, :timeout}}
      true -> call(jobs, {:start, key, where, worktree, argv, opts})
    end
  end

  @doc "The longest `:timeout` `start/6` takes, in ms: a day."
  @spec max_timeout() :: pos_integer
  def max_timeout, do: @max_timeout

  @doc """
  Job `id` as a client reads it (F-576): `{:ok, %{id, key, starter, state, reason, exit, log,
  fetch, host}}`, `{:refused, {:no_job, id}}`, or `{:unknown, reason}`. `reason` is nil until
  the row holds an end, then one of `done` (exit 0), `failed` (another exit), `not_run`
  (refused or interrupted before it started), `timeout`, `canceled` and `host_lost` (no exit
  file). `exit` is the exit code or nil, `log` the log's path on its host, and `fetch` `%{"fetched" => paths}` or `%{"not_fetched" => why}`
  once the end was read. No queue position is kept.

      Jobs.read(jobs, "job-5f0c3a9e12b4d7c6")
      #=> {:ok, %{state: "exited", reason: "done", exit: 0, fetch: %{"fetched" => ["report.json"]},
      #      key: "check-42", ...}}
  """
  @spec read(GenServer.server(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def read(jobs, id), do: with({:ok, row} <- row_of(jobs, id), do: {:ok, view(row)})

  @doc """
  Says whether a job refused before its command ran may pass when asked again unchanged
  (`:wait`), or needs a change first (`:final`). It reads the `why` of `{:refused, why}` from
  `run/6` (F-629). Nothing asks again on its own: the caller decides.
  A refused job keeps its row, except one refused `:sweeping`, so it is asked again under a new id.

  `:wait`, since what refused it ends by itself:

    * the copy's turn: `{:turn_held, holder, until}` (another run holds it), `{:cut, until}`
      (a cut sync's turn, free at `until`), `{:turn, holder, state}`, `{:copy_busy, job}`;
    * a host-side lock held past the wait: `{:sync, {:lock, wait}}`, `{:setup, tree, {:lock,
      wait}}`;
    * an answer that never came or a lost connection (ssh's status 255): `{:sync, {:git, step,
      255, out}}`, `{:sync, {:status, 255, out}}`, `{:setup, tree, {:status, 255, out}}`, a sync
      or setup `{:timeout, _}`, `{:host, {:unknown, why}}`;
    * the pool: `{:placement, why}` unless `refused_by/1` says that the run is refused
      everywhere, `{:lease, why}`, `{:fence, other}`, `{:start, :not_held}`;
    * a sibling's sync refused for one of these, `{:beside, name, why}`;
    * `Jobs`' start, whose sweep has not ended yet: `:sweeping`;
    * a late sweep that drops what an earlier job of the prefix left: `{:db, {:prefix_taken,
      :sweep}}` (F-1048). A prefix that another row has is `:final`.

  `:final` for any other: a git or rsync step that failed with its own status (`{:sync, {:git,
  step, status, out}}`, `{:sync, {:status, status, out}}`), a copy whose check found tracked
  files that are not the worktree's (`{:sync, {:copy_differs, paths}}`: a file rsync takes as
  sent stays so until its worktree file changes), a setup step that failed (`{:exit,
  status, out}`), lacks a key file (`{:no_key, path}`) or ended without its verdict, as when it
  was killed (`{:status, status, out}`), the start's own steps (`{:host, …}`, `{:forward, …}`,
  `{:db, …}`), the worktree's own git (`{:index, …}`, `{:git, …}`), and a run that already
  ended (`{:run_ended, job}`).

      iex> CodingAgentFramework.Jobs.refusal_class({:turn_held, "run-7", nil})
      :wait
      iex> CodingAgentFramework.Jobs.refusal_class({:setup, "app_alpha", {:exit, 3, "npm error\\n"}})
      :final
      iex> CodingAgentFramework.Jobs.refusal_class({:sync, {:lock, 30_000}})
      :wait
      iex> cut = {:timeout, %{ms: 59_613, step: :reset, took: [head: 41]}}
      iex> CodingAgentFramework.Jobs.refusal_class({:sync, cut})
      :wait
  """
  @spec refusal_class(term) :: :final | :wait
  def refusal_class(:sweeping), do: :wait
  def refusal_class({:db, {:prefix_taken, :sweep}}), do: :wait
  def refusal_class(why) when elem(why, 0) in [:turn_held, :cut, :turn, :copy_busy], do: :wait
  def refusal_class({:sync, why}), do: step_class(why)
  def refusal_class({:setup, _tree, why}), do: step_class(why)
  def refusal_class({:beside, _name, {:sync, why}}), do: step_class(why)
  def refusal_class({:beside, _name, why}), do: refusal_class(why)

  def refusal_class({:placement, _why} = refused),
    do: if(match?({:run, _name}, refused_by(refused)), do: :final, else: :wait)

  def refusal_class({:host, {:unknown, _}}), do: :wait
  def refusal_class(why) when elem(why, 0) in [:lease, :fence], do: :wait
  def refusal_class({:start, :not_held}), do: :wait
  def refusal_class(_why), do: :final

  defp step_class({:lock, _wait}), do: :wait
  defp step_class({:timeout, _at}), do: :wait
  defp step_class({:git, _step, 255, _out}), do: :wait
  defp step_class({:status, 255, _out}), do: :wait
  defp step_class(why) when is_tuple(why), do: refusal_class(why)
  defp step_class(_why), do: :final

  # What every host would refuse the run for: the project's checkout and the copy's names.
  @run_refused ~w(no_checkout bad_checkout bad_name bad_tree)a
  # What one host refused the run for, as far as is known.
  @pair_refused ~w(no_facts no_program no_locale other_locale old_rsync old_git other_netcat
                   no_host copy_busy held)a

  @doc """
  What a pool job's refused placement closes, and the reason's known name (F-891, `Pool.tla`'s
  `Refuse`). `why` is the reason in `run/6`'s `{:refused, why}`: `{:placement, reason}`, or
  `{:start, :not_held}`.

    * `{:run, name}`: every host would refuse this run, so it ends.
    * `{:host, name}`: the host did not answer, so it takes no run until its next beat.
    * `{:pair, name}`: the host refused this run, and takes others. This run is not granted it
      until its next beat. A reason that is not listed here counts as this one, named `:unknown`:
      its cause may be the host's or the run's.

      iex> alias CodingAgentFramework.Jobs
      iex> Jobs.refused_by({:placement, {:no_checkout, "p"}})
      {:run, :no_checkout}
      iex> Jobs.refused_by({:placement, :host_away})
      {:host, :host_away}
      iex> Jobs.refused_by({:placement, {:no_facts, "a", ["/etc/x"]}})
      {:pair, :no_facts}
      iex> Jobs.refused_by({:placement, {:new_reason, "/some/path"}})
      {:pair, :unknown}
  """
  @spec refused_by({:placement, term} | {:start, :not_held}) :: {:run | :host | :pair, atom}
  def refused_by({:start, :not_held}), do: {:host, :not_held}
  def refused_by({:placement, :host_away}), do: {:host, :host_away}

  def refused_by({:placement, why}) do
    case if(is_tuple(why) and why != {}, do: elem(why, 0), else: why) do
      name when name in @run_refused -> {:run, name}
      name when name in @pair_refused -> {:pair, name}
      _not_listed -> {:pair, :unknown}
    end
  end

  @doc """
  The reason of a row's end (F-576), derived from its state: nil while it has none.

      iex> CodingAgentFramework.Jobs.reason(%{state: "exited", code: 0, cancel: nil})
      "done"
      iex> CodingAgentFramework.Jobs.reason(%{state: "lost", code: nil, cancel: nil})
      "host_lost"
  """
  @spec reason(map) :: String.t() | nil
  def reason(%{state: "exited", code: 0}), do: "done"
  def reason(%{state: "exited"}), do: "failed"
  def reason(%{state: "timedout"}), do: "timeout"
  def reason(%{state: "canceled"}), do: "canceled"
  def reason(%{state: "lost"}), do: "host_lost"
  def reason(%{state: "interrupted", cancel: "asked"}), do: "canceled"
  def reason(%{state: state}) when state in ~w(refused interrupted), do: "not_run"
  def reason(_open), do: nil

  defp view(row) do
    fetch = if row.fetched, do: JSON.decode!(row.fetched)
    keep = Map.take(row, [:id, :key, :starter, :state, :log, :host])
    Map.merge(keep, %{reason: reason(row), exit: row.code, fetch: fetch})
  end

  # A started job's run, in a process `Jobs` links and watches: its answer names the fetch's
  # outcome, and a raise is an answer too, so the link never takes `Jobs` down.
  defp runner(jobs, id, {where, worktree, argv, opts}) do
    answer =
      try do
        run(jobs, id, where, worktree, argv, opts)
      catch
        kind, reason -> {:unknown, {kind, reason}}
      end

    call(jobs, {:ran, id, answer, Keyword.get(opts, :fetch, [])})
  end

  @doc """
  Settles job `id`'s row from the host once, as after a restart or a call that answered
  unknown: a start whose reply was cut, once its deadline passed, is read as running or
  refused, and its copy's turn is given back; a running job read dead gets its end. Answers
  the row.

  It waits on the host for its reads, 5 s, and then, for a job alone in its copy that ended, up
  to 15 s more for the compare of the copy (`changed/1`), the wait of up to 5 s for the copy's
  lock included. So call it from a process that may wait that long.
  """
  @spec settle(GenServer.server(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def settle(jobs, id) do
    with {:ok, row} <- row_of(jobs, id),
         {:ok, ctx} <- context(jobs, id, row, @call) do
      case settle_row(ctx, row, @call, &put(jobs, id, &1)) do
        :ok -> row_of(jobs, id)
        {:ok, :running} -> row_of(jobs, id)
        {:refused, {:start, :not_held}} -> row_of(jobs, id)
        {:unknown, {:stale, _}} -> row_of(jobs, id)
        other -> other
      end
    end
  end

  @doc """
  Asks `Jobs` to end job `id` on its host, for a caller that will not read its end (F-308, "A
  cancel" above). A row `asked` sent nothing and is interrupted, as at its caller's end; one
  `starting` or `running` is owed its end, and `Jobs` ends the job on its host as it settles the
  row, at once and at each later settle until the job reads dead. Answers `{:ok, :asked}`, `{:ok,
  :ended}` when the row already holds an end (nothing to do), `{:refused, {:no_job, id}}`, or
  `{:unknown, reason}` when `Jobs` does not answer.

      Jobs.cancel(jobs, "run-toolu_7")
      #=> {:ok, :asked}
  """
  @spec cancel(GenServer.server(), String.t()) ::
          {:ok, :asked | :ended} | {:refused, term} | {:unknown, term}
  def cancel(jobs, id), do: call(jobs, {:cancel, id})

  @doc """
  Settles every row owed a late end from the host now, as each tick of its interval does. No
  other part's cue says that a host changed, so `Jobs` reads no topic. Answers `:ok` at once.
  """
  @spec cue(GenServer.server(), map) :: :ok
  def cue(jobs, %{topic: _}), do: GenServer.cast(jobs, :cue)

  @doc """
  The job's log from byte `offset`: `{:ok, %{text: text, next: offset}}`, where `next` is the
  offset to read from next. The host's `tail | head` takes at most `:max` bytes (default 16 KiB),
  so a long log does not move through `Shell` whole. Options: `:timeout` (ms), `:max` (bytes).
  """
  @spec log(GenServer.server(), String.t(), non_neg_integer, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def log(jobs, id, offset, opts \\ []) do
    max = Keyword.get(opts, :max, @log_max)

    with {:ok, row} <- row_of(jobs, id),
         {:ok, ctx} <- context(jobs, id, row, @call),
         {:ok, text} <- bounded(ctx, offset, max, Keyword.get(opts, :timeout, @call)),
         do: {:ok, %{text: text, next: offset + byte_size(text)}}
  end

  @doc """
  The `run_history` rows of heavy entry `key`, every host's, oldest first (F-369): each
  `%{key, host, job, duration, ended, code, at}`, as `CodingAgentFramework.Pool.Place.rank/3`
  reads them. `{:unknown, reason}` when `Jobs` does not answer.

      Jobs.history(jobs, "^mix test")
      #=> [%{key: "^mix test", host: "mac", job: "run-toolu_7", duration: 84_210,
      #      ended: "exited", code: 0, at: 1_796_000_000_000}]
  """
  @spec history(GenServer.server(), String.t()) :: [map] | {:unknown, term}
  def history(jobs, key), do: call(jobs, {:history, key})

  @doc "Every job's row, for a view or a test."
  @spec rows(GenServer.server()) :: [map] | {:unknown, term}
  def rows(jobs), do: call(jobs, :rows)

  @doc """
  `Jobs`' host work (F-728, `Job.tla`'s work): the one under way (`:sweep`, `:settle`, `{:drop,
  id}`, or nil), those asked after it in order, whether the start's sweep has ended, and the
  hosts whose database server it left, which a later settle sweeps (F-1048). The
  work reads and drops on the hosts in a process of its own, one at a time, and writes rows
  through `Jobs`, so `Jobs` answers every read while a host is slow.

      Jobs.host_work(jobs)
      #=> {:ok, %{work: :settle, queued: [{:drop, "job-1f"}], swept: true, unswept: []}}
  """
  @spec host_work(GenServer.server()) :: {:ok, map} | {:unknown, term}
  def host_work(jobs), do: call(jobs, :host_work)

  @doc """
  Job `id`'s row: `{:ok, row}`, `{:refused, {:no_job, id}}`, or `{:unknown, reason}` when `Jobs`
  does not answer. A caller that streams a job's log reads its `state` to know it started.
  """
  @spec row(GenServer.server(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def row(jobs, id), do: row_of(jobs, id)

  @doc """
  Waits up to `ms` for the turn of job `id`'s copy, on the host its row names, to be free
  (F-746), as `Copies.await_free/3` does: for a caller whose job was refused `{:turn_held,
  holder, until}` and that asks again once the turn frees, within its own wait. It runs in the
  caller's process. A row with no host answers `{:refused, {:no_host, id}}`.

      Jobs.await_turn(jobs, "run-toolu_7-1", 60_000)
      #=> {:ok, :free}
  """
  @spec await_turn(GenServer.server(), String.t(), pos_integer) ::
          {:ok, :free} | {:refused, term} | {:unknown, term}
  def await_turn(jobs, id, ms) do
    with {:ok, config} <- call(jobs, {:config, :run}),
         {:ok, %{host: host} = row} when host not in [nil, ""] <- row_of(jobs, id) do
      copy = %{host: host, project: row.project, name: Table.copy(row)}
      Copies.await_free(config.copies, copy, ms)
    else
      {:ok, %{}} -> {:refused, {:no_host, id}}
      other -> other
    end
  end

  @doc """
  The end of run `run` (F-371, "A run's fence" above): `{:ok, row}`, the row of the run's job
  whose end is the run's; `{:ok, :none}` while no job's is; `{:refused, {:no_run, run}}` when no
  job is of that run; `{:unknown, reason}` when `Jobs` does not answer.

      Jobs.result(jobs, "run-toolu_7")
      #=> {:ok, %{id: "run-toolu_7-2", host: "b", lease: 2, state: "exited", code: 0, ...}}
  """
  @spec result(GenServer.server(), String.t()) ::
          {:ok, map | :none} | {:refused, term} | {:unknown, term}
  def result(jobs, run), do: call(jobs, {:result, run})

  @doc """
  Gives run `run` its numbered copy on a host (F-923, `CopyPick.tla`'s `Pick`): `place` is the
  `%{host: host, project: project}`, with the names of the copies whose turn is not free as `busy`
  when there are any, and `order` the host's free numbered copies, the best first. The
  read of the holds and the write of this one are one step. Answers as
  `CodingAgentFramework.Jobs.Holds.take/3`, or `{:unknown, reason}`. A run asks again for each job
  and gets the same copy.

  The calling process then works for the run until it ends or says `release/2`. With no such
  process and no open job, the hold ends by `:hold_bound`, as `unfetched`. So the end of a job
  whose caller died can still be fetched for that long, and is refused by name after it.

      Jobs.hold(jobs, "run-toolu_7", %{host: "box", project: "web"}, ["+copy-2", "+copy-1"])
      #=> {:ok, "+copy-2"}
  """
  @spec hold(GenServer.server(), String.t(), map, [String.t()]) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def hold(jobs, run, %{host: _, project: _} = place, order) when is_binary(run) do
    case Enum.reject(order, &Keep.numbered?/1) do
      [] -> call(jobs, {:hold, Map.put(place, :run, run), order, self()})
      [name | _] -> {:refused, {:not_numbered, name}}
    end
  end

  @doc """
  Says that run `run` ended: its copies are free once no job of it is open, and no other process
  still works for it. It answers before that is done. One lost on the way ends by the bound.

      Jobs.release(jobs, "run-toolu_7")
      #=> :ok
  """
  @spec release(GenServer.server(), String.t()) :: :ok
  def release(jobs, run), do: GenServer.cast(jobs, {:release, self(), run})

  # Works for the run in its numbered copy as long as `fun` does (CopyPick.tla's `Claim`): a hold
  # that ended refuses it by name. `id` is the job about to sync there, or nil for a call that
  # only reads: the copy may still have an older job of the run, and nothing syncs over that one.
  # A copy named by a worktree is held by nobody.
  defp claimed(jobs, run, where, id, refused, fun) do
    copy = Table.copy(where)

    if Keep.numbered?(copy) do
      case call(jobs, {:claim, run, where, id, self()}) do
        {:ok, claim} ->
          try do
            fun.()
          after
            GenServer.cast(jobs, {:unclaim, claim})
          end

        other ->
          refused.(other)
      end
    else
      fun.()
    end
  end

  @doc """
  What the compare of a job's copy said, from its row (F-894): `{:ok, %{count: n, paths: paths}}`,
  the files its run changed there that no fetch named, at most 50 of them; `{:unknown, why}` when
  the compare did not answer; `:not_compared` for a job with no end, one canceled or lost, or one
  that did not run alone in its copy. `run/6` answers the same as its `:changed`.

      iex> CodingAgentFramework.Jobs.changed(%{changed: ~s({"count":1,"paths":["a.ex"]})})
      {:ok, %{count: 1, paths: ["a.ex"]}}
      iex> CodingAgentFramework.Jobs.changed(%{changed: "owed"})
      :not_compared
  """
  @spec changed(map) ::
          {:ok, %{count: non_neg_integer, paths: [String.t()]}}
          | {:unknown, String.t()}
          | :not_compared
  def changed(%{changed: text}) when is_binary(text) and text != "owed" do
    case JSON.decode!(text) do
      %{"unknown" => why} -> {:unknown, why}
      %{"count" => n, "paths" => paths} -> {:ok, %{count: n, paths: paths}}
    end
  end

  def changed(_row), do: :not_compared

  @doc """
  Fetches the paths of job `id`'s run once its end was read late, after a restart or a call
  that gave up (F-456, `Runs.Follow`'s adopted end). Only a row that holds its own end, `exited`
  or `timedout` and not stale, is fetched, against the record its sync kept on the row, as the
  call would have. The paths are the ones its run named (`run/6`'s `:fetch`), which the
  record holds. Options: `:sync_timeout` and `:lock_wait` (ms). Answers `{:ok, fetch}`, `fetch` as `run/6`'s (`:done`, `:none`,
  `{:conflict, paths}` or `{:unknown, reason}`), `{:refused, {:no_end, id}}` for a row with no
  such end, `{:refused, {:no_record, id}}` for one whose sync kept no record, `{:refused,
  {:no_job, id}}`, or `{:unknown, reason}`. One of a numbered copy its run holds no more is
  `{:refused, {:hold_ended, state}}` (`hold/4`): another run may have synced there since. Once
  the sweep of `:history_keep` took that hold, it is `{:refused, :no_hold}`.

      Jobs.fetch(jobs, "run-toolu_7", sync_timeout: 60_000)
      #=> {:ok, :done}
  """
  @spec fetch(GenServer.server(), String.t(), keyword) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def fetch(jobs, id, opts) do
    with {:ok, row} <- row_of(jobs, id),
         true <-
           (row.state in ~w(exited timedout) and is_nil(row.stale)) or {:refused, {:no_end, id}},
         {:ok, record} <- record(row),
         {:ok, ctx} <- context(jobs, id, row, @call) do
      claimed(jobs, row.run || id, row, nil, & &1, fn ->
        {:ok, fetch(ctx, row.worktree, record, opts)}
      end)
    end
  end

  defp record(%{record: text, id: id}) when is_binary(text) do
    with :error <- Table.record(text), do: {:refused, {:no_record, id}}
  end

  defp record(%{id: id}), do: {:refused, {:no_record, id}}

  @doc """
  Every job row of run `run` (F-414): the run's own row (`id` `run`, no `:run`) and each job
  asked with `run: run`, in no set order; `[]` when there is none, or `{:unknown, reason}` when
  `Jobs` does not answer. A caller asking a run again after a stop reads them to tell whether
  any job of it was sent, and which id comes next.

      Jobs.of_run(jobs, "run-toolu_7")
      #=> [%{id: "run-toolu_7-1", state: "interrupted", ...}]
  """
  @spec of_run(GenServer.server(), String.t()) :: [map] | {:unknown, term}
  def of_run(jobs, run), do: call(jobs, {:of_run, run})

  defp context(jobs, id, where, start) do
    with {:ok, config} <- call(jobs, :config), do: context_of(config, id, where, start, :reach)
  end

  # A run places new work on the host (`:place`); every later read reaches the work placed.
  defp context_of(config, id, where, start, mode) do
    where = %{host: where.host, project: where.project, copy: Table.copy(where)}

    with {:ok, %{base: b} = ctx} <-
           Held.context(config, Map.merge(where, %{kind: "jobs", name: id, run: id}), start, mode),
         do: {:ok, Map.merge(ctx, %{socket: b <> ".sock", log: b <> ".log", exit: b <> ".exit"})}
  end

  # A job's niceness (F-312): its lease's class's, else the default, else none.
  defp nice(nice, %{class: class}) when is_map_key(nice, class), do: nice[class]
  defp nice(nice, _lease), do: nice[:default]

  # A host whose programs name no `nice` runs the job at its launcher's own niceness, and an act
  # says so (F-312): a missing program never refuses every job on that host.
  defp lowered(config, ctx, id, host, nice) do
    case Held.nice(ctx, nice) do
      {:ok, n} ->
        n

      {:unlowered, n} ->
        fields = [reason: {:no_program, :nice}, detail: %{host: host, nice: n}]

        if config.acts,
          do: Acts.record(config.acts, "jobs", "job:" <> id, :unlowered, :not_verified, fields)

        nil
    end
  end

  # The lease a run asks for, when `Jobs` has a `Scheduler`: the caller names its class.
  # A pool job needs the `Scheduler`'s grant to have a host at all.
  defp lease_request(%{scheduler: nil}, _id, _where, opts) do
    case Keyword.get(opts, :lease) do
      %{where: :pool} -> {:refused, :no_pool}
      _ -> {:ok, nil}
    end
  end

  defp lease_request(config, id, where, opts) do
    case {lease_fields(config, id, where, opts), Keyword.get(opts, :first)} do
      # F-414: a run asked again after a stop keeps its first ask's place in the queue.
      {{:ok, req}, first} when first != nil -> {:ok, Map.put(req, :first, first)}
      {answer, _first} -> answer
    end
  end

  defp lease_fields(_config, id, where, opts) do
    numbered = Keyword.get(opts, :numbered, false)

    case Keyword.get(opts, :lease) do
      # A pool request (F-387) names no host: the grant does (Pool.tla).
      %{where: :pool, needs: needs, key: key, class: class, module: module, units: units} = lease
      when class in [:landing, :delegate, :heavy] ->
        {:ok,
         %{
           id: "job:" <> id,
           class: class,
           module: module,
           account: nil,
           units: units,
           holder: {"job", id},
           where: :pool,
           needs: needs,
           key: key,
           # F-399: no grant where an older job of the run still holds the copy.
           run: Keyword.get(opts, :run),
           # F-400: nor, alone, where another job holds this one's copy, alone or not (F-402).
           # A run that picks a numbered copy waits for none (F-923).
           copy: if(numbered, do: nil, else: copy_key(where)),
           alone: Keyword.get(opts, :alone, false) == true and not numbered,
           # F-619, F-891: the holder a grant on the caller's own host is written with, its own.
           local: Keyword.get(opts, :local),
           # F-653: its run's place key: a wait that ends keeps its place under it, which the
           # next job's request under the key takes, as a local run's ask again does.
           place: Map.get(lease, :place),
           # F-894: granted or refused at once, never queued.
           now: Map.get(lease, :now, false),
           wait: Keyword.get(opts, :lease_wait, @lease_wait)
         }}

      %{where: _} ->
        {:refused, {:bad, :lease}}

      %{class: class, module: module, units: units} when class in [:landing, :delegate, :heavy] ->
        {:ok,
         %{
           id: "job:" <> id,
           class: class,
           module: module,
           account: nil,
           units: units,
           holder: {"job", id},
           # Its slot is its own host's (HostSlots.tla, F-292).
           where: %{host: where.host},
           # Its history key estimates it for a kept slot (F-438).
           key: Keyword.get(opts, :history),
           # The caller waits this long for a queued lease: none is granted after (F-276).
           wait: Keyword.get(opts, :lease_wait, @lease_wait)
         }}

      _ ->
        {:refused, {:bad, :lease}}
    end
  end

  # The copy a pool job holds, alone or not, as the grant compares it (F-400, F-402):
  # `busy/2`'s project and name, the host being the grant's.
  defp copy_key(where), do: JSON.encode!([where.project, Table.copy(where)])

  # F-874: a call to `Jobs` that gave up may still be read by it later, so the row may come to
  # read `starting` for a job this process will not send. This write follows that call from the
  # same process, so it is read after it: the row is interrupted, as at this process's end, and
  # its lease released.
  defp unsent(put, {:unknown, _} = unknown) do
    put.(%{state: "interrupted", late: "owed"})
    unknown
  end

  defp unsent(_put, answer), do: answer

  # Schedule.tla: the row (`asked`) is the lease's holder, written before the lease is asked for.
  # A queued request's one more answer comes to this process, the caller's. `RemoteRun.tla`'s
  # `LateStands` (F-874): the request is asked once, for the job's whole wait, so it keeps its
  # place in the mailbox of a `Scheduler` that reads late. One clock from here bounds both waits.
  defp lease(_jobs, _id, nil, nil, _opts, _alone), do: {:ok, nil}

  defp lease(jobs, id, scheduler, ask, opts, alone) do
    place = if ask.where == :pool, do: %{alone: alone}
    tell = Keyword.get(opts, :tell, fn _what -> :ok end)
    until = mono() + ask.wait

    case Scheduler.request(scheduler, ask, timeout: ask.wait) do
      {:queued, %{id: request} = queued} ->
        tell.({:queued, queued})
        answer = await_lease(scheduler, request, until)
        granted_to(scheduler, answer, leased(answer, jobs, id, place), tell)

      # The whole wait passed with the request unread: the wait's end, as the `Scheduler` words
      # its own. A grant written as it passed is held by this row, now refused, so it is released.
      {:unknown, {:timeout, _}} ->
        leased({:refused, {:caller_gone, now()}}, jobs, id, place)

      answer ->
        granted_to(scheduler, answer, leased(answer, jobs, id, place), tell)
    end
  end

  # A copy found busy as the grant is written is a refusal of the granted host too.
  defp granted_to(scheduler, {:ok, lease}, answer, tell) do
    with {:ok, lease} <- answer, do: tell.({:granted, lease})
    told(scheduler, lease, answer)
  end

  defp granted_to(_scheduler, _not_granted, answer, _tell), do: answer

  # F-619, `Pool.tla`'s `GrantWs`, and F-891, its `OwnIsHome`: a grant on the caller's host is held by its own
  # holder (`:local`), not this row, and its caller runs it there itself. Nothing is placed or
  # sent: the row ends `refused` `local`, and the lease goes back to the caller. It is the run's
  # job from then on, as one sent is (`sent?/1`), so the same step writes it (F-913).
  defp not_local(jobs, id, %{where: :pool, local: %{holder: holder}}, %{holder: holder} = lease),
    do: its_own(jobs, id, lease)

  defp not_local(jobs, id, %{where: :pool, local: {_, _} = holder}, %{holder: holder} = lease),
    do: its_own(jobs, id, lease)

  defp not_local(_jobs, _id, _ask, _lease), do: :ok

  defp its_own(jobs, id, lease) do
    fields = %{state: "refused", reason: "local", retry_at: nil}

    case call(jobs, {:advance, id, "asked", fields}) do
      :ok -> {:ok, %{local: lease}}
      other -> unsent(&put(jobs, id, &1), other)
    end
  end

  # F-370's new-1: a pool lease is released `host_lost` once its host has been expired for the
  # pool's `lost`; a job that could still run past that would run unleased.
  defp pool_bound(%{pool_lost: lost}, %{where: :pool}, bound) do
    cond do
      not is_integer(lost) -> {:refused, :no_pool}
      bound > lost -> {:refused, :too_long_for_pool}
      true -> :ok
    end
  end

  defp pool_bound(_config, _ask, _bound), do: :ok

  # A job of a host it names is placed there before its row (`RemotePlace.tla`'s `Spec`); a
  # pool job only once its grant names its host (`PoolSpec`, `placed/5`).
  defp before_row(_config, _id, _where, _start, %{where: :pool}), do: {:ok, nil}

  defp before_row(config, id, where, start, _ask),
    do: context_of(config, id, where, start, :place)

  # `PoolSpec`'s Place and Refuse: the pool job's placement runs on the host its grant named,
  # written on its row with the lease. One refused there (the host away, or anything else that
  # keeps work off it) sent nothing: the row is refused, so its lease is released, and the
  # caller asks again.
  defp placed(_jobs, _config, {_id, where, _start}, %{} = ctx, _lease), do: {:ok, where, ctx}

  defp placed(jobs, config, {id, where, start}, nil, %{host: host} = lease) do
    where = Map.put(where, :host, host)

    case context_of(config, id, where, start, :place) do
      {:ok, ctx} ->
        {:ok, where, ctx}

      other ->
        told(config.scheduler, lease, unplaced(jobs, id, other))
    end
  end

  # Nothing was sent, so what is not known here is a refusal: a pool run may ask again.
  defp unplaced(jobs, id, other) do
    why =
      case other do
        {:refused, {:host_away, _}} -> :host_away
        {:refused, why} -> why
        {:unknown, why} -> {:unknown, why}
      end

    put(jobs, id, refused_row(why))
    {:refused, {:placement, why}}
  end

  # CopyPick.tla's `Pick`: the run's host is known, so its numbered copy there is picked and held,
  # and written on the job's row before anything is sent (F-923). Every later read of the job
  # finds its copy there.
  defp picked(jobs, config, {id, run, worktree, start}, where, lease) do
    %{host: host, project: project} = where

    with {:ok, %{order: order, busy: busy}} <-
           Copies.nearest(config.copies, host, project, worktree, timeout: @call),
         place = %{host: host, project: project, busy: busy},
         {:ok, copy} <- hold(jobs, run, place, order),
         where = Map.put(where, :copy, copy),
         :ok <- put(jobs, id, %{copy: copy}),
         {:ok, ctx} <- context_of(config, id, where, start, :place) do
      {:ok, where, ctx}
    else
      # Never free again for this run, so it is no placement to ask for again.
      {:refused, {:hold_ended, _state} = why} ->
        put(jobs, id, refused_row(why))
        {:refused, why}

      other ->
        told(config.scheduler, lease, unplaced(jobs, id, other))
    end
  end

  # `Pool.tla`'s `Refuse` and `RemotePlace.tla`'s `OncePerBeat`: the grant is told what a refused
  # placement closes, or a start that had no reply (F-1015), before the job answers. So the run's
  # next ask is not granted that host before its next beat. A mark the `Scheduler` did not take
  # changes nothing the job answers: at worst the host is granted once more before that beat.
  defp told(scheduler, %{id: id, host: host}, {:refused, {kind, what} = why} = answer)
       when is_binary(host) and (kind == :placement or (kind == :start and what == :not_held)) do
    _taken_or_not =
      case refused_by(why) do
        {:host, _name} -> Scheduler.away(scheduler, id)
        {:pair, _name} -> Scheduler.bar(scheduler, id)
        {:run, _name} -> :ends
      end

    answer
  end

  defp told(_scheduler, _lease, answer), do: answer

  # A pool job's lease, read in one call for both its marks. While its host does not answer
  # (F-373's new-4): once the `Scheduler` marked it lost, the call ends, and its caller may
  # grant the run again. Once its job reads live (F-465, `Pool.tla`'s `Tell`): a hold that
  # asked `end` marked it (`end_asked`), and the job is ended through it. A read that fails
  # says nothing: the job's reads go on.
  defp lease_check(scheduler, %{id: id, host: host}) when is_binary(host) do
    fn -> Scheduler.lease(scheduler, id) end
  end

  defp lease_check(_scheduler, _lease), do: nil

  # F-465's new-2: a hold that asked `end` after the grant and before the start refuses the
  # placement `held`, so nothing starts on a held host. A read that fails says nothing.
  defp not_held(_jobs, _ctx, _id, nil), do: :ok

  defp not_held(jobs, ctx, id, check) do
    case check.() do
      {:ok, %{end_asked: why}} when is_binary(why) ->
        put(jobs, id, %{state: "refused", reason: "held", retry_at: nil})
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        {:refused, {:placement, :held}}

      _unmarked_or_unread ->
        :ok
    end
  end

  defp await_lease(scheduler, request, until) do
    ref = Process.monitor(scheduler)

    receive do
      {:lease, ^request, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {:DOWN, ^ref, :process, _, _} ->
        {:refused, {:scheduler_ended, now()}}
    after
      max(until - mono(), 0) + @lease_slack ->
        Process.demonitor(ref, [:flush])
        {:refused, {:unanswered, now()}}
    end
  end

  # The grant is written on the row only while the job's run holds no end (F-371): a grant that
  # comes after the run's end, such as one asked while the run waited in the queue again, is
  # refused, its row refused, so its lease is released and nothing runs. A pool grant's host is
  # written with it, in the same step (F-387).
  defp leased({:ok, lease}, jobs, id, place) do
    place = place && Map.put(place, :host, lease.host)

    case call(jobs, {:lease, id, lease.id, place}) do
      :ok -> {:ok, lease}
      other -> other
    end
  end

  # Every other answer is a refusal of the job, never a failed run: its row says why and when
  # to ask again. A lease granted to a request whose answer was unknown is released, since the
  # row now says its work ended. A wait that ended under a place key keeps its place (F-653):
  # the `Scheduler` says until when, and the answer carries it, so the caller can say so.
  defp leased({:refused, {reason, at, %{place: _, until: _} = kept}}, jobs, id, _place)
       when is_integer(at) do
    put(jobs, id, %{state: "refused", reason: reason_text(reason), retry_at: at})
    {:refused, {:lease, {reason, at, kept}}}
  end

  defp leased(not_granted, jobs, id, _place) do
    {reason, retry_at} =
      case not_granted do
        {:refused, {reason, retry_at}} when is_integer(retry_at) -> {reason, retry_at}
        # A stop's drain gives no time (F-340): ask again once the framework is back.
        {:refused, {:stopping, nil}} -> {:stopping, now()}
        {:refused, reason} -> {reason, now()}
        {:unknown, reason} -> {{:unknown, reason}, now()}
      end

    put(jobs, id, %{state: "refused", reason: reason_text(reason), retry_at: retry_at})
    {:refused, {:lease, {reason, retry_at}}}
  end

  # F-629: a job refused before its command ran keeps why on its row, with the end of what the
  # stage printed, so the run's status says what its stream said.
  defp refused_row(why), do: %{state: "refused", reason: reason_text(why), retry_at: nil}

  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  # The level and the reading are the lease row's; the job's row names the gate.
  defp reason_text({:pressure, _level, _reading}), do: "pressure"
  defp reason_text(reason), do: inspect(reason)

  defp lease_id(nil), do: ""
  defp lease_id(%{id: id}), do: Integer.to_string(id)

  # The fence, under a lease: the lease id beside the job, written before its start is sent. A
  # fence that cannot be written refuses the job before anything is sent.
  defp fence(_jobs, _ctx, _id, nil), do: :ok

  defp fence(jobs, ctx, id, lease) do
    args = ["-c", @fence, "caf-fence", ctx.exit <> ".lease", lease_id(lease)]

    case Shell.run(ctx.programs.host, ctx.programs.paths.sh, args, timeout: @call) do
      {:ok, %{status: 0}} ->
        :ok

      other ->
        put(jobs, id, refused_row({:fence, other}))
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        {:refused, {:fence, other}}
    end
  end

  # The job's forwards (F-330), opened once its copy is synced and before its start is sent. One
  # that does not come up refuses the job: the row says refused and the turn goes back.
  defp forward(_jobs, _ctx, _id, [], _start, _opts), do: {:ok, %{conn: nil, env: []}}

  defp forward(jobs, ctx, id, forwards, start, opts) do
    # The remote side waits for the job's record past the start's deadline: a start that may
    # still land never finds its forward gone (Copy.tla's JobGone).
    until = div(start, 1000) + 10

    case Forwards.open(ctx, forwards, until, start, reaper: Keyword.get(opts, :reaper)) do
      {:ok, fwd} -> {:ok, fwd}
      {:refused, _} = refused -> refuse_start(jobs, ctx, id, refused)
    end
  end

  # The run's migrations digest (F-372), read in the worktree before any row.
  defp digest(nil, _instance, _id, _worktree), do: {:ok, nil}

  defp digest(db, instance, id, worktree) do
    with {:ok, _name} <- Database.clone_name(instance, id) do
      # An empty clone (F-411) has no migrations, so no digest.
      if db.template == [],
        do: {:ok, nil},
        else: Database.digest(worktree, db.template, db.migrate)
    end
  end

  # The run's own database (F-372, Clone.tla), once its copy is synced and before its start is
  # sent: its digest's template, built here once if missing, then its clone. The row names the
  # clone before it is made, so a row that ends has it dropped, whatever ended it. A step that
  # fails refuses the job: nothing of it ran. An empty clone (F-411) is made fresh from
  # template0: no build, and no template's lock or comment.
  defp database(_jobs, _config, _ctx, _job, {nil, _digest}, _opts), do: {:ok, []}

  defp database(jobs, config, ctx, {id, where}, {%{template: []} = db, nil}, _opts) do
    {:ok, name} = Database.clone_name(config.instance, id)

    with {:ok, {server, _}} <- server(config, where.host, @call),
         :ok <- put(jobs, id, %{clone: name}),
         :ok <- Database.clone(ctx, server, name, :empty, @database) do
      {:ok, Database.env(server, name, Database.prefix(config.instance, id))}
    else
      other -> not_cloned(jobs, ctx, id, db, other)
    end
  end

  defp database(jobs, config, ctx, {id, where}, {db, digest}, opts) do
    {:ok, name} = Database.clone_name(config.instance, id)

    tpl = %{
      name: Database.template_name(config.instance, digest),
      family: Database.family(where.project, db.template)
    }

    names = MapSet.new(Keyword.get(opts, :env, []), &elem(&1, 0))
    env = Enum.reject(ctx.env, &MapSet.member?(names, elem(&1, 0))) ++ Keyword.get(opts, :env, [])
    step = %{copy: ctx.path, argv: db.migrate, env: env}

    with {:ok, {server, _}} <- server(config, where.host, @call),
         :ok <- Database.template(ctx, server, tpl, step, Keyword.fetch!(opts, :timeout)),
         :ok <- put(jobs, id, %{clone: name}),
         :ok <- Database.clone(ctx, server, name, tpl, @database) do
      {:ok, Database.env(server, name, Database.prefix(config.instance, id))}
    else
      other -> not_cloned(jobs, ctx, id, db, other)
    end
  end

  # F-713, Clone.tla's Skip: a conditional database on a host with no server is no database,
  # with no clone and no variable. The host's read comes first, so nothing of it was made. Any
  # other answer, an unanswered read among them, refuses the job: it does not say there is none.
  defp not_cloned(jobs, ctx, id, db, answer) do
    if answer == {:refused, {:db, :no_server}} and Database.conditional?(db),
      do: {:ok, []},
      else: refuse_start(jobs, ctx, id, answer)
  end

  # The host's server, from the file its entry names (`postgres:`); none named, it has none.
  defp server(config, host, timeout) do
    with {:ok, on} <- Held.host(config.hosts, host, :reach, timeout) do
      case on do
        %{postgres: file, programs: programs} ->
          ctx = %{programs: programs}
          with {:ok, server} <- Database.server(ctx, file, timeout), do: {:ok, {server, ctx}}

        _ ->
          {:refused, {:db, :no_server}}
      end
    end
  end

  # A forward that dropped before the start was sent refuses the job, as one that failed.
  defp still_up(jobs, ctx, id, fwd) do
    if Forwards.up?(fwd.conn) do
      :ok
    else
      refuse_start(jobs, ctx, id, {:refused, {:forward, :dropped}})
    end
  end

  defp refuse_start(jobs, ctx, id, {_kind, why} = refused) do
    put(jobs, id, refused_row(why))
    Copies.give_back(ctx.copies, ctx.copy, ctx.run)
    refused
  end

  # Whether a run's answer says the job is gone from its host, or never ran: its forward then
  # ends now. Any other answer leaves the job maybe running, and its forward to its host.
  defp settled?({:ok, _}), do: true
  defp settled?({:refused, _}), do: true
  defp settled?({:unknown, reason}) when reason in [:canceled, :no_exit], do: true
  defp settled?({:unknown, {:timeout, _}}), do: true
  defp settled?({:unknown, {:settled, _}}), do: true
  defp settled?({:unknown, {:stale, _}}), do: true
  defp settled?(_), do: false

  # A start whose reply was cut, read once its deadline passed. Under a lease it is settled as
  # never run only once `Jobs` took the fence; when the wrapper took it, the job ran, and a
  # dead socket with no exit file is a job lost, not one never held.
  defp cut_read(ctx, nil, timeout), do: read(ctx, :once, timeout)

  defp cut_read(ctx, _lease, timeout) do
    args = ["-c", @revoke, "caf-revoke", ctx.exit <> ".fence"]

    case Shell.run(ctx.programs.host, ctx.programs.paths.sh, args, timeout: timeout) do
      {:ok, %{status: 0, output: "revoked\n"}} ->
        {:refused, {:start, :not_held}}

      {:ok, %{status: 0, output: "taken\n"}} ->
        case read(ctx, :once, timeout) do
          {:ok, {:end, "none"}} -> {:ok, :live}
          other -> other
        end

      other ->
        {:unknown, {:revoke, other}}
    end
  end

  # From `asked` to `starting`, only while the row is still `asked`; else the copy's turn goes
  # back and nothing is sent.
  defp advance(jobs, ctx, id, fields) do
    case call(jobs, {:advance, id, "asked", fields}) do
      :ok ->
        :ok

      other ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        other
    end
  end

  defp keep(n, _what) when is_integer(n) and n > 0, do: :ok
  defp keep(_, what), do: {:bad, what}

  defp history_key(nil), do: :ok
  defp history_key(key) when is_binary(key) and key != "", do: :ok
  defp history_key(_), do: {:refused, {:bad, :history}}

  defp run_name(nil), do: :ok
  defp run_name(run) when is_binary(run) and run != "", do: :ok
  defp run_name(_), do: {:refused, {:bad, :run}}

  # F-615: a sibling is checked against the project's own tree, the name it would take in the
  # group, before any row; a project with no checkout has no group and is refused here.
  defp beside(config, where, paths) do
    with {:ok, own} <- Copies.own_tree(config.copies, where.project),
         do: Copies.beside(paths, own)
  end

  # Each named path is relative and stays inside the worktree.
  defp named(paths) do
    case Enum.reject(paths, &inside?/1) do
      [] -> :ok
      bad -> {:refused, {:fetch_paths, bad}}
    end
  end

  defp inside?(p) when is_binary(p) and p != "" do
    Path.type(p) == :relative and Enum.all?(Path.split(p), &(&1 not in [".", ".."]))
  end

  defp inside?(_), do: false

  # F-456: the sync's record goes on the row, so an end read late, after a restart, is fetched
  # against it as the call would have.
  defp keep_record(jobs, id, record) do
    case put(jobs, id, %{record: Table.record_text(record)}) do
      :ok -> :ok
      other -> other
    end
  end

  defp fetch(_ctx, _worktree, record, _opts) when map_size(record) == 0, do: :none

  defp fetch(ctx, worktree, record, opts),
    do: Copies.fetch(ctx.copies, ctx.copy, worktree, record, Held.copy_opts(opts))

  # F-894, `CopyVerify.tla`'s `Compare`: a job that exited or timed out, alone in its copy, has its
  # copy compared before its end is written, since that write frees the copy for the next run.
  defp changed(_ctx, value, _except, _opts) when value in [false, "canceled", "none"],
    do: :not_compared

  defp changed(ctx, _value, except, opts),
    do: Copies.changed(ctx.copies, ctx.copy, [except: except] ++ opts)

  defp kept_changed(:not_compared), do: nil
  defp kept_changed({:ok, changed}), do: Store.text(changed)
  defp kept_changed({:unknown, why}), do: Store.text(%{"unknown" => word(why)})

  defp with_changed({:ok, answer}, changed), do: {:ok, Map.put(answer, :changed, changed)}

  defp with_changed({:unknown, {:timeout, answer}}, changed),
    do: {:unknown, {:timeout, Map.put(answer, :changed, changed)}}

  defp with_changed(answer, _changed), do: answer

  # The end this call read is the row's only while the row holds none (`EndOnce`).
  defp put_end(ctx, put, value, changed) do
    with :ok <- cut_build(ctx, value), do: put_read_end(put, value, changed)
  end

  # A job that did not end by itself may leave a build cut in the middle (F-923, CopyPick.tla's
  # `JobKilled`). Its copy is marked before its end is written: a crash between the two marks a
  # copy for nothing, and never misses one. A mark not known leaves the row open, so it is owed.
  defp cut_build(ctx, value) when value in ~w(timeout canceled none) do
    if Keep.numbered?(ctx.copy.name) do
      case Copies.mark_cut(ctx.copies, ctx.copy) do
        {:ok, :marked} -> :ok
        {:refused, :never_synced} -> :ok
        {:unknown, why} -> {:unknown, {:mark, why}}
      end
    else
      :ok
    end
  end

  defp cut_build(_ctx, _code), do: :ok

  defp put_read_end(put, value, changed) do
    case put.(Map.put(ended(value), :changed, kept_changed(changed))) do
      {:refused, {:ended, state}} -> {:unknown, {:settled, state}}
      other -> other
    end
  end

  # A call that gave up owes its caller the job's end, once the host is read.
  # So does one that ended on its lease lost (F-387): the job may still run on its host.
  defp owe({:unknown, :dropped} = dropped, jobs, id), do: owed(dropped, jobs, id)
  defp owe({:unknown, {:lost, _}} = lost, jobs, id), do: owed(lost, jobs, id)
  defp owe({:unknown, {:mark, _}} = unmarked, jobs, id), do: owed(unmarked, jobs, id)

  # F-465: a hold that asked `end` marked its lease, so the job is ended on its host as a
  # cancel ends it; the row is owed its end, read once the job is dead.
  # A cancel `Jobs` did not take still leaves the row owed, so the row is read and its lease
  # released.
  defp owe({:unknown, {:held, _}} = held, jobs, id) do
    case call(jobs, {:cancel, id}) do
      {:ok, _asked_or_ended} -> held
      _refused_or_unknown -> owed(held, jobs, id)
    end
  end

  defp owe(answer, _jobs, _id), do: answer

  defp owed(answer, jobs, id) do
    call(jobs, {:owe, id})
    answer
  end

  # One read of the row's job on the host, as after a restart; `put` writes the row.
  defp settle_row(ctx, row, timeout, put) do
    case row.state do
      "starting" ->
        read = fn :cut -> cut_read(ctx, row.lease, timeout) end
        Held.settle_cut(ctx, row.start_until, read, &started(put, &1))

      "running" ->
        case read(ctx, :once, timeout) do
          {:ok, {:end, value}} ->
            opts = [timeout: @late_compare, lock_wait: @call]
            changed = changed(ctx, row.changed == "owed" and value, recorded(row), opts)

            with :ok <- cut_build(ctx, value),
                 do: put.(Map.put(ended(value), :changed, kept_changed(changed)))

          {:ok, :live} ->
            :ok

          other ->
            other
        end

      _ ->
        :ok
    end
  end

  # The paths the job's sync recorded for its fetch, none for a row with no record.
  defp recorded(row) do
    case record(row) do
      {:ok, record} -> Map.keys(record)
      {:refused, _no_record} -> []
    end
  end

  # The row a settled start makes: live, or ended with an exit file, the job ran; dtach's
  # refusal, or a dead socket with no exit file, nothing ran.
  defp started(put, {:refused, why} = refused) do
    put.(refused_row(why))
    refused
  end

  defp started(put, {:ok, {:end, "none"}}) do
    put.(refused_row({:start, :not_held}))
    {:refused, {:start, :not_held}}
  end

  defp started(put, {:ok, _live_or_ended}) do
    put.(%{state: "running"})
    {:ok, :running}
  end

  # One read waits on the host while the job lives, until the call's deadline and a grace for
  # the host's own end of it. A read that fails is tried again until the deadline. The deadline
  # is on the monotonic clock, as it lives in this call only.
  defp wait_end(ctx, deadline, interval, nil) do
    retry(deadline, interval, fn -> read(ctx, :wait, max(deadline - mono(), 0) + @grace) end)
    |> case do
      {:ok, {:end, value}} -> {:ok, value}
      {:ok, :live} -> {:unknown, :dropped}
      other -> other
    end
  end

  # A pool job (F-387) waits in slices of at most `slice` ms, so a host that stops answering
  # is found within one, and its lease read (`lease_check/2`), however long the job's timeout.
  # After each slice that reads the job live, its lease is read for a hold's mark (F-465).
  defp wait_end(ctx, deadline, interval, {check, slice} = pool) do
    until = deadline + @grace
    read = fn -> read(ctx, :wait, min(max(until - mono(), 0), slice)) end

    case retry(deadline, interval, read, check) do
      {:ok, {:end, value}} ->
        {:ok, value}

      {:ok, :live} ->
        case {check.(), mono() >= until} do
          {{:ok, %{end_asked: why, id: fence}}, _} when is_binary(why) ->
            {:unknown, {:held, fence}}

          {_unmarked_or_unread, true} ->
            {:unknown, :dropped}

          {_unmarked_or_unread, false} ->
            wait_end(ctx, deadline, interval, pool)
        end

      other ->
        other
    end
  end

  # A read that fails is tried again until the deadline; under a pool lease, only while the
  # lease is not lost. `{:start, :not_held}` is an answer: `Jobs` holds the job's fence, so the job
  # never ran and never will (F-922, `RemotePlace.tla`'s `Fence`).
  defp retry(deadline, interval, read, lost \\ nil) do
    case read.() do
      {:ok, _} = ok ->
        ok

      {:refused, {:start, :not_held}} = never_ran ->
        never_ran

      _ ->
        # A host that does not answer cannot end the job, so a hold's mark waits for it.
        case if(lost, do: lost.(), else: :held) do
          {:ok, %{lost_at: at, id: lease}} when is_integer(at) ->
            {:unknown, {:lost, lease}}

          _held_marked_or_unread ->
            if mono() >= deadline do
              {:unknown, :dropped}
            else
              pause(min(interval, deadline - mono()))
              retry(deadline, interval, read, lost)
            end
        end
    end
  end

  # The job's record, socket and group, once (`:once`) or waited on the host until it is dead
  # (`:wait`); once dead, its exit file. A part of the reading that failed is no answer. A job
  # whose wrapper was killed alone is live while anything of its group runs (F-921, LostJob.tla's
  # `Orphan`), so its lease is held and its command is not run a second time.
  defp read(ctx, mode, timeout) do
    name = ctx.name

    reading =
      case mode do
        :once -> Holder.Process.read(ctx.procs, [name], timeout: timeout, group: true)
        :wait -> Holder.Process.await_dead(ctx.procs, name, timeout, group: true)
      end

    case reading do
      {:ok, %{^name => r}} -> judge(ctx, r)
      {:ok, %{} = r} -> judge(ctx, r)
      other -> {:unknown, {:read, other}}
    end
  end

  defp judge(ctx, reading) do
    cond do
      Holder.Process.dead?(reading) -> exit_file(ctx)
      :unknown in [reading.socket, reading.process, reading.group] -> {:unknown, {:read, reading}}
      true -> {:ok, :live}
    end
  end

  defp exit_file(ctx) do
    args = ["-c", @exit, "caf-exit", ctx.exit]

    case Shell.run(ctx.programs.host, ctx.programs.paths.sh, args, timeout: @call) do
      {:ok, %{status: 0, output: "end " <> value}} -> end_value(String.trim(value))
      other -> {:unknown, {:read, other}}
    end
  end

  # An exit file read empty or out of shape (a full disk, a write cut) is not an end: it reads
  # unknown and is read again later, never raised on.
  defp end_value(value) when value in ~w(timeout canceled none), do: {:ok, {:end, value}}

  defp end_value(value) do
    case Integer.parse(value) do
      {_code, ""} -> {:ok, {:end, value}}
      _ -> {:unknown, {:read, {:exit_file, value}}}
    end
  end

  defp ended("timeout"), do: %{state: "timedout"}
  defp ended("canceled"), do: %{state: "canceled"}
  defp ended("none"), do: %{state: "lost"}
  defp ended(code), do: %{state: "exited", code: String.to_integer(code)}

  defp answer(_ctx, %{state: "timedout"}, fetch, _),
    do: {:unknown, {:timeout, %{fetch: fetch.()}}}

  defp answer(_ctx, %{state: "canceled"}, _fetch, _), do: {:unknown, :canceled}

  defp answer(_ctx, %{state: "lost"}, _fetch, _), do: {:unknown, :no_exit}

  defp answer(ctx, %{state: "exited", code: code}, fetch, bytes) do
    fetch = fetch.()

    log =
      case tail(ctx, "#{bytes}", @call) do
        {:ok, text} -> text
        other -> other
      end

    {:ok, %{exit: code, log: log, fetch: fetch}}
  end

  # A pipe hides the tail's own status, so a log that cannot be read is refused before it; the
  # tail's broken-pipe complaint, once head has its bytes, goes to /dev/null, not into the text.
  @bounded ~S"""
  [ -r "$1" ] || exit 1
  "$2" -c "+$3" "$1" 2>/dev/null | "$4" -c "$5"
  """

  defp bounded(ctx, offset, max, timeout) do
    with {:ok, p} <- Programs.take(ctx.programs, [:sh, :tail, :head]) do
      args = ["-c", @bounded, "sh", ctx.log, p.tail, "#{offset + 1}", p.head, "#{max}"]

      case Shell.run(ctx.programs.host, p.sh, args, timeout: timeout) do
        {:ok, %{status: 0, output: text}} -> {:ok, text}
        other -> {:unknown, {:log, other}}
      end
    end
  end

  # The last `bytes` of the log (`tail -c N`): already bounded.
  defp tail(ctx, from, timeout) do
    args = ["-c", from, ctx.log]

    case Shell.run(ctx.programs.host, ctx.programs.paths.tail, args, timeout: timeout) do
      {:ok, %{status: 0, output: text}} -> {:ok, text}
      other -> {:unknown, {:log, other}}
    end
  end

  defp pause(ms) when ms > 0 do
    receive do
    after
      ms -> :ok
    end
  end

  defp pause(_), do: :ok

  defp now, do: System.os_time(:millisecond)

  defp mono, do: System.monotonic_time(:millisecond)

  # A pool job's row names no host until its grant does: empty, as the column is not null.
  defp row(id, where, worktree, argv, ctx) do
    %{
      id: id,
      argv: Store.text(argv),
      host: if(ctx, do: where.host, else: ""),
      project: where.project,
      name: where.name,
      copy: where[:copy],
      state: "asked",
      worktree: worktree
    }
  end

  defp row_of(jobs, id) do
    case call(jobs, {:get, id}) do
      nil -> {:refused, {:no_job, id}}
      %{} = row -> {:ok, row}
      other -> other
    end
  end

  defp put(jobs, id, fields), do: call(jobs, {:put, id, fields})

  defp call(jobs, request) do
    GenServer.call(jobs, request, @call)
  catch
    :exit, reason -> {:unknown, {:jobs, reason}}
  end

  @impl true
  def init(opts) do
    dir = Keyword.fetch!(opts, :dir)

    with :ok <- keep(Keyword.get(opts, :history_keep, @history_keep), :history_keep),
         :ok <- keep(Keyword.get(opts, :template_keep, @template_keep), :template_keep),
         :ok <- keep(Keyword.get(opts, :pool_lost, 1), :pool_lost),
         :ok <- keep(Keyword.get(opts, :hold_bound, @hold_bound), :hold_bound),
         :ok <- File.mkdir_p(dir),
         {:ok, instance} <- Database.instance(dir),
         {:ok, db} <- Table.open(Path.join(dir, Places.file(:jobs))) do
      config = %{
        hosts: Keyword.fetch!(opts, :hosts),
        copies: Keyword.fetch!(opts, :copies),
        scheduler: Keyword.get(opts, :scheduler),
        nice: Keyword.get(opts, :nice, %{}),
        acts: Keyword.get(opts, :acts),
        history_keep: Keyword.get(opts, :history_keep, @history_keep),
        template_keep: Keyword.get(opts, :template_keep, @template_keep),
        pool_lost: Keyword.get(opts, :pool_lost),
        hold_bound: Keyword.get(opts, :hold_bound, @hold_bound),
        instance: instance
      }

      # A row whose start or run was under way lost its call with the restart: it is owed.
      # Nothing of an `asked` row reached the host: it is interrupted, handed on once, never run.
      # The rows are read here and written after the start (`mark/1`, F-810), so a busy store
      # fails no start, but the first open after an update that adds a column or an index:
      # `Table.open/1` above writes it, and is refused when the store stays busy.
      marks =
        for row <- Table.cut(db) do
          if row.state == "asked",
            do: %{row | state: "interrupted", late: "owed"},
            else: %{row | late: "owed"}
        end

      # A fetch starts once a job's end is written, so only such a row's worktree can hold the
      # temporary folder of a fetch the restart cut. The sweep ends before `init` does, so
      # before the first fetch can start: beside one, it could remove that fetch's live folder.
      Enum.each(Table.ended_worktrees(db), &Copies.sweep_fetch/1)

      s = %{db: db, config: config, on_late_end: Keyword.fetch!(opts, :on_late_end), callers: %{}}
      s = Map.put(s, :marks, marks)

      s =
        Map.merge(s, %{
          on_end: Keyword.get(opts, :on_end),
          runners: %{},
          claims: %{},
          released: []
        })

      # Only a host with a server is swept: with none, runs go on at once.
      swept = not Enum.any?(config.hosts, fn {_, host} -> is_map_key(host, :postgres) end)
      unswept = for {host, %{postgres: _}} <- config.hosts, do: host
      s = Map.merge(s, %{work: nil, queued: [], swept: swept, unswept: unswept})
      {:ok, Map.merge(s, Reader.loop(opts)), {:continue, :start}}
    else
      {:error, reason} -> {:stop, {:dir, reason}}
      refused -> {:stop, refused}
    end
  end

  # A busy store skips the start's settle (F-810), and the next cue or `:tick` runs it again:
  # it reads every owed row from the table, so a settle cut midway leaves only rows it reads
  # again. The sweep starts first, outside the skip, so a skip never forgets its process.
  @impl true
  def handle_continue(:start, %{swept: true} = s),
    do: {:noreply, s |> bounds() |> settled() |> kept() |> started()}

  def handle_continue(:start, s),
    do: {:noreply, s |> host_work(:sweep) |> bounds() |> settled() |> kept() |> started()}

  def handle_continue(:settle, s), do: {:noreply, settled(s)}
  def handle_continue({:drop, id}, s), do: {:noreply, drop(s, id)}

  @impl true
  def handle_cast(:cue, s), do: {:noreply, settled(s)}

  # One claim of the call that is over. The settle then moves the run's holds.
  def handle_cast({:unclaim, ref}, s) do
    Process.demonitor(ref, [:flush])
    {:noreply, held_on(%{s | claims: Map.delete(s.claims, ref)})}
  end

  # The run's own process says so, so its claims of the run are over too.
  def handle_cast({:release, pid, run}, s) do
    {gone, claims} = Map.split_with(s.claims, fn {_ref, claim} -> claim == {pid, run} end)
    for {ref, _claim} <- gone, do: Process.demonitor(ref, [:flush])
    s = %{s | claims: claims, released: [run | s.released]}
    {:noreply, held_on(s)}
  end

  # An owed `DOWN` goes again, unless this tick met the busy store (F-810).
  @impl true
  def handle_info(:tick, s) do
    s =
      case marked(s) do
        {:ok, s} -> Reader.tick(__MODULE__, s, &{:ok, settle_owed(&1)})
        {:busy, s} -> tap(s, &Process.send_after(self(), :tick, &1.interval))
      end

    {:noreply, if(Skip.count(s).streak == 0, do: Skip.repay(s), else: s)}
  end

  # The host work ended, whatever it read (Job.tla's WorkLive and WorkRead): the next one starts.
  def handle_info({:DOWN, ref, :process, _, _}, %{work: %{ref: ref, item: item}} = s) do
    if item == :sweep, do: left(s.unswept)
    {:noreply, next_work(%{s | work: nil, swept: s.swept or item == :sweep})}
  end

  # A process at work for a run ended (F-923, CopyPick.tla's `ClientDies`).
  def handle_info({:DOWN, ref, :process, _, _}, s) when is_map_key(s.claims, ref),
    do: {:noreply, held_on(%{s | claims: Map.delete(s.claims, ref)})}

  # The caller's process ended with its run under way: a row still `asked` sent nothing and is
  # interrupted, as after a restart; one starting or running is owed its end. Either way its
  # row settles, so the lease it holds is released.
  # A started job's runner ended (F-576): its row is treated as at any caller's end, and once
  # it holds its end with no fetch named, its fetch is `not_fetched` and its starter woken.
  # Each `DOWN` comes once, so one that meets a busy store is owed (F-810) with its runner kept,
  # and `:tick` sends it again. A second run reads the row its first run left: an `interrupted`
  # row only wakes its starter again, under the starter's key.
  def handle_info({:DOWN, ref, :process, _, _} = down, s) when is_map_key(s.runners, ref) do
    id = elem(s.runners[ref], 0)

    __MODULE__
    |> Skip.owe(s, down, fn s ->
      s = %{s | runners: Map.delete(s.runners, ref)}

      case Table.get(s.db, id) do
        %{state: "asked"} = row ->
          write(s, %{row | state: "interrupted", late: "owed"})

        %{state: st, late: nil} = row when st in ~w(starting running) ->
          write(s, %{row | late: "owed"})

        _ ->
          wake(s, id)
      end

      s
    end)
    |> dropped(down, id)
  end

  def handle_info({:DOWN, ref, :process, _, _} = down, s) when is_map_key(s.callers, ref) do
    id = s.callers[ref]

    __MODULE__
    |> Skip.owe(s, down, fn s ->
      s = %{s | callers: Map.delete(s.callers, ref)}

      case Table.get(s.db, id) do
        %{state: "asked"} = row ->
          write(s, %{row | state: "interrupted", late: "owed"})

        %{state: st, late: nil} = row when st in ~w(starting running) ->
          write(s, %{row | late: "owed"})

        _ ->
          :ok
      end

      s
    end)
    |> dropped(down, id)
  end

  # A `DOWN` of no runner or caller: a repaid one whose work was done since is no longer owed.
  def handle_info({:DOWN, _, :process, _, _} = down, s),
    do: {:noreply, if(down in Skip.owed(s), do: Skip.owe(__MODULE__, s, down, & &1), else: s)}

  # The drop follows a `DOWN` whose work is done; an owed one drops at its repay.
  defp dropped(s, down, id) do
    if down in Skip.owed(s),
      do: {:noreply, s},
      else: {:noreply, s, {:continue, {:drop, id}}}
  end

  @impl true
  def handle_call(request, from, state) do
    # A read takes no write lock, so its answer never says the store is busy.
    if read?(request),
      do: handle_request(request, from, state),
      else: marked_call(request, from, state)
  end

  defp marked_call(request, from, state) do
    case marked(state) do
      {:ok, s} -> Skip.call(s, fn -> handle_request(request, from, s) end)
      {:busy, s} -> {:reply, {:unknown, :store_busy}, s}
    end
  end

  # The marks `init` read, written before any other write of this start (F-810): no call of this
  # start writes a row until they are, so each mark is still the row as the earlier start left
  # it. Until then, a call that writes answers `{:unknown, :store_busy}`, as a busy store does,
  # and a read shows the rows as the earlier start left them. They are a guarded step of their
  # own (`marked/1`), kept before any other work runs: a later write in the same guard that met
  # the busy store would give back the marks, and they would be written again over rows this
  # start moved since. Every path goes through `marked/1` or `settled/1`.
  defp marked(s), do: Skip.write(__MODULE__, s, fn -> mark(s) end)

  defp settled(s) do
    case marked(s) do
      {:ok, s} -> Skip.tick(__MODULE__, s, &settle_owed/1)
      {:busy, s} -> s
    end
  end

  # `TrackerCue.tla`'s Started: the last start may have died after a row's write and before its
  # cue, so one cue with no ids, after this start's own writes, says to read every row. A write
  # a busy store put off is cued by its id when it is made.
  defp started(s) do
    s.notify.(%{topic: "jobs"})
    s
  end

  defp mark(%{marks: []} = s), do: s

  defp mark(s) do
    # Each is cued as every write is: a cue shows only the rows it names (F-905).
    for row <- s.marks, do: store(s, row)
    %{s | marks: []}
  end

  defp read?(request) when request in [:config, :rows, :owed, :cloned, :host_work], do: true
  defp read?({kind, _key}) when kind in [:get, :history, :config], do: true
  defp read?(_request), do: false

  defp handle_request(:config, _from, s), do: {:reply, {:ok, s.config}, s}

  # Clone.tla's Restart: a run first asks for the config, and none is given it before the
  # start's sweep ended, so the sweep never drops a clone or a build a run of this life makes.
  defp handle_request({:config, :run}, _from, %{swept: false} = s),
    do: {:reply, {:refused, :sweeping}, s}

  defp handle_request({:config, :run}, _from, s), do: {:reply, {:ok, s.config}, s}

  defp handle_request(:host_work, _from, s) do
    work = s.work && s.work.item
    {:reply, {:ok, %{work: work, queued: s.queued, swept: s.swept, unswept: s.unswept}}, s}
  end

  defp handle_request(:unswept, _from, s), do: {:reply, s.unswept, s}

  defp handle_request({:swept, host}, {pid, _}, %{work: %{pid: pid}} = s) do
    if s.swept, do: Logger.info("caf jobs: the database server of host #{host} is swept now")
    {:reply, :ok, %{s | unswept: List.delete(s.unswept, host)}}
  end

  # Clone.tla's LateTake (F-1048): the late sweep may drop `prefix` when no row that names a
  # clone has it. Until the next one, or the work's end, no row gets a clone of that prefix.
  defp handle_request({:take, prefix}, {pid, _}, %{work: %{pid: pid}} = s) do
    if prefix in Enum.map(Table.cloned(s.db), &Database.prefix(s.config.instance, &1.id)),
      do: {:reply, {:refused, :named}, s},
      else: {:reply, :ok, put_in(s.work[:taking], prefix)}
  end

  # A write of the host work (Job.tla's Record): taken only from the work this process runs now,
  # and an end only on a row that holds none (`EndOnce`), so a late one applies once.
  defp handle_request({:worked, id, fields}, {pid, _}, %{work: %{pid: pid}} = s) do
    case Table.get(s.db, id) do
      nil ->
        {:reply, {:refused, {:no_job, id}}, s}

      %{state: state} when is_map_key(fields, :state) and state in @ended ->
        {:reply, {:refused, {:ended, state}}, s}

      row ->
        {:reply, write(s, fenced(Map.merge(row, fields), s.db)), s}
    end
  end

  # The work dropped a row's clone: the row names none from then on.
  defp handle_request({:dropped, id}, {pid, _}, %{work: %{pid: pid}} = s) do
    case Table.get(s.db, id) do
      nil -> {:reply, {:refused, {:no_job, id}}, s}
      row -> {:reply, put_row(s, %{row | clone: nil}), s}
    end
  end

  # From a work this process no longer runs: stale, dropped.
  defp handle_request({:worked, _id, _fields}, _from, s), do: {:reply, {:refused, :stale}, s}
  defp handle_request({:dropped, _id}, _from, s), do: {:reply, {:refused, :stale}, s}
  defp handle_request({:swept, _host}, _from, s), do: {:reply, {:refused, :stale}, s}
  defp handle_request({:take, _prefix}, _from, s), do: {:reply, {:refused, :stale}, s}
  defp handle_request(:rows, _from, s), do: {:reply, Table.all(s.db), s}
  defp handle_request(:owed, _from, s), do: {:reply, Table.owed(s.db), s}
  defp handle_request(:cloned, _from, s), do: {:reply, Table.cloned(s.db), s}
  defp handle_request({:get, id}, _from, s), do: {:reply, Table.get(s.db, id), s}
  defp handle_request({:history, key}, _from, s), do: {:reply, History.of(s.db, key), s}
  defp handle_request({:of_run, run}, _from, s), do: {:reply, Table.of_run(s.db, run), s}

  # The copy's check and the row's write are one step here, so two runs `alone` never share it.
  # A started job's row was written `asked` at its start (F-576): its own runner takes it on,
  # with its key and starter kept, and is already watched.
  defp handle_request({:ask, %{id: id} = row, caller, alone}, _from, s) do
    other = if alone, do: Table.open_beside(s.db, row)
    kept = Table.get(s.db, id)
    adopt = match?(%{state: "asked"}, kept) and {id, caller} in Map.values(s.runners)

    cond do
      kept && not adopt ->
        {:reply, {:refused, {:job_exists, id}}, s}

      other ->
        {:reply, {:refused, {:copy_busy, other}}, s}

      adopt ->
        {:reply, put_row(s, Map.merge(kept, row)), s}

      true ->
        s = put_in(s.callers[Process.monitor(caller)], id)
        {:reply, put_row(s, row), s}
    end
  end

  # F-576, Job.tla's `Start`: the key's check, the row's write and the answer are one step.
  defp handle_request({:start, key, where, worktree, argv, opts}, _from, s) do
    case Table.live_key(s.db, key) do
      %{id: live} ->
        {:reply, {:refused, {:live, live}}, s}

      nil ->
        id = "job-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        pool = match?(%{where: :pool}, Keyword.get(opts, :lease))
        row = row(id, where, worktree, argv, not pool)
        row = Map.merge(row, %{key: key, starter: Keyword.get(opts, :starter)})
        :ok = put_row(s, row)
        spec = {where, worktree, argv, opts}
        jobs = self()
        pid = spawn_link(fn -> runner(jobs, id, spec) end)
        {:reply, {:ok, id}, put_in(s.runners[Process.monitor(pid)], {id, pid})}
    end
  end

  # A started job's run answered (F-576): a row still `asked` was refused before it was sent;
  # an ended one keeps the fetch's outcome. One still open is owed, its fetch named later.
  defp handle_request({:ran, id, answer, paths}, _from, s) do
    case Table.get(s.db, id) do
      %{state: "asked"} = row ->
        fetched = %{"not_fetched" => "not_run"}
        new = %{row | state: "refused", reason: word(answer), fetched: Store.text(fetched)}
        {:reply, write(s, new), s}

      %{state: state, fetched: nil} = row when state in @ended ->
        {:reply, put_row(s, %{row | fetched: Store.text(fetched(answer, paths))}), s}

      _ ->
        {:reply, :ok, s}
    end
  end

  # A row that holds an end keeps it: a write of a state still on its way from a call whose row
  # `Jobs` has settled is refused (`EndOnce`).
  # A clone's name is written only while no other row that names a clone has its prefix (two ids
  # whose hashes are alike, F-408): one run's drop never takes another's databases
  # (Clone.tla's ExtrasKeptWhileRunning).
  defp handle_request({:put, id, fields}, _from, s) do
    case {Table.get(s.db, id), prefix_taken(s, id, fields)} do
      {nil, _} ->
        {:reply, {:refused, {:no_job, id}}, s}

      {%{state: state}, _} when is_map_key(fields, :state) and state in @ended ->
        {:reply, {:refused, {:ended, state}}, s}

      {_, other} when other != nil ->
        {:reply, {:refused, {:db, {:prefix_taken, other}}}, s}

      {row, nil} ->
        new =
          if is_map_key(fields, :state),
            do: fenced(Map.merge(row, fields), s.db),
            else: Map.merge(row, fields)

        reply = write(s, new)
        if reply == :ok, do: history(s, row, new)
        reply = with :ok <- reply, do: stale(new)
        {:reply, reply, forget(s, id, fields), {:continue, {:drop, id}}}
    end
  end

  defp handle_request({:hold, place, order, caller}, _from, s) do
    with {:ok, _copy} = held <- Holds.take(s.db, place, order) do
      # Asked again for each job, by one process: one claim of it is enough.
      if {caller, place.run} in Map.values(s.claims),
        do: {:reply, held, s},
        else: {:reply, held, put_in(s.claims[Process.monitor(caller)], {caller, place.run})}
    else
      refused -> {:reply, refused, s}
    end
  end

  # The same run comes back to a host where an older job of it is open: that job is read or taken
  # back first, and only then may another sync into the copy (F-923).
  defp handle_request({:claim, run, where, id, caller}, _from, s) do
    beside = id && Table.open_beside(s.db, Map.put(where, :id, id))

    with :ok <- Holds.check(s.db, run, where.host, Table.copy(where)),
         nil <- beside do
      ref = Process.monitor(caller)
      {:reply, {:ok, ref}, put_in(s.claims[ref], {caller, run})}
    else
      {:refused, _why} = refused -> {:reply, refused, s}
      older -> {:reply, {:refused, {:copy_busy, older}}, s}
    end
  end

  # F-371: the grant is written on a row still `asked` only while its run holds no end; else
  # the row is refused, so its lease is released and nothing is sent.
  # F-387: a pool grant's host is written with it, and with `alone` its copy is checked there
  # in the same step: a copy busy on that host is a placement refused (F-373's new-5).
  defp handle_request({:lease, id, lease, place}, _from, s) do
    case Table.get(s.db, id) do
      nil ->
        {:reply, {:refused, {:no_job, id}}, s}

      %{state: "asked"} = row ->
        granted = granted(row, lease, place)

        cond do
          other = run_end(s.db, row) ->
            run_ended(s, row, other)

          holder = place && place.alone && Table.open_beside(s.db, granted) ->
            # The grant is the row's still, as a placement refused away keeps it.
            write(s, %{granted | state: "refused", reason: "copy_busy", retry_at: nil})
            s = forget(s, id, %{state: "refused"})
            reply = {:refused, {:placement, :copy_busy}}

            # F-403: a holder owed its end (its lease released `host_lost` past the bound, the
            # one case the grant does not see, F-402) is read now, not at the next tick or cue:
            # the host was just granted from a fresh beat, so the ask again finds the copy free.
            if Table.get(s.db, holder).late == "owed",
              do: {:reply, reply, s, {:continue, :settle}},
              else: {:reply, reply, s}

          true ->
            {:reply, write(s, granted), s}
        end

      row ->
        {:reply, write(s, granted(row, lease, place)), s}
    end
  end

  defp handle_request({:result, run}, _from, s) do
    case Table.of_run(s.db, run) do
      [] -> {:reply, {:refused, {:no_run, run}}, s}
      rows -> {:reply, {:ok, Enum.find(rows, :none, &run_end?/1)}, s}
    end
  end

  # Nothing of an `asked` row reached the host: it is interrupted, as at its caller's end. A row
  # under way is owed, its cancel asked, and its settle queued as the host work.
  defp handle_request({:cancel, id}, _from, s) do
    case Table.get(s.db, id) do
      nil ->
        {:reply, {:refused, {:no_job, id}}, s}

      %{state: "asked"} = row ->
        {:reply,
         with(
           :ok <- write(s, %{row | state: "interrupted", late: "owed", cancel: "asked"}),
           do: {:ok, :asked}
         ), s, {:continue, {:drop, id}}}

      %{state: state} = row when state in @open ->
        reply = with :ok <- write(s, %{row | cancel: "asked", late: "owed"}), do: {:ok, :asked}
        {:reply, reply, s, {:continue, :settle}}

      _ended ->
        {:reply, {:ok, :ended}, s}
    end
  end

  # LostJob.tla's `Send` (F-913): the job is the run's from this step on, only while the run
  # holds no end, which an older job of it may have reached since the grant. The same step asks
  # each older job of the run to stop, and makes a lost one that waited for it stale (F-920), in
  # one transaction, so a crash loses neither.
  defp handle_request({:advance, id, from, fields}, _from, s) do
    with %{state: ^from} = row <- Table.get(s.db, id),
         {_row, nil} <- {row, run_end(s.db, row)} do
      new = Map.merge(row, fields)
      stops = for older <- older(s.db, new), do: %{older | cancel: "asked", late: "owed"}
      rows = [new | stops] ++ passed(s.db, new)
      Store.transaction(s.db, fn -> for r <- rows, do: :ok = Table.put(s.db, r) end)
      s.notify.(%{topic: "jobs", ids: Enum.map(rows, & &1.id)})
      wake(s, id)
      s = forget(s, id, fields)
      if stops == [], do: {:reply, :ok, s}, else: {:reply, :ok, s, {:continue, :settle}}
    else
      nil -> {:reply, {:refused, {:no_job, id}}, s}
      %{state: state} -> {:reply, {:refused, {:row, state}}, s}
      {row, other} -> run_ended(s, row, other)
    end
  end

  # LostJob.tla's `Back`: the row reads refused, not owed, since the run it was asked for goes on.
  defp handle_request({:withdraw, id}, _from, s) do
    case Table.get(s.db, id) do
      nil ->
        {:reply, {:refused, {:no_job, id}}, s}

      %{state: "asked"} = row ->
        write(s, %{row | state: "refused", reason: "withdrawn", retry_at: nil})
        {:reply, {:ok, :withdrawn}, unwatch(s, id), {:continue, {:drop, id}}}

      row ->
        {:reply, if(sent?(row), do: {:refused, {:sent, row.state}}, else: {:ok, :withdrawn}), s}
    end
  end

  # A call waits for a sent job again: its end is that call's, and is owed once the call is gone.
  defp handle_request({:await, id, caller}, _from, s) do
    case Table.get(s.db, id) do
      nil ->
        {:reply, {:refused, {:no_job, id}}, s}

      %{state: state} = row when state not in @open ->
        {:reply, {:ok, row}, s}

      %{cancel: "asked"} ->
        {:reply, {:refused, {:cancel_asked, id}}, s}

      %{late: nil} ->
        {:reply, {:refused, {:awaited, id}}, s}

      row ->
        row = %{row | late: nil}
        write(s, row)
        s = unwatch(s, id)
        {:reply, {:ok, row}, put_in(s.callers[Process.monitor(caller)], id)}
    end
  end

  defp handle_request({:owe, id}, _from, s) do
    case Table.get(s.db, id) do
      nil -> {:reply, {:refused, {:no_job, id}}, s}
      row -> {:reply, write(s, %{row | late: "owed"}), s}
    end
  end

  # F-369: an end the run's own call read, of a run with a history key, is its time on that
  # host. An owed row's end was read late, so its time is not the run's; it writes none.
  defp history(s, %{state: from}, %{history: key, began: began, late: nil} = row)
       when from not in @ended and is_binary(key) and is_integer(began) do
    if row.state in ~w(exited timedout) do
      at = now()
      fields = %{key: key, host: row.host, job: row.id, duration: max(at - began, 0)}
      fields = Map.merge(fields, %{ended: row.state, code: row.code, at: at})
      History.record(s.db, fields, s.config.history_keep)
      Holds.sweep(s.db, row, s.config.history_keep)
    end
  end

  defp history(_s, _row, _new), do: :ok

  defp granted(row, lease, nil), do: %{row | lease: lease}
  defp granted(row, lease, %{host: host}), do: %{row | lease: lease, host: host}

  # A row whose run holds its end, job `other`'s, is refused with nothing sent.
  defp run_ended(s, %{id: id} = row, other) do
    write(s, %{row | state: "refused", reason: "run_ended", retry_at: nil})
    {:reply, {:refused, {:run_ended, other.id}}, unwatch(s, id), {:continue, {:drop, id}}}
  end

  # A row its run has settled needs no watch on its caller.
  defp forget(s, id, %{state: state}) when state in @ended, do: unwatch(s, id)
  defp forget(s, _id, _fields), do: s

  defp unwatch(s, id) do
    case Enum.find(s.callers, fn {_ref, of} -> of == id end) do
      {ref, _} ->
        Process.demonitor(ref, [:flush])
        %{s | callers: Map.delete(s.callers, ref)}

      nil ->
        s
    end
  end

  # F-760: once `init` settled its rows, a turn kept `starting` for a row that owes nothing goes
  # back. A service's turn is `Services`' own (`service:<name>`).
  defp kept(s) do
    Held.give_back_kept(s.config.copies, "Jobs", fn
      "service:" <> _ ->
        :other

      id ->
        case Table.get(s.db, id) do
          nil -> :no_row
          %{state: state, late: late} when state in @ended and late != "owed" -> :settled
          %{state: state, late: late} -> {:owed, state, late}
        end
    end)

    s
  end

  # The settle's part here, with no host: an end already written whose hand-on a crash cut is
  # handed on, and a started job's end whose wake a restart or a refused tell left wakes its
  # starter (F-576). Then the host work reads each owed row's job on its host.
  defp settle_owed(s) do
    s = settle_holds(s)

    for %{state: state} = row <- Table.owed(s.db), state in @ended, do: write(s, row)
    for id <- Table.unwoken(s.db), do: wake(s, id)

    host_work(s, :settle)
  end

  # The holds as far as they can go now (F-923): a busy store leaves them to the next tick. A
  # release is kept in memory until its row says so; one a restart loses ends by the bound.
  defp held_on(s), do: Skip.tick(__MODULE__, s, &settle_holds/1)

  defp settle_holds(s) do
    for run <- s.released, do: Holds.over(s.db, run)
    claimed = MapSet.new(s.claims, fn {_ref, {_pid, run}} -> run end)
    Holds.settle(s.db, claimed, now(), s.config.hold_bound)
    %{s | released: []}
  end

  defp bounds(s), do: Skip.tick(__MODULE__, s, &tap(&1, fn s -> Holds.restart(s.db) end))

  # A row that holds its end and names a clone has the clone dropped by the host work.
  defp drop(s, id) do
    case id && Table.get(s.db, id) do
      %{clone: name, state: state} when is_binary(name) and state in @ended ->
        host_work(s, {:drop, id})

      _ ->
        s
    end
  end

  # F-728, Job.tla's WorkStart: the host work runs in a process of its own, linked so it ends
  # with this one, so this process answers every read while a host is slow. One work at a time,
  # in the order asked, as when this process did it: the start's sweep before any settle, and a
  # settle's ends before its drops. A work asked while it is queued is queued once.
  defp host_work(s, item) do
    queued = if item in s.queued, do: s.queued, else: s.queued ++ [item]
    next_work(%{s | queued: queued})
  end

  defp next_work(%{work: nil, queued: [item | rest]} = s) do
    {jobs, config} = {self(), s.config}
    pid = spawn_link(fn -> work(jobs, config, item) end)
    %{s | work: %{pid: pid, ref: Process.monitor(pid), item: item}, queued: rest}
  end

  defp next_work(s), do: s

  # The host work's body, in its own process: it reads rows from `Jobs` and writes through it.
  defp work(jobs, config, :sweep), do: sweep(jobs, config)

  # Reads each owed row's job on the host once; its end is written by `Jobs`, the one writer
  # that hands it on. A row still live, or unread, waits for the next cue.
  defp work(jobs, config, :settle) do
    with rows when is_list(rows) <- call(jobs, :owed) do
      for row <- rows do
        put = &call(jobs, {:worked, row.id, &1})

        with {:ok, ctx} <- context_of(config, row.id, row, @settle_read, :reach) do
          settle_row(ctx, row, @settle_read, put)

          with {:ok, now} <- row_of(jobs, row.id),
               do: end_canceled(ctx, held_end(config, now, put), put)
        end
      end

      with rows when is_list(rows) <- call(jobs, :cloned), do: drop_clones(jobs, config, rows)
      late_sweep(jobs, config)
    end
  end

  defp work(jobs, config, {:drop, id}) do
    with {:ok, row} <- row_of(jobs, id), do: drop_clones(jobs, config, [row])
  end

  # The other row that names a clone and has the prefix of `id`, when `fields` name its clone;
  # `:sweep` while the late sweep drops that prefix.
  defp prefix_taken(s, id, %{clone: name}) when is_binary(name) do
    prefix = Database.prefix(s.config.instance, id)

    if s.work[:taking] == prefix do
      :sweep
    else
      Enum.find_value(Table.cloned(s.db), fn row ->
        if row.id != id and Database.prefix(s.config.instance, row.id) == prefix, do: row.id
      end)
    end
  end

  defp prefix_taken(_s, _id, _fields), do: nil

  # Clone.tla's Drop (F-372, F-408): a row that holds its end has every database of its prefix
  # dropped, then its clone, and then names none. A drop the host did not answer is tried again
  # at the next settle.
  defp drop_clones(jobs, config, rows) do
    for %{clone: name, state: state} = row <- rows, is_binary(name) and state in @ended do
      prefix = Database.prefix(config.instance, row.id)

      with {:ok, {server, ctx}} <- server(config, row.host, @settle_read),
           :ok <- Database.drop_prefix(ctx, server, prefix, @database),
           :ok <- Database.drop(ctx, server, name, @database),
           do: call(jobs, {:dropped, row.id})
    end
  end

  # Clone.tla's Restart: at its start, `Jobs` drops on each host with a server every build a
  # restart cut, every clone and every prefix (F-408) whose job is not open (ended, or its row
  # gone), and every template past `:template_keep` but the newest of its family (F-386). Only
  # its own instance's names,
  # and those of before F-386, which name no instance. Here alone a template is retired: no
  # run of this `Jobs` is between its template and its clone yet, as each first asks `Jobs` for
  # its config and is refused `:sweeping` until this ended, and one of the process a restart
  # ended writes its clone's name to a process that is gone (Clone.tla's
  # TemplateKeptWhileUsed). A host whose server did not answer, or not each drop, is swept by
  # `late_sweep/2`.
  defp sweep(jobs, config) do
    with all when is_list(all) <- call(jobs, :rows) do
      for {host, %{postgres: _}} <- config.hosts,
          sweep_host(config, host, all),
          do: call(jobs, {:swept, host})
    end
  end

  # Whether the host is swept.
  defp sweep_host(config, host, all) do
    rows = Map.new(all, &{&1.id, &1.state})

    # F-713: only a row that names a clone was given its prefix, so only it keeps the prefix.
    open =
      for %{id: id, state: state, clone: clone} <- all,
          state in @open and is_binary(clone),
          into: MapSet.new(),
          do: Database.prefix(config.instance, id)

    on_server(config, host, fn ctx, server, found ->
      old = found.legacy
      now = System.os_time(:millisecond)

      builds =
        for build <- found.builds ++ old.builds, do: Database.drop(ctx, server, build, @database)

      clones =
        for {prefix, ids} <- [
              {"caf_#{config.instance}_job_", found.clones},
              {"caf_job_", old.clones}
            ],
            id <- ids,
            rows[id] not in @open,
            do: Database.drop(ctx, server, prefix <> id, @database)

      prefixes =
        for prefix <- found.prefixes,
            not MapSet.member?(open, prefix),
            do: Database.drop_prefix(ctx, server, prefix, @database)

      templates =
        for t <- Database.retire(found.templates, config.template_keep, now) ++ old.templates,
            do: Database.drop_template(ctx, server, t, @database)

      Enum.all?(builds ++ clones ++ prefixes ++ templates, &(&1 == :ok))
    end)
  end

  # What `fun` says of the databases a sweep may drop on the host. A host with no server has
  # none, so it is swept. One that did not answer is not.
  defp on_server(config, host, fun) do
    with {:ok, {server, ctx}} <- server(config, host, @settle_read),
         {:ok, found} <- Database.orphans(ctx, server, config.instance, @database) do
      fun.(ctx, server, found)
    else
      answer -> answer == {:refused, {:db, :no_server}}
    end
  end

  # Clone.tla's late sweep (F-1048): each host the start's sweep left is swept beside the runs of
  # this life. So the databases are listed first and the rows read after: a run writes its row
  # before it makes a clone. Only what no row names is dropped. A cut build and an old template
  # wait for the next start, since a run may be at work on one. The first drop not answered ends
  # it until the next settle.
  defp late_sweep(jobs, config) do
    with hosts when is_list(hosts) <- call(jobs, :unswept) do
      for host <- hosts,
          on_server(config, host, &late_drops(jobs, config, &1, &2, &3)),
          do: call(jobs, {:swept, host})
    end
  end

  defp late_drops(jobs, config, ctx, server, found) do
    with rows when is_list(rows) <- call(jobs, :cloned) do
      named = MapSet.new(rows, & &1.id)

      Enum.all?(found.prefixes, fn prefix ->
        case call(jobs, {:take, prefix}) do
          :ok -> Database.drop_prefix(ctx, server, prefix, @database) == :ok
          answer -> answer == {:refused, :named}
        end
      end) and
        Enum.all?(found.clones, fn id ->
          id in named or
            Database.drop(ctx, server, "caf_#{config.instance}_job_#{id}", @database) == :ok
        end)
    else
      _unread -> false
    end
  end

  defp left([]), do: :ok

  defp left(hosts) do
    Logger.warning(
      "caf jobs: the start's sweep left databases on #{Enum.join(hosts, ", ")}: the server did " <>
        "not answer in time. A later settle drops the clones that no job names. Cut builds and " <>
        "old templates wait for the next start"
    )
  end

  # A running row whose cancel is asked: its job is ended on its host, then waited for there, and
  # its end is the row's once it reads dead. A cancel that could not reach the host, or a job not
  # dead within the wait, is tried again at the next settle.
  defp end_canceled(ctx, %{state: "running", cancel: "asked"}, put) do
    with {:ok, _sent_gone_or_ended} <- stop_on_host(ctx, "canceled", @settle_read),
         {:ok, {:end, value}} <- read(ctx, :wait, @settle_read),
         :ok <- cut_build(ctx, value),
         do: put.(ended(value))
  end

  # LostJob.tla's `TimeOut` (F-921): a job past its deadline whose wrapper died alone, and its
  # timer with it, is ended here, and its end is `timeout`. A row with no deadline waits for a
  # cancel.
  defp end_canceled(ctx, %{state: "running", deadline: deadline}, put)
       when is_integer(deadline) do
    with true <- now() > deadline + @grace,
         {:ok, :sent} <- stop_on_host(ctx, "timeout", @settle_read),
         {:ok, {:end, value}} <- read(ctx, :wait, @settle_read),
         :ok <- cut_build(ctx, value),
         do: put.(ended(value))
  end

  defp end_canceled(_ctx, _row, _put), do: :ok

  # F-465, `Pool.tla`'s `End` for any marked lease: an owed row has no waiter to read its
  # lease (its call gave up, or a restart cut it), so the settle reads it, and a lease a hold
  # marked `end` has its job's cancel asked here. A read that fails says nothing: the next
  # settle reads again, as does a cancel `Jobs` did not write.
  defp held_end(%{scheduler: scheduler}, %{state: "running", cancel: nil} = row, put)
       when scheduler != nil and is_integer(row.lease) and is_binary(row.host) do
    with {:ok, %{end_asked: why}} when is_binary(why) <-
           Scheduler.lease(scheduler, row.lease, timeout: @settle_read),
         :ok <- put.(%{cancel: "asked"}) do
      %{row | cancel: "asked"}
    else
      _unmarked_unread_or_unwritten -> row
    end
  end

  defp held_end(_config, row, _put), do: row

  # One read for the wrapper's record, then the stop, checked against it in one shell. `word` is
  # the end the stop writes.
  defp stop_on_host(ctx, word, timeout) do
    name = ctx.name
    %{sh: sh, ps: ps, kill: kill, mkdir: mkdir, sleep: sleep} = ctx.programs.paths

    with {:ok, %{^name => %{record: %{pid: pid, start: start}}}} <-
           Holder.Process.read(ctx.procs, [name], timeout: timeout) do
      record = Holder.Process.record_path(ctx.procs, name)
      wait = :erlang.float_to_binary(@term_wait / 1000, decimals: 3)
      args = ["-c", @cancel, "caf-cancel", ps, kill, mkdir, ctx.exit, "#{pid}", start]
      args = args ++ [record, sleep, wait, word]

      case Shell.run(ctx.programs.host, sh, args, timeout: timeout + @term_wait) do
        {:ok, %{status: 0, output: "sent\n"}} -> {:ok, :sent}
        {:ok, %{status: 0, output: "gone\n"}} -> {:ok, :gone}
        {:ok, %{status: 0, output: "ended\n"}} -> {:ok, :ended}
        {:ok, %{status: 0, output: "live\n"}} -> {:ok, :live}
        other -> {:unknown, {:cancel, other}}
      end
    else
      other -> {:unknown, {:cancel, other}}
    end
  end

  # F-371, RemoteRun.tla's `Decide`: an end read from the host is the run's only under the
  # run's current fence, the greatest lease of its jobs sent; under an older one the row keeps
  # it as its own, stale. A grant with nothing sent does not count (F-913, LostJob.tla's
  # `FenceAtGrant`): it may be withdrawn, or refused where it was placed, and the older job's
  # end is then the run's.
  defp fenced(%{state: state, lease: lease, stale: nil} = row, db)
       when state in @host_ends and is_integer(lease) do
    case fence(db, row) do
      current when current > lease -> %{row | stale: current}
      _ -> row
    end
  end

  defp fenced(row, _db), do: row

  defp fence(db, row) do
    db
    |> Table.of_run(row.run || row.id)
    |> Enum.filter(&(sent?(&1) and is_integer(&1.lease)))
    |> Enum.map(& &1.lease)
    |> Enum.max(fn -> row.lease end)
  end

  # Whether a job is one of its run's: its start was sent, or it was granted the workstation,
  # where its caller runs it.
  defp sent?(%{began: began}) when is_integer(began), do: true
  defp sent?(%{state: "refused", reason: "local"}), do: true
  defp sent?(_row), do: false

  # The jobs of `row`'s run sent under an older lease, still open and not asked to stop.
  defp older(db, %{lease: lease} = row) when is_integer(lease) do
    for %{state: state, cancel: nil, lease: held} = other <- Table.of_run(db, row.run || row.id),
        state in ~w(starting running) and is_integer(held) and held < lease,
        do: other
  end

  defp older(_db, _row), do: []

  # LostJob.tla's `LostStaysEnd` (F-920): the lost jobs of `row`'s run whose end was not told yet,
  # as rows made stale by `row`, which is sent now.
  defp passed(db, %{lease: lease} = row) when is_integer(lease) do
    for other <- Table.of_run(db, row.run || row.id),
        untold?(other),
        other.id != row.id,
        do: %{other | stale: lease, late: "stale"}
  end

  defp passed(_db, _row), do: []

  # The call that read a stale end hears it, and fetches nothing.
  defp stale(%{stale: fence}) when is_integer(fence), do: {:unknown, {:stale, fence}}
  defp stale(_row), do: :ok

  # The row of another job of `row`'s run that holds the run's end. No grant is written and no
  # job sent after it, so every end that is not stale was read under the run's current fence.
  defp run_end(db, row) do
    Enum.find(Table.of_run(db, row.run || row.id), &(&1.id != row.id and run_end?(&1)))
  end

  # A lost job whose end was not handed on is no end of its run yet (F-920, LostJob.tla's `gone`).
  defp run_end?(row), do: row.state in @host_ends and is_nil(row.stale) and not untold?(row)

  defp untold?(row), do: match?(%{state: "lost", late: "owed", stale: nil}, row)

  # Whether a request of `row`'s run is not sent yet. Its job may still give the run an end.
  defp asked_again?(db, row),
    do: Enum.any?(Table.of_run(db, row.run || row.id), &(&1.state == "asked"))

  # Every write of a row goes here: an owed row that has ended is written, handed on, then
  # marked told. The end is written before the hand-on, so a busy store that skips the write
  # skips the hand-on too (F-469). One whose told mark meets a busy store stays owed and is
  # handed on again, as after a crash between the two.
  # One whose end is stale (F-371) is not the run's: it is not handed on, and is marked stale.
  # A lost one waits, owed, while a request of its run is not sent (F-920, LostJob.tla's
  # `LostWaits`): the settle hands it on once that request ended unsent, and the send makes it stale.
  # The hand-on answers `:ok` (the end is stored: told) or `{:unknown, reason}` (not stored: the
  # row stays owed, and the next cue hands it again). Any other answer is the app's bug: it raises.
  defp write(s, %{late: "owed", stale: fence} = row) when is_integer(fence),
    do: put_row(s, %{row | late: "stale"})

  defp write(s, %{late: "owed", state: state} = row) when state in @ended do
    if Table.get(s.db, row.id) != row, do: put_row(s, row)

    if state == "lost" and asked_again?(s.db, row), do: :ok, else: hand_on(s, row)
  end

  defp write(s, row), do: put_row(s, row)

  defp hand_on(s, row) do
    late = %{job: row.id, run: row[:run] || row.id, end: late_end(row), fetch: :not_fetched}

    case s.on_late_end.(late) do
      :ok -> put_row(s, %{row | late: "told"})
      {:unknown, _reason} -> :ok
    end
  end

  # A caller's copy of a row read before its wake keeps the wake's fields: they are only ever
  # set, so a later write of that copy never tells the starter again.
  defp put_row(s, row) do
    kept = Table.get(s.db, row.id) || %{}
    row = Map.put(row, :fetched, row[:fetched] || kept[:fetched])
    row = Map.put(row, :woke, row[:woke] || kept[:woke])
    :ok = store(s, row)
    wake(s, row.id)
  end

  defp store(s, row) do
    :ok = Table.put(s.db, row)
    s.notify.(%{topic: "jobs", ids: [row.id]})
    :ok
  end

  # Job.tla's `Tell` and `Woken` (F-576): a started job's row that holds its end and its
  # fetch's outcome is handed to `:on_end` until it answers `:ok`, then marked `woke`, so its
  # starter hears it at least once; the app's Mailbox key, `job:<id>:ended`, drops a repeat.
  # An end whose runner is gone without naming the fetch (a restart, a late end) fetched
  # nothing.
  defp wake(s, id) do
    case Table.get(s.db, id) do
      %{key: key, woke: nil, state: state} = row when is_binary(key) and state in @ended ->
        running = Enum.any?(Map.values(s.runners), &match?({^id, _}, &1))

        cond do
          row.fetched -> tell(s, row)
          running -> :ok
          true -> tell(s, %{row | fetched: Store.text(%{"not_fetched" => "late"})})
        end

      _ ->
        :ok
    end
  end

  # With no `:on_end` there is no one to wake: the row keeps its fetch's outcome, once.
  defp tell(%{on_end: nil} = s, row),
    do: if(Table.get(s.db, row.id) == row, do: :ok, else: store(s, row))

  defp tell(s, row) do
    told = %{
      job: row.id,
      key: row.key,
      starter: row.starter,
      reason: reason(row),
      read: view(row)
    }

    case s.on_end.(told) do
      :ok -> store(s, %{row | woke: "told"})
      {:unknown, _reason} -> store(s, row)
    end
  end

  # What a started job's answer says of its fetch (F-576): the paths it named, fetched, or why
  # none was.
  defp fetched({:ok, %{fetch: fetch}}, paths), do: fetch_outcome(fetch, paths)
  defp fetched({:unknown, {:timeout, %{fetch: fetch}}}, paths), do: fetch_outcome(fetch, paths)
  defp fetched(answer, _paths), do: %{"not_fetched" => word(answer)}

  defp fetch_outcome(:done, paths), do: %{"fetched" => paths}
  defp fetch_outcome(:none, _paths), do: %{"fetched" => []}
  defp fetch_outcome({:conflict, ps}, _paths), do: %{"not_fetched" => "conflict", "paths" => ps}
  defp fetch_outcome(other, _paths), do: %{"not_fetched" => word(other)}

  # The first word of an outcome's reason: `{:unknown, {:sync, …}}` is `sync`.
  defp word({kind, reason}) when kind in [:ok, :refused, :unknown], do: word(reason)
  defp word({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp word(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp word(_reason), do: "unknown"

  defp late_end(%{state: "exited", code: code}), do: {:exit, code}
  defp late_end(%{state: "timedout"}), do: {:unknown, :timeout}
  defp late_end(%{state: "canceled"}), do: {:unknown, :canceled}
  defp late_end(%{state: "lost"}), do: {:unknown, :no_exit}
  defp late_end(%{state: "refused"}), do: {:refused, {:start, :not_held}}
  defp late_end(%{state: "interrupted"}), do: {:refused, :interrupted}
end
