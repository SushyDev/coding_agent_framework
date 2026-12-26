---------------------------- MODULE MainAnswers ----------------------------
(***************************************************************************)
(* The two answers a main session's start waits for, at a busy store       *)
(* (F-945): the lease's one more answer, and the answer of the task that   *)
(* calls Sessions. Each comes once, and Mains writes the start's row when  *)
(* it takes one. A write that meets a busy store did nothing. Mains keeps  *)
(* its state from before the answer and puts the answer back in its        *)
(* mailbox, behind the ones that came meanwhile.                           *)
(*                                                                         *)
(* So answers may be taken in any order: `msgs` is a set. Two of them      *)
(* cross. The Scheduler grants the lease and then ends: its end refuses    *)
(* every start that still waits, one whose grant was put back among them.  *)
(* The one taken first takes the wait, and the other finds none and is     *)
(* dropped. Either is a right end: the caller is answered once, and a      *)
(* start refused so has made no call.                                      *)
(*                                                                         *)
(* A refusal Mains decides itself (the lease refused, the Scheduler ended, *)
(* the brief not taken) is an answer of the same kind: the start moves     *)
(* from its wait to its call, and "own" is put in the mailbox as a task's  *)
(* answer is. So the refusal's write is never behind an act outside Mains  *)
(* that a second run would do again.                                       *)
(*                                                                         *)
(* Models CodingAgentFramework.Mains (start_main/5 and resume_main/3 from  *)
(* the queued lease on, `handle_info` of the lease, of the Scheduler's     *)
(* DOWN and of the task, and the settle of a starting row with no wait and *)
(* no call), and Sessions' answers as StartQueue.tla gives them.           *)
(*                                                                         *)
(* "busy" is Sessions' `store_busy`: it made nothing. Mains refuses the    *)
(* row and answers `store_busy` itself, so its caller reads that nothing   *)
(* runs and nothing is left of the start (BusyMeansNothing); AbsentMains   *)
(* frees its claim on that word (Remedies.tla's ActBusy).                  *)
(*                                                                         *)
(* Left abstract: one start, since each has its own wait and call; the     *)
(* Scheduler's order (Schedule.tla); a restart of Mains, after which no    *)
(* caller waits and the row settles by its agent row.                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_MainAnswers_<value>.cfg that TLC must fail.                 *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxFaults,  \* busy stores met
    Break       \* "none", or one of Breaks

Breaks == {
    "none",
    "EndOnBusy",    \* a busy store at an answer ends Mains (the code before F-945)
    "DropAnswer",   \* the answer that met it is not put back
    "ForgetWait",   \* it is put back, but the wait it needs is gone from the state
    "ReplyFirst",   \* the caller is answered before the row is written
    "NoWaitCheck",  \* a grant is taken with no wait for it left
    "BusyLeft"      \* `store_busy` is answered with the row left starting (before F-945)
}

ASSUME Break \in Breaks /\ MaxFaults \in Nat

VARIABLES
    up,        \* Mains runs
    faults,
    sched,     \* the Scheduler: "queued", "answered", "ended"
    row,       \* the start's row: "starting", "running", "refused"
    wait,      \* Mains' memory: the start waits for its lease
    call,      \* Mains' memory: the start waits for its call's answer
    msgs,      \* Mains' mailbox: "grant", "refusal", "down", "own", "ran", "no", "late", "busy"
    sess,      \* Sessions: "none", "asked", "late" (its row written, not settled), "done"
    runs,      \* a process of the start runs
    replies    \* the answers the caller was given, in order

vars == <<up, faults, sched, row, wait, call, msgs, sess, runs, replies>>

Init ==
    /\ up = TRUE /\ faults = 0 /\ sched = "queued" /\ row = "starting"
    /\ wait = TRUE /\ call = FALSE /\ msgs = {} /\ sess = "none" /\ runs = FALSE
    /\ replies = <<>>

-----------------------------------------------------------------------------
(* The Scheduler and Sessions *)

Lease(a) ==
    /\ sched = "queued" /\ sched' = "answered" /\ msgs' = msgs \cup {a}
    /\ UNCHANGED <<up, faults, row, wait, call, sess, runs, replies>>

SchedEnds ==
    /\ sched # "ended" /\ sched' = "ended" /\ msgs' = msgs \cup {"down"}
    /\ UNCHANGED <<up, faults, row, wait, call, sess, runs, replies>>

Session(a) ==
    /\ sess = "asked" /\ msgs' = msgs \cup {a}
    /\ sess' = IF a = "late" THEN "late" ELSE "done"
    /\ runs' = (a \in {"ran", "late"})
    /\ UNCHANGED <<up, faults, sched, row, wait, call, replies>>

\* Sessions settles a late call's row: its process runs, or it is gone.
SessionSettles ==
    /\ sess = "late" /\ sess' = "done" /\ runs' \in BOOLEAN
    /\ UNCHANGED <<up, faults, sched, row, wait, call, msgs, replies>>

-----------------------------------------------------------------------------
(* Mains *)

\* An answer's write meets a busy store.
Writes(m) == \/ m = "grant" /\ wait
             \/ m \in {"own", "ran", "no", "late", "busy"} /\ call

Busy(m) ==
    /\ up /\ m \in msgs /\ Writes(m) /\ faults < MaxFaults
    /\ faults' = faults + 1
    /\ up' = (Break # "EndOnBusy")
    /\ msgs' = IF Break \in {"DropAnswer", "EndOnBusy"} THEN msgs \ {m} ELSE msgs
    /\ wait' = (wait /\ Break # "ForgetWait")
    /\ replies' = IF Break = "ReplyFirst" /\ m # "grant" THEN Append(replies, m) ELSE replies
    /\ UNCHANGED <<sched, row, call, sess, runs>>

\* The grant: the row's call time is written, and the call goes to a task; or the brief is not
\* taken, and the refusal is Mains' own.
Grant ==
    /\ up /\ "grant" \in msgs /\ (wait \/ Break = "NoWaitCheck")
    /\ wait' = FALSE /\ call' = TRUE
    /\ \/ sess' = "asked" /\ msgs' = msgs \ {"grant"}
       \/ msgs' = (msgs \ {"grant"}) \cup {"own"} /\ UNCHANGED sess
    /\ UNCHANGED <<up, faults, sched, row, runs, replies>>

\* The lease refused, or the Scheduler ended: no write here, the refusal is Mains' own.
Refusal(m) ==
    /\ up /\ m \in msgs \cap {"refusal", "down"} /\ wait
    /\ wait' = FALSE /\ call' = TRUE /\ msgs' = (msgs \ {m}) \cup {"own"}
    /\ UNCHANGED <<up, faults, sched, row, sess, runs, replies>>

\* A lease's answer or the Scheduler's end with no wait left.
Drop(m) ==
    /\ up /\ m \in msgs \cap {"grant", "refusal", "down"} /\ ~wait /\ Break # "NoWaitCheck"
    /\ msgs' = msgs \ {m}
    /\ UNCHANGED <<up, faults, sched, row, wait, call, sess, runs, replies>>

\* The call's answer: the row is written, then the caller answered.
Answered(m) ==
    /\ up /\ m \in msgs \cap {"own", "ran", "no", "late", "busy"} /\ call
    /\ call' = FALSE /\ msgs' = msgs \ {m}
    /\ row' = CASE m = "ran" -> "running"
                [] m \in {"own", "no"} -> "refused"
                [] m = "busy" /\ Break # "BusyLeft" -> "refused"
                [] OTHER -> row
    /\ replies' = Append(replies, m)
    /\ UNCHANGED <<up, faults, sched, wait, sess, runs>>

\* A starting row with no wait and no call: by the agent row, or refused at its deadline.
Settle ==
    /\ up /\ row = "starting" /\ ~wait /\ ~call /\ sess \in {"none", "done"}
    /\ row' = IF runs THEN "running" ELSE "refused"
    /\ UNCHANGED <<up, faults, sched, wait, call, msgs, sess, runs, replies>>

Next ==
    \/ \E a \in {"grant", "refusal"} : Lease(a)
    \/ SchedEnds
    \/ \E a \in {"ran", "no", "late", "busy"} : Session(a)
    \/ SessionSettles
    \/ \E m \in msgs : Busy(m) \/ Refusal(m) \/ Drop(m) \/ Answered(m)
    \/ Grant \/ Settle

\* Every step is fair but the Scheduler's end and a busy store.
Fair ==
    /\ WF_vars(\E a \in {"grant", "refusal"} : Lease(a))
    /\ WF_vars(\E a \in {"ran", "no", "late", "busy"} : Session(a))
    /\ WF_vars(SessionSettles)
    /\ WF_vars(\E m \in msgs : Refusal(m) \/ Drop(m) \/ Answered(m))
    /\ WF_vars(Grant) /\ WF_vars(Settle)

Spec == Init /\ [][Next]_vars /\ Fair

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ up \in BOOLEAN /\ wait \in BOOLEAN /\ call \in BOOLEAN /\ runs \in BOOLEAN
    /\ faults \in 0..MaxFaults /\ sched \in {"queued", "answered", "ended"}
    /\ row \in {"starting", "running", "refused"} /\ sess \in {"none", "asked", "late", "done"}
    /\ msgs \subseteq {"grant", "refusal", "down", "own", "ran", "no", "late", "busy"}

\* A busy store never ends Mains.
StaysUp == up

\* The caller is answered at most once.
AnsweredOnce == Len(replies) <= 1

\* No process of a refused start runs, and none is on its way.
NoRefusedRuns == row = "refused" => ~runs /\ sess # "asked"

\* A caller that read `store_busy` may ask again: nothing runs, and the row is refused.
BusyMeansNothing == replies = <<"busy">> => row = "refused" /\ ~runs

\* The caller is answered, and the row leaves starting.
Told == <>(replies # <<>>)
Leaves == <>(row # "starting")

=============================================================================
