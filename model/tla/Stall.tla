--------------------------------- MODULE Stall ---------------------------------
(***************************************************************************)
(* No silent stall (F-503b): every state in which a delegate can stop      *)
(* moving either ends by itself, under the framework's own steps, or has a *)
(* way out that a person or an agent takes through a tool: an open prompt, *)
(* or a parent's `stop` or `interrupt` that its guard lets through. And    *)
(* every open prompt's owner is live.                                      *)
(*                                                                         *)
(* The stalls: a start waiting at a usage limit (its `limit` prompt open   *)
(* until answered, then only its parent's stop or the framework's pick);   *)
(* a delegate idle with no report; a screen the reader cannot place; a     *)
(* menu on the screen; and a message held behind any of them. The         *)
(* environment does what the framework cannot: an account's record gains   *)
(* or loses room, a reset passes (perhaps days away, so never fairly), a   *)
(* turn ends with or without a report, a screen garbles or is redrawn, a   *)
(* menu is drawn or answered, a sender stores a message.                   *)
(*                                                                         *)
(* Models `Delegates`' waiting start (`stop` of a `waiting` row, the pick  *)
(* again on the `usage` cue), `Delegates.fix_check/2` and the stop's act   *)
(* for a delegate with report `none`, `Prompts`' dialogs and menus (only a *)
(* live owner's), and `Mailbox`'s held rows (`Mailbox.held/2`, the notice  *)
(* to their senders, the deliver bound of F-440). `Limit.tla`'s Start      *)
(* states a waiting start's prompt and its reset; this spec adds what its  *)
(* parent and the account's record do to it, and reads nothing else of     *)
(* it.                                                                     *)
(*                                                                         *)
(* Accounts kept for the mains (F-1074): the app's `share?/2`, read at every*)
(* pick for a delegate, says whether it may use an account that a main has.*)
(* A main has one account, or two while it moves, and none before its start*)
(* and after its end. While the app says no, a pick leaves those out       *)
(* (`May`), whether it is a start's, a held start's, or a move's at a limit.*)
(* So a start is held though such an account has room, and it starts once  *)
(* another gains room, a main leaves one, or the app says yes. The cues of *)
(* `usage` and `sessions` bring the first two, and the row's deadline, at  *)
(* most `check_wait:` away, brings each of the three without a cue. A      *)
(* delegate that runs on an account when a main comes to it stays there.   *)
(* KeepMains is FALSE where no main and no setting is in play. A person's  *)
(* move to a named account is not here: no rule leaves an account out of it.*)
(*                                                                         *)
(* Left abstract: time but for the order of bounds (a held row is shown    *)
(* before the deliver bound expires it); an account but for its room;      *)
(* the screen but for readable or not; who sends a message.                *)
(*                                                                         *)
(* Fairness: the framework's steps (a pick again, a delivery, a held row   *)
(* shown and its mark cleared, an expiry, the start at its reset once the  *)
(* reset passed) happen while enabled, or, where the environment may take  *)
(* their chance away and give it back, once enabled again and again. A     *)
(* person, a parent and the environment act or not.                       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value restores one behavior of *)
(* 8 Dec and has a Break_Stall_<value>.cfg that TLC must fail.             *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Delegates,  \* the delegates of one parent, e.g. {"d1", "d2"}
    Accounts,   \* the usable accounts, e.g. {"a", "b"}
    KeepMains,  \* mains have accounts, and the app may keep them
    MaxMsgs,    \* messages a sender stores to each delegate in all
    Break       \* "none", or the behavior restored (see Breaks)

Breaks == {
    "none",
    "StopRefusedWaiting", \* `stop` of a waiting start is refused (no agent row): fact 8
    "NoRecheck",          \* a waiting start picks again only at its reset: fact 8
    "StopUnreadable",     \* `stop` of a delegate with report none needs a readable idle screen: fact 1
    "PromptOfEnded",      \* a menu kept on an ended agent's row stays a prompt: fact 5
    "OnMains",            \* a pick takes a main's account whatever the app says (F-1074)
    "HeldHidden"          \* a held row shows nowhere until the deliver bound: facts 2, 3, 7
}

ASSUME Break \in Breaks
ASSUME MaxMsgs \in Nat
ASSUME KeepMains \in BOOLEAN

Statuses == {"none", "waiting", "running", "finished", "refused", "ended"}
Procs == {"none", "working", "idle", "unreadable"}

VARIABLES
    status,   \* the delegate's start row
    answered, \* its waiting start's limit prompt answered (wait) for this reset
    roomy,    \* the usable accounts with room, by the accounts' records
    mains,    \* the accounts that a main has
    share,    \* the app lets delegates use those too
    at,       \* the account of its last start or move, or "none"
    reset,    \* the reset a waiting start waits for, plus its margin, has passed
    proc,     \* its process as its screen or stream reads
    report,   \* "none" or "taken"
    menu,     \* a menu on its screen, kept on its agent row
    queued,   \* rows queued to it in Mailbox
    sent,     \* rows stored to it in all
    shown,    \* its held rows shown with their cause, and their senders told
    silent    \* ghost: delegates whose held row expired before it was shown

env == <<roomy, mains, share>>
vars == <<status, answered, roomy, mains, share, at, reset, proc, report, menu, queued, sent, shown,
          silent>>

-----------------------------------------------------------------------------
(* What a pick may take: an account with room that is not kept for a main *)

May(a) == a \in roomy /\ (share \/ a \notin mains \/ Break = "OnMains")
room == \E a \in Accounts : May(a)

-----------------------------------------------------------------------------
(* What a stall is, and what a way out is *)

Live(d) == status[d] \in {"running", "finished"}

\* Mailbox holds its rows: something other than an ended turn is in the way.
Held(d) == queued[d] > 0 /\ Live(d) /\ proc[d] # "idle"

\* Prompts reads a menu from the agent row; the design reads it only for a live owner.
MenuPrompt(d) == menu[d] /\ (Live(d) \/ Break = "PromptOfEnded")

PromptOpen(d) == (status[d] = "waiting" /\ ~answered[d]) \/ MenuPrompt(d)

\* The parent's `stop`, as `Delegates.fix_check/2` and the act let it through.
StopEnabled(d) ==
    \/ status[d] = "waiting" /\ Break # "StopRefusedWaiting"
    \/ /\ Live(d)
       /\ \/ queued[d] = 0 /\ (report[d] = "taken" \/ (report[d] = "none" /\ proc[d] = "idle"))
          \* Its queued rows end with it; none is being typed into a screen it cannot read.
          \/ report[d] = "none" /\ proc[d] = "unreadable" /\ Break # "StopUnreadable"

\* The parent's `interrupt`: Escape on a running turn; an unreadable screen refuses it.
InterruptEnabled(d) == Live(d) /\ proc[d] = "working"

WayOut(d) == PromptOpen(d) \/ StopEnabled(d) \/ InterruptEnabled(d)

Stalled(d) ==
    \/ status[d] = "waiting"
    \/ status[d] = "running" /\ report[d] = "none" /\ proc[d] \in {"idle", "unreadable"}
    \/ Held(d)
    \/ menu[d] /\ Live(d)

-----------------------------------------------------------------------------
(* The environment *)

RoomChanges(a) ==
    /\ roomy' = IF a \in roomy THEN roomy \ {a} ELSE roomy \cup {a}
    /\ UNCHANGED <<mains, share>>
    /\ UNCHANGED <<status, answered, at, reset, proc, report, menu, queued, sent, shown, silent>>

\* A main starts on an account or ends. A move is both: it takes the new one, and leaves the old
\* one once it is settled.
MainsChange(a) ==
    /\ KeepMains
    /\ mains' = IF a \in mains THEN mains \ {a} ELSE mains \cup {a}
    /\ UNCHANGED <<roomy, share>>
    /\ UNCHANGED <<status, answered, at, reset, proc, report, menu, queued, sent, shown, silent>>

ShareChanges ==
    /\ KeepMains
    /\ share' = ~share
    /\ UNCHANGED <<roomy, mains>>
    /\ UNCHANGED <<status, answered, at, reset, proc, report, menu, queued, sent, shown, silent>>

ResetPasses ==
    /\ ~reset /\ \E d \in Delegates : status[d] = "waiting"
    /\ reset' = TRUE
    /\ UNCHANGED <<status, answered, env, at, proc, report, menu, queued, sent, shown, silent>>

\* The pick, and the start on what it took.
Placed(d) ==
    /\ status' = [status EXCEPT ![d] = "running"] /\ proc' = [proc EXCEPT ![d] = "working"]
    /\ \E a \in Accounts : May(a) /\ at' = [at EXCEPT ![d] = a]

\* The parent asks for a start: every usable account limited makes it wait.
Start(d) ==
    /\ status[d] = "none"
    /\ IF room
       THEN Placed(d)
       ELSE status' = [status EXCEPT ![d] = "waiting"] /\ UNCHANGED <<proc, at>>
    /\ UNCHANGED <<answered, env, reset, report, menu, queued, sent, shown, silent>>

\* A turn ends, its reply the report or not (the report then never comes: fact 1).
TurnEnds(d, r) ==
    /\ Live(d) /\ proc[d] = "working"
    /\ proc' = [proc EXCEPT ![d] = "idle"]
    /\ IF status[d] = "running" /\ r = "taken"
       THEN status' = [status EXCEPT ![d] = "finished"] /\ report' = [report EXCEPT ![d] = "taken"]
       ELSE UNCHANGED <<status, report>>
    /\ UNCHANGED <<answered, env, at, reset, menu, queued, sent, shown, silent>>

\* A garbled redraw the screen reader cannot place, or a redraw that mends it.
Garbles(d) ==
    /\ Live(d) /\ proc[d] \in {"working", "idle"}
    /\ proc' = [proc EXCEPT ![d] = "unreadable"]
    /\ UNCHANGED <<status, answered, env, at, reset, report, menu, queued, sent, shown, silent>>

Mends(d) ==
    /\ Live(d) /\ proc[d] = "unreadable"
    /\ proc' = [proc EXCEPT ![d] = "idle"]
    /\ UNCHANGED <<status, answered, env, at, reset, report, menu, queued, sent, shown, silent>>

MenuDrawn(d) ==
    /\ Live(d) /\ proc[d] = "working" /\ ~menu[d]
    /\ menu' = [menu EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<status, answered, env, at, reset, proc, report, queued, sent, shown, silent>>

\* A person answers the menu at the viewer or through the inbox.
MenuAnswered(d) ==
    /\ MenuPrompt(d)
    /\ menu' = [menu EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<status, answered, env, at, reset, proc, report, queued, sent, shown, silent>>

Message(d) ==
    /\ Live(d) /\ sent[d] < MaxMsgs
    /\ queued' = [queued EXCEPT ![d] = @ + 1] /\ sent' = [sent EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<status, answered, env, at, reset, proc, report, menu, shown, silent>>

-----------------------------------------------------------------------------
(* A person or a parent *)

AnswerWait(d) ==
    /\ status[d] = "waiting" /\ ~answered[d]
    /\ answered' = [answered EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<status, env, at, reset, proc, report, menu, queued, sent, shown, silent>>

AnswerLeave(d) ==
    /\ status[d] = "waiting" /\ ~answered[d]
    /\ status' = [status EXCEPT ![d] = "refused"]
    /\ UNCHANGED <<answered, env, at, reset, proc, report, menu, queued, sent, shown, silent>>

\* The parent's stop: a waiting start is refused (stopped); a live delegate ends, its branch
\* and worktree kept. Its agent row keeps its menu field.
Stop(d) ==
    /\ StopEnabled(d)
    /\ status' = [status EXCEPT ![d] = IF status[d] = "waiting" THEN "refused" ELSE "ended"]
    /\ proc' = [proc EXCEPT ![d] = "none"]
    /\ UNCHANGED <<answered, env, at, reset, report, menu, queued, sent, shown, silent>>

Interrupt(d) ==
    /\ InterruptEnabled(d)
    /\ proc' = [proc EXCEPT ![d] = "idle"]
    /\ UNCHANGED <<status, answered, env, at, reset, report, menu, queued, sent, shown, silent>>

-----------------------------------------------------------------------------
(* The framework *)

\* The pick again on an account's record (the `usage` cue): an account with room starts it.
Recheck(d) ==
    /\ Break # "NoRecheck"
    /\ status[d] = "waiting" /\ room
    /\ Placed(d)
    /\ UNCHANGED <<answered, env, reset, report, menu, queued, sent, shown, silent>>

\* A move at a usage limit, by the same pick; with nothing to take, the delegate stays (Move.tla).
MoveAtLimit(d) ==
    /\ Live(d) /\ at[d] \notin roomy
    /\ \E a \in Accounts : May(a) /\ at' = [at EXCEPT ![d] = a]
    /\ UNCHANGED <<status, answered, env, reset, proc, report, menu, queued, sent, shown, silent>>

\* Limit.tla's StartAtReset: at the reset it picks again, or waits for the next reset.
AtReset(d) ==
    /\ status[d] = "waiting" /\ reset
    /\ reset' = FALSE
    /\ IF room
       THEN Placed(d)
       ELSE UNCHANGED <<status, proc, at>>
    /\ answered' = [answered EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<env, report, menu, queued, sent, shown, silent>>

\* A row goes into an ended turn only.
Deliver(d) ==
    /\ queued[d] > 0 /\ Live(d) /\ proc[d] = "idle"
    /\ queued' = [queued EXCEPT ![d] = @ - 1] /\ proc' = [proc EXCEPT ![d] = "working"]
    /\ shown' = [shown EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<status, answered, env, at, reset, report, menu, sent, silent>>

\* Past the short bound a held row shows its cause on the agent and tells its sender.
ShowHeld(d) ==
    /\ Break # "HeldHidden"
    /\ Held(d) /\ ~shown[d]
    /\ shown' = [shown EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<status, answered, env, at, reset, proc, report, menu, queued, sent, silent>>

Unshow(d) ==
    /\ shown[d] /\ ~Held(d)
    /\ shown' = [shown EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<status, answered, env, at, reset, proc, report, menu, queued, sent, silent>>

\* F-440's deliver bound, far longer than the show's: a held row is shown before it.
Expire(d) ==
    /\ Held(d) /\ (shown[d] \/ Break = "HeldHidden")
    /\ queued' = [queued EXCEPT ![d] = 0]
    /\ shown' = [shown EXCEPT ![d] = FALSE]
    /\ silent' = IF shown[d] THEN silent ELSE silent \cup {d}
    /\ UNCHANGED <<status, answered, env, at, reset, proc, report, menu, sent>>

\* An agent that ended takes no row (Mailbox's EndedNotDelivered).
Ended(d) ==
    /\ queued[d] > 0 /\ status[d] \in {"ended", "refused"}
    /\ queued' = [queued EXCEPT ![d] = 0]
    /\ UNCHANGED <<status, answered, env, at, reset, proc, report, menu, sent, shown, silent>>

-----------------------------------------------------------------------------

Init ==
    /\ status = [d \in Delegates |-> "none"]
    /\ answered = [d \in Delegates |-> FALSE]
    /\ roomy \in SUBSET Accounts /\ reset = FALSE
    /\ mains \in (IF KeepMains THEN SUBSET Accounts ELSE {{}})
    /\ share \in (IF KeepMains THEN BOOLEAN ELSE {TRUE})
    /\ at = [d \in Delegates |-> "none"]
    /\ proc = [d \in Delegates |-> "none"]
    /\ report = [d \in Delegates |-> "none"]
    /\ menu = [d \in Delegates |-> FALSE]
    /\ queued = [d \in Delegates |-> 0] /\ sent = [d \in Delegates |-> 0]
    /\ shown = [d \in Delegates |-> FALSE] /\ silent = {}

Framework(d) ==
    Recheck(d) \/ AtReset(d) \/ Deliver(d) \/ ShowHeld(d) \/ Unshow(d) \/ Expire(d) \/ Ended(d)

Outside(d) ==
    \/ Start(d) \/ TurnEnds(d, "taken") \/ TurnEnds(d, "none") \/ Garbles(d) \/ Mends(d)
    \/ MenuDrawn(d) \/ MenuAnswered(d) \/ Message(d)
    \/ MoveAtLimit(d) \/ AnswerWait(d) \/ AnswerLeave(d) \/ Stop(d) \/ Interrupt(d)

Next ==
    \/ \E a \in Accounts : RoomChanges(a) \/ MainsChange(a)
    \/ ShareChanges \/ ResetPasses
    \/ \E d \in Delegates : Framework(d) \/ Outside(d)

\* Strong where the environment may take a step's chance away and give it back for ever (a
\* screen garbled and mended, room gained and lost): each part reads again at every cue.
Fairness ==
    \A d \in Delegates :
        /\ SF_vars(Recheck(d)) /\ WF_vars(AtReset(d)) /\ SF_vars(Deliver(d))
        /\ SF_vars(ShowHeld(d)) /\ WF_vars(Unshow(d)) /\ SF_vars(Expire(d)) /\ WF_vars(Ended(d))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ status \in [Delegates -> Statuses] /\ answered \in [Delegates -> BOOLEAN]
    /\ roomy \subseteq Accounts /\ mains \subseteq Accounts /\ share \in BOOLEAN
    /\ at \in [Delegates -> Accounts \cup {"none"}] /\ reset \in BOOLEAN
    /\ proc \in [Delegates -> Procs] /\ report \in [Delegates -> {"none", "taken"}]
    /\ menu \in [Delegates -> BOOLEAN] /\ queued \in [Delegates -> 0..MaxMsgs]
    /\ sent \in [Delegates -> 0..MaxMsgs] /\ shown \in [Delegates -> BOOLEAN]
    /\ silent \subseteq Delegates

\* Every open prompt's owner is live: a menu kept on an ended agent's row is no prompt.
PromptOwnerLive == \A d \in Delegates : MenuPrompt(d) => Live(d)

\* No held row expires before it was shown with its cause and its sender told.
NoSilentExpiry == silent = {}

\* The whole tree: a stall with no way out ends by itself, or gains a way out.
NoSilentStall == \A d \in Delegates : (Stalled(d) /\ ~WayOut(d)) ~> (~Stalled(d) \/ WayOut(d))

\* No start, held start or move puts a delegate on a main's account while the app says no.
KeptForMains ==
    [][\A d \in Delegates : at'[d] # at[d] => share \/ at'[d] \notin mains]_vars

\* A waiting start starts once an account that it may take has room, without its reset: another
\* gained room, a main left one, or the app lets delegates share again.
StartsOnRoom ==
    \A d \in Delegates : (status[d] = "waiting" /\ room) ~> (status[d] # "waiting" \/ ~room)

\* A held row is shown while it is held.
HeldShown == \A d \in Delegates : Held(d) ~> (shown[d] \/ ~Held(d))

=============================================================================
