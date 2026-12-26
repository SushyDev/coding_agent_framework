--------------------------------- MODULE Owed ---------------------------------
(***************************************************************************)
(* What a finished delegate's parent hears of the work its message asked  *)
(* for (F-938). The report is taken; the parent sends messages. A turn's  *)
(* reply answers each message that went into it, at once. The delegate    *)
(* may go on after that reply: background work was open as the turn       *)
(* ended, and later turns run, begun by that work's end or by somebody    *)
(* else's message. Such turns are quiet notices or are not told at all,   *)
(* so before F-938 the parent was never woken with the work's end.        *)
(*                                                                         *)
(* The debt: with the reply to its message, Mailbox stores that the       *)
(* parent is owed one more word, in the same write. A newer message's     *)
(* answer replaces an older debt. Delegates pays the debt once it reads   *)
(* the delegate at rest: its turn ended, no background work open, no run  *)
(* of its open, no message still to go in. When the last turn is the one  *)
(* that answered the message, nothing came after the reply, and the debt  *)
(* is closed with no word. Else the parent is woken once with the last    *)
(* turn's reply, whoever began that turn. The word and the debt's end are *)
(* one write of Mailbox. When the process is gone first, or work stays    *)
(* open past the bound, the parent gets the framework's notice in place   *)
(* of the word. A word whose text the delegate sent its parent itself is  *)
(* stored `carried` and never delivered (F-642).                          *)
(*                                                                         *)
(* While a debt is open, the last turn is not told as a quiet notice: the *)
(* word will hold it. A turn that somebody else began is told only so.    *)
(*                                                                         *)
(* Models `Mailbox`'s store of a reply (`answered/5`, and a headless      *)
(* delegate's from its Stream fold) and its write of the word, and        *)
(* `Delegates`' step of a finished row (`tell_turns` and the rest). Both  *)
(* kinds of delegate are this one: an interactive one's turns come from   *)
(* its transcript, a headless one's from its fold. The framework reads at *)
(* any moment, so a turn may have been closed long before it is read.     *)
(*                                                                         *)
(* Left abstract: how a turn is read (Reply.tla, TurnPlace.tla), which    *)
(* rows a settle walks (RowMoves.tla), the delivery of a row              *)
(* (Delivery.tla), and a reply's text, which is its turn's number. A      *)
(* person's turn that began before the framework read the rest counts as  *)
(* the delegate going on: the framework cannot tell the two apart.        *)
(*                                                                         *)
(* Break: "none" is the design. Each other value has a                    *)
(* Break_Owed_<value>.cfg, which names the one rule that must fail:       *)
(*   AnswerWaits  the reply waits for the open work: AnswerNow            *)
(*   OverTurn     the word goes while a turn runs: RestTurnEnded          *)
(*   OverWork     ... while background work is open: RestNoWork           *)
(*   OverRun      ... while a run of its is open: RestNoRun               *)
(*   OverMail     ... while a message is still to go in: RestNoMail       *)
(*   OwnOnly      no word when somebody else began the last turn, as      *)
(*                before F-938: OwedIsPaid                                *)
(*   LastQuiet    the last turn is told quietly too: LastToldOnce         *)
(*   PersonWakes  somebody else's turn wakes a parent owed nothing:       *)
(*                WakesOnlyOwed                                           *)
(*   DebtStays    a debt with nothing after the reply stays open at rest: *)
(*                SettledStays                                            *)
(*   KeepOlder    a newer message leaves the older debt open: OneDebt     *)
(*   SendBoth     a text the delegate sent itself goes again: OneCopy     *)
(*   MemoryDebt   the debt is held in memory alone: DebtSurvives          *)
(*   ClearLater   the word and the debt's end are two writes: OneWord     *)
(*   ExitSilent   a process that ends leaves the debt unpaid: GoneTold    *)
(*   NoBound      work that never ends holds the debt for ever: BoundTold *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Msgs,         \* the parent's messages, 1..n, sent in order
    MaxWork,      \* pieces of background work the delegate starts
    MaxRuns,      \* runs of its own it starts, which no turn waits for
    MaxOthers,    \* messages somebody else sends it
    MaxRestarts,  \* restarts of the framework
    Says,         \* whether a turn may send the parent its reply's text itself: a set of BOOLEAN
    Break

ASSUME Break \in {"none", "AnswerWaits", "OverTurn", "OverWork", "OverRun", "OverMail", "OwnOnly",
                  "LastQuiet", "PersonWakes", "DebtStays", "KeepOlder", "SendBoth", "MemoryDebt",
                  "ClearLater", "ExitSilent", "NoBound"}
ASSUME Says \subseteq BOOLEAN /\ Says # {}

VARIABLES
    log,      \* the turns after the report, in order: who began it, the parent's messages in it,
              \* whether it ended (with a reply), whether the delegate sent that text itself
    alive,    \* the process runs
    work,     \* background work is open
    run,      \* a run of its is open
    sent,     \* how many messages the parent has sent
    due,      \* the parent's messages not yet in
    others,   \* somebody else's messages: sent, and not yet in
    starts,   \* pieces of work and runs begun
    rows,     \* Mailbox's rows to the parent
    owed,     \* Mailbox's: the messages the parent is owed a word for
    past,     \* Delegates' memory: the bound passed with work open
    paid,     \* Delegates' memory, ClearLater's alone: the debt whose word it stored
    restarts,
    words,    \* history: words and notices stored for each message
    debts,    \* history: the messages that ever had a debt
    closed    \* history: the messages whose debt was read at rest with nothing after the reply

delegate == <<log, alive, work, run, sent, due, others, starts>>
memory == <<past, paid>>
history == <<words, debts, closed>>
vars == <<delegate, rows, owed, memory, restarts, history>>

Last == Len(log)
Running == Last > 0 /\ alive /\ ~log[Last].ended
Turn(by, ms) == [by |-> by, ms |-> ms, ended |-> FALSE, said |-> FALSE]
Max(S) == CHOOSE x \in S : \A y \in S : x >= y
Row(k, m, i) == [k |-> k, m |-> m, i |-> i]

-----------------------------------------------------------------------------
(* The parent, somebody else, and the delegate *)

Send ==
    /\ sent + 1 \in Msgs
    /\ sent' = sent + 1 /\ due' = due \cup {sent + 1}
    /\ alive   \* a message to a process that ended is refused
    /\ UNCHANGED <<log, alive, work, run, others, starts, rows, owed, memory, restarts, history>>

OtherSends ==
    /\ alive /\ others.sent < MaxOthers
    /\ others' = [sent |-> others.sent + 1, due |-> others.due + 1]
    /\ UNCHANGED <<log, alive, work, run, sent, due, starts, rows, owed, memory, restarts, history>>

\* A message goes in, the oldest first: it begins a turn, or joins the one that runs.
Take(m) ==
    /\ alive /\ m \in due /\ (\A x \in due : m <= x) /\ due' = due \ {m}
    /\ log' = IF Running THEN [log EXCEPT ![Last].ms = @ \cup {m}] ELSE Append(log, Turn("parent", {m}))
    /\ past' = FALSE
    /\ UNCHANGED <<alive, work, run, sent, others, starts, rows, owed, paid, restarts, history>>

OtherTaken ==
    /\ alive /\ others.due > 0 /\ others' = [others EXCEPT !.due = @ - 1]
    /\ log' = IF Running THEN log ELSE Append(log, Turn("other", {}))
    /\ past' = FALSE
    /\ UNCHANGED <<alive, work, run, sent, due, starts, rows, owed, paid, restarts, history>>

StartWork ==
    /\ Running /\ ~work /\ starts.work < MaxWork
    /\ work' = TRUE /\ starts' = [starts EXCEPT !.work = @ + 1]
    /\ UNCHANGED <<log, alive, run, sent, due, others, rows, owed, memory, restarts, history>>

\* The work ends: its notice wakes an idle delegate, or joins the turn that runs.
WorkEnds ==
    /\ alive /\ work /\ work' = FALSE
    /\ log' = IF Running THEN log ELSE Append(log, Turn("own", {}))
    /\ past' = FALSE
    /\ UNCHANGED <<alive, run, sent, due, others, starts, rows, owed, paid, restarts, history>>

StartRun ==
    /\ Running /\ ~run /\ starts.run < MaxRuns
    /\ run' = TRUE /\ starts' = [starts EXCEPT !.run = @ + 1]
    /\ UNCHANGED <<log, alive, work, sent, due, others, rows, owed, memory, restarts, history>>

RunEnds ==
    /\ run /\ run' = FALSE
    /\ UNCHANGED <<log, alive, work, sent, due, others, starts, rows, owed, memory, restarts, history>>

TurnEnds ==
    /\ Running
    /\ \E s \in Says : log' = [log EXCEPT ![Last].ended = TRUE, ![Last].said = s]
    /\ UNCHANGED <<alive, work, run, sent, due, others, starts, rows, owed, memory, restarts, history>>

\* The process ends at any moment. A message not yet in is settled with its sender told, by
\* Mailbox's own rule (F-556), so none is due.
Exit ==
    /\ alive /\ alive' = FALSE /\ due' = {} /\ others' = [others EXCEPT !.due = 0]
    /\ UNCHANGED <<log, work, run, sent, starts, rows, owed, memory, restarts, history>>

-----------------------------------------------------------------------------
(* The framework *)

Answered == {r.m : r \in {r \in rows : r.k \in {"reply", "gone"}}}

\* The parent's messages in a turn that is over, not yet answered.
Unanswered ==
    {m \in Msgs \ Answered : \E i \in 1..Last : m \in log[i].ms /\ (log[i].ended \/ ~alive)}

TurnOf(m) == CHOOSE i \in 1..Last : m \in log[i].ms

\* Mailbox stores the answer to the oldest such message, and with a reply the debt, in one
\* write. A process that ended in the message's turn gives the notice in the reply's place, which
\* says all there is to say.
CanAnswer(m) ==
    /\ m \in Unanswered /\ \A x \in Unanswered : m <= x
    /\ ~(Break = "AnswerWaits" /\ work /\ alive)

Answer(m) ==
    /\ CanAnswer(m)
    /\ LET i == TurnOf(m)
           older == IF Break = "KeepOlder" THEN owed ELSE {}
       IN IF log[i].ended
            THEN /\ rows' = rows \cup {Row("reply", m, i)}
                 /\ owed' = older \cup {m} /\ debts' = debts \cup {m}
            ELSE /\ rows' = rows \cup {Row("gone", m, i)}
                 /\ owed' = older /\ UNCHANGED debts
    /\ paid' = 0
    /\ UNCHANGED <<delegate, past, restarts, words, closed>>

ToldOf(i) == {r \in rows : r.i = i /\ r.k \in {"quiet", "word", "notice", "carried"}}

\* A turn of its own, over and with no message in it, is told quietly, after the answers; the
\* last one waits while a debt is open, since the word will hold it.
Quiet(i) ==
    /\ Unanswered = {}
    /\ log[i].by = "own" /\ log[i].ms = {} /\ log[i].ended
    /\ Row("quiet", 0, i) \notin rows
    /\ Break = "LastQuiet" \/ (ToldOf(i) = {} /\ (i < Last \/ owed = {}))
    /\ rows' = rows \cup {Row("quiet", 0, i)}
    /\ UNCHANGED <<delegate, owed, memory, restarts, history>>

AtRest ==
    /\ alive /\ Last > 0 /\ Unanswered = {}
    /\ ~Running \/ Break = "OverTurn"
    /\ ~work \/ Break = "OverWork"
    /\ ~run \/ Break = "OverRun"
    /\ (due = {} /\ others.due = 0) \/ Break = "OverMail"

\* The last turn that ended: its reply is the last there is.
Final == Max({i \in 1..Last : log[i].ended})

\* The debt for m is paid by row r, in one write with its end.
Pay(m, r) ==
    /\ rows' = rows \cup {r}
    /\ words' = [words EXCEPT ![m] = @ + 1]
    /\ IF Break = "ClearLater"
         THEN paid' = m /\ UNCHANGED owed
         ELSE owed' = owed \ {m} /\ UNCHANGED paid
    /\ UNCHANGED <<delegate, past, restarts, debts, closed>>

Clear ==
    /\ paid # 0 /\ owed' = owed \ {paid} /\ paid' = 0
    /\ UNCHANGED <<delegate, rows, past, restarts, history>>

\* Nothing came after the reply to m: the debt is closed with no word.
Close(m) ==
    /\ m \in owed /\ m \notin closed /\ AtRest /\ m \in log[Last].ms
    /\ closed' = closed \cup {m}
    /\ owed' = IF Break = "DebtStays" THEN owed ELSE owed \ {m}
    /\ UNCHANGED <<delegate, rows, memory, restarts, words, debts>>

Word(m) ==
    /\ m \in owed /\ paid # m /\ AtRest /\ m \notin log[Last].ms
    /\ ~(Break = "OwnOnly" /\ log[Last].by = "other")
    /\ Pay(m, Row(IF log[Final].said /\ Break # "SendBoth" THEN "carried" ELSE "word", m, Final))

\* The notice in the word's place, with the last reply, or none (0) when that turn was told
\* quietly before: a turn that somebody else began closed it, and then the process ended.
Notice(m) == Row("notice", m, IF ToldOf(Final) = {} THEN Final ELSE 0)

\* The process is gone, and the delegate had gone on: the notice.
Gone(m) ==
    /\ m \in owed /\ paid # m /\ ~alive /\ Unanswered = {} /\ Break # "ExitSilent"
    /\ IF m \in log[Last].ms /\ ~work /\ ~run
         THEN /\ owed' = owed \ {m} /\ closed' = closed \cup {m}
              /\ UNCHANGED <<delegate, rows, memory, restarts, words, debts>>
         ELSE Pay(m, Notice(m))

\* Work stays open past the bound, counted in memory from Delegates' first read of the ended
\* turn; the time a run of its is open does not count (F-722).
Bounded == owed # {} /\ alive /\ ~Running /\ work /\ ~run /\ Unanswered = {}

BoundPasses ==
    /\ Bounded /\ ~past /\ Break # "NoBound"
    /\ past' = TRUE
    /\ UNCHANGED <<delegate, rows, owed, paid, restarts, history>>

Overdue(m) ==
    /\ m \in owed /\ paid # m /\ Bounded /\ past
    /\ Pay(m, Notice(m))

PersonWakes ==
    /\ Break = "PersonWakes" /\ AtRest /\ owed = {} /\ log[Last].by = "other" /\ ToldOf(Last) = {}
    /\ rows' = rows \cup {Row("word", 0, Last)}
    /\ UNCHANGED <<delegate, owed, memory, restarts, history>>

\* A restart loses what Delegates holds in memory. The log and Mailbox's table stay.
Restart ==
    /\ restarts < MaxRestarts /\ restarts' = restarts + 1
    /\ past' = FALSE /\ paid' = 0
    /\ owed' = IF Break = "MemoryDebt" THEN {} ELSE owed
    /\ UNCHANGED <<delegate, rows, history>>

-----------------------------------------------------------------------------

Init ==
    /\ log = <<>> /\ alive = TRUE /\ work = FALSE /\ run = FALSE
    /\ sent = 0 /\ due = {} /\ others = [sent |-> 0, due |-> 0]
    /\ starts = [work |-> 0, run |-> 0]
    /\ rows = {} /\ owed = {} /\ past = FALSE /\ paid = 0 /\ restarts = 0
    /\ words = [m \in Msgs |-> 0] /\ debts = {} /\ closed = {}

Steps ==
    \/ \E m \in Msgs : Answer(m) \/ Close(m) \/ Word(m) \/ Gone(m) \/ Overdue(m)
    \/ \E i \in 1..Last : Quiet(i)
    \/ Clear \/ PersonWakes

Next ==
    \/ Send \/ OtherSends \/ (\E m \in Msgs : Take(m)) \/ OtherTaken
    \/ StartWork \/ WorkEnds \/ StartRun \/ RunEnds \/ TurnEnds \/ Exit
    \/ Steps \/ BoundPasses \/ Restart

\* Nothing makes background work end, nor a process live on. A run ends by its own bound.
Fairness ==
    /\ WF_vars(TurnEnds) /\ WF_vars(RunEnds) /\ WF_vars(OtherTaken)
    /\ WF_vars(\E m \in Msgs : Take(m))
    /\ WF_vars(Steps) /\ WF_vars(BoundPasses)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

Kinds == {"reply", "gone", "quiet", "word", "notice", "carried"}
TypeOK ==
    /\ \A r \in rows : r.k \in Kinds /\ r.m \in Msgs \cup {0} /\ r.i \in 0..Last
    /\ owed \subseteq debts /\ debts \subseteq Answered /\ closed \subseteq debts
    /\ paid \in owed \cup {0}

\* The reply to a parent's message waits for nothing the delegate still does.
AnswerNow == Unanswered # {} => \E m \in Msgs : CanAnswer(m)

New(k) == {r \in rows' \ rows : r.k = k}

\* A word goes only at rest.
RestTurnEnded == [][New("word") # {} => ~Running]_vars
RestNoWork == [][New("word") # {} => ~work]_vars
RestNoRun == [][New("word") # {} => ~run]_vars
RestNoMail == [][New("word") # {} => due = {} /\ others.due = 0]_vars

\* A word holds the reply of the last turn there is, whoever began it.
WordIsLast == [][\A r \in New("word") : r.i = Last]_vars

\* One word or notice a message, across restarts, and one debt at most.
OneWord == \A m \in Msgs : words[m] <= 1
OneDebt == Cardinality(owed) <= 1

\* A turn told by the word, or by the notice in its place, is not told quietly too.
LastToldOnce == \A i \in 1..Last : Cardinality(ToldOf(i)) <= 1

\* A word or a notice answers a debt: a turn that somebody else began wakes nobody owed nothing.
WakesOnlyOwed == [][\A r \in New("word") \cup New("notice") : r.m \in owed]_vars

\* Once read at rest with nothing after the reply, a message brings no later word.
SettledStays == \A m \in closed : words[m] = 0

\* A text the delegate sent itself is not sent again.
OneCopy == \A r \in rows : r.k = "word" => ~log[r.i].said

\* A debt's end: a word, the notice or the carried row; closed with nothing after the reply; or
\* a newer message answered.
Paid(m) == words[m] > 0 \/ m \in closed \/ \E n \in Answered : n > m

OwedIsPaid == \A m \in Msgs : (m \in debts) ~> Paid(m)
DebtSurvives == \A m \in debts : m \in owed \/ Paid(m)
GoneTold == \A m \in Msgs : (m \in debts /\ ~alive) ~> Paid(m)
BoundTold == \A m \in Msgs : (m \in debts /\ work) ~> (Paid(m) \/ ~work)

=============================================================================
