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
(* Models: CodingAgentFramework.Jobs.start/6, read/2, cancel/2, and the   *)
(* end's wake (`:on_end`), with CodingAgentFramework.Jobs.Table's live-key *)
(* index. Left out: the copy, the lease, the fetch (Copy.tla,             *)
(* Schedule.tla), and the queue (F-577).                                   *)
(*                                                                         *)
(* Break: "none" is the design. "TwoLive": the start checks the runners   *)
(* in memory, not the table, so after a restart a running row's key is   *)
(* free again. "LostEnd": the end read is kept in memory and written to  *)
(* the row later, and a read answers from memory; a restart between the  *)
(* two loses it, and the host, its files removed, reads `host_lost`.      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Ids,          \* the job ids a start may make
    Keys,         \* the clients' keys
    MaxRestarts,  \* restarts of the framework
    Break         \* "none", "TwoLive" or "LostEnd"

ASSUME Break \in {"none", "TwoLive", "LostEnd"}

Reasons == {"done", "failed", "timeout", "canceled", "host_lost", "not_run"}
None == "none"

VARIABLES
    row,       \* the table, durable: [state, key, reason, woke]
    runners,   \* in memory: the ids whose runner lives
    cache,     \* in memory: an end read and not yet written (LostEnd only)
    host,      \* the host: "idle", "running", "exit", "gone" (no exit file)
    hostEnd,   \* the exit file's end, once the host wrote one
    answered,  \* ghost: the ids a start answered
    ends,      \* ghost: how many times each row was given an end
    seen,      \* ghost: the ends a client read of each job
    mailbox,   \* Mailbox's keys `job:<id>:ended`, durable
    delivered, \* ghost: how many wakes reached each starter
    restarts

vars == <<row, runners, cache, host, hostEnd, answered, ends, seen, mailbox, delivered,
          restarts>>

Live(j) == row[j].state \in {"asked", "running"}

Init ==
    /\ row = [j \in Ids |-> [state |-> None, key |-> None, reason |-> None, woke |-> FALSE]]
    /\ runners = {}
    /\ cache = [j \in Ids |-> None]
    /\ host = [j \in Ids |-> "idle"]
    /\ hostEnd = [j \in Ids |-> None]
    /\ answered = {}
    /\ ends = [j \in Ids |-> 0]
    /\ seen = [j \in Ids |-> {}]
    /\ mailbox = {}
    /\ delivered = [j \in Ids |-> 0]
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
    /\ UNCHANGED <<cache, host, hostEnd, ends, seen, mailbox, delivered, restarts>>

\* The runner sends the job, only while its row is still `asked`.
Send(j) ==
    /\ j \in runners /\ row[j].state = "asked"
    /\ row' = [row EXCEPT ![j].state = "running"]
    /\ host' = [host EXCEPT ![j] = "running"]
    /\ UNCHANGED <<runners, cache, hostEnd, answered, ends, seen, mailbox, delivered, restarts>>

\* The command exits, or the wrapper's timer ends it: the exit file holds its end.
Finish(j, r) ==
    /\ host[j] = "running" /\ hostEnd[j] = None
    /\ host' = [host EXCEPT ![j] = "exit"]
    /\ hostEnd' = [hostEnd EXCEPT ![j] = r]
    /\ UNCHANGED <<row, runners, cache, answered, ends, seen, mailbox, delivered, restarts>>

\* The host restarts under a running job: it ends with no exit file.
HostDown(j) ==
    /\ host[j] = "running"
    /\ host' = [host EXCEPT ![j] = "gone"]
    /\ UNCHANGED <<row, runners, cache, hostEnd, answered, ends, seen, mailbox, delivered,
                   restarts>>

\* A cancel by id: an `asked` row sent nothing and ends at once; a running job is ended on its
\* host, which writes `canceled` unless its own end came first.
Cancel(j) ==
    \/ /\ row[j].state = "asked"
       /\ EndRow(j, "canceled")
       /\ UNCHANGED <<runners, cache, host, hostEnd, answered, seen, mailbox, delivered,
                      restarts>>
    \/ /\ row[j].state = "running" /\ host[j] = "running"
       /\ Finish(j, "canceled")

\* `Jobs` reads the job dead on its host and writes its end to the row, once. The host may then
\* remove the job's files. Under LostEnd the end is kept in memory only.
ReadEnd(j) ==
    /\ row[j].state = "running" /\ host[j] \in {"exit", "gone"} /\ cache[j] = None
    /\ LET r == IF host[j] = "gone" THEN "host_lost" ELSE hostEnd[j] IN
         IF Break = "LostEnd"
            THEN /\ cache' = [cache EXCEPT ![j] = r]
                 /\ UNCHANGED <<row, ends>>
            ELSE /\ EndRow(j, r)
                 /\ UNCHANGED cache
    /\ host' \in {host, [host EXCEPT ![j] = "gone"]}
    /\ UNCHANGED <<runners, hostEnd, answered, seen, mailbox, delivered, restarts>>

\* LostEnd only: the end kept in memory reaches the row.
Flush(j) ==
    /\ cache[j] # None /\ row[j].state = "running"
    /\ EndRow(j, cache[j])
    /\ cache' = [cache EXCEPT ![j] = None]
    /\ UNCHANGED <<runners, host, hostEnd, answered, seen, mailbox, delivered, restarts>>

\* The client reads the job by id: the row's end, or under LostEnd the one in memory.
Read(j) ==
    /\ j \in answered
    /\ LET r == IF row[j].state = "ended" THEN row[j].reason ELSE cache[j] IN
         /\ r # None
         /\ seen' = [seen EXCEPT ![j] = @ \cup {r}]
    /\ UNCHANGED <<row, runners, cache, host, hostEnd, answered, ends, mailbox, delivered,
                   restarts>>

\* The wake: a Mailbox message keyed by the job, stored once whatever the repeats.
Tell(j) ==
    /\ row[j].state = "ended" /\ ~row[j].woke
    /\ mailbox' = mailbox \cup {j}
    /\ delivered' = [delivered EXCEPT ![j] = IF j \in mailbox THEN @ ELSE @ + 1]
    /\ UNCHANGED <<row, runners, cache, host, hostEnd, answered, ends, seen, restarts>>

\* The row is marked woken once Mailbox took the message: no tell after it.
Woken(j) ==
    /\ j \in mailbox /\ ~row[j].woke
    /\ row' = [row EXCEPT ![j].woke = TRUE]
    /\ UNCHANGED <<runners, cache, host, hostEnd, answered, ends, seen, mailbox, delivered,
                   restarts>>

\* A restart loses every runner and what is in memory. An `asked` row sent nothing: it ends
\* `not_run` (interrupted). A running row stays, owed its end, read from the host later.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ runners' = {}
    /\ cache' = [j \in Ids |-> None]
    /\ row' = [j \in Ids |->
                 IF row[j].state = "asked"
                    THEN [row[j] EXCEPT !.state = "ended", !.reason = "not_run"]
                    ELSE row[j]]
    /\ ends' = [j \in Ids |-> IF row[j].state = "asked" THEN ends[j] + 1 ELSE ends[j]]
    /\ UNCHANGED <<host, hostEnd, answered, seen, mailbox, delivered>>

\* A runner ends with its row's end read (or its call gave up): it is gone from memory.
RunnerEnds(j) ==
    /\ j \in runners /\ row[j].state # "asked"
    /\ runners' = runners \ {j}
    /\ UNCHANGED <<row, cache, host, hostEnd, answered, ends, seen, mailbox, delivered,
                   restarts>>

Next ==
    \/ \E k \in Keys, j \in Ids : Start(k, j)
    \/ \E j \in Ids :
         \/ Send(j) \/ HostDown(j) \/ Cancel(j) \/ ReadEnd(j) \/ Flush(j) \/ Read(j)
         \/ Tell(j) \/ Woken(j) \/ RunnerEnds(j)
         \/ \E r \in {"done", "failed", "timeout"} : Finish(j, r)
    \/ Restart

\* The host's timer ends every job; `Jobs` reads every end, writes it, and tells it.
Fairness ==
    \A j \in Ids :
        /\ WF_vars(Send(j))
        /\ WF_vars(Finish(j, "timeout"))
        /\ WF_vars(ReadEnd(j))
        /\ WF_vars(Flush(j))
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

\* Every job started ends, and wakes its starter.
EveryRunEnds == \A j \in Ids : row[j].state = "asked" ~> (row[j].state = "ended" /\ row[j].woke)

=============================================================================
