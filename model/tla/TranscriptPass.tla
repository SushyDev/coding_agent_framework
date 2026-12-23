---------------------------- MODULE TranscriptPass ----------------------------
(***************************************************************************)
(* A pass of the transcripts reader over the sessions it knows (F-743).   *)
(* A pass first sizes every known file in a few shell runs, then reads    *)
(* only a file whose size differs from the size it saw at its last read.  *)
(* So an ended session whose file has not changed is never read, and a    *)
(* pass costs its sizing runs and one read per changed session. One file  *)
(* stands for each: the files are sized and read independently.          *)
(*                                                                         *)
(* The file grows (Claude Code appends lines) or is rewritten (shrunk or  *)
(* replaced). A read goes on from the fold's offset to the file's end at  *)
(* that moment, which can be past the size the pass saw; it finds a       *)
(* rewrite by its seam and folds the new file from its start. A sizing   *)
(* can fail, for the whole run or for one file: that file is named in the *)
(* pass's failed list and sized again by the next pass. A read can fail.  *)
(* The reader can restart in the middle of a pass.                        *)
(*                                                                         *)
(* The size a pass compares with (`seen`) is the fold's own offset: the   *)
(* bytes the last read consumed, not the size the pass saw before it      *)
(* read. So the code keeps no size of its own, a restart loses nothing,   *)
(* and a file rewritten between its sizing and its read is compared with *)
(* what was read of it (`SeenIsOffset`; Break "SeenSized" shows why).     *)
(*                                                                         *)
(* Models CodingAgentFramework.Transcripts: read/3 and its timer pass     *)
(* (`read_now`, `sizes`, `unchanged?`).                                    *)
(*                                                                         *)
(* The sessions a timer pass covers (F-819): the known ones and those the  *)
(* app's live list (`live:`, Sessions.Agents.live_sessions/2) names, read  *)
(* at the pass's start. The list is read again at each pass and nothing    *)
(* of it is kept between passes, so a live session is one more file        *)
(* here, read under the same rules from its first pass on.                 *)
(*                                                                         *)
(* Left abstract: the lines and the fold (TurnCost.tla models the read    *)
(* and its save); the subagents' files, sized in the same run and read    *)
(* under the same rule; the seam, taken to find every rewrite it reads.   *)
(* The gate's one blind spot is stated, not hidden: a rewritten file that *)
(* is sized at exactly the size last seen looks unchanged (`Blind`) until *)
(* it grows. Claude Code only appends to a transcript.                    *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_TranscriptPass_<value>.cfg that TLC must fail.             *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxSize,   \* the file's largest size, in lines
    Rewrites,  \* the most times the file is rewritten
    Fails,     \* the most failed sizings and reads together
    Restarts,  \* the most restarts of the reader
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "SkipShrunk",     \* a file no larger than seen is taken as unchanged
    "SeenSized",      \* a read records the size the pass saw before it, not its end
    "SeenOnFailure",  \* a failed read still records the size as seen
    "SkipUnsized"     \* a file that could not be sized is passed over, named nowhere
}

ASSUME Break \in Breaks

Unsized == -1
Sizes == 0..MaxSize

VARIABLES
    size,      \* the file's size
    gen,       \* the file's generation: a rewrite makes a new one
    rewrites,  \* the rewrites so far
    off,       \* the fold's offset
    fgen,      \* the generation the fold read
    seen,      \* the size the gate compares with: the fold's offset by design
    sized,     \* this pass's size of the file, or Unsized
    phase,     \* "idle", or "sized" (the pass has its size, not yet its read)
    outcome,   \* ghost: what the last pass did with the file
    fails,     \* the failures so far
    restarts   \* the restarts so far

vars == <<size, gen, rewrites, off, fgen, seen, sized, phase, outcome, fails, restarts>>

\* The gate: the file has not changed since its last read.
Unchanged ==
    IF Break = "SkipShrunk" THEN sized <= seen ELSE sized = seen

-----------------------------------------------------------------------------

Init ==
    /\ size = 0 /\ gen = 0 /\ rewrites = 0
    /\ off = 0 /\ fgen = 0 /\ seen = 0
    /\ sized = 0 /\ phase = "idle" /\ outcome = "none"
    /\ fails = 0 /\ restarts = 0

\* Claude Code appends a line.
Append ==
    /\ size < MaxSize
    /\ size' = size + 1
    /\ UNCHANGED <<gen, rewrites, off, fgen, seen, sized, phase, outcome, fails, restarts>>

\* The file is shrunk or replaced, at any size.
Rewrite ==
    /\ rewrites < Rewrites
    /\ size' \in Sizes
    /\ gen' = gen + 1
    /\ rewrites' = rewrites + 1
    /\ UNCHANGED <<off, fgen, seen, sized, phase, outcome, fails, restarts>>

\* The pass's sizing run: the file's size, or none (the run or the file failed).
Size ==
    /\ phase = "idle"
    /\ \/ sized' = size /\ UNCHANGED fails
       \/ fails < Fails /\ sized' = Unsized /\ fails' = fails + 1
    /\ phase' = "sized"
    /\ UNCHANGED <<size, gen, rewrites, off, fgen, seen, outcome, restarts>>

\* A file that could not be sized is named in the pass's failed list, and its
\* seen size stays, so the next pass sizes it again.
NotSized ==
    /\ phase = "sized" /\ sized = Unsized
    /\ outcome' = IF Break = "SkipUnsized" THEN "skipped" ELSE "failed"
    /\ phase' = "idle"
    /\ UNCHANGED <<size, gen, rewrites, off, fgen, seen, sized, fails, restarts>>

\* An unchanged file is not read.
Skip ==
    /\ phase = "sized" /\ sized # Unsized /\ Unchanged
    /\ outcome' = "skipped"
    /\ phase' = "idle"
    /\ UNCHANGED <<size, gen, rewrites, off, fgen, seen, sized, fails, restarts>>

\* A changed file is read to its end; a rewrite is found and read from its start.
Read ==
    /\ phase = "sized" /\ sized # Unsized /\ ~Unchanged
    /\ off' = size
    /\ fgen' = gen
    /\ seen' = IF Break = "SeenSized" THEN sized ELSE size
    /\ outcome' = "read"
    /\ phase' = "idle"
    /\ UNCHANGED <<size, gen, rewrites, sized, fails, restarts>>

\* A read that fails leaves the fold, and the size seen, as they were.
ReadFails ==
    /\ phase = "sized" /\ sized # Unsized /\ ~Unchanged
    /\ fails < Fails
    /\ fails' = fails + 1
    /\ seen' = IF Break = "SeenOnFailure" THEN sized ELSE seen
    /\ outcome' = "failed"
    /\ phase' = "idle"
    /\ UNCHANGED <<size, gen, rewrites, off, fgen, sized, restarts>>

\* The reader restarts, ending its pass: it compares with the stored fold's offset.
Restart ==
    /\ restarts < Restarts
    /\ restarts' = restarts + 1
    /\ seen' = off
    /\ phase' = "idle"
    /\ outcome' = "none"
    /\ UNCHANGED <<size, gen, rewrites, off, fgen, sized, fails>>

Pass == Size \/ NotSized \/ Skip \/ Read \/ ReadFails

Next == Append \/ Rewrite \/ Pass \/ Restart

\* The reader passes again and again (its timer).
Spec == Init /\ [][Next]_vars /\ WF_vars(Pass)

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ size \in Sizes /\ off \in Sizes /\ seen \in Sizes
    /\ sized \in Sizes \cup {Unsized}
    /\ gen \in 0..Rewrites /\ fgen \in 0..Rewrites /\ rewrites \in 0..Rewrites
    /\ phase \in {"idle", "sized"}
    /\ outcome \in {"none", "skipped", "read", "failed"}
    /\ fails \in 0..Fails /\ restarts \in 0..Restarts

\* A file that could not be sized is never passed over unnamed.
NoSilentSkip == phase = "idle" /\ outcome = "skipped" => sized # Unsized

\* In the design the gate compares with the fold's offset, kept nowhere else.
SeenIsOffset == seen = off

\* A file is read only when its size differs from the size seen at its last read.
OnlyChangedRead == [][Read => sized # seen]_vars

\* The gate's stated blind spot: a rewritten file at the size last seen.
Blind == fgen # gen /\ size = seen

\* Once the file stops changing, the fold reads all of it, unless it is blind.
CatchesUp == <>[]((off = size /\ fgen = gen) \/ Blind)

=============================================================================
