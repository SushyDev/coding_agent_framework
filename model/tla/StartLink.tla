------------------------------ MODULE StartLink ------------------------------
(***************************************************************************)
(* An agent on another host (F-891, unit 4): Start.tla, where a start, an  *)
(* end and the next start of one name come as orders over the link, and    *)
(* the node tells what became of them. The rules:                          *)
(*                                                                         *)
(* 1. The node marks an order begun, then acts. One order at a time for    *)
(*    each agent: the next begins once this one has its outcome.           *)
(* 2. A start's order is a key. Its agent's row names it, and `Sessions`   *)
(*    refuses a start whose order its row names. So after a restart the    *)
(*    node calls again for an order that is begun and that no row names.   *)
(* 3. Only a row that names the order settles its start. `done`: the row   *)
(*    was confirmed as running. `refused`: the row says refused, or        *)
(*    another run of the name is not over. `unknown`: the start's deadline *)
(*    passed, or the row ended and never ran.                              *)
(* 4. A refusal names that a process ran, when its wrapper left a record   *)
(*    after the row was written.                                           *)
(* 5. After a loss of power a refused row proves nothing: the record may   *)
(*    be what was lost. Its start is `unknown`, and is not made again.     *)
(* 6. An end waits for the outcome of the start before it, so at most      *)
(*    until that start's deadline. An end `now` cuts no start short.       *)
(* 7. The instance shows an agent as over only once its node said so. The  *)
(*    fact and the mark that it is told are one commit.                    *)
(*                                                                         *)
(* Models CodingAgentFramework.Sessions.Node, .Orders and .Facts, over     *)
(* CodingAgentFramework.Sessions (Start.tla) and CodingAgentFramework.Link *)
(* (Link.tla). Rule 7 is CodingAgentFramework.Sessions.Hosts too.          *)
(*                                                                         *)
(* It extends Start.tla and changes nothing in it. A step here is one of   *)
(* Start's that `Follows` allows, or a step of the node or the instance.   *)
(*                                                                         *)
(* What it abstracts. That each order and fact crosses once and in turn is *)
(* Link.tla's: here they only come late, and a cut is a long wait. Turns,  *)
(* messages and what an end does to them are StreamLink.tla's, so no turn  *)
(* runs here. A call to `Sessions` and its answer are one step: a call of  *)
(* a node's process that died is handled before the next one's. A start    *)
(* refused before its row is written is left out. An order comes and is    *)
(* begun in one step, at any time once it may begin. One fact at most is   *)
(* under way; the node tells the newest state once that one crossed.       *)
(*                                                                         *)
(* Fairness: Start's, the node's steps, the stop's deadline, and that each *)
(* order and fact comes.                                                   *)
(*                                                                         *)
(* LinkBreak: "none" is the design. Every other value removes one rule and *)
(* has a Break_StartLink_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Start

CONSTANTS
    Last,      \* the orders: 2 for a start and an end, 3 for the next start too
    Told,      \* the node tells the instance the state of the row
    MaxOffs,   \* losses of power
    LinkBreak  \* "none", or the rule removed (see LinkBreaks)

LinkBreaks == {
    "none",
    "BeginsAgain",   \* a begun start is called again with its row unread
    "OldRowSettles", \* the row of an earlier run settles a start
    "CallIsStart",   \* a start is done once its call was made
    "StoppedIsDone", \* a row that ended settles its start as done, though it never ran
    "DarkRedone",    \* after a loss of power a begun start is made again
    "RanUnsaid",     \* a refusal does not say that a process ran
    "StartHolds",    \* a start whose row is unknown keeps its turn
    "SettlesTwice",  \* a row that runs late settles an unknown start again
    "SilenceEnds",   \* the instance takes a cut as the agent's end
    "ToldApart"      \* the mark that a fact is told is stored before the fact
}

ASSUME LinkBreak \in LinkBreaks /\ MaxOffs \in Nat /\ Last \in 2..3 /\ Told \in BOOLEAN
ASSUME Cardinality(S) = 1 /\ ~Worktrees /\ ~Sweep /\ ~SplitEnds

VARIABLES
    did,       \* table: o -> "none" or "begun"
    out,       \* table: o -> "none", or its outcome
    said,      \* table: the starts whose refusal says that a process ran
    by,        \* table: the order the agent's row names, or 0
    since,     \* table: the time the agent's row was written
    confirmed, \* table: the starts whose row says that it ran
    dark,      \* table: the orders begun under a boot that a loss of power ended
    offs,      \* the losses so far
    told,      \* table: the state of the row last told
    owed,      \* in memory: under ToldApart, a fact not stored yet
    fact,      \* the fact under way, or Nothing
    shown,     \* the instance's table: the state it shows
    ran        \* ghost: o -> the processes made for it

orderVars == <<did, out, said, dark, offs>>
rowVars == <<by, since, confirmed, ran>>
factVars == <<told, owed, fact, shown>>
linkVars == <<orderVars, rowVars, factVars>>
lvars == <<vars, linkVars>>

a == CHOOSE s \in S : TRUE
End == 2
Orders == 1..Last
StartOrders == {1, 3} \cap Orders
Nothing == <<"none", 0>> \* also the state of an agent with no row
State == <<row[a], by>>

LInit ==
    /\ Init
    /\ did = [o \in Orders |-> "none"] /\ out = [o \in Orders |-> "none"]
    /\ said = {} /\ by = 0 /\ since = 0 /\ confirmed = {} /\ dark = {} /\ offs = 0
    /\ told = Nothing /\ owed = Nothing /\ fact = Nothing /\ shown = Nothing
    /\ ran = [o \in Orders |-> 0]

InHand(o) == did[o] = "begun" /\ out[o] = "none"

-----------------------------------------------------------------------------
(* Start's steps, as the node's orders allow them *)

Follows ==
    /\ UNCHANGED <<orderVars, factVars, by, since>>
    /\ starts' = starts                                     \* CallsStart makes the starts
    /\ row[a] = "running" /\ row'[a] = "stopping" => InHand(End)
    /\ ~busy'[a]
    /\ ran' = IF proc'[a] \notin {NoProc, proc[a]} THEN [ran EXCEPT ![by] = @ + 1] ELSE ran
    /\ confirmed' = IF row'[a] = "running" THEN confirmed \cup {by} ELSE confirmed

F(A) == A /\ Follows

-----------------------------------------------------------------------------
(* The node *)

Begins(o) ==
    /\ up /\ did[o] = "none"
    /\ \A p \in 1..(o - 1) : out[p] # "none"
    /\ did' = [did EXCEPT ![o] = "begun"]
    /\ UNCHANGED <<vars, out, said, dark, offs, rowVars, factVars>>

\* The call to Sessions, which writes the row with the order's number in it.
CallsStart(o) ==
    /\ InHand(o)
    /\ \/ by # o \/ LinkBreak = "BeginsAgain"
       \/ LinkBreak = "DarkRedone" /\ o \in dark
    /\ B(RowWritten(a))
    /\ by' = o /\ since' = clock
    /\ UNCHANGED <<orderVars, factVars, confirmed, ran>>

RanSince == pidFile[a] # NoProc /\ pidFile[a].start > since

\* What the agent's row says of a start, or "none" while it does not say it yet.
JudgedStart(o) ==
    IF by # o /\ LinkBreak # "OldRowSettles"
      THEN IF row[a] \in Ended THEN "none" ELSE "refused"
    ELSE CASE row[a] = "none" -> "none"
           [] row[a] = "starting" -> IF LinkBreak = "CallIsStart" THEN "done" ELSE "none"
           [] row[a] \in {"running", "stopping"} -> "done"
           [] row[a] = "stopped" ->
                IF by \in confirmed \/ LinkBreak = "StoppedIsDone" THEN "done" ELSE "unknown"
           [] row[a] = "refused" -> IF o \in dark THEN "unknown" ELSE "refused"
           [] OTHER -> IF LinkBreak = "StartHolds" THEN "none" ELSE "unknown"

SettlesStart(o) ==
    /\ up
    /\ \/ InHand(o)
       \/ LinkBreak = "SettlesTwice" /\ out[o] = "unknown" /\ by = o /\ row[a] = "running"
    /\ JudgedStart(o) # "none"
    /\ ~(LinkBreak = "DarkRedone" /\ o \in dark)
    /\ out' = [out EXCEPT ![o] = JudgedStart(o)]
    /\ said' = IF JudgedStart(o) = "refused" /\ by = o /\ RanSince /\ LinkBreak # "RanUnsaid"
                 THEN said \cup {o} ELSE said
    /\ UNCHANGED <<vars, did, dark, offs, rowVars, factVars>>

\* The end is done once the row is free, which takes a process that is gone and a dead socket.
\* It is refused with no row, and unknown at its deadline.
JudgedEnd ==
    CASE row[a] = "none" -> "refused"
      [] row[a] \in Ended \ {"none"} -> "done"
      [] row[a] \in {"unknown", "orphan"} \/ (row[a] = "stopping" /\ late[a]) -> "unknown"
      [] OTHER -> "none"

SettlesEnd ==
    /\ up /\ InHand(End) /\ JudgedEnd # "none"
    /\ out' = [out EXCEPT ![End] = JudgedEnd]
    /\ UNCHANGED <<vars, did, said, dark, offs, rowVars, factVars>>

\* The state of the row goes out as a fact, in one commit with the mark that it is told.
Tells ==
    /\ Told /\ up /\ told # State /\ owed = Nothing /\ fact = Nothing
    /\ told' = State
    /\ IF LinkBreak = "ToldApart" THEN owed' = State /\ UNCHANGED fact
                                  ELSE fact' = State /\ UNCHANGED owed
    /\ UNCHANGED <<vars, orderVars, rowVars, shown>>

StoresOwed ==
    /\ up /\ owed # Nothing /\ fact' = owed /\ owed' = Nothing
    /\ UNCHANGED <<vars, orderVars, rowVars, told, shown>>

\* The whole node restarts. One agent's process of Sessions may too (RestartAgent), under F(Next).
NodeDies ==
    /\ R(FrameworkDies) /\ owed' = Nothing
    /\ UNCHANGED <<orderVars, rowVars, told, fact, shown>>

\* The host loses its power. The rows are synced. The files of the wrapper and of Claude Code may
\* be lost.
PowerOff ==
    /\ offs < MaxOffs /\ offs' = offs + 1
    /\ up' = FALSE /\ owed' = Nothing
    /\ proc' = [s \in S |-> NoProc] /\ sock' = [s \in S |-> FALSE] /\ foreign' = {}
    /\ busy' = [s \in S |-> FALSE]
    /\ call' = [s \in S |-> "none"] /\ cued' = [s \in S |-> FALSE]
    /\ pidFile' \in {pidFile, [s \in S |-> NoProc]} /\ file' \in {file, [s \in S |-> NoProc]}
    /\ RC!Restart
    /\ dark' = dark \cup {o \in Orders : InHand(o)}
    /\ UNCHANGED <<restarts, row, rowProc, starts, resume, past, clock, late, onTime, ends,
                   wrongKills, trees, treeGhosts, hardKills, cutTurns, names, clears, sweepVars,
                   storeVars, bareVars, asked, looks, did, out, said, rowVars, told, fact, shown>>

-----------------------------------------------------------------------------
(* The instance *)

Hears ==
    /\ fact # Nothing /\ shown' = fact /\ fact' = Nothing
    /\ UNCHANGED <<vars, orderVars, rowVars, told, owed>>

TakesSilence ==
    /\ LinkBreak = "SilenceEnds" /\ shown[1] = "running" /\ shown' = <<"stopped", shown[2]>>
    /\ UNCHANGED <<vars, orderVars, rowVars, told, owed, fact>>

-----------------------------------------------------------------------------

LNext ==
    \/ (F(Next) /\ (up' \/ ~up)) \/ NodeDies \/ PowerOff
    \/ SettlesEnd \/ Tells \/ StoresOwed \/ Hears \/ TakesSilence
    \/ \E o \in Orders : Begins(o)
    \/ \E o \in StartOrders : CallsStart(o) \/ SettlesStart(o)

LFairness ==
    /\ WF_lvars(F(Z(FrameworkStarts))) /\ WF_lvars(F(K(Tick(a)))) /\ WF_lvars(F(K(DtachExits(a))))
    /\ WF_lvars(F(B(Held(a)))) /\ WF_lvars(F(K(ViewerOpened(a)))) /\ WF_lvars(F(B(StartDecided(a))))
    /\ WF_lvars(F(B(Adopt(a)))) /\ WF_lvars(F(B(ReRead(a))))
    /\ WF_lvars(F(K(StopAsked(a)))) /\ WF_lvars(F(T(StopSettled(a))))
    /\ WF_lvars(F(K(StopTimedOut(a)))) /\ WF_lvars(F(B(RunningSettled(a))))
    /\ WF_lvars(F(K(CueIdle(a)))) /\ WF_lvars(F(E(EndClaimed(a))))
    /\ WF_lvars(F(K(\E c \in claims : EndSettled(c))))
    /\ WF_lvars(SettlesEnd) /\ WF_lvars(Tells) /\ WF_lvars(StoresOwed)
    /\ WF_lvars(Hears) /\ \A o \in Orders : WF_lvars(Begins(o))
    /\ \A o \in StartOrders : WF_lvars(CallsStart(o)) /\ WF_lvars(SettlesStart(o))

LSpec == LInit /\ [][LNext]_lvars /\ LFairness

-----------------------------------------------------------------------------
(* What must hold *)

LTypeOK ==
    /\ TypeOK
    /\ did \in [Orders -> {"none", "begun"}]
    /\ out \in [Orders -> {"none", "done", "refused", "unknown"}]
    /\ said \subseteq StartOrders /\ dark \subseteq Orders /\ confirmed \subseteq StartOrders
    /\ by \in {0} \cup StartOrders /\ offs \in 0..MaxOffs

\* The order of a start makes at most one process.
OneRun == \A o \in Orders : ran[o] <= 1

\* `done` is said only of a start whose own process was confirmed.
DoneIsTrue == \A o \in StartOrders : out[o] = "done" => ran[o] = 1 /\ o \in confirmed

\* `refused` is said only of a start with no process left, and it says so when one ran.
RefusedIsTrue ==
    \A o \in StartOrders : out[o] = "refused" =>
        /\ ~(by = o /\ (Live(a) \/ sock[a]))
        /\ ran[o] > 0 => o \in said

\* A start that has its outcome makes no process later.
SettledIsOver == [][\A o \in StartOrders : out[o] \in {"refused", "done"} => ran'[o] = ran[o]]_lvars

\* An order has one outcome.
OneOutcome == [][\A o \in Orders : out[o] # "none" => out'[o] = out[o]]_lvars

\* The end is done only once the process is gone. The start after it may make the next one.
EndIsTrue == out[End] = "done" /\ by # 3 => ~Live(a) /\ ~sock[a]

\* The instance shows an agent as over only when that run of it is.
ShownIsTrue == shown[1] \in {"stopped", "refused"} /\ shown[2] = by => ~Live(a) /\ ~sock[a]

\* Every order gets its outcome, so an end waits no longer than the start before it takes.
EverySettles == <>(\A o \in Orders : out[o] # "none")

\* The instance learns the state the agent stays in.
InstanceLearns == <>[](shown = State)

=============================================================================
