------------------------------- MODULE Evict -------------------------------
(***************************************************************************)
(* A host's copies evicted, in any order (F-667). A pool host              *)
(* keeps each copy a run synced to it; eviction removes copies of the host *)
(* while it holds more than its declared count, or less free space than    *)
(* its floor. It runs in a run's own process, after the run took a new     *)
(* copy's turn and before its sync, so it needs no process of its own.     *)
(*                                                                         *)
(* A copy is never removed while a run holds its turn, a sync writes it, a *)
(* job or service started in it still runs (they hold no turn), its run     *)
(* still holds it for a next job, the compare or the fetch (F-923), or a   *)
(* seed reads it. The seed (F-662): a push into a tree whose .git has no pushed *)
(* commit first fetches one from the same tree of a sibling copy on the   *)
(* host, `copies/<project>/*/<tree>`, under its own copy's lock and not    *)
(* the sibling's. Any sync of the project may seed, since a group that     *)
(* has synced may still name a new sibling tree. So the copy's lock alone  *)
(* cannot keep a seed's sibling whole, and the turns of the project's      *)
(* copies on the host do:                                                  *)
(*   - eviction takes a copy's turn only while no other copy of its        *)
(*     project is held by a run, but the run it evicts for, which syncs    *)
(*     only after its eviction ends (EvictGuard);                          *)
(*   - no copy of the project is taken while a removal holds one of its    *)
(*     copies (TakeGuard): the take is refused `turn_held`, a wait.        *)
(* Whether a job or service runs in the copy, or a run holds it, is read   *)
(* once its turn is taken, since a run starts only under the turn, and its row is written   *)
(* before it takes it. The removal is one host step under the copy's own   *)
(* lock, taken at once or not at all (`flock -n`): it renames the copy out *)
(* of the seed's reach and removes its lock file; a lock held keeps the    *)
(* copy. What was renamed is deleted after, out of every run's reach. A    *)
(* removal whose call was cut keeps the turn until its host step can no    *)
(* longer begin, and the run that evicted is refused, since its push may   *)
(* seed from that copy.                                                    *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Copies       take/3 (TakeGuard), evict/4 and remove/3 (the removal's  *)
(*                turn, EvictGuard, the in-use read after the take, the    *)
(*                host step, the cut);                                     *)
(*   Copies.Held  ready/4: the take, the eviction, then the sync;          *)
(*   the host: the copy's lock, its folder, its pushed commit.             *)
(*                                                                         *)
(* Left abstract: which copy goes first and whether the host is over its   *)
(* bounds (any free copy may be picked; the order reads the row's last     *)
(* use, which no guard reads); the sync's steps but the lock, the seed and *)
(* the push (Copy.tla checks the rest); a cut sync, whose turn Copy.tla    *)
(* keeps until its host side can no longer take the lock. Assumed, as      *)
(* Copy.tla does: a host step not begun by its call's deadline never       *)
(* begins; and nothing but the framework removes a copy.                   *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Evict_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Break,    \* "none", or the guard removed (see Breaks)
    MaxCuts   \* removal calls a drop may cut

Breaks == {
    "none",
    "NoSeedGuard",      \* eviction takes a copy while another copy of its project is held
    "NoTakeGuard",      \* a copy is taken, and syncs, while a removal holds a sibling
    "LostUnread",       \* a lost job is taken as ended, though its processes may still run
    "HoldUnread",       \* only jobs and services keep a copy, not the hold of its run
    "CheckBeforeTake",  \* whether a job runs in the copy is read before its turn is taken
    "GiveBackAtCut",    \* a cut removal gives the turn back at once
    "SyncAfterCut"      \* the run whose eviction was cut goes on to its sync
}

ASSUME Break \in Breaks /\ MaxCuts \in Nat

\* Three copies of one project on one host, each with at most one run at a time.
C == {"a", "b", "c"}
None == "none"

\* A copy's run: idle; taken (its turn held, before its sync); seen, evtaken, rmsent (its
\* eviction of one copy: picked, turn taken, host step sent); locked (its sync's host side holds
\* the lock); seeding (the push's seed reads a sibling); pushed; running (its job was started
\* and the turn given back; the job holds no turn); held (its job ended, and the run may start
\* another there or still compares and fetches); lost (its job's host was not heard for so long,
\* and the job's processes may still run).
Pcs == {"idle", "taken", "seen", "evtaken", "rmsent", "locked", "seeding", "pushed", "running",
        "held", "lost"}
\* A copy's turn: free, held by its run, by a removal, or by a cut removal until its host step
\* can no longer begin.
Turns == {"free", "run", "remove", "cut"}
\* A removal's host step: none, sent and not yet run, or run (removed, or kept as locked).
Sides == {"none", "pending", "removed", "locked"}

VARIABLES
    pc,      \* c -> its run's step, one of Pcs
    tgt,     \* c -> the copy its run's eviction removes, or None
    seed,    \* c -> the sibling its run's seed reads, or None
    turn,    \* c -> one of Turns (the row, durable)
    onhost,  \* c -> its folder is on the host, with a pushed commit once synced
    synced,  \* c -> a push into it completed: a seed may read it
    lock,    \* c -> the host lock's holder: None or "sync"
    live,    \* c -> a job started in it still runs, a lost one too, or its run holds it
    side,    \* c -> a removal's host step for it, one of Sides
    cuts     \* removal calls cut so far

vars == <<pc, tgt, seed, turn, onhost, synced, lock, live, side, cuts>>

-----------------------------------------------------------------------------

Init ==
    /\ pc = [c \in C |-> "idle"]
    /\ tgt = [c \in C |-> None]
    /\ seed = [c \in C |-> None]
    /\ turn = [c \in C |-> "free"]
    /\ onhost = [c \in C |-> FALSE]
    /\ synced = [c \in C |-> FALSE]
    /\ lock = [c \in C |-> None]
    /\ live = [c \in C |-> FALSE]
    /\ side = [c \in C |-> "none"]
    /\ cuts = 0

\* A run's sync may seed from any sibling: it waits out a removal of one (TakeGuard).
TakeGuard ==
    \/ Break = "NoTakeGuard"
    \/ \A x \in C : turn[x] \notin {"remove", "cut"}

\* No other copy of the project is held by a run, but the one evicting (EvictGuard).
EvictGuard(d, c) ==
    \/ Break = "NoSeedGuard"
    \/ \A x \in C \ {c, d} : turn[x] # "run"

\* A run takes its copy's turn (Copies.take/3), for its first job or a later one.
Take(d) ==
    /\ pc[d] \in {"idle", "held"}
    /\ turn[d] = "free"
    /\ TakeGuard
    /\ turn' = [turn EXCEPT ![d] = "run"]
    /\ pc' = [pc EXCEPT ![d] = "taken"]
    /\ UNCHANGED <<tgt, seed, onhost, synced, lock, live, side, cuts>>

\* The eviction picks a copy from the rows it read: one whose turn read free. Under
\* CheckBeforeTake it reads the jobs there now, and never again.
EvictSee(d, c) ==
    /\ pc[d] = "taken"
    /\ c # d
    /\ turn[c] = "free"
    /\ Break = "CheckBeforeTake" => ~live[c]
    /\ pc' = [pc EXCEPT ![d] = "seen"]
    /\ tgt' = [tgt EXCEPT ![d] = c]
    /\ UNCHANGED <<seed, turn, onhost, synced, lock, live, side, cuts>>

\* It takes the copy's turn as a removal, in one step of Copies: still free, and EvictGuard.
\* Otherwise the copy is kept, with why.
EvictTake(d) ==
    LET c == tgt[d] IN
    /\ pc[d] = "seen"
    /\ IF turn[c] = "free" /\ EvictGuard(d, c)
       THEN /\ turn' = [turn EXCEPT ![c] = "remove"]
            /\ pc' = [pc EXCEPT ![d] = "evtaken"]
            /\ tgt' = tgt
       ELSE /\ pc' = [pc EXCEPT ![d] = "taken"]
            /\ tgt' = [tgt EXCEPT ![d] = None]
            /\ turn' = turn
    /\ UNCHANGED <<seed, onhost, synced, lock, live, side, cuts>>

\* Under the turn, it reads whether a job or service runs in the copy or a run holds it: then
\* the copy is kept,
\* and the turn goes back; else the host step is sent.
EvictCheck(d) ==
    LET c == tgt[d] IN
    /\ pc[d] = "evtaken"
    /\ IF /\ live[c]
          /\ Break # "CheckBeforeTake"
          /\ ~(Break = "HoldUnread" /\ pc[c] = "held")
          /\ ~(Break = "LostUnread" /\ pc[c] = "lost")
       THEN /\ turn' = [turn EXCEPT ![c] = "free"]
            /\ pc' = [pc EXCEPT ![d] = "taken"]
            /\ tgt' = [tgt EXCEPT ![d] = None]
            /\ side' = side
       ELSE /\ side' = [side EXCEPT ![c] = "pending"]
            /\ pc' = [pc EXCEPT ![d] = "rmsent"]
            /\ UNCHANGED <<turn, tgt>>
    /\ UNCHANGED <<seed, onhost, synced, lock, live, cuts>>

\* The host step, one step under the copy's lock taken at once (`flock -n`): the folder is
\* renamed out of the seed's glob. A lock held keeps the copy.
HostRemove(c) ==
    /\ side[c] = "pending"
    /\ IF lock[c] = None
       THEN /\ side' = [side EXCEPT ![c] = "removed"]
            /\ onhost' = [onhost EXCEPT ![c] = FALSE]
            /\ synced' = [synced EXCEPT ![c] = FALSE]
       ELSE /\ side' = [side EXCEPT ![c] = "locked"]
            /\ UNCHANGED <<onhost, synced>>
    /\ UNCHANGED <<pc, tgt, seed, turn, lock, live, cuts>>

\* The step's answer: removed deletes the row, locked frees it; either way the turn is free.
EvictAnswer(d) ==
    LET c == tgt[d] IN
    /\ pc[d] = "rmsent"
    /\ side[c] \in {"removed", "locked"}
    /\ turn' = [turn EXCEPT ![c] = "free"]
    /\ side' = [side EXCEPT ![c] = "none"]
    /\ pc' = [pc EXCEPT ![d] = "taken"]
    /\ tgt' = [tgt EXCEPT ![d] = None]
    /\ UNCHANGED <<seed, onhost, synced, lock, live, cuts>>

\* A drop cuts the call: the step may still run. The turn is kept, cut, until it can no longer
\* begin. The run that evicted may seed from that copy: it is refused `turn_held`, as
\* TakeGuard refuses a take, and gives its own turn back, nothing synced.
EvictCut(d) ==
    LET c == tgt[d] IN
    /\ pc[d] = "rmsent"
    /\ cuts < MaxCuts
    /\ cuts' = cuts + 1
    /\ turn' = [turn EXCEPT ![c] = IF Break = "GiveBackAtCut" THEN "free" ELSE "cut",
                            ![d] = IF Break = "SyncAfterCut" THEN "run" ELSE "free"]
    /\ pc' = [pc EXCEPT ![d] = IF Break = "SyncAfterCut" THEN "taken" ELSE
                               IF live[d] THEN "held" ELSE "idle"]
    /\ tgt' = [tgt EXCEPT ![d] = None]
    /\ UNCHANGED <<seed, onhost, synced, lock, live, side>>

\* A cut turn frees at its `until`, by when the step has run or will never begin.
CutFree(c) ==
    /\ turn[c] = "cut"
    /\ side[c] # "pending"
    /\ turn' = [turn EXCEPT ![c] = "free"]
    /\ side' = [side EXCEPT ![c] = "none"]
    /\ UNCHANGED <<pc, tgt, seed, onhost, synced, lock, live, cuts>>

\* A step the cut call left that never ran: its deadline passed first.
SideLapse(c) ==
    /\ side[c] = "pending"
    /\ ~\E d \in C : pc[d] = "rmsent" /\ tgt[d] = c
    /\ side' = [side EXCEPT ![c] = "none"]
    /\ UNCHANGED <<pc, tgt, seed, turn, onhost, synced, lock, live, cuts>>

\* The sync's host side takes the copy's lock, making its folder.
SyncLock(d) ==
    /\ pc[d] = "taken"
    /\ lock[d] = None
    /\ lock' = [lock EXCEPT ![d] = "sync"]
    /\ onhost' = [onhost EXCEPT ![d] = TRUE]
    /\ pc' = [pc EXCEPT ![d] = "locked"]
    /\ UNCHANGED <<tgt, seed, turn, synced, live, side, cuts>>

\* The push's seed (F-662): it fetches a pushed commit from a sibling the glob finds, holding
\* its own copy's lock only.
Seed(d, s) ==
    /\ pc[d] = "locked"
    /\ s # d
    /\ onhost[s] /\ synced[s]
    /\ seed' = [seed EXCEPT ![d] = s]
    /\ pc' = [pc EXCEPT ![d] = "seeding"]
    /\ UNCHANGED <<tgt, turn, onhost, synced, lock, live, side, cuts>>

SeedEnd(d) ==
    /\ pc[d] = "seeding"
    /\ seed' = [seed EXCEPT ![d] = None]
    /\ pc' = [pc EXCEPT ![d] = "pushed"]
    /\ UNCHANGED <<tgt, turn, onhost, synced, lock, live, side, cuts>>

\* No seed: the tree has its commit, or the seed found no sibling or failed.
NoSeed(d) ==
    /\ pc[d] = "locked"
    /\ pc' = [pc EXCEPT ![d] = "pushed"]
    /\ UNCHANGED <<tgt, seed, turn, onhost, synced, lock, live, side, cuts>>

\* The push, reset and rsync complete; the lock goes, and the row records the last use. The
\* start is sent and settled, the job runs, and the turn goes back.
SyncDone(d) ==
    /\ pc[d] = "pushed"
    /\ synced' = [synced EXCEPT ![d] = TRUE]
    /\ lock' = [lock EXCEPT ![d] = None]
    /\ live' = [live EXCEPT ![d] = TRUE]
    /\ turn' = [turn EXCEPT ![d] = "free"]
    /\ pc' = [pc EXCEPT ![d] = "running"]
    /\ UNCHANGED <<tgt, seed, onhost, side, cuts>>

\* The job ended; its run holds the copy on.
JobEnd(d) ==
    /\ pc[d] = "running"
    /\ pc' = [pc EXCEPT ![d] = "held"]
    /\ UNCHANGED <<tgt, seed, turn, onhost, synced, lock, live, side, cuts>>

\* The job is lost: nothing says that its processes ended.
JobLost(d) ==
    /\ pc[d] = "running"
    /\ pc' = [pc EXCEPT ![d] = "lost"]
    /\ UNCHANGED <<tgt, seed, turn, onhost, synced, lock, live, side, cuts>>

\* The run's hold ends (CopyPick.tla says when): for a lost job, once its end is read.
HoldEnd(d) ==
    /\ pc[d] \in {"held", "lost"}
    /\ live' = [live EXCEPT ![d] = FALSE]
    /\ pc' = [pc EXCEPT ![d] = "idle"]
    /\ UNCHANGED <<tgt, seed, turn, onhost, synced, lock, side, cuts>>

Next ==
    \/ \E d \in C :
        \/ Take(d) \/ EvictTake(d) \/ EvictCheck(d) \/ EvictAnswer(d) \/ EvictCut(d)
        \/ SyncLock(d) \/ SeedEnd(d) \/ NoSeed(d) \/ SyncDone(d) \/ JobEnd(d)
        \/ JobLost(d) \/ HoldEnd(d)
        \/ \E c \in C : EvictSee(d, c) \/ Seed(d, c)
    \/ \E c \in C : HostRemove(c) \/ CutFree(c) \/ SideLapse(c)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ pc \in [C -> Pcs]
    /\ tgt \in [C -> C \cup {None}]
    /\ seed \in [C -> C \cup {None}]
    /\ turn \in [C -> Turns]
    /\ onhost \in [C -> BOOLEAN]
    /\ synced \in [C -> BOOLEAN]
    /\ lock \in [C -> {None, "sync"}]
    /\ live \in [C -> BOOLEAN]
    /\ side \in [C -> Sides]
    /\ cuts \in 0..MaxCuts

\* A seed reads a whole sibling: none is removed under it.
SeedReadsWhole == \A d \in C : seed[d] # None => onhost[seed[d]]

\* A job or service runs in a copy that is there.
RunsOnCopy == \A d \in C : live[d] => onhost[d]

\* A copy stays until its run has fetched from it.
HeldStays == \A d \in C : pc[d] = "held" => onhost[d]

\* A sync writes a copy that stays there until it completes.
SyncKeepsCopy == \A d \in C : pc[d] \in {"locked", "seeding", "pushed"} => onhost[d]

\* A removal's step is pending only while a removal holds the copy's turn.
StepUnderTurn == \A c \in C : side[c] = "pending" => turn[c] \in {"remove", "cut"}
=============================================================================
