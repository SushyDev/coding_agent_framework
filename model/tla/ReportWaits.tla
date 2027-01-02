----------------------------- MODULE ReportWaits -----------------------------
(***************************************************************************)
(* The app's word that what a delegate's turn hands up asks nothing of its *)
(* parent (F-1104).                                                        *)
(*                                                                         *)
(* An app may finish a delegate's work by itself, as with a test run that  *)
(* lands the unit when it is green. So it says of the turn that runs that *)
(* its report and its replies may wait, and until when. Such a row is      *)
(* news: it goes in with the next row that wakes the parent, or wakes it   *)
(* alone at that time. Every other row wakes as before.                    *)
(*                                                                         *)
(* The word names one turn, so it needs no end: a later turn is not that   *)
(* one. It lies in the delegate's own row in Delegates' table, and a       *)
(* restart keeps it. Delegates reads a turn that ended some time later, in *)
(* order (Read). It decides then whether the row waits, and stores that    *)
(* with the report it holds, as the store in Mailbox (Hand) may come after *)
(* a restart. Read and Hand are one step for a reply, which is less.       *)
(*                                                                         *)
(* A turn that ended with an error wakes, and so does all that is read     *)
(* once the process is gone: nobody knows what such a process left undone. *)
(* A message, an ask and a notice of the framework never ask for the word, *)
(* so they are not here.                                                   *)
(*                                                                         *)
(* The app may take the word back, as when its run ended red. That is two  *)
(* writes of two parts: Delegates forgets the word and what it decided by  *)
(* it (Back), then Mailbox makes the rows that wait due at once (Woken).   *)
(* One process does both, and hands no row between them. A restart may cut *)
(* them. The app gets no answer then, so it asks again, and the word's     *)
(* time, which stays in the row, still finds the rows.                     *)
(*                                                                         *)
(* The parent's `end` takes a waiting report into its answer. The sweep of *)
(* an idle delegate (Clean) waits until each of its rows is in.            *)
(*                                                                         *)
(* Models `Delegates.report_waits/3`, `Delegates.report_wakes/2`,          *)
(* `Delegates`' `finish` and `hand`, `Mailbox`'s `news_until` and          *)
(* `Mailbox.wake_news/4`. A row's delivery is Delivery.tla's, where        *)
(* NewsDue may come at any moment, so it covers a time of the row's own.   *)
(* Which other rows are news is Owed.tla's and Carried.tla's.              *)
(*                                                                         *)
(* Left abstract: how a turn is known (the time it began), and a turn that *)
(* hands up nothing, whose work is open. A row whose parent has no process *)
(* is given up by the deliver bound (Delivery.tla), from its time on.      *)
(*                                                                         *)
(* Break: "none" is the design. Each other value has a                     *)
(* Break_ReportWaits_<value>.cfg, which names the one rule that must fail: *)
(*   Outlives     the word counts for each turn after its own: OneTurn     *)
(*   Backdated    ... for a turn that had ended before it: OneTurn         *)
(*   FailureWaits a turn that failed hands up news: FailureWakes           *)
(*   GoneWaits    ... or a process that is gone: GoneWakes                 *)
(*   MemoryWord   the word is held in memory alone: WordStays              *)
(*   MemoryTime   the row's own time is held in memory alone: Heard        *)
(*   NoLatest     a row has no time of its own: Heard                      *)
(*   CommonBound  the bound of all news wakes the row: NotBefore           *)
(*   BackLeaves   a word taken back leaves a row waiting: BackWakes        *)
(*   HeldKeeps    ... or a held report that will wait: BackWakes           *)
(*   EndDrops     the end settles a waiting report untold: NothingLost     *)
(*   EndTwice     the end tells it and leaves it due: OnceOnly             *)
(*   CleanEarly   the delegate is cleaned away under it: CleanAfter        *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    MaxTurns,     \* turns of the delegate, the first one the report's
    MaxWords,     \* words the app says
    MaxRestarts,  \* restarts of the framework
    Break

ASSUME Break \in {"none", "Outlives", "Backdated", "FailureWaits", "GoneWaits", "MemoryWord",
                  "MemoryTime", "NoLatest", "CommonBound", "BackLeaves", "HeldKeeps", "EndDrops",
                  "EndTwice", "CleanEarly"}

Turns == 1..MaxTurns

VARIABLES
    turn,     \* the last turn that began
    running,  \* it runs
    alive,    \* the delegate's process runs
    failed,   \* the turns that ended with an error, or were cut
    word,     \* Delegates' row: the turn whose rows wait, or 0
    time,     \* Delegates' row: the turn of the last word, by which its rows are found, or 0
    held,     \* Delegates' row: what was read of a turn and not yet stored in Mailbox
    row,      \* Mailbox's row of each turn: where it is, and whether it waits
    late,     \* the turns whose latest time has passed
    back,     \* the app takes the word back: "no", or "half" between the two writes
    given,    \* how often the parent got each turn's row
    ended,    \* the parent ended the delegate
    clean,    \* the delegate was cleaned away
    count,    \* words said, restarts made
    said,     \* history: the turns that the app said a word of and did not take back
    wentGone  \* history: the turns read once the process was gone

vars == <<turn, running, alive, failed, word, time, held, row, late, back, given, ended, clean,
          count, said, wentGone>>
delegate == <<turn, running, alive, failed>>
store == <<word, time>>
parent == <<given, ended, clean>>
history == <<said, wentGone>>

None == [st |-> "none", news |-> FALSE]
Over(t) == t < turn \/ (t = turn /\ (~running \/ ~alive))

-----------------------------------------------------------------------------
(* The delegate *)

Begin ==
    /\ alive /\ ~running /\ ~ended /\ turn < MaxTurns
    /\ turn' = turn + 1 /\ running' = TRUE
    /\ UNCHANGED <<alive, failed, store, held, row, late, back, parent, count, history>>

TurnEnds ==
    /\ alive /\ running /\ running' = FALSE
    /\ failed' \in {failed, failed \cup {turn}}
    /\ UNCHANGED <<turn, alive, store, held, row, late, back, parent, count, history>>

\* The process ends at any moment. A turn that runs is cut.
Exit ==
    /\ alive /\ ~ended /\ alive' = FALSE /\ running' = FALSE
    /\ failed' = IF running THEN failed \cup {turn} ELSE failed
    /\ UNCHANGED <<turn, store, held, row, late, back, parent, count, history>>

-----------------------------------------------------------------------------
(* The app *)

\* A word of the turn that runs. With none running it is refused.
Say ==
    /\ alive /\ back = "no" /\ count.words < MaxWords
    /\ running \/ (Break = "Backdated" /\ turn > 0)
    /\ word' = turn /\ time' = turn
    /\ said' = IF running THEN said \cup {turn} ELSE said
    /\ count' = [count EXCEPT !.words = @ + 1]
    /\ UNCHANGED <<delegate, held, row, late, back, parent, wentGone>>

\* The first write: no row of the word's turn will wait from now on.
Back ==
    /\ time # 0 /\ back = "no" /\ time \in said
    /\ back' = "half" /\ word' = 0
    /\ held' = [t \in Turns |-> IF t = time /\ Break # "HeldKeeps"
                                  THEN [held[t] EXCEPT !.news = FALSE] ELSE held[t]]
    /\ UNCHANGED <<delegate, time, row, late, parent, count, history>>

\* The second write: a row of it that waits is due at once.
Woken ==
    /\ back = "half" /\ back' = "no" /\ said' = said \ {time}
    /\ row' = [row EXCEPT ![time].news = @ /\ Break = "BackLeaves"]
    /\ UNCHANGED <<delegate, store, held, late, parent, count, wentGone>>

-----------------------------------------------------------------------------
(* The framework *)

Waits(t) ==
    /\ \/ word = t
       \/ Break = "Outlives" /\ word # 0 /\ word <= t
    /\ t \notin failed \/ Break = "FailureWaits"
    /\ alive \/ Break = "GoneWaits"

\* Delegates reads the oldest turn that is over, and decides of its row in the same write.
Read(t) ==
    /\ back = "no" /\ Over(t) /\ held[t].st = "none" /\ \A u \in Turns : u < t => held[u].st # "none"
    /\ held' = [held EXCEPT ![t] = [st |-> "held", news |-> Waits(t)]]
    /\ wentGone' = IF alive THEN wentGone ELSE wentGone \cup {t}
    /\ UNCHANGED <<delegate, store, row, late, back, parent, count, said>>

\* Mailbox stores the row. A row whose time has passed by then does not wait.
Hand(t) ==
    /\ back = "no" /\ held[t].st = "held"
    /\ held' = [held EXCEPT ![t].st = "handed"]
    /\ row' = [row EXCEPT ![t] = [st |-> "due", news |-> held[t].news]]
    /\ UNCHANGED <<delegate, store, late, back, parent, count, history>>

\* The clock reaches the time that the app gave for turn t.
Passes(t) ==
    /\ t \in said /\ t \notin late /\ late' = late \cup {t}
    /\ UNCHANGED <<delegate, store, held, row, back, parent, count, history>>

\* Mailbox's timer at the row's own time.
Latest(t) ==
    /\ row[t].st = "due" /\ row[t].news /\ Break # "NoLatest"
    /\ t \in late \/ Break = "CommonBound"
    /\ ~(Break = "MemoryTime" /\ count.restarts > 0)
    /\ row' = [row EXCEPT ![t].news = FALSE]
    /\ UNCHANGED <<delegate, store, held, late, back, parent, count, history>>

Given(S) ==
    /\ row' = [t \in Turns |-> IF t \in S THEN [st |-> "in", news |-> FALSE] ELSE row[t]]
    /\ given' = [t \in Turns |-> IF t \in S THEN given[t] + 1 ELSE given[t]]

Due == {t \in Turns : row[t].st = "due"}

\* A row that wakes the parent takes along what is due with it.
Deliver ==
    /\ \E t \in Due : ~row[t].news
    /\ Given(Due)
    /\ UNCHANGED <<delegate, store, held, late, back, ended, clean, count, history>>

\* So does a row of somebody else's. None may ever come.
Carried ==
    /\ Due # {} /\ Given(Due)
    /\ UNCHANGED <<delegate, store, held, late, back, ended, clean, count, history>>

\* The parent ends the delegate between two turns, once the report is stored. Its answer has a
\* report that is still due, whether it waits or not.
End ==
    /\ ~ended /\ ~running /\ held[1].st = "handed" /\ \A t \in Turns : Over(t) => held[t].st = "handed"
    /\ ended' = TRUE /\ alive' = FALSE
    /\ IF row[1].st # "due" THEN UNCHANGED <<row, given>>
       ELSE IF Break = "EndDrops" THEN row' = [row EXCEPT ![1] = [st |-> "lost", news |-> FALSE]] /\ UNCHANGED given
       ELSE IF Break = "EndTwice" THEN given' = [given EXCEPT ![1] = @ + 1] /\ UNCHANGED row
       ELSE Given({1})
    /\ UNCHANGED <<turn, running, failed, store, held, late, back, clean, count, history>>

\* The framework ends and forgets a delegate at rest whose rows are all in.
Clean ==
    /\ ~clean /\ ~running /\ turn > 0 /\ \A t \in Turns : Over(t) => held[t].st = "handed"
    /\ Due = {} \/ Break = "CleanEarly"
    /\ clean' = TRUE /\ ended' = TRUE /\ alive' = FALSE
    /\ UNCHANGED <<turn, running, failed, store, held, row, late, back, given, count, history>>

\* A restart cuts a take-back between its two writes, and the app asks again (Back).
Restart ==
    /\ count.restarts < MaxRestarts /\ count' = [count EXCEPT !.restarts = @ + 1]
    /\ back' = "no"
    /\ word' = IF Break = "MemoryWord" THEN 0 ELSE word
    /\ UNCHANGED <<delegate, time, held, row, late, parent, history>>

-----------------------------------------------------------------------------

Init ==
    /\ turn = 0 /\ running = FALSE /\ alive = TRUE /\ failed = {}
    /\ word = 0 /\ time = 0 /\ held = [t \in Turns |-> None] /\ row = [t \in Turns |-> None]
    /\ late = {} /\ back = "no" /\ given = [t \in Turns |-> 0] /\ ended = FALSE /\ clean = FALSE
    /\ count = [words |-> 0, restarts |-> 0] /\ said = {} /\ wentGone = {}

Next ==
    \/ Begin \/ TurnEnds \/ Exit \/ Say \/ Back \/ Woken \/ Deliver \/ Carried \/ End \/ Clean
    \/ Restart \/ \E t \in Turns : Read(t) \/ Hand(t) \/ Passes(t) \/ Latest(t)

\* No other row need come for the parent, and neither the app nor the parent need act.
Fairness ==
    /\ WF_vars(TurnEnds) /\ WF_vars(Woken) /\ WF_vars(Deliver)
    /\ \A t \in Turns : WF_vars(Read(t)) /\ WF_vars(Hand(t)) /\ WF_vars(Passes(t)) /\ WF_vars(Latest(t))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ turn \in 0..MaxTurns /\ word \in 0..turn /\ time \in 0..turn /\ back \in {"no", "half"}
    /\ \A t \in Turns : /\ held[t].st \in {"none", "held", "handed"}
                        /\ row[t].st \in {"none", "due", "in", "lost"}
                        /\ (row[t].st # "none") <=> (held[t].st = "handed")

Waiting == {t \in Turns : row[t].st = "due" /\ row[t].news}

\* A row waits only by a word said while its own turn ran.
OneTurn == Waiting \subseteq said

\* A turn that failed wakes the parent, and so does all that is read of a process that is gone.
FailureWakes == Waiting \cap failed = {}
GoneWakes == Waiting \cap wentGone = {}

\* The word holds until it is taken back: the row that it speaks of waits.
WordHolds ==
    \A t \in said \ (failed \cup wentGone) :
        held[t].st = "held" /\ back = "no" /\ time = t /\ word = t => held[t].news
WordStays == [][\A t \in said' : word = t /\ time' = t /\ back' = "no" /\ back = "no" => word' = t]_vars

\* A row that waits wakes the parent by itself only at its own time, or when the word is taken back.
NotBefore ==
    [][\A t \in Waiting : row'[t].st = "due" /\ ~row'[t].news => t \in late \/ back = "half"]_vars

\* Once the word is taken back, no row of its turn waits, nor will.
BackWakes == [][Woken => ~row'[time].news /\ ~held'[time].news]_vars

NothingLost == \A t \in Turns : row[t].st # "lost"
OnceOnly == \A t \in Turns : given[t] <= 1
CleanAfter == clean => Due = {}

\* What each turn hands up reaches the parent, with no row of somebody else's.
Heard == \A t \in Turns : held[t].st = "held" ~> given[t] > 0

=============================================================================
