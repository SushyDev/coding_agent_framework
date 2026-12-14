-------------------------------- MODULE HostQuiet --------------------------------
(***************************************************************************)
(* A pool member's quiet window (F-621). A pool host's entry, or the       *)
(* workstation's as a pool member, may declare windows of local time in   *)
(* which no new pool grant goes to it: the owner wants no new heavy work  *)
(* there then. Work already running there at the window's start goes on.  *)
(* The window is read at the grant from the Scheduler's clock, and         *)
(* nothing cues the window's end: the Scheduler serves its queue only at   *)
(* its events (a request asked, a lease released, a release of a hold, its *)
(* `interval:` tick). So a request waiting only on a window is woken by    *)
(* the tick, and the config refuses a pool with a quiet window and no      *)
(* `interval:`.                                                            *)
(*                                                                         *)
(* Models CodingAgentFramework.Scheduler (the grant's host filter, which   *)
(* drops a host the operator holds and a host whose window holds the      *)
(* clock, the remote members and the workstation member alike; the serve  *)
(* at each event; the tick; the start check that refuses a quiet window   *)
(* with no `interval:`) and CodingAgentFramework.Pool.Quiet (whether a     *)
(* window holds a time, a pure function, not modeled: a window is one      *)
(* span of time here, and its local time, its zone and its crossing of    *)
(* midnight are that function's, which its tests check).                   *)
(*                                                                         *)
(* What it abstracts. Two members, remote host a and the workstation ws,   *)
(* each with room for one run, and each with one window that comes, holds *)
(* and passes (`win`: before, in, after) at any step, as time does. Host a *)
(* may be held by the operator from the start (Pool.tla's `Hold` models    *)
(* holding and releasing; here the hold only joins the same filter). The  *)
(* workstation is never held by hand (F-624). Beats, needs, fences and     *)
(* lost hosts are Pool.tla's: every member here is live and fits.          *)
(* Run 2 may already run on a when the model starts, so a window that      *)
(* starts there meets running work. A queued run's deadline is any step,   *)
(* with no fairness: a request may wait as long as the model likes.        *)
(*                                                                         *)
(* The serve is a step of its own, `Serve`, enabled by a cue (`cue`) that  *)
(* each event sets and the serve clears: one serve reads the clock and the *)
(* filter once, and grants the queued run a member that is open, if any.  *)
(* The tick sets the cue at any step and is fair; a window's end sets      *)
(* none.                                                                   *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_HostQuiet_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Break

Breaks == {
    "none",
    "QuietIgnored", \* the grant does not read the window
    "NoTick",       \* a pool with a quiet window and no `interval:` is accepted: no tick
    "EndAtStart"    \* a window's start ends the work running on its host
}

ASSUME Break \in Breaks

Hosts == {"a", "ws"}
Runs == {1, 2}
Phases == {"before", "in", "after"}

\* idle: not asked; queued; granted: holds a lease on `on[r]`, its work runs; ended: its work
\* ended and its lease was released; refused: at its deadline; stopped: its work was ended by
\* a window's start (only EndAtStart).
States == {"idle", "queued", "granted", "ended", "refused", "stopped"}

VARIABLES
    rq,    \* r -> one of States
    on,    \* r -> the host its lease is on, or "none"
    win,   \* h -> where its window is: before, in or after
    held,  \* h -> the operator holds it (a row), fixed from the start
    cue    \* an event since the last serve: the Scheduler serves its queue next

vars == <<rq, on, win, held, cue>>

Free(h) == \A r \in Runs : ~(rq[r] = "granted" /\ on[r] = h)

\* The grant's filter: not held by hand, not in its window, with room.
Open(h) ==
    /\ ~held[h]
    /\ win[h] # "in" \/ Break = "QuietIgnored"
    /\ Free(h)

Init ==
    /\ held \in [Hosts -> BOOLEAN] /\ ~held["ws"]
    /\ win \in [Hosts -> Phases]
    /\ \/ rq = [r \in Runs |-> "idle"] /\ on = [r \in Runs |-> "none"]
       \/ rq = [r \in Runs |-> IF r = 2 THEN "granted" ELSE "idle"]
          /\ on = [r \in Runs |-> IF r = 2 THEN "a" ELSE "none"]
    /\ cue = FALSE

\* Run 1 is asked for: queued, and the queue is served at once (a cue). Run 2 is only the work
\* that may already run on a, so no other request takes the room run 1 waits for.
Ask(r) ==
    /\ r = 1
    /\ rq[r] = "idle"
    /\ rq' = [rq EXCEPT ![r] = "queued"]
    /\ cue' = TRUE
    /\ UNCHANGED <<on, win, held>>

\* The serve: the first queued run is granted an open member, if one is; else it waits.
Serve ==
    /\ cue
    /\ cue' = FALSE
    /\ IF \E r \in Runs, h \in Hosts : rq[r] = "queued" /\ Open(h)
         THEN \E r \in Runs, h \in Hosts :
                /\ rq[r] = "queued" /\ Open(h)
                /\ rq' = [rq EXCEPT ![r] = "granted"]
                /\ on' = [on EXCEPT ![r] = h]
         ELSE UNCHANGED <<rq, on>>
    /\ UNCHANGED <<win, held>>

\* A run's work ends and its lease is released, which cues the queue.
End(r) ==
    /\ rq[r] = "granted"
    /\ rq' = [rq EXCEPT ![r] = "ended"]
    /\ on' = [on EXCEPT ![r] = "none"]
    /\ cue' = TRUE
    /\ UNCHANGED <<win, held>>

\* A queued run's deadline comes: refused, holding nothing.
Deadline(r) ==
    /\ rq[r] = "queued"
    /\ rq' = [rq EXCEPT ![r] = "refused"]
    /\ UNCHANGED <<on, win, held, cue>>

\* A window starts. Nothing is cued, and the work on its host goes on; under EndAtStart it is
\* ended.
Start(h) ==
    /\ win[h] = "before"
    /\ win' = [win EXCEPT ![h] = "in"]
    /\ IF Break = "EndAtStart"
         THEN /\ rq' = [r \in Runs |-> IF rq[r] = "granted" /\ on[r] = h THEN "stopped" ELSE rq[r]]
              /\ on' = [r \in Runs |-> IF rq[r] = "granted" /\ on[r] = h THEN "none" ELSE on[r]]
         ELSE UNCHANGED <<rq, on>>
    /\ UNCHANGED <<held, cue>>

\* A window passes. Nothing is cued: no event tells the Scheduler.
Pass(h) ==
    /\ win[h] = "in"
    /\ win' = [win EXCEPT ![h] = "after"]
    /\ UNCHANGED <<rq, on, held, cue>>

\* The `interval:` tick: the Scheduler serves its queue. NoTick has none.
Tick ==
    /\ Break # "NoTick"
    /\ ~cue
    /\ cue' = TRUE
    /\ UNCHANGED <<rq, on, win, held>>

Next ==
    \/ \E r \in Runs : Ask(r) \/ End(r) \/ Deadline(r)
    \/ Serve \/ Tick
    \/ \E h \in Hosts : Start(h) \/ Pass(h)

Spec == Init /\ [][Next]_vars /\ WF_vars(Serve) /\ WF_vars(Tick)

-----------------------------------------------------------------------------

TypeOK ==
    /\ rq \in [Runs -> States]
    /\ on \in [Runs -> Hosts \cup {"none"}]
    /\ win \in [Hosts -> Phases]
    /\ held \in [Hosts -> BOOLEAN]
    /\ cue \in BOOLEAN

\* A member holds at most one run.
RoomHolds == \A h \in Hosts : \A r1, r2 \in Runs :
    rq[r1] = "granted" /\ rq[r2] = "granted" /\ on[r1] = h /\ on[r2] = h => r1 = r2

\* No new grant goes to a member the operator holds or whose window holds the clock.
NoGrantClosed ==
    [][\A r \in Runs : rq[r] # "granted" /\ rq'[r] = "granted" =>
         ~held[on'[r]] /\ win[on'[r]] # "in"]_vars

\* A window's start ends no work: a run granted before it runs on.
WindowKeepsWork ==
    [][\A r \in Runs : rq[r] = "granted" /\ rq'[r] # "granted" => rq'[r] = "ended"]_vars

\* A request waiting only on a window, with a member whose window has passed and which is
\* neither held nor full, is answered: granted at the first serve after it, which the tick
\* brings, unless its deadline comes first.
WakeAfterWindow ==
    \A r \in Runs :
        (rq[r] = "queued" /\ \E h \in Hosts : win[h] = "after" /\ ~held[h] /\ Free(h))
            ~> rq[r] \in {"granted", "refused"}

=============================================================================
