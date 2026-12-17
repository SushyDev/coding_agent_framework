------------------------------- MODULE Lander -------------------------------
(***************************************************************************)
(* A lander row's life (F-668). A landing that batches units asks the      *)
(* Scheduler with a lander id; the row the ask writes is durable and keyed *)
(* by that id. It has no deadline, is never refused `caller_gone`, and     *)
(* outlives its caller's exit and the Scheduler's restart: a lander that   *)
(* comes back attaches to it by id. One batch is one lease.                *)
(*                                                                         *)
(* Models CodingAgentFramework.Scheduler's `request/3` with `lander:`,     *)
(* `attach/2`, `cancel/2` and `release/3`; the lander rows in              *)
(* Scheduler.Table (durable: state, stamp, insert order, place 1, lease,   *)
(* grant time, members, outcome, the holder's process); the order          *)
(* Scheduler.Queue serves landers in; and the reading of the holder's      *)
(* process (Holder.Process: pid and start time). The monitors and the      *)
(* grace's clock are in memory, gone at a restart.                         *)
(*                                                                         *)
(* An ask writes a queued row with the next stamp, its holder the caller.  *)
(* Asked again while queued, it answers the existing row: its stamp stays  *)
(* (KeepsFirstAsk), and members that differ replace the stored ones        *)
(* (MembersLatest). Asked again while granted, it is refused               *)
(* `lander_busy` and its lease stays (LeaseStable). `attach` makes the     *)
(* caller the row's holder and answers the row. `cancel` ends a live row.  *)
(* `release` with the row's lease ends it with the holder's outcome, kept  *)
(* for show. A row ends only so, or at its hold's bound (NeverLost).       *)
(*                                                                         *)
(* Order (FirstAskedFirst). Landers go in the order they first asked: a    *)
(* row's stamp is its first ask's, and a bisect child's (an ask with       *)
(* `from:`, shape "Bisect") is its parent's, so the halves of a red batch  *)
(* go before the landers first asked after it. Equal stamps go in insert   *)
(* order. A row that went back to place 1 goes first.                      *)
(*                                                                         *)
(* Holder. Only a row whose holder lives is granted: a lander that is gone *)
(* is not handed a lease nobody would use, and its row keeps its place     *)
(* until a lander attaches (WaiterServed). The holder's life is read from  *)
(* its process, never from a monitor alone, so a restart that drops the    *)
(* monitors takes no lease from a live holder. A granted row whose holder  *)
(* is dead for Grace ticks goes back to place 1 (GraceOnlyDead,            *)
(* ReturnFirst, GraceBounded): its lander may come back and attach.        *)
(*                                                                         *)
(* Hold. A row holds its lease Hold ticks at most, counted from its first  *)
(* grant across a return to place 1 (HoldBounded). At the bound the lease  *)
(* is released `hold_expired` and a live holder is told (HolderTold).      *)
(*                                                                         *)
(* The heavy runs a landing passes, and the bound on that, are             *)
(* Schedule.tla's (LandingFirst, HeavyServed); here one slot serves        *)
(* landers only. Left abstract: the refusals that change nothing           *)
(* (`no_lander`, `lander_busy`, a `from` with no row), the members' bounds *)
(* and an id's bytes, the outcome `red` (as `landed`), and an ended id     *)
(* asked again.                                                            *)
(*                                                                         *)
(* Fairness: the Scheduler's steps (Grant, Expire, Return) and time        *)
(* (Tick). The grant's is strong: the Scheduler serves its queue at each   *)
(* event, so a row first in line whose lander keeps exiting and attaching  *)
(* is granted at an attach. A lander's steps and its process's exit get    *)
(* none; a restart is never fair, and MaxCrashes bounds it.                *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Lander_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Shape,       \* "Life" (two landers, members asked again) or "Bisect" (a parent, a lander, two children)
    Hold,        \* hold_ms, in ticks
    Grace,       \* hold_grace, in ticks
    MaxCrashes,  \* the most restarts in one behavior
    Break

Breaks == {
    "none",
    "CallerGoneEnds",   \* a caller's exit ends its queued row, as a request's caller_gone does
    "RowsInMemory",     \* a restart loses the rows still live
    "ReaskNewRow",      \* an ask again while queued takes a new stamp
    "KeepOldMembers",   \* an ask again keeps the members first stored
    "ReaskGrantsAgain", \* an ask again while granted gives a second lease
    "ChildAtBack",      \* a bisect child takes its own ask's stamp, not its parent's
    "GrantNoWaiter",    \* a row is granted whether its holder lives or not
    "GraceByMonitor",   \* the grace counts while the holder is not monitored, as after a restart
    "GraceAtBack",      \* a row back from its grace takes a new stamp
    "NoGrace",          \* a granted row whose holder is dead keeps its lease
    "NoHoldBound",      \* a lease is held past hold_ms
    "SilentExpiry"      \* the hold's bound releases the lease and tells nobody
}

ASSUME Break \in Breaks
ASSUME Shape \in {"Life", "Bisect"}
ASSUME Hold \in Nat \ {0} /\ Grace \in Nat \ {0} /\ Grace < Hold /\ MaxCrashes \in Nat

Ids == IF Shape = "Bisect" THEN 1..4 ELSE 1..2
\* "Bisect": 3 and 4 are the halves of 1's batch, asked with `from: 1`.
Parent(i) == IF Shape = "Bisect" /\ i \in {3, 4} THEN 1 ELSE 0
\* The members a lander may send: "Life" sends two versions.
Versions == IF Shape = "Life" THEN 0..1 ELSE 0..0
Outcome(i) == IF Shape = "Bisect" /\ i = 1 THEN "bisected" ELSE "landed"
Ends == {"canceled", "landed", "bisected", "hold_expired"}

VARIABLES
    st,       \* durable: i -> "none", "queued", "granted" or "ended"
    at,       \* durable: i -> the stamp it is ordered by
    seq,      \* durable: i -> its insert order
    front,    \* durable: i -> it went back to place 1 and is not granted since
    lease,    \* durable: i -> its lease id while granted, else 0
    leases,   \* durable: the last lease id given out
    held,     \* durable (its first grant's time): i -> the ticks it held a lease
    mem,      \* durable: i -> the members' version stored
    out,      \* durable: i -> how it ended, "none" while live
    alive,    \* the row's holder's process: i -> it lives
    mon,      \* in memory: i -> the Scheduler monitors its holder
    gone,     \* in memory: i -> the ticks a granted row's holder was dead
    told,     \* the holder's: i -> "none", "granted" (it holds lease[i]) or "expired"
    sent,     \* the lander's: i -> the members' version it last sent
    clock,    \* the stamps given out
    crashes,  \* the restarts so far
    origin,   \* ghost: i -> its first ask's stamp, its parent's for a child
    idle      \* ghost: the ticks in a row the slot was held for a dead holder since the start

vars == <<st, at, seq, front, lease, leases, held, mem, out, alive, mon, gone, told, sent, clock,
          crashes, origin, idle>>

Live(i) == st[i] \in {"queued", "granted"}
Granted == {i \in Ids : st[i] = "granted"}

\* j goes before i by the keys k: place 1 first, then the stamp, then the
\* insert order.
Ahead(j, i, k) ==
    \/ front[j] /\ ~front[i]
    \/ front[j] = front[i] /\ (k[j] < k[i] \/ (k[j] = k[i] /\ seq[j] < seq[i]))

\* A row the Scheduler may grant: queued, its holder alive.
Waits(i) == st[i] = "queued" /\ (alive[i] \/ Break = "GrantNoWaiter")
\* The grace counts while the holder is dead; under GraceByMonitor while it
\* is not monitored.
Unheld(i) == IF Break = "GraceByMonitor" THEN ~mon[i] ELSE ~alive[i]

-----------------------------------------------------------------------------

Init ==
    /\ st = [i \in Ids |-> "none"]
    /\ at = [i \in Ids |-> 0]
    /\ seq = [i \in Ids |-> 0]
    /\ front = [i \in Ids |-> FALSE]
    /\ lease = [i \in Ids |-> 0]
    /\ leases = 0
    /\ held = [i \in Ids |-> 0]
    /\ mem = [i \in Ids |-> 0]
    /\ out = [i \in Ids |-> "none"]
    /\ alive = [i \in Ids |-> FALSE]
    /\ mon = [i \in Ids |-> FALSE]
    /\ gone = [i \in Ids |-> 0]
    /\ told = [i \in Ids |-> "none"]
    /\ sent = [i \in Ids |-> 0]
    /\ clock = 0
    /\ crashes = 0
    /\ origin = [i \in Ids |-> 0]
    /\ idle = 0

\* The first ask writes the row. A child needs its parent's row, live or
\* ended (the parent's lease is released `bisected` before its halves ask).
Ask(i, v) ==
    LET p == Parent(i)
        t == clock + 1
    IN  /\ st[i] = "none"
        /\ IF p = 0 THEN TRUE ELSE st[p] # "none"
        /\ st' = [st EXCEPT ![i] = "queued"]
        /\ at' = [at EXCEPT ![i] = IF p # 0 /\ Break # "ChildAtBack" THEN at[p] ELSE t]
        /\ origin' = [origin EXCEPT ![i] = IF p # 0 THEN origin[p] ELSE t]
        /\ seq' = [seq EXCEPT ![i] = t]
        /\ clock' = t
        /\ mem' = [mem EXCEPT ![i] = v]
        /\ sent' = [sent EXCEPT ![i] = v]
        /\ alive' = [alive EXCEPT ![i] = TRUE]
        /\ mon' = [mon EXCEPT ![i] = TRUE]
        /\ UNCHANGED <<front, lease, leases, held, out, gone, told, crashes>>

\* Asked again while queued: the existing row, its members replaced.
Reask(i, v) ==
    /\ st[i] = "queued"
    /\ sent' = [sent EXCEPT ![i] = v]
    /\ mem' = [mem EXCEPT ![i] = IF Break = "KeepOldMembers" THEN @ ELSE v]
    /\ alive' = [alive EXCEPT ![i] = TRUE]
    /\ mon' = [mon EXCEPT ![i] = TRUE]
    /\ IF Break = "ReaskNewRow"
       THEN /\ clock' = clock + 1
            /\ at' = [at EXCEPT ![i] = clock + 1]
            /\ seq' = [seq EXCEPT ![i] = clock + 1]
       ELSE UNCHANGED <<clock, at, seq>>
    /\ UNCHANGED <<st, front, lease, leases, held, out, gone, told, crashes, origin>>

\* Asked again while granted: refused `lander_busy`, which changes nothing.
\* Under ReaskGrantsAgain it is handed a second lease.
ReaskBusy(i) ==
    /\ Break = "ReaskGrantsAgain"
    /\ st[i] = "granted"
    /\ leases' = leases + 1
    /\ lease' = [lease EXCEPT ![i] = leases + 1]
    /\ UNCHANGED <<st, at, seq, front, held, mem, out, alive, mon, gone, told, sent, clock, crashes,
                   origin>>

\* A lander, the same process or a new one, attaches: it is the holder now.
Attach(i) ==
    /\ Live(i)
    /\ alive' = [alive EXCEPT ![i] = TRUE]
    /\ mon' = [mon EXCEPT ![i] = TRUE]
    /\ gone' = [gone EXCEPT ![i] = 0]
    /\ told' = [told EXCEPT ![i] = IF st[i] = "granted" THEN "granted" ELSE "none"]
    /\ UNCHANGED <<st, at, seq, front, lease, leases, held, mem, out, sent, clock, crashes, origin>>

\* The holder's process ends ("Life" alone: "Bisect" checks the order). Its
\* row stays; under CallerGoneEnds a queued one ends `caller_gone`.
Exit(i) ==
    /\ Shape = "Life" /\ alive[i]
    /\ alive' = [alive EXCEPT ![i] = FALSE]
    /\ mon' = [mon EXCEPT ![i] = FALSE]
    /\ told' = [told EXCEPT ![i] = "none"]
    /\ IF Break = "CallerGoneEnds" /\ st[i] = "queued"
       THEN /\ st' = [st EXCEPT ![i] = "ended"]
            /\ out' = [out EXCEPT ![i] = "caller_gone"]
       ELSE UNCHANGED <<st, out>>
    /\ UNCHANGED <<at, seq, front, lease, leases, held, mem, gone, sent, clock, crashes, origin>>

Cancel(i) ==
    /\ Live(i)
    /\ st' = [st EXCEPT ![i] = "ended"]
    /\ out' = [out EXCEPT ![i] = "canceled"]
    /\ lease' = [lease EXCEPT ![i] = 0]
    /\ UNCHANGED <<at, seq, front, leases, held, mem, alive, mon, gone, told, sent, clock, crashes,
                   origin>>

\* The holder releases with its lease and its outcome: one batch, one lease.
Release(i) ==
    /\ st[i] = "granted" /\ alive[i] /\ told[i] = "granted"
    /\ st' = [st EXCEPT ![i] = "ended"]
    /\ out' = [out EXCEPT ![i] = Outcome(i)]
    /\ lease' = [lease EXCEPT ![i] = 0]
    /\ told' = [told EXCEPT ![i] = "none"]
    /\ UNCHANGED <<at, seq, front, leases, held, mem, alive, mon, gone, sent, clock, crashes, origin>>

\* The one slot goes to the first row that waits.
Grant(i) ==
    /\ Waits(i)
    /\ Granted = {}
    /\ \A j \in Ids \ {i} : Waits(j) => ~Ahead(j, i, at)
    /\ st' = [st EXCEPT ![i] = "granted"]
    /\ leases' = leases + 1
    /\ lease' = [lease EXCEPT ![i] = leases + 1]
    /\ front' = [front EXCEPT ![i] = FALSE]
    /\ gone' = [gone EXCEPT ![i] = 0]
    /\ told' = [told EXCEPT ![i] = IF alive[i] THEN "granted" ELSE @]
    /\ UNCHANGED <<at, seq, held, mem, out, alive, mon, sent, clock, crashes, origin>>

\* The hold's bound: the lease is released `hold_expired`, a live holder told.
Expire(i) ==
    /\ Break # "NoHoldBound"
    /\ st[i] = "granted" /\ held[i] >= Hold
    /\ st' = [st EXCEPT ![i] = "ended"]
    /\ out' = [out EXCEPT ![i] = "hold_expired"]
    /\ lease' = [lease EXCEPT ![i] = 0]
    /\ told' = [told EXCEPT ![i] = IF alive[i] /\ Break # "SilentExpiry" THEN "expired" ELSE "none"]
    /\ UNCHANGED <<at, seq, front, leases, held, mem, alive, mon, gone, sent, clock, crashes, origin>>

\* A granted row whose holder was dead for the grace goes back to place 1.
Return(i) ==
    /\ Break # "NoGrace"
    /\ st[i] = "granted" /\ Unheld(i) /\ gone[i] >= Grace
    /\ st' = [st EXCEPT ![i] = "queued"]
    /\ lease' = [lease EXCEPT ![i] = 0]
    /\ gone' = [gone EXCEPT ![i] = 0]
    /\ told' = [told EXCEPT ![i] = "none"]
    /\ IF Break = "GraceAtBack"
       THEN /\ clock' = clock + 1
            /\ at' = [at EXCEPT ![i] = clock + 1]
            /\ seq' = [seq EXCEPT ![i] = clock + 1]
            /\ UNCHANGED front
       ELSE /\ front' = [front EXCEPT ![i] = TRUE]
            /\ UNCHANGED <<clock, at, seq>>
    /\ UNCHANGED <<leases, held, mem, out, alive, mon, sent, crashes, origin>>

\* Time passes for the granted rows. A bound reached is acted on first;
\* without its step a count stops one past its bound.
Tick ==
    /\ Granted # {}
    /\ \A i \in Granted :
         /\ held[i] < Hold \/ (Break = "NoHoldBound" /\ held[i] <= Hold)
         /\ Unheld(i) => (gone[i] < Grace \/ (Break = "NoGrace" /\ gone[i] <= Grace))
    /\ held' = [i \in Ids |-> IF st[i] = "granted" THEN held[i] + 1 ELSE held[i]]
    /\ gone' = [i \in Ids |-> IF st[i] = "granted" /\ Unheld(i) THEN gone[i] + 1 ELSE gone[i]]
    /\ idle' = IF \E i \in Granted : ~alive[i] THEN idle + 1 ELSE 0
    /\ UNCHANGED <<st, at, seq, front, lease, leases, mem, out, alive, mon, told, sent, clock, crashes,
                   origin>>

\* A restart: the monitors and the grace's clock go; the rows stay. Under
\* RowsInMemory the live rows go too.
Restart ==
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ mon' = [i \in Ids |-> FALSE]
    /\ gone' = [i \in Ids |-> 0]
    /\ IF Break = "RowsInMemory"
       THEN /\ st' = [i \in Ids |-> IF Live(i) THEN "ended" ELSE st[i]]
            /\ out' = [i \in Ids |-> IF Live(i) THEN "restart" ELSE out[i]]
            /\ lease' = [i \in Ids |-> 0]
       ELSE UNCHANGED <<st, out, lease>>
    /\ UNCHANGED <<at, seq, front, leases, held, mem, alive, told, sent, clock, origin>>
    /\ idle' = 0

\* A grant to a live holder, or an attach to a granted row, holds the slot for
\* a live holder again.
GrantStep(i) == Grant(i) /\ idle' = IF alive[i] THEN 0 ELSE idle

Next ==
    \/ /\ \/ \E i \in Ids, v \in Versions : Ask(i, v) \/ Reask(i, v)
          \/ \E i \in Ids : \/ ReaskBusy(i) \/ Exit(i) \/ Cancel(i) \/ Release(i)
                            \/ Expire(i) \/ Return(i)
       /\ UNCHANGED idle
    \/ \E i \in Ids : GrantStep(i)
    \/ \E i \in Ids : Attach(i) /\ idle' = IF st[i] = "granted" THEN 0 ELSE idle
    \/ Tick
    \/ Restart

Fairness ==
    /\ \A i \in Ids : /\ SF_vars(GrantStep(i))
                     /\ WF_vars(Expire(i) /\ UNCHANGED idle)
                     /\ WF_vars(Return(i) /\ UNCHANGED idle)
    /\ WF_vars(Tick)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties *)

TypeOK ==
    /\ st \in [Ids -> {"none", "queued", "granted", "ended"}]
    /\ front \in [Ids -> BOOLEAN]
    /\ alive \in [Ids -> BOOLEAN] /\ mon \in [Ids -> BOOLEAN]
    /\ told \in [Ids -> {"none", "granted", "expired"}]
    /\ out \in [Ids -> Ends \cup {"none", "caller_gone", "restart"}]
    /\ \A i \in Ids : (st[i] = "granted") = (lease[i] > 0)

\* One slot: one lease at a time.
SlotHolds == Cardinality(Granted) <= 1

\* A row ends only by a cancel, its holder's release or its hold's bound:
\* never at its caller's exit or a restart.
NeverLost == \A i \in Ids : st[i] = "ended" => out[i] \in Ends

\* An ask again while queued keeps the row's stamp.
KeepsFirstAsk ==
    [][\A i \in Ids : st[i] = "queued" /\ st'[i] = "queued" => at'[i] = at[i] /\ seq'[i] = seq[i]]_vars

\* The stored members are the last a lander sent while the row is queued.
MembersLatest == \A i \in Ids : st[i] = "queued" => mem[i] = sent[i]

\* A granted row keeps its one lease until it ends.
LeaseStable == [][\A i \in Ids : st[i] = "granted" /\ st'[i] = "granted" => lease'[i] = lease[i]]_vars

\* A grant passes no waiting row first asked before it, a child by its
\* parent's first ask.
FirstAskedFirst ==
    [][\A i \in Ids : st[i] = "queued" /\ st'[i] = "granted" =>
         \A j \in Ids \ {i} : st[j] = "queued" /\ alive[j] => ~Ahead(j, i, origin)]_vars

\* A granted row goes back only when its holder is dead, never because its
\* monitor went with a restart.
GraceOnlyDead == [][\A i \in Ids : st[i] = "granted" /\ st'[i] = "queued" => ~alive[i]]_vars

\* A row back from its grace is at place 1: before every queued row that is not
\* there too. Two rows at place 1 go in the order they first asked.
ReturnFirst ==
    [][\A i \in Ids : st[i] = "granted" /\ st'[i] = "queued" =>
         \A j \in Ids \ {i} : st'[j] = "queued" /\ ~front'[j] => ~Ahead(j, i, origin)']_vars

\* A dead holder keeps its lease the grace at most.
GraceBounded == \A i \in Ids : gone[i] <= Grace

\* A lease waits for a dead holder the grace at most, then goes to a live one:
\* the slot is held for a dead holder Grace ticks in a row at most.
IdleBounded == idle <= Grace

\* A lease is held hold_ms at most.
HoldBounded == \A i \in Ids : st[i] = "granted" => held[i] <= Hold

\* The hold's bound tells a live holder.
HolderTold ==
    [][\A i \in Ids : st[i] = "granted" /\ out'[i] = "hold_expired" /\ alive[i] => told'[i] = "expired"]_vars

\* A row whose holder lives is granted in the end, or ends.
WaiterServed == \A i \in Ids : (st[i] = "queued" /\ alive[i]) ~> (st[i] # "queued" \/ ~alive[i])

\* The Breaks that would ask or grant for ever are cut here.
Bounded == clock <= 6 /\ leases <= 6

=============================================================================
