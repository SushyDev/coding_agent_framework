------------------------------- MODULE Share --------------------------------
(***************************************************************************)
(* The move at a share of the weekly allowance (F-686; docs/design.md,    *)
(* "Moving it starts on its own when the account reaches 90 % of its      *)
(* weekly allowance"). The limit's healer reads each account's weekly     *)
(* share. When an account's share is at or over `share:` (0.9 by default) *)
(* it moves each agent on it to the account with the most room, through   *)
(* the Mover, before any limit holds the agent. A delegate moves on its   *)
(* own. A main session is asked about first (F-1089): one prompt per main *)
(* and crossing, and only its "move" starts the move, to the account the  *)
(* prompt named.                                                           *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Limits   its share step: for each agent on an account at or over the *)
(*            share, with no move under way and no dialog open, it claims *)
(*            the state `share_move:<agent>:<account>:<resets_at>` in Acts *)
(*            (the account's crossing: its weekly window), then hands the *)
(*            claim to the Mover. At most `share_cap:` such moves are open *)
(*            at once. For a main it opens the prompt (Offer), takes its  *)
(*            yes (Yes), and closes it once out of date (Outdated);        *)
(*   Sessions.Share  the prompt, on the main's row: one entry per account, *)
(*            `ask`, `yes`, `stay` or `done`, with the window it is for    *)
(*            and the account it offers. Sessions writes each answer;      *)
(*   Prompts  shows the entry of the account the main runs on, while it is *)
(*            `ask`, no limit holds the main and no move of it is under    *)
(*            way (Shown);                                                 *)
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
(* The healer's memory is lost at a restart; its claims, the prompts and  *)
(* the moves under way are rows and survive.                              *)
(*                                                                         *)
(* A limit that holds a main hides its share prompt, since the limit's own *)
(* prompt may offer a move too (OnePrompt); a yes not acted on yet is asked *)
(* again once the limit is over (Unsaid). The same prompt shows again then. *)
(* A yes whose account has no room any more moves nothing, and no other    *)
(* account is taken in its place (MovesAsSaid). A move a person asks for   *)
(* elsewhere (PersonMoves) is one step here.                              *)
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
    Mains,        \* the main sessions; the rest are delegates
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
    "SameRoom",   \* the move goes whether or not the target has more room
    "NoYes",      \* a main moves as a delegate does, with no answer (the design before F-1089)
    "StaleRoom",  \* a yes is taken without reading the target's room again
    "OtherTarget", \* a yes whose account has no room goes to another one
    "AskAgain",   \* "stay" is not kept, so the crossing is asked about again
    "TwoPrompts"  \* the share prompt shows while a limit holds the main
}

ASSUME Break \in Breaks
ASSUME Mains \subseteq Agents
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
    left,          \* ghost: the crossings <<agent, account, window>> a share move left
    row,           \* main -> account -> its prompt's entry on the main's row (Entry)
    limited,       \* main -> a usage limit holds it (Limit.tla's)
    said,          \* ghost: the yeses in force, <<main, account, window, target>>
    asked          \* ghost: the crossings a main was asked about

mainVars == <<row, limited, said, asked>>
vars == <<up, restarts, used, win, on, dialog, pending, moving, claims, left, mainVars>>

\* An entry: the prompt's step, the window it is for and the account it offers.
Entry == [step : {"none", "ask", "yes", "stay", "done"}, win : 0..MaxResets,
          to : Accounts \cup {None}]
NoEntry == [step |-> "none", win |-> 0, to |-> None]

TypeOK ==
    /\ up \in BOOLEAN /\ restarts \in 0..MaxRestarts
    /\ used \in [Accounts -> 0..Full] /\ win \in [Accounts -> 0..MaxResets]
    /\ on \in [Agents -> Accounts] /\ dialog \in [Agents -> BOOLEAN]
    /\ pending \in [Agents -> Accounts \cup {None}]
    /\ moving \in [Agents -> Accounts \cup {None}]
    /\ claims \subseteq Agents \X Accounts \X (0..MaxResets)
    /\ left \subseteq Agents \X Accounts \X (0..MaxResets)
    /\ row \in [Mains -> [Accounts -> Entry]] /\ limited \in [Mains -> BOOLEAN]
    /\ said \subseteq Mains \X Accounts \X (0..MaxResets) \X Accounts
    /\ asked \subseteq Mains \X Accounts \X (0..MaxResets)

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
    /\ g \notin Mains \/ (Break = "NoYes" /\ ~limited[g])
    /\ up
    /\ pending[g] = None /\ moving[g] = None
    /\ ~dialog[g] \/ Break = "Dialog"
    /\ used[src] >= Share
    /\ <<g, src, win[src]>> \notin claims \/ Break = "Twice"
    /\ Cardinality(Open) < Cap \/ Break = "NoCap"
    /\ \E to \in Picked(src) : Room(src, to)

\* The entry of the account main m runs on, and whether it is for that account's window now.
Own(m) == row[m][on[m]]
ForNow(m) == Own(m).step # "none" /\ Own(m).win = win[on[m]]

\* The share prompt a person sees of main m: read from its row alone.
Shown(m) ==
    /\ Own(m).step = "ask" /\ moving[m] = None
    /\ ~limited[m] \/ Break = "TwoPrompts"

\* Main m is to be asked about: its account at or over the share, and the pick has room.
DueAsk(m) ==
    LET src == on[m] IN
    /\ up /\ pending[m] = None /\ moving[m] = None /\ ~limited[m]
    /\ used[src] >= Share
    /\ <<m, src, win[src]>> \notin claims
    /\ ~ForNow(m) \/ (Break = "AskAgain" /\ Own(m).step = "stay")
    /\ \E to \in Picked(src) : Room(src, to)

\* A person said yes, for this window, and nothing holds the move.
DueYes(m) ==
    /\ up /\ pending[m] = None /\ moving[m] = None /\ ~limited[m] /\ ~dialog[m]
    /\ Own(m).step = "yes" /\ ForNow(m)
    /\ Cardinality(Open) < Cap

\* An entry a person still waits on whose window is over.
Late(m, a) == row[m][a].step \in {"ask", "yes"} /\ row[m][a].win # win[a]

-----------------------------------------------------------------------------
Init ==
    /\ up = TRUE /\ restarts = 0
    /\ used = [a \in Accounts |-> 0] /\ win = [a \in Accounts |-> 0]
    /\ on = [g \in Agents |-> Home] /\ dialog = [g \in Agents |-> FALSE]
    /\ pending = [g \in Agents |-> None] /\ moving = [g \in Agents |-> None]
    /\ claims = {} /\ left = {}
    /\ row = [m \in Mains |-> [a \in Accounts |-> NoEntry]]
    /\ limited = [m \in Mains |-> FALSE] /\ said = {} /\ asked = {}

-----------------------------------------------------------------------------
(* Usage, the screen and the framework *)

\* A share only rises within its window.
Rises(a) ==
    /\ used[a] < Full
    /\ used' = [used EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<up, restarts, win, on, dialog, pending, moving, claims, left, mainVars>>

\* The weekly reset: the whole room again, and a new crossing.
Resets(a) ==
    /\ win[a] < MaxResets /\ used[a] > 0
    /\ used' = [used EXCEPT ![a] = 0] /\ win' = [win EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<up, restarts, on, dialog, pending, moving, claims, left, mainVars>>

\* A dialog opens or closes on an agent's screen; none while it moves.
DialogFlips(g) ==
    /\ moving[g] = None
    /\ dialog' = [dialog EXCEPT ![g] = ~@]
    /\ UNCHANGED <<up, restarts, used, win, on, pending, moving, claims, left, mainVars>>

\* A restart loses the healer's memory: a claim not handed on is never handed on, and its
\* state stays claimed, so the crossing moves no one again (Acts.interrupt).
Dies ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1
    /\ pending' = [g \in Agents |-> None]
    /\ UNCHANGED <<used, win, on, dialog, moving, claims, left, mainVars>>

Starts ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<restarts, used, win, on, dialog, pending, moving, claims, left, mainVars>>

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
    /\ UNCHANGED <<up, restarts, used, win, on, dialog, moving, mainVars>>

\* The claim handed to the Mover, which takes it as its move's act.
Hand(g) ==
    /\ up /\ pending[g] # None
    /\ moving' = [moving EXCEPT ![g] = pending[g]]
    /\ pending' = [pending EXCEPT ![g] = None]
    /\ UNCHANGED <<up, restarts, used, win, on, dialog, claims, left, mainVars>>

\* The move ends: on the target, or, refused or failed, on the source. Either way its claim
\* stays, and the crossing moves the agent no more.
Ends(g) ==
    /\ moving[g] # None
    /\ \E there \in {moving[g], on[g]} : on' = [on EXCEPT ![g] = there]
    /\ moving' = [moving EXCEPT ![g] = None]
    /\ UNCHANGED <<up, restarts, used, win, dialog, pending, claims, left, mainVars>>

-----------------------------------------------------------------------------
(* A main's prompt (F-1089) *)

\* Every step below leaves the accounts, the screen and the framework as they are.
Same == UNCHANGED <<up, restarts, used, win, dialog, left>>
Write(m, a, e) == row' = [row EXCEPT ![m][a] = e]

\* The healer asks: the prompt names the account picked now.
Offer(m) ==
    LET src == on[m] IN
    /\ DueAsk(m)
    /\ \E to \in Picked(src) :
        /\ Room(src, to)
        /\ Write(m, src, [step |-> "ask", win |-> win[src], to |-> to])
    /\ asked' = asked \cup {<<m, src, win[src]>>}
    /\ Same /\ UNCHANGED <<on, pending, moving, claims, limited, said>>

\* A person answers the prompt shown, once: Sessions takes the answer on the row it reads.
AnswerMove(m) ==
    /\ up /\ Shown(m)
    /\ Write(m, on[m], [Own(m) EXCEPT !.step = "yes"])
    /\ said' = said \cup {<<m, on[m], Own(m).win, Own(m).to>>}
    /\ Same /\ UNCHANGED <<on, pending, moving, claims, limited, asked>>

AnswerStay(m) ==
    /\ up /\ Shown(m)
    /\ Write(m, on[m], [Own(m) EXCEPT !.step = "stay"])
    /\ Same /\ UNCHANGED <<on, pending, moving, claims, limited, said, asked>>

\* The healer takes the yes: the agreed account's room is read again. With room, the crossing is
\* claimed and handed to the Mover as a delegate's; with none, it is claimed and nothing moves.
Yes(m) ==
    LET src == on[m]
        to == Own(m).to
        ok == used[to] < Share \/ Break = "StaleRoom"
        others == {a \in Picked(src) : Room(src, a)}
        goes == IF ok THEN {to} ELSE IF Break = "OtherTarget" THEN others ELSE {}
    IN
    /\ DueYes(m)
    /\ Write(m, src, [Own(m) EXCEPT !.step = "done"])
    /\ claims' = claims \cup {<<m, src, win[src]>>}
    /\ IF goes = {}
       THEN UNCHANGED <<pending, left>>
       ELSE /\ \E a \in goes : pending' = [pending EXCEPT ![m] = a]
            /\ left' = left \cup {<<m, src, win[src]>>}
    /\ UNCHANGED <<up, restarts, used, win, on, dialog, moving, limited, said, asked>>

\* A limit took hold before the yes was acted on (the limit's prompt may ask now), or a person
\* moved the main meanwhile: the yes is no longer one. The share prompt shows again once the limit
\* is over, or the main is back in the same window.
Unsaid(m) ==
    /\ up
    /\ \E a \in Accounts :
        /\ row[m][a].step = "yes" /\ row[m][a].win = win[a] /\ (limited[m] \/ a # on[m])
        /\ Write(m, a, [row[m][a] EXCEPT !.step = "ask"])
        /\ said' = {y \in said : ~(y[1] = m /\ y[2] = a)}
    /\ Same /\ UNCHANGED <<on, pending, moving, claims, limited, asked>>

\* The window reset: the healer takes the prompt, or the yes, off the row.
Outdated(m) ==
    /\ up
    /\ \E a \in Accounts : Late(m, a) /\ Write(m, a, NoEntry)
    /\ Same /\ UNCHANGED <<on, pending, moving, claims, limited, said, asked>>

\* A usage limit takes hold of a main, or clears.
LimitFlips(m) ==
    /\ moving[m] = None
    /\ limited' = [limited EXCEPT ![m] = ~@]
    /\ Same /\ UNCHANGED <<on, pending, moving, claims, row, said, asked>>

\* A person moves the main by themselves, by the limit's prompt or by hand.
PersonMoves(m) ==
    /\ moving[m] = None /\ pending[m] = None
    /\ \E a \in Accounts \ {on[m]} : on' = [on EXCEPT ![m] = a]
    /\ limited' = [limited EXCEPT ![m] = FALSE]
    /\ Same /\ UNCHANGED <<pending, moving, claims, row, said, asked>>

MainStep(m) ==
    \/ Offer(m) \/ AnswerMove(m) \/ AnswerStay(m) \/ Yes(m) \/ Unsaid(m) \/ Outdated(m)
    \/ LimitFlips(m) \/ PersonMoves(m)

Next ==
    \/ Dies \/ Starts
    \/ \E m \in Mains : MainStep(m)
    \/ \E a \in Accounts : Rises(a) \/ Resets(a)
    \/ \E g \in Agents : DialogFlips(g) \/ Claim(g) \/ Hand(g) \/ Ends(g)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Starts)
    /\ \A g \in Agents : WF_vars(Claim(g)) /\ WF_vars(Hand(g)) /\ WF_vars(Ends(g))
    /\ \A m \in Mains :
         WF_vars(Offer(m)) /\ WF_vars(Yes(m)) /\ WF_vars(Unsaid(m)) /\ WF_vars(Outdated(m))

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

\* No main moves without a yes, in force, for this crossing and this account (F-1089).
MainsMoveOnYes ==
    [][\A m \in Mains : \A to \in Accounts :
         Claims(m, to) => \E y \in said : y[1] = m /\ y[2] = on[m] /\ y[3] = win[on[m]]]_vars

\* ... and it goes to the account the person agreed to.
MovesAsSaid ==
    [][\A m \in Mains : \A to \in Accounts :
         Claims(m, to) => <<m, on[m], win[on[m]], to>> \in said]_vars

\* One prompt per main and crossing: none opens for a crossing asked about before, a "stay"
\* and a restart included. A yes undone by a limit shows its own prompt again.
AskedOnce ==
    [][\A m \in Mains : \A a \in Accounts :
         (row'[m][a].step = "ask" /\ row[m][a].step \notin {"ask", "yes"})
            => <<m, a, win[a]>> \notin asked]_vars

\* A main a limit holds shows no share prompt beside the limit's.
OnePrompt == \A m \in Mains : ~(Shown(m) /\ limited[m])

\* Liveness: a main due is asked, a yes that nothing holds is taken, and an entry whose window is
\* over goes, so no prompt and no yes outlives its window.
MainAsked == \A m \in Mains : DueAsk(m) ~> ~DueAsk(m)
YesTaken == \A m \in Mains : DueYes(m) ~> ~DueYes(m)
LateGoes == \A m \in Mains : \A a \in Accounts : Late(m, a) ~> ~Late(m, a)

=============================================================================
