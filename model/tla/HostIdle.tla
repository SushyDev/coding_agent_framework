------------------------------ MODULE HostIdle ------------------------------
(***************************************************************************)
(* A finished agent on another host ends by itself (F-891, 7f-6), as one   *)
(* here does (F-437). The rules:                                           *)
(*                                                                         *)
(* 1. The bound runs once the report was told, no message is open and no   *)
(*    run, wait or call of the agent is open. A report that is held was    *)
(*    not told, so it keeps the agent.                                     *)
(* 2. The bound begins again when a message is stored, not when it is      *)
(*    delivered.                                                           *)
(* 3. The transaction that writes the own end looks at all of rule 1 once  *)
(*    more, and that no other end is ordered.                              *)
(* 4. The instance names each connection in its hello. It writes an own    *)
(*    end only while it has a connection, and the end carries that name.   *)
(* 5. The node carries an own end out only in the connection of that name, *)
(*    with no message stored behind it, and for an agent at rest. Else it  *)
(*    refuses it, `stale`.                                                 *)
(* 6. After `stale` the bound begins again.                                *)
(* 7. A node that does not say in its hello that it knows own ends is sent *)
(*    none.                                                                *)
(* 8. A person's or a parent's end is ordered also while an own end is on  *)
(*    its way, and is never stale. So the node may get two ends for one    *)
(*    run. The one that finds the run over is `done`, and nobody is told   *)
(*    of a fault.                                                          *)
(* 9. The sender of a message that the agent did not read is told.         *)
(*                                                                         *)
(* The one gap: a message that is stored after the end was written, and    *)
(* not yet at the node when the node carries it out. The end wins, and     *)
(* rule 9 holds. Each side sees a cut on its own, so the message may also  *)
(* be stored after the cut, before the node saw it. It is never one from   *)
(* before the end, and the node is never in a later connection.            *)
(*                                                                         *)
(* Models CodingAgentFramework.HostSeats, Sessions.Orders, Sessions.Node   *)
(* and the hello of Link.Host and Link.Node.                               *)
(*                                                                         *)
(* What it abstracts. Orders and facts cross once and in turn: Link.tla.   *)
(* What holds a report is HostChain.tla's. A process that dies, a give-up  *)
(* and a removal are HostSeat.tla's. The bound is a step that may come at  *)
(* any time once rule 1 holds. A command that an agent left running on its *)
(* host is no step here: the node reads it as an agent that is not at      *)
(* rest, and refuses the end.                                              *)
(*                                                                         *)
(* Fairness: every step but a cut, a message, a person's end and new work. *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Msgs,        \* messages that may be stored
    MaxCuts,     \* times the connection is cut
    MaxWork,     \* times the agent opens work
    MayPerson,   \* TRUE: a person may end the agent
    Knows,       \* TRUE: the node knows own ends
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "NoName",       \* the node does not look at the name
    "BehindUnread", \* the node does not look at what is behind the end
    "StoredUnseen", \* the instance does not look at messages that are stored and open
    "WorkUnseen",   \* the instance does not look at open work
    "HeldEnds",     \* a held report does not keep the agent
    "StaleStays",   \* after `stale` no other own end is written
    "OldNode",      \* a node that does not know own ends is sent one
    "OwnSwallows",  \* a person's end is not ordered while an own end is on its way
    "LostSilent",   \* the sender of an unread message is not told
    "SecondFault"   \* an end for a run that is over is answered as a fault
}

ASSUME /\ Break \in Breaks /\ {MaxCuts, MaxWork} \subseteq Nat
       /\ Msgs \subseteq (Nat \ {0}) /\ {MayPerson, Knows} \subseteq BOOLEAN

VARIABLES
    \* the connection
    wire,     \* its number, 0 while cut
    last,     \* the highest number used
    iconn,    \* the one the instance believes it has, or 0
    nconn,    \* the one the node believes it has, or 0
    \* the instance
    msg,      \* each message: "no", "open", "read" or "told"
    report,   \* "none", "held" or "told"
    work,     \* open work of the agent
    works,
    quiet,    \* the bound is over
    own,      \* an own end is on its way
    person,   \* "no", "asked" (not ordered) or "ordered"
    over,     \* the instance knows that the agent ended
    out,      \* orders on their way: <<kind, number>>
    back,     \* facts on their way
    \* the node
    line,     \* the orders it stored
    turn,     \* the message of the running turn, 0 for the first one's, or "none"
    live,
    \* what only the properties read
    since,    \* the messages stored since the own end was written
    bad,      \* an own end was carried out against the rules
    fault     \* somebody was told of a fault

vars == <<wire, last, iconn, nconn, msg, report, work, works, quiet, own, person, over, out, back,
          line, turn, live, since, bad, fault>>
conn == <<wire, last, iconn, nconn>>
node == <<line, turn, live, bad>>
inst == <<msg, report, work, works, quiet, own, person, over, since, fault>>

Init ==
    /\ wire = 1 /\ last = 1 /\ iconn = 1 /\ nconn = 1
    /\ msg = [m \in Msgs |-> "no"] /\ report = "none" /\ work = FALSE /\ works = 0
    /\ quiet = FALSE /\ own = FALSE /\ person = "no" /\ over = FALSE
    /\ out = <<>> /\ back = <<>> /\ line = <<>> /\ turn = <<0>> /\ live = TRUE
    /\ since = {} /\ bad = FALSE /\ fault = FALSE

HasMsg(q) == \E i \in 1..Len(q) : q[i][1] = "msg"
OpenMsg == \E m \in Msgs : msg[m] = "open"

---------------------------------------------------------------------------
\* The connection. Each side sees a cut on its own. The node's hello comes first, the instance's
\* answer has the name, and no order comes before it.
Cut == /\ wire # 0 /\ last <= MaxCuts /\ wire' = 0
       /\ UNCHANGED <<last, iconn, nconn, inst, out, back, node>>
InstanceSees == /\ iconn # wire /\ iconn # 0 /\ iconn' = 0
                /\ UNCHANGED <<wire, last, nconn, inst, out, back, node>>
NodeSees == /\ nconn # wire /\ nconn # 0 /\ nconn' = 0
            /\ UNCHANGED <<wire, last, iconn, inst, out, back, node>>
Dial == /\ wire = 0 /\ iconn = 0 /\ nconn = 0
        /\ last' = last + 1 /\ wire' = last + 1 /\ iconn' = last + 1
        /\ UNCHANGED <<nconn, inst, out, back, node>>
NodeHears == /\ wire # 0 /\ iconn = wire /\ nconn = 0 /\ nconn' = wire
             /\ UNCHANGED <<wire, last, iconn, inst, out, back, node>>

Joined == wire # 0 /\ iconn = wire /\ nconn = wire

---------------------------------------------------------------------------
\* The instance.
Store(m) ==
    /\ msg[m] = "no" /\ ~over
    /\ msg' = [msg EXCEPT ![m] = "open"] /\ quiet' = FALSE
    /\ since' = since \cup {m} /\ out' = Append(out, <<"msg", m>>)
    /\ UNCHANGED <<conn, report, work, works, own, person, over, fault, back, node>>

\* The agent opens a run, a wait or a call in a turn. It is a row of the instance.
Open == /\ live /\ turn # <<>> /\ ~work /\ works < MaxWork
        /\ work' = TRUE /\ works' = works + 1
        /\ UNCHANGED <<conn, msg, report, quiet, own, person, over, since, fault, out, back, node>>
Close == /\ work /\ work' = FALSE /\ quiet' = FALSE
         /\ UNCHANGED <<conn, msg, report, works, own, person, over, since, fault, out, back, node>>

Tell == /\ report = "held" /\ ~work /\ report' = "told"
        /\ UNCHANGED <<conn, msg, work, works, quiet, own, person, over, since, fault, out, back, node>>

Rests == /\ ~over
         /\ report = "told" \/ (Break = "HeldEnds" /\ report = "held")
         /\ ~OpenMsg \/ Break = "StoredUnseen"
         /\ ~work \/ Break \in {"WorkUnseen", "HeldEnds"}

Bound == /\ Rests /\ ~quiet /\ ~own /\ quiet' = TRUE
         /\ UNCHANGED <<conn, msg, report, work, works, own, person, over, since, fault, out, back, node>>

WriteOwn ==
    /\ Rests /\ quiet /\ iconn # 0 /\ ~own /\ person = "no"
    /\ Knows \/ Break = "OldNode"
    /\ own' = TRUE /\ since' = {} /\ out' = Append(out, <<"own", iconn>>)
    /\ UNCHANGED <<conn, msg, report, work, works, quiet, person, over, fault, back, node>>

PersonEnds ==
    /\ MayPerson /\ person = "no" /\ ~over
    /\ IF own /\ Break = "OwnSwallows"
         THEN person' = "asked" /\ out' = out
         ELSE person' = "ordered" /\ out' = Append(out, <<"end", 0>>)
    /\ UNCHANGED <<conn, msg, report, work, works, quiet, own, over, since, fault, back, node>>

Fact ==
    /\ Joined /\ back # <<>>
    /\ back' = Tail(back)
    /\ LET f == Head(back) IN
       /\ msg' = IF f[1] = "turn" /\ f[2] # 0 THEN [msg EXCEPT ![f[2]] = "read"]
                 ELSE IF f[1] = "unread" /\ Break # "LostSilent"
                   THEN [msg EXCEPT ![f[2]] = "told"] ELSE msg
       /\ report' = IF f = <<"turn", 0>> THEN "held" ELSE report
       /\ own' = IF f[1] = "stale" /\ Break # "StaleStays" THEN FALSE ELSE own
       /\ quiet' = IF f[1] \in {"stale", "turn"} THEN FALSE ELSE quiet
       /\ over' = (over \/ f[1] = "ended")
       /\ fault' = (fault \/ f[1] = "fault")
    /\ UNCHANGED <<conn, work, works, person, since, out, node>>

---------------------------------------------------------------------------
\* The node.
Arrive == /\ Joined /\ out # <<>>
          /\ line' = Append(line, Head(out)) /\ out' = Tail(out)
          /\ UNCHANGED <<conn, inst, back, turn, live, bad>>

TurnEnds == /\ live /\ turn # <<>>
            /\ back' = Append(back, <<"turn", turn[1]>>) /\ turn' = <<>>
            /\ UNCHANGED <<conn, inst, out, line, live, bad>>

TakeMsg ==
    /\ line # <<>> /\ Head(line)[1] = "msg" /\ turn = <<>>
    /\ line' = Tail(line)
    /\ IF live
         THEN turn' = <<Head(line)[2]>> /\ back' = back
         ELSE turn' = turn /\ back' = Append(back, <<"unread", Head(line)[2]>>)
    /\ UNCHANGED <<conn, inst, out, live, bad>>

TakeOwn ==
    /\ line # <<>> /\ Head(line)[1] = "own"
    /\ line' = Tail(line)
    /\ LET name == Head(line)[2]
           goes == /\ live /\ turn = <<>>
                   /\ nconn = name \/ Break = "NoName"
                   /\ ~HasMsg(Tail(line)) \/ Break = "BehindUnread"
       IN /\ live' = (live /\ ~goes)
          /\ back' = Append(back, IF goes THEN <<"ended", 0>> ELSE <<"stale", 0>>)
          /\ bad' = (bad \/ (goes /\ \/ nconn # name
                                     \/ HasMsg(Tail(line))
                                     \/ work
                                     \/ report # "told"
                                     \/ \E m \in Msgs : msg[m] = "open" /\ m \notin since))
    /\ UNCHANGED <<conn, inst, out, turn>>

TakeEnd ==
    /\ line # <<>> /\ Head(line)[1] = "end" /\ turn = <<>>
    /\ line' = Tail(line) /\ live' = FALSE
    /\ back' = Append(back, <<IF live \/ Break # "SecondFault" THEN "ended" ELSE "fault", 0>>)
    /\ UNCHANGED <<conn, inst, out, turn, bad>>

---------------------------------------------------------------------------
Fair == \/ InstanceSees \/ NodeSees \/ Dial \/ NodeHears \/ Close \/ Tell \/ Bound \/ WriteOwn
        \/ Fact \/ Arrive \/ TurnEnds \/ TakeMsg \/ TakeOwn \/ TakeEnd
Next == Fair \/ Cut \/ Open \/ PersonEnds \/ \E m \in Msgs : Store(m)

Spec == /\ Init /\ [][Next]_vars
        /\ WF_vars(InstanceSees) /\ WF_vars(NodeSees) /\ WF_vars(Dial) /\ WF_vars(NodeHears)
        /\ WF_vars(Close) /\ WF_vars(Tell) /\ WF_vars(Bound) /\ WF_vars(WriteOwn)
        /\ WF_vars(Fact) /\ WF_vars(Arrive) /\ WF_vars(TurnEnds)
        /\ WF_vars(TakeMsg) /\ WF_vars(TakeOwn) /\ WF_vars(TakeEnd)

---------------------------------------------------------------------------
TypeOK == /\ wire \in 0..last /\ iconn \in 0..last /\ nconn \in 0..last /\ last <= MaxCuts + 1
          /\ msg \in [Msgs -> {"no", "open", "read", "told"}]
          /\ report \in {"none", "held", "told"} /\ person \in {"no", "asked", "ordered"}
          /\ {work, quiet, own, over, live, bad, fault} \subseteq BOOLEAN

\* An own end is carried out only in its connection, with nothing behind it, no work open and the
\* report told. What it leaves unread was stored after it was written.
OnlyTheGap == ~bad

\* A node that does not know own ends gets none.
OldNodeGetsNone == Knows \/ ~own

\* Two ends for one run are no fault.
NoFaultTold == ~fault

\* Each stored message is read, or its sender is told.
MessageSettles == \A m \in Msgs : (msg[m] = "open") ~> (msg[m] \in {"read", "told"})

\* A finished agent is not left behind.
QuietEnds == <>over

PersonIsHeard == (person # "no") ~> over
=============================================================================
