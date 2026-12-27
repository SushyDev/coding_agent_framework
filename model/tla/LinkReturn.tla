----------------------------- MODULE LinkReturn -----------------------------
(***************************************************************************)
(* The numbers of a host's orders when a person takes the host back after  *)
(* they had removed it. HostSeat.tla, rule 9, says that each agent noted   *)
(* gets one more end. There a removal knows what the host has stored. The  *)
(* instance knows only what was confirmed, and this spec is about that     *)
(* difference. It models `CodingAgentFramework.Link` and `Link.Node`.      *)
(*                                                                         *)
(* An order's number is its place, and the node takes only the next one.   *)
(* It drops a number that it has, whatever the row says.                   *)
(*                                                                         *)
(* 1. A removal closes each open order. One of those that was not          *)
(*    confirmed may be stored on the host all the same.                    *)
(* 2. At the return, each order that was not confirmed keeps its number    *)
(*    and is an end from then on. So no number is missing, and what the    *)
(*    host never got does not start anything late.                         *)
(* 3. Behind those goes one new end. Its number is above each that was     *)
(*    ever written, so the host can't have it.                             *)
(* 4. The answer to that number alone clears the agent. The answer to any  *)
(*    number before it may be about the order that the end replaced.       *)
(*                                                                         *)
(* What it abstracts. One host and one agent. An order is a start or an    *)
(* end; a message changes nothing of this. The node carries an order out   *)
(* in one step. A confirmation that is lost is one that comes late. A node *)
(* that lost its store numbers from 1 again, and only a person clears its  *)
(* agents (HostSeat.tla), so that is not here.                             *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS MaxOrders, MaxRemoves, Break

VARIABLES
    ord,     \* the instance's orders by their number, each "start", "end" or "none", which is not sent
    acked,   \* how many of them the node is known to have
    stored,  \* the orders as the node has them
    did,     \* how many of those it has carried out
    facts,   \* the numbers it has answered, on their way
    live,    \* the agent's process runs
    gone,    \* the host is removed
    agent,   \* "ours", "noted" at a removal, or "cleared"
    clears,  \* the numbers whose answer clears the agent
    closed,  \* the orders up to this number were closed by a removal
    late,    \* a closed start was stored after its removal
    removes

vars == <<ord, acked, stored, did, facts, live, gone, agent, clears, closed, late, removes>>

Init ==
    /\ ord = <<>> /\ acked = 0 /\ stored = <<>> /\ did = 0 /\ facts = <<>> /\ live = FALSE
    /\ gone = FALSE /\ agent = "ours" /\ clears = {} /\ closed = 0 /\ late = FALSE /\ removes = 0

\* A new start for the agent waits until it is cleared.
Write(k) ==
    /\ ~gone /\ agent # "noted" /\ Len(ord) < MaxOrders
    /\ ord' = Append(ord, k) /\ agent' = "ours"
    /\ UNCHANGED <<acked, stored, did, facts, live, gone, clears, closed, late, removes>>

Store ==
    LET n == Len(stored) + 1 IN
    /\ ~gone /\ n <= Len(ord) /\ ord[n] # "none"
    /\ stored' = Append(stored, ord[n])
    /\ late' = (late \/ (n <= closed /\ ord[n] = "start"))
    /\ UNCHANGED <<ord, acked, did, facts, live, gone, agent, clears, closed, removes>>

Confirm ==
    /\ ~gone /\ acked < Len(stored) /\ acked' = Len(stored)
    /\ UNCHANGED <<ord, stored, did, facts, live, gone, agent, clears, closed, late, removes>>

\* Also while the host is removed.
Carry ==
    /\ did < Len(stored) /\ did' = did + 1
    /\ live' = (stored[did + 1] = "start") /\ facts' = Append(facts, did + 1)
    /\ UNCHANGED <<ord, acked, stored, gone, agent, clears, closed, late, removes>>

Apply ==
    /\ ~gone /\ facts # <<>> /\ facts' = Tail(facts)
    /\ agent' = IF agent = "noted" /\ Head(facts) \in clears THEN "cleared" ELSE agent
    /\ UNCHANGED <<ord, acked, stored, did, live, gone, clears, closed, late, removes>>

Remove ==
    /\ ~gone /\ removes < MaxRemoves /\ removes' = removes + 1 /\ gone' = TRUE
    /\ agent' = IF ord = <<>> THEN agent ELSE "noted"
    /\ clears' = {} /\ closed' = Len(ord)
    /\ UNCHANGED <<ord, acked, stored, did, facts, live, late>>

\* What an order that was not confirmed is after the return.
Instead(n) ==
    CASE Break = "SentLater" -> ord[n]
      [] Break = "Gap" -> "none"
      [] OTHER -> "end"

Return ==
    /\ gone /\ gone' = FALSE
    /\ LET last == IF Break = "Reused" THEN acked ELSE Len(ord)
           kept == [n \in 1..last |-> IF n > acked THEN Instead(n) ELSE ord[n]] IN
       IF agent = "noted"
         THEN /\ ord' = Append(kept, "end")
              /\ clears' = IF Break = "ReplacedClears" THEN (acked + 1)..(last + 1) ELSE {last + 1}
         ELSE UNCHANGED <<ord, clears>>
    /\ UNCHANGED <<acked, stored, did, facts, live, agent, closed, late, removes>>

Next ==
    \/ \E k \in {"start", "end"} : Write(k)
    \/ Store \/ Confirm \/ Carry \/ Apply \/ Remove \/ Return

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Store) /\ WF_vars(Confirm) /\ WF_vars(Carry) /\ WF_vars(Apply) /\ WF_vars(Return)

TypeOK ==
    /\ \A n \in 1..Len(ord) : ord[n] \in {"start", "end", "none"}
    /\ agent \in {"ours", "noted", "cleared"} /\ did <= Len(stored)

\* An agent that is cleared has no process, and no order that it has stored starts one.
ClearedIsOver ==
    agent = "cleared" => ~live /\ \A n \in (did + 1)..Len(stored) : stored[n] # "start"

\* What was closed by a removal, and is not on the host, never starts anything there.
NoneSent == ~late

\* A host that is back clears its agent, with no word of a person.
AllClear == (agent = "noted") ~> (agent # "noted")
=============================================================================
