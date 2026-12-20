------------------------------- MODULE Job --------------------------------
(***************************************************************************)
(* A job started by key (F-576): an outside client starts a job by an     *)
(* opaque key, hears its id at once, and later reads it, cancels it, and  *)
(* is woken by its end.                                                    *)
(*                                                                         *)
(* The start is one step in `Jobs`' process: it checks that no row of the *)
(* key is live (`asked` or `running`) in the table, writes the row        *)
(* `asked` with the key, and answers the id. Only then does a runner send *)
(* the job to its host. The host ends the job (its exit, its timeout, a   *)
(* cancel) or loses it (a host restart: no exit file). Reading the end    *)
(* writes it to the row, once, with one reason; the client reads the row  *)
(* only. A restart of the framework loses every runner: an `asked` row    *)
(* ends `not_run` (interrupted, nothing sent), and a `running` row is     *)
(* settled from the host later. The wake is a Mailbox message keyed by    *)
(* the job: told until the row is marked woken, so at least once, and    *)
(* the key drops a repeat, so the starter is woken exactly once.          *)
(*                                                                         *)
(* Once its end was read, the host may remove the job's files: the row   *)
(* is the only record of the end from then on.                            *)
(*                                                                         *)
(* The host work (F-728): `Jobs` reads an owed row's job on its host in a *)
(* process of its own, one such work at a time, so its own process        *)
(* answers every read while a host is slow (`ReadsAnswered`). The work    *)
(* sends what it read to `Jobs` as a message (`sent`), which `Jobs`       *)
(* records only from the work it started in its current life, and only   *)
(* on a row that holds no end: a result that arrives after a restart is   *)
(* stale and dropped, and one that arrives late applies once (`OneEnd`).  *)
(* A restart ends the work and cuts a read under way; a message already  *)
(* sent is not taken back.                                                 *)
(*                                                                         *)
(* Models: CodingAgentFramework.Jobs.start/6, read/2, cancel/2, the       *)
(* end's wake (`:on_end`), and the settle's host work (its worker and the  *)
(* `:worked` write), with CodingAgentFramework.Jobs.Table's live-key      *)
(* index. Left out: the copy, the lease, the fetch (Copy.tla,             *)
(* Schedule.tla), the clone's drop (Clone.tla), and the queue (F-577).     *)
(*                                                                         *)
(* Break: "none" is the design. "TwoLive": the start checks the runners   *)
(* in memory, not the table, so after a restart a running row's key is   *)
(* free again. "LostEnd": the host removes the job's files once the work *)
(* read them, before the row holds the end, and a read answers from the  *)
(* message on its way; a restart makes it stale, and the host, its files *)
(* removed, reads `host_lost`. "InProcess": the work runs in `Jobs`' own  *)
(* process, as before F-728, so no read is answered while it waits on the *)
(* host. "Unchecked": a result is recorded whatever life sent it and      *)
(* whatever the row holds, so a late one ends the row a second time.      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Ids,          \* the job ids a start may make
    Keys,         \* the clients' keys
    MaxRestarts,  \* restarts of the framework
    Readers,      \* the jobs a client may read, to keep the state count small
    Break         \* "none", "TwoLive", "LostEnd", "InProcess" or "Unchecked"

ASSUME Break \in {"none", "TwoLive", "LostEnd", "InProcess", "Unchecked"}

Reasons == {"done", "failed", "timeout", "canceled", "host_lost", "not_run"}
None == "none"

VARIABLES
    row,       \* the table, durable: [state, key, reason, woke]
    runners,   \* in memory: the ids whose runner lives
    work,      \* in memory: the job the host work reads, or None
    sent,      \* the work's results on their way to `Jobs`: <<job, end, life>>
    host,      \* the host: "idle", "running", "exit", "gone" (no exit file)
    hostEnd,   \* the exit file's end, once the host wrote one
    answered,  \* ghost: the ids a start answered
    ends,      \* ghost: how many times each row was given an end
    seen,      \* ghost: the ends a client read of each job
    mailbox,   \* Mailbox's keys `job:<id>:ended`, durable
    delivered, \* ghost: how many wakes reached each starter
    asking,    \* the job a client asked to read and `Jobs` has not answered, or None
    restarts

vars == <<row, runners, work, sent, host, hostEnd, answered, ends, seen, mailbox, delivered,
          asking, restarts>>

Messages == Ids \X Reasons \X (0..MaxRestarts)

Live(j) == row[j].state \in {"asked", "running"}

Init ==
    /\ row = [j \in Ids |-> [state |-> None, key |-> None, reason |-> None, woke |-> FALSE]]
    /\ runners = {}
    /\ work = None
    /\ sent = {}
    /\ host = [j \in Ids |-> "idle"]
    /\ hostEnd = [j \in Ids |-> None]
    /\ answered = {}
    /\ ends = [j \in Ids |-> 0]
    /\ seen = [j \in Ids |-> {}]
    /\ mailbox = {}
    /\ delivered = [j \in Ids |-> 0]
    /\ asking = None
    /\ restarts = 0

\* The one write of a row's end.
EndRow(j, r) ==
    /\ row' = [row EXCEPT ![j].state = "ended", ![j].reason = r]
    /\ ends' = [ends EXCEPT ![j] = @ + 1]

\* The key's check, the row's write and the answer are one step. Under TwoLive the check reads
\* the runners in memory.
Start(k, j) ==
    /\ row[j].state = None
    /\ IF Break = "TwoLive"
          THEN ~\E i \in runners : row[i].key = k /\ Live(i)
          ELSE ~\E i \in Ids : row[i].key = k /\ Live(i)
    /\ row' = [row EXCEPT ![j] = [state |-> "asked", key |-> k, reason |-> None, woke |-> FALSE]]
    /\ runners' = runners \cup {j}
    /\ answered' = answered \cup {j}
    /\ UNCHANGED <<work, sent, host, hostEnd, ends, seen, mailbox, delivered, asking, restarts>>

\* The runner sends the job, only while its row is still `asked`.
Send(j) ==
    /\ j \in runners /\ row[j].state = "asked"
    /\ row' = [row EXCEPT ![j].state = "running"]
    /\ host' = [host EXCEPT ![j] = "running"]
    /\ UNCHANGED <<runners, work, sent, hostEnd, answered, ends, seen, mailbox, delivered,
                   asking, restarts>>

\* The command exits, or the wrapper's timer ends it: the exit file holds its end.
Finish(j, r) ==
    /\ host[j] = "running" /\ hostEnd[j] = None
    /\ host' = [host EXCEPT ![j] = "exit"]
    /\ hostEnd' = [hostEnd EXCEPT ![j] = r]
    /\ UNCHANGED <<row, runners, work, sent, answered, ends, seen, mailbox, delivered, asking,
                   restarts>>

\* The host restarts under a running job: it ends with no exit file.
HostDown(j) ==
    /\ host[j] = "running"
    /\ host' = [host EXCEPT ![j] = "gone"]
    /\ UNCHANGED <<row, runners, work, sent, hostEnd, answered, ends, seen, mailbox, delivered,
                   asking, restarts>>

\* A cancel by id: an `asked` row sent nothing and ends at once; a running job is ended on its
\* host, which writes `canceled` unless its own end came first.
Cancel(j) ==
    \/ /\ row[j].state = "asked"
       /\ EndRow(j, "canceled")
       /\ UNCHANGED <<runners, work, sent, host, hostEnd, answered, seen, mailbox, delivered,
                      asking, restarts>>
    \/ /\ row[j].state = "running" /\ host[j] = "running"
       /\ Finish(j, "canceled")

\* The settle starts the host work for a row owed its end: one work at a time. The work hands
\* its result to `Jobs` by a call and waits for its answer, so no result of this life is still
\* on its way when the next work starts. A work that reads its job live changes nothing, so
\* only one that will read it dead is modeled; it may wait on the host for any time first.
WorkStart(j) ==
    /\ work = None /\ row[j].state = "running" /\ host[j] \in {"exit", "gone"}
    /\ ~\E m \in sent : m[3] = restarts
    /\ work' = j
    /\ UNCHANGED <<row, runners, sent, host, hostEnd, answered, ends, seen, mailbox, delivered,
                   asking, restarts>>

\* The work reads the job dead on its host and sends the end to `Jobs`, named by the life that
\* started the work. Under LostEnd the host may remove the job's files at once.
WorkRead(j) ==
    /\ work = j /\ host[j] \in {"exit", "gone"}
    /\ LET r == IF host[j] = "gone" THEN "host_lost" ELSE hostEnd[j] IN
         sent' = sent \cup {<<j, r, restarts>>}
    /\ work' = None
    /\ IF Break = "LostEnd"
          THEN host' \in {host, [host EXCEPT ![j] = "gone"]}
          ELSE UNCHANGED host
    /\ UNCHANGED <<row, runners, hostEnd, answered, ends, seen, mailbox, delivered, asking,
                   restarts>>

\* `Jobs` takes a result: the row's end, once, only from a work of its current life and only on
\* a row that holds none. Any other result is stale and dropped. The host may then remove the
\* job's files. Under Unchecked every result is recorded.
Record(m) ==
    /\ m \in sent
    /\ sent' = sent \ {m}
    /\ LET j == m[1] IN
         IF Break = "Unchecked" \/ (m[3] = restarts /\ row[j].state = "running")
            THEN /\ EndRow(j, m[2])
                 /\ host' \in {host, [host EXCEPT ![j] = "gone"]}
            ELSE UNCHANGED <<row, ends, host>>
    /\ UNCHANGED <<runners, work, hostEnd, answered, seen, mailbox, delivered, asking,
                   restarts>>

\* A client asks to read a job by id.
Ask(j) ==
    /\ j \in answered \cap Readers /\ asking = None
    /\ asking' = j
    /\ UNCHANGED <<row, runners, work, sent, host, hostEnd, answered, ends, seen, mailbox,
                   delivered, restarts>>

\* `Jobs` answers the read from the row, or under LostEnd also from a result on its way. Under
\* InProcess its own process runs the work, so it answers only once the work is done.
Answer(j) ==
    /\ asking = j
    /\ Break = "InProcess" => work = None
    /\ asking' = None
    /\ LET onItsWay == {m[2] : m \in {m \in sent : m[1] = j}}
           r == IF row[j].state = "ended" THEN {row[j].reason}
                ELSE IF Break = "LostEnd" THEN onItsWay ELSE {}
       IN seen' = [seen EXCEPT ![j] = @ \cup r]
    /\ UNCHANGED <<row, runners, work, sent, host, hostEnd, answered, ends, mailbox, delivered,
                   restarts>>

\* The wake: a Mailbox message keyed by the job, stored once whatever the repeats.
Tell(j) ==
    /\ row[j].state = "ended" /\ ~row[j].woke
    /\ mailbox' = mailbox \cup {j}
    /\ delivered' = [delivered EXCEPT ![j] = IF j \in mailbox THEN @ ELSE @ + 1]
    /\ UNCHANGED <<row, runners, work, sent, host, hostEnd, answered, ends, seen, asking,
                   restarts>>

\* The row is marked woken once Mailbox took the message: no tell after it.
Woken(j) ==
    /\ j \in mailbox /\ ~row[j].woke
    /\ row' = [row EXCEPT ![j].woke = TRUE]
    /\ UNCHANGED <<runners, work, sent, host, hostEnd, answered, ends, seen, mailbox, delivered,
                   asking, restarts>>

\* A restart loses every runner, the work and the reads under way. An `asked` row sent nothing:
\* it ends `not_run` (interrupted). A running row stays, owed its end, read from the host later.
\* A result already sent is not taken back: it arrives stale.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ runners' = {}
    /\ work' = None
    /\ asking' = None
    /\ row' = [j \in Ids |->
                 IF row[j].state = "asked"
                    THEN [row[j] EXCEPT !.state = "ended", !.reason = "not_run"]
                    ELSE row[j]]
    /\ ends' = [j \in Ids |-> IF row[j].state = "asked" THEN ends[j] + 1 ELSE ends[j]]
    /\ UNCHANGED <<sent, host, hostEnd, answered, seen, mailbox, delivered>>

\* A runner ends with its row's end read (or its call gave up): it is gone from memory.
RunnerEnds(j) ==
    /\ j \in runners /\ row[j].state # "asked"
    /\ runners' = runners \ {j}
    /\ UNCHANGED <<row, work, sent, host, hostEnd, answered, ends, seen, mailbox, delivered,
                   asking, restarts>>

Next ==
    \/ \E k \in Keys, j \in Ids : Start(k, j)
    \/ \E j \in Ids :
         \/ Send(j) \/ HostDown(j) \/ Cancel(j) \/ WorkStart(j) \/ WorkRead(j)
         \/ Ask(j) \/ Answer(j) \/ Tell(j) \/ Woken(j) \/ RunnerEnds(j)
         \/ \E r \in {"done", "failed", "timeout"} : Finish(j, r)
    \/ \E m \in sent : Record(m)
    \/ Restart

\* The host's timer ends every job; `Jobs` reads every end, records it, tells it, and answers
\* every read.
Fairness ==
    /\ \A m \in Messages : WF_vars(Record(m))
    /\ \A j \in Ids :
        /\ WF_vars(Send(j))
        /\ WF_vars(Finish(j, "timeout"))
        /\ WF_vars(WorkStart(j))
        /\ WF_vars(WorkRead(j))
        /\ WF_vars(Answer(j))
        /\ WF_vars(Tell(j))
        /\ WF_vars(Woken(j))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------

TypeOK ==
    /\ \A j \in Ids :
         /\ row[j].state \in {None, "asked", "running", "ended"}
         /\ row[j].key \in Keys \cup {None}
         /\ row[j].reason \in Reasons \cup {None}
         /\ row[j].woke \in BOOLEAN
    /\ runners \subseteq Ids
    /\ work \in Ids \cup {None}
    /\ sent \subseteq Messages
    /\ asking \in Ids \cup {None}
    /\ host \in [Ids -> {"idle", "running", "exit", "gone"}]
    /\ answered \subseteq Ids
    /\ mailbox \subseteq Ids
    /\ restarts \in 0..MaxRestarts

\* At most one live job per key.
OneLivePerKey == \A i, j \in Ids : i # j /\ Live(i) /\ Live(j) => row[i].key # row[j].key

\* The start answered the id before anything of the job ran.
AnsweredFirst == \A j \in Ids : host[j] # "idle" => j \in answered

\* Every job ends once, with one reason.
OneEnd ==
    \A j \in Ids :
        /\ ends[j] <= 1
        /\ row[j].state = "ended" <=> row[j].reason \in Reasons

\* An end read after a restart equals the end read before it: every read of a job agrees.
EndKept == \A j \in Ids : Cardinality(seen[j]) <= 1

\* The starter is woken exactly once, and only by an end.
WakeOnce == \A j \in Ids : delivered[j] <= 1 /\ (j \in mailbox => row[j].state = "ended")

\* The bound: a read is answered in any state of the host work, so it never waits on a host.
ReadsAnswered == asking # None => ENABLED Answer(asking)

\* Every read asked is answered.
EveryReadAnswered == \A j \in Ids : asking = j ~> asking # j

\* Every job started ends, and wakes its starter.
EveryRunEnds == \A j \in Ids : row[j].state = "asked" ~> (row[j].state = "ended" /\ row[j].woke)

=============================================================================
