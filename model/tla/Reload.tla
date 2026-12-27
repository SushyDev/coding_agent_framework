------------------------------- MODULE Reload -------------------------------
(***************************************************************************)
(* The operator's reload of an interactive session's plugins (F-233) into  *)
(* a session whose waiter holds its turn (F-241). Every turn's end starts  *)
(* the session's waiter, an `asyncRewake` Stop hook that runs on after the *)
(* turn ended: Intake holds it, and a text handed to it wakes the session  *)
(* with a turn of its own, whatever is in the box. So a reload typed while *)
(* a waiter holds can have a woken turn start between its keys and its     *)
(* Enter, and its Enter go into that running turn. A reload must reach     *)
(* exactly these sessions: every idle session the framework delivers to   *)
(* by the waiter has one held.                                             *)
(*                                                                         *)
(* The design: in one step of Mailbox, with a waiter that holds the ended  *)
(* turn, the reload is refused `message_due` while a row to the session is *)
(* open (queued or sending), so the row goes first by the waiter, which    *)
(* carries a text of any length. Else the waiter's hold ends with a pass   *)
(* (Hold's Passed, by its decider: the program exits 0 and wakes nothing), *)
(* and no waiter holds until a turn of the session ends. The reload waits, *)
(* bounded, for the turn idle with no waiter and an empty box, and is      *)
(* typed in one step of the Inlet, keys then Enter, as a typed row is. A   *)
(* row that comes meanwhile has no waiter to go to, so it is typed too, in *)
(* a step of the Inlet of its own: before the reload or after it, never    *)
(* into it. At the bound with nothing typed the reload is unknown.         *)
(*                                                                         *)
(* With no waiter to pass, the Inlet reads the turn again in its own step, *)
(* and types or refuses at once (F-986). A turn may end between the two    *)
(* reads, and its waiter hold then, which Mailbox did not pass: so the     *)
(* reload goes back for that pass (SecondPass), once. A turn that begins   *)
(* and ends once more is refused, not followed. Left abstract: it goes     *)
(* back only within its bound, past which the Inlet's refusal stands.      *)
(*                                                                         *)
(* The release (F-986, with Unread): the Inlet types only into a session   *)
(* whose release is known, and a start whose read of it failed runs with   *)
(* none until a later read. A waiter passed then leaves the session with   *)
(* no way in: a row has no waiter and is not typed. So no waiter is passed *)
(* before the release is known (PassedHasWayIn): the reload is refused in  *)
(* Mailbox's step, and the switch waits for the release within its bound.  *)
(* A release that Screen has no reading for can't be typed into either:    *)
(* it stays not `known` here, and both acts are refused with it by name.   *)
(* A session may still rest with neither: a waiter's own deadline ends it. *)
(*                                                                         *)
(* Models Mailbox.reload_plugins/3 (its checks and the pass in Mailbox's   *)
(* step, the wait and the write in its task), Intake.pass_waiter/4, and    *)
(* Inlet's one write at a time (Inlet.type/4, Inlet.reload_plugins/3). Of  *)
(* Delivery.tla it keeps only what the reload meets: rows in order, one in *)
(* flight, by the waiter while one holds, else typed into an idle turn.    *)
(*                                                                         *)
(* The switch (F-353): the operator's `/model <m>` or `/effort <l>` into   *)
(* the same session, typed only into an idle turn as the reload is. It     *)
(* differs in two ways. It waits for a turn under way to end, and for a    *)
(* row open to the session to go first by the waiter, within a bound;      *)
(* past it, `busy` with nothing typed. Once the turn reads idle with no    *)
(* row open it passes the waiter as the reload does, and types in one      *)
(* step of the Inlet. Then it reads back: Claude Code may not take the     *)
(* command (a model it does not know, a level the model lowers), so the    *)
(* row moves to the operator's word only once a Registry read of a status  *)
(* line drawn since the Enter shows it. A read since the Enter is not      *)
(* enough: the status line is drawn some time after a change, so the       *)
(* reading a read finds may be a draw from before (OldDraw). Past the      *)
(* read-back's bound it is `unknown` and the row is unchanged. A person's  *)
(* own `/model` or `/effort` in the session moves it too, when idle.       *)
(* One value stands for either setting: a model and an effort are read     *)
(* back alike, each from its own field of the status line.                 *)
(*                                                                         *)
(* The switch models Mailbox.set_model/4 and set_effort/4 (their wait,     *)
(* pass and read-back, F-356), Inlet.command/4, the Registry's read of a   *)
(* session's status line (`line_model`, `line_effort`, F-347; a draw is    *)
(* told by `line_digest`), and Sessions.switched/5's write of the row.     *)
(*                                                                         *)
(* The switch to the value in force (F-357, F-356's new-1), with InForce:  *)
(* a reading first read within `switch_fresh:` that names the value        *)
(* answers ok with nothing typed, and the row is written from it           *)
(* (SwitchInForce). A reading names what the session ran at when it was    *)
(* drawn, so a person's own switch not drawn yet leaves it naming the old  *)
(* value: the shortcut cannot promise RowReadBack's "since the Enter",     *)
(* only that the session ran at the value within the bound (InForceRecent) *)
(* . The bound is abstract: Age is the step where it passes, and the       *)
(* session's values since then are `recent`. A read is fresh when the draw *)
(* it finds came since the last Age. That rests on the status line's       *)
(* `refreshInterval` (Accounts.prepare/3): `line_at` is the first read of  *)
(* a reading's bytes, not its draw, and with a draw every interval R the    *)
(* bytes a read finds are at most R old, so the model's bound is           *)
(* `switch_fresh:` plus R. Without it a reading first read now may have    *)
(* been drawn long before. With InForce, Claude Code also draws at that     *)
(* interval when nothing changed (Draw with `line = live`).                *)
(*                                                                         *)
(* The reconnect (F-781): the operator's `/mcp reconnect <server>` goes as *)
(* the reload goes, by the same actions, and the reload's properties are   *)
(* its own: measured on 2.1.354, it is a local command that runs no turn.  *)
(* With Reconnect it is a reconnect of `caf`, the framework's own server,  *)
(* whose Enter cuts every call the session has open on that connection:    *)
(* the client tells the model the call may have run, and the call's answer *)
(* is lost while its work goes on. So it is refused `open_calls` while one *)
(* is open, read in the Inlet's step with the turn (ReconnectRefused). A   *)
(* call may open at any time, a background agent's in an idle turn too,    *)
(* so a call that opens between the reconnect's keys and its Enter is cut: *)
(* the check promises only that no call open when it read them is cut      *)
(* (CheckedNotCut), not that none is. A call is open until its answer is   *)
(* written to the agent's connection (the write returned, was refused or   *)
(* raised), and only while its request process is alive in this life of    *)
(* the node: one whose process is gone, by a crash or a restart, leaves    *)
(* `open` as an answered one does (CallAnswered), so a row left `called`   *)
(* never refuses a reconnect.                                              *)
(* Models Mailbox.reconnect_mcp/4 and Inlet.reconnect_mcp/4 as the reload, *)
(* and MCP's act `reconnect_mcp` with the open calls it reads.             *)
(*                                                                         *)
(* The question (F-796, with Ask). On 2.1.354 a `/model` into a session   *)
(* whose prompt cache is warm switches nothing at its Enter: Claude Code   *)
(* draws a dialog, "Switch model?", that names the new model, and switches *)
(* only on its Yes. A person's own `/model` may draw one too. The act      *)
(* presses Enter once, in a step of the Inlet that reads the screen first, *)
(* and only into a dialog drawn since its Enter that names the value it    *)
(* asked for (Press). A person may answer the dialog first, Yes or No;     *)
(* then there is no dialog for the act's step, and it presses nothing.     *)
(* The read-back is as before: a press is not a switch, and an act that    *)
(* ends after its press with no draw naming the value is unknown. Its      *)
(* bound for the press covers the dialog's draw (assumed, to check: the    *)
(* dialog is drawn within it), so the act never ends with its own dialog   *)
(* unpressed on the screen. A dialog on the screen keeps every write out,  *)
(* and a person who opened one answers it.                                 *)
(*                                                                         *)
(* Not held: a person who escapes the act's dialog and types their own     *)
(* `/model` of the same value before the act's step draws a dialog the act *)
(* cannot tell from its own, so the act presses it. That press switches to *)
(* the value both asked for. PressNamesAsked holds; a press into only the  *)
(* act's own dialog would need the dialog to say who caused it.            *)
(*                                                                         *)
(* The question models Inlet.command/4's press (`Screen`'s `:model_switch` *)
(* dialog) and Mailbox.set_model/4's bound for it.                         *)
(*                                                                         *)
(* Left abstract: time (the reload's bound is a step it may take while it  *)
(* waits); the screen, but for what the keys put in the box; the result    *)
(* line (F-233); restarts (Delivery.tla); rows too long to type (F-240).   *)
(* Assumed, to check on the real program: `/reload-plugins`, `/model` and  *)
(* `/effort` run no turn, so their Enter starts no Stop hook and no        *)
(* waiter; the status line is drawn again after a change of its model or   *)
(* its effort (F-347).                                                     *)
(*                                                                         *)
(* Fairness: Mailbox's, Intake's, the Inlet's, the Registry's and Claude   *)
(* Code's own steps happen while they stay possible. Rows, a person's      *)
(* prompts and own switches, the operator's reloads and switches, and a    *)
(* waiter's own deadline happen or not.                                    *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Reload_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Msgs,        \* the rows to the session, by id, in the order they are due
    MaxPrompts,  \* a person's prompts
    MaxReloads,  \* the operator's reloads
    MaxSwitches, \* the operator's switches
    MaxOwn,      \* a person's own switches, typed in the session
    Values,      \* the models (or levels) a session may run at
    InForce,     \* TRUE: the refresh interval, and the switch to the value in force
    Calls,       \* the session's calls on caf's connection, by id
    Reconnect,   \* TRUE: the operator's act is the reconnect of caf, not the reload
    Ask,         \* TRUE: a `/model` may draw the "Switch model?" dialog (2.1.354)
    Unread,      \* TRUE: the session's release is not known at first
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "TypeWhileHeld",  \* the reload is typed while the waiter holds: no pass
    "PassWithDue",    \* the waiter is passed with a row to the session open
    "NoBound",        \* the reload waits for the hold's end with no bound
    "NoSecondPass",   \* a waiter that the Inlet read, and Mailbox did not, refuses the reload
    "PassAgain",      \* the reload goes back for a pass each time the Inlet reads a waiter
    "PassNoRelease",  \* a waiter is passed with the release not known
    "NoInletStep",    \* a typed row's keys go while the reload's are in the box
    "TypeInTurn",     \* the switch is typed without waiting for the turn's end
    "RowBeforeReadBack", \* the row moves at the switch's Enter, with no read-back
    "OldDraw",        \* the read-back takes a read after the Enter of a draw before it
    "StaleInForce",   \* the value in force answers from a reading older than the bound
    "NoCallCheck",    \* the reconnect of caf is typed with a call open on its connection
    "PressBlind"      \* the act presses Enter after its command without reading the screen
}

ASSUME Break \in Breaks
ASSUME MaxPrompts \in Nat /\ MaxReloads \in Nat
ASSUME MaxSwitches \in Nat /\ MaxOwn \in Nat /\ Values # {}
ASSUME InForce \in BOOLEAN /\ Reconnect \in BOOLEAN /\ Ask \in BOOLEAN /\ Unread \in BOOLEAN
ASSUME "none" \notin Values

Rows == {"none", "queued", "sending", "delivered"}
\* "asked": Mailbox found no waiter to pass, the Inlet reads next. "back": the Inlet read one,
\* Mailbox reads next. "again": as "asked", after "back". "waiting": the waiter was passed.
Pending == {"asked", "back", "again", "waiting", "typing"}
Reloads == {"none", "ok", "refused", "unknown"} \cup Pending
Answered == {"ok", "refused", "unknown"}
Switches == {"none", "waiting", "typing", "confirming", "ok", "busy", "unknown"}
SwitchAnswered == {"ok", "busy", "unknown"}

VARIABLES
    turn,     \* Claude Code: the session's turn, "idle" or "running"
    waiter,   \* Intake: the session's waiter, "none", "held" or "deciding" (text in flight)
    row,      \* Mailbox's table: m -> its status
    via,      \* Mailbox's table: m -> "waiter", "typed" or "" while unsent
    box,      \* the screen: whose keys are in the box, "row", "reload", "switch" or ""
    inlet,    \* the Inlet: the writes whose keys went and whose Enter has not
    reload,   \* the operator's reload in hand: its state
    reloads,  \* how many reloads were asked
    prompts,  \* how many prompts a person typed
    passedDue,\* ghost: the rows open when a pass ended the waiter's hold
    wrong,    \* ghost: what went wrong
    live,     \* Claude Code: the value the session runs at
    line,     \* the status line: the value its last draw names
    seen,     \* the Registry: the value its last read of the status line found
    drawn,    \* the status line was drawn since the switch's Enter
    fresh,    \* the Registry has read such a draw since the Enter
    afterRead,\* the Registry has read the status line at all since the Enter
    switch,   \* the operator's switch in hand: its state
    target,   \* the value it asks for
    switches, \* how many switches were asked
    owns,     \* how many own switches a person typed
    rowVal,   \* Sessions: the value on the agent row
    ranAt,    \* ghost: the values the session has run at since the switch's Enter
    badRow,   \* ghost: the row was moved to a value the session has not run at since
    lineFresh,\* the status line's last draw came within the bound
    seenFresh,\* the Registry's last read found such a draw
    recent,   \* ghost: the values the session ran at within the bound
    badForce, \* ghost: the value in force answered a value not in `recent`
    open,     \* caf: the session's calls on its connection, answer not yet written
    made,     \* the calls made so far
    atCheck,  \* ghost: the calls open when the reconnect's check read them
    cut,      \* ghost: the calls a reconnect's Enter cut
    known,    \* Sessions: the session's release is on its row, so the Inlet types into it
    askFor,   \* the screen: the value the "Switch model?" dialog names, or "none"
    askBy,    \* ghost: who caused that dialog, "act" or "own" ("" with none)
    askSince, \* the dialog was drawn since the switch's Enter
    pressed,  \* the act has pressed (it presses once)
    badPress  \* ghost: a press went into no dialog, or one the act may not press

forceVars == <<lineFresh, seenFresh, recent, badForce>>
askVars == <<askFor, askBy, askSince, pressed, badPress>>
switchVars == <<live, line, seen, drawn, fresh, afterRead, switch, target, switches, owns,
                rowVal, ranAt, badRow, forceVars, askVars>>
\* What no step of Before changes: the calls, and the release.
callVars == <<open, made, atCheck, cut, known>>

NoAsk == askFor = "none"

vars == <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
          switchVars, callVars>>

Open == {m \in Msgs : row[m] \in {"queued", "sending"}}

\* Mailbox's order: the first row due goes, and only while none is in flight.
First(m) ==
    /\ row[m] = "queued"
    /\ \A k \in Msgs : k < m => row[k] # "queued"
    /\ \A k \in Msgs : row[k] # "sending"

\* Keys typed into the box: noted when another write's keys are still in it.
Keys(w) ==
    /\ box' = w
    /\ inlet' = inlet \cup {w}
    /\ wrong' = IF box # "" THEN wrong \cup {"keys into another write"} ELSE wrong

\* An Enter: the box's text goes in, and starts a turn unless it is the
\* reload (a local command). Noted when the turn already runs.
Enter(w, starts) ==
    /\ w \in inlet
    /\ inlet' = inlet \ {w}
    /\ box' = ""
    /\ turn' = IF starts THEN "running" ELSE turn
    /\ wrong' = IF turn = "running" THEN wrong \cup {"enter into a running turn"} ELSE wrong

-----------------------------------------------------------------------------
(* Rows and their two transports *)

Due(m) ==
    /\ row[m] = "none"
    /\ row' = [row EXCEPT ![m] = "queued"]
    /\ UNCHANGED <<turn, waiter, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   switchVars>>

\* Mailbox hands the first row to the waiter that holds (Intake.deliver).
Hand(m) ==
    /\ First(m) /\ waiter = "held"
    /\ waiter' = "deciding"
    /\ row' = [row EXCEPT ![m] = "sending"]
    /\ via' = [via EXCEPT ![m] = "waiter"]
    /\ UNCHANGED <<turn, box, inlet, reload, reloads, prompts, passedDue, wrong, switchVars>>

\* The waiter's program exits 2 with the text: Claude Code wakes the session
\* with it, a turn of its own, or queues it into the one running. The box's
\* keys stay where they are.
Wakes(m) ==
    /\ waiter = "deciding" /\ row[m] = "sending" /\ via[m] = "waiter"
    /\ waiter' = "none"
    /\ turn' = "running"
    /\ row' = [row EXCEPT ![m] = "delivered"]
    /\ UNCHANGED <<via, box, inlet, reload, reloads, prompts, passedDue, wrong, switchVars>>

\* With no waiter, Mailbox types the first row (Inlet.type/4): in the
\* Inlet's one step, into an idle turn with an empty box, no other write in
\* it. Under NoInletStep it goes while another write's keys are in the box.
TypedKeys(m) ==
    /\ First(m) /\ waiter = "none" /\ turn = "idle" /\ NoAsk /\ known
    /\ (inlet = {} /\ box = "") \/ (Break = "NoInletStep" /\ inlet # {})
    /\ Keys("row")
    /\ row' = [row EXCEPT ![m] = "sending"]
    /\ via' = [via EXCEPT ![m] = "typed"]
    /\ UNCHANGED <<turn, waiter, reload, reloads, prompts, passedDue, switchVars>>

\* Its Enter, in the same step of the Inlet; the transcript's user line
\* settles the row (abstract: at once).
TypedEnter(m) ==
    /\ row[m] = "sending" /\ via[m] = "typed"
    /\ Enter("row", TRUE)
    /\ row' = [row EXCEPT ![m] = "delivered"]
    /\ UNCHANGED <<waiter, via, reload, reloads, prompts, passedDue, switchVars>>

-----------------------------------------------------------------------------
(* Claude Code and a person *)

\* A turn ends: its Stop hook starts the session's next waiter.
TurnEnds ==
    /\ turn = "running" /\ inlet = {}
    /\ turn' = "idle"
    /\ waiter' = IF waiter = "none" THEN "held" ELSE waiter
    /\ UNCHANGED <<row, via, box, inlet, reload, reloads, prompts, passedDue, wrong, switchVars>>

\* A person's prompt starts a turn.
Prompt ==
    /\ prompts < MaxPrompts /\ turn = "idle" /\ box = "" /\ NoAsk
    /\ turn' = "running"
    /\ prompts' = prompts + 1
    /\ UNCHANGED <<waiter, row, via, box, inlet, reload, reloads, passedDue, wrong, switchVars>>

\* The waiter's own deadline: its response ends empty.
WaiterExpires ==
    /\ waiter = "held"
    /\ waiter' = "none"
    /\ UNCHANGED <<turn, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   switchVars>>

\* A person's own `/model` or `/effort`, typed through a viewer into an idle
\* session with an empty box: a local command, keys and Enter abstracted to
\* one step. It moves the value; the status line follows later (Draw).
Own(v) ==
    /\ owns < MaxOwn /\ turn = "idle" /\ box = "" /\ inlet = {} /\ NoAsk
    /\ owns' = owns + 1
    /\ live' = v
    /\ ranAt' = IF switch = "confirming" THEN ranAt \cup {v} ELSE ranAt
    /\ recent' = IF InForce THEN recent \cup {v} ELSE recent
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   line, seen, drawn, fresh, afterRead, switch, target, switches, rowVal, badRow,
                   lineFresh, seenFresh, badForce, askVars>>

\* Claude Code draws its status line again once a value it shows changed
\* (F-347: `mainLoopModel` and `effortValue` are among the inputs it
\* watches), some time after the change; with InForce also every refresh
\* interval, with nothing changed. A draw is within the bound until Age.
Draw ==
    /\ line # live \/ InForce
    /\ line' = live
    /\ drawn' = (drawn \/ switch = "confirming")
    /\ lineFresh' = InForce
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, seen, fresh, afterRead, switch, target, switches, owns, rowVal, ranAt,
                   badRow, seenFresh, recent, badForce, askVars>>

\* The Registry reads the status line's reading (`Registry.read/2`): the
\* last draw. A read of a draw made since the switch's Enter is fresh.
Read ==
    /\ seen' = line
    /\ afterRead' = (afterRead \/ switch = "confirming")
    /\ fresh' = (fresh \/ (switch = "confirming" /\ drawn))
    /\ seenFresh' = lineFresh
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, line, drawn, switch, target, switches, owns, rowVal, ranAt, badRow,
                   lineFresh, recent, badForce, askVars>>

\* The fresh bound passes (InForce): the draws so far, and the reading the
\* Registry holds, are older than it, and the session's values within the
\* bound are the one it runs at now.
Age ==
    /\ InForce
    /\ lineFresh' = FALSE /\ seenFresh' = FALSE /\ recent' = {live}
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, line, seen, drawn, fresh, afterRead, switch, target, switches, owns,
                   rowVal, ranAt, badRow, badForce, askVars>>

-----------------------------------------------------------------------------
(* The reload *)

\* A waiter passed before the release is known: no text can go in then.
NoWayIn == IF known THEN wrong ELSE wrong \cup {"passed with no release known"}

\* Mailbox's one step for the reload: refused while the release is not known,
\* or while a row is open with the waiter there for it (`message_due`); else
\* the waiter that holds an ended turn is passed and the reload waits for
\* its write. With no waiter to pass, `next`: the Inlet reads the turn.
\* Under PassWithDue the open rows are not looked at; under TypeWhileHeld
\* the waiter is not passed.
Pass(next) ==
    IF ~known /\ Break # "PassNoRelease"
          THEN reload' = "refused" /\ UNCHANGED <<waiter, passedDue, wrong>>
    ELSE IF turn = "running" \/ waiter = "none"
          THEN reload' = next /\ UNCHANGED <<waiter, passedDue, wrong>>
    ELSE IF waiter = "deciding" \/ (Open # {} /\ Break # "PassWithDue")
          THEN reload' = "refused" /\ UNCHANGED <<waiter, passedDue, wrong>>
    ELSE IF Break # "TypeWhileHeld"
          THEN /\ waiter' = "none"
               /\ passedDue' = passedDue \cup Open
               /\ wrong' = NoWayIn
               /\ reload' = "waiting"
    ELSE reload' = "waiting" /\ UNCHANGED <<waiter, passedDue, wrong>>

\* The operator asks.
Asks ==
    /\ reload \in {"none"} \cup Answered /\ reloads < MaxReloads
    /\ reloads' = reloads + 1
    /\ Pass("asked")
    /\ UNCHANGED <<turn, row, via, box, inlet, prompts, switchVars>>

\* The Inlet's step reads a turn or a screen it does not type into: refused.
\* But a waiter read here first, which Mailbox did not pass, sends the
\* reload back for it. Under NoSecondPass it does not; under PassAgain each
\* waiter read does.
InletRefuses ==
    /\ reload \in {"asked", "again"} /\ inlet = {}
    /\ turn = "running" \/ waiter # "none" \/ box # "" \/ ~NoAsk \/ ~known
    /\ LET held == known /\ turn = "idle" /\ waiter # "none"
           back == held /\ IF reload = "asked" THEN Break # "NoSecondPass" ELSE Break = "PassAgain"
       IN /\ reload' = IF back THEN "back" ELSE "refused"
          /\ wrong' = IF held /\ ~back /\ reload = "asked"
                         THEN wrong \cup {"refused for a waiter not passed"}
                      ELSE IF back /\ reload = "again"
                         THEN wrong \cup {"back for a pass twice"}
                      ELSE wrong
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reloads, prompts, passedDue, switchVars>>

\* The pass the reload went back for, in Mailbox's step.
SecondPass ==
    /\ reload = "back"
    /\ Pass("again")
    /\ UNCHANGED <<turn, row, via, box, inlet, reloads, prompts, switchVars>>

\* The reload's keys: in the Inlet's one step, into an idle turn with no
\* waiter and an empty box (Inlet.reload_plugins/3's turn and screen).
ReloadKeys ==
    /\ reload \in {"asked", "again", "waiting"} /\ known
    /\ turn = "idle" /\ inlet = {} /\ box = "" /\ NoAsk
    /\ waiter = "none" \/ Break = "TypeWhileHeld"
    /\ Keys("reload")
    /\ reload' = "typing"
    /\ UNCHANGED <<turn, waiter, row, via, reloads, prompts, passedDue, switchVars>>

\* Its Enter: a local command, which starts no turn and no waiter.
ReloadEnter ==
    /\ reload = "typing"
    /\ Enter("reload", FALSE)
    /\ reload' = "ok"
    /\ UNCHANGED <<waiter, row, via, reloads, prompts, passedDue, switchVars>>

\* The bound passed while it waited after its pass: unknown, nothing typed.
ReloadBound ==
    /\ reload = "waiting" /\ Break # "NoBound"
    /\ reload' = "unknown"
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reloads, prompts, passedDue, wrong,
                   switchVars>>

-----------------------------------------------------------------------------
(* The reconnect of caf, and the calls on its connection *)

\* A call opens, at any time: a background agent's runs in an idle turn.
CallOpens(c) ==
    /\ c \in Calls \ made
    /\ made' = made \cup {c} /\ open' = open \cup {c}
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   switchVars, atCheck, cut, known>>

\* A call's answer is written to the agent's connection (its write returned,
\* refused or raised), or its request process is gone.
CallAnswered(c) ==
    /\ c \in open
    /\ open' = open \ {c}
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   switchVars, made, atCheck, cut, known>>

\* The keys, as the reload's; a reconnect of caf only with no call open,
\* read in the same step of the Inlet. Under NoCallCheck it is not read.
ActKeys ==
    /\ ReloadKeys
    /\ ~Reconnect \/ open = {} \/ Break = "NoCallCheck"
    /\ atCheck' = IF Reconnect THEN open ELSE atCheck
    /\ UNCHANGED <<open, made, cut, known>>

\* The Enter, as the reload's; a reconnect of caf cuts every call open.
ActEnter ==
    /\ ReloadEnter
    /\ IF Reconnect THEN cut' = cut \cup open /\ open' = {} ELSE UNCHANGED <<cut, open>>
    /\ UNCHANGED <<made, atCheck, known>>

\* Where the keys would go, a call is open: refused `open_calls`, nothing typed.
ReconnectRefused ==
    /\ Reconnect /\ Break # "NoCallCheck"
    /\ reload \in {"asked", "again", "waiting"} /\ known
    /\ turn = "idle" /\ inlet = {} /\ box = "" /\ waiter = "none"
    /\ open # {}
    /\ reload' = "refused"
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reloads, prompts, passedDue, wrong,
                   switchVars, callVars>>

-----------------------------------------------------------------------------
(* The switch *)

\* The operator asks for value v. Mailbox's checks (a word, a level of
\* ClaudeCLI.efforts/0, an interactive session that has drawn a status
\* line) answer at once and are left out; the switch then waits. A new act
\* has not pressed: `pressed` is the act in hand's own.
SwitchAsks(v) ==
    /\ switch \in {"none"} \cup SwitchAnswered /\ switches < MaxSwitches
    /\ switches' = switches + 1
    /\ switch' = "waiting"
    /\ target' = v
    /\ pressed' = FALSE
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, line, seen, drawn, fresh, afterRead, owns, rowVal, ranAt, badRow,
                   forceVars, askFor, askBy, askSince, badPress>>

\* The value in force (InForce): a fresh reading that names v answers ok at
\* once, nothing typed, and the row is written from that reading. Under
\* StaleInForce a reading older than the bound answers too.
SwitchInForce(v) ==
    /\ InForce
    /\ switch \in {"none"} \cup SwitchAnswered /\ switches < MaxSwitches
    /\ seen = v /\ (seenFresh \/ Break = "StaleInForce")
    /\ switches' = switches + 1
    /\ switch' = "ok" /\ target' = v /\ rowVal' = seen
    /\ badForce' = (badForce \/ v \notin recent)
    /\ pressed' = FALSE
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, line, seen, drawn, fresh, afterRead, owns, ranAt, badRow,
                   lineFresh, seenFresh, recent, askFor, askBy, askSince, badPress>>

\* While it waits, in Mailbox's step: with the turn idle and no row open,
\* the waiter that holds is passed, as the reload's is. With a row open it
\* waits on: the row goes first by the waiter, and the turn it starts ends.
\* It waits on too while the release is not known.
SwitchPass ==
    /\ switch = "waiting" /\ turn = "idle" /\ waiter = "held" /\ Open = {}
    /\ known \/ Break = "PassNoRelease"
    /\ waiter' = "none"
    /\ wrong' = NoWayIn
    /\ UNCHANGED <<turn, row, via, box, inlet, reload, reloads, prompts, passedDue, switchVars>>

\* Its keys, in the Inlet's one step, into an idle turn with no waiter and
\* an empty box. Under TypeInTurn neither the turn nor the waiter is waited for.
SwitchKeys ==
    /\ switch = "waiting" /\ inlet = {} /\ box = "" /\ NoAsk /\ known
    /\ (turn = "idle" /\ waiter = "none") \/ Break = "TypeInTurn"
    /\ Keys("switch")
    /\ switch' = "typing"
    /\ UNCHANGED <<turn, waiter, row, via, reload, reloads, prompts, passedDue,
                   live, line, seen, drawn, fresh, afterRead, target, switches, owns, rowVal,
                   ranAt, badRow, forceVars, askVars>>

\* Its Enter: a local command, which starts no turn. Claude Code takes it,
\* or not (a model it does not know, a level the model lowers). Under
\* RowBeforeReadBack the row moves here, with no read-back. With Ask, a
\* change may instead draw the dialog naming the target, and switch nothing.
SwitchEnter ==
    /\ switch = "typing"
    /\ Enter("switch", FALSE)
    /\ \/ /\ \E v \in {live, target} :
                /\ live' = v
                /\ ranAt' = {v}
                /\ recent' = IF InForce THEN recent \cup {v} ELSE recent
                /\ IF Break = "RowBeforeReadBack"
                      THEN /\ switch' = "ok" /\ rowVal' = target
                           /\ badRow' = (badRow \/ v # target)
                      ELSE /\ switch' = "confirming"
                           /\ UNCHANGED <<rowVal, badRow>>
          /\ UNCHANGED <<askFor, askBy, askSince>>
       \/ /\ Ask /\ target # live /\ Break # "RowBeforeReadBack"
          /\ askFor' = target /\ askBy' = "act" /\ askSince' = TRUE
          /\ switch' = "confirming"
          /\ ranAt' = {live}
          /\ UNCHANGED <<live, recent, rowVal, badRow>>
    /\ pressed' = FALSE
    /\ drawn' = FALSE /\ fresh' = FALSE /\ afterRead' = FALSE
    /\ UNCHANGED <<waiter, row, via, reload, reloads, prompts, passedDue,
                   line, seen, target, switches, owns, lineFresh, seenFresh, badForce, badPress>>

\* The act's press (Ask): once, in a step of the Inlet that reads the screen
\* and presses Enter only into a dialog drawn since the switch's Enter that
\* names the target. Yes is the dialog's first option, so Enter switches.
\* Under PressBlind the Enter goes without the read, dialog or not.
Press ==
    /\ Ask /\ switch = "confirming" /\ ~pressed /\ inlet = {} /\ box = ""
    /\ (askFor = target /\ askSince) \/ Break = "PressBlind"
    /\ pressed' = TRUE
    /\ badPress' = (badPress \/ ~(askFor = target /\ askSince))
    /\ IF askFor # "none"
          THEN /\ live' = askFor
               /\ ranAt' = ranAt \cup {askFor}
               /\ recent' = IF InForce THEN recent \cup {askFor} ELSE recent
          ELSE UNCHANGED <<live, ranAt, recent>>
    /\ askFor' = "none" /\ askBy' = "" /\ askSince' = FALSE
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   line, seen, drawn, fresh, afterRead, switch, target, switches, owns, rowVal,
                   badRow, lineFresh, seenFresh, badForce>>

\* A person's own `/model` that asks (Ask): the dialog names their value.
OwnAsks(v) ==
    /\ Ask /\ owns < MaxOwn /\ turn = "idle" /\ box = "" /\ inlet = {} /\ NoAsk /\ v # live
    /\ owns' = owns + 1
    /\ askFor' = v /\ askBy' = "own" /\ askSince' = (switch = "confirming")
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, line, seen, drawn, fresh, afterRead, switch, target, switches, rowVal,
                   ranAt, badRow, forceVars, pressed, badPress>>

\* A person answers the dialog on the screen, whoever caused it: Yes
\* switches, No or Escape leaves the value. Either way it is gone.
Answers ==
    /\ ~NoAsk
    /\ \/ /\ live' = askFor
          /\ ranAt' = IF switch = "confirming" THEN ranAt \cup {askFor} ELSE ranAt
          /\ recent' = IF InForce THEN recent \cup {askFor} ELSE recent
       \/ UNCHANGED <<live, ranAt, recent>>
    /\ askFor' = "none" /\ askBy' = "" /\ askSince' = FALSE
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   line, seen, drawn, fresh, afterRead, switch, target, switches, owns, rowVal,
                   badRow, lineFresh, seenFresh, badForce, pressed, badPress>>

\* The read-back: the row takes the operator's word once a Registry read of
\* a draw made since the Enter shows it. Under OldDraw any read since the
\* Enter counts, though the draw it read came before.
Confirm ==
    /\ switch = "confirming" /\ seen = target
    /\ fresh \/ (Break = "OldDraw" /\ afterRead)
    /\ switch' = "ok" /\ rowVal' = target
    /\ badRow' = (badRow \/ target \notin ranAt)
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, line, seen, drawn, fresh, afterRead, target, switches, owns, ranAt,
                   forceVars, askVars>>

\* Past the wait's bound with nothing typed: busy.
SwitchBusy ==
    /\ switch = "waiting"
    /\ switch' = "busy"
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, line, seen, drawn, fresh, afterRead, target, switches, owns, rowVal,
                   ranAt, badRow, forceVars, askVars>>

\* Past the read-back's bound: unknown, and the row as it was. The bound for the press
\* covers the dialog's draw, so it never passes with the act's own dialog unpressed.
ReadBound ==
    /\ switch = "confirming"
    /\ ~(Ask /\ askFor = target /\ askSince /\ ~pressed)
    /\ switch' = "unknown"
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   live, line, seen, drawn, fresh, afterRead, target, switches, owns, rowVal,
                   ranAt, badRow, forceVars, askVars>>

-----------------------------------------------------------------------------

Init ==
    /\ turn \in {"idle", "running"}
    /\ waiter = "none"
    /\ row = [m \in Msgs |-> "none"]
    /\ via = [m \in Msgs |-> ""]
    /\ box = ""
    /\ inlet = {}
    /\ reload = "none"
    /\ reloads = 0
    /\ prompts = 0
    /\ passedDue = {}
    /\ wrong = {}
    /\ live \in Values
    /\ line = live /\ seen = live /\ rowVal = live
    /\ drawn = FALSE /\ fresh = FALSE /\ afterRead = FALSE
    /\ switch = "none" /\ target = live /\ switches = 0 /\ owns = 0
    /\ ranAt = {} /\ badRow = FALSE
    /\ lineFresh = InForce /\ seenFresh = InForce /\ badForce = FALSE
    \* Without InForce the ghost stays empty, so it splits no state.
    /\ recent = IF InForce THEN {live} ELSE {}
    /\ open = {} /\ made = {} /\ atCheck = {} /\ cut = {}
    /\ known = ~Unread
    /\ askFor = "none" /\ askBy = "" /\ askSince = FALSE /\ pressed = FALSE /\ badPress = FALSE

\* A later read of the release that a start's read did not give. It may never come.
ReleaseRead ==
    /\ ~known
    /\ known' = TRUE
    /\ UNCHANGED <<turn, waiter, row, via, box, inlet, reload, reloads, prompts, passedDue, wrong,
                   switchVars, open, made, atCheck, cut>>

\* The steps before the reconnect, which leave the calls as they are.
Before ==
    \/ \E m \in Msgs : Due(m) \/ Hand(m) \/ Wakes(m) \/ TypedKeys(m) \/ TypedEnter(m)
    \/ TurnEnds \/ Prompt \/ WaiterExpires \/ Draw \/ Read
    \/ \E v \in Values : Own(v) \/ OwnAsks(v)
    \/ Asks \/ InletRefuses \/ SecondPass \/ ReloadBound
    \/ \E v \in Values : SwitchAsks(v) \/ SwitchInForce(v)
    \/ Age
    \/ SwitchPass \/ SwitchKeys \/ SwitchEnter \/ Confirm \/ SwitchBusy \/ ReadBound
    \/ Press \/ Answers

Next ==
    \/ Before /\ UNCHANGED callVars
    \/ ActKeys \/ ActEnter \/ ReconnectRefused \/ ReleaseRead
    \/ \E c \in Calls : CallOpens(c) \/ CallAnswered(c)

\* A step of Before's as Next takes it, the calls left as they are: a fairness condition names
\* every variable a step leaves unchanged, or TLC cannot check it.
Kept(A) == A /\ UNCHANGED callVars

Fairness ==
    /\ \A m \in Msgs : /\ WF_vars(Kept(Hand(m))) /\ WF_vars(Kept(Wakes(m)))
                       /\ WF_vars(Kept(TypedKeys(m))) /\ WF_vars(Kept(TypedEnter(m)))
    /\ WF_vars(Kept(TurnEnds)) /\ WF_vars(Kept(Draw)) /\ WF_vars(Kept(Read))
    /\ WF_vars(ActKeys) /\ WF_vars(ActEnter) /\ WF_vars(Kept(ReloadBound))
    /\ WF_vars(ReconnectRefused)
    /\ WF_vars(Kept(InletRefuses)) /\ WF_vars(Kept(SecondPass))
    /\ WF_vars(Kept(SwitchPass)) /\ WF_vars(Kept(SwitchKeys)) /\ WF_vars(Kept(SwitchEnter))
    /\ WF_vars(Kept(Confirm)) /\ WF_vars(Kept(SwitchBusy)) /\ WF_vars(Kept(ReadBound))
    \* A person who opened a dialog answers it; the act presses its own.
    /\ WF_vars(Kept(Press)) /\ WF_vars(Kept(Answers))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ turn \in {"idle", "running"}
    /\ waiter \in {"none", "held", "deciding"}
    /\ row \in [Msgs -> Rows]
    /\ via \in [Msgs -> {"", "waiter", "typed"}]
    /\ box \in {"", "row", "reload", "switch"}
    /\ inlet \subseteq {"row", "reload", "switch"}
    /\ reload \in Reloads
    /\ reloads \in 0..MaxReloads /\ prompts \in 0..MaxPrompts
    /\ passedDue \subseteq Msgs
    /\ {live, line, seen, target, rowVal} \subseteq Values /\ ranAt \subseteq Values
    /\ switch \in Switches
    /\ switches \in 0..MaxSwitches /\ owns \in 0..MaxOwn
    /\ {drawn, fresh, afterRead, badRow} \subseteq BOOLEAN
    /\ {lineFresh, seenFresh, badForce} \subseteq BOOLEAN /\ recent \subseteq Values
    /\ open \subseteq made /\ made \subseteq Calls /\ atCheck \subseteq Calls /\ cut \subseteq Calls
    /\ askFor \in Values \cup {"none"} /\ askBy \in {"", "act", "own"}
    /\ {askSince, pressed, badPress, known} \subseteq BOOLEAN

\* Every write's Enter, a typed row's, the reload's and the switch's, goes
\* into an idle turn only: no woken turn starts between its keys and its
\* Enter, and the switch is typed into no turn under way.
IntoIdleTurn == "enter into a running turn" \notin wrong

\* No write is typed into another's keys.
OneWriteInBox == "keys into another write" \notin wrong

\* The waiter is passed only with no row open: a row due goes first by it.
DueFirst == passedDue = {}

\* A waiter is passed only into a session whose release is known: with none, no text could be
\* typed, and the session would have no way in until the release is read or a turn ends.
PassedHasWayIn == "passed with no release known" \notin wrong

\* A turn that ended between Mailbox's read and the Inlet's does not refuse the reload: its
\* waiter is looked at for a pass first.
EndedBetweenPassed == "refused for a waiter not passed" \notin wrong

\* The reload goes back for a pass once, whatever turns begin and end.
BackOnce == "back for a pass twice" \notin wrong

\* The row takes the operator's word only once the session ran at it after
\* the switch's Enter, as a draw since then shows.
RowReadBack == ~badRow

\* The value in force is answered, and written to the row, only when the
\* session ran at it within the fresh bound: a reading older than the bound
\* may name a value a person's own switch has left since.
InForceRecent == ~badForce

\* No call open when the reconnect of caf read them is cut by it.
CheckedNotCut == cut \cap atCheck = {}

\* A switch answered busy typed nothing.
BusyTypedNothing == switch = "busy" => "switch" \notin inlet /\ box # "switch"

\* Every row due is delivered, by the waiter or typed: none is lost.
Arrives == \A m \in Msgs : row[m] = "queued" ~> row[m] = "delivered"

\* Every reload is answered.
ReloadAnswered == reload \in Pending ~> reload \in Answered

\* Every switch is answered: ok, busy or unknown.
SwitchAnsweredOnce == switch \in {"waiting", "typing", "confirming"} ~> switch \in SwitchAnswered

\* The act presses Enter only into a dialog on the screen, drawn since its
\* Enter, that names the value it asked for: never into a dialog naming
\* another value, one drawn before its Enter, a screen a person has already
\* answered, or no dialog at all.
PressNamesAsked == ~badPress

\* The act presses at most once, and only after its own Enter.
PressOnce == pressed => switch \in {"confirming"} \cup SwitchAnswered

=============================================================================
