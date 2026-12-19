------------------------------- MODULE UnitPush -------------------------------
(***************************************************************************)
(* An agent's push of its own unit branch through the `unit_git` tool      *)
(* (F-696). A plain push only moves the branch forward, so it overwrites   *)
(* nothing. A force push names a lease: the sha caf recorded for the       *)
(* branch at its last push, or "absent" when it recorded none. The remote  *)
(* applies the push only while its branch still holds that sha, in one     *)
(* step (git's `--force-with-lease=<ref>:<sha>`). After a push the remote  *)
(* took, caf records the pushed sha; the record may be lost (a restart,    *)
(* an `Acts` write that fails), and then the record stays older.           *)
(*                                                                         *)
(* Anyone else may push the branch at any time: a person, a raw `git push` *)
(* of the agent, another clone. Caf records none of those, and a fetch     *)
(* moves the remote-tracking ref to whatever the remote holds.             *)
(*                                                                         *)
(* Models `CodingAgentFramework.UnitGit.push/3` (the lease read from the   *)
(* `Acts` rows, the push, the record) and the remote branch.               *)
(*                                                                         *)
(* Left abstract: the commits themselves (a sha is a number, a new push a  *)
(* fresh one); whether a plain push is a fast-forward (the remote refuses  *)
(* it otherwise, and either way it overwrites nothing); trunk and `sync`,  *)
(* which push nothing; other branches, since the tool names only the       *)
(* caller's own.                                                           *)
(*                                                                         *)
(* Break: "none" is the design. "ReadThenForce" reads the remote's sha,    *)
(* compares it with the record, then pushes with a bare `--force`: a push  *)
(* by someone else between the read and the push is overwritten.          *)
(* "Tracking" leases against the remote-tracking ref, git's default lease, *)
(* which a fetch moved onto someone else's sha. Each Break config must     *)
(* fail.                                                                   *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxSha,  \* the most pushes in a behavior: shas are 1..MaxSha, 0 is "absent"
    Break    \* "none", "ReadThenForce" or "Tracking"

ASSUME Break \in {"none", "ReadThenForce", "Tracking"}

Absent == 0

VARIABLES
    remote,    \* the sha the remote branch holds, or Absent
    tracking,  \* the remote-tracking ref in the agent's clone, as last fetched
    recorded,  \* the sha caf last recorded for the branch, or Absent
    ever,      \* every sha caf ever recorded for the branch
    unrec,     \* a sha the remote took from caf and caf has not recorded yet, or Absent
    read,      \* ReadThenForce: the remote's sha as caf read it before its push, or -1
    next,      \* the next fresh sha
    lost       \* ghost: shas a caf force push overwrote that caf never recorded

vars == <<remote, tracking, recorded, ever, unrec, read, next, lost>>

TypeOK ==
    /\ remote \in 0..MaxSha
    /\ tracking \in 0..MaxSha
    /\ recorded \in 0..MaxSha
    /\ ever \subseteq 1..MaxSha
    /\ unrec \in 0..MaxSha
    /\ read \in -1..MaxSha
    /\ next \in 1..(MaxSha + 1)
    /\ lost \subseteq 1..MaxSha

Init ==
    /\ remote = Absent
    /\ tracking = Absent
    /\ recorded = Absent
    /\ ever = {}
    /\ unrec = Absent
    /\ read = -1
    /\ next = 1
    /\ lost = {}

Fresh == next <= MaxSha

\* What a force push overwrites: the remote's sha, a loss unless caf recorded it.
Overwrite(old) == lost' = IF old = Absent \/ old \in ever THEN lost ELSE lost \cup {old}

\* Someone caf does not see pushes the branch.
OtherPush ==
    /\ Fresh
    /\ remote' = next
    /\ next' = next + 1
    /\ UNCHANGED <<tracking, recorded, ever, unrec, read, lost>>

Fetch ==
    /\ tracking' = remote
    /\ UNCHANGED <<remote, recorded, ever, unrec, read, next, lost>>

\* A plain push: the remote moves forward, and the old sha stays in its history.
PlainPush ==
    /\ Fresh /\ unrec = Absent
    /\ remote' = next
    /\ unrec' = next
    /\ next' = next + 1
    /\ UNCHANGED <<tracking, recorded, ever, read, lost>>

\* The design: the lease is the record, and the remote compares and sets in one step.
LeasedPush ==
    /\ Break \in {"none", "Tracking"}
    /\ Fresh /\ unrec = Absent
    /\ LET lease == IF Break = "Tracking" THEN tracking ELSE recorded
       IN IF remote = lease
            THEN /\ Overwrite(remote)
                 /\ remote' = next
                 /\ unrec' = next
                 /\ next' = next + 1
                 /\ UNCHANGED <<tracking, recorded, ever, read>>
            \* Refused `:stale_lease`: nothing moves.
            ELSE UNCHANGED vars

\* ReadThenForce: a read of the remote, then a bare force push in a later step.
ReadRemote ==
    /\ Break = "ReadThenForce"
    /\ read = -1 /\ unrec = Absent
    /\ read' = remote
    /\ UNCHANGED <<remote, tracking, recorded, ever, unrec, next, lost>>

BareForce ==
    /\ Break = "ReadThenForce"
    /\ read # -1 /\ Fresh
    /\ IF read = recorded
         THEN /\ Overwrite(remote)
              /\ remote' = next
              /\ unrec' = next
              /\ next' = next + 1
         ELSE UNCHANGED <<remote, unrec, next, lost>>
    /\ read' = -1
    /\ UNCHANGED <<tracking, recorded, ever>>

\* After the remote took caf's push, caf writes the act; the write may be lost.
Record ==
    /\ unrec # Absent
    /\ recorded' = unrec
    /\ ever' = ever \cup {unrec}
    /\ unrec' = Absent
    /\ UNCHANGED <<remote, tracking, read, next, lost>>

RecordLost ==
    /\ unrec # Absent
    /\ unrec' = Absent
    /\ UNCHANGED <<remote, tracking, recorded, ever, read, next, lost>>

Next ==
    \/ OtherPush \/ Fetch \/ PlainPush \/ LeasedPush
    \/ ReadRemote \/ BareForce \/ Record \/ RecordLost

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* A force push never overwrites a remote sha caf did not record for the   *)
(* branch.                                                                 *)
(***************************************************************************)
NoForeignOverwrite == lost = {}

(* The record is a sha caf pushed, never one it did not. *)
RecordIsOwn == recorded = Absent \/ recorded \in ever
=============================================================================
