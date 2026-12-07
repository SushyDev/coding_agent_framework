------------------------------ MODULE RunFollow ------------------------------
(***************************************************************************)
(* A run on another host followed through restarts of the framework       *)
(* (F-456, step 1 of durable waits). RemoteRun.tla checks one life of the  *)
(* framework: the stream, the lease, the copy and the fence. This spec     *)
(* checks what outlives a restart: the run's row, written before each act, *)
(* and the host's status file of each job, which the framework pulls at    *)
(* every start instead of waiting for an end pushed down a stream.         *)
(*                                                                         *)
(* Models CodingAgentFramework.Runs.Follow (the runs table, the follow at  *)
(* boot, the probe, the grace, the rerun and the deadline),                *)
(* CodingAgentFramework.Runs.Remote (the row written `queued` at the first *)
(* ask and `sent` with its job's fence before the start), Runs.Plug and    *)
(* `caf-run` (the wrapper reads its run's row by run id until it ends),    *)
(* Runs.Drain (a stop no longer ends a sent run's stream as exit 69), and  *)
(* the host's side of CodingAgentFramework.Jobs (the wrapper's status file *)
(* named by job id and fence, and the fence `mkdir` that settles a start   *)
(* sent but not landed as never run).                                      *)
(*                                                                         *)
(* Durable: the rows (`row`, `fence`, `reruns`, `told`, `dl`) and the      *)
(* host's jobs (`host`). Volatile: the follow, the pushed end, the grace   *)
(* and `up`. `Crash` resets only the volatile ones, has no fairness, and   *)
(* comes at most MaxCrashes times; `Recover` is weakly fair. The waiter's  *)
(* own steps (the wrapper asking again) get no fairness: the run ends and  *)
(* its waiter is told whether or not the wrapper still asks.               *)
(*                                                                         *)
(* A job's states on its host, per fence: "none" (nothing sent), "pending" *)
(* (the start sent, not landed), "live" (its pid runs), "ended" (its       *)
(* status file holds its exit), "fenced" (the framework took the fence:    *)
(* it never starts) and "gone" (the host lost it: no pid, no status file). *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_RunFollow_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,      \* "none", or the rule changed (see Breaks)
    Runs,       \* the runs
    Safe,       \* the runs of a kind declared safe to repeat
    MaxCrashes, \* how many times the framework may crash
    MaxTime,    \* the clock's last tick
    Bound,      \* the run kind's deadline from its first ask
    Ext,        \* how far a deadline moves when the job is read alive
    RestartBound \* how many ticks the framework may stay down

Breaks == {
    "none",
    "PushOnly",       \* the end is pushed down the stream, never written; no follow at boot
    "FollowNewJob",   \* the boot follow sends a new job beside the live one
    "RerunUnsafe",    \* a rerun of a kind not safe to repeat, or without the host's proof
    "DeadlineIsLost"  \* a passed deadline marks the run lost while its job lives
}

ASSUME Break \in Breaks /\ Safe \subseteq Runs

\* The values the configurations give the sets: one run or two, and which are safe.
One == {1}
Two == {1, 2}
None == {}

Fences == 1..2
Open == {"queued", "sent"}
Final == {"ended", "lost", "refused"}
NoRecord == {"none", "fenced", "gone"}

VARIABLES
    row,     \* r -> "none", "queued", "sent", "ended", "lost" or "refused": the run's row
    fence,   \* r -> the fence of the run's current job, 0 before any is sent
    reruns,  \* r -> how many times the run was run again
    told,    \* r -> "none", "rerun" or "end": what the waiter was told
    dl,      \* r -> the row's deadline_at
    host,    \* r -> f -> the job of fence f on its host
    up,      \* the framework runs
    follow,  \* r -> "none", "sending" (the row is sent, the start not yet) or "on"
    pushed,  \* r -> the end was pushed down the stream (PushOnly)
    miss,    \* r -> the host had no record of the job at the last probe (the grace)
    now,     \* the clock
    down,    \* how many ticks the framework has been down
    crashes  \* how many times it crashed

durable == <<row, fence, reruns, told, dl, host>>
volatile == <<up, follow, pushed, miss>>
vars == <<row, fence, reruns, told, dl, host, up, follow, pushed, miss, now, down, crashes>>

Min(a, b) == IF a < b THEN a ELSE b

\* The host proves no job of the run is live: no live pid, no start that may still land.
Proof(r) == \A f \in Fences : host[r][f] \notin {"pending", "live"}

Init ==
    /\ row = [r \in Runs |-> "none"]
    /\ fence = [r \in Runs |-> 0]
    /\ reruns = [r \in Runs |-> 0]
    /\ told = [r \in Runs |-> "none"]
    /\ dl = [r \in Runs |-> 0]
    /\ host = [r \in Runs |-> [f \in Fences |-> "none"]]
    /\ up = TRUE
    /\ follow = [r \in Runs |-> "none"]
    /\ pushed = [r \in Runs |-> FALSE]
    /\ miss = [r \in Runs |-> FALSE]
    /\ now = 0
    /\ down = 0
    /\ crashes = 0

-----------------------------------------------------------------------------

\* The first ask writes the row before anything else: queued, with its deadline.
Ask(r) ==
    /\ up
    /\ row[r] = "none"
    /\ row' = [row EXCEPT ![r] = "queued"]
    /\ dl' = [dl EXCEPT ![r] = Min(now + Bound, MaxTime)]
    /\ follow' = [follow EXCEPT ![r] = "on"]
    /\ UNCHANGED <<fence, reruns, told, host, up, pushed, miss, now, down, crashes>>

\* The wrapper asks again after a restart (F-414): its row is still queued. A waiter's step.
Reask(r) ==
    /\ up
    /\ row[r] = "queued"
    /\ follow[r] = "none"
    /\ follow' = [follow EXCEPT ![r] = "on"]
    /\ UNCHANGED <<durable, up, pushed, miss, now, down, crashes>>

\* The lease came: the row is written sent with the job's fence, before the start is sent.
Send(r) ==
    /\ up
    /\ row[r] = "queued"
    /\ follow[r] = "on"
    /\ row' = [row EXCEPT ![r] = "sent"]
    /\ fence' = [fence EXCEPT ![r] = 1]
    /\ follow' = [follow EXCEPT ![r] = "sending"]
    /\ UNCHANGED <<reruns, told, dl, host, up, pushed, miss, now, down, crashes>>

\* The start goes to the host, under the fence the row holds.
Launch(r) ==
    /\ up
    /\ follow[r] = "sending"
    /\ host' = [host EXCEPT ![r][fence[r]] = "pending"]
    /\ follow' = [follow EXCEPT ![r] = "on"]
    /\ UNCHANGED <<row, fence, reruns, told, dl, up, pushed, miss, now, down, crashes>>

\* The host's steps: a start lands, a job ends and writes its status file, or the host loses it.
Land(r, f) ==
    /\ host[r][f] = "pending"
    /\ host' = [host EXCEPT ![r][f] = "live"]
    /\ UNCHANGED <<row, fence, reruns, told, dl, volatile, now, down, crashes>>

Exit(r, f) ==
    /\ host[r][f] = "live"
    /\ host' = [host EXCEPT ![r][f] = "ended"]
    /\ UNCHANGED <<row, fence, reruns, told, dl, volatile, now, down, crashes>>

Vanish(r, f) ==
    /\ host[r][f] = "live"
    /\ host' = [host EXCEPT ![r][f] = "gone"]
    /\ UNCHANGED <<row, fence, reruns, told, dl, volatile, now, down, crashes>>

\* The host has no record of the job after the grace: run again once, when the run's kind is
\* safe to repeat and the host proves nothing of the run is live, under a new fence, the waiter
\* told; otherwise lost.
Decide(r) ==
    /\ miss' = [miss EXCEPT ![r] = FALSE]
    /\ IF reruns[r] = 0 /\ ((r \in Safe /\ Proof(r)) \/ Break = "RerunUnsafe")
         THEN /\ fence' = [fence EXCEPT ![r] = @ + 1]
              /\ reruns' = [reruns EXCEPT ![r] = @ + 1]
              /\ told' = [told EXCEPT ![r] = "rerun"]
              /\ follow' = [follow EXCEPT ![r] = "sending"]
              /\ UNCHANGED row
         ELSE /\ row' = [row EXCEPT ![r] = "lost"]
              /\ UNCHANGED <<fence, reruns, told, follow>>

\* The framework pulls the host's status of the run's current job. An end is adopted (written
\* to the row, its files fetched); a live job is followed on; a start sent but not landed is
\* settled by taking its fence; no record twice in a row (the grace) decides.
Probe(r) ==
    /\ up
    /\ follow[r] = "on"
    /\ row[r] = "sent"
    /\ ~pushed[r]
    /\ LET s == host[r][fence[r]] IN
        CASE s = "ended" ->
               /\ IF Break = "PushOnly"
                    THEN pushed' = [pushed EXCEPT ![r] = TRUE] /\ UNCHANGED row
                    ELSE row' = [row EXCEPT ![r] = "ended"] /\ UNCHANGED pushed
               /\ UNCHANGED <<fence, reruns, told, host, follow, miss>>
          [] s = "pending" /\ Break # "RerunUnsafe" ->
               /\ host' = [host EXCEPT ![r][fence[r]] = "fenced"]
               /\ UNCHANGED <<row, fence, reruns, told, follow, pushed, miss>>
          [] s \in NoRecord \/ (s = "pending" /\ Break = "RerunUnsafe") ->
               /\ IF miss[r]
                    THEN Decide(r)
                    ELSE /\ miss' = [miss EXCEPT ![r] = TRUE]
                         /\ UNCHANGED <<row, fence, reruns, told, follow>>
               /\ UNCHANGED <<host, pushed>>
          \* A live job is followed on: nothing to write.
          [] OTHER -> FALSE
    /\ UNCHANGED <<dl, up, now, down, crashes>>

\* The deadline passed: a queued row is refused, nothing sent. A sent row's host is checked: a
\* job still alive extends the deadline, and nothing else decides here (only no record does,
\* at the probe). Under DeadlineIsLost a passed deadline is taken as lost.
Sweep(r) ==
    /\ up
    /\ row[r] \in Open
    /\ now >= dl[r]
    /\ CASE row[r] = "queued" ->
              /\ row' = [row EXCEPT ![r] = "refused"]
              /\ follow' = [follow EXCEPT ![r] = "none"]
              /\ UNCHANGED dl
         [] Break = "DeadlineIsLost" ->
              /\ row' = [row EXCEPT ![r] = "lost"]
              /\ UNCHANGED <<dl, follow>>
         [] OTHER ->
              /\ dl' = [dl EXCEPT ![r] = Min(now + Ext, MaxTime + 1)]
              /\ follow' = [follow EXCEPT ![r] = IF @ = "none" THEN "on" ELSE @]
              /\ UNCHANGED row
    /\ UNCHANGED <<fence, reruns, told, host, pushed, miss, up, now, down, crashes>>

\* The framework tells the waiter the run's end: from the row, or under PushOnly from the
\* pushed end alone, which only then is written.
Tell(r) ==
    /\ up
    /\ told[r] # "end"
    /\ IF Break = "PushOnly"
         THEN /\ pushed[r]
              /\ row' = [row EXCEPT ![r] = "ended"]
         ELSE /\ row[r] \in Final
              /\ UNCHANGED row
    /\ told' = [told EXCEPT ![r] = "end"]
    /\ UNCHANGED <<fence, reruns, dl, host, volatile, now, down, crashes>>

\* The framework ends: every volatile thing is lost, the rows and the host's jobs stay.
Crash ==
    /\ up
    /\ crashes < MaxCrashes
    /\ up' = FALSE
    /\ follow' = [r \in Runs |-> "none"]
    /\ pushed' = [r \in Runs |-> FALSE]
    /\ miss' = [r \in Runs |-> FALSE]
    /\ crashes' = crashes + 1
    /\ down' = 0
    /\ UNCHANGED <<durable, now>>

\* The framework starts: before it takes a new request, it follows every sent row again. Under
\* FollowNewJob it sends a new job for the row instead; under PushOnly it follows none.
Recover ==
    /\ ~up
    /\ up' = TRUE
    /\ follow' = [r \in Runs |->
                    IF row[r] = "sent" /\ Break # "PushOnly" THEN "on" ELSE "none"]
    /\ IF Break = "FollowNewJob"
         THEN /\ fence' = [r \in Runs |-> IF row[r] = "sent" /\ fence[r] < 2 THEN fence[r] + 1
                                          ELSE fence[r]]
              /\ host' = [r \in Runs |->
                            IF row[r] = "sent" /\ fence[r] < 2
                              THEN [host[r] EXCEPT ![fence[r] + 1] = "pending"]
                              ELSE host[r]]
         ELSE UNCHANGED <<fence, host>>
    /\ UNCHANGED <<row, reruns, told, dl, pushed, miss, now, down, crashes>>

\* Time passes. While the framework runs, its timer fires at each open row's deadline, so the
\* clock waits for the sweep there; while it is down, at most RestartBound ticks pass.
Tick ==
    /\ now < MaxTime
    /\ up => \A r \in Runs : row[r] \in Open => now < dl[r]
    /\ ~up => down < RestartBound
    /\ now' = now + 1
    /\ down' = IF up THEN down ELSE down + 1
    /\ UNCHANGED <<durable, volatile, crashes>>

\* Once every run is told its end, nothing is left to do.
Done ==
    /\ \A r \in Runs : told[r] = "end"
    /\ UNCHANGED vars

Next ==
    \/ \E r \in Runs :
        \/ Ask(r) \/ Reask(r) \/ Send(r) \/ Launch(r) \/ Probe(r) \/ Sweep(r) \/ Tell(r)
        \/ \E f \in Fences : Land(r, f) \/ Exit(r, f) \/ Vanish(r, f)
    \/ Crash \/ Recover \/ Tick \/ Done

\* No fairness on Ask and Reask (the waiter's), Vanish (the host's loss) or Crash.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Recover) /\ WF_vars(Tick)
    /\ \A r \in Runs :
        /\ WF_vars(Send(r)) /\ WF_vars(Launch(r)) /\ WF_vars(Probe(r))
        /\ WF_vars(Sweep(r)) /\ WF_vars(Tell(r))
        /\ \A f \in Fences : WF_vars(Land(r, f)) /\ WF_vars(Exit(r, f))

-----------------------------------------------------------------------------

TypeOK ==
    /\ row \in [Runs -> {"none"} \cup Open \cup Final]
    /\ fence \in [Runs -> 0..2]
    /\ reruns \in [Runs -> 0..1]
    /\ told \in [Runs -> {"none", "rerun", "end"}]
    /\ dl \in [Runs -> 0..MaxTime + 1]
    /\ host \in [Runs -> [Fences -> {"none", "pending", "live", "ended", "fenced", "gone"}]]
    /\ up \in BOOLEAN
    /\ follow \in [Runs -> {"none", "sending", "on"}]
    /\ pushed \in [Runs -> BOOLEAN]
    /\ miss \in [Runs -> BOOLEAN]
    /\ now \in 0..MaxTime
    /\ down \in 0..RestartBound
    /\ crashes \in 0..MaxCrashes

\* At most one job of a run runs, or may still start, at a time.
NoSecondStart ==
    \A r \in Runs : Cardinality({f \in Fences : host[r][f] \in {"pending", "live"}}) <= 1

\* Only a run of a kind safe to repeat is ever run again.
RerunSafe == \A r \in Runs : reruns[r] > 0 => r \in Safe

\* A run is lost only once no job of it lives or may still start.
LostIsGone == \A r \in Runs : row[r] = "lost" => Proof(r)

\* The end a row holds is its current job's, read from the host.
EndIsHosts == \A r \in Runs : row[r] = "ended" => host[r][fence[r]] = "ended"

\* An open row's wait never passes its deadline by more than the restart bound.
RunBoundHolds == \A r \in Runs : row[r] \in Open => now <= dl[r] + RestartBound

\* Every queued or sent run ends, ended, lost or refused, and its waiter is told.
RunWaitEnds == \A r \in Runs : row[r] \in Open ~> (row[r] \in Final /\ told[r] = "end")

=============================================================================
