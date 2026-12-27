------------------------------- MODULE Start -------------------------------
(***************************************************************************)
(* One host's session starts and stops, and restarts of the framework in   *)
(* between any two of their steps: the row written first, the worktree     *)
(* checked or added and its setup run, the process held by dtach, the      *)
(* viewer, the session file Claude Code writes (perhaps late), the start   *)
(* confirmed or unknown at its deadline, and after a restart the adoption  *)
(* of a starting row (its worktree kept, F-640), the settling of a       *)
(* stopping row and the reading again of an unknown one, and at any time   *)
(* the settling of a running row whose process exited by itself. A socket  *)
(* ends apart from its process (F-64): dtach exits a moment after it, or   *)
(* is killed hard and leaves a stale socket while its process runs on.     *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Sessions  its table (durable) and its calls under way (in memory):    *)
(*             start, stop, adoption after a restart (built in F-17), and  *)
(*             a start's worktree and setup (F-55), and the settling of a  *)
(*             running row whose process is gone as stopped, with reason   *)
(*             exited (F-61); the settles of running and stopping rows     *)
(*             with no call under way run only at a cue (F-64); the sweep  *)
(*             of an ended row's worktree (F-311), which Ends cues, and    *)
(*             then of its copies on the hosts (F-323), once the row's     *)
(*             main released it (F-640, `release_worktree/3`);                      *)
(*   Copies    remove/3, a copy's removal from its host, which the host    *)
(*             refuses or does not answer (F-323);                         *)
(*   Acts      the sweep's act on a tree's state: claimed once, closed     *)
(*             interrupted by a restart, never reopened (F-324);           *)
(*   Sessions.Worktree the checks of a worktree at a start's path: absent, *)
(*             a worktree on the start's branch, clean or not, or taken;   *)
(*   git       `worktree list` and `status` (the checks), `worktree add`,  *)
(*             with `-b` when the branch does not exist, which at a taken  *)
(*             path fails and still leaves the new branch behind, and      *)
(*             `worktree remove`;                                          *)
(*   Shell.Reaper the setup's process group, which ends with the caller,   *)
(*             so a restart of the framework ends a setup under way;       *)
(*   Holder    dtach -n: a socket holds one process, and refuses a second; *)
(*             a socket read as live or dead (absent or stale); dtach      *)
(*             exits after its process, and may be killed hard before;     *)
(*   Holder.Process (F-118) the held program's record: the pid and start   *)
(*             time its wrapper writes before it execs the program, so     *)
(*             every hold has one (`pidFile`); a process's liveness by its *)
(*             pid and start time; a signal sent only to the process with  *)
(*             the record's pid and start time;                            *)
(*   Registry  the session file, matched by the pid the hold's record      *)
(*             names (F-427b), with its `status` (`busy` while a turn      *)
(*             runs); its cue when the process a file names is gone;       *)
(*   TmuxSampler its cue when a held socket goes away (absent or stale);   *)
(*   Recoveries the end of an orphan row's process and of one a stop's     *)
(*             deadline passed with, by the row's record: TERM, then KILL, *)
(*             one act here (F-118), under a claim in Acts (Claim.tla's,   *)
(*             RC). The KILL may fail: the process outlives it, the act    *)
(*             settles `unknown`, and the row waits for a person, whose    *)
(*             clear (Recoveries.clear/2) makes its state new, so the end  *)
(*             is tried once more (F-128). A state is the row's record and *)
(*             its clears, as the code's key is the record and the time of *)
(*             the last clear. A restart that cuts a claim leaves the row  *)
(*             waiting for a person in the same way. With `SplitEnds`      *)
(*             FALSE the claim and the end are one step, as the code's one *)
(*             call takes them, and no restart falls between; only the     *)
(*             configuration that studies the failed end (Start_FailedEnds)*)
(*             splits them, which keeps the others small. A name's claims  *)
(*             pass when its row settles stopped: its next start has a new *)
(*             record, so no later state is one of them.                   *)
(*                                                                         *)
(* The failed end is here, not in Agent.tla beside the clear of a viewer   *)
(* lost a third time: this spec has the rows Recoveries ends, their        *)
(* records and the KILL, so it needs only the claim's variables and the    *)
(* clears. Agent.tla has no row, record or end, and its one Claim instance *)
(* numbers no states; it would need all of these and a second instance.   *)
(*                                                                         *)
(* A stop (F-118, "Ending a session") is SIGTERM to the row's process, by  *)
(* its pid and start time, once its session file reads idle; Claude Code   *)
(* keeps its transcript and exits 143 when it will. The read of the file   *)
(* and the signal are one step here: a turn that a delivery starts between *)
(* them is the delivery's to rule out (Delivery.tla, R6). A turn starts    *)
(* and ends only while the row is running, which is all the stop reads.    *)
(*                                                                         *)
(* Worktrees: with `Worktrees` FALSE a session runs in the directory it is *)
(* given, and the worktree steps are off; the configurations of F-17 and   *)
(* F-25 check that. With it TRUE every start checks the path of its        *)
(* worktree, adds it when absent and runs the project's setup in it, and   *)
(* each start of a name may be a resume, which takes the worktree dirty    *)
(* (the work of the killed delegate) and refuses an absent one. A path is  *)
(* "none" (free), "tree" (a worktree of the project on the start's         *)
(* branch) or "other" (a directory, or a worktree on another branch).      *)
(* `Shared` puts every session on one path: another agent that runs in the *)
(* same directory. A person or a program may take a free path, and anyone  *)
(* may change files in a tree (`MaxOutside` such events); a cut add, which *)
(* leaves a half checkout, is such a dirty tree. `ready` says the last     *)
(* setup run in a tree finished: a setup that fails, passes its deadline   *)
(* or is cut leaves it FALSE, so every start runs the setup again.         *)
(* In git's terms (design, "The worktree"): the path is                    *)
(* <home>/worktrees/<project>/<name>; "tree" is the path listed by `git    *)
(* worktree list --porcelain` with the start's branch, never the branch's  *)
(* existence; `dirty` is `git status --porcelain --untracked-files=all`    *)
(* listing a file, so ignored build state does not count; a path is held   *)
(* by a row that has not ended whose cwd it is.                            *)
(*                                                                         *)
(* The sweep (F-311, `Sweep`): a row its owner ended for good is `ended`   *)
(* (Sessions.ended/3, which Delegates asks once no process of it may live *)
(* and it will not be resumed; a free row that is merely stopped may be    *)
(* resumed into its tree as it is). Sessions sweeps an ended row's tree at *)
(* a cue: the tree's start (Ends' start) and the row's end (Ends' cue).    *)
(* Its turn checks, in its own process, that no row at the path may use    *)
(* it (each row there ended or none) and that no sweep of the path is      *)
(* under way, and takes the path (`sweeping`, in memory), so no start or   *)
(* resume writes a row at it until the sweep ends. The removal then reads  *)
(* the tree: removed only when it is on its branch and clean, else kept.   *)
(* The read and `git worktree remove` without --force are one step here:   *)
(* git refuses a tree with changed or untracked files itself. The branch   *)
(* stays. Jobs, services and copies (which also keep a tree) are left      *)
(* abstract: their rows are one more read before the removal. A restart    *)
(* loses the cue and the sweep under way; the tree's next start cues       *)
(* every ended row again.                                                  *)
(*                                                                         *)
(* A swept tree's copies (F-323, with `Sweep`): a job of a running row     *)
(* makes a copy of its tree on a host (`copy`, one per path: each host's   *)
(* copy is its own act by the same rule). Once the sweep found the tree    *)
(* gone, removed now or absent already, it removes the copy, still holding *)
(* the path (`copying`). The host may refuse or not answer (`stuck`, a     *)
(* cause a person clears): the copy stays and the act says why. A later    *)
(* sweep, at the tree's next start, finds the tree absent and tries the    *)
(* copy again. No timer and no retry loop.                                 *)
(*                                                                         *)
(* A cut removal (F-324, with `Sweep`): the tree's removal is an act in    *)
(* Acts, claimed once the sweep reads the tree listed, and settled by the  *)
(* removal's answer (`rmAct`, the newest act that holds a state of p's     *)
(* tree: none, open, or cut). A restart between the claim and the removal  *)
(* closes it interrupted: the whole framework's (Acts closes the open rows *)
(* of other starts) and Sessions' own (its init closes the claims it       *)
(* holds, `healer:`). A removal git answered with no answer (`unknown`, an *)
(* outside event here) may or may not have removed the tree. Both are cut: *)
(* Acts never reopens them and keeps their state claimed. So the next      *)
(* sweep that reads the tree still listed keys its claim after the cut     *)
(* one (`<path>@<head>~<id>`), and one that reads it gone records the cut  *)
(* removal `verified` and goes on to the copy.                             *)
(*                                                                         *)
(* A new branch's base (F-510): before an add that makes the branch, the   *)
(* start fetches the trunk from the project's remote and names the        *)
(* fetched head as the base. Landings move only the remote trunk          *)
(* (`Landed`, an outside event); the checkout's local trunk stays where   *)
(* it was, so a branch made from it starts behind (BaseFresh, the Break   *)
(* LocalTrunk). A failed fetch refuses the start. An existing branch is   *)
(* checked out as it is, with no fetch.                                    *)
(*                                                                         *)
(* Left abstract: the viewer's own failures (Agent.tla), which accounts    *)
(* the sessions are on, the text of the command line, the worktree's path  *)
(* and the project's data, and the setup's commands, which are one step    *)
(* that finishes or fails. Time is one flag per start, `past`: its         *)
(* deadline has passed. The deadline is wall-clock from the row's start,   *)
(* so a restart does not move it. A process exits at any time, after a     *)
(* SIGTERM or by itself, or never: then Recoveries ends it. Other programs *)
(* on the host take free pids, so a pid is reused.                         *)
(* Delegate.tla's single start step stands for this whole spec.            *)
(*                                                                         *)
(* Cues (F-64): `cued` is a cue Sessions has not handled yet. The Registry *)
(* cues when the process a file names exits or is killed, the sampler when *)
(* a socket goes away (absent or stale), and the framework's start settles *)
(* every row. A cue reaches nothing while the framework is down, and a     *)
(* restart loses one not handled. RunningSettled and StopSettled with no   *)
(* stop under way run only at a cue, and handle it; CueIdle handles a cue  *)
(* they cannot act on. A cue for any other row is dropped (Cueable): Adopt *)
(* and ReRead keep the fairness of F-17 (F-64's new-1).                    *)
(*                                                                         *)
(* A socket apart from its process (F-64): `sock` says dtach answers on    *)
(* the socket. DtachExits is dtach ending once its process has, and        *)
(* DtachKilled a hard kill of dtach (`MaxHardKills` of them), which leaves *)
(* a stale socket while the process runs on, unheld. Assumed: a hard kill  *)
(* comes only once the session file names the process. One before, with    *)
(* the process left running and no file yet, leaves a process no reader    *)
(* of the framework can find (F-64's new-2).                               *)
(*                                                                         *)
(* Fairness: the framework's steps happen while they stay possible, dtach  *)
(* exits once its process has, and time passes. Processes, other programs  *)
(* and people act or not: a person may never clear a failed end. A KILL    *)
(* fails only while the name's clears are fewer than `MaxClears`, which    *)
(* bounds the failures; with it 0 every KILL ends its process.             *)
(*                                                                         *)
(* A session's name (F-427b, `Yields`): Claude Code writes the name the     *)
(* launch gave `--name` into the session file, unless another live session *)
(* on the host holds it: then the file has another name (`nameSource`      *)
(* `collision`). A person's `/rename` changes it at any time after. So a   *)
(* file is found by the pid in the hold's record, which the wrapper wrote  *)
(* before it ran the program: the record is this hold's (a hold removes    *)
(* the last one's first), and a pid names one live process, so the file   *)
(* that names the record's pid is this start's whatever its name           *)
(* (RecordFindsFile). Only when no file names that pid does the code take *)
(* one with the launch's name, for a program that runs Claude Code as a    *)
(* child, not by exec, and then only a file whose process is the record's  *)
(* child and no other row's. That guard matters: a name is yielded only    *)
(* because another live session holds it (`names[s].holder`, a foreign    *)
(* process), so an unguarded find by the name takes the holder's file and  *)
(* the row runs with another session's process (TakenByName, the Break     *)
(* NameUnguarded, fails ConfirmedIsOwn). Here every hold execs, so the     *)
(* guarded fallback finds nothing the find by pid does not. `yielded` says *)
(* the file's name is not the launch's. Sessions then copies the file's    *)
(* name onto the row of that process at each Registry cue, and a main      *)
(* session's title with it,                                                *)
(* so a resume launches under it: a fact copied by the row's one writer,   *)
(* newest, as the status line's effort is (F-347), left out here.          *)
(*                                                                         *)
(* A busy store (F-790): another connection may hold the store's write    *)
(* lock past its bound, `MaxBusy` times, each for as long as it likes     *)
(* (StoreBusy, StoreFree, with no fairness: it may stay busy for good).   *)
(* No write lands while it is busy: SetRow, and the row's direct writes,  *)
(* wait. A step that acted outside (the tree, its setup, the hold) and    *)
(* then met the busy store keeps its outcome in the call (`Owe`) and does *)
(* not act again: Repay makes only the owed write once the store is free, *)
(* and OwedPast ends the call at the start's deadline, its caller told    *)
(* unknown, leaving a starting row with no call under way for Adopt, as   *)
(* after a restart. A check that met it (CheckBusy) is owed too. The row's *)
(* `worktree` column, written when the tree's answer comes and read by    *)
(* the trust press, is not in this spec: that the hold waits for it is    *)
(* the code's, and its test's. Repay takes one owed call at a time in the *)
(* code; one name here, so the order is not modeled. StartCallEnds leaves *)
(* out a stop's call, which LateWrites has (StopCallEnds).                 *)
(*                                                                         *)
(* A stop whose late write a restart loses (F-951, `LateWrites`): with the *)
(* store busy past the stop's deadline, its caller is told unknown         *)
(* (StopTold) before the row says that the stop was late (LateWritten),    *)
(* and a restart between the two loses that write. The row keeps the       *)
(* stop's deadline and whether a person asked for the end (`end_asked`),   *)
(* so the settle reads them (OwedEnd): a person's end past its deadline is *)
(* a cut end (`end_cut`), and Recoveries ends the process. The row does    *)
(* not say whether the SIGTERM went, which only the call knew. So the      *)
(* settle reads what the stop read before it: the session is idle, and no  *)
(* row to it is sending. A person may type into it after that, so          *)
(* Recoveries has both read again right before its claim (CutOwed), and a  *)
(* settle that reads a turn puts the row back to running. Any other cut    *)
(* stop goes back to running, and its caller asks again: a move's may have *)
(* been cut before its SIGTERM. But a headless session's stop writes an    *)
(* `end_session` line, which Stream marks in the store first (`written`):  *)
(* it takes no new turn, and a second line is refused. Such a stop stays   *)
(* stopping until its deadline and is late then, whoever asked, so its     *)
(* deadline cues.                                                          *)
(*                                                                         *)
(* A settle whose read gets no answer (F-964, `Unread`): Stream or `ps`    *)
(* did not say, so the settle decides nothing, and its cue is used up      *)
(* (SettleUnread). Nothing else may cue such a row, so Sessions wakes      *)
(* again while a stop past its deadline is not settled (WakeAgain). That   *)
(* reads answer in the end is an assumption, the strong fairness of        *)
(* SpecAnswers. Not modeled: the time between two wakes, and a starting    *)
(* row, whose Adopt here needs no cue; the code wakes it the same way.     *)
(*                                                                         *)
(* Without LateWrites a stop asks, sends its                               *)
(* SIGTERM and is marked late in one step each, as before, which keeps the *)
(* other configurations as small as they were. Not modeled: the claim's    *)
(* writes and the one command between Recoveries' read and its signal,     *)
(* where a person may still type; the stop's own read and signal have such *)
(* a gap too.                                                              *)
(*                                                                         *)
(* How an end owed is looked at (F-953, `MaxMissed`): Recoveries claims an *)
(* end only at a look, and a look comes by a cue (`looks`). Sessions cues  *)
(* when a row comes to owe an end, a cut end that reads idle again         *)
(* included, and at its start; a person's clear cues by the Watch. A cue   *)
(* may be lost, and a look may fail, so Sessions cues again while a row    *)
(* owes an end (CueRepeats). A look at a state that has its claim does     *)
(* nothing, so a repeated cue runs no second end (OneEndPerState). Not     *)
(* modeled: the time between two cues. With MaxMissed = 0 an end owed is   *)
(* claimed at any time, as before, which keeps the other configurations    *)
(* as small as they were.                                                  *)
(*                                                                         *)
(* A start with its hooks off (F-893, `Bares`): a held process may run     *)
(* without the hooks its launch configured, or with none of its servers    *)
(* (`bare`). Only what it says at its start shows it, so the framework     *)
(* reads it where the start is confirmed (Confirms): for a delegate, once  *)
(* its init is read. Such a process never makes its row running. The row   *)
(* becomes an orphan that keeps why (`off`), Recoveries ends the process   *)
(* by its record as any orphan's, and the row settles stopped. `off` stays *)
(* until the name's next start. A start that configured neither a hook nor *)
(* a server has nothing to check: it is one that is not bare here. Left to *)
(* the code: what the row says is missing, a process gone after its init,  *)
(* and that a turn's lost login is not read before the start is confirmed. *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Start_<value>.cfg that TLC must fail.                       *)
(*                                                                         *)
(* Defense in depth, with no Break: the hold's refusal of a live socket.   *)
(* The row is written first and a new start needs an ended row, and a row  *)
(* ends only once its process is gone and its socket is dead, so a start   *)
(* never meets a live socket of its own name, nor a process of its name    *)
(* still running unheld (Held's ~Live, which NoHeldWithoutRow covers).     *)
(* RowEndsOnce rests on the same guards. The removal's check that no other *)
(* row holds the path, behind the check RowWritten makes: a row holds its  *)
(* path from its write until it ends. In the code, git's own refusal to    *)
(* remove a dirty worktree (no --force) is defense in depth behind the     *)
(* clean check of Adopt.                                                   *)
(*                                                                         *)
(* Sessions' contract, its start and stop (F-163): a live process or       *)
(* socket only under a row that has not ended (NoHeldWithoutRow); a row    *)
(* ends once per start (RowEndsOnce); a signal only by the record's pid    *)
(* and start time (KillsOwnOnly); a SIGTERM only into an idle session      *)
(* (TermsOnlyIdle); every starting, running and stopping row whose         *)
(* process is gone settles (StartingSettles, RunningSettles,               *)
(* StoppingSettles). Boxes.tla's Start is RowWritten through the hold,     *)
(* its Confirm this spec's confirm, its StopRead and Term StopAsked's      *)
(* idle read and SIGTERM, its Settle RunningSettled and StopSettled;       *)
(* LeaseWhileLive there rests on NoHeldWithoutRow. Assumed of Mailbox:     *)
(* nothing goes in once the idle read is made (Delivery.tla's              *)
(* NotCutByStop), which TermsOnlyIdle needs for a row's turn. An agent row *)
(* free (Ended: none, stopped, refused) has no process (NoHeldWithoutRow); *)
(* an orphan or unknown one may, so the owner of a lease reads this row's  *)
(* freedom, not its own status, before it says the work ended             *)
(* (Delegate.tla's WorkEndedIsFree, F-163's new-1). Not implied: Boxes.tla *)
(* leaves out refused, unknown and orphan.                                 *)
(*                                                                         *)
(* Restarts (F-164): the whole framework's (FrameworkDies and              *)
(* FrameworkStarts) and one session's agent process's (RestartAgent, B4's, *)
(* Boxes.tla's RestartAgent), in any interleaving, bounded together by     *)
(* MaxRestarts. An agent process's restart loses that session's calls      *)
(* under way, its setup and its cue, and nothing else: Recoveries' claims  *)
(* and the other sessions' calls run on. Its init re-adopts from the row   *)
(* by the same steps as the whole one's, so every property holds under    *)
(* both. With one session the two reach the same states.                   *)
(*                                                                         *)
(* Refined elsewhere (F-410, F-424): Adopt's orphan, and the start's       *)
(* unknown at its deadline, leave out the pane. For an interactive row     *)
(* Dialog.tla's Deadline refines both, for the call's deadline and a       *)
(* restart's settle alike: a pane that shows a dialog keeps the row on it, *)
(* and a pane not read (no release, or a read that failed) makes the row   *)
(* unknown with that reason, never an orphan Recoveries would end.         *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    S,            \* session names, each its own socket
    NPids,        \* pids on the host, 1..NPids
    MaxStarts,    \* starts of each name
    MaxRestarts,  \* restarts of the framework and of a session's agent process
    MaxForeign,  \* processes other programs start
    Worktrees,    \* starts add or reuse a worktree and run the setup in it
    Shared,       \* every session's worktree is at one path
    Before,       \* what a path may hold at first: a subset of {"none", "tree", "other"}
    MaxOutside,   \* paths taken and trees changed by people and other programs
    MaxHardKills, \* dtach masters killed hard, each leaving a stale socket
    MaxClears,    \* a person's clears of each name's ends; a KILL fails only while fewer
    SplitEnds,    \* Recoveries' claim and its end are two steps, so a restart may cut between
    Sweep,        \* rows end for good, and their trees are swept (F-311)
    Yields,       \* a session file may name the session other than its launch did (F-427b)
    Bares,        \* a held process may run with its hooks off (F-893)
    MaxBusy,      \* F-790: times another connection holds the store's write lock past its bound
    LateWrites,   \* a stop's SIGTERM, its answer and its late write are steps of their own (F-951)
    MaxMissed,    \* F-953: cues of an end owed that are lost, or whose look fails; 0: no cues
    Unread,       \* F-964: a settle's read of a stopping row may get no answer
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "DecideEarly",        \* the adoption decides before the start's deadline
    "DropOrphan",         \* a live socket with no file past the deadline ends refused, not orphan
    "SettleByPid",        \* a stopping row is settled by its pid alone, without its start time
    "SettleRunningByPid", \* a running row is settled by its pid alone, without its start time
    "KillByPid",          \* a kill targets the row's pid alone, without its start time
    "HoldFirst",          \* the process is held before its row is written
    "NoReRead",           \* an unknown row is never read again
    "NoHeldCheck",        \* a start takes a path another row that has not ended holds
    "ReuseDirty",         \* a start reuses a worktree with changes in it
    "ReuseOther",         \* a start reuses a path that is not a worktree on its branch
    "ReuseSkipsSetup",    \* a start that reuses a worktree does not run the setup
    "BranchAsWorktree",   \* a failed add is taken as done because its branch exists
    "RemoveInterrupted",  \* F-640: a restart removes the clean tree of a start it cut
    "SetupOutlives",      \* the setup runs without the reaper, so a restart leaves it running
    \* F-64: a socket apart from its process
    "SettleRunningBySocket",   \* a running row is settled by its socket alone
    "SettleRunningByLiveness", \* a running row is settled by its pid and start time alone
    "StopByLiveness",     \* a stopping row is settled by its pid and start time alone
    "ReReadBySocket",     \* an unknown row is stopped on a dead socket while its file names a live one
    "AdoptBySocket",      \* a starting row is refused on a dead socket while its file names a live one
    "NoSocketCue",        \* the sampler does not cue Sessions when a held socket goes away
    \* F-118: the end by SIGTERM, and Recoveries' end of an orphan
    "StopWhileBusy",      \* the stop's SIGTERM is sent while the session file reads busy
    "TermByPid",          \* the stop's SIGTERM targets the row's pid alone, without its start time
    "OrphanKept",         \* Recoveries ends a late stop's process but not an orphan's
    \* F-128: a failed end waits for a person
    "EndAgain",           \* a state whose end failed is claimed and ended again, with no clear
    "NoTryAfterClear",    \* Recoveries does not end a row again once a person cleared it
    \* F-311: the sweep of a tree no row can use
    "SweepFinished",      \* the sweep takes a free row (stopped, resumable) as ended for good
    "SweepDirty",         \* the sweep does not check that the tree is clean
    "SweepOffBranch",     \* the sweep removes a path that is not a tree on its branch
    "NoSweepHold",        \* a start writes its row at a path a sweep is under way at
    "ResumeAbsent",       \* a resume at a removed tree goes on to the setup
    "SweepKept",          \* F-640: the sweep takes an ended row's tree its main has not released
    \* F-323: a swept tree's copies
    "CopyWhileKept",      \* the sweep removes the copy of a tree it kept
    "NoCopyRetry",        \* a sweep that finds the tree absent leaves its copy
    \* F-324: a removal act a restart cut or git did not answer
    "CutClaimKept",       \* a sweep claims the cut act's own state, which Acts refuses
    \* F-427b: a session file named other than the launch's --name
    "ConfirmByName",      \* the file is found by the launch's name, not the record's pid
    "NameUnguarded",      \* with no own file found, any file with the launch's name confirms
    \* F-510: the trunk a new branch starts from
    "LocalTrunk",         \* a new branch starts from the checkout's local trunk, which lags
    \* F-790: a busy store
    "RepeatHold",         \* a store call after the hold meets a busy store, and the step runs whole again
    "NoDeadline",         \* an owed call waits for the store, not for the start's deadline
    \* F-893: a start with its hooks off
    "BareUnchecked",      \* the start's own call confirms a bare process
    "BareAdopted",        \* the adoption after a restart confirms a bare process
    "BareReRead",         \* an unknown row read again confirms a bare process
    "OffBeforeInit",      \* a start with no init yet is taken as one with its hooks off
    "OffForgotten",       \* the orphan's settle drops why the start failed
    \* F-951: a stop whose late write a restart lost
    "LateLost",           \* the settle does not read that a person's end is past its deadline
    "MoveEnded",          \* the settle takes any stop past its deadline for a person's end
    "LateUnread",         \* the settle does not read whether the session is idle
    "CutUnread",          \* Recoveries' end of a cut end does not read it again
    "WrittenRuns",        \* the settle takes a stop whose end_session was written back to running
    "NeverRepeats",       \* no one sends the cue of an end owed again
    "RepeatsOnce",        \* the cue of an end owed is sent again after the first miss only
    "OneWake"             \* a settle whose read got no answer is not made again
}

ASSUME Break \in Breaks
ASSUME NPids \in Nat /\ MaxStarts \in Nat /\ MaxRestarts \in Nat /\ MaxForeign \in Nat
ASSUME Worktrees \in BOOLEAN /\ Shared \in BOOLEAN /\ MaxOutside \in Nat /\ MaxHardKills \in Nat
ASSUME MaxClears \in Nat /\ SplitEnds \in BOOLEAN /\ Sweep \in BOOLEAN /\ Yields \in BOOLEAN
ASSUME MaxBusy \in Nat /\ Bares \in BOOLEAN /\ LateWrites \in BOOLEAN /\ MaxMissed \in Nat
ASSUME Unread \in BOOLEAN
ASSUME Before \subseteq {"none", "tree", "other"} /\ Before # {}

Pids == 1..NPids
NotAsked == [person |-> FALSE, sending |-> FALSE, over |-> FALSE, owed |-> FALSE, cut |-> FALSE,
             written |-> FALSE, termed |-> FALSE]
NoProc == [pid |-> 0, start |-> 0]
\* Each session's worktree path, named by a session; Shared puts all on one.
PathOf(s) == IF Shared THEN CHOOSE t \in S : TRUE ELSE s
Paths == {PathOf(s) : s \in S}

VARIABLES
    up,          \* the framework runs
    restarts,    \* restarts so far, the whole framework's and an agent process's
    row,         \* table: s -> "none", "starting", "running", "stopping", "stopped",
                 \*          "refused", "unknown", "orphan", "ended" (for good, F-311)
    rowProc,     \* table: s -> the pid and start time the row took from the session file
    starts,      \* table: s -> starts so far
    resume,      \* table: s -> the current start is a resume
    call,        \* in memory: s -> "none", "check", "add", "setup", "setting", "hold",
                 \*              "viewer", "wait", "stop"
    past,        \* s -> the current start's deadline has passed
    proc,        \* s -> the process of s's name, held or left running by a killed dtach, or NoProc
    sock,        \* s -> dtach answers on s's socket (live); FALSE when absent or stale
    cued,        \* in memory: s -> a cue for s came and Sessions has not handled it
    hardKills,   \* dtach masters killed hard so far
    file,        \* s -> the process the session file of that name names, or NoProc
    foreign,     \* processes of other programs
    clock,       \* start times so far: each process has its own
    late,        \* table: s -> the stop's deadline passed with its process alive
    wt,          \* disk: p -> "none", "tree" or "other"
    dirty,       \* disk: p -> the tree has changes (`git status` lists files)
    ready,       \* disk: p -> the last setup run in the tree finished
    branch,      \* git: p -> the branch of p's starts exists
    setupRuns,   \* p -> a setup's processes run in p
    outside,     \* paths taken and trees changed so far
    onTime,      \* ghost: s -> the session file came before the start's deadline
    ends,        \* ghost: s -> times the current start's row ended
    wrongKills,  \* ghost: processes killed that were not the session's own
    touched,     \* ghost: a tree was reused, set up or removed while busy
    offTree,     \* ghost: a setup or a process ran in a path that is not a tree
    removedDirty, \* ghost: a tree with changes was removed
    reusedDirty, \* ghost: a new start (not a resume) reused a tree with changes
    removedKept, \* ghost: a tree was removed while a row that ran in it was not released
    busy,        \* s -> the process's turn runs: its session file reads busy
    pidFile,     \* s -> the record the wrapper of s's last hold wrote, or NoProc
    cutTurns,    \* ghost: a SIGTERM reached a process in the middle of a turn
    names,       \* s -> F-427b: `yielded`, the session file names s other than its launch's
                 \*   --name; `holder`, another live session (a foreign process) whose file
                 \*   carries s's launch name, or NoProc
    clears,     \* table (Acts): s -> a person's clears of s's ends so far
    \* Recoveries' claims of an end, as Claim.tla's variables (RC); a state is
    \* the row's record and its clears
    claims,      \* table (Acts): the claims of an end
    acting,      \* in memory: the claims Recoveries holds and has not acted on yet
    done,        \* table (Acts): the claims acted on, let go, or settled interrupted
    acted,       \* ghost: the states an end ran on
    twice,       \* ghost: an end ran on a state an end ran on before
    cutOff,      \* ghost: the states whose claim a restart cut off before any end
    \* F-311: the sweep
    sweepCue,    \* in memory: the rows a cue asks Sessions to sweep
    sweeping,    \* in memory: the rows whose path a sweep has taken and not ended
    removedOff,  \* ghost: a sweep removed a path that was not a tree on its branch
    sweptUsable, \* ghost: a sweep removed a tree a row that may run again was at
    released,    \* table: s -> the main released the tree of s's row that ended (F-640)
    \* F-323: a swept tree's copies
    copy,        \* host: p -> a copy of p's tree is on a host (Copies' row and folder)
    stuck,       \* host: p -> the host refuses the copy's removal or does not answer
    copying,     \* in memory: the rows whose sweep removes the copies, the path still taken
    copyEarly,   \* ghost: a copy was removed while its tree was there
    \* F-324: the tree's removal act
    rmAct,       \* table (Acts): p -> "none", "open" or "cut", the newest act holding p's tree
    removing,    \* in memory: the sweeps that claimed the tree's act and have not removed it
    \* F-510: the trunk a new branch starts from
    remote,      \* git: the remote trunk's head, a count of the landings on it
    fetched,     \* in memory: s -> the remote trunk's head the start's fetch read
    staleBase,   \* ghost: a branch was made at a start from other than that start's fetch
    \* F-790: a busy store
    storeBusy,   \* another connection holds the store's write lock past its bound
    busies,      \* the times it has so far
    \* F-893: a start with its hooks off
    bare,        \* s -> the process of s's last hold runs with its hooks off
    off,         \* table: s -> the current start failed because its hooks are off
    \* F-951: a stop in steps
    asked,       \* s -> of the stop under way or cut: `person`, table: a person asked for the end;
                 \*   `sending`, table (Mailbox): a row marked before the stop may still go in;
                 \*   `over`, table: its deadline has passed; `owed`, in memory: its late write;
                 \*   `cut`, table: a settle found it past its deadline, its late write lost
                 \*   (reason `end_cut`); `written`, table (Stream): its end_session was
                 \*   written, till the process is gone; `termed`, ghost: its SIGTERM went
    \* F-953: the cues of the ends owed
    looks        \* `cue`, in memory: s -> a cue brings Recoveries a look at s's end;
                 \*   `missed`: the cues lost, or whose look failed, so far

trunk == <<remote, fetched, staleBase>>
trees == <<wt, dirty, ready, branch, setupRuns, outside, trunk>>
copyVars == <<copy, stuck, copying, copyEarly>>
cutVars == <<rmAct, removing>>
sweepVars == <<sweepCue, sweeping, removedOff, sweptUsable, released, copyVars, cutVars>>
socks == <<sock, cued, hardKills>>
treeGhosts == <<touched, offTree, removedDirty, reusedDirty, removedKept>>
records == <<busy, pidFile, cutTurns, names>>
claimVars == <<claims, acting, done, acted, twice, cutOff>>
endVars == <<clears, claimVars>>
storeVars == <<storeBusy, busies>>
bareVars == <<bare, off>>
before953 == <<up, restarts, row, rowProc, starts, resume, call, past, proc, file, foreign, clock,
               late, onTime, ends, wrongKills, trees, treeGhosts, socks, records, endVars,
               sweepVars, bareVars, asked>>
before790 == <<before953, looks>>
vars == <<before790, storeVars>>

\* F-790: a start's call that keeps an outcome its write could not store:
\* the tree's answer (then the hold), a refusal, or a check.
Owe == {"oweHold", "oweRefused", "oweWait"}

LiveProcs == ({proc[t] : t \in S} \ {NoProc}) \cup foreign
FreePids == Pids \ {q.pid : q \in LiveProcs}
Live(s) == proc[s] # NoProc
\* The file is found by the pid of the hold's record (F-427b), else by the
\* launch's name; under ConfirmByName by the name alone, which a yielded file
\* does not carry.
Found(s) ==
    IF Break = "ConfirmByName" THEN ~names[s].yielded ELSE file[s].pid = pidFile[s].pid \/ ~names[s].yielded
\* Registry's reading: the session's file, so found, names its live process.
Named(s) == Live(s) /\ file[s] = proc[s] /\ Found(s)
\* A start is confirmed by that file while its socket is live.
Confirms(s) == sock[s] /\ Named(s)
\* Liveness by pid and start time (Registry.Liveness), or by pid alone.
Alive(q) == q \in LiveProcs
AliveByPid(q) == \E r \in LiveProcs : r.pid = q.pid
Ended == {"none", "stopped", "refused", "ended"}
\* Another session's row that has not ended holds the same path.
HeldByOther(s) == \E t \in S \ {s} : PathOf(t) = PathOf(s) /\ row[t] \notin Ended
\* A process or a setup runs in path p.
Busy(p) == (\E t \in S : PathOf(t) = p /\ Live(t)) \/ setupRuns[p]
\* F-311: a row ended for good, which no start resumes; under SweepFinished
\* also a row that is merely free.
ForGood(s) == row[s] = "ended" \/ (Break = "SweepFinished" /\ row[s] \in Ended)
\* A row at path p may use its tree again: it has not ended for good.
UsableAt(p) == \E t \in S : PathOf(t) = p /\ row[t] \notin {"none", "ended"}
\* F-640: a row at path p ended for good and its main has not released its
\* tree, which stays for that main: it may read the files, or start the name
\* again in it.
KeptAt(p) == \E t \in S : PathOf(t) = p /\ row[t] = "ended" /\ ~released[t]
\* A sweep is under way at path p: at its tree, or at its copies (F-323).
SweptAt(p) == \E t \in sweeping \cup copying : PathOf(t) = p

\* Recoveries' claim of an end, in Acts (Claim.tla). The state of s's end is
\* the row's record and the person's clears of s, as the code's key is the
\* record and the time of the last clear: a clear makes the state new, and
\* nothing else does while the row waits. Under EndAgain a second claim is
\* taken on a state that has one.
RC == INSTANCE Claim WITH
        Targets <- S, Actors <- {"recoveries"}, MaxState <- 0,
        now <- [t \in S |-> <<rowProc[t], clears[t]>>],
        rows <- claims, acting <- acting, done <- done, acted <- acted, twice <- twice,
        cut <- cutOff,
        Break <- IF Break = "EndAgain" THEN "TwoClaims" ELSE "none"
EndState(s) == <<rowProc[s], clears[s]>>

\* F-951: a cut end that Recoveries may end: the session reads idle and no row
\* to it is sending, read again right before the claim.
CutOwed(s) ==
    /\ row[s] = "stopping" /\ asked[s].cut
    /\ (~busy[s] /\ ~asked[s].sending) \/ Break = "CutUnread"

\* A row Recoveries ends: a stop past its deadline, or an orphan, whose
\* record names a live process (by pid alone under KillByPid). Under
\* NoTryAfterClear a row a person cleared is not ended again.
EndOwed(s) ==
    /\ \/ row[s] = "stopping" /\ late[s]
       \/ CutOwed(s)
       \/ row[s] = "orphan" /\ Break # "OrphanKept"
    /\ \E q \in LiveProcs : q.pid = rowProc[s].pid /\ (q = rowProc[s] \/ Break = "KillByPid")
    /\ clears[s] = 0 \/ Break # "NoTryAfterClear"

\* The end of s's state ended with its process alive: the KILL failed
\* (`unknown`), or a restart cut its claim (interrupted). No second end runs
\* on that state; the row waits for a person's clear.
WaitsForPerson(s) ==
    /\ (row[s] = "stopping" /\ (late[s] \/ asked[s].cut)) \/ row[s] = "orphan"
    /\ Alive(rowProc[s])
    /\ \E c \in RC!On(s, EndState(s)) : c \in done

-----------------------------------------------------------------------------
Init ==
    /\ up = TRUE /\ restarts = 0
    /\ row = [s \in S |-> "none"] /\ rowProc = [s \in S |-> NoProc]
    /\ starts = [s \in S |-> 0] /\ resume = [s \in S |-> FALSE] /\ call = [s \in S |-> "none"]
    /\ past = [s \in S |-> FALSE] /\ proc = [s \in S |-> NoProc]
    /\ file = [s \in S |-> NoProc] /\ foreign = {} /\ clock = 0 /\ late = [s \in S |-> FALSE]
    /\ onTime = [s \in S |-> FALSE] /\ ends = [s \in S |-> 0] /\ wrongKills = {}
    /\ wt \in [Paths -> Before]
    /\ dirty \in [Paths -> BOOLEAN] /\ ready \in [Paths -> BOOLEAN]
    /\ branch \in [Paths -> BOOLEAN]
    /\ \A p \in Paths :
         /\ wt[p] # "tree" => ~dirty[p] /\ ~ready[p]
         /\ wt[p] = "tree" => branch[p]
         /\ ~Worktrees => ~branch[p]
    /\ setupRuns = [p \in Paths |-> FALSE] /\ outside = 0
    /\ touched = FALSE /\ offTree = FALSE /\ removedDirty = FALSE /\ reusedDirty = FALSE
    /\ removedKept = FALSE /\ released = [s \in S |-> FALSE]
    /\ sock = [s \in S |-> FALSE] /\ cued = [s \in S |-> FALSE] /\ hardKills = 0
    /\ busy = [s \in S |-> FALSE] /\ pidFile = [s \in S |-> NoProc] /\ cutTurns = FALSE
    /\ names = [s \in S |-> [yielded |-> FALSE, holder |-> NoProc]]
    /\ clears = [s \in S |-> 0]
    /\ claims = {} /\ acting = {} /\ done = {} /\ acted = {} /\ twice = FALSE /\ cutOff = {}
    /\ sweepCue = {} /\ sweeping = {} /\ removedOff = FALSE /\ sweptUsable = FALSE
    /\ copy = [p \in Paths |-> FALSE] /\ stuck = [p \in Paths |-> FALSE]
    /\ copying = {} /\ copyEarly = FALSE
    /\ rmAct = [p \in Paths |-> "none"] /\ removing = {}
    /\ remote = 0 /\ fetched = [s \in S |-> 0] /\ staleBase = FALSE
    /\ storeBusy = FALSE /\ busies = 0
    /\ bare = [s \in S |-> FALSE] /\ off = [s \in S |-> FALSE]
    /\ asked = [s \in S |-> NotAsked]
    /\ looks = [cue |-> [s \in S |-> FALSE], missed |-> 0]

\* Writes row s's status; entering an ended status counts as its end. No
\* write lands while the store is busy (F-790).
SetRow(s, st) ==
    /\ ~storeBusy
    /\ row' = [row EXCEPT ![s] = st]
    /\ ends' = IF st \in {"stopped", "refused"} THEN [ends EXCEPT ![s] = @ + 1] ELSE ends

\* A start Confirms holds for (F-893): its row runs with the process the file
\* names, or, when that process runs with its hooks off, is an orphan that
\* keeps why, for Recoveries to end. Under the Break `brk` it is not checked.
Confirmed(s, brk) ==
    /\ rowProc' = [rowProc EXCEPT ![s] = file[s]]
    /\ IF ~bare[s] \/ Break = brk
         THEN SetRow(s, "running") /\ UNCHANGED off
         ELSE SetRow(s, "orphan") /\ off' = [off EXCEPT ![s] = TRUE]

\* A start refused at a step that acted outside: the row is written refused
\* and the call ends; or the store is busy, and the call keeps the refusal
\* for Repay (F-790).
Refused(s) ==
    \/ /\ SetRow(s, "refused") /\ call' = [call EXCEPT ![s] = "none"]
    \/ /\ storeBusy
       /\ call' = [call EXCEPT ![s] = "oweRefused"]
       /\ UNCHANGED <<row, ends>>

\* A cue settles only a running or stopping row with no call under way here:
\* Adopt and ReRead do not wait for one. A cue for any other row settles
\* nothing, so the model drops it, which keeps the search small.
Cueable(s) == call[s] = "none" /\ row[s] \in {"running", "stopping", "orphan"}
\* A reader's cue for s, when c holds; one that comes while the framework is
\* down reaches nothing.
Cue(s, c) == cued' = [cued EXCEPT ![s] = @ \/ (up /\ c /\ Cueable(s))]
\* Sessions handled s's cue.
Handled(s) == cued' = [cued EXCEPT ![s] = FALSE]

\* A signal to the process with pid and start time `q0` (Holder.Process): the
\* check and the signal run in one shell on the host, so a pid another program
\* took is not reached. Under the Break `brk` the pid alone is matched. A
\* process other than s's own that it reaches ends (a wrong kill); s's own ends
\* when it will, or at once when `final` holds (KILL).
Signal(s, q0, brk, final) ==
    LET hit == {q \in LiveProcs : q.pid = q0.pid /\ (q = q0 \/ Break = brk)}
        gone == IF final THEN hit ELSE hit \ {proc[s]}
    IN /\ proc' = [t \in S |-> IF proc[t] \in gone THEN NoProc ELSE proc[t]]
       /\ busy' = [t \in S |-> busy[t] /\ proc[t] \notin gone]
       /\ foreign' = foreign \ gone
       /\ wrongKills' = wrongKills \cup (hit \ {proc[s]})
       /\ cutTurns' = (cutTurns \/ (proc[s] \in hit /\ busy[s]))

\* F-640: a restart keeps the worktree of a start it cut, as any end does;
\* only its main's release lets the sweep take it. Under RemoveInterrupted
\* the restart removes it, as F-55 did, when it is a tree on s's branch,
\* clean, and no other row holds it: a resume's tree, whose main still
\* needs it, goes with the start that was cut.
Remove(s) ==
    LET p == PathOf(s) IN
    IF /\ Break = "RemoveInterrupted" /\ Worktrees /\ wt[p] = "tree"
       /\ ~dirty[p] /\ ~HeldByOther(s)
      THEN /\ wt' = [wt EXCEPT ![p] = "none"]
           /\ dirty' = [dirty EXCEPT ![p] = FALSE] /\ ready' = [ready EXCEPT ![p] = FALSE]
           /\ touched' = (touched \/ Busy(p))
           /\ removedKept' = TRUE
           /\ UNCHANGED <<branch, setupRuns, outside, offTree, removedDirty, reusedDirty, trunk>>
      ELSE UNCHANGED <<trees, treeGhosts>>

-----------------------------------------------------------------------------
(* The framework: its table survives a restart; its calls do not, and the  *)
(* reaper ends a setup under way with them                                 *)

FrameworkDies ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1
    /\ call' = [s \in S |-> "none"]
    /\ setupRuns' = IF Break = "SetupOutlives" THEN setupRuns ELSE [p \in Paths |-> FALSE]
    /\ cued' = [s \in S |-> FALSE]
    /\ asked' = [s \in S |-> [asked[s] EXCEPT !.owed = FALSE]]
    /\ RC!Restart
    /\ sweepCue' = {} /\ sweeping' = {} /\ copying' = {}
    \* F-324: Acts' next start closes an open removal interrupted.
    /\ removing' = {}
    /\ rmAct' = [p \in Paths |-> IF rmAct[p] = "open" THEN "cut" ELSE rmAct[p]]
    /\ UNCHANGED <<removedOff, sweptUsable, released, copy, stuck, copyEarly>>
    /\ UNCHANGED <<late, row, rowProc, starts, resume, past, proc, file, foreign, clock, onTime,
                   ends, wrongKills, wt, dirty, ready, branch, outside, treeGhosts, sock,
                   hardKills, records, clears, trunk>>

\* Sessions settles every row when it starts: a cue for each. Ends' start
\* asks for a sweep of every row ended for good (F-311).
FrameworkStarts ==
    /\ ~up /\ up' = TRUE
    /\ cued' = [s \in S |-> Cueable(s)]
    /\ sweepCue' = IF Sweep THEN {s \in S : ForGood(s) /\ row[s] # "none"} ELSE {}
    /\ UNCHANGED <<sweeping, removedOff, sweptUsable, released, copyVars, cutVars>>
    /\ UNCHANGED <<late, restarts, row, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, onTime, ends, wrongKills, trees, treeGhosts, sock, hardKills,
                   records, endVars>>

\* One session's agent process crashes and its supervisor starts it again
\* (B4), in one step: nothing reads its memory in between, and a cue lost in
\* between is one its init gives again. Its calls under way go, and with
\* them a setup under way, whose reaper ends with its caller. Its row, its
\* process outside, Recoveries' claims (the Watch's, not the agent's) and
\* every other session's state stay. Its init settles its row as the
\* framework's start does: a cue for it, and Adopt and ReRead as before.
RestartAgent(s) ==
    /\ up /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ call' = [call EXCEPT ![s] = "none"]
    /\ setupRuns' = IF call[s] = "setting" /\ Break # "SetupOutlives"
                      THEN [setupRuns EXCEPT ![PathOf(s)] = FALSE] ELSE setupRuns
    /\ cued' = [cued EXCEPT ![s] = row[s] \in {"running", "stopping", "orphan"}]
    /\ asked' = [asked EXCEPT ![s].owed = FALSE]
    \* Its sweep's cue and a sweep under way go too, until the tree's next start.
    /\ sweepCue' = sweepCue \ {s} /\ sweeping' = sweeping \ {s} /\ copying' = copying \ {s}
    \* F-324: its init closes the removal it held (`healer:`), interrupted.
    /\ removing' = removing \ {s}
    /\ rmAct' = IF s \in removing THEN [rmAct EXCEPT ![PathOf(s)] = "cut"] ELSE rmAct
    /\ UNCHANGED <<removedOff, sweptUsable, released, copy, stuck, copyEarly>>
    /\ UNCHANGED <<late, up, row, rowProc, starts, resume, past, proc, file, foreign, clock,
                   onTime, ends, wrongKills, wt, dirty, ready, branch, outside, treeGhosts, sock,
                   hardKills, records, endVars, trunk>>

-----------------------------------------------------------------------------
(* The outside: processes, dtach, other programs, people, Claude Code's     *)
(* file, time                                                              *)

\* The process ends; its socket stays live until dtach exits. The Registry
\* cues when a file named it.
ProcExits(s) ==
    /\ Live(s) /\ proc' = [proc EXCEPT ![s] = NoProc]
    /\ busy' = [busy EXCEPT ![s] = FALSE]
    /\ Cue(s, Named(s))
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, file, foreign,
                   clock, onTime, ends, wrongKills, trees, treeGhosts, sock, hardKills, pidFile,
                   cutTurns, names, endVars>>

\* A turn starts in a running session (a message went in), and its session
\* file reads busy; it ends, and the file reads idle.
TurnStarts(s) ==
    /\ Named(s) /\ row[s] = "running" /\ ~busy[s]
    /\ busy' = [busy EXCEPT ![s] = TRUE]
    /\ UNCHANGED <<up, restarts, row, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, late, onTime, ends, wrongKills, trees, treeGhosts, socks, pidFile,
                   cutTurns, names, endVars>>

TurnEnds(s) ==
    /\ busy[s] /\ busy' = [busy EXCEPT ![s] = FALSE]
    /\ UNCHANGED <<up, restarts, row, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, late, onTime, ends, wrongKills, trees, treeGhosts, socks, pidFile,
                   cutTurns, names, endVars>>

\* dtach exits once its process has, and removes its socket; the sampler
\* sees the socket go and cues.
DtachExits(s) ==
    /\ sock[s] /\ ~Live(s)
    /\ sock' = [sock EXCEPT ![s] = FALSE]
    /\ Cue(s, Break # "NoSocketCue")
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, hardKills,
                   records, endVars>>

\* dtach is killed hard: its socket is left stale, and its process runs on,
\* unheld, until it exits. Only once a file names the process (assumed).
DtachKilled(s) ==
    /\ hardKills < MaxHardKills /\ sock[s] /\ Named(s)
    /\ sock' = [sock EXCEPT ![s] = FALSE] /\ hardKills' = hardKills + 1
    /\ Cue(s, Break # "NoSocketCue")
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, records, endVars>>

\* Another program starts and takes a free pid, perhaps one a session had.
ForeignStarts ==
    /\ Cardinality(foreign) < MaxForeign
    /\ \E p \in FreePids : foreign' = foreign \cup {[pid |-> p, start |-> clock + 1]}
    /\ clock' = clock + 1
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   onTime, ends, wrongKills, trees, treeGhosts, socks, records, endVars>>

\* Claude Code writes its session file, perhaps late, with the session's name,
\* or with another when a live session holds that one (Yields).
FileWritten(s) ==
    /\ Live(s) /\ file[s] # proc[s]
    /\ file' = [file EXCEPT ![s] = proc[s]]
    /\ onTime' = [onTime EXCEPT ![s] = ~past[s]]
    /\ \E y \in IF Yields THEN BOOLEAN ELSE {FALSE} : names' = [names EXCEPT ![s].yielded = y]
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, foreign,
                   clock, ends, wrongKills, trees, treeGhosts, socks, busy, pidFile, cutTurns,
                   endVars>>

\* A person's /rename, at any time once the file is written (Yields).
Renamed(s) ==
    /\ Yields /\ Live(s) /\ file[s] = proc[s] /\ ~names[s].yielded
    /\ names' = [names EXCEPT ![s].yielded = TRUE]
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, busy,
                   pidFile, cutTurns, endVars>>

\* Another live session on the host carries s's launch name (Yields): its
\* file, not s's, is the one with that name, so s's own is yielded.
NameHeld(s) ==
    /\ Yields /\ names[s].holder = NoProc
    /\ \E q \in foreign : names' = [names EXCEPT ![s].holder = q]
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, busy,
                   pidFile, cutTurns, endVars>>

Tick(s) ==
    /\ row[s] = "starting" /\ ~past[s] /\ past' = [past EXCEPT ![s] = TRUE]
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, proc, file, foreign,
                   clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records, endVars>>

\* A person or a program makes a directory at a free path.
PathTaken(p) ==
    /\ outside < MaxOutside /\ wt[p] = "none"
    /\ wt' = [wt EXCEPT ![p] = "other"] /\ outside' = outside + 1
    /\ UNCHANGED <<up, restarts, row, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, late, onTime, ends, wrongKills, dirty, ready, branch, setupRuns, trunk,
                   treeGhosts, socks, records, endVars>>

\* Someone changes files in a tree: its agent, a person, or an add cut midway.
TreeChanged(p) ==
    /\ outside < MaxOutside /\ wt[p] = "tree" /\ ~dirty[p]
    /\ dirty' = [dirty EXCEPT ![p] = TRUE] /\ outside' = outside + 1
    /\ UNCHANGED <<up, restarts, row, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, late, onTime, ends, wrongKills, wt, ready, branch, setupRuns, trunk,
                   treeGhosts, socks, records, endVars>>

\* A change lands on the remote trunk (F-510), by a lander or a person.
Landed ==
    /\ Worktrees /\ outside < MaxOutside
    /\ remote' = remote + 1 /\ outside' = outside + 1
    /\ UNCHANGED <<up, restarts, row, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, late, onTime, ends, wrongKills, wt, dirty, ready, branch, setupRuns,
                   fetched, staleBase, treeGhosts, socks, records, endVars>>

\* A setup a restart left running (SetupOutlives only) ends by itself.
LeftSetupEnds(p) ==
    /\ setupRuns[p] /\ \A s \in S : PathOf(s) = p => call[s] # "setting"
    /\ setupRuns' = [setupRuns EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<up, restarts, row, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, late, onTime, ends, wrongKills, wt, dirty, ready, branch, outside, trunk,
                   treeGhosts, socks, records, endVars>>

-----------------------------------------------------------------------------
(* A start, in the order it runs *)

\* The row first, as starting, with its path; a worktree start first checks
\* that no other row that has not ended holds the path. A later start of a
\* name may be a resume. Under HoldFirst the row waits for the viewer.
RowWritten(s) ==
    /\ up /\ call[s] = "none" /\ row[s] \in Ended /\ starts[s] < MaxStarts /\ ~storeBusy
    /\ Worktrees => (~HeldByOther(s) \/ Break = "NoHeldCheck")
    \* F-311: no row is written at a path a sweep has taken.
    /\ Worktrees => (~SweptAt(PathOf(s)) \/ Break = "NoSweepHold")
    /\ row' = IF Break = "HoldFirst" THEN row ELSE [row EXCEPT ![s] = "starting"]
    /\ rowProc' = [rowProc EXCEPT ![s] = NoProc]
    /\ starts' = [starts EXCEPT ![s] = @ + 1]
    /\ \E r \in IF Worktrees /\ starts[s] > 0 THEN BOOLEAN ELSE {FALSE} :
         resume' = [resume EXCEPT ![s] = r]
    /\ call' = [call EXCEPT ![s] = IF Worktrees THEN "check" ELSE "hold"]
    /\ past' = [past EXCEPT ![s] = FALSE]
    /\ onTime' = [onTime EXCEPT ![s] = FALSE]
    /\ ends' = [ends EXCEPT ![s] = 0]
    /\ bare' = [bare EXCEPT ![s] = FALSE] /\ off' = [off EXCEPT ![s] = FALSE]
    /\ UNCHANGED <<late, up, restarts, proc, file, foreign, clock, wrongKills, trees, treeGhosts,
                   socks, records, endVars>>

\* The checks of the path (git worktree list, git status): absent, so it is
\* added; a tree on the branch, reused when clean or for a resume; anything
\* else refused. A resume needs its tree. Before an add that makes its branch
\* (`-b`), the start fetches the remote trunk (F-510): the head it read is
\* the new branch's base, or the fetch fails and the start is refused.
Checked(s) ==
    /\ up /\ call[s] = "check"
    /\ LET p == PathOf(s)
           reuse == \/ /\ \/ wt[p] = "tree"
                          \/ wt[p] = "other" /\ Break = "ReuseOther"
                       /\ ~dirty[p] \/ resume[s] \/ Break = "ReuseDirty"
                    \/ wt[p] = "none" /\ resume[s] /\ Break = "ResumeAbsent"
       IN \/ /\ wt[p] = "none" /\ ~resume[s] /\ branch[p]
             /\ call' = [call EXCEPT ![s] = "add"]
             /\ UNCHANGED <<row, ends, treeGhosts, fetched>>
          \/ /\ wt[p] = "none" /\ ~resume[s] /\ ~branch[p]
             /\ \/ /\ fetched' = [fetched EXCEPT ![s] = remote]
                   /\ call' = [call EXCEPT ![s] = "add"]
                   /\ UNCHANGED <<row, ends>>
                \/ /\ Refused(s)
                   /\ UNCHANGED fetched
             /\ UNCHANGED treeGhosts
          \/ /\ reuse
             /\ call' = [call EXCEPT ![s] = IF Break = "ReuseSkipsSetup" THEN "hold" ELSE "setup"]
             /\ touched' = (touched \/ Busy(p))
             /\ reusedDirty' = (reusedDirty \/ (dirty[p] /\ ~resume[s]))
             /\ UNCHANGED <<row, ends, offTree, removedDirty, removedKept, fetched>>
          \/ /\ ~reuse /\ (wt[p] # "none" \/ resume[s])
             /\ Refused(s)
             /\ UNCHANGED <<treeGhosts, fetched>>
    /\ UNCHANGED <<late, up, restarts, rowProc, starts, resume, past, proc, file, foreign, clock,
                   onTime, wrongKills, wt, dirty, ready, branch, setupRuns, outside, remote,
                   staleBase, socks, records, endVars>>

\* git worktree add: with -b when the branch does not exist. At a path taken
\* since the check it fails, and a -b leaves its new branch behind. A -b names
\* the fetched remote trunk as the base; under LocalTrunk the checkout's
\* local trunk, which no step moves: landings are on the remote, and the
\* checkout runs detached.
Added(s) ==
    /\ up /\ call[s] = "add"
    /\ LET base == IF Break = "LocalTrunk" THEN 0 ELSE fetched[s]
       IN staleBase' = (staleBase \/ (~branch[PathOf(s)] /\ base # fetched[s]))
    /\ LET p == PathOf(s) IN
       \/ /\ wt[p] = "none"
          /\ wt' = [wt EXCEPT ![p] = "tree"] /\ branch' = [branch EXCEPT ![p] = TRUE]
          /\ call' = [call EXCEPT ![s] = "setup"]
          /\ UNCHANGED <<row, ends>>
       \/ /\ wt[p] # "none"
          /\ branch' = [branch EXCEPT ![p] = TRUE] /\ UNCHANGED wt
          \* The design reads the worktree list, never the branch, for what the add did.
          /\ IF Break = "BranchAsWorktree" /\ branch'[p]
               THEN call' = [call EXCEPT ![s] = "setup"] /\ UNCHANGED <<row, ends>>
               ELSE Refused(s)
    /\ UNCHANGED <<late, up, restarts, rowProc, starts, resume, past, proc, file, foreign, clock,
                   onTime, wrongKills, dirty, ready, setupRuns, outside, remote, fetched,
                   treeGhosts, socks, records, endVars>>

\* The project's setup starts in the path; what it builds is not ready yet.
SetupStarts(s) ==
    /\ up /\ call[s] = "setup"
    /\ LET p == PathOf(s) IN
       /\ setupRuns' = [setupRuns EXCEPT ![p] = TRUE]
       /\ ready' = [ready EXCEPT ![p] = FALSE]
       /\ touched' = (touched \/ Busy(p))
       /\ offTree' = (offTree \/ wt[p] # "tree")
    /\ call' = [call EXCEPT ![s] = "setting"]
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, past, proc, file, foreign,
                   clock, onTime, ends, wrongKills, wt, dirty, branch, outside, trunk, removedDirty,
                   reusedDirty, removedKept, socks, records, endVars>>

\* The setup finishes, and the start goes on to the hold; or it fails or
\* passes its deadline, and the start is refused, the tree left as it is.
SetupEnds(s) ==
    /\ up /\ call[s] = "setting"
    /\ LET p == PathOf(s) IN
       /\ setupRuns' = [setupRuns EXCEPT ![p] = FALSE]
       \* The tree's answer is written first (`worktree`); on a busy store the
       \* call keeps it, and holds nothing until Repay (F-790).
       /\ \/ /\ ready' = [ready EXCEPT ![p] = TRUE]
             /\ call' = [call EXCEPT ![s] = IF storeBusy THEN "oweHold" ELSE "hold"]
             /\ UNCHANGED <<row, ends>>
          \/ /\ Refused(s)
             /\ UNCHANGED ready
    /\ UNCHANGED <<late, up, restarts, rowProc, starts, resume, past, proc, file, foreign, clock,
                   onTime, wrongKills, wt, dirty, branch, outside, trunk, treeGhosts, socks,
                   records, endVars>>

\* dtach -n: the process is held on a live socket; or the hold is refused,
\* with nothing held; or it answers unknown, and the start waits for the
\* file either way. dtach refuses a live socket; a name's process left
\* running by a killed dtach is gone before its row ends (NoHeldWithoutRow).
\* Holder.Process removes the last hold's record first, and the wrapper writes
\* the new process's before it execs the program: one step here.
Held(s) ==
    /\ up /\ call[s] = "hold"
    /\ \/ /\ ~Live(s) /\ ~sock[s] /\ FreePids # {}
          /\ \E p \in FreePids :
               /\ proc' = [proc EXCEPT ![s] = [pid |-> p, start |-> clock + 1]]
               /\ pidFile' = [pidFile EXCEPT ![s] = [pid |-> p, start |-> clock + 1]]
          /\ sock' = [sock EXCEPT ![s] = TRUE]
          /\ clock' = clock + 1
          \* F-790: the viewer's write after the hold skips a busy store. Under
          \* RepeatHold a store call after the hold meets it, and the step,
          \* run whole again, holds again.
          /\ call' = [call EXCEPT ![s] = IF Break = "RepeatHold" /\ storeBusy THEN "hold"
                                                                           ELSE "viewer"]
          /\ offTree' = (offTree \/ (Worktrees /\ wt[PathOf(s)] # "tree"))
          /\ \E b \in IF Bares THEN BOOLEAN ELSE {FALSE} : bare' = [bare EXCEPT ![s] = b]
          /\ UNCHANGED <<row, ends>>
       \/ /\ ~Live(s)
          /\ call' = [call EXCEPT ![s] = "viewer"]
          /\ pidFile' = [pidFile EXCEPT ![s] = NoProc]
          /\ UNCHANGED <<row, ends, proc, clock, offTree, sock, bare>>
       \/ /\ Refused(s)
          /\ pidFile' = [pidFile EXCEPT ![s] = NoProc]
          /\ UNCHANGED <<proc, clock, offTree, sock, bare>>
    /\ UNCHANGED <<late, up, restarts, rowProc, starts, resume, past, file, foreign, onTime,
                   wrongKills, trees, touched, removedDirty, reusedDirty, removedKept, cued,
                   hardKills, busy, cutTurns, names, endVars, off>>

\* The viewer opens, or fails and leaves the process running (Agent.tla).
ViewerOpened(s) ==
    /\ up /\ call[s] = "viewer"
    /\ call' = [call EXCEPT ![s] = "wait"]
    /\ row' = IF Break = "HoldFirst" THEN [row EXCEPT ![s] = "starting"] ELSE row
    /\ UNCHANGED <<late, up, restarts, rowProc, starts, resume, past, proc, file, foreign, clock,
                   onTime, ends, wrongKills, trees, treeGhosts, socks, records, endVars>>

\* The call reads the Registry until its deadline: running, an orphan with
\* its hooks off (F-893), or unknown.
StartDecided(s) ==
    /\ up /\ call[s] = "wait" /\ row[s] = "starting"
    /\ \/ Confirms(s) /\ Confirmed(s, "BareUnchecked")
       \/ /\ ~Confirms(s) /\ past[s]
          /\ SetRow(s, "unknown") /\ UNCHANGED <<rowProc, off>>
       \/ /\ Break = "OffBeforeInit" /\ sock[s] /\ ~Confirms(s)
          /\ SetRow(s, "orphan") /\ rowProc' = [rowProc EXCEPT ![s] = pidFile[s]]
          /\ off' = [off EXCEPT ![s] = TRUE]
    /\ call' = [call EXCEPT ![s] = "none"]
    /\ UNCHANGED <<bare, late, up, restarts, starts, resume, past, proc, file, foreign, clock, onTime,
                   wrongKills, trees, treeGhosts, socks, records, endVars>>

-----------------------------------------------------------------------------
(* F-790: a busy store during a start *)

\* Another connection takes the store's write lock past its bound, or lets
\* it go. Nothing makes it let go: it may stay busy for good.
StoreBusy ==
    /\ ~storeBusy /\ busies < MaxBusy
    /\ storeBusy' = TRUE /\ busies' = busies + 1
    /\ UNCHANGED before790
StoreFree ==
    /\ storeBusy /\ storeBusy' = FALSE
    /\ UNCHANGED <<before790, busies>>

\* A check that meets the busy store is owed, its call kept as it was.
CheckBusy(s) ==
    /\ up /\ storeBusy /\ call[s] = "wait" /\ row[s] = "starting"
    /\ call' = [call EXCEPT ![s] = "oweWait"]
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, past, proc, file, foreign,
                   clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records, endVars>>

\* The look, once the store is free, makes the owed write and nothing else:
\* the call goes on from where the step left it.
Repay(s) ==
    /\ up /\ call[s] \in Owe
    /\ CASE call[s] = "oweRefused" -> Refused(s)
          [] call[s] = "oweHold" -> /\ ~storeBusy /\ call' = [call EXCEPT ![s] = "hold"]
                                    /\ UNCHANGED <<row, ends>>
          [] OTHER -> /\ ~storeBusy /\ call' = [call EXCEPT ![s] = "wait"]
                      /\ UNCHANGED <<row, ends>>
    /\ call'[s] \notin Owe
    /\ UNCHANGED <<late, up, restarts, rowProc, starts, resume, past, proc, file, foreign, clock,
                   onTime, wrongKills, trees, treeGhosts, socks, records, endVars>>

\* At the start's deadline the look ends an owed call, wherever its turn
\* stands, and tells its caller unknown with nothing written: the row stays
\* starting with no call under way, for Adopt. Under NoDeadline the call
\* waits for the store.
OwedPast(s) ==
    /\ up /\ call[s] \in Owe /\ past[s] /\ Break # "NoDeadline"
    /\ call' = [call EXCEPT ![s] = "none"]
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, past, proc, file, foreign,
                   clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records, endVars>>

-----------------------------------------------------------------------------
(* After a restart: a starting row with no call under way *)

\* Adopted when its file names its live process and its socket is live;
\* otherwise, once the start's deadline has passed, an orphan row for a live
\* socket, with the record its wrapper wrote (Holder.Process), and one with
\* the file's pid and start time for a dead socket while the file names a
\* live process (dtach killed hard); refused{interrupted} for the rest. Each
\* keeps its worktree (F-640; Remove under RemoveInterrupted).
Adopt(s) ==
    /\ up /\ call[s] = "none" /\ row[s] = "starting"
    /\ \/ /\ Confirms(s) /\ Confirmed(s, "BareAdopted")
          /\ UNCHANGED <<trees, treeGhosts>>
       \/ /\ ~Confirms(s) /\ (past[s] \/ Break = "DecideEarly") /\ UNCHANGED off
          /\ LET unheld == ~sock[s] /\ Named(s)
             IN IF \/ sock[s] /\ Break # "DropOrphan"
                   \/ unheld /\ Break # "AdoptBySocket"
                  THEN /\ SetRow(s, "orphan")
                       /\ rowProc' = [rowProc EXCEPT ![s] = IF unheld THEN file[s]
                                                                          ELSE pidFile[s]]
                       /\ UNCHANGED <<trees, treeGhosts>>
                  ELSE SetRow(s, "refused") /\ Remove(s) /\ UNCHANGED rowProc
    /\ UNCHANGED <<bare, late, up, restarts, starts, resume, call, past, proc, file, foreign, clock,
                   onTime, wrongKills, socks, records, endVars>>

\* An unknown row is read again until it is running or gone: running when
\* confirmed; on a dead socket, an orphan with the file's pid and start time
\* while the file names a live process, stopped otherwise.
ReRead(s) ==
    /\ up /\ call[s] = "none" /\ row[s] = "unknown" /\ Break # "NoReRead"
    /\ \/ Confirms(s) /\ Confirmed(s, "BareReRead")
       \/ /\ ~sock[s] /\ Named(s) /\ Break # "ReReadBySocket" /\ UNCHANGED off
          /\ SetRow(s, "orphan") /\ rowProc' = [rowProc EXCEPT ![s] = file[s]]
       \/ /\ ~sock[s] /\ (~Named(s) \/ Break = "ReReadBySocket")
          /\ SetRow(s, "stopped") /\ UNCHANGED <<rowProc, off>>
    /\ UNCHANGED <<bare, late, up, restarts, starts, resume, call, past, proc, file, foreign, clock,
                   onTime, wrongKills, trees, treeGhosts, socks, records, endVars>>

\* Under NameUnguarded only: a start, or an unknown row read again, that finds
\* no file of its own takes the live file with its launch's name, the
\* holder's: Sessions.confirm/3's fallback by name without its guards.
TakenByName(s) ==
    /\ Break = "NameUnguarded"
    /\ up /\ call[s] \in {"wait", "none"} /\ row[s] \in {"starting", "unknown"}
    /\ sock[s] /\ ~Named(s) /\ Alive(names[s].holder)
    /\ SetRow(s, "running") /\ rowProc' = [rowProc EXCEPT ![s] = names[s].holder]
    /\ call' = [call EXCEPT ![s] = "none"]
    /\ UNCHANGED <<late, up, restarts, starts, resume, past, proc, file, foreign, clock, onTime,
                   wrongKills, trees, treeGhosts, socks, records, endVars>>

-----------------------------------------------------------------------------
(* A stop *)

\* SIGTERM, once the session file that names the row's process reads idle, to
\* that process by its pid and start time; it exits when it will. A process
\* already gone is sent nothing, and the row settles.
StopAsked(s) ==
    /\ ~LateWrites /\ up /\ call[s] = "none" /\ row[s] = "running"
    /\ file[s] = rowProc[s] /\ (~busy[s] \/ Break = "StopWhileBusy") /\ ~storeBusy
    /\ Signal(s, rowProc[s], "TermByPid", FALSE)
    /\ row' = [row EXCEPT ![s] = "stopping"]
    /\ call' = [call EXCEPT ![s] = "stop"]
    /\ late' = [late EXCEPT ![s] = FALSE]
    /\ UNCHANGED <<up, restarts, rowProc, starts, resume, past, file, clock, onTime,
                   ends, trees, treeGhosts, socks, pidFile, names, endVars>>

\* A stopping row's process is gone by the row's pid and start time, and its
\* socket is dead.
StopGone(s) == ~IF Break = "SettleByPid" THEN AliveByPid(rowProc[s]) ELSE Alive(rowProc[s])
StopDead(s) == ~sock[s] \/ Break = "StopByLiveness"
\* F-951: a headless session's stop whose end_session was written.
Written(s) == asked[s].written /\ Break # "WrittenRuns"

\* What a cue's settle decides of a stopping row with no stop under way.
StopDecides(s) ==
    /\ call[s] = "none" /\ row[s] = "stopping"
    /\ (StopGone(s) /\ StopDead(s)) \/ (~StopGone(s) /\ ~late[s]
                          /\ (~asked[s].cut \/ busy[s]) /\ (Written(s) => asked[s].over))

\* F-951: a person's end whose deadline passed and whose late write was lost.
\* Marked once: a cut end is not judged again, but a turn read in it ends it.
\* The session reads idle and no row to it is sending, so no turn is cut
\* though the SIGTERM may never have gone.
OwedEnd(s) ==
    /\ LateWrites /\ asked[s].over /\ ~asked[s].cut /\ ~asked[s].written /\ Break # "LateLost"
    /\ asked[s].person \/ Break = "MoveEnded"
    /\ (~busy[s] /\ ~asked[s].sending) \/ Break = "LateUnread"

\* Stopped when its process is gone and its socket is dead; with no stop
\* under way (after a restart or the stop's deadline), at a cue, and running
\* when its process is alive, unless the stop was late: that row stays
\* stopping for Recoveries, and so does an owed end, marked cut now, until a
\* settle reads a turn in it (F-951).
\* Within the stop, its own reads until its deadline.
StopSettled(s) ==
    /\ up /\ row[s] = "stopping"
    /\ call[s] = "stop" \/ (call[s] = "none" /\ cued[s])
    /\ \/ /\ \/ StopGone(s) /\ StopDead(s) /\ SetRow(s, "stopped")
             \/ /\ ~StopGone(s) /\ call[s] = "none" /\ ~late[s] /\ ~OwedEnd(s)
                /\ ~asked[s].cut \/ busy[s]
                /\ ~Written(s)
                /\ SetRow(s, "running")
          \* The mark is Stream's, and stays with the process.
          /\ asked' = [asked EXCEPT ![s] = [NotAsked EXCEPT
                         !.written = asked[s].written /\ ~StopGone(s)]]
          /\ UNCHANGED late
       \/ /\ ~StopGone(s) /\ call[s] = "none" /\ ~late[s] /\ OwedEnd(s) /\ ~storeBusy
          /\ asked' = [asked EXCEPT ![s].cut = TRUE] /\ UNCHANGED <<row, ends, late>>
       \/ /\ ~StopGone(s) /\ call[s] = "none" /\ ~late[s] /\ Written(s) /\ asked[s].over
          /\ ~storeBusy
          /\ late' = [late EXCEPT ![s] = TRUE] /\ UNCHANGED <<row, ends, asked>>
    /\ call' = [call EXCEPT ![s] = "none"]
    /\ IF call[s] = "none" THEN Handled(s) ELSE UNCHANGED cued
    /\ IF row'[s] = "stopped" THEN RC!Passes({s}) ELSE UNCHANGED claimVars
    /\ UNCHANGED <<up, restarts, rowProc, starts, resume, past, proc, file, foreign, clock,
                   onTime, wrongKills, trees, treeGhosts, sock, hardKills, records, clears>>

\* The stop's deadline passed with the process alive, or gone while its
\* socket is still live: the row stays stopping, with no call under way, and
\* is marked late (for Recoveries) only when its process is alive.
StopTimedOut(s) ==
    /\ ~LateWrites /\ up /\ row[s] = "stopping" /\ call[s] = "stop"
    /\ Alive(rowProc[s]) \/ sock[s]
    /\ late' = [late EXCEPT ![s] = Alive(rowProc[s])]
    /\ call' = [call EXCEPT ![s] = "none"]
    /\ UNCHANGED <<up, restarts, row, rowProc, starts, resume, past, proc, file, foreign, clock,
                   onTime, ends, wrongKills, trees, treeGhosts, socks, records, endVars>>

-----------------------------------------------------------------------------
(* F-951: a stop in steps, and its late write (LateWrites)                 *)

StopRest == <<up, restarts, rowProc, starts, resume, past, file, clock, onTime, trees, treeGhosts,
              sock, hardKills, pidFile, names, endVars>>
StopOutside == <<proc, foreign, wrongKills, cutTurns>>

\* The stop writes its row first, with its deadline and whether a person asks
\* for the end. A row Mailbox marked before may still be sending. A person may
\* ask for a cut end again, which begins it anew; no other stop takes one.
StopBegins(s) ==
    /\ LateWrites /\ up /\ call[s] = "none"
    /\ row[s] = "running" \/ (row[s] = "stopping" /\ asked[s].cut)
    /\ file[s] = rowProc[s] /\ ~busy[s] /\ ~storeBusy
    \* Stream refuses a second end_session.
    /\ ~asked[s].written
    /\ row' = [row EXCEPT ![s] = "stopping"] /\ call' = [call EXCEPT ![s] = "stop"]
    /\ late' = [late EXCEPT ![s] = FALSE]
    /\ \E person, sending \in BOOLEAN :
         /\ asked[s].cut => person /\ (sending => asked[s].sending)
         /\ asked' = [asked EXCEPT ![s] = [NotAsked EXCEPT !.person = person, !.sending = sending]]
    /\ UNCHANGED <<StopRest, StopOutside, ends, busy, cued>>

\* The row that was sending goes in and starts a turn, or is found undelivered.
SendingEnds(s) ==
    /\ asked[s].sending /\ asked' = [asked EXCEPT ![s].sending = FALSE]
    /\ \/ Named(s) /\ busy' = [busy EXCEPT ![s] = TRUE]
       \/ UNCHANGED busy
    /\ UNCHANGED <<StopRest, StopOutside, row, call, late, ends, cued>>

\* A person types into a cut end's session, whose process got no SIGTERM: a
\* turn begins, and its session file cues. One that got it takes no new turn.
PersonTypes(s) ==
    /\ row[s] = "stopping" /\ asked[s].cut /\ ~asked[s].termed /\ call[s] = "none"
    /\ Named(s) /\ ~busy[s] /\ busy' = [busy EXCEPT ![s] = TRUE]
    /\ Cue(s, TRUE)
    /\ UNCHANGED <<StopRest, StopOutside, row, call, late, asked, ends>>

\* The SIGTERM, once the session reads idle and no row to it is sending. It
\* needs no store.
StopTerms(s) ==
    /\ up /\ call[s] = "stop" /\ ~asked[s].termed /\ ~asked[s].over
    /\ LateWrites /\ ~busy[s] /\ ~asked[s].sending
    /\ Signal(s, rowProc[s], "TermByPid", FALSE)
    /\ asked' = [asked EXCEPT ![s].termed = TRUE]
    /\ UNCHANGED <<StopRest, row, call, late, ends, cued>>

\* A headless session's end: the end_session line in place of a SIGTERM,
\* marked in Stream's store, and it signals nothing.
StopWrites(s) ==
    /\ LateWrites /\ up /\ call[s] = "stop" /\ ~asked[s].termed /\ ~asked[s].over /\ ~storeBusy
    /\ ~asked[s].person /\ ~busy[s] /\ ~asked[s].sending
    /\ asked' = [asked EXCEPT ![s].termed = TRUE, ![s].written = TRUE]
    /\ UNCHANGED <<StopRest, StopOutside, row, call, late, ends, busy, cued>>

\* The stop's deadline, on the row: it passes whether or not Sessions runs. A
\* settle then reads the row, by the one wake at its deadline.
StopOver(s) ==
    /\ LateWrites /\ row[s] = "stopping" /\ ~asked[s].over
    /\ asked' = [asked EXCEPT ![s].over = TRUE]
    /\ Cue(s, TRUE)
    /\ UNCHANGED <<StopRest, StopOutside, row, call, late, ends, busy>>

\* A turn runs, or the deadline came before the SIGTERM: refused, and the row
\* runs again. A process read as gone is not refused: its exit is waited for.
StopRefused(s) ==
    /\ LateWrites /\ up /\ call[s] = "stop" /\ row[s] = "stopping"
    /\ ~asked[s].termed /\ Alive(rowProc[s]) /\ (busy[s] \/ asked[s].over)
    /\ SetRow(s, "running") /\ call' = [call EXCEPT ![s] = "none"]
    /\ asked' = [asked EXCEPT ![s] = NotAsked]
    /\ UNCHANGED <<StopRest, StopOutside, late, busy, cued>>

\* The deadline passed after the SIGTERM, or with the process gone. With the store free the row says so
\* before the caller is told (as StopTimedOut).
StopLate(s) ==
    /\ LateWrites /\ up /\ call[s] = "stop" /\ row[s] = "stopping" /\ ~storeBusy
    /\ asked[s].over
    /\ (asked[s].termed /\ Alive(rowProc[s])) \/ (~Alive(rowProc[s]) /\ sock[s])
    /\ late' = [late EXCEPT ![s] = Alive(rowProc[s])]
    /\ call' = [call EXCEPT ![s] = "none"]
    /\ UNCHANGED <<StopRest, StopOutside, row, asked, ends, busy, cued>>

\* With the store busy the caller is told unknown at the deadline, nothing is
\* written, and the late write is owed when the SIGTERM went or the process is
\* gone.
StopTold(s) ==
    /\ LateWrites /\ up /\ call[s] = "stop" /\ storeBusy /\ asked[s].over
    /\ call' = [call EXCEPT ![s] = "none"]
    /\ asked' = [asked EXCEPT ![s].owed = asked[s].termed \/ ~Alive(rowProc[s])]
    /\ UNCHANGED <<StopRest, StopOutside, row, late, ends, busy, cued>>

\* The owed late write, once the store is free: dropped when the row moved on.
LateWritten(s) ==
    /\ up /\ asked[s].owed /\ call[s] = "none" /\ row[s] = "stopping" /\ ~storeBusy
    /\ late' = [late EXCEPT ![s] = Alive(rowProc[s])]
    /\ asked' = [asked EXCEPT ![s].owed = FALSE, ![s].cut = FALSE]
    /\ UNCHANGED <<StopRest, StopOutside, row, call, ends, busy, cued>>

SetsAsked ==
    \E s \in S : \/ StopSettled(s) \/ StopBegins(s) \/ SendingEnds(s) \/ StopTerms(s) \/ StopWrites(s)
                 \/ PersonTypes(s)
                 \/ StopOver(s) \/ StopRefused(s) \/ StopLate(s) \/ StopTold(s) \/ LateWritten(s)

-----------------------------------------------------------------------------
\* Recoveries' end of s's process, by the row's record (Holder.Process):
\* TERM, then KILL at its own deadline; one step here. The KILL ends it, and
\* the Registry or the sampler cues, as at an exit; or the process outlives
\* it (a KILL fails only while s's clears are fewer than MaxClears), and the
\* act settles `unknown`.
EndRuns(s) ==
    \/ /\ Signal(s, rowProc[s], "KillByPid", TRUE)
       /\ Cue(s, TRUE)
    \/ /\ clears[s] < MaxClears
       /\ UNCHANGED <<proc, foreign, wrongKills, cued, busy, cutTurns, names>>

\* Recoveries claims the end of a row it owes one, in Acts, once per state,
\* at a look, which a cue brings (F-953). With SplitEnds the end is its own
\* later step (Kill), so a restart may cut the claim; without, the claim and
\* the end are one step.
EndClaimed(s) ==
    /\ up /\ EndOwed(s) /\ (MaxMissed = 0 \/ looks.cue[s])
    /\ looks' = [looks EXCEPT !.cue[s] = FALSE]
    /\ IF SplitEnds
         THEN /\ RC!Take("recoveries", s, "end")
              /\ UNCHANGED <<proc, foreign, wrongKills, cued, busy, cutTurns, names>>
         ELSE RC!TakeAndAct("recoveries", s, "end") /\ EndRuns(s)
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, file, clock,
                   onTime, ends, trees, treeGhosts, sock, hardKills, pidFile, names, clears>>

\* F-953: a cue that is lost, or whose look could not read the ends owed.
LookMissed(s) ==
    /\ looks.cue[s] /\ looks.missed < MaxMissed
    /\ looks' = [looks EXCEPT !.cue[s] = FALSE, !.missed = @ + 1]
    /\ UNCHANGED <<before953, storeVars>>

\* A look that finds nothing to claim: no end is owed, or its state has its
\* claim already, whose end ran or waits for a person.
LookIdle(s) ==
    /\ up /\ looks.cue[s] /\ (~EndOwed(s) \/ RC!On(s, EndState(s)) # {})
    /\ looks' = [looks EXCEPT !.cue[s] = FALSE]
    /\ UNCHANGED <<before953, storeVars>>

\* Sessions cues again while a row owes an end, whatever Recoveries made of it.
CueRepeats(s) ==
    /\ MaxMissed > 0 /\ up /\ ~looks.cue[s] /\ EndOwed(s)
    /\ Break # "NeverRepeats" /\ (Break = "RepeatsOnce" => looks.missed <= 1)
    /\ looks' = [looks EXCEPT !.cue[s] = TRUE]
    /\ UNCHANGED <<before953, storeVars>>

\* With SplitEnds: the end of a claim taken earlier. A claim whose state
\* passed, or whose row no longer owes an end, is let go.
Kill(c) ==
    LET s == c.t IN
    /\ up
    /\ \/ EndOwed(s) /\ RC!Act(c) /\ EndRuns(s)
       \/ /\ ~(EndOwed(s) /\ RC!Current(c)) /\ RC!LetGo(c)
          /\ UNCHANGED <<proc, foreign, wrongKills, cued, busy, cutTurns, names>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, file, clock,
                   onTime, ends, trees, treeGhosts, sock, hardKills, pidFile, names, clears>>

\* A claim a restart cut off ends interrupted once the framework is up again
\* (Acts closes the open rows of other starts), never acted on.
EndSettled(c) ==
    /\ up /\ RC!Settle(c)
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records,
                   clears>>

\* A person clears a row whose end waits for them (Recoveries.clear/2): its
\* state is new, so Recoveries claims and tries its end once more.
PersonClears(s) ==
    /\ WaitsForPerson(s) /\ clears[s] < MaxClears
    /\ clears' = [clears EXCEPT ![s] = @ + 1]
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records,
                   claimVars>>

-----------------------------------------------------------------------------
(* A running row whose process exited by itself, and an orphan row whose   *)
(* process exited or Recoveries ended                                      *)

\* Its process is gone by the row's pid and start time, and its socket is
\* dead: each half has a Break.
RunningGone(s) ==
    \/ Break = "SettleRunningBySocket"
    \/ ~IF Break = "SettleRunningByPid" THEN AliveByPid(rowProc[s]) ELSE Alive(rowProc[s])
RunningDead(s) == ~sock[s] \/ Break = "SettleRunningByLiveness"
RunningDecides(s) ==
    call[s] = "none" /\ row[s] \in {"running", "orphan"} /\ RunningGone(s) /\ RunningDead(s)

\* At a cue, with no call under way: stopped (reason exited, or ended for an
\* orphan) once its process is gone and its socket is dead, so its name can be
\* started or resumed. A pid another program took does not keep the row.
RunningSettled(s) ==
    /\ up /\ cued[s] /\ RunningDecides(s)
    /\ SetRow(s, "stopped") /\ Handled(s)
    \* F-893: why the start failed stays on the row.
    /\ off' = IF Break = "OffForgotten" THEN [off EXCEPT ![s] = FALSE] ELSE off
    /\ RC!Passes({s})
    /\ UNCHANGED <<bare, late, up, restarts, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, onTime, wrongKills, trees, treeGhosts, sock, hardKills, records, clears>>

\* A cue whose settle decides nothing: a socket dtach has not removed yet, a
\* live process, or a row with a call under way. The next cue reads again.
CueIdle(s) ==
    /\ up /\ cued[s] /\ ~StopDecides(s) /\ ~RunningDecides(s)
    /\ Handled(s)
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, sock, hardKills,
                   records, endVars>>

\* F-964: a stop with no call under way that no settle has judged.
Unsettled(s) ==
    Unread /\ up /\ call[s] = "none" /\ row[s] = "stopping" /\ ~late[s] /\ ~asked[s].cut

\* Its settle's read got no answer, which decides nothing.
SettleUnread(s) ==
    /\ Unsettled(s) /\ cued[s] /\ Handled(s)
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, sock, hardKills,
                   records, endVars>>

\* Sessions' own wake, past the stop's deadline.
WakeAgain(s) ==
    /\ Unsettled(s) /\ asked[s].over /\ ~cued[s] /\ Break # "OneWake" /\ Cue(s, TRUE)
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, sock, hardKills,
                   records, endVars>>

-----------------------------------------------------------------------------
(* F-311: a row ended for good, and the sweep of its tree *)

\* Its owner ends a free row for good (Sessions.ended/3): no process of it
\* will run again and it is not resumed. Ends' cue asks for its sweep.
EndForGood(s) ==
    /\ Sweep /\ up /\ call[s] = "none" /\ row[s] \in {"stopped", "refused"} /\ ~storeBusy
    /\ row' = [row EXCEPT ![s] = "ended"]
    \* F-640: its tree is kept until its main releases it.
    /\ released' = [released EXCEPT ![s] = FALSE]
    /\ sweepCue' = sweepCue \cup {s}
    /\ UNCHANGED <<sweeping, removedOff, sweptUsable, copyVars, cutVars>>
    /\ UNCHANGED <<late, up, restarts, rowProc, starts, resume, call, past, proc, file, foreign,
                   clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records, endVars>>

\* F-640: the row's main releases its tree (`release_worktree/3`), once the row
\* ended for good, and the release asks for its sweep. Never by itself: a
\* main may keep a tree for as long as it wants it.
Release(s) ==
    /\ Sweep /\ up /\ row[s] = "ended" /\ ~released[s]
    /\ released' = [released EXCEPT ![s] = TRUE]
    /\ sweepCue' = sweepCue \cup {s}
    /\ UNCHANGED <<sweeping, removedOff, sweptUsable, copyVars, cutVars>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records,
                   endVars>>

\* Sessions takes a sweep's cue in its own process: the path is taken when
\* the row ended for good, no row at the path may use it, every row there
\* that ended was released by its main (F-640) and no sweep of it is under
\* way, and the cue is dropped otherwise. The tree is read later.
SweepBegins(s) ==
    /\ up /\ s \in sweepCue
    /\ sweepCue' = sweepCue \ {s}
    /\ LET p == PathOf(s)
           takes == /\ ForGood(s) /\ ~SweptAt(p)
                    /\ ~UsableAt(p) \/ Break = "SweepFinished"
                    /\ ~KeptAt(p) \/ Break = "SweepKept"
       IN sweeping' = IF takes THEN sweeping \cup {s} ELSE sweeping
    /\ UNCHANGED <<removedOff, sweptUsable, released, copyVars, cutVars>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records,
                   endVars>>

\* The sweep reads the tree (git worktree list). A tree git lists is an act
\* first (F-324): claimed when no act holds its state, or when the newest
\* one was cut, keyed after it; refused while one is open, and under
\* CutClaimKept after a cut one too (its own state), and the path is given
\* back. A path git does not list takes no claim. Gone (nothing there), it
\* records a cut removal `verified` (`rmAct` none) and goes on to the copy,
\* still holding the path (F-323); someone's folder there keeps the copy.
\* Under NoCopyRetry the copy of a tree absent already is left, and under
\* CopyWhileKept it goes on for someone's folder too.
SweepClaims(s) ==
    /\ up /\ s \in sweeping /\ s \notin removing
    /\ LET p == PathOf(s)
           listed == wt[p] = "tree" \/ (wt[p] = "other" /\ Break = "SweepOffBranch")
           free == rmAct[p] = "none" \/ (rmAct[p] = "cut" /\ Break # "CutClaimKept")
           gone == \/ wt[p] = "none" /\ Break # "NoCopyRetry"
                   \/ Break = "CopyWhileKept"
       IN IF listed
            THEN IF free
                   THEN /\ removing' = removing \cup {s}
                        /\ rmAct' = [rmAct EXCEPT ![p] = "open"]
                        /\ UNCHANGED <<sweeping, copying>>
                   ELSE /\ sweeping' = sweeping \ {s}
                        /\ UNCHANGED <<removing, rmAct, copying>>
            ELSE /\ sweeping' = sweeping \ {s}
                 /\ copying' = IF gone /\ copy[p] THEN copying \cup {s} ELSE copying
                 /\ rmAct' = IF wt[p] = "none" THEN [rmAct EXCEPT ![p] = "none"] ELSE rmAct
                 /\ UNCHANGED removing
    /\ UNCHANGED <<sweepCue, removedOff, sweptUsable, released, copy, stuck, copyEarly>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records,
                   endVars>>

\* Its act claimed, the sweep removes the tree when it is a tree on its
\* branch and clean (git worktree remove, no --force); otherwise it is kept
\* and the refusal is the act's outcome, its state freed. The branch stays.
\* Either way the path is given back, unless the tree was removed now and a
\* copy of it is on a host: the sweep goes on to the copy (F-323). Under
\* CopyWhileKept it goes on for a tree kept too. Or git does not answer (an
\* outside event): the tree may be removed or not, the act is cut, and the
\* path is given back with the copy left for the next sweep.
SweepRemoves(s) ==
    /\ up /\ s \in removing
    /\ sweeping' = sweeping \ {s} /\ removing' = removing \ {s}
    /\ LET p == PathOf(s)
           removes == \/ wt[p] = "tree" /\ (~dirty[p] \/ Break = "SweepDirty")
                      \/ wt[p] = "other" /\ Break = "SweepOffBranch"
           Removed == /\ wt' = [wt EXCEPT ![p] = "none"]
                      /\ dirty' = [dirty EXCEPT ![p] = FALSE]
                      /\ ready' = [ready EXCEPT ![p] = FALSE]
                      /\ removedDirty' = (removedDirty \/ dirty[p])
                      /\ removedOff' = (removedOff \/ wt[p] # "tree")
                      /\ touched' = (touched \/ Busy(p))
                      /\ sweptUsable' = (sweptUsable \/ UsableAt(p))
                      /\ removedKept' = (removedKept \/ KeptAt(p))
                      /\ UNCHANGED <<branch, setupRuns, offTree, reusedDirty, trunk>>
           Kept == UNCHANGED <<wt, dirty, ready, branch, setupRuns, trunk, treeGhosts, removedOff,
                               sweptUsable>>
       IN
       \/ /\ rmAct' = [rmAct EXCEPT ![p] = "none"] /\ UNCHANGED outside
          /\ copying' = IF (removes \/ Break = "CopyWhileKept") /\ copy[p]
                          THEN copying \cup {s} ELSE copying
          /\ IF removes THEN Removed ELSE Kept
       \/ /\ outside < MaxOutside /\ outside' = outside + 1
          /\ rmAct' = [rmAct EXCEPT ![p] = "cut"] /\ UNCHANGED copying
          /\ \/ removes /\ Removed
             \/ Kept
    /\ UNCHANGED <<sweepCue, released, copy, stuck, copyEarly>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, socks, records, endVars>>

\* F-323: the copy's removal (Copies.remove/3), its own act: gone, or kept
\* while its host refuses or does not answer, and the path is given back.
CopyRemoved(s) ==
    /\ up /\ s \in copying
    /\ copying' = copying \ {s}
    /\ LET p == PathOf(s) IN
       IF stuck[p] THEN UNCHANGED <<copy, copyEarly>>
       ELSE /\ copy' = [copy EXCEPT ![p] = FALSE]
            /\ copyEarly' = (copyEarly \/ wt[p] = "tree")
    /\ UNCHANGED <<sweepCue, sweeping, removedOff, sweptUsable, released, stuck, cutVars>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records,
                   endVars>>

\* A job of a running row syncs a copy of its tree to a host.
CopySynced(p) ==
    /\ Sweep /\ up /\ wt[p] = "tree" /\ ~copy[p]
    /\ \E t \in S : PathOf(t) = p /\ row[t] = "running"
    /\ copy' = [copy EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<sweepCue, sweeping, removedOff, sweptUsable, released, stuck, copying,
                   copyEarly, cutVars>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records,
                   endVars>>

\* The copy's host stops answering, or its folder becomes unremovable; a
\* person clears the cause when they will.
CopyStuck(p) ==
    /\ Sweep /\ outside < MaxOutside /\ copy[p] /\ ~stuck[p]
    /\ stuck' = [stuck EXCEPT ![p] = TRUE] /\ outside' = outside + 1
    /\ UNCHANGED <<sweepCue, sweeping, removedOff, sweptUsable, released, copy, copying,
                   copyEarly, cutVars>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, wt, dirty, ready, branch, setupRuns,
                   trunk, treeGhosts, socks, records, endVars>>

CopyCleared(p) ==
    /\ stuck[p] /\ stuck' = [stuck EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<sweepCue, sweeping, removedOff, sweptUsable, released, copy, copying,
                   copyEarly, cutVars>>
    /\ UNCHANGED <<late, up, restarts, row, rowProc, starts, resume, call, past, proc, file,
                   foreign, clock, onTime, ends, wrongKills, trees, treeGhosts, socks, records,
                   endVars>>

Sweeps ==
    \/ \E s \in S : EndForGood(s) \/ Release(s) \/ SweepBegins(s) \/ SweepClaims(s)
                    \/ SweepRemoves(s) \/ CopyRemoved(s)
    \/ \E p \in Paths : CopySynced(p) \/ CopyStuck(p) \/ CopyCleared(p)

-----------------------------------------------------------------------------
\* The steps that set what F-893 adds: the hold, the row's write, the three
\* confirms and the settle. They leave the sweep's state as it is.
SetsBare ==
    \E s \in S : \/ RowWritten(s) \/ Held(s) \/ StartDecided(s) \/ Adopt(s) \/ ReRead(s)
                 \/ RunningSettled(s)

\* The other steps before F-311 leave the sweep's state as it is; the restarts set it.
Before311 ==
    \/ ForeignStarts \/ Landed
    \/ \E p \in Paths : PathTaken(p) \/ TreeChanged(p) \/ LeftSetupEnds(p)
    \/ \E s \in S :
         \/ ProcExits(s)\/ DtachExits(s) \/ DtachKilled(s) \/ FileWritten(s) \/ Tick(s)
         \/ Renamed(s) \/ NameHeld(s) \/ TakenByName(s)
         \/ TurnStarts(s) \/ TurnEnds(s)
         \/ Checked(s) \/ Added(s) \/ SetupStarts(s) \/ SetupEnds(s)
         \/ ViewerOpened(s)
         \/ CheckBusy(s) \/ Repay(s) \/ OwedPast(s)
         \/ StopAsked(s) \/ StopTimedOut(s)
         \/ PersonClears(s)
         \/ CueIdle(s)
    \/ \E c \in acting : Kill(c)
    \/ \E c \in claims : EndSettled(c)

\* F-953: what any other step does to the cues. One that makes a row owe an
\* end cues, as a start of Sessions and a person's clear do. A cue under way
\* is lost with the framework.
CueComes(s) ==
    EndOwed(s)' /\ (~EndOwed(s) \/ up' # up \/ restarts' # restarts \/ clears'[s] # clears[s])
Cues ==
    looks' = IF MaxMissed = 0 THEN looks
             ELSE [looks EXCEPT !.cue = [s \in S |-> up' /\ (looks.cue[s] \/ CueComes(s))]]

\* A step of SetsBare, with the sweep's state as it is, and the store's.
B(A) == A /\ UNCHANGED <<sweepVars, storeVars, asked>> /\ Cues
\* The claim of an end, which takes its cue.
E(A) == A /\ UNCHANGED <<sweepVars, storeVars, bareVars, asked>>
\* Another step of before F-311: what F-893 adds stays as it is too.
K(A) == A /\ UNCHANGED <<sweepVars, storeVars, bareVars, asked>> /\ Cues
\* A step with the store's state (F-790) and what F-893 adds as they are.
Z(A) == A /\ UNCHANGED <<storeVars, bareVars, asked>> /\ Cues
\* A restart, and a step of a stop, which set what F-951 adds.
R(A) == A /\ UNCHANGED <<storeVars, bareVars>> /\ Cues
T(A) == A /\ UNCHANGED <<sweepVars, storeVars, bareVars>> /\ Cues

Next ==
    \/ R(FrameworkDies) \/ Z(FrameworkStarts) \/ \E s \in S : R(RestartAgent(s))
    \/ K(Before311) \/ B(SetsBare) \/ T(SetsAsked)
    \/ Z(Sweeps)
    \/ StoreBusy \/ StoreFree
    \/ \E s \in S : E(EndClaimed(s)) \/ LookMissed(s) \/ LookIdle(s) \/ CueRepeats(s)
    \/ \E s \in S : K(SettleUnread(s)) \/ K(WakeAgain(s))

Fairness ==
    /\ WF_vars(Z(FrameworkStarts))
    /\ \A s \in S :
         /\ WF_vars(K(Tick(s))) /\ WF_vars(K(DtachExits(s)))
         /\ WF_vars(K(Checked(s))) /\ WF_vars(K(Added(s)))
         /\ WF_vars(K(SetupStarts(s))) /\ WF_vars(K(SetupEnds(s)))
         /\ WF_vars(B(Held(s))) /\ WF_vars(K(ViewerOpened(s)))
         /\ WF_vars(B(StartDecided(s))) /\ WF_vars(B(Adopt(s))) /\ WF_vars(B(ReRead(s)))
         /\ WF_vars(T(StopSettled(s))) /\ WF_vars(B(RunningSettled(s))) /\ WF_vars(K(CueIdle(s)))
         /\ WF_vars(E(EndClaimed(s))) /\ WF_vars(CueRepeats(s)) /\ WF_vars(K(WakeAgain(s)))
         \* F-951: a stop's deadline passes, its caller is told, and its late write lands.
         /\ WF_vars(T(StopOver(s))) /\ WF_vars(T(StopRefused(s))) /\ WF_vars(T(StopLate(s)))
         /\ WF_vars(T(StopTold(s))) /\ WF_vars(T(LateWritten(s)))
         \* F-790: an owed call is repaid once the store is free, or ended at its deadline.
         /\ WF_vars(K(Repay(s))) /\ WF_vars(K(OwedPast(s))) /\ WF_vars(K(CheckBusy(s)))
    /\ WF_vars(K(\E c \in acting : Kill(c)))
    /\ WF_vars(K(\E c \in claims : EndSettled(c)))
    \* F-311: Sessions takes each cue, and a sweep it took ends.
    /\ \A s \in S : WF_vars(Z(SweepBegins(s))) /\ WF_vars(Z(SweepClaims(s)))
                  /\ WF_vars(Z(SweepRemoves(s)))
    \* F-323: a sweep that went on to the copy removes it or answers why not.
    /\ \A s \in S : WF_vars(Z(CopyRemoved(s)))

Spec == Init /\ [][Next]_vars /\ Fairness

\* F-964: a stop's settle that is made again and again gets its answer in the end.
SpecAnswers == Spec /\ \A s \in S : SF_vars(T(StopSettled(s)))

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ up \in BOOLEAN
    /\ row \in [S -> {"none", "starting", "running", "stopping", "stopped", "refused",
                      "unknown", "orphan", "ended"}]
    /\ sweepCue \subseteq S /\ sweeping \subseteq S /\ copying \subseteq S
    /\ released \in [S -> BOOLEAN] /\ removedKept \in BOOLEAN
    /\ copy \in [Paths -> BOOLEAN] /\ stuck \in [Paths -> BOOLEAN] /\ copyEarly \in BOOLEAN
    /\ rmAct \in [Paths -> {"none", "open", "cut"}] /\ removing \subseteq sweeping
    \* An open removal act is the act of a sweep under way at its path.
    /\ \A p \in Paths : rmAct[p] = "open" <=> \E s \in removing : PathOf(s) = p
    /\ call \in [S -> {"none", "check", "add", "setup", "setting", "hold", "viewer", "wait",
                       "stop"} \cup Owe]
    /\ storeBusy \in BOOLEAN /\ busies \in 0..MaxBusy
    /\ bare \in [S -> BOOLEAN] /\ off \in [S -> BOOLEAN]
    /\ late \in [S -> BOOLEAN] /\ resume \in [S -> BOOLEAN]
    /\ asked \in [S -> [person : BOOLEAN, sending : BOOLEAN, over : BOOLEAN, owed : BOOLEAN,
                        cut : BOOLEAN, written : BOOLEAN, termed : BOOLEAN]]
    /\ LateWrites \/ asked = [s \in S |-> NotAsked]
    /\ looks \in [cue : [S -> BOOLEAN], missed : 0..MaxMissed]
    /\ wt \in [Paths -> {"none", "tree", "other"}]
    /\ dirty \in [Paths -> BOOLEAN] /\ ready \in [Paths -> BOOLEAN]
    /\ branch \in [Paths -> BOOLEAN] /\ setupRuns \in [Paths -> BOOLEAN]
    /\ remote \in 0..MaxOutside /\ fetched \in [S -> 0..MaxOutside] /\ staleBase \in BOOLEAN
    /\ sock \in [S -> BOOLEAN] /\ cued \in [S -> BOOLEAN] /\ busy \in [S -> BOOLEAN]
    /\ \A s \in S : proc[s] = NoProc \/ proc[s].pid \in Pids
    /\ \A s \in S : pidFile[s] = NoProc \/ pidFile[s].pid \in Pids
    /\ \A q \in foreign : q.pid \in Pids
    /\ clears \in [S -> 0..MaxClears]
    /\ acting \subseteq claims /\ done \subseteq claims /\ acting \cap done = {}
    /\ twice \in BOOLEAN
    \* a socket holds one process, and a pid names one live process
    /\ \A q, r \in LiveProcs : q.pid = r.pid => q = r

\* No process of a name, held or left running by a killed dtach, and no live
\* socket, is ever without a row that has not ended: so a resume after a
\* stop's answer never meets a live socket.
NoHeldWithoutRow == \A s \in S : Live(s) \/ sock[s] => row[s] \notin Ended

\* A row is written as running only for a live process its session file
\* names, and the row names that process.
RunningOnlyIfLive ==
    [][\A s \in S : row'[s] = "running" /\ row[s] # "running" =>
                      Named(s)' /\ rowProc'[s] = proc'[s]]_vars

\* F-427b: a running row's process is its own hold's, never that of another
\* session whose file carries its launch's name.
ConfirmedIsOwn == \A s \in S : row[s] = "running" => rowProc[s] = pidFile[s]

\* F-427b: the hold's record names the pid of the file that names its live
\* process, so a find by the record's pid misses no file, whatever its name.
RecordFindsFile ==
    \A s \in S : Live(s) /\ file[s] = proc[s] => file[s].pid = pidFile[s].pid

\* F-427b: a start is decided unknown only while no session file names its
\* live, held process, whatever name Claude Code gave it.
UnknownOnlyWithoutFile ==
    [][\A s \in S : row[s] = "starting" /\ row'[s] = "unknown" =>
                      ~(sock[s] /\ Live(s) /\ file[s] = proc[s])]_vars

\* A row ends at most once per start.
RowEndsOnce == \A s \in S : ends[s] <= 1

\* Nothing signals a process but by its own pid and start time: the stop's
\* SIGTERM, and Recoveries' end of an orphan or a late stop.
KillsOwnOnly == wrongKills = {}

\* Recoveries ends a row's process at most once per state, across restarts:
\* an end that failed is tried again only after a person's clear (F-128).
OneEndPerState == RC!OneActPerState

\* An end whose claim a restart cut off never runs on that state.
NoEndOnCutOffClaim == RC!NoActOnCutOffClaim

\* A stop's SIGTERM never reaches a process whose turn runs (F-118).
TermsOnlyIdle == ~cutTurns

\* F-951: Recoveries ends the process of a stop only when a person asked for
\* the end or the stop's SIGTERM went: a session nobody asked to end, as a
\* move's stop cut before its SIGTERM, runs on.
LateIsAsked ==
    LateWrites => \A s \in S : row[s] = "stopping" /\ (late[s] \/ asked[s].cut)
                                 => asked[s].person \/ asked[s].termed

\* F-951: a session in a turn, or with a row to it still sending, is never
\* taken for a cut end.
CutWasIdle ==
    [][\A s \in S : ~asked[s].cut /\ asked'[s].cut => ~busy[s] /\ ~asked[s].sending]_vars

\* F-951: a cut end that stays idle is ended, once the store is free.
CutEnds ==
    \A s \in S : asked[s].cut ~> ~asked[s].cut \/ WaitsForPerson(s) \/ busy[s] \/ storeBusy

\* F-951: a person's end whose SIGTERM went and whose deadline passed never
\* goes back to running, whatever a restart lost.
PersonsEndStays ==
    [][\A s \in S : row[s] = "stopping" /\ row'[s] = "running" =>
                      ~(asked[s].person /\ asked[s].termed /\ asked[s].over)]_vars

\* A start whose live, held process wrote its file before the deadline is
\* never given up as orphan or refused: the adoption waited for the deadline.
\* One whose dtach was killed is an orphan however early its file came, and
\* one with its hooks off is given up because its file came (F-893).
NotGivenUpEarly ==
    \A s \in S : row[s] \in {"orphan", "refused"} /\ Live(s) /\ sock[s] /\ ~off[s] => ~onTime[s]

\* F-893: no row runs with a process whose hooks are off.
BareNeverRuns == \A s \in S : row[s] = "running" => ~bare[s]

\* F-893: a start fails for its hooks only when they are off.
OnlyBareFails == \A s \in S : off[s] => bare[s]

\* F-893: why a start failed stays on its row until the name's next start.
OffStays == [][\A s \in S : off[s] /\ ~off'[s] => starts'[s] = starts[s] + 1]_vars

\* A worktree a live process or a running setup is in is never reused, set
\* up again or removed.
BusyTreeUntouched == ~touched

\* A removed worktree was clean.
RemovedWasClean == ~removedDirty

\* F-311: a sweep removes only a tree on its branch, whose head the branch
\* holds, so the branch keeps its work.
RemovedWasOnBranch == ~removedOff

\* F-311: a sweep removes a tree only when no row at its path may use it:
\* every row there ended for good, none merely stopped and resumable.
SweepsOnlyUnusable == ~sweptUsable

\* F-640: a tree is removed only once every row that ended in it was
\* released by its main: no end removes a tree its main still needs, not the
\* walk's, the main's, nor a restart's of a start it cut.
KeptUntilReleased == ~removedKept

\* F-311: a clean tree of a row ended for good is removed, once restarts
\* are over (a restart loses the cue until the tree's next start), unless
\* a start of its name took it first or it changed, or git did not answer
\* its removal (F-324): the act is cut, and the tree waits for a next cue.
\* Only a tree every main released (F-640): a kept one stays.
EndedTreeSwept ==
    \A s \in S :
      LET p == PathOf(s) IN
      (row[s] = "ended" /\ s \in sweepCue /\ wt[p] = "tree" /\ ~dirty[p] /\ ~KeptAt(p)
         /\ restarts = MaxRestarts)
        ~> (wt[p] # "tree" \/ row[s] # "ended" \/ dirty[p] \/ (rmAct[p] = "cut" /\ ~SweptAt(p)))

\* F-324: a tree whose removal a restart cut, or git did not answer, is
\* removed by the next sweep cued once restarts and such answers are over,
\* unless a start of its name took it first or it changed: a cut act never
\* keeps its tree for good.
CutTreeSwept ==
    \A s \in S :
      LET p == PathOf(s) IN
      (row[s] = "ended" /\ s \in sweepCue /\ rmAct[p] = "cut" /\ wt[p] = "tree" /\ ~dirty[p]
         /\ ~KeptAt(p) /\ restarts = MaxRestarts /\ outside = MaxOutside)
        ~> (wt[p] # "tree" \/ row[s] # "ended" \/ dirty[p])

\* F-323: a copy is removed only after its worktree is: never while the
\* tree is there.
CopyAfterTree == ~copyEarly

\* F-323: the copy of a swept tree is removed by a later sweep, though an
\* earlier one failed at it or a restart cut it, once the host answers and
\* restarts are over, unless a start of its name took the path again.
SweptCopyRemoved ==
    \A s \in S :
      LET p == PathOf(s) IN
      (row[s] = "ended" /\ s \in sweepCue /\ wt[p] = "none" /\ copy[p] /\ ~stuck[p]
         /\ ~KeptAt(p) /\ restarts = MaxRestarts)
        ~> (~copy[p] \/ stuck[p] \/ wt[p] # "none" \/ row[s] # "ended")

\* A new start reuses only a clean worktree; a resume takes its own as it is.
\* F-640: `resume` also stands for a start of a name whose own row ended with
\* its tree kept: it takes that tree as it is, and adds one when none is
\* listed (the choice of `resume` at RowWritten is the code's at Checked).
ReusedWasClean == ~reusedDirty

\* A setup or a held process runs only in a worktree on its branch: a branch
\* a failed add left behind is not taken for a worktree.
OnlyInTrees == ~offTree

\* A branch a start makes starts from the remote trunk's head as that start
\* fetched it, never from a local trunk that lags (F-510).
BaseFresh == ~staleBase

\* A held process runs in a worktree whose last setup finished.
StartsInReadyTree ==
    Worktrees => \A s \in S : Live(s) => wt[PathOf(s)] = "tree" /\ ready[PathOf(s)]

\* F-790: every start's call ends, its caller told, though the store stays
\* busy for good: by its own steps, by an owed write once the store is
\* free, or at the start's deadline.
StartCallEnds == \A s \in S : call[s] \notin {"none", "stop"} ~> call[s] = "none"

\* F-951: a session whose end_session was written comes to its end, once the
\* store is free: it takes no turn and no second end.
WrittenEnds ==
    \A s \in S : asked[s].written ~> ~Live(s) \/ WaitsForPerson(s) \/ storeBusy

\* F-964: such a stop, once past its deadline, is late though reads of it got
\* no answer, or its process is gone.
WrittenLate ==
    \A s \in S : row[s] = "stopping" /\ asked[s].written /\ asked[s].over
                 ~> late[s] \/ ~Live(s) \/ storeBusy

\* F-951: every stop's call ends, its caller told, though the store stays busy.
StopCallEnds == \A s \in S : call[s] = "stop" ~> call[s] # "stop"

\* Every starting row settles.
StartingSettles == \A s \in S : row[s] = "starting" ~> row[s] # "starting"

\* An unknown row whose process is running with its file, or gone, or whose
\* socket is dead, settles.
UnknownSettles ==
    \A s \in S : row[s] = "unknown" /\ (Confirms(s) \/ ~Live(s) \/ ~sock[s]) ~> row[s] # "unknown"

\* A running row whose process is gone, by pid and start time, settles: a
\* delegate killed before its last reply can be resumed. Its socket may live
\* on a moment; the sampler's cue settles it then (F-64).
RunningSettles == \A s \in S : row[s] = "running" /\ ~Alive(rowProc[s]) ~> row[s] # "running"

\* A stopping row whose process is gone settles, though its socket outlived
\* the process and the stop's own reads (F-64).
StoppingSettles ==
    \A s \in S : row[s] = "stopping" /\ ~Alive(rowProc[s]) ~> row[s] # "stopping"

\* An orphan row with a record, and a stop past its deadline, end: Recoveries
\* ends the process, and the cues settle the row, so its name is free again
\* (F-118); or the end failed, or a restart cut its claim, and the row waits
\* for a person (F-128). After the person's clear, the same holds again: the
\* end is tried once more. An orphan that has no record (a delegate's whose
\* wrapper wrote none) is the code's, not this spec's: every hold here writes
\* one. A start that failed for its hooks (F-893) is such an orphan too.
OrphanEnds ==
    \A s \in S : row[s] = "orphan" /\ rowProc[s] # NoProc ~> row[s] \in Ended \/ WaitsForPerson(s)
LateStopEnds ==
    \A s \in S : row[s] = "stopping" /\ late[s] ~> row[s] # "stopping" \/ WaitsForPerson(s)

\* F-953: every end owed is looked at, however its cues were missed: it ends,
\* or it waits for a person.
OwedEnds == \A s \in S : EndOwed(s) ~> ~EndOwed(s) \/ WaitsForPerson(s)

=============================================================================
