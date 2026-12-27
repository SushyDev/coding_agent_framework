-------------------------------- MODULE Watchdog --------------------------------
(***************************************************************************)
(* A delegate's status is pulled, not pushed (F-673). A turn of the        *)
(* report's chain that ends with background work open sends its parent    *)
(* nothing: before F-673 its reply went up as a notice of progress, and a  *)
(* main read dozens of them a night. The parent reads the delegate's       *)
(* status when it wants it: its last turn's text, its state and the age of *)
(* its last event, each read at the pull (`look`). The report, and the     *)
(* notice that stands in its place, still go to the parent as before.      *)
(*                                                                         *)
(* A watchdog tells the parent of a stall it can name: a running delegate  *)
(* with no event (each tool call and each turn's end is one) for the       *)
(* app's bound. Delegates' pass reads each running row's event mark; a     *)
(* mark it has not seen starts its time again, so the watchdog never       *)
(* measures across an event. Past the bound it tells the parent once, a    *)
(* notice stored under the stall's key, the row and its mark, which        *)
(* Mailbox takes once: a restart, which loses the pass's memory, tells     *)
(* it no second time. A new event ends the stall; a later one is a new     *)
(* stall, told once too.                                                   *)
(*                                                                         *)
(* Time is counted, not read: `quiet` is the time since the delegate's     *)
(* last event and `seen` the time since the pass first read the current    *)
(* mark, each capped at Bound, since only "past the bound" matters.        *)
(*                                                                         *)
(* An open run is not a stall (F-722, F-918). A heavy command the delegate *)
(* runs asks the Scheduler for a lease, which may queue it for hours, and  *)
(* then its job may go for an hour with no event. While the ask is queued  *)
(* or its job is not over, the pass tells nothing, and that time does not  *)
(* count: the pass measures from the later of its first read of the mark   *)
(* and the run's end, which the lease's row holds (`free`). The open bound *)
(* counts its time the same way. The Scheduler's own `max_wait` bounds the *)
(* wait, and the job's time limit bounds the job.                          *)
(*                                                                         *)
(* The pass reads twice (F-877). Its first read (`Look`) is one read of the*)
(* session files for all its rows, so an event may come between it and the *)
(* row's step. It may decide that nothing is due. Only for a row whose     *)
(* bound is due does the step (`Act`) read that row and the Scheduler again,*)
(* and the notice stands on this newer answer alone. While a run is open   *)
(* the entry stays, untold, for a later pass to ask of.                    *)
(*                                                                         *)
(* Background work that a turn left open is not a stall either (F-960): the*)
(* open bound ends that wait and tells the parent, with the last reply.    *)
(*                                                                         *)
(* A retry of the API is no event (F-893). A headless delegate whose       *)
(* request failed writes a line for each new try. Its log grows, but the   *)
(* delegate does no work, so a retry leaves the mark and the pass's time   *)
(* as they are: a delegate that only retries past the bound is told as     *)
(* stalled, with the retry as the reason. The delegate reads `retrying`    *)
(* until its next event.                                                   *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Stream    `Fold.event/2`'s `api_retry` (`retrying`) and               *)
(*             `Fold.progress/1` (the mark, F-893);                        *)
(*   Delegates `settle_interactive` (a chain's turn with work open sends   *)
(*             nothing; its report as before), `idle/2`, `watched`        *)
(*             and `tell` (the watchdog, per instance, its entries         *)
(*             in the process's state), `open_runs` (F-722);               *)
(*   Runs      `Open` (whether a run of the delegate's is open, and when   *)
(*             its last one ended: the one answer that Backgrounds uses    *)
(*             too, F-918);                                                *)
(*   Mailbox   `notify/4` under a key (`sent`, taken once per key);        *)
(*   MCP       `look` (the pulled status: state, entries, `last`).          *)
(*                                                                         *)
(* Left abstract: an idle delegate with no report (Delegate.tla's          *)
(* IdleNoticed, the idle bound's own notice); the open bound, which ends  *)
(* a chain whose work never ends (Delegate.tla's OpenBound); a message's   *)
(* reply (Reply.tla), which goes as before; the delivery of what is sent;  *)
(* a subagent's own lines, which move the mark and end no retry.           *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Watchdog_<value>.cfg that TLC must fail:                       *)
(*   Relay        a turn that ends with work open tells the parent, as     *)
(*                before F-673 (NothingOnOpenTurn);                        *)
(*   Repeats      the stall's key names the pass's life, kept in memory,   *)
(*                not the mark: a restart tells it again (StallToldOnce);  *)
(*   OnProgress   the pass keeps its time across a new mark: it measures   *)
(*                from its first read of the row, and tells while the     *)
(*                delegate makes progress (StallOnlyPastBound);            *)
(*   ReportLost   the report's turn sends nothing either, as a turn with   *)
(*                work open now does (ReportSent);                         *)
(*   Cached       the pull answers the watchdog's entry, which lags the    *)
(*                delegate (PullIsCurrent);                                *)
(*   FirstRead    the notice stands on the pass's first read: an event or  *)
(*                the report since then is told as a stall                 *)
(*                (StallOnlyPastBound);                                    *)
(*   WaitCounts   the pass ignores the runs: a lease wait counts as a      *)
(*                stall, as before F-722 (WaitNotStall);                   *)
(*   QueueOnly    the pass asks only for queued requests: a job that runs  *)
(*                counts as a stall, as before F-918 (WaitNotStall);       *)
(*   WorkCounts   a delegate whose turn ended with work open is told as    *)
(*                stalled, as before F-960 (WorkNotStall);                 *)
(*   RetryCounts  a retry starts the pass's time again, as the log's       *)
(*                offset did before F-893: a delegate that retries for     *)
(*                ever is never told (StallTold);                          *)
(*   RetryStays   an event leaves the delegate reading `retrying`          *)
(*                (RetryEnds).                                             *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS
    MaxEvents,    \* the delegate's events (its mark's last value)
    Bound,        \* the app's stall bound, in ticks
    MaxRestarts,  \* restarts of Delegates
    MaxAsks,      \* lease asks its commands make
    Break         \* "none", or the guard removed (see the header)

Breaks == {"none", "Relay", "Repeats", "OnProgress", "ReportLost", "Cached", "WaitCounts",
           "QueueOnly", "FirstRead", "RetryCounts", "RetryStays", "WorkCounts"}

ASSUME Break \in Breaks /\ Bound \in Nat \ {0} /\ MaxEvents \in Nat

VARIABLES
    dstate,    \* "turn" (one runs), "waiting" (its turn ended with work
               \* open), "reported" (its report's turn ended)
    mark,      \* the delegate's event mark (its log's offset, its last hook
               \* event's id): each event moves it
    lastTurn,  \* the mark of the last turn's end: the turn whose text a pull reads
    quiet,     \* time since its last event, capped at Bound
    look,      \* the pass's first read found the entry's stall due; its step is still to come
    entry,     \* in memory: the pass's entry, [key, seen, told], or None
    life,      \* restarts so far (each starts the pass's memory again)
    sent,      \* Mailbox: what went to the parent, in order
    pulled,    \* the last status a pull answered, or None
    run,       \* the delegate's run: "no", "queued" (the Scheduler holds its ask) or
               \* "runs" (its job is not over)
    asks,      \* lease asks made so far
    free,      \* time since its last run was asked for or ended (none: since its start),
               \* capped at Bound: time with no open run in it
    retrying   \* its last line of its own says it tries a failed request again

vars == <<dstate, mark, lastTurn, quiet, look, entry, life, sent, pulled, run, asks, free,
          retrying>>

None == [none |-> TRUE]

\* A row to the parent: its kind, Mailbox's key, and the mark and quiet time it was sent at.
Msg(kind, key) == [kind |-> kind, key |-> key, mark |-> mark, quiet |-> quiet, free |-> free]

\* Mailbox stores a row under a key it has not taken; a key it took stores nothing.
Taken(key) == \E i \in DOMAIN sent : sent[i].key = key
Store(m) == IF Taken(m.key) THEN sent ELSE Append(sent, m)

Running == dstate \in {"turn", "waiting"}

TypeOK ==
    /\ dstate \in {"turn", "waiting", "reported"}
    /\ mark \in 0..MaxEvents
    /\ lastTurn \in 0..MaxEvents
    /\ quiet \in 0..Bound
    /\ entry = None \/ (entry.key \in 0..MaxEvents /\ entry.seen \in 0..Bound
                        /\ entry.told \in BOOLEAN)
    /\ look \in BOOLEAN
    /\ life \in 0..MaxRestarts
    /\ pulled = None \/ pulled.state \in {"turn", "waiting", "reported"}
    /\ run \in {"no", "queued", "runs"}
    /\ asks \in 0..MaxAsks
    /\ free \in 0..Bound
    /\ retrying \in BOOLEAN

Init ==
    /\ dstate = "turn"
    /\ mark = 0
    /\ lastTurn = 0
    /\ quiet = 0
    /\ look = FALSE
    /\ entry = None
    /\ life = 0
    /\ sent = <<>>
    /\ pulled = None
    /\ run = "no"
    /\ asks = 0
    /\ free = 0
    /\ retrying = FALSE

Event(state) ==
    /\ mark < MaxEvents
    /\ mark' = mark + 1
    /\ quiet' = 0
    /\ UNCHANGED free
    /\ retrying' = (Break = "RetryStays" /\ retrying)
    /\ dstate' = state

\* A request to the API failed and is tried again: a line in the log, but no event. It may
\* come any number of times.
Retry ==
    /\ Running
    /\ retrying' = TRUE
    /\ entry' = IF Break = "RetryCounts" THEN None ELSE entry
    /\ look' = (Break # "RetryCounts" /\ look)
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, life, sent, pulled, run, asks, free>>

\* A tool call in the running turn.
ToolCall ==
    /\ dstate = "turn"
    /\ Event("turn")
    /\ UNCHANGED <<lastTurn, look, entry, life, sent, pulled, run, asks>>

\* Its turn ends with background work open: progress, not its report. It sends nothing.
TurnEndsOpen ==
    /\ dstate = "turn"
    /\ Event("waiting")
    /\ lastTurn' = mark + 1
    /\ sent' = IF Break = "Relay" THEN Append(sent, Msg("progress", <<"turn", mark + 1>>))
               ELSE sent
    /\ UNCHANGED <<look, entry, life, pulled, run, asks>>

\* A command it runs asks the Scheduler for a lease, which queues the ask: in the running
\* turn (a command in the foreground) or after a turn that ended with it open. No event.
Asks ==
    /\ dstate \in {"turn", "waiting"}
    /\ run = "no" /\ asks < MaxAsks
    /\ run' = "queued"
    /\ asks' = asks + 1
    /\ free' = 0
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, look, entry, life, sent, pulled, retrying>>

\* The Scheduler grants or refuses the ask, by its `max_wait` at the latest, and its row holds
\* the answer's time. The job runs, or the command exits refused. No event.
Answered ==
    /\ run = "queued"
    /\ run' \in {"runs", "no"}
    /\ free' = 0
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, look, entry, life, sent, pulled, asks, retrying>>

\* The job ends, by its time limit at the latest, and its lease's row holds when. No event.
RunEnds ==
    /\ run = "runs"
    /\ run' = "no"
    /\ free' = 0
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, look, entry, life, sent, pulled, asks, retrying>>

\* The work ends, and its notification begins the chain's next turn. A command whose run is
\* open ends only after it.
WorkEnds ==
    /\ dstate = "waiting"
    /\ run = "no"
    /\ Event("turn")
    /\ UNCHANGED <<lastTurn, look, entry, life, sent, pulled, run, asks>>

\* Its turn ends with no work open: the report, which goes to the parent as before.
Reports ==
    /\ dstate = "turn"
    /\ Event("reported")
    /\ lastTurn' = mark + 1
    /\ run = "no"
    /\ sent' = IF Break = "ReportLost" THEN sent ELSE Store(Msg("report", <<"report">>))
    /\ UNCHANGED <<look, entry, life, pulled, run, asks>>

Min(a, b) == IF a < b THEN a ELSE b

\* Time passes. A delegate that hangs takes no step of its own (no fairness on its events).
Tick ==
    /\ quiet' = Min(quiet + 1, Bound)
    /\ entry' = IF entry = None THEN None ELSE [entry EXCEPT !.seen = Min(@ + 1, Bound)]
    /\ free' = IF run # "no" THEN 0 ELSE Min(free + 1, Bound)
    /\ UNCHANGED <<dstate, mark, lastTurn, look, life, sent, pulled, run, asks, retrying>>

StallKey == IF Break = "Repeats" THEN <<"stall", life>> ELSE <<"stall", mark>>

\* The pass's first read of the running row. A mark it has not seen starts its time again. It
\* asks the Scheduler nothing and tells nothing. With the bound due, the row's step follows.
Seen(m) == IF entry = None THEN FALSE ELSE entry.key = m

New(m) == [key |-> m, told |-> FALSE,
           seen |-> IF Break = "OnProgress" /\ entry # None THEN entry.seen ELSE 0]

Look ==
    /\ Running /\ ~look
    /\ entry' = IF Seen(mark) THEN entry ELSE New(mark)
    /\ look' = (entry'.seen >= Bound /\ ~entry'.told)
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, life, sent, pulled, run, asks, free, retrying>>

Waits ==
    CASE Break = "WaitCounts" -> FALSE
      [] Break = "QueueOnly"  -> run = "queued"
      [] OTHER                -> run # "no"

Counted ==
    IF Break = "WaitCounts" \/ (Break = "QueueOnly" /\ run = "runs")
    THEN entry.seen ELSE Min(entry.seen, free)

\* The row's step. Only a due row is read again, with its runs (F-722, F-918): a row that ended
\* or moved since the first read, or that has an open run or open work, is told nothing; else the stall is
\* told once, counted from the later of the entry's start and the last run's end.
Act ==
    /\ look
    /\ look' = FALSE
    /\ IF Break = "FirstRead"
       THEN /\ sent' = Store(Msg("stall", <<"stall", entry.key>>))
            /\ entry' = [entry EXCEPT !.told = TRUE]
       ELSE IF ~Running
       THEN entry' = None /\ UNCHANGED sent
       ELSE IF ~Seen(mark)
       THEN entry' = New(mark) /\ UNCHANGED sent
       ELSE IF Waits \/ Counted < Bound \/ (dstate = "waiting" /\ Break # "WorkCounts")
       THEN UNCHANGED <<entry, sent>>
       ELSE /\ sent' = Store(Msg("stall", StallKey))
            /\ entry' = [entry EXCEPT !.told = TRUE]
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, life, pulled, run, asks, free, retrying>>

\* A restart of Delegates: the pass's memory is gone, Mailbox's keys stay.
Restart ==
    /\ life < MaxRestarts
    /\ life' = life + 1
    /\ look' = FALSE
    /\ entry' = None
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, sent, pulled, run, asks, free, retrying>>

\* What a pull answers, read at the pull.
Truth == [turn |-> lastTurn, state |-> dstate, quiet |-> quiet, retrying |-> retrying]

\* The parent pulls the delegate's status.
Pull ==
    /\ pulled' = IF Break = "Cached" /\ entry # None
                 THEN [Truth EXCEPT !.quiet = entry.seen]
                 ELSE Truth
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, look, entry, life, sent, run, asks, free,
                   retrying>>

Next == ToolCall \/ Retry \/ TurnEndsOpen \/ Asks \/ Answered \/ RunEnds \/ WorkEnds \/ Reports
        \/ Tick \/ Look \/ Act \/ Restart \/ Pull

Spec == Init /\ [][Next]_vars /\ WF_vars(Tick) /\ WF_vars(Look) /\ WF_vars(Act) /\ WF_vars(Answered)
        /\ WF_vars(RunEnds)

----------------------------------------------------------------------------
\* A turn that ends with work open sends the parent nothing.
NothingOnOpenTurn == \A i \in DOMAIN sent : sent[i].kind \in {"report", "stall"}

Stalls == {i \in DOMAIN sent : sent[i].kind = "stall"}

\* Each stall (a mark the delegate stayed at) is told at most once, whatever the restarts.
StallToldOnce == \A i, j \in Stalls : sent[i].mark = sent[j].mark => i = j

\* A stall is told only once the delegate has had no event for the bound.
StallOnlyPastBound == \A i \in Stalls : sent[i].quiet >= Bound

\* A delegate whose report's turn ended has its report sent.
ReportSent == dstate = "reported" => \E i \in DOMAIN sent : sent[i].kind = "report"

\* A stall is told only once the delegate has had no open run for the bound (and, by
\* StallOnlyPastBound, no event): a run that waits or goes on is not a stall (F-722, F-918).
WaitNotStall == \A i \in Stalls : sent[i].free >= Bound

\* No stall is told while the delegate's turn has ended with work open (F-960).
WorkNotStall ==
    [][\A i \in DOMAIN sent' \ DOMAIN sent : sent'[i].kind = "stall" => dstate = "turn"]_vars

\* A pull answers the delegate as it is at the pull.
PullIsCurrent == [][Pull => pulled' = Truth]_vars

\* An event ends a retry: the delegate no longer reads `retrying`.
RetryEnds == [][mark' # mark => ~retrying']_vars

\* A delegate whose turn runs with no event and no open run for the bound is told, unless an event,
\* its report or a new ask for a run comes first. Retries of the API do not put it off (F-893).
StallTold ==
    \A m \in 0..MaxEvents, k \in 0..MaxAsks :
        (dstate = "turn" /\ mark = m /\ asks = k /\ quiet = Bound /\ free = Bound)
            ~> (Taken(<<"stall", m>>) \/ mark # m \/ asks # k)
=============================================================================
