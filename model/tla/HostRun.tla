------------------------------ MODULE HostRun ------------------------------
(***************************************************************************)
(* A heavy command of an agent on another host, run there under a lease of *)
(* the instance's Scheduler (F-891, unit 10). The command's wrapper asks   *)
(* its node's own listener. The ask crosses as a fact, and the answer      *)
(* crosses back as an order. The rules:                                    *)
(*                                                                         *)
(* 1. The node stores the run's row, with the wrapper's pid and start      *)
(*    time, and the fact `run` in one commit. The same process that asks   *)
(*    again joins its row.                                                 *)
(* 2. The instance stores the row, and a process there asks the Scheduler  *)
(*    under the run's id. After a restart it asks again under that id, for *)
(*    each row that is open and has no answer.                             *)
(* 3. The answer is an order. The node stores it, and then says it to the  *)
(*    wrapper. A wrapper that is told `granted` becomes the command, so    *)
(*    the pid and its start time stay the same.                            *)
(* 4. The node says `run_over` once that process is gone, and at nothing   *)
(*    else: not at the end of its connection, which ends as the command    *)
(*    begins. It reads the process on an interval and as the node starts.  *)
(* 5. Only `run_over` releases the lease, or a person who removes the      *)
(*    host. A host that is silent, however long, releases none. Its        *)
(*    command has no timeout, so nobody can know that it ended.            *)
(* 6. Each order has the pid and the start time too. When a node has a new *)
(*    store, the instance writes the order of each open row again. So the  *)
(*    node has the row again and watches the process, though it lost it.   *)
(* 7. A person may pass over a fact. A `run` that was passed over is       *)
(*    refused, and a `run_over` still counts.                              *)
(* 8. An order names the options of the run that the instance took. When   *)
(*    it lacks one that the wrapper asked for, as from an instance of an   *)
(*    older release, the node says no to the wrapper, whatever the order   *)
(*    says. The wrapper names its options at each ask, so a lost store of  *)
(*    the node changes nothing here.                                       *)
(*                                                                         *)
(* The agent is not here: that it ends is one reason more for its command  *)
(* to end. On a host with no scope for each agent the command may outlive  *)
(* it, and the lease then stays with the command.                          *)
(*                                                                         *)
(* Models CodingAgentFramework.Runs.HostRuns and Runs.HostAsker on the     *)
(* instance, and Runs.NodeRuns, NodeAsker and NodePlug on the node.        *)
(*                                                                         *)
(* What it abstracts. That orders and facts come once and in turn, and may *)
(* come late, is Link.tla's: a cut is a step that does not come yet. A     *)
(* restart of the node changes nothing but what it holds in memory, so it  *)
(* is only the break NodeForgets. A restart of its host ends the wrapper   *)
(* too. The Scheduler's queue, and that one id has one lease, are          *)
(* Schedule.tla's. Room and the host's beat are Pool.tla's (the shape      *)
(* "own" has rule 5 there). That a pid with its start time names one       *)
(* process is the host's promise.                                          *)
(*                                                                         *)
(* Fairness: every step of the framework, a beat that comes back, and the  *)
(* end of a wait unless `Patient`. None for a restart, a lost store, a     *)
(* silent host, a person, or the end of a command.                         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostRun_<value>.cfg that TLC must fail.                         *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxRestarts,  \* restarts of the instance
    MaxWipes,     \* times the node's store is lost
    MaxSilences,  \* times the host is silent past every bound
    MayPass,      \* TRUE: a person may pass over a fact
    MayRemove,    \* TRUE: a person may remove the host
    Patient,      \* TRUE: the wrapper's wait has no end, to see that each ask is answered
    Break

Breaks == {
    "none",
    "NodeForgets",    \* a node that starts again does not know its runs
    "CutIsOver",      \* the end of the wrapper's connection is taken for the end of its process
    "SilenceFrees",   \* a lease is released once its host was silent past the pool's bound
    "LostFrees",      \* the instance releases a host's leases when the node's store was lost
    "LostUnwatched",  \* it does not write the orders again for a new store
    "AskedOnce",      \* a restart of the instance does not ask the Scheduler again
    "RemovalKeeps",   \* a removal leaves the run's row as it is
    "PassedIsSilent", \* nobody tells the wrapper that its ask was passed over
    "OptionUnsaid"    \* the node does not see that an order lacks an option
}

ASSUME /\ Break \in Breaks /\ {MaxRestarts, MaxWipes, MaxSilences} \subseteq Nat
       /\ {MayPass, MayRemove, Patient} \subseteq BOOLEAN

VARIABLES
    wrap,    \* the process: "asks", "runs" (it is the command) or "over"
    \* The node.
    row,     \* "none", "open", "granted", "refused" or "over"
    asked,   \* the fact `run`: "none", "sent", "applied" or "lost" with the store
    ended,   \* the fact `run_over`, the same
    hello,   \* the node has a new store, and the instance does not know it yet
    \* The instance.
    ord,     \* the order `run`: "none", "sent" or "over"
    mine,    \* its row: "none", "open" or "over"
    ans,     \* the answer in it: "none", "granted" or "refused"
    lease,   \* "none", "queued" (in memory), "held" or "released"
    out,     \* the host was removed
    \* The world, and bounds.
    beat,    \* FALSE: the host has been silent past every bound
    lacks,   \* TRUE: the wrapper asked for an option that the instance does not know. It never changes
    restarts, wipes, silences

node == <<row, asked, ended, hello>>
inst == <<ord, mine, ans, lease, out>>
bounds == <<lacks, restarts, wipes, silences>>
vars == <<wrap, node, inst, beat, bounds>>

Init ==
    /\ wrap = "asks" /\ row = "none" /\ asked = "none" /\ ended = "none" /\ hello = FALSE
    /\ ord = "none" /\ mine = "none" /\ ans = "none" /\ lease = "none" /\ out = FALSE
    /\ beat = TRUE /\ lacks \in BOOLEAN /\ restarts = 0 /\ wipes = 0 /\ silences = 0

-----------------------------------------------------------------------------
\* The wrapper and the node.

\* Rule 1. After a lost store the same process asks as if for the first time.
Ask ==
    /\ wrap = "asks" /\ row = "none" /\ asked # "sent" /\ row' = "open" /\ asked' = "sent"
    /\ UNCHANGED <<wrap, ended, hello, inst, beat, bounds>>

\* Rules 3 and 6. An order for a run that the node does not know makes its row.
TakeOrder ==
    /\ ord = "sent" /\ ~out /\ ~hello /\ ord' = "over"
    /\ row' = IF row \in {"none", "open"} THEN (IF ans = "none" THEN "open" ELSE ans) ELSE row
    /\ UNCHANGED <<wrap, asked, ended, hello, mine, ans, lease, out, beat, bounds>>

\* Rule 8. An order that only gives a place in the queue shows it sooner, which is as a GiveUp here.
Unkept == lacks /\ Break # "OptionUnsaid"

Start ==
    /\ wrap = "asks" /\ row = "granted" /\ ~Unkept /\ wrap' = "runs"
    /\ UNCHANGED <<node, inst, beat, bounds>>

HearNo ==
    /\ wrap = "asks" /\ (row = "refused" \/ (row = "granted" /\ Unkept)) /\ wrap' = "over"
    /\ UNCHANGED <<node, inst, beat, bounds>>

\* The wait ends, or the wrapper is killed, with or without its agent.
GiveUp ==
    /\ wrap = "asks" /\ ~Patient /\ wrap' = "over"
    /\ UNCHANGED <<node, inst, beat, bounds>>

Exit ==
    /\ wrap = "runs" /\ wrap' = "over"
    /\ UNCHANGED <<node, inst, beat, bounds>>

\* Rule 4.
SeeOver ==
    /\ row \in {"open", "granted", "refused"}
    /\ wrap = "over" \/ (Break = "CutIsOver" /\ wrap = "runs")
    /\ row' = "over" /\ ended' = "sent"
    /\ UNCHANGED <<wrap, asked, hello, inst, beat, bounds>>

\* The break alone: a restart that keeps the store changes nothing here.
Forget ==
    /\ Break = "NodeForgets" /\ row # "none" /\ wrap = "runs" /\ row' = "none"
    /\ UNCHANGED <<wrap, asked, ended, hello, inst, beat, bounds>>

\* What the instance had not applied is lost, and so is an order with no outcome.
Wipe ==
    /\ wipes < MaxWipes /\ wipes' = wipes + 1 /\ row' = "none" /\ hello' = TRUE
    /\ asked' = IF asked = "sent" THEN "lost" ELSE asked
    /\ ended' = IF ended = "sent" THEN "lost" ELSE ended
    /\ ord' = IF ord = "sent" THEN "over" ELSE ord
    /\ UNCHANGED <<wrap, mine, ans, lease, out, beat, lacks, restarts, silences>>

-----------------------------------------------------------------------------
\* The instance. The hello comes before any fact of the new store.

\* Rule 2. A run that is known has its order again. One that is over has no process that could ask.
ApplyRun ==
    /\ asked = "sent" /\ ~out /\ ~hello /\ asked' = "applied"
    /\ CASE mine = "none" -> mine' = "open" /\ UNCHANGED <<ans, ord>>
         [] mine = "open" -> ord' = "sent" /\ UNCHANGED <<mine, ans>>
         [] OTHER -> ans' = "refused" /\ ord' = "sent" /\ UNCHANGED mine
    /\ UNCHANGED <<wrap, row, ended, hello, lease, out, beat, bounds>>

\* Rule 7.
PassRun ==
    /\ MayPass /\ asked = "sent" /\ ~out /\ ~hello /\ mine = "none" /\ asked' = "applied"
    /\ mine' = "over" /\ ans' = "refused"
    /\ ord' = IF Break = "PassedIsSilent" THEN ord ELSE "sent"
    /\ UNCHANGED <<wrap, row, ended, hello, lease, out, beat, bounds>>

\* `run_over` comes after its `run`. Passed over or not, it says that the process is gone.
ApplyOver ==
    /\ ended = "sent" /\ asked # "sent" /\ ~out /\ ~hello /\ ended' = "applied" /\ mine' = "over"
    /\ UNCHANGED <<wrap, row, asked, hello, ord, ans, lease, out, beat, bounds>>

\* Rule 6.
Hello ==
    /\ hello /\ ~out /\ hello' = FALSE
    /\ mine' = IF Break = "LostFrees" /\ mine = "open" THEN "over" ELSE mine
    /\ ord' = IF mine = "open" /\ Break \notin {"LostUnwatched", "LostFrees"} THEN "sent" ELSE ord
    /\ UNCHANGED <<wrap, row, asked, ended, ans, lease, out, beat, bounds>>

AskScheduler ==
    /\ mine = "open" /\ ans = "none" /\ lease = "none" /\ lease' = "queued"
    /\ Break = "AskedOnce" => restarts = 0
    /\ UNCHANGED <<wrap, node, ord, mine, ans, out, beat, bounds>>

\* The Scheduler's own step. The run may have ended meanwhile.
Grant ==
    /\ lease = "queued" /\ beat /\ lease' = "held"
    /\ UNCHANGED <<wrap, node, ord, mine, ans, out, beat, bounds>>

\* A quiet window, a hold, a deadline.
Refuse ==
    /\ lease = "queued" /\ mine = "open" /\ lease' = "released"
    /\ ans' = "refused" /\ ord' = "sent"
    /\ UNCHANGED <<wrap, node, mine, out, beat, bounds>>

\* The grant's row and the order are two commits.
Answer ==
    /\ lease = "held" /\ mine = "open" /\ ans = "none" /\ ans' = "granted" /\ ord' = "sent"
    /\ UNCHANGED <<wrap, node, mine, lease, out, beat, bounds>>

\* Rule 5: the request is taken back, or the lease's owner answers that it ended.
Release ==
    /\ mine = "over" /\ lease \in {"queued", "held"} /\ lease' = "released"
    /\ UNCHANGED <<wrap, node, ord, mine, ans, out, beat, bounds>>

ReleaseLost ==
    /\ Break = "SilenceFrees" /\ ~beat /\ lease = "held" /\ lease' = "released"
    /\ UNCHANGED <<wrap, node, ord, mine, ans, out, beat, bounds>>

Restart ==
    /\ restarts < MaxRestarts /\ restarts' = restarts + 1
    /\ lease' = IF lease = "queued" THEN "none" ELSE lease
    /\ UNCHANGED <<wrap, node, ord, mine, ans, out, beat, lacks, wipes, silences>>

Remove ==
    /\ MayRemove /\ ~out /\ out' = TRUE /\ ord' = "over"
    /\ mine' = IF mine = "open" /\ Break # "RemovalKeeps" THEN "over" ELSE mine
    /\ UNCHANGED <<wrap, node, ans, lease, beat, bounds>>

Silent ==
    /\ beat /\ silences < MaxSilences /\ beat' = FALSE /\ silences' = silences + 1
    /\ UNCHANGED <<wrap, node, inst, lacks, restarts, wipes>>

Beat ==
    /\ ~beat /\ beat' = TRUE
    /\ UNCHANGED <<wrap, node, inst, bounds>>

-----------------------------------------------------------------------------

Framework ==
    \/ Ask \/ TakeOrder \/ Start \/ HearNo \/ GiveUp \/ SeeOver \/ ApplyRun \/ ApplyOver \/ Hello
    \/ AskScheduler \/ Grant \/ Answer \/ Release \/ Beat

Next ==
    \/ Framework \/ Exit \/ Forget \/ Wipe \/ PassRun \/ Refuse \/ ReleaseLost \/ Restart \/ Remove
    \/ Silent

Spec == Init /\ [][Next]_vars /\ WF_vars(Framework)

TypeOK ==
    /\ wrap \in {"asks", "runs", "over"}
    /\ row \in {"none", "open", "granted", "refused", "over"}
    /\ {asked, ended} \subseteq {"none", "sent", "applied", "lost"}
    /\ ord \in {"none", "sent", "over"} /\ mine \in {"none", "open", "over"}
    /\ ans \in {"none", "granted", "refused"}
    /\ lease \in {"none", "queued", "held", "released"}
    /\ {hello, out, beat, lacks} \subseteq BOOLEAN

\* While the command lives its lease is held, unless a person removed the host. So none starts
\* without one either.
LeaseCoversRun == wrap = "runs" => lease = "held" \/ out

\* No command runs without an option that its caller asked for.
NoneLost == lacks => wrap # "runs"

\* Once the process is gone, its lease goes: none stays for good.
LeaseEnds == wrap = "over" ~> lease \in {"none", "released"}

\* Nor does one stay after a removal, whatever the process does.
RemovalFrees == out ~> lease \in {"none", "released"}

\* Each ask is answered: the wrapper runs its command, or ends.
Served == wrap = "asks" ~> wrap # "asks" \/ out

=============================================================================
