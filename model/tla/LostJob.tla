------------------------------ MODULE LostJob ------------------------------
(***************************************************************************)
(* A pool run whose host was lost and came back (F-913). A pool host that  *)
(* sends no good beat for a while expires, and its leases are marked lost. *)
(* A run that loses its job so asks the pool again, as its next job        *)
(* (Pool.tla's Requeue). The lost job may run on, and it holds its lease   *)
(* until its end is read: its host's room, and the units it took. One of   *)
(* them may be the only one there is (a lock), so the new request may wait *)
(* for the run's own old job. This spec says how the run goes back.        *)
(*                                                                         *)
(* The rules.                                                              *)
(*                                                                         *)
(* The run's job is the last one sent (`Last`). A request, or a grant whose *)
(* job was not sent, is none: it may be dropped, and the run is its older  *)
(* job's again. Jobs decides it in its own process, each in one step: the  *)
(* send (`Send`), the drop (`Back`) and the write of an end (`ReadEnd`)    *)
(* read the run's rows there. So of a drop and a send that come together,  *)
(* the first wins, and the other is refused.                               *)
(*                                                                         *)
(* While the new job is not sent and the lost job's host answers, the run  *)
(* goes back (`Back`), whether that job is read alive or ended. The        *)
(* request's row is dropped, its lease, if it had one, is given back, and  *)
(* the log goes on from the line where it stopped (`Found`). The old lease *)
(* is neither released nor taken again: it was held all along.             *)
(*                                                                         *)
(* The Scheduler clears the lost mark at a good beat of the host           *)
(* (`Clear`), whatever the run does. A host may answer the run's reads     *)
(* before its next good beat: the run then follows its job under a marked  *)
(* lease, and asks the pool again only if the host stops answering first.  *)
(*                                                                         *)
(* Once the new job is sent, the older one is asked to stop, in the step   *)
(* that writes the send, so a restart loses no stop. It is stopped once    *)
(* its host answers (`Kill`). An end it reached first is its own row's     *)
(* (`stale`), never the run's.                                             *)
(*                                                                         *)
(* A job may leave no end (F-920): its host restarted, say. Its host then  *)
(* answers that nothing of it runs and that it wrote no exit (`ReadGone`). *)
(* While a newer job is asked for, that is not the run's end: the row      *)
(* reads `lost`, it is handed to no one, and the newer job goes on. The    *)
(* send of the newer one makes it stale. With no newer job asked for, or   *)
(* once the last request is dropped, it is the run's end (`GiveLost`).     *)
(*                                                                         *)
(* A job's wrapper may die alone, and leave its command running            *)
(* (`Orphan`). Such a job is not gone: its row stays open, and a stop      *)
(* reaches its command. Its timer died with the wrapper, so nothing on the *)
(* host ends it at its timeout (F-921). Jobs does (`TimeOut`), and writes  *)
(* that end, so its lease is not held for ever.                            *)
(*                                                                         *)
(* A stop of such a job has two signals: TERM, and KILL once the command   *)
(* had its time. The host may be so busy that a try is cut at any step     *)
(* (F-1042). What a try did stays on the host (`termed`), so the next one  *)
(* goes on from there, and does not begin again.                           *)
(*                                                                         *)
(* A run that waits says each time why (`Say`). When only its own lost     *)
(* lease holds the unit it waits for, the line names that lease.           *)
(*                                                                         *)
(* A restart of the framework (`Down`) ends the run's stream and drops     *)
(* each request not sent. The follow then takes the last job sent          *)
(* (`Adopt`), not the job its row names: a restart between the drop and    *)
(* the follow's own write leaves the dropped request's name there.         *)
(*                                                                         *)
(* Models CodingAgentFramework.Runs.Remote (the run's stream, its ask      *)
(* again, the way back, its lines), CodingAgentFramework.Jobs (the rows,   *)
(* the send, the drop, the end and its fence, the stop of the older job),  *)
(* CodingAgentFramework.Scheduler (the grant, the lost mark, the release)  *)
(* and CodingAgentFramework.Runs.Follow (what it takes after a restart).   *)
(*                                                                         *)
(* What it leaves out. Which host is granted, and the room a grant reads,  *)
(* are Pool.tla's; here a grant goes to any host that answers and holds no *)
(* lease of the run. The one unit stands for whatever a run takes beside   *)
(* its host. A placement is one step with its send. The canceled run, the  *)
(* rerun and the run's bound are KeptCancel.tla's and RunFollow.tla's. A   *)
(* job writes one line at most, and the fetch of its files goes with the   *)
(* read of its last line: both need the host. How a host proves that       *)
(* nothing of a job runs is Holder.Process's. A command that left its      *)
(* wrapper's process group is not seen by any read or stop.                *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_LostJob_<value>.cfg that TLC must fail.                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,   \* "none", or the guard removed (see Breaks)
    MaxJobs  \* the most jobs the run asks for, the first included

Breaks == {
    "none",
    "NeverBack",      \* the run waits for its grant though its lost job's host answers
    "DropBlind",      \* the drop does not read whether the request's job was sent
    "SendBlind",      \* the send does not read whether its request was dropped
    "SendAfterEnd",   \* the send does not read whether the run holds its end
    "NoFence",        \* an older job's end is the run's though a newer job was sent
    "FenceAtGrant",   \* an older job's end is stale once a newer job is granted, not sent
    "OldRunsOn",      \* the older job is not stopped once the newer one is sent
    "StopAtGrant",    \* the older job is stopped at the newer grant, before its send
    "MarkStays",      \* the lost mark stays on a lease through its host's good beats
    "AdoptRequest",   \* after a restart the follow takes the job its row names
    "EndUnread",      \* an end read while the run waited is given with no log and no files
    "FromStart",      \* a job followed again has its log read from its first line
    "FreesTwice",     \* a lease's release does not read whether it was released
    "DropFreesOld",   \* the drop also releases the old job's lease
    "SilentOwn",      \* the line does not say that the run's own lost lease holds the unit
    "LostEndsRun",    \* a job read gone is the run's end though a newer one is asked for
    "LostToldEarly",  \* a lost job's end is handed on while a newer one is asked for
    "LostStaysEnd",   \* the send of a newer job leaves the lost row to be the run's end
    "LostForgotten",  \* a restart forgets that a lost row's end is still to be given
    "DeadByWrapper",  \* a job is read gone by its wrapper alone, its command not looked for
    "StopByWrapper",  \* a stop, the timeout's too, finds a job by its wrapper alone
    "BeginsAgain",   \* a stop cut after its TERM leaves nothing, and the next one begins again
    "KillsFirst",    \* a command with no wrapper is sent KILL with no TERM before
    "NoTimeOut"       \* nothing ends a job whose wrapper died alone at its timeout
}

ASSUME Break \in Breaks
ASSUME MaxJobs \in Nat /\ MaxJobs >= 2

Hosts == {"a", "b"}
Ids == 1..MaxJobs

\* A host: it answers; it does not, and its last beat still counts; or it expired.
HostStates == {"up", "quiet", "expired"}

\* A job's row: none; asked (queued); granted (its lease written, nothing sent); open (sent,
\* its end not read); dropped (refused or interrupted, nothing sent); ended (its end is the
\* run's); stale (its end is its own row's); stopped (read stopped); lost (read gone with no end,
\* a newer job asked for); gone (read gone with no end, which is the run's end).
Rows == {"none", "asked", "granted", "open", "dropped", "ended", "stale", "stopped", "lost", "gone"}
UnsentRows == {"asked", "granted"}
SentRows == Rows \ (UnsentRows \cup {"none", "dropped"})

\* A job on its host: none; its wrapper and command run; its command runs with no wrapper; it
\* wrote its end; it was stopped; or nothing of it runs, and it wrote no end.
Jobs == {"no", "running", "orphan", "ended", "killed", "gone"}

\* The run: it follows job `cur`; waits for job `req`, its lost job `cur`; goes back to `cur`,
\* the request dropped; the framework is down; the follow has it; or its caller was answered.
Runs == {"follow", "waits", "back", "down", "adopted", "done"}

\* What the caller was told: the job's code with its whole log and its files; its code alone,
\* the host away; the end the follow read; no end known at the deadline; that no host has any
\* record of its job; or that its job is gone with no end.
Outs == {"none", "code", "unread", "late", "unknown", "lost", "gone"}

VARIABLES
    host,    \* h -> one of HostStates
    row,     \* j -> one of Rows
    on,      \* j -> the host of its grant ("a" before one)
    job,     \* j -> one of Jobs
    lease,   \* j -> "no", "held" or "free"
    freed,   \* j -> how often its units were given back
    mark,    \* j -> its lease is marked lost
    spell,   \* j -> its host expired since the Scheduler last read a good beat (a record)
    stop,    \* j -> its row asks its stop
    termed,  \* j -> its command, with no wrapper, was sent TERM and had its time to end
    wrote,   \* j -> the lines its job wrote
    off,     \* j -> the lines of it read
    shown,   \* j -> the lines of it the caller was shown
    run,     \* one of Runs
    cur,     \* the job followed, or lost
    req,     \* the last job asked for
    ends,    \* the jobs whose end was written as the run's
    out,     \* one of Outs
    line,    \* what the last wait line named: "none", "queue" or "own"
    unit,    \* the run needs the one unit
    other,   \* another run holds it
    downs    \* the restarts so far

hvars == <<host>>
jvars == <<row, on, job, lease, freed, mark, spell, stop, termed, wrote>>
rvars == <<off, shown, run, cur, req, ends, out, line, unit, other, downs>>
vars == <<host, row, on, job, lease, freed, mark, spell, stop, termed, wrote,
          off, shown, run, cur, req, ends, out, line, unit, other, downs>>

-----------------------------------------------------------------------------

Max(S) == CHOOSE n \in S : \A m \in S : m <= n

\* The run's job: the last one sent.
Last == Max({j \in Ids : row[j] \in SentRows})

\* The newest job granted, sent or not.
Granted == Max({j \in Ids : lease[j] # "no"})

Held(j) == lease[j] = "held"

\* Something of job j runs.
Alive(j) == job[j] \in {"running", "orphan"}

\* The run asked for a job newer than j, which is not sent.
NewerAsked(j) == \E i \in Ids : i > j /\ row[i] \in UnsentRows

\* The leases of the run that hold the unit it waits for.
OwnUnit == {j \in Ids : unit /\ Held(j)}

\* The part of the framework that Jobs and the Scheduler are runs.
Works == run # "down"

\* Job j's lease is given back. The release reads that it is held (not under FreesTwice).
Give(j) ==
    IF Held(j) \/ (Break = "FreesTwice" /\ lease[j] = "free")
      THEN /\ lease' = [lease EXCEPT ![j] = "free"]
           /\ freed' = [freed EXCEPT ![j] = IF @ = 2 THEN 2 ELSE @ + 1]
      ELSE UNCHANGED <<lease, freed>>

First(x, y) == [j \in Ids |-> IF j = 1 THEN x ELSE y]

\* The run's first job was sent to host a and is followed.
Init ==
    /\ host = [h \in Hosts |-> "up"]
    /\ row = First("open", "none")
    /\ on = [j \in Ids |-> "a"]
    /\ job = First("running", "no")
    /\ lease = First("held", "no")
    /\ freed = [j \in Ids |-> 0]
    /\ mark = [j \in Ids |-> FALSE]
    /\ spell = [j \in Ids |-> FALSE]
    /\ stop = [j \in Ids |-> FALSE]
    /\ termed = [j \in Ids |-> FALSE]
    /\ wrote = [j \in Ids |-> 0]
    /\ off = [j \in Ids |-> 0]
    /\ shown = [j \in Ids |-> 0]
    /\ run = "follow"
    /\ cur = 1
    /\ req = 1
    /\ ends = {}
    /\ out = "none"
    /\ line = "none"
    /\ unit \in BOOLEAN
    /\ other = FALSE
    /\ downs = 0

-----------------------------------------------------------------------------
\* The hosts and the jobs on them.

\* Host h stops answering; its beat expires; it answers again, with a beat.
Quiet(h) ==
    /\ host[h] = "up"
    /\ host' = [host EXCEPT ![h] = "quiet"]
    /\ UNCHANGED <<jvars, rvars>>

Expire(h) ==
    /\ host[h] = "quiet"
    /\ host' = [host EXCEPT ![h] = "expired"]
    /\ spell' = [j \in Ids |-> spell[j] \/ (Held(j) /\ on[j] = h)]
    /\ UNCHANGED <<row, on, job, lease, freed, mark, stop, termed, wrote, rvars>>

Answer(h) ==
    /\ host[h] # "up"
    /\ host' = [host EXCEPT ![h] = "up"]
    /\ UNCHANGED <<jvars, rvars>>

\* A job writes its line, or ends, whether or not its host answers.
Write(j) ==
    /\ job[j] = "running" /\ wrote[j] = 0
    /\ wrote' = [wrote EXCEPT ![j] = 1]
    /\ UNCHANGED <<hvars, row, on, job, lease, freed, mark, spell, stop, termed, rvars>>

End(j) ==
    /\ job[j] = "running"
    /\ job' = [job EXCEPT ![j] = "ended"]
    /\ UNCHANGED <<hvars, row, on, lease, freed, mark, spell, stop, termed, wrote, rvars>>

\* A job's wrapper is killed alone, and its command runs on.
Orphan(j) ==
    /\ job[j] = "running"
    /\ job' = [job EXCEPT ![j] = "orphan"]
    /\ UNCHANGED <<hvars, row, on, lease, freed, mark, spell, stop, termed, wrote, rvars>>

\* A stop may end the command of a job with no wrapper: it was sent TERM, and had its time.
MayKill(j) == termed[j] \/ Break = "KillsFirst"

\* Nothing of a job runs any more, so what its stop did is of no use.
Over(j) == termed' = [termed EXCEPT ![j] = FALSE]

\* The timeout of a job whose wrapper died alone has passed. Its host answers, and Jobs ends its
\* command there and writes that end. When the timeout comes is left open.
TimeOut(j) ==
    /\ Works /\ Break \notin {"NoTimeOut", "StopByWrapper"}
    /\ row[j] = "open" /\ job[j] = "orphan" /\ host[on[j]] = "up" /\ MayKill(j)
    /\ job' = [job EXCEPT ![j] = "ended"]
    /\ Over(j)
    /\ UNCHANGED <<hvars, row, on, lease, freed, mark, spell, stop, wrote, rvars>>

\* Nothing of a job runs any longer, and it wrote no end: its host restarted, all of it was
\* killed, or its command ended with no wrapper to write it.
Vanish(j) ==
    /\ Alive(j)
    /\ job' = [job EXCEPT ![j] = "gone"]
    /\ Over(j)
    /\ UNCHANGED <<hvars, row, on, lease, freed, mark, spell, stop, wrote, rvars>>

-----------------------------------------------------------------------------
\* The Scheduler.

\* A lease on an expired host is marked lost.
Lose(j) ==
    /\ Works
    /\ Held(j) /\ row[j] = "open" /\ ~mark[j]
    /\ host[on[j]] = "expired"
    /\ mark' = [mark EXCEPT ![j] = TRUE]
    /\ UNCHANGED <<hvars, row, on, job, lease, freed, spell, stop, termed, wrote, rvars>>

\* The mark of a lease is cleared at its host's next good beat.
Clear(j) ==
    /\ Works
    /\ Held(j) /\ host[on[j]] = "up" /\ (mark[j] \/ spell[j])
    /\ mark' = [mark EXCEPT ![j] = @ /\ Break = "MarkStays"]
    /\ spell' = [spell EXCEPT ![j] = FALSE]
    /\ UNCHANGED <<hvars, row, on, job, lease, freed, stop, termed, wrote, rvars>>

\* The queue grants the request a host that answers and where no lease of the run is, once the
\* unit it needs is free.
Grant(j, h) ==
    /\ Works
    /\ row[j] = "asked"
    /\ host[h] = "up"
    /\ \A i \in Ids : Held(i) => on[i] # h
    /\ unit => ~other /\ OwnUnit = {}
    /\ row' = [row EXCEPT ![j] = "granted"]
    /\ on' = [on EXCEPT ![j] = h]
    /\ lease' = [lease EXCEPT ![j] = "held"]
    /\ stop' = IF Break = "StopAtGrant" THEN [i \in Ids |-> stop[i] \/ row[i] = "open"] ELSE stop
    /\ UNCHANGED <<hvars, job, freed, mark, spell, termed, wrote, rvars>>

\* The lease of a request dropped, whose row holds it no longer, is released.
Release(j) ==
    /\ Works
    /\ row[j] = "dropped" /\ Held(j)
    /\ Give(j)
    /\ UNCHANGED <<hvars, row, on, job, mark, spell, stop, termed, wrote, rvars>>

\* A lost lease is released once its host was expired past the bound, by which time each job
\* there has ended (Pool.tla's Gone).
ReleaseLost(j) ==
    /\ Works
    /\ Held(j) /\ mark[j]
    /\ host[on[j]] = "expired" /\ ~Alive(j)
    /\ Give(j)
    /\ UNCHANGED <<hvars, row, on, job, mark, spell, stop, termed, wrote, rvars>>

\* Another run takes the unit, or gives it back.
Other ==
    /\ unit
    /\ other \/ OwnUnit = {}
    /\ other' = ~other
    /\ UNCHANGED <<hvars, jvars, off, shown, run, cur, req, ends, out, line, unit, downs>>

-----------------------------------------------------------------------------
\* Jobs: each step reads and writes the rows in its one process.

\* The granted job is sent, in the step that reads that its row was not dropped and that the run
\* holds no end. The same step asks the run's older jobs to stop, and makes a lost one stale.
Send(j) ==
    /\ Works
    /\ row[j] = "granted" \/ (Break = "SendBlind" /\ row[j] = "dropped" /\ Held(j))
    /\ host[on[j]] = "up"
    /\ ends = {} \/ Break = "SendAfterEnd"
    /\ row' = [i \in Ids |-> IF i = j THEN "open"
                              ELSE IF i < j /\ row[i] = "lost" /\ Break # "LostStaysEnd" THEN "stale"
                              ELSE row[i]]
    /\ job' = [job EXCEPT ![j] = "running"]
    /\ stop' = IF Break = "OldRunsOn" THEN stop
               ELSE [i \in Ids |-> stop[i] \/ (i < j /\ row[i] = "open")]
    /\ UNCHANGED <<hvars, on, lease, freed, mark, spell, termed, wrote, rvars>>

\* The granted job is refused with nothing sent: its host is away, or the run holds its end.
Refuse(j) ==
    /\ Works
    /\ row[j] = "granted"
    /\ row' = [row EXCEPT ![j] = "dropped"]
    /\ UNCHANGED <<hvars, on, job, lease, freed, mark, spell, stop, termed, wrote, rvars>>

\* The first half of a stop of a job with no wrapper, for a cancel or its timeout: TERM, and the
\* time the command has. One that ends in that time is Vanish's.
Term(j) ==
    /\ Works /\ Break # "StopByWrapper"
    /\ job[j] = "orphan" /\ ~termed[j] /\ host[on[j]] = "up"
    /\ stop[j] \/ (row[j] = "open" /\ Break # "NoTimeOut")
    /\ termed' = [termed EXCEPT ![j] = TRUE]
    /\ UNCHANGED <<hvars, row, on, job, lease, freed, mark, spell, stop, wrote, rvars>>

\* A stop's try is cut between its halves, any number of times. What it did stays, so that is no
\* step of the design. Under BeginsAgain the next try knows nothing of it.
Cut(j) ==
    /\ Break = "BeginsAgain" /\ termed[j]
    /\ termed' = [termed EXCEPT ![j] = FALSE]
    /\ UNCHANGED <<hvars, row, on, job, lease, freed, mark, spell, stop, wrote, rvars>>

\* A job asked to stop is stopped once its host answers, whether or not its wrapper runs.
Kill(j) ==
    /\ Works
    /\ stop[j] /\ host[on[j]] = "up"
    /\ IF Break = "StopByWrapper" THEN job[j] = "running" ELSE Alive(j)
    /\ job[j] = "orphan" => MayKill(j)
    /\ job' = [job EXCEPT ![j] = "killed"]
    /\ Over(j)
    /\ UNCHANGED <<hvars, row, on, lease, freed, mark, spell, stop, wrote, rvars>>

\* An open job's end is read from its host and its lease released, whoever listens. It is the
\* run's when the job is the last one sent.
ReadEnd(j) ==
    /\ Works
    /\ row[j] = "open" /\ job[j] \in {"ended", "killed"} /\ host[on[j]] = "up"
    /\ LET newest == IF Break = "FenceAtGrant" THEN Granted ELSE Last
           runs == job[j] = "ended" /\ (j = newest \/ Break = "NoFence")
       IN /\ row' = [row EXCEPT ![j] = IF job[j] = "killed" THEN "stopped"
                                       ELSE IF runs THEN "ended" ELSE "stale"]
          /\ ends' = IF runs THEN ends \cup {j} ELSE ends
    /\ Give(j)
    /\ UNCHANGED <<hvars, on, job, mark, spell, stop, termed, wrote,
                   off, shown, run, cur, req, out, line, unit, other, downs>>

\* Its host answers that nothing of an open job runs and that it wrote no end. Its lease is
\* released. The row is stale when a newer job was sent, lost while one is asked for, and else
\* the run's end.
ReadGone(j) ==
    /\ Works
    /\ row[j] = "open" /\ host[on[j]] = "up"
    /\ job[j] = "gone" \/ (Break = "DeadByWrapper" /\ job[j] = "orphan")
    /\ LET waits == NewerAsked(j) /\ Break # "LostEndsRun"
       IN /\ row' = [row EXCEPT ![j] = IF j # Last THEN "stale"
                                       ELSE IF waits THEN "lost" ELSE "gone"]
          /\ ends' = IF j = Last /\ ~waits THEN ends \cup {j} ELSE ends
    /\ Give(j)
    /\ UNCHANGED <<hvars, on, job, mark, spell, stop, termed, wrote,
                   off, shown, run, cur, req, out, line, unit, other, downs>>

\* The newer job was dropped with nothing sent: the lost job's end is the run's, and is handed on.
GiveLost(j) ==
    /\ Works
    /\ row[j] = "lost"
    /\ ~NewerAsked(j) \/ Break = "LostToldEarly"
    /\ Break = "LostForgotten" => downs = 0
    /\ row' = [row EXCEPT ![j] = "gone"]
    /\ ends' = ends \cup {j}
    /\ UNCHANGED <<hvars, on, job, lease, freed, mark, spell, stop, termed, wrote,
                   off, shown, run, cur, req, out, line, unit, other, downs>>

-----------------------------------------------------------------------------
\* The run's stream.

\* The next line of the job followed is read and shown.
Show ==
    /\ run = "follow"
    /\ host[on[cur]] = "up" /\ off[cur] < wrote[cur]
    /\ off' = [off EXCEPT ![cur] = @ + 1]
    /\ shown' = [shown EXCEPT ![cur] = @ + 1]
    /\ UNCHANGED <<hvars, jvars, run, cur, req, ends, out, line, unit, other, downs>>

\* The host does not answer and the lease is marked lost: the run asks the pool again, as its
\* next job.
AskAgain ==
    /\ run = "follow" /\ req < MaxJobs
    /\ row[cur] = "open" /\ host[on[cur]] # "up" /\ mark[cur]
    /\ run' = "waits"
    /\ req' = req + 1
    /\ row' = [row EXCEPT ![req + 1] = "asked"]
    /\ UNCHANGED <<hvars, on, job, lease, freed, mark, spell, stop, termed, wrote,
                   off, shown, cur, ends, out, line, unit, other, downs>>

\* Its request was refused with nothing sent, and it asks once more.
AskOnceMore ==
    /\ run = "waits" /\ req < MaxJobs
    /\ row[req] = "dropped" /\ ends = {}
    /\ req' = req + 1
    /\ row' = [row EXCEPT ![req + 1] = "asked"]
    /\ UNCHANGED <<hvars, on, job, lease, freed, mark, spell, stop, termed, wrote,
                   off, shown, run, cur, ends, out, line, unit, other, downs>>

\* The wait's line says what holds the run.
Say ==
    /\ run = "waits" /\ row[req] = "asked"
    /\ line' = IF OwnUnit # {} /\ ~other /\ Break # "SilentOwn" THEN "own" ELSE "queue"
    /\ line' # line
    /\ UNCHANGED <<hvars, jvars, off, shown, run, cur, req, ends, out, unit, other, downs>>

\* The new job was sent: the run follows it.
Sent ==
    /\ run = "waits" /\ row[req] \in SentRows
    /\ run' = "follow" /\ cur' = req /\ line' = "none"
    /\ UNCHANGED <<hvars, jvars, off, shown, req, ends, out, unit, other, downs>>

\* The lost job's host answers that it runs or holds its end, or its end was read meanwhile, and
\* the new job is not sent: the request is dropped, in Jobs' one step, and the run goes back. It
\* never goes back to a job that is gone.
Back ==
    /\ run = "waits" /\ Break # "NeverBack"
    /\ row[req] \notin SentRows \/ Break = "DropBlind"
    /\ row[cur] = "ended" \/ (row[cur] = "open" /\ host[on[cur]] = "up" /\ job[cur] # "gone")
    /\ row' = [row EXCEPT ![req] = IF @ \in SentRows THEN @ ELSE "dropped"]
    /\ run' = "back" /\ line' = "none"
    /\ off' = IF Break = "FromStart" THEN [off EXCEPT ![cur] = 0] ELSE off
    /\ IF Break = "DropFreesOld" THEN Give(cur) ELSE UNCHANGED <<lease, freed>>
    /\ UNCHANGED <<hvars, on, job, mark, spell, stop, termed, wrote, shown, cur, req, ends, out, unit, other, downs>>

\* The old job is followed again.
Found ==
    /\ run = "back"
    /\ run' = "follow"
    /\ UNCHANGED <<hvars, jvars, off, shown, cur, req, ends, out, line, unit, other, downs>>

\* The end the row holds is given: with the whole log and the files while the host answers, and
\* as a code unread when it does not. Under EndUnread a run that waits is given it unread.
Finish ==
    /\ \/ run = "follow"
       \/ run = "waits" /\ Break = "EndUnread" /\ row[req] \notin SentRows
    /\ row[cur] = "ended"
    /\ LET whole == run = "follow" /\ host[on[cur]] = "up"
       IN /\ whole => off[cur] = wrote[cur]
          /\ out' = IF whole THEN "code" ELSE "unread"
    /\ run' = "done" /\ line' = "none"
    /\ row' = [row EXCEPT ![req] = IF @ \in {"asked", "granted"} THEN "dropped" ELSE @]
    /\ UNCHANGED <<hvars, on, job, lease, freed, mark, spell, stop, termed, wrote,
                   off, shown, cur, req, ends, unit, other, downs>>

\* The run's job is gone with no end, and no newer one is asked for.
FinishGone ==
    /\ run \in {"follow", "waits"} /\ row[cur] = "gone" /\ ~NewerAsked(cur)
    /\ run' = "done" /\ out' = "gone" /\ line' = "none"
    /\ UNCHANGED <<hvars, jvars, off, shown, cur, req, ends, unit, other, downs>>

\* The caller's deadline comes while the run waits: its lost job may still run.
Deadline ==
    /\ run = "waits" /\ row[req] \notin SentRows /\ ends = {}
    /\ row' = [row EXCEPT ![req] = "dropped"]
    /\ run' = "done" /\ out' = "unknown" /\ line' = "none"
    /\ UNCHANGED <<hvars, on, job, lease, freed, mark, spell, stop, termed, wrote,
                   off, shown, cur, req, ends, unit, other, downs>>

-----------------------------------------------------------------------------
\* A restart of the framework.

\* Every request not sent is interrupted, and the stream is cut.
Down ==
    /\ downs = 0 /\ run \in {"follow", "waits", "back"}
    /\ downs' = 1
    /\ run' = "down" /\ line' = "none"
    /\ row' = [j \in Ids |-> IF row[j] \in {"asked", "granted"} THEN "dropped" ELSE row[j]]
    /\ UNCHANGED <<hvars, on, job, lease, freed, mark, spell, stop, termed, wrote,
                   off, shown, cur, req, ends, out, unit, other>>

\* The follow takes the last job sent. Under AdoptRequest it takes the one its row names, the
\* last asked for: one never sent reads no record on any host, and the run ends lost.
Adopt ==
    /\ run = "down"
    /\ IF Break = "AdoptRequest" /\ row[req] = "dropped"
         THEN run' = "done" /\ out' = "lost" /\ UNCHANGED cur
         ELSE run' = "adopted" /\ cur' = Last /\ UNCHANGED out
    /\ UNCHANGED <<hvars, jvars, off, shown, req, ends, line, unit, other, downs>>

\* The follow gives the end its job's row holds.
Late ==
    /\ run = "adopted" /\ row[cur] \in {"ended", "gone"}
    /\ run' = "done" /\ out' = IF row[cur] = "ended" THEN "late" ELSE "gone"
    /\ UNCHANGED <<hvars, jvars, off, shown, cur, req, ends, line, unit, other, downs>>

-----------------------------------------------------------------------------

Next ==
    \/ \E h \in Hosts : Quiet(h) \/ Expire(h) \/ Answer(h)
    \/ \E j \in Ids : Write(j) \/ End(j) \/ Lose(j) \/ Clear(j) \/ Release(j) \/ ReleaseLost(j)
    \/ \E j \in Ids, h \in Hosts : Grant(j, h)
    \/ \E j \in Ids : Orphan(j) \/ Term(j) \/ Cut(j) \/ TimeOut(j) \/ Vanish(j)
    \/ \E j \in Ids : Send(j) \/ Refuse(j) \/ Kill(j) \/ ReadEnd(j) \/ ReadGone(j) \/ GiveLost(j)
    \/ Other
    \/ Show \/ AskAgain \/ AskOnceMore \/ Say \/ Sent \/ Back \/ Found \/ Finish
    \/ FinishGone \/ Deadline
    \/ Down \/ Adopt \/ Late

\* The run looks at its lost job, and at its new one, and gives an end its row holds. Jobs stops a
\* job asked to stop, ends one with no wrapper at its timeout, and gives a lost job's end. The
\* follow comes after a restart. No host, job, grant, deadline or restart is promised.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Back \/ Sent)
    /\ WF_vars(Found) /\ WF_vars(FinishGone) /\ WF_vars(Adopt) /\ WF_vars(Late)
    /\ \A j \in Ids : WF_vars(Term(j)) /\ WF_vars(Kill(j)) /\ WF_vars(TimeOut(j)) /\ WF_vars(GiveLost(j))

-----------------------------------------------------------------------------

TypeOK ==
    /\ host \in [Hosts -> HostStates]
    /\ row \in [Ids -> Rows]
    /\ on \in [Ids -> Hosts]
    /\ job \in [Ids -> Jobs]
    /\ lease \in [Ids -> {"no", "held", "free"}]
    /\ freed \in [Ids -> 0..2]
    /\ mark \in [Ids -> BOOLEAN]
    /\ spell \in [Ids -> BOOLEAN]
    /\ stop \in [Ids -> BOOLEAN]
    /\ termed \in [Ids -> BOOLEAN]
    /\ wrote \in [Ids -> 0..1]
    /\ off \in [Ids -> 0..1]
    /\ shown \in [Ids -> 0..2]
    /\ run \in Runs
    /\ cur \in Ids
    /\ req \in Ids
    /\ ends \subseteq Ids
    /\ out \in Outs
    /\ line \in {"none", "queue", "own"}
    /\ unit \in BOOLEAN
    /\ other \in BOOLEAN
    /\ downs \in 0..1

\* A run whose lost job's host answers does not wait on: it follows that job, or its new one. It
\* waits on when nothing of that job runs.
LostIsFollowed ==
    (run = "waits" /\ row[cur] = "open" /\ host[on[cur]] = "up")
        ~> (run # "waits" \/ host[on[cur]] # "up" \/ job[cur] = "gone")

\* A job that is gone is no end of its run while the run's newer job is asked for: that one is
\* sent as if the older had not been read, and no one is told an end.
LostWaits == \A j \in Ids : row[j] = "gone" => ~NewerAsked(j)

\* Nothing runs of a job read lost, so the job sent after it is no second run of the command.
LostIsDead == \A j \in Ids : row[j] \in {"lost", "gone"} => ~Alive(j)

\* A lost job is the run's end once no newer job is asked for, also after a restart.
LostIsGiven ==
    \A j \in Ids : (row[j] = "lost" /\ ~NewerAsked(j)) ~> (row[j] # "lost" \/ NewerAsked(j))

\* A run whose end is that its job is gone is told so, by its stream or by the follow.
GoneIsTold == \A j \in Ids : (row[j] = "gone") ~> (run = "done")

\* The job a run follows is the last one sent.
FollowsLast == run \in {"back", "follow", "adopted"} => cur = Last

\* A run has one end at most, and no job of it is sent after it.
OneEnd == Cardinality(ends) <= 1 /\ \A j \in ends : j = Last

\* An end is stale only when a newer job was sent.
StaleIsOld == \A j \in Ids : row[j] = "stale" => j # Last

\* Once a newer job is sent, the older one stops as soon as its host answers.
OldStops ==
    \A j \in Ids :
        (Works /\ Alive(j) /\ j < Last /\ host[on[j]] = "up")
            ~> (~Works \/ ~Alive(j) \/ host[on[j]] # "up")

\* A job whose wrapper died alone does not run for ever, and so gives its lease back.
OrphanEnds ==
    \A j \in Ids :
        (Works /\ job[j] = "orphan" /\ host[on[j]] = "up")
            ~> (~Works \/ job[j] # "orphan" \/ host[on[j]] # "up")

\* A command left with no wrapper gets TERM and its time before the KILL, whoever stops it.
TermFirst ==
    [][\A j \in Ids : job[j] = "orphan" /\ job'[j] \in {"killed", "ended"} => termed[j]]_vars

\* The run's job is never stopped for a newer one that was not sent.
LastIsKept == [][\A j \in Ids : Alive(j) /\ job'[j] = "killed" => j # Last]_vars

\* A run asks the pool again only for an expiry of its host with no good beat after it.
LostIsExpired ==
    [][run = "follow" /\ run' = "waits" => spell[cur]]_vars

\* A caller is told that its job is lost only when none of the run runs.
LostIsGone == out = "lost" => \A j \in Ids : ~Alive(j)

\* A streamed run whose job's host answers is given its code with its whole log.
UpGivesCode == [][out' = "unread" /\ out = "none" => host[on[cur]] # "up"]_vars
CodeIsWhole == out = "code" => shown[cur] = wrote[cur]

\* No line is shown twice.
LineOnce == \A j \in Ids : shown[j] <= wrote[j]

\* A lease's units are given back once.
FreedOnce == \A j \in Ids : freed[j] <= 1

\* A job that may run holds its lease, and so its host's room and the unit.
RunningHoldsRoom == \A j \in Ids : Alive(j) => Held(j)

\* A line of a run that waits for its own lost lease alone says so, and no other line does.
LineSaysOwn ==
    [][line' # line /\ line' # "none" => (line' = "own" <=> OwnUnit # {} /\ ~other)]_vars
=============================================================================
