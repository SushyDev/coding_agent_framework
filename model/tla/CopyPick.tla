------------------------------ MODULE CopyPick ------------------------------
(***************************************************************************)
(* Which of a project's numbered copies on one host a run gets, and how    *)
(* long it keeps it (F-923). A copy's path never changes, whatever         *)
(* worktree is in it. A run picks a copy once, when its host is granted,   *)
(* and holds it until the run ends on that host: over all its jobs there,  *)
(* the compare and the fetch. A number no run holds is always there, so a  *)
(* run never waits for a copy.                                             *)
(*                                                                         *)
(* The hold is a row of `Jobs`. The pick reads the holds and writes its    *)
(* own in one step of `Jobs`' process. It ends by name:                    *)
(* `done`, when the run's client says the run ended, its files fetched or  *)
(* not wanted; or `unfetched`, when no client is left and the hold's bound *)
(* has passed. A fetch claims the hold first: a hold that ended refuses    *)
(* the fetch by that name, and a claimed hold does not end.                *)
(*                                                                         *)
(* A lost job is not an ended one: its host was not heard for so long, and  *)
(* the job's processes may still run there. The run goes on elsewhere and  *)
(* may end. But the hold of the copy stays, as `lost`, until somebody      *)
(* reads on the host that those processes are gone; then it is `ended`.    *)
(* A run that is still there when the host is heard may take its job back. *)
(* The same run may be granted that host again. It first takes the lost job *)
(* back or reads its end, and only then syncs: only `Heard` and `LostLeft` *)
(* leave `lost`. `OneRunPerCopy` cannot show a mistake here, as both       *)
(* jobs are of one run, so `Jobs` tests it (`copy_busy`). A stop whose end *)
(* could not be read is a lost job here, not a killed one.                 *)
(*                                                                         *)
(* A copy's row names the worktree in it. A sync clears that name first.   *)
(* It cleans the copy unless the name was its own worktree's, and writes   *)
(* its own name last. A job that did not end by itself may leave a build   *)
(* cut in the middle, so its copy is marked, and the next sync removes the *)
(* build too. The sync takes the mark off only once it is done. A setup    *)
(* step marks the copy before it starts, and takes that mark off once it   *)
(* ended by itself, so a step cut in the middle leaves it.                 *)
(*                                                                         *)
(* A run's sibling trees lie beside its own tree. The trees that a run     *)
(* does not name go before it syncs: a build that looks beside it would    *)
(* else find another worktree's.                                           *)
(*                                                                         *)
(* A worktree may be removed and another made at the same path. The sweep  *)
(* that removed it takes its name off every copy's row, also of a held     *)
(* one, so the next run from that path cleans the copy. It writes the row  *)
(* alone and nothing on the host. A path it could not read changes nothing.*)
(* A sync that began before the sweep may end after it. So the row says    *)
(* which worktree a sync comes from, the sweep takes that off too, and the *)
(* sync writes its name only while it is there.                            *)
(*                                                                         *)
(* No service starts in a numbered copy: it may keep data there that git   *)
(* does not track, and the next clean would remove it.                     *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Jobs    the pick, the holds, and the jobs of a run;                   *)
(*   Copies  sync/5: the clean, the files, the name written last;          *)
(*           only_trees/5: the siblings; setup/5: the step's mark;         *)
(*           forget/3: the sweep of a worktree;                            *)
(*   Runs.Remote, Runs.Follow  the run's client: it asks each job, fetches *)
(*           and says that the run ended. A new client may adopt a run.    *)
(*                                                                         *)
(* Left abstract: which free copy is picked, since closeness is only a     *)
(* hint; the turn, the lock and the check of a sync (Copy.tla,             *)
(* CopyVerify.tla); evictions (Evict.tla), which keep every held copy; and *)
(* the bound's length: it may pass at any time once no client is left.     *)
(*                                                                         *)
(* Fairness: a job ends, a step under way ends or is cut, a bound passes,  *)
(* and a lost host is heard again. A host that never is keeps its copy.    *)
(* Asks, client deaths, adoptions, kills and losses happen or not.         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_CopyPick_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,     \* "none", or the guard removed (see Breaks)
    MaxJobs,   \* jobs of one run
    MaxCuts    \* client deaths, cut syncs, killed jobs and lost jobs, together

Breaks == {
    "none",
    "PickInTwo",      \* the holds are read in one step and the pick written in another
    "FreeAtJobEnd",   \* the hold ends with the job, before the compare and the fetch
    "PickPerJob",     \* each job of a run picks anew
    "FetchUnclaimed", \* a fetch does not ask whether the hold is still its run's
    "EndsUnderFetch", \* a hold's bound may pass while a fetch has claimed it
    "LostIsEnded",    \* the hold of a copy with a lost job ends with its run
    "NoBound",        \* a hold whose client is gone never ends
    "OnlyDeclared",   \* only the declared copies are picked from
    "NoClean",        \* a copy that changes worktrees keeps what git does not track
    "NameFirst",      \* the sync writes its worktree's name before it cleans
    "NoMark",         \* a killed job's copy is not marked
    "NoStepMark",     \* a setup step does not mark the copy before it starts
    "RemovalUnmarks", \* a refused removal takes the mark off
    "KeepsTrees",     \* a sibling's tree that the run does not name stays beside it
    "ServiceInCopy",  \* a service may start in a numbered copy, and keeps its data there
    "MarkOffFirst",   \* the sync takes the mark off before it removes the build
    "SweepKeepsName", \* the sweep of a worktree leaves its name on the copies' rows
    "SweepSkipsHeld", \* the sweep leaves its name on the row of a copy that is held
    "UnreadIsGone",   \* a worktree whose path could not be read counts as removed
    "LateName"        \* a sync that ends after the sweep still writes its worktree's name
}

ASSUME Break \in Breaks /\ MaxJobs \in Nat /\ MaxCuts \in Nat

\* r1 and r2 are two runs of one worktree and commit; r3 is of another worktree.
Runs == {"r1", "r2", "r3"}
Tree == [r \in Runs |-> IF r = "r3" THEN "w2" ELSE "w1"]
\* r2 names a sibling checkout (`--beside`), whose tree is put beside its own.
Own(r) == {Tree[r]} \cup (IF r = "r2" THEN {"sib"} ELSE {})
Copies == 1..3
Declared == 1..2
None == "none"
NoCopy == 0

\* idle: not asked; granted: its host is known; chosen: under PickInTwo, read but not written;
\* picked: it holds a copy and no job of it is under way; syncing; running; dead: its job is
\* read ended; lost: its job's host is not heard, and the run goes on elsewhere; fetching: it
\* claimed its hold; ended.
Pcs == {"idle", "granted", "chosen", "picked", "syncing", "running", "dead", "lost", "fetching",
        "ended"}

VARIABLES
    pc,      \* r -> one of Pcs
    copy,    \* r -> the copy on its job's row, or NoCopy (durable)
    hold,    \* c -> the run that holds it, or None (durable)
    ended,   \* r -> how its hold ended: "none", "done", "unfetched", or "ended" after "lost",
             \* while a lost job of it may still run there (durable)
    procs,   \* c -> the runs whose job's processes live in it, whoever knows it
    client,  \* r -> a process waits for the run
    jobs,    \* r -> its jobs started so far
    name,    \* c -> the worktree its row names, or None (durable)
    mark,    \* c -> its row says that a killed job may have left a cut build (durable)
    plan,    \* r -> what its sync removes, read from the row as it began, and whether the sweep
             \* removed its worktree since
    left,    \* c -> what is in it: a worktree's untracked files, "svc", a service's, "sib",
             \* a sibling's tree, or "gone", those of a removed worktree
    broken,  \* c -> a cut build is in it
    files,   \* c -> the run whose job or sync wrote it last, or None
    cuts,    \* cuts so far
    bad      \* ghost: the rules a step broke

vars == <<procs, pc, copy, hold, ended, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

-----------------------------------------------------------------------------

Init ==
    /\ pc = [r \in Runs |-> "idle"]
    /\ copy = [r \in Runs |-> NoCopy]
    /\ hold = [c \in Copies |-> None]
    /\ ended = [r \in Runs |-> "none"]
    /\ procs = [c \in Copies |-> {}]
    /\ client = [r \in Runs |-> FALSE]
    /\ jobs = [r \in Runs |-> 0]
    /\ name = [c \in Copies |-> None]
    /\ mark = [c \in Copies |-> FALSE]
    /\ plan = [r \in Runs |-> [clean |-> FALSE, build |-> FALSE, swept |-> FALSE]]
    /\ left = [c \in Copies |-> {}]
    /\ broken = [c \in Copies |-> FALSE]
    /\ files = [c \in Copies |-> None]
    /\ cuts = 0
    /\ bad = {}

Numbers == IF Break = "OnlyDeclared" THEN Declared ELSE Copies
Free == {c \in Numbers : hold[c] = None}

Ask(r) ==
    /\ pc[r] = "idle"
    /\ pc' = [pc EXCEPT ![r] = "granted"]
    /\ client' = [client EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<procs, copy, hold, ended, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* The pick: the holds read and the run's own written in one step.
Pick(r) ==
    /\ pc[r] = "granted"
    /\ client[r]
    /\ Break # "PickInTwo"
    /\ \E c \in Free :
        /\ copy' = [copy EXCEPT ![r] = c]
        /\ hold' = [hold EXCEPT ![c] = r]
    /\ pc' = [pc EXCEPT ![r] = "picked"]
    /\ UNCHANGED <<procs, ended, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

PickRead(r) ==
    /\ Break = "PickInTwo"
    /\ pc[r] = "granted"
    /\ client[r]
    /\ \E c \in Free : copy' = [copy EXCEPT ![r] = c]
    /\ pc' = [pc EXCEPT ![r] = "chosen"]
    /\ UNCHANGED <<procs, hold, ended, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

PickWrite(r) ==
    /\ pc[r] = "chosen"
    /\ hold' = [hold EXCEPT ![copy[r]] = r]
    /\ pc' = [pc EXCEPT ![r] = "picked"]
    /\ UNCHANGED <<procs, copy, ended, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* A job of the run syncs into the run's copy. The row's name goes first.
SyncBegin(r) ==
    LET c == copy[r]
        keep == name[c] = Tree[r] \/ Break = "NoClean"
    IN
    /\ pc[r] = "picked"
    /\ client[r]
    /\ hold[c] = r
    /\ jobs[r] < MaxJobs
    /\ ~plan[r].swept
    /\ pc' = [pc EXCEPT ![r] = "syncing"]
    /\ name' = [name EXCEPT ![c] = IF Break = "NameFirst" THEN Tree[r] ELSE
                                   IF keep THEN name[c] ELSE None]
    /\ mark' = [mark EXCEPT ![c] = IF Break = "MarkOffFirst" THEN FALSE ELSE @]
    /\ plan' = [plan EXCEPT ![r] = [clean |-> ~keep, build |-> mark[c], swept |-> FALSE]]
    /\ bad' = IF jobs[r] > 0 /\ (files[c] # r \/ ~keep) THEN bad \cup {"lostbuild"} ELSE bad
    /\ UNCHANGED <<procs, copy, hold, ended, client, jobs, left, broken, files, cuts>>

\* What a run brings into its copy, and the name its whole sync writes. Once the sweep removed its
\* worktree, its files are the gone one's and it writes no name.
Brings(r) == IF plan[r].swept THEN (Own(r) \ {Tree[r]}) \cup {"gone"} ELSE Own(r)
Named(r) == IF plan[r].swept /\ Break # "LateName" THEN None ELSE Tree[r]

\* What a whole sync of the run leaves: a clean spares the sibling's tree, which is not its own,
\* and a sibling's tree that the run does not name was removed before the sync.
Synced(r) ==
    LET was == left[copy[r]]
        kept == IF plan[r].clean THEN was \cap {"sib"} ELSE was
    IN  Brings(r) \cup (IF Break = "KeepsTrees" THEN kept ELSE kept \ {"sib"})

\* The host's side of the sync did all of its work, and the row says so in one write.
SyncEnd(r) ==
    LET c == copy[r] IN
    /\ pc[r] = "syncing"
    /\ client[r]
    /\ left' = [left EXCEPT ![c] = Synced(r)]
    /\ broken' = [broken EXCEPT ![c] = @ /\ ~plan[r].build]
    /\ mark' = [mark EXCEPT ![c] = FALSE]
    /\ name' = [name EXCEPT ![c] = Named(r)]
    /\ files' = [files EXCEPT ![c] = r]
    /\ jobs' = [jobs EXCEPT ![r] = @ + 1]
    /\ pc' = [pc EXCEPT ![r] = "running"]
    /\ bad' = IF plan[r].clean /\ "svc" \in left[c] THEN bad \cup {"data"} ELSE bad
    /\ procs' = [procs EXCEPT ![c] = @ \cup {r}]
    /\ UNCHANGED <<copy, hold, ended, client, plan, cuts>>

\* A sync is cut: some of the new worktree's files are there, and nothing else is sure.
SyncCut(r) ==
    LET c == copy[r] IN
    /\ pc[r] = "syncing"
    /\ cuts < MaxCuts
    /\ cuts' = cuts + 1
    /\ left' = [left EXCEPT ![c] = @ \cup Brings(r)]
    /\ files' = [files EXCEPT ![c] = r]
    /\ pc' = [pc EXCEPT ![r] = "picked"]
    /\ UNCHANGED <<procs, copy, hold, ended, client, jobs, name, mark, plan, broken, bad>>

\* The sync is whole, and a setup step after it is cut, with its client or by its timeout: its
\* build may be cut in the middle. The step's mark was written before it started. What is left of
\* it on the host holds the copy's lock (Copy.tla), so no sync writes under it.
StepCut(r) ==
    LET c == copy[r] IN
    /\ pc[r] = "syncing"
    /\ cuts < MaxCuts
    /\ cuts' = cuts + 1
    /\ left' = [left EXCEPT ![c] = Synced(r)]
    /\ files' = [files EXCEPT ![c] = r]
    /\ name' = [name EXCEPT ![c] = Named(r)]
    /\ broken' = [broken EXCEPT ![c] = TRUE]
    /\ mark' = [mark EXCEPT ![c] = Break # "NoStepMark"]
    /\ pc' = [pc EXCEPT ![r] = "picked"]
    /\ UNCHANGED <<procs, copy, hold, ended, client, jobs, plan, bad>>

Freed(r) == IF Break = "FreeAtJobEnd" THEN [hold EXCEPT ![copy[r]] = None] ELSE hold

JobEnds(r) ==
    /\ pc[r] = "running"
    /\ pc' = [pc EXCEPT ![r] = "dead"]
    /\ procs' = [procs EXCEPT ![copy[r]] = @ \ {r}]
    /\ hold' = Freed(r)
    /\ UNCHANGED <<copy, ended, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* A stop or a timeout ends the job, and its end is read: its build may be cut anywhere.
JobKilled(r) ==
    LET c == copy[r] IN
    /\ pc[r] = "running"
    /\ cuts < MaxCuts
    /\ cuts' = cuts + 1
    /\ broken' = [broken EXCEPT ![c] = TRUE]
    /\ mark' = [mark EXCEPT ![c] = Break # "NoMark"]
    /\ pc' = [pc EXCEPT ![r] = "dead"]
    /\ procs' = [procs EXCEPT ![c] = @ \ {r}]
    /\ hold' = Freed(r)
    /\ UNCHANGED <<copy, ended, client, jobs, name, plan, left, files, bad>>

\* The job's host is not heard for so long. Its processes run on, or are cut at any time.
JobLost(r) ==
    LET c == copy[r] IN
    /\ pc[r] = "running"
    /\ cuts < MaxCuts
    /\ cuts' = cuts + 1
    /\ mark' = [mark EXCEPT ![c] = Break # "NoMark"]
    /\ pc' = [pc EXCEPT ![r] = "lost"]
    /\ UNCHANGED <<procs, copy, hold, ended, client, jobs, name, plan, left, broken, files, bad>>

\* The processes of a lost job end, which nobody reads yet.
ProcsEnd(r) ==
    LET c == copy[r] IN
    /\ pc[r] \in {"lost", "ended"}
    /\ c # NoCopy
    /\ r \in procs[c]
    /\ procs' = [procs EXCEPT ![c] = @ \ {r}]
    /\ broken' = [broken EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<pc, copy, hold, ended, client, jobs, name, mark, plan, left, files, cuts, bad>>

\* The host is heard while the run still wants the job: it takes it back (F-913), or reads its
\* end.
Heard(r) ==
    /\ pc[r] = "lost"
    /\ pc' = [pc EXCEPT ![r] = IF r \in procs[copy[r]] THEN "running" ELSE "dead"]
    /\ UNCHANGED <<procs, copy, hold, ended, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* The run ends, by its client or by the bound, with its job still lost. Its hold stays.
LostLeft(r) ==
    /\ pc[r] = "lost"
    /\ pc' = [pc EXCEPT ![r] = "ended"]
    /\ ended' = [ended EXCEPT ![r] = IF Break = "LostIsEnded" THEN "done" ELSE "lost"]
    /\ hold' = IF Break = "LostIsEnded" THEN [hold EXCEPT ![copy[r]] = None] ELSE hold
    /\ UNCHANGED <<procs, copy, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* `Jobs` reads on the host that no process of the lost job is left. The hold ends.
LostRead(r) ==
    /\ pc[r] = "ended"
    /\ ended[r] = "lost"
    /\ r \notin procs[copy[r]]
    /\ hold' = [hold EXCEPT ![copy[r]] = None]
    /\ ended' = [ended EXCEPT ![r] = "ended"]
    /\ UNCHANGED <<procs, pc, copy, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* The compare and the fetch begin: the hold is claimed, or it ended and they are refused.
Claim(r) ==
    /\ pc[r] = "dead"
    /\ client[r]
    /\ \/ hold[copy[r]] = r
       \/ Break \in {"FetchUnclaimed", "FreeAtJobEnd"}
    /\ pc' = [pc EXCEPT ![r] = "fetching"]
    /\ UNCHANGED <<procs, copy, hold, ended, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* The fetch read the copy. The run asks one more job, or it ends.
Fetched(r, more) ==
    /\ pc[r] = "fetching"
    /\ client[r]
    /\ bad' = IF files[copy[r]] # r THEN bad \cup {"fetch"} ELSE bad
    /\ more => jobs[r] < MaxJobs
    /\ IF more
         THEN /\ pc' = [pc EXCEPT ![r] = IF Break = "PickPerJob" THEN "granted" ELSE "picked"]
              /\ hold' = IF Break = "PickPerJob" THEN [hold EXCEPT ![copy[r]] = None] ELSE hold
              /\ UNCHANGED ended
         ELSE /\ pc' = [pc EXCEPT ![r] = "ended"]
              /\ hold' = [c \in Copies |-> IF hold[c] = r THEN None ELSE hold[c]]
              /\ ended' = [ended EXCEPT ![r] = "done"]
    /\ UNCHANGED <<procs, copy, client, jobs, name, mark, plan, left, broken, files, cuts>>

\* A run that has its copy and asks no more jobs, as after a sync that was refused.
GivesUp(r) ==
    /\ pc[r] = "picked"
    /\ client[r]
    /\ pc' = [pc EXCEPT ![r] = "ended"]
    /\ hold' = [c \in Copies |-> IF hold[c] = r THEN None ELSE hold[c]]
    /\ ended' = [ended EXCEPT ![r] = "done"]
    /\ UNCHANGED <<procs, copy, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* The client dies. A sync of it is cut with it; a claim of it ends; its job runs on.
ClientDies(r) ==
    /\ client[r]
    /\ pc[r] \notin {"idle", "ended", "syncing", "chosen"}
    /\ cuts < MaxCuts
    /\ cuts' = cuts + 1
    /\ client' = [client EXCEPT ![r] = FALSE]
    /\ pc' = [pc EXCEPT ![r] = IF @ = "fetching" THEN "dead" ELSE
                               IF @ = "granted" THEN "ended" ELSE @]
    /\ UNCHANGED <<procs, copy, hold, ended, jobs, name, mark, plan, left, broken, files, bad>>

\* A new client takes the run on (Runs.Follow, or the wrapper that asks again).
Adopt(r) ==
    /\ ~client[r]
    /\ pc[r] \in {"picked", "running", "dead", "lost"}
    /\ client' = [client EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<procs, pc, copy, hold, ended, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* No client is left, no job of the run is under way, and the hold's bound has passed.
BoundPasses(r) ==
    /\ Break # "NoBound"
    /\ copy[r] # NoCopy
    /\ hold[copy[r]] = r
    /\ \/ pc[r] \in {"picked", "dead"} /\ ~client[r]
       \/ pc[r] = "fetching" /\ Break = "EndsUnderFetch"
    /\ hold' = [hold EXCEPT ![copy[r]] = None]
    /\ ended' = [ended EXCEPT ![r] = "unfetched"]
    /\ UNCHANGED <<procs, pc, copy, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* A client that finds its hold ended is told so by name, and the run ends.
Refused(r) ==
    /\ client[r]
    /\ pc[r] \in {"picked", "dead"}
    /\ ended[r] = "unfetched"
    /\ Break # "FetchUnclaimed"
    /\ pc' = [pc EXCEPT ![r] = "ended"]
    /\ UNCHANGED <<procs, copy, hold, ended, client, jobs, name, mark, plan, left, broken, files, cuts, bad>>

\* A service's start names a numbered copy. The design refuses it by that name.
ServiceStarts(c) ==
    /\ Break = "ServiceInCopy"
    /\ left' = [left EXCEPT ![c] = @ \cup {"svc"}]
    /\ UNCHANGED <<procs, pc, copy, hold, ended, client, jobs, name, mark, plan, broken, files, cuts, bad>>

\* An eviction tries a free copy, and what is left of a killed job holds its lock: the removal is
\* refused. In the design it changes nothing, so only its break is a step.
RemovalRefused(c) ==
    /\ Break = "RemovalUnmarks"
    /\ hold[c] = None
    /\ mark[c]
    /\ mark' = [mark EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<procs, pc, copy, hold, ended, client, jobs, name, plan, left, broken, files, cuts, bad>>

SweepClears(c) ==
    /\ name[c] = "w1"
    /\ Break # "SweepKeepsName"
    /\ Break = "SweepSkipsHeld" => hold[c] = None

\* The worktree w1 is removed, and another is made at its path. The sweep keeps a worktree with a job
\* under way, but a run may begin to sync after the sweep read that. A lost job of an ended run may
\* still hold a copy. What the copies have of w1 is now another worktree's.
Swept ==
    /\ \A r \in Runs : Tree[r] = "w1" =>
        pc[r] \in {"idle", "ended", "syncing"} \/ ended[r] # "none"
    /\ \/ \E c \in Copies : "w1" \in left[c]
       \/ \E r \in Runs : Tree[r] = "w1" /\ pc[r] = "syncing" /\ ~plan[r].swept
    /\ plan' = [r \in Runs |->
                  IF Tree[r] = "w1" /\ pc[r] = "syncing" THEN [plan[r] EXCEPT !.swept = TRUE]
                  ELSE plan[r]]
    /\ left' = [c \in Copies |->
                  IF "w1" \in left[c] THEN (left[c] \ {"w1"}) \cup {"gone"} ELSE left[c]]
    /\ name' = [c \in Copies |-> IF SweepClears(c) THEN None ELSE name[c]]
    /\ UNCHANGED <<procs, pc, copy, hold, ended, client, jobs, mark, broken, files, cuts, bad>>

\* What a configuration puts in the place of `Swept` to leave the sweep out, for its size:
\* CopyPick_Sweep.cfg has it, with one cut.
NoSweep == FALSE

\* The worktree w1 stands, and the sweep could not read its path. In the design that changes
\* nothing, so only its break is a step.
SweepUnread ==
    /\ Break = "UnreadIsGone"
    /\ name' = [c \in Copies |-> IF name[c] = "w1" THEN None ELSE name[c]]
    /\ UNCHANGED <<procs, pc, copy, hold, ended, client, jobs, mark, plan, left, broken, files, cuts, bad>>

Next ==
    \/ Swept \/ SweepUnread
    \/ \E c \in Copies : ServiceStarts(c) \/ RemovalRefused(c)
    \/ \E r \in Runs :
        \/ Ask(r) \/ Pick(r) \/ PickRead(r) \/ PickWrite(r)
        \/ SyncBegin(r) \/ SyncEnd(r) \/ SyncCut(r) \/ StepCut(r)
        \/ JobEnds(r) \/ JobKilled(r)
        \/ JobLost(r) \/ ProcsEnd(r) \/ Heard(r) \/ LostLeft(r) \/ LostRead(r)
        \/ Claim(r) \/ Fetched(r, TRUE) \/ Fetched(r, FALSE) \/ GivesUp(r)
        \/ ClientDies(r) \/ Adopt(r) \/ BoundPasses(r) \/ Refused(r)

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ \A r \in Runs :
        /\ WF_vars(JobEnds(r))
        /\ WF_vars(SyncEnd(r))
        /\ WF_vars(BoundPasses(r))
        /\ WF_vars(ProcsEnd(r))
        /\ WF_vars(LostLeft(r))
        /\ WF_vars(LostRead(r))
        /\ WF_vars(GivesUp(r) \/ Refused(r) \/ Claim(r))
        /\ WF_vars(Fetched(r, FALSE))

-----------------------------------------------------------------------------

TypeOK ==
    /\ pc \in [Runs -> Pcs]
    /\ copy \in [Runs -> Copies \cup {NoCopy}]
    /\ hold \in [Copies -> Runs \cup {None}]
    /\ ended \in [Runs -> {"none", "done", "unfetched", "lost", "ended"}]
    /\ procs \in [Copies -> SUBSET Runs]
    /\ client \in [Runs -> BOOLEAN]
    /\ jobs \in [Runs -> 0..MaxJobs]
    /\ name \in [Copies -> {"w1", "w2", None}]
    /\ mark \in [Copies -> BOOLEAN]
    /\ plan \in [Runs -> [clean : BOOLEAN, build : BOOLEAN, swept : BOOLEAN]]
    /\ left \in [Copies -> SUBSET {"w1", "w2", "svc", "sib", "gone"}]
    /\ broken \in [Copies -> BOOLEAN]
    /\ files \in [Copies -> Runs \cup {None}]
    /\ cuts \in 0..MaxCuts
    /\ bad \subseteq {"fetch", "lostbuild", "data"}

\* The runs that write a copy: a sync of theirs is under way, or processes of a job of theirs
\* live there, also those of a lost job.
Writers(c) == procs[c] \cup {r \in Runs : pc[r] = "syncing" /\ copy[r] = c}

\* Two runs, of one worktree and commit too, never write one copy at once.
OneRunPerCopy == \A c \in Copies : Cardinality(Writers(c)) <= 1

\* What a run fetches and compares is what its own jobs left.
FetchesItsOwn == "fetch" \notin bad

\* A run's next job finds what its last one built, and no clean removes its other files.
KeepsItsBuild == "lostbuild" \notin bad

\* A job runs in a copy with no untracked file of another worktree, with no sibling's tree that
\* it does not name, and with no cut build.
StartsClean ==
    \A r \in Runs :
        pc[r] = "running" => left[copy[r]] = Brings(r) /\ ~broken[copy[r]]

\* No clean removes a service's data.
ServiceDataStays == "data" \notin bad

\* A run whose host is granted always has a copy to pick.
NeverWaits == \A r \in Runs : pc[r] = "granted" => Free # {}

\* A run's hold ends only by a name, and every hold ends.
EndsByName == \A r \in Runs : pc[r] = "ended" /\ copy[r] # NoCopy => ended[r] # "none"
HoldsEnd == \A c \in Copies : hold[c] # None ~> hold[c] = None
=============================================================================
