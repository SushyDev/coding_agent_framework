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
(* of its open, no message still to go in. A run that ended is followed   *)
(* by a notice to the delegate, stored a moment later, so a run whose end *)
(* is not told yet is open too. A wait the framework holds for the        *)
(* delegate is such a run here, and so is a tool call that was told its   *)
(* outcome comes later (F-983). When the last turn is the one             *)
(* that answered the message, nothing came after the reply, and the debt  *)
(* is closed with no word. Else the parent is woken once with the last    *)
(* turn's reply, whoever began that turn. The word and the debt's end are *)
(* one write of Mailbox. When the process is gone first, or work stays    *)
(* open past the bound, the parent gets the framework's notice in place   *)
(* of the word, but for an end the parent asked for, which closes the     *)
(* debt. A message sent with `wake: false` asks for no reply and makes no *)
(* debt.                                                                  *)
(*                                                                         *)
(* In its last turn the delegate may write to its parent itself. When     *)
(* that message woke the parent, the word does not wake it again: with    *)
(* the same text it is stored `carried` and never delivered (F-642), in   *)
(* other words it is stored quiet (`hushed`). A message that did not wake *)
(* counts for neither, so `said` leaves it out.                           *)
(*                                                                         *)
(* The report may hold the last turn's text too (F-1033). One that has    *)
(* gone in is `held`: the word names it, without the text, and is news.   *)
(* One still on its way is `due`: it may yet end undelivered or           *)
(* superseded, and a word that names it would leave the parent no text.   *)
(* So it carries the word, whose own row is made due again then           *)
(* (Carried.tla's Free). A quiet row on its way carries nothing, as it    *)
(* wakes nobody, so it is no `due`. News that carries the word wakes.     *)
(*                                                                         *)
(* While a debt is open, the last turn is not told as a quiet notice: the *)
(* word will hold it. A turn that somebody else began is told only so.    *)
(*                                                                         *)
(* A message may join a turn that runs, by the answer to a tool call's    *)
(* hook (F-950), also a turn of the delegate's own. That turn's reply is  *)
(* then the message's, so the turn is not told quietly too, and the reply *)
(* is no word. One that joined the brief's turn may be answered before    *)
(* the report, whose own turn came after (`Early`): the parent heard that *)
(* turn as the report, so it is no word either.                           *)
(*                                                                         *)
(* The parent may end the delegate while a word is still queued to it, the *)
(* word having been stored at rest, before the end. When the parent holds  *)
(* the reply the word names, the end carries the word, in one write        *)
(* (F-1084): it is `had`, and wakes nobody. A word that holds the reply    *)
(* itself stays as it is, so nothing that was asked for is lost.           *)
(*                                                                         *)
(* What the parent is told is `now`, which wakes it, or `news` (F-1033),   *)
(* which waits for the next row that wakes it, or for its bound            *)
(* (Delivery.tla's NewsDue). Two rows are news. A reply whose turn ended   *)
(* with background work open: the debt still tells the end of that work.   *)
(* And a word to a parent that a message of the delegate's own woke since  *)
(* the message it answers went in. A word to a parent that heard nothing,  *)
(* and each notice of a process gone or of work past the bound, wake.      *)
(* The app may say of one turn that its rows wait too (F-1104,            *)
(* ReportWaits.tla).                                                      *)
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
(*   OverUntold   the debt ends between a run's end and its notice:       *)
(*                RestNoUntold                                            *)
(*   MuteOwes     a message with `wake: false` makes a debt: MuteNoDebt   *)
(*   EndWakes     the parent's own end of it wakes the parent: EndIsQuiet *)
(*   WakeTwice    the word wakes a parent that the last turn's own        *)
(*                message woke: OneWake                                   *)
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
(*   JoinedQuiet  a turn of its own that a message joined is told quietly *)
(*                as well: JoinedToldOnce                                 *)
(*   JoinUnread   a message that joined a turn of its own is not read in  *)
(*                it, so its answer goes again as the word: WordIsNews    *)
(*   ReportAgain  the word holds the report: ReportToldOnce               *)
(*   ReportCloses the report stands for the reply to a message that is    *)
(*                not answered yet: Heard                                 *)
(*   FailureWaits a notice of a failure is stored as news: FailureWakes   *)
(*   ReplyWaits   a reply with no work open is news: ReplyNewsHasEnd      *)
(*   WordWaits    a word is news to a parent that heard nothing since it  *)
(*                asked: SilentEndWakes                                   *)
(*   NameDue      a word names a row that has not gone in: NamedIsHeld    *)
(*   EndCarries   the end carries a word whose reply the parent has not  *)
(*                got: CarriedIsHeld                                     *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Msgs,         \* the parent's messages, 1..n, sent in order
    MaxWork,      \* pieces of background work the delegate starts
    MaxRuns,      \* runs of its own it starts, which no turn waits for
    MaxOthers,    \* messages somebody else sends it
    MaxRestarts,  \* restarts of the framework
    Says,         \* what a turn may send the parent itself, waking it: "no" message, its reply's
                  \* "same" text, or "other" words; or it sends none, and the report with its
                  \* reply's text is "held" by the parent, or "due" to it
    Mutes,        \* the parent's messages sent with `wake: false`
    Early,        \* message 1 joined the brief's turn, which ended with work open; then the report came
    Break

ASSUME Break \in {"none", "AnswerWaits", "OverTurn", "OverWork", "OverRun", "OverMail", "OwnOnly",
                  "LastQuiet", "PersonWakes", "DebtStays", "KeepOlder", "SendBoth", "MemoryDebt",
                  "ClearLater", "ExitSilent", "NoBound", "OverUntold", "MuteOwes", "EndWakes",
                  "WakeTwice", "JoinedQuiet", "JoinUnread", "ReportAgain", "ReportCloses",
                  "FailureWaits", "ReplyWaits", "WordWaits", "NameDue", "EndCarries"}
ASSUME Early \in BOOLEAN /\ (Early => 1 \in Msgs \ Mutes)
ASSUME Says \subseteq {"no", "same", "other", "held", "due"} /\ Says # {} /\ Mutes \subseteq Msgs

VARIABLES
    log,      \* the turns after the report, in order: who began it, the parent's messages in it,
              \* whether it ended (with a reply), what the delegate sent its parent itself
    alive,    \* the process runs
    ended,    \* the parent ended the delegate itself
    work,     \* background work is open
    run,      \* a run of its: "none", "open", or "untold" (over, its notice not yet stored)
    sent,     \* how many messages the parent has sent
    due,      \* the parent's messages not yet in
    others,   \* somebody else's messages, a run's notice included: sent, and not yet in
    starts,   \* pieces of work and runs begun
    rows,     \* Mailbox's rows to the parent
    owed,     \* Mailbox's: the messages the parent is owed a word for
    past,     \* Delegates' memory: the bound passed with work open
    paid,     \* Delegates' memory, ClearLater's alone: the debt whose word it stored
    restarts,
    words,    \* history: words and notices stored for each message
    debts,    \* history: the messages that ever had a debt
    closed    \* history: the messages whose debt was read at rest with nothing after the reply

delegate == <<log, alive, ended, work, run, sent, due, others, starts>>
memory == <<past, paid>>
history == <<words, debts, closed>>
vars == <<delegate, rows, owed, memory, restarts, history>>

Last == Len(log)
Running == Last > 0 /\ alive /\ ~log[Last].ended
Turn(by, ms) == [by |-> by, ms |-> ms, ended |-> FALSE, said |-> "no"]
Max(S) == CHOOSE x \in S : \A y \in S : x >= y
Row(k, m, i) == [k |-> k, m |-> m, i |-> i, w |-> "now"]
As(r, news) == [r EXCEPT !.w = IF news THEN "news" ELSE "now"]

-----------------------------------------------------------------------------
(* The parent, somebody else, and the delegate *)

Send ==
    /\ sent + 1 \in Msgs
    /\ sent' = sent + 1 /\ due' = due \cup {sent + 1}
    /\ alive   \* a message to a process that ended is refused
    /\ UNCHANGED <<log, alive, ended, work, run, others, starts, rows, owed, memory, restarts, history>>

OtherSends ==
    /\ alive /\ others.sent < MaxOthers
    /\ others' = [sent |-> others.sent + 1, due |-> others.due + 1]
    /\ UNCHANGED <<log, alive, ended, work, run, sent, due, starts, rows, owed, memory, restarts, history>>

\* A waking message goes in, the oldest first: it begins a turn, or joins the one that runs. It
\* carries every message sent with `wake: false`, which begins no turn itself.
Take(m) ==
    /\ alive /\ m \in due \ Mutes /\ (\A x \in due \ Mutes : m <= x)
    /\ due' = due \ ({m} \cup Mutes)
    /\ LET in == {m} \cup (due \cap Mutes)
       IN log' = IF Running THEN [log EXCEPT ![Last].ms = @ \cup in] ELSE Append(log, Turn("parent", in))
    /\ past' = FALSE
    /\ UNCHANGED <<alive, ended, work, run, sent, others, starts, rows, owed, paid, restarts, history>>

MuteTaken(m) ==
    /\ Running /\ m \in due \cap Mutes /\ due' = due \ {m}
    /\ log' = [log EXCEPT ![Last].ms = @ \cup {m}]
    /\ UNCHANGED <<alive, ended, work, run, sent, others, starts, rows, owed, memory, restarts, history>>

OtherTaken ==
    /\ alive /\ others.due > 0 /\ others' = [others EXCEPT !.due = @ - 1]
    /\ log' = IF Running THEN log ELSE Append(log, Turn("other", {}))
    /\ past' = FALSE
    /\ UNCHANGED <<alive, ended, work, run, sent, due, starts, rows, owed, paid, restarts, history>>

StartWork ==
    /\ Running /\ ~work /\ starts.work < MaxWork
    /\ work' = TRUE /\ starts' = [starts EXCEPT !.work = @ + 1]
    /\ UNCHANGED <<log, alive, ended, run, sent, due, others, rows, owed, memory, restarts, history>>

\* The work ends: its notice wakes an idle delegate, or joins the turn that runs.
WorkEnds ==
    /\ alive /\ work /\ work' = FALSE
    /\ log' = IF Running THEN log ELSE Append(log, Turn("own", {}))
    /\ past' = FALSE
    /\ UNCHANGED <<alive, ended, run, sent, due, others, starts, rows, owed, paid, restarts, history>>

StartRun ==
    /\ Running /\ run = "none" /\ starts.run < MaxRuns
    /\ run' = "open" /\ starts' = [starts EXCEPT !.run = @ + 1]
    /\ UNCHANGED <<log, alive, ended, work, sent, due, others, rows, owed, memory, restarts, history>>

RunEnds ==
    /\ run = "open" /\ run' = "untold"
    /\ UNCHANGED <<log, alive, ended, work, sent, due, others, starts, rows, owed, memory, restarts,
                   history>>

\* The part that held the run stores its end as a message to the delegate, a write of its own. One
\* to a process that ended is refused, and nothing is owed.
RunTold ==
    /\ run = "untold" /\ run' = "none"
    /\ others' = IF alive THEN [others EXCEPT !.due = @ + 1] ELSE others
    /\ UNCHANGED <<log, alive, ended, work, sent, due, starts, rows, owed, memory, restarts, history>>

TurnEnds ==
    /\ Running
    /\ \E s \in Says : log' = [log EXCEPT ![Last].ended = TRUE, ![Last].said = s]
    /\ UNCHANGED <<alive, ended, work, run, sent, due, others, starts, rows, owed, memory, restarts,
                   history>>

\* What the parent's end makes of a row to it: a word that names a reply it holds is carried.
Had(r) ==
    IF r.k = "named" \/ (Break = "EndCarries" /\ r.k = "word") THEN [r EXCEPT !.k = "had"] ELSE r

\* The parent ends the delegate, whatever work is open: only between turns, with no message to it.
End ==
    /\ alive /\ ~Running /\ Last > 0 /\ due \subseteq Mutes /\ others.due = 0
    /\ alive' = FALSE /\ ended' = TRUE /\ due' = {}
    /\ rows' = {Had(r) : r \in rows}
    /\ UNCHANGED <<log, work, run, sent, others, starts, owed, memory, restarts, history>>

\* The process ends at any moment. A message not yet in is settled with its sender told, by
\* Mailbox's own rule (F-556), so none is due.
Exit ==
    /\ alive /\ alive' = FALSE /\ due' = {} /\ others' = [others EXCEPT !.due = 0]
    /\ UNCHANGED <<log, ended, work, run, sent, starts, rows, owed, memory, restarts, history>>

-----------------------------------------------------------------------------
(* The framework *)

Answered == {r.m : r \in {r \in rows : r.k \in {"reply", "gone"}}}

\* The turn whose reply is the report.
Reported(i) == Row("report", 0, i) \in rows

\* The parent's messages in a turn that is over, not yet answered.
Unanswered ==
    {m \in Msgs \ (Answered \cup (IF Break = "MuteOwes" THEN {} ELSE Mutes)) :
        \E i \in 1..Last :
            /\ m \in log[i].ms /\ (log[i].ended \/ ~alive)
            /\ ~(Break = "ReportCloses" /\ \E j \in i..Last : Reported(j))}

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
            THEN /\ rows' = rows \cup {As(Row("reply", m, i),
                                              (alive /\ work /\ i = Last) \/ Break = "ReplyWaits")}
                 /\ owed' = older \cup {m} /\ debts' = debts \cup {m}
            ELSE /\ rows' = rows \cup {As(Row("gone", m, i), Break = "FailureWaits")}
                 /\ owed' = older /\ UNCHANGED debts
    /\ paid' = 0
    /\ UNCHANGED <<delegate, past, restarts, words, closed>>

ToldOf(i) ==
    {r \in rows : r.i = i /\ r.k \in {"quiet", "word", "named", "hushed", "notice", "carried", "had"}}

\* Nothing came after what the parent heard for m: the last turn answered it, or is the report.
Done(m) ==
    \/ m \in log[Last].ms /\ ~(Break = "JoinUnread" /\ log[Last].by = "own")
    \/ Reported(Last) /\ Break # "ReportAgain"

\* A turn of its own, over and with no message in it, is told quietly, after the answers; the
\* last one waits while a debt is open, since the word will hold it.
Quiet(i) ==
    /\ Unanswered = {}
    /\ log[i].by = "own" /\ log[i].ended /\ ~Reported(i)
    /\ log[i].ms = {} \/ Break = "JoinedQuiet"
    /\ Row("quiet", 0, i) \notin rows
    /\ Break = "LastQuiet" \/ (ToldOf(i) = {} /\ (i < Last \/ owed = {}))
    /\ rows' = rows \cup {Row("quiet", 0, i)}
    /\ UNCHANGED <<delegate, owed, memory, restarts, history>>

AtRest ==
    /\ alive /\ Last > 0 /\ Unanswered = {}
    /\ ~Running \/ Break = "OverTurn"
    /\ ~work \/ Break = "OverWork"
    /\ run # "open" \/ Break = "OverRun"
    /\ run # "untold" \/ Break = "OverUntold"
    /\ (due \subseteq Mutes /\ others.due = 0) \/ Break = "OverMail"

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
    /\ m \in owed /\ m \notin closed /\ AtRest /\ Done(m)
    /\ closed' = closed \cup {m}
    /\ owed' = IF Break = "DebtStays" THEN owed ELSE owed \ {m}
    /\ UNCHANGED <<delegate, rows, memory, restarts, words, debts>>

\* A message of the delegate's own woke the parent since m went in.
SaidSince(m) == \E i \in TurnOf(m)..Last : log[i].said \in {"same", "other"}

Word(m) ==
    /\ m \in owed /\ paid # m /\ AtRest /\ ~Done(m)
    /\ ~(Break = "OwnOnly" /\ log[Last].by = "other")
    /\ LET said == log[Final].said
           k == IF said = "same" /\ Break # "SendBoth" THEN "carried"
                ELSE IF said = "other" /\ Break # "WakeTwice" THEN "hushed"
                ELSE IF said = "held" \/ (said = "due" /\ Break = "NameDue") THEN "named"
                ELSE IF said = "due" THEN "carried" ELSE "word"
           news == k = "named" \/ (k = "word" /\ (SaidSince(m) \/ Break = "WordWaits"))
       IN Pay(m, As(Row(k, m, Final), news))

\* The notice in the word's place, with the last reply, or none (0) when that turn was told
\* quietly before: a turn that somebody else began closed it, and then the process ended.
Notice(m) ==
    As(Row("notice", m, IF ToldOf(Final) = {} THEN Final ELSE 0), Break = "FailureWaits")

\* The process is gone, and the delegate had gone on: the notice, unless the parent ended it.
Gone(m) ==
    /\ m \in owed /\ paid # m /\ ~alive /\ Unanswered = {} /\ Break # "ExitSilent"
    /\ IF (ended /\ Break # "EndWakes") \/ (Done(m) /\ ~work /\ run = "none")
         THEN /\ owed' = owed \ {m} /\ closed' = closed \cup {m}
              /\ UNCHANGED <<delegate, rows, memory, restarts, words, debts>>
         ELSE Pay(m, Notice(m))

\* Work stays open past the bound, counted in memory from Delegates' first read of the ended
\* turn; the time a run of its is open does not count (F-722).
Bounded == owed # {} /\ alive /\ ~Running /\ work /\ run = "none" /\ Unanswered = {}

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

\* With `Early` the log begins with the brief's turn, message 1 in it, and the report's turn, one of
\* the delegate's own. The report is stored, and the reply to message 1 may still be to come.
Init ==
    /\ log = IF Early THEN <<[Turn("parent", {1}) EXCEPT !.ended = TRUE],
                             [Turn("own", {}) EXCEPT !.ended = TRUE]>>
                      ELSE <<>>
    /\ alive = TRUE /\ ended = FALSE /\ work = FALSE /\ run = "none"
    /\ sent = (IF Early THEN 1 ELSE 0) /\ due = {} /\ others = [sent |-> 0, due |-> 0]
    /\ starts = [work |-> 0, run |-> 0]
    /\ rows = IF Early THEN {Row("report", 0, 2)} ELSE {}
    /\ owed = {} /\ past = FALSE /\ paid = 0 /\ restarts = 0
    /\ words = [m \in Msgs |-> 0] /\ debts = {} /\ closed = {}

Steps ==
    \/ \E m \in Msgs : Answer(m) \/ Close(m) \/ Word(m) \/ Gone(m) \/ Overdue(m)
    \/ \E i \in 1..Last : Quiet(i)
    \/ Clear \/ PersonWakes

Next ==
    \/ Send \/ OtherSends \/ (\E m \in Msgs : Take(m) \/ MuteTaken(m)) \/ OtherTaken
    \/ StartWork \/ WorkEnds \/ StartRun \/ RunEnds \/ RunTold \/ TurnEnds \/ End \/ Exit
    \/ Steps \/ BoundPasses \/ Restart

\* Nothing makes background work end, nor a process live on. A run ends by its own bound.
Fairness ==
    /\ WF_vars(TurnEnds) /\ WF_vars(RunEnds) /\ WF_vars(RunTold) /\ WF_vars(OtherTaken)
    /\ WF_vars(\E m \in Msgs : Take(m))
    /\ WF_vars(Steps) /\ WF_vars(BoundPasses)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

Kinds == {"reply", "gone", "quiet", "word", "named", "hushed", "notice", "carried", "had", "report"}
TypeOK ==
    /\ \A r \in rows : r.k \in Kinds /\ r.m \in Msgs \cup {0} /\ r.i \in 0..Last
                        /\ r.w \in {"now", "news"}
    /\ owed \subseteq debts /\ debts \subseteq Answered /\ closed \subseteq debts
    /\ paid \in owed \cup {0}

\* The reply to a parent's message waits for nothing the delegate still does.
AnswerNow == Unanswered # {} => \E m \in Msgs : CanAnswer(m)

New(k) == {r \in rows' \ rows : r.k = k}

Words == New("word") \cup New("named") \cup New("hushed") \cup New("carried")

\* The debt of a delegate that lives ends only at rest, by a word or with none.
Rests == Words # {} \/ (alive /\ closed' # closed)
RestTurnEnded == [][Rests => ~Running]_vars
RestNoWork == [][Rests => ~work]_vars
RestNoRun == [][Rests => run # "open"]_vars
RestNoUntold == [][Rests => run # "untold"]_vars
RestNoMail == [][Rests => due \subseteq Mutes /\ others.due = 0]_vars

\* A word holds the reply of the last turn there is, whoever began it.
WordIsLast == [][\A r \in Words : r.i = Last]_vars

\* One word or notice a message, across restarts, and one debt at most.
OneWord == \A m \in Msgs : words[m] <= 1
OneDebt == Cardinality(owed) <= 1

\* A turn told by the word, or by the notice in its place, is not told quietly too.
LastToldOnce == \A i \in 1..Last : Cardinality(ToldOf(i)) <= 1

\* A turn whose reply answered a message is not told as one of the delegate's own (F-950).
JoinedToldOnce == \A r \in rows : r.k = "quiet" => log[r.i].ms = {}

\* A word is not the answer the parent has already, nor the report. The notice in the word's place
\* names what came last, whatever that was.
WordKinds == {"word", "named", "hushed", "carried", "had"}
WordIsNews == \A r \in rows : r.k \in WordKinds => r.m \notin log[r.i].ms
ReportToldOnce == \A r \in rows : r.k \in WordKinds \cup {"quiet"} => ~Reported(r.i)

\* A word or a notice answers a debt: a turn that somebody else began wakes nobody owed nothing.
WakesOnlyOwed == [][\A r \in New("word") \cup New("notice") : r.m \in owed]_vars

\* Once read at rest with nothing after the reply, a message brings no later word.
SettledStays == \A m \in closed : words[m] = 0

\* A text the delegate sent itself, or that the report holds, is not sent again.
OneCopy == \A r \in rows : r.k \in {"word", "hushed"} => log[r.i].said \notin {"same", "held", "due"}

\* A word names only a row that has gone in, so its text is never lost (F-1033).
NamedIsHeld == \A r \in rows : r.k = "named" => log[r.i].said = "held"

\* The end carries a word only when the parent holds its reply (F-1084).
CarriedIsHeld == \A r \in rows : r.k = "had" => log[r.i].said = "held"

\* The last turn's own message woke the parent: the word does not wake it again.
OneWake == \A r \in rows : r.k = "word" => log[r.i].said # "other"

\* What says that something failed wakes the parent, as the report does (F-1033).
FailureWakes == \A r \in rows : r.k \in {"gone", "notice", "report"} => r.w = "now"

\* A reply is news only while the delegate has work open, whose end the debt still tells.
ReplyNewsHasEnd == [][\A r \in New("reply") : r.w = "news" => alive /\ work /\ r.m \in owed']_vars

\* The end of the work wakes a parent that no message of the delegate's own woke since it asked.
SilentEndWakes ==
    \A r \in rows : r.k = "word" /\ r.w = "news" =>
        \E i \in TurnOf(r.m)..r.i : log[i].said \in {"same", "other"}

\* A message that asks for no reply makes no debt.
MuteNoDebt == debts \cap Mutes = {}

\* The parent that ended the delegate itself is told nothing of it.
EndIsQuiet == [][ended => New("word") \cup New("notice") = {}]_vars

\* A debt's end: a word, the notice or the carried row; closed with nothing after the reply; or
\* a newer message answered.
Paid(m) == words[m] > 0 \/ m \in closed \/ \E n \in Answered : n > m

\* A message in a turn gets an answer of its own, whatever else the parent hears.
Heard == \A m \in Msgs \ Mutes : (\E i \in 1..Last : m \in log[i].ms) ~> m \in Answered

OwedIsPaid == \A m \in Msgs : (m \in debts) ~> Paid(m)
DebtSurvives == \A m \in debts : m \in owed \/ Paid(m)
GoneTold == \A m \in Msgs : (m \in debts /\ ~alive) ~> Paid(m)
BoundTold == \A m \in Msgs : (m \in debts /\ work) ~> (Paid(m) \/ ~work)

=============================================================================
