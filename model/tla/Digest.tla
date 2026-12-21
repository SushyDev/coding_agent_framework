--------------------------------- MODULE Digest ---------------------------------
(***************************************************************************)
(* Digests and wakes (F-737). An agent is woken at once only for a         *)
(* decision: a row whose class is urgent for its role. Every other row is  *)
(* news: it is held, and goes in only as one line of a digest that names   *)
(* where its full text is read. A digest is due a period after its oldest  *)
(* news row was stored. It goes into a running turn at that turn's next   *)
(* tool call, which starts no turn, and into an ended turn as a wake of    *)
(* its own.                                                                *)
(* While a chain is open (the turn ended with background work of its own   *)
(* still running, which will start the chain's next turn) the digest       *)
(* waits for that turn, but no longer than the max hold. Every hand-on to  *)
(* the addressee, an urgent row's included, carries the digest of every    *)
(* news row open to it, so N rows still cost one turn.                     *)
(*                                                                         *)
(* A row's urgency is decided once, at its store, from its class and the   *)
(* addressee's role: the framework's fixed classes (the operator's         *)
(* message, an answer to the agent's own ask, a question that needs a      *)
(* reply) are urgent for every role, and the role's config adds its own.   *)
(* A row's age, which the period and the max hold read, is kept on the     *)
(* row (its store time), never in Mailbox's memory. A hand-on marks the    *)
(* rows it carries and settles exactly those, by its own evidence.         *)
(*                                                                         *)
(* Time is counted, not read. `age` counts the ticks a row waited while    *)
(* its addressee could take it: a move under way, or no process, stops     *)
(* the count, so the bound is in the addressee's available time. Mailbox   *)
(* acts within a tick: the clock moves only once Mailbox has done every    *)
(* step that is due (`MustAct`), and a running turn makes a tool call in   *)
(* every tick. A turn that makes no tool call for a long time is           *)
(* Delivery.tla's WorkingGets case, not this spec's.                       *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Mailbox         `message/5`, `notify/4` (the store and its class),    *)
(*                   the pick (urgent first, the digest due, the chain's   *)
(*                   hold and the max hold), `tool_context/6`, the mark    *)
(*                   and the settle of a carrier and its rides;            *)
(*   Mailbox.Digest  `urgent?/3` (class and role against the config) and   *)
(*                   `due/3` (the period and the max hold from store       *)
(*                   times), both pure;                                    *)
(*   Sessions        `Turn.file_state/1` (`:busy`, `:idle`, and            *)
(*                   `:background`, the open chain), the end and the move. *)
(*                                                                         *)
(* Left abstract: the transports, a refused or unknown hand-on and the     *)
(* evidence each settles by (Delivery.tla); quiet rows, which ride as      *)
(* digest lines and never make a digest due by themselves (Delivery.tla's  *)
(* Rides); the digest's text and its byte bound (a pure function, tested   *)
(* by unit tests); a compaction, which changes no row; order per sender,   *)
(* which holds since every hand-on carries every news row ahead of it.     *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and     *)
(* has a Break_Digest_<value>.cfg that TLC must fail:                      *)
(*   HoldInChain      the chain's hold applies to urgent rows too: an      *)
(*                    urgent row waits for the chain (NoUrgentHeld);       *)
(*   ConfigOnly       urgency is the role's config alone, which may leave  *)
(*                    out a fixed class (NoUrgentHeld);                    *)
(*   NoMaxHold        a digest waits for the open chain's next turn with   *)
(*                    no max hold, which may never come (InBound);         *)
(*   TimerInMemory    the period runs from Mailbox's memory, which a       *)
(*                    restart starts again (InBound);                      *)
(*   WakeWhileRunning a digest goes by a transport that starts a turn      *)
(*                    while the addressee's turn runs (NoWakeWhileRunning);*)
(*   WakeInChain      a digest wakes an open chain at the period, not the  *)
(*                    max hold (ChainHeld);                                *)
(*   RawRide          a news row rides an urgent carrier with its raw      *)
(*                    text, as F-638's ride does (NewsNeverRaw);           *)
(*   SettleByAddressee the settle delivers every news row open to the      *)
(*                    addressee, not the rows its hand-on carried          *)
(*                    (NoneLost);                                          *)
(*   EndSilent        an end drops the news rows with no word to their     *)
(*                    senders (NoneLost);                                  *)
(*   PickSending      a hand-on starts while another is in flight and      *)
(*                    takes its rows too (DeliveredOnce).                  *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Items,        \* the rows sent to one addressee
    Fixed,        \* classes urgent for every role
    RoleUrgent,   \* classes the addressee's role adds, from the config
    News,         \* the other classes, which are held
    Period,       \* the digest's period, in ticks
    MaxHold,      \* the max hold, in ticks: Period <= MaxHold
    MaxMoves,     \* moves of the addressee
    MaxRestarts,  \* restarts of Mailbox
    Break         \* "none", or the rule removed (see the header)

Breaks == {"none", "HoldInChain", "ConfigOnly", "NoMaxHold", "TimerInMemory",
           "WakeWhileRunning", "WakeInChain", "RawRide", "SettleByAddressee",
           "EndSilent", "PickSending"}

Classes == Fixed \cup RoleUrgent \cup News
Cap == MaxHold + 1   \* ages are counted up to one past the max hold

ASSUME /\ Break \in Breaks
       /\ Period \in Nat \ {0} /\ MaxHold \in Nat /\ Period <= MaxHold
       /\ MaxMoves \in Nat /\ MaxRestarts \in Nat
       /\ News # {} /\ Fixed \cap News = {} /\ RoleUrgent \cap News = {}

VARIABLES
    status,    \* per row: "new" (not sent yet), "queued", "sending", "delivered",
               \* "refused"
    cls,       \* per row: its class, set at its store
    age,       \* per row: ticks waited while its addressee could take it, to Cap
    turn,      \* the addressee's turn: "idle" (ended), "running", "chain" (ended
               \* with its own background work open)
    alive,     \* the addressee's process runs
    moving,    \* a move of the addressee is under way
    moves,     \* moves so far
    flights,   \* hand-ons in flight: [rows, carrier, how]
    mem,       \* Break TimerInMemory only: Mailbox's memory of the hold
    restarts,  \* restarts of Mailbox so far
    got,       \* per row: how many times it went in
    shown,     \* rows whose text or digest line went in
    raw,       \* news rows that went in with their raw text
    told,      \* rows refused with a word to their sender
    woke       \* how each digest's wake found the turn: "idle", "chain_early",
               \* "chain_late", "running"

vars == <<status, cls, age, turn, alive, moving, moves, flights, mem, restarts,
          got, shown, raw, told, woke>>

-----------------------------------------------------------------------------
(* The rules. *)

\* Decided at the store, from the class and the role (Mailbox.Digest.urgent?/3).
Urgent(c) == IF Break = "ConfigOnly" THEN c \in RoleUrgent ELSE c \in Fixed \cup RoleUrgent

Open(i) == status[i] = "queued"
NewsRow(i) == Open(i) /\ ~Urgent(cls[i])
UrgentOpen == {i \in Items : Open(i) /\ Urgent(cls[i])}
NewsOpen == {i \in Items : NewsRow(i)}

Available == alive /\ ~moving
Free == flights = {} \/ Break = "PickSending"

\* How long the oldest news row has waited, as the pick reads it.
Clock(i) == IF Break = "TimerInMemory" THEN mem ELSE age[i]
DigestDue == \E i \in NewsOpen : Clock(i) >= Period
DigestForced == \E i \in NewsOpen :
                  Clock(i) >= (IF Break = "WakeInChain" THEN Period ELSE MaxHold)

\* An urgent row waits for an open chain only in Break HoldInChain.
UrgentWakes == UrgentOpen # {} /\ ~(Break = "HoldInChain" /\ turn = "chain" /\
                                    ~(\E i \in UrgentOpen : age[i] >= MaxHold))

\* A due digest wakes an ended turn: at once when idle, at the max hold in a chain.
DigestWakes ==
    \/ turn = "idle" /\ DigestDue
    \/ turn = "chain" /\ Break # "NoMaxHold" /\ DigestForced
    \/ turn = "running" /\ Break = "WakeWhileRunning" /\ DigestDue

MustWake == Available /\ Free /\ ((turn # "running" /\ UrgentWakes) \/ DigestWakes)
MustInTurn == Available /\ Free /\ turn = "running" /\ (UrgentOpen # {} \/ DigestDue)
MustSettle == flights # {}
MustAct == MustWake \/ MustInTurn \/ MustSettle

\* The rows a hand-on carries: every open row, and in Break PickSending the
\* rows in flight as well.
Carried == {i \in Items : Open(i) \/ (Break = "PickSending" /\ status[i] = "sending")}

OldestAge == LET held == {age[i] : i \in NewsOpen}
             IN IF held = {} THEN 0 ELSE CHOOSE a \in held : \A b \in held : a >= b

-----------------------------------------------------------------------------
Init ==
    /\ status = [i \in Items |-> "new"]
    /\ cls = [i \in Items |-> CHOOSE c \in News : TRUE]
    /\ age = [i \in Items |-> 0]
    /\ turn = "idle"
    /\ alive = TRUE
    /\ moving = FALSE
    /\ moves = 0
    /\ flights = {}
    /\ mem = 0
    /\ restarts = 0
    /\ got = [i \in Items |-> 0]
    /\ shown = {}
    /\ raw = {}
    /\ told = {}
    /\ woke = {}

\* A sender stores a row of any class; to an ended addressee it is refused at once.
Store(i, c) ==
    /\ status[i] = "new"
    /\ cls' = [cls EXCEPT ![i] = c]
    /\ IF alive
         THEN /\ status' = [status EXCEPT ![i] = "queued"]
              /\ UNCHANGED told
         ELSE /\ status' = [status EXCEPT ![i] = "refused"]
              /\ told' = told \cup {i}
    /\ UNCHANGED <<age, turn, alive, moving, moves, flights, mem, restarts, got,
                   shown, raw, woke>>

\* A hand-on: marks what it carries `sending`. An urgent row present makes it the
\* carrier, and the news rows ride it as the digest; else the digest is the carrier.
Hand(how) ==
    /\ Carried # {}
    /\ IF how = "wake" THEN MustWake ELSE MustInTurn
    /\ LET rows == Carried
           carrier == IF \E i \in rows : Urgent(cls[i]) THEN "urgent" ELSE "digest"
       IN /\ carrier = "urgent" \/ DigestWakes \/ how = "inturn"
          /\ flights' = flights \cup {[rows |-> rows, carrier |-> carrier, how |-> how]}
          /\ status' = [i \in Items |-> IF i \in rows THEN "sending" ELSE status[i]]
          /\ woke' = IF carrier = "digest" /\ how = "wake"
                       THEN woke \cup {IF turn = "chain"
                                         THEN IF OldestAge >= MaxHold THEN "chain_late"
                                                                     ELSE "chain_early"
                                         ELSE turn}
                       ELSE woke
          /\ turn' = IF how = "wake" THEN "running" ELSE turn
    /\ UNCHANGED <<cls, age, alive, moving, moves, mem, restarts, got, shown, raw, told>>

\* The settle, by the hand-on's own evidence: its rows went in.
Settle(f) ==
    /\ f \in flights
    /\ LET goes == IF Break = "SettleByAddressee"
                     THEN f.rows \cup {i \in Items : status[i] \in {"queued", "sending"}
                                                     /\ ~Urgent(cls[i])}
                     ELSE f.rows
       IN /\ status' = [i \in Items |-> IF i \in goes THEN "delivered" ELSE status[i]]
          /\ got' = [i \in Items |-> IF i \in f.rows THEN got[i] + 1 ELSE got[i]]
          /\ shown' = shown \cup f.rows
          /\ raw' = IF Break = "RawRide" /\ f.carrier = "urgent"
                      THEN raw \cup {i \in f.rows : ~Urgent(cls[i])}
                      ELSE raw
    /\ flights' = flights \ {f}
    /\ age' = [i \in Items |-> IF i \in f.rows THEN 0 ELSE age[i]]
    /\ UNCHANGED <<cls, turn, alive, moving, moves, mem, restarts, told, woke>>

\* The addressee's own turns: a person's prompt, its end, a chain's next turn.
TurnStep(to) ==
    /\ alive /\ ~moving
    /\ \/ turn = "idle" /\ to = "running"
       \/ turn = "running" /\ to \in {"idle", "chain"}
       \/ turn = "chain" /\ to \in {"running", "idle"}
    /\ turn' = to
    /\ UNCHANGED <<status, cls, age, alive, moving, moves, flights, mem, restarts,
                   got, shown, raw, told, woke>>

\* A move waits for no row in flight, as a stop does; it resumes with its turn ended.
MoveStart ==
    /\ alive /\ ~moving /\ moves < MaxMoves /\ flights = {} /\ turn # "running"
    /\ moving' = TRUE
    /\ moves' = moves + 1
    /\ UNCHANGED <<status, cls, age, turn, alive, flights, mem, restarts, got,
                   shown, raw, told, woke>>

MoveEnd ==
    /\ moving
    /\ moving' = FALSE
    /\ turn' = "idle"
    /\ UNCHANGED <<status, cls, age, alive, moves, flights, mem, restarts, got,
                   shown, raw, told, woke>>

\* The addressee's end, once nothing is in flight: each open row is refused, its
\* sender told (in Break EndSilent, a news row is dropped with no word).
End ==
    /\ alive /\ ~moving /\ flights = {} /\ turn # "running"
    /\ alive' = FALSE
    /\ status' = [i \in Items |-> IF Open(i) THEN "refused" ELSE status[i]]
    /\ told' = told \cup {i \in Items : Open(i) /\ ~(Break = "EndSilent" /\ NewsRow(i))}
    /\ UNCHANGED <<cls, age, turn, moving, moves, flights, mem, restarts, got,
                   shown, raw, woke>>

\* Mailbox restarts: its memory goes; rows, store times and marks stay in its table.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ mem' = 0
    /\ UNCHANGED <<status, cls, age, turn, alive, moving, moves, flights, got,
                   shown, raw, told, woke>>

\* The clock moves only once Mailbox has done what is due.
Tick ==
    /\ ~MustAct
    /\ age' = [i \in Items |-> IF Open(i) /\ Available THEN IF age[i] < Cap THEN age[i] + 1
                                                                          ELSE Cap
                                                   ELSE age[i]]
    /\ mem' = IF Break = "TimerInMemory" /\ NewsOpen # {} /\ Available
                THEN IF mem < Cap THEN mem + 1 ELSE Cap
                ELSE IF NewsOpen = {} THEN 0 ELSE mem
    /\ UNCHANGED <<status, cls, turn, alive, moving, moves, flights, restarts, got,
                   shown, raw, told, woke>>

Next ==
    \/ \E i \in Items, c \in Classes : Store(i, c)
    \/ Hand("wake") \/ Hand("inturn")
    \/ \E f \in flights : Settle(f)
    \/ \E to \in {"idle", "running", "chain"} : TurnStep(to)
    \/ MoveStart \/ MoveEnd \/ End \/ Restart \/ Tick

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* The properties. *)

TypeOK ==
    /\ status \in [Items -> {"new", "queued", "sending", "delivered", "refused"}]
    /\ cls \in [Items -> Classes]
    /\ age \in [Items -> 0..Cap]
    /\ turn \in {"idle", "running", "chain"}
    /\ alive \in BOOLEAN /\ moving \in BOOLEAN
    /\ got \in [Items -> 0..2]
    /\ woke \subseteq {"idle", "chain_early", "chain_late", "running"}

\* No row is lost: one that went in had its text or its line in a hand-on, and
\* one refused was told to its sender.
NoneLost ==
    \A i \in Items :
        /\ status[i] = "delivered" => i \in shown
        /\ status[i] = "refused" => i \in told

\* Each row goes in once, alone or in a digest.
DeliveredOnce == \A i \in Items : got[i] <= 1

\* No urgent row is held: one open waits for no tick while its addressee could take it.
NoUrgentHeld == \A i \in Items : Open(i) /\ cls[i] \in Fixed \cup RoleUrgent => age[i] = 0

\* Every news row goes in within the max hold of its addressee's available time.
InBound == \A i \in Items : Open(i) => age[i] <= MaxHold

\* A digest never starts a turn while one runs, nor breaks an open chain before
\* the max hold.
NoWakeWhileRunning == "running" \notin woke
ChainHeld == "chain_early" \notin woke

\* A news row goes in only as a digest line, never with its raw text.
NewsNeverRaw == raw = {}

=============================================================================
