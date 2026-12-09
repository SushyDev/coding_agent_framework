------------------------------ MODULE StopClaim ------------------------------
(***************************************************************************)
(* What a parent's stop compares between its claim and its act (F-513).    *)
(* One delegate has finished its brief and its report was taken. Its       *)
(* parent stops it: it reads the delegate's state, claims it, and the act  *)
(* reads the state again and goes on only while the two are the same. The *)
(* delegate's log can still grow at any time: hook output, a notice the   *)
(* framework relays, a message delivered that starts a turn, the end of   *)
(* that turn. Each such write moves the log's offset and nothing else of  *)
(* what the claim holds (status, report, held requests, moving, ended).   *)
(*                                                                         *)
(* A stop must never end a turn that runs (NoCutTurn). What tells a turn   *)
(* that runs differs by kind:                                              *)
(*   headless     `Stream`'s fold of the log, which may be one interval   *)
(*                old. The claim reads that fold. The act reads the log   *)
(*                again and compares offsets: equal offsets say no line   *)
(*                came since the fold the claim read, so the fold's turn  *)
(*                is the turn now, and `end_session` checks that turn.    *)
(*   interactive  the session file, which `Sessions` reads in the step    *)
(*                that ends the process (idle, and no row sending to it). *)
(*                The offset is Intake's newest hook row, and it says      *)
(*                nothing that read does not.                              *)
(* So a headless stop compares the offset, and an interactive stop leaves *)
(* it out: an idle interactive delegate whose log still grows is stopped   *)
(* (InteractiveStops).                                                     *)
(*                                                                         *)
(* Models these parts of CodingAgentFramework:                             *)
(*   Delegates  `claimed/5` (the state a fix claims) and `fix/5`'s compare *)
(*              of it, `unmoved/5` (a headless stop's read of its log);   *)
(*   Sessions   an interactive stop's idle read of the session file;      *)
(*   Stream     its fold of a headless log, and `end_session`'s check of  *)
(*              the fold's turn;                                           *)
(*   Mailbox    the rows open to the delegate (`open_to/2`);               *)
(*   MCP        the parent's `stop`, asked again after a refusal.          *)
(*                                                                         *)
(* Left abstract: the claim's row in `Acts`, which is Claim.tla's and      *)
(* Team.tla's (there a state is one number, `epoch`, and this spec says    *)
(* which reads move it for a stop); the report's delivery, which is        *)
(* Delegate.tla's; restarts; a forced stop, which skips only the open-row  *)
(* check. The act is one step, as `Sessions` checks idle and the rows      *)
(* sending in one step.                                                    *)
(*                                                                         *)
(* Fairness: the framework's steps and a turn's end happen while they stay *)
(* possible, and the parent asks again after each refusal. A write is not  *)
(* fair and can come forever, between any claim and its act.               *)
(*                                                                         *)
(* Break: "none" is the design. Every other value is one wrong compare and *)
(* has a Break_StopClaim_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Kind,     \* "interactive" or "headless"
    MaxMsgs,  \* messages sent to the delegate over the run
    Break     \* "none", or the wrong compare (see Breaks)

Breaks == {
    "none",
    "OffsetInStopClaim",  \* an interactive stop compares the offset too (the bug F-513 fixed)
    "NoOffsetHeadless"    \* a headless stop leaves the offset out
}

ASSUME Kind \in {"interactive", "headless"} /\ MaxMsgs \in Nat /\ Break \in Breaks

VARIABLES
    turn,      \* "idle" or "running": the delegate's turn
    open,      \* a Mailbox row to it is queued or sending
    msgs,      \* the messages sent so far
    behind,    \* a line came since Stream last folded the log
    foldTurn,  \* the turn as Stream last folded it
    pc,        \* the parent's stop: "none", "claimed" or "stopped"
    moved,     \* the offset now differs from the one the claim read
    ended,     \* the delegate's process ended
    cut        \* ghost: the stop ended a turn that ran

vars == <<turn, open, msgs, behind, foldTurn, pc, moved, ended, cut>>

\* Whether the stop's compare holds the offset.
OffsetCompared ==
    IF Kind = "interactive" THEN Break = "OffsetInStopClaim" ELSE Break # "NoOffsetHeadless"

\* What the act reads as idle: the session file now, or Stream's fold.
ReadIdle == IF Kind = "interactive" THEN turn = "idle" ELSE foldTurn = "idle"

TypeOK ==
    /\ turn \in {"idle", "running"} /\ open \in BOOLEAN /\ msgs \in 0..MaxMsgs
    /\ behind \in BOOLEAN /\ foldTurn \in {"idle", "running"}
    /\ pc \in {"none", "claimed", "stopped"}
    /\ moved \in BOOLEAN /\ ended \in BOOLEAN /\ cut \in BOOLEAN

Init ==
    /\ turn = "idle" /\ open = FALSE /\ msgs = 0
    /\ behind = FALSE /\ foldTurn = "idle"
    /\ pc = "none" /\ moved = FALSE /\ ended = FALSE /\ cut = FALSE

\* A line is written to the log: the offset moves past the fold and the claim.
Line == behind' = TRUE /\ moved' = TRUE

\* Bytes with no new turn: hook output, a relayed notice.
Write ==
    /\ ~ended /\ Line
    /\ UNCHANGED <<turn, open, msgs, foldTurn, pc, ended, cut>>

Send ==
    /\ ~ended /\ msgs < MaxMsgs /\ ~open
    /\ open' = TRUE /\ msgs' = msgs + 1
    /\ UNCHANGED <<turn, behind, foldTurn, pc, moved, ended, cut>>

\* The row goes into the idle delegate and starts a turn.
Deliver ==
    /\ ~ended /\ open /\ turn = "idle"
    /\ open' = FALSE /\ turn' = "running" /\ Line
    /\ UNCHANGED <<msgs, foldTurn, pc, ended, cut>>

TurnEnds ==
    /\ ~ended /\ turn = "running"
    /\ turn' = "idle" /\ Line
    /\ UNCHANGED <<open, msgs, foldTurn, pc, ended, cut>>

Fold ==
    /\ behind
    /\ behind' = FALSE /\ foldTurn' = turn
    /\ UNCHANGED <<turn, open, msgs, pc, moved, ended, cut>>

\* The parent reads the state and claims it. A headless state is Stream's
\* fold, which is behind when a line came since; an interactive one is read
\* from Intake's table, current.
Claim ==
    /\ pc = "none" /\ ~ended
    /\ pc' = "claimed"
    /\ moved' = (Kind = "headless" /\ behind)
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, ended, cut>>

\* The act: refused moved when the compare sees a change, refused while a row
\* is open or the delegate reads busy; else its process ends. A refusal lets
\* the claim go, and the parent asks again.
Act ==
    /\ pc = "claimed"
    /\ IF (OffsetCompared /\ moved) \/ open \/ ~ReadIdle
         THEN /\ pc' = "none"
              /\ UNCHANGED <<ended, cut>>
         ELSE /\ pc' = "stopped" /\ ended' = TRUE
              /\ cut' = (turn = "running")
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, moved>>

Next == Write \/ Send \/ Deliver \/ TurnEnds \/ Fold \/ Claim \/ Act

Fairness ==
    /\ WF_vars(Deliver) /\ WF_vars(TurnEnds) /\ WF_vars(Fold)
    /\ WF_vars(Claim) /\ WF_vars(Act)

Spec == Init /\ [][Next]_vars /\ Fairness

\* A stop never ends a turn that runs.
NoCutTurn == ~cut

\* A finished interactive delegate whose report was taken is stopped, though
\* its log may grow between every claim and its act.
InteractiveStops == Kind = "interactive" => <>(pc = "stopped")
=============================================================================
