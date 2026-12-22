----------------------------- MODULE TrackerCue -----------------------------
(***************************************************************************)
(* A writer's rows as the Tracker's view shows them (F-766). A writer     *)
(* writes a row, then cues its id; the Tracker reads the cued ids again   *)
(* from the table. A read can fail (a busy store, a raise): the fold      *)
(* keeps the rows it had and shows the source's problem. The bug: a       *)
(* failed read dropped its ids, and the next read that answered cleared   *)
(* the problem, so a row written once more (a start confirmed) read as    *)
(* before, as current, until the writer wrote that row again. A           *)
(* delegate's row read `starting` for ten minutes this way while it       *)
(* worked.                                                                 *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Tracker        cue/2 and its read of the cued ids with the owed      *)
(*                  ones; with ViewReads, the read of the owed ids each   *)
(*                  view call makes first; a restart loses the cues in    *)
(*                  its mailbox and reads every row;                      *)
(*   Tracker.Fold   read/4, which on a failed read keeps the rows, shows  *)
(*                  the problem and owes the ids, and clears the problem  *)
(*                  only once no id is owed; owed/2;                      *)
(*   any writer     (Sessions, Delegates, Stream, …): a write, then a cue *)
(*                  naming its row's id.                                  *)
(*                                                                         *)
(* Left abstract: a row as a count of its writes; a cue as one id (a cue  *)
(* of several ids, or of none, which reads them all, is the same read of  *)
(* each); cues in flight as a set, delivered in any order; a restart's    *)
(* own read as one that answers (a failed one leaves the source unread,   *)
(* and its next read reads every row, as the code did before).            *)
(*                                                                         *)
(* Break "DropOnFail" (the bug: a failed read owes nothing) and           *)
(* "ClearOnAnswer" (a cue reads its own ids alone, and any read that      *)
(* answers clears the problem) break ViewTrue and OwedShown.              *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Ids,          \* the rows' ids
    MaxWrites,    \* the writes in all
    MaxFails,     \* the failed reads in all
    MaxRestarts,  \* the Tracker's restarts
    ViewReads,    \* whether a view call reads the owed ids first
    Break         \* "none", or the bug checked

VARIABLES
    table,     \* each row's writes so far
    writes,    \* the writes in all
    cues,      \* the ids cued and not yet read by the Tracker
    shown,     \* each row as the Tracker's fold holds it
    owed,      \* the ids a failed read left, read with the next read
    problem,   \* the fold shows the source's problem: its rows may be old
    fails,     \* the failed reads in all
    restarts   \* the Tracker's restarts

vars == <<table, writes, cues, shown, owed, problem, fails, restarts>>

-----------------------------------------------------------------------------

Init ==
    /\ table = [i \in Ids |-> 0]
    /\ writes = 0
    /\ cues = {}
    /\ shown = table
    /\ owed = {}
    /\ problem = FALSE
    /\ fails = 0
    /\ restarts = 0

\* A writer's step: one write of row i, then its cue.
Write(i) ==
    /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ table' = [table EXCEPT ![i] = @ + 1]
    /\ cues' = cues \cup {i}
    /\ UNCHANGED <<shown, owed, problem, fails, restarts>>

\* One read of `ids` and its fold: the rows as the table has them now, or, failed, the rows as
\* they were, the problem shown and the ids owed to the next read.
Read(ids, ok) ==
    /\ ok \/ fails < MaxFails
    /\ fails' = IF ok THEN fails ELSE fails + 1
    /\ shown' = IF ok THEN [j \in Ids |-> IF j \in ids THEN table[j] ELSE shown[j]] ELSE shown
    /\ owed' = CASE ok -> owed \ ids
                 [] Break = "DropOnFail" -> owed
                 [] OTHER -> owed \cup ids
    /\ problem' = IF ok /\ Break = "ClearOnAnswer" THEN FALSE ELSE owed' # {} \/ ~ok

\* The Tracker takes a cue: it reads the cued id and every id owed.
Deliver(i, ok) ==
    /\ i \in cues
    /\ cues' = cues \ {i}
    /\ Read(IF Break = "ClearOnAnswer" THEN {i} ELSE {i} \cup owed, ok)
    /\ UNCHANGED <<table, writes, restarts>>

\* A view call (`view/2`, `agents/2`) reads the owed ids first, when it does at all.
View(ok) ==
    /\ ViewReads /\ owed # {}
    /\ Read(owed, ok)
    /\ UNCHANGED <<table, writes, cues, restarts>>

\* A restart: the cues in its mailbox are gone, and its first read reads every row.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ cues' = {}
    /\ shown' = table
    /\ owed' = {}
    /\ problem' = FALSE
    /\ UNCHANGED <<table, writes, fails>>

Next ==
    \/ \E i \in Ids : Write(i)
    \/ \E i \in Ids, ok \in BOOLEAN : Deliver(i, ok)
    \/ \E ok \in BOOLEAN : View(ok)
    \/ Restart

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ table \in [Ids -> 0..MaxWrites]
    /\ writes \in 0..MaxWrites
    /\ cues \subseteq Ids
    /\ shown \in [Ids -> 0..MaxWrites]
    /\ owed \subseteq Ids
    /\ problem \in BOOLEAN
    /\ fails \in 0..MaxFails
    /\ restarts \in 0..MaxRestarts

\* The fold never shows a write the table does not have.
NoFuture == \A i \in Ids : shown[i] <= table[i]

\* A row the fold holds as it was, not as the table has it, has a read still coming: a cue on
\* its way, or an id owed while the view shows the source's problem. A view never shows an old
\* row as current, and nothing is left to a later write of the same row.
ViewTrue == \A i \in Ids : shown[i] = table[i] \/ i \in cues \/ (i \in owed /\ problem)

\* While an id is owed, the view shows the source's problem.
OwedShown == owed # {} => problem

=============================================================================
