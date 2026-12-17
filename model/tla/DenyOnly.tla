------------------------------ MODULE DenyOnly ------------------------------
(***************************************************************************)
(* A held classifier's denial that can only be denied is settled at once  *)
(* by the framework, with no prompt for the operator (F-665).             *)
(*                                                                         *)
(* `Intake` holds each `PermissionDenied` (F-490d). The operator may      *)
(* allow it with the call's exact rule, or deny it, and the agent's       *)
(* parent may deny it (F-567). A call is `DenyOnly` when every choice    *)
(* but a deny is refused by that choice's own check, from the call and   *)
(* from facts fixed before the hold. Then the prompt could only wait for *)
(* a deny or its deadline. The other choices are an allow and allow     *)
(* once (F-660). The allow is refused when `Refusals.Rule.verdict/1`    *)
(* refuses the call (`classifier_only`, `input_cut`, `no_narrow_rule`)  *)
(* or when the call's exact rule was in force and read back before the  *)
(* call was denied (`classifier_holds`, F-588). Allow once is refused   *)
(* when `Rule.once/1` refuses the call (`classifier_only`, `input_cut`) *)
(* or its session is a delegate's headless one. Here `DenyOnly` is a    *)
(* constant, as both verdicts are fixed for a hold.                     *)
(*                                                                         *)
(* `Refusals` reads each `intake` cue, and at its start, and settles each *)
(* `DenyOnly` hold through the operator's deny path: it claims the call's *)
(* key in `Acts` (actor `refusals`), answers the hold no retry, tells the *)
(* agent why, and then, when the agent has a parent, tells the parent     *)
(* once. A hold that ended between the claim and the answer frees the     *)
(* claim and nobody is told. `Prompts` never lists a `DenyOnly` hold, so  *)
(* neither the operator nor the parent is asked about it.                 *)
(*                                                                         *)
(* Rules: a `DenyOnly` hold is never listed and its parent is never asked *)
(* to answer it; the framework decides only `DenyOnly` holds, and only    *)
(* with a deny; one decision per call; the parent's message only after   *)
(* the deny was answered, at most once, and only when there is a parent;  *)
(* each `DenyOnly` hold leaves `held` without anyone acting on it.        *)
(*                                                                         *)
(* Models CodingAgentFramework.Refusals (its settle of a deny-only hold   *)
(* and `deny_only/3`), the listing of CodingAgentFramework.Prompts, the   *)
(* claim in CodingAgentFramework.Acts, and the `denied` hold of           *)
(* CodingAgentFramework.Intake. `BlockedCall.tla` models the operator's   *)
(* and the parent's decisions in full; here each is one step.             *)
(*                                                                         *)
(* Left abstract: the clock (a deadline may come at any step), the        *)
(* reason's text, the `Mailbox` notices (`Delivery.tla`), and the rule's  *)
(* write and read-back (`Allow.tla`).                                     *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_DenyOnly_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Calls,      \* the calls the classifier denied, each held once
    DenyOnly,   \* the calls no allow can let through
    HasParent,  \* the agent is a delegate with a parent; FALSE for a main
    Break       \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "Shown",              \* Prompts lists a deny-only hold
    "SettleAny",          \* the framework settles a hold an allow could answer
    "MessageBeforeAnswer",\* the parent is told at the claim, before the answer
    "NoSettle"            \* nothing settles a deny-only hold
}

ASSUME Break \in Breaks
ASSUME DenyOnly \subseteq Calls
ASSUME HasParent \in BOOLEAN

\* "none" before the denial; "held" while Intake waits; "answered" once a
\* decision's response went; "ended" at the deadline, a restart or the
\* session's end, with no decision.
HoldStates == {"none", "held", "answered", "ended"}
Claimers == {"none", "operator", "parent", "refusals"}

VARIABLES
    hold,       \* c -> its hold's state
    claim,      \* c -> who holds its key in Acts, "none" when free
    decisions,  \* c -> how many decisions answered its hold
    answer,     \* c -> the response Claude Code read: "none", "retry", "noretry"
    listed,     \* c -> some read of Prompts listed it open
    asked,      \* c -> the parent got Prompts' "waiting on denied" notice
    settling,   \* c -> the framework claimed it and has not answered yet
    told        \* c -> how many deny-only messages its parent got

vars == <<hold, claim, decisions, answer, listed, asked, settling, told>>

Init ==
    /\ hold = [c \in Calls |-> "none"]
    /\ claim = [c \in Calls |-> "none"]
    /\ decisions = [c \in Calls |-> 0]
    /\ answer = [c \in Calls |-> "none"]
    /\ listed = [c \in Calls |-> FALSE]
    /\ asked = [c \in Calls |-> FALSE]
    /\ settling = [c \in Calls |-> FALSE]
    /\ told = [c \in Calls |-> 0]

\* Claude Code posts the denial and Intake holds it.
Deny(c) ==
    /\ hold[c] = "none"
    /\ hold' = [hold EXCEPT ![c] = "held"]
    /\ UNCHANGED <<claim, decisions, answer, listed, asked, settling, told>>

\* Prompts' read: each held call it may show is open, and a delegate's
\* parent gets one notice of it.
Hidden(c) == c \in DenyOnly /\ Break # "Shown"

Read ==
    /\ \E c \in Calls : hold[c] = "held" /\ ~Hidden(c) /\ ~listed[c]
    /\ listed' = [c \in Calls |-> listed[c] \/ (hold[c] = "held" /\ ~Hidden(c))]
    /\ asked' = [c \in Calls |->
                   asked[c] \/ (HasParent /\ hold[c] = "held" /\ ~Hidden(c))]
    /\ UNCHANGED <<hold, claim, decisions, answer, settling, told>>

\* The operator decides a held call by its id: an allow only of a call an
\* allow can answer (its retry), a deny of any. Through the claim.
Operator(c) ==
    /\ hold[c] = "held"
    /\ claim[c] = "none"
    /\ \E a \in (IF c \in DenyOnly THEN {"noretry"} ELSE {"retry", "noretry"}) :
         /\ answer' = [answer EXCEPT ![c] = a]
    /\ claim' = [claim EXCEPT ![c] = "operator"]
    /\ hold' = [hold EXCEPT ![c] = "answered"]
    /\ decisions' = [decisions EXCEPT ![c] = @ + 1]
    /\ UNCHANGED <<listed, asked, settling, told>>

\* The parent denies a call its notice named (F-567).
Parent(c) ==
    /\ asked[c]
    /\ hold[c] = "held"
    /\ claim[c] = "none"
    /\ claim' = [claim EXCEPT ![c] = "parent"]
    /\ answer' = [answer EXCEPT ![c] = "noretry"]
    /\ hold' = [hold EXCEPT ![c] = "answered"]
    /\ decisions' = [decisions EXCEPT ![c] = @ + 1]
    /\ UNCHANGED <<listed, asked, settling, told>>

\* The framework's settle, first step: Refusals reads the held call on a
\* cue, finds it deny-only, and claims its key as `refusals`.
Settles(c) == IF Break = "SettleAny" THEN TRUE ELSE c \in DenyOnly

SettleClaim(c) ==
    /\ Break # "NoSettle"
    /\ hold[c] = "held"
    /\ Settles(c)
    /\ ~settling[c]
    /\ claim[c] = "none"
    /\ claim' = [claim EXCEPT ![c] = "refusals"]
    /\ settling' = [settling EXCEPT ![c] = TRUE]
    /\ told' = IF Break = "MessageBeforeAnswer" /\ HasParent
                 THEN [told EXCEPT ![c] = @ + 1] ELSE told
    /\ UNCHANGED <<hold, decisions, answer, listed, asked>>

\* Second step: the hold's answer, no retry, and then the parent's message.
\* A hold that ended before it frees the claim, and nobody is told.
SettleAnswer(c) ==
    /\ settling[c]
    /\ settling' = [settling EXCEPT ![c] = FALSE]
    /\ IF hold[c] = "held"
         THEN /\ hold' = [hold EXCEPT ![c] = "answered"]
              /\ answer' = [answer EXCEPT ![c] = "noretry"]
              /\ decisions' = [decisions EXCEPT ![c] = @ + 1]
              /\ told' = IF HasParent /\ Break # "MessageBeforeAnswer"
                           THEN [told EXCEPT ![c] = @ + 1] ELSE told
              /\ UNCHANGED claim
         ELSE /\ claim' = [claim EXCEPT ![c] = "none"]
              /\ UNCHANGED <<hold, answer, decisions, told>>
    /\ UNCHANGED <<listed, asked>>

\* The deadline, a restart of the framework or the session's end: the hold
\* ends with no decision, and the classifier's denial stands.
End(c) ==
    /\ hold[c] = "held"
    /\ hold' = [hold EXCEPT ![c] = "ended"]
    /\ UNCHANGED <<claim, decisions, answer, listed, asked, settling, told>>

Next ==
    \/ \E c \in Calls :
         Deny(c) \/ Operator(c) \/ Parent(c) \/ SettleClaim(c) \/ SettleAnswer(c)
           \/ End(c)
    \/ Read

\* Only the framework's settle is fair: nobody else need act on a deny-only
\* hold for it to leave `held`.
Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ \A c \in Calls : WF_vars(SettleClaim(c)) /\ WF_vars(SettleAnswer(c))

TypeOK ==
    /\ hold \in [Calls -> HoldStates]
    /\ claim \in [Calls -> Claimers]
    /\ decisions \in [Calls -> Nat]
    /\ answer \in [Calls -> {"none", "retry", "noretry"}]
    /\ listed \in [Calls -> BOOLEAN]
    /\ asked \in [Calls -> BOOLEAN]
    /\ settling \in [Calls -> BOOLEAN]
    /\ told \in [Calls -> Nat]

\* No read of the inbox shows a deny-only hold, and its parent is never
\* asked to answer it.
NeverListed == \A c \in DenyOnly : ~listed[c] /\ ~asked[c]

\* The framework decides only a deny-only call, and only with a deny.
SelfOnlyDenyOnly ==
    \A c \in Calls :
        claim[c] = "refusals" =>
            /\ c \in DenyOnly
            /\ answer[c] \in {"none", "noretry"}

\* One decision per call.
DecidedOnce == \A c \in Calls : decisions[c] <= 1

\* The parent's message comes only after the framework's deny was answered,
\* at most once, and only to a parent.
ToldAfterDeny ==
    \A c \in Calls :
        /\ told[c] <= 1
        /\ told[c] = 1 => (HasParent /\ claim[c] = "refusals" /\ answer[c] = "noretry")

\* Every deny-only hold leaves `held` with nobody's act but the framework's.
DenyOnlySettles == \A c \in DenyOnly : hold[c] = "held" ~> hold[c] # "held"

\* A deny-only hold the framework answered told a delegate's parent.
ParentTold ==
    \A c \in DenyOnly :
        (claim[c] = "refusals" /\ hold[c] = "answered")
            ~> (told[c] = 1 \/ ~HasParent)
=============================================================================
