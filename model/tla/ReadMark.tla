------------------------------ MODULE ReadMark ------------------------------
(***************************************************************************)
(* A source's age as the Tracker shows it (F-712). A quiet reader writes   *)
(* its reads row's time only at its first read or one that changed a row  *)
(* (F-325, F-322), so the table's time is its last change, not its last   *)
(* read. After every read, changed or idle, the reader sends the Tracker  *)
(* its read's time, in memory: a read mark. The Tracker's age of a source *)
(* is from the newer of the table's time and its newest mark.             *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Reader         mark/3, which a reader calls after each read;          *)
(*   Registry, Transcripts, Usage and Stream: a read that changes a row   *)
(*                  writes its time, an idle one writes nothing, and both *)
(*                  send a mark; a mark sent while no Tracker runs is     *)
(*                  lost (a cast to a name not registered);               *)
(*   Tracker        read_mark/2, and its view, which reads the table's    *)
(*                  time again at each call; a restart loses its marks;   *)
(*   Tracker.Fold   mark/3, which keeps the newest mark, and age/2.       *)
(*                                                                         *)
(* Left abstract: the rows; time as whole steps up to MaxTime; marks in   *)
(* flight as a set, delivered in any order (the BEAM keeps one sender's   *)
(* order, so this is more than the code needs); the bound itself, since   *)
(* an age is now less the shown time, and NoFalseFresh bounds that time.  *)
(*                                                                         *)
(* Break "TableOnly" (the bug: the age from the table alone) and          *)
(* "LastWins" (the newest mark delivered, not the newest read) break      *)
(* Fresh; "AtDelivery" (a mark of the Tracker's own time) breaks          *)
(* NoFalseFresh.                                                           *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxTime,  \* the last step of time
    Break     \* "none", or the bug checked

None == -1
Max(a, b) == IF a > b THEN a ELSE b

VARIABLES
    now,       \* the time
    reading,   \* the reader runs
    lastRead,  \* ghost: the reader's newest read, or None
    tableAt,   \* the reads row's time: the first read, or the last that changed a row
    marks,     \* the marks in flight to the Tracker
    up,        \* the Tracker runs
    markedAt,  \* the Tracker's newest mark, or None
    heard      \* ghost: the reader read since the Tracker started

vars == <<now, reading, lastRead, tableAt, marks, up, markedAt, heard>>

\* The time the Tracker's view shows a source read at, as `Fold.age/2` measures from.
Shown == IF Break = "TableOnly" THEN tableAt ELSE Max(tableAt, markedAt)

-----------------------------------------------------------------------------

Init ==
    /\ now = 0
    /\ reading = TRUE
    /\ lastRead = None
    /\ tableAt = None
    /\ marks = {}
    /\ up = TRUE
    /\ markedAt = None
    /\ heard = FALSE

Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<reading, lastRead, tableAt, marks, up, markedAt, heard>>

\* A read, then its mark. A read that changed a row, or the first, writes its time.
Read(changed) ==
    /\ reading
    /\ lastRead' = now
    /\ tableAt' = IF changed \/ tableAt = None THEN now ELSE tableAt
    /\ marks' = IF up THEN marks \cup {now} ELSE marks
    /\ heard' = (up \/ heard)
    /\ UNCHANGED <<now, reading, up, markedAt>>

\* The reader stops, or starts again.
Stop ==
    /\ reading
    /\ reading' = FALSE
    /\ UNCHANGED <<now, lastRead, tableAt, marks, up, markedAt, heard>>

Restart ==
    /\ ~reading
    /\ reading' = TRUE
    /\ UNCHANGED <<now, lastRead, tableAt, marks, up, markedAt, heard>>

\* The Tracker takes a mark: it keeps the newest.
Deliver(m) ==
    /\ m \in marks
    /\ marks' = marks \ {m}
    /\ markedAt' = CASE Break = "LastWins" -> m
                     [] Break = "AtDelivery" -> now
                     [] OTHER -> Max(markedAt, m)
    /\ UNCHANGED <<now, reading, lastRead, tableAt, up, heard>>

\* The Tracker stops: its marks and its mailbox are gone. It starts with none.
TrackerDown ==
    /\ up
    /\ up' = FALSE
    /\ marks' = {}
    /\ markedAt' = None
    /\ heard' = FALSE
    /\ UNCHANGED <<now, reading, lastRead, tableAt>>

TrackerUp ==
    /\ ~up
    /\ up' = TRUE
    /\ UNCHANGED <<now, reading, lastRead, tableAt, marks, markedAt, heard>>

Next ==
    \/ Tick
    \/ \E changed \in BOOLEAN : Read(changed)
    \/ Stop \/ Restart
    \/ \E m \in marks : Deliver(m)
    \/ TrackerDown \/ TrackerUp

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

Times == None..MaxTime

TypeOK ==
    /\ now \in 0..MaxTime
    /\ reading \in BOOLEAN
    /\ lastRead \in Times
    /\ tableAt \in Times
    /\ marks \subseteq 0..MaxTime
    /\ up \in BOOLEAN
    /\ markedAt \in Times
    /\ heard \in BOOLEAN

\* The Tracker never shows a read newer than the reader's newest. So a reader that stopped at
\* t ages from t at least, and is stale once now passes t and the bound.
NoFalseFresh == up => Shown <= lastRead

\* Once the reader read while the Tracker ran and every mark is taken, the Tracker shows the
\* reader's newest read, idle or not: a reader that reads is never stale for its quiet table.
Fresh == (up /\ heard /\ marks = {}) => Shown = lastRead

=============================================================================
