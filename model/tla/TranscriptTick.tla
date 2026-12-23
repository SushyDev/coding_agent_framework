---------------------------- MODULE TranscriptTick ----------------------------
(***************************************************************************)
(* Which sessions a timed pass of the transcripts reader sizes (F-845).    *)
(* Before, every pass sized every known session, so an ended one was      *)
(* sized for ever and each pass grew with the sessions ever read. Now a   *)
(* pass sizes the sessions the app's live list names, and each one that   *)
(* left that list until one whole read made after it left found it        *)
(* unchanged (`settling`). A session neither live nor settling is quiet:   *)
(* only a read by name sizes it, and that read sizes the file now, as     *)
(* F-758's kept turns rest on. A read by name that makes a session known  *)
(* or finds it changed settles it, unless it is live, so a pass reads it  *)
(* once more after its last line (Break "NamedQuiet"). One that finds a   *)
(* known session unchanged leaves the sets, so repeated reads by name add *)
(* no work. One session stands for each: sessions are sized and read     *)
(* independently.                                                         *)
(*                                                                         *)
(* The app: a session runs (Claude Code appends while it runs) and stops,  *)
(* and runs again on a resume. The live list (`live:`) names a session    *)
(* while its agent's row is not free. The row is not free from before its  *)
(* process writes until after the process is gone, so the list names a    *)
(* session for as long as it can append (Break "UnlistEarly" shows that    *)
(* the design rests on this). A pass reads the list at its start; the     *)
(* list can be refused, and a refusal changes neither the live set nor     *)
(* the settling one. A pass ends a settling only when its own read of the *)
(* list was answered (Break "SettleUnheard"): while the list keeps        *)
(* failing, every settling session goes on being sized. The reader can    *)
(* restart: its first pass then sizes every session it knows, as if each  *)
(* had just left.                                                          *)
(*                                                                         *)
(* The one gap is stated, not hidden: the list is read once a pass, so a  *)
(* run that starts and stops between two reads of it is never named, and  *)
(* a quiet session's lines of that run wait for a read by name, its next  *)
(* run or the reader's next restart. The fold keeps its offset, so they   *)
(* are late, never lost. The design assumes each run is named by one       *)
(* answered read of the list (`named`); Break "UnseenRun" shows the gap.  *)
(* The same holds for a session the list named once that the reader       *)
(* restarted before it ever read: a restart settles only the known ones.  *)
(*                                                                         *)
(* A file can be removed once its session stops. A whole sizing that      *)
(* finds no file ends the settling of a session off the list, as an       *)
(* unchanged one does; a failed sizing does not. Else a gone file, never  *)
(* found unchanged, would settle for ever (Break "GoneSettles"). A session *)
(* whose file is gone is not resumed here: a resume that writes the file  *)
(* again from its start is a rewrite, which TranscriptPass.tla covers.    *)
(*                                                                         *)
(* Without `live:` (LiveFn FALSE) a pass sizes every known session, as     *)
(* before: the reader cannot tell which ones can still change.            *)
(*                                                                         *)
(* Left abstract: the sizing and its gate (TranscriptPass.tla: a sized    *)
(* session is read only if it changed, and a read goes on to the file's   *)
(* end at that moment); rewrites; subagents' files; a session's first     *)
(* read and a file not there yet. A read by name runs between passes, in  *)
(* the reader's one process.                                               *)
(*                                                                         *)
(* Models CodingAgentFramework.Transcripts: its timer pass (`read_now`     *)
(* with `:known`, `live/1`) and read/3 of named sessions; and the list of *)
(* CodingAgentFramework.Sessions.Agents.live_sessions/2.                   *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_TranscriptTick_<value>.cfg that TLC must fail.             *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxSize,   \* the file's largest size, in lines
    Runs,      \* the most runs of the session (a start, then resumes)
    Fails,     \* the most failed list reads, sizings and reads together
    Restarts,  \* the most restarts of the reader
    LiveFn,    \* whether the app hands the reader a live list
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "LeaveNoSettle",   \* a session that leaves the list is quiet at once
    "SizeBeforeLive",  \* a pass sizes before it reads the list
    "QuietOnUnsized",  \* a sizing that failed counts as a whole read
    "RestartForgets",  \* a restart's first pass sizes the live sessions alone
    "UnlistEarly",     \* the list drops a session whose process still appends
    "UnseenRun",       \* a run can start and stop between two reads of the list
    "GoneSettles",     \* a sizing that finds no file keeps the session settling
    "NamedQuiet",      \* a read by name that makes it known or finds it changed settles nothing
    "SettleUnheard"    \* a pass whose read of the list was refused ends a settling
}

ASSUME Break \in Breaks /\ LiveFn \in BOOLEAN

Unsized == -1   \* the sizing failed
Out == -2       \* the session was not in this pass
Gone == -3      \* the sizing found no file

VARIABLES
    running,   \* the session's process runs, and may append
    listed,    \* the live list would name it now
    named,     \* an answered read of the list named it during this run
    size,      \* the file's size
    gone,      \* the file was removed
    runs,      \* the runs so far
    known,     \* the reader has a fold of it
    off,       \* the fold's offset
    live,      \* the last answered list named it
    settling,  \* it left the list, and no whole read since found it unchanged
    phase,     \* the pass: "idle", "asked", "presized" (Break), "sized"
    sized,     \* this pass's size of it, Unsized, or Out
    fails,     \* the failures so far
    restarts,  \* the restarts so far
    heard      \* this pass's read of the list was answered

vars == <<running, listed, named, size, gone, runs, known, off, live, settling, phase, sized,
          fails, restarts, heard>>

\* The sessions a pass sizes.
Ticked == IF LiveFn THEN live \/ settling ELSE known

\* A session only a read by name sizes.
Quiet == known /\ ~Ticked

AskFirst == Break # "SizeBeforeLive"

\* A whole read in this pass ends the settling of a session off the list only when the
\* pass's own read of the list was answered: after a refusal it may be live again.
Ends == ~live /\ (heard \/ Break = "SettleUnheard" \/ ~LiveFn)

-----------------------------------------------------------------------------

Init ==
    /\ running = FALSE /\ listed = FALSE /\ named = FALSE
    /\ size = 0 /\ gone = FALSE /\ runs = 0
    /\ known = FALSE /\ off = 0 /\ live = FALSE /\ settling = FALSE
    /\ phase = "idle" /\ sized = Out /\ fails = 0 /\ restarts = 0 /\ heard = FALSE

(* The app *)

\* A start or a resume: its row is not free before its process writes.
Start ==
    /\ runs < Runs /\ ~running /\ ~gone
    /\ running' = TRUE /\ listed' = TRUE /\ named' = FALSE
    /\ runs' = runs + 1
    /\ UNCHANGED <<size, gone, known, off, live, settling, phase, sized, fails, restarts, heard>>

Append ==
    /\ running /\ size < MaxSize
    /\ size' = size + 1
    /\ UNCHANGED <<running, listed, named, gone, runs, known, off, live, settling, phase,
                   sized, fails, restarts, heard>>

Stop ==
    /\ running
    /\ running' = FALSE
    /\ UNCHANGED <<listed, named, size, gone, runs, known, off, live, settling, phase,
                   sized, fails, restarts, heard>>

\* The row goes free once the process is gone, and after a read of the list named it.
Unlist ==
    /\ listed
    /\ ~running \/ Break = "UnlistEarly"
    /\ named \/ Break = "UnseenRun" \/ ~LiveFn
    /\ listed' = FALSE
    /\ UNCHANGED <<running, named, size, gone, runs, known, off, live, settling, phase,
                   sized, fails, restarts, heard>>

\* The file of a session that does not run is removed.
Remove ==
    /\ ~running /\ ~gone
    /\ gone' = TRUE
    /\ UNCHANGED <<running, listed, named, size, runs, known, off, live, settling, phase,
                   sized, fails, restarts, heard>>

(* The reader's pass *)

\* The pass reads the list. A session that left it settles; a refusal moves nothing.
Ask ==
    /\ LiveFn
    /\ phase = IF AskFirst THEN "idle" ELSE "presized"
    /\ \/ /\ live' = listed
          /\ settling' = IF live /\ ~listed /\ Break # "LeaveNoSettle" THEN TRUE ELSE settling
          /\ named' = (named \/ listed)
          /\ heard' = TRUE
          /\ UNCHANGED fails
       \/ /\ fails < Fails /\ fails' = fails + 1
          /\ heard' = FALSE
          /\ UNCHANGED <<live, settling, named>>
    /\ phase' = IF AskFirst THEN "asked" ELSE "sized"
    /\ UNCHANGED <<running, listed, size, gone, runs, known, off, sized, restarts>>

\* The pass sizes the sessions it covers: a size, no file, or a failed command.
Size ==
    /\ phase = IF LiveFn /\ AskFirst THEN "asked" ELSE "idle"
    /\ \/ ~Ticked /\ sized' = Out /\ UNCHANGED fails
       \/ Ticked /\ sized' = (IF gone THEN Gone ELSE size) /\ UNCHANGED fails
       \/ Ticked /\ fails < Fails /\ sized' = Unsized /\ fails' = fails + 1
    /\ phase' = IF LiveFn /\ ~AskFirst THEN "presized" ELSE "sized"
    /\ UNCHANGED <<running, listed, named, size, gone, runs, known, off, live, settling,
                   restarts, heard>>

\* Unchanged, or no file: a session off the list is quiet. Changed: it is read to the
\* file's end now, which finds nothing more once the file is gone.
Decide ==
    /\ phase = "sized"
    /\ \/ /\ sized = Out
          /\ UNCHANGED <<known, off, settling, fails>>
       \/ /\ sized = Unsized
          /\ settling' = IF Break = "QuietOnUnsized" /\ ~live THEN FALSE ELSE settling
          /\ UNCHANGED <<known, off, fails>>
       \/ /\ sized = Gone
          /\ settling' = IF Ends /\ Break # "GoneSettles" THEN FALSE ELSE settling
          /\ UNCHANGED <<known, off, fails>>
       \/ /\ sized = off
          /\ settling' = IF Ends THEN FALSE ELSE settling
          /\ UNCHANGED <<known, off, fails>>
       \/ /\ sized \notin {Out, Unsized, Gone, off}
          /\ \/ off' = (IF gone THEN off ELSE size) /\ known' = TRUE /\ UNCHANGED fails
             \/ fails < Fails /\ fails' = fails + 1 /\ UNCHANGED <<known, off>>
          /\ UNCHANGED settling
    /\ phase' = "idle" /\ sized' = Out
    /\ UNCHANGED <<running, listed, named, size, gone, runs, live, restarts, heard>>

\* A read by name (read/3) sizes the file now and reads what changed. One that makes the
\* session known or finds it changed settles it, unless it is live, so a pass reads it once
\* more after its last line. One that finds a known session unchanged leaves the sets.
ByName ==
    /\ phase = "idle" /\ ~gone
    /\ \/ /\ off' = size /\ known' = TRUE /\ UNCHANGED fails
          /\ settling' = IF (~known \/ off # size) /\ ~live /\ Break # "NamedQuiet"
                         THEN TRUE ELSE settling
       \/ fails < Fails /\ fails' = fails + 1 /\ UNCHANGED <<known, off, settling>>
    /\ UNCHANGED <<running, listed, named, size, gone, runs, live, phase, sized, restarts,
                   heard>>

\* The reader restarts, ending its pass: every known session settles.
Restart ==
    /\ restarts < Restarts
    /\ restarts' = restarts + 1
    /\ live' = FALSE
    /\ settling' = (known /\ Break # "RestartForgets")
    /\ phase' = "idle" /\ sized' = Out /\ heard' = FALSE
    /\ UNCHANGED <<running, listed, named, size, gone, runs, known, off, fails>>

Pass == Ask \/ Size \/ Decide

Next == Start \/ Append \/ Stop \/ Unlist \/ Remove \/ Pass \/ ByName \/ Restart

\* The reader passes again and again (its timer).
Spec == Init /\ [][Next]_vars /\ WF_vars(Pass)

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ running \in BOOLEAN /\ listed \in BOOLEAN /\ named \in BOOLEAN
    /\ size \in 0..MaxSize /\ gone \in BOOLEAN /\ off \in 0..MaxSize /\ runs \in 0..Runs
    /\ known \in BOOLEAN /\ live \in BOOLEAN /\ settling \in BOOLEAN
    /\ phase \in {"idle", "asked", "presized", "sized"}
    /\ sized \in 0..MaxSize \cup {Unsized, Out, Gone}
    /\ fails \in 0..Fails /\ restarts \in 0..Restarts /\ heard \in BOOLEAN

\* A quiet session off the list has had all of its file read, while there is one.
QuietCaughtUp == Quiet /\ ~listed /\ ~gone => off = size

\* Once the session stops changing, every known one is read to its end, unless it is gone.
CatchesUp == <>[](known /\ ~gone => off = size)

\* An ended session off the list is at last sized by no pass: the pass's cost.
Settles == LiveFn => <>[](~running /\ ~listed => ~Ticked)

=============================================================================
