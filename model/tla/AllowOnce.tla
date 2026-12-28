------------------------------ MODULE AllowOnce ------------------------------
(***************************************************************************)
(* An allow once that actually runs the call (F-691), with no second      *)
(* question (F-994).                                                       *)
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
(* One call's input, `Allowed`, was allowed once at time 0. `Intake`      *)
(* keeps its grant until its deadline. Until delivery the deadline is a   *)
(* backstop, `DeliveryBound + Window`. `Refusals` arms the grant on the   *)
(* `mailbox` cue that shows the message delivered: the deadline becomes   *)
(* that time plus `Window`. It ends the grant (`Close`) once it was       *)
(* spent, once its deadline passed, once the message is given up, or at   *)
(* `DeliveryBound` with the message still not delivered. The end is the   *)
(* card's state: `ran` or `expired_unused`.                               *)
(*                                                                         *)
(* A call runs on the grant in two steps. Its `PreToolUse` finds the      *)
(* grant free and is answered `ask`, which binds the grant to that call   *)
(* (`Make`). Claude Code then draws a menu, which posts a                  *)
(* `PermissionRequest` (`Request`). `Intake` answers it `allow` and        *)
(* spends the grant in one step, so nobody sees the menu. A request need   *)
(* not name its call: 2.1.322 posts none with a `tool_use_id` (F-994's    *)
(* recording). So:                                                         *)
(*   - one with an id spends the grant only when it is the asked call's;  *)
(*   - one with no id spends it when its input is the asked call's.       *)
(* Any call may have a menu, asked by us or not, even one made before the *)
(* press, and any request may be posted twice. Two calls of one input may *)
(* be up at once: a request with no id of either takes the grant, and the *)
(* other call asks the person. What runs is the input the person allowed, *)
(* once.                                                                  *)
(*                                                                         *)
(* The app's rules answer each `PreToolUse` first (F-1001), and what they  *)
(* say of the call's input decides whether the grant may be bound:         *)
(*   - "plain" (pass, allow or ask) and "note", the same with a text for   *)
(*     the agent, leave the input: the grant is bound;                     *)
(*   - "wrap", the framework's own line around a heavy command, runs the   *)
(*     same command once it has its lease: the grant is bound, and from    *)
(*     then on it is looked for by the wrapped input, which the request    *)
(*     carries. That line names its call, so no two calls share one;       *)
(*   - "none", no answer by the hold's deadline or a crash of the rules, is  *)
(*     a pass, as it is with no grant: the grant is bound;                 *)
(*   - "correct", an input of the app's own, is not what the person        *)
(*     allowed: the grant stays free.                                      *)
(* A deny makes no request and leaves the grant, so it is left out.        *)
(*                                                                         *)
(* The call may be a subagent's (F-995). Then two agents get a word: the  *)
(* `retry` goes to the subagent, which waits in its call, and the message *)
(* to the session's main agent, which is asked to pass it on. So the      *)
(* subagent may repeat its call on the `retry`, on the relay, or on both, *)
(* and the main agent may make the call itself. The key holds the caller, *)
(* so the main agent's own call is one of another input here. A repeat on *)
(* the relay is one more call after the delivery. Once the grant is spent *)
(* it is not asked: the classifier checks it, as it did the first.        *)
(*                                                                         *)
(* Rules: a grant runs at most one call, only one of the allowed input,   *)
(* only after a call was asked, and nothing past its window; a call made  *)
(* once the grant was spent runs nothing on it, relayed or not; no input  *)
(* that the app corrected runs on it; a request                           *)
(* with an id takes no other call's grant; a matching call made within    *)
(* `Window` of the delivery is asked; the asked call's request in the     *)
(* window is allowed, so the person gets no second question; the card     *)
(* says `ran` only when a call ran and `expired_unused` only when none    *)
(* did and none can; and the card always ends in one of the two.          *)
(*                                                                         *)
(* Models the grant of CodingAgentFramework.Intake (`answer/4`'s           *)
(* `:retry_once`, `grant/3`, a request's spend), the framework's wrap as   *)
(* CodingAgentFramework.Runs tells it (`wraps?/3`), a request with no id as *)
(* CodingAgentFramework.Intake.Event reads it (`unnamed/1`), its wait in   *)
(* CodingAgentFramework.Refusals (`decide_held/6`'s `:allow_once`), and    *)
(* the `grant` of a closed `denied` prompt in                              *)
(* CodingAgentFramework.Prompts. `BlockedCall.tla` models the claim and    *)
(* the hold in full.                                                       *)
(*                                                                         *)
(* Left abstract: the message's text, how `Mailbox` delivers it           *)
(* (`Delivery.tla`), and a restart, which drops every grant (F-660's      *)
(* new-4). An input stands for the whole key: account, session, subagent, *)
(* tool and input. A request that spends no grant is left out: one with   *)
(* an id is a permission card (`Hold.tla`), and one with none is a        *)
(* problem row that nobody holds. Time moves in whole steps of `Tick`;    *)
(* `Refusals` acts on a cue or a timer before time moves on.              *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_AllowOnce_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Inputs,         \* the inputs the agent may call with
    Allowed,        \* the input of the call the operator allowed once
    Window,         \* steps a delivered grant may be spent in
    DeliveryBound,  \* steps the message may take to be delivered
    MaxRepeats,     \* how many calls the agent makes with each input, at most
    MaxPosts,       \* how many times one call's request is posted, at most
    Break           \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "AnyCall",     \* a grant is bound to, and runs, a call of another input
    "SpendTwice",  \* a spend leaves the grant as it was
    "NoExpiry",    \* a grant runs a call past its deadline
    "ArmAtPress",  \* the window starts at the press, not at delivery
    "NoClose",     \* nothing ends an unspent grant
    "DropNoId",    \* a request with no id spends nothing, as before F-994
    "Unasked",     \* a request spends a grant that no call was asked under
    "AskSpent",    \* a call made once the grant was spent is asked again
    "OtherId",     \* a request with an id spends another call's grant
    "NoteDrops",   \* an answer with a note binds no grant, as before F-1001
    "SilenceDrops", \* a call with no answer of the rules binds no grant, as before F-1001
    "CorrectSpends", \* a call whose input the app corrected is asked under the grant
    "KeepInput"    \* a wrapped call's grant is still looked for by the input it was denied with
}

ASSUME Break \in Breaks
ASSUME Allowed \in Inputs
ASSUME Window \in Nat \ {0} /\ DeliveryBound \in Nat \ {0}
ASSUME MaxRepeats \in Nat \ {0} /\ MaxPosts \in Nat \ {0}

None == -1
MaxTime == DeliveryBound + Window

\* A call: its input and its number, which stand for its `tool_use_id`.
Calls == Inputs \X (1..MaxRepeats)
NoCall == <<"none", 0>>

\* What the app's rules, and the framework after them, answer a `PreToolUse`.
Answers == {"plain", "note", "none", "wrap", "correct"}

\* The input a call's request carries: the call's own, the framework's line
\* around it, or the app's.
Carried(answer) == IF answer \in {"plain", "note", "none"} THEN "own" ELSE answer

VARIABLES
    now,         \* the clock
    msg,         \* the message: "queued", "delivered", "given_up"
    deliveredAt, \* when it was delivered, or None
    grant,       \* Intake's grant: "free", "asked", "spent", "dropped"
    bound,       \* the call the grant was asked for, or NoCall
    armed,       \* Refusals armed the grant at delivery
    deadline,    \* the grant's deadline: no call runs at or past it
    made,        \* input -> how many calls the agent made with it
    carries,     \* call -> the input its request carries: "own", "wrap" or "correct"
    posts,       \* call -> how many times its request was posted
    runs,        \* input -> how many requests the grant allowed
    spends,      \* each spend: its call, whether the post had an id, and the grant before
    ranAt,       \* when the grant last allowed a request, or None
    ranBy,       \* the deadline in force then, or None
    missed,      \* a matching call made in the delivered window was not asked
    again,       \* the asked call's request, in the window, was not allowed
    late,        \* the calls made once the grant was spent: a relay's second repeat
    card         \* the closed card's grant: "open", "ran", "expired_unused"

callVars == <<bound, made, carries, posts, runs, spends, ranAt, ranBy, missed, again, late>>

vars == <<now, msg, deliveredAt, grant, armed, deadline, card, callVars>>

\* The press at time 0: the hold answered `retry`, the grant stored, and the
\* message queued. Until delivery the deadline is the backstop. An identical
\* call may have been made before the press, its menu still up.
Init ==
    /\ now = 0
    /\ msg = "queued"
    /\ deliveredAt = None
    /\ grant = "free"
    /\ bound = NoCall
    /\ armed = FALSE
    /\ deadline = IF Break = "ArmAtPress" THEN Window ELSE DeliveryBound + Window
    /\ made \in {[x \in Inputs |-> IF x = Allowed THEN n ELSE 0] : n \in {0, 1}}
    /\ carries = [c \in Calls |-> "own"]
    /\ posts = [c \in Calls |-> 0]
    /\ runs = [x \in Inputs |-> 0]
    /\ spends = {}
    /\ ranAt = None
    /\ ranBy = None
    /\ missed = FALSE
    /\ again = FALSE
    /\ late = {}
    /\ card = "open"

\* Mailbox settles the message delivered: the agent read it, perhaps
\* mid-turn and late. Not fair: it may never come.
Deliver ==
    /\ msg = "queued"
    /\ msg' = "delivered"
    /\ deliveredAt' = now
    /\ UNCHANGED <<now, grant, armed, deadline, card, callVars>>

\* Mailbox gives the message up (the agent ended, or its bound passed).
GiveUp ==
    /\ msg = "queued"
    /\ msg' = "given_up"
    /\ UNCHANGED <<now, deliveredAt, grant, armed, deadline, card, callVars>>

\* Refusals reads the mailbox cue and arms the grant: its window starts now.
Arm ==
    /\ msg = "delivered"
    /\ ~armed
    /\ card = "open"
    /\ armed' = TRUE
    /\ deadline' = IF Break = "ArmAtPress" THEN deadline ELSE now + Window
    /\ UNCHANGED <<now, msg, deliveredAt, grant, card, callVars>>

Matches(x) == x = Allowed \/ Break = "AnyCall"
InTime == now < deadline \/ Break = "NoExpiry"

\* Whether an answer of the rules lets the grant be bound.
Takes(answer) ==
    \/ answer \in {"plain", "wrap"}
    \/ answer = "note" /\ Break # "NoteDrops"
    \/ answer = "none" /\ Break # "SilenceDrops"
    \/ answer = "correct" /\ Break = "CorrectSpends"

\* The agent makes a call with input `x`, and the rules answer it. Its
\* `PreToolUse` is answered `ask` and the grant bound to it when the input
\* matches, the answer leaves the grant a call to run, the grant is free and
\* its deadline has not come; else the classifier checks the call.
Make(x, answer) ==
    /\ made[x] < MaxRepeats
    /\ made' = [made EXCEPT ![x] = @ + 1]
    /\ carries' = [carries EXCEPT ![<<x, made[x] + 1>>] = Carried(answer)]
    /\ late' = IF grant = "spent" THEN late \cup {<<x, made[x] + 1>>} ELSE late
    /\ IF /\ grant = "free" \/ (Break = "AskSpent" /\ grant = "spent")
          /\ Matches(x)
          /\ Takes(answer)
          /\ InTime
         THEN /\ grant' = "asked"
              /\ bound' = <<x, made[x] + 1>>
              /\ UNCHANGED missed
         ELSE /\ missed' = (missed \/ (x = Allowed /\ grant = "free"
                                       /\ answer # "correct"
                                       /\ deliveredAt # None
                                       /\ now < deliveredAt + Window))
              /\ UNCHANGED <<grant, bound>>
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, card, posts, runs, spends,
                   ranAt, ranBy, again>>

\* Whether the request of call `c` carries the input the grant is looked for
\* by: the asked call's. A wrapped line names its call, so only that call has it.
SameInput(c) ==
    LET asked == IF bound = NoCall \/ Break = "KeepInput" THEN "own" ELSE carries[bound]
    IN  /\ Matches(c[1])
        /\ carries[c] = asked
        /\ asked # "own" => c = bound

\* Whether Intake allows the request of call `c`, posted with its id or not.
Allows(c, named) ==
    /\ grant = "asked" \/ (Break = "Unasked" /\ grant = "free")
    /\ InTime
    /\ SameInput(c)
    /\ IF named THEN c = bound \/ Break = "OtherId" ELSE Break # "DropNoId"

\* A menu of a call made posts its request, once or twice. The grant's allow
\* and its spend are one step of Intake. A request it does not allow changes
\* nothing here.
Request(c, named) ==
    /\ c[2] <= made[c[1]]
    /\ posts[c] < MaxPosts
    /\ posts' = [posts EXCEPT ![c] = @ + 1]
    /\ IF Allows(c, named)
         THEN /\ grant' = IF Break = "SpendTwice" THEN grant ELSE "spent"
              /\ runs' = [runs EXCEPT ![c[1]] = @ + 1]
              /\ spends' = spends \cup {[call |-> c, named |-> named, grant |-> grant]}
              /\ ranAt' = now
              /\ ranBy' = deadline
              /\ UNCHANGED again
         ELSE /\ again' = (again \/ (c = bound /\ grant = "asked" /\ now < deadline))
              /\ UNCHANGED <<grant, runs, spends, ranAt, ranBy>>
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, card, bound, made, carries,
                   missed, late>>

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
    /\ UNCHANGED <<now, msg, deliveredAt, armed, deadline, callVars>>

\* Time moves on once Refusals has nothing to do now.
Tick ==
    /\ now < MaxTime
    /\ ~ENABLED Arm
    /\ ~ENABLED Close
    /\ now' = now + 1
    /\ UNCHANGED <<msg, deliveredAt, grant, armed, deadline, card, callVars>>

Next ==
    \/ Deliver \/ GiveUp \/ Arm \/ Close \/ Tick
    \/ \E x \in Inputs, answer \in Answers :
         \* Another input takes no grant whatever the rules say, so one answer stands for all.
         /\ x = Allowed \/ answer = "plain"
         /\ Make(x, answer)
    \/ \E c \in Calls, named \in BOOLEAN : Request(c, named)

\* Refusals' steps and the clock are fair; the agent, its menus and Mailbox
\* are not.
Spec == Init /\ [][Next]_vars /\ WF_vars(Arm) /\ WF_vars(Close) /\ WF_vars(Tick)

TypeOK ==
    /\ now \in 0..MaxTime
    /\ msg \in {"queued", "delivered", "given_up"}
    /\ deliveredAt \in {None} \cup (0..MaxTime)
    /\ grant \in {"free", "asked", "spent", "dropped"}
    /\ bound \in Calls \cup {NoCall}
    /\ armed \in BOOLEAN
    /\ deadline \in Nat
    /\ made \in [Inputs -> 0..MaxRepeats]
    /\ carries \in [Calls -> {"own", "wrap", "correct"}]
    /\ posts \in [Calls -> 0..MaxPosts]
    /\ runs \in [Inputs -> Nat]
    /\ spends \subseteq [call: Calls, named: BOOLEAN, grant: {"free", "asked"}]
    /\ ranAt \in {None} \cup (0..MaxTime)
    /\ ranBy \in {None} \cup Nat
    /\ missed \in BOOLEAN
    /\ again \in BOOLEAN
    /\ late \subseteq Calls
    /\ card \in {"open", "ran", "expired_unused"}

Total == LET S[s \in SUBSET Inputs] ==
               IF s = {} THEN 0
               ELSE LET x == CHOOSE x \in s : TRUE IN runs[x] + S[s \ {x}]
         IN S[Inputs]

\* A grant runs at most one call, and only one of the allowed input.
RunsOne == Total <= 1
OnlyMatching == \A x \in Inputs : runs[x] > 0 => x = Allowed

\* What it runs is the call the person allowed, in the framework's line at
\* most: never an input that the app put in its place.
OnlyAsAllowed == \A s \in spends : carries[s.call] # "correct"

\* It runs one only after a call was asked under it, and a request that names
\* its call takes no other call's grant.
OnlyAsked == \A s \in spends : s.grant = "asked"
OwnId == \A s \in spends : s.named => s.call = bound

\* A spent grant is over: a call made after the spend, as a relay may bring,
\* runs nothing on it.
SpentIsOver == \A s \in spends : s.call \notin late

\* A grant never outlives its window: no call runs at or past the deadline
\* in force (before delivery the backstop, after it `Window` from the
\* arm), and an unspent grant is ended at its deadline before time moves on.
InWindow == ranAt # None => ranAt < ranBy
NotPast == grant \in {"free", "asked"} => now <= deadline

\* The window starts at delivery: a matching call made within `Window` of
\* the delivery, the grant still free, is asked.
WindowFromDelivery == ~missed

\* The asked call's request, in the window and the grant not yet spent, is
\* allowed: the person who allowed the call once is not asked again.
NoSecondQuestion == ~again

\* The card tells the truth.
CardTrue ==
    /\ card = "ran" => runs[Allowed] = 1
    /\ card = "expired_unused" => Total = 0 /\ grant = "dropped"

\* Liveness: an allowed call either runs or is marked expired_unused.
Ends == <>(card \in {"ran", "expired_unused"})
=============================================================================
