------------------------------ MODULE RowMoves ------------------------------
(***************************************************************************)
(* A settle that walks only the rows that moved (F-877). Each delegate    *)
(* row's step decides on facts other parts write. A settle walked every   *)
(* row that may move at every cue, with its calls of those parts, so its  *)
(* cost followed the number of live rows. Now a row is walked when a sign *)
(* says one of its facts moved. A fact whose sign is missed is a report   *)
(* never delivered, so each sign has a Break that leaves it out.          *)
(*                                                                         *)
(* The facts of a row, and the sign of each:                              *)
(*   "row"    its own row and its agent's: both are read for every row at *)
(*            the settle's start, as before, and compared;                *)
(*   "place"  its transcript's place (offset and rewrites), or a headless *)
(*            one's `Stream` offset: compared;                            *)
(*   "hook"   its session's newest hook event and held permission         *)
(*            requests, from `Intake`'s table: compared;                  *)
(*   "file"   its session file as `Registry` read it: compared;           *)
(*   "mail"   what `Mailbox` answers of it: a cue of the topic, for each  *)
(*            row whose last whole step asked `Mailbox`. A row that did   *)
(*            not ask has no such fact; what makes it ask (here, a turn   *)
(*            that ended in its session file) is a sign of its own.       *)
(* A write of each fact cues its topic, and `Delegates` reads them all.   *)
(* A time a row keeps is brought by the one wake (`OneWake.tla`).         *)
(*                                                                         *)
(* The signs are read once, before the first step, and a whole step keeps *)
(* the sign read then, never one read after it: a write between the two   *)
(* then differs from what is kept, and the row is walked again. A step    *)
(* cut, unread or untold keeps nothing and leaves the row `owed`. A busy  *)
(* store that halts the walk leaves the rows behind it as they were.      *)
(*                                                                         *)
(* A part may not answer when its sign is read (`LookCut`). That sign then *)
(* stands as it was kept, so it moves no row, and the timer brings another *)
(* look: the cue that told of the move is already taken.                   *)
(*                                                                         *)
(* A step reads the reply first (`StepRead`) and the session file after    *)
(* (`StepFile`), and `Mailbox` last. The look has read the file too, but   *)
(* before the reply: an end it saw may be of the turn before, and would    *)
(* close a reply of a turn that still runs. So the sign only picks the row,*)
(* and the step reads the file again (NoOlderEnd).                         *)
(*                                                                         *)
(* Models CodingAgentFramework.Delegates: merged/1 (Take), settle/1's     *)
(* reads (Look, LookCut), walk_row/2 and the idle pass (StepRead,         *)
(* StepFile, StepEnd, StepCut), `Skip.steps` (Halt), `Skip.tick` (Skipped) and init/1        *)
(* (Restart); and any writer of Sessions, Transcripts, Stream, Intake,    *)
(* Registry or Mailbox (Write).                                            *)
(*                                                                         *)
(* Left abstract: what a step decides; which part answered late; rows     *)
(* with a call of `Sessions` under way, which every settle still walks;   *)
(* the timer's length; the merge of cues (`CueMerge.tla`).                 *)
(*                                                                         *)
(* Breaks of Covered: "NoRow", "NoPlace", "NoHook", "NoFile", "NoMail"    *)
(* (that sign left out), "NoTopic" (the session file's topic is not read, *)
(* as before F-877), "SignAfter" (the sign is read after the step),       *)
(* "CutForgets" (a cut step counts as whole), "LookAll" (every row's sign *)
(* is kept at the look, so one behind a halt is lost), "SkipForgets" (a   *)
(* skipped settle drops the mail cue it took) and "RestartTrusts" (a      *)
(* restart takes the facts as it finds them) and "UnreadSame" (a sign not *)
(* answered arms no timer). Break of NoOlderEnd: "FileFromLook" (the step *)
(* takes the file as the look read it). Break of Drains:                  *)
(* "NoTime" (a time that is due does not make its row move).              *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Rows,
    MaxWrites,   \* the writes in all
    MaxFails,    \* the cuts, halts and skipped settles in all
    MaxTimes,    \* the times that pass in all
    MaxRestarts,
    Break        \* "none", or the bug checked

Compared == {"row", "place", "hook", "file"}
Facts == Compared \cup {"mail"}

\* The facts whose sign a settle compares.
Signs ==
    Compared \ (CASE Break = "NoRow" -> {"row"}
                  [] Break = "NoPlace" -> {"place"}
                  [] Break = "NoHook" -> {"hook"}
                  [] Break = "NoFile" -> {"file"}
                  [] OTHER -> {})

Topics == Facts \ (IF Break = "NoTopic" THEN {"file"} ELSE {})

VARIABLES
    ver,      \* each row's facts, as counts of their writes
    acted,    \* the facts the last whole step of each row read
    looked,   \* the signs kept of each row's last whole step
    owed,     \* the rows whose step is owed whatever their signs say
    due,      \* each row's time: "none", "kept", or "passed"
    queue,    \* the topics with a cue queued
    timer,    \* a bounded timer is armed: it brings one settle
    phase,    \* "idle", "taken", "walk", "step" (the reply is read) or "file" (all is)
    mail,     \* the settle took a cue of "mail"
    sign,     \* the signs the settle read before its first step
    pick,     \* the rows it has still to walk
    cur,      \* the row whose step runs
    got,      \* the facts that step read
    base,     \* ghost: the session file's version when that step read the reply
    writes, fails, times, restarts

vars == <<ver, acted, looked, owed, due, queue, timer, phase, mail, sign, pick, cur, got, base,
          writes, fails, times, restarts>>
walk == <<phase, mail, sign, pick, cur, got, base>>
counts == <<writes, fails, times, restarts>>

Zero == [f \in Facts |-> 0]
NoSigns == [r \in Rows |-> Zero]
NoCur == CHOOSE r \in Rows : TRUE   \* `cur` while no step runs

-----------------------------------------------------------------------------

\* A step asks `Mailbox` only of a row whose turn its session file reads ended.
Asks(facts) == facts["file"] % 2 = 1
AskedMail == {r \in Rows : Asks(acted[r])}

Init ==
    /\ ver = [r \in Rows |-> Zero]
    /\ acted = [r \in Rows |-> Zero]
    /\ looked = [r \in Rows |-> Zero]
    /\ owed = Rows
    /\ due = [r \in Rows |-> "none"]
    /\ queue = {}
    /\ timer = TRUE
    /\ phase = "idle"
    /\ mail = FALSE
    /\ sign = NoSigns
    /\ pick = {}
    /\ cur = NoCur
    /\ got = Zero
    /\ base = 0
    /\ writes = 0
    /\ fails = 0
    /\ times = 0
    /\ restarts = 0

\* Another part writes a fact of a row, then cues its topic.
Write(r, f) ==
    /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ ver' = [ver EXCEPT ![r][f] = @ + 1]
    /\ queue' = queue \cup ({f} \cap Topics)
    /\ UNCHANGED <<acted, looked, owed, due, timer, walk, fails, times, restarts>>

\* A time a row keeps passes.
Pass(r) ==
    /\ due[r] = "kept"
    /\ times < MaxTimes
    /\ times' = times + 1
    /\ due' = [due EXCEPT ![r] = "passed"]
    /\ UNCHANGED <<ver, acted, looked, owed, queue, timer, walk, writes, fails, restarts>>

\* A settle starts on a cue, its timer or a time that passed, and takes every cue queued.
Take ==
    /\ phase = "idle"
    /\ queue # {} \/ timer \/ \E r \in Rows : due[r] = "passed"
    /\ phase' = "taken"
    /\ mail' = ("mail" \in queue /\ Break # "NoMail")
    /\ queue' = {}
    /\ timer' = FALSE
    /\ UNCHANGED <<ver, acted, looked, owed, due, sign, pick, cur, got, base, counts>>

Mailed == IF mail THEN AskedMail ELSE {}

\* It reads every row's signs and picks the rows that moved. A row a cue named stays owed until
\* its step is whole.
Looks(signs) ==
    /\ phase = "taken"
    /\ phase' = "walk"
    /\ sign' = signs
    /\ owed' = owed \cup Mailed
    /\ pick' = {r \in Rows :
                  \/ r \in owed'
                  \/ due[r] = "passed" /\ Break # "NoTime"
                  \/ \E f \in Signs : signs[r][f] # looked[r][f]}
    /\ looked' = IF Break = "LookAll" THEN signs ELSE looked
    /\ mail' = FALSE
    /\ UNCHANGED <<ver, acted, due, queue, cur, got, base, writes, times, restarts>>

Look == Looks(ver) /\ UNCHANGED <<timer, fails>>

\* The part that holds the sign `f` does not answer: each row's stands as it was kept.
LookCut(f) ==
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ Looks([r \in Rows |-> [ver[r] EXCEPT ![f] = looked[r][f]]])
    /\ timer' = (Break # "UnreadSame")

\* The store is busy before the first step: the settle is skipped, and its timer brings another.
Skipped ==
    /\ phase = "taken"
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ phase' = "idle"
    /\ timer' = TRUE
    /\ owed' = IF Break = "SkipForgets" THEN owed ELSE owed \cup Mailed
    /\ mail' = FALSE
    /\ UNCHANGED <<ver, acted, looked, due, queue, sign, pick, cur, got, base, writes, times,
                   restarts>>

\* The step reads the reply, and all else but the session file and `Mailbox`.
StepRead(r) ==
    /\ phase = "walk"
    /\ r \in pick
    /\ phase' = "step"
    /\ cur' = r
    /\ got' = [ver[r] EXCEPT !["file"] = 0, !["mail"] = 0]
    /\ base' = ver[r]["file"]
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, sign, pick, counts>>

\* Then the session file, and `Mailbox` after it.
StepFile ==
    /\ phase = "step"
    /\ phase' = "file"
    /\ got' = [got EXCEPT
                 !["file"] = IF Break = "FileFromLook" THEN sign[cur]["file"] ELSE ver[cur]["file"],
                 !["mail"] = ver[cur]["mail"]]
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, sign, pick, cur, base,
                   counts>>

\* The step is whole. It may keep a time.
StepEnd ==
    /\ phase = "file"
    /\ phase' = "walk"
    /\ pick' = pick \ {cur}
    /\ acted' = [acted EXCEPT ![cur] = got]
    /\ looked' = [looked EXCEPT ![cur] = IF Break = "SignAfter" THEN ver[cur] ELSE sign[cur]]
    /\ owed' = owed \ {cur}
    /\ \E d \in {"none", "kept"} : due' = [due EXCEPT ![cur] = d]
    /\ cur' = NoCur
    /\ got' = Zero
    /\ base' = 0
    /\ UNCHANGED <<ver, queue, timer, mail, sign, counts>>

\* A read ran out, or a call was not answered: nothing is kept, and the row stays owed.
StepCut ==
    /\ phase \in {"step", "file"}
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ phase' = "walk"
    /\ pick' = pick \ {cur}
    /\ timer' = TRUE
    /\ IF Break = "CutForgets"
         THEN /\ owed' = owed \ {cur}
              /\ looked' = [looked EXCEPT ![cur] = sign[cur]]
         ELSE /\ owed' = owed \cup {cur}
              /\ UNCHANGED looked
    /\ cur' = NoCur
    /\ got' = Zero
    /\ base' = 0
    /\ UNCHANGED <<ver, acted, due, queue, mail, sign, writes, times, restarts>>

\* A busy store halts the walk: the rows behind it are not walked, and the timer is armed.
Halt ==
    /\ phase = "walk"
    /\ pick # {}
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ phase' = "idle"
    /\ pick' = {}
    /\ sign' = NoSigns
    /\ timer' = TRUE
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, mail, cur, got, base, writes, times,
                   restarts>>

End ==
    /\ phase = "walk"
    /\ pick = {}
    /\ phase' = "idle"
    /\ sign' = NoSigns
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, pick, cur, got, base,
                   counts>>

\* A restart loses the process's memory and its mailbox. Every row is walked once.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ phase' = "idle"
    /\ queue' = {}
    /\ mail' = FALSE
    /\ pick' = {}
    /\ timer' = TRUE
    /\ due' = [r \in Rows |-> "none"]
    /\ owed' = IF Break = "RestartTrusts" THEN {} ELSE Rows
    /\ looked' = IF Break = "RestartTrusts" THEN ver ELSE [r \in Rows |-> Zero]
    /\ sign' = NoSigns
    /\ cur' = NoCur
    /\ got' = Zero
    /\ base' = 0
    /\ UNCHANGED <<ver, acted, writes, fails, times>>

Next ==
    \/ \E r \in Rows : (\E f \in Facts : Write(r, f)) \/ Pass(r) \/ StepRead(r)
    \/ (\E f \in {"place", "file"} : LookCut(f))
    \/ Take \/ Look \/ Skipped \/ StepFile \/ StepEnd \/ StepCut \/ Halt \/ End \/ Restart

\* The settle goes on; writes, failures, times and restarts are the environment's.
Settle == Take \/ Look \/ (\E r \in Rows : StepRead(r)) \/ StepFile \/ StepEnd \/ End
Spec == Init /\ [][Next]_vars /\ WF_vars(Settle)

-----------------------------------------------------------------------------

TypeOK ==
    /\ \A r \in Rows, f \in Facts :
         /\ ver[r][f] \in 0..MaxWrites
         /\ acted[r][f] <= ver[r][f]
         /\ looked[r][f] <= ver[r][f]
    /\ base \in 0..MaxWrites
    /\ owed \subseteq Rows /\ pick \subseteq Rows /\ cur \in Rows
    /\ queue \subseteq Topics
    /\ timer \in BOOLEAN /\ mail \in BOOLEAN
    /\ phase \in {"idle", "taken", "walk", "step", "file"}
    /\ \A r \in Rows : due[r] \in {"none", "kept", "passed"}

\* A fact its last whole step did not read. `Mailbox`'s is one only of a row that asked.
Unseen(r) ==
    \/ \E f \in Compared : acted[r][f] # ver[r][f]
    \/ Asks(acted[r]) /\ acted[r]["mail"] # ver[r]["mail"]

\* A step decides on a session file no older than the reply it read.
NoOlderEnd == phase = "file" => got["file"] >= base

\* Between settles, a row with an unseen fact has something that brings a settle.
Covered == phase = "idle" => \A r \in Rows : Unseen(r) => (queue # {} \/ timer)

\* Once the writes and failures stop, every fact was read by a whole step, no row is owed, no
\* time that passed is left, and no settle runs.
Drains ==
    <>[](/\ phase = "idle"
         /\ queue = {}
         /\ ~timer
         /\ owed = {}
         /\ \A r \in Rows : ~Unseen(r) /\ due[r] # "passed")

=============================================================================
