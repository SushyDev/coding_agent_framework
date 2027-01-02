-------------------------------- MODULE Move --------------------------------
(***************************************************************************)
(* A main session moving from one Claude account to another: the drain,   *)
(* the wait for its background commands, its end by SIGTERM once an idle  *)
(* read finds its turn ended, the exit of its process, the copy of its    *)
(* transcript, the resume on the other account, and the old process's     *)
(* SessionEnd arriving late. Rows to the session (a delegate's report, a  *)
(* message) are Delivery.tla's: due while no process of the session runs, *)
(* never marked for a row that is stopping, delivered once, to the        *)
(* process that runs, and settled against the transcript of the account   *)
(* the session's row names, which after the move is the copy. The         *)
(* framework restarts at any step.                                        *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework (Mover is built, F-133;   *)
(* the idle read of background commands and the resume's launch, F-142;   *)
(* a limited agent's move, F-191, with Limits, the healer that asks it;   *)
(* a headless resume's own word, F-193; a resume's account and the app's  *)
(* flag, F-209; a move's resume reads the flag again, F-210; the           *)
(* resume's own deadline, F-211, which bounds its launch too, F-212; the  *)
(* way back's own deadline and the parent told when it fails, F-581; the  *)
(* drain's bound, its blocker named and escalated once, F-690; a          *)
(* handover's refresh on the same account, and its switch to another     *)
(* account, F-788; a stop with no answer asked again by the Mover's own  *)
(* timer, and a stop read after its caller gave up refused, F-827; a     *)
(* start checked against its caller's deadline again before its row, one *)
(* adopted on either account, and one that stands bounded, F-829; the      *)
(* app's account check, asked before each stop, F-849):                    *)
(*   Usage    each account's allowance: below 90 %, at 90 % (drain), at    *)
(*            the limit;                                                   *)
(*   Mover    drains the session, asks Sessions to stop it, waits for the  *)
(*            exit, copies the transcript, and resumes it on the other     *)
(*            account, the first due row as the resume's prompt (launch);  *)
(*            its phase is a row, so a restart goes on from it. The       *)
(*            resume reads the app's flag on the target again (F-210):    *)
(*            flagged since the pick, the move goes back to its own       *)
(*            account (MoveBack), and with that one flagged too the row   *)
(*            is left down with the reason (Stranded); a limited one's    *)
(*            is Back. With Unsure the check may answer unknown (F-211):   *)
(*            it waits, asked again, until the resume's deadline           *)
(*            (`resume_wait:`) has passed, then takes the unknown as a     *)
(*            refusal: MoveBack or Stranded (ResumeEnds). The way back     *)
(*            writes a deadline of its own (F-581), so an unknown there    *)
(*            waits as long as the target's did. Stranded tells the        *)
(*            parent, naming both accounts' reasons (`told`); a main       *)
(*            session's word is the fault ledger's row (left abstract).    *)
(*            The resume's launch may answer                               *)
(*            unknown too (F-212: the app's `launch:`, Mailbox.launch, the *)
(*            own word): it marks no row and resumes nothing, and past the *)
(*            same deadline it is a refusal as the check's is. Other       *)
(*            refusals of a resume are left abstract;                      *)
(*   Sessions the session's row: its process and account, stopping while  *)
(*            the stop runs; the stop (the row says stopping, an idle read *)
(*            in memory, then the SIGTERM by pid and start time); and the  *)
(*            SessionEnd hook, which ends the row only when it names the   *)
(*            row's current process. The idle read is the session file's  *)
(*            status, which says `idle` only once the turn and every       *)
(*            background command of it have ended (`shell` while one runs, *)
(*            Claude Code 2.1.322), so the read waits for `bg`;            *)
(*   Mailbox  rows to the session, by the waiter, the typed write or the   *)
(*            launch (Delivery.tla, instanced as D). Any row may be long   *)
(*            (a report): it is typed as a pointer to its file. A waiter   *)
(*            connects only once a turn of the current process has ended   *)
(*            (`turned`);                                                  *)
(*   Mains    with Resumes (F-177): the resume of the session once its     *)
(*            process ended by itself (`resume_main`), or once a move left *)
(*            it with no process (F-692), on the account its               *)
(*            row names, where its conversation is. When that account is   *)
(*            refused (its windows, or with Flags the app's `usable`,      *)
(*            F-207; a login refused is the same refusal, left abstract)   *)
(*            and another has room, a prompt asks (F-1093): resume there,  *)
(*            or wait. A yes, or a person who names the account in the     *)
(*            resume, copies the conversation there first, as the Mover's  *)
(*            copy, and the resume runs there under the same session id. A *)
(*            copy refused, or cut by a restart, leaves the row stopped on *)
(*            its own account. Unanswered, or after `wait`, it resumes on  *)
(*            its own account once that is usable. Who asks for the resume *)
(*            (AbsentMains, Limits, a start row at its reset, a person or  *)
(*            an agent) is not told apart: each goes this way. The prompt  *)
(*            is the waiting start's row, so a restart keeps it. A main    *)
(*            that its operator ends meanwhile is not modeled;             *)
(*   Delegates a delegate's resume (F-209): after a kill (`resume/4`) and  *)
(*            with its word to go on after a limit (`went_on/4`), it       *)
(*            chooses its account as Mains does, by `usable` alone (the    *)
(*            login and the app's flag; its windows are Limit.tla's), and  *)
(*            asks nobody: its steps are those of a resume that names the  *)
(*            account (Named), and the rules about a yes are not its. Its  *)
(*            first line is Delegate.tla's, so Resumes is played by an     *)
(*            interactive session here;                                    *)
(*   the agent with Endless (F-690), a background command it started may  *)
(*            never end by itself (a file server, say): no fairness ends   *)
(*            it. The Mover names it, and past the drain's bound          *)
(*            (`drain:`) escalates once (Escalates): it tells the agent   *)
(*            which command holds the move and asks it to end or detach   *)
(*            it, and records `drain_blocked` for the operator. It ends   *)
(*            no process: ending one is the agent's or the operator's     *)
(*            call. The command's end lets the move go on; the operator's *)
(*            cancel ends the move refused (Canceled). That end begins a  *)
(*            turn (BgEnds), which may outlast the move's deadline or     *)
(*            never end: past the deadline each such turn has a bound of  *)
(*            its own (TurnBound, F-926, Mover.LateTurn), and at that the *)
(*            move is given up (DrainGivesUp). The word to the            *)
(*            agent is a row Delivery.tla already lets in while the row   *)
(*            runs and is not stopping: left abstract in `escalated`;     *)
(*   the app  with Flags, its `usable` flags an account or lifts the flag  *)
(*            at any time (F-207's new-2: the account is not the one it    *)
(*            claims to be). A move's pick, a move's resume and a resume  *)
(*            read it when they choose an account (NoResumeOnRefused).    *)
(*            With Unsure, the check a move's resume reads answers         *)
(*            unknown for an account, or answers again, at any time, and   *)
(*            the resume's launch answers unknown or again (`unlaunched`). *)
(*                                                                         *)
(* A resumed process has no waiter until a turn of it ends, so the first   *)
(* row due at the resume goes in as its prompt; a later one is typed.      *)
(*                                                                         *)
(* A prompt through Remote Control may start a turn between the idle read *)
(* and the SIGTERM. The SIGTERM cuts it; what it wrote stays in the old   *)
(* account's transcript, and the copy after the exit keeps it. A row's    *)
(* turn is never cut that way: the idle read waits until no row to the    *)
(* session is sending, and none is marked while the row is stopping.      *)
(*                                                                         *)
(* A slow launch (Slow, F-687): on a busy host Sessions may answer the    *)
(* move's resume unknown while it still holds the start. Its row then     *)
(* says `starting` (not free) and the process may come up after the       *)
(* answer (LateUp): the Mover adopts it, as it does any row running on    *)
(* the target, and asks no second launch while the row is not free. A    *)
(* resume call Sessions has not taken yet carries the Mover's deadline    *)
(* (`caller_deadline:`), which has passed once the Mover reads the        *)
(* unknown, so Sessions refuses it: after an unknown the row read free    *)
(* is final (NoSecondLaunch). Under NoCallerDeadline the call is taken    *)
(* later and starts a process the Mover took as never launched. A Sessions *)
(* unknown with the row free is an unknown of the resume like the         *)
(* launch's: past the deadline, a refusal. A row left down (Stranded)     *)
(* has no move phase, no process and no start in flight, its conversation *)
(* and its session id on the account its row names (F-692): a plain       *)
(* resume (Delegates' or Mains', PlainResume) takes it once asked         *)
(* (StrandedIsDown, StrandedResumes). Under StrandedMoving it keeps its   *)
(* move phase and nothing takes it. The Mover's cap on launches at once   *)
(* only delays a resume's ask, which fairness already lets happen at any  *)
(* later step: left abstract.                                             *)
(*                                                                         *)
(* Left abstract: Remote Control and the session's name; the delegates'   *)
(* own accounts, subagents and restarts (Delegate.tla), so a delegate     *)
(* ends with its report stored; run_delegate calls (Delivery.tla's call   *)
(* transport; the drain also waits for none under way); the allowance's   *)
(* weekly reset. The old process may crash once its stop is asked. One   *)
(* move per behavior: the session starts on Home and may move once. With  *)
(* Resumes, the session's process may also end by itself while no move    *)
(* runs, counted with the crashes, and be resumed.                        *)
(*                                                                         *)
(* Fairness: the Mover's and Sessions' steps happen while possible, and   *)
(* it drains at 90 %; turns, background commands and a process asked to   *)
(* end each end in time; Mailbox's as in Delivery.tla. Prompts, usage,    *)
(* starts, delegates, crashes and restarts happen or not.                 *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_Move_<value>.cfg that TLC must fail.                       *)
(*                                                                         *)
(* Defense in depth, with no Break: a call the Mover takes after its      *)
(* caller stopped waiting begins nothing (Taken). In the design no call   *)
(* waits past its bound, so the guard is never needed here.               *)
(*                                                                         *)
(* The move's call (Calls, F-573): a person's press, or the limit's       *)
(* healer's, is a call to the Mover, bounded at the caller. A slow step    *)
(* (the account's check, which runs `claude auth status`; the copy; the    *)
(* app's launch) runs in a task of the Mover's, so the Mover takes the     *)
(* call whatever step runs: it claims the act and answers with it, and the *)
(* move begins after the answer (CallerKnowsMove, MoveCallAnswered). The   *)
(* account's pick is the move's first step, so a refusal there settles the *)
(* act the caller holds. Under StepInCall, the design before F-573, a step *)
(* runs in the Mover's own process: the caller gives up while it runs,     *)
(* the call stays queued, and the move it begins later has an act its      *)
(* caller never read. A restart cuts a call (its caller reads unknown, and *)
(* an act with no row is settled at the next start): left abstract.       *)
(*                                                                         *)
(* A self move (SelfCall, F-685): the caller is the session itself, a tool *)
(* call inside a turn of its current process, so that turn cannot end      *)
(* while the call waits, and the move's stop waits for that turn to end.   *)
(* Who else calls (the operator, a peer main session, the limit's healer)  *)
(* is the same outside call here; Grants decides who may (Team.tla's       *)
(* MayHeal). The act (`act`) is the Mover's row in Acts: open from the     *)
(* answer until the move ends, then settled once, whatever ends the        *)
(* caller's process (ActOpenUntilMoveEnds, MoveActSettles). The caller's   *)
(* next turn runs in the resumed process, on the other account. Under      *)
(* ClaimDiesWithCaller the act is held by the caller's call, so the        *)
(* move's own SIGTERM, which ends the caller, settles it while the move    *)
(* still runs.                                                             *)
(*                                                                         *)
(* Sessions' contract, its move (F-163): one process at a time             *)
(* (OneAccountAtATime), the whole transcript kept across the move          *)
(* (TranscriptKept, DeliveredIsKept), a late SessionEnd never ending the   *)
(* moved session, and with Delivery.tla's state a row once across the      *)
(* move, never into a turn the end cuts, only to its own process           *)
(* (OnceAcrossMove, NotCutByEnd, OnlyToItsProcess). Boxes.tla's move is a  *)
(* stop and a resume under one lease, with the evidence `ev` unchanged     *)
(* across it: TranscriptKept and DeliveredIsKept are what let it leave     *)
(* the account and the copy out.                                          *)
(*                                                                         *)
(* A move of a limited agent (F-191; Limit.tla's Away and MoveAct are      *)
(* this move, decided there once per limit). The session's turn may end   *)
(* at a usage limit (Limited): its account is at the limit, and its turn   *)
(* is `limited`, which is not an ended turn: Mailbox holds every row to    *)
(* it (Boxes.tla's NoRowIntoLimit). Only the move's stop (`for: :move`)    *)
(* takes the limited turn as ended: an interactive one's is read from its  *)
(* screen (Claude Code's own wait or its menu, through the Inlet) in place *)
(* of its session file, and the SIGTERM ends the wait (F-181), a headless  *)
(* one's from its stream. The healer stores the word to go on first, under *)
(* its key (Delegates.go_on with no resume of its own, or Mailbox.notify   *)
(* for a main a person moves), and the resume carries it as its first row  *)
(* (an interactive one's by launch; a headless one's first stream line is  *)
(* the same step here). A process gone at its limit (a headless one exits  *)
(* at once; a person may exit) is moved with no drain and no stop. A copy  *)
(* or a resume refused on the other account leaves a limited session gone *)
(* (Back), its row a person's `limit` prompt: never resumed on its own     *)
(* account, which is at its limit. The reset is Limit.tla's: the move here *)
(* comes before it.                                                        *)
(*                                                                         *)
(* A headless session (Headless, F-193; a headless delegate): Claude Code  *)
(* headless writes its init only after it read a line (F-152), so each    *)
(* resume of it must carry one. The first row due is that line; when none *)
(* is due or in flight, the Mover first stores a word of its own (`you     *)
(* were moved between accounts; go on`), a notice under the move's key,   *)
(* and the resume carries it (HeadlessResumeHasLine). Its first line by   *)
(* stream is the launch's mark here, as for the limit's word.             *)
(*                                                                         *)
(* Restarts (F-164): the whole framework's, and the session's own agent    *)
(* process's (RestartAgent, B4's), at any step of the move, both bounded  *)
(* by MaxRestarts. The agent process holds the stop's idle read and the    *)
(* write of a row handed to the session; the Mover's phase and Sessions'   *)
(* row are rows, and Mailbox's own memory runs on. So its crash loses the  *)
(* read, which the stop makes again, and cuts the hand under way, whose    *)
(* mark is kept (Delivery.tla's AgentCut).                                 *)
(*                                                                         *)
(* A handover's refresh (Refresh, F-788): the session goes on to a new     *)
(* Claude Code release or model on the same account, with no pick, no      *)
(* copy and no drain; Handover.tla's queue calls it at a safe moment. The  *)
(* stop's read is the one that decides: the turn ended, no background      *)
(* command, no row sending, and the input box empty, read last. It tries   *)
(* once: a read that finds any of them clears the phase at once, the row   *)
(* runs on, and the act settles as not begun (`unbegun`). Once the process *)
(* is gone the same session id is resumed with the new program and model   *)
(* (`prog`), with no row as its prompt, and Mailbox holds every row until  *)
(* the new process reported the wanted release and model (`verifying`).    *)
(* A start that fails, a new process that dies, one that reports another,  *)
(* or one with no report by the verify deadline (`verify_bound:`) is      *)
(* wrong. A live one is stopped only on the same safe read, since a person *)
(* may be using it; the read waits on cues with no force. Then the session *)
(* is resumed once on the old program, model and effort (`returning`,      *)
(* `reverted`), or, the old program gone (OldGone), on the instance's own  *)
(* binary with the old model and effort. When it is refused too, the row   *)
(* is left down, resumable, and the act fails with both reasons            *)
(* (`reasons`); a gone program never does. A subagent, a tool call,        *)
(* and a dialog or question the process itself waits on (a permission     *)
(* dialog, the built-in question tool) are part of the turn here. An ask   *)
(* through the framework's MCP tool is not: it returns at once, and its   *)
(* answer is a row to the session, so an open question never holds a      *)
(* handover. A `run_delegate` call is a tool call of the turn. The gap     *)
(* that stays, at either stop: the read and the                            *)
(* SIGTERM are two steps of Sessions' one process, back to back, and a     *)
(* prompt a person sends or a key typed into the box between them is not   *)
(* seen. The prompt's turn is cut and kept in the transcript, as in a      *)
(* move; the draft is lost (`late`, not counted in `lost`). No row of      *)
(* Mailbox's is cut: it marks nothing into a stopping row.                 *)
(*                                                                         *)
(* A handover's switch (Switch, F-788): the refresh, to the other account *)
(* the app names. The act's row holds the target and the old account,     *)
(* release, model and effort, all written before the stop, so a restart   *)
(* at any phase goes back to the same place. A target the pick finds not  *)
(* usable refuses the act before its stop: nothing is touched. Once the   *)
(* old process is gone its transcript is copied to the target, under a    *)
(* temporary name and renamed into place, as the Mover copies today; a    *)
(* copy that fails is a failed start. The target is read usable again at  *)
(* the resume. A new process there that is wrong is stopped as in the     *)
(* refresh; a login that fails after the resume is one (another report,   *)
(* or none by the deadline). The way back first copies the target's       *)
(* transcript, with whatever the new process wrote, back to the old       *)
(* account, again renamed into place, so a copy cut halfway or by a       *)
(* restart leaves the old file whole. A copy back that fails leaves what  *)
(* the new process wrote on the target alone, named (`lost`, `turns`).    *)
(* Then the session is resumed once on the old account and program; when *)
(* that account is not usable either, the row is left down there with     *)
(* both reasons. No third account is ever tried. A retry (Retry) starts  *)
(* from a target that already holds a transcript; the copy to it is      *)
(* refused unless that is a prefix of the old account's, so no turn that *)
(* only one side holds is lost.                                          *)
(* The new process's own report (F-899). The status file belongs to the    *)
(* session id, so it outlives the old process, and the first read of the   *)
(* new process finds the old one's last drawing there (`reported.line` 0). *)
(* When a read first found a drawing is no proof: a read keeps that time   *)
(* by the process's own file, and a new process has a new one. So the first*)
(* drawing read once the new process runs is only the base, kept on the    *)
(* row, and a drawing that differs from it is the report (LineDrawn,       *)
(* BaseRead, Report): no process but the new one draws then. Under         *)
(* OldReport the first drawing read is the report: a refresh stops a right *)
(* new process for the old one's program.                                  *)
(* A restart (Restart, F-899): the refresh whose caller asks for it goes on*)
(* to the release and model the row already names, so that it reads the    *)
(* settings only a start reads. Every step is the refresh's. The old       *)
(* drawing names the wanted program here, so under OldReport a restart is  *)
(* done though its process never drew. Its model decides nothing: the row  *)
(* may name it by a word and the report by its full id, and a way back     *)
(* would start the same program again. So a report of the same release is  *)
(* right (Right), and the act names the model reported (`model`, a process *)
(* on the wanted release with another model). Under ModelJudged that one   *)
(* is wrong, and a right restart goes back.                                *)
(* A lost begin (LostBegin): the Mover's write of the refresh's move onto*)
(* Sessions' row answers unknown. Sessions may still take it until the    *)
(* begin's deadline, and refuses it past that. The Mover's sweep, at     *)
(* its start and at each wake, settles the act as not begun once that    *)
(* deadline passed and a read of the row finds no move of it.            *)
(* A stop with no answer (Unanswered, F-827): Sessions' stop may answer  *)
(* unknown with its row still running. Its first write met the busy      *)
(* store, so nothing went; or the Mover's bound passed while the request *)
(* waited in Sessions' queue (`queued`). Either way the Mover's phase    *)
(* says stopping. The answer decides nothing; the row's status does.     *)
(* While the row runs, the Mover asks again after a step by its own      *)
(* timer, with no cue (StopAskedAgain), until its bound, when it gives   *)
(* up (StopGivesUp): the act fails and the row runs on. Once the row is  *)
(* stopping, the SIGTERM is Sessions' alone and is never asked again.    *)
(* A request carries its caller's deadline by the clock, which passed    *)
(* when the caller read unknown, so Sessions refuses a queued one        *)
(* (`caller_gone`) whenever it reads it (LateStopRead). Under            *)
(* NoStopAgain the stop is asked again only on a cue, which an idle      *)
(* session never gives; under TermAgain the answer, not the row, decides *)
(* and a stop is asked again after its SIGTERM went; under LateStop a    *)
(* queued stop is honored, after the give-up too, and the session goes   *)
(* down with no move to resume it. The refresh's stops are Sessions'     *)
(* same stop and guard: left to the move's configurations.               *)
(* A start that comes late or stands (F-829). Sessions checks a start's  *)
(* caller's deadline twice: as it reads the call, and again just before  *)
(* the row, so a start whose steps outlast its caller writes no row      *)
(* (Written); under LateRows (one check, the code before) the row is     *)
(* written after the Mover read it free and went on, which NoLateRow     *)
(* forbids. Sessions reads whether the row is free before the deadline,  *)
(* so a late call to a row that starts says `{:exists, "starting"}`, and *)
(* the Mover waits on that start rather than take it as the account's    *)
(* refusal (NotStarting; ExistsIsRefusal goes back over it). A start that*)
(* comes up is adopted on either account (LateUp): on the old target     *)
(* after a way back the act settles moved, naming that account; at home  *)
(* it settles failed and back, never moved (MovedIsAway). A start may    *)
(* stand at a dialog for ever (Stalls): at the resume's bound the move   *)
(* ends `standing`, its act failed with the row's status and account, and*)
(* the Mover starts nothing over it (StartBound, OneStartAtATime). Under *)
(* AdoptOnTargetOnly a start on the old target holds the move, under     *)
(* NoStartBound a start that stands does (MoveEnds), and under           *)
(* StartOverStanding the bound resumes at home over it.                  *)
(* The app's account check (Checks, F-849): an account can be logged in    *)
(* and trust the folder, and still lack a feature a main session needs,    *)
(* which only the app can tell. Its answer per account (`check`) is ok,    *)
(* no, or broken (it raised, passed its bound, or answered something       *)
(* else), and it changes at any time (AppChecks). The Mover reads only ok  *)
(* as a yes (Fit). It asks at a move's begin (Drain), before each stop     *)
(* request (StopAsked, StopUnanswered, StopAskedAgain), and at a refresh's *)
(* or a switch's begin (RefreshAsked, BeginLost), on its own account too.  *)
(* A no before the stop ends the move `declined` (StopDeclined) or refuses *)
(* the refresh (PickRefused): the session runs on, untouched               *)
(* (NoStopOnUnfit, DeclinedRuns). Nothing after the stop asks it, not the  *)
(* resume, the way back or Stranded, so the check never leaves a row down  *)
(* (DownNotByCheck). A lost begin that lands late is not asked again: its  *)
(* begin's deadline bounds that gap. Under BeginOnly a move asks at its    *)
(* begin only; under SameAccountUnchecked a refresh on its own account     *)
(* does not ask; under BrokenIsYes a broken answer is a yes; under         *)
(* CheckAfterStop the resume and the way back ask it, as they ask          *)
(* `usable:`.                                                              *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Accounts,      \* the two Claude accounts
    Home,          \* the account the session starts on
    Main,          \* the session
    Senders,       \* who messages it (another main session, say)
    MaxPrompts,    \* prompts a person sends over the whole behavior
    MaxBg,         \* background commands started
    MaxDelegates,  \* delegates started
    MaxMsgs,       \* messages sent to the session
    MaxCrashes,    \* crashes of the old process once its stop is asked
    MaxRestarts,   \* restarts of the framework and of the session's agent process
    Resumes,       \* the process may end by itself and Mains resume it (F-177)
    Limited,       \* its turn may end at a usage limit, and the limit's move runs (F-191)
    Headless,      \* a headless session: each resume needs a first line (F-193)
    Flags,         \* the app's `usable` may flag an account at any time (F-207, F-209)
    Unsure,        \* the check at a move's resume may answer unknown at any time (F-211)
    Calls,         \* the move begins by a caller's call, and a slow step may run (F-573)
    SelfCall,      \* the caller is the session itself, from inside its turn (F-685)
    Slow,          \* Sessions may answer the move's resume unknown and start it later (F-687)
    Endless,       \* a background command may never end by itself; the drain is bounded (F-690)
    Refresh,       \* the Mover's act is a handover's refresh on the same account, not a move (F-788)
    Switch,        \* the refresh goes to the other account: a handover's switch (F-788)
    Restart,       \* the refresh keeps the release and model: a restart (F-899)
    Retry,         \* the switch is a retry: its target already holds a transcript (F-788)
    LostBegin,     \* the refresh's begin may answer unknown and land in Sessions later (F-788)
    OldGone,       \* the old program is gone at the way back: a new release replaced it (F-788)
    BackRefusable, \* the way back's own launch or resume may be refused (its MCP config, say)
    Unanswered,    \* the move's stop may answer unknown, its request maybe still queued (F-827)
    Stalls,        \* a start Sessions wrote may never come up: it stands at a dialog (F-829)
    LateRows,      \* Sessions writes a start's row though its caller gave up (before F-829)
    Checks,        \* the app declares an account check, asked before each stop (F-849)
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoDrain",           \* draining does not stop new background commands and delegates
    "NoIdleRead",        \* the SIGTERM is sent without an idle read
    "ShellIsIdle",       \* the idle read takes the file's `shell` for `idle`
    "LateEndEndsNew",    \* a SessionEnd ends the row whatever process it names
    "ResumeBeforeEnd",   \* the copy and resume do not wait for the old process to exit
    "CopyBeforeEnd",     \* the transcript is copied before the process is ended
    "MarkWhileEnding",   \* Mailbox marks and hands on rows while the session's row is stopping
    "StopWhileSending",  \* the idle read does not wait for rows to the session sending
    "SettleOnTarget",    \* a row is settled against the target's transcript before the copy
    "ResumeOnPicked",    \* a resume runs on the picked account, its conversation not copied
    "LimitIdleForAll",   \* a limited turn is ended for Mailbox too, not only for the move's stop
    "BackIntoLimit",     \* a failed move of a limited session resumes it on its own account
    "WordAfter",         \* the limit's move begins before the healer stored the word to go on
    "BareHeadless",      \* a headless session with no row due is resumed with no first line
    "ResumeInPlace",     \* a resume runs on its row's account whether or not it is refused
    "PickOnly",          \* a move reads the app's flag at its pick only, not at its resume
    "NoResumeWait",      \* a move's resume has no deadline: an unknown waits for an answer
    "FlagOnlyWait",      \* the deadline bounds the check's unknown only, not the launch's
    "StepInCall",        \* a step runs in the Mover's process, and a call taken late begins
    "NoWayBack",         \* a resume refused on the target leaves the row down at once
    "Untold",            \* a row left down tells no one (the design before F-581)
    "ClaimDiesWithCaller", \* the act is held by the caller's call and ends with its process
    "ClearsSession",     \* a row left down keeps what its refused resume wrote: no session id
    "NoCallerDeadline",  \* the move's resume carries no caller deadline (before F-687)
    "StrandedMoving",    \* a row left down keeps its move phase
    "UnboundedDrain",    \* the drain has no bound: it waits on a blocker with no word (F-690)
    "LateTurnEnds",      \* the turn a command's end begins past the deadline ends the move at once
    "LateTurnWaits",     \* a turn past the deadline has no bound: the move waits with the turn
    "TurnBoundOnce",     \* the first turn past the deadline has the only bound
    "TurnBoundUnnamed",  \* a turn's bound does not name it: the next one gets what is left of it
    "TryAgain",          \* a refresh's refused stop stays stopping and reads again (as a move's)
    "NoBoxRead",         \* a refresh's stop does not read the input box
    "NoVerify",          \* a refresh counts its new process done before it reported what was wanted
    "OldReport",         \* a refresh takes the first drawing it reads as its new process's report
    "ModelJudged",       \* a restart whose process reports another model is wrong
    "NoVerifyBound",     \* a refresh waits for its new process's report with no deadline
    "KillNoRead",        \* a refresh stops a new process that is wrong with no safe read first
    "NoCopyBack",        \* a switch's way back resumes on the old account with no copy back
    "CopyInPlace",       \* a switch's copy back writes in place: a cut copy leaves part of it
    "BackNewProgram",    \* a switch's way back takes the program from the config in force
    "CopyOverTurns",     \* a switch's copy writes over a target transcript with turns of its own
    "NoSweep",           \* an act whose begin was lost is settled by no one
    "LateBegin",         \* Sessions takes a lost begin past its deadline
    "ClearsUnsettled",   \* a move's end clears its row though its act's settle answered unknown
    "GoneLeavesDown",    \* a way back whose old program is gone leaves the row down
    "NoStopAgain",       \* a stop with no answer is asked again only on a cue
    "TermAgain",         \* a stop is asked again on its answer, whatever the row says
    "LateStop",          \* Sessions honors a queued stop whose caller gave up
    "AdoptOnTargetOnly", \* a start that comes up ends the move only on the move's target
    "MovedAtHome",       \* a start adopted at home settles the act as moved
    "ExistsIsRefusal",   \* a refusal while the row starts is taken as the account's refusal
    "NoStartBound",      \* the move waits on a starting row with no bound
    "StartOverStanding", \* at the bound the Mover resumes at home over the start that stands
    "StandsSilently",    \* a move that ends standing tells no one
    "BeginOnly",         \* a move asks the app's account check at its begin only, not at its stop
    "SameAccountUnchecked", \* a refresh on its own account does not ask the account check
    "BrokenIsYes",       \* a check that raised or passed its bound is read as a yes
    "CheckAfterStop",    \* the resume and the way back ask the account check too
    "NoYes",             \* a main's resume goes to the picked account unasked (before F-1093)
    "StaleYes",          \* a yes is followed with no second read of the named account's room
    "AskAgain",          \* a person who answered `wait` is asked again for the same refusal
    "WaitsForPerson"     \* a resume that waits goes on only when it is asked for again
}

ASSUME Break \in Breaks
ASSUME Home \in Accounts /\ Cardinality(Accounts) = 2
ASSUME \A c \in {MaxPrompts, MaxBg, MaxDelegates, MaxMsgs, MaxCrashes, MaxRestarts} : c \in Nat
ASSUME Resumes \in BOOLEAN /\ Limited \in BOOLEAN /\ Headless \in BOOLEAN /\ Flags \in BOOLEAN
ASSUME Unsure \in BOOLEAN /\ Calls \in BOOLEAN /\ SelfCall \in BOOLEAN /\ (SelfCall => Calls)
ASSUME Slow \in BOOLEAN
ASSUME Endless \in BOOLEAN
\* A refresh is a main session's (interactive) on its own account; the move's other parts stay
\* in the move's own configurations.
ASSUME Refresh \in BOOLEAN
ASSUME Refresh => ~(Limited \/ Headless \/ Resumes \/ Unsure \/ Slow \/ Endless)
\* A switch reads the app's flag on its target and on the old account (Flags); a refresh on the
\* same account reads none.
ASSUME Switch \in BOOLEAN /\ (Switch => Refresh) /\ ((Refresh /\ Flags) => Switch)
\* A restart stays on its own account; a switch changes something already.
ASSUME Restart \in BOOLEAN /\ (Restart => Refresh /\ ~Switch)
ASSUME Retry \in BOOLEAN /\ (Retry => Switch)
\* A lost begin is a called refresh's: its act is the one the sweep settles.
ASSUME LostBegin \in BOOLEAN /\ (LostBegin => (Refresh /\ Calls))
ASSUME OldGone \in BOOLEAN /\ BackRefusable \in BOOLEAN
\* An unanswered stop is the move's; the refresh's stops are the same stop of Sessions'.
ASSUME Unanswered \in BOOLEAN /\ (Unanswered => ~Refresh)
\* A start that stands, or whose row is written late, is a slow launch's (F-829).
ASSUME Stalls \in BOOLEAN /\ (Stalls => Slow)
ASSUME LateRows \in BOOLEAN /\ (LateRows => Slow)
ASSUME Checks \in BOOLEAN
\* Resumes is played by a main session; a headless session is a delegate, whose resume's first
\* line is Delegate.tla's.
ASSUME ~(Headless /\ Resumes)

\* Allowance levels.
Ok == 0
DrainLevel == 1   \* 90 % of the weekly allowance
Limit == 2

\* "stopped", "copying" and "copied" are a resume's (Resumes): Mains' start row. "failed" is a
\* limited session's move refused on the other account, or a move whose resume found both
\* accounts flagged (Stranded): its process gone, a person's prompt or the fault ledger's.
\* "canceled" is a move the operator canceled after its drain escalated: the session runs on.
\* "verifying", "returning" and "reverted" are a refresh's (Refresh): its new process up and not
\* yet reported, the way back asked, and the session back on its old program.
\* "standing" is a move whose resume's start never came up by the resume's bound: its act
\* failed, naming the row's status and account, and the start stands, a person's (F-829).
\* "declined" is a move the app's account check refused before its stop: its act failed, and
\* the session runs on its own account (F-849).
Phases == {"idle", "draining", "clear", "stopping", "ending", "moved",
           "stopped", "copying", "copied", "failed", "canceled",
           "verifying", "returning", "reverted", "gaveup", "standing", "declined"}
\* The rows: delegates' reports, messages, the limit's word to go on, and the Mover's own word.
Ids == 1..(MaxDelegates + MaxMsgs + (IF Limited THEN 1 ELSE 0) + (IF Headless THEN 1 ELSE 0))
Delegates == 1..MaxDelegates
PromptMark == 0   \* a prompt's turn in a transcript; a row is its id

\* A retry's start: an earlier switch left a transcript on the target. Each side may hold a turn
\* the other lacks, one the person sent on the old account after the way back (HomeOwn), and one
\* the earlier new process wrote on the target when its copy back failed (TargetOwn).
HomeOwn == -2
TargetOwn == -1
Earlier == <<PromptMark, HomeOwn>>
\* The target's transcript: a prefix of the old account's, equal to it, ahead of it, or apart.
TargetStarts == {<<PromptMark>>, Earlier, Earlier \o <<TargetOwn>>, <<PromptMark, TargetOwn>>}

VARIABLES
    up, restarts,  \* the framework runs; restarts so far
    level,         \* account -> its allowance level
    procs,         \* the session's Claude Code processes: [pid, account, ending]
    nextPid,       \* the last pid given
    turn,          \* the pid whose turn runs, or 0
    bg,            \* running background commands: [id, pid], children of that process
    bgCount,       \* background commands started so far; also the last id given
    delegates,     \* d -> "none", "running", "reported" (its report stored as a row)
    prompts,       \* prompts sent
    msgs,          \* messages sent
    crashes,       \* crashes so far
    transcript,    \* account -> the session's transcript there: rows and prompts' turns
    phase,         \* the Mover's phase (a row)
    target,        \* the account it moves to
    copied,        \* the transcript is copied to the target
    resumedWith,   \* the transcript the resumed session started from, or <<>>
    record,        \* Sessions' row: [pid, account, status: running, stopping, ended]
    readAt,        \* Sessions, in memory: the pid whose idle read the stop made, or 0
    ends,          \* SessionEnd hooks sent and not yet handled: the pids they name
    lost,          \* ghost: work a move cut off: [kind, id]
    turned,        \* a turn of the current process has ended
    \* Delivery's, for the rows to the session
    row, hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, dlost, wrong,
    \* the limit (Limited)
    hitPid,        \* the process whose turn ended at the usage limit, or 0
    word,          \* the healer stored the word to go on
    ownWord,       \* the Mover stored its own word for a headless resume (Headless)
    flagged,       \* the accounts the app's `usable` refuses now (Flags)
    untold,        \* the accounts the check at a move's resume answers unknown for now (Unsure)
    unlaunched,    \* the move's resume's launch answers unknown for now (Unsure)
    waited,        \* the move's resume's deadline has passed (a field of the row)
    drainPast,     \* the drain's bound has passed (Endless; a field of the row)
    escalated,     \* the drain named its blocker to the agent and the operator (Endless)
    due,           \* the move's deadline (Endless; fields of the row): "none" (not passed),
                   \* "past", "turn" (a turn after it has a bound of its own), "over" (that
                   \* bound passed)
    dueFor,        \* the turn that bound names, or 0 (a field of the row)
    turnNo,        \* the turn's name: the turns begun so far (Endless)
    check,         \* account -> the app's account check answers "ok", "no" or "broken" now
    \* the move's call (Calls)
    press,         \* the caller: "none", "waiting", "answered", "gaveup" (its bound passed)
    taken,         \* the Mover took the call and claimed its act
    held,          \* a slow step of the Mover runs
    callerPid,     \* with SelfCall, the process whose turn made the call, else 0
    act,           \* the move's act in Acts: "none", "open", "settled"
    \* the way back (F-581), ghosts
    back,          \* the move went back to its own account after the target refused it
    told,          \* the parent was told that no process of the session runs, and why
    sid,           \* the row names the session id a resume takes up (F-692)
    \* a slow launch (Slow, F-687)
    inflight,      \* a resume Sessions may still start: "none", "queued" (not taken), "taken"
                   \* (read in time, its row not written yet, F-829), "starting"
    inflightTo,    \* the account of that resume
    unanswered,    \* Sessions answered this resume unknown, its row free (sticky until MoveBack)
    stuck,         \* the row left down kept its move phase (StrandedMoving)
    stall,         \* the start Sessions wrote stands at a dialog and never comes up (Stalls)
    lateRow,       \* ghost: a start's row was written after its caller gave up (F-829)
    settledAs,     \* ghost: how the move's act settled on a start it found: "none", "moved",
                   \* "back", "failed"
    settledOn,     \* ghost: the account that settle names
    \* a handover's refresh (Refresh, F-788)
    prog,          \* what the row's process runs: "old", "new" (the wanted), "other" (neither),
                   \* "model" (a restart's wanted release, another model),
                   \* "installed" (the instance's binary, the old model: the old program gone)
    asked,         \* the refresh was asked (once per behavior; a second act is the queue's)
    refused,       \* its stop's read refused it
    box,           \* the input box: "empty", "draft", "late" (typed after the stop's read)
    reasons,       \* ghost: the reasons the refresh failed, "new" and "old"
    reported,      \* the new process's report: [line, base, said]. `line`: the drawing the status
                   \* file holds, 0 for one of the process before it. `base`: the first drawing
                   \* the Mover read (a field of the row), or NoLine. `said`: the program the
                   \* report names, or "none" before it
    verifyPast,    \* the verify deadline passed with no report (a field of the row)
    copyTo,        \* a switch's copy to the target: "none", "done", "failed"
    copyBack,      \* a switch's copy back to the old account: "none", "done", "failed"
    begin,         \* the refresh's begin: "none", or "lost" (unknown; Sessions may take it)
    beginPast,     \* the begin's deadline passed (the act's field)
    \* a stop with no answer (Unanswered, F-827)
    queued,        \* a stop request whose caller read unknown waits in Sessions' queue
    twice,         \* ghost: a stop was asked again after its SIGTERM went
    \* the question before a main's resume leaves its account (F-1093)
    question,      \* its waiting start row's prompt: "none", "open", or "wait" once answered so
    agreed         \* ghost: the account a person said yes to for this resume, or NoOne

dvars == <<row, hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, dlost, wrong>>
work == <<level, procs, nextPid, turn, bg, bgCount, delegates, prompts, msgs, crashes>>
mover == <<transcript, phase, target, copied, resumedWith, record, readAt, ends, lost, turned>>

lvars == <<hitPid, word, ownWord>>

\* What only the app, its check, its launch, the clock and the drain's escalation change.
steady == <<flagged, untold, unlaunched, waited, drainPast, escalated, due, dueFor, check>>

\* The same, and the count that names the turn, which only a turn's begin changes (Kept).
outer == <<steady, turnNo>>

\* What only the move's call changes.
cvars == <<press, taken, held, callerPid, act>>

\* What only the way back, a refused resume's row and a failed move's end change.
wvars == <<back, told, sid>>

\* What only a slow launch changes.
svars == <<inflight, inflightTo, unanswered, stuck, stall, lateRow, settledAs, settledOn>>

\* F-829's, which only a slow launch's own actions change.
fvars == <<stall, lateRow, settledAs, settledOn>>

\* What only a refresh and a person's draft change.
hvars == <<prog, asked, refused, box, reasons, reported, verifyPast, copyTo, copyBack, begin,
           beginPast>>

\* What only a stop with no answer changes.
uvars == <<queued, twice>>

\* What only the question of a main's resume changes.
qvars == <<question, agreed>>

vars == <<up, restarts, work, mover, dvars, lvars, outer, cvars, wvars, svars, hvars, uvars,
          qvars>>

\* Every action but the limit's leaves the limit as it is, and only the app flags an account,
\* only its check and its launch answer, only the clock passes a deadline, and only the call
\* and the Mover's taking it change the call.
\* With Endless each turn that begins has a name of its own (F-926).
KeptButAsk(A) ==
    /\ A /\ UNCHANGED <<lvars, steady, cvars, wvars, svars, hvars, uvars>>
    /\ turnNo' = IF Endless /\ turn' # turn /\ turn' # 0 THEN turnNo + 1 ELSE turnNo
Kept(A) == KeptButAsk(A) /\ UNCHANGED qvars

\* A step that runs the session or ends its resume closes the question, and its yes is used up.
NoOne == "no one"
Closes(A) == KeptButAsk(A) /\ question' = "none" /\ agreed' = NoOne

\* A step of the move's leaves the refresh's variables as they are.
H(A) == A /\ UNCHANGED <<hvars, uvars, qvars>>

\* A step of the refresh's leaves a stop with no answer as it is.
R(A) == A /\ UNCHANGED <<uvars, qvars>>

Live == {p \in procs : ~p.ending}
Pids == {p.pid : p \in procs}
Here == record.account

\* The account a switch goes to: the other one. A switch's old account is Home, which its row
\* holds.
Other == CHOOSE a \in Accounts : a # Home
IsPrefix(s, t) == Len(s) <= Len(t) /\ SubSeq(t, 1, Len(s)) = s

\* The process Mailbox sees: the row's, while it runs.
Current == IF record.pid \in Pids THEN record.pid ELSE 0
AccountOf(pid) == (CHOOSE p \in procs : p.pid = pid).account

\* The conversation is at its limit: the row still names the process whose turn ended there,
\* live or gone. A resume's process is a new one.
AtLimit == hitPid # 0 /\ record.pid = hitPid

\* Mailbox holds every row to a limited process, as to one stopping: no mark, no hand-on.
Held == AtLimit /\ Current # 0 /\ Break # "LimitIdleForAll"

D == INSTANCE Delivery WITH
       Ids <- Ids, Addrs <- {Main}, Headless <- {}, Senders <- Senders, MaxSent <- 0,
       Awaited <- {}, ClientLeaves <- FALSE, SelfTurns <- FALSE,
       Continues <- FALSE, MaxRestarts <- 0, MaxEnds <- 0,
       MaxPrompts <- 0, MaxStops <- 0,
       Break <- CASE Break = "MarkWhileEnding" -> "MarkWhileStopping"
                  [] Break = "StopWhileSending" -> "StopWhileSending"
                  [] OTHER -> "none",
       up <- up,
       pr <- [a \in {Main} |-> Current],
       idle <- [a \in {Main} |-> turn = 0],
       stopping <- [a \in {Main} |-> (record.status = "stopping" /\ Current # 0) \/ Held
                                      \/ phase \in {"verifying", "returning"}],
       over <- [a \in {Main} |-> FALSE],
       turned <- [a \in {Main} |-> turned], Long <- Ids, Wide <- {}, Blinds <- {}, Launched <- {},
       lost <- dlost,
       restarts <- 0, lives <- 0, ends <- 0, prompts <- 0, stops <- 0, readAt <- 0,
       forced <- {}, fcall <- {},
       Shells <- {}, NowIds <- {}, Quiets <- FALSE, HookFolds <- FALSE,
       shell <- [a \in {Main} |-> bg # {}],
       ev <- 0, asks <- FALSE, late <- FALSE

\* Starts are refused from the drain on until the session has moved.
Draining == phase \in {"draining", "clear", "stopping", "ending"} /\ Break # "NoDrain"

\* An account a start or a resume is refused on: its windows have no room, or the app flags it.
Refused(a) == level[a] = Limit \/ a \in flagged

\* The app's account check says ok for account a (F-849).
CheckOk(a) == check[a] = "ok"

\* The Mover reads the check as a yes: ok alone (under BrokenIsYes, broken too).
Fit(a) == CheckOk(a) \/ (check[a] = "broken" /\ Break = "BrokenIsYes")

\* The account a refresh goes to: its own, or a switch's other one.
Aim == IF Switch THEN Other ELSE Home

\* A refresh's begin reads the check yes on its target, its own account too (under
\* SameAccountUnchecked a refresh on its own account asks nothing).
RefreshFit == Fit(Aim) \/ (Break = "SameAccountUnchecked" /\ ~Switch)

\* The program a refresh goes to: a restart's is the one the row names already.
Wanted == IF Restart THEN "old" ELSE "new"

\* The reports that end a refresh as done: a restart's names the release, with any model.
Right == IF Restart THEN {"old", "model"} ELSE {"new"}
Judged == IF Break = "ModelJudged" THEN {Wanted} ELSE Right

\* The drawings of a new process that are told apart: the base, and one that differs from it.
MaxLines == 2
NoLine == -1
Unreported == [line |-> 0, base |-> NoLine, said |-> "none"]
Said == reported.said # "none"

\* Sessions holds a start of the row (Slow): its row is not free, and the Mover asks nothing.
Starting == record.status = "starting"

\* F-829: a resume refused while the row starts is no refusal of the account: Sessions' `{:exists,
\* "starting"}` (free/2 now read before the caller's deadline, so a late call says so too). The
\* move waits on that start, up to its bound (StartBound). Under ExistsIsRefusal it goes back.
NotStarting == ~Starting \/ Break = "ExistsIsRefusal"

\* Whether a start Sessions writes may stand at a dialog for ever (Stalls).
StallChoices == IF Stalls THEN BOOLEAN ELSE {FALSE}

DelegatesStarted == Cardinality({d \in Delegates : delegates[d] # "none"})

-----------------------------------------------------------------------------
Init ==
    /\ up = TRUE /\ restarts = 0
    /\ level = [a \in Accounts |-> Ok]
    /\ procs = {[pid |-> 1, account |-> Home, ending |-> FALSE]}
    /\ nextPid = 1 /\ turn = 0
    /\ bg = {} /\ bgCount = 0
    /\ delegates = [d \in Delegates |-> "none"]
    /\ prompts = 0 /\ msgs = 0 /\ crashes = 0
    /\ transcript \in
           IF Retry THEN {[a \in Accounts |-> IF a = Home THEN Earlier ELSE t] : t \in TargetStarts}
           ELSE {[a \in Accounts |-> <<>>]}
    /\ phase = "idle" /\ target = Home /\ copied = FALSE /\ resumedWith = <<>>
    /\ record = [pid |-> 1, account |-> Home, status |-> "running"]
    /\ readAt = 0 /\ ends = {} /\ lost = {} /\ turned = TRUE
    /\ row = [i \in Ids |-> D!NoRow] /\ hand = {} /\ claimed = {}
    /\ wire = [i \in Ids |-> 0] /\ waiter = [a \in {Main} |-> 0]
    /\ call = [i \in Ids |-> "none"]
    /\ tx = [a \in {Main} |-> <<>>] /\ fold = [i \in Ids |-> "none"]
    /\ rmem = {} /\ last = [a \in {Main} |-> D!NoResult]
    /\ unsure = {} /\ dlost = {} /\ wrong = {}
    /\ hitPid = 0 /\ word = FALSE /\ ownWord = FALSE
    /\ flagged = {} /\ untold = {} /\ unlaunched = FALSE /\ waited = FALSE
    /\ drainPast = FALSE /\ escalated = FALSE
    /\ due = "none" /\ dueFor = 0 /\ turnNo = 0
    /\ check = [a \in Accounts |-> "ok"]
    /\ question = "none" /\ agreed = NoOne
    /\ press = "none" /\ taken = FALSE /\ held = FALSE /\ callerPid = 0 /\ act = "none"
    /\ back = FALSE /\ told = FALSE /\ sid = TRUE
    /\ inflight = "none" /\ inflightTo = Home /\ unanswered = FALSE /\ stuck = FALSE
    /\ stall = FALSE /\ lateRow = FALSE /\ settledAs = "none" /\ settledOn = Home
    /\ prog = "old" /\ asked = FALSE /\ refused = FALSE /\ box = "empty" /\ reasons = {}
    /\ reported = Unreported /\ verifyPast = FALSE /\ copyTo = "none" /\ copyBack = "none"
    /\ begin = "none" /\ beginPast = FALSE
    /\ queued = FALSE /\ twice = FALSE

-----------------------------------------------------------------------------
(* The framework: its tables survive a restart; its memory does not *)

FrameworkDies ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1 /\ readAt' = 0
    /\ D!Restart
    /\ UNCHANGED <<work, transcript, phase, target, copied, resumedWith, record, ends, lost,
                   turned>>

FrameworkStarts ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<restarts, work, mover, dvars>>

\* The session's agent process crashes and its supervisor starts it again,
\* in one step: nothing reads its memory in between. The idle read made
\* there is lost and a hand to the session under way is cut; its init
\* re-adopts the process from the row, never starting one.
RestartAgent ==
    /\ up /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1 /\ readAt' = 0
    /\ \E went \in BOOLEAN : D!AgentCut(Main, went)
    /\ UNCHANGED <<up, work, transcript, phase, target, copied, resumedWith, record, ends, lost,
                   turned>>

-----------------------------------------------------------------------------
(* Usage, and the session's own work *)

UsageRises ==
    /\ level[Here] < Limit
    /\ level' = [level EXCEPT ![Here] = @ + 1]
    /\ UNCHANGED <<up, restarts, procs, nextPid, turn, bg, bgCount, delegates, prompts, msgs,
                   crashes, mover, dvars>>

\* A person sends a prompt, in the terminal or through Remote Control, at
\* any time the turn has ended, between the idle read and the SIGTERM too.
\* The transcript holds it from its start.
PromptSent(p) ==
    /\ prompts < MaxPrompts
    /\ ~p.ending /\ turn = 0 /\ level[p.account] < Limit
    /\ prompts' = prompts + 1 /\ turn' = p.pid
    /\ transcript' = [transcript EXCEPT ![p.account] = Append(@, PromptMark)]
    /\ UNCHANGED <<up, restarts, level, procs, nextPid, bg, bgCount, delegates, msgs, crashes,
                   phase, target, copied, resumedWith, record, readAt, ends, lost, turned,
                   dvars>>

\* A turn whose own move call waits does not end before the call answers (SelfCall).
TurnEnds(p) ==
    /\ turn = p.pid /\ turn' = 0
    /\ ~(press = "waiting" /\ callerPid = p.pid)
    /\ turned' = (turned \/ p.pid = Current)
    /\ D!Result(Main)
    /\ UNCHANGED <<up, restarts, level, procs, nextPid, bg, bgCount, delegates, prompts, msgs,
                   crashes, transcript, phase, target, copied, resumedWith, record, readAt, ends,
                   lost>>

BgStarted(p) ==
    /\ bgCount < MaxBg /\ turn = p.pid /\ level[p.account] < Limit /\ ~Draining
    /\ bgCount' = bgCount + 1 /\ bg' = bg \cup {[id |-> bgCount + 1, pid |-> p.pid]}
    /\ UNCHANGED <<up, restarts, level, procs, nextPid, turn, delegates, prompts, msgs, crashes,
                   mover, dvars>>

\* Claude Code begins a turn on a command's end when none runs (Endless; F-926).
BgEnds(b) ==
    /\ bg' = bg \ {b}
    /\ turn' = IF Endless /\ turn = 0 /\ b.pid = Current THEN Current ELSE turn
    /\ UNCHANGED <<up, restarts, level, procs, nextPid, bgCount, delegates, prompts, msgs,
                   crashes, mover, dvars>>

-----------------------------------------------------------------------------
(* Delegates and messages: rows to the session *)

DelegateStarted(p, d) ==
    /\ up /\ delegates[d] = "none" /\ turn = p.pid /\ level[p.account] < Limit /\ ~Draining
    /\ delegates' = [delegates EXCEPT ![d] = "running"]
    /\ UNCHANGED <<up, restarts, level, procs, nextPid, turn, bg, bgCount, prompts, msgs,
                   crashes, mover, dvars>>

\* A delegate finishes in its own process; its report is stored as a row.
DelegateReports(d) ==
    /\ delegates[d] = "running"
    /\ delegates' = [delegates EXCEPT ![d] = "reported"]
    /\ D!Store(D!NextId, d, Main, "msg")
    /\ UNCHANGED <<up, restarts, level, procs, nextPid, turn, bg, bgCount, prompts, msgs,
                   crashes, mover>>

MessageSent(s) ==
    /\ msgs < MaxMsgs /\ msgs' = msgs + 1
    /\ D!Store(D!NextId, s, Main, "msg")
    /\ UNCHANGED <<up, restarts, level, procs, nextPid, turn, bg, bgCount, delegates, prompts,
                   crashes, mover>>

\* Mailbox's own steps, which change no state of the session's.
Mailbox(A) == A /\ UNCHANGED <<up, restarts, work, mover>>

\* Claude Code takes a row: a turn starts with it, in the transcript of the
\* account its process runs on. The rows riding it go in with it, in the
\* order Delivery's Take writes them (F-638); a ride settles as its carrier
\* did (RideSettles, F-670).
Takes(i) ==
    /\ D!Take(i)
    /\ turn' = Current
    /\ transcript' = [transcript EXCEPT ![AccountOf(Current)] =
                        @ \o D!InPick(D!Riding(i) \cup {i})]
    /\ UNCHANGED <<up, restarts, level, procs, nextPid, bg, bgCount, delegates, prompts, msgs,
                   crashes, phase, target, copied, resumedWith, record, readAt, ends, lost,
                   turned>>

\* The transcript the framework reads for a row: the one on the account the
\* session's row names, which after the resume is the copy.
Read == IF Break = "SettleOnTarget" THEN transcript[target] ELSE transcript[Here]
Has(i) == \E k \in DOMAIN Read : Read[k] = i

-----------------------------------------------------------------------------
(* The move *)

\* Drain: a press, or the session's account at 90 % (Fairness). With Calls, a press is a call
\* the Mover took (Taken). The begin asks the app's account check on the target (F-849): a no
\* there fails the act with nothing begun, as a refused pick does (left abstract: no drain).
Drain ==
    /\ up /\ phase = "idle" /\ ~AtLimit /\ ~Refresh
    /\ ~Calls \/ taken \/ level[Here] >= DrainLevel
    /\ \E a \in Accounts \ {Here} : level[a] = Ok /\ a \notin flagged /\ Fit(a) /\ target' = a
    /\ phase' = "draining"
    /\ UNCHANGED <<up, restarts, work, transcript, copied, resumedWith, record, readAt, ends,
                   lost, turned, dvars>>

\* The drain is clear: no run_delegate call of the session waits (left
\* abstract). Background commands are read by the stop's idle read. Under
\* CopyBeforeEnd the transcript is copied here.
Cleared ==
    /\ up /\ phase = "draining"
    /\ phase' = "clear"
    /\ IF Break = "CopyBeforeEnd"
         THEN /\ transcript' = [transcript EXCEPT ![target] = transcript[Here]]
              /\ copied' = TRUE
         ELSE UNCHANGED <<transcript, copied>>
    /\ UNCHANGED <<up, restarts, work, target, resumedWith, record, readAt, ends, lost, turned,
                   dvars>>

\* Sessions' stop: the row says stopping first. The Mover asks the app's account check right
\* before it (F-849): a drain may take long, and the app's answer may have changed since the
\* begin. Under BeginOnly it does not.
StopAsked ==
    /\ up /\ phase = "clear" /\ record.status = "running"
    /\ Fit(target) \/ Break = "BeginOnly"
    /\ record' = [record EXCEPT !.status = "stopping"]
    /\ phase' = "stopping"
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, readAt, ends,
                   lost, turned, dvars>>

\* F-849: the app's account check says no right before a stop request, the first or one asked
\* again (Unanswered): the act fails, the move's phase is cleared, and the session runs on its
\* own account, untouched. Under BeginOnly the move asks at its begin only and goes on.
StopDeclined ==
    /\ up /\ ~Refresh /\ ~Fit(target) /\ Break # "BeginOnly" /\ record.status = "running"
    /\ phase = "clear" \/ (Unanswered /\ phase = "stopping")
    /\ phase' = "declined"
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record, readAt,
                   ends, lost, turned, dvars>>

\* The idle read: the session file says idle, so the turn and every
\* background command have ended (`shell` while one runs), and no row to the
\* session is sending. Under NoIdleRead it reads nothing; under ShellIsIdle
\* it takes `shell` for `idle`.
IdleRead ==
    /\ up /\ phase = "stopping" /\ record.status = "stopping" /\ readAt = 0 /\ Current # 0
    /\ ~Refresh
    /\ \/ Break = "NoIdleRead"
       \/ /\ turn = 0 /\ (bg = {} \/ Break = "ShellIsIdle")
          /\ Break = "StopWhileSending" \/ ~\E i \in Ids : row[i].st = "sending"
    /\ readAt' = Current
    /\ UNCHANGED <<up, restarts, work, transcript, phase, target, copied, resumedWith, record,
                   ends, lost, turned, dvars>>

\* The SIGTERM, a step of its own after the read, by the row's pid. A draft in the input box at
\* the read is lost with the process (a refresh's, under NoBoxRead); one typed after it is the
\* gap the header names.
Term ==
    /\ up /\ phase = "stopping" /\ record.status = "stopping" /\ readAt # 0 /\ readAt = Current
    /\ procs' = {IF p.pid = readAt THEN [p EXCEPT !.ending = TRUE] ELSE p : p \in procs}
    /\ phase' = "ending" /\ readAt' = 0
    /\ lost' = IF box = "draft" THEN lost \cup {[kind |-> "draft", id |-> 0]} ELSE lost
    /\ UNCHANGED <<up, restarts, level, nextPid, turn, bg, bgCount, delegates, prompts, msgs,
                   crashes, transcript, target, copied, resumedWith, record, ends,
                   turned, dvars>>

\* The process exits: by the SIGTERM, with whatever runs in it, or by a
\* crash once its stop was asked. A turn the SIGTERM cuts is lost to the
\* session but kept in the transcript; a background command the SIGTERM
\* ends is lost to the move (a crash would have ended it anyway). It
\* sends its SessionEnd, which may arrive at any later time.
Exits(p, why) ==
    /\ \/ why = "term" /\ p.ending
       \/ why = "crash" /\ ~p.ending /\ crashes < MaxCrashes /\ phase \in {"stopping", "ending"}
    /\ procs' = procs \ {p}
    /\ crashes' = IF why = "crash" THEN crashes + 1 ELSE crashes
    /\ lost' = IF why = "term"
                 THEN lost \cup {[kind |-> "bg", id |-> b.id] : b \in {c \in bg : c.pid = p.pid}}
                 ELSE lost
    /\ bg' = {b \in bg : b.pid # p.pid}
    /\ turn' = IF turn = p.pid THEN 0 ELSE turn
    /\ ends' = ends \cup {p.pid}
    /\ IF p.pid = Current THEN D!Exited(Main, why = "term") ELSE UNCHANGED dvars
    /\ UNCHANGED <<up, restarts, level, nextPid, bgCount, delegates, prompts, msgs, transcript,
                   phase, target, copied, resumedWith, record, readAt, turned>>

\* The old process has exited, so its transcript is final: copy it.
Copied ==
    /\ up /\ phase \in {"stopping", "ending"} /\ ~copied /\ ~Refresh
    /\ procs = {} \/ Break = "ResumeBeforeEnd"
    /\ transcript' = [transcript EXCEPT ![target] = transcript[Here]]
    /\ copied' = TRUE
    /\ UNCHANGED <<up, restarts, work, phase, target, resumedWith, record, readAt, ends, lost,
                   turned, dvars>>

\* What the check at a move's resume answers for account a (`usable:`): unknown while it cannot
\* tell (Unsure), else the app's flag or ok.
Answer(a) == IF a \in untold THEN "unknown" ELSE IF a \in flagged THEN "refused" ELSE "ok"

\* The move's resume reads the app's flag on its target first, at the resume and not only at
\* the pick (F-210): a drain and its stop may take the move's whole timeout. Under PickOnly it
\* is read at the pick alone. An unknown decides nothing: the Mover asks again.
TargetTaken ==
    \/ Answer(target) = "ok" /\ ~(Break = "CheckAfterStop" /\ ~Fit(target))
    \/ Break = "PickOnly"

\* A refusal, or an unknown once the resume's deadline has passed (F-211): taken as a refusal.
TakenAsRefused(a) == Answer(a) = "refused" \/ (Answer(a) = "unknown" /\ waited)

\* The resume's launch is asked once the check took the account (F-212): the app's `launch:`,
\* then Mailbox.launch's mark, or the own word first. While it answers unknown it marks no row,
\* stores no word and resumes nothing; a row it marked already goes with the resume.
Launches == ~unlaunched

\* The resume on account a is refused: by the check, or by its launch unknown past the same
\* deadline (under FlagOnlyWait the launch's unknown has none).
ResumeRefusedApart(a) ==
    \/ TakenAsRefused(a)
    \/ Answer(a) = "ok" /\ unlaunched /\ waited /\ Break # "FlagOnlyWait"
    \/ Answer(a) = "ok" /\ unanswered /\ waited
    \* Under ExistsIsRefusal, Sessions' `{:exists, "starting"}` is taken as the account's refusal
    \* (F-829): the move goes back, then leaves the row down, while its start may come up.
    \/ Starting /\ Break = "ExistsIsRefusal"

\* Nothing after the stop asks the app's account check (F-849): the target's yes before the stop
\* is final for the move, and the way back never asks. Under CheckAfterStop the resume and the
\* way back ask it as they ask `usable:`, and a no refuses the resume.
ResumeRefused(a) == ResumeRefusedApart(a) \/ (Break = "CheckAfterStop" /\ ~Fit(a))

\* The first row due is marked by launch before the resume (Mailbox.launch),
\* once the old process is gone: the row is free, no longer stopping.
LaunchMarked(i) ==
    /\ up /\ phase \in {"stopping", "ending"} /\ copied /\ procs = {} /\ TargetTaken /\ Launches
    /\ ~Starting
    /\ Mailbox(D!Mark(i, "launch"))

\* Resume on account a, with --resume; the row names the new process, whose
\* turn has not ended yet. The session starts from a's transcript.
NewProcOn(a) ==
    \* Sessions runs one call at a time: while it holds a start it read in time, no other
    \* start of the row is taken (F-829).
    /\ inflight # "taken"
    /\ nextPid' = nextPid + 1
    /\ procs' = procs \cup {[pid |-> nextPid + 1, account |-> a, ending |-> FALSE]}
    /\ record' = [pid |-> nextPid + 1, account |-> a, status |-> "running"]
    /\ resumedWith' = transcript[a]
    /\ phase' = "moved" /\ turned' = FALSE
    /\ UNCHANGED <<up, restarts, level, turn, bg, bgCount, delegates, prompts, msgs, crashes,
                   transcript, target, copied, readAt, ends, lost>>

NewProc == NewProcOn(target)

\* The resume carries the row marked by launch as its prompt.
ResumedWith(i) ==
    /\ up /\ phase \in {"stopping", "ending"} /\ copied /\ procs = {} /\ TargetTaken
    /\ ~Starting
    /\ D!Launch(i, nextPid + 1)
    /\ NewProc

\* A resume with no prompt, when no row to the session is due or in flight: never a headless
\* one's (under BareHeadless it is).
ResumedBare ==
    /\ up /\ phase \in {"stopping", "ending"} /\ copied /\ TargetTaken /\ Launches
    /\ ~Starting
    /\ ~Headless \/ Break = "BareHeadless"
    /\ procs = {} \/ Break = "ResumeBeforeEnd"
    /\ \/ Break \in {"ResumeBeforeEnd"}
       \/ ~\E i \in Ids : row[i].st \in {"due", "sending"}
    /\ NewProc
    /\ UNCHANGED dvars

Resumed == ResumedBare \/ \E i \in Ids : ResumedWith(i)

\* The target flagged since the pick, or its check or its launch unknown past the resume's
\* deadline: the move goes back to its own account, where its transcript is, as for a copy or a
\* resume refused there (the Mover's back/3). A limited session's is Back. The move's target is
\* its own account from then (`move_to`), and the way back writes a deadline of its own (F-581):
\* the target's has passed, so its first unknown would otherwise leave the row down at once.
\* Under NoWayBack there is none: Stranded takes the target's refusal.
MoveBack ==
    /\ up /\ phase \in {"stopping", "ending"} /\ copied /\ procs = {} /\ ~AtLimit /\ NotStarting
    /\ target # Here /\ ResumeRefused(target) /\ Break \notin {"PickOnly", "NoWayBack"}
    /\ target' = Here /\ back' = TRUE /\ waited' = FALSE /\ unanswered' = FALSE
    /\ UNCHANGED <<up, restarts, work, transcript, phase, copied, resumedWith, record, readAt,
                   ends, lost, turned, dvars, lvars, flagged, untold, unlaunched, drainPast,
                   escalated, due, dueFor, turnNo, check, cvars, told, sid, inflight, inflightTo,
                   stuck, fvars>>

\* A move ended with no process writes its row back resumable (F-692, the Mover's
\* left_stopped/3): `stopped`, with its session id, on an account that has its transcript. Under
\* ClearsSession the row stays as its refused resume wrote it.
LeftResumable == sid' = (sid \/ Break # "ClearsSession")

\* Its own account flagged too, or its check or its launch unknown past the way back's deadline:
\* no process of it runs, the row left down with the reason (the unknown that ran out), an act
\* `move` failed `stranded` in the fault ledger, and the parent told, the message naming both
\* accounts and both reasons (F-581; under Untold no one is). The row is written back resumable.
Stranded ==
    /\ up /\ phase \in {"stopping", "ending"} /\ copied /\ procs = {} /\ ~AtLimit /\ NotStarting
    /\ target = Here \/ Break = "NoWayBack"
    /\ ResumeRefused(target) /\ Break # "PickOnly"
    /\ ~\E i \in Ids : row[i].st = "sending"
    /\ phase' = "failed" /\ told' = (Break # "Untold") /\ LeftResumable
    /\ stuck' = (Break = "StrandedMoving")
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record, readAt,
                   ends, lost, turned, dvars, lvars, outer, cvars, back, inflight, inflightTo,
                   unanswered, fvars>>

\* Sessions refused the resume's hold (the name's last scope unit still loaded, F-573) after it
\* wrote the resume's row: `refused`, its `session_id` empty, the id only in its `resume` column
\* (F-692). The Mover asks again with the id the row keeps, `session_id` or `resume`, so no
\* resume of it goes out with none. Only where a resume may be refused here (Flags, Unsure).
ResumeRowRefused ==
    /\ up /\ (Flags \/ Unsure) /\ sid
    /\ phase \in {"stopping", "ending"} /\ copied /\ procs = {}
    /\ sid' = FALSE
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, cvars, back, told, svars>>

\* A headless resume with no row due or in flight (F-193): the Mover stores a word of its own
\* first, a notice under the move's key, once per move; the resume then carries it.
OwnWord ==
    /\ up /\ Headless /\ ~ownWord /\ Break # "BareHeadless" /\ Launches
    /\ phase \in {"stopping", "ending"} /\ copied /\ procs = {} /\ ~Starting
    /\ ~\E i \in Ids : row[i].st \in {"due", "sending"}
    /\ ownWord' = TRUE
    /\ \E s \in Senders : D!Store(D!NextId, s, Main, "msg")
    /\ UNCHANGED <<up, restarts, work, mover, hitPid, word>>

\* The resume's deadline passes (F-211): written on the row when it takes the phase `resuming`,
\* once per move, so a way back keeps it and a restart reads it. Only an unknown, the check's or
\* the launch's, reads it, so it passes only with Unsure. Under NoResumeWait it never passes.
ResumeWaitEnds ==
    /\ Unsure \/ Slow
    /\ phase \in {"stopping", "ending"} /\ copied /\ ~waited
    /\ Break # "NoResumeWait"
    /\ waited' = TRUE
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, unlaunched,
                   drainPast, escalated, due, dueFor, turnNo, check, cvars, wvars, svars>>

-----------------------------------------------------------------------------
(* A slow launch (Slow, F-687) *)

\* The move's resume on its target answered unknown by Sessions, its call's bound passed. The
\* call carries the Mover's deadline, which has passed by the time the unknown comes, so either
\* Sessions took it and wrote its row `starting` (the process may still come up), or it will
\* refuse it `caller_gone` and start nothing. Under NoCallerDeadline the call may still wait in
\* Sessions' mailbox, unseen, and be taken later. Either way the Mover read no answer.
ResumeLost ==
    /\ Slow /\ up /\ phase \in {"stopping", "ending"} /\ copied /\ procs = {} /\ ~Starting
    /\ TargetTaken /\ Launches /\ ~Headless
    /\ ~\E i \in Ids : row[i].st \in {"due", "sending"}
    /\ inflightTo' = target /\ unanswered' = TRUE
    /\ \/ /\ inflight' = "starting" /\ stall' \in StallChoices
          /\ record' = [pid |-> 0, account |-> Here, status |-> "starting"]
       \/ inflight' = "none" /\ UNCHANGED <<record, stall>>
       \/ inflight' = "queued" /\ Break = "NoCallerDeadline" /\ UNCHANGED <<record, stall>>
       \* F-829: Sessions read it in time and still runs the start's steps; no row yet.
       \/ inflight' = "taken" /\ UNCHANGED <<record, stall>>
    /\ UNCHANGED <<up, restarts, work, transcript, phase, target, copied, resumedWith, readAt,
                   ends, lost, turned, dvars, lvars, outer, cvars, wvars, stuck, lateRow,
                   settledAs, settledOn>>

\* F-829: the start's steps end and Sessions checks its caller's deadline again, just before
\* the row, inside the row's own write: Sessions reads the clock after BEGIN IMMEDIATE holds the
\* write lock, and rolls back when the deadline has passed. A check before the write would not
\* do, since the write itself may wait up to `Store.busy_bound/0` for the lock and land late. So
\* the check and the write are one step here. The caller read unknown, so its deadline has
\* passed: nothing is written, and the row
\* stays free, as the Mover read it. Under LateRows (the code before F-829, one check as the call
\* was read) the row is written `starting` now, after the Mover read it free and went on.
Written ==
    /\ up /\ inflight = "taken"
    /\ IF LateRows
       THEN /\ inflight' = "starting" /\ stall' \in StallChoices /\ lateRow' = TRUE
            /\ record' = [pid |-> 0, account |-> Here, status |-> "starting"]
       ELSE inflight' = "none" /\ UNCHANGED <<record, stall, lateRow>>
    /\ UNCHANGED <<up, restarts, work, transcript, phase, target, copied, resumedWith, readAt,
                   ends, lost, turned, dvars, lvars, outer, cvars, wvars, inflightTo, unanswered,
                   stuck, settledAs, settledOn>>

\* F-829: the resume's bound passes while the row is still `starting` (a start that stands at a
\* dialog). The move ends `standing`: its act fails, naming the row's status and account (and the
\* dialog, left abstract), and the Mover starts nothing, since the start stands. Under
\* NoStartBound the move waits for ever; under StartOverStanding it resumes at home over it.
\* Its parent is told, naming the row's status, its account and its dialog (F-581's rule for a
\* move's end); under StandsSilently no one is told. The row keeps no move phase (`stuck` stays
\* FALSE), so it can be stopped, resumed or moved again.
StartBound ==
    /\ up /\ phase \in {"stopping", "ending"} /\ copied /\ procs = {} /\ Starting /\ waited
    /\ Break # "NoStartBound"
    /\ IF Break = "StartOverStanding"
       THEN /\ NewProcOn(Here) /\ phase' = "moved" /\ resumedWith' = transcript[Here]
            /\ turned' = FALSE
            /\ UNCHANGED <<up, restarts, level, turn, bg, bgCount, delegates, prompts, msgs,
                           crashes, transcript, target, copied, readAt, ends, lost, svars,
                           wvars>>
       ELSE /\ phase' = "standing" /\ settledAs' = "failed" /\ settledOn' = Here
            /\ told' = (told \/ Break # "StandsSilently")
            /\ UNCHANGED <<back, sid>>
            /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record,
                           readAt, ends, lost, turned, inflight, inflightTo, unanswered, stuck,
                           stall, lateRow>>
    /\ UNCHANGED <<dvars, lvars, outer, cvars>>

\* Sessions takes a call that waited in its mailbox (only under NoCallerDeadline): it starts the
\* process while the row is free, and refuses it otherwise (Sessions' own `{:exists, status}`).
SessionsTakes ==
    /\ up /\ inflight = "queued"
    /\ IF procs = {} /\ ~Starting
       THEN /\ inflight' = "starting" /\ stall' \in StallChoices
            /\ record' = [pid |-> 0, account |-> Here, status |-> "starting"]
       ELSE inflight' = "none" /\ UNCHANGED <<record, stall>>
    /\ UNCHANGED <<up, restarts, work, transcript, phase, target, copied, resumedWith, readAt,
                   ends, lost, turned, dvars, lvars, outer, cvars, wvars, inflightTo, unanswered,
                   stuck, lateRow, settledAs, settledOn>>

\* The start Sessions held comes up on its account: the row names the new process. A move
\* waiting on it adopts it, as it does any row running there (the Mover's resuming/2), on either
\* account (F-829): on the old target after a way back its act settles moved, naming that
\* account; at home it settles failed and back, never moved. Nothing is launched again. Under
\* AdoptOnTargetOnly only a start on the move's target ends it; under MovedAtHome one adopted at
\* home settles moved. A start that stands (`stall`) never comes up.
Adopted == phase \in {"stopping", "ending"} /\ (inflightTo = target \/ Break # "AdoptOnTargetOnly")

LateUp ==
    /\ up /\ inflight = "starting" /\ ~stall
    /\ inflight' = "none"
    /\ nextPid' = nextPid + 1
    /\ procs' = procs \cup {[pid |-> nextPid + 1, account |-> inflightTo, ending |-> FALSE]}
    /\ record' = [pid |-> nextPid + 1, account |-> inflightTo, status |-> "running"]
    /\ resumedWith' = transcript[inflightTo]
    /\ phase' = IF Adopted THEN "moved" ELSE phase
    /\ settledAs' = IF ~Adopted THEN settledAs
                    ELSE IF inflightTo # Home \/ Break = "MovedAtHome" THEN "moved"
                    ELSE "back"
    /\ settledOn' = IF Adopted THEN inflightTo ELSE settledOn
    /\ turned' = FALSE
    /\ UNCHANGED <<up, restarts, level, turn, bg, bgCount, delegates, prompts, msgs, crashes,
                   transcript, target, copied, readAt, ends, lost, dvars, lvars, outer, cvars,
                   wvars, inflightTo, unanswered, stuck, stall, lateRow>>

\* The start Sessions held is refused at its deadline: the row is free again, and the Mover asks
\* again (an unknown of the resume, past the deadline a refusal).
LateFails ==
    /\ up /\ inflight = "starting" /\ ~stall
    /\ inflight' = "none"
    /\ record' = [record EXCEPT !.status = "ended"]
    /\ UNCHANGED <<up, restarts, work, transcript, phase, target, copied, resumedWith, readAt,
                   ends, lost, turned, dvars, lvars, outer, cvars, wvars, inflightTo, unanswered,
                   stuck, fvars>>

\* A plain resume of a row left down (Delegates' `resume` by its parent, or Mains' by a person),
\* once asked: on the account its row names, where its conversation is, while that is usable and
\* the launch answers. Sessions starts it only while its row is free. Its own unknowns are
\* Start.tla's. Under StrandedMoving the row kept its move phase, which every resume refuses.
PlainResume ==
    /\ up /\ phase = "failed" /\ ~AtLimit /\ ~stuck /\ sid
    /\ procs = {} /\ ~Starting /\ inflight = "none"
    /\ Launches /\ ~Refused(Here)
    /\ ~\E i \in Ids : row[i].st = "sending"
    /\ NewProcOn(Here)
    /\ UNCHANGED dvars

SlowNext == ResumeLost \/ SessionsTakes \/ LateUp \/ LateFails \/ Written \/ StartBound

-----------------------------------------------------------------------------
(* A limited session's move (Limited, F-191) *)

\* The turn ends at the usage limit: the account is at its limit, the turn's rows have its
\* result (the limit's line, or a headless stream's result at the limit), and no Stop hook
\* connects a waiter (the turn is `limited`, not ended). So the move's SIGTERM cuts no row's
\* turn: the word to go on is that turn's from then. Once per behavior.
HitLimit(p) ==
    /\ Limited /\ hitPid = 0 /\ phase = "idle" /\ turn = p.pid /\ p.pid = Current
    /\ turn' = 0 /\ hitPid' = p.pid
    /\ level' = [level EXCEPT ![p.account] = Limit]
    /\ D!Result(Main)
    /\ UNCHANGED <<up, restarts, procs, nextPid, bg, bgCount, delegates, prompts, msgs, crashes,
                   mover, word, ownWord>>

\* The process ends at its limit before any move: a headless one exits at once, or a person
\* exits. Its SessionEnd makes the row ended.
ExitsAtLimit(p) ==
    /\ AtLimit /\ phase = "idle" /\ p.pid = Current /\ ~p.ending
    /\ procs' = procs \ {p}
    /\ bg' = {b \in bg : b.pid # p.pid}
    /\ turn' = IF turn = p.pid THEN 0 ELSE turn
    /\ ends' = ends \cup {p.pid}
    /\ D!Exited(Main, FALSE)
    /\ UNCHANGED <<up, restarts, level, nextPid, bgCount, delegates, prompts, msgs, crashes,
                   transcript, phase, target, copied, resumedWith, record, readAt, lost, turned,
                   lvars>>

\* The healer stores the word to go on first, under its key, once per limit: held while the
\* process is limited, the first row of the move's resume.
WordStored ==
    /\ up /\ AtLimit /\ ~word
    /\ word' = TRUE
    /\ \E s \in Senders : D!Store(D!NextId, s, Main, "msg")
    /\ UNCHANGED <<up, restarts, work, mover, hitPid, ownWord>>

\* Limit.tla's Away and MoveAct: the limit's move, once the word is stored (under WordAfter,
\* before). A live process is drained and stopped; one already gone skips both, its row free.
LimitMove ==
    /\ up /\ Limited /\ AtLimit /\ phase = "idle" /\ ~Refresh
    /\ ~Calls \/ taken
    /\ word \/ Break = "WordAfter"
    /\ \E a \in Accounts \ {Here} : level[a] = Ok /\ a \notin flagged /\ target' = a
    /\ phase' = IF Current = 0 THEN "ending" ELSE "draining"
    /\ UNCHANGED <<up, restarts, work, transcript, copied, resumedWith, record, readAt, ends,
                   lost, turned, dvars, lvars>>

\* The copy or the resume refused on the other account, the old process gone: a limited
\* session stays gone, a person's limit prompt, never resumed into its limit (under
\* BackIntoLimit it is, on its own account, as a move of a session not at a limit goes back).
Back ==
    /\ up /\ Limited /\ AtLimit /\ phase \in {"stopping", "ending"} /\ procs = {}
    /\ ~\E i \in Ids : row[i].st = "sending"
    /\ IF Break = "BackIntoLimit"
       THEN NewProcOn(Here) /\ UNCHANGED <<dvars, lvars, sid>>
       ELSE /\ phase' = "failed" /\ LeftResumable
            /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record,
                           readAt, ends, lost, turned, dvars, lvars>>

\* Back is apart: it writes the row back resumable (`sid`).
LimitNext ==
    \/ \E p \in procs : HitLimit(p) \/ ExitsAtLimit(p)
    \/ WordStored \/ LimitMove

-----------------------------------------------------------------------------
(* A resume of the session once its process ended by itself (Resumes) *)

\* The row's process ends while no move runs: a person's /exit, or a crash.
\* Its SessionEnd makes the row stopped. Counted with the crashes.
EndsAlone(p) ==
    /\ Resumes /\ phase \in {"idle", "moved"} /\ p.pid = Current /\ ~p.ending
    /\ crashes < MaxCrashes /\ crashes' = crashes + 1
    /\ procs' = procs \ {p}
    /\ bg' = {b \in bg : b.pid # p.pid}
    /\ turn' = IF turn = p.pid THEN 0 ELSE turn
    /\ ends' = ends \cup {p.pid}
    /\ phase' = "stopped"
    /\ D!Exited(Main, FALSE)
    /\ UNCHANGED <<up, restarts, level, nextPid, bgCount, delegates, prompts, msgs, transcript,
                   target, copied, resumedWith, record, readAt, lost, turned>>

\* Mains.resume_main takes up a stopped row, once a row still sending settled: one whose
\* process ended by itself, or a main session's a move left with no process and wrote back
\* resumable (F-692). A limited one's is the limit's healer's (Limit.tla).
Resuming ==
    /\ up /\ record.status = "ended" /\ procs = {}
    /\ phase = "stopped" \/ (phase = "failed" /\ Resumes /\ sid /\ ~AtLimit /\ ~stuck)
    /\ ~\E i \in Ids : row[i].st = "sending"

\* On the account the row names, where the conversation is, while it is not refused: it has
\* room and the app does not flag it (under ResumeInPlace, whether or not it is refused).
ResumeHere ==
    /\ Resuming /\ Break # "ResumeOnPicked"
    /\ ~Refused(Here) \/ Break = "ResumeInPlace"
    /\ NewProcOn(Here)
    /\ UNCHANGED dvars

\* The picked account first takes a copy, in the same act. With two accounts it is the other.
Away == CHOOSE a \in Accounts : a # Here
CopyAsked ==
    /\ Resuming /\ Break # "ResumeOnPicked"
    /\ target' = Away /\ phase' = "copying"
    /\ UNCHANGED <<up, restarts, work, transcript, copied, resumedWith, record, readAt, ends,
                   lost, turned, dvars>>

\* F-1093: its account refused and the other with room, a main's resume asks before the copy.
\* `wait` is kept for this refusal (under AskAgain it is asked again).
Asked ==
    /\ Resuming /\ Refused(Here) /\ ~Refused(Away) /\ Break \notin {"ResumeOnPicked", "NoYes"}
    /\ question = "none" \/ (Break = "AskAgain" /\ question = "wait")
    /\ question' = "open"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, agreed>>

AnswerWait ==
    /\ up /\ question = "open" /\ question' = "wait"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, agreed>>

\* A yes goes to the account the prompt names, whose room is read again now (under StaleYes it is
\* not). With none the prompt stays as it is and says why: no step.
AnswerYes ==
    /\ question = "open" /\ (~Refused(Away) \/ Break = "StaleYes")
    /\ CopyAsked /\ question' = "none" /\ agreed' = Away

\* A person who names the account in the resume has said yes, whatever the prompt is at.
Named == ~Refused(Away) /\ CopyAsked /\ question' = "none" /\ agreed' = Away

\* Under NoYes the framework picks and goes, as before F-1093.
Unasked ==
    /\ Break = "NoYes" /\ Refused(Here) /\ ~Refused(Away)
    /\ CopyAsked /\ UNCHANGED qvars

\* The copy, as the Mover's: the whole transcript, the process being gone.
ResumeCopy ==
    /\ up /\ phase = "copying"
    /\ transcript' = [transcript EXCEPT ![target] = transcript[Here]]
    /\ copied' = TRUE /\ phase' = "copied"
    /\ UNCHANGED <<up, restarts, work, target, resumedWith, record, readAt, ends, lost, turned,
                   dvars>>

\* Then the resume on the picked account, under the same session id.
ResumeCopied ==
    /\ up /\ phase = "copied" /\ procs = {}
    /\ ~\E i \in Ids : row[i].st = "sending"
    /\ NewProcOn(target)
    /\ UNCHANGED dvars

\* The copy refused, or the act cut by a restart (its start row refused at its
\* deadline): the row stays stopped on its own account, refused with the reason.
CopyRefused ==
    /\ phase \in {"copying", "copied"}
    /\ phase' = "stopped"
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record, readAt,
                   ends, lost, turned, dvars>>

\* Under ResumeOnPicked: the resume runs on the account picked by allowance,
\* whether or not the conversation is there.
ResumePicked ==
    /\ Resuming /\ Break = "ResumeOnPicked"
    /\ \E a \in Accounts : ~Refused(a) /\ NewProcOn(a)
    /\ UNCHANGED dvars

\* A resume that waits goes on by itself once its own account is usable: its reset, its login.
WaitEnds == question # "none" /\ Break # "WaitsForPerson" /\ ResumeHere

Resume ==
    \/ Closes(ResumeHere) \/ Closes(ResumeCopied) \/ Closes(CopyRefused) \/ Closes(ResumePicked)
    \/ Closes(PlainResume) \/ Kept(ResumeCopy)
    \/ KeptButAsk(Asked) \/ KeptButAsk(AnswerWait) \/ KeptButAsk(AnswerYes)
    \/ KeptButAsk(Named) \/ KeptButAsk(Unasked)

\* The app flags an account, or lifts its flag, at any time; nothing else changes (F-207).
AppFlags ==
    /\ Flags
    /\ \E a \in Accounts : flagged' = IF a \in flagged THEN flagged \ {a} ELSE flagged \cup {a}
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, untold, unlaunched, waited,
                   drainPast, escalated, due, dueFor, turnNo, check, cvars, wvars, svars>>

\* The check cannot tell for an account (`claude auth status` cannot, say), or tells again, at
\* any time; it may never tell again (F-211).
CheckUnsure ==
    /\ Unsure
    /\ \E a \in Accounts : untold' = IF a \in untold THEN untold \ {a} ELSE untold \cup {a}
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, unlaunched, waited,
                   drainPast, escalated, due, dueFor, turnNo, check, cvars, wvars, svars>>

\* The resume's launch cannot answer yet (a part the app's launch needs has not started, Mailbox
\* cannot mark, the own word cannot be stored), or answers again, at any time; it may never
\* answer again (F-212).
LaunchUnsure ==
    /\ Unsure
    /\ unlaunched' = ~unlaunched
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, waited,
                   drainPast, escalated, due, dueFor, turnNo, check, cvars, wvars, svars>>

\* The app's account check answers ok, no, or broken for an account, at any time (F-849): the
\* app's own sign changes, and a check may raise or pass its bound.
AppChecks ==
    /\ Checks
    /\ \E a \in Accounts : \E v \in {"ok", "no", "broken"} \ {check[a]} :
         check' = [check EXCEPT ![a] = v]
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, unlaunched, waited,
                   drainPast, escalated, due, dueFor, turnNo, cvars, wvars, svars>>

-----------------------------------------------------------------------------
(* The drain's bound (Endless, F-690) *)

\* From the drain to the SIGTERM: what the drain's bound covers.
DrainPhases == {"draining", "clear", "stopping"}

\* What holds the drain that the agent started: a background command of the process the row
\* names. Its turn holds it too, and ends by itself.
Blockers == {b \in bg : b.pid = Current}
TurnHolds == turn # 0 /\ turn = Current
Blocked == Blockers # {} \/ TurnHolds

\* The drain's bound passes: the clock, once per move. The Mover writes it with the phase, so a
\* restart reads it. Under UnboundedDrain the drain has none.
DrainBoundPasses ==
    /\ Endless /\ phase \in DrainPhases /\ ~drainPast /\ Break # "UnboundedDrain"
    /\ drainPast' = TRUE
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, unlaunched, waited,
                   escalated, due, dueFor, turnNo, check, cvars, wvars, svars>>

\* Past the bound with a blocker still there, the Mover escalates, once per move: the agent is
\* told what holds the move and asked to end or detach it, and the operator's `drain_blocked`
\* names it. Nothing here ends a process.
Escalates ==
    /\ up /\ drainPast /\ ~escalated /\ phase \in DrainPhases /\ Blocked
    /\ escalated' = TRUE
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, unlaunched, waited,
                   drainPast, due, dueFor, turnNo, check, cvars, wvars, svars>>

\* The move's own deadline passes: the clock, once per move, after the drain's bound.
DeadlinePasses ==
    /\ phase \in DrainPhases /\ drainPast /\ due = "none"
    /\ due' = "past"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, unlaunched, waited,
                   drainPast, escalated, dueFor, turnNo, check, cvars, wvars, svars>>

\* F-926: past its deadline an escalated move waits for the agent's commands with no bound. The
\* end of one begins a turn (BgEnds), which holds the move too. That turn gets a bound of its
\* own, written on the row at the first step that finds it, with the turn's name. A turn may end
\* and the next begin with no step between them, so a turn of another name gets a new bound
\* (under TurnBoundUnnamed it does not).
TurnBound ==
    /\ up /\ phase \in DrainPhases /\ escalated /\ TurnHolds
    /\ Break # "LateTurnWaits"
    /\ \/ due = "past"
       \/ /\ due \in {"turn", "over"} /\ dueFor # turnNo
          /\ Break \notin {"TurnBoundUnnamed", "TurnBoundOnce"}
    /\ due' = "turn" /\ dueFor' = turnNo
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, unlaunched, waited,
                   drainPast, escalated, turnNo, check, cvars, wvars, svars>>

\* The clock passes that turn's bound.
TurnBoundPasses ==
    /\ phase \in DrainPhases /\ due = "turn"
    /\ due' = "over"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, unlaunched, waited,
                   drainPast, escalated, dueFor, turnNo, check, cvars, wvars, svars>>

\* A step that finds no turn takes the bound away: only commands hold the move, or nothing does.
\* The next turn gets its own. Under TurnBoundOnce the first turn's bound stands for them all.
TurnBoundEnds ==
    /\ up /\ phase \in DrainPhases /\ due \in {"turn", "over"} /\ ~TurnHolds
    /\ Break # "TurnBoundOnce"
    /\ due' = "past" /\ dueFor' = 0
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, flagged, untold, unlaunched, waited,
                   drainPast, escalated, turnNo, check, cvars, wvars, svars>>

\* The move is given up while the session runs, and the session runs on its own account: at its
\* deadline when it did not escalate, and else at the bound of a turn that still holds it. Under
\* LateTurnEnds (the code before F-926) any turn past the deadline ends an escalated move. Not
\* once the idle read is made, since the SIGTERM follows it.
DrainGivesUp ==
    /\ up /\ Endless /\ phase \in DrainPhases /\ readAt = 0
    /\ \/ due = "past" /\ ~escalated /\ Blocked
       \/ due = "over" /\ TurnHolds /\ (dueFor = turnNo \/ Break = "TurnBoundUnnamed")
       \/ due = "past" /\ TurnHolds /\ Break = "LateTurnEnds"
    /\ phase' = "gaveup"
    /\ record' = [record EXCEPT !.status = "running"]
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, readAt, ends, lost,
                   turned, dvars>>

\* The operator cancels a move while it drains (the code allows it before the escalation too):
\* the move ends refused, and the session runs on its own account. Not once the idle read is
\* made, since the SIGTERM follows it.
Canceled ==
    /\ up /\ Endless /\ phase \in DrainPhases /\ readAt = 0
    /\ phase' = "canceled"
    /\ record' = [record EXCEPT !.status = "running"]
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, readAt, ends, lost,
                   turned, dvars>>

-----------------------------------------------------------------------------
(* A stop with no answer (Unanswered, F-827) *)

\* A step of these leaves every variable of the other parts as it is.
U(A) == A /\ UNCHANGED <<lvars, outer, cvars, wvars, svars, hvars, qvars>>

\* Sessions' stop answers unknown with its row still running: its first write met the busy
\* store, so no SIGTERM went, or the Mover's bound passed with the request still in Sessions'
\* queue. The Mover's phase says stopping all the same.
StopUnanswered ==
    /\ Unanswered /\ up /\ phase = "clear" /\ record.status = "running"
    /\ Fit(target) \/ Break = "BeginOnly"
    /\ phase' = "stopping"
    /\ queued' \in BOOLEAN
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record, readAt,
                   ends, lost, turned, dvars, twice>>

\* The Mover's own timer, a step after an answer that was not done: it reads the row, and while
\* Sessions' status is running it asks the stop again, which writes stopping (StopAsked). The
\* Mover's row says stopping until the process is gone, through this spec's `ending` too. Under
\* TermAgain it asks on the answer alone, so it asks a stop whose SIGTERM went (`twice`).
\* This spec folds a stop refused by a reading of the turn into IdleRead, which waits with the
\* row stopping for the turn and the background commands to end. The code reads the turn before
\* it writes, so such a stop leaves its row running (F-1086), and the Mover asks again at the reader's cue (registry, stream)
\* that the end of the turn, the dialog or the command sends: the step that enables IdleRead
\* here. So the code's timer stands only where no such cue comes: an unknown answer, a reading
\* that failed (unread), no blocker at all, or a row sending or a call, whose end is a cue that
\* is not evidence.
StopAskedAgain ==
    /\ Unanswered /\ up /\ phase \in {"stopping", "ending"} /\ Current # 0
    /\ record.status = "running" \/ Break = "TermAgain"
    /\ Fit(target) \/ Break = "BeginOnly"
    /\ record' = [record EXCEPT !.status = "stopping"]
    /\ twice' = (twice \/ \E p \in procs : p.ending)
    /\ UNCHANGED <<up, restarts, work, transcript, phase, target, copied, resumedWith, readAt,
                   ends, lost, turned, dvars, queued>>

\* The move's bound passes while Sessions' row still runs: the act fails, the Mover's phase is
\* cleared, and the session runs on its own account (`give_up/3`). A row stopping is Sessions'
\* stop, and the move waits for its exit.
StopGivesUp ==
    /\ Unanswered /\ up /\ phase = "stopping" /\ record.status = "running"
    /\ phase' = "gaveup"
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record, readAt,
                   ends, lost, turned, dvars, uvars>>

\* Sessions reads a queued stop. Its caller's deadline passed when the caller read unknown, so
\* it is refused (`caller_gone`) and changes nothing. Under LateStop it is honored, after the
\* give-up too.
LateStopRead ==
    /\ Unanswered /\ up /\ queued
    /\ queued' = FALSE
    /\ IF Break = "LateStop" /\ record.status = "running" /\ Current # 0
         THEN record' = [record EXCEPT !.status = "stopping"]
         ELSE UNCHANGED record
    /\ UNCHANGED <<up, restarts, work, transcript, phase, target, copied, resumedWith, readAt,
                   ends, lost, turned, dvars, twice>>

UnansweredNext == U(StopUnanswered \/ StopAskedAgain \/ StopGivesUp \/ LateStopRead)

-----------------------------------------------------------------------------
(* The move's call (Calls, F-573) *)

\* A person, the limit's healer or a peer main session calls for the move while none runs. With
\* SelfCall the session calls it itself, from a turn of its current process (F-685).
Pressed ==
    /\ Calls /\ press = "none" /\ phase = "idle"
    /\ press' = "waiting"
    /\ IF SelfCall THEN Current # 0 /\ turn = Current /\ callerPid' = Current
                   ELSE UNCHANGED callerPid
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, taken, held, act, wvars,
                   svars>>

\* A slow step of the Mover, of this move or another, starts or ends: the account's check, the
\* copy, the app's launch. In the design it runs in a task and holds that task alone; under
\* StepInCall it holds the Mover's own process.
Holds ==
    /\ Calls
    /\ held' = ~held
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, press, taken, callerPid, act,
                   wvars, svars>>

InProcess == held /\ Break = "StepInCall"

\* The Mover takes the call: the act claimed and the answer carrying it, or, with a move under
\* way, the refusal. A call taken after its caller gave up begins nothing (under StepInCall it
\* claims the act all the same).
Taken ==
    /\ up /\ ~InProcess /\ ~taken
    /\ press = "waiting" \/ (press = "gaveup" /\ Break = "StepInCall")
    /\ taken' = (phase = "idle")
    /\ act' = IF phase = "idle" THEN "open" ELSE act
    /\ press' = IF press = "waiting" THEN "answered" ELSE press
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, held, callerPid, wvars, svars>>

\* The caller's bound passes only while a step holds the Mover's process: the Mover's own work
\* for a call is shorter than the bound.
GivesUp ==
    /\ press = "waiting" /\ InProcess
    /\ press' = "gaveup"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, taken, held, callerPid, act,
                   wvars, svars>>

\* The move has ended, the session running on one account or left down: the Mover settles the
\* act it claimed (F-685).
MoveEnded == phase \in {"moved", "failed", "reverted", "gaveup", "standing", "declined"}

ActSettles ==
    /\ up /\ act = "open" /\ MoveEnded
    /\ act' = "settled"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, press, taken, held, callerPid,
                   wvars, svars>>

\* ClaimDiesWithCaller: the act is held by the caller's call, so the end of the caller's
\* process settles it, as Acts.interrupt settles the claims of a part that restarted.
CallerCut ==
    /\ Break = "ClaimDiesWithCaller" /\ act = "open"
    /\ callerPid # 0 /\ callerPid \notin Pids
    /\ act' = "settled"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, press, taken, held, callerPid,
                   wvars, svars>>

CallNext == Pressed \/ Holds \/ Taken \/ GivesUp \/ ActSettles \/ CallerCut

\* Sessions ends the row only when the hook names the row's process.
SessionEndArrives(pid) ==
    /\ up /\ pid \in ends
    /\ ends' = ends \ {pid}
    /\ record' = IF pid = record.pid \/ Break = "LateEndEndsNew"
                   THEN [record EXCEPT !.status = "ended"] ELSE record
    /\ UNCHANGED <<up, restarts, work, transcript, phase, target, copied, resumedWith, readAt,
                   lost, turned, dvars>>

-----------------------------------------------------------------------------
(* A handover's refresh (Refresh, F-788) *)

\* A person types into the input box of the live process, or clears it (sends it as a prompt,
\* which is PromptSent, or erases it), at any time. A draft typed after the stop's read is the
\* gap: `late`.
BoxTyped ==
    /\ Refresh /\ box = "empty" /\ \E p \in Live : p.pid = Current
    /\ box' = IF readAt = Current THEN "late" ELSE "draft"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, cvars, wvars, svars, prog,
                   asked, refused, reasons, reported, verifyPast, copyTo, copyBack,
                   begin, beginPast>>

BoxCleared ==
    /\ Refresh /\ box # "empty"
    /\ box' = "empty"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, cvars, wvars, svars, prog,
                   asked, refused, reasons, reported, verifyPast, copyTo, copyBack,
                   begin, beginPast>>

\* The queue calls the refresh (Handover.tla), a call of its own: same account, no pick, no
\* copy, no drain; a switch's target is the other account, which its pick reads usable. With
\* Calls it is the act the Mover claimed. Sessions' row says stopping. Its begin asks the app's
\* account check on its target, its own account too: a restart there may lose the feature as
\* well (F-849).
RefreshAsked ==
    /\ Refresh /\ up /\ phase = "idle" /\ ~asked /\ (~Calls \/ taken)
    /\ Current # 0 /\ record.status = "running" /\ RefreshFit
    /\ target' = IF Switch THEN Other ELSE Home
    /\ target' \notin flagged
    /\ asked' = TRUE
    /\ record' = [record EXCEPT !.status = "stopping"]
    /\ phase' = "stopping"
    /\ UNCHANGED <<up, restarts, work, transcript, copied, resumedWith, readAt, ends,
                   lost, turned, dvars, lvars, outer, cvars, wvars, svars, prog, refused, box,
                   reasons, reported, verifyPast, copyTo, copyBack, begin, beginPast>>

\* A switch's pick finds its target not usable (the app flags it, or it is not logged in), or a
\* refresh's begin finds the app's account check says no, on its own account too (F-849): the
\* act is refused before its stop, and the session is not touched.
PickRefused ==
    /\ Refresh /\ up /\ phase = "idle" /\ ~asked /\ (~Calls \/ taken)
    /\ Current # 0 /\ record.status = "running"
    /\ (Switch /\ Other \in flagged) \/ ~RefreshFit
    /\ asked' = TRUE /\ refused' = TRUE
    /\ act' = IF act = "open" THEN "unbegun" ELSE act
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, press, taken, held, callerPid,
                   wvars, svars, prog, box, reasons, reported, verifyPast, copyTo, copyBack,
                   begin, beginPast>>

\* What the stop's read must find: the turn ended (a subagent, a tool call, `run_delegate`, and a
\* dialog the process waits on are in it; an ask through the MCP tool is not, and holds nothing),
\* no background command, no row sending, and the input box empty, read last.
Safe ==
    /\ turn = 0 /\ bg = {}
    /\ Break = "StopWhileSending" \/ ~\E i \in Ids : row[i].st = "sending"
    /\ box = "empty" \/ Break = "NoBoxRead"

\* The stop's read, once: safe, the SIGTERM (Term) follows; else the refresh is refused at once,
\* the row runs on, and the act settles as not begun. A restart loses a read that was safe, and
\* the stop reads again; it never reads again after a refusal (under TryAgain it stays stopping
\* and does, as a move's stop waits for the turn's end).
RefreshRead ==
    /\ Refresh /\ up /\ phase = "stopping" /\ readAt = 0 /\ Current # 0
    /\ ~refused \/ Break = "TryAgain"
    /\ IF Safe
       THEN /\ readAt' = Current
            /\ UNCHANGED <<record, phase, refused, act>>
       ELSE /\ refused' = TRUE /\ UNCHANGED readAt
            /\ IF Break = "TryAgain"
               THEN UNCHANGED <<record, phase, act>>
               ELSE /\ record' = [record EXCEPT !.status = "running"]
                    /\ phase' = "idle"
                    /\ act' = IF act = "open" THEN "unbegun" ELSE act
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, ends, lost,
                   turned, dvars, lvars, outer, press, taken, held, callerPid, wvars, svars, prog,
                   asked, box, reasons, reported, verifyPast, copyTo, copyBack, begin, beginPast>>

\* A process of the session on account a (its own, or a switch's target), running `pg`, the same
\* session id resumed with no row as its prompt. Its box starts empty.
RefreshProc(a, pg, ph) ==
    /\ nextPid' = nextPid + 1
    /\ procs' = procs \cup {[pid |-> nextPid + 1, account |-> a, ending |-> FALSE]}
    /\ record' = [pid |-> nextPid + 1, account |-> a, status |-> "running"]
    /\ resumedWith' = transcript[a]
    /\ phase' = ph /\ turned' = FALSE /\ prog' = pg /\ box' = "empty"
    /\ reported' = Unreported /\ verifyPast' = FALSE

\* What a refresh's launch and way back leave as they are.
RefreshKeeps ==
    UNCHANGED <<up, restarts, level, turn, bg, bgCount, delegates, prompts, msgs, crashes,
                transcript, target, copied, readAt, ends, lost, dvars, lvars, outer, cvars, svars,
                asked, refused, copyTo, copyBack, begin, beginPast>>

\* A switch copies the old account's transcript to the target once the old process is gone,
\* under a temporary name renamed into place: whole, or not at all. A copy that fails is a
\* failed start, and the way back resumes on the old account, which nothing touched. A target
\* that already holds a transcript (a retry's) is copied over only when it is a prefix of the
\* old account's; otherwise the copy is refused, naming it, as a failed copy. Under CopyOverTurns
\* it is copied over whatever it holds.
CopiedTo ==
    /\ Switch /\ up /\ phase \in {"stopping", "ending"} /\ procs = {} /\ ~Starting
    /\ copyTo = "none"
    /\ \/ /\ IsPrefix(transcript[target], transcript[Home]) \/ Break = "CopyOverTurns"
          /\ transcript' = [transcript EXCEPT ![target] = transcript[Home]] /\ copyTo' = "done"
          /\ UNCHANGED <<phase, reasons>>
       \/ /\ copyTo' = "failed" /\ phase' = "returning" /\ reasons' = reasons \cup {"new"}
          /\ UNCHANGED transcript
    /\ UNCHANGED <<up, restarts, work, target, copied, resumedWith, record, readAt, ends, lost,
                   turned, dvars, lvars, outer, cvars, wvars, svars, prog, asked, refused, box,
                   reported, verifyPast, copyBack, begin, beginPast>>

\* The old process is gone (and a switch's copy is whole): the launch names the new program and
\* model, marked a handover, on the target. It comes up running what was wanted, or another
\* release or model, or it fails to start; a switch's target is read usable again first.
RefreshLaunch ==
    /\ Refresh /\ up /\ phase \in {"stopping", "ending"} /\ procs = {} /\ ~Starting
    /\ ~Switch \/ copyTo = "done"
    /\ ~\E i \in Ids : row[i].st = "sending"
    /\ \/ /\ target \notin flagged
          /\ \E pg \in Right \cup {"other"} : RefreshProc(target, pg, "verifying")
          /\ UNCHANGED <<wvars, reasons>>
       \/ /\ phase' = "returning" /\ reasons' = reasons \cup {"new"}
          /\ UNCHANGED <<nextPid, procs, record, resumedWith, turned, prog, box, wvars, reported,
                         verifyPast>>
    /\ RefreshKeeps

\* What a verify step leaves as it is.
VerifyKeeps ==
    UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record, readAt,
                phase, ends, lost, turned, dvars, lvars, outer, cvars, wvars, svars, prog, asked,
                refused, box, reasons, copyTo, copyBack, begin, beginPast>>

\* The new process draws its status line, over whatever the file held: every drawing differs from
\* the one before it, since its input names the session's running time. It may never draw (a
\* startup dialog, a status line that stays silent): nothing makes this step happen. A drawing
\* that changes nothing the Mover can tell is left out: a second one before the base is read, or
\* after one that differs from it.
LineDrawn ==
    /\ Refresh /\ phase = "verifying" /\ Current # 0 /\ ~Said /\ ~verifyPast
    /\ reported.line = 0 \/ (reported.line = reported.base /\ reported.line < MaxLines)
    /\ reported' = [reported EXCEPT !.line = @ + 1]
    /\ UNCHANGED verifyPast /\ VerifyKeeps

\* The Mover's first read of a drawing once the new process runs: whose it is cannot be told, so
\* it is the base only. Its digest goes on the row, so a restart of the framework keeps it.
BaseRead ==
    /\ Refresh /\ up /\ phase = "verifying" /\ Current # 0 /\ ~verifyPast
    /\ reported.base = NoLine /\ Break # "OldReport"
    /\ reported' = [reported EXCEPT !.base = reported.line]
    /\ UNCHANGED verifyPast /\ VerifyKeeps

\* What the drawing in the file names: a process before the new one ran the old program.
Names == IF reported.line = 0 THEN "old" ELSE prog

\* A drawing that differs from the base is the new process's: its report. Under OldReport the
\* first drawing read is taken as it. The base is not read again, and only whether the drawing is
\* the new process's is kept, which holds the state space down.
Report ==
    /\ Refresh /\ up /\ phase = "verifying" /\ Current # 0 /\ ~Said /\ ~verifyPast
    /\ \/ reported.base # NoLine /\ reported.line # reported.base
       \/ Break = "OldReport"
    /\ reported' = [reported EXCEPT !.said = Names,
                                    !.line = IF @ = 0 THEN 0 ELSE 1, !.base = NoLine]
    /\ UNCHANGED verifyPast /\ VerifyKeeps

\* The verify deadline passes with no report (`verify_bound:`, a named option with a default;
\* its reason is `{:not_reported, ms}`). Under NoVerifyBound there is none.
VerifyBoundPasses ==
    /\ Refresh /\ phase = "verifying" /\ ~Said /\ ~verifyPast /\ Break # "NoVerifyBound"
    /\ verifyPast' = TRUE
    /\ reported' = Unreported /\ VerifyKeeps

\* The new process reported the wanted release and model (its status line): the refresh is done.
\* Under NoVerify it is done whatever it reported, or before it reported.
Verified ==
    /\ Refresh /\ up /\ phase = "verifying" /\ Current # 0
    /\ reported.said \in Judged \/ Break = "NoVerify"
    /\ phase' = "moved"
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record, readAt,
                   ends, lost, turned, dvars, lvars, outer, cvars, wvars, svars, hvars>>

\* The new process is wrong: it reported another release or model, or its deadline passed.
Wrong == (Said /\ reported.said \notin Judged) \/ verifyPast

\* A person may be using it, so it is stopped only on the stop's own safe read, which waits on
\* cues with no force, the act open meanwhile and its row saying why: the turn ended, no
\* background command, nothing sending, the input box empty. A startup dialog shows no box, so
\* there is no draft to lose. The read and the SIGTERM leave the same gap as Term's. A draft at
\* the SIGTERM is lost with it (under KillNoRead, which stops it with no read).
RefreshKill ==
    /\ Refresh /\ up /\ phase = "verifying" /\ Current # 0 /\ Wrong
    /\ \/ Break = "KillNoRead"
       \/ /\ turn = 0 /\ bg = {} /\ box = "empty"
          /\ ~\E i \in Ids : row[i].st = "sending"
    /\ procs' = {IF p.pid = Current THEN [p EXCEPT !.ending = TRUE] ELSE p : p \in procs}
    /\ phase' = "returning" /\ reasons' = reasons \cup {"new"}
    /\ lost' = IF box = "draft" THEN lost \cup {[kind |-> "draft", id |-> 0]} ELSE lost
    /\ UNCHANGED <<up, restarts, level, nextPid, turn, bg, bgCount, delegates, prompts, msgs,
                   crashes, transcript, target, copied, resumedWith, record, readAt, ends,
                   turned, dvars, lvars, outer, cvars, wvars, svars, prog, asked, refused, box,
                   reported, verifyPast, copyTo, copyBack, begin, beginPast>>

\* The new process dies while it verifies (as a crash, counted with them): the start failed.
RefreshDies(p) ==
    /\ Refresh /\ phase = "verifying" /\ p.pid = Current /\ ~p.ending
    /\ crashes < MaxCrashes /\ crashes' = crashes + 1
    /\ procs' = procs \ {p}
    /\ bg' = {b \in bg : b.pid # p.pid}
    /\ turn' = IF turn = p.pid THEN 0 ELSE turn
    /\ ends' = ends \cup {p.pid}
    /\ D!Exited(Main, FALSE)
    /\ phase' = "returning" /\ reasons' = reasons \cup {"new"}
    /\ reported' = Unreported
    /\ UNCHANGED <<up, restarts, level, nextPid, bgCount, delegates, prompts, msgs, transcript,
                   target, copied, resumedWith, record, readAt, lost, turned, lvars, outer,
                   cvars, wvars, svars, prog, asked, refused, box, verifyPast, copyTo,
                   copyBack, begin, beginPast>>

\* A switch's way back, once a new process ran on the target: the target's transcript, with
\* whatever that process wrote, is copied back to the old account, under a temporary name renamed
\* into place, so a copy cut halfway or by a restart leaves the old file whole. The row names the
\* old account again. A copy back that fails leaves the old transcript as it was, and what the
\* new process wrote is named (`turns`) when there is any. Under NoCopyBack nothing is copied or
\* named; under CopyInPlace a failed copy leaves part of the target's in place.
CopiedBack ==
    /\ Switch /\ up /\ phase = "returning" /\ procs = {} /\ ~Starting /\ Here # Home
    /\ record' = [record EXCEPT !.account = Home]
    /\ \/ /\ Break # "NoCopyBack"
          /\ transcript' = [transcript EXCEPT ![Home] = transcript[target]]
          /\ copyBack' = "done" /\ UNCHANGED lost
       \/ /\ copyBack' = "failed"
          /\ IF Break = "CopyInPlace"
             THEN \E k \in 0..Len(transcript[target]) :
                    transcript' = [transcript EXCEPT ![Home] = SubSeq(transcript[target], 1, k)]
             ELSE UNCHANGED transcript
          /\ lost' = IF Break = "NoCopyBack" \/ transcript[target] = transcript[Home] THEN lost
                     ELSE lost \cup {[kind |-> "turns", id |-> 0]}
    /\ UNCHANGED <<up, restarts, work, phase, target, copied, resumedWith, readAt, ends, turned,
                   dvars, lvars, outer, cvars, wvars, svars, prog, asked, refused, box, reasons,
                   reported, verifyPast, copyTo, begin, beginPast>>

\* What the way back runs: the old program, unless it is gone.
BackProgram ==
    CASE Break = "BackNewProgram" -> "new"
      [] OldGone -> "installed"
      [] OTHER -> "old"

\* The way back, once, on the old account (a switch's after its copy back): the old program,
\* model and effort, from the row. When it fails too, or the old account is not usable either,
\* the row is left down there resumable, the act fails with both reasons, and its parent is told;
\* no third account is tried. Under NoWayBack the new start's failure leaves it down at once;
\* under BackNewProgram the way back takes the program from the config in force.
\* When the old program is gone (OldGone: a new release replaced it, or the path it launched now
\* leads to another release), the way back runs the instance's own binary with the old model
\* and effort ("installed"), and the act names the release that came up and why. A gone program
\* never leaves the row down: only a way back that is refused (BackRefusable), or an old
\* account not usable, does. Under GoneLeavesDown a gone program does.
RefreshBack ==
    /\ Refresh /\ up /\ phase = "returning" /\ procs = {} /\ ~Starting /\ Here = Home
    /\ ~\E i \in Ids : row[i].st = "sending"
    /\ \/ /\ Break # "NoWayBack" /\ Home \notin flagged
          /\ ~(OldGone /\ Break = "GoneLeavesDown")
          /\ ~(Break = "CheckAfterStop" /\ ~Fit(Home))
          /\ RefreshProc(Home, BackProgram, "reverted")
          /\ back' = TRUE
          /\ UNCHANGED <<told, sid, reasons>>
       \/ /\ \/ BackRefusable \/ Home \in flagged \/ Break = "NoWayBack"
             \/ (OldGone /\ Break = "GoneLeavesDown")
             \/ (Break = "CheckAfterStop" /\ ~Fit(Home))
          /\ phase' = "failed" /\ prog' = "old"
          /\ reasons' = reasons \cup (IF Break = "NoWayBack" THEN {} ELSE {"old"})
          /\ back' = (Break # "NoWayBack") /\ told' = TRUE /\ LeftResumable
          /\ UNCHANGED <<nextPid, procs, record, resumedWith, turned, box, reported, verifyPast>>
    /\ RefreshKeeps

\* A lost begin (LostBegin): the Mover asks Sessions to write the refresh's move on the row and
\* hears unknown (a busy store, or a call past its bound). Nothing is on the row yet, and the act
\* stays open: the Mover does not settle it on that answer.
BeginLost ==
    /\ LostBegin /\ up /\ phase = "idle" /\ ~asked /\ taken
    /\ Current # 0 /\ record.status = "running" /\ (Switch => Other \notin flagged) /\ RefreshFit
    /\ asked' = TRUE /\ begin' = "lost"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, cvars, wvars, svars, prog,
                   refused, box, reasons, reported, verifyPast, copyTo, copyBack, beginPast>>

\* Sessions takes the lost begin late, as RefreshAsked writes it: only before the begin's
\* deadline, since `begin_move` refuses a move past it (under LateBegin at any time).
BeginLands ==
    /\ up /\ begin = "lost"
    /\ ~beginPast \/ Break = "LateBegin"
    /\ phase = "idle" /\ Current # 0 /\ record.status = "running"
    /\ target' = IF Switch THEN Other ELSE Home
    /\ record' = [record EXCEPT !.status = "stopping"]
    /\ phase' = "stopping" /\ begin' = "none"
    /\ UNCHANGED <<up, restarts, work, transcript, copied, resumedWith, readAt, ends, lost,
                   turned, dvars, lvars, outer, cvars, wvars, svars, prog, asked, refused, box,
                   reasons, reported, verifyPast, copyTo, copyBack, beginPast>>

\* Or Sessions never takes it: its write rolled back, it found the row moved on, or it came
\* past the deadline.
BeginDropped ==
    /\ begin = "lost"
    /\ begin' = "none"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, cvars, wvars, svars, prog,
                   asked, refused, box, reasons, reported, verifyPast, copyTo, copyBack,
                   beginPast>>

\* The clock passes the begin's deadline, which the act keeps.
BeginPasses ==
    /\ LostBegin /\ asked /\ ~beginPast
    /\ beginPast' = TRUE
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, cvars, wvars, svars, prog,
                   asked, refused, box, reasons, reported, verifyPast, copyTo, copyBack, begin>>

\* The Mover's sweep, at its start and at each wake: an open act past its begin's deadline whose
\* row has no move of it began nothing and never will. It is settled as not begun. Under
\* NoSweep no one settles it.
Swept ==
    /\ LostBegin /\ up /\ Break # "NoSweep"
    /\ act = "open" /\ beginPast /\ phase = "idle"
    /\ act' = "unbegun"
    /\ UNCHANGED <<up, restarts, work, mover, dvars, lvars, outer, press, taken, held, callerPid,
                   wvars, svars, hvars>>

\* ClearsUnsettled: the move's end clears its row though the settle of its act answered
\* unknown, so the row is idle and the act open, and the sweep reads it as one never begun. The
\* code settles first and clears only after a settle that answered (`settled/4`).
ClearsUnsettled ==
    /\ Break = "ClearsUnsettled" /\ up /\ act = "open" /\ MoveEnded
    /\ phase' = "idle"
    /\ UNCHANGED <<up, restarts, work, transcript, target, copied, resumedWith, record, readAt,
                   ends, lost, turned, dvars, lvars, outer, cvars, wvars, svars, hvars>>

RefreshNext ==
    \/ BoxTyped \/ BoxCleared \/ RefreshAsked \/ RefreshRead \/ RefreshLaunch \/ Report
    \/ LineDrawn \/ BaseRead
    \/ VerifyBoundPasses \/ Verified \/ RefreshKill \/ \E p \in procs : RefreshDies(p)
    \/ RefreshBack \/ PickRefused \/ CopiedTo \/ CopiedBack
    \/ BeginLost \/ BeginLands \/ BeginDropped \/ BeginPasses \/ Swept \/ ClearsUnsettled

-----------------------------------------------------------------------------
OldNext ==
    \/ FrameworkDies \/ FrameworkStarts \/ RestartAgent \/ UsageRises
    \/ \E p \in procs : \/ PromptSent(p) \/ TurnEnds(p) \/ BgStarted(p)
                        \/ Exits(p, "term") \/ Exits(p, "crash")
                        \/ \E d \in Delegates : DelegateStarted(p, d)
    \/ \E b \in bg : BgEnds(b)
    \/ \E d \in Delegates : DelegateReports(d)
    \/ \E s \in Senders : MessageSent(s)
    \/ Drain \/ Cleared \/ StopAsked \/ IdleRead \/ Term \/ Copied \/ Resumed
    \/ \E p \in procs : EndsAlone(p)
    \/ \E pid \in ends : SessionEndArrives(pid)
    \/ Mailbox(D!Connects(Main)) \/ Mailbox(D!WaiterEnds(Main))
    \/ \E i \in Ids : \/ \E t \in {"waiter", "typed"} : Mailbox(D!Mark(i, t))
                      \/ LaunchMarked(i)
                      \/ Mailbox(D!Handed(i) \/ D!Unknown(i))
                      \/ Mailbox(D!Refused(i) /\ row[i].via # "launch")
                      \/ Takes(i)
                      \/ Mailbox(D!SettleSeen(i, Has(i)))
                      \/ Mailbox(D!RideSettles(i))

MoveNext ==
    \/ Kept(OldNext) \/ ((LimitNext \/ OwnWord) /\ UNCHANGED <<outer, cvars, wvars, svars>>)
    \/ (Back /\ UNCHANGED <<outer, cvars, back, told, svars>>)
    \/ AppFlags \/ CheckUnsure \/ LaunchUnsure \/ ResumeWaitEnds \/ CallNext \/ AppChecks
    \/ MoveBack \/ Stranded \/ ResumeRowRefused \/ SlowNext
    \/ DrainBoundPasses \/ Escalates \/ Kept(Canceled) \/ Kept(StopDeclined)
    \/ DeadlinePasses \/ TurnBound \/ TurnBoundPasses \/ TurnBoundEnds \/ Kept(DrainGivesUp)

Next == H(MoveNext) \/ R(RefreshNext) \/ UnansweredNext \/ Resume

\* A move's resume is refused here only by the app's flag (MoveBack, Stranded); any other
\* refusal sends Mover.ex back to the old account too, and a refused launch makes its row due
\* again for the next one. The Mover asks the check at its interval and acts on each answer, so
\* the resume's step, whichever the answer allows, happens while one is possible: an answer
\* that changes between asks does not hold it. Its launch's mark is one of those steps, as the
\* Mover asks the launch in the same step as the check (F-212). The clock passes the resume's
\* deadline.
Fairness ==
    /\ WF_vars(Kept(FrameworkStarts))
    /\ WF_vars(Kept(level[Here] >= DrainLevel /\ Drain))
    \* The stop's ask, or its check's no (F-849): one of them happens however the app's answer
    \* changes.
    /\ WF_vars(Kept(Cleared)) /\ WF_vars(Kept(StopAsked \/ StopDeclined))
    /\ WF_vars(Kept(IdleRead))
    /\ WF_vars(Kept(Term))
    /\ WF_vars(Kept(Copied)) /\ WF_vars(Kept(Resumed))
    /\ WF_vars(H(MoveBack)) /\ WF_vars(H(Stranded))
    /\ WF_vars(Kept(Resumed) \/ H(MoveBack \/ Stranded) \/ Kept(\E i \in Ids : LaunchMarked(i)))
    /\ WF_vars(H(ResumeWaitEnds))
    \* A start Sessions holds settles at its deadline, a call in its mailbox is taken, and a
    \* plain resume of a row left down is asked (F-687). A slow host does not lose every launch
    \* asked of it for ever: a resume enabled again and again starts at last.
    /\ WF_vars(H(LateUp \/ LateFails)) /\ WF_vars(H(SessionsTakes)) /\ WF_vars(Closes(PlainResume))
    \* Sessions ends a start's steps, and the clock passes the bound of a start that stands
    \* (F-829).
    /\ WF_vars(H(Written)) /\ WF_vars(H(StartBound))
    /\ SF_vars(Kept(Slow /\ Resumed))
    /\ WF_vars(Kept(\E i \in Ids : LaunchMarked(i)))
    /\ WF_vars(Kept(ResumeCopy)) /\ WF_vars(Closes(ResumeCopied)) /\ WF_vars(Closes(WaitEnds))
    /\ WF_vars(Kept(\E p \in procs : Exits(p, "term")))
    \* With Endless neither a turn nor a command need ever end.
    /\ ~Endless => WF_vars(Kept(\E p \in procs : TurnEnds(p)))
    /\ ~Endless => WF_vars(Kept(\E b \in bg : BgEnds(b)))
    /\ WF_vars(H(DrainBoundPasses)) /\ WF_vars(H(Escalates))
    /\ WF_vars(H(DeadlinePasses)) /\ WF_vars(H(TurnBound)) /\ WF_vars(H(TurnBoundPasses))
    /\ WF_vars(H(TurnBoundEnds)) /\ WF_vars(Kept(DrainGivesUp))
    /\ WF_vars(Kept(Mailbox(D!Connects(Main))))
    /\ WF_vars(H(WordStored /\ UNCHANGED <<outer, cvars, wvars, svars>>))
    /\ WF_vars(H(LimitMove /\ UNCHANGED <<outer, cvars, wvars, svars>>))
    /\ WF_vars(H(OwnWord /\ UNCHANGED <<outer, cvars, wvars, svars>>))
    /\ WF_vars(H(Taken)) /\ WF_vars(Kept(taken /\ Drain)) /\ WF_vars(H(ActSettles))
    \* A refresh's steps are the Mover's and Sessions' own, and the clock passes the verify
    \* deadline; the report is not fair, as a process may never report. The stop of a wrong new
    \* process waits on its safe read, enabled again and again, and a person in front of it
    \* clears the box at last (only while it verifies).
    /\ WF_vars(R(RefreshRead)) /\ WF_vars(R(RefreshLaunch)) /\ WF_vars(R(Verified))
    /\ WF_vars(R(BaseRead))
    /\ WF_vars(R(VerifyBoundPasses)) /\ SF_vars(R(RefreshKill)) /\ WF_vars(R(RefreshBack))
    /\ WF_vars(R(phase = "verifying" /\ BoxCleared))
    /\ WF_vars(R(CopiedTo)) /\ WF_vars(R(CopiedBack))
    /\ WF_vars(R(BeginPasses)) /\ WF_vars(R(Swept))
    \* The Mover's own timer asks a stop again while the row runs (F-827); under NoStopAgain only
    \* a cue does, and an idle session gives none. Give-up and a late read happen or not.
    /\ Break # "NoStopAgain" => WF_vars(U(StopAskedAgain))
    /\ \A i \in Ids :
         /\ SF_vars(Kept(\E t \in {"waiter", "typed"} : Mailbox(D!Mark(i, t))))
         /\ SF_vars(Kept(Mailbox(D!Handed(i)))) /\ WF_vars(Kept(Mailbox(D!Refused(i))))
         /\ SF_vars(Kept(Takes(i))) /\ WF_vars(Kept(Mailbox(D!SettleSeen(i, Has(i)))))
         /\ WF_vars(Kept(Mailbox(D!RideSettles(i))))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ level \in [Accounts -> Ok..Limit]
    /\ \A p \in procs : p.pid \in 1..nextPid /\ p.account \in Accounts
    /\ turn \in 0..nextPid
    /\ delegates \in [Delegates -> {"none", "running", "reported"}]
    /\ phase \in Phases /\ target \in Accounts /\ copied \in BOOLEAN
    /\ turned \in BOOLEAN
    /\ record.status \in {"running", "stopping", "ended", "starting"}
    /\ hitPid \in 0..nextPid /\ word \in BOOLEAN /\ ownWord \in BOOLEAN
    /\ flagged \subseteq Accounts /\ untold \subseteq Accounts /\ unlaunched \in BOOLEAN
    /\ waited \in BOOLEAN /\ drainPast \in BOOLEAN /\ escalated \in BOOLEAN
    /\ due \in {"none", "past", "turn", "over"} /\ turnNo \in Nat /\ dueFor \in 0..turnNo
    /\ check \in [Accounts -> {"ok", "no", "broken"}]
    /\ press \in {"none", "waiting", "answered", "gaveup"} /\ taken \in BOOLEAN
    /\ held \in BOOLEAN /\ callerPid \in 0..nextPid
    /\ act \in {"none", "open", "settled", "unbegun"}
    /\ prog \in {"old", "new", "other", "model", "installed"}
    /\ asked \in BOOLEAN /\ refused \in BOOLEAN
    /\ box \in {"empty", "draft", "late"} /\ reasons \subseteq {"new", "old"}
    /\ reported \in [line : 0..MaxLines, base : NoLine..MaxLines,
                      said : {"none", "old", "new", "other", "model"}]
    /\ verifyPast \in BOOLEAN
    /\ copyTo \in {"none", "done", "failed"} /\ copyBack \in {"none", "done", "failed"}
    /\ begin \in {"none", "lost"} /\ beginPast \in BOOLEAN
    /\ back \in BOOLEAN /\ told \in BOOLEAN /\ sid \in BOOLEAN
    /\ inflight \in {"none", "queued", "taken", "starting"} /\ inflightTo \in Accounts
    /\ unanswered \in BOOLEAN /\ stuck \in BOOLEAN
    /\ stall \in BOOLEAN /\ lateRow \in BOOLEAN
    /\ settledAs \in {"none", "moved", "back", "failed"} /\ settledOn \in Accounts
    /\ queued \in BOOLEAN /\ twice \in BOOLEAN
    /\ question \in {"none", "open", "wait"} /\ agreed \in Accounts \cup {NoOne}
    /\ D!TypeOK

\* A session runs on one account at a time: never two processes of it.
OneAccountAtATime == Cardinality(procs) <= 1

\* No background command is cut off by a move.
NothingLost == lost = {}

\* Each new process of the session, a move's or a resume's, starts from the
\* whole transcript of the account the row named, where the conversation is:
\* a turn the SIGTERM cut included, and on another account only once copied.
TranscriptKept == [][nextPid' # nextPid => resumedWith' = transcript[Here]]_vars

\* A late SessionEnd never ends the moved session.
LateEndNeverEndsMoved == record.status = "ended" => Live = {}

\* No new delegate or background command starts once draining began.
NoStartWhileDraining ==
    [][(phase \in {"draining", "clear", "stopping", "ending"}) =>
         (bgCount' = bgCount /\ DelegatesStarted' = DelegatesStarted)]_vars

\* Each row goes into the session once, across the move and restarts.
OnceAcrossMove == D!AtMostOnce

\* No row's turn is cut by the end: nothing goes into the old process once
\* its idle read is made, and only the process the row names takes it.
NotCutByEnd == D!NotCutByStop
OnlyToItsProcess == D!OnlyToItsProcess
OnlyIntoEndedTurn == D!OnlyIntoEndedTurn

\* A delivered row is in the transcript the session's row names: the copy,
\* after the move.
DeliveredIsKept == \A i \in Ids : row[i].st = "delivered" => Has(i)

\* A drained session moves, or with Unanswered its move gives up at its bound (F-827), or with
\* Checks the app's account check declines it before its stop (F-849).
DrainedParentMoves == phase = "draining" ~> phase \in {"moved", "gaveup", "declined"}

\* A drain completes or escalates within its bound (F-690), even when a background command of
\* the session never ends by itself. Under UnboundedDrain it waits on one with no word.
DrainBounded == phase = "draining" ~> (phase \notin DrainPhases \/ escalated)

\* No move goes past its drain while a background command the agent started still runs: the
\* escalation ends no process, and the SIGTERM waits for the command's end (F-690). A move
\* canceled or given up goes nowhere: the session runs on.
NoMoveOverBlocker ==
    [][(phase \in DrainPhases /\ phase' \notin DrainPhases \cup {"canceled", "gaveup"})
         => Blockers = {}]_vars

\* F-926: an escalated move is given up only for a turn that outlasted a bound of its own. Under
\* LateTurnEnds the turn that a command's end begins past the deadline ends it at once. Under
\* TurnBoundUnnamed a turn is held to the bound of the one before it.
LateTurnHasItsBound ==
    [][(phase \in DrainPhases /\ phase' = "gaveup" /\ escalated)
         => due = "over" /\ dueFor = turnNo]_vars

\* F-926: an escalated move whose commands have all ended ends too: it goes on once the turn
\* ends, or is given up at the turn's bound. Under LateTurnWaits it waits with a turn for ever.
CommandsEndThenMove ==
    (escalated /\ phase \in DrainPhases /\ Blockers = {}) ~> phase \notin DrainPhases

\* F-926: a turn's bound does not outlive it, so the next turn gets one of its own. Under
\* TurnBoundOnce the bound passes while the agent's next command runs.
TurnBoundIsItsOwn ==
    (due \in {"turn", "over"} /\ ~TurnHolds)
        ~> (TurnHolds \/ due = "past" \/ phase \notin DrainPhases)

\* A resume after its process ended by itself never runs on an account it is refused on (F-209):
\* it chooses its own while that is usable, else the one it copies the conversation to, and with
\* none it is refused and the row stays stopped. The choice is the step that leaves "stopped"; a
\* flag set after it is the app's own, as one set after the launch would be. A move's resume
\* never runs on an account the app flags at the resume (F-210): its target, or on the way back
\* its own account (a move's windows are read at its pick, by Usage.pick).
NoResumeOnRefused ==
    [][/\ (phase \in {"stopped", "failed"} /\ phase' \notin {"stopped", "failed"}) =>
            ~Refused(IF phase' = "copying" THEN target' ELSE record'.account)
       /\ (phase \in {"stopping", "ending"} /\ phase' = "moved") =>
            record'.account \notin flagged]_vars

\* F-1093: no main's resume changes its account without a person's yes for that account. Under
\* NoYes, the design before, it does.
AccountChangesOnYes ==
    [][(phase \in {"stopped", "failed", "copying", "copied"} /\ record'.account # record.account)
         => agreed = record'.account]_vars

\* F-1093: one question per refusal: `wait` holds while the account is refused.
AskedOnce == [][(question = "wait" /\ question' = "open") => ~Refused(Here)]_vars

\* F-1093: the question stands only while the session is down, and no process starts beside it.
AskedWhileDown == question # "none" => (procs = {} /\ phase \in {"stopped", "failed"})

\* F-1093: a resume that waits, answered or not, goes on once its own account is usable.
WaitGoesOn == (question # "none" /\ ~Refused(Here)) ~> (question = "none" \/ Refused(Here))

\* A resume's copy ends: the session runs on the picked account, or the row
\* stays stopped on its own.
CopySettles == phase = "copying" ~> phase \in {"stopped", "moved"}

\* Mailbox marks no row into a limited process: it holds them, and only the move's stop reads
\* its turn as ended (F-191). A row handed into the turn before its limit Claude Code may still
\* take; that is the turn's own, as a prompt typed before it is.
NoRowIntoLimit ==
    [][(AtLimit /\ Current # 0) =>
         ~\E i \in Ids : row[i].st = "due" /\ row'[i].st = "sending"
                         /\ row'[i].via \in {"waiter", "typed"}]_vars

\* A limited session is never resumed on the account at its limit: a move refused or failed
\* leaves its process gone, for a person.
NoResumeIntoLimit == [][(AtLimit /\ nextPid' # nextPid) => record'.account # Here]_vars

\* A limited session's resume carries a row as its first: the word to go on, stored first (or
\* a row due before it), so its turn goes on and a headless process has its first line.
LimitResumeCarriesRow ==
    [][(AtLimit /\ nextPid' # nextPid) =>
         \E i \in Ids : row[i].st = "sending" /\ row[i].via = "launch"]_vars

\* A headless session's resume carries a first line (F-152: Claude Code headless writes its init
\* only after it read one): a row due, or the Mover's own word when none is (F-193).
HeadlessResumeHasLine ==
    [][(Headless /\ nextPid' # nextPid) =>
         \E i \in Ids : row[i].st = "sending" /\ row[i].via = "launch"]_vars

\* A move's resume ends (F-211, F-212): the session runs on the target or back on its own
\* account, or the row is left down, even when the check or the launch never answers again.
\* Under NoResumeWait an unknown holds it, and under FlagOnlyWait an unknown launch.
ResumeEnds ==
    (phase \in {"stopping", "ending"} /\ copied /\ procs = {})
        ~> phase \in {"moved", "failed", "standing"}

\* F-829: a move whose transcript is copied ends, whatever its resume's start does: it comes up
\* on either account and is adopted, it is refused, or it stands at a dialog past the resume's
\* bound. Under AdoptOnTargetOnly a start that comes up on the old target after a way back holds
\* the move for ever, and under NoStartBound so does a start that stands.
MoveEnds == (phase \in {"stopping", "ending"} /\ copied) ~> MoveEnded

\* F-829: no second process of the session starts while a start stands or a process runs: the
\* only new process then is the held start coming up. Under StartOverStanding the bound resumes
\* at home over the start that stands.
OneStartAtATime ==
    [][(nextPid' # nextPid /\ ~(inflight = "starting" /\ inflight' = "none"))
         => (~Starting /\ procs = {})]_vars

\* F-829: no start's row is written after its caller gave up, so a row the Mover read free stays
\* free (Sessions' second check of the caller's deadline). Fails under LateRows.
NoLateRow == ~lateRow

\* F-829: the act says where the session runs: moved names an account other than home, and a
\* start adopted at home is back. Under MovedAtHome a session at home is called moved.
MovedIsAway == settledAs = "moved" => settledOn # Home

\* A move that ends leaves the session running on one account, or tells its parent why not
\* (F-581): a row left down, not at a limit, went back to its own account first, and its parent
\* was told both accounts' reasons. Under NoWayBack the target's refusal leaves it down with no
\* way back, and under Untold no one is told. A move that ends standing (F-829) tells its parent
\* the row's status, account and dialog; under StandsSilently it tells no one.
MoveEndsKnown ==
    /\ (phase = "failed" /\ ~AtLimit) => (back /\ told)
    /\ phase = "standing" => told

\* After any move outcome the session runs, or an act can resume it (F-692): a move left with no
\* process names the session id a resume takes up, the operator's (Resuming) or, at a limit, the
\* healer's move. Under ClearsSession the row keeps what its refused resume wrote, no id, and no
\* act takes it up.
MoveLeavesResumable == phase = "failed" => sid

\* A limited session's move settles: it runs on the other account, or a person has it.
LimitMoveSettles == (AtLimit /\ phase # "idle") ~> phase \in {"moved", "failed"}

\* The caller of a move holds its act (F-573): the Mover claims an act only for a call it
\* answers, so no move begins for a caller that read unknown. Under StepInCall a step holds the
\* Mover past the caller's bound, and the call, taken later, claims an act no caller holds.
CallerKnowsMove == taken => press = "answered"

\* Every move call is answered, whatever step of a move runs meanwhile (F-573).
MoveCallAnswered == press = "waiting" ~> press = "answered"

\* The move's act is open from its answer until the move ends, however the caller's process
\* ends meanwhile: a self move's SIGTERM ends its caller (F-685). Under ClaimDiesWithCaller the
\* caller's end settles it while the move still runs.
ActOpenUntilMoveEnds == act = "settled" => MoveEnded

\* A move's act settles once the move begun under it ends.
MoveActSettles == (act = "open" /\ phase # "idle") ~> act \in {"settled", "unbegun"}

\* A self caller's turn ends, and its next turn runs on the other account: the move does not wait
\* on the turn that called it (F-685).
SelfMoves == (SelfCall /\ taken) ~> (phase = "moved" /\ record.account # Home)

\* A launch that answered unknown and may still come up is never launched a second time
\* (F-687): while Sessions may still start the move's resume (`inflight`), no other process of
\* the session starts. Under NoCallerDeadline a call Sessions took late races a second ask.
NoSecondLaunch == [][(inflight # "none" /\ inflight' = inflight) => nextPid' = nextPid]_vars

\* A row left down is down for good until a resume (F-687): no process of it runs, no start of
\* it is in flight, and it keeps no move phase, so a plain resume takes it. With the move's
\* phases this is the whole of "on exactly one account, or one a resume can finish". Under
\* NoCallerDeadline a start taken late comes up after the move left the row down. A start
\* Sessions read in time and has no row for yet (`taken`, F-829) may still be under way: its
\* caller has given up, so Sessions refuses it before its row. Under LateRows it writes the
\* row all the same, which `Starting` then shows.
StrandedIsDown ==
    (phase = "failed" /\ ~AtLimit) =>
        (procs = {} /\ inflight \in {"none", "taken"} /\ ~Starting)

\* A row left down runs again once a plain resume is asked, on the account its row names, where
\* the conversation is, unless that account is refused by then (a resume then picks another,
\* Mains' copy). Checked where the launch always answers (no Unsure). Under StrandedMoving the
\* row keeps its move phase and no resume takes it.
StrandedResumes == (phase = "failed" /\ ~AtLimit) ~> (procs # {} \/ Refused(Here))

\* Every row to the session is delivered, held through the move: a row due
\* at the resume goes in as its prompt, a later one by the waiter or, long as
\* it may be, the typed pointer.
RowsArrive == D!Arrives

\* A refresh tries once (F-788): a refused stop clears the phase at once, the row runs on and
\* its act settles as not begun; nothing waits in `stopping` for a reader's cue. Under TryAgain
\* it stays stopping and reads again.
RefreshTriedOnce ==
    refused => (phase = "idle" /\ readAt = 0 /\ record.status = "running"
                /\ (taken => act = "unbegun"))

\* A refresh is done only once its new process reported the wanted release and model. A row
\* left down and resumed later (PlainResume) runs the old one, and its reasons say why.
RefreshDoneIsWanted == (Refresh /\ phase = "moved" /\ reasons = {}) => prog \in Right

\* F-899: a refresh is done only on a report its new process drew itself, a restart too, whose old
\* drawing names the wanted program. Under OldReport a restart is done on that drawing.
DoneOnOwnReport ==
    (Refresh /\ phase = "moved" /\ reasons = {}) => (reported.line > 0 /\ reported.said \in Right)

\* F-899: a new process is judged, right or wrong, only on a drawing of its own. Under OldReport
\* a refresh reads the old process's program as the new one's, and goes back from a right one.
JudgedOnOwnReport == Said => reported.line > 0

\* F-899: a restart that came up on its release never goes back for its model. Under ModelJudged
\* it does.
RestartKeepsModel ==
    (Restart /\ reported.said = "model") => phase \notin {"returning", "reverted", "failed"}

\* An act settled as not begun began nothing, and nothing begins under it later. Under
\* LateBegin, Sessions takes a lost begin after the sweep settled its act.
UnbegunIsIdle == act = "unbegun" => phase = "idle"

\* An act settled as not begun never stopped a process: the session's first process runs on,
\* never asked to end. Checked with no crash. Under ClearsUnsettled a refresh that ran is left
\* idle with its act open, and the sweep settles it as not begun; UnbegunIsIdle holds there too.
UnbegunNeverStopped == act = "unbegun" => \E p \in procs : p.pid = 1 /\ ~p.ending

\* Every act the Mover claimed settles, its begin lost or not. Under NoSweep a lost begin that
\* Sessions dropped leaves its act open for ever.
ClaimedActSettles == (act = "open" /\ asked) ~> act # "open"

\* A refresh left down tried its way back first: the act names both reasons. Under NoWayBack the
\* new start's failure leaves it down at once.
RefreshFailsKnown == (Refresh /\ phase = "failed") => reasons = {"new", "old"}

\* F-827: a stop is never asked again once its SIGTERM went.
OneTermPerProc == ~twice

\* F-827: a move given up leaves its session running, with no stop under way that no move
\* would follow with a resume.
GivenUpRuns == phase = "gaveup" => record.status = "running"

\* A refresh asked ends: refused, done, back on the old program, or left down resumable, also
\* when its new process never reports. Under NoVerifyBound it waits for the report for ever.
RefreshSettles == (phase = "stopping") ~> phase \in {"idle", "moved", "reverted", "failed"}

\* A switch never makes a copy of the conversation shorter or partial: from before the stop to
\* the end of the way back, every account's transcript only grows, so what was there before the
\* stop is never lost. Under CopyInPlace a copy back cut halfway leaves part of it.
CopiesOnlyGrow == [][\A a \in Accounts : IsPrefix(transcript[a], transcript'[a])]_vars

\* A switch's way back keeps the conversation whole: the old account's transcript is then the
\* target's, with what the new process wrote, or that is named (`turns`). Under NoCopyBack it is
\* left on the target, unnamed.
ConversationWhole ==
    (Switch /\ phase = "returning" /\ copyBack # "none") =>
        (transcript[Home] = transcript[target] \/ [kind |-> "turns", id |-> 0] \in lost)

\* Only what a failed new process wrote may be lost, and then named: no background command and
\* no draft.
OnlyTurnsLost == \A l \in lost : l.kind = "turns"

\* The way back is home, on the old program as the row holds it unless that program is gone,
\* then on the instance's own binary with the old model and effort. Under BackNewProgram it runs
\* the program of the config in force.
BackIsOld ==
    (Refresh /\ phase = "reverted") =>
        (Here = Home /\ prog = IF OldGone THEN "installed" ELSE "old")

\* A refresh is left down only when its way back was refused or its old account is not usable,
\* never because its old program is gone. Under GoneLeavesDown a gone program leaves it down.
\* Read at the step that leaves it down: the account may be usable again a moment later.
GoneNeverDown ==
    [][(Refresh /\ phase # "failed" /\ phase' = "failed" /\ ~BackRefusable) => Home \in flagged]_vars

\* A retry loses no turn that only one side holds: a turn some account's transcript holds is
\* held by one after each step. Under CopyOverTurns the forward copy drops the target's own.
NoOwnTurnLost ==
    [][\A m \in {HomeOwn, TargetOwn} :
         (\E a \in Accounts : \E k \in DOMAIN transcript[a] : transcript[a][k] = m) =>
             \E a \in Accounts : \E k \in DOMAIN transcript'[a] : transcript'[a][k] = m]_vars

\* F-849: no stop request goes out while the app's account check refuses its target at that
\* step: a move's stop and each ask of it again, and a refresh's begin, on its own account too.
\* A lost begin that lands late is not asked again: its begin's deadline bounds that gap. The
\* answer may change right after the ask, so nothing here holds at the SIGTERM. Under
\* BeginOnly, SameAccountUnchecked and BrokenIsYes a stop goes out on a no or a broken check.
NoStopOnUnfit ==
    [][(record.status = "running" /\ record'.status = "stopping" /\ begin = "none")
         => CheckOk(target')]_vars

\* F-849: a move the check declined before its stop leaves its session running on its own
\* account, with no stop under way.
DeclinedRuns == phase = "declined" => record.status = "running"

\* F-849: the check never leaves a row down. A row goes down only where it did before: a move's
\* resume refused by the app's flag, or an unknown past its deadline; a refresh's way back
\* refused, or its old account flagged. Nothing after the stop asks the check, since a main that
\* runs without a feature is better than one that does not run. Under CheckAfterStop the resume
\* and the way back ask it, and a no there leaves the row down.
DownNotByCheck ==
    [][(phase # "failed" /\ phase' = "failed" /\ ~AtLimit)
         => IF Refresh THEN BackRefusable \/ Home \in flagged ELSE ResumeRefusedApart(Here)]_vars

=============================================================================
