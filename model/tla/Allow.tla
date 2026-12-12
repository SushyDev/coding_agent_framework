------------------------------- MODULE Allow --------------------------------
(***************************************************************************)
(* The operator allows exactly a refused tool call, and the agent is told *)
(* to retry it (F-382). A refusal is a row `Refusals` keeps (F-381). The   *)
(* operator's allow writes the narrowest rule for that call into the       *)
(* settings file the agent's running session watches, as one act: the     *)
(* act's row, then the write. Claude Code 2.1.322 sees the change (its     *)
(* watcher waits for the file to be still for 1 s), posts the             *)
(* `ConfigChange` hook with the source and the file's path, and applies   *)
(* the file once the hook's answer lets it. The hook's post, from that     *)
(* session, after the write, is the read-back. Only then is the agent told *)
(* to retry, once, through the `Mailbox`, naming the call. A removal takes *)
(* the rule out the same way, and is read back the same way, with no       *)
(* notice. A read-back that does not come by the act's deadline settles    *)
(* the act unknown (`no_read_back`) and sends no notice.                  *)
(*                                                                         *)
(* A rule is written in a form Claude Code's check of the call matches:   *)
(* a file-writing call's rule is `Edit(//<path>)`, since 2.1.322 matches   *)
(* no `Write(...)` rule (F-588). Such a rule decides before auto mode's   *)
(* classifier, so a call whose rule the session applies is not refused    *)
(* again, unless the classifier holds it whatever the rules say (`Holds`, *)
(* such as a write to a path the CLI's safety check guards). A press on a *)
(* refusal whose rule is in force and read back writes nothing: it        *)
(* answers `already` when the call was refused before the read-back (its *)
(* retry runs), and `classifier_holds` when it was refused after it, the   *)
(* session's rule in force, so no rule lets it through.                   *)
(*                                                                         *)
(* Rules: no retry notice before the read-back; a rule only from an        *)
(* operator's act, never an agent's call; each rule written once per act, *)
(* across a restart of the framework; a call whose rule the session       *)
(* applies is refused again only when the classifier holds it; a press on *)
(* a rule read back is decided, and says `classifier_holds` only when     *)
(* that is true.                                                          *)
(*                                                                         *)
(* Models the allow and remove acts of CodingAgentFramework.Operator and  *)
(* CodingAgentFramework.MCP (`allow_action`, `remove_allowed`), the        *)
(* rules' writer CodingAgentFramework.Refusals (F-385) with its            *)
(* Refusals.Settings and Refusals.Rule, and the `ConfigChange` rows        *)
(* CodingAgentFramework.Intake keeps (each post a row, Intake.tla's       *)
(* EachChangeRow). Once the session has ended nothing reads the file: an   *)
(* allow still waiting answers unknown then, and a removal answers at      *)
(* once, as the writer's removal of an ended agent's rules does.           *)
(*                                                                         *)
(* Left abstract: the rule's text (a pure function of the refusal row);   *)
(* the `Mailbox`'s own delivery of the notice (`Delivery.tla`): a notice   *)
(* here is the row stored, once. A `ConfigChange` post and the apply that *)
(* follows its answer are one step: Claude Code applies the file in the    *)
(* answer's own continuation, and the notice is stored only after Intake  *)
(* answered. Several writes Claude Code's watcher folds into one change   *)
(* are one apply of the file as it then is. A post the framework never    *)
(* receives (it was down; the hook fails open) still applies the file.    *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Allow_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Rules,     \* the refused calls, each one rule the operator may allow
    Holds,     \* the calls the classifier refuses whatever the rules say
    Bound,     \* steps of the clock an act waits for its read-back
    MaxTime,   \* the clock stops here, to keep the state space finite
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoticeOnWrite",  \* the notice is stored once the rule is written, not read back
    "StaleReadBack",  \* any ConfigChange of the session counts, even one before the write
    "AgentWrites",    \* an agent's own call writes a rule
    "WriteAgain",     \* a restart writes an act's rule again
    "WriteForm",      \* the rule is in a form the call's check does not match
    "AlreadyRefused"  \* a press on a rule read back is refused as allowed
}

ASSUME Break \in Breaks
ASSUME Holds \subseteq Rules

\* The session's check of the call matches the rule as written.
Matches == Break # "WriteForm"

Min(S) == CHOOSE m \in S : \A x \in S : m <= x

None == -1

\* An act's state: "none" before it, "waiting" once written, "read" once read
\* back, "ok" once the notice is stored, "unknown" at its deadline.
States == {"none", "waiting", "read", "ok", "unknown"}

VARIABLES
    now,       \* the clock; every step moves it
    alive,     \* the session runs
    file,      \* the rules the watched settings file holds
    applied,   \* the rules the session applies, as it last read the file
    ever,      \* r -> the session has applied a file that held r
    posts,     \* the times of the ConfigChange posts the framework received
    allow,     \* r -> the allow act's state
    allowAt,   \* r -> when the allow act wrote, None before
    remove,    \* r -> the remove act's state
    removeAt,  \* r -> when the remove act wrote, None before
    writes,    \* r -> how many times an act wrote r into the file
    notices,   \* r -> how many retry notices were stored for r
    byAgent,   \* the rules an agent's call wrote
    refAt,     \* r -> the times the call was refused, each a refusal row
    readAt,    \* r -> the time of the post that read the allow back, None before
    under,     \* r -> the call was refused while the session applied its rule
    said       \* the answers of presses on a rule read back: [r, at, answer]

vars == <<now, alive, file, applied, ever, posts, allow, allowAt, remove,
          removeAt, writes, notices, byAgent, refAt, readAt, under, said>>

\* The variables F-588 adds, unchanged by the steps that came before it.
refs == <<refAt, readAt, under, said>>

-----------------------------------------------------------------------------

Init ==
    /\ now = 0
    /\ alive = TRUE
    /\ file = {}
    /\ applied = {}
    /\ ever = [r \in Rules |-> FALSE]
    /\ posts = {}
    /\ allow = [r \in Rules |-> "none"]
    /\ allowAt = [r \in Rules |-> None]
    /\ remove = [r \in Rules |-> "none"]
    /\ removeAt = [r \in Rules |-> None]
    /\ writes = [r \in Rules |-> 0]
    /\ notices = [r \in Rules |-> 0]
    /\ byAgent = {}
    /\ refAt = [r \in Rules |-> {}]
    /\ readAt = [r \in Rules |-> None]
    /\ under = [r \in Rules |-> FALSE]
    /\ said = {}

Tick == now' = now + 1

\* The session refuses the call, a refusal row: its check finds no rule it
\* applies that matches the call, or the classifier holds it. Two refusals
\* of a call at most, to keep the state space finite.
Refuse(r) ==
    /\ alive
    /\ Cardinality(refAt[r]) < 2
    /\ ~(r \in applied /\ Matches) \/ r \in Holds
    /\ refAt' = [refAt EXCEPT ![r] = @ \cup {now}]
    /\ under' = [under EXCEPT ![r] = @ \/ r \in applied]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allow, allowAt, remove,
                   removeAt, writes, notices, byAgent, readAt, said>>

\* The operator's press on a refusal of a call whose rule is in force and
\* read back: nothing is written. Refused before the read-back's post, the
\* call's retry runs (`already`); refused after it, the session applied the
\* rule then, so the classifier holds it (`classifier_holds`).
PressAgain(r, t) ==
    /\ t \in refAt[r]
    /\ allow[r] = "ok" /\ remove[r] = "none"
    /\ ~\E s \in said : s.r = r /\ s.at = t
    /\ LET answer == IF Break = "AlreadyRefused" THEN "allowed"
                     ELSE IF t > readAt[r] THEN "classifier_holds"
                     ELSE "already"
       IN said' = said \cup {[r |-> r, at |-> t, answer |-> answer]}
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allow, allowAt, remove,
                   removeAt, writes, notices, byAgent, refAt, readAt, under>>

\* The operator's allow: refused for an ended session, else its act's row
\* and the rule's write, as one step of the rules' one writer.
Allow(r) ==
    /\ alive
    /\ refAt[r] # {}
    /\ allow[r] = "none"
    /\ allow' = [allow EXCEPT ![r] = "waiting"]
    /\ allowAt' = [allowAt EXCEPT ![r] = now]
    /\ file' = file \cup {r}
    /\ writes' = [writes EXCEPT ![r] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, applied, ever, posts, remove, removeAt, notices, byAgent>>
    /\ UNCHANGED refs

\* An agent's call of the same operation: refused `operator_only`, unless the
\* guard is gone.
AgentCall(r) ==
    /\ Break = "AgentWrites"
    /\ r \notin file
    /\ file' = file \cup {r}
    /\ byAgent' = byAgent \cup {r}
    /\ Tick
    /\ UNCHANGED <<alive, applied, ever, posts, allow, allowAt, remove, removeAt,
                   writes, notices>>
    /\ UNCHANGED refs

\* Claude Code's watcher sees the file differ from what the session applies,
\* posts ConfigChange, and applies the file. The post may never reach the
\* framework; the file applies all the same.
Detect ==
    /\ alive
    /\ file # applied
    /\ applied' = file
    /\ ever' = [r \in Rules |-> ever[r] \/ r \in file]
    /\ \/ posts' = posts \cup {now}
       \/ posts' = posts
    /\ Tick
    /\ UNCHANGED <<alive, file, allow, allowAt, remove, removeAt, writes, notices,
                   byAgent>>
    /\ UNCHANGED refs

\* The posts that read an act back: from this session, after the act wrote.
ReadingBack(at) == {p \in posts : p > at \/ Break = "StaleReadBack"}

ReadsBack(at) == ReadingBack(at) # {}

\* The allow is read back, by the first such post, whose time the row keeps.
AllowRead(r) ==
    /\ allow[r] = "waiting"
    /\ ReadsBack(allowAt[r])
    /\ allow' = [allow EXCEPT ![r] = "read"]
    /\ readAt' = [readAt EXCEPT ![r] = Min(ReadingBack(allowAt[r]))]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allowAt, remove, removeAt,
                   writes, notices, byAgent>>
    /\ UNCHANGED <<refAt, under, said>>

\* The retry notice, stored once in the Mailbox, naming the call; the act
\* answers ok.
Notice(r) ==
    /\ \/ allow[r] = "read"
       \/ Break = "NoticeOnWrite" /\ allow[r] = "waiting"
    /\ allow' = [allow EXCEPT ![r] = "ok"]
    /\ notices' = [notices EXCEPT ![r] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allowAt, remove, removeAt,
                   writes, byAgent>>
    /\ UNCHANGED refs

\* No read-back by the deadline, or none to come since the session ended:
\* unknown, and no notice.
AllowExpire(r) ==
    /\ allow[r] = "waiting"
    /\ now >= allowAt[r] + Bound \/ ~alive
    /\ allow' = [allow EXCEPT ![r] = "unknown"]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allowAt, remove, removeAt,
                   writes, notices, byAgent>>
    /\ UNCHANGED refs

\* The operator's removal of a rule an allow wrote, whatever its answer was,
\* or the framework's once the agent ended: it waits for a read-back only
\* while the session runs.
Remove(r) ==
    /\ allow[r] \in {"ok", "unknown"}
    /\ remove[r] = "none"
    /\ remove' = [remove EXCEPT ![r] = IF alive THEN "waiting" ELSE "ok"]
    /\ removeAt' = [removeAt EXCEPT ![r] = now]
    /\ file' = file \ {r}
    /\ Tick
    /\ UNCHANGED <<alive, applied, ever, posts, allow, allowAt, writes, notices,
                   byAgent>>
    /\ UNCHANGED refs

RemoveRead(r) ==
    /\ remove[r] = "waiting"
    /\ ReadsBack(removeAt[r])
    /\ remove' = [remove EXCEPT ![r] = "ok"]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allow, allowAt, removeAt,
                   writes, notices, byAgent>>
    /\ UNCHANGED refs

RemoveExpire(r) ==
    /\ remove[r] = "waiting"
    /\ now >= removeAt[r] + Bound \/ ~alive
    /\ remove' = [remove EXCEPT ![r] = "unknown"]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allow, allowAt, removeAt,
                   writes, notices, byAgent>>
    /\ UNCHANGED refs

\* The framework restarts. An act's row outlives it, and the act goes on
\* waiting for its read-back by the row's own deadline; nothing is written
\* again, unless the guard is gone.
Restart ==
    /\ \/ Break # "WriteAgain"
       \/ \A r \in Rules : allow[r] # "waiting"
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allow, allowAt, remove,
                   removeAt, writes, notices, byAgent>>
    /\ UNCHANGED refs

RestartWriteAgain(r) ==
    /\ Break = "WriteAgain"
    /\ allow[r] = "waiting"
    /\ file' = file \cup {r}
    /\ writes' = [writes EXCEPT ![r] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, applied, ever, posts, allow, allowAt, remove, removeAt,
                   notices, byAgent>>
    /\ UNCHANGED refs

\* The session ends; it reads the file no more.
End ==
    /\ alive
    /\ alive' = FALSE
    /\ Tick
    /\ UNCHANGED <<file, applied, ever, posts, allow, allowAt, remove, removeAt,
                   writes, notices, byAgent>>
    /\ UNCHANGED refs

Next ==
    /\ now < MaxTime
    /\ \/ Detect \/ Restart \/ End
       \/ \E r \in Rules :
            \/ Allow(r) \/ AgentCall(r) \/ AllowRead(r) \/ Notice(r)
            \/ AllowExpire(r) \/ Remove(r) \/ RemoveRead(r) \/ RemoveExpire(r)
            \/ RestartWriteAgain(r) \/ Refuse(r)
            \/ \E t \in refAt[r] : PressAgain(r, t)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ now \in 0..MaxTime
    /\ alive \in BOOLEAN
    /\ file \subseteq Rules /\ applied \subseteq Rules
    /\ allow \in [Rules -> States] /\ remove \in [Rules -> States]
    /\ posts \subseteq 0..MaxTime
    /\ byAgent \subseteq Rules
    /\ refAt \in [Rules -> SUBSET (0..MaxTime)]
    /\ readAt \in [Rules -> {None} \cup 0..MaxTime]
    /\ under \in [Rules -> BOOLEAN]

\* No retry notice before the read-back: the session has applied the rule
\* by the time its notice is stored.
NoNoticeBeforeReadBack ==
    \A r \in Rules : notices[r] > 0 => ever[r]

\* A rule only from an operator's act: every rule the file holds has its
\* allow act, and no agent's call wrote one.
RuleOnlyFromOperator ==
    /\ \A r \in file : allow[r] # "none"
    /\ byAgent = {}

\* Each rule written once per act, and noticed at most once.
WrittenOnce ==
    \A r \in Rules : writes[r] <= 1 /\ notices[r] <= 1

\* An act that answered unknown stored no notice.
UnknownSendsNone ==
    \A r \in Rules : allow[r] = "unknown" => notices[r] = 0

\* A call whose rule the session applies is refused again only when the
\* classifier holds it (F-588): the rule's form is one its check matches.
RuleLetsThrough == \A r \in Rules : under[r] => r \in Holds

\* A press on a rule in force and read back is decided, never refused.
PressDecided == \A s \in said : s.answer \in {"already", "classifier_holds"}

\* It says the classifier holds the call only when it does, and that the
\* call is allowed already only once the session applied the rule.
PressTrue ==
    \A s \in said :
        /\ s.answer = "classifier_holds" => s.r \in Holds
        /\ s.answer = "already" => ever[s.r]

=============================================================================
