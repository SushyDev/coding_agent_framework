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
(*            the old program (`back`) or left down (`failed`). Its begin *)
(*            may be lost (LostBegin, Move.tla's BeginLost): the act stays *)
(*            open with no move on the row, until the begin lands late or *)
(*            the Mover's own sweep settles it as not begun. The queue    *)
(*            never ends an act itself;                                   *)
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
EXTENDS Integers, FiniteSets

CONSTANTS
    Agents,       \* the agents named in the app's `agents`, as integers
    First,        \* the app's `first`, as a set: its order is the agents' numeric order
    Last,         \* the app's `last`, as a set, in the same order
    MaxRefusals,  \* refused stops per agent
    MaxTargets,   \* targets the app declares over the behavior, 1..MaxTargets in order
    MaxRestarts,  \* restarts of the app's node
    MaxOutside,   \* starts of an agent outside the queue
    MaxRetries,   \* a person's retries of failed agents
    LostBegin,    \* the Mover's begin of a refresh may be lost (counted with the refusals)
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "TwoAtOnce",        \* an agent begins while another one's act runs
    "EarlyNext",        \* an agent counts done once its new process is up, before it reported
    "GoOnAfterFailure", \* a failure does not hold the rest
    "AnyOrder",         \* `first` and `last` are not kept
    "LastEarly",        \* one in `last` begins before every other one is settled
    "SecondAct",        \* the ask after a restart or an unknown answer claims a second act
    "PassDrops",        \* a pass also drops the agent: a passed waiting agent never begins
    "RetryKeepsHold",   \* a retry judges the agent again but keeps its hold
    "RetryOldAttempt",  \* the hand-over after a retry claims under the old attempt's key
    "PassStillHolds",   \* the order Begin keeps ignores `passed`: a pass frees no one
    "NoSweep"           \* an act whose begin was lost is settled by no one
}

\* A list is a set in numeric order, since a .cfg holds no sequence. The code keeps the order
\* the app declares.
Firsts == First
Lasts == Last

ASSUME Break \in Breaks
ASSUME \A c \in {MaxRefusals, MaxRestarts, MaxOutside, MaxRetries} : c \in Nat
ASSUME MaxTargets \in Nat \ {0}
ASSUME LostBegin \in BOOLEAN
ASSUME Agents \subseteq Nat /\ First \subseteq Agents /\ Last \subseteq Agents
ASSUME Firsts \cap Lasts = {}

Targets == 1..MaxTargets
\* Facts not read: integers only, since TLC compares the facts with the targets.
Unread == -1
Facts == {Unread, 0} \cup Targets

\* The agents of a list that come before a in it.
Earlier(list, a) == {b \in list : b < a}

\* The agents that must be settled before a begins, as the design orders them.
Before(a) ==
    IF a \in Firsts THEN Earlier(Firsts, a)
    ELSE IF a \in Lasts THEN (Agents \ Lasts) \cup Earlier(Lasts, a)
    ELSE Firsts

\* The order the queue keeps (the Breaks lose part of it).
Ordered(a) ==
    CASE Break = "AnyOrder" -> {}
      [] Break = "LastEarly" /\ a \in Lasts -> Earlier(Lasts, a)
      [] OTHER -> Before(a)

VARIABLES
    target,    \* the target the app declares now
    st,        \* agent -> "current", "waiting", "handing_over", "done", "failed"
    act,       \* agent -> its refresh: "none", "open", "lost" (its begin answered unknown),
               \*          "up" (new process up, not reported), "moved" (reported its target),
               \*          "back" (the way back), "failed"
    actOn,     \* agent -> the target its act is on, or 0
    claims,    \* agent -> acts claimed for its attempt now (Acts' key: agent, target, attempt)
    asked,     \* agent -> the queue read the answer of its ask (its memory)
    safe,      \* agent -> its safe moment's reads say safe now
    refusals,  \* agent -> refused stops so far
    held,      \* failed agents a person has not released
    runs,      \* agent -> its facts: Unread (-1), 0 (an old release or model), or a target
    restarts,  \* restarts of the app's node so far
    outside,   \* starts outside the queue so far
    passed,    \* agents a person passed (`passed` on the row): no longer before any other
    retries,   \* a person's retries so far
    fresh      \* ghost: agent -> the act on its row was claimed in its attempt now

\* What only a person's pass and retry change, and the attempt's own ghost.
pvars == <<passed, retries, fresh>>

vars == <<target, st, act, actOn, claims, asked, safe, refusals, held, runs, restarts, outside,
          pvars>>

\* An agent no longer in the way: its facts read the target, it is done, or a person passed it
\* (a released failure is a passed one).
Settled(b) == st[b] \in {"current", "done"} \/ b \in passed

\* Its act runs: claimed and not yet reported or ended. A lost begin may still land.
Running(b) == act[b] \in {"open", "lost", "up"}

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
    /\ passed = {} /\ retries = 0 /\ fresh = [a \in Agents |-> FALSE]

\* A cue: one of its reads changes, the turn ends or begins, a draft is typed, and so on.
Cue(a) ==
    /\ safe' = [safe EXCEPT ![a] = ~@]
    /\ UNCHANGED <<target, st, act, actOn, claims, asked, refusals, held, runs, restarts, outside,
                   pvars>>

\* Its turn, at a safe moment, its facts read: no failure held, everyone before it settled, no
\* other agent handing over. A passed agent is still handed over (under PassDrops it is not).
\* The row is written first: a new attempt, with no act claimed yet (under RetryOldAttempt a
\* hand-over after a retry or a refusal keeps the old attempt's key and its act).
Begin(a) ==
    /\ st[a] = "waiting" /\ safe[a] /\ runs[a] # Unread
    /\ held = {} \/ Break = "GoOnAfterFailure"
    /\ \A b \in Ordered(a) : IF Break = "PassStillHolds" THEN st[b] \in {"current", "done"}
                                                         ELSE Settled(b)
    /\ (~\E b \in Agents : st[b] = "handing_over") \/ Break = "TwoAtOnce"
    /\ a \notin passed \/ Break # "PassDrops"
    /\ st' = [st EXCEPT ![a] = "handing_over"]
    /\ fresh' = [fresh EXCEPT ![a] = FALSE]
    /\ IF Break = "RetryOldAttempt"
       THEN UNCHANGED <<act, actOn, claims>>
       ELSE /\ act' = [act EXCEPT ![a] = "none"] /\ actOn' = [actOn EXCEPT ![a] = 0]
            /\ claims' = [claims EXCEPT ![a] = 0]
    /\ asked' = [asked EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<target, safe, refusals, held, runs, restarts, outside, passed, retries>>

\* The ask of the Mover for the act: claimed once under its key, the same act answered to an
\* ask again; the answer may be lost (unknown), and the queue asks again. Under SecondAct an ask
\* again claims a second act.
Ask(a) ==
    /\ st[a] = "handing_over" /\ ~asked[a] /\ claims[a] < 2
    /\ IF claims[a] = 0 \/ Break = "SecondAct"
       THEN /\ claims' = [claims EXCEPT ![a] = @ + 1]
            /\ act' = [act EXCEPT ![a] = "open"] /\ actOn' = [actOn EXCEPT ![a] = target]
            /\ fresh' = [fresh EXCEPT ![a] = TRUE]
       ELSE UNCHANGED <<claims, act, actOn, fresh>>
    /\ \E heard \in BOOLEAN : asked' = [asked EXCEPT ![a] = heard]
    /\ UNCHANGED <<target, st, safe, refusals, held, runs, restarts, outside, passed, retries>>

\* The refresh's stop refused it: the act settles as not begun and the agent is judged again.
Refused(a) ==
    /\ act[a] = "open" /\ refusals[a] < MaxRefusals
    /\ act' = [act EXCEPT ![a] = "none"]
    /\ st' = [st EXCEPT ![a] = Judged(runs[a], target)]
    /\ refusals' = [refusals EXCEPT ![a] = @ + 1]
    /\ safe' = [safe EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<target, actOn, claims, asked, held, runs, restarts, outside, pvars>>

\* The Mover's begin of the act answers unknown: nothing is on the agent's row yet, and the
\* Mover does not settle the act on that answer. Counted with the refusals, as a try that began
\* nothing.
Lost(a) ==
    /\ LostBegin /\ act[a] = "open" /\ refusals[a] < MaxRefusals
    /\ act' = [act EXCEPT ![a] = "lost"]
    /\ refusals' = [refusals EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<target, st, actOn, claims, asked, safe, held, runs, restarts, outside, pvars>>

\* Sessions takes the lost begin late, before its deadline: the refresh runs as asked.
Lands(a) ==
    /\ act[a] = "lost"
    /\ act' = [act EXCEPT ![a] = "open"]
    /\ UNCHANGED <<target, st, actOn, claims, asked, safe, refusals, held, runs, restarts,
                   outside, pvars>>

\* The Mover's sweep (Move.tla's Swept): past the begin's deadline with no move of it on the
\* row, the act settles as not begun, and the queue reads it as a refused stop: the agent is
\* judged again. Under NoSweep no one settles it, and the queue waits on it for ever.
Swept(a) ==
    /\ act[a] = "lost" /\ Break # "NoSweep"
    /\ act' = [act EXCEPT ![a] = "none"]
    /\ st' = [st EXCEPT ![a] = Judged(runs[a], target)]
    /\ safe' = [safe EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<target, actOn, claims, asked, refusals, held, runs, restarts, outside, pvars>>

\* The old process is gone and the new one is up.
Up(a) ==
    /\ act[a] = "open"
    /\ act' = [act EXCEPT ![a] = "up"] /\ runs' = [runs EXCEPT ![a] = Unread]
    /\ UNCHANGED <<target, st, actOn, claims, asked, safe, refusals, held, restarts, outside,
                   pvars>>

\* Its status line reports its act's target.
Reported(a) ==
    /\ act[a] = "up"
    /\ act' = [act EXCEPT ![a] = "moved"] /\ runs' = [runs EXCEPT ![a] = actOn[a]]
    /\ UNCHANGED <<target, st, actOn, claims, asked, safe, refusals, held, restarts, outside,
                   pvars>>

\* The new start failed, died, reported another or nothing by its deadline: back on the old
\* program, or left down.
Fails(a) ==
    /\ act[a] \in {"open", "up"}
    /\ \/ act' = [act EXCEPT ![a] = "back"] /\ runs' = [runs EXCEPT ![a] = 0]
       \/ act' = [act EXCEPT ![a] = "failed"] /\ runs' = [runs EXCEPT ![a] = Unread]
    /\ UNCHANGED <<target, st, actOn, claims, asked, safe, refusals, held, restarts, outside,
                   pvars>>

\* The queue reads the act: done once its target was reported (under EarlyNext once the new
\* process is up). An act on an old target leaves the agent judged by its facts.
Done(a) ==
    /\ st[a] = "handing_over"
    /\ act[a] = "moved" \/ (Break = "EarlyNext" /\ act[a] = "up")
    /\ st' = [st EXCEPT ![a] = IF actOn[a] = target THEN "done" ELSE Judged(runs[a], target)]
    /\ UNCHANGED <<target, act, actOn, claims, asked, safe, refusals, held, runs, restarts,
                   outside, pvars>>

\* A failed act on the target fails the agent and holds the rest (under EarlyNext an agent
\* counted done may fail later). A passed agent that fails again is a new failure: it holds
\* again and is no longer passed. One on an old target holds nothing.
Failed(a) ==
    /\ st[a] \in {"handing_over", "done"} /\ act[a] \in {"back", "failed"}
    /\ IF actOn[a] = target
       THEN /\ st' = [st EXCEPT ![a] = "failed"] /\ held' = held \cup {a}
            /\ passed' = passed \ {a}
       ELSE /\ st' = [st EXCEPT ![a] = Judged(runs[a], target)]
            /\ UNCHANGED <<held, passed>>
    /\ UNCHANGED <<target, act, actOn, claims, asked, safe, refusals, runs, restarts, outside,
                   retries, fresh>>

\* A person retries a failed agent (`Handover.retry/3`): it is judged again by its facts, its
\* hold and its pass end, so it stands before the others again, and its next Begin is a new
\* attempt. One left down reads not running, so it waits until someone resumes it. Under
\* RetryKeepsHold its hold stays.
Retry(a) ==
    /\ st[a] = "failed" /\ retries < MaxRetries
    /\ retries' = retries + 1
    /\ st' = [st EXCEPT ![a] = Judged(runs[a], target)]
    /\ held' = IF Break = "RetryKeepsHold" THEN held ELSE held \ {a}
    /\ passed' = passed \ {a}
    /\ UNCHANGED <<target, act, actOn, claims, asked, safe, refusals, runs, restarts, outside,
                   fresh>>

\* A person passes a failed or waiting agent (`Handover.pass/3`): its hold ends and it no longer
\* stands before any other agent. Nothing else changes: a failed one stays failed, a waiting one
\* is still handed over when its turn is safe. A pass of a passed agent changes nothing.
Pass(a) ==
    /\ st[a] \in {"failed", "waiting"} /\ a \notin passed
    /\ passed' = passed \cup {a}
    /\ held' = held \ {a}
    /\ UNCHANGED <<target, st, act, actOn, claims, asked, safe, refusals, runs, restarts, outside,
                   retries, fresh>>

\* A person or its parent starts the agent, or it stops: its facts change, and a waiting or
\* current agent is judged again. Not while it hands over: its row is the Mover's then.
Outside(a) ==
    /\ outside < MaxOutside /\ st[a] # "handing_over"
    /\ outside' = outside + 1
    /\ \E r \in {Unread, 0, target} \ {runs[a]} :
         /\ runs' = [runs EXCEPT ![a] = r]
         /\ st' = [st EXCEPT ![a] = IF @ \in {"waiting", "current"} THEN Judged(r, target) ELSE @]
    /\ UNCHANGED <<target, act, actOn, claims, asked, safe, refusals, held, restarts, pvars>>

\* An agent handing over whose act is claimed keeps its row; any other is judged again.
Rejudged(a, t) ==
    IF st[a] = "handing_over" /\ claims[a] > 0 THEN st[a] ELSE Judged(runs[a], t)

\* The app's node restarts, with the same target or the next one. The queue's memory goes: it
\* asks again. A new target judges again every agent with no claimed act, and ends the old
\* target's holds and passes; the same one keeps every row, its holds and its passes.
Restart ==
    /\ restarts < MaxRestarts /\ restarts' = restarts + 1
    /\ asked' = [a \in Agents |-> FALSE]
    /\ \E t \in {target, target + 1} \cap Targets :
         /\ target' = t
         /\ IF t = target
            THEN UNCHANGED <<st, held, passed>>
            ELSE /\ st' = [a \in Agents |-> Rejudged(a, t)]
                 /\ held' = {} /\ passed' = {}
    /\ UNCHANGED <<act, actOn, claims, safe, refusals, runs, outside, retries, fresh>>

Next ==
    \/ Restart
    \/ \E a \in Agents :
         \/ Cue(a) \/ Begin(a) \/ Ask(a) \/ Refused(a) \/ Up(a) \/ Reported(a) \/ Fails(a)
         \/ Lost(a) \/ Lands(a) \/ Swept(a)
         \/ Done(a) \/ Failed(a) \/ Retry(a) \/ Pass(a) \/ Outside(a)

\* Checked where each agent's safe moment comes back (a main always busy stays waiting, as it
\* should); the queue asks and reads, and the Mover settles its acts. A person's retry and pass,
\* a restart and a start outside the queue are not fair.
Fairness ==
    \A a \in Agents :
        /\ WF_vars(~safe[a] /\ Cue(a))
        /\ SF_vars(Begin(a))
        /\ WF_vars(Ask(a))
        /\ WF_vars(Refused(a) \/ Up(a) \/ Fails(a)) /\ WF_vars(Reported(a) \/ Fails(a))
        /\ WF_vars(Done(a)) /\ WF_vars(Failed(a)) /\ WF_vars(Swept(a))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ target \in Targets
    /\ st \in [Agents -> {"current", "waiting", "handing_over", "done", "failed"}]
    /\ act \in [Agents -> {"none", "open", "lost", "up", "moved", "back", "failed"}]
    /\ actOn \in [Agents -> {0} \cup Targets]
    /\ claims \in [Agents -> 0..2] /\ asked \in [Agents -> BOOLEAN]
    /\ safe \in [Agents -> BOOLEAN]
    /\ refusals \in [Agents -> 0..MaxRefusals]
    /\ held \subseteq Agents /\ runs \in [Agents -> Facts]
    /\ restarts \in 0..MaxRestarts /\ outside \in 0..MaxOutside
    /\ passed \subseteq Agents /\ retries \in 0..MaxRetries /\ fresh \in [Agents -> BOOLEAN]

\* A hold is a failure's: a retry ends it with the failure.
HoldIsFailure == \A a \in held : st[a] = "failed"

\* A failure or a hand-over done is read from an act claimed in the agent's attempt now, never
\* from an earlier attempt's act.
OwnAttempt == \A a \in Agents : st[a] \in {"done", "failed"} /\ act[a] # "none" => fresh[a]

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

\* A restart with the same target never releases a failure, tries it again or drops a pass; a
\* new target ends every pass.
RestartKeepsFailures ==
    [][restarts' # restarts =>
         IF target' = target
         THEN /\ held' = held /\ passed' = passed
              /\ \A a \in Agents : st[a] = "failed" => st'[a] = "failed"
         ELSE passed' = {}]_vars

\* A passed agent that waits is still handed over once it may begin: its facts read, no hold,
\* every agent before it settled. Under PassDrops it waits for ever.
PassedGoesOn ==
    \A a \in Agents :
        (/\ a \in passed /\ st[a] = "waiting" /\ runs[a] # Unread /\ held = {}
         /\ \A b \in Before(a) : Settled(b))
        ~> (\/ st[a] # "waiting" \/ a \notin passed \/ runs[a] = Unread \/ held # {}
            \/ \E b \in Before(a) : ~Settled(b))

\* An agent that waits on facts not read: its own, or those of one before it that is not passed
\* (a pass frees the agents behind it).
OnUnread(a) ==
    /\ st[a] = "waiting"
    /\ \E b \in (Before(a) \ passed) \cup {a} : st[b] = "waiting" /\ runs[b] = Unread

\* The queue ends: a failure holds it for a person, or every agent is settled or waits on facts
\* not read. A retry and a pass are not fair, so a hold may stay for ever.
QueueEnds == <>[](held # {} \/ \A a \in Agents : Settled(a) \/ OnUnread(a))
=============================================================================
