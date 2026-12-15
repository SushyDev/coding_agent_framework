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
(* Models CodingAgentFramework.Runs.Plug (the choice over the entry's      *)
(* hosts, read from `Hosts.held/2`, and the one fallback; the pool ask and *)
(* the ask again after a refused placement or a lost lease),               *)
(* CodingAgentFramework.Runs.Remote (a fallback only on a placement        *)
(* refused `host_away` with no job row; a re-grant only on a lost lease    *)
(* whose job's row reads sent), CodingAgentFramework.Hosts (what it keeps, *)
(* found again at a placement or once its retry is due; the beat),         *)
(* CodingAgentFramework.Scheduler (the pool grant and the lost mark) and   *)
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
(* so one host is always eligible, and an entry of other hosts alone, all  *)
(* held, places its first, as F-296 does. In the pool shape the two other  *)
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
    \* The pool shape:
    "PlaceKeepsLease",  \* a placement refused after the grant keeps its lease
    "RegrantUnsent",    \* a lost lease is granted again without reading whether its job was sent
    "RegrantEarly",     \* a run whose host is away, its lease not lost, is granted again
    "SilentStage"       \* a stage that fails after the grant ends the run without naming itself
}

ASSUME Break \in Breaks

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
    out,      \* the wrapper's end: "none", "code", "unknown" or "refused"
    \* The pool shape's; constant in the order shape.
    beat,     \* r -> its last beat: "fresh", "late" (one period without one) or "expired"
    lost,     \* r -> the run's lease on r is marked lost (its host expired)
    placing,  \* r -> a placement under the run's lease on r is under way, nothing sent yet
    grants,   \* how many grants the run was given
    told      \* r -> the stage the run's stream named for its grant on r, "pending" until then

vars ==
    <<up, kept, step, at, finding, falls, lease, job, ran, out, beat, lost, placing, grants, told>>
poolVars == <<beat, lost, placing, grants, told>>
orderVars == <<kept, finding, falls>>

-----------------------------------------------------------------------------

Idx(h) == CHOOSE i \in 1..Len(Order) : Order[i] = h

\* The plug takes a host it does not hold away, from what is kept.
Eligible(h, k) == IF h = Local THEN TRUE ELSE k[h] # "away"

\* The first eligible host from position i on; the workstation is last, so one is.
FirstFrom(i, k) ==
    Order[CHOOSE j \in i..Len(Order) :
            /\ Eligible(Order[j], k)
            /\ \A m \in i..(j - 1) : ~Eligible(Order[m], k)]

\* The step a run takes on arriving at h: the workstation asks its slot; another host is found
\* first, unless the slot is asked first (the Break).
Arrive(h) ==
    IF h = Local \/ Break = "LeaseFirst"
      THEN /\ step' = "leasing"
           /\ UNCHANGED finding
      ELSE /\ step' = "finding"
           /\ finding' = [finding EXCEPT ![h] = TRUE]

\* The one fallback from h, with `k` what is kept then; a second one is refused, nothing ran.
Fall(h, k) ==
    IF falls = 0
      THEN LET n == FirstFrom(Idx(h) + 1, k) IN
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
    /\ beat = [r \in Remote |-> "expired"]
    /\ lost = [r \in Remote |-> FALSE]
    /\ placing = [r \in Remote |-> FALSE]
    /\ grants = 0
    /\ told = [r \in Remote |-> "ungranted"]

\* The plug's choice: no ssh, only what `Hosts` keeps.
Choose ==
    /\ step = "idle"
    /\ LET h == FirstFrom(1, kept) IN
       /\ at' = h
       /\ Arrive(h)
    /\ UNCHANGED <<up, kept, falls, lease, job, ran, out>>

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
                 IF falls = 0
                   THEN LET n == FirstFrom(Idx(r) + 1, k) IN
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
    /\ job[h] \in {"live", "ended"}
    /\ Reach(h)
    /\ step' = "running"
    /\ UNCHANGED <<up, kept, at, finding, falls, lease, job, ran, out>>

Fence(h) ==
    /\ step = "starting"
    /\ at = h
    /\ job[h] = "sent"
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

\* The slot is freed once the job's end is read there, or it never ran.
Release(h) ==
    /\ lease[h]
    /\ job[h] \in {"ended", "fenced"}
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

\* The order shape's steps; the pool shape's variables stay as they are.
Next ==
    /\ \/ Choose \/ Expire
       \/ \E r \in Remote :
           \/ Found(r) \/ FoundLate(r) \/ GiveUpFind(r) \/ CutAsAway(r) \/ GiveUp(r)
           \/ Find(r) \/ Due(r) \/ Go(r) \/ Back(r)
       \/ \E h \in Hosts :
           \/ Grant(h) \/ Send(h) \/ Land(h) \/ Started(h) \/ Fence(h) \/ Exit(h) \/ Finish(h)
           \/ Release(h)
    /\ UNCHANGED poolVars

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
    /\ WF_vars(Moves /\ UNCHANGED poolVars) /\ SF_vars(Settles /\ UNCHANGED poolVars)
    /\ \A r \in Remote : WF_vars(Back(r) /\ UNCHANGED poolVars)

-----------------------------------------------------------------------------
\* The pool shape (F-373): placement after the grant, as Pool.tla's Grant, Place and Refuse.

\* The plug asks the `Scheduler` `where: :pool` with the entry's needs and history key.
Ask ==
    /\ step = "idle"
    /\ step' = "queued"
    /\ UNCHANGED <<up, at, lease, job, ran, out>> /\ UNCHANGED orderVars /\ UNCHANGED poolVars

\* The grant names a pool host whose last beat is fresh and where the run holds no lease: an
\* older job of the run there, not yet read ended, holds its copy, so a placement there would be
\* refused `copy_busy` (the Scheduler reads the run's leases, F-399, and its copy's, F-400;
\* Pool.tla's `NoGrantBesideOwn`). The placement on it begins under the lease, nothing sent yet. The job
\* is a new row.
PoolGrant(r) ==
    /\ step = "queued"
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
    /\ UNCHANGED <<up, ran, out, beat, lost>> /\ UNCHANGED orderVars

\* The placement finds its host and sends the start, whatever the run does meanwhile: it runs
\* in the job's own call, which nothing but its own answer ends.
Place(r) ==
    /\ placing[r]
    /\ up[r]
    /\ job[r] = "none"
    /\ job' = [job EXCEPT ![r] = "sent"]
    /\ placing' = [placing EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<up, step, at, lease, ran, out, beat, lost, grants, told>>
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
    /\ beat' = [beat EXCEPT ![r] = IF @ = "fresh" THEN "late" ELSE @]
    /\ IF Break = "PlaceKeepsLease"
         THEN UNCHANGED <<lease, lost>>
         ELSE /\ lease' = [lease EXCEPT ![r] = FALSE]
              /\ lost' = [lost EXCEPT ![r] = FALSE]
    /\ IF step = "starting" /\ at = r
         THEN /\ step' = "queued"
              /\ at' = "none"
         ELSE UNCHANGED <<step, at>>
    /\ UNCHANGED <<up, job, ran, out, grants>> /\ UNCHANGED orderVars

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
    /\ UNCHANGED <<up, at, job, ran, beat, grants>> /\ UNCHANGED orderVars

\* A start sent and fenced, never run: the stream names the start.
PoolFence(r) ==
    /\ Fence(r)
    /\ told' = [told EXCEPT ![r] = "start"]
    /\ UNCHANGED <<beat, lost, placing, grants>>

\* The framework beats a host that answers; a period passes with no beat, then the next one,
\* and the host expires: every lease of the run there is marked lost, sent or not.
Beat(r) ==
    /\ up[r]
    /\ beat' = [beat EXCEPT ![r] = "fresh"]
    /\ UNCHANGED <<up, step, at, lease, job, ran, out, lost, placing, grants, told>>
    /\ UNCHANGED orderVars

Late(r) ==
    /\ beat[r] = "fresh"
    /\ beat' = [beat EXCEPT ![r] = "late"]
    /\ UNCHANGED <<up, step, at, lease, job, ran, out, lost, placing, grants, told>>
    /\ UNCHANGED orderVars

Lapse(r) ==
    /\ beat[r] = "late"
    /\ beat' = [beat EXCEPT ![r] = "expired"]
    /\ lost' = [lost EXCEPT ![r] = lease[r]]
    /\ UNCHANGED <<up, step, at, lease, job, ran, out, placing, grants, told>>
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

\* A queued run's caller reaches its deadline: refused, holding nothing new.
Deadline ==
    /\ step = "queued"
    /\ step' = "done"
    /\ out' = "refused"
    /\ UNCHANGED <<up, at, lease, job, ran>> /\ UNCHANGED orderVars /\ UNCHANGED poolVars

\* A lease is released once its job's end is read there, or its start was fenced; a lost one
\* too, its end the row's own (RemoteRun.tla's fenced end).
PoolRelease(r) ==
    /\ lease[r]
    /\ job[r] \in {"ended", "fenced"}
    /\ up[r]
    /\ lease' = [lease EXCEPT ![r] = FALSE]
    /\ lost' = [lost EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<up, step, at, job, ran, out, beat, placing, grants, told>>
    /\ UNCHANGED orderVars

\* The steps both shapes share: the start lands, the job ends and is read, the host goes and
\* comes back. A fence is the pool shape's own, `PoolFence`.
Shared(r) ==
    /\ \/ Land(r) \/ Started(r) \/ Exit(r) \/ Finish(r) \/ Go(r) \/ Back(r)
    /\ UNCHANGED poolVars

PoolInit ==
    /\ Init
    /\ kept = [r \in Remote |-> "unknown"]

PoolNext ==
    \/ Ask \/ Deadline
    \/ \E r \in Remote :
        \/ PoolGrant(r) \/ Place(r) \/ Refuse(r) \/ Regrant(r) \/ PoolRelease(r)
        \/ \E s \in Stages : Fail(r, s)
        \/ PoolFence(r)
        \/ Beat(r) \/ Late(r) \/ Lapse(r) \/ Shared(r)

PoolMoves ==
    \/ Ask \/ Deadline
    \/ \E r \in Remote : PoolGrant(r) \/ ((Land(r) \/ Exit(r)) /\ UNCHANGED poolVars)

PoolSettles ==
    \E r \in Remote :
        \/ Place(r) \/ Refuse(r) \/ PoolRelease(r) \/ PoolFence(r)
        \/ \E s \in Stages : Fail(r, s)
        \/ (Started(r) \/ Finish(r)) /\ UNCHANGED poolVars

PoolSpec ==
    /\ PoolInit /\ [][PoolNext]_vars
    /\ WF_vars(PoolMoves) /\ SF_vars(PoolSettles)
    /\ \A r \in Remote : WF_vars(Back(r) /\ UNCHANGED poolVars)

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
    /\ out \in {"none", "code", "unknown", "refused"}
    /\ beat \in [Remote -> {"fresh", "late", "expired"}]
    /\ lost \in [Remote -> BOOLEAN]
    /\ placing \in [Remote -> BOOLEAN]
    /\ grants \in 0..MaxGrants
    /\ told \in [Remote -> Told]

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

\* Every run ends: the job's code, unknown, or refused with nothing run.
RunEnds == step # "idle" ~> step = "done"

\* Every slot is freed, a host away or a fallback included.
SlotFreed == \A h \in Hosts : lease[h] ~> ~lease[h]

\* The pool shape: a run counts at most one lease as its grant; a lost one is not counted.
OneGrant == Cardinality({r \in Remote : lease[r] /\ ~lost[r]}) <= 1

\* Every start is sent under the run's current grant: a placement never sends after the run
\* was granted again.
SentUnderCurrent ==
    [][\A r \in Remote : job[r] = "none" /\ job'[r] = "sent" => at' = r /\ step' = "starting"]_vars

\* F-629: a granted job either runs its command on that host or, once its lease is gone, the
\* run's stream has named the stage that ended it. None ends silently.
StatedEnd ==
    \A r \in Remote : told[r] = "pending" /\ ~lease[r] => job[r] \in {"live", "ended"}

\* The run leaves a host its job was sent to only once that lease is lost there.
MovedOnlyWhenLost ==
    [][\A r \in Remote : at = r /\ at' # r /\ job[r] # "none" => lost[r]]_vars

=============================================================================
