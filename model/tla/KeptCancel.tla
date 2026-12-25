----------------------------- MODULE KeptCancel -----------------------------
(***************************************************************************)
(* A person stops the wrapper of a run on another host, and the run's      *)
(* cancel is taken whatever the framework is doing (F-879). The wrapper's  *)
(* signal trap first makes a mark, one durable file, and only then asks    *)
(* the framework. The framework reads the marks at its start and on each   *)
(* tick, writes the cancel on the run's row, removes the mark, and works   *)
(* the cancel off until the job reads ended.                               *)
(*                                                                         *)
(* A mark names its caller: the run id, and the wrapper's pid and start    *)
(* time. Two callers use one run id here, the second once the first's      *)
(* wrapper is gone, so a mark left by the first meets the second's run.    *)
(*                                                                         *)
(* Models the wrapper's `cancel` in CodingAgentFramework.Runs, the cancel  *)
(* ask of `Runs.Plug`, and `Runs.Follow` (`cancel/3`, `job/4` and its read *)
(* of the marks), which holds the row. `CodingAgentFramework.Jobs`         *)
(* ends the job on its host: its own durable cancel is Job.tla's and is    *)
(* one step here. RunFollow.tla holds the follow, its deadlines and its    *)
(* reruns in full, and takes a cancel as one step that never fails.        *)
(*                                                                         *)
(* The trap's making of the mark is one step: an empty file whose name     *)
(* holds it all is there or not. A KILL before that step is a KILL with no *)
(* TERM: nothing was asked, and the run goes on. The mark's loss at a      *)
(* power cut of the framework's host is not modeled.                       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_KeptCancel_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,        \* "none", or the rule removed (see Breaks)
    Callers,      \* the wrappers that use the run id, in turn: 1..n
    MaxCrashes    \* how often the framework ends

Breaks == {
    "none",
    "AskFirst",       \* the trap asks and makes no mark (the wrapper before F-879)
    "AcceptOnly",     \* no mark: the ask is stored before it is worked on
    "AnyCaller",      \* a mark is matched by the run id alone
    "DropUnmatched",  \* a mark that meets no row of its caller is removed at once
    "RemoveFirst",    \* the mark is removed before the row holds the cancel
    "NoResume",       \* a cancel on the row is worked off only in the life that took it
    "StartCanceled"   \* a start or a rerun does not look at the row's cancel
}

ASSUME Break \in Breaks

NoRow == [by |-> 0, st |-> "none", cancel |-> FALSE]

VARIABLES
    w,        \* caller -> its wrapper: "new", "live", "marked", "waits" (its ask is out), "gone"
    taken,    \* ghost: callers whose trap ran its first step
    marks,    \* durable: callers with a mark
    mail,     \* what the framework has not read: <<"run" or "cancel", caller>>
    up,       \* the framework runs
    crashes,
    row,      \* durable: the run's row, its caller, state and cancel
    job,      \* caller -> its job on the host: "none", "live", "lost", "ended", "canceled"
    reruns,   \* times a lost job was run again
    hand,     \* in memory: a mark removed and not yet written (RemoveFirst)
    fresh     \* in memory: this life took the row's cancel

vars == <<w, taken, marks, mail, up, crashes, row, job, reruns, hand, fresh>>

Marks == Break \notin {"AskFirst", "AcceptOnly"}
Live == row.st \in {"queued", "sent"}
Mine(c) == Live /\ (row.by = c \/ Break = "AnyCaller")
MailOf(c) == {m \in mail : m[2] = c}

-----------------------------------------------------------------------------

Init ==
    /\ w = [c \in Callers |-> "new"]
    /\ taken = {}
    /\ marks = {}
    /\ mail = {}
    /\ up = TRUE
    /\ crashes = 0
    /\ row = NoRow
    /\ job = [c \in Callers |-> "none"]
    /\ reruns = 0
    /\ hand = {}
    /\ fresh = FALSE

\* A wrapper asks for its run. The id's next caller comes once the one before is gone.
Ask(c) ==
    /\ w[c] = "new"
    /\ IF c = 1 THEN TRUE ELSE w[c - 1] = "gone"
    /\ w' = [w EXCEPT ![c] = "live"]
    /\ mail' = IF up THEN mail \cup {<<"run", c>>} ELSE mail
    /\ UNCHANGED <<taken, marks, up, crashes, row, job, reruns, hand, fresh>>

\* An ask that got no answer is made again by the same caller.
AskAgain(c) ==
    /\ up
    /\ w[c] = "live"
    /\ MailOf(c) = {}
    /\ row.by # c
    /\ mail' = mail \cup {<<"run", c>>}
    /\ UNCHANGED <<w, taken, marks, up, crashes, row, job, reruns, hand, fresh>>

\* TERM or INT: the trap's first step.
Trap(c) ==
    /\ w[c] = "live"
    /\ w' = [w EXCEPT ![c] = "marked"]
    /\ taken' = taken \cup {c}
    /\ marks' = IF Marks THEN marks \cup {c} ELSE marks
    /\ UNCHANGED <<mail, up, crashes, row, job, reruns, hand, fresh>>

\* Its second: the ask, a cue to read the mark now. With the framework down it fails at once.
AskCancel(c) ==
    /\ w[c] = "marked"
    /\ w' = [w EXCEPT ![c] = IF up THEN "waits" ELSE "gone"]
    /\ mail' = IF up THEN mail \cup {<<"cancel", c>>} ELSE mail
    /\ UNCHANGED <<taken, marks, up, crashes, row, job, reruns, hand, fresh>>

\* The ask ends, answered or at its bound, and the wrapper with it.
WrapperEnds(c) ==
    /\ w[c] = "waits"
    /\ w' = [w EXCEPT ![c] = "gone"]
    /\ UNCHANGED <<taken, marks, mail, up, crashes, row, job, reruns, hand, fresh>>

\* KILL, at any moment. An ask it had out may still be read, or is dropped with its connection.
\* AcceptOnly is given its best case, an ask that is always out and accepted before the KILL, so
\* only a framework that is down can lose it.
Kill(c) ==
    /\ w[c] \in {"live", "waits"} \/ (w[c] = "marked" /\ Break # "AcceptOnly")
    /\ w' = [w EXCEPT ![c] = "gone"]
    /\ mail' \in {mail} \cup (IF Break = "AcceptOnly" THEN {} ELSE {mail \ MailOf(c)})
    /\ UNCHANGED <<taken, marks, up, crashes, row, job, reruns, hand, fresh>>

-----------------------------------------------------------------------------

\* The framework reads a run's ask: a new row, or, when the id has one, no second run.
ReadRun(c) ==
    /\ up
    /\ <<"run", c>> \in mail
    /\ mail' = mail \ {<<"run", c>>}
    /\ IF row.st = "none"
         THEN /\ row' = [by |-> c, st |-> "queued", cancel |-> FALSE]
              /\ fresh' = FALSE
         ELSE UNCHANGED <<row, fresh>>
    /\ UNCHANGED <<w, taken, marks, up, crashes, job, reruns, hand>>

\* It reads a cancel's ask: the row holds the cancel before anything is done about it. An ask
\* with no row of its caller does nothing: the mark stays.
ReadCancel(c) ==
    /\ up
    /\ <<"cancel", c>> \in mail
    /\ mail' = mail \ {<<"cancel", c>>}
    /\ IF Mine(c)
         THEN row' = [row EXCEPT !.cancel = TRUE] /\ fresh' = TRUE
         ELSE UNCHANGED <<row, fresh>>
    /\ UNCHANGED <<w, taken, marks, up, crashes, job, reruns, hand>>

\* It reads a mark, at its start and on each tick. The row's write comes before the removal: a
\* stop between the two reads the mark again, and the second write changes nothing.
TakeMark(c) ==
    /\ up
    /\ c \in marks
    /\ Mine(c) \/ row.by = c
    /\ marks' = marks \ {c}
    /\ IF Break = "RemoveFirst"
         THEN hand' = hand \cup {c} /\ UNCHANGED <<row, fresh>>
         ELSE /\ UNCHANGED hand
              /\ IF Mine(c)
                   THEN row' = [row EXCEPT !.cancel = TRUE] /\ fresh' = TRUE
                   ELSE UNCHANGED <<row, fresh>>
    /\ UNCHANGED <<w, taken, mail, up, crashes, job, reruns>>

\* RemoveFirst alone: the row's write, a step after the removal.
WriteHand(c) ==
    /\ up
    /\ c \in hand
    /\ hand' = hand \ {c}
    /\ IF Mine(c)
         THEN row' = [row EXCEPT !.cancel = TRUE] /\ fresh' = TRUE
         ELSE UNCHANGED <<row, fresh>>
    /\ UNCHANGED <<w, taken, marks, mail, up, crashes, job, reruns>>

\* A mark that never met its caller's row goes once no ask of that caller can still be read. In
\* code that is an age, past the longest ask.
Prune(c) ==
    /\ up
    /\ c \in marks
    /\ row.by # c
    /\ Break = "DropUnmatched" \/ (w[c] = "gone" /\ MailOf(c) = {})
    /\ marks' = marks \ {c}
    /\ UNCHANGED <<w, taken, mail, up, crashes, row, job, reruns, hand, fresh>>

MayStart == ~row.cancel \/ Break = "StartCanceled"

Start ==
    /\ up
    /\ row.st = "queued"
    /\ MayStart
    /\ row' = [row EXCEPT !.st = "sent"]
    /\ job' = [job EXCEPT ![row.by] = "live"]
    /\ UNCHANGED <<w, taken, marks, mail, up, crashes, reruns, hand, fresh>>

\* A lost job of a kind safe to repeat runs once more.
Rerun ==
    /\ up
    /\ row.st = "sent"
    /\ job[row.by] = "lost"
    /\ reruns = 0
    /\ MayStart
    /\ job' = [job EXCEPT ![row.by] = "live"]
    /\ reruns' = 1
    /\ UNCHANGED <<w, taken, marks, mail, up, crashes, row, hand, fresh>>

\* The cancel is worked off: nothing sent ends the row, a live job is ended on its host.
Work ==
    /\ up
    /\ row.cancel
    /\ fresh \/ Break # "NoResume"
    /\ \/ /\ row.st = "queued"
          /\ row' = [row EXCEPT !.st = "ended"]
          /\ UNCHANGED job
       \/ /\ row.st = "sent"
          /\ job[row.by] = "live"
          /\ job' = [job EXCEPT ![row.by] = "canceled"]
          /\ UNCHANGED row
    /\ UNCHANGED <<w, taken, marks, mail, up, crashes, reruns, hand, fresh>>

\* The follow reads the job's end.
ReadEnd ==
    /\ up
    /\ row.st = "sent"
    /\ \/ job[row.by] \in {"ended", "canceled"}
       \/ job[row.by] = "lost" /\ (reruns = 1 \/ row.cancel)
    /\ row' = [row EXCEPT !.st = "ended"]
    /\ UNCHANGED <<w, taken, marks, mail, up, crashes, job, reruns, hand, fresh>>

\* An ended row gives its id up. In the code the next caller's first ask (`Runs.Follow.ask/2`)
\* takes the row's place; here the row goes first, in a step of its own.
Expire ==
    /\ up
    /\ row.st = "ended"
    /\ w[row.by] = "gone"
    /\ MailOf(row.by) = {}
    /\ row' = NoRow
    /\ fresh' = FALSE
    /\ UNCHANGED <<w, taken, marks, mail, up, crashes, job, reruns, hand>>

\* The job ends by itself, or its host loses it. Neither is sure to happen.
JobEnds(c) ==
    /\ job[c] = "live"
    /\ job' = [job EXCEPT ![c] = "ended"]
    /\ UNCHANGED <<w, taken, marks, mail, up, crashes, row, reruns, hand, fresh>>

JobLost(c) ==
    /\ job[c] = "live"
    /\ job' = [job EXCEPT ![c] = "lost"]
    /\ UNCHANGED <<w, taken, marks, mail, up, crashes, row, reruns, hand, fresh>>

\* The framework ends: what it had not read and what it held in memory are gone.
Crash ==
    /\ up
    /\ crashes < MaxCrashes
    /\ up' = FALSE
    /\ crashes' = crashes + 1
    /\ mail' = {}
    /\ hand' = {}
    /\ fresh' = FALSE
    /\ UNCHANGED <<w, taken, marks, row, job, reruns>>

Boot ==
    /\ ~up
    /\ up' = TRUE
    /\ UNCHANGED <<w, taken, marks, mail, crashes, row, job, reruns, hand, fresh>>

-----------------------------------------------------------------------------

Next ==
    \/ \E c \in Callers :
         \/ Ask(c) \/ AskAgain(c) \/ Trap(c) \/ AskCancel(c) \/ WrapperEnds(c) \/ Kill(c)
         \/ ReadRun(c) \/ ReadCancel(c) \/ TakeMark(c) \/ WriteHand(c) \/ Prune(c)
         \/ JobEnds(c) \/ JobLost(c)
    \/ Start \/ Rerun \/ Work \/ ReadEnd \/ Expire \/ Crash \/ Boot

\* The framework's steps and the trap's go on. A person's signals, a job's own end, a crash and
\* a row's expiry have no fairness, so no property rests on them.
Fairness ==
    /\ \A c \in Callers :
         /\ WF_vars(AskCancel(c)) /\ WF_vars(WrapperEnds(c))
         /\ WF_vars(ReadRun(c)) /\ WF_vars(ReadCancel(c))
         /\ WF_vars(TakeMark(c)) /\ WF_vars(WriteHand(c)) /\ WF_vars(Prune(c))
    /\ WF_vars(Start) /\ WF_vars(Rerun) /\ WF_vars(Work) /\ WF_vars(ReadEnd) /\ WF_vars(Boot)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------

TypeOK ==
    /\ w \in [Callers -> {"new", "live", "marked", "waits", "gone"}]
    /\ taken \subseteq Callers
    /\ marks \subseteq Callers
    /\ mail \subseteq ({"run", "cancel"} \X Callers)
    /\ up \in BOOLEAN
    /\ crashes \in 0..MaxCrashes
    /\ row \in [by : Callers \cup {0}, st : {"none", "queued", "sent", "ended"}, cancel : BOOLEAN]
    /\ job \in [Callers -> {"none", "live", "lost", "ended", "canceled"}]
    /\ reruns \in 0..1
    /\ hand \subseteq Callers
    /\ fresh \in BOOLEAN

\* A cancel reaches only the run of the caller that asked it: no other run, no later run under
\* the same id, and none whose wrapper was only killed.
OnlyAsked ==
    /\ row.cancel => row.by \in taken
    /\ \A c \in Callers : job[c] = "canceled" => c \in taken

\* Once the row holds the cancel, no job of it starts or runs again.
NoStartOnceKept ==
    [][\A c \in Callers :
         (row.cancel /\ row.by = c /\ job[c] # "live") => job'[c] # "live"]_vars

\* Once the trap's first step ran, the run's job comes to its end for good.
CancelTaken == \A c \in Callers : (c \in taken) ~> [](job[c] # "live")

\* No mark stays for ever.
MarksGo == \A c \in Callers : <>[](c \notin marks)

=============================================================================
