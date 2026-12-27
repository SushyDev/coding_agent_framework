----------------------------- MODULE CallOrder -----------------------------
(***************************************************************************)
(* The order of an agent's tool calls that were told "later" (F-891, unit  *)
(* 8; HostCall.tla has one call by itself). An agent on another host makes *)
(* a call while its link is down. It is told "later" and makes the next    *)
(* one. Both cross once the link is back. The rules:                       *)
(*                                                                         *)
(* 1. The fact of a call names, in `after`, the earlier calls of its agent *)
(*    that the node had answered "later" and whose outcome it did not have *)
(*    when it stored this one.                                             *)
(* 2. The instance begins a call once each call that it names has an       *)
(*    outcome. One that it has no row of holds up nothing.                 *)
(* 3. Calls that an agent makes at once, none of them told "later" yet,    *)
(*    are free of each other, as with the link up.                         *)
(*                                                                         *)
(* Models CodingAgentFramework.MCP.HostCalls and MCP.HostCaller, and the   *)
(* node's calls, which do not exist yet.                                   *)
(*                                                                         *)
(* What it abstracts. Facts cross once and in turn (Link.tla). A call that *)
(* a restart cut has the outcome unknown, so a restart is a Finish here    *)
(* (HostCall.tla). An early answer is an outcome: what goes on after it is *)
(* not waited for. A node that lost its store knows no earlier call and    *)
(* names none, so no order is kept over that.                              *)
(*                                                                         *)
(* Fairness: every step of the instance and the link. None for the node's  *)
(* word "later", an agent that makes a call, or a person's pass.           *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_CallOrder_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxCalls,
    Break    \* "none", "Ignored", "NewestOnly" or "UnknownHolds"

Calls == 1..MaxCalls

VARIABLES
    made,     \* how many calls the agent made; call n is the n-th
    node,     \* each call at the node: "none", "open", "later", or "known" (it has the outcome)
    after,    \* the calls that the fact names
    owes,     \* a ghost: the calls told "later" with no outcome at the node as this one was made
    crossed,  \* how many facts the instance took
    inst,     \* each call there: "none", "owed", "going", "over", or "gone" (passed over, no row)
    ahead     \* a ghost: a call began before one that it had to wait for

vars == <<made, node, after, owes, crossed, inst, ahead>>

Init ==
    /\ made = 0 /\ crossed = 0 /\ ahead = FALSE
    /\ node = [c \in Calls |-> "none"] /\ inst = [c \in Calls |-> "none"]
    /\ after = [c \in Calls |-> {}] /\ owes = [c \in Calls |-> {}]

Newest(S) == {c \in S : \A d \in S : d <= c}

\* Rule 1.
Make ==
    /\ made < MaxCalls /\ made' = made + 1
    /\ LET open == {c \in Calls : node[c] = "later"} IN
         /\ owes' = [owes EXCEPT ![made + 1] = open]
         /\ after' = [after EXCEPT ![made + 1] = IF Break = "NewestOnly" THEN Newest(open) ELSE open]
    /\ node' = [node EXCEPT ![made + 1] = "open"]
    /\ UNCHANGED <<crossed, inst, ahead>>

SayLater(c) ==
    /\ node[c] = "open" /\ node' = [node EXCEPT ![c] = "later"]
    /\ UNCHANGED <<made, after, owes, crossed, inst, ahead>>

Cross ==
    /\ crossed < made /\ crossed' = crossed + 1
    /\ inst' = [inst EXCEPT ![crossed + 1] = "owed"]
    /\ UNCHANGED <<made, node, after, owes, ahead>>

\* A person passes over the fact. One whose id can be read gets the outcome unknown.
Pass ==
    /\ crossed < made /\ crossed' = crossed + 1
    /\ \E to \in {"over", "gone"} : inst' = [inst EXCEPT ![crossed + 1] = to]
    /\ UNCHANGED <<made, node, after, owes, ahead>>

Over(c) == inst[c] = "over" \/ (inst[c] \in {"none", "gone"} /\ Break # "UnknownHolds")

\* Rule 2.
Begin(c) ==
    /\ inst[c] = "owed"
    /\ Break = "Ignored" \/ \A d \in after[c] : Over(d)
    /\ inst' = [inst EXCEPT ![c] = "going"]
    /\ ahead' = (ahead \/ \E d \in owes[c] : inst[d] \in {"none", "owed", "going"})
    /\ UNCHANGED <<made, node, after, owes, crossed>>

Finish(c) ==
    /\ inst[c] = "going" /\ inst' = [inst EXCEPT ![c] = "over"]
    /\ UNCHANGED <<made, node, after, owes, crossed, ahead>>

\* The answer's order reaches the node.
Learn(c) ==
    /\ inst[c] = "over" /\ node[c] \in {"open", "later"} /\ node' = [node EXCEPT ![c] = "known"]
    /\ UNCHANGED <<made, after, owes, crossed, inst, ahead>>

Next ==
    \/ Make \/ Cross \/ Pass
    \/ \E c \in Calls : SayLater(c) \/ Begin(c) \/ Finish(c) \/ Learn(c)

Fairness ==
    /\ WF_vars(Cross)
    /\ \A c \in Calls : WF_vars(Begin(c)) /\ WF_vars(Finish(c)) /\ WF_vars(Learn(c))

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK ==
    /\ made \in 0..MaxCalls /\ crossed \in 0..made /\ ahead \in BOOLEAN
    /\ node \in [Calls -> {"none", "open", "later", "known"}]
    /\ inst \in [Calls -> {"none", "owed", "going", "over", "gone"}]
    /\ after \in [Calls -> SUBSET Calls] /\ owes \in [Calls -> SUBSET Calls]

\* No call begins before an earlier one that its agent was told "later" for, and has no outcome of.
InOrder == ~ahead

\* No call waits for ever.
AllBegin == \A c \in Calls : (made >= c) ~> (inst[c] \in {"over", "gone"})
=============================================================================
