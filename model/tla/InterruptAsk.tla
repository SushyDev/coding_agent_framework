--------------------------- MODULE InterruptAsk ---------------------------
(***************************************************************************)
(* The instance's half of an interrupt on another host (F-891, 11g). Each  *)
(* call has a row in Acts, and the calls for one turn share one order. The *)
(* row is written before the order, in another commit, so a cut between    *)
(* them leaves a row with no order. The rules:                             *)
(*                                                                         *)
(* 1. A call reads its turn, and the last order for it that has an outcome *)
(*    (`after`). Both are on its row, with the end of its bound.           *)
(* 2. The order of a call is the first one for the turn past `after`. The  *)
(*    transaction that would store one looks for it, so one is open at     *)
(*    most. An order that got its outcome in between is still the call's.  *)
(* 3. That transaction stores nothing once the call's bound is over. The   *)
(*    link may run it after its caller has gone.                           *)
(* 4. A pass finds the order by the same rule, and gives the row its       *)
(*    outcome. With no order, and the bound over, nothing was sent and     *)
(*    never will be. The pass holds the store's write lock as it looks.    *)
(*                                                                         *)
(* Models CodingAgentFramework.HostSeats.Interrupts, HostInterrupts, and   *)
(* the pass of Delegates.HostReports. HostInterrupt.tla has the node.      *)
(*                                                                         *)
(* Left abstract: the turn, since the orders for another one are others; a *)
(* give-up and a removal, after which the outcome is "unknown"; and a      *)
(* clock that is set back.                                                 *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_InterruptAsk_<value>.cfg that TLC must fail.                *)
(***************************************************************************)
EXTENDS FiniteSets, Naturals, Sequences

CONSTANTS
    Calls,      \* the calls for the turn
    Break       \* "none", or one of Breaks

Breaks == {
    "none",
    "LateWrite",  \* the transaction does not look at the bound
    "EarlyPass",  \* the pass does not wait for the bound
    "JoinOpen",   \* a call joins only an order that is open still
    "NoJoin",     \* each call stores an order of its own
    "FirstOnly"   \* the pass settles only the row of the call that stored the order
}

ASSUME Break \in Breaks

VARIABLES
    orders,   \* the outcome of each order for the turn, "open" at first
    pc,       \* each call: "new", "read", "marked", "waits", "over"
    after,    \* the order that the call read as the last one with an outcome
    late,     \* the call's bound is over
    asks,     \* its transaction waits at the link
    row,      \* its row: "none", "acted", or how it was settled
    told,     \* what its caller was told: "none", "late", or an outcome
    given,    \* the order that the transaction gave it, 0 for none
    first     \* it stored that order

vars == <<orders, pc, after, late, asks, row, told, given, first>>

Outcomes == {"done", "refused", "unknown"}
Settled == {i \in DOMAIN orders : orders[i] # "open"}
Max(S) == IF S = {} THEN 0 ELSE CHOOSE x \in S : \A y \in S : y <= x

\* Rule 2, or 0 for none.
Its(c) == IF Len(orders) > after[c] THEN after[c] + 1 ELSE 0

Init ==
    /\ orders = <<>> /\ pc = [c \in Calls |-> "new"] /\ after = [c \in Calls |-> 0]
    /\ late = [c \in Calls |-> FALSE] /\ asks = [c \in Calls |-> FALSE]
    /\ row = [c \in Calls |-> "none"] /\ told = [c \in Calls |-> "none"]
    /\ given = [c \in Calls |-> 0] /\ first = [c \in Calls |-> FALSE]

Read(c) ==
    /\ pc[c] = "new" /\ pc' = [pc EXCEPT ![c] = "read"]
    /\ after' = [after EXCEPT ![c] = Max(Settled)]
    /\ UNCHANGED <<orders, late, asks, row, told, given, first>>

Mark(c) ==
    /\ pc[c] = "read" /\ pc' = [pc EXCEPT ![c] = "marked"]
    /\ row' = [row EXCEPT ![c] = "acted"]
    /\ UNCHANGED <<orders, after, late, asks, told, given, first>>

Ask(c) ==
    /\ pc[c] = "marked" /\ pc' = [pc EXCEPT ![c] = "waits"]
    /\ asks' = [asks EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<orders, after, late, row, told, given, first>>

\* The link runs the transaction, whether its caller still waits or not.
Write(c) ==
    /\ asks[c] /\ asks' = [asks EXCEPT ![c] = FALSE]
    /\ LET joins == /\ Break # "NoJoin" /\ Its(c) # 0
                    /\ Break = "JoinOpen" => orders[Len(orders)] = "open"
       IN  IF late[c] /\ Break # "LateWrite"
           THEN UNCHANGED <<orders, given, first>>
           ELSE IF joins
           THEN /\ given' = [given EXCEPT ![c] = IF Break = "JoinOpen" THEN Len(orders) ELSE Its(c)]
                /\ UNCHANGED <<orders, first>>
           ELSE /\ orders' = Append(orders, "open")
                /\ given' = [given EXCEPT ![c] = Len(orders) + 1]
                /\ first' = [first EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<pc, after, late, row, told>>

\* The link's process ended with the transaction in its mailbox.
Lose(c) ==
    /\ asks[c] /\ asks' = [asks EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<orders, pc, after, late, row, told, given, first>>

Late(c) ==
    /\ pc[c] # "new" /\ ~late[c] /\ late' = [late EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<orders, pc, after, asks, row, told, given, first>>

\* The node's word, a give-up of the host, or its removal.
Outcome ==
    /\ \E i \in DOMAIN orders, o \in Outcomes :
          orders[i] = "open" /\ orders' = [orders EXCEPT ![i] = o]
    /\ UNCHANGED <<pc, after, late, asks, row, told, given, first>>

Settle(c, how) == row' = [row EXCEPT ![c] = IF @ = "acted" THEN how ELSE @]

Tell(c) ==
    /\ pc[c] = "waits"
    /\ LET i == Its(c)
           known == i # 0 /\ orders[i] # "open"
       IN  /\ known \/ late[c]
           /\ told' = [told EXCEPT ![c] = IF known THEN orders[i] ELSE "late"]
           /\ IF known THEN Settle(c, orders[i]) ELSE UNCHANGED row
    /\ pc' = [pc EXCEPT ![c] = "over"]
    /\ UNCHANGED <<orders, after, late, asks, given, first>>

\* The call's process ends, alone or with the app.
Cut(c) ==
    /\ pc[c] \in {"read", "marked", "waits"} /\ pc' = [pc EXCEPT ![c] = "over"]
    /\ UNCHANGED <<orders, after, late, asks, row, told, given, first>>

Pass(c) ==
    /\ row[c] = "acted"
    /\ Break = "FirstOnly" => Its(c) = 0 \/ first[c]
    /\ LET i == Its(c)
       IN  \/ i # 0 /\ orders[i] # "open" /\ Settle(c, orders[i])
           \/ i = 0 /\ (late[c] \/ Break = "EarlyPass") /\ Settle(c, "not_sent")
    /\ UNCHANGED <<orders, pc, after, late, asks, told, given, first>>

Next ==
    \/ Outcome
    \/ \E c \in Calls : \/ Read(c) \/ Mark(c) \/ Ask(c) \/ Write(c) \/ Lose(c)
                        \/ Late(c) \/ Tell(c) \/ Cut(c) \/ Pass(c)

Spec ==
    /\ Init /\ [][Next]_vars /\ WF_vars(Outcome)
    /\ \A c \in Calls : WF_vars(Late(c)) /\ WF_vars(Pass(c))

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ \A i \in DOMAIN orders : orders[i] \in Outcomes \cup {"open"}
    /\ Len(orders) <= Cardinality(Calls)
    /\ \A c \in Calls :
          /\ pc[c] \in {"new", "read", "marked", "waits", "over"}
          /\ after[c] \in 0..Len(orders) /\ given[c] \in 0..Len(orders)
          /\ row[c] \in Outcomes \cup {"none", "acted", "not_sent"}
          /\ told[c] \in Outcomes \cup {"none", "late"}
          /\ {late[c], asks[c], first[c]} \subseteq BOOLEAN

\* HostInterrupt.tla's rule 1.
OneOpen == \A i, j \in DOMAIN orders : orders[i] = "open" /\ orders[j] = "open" => i = j

\* A row that is settled has the outcome of the order that its call was given.
RowTrue ==
    \A c \in Calls :
        /\ row[c] \in Outcomes => given[c] = 0 \/ row[c] = orders[given[c]]
        /\ row[c] = "not_sent" => given[c] = 0

\* So has what its caller was told.
ToldTrue ==
    \A c \in Calls : told[c] \in Outcomes => given[c] = 0 \/ told[c] = orders[given[c]]

\* No row stays open.
AllSettled == \A c \in Calls : row[c] = "acted" ~> row[c] # "acted"

=============================================================================
