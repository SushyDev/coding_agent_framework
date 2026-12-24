------------------------------ MODULE LateCall ------------------------------
(***************************************************************************)
(* An MCP tool call whose client is gone does not act (F-853).             *)
(*                                                                         *)
(* A client sends a tool call. The call may wait before the server reads   *)
(* it: in the listening socket's backlog while the app restarts, or behind *)
(* other work. Then the server reads its body, writes its row `called`,    *)
(* checks that its client still waits, and acts. The client may give up   *)
(* at any of these steps (its timeout), and may then send the same call    *)
(* again: a repeat, which carries the same intent and is a new call.       *)
(*                                                                         *)
(* The check is the step just before the act. A call whose client gave up *)
(* before the check is refused and does nothing. A client that gives up   *)
(* after the check, before the act or while it runs, is not seen: the call *)
(* acts, and its client read "timed out". That is the one window left      *)
(* (`LateOnly`): a repeat then acts a second time, unless the act itself   *)
(* refuses a second one (a `key`, say).                                    *)
(*                                                                         *)
(* Models these parts of CodingAgentFramework:                             *)
(*   MCP.Plug    `call/2`: the body's read, and the check of the client   *)
(*               (proposed, F-853's build note);                           *)
(*   MCP         `answer/5`: the row's write `called`, the act, the       *)
(*               answer's write;                                           *)
(*   MCP.Table   the call's row: `called`, then `answered`, a refusal's   *)
(*               outcome too.                                              *)
(*                                                                         *)
(* Left abstract: how the check reads the client (the socket's state and  *)
(* the request's age, see the build note); what the act does; the answer's *)
(* bytes. The check reads the client's true state here: a check that       *)
(* reads a bound in place of it may refuse a client that still waits,      *)
(* which this spec does not cover.                                         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_LateCall_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Repeats, \* how many times the client sends the call again after it gave up
    Break    \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoCheck",    \* every call acts, as before F-853
    "EarlyCheck"  \* the check is made before the body is read, not just before the act
}

ASSUME Repeats \in Nat /\ Break \in Breaks

\* Call 1 is the first; each later one is a repeat of the one before.
Calls == 1..(Repeats + 1)

\* The server's steps of a call, in order. `refused` ends a call the check found gone.
Stages == {"unsent", "queued", "read", "checked", "acted", "answered", "refused"}

VARIABLES
    stage,  \* each call's step at the server
    client, \* each call's client: "unsent", "waiting", "gaveup" or "got" (it read the answer)
    gave,   \* ghost: the server's step of the call when its client gave up, "none" before
    early,  \* EarlyCheck only: the call passed its check before its body was read
    acts    \* how many calls acted: the intent's effects

vars == <<stage, client, gave, early, acts>>

TypeOK ==
    /\ stage \in [Calls -> Stages]
    /\ client \in [Calls -> {"unsent", "waiting", "gaveup", "got"}]
    /\ gave \in [Calls -> Stages \cup {"none"}]
    /\ early \in [Calls -> BOOLEAN]
    /\ acts \in 0..(Repeats + 1)

Init ==
    /\ stage = [c \in Calls |-> "unsent"]
    /\ client = [c \in Calls |-> "unsent"]
    /\ gave = [c \in Calls |-> "none"]
    /\ early = [c \in Calls |-> FALSE]
    /\ acts = 0

\* The client sends call `c`: the first, or a repeat once it gave up on the one before.
Send(c) ==
    /\ client[c] = "unsent"
    /\ IF c = 1 THEN TRUE ELSE client[c - 1] = "gaveup"
    /\ client' = [client EXCEPT ![c] = "waiting"]
    /\ stage' = [stage EXCEPT ![c] = "queued"]
    /\ UNCHANGED <<gave, early, acts>>

\* The client's timeout, at any step of the server's: it reads "timed out".
GiveUp(c) ==
    /\ client[c] = "waiting"
    /\ client' = [client EXCEPT ![c] = "gaveup"]
    /\ gave' = [gave EXCEPT ![c] = stage[c]]
    /\ UNCHANGED <<stage, early, acts>>

\* EarlyCheck: the client is checked while its call still waits to be read.
CheckEarly(c) ==
    /\ Break = "EarlyCheck"
    /\ stage[c] = "queued" /\ ~early[c]
    /\ IF client[c] = "waiting"
       THEN early' = [early EXCEPT ![c] = TRUE] /\ UNCHANGED stage
       ELSE stage' = [stage EXCEPT ![c] = "refused"] /\ UNCHANGED early
    /\ UNCHANGED <<client, gave, acts>>

\* The server reads the call's body and writes its row `called`. Either may wait.
Read(c) ==
    /\ stage[c] = "queued"
    /\ Break = "EarlyCheck" => early[c]
    /\ stage' = [stage EXCEPT ![c] = "read"]
    /\ UNCHANGED <<client, gave, early, acts>>

\* The design's check, the step just before the act: a call whose client is gone is refused,
\* and its row is written `answered` with that refusal.
Check(c) ==
    /\ stage[c] = "read"
    /\ stage' = [stage EXCEPT ![c] =
           CASE Break = "NoCheck" -> "checked"
             [] Break = "EarlyCheck" -> "checked"
             [] client[c] = "waiting" -> "checked"
             [] OTHER -> "refused"]
    /\ UNCHANGED <<client, gave, early, acts>>

Act(c) ==
    /\ stage[c] = "checked"
    /\ stage' = [stage EXCEPT ![c] = "acted"]
    /\ acts' = acts + 1
    /\ UNCHANGED <<client, gave, early>>

\* The answer's write: a client that still waits reads it; one that gave up reads nothing.
Answer(c) ==
    /\ stage[c] = "acted"
    /\ stage' = [stage EXCEPT ![c] = "answered"]
    /\ client' = [client EXCEPT ![c] = IF @ = "waiting" THEN "got" ELSE @]
    /\ UNCHANGED <<gave, early, acts>>

Server(c) == CheckEarly(c) \/ Read(c) \/ Check(c) \/ Act(c) \/ Answer(c)

Next == \E c \in Calls : Send(c) \/ GiveUp(c) \/ Server(c)

\* The server's steps are fair; a client's are not: it may never send, or never give up.
Spec == Init /\ [][Next]_vars /\ \A c \in Calls : WF_vars(Server(c))

-----------------------------------------------------------------------------

Acted(c) == stage[c] \in {"acted", "answered"}

\* A call acts only if its client was still waiting when the call reached its check: a client
\* that gave up while its call waited to be read, or between the read and the check, gets no act.
LateOnly == \A c \in Calls : Acted(c) => gave[c] \in {"none", "checked", "acted"}

\* What the check cannot cover, said as what it allows: a second act of one intent comes only
\* after a call whose client gave up past its check, so that the client could not know it acted.
TwiceOnlyAfterLate ==
    acts > 1 => \E c \in Calls : Acted(c) /\ gave[c] \in {"checked", "acted"}

\* A refused call's client had given up: the check refuses no client that still waits.
RefusedGone == \A c \in Calls : stage[c] = "refused" => client[c] = "gaveup"

\* Every call sent ends: answered, or refused.
Ends == \A c \in Calls : stage[c] # "unsent" ~> stage[c] \in {"answered", "refused"}

=============================================================================
