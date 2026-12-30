----------------------------- MODULE AccountPick -----------------------------
(***************************************************************************)
(* Which account an agent goes to, compared across candidate rules (F-684; *)
(* the live rule is "rate", F-1058). Each account has a weekly             *)
(* allowance of Cap units and resets on its own day: the resets are        *)
(* staggered and come in a fixed cyclic order, 1, 2, ..., N, 1, ...        *)
(* `next` is the account that resets next, so an account's distance to    *)
(* its reset is its place after `next` in that order.                      *)
(*                                                                         *)
(* An agent starts on the account the rule picks. Each unit of its work    *)
(* spends one unit of its account. At its account's limit the agent moves  *)
(* to the account the rule picks among those with room, and the move       *)
(* itself spends one unit there: the resume re-reads the whole             *)
(* conversation uncached. With no account with room it is held; once an    *)
(* account has room again (a reset), a held agent picks again, and stays   *)
(* on its own account when that one has room.                              *)
(*                                                                         *)
(* The rules, constant Rule:                                               *)
(*   "rate"          the live rule (Usage.pick/4, Usage.Room.standing/3):  *)
(*                   the most room for each reset until the account's own; *)
(*                   a move takes it among those with at least MinRoom     *)
(*                   left, else among any with room;                       *)
(*   "most_room"     the most room, the first at a tie (the rule before    *)
(*                   F-1058);                                              *)
(*   "soonest"       the soonest reset among those with room, so usage     *)
(*                   that would expire unused is spent first;              *)
(*   "soonest_room"  "soonest" among those with at least MinRoom left,     *)
(*                   else "soonest" among any with room (a hysteresis);    *)
(*   "home"          the agent's home (Home) while it has room, else the   *)
(*                   most room.                                            *)
(*                                                                         *)
(* Compaction at a move, constant Compact: work stops one unit short of    *)
(* the allowance, and that last unit is the reserve for compaction turns.  *)
(* Where the compaction runs depends on the old account:                   *)
(*   - It has room: the agent compacts there first, then moves, and the    *)
(*     resume reads the compacted conversation, which costs the new        *)
(*     account nothing in units (OldRoomCompacts). The compaction is two   *)
(*     steps, a start and an end, and the old account's limit may arrive   *)
(*     between them. Then the move is refused with a reason, the agent     *)
(*     stays on the old account with its conversation whole, and it is     *)
(*     held (NoHalfMove). Nothing retries in secret: the retry is the      *)
(*     held agent's next pick, and since the old account is now limited    *)
(*     it is the next case (RetryFromLimited, RefusalEnds).                *)
(*   - It is limited: the move needs nothing of it. The agent moves at     *)
(*     once and the new account pays one unit: either the session's model  *)
(*     re-reads the whole conversation, or a Haiku compaction reads it     *)
(*     there and the model reads the summary. Which costs less depends on  *)
(*     the conversation's size, so that is the simulation's question; here *)
(*     both are the same one unit.                                         *)
(* A move from a limited account to a limited one does not exist: a move   *)
(* goes only to an account with room (TargetHasRoom), and with none the    *)
(* agent is held until a reset. `at` names one account, so an agent is     *)
(* never on two; it is never on none once started (NeverNowhere,           *)
(* StaysPlaced).                                                           *)
(*                                                                         *)
(* Models CodingAgentFramework.Usage.pick/4 and Usage.Room.room/3 (the     *)
(* pick), and the callers that move at a limit or pick again at a reset:   *)
(* Mains, Delegates and Mover (a move as one step: its drain, end, copy    *)
(* and resume are Move.tla's), with Limits, the healer that asks the move  *)
(* (Limit.tla's). Compaction is not built. Left abstract: time but the     *)
(* order of the resets, the five-hour window, logins and the app's         *)
(* `usable:`, agents that end, and the size of a move (one unit, whatever  *)
(* the conversation).                                                      *)
(*                                                                         *)
(* Properties: a move only at a limit or at a pick after a reset           *)
(* (MoveCause), and only to an account with room (TargetHasRoom); an       *)
(* agent is not left held while an account has room (MayLeaveWhileRoom,    *)
(* NotLeftWhileRoom); a held agent runs again (RunsEventually); an         *)
(* agent's moves within one reset cycle stay at most MaxMoves              *)
(* (MovesBounded); a pick spends the soonest-expiring room first           *)
(* (SpendSoonest); a started agent is always on an account (NeverNowhere,  *)
(* StaysPlaced); and the compaction properties above. Which rule keeps     *)
(* which is in docs/build-notes/F-684.md; a rule's failing property has a  *)
(* Break_AccountPick_<Rule><Property>.cfg.                                 *)
(*                                                                         *)
(* Break: "none" is the design. "Rebalance" moves a running agent to an    *)
(* account with more room before any limit; "NoRepick" never picks again   *)
(* for a held agent; "WaitToCompact" compacts only on the old account, so  *)
(* an agent on a limited account waits for its reset; "AnyTarget" lets a   *)
(* move pick a limited account; "HalfMove" moves the agent when the limit  *)
(* arrives during its compaction instead of refusing the move.             *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    N,          \* the accounts, 1..N, in the order of their resets
    G,          \* the agents, 1..G; agent g's home is account ((g - 1) % N) + 1
    Cap,        \* an account's allowance, in units
    MinRoom,    \* the room a pick prefers, for Rules "soonest_room" and "rate"
    MaxMoves,   \* the bound MovesBounded checks
    Rule,
    Compact,    \* an agent compacts before a move
    Break

ASSUME Rule \in {"rate", "most_room", "soonest", "soonest_room", "home"}
ASSUME Compact \in BOOLEAN
ASSUME Break \in {"none", "Rebalance", "NoRepick", "WaitToCompact", "AnyTarget", "HalfMove"}

Acc == 1..N
Agents == 1..G
Home(g) == ((g - 1) % N) + 1

\* The units work may spend: all of them, or all but the compaction reserve.
Work_limit == IF Compact THEN Cap - 1 ELSE Cap

VARIABLES
    used,       \* each account's spent units since its reset
    at,         \* each agent's account; 0 before its start
    held,       \* each agent held: no account had room, or its move was refused
    next,       \* the account that resets next
    moves,      \* each agent's moves since the last cycle of resets ended
    pickOk,     \* every pick so far went to the soonest-resetting account with room
    compacting, \* each agent's compaction turn has started and not ended
    compacted,  \* each agent compacted on its account and not yet moved
    refused     \* each agent's move was refused by a limit during its compaction

vars == <<used, at, held, next, moves, pickOk, compacting, compacted, refused>>

\* How many resets away an account's own reset is: 0 for `next`.
Dist(a) == (a - next + N) % N

Room == {a \in Acc : used[a] < Work_limit}

\* The accounts a move may go to; Break "AnyTarget" lets it pick a limited one.
Targets(g) == IF Break = "AnyTarget" THEN Acc \ {at[g]} ELSE Room

MostRoom(S) == CHOOSE a \in S : \A b \in S : used[a] < used[b] \/ (used[a] = used[b] /\ a <= b)
Soonest(S) == CHOOSE a \in S : \A b \in S : Dist(a) <= Dist(b)

\* The most room per reset until its own, itself counted: a / b > c / d as a * d > c * b.
Rate(S) ==
    LET over(a, b) == (Cap - used[a]) * (Dist(b) + 1) - (Cap - used[b]) * (Dist(a) + 1)
    IN CHOOSE a \in S : \A b \in S : over(a, b) > 0 \/ (over(a, b) = 0 /\ a <= b)

\* The rule's account for agent g among S, or 0 when S is empty.
Pick(g, S) ==
    IF S = {} THEN 0
    ELSE CASE Rule = "most_room" -> MostRoom(S)
           [] Rule = "rate" ->
                LET roomy == {a \in S : at[g] = 0 \/ Cap - used[a] >= MinRoom}
                IN IF roomy # {} THEN Rate(roomy) ELSE Rate(S)
           [] Rule = "soonest" -> Soonest(S)
           [] Rule = "soonest_room" ->
                LET roomy == {a \in S : Cap - used[a] >= MinRoom}
                IN IF roomy # {} THEN Soonest(roomy) ELSE Soonest(S)
           [] Rule = "home" -> IF Home(g) \in S THEN Home(g) ELSE MostRoom(S)

TypeOK ==
    /\ used \in [Acc -> 0..Cap]
    /\ at \in [Agents -> 0..N]
    /\ held \in [Agents -> BOOLEAN]
    /\ next \in Acc
    /\ moves \in [Agents -> Nat]
    /\ pickOk \in BOOLEAN
    /\ compacting \in [Agents -> BOOLEAN]
    /\ compacted \in [Agents -> BOOLEAN]
    /\ refused \in [Agents -> BOOLEAN]

Init ==
    /\ used = [a \in Acc |-> 0]
    /\ at = [g \in Agents |-> 0]
    /\ held = [g \in Agents |-> FALSE]
    /\ next = 1
    /\ moves = [g \in Agents |-> 0]
    /\ pickOk = TRUE
    /\ compacting = [g \in Agents |-> FALSE]
    /\ compacted = [g \in Agents |-> FALSE]
    /\ refused = [g \in Agents |-> FALSE]

\* A start: the rule's account, or held when none has room. A start is not a move.
Start(g) ==
    /\ at[g] = 0 /\ ~held[g]
    /\ LET t == Pick(g, Room) IN
         IF t = 0
         THEN held' = [held EXCEPT ![g] = TRUE] /\ UNCHANGED <<at, pickOk>>
         ELSE /\ at' = [at EXCEPT ![g] = t]
              /\ pickOk' = (pickOk /\ t = Soonest(Room))
              /\ UNCHANGED held
    /\ UNCHANGED <<used, next, moves, compacting, compacted, refused>>

Min2(x, y) == IF x < y THEN x ELSE y

\* A move to t: the resume's re-read spends one unit there, none after a compaction.
MoveTo(g, t) ==
    /\ at' = [at EXCEPT ![g] = t]
    /\ used' = [used EXCEPT ![t] = Min2(Cap, used[t] + IF compacted[g] THEN 0 ELSE 1)]
    /\ moves' = [moves EXCEPT ![g] = moves[g] + 1]
    /\ pickOk' = (pickOk /\ t \in Room /\ t = Soonest(Room))
    /\ compacted' = [compacted EXCEPT ![g] = FALSE]
    /\ refused' = [refused EXCEPT ![g] = FALSE]


\* One unit of work on the agent's account. At its work limit: under Compact, the start of the
\* compaction turn while the old account has room for it; else the move the rule picks, or held.
Work(g) ==
    /\ at[g] # 0 /\ ~held[g] /\ ~compacting[g]
    /\ LET a == at[g] IN
         CASE used[a] < Work_limit ->
                /\ used' = [used EXCEPT ![a] = used[a] + 1]
                /\ UNCHANGED <<at, held, moves, pickOk, compacting, compacted, refused>>
           [] Compact /\ ~compacted[g] /\ used[a] < Cap ->
                /\ compacting' = [compacting EXCEPT ![g] = TRUE]
                /\ UNCHANGED <<used, at, held, moves, pickOk, compacted, refused>>
           [] Compact /\ ~compacted[g] /\ Break = "WaitToCompact" ->
                /\ held' = [held EXCEPT ![g] = TRUE]
                /\ UNCHANGED <<used, at, moves, pickOk, compacting, compacted, refused>>
           [] OTHER ->
                LET t == Pick(g, Targets(g)) IN
                  IF t = 0
                  THEN held' = [held EXCEPT ![g] = TRUE]
                       /\ UNCHANGED <<used, at, moves, pickOk, compacting, compacted, refused>>
                  ELSE MoveTo(g, t) /\ UNCHANGED <<held, compacting>>
    /\ UNCHANGED next

\* The compaction turn ends with its unit spent on the old account, while that account has room.
CompactDone(g) ==
    /\ compacting[g] /\ used[at[g]] < Cap
    /\ used' = [used EXCEPT ![at[g]] = used[at[g]] + 1]
    /\ compacting' = [compacting EXCEPT ![g] = FALSE]
    /\ compacted' = [compacted EXCEPT ![g] = TRUE]
    /\ UNCHANGED <<at, held, next, moves, pickOk, refused>>

\* The old account's limit arrives during the compaction turn: the move is refused, the agent
\* stays where it is with its conversation whole, and it is held for the next pick.
\* Break "HalfMove" moves it anyway, half compacted.
CompactLimited(g) ==
    /\ compacting[g]
    /\ used' = [used EXCEPT ![at[g]] = Cap]
    /\ compacting' = [compacting EXCEPT ![g] = FALSE]
    /\ IF Break = "HalfMove" /\ Room \ {at[g]} # {}
       THEN /\ at' = [at EXCEPT ![g] = Pick(g, Room \ {at[g]})]
            /\ UNCHANGED <<held, refused>>
       ELSE /\ held' = [held EXCEPT ![g] = TRUE]
            /\ refused' = [refused EXCEPT ![g] = TRUE]
            /\ UNCHANGED at
    /\ UNCHANGED <<next, moves, pickOk, compacted>>

CompactEnd(g) == CompactDone(g) \/ CompactLimited(g)

\* The next account resets. After the last in the order, a new cycle: the moves count again.
Reset ==
    /\ used' = [used EXCEPT ![next] = 0]
    /\ next' = (next % N) + 1
    /\ moves' = IF next = N THEN [g \in Agents |-> 0] ELSE moves
    /\ UNCHANGED <<at, held, pickOk, compacting, compacted, refused>>

\* A held agent picks again once an account has room: the explicit retry, never a hidden one.
\* It stays on its own account when that has room; staying is no move. Otherwise its old
\* account is limited, so it moves at once (the compaction, if any, runs on the new account).
\* Under WaitToCompact an agent that has not compacted waits for its own account's reset.
Repick(g) ==
    /\ Break # "NoRepick"
    /\ held[g] /\ Room # {}
    /\ (Break = "WaitToCompact" /\ Compact /\ at[g] # 0 /\ ~compacted[g]) => used[at[g]] < Cap
    /\ held' = [held EXCEPT ![g] = FALSE]
    /\ CASE at[g] \in Room ->
              /\ compacted' = [compacted EXCEPT ![g] = FALSE]
              /\ refused' = [refused EXCEPT ![g] = FALSE]
              /\ UNCHANGED <<used, at, moves, pickOk, compacting>>
         \* The old account has room for the compaction again (it reset and filled): compact first.
         [] Compact /\ at[g] # 0 /\ ~compacted[g] /\ used[at[g]] < Cap ->
              /\ compacting' = [compacting EXCEPT ![g] = TRUE]
              /\ refused' = [refused EXCEPT ![g] = FALSE]
              /\ UNCHANGED <<used, at, moves, pickOk, compacted>>
         [] OTHER ->
              LET t == Pick(g, Room) IN
                IF at[g] = 0
                THEN /\ at' = [at EXCEPT ![g] = t]
                     /\ pickOk' = (pickOk /\ t = Soonest(Room))
                     /\ UNCHANGED <<used, moves, compacting, compacted, refused>>
                ELSE MoveTo(g, t) /\ UNCHANGED compacting
    /\ UNCHANGED next

\* Break "Rebalance": a running agent moves to an account with more room before its limit.
Rebalance(g) ==
    /\ Break = "Rebalance"
    /\ at[g] # 0 /\ ~held[g] /\ ~compacting[g] /\ used[at[g]] < Work_limit
    /\ LET t == MostRoom(Room) IN
         /\ used[t] + 1 < used[at[g]]
         /\ MoveTo(g, t)
    /\ UNCHANGED <<held, next, compacting>>

Next ==
    \/ Reset
    \/ \E g \in Agents :
         Start(g) \/ Work(g) \/ CompactEnd(g) \/ Repick(g) \/ Rebalance(g)

\* Strong fairness for a held agent's pick: another agent may spend a reset's room first, so the
\* pick is enabled again and again rather than always (the `usage` cue reaches every held row).
\* A compaction turn ends.
Spec ==
    /\ Init /\ [][Next]_vars /\ WF_vars(Reset)
    /\ \A g \in Agents : SF_vars(Repick(g)) /\ WF_vars(CompactEnd(g))

-----------------------------------------------------------------------------
\* An agent's moves within one cycle of resets stay at most MaxMoves.
MovesBounded == \A g \in Agents : moves[g] <= MaxMoves

\* Every pick so far spent the room that expires soonest.
SpendSoonest == pickOk

\* A compacting or compacted agent is on its old account until it moves.
NeverNowhere == \A g \in Agents : (compacting[g] \/ compacted[g] \/ refused[g]) => at[g] \in Acc

StaysPlaced == [][\A g \in Agents : at[g] # 0 => at'[g] \in Acc]_vars

Moved(g) == at[g] # 0 /\ at'[g] # at[g]

\* A move leaves an account only at its work limit, or at a held agent's pick after a reset.
MoveCause == [][\A g \in Agents : Moved(g) => (used[at[g]] >= Work_limit \/ held[g])]_vars

\* A move goes only to an account with room: never from a limited account to a limited one.
TargetHasRoom == [][\A g \in Agents : Moved(g) => used[at'[g]] < Work_limit]_vars

\* A move from an account with room for the compaction comes after the compaction.
OldRoomCompacts ==
    [][\A g \in Agents : (Compact /\ Moved(g) /\ used[at[g]] < Cap) => compacted[g]]_vars

\* No move while a compaction turn runs: a limit during it refuses the move, never half of it.
NoHalfMove == [][\A g \in Agents : compacting[g] => at'[g] = at[g]]_vars

\* The retry after a refusal moves from a limited account, needing nothing of it.
RetryFromLimited ==
    [][\A g \in Agents : (refused[g] /\ Moved(g)) => used[at[g]] >= Cap /\ used'[at[g]] = used[at[g]]]_vars

\* A refused move is settled: the agent moves, or stays once its own account resets.
RefusalEnds == \A g \in Agents : refused[g] ~> ~refused[g]

HeldWithRoom(g) == held[g] /\ Room # {}

\* An agent is not left held while an account has room: it may pick at once,
MayLeaveWhileRoom == \A g \in Agents : HeldWithRoom(g) => ENABLED Repick(g)

\* ... and does.
NotLeftWhileRoom == \A g \in Agents : HeldWithRoom(g) ~> ~HeldWithRoom(g)

\* A held agent runs again.
RunsEventually == \A g \in Agents : held[g] ~> ~held[g]
=============================================================================
