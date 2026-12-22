------------------------------- MODULE Ending -------------------------------
(***************************************************************************)
(* The guaranteed end of a delegate (F-753). Fifteen units since F-104     *)
(* each fixed one case of an end that was refused or timed out. The cause *)
(* was the same each time: an end checked the delegate's state and then   *)
(* acted, inline, in the one busy `Delegates` process. A state the checks *)
(* did not foresee refused it; a slow read timed it out into nothing.     *)
(*                                                                         *)
(* Here an end is a row first. Each way to end a delegate writes one      *)
(* `ending` row in one bounded step and answers at once:                   *)
(*   finish  the delegate's own tool: its final report is the call's      *)
(*           argument, stored in the same step as the row;                 *)
(*   end     a parent's end of one delegate, and purge, its end of each    *)
(*           of its delegates, one answer per delegate;                    *)
(*   force   the operator's end, of any delegate;                          *)
(*   reaper  the framework's end of a delegate idle `end_bound:` past the *)
(*           stored time of its brief's turn end or of the last row        *)
(*           delivered to it, whichever is later.                          *)
(* An end answers ok with the row, or refused, and never unknown          *)
(* (NoUnknown): the step writes one row and calls no other process. The   *)
(* only refusal is a parent's end of a delegate whose turn reads running  *)
(* (RefusedOnlyWorking). Nothing else refuses it: not its report, not a   *)
(* row open to it, not a screen or a state the framework cannot read.     *)
(*                                                                         *)
(* A carrier, apart from `Delegates`, then finishes each `ending` row:    *)
(*   1. tells `Mailbox`, which marks no row sending to the delegate from  *)
(*      then on, ends each row queued to it and tells its sender that it  *)
(*      will never be delivered (Accounted); the row is then `marked`;    *)
(*   2. saves a report it can read and has not taken, or notes that it    *)
(*      could not read it (ReportSavedFirst);                              *)
(*   3. ends the process by its pid and start time, SIGTERM and then       *)
(*      SIGKILL after a bound, with no read of its screen: a start        *)
(*      dialog, an unreadable screen and an idle prompt end alike;         *)
(*   4. settles a row left sending when the process ended, and tells its  *)
(*      sender;                                                            *)
(*   5. settles the ending row `ended` once the process is gone, no row to *)
(*      it is open, and its report is delivered or noted.                  *)
(* Each step reads the durable state and does nothing twice, so the       *)
(* carrier may stop at any point and a sweep, at start and on a timer,    *)
(* takes every open ending row up again (EndingEnds). Until step 1 a row  *)
(* can still go out, since the ending row is not `Mailbox`'s; so a turn   *)
(* can start after the row is written. Such a turn runs until it ends or  *)
(* a bound passes; only then, or when the delegate said finish, or the    *)
(* operator forced it, or its state could not be read, does the end cut  *)
(* a turn (NoCutUnlessAllowed).                                            *)
(*                                                                         *)
(* Models these parts of CodingAgentFramework, as F-753 plans them:       *)
(*   Endings    its `ending` row's write, its carrier, its sweep;          *)
(*   MCP        the tools `finish`, `end` and `purge`, and the operator's  *)
(*              forced end;                                                *)
(*   Mailbox    no delivery once told of an ending row, and the         *)
(*              rows it ends to it, each sender told;                      *)
(*   Delegates  the reaper (`own_end/3`), from stored times only.          *)
(*                                                                         *)
(* Left abstract: which delegate (one is modeled; purge writes one row per *)
(* delegate, each alone); the delivery of the report to the parent        *)
(* (`Mailbox`, Delivery.tla); the bounds' lengths. A process ends after    *)
(* its SIGKILL, so step 3 is one step. `Readable` is whether the turn's    *)
(* state can be read; when it cannot, an end treats it as idle.            *)
(*                                                                         *)
(* Fairness: the carrier's steps, `Mailbox`'s delivery of a row already    *)
(* sending, the clock and the sweep happen while they stay possible. A    *)
(* turn need not end (a background command may run for ever), a message   *)
(* may never be sent, the carrier may stop up to MaxCrash times, and a     *)
(* write to the delegate's screen or log can come at any time, for ever.   *)
(*                                                                         *)
(* Break: "none" is the design. Every other value is one wrong step and   *)
(* has a Break_Ending_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Callers,   \* the ways the delegate may be ended in this run
    Readable,  \* the delegate's turn can be read
    Reports,   \* the reports it may have when the run begins
    Turns,     \* the turns it may be in when the run begins
    MaxMsgs,   \* the messages sent to it over the run
    MaxCrash,  \* how often the carrier may stop
    Keep,      \* its parent asked to keep it (`keep:`), so no reaper ends it
    Break      \* "none", or the wrong step (see Breaks)

Breaks == {
    "none",
    "ActsInCall",  \* the call waits for the carrier and answers unknown when it is down
    "OpenRefuses", \* a row open to it refuses the end (the live case of a finished delegate)
    "CutsTurn",    \* the carrier ends a turn a row started, with no bound and no word
    "SignalsFirst",\* the carrier ends the process before it saves the report
    "KeepsQueued", \* the end leaves rows queued to it, their senders never told
    "InMemory",    \* the ending is kept in memory, so a carrier that stops loses it
    "SinceWrite"   \* the reaper counts from the last write to the screen (the field's bug)
}

AllCallers == {"finish", "end", "force", "reaper"}
AllReports == {"none", "readable", "saved", "delivered", "noted"}

ASSUME /\ Callers \subseteq AllCallers /\ Readable \in BOOLEAN
       /\ Reports \subseteq {"none", "readable", "delivered"} /\ Reports # {}
       /\ Turns \subseteq {"idle", "running"} /\ Turns # {}
       /\ MaxMsgs \in Nat /\ MaxCrash \in Nat /\ Keep \in BOOLEAN /\ Break \in Breaks

VARIABLES
    proc,       \* "up" or "gone": the delegate's process
    turn,       \* "idle" or "running": its turn
    report,     \* none, readable (a reply not taken), saved, delivered, noted (see header)
    queued,     \* rows to it queued
    sending,    \* a row to it is on its way into its session
    delivered,  \* rows delivered into its session
    told,       \* rows ended, their senders told
    msgs,       \* rows sent to it over the run
    ending,     \* the ending row: "none"; "written"; "marked", `Mailbox` told; or "ended"
    by,         \* who wrote it: "none" or one of AllCallers
    alive,      \* the carrier runs
    crashes,    \* how often it stopped
    waited,     \* the bound for a turn that runs under an ending row has passed
    due,        \* `end_bound:` has passed since the stored time the reaper counts from
    answer,     \* each caller's answer: "none", "ok", "refused" or "unknown"
    badRefusal, \* ghost: an end was refused while its turn did not read running
    badCut      \* ghost: the carrier ended a turn that ran, with no bound or word for it

vars == <<proc, turn, report, queued, sending, delivered, told, msgs, ending, by, alive,
          crashes, waited, due, answer, badRefusal, badCut>>

TypeOK ==
    /\ proc \in {"up", "gone"} /\ turn \in {"idle", "running"} /\ report \in AllReports
    /\ queued \in 0..MaxMsgs /\ sending \in BOOLEAN /\ delivered \in 0..MaxMsgs
    /\ told \in 0..MaxMsgs /\ msgs \in 0..MaxMsgs
    /\ ending \in {"none", "written", "marked", "ended"} /\ by \in {"none"} \cup AllCallers
    /\ alive \in BOOLEAN /\ crashes \in 0..MaxCrash /\ waited \in BOOLEAN /\ due \in BOOLEAN
    /\ answer \in [Callers -> {"none", "ok", "refused", "unknown"}]
    /\ badRefusal \in BOOLEAN /\ badCut \in BOOLEAN

Init ==
    /\ proc = "up" /\ turn \in Turns /\ report \in Reports
    /\ queued = 0 /\ sending = FALSE /\ delivered = 0 /\ told = 0 /\ msgs = 0
    /\ ending = "none" /\ by = "none" /\ alive = TRUE /\ crashes = 0
    /\ waited = FALSE /\ due = FALSE
    /\ answer = [c \in Callers |-> "none"]
    /\ badRefusal = FALSE /\ badCut = FALSE

-----------------------------------------------------------------------------
(* The delegate, its parent and Mailbox. *)

\* A row to it: to an agent whose end is settled, `Mailbox` ends it at once and tells its sender
\* (F-556), and the same once it is told of an ending row (step 1).
Send ==
    /\ msgs < MaxMsgs
    /\ msgs' = msgs + 1
    /\ IF ending \in {"marked", "ended"} /\ Break # "KeepsQueued"
         THEN told' = told + 1 /\ UNCHANGED queued
         ELSE queued' = queued + 1 /\ UNCHANGED told
    /\ UNCHANGED <<proc, turn, report, sending, delivered, ending, by, alive, crashes, waited,
                   due, answer, badRefusal, badCut>>

\* `Mailbox` marks a row sending until it is told of the ending row (step 1). The row is
\* another part's, so a row can still go out between the row's write and that step.
Deliver ==
    /\ queued > 0 /\ ~sending /\ proc = "up" /\ ending \in {"none", "written"}
    /\ queued' = queued - 1 /\ sending' = TRUE
    /\ UNCHANGED <<proc, turn, report, delivered, told, msgs, ending, by, alive, crashes,
                   waited, due, answer, badRefusal, badCut>>

\* A row on its way goes in and starts a turn. Its stored time is one the reaper counts from.
Arrive ==
    /\ sending /\ proc = "up"
    /\ sending' = FALSE /\ delivered' = delivered + 1 /\ turn' = "running" /\ due' = FALSE
    /\ UNCHANGED <<proc, report, queued, told, msgs, ending, by, alive, crashes, waited,
                   answer, badRefusal, badCut>>

\* A turn ends; one with no report yet may leave a reply the framework can read.
TurnEnds ==
    /\ turn = "running" /\ proc = "up"
    /\ turn' = "idle"
    /\ report' \in IF report = "none" THEN {"none", "readable"} ELSE {report}
    /\ UNCHANGED <<proc, queued, sending, delivered, told, msgs, ending, by, alive, crashes,
                   waited, due, answer, badRefusal, badCut>>

\* Hook output, a relayed notice, a redraw: it moves the screen and the log's offset, and in
\* the design nothing the end or the reaper reads. SinceWrite counts the reaper's bound from it.
Write ==
    /\ proc = "up" /\ Break = "SinceWrite" /\ due
    /\ due' = FALSE
    /\ UNCHANGED <<proc, turn, report, queued, sending, delivered, told, msgs, ending, by,
                   alive, crashes, waited, answer, badRefusal, badCut>>

\* The clock: `end_bound:` passes after the stored time the reaper counts from.
Tick ==
    /\ proc = "up" /\ ending = "none" /\ ~due
    /\ due' = TRUE
    /\ UNCHANGED <<proc, turn, report, queued, sending, delivered, told, msgs, ending, by,
                   alive, crashes, waited, answer, badRefusal, badCut>>

-----------------------------------------------------------------------------
(* The ends. Each is one step: it reads stored state and writes the ending row. *)

\* An ending row is open until it settles.
Open == ending \in {"written", "marked"}

Working == Readable /\ turn = "running"

\* What an end answers. One already ending or ended answers ok, the same row (asked again).
Decide(c) ==
    CASE ending # "none" \/ proc = "gone"                     -> "ok"
      [] c = "end" /\ Working                                  -> "refused"
      [] c = "end" /\ Break = "OpenRefuses" /\ queued > 0      -> "refused"
      [] OTHER                                                 -> "ok"

\* A parent's end or purge, or the operator's forced end.
Call(c) ==
    /\ c \in Callers \ {"finish", "reaper"} /\ answer[c] = "none"
    /\ IF Break = "ActsInCall" /\ ~alive
         THEN /\ answer' = [answer EXCEPT ![c] = "unknown"]
              /\ UNCHANGED <<ending, by, badRefusal>>
         ELSE LET a == Decide(c) IN
              /\ answer' = [answer EXCEPT ![c] = a]
              /\ badRefusal' = (badRefusal \/ (a = "refused" /\ ~Working))
              /\ IF a = "ok" /\ ending = "none" /\ proc = "up"
                   THEN ending' = "written" /\ by' = c
                   ELSE UNCHANGED <<ending, by>>
    /\ UNCHANGED <<proc, turn, report, queued, sending, delivered, told, msgs, alive, crashes,
                   waited, due, badCut>>

\* The delegate's own `finish`, in a turn of its own: its report is stored with the row, and
\* its word stands over a parent's end or the reaper's (not over the operator's).
Finish ==
    /\ "finish" \in Callers /\ answer["finish"] = "none" /\ proc = "up" /\ turn = "running"
    /\ answer' = [answer EXCEPT !["finish"] = "ok"]
    /\ report' = "saved"
    /\ ending' = IF ending = "none" THEN "written" ELSE ending
    /\ by' = IF by = "force" THEN by ELSE "finish"
    /\ UNCHANGED <<proc, turn, queued, sending, delivered, told, msgs, alive, crashes, waited,
                   due, badRefusal, badCut>>

\* The reaper, a step of the carrier's sweep: a delegate idle past its bound, not kept.
Reap ==
    /\ "reaper" \in Callers /\ alive /\ ~Keep /\ due /\ Readable /\ turn = "idle"
    /\ proc = "up" /\ ending = "none"
    /\ ending' = "written" /\ by' = "reaper"
    /\ answer' = [answer EXCEPT !["reaper"] = "ok"]
    /\ UNCHANGED <<proc, turn, report, queued, sending, delivered, told, msgs, alive, crashes,
                   waited, due, badRefusal, badCut>>

-----------------------------------------------------------------------------
(* The carrier. Each step reads durable state; any may come again after a stop. *)

\* Step 1: `Mailbox` is told. It marks no row sending to the delegate from then on, ends each
\* row queued to it and tells its sender, and ends any row sent to it later the same way.
EndRows ==
    /\ alive /\ ending = "written"
    /\ ending' = "marked"
    /\ IF Break = "KeepsQueued"
         THEN UNCHANGED <<queued, told>>
         ELSE told' = told + queued /\ queued' = 0
    /\ UNCHANGED <<proc, turn, report, sending, delivered, msgs, by, alive, crashes,
                   waited, due, answer, badRefusal, badCut>>

\* Step 2: a reply not taken is saved as its report, or noted unread when the transcript
\* cannot be read; either way the end goes on.
Save ==
    /\ alive /\ Open /\ report = "readable"
    /\ report' \in {"saved", "noted"}
    /\ UNCHANGED <<proc, turn, queued, sending, delivered, told, msgs, ending, by, alive,
                   crashes, waited, due, answer, badRefusal, badCut>>

\* The bound for a turn that runs under an ending row passes.
Wait ==
    /\ Open /\ proc = "up" /\ turn = "running" /\ ~waited
    /\ waited' = TRUE
    /\ UNCHANGED <<proc, turn, report, queued, sending, delivered, told, msgs, ending, by,
                   alive, crashes, due, answer, badRefusal, badCut>>

MayCut == by \in {"finish", "force"} \/ ~Readable \/ waited

\* Step 3: the process ends, by its pid and start time, its screen never read.
Signal ==
    /\ alive /\ Open /\ proc = "up"
    /\ report # "readable" \/ Break = "SignalsFirst"
    /\ turn = "idle" \/ MayCut \/ Break = "CutsTurn"
    /\ proc' = "gone" /\ turn' = "idle"
    /\ badCut' = (badCut \/ (turn = "running" /\ ~MayCut))
    /\ UNCHANGED <<report, queued, sending, delivered, told, msgs, ending, by, alive, crashes,
                   waited, due, answer, badRefusal>>

\* Step 4: a row that was on its way when the process ended is settled, its sender told.
EndSending ==
    /\ alive /\ Open /\ proc = "gone" /\ sending
    /\ sending' = FALSE /\ told' = told + 1
    /\ UNCHANGED <<proc, turn, report, queued, delivered, msgs, ending, by, alive, crashes,
                   waited, due, answer, badRefusal, badCut>>

\* `Mailbox` delivers a saved report to the parent, or settles it noted and tells the parent.
\* It needs no session of the delegate.
DeliverReport ==
    /\ report = "saved"
    /\ report' \in {"delivered", "noted"}
    /\ UNCHANGED <<proc, turn, queued, sending, delivered, told, msgs, ending, by, alive,
                   crashes, waited, due, answer, badRefusal, badCut>>

\* Step 5: the ending row is settled.
Settle ==
    /\ alive /\ ending = "marked" /\ proc = "gone" /\ ~sending
    /\ queued = 0 \/ Break = "KeepsQueued"
    /\ report \notin {"readable", "saved"}
    /\ ending' = "ended"
    /\ UNCHANGED <<proc, turn, report, queued, sending, delivered, told, msgs, by, alive,
                   crashes, waited, due, answer, badRefusal, badCut>>

\* The carrier stops: the node restarts, or its process crashes. InMemory loses the row.
Crash ==
    /\ alive /\ crashes < MaxCrash
    /\ alive' = FALSE /\ crashes' = crashes + 1
    /\ IF Break = "InMemory" /\ Open
         THEN ending' = "none" /\ by' = "none"
         ELSE UNCHANGED <<ending, by>>
    /\ UNCHANGED <<proc, turn, report, queued, sending, delivered, told, msgs, waited, due,
                   answer, badRefusal, badCut>>

\* The sweep: the carrier runs again and reads every `ending` row from the table.
Sweep ==
    /\ ~alive
    /\ alive' = TRUE
    /\ UNCHANGED <<proc, turn, report, queued, sending, delivered, told, msgs, ending, by,
                   crashes, waited, due, answer, badRefusal, badCut>>

-----------------------------------------------------------------------------

Next ==
    \/ Send \/ Deliver \/ Arrive \/ TurnEnds \/ Write \/ Tick
    \/ \E c \in Callers : Call(c)
    \/ Finish \/ Reap
    \/ EndRows \/ Save \/ Wait \/ Signal \/ EndSending \/ DeliverReport \/ Settle
    \/ Crash \/ Sweep

Fair ==
    /\ WF_vars(Arrive) /\ WF_vars(Tick) /\ WF_vars(Reap)
    /\ WF_vars(EndRows) /\ WF_vars(Save) /\ WF_vars(Wait) /\ WF_vars(Signal)
    /\ WF_vars(EndSending) /\ WF_vars(DeliverReport) /\ WF_vars(Settle) /\ WF_vars(Sweep)

Spec == Init /\ [][Next]_vars /\ Fair

-----------------------------------------------------------------------------
(* Invariants. *)

\* An end answers ok or refused, never unknown: its one step calls no other process.
NoUnknown == \A c \in Callers : answer[c] # "unknown"

\* The only refusal is a parent's end of a delegate whose turn reads running.
RefusedOnlyWorking == ~badRefusal

\* A turn that runs is ended only past its bound, by the delegate's word, by the operator, or
\* when its state could not be read.
NoCutUnlessAllowed == ~badCut

\* A report the delegate gave is saved, or noted unread, before its process ends.
ReportSavedFirst == proc = "gone" => report # "readable"

\* Every row sent to it was delivered, or ended with its sender told, once its end settles.
Accounted == ending = "ended" => delivered + told = msgs

-----------------------------------------------------------------------------
(* Properties. *)

Done == proc = "gone" /\ ~Open

\* An end that answered ok ends the delegate, after the carrier's stops too.
OkEnds == \A c \in Callers : (answer[c] = "ok") ~> Done

\* Every ending row is settled.
EndingEnds == Open ~> (ending = "ended")

\* A delegate the reaper may end does not stay idle and un-ended for ever.
ReaperEnds == ~<>[](proc = "up" /\ turn = "idle" /\ ending = "none")
=============================================================================
