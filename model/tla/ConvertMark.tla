----------------------------- MODULE ConvertMark -----------------------------
(***************************************************************************)
(* A file remembers that a column is converted (F-917). Before, each open  *)
(* scanned the column whole for values an early build wrote as `inspect`   *)
(* text. Now a row of the table `converted` names the column, and an open  *)
(* that finds it, with the file's triggers as this build makes them, reads *)
(* nothing more.                                                           *)
(*                                                                         *)
(* An open that finds no mark claims the row in a short transaction: it    *)
(* creates the triggers and writes its own token there. It then scans and  *)
(* converts with no lock held, row by row. A last short transaction turns  *)
(* the row into the mark only while it still holds that token. The         *)
(* triggers are in the file, so an older build's write runs them too: a    *)
(* value that may need converting deletes the row, token or mark, in the   *)
(* write's own transaction.                                                *)
(*                                                                         *)
(* Models CodingAgentFramework.Store's `convert/3`, its triggers and its   *)
(* row in `converted`, as `Reader.open/3` and each table's open call it.   *)
(*                                                                         *)
(* Two rows, two opens, one write of a stale value by an older build, and  *)
(* one crash, after which that open may start again. A row's value is     *)
(* "ok" or "stale". A newer build writes only "ok" values, so its writes   *)
(* are not modeled.                                                        *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_ConvertMark_<value>.cfg that TLC must fail.                     *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Break   \* "none", or the rule removed (see Breaks)

Breaks == {
    "none",
    "NoToken",     \* every open writes the same word, so one finishes another's scan
    "NoTrigger",   \* an older build's write leaves the row as it is
    "MarkFirst"    \* the claim writes the mark itself, before the scan
}

ASSUME Break \in Breaks

Rows == {1, 2}
Opens == {1, 2}
\* What the claim writes: the open's token, or one word for all.
Token(o) == IF Break = "NoToken" THEN "scanning" ELSE IF o = 1 THEN "t1" ELSE "t2"

VARIABLES
    val,      \* row -> "ok" or "stale"
    mark,     \* the column's row in `converted`: "none", a token, or "mark"
    trig,     \* the triggers are in the file
    pc,       \* open -> "idle", "scan", "done"
    todo,     \* open -> the rows its scan has not yet visited
    wrote,    \* the older build's one write happened
    crashed   \* the one crash happened

vars == <<val, mark, trig, pc, todo, wrote, crashed>>

Init ==
    /\ val \in [Rows -> {"ok", "stale"}]
    /\ mark = "none"
    /\ trig = FALSE
    /\ pc = [o \in Opens |-> "idle"]
    /\ todo = [o \in Opens |-> {}]
    /\ wrote = FALSE
    /\ crashed = FALSE

\* The open's first read, with no lock: the mark and the triggers.
Check(o) ==
    /\ pc[o] = "idle"
    /\ mark = "mark" /\ trig
    /\ pc' = [pc EXCEPT ![o] = "done"]
    /\ UNCHANGED <<val, mark, trig, todo, wrote, crashed>>

\* No mark: a short transaction makes the triggers and writes the token.
Claim(o) ==
    /\ pc[o] = "idle"
    /\ ~(mark = "mark" /\ trig)
    /\ trig' = TRUE
    /\ mark' = IF Break = "MarkFirst" THEN "mark" ELSE Token(o)
    /\ pc' = [pc EXCEPT ![o] = "scan"]
    /\ todo' = [todo EXCEPT ![o] = Rows]
    /\ UNCHANGED <<val, wrote, crashed>>

\* The scan visits one row with no lock held, and converts it when stale.
Convert(o, r) ==
    /\ pc[o] = "scan"
    /\ r \in todo[o]
    /\ val' = [val EXCEPT ![r] = "ok"]
    /\ todo' = [todo EXCEPT ![o] = @ \ {r}]
    /\ UNCHANGED <<mark, trig, pc, wrote, crashed>>

\* A short transaction: the token becomes the mark only if it is still this open's.
Finish(o) ==
    /\ pc[o] = "scan"
    /\ todo[o] = {}
    /\ mark' = IF Break # "MarkFirst" /\ mark = Token(o) THEN "mark" ELSE mark
    /\ pc' = [pc EXCEPT ![o] = "done"]
    /\ UNCHANGED <<val, trig, todo, wrote, crashed>>

\* An older build writes a stale value; the file's triggers delete the row.
OldWrite(r) ==
    /\ ~wrote
    /\ wrote' = TRUE
    /\ val' = [val EXCEPT ![r] = "stale"]
    /\ mark' = IF trig /\ Break # "NoTrigger" THEN "none" ELSE mark
    /\ UNCHANGED <<trig, pc, todo, crashed>>

\* An open dies in its scan; its process may open the file again.
Crash(o) ==
    /\ ~crashed
    /\ pc[o] = "scan"
    /\ crashed' = TRUE
    /\ pc' = [pc EXCEPT ![o] = "idle"]
    /\ todo' = [todo EXCEPT ![o] = {}]
    /\ UNCHANGED <<val, mark, trig, wrote>>

Next ==
    \/ \E o \in Opens : Check(o) \/ Claim(o) \/ Finish(o) \/ Crash(o)
    \/ \E o \in Opens, r \in Rows : Convert(o, r)
    \/ \E r \in Rows : OldWrite(r)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ val \in [Rows -> {"ok", "stale"}]
    /\ mark \in {"none", "mark", "scanning", "t1", "t2"}
    /\ trig \in BOOLEAN
    /\ pc \in [Opens -> {"idle", "scan", "done"}]
    /\ todo \in [Opens -> SUBSET Rows]
    /\ wrote \in BOOLEAN /\ crashed \in BOOLEAN

\* The rule: no stale value stands behind the mark.
NoStaleBehindMark == mark = "mark" => \A r \in Rows : val[r] = "ok"

\* An open that skips the scan finds every value converted.
SkipIsSafe == \A o \in Opens : pc[o] = "done" /\ mark = "mark" => \A r \in Rows : val[r] = "ok"

\* Not vacuous: an open does reach the mark and skip. TLC must find a state that breaks this.
NeverMarked == mark # "mark"
=============================================================================
