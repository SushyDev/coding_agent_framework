---------------------------- MODULE BlockedCall ----------------------------
(***************************************************************************)
(* The operator decides an agent's tool call that Claude Code blocked     *)
(* (F-490, `docs/research/F-490.md`). A blocked call is one of two kinds: *)
(*                                                                         *)
(* - a permission prompt (`PermCalls`): a held `PermissionRequest`, or a  *)
(*   headless delegate's held `can_use_tool` request. Its dialog shows on *)
(*   the pane while it waits, and a person there may answer it first;     *)
(* - a classifier's denial (`DeniedCalls`): a held `PermissionDenied`.    *)
(*   Claude Code 2.1.322 awaits the hook inside the call, and its only    *)
(*   answer is `retry`. No hook answer lets the call through the          *)
(*   classifier, so an approval is a rule written into the settings file *)
(*   the session watches, read back by its `ConfigChange`, then `retry`.  *)
(*   The rule is in a form the session's check matches before the        *)
(*   classifier: `Edit(//<path>)` for a file-writing call, since 2.1.322  *)
(*   matches no `Write(...)` rule (F-588). So the retry runs, unless the  *)
(*   classifier holds the call whatever the rules say (`Holds`: whether  *)
(*   it does is not known before the retry). Then the retry is denied   *)
(*   and held again, and the operator's press on it writes nothing and  *)
(*   answers `classifier_holds`; a deny still decides it. A press on a  *)
(*   retry denied before the session read the rule back answers         *)
(*   `already`, and the hold `retry`.                                    *)
(*                                                                         *)
(* A decision is one of: approve once, approve with a rule the operator   *)
(* picks, or deny with a reason. Each claims the call's key in `Acts`     *)
(* (`allow:refusal:<account>:<session>:<tool_use_id>`) before it acts,    *)
(* the same key a later allow of the call's refusal row (F-385) claims,   *)
(* so a blocked call is decided at most once across its hold and its row. *)
(* A once rule runs once: the framework's `PreToolUse` hook claims the    *)
(* rule's one-use token for the first matching call, and denies every     *)
(* later identical call ("approved once; it already ran") as long as the  *)
(* rule is in the file; it leaves when the framework reads that its call  *)
(* ran or that the agent's turn ended. The token and that removal are     *)
(* F-490e's: before it, an approval of a denial writes a rule that stays  *)
(* (F-490d). Each hold has a deadline.                                    *)
(*                                                                         *)
(* An approval of a denial waits for its read-back at most               *)
(* `ReadBackBound` steps (F-500). At that bound, with no read-back, it   *)
(* answers its hold no retry at once: the denial stands, the rule stays  *)
(* written, and the operator reads the outcome as unknown. A session     *)
(* that never posts `ConfigChange` (one started before its hooks named   *)
(* it) so no longer keeps the call open, its decision refused, until    *)
(* the hold's deadline.                                                   *)
(*                                                                         *)
(* Two choices are constants, since the operator has not made them:      *)
(* `TimeoutAction` is what a permission hold answers at its deadline:     *)
(* "deny" (a deny with a reason; the dialog closes) or "leave" (an empty  *)
(* body; the dialog stays for a person). A denial's hold answers no      *)
(* retry at its deadline either way: the classifier's denial stands, and *)
(* its row may still be allowed later. `ParentMayAnswer` says whether the *)
(* agent's parent may answer a permission hold through the agents'       *)
(* `answer` tool, as today; when FALSE only the operator, through the     *)
(* app, decides.                                                          *)
(*                                                                         *)
(* A parent that may answer may deny its delegate's held denial (F-567):  *)
(* a deny never widens what the agent may do, and the hook returns at    *)
(* once with the denial standing. Only the operator approves a denial,   *)
(* so no agent's allow launders a permission (F-382). The parent's       *)
(* notice of a prompt (`Offered`) names exactly the choices its `answer` *)
(* takes, under the id its answer looks up. An answer it does not take   *)
(* is refused with its reason: `operator_only` (a choice the parent may  *)
(* not make), `claimed` (another decision has the call's key) or         *)
(* `settled` (the hold ended or its deadline passed).                    *)
(*                                                                         *)
(* Rules: one response per hold; one decision per blocked call; a         *)
(* decision only from a rightful decider, never past the deadline; the   *)
(* deadline answers as `TimeoutAction` says; `retry` only after the       *)
(* session read the rule back; a rule only from a decision; a once rule  *)
(* gone once its run or the turn's end is read; a retry under its rule   *)
(* denied again only when the classifier holds it, and a press on it     *)
(* says `classifier_holds` only then.                                    *)
(*                                                                         *)
(* Models the holds of CodingAgentFramework.Intake (`permission`, and the *)
(* `denied` kind F-490d adds) and CodingAgentFramework.Stream's held      *)
(* request, their answers through CodingAgentFramework.Prompts and the    *)
(* agents' `answer` tool of CodingAgentFramework.MCP, the claim in        *)
(* CodingAgentFramework.Acts, the rules' writer                           *)
(* CodingAgentFramework.Refusals with Refusals.Rule, and the parent's     *)
(* `answer` through                                                       *)
(* CodingAgentFramework.Delegates and its notice from                     *)
(* CodingAgentFramework.Prompts (F-567). `Allow.tla` models the rules'   *)
(* write and read-back in full; here a write is one step and the         *)
(* read-back a post after it.                                             *)
(*                                                                         *)
(* Left abstract: the rule's text; the reason a deny carries and the      *)
(* `Mailbox` notice that carries a denial's reason (`Delivery.tla`); the  *)
(* removal's own read-back (`Allow.tla`); an operator's rule kept for     *)
(* later calls and its removal by hand. A restart of the framework or the *)
(* session's end ends every open hold with no response (`Hold.tla`);     *)
(* claims and rules outlive it.                                           *)
(*                                                                         *)
(* Allow once (F-660, from F-659's measurement on 2.1.322): the operator *)
(* lets a held denial's call through once with no rule. `AllowOnce`     *)
(* claims the call's key, stores a one-use grant for the session, tool  *)
(* and whole input, and answers the hold `retry`. The retried call's    *)
(* `PreToolUse` is answered `ask` while the grant is free (`GrantAsk`), *)
(* which binds the grant to that call; its `PermissionRequest` is then  *)
(* answered `allow` and spends the grant (`GrantSpend`). An identical   *)
(* call after that finds no grant and meets the classifier again        *)
(* (`GrantMiss`). A grant not spent within `GrantBound` steps is        *)
(* dropped (`GrantExpire`), and a restart drops every grant, since      *)
(* `Intake` keeps them in memory.                                       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_BlockedCall_<value>.cfg that TLC must fail.                 *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    PermCalls,        \* blocked calls that are permission prompts
    DeniedCalls,      \* blocked calls the classifier denied
    Holds,            \* denied calls the classifier may hold whatever the rules say
    TimeoutAction,    \* "deny" or "leave": a permission hold at its deadline
    ParentMayAnswer,  \* the agent's parent may answer a permission hold
    Bound,            \* steps of the clock a hold waits for a decision
    ReadBackBound,    \* steps an approval of a denial waits for its read-back
    MaxTime,          \* the clock stops here, to keep the state space finite
    GrantBound,       \* steps an allow once's grant waits to be spent
    Break             \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "ParentAnswers",  \* the parent's answer is taken though it may not answer
    "NoClaim",        \* a decision does not claim the call's key
    "LateAnswer",     \* an answer is taken after the hold's deadline
    "RetryOnWrite",   \* retry once the rule is written, not read back
    "OnceKept",       \* a once rule stays after its run or the turn's end
    "NoToken",        \* a once rule lets every matching call through
    "TimeoutPasses",  \* a permission hold's deadline answers nothing though
                      \* TimeoutAction is "deny"
    "NoGiveUp",       \* an approval with no read-back leaves its hold open
                      \* until the hold's deadline
    "ParentAllowsDenied", \* the parent's approval of a denial is taken
    "IdMismatch",     \* the parent's answer looks a denial up among the
                      \* permission holds, by an id its notice did not name
    "ParentToldToAnswer", \* the parent's notice of a denial offers an allow
    "WriteForm",      \* the rule is in a form the call's check does not match
    "OnceRule",       \* allow once also writes the call's rule
    "SpendTwice",     \* a grant asked for one call answers the next as well
    "NoExpiry"        \* an unspent grant is kept past its bound
}

ASSUME Break \in Breaks
ASSUME TimeoutAction \in {"deny", "leave"}
ASSUME ParentMayAnswer \in BOOLEAN
ASSUME ReadBackBound \in Nat \ {0}
ASSUME GrantBound \in Nat \ {0}
ASSUME PermCalls \cap DeniedCalls = {}
ASSUME Holds \subseteq DeniedCalls

Calls == PermCalls \cup DeniedCalls
None == -1

Actors == {"operator", "parent", "framework", "person"}

\* Who may decide: the operator through the app, the framework only at a
\* deadline, a person on the pane, and the parent only when it may.
Rightful == {"operator", "framework", "person"}
            \cup (IF ParentMayAnswer THEN {"parent"} ELSE {})

\* "none" before Claude Code blocks the call; "held" while it waits;
\* "deciding" while a denial's rule waits for its read-back; "answered";
\* "expired" at the deadline; "withdrawn" once a person answered the dialog;
\* "lost" when the holder died.
HoldStates == {"none", "held", "deciding", "answered", "expired", "withdrawn", "lost"}
Answers == {"none", "allow", "deny", "retry", "noretry", "leave"}
Choices == {"once", "rule", "deny"}
Whys == {"operator_only", "claimed", "settled", "not_held"}
NoRefusal == [c |-> "none", choice |-> "none", why |-> "none", at |-> None]

\* The choices the parent's `answer` takes for a call: none unless it may
\* answer, and of a denial only a deny.
ParentMay(c) ==
    IF ~ParentMayAnswer THEN {}
    ELSE IF c \in DeniedCalls /\ Break # "ParentAllowsDenied" THEN {"deny"}
    ELSE Choices

\* The choices the parent's notice of the call's prompt names.
Offered(c) ==
    IF Break = "ParentToldToAnswer" /\ ParentMayAnswer /\ c \in DeniedCalls
      THEN Choices
      ELSE ParentMay(c)

VARIABLES
    now,        \* the clock; every step but a refusal moves it
    alive,      \* the session runs
    turnOver,   \* the agent's turn ended
    endRead,    \* the framework read the turn's end
    hold,       \* c -> its hold's state
    heldAt,     \* c -> when it was held, None before
    decidedAt,  \* c -> when a decider answered it, None before
    answer,     \* c -> the response Claude Code read for it
    responses,  \* c -> how many responses went to its hold
    dialog,     \* c -> its dialog shows on the pane
    claim,      \* c -> who claimed its key, "none" before
    decisions,  \* c -> how many decisions it got
    deciders,   \* c -> who decided it
    mode,       \* c -> its rule: "none", "once" or "kept"
    file,       \* the rules the watched settings file holds
    applied,    \* the rules the session applies, as it last read the file
    ever,       \* c -> the session has applied a file that held c
    posts,      \* the times of the ConfigChange posts the framework received
    writtenAt,  \* c -> when its rule was written, None before
    runs,       \* c -> how many times its call ran through its rule
    token,      \* c -> a once rule's one-use token: "none", "free" or "used"
    seen,       \* c -> the framework read that it ran
    refused,    \* the parent's answer the last step refused, or NoRefusal
    held,       \* the calls of Holds the classifier holds in this behavior
    again,      \* c -> its retry's hold: "none", "held", "retry", "denied", "lost"
    againAt,    \* c -> when its retry was denied again, None before
    said,       \* the answers of presses on a retry denied again: [c, answer]
    grant,      \* c -> its allow once's grant: "none", "free", "asked", "spent", "gone"
    grantAt,    \* c -> when the grant was stored, None before
    tries,      \* c -> the calls made again under its grant's retry
    asking,     \* c -> the calls answered `ask` whose PermissionRequest has not come
    onceRuns,   \* c -> the calls a grant let through
    onceAt      \* c -> when a grant last let a call through, None before

vars == <<now, alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
          responses, dialog, claim, decisions, deciders, mode, file, applied,
          ever, posts, writtenAt, runs, token, seen, refused, held, again,
          againAt, said, grant, grantAt, tries, asking, onceRuns, onceAt>>

\* The variables F-660 adds, unchanged by the steps that came before it.
f660 == <<grant, grantAt, tries, asking, onceRuns, onceAt>>

\* The variables F-588 adds, and F-660's, unchanged by the steps that came
\* before them.
f588 == <<held, again, againAt, said, f660>>

-----------------------------------------------------------------------------

Init ==
    /\ now = 0
    /\ alive = TRUE
    /\ turnOver = FALSE
    /\ endRead = FALSE
    /\ hold = [c \in Calls |-> "none"]
    /\ heldAt = [c \in Calls |-> None]
    /\ decidedAt = [c \in Calls |-> None]
    /\ answer = [c \in Calls |-> "none"]
    /\ responses = [c \in Calls |-> 0]
    /\ dialog = [c \in Calls |-> FALSE]
    /\ claim = [c \in Calls |-> "none"]
    /\ decisions = [c \in Calls |-> 0]
    /\ deciders = [c \in Calls |-> {}]
    /\ mode = [c \in Calls |-> "none"]
    /\ file = {}
    /\ applied = {}
    /\ ever = [c \in Calls |-> FALSE]
    /\ posts = {}
    /\ writtenAt = [c \in Calls |-> None]
    /\ runs = [c \in Calls |-> 0]
    /\ token = [c \in Calls |-> "none"]
    /\ seen = [c \in Calls |-> FALSE]
    /\ refused = NoRefusal
    /\ held \in SUBSET Holds
    /\ again = [c \in Calls |-> "none"]
    /\ againAt = [c \in Calls |-> None]
    /\ said = {}
    /\ grant = [c \in Calls |-> "none"]
    /\ grantAt = [c \in Calls |-> None]
    /\ tries = [c \in Calls |-> 0]
    /\ asking = [c \in Calls |-> 0]
    /\ onceRuns = [c \in Calls |-> 0]
    /\ onceAt = [c \in Calls |-> None]

Tick == now' = now + 1

Open(c) == hold[c] \in {"held", "deciding"}

\* Claude Code blocks the call and the framework holds it. A permission
\* prompt's dialog shows on the pane.
Block(c) ==
    /\ alive /\ ~turnOver
    /\ hold[c] = "none"
    /\ hold' = [hold EXCEPT ![c] = "held"]
    /\ heldAt' = [heldAt EXCEPT ![c] = now]
    /\ dialog' = [dialog EXCEPT ![c] = c \in PermCalls]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, decidedAt, answer, responses, claim,
                   decisions, deciders, mode, file, applied, ever, posts,
                   writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

\* A decider's answer: the operator's through the app, or the parent's
\* through the agents' `answer` tool, which takes only a choice the parent
\* may make (`ParentMay`). It claims the call's key, then answers the hold. A permission
\* prompt answers allow or deny at once, and a rule is written beside an
\* allow. A denial's deny answers no retry; its approval writes the rule and
\* waits for the read-back.
Decide(c, actor, choice) ==
    /\ alive
    /\ \/ actor = "operator"
       \/ actor = "parent" /\ choice \in ParentMay(c)
          /\ (Break # "IdMismatch" \/ c \in PermCalls)
       \/ actor = "parent" /\ c \in PermCalls /\ Break = "ParentAnswers"
    /\ \/ hold[c] = "held" /\ now < heldAt[c] + Bound
       \/ Break = "LateAnswer" /\ hold[c] = "expired"
    /\ claim[c] = "none" \/ Break = "NoClaim"
    /\ claim' = [claim EXCEPT ![c] = actor]
    /\ decisions' = [decisions EXCEPT ![c] = @ + 1]
    /\ deciders' = [deciders EXCEPT ![c] = @ \cup {actor}]
    /\ decidedAt' = [decidedAt EXCEPT ![c] = now]
    /\ IF c \in PermCalls \/ choice = "deny"
         THEN /\ hold' = [hold EXCEPT ![c] = "answered"]
              /\ answer' = [answer EXCEPT ![c] =
                   IF choice = "deny"
                     THEN IF c \in PermCalls THEN "deny" ELSE "noretry"
                     ELSE "allow"]
              /\ responses' = [responses EXCEPT ![c] = @ + 1]
              /\ dialog' = [dialog EXCEPT ![c] = FALSE]
         ELSE /\ hold' = [hold EXCEPT ![c] = "deciding"]
              /\ UNCHANGED <<answer, responses, dialog>>
    /\ IF choice = "rule" \/ (choice = "once" /\ c \in DeniedCalls)
         THEN /\ mode' = [mode EXCEPT ![c] = IF choice = "rule" THEN "kept" ELSE "once"]
              /\ file' = file \cup {c}
              /\ writtenAt' = [writtenAt EXCEPT ![c] = now]
              /\ token' = [token EXCEPT ![c] = IF choice = "once" THEN "free" ELSE @]
         ELSE UNCHANGED <<mode, file, writtenAt, token>>
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, heldAt, applied, ever, posts, runs, seen>>
    /\ UNCHANGED f588

\* A post that reads the rule back: from this session, after the write.
ReadBack(c) == \E p \in posts : p > writtenAt[c]

\* The session's check of the call matches its rule as written.
Matches == Break # "WriteForm"

\* A denial's approval answers retry once its rule is read back.
Retry(c) ==
    /\ alive
    /\ c \in DeniedCalls
    /\ hold[c] = "deciding"
    /\ ReadBack(c) \/ Break = "RetryOnWrite"
    /\ hold' = [hold EXCEPT ![c] = "answered"]
    /\ answer' = [answer EXCEPT ![c] = "retry"]
    /\ responses' = [responses EXCEPT ![c] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, heldAt, decidedAt, dialog, claim,
                   decisions, deciders, mode, file, applied, ever, posts,
                   writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

\* The read-back bound passed with no read-back (F-500): the approval
\* answers its hold no retry at once. The call stays decided under its
\* claim, so neither a second decision nor a later allow of its row is
\* taken, and the rule stays in the file.
GiveUp(c) ==
    /\ c \in DeniedCalls
    /\ Break # "NoGiveUp"
    /\ hold[c] = "deciding"
    /\ now >= decidedAt[c] + ReadBackBound
    /\ hold' = [hold EXCEPT ![c] = "answered"]
    /\ answer' = [answer EXCEPT ![c] = "noretry"]
    /\ responses' = [responses EXCEPT ![c] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, heldAt, decidedAt, dialog, claim,
                   decisions, deciders, mode, file, applied, ever, posts,
                   writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

\* An approval whose read-back bound has passed: its timer fires before any
\* other step of the framework, so only its own answer (a retry on a
\* read-back already posted, or the give-up), a restart or the session's
\* end may come first.
Overdue ==
    /\ Break # "NoGiveUp"
    /\ \E c \in DeniedCalls :
          hold[c] = "deciding" /\ now >= decidedAt[c] + ReadBackBound

\* The deadline. A permission hold answers as TimeoutAction says: a deny,
\* the framework's decision under the call's key, which closes the dialog;
\* or an empty body, which leaves it. A denial's hold answers no retry, and
\* is no decision: the classifier's denial stands, unclaimed.
Timeout(c) ==
    /\ Open(c)
    /\ now >= heldAt[c] + Bound
    /\ hold' = [hold EXCEPT ![c] = "expired"]
    /\ responses' = [responses EXCEPT ![c] = @ + 1]
    /\ IF c \in PermCalls /\ TimeoutAction = "deny" /\ Break # "TimeoutPasses"
         THEN /\ answer' = [answer EXCEPT ![c] = "deny"]
              /\ dialog' = [dialog EXCEPT ![c] = FALSE]
              /\ claim' = [claim EXCEPT ![c] = IF @ = "none" THEN "framework" ELSE @]
              /\ decisions' = [decisions EXCEPT ![c] = @ + 1]
              /\ deciders' = [deciders EXCEPT ![c] = @ \cup {"framework"}]
         ELSE /\ answer' = [answer EXCEPT ![c] =
                   IF c \in PermCalls THEN "leave" ELSE "noretry"]
              /\ UNCHANGED <<dialog, claim, decisions, deciders>>
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, heldAt, decidedAt, mode, file, applied,
                   ever, posts, writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

\* A person answers the dialog on the pane. The hold, if still open, is
\* withdrawn, and the framework's later answer is refused.
ScreenAnswer(c) ==
    /\ alive
    /\ dialog[c]
    /\ dialog' = [dialog EXCEPT ![c] = FALSE]
    /\ decisions' = [decisions EXCEPT ![c] = @ + 1]
    /\ deciders' = [deciders EXCEPT ![c] = @ \cup {"person"}]
    /\ hold' = [hold EXCEPT ![c] = IF @ = "held" THEN "withdrawn" ELSE @]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, heldAt, decidedAt, answer, responses,
                   claim, mode, file, applied, ever, posts, writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

\* The parent's answer of an open prompt that is not taken: it answers a
\* refusal with its reason and changes nothing else, in `Refusals`' order:
\* a choice the parent may not make is `operator_only`; a hold that ended
\* is `settled`; an open call another decision claimed is `claimed`; and a
\* hold past its deadline is `settled`. Under
\* IdMismatch a denial is looked up among the permission holds, and the
\* answer is `not_held` though the hold is open. It is the one step that
\* leaves the clock: it moves no other part, and a tick would only repeat
\* every later state at a later time.
ParentRefuse(c, choice) ==
    /\ hold[c] # "none"
    /\ LET onTime == hold[c] = "held" /\ now < heldAt[c] + Bound
           why == IF Break = "IdMismatch" /\ c \in DeniedCalls THEN "not_held"
                  ELSE IF choice \notin ParentMay(c) THEN "operator_only"
                  ELSE IF ~Open(c) THEN "settled"
                  ELSE IF claim[c] # "none" THEN "claimed"
                  ELSE IF ~onTime THEN "settled"
                  ELSE "taken"
       IN /\ why # "taken"
          /\ refused' = [c |-> c, choice |-> choice, why |-> why, at |-> now]
    /\ UNCHANGED <<now, alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

\* The operator's later allow of the denial's refusal row (F-385): a rule
\* kept, under the same key, so refused once the call was decided.
LaterAllow(c) ==
    /\ alive
    /\ c \in DeniedCalls
    /\ hold[c] \in {"answered", "expired", "lost"}
    /\ claim[c] = "none" \/ Break = "NoClaim"
    /\ claim' = [claim EXCEPT ![c] = "operator"]
    /\ decisions' = [decisions EXCEPT ![c] = @ + 1]
    /\ deciders' = [deciders EXCEPT ![c] = @ \cup {"operator"}]
    /\ mode' = [mode EXCEPT ![c] = "kept"]
    /\ file' = file \cup {c}
    /\ writtenAt' = [writtenAt EXCEPT ![c] = now]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, applied, ever, posts, runs, token, seen>>
    /\ UNCHANGED f588

\* Claude Code's watcher applies the file and posts ConfigChange, which may
\* never reach the framework.
Detect ==
    /\ alive
    /\ file # applied
    /\ applied' = file
    /\ ever' = [c \in Calls |-> ever[c] \/ c \in file]
    /\ \/ posts' = posts \cup {now}
       \/ posts' = posts
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

\* The agent makes the denied call again, after its result, and it runs
\* through the rule the session applies. It may do so more than once. Under
\* a once rule the framework's `PreToolUse` hook claims the rule's token for
\* the first call and denies each later one, so that call does not run.
Run(c) ==
    /\ alive /\ ~turnOver
    /\ c \in DeniedCalls
    /\ hold[c] \in {"answered", "expired", "lost"}
    /\ c \in applied /\ Matches /\ c \notin held
    /\ \/ mode[c] # "once" /\ UNCHANGED token
       \/ mode[c] = "once" /\ token[c] = "free"
          /\ token' = [token EXCEPT ![c] = "used"]
       \/ mode[c] = "once" /\ Break = "NoToken" /\ UNCHANGED token
    /\ runs' = [runs EXCEPT ![c] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, seen>>
    /\ UNCHANGED f588

\* The agent makes the denied call again under the rule the session
\* applies, and it is denied and held again: the classifier holds it, or
\* the session's check does not match the rule. Once per call, to keep the
\* state space finite.
DenyAgain(c) ==
    /\ alive /\ ~turnOver
    /\ c \in DeniedCalls
    /\ hold[c] \in {"answered", "expired", "lost"}
    /\ c \in applied /\ (c \in held \/ ~Matches)
    /\ again[c] = "none"
    /\ again' = [again EXCEPT ![c] = "held"]
    /\ againAt' = [againAt EXCEPT ![c] = now]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, runs, token, seen, held, said>>
    /\ UNCHANGED f660

\* The first post after the rule's write: the read-back's time.
ReadAt(c) == CHOOSE p \in posts : p > writtenAt[c] /\ \A q \in posts : q > writtenAt[c] => p <= q

\* The operator's press on the retry's hold, under the rule in force and
\* read back: it writes nothing and decides nothing new. Denied after the
\* read-back, the session applied the rule then, so the classifier holds
\* the call: `classifier_holds`, and the hold stays for a deny. Denied
\* before it, `already`, and the hold answers `retry`.
PressAgain(c) ==
    /\ alive
    /\ again[c] = "held"
    /\ mode[c] # "none" /\ c \in file /\ ReadBack(c)
    /\ IF againAt[c] > ReadAt(c)
         THEN /\ said' = said \cup {[c |-> c, answer |-> "classifier_holds"]}
              /\ UNCHANGED again
         ELSE /\ said' = said \cup {[c |-> c, answer |-> "already"]}
              /\ again' = [again EXCEPT ![c] = "retry"]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, runs, token, seen, held, againAt>>
    /\ UNCHANGED f660

\* The operator's deny of the retry's hold: answered no retry.
DenyHeldAgain(c) ==
    /\ alive
    /\ again[c] = "held"
    /\ again' = [again EXCEPT ![c] = "denied"]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, runs, token, seen, held,
                   againAt, said>>
    /\ UNCHANGED f660

\* The framework reads the run in the transcript; a once rule leaves the
\* file in the same step of its one writer.
ReadRun(c) ==
    /\ runs[c] > 0 /\ ~seen[c]
    /\ seen' = [seen EXCEPT ![c] = TRUE]
    /\ file' = IF mode[c] = "once" /\ Break # "OnceKept" THEN file \ {c} ELSE file
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, applied,
                   ever, posts, writtenAt, runs, token>>
    /\ UNCHANGED f588

\* The agent's turn ends; it cannot end while a hold keeps a call waiting.
TurnEnd ==
    /\ alive /\ ~turnOver
    /\ \A c \in Calls : ~Open(c) /\ again[c] # "held" /\ asking[c] = 0
    /\ turnOver' = TRUE
    /\ Tick
    /\ UNCHANGED <<alive, endRead, hold, heldAt, decidedAt, answer, responses,
                   dialog, claim, decisions, deciders, mode, file, applied, ever,
                   posts, writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

\* The framework reads the turn's end; every once rule leaves the file.
ReadEnd ==
    /\ turnOver /\ ~endRead
    /\ endRead' = TRUE
    /\ file' = IF Break = "OnceKept" THEN file
               ELSE {c \in file : mode[c] # "once"}
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, hold, heldAt, decidedAt, answer, responses,
                   dialog, claim, decisions, deciders, mode, applied, ever, posts,
                   writtenAt, runs, token, seen>>
    /\ UNCHANGED f588

LoseOpen == [c \in Calls |-> IF Open(c) THEN "lost" ELSE hold[c]]

LoseAgain == [c \in Calls |-> IF again[c] = "held" THEN "lost" ELSE again[c]]

Unspent(c) == grant[c] \in {"free", "asked"}

\* The framework restarts: every open hold ends with no response, and its
\* dialog stays. Claims and rules outlive it. Grants do not: `Intake` keeps
\* them in memory, so a retry after the restart meets the classifier again.
Restart ==
    /\ \E c \in Calls : Open(c) \/ again[c] = "held" \/ Unspent(c)
    /\ hold' = LoseOpen
    /\ again' = LoseAgain
    /\ grant' = [c \in Calls |-> IF Unspent(c) THEN "gone" ELSE grant[c]]
    /\ asking' = [c \in Calls |-> 0]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, heldAt, decidedAt, answer, responses,
                   dialog, claim, decisions, deciders, mode, file, applied, ever,
                   posts, writtenAt, runs, token, seen, held, againAt, said>>
    /\ UNCHANGED <<grantAt, tries, onceRuns, onceAt>>

\* The session ends: its holds are lost and its dialogs gone.
End ==
    /\ alive
    /\ alive' = FALSE
    /\ hold' = LoseOpen
    /\ again' = LoseAgain
    /\ dialog' = [c \in Calls |-> FALSE]
    /\ Tick
    /\ UNCHANGED <<turnOver, endRead, heldAt, decidedAt, answer, responses, claim,
                   decisions, deciders, mode, file, applied, ever, posts,
                   writtenAt, runs, token, seen, held, againAt, said>>
    /\ UNCHANGED f660

\* The operator's allow once of a held denial (F-660): the same claim as
\* every decision of the call, then a grant for the session, tool and whole
\* input, and the hold answered `retry` at once. Nothing is written to the
\* settings file. Only the operator: the parent may only deny a denial.
AllowOnce(c) ==
    /\ alive
    /\ c \in DeniedCalls
    /\ \/ hold[c] = "held" /\ now < heldAt[c] + Bound
       \/ Break = "LateAnswer" /\ hold[c] = "expired"
    /\ claim[c] = "none" \/ Break = "NoClaim"
    /\ claim' = [claim EXCEPT ![c] = "operator"]
    /\ decisions' = [decisions EXCEPT ![c] = @ + 1]
    /\ deciders' = [deciders EXCEPT ![c] = @ \cup {"operator"}]
    /\ decidedAt' = [decidedAt EXCEPT ![c] = now]
    /\ hold' = [hold EXCEPT ![c] = "answered"]
    /\ answer' = [answer EXCEPT ![c] = "retry"]
    /\ responses' = [responses EXCEPT ![c] = @ + 1]
    /\ grant' = [grant EXCEPT ![c] = "free"]
    /\ grantAt' = [grantAt EXCEPT ![c] = now]
    /\ IF Break = "OnceRule"
         THEN /\ mode' = [mode EXCEPT ![c] = "kept"]
              /\ file' = file \cup {c}
              /\ writtenAt' = [writtenAt EXCEPT ![c] = now]
         ELSE UNCHANGED <<mode, file, writtenAt>>
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, heldAt, dialog, applied, ever, posts,
                   runs, token, seen>>
    /\ UNCHANGED <<held, again, againAt, said, tries, asking, onceRuns, onceAt>>

\* The agent makes the call again after the retry, and its `PreToolUse`
\* finds the grant free: `Intake` answers `ask`, which sends the call to
\* the permission prompt in place of the classifier, and binds the grant to
\* this call. At most two calls again, to keep the state space finite.
GrantAsk(c) ==
    /\ alive /\ ~turnOver
    /\ answer[c] = "retry" /\ grant[c] # "none" /\ tries[c] < 2
    /\ grant[c] = "free" \/ (Break = "SpendTwice" /\ grant[c] = "asked")
    /\ grant' = [grant EXCEPT ![c] = "asked"]
    /\ tries' = [tries EXCEPT ![c] = @ + 1]
    /\ asking' = [asking EXCEPT ![c] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, runs, token, seen>>
    /\ UNCHANGED <<held, again, againAt, said, grantAt, onceRuns, onceAt>>

\* The call again finds no free grant (spent, bound to another call, or
\* gone): its `PreToolUse` goes as without one, and the classifier checks
\* it again. Its denial, if it denies, is a blocked call of its own.
GrantMiss(c) ==
    /\ alive /\ ~turnOver
    /\ answer[c] = "retry" /\ grant[c] # "none" /\ tries[c] < 2
    /\ ~(grant[c] = "free" \/ (Break = "SpendTwice" /\ grant[c] = "asked"))
    /\ tries' = [tries EXCEPT ![c] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, runs, token, seen>>
    /\ UNCHANGED <<held, again, againAt, said, grant, grantAt, asking, onceRuns,
                   onceAt>>

\* The asked call's `PermissionRequest`: `Intake` answers `allow` and
\* spends the grant in the same step, so the call runs, with no rule and
\* without the classifier.
GrantSpend(c) ==
    /\ alive
    /\ asking[c] > 0 /\ grant[c] = "asked"
    /\ asking' = [asking EXCEPT ![c] = @ - 1]
    /\ grant' = [grant EXCEPT ![c] = IF Break = "SpendTwice" THEN "asked" ELSE "spent"]
    /\ onceRuns' = [onceRuns EXCEPT ![c] = @ + 1]
    /\ onceAt' = [onceAt EXCEPT ![c] = now]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, runs, token, seen>>
    /\ UNCHANGED <<held, again, againAt, said, grantAt, tries>>

\* A grant not spent by its bound is dropped. An asked call's
\* `PermissionRequest` that comes later finds none, and is a permission
\* prompt as any other.
GrantExpire(c) ==
    /\ Break # "NoExpiry"
    /\ Unspent(c)
    /\ now >= grantAt[c] + GrantBound
    /\ grant' = [grant EXCEPT ![c] = "gone"]
    /\ asking' = [asking EXCEPT ![c] = 0]
    /\ Tick
    /\ UNCHANGED <<alive, turnOver, endRead, hold, heldAt, decidedAt, answer,
                   responses, dialog, claim, decisions, deciders, mode, file,
                   applied, ever, posts, writtenAt, runs, token, seen>>
    /\ UNCHANGED <<held, again, againAt, said, grantAt, tries, onceRuns, onceAt>>

\* A grant whose bound has passed: its timer fires before any other step of
\* the framework or the session but a restart or the session's end.
GrantOverdue ==
    /\ Break # "NoExpiry"
    /\ \E c \in Calls : Unspent(c) /\ now >= grantAt[c] + GrantBound

\* Every step but a refusal clears the last one, so `refused` names only the
\* refusal of the step before.
Moves ==
    \/ Restart \/ End
    \/ \E c \in Calls : GrantExpire(c)
    \/ /\ ~GrantOverdue
       /\ \/ \E c \in Calls : Retry(c) \/ GiveUp(c)
          \/ /\ ~Overdue
             /\ \/ Detect \/ TurnEnd \/ ReadEnd
                \/ \E c \in Calls :
                     \/ Block(c) \/ Timeout(c) \/ ScreenAnswer(c)
                     \/ LaterAllow(c) \/ Run(c) \/ ReadRun(c)
                     \/ DenyAgain(c) \/ PressAgain(c) \/ DenyHeldAgain(c)
                     \/ AllowOnce(c) \/ GrantAsk(c) \/ GrantMiss(c) \/ GrantSpend(c)
                     \/ \E actor \in {"operator", "parent"}, choice \in Choices :
                          Decide(c, actor, choice)

Next ==
    /\ now < MaxTime
    /\ \/ Moves /\ refused' = NoRefusal
       \/ ~Overdue /\ ~GrantOverdue
          /\ \E c \in Calls, choice \in Choices : ParentRefuse(c, choice)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ now \in 0..MaxTime
    /\ alive \in BOOLEAN /\ turnOver \in BOOLEAN /\ endRead \in BOOLEAN
    /\ hold \in [Calls -> HoldStates]
    /\ answer \in [Calls -> Answers]
    /\ claim \in [Calls -> {"none"} \cup Actors]
    /\ \A c \in Calls : deciders[c] \subseteq Actors
    /\ mode \in [Calls -> {"none", "once", "kept"}]
    /\ token \in [Calls -> {"none", "free", "used"}]
    /\ file \subseteq Calls /\ applied \subseteq Calls
    /\ posts \subseteq 0..MaxTime
    /\ refused = NoRefusal \/ (refused.c \in Calls /\ refused.why \in Whys)
    /\ held \subseteq Holds
    /\ again \in [Calls -> {"none", "held", "retry", "denied", "lost"}]
    /\ said \subseteq [c : Calls, answer : {"already", "classifier_holds"}]
    /\ grant \in [Calls -> {"none", "free", "asked", "spent", "gone"}]
    /\ tries \in [Calls -> 0..2] /\ asking \in [Calls -> 0..2]
    /\ onceRuns \in [Calls -> Nat]

\* Claude Code reads at most one response per hold.
OneResponse == \A c \in Calls : responses[c] <= 1

\* A blocked call is decided at most once, across its hold, its dialog and
\* a later allow of its row.
DecidedOnce == \A c \in Calls : decisions[c] <= 1

\* Only a rightful decider decides: never the parent, unless it may.
OnlyRightful == \A c \in Calls : deciders[c] \subseteq Rightful

\* No decider's answer after the hold's deadline.
NotAfterDeadline ==
    \A c \in Calls : decidedAt[c] # None => decidedAt[c] < heldAt[c] + Bound

\* The deadline answers as TimeoutAction says.
TimeoutAnswers ==
    \A c \in Calls : hold[c] = "expired" =>
        answer[c] = IF c \in DeniedCalls THEN "noretry"
                    ELSE IF TimeoutAction = "deny" THEN "deny" ELSE "leave"

\* Retry only after the session applied the rule, or under a grant.
RetryAfterReadBack ==
    \A c \in Calls : answer[c] = "retry" /\ grant[c] = "none" => ever[c]

\* An approved denial settles by its read-back bound, never left open to
\* the hold's deadline, unless that deadline comes first (F-500).
DecidedSettles ==
    \A c \in DeniedCalls :
        hold[c] = "expired" /\ decidedAt[c] # None
            => decidedAt[c] + ReadBackBound > heldAt[c] + Bound

\* A rule only from a decision: each rule the file holds has its call's claim.
RuleOnlyFromDecision ==
    \A c \in file : mode[c] # "none" /\ claim[c] \in {"operator", "parent"}

\* The parent never approves a denial: a call it claimed has no rule and
\* is never retried (F-567).
ParentNeverAllowsDenied ==
    \A c \in DeniedCalls :
        claim[c] = "parent" => mode[c] = "none" /\ answer[c] # "retry"

\* The parent's answer is refused only with its true reason: never
\* `not_held` for a prompt it was told of, `operator_only` only for a
\* choice its notice did not name, `settled` only once the hold ended or
\* its deadline passed.
ParentRefusalNamesWhy ==
    refused # NoRefusal =>
        /\ refused.why # "not_held"
        /\ refused.why = "operator_only" => refused.choice \notin Offered(refused.c)
        /\ refused.why = "settled" =>
               hold[refused.c] # "held" \/ refused.at >= heldAt[refused.c] + Bound

\* A call runs only through a rule a decision wrote for it.
RunOnlyDecided == \A c \in Calls : runs[c] > 0 => mode[c] # "none"

\* A once rule lets its call run once.
OnceRunsOnce == \A c \in Calls : mode[c] = "once" => runs[c] <= 1

\* A once rule is gone once its run or the turn's end is read.
OnceGone ==
    \A c \in Calls : mode[c] = "once" /\ (seen[c] \/ endRead) => c \notin file

\* A retry under its applied rule is denied again only when the classifier
\* holds the call (F-588): the rule is in a form the call's check matches.
DeniedAgainOnlyHeld == \A c \in Calls : again[c] # "none" => c \in held

\* A press on it says the classifier holds the call only when it does.
ClassifierHoldsTrue ==
    \A s \in said : s.answer = "classifier_holds" => s.c \in held

\* Allow once writes no rule: a call with a grant has none, in the file or
\* kept (F-660).
OnceWritesNoRule ==
    \A c \in Calls : grant[c] # "none" => c \notin file /\ mode[c] = "none"

\* A grant lets at most one call through.
OnceSettlesOne == \A c \in Calls : onceRuns[c] <= 1

\* A grant lets a call through only before its bound.
OnceInBound ==
    \A c \in Calls : onceAt[c] # None => onceAt[c] < grantAt[c] + GrantBound

=============================================================================
