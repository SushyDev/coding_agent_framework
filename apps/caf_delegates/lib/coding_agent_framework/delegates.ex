defmodule CodingAgentFramework.Delegates do
  @moduledoc """
  The delegate protocol (`docs/design.md`, "The delegate protocol"; `model/tla/Delegate.tla`):
  a start, a finish or a kill, one resume, and the report handed to `Mailbox` as the reply to
  the brief. What goes into a delegate, its brief included, is `Mailbox`'s rows; the agent
  itself (its parent, project, account, session and whether it has ended) is its agent row in
  `Sessions`, read only through `Sessions.Agents`. `Delegates`' own table keeps the protocol's
  facts: its calls' marks, the branch, the brief's uuid, the resume, and whether the report was
  taken.

  The caller's supervision tree starts one per host, with no name, and gives it the host's
  `Sessions`, `Stream`, `Transcripts` and `Mailbox`, the instance's `Usage` and `Accounts`, the
  projects as data, and what every launch shares:

      {:ok, delegates} = Delegates.start_link(host: "laptop", db: db, sessions_db: db,
        sessions: sessions, stream: stream, usage: usage, accounts: accounts,
        transcripts: transcripts, mailbox: mailbox,
        launch: [claude: claude, env: env, tool_timeout: 3_600_000],
        projects: %{"app" => %{name: "app", repo: "/src/app", trunk: "main", remote: "origin",
          setup: [], setup_timeout: 60_000, env: %{}, branches: ~r/\\Aunit\\//, cap: 3}})
      Delegates.start_delegate(delegates, "app-main", "app", "unit/review", "opus", "Review it.")
      #=> {:ok, %{id: 1, name: "app-unit-review", session_id: "…", account: "work",
      #=>   brief_uuid: "…"}}

  **A start** checks the project, the branch against the project's pattern and the parent's cap
  (`Delegates.Turn`): the parent's delegates the tree holds (`Sessions.Agents.active?/1`)
  whose report was not taken, and its starts under way here; a parent a move drains is refused `{:moving, parent}`. While a
  move of a delegate is under way (`Sessions.Agents.moving?/1`), its end is the move's, not a
  kill, and its row waits for the move. It picks the usable account with the most room for the
  days until its reset (`Usage.pick/4`, by `usable:`), and writes its row first, as `starting`, with the uuid its brief will go in
  under. With a `scheduler:`, it then asks for a lease, class `:delegate`, its module the
  project, on that account, naming the row as the lease's holder (`Delegates.Work` answers
  whether its work ended): granted, the start goes on; queued, it waits in this process for the
  one more answer, the caller with it; refused, the row is `refused` with reason `{:lease,
  {reason, retry_at}}`, which is never a failed run. The brief is then stored in `Mailbox` under
  that uuid, before anything of the delegate exists, so it is the first row to it, and marked
  `sending` by `stream` for the start (`Mailbox.launch/4`, `via: :stream`; F-152): a headless
  process writes its `system`/`init` only after it read a line, so `Sessions` writes the brief
  (`first:`) right after the hold, before it waits for that init. A task starts the session
  through `Sessions`, role `:delegate`, with its parent, in the project's worktree, and its
  answer moves the row, and is told to `Mailbox` (`launched/3`): `running` (the brief's replay
  then settles its row), or `refused`, and `Mailbox` ends the rows to it. A start queued for
  its lease keeps its request on its row until the lease is granted (F-646, `StartQueue.tla`):
  a restart takes it up before its first settle, asking the lease again under the same request
  id with its first ask's time, so it keeps its place, and its parent is told the outcome. A
  row a restart left `starting` with no request kept, its call made, is settled by the agent
  row of its call, once that row is settled; with no such
  row by the row's deadline, the call never reached `Sessions`, and the row is refused as
  `interrupted`; one called under an earlier start id (`start_id:`) with no such row is refused
  so at once (F-593). That reading holds because the call carries a caller's deadline before the
  row's (`Sessions.start/5`'s `:caller_deadline`, the row's deadline less the slack): a call
  still in `Sessions`' mailbox past it, after its task gave up or this process restarted, is
  refused there `caller_gone` and makes nothing (F-166). A row still `starting` takes one fix, `:end` (`Sessions.stop/3` ends its held
  program by its record), and its start then settles refused.

  **A running delegate** is read from its `Stream` row at each cue: once the turn's message is
  delivered and a `result` names it, the row is `finished` with that result as its report.
  A result that reads the account's login lost (`Delegates.Turn.next/2`'s `{:logged_out,
  reason}`, F-570) is no report: the account is marked through `logged_out:` once, and the row
  is `failed` with reason `{:logged_out, reason}`, its notice the parent's. When its process is
  gone first, the transcript says whether it had given its last reply: if
  so it finished with that reply. Otherwise it is resumed once, after its agent row is free (no
  process of it may live): the row counts the resume first, as `resuming`, then
  `Sessions.resume/6` follows it again, with the agent row's own options. It resumes on its
  agent row's account, where its conversation is, while `usable:` takes that account; refused
  there (the app flags it, F-209), on the account `Usage.pick/4` finds among the others, the
  conversation copied there first (`Transcripts.Copy`, the `Mover`'s, an act `copy`), as a main
  session's resume does; with none usable the resume is refused with its own account's reason,
  `{:app, reason}` for the app's, and never runs on a refused account. When the brief had
  gone in, `Mailbox` is first given the word to go on (`go_on/4`, under the row's
  `resume_uuid`), which goes before any other row to it; when it had not, `Mailbox` has the
  brief due again itself. That first row is marked and carried as the start's is; with none due
  yet, the resume waits for the next cue. A second such kill, or a refused resume, is `failed`,
  and that is the report, a notice from `framework`. A row leaves `running` once.

  **A turn at a usage limit** (F-186's new-1, `Limit.tla`'s `Report`): a headless turn that
  ends with a `result` whose `api_error` is `usage_limit_reached` is not finished, and its
  process's exit (Claude Code exits at once) is not a kill: the row stays `running`, with no
  report, and waits. At the reset the limit's healer calls `go_on/5`: the word to go on is
  stored first and the turn is its from then; a gone process is resumed with it as `going_on`,
  which `resumes` does not count. An interactive delegate's turn whose transcript ends with the
  limit's line is read the same way (F-187's new-2): neither a finish nor a kill, its word
  `go_on/5`'s, its report the reply of the word's turn. Before a move of the limit, the healer
  stores the word with no resume (`resume: false`), and the move's resume carries it (F-191).

  **An interactive delegate** (`interactive: true`, F-137; `docs/design.md`, "Interactive
  delegates") runs Claude Code's terminal interface: role `:parent`, kind `:delegate`, and like every
  delegate no Remote Control (F-275). Its brief
  is marked by `Mailbox.launch/4` and carried by its start as the prompt; its report is the
  reply of the turn its brief (or its word to go on) began, read from its transcript
  (`Transcripts.Fold.reply/2`) once that turn has ended: closed by a later turn, or its
  session file read ended through `registry:`. Its resume carries the word to go on by launch.

  **A delegate idle with no report** (F-150, `Delegate.tla`'s `IdleNoticed`): a running row
  whose turn has ended by its kind's rule (`Sessions.Turn`; an interactive one's session file),
  with no row to it open in `Mailbox`, news before its bound included (F-1077), for longer
  than the app's `idle_bound:`, is told to its parent once per idle state, by
  `Mailbox.notify/4` under the state's key. Never a kill or a nudge into the delegate. The state ends when a turn starts, a report is taken, or it ends.

  **A stalled delegate** (F-673, `Watchdog.tla`): a running row that is not idle, whose fix
  state's offset (each tool call and each turn's end moves it) has not moved for the app's
  `stall_bound:`, is told to its parent once per stall, under `stall:<host>:<row id>:<offset>`.
  The notice names what the read saw: a turn running, background work still open, a
  permission request held, or rows to it waiting. A delegate that makes progress is never told.
  A delegate whose run waits in the queue, or whose job goes on, is not stalled (F-722, F-918,
  `Watchdog.tla`'s WaitNotStall): while `runs:` names an open run of it, it has no stall state,
  and the stall and open bounds count from that run's end.

  **A turn of its own after its report** (F-155, `Delegate.tla`'s TurnToldOnce, TurnNotReport
  and TurnNoticed): a background command of the delegate's own wakes it, and the turn answers
  no message. Once its report is taken, each such turn that has ended is told to its parent as
  a `notice` (`Mailbox.notify/4`) with its last reply, under `turn:<host>:<uuid>`, its
  result's uuid (a headless one's `Stream` fold keeps them in `own`) or its reply line's (an
  interactive one's, read from its transcript after the report's turn, the turn begun by a
  `<task-notification>` with no delivery mark in it). Never as the report.

  **An interactive delegate's replies** (F-257, `Reply.tla`): its turns write no `result`, so
  each turn from the report's on that has ended answers the messages whose marks are in it, its
  opener's or a queued one's: `Mailbox.answered/5` stores its reply under the message's uuid,
  or the notice in its place when its process ended in that turn with no reply.

  **The report** is handed to `Mailbox` (`Mailbox.report/6`) under the brief's uuid, to the
  agent row's parent, and the row's `report` is then `taken`; until `Mailbox` takes it, it is
  `held`, with its text, and handed again at each cue. The row keeps how the report was taken
  (`taken_by`, F-202): `result`, `transcript` (its process gone first), `turn_end` or
  `open_work` (F-543, below).

  **One copy of each report and reply** (F-642, `Reply.tla`'s OneCopy and StaleNeverDelivered):
  with `head:`, the report and each reply to a message name the head the delegate's worktree has
  as they are handed to `Mailbox`, read once per hand. `Mailbox` stores one `carried`, never
  delivered, when a message or reply of the delegate's to the same agent already holds its text,
  and one naming a head supersedes the earlier ones not yet delivered that name another.

  **A headless report waits for its background work too** (F-943, `Delegate.tla`'s ReportArrives):
  the brief's result with a command of its turn open is progress, and the report is the reply of
  the first turn that ends with none open (`Stream.Fold.chain/2`). The bound, its notice and the
  notice of a process gone are the interactive one's, below. `open_work/3` reads what is open.

  **An interactive report waits for its background work** (F-543, `Delegate.tla`'s ReportReady
  and OpenBound): its report is the reply of the first turn of its chain (the brief's turn,
  then each turn a background task's notification began) that ended with no background command
  or subagent open (`Transcripts.Fold.reply/2`). A chain's turn that ended with work open
  sends the parent nothing (F-673, `Watchdog.tla`'s NothingOnOpenTurn): it is progress, which
  the parent reads when it wants it (`look`), and never a turn of its own after the report. The
  report, or the notice in its place, still names its chain's progress keys, so a progress
  notice an earlier build left queued is dropped as the report is stored. When no turn closes the
  chain within `open_bound:` from this process's first read of its latest open turn, or the
  process is gone with its work open, the row is `finished` with
  the framework's notice in place of a report (`taken_by` `open_work`): it names the work still
  open and holds the last reply.

  **A report waits for the framework's work too** (F-960, F-975, StandsWithNothingDue): a
  run, a job or a held wait of the delegate's, a tool call of its that was told its outcome comes
  later (F-983), and an end of one that no turn has taken in. The reply of the turn that takes the
  end is the report, or the chain's last reply when the work ended with nothing to tell. It needs
  `runs:` and `run_ends:`. `open_bound:` counts the time of a held wait and of such a call, and
  not a run's. A headless one's held result stays in `Stream`'s stored fold, so
  a restart loses none (`Delegates.Turn.ends/4`).

  **An ended delegate**: once no process of it may live, a failed one at once (it is never
  resumed again), one whose start was refused after its call reached `Sessions` at once too
  (its process ran and was stopped, and it has no report; F-153's new-7), and a finished one
  once its report was delivered (only then is it stopped), a cue
  asks `Sessions.ended/3`, and its agent row is `ended`: what it owns ends (what it kept goes
  to its parent, its edge in the tree staying). Its report stays its parent's.

  **A finished delegate ends by itself** (F-437, `Delegate.tla`'s FinishedEnds): once its
  report was delivered, its process idles in an ended turn, waiting on no person, with no row
  to it open in `Mailbox`, and that state has lasted `end_bound:` from this process's first
  read of it, it is stopped as a parent's stop stops it: a claim in `Acts` (actor
  `delegates:<host>`, act `end`), a headless one's log read again just before, `Mailbox` read
  again for any row open to it (queued or sending) in the task that then calls
  `Sessions.stop/3`, and its agent row `ended` at the next cue. A stop not made for an open
  row, or one that did not answer ok, is tried again while the state lasts. While it is under
  way a parent's `:end` answers `{:ok, :ending}`. Any event of it or a row to it starts the
  bound again, so a message sent before the end goes in as before. An interactive delegate
  started with `keep: true` is left for a stop.

  **The cap** counts a parent's delegates that are starting, waiting, running or resuming, and
  one whose report was taken only while it is busy again (its report not yet delivered, a turn
  running or a row to it open), so a parent is never refused for work that is done. A start
  past it is refused `{:cap, cap, holders}`, each holder `%{name: name, why: why}` with `why`
  one of `:starting`, `:waiting`, `:active` or `:busy_after_report`, or `:finished` for one on
  another host, which holds its place until its end is told.

  **A parent's fix** (`fix_state/3`, `fix_check/2`, `fix/5`; `Team.tla`'s `Needed` and
  `FixActs`) is checked against the state and claimed by its caller (`MCP`); here it acts only
  while the state it claimed is still the delegate's,
  read again in the same step, and through the part that owns the act: `Stream` for an
  interrupt or an answer, the resume path above for a resume, `Sessions.stop/3` for a stop.

  Only each name's latest row moves; an older one is history. A start over a `running` row
  writes that row `finished`, report `unreported`, reason `replaced`, in the same step, so its
  lease's work has ended and its seat is released (F-608). The first settle after a start does
  the same to each such row an earlier build left `running`, and logs each.

  It walks every row that may move when it starts, and at each `cue/2` those that moved (F-877,
  `model/tla/RowMoves.tla`): `Cues` hands it the topics
  `reads/0` declares. A row that can no
  longer move, its agent ended and its report taken (or a refused one), is not read (F-344).
  Between two rows a settle answers a `fix_state/4` and a stop's `fix/5` already waiting, so
  they wait for one row, not the whole settle; every other call waits for its end. After each write `notify` gets `%{topic:
  "delegates:<host>", ids: [id]}`, and once at the end of its start, with no `ids`, which names
  every row.

  **Migration** (F-129): a table an earlier build made holds each delegate's parent and
  project; at its start `Delegates` hands them to `Sessions` (`Sessions.adopt_tree/3`), then
  rebuilds its table (`Delegates.Table`).
  """

  use GenServer

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Queued
  alias CodingAgentFramework.Store.Skip
  require Logger

  alias CodingAgentFramework.{Accounts, Acts, Inlet, Intake, Mailbox, Registry}
  alias CodingAgentFramework.Scheduler
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.{Sessions, Stream, Transcripts, Usage}
  alias CodingAgentFramework.Mailbox.Transport.Waiter
  alias CodingAgentFramework.Sessions.Turn, as: SessionsTurn
  alias CodingAgentFramework.Transcripts.Fold
  alias CodingAgentFramework.ClaudeCLI
  alias CodingAgentFramework.ClaudeCLI.Options
  alias CodingAgentFramework.Delegates.{OnHost, SettleTime, Table, Turn, Work}
  alias CodingAgentFramework.Sessions.{Agents, Menu, StartCheck}

  # Sessions' own timeout for a start or a resume; `Sessions.start_wait/2` adds the rest.
  @call 30_000
  # A stop's fixes: a parent's, the operator's forced one, a parent's with no report (F-688).
  @ends [:end, {:end, :force}, {:end, :unreported}]
  @slack 120_000
  @step 5_000
  # F-355: what a settle's row step may take in all, its reads together, by default: half a
  # fix's state read, so a read that waited out one row still has half its bound left.
  @row_budget 7_500
  # F-927: what each of a settle's three shared reads may take, by default: for all its rows at
  # once, so longer than a row's, and still less than the 15 s a fix's call waits.
  @read_bound 10_000
  # F-860: a settle that runs longer than this (ms), by default, logs its length, the queue it
  # left and where its time went (F-903).
  @long_settle 10_000
  # F-860b: the least wait (ms) of the one wake a settle arms, for a time already past or soon
  # to come, so a held part makes no busy loop.
  @least_wake 1_000
  # F-860b: the slack (ms) of a kept timer's wait over its time on the app's clock now, for the
  # whole milliseconds both round to (`in_time?/2`).
  @wake_slack 10
  # What a fix's read leaves of the caller's bound, for the answer to reach it in time.
  @room 500
  # F-1104: the furthest time a report may wait to. A run can wait for hours; a time in another unit
  # than ms is years away.
  @waits_most 7 * 86_400_000
  # After a usage limit's reset, before a waiting start picks again (F-196), as the healer's.
  @margin 120_000
  @check_wait 300_000
  # F-437: how long a finished delegate stays quiet before it ends by itself, by default.
  @end_bound 600_000
  # F-891: how long a command or a lost login keeps a finished delegate on another host before its parent is told.
  @stay_bound 3_600_000
  # F-834a: how long a finished delegate whose transcript read was cut rests before that read is
  # made again: the first time, and at most, each cut after it doubling the last.
  @rest 60_000
  @rest_most 300_000
  # F-839: what the later-turn reads of all finished delegates share in one settle, by default,
  # and how soon a settle that left some of them unread is followed by the next.
  @finished_budget 2_500
  @unread_again 1_000
  # F-834: the most of a finished delegate's transcript one settle reads, by default.
  @chunk 262_144
  # F-842: what the calls that hand on what a row's step read (Mailbox's `answered`, `notify`,
  # `report`) take in all, by default, apart from the step's reads' budget.
  @tell_reserve 2_000
  # F-842: the time each call of a row's step took, for its log line; only while the step runs.
  @spent {__MODULE__, :spent}
  # What the step under way noted of itself (`note/1`), while one runs.
  @noted {__MODULE__, :noted}
  # The calls whose answer is `Mailbox`'s, by the names a step gives them.
  @mail_steps ~w(mailbox mailbox_answered mailbox_notify mailbox_report mailbox_go_on
                 mailbox_launch_lost)a
  # F-842: how long before an own end's claim call ends Acts stops taking it.
  @claim_slack 250

  # How a report that is the framework's notice was taken: at the open work's bound, or by the
  # operator's forced stop.
  @notices ~w(open_work forced)
  # F-543: 4 h, longer than the longest gate run a delegate waits on in the background.
  @open_bound 14_400_000

  # The effort a delegate starts at when its caller names none (F-508): a delegate's work is a
  # unit with a brief, which medium serves at a lower cost than the CLI's own default.
  @default_effort "medium"
  # ... and how soon an own end not handed on, or one whose stop did not answer ok, is tried again.
  @end_retry 60_000
  @twice "The delegate was killed twice before its last reply; it is not resumed again."
  @resume_cut "The delegate's process is gone with no last reply, and its one resume was cut " <>
                "before it ran; it is not resumed again. No report will come."
  # The word a delegate failed on a lost login goes on with, once its parent resumes it (F-582).
  @login_back "The account is logged in again. Go on with your task where it stopped."

  @doc """
  The defaults, in ms, of the bounds that its agents on other hosts have (`HostReports`): `end_bound:` and
  `open_bound:`, as here, and `stay_bound:`, which only those have.
  """
  @spec bounds() :: %{end_bound: pos_integer, open_bound: pos_integer, stay_bound: pos_integer}
  def bounds, do: %{end_bound: @end_bound, open_bound: @open_bound, stay_bound: @stay_bound}

  @doc """
  Starts a `Delegates`. Options: `host:` (the name of the host `sessions:` and `stream:` run
  on), `db:`, `sessions_db:` (the file `Sessions`' table is in, read through
  `Sessions.Agents`), `usage:`, `accounts:`, `transcripts:` (the host's `Transcripts`),
  `mailbox:` (the host's `Mailbox`), `projects:` (name to a project as
  `Sessions.Worktree.project/1` reads it, with `branches:` and `cap:`), `launch:` (`claude:`,
  `env:` and `tool_timeout:` for `ClaudeCLI`), and optionally `notify:`, `clock:` (wall-clock
  ms), `usable:` (a function of an account answering `{:ok, account}` for one a launch may
  run on now, else why not: `CodingAgentFramework.Logins.usable/3`; by default
  `Accounts.ready/2`), `head:`, a function of a worktree's path and a timeout (ms) that answers
  `{:ok, commit}`, the commit it is at (F-642; anything else names no head), and `mcp:`, a
  function of the delegate's name that answers `{:ok, path}`, its own MCP
  config (the embedding app gives `MCP.issue/2`), or a refusal. Each start and resume calls it
  just before its launch and adds the path as `ClaudeCLI`'s `mcp:`; its refusal refuses the
  start, and with no `mcp:` a delegate runs without the framework's tools. With `acts:` (the
  instance's `Acts`), its own resume after a first kill is a row there, actor
  `delegates:<host>`, state the delegate's row and resumes, claimed before the row counts it
  and settled by `Sessions`' answer (`Acts.answered/4`); a claim not taken resumes nothing.
  Each kill it sees is a row there first (F-202), act `killed`, keyed
  `killed:<host>:<row id>:<resumes>`, written before the row decides between a resume and a
  failure, so the metrics count a kill whatever followed it.
  With `scheduler:` (the instance's `Scheduler`), each start asks it for a lease first, of the
  units `lease:` names (default `%{"seat" => 1}`); a resume runs under the start's lease. A
  finished delegate frees its seat (F-301, `Delegate.tla`'s `seat`): once its report is
  delivered and its process idles in an ended turn, waiting on no person, with no row to it in
  `Mailbox`, its row's seat is `closing`, read again, then `free`, and `Delegates.Work` answers
  its lease ended. `Mailbox` (given `Delegates.Work.delegate/2`) puts nothing in while the seat is
  not held. A row to it stored after its last ask asks for a lease again, under a request id of
  that ask: granted at once or later, the seat is held and the row goes in; refused, the seat
  stays free, the row waits, and its parent is told once. The ask waits in the queue like a
  start's, with no caller to answer.
  `press:` is the exit press's `timeout:` each stop of a delegate passes `Sessions.stop/3`, the
  tree's (F-828b); a stop with none is refused `{:bad, :press}`.
  With `on_host:` (`Delegates.OnHost`), a start may name another host, and a parent's cap counts
  its agents on every host. The hosts' tables are in the `db:` file.
  `kept:` answers the accounts no pick may take now, `{:ok, accounts}` or `{:unknown, why}`
  (F-1074), none by default.
  With `registry:` (the host's `Registry`), it starts interactive delegates, whose turn's end
  it reads from their session files. With `inlet:` (the host's `Inlet`), `intake:` (the host's
  `Intake`) and `intake_db:` (its file), a parent's fixes reach an interactive delegate as they
  reach a main session (F-137's new-3): its interrupt is Escape through the `Inlet`, and its
  answer goes to the `PermissionRequest` `Intake` holds for it. With `idle_bound:` (ms), a
  delegate idle with no report for longer than it is told to its parent, once per idle state;
  an interactive one's needs `registry:` and `intake:`. With `stall_bound:` (ms), a running
  delegate that is not idle and has had no tool call and no turn end for longer is told to its
  parent once per stall (F-673), with the same needs. With `name_room:` (bytes, the room the
  home leaves for an agent's socket, `Config.name_room/1`), a start whose delegate's name is
  longer is refused `{:bad, :name, {:longer_than, n}}` before any row (F-172). With
  `limit_margin:` (ms, default 120 000), a start that waits at a usage limit picks again that
  long after its reset (F-196). With `check_wait:` (ms, default 300 000), such a start whose
  account checks cannot tell (an unknown, or Usage not yet read) asks again at each later pass,
  until its row's deadline plus `check_wait:`; past it the row is refused `{:unchecked, bound}`
  (F-932, `Limit.tla`'s PickUnsure); it wakes once at its bound, so no cue is needed. With `again_after:` (ms, default 5 000), a seat pass that a
  busy store skipped, or whose reads did not all answer, runs again that long after (F-860).
  So does the ask for a report's runs and held waits when a part did not answer it (F-975).
  With `long_settle:` (ms, default 10 000), a settle that ran longer logs where its time went
  (`CodingAgentFramework.Delegates.SettleTime`, F-903).
  With `row_budget:` (ms, default 7 500), the bound of one row's
  step in a settle, all its reads together (F-355), in the walk of the rows and in the idle
  pass after it alike (F-360): each read takes what is left of it, a read with none left is not
  made, and the step ends as a read that failed ends it, deciding nothing more. It is logged
  once, and the settle goes on to the next row. With `read_bound:` (ms, default 10 000), the bound
  of each of the three reads a settle makes once for all its rows, before their steps: of the
  transcripts, the session files and `Mailbox` (F-927). Neither budget counts them, and a row
  whose part did not answer is walked again. With `finished_budget:` (ms, default 2 500),
  what the later-turn reads of all finished delegates share in one settle (F-839): the rows
  left once it is spent are not read in that settle, their seats still asked for, and the
  next settle comes 1 s later, the longest unread first. A delegate whose session had an
  event since its last read is read within its whole row budget. With `tell_reserve:` (ms,
  default 2 000), what the calls that hand on what a row's step read (a reply, a report, a
  turn's notice to `Mailbox`) take in all, apart from that budget (F-842): the first of them
  that runs out ends the telling of that step, and what is left untold is told at a later
  settle, which a timer brings. With `chunk:` (bytes, default 262 144), the most of a finished
  interactive delegate's transcript one settle reads (F-834): its row stores where the reading
  came to, so a long transcript is read a chunk per settle, the next settle 1 s later. With
  `end_bound:` (ms, default 600 000), how long a finished delegate stays quiet before it ends
  by itself (F-437). With `open_bound:` (ms, default 14 400 000), how long a delegate's report chain may stay open with
  background work before its row is settled with a notice in place of a report (F-543). With
  `runs:`, a function of a delegate's name and a time in ms that answers as `Runs.Open.agent/3`,
  the time an open run of it takes counts for neither bound (F-918); with none, no run is seen. With
  `run_ends:`, one that answers as `Runs.Open.ends/3`, a delegate still to be told the end of a run
  or a wait is not at rest, so its parent gets no word yet (F-938). With
  `logged_out:`, `fn account, :expired | :logged_out -> :ok | refusal end` (the app's
  `Logins.lost/4`), a headless turn that ends on a lost login marks its account (F-570): a
  `{:unknown, _}` answer leaves the row running, to mark again at the next cue; with none, the
  row fails all the same and nothing is marked. With `start_id:` (the framework's start id,
  `Acts`' own, F-593), each start's row names the start id its call of `Sessions` was made
  under. A `starting` row of another start id with no agent row of its call is refused
  `interrupted` at once, not at its deadline: the `Sessions` it called has ended, its mailbox
  with it. With no `start_id:`, such a row waits for its deadline.

  It reads `Stream`'s rows as `Stream` last folded them and never asks it to read every log
  (`Stream.read/2`), a restart's first settle included (F-360): the `stream:` it is given reads
  on its own `interval:`, and its cues reach `cue/2`. Only a stop reads its one session's log.
  So it asks the `stream:` for its interval first (`Stream.interval/2`), before any row is
  changed. The ask comes right after the start, before any message is read (F-739, "A start
  waits on nothing"): a `Stream` with none stops the process with `{:bad, :stream_interval}`
  (F-393), and its supervisor restarts it. A `Stream` that does not answer, or a busy store,
  leaves the start owed (F-940): one warning is logged, it is tried again each `again_after:`,
  and until it is done every call answers `{:unknown, :store_busy}`. The same goes for `transcripts:` and for `registry:` when
  given (`{:bad, :transcripts_interval}` and `{:bad, :registry_interval}`, F-877): their readers
  tell which transcripts and session files moved.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `delegates:<host>`, and `host_agents:<host>` for an agent on another host.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(delegates:* host_agents:*)

  @doc """
  Starts a delegate of `parent` (a main session's name) on `branch` of `project`, with `model`,
  and `brief` as its first message, stored in `Mailbox`. Answers `{:ok, %{id, name,
  session_id, account, brief_uuid}}`, the report being the reply to `brief_uuid`; `{:refused,
  reason}`; or `{:unknown, reason}`, when its row stays `starting` for a later read to settle.

  A start is idempotent per branch (`Delegates.Turn.again/3`): while the branch's delegate of
  `parent` has a live session, a second start answers that delegate, with `already: true`, and
  writes nothing (its brief and options are not used). A row with no report whose process is
  gone does not count as running: the start goes on as a new row, the old one is never resumed,
  and its brief and word to go on are settled `ended` in `Mailbox` first (`{:refused,
  {:in_flight, name}}` while one is still in flight). While a start of the name is under way,
  a second start of the same parent answers that row and writes nothing (F-646,
  `StartQueue.tla`'s OneLive): `{:ok, %{id, name, brief_uuid, session_id, account, again: true}}`
  with `queued:`, its place as the `Scheduler` last answered it, or `starting:`, the row's
  deadline (wall-clock ms) by which it runs or is refused. A caller that retried after
  `unknown` so gets the start it made, not a second delegate. It refuses `{:starting, name,
  deadline}` while a resume of the name is under way, or a start whose parent no read names
  (F-593); `{:other_parent, name}` for another parent's delegate or start, and `{:delegate,
  %{name, status, session}}` for one neither live nor gone.
  Options: `:timeout`, what the caller waits (default 300 000 ms; the start goes on past it),
  and `:options` (`ClaudeCLI.Options`), checked before the row and kept on the agent row,
  which its resume takes again; `:effort`, how hard the model thinks, one of
  `ClaudeCLI.efforts/0` (`low`, `medium`, `high`, `xhigh`, `max`), launched as `--effort <level>`
  and kept on the delegate's row. A resume launches with the agent row's effort and model, as
  `set_effort` and `set_model` last wrote them (F-200, F-1079). Any other value is refused
  `{:effort, value}` for any other value, before any row. With none named, the start takes
  the instance's `default_effort:` (`medium` unless the app says, F-508); a `default_effort:`
  of nil means no flag;
  `:meta`, a map of the app's own keys kept on the agent row
  (`Sessions.start/5`; refused `{:bad, :meta}` when not a map), which the framework reads for
  two keys alone (`Records`, F-431): `feature` and `role`, which tie the start to a feature;
  and `interactive: true` for the terminal interface, refused
  `:no_registry` by a `Delegates` given no `registry:`; with it, `keep: true` keeps the
  delegate past its report: it never ends by itself (F-437), only by a stop. `keep:` on a
  headless start, or not a boolean, is refused `{:bad, :keep}` before any row. A brief longer than a launch's argument
  carries goes as a pointer to its file (`Mailbox.launch/4`, F-155).

  A delegate's settings default `includeGitInstructions` to false, so it starts without Claude
  Code's built-in git instructions; a main session keeps them. An app that wants a delegate's
  back sets it true in that delegate's `:options` settings, which wins over the default (F-200).

  `wait: false` (F-170; `Delegate.tla`'s Queued): a start whose lease is queued answers at
  once, `{:ok, %{id, name, brief_uuid, session_id: nil, account, queued: position}}`, and goes
  on, with `barred: {:held, why}` too while a hold of this host keeps its delegates waiting
  (`Scheduler.hold_host/4`'s `own:`, F-1052).
  Its row says first that its parent is owed the outcome; once the row leaves `starting`
  (running, or refused with its reason: a lease refused with its retry time, or a start a
  restart cut, at its deadline) the parent is told by a notice from `framework`
  (`Mailbox.notify/4`, `kind: :notice`) stored under the row's key, which `Mailbox` takes once,
  across restarts. By default (`wait: true`) the caller waits for the lease, as before.

  `claimed:` (F-708; `Later.tla`'s Claim), a function of the row's id and the delegate's
  name, is called once the start has written its `starting` row, the claim of the name, and
  before its lease and its launch. A start answered before it, refused or `already`, never
  calls it. It runs in this process, so it must only send. MCP's `start_delegate` passes
  `MCP.Later`'s early answer, so an agent's call answers at once while the caller here
  waits for the outcome.

  `host:` (F-891), the name of another host, starts it there, with no lease of the `Scheduler`:
  the host's own cap counts, and the start waits for a seat. It answers at once, `{:ok, %{start_id,
  name, host, account, brief_uuid, session_id: nil}}`, or with `already: true` for a second start
  of the same delegate there. It needs `on_host:`, and is refused as `Delegates.OnHost.host/2` and
  `HostSeats.ask/3` say. The account is the one `Usage.pick/4` names of those lent to the host and
  logged in there; when all are at their limit it is refused `{:allowance, until}`, and does not
  wait. `interactive:` and `keep:` are refused `{:not_on_a_host, name}`, and an option that no
  order carries `{:bad_option, name, _}`. `wait:` and `claimed:` have no use there. Whether the
  node's own config has the project is not known here: the node refuses the start then.

  **At a usage limit** (F-196; `Limit.tla`'s StartRefusedAtLimit): when every usable account is
  limited, the pick refuses `{:allowance, until}`, and the start writes its row `waiting` for
  that soonest reset, its request kept on the row and its parent owed the outcome, and answers
  at once, whatever `wait:`, `{:ok, %{id, name, brief_uuid, session_id: nil, account: nil,
  waiting: until}}`. The row is a `limit` prompt (`answer_wait/4`). At the reset plus
  `limit_margin:` it picks its account again and asks for its lease under its own request id
  (StartAtReset); a newer limit makes it wait for that reset. Once it leaves `waiting` its
  parent is told as above. A second start of its name is refused `{:waiting, name}`.
  At every settle, a `usage` cue's among them, it picks once for the rows still before their
  deadline: an account with room starts them then, not at the reset (F-503b). Its parent's
  `stop` (`fix/5`, or the operator's, as that parent) refuses the row `stopped`, so the name
  may start again; `waiting/2` names the parent for a caller whose tree has no row of it yet.

  **Accounts kept for the main sessions** (F-1074; `Stall.tla`'s KeptForMains): every pick leaves
  out the accounts that `kept:` answers then. When no other can take the start, it waits as above,
  its answer with `reason: {:kept_for_mains, retry_at}` and `waiting: retry_at`, which is nil when
  no time is known. It asks again at every settle, and at the latest `check_wait:` after its last
  pick at its deadline. `cue/2` with any topic brings a settle. On another host it is refused with
  that reason. A resume on the delegate's own account does not read `kept:`.

  **Before the row** (F-331): an answer with `queued:` or `waiting:` comes before `Sessions`
  has the delegate's agent row, which is written only once the lease is granted, so
  `Sessions.put_meta/3` on its name is refused `:no_session` until then. Every other `{:ok, _}`
  comes after the row is written. To tag a delegate that may queue, pass `:meta` here, which
  the row takes when it is written (a waiting start keeps it in its request), or wait for the
  start's notice.
  """
  def start_delegate(delegates, parent, project, branch, model, brief, opts \\ []) do
    how = if Keyword.get(opts, :interactive, false), do: :interactive, else: :headless
    meta = Keyword.get(opts, :meta)
    wait = Keyword.get(opts, :wait, true)
    keep = Keyword.get(opts, :keep, false)
    claimed = Keyword.get(opts, :claimed, fn _id, _name -> :ok end)
    own = {Keyword.get(opts, :options), meta, wait, Keyword.get(opts, :effort), keep, claimed}

    case Keyword.get(opts, :host) do
      nil ->
        request = {:start, parent, project, branch, model, brief, own, how}
        call(delegates, request, opts, fn -> start_wait(delegates) end)

      host ->
        # The fetch for the commit runs in this process, so it holds up no other start.
        # A start that the host has already is answered at once, with no function.
        request = {:base_for, host, parent, project, branch}

        with {:ok, base} when is_function(base) <- call(delegates, request, [], @call),
             {:ok, commit} <- base.(project) do
          request = {:start_on, {host, commit}, parent, project, branch, model, brief, own, how}
          call(delegates, request, opts, @call)
        end
    end
  end

  @doc """
  The longest one start or resume of a delegate may take once `Sessions` is called, in ms: that
  of the project with the longest setup (`Sessions.start_wait/2`), and this process's own slack.
  The default bound of `start_delegate/7` and `go_on/5` (F-901).
  A wait for a lease is the caller's own.
  """
  @spec start_wait(GenServer.server()) :: pos_integer | {:refused, term} | {:unknown, term}
  def start_wait(delegates), do: call(delegates, :start_wait, [], @call)

  @doc """
  The state of `parent`'s delegate `name` that a fix claims (`Team.tla`'s `epoch`): the row's
  `id`, `status`, `resumes` and `report`, and from `Stream`'s row of its process, as `Stream`
  last folded its log (no read of the log is asked, F-355), the log's `offset` (each event read
  moves it), `gone`, `ending`, and the ids of the requests `held`; and whether its agent row is
  free of a process (`ended`). For an
  interactive delegate, which has no `Stream` row, `offset` is the id of the newest hook event
  `Intake` stored for its session, `held` the ids of the `PermissionRequest` rows it holds, and
  `gone` whether its agent row is not running. A fix of one state acts once; any event, exit,
  end, answer, resume or report moves it. The latest row of that name is the delegate. A row
  still `starting` has no process read yet: its state is its row's, with `offset` nil, and it
  takes only `:end` (F-152). Answers `{:ok, state}`, or `{:refused, {:no_delegate, name}}`,
  `{:refused, {:not_started, "refused"}}`, `{:unknown, :no_intake}` for an interactive one with
  no `intake:`, or `Stream`'s. A settle under way answers it after the row it is on (F-344).
  Its reads of other processes (`Stream`'s rows, and `Acts` for an interrupt) take what is left
  of its own 15 s bound, not 5 s each, and one that runs out answers `{:unknown, {:timeout,
  step}}`, `step` `:stream_rows` or `:acts` (F-355). An interactive delegate's state reads only
  tables, and no process.

  The state of a started delegate also names `interrupted`: the id of the newest row in `Acts`
  of an interrupt of it, by its parent or the operator, whose act ran and settled (nil for none;
  `Acts.newest_acted/3`, F-294, as `Mains.fix_state/3`'s). Without `acts:` there is no claim to
  name, and the key is left out. Escape that reached a screen that went on running writes no
  hook event, so without it the first interrupt's settled claim would refuse the next as
  claimed until one came; with it, the next is a new state once the first settled. A claim
  still under way, or one a restart cut, moves nothing. A read of `Acts` that did not answer is
  `{:unknown, {:acts, reason}}`. Every fix reads this one state, and so does the delegate's own
  end, so any two acts on one state of the delegate claim one key in `Acts` (F-569).

  A move claims this key too (F-580, `Mover.move/4`'s `key:`), and holds it from its answer
  until its act settles, while the delegate's process stops and starts under it. So while a
  move of the delegate's agent has its act open in `Acts`, the state answers `{:refused,
  {:claimed, by}}`, `by` the move's actor, as a claim of the key would. Once no move is open
  the state names `moved`, the id of the newest move of it that ended, however it ended (nil
  for none): the key the move kept is then never the state the next act claims.

      Delegates.fix_state(delegates, "app-main", "app-unit-review")
      #=> {:ok, %{id: 1, status: "running", resumes: 0, report: "none", offset: 812,
      #=>   gone: false, ending: false, held: ["req-…"], ended: false, interrupted: 31,
      #=>   moved: nil}}
  """
  def fix_state(delegates, parent, name) do
    bound = 3 * @step
    ends = now() + bound - @room
    busy(call(delegates, {:fix_state, parent, name, ends}, [], bound))
  end

  @doc """
  What `parent`'s delegate `name` has said of its brief while work of it is still open (F-943),
  for a caller whose wait for the report ran out: `{:ok, %{open: names, reply: text, gone:
  gone}}`, `reply` nil when no turn of it has one, or `{:ok, nil}` when no work is open: its
  report is taken, or its turn runs. `gone` is true when its process ended before a turn closed
  that work and no settle has read it yet (F-981): no report comes, and the next settle tells the
  parent so. `open` is then what its end left, `[]` when the work had ended and only the turn to
  report it was lost. Answers else as `fix_state/3`, and is served and bounded as it is.

      Delegates.open_work(delegates, "app-main", "app-unit-review")
      #=> {:ok, %{open: ["mix test"], reply: "The suite is still running.", gone: false}}
  """
  @spec open_work(GenServer.server(), String.t(), String.t()) ::
          {:ok, %{open: [String.t()], reply: String.t() | nil, gone: boolean} | nil}
          | {:refused, term}
          | {:unknown, term}
  def open_work(delegates, parent, name) do
    bound = 3 * @step
    ends = now() + bound - @room
    busy(call(delegates, {:open_work, parent, name, ends}, [], bound))
  end

  @doc """
  The embedding app says that what delegate `name`'s running turn hands up needs nothing from its
  parent (F-1104, `model/tla/ReportWaits.tla`). The turn's report, its replies and the word of a
  work's end are then news: they go in with the next row that wakes the parent, or by themselves at
  `until` (wall-clock ms, at most #{div(@waits_most, 86_400_000)} days from now). A later turn
  wakes as always unless it is said again, and so do an error, a notice, a process that is gone and
  a message of the delegate's own. It is stored with the delegate's row, and saying it again in the
  same turn replaces the time.

  Answers `{:ok, :waits}`; `{:refused, {:no_delegate, name}}`, also for a delegate of another host;
  `{:refused, :no_turn}` when no turn of its runs; `{:refused, {:bad, :until}}` for a time that is
  past or too far; or `{:unknown, reason}`, `:turn_not_read` when its turn could not be read, with
  nothing stored.

      Delegates.report_waits(delegates, "app-unit-review", System.system_time(:millisecond) + 7_200_000)
      #=> {:ok, :waits}
  """
  @spec report_waits(GenServer.server(), String.t(), integer) ::
          {:ok, :waits} | {:refused, term} | {:unknown, term}
  def report_waits(delegates, name, until), do: word_call(delegates, {:report_waits, name, until})

  @doc """
  The app takes `report_waits/3`'s word for delegate `name` back (F-1104). Answers:

    * `{:ok, :wakes}`: nothing of the turn was stored yet, so its report wakes as always;
    * `{:ok, {:due, ids}}`: these messages waited, and go in now as waking ones;
    * `{:refused, :already_in}`: they went in before, or go in with another message;
    * `{:refused, :no_word}`: there is no word, or it was taken back before;
    * `{:refused, {:no_delegate, name}}`;
    * `{:unknown, reason}`: call it again. It changes nothing twice.

      Delegates.report_wakes(delegates, "app-unit-review")
      #=> {:ok, {:due, [51]}}
  """
  @spec report_wakes(GenServer.server(), String.t()) ::
          {:ok, :wakes | {:due, [integer]}} | {:refused, term} | {:unknown, term}
  def report_wakes(delegates, name), do: word_call(delegates, {:report_wakes, name})

  defp word_call(delegates, request) do
    bound = 3 * @step
    ends = now() + bound - @room
    busy(call(delegates, Tuple.insert_at(request, tuple_size(request), ends), [], bound))
  end

  # F-738: a state read's reads end within its bound, so a read that runs out waited behind
  # other work of this process and was never served: busy, as `late/1` answers one served late.
  defp busy({:unknown, {:timeout, ms}}) when is_integer(ms), do: {:unknown, {:busy, ms}}
  defp busy(answer), do: answer

  @doc """
  Fixes `parent`'s delegate `name`, only while `state` (`fix_state/3`'s, which the caller
  claimed) is still its state, read again here; else `{:refused, {:moved, now}}` and nothing
  acts. A stop of an interactive delegate compares the two without `offset` (F-513): a hook or
  a relayed notice writes to an idle delegate, and `Sessions` reads its session file idle when
  it ends it. Every other fix, and a headless stop, compares the whole state. `fix` is:

  - `:interrupt`: `Stream.interrupt/3`; for an interactive delegate, `Inlet.interrupt/3`
    (Escape, once its screen shows a turn running, until it shows the turn ended);
  - `{:answer, request_id, label}`: `Stream.answer/5`, through the request the delegate holds;
    for an interactive delegate, `Intake.answer/4` on its held `PermissionRequest` row, whose
    id is the request's (`allow`, or a deny with a reason). An `allow` is refused `{:withheld, why}`
    when no card has all of the call's input (F-1050): only a deny is taken; for a request
    `unreadable:<agent>:<at>`, the way out `redraw` or `interrupt` of its unreadable screen's
    prompt, `Sessions.answer_unreadable/5` (F-503c). The `interrupt` is a person's: MCP refuses
    it to a parent before it comes here (F-996);
  - `:resume`: a dead delegate (its process gone, the row `running`) goes down the resume path
    a cue takes, which counts its one resume first: `{:ok, :resuming}`. A live one is refused
    as `:live`, one already resumed as `:resumed_once`, one whose agent row may still hold a
    process as `:session_running`, and one the path finished instead (its transcript ends with
    its last reply) with its status. A headless row failed `{:logged_out, reason}` (F-582,
    `Login.tla`'s Resume) is resumed too, once, on its own account: refused as `usable:`
    refuses it while the account is marked lost, `{:login, :lost}`, with nothing written. Else
    the row runs again with no report, and goes on with a word as `go_on/5` does: into its live
    process's ended turn, or as the first line of a resume of a gone one. caf never resumes it
    by itself;
  - `:end`: `Sessions.stop/3`, which writes `end_session` through
    `Stream`, only once `Mailbox` has the report delivered and no row to the delegate still
    `queued` or `sending`; else `{:refused, {:report, status}}` or `{:refused, {:open, ids}}`.
    An interactive delegate idle with its report not read yet (its turn ended, nothing due to
    it) has its report taken by the stop itself, as the walk would take it, and is stopped at
    once, `{:ok, {:stopped, :report_taken}}`; its agent row ends once the report is delivered
    (F-641). An interactive delegate idle with no report, whose brief's turn holds no reply to
    read, is stopped too, its row `finished` with report `unreported`, `{:ok, {:stopped,
    :unreported}}` (F-454), as any stop that writes `unreported` answers. So is one whose
    screen the `Inlet` cannot place, while no reply of its turn can be read (F-503b): rows `queued` to it
    then end with it, and only a row `sending` refuses the stop. Its branch and worktree stay.
    A `{:end, :unreported}` is a parent's word that no report is owed (F-688): an interactive
    delegate idle with nothing due to it and report `none` is stopped `{:ok, {:stopped,
    :unreported}}` though a turn of it still holds a reply, as one whose work stays open. A
    report it can take is taken as by `:end`; one taken but not delivered, or a row open to
    it, refuses it as `:end` does. A running interactive delegate with report `none` that its
    stop's act refuses answers `{:refused, {:report, "none", why}}` (F-738): `why.why` is
    `"open"` (with `rows:`, each row due to it), `"turn"` (with `turn:`, and `held:` for a
    permission request), `"work"` (with `work:`, the names of its open runs, jobs and held waits,
    F-960), `"reply"`, `"moving"` or `"headless"`, and `why.next` is
    what its parent can do. A quiet row still `queued` is never a cause: it ends with the
    delegate. A state the act could not read is `{:unknown, :state_unread}`.
    A row of the parent's own still `queued` is no cause either (F-1102, `EndAtRest.tla`): the
    stop settles it once the delegate ended, and answers `{:ok, {:stopped, %{settled: ids}}}`,
    with `report:` for what it says of the report. A running delegate whose process is gone is
    ended by what its transcript holds: its last reply is the report, and with none it ends
    `:unreported`; while the transcript is not read, a plain end is `{:unknown, {:turn_unread,
    why}}` and `{:end, :unreported}` ends it.

        Delegates.fix(delegates, "app-main", "app-unit", {:end, :unreported}, state)
        #=> {:refused, {:report, "none", %{why: "open", rows: [%{id: 41, from: "app-main",
        #=>   kind: "message", status: "queued", wake: true}], next: "these rows to it go in …"}}}
    While the delegate's own end is under way (F-437) it answers `{:ok, :ending}` and stops
    nothing a second time. A stop is idempotent (F-461): a delegate already stopped, its row
    `finished` or `failed` and its agent row free (`stopped` or `ended`), or a headless one
    whose process `Stream` saw exit, answers `{:ok, :already_stopped}` with nothing written, a
    second stop too, and so does a stop whose state moved after its claim to such a state.
    While a move of its agent is under way the stop is refused `{:moving, phase}`, since the
    move starts its process again. A finished or failed delegate whose agent row is `stopping`
    or `orphan` (an end Sessions has not settled yet) answers `{:unknown, {:not_settled,
    status}}` at once, with nothing asked of Sessions: its caller asks again after the next
    cue, and a stop that stays unsettled is the operator's. A forced stop skips that check and
    goes on to Sessions. A forced stop skips the report checks too (F-516): a delegate whose
    report will never come is ended, its row `finished` with report `unreported` when it had
    none, once its turn reads ended (else `{:refused, {:not_idle, "busy"}}`); a held report
    stays held and is delivered as before. An interactive one that waits at a dialog is ended too
    (F-1092): `{:ok, {:stopped, at}}`, `at` the map of `Sessions.stop/3`, with `report:` what was
    written of its report, if anything. A last reply whose report still waited for open work
    goes to the parent in a notice that names the work, `{:ok, {:stopped, :last_reply}}`; one
    that could not be read is told as such, `{:ok, {:stopped, :reply_unread}}` (F-975). A
    headless delegate that lives while its event log lost its end (F-974) answers each stop
    `{:unknown, {:log_place_gone, offset}}` and runs on: nothing can say that its turn ended. The
    operator's forced stop alone ends it, whatever its turn does: `{:ok, {:stopped,
    :log_lines_lost}}`, its row's reason `log_lines_lost` when it had no report. One whose stored
    `Stream` row can't be read (F-978) answers each fix `{:unknown, {:row_unreadable, session}}`,
    but for the forced stop, which ends it the same way: `{:ok, {:stopped, :row_unreadable}}`. Its
    parent is told that its last reply was not read. With its process gone already, that stop settles
    its row `failed` and answers `{:ok, :already_stopped}`. A refusal means the delegate may
    still run: a report not delivered, a row open to it, a move under way. One exception: a
    `running` row whose agent row ended is
    refused `{:status, "ended"}`. `Sessions` refuses its resume, so the next cue settles it
    `failed` with a notice (F-608), as below.
    A `running` row whose agent row another start of its name took, free with no session its
    process ran (F-542), is a process gone with no report to come: a stop, forced or not,
    settles it `failed` as a cue does, and answers `{:ok, :already_stopped}`; any other fix of
    it is `{:refused, :no_session}`.
    Of a row still `starting` (F-152): `Sessions.stop/3` ends its held program by SIGTERM to
    its record, `{:ok, :stopped}` once it is gone, and the start settles refused. Any other fix
    of such a row is `{:refused, {:not_started, "starting"}}`.

  The state read again here has the bound `fix_state/4`'s has, 15 s from the call, so a stop
  served between two rows of a settle holds the settle no longer than a state read does; one
  that runs out answers as `fix_state/4`'s does, with nothing acted (F-355). The act then has
  its own bounds, within the call's 60 s. A fix this process reaches only after those 15 s,
  having served other work first, reads and acts on nothing: `{:unknown, {:busy, ms}}`, `ms`
  the time since its call (F-738). So does a state read, and one whose call is not answered
  within its 15 s.
  """
  def fix(delegates, parent, name, fix, state) do
    ends = now() + 3 * @step - @room
    call(delegates, {:fix, parent, name, fix, state, ends}, [], 2 * @call)
  end

  @doc """
  What `fix` needs of `state` (`fix_state/3`'s), read from that state alone, so a caller checks
  it before it claims the state (`Team.tla`'s Needed, F-149) and a fix the state refuses takes no
  claim. `fix/5` checks it again on the state it acts on. A `:resume` is refused as `fix/5`
  refuses it: `:resumed_once`, `:live` (its process not gone), `{:status, status}` and
  `:session_running` (its agent row not free); a `:end` `{:report, report}` while its report is
  not handed to `Mailbox` and its row not `running` (a running row's may be unreported, F-454);
  an `:interrupt` `:gone` once its process is. A `:end` while a move of its agent is under way
  is refused `{:moving, phase}`. A `:end` of a delegate already stopped, with no move under way
  and no usage limit on its agent row, answers `{:ok, :already_stopped}` here (F-461), so its
  caller takes no claim. A `{:end, :force}` is checked as a `:end` but for the report, which
  it skips (F-516), and a `{:end, :unreported}` as a `:end` (F-688). A `:end` of a row still `starting` is let through, to end its held
  program, and so is one of a `running` row whose agent row another start took (`orphan`,
  F-542), to settle it; any other fix of such a row is `{:refused, :no_session}`. A `:end` of a
  start `waiting` at a usage limit is let through too, and any other fix of it is
  `{:refused, {:not_started, "waiting"}}` (F-503b). What only the act meets is checked then: a stop's report not yet delivered, an
  interactive turn not on the screen.

      Delegates.fix_check(:resume, %{resumes: 0, gone: false, status: "running", ended: false})
      #=> {:refused, :live}
      Delegates.fix_check(:end, %{status: "finished", ended: true, limited: false})
      #=> {:ok, :already_stopped}
      state = %{status: "finished", report: "held", ended: false, gone: false, limited: false}
      Delegates.fix_check({:end, :force}, state)
      #=> :ok
  """
  # F-978: no fix can be judged by a row that can't be read. The operator's forced stop is not
  # judged by it.
  def fix_check(fix, %{row_unreadable: session}) when fix != {:end, :force},
    do: {:unknown, {:row_unreadable, session}}

  # F-542: a running row whose agent row another start took has no session to fix or resume.
  # Only a stop reaches it, and the act settles the row.
  def fix_check(fix, %{orphan: true}) when fix not in @ends,
    do: {:refused, :no_session}

  # F-582 (`Login.tla`'s Resume): a row failed on a lost login, resumed once, its process live
  # or gone; the act reads the rest in its own step.
  def fix_check(:resume, %{logged_out: true, resumes: n}) when n > 0,
    do: {:refused, :resumed_once}

  def fix_check(:resume, %{logged_out: true}), do: :ok

  def fix_check(:resume, state) do
    cond do
      state.resumes > 0 -> {:refused, :resumed_once}
      not state.gone -> {:refused, :live}
      state.status != "running" -> {:refused, {:status, state.status}}
      not state.ended -> {:refused, :session_running}
      true -> :ok
    end
  end

  # F-503b (`Stall.tla`'s Stop): a start waiting at a usage limit has no process, and a stop,
  # forced or not, is the one fix it takes, so a parent always has a way out of it.
  def fix_check(fix, %{status: "waiting"}) when fix in @ends, do: :ok
  def fix_check(_fix, %{status: "waiting"}), do: {:refused, {:not_started, "waiting"}}

  # F-516 (`StopClaim.tla`'s ForcedStops): the operator's forced stop skips the report checks,
  # so a delegate that will never report is still ended. A move under way still refuses it.
  def fix_check({:end, :force}, state) do
    case fix_check(:end, Map.delete(state, :row_unreadable)) do
      {:refused, {:report, _report}} -> :ok
      checked -> checked
    end
  end

  # F-688: the parent's stop with no report is checked as its plain stop; only the act differs.
  def fix_check({:end, :unreported}, state), do: fix_check(:end, state)

  # F-461: a move under way holds the agent row free (`stopped`) or its process gone while it
  # copies, and then starts the process again (Move.tla's Resuming). So it is refused first:
  # a free row is already stopped only when no move will run it again.
  def fix_check(:end, %{moving: phase}) when is_binary(phase), do: {:refused, {:moving, phase}}

  # F-542: its process is gone and no report will come; the stop settles its row.
  def fix_check(:end, %{orphan: true}), do: :ok

  # F-516 (`StopClaim.tla`'s StartingStops): a row still starting has no report yet, and its
  # stop ends its held program (`stop_starting/3`, F-152).
  def fix_check(:end, %{status: "starting"}), do: :ok

  # F-461: a stop is idempotent. A finished or failed delegate whose agent row is free, or a
  # headless one whose process Stream saw exit, has nothing left to stop: no claim, no write.
  # Not while its agent row holds a usage limit: a move may begin from such a row though it is
  # free (`Sessions.begin_move/4`, Move.tla's LimitMove), and resume its process.
  def fix_check(:end, %{status: status} = state) when status in ~w(finished failed) do
    if not state.limited and (state.ended or (state.gone and not state.interactive)),
      do: {:ok, :already_stopped},
      else: fix_stop(state)
  end

  def fix_check(:end, state), do: fix_stop(state)
  def fix_check(:interrupt, %{gone: true}), do: {:refused, :gone}

  # F-1050: no card has all of the call's input, so nobody can know what an allow would let run. It is
  # checked before the claim, which leaves the state for the parent's deny.
  def fix_check({:answer, request, "allow"}, %{withheld: held}) when is_map_key(held, request),
    do: {:refused, {:withheld, held[request]}}

  def fix_check(_fix, _state), do: :ok

  defp fix_stop(%{report: report}) when report in ["taken", "unreported"], do: :ok
  # F-454: only an interactive running row may be stopped unreported; the act reads its turn.
  defp fix_stop(%{report: "none", status: "running", interactive: true}), do: :ok
  # F-1102: with its process gone its end settles it, a headless one's too.
  defp fix_stop(%{report: "none", status: "running", ended: true}), do: :ok
  defp fix_stop(%{report: report}), do: {:refused, {:report, report}}

  @doc """
  Hands it a reader's cue: the rows that moved are read again. Answers `:ok` at once. The topic
  goes with it: a `mailbox` cue is the only sign of what `Mailbox` answers (F-877). It also asks
  for the seat of each finished delegate whose seat is free and to which a row was stored since
  its last ask, at once or between two rows of a settle under way (F-638).
  """
  def cue(delegates, %{topic: topic}) do
    if topic == "mailbox", do: GenServer.cast(delegates, :seats)
    GenServer.cast(delegates, {:cue, topic})
  end

  @doc """
  The launch of delegate `name`'s next process, for a resume another part makes (`Mover`'s, on
  another account): its role, its worktree in its project, its model and what every launch
  shares, as its own resume has them, within `timeout:` (ms, 5 s by default). Not its options,
  which its agent row keeps and a resume takes again, nor its MCP config, which the caller
  issues. Answers `{:ok, launch}`, `{:refused, {:no_delegate, name}}` or `{:refused,
  {:unknown_project, project}}`.

      Delegates.launch(delegates, "app-unit-review")
      #=> {:ok, [role: :delegate, worktree: %{project: p, branch: "unit/review"}, model: "opus",
      #=>   claude: claude, env: env, tool_timeout: 3_600_000]}
  """
  def launch(delegates, name, opts \\ []), do: call(delegates, {:launch, name}, opts, @step)

  @doc """
  Goes on with delegate `name`'s turn after a usage limit, for the limit's healer at the reset
  (F-186's new-1; `Limit.tla`'s `Report` and `Deliver`): its turn at the limit was not its
  report, so the turn its brief began is still open. A headless one's turn is read from its
  stream (`Delegates.Turn.next/2`'s `:limited`), an interactive one's from its transcript,
  whose last limit line no turn followed (F-187's new-2). `text` is stored as its word to go on
  (`Mailbox.go_on/4`, which goes before every other row to it) under a uuid of `key`
  (`Delegates.Turn.word_uuid/1`), so it is stored once per limit, and the row's turn is that
  word's from then: its report is that turn's reply. A live process takes it into its ended
  turn, by its stream or typed: `{:ok, :live}`. A gone one is resumed with it as its first line
  (an interactive one's prompt, by launch), under its start's lease, as `going_on`: not counted
  as the resume after a kill, and a refusal leaves the row `running`, still limited. Its account
  is chosen as a resume after a kill chooses it (F-209): its own while `usable:` takes it, else
  the one the pick finds, its conversation copied there first, else refused. The answer
  is `Sessions`'. With `resume: false` (before a move, F-191) the word is stored and nothing
  resumes: `{:ok, :stored}`, the move's resume carrying it.

  An interactive row `finished` (F-415: its report taken, its session live, a later turn of it
  at the limit) takes the word too, as a notice under `key` (`Mailbox.notify/4`), as a main's
  word: its report stays taken and its turn is not moved to the word. `{:ok, :stored}` with
  `resume: false`, `{:ok, :live}` for a live process; a gone one is not resumed.

  Refused with nothing written: `{:no_delegate, name}`, `{:status, status}` for a row neither
  `running` nor an interactive `finished` one, `{:not_limited, what}` for a turn not at a
  limit, `{:finished, :gone}` for a finished row's process gone with `resume: true`, and
  `:session_running` for a process gone whose agent row is not yet free.

      Delegates.go_on(delegates, "app-unit-review", "Go on.", "limit:app-unit-review:1800000000")
      #=> {:ok, %{id: 1, name: "app-unit-review", session_id: "…", account: "work", …}}
  """
  def go_on(delegates, name, text, key, opts \\ []),
    do:
      call(delegates, {:go_on, name, text, key, Keyword.get(opts, :resume, true)}, opts, fn ->
        start_wait(delegates)
      end)

  @doc """
  Answers the `limit` prompt of start row `id`, which waits at a usage limit (F-196;
  `Limit.tla`'s AnswerWait and AnswerLeave), as `who`, once per reset: `"wait"` keeps it waiting
  for its reset, as its default at its deadline would (`waited` names `who`, and the prompt
  leaves the inbox); `"leave"` refuses the row with reason `left`, and its parent is told.
  Answers `{:ok, :waiting}` or `{:ok, :left}`; `{:refused, :settled}` for a row no longer
  waiting or answered for this reset; `{:refused, :no_start}`; `{:refused, {:bad, :choice}}`.

      Delegates.answer_wait(delegates, 7, "leave", "sam")
      #=> {:ok, :left}
  """
  def answer_wait(delegates, id, choice, who),
    do: call(delegates, {:answer_wait, id, choice, who}, [], @step)

  @doc """
  The parent of `name`'s start while it waits at a usage limit, the latest row of that name
  (F-503b). Its agent row is written only once it starts, so `Grants`' tree does not hold it
  yet, and `MCP` asks here who may stop it. Answers `{:ok, parent}` or `{:refused,
  {:no_delegate, name}}`.

      Delegates.waiting(delegates, "app-unit-review")
      #=> {:ok, "app-main"}
  """
  def waiting(delegates, name), do: call(delegates, {:waiting, name}, [], @step)

  @doc """
  What `Delegates` reads, for `Cues`: a stream's events and a transcript's lines (a turn's end
  and its report), the agent rows (a start or an end), `Mailbox`'s rows (a report taken) and `Usage`'s
  records (an account with room for a waiting start, F-503b). `Registry`'s session files and
  `Intake`'s hook events too (F-877): a row is walked when its session file or its newest event
  moved, so their cues must bring the settle that sees it.
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads do
    topics = ~w(stream transcripts sessions mailbox usage registry intake)
    %{topics: topics, cue: &cue/2}
  end

  # A bound's end, on the clock of this node, where Delegates and every caller of a fix run
  # (the MCP is served from the framework's node). Not `clock:`, which a test moves.
  defp now, do: System.monotonic_time(:millisecond)

  defp call(delegates, request, opts, default) when is_function(default) do
    with timeout when is_integer(timeout) <- opts[:timeout] || default.(),
         do: call(delegates, request, opts, timeout)
  end

  defp call(delegates, request, opts, default) do
    GenServer.call(delegates, request, Keyword.get(opts, :timeout, default))
  catch
    :exit, {:noproc, _} -> {:refused, :no_delegates}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, default)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    keys = ~w(host sessions stream usage accounts transcripts mailbox projects launch)a
    s = Map.new(keys, &{&1, Keyword.fetch!(opts, &1)})

    notify = Keyword.get(opts, :notify, fn _ -> :ok end)

    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, on_host} <- OnHost.open(opts[:on_host], Keyword.fetch!(opts, :db), notify),
         {:ok, agents} <- Agents.open(Keyword.fetch!(opts, :sessions_db), s.host),
         {:ok, intake} <- Intake.reader(opts) do
      s =
        Map.merge(s, %{
          db: db,
          on_host: on_host,
          agents: agents,
          notify: notify,
          clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
          mcp: Keyword.get(opts, :mcp, fn _ -> {:ok, nil} end),
          head: Keyword.get(opts, :head),
          usable: Keyword.get(opts, :usable, &Accounts.ready(s.accounts, &1)),
          kept: Keyword.get(opts, :kept, fn -> {:ok, []} end),
          acts: Keyword.get(opts, :acts),
          start_id: Keyword.get(opts, :start_id),
          scheduler: Keyword.get(opts, :scheduler),
          runs: Keyword.get(opts, :runs),
          run_ends: Keyword.get(opts, :run_ends),
          lease: Keyword.get(opts, :lease, %{"seat" => 1}),
          margin: Keyword.get(opts, :limit_margin, @margin),
          check_wait: Keyword.get(opts, :check_wait, @check_wait),
          default_effort: Keyword.get(opts, :default_effort, @default_effort),
          refused_models: Keyword.get(opts, :refused_models, []),
          replaced_models: Keyword.get(opts, :replaced_models, %{}),
          registry: Keyword.get(opts, :registry),
          logged_out: Keyword.get(opts, :logged_out),
          # An interactive delegate's fixes: Escape through the Inlet, and its held
          # PermissionRequests answered through Intake (F-137's new-3).
          inlet: Keyword.get(opts, :inlet),
          press: Keyword.get(opts, :press),
          intake: intake,
          pending: %{},
          # An interactive delegate's marked lines found: {session id, uuid} to its byte offset.
          marks: %{},
          # The delegates idle with no report: row id to its idle state's key, when this
          # process first read it, and whether its parent was told.
          idle_bound: Keyword.get(opts, :idle_bound),
          # F-673: a running delegate with no tool call and no turn end for this long (ms) is
          # told to its parent once per stall; nil tells nothing. Its entries share `idle`.
          stall_bound: Keyword.get(opts, :stall_bound),
          name_room: Keyword.get(opts, :name_room),
          row_budget: Keyword.get(opts, :row_budget, @row_budget),
          # F-927 (`share/4`): what the steps of the settle under way share, by `:places`, `:files`
          # and `:mail`, each `:unread` when its part did not answer, nil outside a walk; and how
          # many settles in a row each part has not answered.
          read_bound: Keyword.get(opts, :read_bound, @read_bound),
          shared: nil,
          silent: %{},
          # The end of the bound the step under way reads within (`bounded/3`): a row's in a
          # settle, or a fix's call's; nil between them, when each read takes a step's 5 s.
          ends: nil,
          idle: %{},
          # F-437: a finished delegate's own end, past `end_bound:` from when this process
          # first read it quiet: row id to that state's key, the read's time, and whether its
          # stop was handed on.
          end_bound: Keyword.get(opts, :end_bound, @end_bound),
          quiet: %{},
          # F-834a: a finished delegate whose transcript read was cut: row id to the state it
          # was cut in, when it is read again, and that wait's length.
          rests: %{},
          # F-839: the later-turn reads of finished delegates in one settle share
          # `finished_budget:`. `reads`: row id to when its later turns were last read and its
          # rest key then; `pass`: what is left of the shared budget in the walk under way and
          # whether a row was left unread, nil outside it.
          finished_budget: Keyword.get(opts, :finished_budget, @finished_budget),
          chunk: Keyword.get(opts, :chunk, @chunk),
          reads: %{},
          pass: nil,
          # F-860b (`OneWake.tla`): `again_at`, when a settle is owed with no row's time (one
          # left a row unread, or a call untold), cleared as each settle starts; `wake`, the one
          # `:deadline` timer as `%{ref, at}`; `deadlines`, the waiting and calling rows'
          # deadlines read at each settle; within a settle, the rows it walked (`walked`, as
          # `{:row | :idle, id}`) and those it may walk again (`live`).
          again_at: nil,
          wake: nil,
          deadlines: %{},
          walked: nil,
          live: nil,
          # F-842: `tell`: what is left of a row step's reserve for its calls that hand on what
          # it read, and whether one ran out; nil outside a step. `untold`: a call of this settle
          # was not made or not answered, so its timer brings the next one.
          tell_reserve: Keyword.get(opts, :tell_reserve, @tell_reserve),
          tell: nil,
          untold: false,
          # F-543: an interactive delegate's report chain open with background work, past
          # `open_bound:` from when this process first read its latest turn so: row id to that
          # turn's key and the read's time.
          open_bound: Keyword.get(opts, :open_bound, @open_bound),
          open_work: %{},
          # The turns of a delegate's own told to its parent: row id to their keys. Mailbox
          # holds the keys; this only spares it a repeat at each cue.
          turns: %{},
          # An interactive delegate's reads of its transcript, as last read (F-261, F-257,
          # F-758): row id to `{:reading, uuid}` (the turns from the one `uuid` began,
          # `Fold.reading/2`) and `:place`, each `{stamp, value}`. Once the stamp moves, a reading
          # goes on with the new bytes (`read_more/5`). `keep/5` and `forget/2` end each.
          own: %{},
          # The messages an interactive delegate's turns answered, Mailbox settled: row id to
          # their uuids. Mailbox holds the keys, as for `turns`.
          answered: %{},
          # F-938 (`settle_word/5`): row id to the message whose word is settled, which only
          # spares `Mailbox` a repeat; the rows whose parent has asked for their end, `:asked`,
          # or `:unknown` once that stop could not tell; and since when a last reply that a
          # notice is to hold could not be read.
          worded: %{},
          # F-1098 (`undecided/3`): row id to the stop its `deadline` names: `{by, :asked}` while the
          # settle waits for it, or `{by, :refused}` once `Sessions` refused it. Memory only: after a
          # restart the row's deadline decides.
          stops: %{},
          # F-1084: the word stored for a row, `{uuid, reply, key}`, which its parent's end may
          # carry. Memory only: after a restart such a word wakes, as it did before.
          stored_words: %{},
          parent_ends: %{},
          word_cuts: %{},
          # F-608: the rows an earlier build left running behind a newer start are not yet
          # stopped (`repair/1`).
          repair: true,
          # F-810, `take_up/1`: the ids of the kept starts the first settle found and has not yet
          # taken up, nil once all are; a busy store leaves them to the next settle.
          take_up: nil,
          # F-654, the seat pass (`seats/1`): the newest Mailbox row id it has read, nil until
          # its first pass, which reads every name; and the names whose seat read did not
          # answer, read again at the next pass.
          seat_mark: nil,
          # F-877 (`RowMoves.tla`), each by `{:row | :idle, id}`, the walk's step of a row or the
          # idle pass's: `looked`, the signs its last whole step stood on; `owed`, those picked
          # and not yet whole; `mailed`, those whose last step asked `Mailbox`. `mail`: a
          # `mailbox` cue came that no settle has looked at.
          looked: %{},
          owed: MapSet.new(),
          mailed: MapSet.new(),
          mail: false,
          seat_names: MapSet.new(),
          # F-860: the timer that brings a seat pass that did not finish (`Queued.again/4`).
          seats_again: nil,
          again_after: Keyword.get(opts, :again_after, 5_000),
          # F-940 (`StartQueue.tla`'s `ready`): whether the start's own step is done, and the
          # timer that brings its next try.
          ready: false,
          ready_again: nil,
          long_settle: Keyword.get(opts, :long_settle, @long_settle)
        })

      # A start waiting for its lease when the Scheduler ends is refused: its queue is gone.
      s = Map.put(s, :scheduler_ref, s.scheduler && Process.monitor(s.scheduler))

      {:ok, s, {:continue, :settle}}
    else
      {_, reason} -> {:stop, reason}
    end
  end

  # F-393 (F-360's new-3): it never asks `Stream` for a read of every log, so a `Stream` with
  # no interval would fold nothing for it. The tree starts `Stream` before it, so the call
  # needs no process that was not already up; its bound is a start's, so a `Stream` busy in a
  # slow read of every log delays the start rather than failing it.
  # F-877: nor of `Transcripts` or a `Registry`: what only this process read would move no row,
  # and no cue would say that a process ended.
  defp reads_alone(answer, name) do
    case answer do
      {:ok, ms} when is_integer(ms) and ms > 0 -> :ok
      {:ok, _} -> {:refused, {:bad, name}}
      other -> other
    end
  end

  # With no `registry:` no step reads one, so there is none to refuse.
  defp registry_interval(nil), do: {:ok, 1}
  defp registry_interval(registry), do: Registry.interval(registry, timeout: @call)

  # The migration's hand-over: what `Sessions` takes before the old columns go.
  defp hand_over(_sessions, []), do: {:ok, 0}
  defp hand_over(sessions, entries), do: Sessions.adopt_tree(sessions, entries)

  # The calls to `Stream` and `Sessions` come after the start (F-739, "A start waits on
  # nothing"), before any message is read. A refusal stops this process, which its supervisor
  # restarts. An unknown, as by a busy store, leaves the whole step owed (F-940, `StartQueue.tla`'s
  # `UpBusy`): each part of it can run again, and until it is done no call or cue is served.
  @impl true
  def handle_continue(:settle, s), do: get_ready(s)

  defp get_ready(s) do
    case prepared(s) do
      :ok ->
        settle_first(%{s | ready: true})

      {:refused, reason} ->
        {:stop, reason, s}

      {:unknown, why} = unknown ->
        if s.ready_again == nil do
          Logger.warning(
            "Delegates: its start is not done: #{inspect(why)}; it tries again each " <>
              "#{s.again_after} ms, and calls answer {:unknown, :store_busy} until then"
          )
        end

        again = Queued.again(unknown, s.ready_again, :get_ready, s.again_after)
        {:noreply, %{s | ready_again: again}}
    end
  end

  # The interval is asked first, so a refusal changes no row. A resume this process's last life
  # claimed and never saw answered ended with its call; no claim of this life is made before.
  defp prepared(s) do
    with :ok <- reads_alone(Stream.interval(s.stream, timeout: @call), :stream_interval),
         :ok <- reads_alone(Transcripts.interval(s.transcripts), :transcripts_interval),
         :ok <- reads_alone(registry_interval(s.registry), :registry_interval),
         {:ok, _} <- hand_over(s.sessions, Table.old_tree(s.db)),
         :ok <- Table.rebuild(s.db),
         {:ok, upto} <- if(s.acts, do: Acts.newest(s.acts), else: {:ok, nil}),
         {:ok, _} <- if(upto, do: Acts.interrupt(s.acts, actor(s), upto: upto), else: {:ok, []}),
         do: :ok
  rescue
    _ in Store.Busy -> {:unknown, :store_busy}
  end

  defp settle_first(s) do
    # F-360 (F-355's new-4): no `Stream.read` first. It made every call to a restarted process,
    # a fix's among them, wait up to 5 s for it. The first settle reads `Stream`'s rows as last
    # folded, as every settle does; `Stream` reads each log on its own interval and cues what
    # it writes, and that cue settles again.
    # F-654: the seat pass's mark is in memory, so a new process's first pass reads every name:
    # a row stored before the restart still asks for its seat.
    GenServer.cast(self(), :seats)

    kept =
      for %{start: kept} = row <- Table.with_status(s.db, s.host, ["starting"]),
          kept != nil,
          do: row.id

    s = %{s | take_up: MapSet.new(kept)}
    s = merged(s)
    # `TrackerCue.tla`'s Started: the last start may have died after a row's write and before its
    # cue, so one cue with no ids, after this start's own writes, says to read every row.
    s.notify.(%{topic: "delegates:#{s.host}"})
    OnHost.started(s.on_host)
    {:noreply, s}
  end

  # F-646 (`StartQueue.tla`'s Up): a start queued for its lease keeps its request on its row
  # until the lease is granted, so a row still `starting` with a kept request never had its call
  # of `Sessions` made. Before the first settle, which would refuse it `interrupted` at its
  # deadline, each such row asks its lease again under its own request id and holder, with its
  # first ask's time, so it keeps its place: the `Scheduler` answers the lease granted under that
  # id, re-points the entry it still holds, or queues it again by that time. Its caller is gone,
  # so its parent is owed the outcome. A kept request with no account is an earlier build's, whose
  # call may have been made: that row settles as before.
  # Each row is a step (F-810), so a busy store keeps the rows before it, and the next pass leaves
  # them out. A row whose step met the busy store is taken up again: its request goes again under
  # its own id. Only rows the first settle found: a start of this life keeps its own wait. The
  # settle waits until every row is taken.
  defp take_up(%{take_up: nil} = s), do: {:ok, s}

  defp take_up(s) do
    rows =
      for %{start: kept} = row <- Table.with_status(s.db, s.host, ["starting"]),
          kept != nil and row.id in s.take_up,
          do: row

    taken = fn row, s -> taken_up(%{s | take_up: MapSet.delete(s.take_up, row.id)}, row) end
    with {:ok, s} <- steps(s, rows, taken), do: {:ok, %{s | take_up: nil}}
  end

  defp taken_up(s, row) do
    with {:ok, %{account: name} = request} when is_binary(name) <- request(row),
         {:ok, p} <- Map.fetch(s.projects, request.project) |> known(request.project),
         {:ok, account} <- Accounts.ready(s.accounts, name) do
      Logger.info(
        "Delegates: start #{row.id} (#{row.name}) asks again for the lease it waited for"
      )

      now = System.os_time(:millisecond)
      fields = [called_at: now, deadline: deadline(s, p), start_id: s.start_id]
      write(s, row, fields ++ [tell: request.parent])
      start = Map.merge(request, %{p: p, account: account, first: row.created_at})
      {:noreply, s} = began(leased(s, row_now(s, row.id), start, nil, false), nil)
      s
    else
      {:ok, _earlier_build} ->
        s

      {:refused, why} ->
        with {:ok, %{parent: parent}} when is_binary(parent) <- Table.request(row),
             do: write(s, row, tell: parent)

        elem(answered(s, row_now(s, row.id), {:refused, why}), 1)
    end
  end

  # The first settle and seat pass read every row, so a cue before them brings nothing (F-940).
  @impl true
  def handle_cast(_cue, %{ready: false} = s), do: {:noreply, s}
  def handle_cast(:cue, s), do: {:noreply, merged(s)}
  def handle_cast({:cue, topic}, s), do: {:noreply, merged(cued(s, topic))}

  def handle_cast(:seats, s) do
    Queued.take({:"$gen_cast", :seats})
    s = Skip.tick(__MODULE__, s, &seats/1)
    {:noreply, if(Skip.count(s).streak > 0, do: seats_again(s, :busy), else: s)}
  end

  # F-437: an own end whose stop was not made, or did not answer ok: while the delegate is still
  # in the state it was read in, the end is tried again. One whose stop was not asked is tried at
  # the next settle, and at the latest at a wake `@end_retry` from now. One whose stop was asked
  # waits for that wake (F-952): each try is a row in `Acts`, and its own cue would bring the next.
  def handle_cast({:own_end_failed, id, key, asked}, s) do
    case s.quiet[id] do
      %{key: ^key, stopped: true} = entry ->
        retry = retry_at(s, entry)
        s = put_in(s.quiet[id], %{entry | stopped: false, retry: retry, waits: asked})
        {:noreply, sooner(%{s | owed: MapSet.put(s.owed, {:row, id})}, retry)}

      _ ->
        {:noreply, s}
    end
  end

  # F-938: refused, it goes on, so what it owes is told as before. Unknown, its process may still
  # end by that stop, so the end stays the parent's until the row runs again (`settle_word/5`).
  # The cue that follows walks its row. F-1098: `by` is the stop, or nil (`handed/5`). A
  # refusal says that it does nothing more. One that answered unknown may be with `Sessions` still,
  # so its deadline stands.
  def handle_cast({:parent_end, id, by, reply}, s) do
    s =
      case reply do
        {:unknown, _} ->
          put_in(s.parent_ends[id], :unknown)

        _refused ->
          put_in(%{s | parent_ends: Map.delete(s.parent_ends, id)}.stops[id], {by, :refused})
      end

    {:noreply, %{s | owed: MapSet.put(s.owed, {:row, id})}}
  end

  # F-261: on a busy host cues come faster than a settle ends, and each queued cue would run a
  # whole settle of its own while a fix's call waits behind them all. A settle reads every row
  # afresh, so one settle answers every cue queued before it.
  # One settle answers every cue and every `:deadline` queued before its first read; one that
  # comes after brings one more (`model/tla/CueMerge.tla`, F-860). A wake whose timer fired is
  # taken as a cue is: the settle reads afresh.
  #
  # F-860b (`OneWake.tla`): the settle's end arms the one wake from what it keeps. A settle a
  # busy store skipped served nothing: its state is as at its start, and the least wait
  # brings the next. `again_at` is cleared as the settle starts, inside the tick, so a skip
  # keeps it.
  defp merged(s) do
    s = queued_cues(s)
    Queued.take(:deadline)
    SettleTime.start()
    t0 = s.clock.()
    %{skipped: before} = Skip.count(s)
    begun = fn s -> settle(%{s | again_at: nil, walked: MapSet.new(), live: nil}) end
    s = Skip.tick(__MODULE__, s, begun)
    long(SettleTime.finish(), s.long_settle)
    %{skipped: skipped} = Skip.count(s)
    s = if skipped > before, do: arm(s, s.clock.() + @least_wake), else: rewake(s, t0)
    %{s | walked: nil, live: nil}
  end

  # Every cue queued, as `Queued.take/1` takes the copies of one: here each keeps its topic.
  defp queued_cues(s) do
    receive do
      {:"$gen_cast", :cue} -> queued_cues(s)
      {:"$gen_cast", {:cue, topic}} -> queued_cues(cued(s, topic))
    after
      0 -> s
    end
  end

  # `RowMoves.tla`'s mail: kept until a settle looks, so one a busy store skipped keeps it.
  defp cued(s, "mailbox" <> _), do: %{s | mail: true}
  defp cued(s, _topic), do: s

  # The one wake at the soonest time kept, at least `@least_wake` from now; none when nothing
  # is kept. A time not after the settle's start, of a row it walked, it served.
  defp rewake(s, t0) do
    times = for {key, at} <- wake_times(s), at > t0 or not served?(s, key), do: at
    if times == [], do: arm(s, nil), else: arm(s, max(Enum.min(times), s.clock.() + @least_wake))
  end

  defp served?(_s, :again), do: false
  defp served?(s, key), do: MapSet.member?(s.walked, key)

  # Each time this process keeps, under its row's key: the idle and stall bounds (`idle`), the
  # open bound, a quiet end's bound or retry, a rest's end, a waiting or calling row's
  # deadline, a stop's, and `again_at`. Within a settle, only rows it may walk again count.
  defp wake_times(s) do
    live? = fn id -> s.live == nil or MapSet.member?(s.live, id) end

    idle =
      for {id, %{at: at, told: false}} <- s.idle,
          is_integer(at),
          live?.(id),
          do: {{:idle, id}, at}

    open = for {id, %{at: at}} <- s.open_work, is_integer(at), live?.(id), do: {{:row, id}, at}

    quiet =
      for {id, e} <- s.quiet, at <- List.wrap(quiet_at(s, e)), live?.(id), do: {{:row, id}, at}

    rests = for {id, %{until: at}} <- s.rests, live?.(id), do: {{:row, id}, at}
    deadlines = for {id, at} <- s.deadlines, live?.(id), do: {{:row, id}, at}
    stops = for {id, {at, :asked}} <- s.stops, live?.(id), do: {{:row, id}, at}
    again = if s.again_at, do: [{:again, s.again_at}], else: []
    Enum.concat([idle, open, quiet, rests, deadlines, stops, again])
  end

  defp quiet_at(_s, %{stopped: true}), do: nil
  defp quiet_at(_s, %{retry: at}) when is_integer(at), do: at
  defp quiet_at(s, entry), do: entry.since + s.end_bound

  # The one timer at `at` (the app's clock), replacing the last; nil cancels it. A timer at the
  # same time is kept while it is in time (`in_time?/2`).
  defp arm(%{wake: %{at: at} = wake} = s, at) do
    if in_time?(s, wake), do: s, else: rearm(s, at)
  end

  defp arm(s, at), do: rearm(s, at)

  defp rearm(s, at) do
    if s.wake, do: Process.cancel_timer(s.wake.ref)

    wake =
      if at, do: %{ref: Process.send_after(self(), :deadline, max(at - s.clock.(), 0)), at: at}

    %{s | wake: wake}
  end

  # The timer's wait runs in real time; `at` is on the app's clock. A pending timer is in time
  # when it fires no later than `at` reads on the app's clock now, within `@wake_slack` for the
  # whole milliseconds both round to. So a clock that jumped forward (a suspend, a correction)
  # arms it again, at what is left. A clock that went back makes the timer early: its settle
  # finds the time not yet come and arms again (`OneWake.tla`'s early `Fire`).
  defp in_time?(s, %{ref: ref, at: at}) do
    case Process.read_timer(ref) do
      left when is_integer(left) -> left <= max(at - s.clock.(), 0) + @wake_slack
      false -> false
    end
  end

  # A time kept by a step outside a settle moves the one wake sooner, never later: a timer at
  # or before it is kept while in time, and armed again at its own time when not. Within a
  # settle, its end arms the wake.
  defp sooner(%{walked: nil, wake: %{at: pending} = wake} = s, at) when pending <= at do
    if in_time?(s, wake), do: s, else: rearm(s, pending)
  end

  defp sooner(%{walked: nil} = s, at), do: arm(s, at)
  defp sooner(s, _at), do: s

  defp walked(%{walked: nil} = s, _key), do: s
  defp walked(s, key), do: %{s | walked: MapSet.put(s.walked, key)}

  # A row's deadline kept under its key, by a step that wrote it.
  defp keep_deadline(s, %{id: id, deadline: at}) when is_integer(at),
    do: sooner(put_in(s.deadlines[id], at), at)

  defp keep_deadline(s, _row), do: s

  # Once per settle, so the next live start shows how long one ran and what waited behind it.
  # Others count the lines by their start, so it stays as it is.
  defp long(%{total: total} = time, bound) when total > bound * 1000 do
    {:message_queue_len, queued} = Process.info(self(), :message_queue_len)

    Logger.warning(
      "Delegates' settle took #{div(total, 1000)} ms and left #{queued} messages queued: " <>
        SettleTime.line(time)
    )
  end

  defp long(_time, _bound), do: :ok

  # F-860: the queued `:seats` are taken, so a pass a busy store skipped, or one whose reads did
  # not all answer, arms one more after `again_after:`. Only a later `mailbox` cue would bring
  # it, and a free seat's message would wait until then.
  defp seats_again(s, outcome) do
    ref = Queued.again(outcome, s.seats_again, {:"$gen_cast", :seats}, s.again_after)
    %{s | seats_again: ref}
  end

  # The room the home leaves for the delegate's socket (`Config.name_room/1`, F-172), checked
  # before any row.
  defp fits(%{name_room: room}, name) when is_integer(room) and byte_size(name) > room,
    do: {:refused, {:bad, :name, {:longer_than, room}}}

  defp fits(_s, _name), do: :ok

  # The effort a start names (F-200): one of the levels `claude --effort` takes, or none. Checked
  # before any row, so a bad one writes nothing.
  defp effort_ok(nil), do: :ok

  defp effort_ok(effort),
    do: if(effort in ClaudeCLI.efforts(), do: :ok, else: {:refused, {:effort, effort}})

  # Before its start is done it answers from no row: never "there is none" (F-940).
  @impl true
  def handle_call(_request, _from, %{ready: false} = s),
    do: {:reply, {:unknown, :store_busy}, s}

  def handle_call(request, from, state) do
    case late(request) do
      nil -> Skip.call(state, fn -> handle_request(request, from, state) end)
      busy -> {:reply, busy, state}
    end
  end

  # F-738: a fix's call that reaches this process after its bound has passed waited behind other
  # work here: a settle's row step, or other fixes' acts, each with its own reads. Its caller has
  # given up or is about to, so it reads nothing and acts on nothing, and answers how long it
  # waited. Before, each such call still made every read, so ten ends at once fed the queue that
  # held them, and a read that found no time left answered `{:unknown, {:timeout, :acts}}`,
  # naming a read that never waited.
  defp late({:fix_state, _parent, _name, ends}), do: late(ends)
  defp late({:open_work, _parent, _name, ends}), do: late(ends)
  defp late({:report_waits, _name, _until, ends}), do: late(ends)
  defp late({:report_wakes, _name, ends}), do: late(ends)
  defp late({:fix, _parent, _name, _fix, _state, ends}), do: late(ends)

  defp late(ends) when is_integer(ends) do
    left = ends - now()
    if left <= 0, do: {:unknown, {:busy, 3 * @step - @room - left}}
  end

  defp late(_request), do: nil

  defp handle_request(
         {:start, parent, project, branch, model, brief,
          {options, meta, wait, effort, keep, claimed}, how},
         from,
         s
       ) do
    effort = effort || s.default_effort

    with :ok <- filled(s, parent, model, brief),
         :ok <- interactive_ok(s, how),
         # F-437: only an interactive delegate, whose session lives on for a person, is kept.
         true <-
           keep == false or (keep == true and how == :interactive) or {:refused, {:bad, :keep}},
         {:ok, options} <- given(options, effort, meta),
         {:ok, p, name} <- placed(s, project, branch),
         old = Table.latest_of(s.db, s.host, name),
         {:go, again} <- again(s, old, parent),
         :ok <- not_moving(s, parent),
         here = holding(s, parent, name),
         :ok <- OnHost.fits(s.on_host, s.db, {name, parent}, here, p.cap),
         picked = pick(s, nil, model: model),
         :ok <- picked_or_limited(picked),
         :ok <- if(again, do: replaced(s, old), else: leftovers(s, name)) do
      row = %{host: s.host, name: name, branch: branch, model: model, effort: effort}
      row = Map.merge(row, %{brief_uuid: Stream.uuid(), keep: if(keep, do: 1)})
      start = %{p: p, parent: parent, options: options, brief: brief, how: how, meta: meta}
      claim = &OnHost.claim(s.on_host, &1, {name, parent}, here, p.cap)

      case picked do
        {:ok, account} ->
          # StartAsked: the row first, as starting, with its brief's uuid; then the brief's row.
          row = Map.merge(row, %{deadline: deadline(s, p), start_id: s.start_id})

          with id when is_integer(id) <- Table.starting(s.db, row, claim) do
            announce(s, id)
            OnHost.tell(s.on_host, name)
            superseded(s, old)
            # F-708 (`Later.tla`'s Claim): the row claims the name, so no refusal comes early now.
            claimed.(id, name)
            leased(s, row_now(s, id), Map.put(start, :account, account), from, wait)
          else
            refused -> {:reply, refused, s}
          end

        # Limit.tla's StartRefusedAtLimit (F-196): every usable account is limited, so the row
        # waits for the soonest reset, its parent owed the outcome, and the caller is answered.
        # F-1074: or no account but the mains' own can take it, which its reason says.
        {:refused, {_limit_or_kept, until} = why} ->
          kept = Map.put(Map.delete(start, :p), :project, project)
          fields = Map.merge(held(s, why), %{tell: parent, start: kept})

          with id when is_integer(id) <- Table.waiting(s.db, Map.merge(row, fields), claim) do
            announce(s, id)
            OnHost.tell(s.on_host, name)
            superseded(s, old)
            row = row_now(s, id)
            s = keep_deadline(s, row)
            if fields.reason == nil, do: limited(s, row, project, until)
            answer = Map.put(%{started(row, nil) | account: nil}, :waiting, until)
            {:reply, {:ok, if(fields.reason, do: Map.put(answer, :reason, why), else: answer)}, s}
          else
            refused -> {:reply, refused, s}
          end
      end
    else
      # A refusal, or the answer of the delegate already there.
      answer -> {:reply, answer, s}
    end
  end

  # What a start on another host is refused for before its commit is fetched, and the function that
  # finds the commit (F-891). A repeated start is answered with the first one, before anything that
  # changes with time: its caller would read a refusal as "nothing started".
  defp handle_request({:base_for, host, parent, project, branch}, _from, s) do
    reply =
      with {:ok, _p, name} <- placed(s, project, branch),
           :new <- OnHost.already(s.on_host, host, name, parent),
           {:ok, _host} <- OnHost.host(s.on_host, host),
           do: {:ok, s.on_host.base}

    {:reply, reply, s}
  end

  defp handle_request(
         {:start_on, {host, commit}, parent, project, branch, model, brief,
          {options, meta, _wait, effort, keep, _claimed}, how},
         _from,
         s
       ) do
    effort = effort || s.default_effort

    reply =
      with :ok <- filled(s, parent, model, brief),
           true <- how == :headless or {:refused, {:not_on_a_host, :interactive}},
           true <- keep == false or {:refused, {:not_on_a_host, :keep}},
           {:ok, options} <- given(options, effort, meta),
           {:ok, variables} <- OnHost.variables(options),
           {:ok, p, name} <- placed(s, project, branch),
           # Both are read again: the fetch of the commit took its time.
           :new <- OnHost.already(s.on_host, host, name, parent),
           {:ok, there} <- OnHost.host(s.on_host, host),
           :ok <- not_here(again(s, Table.latest_of(s.db, s.host, name), parent)),
           :ok <- not_moving(s, parent),
           usable = &OnHost.logged_in(there, host, &1),
           {:ok, account} <- most_room(s, there.lend, model: model, usable: usable) do
        start = %{host: host, base: commit, name: name, parent: parent, project: project}
        start = Map.merge(start, %{branch: branch, model: model, brief: brief, effort: effort})
        start = Map.merge(start, %{meta: meta, account: account, variables: variables})
        start = Map.merge(start, Map.take(there, [:permission_mode, :viewer, :closed]))
        start = Map.put(start, :brief_uuid, Stream.uuid())
        clear = fn -> leftovers(s, name) end
        OnHost.ask(s.on_host, start, holding(s, parent, name), &has?(s, &1), p.cap, clear)
      end

    {:reply, reply, s}
  end

  defp handle_request({:answer_wait, id, choice, who}, _from, s) do
    reply =
      case row_now(s, id) do
        %{host: host, status: "waiting"} = row when host == s.host ->
          wait_answer(s, row, choice, who)

        %{host: host} when host == s.host ->
          {:refused, :settled}

        _ ->
          {:refused, :no_start}
      end

    {:reply, reply, s}
  end

  defp handle_request(:start_wait, _from, s) do
    waits = for {_, p} <- s.projects, do: Sessions.start_wait(@call, %{project: p})
    {:reply, Enum.max(waits, fn -> @call end) + @slack, s}
  end

  defp handle_request({:waiting, name}, _from, s) do
    reply =
      case Table.latest_of(s.db, s.host, name) do
        %{status: "waiting", tell: parent} when is_binary(parent) -> {:ok, parent}
        _ -> {:refused, {:no_delegate, name}}
      end

    {:reply, reply, s}
  end

  defp handle_request({:launch, name}, _from, s) do
    reply =
      with %{} = row <- Table.latest_of(s.db, s.host, name),
           %{project: project} <- agent(s, row),
           {:ok, p} <- Map.fetch(s.projects, project) |> known(project) do
        {:ok, launch(s, switched(s, row), p, how(agent(s, row)))}
      else
        {:refused, _} = refused -> refused
        _ -> {:refused, {:no_delegate, name}}
      end

    {:reply, reply, s}
  end

  defp handle_request({:go_on, name, text, key, resume?}, from, s) do
    row = Table.latest_of(s.db, s.host, name)
    agent = row && agent(s, row)

    with %{} <- agent || {:refused, {:no_delegate, name}},
         true <- word_status?(row, agent) or {:refused, {:status, row.status}},
         {:ok, live?} <- limited_turn(s, row, agent),
         # Before the word is stored: under this name it would go to the agent on the host.
         :ok <- OnHost.resumes(s.on_host, s.db, name) do
      if row.status == "finished",
        do: {:reply, finished_word(s, row, live?, text, key, resume?), s},
        else: running_word(s, row, agent, live?, {text, key, resume?}, from)
    else
      other -> {:reply, other, s}
    end
  end

  defp handle_request({:fix_state, parent, name, ends}, _from, s) do
    reply =
      case fixed_child(%{s | ends: ends}, parent, name) do
        {:ok, row, agent, fold} -> claimed(%{s | ends: ends}, row, agent, fold)
        {:starting, row} -> {:ok, starting(row)}
        {:waiting, row} -> {:ok, waiting(row)}
        refused -> refused
      end

    {:reply, reply, s}
  end

  defp handle_request({:open_work, parent, name, ends}, _from, s) do
    read = %{s | ends: ends}

    reply =
      case child(read, parent, name) do
        {:ok, %{report: "none"} = row, agent, fold} -> open_now(read, row, agent, fold)
        {:ok, _reported, _agent, _fold} -> {:ok, nil}
        {waits, _row} when waits in [:starting, :waiting] -> {:ok, nil}
        refused -> refused
      end

    {:reply, reply, s}
  end

  # `ReportWaits.tla`'s Say: the word names the turn that runs now.
  defp handle_request({:report_waits, name, until, ends}, _from, s) do
    now = s.clock.()

    reply =
      with true <- is_integer(until) and until > now and until <= now + @waits_most,
           {:ok, row, turn} <- running_turn(%{s | ends: ends}, name, now) do
        write(s, row, word_turn: turn, word_until: until)
        {:ok, :waits}
      else
        false -> {:refused, {:bad, :until}}
        none -> none
      end

    {:reply, reply, s}
  end

  # `ReportWaits.tla`'s Back and Woken. The word goes first: a row stored from then on wakes, and
  # the rows stored before are found after it. Its time stays, so a call cut between the two is
  # made again.
  defp handle_request({:report_wakes, name, ends}, _from, s) do
    case Table.latest_of(s.db, s.host, name) do
      nil ->
        {:reply, {:refused, {:no_delegate, name}}, s}

      %{word_until: nil} ->
        {:reply, {:refused, :no_word}, s}

      row ->
        said? = row.word_turn != nil or row.report_until != nil
        if said?, do: write(s, row, word_turn: nil, report_until: nil)

        wake =
          &Mailbox.wake_news(s.mailbox, name, row.word_until, since: row.word_turn, timeout: &1)

        reply =
          case bounded(%{s | ends: ends}, :mailbox_wake, wake) do
            {:ok, %{due: [_ | _] = ids}} -> {:ok, {:due, ids}}
            {:ok, %{in: true}} -> {:refused, :already_in}
            {:ok, _none} -> if said?, do: {:ok, :wakes}, else: {:refused, :no_word}
            unread -> unread
          end

        {:reply, reply, s}
    end
  end

  # The act only while the claimed state is the delegate's, read again in this step, and needs
  # the fix, for a caller that did not check it before its claim (F-149). A row still starting
  # takes only a stop (F-152). The read takes what is left of `ends`; the act its own bounds.
  defp handle_request({:fix, parent, name, fix, state, ends}, from, s) do
    read = %{s | ends: ends}

    case fixed_child(read, parent, name) do
      {:ok, row, agent, fold} ->
        case claimed(read, row, agent, fold) do
          {:ok, now} ->
            if compared(now, fix) == compared(state, fix),
              do: fix_claimed(s, read, {row, agent, fold}, fix, state, from),
              else: moved_since(now, fix, s)

          unknown ->
            {:reply, unknown, s}
        end

      {:starting, row} ->
        now = starting(row)

        cond do
          now != state -> moved(now, s)
          fix in @ends -> stop_starting(s, row, from)
          true -> {:reply, {:refused, {:not_started, "starting"}}, s}
        end

      # F-503b: its row is refused `stopped`, so the name may start again; the caller is the
      # parent and is answered here, so no notice is owed.
      {:waiting, row} ->
        cond do
          waiting(row) != state -> moved(waiting(row), s)
          fix in @ends -> stop_waiting(s, row, parent)
          true -> {:reply, {:refused, {:not_started, "waiting"}}, s}
        end

      refused ->
        {:reply, refused, s}
    end
  end

  @impl true
  def handle_info({ref, _answer} = message, s) when is_reference(ref) do
    {_ok_or_busy, s} = taken(message, s)
    {:noreply, s}
  end

  def handle_info(:deadline, s), do: {:noreply, merged(s)}
  def handle_info(:get_ready, s), do: get_ready(s)

  def handle_info({:lease, _request, _answer} = message, s) do
    {_ok_or_busy, s} = taken(message, s)
    {:noreply, s}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{scheduler_ref: ref} = s) do
    waiting = for {request, %{id: _} = w} <- s.pending, w[:start] || w[:seat], do: request

    s =
      Enum.reduce(waiting, s, fn request, s ->
        {:noreply, s} = handle_info({:lease, request, {:refused, :scheduler_ended}}, s)
        s
      end)

    {:noreply, s}
  end

  # F-757: an answer that meets a busy store is put back in this process's mailbox, and the
  # caller stops serving there. Left to raise from `handle_info`, it ended this process and every
  # call of `Sessions` under way in its tasks; within a settle's step it was lost with each start
  # served before it, whose waits the step's old state no longer had. Each try waits the store's
  # own busy bound, so a held store makes no busy loop.
  defp taken(message, s) do
    case Skip.write(__MODULE__, s, fn -> take(message, s) end) do
      {:busy, s} ->
        send(self(), message)
        {:busy, s}

      ok ->
        ok
    end
  end

  # The one answer of a call under way. Its task's monitor goes here, for an answer taken in a
  # settle too: a `:DOWN` left to come has no clause, and ended this process.
  defp take({ref, answer}, s) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case Map.pop(s.pending, ref) do
      {nil, _} ->
        s

      {%{id: id, from: from} = call, pending} ->
        s = %{s | pending: pending}
        if call[:act], do: Acts.answered(s.acts, call.act, answer)
        {reply, s} = answered(s, row_now(s, id), answer)
        if from, do: GenServer.reply(from, reply)
        answered_again(tell_now(s), id)
    end
  end

  # The one more answer to a queued lease: the start goes on, or is refused.
  defp take({:lease, request, answer}, s) do
    case Map.pop(s.pending, request) do
      # A finished delegate's ask for its next turn's seat (F-301).
      {%{seat: _, id: id}, pending} ->
        s = %{s | pending: pending}
        answered_again(seated(s, row_now(s, id), answer), id)

      {%{start: start, from: from, id: id}, pending} ->
        s = %{s | pending: pending}
        row = row_now(s, id)

        answered_again(lease_answered(s, row, start, from, answer), id)

      {nil, _} ->
        s
    end
  end

  # F-860b (`OneWake.tla`): a call's answer is written and announced on this part's own topic,
  # which brings no settle here, and a row with a call under way has no time in the one wake.
  # A row whose last call has ended keeps `again_at`, so the next settle walks it and keeps its
  # times again. One put back under way (`begin/4`) waits for that call's answer.
  defp answered_again(s, id) do
    if Enum.any?(Map.values(s.pending), &(&1.id == id)), do: s, else: again(s)
  end

  defp lease_answered(s, row, start, from, answer) do
    case answer do
      {:ok, _lease} ->
        Logger.info(
          "Delegates: start #{row.id} (#{row.name}) has its lease; its call of Sessions goes"
        )

        # The call of Sessions starts now: its agent row is told from an earlier one by it.
        write(s, row, called_at: s.clock.(), deadline: deadline(s, start.p))
        {:noreply, s} = began(begin(s, row_now(s, row.id), start, from), from)
        tell_now(s)

      {:refused, why} ->
        {:noreply, s} = began(reply(answered(s, row, {:refused, {:lease, why}})), from)
        tell_now(s)
    end
  end

  # A start with its lease: the brief is stored and marked for the start (`launch_first/3`),
  # then Sessions is called, which carries it: an interactive one's as its prompt, a headless
  # one's as the line it writes right after the hold.
  # F-646: a request kept on the row is cleared first, so a restart never takes up a start
  # whose call of `Sessions` may have been made; one cut before the call settles by its row's
  # deadline, as before (`StartQueue.tla`'s LeaseAnswered).
  defp begin(s, row, start, from) do
    if row.start, do: write(s, row, start: nil)

    with {:ok, _} <-
           Mailbox.brief(s.mailbox, start.parent, row.name, start.brief, row.brief_uuid)
           |> stored(),
         {:ok, launched} <- launch_first(s, row, start.how) do
      call = {start.parent, start.options, start.meta}
      {:noreply, call_sessions(s, row, start.p, start.account, call, from, launched)}
    else
      not_started -> reply(answered(s, row, {:refused, not_started}))
    end
  end

  # What `begin/4` or a refusal answers, handed to a caller that waited for a queued lease.
  defp began({:noreply, s}, _from), do: {:noreply, s}
  defp began({:reply, _reply, s}, nil), do: {:noreply, s}

  defp began({:reply, reply, s}, from) do
    GenServer.reply(from, reply)
    {:noreply, s}
  end

  # A pick that found an account, or refused at a limit (the start waits); any other refusal
  # refuses the start.
  defp picked_or_limited({:ok, _}), do: :ok
  defp picked_or_limited({:refused, {why, _}}) when why in [:allowance, :kept_for_mains], do: :ok
  defp picked_or_limited(other), do: other

  # Schedule.tla: the row is the lease's holder, written before the lease is asked for. `from`
  # is nil for a start that picked again at its reset (F-196): its caller was answered.
  defp leased(s, row, start, from, wait) do
    case lease(s, row, start.p.name, start.account, start[:first]) do
      {:ok, _lease} ->
        begin(s, row, start, from)

      {:queued, %{id: request} = queued} when wait and from != nil ->
        write(s, row, start: kept(start))
        {:noreply, put_in(s.pending[request], waiting(row, start, from, queued))}

      # Delegate.tla's Queued: the row says first that its parent is owed the outcome, then
      # the caller is answered; the one more answer of the lease comes to no caller.
      {:queued, %{id: request} = queued} ->
        write(s, row, tell: start.parent, start: kept(start))
        answer = %{started(row, nil) | account: start.account.name}
        answer = Map.put(answer, :queued, queued[:position])
        answer = if held = held(queued), do: Map.put(answer, :barred, held), else: answer
        {:reply, {:ok, answer}, put_in(s.pending[request], waiting(row, start, nil, queued))}

      not_granted ->
        reply(answered(s, row, {:refused, {:lease, lease_refusal(not_granted)}}))
    end
  end

  # F-1052: a hold of this host that keeps its own delegates waiting is said at once.
  defp held(%{barred: {:held, _why} = held}), do: held
  defp held(_queued), do: nil

  # F-646 (`StartQueue.tla`): a queued start's wait for its lease, in memory, and the request
  # kept on its row (`Table.request/1`), so a restart takes it up (`take_up/1`). The account
  # is kept by its name; the place last answered is kept for a second start's answer.
  defp waiting(row, start, from, queued) do
    %{id: row.id, from: from, parent: start.parent, name: row.name, start: start}
    |> Map.put(:position, queued[:position])
  end

  defp kept(start) do
    request = Map.take(start, [:parent, :options, :brief, :how, :meta])
    request = Map.merge(request, %{project: start.p.name, account: start.account.name})
    {:blob, :erlang.term_to_binary(request)}
  end

  defp lease(%{scheduler: nil}, _row, _p, _account, _first), do: {:ok, nil}

  # A start taken up after a restart asks under the same id, with its first ask's time
  # (`first`), so it keeps its place among its module's requests (`StartQueue.tla`'s Up).
  defp lease(s, row, project, account, first) do
    key = Work.key(s.host, row.id)

    request = %{
      # The row's start time too: a table made anew numbers its rows from 1 again.
      id: "delegate:#{key}:#{row.created_at}",
      class: :delegate,
      module: project,
      account: account.name,
      units: s.lease,
      holder: {"delegate", key}
    }

    request = if first, do: Map.put(request, :first, first), else: request
    named(:scheduler_lease, fn -> Scheduler.request(s.scheduler, request) end)
  end

  defp lease_refusal({:refused, why}), do: why
  defp lease_refusal({:unknown, why}), do: {:unknown, why}

  # The parent's cap, with the start of `name` in it: its delegates the tree holds, and its
  # starts under way here, whose agent row may not be written yet (a start a restart cut before
  # it reached `Sessions` never will). A name started again is counted once (StartAgain).
  # F-437 (`Delegate.tla`'s Active): a delegate whose report was taken holds no slot while it is
  # not busy, ended or not, so a parent is never refused for work that is done. One taken up
  # again (its report not yet delivered, a turn running, a row to it open: `quiet_state/4`'s
  # `:busy`) counts again; one whose state could not be read does not.
  # F-505: each holder comes with why it holds its seat, the first reason in the order below;
  # one in the tree whose agent row is still starting is named `:starting` too.
  defp holding(s, parent, name) do
    starting = for {_, %{parent: ^parent, name: n}} <- s.pending, do: {n, :starting}
    # A start that waits at a usage limit holds its place too (F-196).
    waiting =
      for %{tell: ^parent, name: n} <- Table.with_status(s.db, s.host, ["waiting"]),
          do: {n, :waiting}

    active = Enum.filter(Agents.delegates_of(s.agents, parent), &Agents.active?/1)

    done =
      for %{status: status, report: "taken", name: n} = row <-
            Table.latest_among(s.db, s.host, Enum.map(active, & &1.name)),
          status in Table.reported(),
          into: %{},
          do: {n, row}

    held =
      for %{name: n} = agent <- active,
          why = held_why(s, done[n], agent),
          why != nil,
          do: {n, why}

    Enum.uniq_by([{name, :new} | starting ++ waiting ++ held], &elem(&1, 0))
  end

  # The checks of a start that are the same on every host.
  defp filled(s, parent, model, brief) do
    if Enum.all?([parent, model, brief], &(is_binary(&1) and &1 != "")),
      do: ClaudeCLI.allowed(model, s.refused_models, s.replaced_models),
      else: {:refused, {:bad, :start}}
  end

  defp given(options, effort, meta) do
    with {:ok, options} <- Options.check(options),
         :ok <- effort_ok(effort),
         true <- meta == nil or is_map(meta) or {:refused, {:bad, :meta}},
         do: {:ok, options}
  end

  defp placed(s, project, branch) do
    with {:ok, p} <- Turn.check(s.projects, project, branch),
         name = Turn.name(p, branch),
         :ok <- fits(s, name),
         do: {:ok, p, name}
  end

  # Move.tla's NoStartWhileDraining: no delegate starts under a parent a move drains.
  defp not_moving(s, parent),
    do:
      if(Agents.moving?(Agents.get(s.agents, parent)),
        do: {:refused, {:moving, parent}},
        else: :ok
      )

  # A name goes to another host only once no delegate of it is left here. One whose process is gone
  # with no report counts too: its healer may still resume it.
  defp not_here({:go, false}), do: :ok
  defp not_here(_here), do: {:refused, {:taken, :here}}

  # A main session's name is taken whatever its state, and that of an ended agent while a move resumes it.
  defp has?(s, name) do
    agent = Agents.get(s.agents, name)
    agent != nil and (agent.kind != "delegate" or agent.move != nil or not Agents.free?(agent))
  end

  defp held_why(_s, nil, agent), do: if(Agents.starting?(agent), do: :starting, else: :active)
  defp held_why(s, row, agent), do: if(busy?(s, row, agent), do: :busy_after_report)

  defp busy?(s, row, agent),
    do: Agents.running?(agent) and quiet_state(s, row, agent) == :busy

  # A start idempotent per branch (`Delegates.Turn.again/3`): `{:go, false}` for a new start,
  # `{:go, true}` to start a name whose row has no report and whose process is gone, the
  # running delegate's answer, or a refusal.
  defp again(s, old, parent) do
    agent = old && agent(s, old)

    case Turn.again(old, agent, parent) do
      :new -> {:go, false}
      :again -> {:go, true}
      :already -> {:ok, Map.put(started(old, agent), :already, true)}
      {:refused, {:starting, _, _}} = refused -> earlier(s, old, agent, parent) || refused
      refused -> refused
    end
  end

  # F-646 (`StartQueue.tla`'s Start, OneLive): a start of a name whose row is still `starting`
  # answers that row, `again: true`, and writes nothing, so a caller that retried after
  # `unknown` gets the start it already made, not a second one. A queued row answers `queued:`,
  # its place as the `Scheduler` last answered it; one whose call of `Sessions` was made answers
  # `starting:`, the row's deadline. The row's parent is the one named in this process's wait
  # for its lease or its call, or in the agent row of its call. Another parent's is refused
  # `{:other_parent, name}`, and a row no read names a parent for stays `{:starting, …}`, as
  # does a resume under way.
  defp earlier(s, %{status: "starting"} = row, agent, parent) do
    wait = Enum.find(Map.values(s.pending), &(&1[:id] == row.id and is_binary(&1[:parent])))
    own = if agent && Agents.since?(agent, row.called_at), do: agent
    starter = (wait && wait.parent) || (own && own.parent)

    cond do
      starter == nil ->
        nil

      starter != parent ->
        {:refused, {:other_parent, row.name}}

      wait[:start] ->
        answer = %{started(row, nil) | account: wait.start.account.name}
        {:ok, Map.merge(answer, %{queued: wait.position, again: true})}

      true ->
        {:ok, Map.merge(started(row, own), %{starting: row.deadline, again: true})}
    end
  end

  defp earlier(_s, _row, _agent, _parent), do: nil

  # The start's answer, from its row and its agent row.
  defp started(row, agent) do
    answer = Map.take(row, [:id, :name, :brief_uuid])
    Map.merge(answer, %{session_id: agent && agent.session_id, account: agent && agent.account})
  end

  # A start of a name again: the old start's brief and word to go on never go in, so the new
  # process takes only its own. One in flight to the gone process settles first, from the
  # exit's evidence, and the start is refused until then.
  defp replaced(s, old) do
    Enum.reduce_while([old.brief_uuid, old.resume_uuid], :ok, fn
      nil, :ok ->
        {:cont, :ok}

      uuid, :ok ->
        case Mailbox.settle_row(s.mailbox, uuid) do
          {:ok, _} -> {:cont, :ok}
          {:refused, :no_message} -> {:cont, :ok}
          {:refused, {:not_queued, _sending}} -> {:halt, {:refused, {:in_flight, old.name}}}
          other -> {:halt, other}
        end
    end)
  end

  # F-608 (`Delegate.tla`'s StartAgain and ReplacedStops): a start over a running row, whose
  # process is gone (`:again`) or whose agent row ended (`:new`), makes that row history: no
  # settle walks it again, as it is no longer its name's latest. Left running, its owner
  # answered its lease live for ever and its seat leaked. So it stops in the step that writes
  # the new row: finished with no report, its reason `replaced`, its lease's work ended.
  defp superseded(s, %{status: "running"} = old),
    do: write(s, old, status: "finished", report: "unreported", reason: "replaced")

  defp superseded(_s, _old), do: :ok

  # F-608 (`Delegate.tla`'s RowsRepaired): the first settle after a start stops each row an
  # earlier build left running behind a newer start of its name, as a start again now does,
  # and logs it. A busy store stops it there, and the next settle goes on.
  defp repair(%{repair: false} = s), do: {:ok, s}

  defp repair(s) do
    latest = MapSet.new(Table.latest(s.db, s.host), & &1.id)
    rows = Enum.reject(Table.with_status(s.db, s.host, ["running"]), &(&1.id in latest))

    with {:ok, s} <- steps(s, rows, &repaired(&2, &1)), do: {:ok, %{s | repair: false}}
  end

  defp repaired(s, row) do
    superseded(s, row)

    Logger.warning(
      "Delegates: row #{row.id} (#{row.name}) was left running behind a newer start of its " <>
        "name; it is stopped as replaced, and its seat is released"
    )

    s
  end

  # A new start of a name (F-284): no process of it runs or will, so a row still queued to it is
  # an earlier start's that never ran (a brief a restart made due again after that start was
  # refused). It ends here, before this start's brief is stored: the launch marks the first row
  # due, which would carry that brief in this one's place. Mailbox takes this call before the
  # brief's, from the same process, so an unknown answer still ends them first.
  defp leftovers(s, name) do
    case Mailbox.ended(s.mailbox, name) do
      {:refused, why} -> {:refused, {:leftovers, why}}
      _ok_or_unknown -> :ok
    end
  end

  # Called: Sessions writes its own row first and runs on through a restart of this process.
  # A start names the parent and the options; a resume takes the agent row's. It carries the
  # row `launch_first/3` marked: an interactive one as its prompt, a headless one as the line
  # it writes right after the hold (F-152). `Mailbox` is told the answer.
  defp call_sessions(s, row, p, account, start, from, {how, launched}) do
    # A start's name may still have an earlier run's agent row, so only a resume reads it.
    runs = if match?({:resume, _, _}, start), do: switched(s, row), else: row
    launch = launch(s, runs, p, how)

    launch =
      case how do
        _ when launched == nil -> launch
        :interactive -> launch ++ [prompt: launched.text]
        :headless -> launch ++ [first: Map.take(launched, [:uuid, :text])]
      end

    mailbox = s.mailbox

    # Sessions takes the call only by the row's deadline less the slack (F-166): one taken in
    # time has written its agent row long before the row's deadline, at which Settled reads no
    # such row as a call that never reached Sessions; one taken later makes nothing.
    opts = [timeout: @call, caller_deadline: row.deadline - @slack]

    # The config is made in the task: the embedding app's `issue` may call a part that waits.
    task =
      Task.async(fn ->
        answer =
          with {:ok, mcp} <- s.mcp.(row.name) do
            launch = if mcp, do: launch ++ [mcp: mcp], else: launch

            case start do
              # A resume on another account than its agent row's copies the conversation first.
              {:resume, session_id, copy} ->
                with :ok <- copy.(),
                     do:
                       while_busy(row, opts[:caller_deadline], fn ->
                         Sessions.resume(s.sessions, row.name, account, session_id, launch, opts)
                       end)

              # A start that names no metadata keeps the row's (`Sessions.start/5`).
              {parent, options, meta} ->
                launch = launch ++ [parent: parent, options: options]
                launch = if meta, do: launch ++ [meta: meta], else: launch

                while_busy(row, opts[:caller_deadline], fn ->
                  Sessions.start(s.sessions, row.name, account, launch, opts)
                end)
            end
          end

        if launched, do: Mailbox.launched(mailbox, launched.id, answer)
        answer
      end)

    # A start holds its parent's seat from here, before Sessions writes its agent row
    # (Delegate.tla's CapHeld); a resume's agent row already names its parent.
    parent = with {parent, _, _} when is_binary(parent) <- start, do: parent, else: (_ -> nil)
    put_in(s.pending[task.ref], %{id: row.id, from: from, parent: parent, name: row.name})
  end

  # An interactive delegate runs Claude Code's terminal interface, as a main session does: role
  # `:parent`, kind `:delegate`, which keeps Remote Control off (F-275). The row's model and
  # effort go in at every launch, a resume's too (`switched/2`), and no effort is no flag.
  defp launch(s, row, p, how) do
    role = if how == :interactive, do: :parent, else: :delegate
    tree = %{project: p, branch: row.branch}
    effort = if row[:effort], do: [effort: row.effort], else: []
    [role: role, kind: :delegate, worktree: tree, model: row.model] ++ effort ++ s.launch
  end

  # A resume runs on what the agent's row says (F-1079): `set_model` and `set_effort` write it
  # there, while the delegate's row keeps the start's, which stands where the agent's has none.
  defp switched(s, row) do
    said = Map.take(agent(s, row) || %{}, [:model, :effort])
    Map.merge(row, Map.reject(said, fn {_, value} -> is_nil(value) end))
  end

  # The model the row's launches on. `launch/4` gives the row's own name: `Sessions` replaces it and
  # records the change.
  defp newest(s, row), do: ClaudeCLI.newest(row.model, s.replaced_models)

  # F-757 (`StartQueue.tla`'s Send, `Break_StartQueue_BusyUnknown`): a call whose first write met
  # a busy store made nothing, as `Sessions` writes its row first. Read as unknown, the start
  # waited for its row's deadline and was refused `interrupted`, with nothing in the log. The
  # task makes the call again, under the lease the row holds, until the last moment `Sessions`
  # takes one. Each try waits the store's own busy bound in `Sessions`, so no pause is added.
  # Past that moment the answer is a refusal, since no try made anything.
  # `{:unknown, :deadline}` is not made again (F-818, `StartQueue.tla`'s late Take): `Sessions`
  # wrote the agent row, and a second call is refused for it while its process runs. The row
  # stays starting, and Settled reads that agent row.
  defp while_busy(row, by, call, tries \\ 1) do
    case call.() do
      {:unknown, :store_busy} ->
        Logger.warning(
          "Delegates: the call of Sessions for row #{row.id} (#{row.name}) met a busy store, " <>
            "try #{tries}; nothing was made"
        )

        if System.os_time(:millisecond) < by,
          do: while_busy(row, by, call, tries + 1),
          else: {:refused, :store_busy}

      answer ->
        answer
    end
  end

  defp how(agent), do: if(agent && not Agents.headless?(agent), do: :interactive, else: :headless)

  # An interactive start needs the turn's reader. A brief of any length goes: one longer than
  # the launch's argument carries goes as a pointer to its file (F-155).
  defp interactive_ok(_s, :headless), do: :ok
  defp interactive_ok(%{registry: nil}, :interactive), do: {:refused, :no_registry}
  defp interactive_ok(_s, :interactive), do: :ok

  defp stored({:ok, _} = ok), do: ok
  defp stored(other), do: {:brief, other}

  # The first row due to the delegate, marked for the start the caller makes next, by the
  # row's deadline: by launch for an interactive one, and by stream for a headless one, which
  # writes its system/init only after it read a line (F-152; Delivery.tla's stream row for a
  # start). An interactive start may go with no row; a headless one would never be confirmed.
  defp launch_first(s, row, how) do
    via = if how == :interactive, do: :launch, else: :stream

    case Mailbox.launch(s.mailbox, row.name, row.deadline, via: via) do
      {:ok, %{id: _, text: _} = launched} ->
        {:ok, {how, launched}}

      {:ok, :none} when how == :interactive ->
        {:ok, {how, nil}}

      # Delivery.tla's MarkLost (F-284): the call gave up, and Mailbox may make the mark after
      # all. Nothing starts, so the mark is undone; Mailbox takes this call after that one,
      # whatever it answers here, and the refusal's `Mailbox.ended/3` after this one.
      {:unknown, _} = unknown ->
        Mailbox.launch_lost(s.mailbox, row.name, row.deadline)
        {:launch, unknown}

      other ->
        {:launch, other}
    end
  end

  # CallAnswered and Settled: a start or resume runs, and Mailbox delivers its turn's message; a
  # refused start is refused, and the rows to it end; a refused resume is the report. An
  # unknown answer leaves the row as it is, for Settled to decide.
  defp answered(s, row, {:ok, %{session_id: sid}}) do
    # The model `Sessions` launched, so the row no longer asks for one that is replaced (F-1054).
    write(s, row, status: "running", reason: nil, model: newest(s, row))
    # F-620 (`Delegate.tla`'s Wakes): a turn that ended before this answer had its cue spent
    # on a row still starting or busy with its call, and no part may write again. A cue to
    # this process makes the next settle read the row as running.
    GenServer.cast(self(), :cue)
    {{:ok, %{started(row, agent(s, row)) | session_id: sid}}, s}
  end

  defp answered(s, %{status: "starting"} = row, {:refused, why} = refused) do
    write(s, row, status: "refused", reason: why)
    named(:mailbox_ended, fn -> Mailbox.ended(s.mailbox, row.name) end)
    {refused, settle_row(s, row_now(s, row.id), agent(s, row))}
  end

  # The word's resume after a usage limit, refused: no report, and the row runs on, still at
  # its limit (`Delegates.Turn.next/2`), for the limit's healer to ask a person.
  defp answered(s, %{status: "going_on"} = row, {:refused, why} = refused) do
    write(s, row, status: "running", reason: why)
    {refused, s}
  end

  defp answered(s, row, {:refused, why} = refused) do
    text = "The delegate was killed before its last reply, and its resume was refused: "
    said = with {:kept_for_mains, at} <- why, do: Usage.kept_words(at)
    said = if is_binary(said), do: said, else: inspect(why)
    {refused, finish(s, row, "failed", {:notice, text <> said})}
  end

  defp answered(s, row, {:unknown, why} = unknown) do
    write(s, row, reason: why)
    s = keep_deadline(s, row)
    {unknown, s}
  end

  # Each name's latest row that may still move, with no call under way, read again; then the
  # running ones idle with no report, one row a step too. A fix's call that came meanwhile is
  # served after each row of either pass (`serve_fixes/1`), so it waits for one row, not the
  # whole settle; and a row's step is bounded in all by `row_budget:` (`budgeted/4`).
  # Each due wait and each row walked is a step (F-469): a busy store stops the settle at the
  # step it met and keeps the starts, marks and calls of the steps before it. Within one row's
  # step, a write after an outside act still goes back to the state before that row.
  # F-839: the finished rows are walked last, the longest unread first, and their later-turn
  # reads share one budget (`later/4`).
  defp settle(s) do
    settled =
      with {:ok, s} <- take_up(s),
           {:ok, s} <- repair(s),
           {s, waiting} = deadlines(s),
           {:ok, s} <- steps(s, waits(s, waiting), &walked(repick(&2, &1), {:row, &1.id})),
           {rows, agents} = moving(s),
           s = %{s | live: MapSet.new(rows ++ waiting, & &1.id)},
           s = forget(s, rows),
           s = %{s | pass: %{left: s.finished_budget, unread: false}, untold: false},
           {signs, s} = SettleTime.look(length(rows), fn -> look(s, rows, agents) end),
           walk = Enum.filter(rows, &owed?(s, :row, &1)),
           s = share(s, walk, idle_rows(s, rows), agents),
           {:ok, s} <- steps(s, in_turn(s, walk), &serve_fixes(walk_row(&2, &1, signs))) do
        # The rows read for the own turns are this settle's alone.
        s = Map.delete(s, :rows)
        s = idle(s, idle_rows(s, rows), signs)
        Skip.write(__MODULE__, s, fn -> tell_starts(s) end)
      end

    # The rows read for the own turns are this settle's alone, a stopped one's too, and so is
    # what its rows shared: a row it did not reach reads anew at the next (F-927).
    {_ok_or_busy, s} = settled
    %{s | shared: nil} |> Map.delete(:rows) |> unread_again()
  end

  # F-927 (`RowMoves.tla`'s PassReplies, PassFiles, PassMail): what the picked rows' steps read
  # of another process is read once for all of them, before the first step. On a host with 30
  # live delegates each step asked the same three processes for itself, and waited behind their
  # other callers each time.
  #
  # The order is each step's own: how far each transcript is read, then the session files, then
  # `Mailbox`. A step decides on these that nothing is due, or that something may be. What it
  # then does for good it reads again first (`acted/4`, `unmoved?/2`, `own_end_step/4`, a seat's
  # `closing`, a due notice): these reads are older than the step (TrustReply, TrustGone,
  # EndFromPass). A row, its agent and its hook events are always read at the step.
  #
  # Each read answers row by row, so a transcript or an account not read leaves its own rows
  # owed. A part that does not answer at all leaves every row that asks it owed, and brings the
  # next settle `@rest` after. Each has `read_bound:`, and a call queued meanwhile is served
  # after each, a start alone after the first row's step (`serve_fixes/2`).
  defp share(s, walk, idle, agents) do
    idle = if s.idle_bound || s.stall_bound, do: idle, else: []
    live = fn rows -> for row <- rows, agent = agents[row.name], do: {row, agent} end
    {walk, idle} = {live.(walk), live.(idle)}

    turns = for {row, agent} <- walk, reads_turns?(s, row, agent), do: agent
    s = shared(%{s | shared: %{}}, :places, turns, &read_places/2)

    asked = for {_row, agent} <- walk ++ idle, how(agent) == :interactive, do: agent.account
    accounts = if s.registry, do: Enum.uniq(asked), else: []
    s = shared(s, :files, accounts, &read_files/2)

    finished = for {%{status: "finished"} = row, _agent} <- walk, do: row
    quiet = for {row, agent} <- idle, may_idle?(s, agent), do: row
    shared(s, :mail, finished ++ quiet, &read_mail/2)
  end

  defp shared(s, _part, [], _read), do: s

  defp shared(s, part, of, read) do
    at = s.clock.()
    found = read.(%{s | ends: now() + s.read_bound}, of)
    s = put_in(s.shared[part], found)

    s = if found == :unread, do: part_unread(rest_again(s, at), part), else: part_read(s, part)
    serve_fixes(s, false)
  end

  defp part_read(s, part), do: %{s | silent: Map.delete(s.silent, part)}

  # Twice in a row is no slow moment: every row that asks it is still owed. Said once, until it
  # answers again.
  defp part_unread(s, part) do
    silent = Map.update(s.silent, part, 1, &(&1 + 1))

    if silent[part] == 2 do
      Logger.warning(
        "Delegates: a settle's one read of #{part_name(part)} was not answered twice in a row; " <>
          "every row that needs it waits for the next"
      )
    end

    %{s | silent: silent}
  end

  defp part_name(:places), do: "the transcripts"
  defp part_name(:files), do: "the session files"
  defp part_name(:mail), do: "Mailbox"

  # The rows whose step reads a transcript: a running one's report, a settled one's later turns.
  defp reads_turns?(s, row, agent) do
    how(agent) == :interactive and is_binary(agent.session_id) and
      not Agents.ended?(agent) and not Agents.moving?(agent) and
      (row.status == "running" or
         (row.status in ~w(finished failed) and not rests?(s, row, rest_key(s, row, agent))))
  end

  # The idle step asks `Mailbox` only of a delegate whose turn has ended.
  defp may_idle?(s, agent),
    do: Agents.headless?(agent) or match?({:ok, true}, interactive_turn(s, agent))

  # How far each of these agents' transcripts is read, by account and session: `{:ok, place}`,
  # `place` nil when the reader has none of it, or `:unread` for one it could not read.
  defp read_places(s, agents) do
    paths = Map.new(agents, &{place_key(&1), transcript_path(s, &1)})
    sessions = for {{account, sid}, {:ok, path}} <- paths, do: {account, sid, path}
    read = &Transcripts.read(s.transcripts, sessions, timeout: &1)

    with {:ok, %{failed: failed}} <- bounded(s, :transcript_read, read),
         reached when is_map(reached) <- places(s) do
      cut = for {account, sid, _why} <- failed, into: MapSet.new(), do: {account, sid}

      Map.new(paths, fn {key, path} ->
        read? = match?({:ok, _}, path) and key not in cut
        {key, if(read?, do: {:ok, reached[key]}, else: :unread)}
      end)
    else
      _unread -> :unread
    end
  end

  defp place_key(agent), do: {agent.account, agent.session_id}

  # The session files of these accounts, each `:unread` when its rows were not.
  defp read_files(s, accounts) do
    case registry_read(s) do
      {:ok, _} -> Map.new(accounts, &{&1, account_files(s, &1)})
      _unread -> :unread
    end
  end

  # The rows open to each of these rows' delegates, and the answer to each one's brief.
  defp read_mail(s, rows) do
    names = Enum.uniq(for row <- rows, do: row.name)
    keys = for %{brief_uuid: key} when is_binary(key) <- rows, uniq: true, do: key

    case bounded(s, :mailbox, &Mailbox.due(s.mailbox, names, keys, timeout: &1)) do
      {:ok, mail} -> mail
      _unread -> :unread
    end
  end

  # A row's transcript as the settle's one read left it; `:none` when that read was not for it.
  defp place(%{shared: %{places: %{} = places}}, agent),
    do: Map.get(places, place_key(agent), :none)

  defp place(%{shared: %{places: :unread}}, _agent), do: :unread
  defp place(_s, _agent), do: :none

  # The state in which a row's transcript is read once, for a step outside the walk or a row
  # whose session the walk's one read did not know. Its other reads are then its own.
  defp pin(s, agent) do
    if is_binary(agent.session_id) and place(s, agent) == :none,
      do: %{s | shared: %{places: read_places(s, [agent])}},
      else: s
  end

  # F-877 (`RowMoves.tla`'s Look): every row's signs, read once before the first step, and the
  # steps they pick put in `owed`: a row never walked, one whose sign differs from the one its
  # last whole step stood on, one whose time has come, one whose step asked `Mailbox` when a
  # `mailbox` cue came. A pick leaves `owed` only by a whole step (`stepped/4`), so a step cut,
  # or not reached in a settle a busy store stopped, is made again.
  #
  # A write after the look brings a cue of its own, and the sign kept is the one read before the
  # step, so the next look finds it moved. The sign only picks: a step reads all it decides on
  # again, a reply first and the session file after (NoOlderEnd). A sign its part did not answer
  # stands as it was kept (LookCut), and `@rest` later the next settle looks again.
  defp look(s, rows, agents) do
    now = s.clock.()
    {read, s} = signs(s, for(r <- rows, a = agents[r.name], do: a))
    signs = Map.new(rows, &{&1.id, sign(read, &1, agents[&1.name])})
    due = for {key, at} <- wake_times(s), at <= now, into: MapSet.new(), do: key

    picked =
      for row <- rows,
          kind <- if(runs?(row), do: [:row, :idle], else: [:row]),
          key = {kind, row.id},
          moved?(s, key, row, signs, due),
          do: key

    s = %{s | owed: MapSet.union(s.owed, MapSet.new(picked)), mail: false}
    unread? = Enum.any?(Map.values(read), &(&1 == :unread or :unread in Map.values(&1)))
    {signs, if(unread?, do: rest_again(s, now), else: s)}
  end

  # A row with a call of `Sessions` under way moves by that call and its deadline, and a report
  # still held is handed again: both are walked at every settle.
  defp moved?(s, {kind, _id} = key, row, signs, due) do
    (kind == :row and (row.status in Table.calling() or row.report == "held")) or
      MapSet.member?(due, key) or (s.mail and MapSet.member?(s.mailed, key)) or
      not same?(s.looked[key], signs[row.id])
  end

  defp same?(nil, _sign), do: false
  defp same?(kept, sign), do: kept == stands(sign, kept)

  # A sign with each part not read as it was kept.
  defp stands(sign, nil), do: sign
  defp stands(sign, kept), do: Map.merge(kept, Map.reject(sign, &match?({_, :unread}, &1)))

  defp owed?(s, kind, row), do: MapSet.member?(s.owed, {kind, row.id})

  # What each part holds of these agents' sessions: one read of a part, and of `Registry` one
  # an account. `:unread` for a part that did not answer.
  defp signs(s, agents) do
    {headless, interactive} = Enum.split_with(agents, &Agents.headless?/1)
    interactive = Enum.filter(interactive, &is_binary(&1.session_id))
    s = if headless == [], do: s, else: settle_rows(s)

    read = %{
      stream: if(headless == [], do: %{}, else: by_session(s.rows)),
      places: if(interactive == [], do: %{}, else: places(s)),
      hooks: hooks(s, for(a <- interactive, do: {a.account, a.session_id})),
      files: files(s, for(a <- interactive, uniq: true, do: a.account))
    }

    {read, s}
  end

  defp by_session({:ok, %{rows: rows}}), do: Map.new(rows, &{&1.session, &1})
  defp by_session(_unread), do: :unread

  defp places(s) do
    case named(:transcript_places, fn -> Transcripts.all_reached(s.transcripts) end) do
      {:ok, places} -> places
      _unread -> :unread
    end
  end

  defp hooks(%{intake: nil}, _sessions), do: %{}

  defp hooks(s, sessions),
    do: named(:intake_marks, fn -> IntakeTable.marks(s.intake.db, s.host, sessions) end)

  defp files(%{registry: nil}, _accounts), do: %{}

  defp files(s, accounts) do
    Map.new(accounts, fn account ->
      with {:ok, rows} <- account_files(s, account),
           do: {account, rows},
           else: (_ -> {account, :unread})
    end)
  end

  # `place` is this process's own, and `updated_at` moves with it.
  defp sign(read, row, agent) do
    own = %{row: Map.drop(row, [:place, :updated_at]), agent: agent}

    cond do
      agent == nil or not is_binary(agent.session_id) ->
        own

      Agents.headless?(agent) ->
        Map.put(own, :stream, found(read.stream, agent.session_id))

      true ->
        key = {agent.account, agent.session_id}

        file =
          with rows when is_list(rows) <- Map.get(read.files, agent.account),
               do: SessionsTurn.file(agent, rows)

        Map.merge(own, %{place: found(read.places, key), hook: found(read.hooks, key), file: file})
    end
  end

  defp found(:unread, _key), do: :unread
  defp found(map, key), do: Map.get(map, key)

  # The end of a step (`RowMoves.tla`'s StepEnd and StepCut), by what it noted of itself
  # (`note/1`). Whole: the look's sign is kept. A step that read nothing of something, or told
  # nothing of it, is owed, and one cut by a read or a call not answered has the timer too.
  defp stepped(s, key, signs, noted) do
    s = if :cut in noted, do: rest_again(s, s.clock.()), else: s
    set = if :mail in noted, do: &MapSet.put/2, else: &MapSet.delete/2
    s = %{s | mailed: set.(s.mailed, key)}

    if :cut in noted or :owed in noted do
      %{s | owed: MapSet.put(s.owed, key)}
    else
      looked = Map.put(s.looked, key, stands(signs[elem(key, 1)], s.looked[key]))
      %{s | owed: MapSet.delete(s.owed, key), looked: looked}
    end
  end

  # What the step under way notes: `:mail`, it asked `Mailbox`; `:cut`, a read or a call of it
  # was not answered; `:owed`, a refusal it asks of again at the next settle.
  defp note(what) do
    case Process.get(@noted) do
      nil -> :ok
      noted -> Process.put(@noted, [what | noted])
    end
  end

  defp unheard(s), do: noted(s, :cut)
  defp owe(s), do: noted(s, :owed)

  # Outside a step, as in a fix's answer, no one row is known to owe it: the next settle walks
  # every row again.
  defp noted(s, what) do
    note(what)
    if Process.get(@noted), do: s, else: %{s | looked: %{}}
  end

  defp heard({:unknown, _} = answer), do: tap(answer, fn _ -> note(:cut) end)
  defp heard(:unread), do: tap(:unread, fn _ -> note(:cut) end)
  defp heard(answer), do: answer

  # F-839: a settle's rows with its finished ones last, the longest unread first, so the shared
  # budget of their reads reaches each in turn over the settles. A row never read comes first.
  defp in_turn(s, rows) do
    {finished, other} = Enum.split_with(rows, &(&1.status in ~w(finished failed)))
    other ++ Enum.sort_by(finished, &last_read(s, &1))
  end

  defp last_read(s, row) do
    case s.reads[row.id] do
      nil -> {0, 0}
      %{at: at} -> {1, at}
    end
  end

  # F-839: a settle that left finished rows unread brings the next one by a timer of its own,
  # so each is read in turn whether a cue comes or not. One such timer at a time. F-842: so
  # does one that left something untold (`untold`).
  defp unread_again(%{pass: pass, untold: untold} = s)
       when untold or (is_map(pass) and pass.unread),
       do: again(%{s | pass: nil, untold: false})

  defp unread_again(s), do: %{s | pass: nil}

  defp steps(s, items, step), do: Skip.steps(__MODULE__, s, items, step)

  # F-344: a settle walks every row that may move, and each row's reads are bounded at a step
  # each, so on a busy host with many finished delegates one settle ran past the 15 s a fix's
  # state read waits, and a stop always answered unknown. Between two rows the settle serves a
  # fix's state read and a stop already queued, as `handle_call/3` would. A stop's act hands
  # `Sessions.stop/3` to a task, and a stop with no report writes its row `finished` first
  # (F-454), so a row the settle walks later is read again at its own step (`walk_row/2`).
  # F-636: a start waited for the whole settle too, and on a host with some 26 live delegates
  # whose steps each ran to their budget, a settle took minutes; with a cue queued ahead, a
  # start's call passed its caller's 300 s and the caller found no row at all. A start is now
  # served between two rows as well, and so are the answers that finish one: its queued
  # lease's (`{:lease, …}`) and its call of `Sessions` (`{ref, answer}` of a task in
  # `pending`, which a stop's act also is). A start writes only its own row and ends at most
  # the row it supersedes, which the settle reads again at that row's step. F-638: a free
  # seat's ask for a row just stored is served between two rows too (`seats/1`), since a
  # finished delegate's seat else waited for its own row's step, about 107 s in the field. The
  # ask writes only that row's seat fields, which its step reads again. A resume, a cue and any
  # other message still wait for the settle's end. `Team.tla`'s RowWalked, ReadInBound,
  # StartQueues and SeatQueues.
  #
  # F-927: nothing served here reads what the walk's rows share: it acts, and that is older.
  # Between those shared reads no row has had its step, so a start (`starts?` false) waits for
  # the first one, as before: a start right after a stop is refused until the step that ends
  # the stopped session.
  defp serve_fixes(s, starts? \\ true)

  defp serve_fixes(%{shared: %{} = shared} = s, starts?),
    do: %{serve_fixes(%{s | shared: nil}, starts?) | shared: shared}

  defp serve_fixes(s, starts?) do
    pending = s.pending

    receive do
      {:"$gen_call", from, {read, _parent, _name, _ends} = request}
      when read in [:fix_state, :open_work] ->
        serve_fixes(served(fn -> serve(request, from, s) end), starts?)

      {:"$gen_call", from, {:fix, _parent, _name, stop, _state, _ends} = request}
      when stop in @ends ->
        serve_fixes(served(fn -> serve(request, from, s) end), starts?)

      {:"$gen_call", from, {:start, _, _, _, _, _, _, _} = request} when starts? ->
        serve_fixes(served(fn -> serve(request, from, s) end), starts?)

      # F-901: a start asks this first, so it is served as the start is.
      {:"$gen_call", from, :start_wait} ->
        serve_fixes(serve(:start_wait, from, s), starts?)

      {ref, _answer} = message when is_reference(ref) and is_map_key(pending, ref) ->
        serve_answer(message, s, starts?)

      {:lease, request, _answer} = message when is_map_key(pending, request) ->
        serve_answer(message, s, starts?)

      # F-638: a row stored to a finished delegate whose seat is free; see `seats/1`.
      {:"$gen_cast", :seats} ->
        Queued.take({:"$gen_cast", :seats})

        case served(fn -> Skip.write(__MODULE__, s, fn -> seats(s) end) end) do
          {:busy, s} -> serve_taken({:busy, seats_again(s, :busy)}, starts?)
          written -> serve_taken(written, starts?)
        end
    after
      0 -> s
    end
  end

  # The row of an answer served between two rows is not one this settle read, so a cue brings the
  # next settle for it: `Sessions`' own cue may have come before this settle began (F-877).
  defp serve_answer(message, s, starts?) do
    GenServer.cast(self(), :cue)
    serve_taken(served(fn -> taken(message, s) end), starts?)
  end

  # What a settle served between two rows is no row's time and no part's: it has its own name.
  defp served(serve), do: serve |> then(&SettleTime.timed(:served, &1)) |> elem(0)

  # A busy store stops the serving: what is left is served at the next step, or on its own.
  defp serve_taken({:ok, s}, starts?), do: serve_fixes(s, starts?)
  defp serve_taken({:busy, s}, _starts?), do: s

  # A call served between two rows is no part of the walk: it reads with no shared budget.
  defp serve(request, from, s) do
    pass = s.pass

    case handle_call(request, from, %{s | pass: nil}) do
      {:reply, reply, s} ->
        GenServer.reply(from, reply)
        %{s | pass: pass}

      {:noreply, s} ->
        %{s | pass: pass}
    end
  end

  # F-355 (F-344's new-1): one interactive row's step made several reads, each bounded at 5 s,
  # so on a busy host it could pass the 15 s a fix's call waits, though the call waits one row
  # at most. Its reads now take what is left of one budget. A read with none left is not made
  # and answers as one that timed out, which every read here may already answer, so the step
  # decides nothing more and the row keeps what this process last folded of it (`own`,
  # `marks`, `turns`). The next cue walks it again.
  # F-622 (`Delegate.tla`'s EndedStays): the row is read at its step, not as the settle read it
  # at its start. A stop served between two rows writes it `finished`; walked as `running`,
  # with its process gone, it read as killed and was resumed.
  defp walk_row(s, row, signs) do
    {noted, s} =
      SettleTime.step(:walked, row.name, fn ->
        row = row_now(s, row.id)
        step = &{:walked, settle_row(&1, row, agent(&1, row))}
        noting(fn -> elem(budgeted(s, row, "", step), 1) end)
      end)

    key = {:row, row.id}
    s |> stepped(key, signs, noted) |> walked(key)
  end

  # What `step` noted, and its state. A busy store throws the step away, its notes with it.
  defp noting(step) do
    Process.put(@noted, [])
    s = step.()
    {Process.get(@noted), s}
  after
    Process.delete(@noted)
  end

  # One row's step within `row_budget:`: `step` gets the state with the budget's end and answers
  # what it found and the state after. Its calls that hand on what it read have a reserve of
  # their own (`telling/3`). Past the budget it is logged once.
  # F-842: steps ran 7 to 9 s past their budget with no read named in the log. The line names
  # each call of the step with the time it took, and the rest as `unbounded`: what the step did
  # in this process (a fold, the store), so a slow step says where its time went.
  defp budgeted(s, row, pass, step) do
    began = now()
    Process.put(@spent, [])
    tell = %{left: s.tell_reserve, stopped: false}
    {found, s} = step.(%{s | ends: began + s.row_budget, tell: tell})
    took = now() - began
    spent = Process.delete(@spent) || []

    if took > s.row_budget do
      Logger.warning(
        "Delegates: #{stepped(row, pass)} took #{took} ms of its " <>
          "#{s.row_budget} ms budget; its step ended with what was folded before: " <>
          spent(spent, took)
      )
    end

    {found, %{s | ends: nil, tell: nil}}
  end

  defp stepped(nil, pass), do: pass
  defp stepped(row, pass), do: "row #{row.id} (#{row.name})#{pass}"

  # Each call's time, the slowest first, summed by its name, then the rest of the step.
  defp spent(spent, took) do
    sums =
      Enum.reduce(spent, %{}, fn {step, ms}, sums -> Map.update(sums, step, ms, &(&1 + ms)) end)

    calls = for {step, ms} <- Enum.sort_by(sums, &(-elem(&1, 1))), do: "#{step} #{ms} ms"
    Enum.join(calls ++ ["unbounded #{took - Enum.sum(Map.values(sums))} ms"], ", ")
  end

  # Kept only while a row's step runs (`budgeted/4`); a call outside one is not counted.
  defp took(step, ms) do
    if step in @mail_steps, do: note(:mail)

    case Process.get(@spent) do
      nil -> :ok
      list -> Process.put(@spent, [{step, ms} | list])
    end
  end

  # F-877: a call or a fold of a step with no bound of its own, named in the budget's line. It
  # is given no less and no more time than before; only `unbounded` no longer holds it.
  defp named(step, call) do
    {answer, ms} = SettleTime.timed(step, call)
    took(step, ms)
    answer
  end

  # A read of another process within the step's bound: what is left of it, or, with none left,
  # no read and `{:unknown, {:timeout, step}}`, which a read that ran out answers too. Outside
  # a bounded step (`ends` nil) the read takes a step's 5 s and answers as it always has.
  # The settle's own line counts it all the same (F-903).
  defp bounded(%{ends: nil}, step, read),
    do: elem(SettleTime.timed(step, fn -> read.(@step) end), 0)

  # F-636: a read that runs out is named in the log with the time it was given, so a row's step
  # that ran to its budget says which read held it: the one given most of the budget.
  defp bounded(%{ends: ends}, step, read) do
    case ends - now() do
      left when left > 0 ->
        {answer, ms} = SettleTime.timed(step, fn -> read.(left) end)
        took(step, ms)

        case answer do
          {:unknown, {:timeout, ms}} when is_integer(ms) ->
            ran_out(step, left)

          # F-758: a reader that took the call past its deadline answers `:late`, unread.
          {:unknown, :late} ->
            ran_out(step, left)

          answer ->
            heard(answer)
        end

      _none ->
        heard({:unknown, {:timeout, step}})
    end
  end

  defp ran_out(step, left) do
    Logger.warning("Delegates: its read #{step} ran out of the #{left} ms it was given")
    heard({:unknown, {:timeout, step}})
  end

  # F-842: a call that hands on what the step read (Mailbox's `answered`, `notify`, `report`)
  # had its own 5 s, outside the step's budget. Bounded by what the reads left, a read that
  # ended just inside the budget would leave nothing to tell with, at every settle. So these
  # share a reserve of their own per step (`tell_reserve:`), and a step ends within its budget
  # plus that reserve. The first that runs out ends the telling of the step: no second slow
  # call to a slow Mailbox. A call not made answers `:not_made`, and every caller counts a
  # call not made or not answered as nothing told. Either marks it `untold`, so a timer brings
  # the next settle (`untold/1`). Outside a step (`tell` nil) a call takes a step's 5 s, as
  # before: a seat's notice when the Scheduler's answer comes as a message, for one.
  defp telling(%{tell: nil} = s, step, call) do
    {answer, _ms} = SettleTime.timed(step, fn -> call.(@step) end)
    {answer, untold(s, answer)}
  end

  defp telling(%{tell: %{stopped: false, left: left}} = s, step, call) when left > 0 do
    {answer, ms} = SettleTime.timed(step, fn -> call.(left) end)
    took(step, ms)
    # F-854: the reads' budget does not run while a call tells. Counted in it, a slow Mailbox
    # made a whole read look cut (`rested/3`), and a finished row with news untold rested 60 s.
    s = %{s | ends: s.ends + ms, tell: %{s.tell | left: left - ms}}

    case answer do
      {:unknown, {:timeout, n}} when is_integer(n) ->
        Logger.warning("Delegates: its call #{step} ran out of the #{left} ms it was given")
        {{:unknown, {:timeout, step}}, untold(put_in(s.tell.stopped, true))}

      {:unknown, _} = unknown ->
        {unknown, untold(s)}

      {:refused, _} = refused ->
        {refused, owe(s)}

      answer ->
        {answer, s}
    end
  end

  defp telling(s, _step, _call), do: {:not_made, untold(s)}

  # F-842: a call of a step that is no read and tells nothing read, within what the reads left;
  # with none left it is not made (`:not_made`). `untold/2` marks the settle for either.
  defp made(%{ends: nil} = s, step, call), do: bounded(s, step, call)

  defp made(s, step, call) do
    if s.ends - now() > 0, do: bounded(s, step, call), else: :not_made
  end

  defp untold(s, {:unknown, _}), do: untold(s)
  defp untold(s, :not_made), do: untold(s)
  defp untold(s, _answer), do: s

  # Within a row's step, the settle's end arms the timer for it (`unread_again/1`). Outside one
  # (`ends` nil), no settle's end may come, so it is armed here: a cue is never waited for.
  defp untold(%{ends: nil} = s), do: again(unheard(%{s | untold: true}))
  defp untold(s), do: unheard(%{s | untold: true})

  # The next settle 1 s from now, kept as `again_at` under the one wake (F-860b).
  defp again(s) do
    at = s.clock.() + @unread_again
    sooner(%{s | again_at: at}, at)
  end

  # Limit.tla's StartAtReset (F-196): a waiting start, at its deadline (the reset plus the
  # margin), whether a person answered `wait` or not, picks its account again (Pick) and asks
  # for its lease under the row's own request id. A newer limit makes it wait for that reset.
  # A pick refused otherwise refuses the row; one that read no reading decides nothing.
  # F-503b (`Stall.tla`'s Recheck): every settle, a `usage` cue's among them, also picks once
  # for the rows before their deadline, and an account with room makes them all due, so a
  # start never waits for a reset days away once an account's record reads room.
  # F-860b: the waiting and calling rows' deadlines, read at each settle: times the rows hold,
  # which the one wake counts. Answers the waiting rows too.
  defp deadlines(s) do
    statuses = ["waiting" | Table.calling()]
    rows = store_read(fn -> Table.with_status(s.db, s.host, statuses) end)
    now = s.clock.()

    kept =
      for %{deadline: at} = row <- rows,
          is_integer(at),
          into: %{},
          do: {row.id, wake_at(s, row, now)}

    {%{s | deadlines: kept}, Enum.filter(rows, &(&1.status == "waiting"))}
  end

  # F-932: a waiting row past its deadline was picked again and could not tell, so it wakes once
  # more at its bound, where a quiet instance with no cue still gives it up.
  defp wake_at(s, %{status: "waiting", deadline: at}, now) when at <= now, do: at + s.check_wait
  defp wake_at(_s, %{deadline: at}, _now), do: at

  defp waits(s, waiting) do
    now = s.clock.()
    {due, early} = Enum.split_with(waiting, &(&1.deadline <= now))

    # An account with room, or another reason to wait than its row says (F-1074): the app's
    # setting changed, or a main session took or left an account.
    ripe? = fn row ->
      case pick(s, nil, model: newest(s, row)) do
        {:ok, _} -> true
        {:refused, {:allowance, _}} -> row.reason != nil
        {:refused, {:kept_for_mains, _} = why} -> row.reason != Store.text(why)
        _none -> false
      end
    end

    due ++ Enum.filter(early, ripe?)
  end

  # What a waiting row holds of why it waits. F-1074: the time an account kept for the mains is
  # free again is not known, and the app gives no cue for its setting. So such a row asks again
  # within `check_wait:`, and a cue brings it sooner.
  defp held(s, {:allowance, until}), do: %{until: until, deadline: until + s.margin, reason: nil}

  defp held(s, {:kept_for_mains, until} = why) do
    ask = s.clock.() + s.check_wait
    deadline = if until, do: min(until + s.margin, ask), else: ask
    %{until: until, deadline: deadline, reason: Store.text(why)}
  end

  defp repick(s, row) do
    with {:ok, start} <- request(row),
         {:ok, p} <- Map.fetch(s.projects, start.project) |> known(start.project),
         {:ok, account} <- pick(s, nil, model: newest(s, row)) do
      # The call's time as `Table.starting/2` stamps it, which the agent row's start is read by.
      now = System.os_time(:millisecond)

      write(s, row,
        status: "starting",
        reason: nil,
        called_at: now,
        deadline: deadline(s, p),
        start_id: s.start_id
      )

      start = Map.merge(start, %{p: p, account: account})
      {:noreply, s} = began(leased(s, row_now(s, row.id), start, nil, false), nil)
      s
    else
      {:refused, {:allowance, until}} ->
        with true <- until != row.until,
             {:ok, start} <- request(row),
             do: limited(s, %{row | model: newest(s, row)}, start.project, until)

        write(s, row, [waited: nil] ++ Map.to_list(held(s, {:allowance, until})))
        keep_deadline(s, row_now(s, row.id))

      # A person's answer to its prompt stands while the reason does.
      {:refused, {:kept_for_mains, _} = why} ->
        fields = held(s, why)
        waited = if fields.reason == row.reason, do: row.waited
        write(s, row, [waited: waited] ++ Map.to_list(fields))
        keep_deadline(s, row_now(s, row.id))

      {:refused, {:usage, :unread}} ->
        again_or_refused(s, row)

      {:refused, why} ->
        write(s, row, status: "refused", reason: why)
        s

      {:unknown, _} ->
        again_or_refused(s, row)
    end
  end

  # Once per time waited for, so that the app can tell how often the limits held a start back.
  # The wait does not depend on it, so a ledger that cannot write it only loses the record.
  defp limited(%{acts: nil}, _row, _project, _until), do: :ok

  defp limited(s, row, project, until) do
    detail = [detail: %{project: project, model: row.model, until: until}]
    record = fn -> Acts.record(s.acts, actor(s), row.name, :limited, :verified, detail) end

    case named(:acts_record, record) do
      {:ok, _} ->
        :ok

      other ->
        Logger.warning("delegates: a wait for #{row.name} was not recorded: #{inspect(other)}")
    end
  end

  # `Limit.tla`'s PickUnsure (F-932): a pick whose checks could not tell decides nothing, so the
  # row asks again at the next pass, until its bound. The bound is read from the row, which a
  # restart keeps.
  defp again_or_refused(s, row) do
    bound = row.deadline + s.check_wait
    if s.clock.() >= bound, do: write(s, row, status: "refused", reason: {:unchecked, bound})
    s
  end

  defp wait_answer(_s, %{waited: by}, _choice, _who) when is_binary(by), do: {:refused, :settled}

  defp wait_answer(s, row, "wait", who) do
    write(s, row, waited: who)
    {:ok, :waiting}
  end

  defp wait_answer(s, row, "leave", who) do
    write(s, row, status: "refused", reason: "left", waited: who)
    tell_starts(s)
    {:ok, :left}
  end

  defp wait_answer(_s, _row, _choice, _who), do: {:refused, {:bad, :choice}}

  # The row's kept request, or the row refused for it (F-391): a request that does not read is
  # never taken as one of nils, which would name a wrong cause.
  defp request(row) do
    case Table.request(row) do
      {:ok, start} ->
        {:ok, start}

      {:refused, why} ->
        Logger.warning(
          "delegates: start #{row.id}'s kept request is #{why}: the start is refused"
        )

        {:refused, {:request, why}}
    end
  end

  # Delegate.tla's StartTold and StartCleared (F-170): a start that answered queued at once,
  # once its row has left starting with no call under way, is told to the parent its row names,
  # by a notice under the row's key, which Mailbox takes once; the row's mark is cleared after,
  # so a restart between the two tells nothing twice. A notice not taken stays owed for the
  # next settle.
  # After an answer's own acts: a busy store here must not serve that answer again (F-757).
  defp tell_now(s) do
    {_ok_or_busy, s} = Skip.write(__MODULE__, s, fn -> tell_starts(s) end)
    s
  end

  defp tell_starts(s) do
    busy = MapSet.new(Map.values(s.pending), & &1.id)

    for row <- store_read(fn -> Table.owed(s.db, s.host) end),
        row.status not in ["waiting" | Table.calling()],
        not MapSet.member?(busy, row.id),
        match?({:ok, _}, tell_start(s, row)),
        do: write(s, row, tell: nil)

    s
  end

  defp tell_start(s, row) do
    key = "start:#{s.host}:#{row.id}:#{row.created_at}"
    # A start that did not happen wakes: no report comes of it.
    wake = row.status == "refused" || :news
    opts = [key: key, kind: :notice, wake: wake, mode: :next_turn]
    notify = fn -> Mailbox.notify(s.mailbox, row.tell, start_text(row), opts) end

    named(:mailbox_start_told, notify)
  end

  defp start_text(%{status: "refused"} = row) do
    "Your delegate #{row.name}, #{queued(row)}, did not start: " <> refusal(row.reason) <> "."
  end

  defp start_text(row),
    do: "Your delegate #{row.name}, #{queued(row)}, has started. Its report comes as a message."

  # A row that waited at a usage limit keeps the reset it waited for (F-196).
  defp queued(%{until: until}) when is_integer(until),
    do: "which waited for a usage limit's reset at #{iso(until)}"

  defp queued(_row), do: "queued for a seat"

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # The reason as `Store.text/1` kept it; a lease's refusal names its retry time.
  defp refusal(reason) when is_binary(reason) do
    case JSON.decode(reason) do
      {:ok, ["kept_for_mains", at]} ->
        Usage.kept_words(at)

      {:ok, ["lease", [["held", why], at]]} when is_integer(at) ->
        "this host is held (#{why}) and starts no delegate; ask again after #{iso(at)}"

      {:ok, ["lease", [why, at]]} when is_integer(at) ->
        "the Scheduler refused its lease (#{why}); ask again after #{iso(at)}"

      {:ok, ["lease", why]} ->
        "the Scheduler refused its lease (#{JSON.encode!(why)})"

      _ ->
        reason
    end
  end

  defp refusal(nil), do: "no reason was kept"
  defp refusal(reason), do: to_string(reason)

  # The rows a settle looks at: each name's latest that may still move, with no call under way,
  # and the live agents by name. Those are read first (F-860c), and their names say which
  # settled rows to read. F-877:
  # one read a settle. It read every name's latest row twice, decoded each with its text and
  # blobs, and dropped nearly all: on a long-lived tree most have ended.
  #
  # F-344: a row not read here can no longer move. Its agent has ended, so no process of it
  # runs again, and its report, if it has one, is taken; or it was refused. Its status stays as
  # it is, so the delegate list and the cap show it as before. `Team.tla`'s Walked.
  defp moving(s) do
    agents = Map.new(store_read(fn -> Agents.live(s.agents) end), &{&1.name, &1})
    rows = named(:rows_moving, fn -> Table.moving(s.db, s.host, Map.keys(agents)) end)
    {not_called(s, rows), agents}
  end

  defp not_called(s, rows) do
    busy = called(s)
    Enum.reject(rows, &MapSet.member?(busy, &1.id))
  end

  defp called(s), do: MapSet.new(Map.values(s.pending), & &1.id)

  # The idle pass's rows, from the settle's one read: those running then, or with a call of
  # `Sessions` the walk may have settled. Each is read again at its step, which leaves one not
  # running. A row that begins to run between two rows of a settle has the next one, which its
  # answer brings (`serve_answer/3`).
  #
  # F-877: of those, the ones whose signs moved or whose time has come (`look/3`). An entry of a
  # row left out stands: nothing it was read from moved.
  defp idle_rows(s, rows) do
    not_called(s, Enum.filter(rows, &(runs?(&1) and owed?(s, :idle, &1))))
  end

  defp runs?(row), do: row.status in ["running" | Table.calling()]

  # What this process kept is kept only of the rows the settle read, and of those with a call
  # under way, which it left out.
  defp forget(s, rows) do
    ids = MapSet.to_list(called(s)) ++ Enum.map(rows, & &1.id)

    s =
      Enum.reduce(
        ~w(own turns answered worded stored_words parent_ends stops word_cuts quiet rests reads)a,
        s,
        fn key, s ->
          Map.update!(s, key, &Map.take(&1, ids))
        end
      )

    # A row that no longer runs has no idle state.
    running = for row <- rows, runs?(row), do: row.id
    keys = MapSet.new(for(id <- ids, do: {:row, id}) ++ for(id <- running, do: {:idle, id}))
    s = %{s | idle: Map.take(s.idle, running)}
    owed = MapSet.intersection(s.owed, keys)
    mailed = MapSet.intersection(s.mailed, keys)
    %{s | looked: Map.take(s.looked, MapSet.to_list(keys)), owed: owed, mailed: mailed}
  end

  # A delegate idle with no report (`Delegate.tla`'s BoundPasses and IdleTold): its row running
  # with no call under way, its turn ended by its kind's rule, and no row to it open in
  # `Mailbox`. Its idle state is the row with its fix state's offset, which any event of the
  # delegate moves, so a turn that starts ends the state. Past `idle_bound:`, from when this
  # process first read the state (a restart starts it again), the parent is told by a notice
  # stored under the state's key, which `Mailbox` takes once, so no restart tells it twice.
  # Nothing is done to the delegate. A read that fails decides nothing.
  #
  # F-360 (F-355's new-1): the pass is rows of the settle, as the walk's are. Each row is one step
  # within `row_budget:`, and a fix's call that came meanwhile is served after it, so the pass
  # holds a call one row at most. Not read from the walk's steps: a running row's step reads
  # neither `Mailbox`'s rows open to it nor, for an interactive one, its session files, and the
  # pass must read the rows as the walk left them, a row it finished being no longer running.
  #
  # F-627 (`Delegate.tla`'s IdleToldRunning): each row is read again at its step, as the walk's
  # is (`walk_row/2`). A stop served after an earlier row writes it `finished` while its
  # process still runs idle; stepped from the pass's copy, its parent was told "idle with no
  # report" of the delegate it had just ended. A row no longer running has no idle state.
  #
  # F-673 (`Watchdog.tla`): the same pass is the stall watchdog. A running row that is not idle
  # has a stall state, its fix state's offset too, which each tool call and each turn's end
  # moves. Past `stall_bound:` from this process's first read of the offset, the parent is told
  # once, under the stall's key; a new offset starts the time again, so a delegate that makes
  # progress is never told. Its notice wakes the parent, as a stall needs it.
  #
  # F-893 (`Watchdog.tla`'s Retry): a retry of the API moves the log's offset but is no progress.
  # So the offset of every state here is `Stream.Fold.progress/1`, in the pass's first read and
  # in the row's step alike: a retry between the two leaves the row due.
  #
  # F-877 (`Watchdog.tla`'s Look and Act): the pass reads the session files once for all its
  # rows, in a step of its own, and asks the `Scheduler` of no row whose bound is not due. That
  # first read may decide that nothing is due, or start a row's time. For a due row its step
  # reads the row's turn, its files and its lease waits again, and the notice stands on the
  # newer answer. Not answered, the first read decides nothing for a row it was for, and the
  # pass is made again after `@rest` by the one wake, whether a cue comes or not.
  defp idle(%{idle_bound: nil, stall_bound: nil} = s, _rows, _signs), do: s
  defp idle(s, [], _signs), do: s

  defp idle(s, rows, signs) do
    now = s.clock.()

    # F-757: each row is a step, so a busy store keeps what was served after the rows before it.
    # A pass it stops keeps the entries of the rows it did not reach.
    step = fn row, s ->
      key = {:idle, row.id}

      idled = fn ->
        {entry, s} = idle_step(s, row_now(s, row.id), now)
        s = if unanswered?(entry, now), do: untold(s), else: s
        if entry, do: put_in(s.idle[row.id], entry), else: drop_idle(s, row.id)
      end

      {noted, s} = SettleTime.step(:idle, row.name, fn -> noting(idled) end)

      s |> stepped(key, signs, noted) |> walked(key) |> serve_fixes()
    end

    {_ok_or_busy, s} = steps(s, rows, step)
    s
  end

  defp drop_idle(s, id), do: %{s | idle: Map.delete(s.idle, id)}

  # F-860b: a bound passed whose notice was not answered is owed. The settle marks it `untold`,
  # so its end keeps `again_at`: the row's time it walked is not served, and the next settle
  # tells. A refused notice, or an entry kept unread, keeps its next try in `at` instead.
  defp unanswered?(%{told: false, at: at}, now) when is_integer(at), do: at <= now
  defp unanswered?(_entry, _now), do: false

  # Kept as `again_at`, which any settle that ends answers. A sooner one stays. Not the least
  # wait: a read that keeps failing would bring a whole settle each second (F-860b).
  defp rest_again(s, now), do: %{s | again_at: min(s.again_at || now + @rest, now + @rest)}

  defp idle_step(s, %{status: "running"} = row, now),
    do: budgeted(s, row, " in the idle pass", &{idle_row(&1, row, now), &1})

  defp idle_step(s, _ended, _now), do: {nil, s}

  defp idle_row(s, row, now) do
    agent = agent(s, row)
    first = idle_state(s, row, agent, :first)

    case notice_due(s, row, first, now) do
      true -> idle_entry(s, row, agent, idle_now(s, row, agent), now)
      false -> idle_entry(s, row, agent, first, now)
      :rests -> s.idle[row.id]
    end
  end

  # F-960: an idle delegate whose report waits for the framework's work is not idle for nothing.
  # Nor is one that news waits for (F-1077): the notice would say nothing is due to it.
  defp idle_now(s, row, agent) do
    case idle_state(%{s | shared: nil}, row, agent, :now) do
      {:idle, offset, nil} = idle ->
        names = Map.get(s.open_work[row.id] || %{}, :names, [])
        if names == [], do: unless_due(s, row, idle), else: {:wait, offset, names}

      # `Watchdog.tla`'s WorkNotStall: its turn ended with work open, and the open bound ends that
      # wait. Without the bound, as after a brief's turn with no reply text, a stall is told.
      {:stall, offset, %{turn: :background, held: 0}} = stall ->
        if bounded?(s.open_work[row.id]), do: {:wait, offset, []}, else: stall

      state ->
        state
    end
  end

  # The stall read found no row but news before its bound, which `open_to/2` still counts.
  defp unless_due(s, row, {:idle, offset, nil} = idle) do
    case open_to(%{s | shared: nil}, row) do
      {:ok, []} -> idle
      {:ok, _news} -> {:wait, offset, []}
      _unread -> :unread
    end
  end

  defp bounded?(nil), do: false
  defp bounded?(%{key: {:ends, _at}, names: names}), do: names != []
  defp bounded?(_chain), do: true

  # Whether a notice is due by the pass's first read. `:rests` for a due row that waited for a
  # lease when last asked of: it is asked of again at its entry's `at`, and told nothing before.
  defp notice_due(s, row, {kind, offset, _why}, now) do
    bound = idle_bound(s, kind)

    case s.idle[row.id] do
      _ when bound == nil -> false
      %{key: {^kind, ^offset}, told: true} -> false
      %{key: {^kind, ^offset}, waits: true, at: at} when at > now -> :rests
      %{key: {^kind, ^offset}, since: since} -> now - since >= bound
      _new -> bound <= 0
    end
  end

  defp notice_due(_s, _row, _unread_or_busy, _now), do: false

  defp idle_bound(s, :idle), do: s.idle_bound
  defp idle_bound(s, :stall), do: s.stall_bound

  # A due row with an open run keeps its time and is told nothing.
  defp idle_entry(s, row, _agent, {:wait, offset, _open}, now) do
    key =
      with(
        %{key: {_kind, ^offset} = key} <- s.idle[row.id],
        do: key,
        else: (_ -> {:stall, offset})
      )

    {since, _told} = seen(s, row, key)
    %{key: key, since: since || now, told: false, waits: true, at: now + @rest}
  end

  defp idle_entry(s, row, agent, {kind, offset, why}, now) do
    case idle_bound(s, kind) do
      nil -> nil
      bound -> watched(s, row, agent, {kind, offset, why}, bound, now)
    end
  end

  # F-860b: an entry kept unread past its bound tries again after `@rest`, not at each least
  # wait, so a read that keeps failing brings no settle each second. A cue may try sooner.
  defp idle_entry(s, row, _agent, :unread, now) do
    entry = s.idle[row.id]
    if unanswered?(entry, now), do: %{entry | at: now + @rest}, else: entry
  end

  defp idle_entry(_s, _row, _agent, :busy, _now), do: nil

  defp watched(s, row, agent, {kind, offset, why}, bound, now) do
    key = {kind, offset}

    {since, told} = seen(s, row, key)

    # F-722: a run that ended after the first read moves the start to its end.
    start = Enum.max([since || now, min(after_wait(why), now)])

    # The bound's end is kept for the one wake (F-860b). A notice `Mailbox` refused, as for a
    # parent that has ended, is tried again after `@rest`: the answer does not change, and a
    # try each second would bring a whole settle each second. One not answered is owed
    # (`unanswered?/2`). `since` stays the bound's start, so the notice's text and key stay the
    # same.
    {told, at} =
      cond do
        told or now - start < bound ->
          {told, start + bound}

        true ->
          case tell(s, row, agent, kind, offset, why, now - start) do
            :told -> {true, start + bound}
            :refused -> {false, now + @rest}
            :unknown -> {false, start + bound}
          end
      end

    %{key: key, since: start, told: told, at: at}
  end

  defp seen(s, row, key) do
    case s.idle[row.id] do
      %{key: ^key} = entry -> {entry.since, entry.told}
      _ -> {nil, false}
    end
  end

  defp notice_answer({:ok, _}), do: :told
  defp notice_answer({:refused, _}), do: :refused
  defp notice_answer(_unknown), do: :unknown

  defp after_wait(%{after: at}) when is_integer(at), do: at
  defp after_wait(_why), do: 0

  # `{:idle, offset, nil}`; `{:stall, offset, why}` for a row that is not idle, `why` what the
  # stall notice names; `:busy` while a move is under way; or `:unread` when a read failed or ran
  # out of the row's budget. `read`: `:first`, on what the settle's rows share, by which a stall
  # names no lease wait; or `:now`, with nothing shared, which reads this row's files, its rows
  # in `Mailbox` and its lease waits again, before a notice.
  # `mine`: the parent's own rows that its end settles, which hold no end (F-1102).
  defp idle_state(s, row, agent, read, mine \\ []) do
    with false <- Agents.moving?(agent) and :busy,
         {:ok, fold} <- followed(s, agent),
         {:ok, turn} <- turn_state(s, agent, fold),
         held = Enum.count(Map.get(fold, :requests) || %{}, &match?({_, %{state: :held}}, &1)),
         {:ok, open} <- if(turn == :ended, do: waking_open(s, row), else: {:ok, []}) do
      open = open -- mine
      mark = Stream.Fold.progress(fold)
      why = %{turn: turn, held: held, open: length(open), retrying: fold[:retrying]}
      why = if lost?(fold), do: Map.put(why, :lost, fold.offset), else: why

      cond do
        # F-974: that its turn ended is from before its log was cut.
        turn != :ended or lost?(fold) -> waited(s, row, mark, why, read)
        open == [] -> {:idle, mark, nil}
        true -> waited(s, row, mark, why, read)
      end
    else
      :busy ->
        :busy

      _unread ->
        note(:cut)
        :unread
    end
  end

  # F-722, F-918 (`Watchdog.tla`'s WaitNotStall): a delegate whose run waits in the queue, or
  # whose job goes on, is not stalled, so it has no stall state (`{:wait, offset, open}`, never
  # told). Otherwise its stall counts from its last run's end (`after`), if that came later.
  defp waited(_s, _row, offset, why, :first), do: {:stall, offset, why}

  defp waited(s, row, offset, why, :now) do
    case open_runs(s, row) do
      {:ok, %{open: [_ | _] = open}} -> {:wait, offset, open}
      {:ok, %{ended: at}} -> {:stall, offset, Map.put(why, :after, at)}
      :unread -> :unread
    end
  end

  # The delegate's open runs, by the one reader that `Backgrounds` uses too (`Runs.Open`).
  defp open_runs(%{runs: nil}, _row), do: {:ok, %{open: [], ended: nil}}

  defp open_runs(s, row) do
    case bounded(s, :open_runs, &s.runs.(row.name, &1)) do
      {:ok, runs} -> {:ok, runs}
      _unread -> heard(:unread)
    end
  end

  # The turn's state by `Sessions.Turn`'s rule for its kind, `:ended` once it has ended.
  defp turn_state(s, agent, fold) do
    if Agents.headless?(agent),
      do: {:ok, SessionsTurn.headless(agent, fold)},
      else: with({:ok, turn} <- interactive_state(s, agent), do: {:ok, ended_state(turn)})
  end

  defp ended_state(turn) when turn in [:idle, :ended], do: :ended
  defp ended_state(turn), do: turn

  # Whether the turn has ended, by `Sessions.Turn`'s rule for its kind: a headless delegate's
  # `Stream` fold, an interactive one's session file (`interactive_turn/2`). A session file not
  # read is `:unread`, not a turn that runs, so it keeps the idle state's time.
  defp ended_turn(s, agent, fold),
    do: with({:ok, turn} <- turn_state(s, agent, fold), do: {:ok, turn == :ended})

  defp tell(s, row, agent, :idle, offset, nil, ms) do
    text =
      "Delegate #{row.name} is idle with no report: its turn ended at least " <>
        "#{div(ms, 1000)} s ago and nothing is due to it."

    key = "idle:#{s.host}:#{row.id}:#{offset}"
    notify = fn -> Mailbox.notify(s.mailbox, agent.parent, text, key: key, mode: :now) end
    notice_answer(named(:mailbox_notify, notify))
  end

  # `Watchdog.tla`'s StallToldOnce: the key names the row and its offset, so `Mailbox` takes
  # each stall once, across restarts, and a later stall of the same row is a new key.
  defp tell(s, row, agent, :stall, offset, why, ms) do
    text =
      "Delegate #{row.name} has stalled: no tool call and no turn end for at least " <>
        "#{div(ms, 1000)} s (the stall bound is #{div(s.stall_bound, 1000)} s); " <>
        stall_why(why) <> ". Read its status with look."

    key = "stall:#{s.host}:#{row.id}:#{offset}"
    opts = [key: key, mode: :now, wake: stall_wake(why)]
    notify = fn -> Mailbox.notify(s.mailbox, agent.parent, text, opts) end
    notice_answer(named(:mailbox_notify, notify))
  end

  # F-1069: a held permission request is news, as its prompt is. A lost log is told first.
  defp stall_wake(%{lost: _}), do: true
  defp stall_wake(%{held: n}) when n > 0, do: :news
  defp stall_wake(_why), do: true

  # F-974: every other reason is from before the cut, and only this end takes it.
  defp stall_why(%{lost: offset}) do
    "its event log lost its end, before byte #{offset}, up to which it was read, so nothing " <>
      "it does now is read and no plain end takes it; the operator's end with force: true does"
  end

  defp stall_why(%{held: n}) when n > 0, do: "it waits on #{n} permission request(s)"
  defp stall_why(%{open: n}) when n > 0, do: "its turn ended and #{n} row(s) to it wait to go in"

  defp stall_why(%{turn: :limited}), do: "it is at a usage limit"

  # F-893: only what the log says. The last try may have worked, its answer still on the way.
  defp stall_why(%{retrying: %{attempt: n, max: max, error: error}}) do
    "its last API request failed and was tried again " <>
      "(#{error}, attempt #{n || "?"} of #{max || "?"})"
  end

  defp stall_why(%{turn: :background}),
    do: "its turn ended with background work still running"

  defp stall_why(%{turn: turn}), do: "its turn reads #{turn}"

  # A process that `Stream`'s row says lives, while the place of its offset in the log is gone.
  defp lost?(%{gone: false, cuts: %{open: true}}), do: true
  defp lost?(_fold), do: false

  # Settled: by the agent row of this call (written at or after the call) once that row is
  # settled; with none past the deadline, the call never reached Sessions and is not made again.
  defp settle_row(s, %{status: status} = row, agent)
       when status in ~w(starting resuming going_on) do
    cond do
      Agents.since?(agent, row.called_at) and Agents.running?(agent) ->
        elem(answered(s, row, {:ok, agent}), 1)

      Agents.since?(agent, row.called_at) and Agents.free?(agent) ->
        elem(answered(s, row, {:refused, agent.reason || agent.status}), 1)

      Agents.since?(agent, row.called_at) ->
        s

      # F-757 (`StartQueue.tla`'s Reask): a start that keeps its request made no call, and with
      # no wait in memory its lease's answer has no one to go to. It asks again.
      status == "starting" and row.start != nil and unasked?(row) ->
        taken_up(s, row)

      s.clock.() >= row.deadline ->
        elem(answered(s, row, {:refused, cut_reason(row)}), 1)

      # F-593 (`Delegate.tla`'s CutSettled): a start called under an earlier start id called a
      # `Sessions` that has ended, so no request of it waits; with no agent row, none was taken.
      status == "starting" and cut?(s, row) ->
        cut(s, row)

      true ->
        s
    end
  end

  # A report: handed again while Mailbox has not taken it. The agent ends once no process of it
  # may live: a failed one at once, as it is never resumed again; a finished one once its report
  # was delivered to its parent, since only then is it stopped: by its parent (`end`), or by
  # itself once quiet past `end_bound:` (F-437, `own_end/3`). No process of it runs again. Its
  # report stays the parent's row.
  defp settle_row(s, %{status: status} = row, agent) when status in ~w(finished failed) do
    case undecided(s, row, agent) do
      :no -> settled_row(%{s | stops: Map.delete(s.stops, row.id)}, row, agent)
      :live -> reopened(s, row)
      {:under_way, by} -> put_in(s.stops[row.id], {by, :asked})
      :ending -> if asked?(s, row), do: %{s | stops: Map.delete(s.stops, row.id)}, else: s
    end
  end

  # A start refused after its call reached Sessions, its process gone (its init never came, and
  # Sessions stopped it): no process of it runs again, as of a failed one, so its agent row is
  # ended once free, and it no longer holds its parent's end or cap (F-153's new-7, `Team.tla`'s
  # RefusedEnded). A row Sessions itself refused is ended already; one whose call never reached
  # Sessions has no agent row of its own.
  defp settle_row(s, %{status: "refused"} = row, agent) do
    own? = is_integer(row.called_at) and Agents.since?(agent, row.called_at)

    if own? and Agents.free?(agent) and not Agents.ended?(agent) and not Agents.moving?(agent),
      do: ended(s, row),
      else: s
  end

  # A move under way ends the process and resumes it on another account itself: its end is not
  # a kill, and nothing of the row moves until the move is done.
  defp settle_row(s, row, agent) do
    entry = s.open_work[row.id]

    cond do
      orphan?(s, row, agent) ->
        orphaned(s, row, agent)

      gone_row?(row, agent) ->
        s |> live_row(row, agent) |> gone_bound(row, agent, entry)

      gone_entry?(entry) ->
        live_row(%{s | open_work: Map.delete(s.open_work, row.id)}, row, agent)

      true ->
        live_row(s, row, agent)
    end
  end

  defp gone_entry?(entry), do: match?(%{key: {:gone, _started}}, entry)

  # A running row whose process is gone, with no move that runs it again.
  defp gone_row?(%{status: "running"}, agent),
    do: Agents.free?(agent) and not Agents.moving?(agent)

  defp gone_row?(_row, _agent), do: false

  # F-1102 (`EndAtRest.tla`'s Bound): the step above resumes or settles such a row. One that it left
  # as it is waits for a read or a part's answer, and no cue has to come. Past `open_bound:` from
  # its first such step here it is settled failed. One at a usage limit is the limit's healer's.
  # `entry` is the row's from before the step, which may have put its own in that place.
  defp gone_bound(s, row, agent, entry) do
    with nil <- Agents.limit(agent),
         %{status: "running"} = row <- row_now(s, row.id) do
      {key, now} = {{:gone, agent.started_at}, s.clock.()}
      since = if entry[:key] == key, do: entry.since, else: now
      names = (s.open_work[row.id] || %{})[:names] || entry[:names] || []

      if now - since >= s.open_bound do
        s = finish(s, row, "failed", {:notice, gone_text(row, "it could not be read")})
        %{s | open_work: Map.delete(s.open_work, row.id)}
      else
        put_in(s.open_work[row.id], %{
          key: key,
          since: since,
          at: since + s.open_bound,
          names: names
        })
      end
    else
      _limited_or_decided -> s
    end
  end

  defp gone_text(row, why) do
    "Delegate #{row.name} has no process, and whether it left a report is not known: #{why}. " <>
      "No report will come. Its transcript may hold its last reply."
  end

  # F-1098 (`StopOwed.tla`): a stop writes its row ended before `Sessions` is asked, and may not
  # end the delegate. Whether it did is read from the agent row, never from how long it took:
  # `:no` once no process is left, or for a row no stop wrote; `:ending` while the process may
  # still end; `:live` when it runs and no stop is under way; `{:under_way, by}` when one is.
  # A row's `deadline` is its last stop's, and `Sessions` takes no stop past it, so after a
  # restart a passed one says that none is to come. A row stuck by an earlier build has its
  # start's deadline, long passed.
  defp undecided(s, %{status: "finished", deadline: by} = row, agent) do
    cond do
      not stop_wrote?(row) or Agents.free?(agent) -> :no
      not Agents.running?(agent) or Agents.moving?(agent) -> :ending
      under_way?(s, row) -> {:under_way, by}
      true -> :live
    end
  end

  defp undecided(_s, _row, _agent), do: :no

  defp under_way?(s, %{deadline: by} = row),
    do: stop_wrote?(row) and s.stops[row.id] != {by, :refused} and s.clock.() < by

  # A replaced row's agent row is a later start's.
  defp stop_wrote?(%{report: "unreported", reason: reason}), do: reason != "replaced"
  defp stop_wrote?(%{report: "held", taken_by: "forced"}), do: true
  defp stop_wrote?(_row), do: false

  defp asked?(s, row), do: match?({_by, :asked}, s.stops[row.id])

  # The stop did not end it: the row is as before the stop, and walked at once. A forced stop's
  # notice goes with it, since the report it stood for is owed again.
  defp reopened(s, row) do
    Logger.info(
      "Delegates: #{row.name} runs on after a stop that did not end it; its report is owed"
    )

    write(s, row, status: "running", report: "none", text: nil, taken_by: nil, reason: nil)
    ends = Map.delete(s.parent_ends, row.id)
    s = %{s | stops: Map.delete(s.stops, row.id), parent_ends: ends}
    row = row_now(s, row.id)
    settle_row(s, row, agent(s, row))
  end

  defp settled_row(s, %{status: status} = row, agent) do
    s = if row.report == "held", do: hand(s, row, answer(row)), else: s
    key = rest_key(s, row, agent)
    {read?, s} = if rests?(s, row, key), do: {false, s}, else: later(s, row, agent, key)

    cond do
      Agents.ended?(agent) or Agents.moving?(agent) ->
        s

      # Its seat is asked for at rest, and unread, too: a message to it waits for that.
      not read? ->
        seat(s, row, agent)

      not Agents.free?(agent) ->
        s |> seat(row, agent) |> own_end(row_now(s, row.id), agent)

      # F-454: a row stopped unreported has no report to wait for; its agent ends once free.
      # F-938: the word is told first, since an ended row is not walked again.
      status == "failed" or row.report == "unreported" or delivered?(s, row) ->
        if word_open?(s, row), do: owe(s), else: ended(s, row)

      true ->
        s
    end
  end

  # F-834a: a read of a finished delegate's later turns that ran out of its step's budget was made
  # again at every settle, each time from the start, and held the whole settle up for that
  # budget. Such a delegate rests: no read of its transcript, and no end of its own, which stands
  # on that read, until the rest is over or an event of its session (a turn begun or ended is
  # one) moves its state. A read skipped decides what an unread one does, nothing. In memory: a
  # restart reads it at once. F-834: a read is cut only when it took no chunk (`later_read/3`);
  # one that took a chunk goes on from its place at the next settle, with no rest.
  defp rest_key(s, %{status: "finished", report: "taken"}, agent) do
    with :interactive <- how(agent),
         true <- Agents.running?(agent),
         {:ok, %{offset: offset}} <- hooked(s, agent) do
      {agent.account, agent.session_id, offset}
    else
      _ -> nil
    end
  end

  defp rest_key(_s, _row, _agent), do: nil

  # F-839: a finished delegate's later turns, read in a settle's walk with what is left of the
  # budget all such reads share in it (`finished_budget:`). About 50 finished rows each ran out
  # of a 7.5 s row budget, so one settle took some 8 minutes, and a fix's call waited for up to
  # a row. With the shared budget spent, a row is not read in this settle: `{false, s}`. A row
  # whose session had an event since its last read (its rest key moved) is read within its
  # whole row budget, so a reply it gave is told as soon as before; a row with no read known,
  # as after a restart, shares the budget. Outside a walk (`pass` nil) each read is as before.
  # A read skipped decides nothing, as an unread one (F-834a).
  defp later(s, row, agent, key) do
    began = now()
    shared? = s.pass != nil and not Agents.ended?(agent) and not evented?(s, row, key)

    cond do
      shared? and s.pass.left <= 0 ->
        {false, owe(put_in(s.pass.unread, true))}

      shared? ->
        ends = s.ends
        s = %{s | ends: min(ends, began + s.pass.left)}
        {read, s} = later_read(s, row, agent)
        s = rested(s, row, key, read)
        s = %{s | ends: ends, pass: %{s.pass | left: s.pass.left - (now() - began)}}
        {true, read(s, row, key, began)}

      true ->
        {read, s} = later_read(s, row, agent)
        {true, s |> rested(row, key, read) |> read(row, key, began)}
    end
  end

  # F-834: a finished delegate's read of its transcript is cut (`:cut`) only when it took no
  # chunk, so its place did not move. A chunk taken moves it, and a read that met the file's
  # end with nothing new is finished, not cut: neither rests. Every other row's read is as
  # before, and has no rest key.
  defp later_read(s, row, agent) do
    reads? = how(agent) == :interactive and not Agents.ended?(agent)
    pinned = if reads?, do: pin(s, agent), else: s

    {read, after_read} =
      if placed?(row, agent),
        do: placed_turns(pinned, row, agent),
        else: {:read, later_turns(pinned, row, agent)}

    {read, %{after_read | shared: s.shared}}
  end

  defp evented?(_s, _row, nil), do: false
  defp evented?(s, row, key), do: match?(%{key: last} when last != key, s.reads[row.id])

  defp read(s, row, key, at), do: put_in(s.reads[row.id], %{at: at, key: key})

  defp rests?(_s, _row, nil), do: false

  defp rests?(s, row, key) do
    case s.rests[row.id] do
      %{key: ^key, until: until} -> s.clock.() < until
      _ -> false
    end
  end

  # The state is the one read before the cut read, so an event during it ends the rest.
  defp rested(s, row, key, read) do
    if key != nil and read == :cut do
      last = s.rests[row.id]
      ms = if match?(%{key: ^key}, last), do: min(last.ms * 2, @rest_most), else: @rest
      put_in(s.rests[row.id], %{key: key, until: s.clock.() + ms, ms: ms})
    else
      %{s | rests: Map.delete(s.rests, row.id)}
    end
  end

  # A kept request with no account is an earlier build's (`taken_up/2`), which settles as before.
  defp unasked?(row),
    do: match?({:ok, %{account: name}} when is_binary(name), Table.request(row))

  # What the call last answered stays in the refusal: `interrupted` alone hid it (F-757).
  defp cut_reason(%{reason: nil}), do: "interrupted"
  defp cut_reason(%{reason: why}), do: "interrupted; its call last answered #{why}"

  # The tree gives this process `Sessions`' pid, and a new start id means that whole tree
  # restarted: the `Sessions` the row's call went to ended, and the task that would have sent
  # it died with the `Delegates` that started it. A row with no start id was not stamped: unsure.
  defp cut?(%{start_id: now}, %{start_id: then}),
    do: is_binary(now) and is_binary(then) and now != then

  # The brief's mark for that start is undone first (`Delivery.tla`'s NoStart), or the next start
  # of the name would find it sending until the deadline. Not undone, the row waits for the next
  # settle, and at the latest for its deadline.
  defp cut(s, row) do
    lost = fn -> Mailbox.launch_lost(s.mailbox, row.name, row.deadline) end

    case named(:mailbox_launch_lost, lost) do
      {:ok, _} -> elem(answered(s, row, {:refused, "interrupted"}), 1)
      _not_undone -> unheard(s)
    end
  end

  defp live_row(s, row, agent) do
    with false <- Agents.moving?(agent),
         :headless <- how(agent),
         :ok <- start_checked(agent),
         {:ok, fold} <- followed(s, agent) do
      case Turn.next(row, fold) do
        {:finished, r} ->
          r = Map.put(r, :turn, Stream.Fold.same_turn(fold, Turn.uuid(row)))
          headless_ends(s, row, agent, fold, r)

        {:open, chain} ->
          headless_open(s, row, agent, fold, chain)

        {:cut, chain} ->
          open_work(s, row, headless_cut(row, chain), [])

        {:logged_out, why} ->
          logged_out(s, row, agent, why, fold)

        :exited ->
          exited(s, row, agent, fold)

        # Its turn is at a usage limit: no report and no resume here; the healer goes on.
        :limited ->
          s

        :waiting ->
          s
      end
    else
      :interactive -> interactive_row(s, row, agent)
      {:not_taken, why} -> not_taken(s, row, why)
      _unread -> s
    end
  end

  # What the reads of a report say of work still open. The state they leave is dropped: a read
  # for a caller moves nothing of the walk's.
  defp open_now(s, row, agent, fold) do
    if how(agent) == :headless do
      held = Map.get(s.open_work[row.id] || %{}, :names, [])

      case Turn.next(row, fold) do
        {:open, %{work: work} = chain} when work != %{} ->
          {:ok,
           %{open: Enum.uniq(names(chain) ++ held), reply: said(chain.reply.text), gone: false}}

        {:cut, chain} ->
          {:ok,
           %{open: Enum.uniq(names(chain) ++ held), reply: said(chain.reply.text), gone: true}}

        # With only the framework's work open, the last reply is the report.
        {:finished, r} when held != [] ->
          {:ok, %{open: held, reply: said(headless_text(r)), gone: false}}

        _none ->
          {:ok, nil}
      end
    else
      # The names the walk last read: a caller's read asks no part (F-960).
      names = Map.get(s.open_work[row.id] || %{}, :names, [])

      case s |> pin(agent) |> turn_of(row, agent, Turn.uuid(row)) do
        {{:ok, {:ok, %{open: open} = turn}}, _s} when open != [] or names != [] ->
          # With only the framework's work open, the last reply is the report (`gone/8`).
          gone = open != [] and Agents.free?(agent)
          {:ok, %{open: open ++ names, reply: Turn.chain_reply(turn), gone: gone}}

        {{:ok, _none}, _s} ->
          {:ok, nil}

        {unread, _s} ->
          unread
      end
    end
  end

  defp headless_text(%{outside: outside, text: text}),
    do: Turn.chain_reply(%{outside: outside, reply: said(text)})

  defp headless_text(%{text: text}), do: text

  defp said(""), do: nil
  defp said(text), do: text

  # F-943 (`Delegate.tla`'s OpenBound): the brief's turn ended with a command of its open, so its
  # result is progress, and the bound of an interactive one holds here too. With none open, the
  # turn that closes the chain runs or is about to, and its result is the report.
  defp headless_open(s, _row, _agent, _fold, %{work: work}) when work == %{}, do: s

  defp headless_open(s, row, agent, fold, chain) do
    act = fn s ->
      held = Map.get(s.open_work[row.id] || %{}, :names, [])
      headless_bound(s, row, agent, fold, said(chain.reply.text), names(chain) ++ held)
    end

    bounded_open(s, row, {:work, length(chain.own)}, {s.open_bound, &named_runs/2, act})
  end

  defp headless_bound(s, row, agent, fold, reply, names) do
    cond do
      not fold.idle -> s
      still(s, agent, fold) == :ok -> open_work(s, row, bound_notice(s, row, reply, names), [])
      true -> owe(s)
    end
  end

  defp bound_notice(s, row, reply, names),
    do: open_notice(row, reply, names, {:bound, s.open_bound})

  # F-975 (`Delegate.tla`'s Looks, LastStands, OpenBound): what `after_ends/5` is for an interactive
  # one. Its brief has a result, and a run, a job or a held wait of its may not have ended. The
  # result is in the stored fold, so nothing is kept of it here: a restart asks again.
  defp headless_ends(s, row, agent, fold, r) do
    now = s.clock.()
    entry = open_entry(s, row, {:ends, :result}, now, @rest)
    moved = fold.idle and entry[:stamp] != fold.offset

    cond do
      fold.gone ->
        headless_gone(s, row, r, fold)

      resting?(entry, now, moved) ->
        put_in(s.open_work[row.id], entry)

      true ->
        # Asked while a turn runs, it is asked again at that turn's end.
        stamp = if fold.idle, do: fold.offset, else: :running
        headless_ask(s, row, agent, {fold, r}, Map.merge(entry, %{asked: now, stamp: stamp}))
    end
  end

  # The parts first and Mailbox's rows after, as `ask_ends/5` says. The fold is older than both, so
  # an end taken since it was read is still untaken here, and a run begun since is open.
  defp headless_ask(s, row, agent, {fold, r}, %{asked: now} = entry) do
    keep = &put_in(&1.open_work[row.id], Map.merge(entry, &2))

    with {:ok, work} <- framework_work(s, row),
         {:ok, rows} <- end_rows(s, row, Turn.uuid(row)) do
      {state, untaken} = Turn.ends(row, fold, r, rows)
      keep = &keep.(&1, Map.put(&2, :stamp, mark_stamp(entry, untaken)))
      {reply, own} = headless_state(state)
      names = own ++ work.runs ++ work.waits ++ Enum.map(untaken, &Turn.end_name(&1.key))
      since = max(entry.since, min(work.ended || 0, now))
      kept = %{names: names, since: since, waits: false}

      cond do
        # Its turn is at a limit or its login is lost: the healer goes on with it.
        untaken != [] and Stream.Fold.limited?(fold.last_result) ->
          keep.(s, Map.put(kept, :at, now + @rest))

        why = untaken != [] && Stream.Fold.logged_out(fold.last_result) ->
          logged_out(s, row, agent, why, fold)

        # A run's own time is not counted.
        work.runs != [] ->
          keep.(s, %{names: names, since: now, waits: true, at: now + @rest})

        names != [] and now - since < s.open_bound ->
          keep.(s, Map.put(kept, :at, min(since + s.open_bound, now + @rest)))

        own != [] or work.waits != [] ->
          s = keep.(s, Map.put(kept, :at, now + @rest))
          headless_bound(s, row, agent, fold, reply, names)

        true ->
          headless_report(s, row, state)
      end
    else
      _unread -> keep.(s, %{at: now + unread_rest(s, now), stamp: :unread})
    end
  end

  defp headless_state({:finished, r}), do: {said(headless_text(r)), []}
  defp headless_state({:open, chain}), do: {said(chain.reply.text), names(chain)}

  defp headless_report(s, row, {:finished, r}) do
    report = {:reply, headless_text(r), Map.merge(r, Turn.ran(r))}
    s = finish(s, row, "finished", report, "result")
    %{s | open_work: Map.delete(s.open_work, row.id)}
  end

  # No turn comes any more: the last reply is the report, with the ends its turns took.
  defp headless_gone(s, row, r, fold) do
    with {:ok, rows} <- gone_rows(s, row, Turn.uuid(row)) do
      case Turn.ends(row, fold, r, rows) do
        {{:open, chain}, _untaken} ->
          open_work(s, row, headless_cut(row, chain), [])

        # A process that is gone wakes its parent, whatever the app said (F-1104).
        {{:finished, r}, _untaken} ->
          headless_report(s, row, {:finished, Map.put(r, :began, nil)})
      end
    else
      _unread -> unheard(s)
    end
  end

  defp headless_cut(row, %{work: work} = chain) when work == %{} do
    "Delegate #{row.name} has no report: its work had ended, and its process went before the " <>
      "turn that would report it did. " <> last_reply(said(chain.reply.text))
  end

  defp headless_cut(row, chain),
    do: open_notice(row, said(chain.reply.text), names(chain), :gone)

  defp names(%{work: work}), do: for({_id, name} <- work, do: name || "a background command")

  defp interactive_row(s, row, agent) do
    settled = s |> pin(agent) |> settle_interactive(row, agent) |> later_turns(row, agent)
    %{settled | shared: s.shared}
  end

  # F-893: `Sessions` checks a headless start before its turn is read here. A process with its
  # hooks off also ends on "Not logged in", which would mark a healthy account.
  defp start_checked(%{status: status}) when status in ~w(starting unknown), do: :unconfirmed

  defp start_checked(agent) do
    case StartCheck.failure(agent.reason) do
      nil -> :ok
      why -> {:not_taken, why}
    end
  end

  # A resume that failed so is the report, and is not made again: the next would fail as it did.
  defp not_taken(s, row, why) do
    text =
      "Delegate #{row.name} was ended at its start: #{StartCheck.text(why)}. " <>
        "No report will come, and it is not resumed again."

    write(s, row, reason: why)
    finish(s, row, "failed", {:notice, text})
  end

  # `Login.tla`'s Read for a headless delegate (F-570): the account is marked, then the turn
  # ends failed in the same settle, so the parent never takes the line as a report. The mark
  # comes first: an unknown answer leaves the row running, and the next cue marks again, which
  # `Logins.lost/4` keeps as one prompt. A line no table knows is logged once, as the row ends
  # (F-857).
  defp logged_out(s, row, agent, why, fold) do
    case mark_lost(s.logged_out, agent.account, why) do
      {:unknown, _} ->
        unheard(s)

      marked ->
        unknown_line(row, fold)

        text =
          "Delegate #{row.name} stopped: account #{agent.account} lost its login " <>
            "(#{why}), and its turn ended on \"Please run /login\". No report will come. " <>
            "Once the account is logged in again, resume it, once, to go on." <> mark_note(marked)

        write(s, row, reason: {:logged_out, why})
        finish(s, row, "failed", {:notice, text})
    end
  end

  defp unknown_line(row, fold) do
    text = get_in(fold, [:last_result, :text])

    with {:unknown, _} <- CodingAgentFramework.Stream.Fold.lost_reason(text),
         do:
           Logger.warning(
             "Delegate #{row.name} lost its login on a line no table holds: #{inspect(text)}"
           )
  end

  # The parent's resume of a delegate failed on a lost login (F-582, `Login.tla`'s Resume), the
  # only way back: caf resumes nothing by itself. Its own account only, read now: while the
  # account is marked, `usable:` refuses `{:login, :lost}` and nothing is written. Else the row
  # runs again with no report, its one resume counted, and its turn moves to a word to go on,
  # as a limit's healer's (`go_on/5`): a live process takes the word into its ended turn, whose
  # request reads the new login; a gone one is resumed with it as its first line.
  defp resume_lost(s, row, agent, fold, from) do
    # Its stream says whether the process is still there; an agent row may still read running.
    live? = Agents.running?(agent) and not fold.gone
    uuid = Turn.word_uuid("login:#{s.host}:#{row.id}")
    # Not `mailbox_go_on`: under that name a `mailbox` cue would walk this row again.
    go_on = fn -> Mailbox.go_on(s.mailbox, row.name, @login_back, uuid) end

    with {:ok, _account} <- s.usable.(agent.account),
         true <- live? or Agents.free?(agent) or {:refused, :session_running},
         :ok <- OnHost.resumes(s.on_host, s.db, row.name),
         {:ok, _} <- named(:mailbox_login_back, go_on) do
      redo = [status: "running", reason: nil, report: "none", text: nil, taken_by: nil]
      write(s, row, redo ++ [resumes: row.resumes + 1, resume_uuid: uuid])

      if live?,
        do: {:reply, {:ok, :resuming}, s},
        else: went_on(s, row_now(s, row.id), agent, from)
    else
      other -> {:reply, other, s}
    end
  end

  defp lost_row?(%{status: "failed", reason: reason}) when is_binary(reason),
    do: match?({:ok, ["logged_out", _]}, JSON.decode(reason))

  defp lost_row?(_row), do: false

  defp mark_lost(nil, _account, _why), do: :none
  defp mark_lost(fun, account, why), do: fun.(account, why)

  defp mark_note(:ok), do: ""
  defp mark_note(:none), do: " The framework was given no way to mark the account."
  defp mark_note(refused), do: " Marking the account was refused: #{inspect(refused)}."

  # F-542 (`Delegate.tla`'s NameTaken and OrphanSettled): a name has one agent row, and every
  # start or resume of it writes that row anew. One by another caller (a move's resume, a start
  # of the name elsewhere) that `Sessions` refused, once the process was gone, leaves it free
  # with a session no process of this row ran: none at all, or a headless one `Stream` never
  # followed. A running row's own agent row names the session its process ran, which `Stream`
  # keeps in its table, so nothing reads this row's report or resumes it again. An agent row
  # stopping or orphan is not free (F-461's `not_settled`), and one free whose session ran is a
  # kill's, which the resume path takes: neither counts. Nor does a move under way. F-608
  # (`Delegate.tla`'s AgentRowEnded): an agent row `Sessions` ended itself, as an end of its
  # owner ends what it owns, counts too: `Sessions` refuses its resume, so the row ran for ever.
  defp orphan?(s, %{status: "running"}, agent),
    do: agent == nil or agent_ended?(agent) or sessionless?(s, agent)

  defp orphan?(_s, _row, _agent), do: false

  defp agent_ended?(agent), do: agent.status == "ended" and not Agents.moving?(agent)

  defp sessionless?(s, agent) do
    Agents.free?(agent) and not Agents.moving?(agent) and
      followed(s, agent) in [{:unknown, :no_session}, {:unknown, :not_followed}]
  end

  # What a fix reads of a delegate whose agent row is sessionless: a process gone.
  defp sessionless_fold,
    do: %{offset: nil, gone: true, ending: false, requests: %{}, sessionless: true}

  # A fix's read of a running row whose agent row is sessionless (`child/3`).
  defp orphan_fold?(%{status: "running"}, %{sessionless: true}), do: true
  defp orphan_fold?(_row, _fold), do: false

  # Settled failed, as a refused resume is: no report will come, and the notice, whose reason
  # names the agent row's status and reason, is the report. The row is read again first, so a
  # settle that read it before a stop settled it writes nothing twice.
  defp orphaned(s, row, agent) do
    case row_now(s, row.id) do
      %{status: "running"} = row ->
        {status, why} = if agent, do: {agent.status, decoded(agent.reason)}, else: {"gone", nil}

        text = orphan_text(row, status, why)
        fields = [status: "failed", report: "held", text: text, reason: {:agent, status, why}]
        write(s, row, fields)

        # F-608: a row left running so held its seat until now, so each is named once.
        if status == "ended",
          do:
            Logger.warning(
              "Delegates: row #{row.id} (#{row.name}) ran with its agent ended; " <>
                "it is settled failed, and its seat is released"
            )

        hand(s, row_now(s, row.id), {:notice, text})

      _settled ->
        s
    end
  end

  defp orphan_text(row, "ended", _why),
    do:
      "Delegate #{row.name} has no process: its agent row was ended, and an ended agent is " <>
        "never resumed. No report will come."

  defp orphan_text(row, status, why) do
    "Delegate #{row.name} has no process and no session: its agent row is #{status}" <>
      if(why, do: " (#{JSON.encode!(why)})", else: "") <>
      ", written by a later start or resume of its name. No report will come."
  end

  # An agent row's reason as `Sessions` stored it: JSON text, or a plain word.
  defp decoded(reason) when is_binary(reason) do
    case JSON.decode(reason) do
      {:ok, value} -> value
      _word -> reason
    end
  end

  defp decoded(reason), do: reason

  # The turns after the report's turn. A turn of the delegate's own (F-155, `Delegate.tla`'s
  # TurnTold): a background command of its own woke it, and the turn answers no message. Once
  # its report is taken, each such turn that has ended is told to its parent as a notice, under
  # its result's uuid, which Mailbox takes once, so no restart tells it twice; never as the
  # report. It is told quietly: it rides the parent's next waking row (F-488). A headless
  # one's turns are its `Stream` fold's `own`, and Mailbox stores its replies from that fold. An
  # interactive one's are read from its transcript from the report's turn, the last only once its session reads the turn ended or its process is gone (F-257,
  # `Reply.tla`): a turn a message's mark is in answers that message, by Mailbox under the
  # message's key, and is never its own. A turn with no reply text tells nothing. A read that
  # fails decides nothing.
  defp later_turns(s, row, agent) do
    cond do
      Agents.ended?(agent) -> %{s | own: Map.delete(s.own, row.id)}
      how(agent) == :interactive -> interactive_turns(s, row, agent)
      true -> own_turns(s, row, agent)
    end
  end

  # F-301's new-3: every finished delegate's own turns were read by a `Stream.rows/2` of its own,
  # each a copy of every row, at every settle, while a fix's call waited behind the settle. They
  # are read from one read of the rows per settle: a notice only, so a turn read at the next
  # settle is told then. Nothing that decides a row's status or seat reads that one.
  defp own_turns(s, %{status: "finished", report: "taken"} = row, %{session_id: sid} = agent)
       when is_binary(sid) do
    s = settle_rows(s)

    with true <- Agents.headless?(agent),
         {:ok, %{rows: rows}} <- s.rows,
         %{} = fold <- Enum.find(rows, &(&1.session == sid)) do
      # F-950: a turn a hook brought a message into answers it, and Mailbox stores that reply.
      told = report_turns(row, fold)
      told = &(&1.uuid in told or answered(fold, &1) != [])
      own = fold |> Map.get(:own, []) |> Enum.reject(told)
      last = own_last(own, fold)
      word = owed_word(s, row)
      s = tell_turns(s, row, agent, if(word && last, do: own -- [last], else: own))
      settle_word(s, row, agent, word, headless_last(s, row, agent, fold, last))
    else
      _unread -> word_unread(s, row, agent)
    end
  end

  defp own_turns(s, _row, _agent), do: s

  # F-943: the turns the report's chain went on after are progress, and the one that closed it is
  # the report; after a notice in its place, that one is told as a turn of its own.
  defp report_turns(row, fold) do
    case Stream.Fold.chain(fold, Turn.uuid(row)) do
      nil -> []
      %{own: own, closed: closed} when row.taken_by not in @notices -> [closed | own]
      %{own: own} -> own
    end
  end

  # The delegate's last turn when it is one of its own, else nil.
  defp own_last(own, %{last_result: result}) do
    last = List.last(own)
    if last && Map.delete(last, :uuid) == result, do: last
  end

  # The messages hooks brought into the turn of `result`, which no result names (F-950). A turn of
  # its own is told apart from another with the same text by its uuid.
  defp answered(fold, result),
    do: for({uuid, %{hook: true, result: ^result}} <- fold.messages, do: uuid)

  # What `settle_word/5` asks of a headless delegate's last turn, or nil with none ended.
  defp headless_last(_s, _row, _agent, %{last_result: nil}, _own), do: nil

  defp headless_last(s, row, agent, %{last_result: result} = fold, own) do
    state =
      case SessionsTurn.headless(agent, fold) do
        :ended -> :rest
        :running when fold.idle -> :work
        _busy -> :busy
      end

    at = own_last(Map.get(fold, :own, []), fold) || result
    marks = result.user_message_uuids ++ answered(fold, at)

    %{
      state: state,
      marks: marks,
      report: row.brief_uuid in marks or row.resume_uuid in marks or closes?(row, fold, at),
      began: result[:began],
      until: word_until(row, Turn.ran(result)),
      turn: {own && own.uuid, marks},
      own: own && "turn:#{s.host}:#{own.uuid}",
      text: fn _s -> if(result.text != "", do: result.text) end,
      act: fn s, act -> if still(s, agent, fold) == :ok, do: act.(s), else: owe(s) end
    }
  end

  # Whether the turn of `result` closed the report's chain and so is the report (`Owed.tla`'s
  # ReportToldOnce): a hook's message in the brief's turn is answered before that one (F-950).
  # `settle_word/5` asks it only once that answer is stored, so the report never stands for it.
  defp closes?(%{taken_by: by}, _fold, _result) when by in @notices, do: false

  defp closes?(row, fold, %{uuid: uuid}),
    do: match?(%{closed: ^uuid}, Stream.Fold.chain(fold, Turn.uuid(row)))

  defp closes?(_row, _fold, _result), do: false

  # The settle's one read of Stream's rows (F-301's new-3).
  defp settle_rows(s) do
    if Map.has_key?(s, :rows),
      do: s,
      else: Map.put(s, :rows, bounded(s, :stream_rows, &Stream.rows(s.stream, timeout: &1)))
  end

  # A delegate's fold from that one read: a headless one's row in it, an interactive one's from
  # Intake's tables as always. Only a read a step acts on again reads it this way (`own_end/3`,
  # whose stop reads the session's log once more first).
  defp settle_fold(s, agent) do
    with true <- Agents.headless?(agent) or :interactive,
         {:ok, %{rows: rows}} <- s.rows,
         %{} = fold <- Enum.find(rows, &(&1.session == agent.session_id)) do
      {:ok, fold}
    else
      :interactive -> hooked(s, agent)
      _unread -> {:unknown, :stream_rows}
    end
  end

  defp interactive_turns(s, row, agent) do
    case turns_read(s, row, agent, row.resume_uuid || row.brief_uuid) do
      {:ok, {turns, report}, s} ->
        turns = ended_turns(s, row, agent, turns)
        s = answer_turns(s, row, agent, turns)
        # The report's turn is never its own (F-543: the first of its chain that ended with no
        # background work open).
        own =
          for {t, i} <- Enum.with_index(turns),
              i > 0,
              i != report,
              t.own and is_binary(t.uuid),
              do: t

        if row.status == "finished" and row.report == "taken",
          do: tell_turns(s, row, agent, own),
          else: s

      {:unread, s} ->
        s
    end
  end

  defp placed?(row, agent),
    do:
      row.status == "finished" and row.report == "taken" and how(agent) == :interactive and
        is_binary(agent.session_id)

  # F-834 (`model/tla/TurnPlace.tla`): a finished delegate's later turns, read from where its
  # row's place says the reading came to, at most a chunk (`chunk:`) a settle. Its whole
  # transcript from the report's turn, read at every settle its reader moved, grew with every
  # turn it took, and a read the budget cut was lost whole. The place holds no text: the turns
  # its lines closed are folded out of it (`Fold.fold_place/4`), and a reply is read again from
  # its bytes when its turn is told.
  #
  # Each settle the reader reads the file first, as before; while its stamp stands at the one a
  # read met the end with, no chunk is read. A chunk read is folded in this process, the turns
  # it closed are told, and only then is the place written: a tell not made leaves the place,
  # and the next settle reads that chunk again, which Mailbox's keys tell once. A place not at
  # the file's end brings the next settle 1 s later. Answers `:cut` when no chunk was taken.
  defp placed_turns(s, row, agent) do
    mark = Waiter.mark(row.resume_uuid || row.brief_uuid)
    place = stored_place(row, mark)

    with {:ok, path} <- transcript(s, agent) do
      stamp = stamp(s, agent)

      case kept(s, row, :place, stamp) do
        {:ok, at} when at == place.read.offset ->
          {:read, tell_placed(s, row, agent, {path, nil}, place, [], true)}

        _none ->
          read_place(s, row, agent, {path, stamp}, place, mark)
      end
    else
      _unread -> {:cut, word_unread(s, row, agent)}
    end
  end

  defp read_place(s, row, agent, {path, stamp}, place, mark) do
    chunk = &Transcripts.chunk(s.transcripts, path, place.read, max: s.chunk, timeout: &1)

    case bounded(s, :transcript_chunk, chunk) do
      {:ok, c} ->
        from =
          if c.rewritten,
            do: Map.put(Fold.place(mark), :read, %{offset: 0, seam: ""}),
            else: place

        fold = fn -> Fold.fold_place(from, c.bytes, c.from, &Waiter.marks/1) end
        {next, closed} = named(:fold_place, fold)
        next = %{next | read: %{offset: c.to, seam: c.seam}}
        {told, s} = tell_placed_now(s, row, agent, {path, c}, next, closed)
        s = if told and next != place, do: write_place(s, row, next), else: s

        s =
          if told and c.at_end,
            do: keep(s, row, :place, stamp, c.to),
            else: keep(s, row, :place, nil, nil)

        {:read, if(c.at_end, do: s, else: untold(s))}

      _unread ->
        {:cut, s |> unheard() |> word_unread(row, agent)}
    end
  end

  # The turns the chunk closed are told, then the open one's due answers. `true` once all the
  # closed ones had to tell is stored, so the place may move past them.
  defp tell_placed_now(s, row, agent, read, place, closed) do
    closed = Enum.map(closed, &Map.put(&1, :closed, true))

    case placed_texts(s, row, read, place, closed) do
      {:ok, closed} ->
        {_path, chunk} = read
        s = tell_placed(s, row, agent, read, place, closed, chunk.at_end)
        {Enum.all?(closed, &(not due?(s, row, place, &1))), s}

      :not_read ->
        {false, s}
    end
  end

  # The turn open at the place is the session's last only at the file's end: short of it, the
  # lines still to read may go on with it, and its session's state is not that turn's.
  defp tell_placed(s, row, agent, read, place, closed, at_end?) do
    open =
      case at_end? && Fold.open_turn(place) do
        none when none in [nil, false] -> []
        t -> ended_turns(s, row, agent, [Map.put(t, :closed, false)])
      end

    open = with {:ok, open} <- placed_texts(s, row, read, place, open), do: open, else: (_ -> [])
    s = answer_turns(s, row, agent, closed ++ open)
    # F-938 (`Owed.tla`'s LastToldOnce): while a word may be due, the last turn waits for it.
    word = owed_word(s, row)
    told = if word, do: closed, else: closed ++ open
    s = tell_turns(s, row, agent, Enum.filter(told, &(placed_own?(&1, place.at) and &1.text)))

    if at_end?,
      do: settle_word(s, row, agent, word, placed_last(s, row, agent, read, place)),
      else: s
  end

  # What `settle_word/5` asks of an interactive delegate's last turn, or nil before the mark.
  defp placed_last(s, row, agent, {path, chunk}, place) do
    with %{} = t <- Fold.open_turn(place) do
      state =
        case interactive_state(s, agent) do
          {:ok, state} when state in [:idle, :ended] -> :rest
          {:ok, :background} -> :work
          _busy_or_unread -> :busy
        end

      text = fn s -> last_text(s, path, chunk, t) end
      last = %{state: state, marks: t.marks, report: t.i <= (place.at || 0), began: t.began}
      own = if t.own and is_binary(t.uuid), do: "turn:#{s.host}:#{t.uuid}"
      act = &acted(&1, agent, :unmoved, &2)
      last = Map.put(last, :until, word_until(row, t))
      Map.merge(last, %{turn: t.uuid || t.i, own: own, text: text, act: act})
    end
  end

  defp last_text(_s, _path, _chunk, %{reply: nil}), do: nil

  defp last_text(s, path, chunk, %{reply: reply, uuid: uuid}) do
    with {:ok, bytes} <- reply_bytes(s, path, chunk, reply),
         {:ok, text} <- named(:fold_text, fn -> Fold.reply_text(bytes, uuid) end),
         do: if(text != "", do: text),
         else: (_ -> :not_read)
  end

  # F-938 (`model/tla/Owed.tla`): a message from the parent is answered as its turn ends, and the
  # delegate may go on after that: background work was open, or a later turn ran, whoever began
  # it. The parent is then owed one word, told once the delegate is at rest: its last reply.
  # `Mailbox` holds the debt (`Mailbox.word/5`), so a restart keeps it and tells it once.
  #
  # `word` is the message (`owed_word/2`), and `last` the last turn there is, nil when it could not
  # be read: its `state` (`:rest`, ended with nothing of its own open; `:work`, ended with
  # background work open; `:busy`), `marks`, whether it is the `report`'s, when it `began`, the
  # notice key of a turn of its `own`, else nil, what tells it apart (`turn`), `until`, the latest
  # time of the app's word when it was said in that turn (`word_until/2`), a reader of its
  # `text`, and `act`, which acts only while nothing of the delegate moved since.
  defp settle_word(s, row, agent, %{answer: answer} = word, last) when answer != nil do
    gone? = Agents.free?(agent)
    # A stop that could not tell left it running: that end did not come.
    ending? = is_map_key(s.parent_ends, row.id)
    ending? = ending? and not (s.parent_ends[row.id] == :unknown and Agents.running?(agent))
    done? = last != nil and (last.report or Enum.any?(word.marks, &(&1 in last.marks)))

    cond do
      s.worded[row.id] == word.uuid -> no_word(s, row)
      # That notice says all there is to say.
      answer == "notice" -> pay_word(s, row, word, :none, [])
      ending? and not gone? -> no_word(s, row)
      ending? -> pay_word(s, row, word, :none, [])
      gone? -> word_gone(s, row, word, last, done?)
      last == nil or last.state == :busy -> no_word(s, row)
      true -> word_at_rest(s, row, word, last, done?)
    end
  end

  # `Mailbox` was not read, which decides nothing: the bound under way stands.
  defp settle_word(s, _row, _agent, :unread, _last), do: s
  defp settle_word(s, row, _agent, _none, _last), do: no_word(s, row)

  # The report's bound is a running row's, so this entry is the word's.
  defp no_word(s, row) do
    cuts = Map.delete(s.word_cuts, row.id)
    %{s | open_work: Map.delete(s.open_work, row.id), word_cuts: cuts}
  end

  # A process that is gone with its transcript not read, now or ever: `word_notice/5` bounds it.
  defp word_unread(s, row, agent) do
    if Agents.free?(agent), do: settle_word(s, row, agent, owed_word(s, row), nil), else: s
  end

  # Close, Word and Overdue: asked at most once per `@rest` in one state, as the report's bound.
  defp word_at_rest(s, row, word, last, done?) do
    key = {word.uuid, last.turn, last.state}
    s = if match?(%{key: ^key}, s.open_work[row.id]), do: s, else: no_word(s, row)

    {bound, act} =
      if last.state == :work,
        do: {s.open_bound, &word_notice(&1, row, word, last, {:bound, s.open_bound})},
        else: {0, &word_reply(&1, row, word, last, done?)}

    bounded_open(s, row, key, {bound, &word_runs/2, &last.act.(&1, act)})
  end

  defp word_reply(s, row, word, _last, true), do: pay_word(s, row, word, :none, rest: true)

  defp word_reply(s, row, word, last, false) do
    case last.text.(s) do
      :not_read ->
        s

      text ->
        pay_word(
          s,
          row,
          word,
          {:reply, text},
          word_key(word, last) ++ [rest: true, since: last.began, until: last.until]
        )
    end
  end

  # Its process is gone: with work open, or a turn after the reply, there is no end to tell.
  defp word_gone(s, row, word, last, done?) do
    work? = match?(%{key: {_, _, :work}}, s.open_work[row.id])

    case if(done? and not work?, do: word_runs(s, row), else: :open) do
      {:ok, %{open: []}} -> pay_word(s, row, word, :none, [])
      :unread -> s
      _open -> word_notice(s, row, word, last, :gone)
    end
  end

  # A last reply that one read could not have may be there for the next: it may even close the
  # debt with nothing to tell. So the notice goes without it only once it was unread for a `@rest`.
  defp word_notice(s, row, word, last, why) do
    now = s.clock.()
    since = Map.get(s.word_cuts, row.id, now)

    case if(last, do: last.text.(s), else: :not_read) do
      :not_read when now - since < @rest -> untold(put_in(s.word_cuts[row.id], since))
      text -> word_notice(s, row, word, last, why, text)
    end
  end

  defp word_notice(s, row, word, last, why, text) do
    lead =
      case why do
        :gone -> "its process is gone"
        {:bound, ms} -> "background work of its has stayed open for #{div(ms, 1000)} s"
      end

    said =
      case text do
        :not_read -> "Its last reply could not be read."
        nil -> "Its last turn has no reply."
        text -> "Its last reply:\n\n" <> text
      end

    text =
      "Delegate #{row.name} has not ended the work your message #{word.id} asked for: #{lead}. "

    pay_word(s, row, word, {:notice, text <> said}, word_key(word, last))
  end

  # A turn of its own is told under one key, quietly or by the word.
  defp word_key(_word, %{own: key}) when is_binary(key), do: [key: key]
  defp word_key(word, _last), do: [key: "word:#{word.uuid}"]

  defp pay_word(s, row, word, what, opts) do
    call = &Mailbox.word(s.mailbox, row.name, word.uuid, what, [timeout: &1] ++ opts)

    case telling(s, :mailbox_word, call) do
      {{:ok, stored}, s} -> no_word(word_stored(s, row, word, what, stored, opts), row)
      {_not_told, s} -> s
    end
  end

  # F-1084 (`Owed.tla`'s End). A call that is not answered leaves the word to wake.
  defp word_had(s, row, {uuid, reply, key}),
    do: Mailbox.word_had(s.mailbox, row.name, uuid, reply, key, timeout: @step)

  defp word_stored(s, row, word, what, stored, opts) do
    s = put_in(s.worded[row.id], word.uuid)

    case {what, stored} do
      {{:reply, reply}, {:queued, _}} when is_binary(reply) ->
        put_in(s.stored_words[row.id], {word.uuid, reply, opts[:key]})

      _no_reply_row ->
        s
    end
  end

  # An open run of its, or an end it is still to be told: either brings it another turn.
  defp word_runs(s, row) do
    ends = s.run_ends || fn _name, _timeout -> {:ok, []} end

    with {:ok, runs} <- open_runs(s, row) do
      case bounded(s, :run_ends, &ends.(row.name, &1)) do
        {:ok, ids} -> {:ok, %{runs | open: runs.open ++ ids}}
        _unread -> heard(:unread)
      end
    end
  end

  # The message this delegate may owe a word for, by the settle's one read when the row is in it.
  defp owed_word(s, %{name: name}) do
    case s.shared[:mail] do
      %{open: %{^name => _ids}, words: words} ->
        note(:mail)
        words[name]

      :unread ->
        note(:mail)
        heard(:unread)

      _none ->
        case bounded(s, :mailbox, &Mailbox.due(s.mailbox, [name], [], timeout: &1)) do
          {:ok, %{words: words}} -> words[name]
          _unread -> :unread
        end
    end
  end

  # A reply handed on in this very step is in no read yet: the next one has it.
  defp word_open?(s, %{status: "finished", report: "taken"} = row) do
    case owed_word(s, row) do
      %{answer: nil, uuid: uuid} -> uuid in Map.get(s.answered, row.id, [])
      %{uuid: uuid} -> s.worded[row.id] != uuid
      _none -> false
    end
  end

  defp word_open?(_s, _row), do: false

  # A turn of its own is told once the report's turn is known and it is a later one: every own
  # turn before it is a turn of the report's chain (F-834's new-3).
  defp placed_own?(t, at),
    do: t.own and t.i > 0 and at != nil and t.i > at and is_binary(t.uuid)

  # A turn with a reply still to hand on: an answer to a message delivered into it, or itself,
  # told as a turn of its own. A turn with no reply answers nothing and tells nothing.
  defp due?(s, row, place, %{reply: reply} = t) when reply != nil do
    told = Map.get(s.turns, row.id, MapSet.new())
    done = Map.get(s.answered, row.id, MapSet.new())

    Enum.any?(t.marks -- [row.brief_uuid, row.resume_uuid], &(not MapSet.member?(done, &1))) or
      (placed_own?(t, place.at) and not MapSet.member?(told, t.uuid))
  end

  defp due?(_s, _row, _place, _turn), do: false

  # Each turn with its reply's text when it has one still due, else nil: read from the chunk
  # when its bytes are in it, else from the file, at most its stored length. A reply there that
  # is not the one stored (a file rewritten since) answers `:not_read`, and nothing is told.
  defp placed_texts(s, row, {path, chunk}, place, turns) do
    Enum.reduce_while(turns, {:ok, []}, fn t, {:ok, acc} ->
      bytes = if due?(s, row, place, t), do: reply_bytes(s, path, chunk, t.reply), else: :none

      with {:ok, bytes} <- bytes,
           {:ok, text} <- named(:fold_text, fn -> Fold.reply_text(bytes, t.uuid) end) do
        {:cont, {:ok, acc ++ [Map.put(t, :text, text)]}}
      else
        :none -> {:cont, {:ok, acc ++ [Map.put(t, :text, nil)]}}
        _unread -> {:halt, :not_read}
      end
    end)
  end

  defp reply_bytes(_s, _path, %{from: from, to: to, bytes: bytes}, %{from: f, to: t})
       when f >= from and t <= to,
       do: {:ok, binary_part(bytes, f - from, t - f)}

  defp reply_bytes(s, path, _chunk, %{from: f, to: t}) do
    read = &Transcripts.file_text(s.transcripts, path, f, max: t - f, timeout: &1)

    case bounded(s, :transcript_reply, read) do
      {:ok, %{bytes: bytes}} when byte_size(bytes) == t - f ->
        {:ok, bytes}

      _unread ->
        note(:cut)
        :not_read
    end
  end

  # A place stored for another mark (a word to go on, after it), or not read back, is
  # read from the start.
  defp stored_place(row, mark) do
    with bytes when is_binary(bytes) <- row.place,
         {:ok, %{mark: ^mark, read: %{offset: _, seam: _}} = place} <-
           Fold.place_from_binary(bytes) do
      place
    else
      _none -> Map.put(Fold.place(mark), :read, %{offset: 0, seam: ""})
    end
  end

  # F-834: one write of the row, in a guard of its own: a busy store leaves the place where it
  # was, and the next settle reads that chunk again. No feed sends it, so it is not announced.
  defp write_place(s, row, place) do
    case Skip.write(__MODULE__, s, fn ->
           place = named(:fold_place, fn -> Fold.place_binary(place) end)
           named(:store_write, fn -> Table.update(s.db, row.id, place: place) end)
         end) do
      {:ok, :ok} -> s
      {:busy, s} -> unheard(keep(s, row, :place, nil, nil))
    end
  end

  # The turns from the report's, and the report's index among them, from the row's one reading
  # (`reading_of/4`). A turn written after the reader's last read is read once the reader takes it.
  defp turns_read(s, row, agent, uuid) do
    {read, s} = reading_of(s, row, agent, uuid)

    with {:ok, reading} <- read,
         {:ok, chain} <- Fold.reply(reading) do
      # F-673 (`Watchdog.tla`'s NothingOnOpenTurn): a turn of the chain that ended with
      # work open is progress, which the parent pulls, so it is never told as a turn of
      # its own, and no read waits on it.
      progress = for %{uuid: u} when is_binary(u) <- chain.progress, do: u
      own = &if(&1.uuid in progress, do: %{&1 | own: false}, else: &1)
      {:ok, {Enum.map(Fold.turns(reading), own), chain.at}, s}
    else
      _unread -> {:unread, s}
    end
  end

  # Only the last turn can be open: a later turn closes each before it. It has ended once its
  # session reads idle or its process is gone. The session is read only while that turn still
  # holds a message to answer or a turn of its own to tell. F-927: that turn's last reply is
  # handed on only when the transcript has not moved since it was read (`unmoved?/2`).
  defp ended_turns(s, row, agent, turns) do
    {closed, open} = Enum.split_with(turns, & &1.closed)

    if open != [] and Enum.any?(open, &pending?(s, row, &1)) and
         (Agents.free?(agent) or answers?(s, agent, open)) and unmoved?(s, agent),
       do: turns,
       else: closed
  end

  # F-938 (`Owed.tla`'s AnswerNow): a turn that ended with background work open answers the
  # messages in it at once, as a headless delegate's result does.
  defp answers?(s, agent, [turn | _]) do
    case interactive_state(s, agent) do
      {:ok, :background} -> turn.marks != []
      {:ok, state} -> state in [:idle, :ended]
      _unread -> false
    end
  end

  defp pending?(s, row, turn) do
    done = Map.get(s.answered, row.id, MapSet.new())
    told = Map.get(s.turns, row.id, MapSet.new())
    reports = [row.brief_uuid, row.resume_uuid]

    Enum.any?(turn.marks, &(&1 not in reports and not MapSet.member?(done, &1))) or
      (turn.own and is_binary(turn.uuid) and not MapSet.member?(told, turn.uuid))
  end

  # Each message whose mark is in an ended turn: that turn's reply, or with its process gone in
  # that turn and no reply, the notice in its place (`Mailbox.answered/5`). A turn that a later
  # one closed with no reply answers nothing. The brief's and the word's marks are the report's.
  defp answer_turns(s, row, agent, turns) do
    reports = [row.brief_uuid, row.resume_uuid]
    done = Map.get(s.answered, row.id, MapSet.new())

    due =
      for t <- turns,
          answer <- [turn_answer(t, agent)],
          answer != nil,
          mark <- t.marks,
          mark not in reports and not MapSet.member?(done, mark),
          do: {mark, answer, t}

    # F-642: one read of its head for the replies stored now, and none when nothing is due.
    head = if due != [], do: head_now(s, agent)

    # F-1033: whether the last turn left background work open; only a turn no other closed can.
    open? =
      Enum.any?(due, fn {_mark, _answer, t} -> not t.closed end) and not Agents.free?(agent) and
        interactive_state(s, agent) == {:ok, :background}

    # F-842: within the step's reserve (`telling/3`); a mark is done only once answered.
    {done, s} =
      for {mark, answer, t} <- due, reduce: {done, s} do
        {done, s} ->
          # F-1104: the last turn of a process that is gone wakes, whatever the app said of it.
          until = if t.closed or not Agents.free?(agent), do: word_until(row, t)
          opts = [head: head, open: not t.closed and open?, until: until]
          answered = &Mailbox.answered(s.mailbox, row.name, mark, answer, [timeout: &1] ++ opts)
          {reply, s} = telling(s, :mailbox_answered, answered)
          if settled?(reply), do: {MapSet.put(done, mark), s}, else: {done, s}
      end

    put_in(s.answered[row.id], done)
  end

  defp turn_answer(%{text: text}, _agent) when is_binary(text), do: {:reply, text}
  defp turn_answer(%{closed: false}, agent), do: if(Agents.free?(agent), do: :ended)
  defp turn_answer(_turn, _agent), do: nil

  # Mailbox stored it, or never will: a row no turn answers. A row not yet settled delivered,
  # or an unknown answer, is tried again at the next cue.
  defp settled?({:ok, _}), do: true
  defp settled?({:refused, why}), do: why in [:no_message, :not_a_message, :no_sender]
  defp settled?(_), do: false

  # A transcript's text from byte `from`, up to where the step's one read of it came
  # (`RowMoves.tla`'s ReplyNow): the session files were read after that, so a reply written
  # since would be newer than the turn end they show. `:past` when `from` is not before it.
  defp text_from(s, agent, from) do
    max = with {:ok, %{offset: at}} <- place(s, agent), do: at - from, else: (_ -> nil)
    {t, sid} = {s.transcripts, agent.session_id}
    text = &Transcripts.text(t, agent.account, sid, from, max: max, timeout: &1)

    if max != nil and max <= 0, do: :past, else: bounded(s, :transcript_text, text)
  end

  # `s` is the read's own state, which a transcript read may have changed (its marks, F-222).
  # F-842: within the step's reserve (`telling/3`); a turn is told only once Mailbox stored it.
  defp tell_turns(s, row, agent, turns) do
    {told, s} =
      Enum.reduce(turns, {Map.get(s.turns, row.id, MapSet.new()), s}, fn t, {told, s} ->
        if t.text == "" or MapSet.member?(told, t.uuid) do
          {told, s}
        else
          {stored, s} = tell_turn(s, row, agent, t)
          if stored, do: {MapSet.put(told, t.uuid), s}, else: {told, s}
        end
      end)

    put_in(s.turns[row.id], told)
  end

  # Told quietly (F-488): a turn of its own never wakes the parent, which reads it with the
  # next row that does. A turn a delivery from its parent began is never its own (the folds keep
  # only a turn begun by a background command's notification, or a headless process's own, with
  # no row in it): that turn answers the parent's row as a reply, which wakes it. A delegate
  # that needs its parent awake says so with `message`.
  defp tell_turn(s, row, agent, %{uuid: uuid, text: text}) do
    text = "Delegate #{row.name}, in a turn of its own after its report:\n\n" <> text
    key = "turn:#{s.host}:#{uuid}"
    opts = [key: key, kind: :notice, wake: false, mode: :next_turn]
    notify = &Mailbox.notify(s.mailbox, agent.parent, text, [timeout: &1] ++ opts)
    {stored, s} = telling(s, :mailbox_notify, notify)
    {match?({:ok, _}, stored), s}
  end

  # An interactive delegate's report (F-137, `Delegate.tla`'s ReportAnswersTheBrief): the reply
  # of the turn its brief, or its word to go on, began, read from its transcript, or of the
  # first own turn after it when that turn ended with background work open (F-543), once that
  # turn has ended with none open: a later turn closed it, its turn-end line follows the reply (F-269), or its
  # session reads its turn ended (`Delegate.tla`'s ReportTurnEnded). Never the transcript's
  # last reply, which a person's later turn gives. Its process gone with no such reply, it is
  # resumed once, as a headless one is. A read that fails decides nothing.
  defp settle_interactive(s, row, agent) do
    {brief, s} = turn_of(s, row, agent, row.brief_uuid)

    uuid = if match?({:ok, _}, brief), do: Turn.uuid(row), else: row.brief_uuid
    {turn, s} = if uuid == row.brief_uuid, do: {brief, s}, else: turn_of(s, row, agent, uuid)

    with {:ok, brief} <- brief, {:ok, turn} <- turn do
      reply = with {:ok, %{} = turn} <- turn, do: Turn.chain_reply(turn), else: (_ -> nil)
      open = with {:ok, %{open: [_ | _] = open}} <- turn, do: open, else: (_ -> [])

      cond do
        Agents.free?(agent) ->
          settle_gone(s, row, agent, uuid, {brief, turn})

        open == [] && (turn_closed?(turn) or (reply != nil and turn_ended?(s, agent))) ->
          after_ends(s, row, agent, uuid, turn)

        # F-673 (`Watchdog.tla`'s NothingOnOpenTurn): progress is pulled, not told.
        open != [] ->
          open_bound(s, row, agent, reply, open, turn)

        true ->
          s
      end
    else
      _unread -> s
    end
  end

  # F-960 (`Delegate.tla`'s Looks, LastStands, OpenBound): the brief's own work has ended, and a
  # run, a job or a held wait of the delegate's may not have. Its end comes as a notice, and the
  # turn that takes it closes the chain. With nothing left to come the chain's last reply is the
  # report. So the parts are asked first and Mailbox's rows after: an end is stored before its
  # part forgets it, so one that came between the two reads is a row by then.
  #
  # Asked once per `@rest`, as a chain's runs are (F-927), and at once when a turn has ended since.
  defp after_ends(s, row, agent, uuid, {:ok, %{at: at}} = turn) do
    now = s.clock.()
    stamp = stamp(s, agent)
    entry = open_entry(s, row, {:ends, at}, now, @rest)
    moved = entry[:stamp] != stamp and turn_ended?(s, agent)

    if resting?(entry, now, moved),
      do: put_in(s.open_work[row.id], entry),
      else:
        ask_ends(
          s,
          row,
          agent,
          {uuid, turn},
          Map.merge(entry, %{asked: now, stamp: at_rest(s, agent, stamp)})
        )
  end

  # An ask with no answer rests to its own time, whatever cue comes: a cue of any agent would
  # else bring one more.
  defp resting?(%{stamp: :unread, at: at}, now, _moved), do: now < at
  defp resting?(%{asked: nil}, _now, _moved), do: false
  defp resting?(%{asked: asked}, now, moved), do: now - asked < @rest and not moved

  # These parts start after `Delegates`, so the first ask after a restart normally has no answer,
  # and an idle delegate brings no cue for the next. So it comes after `again_after:`, not a rest
  # later (F-975). An ask that ran out of time held the whole settle, so that one does rest.
  defp unread_rest(s, asked),
    do: if(s.clock.() - asked < @least_wake, do: s.again_after, else: @rest)

  # F-975 (`Delegate.tla`'s RowMarked): a turn may be over before `Mailbox` marks the row of the end
  # it took. The mark comes as a `mailbox` cue, which picks this row again, and that ask must not
  # rest. Only a row `sending` can be marked so. One still `queued` is in no turn yet, for hours at
  # a limit, and the turn that takes it moves the stamp. One that rests `unknown` goes nowhere.
  defp mark_stamp(entry, untaken),
    do: if(Enum.any?(untaken, &(&1.status == "sending")), do: :unmarked, else: entry.stamp)

  # Asked while a turn runs, it is asked again at that turn's end, moved or not.
  defp at_rest(s, agent, stamp), do: if(turn_ended?(s, agent), do: stamp, else: :running)

  defp ask_ends(s, row, agent, {uuid, turn}, %{asked: now} = entry) do
    keep = &put_in(&1.open_work[row.id], Map.merge(entry, &2))

    # The order matters (Break_Delegate_LooksOnce): the parts first, then a fresh read of the rows,
    # never the settle's shared one. A part drops an end only once its row is stored. Read the
    # other way round, an end stored between the two would be in neither, and be lost.
    with {:ok, work} <- framework_work(s, row),
         {:ok, rows} <- end_rows(s, row, uuid),
         {{:ok, {:ok, turn}}, s} <- turn_with(s, row, agent, uuid, {turn, rows}) do
      untaken = Enum.reject(rows, &taken?(&1, turn))
      keep = &keep.(&1, Map.put(&2, :stamp, mark_stamp(entry, untaken)))
      names = turn.open ++ work.runs ++ work.waits ++ Enum.map(untaken, &Turn.end_name(&1.key))
      since = max(entry.since, min(work.ended || 0, now))
      done = turn_closed?({:ok, turn}) or (turn.reply != nil and turn_ended?(s, agent))

      cond do
        # A run's own time is not counted.
        work.runs != [] ->
          keep.(s, %{names: names, since: now, waits: true, at: now + @rest})

        names != [] and now - since >= s.open_bound ->
          s = keep.(s, %{names: names, since: since, waits: false, at: now + @rest})
          ends_bound(s, row, agent, turn, work.waits)

        names != [] ->
          at = min(max(since + s.open_bound, now), now + @rest)
          keep.(s, %{names: names, since: since, waits: false, at: at})

        not done ->
          keep.(s, %{names: [], since: since, waits: false, at: now + @rest})

        # No text to report: its next turn may have one, and a cue brings that.
        Turn.chain_reply(turn) == nil ->
          keep.(s, %{names: [], since: since, waits: false, at: nil})

        true ->
          ended_report(s, row, agent, turn)
      end
    else
      _unread -> keep.(s, %{at: now + unread_rest(s, now), stamp: :unread})
    end
  end

  # Past the bound with work open its notice is told. With none, only a row whose end nobody knows
  # (`unknown`, or no turn that carries it) held the report, so the last reply is the report.
  defp ends_bound(s, row, agent, %{open: open} = turn, waits) when open != [] or waits != [],
    do: open_settle(s, row, agent, Turn.chain_reply(turn), [], {:ok, turn})

  defp ends_bound(s, row, agent, turn, _waits), do: ended_report(s, row, agent, turn)

  defp ended_report(s, row, agent, turn) do
    # A turn a later one closed, or whose end line is there, stays so: only its limit is read.
    how = if turn_closed?({:ok, turn}), do: :closed, else: :unmoved
    drops = report_keys(s, turn)

    acted(s, agent, how, fn s ->
      of = turn |> Map.take([:began, :over]) |> Map.merge(quoted_of(turn))
      report = {:reply, Turn.chain_reply(turn), of}
      s = finish(s, row, "finished", report, "turn_end", drops)
      %{s | open_work: Map.delete(s.open_work, row.id)}
    end)
  end

  # F-1088: the messages of the turn the report quotes, for `Mailbox.report/6`, so that a reply
  # of theirs which the parent has does not wake it again in the report.
  defp quoted_of(turn), do: %{outside_of: turn[:outside_of]}

  # The report's turn may be one of its own after a turn that took a notice: it is not told twice.
  defp report_keys(s, %{progress: progress, uuid: uuid}),
    do: progress_keys(s, {:ok, %{progress: [%{uuid: uuid} | progress]}})

  # Its open runs and ends still to be told (`runs`), its held waits, and its last run's end. A call
  # told "later" (F-983) goes with the waits: its row stays when its message can't be stored, so its
  # time must count toward the bound.
  defp framework_work(s, row) do
    with {:ok, %{open: ids, ended: ended}} <- word_runs(s, row) do
      {waits, runs} = Enum.split_with(ids, &String.starts_with?(&1, ["wait:", "call:"]))

      {:ok,
       %{ids: runs, runs: Turn.work_names(runs), waits: Turn.work_names(waits), ended: ended}}
    end
  end

  # The same for a chain with work of its own open, whose bound names them all.
  defp named_runs(s, row) do
    with {:ok, work} <- framework_work(s, row),
         do: {:ok, %{open: work.ids, names: work.runs ++ work.waits, ended: work.ended}}
  end

  defp settle_gone(s, row, agent, uuid, {brief, turn}) do
    with {:ok, turn, s} <- gone_chain(s, row, agent, uuid, turn) do
      {reply, open} =
        with {:ok, turn} <- turn,
             do: {{Turn.chain_reply(turn), quoted_of(turn)}, turn.open},
             else: (_ -> {{nil, %{}}, []})

      drops = progress_keys(s, turn)
      acted(s, agent, :unmoved, &gone(&1, row, agent, brief, reply, open, drops))
    else
      _unread -> unheard(s)
    end
  end

  # The chain of a process that is gone, with the turns that took an end. None comes any more.
  defp gone_chain(s, row, agent, uuid, {:ok, %{open: []}} = turn) do
    with {:ok, rows} <- gone_rows(s, row, uuid),
         {{:ok, turn}, s} <- turn_with(s, row, agent, uuid, {turn, rows}),
         do: {:ok, turn, s}
  end

  defp gone_chain(s, _row, _agent, _uuid, turn), do: {:ok, turn, s}

  # The notices of ends to it that a turn has or may still have, stored since its brief.
  defp end_rows(s, row, uuid) do
    notices = &Mailbox.notices(s.mailbox, row.name, row.brief_uuid, after: uuid, timeout: &1)

    case bounded(s, :mailbox, notices) do
      {:ok, rows} ->
        {:ok,
         for(r <- rows, r.status not in ~w(undelivered superseded), Turn.end_name(r.key), do: r)}

      _unread ->
        :unread
    end
  end

  # The same for a process that is gone (`Delegate.tla`'s MarkAwaited): no mark is waited for, as
  # the log or the transcript itself says which of them a turn took.
  defp gone_rows(s, row, uuid) do
    with {:ok, rows} <- end_rows(s, row, uuid),
         do: {:ok, Enum.map(rows, &%{&1 | status: "delivered"})}
  end

  # The chain read again with the ends a turn has.
  defp turn_with(s, row, agent, uuid, {turn, rows}) do
    case for %{status: "delivered", marks: marks} <- rows, do: marks do
      [] -> {{:ok, turn}, s}
      ends -> turn_of(s, row, agent, uuid, ends)
    end
  end

  # Whether no turn is to come for this row. One delivered before the turn the chain is read from
  # is in no turn of it.
  defp taken?(%{status: "delivered"} = r, turn), do: r.marks not in turn.due or not r.later
  defp taken?(_row, _turn), do: false

  # What an interactive delegate whose process is gone left.
  defp gone(s, row, agent, brief, {reply, of}, open, drops) do
    cond do
      # F-543: background work open, and no turn will close the chain.
      open != [] ->
        notice = {:notice, open_notice(row, reply, open, :gone)}
        finish(s, row, "finished", notice, "open_work", drops)

      reply ->
        finish(s, row, "finished", {:reply, reply, of}, "transcript", drops)

      kill_seen(s, row) != :ok ->
        unheard(s)

      row.resumes > 0 ->
        finish(s, row, "failed", {:notice, @twice}, nil, drops)

      true ->
        resume(s, row, agent, brief != :absent)
    end
  end

  # F-927 (`RowMoves.tla`'s StepAct): `act` on a turn as the step read it, once its transcript
  # is read again. What the step decided on may be a settle old, so:
  #
  #   * a turn that ended at a usage limit (F-187's new-2) is neither a finish nor a kill. Its
  #     reply is the limit's line, and its process may be gone at the limit; the healer's word
  #     goes on with the turn (`go_on/5`), whose reply is the report;
  #   * with `:unmoved`, a transcript that moved since is not acted on. The session read idle, or
  #     the process gone, after that reply was read, so a line since may be a later reply of the
  #     same turn (TrustReply, TrustGone). The next settle reads it whole.
  defp acted(s, agent, how, act) do
    case interactive_limit(s, agent) do
      :none -> if how == :closed or still_there?(s, agent), do: act.(s), else: owe(s)
      _limited_or_unread -> s
    end
  end

  # Its transcript read again, and still where the step's one read of it came.
  defp unmoved?(s, agent) do
    cond do
      not match?({:ok, _}, read_file(s, agent)) -> false
      still_there?(s, agent) -> true
      true -> note(:owed) && false
    end
  end

  # A look with no answer says nothing of the transcript, so it is not taken as unmoved, also
  # when the step's own read found no place of it.
  defp still_there?(s, agent) do
    now = reached(s, agent)
    now != :unread and now == read_to(s, agent)
  end

  # The keys a chain's progress was told under before F-673, read from the transcript. The report
  # still names them, so a notice an earlier build left queued never goes in after it.
  defp progress_keys(s, {:ok, %{progress: progress}}),
    do: for(%{uuid: uuid} when is_binary(uuid) <- progress, do: "turn:#{s.host}:#{uuid}")

  defp progress_keys(_s, _turn), do: []

  # F-543 (`Delegate.tla`'s OpenBound): the chain open past `open_bound:`, from when this
  # process first read its latest turn ended with work open (in memory: a restart starts it
  # again). A command that never ends would hold the report for ever, so the row is settled
  # with the framework's notice, which names the work and holds the last reply, never as the
  # report. A later turn of the chain starts the bound again. One wake at the bound; not a poll.
  #
  # F-722, F-918 (`Watchdog.tla`'s WaitNotStall): the time its run waited or went on does not
  # count. While a run of its is open the bound starts again at each read, and then it counts
  # from the run's end. A read with no answer decides nothing.
  #
  # F-927: a row's runs are asked at most once per `@rest`, whatever the answer was, and not at
  # every step of a row that waits. The first ask after a restart is due at once. The bound acts
  # only on an ask just made, so it may act up to a rest late, never early.
  defp open_bound(s, row, agent, reply, open, {:ok, turn}) do
    key = List.last(turn.progress)[:uuid] || {:open, reply}
    act = &open_settle(&1, row, agent, reply, open, turn)
    bounded_open(s, row, key, {s.open_bound, &named_runs/2, act})
  end

  # `how`: the bound, the reader of its open runs, and what is done past the bound.
  defp bounded_open(s, row, key, how) do
    now = s.clock.()
    rest = if s.runs, do: @rest, else: 0
    entry = open_entry(s, row, key, now, rest)

    if entry.asked && now - entry.asked < rest,
      do: put_in(s.open_work[row.id], entry),
      else: open_ask(s, row, %{entry | asked: now}, rest, how)
  end

  # When the chain's latest open turn was first read here (`since`), when its runs were last
  # asked, whether one was open then (`waits`), and the row's next time (`at`). A new turn of
  # the chain starts the bound again and brings no ask of its own.
  defp open_entry(s, row, key, now, rest) do
    case s.open_work[row.id] do
      %{key: ^key} = entry ->
        entry

      # `gone_bound/4`'s, which asked nothing.
      %{key: {:gone, _started}} ->
        %{key: key, since: now, asked: nil, waits: false, at: now}

      %{asked: asked, waits: true} ->
        %{key: key, since: now, asked: asked, waits: true, at: asked + rest}

      %{asked: asked} ->
        at = max(now + s.open_bound, asked + rest)
        %{key: key, since: now, asked: asked, waits: false, at: at}

      nil ->
        %{key: key, since: now, asked: nil, waits: false, at: now}
    end
  end

  defp open_ask(s, row, %{asked: now} = entry, rest, {bound, runs, act}) do
    keep = &put_in(s.open_work[row.id], Map.merge(entry, &1))

    case runs.(s, row) do
      # F-877: no part tells of the run's end, so the row's time while it is open is the next ask.
      {:ok, %{open: [_ | _]} = work} ->
        keep.(%{since: now, waits: true, at: now + @rest, names: work[:names] || []})

      {:ok, %{ended: ended} = work} ->
        since = max(entry.since, min(ended || 0, now))
        kept = %{since: since, waits: false, names: work[:names] || []}

        if now - since >= bound,
          # Kept with a time ahead, for an act that finds the transcript moved or at a limit.
          do: act.(keep.(Map.put(kept, :at, now + @rest))),
          else: keep.(Map.put(kept, :at, max(since + bound, now + rest)))

      :unread ->
        keep.(%{at: now + @rest})
    end
  end

  defp open_settle(s, row, agent, reply, open, turn) do
    names = open ++ Map.get(s.open_work[row.id] || %{}, :names, [])
    notice = open_notice(row, reply, names, {:bound, s.open_bound})
    drops = progress_keys(s, {:ok, turn})

    acted(s, agent, :unmoved, &open_work(&1, row, notice, drops))
  end

  # The notice in place of a report.
  defp open_work(s, row, notice, drops) do
    s = finish(s, row, "finished", {:notice, notice}, "open_work", drops)
    %{s | open_work: Map.delete(s.open_work, row.id)}
  end

  defp open_notice(row, reply, open, why) do
    lead =
      case why do
        :gone ->
          "its process is gone while background work it started was still open"

        {:bound, ms} ->
          "its turn ended with background work still open, and no turn closed it within " <>
            "#{div(ms, 1000)} s"

        :forced when open == [] ->
          "the operator ended it before its report was taken"

        :forced ->
          "the operator ended it while its report waited for open work"
      end

    work = if open != [], do: " (#{Enum.join(open, "; ")})"
    "Delegate #{row.name} has no report: #{lead}#{work}. " <> last_reply(reply)
  end

  defp last_reply(nil), do: "It has no reply."
  defp last_reply(reply), do: "Its last reply, which is not a report:\n\n" <> reply

  # The transcript shows the turn ended: a later turn closed it, or Claude Code's turn-end line
  # follows its reply (F-269). Only then is the session file read, which says `shell` while a
  # background command the turn started runs on, and so never holds the report behind it.
  defp turn_closed?({:ok, %{closed: true}}), do: true
  defp turn_closed?({:ok, %{ended: true}}), do: true
  defp turn_closed?(_turn), do: false

  # What the transcript holds of the turn the row `uuid` began (`Transcripts.Fold.reply/2`),
  # read from its marked line once that is found (F-137's new-4): the transcript is read from
  # byte 0 only until then. A mark no longer at its offset (a file rewritten) is looked for again.
  # F-758 (`model/tla/TurnKept.tla`): each call has the reader read the file first, which reads
  # nothing while its sizes stand (F-743). The reading (`Fold.reading/2`) is kept for the row with
  # the account and the reader's offset after that read; while both stand, the reader took no new
  # line, and the kept reading, a fold of the same bytes, answers with no text read.
  #
  # F-960: `ends` are the notices of ends that a turn has (`Fold.reply/2`).
  defp turn_of(s, row, agent, uuid, ends \\ []) do
    case reading_of(s, row, agent, uuid) do
      {{:ok, reading}, s} -> {{:ok, with_times(Fold.reply(reading, ends), reading)}, s}
      unread -> unread
    end
  end

  defp with_times({:ok, turn}, reading), do: {:ok, Map.merge(turn, Fold.ran(reading, turn.at))}
  defp with_times(:absent, _reading), do: :absent

  defp reading_of(s, row, %{session_id: sid} = agent, uuid) when is_binary(sid) do
    with {:ok, _path} <- transcript(s, agent) do
      stamp = stamp(s, agent)

      case kept(s, row, {:reading, uuid}, stamp) do
        {:ok, reading} -> {{:ok, reading}, s}
        :none -> read_more(s, row, agent, uuid, stamp)
      end
    else
      other -> {{:unread, other}, s}
    end
  end

  defp reading_of(s, _row, _agent, _uuid), do: {{:unread, :no_session}, s}

  defp transcript_path(s, agent) do
    with {:ok, dir} <- Accounts.config_dir(s.accounts, agent.account),
         do: Transcripts.path(dir, agent.cwd, agent.session_id)
  end

  # The agent's transcript's path, once its reader has read the file (F-758): by the settle's
  # one read when it was in it (F-927).
  defp transcript(s, agent) do
    case place(s, agent) do
      {:ok, _place} ->
        transcript_path(s, agent)

      :unread ->
        note(:cut)
        {:unknown, :transcript_unread}

      :none ->
        read_file(s, agent)
    end
  end

  # Its path, once its reader has read the file now.
  defp read_file(s, %{session_id: sid} = agent) do
    with {:ok, path} <- transcript_path(s, agent),
         {:ok, %{failed: []}} <-
           bounded(
             s,
             :transcript_read,
             &Transcripts.read(s.transcripts, [{agent.account, sid, path}], timeout: &1)
           ) do
      {:ok, path}
    else
      other ->
        note(:cut)
        other
    end
  end

  # F-1096 (`TurnKept.tla`'s GoesOn): the bytes past the kept reading go into it, when they are of
  # the file it read: the same account and count of rewrites, a text the reader folded, and the
  # reading's own seam before them. Else the text is read whole, from the mark's line.
  defp read_more(s, row, agent, uuid, stamp) do
    with %{to: to, seam: seam} = reading <- grown(s, row, {:reading, uuid}, stamp),
         size = byte_size(seam),
         {:ok, %{bytes: <<^seam::binary-size(^size), new::binary>>, folded: true}} <-
           text_from(s, agent, to - size) do
      read_into(s, row, agent, uuid, {reading, new, stamp})
    else
      {:unknown, _} = other -> unread(other, s)
      _another_file -> read_whole(s, row, agent, uuid, stamp)
    end
  end

  defp grown(s, %{id: id}, key, {account, %{rewrites: rewrites}}) do
    case s.own do
      %{^id => %{^key => {{^account, %{rewrites: ^rewrites}}, reading}}} -> reading
      _ -> :none
    end
  end

  defp grown(_s, _row, _key, _stamp), do: :none

  defp read_whole(s, row, agent, uuid, stamp) do
    from = Map.get(s.marks, {agent.session_id, uuid}, 0)
    reading = Fold.reading(Waiter.mark(uuid), from)

    case text_from(s, agent, from) do
      {:ok, %{bytes: bytes} = text} ->
        stamp = if text[:folded] == true, do: stamp
        read_into(s, row, agent, uuid, {reading, bytes, stamp})

      none when none in [:past, {:refused, :no_file}] ->
        found(s, row, agent, uuid, reading, nil)

      other ->
        unread(other, s)
    end
  end

  defp read_into(s, row, agent, uuid, {reading, bytes, stamp}) do
    reading = named(:fold_reading, fn -> Fold.read_on(reading, bytes) end)
    found(s, row, agent, uuid, reading, stamp)
  end

  # A mark not at the place it had is looked for from the file's start.
  defp found(s, row, agent, uuid, reading, stamp) do
    key = {agent.session_id, uuid}

    case {reading.at, s.marks} do
      {nil, %{^key => _}} ->
        read_whole(%{s | marks: Map.delete(s.marks, key)}, row, agent, uuid, stamp)

      {at, marks} ->
        s = if at, do: %{s | marks: Map.put(marks, key, at)}, else: s
        {{:ok, reading}, keep(s, row, {:reading, uuid}, stamp, reading)}
    end
  end

  defp unread(other, s) do
    note(:cut)
    {{:unread, other}, s}
  end

  # What a kept read stands on (`TurnKept.tla`): the agent's account, and its transcript
  # reader's offset and the rewrites it found, read with no file read; nil when not read, which
  # keeps nothing. A move changes the account; a file the reader folded anew moves the count.
  # In a step that shares the settle's one read, its place then (F-927).
  defp stamp(s, agent) do
    case read_to(s, agent) do
      {:ok, stamp} -> stamp
      :unread -> nil
    end
  end

  # Where the step's read of the transcript came: `{:ok, nil}` when the reader has none of it.
  defp read_to(s, agent) do
    case place(s, agent) do
      {:ok, nil} -> {:ok, nil}
      {:ok, at} -> {:ok, {agent.account, at}}
      :none -> reached(s, agent)
      :unread -> :unread
    end
  end

  # The same, of the reader now.
  defp reached(s, agent) do
    reached = &Transcripts.reached(s.transcripts, agent.account, agent.session_id, timeout: &1)

    case bounded(s, :transcript_offset, reached) do
      {:ok, at} -> {:ok, {agent.account, at}}
      {:refused, :unknown_session} -> {:ok, nil}
      _unread -> :unread
    end
  end

  # F-261, F-758: a read kept for `row` under `key` (`own`), answered while its stamp stands.
  defp kept(_s, _row, _key, nil), do: :none

  defp kept(s, %{id: id}, key, stamp) do
    case s.own do
      %{^id => %{^key => {^stamp, value}}} -> {:ok, value}
      _ -> :none
    end
  end

  # F-758 (`TurnKept.tla`'s KeepUnfolded): a read with no stamp, or of a text the reader has
  # not folded (`Transcripts.text/5`'s `folded`), is used once and drops what was kept.
  defp keep(s, %{id: id}, key, nil, _value),
    do: %{s | own: Map.update(s.own, id, %{}, &Map.delete(&1, key))}

  # Beside it stays only what the row still asks: a running row's readings go once its report is
  # taken, and a word's once another word follows it (F-1096).
  defp keep(s, row, key, stamp, value) do
    asked =
      if row.status == "finished" and row.report == "taken",
        do: [:place],
        else: [:place, {:reading, row.brief_uuid}, {:reading, Turn.uuid(row)}]

    own = s.own |> Map.get(row.id, %{}) |> Map.take(asked) |> Map.put(key, {stamp, value})
    %{s | own: Map.put(s.own, row.id, own)}
  end

  # The session file of its process reads its turn ended (`Sessions.Turn.interactive/4`).
  defp turn_ended?(s, agent), do: interactive_turn(s, agent) == {:ok, true}

  defp interactive_turn(s, agent),
    do: with({:ok, turn} <- interactive_state(s, agent), do: {:ok, turn in [:idle, :ended]})

  defp interactive_state(s, agent) do
    with {:ok, rows} <- files_of(s, agent.account),
         do: {:ok, SessionsTurn.interactive(agent, rows, false, s.clock.())}
  end

  # By the settle's one read when the account is in it (F-927), else read now.
  defp files_of(s, account) do
    case s.shared[:files] do
      %{^account => files} -> heard(files)
      :unread -> heard(:unread)
      _none -> if match?({:ok, _}, registry_read(s)), do: account_files(s, account), else: :unread
    end
  end

  defp registry_read(s), do: bounded(s, :registry_read, &Registry.read(s.registry, timeout: &1))

  defp account_files(s, account) do
    case bounded(s, :registry_rows, &Registry.rows(s.registry, account, timeout: &1)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      _unread -> :unread
    end
  end

  # F-842: within what the reads left. Not made or not answered, the row is ended at the next
  # settle, which the timer brings: nothing here moves on before Sessions answers.
  defp ended(s, row) do
    case made(s, :sessions_ended, &Sessions.ended(s.sessions, row.name, timeout: &1)) do
      # Asked again at the next settle: what it refused for is no fact of the row's signs.
      {:refused, _} -> owe(s)
      answer -> untold(s, answer)
    end
  end

  # F-301, `Delegate.tla`'s seat: a finished delegate's lease ends with its turn once its
  # report is delivered, not when its agent row is free. Only under a Scheduler, and only of a
  # process that runs: one gone ends, as before.
  defp seat(%{scheduler: nil} = s, _row, _agent), do: s

  defp seat(s, %{status: "finished"} = row, agent) do
    if Agents.running?(agent), do: seat_step(s, row, agent, row.seat), else: s
  end

  defp seat(s, _row, _agent), do: s

  # SeatCloses: the gate closed first, durable, so Mailbox marks nothing while it is read
  # again; SeatFrees: still quiet, free (Delegates.Work answers it ended, and the Scheduler
  # releases its leases at its cue of this row); else held again, and the rows go in.
  defp seat_step(s, %{report: "taken"} = row, agent, nil) do
    if quiet?(s, row, agent) do
      write(s, row, seat: "closing")
      seat_step(s, row_now(s, row.id), agent, "closing")
    else
      s
    end
  end

  # F-927: read again, so by nothing the settle's rows share.
  defp seat_step(s, row, agent, "closing") do
    write(s, row, seat: if(quiet?(%{s | shared: nil}, row, agent), do: "free", else: nil))
    s
  end

  # SeatAsked: a row stored after the last ask can go in now (F-1081). The row says asking first, so the
  # Scheduler's owner reads it live from its grant on; then it asks under this ask's id.
  defp seat_step(s, row, agent, "free") do
    case waking_open(s, row) do
      {:ok, ids} -> seat_asked(s, row, agent, ids)
      _unread -> s
    end
  end

  # SeatAskedAgain: a row left asking by a restart asks again under the same id; the lease is
  # looked up first, so a grant written before answers it at once.
  defp seat_step(s, row, agent, "asking"), do: seat_ask(s, row, agent)
  defp seat_step(s, _row, _agent, _seat), do: s

  defp seat_asked(s, row, agent, ids) do
    with [_ | _] <- ids,
         newest = Enum.max(ids),
         true <- newest > (row.asked_for || 0) do
      n = (row.seats || 0) + 1
      write(s, row, seat: "asking", seats: n, asked_for: newest)
      seat_ask(s, row_now(s, row.id), agent)
    else
      _ -> s
    end
  end

  # F-638: each delegate whose latest row is finished with its seat free, its process running,
  # asks for its seat as SeatAsked does, when a `mailbox` cue comes, not at its row's step of a
  # settle. On a host with many rows that step came 107 s after the message, though each seat
  # was then granted at once. A row asks only for a row stored since its last ask, so a cue
  # with nothing new asks nothing. `Team.tla`'s seat caller and SeatQueues.
  # F-654: a pass read the latest row of every name ever on the host, and the agent and Mailbox
  # rows of each finished one with its seat free, at every `mailbox` cue. Only a row stored
  # since the last pass makes an ask due: a seat frees only when no row to it is open, and a
  # refused ask was for the newest row then. So a pass reads Mailbox's addressees above its mark,
  # moves the mark to the newest row it read, and steps only those names and the ones whose read
  # did not answer last time. A row stored during the pass is above that mark: its cue makes the
  # next pass. With no mark (a new process's first pass) it reads every name. A pass whose Mailbox
  # read does not answer changes nothing, and one more pass comes after `again_after:` (F-860).
  # F-1081: news not yet due asks nothing, and no row is stored when it comes due. `Mailbox`
  # cues then, and the settle that cue brings asks at the row's own step (NewsDue).
  # `Team.tla`'s SeatRead, SeatStep, NoLostAsk; `Break_Team_SeatMarkAtEnd`,
  # `Break_Team_SeatNoFullPass`, `Break_Team_SeatNewsUnsaid`.
  defp seats(%{scheduler: nil} = s), do: s

  defp seats(s) do
    stored = bounded(s, :mailbox, &Mailbox.stored_after(s.mailbox, s.seat_mark, timeout: &1))

    case stored do
      {:ok, %{last: last, to: to}} ->
        rows = seat_rows(s, to)
        s = %{s | seat_mark: last, seat_names: MapSet.new()}
        s = Enum.reduce(rows, s, &seat_pass(&2, &1))
        if MapSet.size(s.seat_names) == 0, do: s, else: seats_again(s, :unread)

      _unread ->
        seats_again(s, :unread)
    end
  end

  defp seat_rows(s, :all), do: Table.free_seats(s.db, s.host)

  defp seat_rows(s, names),
    do: Table.latest_among(s.db, s.host, Enum.uniq(names ++ MapSet.to_list(s.seat_names)))

  defp seat_pass(s, %{status: "finished", seat: "free"} = row) do
    agent = agent(s, row)

    case Agents.running?(agent) && waking_open(s, row) do
      false -> s
      {:ok, ids} -> seat_asked(s, row, agent, ids)
      _unread -> update_in(s.seat_names, &MapSet.put(&1, row.name))
    end
  end

  defp seat_pass(s, _row), do: s

  defp seat_ask(s, row, agent) do
    key = Work.key(s.host, row.id)

    request = %{
      id: "delegate:#{key}:#{row.created_at}:#{row.seats}",
      class: :delegate,
      module: agent.project,
      account: agent.account,
      units: s.lease,
      holder: {"delegate", key}
    }

    # F-842: within what the reads left. A request not made, or one not answered within less
    # than its own 5 s, says nothing of the Scheduler: the row stays `asking`, and its next step
    # asks again under the same id (SeatAskedAgain). A request the Scheduler read after its
    # bound is refused and holds nothing (F-306). One given its whole 5 s settles as before.
    short? = s.ends != nil and s.ends - now() < @step

    case made(s, :scheduler_request, &Scheduler.request(s.scheduler, request, timeout: &1)) do
      {:queued, %{id: id}} ->
        put_in(s.pending[id], %{id: row.id, seat: row.seats, parent: nil, name: row.name})

      :not_made ->
        untold(s, :not_made)

      {:unknown, _} = unknown when short? ->
        untold(s, unknown)

      answer ->
        seated(s, row, answer)
    end
  end

  # SeatTold: granted, held again, and the rows go in at Mailbox's next mark; refused (or not
  # answered), free again, and its parent told once, under the ask's key: only a row stored
  # after this ask asks again. The rows wait meanwhile, and a stop or its end settles them.
  defp seated(s, %{status: "finished", seat: "asking"} = row, {:ok, _lease}) do
    write(s, row, seat: nil)
    s
  end

  # F-842: the notice within the step's reserve (`telling/3`), and first: one not made or not
  # answered leaves the row `asking`, so its next step asks and tells again. Under its key
  # Mailbox stores it once, so a notice stored late is not told twice.
  defp seated(s, %{status: "finished", seat: "asking"} = row, {_, why}) do
    key = "seat:#{s.host}:#{row.id}:#{row.seats}"

    text =
      "Your delegate #{row.name} is finished and its seat was freed; a message to it waits, " <>
        "and its lease for the next turn was not granted (#{seat_refusal(why)}). " <>
        "A later message asks again."

    parent = agent(s, row).parent
    opts = [key: key, kind: :notice, mode: :next_turn]
    notify = &Mailbox.notify(s.mailbox, parent, text, [timeout: &1] ++ opts)

    case telling(s, :mailbox_notify, notify) do
      {:not_made, s} ->
        s

      {{:unknown, _}, s} ->
        s

      {_told, s} ->
        write(s, row, seat: "free")
        s
    end
  end

  defp seated(s, _row, _answer), do: s

  defp seat_refusal({why, at}) when is_integer(at),
    do: "#{seat_refusal(why)}; ask again after #{iso(at)}"

  defp seat_refusal({:held, why}), do: "this host is held: #{why}"
  defp seat_refusal(why) when is_atom(why), do: Atom.to_string(why)
  defp seat_refusal(why), do: inspect(why)

  # Its report delivered, its process idle in an ended turn, waiting on no person, and nothing
  # due to it in Mailbox: `{:quiet, key, fold}`, the key its fold's offset, which any event of
  # it moves; `:busy`; or `:unread` when a read failed. A read that fails is not quiet.
  defp quiet_state(s, row, agent, read \\ &followed/2) do
    with {:delivered, true} <- {:delivered, delivered?(s, row)},
         false <- Agents.moving?(agent),
         {:ok, fold} <- read.(s, agent),
         {:ok, true} <- ended_turn(s, agent, fold),
         false <- Enum.any?(fold.requests, fn {_, r} -> r.state == :held end),
         {:ok, []} <- open_to(s, row) do
      {:quiet, fold.offset, fold}
    else
      {:delivered, false} -> :busy
      true -> :busy
      {:ok, false} -> :busy
      {:ok, [_ | _]} -> :busy
      _unread -> :unread
    end
  end

  defp quiet?(s, row, agent), do: match?({:quiet, _, _}, quiet_state(s, row, agent))

  # F-437, `Delegate.tla`'s BoundPasses437 and DelegateEnds: a finished delegate quiet for
  # `end_bound:` from this process's first read of that state (in memory: a restart starts it
  # again) ends by itself. Any event of it or a row to it moves the state and starts the bound
  # again, so its parent may still message it first. A kept one (`keep:`) is left for a stop.
  defp own_end(s, %{status: "finished", report: "taken", keep: keep} = row, agent)
       when keep != 1 do
    if Agents.running?(agent), do: own_end_step(s, row, agent, s.clock.()), else: s
  end

  defp own_end(s, _row, _agent), do: s

  defp own_end_step(s, row, agent, now) do
    s = settle_rows(s)

    case quiet_state(s, row, agent, &settle_fold/2) do
      {:quiet, key, fold} ->
        entry =
          case s.quiet[row.id] do
            %{key: ^key} = entry -> entry
            _ -> %{key: key, since: now, stopped: false, tries: 0, retry: nil, waits: false}
          end

        left = s.end_bound - (now - entry.since)

        cond do
          entry.stopped ->
            s

          # F-952: `retry` alone is a wake; it holds a try only after a stop that was asked.
          entry.waits and now < entry.retry ->
            s

          # F-927: due by what the settle's rows share, which is older than this step: read again
          # by this row alone, and it ends only when still quiet (EndFromPass).
          left <= 0 and s.shared != nil ->
            %{own_end_step(%{s | shared: nil}, row, agent, now) | shared: s.shared}

          left <= 0 ->
            stopped = end_quiet(s, row, agent, entry, fold)
            # Not handed on (its log moved, or its claim was not taken): a wake to try again.
            retry = if stopped, do: entry.retry, else: retry_at(s, entry)

            entry = %{
              entry
              | stopped: stopped,
                tries: entry.tries + 1,
                retry: retry,
                waits: false
            }

            put_in(s.quiet[row.id], entry)

          true ->
            put_in(s.quiet[row.id], entry)
        end

      :busy ->
        %{s | quiet: Map.delete(s.quiet, row.id)}

      :unread ->
        s
    end
  end

  # The end a stop takes: its claim in `Acts` on the state a parent's fix claims (`fix_state/3`'s,
  # read here as there, F-569), so the two refuse each other while one is in flight; a
  # headless delegate's log read again just before, so a turn it began since moves it (as
  # `unmoved/4`); then, in a task, `Mailbox` read again for any row open to it, queued or
  # sending (`Sessions.stop/3` refuses only a sending one, and an interactive delegate has no
  # log to read), and `Sessions.stop/3` only when none is; the agent row `ended` at the cue
  # after, as for a stop. True once the stop is handed on. A stop not made, or one that did not
  # answer ok, is told back (`{:own_end_failed, id, key, asked}`), and the end is tried again while
  # the state lasts: a stop not asked frees its claim for that try, and the claim of one that
  # answered unknown, or was cut by a restart, is taken over by the next, as a parent's end takes
  # it (F-952, `StopClaim.tla`'s Over).
  defp end_quiet(s, row, agent, entry, fold) do
    with :ok <- still(s, agent, fold),
         {:ok, act} <- claim_end(s, row, agent) do
      Logger.info("Delegates: #{row.name} is finished and quiet past #{s.end_bound} ms; it ends")
      me = self()
      key = entry.key

      Task.start(fn ->
        {answer, asked} =
          case Mailbox.open_to(s.mailbox, row.name, timeout: @step) do
            {:ok, []} -> {Sessions.stop(s.sessions, row.name, stop_opts(s, agent)), true}
            {:ok, ids} -> {{:refused, {:open, ids}}, false}
            other -> {other, false}
          end

        if act, do: settle_end(s.acts, act, answer, asked)

        unless match?({:ok, _}, answer),
          do: GenServer.cast(me, {:own_end_failed, row.id, key, asked})

        GenServer.cast(me, :cue)
      end)

      true
    else
      _ -> false
    end
  end

  # A quiet end's retry still to come is kept; a passed one, or none, is `@end_retry` from now.
  # The time is on the app's clock: a wake that came before it finds it kept again.
  defp retry_at(s, %{retry: at}) when is_integer(at) do
    now = s.clock.()
    if at > now, do: at, else: now + @end_retry
  end

  defp retry_at(s, _entry), do: s.clock.() + @end_retry

  defp still(s, agent, fold) do
    with true <- Agents.headless?(agent) or :interactive,
         {:ok, now} <-
           bounded(
             s,
             :stream_session,
             &Stream.read_session(s.stream, agent.session_id, timeout: &1)
           ),
         true <- now.offset == fold.offset or :moved do
      :ok
    else
      :interactive -> :ok
      other -> other
    end
  end

  defp claim_end(%{acts: nil}, _row, _agent), do: {:ok, nil}

  defp claim_end(s, row, agent) do
    with {:ok, row, agent, fold} <- child(s, agent.parent, row.name),
         {:ok, state} <- claimed(s, row, agent, fold),
         do: claim(s, row, state)
  end

  # F-842: the claim within what the reads left, which can be a few ms. A claim Acts took after
  # this step gave up on it would be left claimed, with no one to settle it, and every later end
  # of that state refused. So it carries a deadline on the clock Acts reads (`caller_deadline:`,
  # this process's `clock:`, the app's one clock): Acts refuses one it reads at or past it with
  # `:caller_gone` and writes nothing. The deadline is `@claim_slack` before the call's own end,
  # so a claim taken just in time is still answered here. With less than twice that left, no
  # claim is made. A refusal and a claim not made alike are tried again at `@end_retry`.
  defp claim(s, row, state) do
    left = if s.ends, do: s.ends - now(), else: @step

    if left < 2 * @claim_slack do
      :not_made
    else
      bounded(s, :acts_claim, fn ms ->
        deadline = s.clock.() + ms - @claim_slack
        opts = [timeout: ms, caller_deadline: deadline, over: :unverified]
        Acts.claim(s.acts, actor(s), row.name, state, :end, opts)
      end)
    end
  end

  # Claim.tla's Free: a stop refused, or never asked, acted on nothing.
  defp settle_end(acts, act, answer, asked) do
    case answer do
      {:refused, why} -> Acts.settle(acts, act, :failed, reason: why, free: true)
      {:unknown, why} when not asked -> Acts.settle(acts, act, :failed, reason: why, free: true)
      _ -> Acts.answered(acts, act, answer)
    end
  end

  # The rows that can go in now: news that is not due yet waits on purpose, so it is no stall
  # (F-1077) and asks for no seat (F-1081). It still holds a stop, an end and a seat already
  # held (`open_to/2`).
  defp waking_open(s, %{name: name}) do
    case s.shared[:mail] do
      %{open: %{^name => ids}, news: news} ->
        note(:mail)
        {:ok, ids -- news}

      :unread ->
        note(:mail)
        heard(:unread)

      _none ->
        bounded(s, :mailbox, &Mailbox.open_to(s.mailbox, name, status: :waking, timeout: &1))
    end
  end

  # By the settle's one read when the row is in it (F-927), else asked now. Either way the step
  # stands on `Mailbox`, so its next cue walks the row again.
  defp open_to(s, %{name: name}) do
    case s.shared[:mail] do
      %{open: %{^name => ids}} ->
        note(:mail)
        {:ok, ids}

      :unread ->
        note(:mail)
        heard(:unread)

      _none ->
        bounded(s, :mailbox, &Mailbox.open_to(s.mailbox, name, timeout: &1))
    end
  end

  # A report once delivered stays so, so an older read of it is as good.
  defp delivered?(s, %{name: name, brief_uuid: key}) do
    answer =
      case s.shared[:mail] do
        %{open: %{^name => _ids}, answers: answers} ->
          note(:mail)
          {:ok, answers[key]}

        :unread ->
          note(:mail)
          heard(:unread)

        _none ->
          bounded(s, :mailbox, &Mailbox.answer_to(s.mailbox, key, timeout: &1))
      end

    match?({:ok, %{status: "delivered"}}, answer)
  end

  # Its process is gone with no result of its turn. TranscriptRead: a last reply is a finish.
  # KillSeen: a second kill is the report; a first is resumed once the agent row is free, which
  # Sessions' settle and cue bring (Sessions refuses to start a name whose process may live). A
  # read that fails decides nothing, and so does a kill not yet recorded (`kill_seen/2`).
  defp exited(s, row, agent, fold) do
    decides? = row.resumes > 0 or Agents.free?(agent)

    with {:ok, tr} <- last_line(s, agent, fold) do
      cond do
        tr.ends_with_reply ->
          finish(s, row, "finished", {:reply, tr.last_reply.text, %{}}, "transcript")

        decides? and kill_seen(s, row) != :ok ->
          unheard(s)

        row.resumes > 0 ->
          finish(s, row, "failed", {:notice, @twice})

        Agents.free?(agent) ->
          resume(s, row, agent, went_in?(row, fold))

        true ->
          s
      end
    else
      _ -> unheard(s)
    end
  end

  # A headless delegate's transcript as it is now, which says whether it ends with a reply.
  defp last_line(s, agent, fold) do
    t = s.transcripts
    session = {agent.account, agent.session_id, fold.transcript}

    with {:ok, %{failed: []}} <-
           bounded(s, :transcript_read, &Transcripts.read(t, [session], timeout: &1)) do
      bounded(
        s,
        :transcript_session,
        &Transcripts.session(t, agent.account, agent.session_id, timeout: &1)
      )
    end
  end

  defp went_in?(row, fold), do: match?(%{state: :delivered}, fold.messages[row.brief_uuid])

  # The row counts the resume before Sessions is asked: a restart never asks it twice. When the
  # brief had gone in, Mailbox takes the word to go on first, under the row's new uuid; when it
  # had not, Mailbox has the brief due again. A word Mailbox did not take leaves the row
  # running, for the next cue.
  # An interactive delegate's resume carries the first row due to it as its prompt (the word
  # to go on, or the brief again), marked by launch after the claim; a mark refused answers the
  # claim and leaves the row running for the next cue.
  #
  # F-1102 (`EndAtRest.tla`'s Claim, Lost): a launch refused ran nothing, so its claim is free and a
  # later cue claims again, its word to go on the same row. A claim that is over with the row not
  # counted was cut by a restart: no later cue can take it, so the row is settled failed.
  defp resume(s, row, agent, went_in?) do
    uuid = if went_in?, do: Turn.word_uuid("resume:#{s.host}:#{row.id}:#{row.resumes}")
    go_on = fn -> Mailbox.go_on(s.mailbox, row.name, Turn.resumed(), uuid) end
    deadline = with {:ok, p} <- Map.fetch(s.projects, agent.project), do: deadline(s, p)

    with {:ok, p} <- Map.fetch(s.projects, agent.project) |> known(agent.project),
         {:ok, account, moved} <- resume_account(s, agent.account, newest(s, switched(s, row))),
         :ok <- OnHost.resumes(s.on_host, s.db, row.name),
         {:ok, _} <-
           if(uuid,
             do: named(:mailbox_go_on, go_on),
             else: {:ok, nil}
           ),
         {:ok, act} <- claim_resume(s, row),
         {:ok, launched} <-
           launch_first(s, %{row | deadline: deadline}, how(agent)) |> told(s, act) do
      at = System.os_time(:millisecond)
      fields = [status: "resuming", resumes: 1, called_at: at, deadline: deadline]
      write(s, row, fields ++ [resume_uuid: uuid])
      start = {:resume, agent.session_id, copy(s, agent, account.name, moved)}
      s = call_sessions(s, row_now(s, row.id), p, account, start, nil, launched)
      if act, do: put_in(s.pending, Map.new(s.pending, &with_act(&1, row.id, act))), else: s
    else
      {:refused, _} = refused ->
        elem(answered(s, row, refused), 1)

      {:not_claimed, {:refused, {:already_claimed, _}}} ->
        finish(s, row, "failed", {:notice, @resume_cut})

      _not_taken ->
        unheard(s)
    end
  end

  # Whether the delegate's turn is at a usage limit, and its process lives: a headless one's by
  # its stream (`Delegates.Turn.next/2`'s `:limited`), an interactive one's by its transcript,
  # whose last limit line no turn followed (F-187's new-2).
  defp limited_turn(s, row, agent) do
    case how(agent) do
      :headless ->
        with {:ok, fold} <- followed(s, agent) do
          case Turn.next(row, fold) do
            :limited -> {:ok, not fold.gone}
            other -> later_limit(row, fold, other)
          end
        end

      :interactive ->
        case interactive_limit(s, agent) do
          :limited -> {:ok, Agents.running?(agent)}
          other -> {:refused, {:not_limited, other}}
        end
    end
  end

  # F-975: its brief has a result, and the turn that took a run's end is at the limit.
  defp later_limit(%{status: "running", report: "none"}, fold, {:finished, _} = other) do
    if Stream.Fold.limited?(fold.last_result),
      do: {:ok, not fold.gone},
      else: {:refused, {:not_limited, other}}
  end

  defp later_limit(_row, _fold, other), do: {:refused, {:not_limited, other}}

  # An interactive delegate's transcript, read now: `:limited` while its last limit line is the
  # last turn's end (no turn followed it), `:none` otherwise; a read that fails, `:unread`.
  defp interactive_limit(s, %{session_id: sid} = agent) when is_binary(sid) do
    t = s.transcripts

    with {:ok, dir} <- Accounts.config_dir(s.accounts, agent.account),
         {:ok, path} <- Transcripts.path(dir, agent.cwd, sid),
         {:ok, %{failed: []}} <-
           bounded(
             s,
             :transcript_read,
             &Transcripts.read(t, [{agent.account, sid, path}], timeout: &1)
           ),
         {:ok, tr} <-
           bounded(
             s,
             :transcript_session,
             &Transcripts.session(t, agent.account, sid, timeout: &1)
           ) do
      if match?(%{followed: false}, tr[:limit]), do: :limited, else: :none
    else
      _ -> heard(:unread)
    end
  end

  defp interactive_limit(_s, _agent), do: :unread

  # A row whose word to go on this stores: a running one, whose brief's turn (or an earlier
  # word's) is still open, or a finished interactive one (F-415): its report was taken, its
  # session lives, and a later turn of it stopped at the limit. A headless one's process ends
  # with its report, so no later turn of it stops at a limit.
  defp word_status?(%{status: "running"}, _agent), do: true
  defp word_status?(%{status: "finished"}, agent), do: how(agent) == :interactive
  defp word_status?(_row, _agent), do: false

  # A running row's word is its turn's: the row's turn is that word's from now, so its reply
  # is the report.
  defp running_word(s, row, agent, live?, {text, key, resume?}, from) do
    uuid = Turn.word_uuid(key)

    case Mailbox.go_on(s.mailbox, row.name, text, uuid) do
      {:ok, _} ->
        if row.resume_uuid != uuid, do: write(s, row, resume_uuid: uuid)
        row = row_now(s, row.id)

        cond do
          # Before a move (F-191): the word is held, and the move's resume carries it.
          not resume? -> {:reply, {:ok, :stored}, s}
          live? and Agents.running?(agent) -> {:reply, {:ok, :live}, s}
          Agents.free?(agent) -> went_on(s, row, agent, from)
          true -> {:reply, {:refused, :session_running}, s}
        end

      other ->
        {:reply, other, s}
    end
  end

  # A finished row's word (F-415) goes on with the later turn that stopped at the limit, not
  # with a report: its report stays taken, and the row's turn is not moved to the word, so
  # nothing reads the word's reply as a second report. It is a notice under the limit's key,
  # stored once per limit, as a main's word is. Held before a move, the move's resume carries
  # it; at the reset `Mailbox` hands it into the live session's ended turn. A gone process is
  # not resumed for it: the delegate's work is done, and the refusal writes nothing.
  defp finished_word(s, row, live?, text, key, resume?) do
    if resume? and not live? do
      {:refused, {:finished, :gone}}
    else
      case Mailbox.notify(s.mailbox, row.name, text, key: key, kind: :notice, mode: :next_turn) do
        {:ok, _} -> if resume?, do: {:ok, :live}, else: {:ok, :stored}
        other -> other
      end
    end
  end

  # The word to go on after a usage limit, as the resume's first line (F-152), or an
  # interactive one's prompt by launch (F-191), under the start's lease (no claim of its own:
  # the limit's healer claimed the act). It is not the resume after a kill, so `resumes` stays
  # as it was. The caller waits for Sessions' answer.
  defp went_on(s, row, agent, from) do
    with {:ok, p} <- Map.fetch(s.projects, agent.project) |> known(agent.project),
         deadline = deadline(s, p),
         {:ok, account, moved} <- resume_account(s, agent.account, newest(s, switched(s, row))),
         {:ok, launched} <- launch_first(s, %{row | deadline: deadline}, how(agent)) do
      at = System.os_time(:millisecond)
      write(s, row, status: "going_on", called_at: at, deadline: deadline)
      start = {:resume, agent.session_id, copy(s, agent, account.name, moved)}
      {:noreply, call_sessions(s, row_now(s, row.id), p, account, start, from, launched)}
    else
      {:refused, _} = refused -> {:reply, refused, s}
      {:unknown, _} = unknown -> {:reply, unknown, s}
      not_launched -> {:reply, {:refused, not_launched}, s}
    end
  end

  # F-209 (F-207's new-2; `Move.tla`'s ResumeHere, CopyAsked and NoResumeOnRefused): a resume
  # runs on its agent row's account, where its conversation is, while `usable:` takes that
  # account. Refused there (the app flags it, or its login is gone), it runs on the account the
  # pick finds among the others for `model`, the one the resume launches on (F-1080), its
  # conversation copied there first, as a main session's resume does (F-177); with none usable
  # it is refused with its own account's reason, and never runs on a refused account. A check
  # that could not tell decides nothing: the next cue asks again. Its own account's windows are
  # not read here: a resumed turn at a limit is the limit's (`Limit.tla`).
  defp resume_account(s, own, model) do
    case s.usable.(own) do
      {:ok, account} ->
        {:ok, account, nil}

      {:refused, why} ->
        case pick(s, s.accounts.names -- [own], model: model) do
          {:ok, account} -> {:ok, account, %{from: own, why: why}}
          {:refused, {:usage, :unread}} -> {:unknown, {:usage, :unread}}
          {:refused, {why, _}} = none when why in [:allowance, :kept_for_mains] -> none
          {:refused, _none_usable} -> {:refused, why}
          unknown -> unknown
        end

      {:unknown, why} ->
        {:unknown, {:account, own, why}}
    end
  end

  # The conversation, from the agent row's account to the one the resume runs on, as the
  # `Mover` copies a move's and `Mains` a resume's (`Transcripts.Copy`, `Move.tla`'s
  # ResumeCopy): its process is gone, so the transcript is final. Run in the resume's task, an
  # act `copy` in `Acts` (with `acts:`); refused, the resume is refused `{:copy, reason}`, as any
  # refused resume, and `Sessions` is not called.
  defp copy(_s, _agent, _to, nil), do: fn -> :ok end

  defp copy(s, agent, to, %{from: from, why: why}) do
    {accounts, acts, actor} = {s.accounts, s.acts, actor(s)}
    detail = %{from: from, to: to, session_id: agent.session_id, because: why}

    fn ->
      copied =
        with {:ok, source} <- Accounts.config_dir(accounts, from),
             {:ok, target} <- Accounts.config_dir(accounts, to),
             do: Transcripts.Copy.copy(source, target, agent.cwd, agent.session_id)

      case copied do
        :ok ->
          if acts,
            do: Acts.record(acts, actor, "agent:" <> agent.name, :copy, :verified, detail: detail)

          :ok

        {:refused, reason} ->
          fields = [detail: detail, reason: reason]
          if acts, do: Acts.record(acts, actor, "agent:" <> agent.name, :copy, :failed, fields)
          {:refused, {:copy, reason}}
      end
    end
  end

  defp told({:ok, _} = ok, _s, _act), do: ok

  defp told(not_marked, s, act) do
    freed = fn -> Acts.settle(s.acts, act, :failed, reason: not_marked, free: true) end
    if act, do: named(:acts_answered, freed)
    {:not_launched, not_marked}
  end

  # The resume's row in `Acts`, before the row counts it: its state is the delegate's row and
  # its resumes, so a state is resumed once, by the ledger as by the count. A claim refused
  # or unanswered resumes nothing now; the row stays for the next cue.
  defp claim_resume(%{acts: nil}, _row), do: {:ok, nil}

  defp claim_resume(s, row) do
    state = %{delegate: row.id, resumes: row.resumes}

    claim = fn -> Acts.claim(s.acts, actor(s), row.name, state, :resume) end

    case named(:acts_claim, claim) do
      {:ok, id} -> {:ok, id}
      other -> {:not_claimed, other}
    end
  end

  defp with_act({ref, %{id: id} = call}, id, act), do: {ref, Map.put(call, :act, act)}
  defp with_act(entry, _id, _act), do: entry

  defp actor(s), do: "delegates:" <> s.host

  defp known(:error, project), do: {:refused, {:unknown_project, project}}
  defp known(ok, _project), do: ok

  # The report's text is kept until Mailbox takes it, with how it was taken (`taken_by`, F-202):
  # `result`, `transcript` or `turn_end`; nil for a failure's notice. `drops`: the keys of the
  # chain's progress the report replaces (F-644). A report handed again later, still `held`,
  # names none: a notice of it still queued then goes in with it, ahead of it, as before.
  defp finish(s, row, status, answer, taken_by \\ nil, drops \\ []) do
    held = [status: status, report: "held", text: elem(answer, 1), taken_by: taken_by]
    # F-1104: whether it waits is decided once, here, so a report handed again waits the same.
    until = with {:reply, _text, of} <- answer, do: word_until(row, of), else: (_notice -> nil)
    write(s, row, [report_until: until] ++ held)
    hand(s, row_now(s, row.id), answer, drops)
  end

  # F-1104 (`ReportWaits.tla`'s OneTurn): the latest time the app gave with its word, when it was
  # said in the turn that ran from `began` until `over`. A turn whose start is not known wakes.
  defp word_until(%{word_turn: said, word_until: until}, %{began: began, over: over})
       when is_integer(said) and is_integer(began) and began <= said,
       do: if(over == nil or said < over, do: until)

  defp word_until(_row, _of), do: nil

  # The turn of `name` that runs now, by what the word names it: a headless one by when it began,
  # as its result will say; an interactive one by `now`, which its transcript's times enclose.
  defp running_turn(s, name, now) do
    row = Table.latest_of(s.db, s.host, name)
    agent = row && agent(s, row)

    cond do
      row == nil -> {:refused, {:no_delegate, name}}
      agent == nil or not Agents.running?(agent) -> {:refused, :no_turn}
      not Agents.since?(agent, row.created_at) -> {:refused, :no_turn}
      Agents.headless?(agent) -> with {:ok, fold} <- streamed(s, agent), do: fold_turn(row, fold)
      true -> file_turn(row, interactive_state(s, agent), now)
    end
  end

  defp fold_turn(_row, %{gone: gone, idle: idle}) when gone or idle, do: {:refused, :no_turn}
  defp fold_turn(row, %{began: began}) when is_integer(began), do: {:ok, row, began}
  defp fold_turn(_row, _fold), do: {:unknown, :turn_not_read}

  defp file_turn(row, {:ok, state}, now) when state in [:running, :waiting], do: {:ok, row, now}
  defp file_turn(_row, {:ok, state}, _now) when state != :unread, do: {:refused, :no_turn}
  defp file_turn(_row, _unread, _now), do: {:unknown, :turn_not_read}

  # KillSeen as a fact (F-202, from F-199's new-6): the kill is one row in `Acts`, act `killed`,
  # actor `delegates:<host>`, keyed by the delegate's row and its resumes, recorded before the
  # row decides between a resume and a failure. So a kill whose resume is refused before its
  # claim is still counted, and a second kill is a row of its own. `:ok` once it is recorded,
  # now or before; anything else decides nothing now, and the next cue reads the kill again.
  defp kill_seen(%{acts: nil}, _row), do: :ok

  defp kill_seen(s, row) do
    key = "killed:#{s.host}:#{row.id}:#{row.resumes}"
    detail = [detail: %{delegate: row.id, resumes: row.resumes}]

    record = fn ->
      Acts.record(s.acts, actor(s), row.name, :killed, :verified, detail, state: key)
    end

    case named(:acts_record, record) do
      {:ok, _} -> :ok
      {:refused, {:already_claimed, _}} -> :ok
      other -> other
    end
  end

  # Its turn is not read again here, so a headless report is carried by no other message's reply.
  defp answer(%{taken_by: by} = row) when by in @notices, do: {:notice, row.text}

  defp answer(%{status: "finished", taken_by: "result"} = row),
    do: {:reply, row.text, %{turn: []}}

  defp answer(%{status: "finished"} = row), do: {:reply, row.text, %{}}
  defp answer(row), do: {:notice, row.text}

  # To the agent row's parent: a resume or a report comes only after a start reached Sessions.
  # F-842: the report within the step's reserve (`telling/3`); it is `taken` only once stored.
  defp hand(s, row, answer, drops \\ []) do
    case agent(s, row) do
      %{parent: parent} = agent when is_binary(parent) ->
        head = if(match?({:reply, _, _}, answer), do: head_now(s, agent))
        opts = [head: head, drops: drops, until: row.report_until]

        report =
          &Mailbox.report(
            s.mailbox,
            row.name,
            parent,
            row.brief_uuid,
            answer,
            [timeout: &1] ++ opts
          )

        {stored, s} = telling(s, :mailbox_report, report)
        if match?({:ok, _}, stored), do: write(s, row, report: "taken")
        s

      _ ->
        s
    end
  end

  # F-642: the head its worktree has now, which its report and replies name; nil with no `head:`,
  # or a read that failed, so a reply is never held back for want of one.
  defp head_now(%{head: nil}, _agent), do: nil

  defp head_now(s, %{cwd: cwd}) when is_binary(cwd) do
    case bounded(s, :head, &s.head.(cwd, &1)) do
      {:ok, head} when is_binary(head) -> head
      _unread -> nil
    end
  end

  defp head_now(_s, _agent), do: nil

  defp reply({reply, s}), do: {:reply, reply, s}

  # The latest row of `name`, when its agent row of this start is `parent`'s, with Stream's
  # row of its process as Stream last folded it. A start not yet in `Sessions` is not started.
  # F-355 (F-344's new-2): no `Stream.read` first. On a busy host a lone one took past its 5 s
  # and the stop answered unknown with no settle in its way; and nothing a fix decides needs
  # the log folded at this instant. The claim keys the state Stream holds, `fix/5` reads it
  # again where it acts, and each act's own part checks the process at its write: Stream's
  # `end_session`, `interrupt` and `answer` against its fold, Sessions' stop against Mailbox.
  defp child(s, parent, name) do
    row = Table.latest_of(s.db, s.host, name)
    agent = row && agent(s, row)
    own? = agent != nil and agent.parent == parent and Agents.since?(agent, row.created_at)

    mine? = own? or (row != nil and pending_parent(s, row) == parent)

    cond do
      row == nil ->
        {:refused, {:no_delegate, name}}

      row.status == "starting" and mine? ->
        {:starting, row}

      row.status == "refused" and mine? ->
        {:refused, {:not_started, row.status}}

      # A start that waits at a usage limit takes only a stop (F-503b).
      row.status == "waiting" and row.tell == parent ->
        {:waiting, row}

      # F-542: an agent row free with no session this row ran reads as a process gone. A stop
      # settles a running row, and answers a settled one already stopped.
      own? ->
        case followed(s, agent) do
          {:ok, fold} ->
            {:ok, row, agent, fold}

          {:unknown, why} = unknown when why in [:no_session, :not_followed] ->
            if Agents.free?(agent) and not Agents.moving?(agent),
              do: {:ok, row, agent, sessionless_fold()},
              else: unknown

          other ->
            other
        end

      true ->
        {:refused, {:no_delegate, name}}
    end
  end

  # F-978: `child/3` for a fix, with a delegate whose stored `Stream` row can't be read: its state
  # says so, and `fix_check/2` lets the operator's forced stop alone through. One settled whose
  # process is gone has nothing left to fix, so what can't be read of it matters to none.
  defp fixed_child(s, parent, name) do
    with {:unknown, {:row_unreadable, session}} <- child(s, parent, name) do
      row = Table.latest_of(s.db, s.host, name)
      agent = agent(s, row)
      gone? = Agents.free?(agent) and not Agents.moving?(agent)
      fold = %{offset: nil, gone: gone?, ending: false, requests: %{}, sessionless: gone?}

      if gone? and row.status in ~w(finished failed),
        do: {:ok, row, agent, fold},
        else: {:ok, row, agent, Map.put(fold, :row_unreadable, session)}
    end
  end

  defp pending_parent(s, row),
    do: Enum.find_value(Map.values(s.pending), &(&1.id == row.id && &1.parent))

  # The input of each request the delegate holds, of `Stream`'s fold or of its row in `Intake`.
  defp inputs(_s, _agent, _fold, []), do: []

  defp inputs(s, agent, fold, held) do
    if Agents.headless?(agent),
      do: Enum.map(held, &{&1, fold.requests[&1][:input]}),
      else: store_read(fn -> IntakeTable.inputs(s.intake.db, held) end)
  end

  # The state names the newest interrupt that acted and settled (F-294), as a main session's
  # does (F-270): Escape that reached a screen that went on running writes no hook event, and
  # the next interrupt would be refused as claimed until one came. Every fix and the own end
  # read it whole, so they claim one key (F-569).
  defp claimed(s, row, agent, fold) do
    held = Enum.sort(for {id, %{state: :held}} <- fold.requests, do: id)
    state = Map.take(row, [:id, :status, :resumes, :report])

    state =
      Map.merge(state, %{offset: fold.offset, gone: fold.gone, ending: fold.ending, held: held})
      |> Map.put(:ended, Agents.free?(agent))
      |> Map.put(:interactive, not Agents.headless?(agent))
      # F-461: a stop answers already stopped only with no move under way or able to begin.
      |> Map.put(:moving, Agents.moving?(agent) and agent.move)
      |> Map.put(:limited, Agents.limit(agent) != nil)
      |> Map.merge(Map.take(fold, [:row_unreadable]))
      |> Map.merge(Menu.deny_only(inputs(s, agent, fold, held)))

    # F-542: named only when it holds, so every other state reads as before.
    state = if orphan_fold?(row, fold), do: Map.put(state, :orphan, true), else: state
    # F-582: named only when it holds too.
    state = if lost_row?(row), do: Map.put(state, :logged_out, true), else: state

    with {:ok, state} <- interrupted(s, state, row.name), do: by_moves(s, state, row.name)
  end

  # F-580 (`DelegateClaim.tla`'s HeldByMove and MoveEnds): a move claims this key and holds it
  # while the state moves under it, so while its act is open the state is its claim, and every
  # path is refused as a claim of it would be. Once the move ended, however it ended, the state
  # names it, so the key the move kept is never the one the next path claims.
  defp by_moves(%{acts: nil}, state, _name), do: {:ok, state}

  defp by_moves(s, state, name) do
    case bounded(s, :acts, &Acts.rows(s.acts, [target: name, act: "move"], timeout: &1)) do
      {:ok, rows} ->
        case Enum.find(rows, &(&1.status in ~w(claimed acted))) do
          %{actor: by} -> {:refused, {:claimed, by}}
          nil -> {:ok, Map.put(state, :moved, ended_move(rows))}
        end

      {:unknown, {:timeout, :acts}} = ran_out ->
        ran_out

      {_, reason} ->
        {:unknown, {:acts, reason}}
    end
  end

  defp ended_move(rows) do
    rows
    |> Enum.filter(&(&1.status in ~w(settled interrupted)))
    |> Enum.map(& &1.id)
    |> Enum.max(fn -> nil end)
  end

  # Any caller's: the parent's and the operator's claims of one state are one claim (`Acts`
  # keys a claim by its target and state). It takes what is left of the call's bound (F-355).
  # With no `Acts` there is no claim to name, and the state is as it was before F-294.
  defp interrupted(%{acts: nil}, state, _name), do: {:ok, state}

  defp interrupted(s, state, name) do
    filter = [target: name, act: "interrupt"]

    case bounded(s, :acts, &Acts.newest_acted(s.acts, filter, timeout: &1)) do
      {:ok, last} -> {:ok, Map.put(state, :interrupted, last)}
      {:unknown, {:timeout, :acts}} = ran_out -> ran_out
      {_, reason} -> {:unknown, {:acts, reason}}
    end
  end

  # An interactive delegate has no Stream: Escape through the Inlet, checked on its screen.
  defp act(s, row, agent, _fold, :interrupt, _from) do
    cond do
      Agents.headless?(agent) ->
        {:reply, Stream.interrupt(s.stream, row_session(s, row), timeout: @step), s}

      s.inlet == nil ->
        {:reply, {:refused, :no_inlet}, s}

      true ->
        {:reply, Inlet.interrupt(s.inlet, row.name, release: agent.release, timeout: @call), s}
    end
  end

  # F-503c: a way out of the delegate's unreadable screen, the prompt its id names. Sessions
  # checks the prompt is still the open one, and the Inlet reads before any key.
  # The way's keys and reads take seconds, so they run in a task that answers the caller.
  defp act(s, row, _agent, _fold, {:answer, "unreadable:" <> key, label}, from) do
    case Integer.parse(key |> String.split(":") |> List.last()) do
      {at, ""} ->
        way = if label == "redraw", do: :redraw, else: :interrupt

        Task.start(fn ->
          answer = Sessions.answer_unreadable(s.sessions, row.name, at, way, timeout: @call)
          GenServer.reply(from, answer)
        end)

        {:noreply, s}

      _ ->
        {:reply, {:refused, {:bad, :request}}, s}
    end
  end

  # An interactive delegate's request is Intake's held PermissionRequest, as a main session's.
  defp act(s, row, agent, fold, {:answer, request, label}, _from) do
    cond do
      Agents.headless?(agent) ->
        answer = Stream.answer(s.stream, row_session(s, row), request, label, timeout: @step)
        {:reply, answer, s}

      not Map.has_key?(fold.requests, request) ->
        {:reply, {:refused, {:not_held, request}}, s}

      true ->
        decision = if label == "allow", do: :allow, else: {:deny, "Denied by its parent."}
        id = String.to_integer(request)
        {:reply, Intake.answer(s.intake.pid, id, decision, timeout: @step), s}
    end
  end

  # The resume path a cue takes once the process is gone and the agent row is free (fix_check/2,
  # on the state read in this step). A wedged delegate, alive but stuck, is not stopped first:
  # F-100's build note, new-1.
  defp act(s, %{status: "failed"} = row, agent, fold, :resume, from),
    do: resume_lost(s, row, agent, fold, from)

  defp act(s, row, agent, fold, :resume, _from),
    do: resumed(exited(s, row, agent, fold), row.id)

  # The operator's forced stop (F-170, F-516): no report check and no wait for the rows to it;
  # its caller settles each one left sending (`Mailbox.ended_while_sending/3`). A held report
  # stays held and is delivered as before; a row with none is written `unreported`.
  defp act(s, row, agent, fold, {:end, how}, from),
    do: act(s, row, agent, fold, :end, from, how)

  defp act(s, row, agent, fold, :end, from), do: act(s, row, agent, fold, :end, from, :end)

  # The report delivered and nothing open to it, by Mailbox; Sessions waits for the exit, and
  # this process does not wait with it. An ended delegate has nothing left to stop.

  # F-542: a running row whose agent row another start took has no process to stop. The stop
  # settles the row as the settle would, and answers that its process was already gone.
  defp act(s, row, agent, fold, :end, from, how) do
    cond do
      orphan_fold?(row, fold) -> {:reply, {:ok, :already_stopped}, orphaned(s, row, agent)}
      gone_row?(row, agent) -> end_gone(s, row, agent, fold, from, how)
      true -> stop(s, row, agent, fold, from, how)
    end
  end

  # F-1102 (`EndAtRest.tla`'s EndGone): a running row whose process is gone has nothing to stop, and
  # its end never waits for a cue. It settles the row by what the transcript holds: a last reply is
  # the report, one with work open goes in the framework's notice, and with none the row ends
  # unreported. A read that ran out of time says nothing of a reply, so a plain end then answers
  # unknown; with the parent's word, or the operator's, no report is owed and the row ends.
  defp end_gone(s, row, agent, fold, from, how) do
    with {:ok, mine} <- open_before_stop(s, row, agent, how == :force, :open),
         {read, s} = gone_last(s, row, agent, fold),
         {:ok, s, said} <- ended_gone(s, row, read, how) do
      # As `stop_checked/7`: the parent that ends it is not told of its end.
      s = if how == :force, do: s, else: put_in(s.parent_ends[row.id], :asked)

      Task.start(fn ->
        GenServer.reply(from, stopped({:ok, :stopped}, said, settle_mine(s, mine)))
      end)

      {:noreply, %{s | open_work: Map.delete(s.open_work, row.id)}}
    else
      refused -> {:reply, refused, s}
    end
  end

  defp ended_gone(s, row, {:ok, reply, open}, _how) when is_binary(reply) do
    s =
      if open == [],
        do: finish(s, row, "finished", {:reply, reply, %{}}, "transcript"),
        else:
          finish(s, row, "finished", {:notice, open_notice(row, reply, open, :gone)}, "open_work")

    {:ok, s, if(open == [], do: :report_taken, else: :last_reply)}
  end

  defp ended_gone(s, row, read, how) when elem(read, 0) == :ok or how != :end,
    do: {:ok, unreported_row(s, row, []), :unreported}

  # A refusal lasts, so no later read gives a reply either. A reader that is not up is no refusal.
  defp ended_gone(s, row, {:unread, {:refused, why}}, :end) when why != :no_transcripts do
    text = gone_text(row, "its transcript can't be read (#{Store.text(why)})")
    {:ok, finish(s, row, "failed", {:notice, text}), :reply_unread}
  end

  defp ended_gone(_s, _row, {:unread, why}, :end), do: {:unknown, {:turn_unread, why}}

  # The last reply of a process that is gone, `{:ok, reply | nil, open}`, or `{:unread, why}`. A turn
  # that ended at a usage limit has the limit's line for a reply, which is no report.
  defp gone_last(s, row, agent, fold) do
    if Agents.headless?(agent) do
      with {:ok, nil, _open} <- headless_last(s, row, fold),
           {:ok, tr} <- last_line(s, agent, fold) do
        {{:ok, if(tr.ends_with_reply, do: tr.last_reply.text), []}, s}
      else
        {:ok, _reply, _open} = last -> {last, s}
        unread -> {{:unread, unread}, s}
      end
    else
      with {{:ok, reply, _open}, s} = last when is_binary(reply) <-
             interactive_last(s, row, agent) do
        case interactive_limit(s, agent) do
          :none -> last
          :limited -> {{:ok, nil, []}, s}
          :unread -> {{:unread, :limit}, s}
        end
      end
    end
  end

  # `how` is `:end`, `:force` (the operator's) or `:unreported` (the parent's word, F-688).
  defp stop(s, row, agent, fold, from, how) do
    force = how == :force

    # F-437: a delegate whose own end is under way is not stopped a second time.
    with false <- match?(%{stopped: true}, s.quiet[row.id]) and {:ok, :ending},
         true <- not Agents.ended?(agent) or {:refused, {:status, "ended"}},
         :ok <- settled(row, agent, force),
         :ok <- unmoved(s, row, agent, fold),
         {:ok, mine} <- mine(s, row, agent, force) do
      {s, row, took} = take_report(s, row, agent, force, mine)
      stop_checked(s, row, agent, fold, from, how, {took, mine})
    else
      {:unknown, {:log_place_gone, _}} = unknown ->
        if force and lost?(fold),
          do: stop_lost(s, row, agent, fold, from, :log_lines_lost),
          else: {:reply, unknown, s}

      # Only a forced stop comes here with such a row (`fix_check/2`).
      {:unknown, {:row_unreadable, _}} when force ->
        stop_lost(s, row, agent, fold, from, :row_unreadable)

      other ->
        {:reply, other, s}
    end
  end

  # F-974 (`StreamCut.tla`'s StopForced and StopEnds): the operator's forced stop of a live
  # delegate whose log was cut. The row said so before, and `unmoved/4` looked again just now; a
  # place that is back answers there, and the stop is as any forced one. No read can say that its
  # turn ended, and nothing else ends it, so SIGTERM goes whatever it does. Its row and the
  # answer say that lines of the log were lost: a report may have been in them. F-978: the same
  # for one whose stored row can't be read; `why` is what both say.
  defp stop_lost(s, row, agent, fold, from, why) do
    {s, _said} =
      if row.report == "none",
        do: forced(s, row, agent, fold, reason: Atom.to_string(why)),
        else: {s, nil}

    handed(s, row, from, [for: :now] ++ stop_opts(s, agent), why)
    {:noreply, s}
  end

  defp stop_checked(s, row, agent, fold, from, how, {took, idle_with}) do
    force = how == :force

    with {:ok, %{status: "delivered"} = report} <-
           reported(s, row, agent, fold, how, {took, idle_with}),
         {:ok, mine} <- open_before_stop(s, row, agent, force, report[:rows] || :open) do
      {s, said} =
        cond do
          row.report != "none" -> {s, took}
          force -> forced(s, row, agent, fold, [])
          true -> {unreported_row(s, row, []), :unreported}
        end

      # F-938 (`Owed.tla`'s EndIsQuiet): the parent that ends it is not told of its end.
      s = if force, do: s, else: put_in(s.parent_ends[row.id], :asked)
      handed(s, row, from, [force: force] ++ stop_opts(s, agent), said, mine)
      {:noreply, s}
    else
      {:ok, %{status: status}} -> {:reply, {:refused, {:report, status}}, s}
      other -> {:reply, other, s}
    end
  end

  defp unreported_row(s, row, more) do
    write(s, row, [status: "finished", report: "unreported"] ++ more)
    s
  end

  # F-975: the operator's forced stop of a row with no report yet. A last reply that waited for
  # open work goes to the parent in a notice, as at the bound. The row keeps the notice as `held`
  # before the stop, and the settle hands it over once the process is gone (F-1098): so the stop
  # never waits for `Mailbox`, and a restart in between loses nothing. A reply that can't be read
  # never holds the stop.
  defp forced(s, row, agent, fold, more) do
    case last_held(s, row, agent, fold) do
      {:none, s} ->
        {unreported_row(s, row, more), :unreported}

      {held, s} ->
        {text, said} = forced_notice(row, held)
        fields = [status: "finished", report: "held", text: text, taken_by: "forced"]
        write(s, row, fields ++ more)
        {%{s | open_work: Map.delete(s.open_work, row.id)}, said}
    end
  end

  defp forced_notice(row, {:held, reply, open}),
    do: {open_notice(row, reply, open, :forced), :last_reply}

  defp forced_notice(row, :unread) do
    {"Delegate #{row.name} has no report: the operator ended it, and its last reply was not read.",
     :reply_unread}
  end

  # The last reply of the brief's chain, with what was open at its last ask. It is read as for a
  # process that is gone, since no turn comes after the stop.
  defp last_held(s, %{status: "running"} = row, agent, fold) do
    names = Map.get(s.open_work[row.id] || %{}, :names, [])

    {read, s} =
      if Agents.headless?(agent),
        do: {headless_last(s, row, fold), s},
        else: interactive_last(s, row, agent)

    case read do
      {:ok, nil, _open} -> {:none, s}
      {:ok, reply, open} -> {{:held, reply, Enum.uniq(open ++ names)}, s}
      _unread -> {:unread, s}
    end
  end

  defp last_held(s, _row, _agent, _fold), do: {:none, s}

  # F-978: the stored row can't be read, so nothing says what its last reply was.
  defp headless_last(_s, _row, %{row_unreadable: _}), do: :unread

  defp headless_last(s, row, fold) do
    case Turn.next(row, fold) do
      {:finished, r} ->
        with {:ok, rows} <- gone_rows(s, row, Turn.uuid(row)) do
          {state, _untaken} = Turn.ends(row, fold, r, rows)
          {reply, open} = headless_state(state)
          {:ok, reply, open}
        end

      {:open, chain} ->
        {reply, open} = headless_state({:open, chain})
        {:ok, reply, open}

      _no_result ->
        {:ok, nil, []}
    end
  end

  defp interactive_last(s, row, agent) do
    uuid = Turn.uuid(row)
    {turn, read} = s |> pin(agent) |> turn_of(row, agent, uuid)

    with {:ok, turn} <- turn,
         {:ok, turn, read} <- gone_chain(read, row, agent, uuid, turn) do
      last =
        with {:ok, turn} <- turn,
             do: {:ok, Turn.chain_reply(turn), turn.open},
             else: (_ -> {:ok, nil, []})

      {last, %{read | shared: s.shared}}
    else
      {:unread, _why} = unread -> {unread, %{read | shared: s.shared}}
      _unread -> {{:unread, :ends}, %{read | shared: s.shared}}
    end
  end

  # The stop, in a task that answers `from`. F-1098 (`StopOwed.tla`'s Ask): the row keeps the
  # stop's deadline first, and `Sessions` refuses to take the stop past it. So the settle can
  # tell a stop that may still come from one that won't, after a restart too. It is no earlier
  # than the stop's own call ends, so it cuts no stop short, and no two stops of a row share one.
  # A stop beside an earlier one still under way (a restart cut that one, or it answered unknown)
  # names no stop in its refusal, which says nothing of the other: the deadline ends both.
  #
  # F-1102 (`EndAtRest.tla`'s Stops, Refuses): the parent's own queued rows (`mine`) are settled once
  # the stop ended the delegate, and the answer names them. A stop refused leaves them queued.
  defp handed(s, row, from, opts, said, mine \\ []) do
    me = self()
    wait = 2 * @call + if(s.press, do: Sessions.press_wait(s.press), else: 0)
    by = max(s.clock.() + wait + @claim_slack, row.deadline + 1)
    refusable = if under_way?(s, row), do: nil, else: by
    write(s, row, deadline: by)
    opts = [caller_deadline: by - @claim_slack] ++ opts
    # Not the operator's forced end, which is not the parent's.
    word = if opts[:force] == false, do: s.stored_words[row.id]

    Task.start(fn ->
      reply = Sessions.stop(s.sessions, row.name, opts)

      unless match?({:ok, _}, reply),
        do: GenServer.cast(me, {:parent_end, row.id, refusable, reply})

      if match?({:ok, _}, reply) and word, do: word_had(s, row, word)
      settled = if match?({:ok, _}, reply), do: settle_mine(s, mine), else: []
      GenServer.reply(from, stopped(reply, said, settled))
      # The process is gone once Sessions answers: the row is read again for its end.
      GenServer.cast(me, :cue)
    end)
  end

  # F-461: a finished or failed delegate whose agent row is `stopping` or `orphan` is between
  # its process's end and Sessions' settle of it. Whether it stopped cannot be told from the
  # rows, and Sessions would refuse it `{:not_running, status}`: unknown, with nothing asked of
  # Sessions, so its caller asks again after the next cue. An `unknown` agent row goes on to
  # Sessions, which ends a delegate's unconfirmed start by SIGTERM. A forced stop, the
  # operator's, goes on too. A free one never comes here (`fix_check/2`).
  defp settled(%{status: status}, %{status: agent_status}, false)
       when status in ~w(finished failed) and agent_status in ~w(stopping orphan),
       do: {:unknown, {:not_settled, agent_status}}

  defp settled(_row, _agent, _force), do: :ok

  # F-355 (its new-2): the claimed state is `Stream`'s row as `Stream` last folded it, up to
  # one interval old, and `end_session` cuts a turn that runs. So just before a headless stop
  # acts, its session's log alone is read again (`Stream.read_session/3`), within what is left
  # of the fix's bound: a line written since, such as a turn the delegate began by itself,
  # moves the state, and the stop is refused `{:moved, now}` with nothing ended. A read that
  # runs out is `{:unknown, {:timeout, :stream_session}}`, nothing ended. An interactive
  # delegate's stop is checked by Sessions against its session file, read when it ends it.
  defp unmoved(s, row, agent, fold) do
    with true <- Agents.headless?(agent) or :interactive,
         {:ok, now} <-
           bounded(
             s,
             :stream_session,
             &Stream.read_session(s.stream, agent.session_id, timeout: &1)
           ),
         {:ok, before} <- claimed(s, row, agent, fold),
         {:ok, ^before} <- claimed(s, row, agent, now) do
      :ok
    else
      :interactive -> :ok
      {:ok, moved} -> {:refused, {:moved, moved}}
      other -> other
    end
  end

  # A stop's act read within the fix's bound; the process keeps no bound past its call.
  defp unbound({:reply, reply, s}), do: {:reply, reply, %{s | ends: nil}}
  defp unbound({:noreply, s}), do: {:noreply, %{s | ends: nil}}

  # A row still starting: nothing of its process is read yet, and only its row moves it.
  defp starting(row) do
    state = Map.take(row, [:id, :status, :resumes, :report])
    Map.merge(state, %{offset: nil, gone: false, ending: false, held: [], ended: false})
  end

  # A start waiting at a usage limit: its row alone, and the reset it waits for.
  defp waiting(row), do: Map.merge(starting(row), Map.take(row, [:until, :reason]))

  defp stop_waiting(s, row, parent) do
    write(s, row, status: "refused", reason: "stopped", waited: parent, tell: nil)
    {:reply, {:ok, :stopped}, s}
  end

  defp moved(now, s), do: {:reply, {:refused, {:moved, now}}, s}

  # F-513 (`StopClaim.tla`): an interactive delegate's stop compares its state without the
  # offset. The offset is Intake's newest hook row, and a hook or a relayed notice moves it
  # while the delegate idles; `Sessions` reads the session file idle in the step that ends it,
  # so the offset guards nothing there. A headless stop keeps it: equal offsets are what say
  # `Stream`'s fold, which `end_session` checks, still shows the turn as it is.
  defp compared(%{interactive: true} = state, fix) when fix in @ends,
    do: Map.delete(state, :offset)

  defp compared(state, _fix), do: state

  defp fix_claimed(s, read, {row, agent, fold}, fix, state, from) do
    checked = fix_check(fix, state)

    cond do
      checked != :ok -> {:reply, checked, s}
      # A stop reads its session's log once more within the same bound (F-355).
      fix in @ends -> unbound(act(read, row, agent, fold, fix, from))
      true -> act(s, row, agent, fold, fix, from)
    end
  end

  # F-461: a stop whose delegate stopped since its caller read the state, as when its process
  # exited after the claim, answers that it is already stopped.
  defp moved_since(now, fix, s) do
    if fix in @ends and fix_check(fix, now) == {:ok, :already_stopped},
      do: {:reply, {:ok, :already_stopped}, s},
      else: moved(now, s)
  end

  # A start stuck before its confirm (a headless process whose init never came, F-152): its
  # held program ends by SIGTERM to its record, through `Sessions.stop/3`, and the start's own
  # answer, or the settle of its agent row, makes the row refused. This process does not wait.
  defp stop_starting(s, row, from) do
    # A free agent row is an earlier run's: this start's own is not written yet.
    agent = Agents.get(s.agents, row.name)
    opts = stop_opts(s, if(not Agents.free?(agent), do: agent))
    Task.start(fn -> GenServer.reply(from, Sessions.stop(s.sessions, row.name, opts)) end)

    {:noreply, s}
  end

  # F-828b: a stop's bound is its steps and the exit press's, the tree's `press:`.
  # F-952: it names the process whose state was claimed (`run:`), never the agent alone.
  defp stop_opts(s, agent), do: [timeout: @call, press: s.press, run: agent && agent.started_at]

  defp row_session(s, row), do: agent(s, row).session_id

  # The stop's report check: what lets a stop go on, `{:ok, %{status: "delivered"}}`, or the
  # report that refuses it. A forced stop skips it (F-516). Its row with no report is written
  # `unreported` before Sessions ends it, so it reads the turn ended first: a turn that runs
  # keeps its row as it is, and Sessions would refuse it anyway. An interactive one that stands
  # at a dialog is one Sessions ends (F-1092).
  defp reported(s, row, agent, fold, :force, _took) do
    case row.report == "none" and turn_state(s, agent, fold) do
      {:ok, :waiting} -> if Agents.headless?(agent), do: running_turn(), else: delivered()
      {:ok, turn} when turn != :ended -> running_turn()
      :unread -> {:unknown, :turn_unread}
      _ended_or_reported -> delivered()
    end
  end

  # F-641: a report this stop took is stored in `Mailbox` and is delivered as any other; the
  # agent row ends only once it is, as after a forced stop.
  defp reported(_s, _row, _agent, _fold, _how, {:report_taken, _mine}), do: delivered()

  defp reported(s, row, agent, _fold, how, {nil, mine}),
    do: report(s, row) |> unreported(s, row, agent, {how == :unreported, mine})

  defp running_turn, do: {:refused, {:not_idle, "busy"}}
  defp delivered, do: {:ok, %{status: "delivered"}}

  # F-641 (`Delegate.tla`'s StopTakes): a parent's stop of an interactive delegate idle with its
  # report not read yet. Its turn ended and nothing is due to it (`idle_state/4`), but the walk
  # has not reached its row: on a slow walk a finished builder's stop was refused `{:report,
  # "none"}` for hours. So the stop reads the report now, by the walk's own read of the row
  # (`settle_interactive/3`), which takes it only from a turn of its chain that ended with no
  # work open. Answers the state, the row as read after, and `:report_taken` when it was taken
  # (stored in `Mailbox`); a report it could not store stays held and refuses the stop. With
  # none to take, the stop goes on as before (F-454's unreported rules). A forced stop skips it.
  defp take_report(s, %{status: "running", report: "none"} = row, agent, false, mine) do
    if Agents.headless?(agent) or
         not match?({:idle, _offset, nil}, idle_state(s, row, agent, :now, mine)) do
      {s, row, nil}
    else
      s = %{(s |> pin(agent) |> settle_interactive(row, agent)) | shared: s.shared}
      now = row_now(s, row.id)
      {s, now, if(now.report == "taken", do: :report_taken)}
    end
  end

  defp take_report(s, row, _agent, _force, _mine), do: {s, row, nil}

  # The stop says what it wrote of the report: one it took (F-641), or none (`unreported`); or
  # that a report may be in lines of its log that were lost (F-974). With messages of the parent
  # that the stop settled (F-1102), what it says is a map that names them.
  defp stopped({:ok, how}, said, [_ | _] = settled) do
    at = with {:stopped, at} <- how, do: at, else: (_ -> %{})
    at = if said, do: Map.put(at, :report, said), else: at
    {:ok, {:stopped, Map.put(at, :settled, settled)}}
  end

  defp stopped(reply, said, []), do: stopped(reply, said)

  defp stopped({:ok, :stopped}, said) when said != nil, do: {:ok, {:stopped, said}}

  # A forced end at a dialog has its own word (F-1092); what was written of the report goes in it.
  defp stopped({:ok, {:stopped, at}}, said) when said != nil,
    do: {:ok, {:stopped, Map.put(at, :report, said)}}

  defp stopped(reply, _said), do: reply

  defp report(s, row) do
    # F-738: within the fix's bound; a busy Mailbox held this process 5 s per stop before.
    case bounded(s, :mailbox, &Mailbox.answer_to(s.mailbox, row.brief_uuid, timeout: &1)) do
      {:refused, :no_answer} -> {:ok, %{status: row.report}}
      found -> found
    end
  end

  # F-454 (`Delegate.tla`'s StopUnreported): an interactive delegate whose brief's turn ended
  # with no reply text has no report, and its later work reaches its parent as replies to
  # messages, which are never one. Its parent's stop ends it, its row `finished` with report
  # `unreported`, only while it is idle with nothing due to it (`idle_state/3`) and no turn of
  # it holds a reply the framework could still read as its report: never a report not yet read.
  # A stop that ended it once and was cut reads `unreported` and goes on.
  #
  # F-688 (`StopClaim.tla`'s UnreportedChecks): a chain whose last turn left work open that no
  # line of the transcript ever ends still holds a reply the framework could read as its
  # report, so the rule above refuses it for good, though the delegate gave its answer by a
  # message or a reply. With `word` (the parent's `unreported: true`) the parent says no report
  # is owed: idle with nothing due to it is enough, its turns unread. A report taken, on its
  # way or undelivered is never dropped: its Mailbox status still refuses the stop.
  defp unreported({:ok, %{status: "unreported"}}, _s, _row, _agent, _word),
    do: {:ok, %{status: "delivered"}}

  # F-503b (`Stall.tla`'s Stop): a screen the reader cannot place takes no typed row and no
  # Escape, so its parent's stop is the way out. Its turn need not be closed, only hold no
  # reply; the rows queued to it end with it (`Mailbox`'s ended), and a row being typed into it
  # still refuses the stop.
  #
  # F-738: a refusal here names its cause, `{:report, "none", why}`, `why` a map with `why:`
  # and `next:`, what the parent can do. Before, every cause answered `{:report, "none"}`, and
  # a parent whose `unreported: true` end was refused could not tell what held it.
  defp unreported({:ok, %{status: "none"}}, s, %{status: "running"} = row, agent, word) do
    checked =
      cond do
        Agents.headless?(agent) -> {:refused, {:report, "none", why_not(:headless)}}
        Agents.moving?(agent) -> {:refused, {:report, "none", why_not(:moving)}}
        true -> idle_or_unreadable(s, row, agent, word)
      end

    with {:ok, rows} <- checked, do: {:ok, %{status: "delivered", rows: rows}}
  end

  defp unreported(report, _s, _row, _agent, _word), do: report

  # Idle with its turns closed, any open row refusing; or, idle or not, a screen the reader
  # cannot place with no reply in its turns, only a row `sending` refusing. A turn the
  # transcript cannot give is unknown with its reason, never a refusal that lasts (F-622).
  # The parent's word (F-688) needs idle only. Otherwise refused with what held it (F-738).
  defp idle_or_unreadable(s, row, agent, {word, mine}) do
    idle = idle_state(s, row, agent, :now, mine)

    case match?({:idle, _offset, nil}, idle) and (word or no_replies(s, row, agent, true)) do
      false ->
        case unreadable?(s, row, agent) and no_replies(s, row, agent, false) do
          false -> held_by(s, row, idle, mine)
          found -> way_out(found, :sending)
        end

      found ->
        way_out(found, :open)
    end
  end

  defp way_out(true, rows), do: {:ok, rows}
  defp way_out({:unread, reason}, _rows), do: {:unknown, {:turn_unread, reason}}

  # What keeps an interactive delegate with no report from an end that writes it unreported:
  # its turn, the rows due to it (each named, read from `Mailbox`), a move, or, idle with
  # nothing due, a turn of its chain that holds a reply the framework may still take as its
  # report. A state not read is unknown, never a refusal.
  defp held_by(s, row, {:stall, _offset, %{turn: :ended, open: n}}, mine) when n > 0 do
    case bounded(s, :mailbox, &Mailbox.pending(s.mailbox, row.name, timeout: &1)) do
      {:ok, rows} ->
        rows = Enum.filter(rows, &(due?(&1) and &1.id not in mine))
        {:refused, {:report, "none", why_not({:open, rows})}}

      _unread ->
        {:refused, {:report, "none", why_not({:open, n})}}
    end
  end

  defp held_by(s, row, idle, _mine), do: held_by(s, row, idle)

  defp held_by(_s, _row, {:stall, _offset, %{turn: :unread}}), do: {:unknown, :state_unread}

  defp held_by(_s, _row, {:stall, _offset, %{turn: turn, held: held}}),
    do: {:refused, {:report, "none", why_not({:turn, turn, held})}}

  # Its turn has not ended, or a row waits to go in, and a run of its is open.
  defp held_by(_s, _row, {:wait, _offset, open}),
    do: {:refused, {:report, "none", why_not({:work, for(id <- open, do: Turn.work_name(id))})}}

  defp held_by(s, row, {:idle, _offset, nil}) do
    names = Map.get(s.open_work[row.id] || %{}, :names, [])
    why = if names == [], do: :reply, else: {:work, names}
    {:refused, {:report, "none", why_not(why)}}
  end

  defp held_by(_s, _row, :busy), do: {:refused, {:report, "none", why_not(:moving)}}
  defp held_by(_s, _row, :unread), do: {:unknown, :state_unread}

  # A row `Mailbox.open_to/3` counts: a quiet row still queued waits for a waking one, holds no
  # stop, and ends with its addressee (F-488).
  defp due?(%{status: "queued", wake: false}), do: false
  defp due?(_row), do: true

  # The cause of a refused unreported end, and the parent's next step (F-738).
  defp why_not(:headless),
    do: %{
      why: "headless",
      next: "a headless delegate's report is its turn's result: wait for the turn to end"
    }

  defp why_not({:open, rows}),
    do: %{
      why: "open",
      rows: rows,
      next:
        "these rows to it go in and start a turn: wait for that turn to end, then end it again"
    }

  defp why_not({:turn, :background, _held}),
    do: %{
      why: "turn",
      turn: "background",
      next:
        "a background command of its turn still runs: message it to stop the command, " <>
          "then end it again"
    }

  defp why_not({:turn, turn, held}) when held > 0,
    do: %{
      why: "turn",
      turn: to_string(turn),
      held: held,
      next: "it waits on a permission request: answer it, then end it again"
    }

  defp why_not({:turn, turn, _held}),
    do: %{
      why: "turn",
      turn: to_string(turn),
      next: "its turn has not ended: wait for it to end, then end it again"
    }

  defp why_not({:work, names}),
    do: %{
      why: "work",
      work: names,
      next:
        "its report comes once this work has ended: wait for it, or end it with " <>
          "unreported: true if its answer reached you another way"
    }

  defp why_not(:reply),
    do: %{
      why: "reply",
      next:
        "the turn its brief began is not closed, or holds a reply the framework may still " <>
          "take as its report: wait for it, or end it with unreported: true if its answer " <>
          "reached you another way"
    }

  defp why_not(:moving),
    do: %{why: "moving", next: "a move of it is under way: end it once the move ends"}

  defp no_replies(s, row, agent, closed) do
    with true <- no_reply(s, row, agent, row.brief_uuid, closed) do
      row.resume_uuid == nil or no_reply(s, row, agent, row.resume_uuid, closed)
    end
  end

  defp unreadable?(%{inlet: nil}, _row, _agent), do: false

  defp unreadable?(s, row, agent) do
    look = &Inlet.look(s.inlet, row.name, agent.release, timeout: &1)
    match?({:unknown, {:unrecognized, _}}, bounded(s, :screen, look))
  end

  # The turn is over in the transcript itself, not by the session file alone (which may still
  # read idle from before the prompt): a later turn closed it, with no reply. An unreadable
  # screen's turn needs only no reply. A turn whose line the
  # transcript lacks, or a transcript not read, is `{:unread, reason}`.
  defp no_reply(s, row, agent, uuid, closed) do
    case turn_of(s, row, agent, uuid) do
      {{:ok, {:ok, %{reply: nil, closed: true}}}, _s} -> true
      {{:ok, {:ok, %{reply: nil}}}, _s} -> not closed
      {{:ok, {:ok, %{}}}, _s} -> false
      {{:ok, :absent}, _s} -> {:unread, :no_line}
      {{:unread, reason}, _s} -> {:unread, reason}
    end
  end

  # F-1102 (`EndAtRest.tla`'s End): what refuses a stop is a row another sender has open to it, or
  # one that is being sent. The parent's own queued rows do not: `{:ok, ids}` names them, for the
  # stop to settle. A headless delegate's go in by its stream, and its process ends with its
  # report, so they refuse its stop until then. With `:sending` no queued row refuses it.
  defp open_before_stop(_s, _row, _agent, true, _which), do: {:ok, []}

  defp open_before_stop(s, row, agent, false, which) do
    with {:ok, rows} <- pending(s, row) do
      {mine, others} = Enum.split_with(rows, &mine?(&1, agent))

      case for(r <- others, holds_stop?(r, Agents.free?(agent), which), do: r.id) do
        [] -> {:ok, Enum.map(mine, & &1.id)}
        ids -> {:refused, {:open, ids}}
      end
    end
  end

  defp pending(s, row),
    do: bounded(s, :mailbox, &Mailbox.pending(s.mailbox, row.name, timeout: &1))

  # The parent's own rows that an end settles, before the stop's checks read the delegate idle.
  defp mine(_s, _row, _agent, true), do: {:ok, []}

  defp mine(s, row, agent, false) do
    with {:ok, rows} <- pending(s, row),
         do: {:ok, for(r <- rows, mine?(r, agent), do: r.id)}
  end

  defp mine?(%{status: "queued", from: from}, %{parent: parent} = agent),
    do: from == parent and (not Agents.headless?(agent) or Agents.free?(agent))

  defp mine?(_row, _agent), do: false

  # The framework's own word to go on, still queued to a process that is gone, ends with it.
  defp holds_stop?(%{status: "queued", kind: "resume"}, true, _which), do: false
  defp holds_stop?(%{status: "queued"} = r, _gone?, which), do: which == :open and due?(r)
  defp holds_stop?(_sending, _gone?, _which), do: true

  # Settles the parent's rows `ids` once the delegate is over, and answers those that never went in.
  defp settle_mine(s, ids) do
    for id <- ids,
        {:ok, how} when how in [:ended, "ended"] <-
          [Mailbox.settle_row(s.mailbox, id, timeout: @step)],
        do: id
  end

  # The transcript's last reply makes it a finish, not a resume.
  defp resumed(s, id) do
    case row_now(s, id) do
      %{status: "resuming"} -> {:reply, {:ok, :resuming}, s}
      %{status: status} -> {:reply, {:refused, {:status, status}}, s}
    end
  end

  # The settle's own reads of the store, under one name in its lines (F-927): they were part of
  # what a long settle's line called left over.
  defp store_read(read), do: named(:store_read, read)

  defp row_now(s, id), do: store_read(fn -> Table.get(s.db, id) end)

  defp agent(s, row), do: store_read(fn -> Agents.get(s.agents, row.name) end)

  # What a fix reads of a delegate: Stream's row of a headless one's process; for an
  # interactive one, what Intake holds of its session: the newest hook event's id (any event
  # moves it, as each read event moves a log's offset), the PermissionRequests it holds, and
  # whether its process runs.
  defp followed(s, agent) do
    if Agents.headless?(agent), do: streamed(s, agent), else: hooked(s, agent)
  end

  defp hooked(%{intake: nil}, _agent), do: {:unknown, :no_intake}

  defp hooked(s, %{session_id: sid} = agent) when is_binary(sid) do
    case store_read(fn -> IntakeTable.session(s.intake.db, s.host, agent.account, sid) end) do
      {:ok, %{last: last, held: held}} ->
        requests = Map.new(held, &{Integer.to_string(&1), %{state: :held}})
        gone = not Agents.running?(agent)
        {:ok, %{offset: last, gone: gone, ending: false, requests: requests}}

      :unread ->
        {:unknown, :intake_unread}
    end
  end

  defp hooked(_s, _agent), do: {:unknown, :no_session}

  defp streamed(s, %{session_id: sid}) when is_binary(sid) do
    case bounded(s, :stream_rows, &Stream.rows(s.stream, timeout: &1)) do
      {:ok, %{rows: rows, unreadable: bad}} ->
        found = Enum.find(rows, &(&1.session == sid))

        cond do
          found != nil -> {:ok, found}
          sid in bad -> {:unknown, {:row_unreadable, sid}}
          true -> {:unknown, :not_followed}
        end

      unread_or_failed ->
        unread_or_failed
    end
  end

  defp streamed(_s, _agent), do: {:unknown, :no_session}

  # F-564: `opts` names the start's `model:`, whose own model limits count.
  defp pick(s, among, opts) do
    with {:ok, name} <- most_room(s, among || s.accounts.names, [usable: s.usable] ++ opts),
         do: Accounts.ready(s.accounts, name)
  end

  # F-181: among the usable accounts (prepared, logged in), by the pick's rule. A start on
  # another host is given its account by the same rule, among those the host is lent.
  # F-1074: every pick here is a delegate's, so each leaves out what is kept for the mains.
  defp most_room(s, among, opts) do
    with {:ok, kept} <- store_read(s.kept),
         {:ok, %{readings: readings}} <- bounded(s, :usage, &Usage.readings(s.usage, timeout: &1)) do
      Usage.pick(readings, among, div(s.clock.(), 1000), [kept: kept] ++ opts)
    else
      :unread -> {:refused, {:usage, :unread}}
      other -> other
    end
  end

  # A call's wall-clock deadline: the longest `Sessions` may take to answer it, and a slack.
  defp deadline(s, p), do: s.clock.() + Sessions.start_wait(@call, %{project: p}) + @slack

  defp write(s, row, fields) do
    named(:store_write, fn -> Table.update(s.db, row.id, fields) end)
    announce(s, row.id)
  end

  defp announce(s, id), do: s.notify.(%{topic: "delegates:#{s.host}", ids: [id]})
end
