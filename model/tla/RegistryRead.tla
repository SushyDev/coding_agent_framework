---------------------------- MODULE RegistryRead ----------------------------
(***************************************************************************)
(* The Registry's reads as its callers see them (F-847), as proposed: a   *)
(* read runs outside the process that answers calls, so `rows` never      *)
(* waits behind one, and the `read` calls that wait together share one    *)
(* read. The rule kept: a `read` answers only with a read that began      *)
(* after the call was made. A caller reads again to see a change it knows *)
(* has happened (a turn it saw end, a process it ended), so a read under  *)
(* way when it asked may have read the files before that change.         *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Registry       read/2 and rows/3, its timer's reads, and the write   *)
(*                  of a read's rows to its table before any answer;      *)
(*   its callers    Mailbox (a pass with a `now` row, a hand-on's turn),  *)
(*                  Sessions (`confirm/3`, `end_reading/2`), Delegates    *)
(*                  (`interactive_state/2`): a read, then rows; and the   *)
(*                  callers that take rows alone after a `registry` cue   *)
(*                  (Mailbox's looks, Sessions' `take_lines/2`, the       *)
(*                  handover's facts), which need no read of their own.   *)
(*                                                                         *)
(* Left abstract: the session files as a count of their changes; a read's *)
(* parts (the shell, `ps`, the parse) as one step that takes the files;   *)
(* every way a read fails (its shell's bound, a busy store at its write)  *)
(* as one unknown answer, which writes nothing; a cue, which still comes  *)
(* after its write, so a caller of rows alone reads the cued write or a   *)
(* newer one, as before.                                                  *)
(*                                                                         *)
(* Break "JoinRunning" (a call joins the read under way) breaks Fresh.    *)
(* Break "AnswerBeforeWrite" (a read's callers are answered before its    *)
(* rows are written) breaks RowsFresh.                                    *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    Callers,      \* the processes that call the Registry
    MaxChanges,   \* the changes of the session files in all
    MaxAsks,      \* the reads each caller asks for
    MaxTicks,     \* the timer's reads in all
    MaxFails,     \* the reads that fail, in all
    Break         \* "none", or the bug checked

VARIABLES
    files,     \* the session files' changes so far
    table,     \* the changes the table's rows hold
    reading,   \* a read is under way
    snapped,   \* that read has taken the files
    snap,      \* what it took
    pending,   \* under AnswerBeforeWrite: a write not yet made, or -1
    sharers,   \* the calls the read under way answers
    waiting,   \* the calls made since it began, for the next read
    know,      \* each caller's known change: the files as they were at its ask
    answer,    \* each caller's last read's answer: "none" while it waits
    seen,      \* the rows a caller took after its read answered, or -1
    asks,      \* each caller's asks so far
    ticks,     \* the timer's reads so far
    changes,   \* the files' changes so far
    fails      \* the failed reads so far

vars == <<files, table, reading, snapped, snap, pending, sharers, waiting, know, answer, seen,
          asks, ticks, changes, fails>>

TypeOK ==
    /\ files \in 0..MaxChanges
    /\ table \in 0..MaxChanges
    /\ reading \in BOOLEAN /\ snapped \in BOOLEAN
    /\ snap \in 0..MaxChanges
    /\ pending \in -1..MaxChanges
    /\ sharers \subseteq Callers /\ waiting \subseteq Callers
    /\ know \in [Callers -> 0..MaxChanges]
    /\ answer \in [Callers -> {"idle", "none", "ok", "unknown"}]
    /\ seen \in [Callers -> -1..MaxChanges]
    /\ asks \in [Callers -> 0..MaxAsks]

-----------------------------------------------------------------------------

Init ==
    /\ files = 0
    /\ table = 0
    /\ reading = FALSE /\ snapped = FALSE /\ snap = 0
    /\ pending = -1
    /\ sharers = {} /\ waiting = {}
    /\ know = [c \in Callers |-> 0]
    /\ answer = [c \in Callers |-> "idle"]
    /\ seen = [c \in Callers |-> -1]
    /\ asks = [c \in Callers |-> 0]
    /\ ticks = 0 /\ changes = 0 /\ fails = 0

\* Claude Code writes a session file: a turn ends, a process starts or ends.
Change ==
    /\ changes < MaxChanges
    /\ changes' = changes + 1
    /\ files' = files + 1
    /\ UNCHANGED <<table, reading, snapped, snap, pending, sharers, waiting, know, answer, seen,
                   asks, ticks, fails>>

\* A caller asks for a read once it knows of a change: it waits for the next read. Under
\* JoinRunning it joins the read under way.
Ask(c) ==
    /\ answer[c] # "none"
    /\ asks[c] < MaxAsks
    /\ asks' = [asks EXCEPT ![c] = @ + 1]
    /\ know' = [know EXCEPT ![c] = files]
    /\ answer' = [answer EXCEPT ![c] = "none"]
    /\ seen' = [seen EXCEPT ![c] = -1]
    /\ IF Break = "JoinRunning" /\ reading
         THEN /\ sharers' = sharers \cup {c} /\ UNCHANGED waiting
         ELSE /\ waiting' = waiting \cup {c} /\ UNCHANGED sharers
    /\ UNCHANGED <<files, table, reading, snapped, snap, pending, ticks, changes, fails>>

\* A caller whose read answered takes its account's rows. It never waits for a read under way:
\* the table holds every read that answered.
Rows(c) ==
    /\ answer[c] = "ok" /\ seen[c] = -1
    /\ seen' = [seen EXCEPT ![c] = table]
    /\ UNCHANGED <<files, table, reading, snapped, snap, pending, sharers, waiting, know, answer,
                   asks, ticks, changes, fails>>

\* A read begins for every call that waits, or at the timer's tick with none waiting.
Begin ==
    /\ ~reading /\ pending = -1
    /\ waiting # {} \/ ticks < MaxTicks
    /\ ticks' = IF waiting = {} THEN ticks + 1 ELSE ticks
    /\ reading' = TRUE /\ snapped' = FALSE
    /\ sharers' = waiting /\ waiting' = {}
    /\ UNCHANGED <<files, table, snap, pending, know, answer, seen, asks, changes, fails>>

\* The read's shell takes the files as they are now.
Snap ==
    /\ reading /\ ~snapped
    /\ snapped' = TRUE /\ snap' = files
    /\ UNCHANGED <<files, table, reading, pending, sharers, waiting, know, answer, seen, asks,
                   ticks, changes, fails>>

\* The read ends. Answered, its rows are written, then every call it serves is answered; failed,
\* nothing is written, and every one is answered unknown.
End(ok) ==
    /\ reading /\ snapped
    /\ ok \/ fails < MaxFails
    /\ fails' = IF ok THEN fails ELSE fails + 1
    /\ table' = IF ok /\ Break # "AnswerBeforeWrite" THEN snap ELSE table
    /\ pending' = IF ok /\ Break = "AnswerBeforeWrite" THEN snap ELSE -1
    /\ answer' = [c \in Callers |-> IF c \in sharers THEN (IF ok THEN "ok" ELSE "unknown")
                                                     ELSE answer[c]]
    /\ reading' = FALSE /\ sharers' = {}
    /\ UNCHANGED <<files, snapped, snap, waiting, know, seen, asks, ticks, changes>>

\* Under AnswerBeforeWrite only: the write that came after the answers.
Write ==
    /\ pending # -1
    /\ table' = pending /\ pending' = -1
    /\ UNCHANGED <<files, reading, snapped, snap, sharers, waiting, know, answer, seen, asks,
                   ticks, changes, fails>>

Next ==
    \/ Change
    \/ \E c \in Callers : Ask(c) \/ Rows(c)
    \/ Begin \/ Snap \/ Write
    \/ \E ok \in BOOLEAN : End(ok)

\* The Registry goes on: a read begins for the calls that wait, takes the files and ends.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Begin /\ waiting # {})
    /\ WF_vars(Snap)
    /\ WF_vars(\E ok \in BOOLEAN : End(ok))
    /\ WF_vars(Write)

-----------------------------------------------------------------------------

\* A read answers only with files read after its call: its rows hold the change the caller knew.
Fresh == \A c \in Callers : answer[c] = "ok" => table >= know[c] \/ pending >= know[c]

\* The rows a caller takes after its read answered hold that change.
RowsFresh == \A c \in Callers : seen[c] # -1 => seen[c] >= know[c]

\* A call is in one read at a time.
OneRead == sharers \cap waiting = {}

\* Every call is answered: by a read that began after it, or unknown.
Answered == \A c \in Callers : [](answer[c] = "none" => <>(answer[c] # "none"))
=============================================================================
