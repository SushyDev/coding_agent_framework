------------------------------ MODULE RunBack ------------------------------
(***************************************************************************)
(* A file that a run on another host made, and that comes back to the      *)
(* agent's worktree on a host with a node: `caf-run --fetch` (F-891, unit  *)
(* 10f). The instance has the file already. The rules:                     *)
(*                                                                         *)
(*   1. With the snapshot the node records what is at the path: the hash   *)
(*      of a file, or that there is none. The snapshot's commit can't say  *)
(*      it, as git may ignore the path.                                    *)
(*   2. One rsync brings the file to a folder in the worktree. A step then *)
(*      renames it into place, only if the path is still as recorded. Else *)
(*      it is a conflict, and the agent's file stays.                      *)
(*   3. A step takes only what an rsync brought whole. It removes that     *)
(*      folder as it ends. One that finds nothing whole says so, and the   *)
(*      rsync is made again.                                               *)
(*   4. An answer that did not come is no end: both are made again. A path *)
(*      that has the run's file already is done, and no conflict.          *)
(*   5. Each of the two holds the lock of the run's folder, and begins     *)
(*      only while that folder is there. Its removal holds the lock too,   *)
(*      and removes what an rsync left in the worktree. So nothing is      *)
(*      written after it.                                                  *)
(*   6. The end says `done` only once the file is in its place. When it    *)
(*      can't come for long, the end says that this is not known.          *)
(*                                                                         *)
(* The rename does not compare. What the agent writes between the step's   *)
(* comparison and its rename is lost: `seen` shows that gap, and           *)
(* `NoEditLost` does not claim it. An agent that puts the old file back    *)
(* after the run's came, and before the end is told, may get the run's     *)
(* file once more, if an answer did not come: it is as recorded again.     *)
(*                                                                         *)
(* What it abstracts. A restart of the instance, a cut link and a late     *)
(* answer are one step, Unheard: the instance knows nothing and begins     *)
(* again, while what it sent may still run. One path is enough: a step     *)
(* takes one after the other. The log and the order of the end are         *)
(* HostLog.tla's, and the snapshot is RunTree.tla's.                       *)
(*                                                                         *)
(* Fairness: every step of the framework. None for the agent, a wrapper    *)
(* that ends, a lost store, or an answer that does not come. An rsync may  *)
(* fail each time.                                                         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_RunBack_<value>.cfg that TLC must fail.                         *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxEdits,    \* how often the agent writes the path after the snapshot
    MaxUnheard,  \* how often an answer does not come
    MayLose,     \* TRUE: the node's store may be lost, and its start removes the run's folder
    Break

Breaks == {
    "none",
    "RecordFromCommit",  \* the record is read from the snapshot's commit, and git ignores the path
    "PlaceBlind",        \* the step does not compare
    "PartTaken",         \* the step takes what a cut rsync left
    "NothingIsDone",     \* a step that finds nothing brought says `done`
    "AgainIsConflict",   \* a path that has the run's file already is a conflict
    "Blind",             \* neither the rsync nor the step looks for the run's folder
    "RsyncBlind",        \* the rsync does not
    "RemoveUnderStep",   \* the removal does not wait for the lock
    "EndFirst",          \* the end says `done` once the rsync did
    "TriesForEver"       \* the end waits until the file came
}

ASSUME Break \in Breaks /\ MayLose \in BOOLEAN /\ {MaxEdits, MaxUnheard} \subseteq Nat

\* What is at the path: nothing, the file before the run, the agent's versions from 2 on, the run's
\* file, or a part of it.
Absent == 0
Before == 1
Result == -1
Part == -2

Slots == 1..(MaxUnheard + 1)
None == [k |-> "none", s |-> "none"]

VARIABLES
    file,    \* what is at the path
    edits,
    rec,     \* the record
    dir,     \* the run's folder is there
    temp,    \* what the rsync brought: "none", "part" or "whole"
    proc,    \* slot -> an rsync or a step: "sent", "live" (it has the lock) or "checked"
    seen,    \* what the checked step compared
    cur,     \* the slot whose answer the instance waits for, or 0
    phase,   \* what it does next: "bring" or "place"
    wrap,    \* the wrapper: "waits" or "over"
    said,    \* the end's word, or "none"
    unheard,
    placed,  \* only to state the rules: the run's file was put in place
    lost,    \* an edit was written over that the comparison could see
    late     \* the path was written with the run's folder gone

there == <<cur, phase, said>>
ghosts == <<placed, lost, late>>
vars == <<file, edits, rec, dir, temp, proc, seen, there, wrap, unheard, ghosts>>

Init ==
    /\ file \in {Absent, Before} /\ edits = 0
    /\ rec = IF Break = "RecordFromCommit" THEN Absent ELSE file
    /\ dir = TRUE /\ temp = "none" /\ proc = [p \in Slots |-> None] /\ seen = Absent
    /\ cur = 0 /\ phase = "bring" /\ said = "none" /\ wrap = "waits" /\ unheard = 0
    /\ placed = FALSE /\ lost = FALSE /\ late = FALSE

Locked == \E p \in Slots : proc[p].s \in {"live", "checked"}

-----------------------------------------------------------------------------
\* The agent, and what else happens.

\* Something new, or the old file again, as `git checkout` brings it.
Edit ==
    /\ edits < MaxEdits /\ edits' = edits + 1 /\ file' \in {edits + 2, rec}
    /\ UNCHANGED <<rec, dir, temp, proc, seen, there, wrap, unheard, ghosts>>

\* It heard the end, or was killed.
Over ==
    /\ wrap = "waits" /\ wrap' = "over"
    /\ UNCHANGED <<file, edits, rec, dir, temp, proc, seen, there, unheard, ghosts>>

Unheard ==
    /\ cur # 0 /\ unheard < MaxUnheard /\ unheard' = unheard + 1
    /\ cur' = 0 /\ phase' = "bring"
    /\ UNCHANGED <<file, edits, rec, dir, temp, proc, seen, said, wrap, ghosts>>

-----------------------------------------------------------------------------
\* The instance.

Send ==
    /\ said = "none" /\ wrap = "waits" /\ cur = 0
    /\ LET p == CHOOSE q \in Slots : proc[q] = None /\ \A o \in Slots : proc[o] = None => q <= o
       IN  /\ proc' = [proc EXCEPT ![p] = [k |-> phase, s |-> "sent"]] /\ cur' = p
    /\ UNCHANGED <<file, edits, rec, dir, temp, seen, phase, said, wrap, unheard, ghosts>>

\* Rule 6. What it sent may still run.
GiveUp ==
    /\ said = "none" /\ wrap = "waits" /\ Break # "TriesForEver"
    /\ said' = "unknown" /\ cur' = 0
    /\ UNCHANGED <<file, edits, rec, dir, temp, proc, seen, phase, wrap, unheard, ghosts>>

\* Process p ends with `a`. The instance hears it only if it still waits for it.
Ends(p, a) ==
    /\ proc' = [proc EXCEPT ![p] = None]
    /\ IF p # cur THEN UNCHANGED there
       ELSE /\ cur' = 0
            /\ phase' = IF a = "brought" THEN "place" ELSE "bring"
            /\ said' = CASE a \in {"done", "conflict"} -> a
                         [] a = "gone" -> "unknown"
                         [] a = "brought" /\ Break = "EndFirst" -> "done"
                         [] OTHER -> said

-----------------------------------------------------------------------------
\* The agent's host.

\* Rule 5.
Looks(p) == ~(Break = "Blind" \/ (Break = "RsyncBlind" /\ proc[p].k = "bring"))

Begin(p) ==
    /\ proc[p].s = "sent" /\ ~Locked
    /\ IF dir \/ ~Looks(p) THEN proc' = [proc EXCEPT ![p].s = "live"] /\ UNCHANGED there
                           ELSE Ends(p, "gone")
    /\ UNCHANGED <<file, edits, rec, dir, temp, seen, wrap, unheard, ghosts>>

\* A cut one leaves a part, also where one before it had brought the whole file.
Bring(p) ==
    /\ proc[p] = [k |-> "bring", s |-> "live"]
    /\ \/ temp' = "whole" /\ Ends(p, "brought")
       \/ temp' = "part" /\ Ends(p, "cut")
    /\ UNCHANGED <<file, edits, rec, dir, seen, wrap, unheard, ghosts>>

\* Rules 2, 3 and 4.
Check(p) ==
    /\ proc[p] = [k |-> "place", s |-> "live"]
    /\ CASE temp = "none" \/ (temp = "part" /\ Break # "PartTaken") ->
                /\ Ends(p, IF Break = "NothingIsDone" THEN "done" ELSE "again")
                /\ UNCHANGED <<temp, seen>>
         [] OTHER ->
                IF file = Result
                THEN /\ Ends(p, IF Break = "AgainIsConflict" THEN "conflict" ELSE "done")
                     /\ temp' = "none" /\ UNCHANGED seen
                ELSE IF file = rec \/ Break = "PlaceBlind"
                THEN /\ proc' = [proc EXCEPT ![p].s = "checked"] /\ seen' = file
                     /\ UNCHANGED <<temp, there>>
                ELSE Ends(p, "conflict") /\ temp' = "none" /\ UNCHANGED seen
    /\ UNCHANGED <<file, edits, rec, dir, wrap, unheard, ghosts>>

Move(p) ==
    /\ proc[p].s = "checked"
    /\ file' = IF temp = "part" THEN Part ELSE Result
    /\ placed' = TRUE /\ temp' = "none"
    /\ lost' = (lost \/ (seen = file /\ seen # rec /\ seen > Before))
    /\ late' = (late \/ ~dir)
    /\ Ends(p, "done")
    /\ UNCHANGED <<edits, rec, dir, seen, wrap, unheard>>

RemoveDir ==
    /\ dir /\ (wrap = "over" \/ MayLose) /\ (~Locked \/ Break = "RemoveUnderStep")
    /\ dir' = FALSE /\ temp' = "none"
    /\ UNCHANGED <<file, edits, rec, proc, seen, there, wrap, unheard, ghosts>>

-----------------------------------------------------------------------------

Next ==
    \/ Edit \/ Over \/ Unheard \/ Send \/ GiveUp \/ RemoveDir
    \/ \E p \in Slots : Begin(p) \/ Bring(p) \/ Check(p) \/ Move(p)

Spec ==
    /\ Init /\ [][Next]_vars /\ WF_vars(Send) /\ WF_vars(GiveUp)
    /\ SF_vars(wrap = "over" /\ RemoveDir)
    /\ \A p \in Slots : SF_vars(Begin(p)) /\ WF_vars(Bring(p) \/ Check(p) \/ Move(p))

TypeOK ==
    /\ file \in Part..(MaxEdits + 1) /\ edits \in 0..MaxEdits /\ rec \in {Absent, Before}
    /\ temp \in {"none", "part", "whole"} /\ seen \in Part..(MaxEdits + 1)
    /\ proc \in [Slots -> [k : {"none", "bring", "place"}, s : {"none", "sent", "live", "checked"}]]
    /\ cur \in 0..(MaxUnheard + 1) /\ phase \in {"bring", "place"} /\ wrap \in {"waits", "over"}
    /\ said \in {"none", "done", "conflict", "unknown"} /\ unheard \in 0..MaxUnheard
    /\ {dir, placed, lost, late} \subseteq BOOLEAN

\* No edit is written over that was there as the step compared.
NoEditLost == ~lost

\* Only a whole file comes to the path.
WholeOnly == file # Part

\* `done` means that the run's file was put in its place.
DoneIsThere == said = "done" => placed

\* A conflict means that the agent wrote the path after the snapshot.
ConflictIsReal == said = "conflict" => edits > 0

\* Nothing is written at the path once the run's folder is gone.
NothingLate == ~late

\* The wrapper hears an end, whatever fails.
EndComes == (wrap = "waits") ~> (said # "none" \/ wrap = "over")

\* Nothing of the rsync stays in the worktree once the run is over.
TempGoes == (wrap = "over") ~> [](temp = "none")

=============================================================================
