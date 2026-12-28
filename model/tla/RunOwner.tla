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
(* (RunWeight.tla), whose name holds the agent's.                           *)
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
    "NoStartCheck"    \* the pid's scope is read without its start time
}

ASSUME Break \in Breaks

Agents == {"a", "b"}
Names == Agents \cup {"none"}

VARIABLES
    scope,    \* process -> the agent whose scope holds it, or "none"
    claim,    \* the agent the wrapper's caller typed
    copy,     \* the name of the working copy the run is in
    at,       \* the process at the wrapper's pid, or 0
    step,     \* the first ask: "unread", "looked", "stored"
    seen,     \* the scope read at the pid
    owner,    \* the row's owner
    held,     \* ghost: the wrapper was there at both reads
    endedBy   \* the agent whose kill_own ended the run, or "none"

vars == <<scope, claim, copy, at, step, seen, owner, held, endedBy>>

Init ==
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
    /\ UNCHANGED <<scope, claim, copy, step, seen, owner, held, endedBy>>

Reuse ==
    /\ at = 0
    /\ at' = 2
    /\ UNCHANGED <<scope, claim, copy, step, seen, owner, held, endedBy>>

Look ==
    /\ step = "unread"
    /\ step' = "looked"
    /\ seen' = IF at = 0 THEN "none" ELSE scope[at]
    /\ held' = (at = 1)
    /\ UNCHANGED <<scope, claim, copy, at, owner, endedBy>>

Store ==
    /\ step = "looked"
    /\ step' = "stored"
    /\ owner' = CASE Break = "NameIsOwner" -> copy
                  [] Break = "ClaimIsOwner" -> claim
                  [] Break = "NoStartCheck" -> seen
                  [] OTHER -> IF at = 1 THEN seen ELSE "none"
    /\ held' = (held /\ at = 1)
    /\ UNCHANGED <<scope, claim, copy, at, seen, endedBy>>

\* Any agent asks `kill_own` with the run's id. A run with no owner is refused to all.
KillOwn(a) ==
    /\ step = "stored"
    /\ endedBy = "none"
    /\ owner = a
    /\ endedBy' = a
    /\ UNCHANGED <<scope, claim, copy, at, step, seen, owner, held>>

Next == Exit \/ Reuse \/ Look \/ Store \/ \E a \in Agents : KillOwn(a)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ scope \in [{1, 2} -> Names]
    /\ {claim, copy, seen, owner, endedBy} \subseteq Names
    /\ at \in 0..2
    /\ step \in {"unread", "looked", "stored"}
    /\ held \in BOOLEAN

\* Only the agent that started the run ends it, whatever name was typed or the copy has.
EndedByOwner == endedBy # "none" => endedBy = scope[1]

\* A run whose wrapper was there when its ask was read has its true owner.
OwnerKnown == (step = "stored" /\ held) => owner = scope[1]

=============================================================================
