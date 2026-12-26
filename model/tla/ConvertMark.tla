----------------------------- MODULE ConvertMark -----------------------------
(***************************************************************************)
(* A file remembers that a column is converted (F-917). Before, each open  *)
(* scanned the column whole for values an early build wrote as `inspect`   *)
(* text. Now a row of the table `converted` names the column, and an open  *)
(* that finds it, with the file's triggers as this build makes them, reads *)
(* nothing more.                                                           *)
(*                                                                         *)
(* An open that finds no mark first scans with no lock (F-319: an          *)
(* up-to-date file's open takes no write lock). Then it claims the row in  *)
(* a short transaction, which checks the mark again, creates the triggers  *)
(* and writes the open's own token there. When the first scan found a      *)
(* stale value, the claim waits for the lock. When it found none, the      *)
(* claim is tried once, and a busy lock gives it up: the open ends with    *)
(* the column unmarked. A claimed open scans again and converts with no    *)
(* lock held, row by row. A last short transaction turns the row into the  *)
(* mark only while it still holds that token. The triggers are in the      *)
(* file, so an older build's write runs them too: a value that may need    *)
(* converting deletes the row, token or mark, in the write's own           *)
(* transaction.                                                            *)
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
    "MarkFirst",   \* the claim writes the mark itself, before the scan
    "FirstScanMarks" \* a first scan that found nothing sets the mark, with no second scan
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
    pc,       \* open -> "idle", "first", "scan", "done", "given" (its claim given up)
    todo,     \* open -> the rows its scan has not yet visited
    found,    \* open -> its first scan found a stale value
    wrote,    \* the older build's one write happened
    crashed   \* the one crash happened

vars == <<val, mark, trig, pc, todo, found, wrote, crashed>>

Marked == mark = "mark" /\ trig

Init ==
    /\ val \in [Rows -> {"ok", "stale"}]
    /\ mark = "none"
    /\ trig = FALSE
    /\ pc = [o \in Opens |-> "idle"]
    /\ todo = [o \in Opens |-> {}]
    /\ found = [o \in Opens |-> FALSE]
    /\ wrote = FALSE
    /\ crashed = FALSE

\* The open's first read, with no lock: the mark and the triggers.
Check(o) ==
    /\ pc[o] = "idle"
    /\ Marked
    /\ pc' = [pc EXCEPT ![o] = "done"]
    /\ UNCHANGED <<val, mark, trig, todo, found, wrote, crashed>>

\* No mark: the first scan, with no lock.
Start(o) ==
    /\ pc[o] = "idle"
    /\ ~Marked
    /\ pc' = [pc EXCEPT ![o] = "first"]
    /\ todo' = [todo EXCEPT ![o] = Rows]
    /\ found' = [found EXCEPT ![o] = FALSE]
    /\ UNCHANGED <<val, mark, trig, wrote, crashed>>

\* The first scan reads one row and converts nothing.
Peek(o, r) ==
    /\ pc[o] = "first"
    /\ r \in todo[o]
    /\ todo' = [todo EXCEPT ![o] = @ \ {r}]
    /\ found' = [found EXCEPT ![o] = @ \/ val[r] = "stale"]
    /\ UNCHANGED <<val, mark, trig, pc, wrote, crashed>>

Peeked(o) == pc[o] = "first" /\ todo[o] = {}

\* The claim's transaction checks again: another open marked it meanwhile.
ClaimLost(o) ==
    /\ Peeked(o)
    /\ Marked
    /\ pc' = [pc EXCEPT ![o] = "done"]
    /\ UNCHANGED <<val, mark, trig, todo, found, wrote, crashed>>

\* A short transaction makes the triggers and writes the token: waited for when the first scan
\* found a stale value, tried once when it found none.
Claim(o) ==
    /\ Peeked(o)
    /\ ~Marked
    /\ trig' = TRUE
    /\ mark' = IF Break = "MarkFirst" THEN "mark" ELSE Token(o)
    /\ pc' = [pc EXCEPT ![o] = "scan"]
    /\ todo' = [todo EXCEPT ![o] = Rows]
    /\ UNCHANGED <<val, found, wrote, crashed>>

\* The try found the lock busy: the open ends, the column unmarked. Under the Break, a first scan
\* that found nothing marks the column itself.
GiveUp(o) ==
    /\ Peeked(o)
    /\ ~Marked
    /\ ~found[o]
    /\ pc' = [pc EXCEPT ![o] = "given"]
    /\ IF Break = "FirstScanMarks"
          THEN mark' = "mark" /\ trig' = TRUE
          ELSE UNCHANGED <<mark, trig>>
    /\ UNCHANGED <<val, todo, found, wrote, crashed>>

\* The second scan visits one row with no lock held, and converts it when stale.
Convert(o, r) ==
    /\ pc[o] = "scan"
    /\ r \in todo[o]
    /\ val' = [val EXCEPT ![r] = "ok"]
    /\ todo' = [todo EXCEPT ![o] = @ \ {r}]
    /\ UNCHANGED <<mark, trig, pc, found, wrote, crashed>>

\* A short transaction: the token becomes the mark only if it is still this open's.
Finish(o) ==
    /\ pc[o] = "scan"
    /\ todo[o] = {}
    /\ mark' = IF Break # "MarkFirst" /\ mark = Token(o) THEN "mark" ELSE mark
    /\ pc' = [pc EXCEPT ![o] = "done"]
    /\ UNCHANGED <<val, trig, todo, found, wrote, crashed>>

\* An older build writes a stale value; the file's triggers delete the row.
OldWrite(r) ==
    /\ ~wrote
    /\ wrote' = TRUE
    /\ val' = [val EXCEPT ![r] = "stale"]
    /\ mark' = IF trig /\ Break # "NoTrigger" THEN "none" ELSE mark
    /\ UNCHANGED <<trig, pc, todo, found, crashed>>

\* An open dies in a scan; its process may open the file again.
Crash(o) ==
    /\ ~crashed
    /\ pc[o] \in {"first", "scan"}
    /\ crashed' = TRUE
    /\ pc' = [pc EXCEPT ![o] = "idle"]
    /\ todo' = [todo EXCEPT ![o] = {}]
    /\ UNCHANGED <<val, mark, trig, found, wrote>>

Next ==
    \/ \E o \in Opens : Check(o) \/ Start(o) \/ ClaimLost(o) \/ Claim(o) \/ GiveUp(o)
                        \/ Finish(o) \/ Crash(o)
    \/ \E o \in Opens, r \in Rows : Peek(o, r) \/ Convert(o, r)
    \/ \E r \in Rows : OldWrite(r)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ val \in [Rows -> {"ok", "stale"}]
    /\ mark \in {"none", "mark", "scanning", "t1", "t2"}
    /\ trig \in BOOLEAN
    /\ pc \in [Opens -> {"idle", "first", "scan", "done", "given"}]
    /\ todo \in [Opens -> SUBSET Rows]
    /\ found \in [Opens -> BOOLEAN]
    /\ wrote \in BOOLEAN /\ crashed \in BOOLEAN

\* The rule: no stale value stands behind the mark.
NoStaleBehindMark == mark = "mark" => \A r \in Rows : val[r] = "ok"

\* Not vacuous: an open does reach the mark and skip. TLC must find a state that breaks this.
NeverMarked == mark # "mark"

\* Not vacuous either: an open gives its claim up. TLC must find a state that breaks this.
NeverGivenUp == \A o \in Opens : pc[o] # "given"
=============================================================================
