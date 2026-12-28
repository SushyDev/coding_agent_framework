-------------------------------- MODULE HostQuiet --------------------------------
(***************************************************************************)
(* A pool member's quiet windows (F-621), and the operator's hold and lift *)
(* of a host (F-465, F-1003). A pool host's entry, or the workstation's as *)
(* a pool member, may declare windows of local time in which no new grant  *)
(* goes to it: the owner wants no new heavy work there then. Work already  *)
(* running there at the window's start goes on.                            *)
(*                                                                         *)
(* The operator pauses a host at any time, and takes the pause away:       *)
(*   - Hold: no new grant goes there until it is released, past a window's *)
(*     end too. It takes a running lift away.                              *)
(*   - Release: takes the hold away and, in a window, lifts that window    *)
(*     until its end, both in one write. The next window holds again.      *)
(*   - Resume: takes a running lift away, so the window holds again.       *)
(* A hold and a lift are rows, so a restart keeps both.                    *)
(*                                                                         *)
(* The window is read at the pass from the Scheduler's clock, and nothing  *)
(* cues its end: the Scheduler serves its queue only at its events (a      *)
(* request asked, a lease released, a release, its `interval:` tick). So a *)
(* request waiting only on a window is woken by the tick, and the config   *)
(* refuses a pool with a quiet window and no `interval:`. A release cues   *)
(* the queue itself, so a lift needs no tick.                              *)
(*                                                                         *)
(* Models CodingAgentFramework.Scheduler (`hold_host/4`, `release_host/3`, *)
(* `resume_quiet/3`; the grant's host filter, which drops a held host and  *)
(* a host in a window that is not lifted, for the remote members, the      *)
(* workstation member and a request that names its host alike; the serve   *)
(* at each event; the tick; the start check that refuses a quiet window    *)
(* with no `interval:`), CodingAgentFramework.Scheduler.Table (the rows of *)
(* a hold and a lift) and CodingAgentFramework.Pool.Quiet (whether a       *)
(* window holds a time and when it ends, pure functions, not modeled: a    *)
(* window is one span of time here, and its local time, its zone and its   *)
(* crossing of midnight are that module's, which its tests check).         *)
(*                                                                         *)
(* What it abstracts. Two members, remote host a and the workstation ws,   *)
(* each with room for one run. Each has two windows in a row, and its time *)
(* moves on at any step (`at`: 0 before both, 1 in the first, 2 between, 3 *)
(* in the second, 4 after). Run 1 takes any host or names one of the two;  *)
(* naming a host that is no pool member is naming one whose windows never  *)
(* come. This host's own local leases, which no hold keeps out, are not    *)
(* here. A hold that ends the work is Pool.tla's. Beats, needs, fences and *)
(* lost hosts are Pool.tla's: every member here is live and fits. Run 2    *)
(* may already run on a when the model starts, so a window that starts     *)
(* there meets running work. A queued run's deadline is any step, with no  *)
(* fairness: a request may wait as long as the model likes. A window that  *)
(* never ends can not be lifted, and is not here.                          *)
(*                                                                         *)
(* A pass is two steps: `Read` reads the clock and the rows once; `Grant`  *)
(* grants by them. Time moves on between the two. No other call or message *)
(* is handled between them, as one process does both: a hold stored before *)
(* the read is seen by the grant.                                          *)
(*                                                                         *)
(* `said` is no state of the code: it is what the operator last asked for, *)
(* and the invariants compare the rows with it.                            *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_HostQuiet_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Break

Breaks == {
    "none",
    "QuietIgnored",       \* the grant does not read the window
    "NoTick",             \* a pool with a quiet window and no `interval:` is accepted: no tick
    "EndAtStart",         \* a window's start ends the work running on its host
    "NameIgnoresHold",    \* a request that names its host is granted there though it is held
    "HoldMidPass",        \* a hold is stored between a pass's read and its grant
    "LiftIgnored",        \* the pass does not read the lift
    "LiftNoCue",          \* a release does not cue the queue
    "LiftStays",          \* a lift counts past its `until`
    "LiftCoversNext",     \* a lift's `until` is the end of the window after it
    "HoldEndsWithWindow", \* a window's end takes the hold away
    "HoldKeepsLift",      \* a hold leaves the lift's row
    "RestartForgets",     \* a lift is no row: a restart loses it
    "TwoWrites"           \* a release takes the hold away and lifts the window in two writes
}

ASSUME Break \in Breaks

Hosts == {"a", "ws"}
Runs == {1, 2}
Times == 0..4
In(t) == t \in {1, 3}

\* idle: not asked; queued; granted: holds a lease on `on[r]`, its work runs; ended: its work
\* ended and its lease was released; refused: at its deadline, or as its host is held; stopped:
\* its work was ended by a window's start (only EndAtStart).
States == {"idle", "queued", "granted", "ended", "refused", "stopped"}

VARIABLES
    rq,    \* r -> one of States
    on,    \* r -> the host its lease is on, or "none"
    names, \* the host run 1 names, or "any"
    at,    \* h -> the time, by its windows
    held,  \* h -> the operator holds it (a row)
    lift,  \* h -> the lift's row: the first time it no longer counts (`until`), 0 for no row
    cue,   \* an event since the last pass: the Scheduler serves its queue next
    pass,  \* <<>>, or <<what the open pass read: the time and the rows>>
    said   \* h -> what the operator last asked: a hold, and the window lifted (0 for none)

vars == <<rq, on, names, at, held, lift, cue, pass, said>>
rows == <<held, lift, said>>

Free(h) == \A r \in Runs : ~(rq[r] = "granted" /\ on[r] = h)
Idle == pass = <<>>

\* Whether the row of a lift, its `until`, counts at time t.
Lifted(row, t) == IF Break = "LiftStays" THEN row # 0 ELSE t < row

\* Whether h's window keeps new work out, by what the pass p read.
Quiet(h, p) == In(p.at[h]) /\ (Break = "LiftIgnored" \/ ~Lifted(p.lift[h], p.at[h]))

\* The hosts run r may take.
Named(r) == IF r = 1 /\ names # "any" THEN {names} ELSE Hosts

\* The grant's filter by what the pass p read: not held by hand, not in a window that holds; and
\* with room.
Open(r, h, p) ==
    /\ h \in Named(r)
    /\ ~p.held[h] \/ (Break = "NameIgnoresHold" /\ r = 1 /\ names # "any")
    /\ ~Quiet(h, p) \/ Break = "QuietIgnored"
    /\ Free(h)

Init ==
    /\ names \in Hosts \cup {"any"}
    /\ held \in [Hosts -> BOOLEAN]
    /\ at \in [Hosts -> Times]
    /\ lift = [h \in Hosts |-> 0]
    /\ said = [h \in Hosts |-> [hold |-> held[h], lift |-> 0]]
    /\ \/ rq = [r \in Runs |-> "idle"] /\ on = [r \in Runs |-> "none"]
       \/ rq = [r \in Runs |-> IF r = 2 THEN "granted" ELSE "idle"]
          /\ on = [r \in Runs |-> IF r = 2 THEN "a" ELSE "none"]
    /\ cue = FALSE
    /\ pass = <<>>

\* Run 1 is asked for: queued, and the queue is served at once (a cue). Run 2 is only the work
\* that may already run on a, so no other request takes the room run 1 waits for.
Ask ==
    /\ Idle
    /\ rq[1] = "idle"
    /\ rq' = [rq EXCEPT ![1] = "queued"]
    /\ cue' = TRUE
    /\ UNCHANGED <<on, names, at, rows, pass>>

\* A pass begins: it reads the clock and the rows, once.
Read ==
    /\ Idle /\ cue
    /\ cue' = FALSE
    /\ pass' = <<[at |-> at, held |-> held, lift |-> lift]>>
    /\ UNCHANGED <<rq, on, names, at, rows>>

\* The pass ends: the first queued run is granted a member open by what was read, if one is; else
\* it waits.
Grant ==
    /\ ~Idle
    /\ pass' = <<>>
    /\ IF \E r \in Runs, h \in Hosts : rq[r] = "queued" /\ Open(r, h, pass[1])
         THEN \E r \in Runs, h \in Hosts :
                /\ rq[r] = "queued" /\ Open(r, h, pass[1])
                /\ rq' = [rq EXCEPT ![r] = "granted"]
                /\ on' = [on EXCEPT ![r] = h]
         ELSE UNCHANGED <<rq, on>>
    /\ UNCHANGED <<names, at, rows, cue>>

\* A run's work ends and its lease is released, which cues the queue.
End(r) ==
    /\ Idle
    /\ rq[r] = "granted"
    /\ rq' = [rq EXCEPT ![r] = "ended"]
    /\ on' = [on EXCEPT ![r] = "none"]
    /\ cue' = TRUE
    /\ UNCHANGED <<names, at, rows, pass>>

\* A queued run's deadline comes, or it names a held host and is refused: it holds nothing.
Deadline(r) ==
    /\ Idle
    /\ rq[r] = "queued"
    /\ rq' = [rq EXCEPT ![r] = "refused"]
    /\ UNCHANGED <<on, names, at, rows, cue, pass>>

\* The operator holds h: the hold's row is written and the lift's row goes, in one write.
Hold(h) ==
    /\ Idle \/ Break = "HoldMidPass"
    /\ ~held[h]
    /\ held' = [held EXCEPT ![h] = TRUE]
    /\ lift' = IF Break = "HoldKeepsLift" THEN lift ELSE [lift EXCEPT ![h] = 0]
    /\ said' = [said EXCEPT ![h] = [hold |-> TRUE, lift |-> 0]]
    /\ UNCHANGED <<rq, on, names, at, cue, pass>>

\* The operator releases h: the hold's row goes, and in a window a lift until its end is written,
\* in one write. The queue is served.
Release(h) ==
    /\ Idle
    /\ held[h] \/ In(at[h])
    /\ held' = [held EXCEPT ![h] = FALSE]
    /\ lift' = [lift EXCEPT ![h] =
                 IF ~In(at[h]) THEN 0
                 ELSE IF Break = "TwoWrites" /\ held[h] THEN lift[h]
                 ELSE IF Break = "LiftCoversNext" THEN 4
                 ELSE at[h] + 1]
    /\ said' = [said EXCEPT ![h] =
                 [hold |-> FALSE, lift |-> IF In(at[h]) THEN at[h] ELSE 0]]
    /\ cue' = (cue \/ Break # "LiftNoCue")
    /\ UNCHANGED <<rq, on, names, at, pass>>

\* The operator sets a lifted window back.
Resume(h) ==
    /\ Idle
    /\ In(at[h]) /\ Lifted(lift[h], at[h])
    /\ lift' = [lift EXCEPT ![h] = 0]
    /\ said' = [said EXCEPT ![h].lift = 0]
    /\ UNCHANGED <<rq, on, names, at, held, cue, pass>>

\* The Scheduler ends, at any step, and starts again: the rows stay. Its queue and an open pass
\* are lost, and a requester asks again.
Restart ==
    /\ rq' = [r \in Runs |-> IF rq[r] = "queued" THEN "idle" ELSE rq[r]]
    /\ lift' = IF Break = "RestartForgets" THEN [h \in Hosts |-> 0] ELSE lift
    /\ cue' = FALSE
    /\ pass' = <<>>
    /\ UNCHANGED <<on, names, at, held, said>>

\* Time moves on for h: a window starts, or ends. Nothing is cued: no event tells the Scheduler.
\* The work on the host goes on; under EndAtStart a window's start ends it.
Move(h) ==
    /\ at[h] < 4
    /\ at' = [at EXCEPT ![h] = @ + 1]
    /\ IF Break = "EndAtStart" /\ In(at'[h])
         THEN /\ rq' = [r \in Runs |-> IF rq[r] = "granted" /\ on[r] = h THEN "stopped" ELSE rq[r]]
              /\ on' = [r \in Runs |-> IF rq[r] = "granted" /\ on[r] = h THEN "none" ELSE on[r]]
         ELSE UNCHANGED <<rq, on>>
    /\ held' = IF Break = "HoldEndsWithWindow" /\ In(at[h])
                 THEN [held EXCEPT ![h] = FALSE]
                 ELSE held
    /\ UNCHANGED <<names, lift, cue, pass, said>>

\* The `interval:` tick: the Scheduler serves its queue. NoTick has none.
Tick ==
    /\ Break # "NoTick"
    /\ Idle /\ ~cue
    /\ cue' = TRUE
    /\ UNCHANGED <<rq, on, names, at, rows, pass>>

Next ==
    \/ Ask \/ Read \/ Grant \/ Tick \/ Restart
    \/ \E r \in Runs : End(r) \/ Deadline(r)
    \/ \E h \in Hosts : Hold(h) \/ Release(h) \/ Resume(h) \/ Move(h)

\* The Scheduler serves a cue. The tick may never come: `WakeAfterLift` holds without it.
Spec == Init /\ [][Next]_vars /\ WF_vars(Read) /\ WF_vars(Grant)

\* With the `interval:`, the tick comes again and again.
SpecTick == Spec /\ WF_vars(Tick)

-----------------------------------------------------------------------------

TypeOK ==
    /\ rq \in [Runs -> States]
    /\ on \in [Runs -> Hosts \cup {"none"}]
    /\ names \in Hosts \cup {"any"}
    /\ at \in [Hosts -> Times]
    /\ held \in [Hosts -> BOOLEAN]
    /\ lift \in [Hosts -> {0, 2, 4}]
    /\ cue \in BOOLEAN
    /\ Idle \/ pass[1].at \in [Hosts -> Times]
    /\ said \in [Hosts -> [hold : BOOLEAN, lift : {0, 1, 3}]]

\* A member holds at most one run.
RoomHolds == \A h \in Hosts : \A r1, r2 \in Runs :
    rq[r1] = "granted" /\ rq[r2] = "granted" /\ on[r1] = h /\ on[r2] = h => r1 = r2

\* A lift counts only in the window the operator lifted: never past its end, and the next window
\* holds again.
LiftEnds == \A h \in Hosts : Lifted(lift[h], at[h]) => said[h].lift = at[h]

\* The window the operator lifted stays lifted until its end, through a restart too.
LiftKept == \A h \in Hosts : In(at[h]) /\ said[h].lift = at[h] => Lifted(lift[h], at[h])

\* A hold stays until it is released, through a window's end and a restart.
HoldOutlasts == \A h \in Hosts : said[h].hold => held[h]

\* A held host has no lift.
HoldTakesLift == \A h \in Hosts : held[h] => lift[h] = 0

\* No new grant goes to a host the operator holds, nor to one that was in its window when the pass
\* read the clock, unless the operator lifted that window.
NoGrantClosed ==
    [][\A r \in Runs : rq[r] # "granted" /\ rq'[r] = "granted" =>
         LET h == on'[r] IN
           /\ ~said[h].hold
           /\ In(pass[1].at[h]) => said[h].lift = pass[1].at[h]]_vars

\* A window's start ends no work: a run granted before it runs on.
WindowKeepsWork ==
    [][\A r \in Runs : rq[r] = "granted" /\ rq'[r] # "granted" => rq'[r] = "ended"]_vars

\* Run r waits though host h, which it may take, has room and is not held.
Waits(r, h) == rq[r] = "queued" /\ h \in Named(r) /\ ~said[h].hold /\ Free(h)

\* A request does not wait for ever on a host whose window is lifted: the release cues the pass
\* that grants it. No tick is needed.
WakeAfterLift ==
    \A r \in Runs, h \in Hosts :
        []<>~(Waits(r, h) /\ In(at[h]) /\ said[h].lift = at[h])

\* Nor on a host outside its windows: the tick brings the pass after a window's end.
WakeAfterWindow ==
    \A r \in Runs, h \in Hosts : []<>~(Waits(r, h) /\ ~In(at[h]))

=============================================================================
