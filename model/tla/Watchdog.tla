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
(* Models these modules of CodingAgentFramework:                           *)
(*   Delegates `settle_interactive` (a chain's turn with work open sends   *)
(*             nothing; its report as before), `idle/2`, `idle_entry`     *)
(*             and `tell_stall` (the watchdog, per instance, its entries   *)
(*             in the process's state);                                    *)
(*   Mailbox   `notify/4` under a key (`sent`, taken once per key);        *)
(*   MCP       `look` (the pulled status: state, entries, `last`).          *)
(*                                                                         *)
(* Left abstract: an idle delegate with no report (Delegate.tla's          *)
(* IdleNoticed, the idle bound's own notice); the open bound, which ends  *)
(* a chain whose work never ends (Delegate.tla's OpenBound); a message's   *)
(* reply (Reply.tla), which goes as before; the delivery of what is sent.  *)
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
(*                delegate (PullIsCurrent).                                *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS
    MaxEvents,    \* the delegate's events (its mark's last value)
    Bound,        \* the app's stall bound, in ticks
    MaxRestarts,  \* restarts of Delegates
    Break         \* "none", or the guard removed (see the header)

Breaks == {"none", "Relay", "Repeats", "OnProgress", "ReportLost", "Cached"}

ASSUME Break \in Breaks /\ Bound \in Nat \ {0} /\ MaxEvents \in Nat

VARIABLES
    dstate,    \* "turn" (one runs), "waiting" (its turn ended with work
               \* open), "reported" (its report's turn ended)
    mark,      \* the delegate's event mark (its log's offset, its last hook
               \* event's id): each event moves it
    lastTurn,  \* the mark of the last turn's end: the turn whose text a pull reads
    quiet,     \* time since its last event, capped at Bound
    entry,     \* in memory: the pass's entry, [key, seen, told], or None
    life,      \* restarts so far (each starts the pass's memory again)
    sent,      \* Mailbox: what went to the parent, in order
    pulled     \* the last status a pull answered, or None

vars == <<dstate, mark, lastTurn, quiet, entry, life, sent, pulled>>

None == [none |-> TRUE]

\* A row to the parent: its kind, Mailbox's key, and the mark and quiet time it was sent at.
Msg(kind, key) == [kind |-> kind, key |-> key, mark |-> mark, quiet |-> quiet]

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
    /\ life \in 0..MaxRestarts
    /\ pulled = None \/ pulled.state \in {"turn", "waiting", "reported"}

Init ==
    /\ dstate = "turn"
    /\ mark = 0
    /\ lastTurn = 0
    /\ quiet = 0
    /\ entry = None
    /\ life = 0
    /\ sent = <<>>
    /\ pulled = None

Event(state) ==
    /\ mark < MaxEvents
    /\ mark' = mark + 1
    /\ quiet' = 0
    /\ dstate' = state

\* A tool call in the running turn.
ToolCall ==
    /\ dstate = "turn"
    /\ Event("turn")
    /\ UNCHANGED <<lastTurn, entry, life, sent, pulled>>

\* Its turn ends with background work open: progress, not its report. It sends nothing.
TurnEndsOpen ==
    /\ dstate = "turn"
    /\ Event("waiting")
    /\ lastTurn' = mark + 1
    /\ sent' = IF Break = "Relay" THEN Append(sent, Msg("progress", <<"turn", mark + 1>>))
               ELSE sent
    /\ UNCHANGED <<entry, life, pulled>>

\* The work ends, and its notification begins the chain's next turn.
WorkEnds ==
    /\ dstate = "waiting"
    /\ Event("turn")
    /\ UNCHANGED <<lastTurn, entry, life, sent, pulled>>

\* Its turn ends with no work open: the report, which goes to the parent as before.
Reports ==
    /\ dstate = "turn"
    /\ Event("reported")
    /\ lastTurn' = mark + 1
    /\ sent' = IF Break = "ReportLost" THEN sent ELSE Store(Msg("report", <<"report">>))
    /\ UNCHANGED <<entry, life, pulled>>

Min(a, b) == IF a < b THEN a ELSE b

\* Time passes. A delegate that hangs takes no step of its own (no fairness on its events).
Tick ==
    /\ quiet' = Min(quiet + 1, Bound)
    /\ entry' = IF entry = None THEN None ELSE [entry EXCEPT !.seen = Min(@ + 1, Bound)]
    /\ UNCHANGED <<dstate, mark, lastTurn, life, sent, pulled>>

StallKey == IF Break = "Repeats" THEN <<"stall", life>> ELSE <<"stall", mark>>

\* The pass reads the running row's mark. A mark it has not seen starts its time again; past
\* the bound it tells the stall once.
Seen == IF entry = None THEN FALSE ELSE entry.key = mark

Pass ==
    /\ Running
    /\ \/ /\ ~Seen
          /\ entry' = [key |-> mark, told |-> FALSE,
                       seen |-> IF Break = "OnProgress" /\ entry # None THEN entry.seen ELSE 0]
          /\ UNCHANGED sent
       \/ /\ Seen
          /\ entry.seen >= Bound /\ ~entry.told
          /\ sent' = Store(Msg("stall", StallKey))
          /\ entry' = [entry EXCEPT !.told = TRUE]
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, life, pulled>>

\* A restart of Delegates: the pass's memory is gone, Mailbox's keys stay.
Restart ==
    /\ life < MaxRestarts
    /\ life' = life + 1
    /\ entry' = None
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, sent, pulled>>

\* What a pull answers, read at the pull.
Truth == [turn |-> lastTurn, state |-> dstate, quiet |-> quiet]

\* The parent pulls the delegate's status.
Pull ==
    /\ pulled' = IF Break = "Cached" /\ entry # None
                 THEN [turn |-> lastTurn, state |-> dstate, quiet |-> entry.seen]
                 ELSE Truth
    /\ UNCHANGED <<dstate, mark, lastTurn, quiet, entry, life, sent>>

Next == ToolCall \/ TurnEndsOpen \/ WorkEnds \/ Reports \/ Tick \/ Pass \/ Restart \/ Pull

Spec == Init /\ [][Next]_vars /\ WF_vars(Tick) /\ WF_vars(Pass)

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

\* A pull answers the delegate as it is at the pull.
PullIsCurrent == [][Pull => pulled' = Truth]_vars

\* A running delegate with no event for the bound is told, unless an event or its report
\* comes first.
StallTold ==
    \A m \in 0..MaxEvents :
        (Running /\ mark = m /\ quiet = Bound)
            ~> (Taken(<<"stall", m>>) \/ mark # m)
=============================================================================
