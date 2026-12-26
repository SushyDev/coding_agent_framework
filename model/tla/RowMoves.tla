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
(* A settle asks each part once for all the rows it walks (F-927). It      *)
(* asked them row by row, so its length was the rows times the wait        *)
(* in each part's queue. The pass reads every picked row's reply           *)
(* (`PassReplies`), then the session files (`PassFiles`), then `Mailbox`   *)
(* (`PassMail`). The order is a rule. The look has read the files too,     *)
(* but before the reply: an end it saw may be of the turn before, and      *)
(* would close a reply of a turn that still runs. So the sign only picks   *)
(* the row, and the pass reads the files again (NoOlderEnd). A part        *)
(* that does not answer the pass (`PassCut`) leaves every picked row owed: *)
(* in the code, every one whose step needs that part.                      *)
(*                                                                         *)
(* A pass is older than the step that uses it. A step may decide by it     *)
(* that nothing is to be done: a later write has its own cue. An act       *)
(* reads again what it stands on (`StepAct`):                              *)
(*   "report" a reply whose turn the session file reads ended. The         *)
(*            turn may have gone on between the pass's two reads. The      *)
(*            transcript is read once more, and one that moved means       *)
(*            no act (NoInterim).                                          *)
(*   "gone"   a report, a failure or a resume of a process that ended. The *)
(*            agent's row is read at the step, after the pass, so the      *)
(*            process may have written its last words between them. The    *)
(*            same read, after the agent's row, finds them (NoLostWords).  *)
(*   "end"    the delegate's own end. Its file and `Mailbox` are read      *)
(*            again, so a turn begun or a row stored since the pass        *)
(*            holds the end (EndFresh).                                    *)
(*   "owed"   a report still to be handed over. It stands on the row       *)
(*            alone, which each step reads itself, never as the look read  *)
(*            it: an answer served between two rows may have moved it      *)
(*            (RowAtStep).                                                 *)
(* Two more acts have their rule elsewhere: a stall or idle notice in      *)
(* `Watchdog.tla` (Break "FirstRead"), and a seat, read again after        *)
(* its gate closed, in `Delegate.tla` (Break "NoClosing").                 *)
(*                                                                         *)
(* Models CodingAgentFramework.Delegates: merged/1 (Take), settle/1's      *)
(* reads of the signs (Look, LookCut) and of the rows it walks             *)
(* (share/4: PassReplies, PassFiles, PassMail, PassCut), walk_row/3 and    *)
(* the idle pass (StepRead, StepEnd, StepCut), acted/4, unmoved?/2 and     *)
(* own_end_step/4 (StepAct), `Skip.steps` (Halt), `Skip.tick` (Skipped)    *)
(* and init/1 (Restart); and any writer of Sessions, Transcripts, Stream,  *)
(* Intake, Registry or Mailbox (Write).                                    *)
(*                                                                         *)
(* Left abstract: which act a step decides on; which part answered late;   *)
(* rows with a call of `Sessions` under way, which every settle still      *)
(* walks; the timer's length; the merge of cues (`CueMerge.tla`).          *)
(*                                                                         *)
(* Breaks of Covered: "NoRow", "NoPlace", "NoHook", "NoFile", "NoMail"     *)
(* (that sign left out), "NoTopic" (the session file's topic is not        *)
(* read, as before F-877), "SignAfter" (the sign is read after the         *)
(* step), "CutForgets" (a cut step counts as whole), "PassForgets"         *)
(* (so do the rows of a pass not answered), "LookAll" (every row's sign    *)
(* is kept at the look, so one behind a halt is lost), "SkipForgets"       *)
(* (a skipped settle drops the mail cue it took), "RestartTrusts"          *)
(* (a restart takes the facts as it finds them) and "UnreadSame"           *)
(* (a sign not answered arms no timer). Of NoOlderEnd: "FileFromLook"      *)
(* (the pass takes the files as the look read them) and "ReplyNow"         *)
(* (a step reads the reply after the files). Of NoInterim: "TrustReply",   *)
(* and of NoLostWords: "TrustGone" (the act does not read the transcript   *)
(* again). Of EndFresh: "EndFromPass". Of RowAtStep: "RowFromLook". Of     *)
(* Drains: "NoTime" (a time that is due does not make its row move).       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Rows,
    MaxWrites,   \* the writes in all
    MaxFails,    \* the cuts, halts, unanswered reads and skipped settles in all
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
    phase,    \* "idle", "taken", "replies", "files" or "mailbox" (what the pass reads
              \* next), "walk", "step" (the agent's row is read) or "acted"
    mail,     \* the settle took a cue of "mail"
    sign,     \* the signs the settle read before its first step
    pick,     \* the rows it has still to walk
    pass,     \* what the pass read of each picked row
    cur,      \* the row whose step runs
    got,      \* the facts that step read
    act,      \* what that step did: "none" or one of Acts
    base,     \* ghost: each row's session file's version when the pass read its reply
    then,     \* ghost: each row's transcript's version when the pass read its file
    at,       \* ghost: the facts as they were when that step read the agent's row
    writes, fails, times, restarts

read == <<pass, base, then>>
step == <<cur, got, act, at>>
walk == <<phase, mail, sign, pick, read, step>>
vars == <<ver, acted, looked, owed, due, queue, timer, walk, writes, fails, times, restarts>>
counts == <<writes, fails, times, restarts>>

Zero == [f \in Facts |-> 0]
NoSigns == [r \in Rows |-> Zero]
NoCur == CHOOSE r \in Rows : TRUE   \* `cur` while no step runs
None == [r \in Rows |-> 0]
Acts == {"report", "gone", "end", "owed"}

NoRead == pass' = NoSigns /\ base' = None /\ then' = None
NoStep == cur' = NoCur /\ got' = Zero /\ act' = "none" /\ at' = Zero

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
    /\ pass = NoSigns
    /\ base = None
    /\ then = None
    /\ cur = NoCur
    /\ got = Zero
    /\ act = "none"
    /\ at = Zero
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
    /\ UNCHANGED <<ver, acted, looked, owed, due, sign, pick, read, step, counts>>

Mailed == IF mail THEN AskedMail ELSE {}

\* It reads every row's signs and picks the rows that moved. A row a cue named stays owed until
\* its step is whole.
Looks(signs) ==
    /\ phase = "taken"
    /\ sign' = signs
    /\ owed' = owed \cup Mailed
    /\ pick' = {r \in Rows :
                  \/ r \in owed'
                  \/ due[r] = "passed" /\ Break # "NoTime"
                  \/ \E f \in Signs : signs[r][f] # looked[r][f]}
    /\ looked' = IF Break = "LookAll" THEN signs ELSE looked
    /\ phase' = IF pick' = {} THEN "walk" ELSE "replies"
    /\ mail' = FALSE
    /\ UNCHANGED <<ver, acted, due, queue, read, step, writes, times, restarts>>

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
    /\ UNCHANGED <<ver, acted, looked, due, queue, sign, pick, read, step, writes, times,
                   restarts>>

\* One call of each part for every picked row. `from` is where its facts are read.
Reads(f, from) ==
    pass' = [r \in Rows |-> IF r \in pick THEN [pass[r] EXCEPT ![f] = from[r][f]] ELSE pass[r]]

PassReplies ==
    /\ phase = "replies"
    /\ phase' = "files"
    /\ Reads("place", ver)
    /\ base' = [r \in Rows |-> IF r \in pick THEN ver[r]["file"] ELSE 0]
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, sign, pick, then, step,
                   counts>>

PassFiles ==
    /\ phase = "files"
    /\ phase' = "mailbox"
    /\ Reads("file", IF Break = "FileFromLook" THEN sign ELSE ver)
    /\ then' = [r \in Rows |-> IF r \in pick THEN ver[r]["place"] ELSE 0]
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, sign, pick, base, step,
                   counts>>

PassMail ==
    /\ phase = "mailbox"
    /\ phase' = "walk"
    /\ Reads("mail", ver)
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, sign, pick, base, then, step,
                   counts>>

\* A part does not answer the pass: no picked row is decided on, and each stays owed.
PassCut ==
    /\ phase \in {"replies", "files", "mailbox"}
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ phase' = "walk"
    /\ pick' = {}
    /\ timer' = TRUE
    /\ IF Break = "PassForgets"
         THEN /\ owed' = owed \ pick
              /\ looked' = [r \in Rows |-> IF r \in pick THEN sign[r] ELSE looked[r]]
         ELSE /\ owed' = owed \cup pick
              /\ UNCHANGED looked
    /\ NoRead
    /\ UNCHANGED <<ver, acted, due, queue, mail, sign, step, writes, times, restarts>>

\* The step reads the row and its agent's, and the hooks. The rest it has from the pass. It reads
\* the text of a transcript that moved, but only to the place the pass read. "ReplyNow" reads it
\* to its end, so its reply is from after the read of the files.
StepRead(r) ==
    /\ phase = "walk"
    /\ r \in pick
    /\ phase' = "step"
    /\ cur' = r
    /\ got' = [pass[r] EXCEPT
                 !["row"] = IF Break = "RowFromLook" THEN sign[r]["row"] ELSE ver[r]["row"],
                 !["hook"] = ver[r]["hook"],
                 !["place"] = IF Break = "ReplyNow" THEN ver[r]["place"] ELSE @]
    /\ base' = IF Break = "ReplyNow" THEN [base EXCEPT ![r] = ver[r]["file"]] ELSE base
    /\ at' = ver[r]
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, sign, pick, pass, then, act,
                   counts>>

\* The transcript read again shows the reply the pass read.
Confirmed == ver[cur]["place"] = got["place"]

\* What the step may do: nothing, or an act on what it read, with what that act reads again.
StepAct(a) ==
    /\ phase = "step"
    /\ phase' = "acted"
    /\ a = "report" => Asks(got) /\ (Confirmed \/ Break = "TrustReply")
    /\ a = "gone" => Confirmed \/ Break = "TrustGone"
    /\ act' = a
    /\ got' = IF a = "end" /\ Break # "EndFromPass"
                THEN [got EXCEPT !["file"] = ver[cur]["file"], !["mail"] = ver[cur]["mail"]]
                ELSE got
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, sign, pick, read, cur, at,
                   counts>>

\* The step is whole. It may keep a time.
StepEnd ==
    /\ phase = "acted"
    /\ phase' = "walk"
    /\ pick' = pick \ {cur}
    /\ acted' = [acted EXCEPT ![cur] = got]
    /\ looked' = [looked EXCEPT ![cur] = IF Break = "SignAfter" THEN ver[cur] ELSE sign[cur]]
    /\ owed' = owed \ {cur}
    /\ \E d \in {"none", "kept"} : due' = [due EXCEPT ![cur] = d]
    /\ NoStep
    /\ UNCHANGED <<ver, queue, timer, mail, sign, read, counts>>

\* A read ran out, or a call was not answered: nothing is kept, and the row stays owed.
StepCut ==
    /\ phase \in {"step", "acted"}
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
    /\ NoStep
    /\ UNCHANGED <<ver, acted, due, queue, mail, sign, read, writes, times, restarts>>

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
    /\ NoRead
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, mail, step, writes, times, restarts>>

End ==
    /\ phase = "walk"
    /\ pick = {}
    /\ phase' = "idle"
    /\ sign' = NoSigns
    /\ NoRead
    /\ UNCHANGED <<ver, acted, looked, owed, due, queue, timer, mail, pick, step, counts>>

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
    /\ NoRead
    /\ NoStep
    /\ UNCHANGED <<ver, acted, writes, fails, times>>

Next ==
    \/ \E r \in Rows : (\E f \in Facts : Write(r, f)) \/ Pass(r) \/ StepRead(r)
    \/ (\E f \in {"place", "file"} : LookCut(f))
    \/ (\E a \in Acts \cup {"none"} : StepAct(a))
    \/ Take \/ Look \/ Skipped \/ PassReplies \/ PassFiles \/ PassMail \/ PassCut
    \/ StepEnd \/ StepCut \/ Halt \/ End \/ Restart

\* The settle goes on; writes, failures, times and restarts are the environment's.
Settle ==
    \/ Take \/ Look \/ PassReplies \/ PassFiles \/ PassMail
    \/ (\E r \in Rows : StepRead(r)) \/ (\E a \in Acts \cup {"none"} : StepAct(a))
    \/ StepEnd \/ End
Spec == Init /\ [][Next]_vars /\ WF_vars(Settle)

-----------------------------------------------------------------------------

TypeOK ==
    /\ \A r \in Rows, f \in Facts :
         /\ ver[r][f] \in 0..MaxWrites
         /\ acted[r][f] <= ver[r][f]
         /\ looked[r][f] <= ver[r][f]
         /\ pass[r][f] <= ver[r][f]
         /\ got[f] <= ver[cur][f]
    /\ act \in Acts \cup {"none"}
    /\ owed \subseteq Rows /\ pick \subseteq Rows /\ cur \in Rows
    /\ queue \subseteq Topics
    /\ timer \in BOOLEAN /\ mail \in BOOLEAN
    /\ phase \in {"idle", "taken", "replies", "files", "mailbox", "walk", "step", "acted"}
    /\ \A r \in Rows : due[r] \in {"none", "kept", "passed"}

\* A fact its last whole step did not read. `Mailbox`'s is one only of a row that asked.
Unseen(r) ==
    \/ \E f \in Compared : acted[r][f] # ver[r][f]
    \/ Asks(acted[r]) /\ acted[r]["mail"] # ver[r]["mail"]

\* A step decides on a session file no older than the reply it read.
NoOlderEnd == phase \in {"step", "acted"} => got["file"] >= base[cur]

\* A reported reply is the last one written before the read that found its turn ended.
NoInterim == phase = "acted" /\ act = "report" => got["place"] >= then[cur]

\* An act on a process that ended has read all it wrote.
NoLostWords == phase = "acted" /\ act = "gone" => got["place"] >= at["place"]

\* A delegate is ended on its session file and `Mailbox` as they are at the step.
EndFresh ==
    phase = "acted" /\ act = "end" => got["file"] >= at["file"] /\ got["mail"] >= at["mail"]

\* A step decides on the rows as they are at the step.
RowAtStep == phase \in {"step", "acted"} => got["row"] >= at["row"]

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
