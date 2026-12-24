------------------------------ MODULE CueMerge ------------------------------
(***************************************************************************)
(* A part's checks, merged (F-860). A writer writes, then cues the part;  *)
(* each cue is one message in the part's mailbox, and a check reads the   *)
(* state afresh. The bug: a part ran one whole check per message, so cues *)
(* that came faster than a check ended grew its mailbox without bound,    *)
(* one full check after another. Merged, a check that starts takes every  *)
(* cue queued before its first read, and a cue that comes after that read *)
(* stays queued and brings one more check. No cue is lost and no delay is *)
(* added.                                                                  *)
(*                                                                         *)
(* "Read" is the check's first read. A write after it counts as not read, *)
(* even when a later read of the same check would see it: the check may   *)
(* have decided on what it read first.                                     *)
(*                                                                         *)
(* A check that took its cues and then could not read (the `Watch` did    *)
(* not answer, a restart's cut not yet taken, a busy store) leaves a      *)
(* bounded timer that brings another check. Unmerged, the next queued cue *)
(* made up for it by chance; merged, nothing else is left.                *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Store.Queued   take/1, which takes every copy of a message queued,   *)
(*                  and again/4, the bounded timer after a failed check;  *)
(*   the parts that merge their cues with it: Limits, AbsentMains,        *)
(*                  Recoveries, StuckBackgrounds, Interventions,          *)
(*                  HooksSilent, LoginEvents and Scheduler (their         *)
(*                  `:check`), Delegates (its cue and its `:deadline`,    *)
(*                  one settle, and its `:seats`), Prompts (`:read`),     *)
(*                  Feeds (`:wake`), Mains (`:settle`), Records           *)
(*                  (`:events`), Reconnects (`:try`), and Usage (each cue *)
(*                  alike: `:stream`, or one account's `{:transcripts,    *)
(*                  account}`). Mains, Records, Usage, Scheduler,         *)
(*                  Prompts, Interventions, HooksSilent and Delegates'    *)
(*                  `:seats` use `again/4`; Delegates' settle brings a    *)
(*                  skipped one again by its one wake, Feeds a refused    *)
(*                  read by `:busy_over`, LoginEvents a skipped check by  *)
(*                  its `retry:`, and Reconnects a failed pass by its own *)
(*                  bounded tick;                                         *)
(*   any writer     (Sessions, Transcripts, Stream, Intake, …): a write,  *)
(*                  then a cue the part takes through `Cues`;              *)
(*   a part's own cue (Limits' `send(self(), :check)` after a mark): a    *)
(*                  write and its cue, as any writer's.                    *)
(*                                                                         *)
(* Left abstract: the state as a count of its writes; the mailbox as a    *)
(* count of cues (they are all alike); a call (`check/2`) as a check that *)
(* takes no cue and answers its caller; the timer's length.                *)
(*                                                                         *)
(* Break "TakeAfterRead" (the cues are taken at the check's end, so one   *)
(* that came after the read is dropped) and "FailForgets" (a failed check *)
(* leaves nothing) break Covered.                                          *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxWrites,  \* the writes in all
    MaxFails,   \* the failed checks in all
    MaxCalls,   \* the calls in all
    Break       \* "none", or the bug checked

VARIABLES
    writes,   \* the writes so far
    queue,    \* the cues in the part's mailbox
    phase,    \* the check: "idle", "taken" (its cues taken), "read" (its first read made)
    at,       \* the writes the running check's first read saw
    seen,     \* the writes the last check that read saw
    timer,    \* a bounded timer is armed: it brings one check
    fails,    \* the failed checks in all
    calls     \* the calls in all

vars == <<writes, queue, phase, at, seen, timer, fails, calls>>

-----------------------------------------------------------------------------

Init ==
    /\ writes = 0
    /\ queue = 0
    /\ phase = "idle"
    /\ at = 0
    /\ seen = 0
    /\ timer = FALSE
    /\ fails = 0
    /\ calls = 0

\* A writer's step, or the part's own: one write, then its cue.
Write ==
    /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ queue' = queue + 1
    /\ UNCHANGED <<phase, at, seen, timer, fails, calls>>

\* A check starts on a cue or on its timer, and takes every cue queued (`Queued.take/1`).
Take ==
    /\ phase = "idle"
    /\ queue > 0 \/ timer
    /\ phase' = "taken"
    /\ queue' = IF Break = "TakeAfterRead" THEN queue - (IF queue > 0 THEN 1 ELSE 0) ELSE 0
    /\ timer' = FALSE
    /\ UNCHANGED <<writes, at, seen, fails, calls>>

\* Its first read: the state as the writes so far left it.
Read ==
    /\ phase = "taken"
    /\ phase' = "read"
    /\ at' = writes
    /\ UNCHANGED <<writes, queue, seen, timer, fails, calls>>

\* It could not read: it ends, and arms the bounded timer (`Queued.again/4`).
Fail ==
    /\ phase = "taken"
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ phase' = "idle"
    /\ timer' = (Break # "FailForgets")
    /\ UNCHANGED <<writes, queue, at, seen, calls>>

\* It ends. With the bug, it takes the cues only now, the ones after its read too.
End ==
    /\ phase = "read"
    /\ phase' = "idle"
    /\ seen' = at
    /\ queue' = IF Break = "TakeAfterRead" THEN 0 ELSE queue
    /\ UNCHANGED <<writes, at, timer, fails, calls>>

\* A call (`check/2`): a whole check between two messages, which takes no cue.
Call ==
    /\ phase = "idle"
    /\ calls < MaxCalls
    /\ calls' = calls + 1
    /\ seen' = writes
    /\ UNCHANGED <<writes, queue, phase, at, timer, fails>>

Next ==
    \/ Write
    \/ Take
    \/ Read
    \/ Fail
    \/ End
    \/ Call

\* The part takes each message in time; a failure is the environment's, so it has no fairness.
Spec == Init /\ [][Next]_vars /\ WF_vars(Take) /\ WF_vars(Read) /\ WF_vars(End)

-----------------------------------------------------------------------------

TypeOK ==
    /\ writes \in 0..MaxWrites
    /\ queue \in 0..MaxWrites
    /\ phase \in {"idle", "taken", "read"}
    /\ at \in 0..MaxWrites
    /\ seen \in 0..MaxWrites
    /\ timer \in BOOLEAN
    /\ fails \in 0..MaxFails
    /\ calls \in 0..MaxCalls

\* A check never reads a write that was not made.
NoFuture == seen <= writes /\ at <= writes

\* Between checks, every write was read, or something still brings a check: a cue or the timer.
Covered == phase = "idle" => (seen = writes \/ queue > 0 \/ timer)

\* Once the writes stop, the mailbox empties and the last check read them all: the queue does
\* not grow without bound.
Drains == <>[](queue = 0 /\ phase = "idle" /\ seen = writes)

=============================================================================
