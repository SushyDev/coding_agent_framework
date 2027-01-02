defmodule CodingAgentFramework.Mover do
  @moduledoc """
  Moves a session, a main session or a delegate, from one Claude account to another
  (`docs/design.md`, "Moving it"; `model/tla/Move.tla`). It owns no table: a move's phase is a
  field of the agent row (`Sessions.begin_move/4`, `Sessions.move_phase/5`), so a restart goes
  on from the step the row names. The caller's supervision tree starts one per host, with no
  name, after `Sessions`, `Mailbox`, `Usage` and `Acts`:

      {:ok, mover} = Mover.start_link(host: "laptop", sessions: sessions, sessions_db: db,
        mailbox: mailbox, accounts: accounts, usage: usage, acts: acts, launch: &launch/1)
      Mover.move(mover, "operator", "app-main")
      #=> {:ok, %{act: 12, from: "work", to: nil}}

  **A move** is an act in `Acts` (act `move`, by the caller, on the session's current process),
  then these phases on the row:

  1. `draining`: `Mailbox` hands the session no row that would start a turn and `Delegates`
     starts no delegate under it (`Sessions.Agents.moving?/1`). The drain is clear once no
     `Mailbox` row to it is `sending` and no `run_delegate` call of it waits (`Mailbox.awaited/3`).
  2. `stopping`: `Sessions.stop/3` `for: :move`, the SIGTERM by the row's pid and start time
     once the session reads idle (or, at a usage limit, shows Claude Code's own wait or its
     menu: F-191) and no row to it is sending, then the wait for the exit and
     the dead socket. A stop refused by a reading of the turn (a turn, a dialog, a background
     command) is asked again on a reader's cue (`registry:`, `stream:`), which that end sends.
     Any other answer but done (unknown, `unread`, no blocker, a row sending, a call) is asked
     again after a step (5 s) by the Mover's own timer while `Sessions`' row still runs, until
     the move's deadline; the row names the answer, such as `store_busy` (F-827, `Move.tla`'s
     StopAskedAgain). Once the row is `stopping` the SIGTERM
     is `Sessions`' alone and the stop is never asked again, whatever the answer said. Each
     stop carries its `caller_deadline:`, so one read after it is given up writes nothing
     (LateStopRead). An interactive
     session's file says `shell`, not `idle`, while a background command runs after its turn
     ended (Claude Code 2.1.322), so the stop waits for its background commands too.

  **What the drain waits on** (F-690, `Move.tla`'s Escalates). At each step of `draining` and
  `stopping` the row's `move_waits` names its blockers (`Sessions.Agents.move/1`): each
  background command of the session's process by its pid, its command line cut short and its
  start (`groups:`), with its task and its owner (`commands:`, `Mover.Background`), the turn or a dialog the stop's idle read found, any other refusal of the
  stop (`stop`, F-788), a row `sending` and a `run_delegate` call waited on. Past the drain's
  bound (`drain:`), with a blocker still there, the move escalates once: a notice to the agent
  under the key `drain:<agent>:<bound>`, which `Mailbox` lets in during the move, names each
  blocker and asks it to end or detach it, and a `drain_blocked` symptom in the `Watch`
  (`watch:`) names them for the operator. The Mover ends no command that works: that is the
  agent's or the operator's to end. A blocker's end lets the move go on; the
  operator's `cancel/3` ends it refused. A move held by a background command is not given up
  at its deadline once it escalated: it waits on a person, and says so.

  **A turn past that deadline** (F-926, `Mover.LateTurn`, `Move.tla`'s TurnBound). A command's end
  begins a turn, which holds the escalated move too. It has a bound of its own (`late_turn:`), kept
  on the row with the turn's name, so a restart reads it and the next turn gets its own. At the
  bound the stop is asked once more, and its reading decides: a turn still there ends the move, and
  the act says how long it held. A move that went on has `late_turns` in its act's detail.

  **A command that only waits is ended** (F-888, `Mover.Cuts`, `cuts:`). Past the bound, when only
  background commands of a main session hold its move, each step asks whether all of them only
  wait. If so, the framework holds their waits, tells the agent and ends them, before it would
  escalate. Each blocker says in `cut` what became of that, and the row's `cuts` keeps the answers
  for each command tried: one try for a command in a move, since a try stops it for a moment, and a
  second one only when the look got no answer. A
  delegate's command is never ended, and its blocker says `not_main`: a held wait would end the
  delegate's turn, and with it its work. The step runs up to 70 s for it, in its own task, so other
  moves go on. Meanwhile each blocker says `cutting`, and `cancel/3` answers `{:step, :cutting}`.
  3. `copying`: once the row is free (its process gone, by pid and start time, and its socket
     dead), the transcript `<config>/projects/<cwd>/<session id>.jsonl`, the directory beside
     it of that name and `<config>/session-env/<session id>` are copied into the other
     account's config directory, each under a temporary name and renamed into place, and the
     transcript's size checked against the source's.
  4. `resuming`: `usable:` reads the other account again (the app may have flagged it during
     the drain and the stop: F-210). While it, or the resume's launch below, answers
     `{:unknown, _}`, the resume is asked again at each step (5 s) and cue, up to the resume's
     own deadline (`resume_wait:`, F-211, F-212), written on the row with the phase. A resume
     refused because the name's scope unit is still loaded, `{:scope_loaded, unit}`, waits the
     same way (F-573). While it waits, the move's act names the unit in its detail,
     `"waits_on": {"scope_loaded": unit}` (`Acts.note/5`), and any other answer of the resume
     clears it before the act settles (F-589). Then `Sessions.resume/6` on it with the same
     session id and name, the launch the app gives (`launch:`, without options, so the row's
     own are taken again), and so Remote Control and the waiter's hook of that account. An
     interactive session's
     first due row goes in as the resume's prompt (`Mailbox.launch/4`, then `launched/3`), since
     the resumed process has no waiter until a turn of it ends. A headless session's goes as
     the first line by its stream, which Claude Code headless needs before it writes its init
     (F-152); with nothing due, the move first stores a word of its own (F-193), a notice under
     `move:<agent>:<deadline>` that says it was moved and to go on. Once the row runs there the
     move is done: its fields are cleared and its act `verified`.

  **How each failure settles**, the session running on one account, never two and never none:

  - a drain or a stop not done by the move's deadline (`timeout:`, while the old process still
    runs) and not held by a background command it escalated, or a later turn of an escalated move
    past its own bound (`late_turn:`): the move is given up, the session runs on on its account,
    the act `failed`;
  - the operator's cancel during the drain (`cancel/3`): the act `failed`, reason
    `{:canceled, by}`, and the session runs on on its account;
  - the old process ending by itself during the move: the move goes on from the copy;
  - a stop whose process outlives its deadline: the row stays `stopping` (`Recoveries` ends it
    by its record), and the move goes on once the row is free;
  - a copy or a resume refused on the other account, `usable:` refusing it at the resume
    included, or an unknown of the resume past its deadline (the reason
    `{:unknown_past_deadline, why}`, `why` naming it: `{:usable, _}`, `{:app_launch, _}`,
    `Mailbox.launch/4`'s `{:launch, _}`, the own word's `{:word, _}`, `:no_first_line`,
    `Sessions.resume/6`'s `{:resume, _}` once the row reads free; a row still `sending` is
    never taken so, as `Mailbox` settles it once the row is free): the act `failed`, its
    `answer` the account that refused it, and the way back (F-581) resumes the session on its
    own account, where its transcript is, under a `resume_wait:` deadline of its own;
  - that resume refused too, or unknown past its own deadline: the session runs on no account.
    The fault ledger has an act `move` `failed` with reason `{:stranded, why}`, its detail
    naming whom it told: a delegate's parent gets a notice that names the agent, both accounts
    and both reasons; a main session's word is that row alone. The row is left `stopped` with
    its session id (F-692), on the target when the move failed at its resume (its copy was
    checked), else on its own account, whichever has the transcript. It is left down only
    while it is free, so no start of it is in flight: no process, no move phase (`Move.tla`'s
    StrandedIsDown). A plain resume takes it up (a delegate's parent's `resume`,
    `Mains.resume_main/2` for a main session), as for a process that died (StrandedResumes);
  - an agent at a usage limit (F-191): its copy or resume refused leaves its process gone, the
    act `failed`, never resumed on its own account, which is at its limit; the limit's healer
    asks a person, and its word at the reset resumes it. Its row is left `stopped` with its
    session id on its own account, as above;
  - a resume asked again takes the session id the row keeps: a refused resume writes the row
    with `session_id` empty and the id in `resume` alone (F-692);
  - a restart at any step: the step the row names is taken again. A resume is asked again only
    while the row is free, so `Sessions`, which starts no name whose process may live, never
    runs two.

  **A slow launch** (F-687, `Move.tla`'s Slow). Each resume a move asks of `Sessions` carries
  its caller deadline (`resume_timeout:`), so `Sessions` starts nothing for a call it takes
  later. When the resume answers unknown, that deadline has passed: a row `Sessions` wrote
  (`starting`, `unknown`) is waited for, and adopted once it runs on the account the move
  names; a row read free stays free, and the resume is asked again. So a launch that answers
  unknown and then comes up is never launched a second time (NoSecondLaunch).

  **Its own process** only answers calls and reads cues (F-573, `Move.tla`'s `Calls`). Every
  slow step, the pick and its `usable:` check, a phase's reads, the stop, the copy, the
  launch and the resume, runs in a task, one per row at a time; a cue for a row whose step
  runs waits for that step's end. So a call is answered within its bound whatever step runs.
  A step of a free row may launch, so at most `launches:` of those run at once; the others
  wait their turn in order (F-687: many moves at once on a busy host each launched past its
  bound). A resume's deadline is written in the step that copies, so a row waiting its first
  turn spends none of it.

  **A refresh** (F-788, `Move.tla`'s Refresh) moves a main session to a new Claude Code release
  or model on its own account: `refresh/5`. Its row's `move_program` names both programs
  (`Sessions.Agents.move/1`), written before the stop, and its phases are:

  1. `stopping`: no row `sending` and no call waited on, then `Sessions.stop/3` `for: :refresh`,
     one read that never waits (RefreshRead). Anything that holds it settles the act `failed`
     with `{:unbegun, names}`, each blocker in the drain's words, and the session runs on.
  2. `verifying`: the launch asks `launch:` with `program:` and resumes the same session id.
     Its launch time goes on the row first, so a restart that finds the row free here does not
     launch it again but goes back (RefreshLaunch, RefreshDies). `facts:` then reads the new
     process. The session's status file outlives the old process, so the first drawing read is
     only the base, its digest on the row as `drawn` (BaseRead), and one that differs from it is
     the new process's report (Report, F-899); once that names the wanted release and model
     the act is `verified` (Verified).
     A report of another release or model, `{:verify, {:wrong, facts}}`, or none by the verify
     bound (`verify_wait:`), `{:verify, {:not_reported, ms}}`, makes it wrong (Wrong): a person
     may be using it, so it is ended only by the stop's safe read, asked again at each cue, the
     row naming what holds it, and the way back follows (RefreshKill). A new process that ends
     by itself is a failed start too.
  3. `returning`: a failed start, or a launch that ignored `program:` (`{:launch,
     :program_ignored}`), resumes the old program, model and effort from the row once
     (RefreshBack); the act settles `failed` with `{:back, first}`, and answers the release
     and model that came up. The old program is the path the last start ran, kept on the row
     before the stop. When it is gone at the way back (`OldGone`: the file is not there, or
     reports another release), the launch runs the instance's own binary with the old model
     and effort, and the answer names why, `gone:`. A resume refused because that path
     vanished after the launch read it counts as gone too, and goes on the same way. Only
     when the way back is refused for anything else is the row left `stopped` with its
     session id, and the act says `{:down, first, second}`.

  `refused_models:` (F-915) are the models the instance refuses, `ClaudeCLI.allowed/3`'s words. A
  move of a session that runs one, and a refresh to one, are refused `{:model_refused, name}`
  before anything is begun. A refresh away from one has no old model to go back to: its way back
  runs the old release with the new model. The act's reason then ends with
  `{:model_refused, old}`, and its answer has it as `model_refused`.

  `replaced_models:` (F-1054) are the old ids and the ones to use, `ClaudeCLI.newest/2`'s. A refresh
  to an old id is refused `{:model_replaced, name, new}`. A move, a restart in place and a way back
  take the row's stored model, so they run the new one: a restart's act names both in `from` and
  `to`, and a way back's reason ends with `{:model_replaced, old, new}`.

  A restart (F-899, `Move.tla`'s Restart) is a refresh its caller asks for with `restart: true`:
  the release, model and account stay, and the new process reads the settings only a start reads.
  Its row's `move_program` says `restart`. The old drawing names the wanted program too, so only
  the new process's own report ends it. That report decides by its release: the row may name the
  model by a word (`opus`) and a report by its full id, and a way back would start the same
  program again, so another model is named in the act's answer and nothing goes back.

  A handover's switch (`Move.tla`'s Switch) is a refresh to another account, `account:`. Its
  target is read usable before anything begins (PickRefused). In `stopping`, once the old
  process is gone, the conversation is copied to the target (CopiedTo), never over turns the
  target holds alone (`NoOwnTurnLost`), and the launch reads the target usable again. In
  `returning`, what the new process wrote comes back to the old account first, only onto a
  transcript that is the start of the target's (CopiedBack, `CopiesOnlyGrow`); what cannot
  come back is named in the act's reason. The way back then resumes on the old account.

  The app may declare an account check (F-849, `account_check:`). It is asked of the target
  at a move's begin, right before each stop request of a move, and at a refresh's or a
  switch's begin, on its own account too. A no fails the act `{:check, to, why}` before the
  old process is stopped, and the session runs on. Nothing after the stop asks it: neither
  the resume on the target nor the way back. The act's detail names the accounts it passed,
  `checked: [to]`.

  `cue/2` takes the cues `reads/0` declares; each answers at once.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.{Accounts, Acts, ClaudeCLI, Mailbox, Sessions, Store}
  alias CodingAgentFramework.{Transcripts, Usage, Watch}
  alias CodingAgentFramework.Mover.{Background, Check, Cuts, LateTurn}
  alias CodingAgentFramework.Sessions.{Agents, Limit}

  @step 5_000
  # An account with no more than this left of its week (percent) is about to be left again: the
  # share at which `Limits` moves its agents is 90 % by default.
  @week_least 10
  # The phases a step of the move takes, each in a task of its own.
  @phases ~w(draining stopping copying resuming verifying returning)
  # The longest a drain and its stop may take before the move is given up.
  @timeout 1_800_000
  # The drain's bound: past it, a move still held escalates once (F-690).
  @drain 600_000
  # The bound of a turn that holds an escalated move past its deadline (F-926): a turn that a
  # command's end began is short, and the act says how long each took.
  @late_turn 300_000
  # Each read of the transcript that names that turn.
  @turn_read 5_000
  # Each stop's own deadline in `Sessions`.
  @stop 30_000
  # The account check's bound (F-849): it reads one account's files, so 10 s is ample.
  @check_bound 10_000
  # A resume's deadline in `Sessions`, which bounds the launch that carries its first row.
  @resume 30_000
  # F-687: the steps that may launch, run at once on the host; the others wait their turn.
  @launches 2
  # The longest a move's resume asks `usable:` while it answers unknown (F-211).
  @resume_wait 300_000
  # How long a refresh waits for its new process to report its release and model (F-788).
  @verify_wait 120_000
  # The bound the app's launch is given (F-581): a busy host held `MCP.issue/2` past 5 s.
  @launch_timeout 30_000
  # The word a headless session moved with nothing due goes on with (F-193).
  @moved "This session was moved between Claude accounts. Go on with your task from where it stopped."

  # What a restart keeps (F-899).
  @restarted [:release, :model, :account]

  @type outcome(ok) :: {:ok, ok} | {:refused, term} | {:unknown, term}

  @doc """
  Starts a `Mover`. Options: `host:`, `sessions:` (the host's `Sessions`), `sessions_db:` (its
  file, read through `Sessions.Agents`), `mailbox:`, `accounts:` (an `Accounts`), `usage:`,
  `acts:`, and `launch:`, a function of an agent row and `[timeout: ms]` that answers
  `{:ok, launch}` within that bound for its resume on another account (`Sessions.resume/6`'s:
  its role and its `cwd:` or `worktree:`, `claude:`, `env:`, `tool_timeout:`, `mcp:`; with no
  `model:` the row's is taken), a refusal (the move then goes back, as for a refused resume), or
  `{:unknown, reason}` (asked again, as `usable:`'s unknown is, up to the resume's deadline).
  Optionally `launch_timeout:` (ms, 30 s by default: the bound `launch:` is given),
  `resume_timeout:` (ms, 30 s by default: the bound and the caller deadline of each
  `Sessions.resume/6` a move asks), `launches:` (2 by default: how many steps that may launch
  run at once on the host, F-687), `timeout:`
  (ms, 30 min by default), `drain:` (ms, 10 min by default: the drain's bound, past which a
  move still held escalates once, F-690), `late_turn:` (ms, 5 min by default: the bound of each turn
  that holds an escalated move past its deadline, F-926), `transcripts:` (a `Transcripts`, which
  names that turn; without it each such turn has what is left of the first one's bound, unless a
  step found only commands between them), `groups:` (a function of a process record `%{pid,
  start}` answering `StuckBackgrounds.Groups.read/3`'s answer: the session's background
  commands; without it a background command is named only by the stop's idle read), `commands:`
  (a function of an agent's name answering `Backgrounds.running/3`'s answer: the task and the
  owner of each background command; without it a blocker has neither, F-888), `cuts:` (the
  functions `Mover.Cuts` takes; without it no command is ended, F-888), `watch:`
  (a `Watch` the escalation records `drain_blocked` in), `stop:` (ms, each stop's own deadline,
  30 s by default), `press:` (the exit press's `timeout:` each stop passes `Sessions.stop/3`,
  the tree's, F-828b; a stop with none is refused `{:bad, :press}`),
  `resume_wait:` (ms, 5 min by default: how long a move's resume asks again while `usable:` or
  its launch answers unknown, before it takes the unknown as a refusal), `usable:` (a
  function of an account answering `{:ok, account}` (the `Accounts.Account`) for one a launch
  may run on now, else why not: `CodingAgentFramework.Logins.usable/3`, prepared and logged in,
  then the app's own check; read at the pick and again at each resume; by default
  `Accounts.ready/2`) and `clock:` (wall-clock ms).

  `account_check:` is the app's check of a target account (F-849), a function of a request
  `%{account, config_dir, agent, act, program}` answering `:ok` or `{:refused, reason}`.
  `act` is `:move`, `:refresh` or `:switch`, and `program` is `%{release, model}` that will
  run on the target. It is asked through `Mover.Check.ask/3`, bounded by `check_bound:` (ms,
  10 s by default). None by default: nothing is asked.

  A refresh (F-788) also needs `facts:`, a function of an agent row that answers as
  `CodingAgentFramework.Handover.Facts.reported/1` (read until `verify_wait:`, ms, 2 min by
  default): `:not_running`, `{:not_read, why}`, or `{:current, %{release: r, model: m, drawn:
  digest}}` for the drawing its status file holds, whichever process drew it. It also needs
  `programs:`, a function of the refresh's program answering `:ok` or `{:refused, why}` for one
  the app's launch cannot start, read at the call, so such a refresh is refused `why` with nothing
  begun. Its `launch:` is given `program: %{release: r, model: m}`, and its `{:ok, launch}`
  names what it starts the same way, `program: %{release: r, model: m}`: a launch that lacks it or
  names another is refused `{:launch, :program_ignored}` before anything starts. The way back's
  launch is given `back: true` and the old program with its `effort:` and `claude:` (the
  path the last start ran, or nil), and `gone: why` once that path vanished at a resume. It names
  what it starts with the old model, and with the old release or `gone: why` and the
  release it runs instead.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Moves agent `name`, for `actor`, to account `to:` (by default the one `Usage.pick/4` finds
  among the others that are usable: by `usable:`, then the most room for the days until its
  reset, one with over 10 % of its week left first). Answers at once with the
  act it claimed, `{:ok, %{act, from, to}}` (`to` nil until the pick), the rest following on
  the act and the row (F-573). The pick runs after the answer: a refusal there settles the act
  `failed` with its reason, `{:account, to, reason}` for a named account `usable:` refuses
  (not logged in, say: F-189's new-3), or `Usage`'s or `Accounts`' refusal. A target that could
  not be checked fails it with reason `{:unknown, {:usable, why}}` (named) or `{:unknown,
  {:none_usable, reasons}}` (picked): nothing moved, and the move may be claimed again (F-932).
  A delegate's pick leaves out the accounts that the option `kept:` answers, and with no other the
  reason is `{:kept_for_mains, retry_at}` (F-1074). A `to:` that comes with an `act:`, a healer's
  earlier pick, is checked so too; one a person names is not.
  The target account
  must have trusted the agent's folder (its row's `cwd`, `Accounts.trusted/2`, F-831); if not,
  or if that cannot be read, the act fails `{:trust, to, why}` before the stop, and the old
  process is never touched. The app's account check, when one is declared, is asked
  of the target after that, and again right before each stop request: a no fails the act
  `{:check, to, why}` with the old process untouched (F-849). Refused with
  nothing begun: `:no_session`, `{:not_running, status}`, `{:moving, phase}` (`:begin` while
  the pick runs), `{:same_account, to}`, `{:unknown_account, to}`, `:late` for a call the
  Mover took after its caller's bound, or `Acts`' (`{:claimed, by}` for a move of that process
  already under way). `{:unknown, _}` from the call itself (its bound passed) begins nothing,
  since the Mover refuses the call it takes late. Who may move whom is the caller's check
  (`Grants.may_fix?/3`).

  The answer also has `blockers:`, what holds the drain now, as the row will name it (F-888):
  each background command with its `task`, its `owner` (the subagent that started it, nil for the
  session) and `looks_like`. So the caller has the task that
  `Backgrounds.stop/5` takes, and need not wait for the bound. It is one more read after the act
  is claimed, #{@step} ms at most; one that takes longer answers `%{"kind" => "background",
  "unread" => "timeout"}`, and the move goes on. No blocker does not say that the turn has
  ended: the stop reads that later. With `act:` there is no such read and no `blockers:`, since
  that caller reads the act.

  An agent at a usage limit (its row's `usage_limit`, F-191; `Move.tla`'s LimitMove) moves
  from a running process or from one gone at its limit, whose move skips the drain and the stop.
  `act:` is a claim in `Acts` the caller made already (the limit's healer's, once per limit):
  the move takes it in place of its own, marks it acted, and settles it as its own, a refusal
  before the drain included. The caller reads the move's end from that row.

  `key:` is the state the agent's other acts claim (F-580, `DelegateClaim.tla`): for a
  delegate, `Delegates.fix_state/3`'s, read by the caller just before. The move claims that
  state as its act, in place of its own (the process, its account and the moves of it ended),
  so it is refused `{:claimed, by}` while another act on the agent holds it, and holds it from
  its answer until its act settles, moved, refused or unknown. While the act is open,
  `Delegates.fix_state/3` answers the move's claim, so every other act on the delegate is
  refused `{:claimed, by}`.

      Mover.move(mover, "app-main", "app-unit-review", key: state)
      #=> {:ok, %{act: 14, from: "work", to: nil, blockers: [%{"kind" => "background",
      #     "task" => "b12", "owner" => "a3f", "pid" => 4242, "command" => "mix test",
      #     "started_at" => 1_795_251_600_000, "looks_like" => nil}]}}
  """
  @spec move(GenServer.server(), String.t(), String.t(), keyword) :: outcome(map)
  def move(mover, actor, name, opts \\ []) do
    act = Keyword.get(opts, :act)
    own = {act, Keyword.get(opts, :key)}

    with {:ok, begun} when act == nil <-
           call(mover, {:move, actor, name, Keyword.get(opts, :to), own}),
         do: {:ok, Map.put(begun, :blockers, blockers(mover, name))}
  end

  # A call of its own, so the act's answer never waits on a host (`Move.tla`'s CallerKnowsMove).
  defp blockers(mover, name) do
    case call(mover, {:blockers, name}, @step) do
      {:ok, held} -> held
      not_read -> [%{"kind" => "background", "unread" => code(not_read)}]
    end
  end

  @doc """
  Refreshes main session `name`, for `actor`, to `program` (`%{release: r, model: m}`) on its
  own account, at a safe moment (F-788, `Move.tla`'s Refresh): one act `refresh`, whose detail
  names what it changes, `from` and `to`. Answers at once `{:ok, %{act, from, to}}`; the rest
  follows on the act (`verified`, or `failed` with `{:unbegun, names}`, `{:back, first}` or
  `{:down, first, second}`) and the row. Refused with nothing begun: `:no_facts` (no `facts:`),
  `:no_session`, `{:not_main, kind}`, `{:moving, phase}`, `{:not_running, status}`, `{:bad,
  :program}`, `{:same_program, program}`, `:late`, or `Acts`' `{:claimed, by}`; any other
  option `{:bad, {:opts, keys}}`.

  `account:` another account makes it a handover's switch (`Move.tla`'s Switch), still one act:
  `from` and `to` then name the account too. Its target is read usable first; refused, the act
  fails `{:pick, why}` and nothing is touched. The target must also have trusted the agent's
  folder, as for a move: if not, the act fails `{:trust, to, why}`, nothing touched. The app's
  account check, when declared, is asked next of the target, for a refresh on its own account
  too: a no fails the act `{:check, to, why}`, nothing touched (F-849). Once the old process
  is gone the conversation is copied to the target, never over turns the target holds alone
  (`Transcripts.Copy.grow/4`); a copy refused is a failed start, `{:copy, why}`. The way back
  first copies what the new process wrote back to the old account, the same way. What cannot
  come back stays on the target, and the act's reason ends with `{:turns, why}`.

  `restart: true` restarts the session in place (`Move.tla`'s Restart, F-899): `program` and the
  account are then the row's own, which is refused `{:same_program, program}` without it. Any
  other is refused `{:not_a_restart, %{release: r, model: m, account: a}}` with the row's, so a
  restart never becomes an update unseen. The act's detail has `restart: true`, and so has the
  map answered. Done, its answer names the release and model reported; the model is `%{wanted: m,
  reported: id}` when the row names a full id and the report another. A value that is no boolean
  is refused `{:bad, :restart}`.

      Mover.refresh(mover, "operator", "app-main", %{release: "2.1.322", model: "opus"},
        restart: true)

  Without it, `program`'s model is the full id a status line reports: a word (`opus`) is refused
  `{:model_word, "opus"}`, since no report would ever name it.

  `key:` is the state the act claims in place of its own, as a move's `key:`: the handover
  queue's one key per agent, target and attempt (`Handover.tla`'s OneActPerAttempt). A claim
  under a key still open is refused `{:claimed, by}`, and the queue finds its act again by
  `Acts.rows(acts, state: key)`, since that refusal names no id.

  A refused stop's act also answers what held it, structured, as `%{blockers: list}`: each
  a map with its `kind` (`sending`, `call`, `background`, `turn`, `dialog`, `draft` or `stop`),
  as the drain writes them on the row.

      Mover.refresh(mover, "handover", "app-main", %{release: "2.1.330", model: "claude-opus-5-5"})
      #=> {:ok, %{act: 15, from: %{release: "2.1.322", model: "m-1"}, to: %{...}}}
  """
  @spec refresh(GenServer.server(), String.t(), String.t(), map, keyword) :: outcome(map)
  def refresh(mover, actor, name, program, opts \\ []) do
    {restart, opts} = Keyword.pop(opts, :restart, false)
    {own, other} = Keyword.split(opts, [:account, :key])

    cond do
      not is_boolean(restart) ->
        {:refused, {:bad, :restart}}

      other == [] and Enum.all?(Keyword.values(own), &(is_binary(&1) and &1 != "")) ->
        call(mover, {:refresh, actor, name, program, own[:account], own[:key], restart})

      true ->
        {:refused, {:bad, {:opts, Keyword.keys(opts)}}}
    end
  end

  @doc """
  Cancels the move of agent `name` while it drains (`draining` or `stopping`), for `by`, the
  operator: its act settles `failed` with reason `{:canceled, by}`, its `drain_blocked` symptom
  passes, and the session runs on on its own account (F-690, `Move.tla`'s Canceled). It ends no
  process. While a step of that move runs, the cancel waits, and is taken as the step ends, before
  the next one begins (F-1090). Refused, with nothing changed: `:no_session`, `{:not_draining,
  phase}` (no move, or one past its drain: its process has ended or is being ended), `:refresh` (a
  refresh, which has no drain to cancel), `{:step, :running}` when the step did not end in 10 s
  (ask again), or at once `{:step, :cutting}` while the step ends the background commands that only
  wait. A cut answers within a minute, and is not taken back: ask again then.

      Mover.cancel(mover, "operator", "app-main")
      #=> {:ok, :canceled}
  """
  @spec cancel(GenServer.server(), String.t(), String.t()) :: outcome(:canceled)
  def cancel(mover, by, name), do: call(mover, {:cancel, by, name})

  @doc """
  The account a move of agent `name` would go to now, by the same pick as `move/4`'s with no
  `to:`, and with nothing begun, read in a task so the Mover answers other calls meanwhile:
  `{:ok, account}` or the refusal `move/4`'s pick would settle
  (`{:none_usable, reasons}`, `{:allowance, retry_at}`, `{:usage, :unread}`, `:no_session`), or
  `{:unknown, {:none_usable, reasons}}` when an account could not be checked (F-932).
  The limit's healer asks it before it claims a move, so a limit with no other account that has
  room waits for its reset.
  """
  @spec room(GenServer.server(), String.t()) :: outcome(String.t())
  def room(mover, name), do: call(mover, {:room, name})

  @doc """
  The framework's `PreToolUse` callback, for `Intake`'s `pre_tool_use:` (F-142's new-2). The
  drain stops what the framework starts; a background command is the session's own, so while
  the agent's row has a move phase this denies a `Bash` call with `run_in_background` and the
  `Monitor` tool, with a reason the agent reads. Any other call goes to `then`, the app's own
  callback (`:pass` with none). It reads the agent rows through `agents`
  (`Sessions.Agents.open/2`), in the callback's own process.

      Intake.start_link(db: db, host: "laptop", agent: &Agents.by_session(agents, &1, &2),
        pre_tool_use: Mover.pre_tool_use(agents, &MyApp.pre_tool_use/1))
  """
  @spec pre_tool_use(Agents.t(), (map -> term) | nil) :: (map -> term)
  def pre_tool_use(agents, then \\ nil) do
    fn event ->
      row = is_binary(event[:agent]) && Agents.get(agents, event.agent)

      cond do
        row && Agents.moving?(row) && background?(event) ->
          {:deny,
           "This session is moving to another Claude account. Start no background command " <>
             "or monitor now: run it in the foreground, or after the move."}

        then ->
          then.(event)

        true ->
          :pass
      end
    end
  end

  defp background?(%{tool_name: "Bash", tool_input: %{"run_in_background" => true}}), do: true
  defp background?(%{tool_name: "Monitor"}), do: true
  defp background?(_event), do: false

  @doc "Hands it a cue; every move under way on the host takes its next step that can."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(mover, %{topic: topic}), do: GenServer.cast(mover, {:cue, evidence?(topic)})

  @doc """
  What `Mover` reads, for `Cues`: the agent rows (a stop's or a resume's end), `Mailbox`'s rows
  (the drain), and the readers of a turn's end (`registry`, `stream`).
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions mailbox registry stream), cue: &cue/2}

  defp evidence?("registry:" <> _), do: true
  defp evidence?("stream:" <> _), do: true
  defp evidence?(_), do: false

  # The request carries the time its caller stops waiting (F-573, `Move.tla`'s CallerKnowsMove):
  # one the Mover takes later, or with less than a third of it left, begins nothing.
  defp call(mover, request, wait \\ 3 * @step) do
    by = System.monotonic_time(:millisecond) + div(2 * wait, 3)
    GenServer.call(mover, {request, by}, wait)
  catch
    :exit, {:noproc, _} -> {:refused, :no_mover}
    :exit, {:timeout, _} -> {:unknown, {:timeout, wait}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    keys = ~w(host sessions mailbox accounts usage acts launch)a
    s = Map.new(keys, &{&1, Keyword.fetch!(opts, &1)})

    with {:ok, agents} <- Agents.open(Keyword.fetch!(opts, :sessions_db), s.host) do
      s =
        Map.merge(s, %{
          agents: agents,
          timeout: Keyword.get(opts, :timeout, @timeout),
          drain: Keyword.get(opts, :drain, @drain),
          late_turn: Keyword.get(opts, :late_turn, @late_turn),
          transcripts: Keyword.get(opts, :transcripts),
          groups: Keyword.get(opts, :groups),
          commands: Keyword.get(opts, :commands),
          cuts: Keyword.get(opts, :cuts),
          watch: Keyword.get(opts, :watch),
          facts: Keyword.get(opts, :facts),
          programs: Keyword.get(opts, :programs),
          refused_models: Keyword.get(opts, :refused_models, []),
          replaced_models: Keyword.get(opts, :replaced_models, %{}),
          stop: Keyword.get(opts, :stop, @stop),
          press: Keyword.get(opts, :press),
          resume_wait: Keyword.get(opts, :resume_wait, @resume_wait),
          verify_wait: Keyword.get(opts, :verify_wait, @verify_wait),
          launch_timeout: Keyword.get(opts, :launch_timeout, @launch_timeout),
          resume_timeout: Keyword.get(opts, :resume_timeout, @resume),
          launches: Keyword.get(opts, :launches, @launches),
          queue: [],
          usable: Keyword.get(opts, :usable, &Accounts.ready(s.accounts, &1)),
          kept: Keyword.get(opts, :kept, fn -> {:ok, []} end),
          account_check: Keyword.get(opts, :account_check),
          check_bound: Keyword.get(opts, :check_bound, @check_bound),
          clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
          mover: self(),
          calls: %{},
          pending: %{},
          cancels: %{},
          asks: %{}
        })

      {:ok, s, {:continue, :start}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  # A restart goes on from each row's phase. A move act this host's last life marked acted and
  # never wrote on its row is the sweep's (`sweep/2`).
  @impl true
  def handle_continue(:start, s) do
    sweep(s, :start)

    for row <- moving(s), is_integer(row.move_deadline), do: wake(s, row.move_deadline)
    for row <- moving(s), is_integer(bound(row)), do: wake(s, bound(row))
    for row <- moving(s), %{"until" => at} <- [waits_of(row)["late"]], do: wake(s, at)
    {:noreply, steps(s, :evidence)}
  end

  @impl true
  def handle_cast({:cue, evidence?}, s),
    do: {:noreply, steps(s, if(evidence?, do: :evidence, else: :cue))}

  # Every request is answered from this process's own state, the agent rows and `Acts`; what
  # can take long (`usable:`, `Usage`, the app's launch, `Sessions`' stop and resume, the copy)
  # runs in a task, so a busy step never holds a caller (F-573).
  @impl true
  def handle_call({request, by}, from, s) do
    cond do
      System.monotonic_time(:millisecond) > by -> late(s, request)
      match?({:cancel, _, _}, request) -> cancel_or_wait(s, request, from, by)
      true -> request(request, from, s)
    end
  end

  # F-1090: a cue that came during a step begins the next step as that one ends, so on a busy host
  # a cancel never finds the move between two steps. It waits here for the step's end, until `by`.
  defp cancel_or_wait(s, {:cancel, _, name} = request, from, by) do
    case request(request, from, s) do
      {:reply, {:refused, {:step, :running}}, s} ->
        left = max(by - System.monotonic_time(:millisecond), 0)
        timer = Process.send_after(self(), {:cancel_late, name, from}, left)
        waiting = Map.get(s.cancels, name, []) ++ [{request, from, by, timer}]
        {:noreply, put_in(s.cancels[name], waiting)}

      answered ->
        answered
    end
  end

  # The step of `name`'s move has ended: each cancel that waited is answered, in order. One whose
  # time is over cancels nothing, as its caller may have stopped waiting.
  defp cancels(s, name) do
    {waiting, cancels} = Map.pop(s.cancels, name, [])

    Enum.reduce(waiting, %{s | cancels: cancels}, fn {request, from, by, timer}, s ->
      Process.cancel_timer(timer)

      {:reply, answer, s} =
        if System.monotonic_time(:millisecond) > by,
          do: late(s, request),
          else: request(request, from, s)

      GenServer.reply(from, answer)
      s
    end)
  end

  defp late(s, request) do
    with {:move, _, _, _, {given, _key}} when is_integer(given) <- request,
         do: Acts.answered(s.acts, given, {:refused, :late})

    {:reply, {:refused, :late}, s}
  end

  # The act is claimed here and the answer carries it; the account's pick, its checks and the
  # row's phase follow in the move's first step, which settles the act when they refuse.
  defp request({:move, actor, name, to, {given, key}}, _from, s) do
    row = Agents.get(s.agents, name)

    with %{} <- row || {:refused, :no_session},
         false <- Agents.moving?(row) and {:refused, {:moving, row.move}},
         false <- Map.has_key?(s.calls, name) and {:refused, {:moving, :begin}},
         true <- movable?(row) or {:refused, {:not_running, row.status}},
         # Its resume would be refused after the stop, so the session keeps running here (F-915).
         :ok <- allowed(s, newest(s, row.model)),
         :ok <- named(s, row, to),
         by = s.clock.() + s.timeout,
         {:ok, act} <- claim(s, actor, row, given, key, by) do
      wake(s, by)
      pick = if given && to, do: {:healer, to}, else: to
      s = async(s, row, :begin, fn -> begin(s, row, pick, act, by) end)
      {:reply, {:ok, %{act: act, from: row.account, to: to}}, s}
    else
      refused ->
        # The caller's claim is settled by this move's answer, a refusal as well.
        if given, do: Acts.answered(s.acts, given, refused)
        {:reply, refused, s}
    end
  end

  # F-690: the operator's cancel, taken only between the steps of the row's move, so no stop
  # runs while the move ends.
  defp request({:cancel, by, name}, _from, s) do
    row = Agents.get(s.agents, name)

    cond do
      row == nil ->
        {:reply, {:refused, :no_session}, s}

      # A refresh's stop is one read, and a row of it free is the launch's (F-788).
      row.move_program != nil ->
        {:reply, {:refused, :refresh}, s}

      # A process that ended, or is being ended, is past the drain: cleared now, the move would
      # leave the session down (F-1090).
      row.move not in ~w(draining stopping) or not Agents.running?(row) ->
        {:reply, {:refused, {:not_draining, row.move}}, s}

      Map.has_key?(s.calls, name) ->
        cutting? = Enum.any?(List.wrap(waits_of(row)["blockers"]), &(&1["cut"] == "cutting"))
        {:reply, {:refused, {:step, if(cutting?, do: :cutting, else: :running)}}, s}

      # Settled before the row is cleared, so the sweep never reads a canceled move as one
      # that did not begin; a settle that answers unknown leaves the move as it is.
      true ->
        case row.move_act && Acts.answered(s.acts, row.move_act, {:refused, {:canceled, by}}) do
          {:unknown, _} = unknown ->
            {:reply, unknown, s}

          _settled ->
            Sessions.move_phase(s.sessions, name, nil)
            passed(s)
            {:reply, {:ok, :canceled}, s}
        end
    end
  end

  defp request({:refresh, actor, name, program, account, key, restart}, _from, s) do
    row = Agents.get(s.agents, name)

    with %{} <- row || {:refused, :no_session},
         to = account || row.account,
         :ok <- refreshable(s, row, program, to, restart),
         # A restart names the row's stored model, so it launches the one to use (F-1054).
         program = if(restart, do: Map.update!(program, :model, &newest(s, &1)), else: program),
         {:ok, state} <- move_state(s, row, key, "refresh"),
         detail = refresh_detail(row, program, to, restart),
         {:ok, act} <- Acts.claim(s.acts, actor, name, state, :refresh, detail: detail),
         by = s.clock.() + s.resume_wait,
         {:ok, _} <- Acts.acted(s.acts, act, detail: %{begin_by: by}) do
      wake(s, by)
      s = async(s, row, :begin, fn -> begin_refresh(s, row, program, to, act, by, restart) end)
      {:reply, {:ok, Map.put(detail, :act, act)}, s}
    else
      refused -> {:reply, refused, s}
    end
  end

  # What holds the row's drain now, read in a task. A free row's drain is over.
  defp request({:blockers, name}, from, s) do
    row = Agents.get(s.agents, name)

    if row != nil and Agents.running?(row) do
      Task.start(fn -> GenServer.reply(from, {:ok, held(s, row, last_read(row))}) end)
      {:noreply, s}
    else
      {:reply, {:ok, []}, s}
    end
  end

  defp request({:room, name}, from, s) do
    case Agents.get(s.agents, name) do
      nil ->
        {:reply, {:refused, :no_session}, s}

      row ->
        Task.start(fn -> GenServer.reply(from, target(s, row, nil)) end)
        {:noreply, s}
    end
  end

  # A step, or a move's begin, has ended. A cue that came meanwhile is taken now.
  @impl true
  def handle_info({ref, answer}, s) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case Enum.find(s.calls, fn {_name, call} -> call.ref == ref end) do
      nil ->
        {:noreply, s}

      {name, call} ->
        {why, pending} = Map.pop(s.pending, name)
        s = cancels(%{s | calls: Map.delete(s.calls, name), pending: pending}, name)

        s =
          case answer do
            :again -> ask_again(s, name, :cue)
            :retry -> ask_again(s, name, :evidence)
            _ -> s
          end

        why = stronger(why, next(call.kind, answer))

        # The rows waiting their turn go first, so a row that asks again waits behind them.
        s = turns(s)

        case why && Agents.get(s.agents, name) do
          %{} = row -> {:noreply, step(s, row, why)}
          _none -> {:noreply, s}
        end
    end
  end

  # The sweep reads and settles in a task of its own, so no call waits on the store meanwhile.
  def handle_info(:deadline, s) do
    Task.start(fn -> sweep(s, :wake) end)
    {:noreply, steps(s, :evidence)}
  end

  # The step a cancel waits for did not end in time: nothing is canceled, and the caller knows.
  def handle_info({:cancel_late, name, from}, s) do
    {late, waiting} =
      Enum.split_with(Map.get(s.cancels, name, []), fn {_, asker, _, _} -> asker == from end)

    for _ <- late, do: GenServer.reply(from, {:refused, {:step, :running}})
    {:noreply, put_in(s.cancels[name], waiting)}
  end

  # A resume whose `usable:` answered unknown asks again (F-211).
  def handle_info({:ask, name, why}, s) do
    s = %{s | asks: Map.delete(s.asks, name)}

    case Agents.get(s.agents, name) do
      nil -> {:noreply, s}
      row -> {:noreply, step(s, row, why)}
    end
  end

  defp next(:begin, :next), do: :evidence
  defp next(_kind, :next), do: :cue
  defp next(_kind, _answer), do: nil

  defp stronger(:evidence, _why), do: :evidence
  defp stronger(_why, :evidence), do: :evidence
  defp stronger(nil, why), do: why
  defp stronger(why, _other), do: why

  # The act, claimed on the session's current process and the moves of it already ended, so a
  # second press while one is under way is refused, and a press after one ended is new. It is
  # acted before the row's phase is written: a cut between the two is settled at the next start.
  # A claim the caller made (the limit's healer's) is marked acted here, as this move's own.
  # A key the caller gave (F-580) is claimed in place of that state, so the move and the
  # agent's other acts refuse each other. The begin's deadline goes on the act (`begin_by`), for
  # the sweep.
  defp claim(s, _actor, _row, given, _key, by) when is_integer(given) do
    with {:ok, _} <- Acts.acted(s.acts, given, detail: %{begin_by: by}), do: {:ok, given}
  end

  defp claim(s, actor, row, nil, key, by) do
    with {:ok, state} <- move_state(s, row, key, "move"),
         {:ok, act} <- Acts.claim(s.acts, actor, row.name, state, :move),
         {:ok, _} <- Acts.acted(s.acts, act, detail: %{begin_by: by}) do
      {:ok, act}
    end
  end

  defp move_state(s, row, nil, act) do
    with {:ok, ended} <-
           Acts.rows(s.acts, target: row.name, act: act, status: ~w(settled interrupted)) do
      key = if act == "move", do: :moves, else: :refreshes

      {:ok,
       %{:pid => row.pid, :start => row.proc_start, :account => row.account, key => length(ended)}}
    end
  end

  defp move_state(_s, _row, key, _act), do: {:ok, key}

  # What a named account is refused by without asking anything that may wait.
  defp named(_s, _row, nil), do: :ok
  defp named(_s, %{account: to}, to), do: {:refused, {:same_account, to}}

  defp named(s, _row, to),
    do: if(to in s.accounts.names, do: :ok, else: {:refused, {:unknown_account, to}})

  # The move's first step, in a task: the account picked (or the named one read by `usable:`)
  # and the row's phase written, or the act settled with the refusal. Answers `:next` once
  # begun, so the drain's step follows at once. A begin that answers unknown may still land
  # until its deadline (`Move.tla`'s BeginLost), so its act is left open for the sweep.
  defp begin(s, row, to, act, deadline) do
    with {:ok, to} <- target(s, row, to),
         {:ok, account} <- Accounts.ready(s.accounts, to),
         :ok <- trusted(account, row),
         :ok <- account_checked(s, row, to, :move, current(s, row)),
         :ok <- checked_note(s, act, to) do
      case Sessions.begin_move(s.sessions, row.name, %{to: to, act: act, deadline: deadline}) do
        {:ok, _} ->
          :next

        {:unknown, _} ->
          :ok

        not_begun ->
          Acts.answered(s.acts, act, not_begun)
          :ok
      end
    else
      # A target that could not be checked moved nothing. Settled as an act that ran nothing, its
      # state is free (`Claim.tla`'s Free), so the move may be claimed again (F-932); settled
      # `unknown` it would keep the state claimed.
      {:unknown, {why, _}} = unknown when why in [:none_usable, :usable] ->
        Acts.answered(s.acts, act, {:refused, unknown})
        :ok

      refused ->
        Acts.answered(s.acts, act, refused)
        :ok
    end
  end

  # F-1074: the account a limit's healer names was a pick of `room/2`, perhaps hours ago, so it is
  # read again: a main session may have it by now. One a person names stays allowed.
  defp target(s, row, {:healer, to}) do
    with {:ok, kept} <- kept(s, row) do
      if to in kept, do: {:refused, {:kept_for_mains, nil}}, else: target(s, row, to)
    end
  end

  defp target(s, row, nil) do
    with {:ok, kept} <- kept(s, row),
         {:ok, %{readings: readings}} <- Usage.readings(s.usage, timeout: @step) do
      # F-181: among the usable others, by the pick's rule; F-564: for the row's model. F-1058:
      # one with too little of its week left comes last (Share.tla's PickBelow).
      Usage.pick(readings, s.accounts.names -- [row.account], System.os_time(:second),
        usable: s.usable,
        model: newest(s, Map.get(row, :model)),
        week_least: @week_least,
        kept: kept
      )
    else
      :unread ->
        {:refused, {:usage, :unread}}

      other ->
        other
    end
  end

  # F-189's new-3: a named account is read by `usable:` before the move begins, as the pick
  # reads each. A check that could not tell refuses nothing (F-932).
  defp target(s, _row, to) do
    with {:ok, _} <- usable_now(s, to), do: {:ok, to}
  end

  # The accounts a delegate's pick leaves out; a main session's leaves out none.
  defp kept(s, %{kind: "delegate"}) do
    with {:unknown, why} <- s.kept.(), do: {:unknown, {:usable, why}}
  end

  defp kept(_s, _main), do: {:ok, []}

  # A running agent, or one at a usage limit whose process is gone (F-191).
  defp movable?(row), do: Agents.running?(row) or limited_gone?(row)

  defp limited_gone?(row), do: Agents.free?(row) and Agents.limit(row) != nil

  defp moving(s), do: Agents.moving(s.agents)

  defp steps(s, why), do: Enum.reduce(moving(s), s, &step(&2, &1, why))

  # One step of a row's move, by its phase, in a task of its own (F-573): a row with a step
  # under way keeps the cue for when that step ends.
  # F-687: a step of a free row may launch (the copy, then the resume, or the way back), so at
  # most `launches:` of them run at once; the others wait in order and start as one ends.
  defp step(s, row, why) do
    cond do
      Map.has_key?(s.calls, row.name) ->
        put_in(s.pending[row.name], stronger(why, s.pending[row.name]))

      row.move not in @phases ->
        s

      not Agents.free?(row) ->
        async(s, row, :step, fn -> run(s, row, why) end)

      launching(s) < s.launches ->
        async(s, row, :launch, fn -> run(s, row, why) end)

      true ->
        wait_turn(s, row.name, why)
    end
  end

  defp launching(s), do: Enum.count(s.calls, fn {_name, call} -> call.kind == :launch end)

  defp wait_turn(s, name, why) do
    case List.keyfind(s.queue, name, 0) do
      nil -> %{s | queue: s.queue ++ [{name, why}]}
      {^name, was} -> %{s | queue: List.keyreplace(s.queue, name, 0, {name, stronger(why, was)})}
    end
  end

  # The rows that wait their turn, in order, while a launch's turn is free.
  defp turns(%{queue: [{name, why} | rest]} = s) do
    if launching(s) < s.launches do
      s = %{s | queue: rest}

      case Agents.get(s.agents, name) do
        nil -> turns(s)
        row -> turns(step(s, row, why))
      end
    else
      s
    end
  end

  defp turns(s), do: s

  # Each answers what follows the step: `:ok` (a cue or a deadline brings the next), `:next`
  # (the next step at once) or `:again` (asked again after a step's interval).
  defp run(s, %{move_program: p} = row, _why) when is_binary(p), do: refresh_step(s, row)
  defp run(s, %{move: "draining"} = row, _why), do: drain(s, row)
  defp run(s, %{move: "stopping"} = row, why), do: stopping(s, row, why)
  defp run(s, %{move: "copying"} = row, _why), do: copy(s, row)
  defp run(s, %{move: "resuming"} = row, _why), do: resuming(s, row)

  # F-788: what a refresh is refused by without reading anything that may wait.
  defp refreshable(s, row, program, to, restart) do
    same = to == row.account and Map.take(row, [:release, :model]) == program
    stored? = same and restart

    allowed =
      if program?(program),
        do: allowed(s, if(stored?, do: newest(s, program.model), else: program.model))

    cond do
      s.facts == nil -> {:refused, :no_facts}
      s.programs == nil -> {:refused, :no_programs}
      row.kind != "main" -> {:refused, {:not_main, row.kind}}
      Agents.moving?(row) -> {:refused, {:moving, row.move}}
      Map.has_key?(s.calls, row.name) -> {:refused, {:moving, :begin}}
      not Agents.running?(row) -> {:refused, {:not_running, row.status}}
      same and not restart -> {:refused, {:same_program, program}}
      not program?(program) -> {:refused, {:bad, :program}}
      allowed != :ok -> allowed
      # The row's own words, never a reported id.
      restart and not same -> {:refused, {:not_a_restart, Map.take(row, @restarted)}}
      # A report names the full id, so a refresh to a word would always go back.
      not restart and not full_id?(program.model) -> {:refused, {:model_word, program.model}}
      # The forward launch's own check, before anything is claimed or stopped.
      true -> s.programs.(program)
    end
  end

  # What the act changes: the program, and for a switch the account. A restart changes neither,
  # and says that it is one.
  defp refresh_detail(row, program, _to, true),
    do: %{from: Map.take(row, [:release, :model]), to: program, restart: true}

  defp refresh_detail(row, program, to, false) do
    from = Map.take(row, [:release, :model])

    if to == row.account,
      do: %{from: from, to: program},
      else: %{from: Map.put(from, :account, row.account), to: Map.put(program, :account, to)}
  end

  defp program?(%{release: r, model: m} = p),
    do: map_size(p) == 2 and is_binary(r) and r != "" and is_binary(m) and m != ""

  defp program?(_), do: false

  # The refresh's first step, in a task: both programs on the row with the phase `stopping`,
  # under a deadline that bounds an unknown of its launch. A switch's target is read usable
  # first (`Move.tla`'s PickRefused), so a target that is not refuses it untouched. A begin that
  # answers unknown leaves the act open for the sweep, as the move's does.
  defp begin_refresh(s, row, program, to, act, deadline, restart) do
    # The path the last start ran is the way back's first choice (Move.tla's BackProgram).
    old = %{release: row.release, model: row.model, effort: row.effort, claude: row.claude}
    programs = allowed_back(s, %{old: old, new: program})
    # A person who reads the row sees why its program does not change (F-899).
    programs = if restart, do: Map.put(programs, :restart, true), else: programs
    move = %{to: to, act: act, deadline: deadline, program: programs}

    with :ok <- picked(s, row, to),
         :ok <- switch_trusted(s, row, to),
         # F-849: on its own account too, since the restart can lose the feature there.
         :ok <- account_checked(s, row, to, refresh_kind(row, to), program),
         :ok <- checked_note(s, act, to),
         {:ok, _} <- Sessions.begin_move(s.sessions, row.name, move) do
      :next
    else
      {:unknown, _} ->
        :ok

      not_begun ->
        Acts.answered(s.acts, act, not_begun)
        :ok
    end
  end

  # F-915: a way back to a refused model would leave the session down, so it runs the old release
  # with the new model. The row and the act's reason name the model that did not come back. A
  # replaced one (F-1054) goes back as the one to use.
  defp allowed_back(s, %{old: old, new: new} = programs) do
    case allowed(s, old.model) do
      :ok ->
        programs

      {:refused, {:model_replaced, was, newest}} ->
        %{programs | old: %{old | model: newest}} |> Map.put(:model_replaced, [was, newest])

      _ ->
        %{programs | old: %{old | model: new.model}} |> Map.put(:model_refused, old.model)
    end
  end

  # F-831: a session started in a folder its account has not trusted waits on the trust
  # dialog, so the target's trust is read before anything is begun. A read that fails refuses
  # too: nothing is touched either way. Only the folder's exact key is read (`Accounts.trusted/2`).
  defp trusted(account, %{cwd: cwd}) when is_binary(cwd) do
    case Accounts.trusted(account, cwd) do
      {:ok, :trusted} -> :ok
      {:refused, why} -> {:refused, {:trust, account.name, why}}
      {:unknown, why} -> {:refused, {:trust, account.name, {:unknown, why}}}
    end
  end

  defp trusted(account, _row), do: {:refused, {:trust, account.name, :no_cwd}}

  # F-849 (`Move.tla`'s `check`): the app's account check of `to`, asked in this step's task and
  # bounded there (`Check.ask/3`), so the Mover's own process never waits on it. Any answer but
  # `:ok` refuses, with nothing touched. With no check declared nothing is asked.
  defp account_checked(%{account_check: nil}, _row, _to, _act, _program), do: :ok

  defp account_checked(s, row, to, act, program) do
    why =
      case Accounts.config_dir(s.accounts, to) do
        {:ok, dir} ->
          request = %{account: to, config_dir: dir, agent: row.name, act: act, program: program}
          Check.ask(s.account_check, request, s.check_bound)

        refused ->
          refused
      end

    case why do
      :ok -> :ok
      {_, why} -> {:refused, {:check, to, why}}
    end
  end

  # The act names the account the check passed, so a way back to an account never checked
  # shows as one. With no check declared the detail stays as it was.
  defp checked_note(%{account_check: nil}, _act, _to), do: :ok

  defp checked_note(s, act, to) do
    case Acts.note(s.acts, act, :checked, [to]) do
      {:ok, _} -> :ok
      other -> other
    end
  end

  defp refresh_kind(%{account: to}, to), do: :refresh
  defp refresh_kind(_row, _to), do: :switch

  # The program a move keeps: the row's own, its model as it launches.
  defp current(s, row),
    do: %{release: Map.get(row, :release), model: newest(s, Map.get(row, :model))}

  defp allowed(s, model), do: ClaudeCLI.allowed(model, s.refused_models, s.replaced_models)
  defp newest(s, model), do: ClaudeCLI.newest(model, s.replaced_models)

  # A refresh on its own account starts where its account already trusts it.
  defp switch_trusted(_s, %{account: to}, to), do: :ok

  defp switch_trusted(s, row, to) do
    with {:ok, account} <- Accounts.ready(s.accounts, to), do: trusted(account, row)
  end

  defp picked(_s, %{account: to}, to), do: :ok

  defp picked(s, _row, to) do
    case usable_now(s, to) do
      {:ok, _} -> :ok
      {_, why} -> {:refused, {:pick, why}}
    end
  end

  # A refresh's step by its phase. A row neither running nor free is `Sessions`' to settle; its
  # cue brings the next step.
  defp refresh_step(s, %{move: "stopping"} = row) do
    cond do
      Agents.free?(row) -> forward(s, scope_empty(s, row))
      Agents.running?(row) -> refresh_stop(s, row)
      true -> scope_left(s, row)
    end
  end

  # Free here, the new process ended: stopped as wrong (its reason kept on the row), or by
  # itself (RefreshDies), or never started.
  defp refresh_step(s, %{move: "verifying"} = row) do
    cond do
      Agents.running?(row) -> verify(s, row)
      Agents.free?(row) -> returning(s, row, raw(row)["why"] || {:launch, :not_running})
      true -> :ok
    end
  end

  defp refresh_step(s, %{move: "returning"} = row) do
    cond do
      Agents.running?(row) -> back_done(s, row)
      Agents.free?(row) -> way_back(s, row)
      true -> :ok
    end
  end

  # Move.tla's RefreshRead: a row sending or a call waited on refuses it as the stop would, and
  # the stop reads the rest once. Refused, the act names each blocker in the drain's words. A
  # stop that answers unknown decides nothing: it goes on the row and is asked again after a
  # step, and past the deadline, the process still running, the act fails as for a refusal.
  defp refresh_stop(s, row) do
    held = Enum.filter(held(s, row, nil), &(&1["kind"] in ~w(sending call)))

    cond do
      past?(s, row) -> unbegun(s, row, held(s, row, last_read(row)))
      held != [] -> unbegun(s, row, held)
      true -> refresh_stopped(s, row, refresh_stop_asked(s, row))
    end
  end

  defp refresh_stop_asked(s, row),
    do: Sessions.stop(s.sessions, row.name, stop_options(s, :refresh))

  # Each stop's bounds, and its caller's deadline by the clock (F-827): a stop `Sessions` reads
  # after this call gave up writes nothing.
  defp stop_options(s, how),
    do: [
      for: how,
      timeout: s.stop,
      within: s.stop,
      caller_deadline: s.clock.() + s.stop,
      press: s.press
    ]

  defp refresh_stopped(s, row, {:refused, why}),
    do: unbegun(s, row, held(s, row, why))

  defp refresh_stopped(s, row, {:unknown, _} = unknown), do: stop_unknown(s, row, unknown)
  defp refresh_stopped(_s, _row, _stopped), do: :next

  defp stop_unknown(s, row, unknown) do
    waits(s, row, held(s, row, unknown))
    :again
  end

  defp names(s, held), do: Enum.map(held, &name(&1, s.clock.()))

  # Move.tla's CopiedTo: a switch's conversation goes to its target once the old process is
  # gone, never over turns the target holds alone. Done, it is marked on the row, so a restart
  # launches without copying again; refused, it is a failed start, and nothing was touched.
  defp forward(s, %{move_from: same, move_to: same} = row), do: launch_new(s, row)

  defp forward(s, row) do
    if raw(row)["copied"] do
      launch_new(s, row)
    else
      case grown(s, row.move_from, row.move_to, row) do
        :ok ->
          program = Map.put(raw(row), "copied", true)

          case Sessions.move_phase(s.sessions, row.name, "stopping", program: program) do
            {:ok, _} -> launch_new(s, Agents.get(s.agents, row.name))
            _ -> :again
          end

        {:refused, why} ->
          returning(s, row, {:copy, why})
      end
    end
  end

  # The conversation from account `from` to `to`, kept whole on both (`Copy.grow/4`).
  defp grown(s, from, to, row) do
    with {:ok, a} <- Accounts.config_dir(s.accounts, from),
         {:ok, b} <- Accounts.config_dir(s.accounts, to),
         true <- is_binary(session(row)) or {:refused, :no_session_id},
         do: Transcripts.Copy.grow(a, b, row.cwd, session(row))
  end

  # Move.tla's RefreshLaunch: the old process is gone. The phase `verifying` goes on the row
  # before the resume, so a restart that finds the row free does not launch
  # it again: the start failed, and the way back follows. The verify bound is its deadline.
  defp launch_new(s, row) do
    case launch_for(s, row, row.move_to, program(row, "new")) do
      {:ok, account, launch} ->
        deadline = s.clock.() + s.verify_wait
        wake(s, deadline)

        # `row` keeps the launch's own deadline, which `launched/3` writes back on `stopping`.
        case Sessions.move_phase(s.sessions, row.name, "verifying", deadline: deadline) do
          {:ok, _} -> launched(s, row, resume_with(s, row, account, launch))
          _ -> :again
        end

      {:unknown, why} ->
        if past?(s, row), do: returning(s, row, {:unknown_past_deadline, why}), else: :again

      {:refused, why} ->
        returning(s, row, why)
    end
  end

  # F-573: a scope still loaded started nothing, so the row is put back to `stopping`, whose
  # free row launches, up to the launch's own deadline, written back with it: the verify bound
  # in its place would move on at each round and never pass.
  defp launched(s, row, {:refused, {:scope_loaded, _} = why}) do
    if past?(s, row) do
      returning(s, row, {:unknown_past_deadline, why})
    else
      Sessions.move_phase(s.sessions, row.name, "stopping", deadline: row.move_deadline)
      :again
    end
  end

  defp launched(s, row, {:refused, why}), do: returning(s, row, {:resume, why})
  defp launched(_s, _row, _answer), do: :next

  # Move.tla's BaseRead, Report, Verified and VerifyBoundPasses, until the verify bound. The
  # status file is the session's, so the first drawing read may be the old process's: it is the
  # base. One that differs from it is the new process's, since no other draws then.
  defp verify(s, row) do
    want = program(row, "new")
    base = raw(row)["drawn"]

    case raw(row)["why"] || s.facts.(row) do
      {:current, %{drawn: drawn}} when base == nil and is_binary(drawn) ->
        program = Map.put(raw(row), "drawn", drawn)
        Sessions.move_phase(s.sessions, row.name, "verifying", program: program)
        unreported(s, row)

      {:current, %{drawn: drawn}} when drawn == base or not is_binary(drawn) ->
        unreported(s, row)

      {:current, facts} ->
        reported(s, row, want, Map.take(facts, [:release, :model]))

      why when is_binary(why) ->
        stop_wrong(s, row)

      _unread ->
        unreported(s, row)
    end
  end

  # Move.tla's Right: a restart's release alone decides, and its answer names the model reported.
  defp reported(s, row, want, facts) do
    restart = raw(row)["restart"] == true

    if facts == want or (restart and facts.release == want.release) do
      answer = if restart, do: %{facts | model: model(want.model, facts.model)}, else: want
      with :ok <- settled(s, row, :verified, answer: answer), do: clear(s, row)
    else
      wrong(s, row, {:verify, {:wrong, facts}})
    end
  end

  # A row's full id differs from the one reported; a word always would.
  defp model(wanted, reported) do
    if wanted != reported and full_id?(wanted),
      do: %{wanted: wanted, reported: reported},
      else: reported
  end

  # Whether a model is the full id a status line reports (`claude-opus-5-5`), not a word (`opus`).
  # A provider may put its own prefix before `claude-`.
  defp full_id?(model), do: String.contains?(model, "claude-")

  # `wrong/3` writes the row's own program back, so it is read again after a base went on it.
  defp unreported(s, row) do
    if past?(s, row),
      do: wrong(s, Agents.get(s.agents, row.name), {:verify, {:not_reported, s.verify_wait}}),
      else: :again
  end

  # Move.tla's Wrong: the reason goes on the row once, so a restart or a cue goes on stopping it.
  defp wrong(s, row, why) do
    Logger.warning("mover: the new process of #{row.name} is not verified: #{inspect(why)}")
    program = Map.put(raw(row), "why", inspect(why))

    case Sessions.move_phase(s.sessions, row.name, "verifying", program: program) do
      {:ok, _} -> stop_wrong(s, Agents.get(s.agents, row.name))
      _ -> :again
    end
  end

  # Move.tla's RefreshKill: a person may be using it, so only the stop's own safe read ends it,
  # asked again at each cue with no force and no bound, the row naming what holds it.
  defp stop_wrong(s, row) do
    held = Enum.filter(held(s, row, nil), &(&1["kind"] in ~w(sending call)))

    stop =
      if held == [],
        do: Sessions.stop(s.sessions, row.name, stop_options(s, :refresh))

    case stop do
      nil -> waits(s, row, held)
      # F-827: a refusal is asked again after a step too, as an idle process gives no cue.
      {:refused, why} -> if timed(s, row, held(s, row, why)) == :retry, do: :again, else: :ok
      {:unknown, _} = unknown -> stop_unknown(s, row, unknown)
      _stopped -> :next
    end
  end

  # The start failed: the way back, with the first failure kept on the row for the act.
  defp returning(s, row, why) do
    why = if is_binary(why), do: why, else: inspect(why)
    Logger.warning("mover: #{row.name} goes back to its old program: #{why}")
    deadline = s.clock.() + s.resume_wait
    fields = [program: Map.put(raw(row), "why", why), deadline: deadline, waits: nil]

    case Sessions.move_phase(s.sessions, row.name, "returning", fields) do
      {:ok, _} ->
        wake(s, deadline)
        way_back(s, Agents.get(s.agents, row.name))

      _ ->
        :again
    end
  end

  # Move.tla's RefreshBack: the old program, model and effort from the row, asked again only
  # while the row is free, so `Sessions` never runs two. It is decided down only here, on a
  # step that read the row free past the deadline after an attempt: a resume that answered
  # unknown may be coming up, so its answer is kept on the row and the row read again. With no
  # attempt on the row (the framework stopped before the first one), it is asked once, whatever
  # the clock says.
  defp way_back(s, row) do
    tried = waits_of(row)["unknown"]

    if tried && past?(s, row) do
      down(s, row, {:unknown_past_deadline, tried})
    else
      with {:ok, row} <- copied_back(s, row), do: resume_old(s, row)
    end
  end

  # Move.tla's BackProgram: the launch decides whether the old path is gone, read at the way
  # back itself, since it can vanish after the begin. A resume refused because the path it ran
  # vanished meanwhile is gone too: launched again on the instance's own binary, never down.
  defp resume_old(s, row, gone \\ nil) do
    case back_launch(s, row, gone) do
      {:ok, account, launch, named} ->
        case resume_with(s, row, account, launch) do
          {:ok, _} ->
            back_done(s, row, named)

          {:refused, {:scope_loaded, _} = why} ->
            back_waits(s, row, why)

          {:refused, why} ->
            if vanished?(launch, named, gone),
              do: resume_old(s, row, {:vanished, launch[:claude]}),
              else: down(s, row, {:resume, why})

          {:unknown, why} ->
            back_waits(s, row, {:resume, why})
        end

      {:unknown, why} ->
        back_waits(s, row, why)

      {:refused, why} ->
        down(s, row, why)
    end
  end

  # Move.tla's CopiedBack, for a switch whose conversation went to its target: what the new
  # process wrote there comes back to the old account, whose transcript must be the start of
  # the target's. What cannot come back stays on the target, named on the row (`turns`) for the
  # act. A launch may fail after its process ran for a moment, so the two are compared, and
  # only a longer target is copied: an equal one holds nothing new, and a copy back done before
  # a restart finds them equal.
  defp copied_back(s, row) do
    if row.move_from == row.move_to or raw(row)["copied"] != true or raw(row)["turns"] do
      {:ok, row}
    else
      case back_copy(s, row) do
        :ok -> {:ok, row}
        {:refused, why} -> turns_left(s, row, why)
      end
    end
  end

  defp back_copy(s, row) do
    with {:ok, new} <- transcript_size(s, row.move_to, row),
         {:ok, old} <- transcript_size(s, row.move_from, row) do
      if new > old, do: grown(s, row.move_to, row.move_from, row), else: :ok
    end
  end

  defp turns_left(s, row, why) do
    Logger.warning("mover: turns of #{row.name} stay on #{row.move_to}: #{inspect(why)}")
    program = Map.put(raw(row), "turns", inspect({row.move_to, why}))

    case Sessions.move_phase(s.sessions, row.name, "returning", program: program) do
      {:ok, _} -> {:ok, Agents.get(s.agents, row.name)}
      _ -> :again
    end
  end

  defp transcript_size(s, account, row) do
    with {:ok, dir} <- Accounts.config_dir(s.accounts, account),
         true <- is_binary(session(row)) or {:refused, :no_session_id},
         {:ok, path} <- Transcripts.path(dir, row.cwd, session(row)) do
      case File.stat(path) do
        {:ok, %{size: size}} -> {:ok, size}
        {:error, :enoent} -> {:ok, 0}
        {:error, why} -> {:refused, {:stat, why}}
      end
    end
  end

  defp back_waits(s, row, why) do
    Sessions.move_phase(s.sessions, row.name, "returning", waits: %{"unknown" => inspect(why)})
    :again
  end

  # The act answers what came up: as the launch named it, or, found running after a restart,
  # as its row reads it.
  defp back_done(s, row, named \\ nil) do
    why = raw(row)["why"]
    answer = named || Map.take(row, [:release, :model])

    {back, answer} =
      case raw(row) do
        %{"model_refused" => old} ->
          {{:back, why, {:model_refused, old}}, Map.put(answer, :model_refused, old)}

        %{"model_replaced" => [old, new]} ->
          {{:back, why, {:model_replaced, old, new}}, answer}

        _ ->
          {{:back, why}, answer}
      end

    reason = turns(row, back)

    with :ok <- settled(s, row, :failed, reason: reason, answer: answer), do: clear(s, row)
  end

  # The way back's launch: the row's old model always (the new one's name when the instance
  # refuses the old, `allowed_back/2`), and the old release unless the launch says
  # why that program is gone (`gone:`), then the release it runs instead.
  defp back_launch(s, row, gone) do
    want = program(row, "old")
    back = [program: want, back: true] ++ if(gone, do: [gone: gone], else: [])

    with {:ok, account} <- usable_now(s, row.move_from),
         {:ok, launch} <- app_launch(s, row, back),
         named = launch[:program],
         true <- back_started?(named, want) or {:refused, {:launch, :program_ignored}} do
      {:ok, account, Keyword.drop(launch, [:program, :options]), named}
    end
  end

  defp back_started?(%{release: r, model: m} = named, want) do
    m == want.model and (r == want.release or Map.has_key?(named, :gone))
  end

  defp back_started?(_named, _want), do: false

  # The old path ran, and it is not there now: it vanished between the launch's read and the
  # resume.
  defp vanished?(launch, named, nil) do
    path = launch[:claude]
    not Map.has_key?(named, :gone) and is_binary(path) and not File.exists?(path)
  end

  defp vanished?(_launch, _named, _gone), do: false

  # A switch's reason ends with the turns that stayed on its target, when some did.
  defp turns(row, reason) do
    case raw(row)["turns"] do
      nil -> reason
      turns -> Tuple.insert_at(reason, tuple_size(reason), {:turns, turns})
    end
  end

  # Given up before the stop: the old process runs on, and the act names what held it, in the
  # drain's words for a person and structured for the handover queue.
  defp unbegun(s, row, held) do
    fields = [reason: {:unbegun, names(s, held)}, answer: %{blockers: held}]

    with :ok <- settled(s, row, :failed, fields),
         :ok <- clear(s, row) do
      passed(s)
      :ok
    end
  end

  # A refresh's row is cleared only once its act is settled (F-790). An answer that met the
  # busy store, or no answer at all, leaves the row as it is, so the next step settles it
  # again; a second answer to a settled act is refused `{:not_open, _}`, and the row goes on.
  defp settled(%{acts: acts}, %{move_act: act}, outcome, fields) when is_integer(act) do
    case Acts.settle(acts, act, outcome, fields) do
      {:unknown, _} -> :again
      _settled -> :ok
    end
  end

  defp settled(_s, _row, _outcome, _fields), do: :ok

  # The one sweep (`Move.tla`'s Swept), at the start and at each wake. An acted move or refresh
  # act past its begin's deadline (`begin_by`), whose row has no move of it, began nothing and
  # never will: `Sessions` refuses a begin past that deadline, and every path that clears a row
  # settles its act first. The row is read through a call to `Sessions` made after the clock
  # passed the deadline (`Sessions.move_act/3`), never from the table: `Sessions` takes one
  # request at a time, so a begin it took before that call has written its move, and one after
  # it is refused (`Move.tla`'s BeginLands is one step). A read of the table could find no
  # move while a begin taken just in time still waits on the store, and settle an act whose
  # move then runs. It is settled failed `:not_begun`. The start wakes for a deadline to
  # come; a read or a settle that answers unknown is swept again a step later. An act with no
  # `begin_by`, written before it, is swept only at the start.
  defp sweep(s, at) do
    now = s.clock.()

    case Acts.rows(s.acts, act: ~w(move refresh), status: "acted") do
      {:ok, open} -> Enum.each(open, &swept(s, &1, at, now))
      _unknown -> wake(s, now + @step)
    end
  end

  defp swept(s, act, at, now) do
    by = begin_by(act)

    cond do
      is_integer(by) and by > now -> if at == :start, do: wake(s, by)
      by == nil and at != :start -> :ok
      true -> read_move(s, act, now)
    end
  end

  defp read_move(s, act, now) do
    case Sessions.move_act(s.sessions, act.target) do
      {:ok, id} when id == act.id -> :ok
      {:ok, _none_or_other} -> not_begun(s, act, now)
      # No row: never here. No part deletes a row from `Sessions`' table, and the Mover marks an
      # act acted only for a row it read; the healer's claims go through the Mover too.
      {:refused, :no_session} -> :ok
      _unknown -> wake(s, now + @step)
    end
  end

  defp not_begun(s, act, now) do
    case Acts.settle(s.acts, act.id, :failed, reason: :not_begun) do
      {:unknown, _} -> wake(s, now + @step)
      _settled -> :ok
    end
  end

  defp begin_by(%{detail: detail}) when is_binary(detail) do
    case JSON.decode(detail) do
      {:ok, %{"begin_by" => by}} when is_integer(by) -> by
      _other -> nil
    end
  end

  defp begin_by(_act), do: nil

  # The old program failed too: no process of it runs. Its row is left `stopped` with its
  # session id for a plain resume, and the act names both failures.
  defp down(s, row, why) do
    Logger.warning("mover: #{row.name} runs on no program: #{inspect(why)}")

    reason = turns(row, {:down, raw(row)["why"], why})

    with :ok <- settled(s, row, :failed, reason: reason),
         do: left_stopped(s, row, [row.move_from])
  end

  defp clear(s, row) do
    case Sessions.move_phase(s.sessions, row.name, nil) do
      {:ok, _} -> :ok
      {:refused, :no_move} -> :ok
      _ -> :again
    end
  end

  # `account` read usable now, and the app's launch of `want`, which must name what it starts.
  defp launch_for(s, row, account, want) do
    with {:ok, account} <- usable_now(s, account),
         {:ok, launch} <- app_launch(s, row, program: want),
         true <- started?(launch[:program], want) or {:refused, {:launch, :program_ignored}} do
      {:ok, account, Keyword.drop(launch, [:program, :options])}
    end
  end

  defp usable_now(s, account) do
    case s.usable.(account) do
      {:ok, a} -> {:ok, a}
      {:unknown, why} -> {:unknown, {:usable, why}}
      {_, why} -> {:refused, {:account, account, why}}
    end
  end

  defp started?(%{release: _, model: _} = named, want),
    do: Map.take(named, [:release, :model]) == Map.take(want, [:release, :model])

  defp started?(_named, _want), do: false

  # The same session id, with the caller deadline F-687 gives a move's resume.
  defp resume_with(s, row, account, launch) do
    opts = [timeout: s.resume_timeout, caller_deadline: s.clock.() + s.resume_timeout]
    Sessions.resume(s.sessions, row.name, account, session(row), launch, opts)
  end

  defp raw(row), do: (Agents.move(row) || %{})[:program] || %{}

  # The release and model always (an old one may be unread), and the effort when there is one.
  defp program(row, side) do
    p = raw(row)[side] || %{}
    program = %{release: p["release"], model: p["model"]}
    program = if p["effort"], do: Map.put(program, :effort, p["effort"]), else: program
    # The way back also gets the path the last start ran, nil when the row kept none.
    if side == "old", do: Map.put(program, :claude, p["claude"]), else: program
  end

  # Move.tla's Drain and Cleared, then StopAsked; each step names what holds it (F-690).
  defp drain(s, row) do
    cond do
      Agents.free?(row) ->
        copy(s, row)

      not Agents.running?(row) ->
        scope_left(s, row)

      true ->
        row = bounded(s, row)
        {row, held} = late(s, row, held(s, row, nil))

        cond do
          given_up?(s, row, held) ->
            give_up(s, row, timeout(s, :draining, held))

          # Clear once no row is sending and no call waited on; the stop reads the rest.
          not Enum.any?(held, &(&1["kind"] in ~w(sending call))) ->
            stop(s, phase(s, row, "stopping"))

          true ->
            waits(s, row, held)
        end
    end
  end

  # The stop asked, or asked again on a reader's cue or the Mover's own timer (`:retry`, taken
  # as evidence) while `Sessions`' row still runs. Once the
  # SIGTERM went and the process ends, the move goes on whatever the deadline.
  defp stopping(s, row, why) do
    cond do
      Agents.free?(row) ->
        copy(s, scope_empty(s, row))

      not Agents.running?(row) ->
        scope_left(s, row)

      true ->
        row = bounded(s, row)
        clear? = clear?(s, row)
        held = held(s, row, last_read(row))

        cond do
          past?(s, row) and not escalated?(row) ->
            give_up(s, row, timeout(s, :stopping, held))

          why == :evidence and clear? ->
            stop(s, row)

          # F-926: here the turn is the last stop's reading, which may be old. So it ends no move:
          # the timer at its bound asks the stop, whose reading does (`refused/3`).
          clear? ->
            {row, held} = late(s, row, held)
            timed(s, row, held)

          # F-827: the row runs in phase stopping, so the timer stands (StopAskedAgain), also
          # when `Sessions` wrote it back after a stop whose answer was lost.
          true ->
            refused(s, row, held)
        end
    end
  end

  # Done, the row is free. Any other answer decides nothing (F-827, `Move.tla`'s StopAskedAgain):
  # the row does. While `Sessions`' row still runs, no SIGTERM went or will go (a late read is
  # refused by the caller's deadline), so the row names the answer (F-690) and the stop is asked
  # again after a step, with no cue. A row stopping is `Sessions`' stop, never asked again.
  # F-849 (`Move.tla`'s StopDeclined): a drain may take long, so the app's check of the target is
  # asked again right before each stop; a no gives the move up, and the session runs on.
  defp stop(s, row) do
    case account_checked(s, row, row.move_to, :move, current(s, row)) do
      :ok -> stop_asked(s, row)
      {:refused, why} -> give_up(s, row, why)
    end
  end

  defp stop_asked(s, row) do
    case Sessions.stop(s.sessions, row.name, stop_options(s, :move)) do
      {:ok, _} ->
        :next

      answer ->
        Logger.debug("mover: the stop of #{row.name} answered #{inspect(answer)}")

        case Agents.get(s.agents, row.name) do
          nil ->
            :retry

          row ->
            if Agents.running?(row),
              do: refused(s, row, held(s, row, refusal(answer))),
              else: :next
        end
    end
  end

  # What holds the stop, just read: the move is given up when its time is over, else it waits.
  defp refused(s, row, held) do
    {row, held} = late(s, row, held)

    if given_up?(s, row, held),
      do: give_up(s, row, timeout(s, :stopping, held)),
      else: timed(s, row, held)
  end

  # F-1016: the stop is done but for its scope. The row names that as what holds the move, until the
  # scope is empty. `Recoveries` tells a person.
  defp scope_left(s, %{reason: "left"} = row),
    do: waits(s, row, [%{"kind" => "scope", "started_at" => row.deadline}], %{}, false)

  defp scope_left(_s, _row), do: :ok

  defp scope_empty(s, row) do
    if match?([%{"kind" => "scope"}], waits_of(row)["blockers"]) do
      waits(s, row, [], %{}, false)
      Map.put(row, :move_waits, JSON.encode!(Map.put(waits_of(row), "blockers", [])))
    else
      row
    end
  end

  defp refusal({:refused, why}), do: why
  defp refusal(unknown), do: unknown

  # F-827: the blockers go on the row, and the timer stands (`:retry`) unless one is a reader's
  # reading: a turn, a dialog, or a background command read by its status or its named group.
  # Each of those ends with a registry or stream cue, which is evidence, so the stop waits for
  # it. No blocker, a stop's refusal or unknown, an unread blocker, and a row sending or a call
  # (whose end is a mailbox cue, not evidence) keep the timer.
  defp timed(s, row, held) do
    case cuts(s, row, held) do
      {:goes_on, held, tried} ->
        :ok = waits(s, row, held, tried, false)
        :retry

      {:held, held, tried} ->
        :ok = waits(s, row, held, tried)
        if Enum.any?(held, &reading?/1), do: :ok, else: :retry
    end
  end

  # F-888: past the bound, the commands that only wait are ended. `:goes_on` when none is left, or
  # when one that is left is being ended by an earlier life of this step, or may be tried again. Both
  # last one step: the next one finds the command tried, and escalates.
  # The row says `cutting` only once a cut follows for sure. A step that ends no command would
  # else write the row each time, and its own cue would bring the next step at once.
  defp cuts(s, row, held) do
    tried = waits_of(row)["cuts"] || %{}
    tasks = Enum.map(held, & &1["task"])

    if s.cuts != nil and row.kind == "main" and held != [] and s.clock.() >= bound(row) and
         Enum.all?(held, &(&1["kind"] == "background")) and nil not in tasks and
         not Enum.any?(tasks, &Cuts.tried?(Map.get(tried, &1, []))) do
      key = "drain:#{row.name}:#{bound(row)}:cut:#{Enum.join(Enum.sort(tasks), ",")}"

      tell = fn text ->
        with {:ok, _} = stored <-
               Mailbox.notify(s.mailbox, row.name, text, key: key, kind: :notice, mode: :now) do
          :ok = waits(s, row, Enum.map(held, &Map.put(&1, "cut", "cutting")), %{}, false)
          stored
        end
      end

      {done, says} = Cuts.run(s.cuts, row.name, tasks, actor(s), tell)
      words = Map.new(says, fn {task, answer} -> {task, Cuts.word(answer)} end)
      going? = Enum.any?(says, &match?({_, {:refused, {:stop, _}}}, &1))
      left = Enum.reject(held, &(words[&1["task"]] == "ended"))
      now = if done == :cut, do: Map.new(words, fn {task, word} -> {task, [word]} end), else: %{}
      tried = Map.merge(tried, now, fn _task, before, word -> before ++ word end)
      again? = Enum.any?(left, &(now != %{} and not Cuts.tried?(tried[&1["task"]])))

      {if(left == [] or going? or again?, do: :goes_on, else: :held), said(left, words), tried}
    else
      {:held, said(held, Map.new(tried, fn {task, words} -> {task, List.last(words)} end)), tried}
    end
  end

  defp said(held, words) do
    for b <- held, do: if(word = words[b["task"]], do: Map.put(b, "cut", word), else: b)
  end

  defp reading?(%{"kind" => kind} = blocker) when kind in ~w(turn dialog background),
    do: not Map.has_key?(blocker, "unread")

  defp reading?(_blocker), do: false

  # F-690 (`Move.tla`'s DrainBoundPasses): a drain always has its deadline and its bound on the
  # row, so a restart reads both. A row with none, from an older life, is given them now.
  defp bounded(s, row) do
    deadline = row.move_deadline || s.clock.() + s.timeout
    waits = Map.put_new(waits_of(row), "bound", s.clock.() + s.drain)

    if row.move_deadline == nil or bound(row) == nil do
      Sessions.move_phase(s.sessions, row.name, row.move, deadline: deadline, waits: waits)
      wake(s, deadline)
      wake(s, waits["bound"])
    end

    %{row | move_deadline: deadline} |> Map.put(:move_waits, JSON.encode!(waits))
  end

  defp waits_of(row), do: (Agents.move(row) || %{})[:waits] || %{}

  defp bound(row), do: waits_of(row)["bound"]

  # The stop's last refusal, kept on the row, so a step on a cue that asks no stop still names
  # the turn, the dialog or the command it found.
  defp last_read(row) do
    blockers = List.wrap(waits_of(row)["blockers"])

    case Enum.find(blockers, &(&1["kind"] in ~w(turn dialog draft stop))) do
      %{"kind" => "dialog"} -> {:not_idle, "waiting"}
      %{"kind" => "draft", "refused" => refused} -> {:draft, refused}
      %{"kind" => "stop", "refused" => refused} -> {:stop, refused}
      %{"kind" => "stop", "unknown" => why} -> {:unknown, why}
      %{"status" => status} -> {:not_idle, status}
      nil -> if Enum.any?(blockers, &unnamed?/1), do: {:not_idle, "shell"}
    end
  end

  # The idle read said that a command runs, and nothing names it (`background/3`). Only that reading
  # knows of it, so a step that asks no stop would else take it off the row (F-954).
  defp unnamed?(blocker),
    do: blocker["kind"] == "background" and not Map.has_key?(blocker, "command")

  # What holds the drain now, each a map with its `kind` (F-690): the rows `sending` and the
  # calls waited on, the session's background commands by its process's groups, and what the
  # stop's idle read refused (`refusal`): `shell` a background command, `waiting` a dialog,
  # any other status the turn.
  defp held(s, row, refusal) do
    sending =
      case Mailbox.open_to(s.mailbox, row.name, status: :sending) do
        {:ok, []} -> []
        {:ok, ids} -> [%{"kind" => "sending", "ids" => ids, "rows" => sending(s, row, ids)}]
        other -> [%{"kind" => "sending", "unread" => code(other)}]
      end

    calls =
      case Mailbox.awaited(s.mailbox, row.name) do
        {:ok, []} -> []
        {:ok, keys} -> [%{"kind" => "call", "keys" => Enum.sort(keys)}]
        other -> [%{"kind" => "call", "unread" => code(other)}]
      end

    sending ++ calls ++ background(s, row, refusal) ++ turn(row, refusal)
  end

  # The rows going in, without their text (F-798). One settled between the two reads is named by
  # its id alone.
  defp sending(s, row, ids) do
    rows =
      case Mailbox.pending(s.mailbox, row.name) do
        {:ok, rows} -> Map.new(rows, &{&1.id, &1})
        _unread -> %{}
      end

    for id <- ids do
      for key <- [:from, :kind, :via, :sent_at],
          value = rows[id][key],
          into: %{"id" => id},
          do: {to_string(key), value}
    end
  end

  # A panel shows it, so it is one short word: the reason's own name, without what it carries.
  defp code({outcome, why}) when outcome in [:refused, :unknown], do: code(why)
  defp code(why) when is_atom(why) and why != nil, do: Atom.to_string(why)
  defp code(why) when is_binary(why), do: why
  defp code(why) when is_tuple(why) and is_atom(elem(why, 0)), do: Atom.to_string(elem(why, 0))
  defp code(_why), do: "unknown"

  defp background(s, row, refusal) do
    groups = if s.groups, do: s.groups.(%{pid: row.pid, start: row.proc_start})
    rows = if s.commands, do: s.commands.(row.name)
    unread = if match?({:ok, _}, groups), do: "not_found", else: code(groups)
    shell? = match?({:not_idle, "shell"}, refusal)

    # A delegate's report is taken from a turn that ends, so no wait is held for it.
    never = if s.cuts && row.kind != "main", do: %{"cut" => "not_main"}, else: %{}

    case Enum.map(Background.blockers(groups, rows, unread, shell?), &Map.merge(&1, never)) do
      # The idle read says a background command runs, and nothing names it.
      [] when shell? -> [%{"kind" => "background", "unread" => unread}]
      blockers -> blockers
    end
  end

  defp turn(%{status: "dialog"} = row, _refusal),
    do: [%{"kind" => "dialog", "status" => row.dialog}]

  defp turn(_row, {:not_idle, "waiting"}), do: [%{"kind" => "dialog", "status" => "waiting"}]
  defp turn(_row, {:not_idle, "shell"}), do: []
  defp turn(_row, {:not_idle, status}), do: [%{"kind" => "turn", "status" => status}]
  defp turn(_row, nil), do: []
  # A draft in the input box: its own kind, so a reader need not parse the refusal's text.
  defp turn(_row, {:box, _} = box), do: [%{"kind" => "draft", "refused" => inspect(box)}]
  defp turn(_row, {:draft, refused}), do: [%{"kind" => "draft", "refused" => refused}]
  # F-788: any other refusal of the stop is named too, not only logged.
  defp turn(_row, {:stop, refused}), do: [%{"kind" => "stop", "refused" => refused}]
  # F-827: a stop that answered unknown is named by its reason's code, such as `store_busy`.
  defp turn(_row, {:unknown, why}), do: [%{"kind" => "stop", "unknown" => code(why)}]
  defp turn(_row, refusal), do: [%{"kind" => "stop", "refused" => inspect(refusal)}]

  # Past the move's deadline the move is given up, unless it escalated. Then it waits for the
  # agent's own background commands with no bound: the agent and the operator were told. A turn
  # that holds it has a bound of its own (F-926, `Mover.LateTurn`).
  defp given_up?(s, row, held) do
    if escalated?(row),
      do: LateTurn.over?(waits_of(row), held, s.clock.()),
      else: past?(s, row)
  end

  defp escalated?(row), do: is_integer(waits_of(row)["escalated"])

  # F-926 (`Move.tla`'s TurnBound, TurnBoundEnds): past the deadline of an escalated move, the
  # bound of the turn that holds it goes on the row, with the turn's name, and off it once no
  # turn does. The row is written only when that changes.
  defp late(s, row, held) do
    if past?(s, row) and escalated?(row) do
      old = waits_of(row)
      turn = if LateTurn.holds?(held), do: turn_name(s, row)
      {waits, held} = LateTurn.step(old, held, turn, s.clock.(), s.late_turn)

      if waits != old do
        waits = Map.put(waits, "blockers", held)
        Sessions.move_phase(s.sessions, row.name, row.move, waits: waits)
        if waits["late"], do: wake(s, waits["late"]["until"])
        {Map.put(row, :move_waits, JSON.encode!(waits)), held}
      else
        {row, held}
      end
    else
      {row, held}
    end
  end

  # The turn's name: the last reply that ended a turn before it, as the session's transcript has
  # it now. The turn after it has another, though its opener is no prompt but a command's end.
  # Nil when not read. A turn cut or failed leaves no reply, so the next one has its name.
  defp turn_name(%{transcripts: nil}, _row), do: nil

  defp turn_name(s, %{account: account, session_id: sid} = row) when is_binary(sid) do
    with {:ok, dir} <- Accounts.config_dir(s.accounts, account),
         {:ok, path} <- Transcripts.path(dir, row.cwd, sid),
         read = [{account, sid, path}],
         {:ok, %{failed: []}} <- Transcripts.read(s.transcripts, read, timeout: @turn_read),
         {:ok, tr} <- Transcripts.session(s.transcripts, account, sid, timeout: @turn_read) do
      if tr.last_reply, do: tr.last_reply.uuid, else: "first"
    else
      unread ->
        Logger.debug("mover: the turn of #{row.name} has no name: #{inspect(unread)}")
        nil
    end
  end

  defp turn_name(_s, _row), do: nil

  # A move given up names what still held it, so the act says why, not only that time ran out:
  # the blockers as the row had them, so a reader decodes them and reads no text (F-798), and how
  # long a late turn held it (F-926).
  defp timeout(_s, phase, []), do: {:timeout, phase}
  defp timeout(s, phase, held), do: {:timeout, phase, LateTurn.held_for(held, s.clock.())}

  # The blockers written on the row when they changed, and past the bound the one escalation.
  defp waits(s, row, held, tried \\ %{}, told? \\ true) do
    waits = waits_of(row)
    now = s.clock.()
    escalate? = told? and held != [] and now >= waits["bound"] and waits["escalated"] == nil
    new = Map.put(waits, "blockers", held)
    new = if tried != %{}, do: Map.put(new, "cuts", tried), else: new
    new = if escalate?, do: Map.merge(new, escalate(s, row, held, now)), else: new

    if new != waits,
      do: Sessions.move_phase(s.sessions, row.name, row.move, waits: new)

    :ok
  end

  # F-690 (`Move.tla`'s Escalates): once per move, the agent told what holds its move and asked
  # to end or detach it, and the operator's `drain_blocked` naming the same. It ends nothing.
  defp escalate(s, row, held, now) do
    names = Enum.map_join(held, "; ", &name(&1, now))

    text =
      "This session is moving to another Claude account, and the move has waited past its " <>
        "bound for: #{names}. The framework ends no command that works. End or detach each " <>
        "background command (run a server outside this session), or ask the operator to cancel " <>
        "the move."

    key = "drain:#{row.name}:#{bound(row)}"

    told =
      case Mailbox.notify(s.mailbox, row.name, text, key: key, kind: :notice, mode: :now) do
        {:ok, _} -> "agent"
        other -> inspect(other)
      end

    recorded =
      if s.watch do
        symptom = %{
          kind: "drain_blocked",
          target: row.name,
          state: key,
          source: actor(s),
          since: now,
          evidence: %{blockers: held, to: row.move_to}
        }

        case Watch.record(s.watch, symptom) do
          {:ok, _} -> "drain_blocked"
          other -> inspect(other)
        end
      end

    Logger.warning("mover: the move of #{row.name} waits past its bound: #{names}")
    %{"escalated" => now, "told" => told, "recorded" => recorded}
  end

  # A blocker as one line a person or an agent reads.
  defp name(%{"kind" => "background", "command" => command} = b, now) do
    task = if b["task"], do: " #{b["task"]}", else: ""
    pid = if b["pid"], do: " pid #{b["pid"]}", else: ""
    ran = if is_integer(b["started_at"]), do: ", running #{age(now - b["started_at"])}", else: ""
    owner = if b["owner"], do: ", of subagent #{b["owner"]}", else: ""
    "background command#{task}#{pid} `#{command}`#{ran}#{owner}"
  end

  defp name(%{"kind" => "background"}, _now), do: "a background command"
  defp name(%{"kind" => "turn", "status" => st}, _now), do: "the turn (#{st})"
  defp name(%{"kind" => "dialog", "status" => st}, _now), do: "an open dialog (#{st})"
  defp name(%{"kind" => "sending"} = b, _now), do: "rows being delivered #{inspect(b["ids"])}"
  defp name(%{"kind" => "call"} = b, _now), do: "run_delegate calls #{inspect(b["keys"])}"

  defp name(%{"kind" => "stop", "unknown" => why}, _now), do: "the stop's unknown answer (#{why})"

  defp name(%{"kind" => kind} = b, _now) when kind in ~w(draft stop),
    do: "the stop's last refusal #{b["refused"]}"

  @doc """
  An age in ms as its two largest units, as the drain names a blocker's run time.

      iex> CodingAgentFramework.Mover.age(93_784_000)
      "1d 2h"
      iex> CodingAgentFramework.Mover.age(45_000)
      "45s"
  """
  @spec age(integer) :: String.t()
  def age(ms) do
    s = div(max(ms, 0), 1000)
    units = [{"d", div(s, 86_400)}, {"h", rem(div(s, 3600), 24)}, {"m", rem(div(s, 60), 60)}]
    parts = for({u, n} <- units ++ [{"s", rem(s, 60)}], n > 0, do: "#{n}#{u}")
    if parts == [], do: "0s", else: parts |> Enum.take(2) |> Enum.join(" ")
  end

  # F-690: a `drain_blocked` passes once its move left the drain, by any way.
  defp passed(%{watch: nil}), do: :ok

  defp passed(s) do
    open =
      for r <- moving(s),
          r.move in ~w(draining stopping),
          is_integer(waits_of(r)["escalated"]),
          do: "drain:#{r.name}:#{bound(r)}"

    Watch.pass(s.watch, {actor(s), "drain_blocked"}, %{targets: [], states: open})
  end

  # Copied: the old process is gone, so its transcript is final.
  defp copy(s, row) do
    row =
      if row.move == "copying" do
        row
      else
        late_turns(s, row)
        row = phase(s, row, "copying")
        passed(s)
        row
      end

    case copied(s, row) do
      :ok -> resuming_phase(s, row, [])
      {:refused, why} -> back(s, row, {:copy, why})
    end
  end

  # F-926: a move that went on says on its act how long the turns past its deadline took, so the
  # bound can be set by what they need.
  defp late_turns(s, %{move_act: act} = row) when is_integer(act) do
    case LateTurn.ended(waits_of(row), s.clock.()) do
      %{"late_turns" => turns} -> Acts.note(s.acts, act, :late_turns, turns)
      _none -> :ok
    end
  end

  defp late_turns(_s, _row), do: :ok

  # Resumed, or waiting for `Sessions` to settle a resume it answered unknown. A row that runs
  # is adopted on whatever account it runs (F-829, `Move.tla`'s LateUp), whether or not this
  # process saw the resume's answer: a start an earlier resume left may come up after a way
  # back. A row that still starts (`starting`, or standing at a `dialog`) is waited on up to
  # the resume's deadline, then the move ends standing (`Move.tla`'s StartBound).
  defp resuming(s, row) do
    cond do
      Agents.running?(row) -> adopted(s, row)
      Agents.free?(row) -> resume(s, row)
      past?(s, row) and row.status in ~w(starting dialog) -> standing(s, row)
      true -> :ok
    end
  end

  # F-829: the act says where the session runs. On the move's account it is moved (`done/2`).
  # At home before a way back the act settles `failed`, the session back, never moved. On
  # another account after a way back (the old target, where an earlier start came up) the way
  # back's act was settled `failed` already, so a second act records it moved there, naming the
  # account; its state is the way back's deadline, so the record is made once.
  defp adopted(s, row) do
    cond do
      row.account == row.move_to ->
        done(s, row)

      row.account == row.move_from ->
        why = {:resume, {:running_on, row.account}}
        Logger.warning("mover: #{row.name} came up back on #{row.account}")

        with :ok <- settled(s, row, :failed, reason: why, answer: row.move_to),
             do: cleared(s, row)

      # A third account, before any way back: the act is still open, and the session is away.
      row.move_to != row.move_from ->
        with :ok <- settled(s, row, :verified, acted: true, answer: row.account),
             do: cleared(s, row)

      true ->
        Logger.warning("mover: #{row.name} came up on #{row.account} after its way back")
        state = "move:#{row.name}:#{row.move_deadline}:on"
        detail = %{account: row.account, after: "way_back"}

        case Acts.record(s.acts, actor(s), row.name, :move, :verified, [detail: detail],
               state: state
             ) do
          {:unknown, _} -> :again
          _recorded -> cleared(s, row)
        end
    end
  end

  # F-829 (`Move.tla`'s StartBound, MoveEndsKnown, OneStartAtATime): the resume's deadline
  # passed while the row still starts, as a start standing at a dialog may for ever. The move
  # ends: its act fails, naming the row's status, its account and its dialog; its parent is
  # told the same; the row's move is cleared, so it can be stopped, resumed or moved again. The
  # Mover starts nothing over the start that stands, which is a person's to answer.
  defp standing(s, row) do
    why = {:standing, standing_detail(row)}
    Logger.warning("mover: #{row.name} stands at #{row.status} on #{row.account}: move ended")
    told = tell_standing(s, row, why)

    settle =
      if row.move_to != row.move_from,
        do: settled(s, row, :failed, reason: why, answer: row.move_to, detail: %{told: told}),
        else: record_standing(s, row, why, told)

    with :ok <- settle, do: cleared(s, row)
  end

  # The prompt's id as the inbox names a startup dialog: by the row's name, its start (or its
  # read, for a kind a start may show several of) and its kind.
  defp standing_detail(row) do
    dialog =
      case Agents.dialog(row) do
        %{kind: kind, at: at} -> "dialog:#{row.name}:#{at}:#{kind}"
        %{kind: kind} -> "dialog:#{row.name}:#{row.started_at}:#{kind}"
        nil -> nil
      end

    %{status: row.status, account: row.account, dialog: dialog}
  end

  # After a way back its act is settled already: the end is a record of its own, made once.
  defp record_standing(s, row, why, told) do
    state = "move:#{row.name}:#{row.move_deadline}:standing"

    case Acts.record(
           s.acts,
           actor(s),
           row.name,
           :move,
           :failed,
           [reason: why, detail: %{told: told}],
           state: state
         ) do
      {:unknown, _} -> :again
      _recorded -> :ok
    end
  end

  defp tell_standing(s, %{kind: "delegate", parent: parent} = row, {:standing, d})
       when is_binary(parent) do
    at = if d.dialog, do: " at its dialog #{d.dialog}", else: ""

    text =
      "Delegate #{row.name} did not come up: its start on #{d.account} is #{d.status}#{at}. " <>
        "Its move from #{row.move_from} ended, and nothing else was started. " <>
        "Answer the dialog, or stop it and resume it."

    key = "move:standing:#{row.name}:#{row.move_deadline}"

    case Mailbox.notify(s.mailbox, parent, text, key: key, kind: :notice, mode: :next_turn) do
      {:ok, _} -> parent
      {_, reason} -> {:not_told, parent, reason}
    end
  end

  defp tell_standing(_s, _row, _why), do: :ledger

  # The phase `resuming` with the resume's own deadline (F-211), then the resume. The deadline
  # goes in `move_deadline`, which the drain and the stop read only before the copy. It is
  # written at the copy and again at a way back (F-581), and a restart reads it from the row.
  defp resuming_phase(s, row, fields) do
    deadline = s.clock.() + s.resume_wait

    case Sessions.move_phase(s.sessions, row.name, "resuming", fields ++ [deadline: deadline]) do
      {:ok, _} ->
        wake(s, deadline)
        resume(s, Agents.get(s.agents, row.name))

      _ ->
        :again
    end
  end

  # F-210 (F-209's new-1; `Move.tla`'s TargetTaken, MoveBack and Stranded): the account is read
  # by `usable:` again at the resume, not only at the pick, since a drain and its stop may take
  # the move's whole timeout and the app may flag the account meanwhile. Refused, the move goes
  # back (`answered/4`): to its own account, read the same way, and with that refused too the
  # row is left down with the reason.
  defp resume(s, row) do
    case s.usable.(row.move_to) do
      {:ok, account} -> resume_on(s, row, account)
      {:unknown, why} -> unanswered(s, row, {:usable, why})
      refused -> answered(s, row, :resume, refused)
    end
  end

  # F-211, F-212 (`Move.tla`'s ResumeWaitEnds, ResumeRefused, ResumeEnds): every unknown of the
  # resume, `usable:`'s or its launch's, decides nothing, so it is asked again at the next step
  # or cue, up to the resume's deadline; past it, it is taken as a refusal that names it: back to
  # the own account, or the row left down. A row still `sending` is not taken so: `Mailbox`
  # settles it once the row is free, and the row is not left down while it is in flight
  # (`Move.tla`'s Stranded).
  defp unanswered(s, row, why) do
    if past?(s, row) and not match?({:sending, _}, why) do
      answered(s, row, :resume, {:refused, {:unknown_past_deadline, why}})
    else
      waits_on(s, row, why)
      Logger.debug("mover: no resume of #{row.name} on #{row.move_to} yet: #{inspect(why)}")
      :again
    end
  end

  # F-589: while the resume waits out a loaded scope, its act names the unit in its detail
  # (`waits_on`), so a reader sees what the move waits on. Any other answer of the resume
  # clears it, before the act settles. It records the wait and decides nothing.
  defp waits_on(s, %{move_act: act}, why) when is_integer(act) do
    wait =
      case why do
        {:scope_loaded, unit} -> %{scope_loaded: unit}
        _other -> nil
      end

    Acts.note(s.acts, act, :waits_on, wait)
  end

  defp waits_on(_s, _row, _why), do: :ok

  # `why` is the step's on the timer: a stop asked again (`:retry`, F-827) is taken as evidence,
  # so `stopping/3` asks it with no reader's cue.
  defp ask_again(s, name, why) do
    if Map.has_key?(s.asks, name),
      do: s,
      else: put_in(s.asks[name], Process.send_after(self(), {:ask, name, why}, @step))
  end

  defp resume_on(s, row, account) do
    with {:ok, launch} <- app_launch(s, row),
         {:ok, launched} <- launch_first(s, row) do
      launch = Keyword.delete(launch, :options)

      launch =
        cond do
          launched == nil -> launch
          Agents.headless?(row) -> launch ++ [first: Map.take(launched, [:uuid, :text])]
          true -> launch ++ [prompt: launched.text]
        end

      # F-687 (`Move.tla`'s NoSecondLaunch): the call carries its deadline, so a call `Sessions`
      # takes after it starts nothing. Once its unknown comes, the deadline has passed: a row
      # read free then stays free, and a row `Sessions` wrote is waited for and adopted.
      opts = [timeout: s.resume_timeout, caller_deadline: s.clock.() + s.resume_timeout]
      answer = Sessions.resume(s.sessions, row.name, account, session(row), launch, opts)

      if launched, do: Mailbox.launched(s.mailbox, launched.id, answer)
      answered(s, Agents.get(s.agents, row.name), :resume, answer)
    else
      # Not known yet (a part the launch needs has not started, a row to the session is still
      # in flight, the first line not stored): asked again, up to the resume's deadline.
      {:unknown, why} -> unanswered(s, row, why)
      refused -> answered(s, row, :resume, refused)
    end
  end

  # The app's `launch:`, its unknown named as its own.
  defp app_launch(s, row, opts \\ []) do
    case s.launch.(row, [timeout: s.launch_timeout] ++ opts) do
      {:unknown, why} -> {:unknown, {:app_launch, why}}
      answer -> answer
    end
  end

  # The first row due to an interactive session goes in as its resume's prompt (F-142, item 3):
  # the resumed process has no waiter until a turn of it ends, and the `Inlet` types no long
  # row, so a report would otherwise wait for a person's prompt. A headless session's first row
  # goes by its stream as the line the resume writes right after the hold, as `Delegates`' does
  # (F-152: Claude Code headless writes its init only after it read a line; F-191, the word to go
  # on of a limited delegate). A row still `sending` (a launch a restart cut, say) settles first.
  # A headless session with nothing due gets the move's own word first (F-193, `Move.tla`'s
  # OwnWord), so its resume always has a first line.
  defp launch_first(s, row) do
    via = if Agents.headless?(row), do: :stream, else: :launch

    case marked(s, row, via) do
      {:ok, :none} when via == :stream ->
        with :ok <- own_word(s, row) do
          case marked(s, row, via) do
            {:ok, :none} -> {:unknown, :no_first_line}
            marked -> marked
          end
        end

      {:ok, :none} ->
        {:ok, nil}

      marked ->
        marked
    end
  end

  defp marked(s, row, via) do
    deadline = s.clock.() + s.resume_timeout + @step

    case Mailbox.launch(s.mailbox, row.name, deadline, via: via) do
      {:ok, %{id: _, text: _} = launched} ->
        {:ok, launched}

      {:ok, :none} ->
        {:ok, :none}

      {:refused, :no_transcripts} ->
        {:ok, nil}

      {:refused, {:sending, ids}} ->
        {:unknown, {:sending, ids}}

      # F-284: the call gave up, and Mailbox may make the mark after all; this resume makes
      # nothing, so the mark is undone (Mailbox takes this call after that one), and the next
      # try finds the row due, not sending.
      {:unknown, why} ->
        Mailbox.launch_lost(s.mailbox, row.name, deadline)
        {:unknown, {:launch, why}}

      {_, why} ->
        {:unknown, {:launch, why}}
    end
  end

  # A notice no turn answers, under the key of its resume deadline: one per resume, the target's
  # and the way back's (F-581). A word is stored only when no row is due or in flight, so a
  # word the target's resume did not deliver is due again and the way back carries it.
  defp own_word(s, row) do
    key = "move:#{row.name}:#{row.move_deadline}"

    case Mailbox.notify(s.mailbox, row.name, @moved, key: key, kind: :notice, mode: :next_turn) do
      {:ok, _} -> :ok
      {_, why} -> {:unknown, {:word, why}}
    end
  end

  defp answered(_s, nil, _kind, _answer), do: :ok

  # F-573: the name's last scope is still loaded, a process of the ended one still in it. It is
  # waited out as the launch's unknown is, up to the resume's deadline, never taken as the other
  # account's refusal.
  defp answered(s, row, :resume, {:refused, {:scope_loaded, _} = why}),
    do: unanswered(s, row, why)

  defp answered(s, row, :resume, answer) do
    waits_on(s, row, nil)
    resumed(s, row, answer)
  end

  defp resumed(s, row, {:ok, _}), do: done(s, row)

  defp resumed(s, %{move_to: to, move_from: to} = row, {:refused, why}) do
    if Agents.limit(row), do: left_gone(s, row, {:resume, why}), else: stranded(s, row, why)
  end

  # F-829 (`Move.tla`'s NotStarting): `{:exists, status}` while the row still starts is no
  # refusal of the account. That start is waited on, up to the resume's deadline.
  defp resumed(s, row, {:refused, {:exists, _}} = answer) do
    if Agents.free?(row), do: back(s, row, {:resume, elem(answer, 1)}), else: resuming(s, row)
  end

  defp resumed(s, row, {:refused, why}), do: back(s, row, {:resume, why})

  # F-581: `Sessions` answered unknown and the row is free, so no process of it runs there. That
  # is an unknown of the resume like the launch's: asked again up to the deadline, then a
  # refusal. A row not free yet is `Sessions`' to settle; its cue brings the next step.
  defp resumed(s, row, {:unknown, why}) do
    if Agents.free?(row), do: unanswered(s, row, {:resume, why}), else: :next
  end

  # The move is done: its act settled first, so a restart before the row is cleared finds the
  # row on the new account and only clears it. A move phase that could not be cleared is cleared
  # at the next ask, since `Mailbox` holds every row to it while it stays (F-573). A resume that
  # ran before a restart reached `answered/4` may leave a wait on the act, cleared here first. A
  # way back's act was settled `failed` as it went back (F-581).
  defp done(s, row) do
    waits_on(s, row, nil)

    # A settle that answers unknown keeps the row, so the sweep never reads the move as one
    # that did not begin; the next step settles it again.
    verified =
      if row.move_to != row.move_from,
        do: settled(s, row, :verified, acted: true),
        else: :ok

    with :ok <- verified, do: cleared(s, row)
  end

  defp cleared(s, row) do
    left_limit(s, row)

    case Sessions.move_phase(s.sessions, row.name, nil) do
      {:ok, _} -> :ok
      {:refused, :no_move} -> :ok
      _ -> :again
    end
  end

  # F-573 (`Limit.tla`'s Foreign): a usage limit read on another account than the one the row
  # now runs on is that account's, not the row's. It is cleared as the move ends, its counts
  # kept, as `Limits` would at its next check.
  defp left_limit(s, row) do
    field = Limit.of(row)

    if is_integer(field["until"]) and field["read_on"] != row.account do
      Sessions.put_limit(s.sessions, row.name, Limit.cleared(field),
        from: Limit.step(Agents.limit(row))
      )
    end
  end

  # Given up before the SIGTERM: the session runs on on its own account.
  defp give_up(s, row, why) do
    with :ok <- settled(s, row, :failed, reason: why) do
      Sessions.move_phase(s.sessions, row.name, nil)
      passed(s)
      :ok
    end
  end

  # The other account refused the copy or the resume: the act failed, and the session goes back
  # to its own account, where its transcript is. An agent at a usage limit does not (F-191,
  # `Move.tla`'s Back): its own account is at the limit, so its process stays gone and its row
  # free, and the limit's healer, which reads the act, asks a person.
  defp back(s, row, why) do
    if Agents.limit(row), do: left_gone(s, row, why), else: go_back(s, row, why)
  end

  defp left_gone(s, row, why) do
    Logger.warning("mover: #{row.name} stays gone at its usage limit: #{inspect(why)}")
    with :ok <- settled(s, row, :failed, reason: why), do: left_stopped(s, row, [row.move_from])
  end

  # F-581 (`Move.tla`'s MoveBack): the act settles `failed` with the reason, its `answer` the
  # account that refused it, and stays on the row, so a way back that fails too can name both.
  # The way back writes a deadline of its own: the target's may have passed, and its first
  # unknown would then leave the row down at once. A settle that answers unknown goes no further:
  # the way back's end does not settle the act again, so it would be left open, its reason and
  # the refusing account lost. The step is asked again from the row.
  defp go_back(s, row, why) do
    Logger.warning("mover: #{row.name} goes back to #{row.move_from}: #{inspect(why)}")

    with :ok <- settled(s, row, :failed, reason: why, answer: row.move_to),
         do: resuming_phase(s, row, to: row.move_from)
  end

  # Its own account refused it too: no process of it runs. The fault ledger shows it, with
  # whom the move told (`Move.tla`'s MoveEndsKnown).
  defp stranded(s, row, why) do
    Logger.warning("mover: #{row.name} runs on no account: #{inspect(why)}")
    told = tell(s, row, why)
    detail = %{told: told}

    Acts.record(s.acts, actor(s), row.name, :move, :failed,
      reason: {:stranded, why},
      detail: detail
    )

    # The own account first, when its transcript is there; the target only when the move failed
    # at its resume, since only then was the copy there checked.
    {target, first} = first_failure(s, row)
    copied? = is_binary(first) and String.starts_with?(first, ~s(["resume"))
    left_stopped(s, row, if(copied?, do: [row.move_from, target], else: [row.move_from]))
  end

  # F-692 (`Move.tla`'s Stranded and Back, MoveLeavesResumable): a move that ends with no process
  # leaves its row `stopped` with its session id, on the first of `accounts` that has its
  # transcript, so the operator's resume, or the limit's healer's move, takes it up there. A
  # refused resume wrote the row with its `session_id` empty and the id in `resume` only.
  defp left_stopped(s, row, accounts) do
    id = session(row)

    at =
      Enum.find(Enum.uniq(accounts), fn a ->
        with true <- is_binary(a) and is_binary(id),
             {:ok, dir} <- Accounts.config_dir(s.accounts, a),
             do: Transcripts.present?(dir, row.cwd, id)
      end)

    fields = if at, do: [left: %{account: at, session_id: id}], else: []
    if at == nil, do: Logger.warning("mover: no transcript of #{row.name} found to resume")
    Sessions.move_phase(s.sessions, row.name, nil, fields)
    :ok
  end

  # The session id the row keeps: its `session_id`, or once a refused resume wrote the row,
  # the id that resume was given (its `resume` column). Taking `session_id` alone, a resume
  # asked again after a refusal went out with none, and `Sessions` read it as a new start.
  defp session(%{session_id: id}) when is_binary(id), do: id
  defp session(row), do: Map.get(row, :resume)

  # A delegate's parent gets a notice that names the agent, both accounts and both reasons, once
  # per way back (its deadline is in the key). A main session's operator gets no message
  # (`Mailbox` delivers none to the operator): the fault ledger's row is its word.
  defp tell(s, %{kind: "delegate", parent: parent} = row, why) when is_binary(parent) do
    {to, first} = first_failure(s, row)

    text =
      "Delegate #{row.name} runs on no account. Its move from #{row.move_from} to #{to} " <>
        "failed: #{first}. Its resume back on #{row.move_from} failed too: " <>
        "#{Store.text(why)}. Its conversation is on #{row.move_from}."

    key = "move:stranded:#{row.name}:#{row.move_deadline}"

    case Mailbox.notify(s.mailbox, parent, text, key: key, kind: :notice, mode: :next_turn) do
      {:ok, _} -> parent
      {_, reason} -> {:not_told, parent, reason}
    end
  end

  defp tell(_s, _row, _why), do: :ledger

  # The account the move was refused on and why, from the act the way back settled.
  defp first_failure(s, row) do
    case row.move_act && Acts.get(s.acts, row.move_act) do
      {:ok, %{answer: to, reason: reason}} when is_binary(to) -> {to, reason}
      _ -> {"another account", "unread"}
    end
  end

  defp actor(s), do: "mover:" <> s.host

  defp phase(s, row, phase) do
    case Sessions.move_phase(s.sessions, row.name, phase) do
      {:ok, _} -> %{row | move: phase}
      _ -> row
    end
  end

  defp clear?(s, row) do
    Mailbox.open_to(s.mailbox, row.name, status: :sending) == {:ok, []} and
      Mailbox.awaited(s.mailbox, row.name) == {:ok, []}
  end

  defp past?(s, row), do: is_integer(row.move_deadline) and s.clock.() >= row.move_deadline

  defp async(s, row, kind, fun) do
    task = Task.async(fun)
    put_in(s.calls[row.name], %{ref: task.ref, kind: kind})
  end

  # Sent to the Mover's own process from a step's task too.
  defp wake(s, at), do: Process.send_after(s.mover, :deadline, max(at - s.clock.(), 0) + 1)

  # The conversation, from the account the move leaves to the one it goes to
  # (`Transcripts.Copy`, which `Mains` copies a resume's with too).
  defp copied(s, row) do
    with {:ok, from} <- Accounts.config_dir(s.accounts, row.move_from),
         {:ok, to} <- Accounts.config_dir(s.accounts, row.move_to),
         true <- is_binary(row.session_id) or {:refused, :no_session_id},
         do: Transcripts.Copy.copy(from, to, row.cwd, row.session_id)
  end
end
