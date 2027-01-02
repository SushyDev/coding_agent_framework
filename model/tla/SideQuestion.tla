---------------------------- MODULE SideQuestion ----------------------------
(***************************************************************************)
(* One side question of the Inlet (F-1103): `/btw <question>` typed into   *)
(* an idle session, the panel it opens, and Escape over that panel.        *)
(*                                                                         *)
(* Models CodingAgentFramework.Inlet: `side_open/4` (OpenRead, OpenKeys,   *)
(* OpenSeen), `side_close/4` and the close the Inlet makes itself at the   *)
(* hold's end (CloseRead, CloseKeys), its queue's choice of the next call  *)
(* (WriteStart, WriteLate), and a typed write over a panel. `side_look/4`  *)
(* sends nothing and changes nothing, so it has no step.                   *)
(*                                                                         *)
(* It stands beside Inlet.tla, which counts each call's time and the       *)
(* redraw keys of one pane, and has no second session. Here a call is its  *)
(* last read and then its keys, and what matters is what a person, a turn  *)
(* or a restart does between the calls.                                    *)
(*                                                                         *)
(* The hold. From its first key on, the Inlet keeps the session as held:   *)
(* every other call that may send it a key waits in the queue, and is      *)
(* answered busy at its last start. Calls of other sessions pass it. A     *)
(* close ends the hold. So does the hold's own time (`hold:`), at which    *)
(* the Inlet closes the panel itself: a caller that died leaves none open. *)
(* An open that did not see its panel drawn keeps its hold when a close    *)
(* finds no panel, since the panel may still come.                         *)
(*                                                                         *)
(* The hold is the Inlet process's memory. After a restart the caller      *)
(* still has its question, and a close needs only that: the panel shows    *)
(* its question, which tells it from a person's.                           *)
(*                                                                         *)
(* Two gaps, named and not closed:                                         *)
(*  - A key a person types, or a turn that starts, between a call's last   *)
(*    read and its keys (`moved`). tmux has no command that reads the      *)
(*    screen and types in one step.                                        *)
(*  - A restart between the Enter and the panel's draw (`lost`): the       *)
(*    screen still shows an empty box, and no memory says a panel comes.   *)
(* Two assumptions: a panel is drawn before the hold ends, and before a    *)
(* caller that met a restart asks for its close.                           *)
(*                                                                         *)
(* Left abstract: an Escape the program drops (the close is then unknown,  *)
(* the hold stays, and its end presses once more), and a panel whose       *)
(* question wraps in a pane made narrower, which reads as another's.       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_SideQuestion_<value>.cfg that TLC must fail.                *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxOpens,     \* side questions asked, at most
    MaxRestarts,  \* restarts of the Inlet, at most
    CallerCloses, \* FALSE: the caller is gone once it opened
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "TypesOver",    \* an open types whatever the screen shows
    "NoQuiet",      \* an open does not ask when the attached clients last sent a key
    "ClosesAny",    \* a close presses Escape over any side question's panel
    "LeftOpen",     \* the hold's end closes nothing
    "ByMemory",     \* a close needs the Inlet's own memory of the open
    "NoHold",       \* the session's other calls start while its question is open
    "GoneDrops",    \* a close that finds no panel ends the hold of an open that saw none
    "PanelRedrawn", \* a typed write sends the redraw key to a panel, as to a screen it can't read
    "HoldsAll"      \* an open question holds every session's calls
}

ASSUME Break \in Breaks
ASSUME MaxOpens \in Nat /\ MaxRestarts \in Nat /\ CallerCloses \in BOOLEAN

\* What the session's pane shows.
\*   box     an empty input box
\*   text    a box with a person's text
\*   coming  the Enter of our question went, and its panel is not drawn: it reads as `box`
\*   own     the panel of our question
\*   person  the panel of a person's question
\*   gone    the agent ended
Panes == {"box", "text", "coming", "own", "person", "gone"}
Panels == {"own", "person"}

\* The two sessions that get a write: the one with the question, and another.
Sessions == {"asked", "other"}

Lanes == {"free", "open", "seeing", "close", "write"}

VARIABLES
    pane,      \* what the session's pane shows
    turn,      \* a turn of the session runs, behind a panel too
    recent,    \* an attached client sent something lately
    lane,      \* what the Inlet's one call does now, past its last read
    hold,      \* the Inlet's memory: "none", "seen" or "unseen" (no panel seen yet)
    pending,   \* the caller's: it asked, and knows of no close
    opens, restarts,
    w,         \* s -> the write to s: "none", "queued", "done" or "busy"
    moved,     \* ghost: a person or a turn moved since the call's last read
    lost,      \* ghost: a restart came between the Enter and the panel's draw
    wrong      \* ghost: what a guard should have refused

vars == <<pane, turn, recent, lane, hold, pending, opens, restarts, w, moved, lost, wrong>>

Init ==
    /\ pane \in {"box", "text", "person"} /\ turn \in BOOLEAN /\ recent \in BOOLEAN
    /\ lane = "free" /\ hold = "none" /\ pending = FALSE
    /\ opens = 0 /\ restarts = 0
    /\ w = [s \in Sessions |-> "none"]
    /\ moved = FALSE /\ lost = FALSE /\ wrong = {}

-----------------------------------------------------------------------------
(* Open                                                                    *)

\* The turn, the clients, and last the screen. Anything else is refused, no key sent.
OpenRead ==
    /\ lane = "free" /\ hold = "none" /\ ~pending /\ opens < MaxOpens /\ pane # "gone"
    /\ ~turn
    /\ ~recent \/ Break = "NoQuiet"
    /\ pane = "box" \/ Break = "TypesOver"
    /\ lane' = "open" /\ opens' = opens + 1 /\ moved' = FALSE
    /\ wrong' = wrong \cup (IF recent THEN {"opened beside a person"} ELSE {})
    /\ UNCHANGED <<pane, turn, recent, hold, pending, restarts, w, lost>>

\* `/btw <question>`, then Enter. From the first key on the session is held.
OpenKeys ==
    /\ lane = "open"
    /\ IF pane = "gone"
         THEN lane' = "free" /\ UNCHANGED <<pane, hold, pending, wrong>>
         ELSE /\ hold' = "unseen" /\ pending' = TRUE
              /\ IF pane = "box"
                   THEN pane' = "coming" /\ lane' = "seeing" /\ UNCHANGED wrong
                   ELSE /\ lane' = "free" /\ UNCHANGED pane
                        /\ wrong' = wrong \cup (IF moved THEN {} ELSE {"typed over a person's"})
    /\ UNCHANGED <<turn, recent, opens, restarts, w, moved, lost>>

\* The open ends once it saw its panel, or at its bound without.
OpenSeen ==
    /\ lane = "seeing"
    /\ lane' = "free"
    /\ hold' = IF pane = "own" THEN "seen" ELSE hold
    /\ UNCHANGED <<pane, turn, recent, pending, opens, restarts, w, moved, lost, wrong>>

Draw ==
    /\ pane = "coming" /\ pane' = "own"
    /\ UNCHANGED <<turn, recent, lane, hold, pending, opens, restarts, w, moved, lost, wrong>>

-----------------------------------------------------------------------------
(* Close                                                                   *)

\* The caller's close, or the Inlet's own at the hold's end.
MayClose(by) ==
    IF by = "caller"
      THEN /\ CallerCloses /\ pending
           /\ Break = "ByMemory" => hold # "none"
           /\ hold = "none" => pane # "coming"
      ELSE hold # "none" /\ pane # "coming" /\ Break # "LeftOpen"

\* Our panel goes on to the Escape. Any other screen takes no key. The hold then ends, but for
\* an open that never saw its panel.
CloseRead(by) ==
    /\ lane = "free" /\ MayClose(by)
    /\ IF pane = "own" \/ (pane = "person" /\ Break = "ClosesAny")
         THEN lane' = "close" /\ moved' = FALSE /\ UNCHANGED <<hold, pending>>
         ELSE /\ hold' = IF by = "caller" /\ hold = "unseen" /\ Break # "GoneDrops"
                           THEN hold ELSE "none"
              /\ pending' = (hold' # "none")
              /\ UNCHANGED <<lane, moved>>
    /\ UNCHANGED <<pane, turn, recent, opens, restarts, w, lost, wrong>>

CloseKeys ==
    /\ lane = "close"
    /\ lane' = "free" /\ hold' = "none" /\ pending' = FALSE
    /\ pane' = IF pane \in Panels THEN "box" ELSE pane
    /\ wrong' = wrong \cup (IF pane = "person" /\ ~moved THEN {"closed a person's"} ELSE {})
    /\ UNCHANGED <<turn, recent, opens, restarts, w, moved, lost>>

-----------------------------------------------------------------------------
(* The other calls of the queue                                            *)

Held(s) ==
    /\ hold # "none"
    /\ \/ s = "asked" /\ Break # "NoHold"
       \/ Break = "HoldsAll"

WriteCall(s) ==
    /\ w[s] = "none"
    /\ w' = [w EXCEPT ![s] = "queued"]
    /\ UNCHANGED <<pane, turn, recent, lane, hold, pending, opens, restarts, moved, lost, wrong>>

\* The oldest call that no hold stops. It reads the screen: an empty box takes the text, a
\* panel takes no key, and all else refuses.
WriteStart(s) ==
    /\ lane = "free" /\ w[s] = "queued" /\ ~Held(s)
    /\ IF s = "asked" /\ pane \in {"box", "coming"} /\ ~turn
         THEN lane' = "write" /\ moved' = FALSE /\ UNCHANGED <<w, wrong>>
         ELSE /\ w' = [w EXCEPT ![s] = "done"]
              /\ wrong' = wrong \cup
                   (IF s = "asked" /\ pane \in Panels /\ Break = "PanelRedrawn"
                      THEN {"key into a panel"} ELSE {})
              /\ UNCHANGED <<lane, moved>>
    /\ UNCHANGED <<pane, turn, recent, hold, pending, opens, restarts, lost>>

WriteKeys ==
    /\ lane = "write"
    /\ lane' = "free" /\ w' = [w EXCEPT !["asked"] = "done"]
    /\ turn' = (turn \/ pane = "box")
    /\ wrong' = wrong \cup
         (IF pane \in Panels \cup {"coming"} /\ ~moved /\ ~lost
            THEN {"key into a panel"} ELSE {})
    /\ UNCHANGED <<pane, recent, hold, pending, opens, restarts, moved, lost>>

\* A queued call at its last start: busy, and it touched nothing.
WriteLate(s) ==
    /\ w[s] = "queued" /\ (lane # "free" \/ Held(s))
    /\ w' = [w EXCEPT ![s] = "busy"]
    /\ wrong' = wrong \cup
         (IF s = "other" /\ lane = "free" THEN {"another session held"} ELSE {})
    /\ UNCHANGED <<pane, turn, recent, lane, hold, pending, opens, restarts, moved, lost>>

-----------------------------------------------------------------------------
(* What moves by itself                                                    *)

\* A key of a person, at any moment: text, a question of their own, Escape over a panel.
PersonKey ==
    /\ pane # "gone"
    /\ \/ pane = "box" /\ pane' \in {"text", "person"}
       \/ pane = "text" /\ pane' \in {"text", "box", "person"}
       \/ pane = "coming" /\ pane' = "coming"
       \/ pane \in Panels /\ pane' \in {pane, "box"}
    /\ recent' = TRUE /\ moved' = TRUE
    /\ UNCHANGED <<turn, lane, hold, pending, opens, restarts, w, lost, wrong>>

Quiets ==
    /\ recent /\ recent' = FALSE
    /\ UNCHANGED <<pane, turn, lane, hold, pending, opens, restarts, w, moved, lost, wrong>>

\* A turn starts, as a waiter's wake starts one behind a panel, or ends.
TurnMoves ==
    /\ pane # "gone" /\ turn' = ~turn /\ moved' = TRUE
    /\ UNCHANGED <<pane, recent, lane, hold, pending, opens, restarts, w, lost, wrong>>

End ==
    /\ pane # "gone" /\ pane' = "gone" /\ turn' = FALSE /\ moved' = TRUE
    /\ UNCHANGED <<recent, lane, hold, pending, opens, restarts, w, lost, wrong>>

\* The Inlet restarts, in a call too: its memory is gone, and its callers are answered.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ lane' = "free" /\ hold' = "none"
    /\ w' = [s \in Sessions |-> IF w[s] = "queued" \/ (s = "asked" /\ lane = "write")
                                  THEN "done" ELSE w[s]]
    /\ lost' = (lost \/ pane = "coming")
    /\ UNCHANGED <<pane, turn, recent, pending, opens, moved, wrong>>

-----------------------------------------------------------------------------

Next ==
    \/ OpenRead \/ OpenKeys \/ OpenSeen \/ Draw
    \/ \E by \in {"caller", "inlet"} : CloseRead(by)
    \/ CloseKeys \/ WriteKeys
    \/ \E s \in Sessions : WriteCall(s) \/ WriteStart(s) \/ WriteLate(s)
    \/ PersonKey \/ Quiets \/ TurnMoves \/ End \/ Restart

\* The Inlet's own steps go on. A close is asked again and again, between other calls.
Fairness ==
    /\ WF_vars(OpenKeys) /\ WF_vars(OpenSeen) /\ WF_vars(Draw)
    /\ WF_vars(CloseKeys) /\ WF_vars(WriteKeys)
    /\ \A by \in {"caller", "inlet"} : SF_vars(CloseRead(by))
    /\ \A s \in Sessions : WF_vars(WriteStart(s) \/ WriteLate(s))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold                                                          *)

TypeOK ==
    /\ pane \in Panes /\ turn \in BOOLEAN /\ recent \in BOOLEAN /\ lane \in Lanes
    /\ hold \in {"none", "seen", "unseen"} /\ pending \in BOOLEAN
    /\ opens \in 0..MaxOpens /\ restarts \in 0..MaxRestarts
    /\ w \in [Sessions -> {"none", "queued", "done", "busy"}]
    /\ moved \in BOOLEAN /\ lost \in BOOLEAN

\* No question is typed over a person's text or panel. TypesOver breaks it.
NotOverAPerson == "typed over a person's" \notin wrong

\* None is typed beside a person who sent a key lately. NoQuiet breaks it.
OnlyWhenQuiet == "opened beside a person" \notin wrong

\* Escape goes over our own panel alone. ClosesAny breaks it.
ClosesOnlyOwn == "closed a person's" \notin wrong

\* No other call's key goes into a panel. NoHold, GoneDrops and PanelRedrawn break it.
NoKeyIntoPanel == "key into a panel" \notin wrong

\* Another session's call never waits for the question. HoldsAll breaks it.
OthersPass == "another session held" \notin wrong

\* No panel of ours stays open for ever, whatever the caller does and across a restart.
\* LeftOpen and ByMemory break it.
OwnCloses == pane = "own" ~> pane # "own"

\* Every write has its answer.
WritesAnswered == \A s \in Sessions : w[s] = "queued" ~> w[s] # "queued"
=============================================================================
