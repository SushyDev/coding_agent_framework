----------------------------- MODULE GroupEnd -----------------------------
(***************************************************************************)
(* The end of a held program that is its whole group, as a service is      *)
(* (F-1048). Dtach's child leads a group, and what it starts stays in it.  *)
(* An end sends TERM to the group, waits, and sends KILL to what is left.  *)
(* The leader may end on TERM while a child ignores it, or it may have     *)
(* ended on its own before anyone asked.                                   *)
(*                                                                         *)
(* A signal's check and the signal run in one shell, so they are one step. *)
(* While the leader runs, its pid and start time prove the group. Once it  *)
(* is gone, the group's number proves it, and only in the boot that the    *)
(* record names: the kernel gives no new process a number that a group     *)
(* still has (F-921). A `ps` that failed proves nothing. It is no step of  *)
(* the design, since its answer is unknown and the end is tried again.     *)
(*                                                                         *)
(* Models CodingAgentFramework.Holder.Process (`end_held/5`, `signal/4`,   *)
(* `dead_by/4`) and CodingAgentFramework.Services (`stop/4`, a restart's   *)
(* end, and the settle that sends an end again).                           *)
(*                                                                         *)
(* Not seen: a process that left the group, and the socket. In the same    *)
(* boot, a number used again is seen with its new leader. That this leader *)
(* also ended and left a group of its own, since the last read, is not.    *)
(***************************************************************************)

CONSTANT Break

Breaks == {
    "none",
    "LeaderOnly",    \* the end is read from the leader alone
    "LeaderSignal",  \* a group whose leader is gone is never signaled
    "NoBoot",        \* a group with no leader is the record's own in any boot
    "FailedIsGone"   \* a `ps` that failed is read as a pid that is gone
}
ASSUME Break \in Breaks

VARIABLES
    leader,  \* "live" or "gone"
    child,   \* "live" or "gone": what else runs in the group
    deaf,    \* which of the two ignore TERM
    number,  \* the group's number: "ours", "free", "led" (another's, its leader runs), "left"
    boot,    \* the host has booted since the program was held
    row,     \* "running", "ending" or "ended"
    termed,  \* a TERM went, and the grace after it has passed
    hit,     \* a signal reached another's group (a record)
    wrong    \* a signal answered `gone` of a group that runs (a record)

vars == <<leader, child, deaf, number, boot, row, termed, hit, wrong>>

Runs == leader = "live" \/ child = "live"

Init ==
    /\ leader = "live" /\ child \in {"live", "gone"}
    /\ deaf \in SUBSET {"leader", "child"}
    /\ number = "ours" /\ boot = FALSE
    /\ row = "running" /\ termed = FALSE
    /\ hit = FALSE /\ wrong = FALSE

\* The number is free once nothing of the group runs.
Left(l, c) == number' = IF number = "ours" /\ l = "gone" /\ c = "gone" THEN "free" ELSE number

-----------------------------------------------------------------------------
\* The host.

LeaderExits ==
    /\ leader = "live" /\ leader' = "gone" /\ Left("gone", child)
    /\ UNCHANGED <<child, deaf, boot, row, termed, hit, wrong>>

ChildExits ==
    /\ child = "live" /\ child' = "gone" /\ Left(leader, "gone")
    /\ UNCHANGED <<leader, deaf, boot, row, termed, hit, wrong>>

Boot ==
    /\ ~boot /\ boot' = TRUE
    /\ leader' = "gone" /\ child' = "gone" /\ number' = "free"
    /\ UNCHANGED <<deaf, row, termed, hit, wrong>>

\* Another program takes the number. After a boot nothing has read it since, so that program's
\* leader may be gone already.
Reuse ==
    /\ number = "free"
    /\ number' \in IF boot THEN {"led", "left"} ELSE {"led"}
    /\ UNCHANGED <<leader, child, deaf, boot, row, termed, hit, wrong>>

-----------------------------------------------------------------------------
\* The end.

Ask ==
    /\ row = "running" /\ row' = "ending"
    /\ UNCHANGED <<leader, child, deaf, number, boot, termed, hit, wrong>>

\* What the shell of a signal finds: the group to signal, or none.
Finds ==
    IF leader = "live" THEN "ours"
    ELSE IF number = "led" \/ Break = "LeaderSignal" THEN "none"
    ELSE IF boot /\ Break # "NoBoot" THEN "none"
    ELSE IF child = "live" THEN "ours"
    ELSE IF number = "left" THEN "other" ELSE "none"

After(who, now, kill) == IF Finds = "ours" /\ (kill \/ who \notin deaf) THEN "gone" ELSE now

Signal(kill) ==
    /\ row = "ending" /\ termed = kill
    /\ leader' = After("leader", leader, kill)
    /\ child' = After("child", child, kill)
    /\ Left(leader', child')
    /\ hit' = (hit \/ Finds = "other")
    /\ termed' = TRUE
    /\ UNCHANGED <<deaf, boot, row, wrong>>

\* The `ps` of a signal's shell failed. Nothing is sent, and under the Break it answers `gone`.
PsFails ==
    /\ Break = "FailedIsGone" /\ row = "ending"
    /\ wrong' = (wrong \/ Runs) /\ termed' = TRUE
    /\ UNCHANGED <<leader, child, deaf, number, boot, row, hit>>

\* A read of the group finds nothing of it, and the end is written.
ReadDead ==
    /\ row = "ending" /\ termed
    /\ leader = "gone" /\ (Break = "LeaderOnly" \/ child = "gone")
    /\ row' = "ended"
    /\ UNCHANGED <<leader, child, deaf, number, boot, termed, hit, wrong>>

Done == row = "ended" /\ UNCHANGED vars

Next ==
    \/ LeaderExits \/ ChildExits \/ Boot \/ Reuse
    \/ Ask \/ Signal(FALSE) \/ Signal(TRUE) \/ PsFails \/ ReadDead \/ Done

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Signal(FALSE)) /\ WF_vars(Signal(TRUE)) /\ WF_vars(ReadDead)

-----------------------------------------------------------------------------
TypeOK ==
    /\ leader \in {"live", "gone"} /\ child \in {"live", "gone"}
    /\ deaf \subseteq {"leader", "child"}
    /\ number \in {"ours", "free", "led", "left"} /\ boot \in BOOLEAN
    /\ row \in {"running", "ending", "ended"}
    /\ termed \in BOOLEAN /\ hit \in BOOLEAN /\ wrong \in BOOLEAN

\* An end is written only once nothing of the group runs.
EndedIsGone == row = "ended" => ~Runs

\* No signal reaches a group that is not the record's own.
OwnOnly == ~hit

\* A signal says `gone` only of a group that is gone.
GoneIsGone == ~wrong

\* Each end asked is done, whoever ignores TERM.
Ends == row = "ending" ~> row = "ended"

=============================================================================
