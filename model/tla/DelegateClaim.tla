--------------------------- MODULE DelegateClaim ---------------------------
(***************************************************************************)
(* Every act on one delegate claims one key (F-569): the delegate's state *)
(* as `Delegates` reads it (`fix_state/3`), the same map for every path.   *)
(* The paths are the parent's fixes through MCP (end, interrupt, answer,   *)
(* resume), the inbox's end and way out of an unreadable screen, the       *)
(* inbox's leave of a waiting start, and the delegate's own end once its   *)
(* report is taken. Each reads the state, claims it in `Acts` (Claim.tla's *)
(* rule: one row per state), then acts only while that state is still the *)
(* delegate's (`Delegates.fix/5`'s compare, Claim.tla's Current), and      *)
(* settles. A refusal before the act frees its key; an act that ran, or    *)
(* may have, keeps it.                                                     *)
(*                                                                         *)
(* An act is in flight from its claim until it settles. One whose state   *)
(* passed can no longer act (the compare refuses it), so what must hold is *)
(* that at most one claim in flight is on the delegate's current state:    *)
(* any second path that reads the same state is refused `{:claimed, by}`.  *)
(* Across states, an act whose effect is still under way (a stop in its    *)
(* task) is fenced by the owner's checks, not by the claim (left out).     *)
(*                                                                         *)
(* A move (F-580) claims the same key: MCP reads the state, and `Mover`    *)
(* claims it as the move's act (`key:`), refused `{:claimed, by}` while    *)
(* another path holds it. The move then runs for many steps (its drain,    *)
(* stop, copy and start), and the state moves under it. So while a move's  *)
(* act is open, the state every path reads is the move's claim: the read   *)
(* answers `{:claimed, by}`, and a fix that claimed before the move does   *)
(* not act, since its compare reads the same. The move's read may be one   *)
(* step old (MCP reads, then `Mover` claims). Once the move's act settles, *)
(* moved, refused or unknown, the state names that move (`moved`, the      *)
(* newest move of the agent that ended), so its kept key is never the     *)
(* state a later path reads, and the agent is free again.                  *)
(*                                                                         *)
(* Models: CodingAgentFramework.Acts.fix/6 (the claimed act), MCP's fixes  *)
(* and its `move`, Prompts' `end`, way out and `leave`, Delegates' own end *)
(* (`end_quiet/5`) and its state (`claimed/4`), and Mover's claim of the   *)
(* key it is given. Left out: restarts (Claim.tla), and the limit healer's *)
(* move, which claims its own key (F-580's new-1).                         *)
(*                                                                         *)
(* Break: "none" is the design. "TwoKeys": the own end keys its claim on   *)
(* its own state (its log offset, when it first read it, its try), as it   *)
(* did before F-569, so it and another path both hold the current state.  *)
(* "MoveOwnKey": the move claims a key of its own and the state a path    *)
(* reads does not name it, as before F-580, so a stop acts while the move  *)
(* runs. "MoveKeepsKey": a settled move leaves the state as it was, so the *)
(* key it kept refuses the next path on a delegate whose state did not     *)
(* move (a move refused before it began).                                  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Paths,     \* the paths that act on the delegate, the move aside
    Own,       \* the delegate's own end, one of Paths
    MaxState,  \* the last state the delegate's process reaches
    MaxMoves,  \* how many moves of the delegate end (0: no move)
    Break      \* "none", "TwoKeys", "MoveOwnKey" or "MoveKeepsKey"

ASSUME Break \in {"none", "TwoKeys", "MoveOwnKey", "MoveKeepsKey"} /\ Own \in Paths

VARIABLES
    live,    \* the delegate's process as fix_state/3 reads it: its log, its row
    moves,   \* the moves of it that ended, which the state names (`moved`)
    keys,    \* Acts' table: the keys claimed, open or settled and kept
    open,    \* the fix claims in flight: [p (the path), s (the state read), k (its key)]
    move,    \* the move: [at ("none", "read" or "held"), s (the state read), k (its key)]
    moveKeys, \* ghost: the keys moves claimed
    acted,   \* ghost: the states an act ran on
    twice,   \* ghost: an act ran on a state an act ran on before
    raced    \* ghost: a fix acted while a move held the delegate

vars == <<live, moves, keys, open, move, moveKeys, acted, twice, raced>>

\* The state every path reads, its moves ended named in it.
State == <<live, moves>>

States == (0..MaxState) \X (0..MaxMoves)

\* The one key every path claims; under TwoKeys the own end's is its own.
Key(p, s) == IF Break = "TwoKeys" /\ p = Own THEN <<p, s>> ELSE <<"delegate", s>>

\* The move's key: the delegate's, or before F-580 its own.
MoveKey(s) == IF Break = "MoveOwnKey" THEN <<"move", s>> ELSE <<"delegate", s>>

NoMove == [at |-> "none", s |-> <<0, 0>>, k |-> <<"delegate", <<0, 0>>>>]

\* A move holds the delegate: its act is open in Acts.
Moving == move.at = "held"

\* What a path's read of the state answers while a move holds it: its claim, so the path is
\* refused `{:claimed, by}` at the read. Before F-580 the read did not name the move.
HeldByMove == Moving /\ Break # "MoveOwnKey"

Init ==
    /\ live = 0 /\ moves = 0
    /\ keys = {} /\ open = {} /\ move = NoMove /\ moveKeys = {}
    /\ acted = {} /\ twice = FALSE /\ raced = FALSE

\* A path reads the state and claims its key: refused while any claim holds it, or while a move
\* holds the delegate.
Claim(p) ==
    LET c == [p |-> p, s |-> State, k |-> Key(p, State)] IN
    /\ ~HeldByMove
    /\ c.k \notin keys
    /\ keys' = keys \cup {c.k}
    /\ open' = open \cup {c}
    /\ UNCHANGED <<live, moves, move, moveKeys, acted, twice, raced>>

\* The act, only on the state it claimed: it may move the state (a stop, a leave) or not
\* (an answer the delegate has not read yet). It settles with its key kept. While a move holds
\* the delegate, the compare reads the move's claim, and the act does not run.
Act(c) ==
    /\ c \in open /\ c.s = State /\ ~HeldByMove
    /\ open' = open \ {c}
    /\ acted' = acted \cup {State}
    /\ twice' = (twice \/ State \in acted)
    /\ raced' = (raced \/ Moving)
    /\ \/ live' = live
       \/ live < MaxState /\ live' = live + 1
    /\ UNCHANGED <<keys, moves, move, moveKeys>>

\* Refused before it acted (its state passed, or the owner's check refused it): the claim
\* settles and frees its key, so a later claim of that state is taken.
LetGo(c) ==
    /\ c \in open
    /\ open' = open \ {c}
    /\ keys' = keys \ {c.k}
    /\ UNCHANGED <<live, moves, move, moveKeys, acted, twice, raced>>

\* The delegate moves on by itself, or by a move's stop and start: an event, a reply, an exit.
Moves ==
    /\ live < MaxState
    /\ live' = live + 1
    /\ UNCHANGED <<moves, keys, open, move, moveKeys, acted, twice, raced>>

\* MCP reads the state for a move (refused while a move holds it), then `Mover` claims it.
MoveRead ==
    /\ move.at = "none" /\ moves < MaxMoves /\ ~HeldByMove
    /\ move' = [at |-> "read", s |-> State, k |-> MoveKey(State)]
    /\ UNCHANGED <<live, moves, keys, open, moveKeys, acted, twice, raced>>

\* `Mover` claims the key it was given, which may be one step old; a held key refuses it, and
\* nothing begins.
MoveClaim ==
    /\ move.at = "read"
    /\ IF move.k \notin keys
       THEN /\ keys' = keys \cup {move.k}
            /\ moveKeys' = moveKeys \cup {move.k}
            /\ move' = [move EXCEPT !.at = "held"]
       ELSE /\ move' = NoMove
            /\ UNCHANGED <<keys, moveKeys>>
    /\ UNCHANGED <<live, moves, open, acted, twice, raced>>

\* The move settles: moved, refused (before it began or after) or unknown. `Mover` marks its act
\* acted at the claim, so the key is kept in every case; the state names the move that ended.
MoveEnds ==
    /\ Moving
    /\ move' = NoMove
    /\ moves' = IF Break = "MoveKeepsKey" THEN moves ELSE moves + 1
    /\ UNCHANGED <<live, keys, open, moveKeys, acted, twice, raced>>

Next ==
    \/ \E p \in Paths : Claim(p)
    \/ \E c \in open : Act(c) \/ LetGo(c)
    \/ Moves
    \/ MoveRead
    \/ MoveClaim
    \/ MoveEnds

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

KeyOf == ({"delegate", "move"} \cup Paths) \X States

TypeOK ==
    /\ live \in 0..MaxState
    /\ moves \in 0..MaxMoves
    /\ open \subseteq [p : Paths, s : States, k : KeyOf]
    /\ move \in [at : {"none", "read", "held"}, s : States, k : KeyOf]
    /\ keys \subseteq KeyOf
    /\ moveKeys \subseteq keys
    /\ acted \subseteq States
    /\ twice \in BOOLEAN
    /\ raced \in BOOLEAN

\* At most one act in flight on the delegate as it is now: any second path is refused.
OneInFlight == \A c, d \in open : c.s = State /\ d.s = State => c = d

\* At most one act runs on one state of the delegate.
OneActPerState == ~twice

\* No other act runs on the delegate while a move holds it (F-580).
MoveAlone == ~raced

\* Once no move holds the delegate, no key a move kept is the state a path reads: a move that
\* ended, however it ended, leaves the delegate free (F-580).
MoveFreesKey == ~Moving => <<"delegate", State>> \notin moveKeys

=============================================================================
