------------------------------- MODULE StopOwed -------------------------------
(***************************************************************************)
(* What a stop of a delegate leaves of its report when it did not end it   *)
(* (F-1098).                                                               *)
(*                                                                         *)
(* `Delegates` writes the delegate's row finished with its report          *)
(* `unreported`, and then asks `Sessions` for the stop. The write comes    *)
(* first, so a process that ends by the stop is never taken for a killed   *)
(* one and resumed (StopSeen). But `Sessions` may refuse the stop, or its  *)
(* answer may be unknown, and the delegate goes on. Its row then read      *)
(* `unreported` for good, and its later reply reached nobody.              *)
(*                                                                         *)
(* So the write is undone once the stop is known not to have ended the     *)
(* delegate (Reopen). What is known:                                       *)
(*   the agent row  `running` while no stop was taken, `stopping` from the *)
(*                  step that takes one, `stopped` once its process is gone*)
(*   the row's stop `by`, the last stop that was handed on. It is under way *)
(*                  until `Delegates` hears it refused (Hear), or its       *)
(*                  deadline passes (Pass). `Sessions` refuses a stop it   *)
(*                  takes after its deadline (its `caller_deadline:`), so  *)
(*                  none acts later.                                        *)
(* A row reopens only with no stop under way and its agent row `running`.  *)
(* While that reads `stopping`, the process may still end: the row waits.  *)
(* A stop handed on beside an earlier one that is under way is not alone:  *)
(* its refusal says nothing of the other, so only its deadline ends both.  *)
(* A restart of `Delegates` (Restart) loses every answer, and the deadline *)
(* on the row is what is left. A row written before this rule has no stop  *)
(* under way, so it reopens too (Init's `unreported`).                     *)
(*                                                                         *)
(* A forced stop may find a last reply that waited for open work. It keeps *)
(* it on the row as a notice (`notice`). The parent gets it once the       *)
(* process is gone (Notice). Handed before, it came beside the report of a *)
(* delegate that went on (ToldOnce).                                       *)
(*                                                                         *)
(* A row that a later start of its name replaced is never reopened         *)
(* (ReplacedStays): the name's agent row is then another start's.          *)
(*                                                                         *)
(* Models `Delegates`' stop (`handed/5`, `forced/5`), its settle of a      *)
(* finished row (`undecided/3`), and `Sessions.stop/3` with its            *)
(* `caller_deadline:`. Left abstract: what a stop checks before it writes  *)
(* (StopClaim.tla), how a reply is read and handed on (Delegate.tla), and  *)
(* the word owed after a report (Owed.tla). A process that ends by itself  *)
(* is Delegate.tla's too.                                                  *)
(*                                                                         *)
(* Fairness: `Sessions` takes or refuses each stop, time passes, and       *)
(* `Delegates` settles. Stops, restarts, replies and a process that ends   *)
(* late are not fair.                                                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value is one wrong rule and    *)
(* has a Break_StopOwed_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Stops,      \* how many stops are asked over the run
    Restarts,   \* how often `Delegates` restarts
    Break       \* "none", or the wrong rule (see Breaks)

Breaks == {
    "none",
    "NeverReopens",    \* a stop that did not end the delegate leaves the row (the bug F-1098 fixed)
    "ReopensAtOnce",   \* a row reopens though a stop of it is under way
    "NoDeadline",      \* `Sessions` takes a stop whose deadline has passed
    "ClearsAny",       \* a refusal heard ends whatever stop the row names
    "ClearsBeside",    \* a stop's refusal counts though an earlier one is under way
    "NoticeFirst",     \* a forced stop's notice is handed over before the process is gone
    "ReopensReplaced"  \* a replaced row reopens
}

N == 1..Stops

ASSUME Stops \in Nat /\ Restarts \in Nat /\ Break \in Breaks

VARIABLES
    row,      \* "running" (its report owed), "unreported", "notice" or "taken"
    by,       \* the stop the row names, or 0
    alone,    \* the stops handed on with no earlier one under way
    agent,    \* the agent row: "running", "stopping" or "stopped"
    asked,    \* each stop: "no", "sent", "taken", "refused", "unknown" or "ended"
    past,     \* the stops whose deadline has passed
    deaf,     \* the stops whose answer a restart loses
    heard,    \* the stops whose answer `Delegates` has heard
    replied,  \* a turn of the delegate ended with its reply
    told,     \* ghost: how often its parent was given its reply, and a notice
    replaced, \* a later start of its name took its place
    restarts

vars == <<row, by, alone, agent, asked, past, deaf, heard, replied, told, replaced, restarts>>

TypeOK ==
    /\ row \in {"running", "unreported", "notice", "taken"}
    /\ by \in 0..Stops /\ alone \subseteq N
    /\ agent \in {"running", "stopping", "stopped"}
    /\ asked \in [N -> {"no", "sent", "taken", "refused", "unknown", "ended"}]
    /\ past \subseteq N /\ deaf \subseteq N /\ heard \subseteq N
    /\ replied \in BOOLEAN /\ replaced \in BOOLEAN
    /\ told \in [reply: 0..2, notice: 0..2]
    /\ restarts \in 0..Restarts

Init ==
    \* A row written before this rule reads `unreported` with no stop under way, as a replaced one.
    /\ row \in {"running", "unreported"}
    /\ replaced \in IF row = "unreported" THEN BOOLEAN ELSE {FALSE}
    /\ by = 0 /\ alone = {} /\ agent = "running"
    /\ asked = [n \in N |-> "no"]
    /\ past = {} /\ deaf = {} /\ heard = {}
    /\ replied = FALSE /\ told = [reply |-> 0, notice |-> 0]
    /\ restarts = 0

UnderWay == by # 0 /\ by \notin past

\* A stop goes on (StopClaim.tla's Act): the row is written, then the stop handed on. One of a
\* row that reads so already, or whose report is taken, writes only its own deadline.
Ask(n) ==
    /\ asked[n] = "no" /\ \A m \in N : m < n => asked[m] # "no"
    /\ agent # "stopped" /\ ~replaced
    /\ asked' = [asked EXCEPT ![n] = "sent"]
    /\ by' = n /\ alone' = IF UnderWay THEN alone ELSE alone \cup {n}
    /\ row' \in IF row = "running" THEN {"unreported", "notice"} ELSE {row}
    /\ UNCHANGED <<agent, past, deaf, heard, replied, told, replaced, restarts>>

\* `Sessions` takes the stop: its agent row reads `stopping` from this step on.
Takes(n) ==
    /\ asked[n] = "sent" /\ agent = "running"
    /\ n \notin past \/ Break = "NoDeadline"
    /\ agent' = "stopping" /\ asked' = [asked EXCEPT ![n] = "taken"]
    /\ UNCHANGED <<row, by, alone, past, deaf, heard, replied, told, replaced, restarts>>

\* It refuses the stop, for a turn that runs, another state of its row, or a passed deadline.
Refuses(n) ==
    /\ asked[n] = "sent"
    /\ asked' = [asked EXCEPT ![n] = "refused"]
    /\ UNCHANGED <<row, by, alone, agent, past, deaf, heard, replied, told, replaced, restarts>>

\* One it has taken: its process ends, or it is refused after all and the agent row put back,
\* or it answers unknown. Then the process may end late (EndsLate), or stay (not fair), or a
\* restart of `Sessions` put the agent row back (`back`).
Ends(n) ==
    /\ asked[n] = "taken"
    /\ agent' = "stopped" /\ asked' = [asked EXCEPT ![n] = "ended"]
    /\ UNCHANGED <<row, by, alone, past, deaf, heard, replied, told, replaced, restarts>>

PutBack(n) ==
    /\ asked[n] = "taken"
    /\ agent' = "running" /\ asked' = [asked EXCEPT ![n] = "refused"]
    /\ UNCHANGED <<row, by, alone, past, deaf, heard, replied, told, replaced, restarts>>

Unknown(n) ==
    /\ asked[n] = "taken"
    /\ asked' = [asked EXCEPT ![n] = "unknown"]
    /\ agent' \in {"stopping", "running"}
    /\ UNCHANGED <<row, by, alone, past, deaf, heard, replied, told, replaced, restarts>>

EndsLate ==
    /\ agent = "stopping" /\ \A n \in N : asked[n] # "taken"
    /\ agent' = "stopped"
    /\ UNCHANGED <<row, by, alone, asked, past, deaf, heard, replied, told, replaced, restarts>>

\* The stop's deadline passes. A later stop's is later.
Pass(n) ==
    /\ asked[n] # "no" /\ n \notin past /\ \A m \in N : m < n => m \in past
    /\ past' = past \cup {n}
    /\ UNCHANGED <<row, by, alone, agent, asked, deaf, heard, replied, told, replaced, restarts>>

\* `Delegates` hears the answer. Only a refusal says that the stop does nothing more: one that
\* answered unknown may be with `Sessions` still, so its deadline stands.
Hear(n) ==
    /\ asked[n] \in {"refused", "unknown"} /\ n \notin deaf \cup heard
    /\ heard' = heard \cup {n}
    /\ by' = IF /\ asked[n] = "refused"
                /\ by = n \/ Break = "ClearsAny"
                /\ n \in alone \/ Break \in {"ClearsAny", "ClearsBeside"}
               THEN 0 ELSE by
    /\ UNCHANGED <<row, alone, agent, asked, past, deaf, replied, told, replaced, restarts>>

\* The stops handed on before go on without it: each is a task of its own.
Restart ==
    /\ restarts < Restarts
    /\ restarts' = restarts + 1
    /\ deaf' = {n \in N : asked[n] # "no"}
    /\ UNCHANGED <<row, by, alone, agent, asked, past, heard, replied, told, replaced>>

\* The settle: the stop did not end the delegate, so its row is as before the stop.
Reopen ==
    /\ row \in {"unreported", "notice"} /\ agent = "running"
    /\ ~UnderWay \/ Break = "ReopensAtOnce"
    /\ ~replaced \/ Break = "ReopensReplaced"
    /\ Break # "NeverReopens"
    /\ row' = "running" /\ by' = 0
    /\ UNCHANGED <<alone, agent, asked, past, deaf, heard, replied, told, replaced, restarts>>

\* The settle: the process is gone, so the notice is the report.
Notice ==
    /\ row = "notice"
    /\ agent = "stopped" \/ Break = "NoticeFirst"
    /\ row' = IF agent = "stopped" THEN "taken" ELSE "unreported"
    /\ told' = [told EXCEPT !.notice = @ + 1]
    /\ UNCHANGED <<by, alone, agent, asked, past, deaf, heard, replied, replaced, restarts>>

\* The delegate's turn ends with its reply, which the settle of a running row hands over.
Replies ==
    /\ agent # "stopped" /\ ~replied
    /\ replied' = TRUE
    /\ UNCHANGED <<row, by, alone, agent, asked, past, deaf, heard, told, replaced, restarts>>

Report ==
    /\ row = "running" /\ replied
    /\ row' = "taken" /\ told' = [told EXCEPT !.reply = @ + 1]
    /\ UNCHANGED <<by, alone, agent, asked, past, deaf, heard, replied, replaced, restarts>>

Next ==
    \/ \E n \in N : Ask(n) \/ Takes(n) \/ Refuses(n) \/ Ends(n) \/ PutBack(n) \/ Unknown(n)
    \/ \E n \in N : Pass(n) \/ Hear(n)
    \/ EndsLate \/ Restart \/ Reopen \/ Notice \/ Replies \/ Report

Fairness ==
    /\ \A n \in N : WF_vars(Takes(n) \/ Refuses(n)) /\ WF_vars(Pass(n)) /\ WF_vars(Hear(n))
    /\ \A n \in N : WF_vars(Ends(n) \/ PutBack(n) \/ Unknown(n))
    /\ WF_vars(Reopen) /\ WF_vars(Notice) /\ WF_vars(Report)

Spec == Init /\ [][Next]_vars /\ Fairness

\* A process that a stop ends, or may still end, never has a row that runs: the settle would take
\* it for a killed delegate and resume it.
StopSeen == agent \in {"stopping", "stopped"} => row # "running"

\* Its parent is given one thing for its report, once.
ToldOnce == told.reply + told.notice <= 1

ReplacedStays == replaced => row = "unreported"

\* A delegate that lives on has its reply handed over.
StillOwed == <>[](agent = "running" /\ replied /\ ~replaced) => <>(told.reply = 1)

\* `unreported`, or a notice not given, stays only with a process that is gone or may still end.
MarkEnds == []<>(row \in {"running", "taken"} \/ replaced \/ agent # "running")

\* A forced stop's notice is given once the process is gone.
NoticeGiven == (row = "notice" /\ agent = "stopped") ~> (told.notice = 1)
===============================================================================
