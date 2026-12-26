----------------------------- MODULE NodeSwitch -----------------------------
(***************************************************************************)
(* The switch of a host's node from one release of the app to another,     *)
(* while an agent works there (F-891, unit 6a). The app promises its       *)
(* operator two things of a switch: it ends no agent, and it loses no hook *)
(* answer.                                                                 *)
(*                                                                         *)
(* The new release is built on the host before. The switch names it as the *)
(* one to start and stops the node; the host's keeper (systemd, launchd)   *)
(* starts the node again. The rules:                                       *)
(*                                                                         *)
(* 1. An agent's process is held outside the node's own service, so the    *)
(*    node's end is not its end. The node that starts takes it up from its *)
(*    row and pid record, and starts nothing.                              *)
(* 2. A tool call's hook is a small program on the host that asks the      *)
(*    node. While no node answers, it holds the call and asks again under  *)
(*    the same id, up to a bound. Past the bound it refuses the call, with *)
(*    a text that says to repeat it. It never lets a call through unasked. *)
(*    The bound counts from the hook's start, also while a node holds the  *)
(*    connection and gives no word.                                        *)
(* 3. A node that stops gives no empty answer to a call it has in hand: it *)
(*    breaks the connection, and the hook asks the next node. A decision   *)
(*    is a row before it is an answer, so a call asked again gets the one  *)
(*    it has. The node's own deadline is a row too, and refuses the call.  *)
(*    A refused call made again has a new id, so it is decided anew.       *)
(* 4. A release that does not come up is tried MaxTries times. The keeper's *)
(*    start script then names the one before it again.                     *)
(*                                                                         *)
(* Models modules that do not exist yet: the node's start script and       *)
(* CodingAgentFramework.Link.Node's stop (unit 6a), and the hook's program *)
(* on a node (CodingAgentFramework.Intake, unit 5).                        *)
(*                                                                         *)
(* What it abstracts. One agent, one tool call, one switch, one crash. The *)
(* rules' decision is any, or none in time. What the first of two calls   *)
(* took, and an allow written after its hook gave up, are Intake.tla's     *)
(* (its closed tool hook), and so is the agent's row. What the turn writes *)
(* meanwhile, the messages                                                 *)
(* and the orders across a node's restart are Link.tla's. The build, two   *)
(* switches at once, the mark of a good release, the count of failed       *)
(* starts and the removal are NodeRelease.tla's. The bound's length is not *)
(* modeled: it may pass at any time before the hook has its answer.        *)
(*                                                                         *)
(* Fairness: the hook, its bound and the keeper go on. A switch, a crash,  *)
(* the node's word on a call and a refused call made again get none.       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_NodeSwitch_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    BadNew,   \* TRUE: the new release may fail to come up
    MaxTries, \* failed starts of it before the one before is named again
    Break     \* "none", or the rule removed (see Breaks)

Breaks == {
    "none",
    "StopEndsAgent", \* the agent's process is in the node's service and ends with it
    "Relaunch",      \* the node that starts launches the agents of its rows again
    "DrainPasses",   \* a node that stops answers the call in hand with nothing
    "OpenHook",      \* a hook that finds no node lets the call through
    "OpenDeadline",  \* the node's own deadline lets the call through
    "SameId",        \* a refused call made again finds the row of the one before
    "NoWayBack"      \* a release that does not come up is tried for ever
}

ASSUME BadNew \in BOOLEAN /\ MaxTries \in Nat \ {0} /\ Break \in Breaks

VARIABLES
    node,     \* "up", "stopping" (it takes no new call) or "down"
    rel,      \* the release the start script names: "old" or "new"
    switched, \* the switch was asked
    crashed,  \* the node crashed once
    tries,    \* failed starts of the new release
    call,     \* the tool call: "none", "asking" (the hook holds it), "in" (a node has it), "allow",
              \*   "deny", "refused" (with the text), or "passed" (let through with no decision)
    row,      \* the stored decision of the call: "none", "allow", "deny" or "refuse" (the deadline's)
    tool,     \* the tool ran
    procs     \* the agent's live processes

vars == <<node, rel, switched, crashed, tries, call, row, tool, procs>>

Init ==
    /\ node = "up" /\ rel = "old" /\ switched = FALSE /\ crashed = FALSE /\ tries = 0
    /\ call = "none" /\ row = "none" /\ tool = FALSE /\ procs = 1

\* The switch: the start script names the new release, and the node takes no new call.
Switch ==
    /\ node = "up" /\ ~switched
    /\ node' = "stopping" /\ rel' = "new" /\ switched' = TRUE
    /\ UNCHANGED <<crashed, tries, call, row, tool, procs>>

\* The node's process ends, by the switch or by a crash. The connection of the call in hand
\* breaks, and its hook asks again.
End ==
    /\ node' = "down"
    /\ call' = IF call = "in" THEN "asking" ELSE call
    /\ procs' = IF Break = "StopEndsAgent" THEN 0 ELSE procs
    /\ UNCHANGED <<rel, switched, tries, row, tool>>

Stop ==
    /\ node = "stopping"
    /\ IF Break = "DrainPasses" /\ call = "in"
         THEN /\ call' = "passed" /\ node' = "down"
              /\ UNCHANGED <<rel, switched, tries, row, tool, procs>>
         ELSE End
    /\ UNCHANGED crashed

Crash == node # "down" /\ ~crashed /\ crashed' = TRUE /\ End

\* The keeper starts the release the script names. A new one may fail to come up.
Start ==
    /\ node = "down"
    /\ node' = "up" /\ procs' = IF Break = "Relaunch" THEN procs + 1 ELSE procs
    /\ ~(rel = "new" /\ BadNew)
    /\ UNCHANGED <<rel, switched, crashed, tries, call, row, tool>>

FailStart ==
    /\ node = "down" /\ rel = "new" /\ BadNew
    /\ IF tries + 1 >= MaxTries /\ Break # "NoWayBack"
         THEN rel' = "old" /\ tries' = 0
         ELSE rel' = rel /\ tries' = IF tries < MaxTries THEN tries + 1 ELSE tries
    /\ UNCHANGED <<node, switched, crashed, call, row, tool, procs>>

\* The agent calls the tool, or calls again what was refused: a call with an id of its own.
Call ==
    /\ procs > 0 /\ call \in {"none", "refused"}
    /\ call' = "asking" /\ row' = IF Break = "SameId" THEN row ELSE "none"
    /\ UNCHANGED <<node, rel, switched, crashed, tries, tool, procs>>

Post ==
    /\ call = "asking" /\ node = "up"
    /\ call' = "in"
    /\ UNCHANGED <<node, rel, switched, crashed, tries, row, tool, procs>>

\* The rules decide, or the node's deadline passes, and the row is written before the answer. A call
\* that has a row keeps it.
Decide ==
    /\ call = "in" /\ row = "none" /\ node # "down"
    /\ row' \in {"allow", "deny", "refuse"}
    /\ UNCHANGED <<node, rel, switched, crashed, tries, call, tool, procs>>

Answer ==
    /\ call = "in" /\ row # "none" /\ node # "down"
    /\ call' = IF row # "refuse" THEN row
               ELSE IF Break = "OpenDeadline" THEN "passed" ELSE "refused"
    /\ UNCHANGED <<node, rel, switched, crashed, tries, row, tool, procs>>

\* The hook's bound passes: no node answered, or the one that has the call gave no word.
Bound ==
    /\ call \in {"asking", "in"}
    /\ call' = IF Break = "OpenHook" THEN "passed" ELSE "refused"
    /\ UNCHANGED <<node, rel, switched, crashed, tries, row, tool, procs>>

Run ==
    /\ call \in {"allow", "passed"} /\ ~tool
    /\ tool' = TRUE
    /\ UNCHANGED <<node, rel, switched, crashed, tries, call, row, procs>>

Next ==
    \/ Switch \/ Stop \/ Crash \/ Start \/ FailStart
    \/ Call \/ Post \/ Decide \/ Answer \/ Bound \/ Run

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Stop) /\ WF_vars(Start) /\ WF_vars(FailStart)
    /\ WF_vars(Post) /\ WF_vars(Bound) /\ WF_vars(Run)

-----------------------------------------------------------------------------

TypeOK ==
    /\ node \in {"up", "stopping", "down"} /\ rel \in {"old", "new"}
    /\ switched \in BOOLEAN /\ crashed \in BOOLEAN /\ tries \in 0..MaxTries
    /\ call \in {"none", "asking", "in", "allow", "deny", "refused", "passed"}
    /\ row \in {"none", "allow", "deny", "refuse"} /\ tool \in BOOLEAN /\ procs \in 0..3

\* The first half of the promise: the agent lives through the switch, as one process.
AgentLives == procs = 1

\* The second half: a tool runs only once the rules allowed it.
NotLetThrough == tool => row = "allow"

\* Every call made gets an answer: a decision, or the refusal that says to repeat it.
Answered == [](call = "asking" => <>(call \in {"allow", "deny", "refused"}))

\* A call made again after a refusal is not held to the first one's row.
RepeatIsNew == [][call = "refused" /\ call' = "asking" => row' = "none"]_vars

\* In the end a node runs again, the new release or the one before.
NodeBack == <>[](node = "up")

=============================================================================
