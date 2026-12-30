defmodule CodingAgentFramework.Runs do
  @moduledoc """
  Heavy commands taken transparently (`docs/design.md`, "Intercepted, not added"; F-171): an
  agent runs its own `Bash`, and a call the app lists as heavy runs under a lease from the
  `Scheduler`, with nothing new for the agent to learn. `model/tla/Schedule.tla`'s shape
  `Native` models the lease.

  **The rewrite.** The app's list of heavy commands is data: each a pattern (a `Regex`, or a
  string compiled as one) anchored at the command's start, and the class its lease takes
  (`:heavy`, `:delegate` or `:landing`); the first that matches decides. A pattern begins with
  `^` or `\\A`, and it is compiled anchored, so every branch matches only at the command's
  start and a heredoc's body or a `grep`'s argument that holds the same words never matches
  (F-348, F-349): `^(cd \\S+ && )?mix test` also takes a command run from another directory.
  `pre_tool_use/2` is the
  `PreToolUse` policy: the app's own callback answers first, and when it lets a `Bash` call run
  as it is (`:pass` or `:allow`, or either with a correction) and the command matches, the
  call is corrected with `updatedInput` into

      '<home>/bin/caf-run' <class> <tool_use_id> <agent> -- '<command>'

  Every other field of the input stays, `run_in_background` and `timeout` included, so Claude
  Code's own background command and its notification work as before. A deny, an ask, or a call
  whose agent is not known is the app's answer, unchanged. `updatedInput` goes with an allow, so
  the call runs without Claude Code's permission prompt: the app lists only commands its agents
  may run. A command already under the wrapper is not wrapped again.

  **The wrapper** (`prepare/5` writes it, `<home>/bin/caf-run`) asks for the lease over the
  intake's port (`CodingAgentFramework.Runs.Plug`), the tool call's id as the request id, so a
  retry takes no second slot. While queued it prints one line, `caf-run: queued (position n)`.
  Granted, it `exec`s the command in `sh -c`: the process that asked becomes the command, so
  its output is the command's, its exit code is the command's, and the lease's holder is that
  process, `{"run", "<pid> <start time>"}`. Refused, it prints one line with the whole reason
  (for pressure its level and the reading that set it, F-276) and exits 75, and nothing ran.
  The line names the lease only when the lease was refused (F-336): the `Scheduler`'s refusal,
  `caf-run: not run: the lease was refused (caller_gone); try again after <time>`, or `used`, the
  id's lease already taken, with no time. Any other refusal says only what happened, `caf-run:
  not run (copy_busy)`, as for a forward with no listener, a bad host or a wait past the bound.
  A request pressure bars waits in the queue, its queued line saying so.

  **A landing's class is the app's** (F-315). The class is the wrapper's first argument, so any
  agent could type `caf-run landing …` and be served ahead of delegates and past `high`
  pressure. A landing's wrapper sends its command and its directory, and the plug grants the
  class only when the command matches an entry of class `:landing` in this list (the first
  match deciding, as the rewrite reads it); otherwise it is refused `landing_unlisted`, the
  wrapper exits 75 with that line, and nothing ran.

  **Its wait** (F-292): `caf-run --wait <seconds> <class> …`, or `CAF_RUN_WAIT=<seconds>` in its
  environment (the flag wins), whole seconds from 1 to 99 999 999; anything else exits 64. It
  is the request's caller deadline: the lease is waited for until the class's `max_wait` or
  this wait, whichever ends first, and at this wait it is refused `caller_gone` and exits 75.
  So a class whose `max_wait` is longer than the plug's default wait keeps a wrapper's place
  for as long as the wrapper says, and never past `Runs.Plug`'s `max_wait:` (an hour by
  default), over which it is refused `long_wait` at once. Without one, the plug's `:wait`
  is the wait. One ask's bound is its wait and 5 s.

  **Its run timeout** (F-734): `caf-run --timeout <seconds> <class> …`, or `CAF_RUN_TIMEOUT`
  in its environment (the flag wins), whole seconds from 1 to 99 999 999, else it exits 64. It
  is the job's own deadline for a run on another host or
  the pool: the host ends the job at it, as at the default (`remote_timeout/0`, an hour, or the
  plug's `pool_timeout:` for a pool run), and the wrapper exits 124 with
  `caf-run: the job on mac passed its timeout of 14400 s, and the host ended it`. The plug
  refuses one over its `max_timeout:` (`max_timeout/0`, a day, by default) `bad_timeout`, and
  nothing runs. A pool run's timeout must fit the pool's `lost` with the job's start bound, else
  its job is refused `too_long_for_pool` before any row (`Jobs.run/6`). A run on this host has
  no timeout of its own: one that names one runs without it, and the wrapper says so first.

  **Its place** (F-451): `caf-run --place <key> <class> …`, or `CAF_RUN_PLACE=<key>` (the flag
  wins), names the run's place key, one per run such as `fix-1.run-42`; out of shape it is
  refused `bad_place`. A run of any class sends it, on this host's slot or the pool (F-653: its
  job's lease request carries it); a run on a named host sends none (the plug refuses one that
  does, `bad_place`). When its wait ends it prints, after the `caller_gone` line,
  `caf-run: its place is kept until <time> for an ask with --place <key>`: an ask under the
  same key before then goes before the runs that first asked after this one. A wait that ends
  at its class's bound, `deadline`, keeps one too (F-452). A wait that ends with no place kept
  says so, and why, in its refusal line (F-653): `caf-run: not run: the lease was refused
  (caller_gone); its place was not kept (no --place); try again after <time>`, the reason `no
  --place`, `a run on a named host keeps none` or `none kept for --place <key>`.

  With no answer (the framework down), or an `unknown` one (no `Scheduler`, as while the app
  restarts, or one that did not answer the plug in time), it asks again under the same id, once
  a second, until its no-answer bound has passed by the clock since the first such ask: its
  wait when it has one, else 30 s (`prepare/5`'s `:unanswered`). Then it exits 75 and says why
  in one line, and nothing ran (F-302, the operator's rule): a heavy command waits for its lease,
  and never runs without one because the framework was slow. Before F-302 it ran the command
  unleased, so every waiting wrapper on the host started at once when the `Scheduler` was slow
  or restarting, and the load that made it slow rose further. `CAF_RUN_UNLEASED=1` in the
  wrapper's environment keeps the old way for a caller that asks for it: the command then runs
  without a lease at that bound, and the wrapper says so.

  **Through a stop** (F-412, `Runs.Plug`'s `retry` line). A stop's drain, or a `Scheduler`
  lost, answers `retry <why> <first> <left> <deadline>`, which is not an end: the wrapper
  prints `caf-run: not granted yet (stopping); asking again for up to <left> s` once and asks
  again under the same id, sending `first`, after a pause of 1 s, then 2, 4 and 8 s, while
  `left` seconds last by its timer. A `retry` line of a run queued in a kept place goes on
  `place <at> <kept>` (F-452), and the wrapper sends `at` and `kept` with each ask again, so the
  new `Scheduler` keeps the place. Its answers then are as above; past `left` it prints
  `caf-run: not run: the lease was refused (caller_gone); try again after <deadline>`, its
  deadline's line, and exits 75 with nothing run, never unleased. That line says its place was
  not kept, as above (F-653).

  **Each ask is bounded too** (F-218). A connection the intake accepts and then stalls without
  closing would hold the wrapper, and so the agent's command. The ask's `--max-time` is the
  plug's `:wait` plus 5 s (`prepare/5`'s `:wait`, `wait/0` by default, as the plug's): a queued
  ask is answered `unknown no_answer` at `:wait`, so only a stalled one passes it. An ask cut
  at its bound is no answer, the path above: it counts as the first with none, and the wrapper
  asks while the no-answer bound lasts. So however the intake fails, the wrapper ends
  within the first ask's bound, the no-answer bound, the bound of the last ask begun
  within it and a second's pause: 1 241 s with the defaults.

  **On another host** (F-296, `model/tla/RemoteRun.tla`). An entry of the list may name a
  host, `%{match: ~r/^mix test\\b/, class: :heavy, host: "mac"}`; a match is rewritten
  with `--host 'mac'` before its class, and the wrapper sends its command and its directory
  too. The plug runs it there as a job (`Runs.Remote`), under that host's slot, in the agent's
  copy on that host, synced from its worktree first. While it runs, the wrapper prints
  `caf-run: started on mac (job run-<id>)` on its errors and the job's log on its output, line
  by line, and exits with the job's code once the last line came: 124 when the host ended the
  job at its timeout (`remote_timeout/0`, an hour), 69 when its end is unknown (the host away
  for the plug's bound, the stream cut), 75 when it was refused and nothing ran, and 137 when
  the follow stopped a job it could not read past its deadline (F-715). Its id must be its
  own (F-745): a first ask under an id whose run already has a job is refused `run_exists`
  (75), and nothing ran, never answered that run's end. So is an ask again whose run's jobs
  another wrapper asked for (F-759): each job keeps its wrapper's pid and start time. An end
  read late, after an ask with no answer, came with none of the job's log: it exits 69 and
  says `caf-run: the run ended <code>; its log was not read` (F-759, `WholeStream`). At a stop of
  the framework (F-354, `Runs.Drain`) it prints `caf-run: run on mac not followed to its end
  (stopping); job run-<id> may still be running` and exits 69: the job runs on there, and the
  next start reads its end. A run whose job was still waiting for its lease, so nothing was
  sent, is told `retry stopping …` instead (F-359, F-414) and asks again through the stop, as
  above; its job is then `run-<id>-<n>`, the run's next. With a `Runs.Follow` (F-456) a job
  that may still run is followed instead: the wrapper, told `follow` (at a stop, or at a cut
  once told `followed`), prints `caf-run: following run-<id> on mac to its end` and asks
  `follow=run-<id>` again until its run's row ends, then ends as that row's line says; only
  past its own wait does it print the not-followed line and exit 69. A cut stream does not
  cancel a followed job, so an INT (a person's Ctrl-C) or a TERM asks it (F-562): the wrapper
  asks `cancel=run-<id>`, prints `caf-run: interrupted; cancel asked run-<id>` (the plug's
  answer) and exits 130 or 143. Before that ask it marks the cancel, an empty file in
  `cancels/1` (F-879, `model/tla/KeptCancel.tla`), so the cancel holds when the wrapper is then
  killed, or the framework is busy or down; a mark it cannot make is said, `interrupted; not
  marked; <answer>`. **A caller that stops the wrapper must signal its process group**: the shell
  runs its trap only once the ask it waits on ends, which a TERM to the wrapper's pid alone
  does not end. A wrapper killed with no INT or TERM first asked nothing, and its job runs on;
  its owner ends it (`CodingAgentFramework.Own`). A wrapper that
  got its `started` line never runs the command itself. One ask's bound is its wait, the
  job's timeout and 300 s.

  **Its forwards** (F-334). An entry with a host may name the forwards its job's ssh carries,
  `forwards: [%{unix: path, env: [...]}]`, the shape `Jobs.run/6`'s `forwards:` takes
  (`CodingAgentFramework.Jobs.Forwards`): sockets of the workstation, such as a database's,
  that the command on the host reaches through its variables. Only the app's list names them;
  nothing a wrapper sends adds or changes one. A forward that does not come up ends the run
  `refused forward_<reason> -`, and nothing ran. A run on the workstation ignores them: the
  socket is already there.

  **Results back** (F-304). `caf-run --fetch <path>`, repeated, names paths relative to the
  worktree that come back from the copy once the job's end is read (`Jobs.run/6`'s `fetch:`);
  an absolute path, one with `.` or `..`, or one that a linked folder leads out of the worktree
  is refused `bad_fetch` before anything runs. Only files and links come back: a path that is a
  folder ends `not_fetched unknown`. The wrapper then prints `caf-run: fetch done`, `none`, or
  `not_fetched <why>`. A run on the workstation ignores them.

  **Data** (F-888). `caf-run --data <text>` keeps one line of the caller's own, 2 000 bytes of UTF-8 at
  most, on the run's row. The framework does not read it. When a move cuts the script that waited for
  the run, the app's `Backgrounds.Cuts` gets it, and so writes that run's results in the script's
  place. One out of shape is refused `bad_data`. A run on the workstation ignores it.

  **Siblings beside** (F-611, F-615, `model/tla/Beside.tla`). `caf-run --beside <checkout>`,
  repeated, names absolute paths of checkouts on this machine that the command's build reads
  beside its own top level. The run's copy on the host is a group: the command runs in its own
  tree, named as the project's checkout folder, and before the job each sibling is synced into
  the tree named by its last folder beside it (`Jobs.run/6`'s `beside:`). One out of shape,
  named as the project's checkout folder, or named twice ends the run
  `refused bad_beside:<why> -`; a sibling whose sync is refused ends it
  `refused beside:<name>:<why> -`. Either way nothing ran, and the wrapper prints
  `caf-run: not run (<reason>)` and exits 75. A run on the workstation ignores them, since the
  checkouts are already there.

  **Hosts in order** (F-304, `model/tla/RemotePlace.tla`). An entry may name several hosts,
  `host: ["mac", "ws"]`, the workstation by its config name; the rewrite names the first. The
  plug takes the first of them that `Hosts` does not hold away or lacking, from what it keeps,
  and when that host's placement is refused `host_away` before anything was sent, the next
  one, once. Either way the wrapper prints `caf-run: mac away; running on ws` on its errors;
  on the workstation it then runs the command itself under that host's slot, as any local
  heavy command. A job that was sent is never moved.

  **To the pool** (F-388, `model/tla/RemotePlace.tla`'s `PoolSpec`). An entry with `pool: true`
  and no host, `%{match: ~r/^mix test\\b/, class: :heavy, pool: true, needs: %{cores: 4}}`, is
  rewritten with `--pool`, and the wrapper sends its command and its directory as for a host.
  The run goes where the `Scheduler`'s pool grant says (`Runs.Remote`), and the wrapper prints
  `caf-run: started on <host> (job run-<id>-<n>)`, the run's `n`th grant. A grant whose
  placement was refused, whose start had no reply and never ran (F-1015), or whose host went quiet
  until its lease was lost, is asked again,
  `caf-run: run-<id>-1 lost on a; asking the pool again`. When that host answers again before the
  new job was sent, the run goes back to the lost job, `caf-run: following run-<id>-1 on a again`,
  and ends with that job's log, files and exit (F-913). Its exits are a host run's, and two
  more: 75 with `not run (pool_deadline)` when the wait passed with nothing run, and 69 with
  `no end (lost)` when it passed after a job of the run may still run.

  **A light run** (F-894, `RemotePlace.tla`'s `Here`, `RemoteRun.tla`'s `LightSaysChange`). An
  entry of class `:light` is a small command that changes no tracked file. The rewrite passes over
  it, so only a caller that names it asks for it:

      caf-run --as model-check --pool light <id> <agent> -- 'bin/check-model Pool'

  The plug finds the entry by that name, and its `match:` must take the whole command; else the
  run ends `refused unlisted` (75) and nothing ran. Without `--pool` the command runs here, with no
  lease. With it the run goes to the pool as any pool run, asking the queue as class `:heavy`, but
  it never waits for a host. When none takes it now the wrapper says why and runs it here, with no
  lease:

      caf-run: no host takes it now: host_b quiet until 07:30Z; ws full; running here

  It never runs here once a job of it may run on a host: that end is unknown (69). On another host
  the entry's `timeout:` bounds it, or a shorter `--timeout`; a longer one is `bad_timeout`. Here
  nothing bounds it. A light run whose command ended, but changed files of its copy, or whose copy
  could not be compared, exits 73 and says the command's own code: an exit 0 never hides a change
  that did not come back. A light run takes no `--host` and no `--place`.

  Only the caller knows a landing's worktree: it sends no light run from one, since a light run
  holds the copy a landing there needs.

  **The end.** The lease's owner is the process itself (`state/2`, for the `Scheduler`'s
  `holders:`): live while that pid runs with that start time, ended once it does not, read by
  `ps` (`Holder.Process.liveness/3`) on the `Scheduler`'s interval and after its restart. So
  the lease is released once on every end: an exit, a crash, a kill while queued or running.
  The command runs in the wrapper's process, so a command that left a process behind it after
  its own end leaves that process unleased.

      {:ok, runs} = Runs.new("/srv/caf", programs, [%{match: ~r/^mix test\\b/, class: :heavy}])
      :ok = Runs.prepare(runs, programs, 4790, secret)
      Intake.start_link(..., pre_tool_use: Runs.pre_tool_use(runs, &MyApp.pre_tool_use/1))
      Scheduler.start_link(..., holders: %{"run" => &Runs.states(runs, &1)})
  """

  alias CodingAgentFramework.{Holder, PhysicalPath, Programs}
  alias CodingAgentFramework.Jobs.{Database, Forwards}
  alias CodingAgentFramework.Pool.Place

  @enforce_keys [:home, :heavy, :host, :env, :ps]
  # `proc` (F-442): the directory that stands for `/proc`, read by `state/2` before `ps` on a
  # host of this machine; nil reads `ps` alone.
  defstruct [:home, :heavy, :host, :env, :ps, proc: "/proc"]

  @type t :: %__MODULE__{}
  @type class :: :heavy | :delegate | :landing | :light
  @typedoc "Why `heavy/1` refuses an entry (F-349)."
  @type refusal ::
          :entry
          | :regex
          | :unanchored
          | :host
          | :forwards
          | :needs
          | :share
          | :name
          | :pool
          | :pool_and_host
          | :db
          | :timeout
          | :whole
  @typedoc """
  An entry as `heavy/1` reads it: its pattern compiled anchored, its class, its hosts in order
  (nil for none), its forwards, its needs (`CodingAgentFramework.Pool.Place.needs/1`'s, every
  default filled in), the key its runs' history goes by (F-369), and whether it is a pool entry
  with its job's database or nil (F-388), and a light entry's timeout in ms, else nil (F-894).
  """
  @type entry :: %{
          match: Regex.t(),
          class: class,
          hosts: [String.t()] | nil,
          forwards: [map],
          needs: Place.needs(),
          key: String.t(),
          pool: boolean,
          db: map | nil,
          timeout: pos_integer | nil
        }

  @classes [:heavy, :delegate, :landing, :light]
  @id ~r/\A[A-Za-z0-9_-]{1,128}\z/
  # The most bytes of a run's `--data`.
  @data_max 2_000
  @agent ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/
  # A place key (F-451): the run's own name for its place, at most 64 bytes.
  @place ~r/\A[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}\z/
  # How long the owner's `ps` may take.
  @ps_timeout 5_000
  # The plug's `:wait` by default, and how long past it one ask may run (F-218): the slack is for
  # the plug's own end of a queued wait to reach the wrapper.
  @wait 600_000
  @ask_slack 5_000
  @max_wait 3_600_000
  @remote_timeout 3_600_000
  # The longest run timeout `Runs.Plug` takes from a wrapper by default (F-734): a day.
  @max_timeout 86_400_000
  # A run's sync bounds (F-711, `Copies.Held.ready/4`). A first sync must end within the ask's
  # slack beside the lock wait (30 s) and 30 s for the start and the log's last lines.
  @sync_timeout 60_000
  @first_sync_timeout 240_000
  @start_timeout 5_000

  # The longest copy name `folder/2` answers: a host folder name is at most 255 bytes, and the
  # copy's lock adds `.lock` to it.
  @name_bytes 250
  # How long past its wait and its job's timeout one ask for a run on another host may run: the
  # copy's sync and lock wait, the start, the host's own end and the log's last lines.
  @remote_slack 300_000

  # $0 caf-run; the paths, the curl config, the URL, the no-answer bound and one ask's bound in
  # seconds are set above it by `prepare/5`. The body goes as form fields curl encodes. A queued
  # line is printed as it comes; the last line is the answer. `exec` keeps the pid, so the
  # process that asked is the command.
  #
  # The no-answer bound is by the clock, not a count of asks (F-217): the first ask with no
  # answer starts one sleep of the whole bound beside the asks, and the wrapper asks again only
  # while it lives. A count of one-second sleeps overshoots, since each wakes late under load.
  # The timer is this shell's own child, so its pid is no other program's until this shell
  # reaps it; it is ended only while `kill -0` finds it, before the command runs or at a run's
  # end on another host. It holds no copy of the output (`3>&-`, F-414): a run on another host
  # asked again after a `retry` ends while it still sleeps, and its caller waits for that pipe.
  #
  # One ask's bound is curl's `--max-time` (F-218). A cut ask prints no answer, so it takes the
  # path of an ask nobody answered.
  #
  # F-874: between two asks, for a `retry`, an `unknown` and no answer alike, the wrapper says
  # why it waits and how long it did, at most once each `every` seconds, and once more at its
  # wait's end. The time is `ps`' for this process, less what it had at the start (`exec` keeps
  # the pid), so it is by the clock. With none from `ps`, only the end's line is printed.
  @wrapper ~S"""
  exec 3>&1
  w=${CAF_RUN_WAIT-} place=${CAF_RUN_PLACE-} host= pool= as= fetch= beside= data= unleased=${CAF_RUN_UNLEASED-}
  t=${CAF_RUN_TIMEOUT-}
  while [ "$#" -ge 2 ]; do
    case $1 in
      --wait) w=$2; shift 2 ;;
      --timeout) t=$2; shift 2 ;;
      --place) place=$2; shift 2 ;;
      --host) host=$2; shift 2 ;;
      --pool) pool=1; shift ;;
      --as) as=$2; shift 2 ;;
      --fetch) fetch="$fetch$2
  "; shift 2 ;;
      --data) data=$2; shift 2 ;;
      --beside) beside="$beside$2
  "; shift 2 ;;
      *) break ;;
    esac
  done
  [ "$#" -eq 5 ] && [ "$4" = -- ] || {
    echo 'caf-run: usage: caf-run [--wait <seconds>] [--timeout <seconds>] [--place <key>] [--as <name>] [--host <host> | --pool] [--fetch <path>]... [--beside <checkout>]... [--data <text>] <class> <id> <agent> -- <command>' >&2
    exit 64; }
  case $w in
    '') ;;
    0*|*[!0-9]*|?????????*)
      echo 'caf-run: a wait (--wait or CAF_RUN_WAIT) is whole seconds, 1 to 99999999' >&2
      exit 64 ;;
    *) asked=$((w + 5)); [ "$w" -le "${unanswered%.*}" ] || unanswered=$w ;;
  esac
  # F-734: the job's own run timeout bounds one ask for a run on another host, in place of the
  # plug's default.
  case $t in
    '') ;;
    0*|*[!0-9]*|?????????*)
      echo 'caf-run: a timeout (--timeout or CAF_RUN_TIMEOUT) is whole seconds, 1 to 99999999' >&2
      exit 64 ;;
    *) remote=$((t + slack)) ;;
  esac
  class=$1 id=$2 agent=$3 cmd=$5
  # F-388: a pool run is named by where its grant sends it, which only the stream says.
  on=$host; [ -z "$pool" ] || on=pool
  # F-451, F-653: a run on this host's slot or the pool keeps a place; one on a named host
  # sends none. `given` is the key as the caller gave it, for the line that says none was kept.
  given=$place
  [ -z "$host" ] || place=
  # F-653: a wait that ended with no place kept says why, so its caller knows it starts over.
  unkept() {
    if [ -z "$given" ]; then printf 'no --place'
    elif [ -n "$host" ]; then printf 'a run on a named host keeps none'
    else printf 'none kept for --place %s' "$given"; fi
  }
  # F-891: a node's run goes where the pool's grant sends it.
  [ -z "$tell$host" ] || on=${host:-pool}
  if [ -n "$host" ] || [ -n "$pool" ]; then
    asked=$((${w:-$waits} + 5 + remote))
    set -- --data-urlencode "host=$host" --data-urlencode "pool=$pool" --data-urlencode "cmd=$cmd" \
      --data-urlencode "cwd=$PWD" --data-urlencode "fetch=$fetch" --data-urlencode "beside=$beside" \
      --data-urlencode "data=$data"
  elif [ "$class" = landing ] || [ "$class" = light ] || [ -n "$tell" ]; then
    # F-315: the app's list grants a landing by its command, and a run with no agent takes its
    # project from its folder. F-894: it grants a light run by its name and its command.
    # F-891: a node's instance reads from the command what the run needs.
    set -- --data-urlencode "cmd=$cmd" --data-urlencode "cwd=$PWD"
    [ -z "$tell" ] || set -- "$@" --data-urlencode "fetch=$fetch" --data-urlencode "beside=$beside" \
      --data-urlencode "data=$data"
  else
    set --
  fi
  # F-304: whether the paths `--fetch` named came back, once the end is read.
  # F-891: `none` with paths named is an instance too old to know a node's paths.
  fetched() {
    [ -n "$fetch" ] || return 0
    case $1 in none|'none '*) set -- 'not_fetched unknown' ;; esac
    printf 'caf-run: fetch %s\n' "$1" >&2
  }
  # F-562: a cut stream keeps a followed run's job, so a person's Ctrl-C (INT) or an end asked
  # (TERM) of a run on another host asks its cancel by run id. The shell runs the trap once
  # the ask it waits on ends, which the same signal ends.
  #
  # F-879, `KeptCancel.tla`'s `Trap`: its first step makes the mark, an empty file whose name says
  # which wrapper asks, so a KILL or a framework that is down loses no cancel. `true` is a builtin,
  # and a redirection it cannot open does not end the shell as `:`'s would. From the mark on, INT
  # and TERM are ignored, by the ask's `curl` too, which only makes the framework quicker.
  cancel() {
    { true >"$mark"; } 2>/dev/null && kept= || kept='not marked; '
    trap '' INT TERM
    ! timer || kill "$d" 2>/dev/null
    c=$("$curl" -s --max-time 10 -K "$cfg" --data-urlencode "cancel=run-$id" \
      --data-urlencode "agent=$agent" --data-urlencode "pid=$$" --data-urlencode "start=$start" \
      "$url" 2>/dev/null) || c=
    printf 'caf-run: interrupted; %s%s\n' "$kept" "${c:-unknown no_answer}" >&2
    exit "$1"
  }
  start=$(LC_ALL=C TZ=UTC "$ps" -o lstart= -p $$) || start=
  # An id the framework refuses names no file: it could hold a `/`.
  case $id in ''|*[!A-Za-z0-9_-]*) mark= ;; *) mark=$cancels/$id.$$.$start ;; esac
  [ -z "$host$pool" ] || { trap 'cancel 130' INT; trap 'cancel 143' TERM; }
  # The seconds this process has run, from `[[days-]hours:]minutes:seconds`.
  ran() {
    e=$(LC_ALL=C "$ps" -o etime= -p $$) || return 1
    e=${e##* } days=0 secs=0
    case $e in *-*) days=${e%%-*} e=${e#*-} ;; esac
    case $days$e in *[!0-9:]*) return 1 ;; esac
    case $e in ??:??|??:??:??) e=$e: ;; *) return 1 ;; esac
    while [ -n "$e" ]; do
      secs=$((secs * 60 + 1${e%%:*} - 100)) e=${e#*:}
    done
    echo $((secs + days * 86400))
  }
  waited() { [ -n "$began" ] && e=$(ran) && echo $((e - began)); }
  began=$(ran) || began=
  spoke=0 prior=
  # The last line of a wait that ended: how long it was, and its last reason.
  over() { printf 'caf-run: waited %s s; the last reason: %s\n' "$(waited || echo '?')" "$1" >&2; }
  again=0 d= first= until= p=1 ordered= count= following= got=0 job=
  timer() { [ -n "$d" ] && kill -0 "$d" 2>/dev/null; }
  # F-1004, `RunWeight.tla`: a run with a lease moves to a scope of its own that has its class's
  # weight, bound to the agent's. The unit is named by the lease, so the pass finds who holds it.
  # No failure here ends the run: it goes on where it is, and one line says so.
  weigh() {
    case $class in heavy) v=$weight_heavy ;; landing) v=$weight_landing ;; *) v= ;; esac
    [ -n "$v" ] || return 0
    case $1 in ''|*[!0-9]*) return 0 ;; esac
    in_group() { g=; while IFS= read -r l; do case $l in 0::*) g=${l#0::} ;; esac; done 2>/dev/null </proc/$$/cgroup; }
    in_group
    b=${g##*/}
    case $b in "$scopes"*.scope) ;; *) return 0 ;; esac
    case $b in
      # A run that a run starts: its scope is bound to the agent's too.
      *.run-*) b=${b%%.run-*}.scope ;;
      # A scope goes with its last process, and what is bound to it goes too.
      *) o=
         while read -r q; do [ "$q" = $$ ] || o=1; done 2>/dev/null <"/sys/fs/cgroup$g/cgroup.procs"
         [ -n "$o" ] || {
           echo 'caf-run: this run has no processor weight: no other process is seen in its scope' >&2
           return 0; } ;;
    esac
    u=${b%.scope}.run-$1.scope x=${XDG_RUNTIME_DIR-}
    [ -n "$x" ] || { x=${g#*/user@}; x=/run/user/${x%%.service*}; }
    XDG_RUNTIME_DIR=$x "$busctl" --user --timeout=2 --quiet call org.freedesktop.systemd1 \
      /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager StartTransientUnit 'ssa(sv)a(sa(sv))' \
      "$u" fail 6 PIDs au 1 $$ CPUWeight t "$v" BindsTo as 1 "$b" After as 1 "$b" \
      CollectMode s inactive-or-failed TimeoutStopUSec t 10000000 0 </dev/null >/dev/null 2>&1 3>&- & c=$!
    # The call is answered before the move is done, so the group is what is waited for, 3 s. A call past
    # that may still move it, so only a refused one leaves the run with no shim.
    i=0 moved=1 why='the user systemd did not answer in 3 s'
    while [ "$i" -lt 60 ]; do
      in_group
      [ "${g##*/}" != "$u" ] || return 0
      if [ -n "$c" ] && ! kill -0 "$c" 2>/dev/null; then
        wait "$c" || { moved= why='the user systemd made no scope for it'; break; }
        c=
      fi
      "$sleep" 0.05 </dev/null 3>&-
      i=$((i + 1))
    done
    [ -z "$c" ] || kill "$c" 2>/dev/null
    printf 'caf-run: this run has no processor weight: %s\n' "$why" >&2
  }
  # F-1004: a stop of the run's scope signals every process in it, and its reader may be outside. A VM
  # answers 0 to TERM, which would read as done. So the wrapper stays, and says 143 once it had the
  # TERM. It hands the TERM on, since `Own` signals one pid. A shell runs a trap at once only in
  # `wait`, so the command is in the background, where a shell takes its input and its INT away:
  # both are given back.
  shim() {
    stopped= int= k=
    trap 'stopped=1; [ -z "$k" ] || kill -TERM "$k" 2>/dev/null' TERM
    trap 'int=1' INT
    exec 4<&0
    set -- "$1" "$sh" -c "$cmd"
    if [ "$1" -gt 0 ]; then n=$1; shift; set -- "$nice" -n "$n" "$@"; else shift; fi
    "$env_program" --default-signal=INT,QUIT "$@" <&4 3>&- 4<&- & k=$!
    exec 4<&-
    # A TERM before the pid was known.
    [ -z "$stopped" ] || kill -TERM "$k" 2>/dev/null
    while :; do wait "$k"; code=$?; kill -0 "$k" 2>/dev/null || break; done
    # A signal cuts a `wait` short, with its own code. The command's is still kept.
    wait "$k" 2>/dev/null; c=$?; [ "$c" = 127 ] || code=$c
    k=
    in_group
    # systemd signals one process after another, and answers nothing in between. So once it has
    # answered, a TERM it sent the command has come here too. A busy host gets 15 s to answer.
    if [ "$code" = 0 ] && [ -z "$stopped" ] && [ "${g##*/}" = "$u" ]; then
      XDG_RUNTIME_DIR=$x "$busctl" --user --timeout=15 --quiet call org.freedesktop.systemd1 \
        /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager GetUnitByPID u $$ \
        </dev/null >/dev/null 2>&1 || {
        [ -n "$stopped" ] ||
          echo 'caf-run: exit 143, but the command itself ended with 0: the user systemd did not answer whether this run was stopped' >&2
        stopped=1; }
    fi
    [ -z "$stopped" ] || exit 143
    [ "$code$int" != 1301 ] || { trap - INT; kill -INT $$; }
    exit "$code"
  }
  # F-312: the command starts at its class's niceness. `nice -n` adds to the wrapper's own (the
  # agent's), so it is given the difference; a wrapper already at or past it keeps its own.
  run() {
    ! timer || { kill "$d"; wait "$d"; } 2>/dev/null
    moved=
    weigh "${1-}"
    # F-734: only a job on another host has a run timeout; here the command runs without one.
    [ -z "$t" ] ||
      echo 'caf-run: --timeout bounds a run on another host; this one runs here without it' >&2
    case $class in
      heavy) n=$nice_heavy ;; delegate) n=$nice_delegate ;; landing) n=$nice_landing ;; *) n= ;;
    esac
    if [ -n "$n" ]; then
      o=$("$ps" -o nice= -p $$) || { echo 'caf-run: not run: its niceness is unknown' >&2; exit 75; }
      n=$((n - o))
    fi
    [ -z "$moved" ] || shim "${n:-0}"
    [ "${n:-0}" -le 0 ] || exec "$nice" -n "$n" "$sh" -c "$cmd" 3>&-
    exec "$sh" -c "$cmd" 3>&-
  }
  # F-302: past the no-answer bound, nothing runs unless the caller asked for it.
  closed() {
    # F-456: a run followed past its own wait: its job may still run, and its row ends later.
    if [ -n "$following" ]; then
      printf 'caf-run: run on %s not followed to its end (%s); job run-%s may still be running\n' \
        "$on" "$1" "$id" >&2
      fetched not_fetched
      exit 69
    fi
    # F-412: told to ask again, its own wait passed first: the line its deadline gives.
    if [ -n "$until" ]; then
      printf 'caf-run: not run: the lease was refused (caller_gone); its place was not kept (%s); try again after %s\n' \
        "$(unkept)" "$until" >&2
      over "$1"
      exit 75
    fi
    if [ "$unleased" = 1 ]; then
      printf 'caf-run: no lease (%s); the command runs without one\n' "$1" >&2
      run
    fi
    ! timer || kill "$d" 2>/dev/null
    printf 'caf-run: not run: no lease (%s); try again\n' "$1" >&2
    over "$1"
    exit 75
  }
  why='the framework did not answer'
  while :; do
    last=$("$curl" -sN --max-time "$asked" -K "$cfg" --data-urlencode "class=$class" \
        --data-urlencode "id=$id" --data-urlencode "agent=$agent" --data-urlencode "pid=$$" \
        --data-urlencode "start=$start" --data-urlencode "again=$again" --data-urlencode "wait=$w" \
        --data-urlencode "timeout=$t" --data-urlencode "as=$as" \
        --data-urlencode "first=$first" --data-urlencode "place=$place" \
        --data-urlencode "at=$ordered" --data-urlencode "kept=$count" "$@" "$url" 2>/dev/null |
      # F-891: `n` counts what was printed of job `j`. A node sends the rest when it is asked again.
      { s=${tell:+$following} f=${tell:+$following} n=$got j=$job
        while IFS= read -r line; do
          case $line in
            queued*) printf 'caf-run: %s\n' "$line" >&2 ;;
            'note '*) printf 'caf-run: %s\n' "${line#note }" >&2 ;;
            'o '*) printf '%s\n' "${line#o }" >&3; n=$((n + 1)) ;;
            'p '*) printf '%s' "${line#p }" >&3; n=$((n + 1)) ;;
            started*) s=1 n=0 j=${line##*job } j=${j%)}; printf 'caf-run: %s\n' "$line" >&2 ;;
            followed) f=1 ;;
            granted*|here*|refused*|unknown*|ended*|retry*|follow) printf '%s\n' "$line"; exit 0 ;;
          esac
        done
        [ -z "$s" ] || { [ -z "$f" ] && echo cut || echo "follow $n $j"; }; })
    case $last in
      granted*) run "${last#granted }" ;;
      # F-894: a light run no host takes now, or one asked to run here.
      here*)
        [ "$last" = here ] || printf 'caf-run: %s; running here\n' "${last#here }" >&2
        run ;;
      ended*)
        ! timer || kill "$d" 2>/dev/null
        # F-894: files the run changed in its copy, which the next sync there writes over. The
        # exit code stays the command's, but a light run's, whose caller reads no such line.
        hid=
        # Only an end with a `fetch` word has the field, after it; an unknown end's reason may
        # hold any word.
        case $last in
          'ended exit '*|'ended timeout '*|'ended unread '*)
            case $last in
              *' fetch '*' changed '*)
                ch=${last#* changed } last=${last%% changed *}
                [ "$class" != light ] || hid=1
                if [ "$ch" = unknown ]; then
                  printf 'caf-run: whether the run changed files on %s is not known\n' "$on" >&2
                else
                  printf 'caf-run: the run changed %s file(s) on %s, not brought back: %s\n' \
                    "${ch%% *}" "$on" "${ch#* }" >&2
                fi ;;
            esac ;;
        esac
        set -- $last
        case $2 in
          exit)
            fetched "${last#* fetch }"
            [ -z "$hid" ] || {
              printf 'caf-run: the command ended %s; a light run may change no file, so this is 73\n' "$3" >&2
              exit 73; }
            exit "$3" ;;
          # F-734: `ended timeout <seconds> fetch …` names the job's run timeout.
          timeout)
            case ${3-} in ''|*[!0-9]*) of= ;; *) of=" of $3 s" ;; esac
            printf 'caf-run: the job on %s passed its timeout%s, and the host ended it\n' \
              "$on" "$of" >&2
            fetched "${last#* fetch }"
            exit 124 ;;
          # F-759: an end read late, none of its log here: its code is said, never the exit.
          unread)
            printf 'caf-run: the run ended %s; its log was not read\n' "$3" >&2
            fetched "${last#* fetch }"
            exit 69 ;;
          # F-715: the follow stopped a job it could not read past its deadline.
          killed)
            printf 'caf-run: the run on %s gave no answer past its deadline; its job was stopped there\n' \
              "$on" >&2
            fetched not_fetched
            exit 137 ;;
          # F-354: the framework stopped while the job ran; the next start reads its end.
          unknown) [ "$3" != stopping ] || {
            printf 'caf-run: run on %s not followed to its end (stopping); job run-%s may still be running\n' \
              "$on" "$id" >&2
            fetched not_fetched
            exit 69; } ;;
        esac
        printf 'caf-run: the run on %s has no end (%s); its job may still run there\n' \
          "$on" "${last#ended unknown }" >&2
        fetched not_fetched
        exit 69 ;;
      cut)
        ! timer || kill "$d" 2>/dev/null
        printf 'caf-run: the run on %s was cut off; its job may still run there\n' "$on" >&2
        fetched not_fetched
        exit 69 ;;
      refused*)
        ! timer || kill "$d" 2>/dev/null
        # F-1010: a hold's reason is a person's text, so no `*` in it is a file's name.
        set -f
        set -- $last
        set +f
        why=$2 at=$3
        shift 3
        # F-451: `place <key> until <time>`: the run's place is kept for an ask under its key.
        kept=
        [ "${1-}" != place ] || { kept="$2 $4"; shift 4; }
        [ "$#" -eq 0 ] || why="$why $*"
        # Only the `Scheduler`'s refusal gives a time, and `used` is the id's lease taken: those
        # name the lease. A forward, a busy copy or a bad host is not one (F-336).
        if [ "$at" != - ]; then
          # F-653: a wait's end that kept no place says so, before the time to ask again.
          note=
          case $why in caller_gone|deadline) [ -n "$kept" ] || note="; its place was not kept ($(unkept))" ;; esac
          printf 'caf-run: not run: the lease was refused (%s)%s; try again after %s\n' "$why" "$note" "$at" >&2
          [ -z "$kept" ] || printf 'caf-run: its place is kept until %s for an ask with --place %s\n' \
            "${kept#* }" "${kept%% *}" >&2
          case $why in caller_gone|deadline) over "$why${prior:+; it asked again for $prior}" ;; esac
        elif [ "$why" = used ]; then
          printf 'caf-run: not run: the lease was refused (%s)\n' "$why" >&2
        else
          printf 'caf-run: not run (%s)\n' "$why" >&2
        fi
        exit 75 ;;
      # F-412: `retry <why> <first ask ms> <seconds left> <deadline>`, from a stop's drain or a
      # Scheduler lost. Not an end: it asks again under the same id with its first ask's time,
      # while what is left of its own wait lasts, the timer now that bound.
      retry*)
        r=${last#retry } why=${r%% *} prior=${r%% *}
        r=${r#* } first=${r%% *}
        r=${r#* } left=${r%% *}
        r=${r#* } at=${r%% *}
        # F-452: `place <at> <kept>`: the kept place it was queued in, sent on each ask again.
        case $r in "$at place "*) r=${r#* place } ordered=${r%% *} count=${r#* } ;; esac
        [ -n "$until" ] ||
          printf 'caf-run: not granted yet (%s); asking again for up to %s s\n' "$why" "$left" >&2
        until=$at
        ! timer || kill "$d" 2>/dev/null
        "$sleep" "$left" </dev/null >/dev/null 2>&1 3>&- & d=$!
        [ -n "$host$pool" ] || asked=$((left + 5)) ;;
      # F-456: `follow`, its stream ended before its run (a stop, or a cut once told `followed`):
      # it reads its run's row by run id until the row ends, within its own wait from here.
      follow*)
        case $last in 'follow '*) got=${last#follow } job=${got#* } got=${got%% *} ;; esac
        if [ -z "$following" ]; then
          printf 'caf-run: following run-%s on %s to its end\n' "$id" "$on" >&2
          following=1
          ! timer || kill "$d" 2>/dev/null
          [ -z "$tell" ] || asked=$((${w:-$waits} + 5 + remote))
          "$sleep" "$asked" </dev/null >/dev/null 2>&1 3>&- & d=$!
          set -- --data-urlencode "follow=run-$id"
        fi
        [ -z "$tell" ] || set -- --data-urlencode "follow=run-$id" \
          --data-urlencode "got=$got" --data-urlencode "job=$job"
        why='no end within its wait' p=1 ;;
      unknown*) why=${last#unknown } ;;
      *) why='the framework did not answer' ;;
    esac
    [ -n "$d" ] || { "$sleep" "$unanswered" </dev/null >/dev/null 2>&1 3>&- & d=$!; }
    timer || closed "$why"
    if [ -z "$following" ] && s=$(waited) && [ $((s - spoke)) -ge "$every" ]; then
      printf 'caf-run: still waiting after %s s (%s)\n' "$s" "$why" >&2
      spoke=$s
    fi
    again=1
    # After a `retry` the pause grows, 1 s to 8 s: a node's restart takes a minute or more.
    "$sleep" "$p"
    [ -z "$until" ] || [ "$p" -ge 8 ] || p=$((p * 2))
  done
  """

  @doc """
  The policy's data: the home (where `prepare/5` writes the wrapper), the app's heavy
  commands, and the workstation's `ps` and `env` (`programs`) for `state/2`. Answers
  `{:ok, runs}`, or `{:refused, {:bad, :heavy}}` for a list that is not a list, or `{:refused,
  {:bad, :heavy, {reason, i}}}` for the entry at index `i` (from 0) that `heavy/1` refuses.

  A pattern is anchored (F-348, F-349): it begins with `^` or `\\A`, so a reader sees the
  anchor, and it is compiled with PCRE's `anchored` option, so every branch of an alternation
  matches only at the command's start, `m` or not. It is matched on the whole command, so a
  command that changes directory first is taken only when the pattern says so, as `^(cd \\S+
  && )?mix test` does, and a heredoc or a `grep` whose text holds `mix test` is not.

  An entry placed on a host may name its job's forwards (F-334): here the suite on `mac`
  reaches the workstation's database, which listens only on a Unix socket, through `PGHOST`
  and `PGPORT`, as it does on the workstation.

      iex> programs = CodingAgentFramework.TestHost.programs()
      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf", programs,
      ...>   [%{match: ~S"^(cd \\S+ && )?mix test", class: :heavy, host: "mac",
      ...>      forwards: [%{unix: "/run/user/1000/db/.s.PGSQL.5432",
      ...>                   env: [{"PGHOST", :dir}, {"PGPORT", "5432"}]}]}])
      iex> CodingAgentFramework.Runs.class(runs, "cd apps/web && mix test --seed 0")
      {:ok, :heavy}
      iex> CodingAgentFramework.Runs.class(runs, "grep 'mix test' notes.txt")
      :none
      iex> [%{unix: "/run/user/1000/db/.s.PGSQL.5432"}] =
      ...>   CodingAgentFramework.Runs.forwards(runs, "mix test")
      iex> CodingAgentFramework.Runs.new("/srv/caf", programs, [%{match: "(", class: :heavy}])
      {:refused, {:bad, :heavy, {:regex, 0}}}
      iex> CodingAgentFramework.Runs.new("/srv/caf", programs,
      ...>   [%{match: "^make", class: :heavy}, %{match: "mix test", class: :heavy}])
      {:refused, {:bad, :heavy, {:unanchored, 1}}}
      iex> CodingAgentFramework.Runs.new("/srv/caf", programs,
      ...>   [%{match: "^mix test", class: :heavy, host: "mac",
      ...>      forwards: [%{unix: "relative.sock", env: []}]}])
      {:refused, {:bad, :heavy, {:forwards, 0}}}
  """
  @spec new(String.t(), Programs.t(), [%{match: Regex.t() | String.t(), class: class}]) ::
          {:ok, t} | {:refused, term}
  def new(home, %Programs{} = programs, heavy) do
    with {:ok, %{ps: ps, env: env}} <- Programs.take(programs, [:ps, :env]),
         {:ok, heavy} <- heavy(heavy) do
      {:ok, %__MODULE__{home: home, heavy: heavy, host: programs.host, env: env, ps: ps}}
    end
  end

  @doc """
  Checks the app's list of heavy commands, each `%{match: regex_or_string, class: class}` and
  optionally `host: name`, the host a match runs on (F-296), or `host: [name, …]`, hosts in
  order of preference, each named once (F-304), and optionally `forwards: [...]`, its job's
  forwards (F-334), checked by `Jobs.Forwards.check/1`, the check `Jobs.run/6` makes.

  An entry may also carry `needs:` (F-369), what a run of it needs of a pool host, `%{os:
  "linux" | "darwin", host: name, whole: boolean, cores: n, mem_per_core: bytes, has:
  [label]}`, each optional: by default any OS, any host, not whole, one core, no memory and no
  label (`CodingAgentFramework.Pool.Place.needs/1`, the check the pool's ranking reads them
  by). A `whole` run may add `share: %{cores: n, mem_per_core: bytes}`, what it takes instead
  while no host can be closed to the other runs (F-1030); a bad one is refused `:share`.
  A label is a non-empty string a pool host declares in its `has:` (F-613). A
  `needs.host` stands beside the entry's `host:`, which works as before. And it may carry
  `name:`, the key its runs' history goes by; without one the key is its pattern's source.

  An entry with `pool: true` and no `host:` is a pool entry (F-388): its runs go to the host the
  `Scheduler`'s pool grant names by its `needs:`. It may carry `db:`, its job's database as
  `Jobs.run/6` takes it (`%{template: paths, migrate: argv}`, F-372, or `%{template: [],
  migrate: []}` for an empty one, F-411), checked by `Jobs.Database.check/1`. With `when:
  :host_has_server` (F-713) it applies only on a granted host with a server, so the entry
  needs no `has:` label of one: a run granted a host without makes no database.

  Answers `{:ok, [entry]}` (`t:entry/0`), `hosts` a list, or nil for none, `forwards` a list,
  empty for none, `match` the pattern compiled anchored, `needs` with every default. A list
  that is not a list is `{:refused, {:bad, :heavy}}`; an entry refused is `{:refused, {:bad,
  :heavy, {reason, i}}}`, `i` its index from 0 (F-349), and `reason` one of:

  - `:entry`: not a map with `match` and a `class` of `:heavy`, `:delegate`, `:landing` or
    `:light`;
  - `:regex`: a `match` that is neither a `Regex` nor a string that compiles as one;
  - `:unanchored`: a pattern that does not begin with `^` or `\\A` (F-348);
  - `:host`: a `host` that is not a name or a list of names, each once;
  - `:forwards`: `forwards` that `Jobs.Forwards.check/1` refuses;
  - `:needs`: `needs` out of shape, or with a key it does not know (F-369);
  - `:name`: a `name` that is not a non-empty string (F-369);
  - `:pool`: a `pool` that is not a boolean (F-388);
  - `:pool_and_host`: `pool: true` beside a `host` (F-388): a pool run goes where its grant
    says, never to a host the entry names;
  - `:db`: a `db` out of shape, or on an entry that is not a pool entry (F-388);
  - `:timeout`: a `timeout` on an entry not light, or a light one without a positive integer.

  An entry of class `:light` (F-894) is asked for by its name (`named/3`), never by a command's
  text. It must carry `name:`, one no other light entry has (`:name`), `timeout:`, the longest it
  may run on another host in ms, and a `match:` written `\\A…\\z` (`:whole`), and no `host:`
  (`:host`):

      iex> check = %{match: ~S"\\Abin/check-model \\w+\\z", class: :light, name: "model-check",
      ...>   pool: true, timeout: 1_800_000}
      iex> {:ok, [%{class: :light, key: "model-check", timeout: 1_800_000}]} =
      ...>   CodingAgentFramework.Runs.heavy([check])
      iex> CodingAgentFramework.Runs.heavy([%{check | match: "^bin/check-model"}])
      {:refused, {:bad, :heavy, {:whole, 0}}}
      iex> CodingAgentFramework.Runs.heavy([check, check])
      {:refused, {:bad, :heavy, {:name, 1}}}
      iex> CodingAgentFramework.Runs.heavy([Map.delete(check, :timeout)])
      {:refused, {:bad, :heavy, {:timeout, 0}}}

  Each pattern is compiled with PCRE's `anchored` option, a `Regex` recompiled from its source
  with its own options: every branch then matches only at the command's start, so `^make|mix
  test` takes `mix test` but not `grep 'mix test' f`, and `m` cannot move the start to a later
  line. `new/3` runs it; a config checks it, and each host's name, before start.

      iex> {:ok, [%{match: r, class: :landing, hosts: nil, forwards: [], key: "^make|mix test"},
      ...>        %{class: :heavy, hosts: ["mac"]}, %{hosts: ["mac", "ws"]} = suite]} =
      ...>   CodingAgentFramework.Runs.heavy([%{match: "^make|mix test", class: :landing},
      ...>     %{match: "^mix test", class: :heavy, host: "mac"},
      ...>     %{match: ~r/\\Amix dialyzer/, class: :heavy, host: ["mac", "ws"], name: "dialyzer",
      ...>       needs: %{os: "linux", cores: 4}}])
      iex> {Regex.match?(r, "mix test"), Regex.match?(r, "grep 'mix test' f")}
      {true, false}
      iex> {suite.key, suite.needs}
      {"dialyzer", %{os: "linux", host: nil, whole: false, cores: 4, mem_per_core: 0, has: [], share: nil}}
      iex> CodingAgentFramework.Runs.heavy([%{match: "^x", class: :heavy, needs: %{cores: 0}}])
      {:refused, {:bad, :heavy, {:needs, 0}}}
      iex> CodingAgentFramework.Runs.heavy([%{match: "^x", class: :heavy, needs: %{has: "pg"}}])
      {:refused, {:bad, :heavy, {:needs, 0}}}
      iex> CodingAgentFramework.Runs.heavy([%{match: "^x", class: :heavy},
      ...>   %{match: "^y", class: :heavy, host: ["mac", "mac"]}])
      {:refused, {:bad, :heavy, {:host, 1}}}
      iex> CodingAgentFramework.Runs.heavy([%{match: "^x", class: :slow}])
      {:refused, {:bad, :heavy, {:entry, 0}}}
      iex> {:ok, [%{db: %{when: :host_has_server}}]} =
      ...>   CodingAgentFramework.Runs.heavy([%{match: "^x", class: :heavy, pool: true,
      ...>     db: %{template: [], migrate: [], when: :host_has_server}}])
      iex> CodingAgentFramework.Runs.heavy([%{match: "^x", class: :heavy, pool: true,
      ...>   db: %{template: [], migrate: [], when: :sometimes}}])
      {:refused, {:bad, :heavy, {:db, 0}}}
  """
  @spec heavy(term) ::
          {:ok, [entry]}
          | {:refused, {:bad, :heavy} | {:bad, :heavy, {refusal, non_neg_integer}}}
  def heavy(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, i}, {:ok, acc} ->
      with {:ok, e} <- read_entry(entry, i),
           :ok <- light(entry, e, acc) do
        {:cont, {:ok, acc ++ [%{e | timeout: entry[:timeout]}]}}
      else
        {:refused, reason} when is_atom(reason) ->
          {:halt, {:refused, {:bad, :heavy, {reason, i}}}}

        refused ->
          {:halt, refused}
      end
    end)
  end

  def heavy(_), do: {:refused, {:bad, :heavy}}

  defp read_entry(%{match: match, class: class} = e, i) when class in @classes do
    forwards = Map.get(e, :forwards, [])
    checked = {regex(match), hosts(Map.get(e, :host)), Forwards.check(forwards)}

    case {checked, Place.needs(Map.get(e, :needs)), name(Map.get(e, :name, :none)), pool(e)} do
      {{reason, _, _}, _, _, _} when reason in [:regex, :unanchored] ->
        {:refused, {:bad, :heavy, {reason, i}}}

      {{_, :bad, _}, _, _, _} ->
        {:refused, {:bad, :heavy, {:host, i}}}

      {{_, _, {:refused, _}}, _, _, _} ->
        {:refused, {:bad, :heavy, {:forwards, i}}}

      {_, :bad, _, _} ->
        {:refused, {:bad, :heavy, {:needs, i}}}

      {_, {:bad, :share}, _, _} ->
        {:refused, {:bad, :heavy, {:share, i}}}

      {_, _, :bad, _} ->
        {:refused, {:bad, :heavy, {:name, i}}}

      {_, _, _, {:refused, reason}} ->
        {:refused, {:bad, :heavy, {reason, i}}}

      {{r, hosts, :ok}, {:ok, needs}, name, {:ok, pool, db}} ->
        key = name || Regex.source(r)
        e = %{match: r, class: class, hosts: hosts, forwards: forwards, needs: needs, key: key}
        {:ok, Map.merge(e, %{pool: pool, db: db, timeout: nil})}
    end
  end

  defp read_entry(_, i), do: {:refused, {:bad, :heavy, {:entry, i}}}

  # F-894: a light entry's own rules, `e` its entry as read and `before` the ones before it. Its
  # `match` is written whole, so a reader of the config sees both anchors; `named/3` holds it.
  defp light(%{class: :light} = given, e, before) do
    source = Regex.source(e.match)

    cond do
      not Map.has_key?(given, :name) ->
        {:refused, :name}

      Enum.any?(before, &(&1.class == :light and &1.key == e.key)) ->
        {:refused, :name}

      e.hosts != nil ->
        {:refused, :host}

      not (String.starts_with?(source, "\\A") and String.ends_with?(source, "\\z")) ->
        {:refused, :whole}

      not (is_integer(given[:timeout]) and given.timeout > 0) ->
        {:refused, :timeout}

      true ->
        :ok
    end
  end

  defp light(%{timeout: _}, _e, _before), do: {:refused, :timeout}
  defp light(_given, _e, _before), do: :ok

  # F-388: a pool entry names no host, and only a pool entry names a database.
  defp pool(e) do
    {pool, db} = {Map.get(e, :pool, false), Map.get(e, :db)}

    cond do
      not is_boolean(pool) -> {:refused, :pool}
      pool and Map.get(e, :host) != nil -> {:refused, :pool_and_host}
      db != nil and not pool -> {:refused, :db}
      Database.check(db) != :ok -> {:refused, :db}
      true -> {:ok, pool, db}
    end
  end

  # An entry's own name keys its history past an edit of its pattern (F-369).
  defp name(:none), do: nil
  defp name(name) when is_binary(name) and name != "", do: name
  defp name(_), do: :bad

  # One host, or several in order of preference, each named once (F-304).
  defp hosts(nil), do: nil
  defp hosts(host) when is_binary(host) and host != "", do: [host]

  defp hosts([_ | _] = hosts) do
    if Enum.all?(hosts, &(is_binary(&1) and &1 != "")) and Enum.uniq(hosts) == hosts,
      do: hosts,
      else: :bad
  end

  defp hosts(_), do: :bad

  defp regex(%Regex{} = r), do: anchored(Regex.source(r), Regex.opts(r))
  defp regex(text) when is_binary(text), do: anchored(text, [])
  defp regex(_), do: :regex

  # F-348: matched anywhere, a pattern also matched a heredoc's body or a `grep`'s argument, so
  # the wrong command ran under the wrapper. A leading `^` anchors only the first branch of an
  # alternation, and with `m` only to some line's start; PCRE's `anchored` holds every branch to
  # the subject's start whatever `m` says (F-349), so `m` needs no refusal of its own. The
  # leading `^` stays required so a reader of the config sees the anchor.
  defp anchored(source, opts) do
    with true <- String.starts_with?(source, ["^", "\\A"]) or :unanchored,
         {:ok, r} <- Regex.compile(source, Enum.uniq([:anchored | opts])) do
      r
    else
      :unanchored -> if match?({:ok, _}, Regex.compile(source)), do: :unanchored, else: :regex
      {:error, _} -> :regex
    end
  end

  @doc """
  The wait, in ms, of a wrapper that names none, `Runs.Plug`'s `:wait` by default, and so the
  default of `prepare/5`'s `:wait`: 600 000, past every class's default `max_wait`.
  """
  @spec wait() :: pos_integer
  def wait, do: @wait

  @doc """
  The largest wait, in ms, `Runs.Plug` takes from a wrapper by default (`:max_wait`): 3 600 000,
  an hour. A longer one is refused `long_wait` at once.
  """
  @spec max_wait() :: pos_integer
  def max_wait, do: @max_wait

  @doc "The wrapper's path: `<home>/bin/caf-run`."
  @spec wrapper(t) :: String.t()
  def wrapper(%__MODULE__{home: home}), do: Path.join([home, "bin", "caf-run"])

  @doc """
  Whether `command` already begins with the wrapper, as when an agent repeats one that it was shown.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(), [%{match: "^.*make", class: :heavy}])
      iex> CodingAgentFramework.Runs.under_wrapper?(runs, "'/srv/caf/bin/caf-run' heavy 'a' 'b' -- 'make'")
      true
      iex> CodingAgentFramework.Runs.under_wrapper?(runs, "make")
      false
  """
  @spec under_wrapper?(t, String.t()) :: boolean
  def under_wrapper?(%__MODULE__{} = runs, command),
    do: String.starts_with?(command, sh_quote(wrapper(runs)))

  @doc "The class of the first heavy command `command` matches: `{:ok, class}` or `:none`."
  @spec class(t, String.t()) :: {:ok, class} | :none
  def class(%__MODULE__{} = runs, command) do
    case place(runs, command) do
      {:ok, class, _host} -> {:ok, class}
      :none -> :none
    end
  end

  @doc """
  The class and the host of the first heavy command `command` matches: `{:ok, class, host}`,
  `host` the entry's first, nil when the entry names none or its first is the workstation
  (`programs`' host), or `:none`. The rewrite names this host; the plug goes on from it to the
  entry's later hosts (`hosts/2`).

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(),
      ...>   [%{match: "^mix test", class: :heavy, host: ["mac", "ws"]}])
      iex> CodingAgentFramework.Runs.place(runs, "mix test --seed 0")
      {:ok, :heavy, "mac"}
  """
  @spec place(t, String.t()) :: {:ok, class, String.t() | nil} | :none
  def place(%__MODULE__{host: own} = runs, command) do
    case hosts(runs, command) do
      {:ok, class, [host | _]} when host == own.name -> {:ok, class, nil}
      {:ok, class, [host | _]} -> {:ok, class, host}
      {:ok, class, nil} -> {:ok, class, nil}
      :none -> :none
    end
  end

  @doc """
  The class and every host, in order, of the first heavy command `command` matches: `{:ok,
  class, hosts}`, `hosts` the entry's list as the app wrote it (the workstation's name
  included) or nil, or `:none`. `Runs.Plug` reads it to choose where a run goes (F-304).

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(),
      ...>   [%{match: "^mix test", class: :heavy, host: ["mac", "ws"]}])
      iex> CodingAgentFramework.Runs.hosts(runs, "mix test")
      {:ok, :heavy, ["mac", "ws"]}
  """
  @spec hosts(t, String.t()) :: {:ok, class, [String.t()] | nil} | :none
  def hosts(%__MODULE__{} = runs, command) do
    case first(runs, command) do
      %{class: class, hosts: hosts} -> {:ok, class, hosts}
      nil -> :none
    end
  end

  @doc """
  The forwards of the first heavy command `command` matches (F-334), as the app's list names
  them: `[]` when it names none or nothing matches. `Runs.Plug` reads it for a run on another
  host and `Runs.Remote` passes it to `Jobs.run/6`; nothing a wrapper sends reaches it.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(),
      ...>   [%{match: "^mix test", class: :heavy, host: "mac",
      ...>      forwards: [%{unix: "/run/db.sock", env: [{"DB_SOCKET", :path}]}]}])
      iex> CodingAgentFramework.Runs.forwards(runs, "mix test")
      [%{unix: "/run/db.sock", env: [{"DB_SOCKET", :path}]}]
      iex> CodingAgentFramework.Runs.forwards(runs, "ls")
      []
  """
  @spec forwards(t, String.t()) :: [map]
  def forwards(%__MODULE__{} = runs, command) do
    case first(runs, command) do
      %{forwards: forwards} -> forwards
      nil -> []
    end
  end

  @doc """
  The first heavy entry `command` matches, as `heavy/1` reads it (its `needs` and its history
  `key` included, F-369), or `:none`. `Runs.Plug` passes its key to the job, so `Jobs` writes
  the run's time under it.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(),
      ...>   [%{match: "^mix test", class: :heavy, host: "mac", needs: %{whole: true}}])
      iex> {:ok, %{key: "^mix test", needs: %{whole: true}}} =
      ...>   CodingAgentFramework.Runs.entry(runs, "mix test")
      iex> CodingAgentFramework.Runs.entry(runs, "ls")
      :none
  """
  @spec entry(t, String.t()) :: {:ok, entry} | :none
  def entry(%__MODULE__{} = runs, command) do
    case first(runs, command) do
      %{} = entry -> {:ok, entry}
      nil -> :none
    end
  end

  # A light entry is asked for by its name alone (F-894), so no plain command is one.
  defp first(%__MODULE__{heavy: heavy}, command),
    do: Enum.find(heavy, &(&1.class != :light and Regex.match?(&1.match, command)))

  @doc """
  The light entry named `name`, when its `match` takes the whole of `command` (F-894), else
  `:none`. Both must hold, so a caller that types a listed name sends no other command under it.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(),
      ...>   [%{match: ~S"\\Amake (a|b)\\z", class: :light, name: "make", timeout: 60_000}])
      iex> {:ok, %{timeout: 60_000}} = CodingAgentFramework.Runs.named(runs, "make", "make a")
      iex> CodingAgentFramework.Runs.named(runs, "make", "make a; rm b")
      :none
      iex> CodingAgentFramework.Runs.named(runs, "other", "make a")
      :none
      iex> CodingAgentFramework.Runs.class(runs, "make a")
      :none
  """
  @spec named(t, String.t(), String.t()) :: {:ok, entry} | :none
  def named(%__MODULE__{heavy: heavy}, name, command) do
    with %{} = entry <- Enum.find(heavy, &(&1.class == :light and &1.key == name)),
         [{0, size} | _] when size == byte_size(command) <-
           Regex.run(entry.match, command, return: :index) do
      {:ok, entry}
    else
      _ -> :none
    end
  end

  @doc """
  The folders the framework knows, as `folder/2` reads them: `checkouts`, each configured
  project's checkout path to its project, `worktrees`, the framework's worktrees directory, and
  `projects`, the configured projects' names, with each root also resolved by
  `PhysicalPath.resolve/1` (F-307). The tree builds it once, so a root reached through a
  symlink (macOS `/tmp`) also matches a `cwd` written as its physical path.

      iex> known = CodingAgentFramework.Runs.known(%{"/srv/caf/checkouts/app" => "app"},
      ...>   "/srv/caf/worktrees", ["app"])
      iex> known.resolved["/srv/caf/worktrees"]
      "/srv/caf/worktrees"
  """
  @spec known(%{String.t() => String.t()}, String.t() | nil, [String.t()]) :: map
  def known(checkouts, worktrees, projects) do
    roots = Enum.map(Map.keys(checkouts), &Path.expand/1)
    roots = if worktrees, do: [Path.expand(worktrees) | roots], else: roots

    resolved =
      for root <- roots, {:ok, path} <- [PhysicalPath.resolve(root)], into: %{}, do: {root, path}

    %{checkouts: checkouts, worktrees: worktrees, projects: projects, resolved: resolved}
  end

  @doc """
  Where a run that no agent asks for works (F-304): the app's own heavy run, from its lander or
  a script, placed by the wrapper's directory `cwd` among the folders `known/1` names, the ones
  the trust rule names (F-286). A `cwd` at or under a checkout answers `{:ok, %{project,
  name: "+checkout", worktree: checkout}}`, the copy's name one no agent can have; at or under
  `<worktrees>/<project>/<name>`, a directory there, `{:ok, %{project, name, worktree}}`, the
  copy an agent working there has. Any other folder is `{:refused, :no_worktree}`.

  The copy is the git worktree the `cwd` is in, its own top level, the folder `git rev-parse
  --show-toplevel` names (F-460). A folder below the copy's root that is itself a git work tree
  root is its own copy, never the root's. A root is what git takes for one: a `.git` file that
  starts `gitdir: `, as a linked worktree has, or a `.git` directory that holds `HEAD`; any
  other `.git` is passed over. The nearest root at or above the `cwd` is `worktree`, and its
  name is the root's copy's name and the folders from the root to it, joined by `+`, as
  `+checkout+.claude+worktrees+w1`. No agent's name holds a `+`, so the name is one no agent can
  have; a folder on the way whose own name holds a `+` would make two folders one name, so it is
  refused `no_worktree`. A name past 250 bytes is refused `{:name_too_long, name}`: it is one
  folder on the host, and its lock's name adds `.lock`.

  The `cwd` is matched as written, `..` taken out by its text, against each root as written and
  as resolved, and `worktree` is in the form the root matched. Taking `..` out by text is sound
  here because the wrapper sends its shell's `$PWD`, which POSIX keeps free of `.` and `..`
  parts; it may hold symlinks, which the checks below follow. The `cwd` resolved must stay under
  the copy's top level resolved, and that under the root resolved, so a symlink cannot lead
  outside (F-307). No work tree root may lie between the top level resolved and the `cwd`
  resolved, so a symlink cannot place a run of one tree in another's copy.

      iex> known = %{checkouts: %{"/srv/caf/checkouts/app" => "app"},
      ...>   worktrees: "/srv/caf/worktrees", projects: ["app"]}
      iex> CodingAgentFramework.Runs.folder(known, "/srv/caf/checkouts/app/lib")
      {:ok, %{project: "app", name: "+checkout", worktree: "/srv/caf/checkouts/app"}}
      iex> CodingAgentFramework.Runs.folder(known, "/srv/caf/checkouts/app/../../etc")
      {:refused, :no_worktree}
  """
  @spec folder(map, String.t()) ::
          {:ok, map} | {:refused, :no_worktree | {:name_too_long, String.t()}}
  def folder(%{checkouts: checkouts, worktrees: root, projects: projects} = known, cwd)
      when is_binary(cwd) do
    cwd = Path.expand(cwd)
    resolved = Map.get(known, :resolved, %{})

    # The form of a root the `cwd` is under, as written or resolved, with its resolved form.
    match = fn root ->
      root = Path.expand(root)
      real = Map.get(resolved, root, root)
      form = Enum.find([root, real], &within?(cwd, &1))
      form && {form, real}
    end

    checkout =
      Enum.find_value(checkouts, fn {path, project} ->
        with {form, real} <- match.(path),
             do: {%{project: project, name: "+checkout"}, form, real}
      end)

    place =
      cond do
        checkout -> checkout
        m = root && match.(root) -> worktree(m, cwd, projects)
        true -> nil
      end

    with {place, dir, real} <- place,
         {:ok, place, top} <- top_level(place, dir, cwd),
         {:ok, top_real} <- PhysicalPath.resolve(top),
         true <- within?(top_real, real),
         {:ok, physical} <- PhysicalPath.resolve(cwd),
         true <- within?(physical, top_real),
         nil <- nested_root(top_real, physical) do
      {:ok, Map.put(place, :worktree, top)}
    else
      {:refused, {:name_too_long, _}} = refused -> refused
      _ -> {:refused, :no_worktree}
    end
  end

  def folder(_known, _cwd), do: {:refused, :no_worktree}

  defp within?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  defp worktree({form, real}, cwd, projects) do
    with [project, name | _] <- Path.split(Path.relative_to(cwd, form)),
         true <- project in projects and name =~ @agent,
         dir = Path.join([form, project, name]),
         true <- File.dir?(dir) do
      {%{project: project, name: name}, dir, Path.join([real, project, name])}
    else
      _ -> nil
    end
  end

  # The git worktree the `cwd` is in: the nearest work tree root at or above it, below `dir`,
  # else `dir` itself. A copy's name is one folder on its host, and its lock's name is that
  # name and `.lock`, so a name past 250 bytes could not be made there.
  defp top_level(place, dir, cwd) do
    case nested_root(dir, cwd) do
      nil -> {:ok, place, dir}
      nested -> nested_place(place, dir, nested, Enum.join([place.name | nested], "+"))
    end
  end

  defp nested_place(place, dir, nested, name) do
    cond do
      Enum.any?(nested, &String.contains?(&1, "+")) -> :plus_in_name
      byte_size(name) > @name_bytes -> {:refused, {:name_too_long, name}}
      true -> {:ok, %{place | name: name}, Path.join([dir | nested])}
    end
  end

  # The folders from `dir` to the nearest work tree root at or above `path`, below `dir`, or
  # nil. Only the local filesystem is read, as git reads it to find its top level, so no git
  # command runs per run.
  defp nested_root(dir, path) do
    parts = path |> Path.relative_to(dir) |> Path.split() |> Enum.reject(&(&1 == "."))

    1..length(parts)//1
    |> Enum.map(&Enum.take(parts, &1))
    |> Enum.filter(&work_tree_root?(Path.join([dir | &1])))
    |> List.last()
  end

  # As git tells one when it walks up: a `.git` file that starts `gitdir: `, as a linked
  # worktree has, or a `.git` directory that holds `HEAD`. Any other `.git` is passed over.
  defp work_tree_root?(folder) do
    git = Path.join(folder, ".git")

    cond do
      File.dir?(git) ->
        File.regular?(Path.join(git, "HEAD"))

      File.regular?(git) ->
        File.open(git, [:read, :binary], &IO.binread(&1, 8)) == {:ok, "gitdir: "}

      true ->
        false
    end
  end

  @doc """
  The timeout, in ms, of a heavy command run on another host, by default: 3 600 000, an hour.
  The host ends the job at it (`Jobs.run/6`'s `:timeout`), and the wrapper exits 124.
  """
  @spec remote_timeout() :: pos_integer
  def remote_timeout, do: @remote_timeout

  @doc """
  The largest run timeout, in ms, `Runs.Plug` takes from a wrapper by default (`:max_timeout`,
  F-734): 86 400 000, a day. A longer one is refused `bad_timeout`, and nothing runs.
  """
  @spec max_timeout() :: pos_integer
  def max_timeout, do: @max_timeout

  @doc """
  The bound, in ms, of a run's sync to its copy on another host, by default: 60 000. The
  `Runs.Plug`'s `sync_timeout:` sets it per instance.
  """
  @spec sync_timeout() :: pos_integer
  def sync_timeout, do: @sync_timeout

  @doc """
  The bound, in ms, of each step of a run's start on another host, by default: 5 000. The find of
  the host after a grant is one. `Runs.Plug`'s `start_timeout:` sets it per instance.
  """
  @spec start_timeout() :: pos_integer
  def start_timeout, do: @start_timeout

  @doc """
  The bound, in ms, of a run's sync to a copy with no sync completed on its host (F-711), by
  default and at most: 240 000. Such a sync sends every object and file. The wrapper's ask
  runs at most 300 s past its job's timeout, and that slack holds the sync, its 30 s lock wait
  and the start, so a longer bound could outlast the ask.
  """
  @spec first_sync_timeout() :: pos_integer
  def first_sync_timeout, do: @first_sync_timeout

  @doc """
  Writes the wrapper, `<home>/bin/caf-run` (mode 0700), with the workstation's `sh`, `curl`,
  `ps` and `sleep` from `programs` and the intake's `port`, and the curl config that carries
  the secret, `<home>/runs.curl` (mode 0600), so no secret is in a command line. It makes
  `cancels/1` too. Option
  `:unanswered` (ms, default 30 s): how long, from its first ask with no answer, the wrapper
  asks again before it exits 75 (F-302), or runs the command unleased under `CAF_RUN_UNLEASED=1`;
  a wrapper given a longer wait uses that. Option `:wait` (ms, `wait/0` by
  default): the `:wait` of the app's `Runs.Plug`, which one ask may run 5 s past (curl's
  `--max-time`); an ask cut there is no answer. An app that sets the plug's `:wait` sets it here
  too. Option `:remote_timeout` (ms, `remote_timeout/0` by default): the plug's, which bounds a
  run on another host's ask with its wait and 300 s. Option `:nice` (F-312): the CPU niceness,
  0 to 19, by class (`%{heavy: 15, delegate: 10}`; other keys are not read): a granted command
  runs at its class's, under `nice -n` with the difference from the wrapper's own, which is the
  agent's; a wrapper already at or past it keeps its own. `programs` then names nice. A class
  left out runs at the agent's niceness. Option `:weight` (F-1004): the processor weight, 101 to
  10 000, by class, `heavy` and `landing` (`%{heavy: 200, landing: 200}`), and none by default. A run of a named class
  that is granted a lease here, in an agent's scope, moves to a scope of its own with that weight.
  `programs` then names busctl, and `:scopes` is how the agents' units begin (`Holder.unit/2` of
  an empty name). `CodingAgentFramework.Runs.Weights` takes the weight back. Answers `:ok`, `{:refused, reason}` for a program
  missing, a secret out of shape, a niceness or a weight out of range (`:bad_nice`, `:bad_weight`), or a bound that is not
  a positive integer (`:bad_unanswered`, `:bad_wait`, `:bad_remote_timeout`), or `{:unknown,
  reason}` when a write fails. Option `:say` (ms, 60 000 by default, rounded up to a second;
  `:bad_say`): how often a wrapper with no lease says between its asks why it waits (F-874). Option
  `:tell` (false by default): each ask has its command. A node sets it, whose instance decides by the
  command what a run needs (F-891).
  """
  @spec prepare(t, Programs.t(), :inet.port_number(), String.t(), keyword) ::
          :ok | {:refused, term} | {:unknown, term}
  def prepare(%__MODULE__{home: home} = runs, programs, port, secret, opts \\ []) do
    cfg = Path.join(home, "runs.curl")
    unanswered = Keyword.get(opts, :unanswered, 30_000)
    wait = Keyword.get(opts, :wait, @wait)
    remote = Keyword.get(opts, :remote_timeout, @remote_timeout)
    say = Keyword.get(opts, :say, 60_000)
    nice = Map.take(Keyword.get(opts, :nice, %{}), @classes)
    lowers? = Enum.any?(nice, fn {_, n} -> n > 0 end)
    weight = Keyword.get(opts, :weight, %{})
    needs = if lowers?, do: [:sh, :curl, :ps, :sleep, :nice], else: [:sh, :curl, :ps, :sleep]
    needs = if weight == %{}, do: needs, else: [:busctl, :env | needs]

    with true <- secret =~ ~r/\A[A-Za-z0-9._~+\/=-]{1,256}\z/ or {:refused, :bad_secret},
         true <- (is_integer(unanswered) and unanswered > 0) or {:refused, :bad_unanswered},
         true <- (is_integer(wait) and wait > 0) or {:refused, :bad_wait},
         true <- (is_integer(remote) and remote > 0) or {:refused, :bad_remote_timeout},
         true <- (is_integer(say) and say > 0) or {:refused, :bad_say},
         true <- Enum.all?(nice, fn {_, n} -> n in 0..19 end) or {:refused, :bad_nice},
         true <- weight?(weight) or {:refused, :bad_weight},
         {:ok, p} <- Programs.take(programs, needs),
         :ok <- private_dir(cancels(runs)),
         :ok <- write(cfg, ~s(header = "x-caf-secret: #{secret}"\n), 0o600) do
      secs = &:erlang.float_to_binary(&1 / 1000, decimals: 3)

      vars =
        [
          sh: p.sh,
          curl: p.curl,
          ps: p.ps,
          sleep: p.sleep,
          cfg: cfg,
          cancels: cancels(runs),
          unanswered: secs.(unanswered),
          asked: secs.(wait + @ask_slack),
          # Whole seconds, for the shell's arithmetic: a run on another host (F-296).
          waits: "#{div(wait + 999, 1000)}",
          remote: "#{div(remote + @remote_slack + 999, 1000)}",
          slack: "#{div(@remote_slack, 1000)}",
          every: "#{div(say + 999, 1000)}",
          tell: if(Keyword.get(opts, :tell, false), do: "1", else: ""),
          nice: Map.get(p, :nice, ""),
          busctl: Map.get(p, :busctl, ""),
          env_program: Map.get(p, :env, ""),
          scopes: Keyword.get(opts, :scopes, ""),
          weight_heavy: "#{Map.get(weight, :heavy, "")}",
          weight_landing: "#{Map.get(weight, :landing, "")}"
        ]
        |> Kernel.++(Enum.map(@classes, &{:"nice_#{&1}", "#{Map.get(nice, &1, "")}"}))
        |> Enum.map_join("", fn {k, v} -> "#{k}=#{sh_quote(v)}\n" end)

      script =
        "#!#{p.sh}\n# caf-run, written by the framework at its start: a heavy command under a " <>
          "lease (F-171).\n" <> vars <> "url=http://127.0.0.1:#{port}/runs\n" <> @wrapper

      write(wrapper(runs), script, 0o700)
    end
  end

  @doc """
  Whether `weight` is a map of processor weights that `prepare/5` takes: `heavy` and `landing`, each 101 to
  10 000. systemd's own default is 100, so a smaller one would raise nothing.

      iex> CodingAgentFramework.Runs.weight?(%{heavy: 200})
      true
      iex> CodingAgentFramework.Runs.weight?(%{heavy: 100})
      false
      iex> CodingAgentFramework.Runs.weight?(%{landing: 200})
      true
      iex> CodingAgentFramework.Runs.weight?(%{delegate: 200})
      false
  """
  @spec weight?(term) :: boolean
  def weight?(weight) do
    is_map(weight) and
      Enum.all?(weight, fn {class, n} ->
        class in [:heavy, :landing] and is_integer(n) and n in 101..10_000
      end)
  end

  defp private_dir(dir) do
    with :ok <- File.mkdir_p(dir), :ok <- File.chmod(dir, 0o700) do
      :ok
    else
      {:error, reason} -> {:unknown, {:write, dir, reason}}
    end
  end

  @doc """
  Where a stopped wrapper marks its run's cancel (F-879), for `Runs.Follow`'s `:cancels`:
  `<home>/runs/cancels`, which `prepare/5` makes with mode 0700. A mark is an empty file named
  `<id>.<pid>.<start time>`.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(), [])
      iex> CodingAgentFramework.Runs.cancels(runs)
      "/srv/caf/runs/cancels"
  """
  @spec cancels(t) :: String.t()
  def cancels(%__MODULE__{home: home}), do: Path.join([home, "runs", "cancels"])

  @doc """
  The run and the wrapper a mark's file name says (`cancels/1`): `{:ok, run id, caller}`, the
  caller as `ask/1`'s holder, or `:bad` for any other name.

      iex> CodingAgentFramework.Runs.mark("toolu_1.42.Thu Nov 19  01:00:00 2026")
      {:ok, "run-toolu_1", "42 Thu Nov 19 01:00:00 2026"}
      iex> CodingAgentFramework.Runs.mark("notes.txt")
      :bad
  """
  @spec mark(String.t()) :: {:ok, String.t(), String.t()} | :bad
  def mark(name) do
    with [id, pid, start] <- String.split(name, ".", parts: 3),
         true <- id =~ @id,
         {:ok, caller} <- caller(pid, start) do
      {:ok, "run-" <> id, caller}
    else
      _ -> :bad
    end
  end

  @doc """
  A wrapper's name for itself, `"<pid> <start time>"`, from its pid and `ps`' start time, or
  `:bad`: the holder `ask/1` reads and the caller a run's row keeps.

      iex> CodingAgentFramework.Runs.caller("42", "Thu Nov 19  01:00:00 2026")
      {:ok, "42 Thu Nov 19 01:00:00 2026"}
      iex> CodingAgentFramework.Runs.caller("42", "")
      :bad
  """
  @spec caller(String.t() | nil, String.t() | nil) :: {:ok, String.t()} | :bad
  def caller(pid, start) do
    start = Holder.Process.normal(start || "")
    pid? = match?({n, ""} when n > 0, Integer.parse(pid || ""))
    if pid? and start != "", do: {:ok, pid <> " " <> start}, else: :bad
  end

  # Written whole under another name, then renamed, so a wrapper running now never reads half.
  defp write(path, text, mode) do
    tmp = "#{path}.#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, mode),
         :ok <- File.write(tmp, text),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:unknown, {:write, path, reason}}
    end
  end

  @doc """
  The framework's `PreToolUse` policy for heavy commands, for `Intake`'s `pre_tool_use:`:
  `then` (the app's callback, or nil) answers first, and the rewrite applies to its answer
  (see the module's doc). A callback that raises is taken as `:pass`.

  Rewritten are `:pass`, `:allow`, `{:pass, opts}` and `{:allow, opts}` with a keyword list, when the command
  that would run, corrected or not, is heavy. Each becomes `{:allow, updated_input: …}` and keeps its
  `additional_context:`. A deny is not, nor is an ask (`:ask`, `{:ask, opts}`): a heavy command that a person
  allows there runs with no lease. Any other answer is given back unchanged.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(), [%{match: "^make", class: :delegate}])
      iex> pre = CodingAgentFramework.Runs.pre_tool_use(runs, nil)
      iex> {:allow, updated_input: %{"command" => c}} = pre.(%{agent: "fix-1",
      ...>   tool_name: "Bash", tool_use_id: "toolu_1", tool_input: %{"command" => "make it"}})
      iex> c
      "'/srv/caf/bin/caf-run' delegate 'toolu_1' 'fix-1' -- 'make it'"
  """
  @spec pre_tool_use(t, (map -> term) | nil) :: (map -> term)
  def pre_tool_use(%__MODULE__{} = runs, then) do
    fn event ->
      answer =
        try do
          if then, do: then.(event), else: :pass
        rescue
          _ -> :pass
        end

      rewrite(runs, event, answer)
    end
  end

  @doc """
  The rewrite alone, for a node's rules (F-891): the answer that sends the heavy command of `event` through
  the wrapper on this host, whatever host its entry names, or nil when it is not rewritten. `answer` is the
  app's.
  """
  @spec here(t, map, term) :: {:allow, keyword} | nil
  def here(%__MODULE__{} = runs, event, answer),
    do: rewrite(runs, event, answer, nil, fn _, _, _ -> [] end)

  @doc """
  Whether `input` is the rewrite of `event`'s own call, for `Intake`'s `wraps:` (F-1001): the wrapper only makes
  the call wait for its lease, so a person who allowed the call once allowed this one. The rewrite of a
  command that the app corrected is not, nor is one that names another call.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(), [%{match: "^make", class: :delegate}])
      iex> event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: "toolu_1",
      ...>   tool_input: %{"command" => "make it"}}
      iex> line = "'/srv/caf/bin/caf-run' delegate 'toolu_1' 'fix-1' -- "
      iex> CodingAgentFramework.Runs.wraps?(runs, event, %{"command" => line <> "'make it'"})
      true
      iex> CodingAgentFramework.Runs.wraps?(runs, event, %{"command" => line <> "'make all'"})
      false
  """
  @spec wraps?(t, map, term) :: boolean
  def wraps?(%__MODULE__{} = runs, event, input),
    do: rewrite(runs, event, :pass) == {:allow, [updated_input: input]}

  defp rewrite(runs, event, answer), do: rewrite(runs, event, answer, answer, &on/3)

  defp rewrite(runs, event, answer, as_is, on) do
    with {:ok, input, context} <- runs_as_is(answer, event),
         %{tool_name: "Bash", tool_use_id: id, agent: agent} <- event,
         %{"command" => command} when is_binary(command) <- input,
         true <- is_binary(id) and id =~ @id and is_binary(agent) and agent =~ @agent,
         false <- under_wrapper?(runs, command),
         {:ok, class, host} <- place(runs, command) do
      on = on.(runs, command, host)
      line = Enum.map_join([wrapper(runs)] ++ on ++ [class, id, agent], " ", &sh_quote/1)
      line = line <> " -- "
      {:allow, [updated_input: %{input | "command" => line <> sh_quote(command)}] ++ context}
    else
      _ -> as_is
    end
  end

  # Where the wrapper sends the run: the pool (F-388), the entry's first host, or here.
  defp on(runs, command, host) do
    cond do
      match?({:ok, %{pool: true}}, entry(runs, command)) -> [:"--pool"]
      host -> [:"--host", host]
      true -> []
    end
  end

  # The input the call would run with, when the app lets it run as it is or corrects it.
  defp runs_as_is(answer, event) when answer in [:pass, :allow], do: {:ok, event.tool_input, []}

  # A key it does not know is dropped, so a bad answer costs a heavy command no lease.
  defp runs_as_is({word, opts}, event) when word in [:pass, :allow] and is_list(opts) do
    if Keyword.keyword?(opts),
      do:
        {:ok, opts[:updated_input] || event.tool_input, Keyword.take(opts, [:additional_context])},
      else: :no
  end

  defp runs_as_is(_answer, _event), do: :no

  # A class is quoted as any word is, which leaves it as it is.
  defp sh_quote(word) when is_atom(word), do: Atom.to_string(word)
  defp sh_quote(word), do: "'" <> String.replace(word, "'", ~S('\'')) <> "'"

  @doc """
  The owner's answer for each lease whose holder is `{"run", key}`, by key, `key` the wrapper's
  `"<pid> <start time>"`: `:live` while that process runs, `:ended` once its pid is gone or another
  program's, `{:unknown, reason}` when `ps` cannot say. For the `Scheduler`'s `holders:`.

  On a host of this machine it reads `/proc` first (`proc`, F-442;
  `Holder.Process.proc_liveness/3`), which runs no program, so load cannot turn a gone pid, or
  a live one whose start it reads, into unknown. A pid not there is `:ended`, a start that is
  the recorded one `:live`; anything else is left to `ps`, so a start `/proc` does not give as
  `ps` does costs one `ps`, never a live run taken for ended. One `ps` answers for every pid
  left to it, within one bound (F-944). A pid no host of this kind gives is not asked of `ps`: it
  is unknown for itself alone, unless `/proc` told that it is gone (F-957).
  """
  @spec states(t, [String.t()]) :: %{String.t() => :live | :ended | {:unknown, term}}
  def states(%__MODULE__{} = runs, keys) do
    procs = for key <- keys, {:ok, proc} <- [process(key)], into: %{}, do: {key, proc}
    read = living(runs, procs |> Map.values() |> Enum.uniq())

    Map.new(keys, fn key ->
      case procs do
        %{^key => proc} -> {key, said(read[proc])}
        _ -> {key, {:unknown, {:bad_key, key}}}
      end
    end)
  end

  defp process(key) do
    with [pid, start] <- String.split(key, " ", parts: 2),
         {pid, ""} when pid > 0 <- Integer.parse(pid),
         start when start != "" <- Holder.Process.normal(start),
         do: {:ok, {pid, start}},
         else: (_ -> :bad)
  end

  defp living(runs, procs) do
    opts = [env: runs.env, ps: runs.ps, timeout: @ps_timeout]

    if is_binary(runs.proc),
      do: Holder.Process.running(runs.host, procs, [proc: runs.proc] ++ opts),
      else: Holder.Process.liveness(runs.host, procs, opts)
  end

  defp said(:live), do: :live
  defp said(gone) when gone in [:gone, :replaced], do: :ended
  defp said(:unknown), do: {:unknown, :ps}

  @doc """
  A wrapper's request, from its form fields: `{:ok, %{class, id, agent, holder, again, wait,
  timeout, first, place_key, as, host, pool, command, cwd, fetch, beside, data}}`, or `{:refused, {:bad, field}}`. The holder is `"<pid> <start
  time>"`, the start time with its runs of spaces made one. A pid over the largest that a host of
  `kind` gives (`Holder.Process.largest_pid/1`) is `{:bad, :pid}` (F-957). `kind` is this
  machine's by default, as the plug takes requests of its own machine only. `wait` is the wrapper's own wait in
  ms (its field in whole seconds, 1 to 99 999 999), or nil when it names none. `timeout` is its
  run timeout in ms (`--timeout`, F-734), of the same shape, or nil; the plug bounds it and
  fills in its default. `first` is the
  wall-clock ms of its first ask, which a `retry` line gave it (F-412), or nil. `place_key` is the
  key its `--place` names (F-451), or nil: at most 64 bytes of letters, digits, `_`, `.`, `:` and
  `-`, first a letter or digit, and only for a run on the plug's own host or the pool (F-653),
  else `{:bad, :place}`.
  `taken` is the kept place a `retry` line gave it (F-452), `%{at: ms, kept: n}` from its `at`
  and `kept` fields, both or neither and only with a place key, else `{:bad, :taken}`; or nil.
  `host` is the one
  its `--host` names (F-296), with the command (`cmd`), the wrapper's absolute directory
  (`cwd`) and the paths its `--fetch` names, one a line (`fetch`, F-304), relative to the
  worktree: an absolute one or one with `..` is `{:bad, :fetch}`. `pool` is true for a wrapper
  given `--pool` (F-388), which sends the same fields with no host; both is `{:bad, :pool}`.
  `beside` is the checkouts its `--beside` names, one a line (F-611), which `Jobs.run/6`
  checks and syncs beside the run's copy. `data` is its `--data` text (F-888), or nil: more than
  one line, or than 2 000 bytes, or no valid UTF-8, is `{:bad, :data}`. A run on the plug's own host fetches nothing and
  syncs no sibling, since its files are already there (`fetch`, `beside` and `data` nil); it sends its
  command and its directory only for class `landing` (F-315) or `light`, and each is nil when not
  sent. `as` is the light entry its `--as` names (F-894), nil for every other class: a light run
  without one, or another class with one, is `{:bad, :as}`. A light run names no host (`{:bad,
  :host}`) and no place (`{:bad, :place}`), since it never waits for one.

      iex> CodingAgentFramework.Runs.ask(%{"class" => "heavy", "id" => "toolu_1",
      ...>   "agent" => "fix-1", "pid" => "42", "start" => "Thu Nov 19  01:00:00 2026",
      ...>   "again" => "0"})
      {:ok, %{class: :heavy, id: "toolu_1", agent: "fix-1",
        holder: "42 Thu Nov 19 01:00:00 2026", again: false, wait: nil, timeout: nil, first: nil,
        place_key: nil,
        taken: nil, as: nil, host: nil, pool: false, command: nil, cwd: nil, fetch: nil, beside: nil,
        data: nil}}
  """
  @spec ask(map, {atom, atom}) :: {:ok, map} | {:refused, {:bad, atom}}
  def ask(fields, kind \\ :os.type()) do
    start = Holder.Process.normal(fields["start"] || "")
    largest = Holder.Process.largest_pid(kind)

    cond do
      fields["class"] not in Enum.map(@classes, &Atom.to_string/1) ->
        {:refused, {:bad, :class}}

      not (is_binary(fields["id"]) and fields["id"] =~ @id) ->
        {:refused, {:bad, :id}}

      not (is_binary(fields["agent"]) and fields["agent"] =~ @agent) ->
        {:refused, {:bad, :agent}}

      not match?({n, ""} when n in 1..largest//1, Integer.parse(fields["pid"] || "")) ->
        {:refused, {:bad, :pid}}

      start == "" ->
        {:refused, {:bad, :start}}

      not ((fields["wait"] || "") =~ ~r/\A([1-9][0-9]{0,7})?\z/) ->
        {:refused, {:bad, :wait}}

      not ((fields["timeout"] || "") =~ ~r/\A([1-9][0-9]{0,7})?\z/) ->
        {:refused, {:bad, :timeout}}

      not ((fields["first"] || "") =~ ~r/\A([1-9][0-9]{0,15})?\z/) ->
        {:refused, {:bad, :first}}

      not ((fields["place"] || "") == "" or fields["place"] =~ @place) ->
        {:refused, {:bad, :place}}

      # A run on the plug's own slot or the pool keeps a place (F-451, F-653); a run on a named
      # host carries none.
      fields["place"] not in [nil, ""] and fields["host"] not in [nil, ""] ->
        {:refused, {:bad, :place}}

      fields["class"] == "light" != fields["as"] not in [nil, ""] ->
        {:refused, {:bad, :as}}

      fields["class"] == "light" and fields["host"] not in [nil, ""] ->
        {:refused, {:bad, :host}}

      fields["class"] == "light" and fields["place"] not in [nil, ""] ->
        {:refused, {:bad, :place}}

      not taken_fields?(fields) ->
        {:refused, {:bad, :taken}}

      fields["pool"] not in [nil, "", "1"] or
          (fields["pool"] == "1" and fields["host"] not in [nil, ""]) ->
        {:refused, {:bad, :pool}}

      fields["host"] in [nil, ""] and fields["pool"] != "1" ->
        local(fields, start)

      not (is_binary(fields["cmd"]) and fields["cmd"] != "") ->
        {:refused, {:bad, :cmd}}

      not (is_binary(fields["cwd"]) and Path.type(fields["cwd"]) == :absolute) ->
        {:refused, {:bad, :cwd}}

      fetch_paths(fields["fetch"]) == :bad ->
        {:refused, {:bad, :fetch}}

      data(fields["data"]) == :bad ->
        {:refused, {:bad, :data}}

      true ->
        host = if fields["host"] != "", do: fields["host"]
        remote = %{host: host, pool: fields["pool"] == "1", command: fields["cmd"]}
        remote = Map.put(remote, :cwd, fields["cwd"])
        remote = Map.put(remote, :fetch, fetch_paths(fields["fetch"]))
        remote = Map.put(remote, :data, data(fields["data"]))
        # F-611: checked by `Jobs.run/6`, which knows the run's own copy, before any row.
        beside = String.split(fields["beside"] || "", "\n", trim: true)
        {:ok, Map.merge(asked(fields, start), Map.put(remote, :beside, beside))}
    end
  end

  # A run on the plug's own host sends its command and its directory only for a landing
  # (F-315); each is nil when not sent, and out of shape when sent wrong.
  defp local(fields, start) do
    {cmd, cwd} = {fields["cmd"], fields["cwd"]}

    cond do
      not ((cmd == nil and fields["class"] != "light") or (is_binary(cmd) and cmd != "")) ->
        {:refused, {:bad, :cmd}}

      not (cwd == nil or (is_binary(cwd) and Path.type(cwd) == :absolute)) ->
        {:refused, {:bad, :cwd}}

      true ->
        local = %{host: nil, pool: false, command: cmd, cwd: cwd, fetch: nil, beside: nil}
        {:ok, Map.merge(asked(fields, start), Map.put(local, :data, nil))}
    end
  end

  # The caller's own text (F-888), which the framework never reads.
  @doc false
  def data(field) when field in [nil, ""], do: nil

  def data(field) when is_binary(field) and byte_size(field) <= @data_max,
    do: if(String.valid?(field) and not (field =~ ~r/[\r\n]/), do: field, else: :bad)

  def data(_field), do: :bad

  # The paths `--fetch` names, one a line, relative to the worktree (F-304): none absolute, none
  # that leaves it, so a bad one refuses the run before anything runs.
  @doc false
  def fetch_paths(field) do
    paths = String.split(field || "", "\n", trim: true)

    # `Jobs.run/6`'s own rule: no `.` or `..` part.
    inside? =
      &(Path.type(&1) == :relative and Enum.all?(Path.split(&1), fn p -> p not in [".", ".."] end))

    if Enum.all?(paths, inside?),
      do: paths,
      else: :bad
  end

  defp asked(fields, start) do
    %{
      class: String.to_existing_atom(fields["class"]),
      id: fields["id"],
      agent: fields["agent"],
      holder: fields["pid"] <> " " <> start,
      again: fields["again"] == "1",
      wait:
        if(fields["wait"] in [nil, ""], do: nil, else: String.to_integer(fields["wait"]) * 1000),
      timeout: seconds_ms(fields["timeout"]),
      first: if(fields["first"] in [nil, ""], do: nil, else: String.to_integer(fields["first"])),
      place_key: if(fields["place"] in [nil, ""], do: nil, else: fields["place"]),
      taken: taken(fields),
      as: if(fields["as"] in [nil, ""], do: nil, else: fields["as"])
    }
  end

  defp seconds_ms(field) when field in [nil, ""], do: nil
  defp seconds_ms(field), do: String.to_integer(field) * 1000

  # F-452: a kept place's time and count, both or neither, and only with a place key.
  defp taken_fields?(fields) do
    case {fields["at"] || "", fields["kept"] || ""} do
      {"", ""} ->
        true

      {at, kept} ->
        fields["place"] not in [nil, ""] and at =~ ~r/\A[1-9][0-9]{0,15}\z/ and
          kept =~ ~r/\A[1-9][0-9]{0,2}\z/
    end
  end

  defp taken(%{"at" => at, "kept" => kept}) when at != "" and kept != "",
    do: %{at: String.to_integer(at), kept: String.to_integer(kept)}

  defp taken(_fields), do: nil
end
