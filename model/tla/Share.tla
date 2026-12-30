------------------------------- MODULE Share --------------------------------
(***************************************************************************)
(* The move at a share of the weekly allowance (F-686; docs/design.md,    *)
(* "Moving it starts on its own when the account reaches 90 % of its      *)
(* weekly allowance"). The limit's healer reads each account's weekly     *)
(* share. When an account's share is at or over `share:` (0.9 by default) *)
(* it moves each agent on it to the account with the most room, through   *)
(* the Mover, before any limit holds the agent.                           *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Limits   its share step: for each agent on an account at or over the *)
(*            share, with no move under way and no dialog open, it claims *)
(*            the state `share_move:<agent>:<account>:<resets_at>` in Acts *)
(*            (the account's crossing: its weekly window), then hands the *)
(*            claim to the Mover. At most `share_cap:` such moves are open *)
(*            at once;                                                     *)
(*   Acts     a claimed state is claimed once: a second claim is refused, *)
(*            whether the first is open or ended, and a restart keeps it; *)
(*   Mover    the move itself, Move.tla's, here one step that ends on the *)
(*            target or, refused or failed, on the source;                *)
(*   Usage    each account's weekly share, which rises, and its reset,     *)
(*            which starts a new window (a new crossing).                 *)
(*                                                                         *)
(* The target is the account the Mover's pick answers (Usage.pick/4). Its *)
(* rate, room by the time until the reset, is left abstract: the pick may *)
(* name any account below the share, and one at or over it only when no   *)
(* other is below it, then the one with the most room (PickBelow,         *)
(* F-1058). The healer moves only when that account is                    *)
(* below the share, and so has more room than the source. An account at   *)
(* or over the share stays there until its reset, since a share only      *)
(* rises within its window. So an agent never moves back into an account  *)
(* it left in the same window: no ping-pong (NoPingPong), even when both  *)
(* accounts are over the share and one's share overtakes the other's.     *)
(*                                                                         *)
(* Left abstract: the move's protocol (Move.tla); the limit's own remedies *)
(* (Limit.tla), which take over an agent once a limit holds it; the       *)
(* five-hour window, which the pick's room reads beside the weekly one.   *)
(* The healer's memory is lost at a restart; its claims and the moves     *)
(* under way are rows and survive.                                        *)
(*                                                                         *)
(* Fairness: the healer and the Mover take each step while it is enabled; *)
(* usage, resets, dialogs and restarts happen or not.                     *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_Share_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Accounts,     \* the Claude accounts
    Agents,       \* the agents, mains and delegates alike
    Home,         \* the account every agent starts on
    Full,         \* the top share level: the weekly limit
    Share,        \* the share level at which the move starts (90 %)
    Cap,          \* `share_cap:`: share moves open at once
    MaxResets,    \* weekly resets per account
    MaxRestarts,  \* restarts of the framework
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "AnyRoom",    \* the target needs only more room than the source, not a share below it
    "Twice",      \* no claim per crossing: an agent moves again from the same window
    "NoCap",      \* no bound on the share moves open at once
    "Dialog",     \* an agent with a dialog open is moved
    "RateAlone",  \* the pick may name an account over the share while another is below it
    "SameRoom"    \* the move goes whether or not the target has more room
}

ASSUME Break \in Breaks
ASSUME Home \in Accounts /\ Cardinality(Accounts) >= 2
ASSUME Share \in 1..Full /\ Cap \in Nat \ {0}
ASSUME MaxResets \in Nat /\ MaxRestarts \in Nat

None == "none"

VARIABLES
    up, restarts,  \* the framework runs; restarts so far
    used,          \* account -> its weekly share level, 0..Full
    win,           \* account -> its weekly window, counted by resets
    on,            \* agent -> the account it runs on
    dialog,        \* agent -> a dialog is open on its screen
    pending,       \* agent -> the target the healer claimed for and has not handed on (memory)
    moving,        \* agent -> the target of its move under way, or None (the Mover's row)
    claims,        \* Acts' claimed states: <<agent, account, window>>
    left           \* ghost: the crossings <<agent, account, window>> a share move left

vars == <<up, restarts, used, win, on, dialog, pending, moving, claims, left>>

TypeOK ==
    /\ up \in BOOLEAN /\ restarts \in 0..MaxRestarts
    /\ used \in [Accounts -> 0..Full] /\ win \in [Accounts -> 0..MaxResets]
    /\ on \in [Agents -> Accounts] /\ dialog \in [Agents -> BOOLEAN]
    /\ pending \in [Agents -> Accounts \cup {None}]
    /\ moving \in [Agents -> Accounts \cup {None}]
    /\ claims \subseteq Agents \X Accounts \X (0..MaxResets)
    /\ left \subseteq Agents \X Accounts \X (0..MaxResets)

\* The share moves open: claimed and not handed on, or under way.
Open == {g \in Agents : pending[g] # None \/ moving[g] # None}

\* The Mover's pick among the other accounts: any below the share, by a rate left abstract;
\* with none below it, the most room, the lowest share.
Picked(src) ==
    LET others == Accounts \ {src}
        below == {a \in others : used[a] < Share}
    IN CASE Break = "RateAlone" -> {a \in others : used[a] < Full}
         [] Break # "RateAlone" /\ below # {} -> below
         [] OTHER -> {a \in others : \A b \in others : used[a] <= used[b]}

\* The healer moves only to an account below the share, which has more room than the source,
\* itself at or over the share.
Room(src, to) ==
    CASE Break = "AnyRoom" -> used[to] < used[src]
      [] Break = "SameRoom" -> TRUE
      [] OTHER -> used[to] < Share

Due(g) ==
    LET src == on[g] IN
    /\ up
    /\ pending[g] = None /\ moving[g] = None
    /\ ~dialog[g] \/ Break = "Dialog"
    /\ used[src] >= Share
    /\ <<g, src, win[src]>> \notin claims \/ Break = "Twice"
    /\ Cardinality(Open) < Cap \/ Break = "NoCap"
    /\ \E to \in Picked(src) : Room(src, to)

-----------------------------------------------------------------------------
Init ==
    /\ up = TRUE /\ restarts = 0
    /\ used = [a \in Accounts |-> 0] /\ win = [a \in Accounts |-> 0]
    /\ on = [g \in Agents |-> Home] /\ dialog = [g \in Agents |-> FALSE]
    /\ pending = [g \in Agents |-> None] /\ moving = [g \in Agents |-> None]
    /\ claims = {} /\ left = {}

-----------------------------------------------------------------------------
(* Usage, the screen and the framework *)

\* A share only rises within its window.
Rises(a) ==
    /\ used[a] < Full
    /\ used' = [used EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<up, restarts, win, on, dialog, pending, moving, claims, left>>

\* The weekly reset: the whole room again, and a new crossing.
Resets(a) ==
    /\ win[a] < MaxResets /\ used[a] > 0
    /\ used' = [used EXCEPT ![a] = 0] /\ win' = [win EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<up, restarts, on, dialog, pending, moving, claims, left>>

\* A dialog opens or closes on an agent's screen; none while it moves.
DialogFlips(g) ==
    /\ moving[g] = None
    /\ dialog' = [dialog EXCEPT ![g] = ~@]
    /\ UNCHANGED <<up, restarts, used, win, on, pending, moving, claims, left>>

\* A restart loses the healer's memory: a claim not handed on is never handed on, and its
\* state stays claimed, so the crossing moves no one again (Acts.interrupt).
Dies ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1
    /\ pending' = [g \in Agents |-> None]
    /\ UNCHANGED <<used, win, on, dialog, moving, claims, left>>

Starts ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<restarts, used, win, on, dialog, pending, moving, claims, left>>

-----------------------------------------------------------------------------
(* The healer's share step, and the Mover *)

\* The claim, in Acts, of this agent's crossing, to the picked account, read now.
Claim(g) ==
    LET src == on[g] IN
    /\ Due(g)
    /\ \E to \in Picked(src) :
        /\ Room(src, to)
        /\ pending' = [pending EXCEPT ![g] = to]
        /\ claims' = claims \cup {<<g, src, win[src]>>}
        /\ left' = left \cup {<<g, src, win[src]>>}
    /\ UNCHANGED <<up, restarts, used, win, on, dialog, moving>>

\* The claim handed to the Mover, which takes it as its move's act.
Hand(g) ==
    /\ up /\ pending[g] # None
    /\ moving' = [moving EXCEPT ![g] = pending[g]]
    /\ pending' = [pending EXCEPT ![g] = None]
    /\ UNCHANGED <<up, restarts, used, win, on, dialog, claims, left>>

\* The move ends: on the target, or, refused or failed, on the source. Either way its claim
\* stays, and the crossing moves the agent no more.
Ends(g) ==
    /\ moving[g] # None
    /\ \E there \in {moving[g], on[g]} : on' = [on EXCEPT ![g] = there]
    /\ moving' = [moving EXCEPT ![g] = None]
    /\ UNCHANGED <<up, restarts, used, win, dialog, pending, claims, left>>

Next ==
    \/ Dies \/ Starts
    \/ \E a \in Accounts : Rises(a) \/ Resets(a)
    \/ \E g \in Agents : DialogFlips(g) \/ Claim(g) \/ Hand(g) \/ Ends(g)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Starts)
    /\ \A g \in Agents : WF_vars(Claim(g)) /\ WF_vars(Hand(g)) /\ WF_vars(Ends(g))

-----------------------------------------------------------------------------
(* What must hold *)

\* The share move a step claims: agent g from its account to `to`.
Claims(g, to) == pending[g] = None /\ pending'[g] = to

\* An agent moves at most once from each crossing of an account.
OncePerCrossing ==
    [][\A g \in Agents : \A to \in Accounts :
         Claims(g, to) => <<g, on[g], win[on[g]]>> \notin left]_vars

\* No ping-pong: an agent never moves back into an account it left in that account's window.
NoPingPong ==
    [][\A g \in Agents : \A to \in Accounts :
         Claims(g, to) => <<g, to, win[to]>> \notin left]_vars

\* Each move goes to an account with more room than its source.
MoreRoom ==
    [][\A g \in Agents : \A to \in Accounts : Claims(g, to) => used[to] < used[on[g]]]_vars

\* Each move goes to an account below the share.
BelowShare ==
    [][\A g \in Agents : \A to \in Accounts : Claims(g, to) => used[to] < Share]_vars

\* The pick names no account the healer refuses while another account would do, so an agent
\* never stays on an account over the share because of the pick.
PickBelow ==
    \A src \in Accounts :
        (\E a \in Accounts \ {src} : used[a] < Share) => \A to \in Picked(src) : used[to] < Share

\* No agent is claimed for a move while a dialog is open on its screen.
NotInDialog ==
    [][\A g \in Agents : \A to \in Accounts : Claims(g, to) => ~dialog[g]]_vars

\* At most Cap share moves are open at once.
Capped == Cardinality(Open) <= Cap

\* The move starts on its own: an agent due for a move does not stay due.
MovesOnItsOwn == \A g \in Agents : Due(g) ~> ~Due(g)

=============================================================================
