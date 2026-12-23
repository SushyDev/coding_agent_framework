------------------------------- MODULE TidyOwed -------------------------------
(***************************************************************************)
(* The tidy pass that is owed (F-809). With `tidy: :ends`, each agent's    *)
(* end asks for a tidy pass (F-689). A pass may be refused because a heavy *)
(* lease is held, or put off because the store is busy. Before F-809 such *)
(* a pass was dropped, and so was an end that came while a pass ran.       *)
(*                                                                         *)
(* Now an end that no pass has served is owed. `Sessions` keeps a count of *)
(* the ends (`ends`) and the last end a finished pass served (`done`): a   *)
(* pass is owed while `ends > done`, so there is one owed pass however     *)
(* many ends come. A full pass covers the ends counted at its start. Its   *)
(* answer ok, or a failure of another kind (a raise, its task's DOWN),     *)
(* serves them; a refusal for the lease or a busy store serves nothing     *)
(* and puts the pass off on one timer. When a pass answers and ends are    *)
(* still owed, the next pass starts at once if the answer was not a        *)
(* put-off, or waits for the timer if it was. An operator's pass may run   *)
(* at any time and serves what it covers only when it is full: a dry pass *)
(* or one over named trees covers nothing.                                 *)
(*                                                                         *)
(* Models `CodingAgentFramework.Sessions`' tidy state (`tidy.ends`,        *)
(* `tidy.done`, `tidy.timer`, `tidy.running`): the sweep request's ask     *)
(* (`Ends`), `tidy/2` (`OperatorPass`), the `{:tidied, …}` answer and the  *)
(* pass task's DOWN (`Answers`, `Fails`, `Refused`, `Busy`) and the        *)
(* `{:tidy_owed, ref}` timer (`Fire`).                                     *)
(*                                                                         *)
(* Left abstract: what a pass reads and removes (`Worktree.tla`, whose     *)
(* properties hold whenever a pass runs); the cursor; the timer's length.  *)
(* A restart of `Sessions` loses an owed pass, as nothing is written.      *)
(*                                                                         *)
(* Fairness: a pass that runs ends, the timer fires, and a held lease is   *)
(* freed. Ends, operator passes, a lease's take, a busy store and another  *)
(* failure happen or not, each a bounded number of times.                  *)
(*                                                                         *)
(* Break: "none" is the design. "ClearAtStart" clears the owed ends when a *)
(* pass starts; "DropDuringPass" counts no end that comes while a pass     *)
(* runs. Each has a Break_TidyOwed_<value>.cfg that TLC must fail.         *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxEnds,   \* agents' ends
    MaxOps,    \* the operator's passes
    MaxTakes,  \* times a heavy lease is taken
    MaxBusy,   \* passes the store's busy puts off
    MaxFails,  \* passes that fail another way
    Break

Breaks == {"none", "ClearAtStart", "DropDuringPass"}
ASSUME Break \in Breaks
ASSUME {MaxEnds, MaxOps, MaxTakes, MaxBusy, MaxFails} \subseteq Nat

VARIABLES
    ends,     \* Sessions: the ends counted so far
    done,     \* Sessions: the last end a finished pass served
    running,  \* Sessions: the pass under way, "none", "full" or "dry"
    covers,   \* Sessions: the ends the full pass under way covers
    timers,   \* Sessions: the timers armed for an owed pass
    lease,    \* the scheduler: a heavy lease, "free" or "held"
    takes, ops, busies, fails, \* the bounds' counts
    served,   \* ghost: the last end a pass that started after it served
    badTwice  \* ghost: a pass was started for an owed end that was not owed

vars == <<ends, done, running, covers, timers, lease, takes, ops, busies, fails, served,
          badTwice>>

Max(a, b) == IF a > b THEN a ELSE b

Owed == ends > done

\* A full pass starts and covers the ends so far, `e`; `d` is the done it
\* keeps. Under ClearAtStart the ends it covers are marked done at its start,
\* before it has served them.
Start(e, d) ==
    /\ running' = "full" /\ covers' = e
    /\ done' = IF Break = "ClearAtStart" THEN Max(d, e) ELSE d

-----------------------------------------------------------------------------

\* An agent ends. With no pass under way and no timer armed, a pass starts
\* now; else the end is owed. Under DropDuringPass an end during a pass is
\* taken as covered, and is never owed.
Ends ==
    /\ ends < MaxEnds
    /\ ends' = ends + 1
    /\ IF running = "none" /\ timers = 0
          THEN Start(ends + 1, done)
       ELSE IF running # "none" /\ Break = "DropDuringPass"
          THEN done' = ends + 1 /\ UNCHANGED <<running, covers>>
       ELSE UNCHANGED <<running, covers, done>>
    /\ UNCHANGED <<timers, lease, takes, ops, busies, fails, served, badTwice>>

\* The operator's pass when none runs: full, or dry (or over named trees),
\* which covers nothing.
OperatorPass ==
    /\ ops < MaxOps /\ running = "none"
    /\ ops' = ops + 1
    /\ \/ Start(ends, done)
       \/ running' = "dry" /\ UNCHANGED <<covers, done>>
    /\ UNCHANGED <<ends, timers, lease, takes, busies, fails, served, badTwice>>

\* After a pass's answer, with `d` done: ends still owed start a pass at
\* once, unless the answer put it off, which arms the one timer.
After(d, putOff) ==
    IF ends > d /\ ~putOff
       THEN Start(ends, d) /\ timers' = 0
    ELSE IF ends > d
       THEN running' = "none" /\ timers' = 1 /\ done' = d /\ UNCHANGED covers
    ELSE running' = "none" /\ timers' = 0 /\ done' = d /\ UNCHANGED covers

\* What a finished full pass has served: the ends it covers.
Finished ==
    /\ served' = IF running = "full" THEN Max(served, covers) ELSE served
    /\ After(IF running = "full" THEN Max(done, covers) ELSE done, FALSE)

\* The pass answers ok, only with no lease held.
Answers ==
    /\ running # "none" /\ lease = "free"
    /\ Finished
    /\ UNCHANGED <<ends, lease, takes, ops, busies, fails, badTwice>>

\* The pass fails another way: a raise, or its task's DOWN.
Fails ==
    /\ running # "none" /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ Finished
    /\ UNCHANGED <<ends, lease, takes, ops, busies, badTwice>>

\* Refused for the heavy lease, or put off by a busy store: nothing served.
Refused ==
    /\ running # "none" /\ lease = "held"
    /\ After(done, TRUE)
    /\ UNCHANGED <<ends, lease, takes, ops, busies, fails, served, badTwice>>

Busy ==
    /\ running # "none" /\ busies < MaxBusy
    /\ busies' = busies + 1
    /\ After(done, TRUE)
    /\ UNCHANGED <<ends, lease, takes, ops, fails, served, badTwice>>

\* The timer fires: with no pass under way, the owed pass starts. With one
\* under way the timer is dropped: that pass's answer decides.
Fire ==
    /\ timers = 1
    /\ timers' = 0
    /\ IF running = "none"
          THEN Start(ends, done) /\ badTwice' = (badTwice \/ ~Owed)
          ELSE UNCHANGED <<running, covers, done, badTwice>>
    /\ UNCHANGED <<ends, lease, takes, ops, busies, fails, served>>

LeaseTaken ==
    /\ lease = "free" /\ takes < MaxTakes
    /\ lease' = "held" /\ takes' = takes + 1
    /\ UNCHANGED <<ends, done, running, covers, timers, ops, busies, fails, served, badTwice>>

LeaseFreed ==
    /\ lease = "held"
    /\ lease' = "free"
    /\ UNCHANGED <<ends, done, running, covers, timers, takes, ops, busies, fails, served,
                   badTwice>>

-----------------------------------------------------------------------------

Init ==
    /\ ends = 0 /\ done = 0 /\ running = "none" /\ covers = 0 /\ timers = 0
    /\ lease \in {"free", "held"}
    /\ takes = 0 /\ ops = 0 /\ busies = 0 /\ fails = 0
    /\ served = 0 /\ badTwice = FALSE

PassEnds == Answers \/ Fails \/ Refused \/ Busy

Next ==
    \/ Ends \/ OperatorPass \/ PassEnds \/ Fire \/ LeaseTaken \/ LeaseFreed

Fairness == WF_vars(PassEnds) /\ WF_vars(Fire) /\ WF_vars(LeaseFreed)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ ends \in 0..MaxEnds /\ done \in 0..MaxEnds /\ covers \in 0..MaxEnds
    /\ served \in 0..MaxEnds
    /\ running \in {"none", "full", "dry"} /\ timers \in 0..1
    /\ lease \in {"free", "held"}
    /\ takes \in 0..MaxTakes /\ ops \in 0..MaxOps
    /\ busies \in 0..MaxBusy /\ fails \in 0..MaxFails
    /\ badTwice \in BOOLEAN

\* One owed pass: at most one timer, armed only while a pass is owed,
\* however many ends came.
OneOwed == timers = 1 => Owed

\* No pass starts for owed ends that are not owed: a reason runs once.
NoTwice == ~badTwice

\* Every end is followed by a pass that started after it and answered ok
\* or failed another way, given the lease comes free.
EndServed == \A e \in 1..MaxEnds : (ends >= e) ~> (served >= e)

=============================================================================
