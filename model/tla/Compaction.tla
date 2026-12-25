----------------------------- MODULE Compaction -----------------------------
(***************************************************************************)
(* An agent's compaction, readable while it runs (F-884): the agent row's  *)
(* `compacting` field, and what a reader of the row says of it: "running", *)
(* "none" or "unknown".                                                    *)
(*                                                                         *)
(* The evidence is a read of what the session shows now: an interactive    *)
(* session's pane, which `Sessions` looks at every `look:` ms for a menu   *)
(* and a lost login already, or a headless session's stream, which         *)
(* `Stream` folds. A read is of one start of the agent and answers         *)
(* "compacting", "other" (the session shows something else) or "failed"    *)
(* (it could not be read, or shows what names neither). Its answer is      *)
(* applied later, when the session may have moved on.                      *)
(*                                                                         *)
(* Claude Code's hooks are modeled beside it: a `PreCompact` post at a     *)
(* start and a `PostCompact` post at a success alone, each lost, late or   *)
(* doubled, and a `PreCompact` with no compaction of the session's own (a  *)
(* subagent's, or one made ahead in the background). The design takes no   *)
(* state from them; Break = "Hooks" does, and fails.                       *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Sessions             the look's read of a running row's pane, the     *)
(*                        write of its answer, the settle that sees a      *)
(*                        process gone, its start on a file with rows, a   *)
(*                        start's row;                                     *)
(*   Sessions.Compaction  of/2, what a reader says of a row (Shown), and   *)
(*                        seen/4, what a look's answer writes (Apply);     *)
(*   Stream, Stream.Fold  a headless session's `compacting`: its lines, a  *)
(*                        read that fails, and a start on a file with rows.*)
(*                                                                         *)
(* Left abstract: the clock (a look is a fair step, not every 5 s), the    *)
(* start time and the trigger the field carries, the row's other fields,   *)
(* the cue (the row's write sends it), several agents (each has its own    *)
(* row and one read at a time). A move is a stop and a start: MoveOrResume.*)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_Compaction_<value>.cfg that TLC must fail:                      *)
(*   Hooks        the row is written from the hooks' posts, not from reads *)
(*                (EndSeen: a late or stray start; Settles, in             *)
(*                Break_Compaction_HooksEnd.cfg: a lost or no end post);   *)
(*   LateRead     a read of an earlier start is applied to this one        *)
(*                (OwnStart);                                              *)
(*   KeepAtStart  a new start keeps the row's field (OwnStart);            *)
(*   KeepAtGone   a reader does not ask whether the row runs (NotGone);    *)
(*   KeepAtBoot   a restart of the framework keeps "running" though        *)
(*                nothing was read since (SeenThisLife);                   *)
(*   KeepAtFailed a failed read leaves "running" (Settles).                *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxStarts,  \* starts of the agent: a resume or a move is the next one
    MaxBoots,   \* restarts of the framework's tree
    MaxRuns,    \* compactions in the whole life
    MaxPosts,   \* hook posts in flight at once
    Break       \* "none", or the rule removed

VARIABLES
    start,    \* the agent's current start
    alive,    \* that start's process runs
    phase,    \* what the session does: "compacting" or "other"
    broken,   \* the session cannot be read now (a pane unrecognized, a server gone)
    runs,     \* compactions begun
    up,       \* the framework's tree runs
    boots,    \* restarts of it
    status,   \* the row's status: "running" or "gone", as the settle last saw it
    field,    \* the row's field: [v |-> "none" | "running" | "unknown", start |-> n]
    read,     \* the read in flight: [v |-> answer or "idle", start |-> n]
    posts,    \* hook posts in flight, as counts: [pre |-> n, post |-> n]
    seen,     \* ghost: the last answer applied for this start in this life of the tree
    goneSeen  \* ghost: the framework saw this start's process gone

vars == <<start, alive, phase, broken, runs, up, boots, status, field, read, posts, seen,
          goneSeen>>

Idle == [v |-> "idle", start |-> 0]
Field(v) == [v |-> v, start |-> start]
Hooks == Break = "Hooks"

\* What a reader of the row says (`Compaction.of/2`): nothing of a start that is not the
\* row's own, and nothing of a row that does not run.
Shown ==
    IF field.start # start /\ Break \notin {"LateRead", "KeepAtStart"} THEN "none"
    ELSE IF status # "running" /\ Break # "KeepAtGone" THEN "none"
    ELSE field.v

Init ==
    /\ start = 1 /\ alive = TRUE /\ phase = "other" /\ broken = FALSE /\ runs = 0
    /\ up = TRUE /\ boots = 0 /\ status = "running"
    /\ field = [v |-> "none", start |-> 1] /\ read = Idle
    /\ posts = [pre |-> 0, post |-> 0]
    /\ seen = "nothing" /\ goneSeen = FALSE

\* ---- Claude Code ----

Post(kind, n) == [posts EXCEPT ![kind] = @ + n]
Room(n) == posts.pre + posts.post + n <= MaxPosts

\* A compaction begins. Its `PreCompact` is posted, posted twice, or lost.
Begin ==
    /\ alive /\ phase = "other" /\ runs < MaxRuns
    /\ phase' = "compacting" /\ runs' = runs + 1
    /\ \E n \in 0..2 : Room(n) /\ posts' = Post("pre", n)
    /\ UNCHANGED <<start, alive, broken, up, boots, status, field, read, seen, goneSeen>>

\* A `PreCompact` with no compaction of this session's own.
Stray ==
    /\ alive /\ runs < MaxRuns /\ Room(1)
    /\ runs' = runs + 1 /\ posts' = Post("pre", 1)
    /\ UNCHANGED <<start, alive, phase, broken, up, boots, status, field, read, seen, goneSeen>>

\* It ends well: `PostCompact` is posted, posted twice, or lost.
Succeed ==
    /\ alive /\ phase = "compacting" /\ phase' = "other"
    /\ \E n \in 0..2 : Room(n) /\ posts' = Post("post", n)
    /\ UNCHANGED <<start, alive, broken, runs, up, boots, status, field, read, seen, goneSeen>>

\* It fails, is interrupted or is blocked: no hook says so.
Fail ==
    /\ alive /\ phase = "compacting" /\ phase' = "other"
    /\ UNCHANGED <<start, alive, broken, runs, up, boots, status, field, read, posts, seen,
                   goneSeen>>

Die ==
    /\ alive /\ alive' = FALSE /\ phase' = "other"
    /\ UNCHANGED <<start, broken, runs, up, boots, status, field, read, posts, seen, goneSeen>>

\* The session's screen or stream becomes unreadable, or readable again.
Blur ==
    /\ broken' = ~broken
    /\ UNCHANGED <<start, alive, phase, runs, up, boots, status, field, read, posts, seen,
                   goneSeen>>

\* ---- the framework ----

\* A look reads what the session shows now, for the start the row names.
Look ==
    /\ up /\ status = "running" /\ read = Idle
    /\ read' = [v |-> IF broken \/ ~alive THEN "failed" ELSE phase, start |-> start]
    /\ UNCHANGED <<start, alive, phase, broken, runs, up, boots, status, field, posts, seen,
                   goneSeen>>

Written(v) ==
    CASE v = "compacting" -> Field("running")
      [] v = "other" -> Field("none")
      [] v = "failed" -> IF field.v = "running" /\ field.start = start /\ Break # "KeepAtFailed"
                         THEN Field("unknown") ELSE field

\* The look's answer is written, for the start it read alone.
Apply ==
    /\ up /\ read # Idle /\ read' = Idle
    /\ LET own == read.start = start /\ status = "running" IN
       /\ field' = IF (own \/ Break = "LateRead") /\ ~Hooks THEN Written(read.v) ELSE field
       /\ seen' = IF own THEN read.v ELSE seen
    /\ UNCHANGED <<start, alive, phase, broken, runs, up, boots, status, posts, goneSeen>>

\* A post reaches the framework, at any later time; a tree that is down loses it.
Arrive(kind) ==
    /\ posts[kind] > 0 /\ posts' = [posts EXCEPT ![kind] = @ - 1]
    /\ field' = IF Hooks /\ up THEN Field(IF kind = "pre" THEN "running" ELSE "none") ELSE field
    /\ UNCHANGED <<start, alive, phase, broken, runs, up, boots, status, read, seen, goneSeen>>

\* The settle sees the process gone.
SeeGone ==
    /\ up /\ ~alive /\ status = "running"
    /\ status' = "gone" /\ goneSeen' = TRUE
    /\ UNCHANGED <<start, alive, phase, broken, runs, up, boots, field, read, posts, seen>>

\* A resume, or a move's: the row of a process seen gone starts again.
MoveOrResume ==
    /\ up /\ status = "gone" /\ start < MaxStarts
    /\ start' = start + 1 /\ alive' = TRUE /\ phase' = "other" /\ status' = "running"
    /\ field' = IF Break = "KeepAtStart" THEN field ELSE [v |-> "none", start |-> start + 1]
    /\ seen' = "nothing" /\ goneSeen' = FALSE
    /\ UNCHANGED <<broken, runs, up, boots, read, posts>>

\* The tree goes down: a read in flight is lost with it.
Down ==
    /\ up /\ boots < MaxBoots
    /\ up' = FALSE /\ boots' = boots + 1 /\ read' = Idle
    /\ UNCHANGED <<start, alive, phase, broken, runs, status, field, posts, seen, goneSeen>>

\* It comes up: what a row said was running is not known until a read of this life says so.
Up ==
    /\ ~up /\ up' = TRUE /\ seen' = "nothing"
    /\ field' = IF field.v = "running" /\ Break # "KeepAtBoot"
                THEN [field EXCEPT !.v = "unknown"] ELSE field
    /\ UNCHANGED <<start, alive, phase, broken, runs, boots, status, read, posts, goneSeen>>

Next ==
    \/ Begin \/ Stray \/ Succeed \/ Fail \/ Die \/ Blur
    \/ Look \/ Apply \/ SeeGone \/ MoveOrResume \/ Down \/ Up
    \/ \E kind \in {"pre", "post"} : Arrive(kind)

\* The framework's own steps are fair. Claude Code's are not: a compaction may never end.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Look) /\ WF_vars(Apply) /\ WF_vars(SeeGone) /\ WF_vars(Up)

-----------------------------------------------------------------------------

Answers == {"compacting", "other", "failed"}

TypeOK ==
    /\ start \in 1..MaxStarts /\ alive \in BOOLEAN /\ phase \in {"compacting", "other"}
    /\ broken \in BOOLEAN /\ runs \in 0..MaxRuns /\ up \in BOOLEAN /\ boots \in 0..MaxBoots
    /\ status \in {"running", "gone"}
    /\ field \in [v : {"none", "running", "unknown"}, start : 1..MaxStarts]
    /\ read \in [v : Answers, start : 1..MaxStarts] \cup {Idle}
    /\ posts \in [pre : 0..MaxPosts, post : 0..MaxPosts]
    /\ seen \in Answers \cup {"nothing"} /\ goneSeen \in BOOLEAN

\* A compaction whose end was read is not shown running. The tree's readers read while it is up.
EndSeen == up /\ Shown = "running" => seen # "other"

\* What is shown running was read of this start, never of an earlier one.
OwnStart == Shown = "running" => field.start = start /\ (up => seen # "nothing")

\* What is shown running was read since the tree came up.
SeenThisLife == up /\ Shown = "running" => seen # "nothing"

\* A process seen gone compacts nothing.
NotGone == goneSeen => Shown # "running"

\* One that is over, or whose session can no longer be read, does not stay shown as running: it
\* reads ended or unknown, or another compaction runs.
Over == phase # "compacting" \/ broken \/ ~alive
Settles == [](Shown = "running" /\ Over => <>(Shown # "running" \/ ~Over))

\* A compaction that goes on where it can be read is shown.
Appears == <>[](phase = "compacting" /\ ~broken /\ alive) => <>[](Shown = "running")

=============================================================================
