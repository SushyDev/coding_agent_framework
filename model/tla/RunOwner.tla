------------------------------ MODULE RunOwner ------------------------------
(***************************************************************************)
(* Who owns a run started through the wrapper (F-879). The run's owner is  *)
(* the agent whose scope held the wrapper's process when the framework     *)
(* read its first ask. The ask gives the wrapper's pid and start time. The *)
(* framework reads the pid's scope, then its start time, and stores the    *)
(* owner only when that is the ask's. Two more names come with a run, and  *)
(* neither proves anything: the agent the caller typed, and the name of    *)
(* the working copy it runs in. Only the owner's `kill_own` ends the run.  *)
(*                                                                         *)
(* Models CodingAgentFramework.Own's `owner/2`, which `Runs.Remote` calls  *)
(* at a run's first ask, the owner on the run's row (`Runs.Follow`), and   *)
(* `Own.prove/3` of a run. KillOwn.tla holds a pid's proof and its signal. *)
(* An agent's scope here is its own unit or the unit of a run of its       *)
(* (RunWeight.tla), whose name holds the agent's.                          *)
(*                                                                         *)
(* A node (F-891, `Runs.NodePlug`) makes the same two reads and refuses a  *)
(* run whose typed name is not the owner's, so what it tells the instance  *)
(* is proven. On a host with no scopes nothing can be read: the name stays *)
(* typed, the node says so, and the run has no owner.                      *)
(*                                                                         *)
(* A process is a number, its start time, used once. The wrapper is        *)
(* process 1; process 2 may take its pid once it has ended. The scope,     *)
(* the typed name and the copy's name are any of two agents or none. That  *)
(* a process is moved into another agent's scope is not modeled: agents    *)
(* of one user are not kept from each other by the kernel.                 *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_RunOwner_<value>.cfg that TLC must fail.                        *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Break   \* "none", or the rule removed (see Breaks)

Breaks == {
    "none",
    "NameIsOwner",    \* a run is its copy's name's, and has no other owner (before F-879)
    "ClaimIsOwner",   \* the owner is the agent the caller typed
    "NoStartCheck",   \* the pid's scope is read without its start time
    "NameTaken",      \* a node takes a run in the name of another agent
    "TypedAsProven"   \* a name that was typed, on a host with no scopes, reads as proven
}

ASSUME Break \in Breaks

Agents == {"a", "b"}
Names == Agents \cup {"none"}

VARIABLES
    on,       \* where the wrapper asks: "instance", "node", or "bare", a node whose host has no scopes
    said,     \* a node's word on the typed name: "none", "proven", "typed" or "refused"
    scope,    \* process -> the agent whose scope holds it, or "none"
    claim,    \* the agent the wrapper's caller typed
    copy,     \* the name of the working copy the run is in
    at,       \* the process at the wrapper's pid, or 0
    step,     \* the first ask: "unread", "looked", "stored"
    seen,     \* the scope read at the pid
    owner,    \* the row's owner
    held,     \* ghost: the wrapper was there at both reads
    endedBy   \* the agent whose kill_own ended the run, or "none"

vars == <<on, said, scope, claim, copy, at, step, seen, owner, held, endedBy>>

Init ==
    /\ on \in {"instance", "node", "bare"}
    /\ said = "none"
    /\ scope \in [{1, 2} -> Names]
    /\ claim \in Names
    /\ copy \in Names
    /\ at = 1
    /\ step = "unread"
    /\ seen = "none"
    /\ owner = "none"
    /\ held = FALSE
    /\ endedBy = "none"

\* The wrapper ends, and another process may take its pid.
Exit ==
    /\ at = 1
    /\ at' = 0
    /\ UNCHANGED <<on, said, scope, claim, copy, step, seen, owner, held, endedBy>>

Reuse ==
    /\ at = 0
    /\ at' = 2
    /\ UNCHANGED <<on, said, scope, claim, copy, step, seen, owner, held, endedBy>>

Look ==
    /\ step = "unread"
    /\ step' = "looked"
    /\ seen' = IF at = 0 \/ on = "bare" THEN "none" ELSE scope[at]
    /\ held' = (at = 1)
    /\ UNCHANGED <<on, said, scope, claim, copy, at, owner, endedBy>>

Store ==
    /\ on = "instance"
    /\ step = "looked"
    /\ step' = "stored"
    /\ owner' = CASE Break = "NameIsOwner" -> copy
                  [] Break = "ClaimIsOwner" -> claim
                  [] Break = "NoStartCheck" -> seen
                  [] OTHER -> IF at = 1 THEN seen ELSE "none"
    /\ held' = (held /\ at = 1)
    /\ UNCHANGED <<on, said, scope, claim, copy, at, seen, endedBy>>

\* A node tells the instance the typed name and whether it is proven. Only a proven one is an owner.
Tell ==
    /\ on # "instance"
    /\ step = "looked"
    /\ step' = "stored"
    /\ said' = CASE on = "bare" -> IF Break = "TypedAsProven" THEN "proven" ELSE "typed"
                 [] Break = "NameTaken" -> "proven"
                 [] OTHER -> IF claim # "none" /\ seen = claim /\ (at = 1 \/ Break = "NoStartCheck")
                             THEN "proven" ELSE "refused"
    /\ owner' = IF said' = "proven" THEN claim ELSE "none"
    /\ held' = (held /\ at = 1)
    /\ UNCHANGED <<on, scope, claim, copy, at, seen, endedBy>>

\* Any agent asks `kill_own` with the run's id. A run with no owner is refused to all.
KillOwn(a) ==
    /\ step = "stored"
    /\ endedBy = "none"
    /\ owner = a
    /\ endedBy' = a
    /\ UNCHANGED <<on, said, scope, claim, copy, at, step, seen, owner, held>>

Next == Exit \/ Reuse \/ Look \/ Store \/ Tell \/ \E a \in Agents : KillOwn(a)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ on \in {"instance", "node", "bare"} /\ said \in {"none", "proven", "typed", "refused"}
    /\ scope \in [{1, 2} -> Names]
    /\ {claim, copy, seen, owner, endedBy} \subseteq Names
    /\ at \in 0..2
    /\ step \in {"unread", "looked", "stored"}
    /\ held \in BOOLEAN

\* Only the agent that started the run ends it, whatever name was typed or the copy has.
EndedByOwner == endedBy # "none" => endedBy = scope[1]

\* A run whose wrapper was there when its ask was read has its true owner.
OwnerKnown == (step = "stored" /\ held /\ on = "instance") => owner = scope[1]

\* A name that a node calls proven is the name of the agent that started the run.
ProvenIsTrue == said = "proven" => claim = scope[1]

\* A run under its own agent's name is not refused while its wrapper is there.
RightNameGoes == (step = "stored" /\ held /\ on = "node" /\ claim # "none" /\ claim = scope[1]) => said = "proven"

=============================================================================
