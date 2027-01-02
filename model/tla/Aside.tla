------------------------------- MODULE Aside -------------------------------
(***************************************************************************)
(* The life of an agent row's `aside` field (F-1105): it says that the     *)
(* panel over the session is the framework's own side question, so a file  *)
(* that says `waiting` is no dialog that a person must answer.             *)
(*                                                                         *)
(* Models CodingAgentFramework.Sessions: `aside/5` (Mark, Clear), and      *)
(* `Sessions.Agents.aside/2` with `Sessions.Turn.behind/3` (Ours), which   *)
(* every reader of the session file goes through. The panel itself, its    *)
(* keys and its hold are SideQuestion.tla's. When to ask a question is the *)
(* caller's, and is not modeled here.                                      *)
(*                                                                         *)
(* The session file says only `waiting` and `dialog open`, for our panel   *)
(* and for a dialog or panel of a person's alike. So a field left behind,  *)
(* by a caller that crashed between the close and the clear, can hide a    *)
(* real dialog. Its `until` bounds that: no dialog is hidden for longer    *)
(* than the field lives (HiddenEnds).                                      *)
(*                                                                         *)
(* `until` covers the time a caller may take to open its panel (Slack) and *)
(* the Inlet's hold (Hold), at whose end the Inlet closes the panel. An    *)
(* Inlet that restarted has no hold (`unheld`): its panel may outlive the  *)
(* field, and then shows as `waiting`, which is true of it.                *)
(*                                                                         *)
(* Named and not closed: a person's dialog opened after our panel closed   *)
(* and before the field ends reads as no dialog until then. The file's     *)
(* time moves at every write of a status, the same one too, so it can't    *)
(* tell a second wait from the first.                                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Aside_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxTime,   \* the clock's last tick
    Hold,      \* ticks the Inlet keeps a panel open, at most
    Slack,     \* ticks from the mark to the panel, at most
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "PanelIsDialog", \* a reader takes our panel for a dialog
    "MarkedAfter",   \* the panel opens before the field is written
    "OpenAnyStart",  \* the panel opens over a later start than the field names
    "ShortUntil",    \* `until` leaves out the time the open may take
    "Stale",         \* the field has no end of its own
    "AnyWait",       \* the field hides a permission prompt too
    "AnyTime",       \* the field hides a dialog opened before it
    "AnyStart"       \* the field counts for a later start of the agent
}

ASSUME Break \in Breaks
ASSUME MaxTime \in Nat /\ Hold \in Nat /\ Slack \in Nat

\* What the session file says: at rest, our panel, a dialog or panel of a person's (both
\* `dialog open`), or a turn's permission prompt.
Files == {"rest", "panel", "open", "permission"}
None == [start |-> 0, at |-> 0, until |-> 0]
Life == Slack + Hold + 1

VARIABLES
    now,
    start,    \* which start of the agent runs
    file,     \* what the session file says
    fileAt,   \* when it was written
    field,    \* the row's `aside`, None when not set
    caller,   \* the caller's memory: "none", "marked" or "opened"
    ends,     \* when the Inlet closes the open panel
    unheld    \* the Inlet restarted, and holds the open panel no longer

vars == <<now, start, file, fileAt, field, caller, ends, unheld>>

Init ==
    /\ now = 1 /\ start = 1 /\ file = "rest" /\ fileAt = 1
    /\ field = None /\ caller = "none" /\ ends = 0 /\ unheld = FALSE

-----------------------------------------------------------------------------
(* The caller                                                              *)

\* `aside/5`, before any key, over no field that still counts. A person may have opened a dialog
\* since the caller read the file.
Mark ==
    /\ field = None \/ now >= field.until \/ field.start # start
    /\ caller = IF Break = "MarkedAfter" THEN "opened" ELSE "none"
    /\ field' = [start |-> start, at |-> now,
                 until |-> now + IF Break = "ShortUntil" THEN Hold ELSE Life]
    /\ caller' = IF Break = "MarkedAfter" THEN caller ELSE "marked"
    /\ UNCHANGED <<now, start, file, fileAt, ends, unheld>>

\* `Inlet.side_open/4`, which opens over an idle screen alone. The caller's `turn:` check reads the
\* row in the same turn of the queue: the agent still runs the start that the field names.
Open ==
    /\ file = "rest"
    /\ IF Break = "MarkedAfter"
         THEN caller = "none"
         ELSE caller = "marked" /\ now <= field.at + Slack
              /\ (field.start = start \/ Break = "OpenAnyStart")
    /\ file' = "panel" /\ fileAt' = now /\ ends' = now + Hold /\ unheld' = FALSE
    /\ caller' = "opened"
    /\ UNCHANGED <<now, start, field>>

\* The close: the caller's, the Inlet's at the hold's end, or a person's Escape.
Close ==
    /\ file = "panel" /\ file' = "rest" /\ fileAt' = now
    /\ UNCHANGED <<now, start, field, caller, ends, unheld>>

Clear ==
    /\ caller # "none" /\ file # "panel" /\ field # None
    /\ field' = None /\ caller' = "none"
    /\ UNCHANGED <<now, start, file, fileAt, ends, unheld>>

\* The caller ends and remembers nothing. The field stays. One that starts again clears it.
Crash ==
    /\ caller # "none" /\ caller' = "none"
    /\ UNCHANGED <<now, start, file, fileAt, field, ends, unheld>>

Recover ==
    /\ caller = "none" /\ field # None /\ file # "panel"
    /\ field' = None
    /\ UNCHANGED <<now, start, file, fileAt, caller, ends, unheld>>

-----------------------------------------------------------------------------
(* The session, and time                                                   *)

Dialog ==
    /\ file = "rest" /\ file' \in {"open", "permission"} /\ fileAt' = now
    /\ UNCHANGED <<now, start, field, caller, ends, unheld>>

Answered ==
    /\ file \in {"open", "permission"} /\ file' = "rest" /\ fileAt' = now
    /\ UNCHANGED <<now, start, field, caller, ends, unheld>>

InletRestarts ==
    /\ file = "panel" /\ unheld' = TRUE
    /\ UNCHANGED <<now, start, file, fileAt, field, caller, ends>>

NewStart ==
    /\ start = 1 /\ start' = 2 /\ file' = "rest" /\ fileAt' = now
    /\ UNCHANGED <<now, field, caller, ends, unheld>>

\* A held panel is closed before its time passes.
Tick ==
    /\ now < MaxTime
    /\ file = "panel" => unheld \/ now < ends
    /\ now' = now + 1
    /\ UNCHANGED <<start, file, fileAt, field, caller, ends, unheld>>

Next ==
    \/ Mark \/ Open \/ Close \/ Clear \/ Crash \/ Recover
    \/ Dialog \/ Answered \/ InletRestarts \/ NewStart \/ Tick

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What a reader makes of the file                                         *)

Ours ==
    /\ field # None /\ Break # "PanelIsDialog"
    /\ field.start = start \/ Break = "AnyStart"
    /\ file \in {"panel", "open"} \/ Break = "AnyWait"
    /\ fileAt >= field.at \/ Break = "AnyTime"
    /\ now < field.until \/ Break = "Stale"

Waiting == file # "rest" /\ ~Ours

TypeOK ==
    /\ now \in 1..MaxTime /\ start \in 1..2 /\ file \in Files /\ fileAt \in 1..MaxTime
    /\ field.start \in 0..2 /\ caller \in {"none", "marked", "opened"} /\ unheld \in BOOLEAN

\* A held panel of ours never reads as a dialog. PanelIsDialog, MarkedAfter,
\* OpenAnyStart and ShortUntil break it.
PanelIsNoDialog == file = "panel" /\ ~unheld => ~Waiting

\* A real dialog is hidden for the field's life at most. Stale breaks it.
HiddenEnds == file = "open" /\ now >= fileAt + Life => Waiting

\* A permission prompt is never hidden. AnyWait breaks it.
PermissionShown == file = "permission" => Waiting

\* Nor is a dialog older than the field. AnyTime breaks it.
OlderShown == file = "open" /\ field # None /\ fileAt < field.at => Waiting

\* Nor is one of another start. AnyStart breaks it.
OtherStartShown == file = "open" /\ field.start # start => Waiting
=============================================================================
