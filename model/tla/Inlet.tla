------------------------------- MODULE Inlet -------------------------------
(***************************************************************************)
(* The Inlet's queue (F-249). One Inlet runs the writes and presses on one *)
(* host, one at a time. Each call carries its deadline, an absolute time   *)
(* on the instance's clock, and each kind of call has its own bound: the   *)
(* longest it runs once started. A call starts only while its bound still  *)
(* fits before its deadline. A call still queued when that last start      *)
(* time comes is answered busy at once, while another call runs, and       *)
(* never starts later. A call that has started runs to its own bound, so   *)
(* it ends by its deadline. Either way the caller has its answer by its    *)
(* deadline, and it waits that long and a margin, so it never gives up     *)
(* first.                                                                  *)
(*                                                                         *)
(* Models CodingAgentFramework.Inlet (its call wrapper, which sets the     *)
(* deadline and waits it and a margin; its queue, its timer for each       *)
(* queued call's last start, and its run of one call at a time in a task;  *)
(* a typed write's screen check and its redraw, F-548) and the callers     *)
(* that pass a deadline: CodingAgentFramework.Sessions (a press's          *)
(* `timeout:`, `press_wait/1`) and CodingAgentFramework.Mailbox (a typed   *)
(* write, and the notice it stores for a write unknown on the screen).     *)
(*                                                                         *)
(* Alone, the spec has callers that each call once, at any time, and a     *)
(* clock that ticks while nothing in the Inlet is due. A call's run ends   *)
(* at any time up to its bound, as a press ends as soon as each read sees  *)
(* its keys.                                                               *)
(*                                                                         *)
(* A write's run is three tmux commands (F-279): the load of its text      *)
(* into a buffer named for its row, the paste of that buffer, which drops  *)
(* it, and the Enter. One Inlet runs them in one call, with no call of     *)
(* its own between; another writer on the server may still load between    *)
(* them, which the buffer's own name makes harmless (Agent.tla's           *)
(* PastesItsOwnText).                                                      *)
(*                                                                         *)
(* The redraw (F-548). Each call here is a typed write into one session's  *)
(* pane. Once started, it reads the turn (the session file), then the      *)
(* screen. An idle box that is empty takes the paste; a box that holds     *)
(* text refuses it. A screen `Screen` cannot read (`unrecognized`) while   *)
(* the session file reads idle is a pane whose drawing went wrong, or a    *)
(* dialog that sends no hook event and that `Screen` does not know: the    *)
(* read cannot tell them apart (F-544). The Inlet then sends the release's *)
(* redraw key once, and reads again. A recognized read goes on as a first  *)
(* read would. A read still unrecognized ends the call unknown,            *)
(* `{:unknown, {:screen, :unrecognized}}`, and Mailbox stores one notice   *)
(* to the session's parent, "unrecognized after one redraw". A release     *)
(* with no redraw key sends nothing and ends unknown at once.              *)
(*                                                                         *)
(* A spell is the Inlet's memory of one pane: it opens at the redraw (or   *)
(* at the unknown answer of a release with no key) and closes at the next  *)
(* recognized read of that pane. Within one spell no second key goes: a    *)
(* later call is refused `{:screen, :unrecognized}` with no key, as before *)
(* F-548. The memory is the Inlet process's, so a restart of the Inlet     *)
(* opens a new spell (Restart): at most one key more per restart, never a  *)
(* loop.                                                                   *)
(*                                                                         *)
(* Left abstract: a press's screen (Dialog.tla's Press), and what Mailbox  *)
(* does with each answer (Delivery.tla's typed: ScreenRefused,             *)
(* ScreenUnknown). A caller that dies. `press_bound/1`, which the Inlet's  *)
(* own process answers outside the queue and so never waits in it. The    *)
(* margin is one tick of the clock: the reply's way back to the caller.    *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Inlet_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, TLC

CONSTANTS
    Callers,     \* the callers into one Inlet, each with one call
    Bound,       \* c -> the ticks c's call runs at most once started
    Timeout,     \* c -> the ticks from c's call to its deadline
    MaxTime,     \* the clock stops here, to keep the state space finite
    HasKey,      \* the release's Reading names a redraw key (2.1.322: "C-l"); FALSE for nil
    MaxRestarts, \* restarts of the Inlet, each of which forgets its spell
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "StartLate",      \* a call starts when its turn comes, whatever its deadline
    "InProcess",      \* the Inlet runs a call in its own process: it answers nothing while one runs
    "TwoRedraws",     \* a redraw goes at every unrecognized read: the spell is not kept (F-548)
    "RedrawOnText",   \* a redraw goes at any read but an empty box, a box with text too (F-548)
    "BlindDelivered"  \* a read still unrecognized after the redraw is taken as the box drawn (F-548)
}

ASSUME Break \in Breaks
ASSUME \A c \in Callers : Bound[c] \in Nat \ {0} /\ Timeout[c] \in Nat
ASSUME HasKey \in BOOLEAN /\ MaxRestarts \in Nat

\* idle: not called yet
\* queued: called, waiting for its turn
\* running: started; the screen may change
\* done: ran, and answered with its outcome
\* busy: answered busy; it never ran
States == {"idle", "queued", "running", "done", "busy"}

\* What the session's pane shows; the turn's end is read apart (`idle`).
\*   empty    an idle box with nothing in it (recognized)
\*   text     an idle box that holds text a person typed (recognized, F-544)
\*   garbled  text drawn over text and no box (unrecognized; a redraw may mend it)
\*   dialog   a dialog that sends no hook event, of a kind Screen does not know
\*            (unrecognized; a redraw leaves it)
Panes == {"empty", "text", "garbled", "dialog"}
Unrecognized == {"garbled", "dialog"}

\* A started call's run: its first read, its second read after the key, ended.
Phases == {"read", "redrawn", "end"}
Outcomes == {"none", "sent", "refused", "unknown"}

VARIABLES
    now,       \* the instance's clock
    pc,        \* c -> where c's call is, one of States
    deadline,  \* c -> c's deadline, set as it calls
    started,   \* c -> when c's call started, once it has
    queue,     \* the calls waiting, oldest first
    pane,      \* what the session's pane shows, one of Panes
    idle,      \* the session file reads idle
    spell,     \* the Inlet's memory: the pane's spell is open, its key spent
    restarts,  \* the Inlet's restarts so far
    ph,        \* c -> where c's run is, one of Phases
    out,       \* c -> c's answer, one of Outcomes
    keys,      \* ghost: redraw keys sent in this spell
    told,      \* ghost: notices "unrecognized after one redraw" stored in this spell
    wrong      \* ghost: what a guard should have refused

queueVars == <<now, pc, deadline, started, queue>>
screenVars == <<pane, idle, spell, restarts, ph, out, keys, told, wrong>>
vars == <<queueVars, screenVars>>

Running == {c \in Callers : pc[c] = "running"}

\* The last time c's call may start and still end by its deadline.
LastStart(c) == deadline[c] - Bound[c]

-----------------------------------------------------------------------------

Init ==
    /\ now = 0
    /\ pc = [c \in Callers |-> "idle"]
    /\ deadline = [c \in Callers |-> 0]
    /\ started = [c \in Callers |-> 0]
    /\ queue = <<>>
    /\ pane \in Panes
    /\ idle \in BOOLEAN
    /\ spell = FALSE
    /\ restarts = 0
    /\ ph = [c \in Callers |-> "read"]
    /\ out = [c \in Callers |-> "none"]
    /\ keys = 0
    /\ told = 0
    /\ wrong = {}

\* The call wrapper sets the deadline from the caller's timeout, and the
\* Inlet queues the call.
Call(c) ==
    /\ pc[c] = "idle"
    /\ pc' = [pc EXCEPT ![c] = "queued"]
    /\ deadline' = [deadline EXCEPT ![c] = now + Timeout[c]]
    /\ queue' = Append(queue, c)
    /\ UNCHANGED <<now, started, screenVars>>

\* The oldest call's turn: it starts while its bound fits before its deadline.
Start ==
    /\ queue # <<>>
    /\ Running = {}
    /\ LET c == Head(queue) IN
        /\ Break = "StartLate" \/ now + Bound[c] <= deadline[c]
        /\ pc' = [pc EXCEPT ![c] = "running"]
        /\ started' = [started EXCEPT ![c] = now]
        /\ queue' = Tail(queue)
    /\ UNCHANGED <<now, deadline, screenVars>>

\* A queued call whose bound no longer fits: answered busy at once, without
\* touching the screen, by the Inlet's timer or at its turn. Under InProcess
\* the Inlet's process is in the running call, and answers only after it.
Busy(c) ==
    /\ Break # "StartLate"
    /\ pc[c] = "queued"
    /\ now >= LastStart(c)
    /\ Break = "InProcess" => Running = {}
    /\ pc' = [pc EXCEPT ![c] = "busy"]
    /\ queue' = SelectSeq(queue, LAMBDA x : x # c)
    /\ UNCHANGED <<now, deadline, started, screenVars>>

\* The running call ends, at any time up to its bound, once its run has its
\* answer.
Finish(c) ==
    /\ pc[c] = "running"
    /\ now > started[c]
    /\ ph[c] = "end"
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ UNCHANGED <<now, deadline, started, queue, screenVars>>

-----------------------------------------------------------------------------
(* A typed write's screen check and its redraw (F-548)                     *)

\* A recognized read closes the spell. The ghosts count the next one.
Recognized == spell' = FALSE /\ keys' = 0 /\ told' = 0

\* What a recognized read of an idle session decides, and the run ends: an
\* empty box takes the paste and Enter, and a turn starts; a box with text
\* refuses, nothing typed.
GoesOn(c) ==
    /\ ph' = [ph EXCEPT ![c] = "end"]
    /\ IF pane = "empty"
         THEN out' = [out EXCEPT ![c] = "sent"] /\ idle' = FALSE
         ELSE out' = [out EXCEPT ![c] = "refused"] /\ UNCHANGED idle
    /\ Recognized
    /\ UNCHANGED <<pane, wrong>>

\* The run ends with an answer, the screen as it is.
Ends(c, o) ==
    /\ ph' = [ph EXCEPT ![c] = "end"]
    /\ out' = [out EXCEPT ![c] = o]

\* The key's effect: a garbled pane is drawn again, as what is under it, or
\* stays garbled; a box keeps its text (F-544's capture); a dialog is left
\* as it is.
Redrawn(p) == IF p = "garbled" THEN {"empty", "text", "garbled"} ELSE {p}

\* The redraw goes on an unrecognized read only; under RedrawOnText at any
\* read but an empty box.
RedrawFor(p) == IF Break = "RedrawOnText" THEN p # "empty" ELSE p \in Unrecognized

\* The call's first read: the turn, then the screen. While a turn runs the
\* write is refused, and the screen is not read.
FirstRead(c) ==
    /\ pc[c] = "running" /\ ph[c] = "read"
    /\ IF ~idle
         THEN Ends(c, "refused") /\ UNCHANGED <<pane, idle, spell, keys, told, wrong>>
       ELSE IF ~RedrawFor(pane)
         THEN GoesOn(c)
       ELSE IF spell /\ Break # "TwoRedraws"
         \* The spell's key is spent: refused, no key.
         THEN Ends(c, "refused") /\ UNCHANGED <<pane, idle, spell, keys, told, wrong>>
       ELSE IF ~HasKey
         \* The release's Reading has no redraw key: nothing sent, unknown at once.
         THEN /\ Ends(c, "unknown") /\ spell' = TRUE /\ told' = told + 1
              /\ UNCHANGED <<pane, idle, keys, wrong>>
       ELSE /\ \E p \in Redrawn(pane) : pane' = p
            /\ spell' = TRUE /\ keys' = keys + 1
            /\ wrong' = wrong \cup (IF pane = "text" THEN {"key over text"} ELSE {})
            /\ ph' = [ph EXCEPT ![c] = "redrawn"]
            /\ UNCHANGED <<idle, out, told>>
    /\ UNCHANGED <<queueVars, restarts>>

\* The second read, after the key. Recognized: the write goes on as at a
\* first read. Still unrecognized: unknown, and Mailbox stores one notice to
\* the parent in its answer's step. Under BlindDelivered a read still
\* unrecognized is taken as the box drawn, and the paste goes.
SecondRead(c) ==
    /\ pc[c] = "running" /\ ph[c] = "redrawn"
    /\ IF pane \notin Unrecognized
         THEN GoesOn(c)
       ELSE IF Break = "BlindDelivered"
         THEN /\ Ends(c, "sent") /\ idle' = FALSE
              /\ wrong' = wrong \cup {"pasted unread"}
              /\ UNCHANGED <<pane, spell, keys, told>>
       ELSE /\ Ends(c, "unknown") /\ told' = told + 1
            /\ UNCHANGED <<pane, idle, spell, keys, wrong>>
    /\ UNCHANGED <<queueVars, restarts>>

\* The pane changes by itself, at any time: its drawing goes wrong, a dialog
\* with no hook event shows over an empty box and leaves, a person types
\* into the box or clears it, Claude Code draws the pane again on its own.
PaneMoves ==
    /\ \E p \in Panes \ {pane} :
          /\ p = "dialog" => pane = "empty"
          /\ pane = "dialog" => p = "empty"
          /\ pane' = p
    /\ UNCHANGED <<queueVars, idle, spell, restarts, ph, out, keys, told, wrong>>

\* A turn starts or ends.
TurnMoves ==
    /\ idle' = ~idle
    /\ UNCHANGED <<queueVars, pane, spell, restarts, ph, out, keys, told, wrong>>

\* The Inlet restarts between calls: its memory, and so its spell, is gone.
\* The ghosts count a new spell from here.
Restart ==
    /\ restarts < MaxRestarts /\ Running = {}
    /\ restarts' = restarts + 1
    /\ spell' = FALSE /\ keys' = 0 /\ told' = 0
    /\ UNCHANGED <<queueVars, pane, idle, ph, out, wrong>>

-----------------------------------------------------------------------------

\* What the Inlet must do now, before the clock moves on.
Due ==
    \/ \E c \in Running : now >= started[c] + Bound[c]
    \/ Running = {} /\ queue # <<>>
    \/ \E c \in Callers : ENABLED Busy(c)

Tick ==
    /\ now < MaxTime
    /\ ~Due
    /\ now' = now + 1
    /\ UNCHANGED <<pc, deadline, started, queue, screenVars>>

Next ==
    \/ \E c \in Callers : Call(c) \/ Busy(c) \/ Finish(c) \/ FirstRead(c) \/ SecondRead(c)
    \/ Start
    \/ Tick
    \/ PaneMoves \/ TurnMoves \/ Restart

\* A started call's run goes on: the Inlet's own reads are fair.
Fairness == \A c \in Callers : WF_vars(FirstRead(c)) /\ WF_vars(SecondRead(c))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold                                                          *)

TypeOK ==
    /\ now \in 0..MaxTime
    /\ pc \in [Callers -> States]
    /\ deadline \in [Callers -> Nat]
    /\ started \in [Callers -> Nat]
    /\ queue \in Seq(Callers)
    /\ pane \in Panes /\ idle \in BOOLEAN /\ spell \in BOOLEAN
    /\ restarts \in 0..MaxRestarts
    /\ ph \in [Callers -> Phases] /\ out \in [Callers -> Outcomes]
    /\ keys \in Nat /\ told \in Nat

\* The Inlet runs one call at a time.
OneAtATime == \A a, b \in Running : a = b

\* A call starts only while its bound fits before its deadline.
StartsInTime ==
    \A c \in Callers : pc[c] \in {"running", "done"} => started[c] + Bound[c] <= deadline[c]

\* No caller is still waiting past its deadline: its answer, busy or the run's,
\* came by then, and it waits the deadline and a margin, so it never gives up first.
AnsweredByDeadline ==
    \A c \in Callers : pc[c] \in {"queued", "running"} => now <= deadline[c]

\* At most one redraw key per spell (F-548). TwoRedraws breaks it.
OneKeyPerSpell == keys <= 1

\* At most one notice per spell; with a key, only once the key went.
OneNoticePerSpell == told <= 1 /\ (HasKey => told <= keys)

\* No key goes while the box holds text: a box with text reads recognized
\* (F-544), so the redraw never meets it. RedrawOnText breaks it.
NoKeyOverText == "key over text" \notin wrong

\* The paste goes only after a recognized read of an empty box, never on a
\* read still unrecognized after the key. BlindDelivered breaks it.
PastesOnRead == "pasted unread" \notin wrong

\* A started call's run ends: no loop of keys and reads.
RunEnds == \A c \in Callers : pc[c] = "running" ~> ph[c] = "end"

\* The configurations' callers: a long call and a short one, each with a
\* timeout one tick over its bound, or two over.
LongShort == ("long" :> 4) @@ ("short" :> 2)
Tight == ("long" :> 5) @@ ("short" :> 3)
Loose == ("long" :> 6) @@ ("short" :> 4)

=============================================================================
