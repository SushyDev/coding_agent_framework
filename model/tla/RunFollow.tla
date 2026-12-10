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
(* ask, its job named before the start is sent, and `sent` with the fence *)
(* of its lease once the job reads started), Runs.Plug and                 *)
(* `caf-run` (the wrapper reads its run's row by run id until it ends),    *)
(* Runs.Drain (a stop no longer ends a sent run's stream as exit 69), the  *)
(* cut of a sent run's stream while the framework runs (F-559: the run's   *)
(* process ends with no cancel, and the follow reads its end), the give-up *)
(* once its host is away and the wrapper's explicit cancel (F-562), and    *)
(* the host's side of CodingAgentFramework.Jobs (the wrapper's status file *)
(* named by job id and fence, and the fence `mkdir` that settles a start   *)
(* sent but not landed as never run).                                      *)
(*                                                                         *)
(* Durable: the rows (`row`, `fence`, `reruns`, `told`, `dl`), the host's  *)
(* jobs (`host`), a cancel asked (`asked`, the job row's `cancel`) and     *)
(* whether the host answers (`answers`, which no crash changes). Volatile: the follow, the pushed end, the grace,              *)
(* the stream and `up`. `Crash` resets only the volatile ones, has no fairness, and   *)
(* comes at most MaxCrashes times; `Recover` is weakly fair. The waiter's  *)
(* own steps (the wrapper asking again) get no fairness: the run ends and  *)
(* its waiter is told whether or not the wrapper still asks.               *)
(*                                                                         *)
(* A job's states on its host, per fence: "none" (nothing sent), "pending" *)
(* (the start sent, not landed), "live" (its pid runs), "ended" (its       *)
(* status file holds its exit), "fenced" (the framework took the fence:    *)
(* it never starts), "gone" (the host lost it: no pid, no status file)    *)
(* and "canceled" (the framework ended it on its host, Jobs.cancel/2).     *)
(*                                                                         *)
(* A cut (F-559) ends a sent run's stream while the framework runs: a     *)
(* write to its wrapper fails under load, or the wrapper went. The wrapper *)
(* was told `followed`, so it reads its run's row (`follow=run-<id>`)      *)
(* instead of ending. The job is not canceled: the follow reads its end    *)
(* from the row and the host's status file, as after a restart.            *)
(* RemoteRun.tla's gone step keeps the cancel for a run nobody follows;    *)
(* its Break `NoCancel` shows why that run must cancel.                    *)
(*                                                                         *)
(* The host away (F-562, the operator's decision, reversing F-296 for a    *)
(* followed run): once its log reads failed for the away bound, the        *)
(* stream gives up with no cancel. The job keeps its lease, and the follow *)
(* reads its end once the host answers again, as after a restart. Only the *)
(* wrapper's explicit cancel (`cancel=run-<id>`, a person's Ctrl-C)        *)
(* cancels a followed job.                                                 *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_RunFollow_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,      \* "none", or the rule changed (see Breaks)
    Runs,       \* the runs
    Safe,       \* the runs of a kind declared safe to repeat
    Cancelers,  \* the runs whose wrapper may ask a cancel (F-562), to keep the state count small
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
    "DeadlineIsLost", \* a passed deadline marks the run lost while its job lives
    "CutCancels",     \* a cut stream cancels its job, as for a run nobody follows
    "AwayCancels"     \* the give-up at a host away cancels the job, as F-296 did
}

ASSUME Break \in Breaks /\ Safe \subseteq Runs /\ Cancelers \subseteq Runs

\* The values the configurations give the sets: one run or two, and which are safe.
One == {1}
Two == {1, 2}
None == {}

Fences == 1..2
Open == {"queued", "sent"}
\* "canceled": the row ends `ended unknown canceled`, a job the framework ended on its host.
Final == {"ended", "lost", "refused", "unknown", "canceled"}
NoRecord == {"none", "fenced", "gone"}

VARIABLES
    row,     \* r -> "none", "queued", "sent", "ended", "lost", "refused" or "unknown"
    fence,   \* r -> the fence of the run's current job, 0 before any is named
    reruns,  \* r -> how many times the run was run again
    told,    \* r -> "none", "rerun" or "end": what the waiter was told
    asked,   \* r -> the wrapper asked to cancel the run (F-562)
    dl,      \* r -> the row's deadline_at
    host,    \* r -> f -> the job of fence f on its host
    answers, \* r -> the run's host answers a read (the host's own, never reset by a crash)
    up,      \* the framework runs
    follow,  \* r -> "none", "sending" (the job named, its start not yet sent) or "on"
    pushed,  \* r -> the end was pushed down the stream (PushOnly)
    miss,    \* r -> the host had no record of the job at the last probe (the grace)
    stream,  \* r -> a request streams the run to its wrapper
    now,     \* the clock
    down,    \* how many ticks the framework has been down
    crashes  \* how many times it crashed

durable == <<row, fence, reruns, told, dl, host, answers, asked>>
volatile == <<up, follow, pushed, miss, stream>>
vars == <<row, fence, reruns, told, dl, host, answers, asked, up, follow, pushed, miss, stream,
          now, down, crashes>>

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
    /\ answers = [r \in Runs |-> TRUE]
    /\ asked = [r \in Runs |-> FALSE]
    /\ up = TRUE
    /\ follow = [r \in Runs |-> "none"]
    /\ pushed = [r \in Runs |-> FALSE]
    /\ miss = [r \in Runs |-> FALSE]
    /\ stream = [r \in Runs |-> FALSE]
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
    /\ stream' = [stream EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<fence, reruns, told, host, answers, asked, up, pushed, miss, now, down, crashes>>

\* The wrapper asks again after a restart (F-414): its row is still queued. A waiter's step.
Reask(r) ==
    /\ up
    /\ row[r] = "queued"
    /\ follow[r] = "none"
    /\ follow' = [follow EXCEPT ![r] = "on"]
    /\ stream' = [stream EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<durable, up, pushed, miss, now, down, crashes>>

\* F-559: the stream of a sent run is cut while the framework runs (a write to its wrapper
\* fails). Its wrapper was told `followed`, so it reads the run's row from now. The run's
\* process ends with no cancel: the job runs on under its lease, and the follow, which takes
\* the run at the detach, reads its end (Probe). Under CutCancels the cut cancels the job, as
\* the gone step of a run nobody follows does (RemoteRun.tla): it is ended on its host.
Cut(r) ==
    /\ up
    /\ stream[r]
    /\ row[r] = "sent"
    /\ stream' = [stream EXCEPT ![r] = FALSE]
    /\ IF Break = "CutCancels" /\ host[r][fence[r]] \in {"pending", "live"}
         THEN host' = [host EXCEPT ![r][fence[r]] = "canceled"]
         ELSE UNCHANGED host
    /\ UNCHANGED <<row, fence, reruns, told, dl, answers, asked, up, follow, pushed, miss, now,
                   down, crashes>>

\* F-562: the host is away while a sent run streams: its log reads failed for the away bound,
\* and the stream gives up. A followed run's process ends with no cancel, as at a cut: the job
\* keeps its lease, and the follow reads its end once the host answers again (Probe), or ends
\* the row unknown at its deadline (Sweep). Under AwayCancels the give-up cancels the job, as
\* F-296 did for every run.
GiveUp(r) ==
    /\ up
    /\ stream[r]
    /\ row[r] = "sent"
    /\ ~answers[r]
    /\ stream' = [stream EXCEPT ![r] = FALSE]
    /\ IF Break = "AwayCancels" /\ host[r][fence[r]] \in {"pending", "live"}
         THEN host' = [host EXCEPT ![r][fence[r]] = "canceled"]
         ELSE UNCHANGED host
    /\ UNCHANGED <<row, fence, reruns, told, dl, answers, asked, up, follow, pushed, miss, now,
                   down, crashes>>

\* F-562: the wrapper asks to cancel its sent run (`cancel=run-<id>`, a person's Ctrl-C). The
\* cancel is written on the job's row, and the stream, if one still runs, ends with it. A job
\* that runs, or may still start, is ended on its host; the follow reads it canceled (Probe).
\* A waiter's step: no fairness. A cancel before the row is sent comes with the cut of a run
\* not read started, which cancels as RemoteRun.tla's gone step does.
Cancel(r) ==
    /\ r \in Cancelers
    /\ up
    /\ row[r] = "sent"
    /\ ~asked[r]
    /\ asked' = [asked EXCEPT ![r] = TRUE]
    /\ stream' = [stream EXCEPT ![r] = FALSE]
    /\ IF host[r][fence[r]] \in {"pending", "live"}
         THEN host' = [host EXCEPT ![r][fence[r]] = "canceled"]
         ELSE UNCHANGED host
    /\ UNCHANGED <<row, fence, reruns, told, dl, answers, up, follow, pushed, miss, now, down,
                   crashes>>

\* The lease came: the row names the job (`Runs.Follow.job/4`) before its start is sent. The
\* row stays queued: it is written sent only once the job reads started (Probe).
Send(r) ==
    /\ up
    /\ row[r] = "queued"
    /\ follow[r] = "on"
    /\ fence[r] = 0
    /\ fence' = [fence EXCEPT ![r] = 1]
    /\ follow' = [follow EXCEPT ![r] = "sending"]
    /\ UNCHANGED <<row, reruns, told, dl, host, answers, asked, up, pushed, miss, stream, now, down,
                   crashes>>

\* The start goes to the host, under the fence the row names.
Launch(r) ==
    /\ up
    /\ follow[r] = "sending"
    /\ host' = [host EXCEPT ![r][fence[r]] = "pending"]
    /\ follow' = [follow EXCEPT ![r] = "on"]
    /\ UNCHANGED <<row, fence, reruns, told, dl, answers, asked, up, pushed, miss, stream, now, down,
                   crashes>>

\* The host's steps: a start lands, a job ends and writes its status file, or the host loses it.
Land(r, f) ==
    /\ host[r][f] = "pending"
    /\ host' = [host EXCEPT ![r][f] = "live"]
    /\ UNCHANGED <<row, fence, reruns, told, dl, answers, asked, volatile, now, down, crashes>>

Exit(r, f) ==
    /\ host[r][f] = "live"
    /\ host' = [host EXCEPT ![r][f] = "ended"]
    /\ UNCHANGED <<row, fence, reruns, told, dl, answers, asked, volatile, now, down, crashes>>

Vanish(r, f) ==
    /\ host[r][f] = "live"
    /\ host' = [host EXCEPT ![r][f] = "gone"]
    /\ UNCHANGED <<row, fence, reruns, told, dl, answers, asked, volatile, now, down, crashes>>

\* The host stops answering reads, or answers again. Neither is fair: a host may never answer
\* again, and the run still ends (Sweep).
Away(r) ==
    /\ answers[r]
    /\ answers' = [answers EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<row, fence, reruns, told, dl, host, asked, volatile, now, down, crashes>>

Back(r) ==
    /\ ~answers[r]
    /\ answers' = [answers EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<row, fence, reruns, told, dl, host, asked, volatile, now, down, crashes>>

\* The host has no record of the job after the grace: run again once, when the run's kind is
\* safe to repeat and the host proves nothing of the run is live, under a new fence and with a
\* deadline of its own, the waiter told; otherwise lost.
Decide(r) ==
    /\ miss' = [miss EXCEPT ![r] = FALSE]
    /\ IF reruns[r] = 0 /\ ((r \in Safe /\ Proof(r)) \/ Break = "RerunUnsafe")
         THEN /\ fence' = [fence EXCEPT ![r] = @ + 1]
              /\ reruns' = [reruns EXCEPT ![r] = @ + 1]
              /\ told' = [told EXCEPT ![r] = "rerun"]
              /\ follow' = [follow EXCEPT ![r] = "sending"]
              /\ dl' = [dl EXCEPT ![r] = Min(now + Bound, MaxTime)]
              /\ UNCHANGED row
         ELSE /\ row' = [row EXCEPT ![r] = "lost"]
              /\ UNCHANGED <<fence, reruns, told, follow, dl>>

\* The framework pulls the host's status of the run's current job, once one is named. An end
\* is adopted (written to the row, its files fetched); a job read started makes a queued row
\* sent, with its fence; a start sent but not landed is settled by taking its fence; no record
\* twice in a row (the grace) decides for a sent row. A host that does not answer decides
\* nothing here.
Probe(r) ==
    /\ up
    /\ follow[r] = "on"
    /\ row[r] \in Open
    /\ fence[r] > 0
    /\ answers[r]
    /\ ~pushed[r]
    /\ LET s == host[r][fence[r]] IN
        CASE s = "ended" ->
               /\ IF Break = "PushOnly"
                    THEN pushed' = [pushed EXCEPT ![r] = TRUE] /\ UNCHANGED row
                    ELSE row' = [row EXCEPT ![r] = "ended"] /\ UNCHANGED pushed
               /\ UNCHANGED <<fence, reruns, told, host, follow, miss, dl>>
          \* A job the framework canceled is its run's end, `ended unknown canceled`.
          [] s = "canceled" ->
               /\ row' = [row EXCEPT ![r] = "canceled"]
               /\ UNCHANGED <<fence, reruns, told, host, follow, pushed, miss, dl>>
          [] s = "live" /\ row[r] = "queued" ->
               /\ row' = [row EXCEPT ![r] = "sent"]
               /\ UNCHANGED <<fence, reruns, told, host, follow, pushed, miss, dl>>
          [] s = "pending" /\ Break # "RerunUnsafe" ->
               /\ host' = [host EXCEPT ![r][fence[r]] = "fenced"]
               /\ UNCHANGED <<row, fence, reruns, told, follow, pushed, miss, dl>>
          \* Under RerunUnsafe a job not read as gone counts as no record: no proof is read.
          [] row[r] = "sent" /\ (s \in NoRecord \/
                                 (s \in {"pending", "live"} /\ Break = "RerunUnsafe")) ->
               /\ IF miss[r]
                    THEN Decide(r)
                    ELSE /\ miss' = [miss EXCEPT ![r] = TRUE]
                         /\ UNCHANGED <<row, fence, reruns, told, follow, dl>>
               /\ UNCHANGED <<host, pushed>>
          \* A live sent job is followed on, and a queued row with no record of its job waits
          \* for its deadline: nothing to write.
          [] OTHER -> FALSE
    /\ UNCHANGED <<answers, asked, up, stream, now, down, crashes>>

\* The deadline passed. A queued row with no job, or whose job the host reads no record of, is
\* refused. A host that does not answer ends the row unknown, so its waiter is never left with
\* no end. A sent row whose host answers moves its deadline on: a job still alive extends it,
\* and only no record decides lost, at the probe. Under DeadlineIsLost a passed deadline is
\* taken as lost.
Sweep(r) ==
    /\ up
    /\ row[r] \in Open
    /\ now >= dl[r]
    /\ CASE row[r] = "queued" /\ fence[r] = 0 ->
              /\ row' = [row EXCEPT ![r] = "refused"]
              /\ follow' = [follow EXCEPT ![r] = "none"]
              /\ UNCHANGED dl
         [] ~answers[r] ->
              /\ row' = [row EXCEPT ![r] = "unknown"]
              /\ UNCHANGED <<dl, follow>>
         [] row[r] = "queued" /\ host[r][fence[r]] \in NoRecord ->
              /\ row' = [row EXCEPT ![r] = "refused"]
              /\ follow' = [follow EXCEPT ![r] = "none"]
              /\ UNCHANGED dl
         \* A queued row whose job may run is read first (Probe).
         [] row[r] = "queued" -> FALSE
         [] Break = "DeadlineIsLost" ->
              /\ row' = [row EXCEPT ![r] = "lost"]
              /\ UNCHANGED <<dl, follow>>
         [] OTHER ->
              /\ dl' = [dl EXCEPT ![r] = Min(now + Ext, MaxTime)]
              /\ follow' = [follow EXCEPT ![r] = IF @ = "none" THEN "on" ELSE @]
              /\ UNCHANGED row
    /\ UNCHANGED <<fence, reruns, told, host, answers, asked, pushed, miss, stream, up, now, down,
                   crashes>>

\* The framework tells the waiter the run's end: from the row, or under PushOnly from the
\* pushed end alone, which only then is written. Weakly fair: a tell that fails is told again
\* at the next read of the rows.
Tell(r) ==
    /\ up
    /\ told[r] # "end"
    /\ IF Break = "PushOnly"
         THEN /\ pushed[r]
              /\ row' = [row EXCEPT ![r] = "ended"]
         ELSE /\ row[r] \in Final
              /\ UNCHANGED row
    /\ told' = [told EXCEPT ![r] = "end"]
    /\ UNCHANGED <<fence, reruns, dl, host, answers, asked, volatile, now, down, crashes>>

\* The framework ends: every volatile thing is lost, the rows and the host's jobs stay.
Crash ==
    /\ up
    /\ crashes < MaxCrashes
    /\ up' = FALSE
    /\ follow' = [r \in Runs |-> "none"]
    /\ pushed' = [r \in Runs |-> FALSE]
    /\ miss' = [r \in Runs |-> FALSE]
    /\ stream' = [r \in Runs |-> FALSE]
    /\ crashes' = crashes + 1
    /\ down' = 0
    /\ UNCHANGED <<durable, now>>

\* The framework starts: the follow takes every open row that names a job, in this one step,
\* before it answers a request; its reads of the hosts (Probe) come after, while requests are
\* answered. A new request is a new run's, and an ask again for a run with a job named starts
\* nothing (`Runs.Remote`), so no request waits on those reads. Under FollowNewJob it sends a
\* new job for a sent row instead; under PushOnly it follows none.
Recover ==
    /\ ~up
    /\ up' = TRUE
    /\ follow' = [r \in Runs |->
                    IF row[r] \in Open /\ fence[r] > 0 /\ Break # "PushOnly" THEN "on"
                    ELSE "none"]
    /\ IF Break = "FollowNewJob"
         THEN /\ fence' = [r \in Runs |-> IF row[r] = "sent" /\ fence[r] < 2 THEN fence[r] + 1
                                          ELSE fence[r]]
              /\ host' = [r \in Runs |->
                            IF row[r] = "sent" /\ fence[r] < 2
                              THEN [host[r] EXCEPT ![fence[r] + 1] = "pending"]
                              ELSE host[r]]
         ELSE UNCHANGED <<fence, host>>
    /\ UNCHANGED <<row, reruns, told, dl, answers, asked, pushed, miss, stream, now, down, crashes>>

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
        \/ Cut(r) \/ GiveUp(r) \/ Cancel(r) \/ Away(r) \/ Back(r)
        \/ \E f \in Fences : Land(r, f) \/ Exit(r, f) \/ Vanish(r, f)
    \/ Crash \/ Recover \/ Tick \/ Done

\* No fairness on Ask, Reask and Cancel (the waiter's), Cut, GiveUp, Vanish, Away and Back
\* (the host's), or Crash.
\* Probe and Sweep are strongly fair: a host may stop answering and answer again any number
\* of times, and the follow reads it again at each interval, so one that answers again and
\* again is read answering.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Recover) /\ WF_vars(Tick)
    /\ \A r \in Runs :
        /\ WF_vars(Send(r)) /\ WF_vars(Launch(r)) /\ WF_vars(Tell(r))
        /\ SF_vars(Probe(r)) /\ SF_vars(Sweep(r))
        /\ \A f \in Fences : WF_vars(Land(r, f)) /\ WF_vars(Exit(r, f))

-----------------------------------------------------------------------------

TypeOK ==
    /\ row \in [Runs -> {"none"} \cup Open \cup Final]
    /\ fence \in [Runs -> 0..2]
    /\ reruns \in [Runs -> 0..1]
    /\ told \in [Runs -> {"none", "rerun", "end"}]
    /\ dl \in [Runs -> 0..MaxTime]
    /\ host \in [Runs -> [Fences -> {"none", "pending", "live", "ended", "fenced", "gone",
                                        "canceled"}]]
    /\ answers \in [Runs -> BOOLEAN]
    /\ asked \in [Runs -> BOOLEAN]
    /\ up \in BOOLEAN
    /\ follow \in [Runs -> {"none", "sending", "on"}]
    /\ pushed \in [Runs -> BOOLEAN]
    /\ miss \in [Runs -> BOOLEAN]
    /\ stream \in [Runs -> BOOLEAN]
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

\* F-559, F-562: a followed job is canceled only by its wrapper's explicit cancel, never by a
\* cut or a host away: no job is ended on its host unless its run's cancel was asked.
CancelOnlyAsked == \A r \in Runs : \A f \in Fences : host[r][f] = "canceled" => asked[r]

\* Every run that ends canceled had its cancel asked.
CanceledWasAsked == \A r \in Runs : row[r] = "canceled" => asked[r]

\* An open row's wait never passes its deadline by more than the restart bound.
RunBoundHolds == \A r \in Runs : row[r] \in Open => now <= dl[r] + RestartBound

\* Every queued or sent run ends, ended, lost, refused or unknown, and its waiter is told.
RunWaitEnds == \A r \in Runs : row[r] \in Open ~> (row[r] \in Final /\ told[r] = "end")

=============================================================================
