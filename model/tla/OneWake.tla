------------------------------ MODULE OneWake ------------------------------
(***************************************************************************)
(* A part's one wake (F-860b). A part's rows need a settle at a time: a   *)
(* bound from a start, a retry, a row's deadline. The bug: each such time *)
(* armed a timer of its own and kept no reference, so a working delegate *)
(* armed one per write it was read at, and the part settled nearly       *)
(* without a pause. Now the part keeps each row's time in its state and   *)
(* one timer for the soonest. A settle's end recomputes it from every    *)
(* time kept and replaces the old timer. A step outside a settle that     *)
(* keeps a time moves the timer sooner, never later.                      *)
(*                                                                         *)
(* A time is served by a settle that starts at or after it: the settle    *)
(* reads the rows as they are then. A settle that ends keeps the times    *)
(* after its own start; one already past at its end gives the timer a    *)
(* bounded least wait, never none, so a held part makes no busy loop. A  *)
(* settle a busy store skips reverts the state to its start, and arms    *)
(* the least wait: the times it would have kept are kept again by the     *)
(* next settle.                                                            *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Delegates      its one `:deadline` timer (`rewake/2`), the times its *)
(*                  rows keep (idle and stall bounds, the open bound, a   *)
(*                  quiet end's bound and retry, a rest, a waiting or     *)
(*                  calling row's deadline, the unread settle's again),   *)
(*                  and a step outside a settle that keeps one;           *)
(*   Store.Skip     tick/3, a busy store's skip of a settle.              *)
(*                                                                         *)
(* Left abstract: time as whole ticks on one clock (the code computes on  *)
(* the app's clock and arms in the process's own; a wake before the time  *)
(* finds it kept again); the rows, as the set of times they keep; the    *)
(* settle's work, as times it keeps for later.                            *)
(*                                                                         *)
(* Breaks, each breaking Covered: "Unrecorded" (a step outside a settle   *)
(* arms a sooner timer but does not keep its time, so the next settle    *)
(* replaces it with a later one), "EndTime" (a settle keeps only the      *)
(* times after its end, so one that passed while it ran is lost), and    *)
(* "BusyForgets" (a skipped settle arms nothing for what it reverted).    *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxTime,   \* the last tick
    Least,     \* the least wait of a timer armed at a settle's end, > 0
    MaxNeeds,  \* the times kept in all
    MaxBusy,   \* the skipped settles in all
    Break      \* "none", or the bug checked

ASSUME Least > 0

Times == 0..(MaxTime + Least)

VARIABLES
    now,     \* the clock
    phase,   \* "idle", or "settle" while one runs
    t0,      \* the running settle's start
    kept,    \* the times the part's state keeps
    saved,   \* `kept` at the running settle's start, for a busy store's revert
    owed,    \* ghost: the times no settle has served yet
    armed,   \* the one timer is pending
    at,      \* its time
    needs,   \* the times kept in all
    busy     \* the skipped settles in all

vars == <<now, phase, t0, kept, saved, owed, armed, at, needs, busy>>

Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Max2(a, b) == IF a >= b THEN a ELSE b

-----------------------------------------------------------------------------

Init ==
    /\ now = 0
    /\ phase = "idle"
    /\ t0 = 0
    /\ kept = {}
    /\ saved = {}
    /\ owed = {}
    /\ armed = FALSE
    /\ at = 0
    /\ needs = 0
    /\ busy = 0

Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<phase, t0, kept, saved, owed, armed, at, needs, busy>>

\* A row needs a settle at `d`. In a settle, the time is kept for its end to arm. Outside one
\* (a call, a cast), it is kept and moves the timer sooner.
Need(d) ==
    /\ needs < MaxNeeds
    /\ d > now
    /\ needs' = needs + 1
    /\ owed' = owed \cup {d}
    /\ IF phase = "settle"
          THEN /\ kept' = kept \cup {d}
               /\ UNCHANGED <<armed, at>>
          ELSE /\ kept' = IF Break = "Unrecorded" THEN kept ELSE kept \cup {d}
               /\ armed' = TRUE
               /\ at' = IF armed THEN Min({at, d}) ELSE d
    /\ UNCHANGED <<now, phase, t0, saved, busy>>

\* A settle starts, on the timer or on a cue, and serves every time not after now.
Begin ==
    /\ phase' = "settle"
    /\ t0' = now
    /\ saved' = kept
    /\ owed' = {d \in owed : d > now}
    /\ UNCHANGED <<now, kept, needs, busy>>

Fire ==
    /\ phase = "idle"
    /\ armed
    /\ at <= now
    /\ armed' = FALSE
    /\ Begin
    /\ UNCHANGED at

Cue ==
    /\ phase = "idle"
    /\ Begin
    /\ UNCHANGED <<armed, at>>

\* The settle ends: it keeps the times after its start, and arms the one timer at the soonest,
\* at least `Least` from now. The old timer is replaced.
End ==
    /\ phase = "settle"
    /\ LET left == {d \in kept : d > (IF Break = "EndTime" THEN now ELSE t0)}
       IN /\ kept' = left
          /\ armed' = (left # {})
          /\ at' = IF left # {} THEN Max2(Min(left), now + Least) ELSE 0
    /\ phase' = "idle"
    /\ UNCHANGED <<now, t0, saved, owed, needs, busy>>

\* A busy store skips the settle: its state is as at its start, and the least wait is armed.
Skipped ==
    /\ phase = "settle"
    /\ busy < MaxBusy
    /\ busy' = busy + 1
    /\ kept' = {d \in saved : d > t0}
    /\ IF Break = "BusyForgets"
          THEN /\ armed' = ({d \in saved : d > t0} # {})
               /\ at' = IF armed' THEN Max2(Min({d \in saved : d > t0}), now + Least) ELSE 0
          ELSE /\ armed' = TRUE
               /\ at' = now + Least
    /\ phase' = "idle"
    /\ UNCHANGED <<now, t0, saved, owed, needs>>

Next ==
    \/ Tick
    \/ \E d \in 1..MaxTime : Need(d)
    \/ Fire
    \/ Cue
    \/ End
    \/ Skipped

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ now \in 0..MaxTime
    /\ phase \in {"idle", "settle"}
    /\ t0 \in 0..MaxTime
    /\ kept \subseteq Times
    /\ saved \subseteq Times
    /\ owed \subseteq Times
    /\ armed \in BOOLEAN
    /\ at \in Times
    /\ needs \in 0..MaxNeeds
    /\ busy \in 0..MaxBusy

\* Between settles, every time not yet served has the timer pending at it or sooner, or, when
\* it has passed, at most the least wait after now.
Covered == phase = "idle" => \A d \in owed : armed /\ at <= Max2(d, now + Least)

\* A settle's end never arms a timer that is already due: no busy loop.
NoBusyLoop == [][End /\ armed' => at' > now]_vars

=============================================================================
