------------------------------ MODULE KillOwn ------------------------------
(***************************************************************************)
(* An agent stops a process of its own (F-697). A pid is the caller's only *)
(* while the process at it is in the caller's scope. The kill proves it    *)
(* (the pid's start time, and the scope's member list), then signals in a  *)
(* later step. Between the two, the process may exit, its pid may be       *)
(* taken by another process (another start time, in any scope), it may    *)
(* leave the scope, or the scope may end. The signal's step reads the      *)
(* start time and the scope again and sends only when both still hold, so  *)
(* a signal reaches only the process proved, and only while it is the     *)
(* caller's.                                                               *)
(*                                                                         *)
(* A run that holds a lease may be in a scope of its own (RunWeight.tla),  *)
(* whose unit is named after its agent's. That scope is the caller's too.  *)
(* The proof keeps which scope it read, and the signal reads that one: a   *)
(* process that went from one to the other since is refused, and the       *)
(* caller may ask again.                                                   *)
(*                                                                         *)
(* Models CodingAgentFramework.Own (`prove/3`; `signal/3`, whose shell     *)
(* reads `/proc/<pid>/stat` and the scope's `cgroup.procs` and sends in    *)
(* one process) and the MCP's `kill_own` tool, which calls them in turn.   *)
(* The read and the send in one shell is taken as one step: the pid is not *)
(* reused between them, as `Holder.Process.signal/4` takes it too.         *)
(*                                                                         *)
(* A process is a number, its start time, used once: a pid taken again is *)
(* taken by a process with a new start time. Two pids and four processes   *)
(* hold every case: reuse by one of the caller's, reuse by another's, an   *)
(* exit, a move out of the scope or into a run's, the scope's end.         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_KillOwn_<value>.cfg that TLC must fail.                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break   \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoStartCheck",   \* the signal reads only the pid, not its start time
    "NoScopeCheck",   \* the signal trusts the proof's scope read
    "AnyRun",         \* a run's scope is the caller's, whichever agent its unit names
    "AgentScopeOnly"  \* a run's scope is nobody's
}

ASSUME Break \in Breaks

Pids == {1, 2}
Procs == 1..4                       \* each process, by its start time
Scopes == {"mine", "run", "other", "otherRun"}  \* the agents' own scopes, and their runs'
Callers == {"mine", "run"}
None == 0

VARIABLES
    at,      \* pid -> the process there, or None
    scope,   \* process -> one of Scopes, "gone" (exited), or "new" (never started)
    proof,   \* the kill under way: <<pid, process, scope>> as proved, or <<>>
    sent     \* ghost: each signal as <<process reached, process proved, reached was mine>>

vars == <<at, scope, proof, sent>>

-----------------------------------------------------------------------------

Init ==
    /\ at = [p \in Pids |-> None]
    /\ scope = [x \in Procs |-> "new"]
    /\ proof = <<>>
    /\ sent = {}

\* A process starts at a free pid, in the caller's scope or another's.
Start(p, x, s) ==
    /\ at[p] = None
    /\ scope[x] = "new"
    /\ at' = [at EXCEPT ![p] = x]
    /\ scope' = [scope EXCEPT ![x] = s]
    /\ UNCHANGED <<proof, sent>>

\* A process exits; its pid is free again.
Exit(p) ==
    /\ at[p] # None
    /\ at' = [at EXCEPT ![p] = None]
    /\ scope' = [scope EXCEPT ![at[p]] = "gone"]
    /\ UNCHANGED <<proof, sent>>

\* A process of the caller's scope is moved out of it.
Leave(p) ==
    /\ at[p] # None
    /\ scope[at[p]] \in Callers
    /\ scope' = [scope EXCEPT ![at[p]] = "other"]
    /\ UNCHANGED <<at, proof, sent>>

\* A run of the caller gets a scope of its own.
Enter(p) ==
    /\ at[p] # None
    /\ scope[at[p]] = "mine"
    /\ scope' = [scope EXCEPT ![at[p]] = "run"]
    /\ UNCHANGED <<at, proof, sent>>

\* The caller's scope ends: every process in it exits.
ScopeEnd ==
    /\ \E p \in Pids : at[p] # None /\ scope[at[p]] = "mine"
    /\ at' = [p \in Pids |-> IF at[p] # None /\ scope[at[p]] = "mine" THEN None ELSE at[p]]
    /\ scope' = [x \in Procs |-> IF scope[x] = "mine" THEN "gone" ELSE scope[x]]
    /\ UNCHANGED <<proof, sent>>

\* The scopes a proof takes as the caller's.
Taken == CASE Break = "AnyRun" -> Callers \cup {"otherRun"}
           [] Break = "AgentScopeOnly" -> {"mine"}
           [] OTHER -> Callers

\* The proof: the pid's process is in a scope of the caller's, read with its start time.
Prove(p) ==
    /\ proof = <<>>
    /\ at[p] # None
    /\ scope[at[p]] \in Taken
    /\ proof' = <<p, at[p], scope[at[p]]>>
    /\ UNCHANGED <<at, scope, sent>>

\* The signal's step: read the start time and the scope again, and send only when both hold.
StartHolds(x) == Break = "NoStartCheck" \/ x = proof[2]
ScopeHolds(x) == Break = "NoScopeCheck" \/ scope[x] = proof[3]

Signal ==
    /\ proof # <<>>
    /\ LET x == at[proof[1]] IN
        /\ IF x # None /\ StartHolds(x) /\ ScopeHolds(x)
             THEN sent' = sent \cup {<<x, proof[2], scope[x] \in Callers>>}
             ELSE UNCHANGED sent
    /\ proof' = <<>>
    /\ UNCHANGED <<at, scope>>

\* Every process has run and exited, and no kill is under way: the bound is reached.
Done ==
    /\ \A x \in Procs : scope[x] = "gone"
    /\ proof = <<>>
    /\ UNCHANGED vars

Next ==
    \/ \E p \in Pids, x \in Procs, s \in Scopes : Start(p, x, s)
    \/ \E p \in Pids : Exit(p) \/ Leave(p) \/ Enter(p) \/ Prove(p)
    \/ ScopeEnd
    \/ Signal
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ at \in [Pids -> Procs \cup {None}]
    /\ scope \in [Procs -> Scopes \cup {"gone", "new"}]
    /\ proof \in {<<>>} \cup (Pids \X Procs \X Scopes)
    /\ sent \subseteq (Procs \X Procs \X BOOLEAN)

\* A signal reaches only the process proved, and only while it is the caller's.
SignalOnlyProved == \A s \in sent : s[1] = s[2] /\ s[3]

\* The caller can prove any process of its own: in its agent's scope or in a run's.
OwnIsProvable ==
    \A p \in Pids :
        proof = <<>> /\ at[p] # None /\ scope[at[p]] \in Callers => ENABLED Prove(p)

=============================================================================
