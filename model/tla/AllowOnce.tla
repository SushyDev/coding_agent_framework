------------------------------ MODULE AllowOnce ------------------------------
(***************************************************************************)
(* An allow once that actually runs the call (F-691).                     *)
(*                                                                         *)
(* The classifier's denial is held as a `PermissionDenied` hook, which     *)
(* Claude Code waits on inside the tool call. Its only answer is `retry`,  *)
(* one line that says the agent may retry; the denial stands (F-490's      *)
(* research). Agents are told not to retry a denial, so on its own an     *)
(* allow once's grant expired unspent. So the operator's allow once also  *)
(* sends the agent a message through `Mailbox` that names the call and    *)
(* says to repeat it now. The agent may be mid-turn and read it late, so  *)
(* the grant's window starts when the message is delivered (`Arm`), not   *)
(* at the press.                                                          *)
(*                                                                         *)
(* One call, `Allowed`, was allowed once at time 0. `Intake` keeps its     *)
(* grant and lets a matching call run while the grant is unspent and      *)
(* before its deadline (`Repeat`). Until delivery the deadline is a       *)
(* backstop, `DeliveryBound + Window`. `Refusals` arms the grant on the   *)
(* `mailbox` cue that shows the message delivered: the deadline becomes   *)
(* that time plus `Window`. It ends the grant (`Close`) once it was       *)
(* spent, once its deadline passed, once the message is given up, or at   *)
(* `DeliveryBound` with the message still not delivered. The end is the   *)
(* card's state: `ran` or `expired_unused`.                               *)
(*                                                                         *)
(* Rules: a grant runs at most one call, and only the allowed one; it     *)
(* runs nothing past its window; a matching call made within `Window` of  *)
(* the delivery runs; the card says `ran` only when the call ran and      *)
(* `expired_unused` only when it did not and no longer can; and the card  *)
(* always ends in one of the two.                                         *)
(*                                                                         *)
(* Models the grant of CodingAgentFramework.Intake (`answer/4`'s           *)
(* `:retry_once`, `grant/3`), its wait in CodingAgentFramework.Refusals    *)
(* (`decide_held/6`'s `:allow_once`), and the `grant` of a closed         *)
(* `denied` prompt in CodingAgentFramework.Prompts. `BlockedCall.tla`     *)
(* models the claim, the hold and the grant's ask and spend in full;      *)
(* here a repeat that runs is one step.                                   *)
(*                                                                         *)
(* Left abstract: the message's text, how `Mailbox` delivers it           *)
(* (`Delivery.tla`), and a restart, which drops every grant (F-660's      *)
(* new-4). Time moves in whole steps of `Tick`; `Refusals` acts on a cue  *)
(* or a timer before time moves on.                                       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_AllowOnce_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Calls,          \* the calls the agent may make
    Allowed,        \* the call the operator allowed once
    Window,         \* steps a delivered grant may be spent in
    DeliveryBound,  \* steps the message may take to be delivered
    MaxRepeats,     \* how many times the agent makes each call, at most
    Break           \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "AnyCall",     \* a grant runs a call that does not match
    "SpendTwice",  \* a spend leaves the grant free
    "NoExpiry",    \* a grant runs a call past its deadline
    "ArmAtPress",  \* the window starts at the press, not at delivery
    "NoClose"      \* nothing ends an unspent grant
}

ASSUME Break \in Breaks
ASSUME Allowed \in Calls
ASSUME Window \in Nat \ {0} /\ DeliveryBound \in Nat \ {0}
ASSUME MaxRepeats \in Nat \ {0}

None == -1
MaxTime == DeliveryBound + Window

VARIABLES
    now,         \* the clock
    msg,         \* the message: "queued", "delivered", "given_up"
    deliveredAt, \* when it was delivered, or None
    grant,       \* Intake's grant: "free", "spent", "dropped"
    armed,       \* Refusals armed the grant at delivery
    deadline,    \* the grant's deadline: no call runs at or past it
    runs,        \* c -> how many times the grant ran c
    ranAt,       \* when the grant ran a call, or None
    ranBy,       \* the deadline in force when it ran, or None
    made,        \* c -> how many times the agent made c
    missed,      \* a matching call made inside the delivered window was denied
    card         \* the closed card's grant: "open", "ran", "expired_unused"

vars == <<now, msg, deliveredAt, grant, armed, deadline, runs, ranAt, ranBy, made,
          missed, card>>

\* The press at time 0: the hold answered `retry`, the grant stored, and the
\* message queued. Until delivery the deadline is the backstop.
Init ==
    /\ now = 0
    /\ msg = "queued"
    /\ deliveredAt = None
    /\ grant = "free"
    /\ armed = FALSE
    /\ deadline = IF Break = "ArmAtPress" THEN Window ELSE DeliveryBound + Window
    /\ runs = [c \in Calls |-> 0]
    /\ ranAt = None
    /\ ranBy = None
    /\ made = [c \in Calls |-> 0]
    /\ missed = FALSE
    /\ card = "open"

\* Mailbox settles the message delivered: the agent read it, perhaps
\* mid-turn and late. Not fair: it may never come.
Deliver ==
    /\ msg = "queued"
    /\ msg' = "delivered"
    /\ deliveredAt' = now
    /\ UNCHANGED <<now, grant, armed, deadline, runs, ranAt, ranBy, made, missed, card>>

\* Mailbox gives the message up (the agent ended, or its bound passed).
GiveUp ==
    /\ msg = "queued"
    /\ msg' = "given_up"
    /\ UNCHANGED <<now, deliveredAt, grant, armed, deadline, runs, ranAt, ranBy, made,
                   missed, card>>

\* Refusals reads the mailbox cue and arms the grant: its window starts now.
Arm ==
    /\ msg = "delivered"
    /\ ~armed
    /\ card = "open"
    /\ armed' = TRUE
    /\ deadline' = IF Break = "ArmAtPress" THEN deadline ELSE now + Window
    /\ UNCHANGED <<now, msg, deliveredAt, grant, runs, ranAt, ranBy, made, missed, card>>

\* The agent makes call `c`. Intake runs it on the grant when it matches,
\* the grant is free and its deadline has not come; else the classifier
\* denies it again.
Matches(c) == c = Allowed \/ Break = "AnyCall"
InTime == now < deadline \/ Break = "NoExpiry"
Runs(c) == grant = "free" /\ Matches(c) /\ InTime

Repeat(c) ==
    /\ made[c] < MaxRepeats
    /\ made' = [made EXCEPT ![c] = @ + 1]
    /\ IF Runs(c)
         THEN /\ runs' = [runs EXCEPT ![c] = @ + 1]
              /\ ranAt' = now
              /\ ranBy' = deadline
              /\ grant' = IF Break = "SpendTwice" THEN "free" ELSE "spent"
              /\ UNCHANGED missed
         ELSE /\ missed' = (missed \/ (c = Allowed /\ deliveredAt # None
                                       /\ grant = "free"
                                       /\ now < deliveredAt + Window))
              /\ UNCHANGED <<runs, ranAt, ranBy, grant>>
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, card>>

\* Refusals ends the grant and writes the card's end: on Intake's cue once
\* it was spent, or at its timer once the deadline passed, the message was
\* given up, or the delivery bound passed undelivered.
Due ==
    \/ grant = "spent"
    \/ now >= deadline
    \/ msg = "given_up"
    \/ (msg = "queued" /\ now >= DeliveryBound)

Close ==
    /\ Break # "NoClose" \/ grant = "spent"
    /\ card = "open"
    /\ Due
    /\ IF grant = "spent"
         THEN /\ card' = "ran"
              /\ UNCHANGED grant
         ELSE /\ card' = "expired_unused"
              /\ grant' = "dropped"
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, runs, ranAt, ranBy, made, missed>>

\* Time moves on once Refusals has nothing to do now.
Tick ==
    /\ now < MaxTime
    /\ ~ENABLED Arm
    /\ ~ENABLED Close
    /\ now' = now + 1
    /\ UNCHANGED <<msg, deliveredAt, grant, armed, deadline, runs, ranAt, ranBy, made,
                   missed, card>>

Next ==
    \/ Deliver \/ GiveUp \/ Arm \/ Close \/ Tick
    \/ \E c \in Calls : Repeat(c)

\* Refusals' steps and the clock are fair; the agent and Mailbox are not.
Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ WF_vars(Arm) /\ WF_vars(Close) /\ WF_vars(Tick)

TypeOK ==
    /\ now \in 0..MaxTime
    /\ msg \in {"queued", "delivered", "given_up"}
    /\ deliveredAt \in {None} \cup (0..MaxTime)
    /\ grant \in {"free", "spent", "dropped"}
    /\ armed \in BOOLEAN
    /\ deadline \in Nat
    /\ runs \in [Calls -> Nat]
    /\ ranAt \in {None} \cup (0..MaxTime)
    /\ ranBy \in {None} \cup Nat
    /\ made \in [Calls -> 0..MaxRepeats]
    /\ missed \in BOOLEAN
    /\ card \in {"open", "ran", "expired_unused"}

Total == LET S[s \in SUBSET Calls] ==
               IF s = {} THEN 0
               ELSE LET c == CHOOSE x \in s : TRUE IN runs[c] + S[s \ {c}]
         IN S[Calls]

\* A grant runs at most one call, and only the allowed one.
RunsOne == Total <= 1
OnlyMatching == \A c \in Calls : runs[c] > 0 => c = Allowed

\* A grant never outlives its window: no call runs at or past the deadline
\* in force (before delivery the backstop, after it `Window` from the
\* arm), and a free grant is ended at its deadline before time moves on.
InWindow == ranAt # None => ranAt < ranBy
NotPast == grant = "free" => now <= deadline

\* The window starts at delivery: a matching call made within `Window` of
\* the delivery, the grant still free, runs.
WindowFromDelivery == ~missed

\* The card tells the truth.
CardTrue ==
    /\ card = "ran" => runs[Allowed] = 1
    /\ card = "expired_unused" => Total = 0 /\ grant = "dropped"

\* Liveness: an allowed call either runs or is marked expired_unused.
Ends == <>(card \in {"ran", "expired_unused"})
=============================================================================
