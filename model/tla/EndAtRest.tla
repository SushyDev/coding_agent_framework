------------------------------ MODULE EndAtRest ------------------------------
(***************************************************************************)
(* Its parent can always end a delegate at rest (F-1102).                  *)
(*                                                                         *)
(* A delegate is at rest when no turn of it runs: it is idle, or its       *)
(* process is gone. Two states refused its parent's end for ever:          *)
(*                                                                         *)
(*   * a message of the parent itself was still queued to it. With its     *)
(*     seat free and no lease to be had, that message never goes in;       *)
(*   * its process was gone and its row still ran. The refusal named the   *)
(*     next cue, which was to resume or settle it. But the settle had      *)
(*     spent its one claim of the resume, and decided nothing any more.    *)
(*                                                                         *)
(* The rules:                                                              *)
(*   End        an idle delegate's end is refused by another sender's      *)
(*              queued message and by any message being sent, never by     *)
(*              the parent's own queued one.                               *)
(*   Stops      the parent's queued messages are settled once the stop     *)
(*              ended the delegate, and the answer names them. A stop that *)
(*              `Sessions` refuses leaves them queued.                     *)
(*   EndGone    with its process gone there is nothing to stop: the end    *)
(*              settles the row by what its transcript holds. A reply is   *)
(*              its report. A read that ran out of time says nothing, and  *)
(*              the end answers unknown, unless the parent's word is that  *)
(*              no report is owed (`word`).                                *)
(*   Claim      a resume is claimed once. A launch that was refused        *)
(*              (`flight`, a row to it still being sent) ran nothing, so   *)
(*              its claim is free again. A claim a restart cut stays       *)
(*              spent, as the resume may have run: the row is settled      *)
(*              failed (Lost).                                             *)
(*   Bound      whatever else keeps a gone delegate's row undecided, the   *)
(*              settle ends it past a bound.                               *)
(*                                                                         *)
(* Models `Delegates`' end (`stop_checked/7`, `end_gone/6`, `handed/5`),   *)
(* its settle of a row whose process is gone (`gone/7`, `resume/4`,        *)
(* `gone_bound/4`), and `Mailbox.pending/3` and `settle_row/3`. Left       *)
(* abstract: what a stop asks of a live delegate's turn (StopClaim.tla),   *)
(* a stop that answers unknown (StopOwed.tla), a chain with work open      *)
(* (Delegate.tla), and how a row goes in (Delivery.tla).                   *)
(*                                                                         *)
(* Fairness: `Delegates` settles, a stop is answered, a row being sent     *)
(* settles, and time passes. Ends, restarts, kills and reads that come     *)
(* back are not fair.                                                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value is one wrong rule and    *)
(* has a Break_EndAtRest_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Kills,      \* how often its process is killed
    Restarts,   \* how often `Delegates` restarts
    Break       \* "none", or the wrong rule (see Breaks)

Breaks == {
    "none",
    "OwnHolds",      \* the parent's own queued message refuses its end (the first bug)
    "GoneRefused",   \* a delegate whose process is gone refuses its end (the second bug)
    "EndsOthers",    \* an end settles another sender's message too
    "EndsSending",   \* an end passes over a message being sent
    "Unnamed",       \* the answer does not name what the end settled
    "SettlesFirst",  \* the messages are settled before the stop is answered
    "DropsUnread",   \* an end without the parent's word drops a reply it could not read
    "SpendsClaim",   \* a refused launch spends the claim of the resume
    "LostWaits",     \* a spent claim leaves the row for the next cue
    "NoBound"        \* a row that nothing decides waits for ever
}

ASSUME Kills \in Nat /\ Restarts \in Nat /\ Break \in Breaks

VARIABLES
    proc,     \* "idle" or "gone"
    row,      \* "running", or its end: "finished" (its report given), "failed", "unreported"
    reported, \* its report was given before, and the row is finished with its process idle
    replied,  \* its transcript holds a reply not yet given
    read,     \* a read of the transcript: "ok", "late" (runs out of time) or "never"
    claim,    \* the resume's claim: "free", "held", "spent" or "cut"
    flight,   \* a row of the framework's to it is being sent, so a launch is refused
    own,      \* the parent's message to it: "none", "queued", "sending" or "settled"
    other,    \* another sender's, the same
    stop,     \* a stop is with `Sessions`
    past,     \* the bound of a gone row has passed
    answer,   \* of the last end: "none", "ended", "open", "unknown" or "session"
    named,    \* the answer names the parent's settled message
    told,     \* ghost: how often its parent was given a report or a notice
    lost,     \* ghost: a reply was dropped with no word of the parent's
    kills, restarts

vars == <<proc, row, reported, replied, read, claim, flight, own, other, stop, past, answer,
          named, told, lost, kills, restarts>>

Mail == {"none", "queued", "sending", "settled"}

TypeOK ==
    /\ proc \in {"idle", "gone"}
    /\ row \in {"running", "finished", "failed", "unreported"}
    /\ reported \in BOOLEAN /\ replied \in BOOLEAN
    /\ read \in {"ok", "late", "never"}
    /\ claim \in {"free", "held", "spent", "cut"}
    /\ flight \in BOOLEAN /\ own \in Mail /\ other \in Mail
    /\ stop \in BOOLEAN /\ past \in BOOLEAN
    /\ answer \in {"none", "ended", "open", "unknown", "session"}
    /\ named \in BOOLEAN /\ told \in 0..3 /\ lost \in BOOLEAN
    /\ kills \in 0..Kills /\ restarts \in 0..Restarts

Init ==
    /\ proc = "idle" /\ reported \in BOOLEAN
    /\ row = IF reported THEN "finished" ELSE "running"
    /\ replied \in IF reported THEN {FALSE} ELSE BOOLEAN
    /\ read \in {"ok", "late", "never"}
    /\ claim = "free" /\ flight \in BOOLEAN
    /\ own \in {"none", "queued", "sending"} /\ other \in {"none", "queued", "sending"}
    /\ stop = FALSE /\ past = FALSE /\ answer = "none" /\ named = FALSE
    /\ told = IF reported THEN 1 ELSE 0
    /\ lost = FALSE /\ kills = 0 /\ restarts = 0

Gone == proc = "gone" /\ row = "running"

Blocks(m, mine) ==
    \/ m = "sending" /\ Break # "EndsSending"
    \/ m = "queued" /\ (~mine \/ Break = "OwnHolds") /\ (mine \/ Break # "EndsOthers")

Blocked == Blocks(own, TRUE) \/ Blocks(other, FALSE)

Settled(m) == IF m \in {"queued", "sending"} THEN "settled" ELSE m

\* What a finished end leaves of the messages.
Mine ==
    /\ own' = IF own = "queued" \/ Break = "EndsSending" THEN Settled(own) ELSE own
    /\ other' = IF Break = "EndsOthers" THEN Settled(other) ELSE other
    /\ named' = (own' = "settled" /\ Break # "Unnamed")

\* The parent ends an idle delegate. Its checks passed, the stop goes to `Sessions`.
End ==
    /\ proc = "idle" /\ ~stop /\ row \in {"running", "finished"}
    /\ IF Blocked
         THEN answer' = "open" /\ UNCHANGED <<stop, own, other, named>>
         ELSE /\ stop' = TRUE /\ answer' = "none"
              /\ IF Break = "SettlesFirst" THEN Mine ELSE UNCHANGED <<own, other, named>>
    /\ UNCHANGED <<proc, row, reported, replied, read, claim, flight, past, told, lost, kills,
                   restarts>>

\* `Sessions` ends it. A reply of a running row was read before the stop (StopClaim.tla).
Stops ==
    /\ stop /\ stop' = FALSE
    /\ proc' = "gone" /\ answer' = "ended"
    /\ row' = IF row = "finished" THEN row ELSE IF replied THEN "finished" ELSE "unreported"
    /\ told' = IF row = "running" /\ replied THEN told + 1 ELSE told
    /\ replied' = FALSE
    /\ Mine
    /\ UNCHANGED <<reported, read, claim, flight, past, lost, kills, restarts>>

\* Or refuses it: a turn began. The delegate goes on, and takes its messages.
Refuses ==
    /\ stop /\ stop' = FALSE /\ answer' = "none"
    /\ UNCHANGED <<proc, row, reported, replied, read, claim, flight, own, other, past, named,
                   told, lost, kills, restarts>>

\* The parent ends a delegate whose process is gone. `word`: it says that no report is owed.
EndGone(word) ==
    /\ Gone /\ claim # "held"
    /\ IF Break = "GoneRefused"
         THEN /\ answer' = "session"
              /\ UNCHANGED <<row, replied, own, other, named, told, lost>>
         ELSE IF Blocked
         THEN /\ answer' = "open"
              /\ UNCHANGED <<row, replied, own, other, named, told, lost>>
         ELSE IF read = "late" /\ ~word /\ Break # "DropsUnread"
         THEN /\ answer' = "unknown"
              /\ UNCHANGED <<row, replied, own, other, named, told, lost>>
         ELSE /\ answer' = "ended" /\ Mine
              /\ IF read = "ok" /\ replied
                   THEN row' = "finished" /\ told' = told + 1 /\ replied' = FALSE /\ lost' = lost
                   ELSE IF read = "never" /\ ~word
                   \* No read will ever give its reply: a notice says so.
                   THEN row' = "failed" /\ told' = told + 1 /\ UNCHANGED <<replied, lost>>
                   ELSE /\ row' = "unreported" /\ UNCHANGED <<told, replied>>
                        /\ lost' = (lost \/ (replied /\ ~word))
    /\ UNCHANGED <<proc, reported, read, claim, flight, stop, past, kills, restarts>>

\* Its process is killed, with its row still running. No stop is under way.
Kill ==
    /\ proc = "idle" /\ row = "running" /\ ~stop /\ kills < Kills
    /\ proc' = "gone" /\ kills' = kills + 1 /\ past' = FALSE /\ answer' = "none"
    /\ UNCHANGED <<row, reported, replied, read, claim, flight, own, other, stop, named, told,
                   lost, restarts>>

\* The settle of a gone row: its reply is the report.
Report ==
    /\ Gone /\ read = "ok" /\ replied /\ claim # "held"
    /\ row' = "finished" /\ told' = told + 1 /\ replied' = FALSE
    /\ UNCHANGED <<proc, reported, read, claim, flight, own, other, stop, past, answer, named,
                   lost, kills, restarts>>

\* With none, the resume is claimed.
Claim ==
    /\ Gone /\ read = "ok" /\ ~replied /\ claim = "free"
    /\ claim' = "held"
    /\ UNCHANGED <<proc, row, reported, replied, read, flight, own, other, stop, past, answer,
                   named, told, lost, kills, restarts>>

\* Its launch runs, or is refused while a row to it is being sent.
Launch ==
    /\ claim = "held"
    /\ IF flight
         THEN claim' = (IF Break = "SpendsClaim" THEN "spent" ELSE "free") /\ proc' = proc
         ELSE claim' = "spent" /\ proc' = "idle"
    /\ UNCHANGED <<row, reported, replied, read, flight, own, other, stop, past, answer, named,
                   told, lost, kills, restarts>>

Restart ==
    /\ restarts < Restarts /\ restarts' = restarts + 1
    /\ claim' = IF claim = "held" THEN "cut" ELSE claim
    /\ past' = FALSE
    /\ UNCHANGED <<proc, row, reported, replied, read, flight, own, other, stop, answer, named,
                   told, lost, kills>>

\* Its resume is spent: killed again after it, or cut before its answer.
Lost ==
    /\ Gone /\ read = "ok" /\ ~replied /\ claim \in {"spent", "cut"}
    /\ Break # "LostWaits"
    /\ row' = "failed" /\ told' = told + 1
    /\ UNCHANGED <<proc, reported, replied, read, claim, flight, own, other, stop, past, answer,
                   named, lost, kills, restarts>>

\* The bound of a gone row. With a read in time the steps above decide.
Pass ==
    /\ Gone /\ ~past /\ past' = TRUE
    /\ UNCHANGED <<proc, row, reported, replied, read, claim, flight, own, other, stop, answer,
                   named, told, lost, kills, restarts>>

Bound ==
    /\ Gone /\ past /\ read # "ok" /\ claim # "held" /\ Break # "NoBound"
    /\ row' = "failed" /\ told' = told + 1
    /\ UNCHANGED <<proc, reported, replied, read, claim, flight, own, other, stop, past, answer,
                   named, lost, kills, restarts>>

\* A row being sent settles by what the transcript shows, or is due again.
Lands ==
    /\ flight /\ flight' = FALSE
    /\ UNCHANGED <<proc, row, reported, replied, read, claim, own, other, stop, past, answer,
                   named, told, lost, kills, restarts>>

MailMoves ==
    /\ ~stop
    /\ \/ own = "sending" /\ own' \in {"settled", "queued"} /\ other' = other /\ named' = FALSE
       \/ other = "sending" /\ other' \in {"settled", "queued"} /\ UNCHANGED <<own, named>>
    /\ answer' = "none"
    /\ UNCHANGED <<proc, row, reported, replied, read, claim, flight, stop, past, told, lost,
                   kills, restarts>>

\* A read that ran out of time may come in time later.
ReadMoves ==
    /\ read \in {"ok", "late"} /\ read' \in {"ok", "late"} \ {read}
    /\ UNCHANGED <<proc, row, reported, replied, claim, flight, own, other, stop, past, answer,
                   named, told, lost, kills, restarts>>

Next ==
    \/ End \/ Stops \/ Refuses \/ EndGone(TRUE) \/ EndGone(FALSE)
    \/ Kill \/ Report \/ Claim \/ Launch \/ Restart \/ Lost \/ Pass \/ Bound
    \/ Lands \/ MailMoves \/ ReadMoves

Fairness ==
    /\ WF_vars(Stops \/ Refuses) /\ WF_vars(Report) /\ WF_vars(Claim) /\ WF_vars(Launch)
    /\ WF_vars(Lost) /\ WF_vars(Pass) /\ WF_vars(Lands)
    \* A read may be late again and again, and in time between: the bound looks after each step.
    /\ SF_vars(Bound)

Spec == Init /\ [][Next]_vars /\ Fairness

\* An end is refused only by a message of another sender, or by one being sent.
OwnNeverHolds ==
    [][(End \/ EndGone(TRUE) \/ EndGone(FALSE)) /\ answer' = "open"
         => other \in {"queued", "sending"} \/ own = "sending"]_vars

\* No end of a delegate whose process is gone is refused for that.
GoneNeverHolds == answer # "session"

\* An end settles the parent's queued messages alone, and its answer names them.
OthersStay == [][(Stops \/ EndGone(TRUE) \/ EndGone(FALSE)) => other' = other]_vars

SendingStays ==
    [][(End \/ Stops \/ EndGone(TRUE) \/ EndGone(FALSE)) /\ own = "sending" => own' = own]_vars

Named == [][answer' = "ended" /\ own = "queued" /\ own' = "settled" => named']_vars

\* A message leaves the queue only with the delegate's end: a refused stop loses none.
RefusedKeeps == [][own = "queued" /\ own' = "settled" => answer' = "ended"]_vars

NoReplyLost == ~lost

ToldOnce == told <= 1

\* A delegate is given up for its resume only when that ran, or a restart cut it.
ResumeOwed == row = "failed" /\ claim = "spent" => kills = 2

\* The settle alone decides each row whose process is gone: resumed, or settled.
GoneSettles == []<>~Gone
===============================================================================
