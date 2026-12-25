------------------------------ MODULE Carrier -------------------------------
(***************************************************************************)
(* What carries the link to another host, and what is shown while nothing  *)
(* does (F-891, unit 2). The instance dials: one ssh at a time, which is   *)
(* joined to the node's Unix socket. Each side learns by itself that a     *)
(* connection ended, and one side may learn it long after the other: a     *)
(* host that slept keeps a dead connection open. The rules:                *)
(*                                                                         *)
(* 1. The instance has one connection. It lets go of it before it dials    *)
(*    the next, and reads nothing more from it: a line of the old one that *)
(*    is still on its way is dropped, and never read as the new one's.     *)
(* 2. At the node a new connection takes the place of the one it has, even *)
(*    while that one looks open. It may be one that the instance has let   *)
(*    go of meanwhile, whose way was slow. Then the newer one is ended,    *)
(*    the instance sees that, and dials again.                             *)
(* 3. The end of a connection that was let go of ends nothing else.        *)
(* 4. A host is shown as unheard once no hello came for the bound, counted *)
(*    from the cut. A dial that fails in between does not start the count  *)
(*    again. A connection with no hello is no word from the host: it       *)
(*    neither ends the count nor takes the state away. A hello does both.  *)
(* 5. ssh's keepalive asks the host's sshd, and says nothing of the node.  *)
(*    So once no line came for a while, the instance asks the node itself. *)
(*    Any line is a word from the node, not only the answer. A node that   *)
(*    says nothing for the bound after the question is let go of. The      *)
(*    bound is longer than a node that lives may take: it handles one      *)
(*    thing at a time, and the question waits behind what it has begun.    *)
(*                                                                         *)
(* Models CodingAgentFramework.Link.Carrier and .Link.Dial (the dials),    *)
(* .Link.Listener (the node's socket) and .Link.Heard (the state unheard). *)
(* The dropped lines are CodingAgentFramework.Link.Side's.                 *)
(*                                                                         *)
(* What it abstracts. One host. The node's facts stand for all rows; how   *)
(* rows are stored, sent again and settled is Link.tla's, and here the     *)
(* node sends each store's facts from the cursor the hello names. A cut in *)
(* the middle of a line loses the line. A dial that ssh refuses, or that   *)
(* finds no node, is one step (Refused). A hello that does not come in     *)
(* time is a cut. The growing wait between two dials is not modeled. A     *)
(* restart of the instance is Init: it counts from its start. A hello that *)
(* agrees on nothing (another version, a store that is ahead) is a word    *)
(* from the host all the same, so here every hello is one that agrees.     *)
(* Nothing reads the state unheard to decide: here nothing can.            *)
(* A node that hangs keeps its connections, and the kernel takes new ones  *)
(* for it: here such a dial waits, with no hello, until the node goes on.  *)
(* In the code it ends with no hello, and the next one waits. The rows     *)
(* down are left out: the node says each that it stored, which is a word.  *)
(* Time is urgent only where rule 5 is checked (Ask > 0): no tick passes   *)
(* while the instance has a line to read or a question to ask, or while a  *)
(* node that lives has had a line for Busy ticks.                          *)
(*                                                                         *)
(* Fairness: the instance's dial and all it reads, the arrival of the      *)
(* connection it holds, what the node reads and sends, and time. Cuts and  *)
(* restarts of the node get none and are bounded. Nor does the node's      *)
(* notice that a connection ended, or the late arrival of one that was let *)
(* go of: neither may ever come. A node that hangs may hang for ever.      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_Carrier_<value>.cfg that TLC must fail.                         *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxCuts,     \* connections the instance loses, or gives up on
    MaxRestarts, \* restarts of the node, each with its store or with a new one
    MaxFacts,    \* the facts each store of the node holds
    Away,        \* TRUE: the host is off, and ssh refuses each dial
    MaxHangs,    \* the times the node hangs while its host and its connections live
    Ask,         \* the ticks without a line after which the instance asks, or 0: rule 5 is left out
    Answer,      \* the ticks after the question in which a line must come
    Busy,        \* the most ticks that a node that lives takes to read its next line
    Bound,       \* the ticks without a hello after which the host is shown as unheard
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "LateLineRead",   \* a line of a connection that was let go of is read as the new one's
    "KeepsOld",       \* the node refuses a new connection while the one it has looks open
    "OldEndCuts",     \* the end of a connection that was let go of ends the new one
    "TimerStays",     \* a hello does not take back the timer that a cut had set
    "ConnectIsHeard", \* a connection with no hello takes the state unheard away
    "DialRearms",     \* each dial that fails starts the count again
    "NoQuestion",     \* the instance trusts ssh's keepalive alone
    "ShortBound"      \* the bound for the answer is the time of one line, not of two
}

ASSUME
    /\ {MaxCuts, MaxRestarts, MaxFacts, MaxHangs, Ask, Answer, Busy, Bound} \subseteq Nat
    /\ Bound > 0 /\ (Ask > 0 => Answer >= 2 * Busy /\ Busy > 0)
    /\ Away \in BOOLEAN
    /\ Break \in Breaks

\* One dial at first, one for each cut and restart, and one for each connection that arrives after
\* the instance let go of it, which ends the one that is up. One more for each time the node hangs.
MaxDials == 1 + 2 * MaxCuts + MaxRestarts + MaxHangs
Conns == 1..MaxDials
Off == Bound + 1
Question == MaxFacts + 1 \* in `down`, beside the facts applied
Patience == Ask + (IF Break = "ShortBound" THEN Busy ELSE Answer)

VARIABLES
    \* The instance.
    dials,   \* the connections dialed: 1 to `dials`
    mine,    \* the one it holds, or 0
    state,     \* "down", "greeting" (no hello yet) or "up"
    knows,   \* the store that `applied` counts in
    applied, \* the facts applied
    timer,   \* ticks until the host is shown as unheard, or Off
    shown,   \* the host is shown as unheard
    silent,  \* the ticks since a line came on the connection that is up
    asked,   \* the question went out since then
    \* The node.
    came,    \* the connections that reached its socket
    its,     \* the one it holds, or 0
    nstate,     \* "down", "greeting" or "up"
    store,   \* its store's id
    fsent,   \* the facts sent on the connection it holds
    left,    \* the connections it let go of whose end it did not see yet
    hung,    \* it does nothing, while its host and its connections live
    held,    \* the ticks its next line has waited
    \* On the way: c -> the lines, oldest first.
    up,      \* to the instance: <<"hello", store, 0>> or <<"fact", store, n>>
    down,    \* to the node: the facts applied, all of the hello that counts here, or the Question
    \* Bounds and ghosts.
    cuts, restarts, hangs,
    quiet,   \* ghost: the ticks since the last hello's connection ended, at most Bound
    mixed,   \* ghost: a fact of one store was counted in another's numbering
    doubt    \* ghost: the node hung at some time since the last line came

inst == <<dials, mine, state, knows, applied>>
view == <<timer, shown, quiet>>
node == <<came, its, nstate, store, fsent, left>>
faults == <<cuts, restarts>>
ask == <<silent, asked, doubt>>
live == <<hung, held, hangs>>
vars == <<inst, view, node, up, down, faults, mixed, ask, live>>

-----------------------------------------------------------------------------

Init ==
    /\ dials = 0 /\ mine = 0 /\ state = "down" /\ knows = 1 /\ applied = 0
    /\ timer = Bound /\ shown = FALSE /\ quiet = 0
    /\ came = {} /\ its = 0 /\ nstate = "down" /\ store = 1 /\ fsent = 0 /\ left = {}
    /\ up = [c \in Conns |-> <<>>] /\ down = [c \in Conns |-> <<>>]
    /\ cuts = 0 /\ restarts = 0 /\ mixed = FALSE
    /\ silent = 0 /\ asked = FALSE /\ doubt = FALSE
    /\ hung = FALSE /\ held = 0 /\ hangs = 0

-----------------------------------------------------------------------------
\* The instance.

Dial ==
    /\ mine = 0 /\ dials < MaxDials /\ ~Away
    /\ dials' = dials + 1 /\ mine' = dials + 1 /\ state' = "greeting"
    /\ IF Break = "ConnectIsHeard"
         THEN shown' = FALSE /\ timer' = Bound /\ UNCHANGED quiet
         ELSE UNCHANGED view
    /\ UNCHANGED <<knows, applied, node, up, down, faults, mixed, ask, live>>

\* A dial that ends before it reaches a node. It changes nothing.
Refused ==
    /\ mine = 0
    /\ timer' = IF Break = "DialRearms" /\ timer # Off THEN Bound ELSE timer
    /\ UNCHANGED <<inst, shown, quiet, node, up, down, faults, mixed, ask, live>>

\* A line came, or the connection ended.
Word == silent' = 0 /\ asked' = FALSE /\ doubt' = hung

\* The instance lets go of its connection. The count starts only when a host that was heard is not.
LetGo ==
    /\ mine' = 0 /\ state' = "down"
    /\ IF state = "up" THEN timer' = Bound /\ quiet' = 0 ELSE UNCHANGED <<timer, quiet>>
    /\ UNCHANGED <<dials, knows, applied, shown>>
    /\ Word

\* The ssh died, its keepalive had no answer, or no hello came in time. The node may not know.
Cut ==
    /\ mine # 0 /\ cuts < MaxCuts
    /\ cuts' = cuts + 1 /\ LetGo
    /\ UNCHANGED <<node, up, down, restarts, mixed, live>>

\* The node let go of it, and all that it had said was read.
SeeEnd ==
    /\ mine # 0 /\ mine \in came /\ mine # its /\ up[mine] = <<>>
    /\ LetGo
    /\ UNCHANGED <<node, up, down, faults, mixed, live>>

\* No line came for a while: the instance asks. It asks once until a line comes.
MustAsk == Ask > 0 /\ Break # "NoQuestion" /\ state = "up" /\ ~asked /\ silent >= Ask

AskNode ==
    /\ MustAsk
    /\ asked' = TRUE /\ down' = [down EXCEPT ![mine] = Append(@, Question)]
    /\ UNCHANGED <<inst, view, node, up, faults, mixed, silent, doubt, live>>

\* Nor did one come for the bound after the question.
GiveUp ==
    /\ state = "up" /\ asked /\ silent = Patience /\ up[mine] = <<>>
    /\ LetGo
    /\ UNCHANGED <<node, up, down, faults, mixed, live>>

\* What a line does. A fact is applied if it has the next number (Link.tla, rule 1).
Take(line) ==
    IF line[1] = "hello"
      THEN /\ state' = "up"
           /\ knows' = line[2] /\ applied' = IF line[2] = knows THEN applied ELSE 0
           /\ shown' = FALSE /\ quiet' = 0
           /\ timer' = IF Break = "TimerStays" THEN timer ELSE Off
           /\ down' = [down EXCEPT ![mine] = Append(@, applied')]
           /\ UNCHANGED <<dials, mine, mixed>>
      ELSE /\ IF state = "up" /\ line[1] = "fact" /\ line[3] = applied + 1
                THEN applied' = applied + 1 /\ mixed' = (mixed \/ line[2] # knows)
                ELSE UNCHANGED <<applied, mixed>>
           /\ UNCHANGED <<dials, mine, state, knows, view, down>>

Read ==
    /\ mine # 0 /\ up[mine] # <<>>
    /\ Take(Head(up[mine])) /\ up' = [up EXCEPT ![mine] = Tail(@)] /\ Word
    /\ UNCHANGED <<node, faults, live>>

\* A line of a connection that was let go of.
ReadLate ==
    \E c \in 1..dials :
        /\ c # mine /\ up[c] # <<>>
        /\ up' = [up EXCEPT ![c] = Tail(@)]
        /\ IF Break = "LateLineRead" /\ mine # 0
             THEN Take(Head(up[c]))
             ELSE UNCHANGED <<inst, view, down, mixed>>
        /\ UNCHANGED <<node, faults, ask, live>>

-----------------------------------------------------------------------------
\* Time, and the state unheard.

Waits == its # 0 /\ down[its] # <<>> \* a line for the node
Counts == Ask > 0 /\ state = "up" /\ silent < Patience

\* What a side that lives does before the next tick.
Urgent ==
    \/ mine # 0 /\ up[mine] # <<>>
    \/ MustAsk
    \/ Waits /\ ~hung /\ held = Busy

Tick ==
    /\ timer \in 1..Bound \/ (state # "up" /\ quiet < Bound) \/ Counts
    /\ Ask > 0 => ~Urgent
    /\ silent' = IF Counts THEN silent + 1 ELSE silent
    /\ held' = IF Ask > 0 /\ Waits /\ ~hung THEN held + 1 ELSE held
    /\ timer' = IF timer \in 1..Bound THEN timer - 1 ELSE timer
    /\ quiet' = IF state # "up" /\ quiet < Bound THEN quiet + 1 ELSE quiet
    /\ UNCHANGED <<inst, shown, node, up, down, faults, mixed, asked, doubt, hung, hangs>>

Show ==
    /\ timer = 0
    /\ timer' = Off /\ shown' = TRUE
    /\ UNCHANGED <<inst, quiet, node, up, down, faults, mixed, ask, live>>

-----------------------------------------------------------------------------
\* The node.

\* A connection reaches the socket, perhaps after the instance let go of it. The node speaks first.
Arrive(c) ==
    /\ ~hung /\ c <= dials /\ c \notin came /\ came' = came \cup {c}
    /\ IF Break = "KeepsOld" /\ its # 0
         THEN UNCHANGED <<its, nstate, store, fsent, left, up, held>>
         ELSE /\ held' = 0 /\ its' = c /\ nstate' = "greeting" /\ fsent' = 0
              /\ left' = IF its = 0 THEN left ELSE left \cup {its}
              /\ up' = [up EXCEPT ![c] = <<<<"hello", store, 0>>>>]
              /\ UNCHANGED store
    /\ UNCHANGED <<inst, view, down, faults, mixed, ask, hung, hangs>>

NodeRead ==
    /\ ~hung /\ its # 0 /\ down[its] # <<>>
    /\ IF Head(down[its]) = Question
         THEN up' = [up EXCEPT ![its] = Append(@, <<"here", store, 0>>)] /\ UNCHANGED <<nstate, fsent>>
         ELSE nstate' = "up" /\ fsent' = Head(down[its]) /\ UNCHANGED up
    /\ down' = [down EXCEPT ![its] = Tail(@)] /\ held' = 0
    /\ UNCHANGED <<inst, view, came, its, store, left, faults, mixed, ask, hung, hangs>>

SendFact ==
    /\ ~hung /\ nstate = "up" /\ fsent < MaxFacts
    /\ fsent' = fsent + 1 /\ up' = [up EXCEPT ![its] = Append(@, <<"fact", store, fsent + 1>>)]
    /\ UNCHANGED <<inst, view, came, its, nstate, store, left, down, faults, mixed, ask, live>>

\* The node sees that its connection ended.
NodeSeeEnd ==
    /\ ~hung /\ its # 0 /\ its # mine
    /\ its' = 0 /\ nstate' = "down" /\ held' = 0
    /\ UNCHANGED <<inst, view, came, store, fsent, left, up, down, faults, mixed, ask, hung, hangs>>

\* It sees the end of one that it let go of.
OldEnd ==
    \E c \in left :
        /\ ~hung /\ left' = left \ {c}
        /\ IF Break = "OldEndCuts" THEN its' = 0 /\ nstate' = "down" ELSE UNCHANGED <<its, nstate>>
        /\ UNCHANGED <<inst, view, came, store, fsent, up, down, faults, mixed, ask, live>>

\* The node starts again, on its store or on a new one. Its connections end.
Restart ==
    /\ restarts < MaxRestarts /\ restarts' = restarts + 1
    /\ store' \in {store, store + 1}
    /\ its' = 0 /\ nstate' = "down" /\ fsent' = 0 /\ left' = {} /\ hung' = FALSE /\ held' = 0
    /\ UNCHANGED <<inst, view, came, up, down, cuts, mixed, ask, hangs>>

\* The node's process stops doing anything, and may go on later. Its connections stay open.
Hang ==
    /\ ~hung /\ hangs < MaxHangs
    /\ hung' = TRUE /\ hangs' = hangs + 1 /\ doubt' = TRUE
    /\ UNCHANGED <<inst, view, node, up, down, faults, mixed, silent, asked, held>>

GoOn ==
    /\ hung /\ hung' = FALSE
    /\ UNCHANGED <<inst, view, node, up, down, faults, mixed, ask, held, hangs>>

-----------------------------------------------------------------------------

Next ==
    \/ Dial \/ Refused \/ Cut \/ SeeEnd \/ Read \/ ReadLate \/ AskNode \/ GiveUp \/ Hang \/ GoOn
    \/ Tick \/ Show
    \/ (\E c \in Conns : Arrive(c)) \/ NodeRead \/ SendFact \/ NodeSeeEnd \/ OldEnd \/ Restart

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Dial) /\ WF_vars(SeeEnd) /\ WF_vars(Read) /\ WF_vars(Tick) /\ WF_vars(Show)
    /\ WF_vars(mine # 0 /\ Arrive(mine)) /\ WF_vars(NodeRead) /\ WF_vars(SendFact)
    /\ WF_vars(AskNode) /\ WF_vars(GiveUp)

-----------------------------------------------------------------------------

TypeOK ==
    /\ dials \in 0..MaxDials /\ mine \in 0..dials /\ state \in {"down", "greeting", "up"}
    /\ knows \in 1..(MaxRestarts + 1) /\ applied \in 0..MaxFacts
    /\ timer \in 0..Off /\ shown \in BOOLEAN /\ quiet \in 0..Bound
    /\ came \subseteq 1..dials /\ its \in {0} \cup came /\ nstate \in {"down", "greeting", "up"}
    /\ store \in 1..(MaxRestarts + 1) /\ fsent \in 0..MaxFacts /\ left \subseteq came
    /\ cuts \in 0..MaxCuts /\ restarts \in 0..MaxRestarts /\ mixed \in BOOLEAN
    /\ silent \in 0..Patience /\ asked \in BOOLEAN /\ doubt \in BOOLEAN
    /\ hung \in BOOLEAN /\ held \in 0..Busy /\ hangs \in 0..MaxHangs

\* The bound on the dials hides nothing: one is left whenever the instance needs one.
DialsLeft == mine = 0 => dials < MaxDials

\* No fact of a lost store is counted as one of the new store's.
NotMixed == ~mixed

\* A host is shown as unheard only after the bound, and never while it is heard.
ShownAfterBound == shown => state # "up" /\ quiet = Bound

\* Only a hello takes the state away.
GoneAtHello == [][shown /\ ~shown' => state' = "up"]_vars

\* A silent host is shown in the end, however often it is dialed (Carrier_Away).
ShownAtLast == (state # "up" /\ quiet = Bound) ~> (shown \/ state = "up")

\* The node drops the connection that the instance holds only for a newer arrival, or as it ends.
EndIsItsOwn == [][its # 0 /\ its' = 0 => its # mine \/ restarts' # restarts]_vars

\* A node that hangs for good is shown, though its host answers every keepalive.
HungIsShown == <>[]hung => <>[]shown

\* A connection that both sides hold is given up only if the node hung: never for a node at work.
KeptIfAlive ==
    [][state = "up" /\ mine' = 0 /\ cuts' = cuts /\ mine = its => doubt]_vars

\* Once the faults are over, and the node does not hang for good, both sides are up on one
\* connection, and all facts are applied.
HeardAtLast ==
    <>[]~hung => <>[](state = "up" /\ nstate = "up" /\ mine = its /\ knows = store /\ applied = MaxFacts)

=============================================================================
