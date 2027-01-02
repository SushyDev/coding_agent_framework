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
(* write, and the unreadable prompt it has Sessions open for a write       *)
(* unknown on the screen, F-503c), CodingAgentFramework.Sessions (the     *)
(* prompt's field, its look and its ways out) and CodingAgentFramework.   *)
(* Prompts (the inbox's list of live rows' prompts).                       *)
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
(* `{:unknown, {:screen, :unrecognized}}`, and the agent's unreadable      *)
(* prompt opens (below). A release                                         *)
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
(* A permission menu taller than its pane (F-1014) is read by what stands  *)
(* of it (`Screen.cut_menu/2`), so it is recognized as any menu is: the    *)
(* write waits, no redraw key goes, no unreadable prompt opens, and an     *)
(* open one closes at the next look. Its own card asks for the answer      *)
(* (Menu.tla's Tall).                                                      *)
(*                                                                         *)
(* The unreadable prompt (F-503c). A spell whose one redraw left the      *)
(* screen unrecognized opens one `unreadable` prompt for its agent: the    *)
(* agent row's field, which Mailbox asks Sessions to write at the unknown  *)
(* answer, in place of a notice, and only on a running row. The inbox     *)
(* lists it while the row is live, and tells a delegate's parent; a main   *)
(* session's reaches the app as its limit prompt does. It closes when      *)
(* Sessions' look reads the screen recognized (Look), when its agent ends  *)
(* (End: the inbox no longer lists it), or when someone picks a way out    *)
(* (Way): `redraw` reads the screen, sends the redraw key only over an     *)
(* unrecognized read, and reads again, which is a new spell's key and its  *)
(* second read; `interrupt` sends Escape the same way and ends the spell,  *)
(* so the next write has its own key. `end` is End. A field already set   *)
(* is kept, so a restart's new spell opens no second prompt.              *)
(*                                                                         *)
(* The second opener (F-1095). A write goes only to an idle session, so no *)
(* write meets a dialog that holds the turn, and a dialog `Screen` cannot  *)
(* read has no card of its own. Sessions' look therefore opens the same    *)
(* prompt when two looks in a row read the pane unrecognized while the     *)
(* session file says `waiting` and no prompt of the agent is open          *)
(* (LookUnread). The field is then marked as a look's (`by`). A look's     *)
(* prompt also closes once a look finds the file no longer waiting. A      *)
(* write's never does: its spell's key is spent, so no later write opens   *)
(* one again. So a write that ends unknown over a look's prompt takes the  *)
(* mark off, and so does a redraw picked from it. A file that waits for a  *)
(* person's own panel (`dialog open`), or for a dialog whose request       *)
(* `Intake` holds, which has its card, opens none. Sessions remembers the  *)
(* first look in its process, so a restart (SessionsRestart) asks for two  *)
(* again. Left abstract: that the second look is asked at least one        *)
(* interval after the first, and a look that failed, which decides         *)
(* nothing.                                                                *)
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
    MaxPicks,    \* ways out picked of the unreadable prompt, at most (F-503c)
    CanEnd,      \* the agent may end (F-503c)
    CanWait,     \* the session file may say `waiting` (F-1095)
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "StartLate",      \* a call starts when its turn comes, whatever its deadline
    "InProcess",      \* the Inlet runs a call in its own process: it answers nothing while one runs
    "TwoRedraws",     \* a redraw goes at every unrecognized read: the spell is not kept (F-548)
    "RedrawOnText",   \* a redraw goes at any read but an empty box, a box with text too (F-548)
    "BlindDelivered", \* a read still unrecognized after the redraw is taken as the box drawn (F-548)
    "TwoPrompts",     \* the prompt's field is written over one already set (F-503c)
    "ShowEnded",      \* the inbox lists the prompt of an agent row that ended (F-503c)
    "WayBlind",       \* a way out sends its key without reading the screen first (F-503c)
    "CutUnread",      \* a menu taller than its pane reads unrecognized (F-1014)
    "LookSilent",     \* no look opens the prompt: only a write does (F-1095)
    "OneLook",        \* the first look opens it (F-1095)
    "LookBeside",     \* a look opens it whatever prompt is open (F-1095)
    "PanelTold",      \* a look opens it for a panel a person opened (F-1095)
    "MarkKept"        \* a write that ends unknown leaves a look's mark on the prompt (F-1095)
}

ASSUME Break \in Breaks
ASSUME \A c \in Callers : Bound[c] \in Nat \ {0} /\ Timeout[c] \in Nat
ASSUME HasKey \in BOOLEAN /\ MaxRestarts \in Nat /\ MaxPicks \in Nat /\ CanEnd \in BOOLEAN
ASSUME CanWait \in BOOLEAN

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
\*   cut      a permission menu taller than the pane (recognized, F-1014; a redraw leaves it)
Panes == {"empty", "text", "garbled", "dialog", "cut"}
Unrecognized == {"garbled", "dialog"} \cup (IF Break = "CutUnread" THEN {"cut"} ELSE {})

\* What the session file waits for, beside `idle` (F-1095).
\*   no      it does not say `waiting`
\*   dialog  a dialog that holds the turn
\*   panel   a panel a person opened (`dialog open`)
\*   carded  a dialog whose request `Intake` holds, so its card is open
Waits == {"no", "dialog", "panel", "carded"}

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
    told,      \* ghost: unreadable prompts opened in this spell
    wrong,     \* ghost: what a guard should have refused
    prompt,    \* the agent row's unreadable prompts: 0 or 1 (more only under TwoPrompts)
    ended,     \* the agent row ended
    picks,     \* ways out picked so far
    by,        \* whose the open prompt is by its field: "none", "write" or "look" (F-1095)
    asked,     \* ghost: a write or a redraw that spent its key left the open prompt
    wait,      \* what the session file waits for, one of Waits
    looked     \* Sessions' memory: looks in a row that found the wait and opened no prompt

queueVars == <<now, pc, deadline, started, queue>>
promptVars == <<prompt, by, asked, ended, picks>>
lookVars == <<wait, looked>>
screenVars == <<pane, idle, spell, restarts, ph, out, keys, told, wrong, promptVars,
                lookVars>>
vars == <<queueVars, screenVars>>

\* What the inbox lists: the field of a live row. ShowEnded lists an ended one's.
Shown == IF ended /\ Break # "ShowEnded" THEN 0 ELSE prompt

\* Mailbox asks Sessions to open the prompt at the unknown answer: written on
\* a running row only, and kept when one is open.
Open ==
    /\ prompt' = IF ended THEN prompt
                 ELSE IF prompt = 0 \/ Break = "TwoPrompts" THEN prompt + 1 ELSE prompt
    /\ by' = IF ended \/ (Break = "MarkKept" /\ prompt > 0) THEN by ELSE "write"
    /\ asked' = (asked \/ ~ended)

\* The prompt's field is taken off the row.
Closed == prompt' = 0 /\ by' = "none" /\ asked' = FALSE

\* What a key sent over the pane, or a prompt opened for it, does wrong.
KeyOver == IF pane = "text" THEN {"key over text"}
           ELSE IF pane = "cut" THEN {"key over menu"} ELSE {}
PromptOver == IF pane = "cut" THEN {"prompt over menu"} ELSE {}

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
    /\ prompt = 0
    /\ ended = FALSE
    /\ picks = 0
    /\ by = "none"
    /\ asked = FALSE
    /\ wait = "no"
    /\ looked = 0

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
\* empty box takes the paste and Enter, and a turn starts; a box with text or
\* a menu refuses, nothing typed.
GoesOn(c) ==
    /\ ph' = [ph EXCEPT ![c] = "end"]
    /\ IF pane = "empty"
         THEN out' = [out EXCEPT ![c] = "sent"] /\ idle' = FALSE
         ELSE out' = [out EXCEPT ![c] = "refused"] /\ UNCHANGED idle
    /\ Recognized
    /\ UNCHANGED <<pane, wrong, promptVars, lookVars>>

\* The run ends with an answer, the screen as it is.
Ends(c, o) ==
    /\ ph' = [ph EXCEPT ![c] = "end"]
    /\ out' = [out EXCEPT ![c] = o]

\* The key's effect: a garbled pane is drawn again, as what is under it, or
\* stays garbled; a box keeps its text (F-544's capture); a dialog or a menu
\* is left as it is.
Redrawn(p) == IF p = "garbled" THEN {"empty", "text", "garbled", "cut"} ELSE {p}

\* The redraw goes on an unrecognized read only; under RedrawOnText at any
\* read but an empty box.
RedrawFor(p) == IF Break = "RedrawOnText" THEN p # "empty" ELSE p \in Unrecognized

\* The call's first read: the turn, then the screen. While a turn runs the
\* write is refused, and the screen is not read.
FirstRead(c) ==
    /\ pc[c] = "running" /\ ph[c] = "read"
    /\ IF ~idle
         THEN /\ Ends(c, "refused")
              /\ UNCHANGED <<pane, idle, spell, keys, told, wrong, promptVars, lookVars>>
       ELSE IF ~RedrawFor(pane)
         THEN GoesOn(c)
       ELSE IF spell /\ Break # "TwoRedraws"
         \* The spell's key is spent: refused, no key.
         THEN /\ Ends(c, "refused")
              /\ UNCHANGED <<pane, idle, spell, keys, told, wrong, promptVars, lookVars>>
       ELSE IF ~HasKey
         \* The release's Reading has no redraw key: nothing sent, unknown at once.
         THEN /\ Ends(c, "unknown") /\ spell' = TRUE /\ told' = told + 1 /\ Open
              /\ wrong' = wrong \cup PromptOver
              /\ UNCHANGED <<pane, idle, keys, ended, picks, lookVars>>
       ELSE /\ \E p \in Redrawn(pane) : pane' = p
            /\ spell' = TRUE /\ keys' = keys + 1
            /\ wrong' = wrong \cup KeyOver
            /\ ph' = [ph EXCEPT ![c] = "redrawn"]
            /\ UNCHANGED <<idle, out, told, promptVars, lookVars>>
    /\ UNCHANGED <<queueVars, restarts>>

\* The second read, after the key. Recognized: the write goes on as at a
\* first read. Still unrecognized: unknown, and Mailbox has the unreadable
\* prompt opened in its answer's step (F-503c). Under BlindDelivered a read still
\* unrecognized is taken as the box drawn, and the paste goes.
SecondRead(c) ==
    /\ pc[c] = "running" /\ ph[c] = "redrawn"
    /\ IF pane \notin Unrecognized
         THEN GoesOn(c)
       ELSE IF Break = "BlindDelivered"
         THEN /\ Ends(c, "sent") /\ idle' = FALSE
              /\ wrong' = wrong \cup {"pasted unread"}
              /\ UNCHANGED <<pane, spell, keys, told, promptVars, lookVars>>
       ELSE /\ Ends(c, "unknown") /\ told' = told + 1 /\ Open
            /\ wrong' = wrong \cup PromptOver
            /\ UNCHANGED <<pane, idle, spell, keys, ended, picks, lookVars>>
    /\ UNCHANGED <<queueVars, restarts>>

\* The pane changes by itself, at any time: its drawing goes wrong, a dialog
\* with no hook event or a menu shows over an empty box and leaves, a person types
\* into the box or clears it, Claude Code draws the pane again on its own.
PaneMoves ==
    /\ \E p \in Panes \ {pane} :
          /\ p \in {"dialog", "cut"} => pane = "empty"
          /\ pane \in {"dialog", "cut"} => p = "empty"
          /\ pane' = p
    /\ UNCHANGED <<queueVars, idle, spell, restarts, ph, out, keys, told, wrong, promptVars,
                   lookVars>>

\* A turn starts or ends. A file that says `waiting` is not idle.
TurnMoves ==
    /\ wait = "no"
    /\ idle' = ~idle
    /\ UNCHANGED <<queueVars, pane, spell, restarts, ph, out, keys, told, wrong, promptVars,
                   lookVars>>

\* The session file says `waiting`, or no longer, or for another reason: at any
\* time, since the file and the pane are not written in one step.
WaitMoves ==
    /\ CanWait
    /\ \E w \in Waits \ {wait} : wait' = w
    /\ idle' = FALSE
    /\ UNCHANGED <<queueVars, pane, spell, restarts, ph, out, keys, told, wrong, promptVars,
                   looked>>

\* The Inlet restarts between calls: its memory, and so its spell, is gone.
\* The ghosts count a new spell from here.
Restart ==
    /\ restarts < MaxRestarts /\ Running = {}
    /\ restarts' = restarts + 1
    /\ spell' = FALSE /\ keys' = 0 /\ told' = 0
    /\ UNCHANGED <<queueVars, pane, idle, ph, out, wrong, promptVars, lookVars>>

-----------------------------------------------------------------------------
(* The unreadable prompt's close (F-503c) and its second opener (F-1095)   *)

\* Sessions' look, an Inlet call of its own: a recognized read closes the
\* prompt. It writes nothing to the Inlet's spell, which the next write closes.
Look ==
    /\ Running = {} /\ (prompt > 0 \/ looked > 0) /\ ~ended
    /\ pane \notin Unrecognized
    /\ Closed /\ looked' = 0
    /\ UNCHANGED <<queueVars, pane, idle, spell, restarts, ph, out, keys, told, wrong, ended, picks,
                   wait>>

\* The file waits at a dialog that no card is open for.
Alone == \/ wait = "dialog"
         \/ wait = "panel" /\ Break = "PanelTold"
         \/ wait = "carded" /\ Break = "LookBeside"

\* Sessions' look reads the pane unrecognized (F-1095), then the session file.
\* The first such look in a row is remembered, and the next opens the prompt. A
\* look whose file does not wait so forgets the first, and closes a look's own
\* prompt. An open prompt is otherwise kept as it is.
LookUnread ==
    /\ CanWait /\ Running = {} /\ ~ended
    /\ pane \in Unrecognized
    /\ IF ~Alone
         THEN /\ looked' = 0
              /\ IF by = "look"
                   THEN /\ Closed
                        /\ wrong' = wrong \cup (IF asked THEN {"closed a write's"} ELSE {})
                   ELSE UNCHANGED <<prompt, by, asked, wrong>>
       ELSE IF prompt > 0 /\ Break # "LookBeside"
         THEN looked' = 0 /\ UNCHANGED <<prompt, by, asked, wrong>>
       ELSE IF Break = "LookSilent" \/ (looked = 0 /\ Break # "OneLook")
         THEN /\ looked < 2 /\ looked' = looked + 1
              /\ UNCHANGED <<prompt, by, asked, wrong>>
       ELSE /\ prompt' = prompt + 1 /\ by' = "look" /\ looked' = 0
            /\ wrong' = wrong \cup PromptOver
                     \cup (IF looked = 0 THEN {"told at one look"} ELSE {})
                     \cup (IF wait = "panel" THEN {"prompt for a panel"} ELSE {})
                     \cup (IF wait = "carded" THEN {"prompt beside a card"} ELSE {})
            /\ UNCHANGED asked
    /\ UNCHANGED <<queueVars, pane, idle, spell, restarts, ph, out, keys, told, ended, picks, wait>>

\* Sessions restarts: its memory of the first look is gone, and the field stays.
SessionsRestart ==
    /\ looked > 0
    /\ looked' = 0
    /\ UNCHANGED <<queueVars, pane, idle, spell, restarts, ph, out, keys, told, wrong, promptVars,
                   wait>>

\* The agent ends: the `end` way out, or any other end. The row is no longer
\* live, so the inbox no longer lists its prompt.
End ==
    /\ CanEnd /\ ~ended
    /\ ended' = TRUE
    /\ UNCHANGED <<queueVars, pane, idle, spell, restarts, ph, out, keys, told, wrong, prompt, picks,
                   by, asked, lookVars>>

\* What a way's key does: the redraw key as a typed write's; Escape leaves
\* a dialog with no hook event or a menu, or leaves it shown, and draws
\* nothing else.
Keyed(w, p) == IF w = "redraw" THEN Redrawn(p)
               ELSE IF p \in {"dialog", "cut"} THEN {"empty", p} ELSE {p}

\* A way out, `redraw` picked by the parent or a person, or `interrupt` by a
\* person alone (F-996: MCP refuses it to a parent before this step): one
\* Inlet call, run while no other runs. It reads the screen first, and a
\* recognized read sends no key, closing the prompt and the spell. Over an
\* unrecognized read it sends its key and reads again: recognized closes
\* both. Still unrecognized, a redraw's key was a new spell's, and that
\* spell's prompt opens in the old one's place; an interrupt's ends the
\* spell and closes the prompt, so the next write sends its own key.
\* Under WayBlind the key goes without the first read.
Way(w) ==
    /\ prompt > 0 /\ ~ended /\ picks < MaxPicks /\ Running = {}
    \* A release with no redraw key refuses the redraw, sending nothing.
    /\ w = "redraw" => HasKey
    /\ picks' = picks + 1
    /\ IF pane \notin Unrecognized /\ Break # "WayBlind"
         THEN /\ Closed /\ Recognized
              /\ UNCHANGED <<pane, wrong>>
       ELSE \E p \in Keyed(w, pane) :
            /\ pane' = p
            /\ wrong' = wrong \cup KeyOver
            /\ IF p \notin Unrecognized
                 THEN Closed /\ Recognized
               ELSE IF w = "redraw"
                 THEN /\ prompt' = IF Break = "TwoPrompts" THEN prompt + 1 ELSE prompt
                      /\ by' = "write" /\ asked' = TRUE
                      /\ spell' = TRUE /\ keys' = 1 /\ told' = 1
               ELSE Closed /\ spell' = FALSE /\ keys' = 0 /\ told' = 0
    /\ looked' = 0
    /\ UNCHANGED <<queueVars, idle, restarts, ph, out, ended, wait>>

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
    \/ PaneMoves \/ TurnMoves \/ WaitMoves \/ Restart \/ SessionsRestart
    \/ Look \/ LookUnread \/ End \/ \E w \in {"redraw", "interrupt"} : Way(w)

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
    /\ prompt \in Nat /\ ended \in BOOLEAN /\ picks \in 0..MaxPicks
    /\ by \in {"none", "write", "look"} /\ (by = "none" <=> prompt = 0)
    /\ asked \in BOOLEAN /\ wait \in Waits /\ looked \in 0..2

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

\* At most one unreadable prompt opened per spell; with a key, only once the
\* key went.
OneNoticePerSpell == told <= 1 /\ (HasKey => told <= keys)

\* No key goes while the box holds text: a box with text reads recognized
\* (F-544), so the redraw never meets it. RedrawOnText breaks it.
NoKeyOverText == "key over text" \notin wrong

\* No key of a write or of a way out goes to a menu, and no unreadable prompt
\* opens for one: its card is the one prompt (F-1014). CutUnread breaks both.
NoKeyOverMenu == "key over menu" \notin wrong
NoPromptOverMenu == "prompt over menu" \notin wrong

\* The paste goes only after a recognized read of an empty box, never on a
\* read still unrecognized after the key. BlindDelivered breaks it.
PastesOnRead == "pasted unread" \notin wrong

\* At most one unreadable prompt is open for the agent (F-503c). TwoPrompts
\* breaks it.
OnePromptPerAgent == prompt <= 1

\* No prompt is shown for an agent that ended (F-503c). ShowEnded breaks it.
NoPromptForEnded == ended => Shown = 0

\* Two looks in a row that find the session waiting at a dialog nobody can read
\* leave its prompt open (F-1095). LookSilent breaks it: the agent waits, and
\* nobody is asked.
ToldAtTwoLooks == looked <= 1

\* One look is not enough: a pane may be read half drawn. OneLook breaks it.
NotAtOneLook == "told at one look" \notin wrong

\* No look's prompt opens for a person's own panel, nor beside the card of the
\* dialog's held request. PanelTold and LookBeside break them.
NoPromptForPanel == "prompt for a panel" \notin wrong
NoPromptBesideCard == "prompt beside a card" \notin wrong

\* A prompt whose key is spent closes only at a recognized read, a way out or
\* the end: no later write would open it again. MarkKept breaks it.
WritesPromptStays == "closed a write's" \notin wrong

\* A started call's run ends: no loop of keys and reads.
RunEnds == \A c \in Callers : pc[c] = "running" ~> ph[c] = "end"

\* The configurations' callers: a long call and a short one, each with a
\* timeout one tick over its bound, or two over.
LongShort == ("long" :> 4) @@ ("short" :> 2)
Tight == ("long" :> 5) @@ ("short" :> 3)
Loose == ("long" :> 6) @@ ("short" :> 4)

=============================================================================
