----------------------------- MODULE PassSkip -----------------------------
(***************************************************************************)
(* The Scheduler's checks, and the passes they skip (F-941). A check reads *)
(* the facts, asks each lease's owner, and then serves the queue: a pass.  *)
(* While requests wait and nothing changes, every pass decides the same.   *)
(* So a pass keeps a mark, the reading it decided by, and a check whose    *)
(* reading equals the mark skips its pass.                                 *)
(*                                                                         *)
(* A skipped pass is safe only when nothing it would read has changed:     *)
(*   - a fact others write (a beat, a run's history, an account's room)    *)
(*     and the Scheduler's own (a lease, an away mark, the pressure's      *)
(*     gates, a queued request) are in the reading, so a change of one     *)
(*     makes the next reading differ, with or without a cue;               *)
(*   - a time at which an answer changes by itself (a beat goes late, a    *)
(*     quiet window starts or ends, a request ages) is the mark's edge: a  *)
(*     check at or after it passes;                                        *)
(*   - a write of the check itself (a release, a lost lease) makes it read *)
(*     again before it decides;                                            *)
(*   - a pass that met a busy store, or a check with a read that got no    *)
(*     answer, leaves no mark, so the next check passes.                   *)
(* A fact that nobody named (`hid`) is in no reading. A full pass at least *)
(* every HealEvery checks sees it: that is the bound.                      *)
(*                                                                         *)
(* Models CodingAgentFramework.Scheduler: check/1 (Look, Owners, Decide),  *)
(* looked/2 (Decide), reading/3, settle/3 and Scheduler.Mark (the mark,    *)
(* its edge and that one's timer, `verdict/4`), and the heal (`heal:`).    *)
(*                                                                         *)
(* Left abstract: what a pass decides (Pool.tla, Schedule.tla: a grant     *)
(* reads the leases again in its own transaction); each kind of fact as a  *)
(* count of its writes; that a check comes (the tick; CueMerge.tla's cue); *)
(* the heal's time as a count of checks.                                   *)
(*                                                                         *)
(* Breaks: "EdgeUnnamed" (the mark has no edge), "OwnUnnamed" (the mark    *)
(* leaves out the own facts), "OldReading" (a check that released a lease  *)
(* decides by the reading before it), "MarkIsLater" (the mark is read anew *)
(* after the pass, so a write between is marked and never passed) and      *)
(* "BusyMarks" (a pass that met a busy store leaves its mark) fail         *)
(* PassSawIt; "NoHeal" fails HealBounds; "ServesAll" (every check passes,  *)
(* as before F-941) fails NoNeedlessPass.                                  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxWrites,  \* the writes of others' facts, and of own facts, each
    MaxHidden,  \* the writes of a fact nobody named
    MaxTime,    \* the clock's last time
    Edges,      \* the times at which an answer changes by itself
    MaxFails,   \* the passes that met a busy store and the reads with no answer
    HealEvery,  \* a full pass at least every so many checks
    Break       \* "none", or the bug checked

VARIABLES
    others,   \* the writes of facts others write
    own,      \* the writes of the Scheduler's own facts
    hid,      \* the writes of a fact no reading holds
    clock,
    phase,    \* "idle", "read" (the facts read), "asked" (the owners asked)
    read,     \* the check's reading: [others, own]
    whole,    \* every read of the check was answered
    must,     \* the pass is an event's own (a request, a release): never skipped
    seen,     \* what the last pass decided by: [others, own, hid, epoch]
    looked,   \* what the last check knew before it decided: [others, own, epoch]
    mark,     \* the reading of the last whole pass, or NoMark
    edge,     \* the mark's next time
    since,    \* the checks skipped since the last pass
    fails

vars == <<others, own, hid, clock, phase, read, whole, must, seen, looked, mark, edge, since,
          fails>>

-----------------------------------------------------------------------------

NoMark == [others |-> MaxWrites + 1, own |-> 0]
Never == MaxTime + 1

\* How many edges have passed: what an answer that depends on the time alone reads.
Epoch(t) == Cardinality({e \in Edges : e <= t})
NextEdge(t) ==
    LET later == {e \in Edges : e > t} IN
    IF later = {} \/ Break = "EdgeUnnamed" THEN Never
    ELSE CHOOSE e \in later : \A f \in later : e <= f

Now == [others |-> others, own |-> own]

Init ==
    /\ others = 0 /\ own = 0 /\ hid = 0 /\ clock = 0
    /\ phase = "idle"
    /\ read = Now
    /\ whole = TRUE
    /\ must = FALSE
    /\ seen = [others |-> 0, own |-> 0, hid |-> 0, epoch |-> 0]
    /\ looked = [others |-> 0, own |-> 0, epoch |-> 0]
    /\ mark = NoMark
    /\ edge = Never
    /\ since = 0
    /\ fails = 0

\* Another process writes a fact at any time, also between a check's read and its pass. No cue
\* is needed: the next check reads it.
Write ==
    /\ others < MaxWrites
    /\ others' = others + 1
    /\ UNCHANGED <<own, hid, clock, phase, read, whole, must, seen, looked, mark, edge, since,
                   fails>>

WriteHidden ==
    /\ hid < MaxHidden
    /\ hid' = hid + 1
    /\ UNCHANGED <<others, own, clock, phase, read, whole, must, seen, looked, mark, edge, since,
                   fails>>

Tick ==
    /\ clock < MaxTime
    /\ clock' = clock + 1
    /\ UNCHANGED <<others, own, hid, phase, read, whole, must, seen, looked, mark, edge, since,
                   fails>>

\* An own fact that brings no pass by itself: an away mark, a lander's holder that died.
OwnWrite ==
    /\ phase = "idle"
    /\ own < MaxWrites
    /\ own' = own + 1
    /\ UNCHANGED <<others, hid, clock, phase, read, whole, must, seen, looked, mark, edge, since,
                   fails>>

\* A request, a release or a deadline: an own write, then its own pass.
Event ==
    /\ phase = "idle"
    /\ own < MaxWrites
    /\ own' = own + 1
    /\ phase' = "asked"
    /\ must' = TRUE
    /\ whole' = TRUE
    /\ read' = [others |-> others, own |-> own + 1]
    /\ looked' = [others |-> others, own |-> own + 1, epoch |-> Epoch(clock)]
    /\ UNCHANGED <<others, hid, clock, seen, mark, edge, since, fails>>

\* A check starts: it reads each table once.
Look ==
    /\ phase = "idle"
    /\ phase' = "read"
    /\ must' = FALSE
    /\ whole' = TRUE
    /\ read' = Now
    /\ looked' = [others |-> others, own |-> own, epoch |-> Epoch(clock)]
    /\ UNCHANGED <<others, own, hid, clock, seen, mark, edge, since, fails>>

\* Every owner says its work lives.
OwnersLive ==
    /\ phase = "read"
    /\ phase' = "asked"
    /\ UNCHANGED <<others, own, hid, clock, read, whole, must, seen, looked, mark, edge, since,
                   fails>>

\* An owner's work ended, or a host was lost: the check writes, and reads again.
OwnersRelease ==
    /\ phase = "read"
    /\ own < MaxWrites
    /\ own' = own + 1
    /\ phase' = "asked"
    /\ read' = IF Break = "OldReading" THEN read ELSE [others |-> others, own |-> own + 1]
    /\ looked' = [looked EXCEPT !.own = own + 1]
    /\ UNCHANGED <<others, hid, clock, whole, must, seen, mark, edge, since, fails>>

\* An owner, a history or an account does not answer.
NoAnswer ==
    /\ phase = "read"
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ whole' = FALSE
    /\ phase' = "asked"
    /\ UNCHANGED <<others, own, hid, clock, read, must, seen, looked, mark, edge, since>>

Same ==
    IF Break = "OwnUnnamed"
    THEN mark # NoMark /\ mark.others = read.others
    ELSE mark = read

MaySkip ==
    /\ Break # "ServesAll"
    /\ ~must
    /\ whole
    /\ Same
    /\ clock < edge
    /\ since < HealEvery \/ Break = "NoHeal"

Skip ==
    /\ phase = "asked"
    /\ MaySkip
    /\ phase' = "idle"
    /\ since' = IF Break = "NoHeal" THEN since ELSE since + 1
    /\ UNCHANGED <<others, own, hid, clock, read, whole, must, seen, looked, mark, edge, fails>>

\* The pass decides by the reading and the time, and keeps both as the mark.
Pass ==
    /\ phase = "asked"
    /\ ~MaySkip
    /\ phase' = "idle"
    /\ seen' = [others |-> read.others, own |-> read.own, hid |-> hid, epoch |-> Epoch(clock)]
    /\ mark' = IF ~whole THEN NoMark ELSE IF Break = "MarkIsLater" THEN Now ELSE read
    /\ edge' = NextEdge(clock)
    /\ since' = 0
    /\ UNCHANGED <<others, own, hid, clock, read, whole, must, looked, fails>>

\* It met a busy store: it decided nothing.
PassBusy ==
    /\ phase = "asked"
    /\ ~MaySkip
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ phase' = "idle"
    /\ mark' = IF Break = "BusyMarks" THEN read ELSE NoMark
    /\ since' = 0
    /\ UNCHANGED <<others, own, hid, clock, read, whole, must, seen, looked, edge>>

Owners == OwnersLive \/ OwnersRelease \/ NoAnswer
Decide == Skip \/ Pass \/ PassBusy

Next ==
    \/ Write
    \/ WriteHidden
    \/ Tick
    \/ OwnWrite
    \/ Event
    \/ Look
    \/ Owners
    \/ Decide

\* The tick brings a check again and again, and each check ends.
Spec == Init /\ [][Next]_vars /\ WF_vars(Look) /\ WF_vars(Owners) /\ WF_vars(Decide)

-----------------------------------------------------------------------------

Reading == [others : 0..(MaxWrites + 1), own : 0..MaxWrites]

TypeOK ==
    /\ others \in 0..MaxWrites
    /\ own \in 0..MaxWrites
    /\ hid \in 0..MaxHidden
    /\ clock \in 0..MaxTime
    /\ phase \in {"idle", "read", "asked"}
    /\ read \in Reading
    /\ whole \in BOOLEAN
    /\ must \in BOOLEAN
    /\ seen \in [others : 0..MaxWrites, own : 0..MaxWrites, hid : 0..MaxHidden,
                 epoch : 0..Cardinality(Edges)]
    /\ looked \in [others : 0..MaxWrites, own : 0..MaxWrites, epoch : 0..Cardinality(Edges)]
    /\ mark \in Reading
    /\ edge \in 0..Never
    /\ since \in 0..HealEvery
    /\ fails \in 0..MaxFails

\* Between checks, a pass has decided by everything the last check knew: the facts it read, its
\* own writes, and the time. Else no mark is left, and the next check passes.
PassSawIt ==
    phase = "idle" /\ mark # NoMark =>
        /\ seen.others >= looked.others
        /\ seen.own >= looked.own
        /\ seen.epoch >= looked.epoch

\* A pass that a check made though it had nothing new is the heal, at its bound.
NoNeedlessPass ==
    [][/\ phase = "asked" /\ phase' = "idle" /\ ~must /\ whole /\ mark = read /\ clock < edge
       /\ since' = 0
       => since = HealEvery]_vars

\* Once the writes stop, every fact is decided by, also the one that nobody named: at most
\* HealEvery checks later.
HealBounds ==
    <>[](/\ seen.others = others
         /\ seen.own = own
         /\ seen.epoch = Epoch(clock)
         /\ seen.hid = hid)

=============================================================================
