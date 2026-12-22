------------------------------ MODULE Handover ------------------------------
(***************************************************************************)
(* The handover queue (F-788): the app declares the Claude Code release   *)
(* and, per agent, the model it wants (the target), and the framework      *)
(* hands its main sessions over one at a time, each at a safe moment.      *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Handover the queue, a part with its own table: one row per agent the *)
(*            app names in `agents` (any other takes no part), its state  *)
(*            `current` (its facts read what is wanted), `waiting` (with  *)
(*            the reason, left abstract), `handing_over`, `done` or       *)
(*            `failed`. Those in `first` go first, in turn; those in      *)
(*            `last` only once every other one is settled, in turn; the   *)
(*            rest in any order between. The next one begins only once    *)
(*            the one before reported the wanted release and model. A     *)
(*            failure holds the rest until a person releases it. A name   *)
(*            in both lists, or one not in `agents`, is refused at the    *)
(*            start by a pure check, so no queue holds one (an ASSUME     *)
(*            each). Its row is written first (`handing_over`, a new      *)
(*            attempt), then the Mover is asked for the act, claimed under *)
(*            agent, target and attempt: asked again after a restart or   *)
(*            an unknown answer, and stored once;                          *)
(*   the app  restarts the queue's node at any time, with the same target *)
(*            or a new one. The same target keeps every row, a failure and *)
(*            its hold included: a restart never releases or retries one. *)
(*            A new target lets an open act finish on its own target,     *)
(*            then judges each agent again by its facts, and the old      *)
(*            target's holds end;                                          *)
(*   the facts each agent's running release and model (`runs`): not read *)
(*            (`Unread`, also when it does not run), an old one (0), or a *)
(*            target's. They change without the queue too: a person or   *)
(*            its parent starts it, running what the app's launch gives.  *)
(*            An agent not read is `waiting` with that reason, never       *)
(*            `current`, and the queue never starts it. A `done` or        *)
(*            `failed` row is not judged again by later facts under the    *)
(*            same target: the row's facts show the difference, and only   *)
(*            a new target judges it again;                                *)
(*   Mover    the refresh (Move.tla's Refresh), abstract here: its stop    *)
(*            refused (a turn began, a draft, a row sending), or its new  *)
(*            process up and then reporting what was wanted, or back on    *)
(*            the old program (`back`) or left down (`failed`);            *)
(*   the safe moment, abstract: per agent, its reads say safe now or not  *)
(*            (`safe`), from cues: the session file idle, no open         *)
(*            subagent, background command or tool call (`run_delegate`   *)
(*            is one), no row sending, no dialog the process waits on,    *)
(*            the input box empty. An ask through the framework's MCP     *)
(*            tool is none of these: it returns at once and its answer is  *)
(*            a row, so a main with an open question still hands over. It *)
(*            waits with no deadline and no force: an always-busy main    *)
(*            stays `waiting`. The waiting state is the queue's row, not  *)
(*            the agent's `move` column, so Mailbox delivers to it         *)
(*            meanwhile (Move.tla's refresh starts from phase `idle`).    *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Agents,       \* the agents named in the app's `agents`
    First,        \* the app's `first`: a sequence of agents
    Last,         \* the app's `last`: a sequence of agents
    MaxRefusals,  \* refused stops per agent
    MaxTargets,   \* targets the app declares over the behavior, 1..MaxTargets in order
    MaxRestarts,  \* restarts of the app's node
    MaxOutside,   \* starts of an agent outside the queue
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "TwoAtOnce",        \* an agent begins while another one's act runs
    "EarlyNext",        \* an agent counts done once its new process is up, before it reported
    "GoOnAfterFailure", \* a failure does not hold the rest
    "AnyOrder",         \* `first` and `last` are not kept
    "LastEarly",        \* one in `last` begins before every other one is settled
    "SecondAct"         \* the ask after a restart or an unknown answer claims a second act
}

Range(s) == {s[i] : i \in DOMAIN s}
Firsts == Range(First)
Lasts == Range(Last)

ASSUME Break \in Breaks
ASSUME \A c \in {MaxRefusals, MaxRestarts, MaxOutside} : c \in Nat
ASSUME MaxTargets \in Nat \ {0}
ASSUME First \in Seq(Agents) /\ Last \in Seq(Agents)
ASSUME Cardinality(Firsts) = Len(First) /\ Cardinality(Lasts) = Len(Last)
ASSUME Firsts \cap Lasts = {}

Targets == 1..MaxTargets
\* Facts not read: integers only, since TLC compares the facts with the targets.
Unread == -1
Facts == {Unread, 0} \cup Targets

Index(s, a) == CHOOSE i \in DOMAIN s : s[i] = a

\* The agents that must be settled before a begins, as the design orders them.
Before(a) ==
    IF a \in Firsts THEN {First[i] : i \in 1..(Index(First, a) - 1)}
    ELSE IF a \in Lasts THEN (Agents \ Lasts) \cup {Last[i] : i \in 1..(Index(Last, a) - 1)}
    ELSE Firsts

\* The order the queue keeps (the Breaks lose part of it).
Ordered(a) ==
    CASE Break = "AnyOrder" -> {}
      [] Break = "LastEarly" /\ a \in Lasts -> {Last[i] : i \in 1..(Index(Last, a) - 1)}
      [] OTHER -> Before(a)

VARIABLES
    target,    \* the target the app declares now
    st,        \* agent -> "current", "waiting", "handing_over", "done", "failed"
    act,       \* agent -> its refresh: "none", "open", "up" (new process up, not reported),
               \*          "moved" (reported its target), "back" (the way back), "failed"
    actOn,     \* agent -> the target its act is on, or 0
    claims,    \* agent -> acts claimed for its attempt now (Acts' key: agent, target, attempt)
    asked,     \* agent -> the queue read the answer of its ask (its memory)
    safe,      \* agent -> its safe moment's reads say safe now
    refusals,  \* agent -> refused stops so far
    held,      \* failed agents a person has not released
    runs,      \* agent -> its facts: Unread (-1), 0 (an old release or model), or a target
    restarts,  \* restarts of the app's node so far
    outside    \* starts outside the queue so far

vars == <<target, st, act, actOn, claims, asked, safe, refusals, held, runs, restarts, outside>>

\* An agent no longer in the way: its facts read the target, it is done, or it failed and a
\* person released it.
Settled(b) == st[b] \in {"current", "done"} \/ (st[b] = "failed" /\ b \notin held)

\* Its act runs: claimed and not yet reported or ended.
Running(b) == act[b] \in {"open", "up"}

\* The state its facts give an agent that is not handing over.
Judged(r, t) == IF r = t THEN "current" ELSE "waiting"

-----------------------------------------------------------------------------
Init ==
    /\ target = 1
    /\ runs \in [Agents -> {Unread, 0, 1}]
    /\ st = [a \in Agents |-> Judged(runs[a], 1)]
    /\ act = [a \in Agents |-> "none"] /\ actOn = [a \in Agents |-> 0]
    /\ claims = [a \in Agents |-> 0] /\ asked = [a \in Agents |-> FALSE]
    /\ safe = [a \in Agents |-> FALSE]
    /\ refusals = [a \in Agents |-> 0]
    /\ held = {} /\ restarts = 0 /\ outside = 0

\* A cue: one of its reads changes, the turn ends or begins, a draft is typed, and so on.
Cue(a) ==
    /\ safe' = [safe EXCEPT ![a] = ~@]
    /\ UNCHANGED <<target, st, act, actOn, claims, asked, refusals, held, runs, restarts, outside>>

\* Its turn, at a safe moment, its facts read: no failure held, everyone before it settled, no
\* other agent handing over. The row is written first: a new attempt.
Begin(a) ==
    /\ st[a] = "waiting" /\ safe[a] /\ runs[a] # Unread
    /\ held = {} \/ Break = "GoOnAfterFailure"
    /\ \A b \in Ordered(a) : Settled(b)
    /\ (~\E b \in Agents : st[b] = "handing_over") \/ Break = "TwoAtOnce"
    /\ st' = [st EXCEPT ![a] = "handing_over"]
    /\ act' = [act EXCEPT ![a] = "none"] /\ actOn' = [actOn EXCEPT ![a] = 0]
    /\ claims' = [claims EXCEPT ![a] = 0] /\ asked' = [asked EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<target, safe, refusals, held, runs, restarts, outside>>

\* The ask of the Mover for the act: claimed once under its key, the same act answered to an
\* ask again; the answer may be lost (unknown), and the queue asks again. Under SecondAct an ask
\* again claims a second act.
Ask(a) ==
    /\ st[a] = "handing_over" /\ ~asked[a] /\ claims[a] < 2
    /\ IF claims[a] = 0 \/ Break = "SecondAct"
       THEN /\ claims' = [claims EXCEPT ![a] = @ + 1]
            /\ act' = [act EXCEPT ![a] = "open"] /\ actOn' = [actOn EXCEPT ![a] = target]
       ELSE UNCHANGED <<claims, act, actOn>>
    /\ \E heard \in BOOLEAN : asked' = [asked EXCEPT ![a] = heard]
    /\ UNCHANGED <<target, st, safe, refusals, held, runs, restarts, outside>>

\* The refresh's stop refused it: the act settles as not begun and the agent is judged again.
Refused(a) ==
    /\ act[a] = "open" /\ refusals[a] < MaxRefusals
    /\ act' = [act EXCEPT ![a] = "none"]
    /\ st' = [st EXCEPT ![a] = Judged(runs[a], target)]
    /\ refusals' = [refusals EXCEPT ![a] = @ + 1]
    /\ safe' = [safe EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<target, actOn, claims, asked, held, runs, restarts, outside>>

\* The old process is gone and the new one is up.
Up(a) ==
    /\ act[a] = "open"
    /\ act' = [act EXCEPT ![a] = "up"] /\ runs' = [runs EXCEPT ![a] = Unread]
    /\ UNCHANGED <<target, st, actOn, claims, asked, safe, refusals, held, restarts, outside>>

\* Its status line reports its act's target.
Reported(a) ==
    /\ act[a] = "up"
    /\ act' = [act EXCEPT ![a] = "moved"] /\ runs' = [runs EXCEPT ![a] = actOn[a]]
    /\ UNCHANGED <<target, st, actOn, claims, asked, safe, refusals, held, restarts, outside>>

\* The new start failed, died, reported another or nothing by its deadline: back on the old
\* program, or left down.
Fails(a) ==
    /\ act[a] \in {"open", "up"}
    /\ \/ act' = [act EXCEPT ![a] = "back"] /\ runs' = [runs EXCEPT ![a] = 0]
       \/ act' = [act EXCEPT ![a] = "failed"] /\ runs' = [runs EXCEPT ![a] = Unread]
    /\ UNCHANGED <<target, st, actOn, claims, asked, safe, refusals, held, restarts, outside>>

\* The queue reads the act: done once its target was reported (under EarlyNext once the new
\* process is up). An act on an old target leaves the agent judged by its facts.
Done(a) ==
    /\ st[a] = "handing_over"
    /\ act[a] = "moved" \/ (Break = "EarlyNext" /\ act[a] = "up")
    /\ st' = [st EXCEPT ![a] = IF actOn[a] = target THEN "done" ELSE Judged(runs[a], target)]
    /\ UNCHANGED <<target, act, actOn, claims, asked, safe, refusals, held, runs, restarts,
                   outside>>

\* A failed act on the target fails the agent and holds the rest (under EarlyNext an agent
\* counted done may fail later). One on an old target holds nothing.
Failed(a) ==
    /\ st[a] \in {"handing_over", "done"} /\ act[a] \in {"back", "failed"}
    /\ IF actOn[a] = target
       THEN st' = [st EXCEPT ![a] = "failed"] /\ held' = held \cup {a}
       ELSE st' = [st EXCEPT ![a] = Judged(runs[a], target)] /\ UNCHANGED held
    /\ UNCHANGED <<target, act, actOn, claims, asked, safe, refusals, runs, restarts, outside>>

\* A person releases a failure: the rest go on, and the failed agent stays as it is.
Release(a) ==
    /\ a \in held
    /\ held' = held \ {a}
    /\ UNCHANGED <<target, st, act, actOn, claims, asked, safe, refusals, runs, restarts,
                   outside>>

\* A person or its parent starts the agent, or it stops: its facts change, and a waiting or
\* current agent is judged again. Not while it hands over: its row is the Mover's then.
Outside(a) ==
    /\ outside < MaxOutside /\ st[a] # "handing_over"
    /\ outside' = outside + 1
    /\ \E r \in {Unread, 0, target} \ {runs[a]} :
         /\ runs' = [runs EXCEPT ![a] = r]
         /\ st' = [st EXCEPT ![a] = IF @ \in {"waiting", "current"} THEN Judged(r, target) ELSE @]
    /\ UNCHANGED <<target, act, actOn, claims, asked, safe, refusals, held, restarts>>

\* An agent handing over whose act is claimed keeps its row; any other is judged again.
Rejudged(a, t) ==
    IF st[a] = "handing_over" /\ claims[a] > 0 THEN st[a] ELSE Judged(runs[a], t)

\* The app's node restarts, with the same target or the next one. The queue's memory goes: it
\* asks again. A new target judges again every agent with no claimed act, and ends the old
\* target's holds; the same one keeps every row.
Restart ==
    /\ restarts < MaxRestarts /\ restarts' = restarts + 1
    /\ asked' = [a \in Agents |-> FALSE]
    /\ \E t \in {target, target + 1} \cap Targets :
         /\ target' = t
         /\ IF t = target
            THEN UNCHANGED <<st, held>>
            ELSE /\ st' = [a \in Agents |-> Rejudged(a, t)]
                 /\ held' = {}
    /\ UNCHANGED <<act, actOn, claims, safe, refusals, runs, outside>>

Next ==
    \/ Restart
    \/ \E a \in Agents :
         \/ Cue(a) \/ Begin(a) \/ Ask(a) \/ Refused(a) \/ Up(a) \/ Reported(a) \/ Fails(a)
         \/ Done(a) \/ Failed(a) \/ Release(a) \/ Outside(a)

\* Checked where each agent's safe moment comes back (a main always busy stays waiting, as it
\* should); the queue asks and reads, and the Mover settles its acts. A person's release, a
\* restart and a start outside the queue are not fair.
Fairness ==
    \A a \in Agents :
        /\ WF_vars(~safe[a] /\ Cue(a))
        /\ SF_vars(Begin(a))
        /\ WF_vars(Ask(a))
        /\ WF_vars(Refused(a) \/ Up(a) \/ Fails(a)) /\ WF_vars(Reported(a) \/ Fails(a))
        /\ WF_vars(Done(a)) /\ WF_vars(Failed(a))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ target \in Targets
    /\ st \in [Agents -> {"current", "waiting", "handing_over", "done", "failed"}]
    /\ act \in [Agents -> {"none", "open", "up", "moved", "back", "failed"}]
    /\ actOn \in [Agents -> {0} \cup Targets]
    /\ claims \in [Agents -> 0..2] /\ asked \in [Agents -> BOOLEAN]
    /\ safe \in [Agents -> BOOLEAN]
    /\ refusals \in [Agents -> 0..MaxRefusals]
    /\ held \subseteq Agents /\ runs \in [Agents -> Facts]
    /\ restarts \in 0..MaxRestarts /\ outside \in 0..MaxOutside

\* One agent at a time: at most one refresh runs, from its claim to its report or its end.
OneAtATime == Cardinality({a \in Agents : Running(a)}) <= 1

\* One act per attempt, however often the queue asks (Acts' key: agent, target, attempt).
OneActPerAttempt == \A a \in Agents : claims[a] <= 1

\* An agent is done only once it reported the target declared now.
DoneIsVerified == \A a \in Agents : st[a] = "done" => (act[a] = "moved" /\ actOn[a] = target)

\* An agent is current only when its facts read the target now.
CurrentIsRead == \A a \in Agents : st[a] = "current" => runs[a] = target

Begins(a) == st[a] # "handing_over" /\ st'[a] = "handing_over"

\* The queue never starts an agent whose facts are not read.
NoStartUnread == [][\A a \in Agents : Begins(a) => runs[a] # Unread]_vars

\* An agent begins only once every agent before it is settled: `first` in turn, `last` after
\* every other one.
OrderKept == [][\A a \in Agents : Begins(a) => \A b \in Before(a) : Settled(b)]_vars

\* A failure holds the rest: nothing begins until a person released it.
FailureHolds == [][\A a \in Agents : Begins(a) => held = {}]_vars

\* A restart with the same target never releases a failure or tries it again.
RestartKeepsFailures ==
    [][(restarts' # restarts /\ target' = target) =>
         (held' = held /\ \A a \in Agents : st[a] = "failed" => st'[a] = "failed")]_vars

\* An agent that waits on facts not read: its own, or those of one before it.
OnUnread(a) ==
    st[a] = "waiting" /\ \E b \in Before(a) \cup {a} : st[b] = "waiting" /\ runs[b] = Unread

\* The queue ends: a failure holds it for a person, or every agent is settled or waits on facts
\* not read. Release is not fair, so a hold may stay for ever.
QueueEnds == <>[](held # {} \/ \A a \in Agents : Settled(a) \/ OnUnread(a))
=============================================================================
