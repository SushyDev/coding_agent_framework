------------------------------ MODULE ShortSlot ------------------------------
(***************************************************************************)
(* One heavy slot a long run cannot take (F-438). A host's heavy slots are *)
(* counted, and Reserve of them are kept for short runs: a run whose       *)
(* expected duration is under the config's bound takes any free slot, a    *)
(* long run only while the long runs' leases hold fewer than               *)
(* Slots - Reserve. When the reserved slot is free and only long runs      *)
(* wait, it stays free: that is the rule's price.                          *)
(*                                                                         *)
(* The estimate is read when the run asks: its own declared bound, else    *)
(* the run history of its key on this host, else long (no history is      *)
(* long). A run whose actual time passes its estimate is not ended: the    *)
(* overrun is recorded (`Overrun`, the clock passing the estimate), and    *)
(* every later ask of the same key reads it as long. So a key wrongly      *)
(* taken as short holds the reserved slot at most once before its runs are *)
(* long; that one hold is the bound the liveness property names.           *)
(*                                                                         *)
(* Models CodingAgentFramework.Scheduler (the request's `key:` and         *)
(* `bound:`, its estimate at the receipt, and the grant's check of the     *)
(* long runs' hold), CodingAgentFramework.Scheduler.Short (the estimate:   *)
(* the median of the key's times, never under its newest, an overrunning   *)
(* lease counted by its time so far) and CodingAgentFramework.Scheduler.   *)
(* Table (a lease's `estimate`, `short` and `overrun`).                    *)
(*                                                                         *)
(* Alone, the spec has three slots and one reserved, and seven runs, each  *)
(* asked once: two of a key whose history is long, one of a key with no    *)
(* history (long), one short run, two of a key whose history says short    *)
(* but whose runs take long, and one more of the long key in a higher      *)
(* class (a delegate's or a landing's, above the heavy runs). A declared   *)
(* bound is one more source of the same estimate, never under the history  *)
(* (`Short.estimate/3` takes the larger), so it is left out.               *)
(*                                                                         *)
(* Classes and the hold (Schedule.tla's ClassOrder): a lower class is      *)
(* served only when no waiting higher request can be granted, and a grant  *)
(* takes no slot a waiting higher request holds. A long higher request     *)
(* holds a slot only while the long runs' share has room for it            *)
(* (`Queue.reserved/4`): otherwise it cannot take one, and holding the     *)
(* kept slot for it would starve the short runs (Break HoldLong).          *)
(*                                                                         *)
(* An overrun is read at once by the queue too: a queued run of the same   *)
(* key taken as short is long from then (the `Scheduler`'s serve          *)
(* estimates its queued short requests again before each grant).          *)
(*                                                                         *)
(* Schedule.tla checks the leases in full (rotation, restarts, deadlines,  *)
(* pressure); here there is no deadline, so a short run that waits is one  *)
(* that would be refused at its deadline in the code.                      *)
(*                                                                         *)
(* Fairness: the grant, a short run's end, and the clock passing an        *)
(* estimate. A long run's end gets none: it may hold its slot for ever,    *)
(* which stands for hours past a short run's wait.                         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_ShortSlot_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break   \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoReserve",     \* no slot is kept: a long run takes any free slot
    "LendReserved",  \* a long run takes the reserved slot while no short run waits
    "Unlearned",     \* an estimate does not read its key's overrun
    "KeepQueued",    \* a queued run keeps the estimate it got when it asked
    "HoldLong"       \* a waiting higher long request holds a slot it cannot take
}

ASSUME Break \in Breaks

Slots == 3
Reserve == IF Break = "NoReserve" THEN 0 ELSE 1
Runs == 1..7
Keys == {"full", "new", "land", "odd"}
Key == [r \in Runs |-> CASE r \in {1, 2, 7} -> "full"
                         [] r = 3 -> "new"
                         [] r = 4 -> "land"
                         [] r \in {5, 6} -> "odd"]
\* Run 7 is of a higher class than the heavy runs.
High == {7}
\* How long each run really takes: "odd" says short in its history and runs long.
Actual == [r \in Runs |-> IF Key[r] = "land" THEN "short" ELSE "long"]
\* The history each key starts with; "none" is no history.
History == [k \in Keys |-> CASE k = "full" -> "long"
                             [] k = "new" -> "none"
                             [] k \in {"land", "odd"} -> "short"]

\* idle: not asked; queued; granted: runs, holding a slot; ended: its lease was released.
States == {"idle", "queued", "granted", "ended"}

VARIABLES
    req,      \* r -> one of States
    est,      \* r -> "short" or "long", read when r asked; "none" before
    hist,     \* k -> the class of k's newest time: History, then each end's
    overran   \* r -> r's time passed its estimate (recorded on its lease)

vars == <<req, est, hist, overran>>

-----------------------------------------------------------------------------

Held == Cardinality({r \in Runs : req[r] = "granted"})
HeldLong == Cardinality({r \in Runs : req[r] = "granted" /\ est[r] = "long"})
ShortWaits == \E r \in Runs : req[r] = "queued" /\ est[r] = "short"

\* A key with a run that overran is long until a newer time says otherwise.
Overran(k) == \E r \in Runs : Key[r] = k /\ overran[r] /\ req[r] = "granted"

\* The estimate at the ask: no history is long; an overrun of its key is long.
Estimate(r) ==
    IF Overran(Key[r]) /\ Break # "Unlearned" THEN "long"
    ELSE IF hist[Key[r]] = "short" THEN "short" ELSE "long"

Init ==
    /\ req = [r \in Runs |-> "idle"]
    /\ est = [r \in Runs |-> "none"]
    /\ hist = History
    /\ overran = [r \in Runs |-> FALSE]

Ask(r) ==
    /\ req[r] = "idle"
    /\ req' = [req EXCEPT ![r] = "queued"]
    /\ est' = [est EXCEPT ![r] = Estimate(r)]
    /\ UNCHANGED <<hist, overran>>

\* The grant: a free slot, and for a long run one the long runs may take.
LongMay == HeldLong < Slots - Reserve \/ (Break = "LendReserved" /\ ~ShortWaits)

\* The slots the waiting higher requests hold from r: each that could take one. A long one
\* holds none while the long runs' share is full, unless HoldLong.
Holds(r) ==
    IF r \in High THEN 0
    ELSE Cardinality({q \in High : req[q] = "queued"
                                   /\ (est[q] = "short" \/ LongMay \/ Break = "HoldLong")})

Fits(r) ==
    /\ req[r] = "queued"
    /\ Held + Holds(r) < Slots
    /\ est[r] = "short" \/ LongMay

\* The grant: a free slot no higher request holds, and for a long run one the long runs may
\* take; a lower class only when no waiting higher request can be granted.
Grant(r) ==
    /\ Fits(r)
    /\ r \notin High => ~\E q \in High : Fits(q)
    /\ req' = [req EXCEPT ![r] = "granted"]
    /\ UNCHANGED <<est, hist, overran>>

\* The clock passes a run's estimate: the overrun is recorded, and the run goes on. A queued
\* run of its key taken as short is long from then, unless KeepQueued.
Overrun(r) ==
    /\ req[r] = "granted"
    /\ est[r] = "short" /\ Actual[r] = "long"
    /\ ~overran[r]
    /\ overran' = [overran EXCEPT ![r] = TRUE]
    /\ est' = [q \in Runs |->
                 IF Break # "KeepQueued" /\ req[q] = "queued" /\ Key[q] = Key[r]
                    /\ est[q] = "short"
                 THEN "long" ELSE est[q]]
    /\ UNCHANGED <<req, hist>>

\* The run ends; its owner's word releases the lease, and its time is its key's newest.
End(r) ==
    /\ req[r] = "granted"
    /\ req' = [req EXCEPT ![r] = "ended"]
    /\ hist' = [hist EXCEPT ![Key[r]] = Actual[r]]
    /\ UNCHANGED <<est, overran>>

\* Every run ended: nothing is left to do.
Done == \A r \in Runs : req[r] = "ended" /\ UNCHANGED vars

Next == (\E r \in Runs : Ask(r) \/ Grant(r) \/ Overrun(r) \/ End(r)) \/ Done

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A r \in Runs : WF_vars(Grant(r)) /\ WF_vars(Overrun(r))
    /\ \A r \in Runs : Actual[r] = "short" => WF_vars(End(r))

-----------------------------------------------------------------------------

TypeOK ==
    /\ req \in [Runs -> States]
    /\ est \in [Runs -> {"none", "short", "long"}]
    /\ hist \in [Keys -> {"none", "short", "long"}]
    /\ overran \in [Runs -> BOOLEAN]

CapacityHolds == Held <= Slots

\* The long runs never hold the reserved slot.
LongLeavesReserved == HeldLong <= Slots - Reserve

\* A run with no history is long.
NoHistoryIsLong == \A r \in Runs : Key[r] = "new" /\ est[r] # "none" => est[r] = "long"

\* An overrun is recorded, never ended: a run that overran still runs until its own end.
OverrunNotEnded == \A r \in Runs : overran[r] => req[r] \in {"granted", "ended"}

\* An ask while a run of its key is overrunning is long: the wrong guess is not repeated.
LearnsOverrun ==
    [][\A r \in Runs : req[r] = "idle" /\ req'[r] = "queued" /\ Overran(Key[r]) => est'[r] = "long"]_vars

\* No run waits taken as short while a run of its key is overrunning: the queue learns too,
\* so several asks of a key that queued together are not each a wrong guess.
QueuedLearns ==
    \A r \in Runs : req[r] = "queued" /\ est[r] = "short" => ~Overran(Key[r])

\* A short run that waits is granted, unless a run taken as short is overrunning in a
\* slot (the once-per-key bound above).
ShortRunsServed ==
    \A r \in Runs :
        (req[r] = "queued" /\ est[r] = "short")
            ~> (req[r] = "granted" \/ \E q \in Runs : req[q] = "granted" /\ overran[q])

=============================================================================
