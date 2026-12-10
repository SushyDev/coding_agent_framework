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
(* Models: CodingAgentFramework.Acts.fix/6 (the claimed act), MCP's fixes, *)
(* Prompts' `end`, way out and `leave`, and Delegates' own end             *)
(* (`end_quiet/5`). Left out: Mover's move, which claims its own key       *)
(* (F-569's new-1), and restarts (Claim.tla).                              *)
(*                                                                         *)
(* Break: "none" is the design. "TwoKeys": the own end keys its claim on   *)
(* its own state (its log offset, when it first read it, its try), as it   *)
(* did before F-569, so it and another path both hold the current state.  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Paths,     \* the paths that act on the delegate
    Own,       \* the delegate's own end, one of Paths
    MaxState,  \* the last state the delegate reaches
    Break      \* "none" or "TwoKeys"

ASSUME Break \in {"none", "TwoKeys"} /\ Own \in Paths

VARIABLES
    now,    \* the delegate's state, as fix_state/3 reads it
    keys,   \* Acts' table: the keys claimed, open or settled and kept
    open,   \* the claims in flight: [p (the path), s (the state read), k (its key)]
    acted,  \* ghost: the states an act ran on
    twice   \* ghost: an act ran on a state an act ran on before

vars == <<now, keys, open, acted, twice>>

\* The one key every path claims; under TwoKeys the own end's is its own.
Key(p, s) == IF Break = "TwoKeys" /\ p = Own THEN <<p, s>> ELSE <<"delegate", s>>

Init == now = 0 /\ keys = {} /\ open = {} /\ acted = {} /\ twice = FALSE

\* A path reads the state and claims its key: refused while any claim holds it.
Claim(p) ==
    LET c == [p |-> p, s |-> now, k |-> Key(p, now)] IN
    /\ c.k \notin keys
    /\ keys' = keys \cup {c.k}
    /\ open' = open \cup {c}
    /\ UNCHANGED <<now, acted, twice>>

\* The act, only on the state it claimed: it may move the state (a stop, a leave) or not
\* (an answer the delegate has not read yet). It settles with its key kept.
Act(c) ==
    /\ c \in open /\ c.s = now
    /\ open' = open \ {c}
    /\ acted' = acted \cup {now}
    /\ twice' = (twice \/ now \in acted)
    /\ \/ now' = now
       \/ now < MaxState /\ now' = now + 1
    /\ UNCHANGED keys

\* Refused before it acted (its state passed, or the owner's check refused it): the claim
\* settles and frees its key, so a later claim of that state is taken.
LetGo(c) ==
    /\ c \in open
    /\ open' = open \ {c}
    /\ keys' = keys \ {c.k}
    /\ UNCHANGED <<now, acted, twice>>

\* The delegate moves on by itself: an event, a reply, an exit.
Moves ==
    /\ now < MaxState
    /\ now' = now + 1
    /\ UNCHANGED <<keys, open, acted, twice>>

Next ==
    \/ \E p \in Paths : Claim(p)
    \/ \E c \in open : Act(c) \/ LetGo(c)
    \/ Moves

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ now \in 0..MaxState
    /\ open \subseteq [p : Paths, s : 0..MaxState, k : ({"delegate"} \cup Paths) \X (0..MaxState)]
    /\ keys \subseteq ({"delegate"} \cup Paths) \X (0..MaxState)
    /\ acted \subseteq 0..MaxState
    /\ twice \in BOOLEAN

\* At most one act in flight on the delegate as it is now: any second path is refused.
OneInFlight == \A c, d \in open : c.s = now /\ d.s = now => c = d

\* At most one act runs on one state of the delegate.
OneActPerState == ~twice

=============================================================================
