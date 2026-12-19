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
(* Models CodingAgentFramework.Own (`prove/3`; `signal/3`, whose shell     *)
(* reads `/proc/<pid>/stat` and the scope's `cgroup.procs` and sends in    *)
(* one process) and the MCP's `kill_own` tool, which calls them in turn.   *)
(* The read and the send in one shell is taken as one step: the pid is not *)
(* reused between them, as `Holder.Process.signal/4` takes it too.         *)
(*                                                                         *)
(* A process is a number, its start time, used once: a pid taken again is *)
(* taken by a process with a new start time. Two pids and four processes   *)
(* hold every case: reuse by one of the caller's, reuse by another's, an   *)
(* exit, a move out of the scope, the scope's end.                         *)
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
    "NoScopeCheck"    \* the signal trusts the proof's scope read
}

ASSUME Break \in Breaks

Pids == {1, 2}
Procs == 1..4                       \* each process, by its start time
Scopes == {"mine", "other"}
None == 0

VARIABLES
    at,      \* pid -> the process there, or None
    scope,   \* process -> "mine", "other", "gone" (exited), or "new" (never started)
    proof,   \* the kill under way: <<pid, process>> as proved, or <<>>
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
    /\ scope[at[p]] = "mine"
    /\ scope' = [scope EXCEPT ![at[p]] = "other"]
    /\ UNCHANGED <<at, proof, sent>>

\* The caller's scope ends: every process in it exits.
ScopeEnd ==
    /\ \E p \in Pids : at[p] # None /\ scope[at[p]] = "mine"
    /\ at' = [p \in Pids |-> IF at[p] # None /\ scope[at[p]] = "mine" THEN None ELSE at[p]]
    /\ scope' = [x \in Procs |-> IF scope[x] = "mine" THEN "gone" ELSE scope[x]]
    /\ UNCHANGED <<proof, sent>>

\* The proof: the pid's process is in the caller's scope, read with its start time.
Prove(p) ==
    /\ proof = <<>>
    /\ at[p] # None
    /\ scope[at[p]] = "mine"
    /\ proof' = <<p, at[p]>>
    /\ UNCHANGED <<at, scope, sent>>

\* The signal's step: read the start time and the scope again, and send only when both hold.
StartHolds(x) == Break = "NoStartCheck" \/ x = proof[2]
ScopeHolds(x) == Break = "NoScopeCheck" \/ scope[x] = "mine"

Signal ==
    /\ proof # <<>>
    /\ LET x == at[proof[1]] IN
        /\ IF x # None /\ StartHolds(x) /\ ScopeHolds(x)
             THEN sent' = sent \cup {<<x, proof[2], scope[x] = "mine">>}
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
    \/ \E p \in Pids : Exit(p) \/ Leave(p) \/ Prove(p)
    \/ ScopeEnd
    \/ Signal
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ at \in [Pids -> Procs \cup {None}]
    /\ scope \in [Procs -> Scopes \cup {"gone", "new"}]
    /\ proof \in {<<>>} \cup (Pids \X Procs)
    /\ sent \subseteq (Procs \X Procs \X BOOLEAN)

\* A signal reaches only the process proved, and only while it is the caller's.
SignalOnlyProved == \A s \in sent : s[1] = s[2] /\ s[3]

=============================================================================
