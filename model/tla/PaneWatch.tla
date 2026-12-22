------------------------------ MODULE PaneWatch ------------------------------
(***************************************************************************)
(* A watch of an agent's pane (F-750): its subscribers, and the one       *)
(* reader that reads the pane for them all. After each read it tells each *)
(* subscriber held the activity it read, when that differs from what it   *)
(* last told that subscriber: a new subscriber is told at the first read  *)
(* after its watch. A tell is lossy: one whose mailbox is full misses it, *)
(* the reader never waits on a subscriber, and the next read tells it     *)
(* again.                                                                  *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   PaneWatch  watch/4, unwatch/3, a subscriber's `:DOWN`, the read's     *)
(*              start (`:read`) and its end, and the tell to each         *)
(*              subscriber.                                                *)
(*                                                                         *)
(* Left abstract: what a read reads (a value of Values, as Screen.activity *)
(* places the pane); the clock, as `cool`, true from a read's start until  *)
(* the interval has passed (Tick); the read's own bound and failures       *)
(* (an unreadable pane is one more value); several agents, each with its *)
(* own reader and subscribers.                                             *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_PaneWatch_<value>.cfg that TLC must fail:                   *)
(*   TwoReaders   a watch starts a read while one runs (OneReader);        *)
(*   NoSpacing    a read starts before the interval passed (Spaced);       *)
(*   ReadsOn      a read starts with no subscriber held (NoReadForNone);   *)
(*   KeepDead     a dead subscriber is never dropped (DeadDropped);        *)
(*   SendSame     a read tells a subscriber what it told it last           *)
(*                (OnChange);                                              *)
(*   SharedLast   a read tells only a change of its own last read, so a    *)
(*                later watch, or a missed tell, waits for the next change *)
(*                (Told);                                                  *)
(*   Blocking     the reader waits for a full mailbox (Told).              *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    Subs,    \* the subscribers
    Fast,    \* those that take what they are told
    Values,  \* what a read can read
    Bound,   \* a mailbox's room, past which a tell is dropped
    Break    \* "none", or the bug checked

None == "none"

VARIABLES
    screen,    \* the pane as a read would read it now
    watching,  \* the subscribers the reader holds
    alive,     \* the subscribers whose process runs
    readers,   \* reads in flight
    read,      \* what the read in flight read
    cool,      \* a read started less than the interval ago
    last,      \* the reader's last read, or None
    told,      \* each subscriber's newest tell in its mailbox, or None
    queue,     \* each subscriber's mailbox length
    bad        \* ghost: the checks a step broke

vars == <<screen, watching, alive, readers, read, cool, last, told, queue, bad>>

\* Whom the read in flight tells, at its end: each subscriber held whose last tell differs.
Owed(s) ==
    /\ s \in watching
    /\ IF Break = "SharedLast" THEN read # last
       ELSE read # told[s] \/ Break = "SendSame"

\* Those of them whose mailbox has room; a full one misses the tell.
Told1(s) == Owed(s) /\ queue[s] < Bound

Init ==
    /\ screen \in Values
    /\ watching = {}
    /\ alive = Subs
    /\ readers = 0
    /\ read = None
    /\ cool = FALSE
    /\ last = None
    /\ told = [s \in Subs |-> None]
    /\ queue = [s \in Subs |-> 0]
    /\ bad = {}

\* ---- outside the reader ----

Change ==
    /\ \E v \in Values \ {screen} : screen' = v
    /\ UNCHANGED <<watching, alive, readers, read, cool, last, told, queue, bad>>

Tick ==
    /\ cool
    /\ cool' = FALSE
    /\ UNCHANGED <<screen, watching, alive, readers, read, last, told, queue, bad>>

Die(s) ==
    /\ s \in alive
    /\ alive' = alive \ {s}
    /\ UNCHANGED <<screen, watching, readers, read, cool, last, told, queue, bad>>

Take(s) ==
    /\ queue[s] > 0
    /\ queue' = [queue EXCEPT ![s] = @ - 1]
    /\ UNCHANGED <<screen, watching, alive, readers, read, cool, last, told, bad>>

\* ---- the reader ----

\* A watch: the first starts the reads, and the next read tells it.
Watch(s) ==
    /\ s \in alive /\ s \notin watching
    /\ watching' = watching \cup {s}
    /\ UNCHANGED <<screen, alive, readers, read, cool, last, told, queue, bad>>

\* An unwatch, and a subscriber's `:DOWN`: what it was told is forgotten with it.
Drop(s) ==
    /\ watching' = watching \ {s}
    /\ told' = [told EXCEPT ![s] = None]
    /\ UNCHANGED <<screen, alive, readers, read, cool, last, queue, bad>>

Unwatch(s) == s \in watching /\ Drop(s)

Down(s) == s \in watching /\ s \notin alive /\ Break # "KeepDead" /\ Drop(s)

Start ==
    /\ watching # {} \/ Break = "ReadsOn"
    /\ readers = 0 \/ Break = "TwoReaders"
    /\ readers < 2
    /\ ~cool \/ Break = "NoSpacing"
    /\ readers' = readers + 1
    /\ read' = screen
    /\ cool' = TRUE
    /\ bad' = bad \cup {c \in {"OneReader", "Spaced", "NoReadForNone"} :
                          \/ c = "OneReader" /\ readers >= 1
                          \/ c = "Spaced" /\ cool
                          \/ c = "NoReadForNone" /\ watching = {}}
    /\ UNCHANGED <<screen, watching, alive, last, told, queue>>

\* The read ends and tells each subscriber it owes; a full mailbox misses the tell.
Finish ==
    /\ readers > 0
    /\ Break = "Blocking" => \A s \in watching : queue[s] < Bound
    /\ readers' = readers - 1
    /\ read' = None
    /\ last' = read
    /\ told' = [s \in Subs |-> IF Told1(s) THEN read ELSE told[s]]
    /\ queue' = [s \in Subs |-> IF Told1(s) THEN queue[s] + 1 ELSE queue[s]]
    /\ bad' = IF \E s \in Subs : Told1(s) /\ told[s] = read THEN bad \cup {"OnChange"} ELSE bad
    /\ UNCHANGED <<screen, watching, alive, cool>>

Next ==
    \/ Change \/ Tick \/ Start \/ Finish
    \/ \E s \in Subs : Die(s) \/ Take(s) \/ Watch(s) \/ Unwatch(s) \/ Down(s)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Tick) /\ WF_vars(Start) /\ WF_vars(Finish)
    /\ \A s \in Subs : WF_vars(Down(s))
    /\ \A s \in Fast : WF_vars(Take(s))

-----------------------------------------------------------------------------

TypeOK ==
    /\ screen \in Values
    /\ watching \subseteq Subs /\ alive \subseteq Subs
    /\ readers \in 0..2
    /\ read \in Values \cup {None}
    /\ cool \in BOOLEAN
    /\ last \in Values \cup {None}
    /\ told \in [Subs -> Values \cup {None}]
    /\ queue \in [Subs -> 0..Bound]

\* One reader per agent, however many subscribers.
OneReader == "OneReader" \notin bad

\* At most one read per interval: four a second at 250 ms.
Spaced == "Spaced" \notin bad

\* No subscriber, no read.
NoReadForNone == "NoReadForNone" \notin bad

\* A subscriber is told a value only when it differs from its last tell.
OnChange == "OnChange" \notin bad

\* A dead subscriber is dropped, so reads stop once the last one dies.
DeadDropped == \A s \in Subs : (s \in watching /\ s \notin alive) ~> (s \notin watching)

\* A live subscriber that takes its mail and keeps its watch is told what the pane shows,
\* once the pane stays as it is, whatever a slow subscriber beside it does.
Told ==
    \A s \in Fast, v \in Values :
        (<>[](s \in watching /\ s \in alive /\ screen = v)) => <>[](told[s] = v)

=============================================================================
