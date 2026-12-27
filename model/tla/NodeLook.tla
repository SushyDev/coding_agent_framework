------------------------------ MODULE NodeLook ------------------------------
(***************************************************************************)
(* One look of a node over its agents, and a store that is busy in the     *)
(* middle of it (F-967). StartLink.tla and StreamLink.tla say which act an *)
(* order takes. This says that the node knows each act it began. The       *)
(* rules:                                                                  *)
(*                                                                         *)
(* 1. A look reads one agent after the other. An act is marked in the      *)
(*    store, then it runs in a process of its own, and the node remembers  *)
(*    it as a job until it has read its end.                               *)
(* 2. The store may be busy at any read or write. The look then ends, and  *)
(*    another one is due. It keeps the jobs that it began.                 *)
(* 3. The agent whose step met the busy store keeps its answer. Its write  *)
(*    may have been stored, so an answer of an order that has its outcome  *)
(*    is passed by.                                                        *)
(* 4. An agent with a job is not looked at.                                *)
(*                                                                         *)
(* Models CodingAgentFramework.Sessions.Node: look_all, one, run and the   *)
(* end of an act's process.                                                *)
(*                                                                         *)
(* What it abstracts. Each act settles its order: one that must wait is    *)
(* made again by a later look, as after a restart. All orders are there at *)
(* the start. The end of an old setup is a step of its agent like another. *)
(* The store is busy at most MaxBusy times, so it is free in the end.      *)
(*                                                                         *)
(* Every act dies with its node: a watcher kills it once the node is gone. *)
(* A call that it sent before is read ahead of the next life's calls. So a *)
(* restart takes the acts away here. The kill takes a moment, in which the *)
(* next life may begin the same act, so OneAct is about one life and does  *)
(* not hold across two. What each act does in that moment is in            *)
(* docs/build-notes/F-967.md.                                              *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Agents,
    Last,         \* the orders of each agent are 1..Last
    MaxBusy,
    MaxRestarts,
    Break

Breaks == {
    "none",
    "LookForgets",  \* a busy store puts the node back to what it knew before the look
    "NotDueAgain",  \* a look that a busy store ended makes no other look due
    "DropsAnswer"   \* the agent whose step met the busy store loses its answer
}

ASSUME Break \in Breaks /\ Last \in Nat \ {0} /\ MaxBusy \in Nat /\ MaxRestarts \in Nat

VARIABLES
    done,      \* table: a -> how many of its orders have their outcome
    marked,    \* table: the agents whose next order is marked
    runs,      \* a -> the acts that run, of this life of the node
    ended,     \* a -> the acts that ended, and the node has not read it
    jobs,      \* in memory: a -> the order whose act runs, or 0
    answers,   \* in memory: a -> the order whose act's answer is here, or 0
    due,       \* a look is due, by a message or by the timer
    looking,   \* a look is under way
    left,      \* the agents that this look has still to read
    at,        \* the agent that it reads now, as a set of one, or {}
    was,       \* the answer of that agent when its step began
    before,    \* jobs and answers when the look began (kept for LookForgets alone)
    crashed,   \* ghost: the node read the end of an act that it did not know
    busies, restarts

table == <<done, marked>>
acts == <<runs, ended>>
memory == <<jobs, answers>>
look == <<looking, left, at, was, before>>
counts == <<crashed, busies, restarts>>
vars == <<table, acts, memory, due, look, counts>>

None == [a \in Agents |-> 0]
NoLook == looking' = FALSE /\ left' = {} /\ at' = {} /\ was' = 0 /\ before' = <<None, None>>

Init ==
    /\ done = None /\ marked = {} /\ runs = None /\ ended = None
    /\ jobs = None /\ answers = None /\ due = TRUE
    /\ looking = FALSE /\ left = {} /\ at = {} /\ was = 0 /\ before = <<None, None>>
    /\ crashed = FALSE /\ busies = 0 /\ restarts = 0

-----------------------------------------------------------------------------
(* The look *)

LookBegins ==
    /\ due /\ ~looking /\ ~crashed
    /\ due' = FALSE /\ looking' = TRUE
    /\ left' = {a \in Agents : jobs[a] = 0}
    /\ before' = IF Break = "LookForgets" THEN memory ELSE before
    /\ UNCHANGED <<table, acts, memory, at, was, counts>>

Reads(a) ==
    /\ looking /\ at = {} /\ a \in left
    /\ at' = {a} /\ was' = answers[a] /\ left' = left \ {a}
    /\ UNCHANGED <<table, acts, memory, due, looking, before, counts>>

Next1(a) == done[a] + 1
Answered(a) == answers[a] = Next1(a)
Forget(a) == answers' = [answers EXCEPT ![a] = 0]
StepOver == at' = {} /\ was' = 0 /\ UNCHANGED <<looking, left, before>>

\* The outcome is written. The same step of the agent goes on.
Settles(a) ==
    /\ a \in at /\ Answered(a)
    /\ done' = [done EXCEPT ![a] = @ + 1] /\ marked' = marked \ {a} /\ Forget(a)
    /\ UNCHANGED <<acts, jobs, due, look, counts>>

Marks(a) ==
    /\ a \in at /\ ~Answered(a) /\ done[a] < Last /\ a \notin marked
    /\ marked' = marked \cup {a} /\ Forget(a)
    /\ UNCHANGED <<done, acts, jobs, due, look, counts>>

\* Nothing of the store is read after this in the agent's step. An open order makes a look due.
Runs(a) ==
    /\ a \in at /\ ~Answered(a) /\ a \in marked
    /\ runs' = [runs EXCEPT ![a] = @ + 1] /\ jobs' = [jobs EXCEPT ![a] = Next1(a)]
    /\ Forget(a) /\ due' = TRUE /\ StepOver
    /\ UNCHANGED <<table, ended, counts>>

NothingToDo(a) ==
    /\ a \in at /\ ~Answered(a) /\ done[a] = Last
    /\ Forget(a) /\ StepOver
    /\ UNCHANGED <<table, acts, jobs, due, counts>>

LookEnds ==
    /\ looking /\ at = {} /\ left = {}
    /\ NoLook /\ UNCHANGED <<table, acts, memory, due, counts>>

\* At any read or write of the look, also before its first agent and after a write of this agent.
MeetsBusy ==
    /\ looking /\ busies < MaxBusy /\ busies' = busies + 1
    /\ due' = (due \/ Break # "NotDueAgain")
    /\ IF Break = "LookForgets"
         THEN jobs' = before[1] /\ answers' = before[2]
         ELSE /\ jobs' = jobs
              /\ answers' = [a \in Agents |->
                               IF a \notin at THEN answers[a]
                               ELSE IF Break = "DropsAnswer" THEN 0 ELSE was]
    /\ NoLook /\ UNCHANGED <<table, acts, crashed, restarts>>

-----------------------------------------------------------------------------
(* The acts and the node's life *)

\* At any time, also during a look. The node reads it later.
ActEnds(a) ==
    /\ runs[a] > 0
    /\ runs' = [runs EXCEPT ![a] = @ - 1] /\ ended' = [ended EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<table, memory, due, look, counts>>

ReadsEnd(a) ==
    /\ ended[a] > 0 /\ ~looking /\ ~crashed
    /\ ended' = [ended EXCEPT ![a] = @ - 1]
    /\ IF jobs[a] = 0
         THEN crashed' = TRUE /\ UNCHANGED <<memory, due>>
         ELSE /\ jobs' = [jobs EXCEPT ![a] = 0] /\ answers' = [answers EXCEPT ![a] = jobs[a]]
              /\ due' = TRUE /\ UNCHANGED crashed
    /\ UNCHANGED <<table, runs, look, busies, restarts>>

NodeRestarts ==
    /\ restarts < MaxRestarts /\ restarts' = restarts + 1
    /\ runs' = None /\ ended' = None /\ jobs' = None /\ answers' = None
    /\ due' = TRUE /\ crashed' = FALSE
    /\ NoLook /\ UNCHANGED <<table, busies>>

-----------------------------------------------------------------------------

LookGoesOn ==
    \/ LookEnds
    \/ \E a \in Agents : Reads(a) \/ Settles(a) \/ Marks(a) \/ Runs(a) \/ NothingToDo(a)

Next ==
    \/ LookBegins \/ LookGoesOn \/ MeetsBusy \/ NodeRestarts
    \/ \E a \in Agents : ActEnds(a) \/ ReadsEnd(a)

\* The node reads its messages in turn, so looks never keep the end of an act waiting for good: SF.
Fairness ==
    /\ WF_vars(LookBegins) /\ WF_vars(LookGoesOn)
    /\ \A a \in Agents : WF_vars(ActEnds(a)) /\ SF_vars(ReadsEnd(a))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ done \in [Agents -> 0..Last] /\ marked \subseteq Agents
    /\ runs \in [Agents -> Nat] /\ ended \in [Agents -> Nat]
    /\ jobs \in [Agents -> 0..Last] /\ answers \in [Agents -> 0..Last]
    /\ due \in BOOLEAN /\ looking \in BOOLEAN /\ crashed \in BOOLEAN
    /\ left \subseteq Agents /\ at \subseteq Agents /\ Cardinality(at) <= 1 /\ was \in 0..Last
    /\ busies \in 0..MaxBusy /\ restarts \in 0..MaxRestarts

\* The node knows each act that it began, until it has read its end.
Known == \A a \in Agents : runs[a] + ended[a] > 0 => jobs[a] # 0

\* One life of the node never runs two acts of one agent side by side.
OneAct == \A a \in Agents : runs[a] <= 1

NoCrash == ~crashed

\* An answer goes only once its order has its outcome, or with the node's life.
AnswerKept ==
    [][\A a \in Agents : Answered(a) =>
         answers'[a] = answers[a] \/ done'[a] = answers[a] \/ restarts' # restarts]_vars

EverySettles == <>(\A a \in Agents : done[a] = Last)
=============================================================================
