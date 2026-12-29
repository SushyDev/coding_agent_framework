defmodule CodingAgentFramework.Runs.Remote do
  @moduledoc """
  A heavy command run on another host (F-296, `model/tla/RemoteRun.tla`): `Runs.Plug`'s path
  for a wrapper whose `--host` the app's list names for its command.

  The command runs as a job, `Jobs.run/6`, in a process of its own: the job's lease is that
  host's slot, its row the holder, and its copy the agent's own on that host (`where`'s
  project, and the agent's name as the copy's), synced from the agent's worktree before each
  run. It runs in the copy at the wrapper's directory relative to the worktree, as `sh -c
  <command>` there, with the host's environment. Nothing is fetched back but the paths the
  wrapper's `--fetch` names (F-304), relative to the worktree, which `Jobs.run/6` brings back
  once the end is read (its `fetch:`); the end line says how, `fetch done`, `fetch none` or
  `fetch not_fetched <why>`, and `ended unknown` means nothing came back. A run that changed
  other files of its copy has ` changed <n> <paths>` after it, or ` changed unknown` when the
  compare did not answer (F-894, `Runs.Changed`). The checkouts the
  wrapper's `--beside` names (F-611) go to the job as its `beside:`, synced beside its own tree
  before it. A run no agent asks
  for (the app's own, F-304) is placed by the wrapper's directory instead, when that is a
  folder the framework knows (`Runs.folder/2`), and refused `no_worktree` elsewhere.

  The answer is chunked, one line each:

    * `started on <host> (job <id>)` once the job's row reads it running, or at its end when it
      ended before a read found it so (F-871);
    * `o <line>` for each line of the job's log (its output and its errors, as one), read from
      an offset every `poll:` ms, and `p <text>` for text with no newline yet (at the end, or
      past 16 KiB);
    * a newline every `beat:` ms with nothing else to send, whose failed write is how a wrapper
      gone is found;
    * the end, only once the log was read to its end (`WholeStream`): `ended exit <code>`,
      `ended timeout <seconds>` (the host ended the job at its run timeout, F-734), `ended unknown <reason>`
      (`stopping` at a stop, below), or a
      refusal, `refused <reason> <time | ->`, when nothing ran.

  **Followed** (F-456, `model/tla/RunFollow.tla`). With the plug's `follow:` the run is a
  durable row in `Runs.Follow` from its first ask: queued, its job named, sent once started
  (and `followed` is streamed after `started`), and its end written as streamed. Then an end
  not known (a stop, an `ended unknown`) is streamed `follow`, never as the run's end: the
  wrapper reads the row, which the follow ends from the host's status file.

  **The host away.** Once the job started, a log read that fails is not yet an end: the reads
  go on, and only once they have failed for `away:` ms in a row (30 s by default) does the run
  end `ended unknown host_away`. Its process is ended then. A run not followed has its job
  canceled (below): the job may still run on the host, so its lease is released once `Jobs`
  reads its end there, never before (`NoRunUnleased`); a host away takes no new work
  meanwhile. A followed run keeps its job and its lease (F-562, `RunFollow.tla`'s `GiveUp`):
  its wrapper is told `follow`, and `Runs.Follow` reads the job's end from the host's status
  file once the host answers again, as after a restart. A pool run is never ended so (below).

  **A pool run** (F-388, `model/tla/RemotePlace.tla`'s `PoolSpec`, `Pool.tla`'s grant). For a
  pool entry the run's job asks the pool itself: `Jobs.run/6` with `lease: %{where: :pool,
  needs:, key:, class:, module:, units:}`, `run: "run-<ask id>"`, the job id `run-<ask id>-<n>`
  for its `n`th grant from 1, the entry's `db:`, the plug's `pool_timeout:` and `lease_read:`,
  and the wait left of the caller's as its `lease_wait:`. Its lease names the wrapper's place
  key, `place:` (F-653, `Schedule.tla`'s shape "Pool"): a wait that ends under it keeps the
  run's place, as a local run's does, and ends `refused caller_gone <time> place <key> until
  <time>`, the plug's own line. The next job's request under the key is a new id, so it takes
  the place by its module, class and key, as a local ask again does. The started line names the
  job's row says. The answers that ask again, as the next job, while the caller's wait lasts
  and the run holds no end (`Jobs.result/2`), each a line `note <job> <why>; asking the pool
  again` first:

    * `{:refused, {:placement, why}}` (`Refuse`: nothing was sent, the lease released);
    * `{:refused, {:start, :not_held}}` (F-1015, `PoolFence`): the start had no reply in time, and
      `Jobs` took the job's fence, so it never runs. A start that is not known asks nothing again;
    * `{:unknown, {:lost, fence}}` (`Regrant`: the lease lost, its job's row owed, its end the
      row's own, stale once a newer grant holds the run's fence);
    * `{:refused, {:turn_held, holder, until}}` (F-746), once `Jobs.await_turn/3` answers that
      the copy's turn is free, in a process of its own so the beats, a stop and a cancel go on.
      The note says `turn free`. A stop meanwhile tells the wrapper to ask again.

  **A lost job that comes back** (F-913, `model/tla/LostJob.tla`). The lost job may run on, and it
  keeps its lease. So while the new job is not sent, the lost one is read on its host at each
  tick, one read at a time. Read running or ended, it is the run's again: `Jobs.withdraw/2` takes
  the new request back, the stream says `note following <job> on <host> again`, the log goes on
  from where it stopped, and `Jobs.await/3` waits for its end and brings its files. Gone
  with no end, its row reads `lost`, and the run keeps its new request (F-920): it ends `lost`
  only when that is never sent. Once the new job is sent, the
  lost one is asked to stop, and the run never goes back to it.

  The job asks with `local:`, the wrapper's own holder (F-619): when the pool grants the
  workstation, a member too, `Jobs.run/6` answers `{:ok, %{local: lease}}` with nothing sent,
  and the stream ends `granted <lease id>`, as for a local run: the wrapper runs the command
  in its own worktree under that lease, with no ssh, copy or forwards.

  A job refused before its command ran on its host says so before its end line or its ask
  again (F-629, `RemotePlace.tla`'s `StatedEnd`): the stage that refused it (`ssh` for the
  host's find, `sync` for the copy's turn and sync, `setup` for a setup step, `start` for the
  start's own steps), the reason as the end line gives it, whether asking again unchanged may
  pass (`wait`) or not (`final`, `Jobs.refusal_class/1`), and up to five last lines of what
  that stage printed. A refused sync's end line names what cut it: `sync:lock`,
  `sync:status` (the rsync's), `sync:git_push`, `sync:git_reset` or `sync:timeout`. A refused
  setup step's word carries its status (F-647): `exit_<n>`, the step's own status, or
  `status_<n>`, the host side's when it ended with no verdict (255 is ssh's).

      note run-toolu_01-1 on host_b: setup failed (setup:app_alpha:exit_3); final
      note run-toolu_01-1 on host_b: | npm error 404 Not Found
      note run-toolu_01-1 on host_b: | caf-setup: failed 3
      refused setup:app_alpha:exit_3 -

  A copy's turn still held once the caller's wait runs out, or held for a run not of the pool,
  ends `refused turn_held - by <holder>`, then `until <time>` when a sync or setup side holds
  it or was cut there: the turn is free by that time (F-647).

  `{:unknown, {:held, fence}}` (an operator's hold of the host asked its work to end, F-465)
  ends the run `ended unknown lost held` (69), and it is not asked again.
  `{:refused, {:run_ended, job}}`, or a run that has its end before it asks again: the job that
  reached it is followed again, as above, so its log and files come too. When its host does not
  answer, the run ends as `Jobs.result/2` reads it, `ended unread <code> fetch not_fetched late`
  (69). Past the
  caller's wait it ends `refused pool_deadline -` (75) when nothing of the run may run, and
  `ended unknown lost` (69) once a job of it was lost, as does any refusal after that. When the
  run's last grants failed, the line goes on with the newest failure of each host, the newest
  first: `last a no_facts, b not found within <ms> ms`. A host that took longer than the
  `start_timeout:` is `not found` or `not started` within it (F-1015). Any other reason is its name
  in `Jobs.refused_by/1`, or `unknown`, and never what the host printed (F-891). It names four
  hosts at most, then `and <n> more`. When the `Scheduler` ends the wait, its line stays as it is,
  and `note <job> last <host> …` goes before it. A placement that every host would refuse ends the
  run at once, `refused <reason> -`. Its log
  reads that fail never end it at `away:` (F-387's new-1): it waits for `Jobs.run/6`'s answer,
  which comes once its host answers or its lease is lost.

  **The wrapper gone** (the agent's Ctrl-C, or Claude Code's own timeout; F-308) of a run not
  followed: the next write fails, and the run's process is ended the same way. Nobody reads the job's end any
  more, so the job is canceled (`Jobs.cancel/2`): a job not started yet never starts; one
  started is ended on its host, its group killed there, and its row reads `canceled` once it is
  read dead, which frees its slot. Its end is the row's once, whether the run's call or `Jobs`
  read it first.

  **A followed run's stream cut** (F-559, `RunFollow.tla`'s `Cut`). A wrapper told `followed`
  does not end when its stream is cut: it reads its run's row instead (`follow=run-<id>`). So
  a failed write to it ends the run's process with no cancel, as a stop does: the job runs on
  under its lease, and `Runs.Follow` reads its end from the host's status file once the stream
  detaches. The row's `cut` keeps why: the failed write's reason (`timeout` for the listener's
  write bound, `closed` for a wrapper gone), or `host_away`.

  **A followed run's cancel** (F-562, `RunFollow.tla`'s `Cancel`). A Ctrl-C reads the same as
  a cut here, so the wrapper traps it and asks `cancel=run-<id>` (`Runs.Plug`). Once the run's
  row holds the cancel, `Runs.Follow` sends a stream that still runs `{:caf_runs_cancel, from,
  ref}`: its process ends and its job is canceled, as for a wrapper gone, and it answers
  `{:caf_runs_canceled, ref}`. Its last line is `follow`, for a wrapper that still reads it
  because the run's owner asked the cancel (F-879). A run whose row holds a cancel sends no job.

  **Its forwards** (F-334). The job's `forwards:` are the matched entry's of the app's list
  (`Runs.forwards/2`, which the plug reads), never a field of the wrapper's: sockets of this
  machine the command on the host reaches through its variables, carried by the job's own ssh
  (`Jobs.Forwards`, `Copy.tla`'s forward). One that does not come up ends the run `refused
  forward_<reason> -` (`forward_no_listener` for a local socket nothing listens on), and a
  shape `Jobs` cannot read `refused bad_forwards -`; either way nothing ran. A run the plug
  takes on the workstation instead has no forwards: the socket is already there.

  **Its history** (F-369). The job's `history:` is the matched entry's key (`Runs.entry/2`), so
  `Jobs` writes the run's time on that host once the run's call reads its end.

  **At a stop** (F-354, `RemoteRun.tla`'s `Drain`). With the plug's `drain:`, the run is
  followed by `Runs.Drain` while it streams. A stop's drain ends the stream `ended unknown
  stopping` and ends the run's process with no cancel: the job runs on, its row owed and its
  slot held, as a restart leaves them, and the next start's `Jobs` settles the row from the
  host. A run whose job it never read started (F-359: still queued for its lease, or its copy
  still syncing) reads the job's row once its process is dead: a row `asked` or `interrupted`,
  or none, was never sent, and the stream ends `retry stopping <first> <left> <deadline>`
  (F-414, `Runs.Plug`'s line; before it `refused stopping -`, 75): the wrapper asks again once
  the node is back. Any other row, one not read, or a pool run one of whose jobs was lost and
  may still run, keeps `ended unknown stopping`. A drain gone or not yet started answers the
  run `retry stopping …` before anything is asked.

  **The `Scheduler` alone ended** (F-418, `RemoteRun.tla`'s `SchedulerEnds`). A crash of the
  `Scheduler` while the job waits for its lease ends that wait at once, refused
  `scheduler_ended` with its row `refused` and nothing sent, often before `rest_for_one` stops
  the drain after it. That is not the run's end either: the stream ends `retry scheduler_gone
  <first> <left> <deadline>`, as `Runs.Plug` answers a slot run, and the wrapper asks again
  (below). A `Scheduler` that ended before the request was queued is answered the same way
  (F-419): one already gone when asked (`no_scheduler`), or one gone during the request's call
  (`unknown exit`). The request is asked before anything is sent, and the ask again is a new
  job id. A grant the ended `Scheduler` may have written is held by this row, now `refused`,
  so it is released and never handed on. A pool run one of whose jobs was lost still ends
  `ended unknown lost`.

  **An unknown lease** (F-825, `RemoteRun.tla`'s `LeaseUnknown`). Any other unknown answer to
  the lease request, such as `store_busy` or a timeout, is answered the same way under its own
  word: `retry store_busy <first> <left> <deadline>`. The wrapper's wait is one clock over all
  its asks, as each ask again sends its first ask's time, so a run whose asks keep answering
  unknown still ends 75 at that wait, `caller_gone`.

  **Nothing sent** (F-874, `RemoteRun.tla`'s `JobsUnknown`). The run's process says when it is
  about to send its job (`Jobs.run/6`'s `:tell`). An unknown answer before that, such as a `Jobs`
  that did not answer, sent nothing and never will, so it is answered `retry <why> …` too, never
  `follow`: nothing would ever end that run but the follow's deadline. An ask again that finds a
  job of the run still `asked` is told `retry job_asked …`, until that job starts or ends.

  **A run that accepts a share says what it got** (F-1030). At its grant the stream has one `note`
  line, `<job> has the whole host <host>` or `<job> has a share of <host>: 4 cores, 2048 MiB per
  core`. A run with no share has none.

  **A wait says so** (F-874). Each `say:` ms (60 000) that the job has not started, the stream
  has one `note` line: the time waited from the run's first ask, and why: the queue has not read
  the request, the place it was read at, its grant's copy not ready, the copy's turn, or `Jobs`
  not answering. The wrapper prints it. It is no sign of a start and moves no bound. When a lease
  of the run's own lost job holds a unit the request waits for (`Scheduler.view/2`), the line ends
  with `; the run's own lost job <job> on <host> holds <unit>` (F-913). While a pool host is
  kept for a whole run (F-969), both runs' lines say so, by the reason of the queue's last pass
  (`Scheduler.said/3`): `; <host> full: takes no new run until this one starts` in that run's, and
  `; <host> kept for <request>, which needs the whole host` in the line of one kept off it.

  **Asked again** (F-414, `RemoteRun.tla`'s `Reask`). Each ask reads the run's rows first
  (`Jobs.of_run/2`). With none, its job is the first. With every row `interrupted` or `refused`
  (nothing of the run was sent), it is a new job of the run, the next `n`: `run-<ask id>-<n>`,
  and for a run on a named host `run: "run-<ask id>"` beside it. Never the interrupted job's id
  again: the `Scheduler` answers an id's lease from its ledger, released or not, so a grant
  that came as the old call died would be handed back after its release. The job's lease
  request carries the plug's `first` (`Jobs.run/6`'s `:first`), so it keeps its first ask's
  place. A run with a job sent, or one still asked by a live call, starts nothing: the answer
  is the run's end as `Jobs.result/2` reads it, `ended unread <code> fetch not_fetched late`,
  or `ended unknown job_exists` while it has none. None of the job's log came with that end,
  so the wrapper exits 69 and says the code (F-759, `RemoteRun.tla`'s `LateCode`).

  **An id used again** (F-745, F-759, `RemoteRun.tla`'s `Reuse`). Each job's row keeps its
  caller (`Jobs.run/6`'s `caller:`), the asking wrapper's pid and start time. Only an ask again
  (the wrapper's `again=1`) whose rows name that same caller is answered as above. A first ask
  whose run already has rows, or an ask again whose rows name another caller, comes from a
  caller that chose an id another run used: it ends `refused run_exists -` (75), and nothing
  runs. Rows written before F-759 name no caller: an ask again over them is refused the same
  way while none of the run's jobs was sent, and ends `ended unknown no_caller` (69) once one
  was, so another run's end is never handed on.

  **One run per copy** (F-308, F-923): the run asks `Jobs` with `numbered: true`, so on its host
  it takes a numbered copy that no other run has, and keeps it until it ends. Two runs of one
  worktree go side by side in two copies. A job of the same run that finds an older one of it
  not yet read ended is refused `refused copy_busy -`: never run beside it in one `_build`.
  """

  import Plug.Conn

  alias CodingAgentFramework.{Copies, Jobs, Runs, Scheduler}
  alias CodingAgentFramework.Runs.{Changed, Drain, Follow}

  @away 30_000
  @poll 1_000
  @say 60_000
  @read 5_000
  @max 16_384
  # How long a stop waits for a killed run's process to read dead before its row is read.
  @dead 1_000
  @started ~w(running exited timedout canceled lost)
  # The agent's command, in its directory of the copy.
  @in_dir ~S(cd -- "$1" && eval "$2")

  @doc "How long, in ms, a started run's log reads may fail in a row before it ends: 30 000."
  @spec away() :: pos_integer
  def away, do: @away

  @doc "How often, in ms, a run's log is read: 1 000, one ssh connection each."
  @spec poll() :: pos_integer
  def poll, do: @poll

  @doc "How often, in ms, a run whose job has not started says why it waits: 60 000."
  @spec say() :: pos_integer
  def say, do: @say

  @doc """
  Runs `ask` (`Runs.ask/1`'s, with a host) on its host under `units`, writing its lines to `out`
  by `opts.write`: a function of `out` and a text that answers `{:ok, out}`, or `{:error, why}`
  once nobody reads. Without one `out` is a conn with a chunked response. With `log: false` no line of
  the job's log is read or written: `Runs.Elsewhere` copies it. The other `opts` are
  `Runs.Plug`'s. Answers the last `out`. `fallback`, a function of `out` or nil, takes the run on
  when its placement is refused `host_away` and `Jobs` has no
  row for it, so nothing was sent (F-304, `RemotePlace.tla`): never once the job may have
  started.
  """
  @spec run(out, map, map, map, (out -> out) | nil) :: out when out: term
  def run(out, opts, ask, units, fallback \\ nil) do
    to = %{out: out, write: Map.get(opts, :write, &chunk/2)}

    with {:jobs, jobs} when jobs != nil <- {:jobs, opts.jobs.()},
         {:ok, place} <- ask.place,
         {:ok, dir} <- inside(place.worktree, ask.cwd),
         :ok <- fetch_inside(place.worktree, ask),
         {:ok, drain, ref} <- follow(Map.get(opts, :drain)) do
      run = "run-" <> ask.id
      where = %{host: ask.host, project: place.project, name: place.name}
      argv = ["/bin/sh", "-c", @in_dir, "caf-run", dir, ask.command]
      lease = %{class: Runs.Plug.queue_class(ask.class), module: ask.agent, units: units}

      run_opts = [
        fetch: Map.get(ask, :fetch) || [],
        alone: true,
        numbered: true,
        first: ask[:first]
      ]

      run_opts = run_opts ++ [forwards: Map.get(ask, :forwards, []), history: ask[:history]]
      run_opts = run_opts ++ [beside: Map.get(ask, :beside) || [], caller: ask.holder]
      job = %{where: where, worktree: place.worktree, argv: argv, lease: lease, opts: run_opts}

      st = Map.merge(to, %{jobs: jobs, id: run, run: run, host: ask.host, job: job, pool: nil})
      st = Map.merge(st, %{beat: now() + opts.beat, fallback: fallback, drain: drain, ref: ref})
      st = Map.merge(st, %{deadline: now() + ask.wait, wait: ask.wait, ask: ask})
      st = Map.merge(st, %{follow: follower(opts), timeout: run_timeout(ask, opts)})
      # F-874: the job's row as last read while it waits, and when the next line says why.
      st = Map.merge(st, %{row: nil, say: now() + Map.get(opts, :say, @say)})
      # F-913: where a read of the lost job's host answers, and the process of the last one.
      st = Map.merge(st, %{lost_reads: Process.alias(), reading: nil})

      case next(st) do
        {:ok, n} ->
          case register(st, ask, opts) do
            {:ok, st} ->
              st = begin(st, ask, n, opts)
              out = loop(st, opts)
              leave(st)
              out

            # The row is another wrapper's: this one never attached to it.
            {:refused, why} ->
              unfollow(st)
              last(to, "refused #{Runs.Plug.word(why)} -")
          end

        {:end, line} ->
          leave(st)
          last(to, line)
      end
    else
      {:jobs, nil} -> last(to, "unknown no_jobs")
      {:drain, :stopping} -> last(to, Runs.Plug.retry(:stopping, ask))
      {:refused, why} -> last(to, "refused #{Runs.Plug.word(why)} -")
    end
  end

  # The run's `n`th job: a pool run's is `run-<ask id>-<n>`; a run on a named host's first is
  # `run-<ask id>`, and a later one `run-<ask id>-<n>` of run `run-<ask id>` (F-414).
  defp begin(st, ask, n, opts) do
    case ask[:pool] do
      %{} = pool ->
        send_job(
          %{st | pool: Map.merge(pool, %{run: st.run, n: n, lost: nil, back: nil, last: []})},
          opts
        )

      _ when n == 1 ->
        send_job(st, opts)

      _ ->
        job = %{st.job | opts: [run: st.run] ++ st.job.opts}
        send_job(%{st | id: "#{st.run}-#{n}", job: job}, opts)
    end
  end

  # F-414, `RemoteRun.tla`'s `Reask`: an ask again after a stop (its wrapper told `retry`) is a
  # new job of the same run, the next `n`, never the interrupted job's id again: the
  # `Scheduler` answers an id's lease from its ledger, released or not. It is asked only while
  # no job of the run was sent, each row `interrupted` or `refused`; a run with a job sent, or
  # one still `asked` by a call that lives, is never started again: it ends with the run's end,
  # as F-371 reads it, or `ended unknown job_exists` while it has none. A first ask has no rows.
  #
  # F-745, `RemoteRun.tla`'s `Reuse`: a first ask (`again=0`) whose run already has rows is a
  # caller that chose an id another run used. That run's end is not this caller's: answered
  # it, a wrapper whose job never started exited with the older run's code. It is refused
  # `run_exists`, and nothing runs.
  #
  # F-759, `RemoteRun.tla`'s `CallerUnchecked` and `LegacyTrusted`: an ask again is the run's
  # only when its rows name this wrapper as their caller (its pid and start time); rows of
  # another caller are refused the same way. A row written before F-759 names none, so nothing
  # says whose the run is: while none of its jobs was sent it is refused, and nothing runs;
  # once one was, its end is never handed on, and it ends `ended unknown no_caller` (69).
  defp next(st) do
    case Jobs.of_run(st.jobs, st.run) do
      [] ->
        {:ok, 1}

      [_ | _] = rows ->
        unsent = Enum.all?(rows, &(&1.state in ~w(interrupted refused)))

        case {caller(rows, st.ask), unsent} do
          {:other, _} -> {:end, "refused run_exists -"}
          {:none, true} -> {:end, "refused run_exists -"}
          {:none, false} -> {:end, "ended unknown no_caller"}
          {:own, true} -> {:ok, Enum.max(Enum.map(rows, &nth(st.run, &1.id))) + 1}
          {:own, false} -> {:end, sent(st, rows)}
        end

      {:unknown, why} ->
        {:end, "unknown #{Runs.Plug.word(why)}"}
    end
  end

  # F-874: a job still `asked` sent nothing yet, and its row may trail its process's end in a busy
  # `Jobs`: followed, a run with nothing sent would wait for an end nothing brings.
  defp sent(st, rows) do
    if Enum.all?(rows, &(&1.state in ~w(asked interrupted refused))),
      do: Runs.Plug.retry(:job_asked, st.ask),
      else: end_line(st, st.run, exists(st))
  end

  # Whose a run's rows are, for this ask: a first ask's never (F-745).
  defp caller(_rows, %{again: false}), do: :other

  defp caller(rows, ask) do
    case rows |> Enum.map(& &1.caller) |> Enum.uniq() do
      [holder] when holder == ask.holder -> :own
      callers -> if nil in callers, do: :none, else: :other
    end
  end

  defp nth(run, run), do: 1

  defp nth(run, id) do
    case Integer.parse(String.replace_prefix(id, run <> "-", "")) do
      {n, ""} -> n
      _ -> 1
    end
  end

  # The run's job, in a process of its own. A pool run's is the run's `n`th grant (F-388): job
  # `run-<ask id>-<n>` of run `run-<ask id>`, asked of the pool with the wait left of the
  # caller's.
  defp send_job(st, opts) do
    %{where: where, worktree: worktree, argv: argv, lease: lease} = st.job

    {id, where, run_opts} =
      case st.pool do
        nil ->
          {st.id, where, [timeout: st.timeout, lease: lease, lease_wait: st.wait]}

        pool ->
          lease = Map.merge(lease, %{where: :pool, needs: pool.needs, key: pool.key})
          # F-653: the wrapper's place key, so a wait that ends keeps its place as a local one
          # does, and the next job's request under the key takes it.
          lease = Map.put(lease, :place, st.ask[:place_key])
          # F-894: a light run never waits for a host.
          lease = Map.put(lease, :now, st.ask.class == :light)
          left = max(st.deadline - now(), 1)
          more = [timeout: st.timeout, lease: lease, lease_wait: left, run: pool.run, db: pool.db]

          # F-619: a grant on the workstation is held as the wrapper's local run is. A wrapper on another
          # host names its own (F-891).
          more = [local: st.ask[:local] || {"run", st.ask.holder}] ++ more
          read = Map.get(opts, :lease_read)
          more = if read, do: [lease_read: read] ++ more, else: more
          {"#{pool.run}-#{pool.n}", Map.delete(where, :host), more}
      end

    me = self()
    # F-874: the run's process says that its request was queued, and when it is about to send.
    tell = fn what -> send(me, {:caf_runs_job, id, what}) end
    bounds = [start_timeout: opts.start_timeout] ++ opts.sync
    run_opts = [tell: tell] ++ run_opts ++ bounds ++ st.job.opts
    spec = %{where: where, worktree: worktree, argv: argv, opts: run_opts}
    kept = if st.follow, do: Follow.job(st.follow, st.run, id, spec)

    # Linked, so a crash of either ends both; every other end of this request ends it too.
    pid =
      spawn_link(fn ->
        # F-879, `KeptCancel.tla`'s `NoStartOnceKept`: a canceled run's job is never sent.
        answer =
          if kept == {:refused, :canceled},
            do: kept,
            else: Jobs.run(st.jobs, id, where, worktree, argv, run_opts)

        send(me, {:remote, id, answer})
      end)

    st = Map.merge(st, %{sending: false, queued: nil, row: nil})
    Map.merge(st, %{id: id, pid: pid, offset: 0, rest: "", started: false, failing: nil})
  end

  defp inside(worktree, cwd) do
    {wt, cwd} = {Path.expand(worktree), Path.expand(cwd)}

    cond do
      cwd == wt -> {:ok, "."}
      String.starts_with?(cwd, wt <> "/") -> {:ok, Path.relative_to(cwd, wt)}
      true -> {:refused, :outside}
    end
  end

  # Before anything runs only: a wrapper that asks again may have a job, whose fetch looks itself.
  defp fetch_inside(_worktree, %{again: true}), do: :ok

  defp fetch_inside(worktree, ask) do
    if Copies.outside(worktree, Map.get(ask, :fetch) || []) == [],
      do: :ok,
      else: {:refused, :bad_fetch}
  end

  # The stop's drain follows the run while it streams (F-354): an app with no drain follows
  # none, and one whose drain is gone or not yet started runs nothing: its wrapper is told to ask
  # again (F-414), as the node is stopping or starting.
  defp follow(nil), do: {:ok, nil, nil}

  defp follow(drain) do
    drain = drain.()

    case Drain.follow(drain) do
      {:ok, ref} -> {:ok, drain, ref}
      {:refused, :stopping} -> {:drain, :stopping}
    end
  end

  # The stream ended by itself: the drain stops following it, and a stop it sent meanwhile is
  # dropped, since the drain takes the leave as that answer.
  defp leave(st) do
    if st.follow, do: Follow.detach(st.follow, st.run)
    # A read of the lost job's host still under way answers nobody from here.
    Process.unalias(st.lost_reads)
    untold()
    unfollow(st)
  end

  # What a job's process told after its answer was no longer read: this process serves the
  # listener's next request.
  defp untold do
    receive do
      {:caf_runs_job, _id, _what} -> untold()
      {:caf_runs_lost, _id, _read} -> untold()
      # The answer of a request withdrawn just before it answered.
      {:remote, _id, _answer} -> untold()
      # Sent before the detach, to a stream that had ended by itself.
      {:caf_runs_cancel, _from, _ref} -> untold()
    after
      0 -> :ok
    end
  end

  defp unfollow(%{ref: nil}), do: :ok

  defp unfollow(%{drain: drain, ref: ref}) do
    Drain.leave(drain, ref)

    receive do
      {:caf_runs_stop, ^ref, _from} -> :ok
    after
      0 -> :ok
    end
  end

  defp loop(st, opts) do
    receive do
      {:remote, id, answer} when id == st.id ->
        finish(st, opts, answer)

      # Told before the answer by the same process, so read before it.
      {:caf_runs_job, id, what} ->
        loop(if(id == st.id, do: job_told(st, what), else: st), opts)

      {:caf_runs_lost, id, read} ->
        lost_read(st, opts, id, read)

      # A stop (F-354): the run's process ends with no cancel, so the job runs on, its row owed
      # and its slot held, as a restart leaves them; the wrapper reads its end unknown, or that
      # nothing ran when its job was never sent (F-359).
      {:caf_runs_stop, ref, from} when ref == st.ref ->
        out = done(st, stopped(st))
        send(from, {:caf_runs_stopped, ref})
        out

      # F-562: the run's row holds its cancel. Its wrapper is gone, or, when the owner asked it
      # (F-879), still reads: told `follow`, it ends as the row does.
      {:caf_runs_cancel, from, ref} ->
        stop(st)
        send(from, {:caf_runs_canceled, ref})
        last(st, "follow")
    after
      opts.poll ->
        case tick(st, opts) do
          {:ok, st} ->
            loop(st, opts)

          {:away, st} ->
            cut(Map.put(st, :why, :host_away))
            done(st, "ended unknown host_away")

          {:gone, st} ->
            cut(st)
            st.out
        end
    end
  end

  defp tick(st, opts) do
    with {:ok, st} <- start(st),
         {:ok, st} <- away(read(read_lost(st), opts)),
         {:ok, st} <- say(st, opts),
         do: beat(st, opts)
  end

  defp job_told(st, :sending), do: %{st | sending: true}
  defp job_told(st, {:queued, queued}), do: %{st | queued: queued}

  # F-1030: a run that accepts a share hears what it got. A wrapper that is gone is found by the
  # next beat.
  defp job_told(st, {:granted, lease}) do
    case Scheduler.Pool.got(lease) do
      nil -> st
      got -> st |> send_text("note #{st.id} #{got}\n") |> elem(1)
    end
  end

  # F-874: a run whose job has not started says how long it waited and why, each `say:` ms.
  defp say(%{started: true} = st, _opts), do: {:ok, st}

  defp say(st, opts) do
    if now() >= st.say do
      st = %{st | say: now() + Map.get(opts, :say, @say)}
      waited = div(st.ask.total - (st.deadline - now()), 1000)

      send_text(
        st,
        "note #{st.id} waited #{waited} s: #{waits(st)}#{kept(st, opts)}#{own_lease(st, opts)}\n"
      )
    else
      {:ok, st}
    end
  end

  defp waits(%{turn_wait: true}), do: "its copy's turn is another run's"
  defp waits(%{row: {:unknown, _}}), do: "Jobs does not answer"

  defp waits(%{row: {:ok, %{lease: lease}}}) when lease != nil,
    do: "it has its lease, and its copy is not ready"

  defp waits(%{queued: nil}), do: "the queue has not read its request"

  defp waits(%{queued: %{position: n} = queued}),
    do: "the queue read its request at position #{n}#{Runs.Plug.why_queued(queued[:barred])}"

  # F-969: a host is kept for a whole run, this one or another. F-1030: or for a run that has no
  # other, or this one waits for its share there. The queue's last pass worked the
  # reason out, so this reads no table. An answer that did not come says nothing.
  defp kept(%{pool: %{}, queued: %{}} = st, opts) do
    with scheduler when scheduler != nil <- opts.scheduler.(),
         {:ok, {:members, whys}} <- Scheduler.said(scheduler, "job:" <> st.id),
         [_ | _] = kept <- Enum.filter(whys, &kept?/1) do
      "; " <> Scheduler.Pool.line(kept)
    else
      _ -> ""
    end
  end

  defp kept(_st, _opts), do: ""

  defp kept?({_host, why}),
    do: match?({:full, _}, why) or match?({:kept, _id}, why) or why in [:needed, :last]

  # F-913, `LostJob.tla`'s `Say`: the run's own lost job holds a unit its request waits for, which
  # nobody else will give back, so the line names it. A read with no answer says nothing.
  defp own_lease(%{pool: %{back: %{id: lost, host: host}}} = st, opts) do
    with scheduler when scheduler != nil <- opts.scheduler.(),
         {:ok, view} <- Scheduler.view(scheduler, owner: st.ask.agent, limit: 200),
         %{why: {:full, keys}} <- Enum.find(view.waiting, &(&1.id == "job:" <> st.id)),
         %{units: units} <- Enum.find(view.leases, &(&1.request == "job:" <> lost)),
         [_ | _] = own <- Enum.filter(resources(keys), &is_map_key(units, &1)) do
      "; the run's own lost job #{lost} on #{host} holds " <> Enum.join(own, ", ")
    else
      _ -> ""
    end
  end

  defp own_lease(_st, _opts), do: ""

  # The resource of a share, such as `{:long, r}`, is `r`.
  defp resources(keys), do: keys |> Enum.map(&resource/1) |> Enum.uniq()

  defp resource({_share, r}), do: r
  defp resource(r), do: r

  # A pool run's host away does not end it (F-387's new-1, `RemotePlace.tla`'s `Regrant`): its
  # reads go on, and `Jobs.run/6` answers once the host answers or its lease is lost.
  defp away({:away, %{pool: %{}} = st}), do: {:ok, st}
  defp away(read), do: read

  # The job's row says when it started; its log is read only from then.
  defp start(%{started: true} = st), do: {:ok, st}

  defp start(st) do
    case Jobs.row(st.jobs, st.id) do
      # A pool job's host is its grant's, on its row (F-388).
      {:ok, %{state: state} = row} when state in @started ->
        host = if st.pool, do: row.host, else: st.host
        if st.follow, do: Follow.sent(st.follow, st.run, st.id, row.lease)
        # F-456: a wrapper told `followed` reads its run's row once its stream is cut.
        followed = if st.follow, do: "followed\n", else: ""
        text = "started on #{host} (job #{st.id})\n" <> followed
        send_text(%{st | started: true, host: host}, text)

      row ->
        {:ok, %{st | row: row}}
    end
  end

  # As much of the log as there is now; a failed read counts toward the away bound.
  defp read(%{started: false} = st, _opts), do: {:ok, st}
  # F-891: the caller reads the log itself.
  defp read(st, %{log: false}), do: {:ok, st}

  defp read(st, opts) do
    case Jobs.log(st.jobs, st.id, st.offset, timeout: @read, max: @max) do
      {:ok, %{text: text, next: next}} ->
        with {:ok, st} <- lines(%{st | offset: next, failing: nil}, text) do
          if byte_size(text) == @max, do: read(st, opts), else: {:ok, st}
        end

      _failed ->
        failing = st.failing || now()
        st = %{st | failing: failing}
        if now() - failing >= opts.away, do: {:away, st}, else: {:ok, st}
    end
  end

  defp beat(st, opts) do
    if now() >= st.beat, do: send_text(st, "\n", opts), else: {:ok, st}
  end

  # Whole lines go as they come; text with no newline waits for the rest, up to 16 KiB.
  defp lines(st, text) do
    parts = String.split(st.rest <> text, "\n")
    {done, [rest]} = Enum.split(parts, -1)
    out = Enum.map_join(done, "", &("o " <> &1 <> "\n"))

    {out, rest} =
      if byte_size(rest) > @max, do: {out <> "p " <> rest <> "\n", ""}, else: {out, rest}

    st = %{st | rest: rest}
    if out == "", do: {:ok, st}, else: send_text(st, out)
  end

  defp send_text(st, text, opts \\ nil) do
    case st.write.(st.out, text) do
      {:ok, out} -> {:ok, %{st | out: out, beat: next_beat(st, opts)}}
      # F-562: why the write failed is kept on the run's row (`cut/1`).
      {:error, why} -> {:gone, Map.put(st, :why, why)}
    end
  end

  defp next_beat(st, nil), do: st.beat
  defp next_beat(_st, opts), do: now() + opts.beat

  # The run answered. Its code goes only once the log is read to its end: the job's group was
  # ended before its end was read, so nothing writes the log after.
  defp finish(st, opts, answer) do
    Process.unlink(st.pid)
    st = said(st, answer)
    pool = st.pool

    case answer do
      # F-879: the run's row holds its cancel, so no job was sent.
      {:refused, :canceled} ->
        done(st, "ended unknown canceled")

      # F-619, `Pool.tla`'s `GrantWs`: the pool granted the workstation, under the wrapper's own
      # holder. Nothing was sent; the wrapper runs the command here, as a local run.
      {:ok, %{local: lease}} when pool != nil ->
        local(st, lease)

      # F-874, `RemoteRun.tla`'s `JobsUnknown`: its process never came to send its job, and it
      # has ended, so nothing of this job was sent or will be. A job lost before it may still run.
      {:unknown, _why} when not st.sending and pool != nil and pool.lost != nil ->
        done(st, "ended unknown lost")

      {:unknown, why} when not st.sending ->
        done(st, Runs.Plug.retry(why, st.ask))

      # A pool run (F-388, `RemotePlace.tla`'s `Refuse` and `Regrant`): a placement refused after
      # the grant sent nothing, and a lost lease leaves its job to its row; either asks again.
      # One that every host would refuse ends the run (F-891, `Pool.tla`'s `RefusedIsLast`).
      {:refused, {:placement, why} = refused} when pool != nil ->
        asks = "placement #{Runs.Plug.word(why)}"

        case Jobs.refused_by(refused) do
          {:run, _name} when pool.lost != nil -> done(st, "ended unknown lost")
          {:run, name} -> done(st, "refused #{name} -")
          {:host, _name} -> again(st, opts, asks, late("not found", opts))
          {:pair, name} -> again(st, opts, asks, Atom.to_string(name))
        end

      # F-1015, its `PoolFence`: the job's fence is taken, so it never runs. A start that is not
      # known answers `{:unknown, _}`, which ends the run below.
      {:refused, {:start, :not_held}} when pool != nil ->
        again(st, opts, "start not_held", late("not started", opts))

      {:unknown, {:lost, _}} when pool != nil ->
        again(st, opts, :lost)

      # F-913: the host answered a read, and was gone again before the job was waited for.
      :unreached ->
        if match?({:ok, %{}}, Jobs.result(st.jobs, pool.run)),
          do: result(st),
          else: again(st, opts, :lost)

      # F-465: an operator's hold ended the job on its host; the run is not asked again.
      {:unknown, {:held, _}} ->
        last(st, "ended unknown lost held")

      {:refused, {:run_ended, _}} when pool != nil ->
        run_ended(st, opts)

      # Once a job of the run may still run, nothing refused now says that nothing ran.
      {:refused, _} when pool != nil and pool.lost != nil ->
        done(st, "ended unknown lost")

      # F-894, `RemotePlace.tla`'s `Here`: no host takes the light run now, or the granted one's
      # copy is another run's. No job of it was sent (the clause above), so it runs here.
      {:refused, {:lease, {{:no_member, whys}, _at}}} when st.ask.class == :light ->
        here(st, whys)

      {:refused, {:turn_held, _holder, _until}} when st.ask.class == :light ->
        here(st, [{host(st), :busy}])

      # F-746: a pool run whose copy's turn is held waits for its release within the caller's
      # wait, then asks the pool again; once the wait runs out, it is refused naming the holder.
      {:refused, {:turn_held, _holder, _until} = why} when pool != nil ->
        await_turn(st, opts, why)

      {:turn_free, _why} ->
        again(Map.delete(st, :turn_wait), opts, "turn free")

      {:turn_held, why} ->
        done(st, "refused turn_held -" <> held(why))

      {:ok, %{exit: code} = e} ->
        drained(st, opts, "ended exit #{code}#{fetched(e)}#{changed(e)}")

      {:unknown, {:timeout, e}} ->
        drained(st, opts, "ended timeout #{seconds(st.timeout)}#{fetched(e)}#{changed(e)}")

      {:unknown, :dropped} ->
        done(st, "ended unknown dropped")

      {:unknown, why} ->
        drained(st, opts, "ended unknown #{Runs.Plug.word(why)}")

      # F-418, `RemoteRun.tla`'s `SchedulerEnds`: the `Scheduler` ended while the job waited for
      # its lease, before any drain came (`rest_for_one` stops the drain after it). Nothing was
      # sent and the row is `refused`, so the wrapper is told to ask again, as a slot run is.
      {:refused, {:lease, {:scheduler_ended, _at}}} ->
        done(st, Runs.Plug.retry(:scheduler_gone, st.ask))

      # F-419: the `Scheduler` ended before the request was queued. It was already gone when
      # asked (`no_scheduler`: `Jobs` holds its pid until `rest_for_one` restarts `Jobs`), or it
      # ended during the request's call (`{:unknown, {:exit, _}}`). Both come from the lease
      # request, so nothing was sent. The unknown one may hold a grant written as it ended, but
      # the grant's holder is this row, now `refused`, so it is released at the holder check,
      # and the ask again is a new job id, never handed that grant.
      {:refused, {:lease, {:no_scheduler, _at}}} ->
        done(st, Runs.Plug.retry(:scheduler_gone, st.ask))

      {:refused, {:lease, {{:unknown, {:exit, _}}, _at}}} ->
        done(st, Runs.Plug.retry(:scheduler_gone, st.ask))

      # F-825, `RemoteRun.tla`'s `LeaseUnknown`: any other unknown answer to the lease request
      # (a busy store, a timeout) came before anything was sent, so the wrapper asks again
      # under its real reason, as F-419's do. A busy store wrote no grant; one written late
      # after a timeout is held by this row, now `refused`, so the holder check releases it.
      {:refused, {:lease, {{:unknown, why}, _at}}} ->
        done(st, Runs.Plug.retry(why, st.ask))

      # F-653: a pool run's wait ended under its place key, which the `Scheduler` kept.
      {:refused, {:lease, {reason, at, %{place: _, until: _} = kept}}} ->
        st |> say_last(reason) |> done(Runs.Plug.kept(reason, at, kept))

      {:refused, {:lease, {reason, at}}} ->
        st |> say_last(reason) |> done(Runs.Plug.refused(reason, at))

      {:refused, {:job_exists, _}} ->
        done(st, "ended unknown job_exists")

      {:refused, {:host_away, _} = why} ->
        away(st, why)

      # F-334: a forward that did not come up, or forwards out of shape; nothing ran.
      {:refused, {:forward, why}} ->
        done(st, "refused forward_#{Runs.Plug.word(why)} -")

      {:refused, {:bad, :forwards}} ->
        done(st, "refused bad_forwards -")

      # F-611: a sibling out of shape, or one whose take or sync was refused; nothing ran. The
      # reason is one word, so the wrapper prints it whole.
      {:refused, {:bad_beside, _path, why}} ->
        done(st, "refused bad_beside:#{why} -")

      {:refused, {:beside, name, why}} ->
        done(st, "refused beside:#{name}:#{beside_word(why)} -")

      # F-617: a setup step that failed (`exit`), found no key file (`no_key`), missed the lock
      # (`lock`) or was cut (`timeout`, …); nothing of the job ran.
      {:refused, {:setup, tree, why}} ->
        done(st, "refused setup:#{tree}:#{step_word(why)} -")

      # F-647: the copy's turn is another run's; the words after `-` say whose and, when known,
      # by when it is free, so the caller knows when to ask again.
      {:refused, {:turn_held, _holder, _until} = why} ->
        done(st, "refused turn_held -" <> held(why))

      # F-629: a sync says what cut it, as a setup does.
      {:refused, {:sync, why}} ->
        done(st, "refused sync:#{sync_word(why)} -")

      {:refused, why} ->
        done(st, "refused #{Runs.Plug.word(why)} -")
    end
  end

  # F-629, `RemotePlace.tla`'s `StatedEnd`: a pool job that ends before its command ran on its
  # host says so before its end line or its ask again: the stage, the host, the reason and its
  # class, then the last lines of what that stage printed, `note <job> on <host>: | <line>`. A
  # refusal of the lease itself names no host and is the end line's alone. An entry that names
  # its hosts says its own `<host> away; running on <next>` line instead.
  defp said(%{pool: nil} = st, _answer), do: st

  defp said(st, {:refused, why}) do
    case stage(why) do
      nil ->
        st

      stage ->
        on = "note #{st.id} on #{host(st)}: "
        tail = Enum.map_join(tail(why), "", &(on <> "| " <> &1 <> "\n"))
        class = Jobs.refusal_class(why)

        case send_text(st, on <> "#{stage} failed (#{reason(why)}); #{class}\n" <> tail) do
          {:ok, st} -> st
          {:gone, st} -> st
        end
    end
  end

  defp said(st, _answer), do: st

  # The stage of `Jobs.run/6` that refused it: the host's find over ssh, the copy's turn and
  # sync, its setup steps, or the start's own steps (the job's folder, database, fence,
  # forwards and hold). Every other refusal came before a grant or a row (the lease, a shape).
  @sync ~w(sync turn_held cut turn git git_config index rm no_program bad_tree)a
  @start ~w(fence start host forward)a

  defp stage({:placement, :host_away}), do: "ssh"
  defp stage({:placement, {:unknown, _}}), do: "ssh"
  defp stage({:placement, _}), do: "placement"
  defp stage({:beside, _, _}), do: "sync"
  defp stage({:setup, _, _}), do: "setup"
  defp stage({:db, {:no_files, _}}), do: nil
  defp stage({:db, _}), do: "start"
  defp stage(why) when is_tuple(why) and elem(why, 0) in @sync, do: "sync"
  defp stage(why) when is_tuple(why) and elem(why, 0) in @start, do: "start"
  defp stage(_lease_or_shape), do: nil

  # The reason as the end line gives it, or `placement:<why>` for one asked again.
  defp reason({:placement, why}), do: "placement:" <> Runs.Plug.word(why)
  defp reason({:setup, tree, why}), do: "setup:#{tree}:#{step_word(why)}"
  defp reason({:turn_held, _holder, _until} = why), do: "turn_held" <> held(why)
  defp reason({:beside, name, why}), do: "beside:#{name}:#{beside_word(why)}"
  defp reason({:sync, why}), do: "sync:#{sync_word(why)}"
  defp reason(why), do: Runs.Plug.word(why)

  # A pool job's host is its grant's, on its row; a placement's find has no other.
  defp host(st) do
    case Jobs.row(st.jobs, st.id) do
      {:ok, %{host: host}} when host not in [nil, ""] -> host
      _ -> "the pool"
    end
  end

  # What the stage printed is the last field of its reason, nested as the stage nests it
  # (`{:setup, tree, {:exit, 1, out}}`, `{:host, {:ok, %{output: out}}}`): its last five lines,
  # each at most 200 bytes.
  defp tail(why) do
    case text(why) do
      nil ->
        []

      out ->
        out
        |> String.split(["\r\n", "\n", "\r"], trim: true)
        |> Enum.reject(&(String.trim(&1) == ""))
        |> Enum.take(-5)
        |> Enum.map(&String.slice(&1, 0, 200))
    end
  end

  # Output is a shell answer's `output`, a marker's tail, or the text after a status or a step
  # (`{:exit, 3, out}`, `{:git, :reset, 1, out}`). A text that ends a pair is a name, never
  # output: `{:no_key, path}`, `{:copy_busy, job}`.
  defp text(%{output: out}) when is_binary(out), do: out
  defp text({:marker, out}) when is_binary(out), do: out

  defp text(why) when is_tuple(why) and tuple_size(why) > 1 do
    case elem(why, tuple_size(why) - 1) do
      out when is_binary(out) and tuple_size(why) > 2 -> out
      out when is_binary(out) -> nil
      inner -> text(inner)
    end
  end

  defp text(_), do: nil

  # The wrapper's line for a lease of its own, as `Runs.Plug` answers a local run. Its row in
  # `Runs.Follow` ends with that line: nothing of the run is left to follow there.
  defp local(st, lease) do
    line = "granted #{lease.id}"
    if st.follow, do: Follow.ended(st.follow, st.run, "ended", line)
    last(st, line)
  end

  # F-894: a light run's wrapper runs it here, told why. Its row ends as a local grant's does.
  defp here(st, whys) do
    line = "here " <> Scheduler.Pool.none_now(whys)
    if st.follow, do: Follow.ended(st.follow, st.run, "ended", line)
    last(st, line)
  end

  # A setup step's refusal as one word (F-647): a status the side ended with goes in it, since
  # `exit` alone or `status` alone does not say what failed (`exit_1`, `status_255`).
  defp step_word({kind, status, _out}) when kind in [:exit, :status] and is_integer(status),
    do: "#{kind}_#{status}"

  defp step_word(why), do: Runs.Plug.word(why)

  # Whose the turn is and, when a sync or setup side holds it, the time it is free by.
  defp held({:turn_held, holder, nil}), do: " by #{holder}"
  defp held({:turn_held, holder, until}), do: " by #{holder} until #{Runs.Plug.time(until)}"

  # A sibling's refusal as one word: a cut sync says how (`sync_lock`, `sync_status`, …).
  defp beside_word({:sync, why}), do: "sync_" <> sync_word(why)
  defp beside_word(why), do: Runs.Plug.word(why)

  # What cut a sync, as one word (F-629): the host side's lock (`lock`), the rsync's status
  # (`status`), the git step that failed (`git_push`, `git_reset`), or the answer's own first
  # word, such as `timeout`.
  defp sync_word({:git, step, _status, _out}) when is_atom(step), do: "git_#{step}"
  defp sync_word(why), do: Runs.Plug.word(why)

  # The wait runs in a process of its own, as a job does, so the run's beats, stop and cancel go
  # on; `Copies` answers it once the turn frees, never by a poll.
  defp await_turn(st, opts, why) do
    left = st.deadline - now()

    if left > 0 do
      {me, jobs, id} = {self(), st.jobs, st.id}

      pid =
        spawn_link(fn -> send(me, {:remote, id, turn(Jobs.await_turn(jobs, id, left), why)}) end)

      loop(Map.merge(st, %{pid: pid, turn_wait: true}), opts)
    else
      done(st, "refused turn_held -" <> held(why))
    end
  end

  defp turn({:ok, :free}, why), do: {:turn_free, why}
  defp turn({:refused, {:turn_held, _, _} = still}, _why), do: {:turn_held, still}
  defp turn(_unknown, why), do: {:turn_held, why}

  # The run asks the pool again, as its next job (F-366's new-5, F-371's new-3): never once the
  # run has its end, which is then the wrapper's, and never past the caller's deadline. A job
  # lost may still run, so past the deadline its end is unknown, not refused.
  #
  # F-913: what the run needs to go back to a job it lost is kept with it (`back`): the job, its
  # host, and how far its log was read.
  #
  # `last` is what the end says of this grant, if no other on its host follows (`last_line/1`).
  defp again(st, opts, why, last \\ nil) do
    {pool, why} =
      case why do
        :lost ->
          host = if st.started, do: st.host, else: host(st)
          back = %{id: st.id, host: host, started: st.started, offset: st.offset, rest: st.rest}
          {%{st.pool | lost: st.id, back: back}, "lost on #{host}"}

        why ->
          {st.pool, why}
      end

    host = host(st)
    others = List.keydelete(pool.last, host, 0)
    pool = %{pool | last: if(last, do: [{host, last} | others], else: others)}
    st = %{st | pool: pool}

    cond do
      match?({:ok, %{}}, Jobs.result(st.jobs, pool.run)) ->
        run_ended(st, opts)

      now() >= st.deadline ->
        line = Enum.join(["refused pool_deadline -" | last_line(pool.last)], " ")
        done(st, if(pool.lost, do: "ended unknown lost", else: line))

      true ->
        pool = %{pool | n: pool.n + 1}

        case send_text(st, "note #{st.id} #{why}; asking the pool again\n") do
          {:ok, st} -> loop(send_job(%{st | pool: pool}, opts), opts)
          {:gone, st} -> st.out
        end
    end
  end

  # F-1015: a grant that failed because the host took longer than the start's bound.
  defp late(what, opts), do: "#{what} within #{opts.start_timeout} ms"

  @last_hosts 4

  # The newest failed grant of each host, the newest first, as a list of one text or none.
  defp last_line([]), do: []

  defp last_line(last) do
    {named, more} = Enum.split(last, @last_hosts)
    text = Enum.map_join(named, ", ", fn {host, why} -> "#{host} #{why}" end)
    ["last " <> text <> if(more == [], do: "", else: " and #{length(more)} more")]
  end

  # The wrapper compares the `Scheduler`'s word for a wait that ended, so what the last grant came
  # to is a line of its own before it.
  defp say_last(%{pool: %{last: [_ | _] = last}} = st, reason)
       when reason in [:caller_gone, :deadline] do
    {_ok_or_gone, st} = send_text(st, "note #{st.id} #{last_line(last)}\n")
    st
  end

  defp say_last(st, _reason), do: st

  # F-913, `LostJob.tla`'s `Back`: while the new job is not sent, the lost job is read on its host,
  # one read at a time, in a process of its own, since a read of a host that is away takes its
  # whole bound. `Jobs.settle/2` tells a job alive or ended from one gone with no end, which is
  # not gone back to. Its row then reads `lost`, no end of the run while the new job is not sent
  # (F-920).
  #
  # Whether one is under way is asked of its process at each tick, so one that ended with no answer
  # is read again. A monitor's `DOWN` could reach this process after the run, at the listener's
  # next request.
  defp read_lost(%{started: false, sending: false, pool: %{back: %{}}} = st) do
    if st.reading != nil and Process.alive?(st.reading) do
      st
    else
      {to, jobs, id} = {st.lost_reads, st.jobs, st.pool.back.id}
      %{st | reading: spawn(fn -> send(to, {:caf_runs_lost, id, Jobs.settle(jobs, id)}) end)}
    end
  end

  defp read_lost(st), do: st

  defp lost_read(
         %{started: false, sending: false, pool: %{back: %{id: id}}} = st,
         opts,
         id,
         {:ok, %{state: state}}
       ) do
    if state in ~w(running exited timedout) do
      # The withdrawal and the send are one step each in `Jobs`, so the first of them wins.
      case Jobs.withdraw(st.jobs, st.id) do
        {:ok, :withdrawn} ->
          abandon(st)
          go_back(st, opts)

        # It was sent in this moment, or its row is not written yet: the next tick reads again.
        _sent_or_unread ->
          loop(st, opts)
      end
    else
      loop(%{st | pool: %{st.pool | back: nil}}, opts)
    end
  end

  defp lost_read(st, opts, _id, _unread), do: loop(st, opts)

  # The run holds its end. One its lost job reached while the run waited is given as if it had
  # been followed all along, its log and its files with it (`LostJob.tla`'s `EndUnread`). A row
  # that reads `lost` is no end to go back to. This may be read here before `lost_read/4` hears it.
  defp run_ended(st, opts) do
    case {st.pool.back, Jobs.result(st.jobs, st.pool.run)} do
      {%{id: id}, {:ok, %{id: id, state: state}}} when state != "lost" -> go_back(st, opts)
      _ -> result(st)
    end
  end

  # The lost job is the run's again: its log goes on from where it stopped, and its end is waited
  # for as the call that sent it did. The follow's row names it first, so a stop from here on
  # follows the right job.
  defp go_back(%{pool: %{back: back}} = st, opts) do
    st = %{Map.delete(st, :turn_wait) | pool: %{st.pool | lost: nil, back: nil, last: []}}
    st = Map.merge(st, Map.take(back, [:id, :host, :started, :offset, :rest]))
    st = Map.merge(st, %{sending: true, queued: nil, row: nil, failing: nil})

    if st.follow, do: Follow.sent(st.follow, st.run, st.id, fence(st))

    {me, jobs, id} = {self(), st.jobs, st.id}
    read = Map.get(opts, :lease_read)
    wait = if read, do: [lease_read: read] ++ opts.sync, else: opts.sync
    pid = spawn_link(fn -> send(me, {:remote, id, awaited(Jobs.await(jobs, id, wait))}) end)
    st = %{st | pid: pid}

    case send_text(st, "note following #{id} on #{st.host} again\n") do
      {:ok, st} ->
        loop(st, opts)

      {:gone, st} ->
        cut(st)
        st.out
    end
  end

  defp fence(st) do
    case Jobs.row(st.jobs, st.id) do
      {:ok, %{lease: lease}} -> lease
      _ -> nil
    end
  end

  # A refusal of `Jobs.await/3` is no end of the job: one the job's row gives leaves the run to
  # its row, and any other says that its host was not reached.
  defp awaited({:refused, {why, _id}}) when why in ~w(cancel_asked awaited not_sent no_job)a,
    do: {:unknown, why}

  defp awaited({:refused, _host}), do: :unreached
  defp awaited(answer), do: answer

  # The run's end, its job's row as `Jobs.result/2` reads it: the newest grant's end, read late,
  # so nothing is fetched. The fetch word says why (F-745): `late`, as `Jobs.read/2` names an end
  # read after its runner was gone, never a bare `not_fetched`.
  defp result(st), do: done(st, end_line(st, st.pool.run, "ended unknown no_result"))

  #
  # F-759, `RemoteRun.tla`'s `LateCode`: none of the job's log came with it, so its code is not
  # the wrapper's exit (`WholeStream`): `ended unread <code | timeout>` exits 69 and says the code.
  defp end_line(st, run, none) do
    case Jobs.result(st.jobs, run) do
      {:ok, %{state: "exited", code: code} = row} ->
        "ended unread #{code} fetch not_fetched late" <> Changed.words(Jobs.changed(row))

      {:ok, %{state: "timedout"} = row} ->
        "ended unread timeout fetch not_fetched late" <> Changed.words(Jobs.changed(row))

      {:ok, %{state: state}} ->
        "ended unknown #{state}"

      _ ->
        none
    end
  end

  # F-734: the job's run timeout, the wrapper's `--timeout` when it named one, else the plug's
  # default for where the run goes. `Jobs.run/6` ends the job at it on its host.
  defp run_timeout(%{timeout: ms}, _opts) when is_integer(ms), do: ms
  # A pool run's ask holds its entry's pool map (`Runs.Plug`), a host run's `false`.
  defp run_timeout(%{pool: pool}, opts) when is_map(pool),
    do: Map.get(opts, :pool_timeout, opts.remote_timeout)

  defp run_timeout(_ask, opts), do: opts.remote_timeout

  # Whole seconds, rounded up, as the end line names a run timeout.
  defp seconds(ms), do: div(ms + 999, 1000)

  # What `Jobs` brought back of the paths named (F-304): `done`, `none` (none named), or
  # `not_fetched` with why (a conflict, or a fetch cut).
  defp fetched(%{fetch: :done}), do: " fetch done"
  defp fetched(%{fetch: :none}), do: " fetch none"
  defp fetched(%{fetch: {:conflict, _}}), do: " fetch not_fetched conflict"
  defp fetched(_), do: " fetch not_fetched unknown"

  # What the run changed in its copy that did not come back (F-894).
  defp changed(e), do: Changed.words(Map.get(e, :changed, :not_compared))

  # The placement found the host away: `Jobs` refuses it before the job's row and its lease, so
  # no row means nothing was sent, and only then does the run go on elsewhere. A row, or a read
  # that cannot say, keeps it here: refused, never moved.
  defp away(st, why) do
    case {st.fallback, st.started, Jobs.row(st.jobs, st.id)} do
      # The next host's run is followed on its own.
      {next, false, {:refused, {:no_job, _}}} when next != nil ->
        leave(st)
        next.(st.out)

      _ ->
        done(st, "refused #{Runs.Plug.word(why)} -")
    end
  end

  # A job that ended between two ticks was never seen running (F-871), so `started`, and the
  # follow's row of it, come here first. A row that does not say it started leaves both out.
  defp drained(st, opts, line) do
    with {:ok, st} <- start(st), {:ok, st} <- drain(%{st | started: true}, opts) do
      if st.rest == "", do: done(st, line), else: done(st, "p " <> st.rest <> "\n" <> line)
    else
      {:away, st} -> done(st, "ended unknown log_cut")
      {:gone, st} -> st.out
    end
  end

  defp drain(st, opts) do
    offset = st.offset

    case read(st, opts) do
      {:ok, %{offset: ^offset, failing: nil} = st} ->
        {:ok, st}

      {:ok, st} ->
        if st.failing, do: pause(opts.poll)
        drain(st, opts)

      other ->
        other
    end
  end

  # The run's process is ended, then its job canceled: nobody reads its end any more. `Jobs`
  # leaves the row interrupted (nothing sent), or ends the job on its host and reads its end
  # there. The process goes first, so `Jobs` alone settles the row. Nobody is left to tell of a
  # cancel `Jobs` did not take: the row is still owed, and its end frees the slot at the job's
  # own end or its timeout.
  defp stop(st) do
    abandon(st)
    Jobs.cancel(st.jobs, st.id)
  end

  # F-559, `RunFollow.tla`'s `Cut`: a wrapper told `followed` reads its run's row once its
  # stream is cut, so a failed write is not the run's end. The run's process ends with no
  # cancel, as at a stop: the job runs on under its lease, and the follow reads its end from
  # the host once the stream detaches. So does a host away (F-562, `GiveUp`: the operator's
  # decision reverses F-296 for a followed run). The row keeps why. A run not followed is
  # canceled, as nobody reads it.
  defp cut(%{follow: follow, started: true} = st) when follow != nil do
    abandon(st)
    Follow.cut(follow, st.run, Runs.Plug.word(st.why))
  end

  defp cut(st), do: stop(st)

  # The end line of a run a stop ended. A job read started may run on: unknown. One never read
  # started (F-359) is read from its row once the run's process is dead, so nothing can send it
  # any more: a row still `asked` (its end not yet taken by `Jobs`), `interrupted`, or none was
  # never sent, and the wrapper is told to ask again, `retry stopping …` (F-414; before it, the
  # run was refused `stopping`, 75). Any other row, a process not read dead within @dead ms,
  # `Jobs` not answering, or a pool run one of whose jobs was lost and may still run, may have
  # run: unknown.
  # A run waiting for its copy's turn (F-746) has sent nothing of its last job.
  defp stopped(%{turn_wait: true} = st) do
    abandon(st)
    Runs.Plug.retry(:stopping, st.ask)
  end

  defp stopped(%{started: true} = st) do
    abandon(st)
    stopping(st)
  end

  defp stopped(%{pool: %{lost: lost}} = st) when lost != nil do
    abandon(st)
    stopping(st)
  end

  defp stopped(st) do
    dead = Process.monitor(st.pid)
    abandon(st)

    receive do
      # An answer it sent before it died came before its end.
      {:DOWN, ^dead, :process, _, _} ->
        drop(st)
        unsent(st, Jobs.row(st.jobs, st.id))
    after
      @dead ->
        Process.demonitor(dead, [:flush])
        stopping(st)
    end
  end

  defp unsent(st, {:ok, %{state: state}}) when state in ~w(asked interrupted),
    do: Runs.Plug.retry(:stopping, st.ask)

  defp unsent(st, {:refused, {:no_job, _}}), do: Runs.Plug.retry(:stopping, st.ask)
  defp unsent(st, _row), do: stopping(st)

  # The run's process is ended; an answer it sent first is dropped. `Jobs` reads the end of the
  # call's process: a row still `asked` is interrupted, one running owed its end.
  defp abandon(st) do
    Process.unlink(st.pid)
    Process.exit(st.pid, :kill)
    drop(st)
  end

  defp drop(st) do
    receive do
      {:remote, id, _} when id == st.id -> :ok
    after
      0 -> :ok
    end
  end

  # F-456: the app's `Runs.Follow`, looked up at each run; nil when it runs none.
  defp follower(opts) do
    case Map.get(opts, :follow) do
      nil -> nil
      find -> find.()
    end
  end

  # The run's row is written before anything is sent, and this request follows it while it
  # streams (`RunFollow.tla`'s `Ask`). The run's owner is read here, before its row and its job
  # (F-879, `RunOwner.tla`'s `Store`), and each job of the run carries it.
  defp register(%{follow: nil} = st, ask, opts), do: {:ok, owned(st, owner(opts, ask.holder))}

  defp register(st, ask, opts) do
    owner = owner(opts, ask.holder)
    run = %{id: st.run, agent: ask.agent, key: ask[:history], class: ask.class}
    run = Map.merge(run, %{command: ask.command, first: ask[:first], wait: ask[:total]})
    run = Map.merge(run, %{caller: ask.holder, owner: owner, data: ask[:data]})

    with {:ok, row} <- Follow.ask(st.follow, run),
         :ok <- Follow.attach(st.follow, st.run, self()) do
      {:ok, owned(st, row.owner)}
    else
      {:refused, why} -> {:refused, why}
      # A follow that does not answer leaves the run to this stream alone, as with none.
      _ -> {:ok, owned(st, owner)}
    end
  end

  # The agent, `-` for a wrapper in no agent's scope, or `?` for one not read (`Runs.Table`).
  defp owner(opts, caller) do
    case Map.get(opts, :owner) do
      nil ->
        "-"

      find ->
        case find.(caller) do
          {:ok, agent} -> agent
          {:refused, _why} -> "-"
          {:unknown, _why} -> "?"
        end
    end
  end

  defp owned(st, owner), do: %{st | job: %{st.job | opts: [owner: owner] ++ st.job.opts}}

  # A run with a job sent and no end yet: its wrapper follows its row (F-456).
  defp exists(%{follow: nil}), do: "ended unknown job_exists"
  defp exists(_st), do: "follow"

  # The stop leaves a job that may run on: its wrapper follows its row through the restart
  # (F-456), or, with no follow, reads its end unknown (F-354).
  defp stopping(%{follow: nil}), do: "ended unknown stopping"
  defp stopping(_st), do: "follow"

  # The wrapper's end line; one that ends the run is its row's too (`RunFollow.tla`'s row end).
  # F-456: with a follow, an end not known is not the run's end: the job may still run, or be
  # run again, so the wrapper reads the run's row instead (`RunFollow.tla`'s `Tell`).
  defp unknown(%{follow: nil}, line), do: line
  defp unknown(_st, "ended unknown " <> _), do: "follow"
  defp unknown(_st, line), do: line

  defp done(st, line) do
    if st.follow do
      case line |> String.split("\n") |> List.last() do
        "ended exit " <> _ = last -> Follow.ended(st.follow, st.run, "ended", last)
        "ended timeout" <> _ = last -> Follow.ended(st.follow, st.run, "ended", last)
        "ended unread " <> _ = last -> Follow.ended(st.follow, st.run, "ended", last)
        "refused " <> _ = last -> Follow.ended(st.follow, st.run, "refused", last)
        _ -> :ok
      end
    else
      # Nobody follows the run past this line: its copies are free once its jobs are (F-923).
      Jobs.release(st.jobs, st.run)
    end

    last(st, unknown(st, line))
  end

  defp last(to, line) do
    case to.write.(to.out, line <> "\n") do
      {:ok, out} -> out
      {:error, _} -> to.out
    end
  end

  defp pause(ms) do
    receive do
    after
      ms -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
