----------------------------- MODULE RemotePlace -----------------------------
(***************************************************************************)
(* Where a heavy run goes, in two shapes.                                  *)
(*                                                                         *)
(* Placement after a pool grant (F-373, `PoolSpec`), as Pool.tla has it.   *)
(* The run of an entry with `pool: true` is asked for with its needs; the  *)
(* grant names a pool host whose beat is fresh, and the run's copy and job *)
(* go there under that lease. A placement the host refuses (away at the    *)
(* placement's find, nothing sent) releases the lease and marks the host   *)
(* away to the grant until its next beat (F-394), and the run waits        *)
(* in the queue again while its caller waits (F-366 new-5: decided). A     *)
(* host whose beat expires has every lease there marked lost, sent or not, *)
(* as the code marks them (F-370 new-2); the run is granted again only     *)
(* once its job's row reads sent and the lease is lost, and the job sent   *)
(* there runs on, its end the row's own, never the run's (F-371). The      *)
(* caller's deadline refuses a run still queued.                           *)
(*                                                                         *)
(* A stage after the grant may fail on a host that answers (F-629): the    *)
(* copy's sync, its setup steps, or the start's own steps before anything  *)
(* is sent. The lease is released and the run ends refused. Every granted  *)
(* job either runs its command on that host or its run's stream names the  *)
(* stage that ended it, with that stage's output (`StatedEnd`).            *)
(*                                                                         *)
(* Hosts in order (F-304, `Spec`), until F-376 removes them. The entry     *)
(* `host: ["r1", "r2", "ws"]` names two other hosts and then the           *)
(* workstation. The plug reads what `Hosts` keeps of each host (no ssh)    *)
(* and takes the first one it does not hold away; the workstation is never *)
(* away. The run's placement on that host finds the host over ssh; a       *)
(* placement that answers away before anything was sent falls back to the *)
(* next host the plug does not hold away, once. A job that was sent is     *)
(* never moved: its end is its host's, or unknown.                         *)
(*                                                                         *)
(* An operator holds any host (F-624): a remote host, the workstation, a   *)
(* pool host. No new placement goes to a held host (`NoPlaceOnHeld`): the *)
(* order's choice and its fallback read the holds and pass a held host     *)
(* over, the workstation too, and the pool's grant passes over a held      *)
(* member, the workstation among them. F-304's rule stays for a host only  *)
(* away: with every host not held kept away, the first not held is placed. *)
(* A held host is never placed, and with every host held the run is        *)
(* refused `held` (`HeldOnlyWhenAllHeld`). A hold that comes after the     *)
(* choice keeps that run where it was placed, as a hold keeps work already *)
(* granted. In the pool shape the workstation is a member beside the two   *)
(* other hosts: its grant runs the run in the wrapper's own worktree, with *)
(* nothing placed or sent (Pool.tla's `GrantWs`).                         *)
(*                                                                         *)
(* A light run (F-894, `Lights <- WithLight`) asks the pool as any other,   *)
(* and never waits for it: with no member that takes it now, its wrapper   *)
(* runs it here, in its own worktree and under no lease (`Here`). It does  *)
(* so only while no job of the run was sent (`HereAlone`, Break            *)
(* `HereAfterLost`): past a lost lease its end is unknown. It is never      *)
(* refused for want of room (`LightStays`, Break `LightWaits`), and never  *)
(* runs here while a member takes it (`HereOnlyWhenNone`, Break            *)
(* `HereAnyway`).                                                          *)
(*                                                                         *)
(* A start that never ran asks again (F-1015, `PoolFence`). The start's    *)
(* reply did not come in time, and the read of the host took the job's     *)
(* fence: that job never runs, so its lease goes back and the run waits in *)
(* the queue again. Without the fence nothing is known, and the run stays  *)
(* with its job, on a host that answers and on one that does not           *)
(* (`MovedOnlyWhenLost`, Break `AgainUnfenced`: the command runs twice).   *)
(* The host is marked away as after a refused placement, so it takes the   *)
(* run at most once per beat (`OncePerBeat`, Break `FencedUnmarked`). The  *)
(* new ask carries the time of the run's first ask (`KeepsTime`, Break     *)
(* `FencedAsksNew`); Schedule.tla orders the queue by that time. The run's *)
(* wait still ends it (`Deadline`, `RunEnds`).                             *)
(*                                                                         *)
(* Models CodingAgentFramework.Runs.Plug (the choice over the entry's      *)
(* hosts, read from `Hosts.held/2` and the holds from                      *)
(* `Scheduler.held_hosts/2`, and the one fallback; the pool ask and        *)
(* the ask again after a refused placement or a lost lease),               *)
(* CodingAgentFramework.Runs.Remote (a fallback only on a placement        *)
(* refused `host_away` with no job row; a re-grant only on a lost lease    *)
(* whose job's row reads sent), CodingAgentFramework.Hosts (what it keeps, *)
(* found again at a placement or once its retry is due; the beat),         *)
(* CodingAgentFramework.Scheduler (the pool grant, the lost mark, and       *)
(* `hold_host/4` for every host it leases for) and                         *)
(* CodingAgentFramework.Jobs (the placement before the row and the lease,  *)
(* or after the pool grant; the start settled by its reply or by the       *)
(* fence; the stage's refusal kept on the row) and                         *)
(* CodingAgentFramework.Copies.Setup (a step's outcome, read whole).       *)
(*                                                                         *)
(* One run alone: other work on the hosts is the environment, which finds  *)
(* a host and keeps the answer at any time. RemoteRun.tla checks the       *)
(* stream, the slot and the fenced end once a job runs, a host that never  *)
(* comes back included; Pool.tla the grant's room, needs and veto;         *)
(* HostSlots.tla the slots per host; Host.tla the placement's find. In the *)
(* order shape the lease is granted or expires; the workstation is last,   *)
(* so while it is not held one host is always eligible; with it held and   *)
(* each other host kept away, the first not held is placed, as F-296       *)
(* places an entry of other hosts alone. In the pool shape the two other   *)
(* hosts are the pool, a run's old job holds its host's copy until its end *)
(* is read (one job per copy), so a grant goes only to a host where the    *)
(* run holds no lease (the Scheduler reads the run's and its copy's,       *)
(* F-399, F-400; another run of the copy is Pool.tla's), and at most       *)
(* `MaxGrants` grants are given.                                           *)
(*                                                                         *)
(* Fairness: a find answers, a sent start lands or is fenced, a job ends,  *)
(* a host comes back, a lease is granted or expires; in the pool shape a   *)
(* queued run is granted or refused at its deadline, and a placement is    *)
(* sent or refused. Going away and beats get none.                         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_RemotePlace_<value>.cfg that TLC must fail.                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Break   \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "AskNextEarly",  \* the plug gives a slow placement up and asks the next host while it runs
    "LeaseFirst",    \* the slot is asked before the placement, and kept when it falls back
    "CutAsAway",     \* a start whose reply the host's going away cut is taken as not sent
    "MoveOnAway",    \* a job whose host went away mid-run is started on the next host
    "OwnFenceTaken", \* a fence read again after a cut answer is taken as the wrapper's (F-922)
    \* The pool shape:
    "PlaceKeepsLease",  \* a placement refused after the grant keeps its lease
    "RegrantUnsent",    \* a lost lease is granted again without reading whether its job was sent
    "RegrantEarly",     \* a run whose host is away, its lease not lost, is granted again
    "SilentStage",      \* a stage that fails after the grant ends the run without naming itself
    "AgainUnfenced",    \* a start not settled is asked again with no fence taken (F-1015)
    "FencedUnmarked",   \* a fenced start does not mark its host away to the grant
    "FencedAsksNew",    \* a run asked again after a fenced start is queued as one just asked
    \* Holds (F-624):
    "HoldIgnored",      \* the plug's choice and fallback do not read the holds
    "WsHoldIgnored",    \* the pool's grant on the workstation member does not read its hold
    \* A light run (F-894):
    "HereAfterLost",    \* it runs here though a job of it was sent to a host now lost
    "LightWaits",       \* it waits in the queue as a heavy run does, and is refused at its deadline
    "HereAnyway"        \* it runs here without reading whether a member takes it
}

ASSUME Break \in Breaks

\* Whether the run is a light one (F-894): FALSE here, WithLight in RemotePlace_Light.cfg and its
\* Breaks.
Lights == FALSE
WithLight == TRUE

Order == <<"r1", "r2", "ws">>
Local == "ws"
Remote == {"r1", "r2"}
Hosts == Remote \cup {Local}
Steps == {"idle", "finding", "leasing", "queued", "starting", "running", "done"}
Jobs == {"none", "sent", "live", "ended", "fenced"}
MaxGrants == 2
\* The stages after a grant that may refuse with nothing sent, besides the find (`ssh`, Refuse).
Stages == {"sync", "setup", "start"}
Told == {"ungranted", "pending", "ssh"} \cup Stages

VARIABLES
    up,       \* r -> the other host answers the workstation
    kept,     \* r -> what `Hosts` keeps of it: "unknown", "ready" or "away"
    step,     \* the run's step
    at,       \* the host the run is at, "none" before its choice
    finding,  \* r -> a placement's find of r is under way for this run
    falls,    \* how many times the run fell back: 0 or 1
    lease,    \* h -> the run holds h's slot
    job,      \* h -> the run's job on h
    ran,      \* how many times the command started, on any host
    out,      \* the wrapper's end: "none", "code", "unknown", "refused", "held" or "here" (a light
              \*   run, run by its wrapper with no lease)
    \* The pool shape's; constant in the order shape.
    beat,     \* r -> its last beat: "fresh", "late" (one period without one) or "expired"
    lost,     \* r -> the run's lease on r is marked lost (its host expired)
    placing,  \* r -> a placement under the run's lease on r is under way, nothing sent yet
    grants,   \* how many grants the run was given
    told,     \* r -> the stage the run's stream named for its grant on r, "pending" until then
    failed,   \* r -> a grant of the run failed there and no beat came since (F-1015)
    asked,    \* the time its request in the queue carries: its "first" ask's, or a "new" one
    hold      \* h -> the operator holds h (F-624), in either shape

runVars ==
    <<up, kept, step, at, finding, falls, lease, job, ran, out, beat, lost, placing, grants, told,
      failed, asked>>
vars ==
    <<up, kept, step, at, finding, falls, lease, job, ran, out, beat, lost, placing, grants, told,
      failed, asked, hold>>
poolVars == <<beat, lost, placing, grants, told, failed, asked>>
orderVars == <<kept, finding, falls>>

-----------------------------------------------------------------------------

Idx(h) == CHOOSE i \in 1..Len(Order) : Order[i] = h

\* The plug takes a host it does not hold away, from what is kept.
Eligible(h, k) == IF h = Local THEN TRUE ELSE k[h] # "away"

\* The plug passes over a host the operator holds (not under HoldIgnored).
Held(h) == hold[h] /\ Break # "HoldIgnored"

Min(S) == CHOOSE j \in S : \A m \in S : j <= m

\* The host placed from position i on: the first not held that is eligible; with none, the first
\* not held, as F-304 places the first of hosts only away; with every one held, "none".
Pick(i, k) ==
    LET open == {j \in i..Len(Order) : ~Held(Order[j])}
        eligible == {j \in open : Eligible(Order[j], k)}
    IN IF open = {} THEN "none"
       ELSE Order[Min(IF eligible # {} THEN eligible ELSE open)]

\* The step a run takes on arriving at h: the workstation asks its slot; another host is found
\* first, unless the slot is asked first (the Break).
Arrive(h) ==
    IF h = Local \/ Break = "LeaseFirst"
      THEN /\ step' = "leasing"
           /\ UNCHANGED finding
      ELSE /\ step' = "finding"
           /\ finding' = [finding EXCEPT ![h] = TRUE]

\* The one fallback from h, with `k` what is kept then; a second one, or one with every host
\* after h held, is refused, nothing ran.
Fall(h, k) ==
    IF falls = 0 /\ Pick(Idx(h) + 1, k) # "none"
      THEN LET n == Pick(Idx(h) + 1, k) IN
           /\ at' = n
           /\ falls' = 1
           /\ Arrive(n)
           /\ UNCHANGED out
      ELSE /\ step' = "done"
           /\ out' = "refused"
           /\ UNCHANGED <<at, falls, finding>>

Init ==
    /\ up \in [Remote -> BOOLEAN]
    /\ kept \in [Remote -> {"unknown", "ready", "away"}]
    /\ step = "idle"
    /\ at = "none"
    /\ finding = [r \in Remote |-> FALSE]
    /\ falls = 0
    /\ lease = [h \in Hosts |-> FALSE]
    /\ job = [h \in Hosts |-> "none"]
    /\ ran = 0
    /\ out = "none"
    /\ hold = [h \in Hosts |-> FALSE]
    /\ beat = [r \in Remote |-> "expired"]
    /\ lost = [r \in Remote |-> FALSE]
    /\ placing = [r \in Remote |-> FALSE]
    /\ grants = 0
    /\ told = [r \in Remote |-> "ungranted"]
    /\ failed = [r \in Remote |-> FALSE]
    /\ asked = "first"

\* The plug's choice: no ssh, only what `Hosts` keeps and the holds; every host held, refused.
Choose ==
    /\ step = "idle"
    /\ LET h == Pick(1, kept) IN
       IF h = "none"
         THEN /\ step' = "done"
              /\ out' = "held"
              /\ UNCHANGED <<at, finding>>
         ELSE /\ at' = h
              /\ Arrive(h)
              /\ UNCHANGED out
    /\ UNCHANGED <<up, kept, falls, lease, job, ran>>

\* The placement's find answers within its bound and is kept: the host's answer, or away. Away,
\* nothing was sent, and the run falls back. Found first under its slot (the Break), the start
\* follows.
Found(r) ==
    /\ step = "finding"
    /\ at = r
    /\ finding[r]
    /\ IF up[r]
         THEN /\ kept' = [kept EXCEPT ![r] = "ready"]
              /\ step' = IF Break = "LeaseFirst" THEN "starting" ELSE "leasing"
              /\ finding' = [finding EXCEPT ![r] = FALSE]
              /\ UNCHANGED <<at, falls, out>>
         ELSE /\ kept' = [kept EXCEPT ![r] = "away"]
              /\ LET k == [kept EXCEPT ![r] = "away"] IN
                 IF falls = 0 /\ Pick(Idx(r) + 1, k) # "none"
                   THEN LET n == Pick(Idx(r) + 1, k) IN
                        /\ at' = n
                        /\ falls' = 1
                        /\ UNCHANGED out
                        /\ IF n = Local \/ Break = "LeaseFirst"
                             THEN /\ step' = "leasing"
                                  /\ finding' = [finding EXCEPT ![r] = FALSE]
                             ELSE /\ step' = "finding"
                                  /\ finding' = [finding EXCEPT ![r] = FALSE, ![n] = TRUE]
                   ELSE /\ step' = "done"
                        /\ out' = "refused"
                        /\ finding' = [finding EXCEPT ![r] = FALSE]
                        /\ UNCHANGED <<at, falls>>
    /\ UNCHANGED <<up, lease, job, ran>>

\* A find this run no longer waits on answers, and is kept (only under AskNextEarly).
FoundLate(r) ==
    /\ finding[r]
    /\ at # r
    /\ finding' = [finding EXCEPT ![r] = FALSE]
    /\ kept' = [kept EXCEPT ![r] = IF up[r] THEN "ready" ELSE "away"]
    /\ UNCHANGED <<up, step, at, falls, lease, job, ran, out>>

\* The Break: the plug stops waiting on a slow find and falls back while the find runs on.
GiveUpFind(r) ==
    /\ Break = "AskNextEarly"
    /\ step = "finding"
    /\ at = r
    /\ falls = 0
    /\ Fall(r, kept)
    /\ UNCHANGED <<up, kept, lease, job, ran>>

\* The slot of the host the run is at: granted, or the ask expires (refused, nothing ran).
Grant(h) ==
    /\ step = "leasing"
    /\ at = h
    /\ lease' = [lease EXCEPT ![h] = TRUE]
    /\ IF Break = "LeaseFirst" /\ h # Local
         THEN /\ step' = "finding"
              /\ finding' = [finding EXCEPT ![h] = TRUE]
         ELSE /\ step' = "starting"
              /\ UNCHANGED finding
    /\ UNCHANGED <<up, kept, at, falls, job, ran, out>>

Expire ==
    /\ step = "leasing"
    /\ step' = "done"
    /\ out' = "refused"
    /\ UNCHANGED <<up, kept, at, finding, falls, lease, job, ran>>

\* The start is sent under the slot, whether or not the host answers: it may be cut.
Send(h) ==
    /\ step = "starting"
    /\ at = h
    /\ lease[h]
    /\ job[h] = "none"
    /\ job' = [job EXCEPT ![h] = "sent"]
    /\ UNCHANGED <<up, kept, step, at, finding, falls, lease, ran, out>>

\* A start that was sent lands on its host, or the fence keeps it from running.
Land(h) ==
    /\ job[h] = "sent"
    /\ job' = [job EXCEPT ![h] = "live"]
    /\ ran' = ran + 1
    /\ UNCHANGED <<up, kept, step, at, finding, falls, lease, out>>

Reach(h) == IF h = Local THEN TRUE ELSE up[h]

\* The start is settled by its reply, or by a read of the host: running, or fenced (never ran,
\* refused, no fallback).
Started(h) ==
    /\ step = "starting"
    /\ at = h
    /\ job[h] \in {"live", "ended"} \/ (Break = "OwnFenceTaken" /\ job[h] = "fenced")
    /\ Reach(h)
    /\ step' = "running"
    /\ UNCHANGED <<up, kept, at, finding, falls, lease, job, ran, out>>

\* F-922: the read took the fence and its answer was cut, so nothing is known yet. It is asked
\* again, and `Fence` then finds its own mark. The order shape has it; the pool's read is the same.
FenceCut(r) ==
    /\ step = "starting"
    /\ at = r
    /\ job[r] = "sent"
    /\ Reach(r)
    /\ job' = [job EXCEPT ![r] = "fenced"]
    /\ UNCHANGED <<up, kept, step, at, finding, falls, lease, ran, out>>

Fence(h) ==
    /\ step = "starting"
    /\ at = h
    /\ job[h] = "sent" \/ (job[h] = "fenced" /\ Break # "OwnFenceTaken")
    /\ Reach(h)
    /\ job' = [job EXCEPT ![h] = "fenced"]
    /\ step' = "done"
    /\ out' = "refused"
    /\ UNCHANGED <<up, kept, at, finding, falls, lease, ran>>

\* The Break: the host away while the start's reply was due, taken as a placement refused away.
CutAsAway(r) ==
    /\ Break = "CutAsAway"
    /\ step = "starting"
    /\ at = r
    /\ r \in Remote
    /\ ~up[r]
    /\ job[r] = "sent"
    /\ falls = 0
    /\ Fall(r, kept)
    /\ UNCHANGED <<up, kept, lease, job, ran>>

Exit(h) ==
    /\ job[h] = "live"
    /\ job' = [job EXCEPT ![h] = "ended"]
    /\ UNCHANGED <<up, kept, step, at, finding, falls, lease, ran, out>>

Finish(h) ==
    /\ step = "running"
    /\ at = h
    /\ job[h] = "ended"
    /\ Reach(h)
    /\ step' = "done"
    /\ out' = "code"
    /\ UNCHANGED <<up, kept, at, finding, falls, lease, job, ran>>

\* The host away mid-run: the run ends unknown, and its job runs on there under its slot.
GiveUp(r) ==
    /\ step = "running"
    /\ at = r
    /\ r \in Remote
    /\ ~up[r]
    /\ IF Break = "MoveOnAway" /\ falls = 0
         THEN Fall(r, kept)
         ELSE /\ step' = "done"
              /\ out' = "unknown"
              /\ UNCHANGED <<at, finding, falls>>
    /\ UNCHANGED <<up, kept, lease, job, ran>>

\* The slot is freed once the job's end is read there, or it is read that it never ran.
Release(h) ==
    /\ lease[h]
    /\ job[h] \in {"ended", "fenced"}
    /\ job[h] = "fenced" => step # "starting"
    /\ Reach(h)
    /\ lease' = [lease EXCEPT ![h] = FALSE]
    /\ UNCHANGED <<up, kept, step, at, finding, falls, job, ran, out>>

\* Other work finds a host and keeps the answer; a kept away is due to be found again.
Find(r) ==
    /\ kept' = [kept EXCEPT ![r] = IF up[r] THEN "ready" ELSE "away"]
    /\ UNCHANGED <<up, step, at, finding, falls, lease, job, ran, out>>

Due(r) ==
    /\ kept[r] = "away"
    /\ kept' = [kept EXCEPT ![r] = "unknown"]
    /\ UNCHANGED <<up, step, at, finding, falls, lease, job, ran, out>>

Go(r) ==
    /\ up[r]
    /\ up' = [up EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<kept, step, at, finding, falls, lease, job, ran, out>>

Back(r) ==
    /\ ~up[r]
    /\ up' = [up EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<kept, step, at, finding, falls, lease, job, ran, out>>

\* The operator holds a host, or releases it, at any time (F-624): one row, read by the plug's
\* next choice and the pool's next grant.
Hold(h) ==
    /\ ~hold[h]
    /\ hold' = [hold EXCEPT ![h] = TRUE]
    /\ UNCHANGED runVars

Unhold(h) ==
    /\ hold[h]
    /\ hold' = [hold EXCEPT ![h] = FALSE]
    /\ UNCHANGED runVars

Operator == \E h \in Hosts : Hold(h) \/ Unhold(h)

\* The order shape's steps; the pool shape's variables and the holds stay as they are.
Next ==
    \/ /\ \/ Choose \/ Expire
          \/ \E r \in Remote :
              \/ Found(r) \/ FoundLate(r) \/ GiveUpFind(r) \/ CutAsAway(r) \/ GiveUp(r)
              \/ Find(r) \/ Due(r) \/ Go(r) \/ Back(r) \/ FenceCut(r)
          \/ \E h \in Hosts :
              \/ Grant(h) \/ Send(h) \/ Land(h) \/ Started(h) \/ Fence(h) \/ Exit(h) \/ Finish(h)
              \/ Release(h)
       /\ UNCHANGED poolVars
       /\ UNCHANGED hold
    \/ Operator

\* The steps that need no host to answer, and the ones that do. Grouped, so TLC checks few
\* fairness conditions: each group's steps are on one run, and none starves another for ever.
Moves ==
    \/ Choose \/ Expire
    \/ \E r \in Remote : Found(r)
    \/ \E h \in Hosts : Send(h) \/ Land(h) \/ Exit(h)

Settles ==
    \/ \E r \in Remote : GiveUp(r)
    \/ \E h \in Hosts : Started(h) \/ Fence(h) \/ Finish(h) \/ Release(h)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Moves /\ UNCHANGED <<poolVars, hold>>)
    /\ SF_vars(Settles /\ UNCHANGED <<poolVars, hold>>)
    /\ \A r \in Remote : WF_vars(Back(r) /\ UNCHANGED <<poolVars, hold>>)

-----------------------------------------------------------------------------
\* The pool shape (F-373): placement after the grant, as Pool.tla's Grant, Place and Refuse.

\* The plug asks the `Scheduler` `where: :pool` with the entry's needs and history key.
Ask ==
    /\ step = "idle"
    /\ step' = "queued"
    /\ UNCHANGED <<up, at, lease, job, ran, out>> /\ UNCHANGED orderVars /\ UNCHANGED poolVars

\* The grant names a pool host the operator does not hold, whose last beat is fresh and where
\* the run holds no lease: an
\* older job of the run there, not yet read ended, holds its copy, so a placement there would be
\* refused `copy_busy` (the Scheduler reads the run's leases, F-399, and its copy's, F-400;
\* Pool.tla's `NoGrantBesideOwn`). The placement on it begins under the lease, nothing sent yet. The job
\* is a new row.
PoolGrant(r) ==
    /\ step = "queued"
    /\ ~hold[r]
    /\ beat[r] = "fresh"
    /\ ~lease[r]
    /\ grants < MaxGrants
    /\ step' = "starting"
    /\ at' = r
    /\ lease' = [lease EXCEPT ![r] = TRUE]
    /\ job' = [job EXCEPT ![r] = "none"]
    /\ placing' = [placing EXCEPT ![r] = TRUE]
    /\ grants' = grants + 1
    /\ told' = [told EXCEPT ![r] = "pending"]
    /\ UNCHANGED <<up, ran, out, beat, lost, failed, asked>> /\ UNCHANGED orderVars

\* The grant names the workstation, a member too (F-619), unless the operator holds it (not
\* under WsHoldIgnored). The run's wrapper runs it in its own worktree under the lease: nothing
\* is placed or sent, and it runs at once.
PoolGrantWs ==
    /\ step = "queued"
    /\ ~hold[Local] \/ Break = "WsHoldIgnored"
    /\ ~lease[Local]
    /\ job[Local] = "none"
    /\ grants < MaxGrants
    /\ step' = "running"
    /\ at' = Local
    /\ lease' = [lease EXCEPT ![Local] = TRUE]
    /\ job' = [job EXCEPT ![Local] = "live"]
    /\ ran' = ran + 1
    /\ grants' = grants + 1
    /\ UNCHANGED <<up, out, beat, lost, placing, told, failed, asked>> /\ UNCHANGED orderVars

\* The placement finds its host and sends the start, whatever the run does meanwhile: it runs
\* in the job's own call, which nothing but its own answer ends.
Place(r) ==
    /\ placing[r]
    /\ up[r]
    /\ job[r] = "none"
    /\ job' = [job EXCEPT ![r] = "sent"]
    /\ placing' = [placing EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<up, step, at, lease, ran, out, beat, lost, grants, told, failed, asked>>
    /\ UNCHANGED orderVars

\* The placement finds the host away and sends nothing: the lease is released (kept under the
\* Break), and the run waits in the queue again. The host is marked away to the grant as a late
\* beat is, so it takes no grant until its next beat (Pool.tla's `away`, F-394). The stream
\* names the stage first, `ssh failed`.
Refuse(r) ==
    /\ placing[r]
    /\ ~up[r]
    /\ placing' = [placing EXCEPT ![r] = FALSE]
    /\ told' = [told EXCEPT ![r] = "ssh"]
    /\ failed' = [failed EXCEPT ![r] = TRUE]
    /\ beat' = [beat EXCEPT ![r] = IF @ = "fresh" THEN "late" ELSE @]
    /\ IF Break = "PlaceKeepsLease"
         THEN UNCHANGED <<lease, lost>>
         ELSE /\ lease' = [lease EXCEPT ![r] = FALSE]
              /\ lost' = [lost EXCEPT ![r] = FALSE]
    /\ IF step = "starting" /\ at = r
         THEN /\ step' = "queued"
              /\ at' = "none"
         ELSE UNCHANGED <<step, at>>
    /\ UNCHANGED <<up, job, ran, out, grants, asked>> /\ UNCHANGED orderVars

\* F-629: on a host that answers, a stage after the find refuses with nothing sent (the copy's
\* sync, a setup step, or the start's own steps). The lease is released, and the run ends
\* refused; its stream names the stage, with what it printed, before the end line. Under the
\* Break it names none: the field's early end with no reason.
Fail(r, s) ==
    /\ placing[r]
    /\ up[r]
    /\ job[r] = "none"
    /\ placing' = [placing EXCEPT ![r] = FALSE]
    /\ lease' = [lease EXCEPT ![r] = FALSE]
    /\ lost' = [lost EXCEPT ![r] = FALSE]
    /\ told' = [told EXCEPT ![r] = IF Break = "SilentStage" THEN @ ELSE s]
    /\ IF step = "starting" /\ at = r
         THEN /\ step' = "done"
              /\ out' = "refused"
         ELSE UNCHANGED <<step, out>>
    /\ UNCHANGED <<up, at, job, ran, beat, grants, failed, asked>> /\ UNCHANGED orderVars

\* A start sent and fenced, never run (F-1015): the stream names the start, the lease is released,
\* and the run waits in the queue again, under the time of its first ask. The host is marked away
\* to the grant as in Refuse. Under AgainUnfenced no fence is taken, and the job may still land.
PoolFence(r) ==
    /\ step = "starting"
    /\ at = r
    /\ job[r] = "sent"
    /\ up[r] \/ Break = "AgainUnfenced"
    /\ IF Break = "AgainUnfenced"
         THEN UNCHANGED <<job, lease, lost>>
         ELSE /\ job' = [job EXCEPT ![r] = "fenced"]
              /\ lease' = [lease EXCEPT ![r] = FALSE]
              /\ lost' = [lost EXCEPT ![r] = FALSE]
    /\ step' = "queued"
    /\ at' = "none"
    /\ told' = [told EXCEPT ![r] = "start"]
    /\ failed' = [failed EXCEPT ![r] = TRUE]
    /\ beat' = [beat EXCEPT ![r] = IF @ = "fresh" /\ Break # "FencedUnmarked" THEN "late" ELSE @]
    /\ asked' = IF Break = "FencedAsksNew" THEN "new" ELSE asked
    /\ UNCHANGED <<up, ran, out, placing, grants>> /\ UNCHANGED orderVars

\* The framework beats a host that answers; a period passes with no beat, then the next one,
\* and the host expires: every lease of the run there is marked lost, sent or not.
Beat(r) ==
    /\ up[r]
    /\ beat' = [beat EXCEPT ![r] = "fresh"]
    /\ failed' = [failed EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<up, step, at, lease, job, ran, out, lost, placing, grants, told, asked>>
    /\ UNCHANGED orderVars

Late(r) ==
    /\ beat[r] = "fresh"
    /\ beat' = [beat EXCEPT ![r] = "late"]
    /\ UNCHANGED <<up, step, at, lease, job, ran, out, lost, placing, grants, told, failed, asked>>
    /\ UNCHANGED orderVars

Lapse(r) ==
    /\ beat[r] = "late"
    /\ beat' = [beat EXCEPT ![r] = "expired"]
    /\ lost' = [lost EXCEPT ![r] = lease[r]]
    /\ UNCHANGED <<up, step, at, lease, job, ran, out, placing, grants, told, failed, asked>>
    /\ UNCHANGED orderVars

\* The run's host is away past the away bound, its lease lost, and its job's row reads sent:
\* the run waits in the queue again, and its job runs on there under the lost lease. A host
\* away whose lease is not lost keeps the run: its reads go on (the host expires by time). The
\* Breaks drop the row's read (RegrantUnsent) or the lost mark (RegrantEarly).
Regrant(r) ==
    /\ at = r
    /\ step \in {"starting", "running"}
    /\ ~up[r]
    /\ out = "none"
    /\ lost[r] \/ Break = "RegrantEarly"
    /\ job[r] # "none" \/ Break = "RegrantUnsent"
    /\ step' = "queued"
    /\ at' = "none"
    /\ UNCHANGED <<up, lease, job, ran, out>> /\ UNCHANGED orderVars /\ UNCHANGED poolVars

\* A queued run's caller reaches its deadline: refused, holding nothing new. A light run is
\* answered at once, so it reaches none.
Deadline ==
    /\ ~Lights \/ Break = "LightWaits"
    /\ step = "queued"
    /\ step' = "done"
    /\ out' = "refused"
    /\ UNCHANGED <<up, at, lease, job, ran>> /\ UNCHANGED orderVars /\ UNCHANGED poolVars

\* A member the grant would name for the queued run now.
Takes(h) ==
    /\ ~hold[h]
    /\ ~lease[h]
    /\ IF h = Local THEN job[Local] = "none" ELSE beat[h] = "fresh"

\* The run's grants are the model's bound: past it no member takes the run.
NoneTakes == grants = MaxGrants \/ \A h \in Hosts : ~Takes(h)

\* No job of the run was sent, or its start was fenced: its command runs nowhere.
Unsent == \A r \in Remote : job[r] \in {"none", "fenced"}

\* F-894: no member takes the light run now. Its wrapper runs it here, once, or ends unknown when
\* a job of it may run on a lost host.
Here ==
    /\ Lights
    /\ Break # "LightWaits"
    /\ step = "queued"
    /\ NoneTakes \/ Break = "HereAnyway"
    /\ step' = "done"
    /\ IF Unsent \/ Break = "HereAfterLost"
         THEN /\ out' = "here"
              /\ ran' = ran + 1
         ELSE /\ out' = "unknown"
              /\ UNCHANGED ran
    /\ UNCHANGED <<up, at, lease, job>> /\ UNCHANGED orderVars /\ UNCHANGED poolVars

\* A lease is released once its job's end is read there, or its start was fenced; a lost one
\* too, its end the row's own (RemoteRun.tla's fenced end).
PoolRelease(r) ==
    /\ lease[r]
    /\ job[r] \in {"ended", "fenced"}
    /\ up[r]
    /\ lease' = [lease EXCEPT ![r] = FALSE]
    /\ lost' = [lost EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<up, step, at, job, ran, out, beat, placing, grants, told, failed, asked>>
    /\ UNCHANGED orderVars

\* The steps both shapes share: the start lands, the job ends and is read, the host goes and
\* comes back. A fence is the pool shape's own, `PoolFence`.
Shared(r) ==
    /\ \/ Land(r) \/ Started(r) \/ Exit(r) \/ Finish(r) \/ Go(r) \/ Back(r)
    /\ UNCHANGED poolVars

PoolInit ==
    /\ Init
    /\ kept = [r \in Remote |-> "unknown"]

\* In the pool shape the operator holds r1 or the workstation: r2 is held as r1 is, and leaving
\* it out keeps the shape small.
PoolOperator == \E h \in {"r1", Local} : Hold(h) \/ Unhold(h)

\* The run on the workstation ends, is read, and its lease is released.
WsSteps == (Exit(Local) \/ Finish(Local) \/ Release(Local)) /\ UNCHANGED poolVars

PoolNext ==
    \/ /\ \/ Ask \/ Deadline \/ Here \/ PoolGrantWs \/ WsSteps
          \/ \E r \in Remote :
              \/ PoolGrant(r) \/ Place(r) \/ Refuse(r) \/ Regrant(r) \/ PoolRelease(r)
              \/ \E s \in Stages : Fail(r, s)
              \/ PoolFence(r)
              \/ Beat(r) \/ Late(r) \/ Lapse(r) \/ Shared(r)
       /\ UNCHANGED hold
    \/ PoolOperator

PoolMoves ==
    /\ \/ Ask \/ Deadline \/ Here \/ PoolGrantWs \/ (Exit(Local) /\ UNCHANGED poolVars)
       \/ \E r \in Remote : PoolGrant(r) \/ ((Land(r) \/ Exit(r)) /\ UNCHANGED poolVars)
    /\ UNCHANGED hold

PoolSettles ==
    /\ \/ (Finish(Local) \/ Release(Local)) /\ UNCHANGED poolVars
       \/ \E r \in Remote :
           \/ Place(r) \/ Refuse(r) \/ PoolRelease(r) \/ PoolFence(r)
           \/ \E s \in Stages : Fail(r, s)
           \/ (Started(r) \/ Finish(r)) /\ UNCHANGED poolVars
    /\ UNCHANGED hold

PoolSpec ==
    /\ PoolInit /\ [][PoolNext]_vars
    /\ WF_vars(PoolMoves) /\ SF_vars(PoolSettles)
    /\ \A r \in Remote : WF_vars(Back(r) /\ UNCHANGED <<poolVars, hold>>)

-----------------------------------------------------------------------------

TypeOK ==
    /\ up \in [Remote -> BOOLEAN]
    /\ kept \in [Remote -> {"unknown", "ready", "away"}]
    /\ step \in Steps
    /\ at \in Hosts \cup {"none"}
    /\ finding \in [Remote -> BOOLEAN]
    /\ falls \in 0..1
    /\ lease \in [Hosts -> BOOLEAN]
    /\ job \in [Hosts -> Jobs]
    /\ ran \in 0..3
    /\ out \in {"none", "code", "unknown", "refused", "held", "here"}
    /\ beat \in [Remote -> {"fresh", "late", "expired"}]
    /\ lost \in [Remote -> BOOLEAN]
    /\ placing \in [Remote -> BOOLEAN]
    /\ grants \in 0..MaxGrants
    /\ told \in [Remote -> Told]
    /\ failed \in [Remote -> BOOLEAN]
    /\ asked \in {"first", "new"}
    /\ hold \in [Hosts -> BOOLEAN]

\* The hosts the run has something at: a find under way, a slot, or a start sent or running.
Places == {r \in Remote : finding[r]} \cup {h \in Hosts : lease[h] \/ job[h] \in {"sent", "live"}}

\* A run goes to at most one host at a time.
OneHost == Cardinality(Places) <= 1

\* The command starts at most once, on any host.
NeverTwice == ran <= 1

\* A run holds at most one slot.
OneSlot == Cardinality({h \in Hosts : lease[h]}) <= 1

\* A job that was sent stays its host's: the run never moves on from it.
NeverMoved == \A h \in Hosts : job[h] \in {"sent", "live", "ended"} => at = h

\* F-922: a run reads as started only when its command ran. One whose start was fenced is refused.
StartedRan == step = "running" => job[at] \in {"live", "ended"}

\* Every run ends: the job's code, unknown, or refused with nothing run.
RunEnds == step # "idle" ~> step = "done"

\* Every slot is freed, a host away or a fallback included.
SlotFreed == \A h \in Hosts : lease[h] ~> ~lease[h]

\* The pool shape: a run counts at most one lease as its grant; a lost one is not counted.
OneGrant == Cardinality({h \in Hosts : lease[h] /\ (h = Local \/ ~lost[h])}) <= 1

\* Every start is sent under the run's current grant: a placement never sends after the run
\* was granted again.
SentUnderCurrent ==
    [][\A r \in Remote : job[r] = "none" /\ job'[r] = "sent" => at' = r /\ step' = "starting"]_vars

\* F-629: a granted job either runs its command on that host or, once its lease is gone, the
\* run's stream has named the stage that ended it. None ends silently.
StatedEnd ==
    \A r \in Remote : told[r] = "pending" /\ ~lease[r] => job[r] \in {"live", "ended"}

\* The run leaves a host its job was sent to only once that lease is lost there, or the job's fence
\* is taken, so it never runs (F-1015).
MovedOnlyWhenLost ==
    [][\A r \in Remote : at = r /\ at' # r /\ job[r] # "none" => lost[r] \/ job'[r] = "fenced"]_vars

\* A host where a grant of the run failed takes it again only after a new beat (F-1015).
OncePerBeat ==
    [][\A r \in Remote : grants' > grants /\ at' = r => ~failed[r]]_vars

\* A run asked again keeps the time of its first ask, and so its order in the queue (F-1015).
KeepsTime == step = "queued" => asked = "first"

\* No new placement goes to a host the operator holds (F-624): neither the order's choice nor
\* its fallback, nor the pool's grant on a remote member or on the workstation.
NoPlaceOnHeld == [][at' # at /\ at' \in Hosts => ~hold[at']]_vars

\* F-894: a light run that runs here runs nowhere else, before or after.
HereAlone == out = "here" => Unsent /\ \A r \in Remote : ~placing[r]

\* A light run in the pool's queue leaves it for a member, or ends here or unknown: never
\* refused for want of room.
LightStays == [][step = "queued" /\ step' = "done" => out' \in {"here", "unknown"}]_vars

\* It runs here only when no member takes it.
HereOnlyWhenNone == [][out' = "here" /\ out # "here" => NoneTakes]_vars

\* A run is refused `held` only when the operator holds every host of its order.
HeldOnlyWhenAllHeld == [][out' = "held" /\ out # "held" => \A h \in Hosts : hold[h]]_vars

=============================================================================
