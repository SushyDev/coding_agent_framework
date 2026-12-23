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
(* the check and the hold at every start, the remove), and                 *)
(* CodingAgentFramework.HomeMove.Encoded (the declared columns and their   *)
(* decoding), CodingAgentFramework.Transcripts.Table (its fold's owner     *)
(* function), CodingAgentFramework.Mailbox.Table (`from_byte`'s owner      *)
(* function), CodingAgentFramework.Stream (the logs it keeps),             *)
(* CodingAgentFramework.HomeMove.Journal (the end of a step written after  *)
(* the step), CodingAgentFramework.HomeMove.Drain (the hold of each        *)
(* home's `home.lock`) and CodingAgentFramework.HomeMove.Files (a move: a  *)
(* rename within one filesystem, else a copy under a partial name,         *)
(* compared, then renamed).                                                *)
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
(* Hard links (F-601): a checkout cloned from a local path shares git's    *)
(* objects by hard links, maybe with a folder outside the trees, and the   *)
(* chown leaves a file another name links to alone. So the repair also     *)
(* repacks each checkout that has them, which gives each object one name.  *)
(* The verify reads every entry's owner: another hard-linked file, which   *)
(* no repack reaches, refuses it until the operator gives it to caf by     *)
(* hand (OwnByHand).                                                       *)
(*                                                                         *)
(* The hold: a run takes both homes' `home.lock` at its check and keeps    *)
(* it to its end; a run that dies gives it back with its process. An app   *)
(* takes the same lock to start, so the tree cannot start (Wake) under a   *)
(* run. The lock is an inode's, and follows it through the move's rename.  *)
(* The check also runs at every start, not once: between two runs, the    *)
(* operator may start the tree again, and a run that skipped the check     *)
(* would then move a home under a live agent.                              *)
(*                                                                         *)
(* A write at the old place (WriteOld) is anything made there after the    *)
(* tree moved: the hold stops apps, not the operator or another program.   *)
(* The remove deletes only what the journal records as copied, and only    *)
(* while it is as it was copied; anything else at the old place refuses   *)
(* the remove, by name, until the operator deals with it (Clear).          *)
(*                                                                         *)
(* Encoded values (F-815): a stored value may hold a path inside an        *)
(* encoding a text search cannot read (an Erlang term, its base64). Each   *)
(* such column is declared, with how to decode it. A value that cannot be  *)
(* decoded, or an undeclared table or column holding the old prefix in any *)
(* form, is `opaque`: the check refuses it before anything changes, until  *)
(* it is declared (Declare). The verify decodes the same way.              *)
(*                                                                         *)
(* Kept files and offsets (F-815): a log a part reads by byte offset with  *)
(* nothing to tell that its bytes moved (Stream's event logs) is never     *)
(* rewritten: its owner names it, the rewrite skips it and journals it as  *)
(* kept (`listed`), and the verify allows the old prefix only in a kept    *)
(* file the journal records. A file that is rewritten moves its bytes      *)
(* (`shifted`), so a stored offset into it is no longer to be trusted      *)
(* (`trusted`): the rewrite runs the owner's function on each such stored  *)
(* value (a transcript's fold), which makes the next read take the file as *)
(* rewritten, whatever the lengths.                                        *)
(*                                                                         *)
(* Fairness: the operator starts the tool again, drains the tree and deals *)
(* with what the remove refused; each step of a run goes on.               *)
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
    "CheckOnce",        \* the check runs only on the first start, not on each resume
    "NoHold",           \* the run checks the lock and lets it go, not holding it to its end
    "RemoveBlind",      \* the remove deletes the old place whole, a later write in it included
    "NoRepack",         \* the repair does not repack: hard-linked objects keep their old owner
    "VerifyBlind",      \* the verify reads that the chown ran, not each entry's owner
    "CheckOpaque",      \* the check lets a value it cannot read or an undeclared column through
    "KeptUnjournaled",  \* a kept file is skipped by the owner's list, never journaled
    "OffsetTrusted"     \* the rewrite leaves a stored offset into a rewritten file trusted
}

ASSUME Break \in Breaks

Trees == {"t1", "t2"}
MaxCrash == 2
MaxWake == 1
MaxWrite == 1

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
    linked,   \* the files another name links to: git's "objects", or "other" files
    owned,    \* the chown: "no", "part" (it left a hard-linked file alone) or "yes"
    journal,  \* the steps whose end the journal holds (and "check" under CheckOnce)
    pc,       \* "idle" (no run), "check", or the step the run does
    held,     \* the run holds both homes' `home.lock`
    live,     \* an agent, service or job runs under the trees
    extra,    \* t -> something was written at t's old place after it moved
    lostWrite,\* the remove deleted such a write
    crashes,  \* how many runs died
    wakes,    \* how many times the operator started the tree again
    writes,   \* how many writes at an old place
    opaque,   \* a value the move cannot read, or an undeclared column, holds the old prefix
    listed,   \* the journal records the kept files, which hold the old prefix
    shifted,  \* a rewritten file's bytes moved
    trusted   \* a stored offset into a rewritten file is taken as good

enc == <<opaque, listed, shifted, trusted>>

vars == <<fs, loc, rw, fixed, linked, owned, journal, pc, held, live, extra, lostWrite, crashes,
          wakes, writes, enc>>

Moved(t) == loc[t] \in {"both", "new"}

\* Every tree is whole at its new place, every path rewritten but in the kept files the journal
\* records, git repaired, the trees owned.
Whole ==
    /\ \A t \in Trees : Moved(t)
    /\ rw = "yes"
    /\ listed
    /\ fixed
    /\ owned = "yes"

\* What the verify finds whole. VerifyBlind: it reads that the chown ran, not each owner.
Verified ==
    IF Break = "VerifyBlind"
    THEN /\ \A t \in Trees : Moved(t)
         /\ rw = "yes"
         /\ listed
         /\ fixed
         /\ owned # "no"
    ELSE IF Break = "KeptUnjournaled"
    \* The verify skips the owner's kept files by their names, not by the journal.
    THEN /\ \A t \in Trees : Moved(t)
         /\ rw = "yes"
         /\ fixed
         /\ owned = "yes"
    ELSE Whole

\* What each step's end means, as the files show it.
Holds(s) ==
    CASE s = "rewrite" -> rw = "yes"
      [] s = "repair" -> fixed
      [] s = "chown" -> owned # "no"
      [] s = "verify" -> Whole
      [] s = "remove" -> \A t \in Trees : loc[t] = "new" /\ ~extra[t]
      [] OTHER -> \E t \in Trees : s = MoveOf[t] /\ Moved(t)

\* The first step the journal does not hold, or "done".
NextStep(j) ==
    IF \E i \in 1..Len(Order) : Order[i] \notin j
    THEN Order[CHOOSE i \in 1..Len(Order) :
                Order[i] \notin j /\ \A k \in 1..(i - 1) : Order[k] \in j]
    ELSE "done"

Finished == "remove" \in journal

\* What the step's own check finds: the verify's is `Verified`.
Passes(s) == IF s = "verify" THEN Verified ELSE Holds(s)

\* The run ends: its process lets go of the locks.
End == /\ pc' = "idle"
       /\ held' = FALSE

-----------------------------------------------------------------------------

Init ==
    /\ fs \in [Trees -> {"same", "cross"}]
    /\ loc = [t \in Trees |-> "old"]
    /\ rw = "no"
    /\ fixed = FALSE
    /\ linked \in SUBSET {"objects", "other"}
    /\ owned = "no"
    /\ journal = {}
    /\ pc = "idle"
    /\ held = FALSE
    /\ live = FALSE
    /\ extra = [t \in Trees |-> FALSE]
    /\ lostWrite = FALSE
    /\ crashes = 0
    /\ wakes = 0
    /\ writes = 0
    /\ opaque \in BOOLEAN
    /\ listed = FALSE
    /\ shifted = FALSE
    /\ trusted = TRUE

\* The operator runs `mix caf.move --apply`.
Start ==
    /\ pc = "idle"
    /\ pc' = "check"
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, held, live, extra, lostWrite,
                   crashes, wakes, writes>>

\* The check: the run takes both homes' locks, which a live tree holds, the tree is drained, and
\* every stored value is readable. Refused otherwise, having changed nothing. Under CheckOnce, a
\* journal that holds "check" skips it; under NoHold, the locks are given back at once; under
\* CheckOpaque, a value it cannot read goes through.
Check ==
    /\ pc = "check"
    /\ IF \/ live /\ ~(Break = "CheckOnce" /\ "check" \in journal)
          \/ opaque /\ Break # "CheckOpaque"
       THEN /\ End
            /\ UNCHANGED journal
       ELSE /\ journal' = IF Break = "CheckOnce" THEN journal \cup {"check"} ELSE journal
            /\ IF NextStep(journal) = "done"
               THEN End
               ELSE /\ pc' = NextStep(journal)
                    /\ held' = (Break # "NoHold")
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, live, extra, lostWrite, crashes, wakes,
                   writes>>

\* A move's work: a rename within one filesystem, else a copy under a partial name, then (once
\* compared with the old) renamed into place.
Move(t) ==
    /\ pc = MoveOf[t]
    /\ \/ loc[t] = "old" /\ fs[t] = "same" /\ loc' = [loc EXCEPT ![t] = "new"]
       \/ loc[t] = "old" /\ fs[t] = "cross" /\ loc' = [loc EXCEPT ![t] = "partial"]
       \/ loc[t] = "partial" /\ loc' = [loc EXCEPT ![t] = "both"]
    /\ UNCHANGED <<enc, fs, rw, fixed, linked, owned, journal, pc, held, live, extra, lostWrite,
                   crashes, wakes, writes>>

\* The rewrite skips the kept files and journals them (KeptUnjournaled: not). Each file it writes
\* moves its bytes; once whole, it has run the owner's function on every stored offset into one
\* (OffsetTrusted: not), which a crash before it leaves for the next run.
Rewrite ==
    /\ pc = "rewrite"
    /\ rw # "yes"
    /\ rw' = IF rw = "no" THEN "part" ELSE "yes"
    /\ listed' = (listed \/ Break # "KeptUnjournaled")
    /\ shifted' = TRUE
    /\ trusted' = IF rw = "part" /\ Break # "OffsetTrusted" THEN FALSE ELSE trusted
    /\ UNCHANGED <<opaque, fs, loc, fixed, linked, owned, journal, pc, held, live, extra,
                   lostWrite, crashes, wakes, writes>>

\* `git worktree repair`, and a repack of each checkout whose objects are hard-linked (NoRepack:
\* no repack), in one idempotent step.
Repair ==
    /\ pc = "repair"
    /\ ~fixed
    /\ fixed' = TRUE
    /\ linked' = IF Break = "NoRepack" THEN linked ELSE linked \ {"objects"}
    /\ UNCHANGED <<enc, fs, loc, rw, owned, journal, pc, held, live, extra, lostWrite, crashes,
                   wakes, writes>>

\* The chown leaves a file another name links to alone.
Chown ==
    /\ pc = "chown"
    /\ owned = "no"
    /\ owned' = IF linked = {} THEN "yes" ELSE "part"
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, journal, pc, held, live, extra, lostWrite,
                   crashes, wakes, writes>>

\* The remove, after the verify again in the same run. The old place of a tree copied across
\* filesystems is deleted while it is as it was copied; a write made there since refuses the
\* remove, and the run ends with the journal as it was (RemoveBlind: deleted with the rest). A
\* rename left no old place, but a write may make one again. RemoveUnverified: at any step.
Remove(t) ==
    /\ IF Break = "RemoveUnverified" THEN pc \notin {"idle", "check"}
                                     ELSE pc = "remove" /\ Verified
    /\ loc[t] \in {"partial", "both"} \/ extra[t]
    /\ IF extra[t] /\ Break # "RemoveBlind"
       THEN /\ End
            /\ UNCHANGED <<enc, loc, extra, lostWrite>>
       ELSE /\ loc' = [loc EXCEPT ![t] = CASE loc[t] = "both" -> "new"
                                           [] loc[t] = "partial" -> "lost"
                                           [] OTHER -> loc[t]]
            /\ extra' = [extra EXCEPT ![t] = FALSE]
            /\ lostWrite' = (lostWrite \/ extra[t])
            /\ UNCHANGED <<enc, pc, held>>
    /\ UNCHANGED <<enc, fs, rw, fixed, linked, owned, journal, live, crashes, wakes, writes>>

\* A step whose work is done writes its end to the journal, and the run goes on to the next
\* (JournalFirst: written before the work). The verify that finds the trees not whole is
\* refused, and the run ends with the journal as it was.
Mark ==
    /\ pc \in Steps
    /\ IF Passes(pc) \/ (Break = "JournalFirst" /\ pc # "verify")
       THEN /\ journal' = journal \cup {pc}
            /\ IF NextStep(journal') = "done"
               THEN End
               ELSE /\ pc' = NextStep(journal')
                    /\ UNCHANGED held
       ELSE /\ pc = "verify"
            /\ End
            /\ UNCHANGED journal
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, live, extra, lostWrite, crashes, wakes,
                   writes>>

\* The run dies anywhere: what it wrote stays, a partial copy and a rewrite half done included.
Crash ==
    /\ pc # "idle"
    /\ crashes < MaxCrash
    /\ End
    /\ crashes' = crashes + 1
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, live, extra, lostWrite, wakes,
                   writes>>

\* The operator starts the tree again, at any time: the app takes the lock a run holds, and is
\* refused while it does. At any time, the operator stops it.
Wake ==
    /\ ~held
    /\ ~Finished
    /\ wakes < MaxWake
    /\ ~live
    /\ live' = TRUE
    /\ wakes' = wakes + 1
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, extra, lostWrite,
                   crashes, writes>>

Drain ==
    /\ live
    /\ live' = FALSE
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, extra, lostWrite,
                   crashes, wakes, writes>>

\* Something is written at a tree's old place after the tree moved.
WriteOld(t) ==
    /\ Moved(t)
    /\ ~Finished
    /\ writes < MaxWrite
    /\ extra' = [extra EXCEPT ![t] = TRUE]
    /\ writes' = writes + 1
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, live, lostWrite,
                   crashes, wakes>>

\* The operator deals with what the remove refused: moves it away, by hand.
Clear(t) ==
    /\ extra[t]
    /\ pc = "idle"
    /\ extra' = [extra EXCEPT ![t] = FALSE]
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, linked, owned, journal, pc, held, live, lostWrite,
                   crashes, wakes, writes>>

\* The operator gives the files the verify named to caf, by hand.
OwnByHand ==
    /\ pc = "idle"
    /\ owned = "part"
    /\ owned' = "yes"
    /\ linked' = {}
    /\ UNCHANGED <<enc, fs, loc, rw, fixed, journal, pc, held, live, extra, lostWrite, crashes,
                   wakes, writes>>

\* The operator declares the column, or its decoding, that the check refused.
Declare ==
    /\ pc = "idle"
    /\ opaque
    /\ opaque' = FALSE
    /\ UNCHANGED <<listed, shifted, trusted, fs, loc, rw, fixed, linked, owned, journal, pc, held,
                   live, extra, lostWrite, crashes, wakes, writes>>

Done ==
    /\ Finished
    /\ pc = "idle"
    /\ UNCHANGED vars

Next ==
    \/ Start \/ Check \/ Rewrite \/ Repair \/ Chown \/ Mark \/ Crash \/ Wake \/ Drain \/ Done
    \/ OwnByHand \/ Declare
    \/ \E t \in Trees : Move(t) \/ Remove(t) \/ WriteOld(t) \/ Clear(t)

\* The operator starts the tool again while the move is not finished; a second apply after it
\* is a no-op, which the spec shows as Start and Check alone. The operator's Clear and
\* OwnByHand are strong: a run that starts again keeps them from being enabled for good.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(~Finished /\ Start)
    /\ WF_vars(Check)
    /\ WF_vars(Drain)
    /\ WF_vars(Rewrite) /\ WF_vars(Repair) /\ WF_vars(Chown) /\ WF_vars(Mark)
    /\ \A t \in Trees : WF_vars(Move(t)) /\ WF_vars(Remove(t)) /\ SF_vars(Clear(t))
    /\ SF_vars(OwnByHand) /\ SF_vars(Declare)

-----------------------------------------------------------------------------

TypeOK ==
    /\ fs \in [Trees -> {"same", "cross"}]
    /\ loc \in [Trees -> Places]
    /\ rw \in {"no", "part", "yes"}
    /\ fixed \in BOOLEAN
    /\ linked \subseteq {"objects", "other"}
    /\ owned \in {"no", "part", "yes"}
    /\ journal \subseteq Steps \cup {"check"}
    /\ pc \in Steps \cup {"idle", "check"}
    /\ held \in BOOLEAN
    /\ live \in BOOLEAN
    /\ extra \in [Trees -> BOOLEAN]
    /\ lostWrite \in BOOLEAN
    /\ crashes \in 0..MaxCrash
    /\ wakes \in 0..MaxWake
    /\ writes \in 0..MaxWrite
    /\ opaque \in BOOLEAN
    /\ listed \in BOOLEAN
    /\ shifted \in BOOLEAN
    /\ trusted \in BOOLEAN

\* Every tree is whole somewhere at every moment.
NoLoss == \A t \in Trees : loc[t] # "lost"

\* The journal never holds the end of a step that is not done.
JournalTrue == \A s \in journal \cap Steps : Holds(s)

\* No step changes a file while an agent, service or job runs under the trees.
ActsDrained == pc \in Steps => ~live

\* A rename never meets a copy: a tree is copied only across filesystems.
CopyOnlyAcross == \A t \in Trees : loc[t] \in {"partial", "both"} => fs[t] = "cross"

\* The remove never deletes what was written at an old place after the move.
NoLostWrite == ~lostWrite

\* A verify that passed found every file given to caf, a hard-linked one included.
VerifiedOwned == "verify" \in journal => owned = "yes"

\* The chown never meets a hard-linked git object: the repair repacked it.
ObjectsRepacked == owned # "no" => "objects" \notin linked

\* No step changes a file while a value the move cannot read holds the old prefix.
ActsReadable == pc \in Steps => ~opaque

\* A verify that passed found the files that keep the old prefix recorded in the journal.
KeptJournaled == "verify" \in journal => listed

\* No kept offset is trusted over a file whose bytes moved, once the rewrite is whole.
NoTrustedShift == rw = "yes" => ~(shifted /\ trusted)

\* Once finished, a run changes nothing.
SecondRunNoOp ==
    [][Finished => UNCHANGED <<loc, rw, fixed, linked, owned, journal>>]_vars

\* The move finishes: every tree at its new place alone, verified and the old removed.
Finishes == <>(Finished /\ \A t \in Trees : loc[t] = "new")

=============================================================================
