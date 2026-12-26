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
(*              session or refuses it; a call past its deadline with work  *)
(*              owed (F-790's overdue/1), answered unknown after its row   *)
(*              was written, and the settle that reads that row later.     *)
(*                                                                         *)
(* A call's answer at its deadline (F-818). Sessions writes the agent row  *)
(* and holds the process; a later write meets a busy store and is owed;    *)
(* the deadline passes, and the call is answered `{:unknown, :deadline}`.  *)
(* The task gives the call up, and the row stays starting until Sessions'  *)
(* own settle reads its row running or refused (SSettle, then Settled).    *)
(* LateAsBusy reads that answer as `store_busy`, as before F-818: the task *)
(* sends the call again, Sessions refuses it for the name's row it wrote,  *)
(* and the start is refused while its process runs: NoRefusedRuns.         *)
(*                                                                         *)
(* A busy store (F-757) loses a start in two ways, counted as faults.      *)
(* Sessions' first write of a call meets it: Sessions makes nothing and    *)
(* answers so (`store_busy`), and the task that made the call makes it     *)
(* again, under the lease it holds. Or Delegates' memory is put back to    *)
(* before a step that had stored a queued row, and the wait is gone        *)
(* (Forget). Then a settle takes up a starting row that keeps its request  *)
(* and has no wait, as a start of Delegates does (Reask).                  *)
(*                                                                         *)
(* Delegates' start is a step of its own (F-940): what it asks of other    *)
(* parts and writes before its first settle. A busy store leaves the whole *)
(* step owed (UpBusy): Delegates stays up, not ready, and tries it again.  *)
(* Until it is done no start is accepted, no row is settled and no parent  *)
(* is told: a call is answered that the store is busy, and writes nothing. *)
(*                                                                         *)
(* Left abstract: the account and the project checks, Mailbox's brief,     *)
(* the deadline (Settled may fire once nothing of the row's call waits),   *)
(* a caller's own timeout (Delegate.tla's and StartAnswer.tla's), and the  *)
(* queue's classes and modules (one module here).                          *)
(*                                                                         *)
(* Invariants: NotLost (a start is refused `interrupted` only when a       *)
(* restart cut its call: neither a queued start nor one that met a busy    *)
(* store is lost), OneLive (at most one live row per name) and KeepsPlace  *)
(* (the Scheduler never grants a request                                   *)
(* while one first asked earlier waits), NoRefusedRuns (no process of a    *)
(* refused start runs), StaysUp (a busy store never ends Delegates).       *)
(* Property: Told (every accepted start leaves starting, and its parent is *)
(* told).                                                                  *)
(*                                                                         *)
(* Breaks: RestartForgets takes up nothing, at the start or later (as      *)
(* before F-646): NotLost. SecondStart writes a second row for a start of  *)
(* a name already starting: OneLive. NewPlace asks again with no first     *)
(* ask's time: KeepsPlace. BusyUnknown leaves a call that met a busy store *)
(* to its deadline, and NoReask refuses a kept row with no wait there      *)
(* (both the behavior before F-757): NotLost. LateAsBusy (above):          *)
(* NoRefusedRuns. EndOnBusy ends Delegates when its start meets a busy     *)
(* store, as before F-940: StaysUp. CallBeforeReady answers a start before *)
(* Delegates' own is done, as if no row were there: OneLive. DropStart     *)
(* never tries the owed step again: Told.                                  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Names,        \* the delegates' names
    MaxStarts,    \* starts made of each name, again answers among them
    MaxRows,      \* rows written in all
    Seats,        \* leases the Scheduler may hold at once
    MaxRestarts,  \* restarts of Delegates
    MaxFaults,    \* times a busy store loses a call or a wait
    Break         \* "none", or one of Breaks

Breaks == {"RestartForgets", "SecondStart", "NewPlace", "BusyUnknown", "NoReask", "LateAsBusy",
           "EndOnBusy", "CallBeforeReady", "DropStart"}

ASSUME Break \in Breaks \cup {"none"}
ASSUME MaxStarts \in Nat /\ MaxRows \in Nat /\ Seats \in Nat /\ MaxRestarts \in Nat /\ MaxFaults \in Nat

Rows == 1..MaxRows
Status == {"none", "starting", "running", "refused", "ended"}
Reason == {"none", "lease", "sessions", "interrupted"}

VARIABLES
    up,        \* Delegates runs
    ready,     \* its start is done: it serves calls and settles
    fell,      \* ghost: a busy store ended it
    gen,       \* Delegates' life: a requester the Scheduler holds is this one or a dead one
    restarts,
    faults,    \* busy stores met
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

life == <<up, ready, fell>>
vars == <<life, gen, restarts, faults, clock, starts, nrows, row, mem, msgs, calls, queue, lease,
          smail, jumped>>

\* A row: its name and status, the reason it was refused, whether it keeps
\* its request (queued, its call not handed on), its parent's mark, its
\* first ask's time, and ghosts: its call handed to a task, sent, taken by
\* Sessions with what Sessions decided (busy: nothing made; late: its row
\* written, its answer unknown at the deadline), Sessions' agent row of a
\* late call (`srow`: "starting" until Sessions settles it), whether a
\* process of it runs (`runs`), its call cut by a restart, and the notices
\* told.
None == [name |-> "none", st |-> "none", reason |-> "none", kept |-> FALSE, owed |-> FALSE,
         first |-> 0, called |-> FALSE, sent |-> FALSE, reached |-> FALSE, out |-> "none",
         srow |-> "none", runs |-> FALSE, cut |-> FALSE, told |-> 0]

Live == {"starting", "running"}
Holding == {r \in lease : row[r].st \in Live}
Free == Cardinality(Holding) < Seats

Init ==
    /\ up = TRUE /\ ready = TRUE /\ fell = FALSE /\ gen = 0 /\ restarts = 0 /\ faults = 0 /\ clock = 0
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
\* over a starting one. Before Delegates is ready it accepts none;
\* CallBeforeReady accepts it and reads no row.
Start(n) ==
    /\ ready \/ (up /\ Break = "CallBeforeReady")
    /\ starts[n] < MaxStarts
    /\ starts' = [starts EXCEPT ![n] = @ + 1]
    /\ LET live == {r \in Rows : ready /\ row[r].name = n /\ row[r].st \in Live}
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
    /\ UNCHANGED <<life, gen, restarts, faults, msgs, smail, jumped>>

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
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, queue, lease, smail, jumped>>

\* The task sends its call to Sessions' mailbox. LateAsBusy sends it again
\* after a late answer too.
Send(r) ==
    /\ r \in calls
    /\ \/ ~row[r].sent
       \/ row[r].out = "busy" /\ Break # "BusyUnknown"
       \/ row[r].out = "late" /\ Break = "LateAsBusy"
    /\ row' = [row EXCEPT ![r].sent = TRUE, ![r].out = "none"]
    /\ smail' = smail \cup {r}
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, mem, msgs, calls, queue, lease, jumped>>

\* Sessions' answer reaches the task: the row runs or is refused. A busy one
\* made nothing, and the task sends the call again (Send). BusyUnknown gives
\* the call up instead. A late one is given up, and the row stays starting
\* for Settled.
Answered(r) ==
    /\ up /\ r \in calls
    /\ \/ row[r].out \in {"running", "refused"}
       \/ row[r].out = "busy" /\ Break = "BusyUnknown"
       \/ row[r].out = "late" /\ Break # "LateAsBusy"
    /\ calls' = calls \ {r}
    /\ row' = CASE row[r].out = "running" -> [row EXCEPT ![r].st = "running"]
                [] row[r].out = "refused" ->
                     [row EXCEPT ![r].st = "refused", ![r].reason = "sessions"]
                [] OTHER -> row
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, mem, msgs, queue, lease, smail, jumped>>

\* Sessions' row of r's call reads running: it answered so, or it settled a
\* late call's row running.
Ran(x) == x.reached /\ (x.out = "running" \/ x.srow = "running")

\* A starting row with no wait and no call under way, and nothing of its call
\* in Sessions' mailbox: settled by Sessions' row of its call once that row
\* is settled, or, with none by its deadline, refused `interrupted`.
Settled(r) ==
    /\ ready /\ row[r].st = "starting"
    /\ r \notin mem \cup calls \cup smail
    /\ row[r].srow # "starting"
    /\ row[r].kept => Break \in {"NoReask", "RestartForgets"}
    /\ row' = [row EXCEPT
                 ![r].st = IF Ran(row[r]) THEN "running" ELSE "refused",
                 ![r].reason = CASE Ran(row[r]) -> "none"
                                 [] row[r].reached -> "sessions"
                                 [] OTHER -> "interrupted",
                 ![r].kept = FALSE]
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, mem, msgs, calls, queue, lease, smail,
                   jumped>>

\* A settle finds a starting row that keeps its request and has no wait: it
\* asks the lease again as Up does.
Reask(r) ==
    /\ ready /\ row[r].st = "starting" /\ row[r].kept /\ r \notin mem \cup calls
    /\ Break \notin {"NoReask", "RestartForgets"}
    /\ IF r \in lease
         THEN /\ row' = [row EXCEPT ![r].kept = FALSE, ![r].called = TRUE]
              /\ calls' = calls \cup {r}
              /\ UNCHANGED <<mem, queue>>
         ELSE /\ mem' = mem \cup {r}
              /\ queue' = IF \E e \in queue : e.r = r THEN queue
                          ELSE queue \cup {[r |-> r, by |-> gen, at |-> row[r].first]}
              /\ UNCHANGED <<row, calls>>
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, msgs, lease, smail, jumped>>

\* A busy store puts Delegates' memory back to before the step that queued r.
Forget(r) ==
    /\ up /\ r \in mem /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ mem' = mem \ {r}
    /\ UNCHANGED <<life, gen, restarts, clock, starts, nrows, row, msgs, calls, queue, lease, smail,
                   jumped>>

\* A lease's answer with no wait for it is dropped.
Drop(r, a) ==
    /\ up /\ <<r, a>> \in msgs /\ r \notin mem
    /\ msgs' = msgs \ {<<r, a>>}
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, row, mem, calls, queue, lease,
                   smail, jumped>>

\* Once the row has left starting with nothing under way, its parent is told.
Tell(r) ==
    /\ ready /\ row[r].owed /\ row[r].st \in {"running", "refused", "ended"}
    /\ r \notin mem \cup calls
    /\ row' = [row EXCEPT ![r].owed = FALSE, ![r].told = @ + 1]
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, mem, msgs, calls, queue, lease, smail,
                   jumped>>

\* A running delegate ends, and its seat frees.
End(r) ==
    /\ row[r].st = "running"
    /\ row' = [row EXCEPT ![r].st = "ended", ![r].runs = FALSE]
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, mem, msgs, calls, queue, lease, smail,
                   jumped>>

\* Delegates dies: its memory, its mailbox and its tasks go. A call a task
\* already sent waits in Sessions' mailbox, which is another process's.
Restart ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ ready' = FALSE /\ gen' = gen + 1 /\ restarts' = restarts + 1
    /\ mem' = {} /\ msgs' = {}
    /\ calls' = {}
    /\ row' = [r \in Rows |-> IF r \in calls THEN [row[r] EXCEPT !.cut = TRUE] ELSE row[r]]
    /\ UNCHANGED <<fell, faults, clock, starts, nrows, queue, lease, smail, jumped>>

\* Delegates starts. Before its first settle it takes up every starting row
\* that keeps its request (RestartForgets: none). It is one step, at the
\* start or at a later try of one that met a busy store.
Kept == {r \in Rows : row[r].st = "starting" /\ row[r].kept}

Up ==
    /\ ~ready /\ (~up \/ Break # "DropStart")
    /\ up' = TRUE /\ ready' = TRUE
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
    /\ UNCHANGED <<fell, gen, restarts, faults, starts, nrows, msgs, lease, smail, jumped>>

\* The start's step, or a later try of it, meets a busy store: nothing of it
\* is done, and Delegates stays up and owes it. EndOnBusy ends Delegates.
UpBusy ==
    /\ ~ready /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ up' = (Break # "EndOnBusy")
    /\ fell' = (Break = "EndOnBusy")
    /\ UNCHANGED <<ready, gen, restarts, clock, starts, nrows, row, mem, msgs, calls, queue, lease,
                   smail, jumped>>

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
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, row, mem, calls, smail>>

\* A queued request waited its class's longest wait.
Refuse(e) ==
    /\ up /\ e \in queue /\ e.by = gen
    /\ queue' = queue \ {e}
    /\ msgs' = msgs \cup {<<e.r, "refused">>}
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, row, mem, calls, lease, smail, jumped>>

\* The requester of a queued entry died: it is refused `caller_gone`, which
\* no one reads.
Down(e) ==
    /\ e \in queue /\ e.by # gen
    /\ queue' = queue \ {e}
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, row, mem, msgs, calls, lease, smail,
                   jumped>>

\* Sessions takes a call: its agent row is written, and the session starts
\* or is refused; or its first write meets a busy store, and nothing is made;
\* or a later write meets it and is owed past the call's deadline, and the
\* call is answered unknown with its row written and its process held
\* (late). A call of a name whose agent row is not free, a late call's row
\* not yet settled refused, is refused (`free/2`'s `{:exists, status}`).
Take(r) ==
    /\ r \in smail
    /\ smail' = smail \ {r}
    /\ IF row[r].srow \in {"starting", "running"}
         THEN /\ row' = [row EXCEPT ![r].reached = TRUE, ![r].out = "refused"]
              /\ UNCHANGED faults
         ELSE \/ /\ \E out \in {"running", "refused"} :
                      row' = [row EXCEPT ![r].reached = TRUE, ![r].out = out,
                                         ![r].runs = (out = "running")]
                 /\ UNCHANGED faults
              \/ /\ faults < MaxFaults /\ faults' = faults + 1
                 /\ row' = [row EXCEPT ![r].out = "busy"]
              \/ /\ faults < MaxFaults /\ faults' = faults + 1
                 /\ row' = [row EXCEPT ![r].reached = TRUE, ![r].out = "late",
                                       ![r].srow = "starting", ![r].runs = TRUE]
    /\ UNCHANGED <<life, gen, restarts, clock, starts, nrows, mem, msgs, calls, queue, lease, jumped>>

\* Sessions' `:deadline` settle of a late call's row, once the store is
\* free: its held process lives, and the row is running; or it is gone, and
\* the row is refused.
SSettle(r) ==
    /\ row[r].srow = "starting"
    /\ \E s \in {"running", "refused"} :
         row' = [row EXCEPT ![r].srow = s, ![r].runs = (s = "running")]
    /\ UNCHANGED <<life, gen, restarts, faults, clock, starts, nrows, mem, msgs, calls, queue, lease,
                   smail, jumped>>

Next ==
    \/ \E n \in Names : Start(n)
    \/ \E r \in Rows, a \in {"ok", "refused"} : LeaseAnswered(r, a) \/ Drop(r, a)
    \/ \E r \in Rows : Reask(r) \/ Forget(r)
    \/ \E r \in Rows : Send(r) \/ Answered(r) \/ Settled(r) \/ Tell(r) \/ End(r) \/ Take(r)
    \/ \E r \in Rows : SSettle(r)
    \/ \E e \in queue : Grant(e) \/ Refuse(e) \/ Down(e)
    \/ Restart \/ Up \/ UpBusy

\* Every step but a start, a restart, a busy store and a refusal at a class's
\* wait is fair.
Fair ==
    /\ \A r \in Rows, a \in {"ok", "refused"} : WF_vars(LeaseAnswered(r, a))
    /\ \A r \in Rows : WF_vars(Reask(r)) /\ WF_vars(Send(r)) /\ WF_vars(Answered(r)) /\ WF_vars(Settled(r))
                       /\ WF_vars(Tell(r)) /\ WF_vars(End(r)) /\ WF_vars(Take(r))
                       /\ WF_vars(SSettle(r))
    /\ WF_vars(\E e \in queue : Grant(e))
    /\ WF_vars(\E e \in queue : Down(e))
    /\ WF_vars(Up)

Spec == Init /\ [][Next]_vars /\ Fair

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ row \in [Rows -> [name : Names \cup {"none"}, st : Status, reason : Reason,
                         kept : BOOLEAN, owed : BOOLEAN, first : Nat, called : BOOLEAN,
                         sent : BOOLEAN, reached : BOOLEAN,
                         out : {"none", "running", "refused", "busy", "late"},
                         srow : {"none", "starting", "running", "refused"}, runs : BOOLEAN,
                         cut : BOOLEAN,
                         told : Nat]]
    /\ mem \subseteq Rows /\ calls \subseteq Rows /\ lease \subseteq Rows /\ smail \subseteq Rows

\* A start is refused `interrupted` only when a restart cut its call: neither
\* a queued start nor one that met a busy store is lost.
NotLost == \A r \in Rows : row[r].reason = "interrupted" => row[r].cut

\* At most one live row per name.
OneLive == \A n \in Names : Cardinality({r \in Rows : row[r].name = n /\ row[r].st \in Live}) <= 1

\* No process of a refused start runs: a start whose call Sessions answered
\* late is settled by the agent row it wrote, never refused over it.
NoRefusedRuns == \A r \in Rows : row[r].st = "refused" => ~row[r].runs

\* A busy store never ends Delegates, and it is ready only while it runs.
StaysUp == ~fell /\ (ready => up)

\* A restart keeps a request's place: no grant passes one first asked earlier.
KeepsPlace == ~jumped

\* A notice is told once.
ToldOnce == \A r \in Rows : row[r].told <= 1

\* Every accepted start leaves starting, and its parent is told.
Told == \A r \in Rows : row[r].st = "starting" ~> (row[r].st # "starting" /\ ~row[r].owed)

=============================================================================
