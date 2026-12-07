------------------------------ MODULE HomeMove ------------------------------
(***************************************************************************)
(* The move of a workstation's framework data to the caf user (F-470):    *)
(* `mix caf.move`, run by the operator as root, moves each tree (the       *)
(* framework home and the other trees it names, such as account homes) to  *)
(* its new place, rewrites every stored path, repairs git's worktrees,     *)
(* gives the trees to caf, verifies, and removes what is left at the old   *)
(* place. Each step is idempotent, and its end is written to a journal in  *)
(* the new home, so a run that dies anywhere is started again and goes on  *)
(* from the first step the journal does not hold.                          *)
(*                                                                         *)
(* Models CodingAgentFramework.HomeMove (run/2's steps and their order,    *)
(* the check at every start), CodingAgentFramework.HomeMove.Journal (the   *)
(* end of a step written after the step) and                               *)
(* CodingAgentFramework.HomeMove.Trees (a move: a rename within one        *)
(* filesystem, else a copy under a partial name, compared, then renamed).  *)
(*                                                                         *)
(* A tree is `old` (at its old place only), `partial` (a copy under way:   *)
(* the old whole, a partial copy beside the new place), `both` (the old    *)
(* and a whole copy at the new place), `new` (at the new place only), or   *)
(* `lost` (neither place holds it whole). A rename is atomic. A run that   *)
(* finds a partial copy removes it and copies again, which the spec folds  *)
(* into the copy's end. The rewrite is one step over many files, each      *)
(* written whole, so a run that dies in it leaves it `part` done; a later  *)
(* run does it again, and a path already rewritten holds no old prefix to  *)
(* rewrite. The repair and the chown are each one idempotent step.         *)
(*                                                                         *)
(* The check runs at every start, not once: between two runs, the operator *)
(* may start the tree again (Wake), and a run that skipped the check would *)
(* then move a home under a live agent. The operator does not start the    *)
(* tree while a run goes on; the spec bounds wakes and deaths.             *)
(*                                                                         *)
(* Fairness: the operator starts the tool again and drains the tree; each  *)
(* step of a run goes on.                                                  *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_HomeMove_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Break   \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "JournalFirst",     \* a step's end is written to the journal before the step is done
    "RemoveUnverified", \* the old place is removed before a verify passed
    "CheckOnce"         \* the check runs only on the first start, not on each resume
}

ASSUME Break \in Breaks

Trees == {"t1", "t2"}
MaxCrash == 2
MaxWake == 1

\* The steps, in order. "check" is not one: it runs at every start and is never journaled,
\* except under CheckOnce.
Order == <<"move_t1", "move_t2", "rewrite", "repair", "chown", "verify", "remove">>
Steps == {Order[i] : i \in 1..Len(Order)}
MoveOf == [t \in Trees |-> IF t = "t1" THEN "move_t1" ELSE "move_t2"]

Places == {"old", "partial", "both", "new", "lost"}

VARIABLES
    fs,       \* t -> "same" (old and new place on one filesystem) or "cross"
    loc,      \* t -> one of Places
    rw,       \* the rewrite: "no", "part" or "yes"
    fixed,    \* git's worktrees repaired
    owned,    \* the trees given to caf
    journal,  \* the steps whose end the journal holds (and "check" under CheckOnce)
    pc,       \* "idle" (no run), "check", or the step the run does
    live,     \* an agent, service or job runs under the trees
    crashes,  \* how many runs died
    wakes     \* how many times the operator started the tree again

vars == <<fs, loc, rw, fixed, owned, journal, pc, live, crashes, wakes>>

Moved(t) == loc[t] \in {"both", "new"}

\* Every tree is whole at its new place, every path rewritten, git repaired, the trees owned.
Whole ==
    /\ \A t \in Trees : Moved(t)
    /\ rw = "yes"
    /\ fixed
    /\ owned

\* What each step's end means, as the files show it.
Holds(s) ==
    CASE s = "rewrite" -> rw = "yes"
      [] s = "repair" -> fixed
      [] s = "chown" -> owned
      [] s = "verify" -> Whole
      [] s = "remove" -> \A t \in Trees : loc[t] = "new"
      [] OTHER -> \E t \in Trees : s = MoveOf[t] /\ Moved(t)

\* The first step the journal does not hold, or "done".
NextStep(j) ==
    IF \E i \in 1..Len(Order) : Order[i] \notin j
    THEN Order[CHOOSE i \in 1..Len(Order) :
                Order[i] \notin j /\ \A k \in 1..(i - 1) : Order[k] \in j]
    ELSE "done"

Finished == "remove" \in journal

-----------------------------------------------------------------------------

Init ==
    /\ fs \in [Trees -> {"same", "cross"}]
    /\ loc = [t \in Trees |-> "old"]
    /\ rw = "no"
    /\ fixed = FALSE
    /\ owned = FALSE
    /\ journal = {}
    /\ pc = "idle"
    /\ live = FALSE
    /\ crashes = 0
    /\ wakes = 0

\* The operator runs `mix caf.move --apply`.
Start ==
    /\ pc = "idle"
    /\ pc' = "check"
    /\ UNCHANGED <<fs, loc, rw, fixed, owned, journal, live, crashes, wakes>>

\* The check: the tree is drained (no agent, service or job runs). Refused otherwise, having
\* changed nothing. Under CheckOnce, a journal that holds "check" skips it.
Check ==
    /\ pc = "check"
    /\ IF live /\ ~(Break = "CheckOnce" /\ "check" \in journal)
       THEN /\ pc' = "idle"
            /\ UNCHANGED journal
       ELSE /\ journal' = IF Break = "CheckOnce" THEN journal \cup {"check"} ELSE journal
            /\ pc' = IF NextStep(journal) = "done" THEN "idle" ELSE NextStep(journal)
    /\ UNCHANGED <<fs, loc, rw, fixed, owned, live, crashes, wakes>>

\* A move's work: a rename within one filesystem, else a copy under a partial name, then (once
\* compared with the old) renamed into place.
Move(t) ==
    /\ pc = MoveOf[t]
    /\ \/ loc[t] = "old" /\ fs[t] = "same" /\ loc' = [loc EXCEPT ![t] = "new"]
       \/ loc[t] = "old" /\ fs[t] = "cross" /\ loc' = [loc EXCEPT ![t] = "partial"]
       \/ loc[t] = "partial" /\ loc' = [loc EXCEPT ![t] = "both"]
    /\ UNCHANGED <<fs, rw, fixed, owned, journal, pc, live, crashes, wakes>>

Rewrite ==
    /\ pc = "rewrite"
    /\ rw # "yes"
    /\ rw' = IF rw = "no" THEN "part" ELSE "yes"
    /\ UNCHANGED <<fs, loc, fixed, owned, journal, pc, live, crashes, wakes>>

Repair ==
    /\ pc = "repair"
    /\ ~fixed
    /\ fixed' = TRUE
    /\ UNCHANGED <<fs, loc, rw, owned, journal, pc, live, crashes, wakes>>

Chown ==
    /\ pc = "chown"
    /\ ~owned
    /\ owned' = TRUE
    /\ UNCHANGED <<fs, loc, rw, fixed, journal, pc, live, crashes, wakes>>

\* The old place of a tree copied across filesystems is removed. A rename left none. Only
\* after a verify passed (RemoveUnverified: at any step of a run).
Remove(t) ==
    /\ IF Break = "RemoveUnverified" THEN pc \notin {"idle", "check"} ELSE pc = "remove"
    /\ loc[t] \in {"partial", "both"}
    /\ loc' = [loc EXCEPT ![t] = IF loc[t] = "both" THEN "new" ELSE "lost"]
    /\ UNCHANGED <<fs, rw, fixed, owned, journal, pc, live, crashes, wakes>>

\* A step whose work is done writes its end to the journal, and the run goes on to the next
\* (JournalFirst: written before the work). The verify that finds the trees not whole is
\* refused, and the run ends with the journal as it was.
Mark ==
    /\ pc \in Steps
    /\ IF Holds(pc) \/ (Break = "JournalFirst" /\ pc # "verify")
       THEN /\ journal' = journal \cup {pc}
            /\ pc' = IF NextStep(journal') = "done" THEN "idle" ELSE NextStep(journal')
       ELSE /\ pc = "verify"
            /\ pc' = "idle"
            /\ UNCHANGED journal
    /\ UNCHANGED <<fs, loc, rw, fixed, owned, live, crashes, wakes>>

\* The run dies anywhere: what it wrote stays, a partial copy and a rewrite half done included.
Crash ==
    /\ pc # "idle"
    /\ crashes < MaxCrash
    /\ pc' = "idle"
    /\ crashes' = crashes + 1
    /\ UNCHANGED <<fs, loc, rw, fixed, owned, journal, live, wakes>>

\* Between runs, the operator starts the tree again; at any time, the operator stops it.
Wake ==
    /\ pc = "idle"
    /\ ~Finished
    /\ wakes < MaxWake
    /\ ~live
    /\ live' = TRUE
    /\ wakes' = wakes + 1
    /\ UNCHANGED <<fs, loc, rw, fixed, owned, journal, pc, crashes>>

Drain ==
    /\ live
    /\ live' = FALSE
    /\ UNCHANGED <<fs, loc, rw, fixed, owned, journal, pc, crashes, wakes>>

Done ==
    /\ Finished
    /\ pc = "idle"
    /\ UNCHANGED vars

Next ==
    \/ Start \/ Check \/ Rewrite \/ Repair \/ Chown \/ Mark \/ Crash \/ Wake \/ Drain \/ Done
    \/ \E t \in Trees : Move(t) \/ Remove(t)

\* The operator starts the tool again while the move is not finished; a second apply after it
\* is a no-op, which the spec shows as Start and Check alone.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(~Finished /\ Start)
    /\ WF_vars(Check)
    /\ WF_vars(Drain)
    /\ WF_vars(Rewrite) /\ WF_vars(Repair) /\ WF_vars(Chown) /\ WF_vars(Mark)
    /\ \A t \in Trees : WF_vars(Move(t)) /\ WF_vars(Remove(t))

-----------------------------------------------------------------------------

TypeOK ==
    /\ fs \in [Trees -> {"same", "cross"}]
    /\ loc \in [Trees -> Places]
    /\ rw \in {"no", "part", "yes"}
    /\ fixed \in BOOLEAN
    /\ owned \in BOOLEAN
    /\ journal \subseteq Steps \cup {"check"}
    /\ pc \in Steps \cup {"idle", "check"}
    /\ live \in BOOLEAN
    /\ crashes \in 0..MaxCrash
    /\ wakes \in 0..MaxWake

\* Every tree is whole somewhere at every moment.
NoLoss == \A t \in Trees : loc[t] # "lost"

\* The journal never holds the end of a step that is not done.
JournalTrue == \A s \in journal \cap Steps : Holds(s)

\* No step changes a file while an agent, service or job runs under the trees.
ActsDrained == pc \in Steps => ~live

\* A rename never meets a copy: a tree is copied only across filesystems.
CopyOnlyAcross == \A t \in Trees : loc[t] \in {"partial", "both"} => fs[t] = "cross"

\* Once finished, a run changes nothing.
SecondRunNoOp ==
    [][Finished => UNCHANGED <<loc, rw, fixed, owned, journal>>]_vars

\* The move finishes: every tree at its new place alone, verified and the old removed.
Finishes == <>(Finished /\ \A t \in Trees : loc[t] = "new")

=============================================================================
