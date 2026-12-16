----------------------------- MODULE StartQueue -----------------------------
(***************************************************************************)
(* A delegate's start whose lease is queued, through restarts of           *)
(* Delegates (F-646). A start is accepted with its row written first, as   *)
(* starting, and its lease asked. Granted at once, the call of Sessions    *)
(* begins. Queued, the row keeps the start's request, and Delegates waits  *)
(* for the lease's one more answer in memory. Granted later, the request   *)
(* is cleared from the row in the step that hands the call to a task.      *)
(*                                                                         *)
(* A restart of Delegates empties its memory: the waits for leases, the    *)
(* answers in its mailbox, and the tasks that had not yet sent their call. *)
(* The Scheduler sees its requester die and refuses its queued requests    *)
(* `caller_gone`, at any later step. At its start Delegates takes up every *)
(* starting row that still keeps its request: it asks the lease again      *)
(* under the row's own request id, with the time of its first ask. The     *)
(* Scheduler answers the lease granted under that id, or re-points the     *)
(* entry it still holds, or queues it again ordered by that first ask.     *)
(*                                                                         *)
(* A second start of a name whose row is starting answers that row and     *)
(* writes nothing.                                                         *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Delegates  start_delegate/7 (its row, its lease asked, the request    *)
(*              kept on a queued row), the lease's answer, the take-up at  *)
(*              init, the settle of a starting row (by Sessions' row of    *)
(*              its call, else refused `interrupted`), the again answer,   *)
(*              and the notice of the outcome (`tell`);                    *)
(*   Delegates.Table  the row's status, its kept request and its mark;     *)
(*   Scheduler  request/3 (a lease granted under an id is answered again,  *)
(*              a queued entry is re-pointed to its new requester, `first` *)
(*              orders a request asked again by its first ask), the grant  *)
(*              in order, and the refusal of a dead requester's entry;     *)
(*   Sessions   a call it takes, which writes its agent row and starts the *)
(*              session or refuses it.                                     *)
(*                                                                         *)
(* Left abstract: the account and the project checks, Mailbox's brief,     *)
(* the deadline (Settled may fire once nothing of the row's call waits),   *)
(* a caller's own timeout (Delegate.tla's and StartAnswer.tla's), and the  *)
(* queue's classes and modules (one module here).                          *)
(*                                                                         *)
(* Invariants: NotLost (a start is refused `interrupted` only once its     *)
(* lease was granted and its call handed to a task: a queued start is      *)
(* never lost to a restart), KeptIsWaited (while Delegates runs, a row     *)
(* that keeps its request has a wait in memory), OneLive (at most one      *)
(* live row per name) and KeepsPlace (the Scheduler never grants a request *)
(* while one first asked earlier waits). Property: Told (every accepted    *)
(* start leaves starting, and its parent is told).                         *)
(*                                                                         *)
(* Breaks: RestartForgets takes up nothing at the start (the behavior      *)
(* before F-646): NotLost. SecondStart writes a second row for a start of  *)
(* a name already starting: OneLive. NewPlace asks again with no first     *)
(* ask's time: KeepsPlace.                                                 *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Names,        \* the delegates' names
    MaxStarts,    \* starts made of each name, again answers among them
    MaxRows,      \* rows written in all
    Seats,        \* leases the Scheduler may hold at once
    MaxRestarts,  \* restarts of Delegates
    Break         \* "none", or one of Breaks

Breaks == {"RestartForgets", "SecondStart", "NewPlace"}

ASSUME Break \in Breaks \cup {"none"}
ASSUME MaxStarts \in Nat /\ MaxRows \in Nat /\ Seats \in Nat /\ MaxRestarts \in Nat

Rows == 1..MaxRows
Status == {"none", "starting", "running", "refused", "ended"}
Reason == {"none", "lease", "sessions", "interrupted"}

VARIABLES
    up,        \* Delegates runs
    gen,       \* Delegates' life: a requester the Scheduler holds is this one or a dead one
    restarts,
    clock,     \* the time of each ask, as a count
    starts,    \* name -> starts made of it
    nrows,     \* rows written
    row,       \* table: row -> its record
    mem,       \* Delegates' memory: rows that wait for a queued lease's answer
    msgs,      \* Delegates' mailbox: <<row, answer>> of a queued lease
    calls,     \* Delegates' memory: rows whose call of Sessions a task holds
    queue,     \* the Scheduler's queue, in memory: [r, by, at]
    lease,     \* the Scheduler's table: rows a lease was granted to
    smail,     \* Sessions' mailbox: rows whose call it has not taken
    jumped     \* ghost: a grant passed a request first asked earlier

vars == <<up, gen, restarts, clock, starts, nrows, row, mem, msgs, calls, queue, lease, smail,
          jumped>>

\* A row: its name and status, the reason it was refused, whether it keeps
\* its request (queued, its call not handed on), its parent's mark, its
\* first ask's time, and ghosts: its call handed to a task, sent, taken by
\* Sessions with what Sessions decided, and the notices told.
None == [name |-> "none", st |-> "none", reason |-> "none", kept |-> FALSE, owed |-> FALSE,
         first |-> 0, called |-> FALSE, sent |-> FALSE, reached |-> FALSE, out |-> "none",
         told |-> 0]

Live == {"starting", "running"}
Holding == {r \in lease : row[r].st \in Live}
Free == Cardinality(Holding) < Seats

Init ==
    /\ up = TRUE /\ gen = 0 /\ restarts = 0 /\ clock = 0
    /\ starts = [n \in Names |-> 0]
    /\ nrows = 0
    /\ row = [r \in Rows |-> None]
    /\ mem = {} /\ msgs = {} /\ calls = {} /\ queue = {} /\ lease = {} /\ smail = {}
    /\ jumped = FALSE

-----------------------------------------------------------------------------
(* Delegates *)

\* A start of n. With a row of n starting or running, it answers that row
\* and writes nothing (again, or already). Else the row is written, its
\* parent owed the outcome, and its lease asked: granted at once while a
\* seat is free and nothing waits, the call goes to a task; else queued, the
\* row keeps the request and Delegates waits. SecondStart writes a new row
\* over a starting one.
Start(n) ==
    /\ up /\ starts[n] < MaxStarts
    /\ starts' = [starts EXCEPT ![n] = @ + 1]
    /\ LET live == {r \in Rows : row[r].name = n /\ row[r].st \in Live}
           again == \E r \in live : Break # "SecondStart" \/ row[r].st = "running"
       IN IF live # {} /\ again
            THEN UNCHANGED <<clock, nrows, row, mem, calls, queue, lease>>
            ELSE /\ nrows < MaxRows
                 /\ LET i == nrows + 1
                        now == clock + 1
                        base == [None EXCEPT !.name = n, !.st = "starting", !.owed = TRUE,
                                             !.first = now]
                    IN /\ nrows' = i /\ clock' = now
                       /\ IF Free /\ queue = {}
                            THEN /\ row' = [row EXCEPT ![i] = [base EXCEPT !.called = TRUE]]
                                 /\ lease' = lease \cup {i}
                                 /\ calls' = calls \cup {i}
                                 /\ UNCHANGED <<mem, queue>>
                            ELSE /\ row' = [row EXCEPT ![i] = [base EXCEPT !.kept = TRUE]]
                                 /\ queue' = queue \cup {[r |-> i, by |-> gen, at |-> now]}
                                 /\ mem' = mem \cup {i}
                                 /\ UNCHANGED <<lease, calls>>
    /\ UNCHANGED <<up, gen, restarts, msgs, smail, jumped>>

\* The queued lease's one more answer. Granted: the request is cleared from
\* the row and the call goes to a task, in one step. Refused: the row is
\* refused with the lease's reason.
LeaseAnswered(r, a) ==
    /\ up /\ <<r, a>> \in msgs /\ r \in mem
    /\ msgs' = msgs \ {<<r, a>>}
    /\ mem' = mem \ {r}
    /\ IF a = "ok"
         THEN /\ row' = [row EXCEPT ![r].kept = FALSE, ![r].called = TRUE]
              /\ calls' = calls \cup {r}
         ELSE /\ row' = [row EXCEPT ![r].kept = FALSE, ![r].st = "refused",
                                    ![r].reason = "lease"]
              /\ UNCHANGED calls
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, queue, lease, smail, jumped>>

\* The task sends its call to Sessions' mailbox.
Send(r) ==
    /\ r \in calls /\ ~row[r].sent
    /\ row' = [row EXCEPT ![r].sent = TRUE]
    /\ smail' = smail \cup {r}
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, mem, msgs, calls, queue, lease, jumped>>

\* Sessions' answer reaches the task: the row runs or is refused.
Answered(r) ==
    /\ up /\ r \in calls /\ row[r].reached
    /\ calls' = calls \ {r}
    /\ row' = [row EXCEPT ![r].st = IF row[r].out = "running" THEN "running" ELSE "refused",
                          ![r].reason = IF row[r].out = "running" THEN "none" ELSE "sessions"]
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, mem, msgs, queue, lease, smail, jumped>>

\* A starting row with no wait and no call under way, and nothing of its call
\* in Sessions' mailbox: settled by Sessions' row of its call, or, with none
\* by its deadline, refused `interrupted`.
Settled(r) ==
    /\ up /\ row[r].st = "starting"
    /\ r \notin mem \cup calls \cup smail
    /\ row' = [row EXCEPT
                 ![r].st = IF row[r].reached /\ row[r].out = "running" THEN "running"
                           ELSE "refused",
                 ![r].reason = CASE row[r].reached /\ row[r].out = "running" -> "none"
                                 [] row[r].reached -> "sessions"
                                 [] OTHER -> "interrupted",
                 ![r].kept = FALSE]
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, mem, msgs, calls, queue, lease, smail,
                   jumped>>

\* Once the row has left starting with nothing under way, its parent is told.
Tell(r) ==
    /\ up /\ row[r].owed /\ row[r].st \in {"running", "refused", "ended"}
    /\ r \notin mem \cup calls
    /\ row' = [row EXCEPT ![r].owed = FALSE, ![r].told = @ + 1]
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, mem, msgs, calls, queue, lease, smail,
                   jumped>>

\* A running delegate ends, and its seat frees.
End(r) ==
    /\ row[r].st = "running"
    /\ row' = [row EXCEPT ![r].st = "ended"]
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, mem, msgs, calls, queue, lease, smail,
                   jumped>>

\* Delegates dies: its memory, its mailbox and its tasks go. A call a task
\* already sent waits in Sessions' mailbox, which is another process's.
Restart ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ gen' = gen + 1 /\ restarts' = restarts + 1
    /\ mem' = {} /\ msgs' = {}
    /\ calls' = {}
    /\ UNCHANGED <<clock, starts, nrows, row, queue, lease, smail, jumped>>

\* Delegates starts. Before its first settle it takes up every starting row
\* that keeps its request (RestartForgets: none).
Kept == {r \in Rows : row[r].st = "starting" /\ row[r].kept}

Up ==
    /\ ~up /\ up' = TRUE
    /\ LET k == IF Break = "RestartForgets" THEN {} ELSE Kept
           granted == k \cap lease
           waiting == k \ lease
       IN /\ row' = [r \in Rows |-> IF r \in granted
                                       THEN [row[r] EXCEPT !.kept = FALSE, !.called = TRUE]
                                       ELSE row[r]]
          /\ calls' = granted
          /\ mem' = waiting
          /\ queue' = {[e EXCEPT !.by = IF e.r \in waiting THEN gen ELSE e.by] : e \in queue}
                      \cup {[r |-> r, by |-> gen,
                             at |-> IF Break = "NewPlace" THEN clock + r ELSE row[r].first] :
                            r \in {w \in waiting : \A e \in queue : e.r # w}}
          /\ clock' = IF Break = "NewPlace" THEN clock + MaxRows ELSE clock
    /\ UNCHANGED <<gen, restarts, starts, nrows, msgs, lease, smail, jumped>>

-----------------------------------------------------------------------------
(* The Scheduler and Sessions *)

First(q) == {e \in q : \A f \in q : e.at <= f.at}

\* The queue's first request, its requester alive, while a seat is free: the
\* lease is written, and its answer sent to the requester.
Grant(e) ==
    /\ up /\ e \in queue /\ e.by = gen /\ Free
    /\ e \in First(queue)
    /\ jumped' = (jumped \/ \E f \in queue : row[f.r].first < row[e.r].first)
    /\ queue' = queue \ {e}
    /\ lease' = lease \cup {e.r}
    /\ msgs' = msgs \cup {<<e.r, "ok">>}
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, row, mem, calls, smail>>

\* A queued request waited its class's longest wait.
Refuse(e) ==
    /\ up /\ e \in queue /\ e.by = gen
    /\ queue' = queue \ {e}
    /\ msgs' = msgs \cup {<<e.r, "refused">>}
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, row, mem, calls, lease, smail, jumped>>

\* The requester of a queued entry died: it is refused `caller_gone`, which
\* no one reads.
Down(e) ==
    /\ e \in queue /\ e.by # gen
    /\ queue' = queue \ {e}
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, row, mem, msgs, calls, lease, smail,
                   jumped>>

\* Sessions takes a call: its agent row is written, and the session starts
\* or is refused.
Take(r) ==
    /\ r \in smail
    /\ smail' = smail \ {r}
    /\ \E out \in {"running", "refused"} :
         row' = [row EXCEPT ![r].reached = TRUE, ![r].out = out]
    /\ UNCHANGED <<up, gen, restarts, clock, starts, nrows, mem, msgs, calls, queue, lease, jumped>>

Next ==
    \/ \E n \in Names : Start(n)
    \/ \E r \in Rows, a \in {"ok", "refused"} : LeaseAnswered(r, a)
    \/ \E r \in Rows : Send(r) \/ Answered(r) \/ Settled(r) \/ Tell(r) \/ End(r) \/ Take(r)
    \/ \E e \in queue : Grant(e) \/ Refuse(e) \/ Down(e)
    \/ Restart \/ Up

\* Every step but a start, a restart and a refusal at a class's wait is
\* fair.
Fair ==
    /\ \A r \in Rows, a \in {"ok", "refused"} : WF_vars(LeaseAnswered(r, a))
    /\ \A r \in Rows : WF_vars(Send(r)) /\ WF_vars(Answered(r)) /\ WF_vars(Settled(r))
                       /\ WF_vars(Tell(r)) /\ WF_vars(End(r)) /\ WF_vars(Take(r))
    /\ WF_vars(\E e \in queue : Grant(e))
    /\ WF_vars(\E e \in queue : Down(e))
    /\ WF_vars(Up)

Spec == Init /\ [][Next]_vars /\ Fair

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ row \in [Rows -> [name : Names \cup {"none"}, st : Status, reason : Reason,
                         kept : BOOLEAN, owed : BOOLEAN, first : Nat, called : BOOLEAN,
                         sent : BOOLEAN, reached : BOOLEAN, out : {"none", "running", "refused"},
                         told : Nat]]
    /\ mem \subseteq Rows /\ calls \subseteq Rows /\ lease \subseteq Rows /\ smail \subseteq Rows

\* A start is refused `interrupted` only once its lease was granted and its
\* call handed to a task: a queued start is never lost to a restart.
NotLost == \A r \in Rows : row[r].reason = "interrupted" => row[r].called

\* While Delegates runs, a row that keeps its request has a wait in memory.
KeptIsWaited == up => \A r \in Kept : r \in mem

\* At most one live row per name.
OneLive == \A n \in Names : Cardinality({r \in Rows : row[r].name = n /\ row[r].st \in Live}) <= 1

\* A restart keeps a request's place: no grant passes one first asked earlier.
KeepsPlace == ~jumped

\* A notice is told once.
ToldOnce == \A r \in Rows : row[r].told <= 1

\* Every accepted start leaves starting, and its parent is told.
Told == \A r \in Rows : row[r].st = "starting" ~> (row[r].st # "starting" /\ ~row[r].owed)

=============================================================================
