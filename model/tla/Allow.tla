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
(* Rules: no retry notice before the read-back; a rule only from an        *)
(* operator's act, never an agent's call; each rule written once per act, *)
(* across a restart of the framework.                                     *)
(*                                                                         *)
(* Models the allow and remove acts of CodingAgentFramework.Operator and  *)
(* CodingAgentFramework.MCP (`allow_action`, `remove_allowed`), the        *)
(* rules' writer CodingAgentFramework.Refusals (F-385) with its            *)
(* Refusals.Settings, and the `ConfigChange` rows                          *)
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
    Bound,     \* steps of the clock an act waits for its read-back
    MaxTime,   \* the clock stops here, to keep the state space finite
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoticeOnWrite",  \* the notice is stored once the rule is written, not read back
    "StaleReadBack",  \* any ConfigChange of the session counts, even one before the write
    "AgentWrites",    \* an agent's own call writes a rule
    "WriteAgain"      \* a restart writes an act's rule again
}

ASSUME Break \in Breaks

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
    byAgent    \* the rules an agent's call wrote

vars == <<now, alive, file, applied, ever, posts, allow, allowAt, remove,
          removeAt, writes, notices, byAgent>>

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

Tick == now' = now + 1

\* The operator's allow: refused for an ended session, else its act's row
\* and the rule's write, as one step of the rules' one writer.
Allow(r) ==
    /\ alive
    /\ allow[r] = "none"
    /\ allow' = [allow EXCEPT ![r] = "waiting"]
    /\ allowAt' = [allowAt EXCEPT ![r] = now]
    /\ file' = file \cup {r}
    /\ writes' = [writes EXCEPT ![r] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, applied, ever, posts, remove, removeAt, notices, byAgent>>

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

\* A post that reads an act back: from this session, after the act wrote.
ReadsBack(at) ==
    \E p \in posts : p > at \/ Break = "StaleReadBack"

\* The allow is read back.
AllowRead(r) ==
    /\ allow[r] = "waiting"
    /\ ReadsBack(allowAt[r])
    /\ allow' = [allow EXCEPT ![r] = "read"]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allowAt, remove, removeAt,
                   writes, notices, byAgent>>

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

\* No read-back by the deadline, or none to come since the session ended:
\* unknown, and no notice.
AllowExpire(r) ==
    /\ allow[r] = "waiting"
    /\ now >= allowAt[r] + Bound \/ ~alive
    /\ allow' = [allow EXCEPT ![r] = "unknown"]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allowAt, remove, removeAt,
                   writes, notices, byAgent>>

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

RemoveRead(r) ==
    /\ remove[r] = "waiting"
    /\ ReadsBack(removeAt[r])
    /\ remove' = [remove EXCEPT ![r] = "ok"]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allow, allowAt, removeAt,
                   writes, notices, byAgent>>

RemoveExpire(r) ==
    /\ remove[r] = "waiting"
    /\ now >= removeAt[r] + Bound \/ ~alive
    /\ remove' = [remove EXCEPT ![r] = "unknown"]
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allow, allowAt, removeAt,
                   writes, notices, byAgent>>

\* The framework restarts. An act's row outlives it, and the act goes on
\* waiting for its read-back by the row's own deadline; nothing is written
\* again, unless the guard is gone.
Restart ==
    /\ \/ Break # "WriteAgain"
       \/ \A r \in Rules : allow[r] # "waiting"
    /\ Tick
    /\ UNCHANGED <<alive, file, applied, ever, posts, allow, allowAt, remove,
                   removeAt, writes, notices, byAgent>>

RestartWriteAgain(r) ==
    /\ Break = "WriteAgain"
    /\ allow[r] = "waiting"
    /\ file' = file \cup {r}
    /\ writes' = [writes EXCEPT ![r] = @ + 1]
    /\ Tick
    /\ UNCHANGED <<alive, applied, ever, posts, allow, allowAt, remove, removeAt,
                   notices, byAgent>>

\* The session ends; it reads the file no more.
End ==
    /\ alive
    /\ alive' = FALSE
    /\ Tick
    /\ UNCHANGED <<file, applied, ever, posts, allow, allowAt, remove, removeAt,
                   writes, notices, byAgent>>

Next ==
    /\ now < MaxTime
    /\ \/ Detect \/ Restart \/ End
       \/ \E r \in Rules :
            \/ Allow(r) \/ AgentCall(r) \/ AllowRead(r) \/ Notice(r)
            \/ AllowExpire(r) \/ Remove(r) \/ RemoveRead(r) \/ RemoveExpire(r)
            \/ RestartWriteAgain(r)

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

=============================================================================
