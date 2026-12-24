------------------------------ MODULE OneWake ------------------------------
(***************************************************************************)
(* A part's one wake (F-860b). A part's rows need a settle at a time: a   *)
(* bound from a start, a retry, a row's deadline. The bug: each such time *)
(* armed a timer of its own and kept no reference, so a working delegate *)
(* armed one per write it was read at, and the part settled nearly       *)
(* without a pause. Now the part keeps each time in its memory under one *)
(* key per row, and one timer for the soonest.                            *)
(*                                                                         *)
(* A row's need is what the store and the row hold: a settle that walks  *)
(* the row to its end reads it again and puts the row's time again under *)
(* its key, whether or not the time is new. A row's new time replaces its *)
(* old one. A settle serves a row's need when it walks the row and the   *)
(* time is not after its start; the row then needs nothing, or a later   *)
(* time. Serving is at a settle's end: a settle a busy store skips serves *)
(* nothing, and its revert puts the memory back as at its start.          *)
(*                                                                         *)
(* The settle's end arms the one timer at the soonest time kept, at least *)
(* `Least` from now, and replaces the old timer; with nothing kept it    *)
(* arms none. A settle that did not walk every row (a row its steps      *)
(* passed over, a finished one the shared budget left) keeps the others' *)
(* times as they were and keeps `again`, the least wait. `again` is      *)
(* memory only: no row holds it. Any settle that ends answers it, so a  *)
(* settle clears it at its start and sets it again when it needs one;    *)
(* it is never dropped by comparing clocks. A step outside a settle (a    *)
(* call, a cast) keeps a time and moves the timer sooner, never later.   *)
(* In the code a row with a call under way is left out of the timer, so  *)
(* its past time brings no least wait while the call runs; the call's    *)
(* answer keeps `again` (`Again` here), which brings the settle that     *)
(* walks the row again. A notice not answered at its bound is a need not *)
(* served: the settle that tried it keeps `again`. One refused keeps its *)
(* next try under its row's key, a rest later (`Need` here).             *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Delegates      its one `:deadline` timer and the times kept under    *)
(*                  its rows' keys (idle and stall bounds, the open bound, *)
(*                  a quiet end's bound and retry, a rest, a waiting or   *)
(*                  calling row's deadline) and under `:again`; a step    *)
(*                  outside a settle that keeps one;                       *)
(*   Store.Skip     tick/3, a busy store's skip of a settle, and steps/3, *)
(*                  a walk that stops before its last row.                *)
(*                                                                         *)
(* Left abstract: time as whole ticks. The code computes times on the     *)
(* app's clock and arms the timer in the process's own, so the timer may *)
(* fire before or after the time: `Fire` may come whenever the timer is  *)
(* armed, and a wake before the time finds it kept again, at the cost of *)
(* one least wait. The settle's work, as the needs it serves and sets.   *)
(* Assumed: the timer fires by its time on the app's clock. A clock that *)
(* jumps forward breaks that for a timer armed before the jump; the code *)
(* upholds it by keeping a pending timer only while its wait is within   *)
(* its time on the app's clock now, and arming it again when not.        *)
(*                                                                         *)
(* Breaks, each breaking Covered: "NotRekept" (a settle that walks a row  *)
(* puts its time only when it is new to the settle's memory, as a check  *)
(* of `start != since` does), "PartialForgets" (a settle that did not    *)
(* walk every row keeps no `again`), and "BusyForgets" (a skipped settle *)
(* arms the timer from its reverted memory alone, without the least      *)
(* wait).                                                                  *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Rows,        \* the rows' keys
    MaxTime,     \* the last tick
    Least,       \* the least wait of a timer a settle arms, > 0
    MaxNeeds,    \* the times set in all
    MaxBusy,     \* the skipped settles in all
    MaxPartial,  \* the settles that do not walk every row, in all
    Break        \* "none", or the bug checked

ASSUME Least > 0

\* 0 is no time: every time set is after now, so it is 1 or more.
Times == 0..(MaxTime + Least)
Keys == Rows \cup {"again"}

VARIABLES
    now,        \* the clock
    phase,      \* "idle", or "settle" while one runs
    t0,         \* the running settle's start
    need,       \* what each row holds: the time it needs a settle at, or 0
    kept,       \* the part's memory: a time under each key, or 0
    saved,      \* `kept` at the running settle's start, for a busy store's revert
    againOwed,  \* ghost: a step outside a settle kept `again`, and no settle has ended since
    againAt,    \* ghost: that time
    armed,      \* the one timer is pending
    at,         \* its time
    needs,      \* the times set in all
    busy,       \* the skipped settles in all
    partial     \* the settles that did not walk every row, in all

vars == <<now, phase, t0, need, kept, saved, againOwed, againAt, armed, at, needs, busy,
          partial>>

Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Max2(a, b) == IF a >= b THEN a ELSE b
Set(m) == {m[k] : k \in Keys} \ {0}

\* The one timer from a memory: none when it keeps nothing.
Arm(m) ==
    /\ armed' = (Set(m) # {})
    /\ at' = IF Set(m) # {} THEN Max2(Min(Set(m)), now + Least) ELSE 0

\* A step outside a settle keeps `d` under key `k`: the timer moves sooner, never later.
Sooner(d) ==
    /\ armed' = TRUE
    /\ at' = IF armed THEN Min({at, d}) ELSE d

-----------------------------------------------------------------------------

Init ==
    /\ now = 0
    /\ phase = "idle"
    /\ t0 = 0
    /\ need = [r \in Rows |-> 0]
    /\ kept = [k \in Keys |-> 0]
    /\ saved = [k \in Keys |-> 0]
    /\ againOwed = FALSE
    /\ againAt = 0
    /\ armed = FALSE
    /\ at = 0
    /\ needs = 0
    /\ busy = 0
    /\ partial = 0

Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<phase, t0, need, kept, saved, againOwed, againAt, armed, at, needs, busy,
                   partial>>

\* Row `r` comes to need a settle at `d`, replacing its old time: in a settle's step, or in a
\* step outside one. Either keeps it under the row's key and moves the timer sooner.
Need(r, d) ==
    /\ needs < MaxNeeds
    /\ d > now
    /\ needs' = needs + 1
    /\ need' = [need EXCEPT ![r] = d]
    /\ kept' = [kept EXCEPT ![r] = d]
    /\ Sooner(d)
    /\ UNCHANGED <<now, phase, t0, saved, againOwed, againAt, busy, partial>>

\* A step outside a settle that left something for the next one keeps `again`.
Again ==
    /\ phase = "idle"
    /\ needs < MaxNeeds
    /\ needs' = needs + 1
    /\ kept' = [kept EXCEPT !["again"] = now + Least]
    /\ againOwed' = TRUE
    /\ againAt' = now + Least
    /\ Sooner(now + Least)
    /\ UNCHANGED <<now, phase, t0, need, saved, busy, partial>>

\* A settle starts, on the timer or on a cue. It clears `again`, which it answers.
Begin ==
    /\ phase = "idle"
    /\ phase' = "settle"
    /\ t0' = now
    /\ saved' = kept
    /\ kept' = [kept EXCEPT !["again"] = 0]
    /\ UNCHANGED <<now, need, againOwed, againAt, needs, busy, partial>>

Fire ==
    /\ armed
    /\ armed' = FALSE
    /\ Begin
    /\ UNCHANGED at

Cue ==
    /\ Begin
    /\ UNCHANGED <<armed, at>>

\* The settle ends, having walked the rows `w` to their end. It serves each walked row's need
\* that is not after its start, and puts each walked row's time again under its key. A settle
\* that did not walk every row keeps the others as they were, and `again`.
End(w) ==
    /\ phase = "settle"
    /\ w = Rows \/ partial < MaxPartial
    /\ partial' = IF w = Rows THEN partial ELSE partial + 1
    /\ LET served == [r \in Rows |-> IF r \in w /\ need[r] # 0 /\ need[r] <= t0
                                       THEN 0 ELSE need[r]]
           put(r) == IF Break = "NotRekept" /\ served[r] = saved[r] THEN 0 ELSE served[r]
           again == IF w # Rows /\ Break # "PartialForgets" THEN now + Least ELSE kept["again"]
           m == [k \in Keys |-> IF k = "again" THEN again
                                ELSE IF k \in w THEN put(k) ELSE kept[k]]
       IN /\ need' = served
          /\ kept' = m
          /\ Arm(m)
    /\ phase' = "idle"
    /\ againOwed' = FALSE
    /\ UNCHANGED <<now, t0, saved, againAt, needs, busy>>

\* A busy store skips the settle: it serves nothing, its memory is as at its start, and the
\* least wait is armed.
Skipped ==
    /\ phase = "settle"
    /\ busy < MaxBusy
    /\ busy' = busy + 1
    /\ kept' = saved
    /\ IF Break = "BusyForgets"
          THEN Arm(saved)
          ELSE /\ armed' = TRUE
               /\ at' = now + Least
    /\ phase' = "idle"
    /\ UNCHANGED <<now, t0, need, saved, againOwed, againAt, needs, partial>>

Next ==
    \/ Tick
    \/ \E r \in Rows, d \in 1..MaxTime : Need(r, d)
    \/ Again
    \/ Fire
    \/ Cue
    \/ \E w \in SUBSET Rows : End(w)
    \/ Skipped

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ now \in 0..MaxTime
    /\ phase \in {"idle", "settle"}
    /\ t0 \in 0..MaxTime
    /\ need \in [Rows -> 0..MaxTime]
    /\ kept \in [Keys -> Times]
    /\ saved \in [Keys -> Times]
    /\ againOwed \in BOOLEAN
    /\ againAt \in Times
    /\ armed \in BOOLEAN
    /\ at \in Times
    /\ needs \in 0..MaxNeeds
    /\ busy \in 0..MaxBusy
    /\ partial \in 0..MaxPartial

\* Between settles, every row's need, and an `again` a step outside a settle kept, has the timer
\* pending at its time or sooner, or, once that has passed, at most the least wait after now.
Covered ==
    phase = "idle" =>
        /\ \A r \in Rows : need[r] # 0 => armed /\ at <= Max2(need[r], now + Least)
        /\ againOwed => armed /\ at <= Max2(againAt, now + Least)

\* With no row needing anything and no `again`, no timer is left pending after a settle.
NoIdleTimer == [][(\E w \in SUBSET Rows : End(w)) /\ Set(kept') = {} => ~armed']_vars

\* A settle's end never arms a timer already due: no busy loop.
NoBusyLoop == [][(\E w \in SUBSET Rows : End(w)) /\ armed' => at' > now]_vars

=============================================================================
