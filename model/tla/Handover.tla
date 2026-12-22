------------------------------ MODULE Handover ------------------------------
(***************************************************************************)
(* The handover queue (F-788): the app declares the Claude Code release   *)
(* and, per agent, the model it wants, and the framework hands its main    *)
(* sessions over one at a time, each at a safe moment. Models these        *)
(* modules of CodingAgentFramework:                                        *)
(*   Handover the queue, a part with its own table: one row per agent the *)
(*            app names in `agents` (any other takes no part), its state  *)
(*            `current` (it runs what is wanted), `waiting` (with the      *)
(*            reason, left abstract), `handing_over`, `done` or `failed`. *)
(*            Those in `first` go first, in turn; those in `last` only    *)
(*            once every other one is done, in turn; the rest in any      *)
(*            order between. The next one begins only once the one before *)
(*            reported the wanted release and model. A failure holds the  *)
(*            rest until a person releases it. A name in both lists, or   *)
(*            one not in `agents`, is refused at the start by a pure      *)
(*            check, so no queue holds one (an ASSUME each);               *)
(*   Mover    the refresh (Move.tla's Refresh), abstract here: its act is *)
(*            refused at its stop (a turn began, a draft, a row sending), *)
(*            or its new process comes up and reports the wanted release  *)
(*            and model, or it goes back to the old program (`back`) or   *)
(*            is left down (`failed`);                                     *)
(*   the safe moment, abstract: per agent, its reads say safe now or not  *)
(*            (`safe`), from cues: the session file idle, no open         *)
(*            subagent, background command, tool call or `run_delegate`,  *)
(*            no row sending, no dialog or ask, the input box empty. It   *)
(*            waits on them with no deadline and no force: an always-busy *)
(*            main stays `waiting`. The waiting state is the queue's row, *)
(*            not the agent's `move` column, so Mailbox delivers to it     *)
(*            meanwhile (Move.tla's refresh starts from phase `idle`).    *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Agents,       \* the agents named in the app's `agents`
    First,        \* the app's `first`: a sequence of agents
    Last,         \* the app's `last`: a sequence of agents
    MaxRefusals,  \* refused stops per agent
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "TwoAtOnce",        \* an agent begins while another one's act runs
    "EarlyNext",        \* an agent counts done once its new process is up, before it reported
    "GoOnAfterFailure", \* a failure does not hold the rest
    "AnyOrder",         \* `first` and `last` are not kept
    "LastEarly"         \* one in `last` begins before every other one is done
}

Range(s) == {s[i] : i \in DOMAIN s}
Firsts == Range(First)
Lasts == Range(Last)

ASSUME Break \in Breaks /\ MaxRefusals \in Nat
ASSUME First \in Seq(Agents) /\ Last \in Seq(Agents)
ASSUME Cardinality(Firsts) = Len(First) /\ Cardinality(Lasts) = Len(Last)
ASSUME Firsts \cap Lasts = {}

Index(s, a) == CHOOSE i \in DOMAIN s : s[i] = a

\* The agents that must be settled before a begins, as the design orders them.
Before(a) ==
    IF a \in Firsts THEN {First[i] : i \in 1..(Index(First, a) - 1)}
    ELSE IF a \in Lasts THEN (Agents \ Lasts) \cup {Last[i] : i \in 1..(Index(Last, a) - 1)}
    ELSE Firsts

\* The order the queue keeps (the Breaks lose part of it).
Kept(a) ==
    CASE Break = "AnyOrder" -> {}
      [] Break = "LastEarly" /\ a \in Lasts -> {Last[i] : i \in 1..(Index(Last, a) - 1)}
      [] OTHER -> Before(a)

VARIABLES
    st,        \* agent -> "current", "waiting", "handing_over", "done", "failed"
    act,       \* agent -> its refresh: "none", "open", "up" (new process up, not reported),
               \*          "moved" (reported the wanted), "back" (the way back), "failed"
    safe,      \* agent -> its safe moment's reads say safe now
    refusals,  \* agent -> refused stops so far
    held       \* failed agents a person has not released

vars == <<st, act, safe, refusals, held>>

\* An agent that no longer holds the queue: it runs what is wanted, or it failed and a person
\* released it.
Settled(b) == st[b] \in {"current", "done"} \/ (st[b] = "failed" /\ b \notin held)

\* Its act runs: begun and not yet reported or ended.
Running(b) == act[b] \in {"open", "up"}

-----------------------------------------------------------------------------
\* The facts at the start: an agent whose status line reports the wanted release and model is
\* current, and nothing is done for it.
Init ==
    /\ st \in [Agents -> {"current", "waiting"}]
    /\ act = [a \in Agents |-> "none"]
    /\ safe = [a \in Agents |-> FALSE]
    /\ refusals = [a \in Agents |-> 0]
    /\ held = {}

\* A cue: one of its reads changes, the turn ends or begins, a draft is typed, and so on.
Cue(a) ==
    /\ safe' = [safe EXCEPT ![a] = ~@]
    /\ UNCHANGED <<st, act, refusals, held>>

\* Its turn, at a safe moment: no failure held, everyone before it settled, no other act running.
Begin(a) ==
    /\ st[a] = "waiting" /\ safe[a]
    /\ held = {} \/ Break = "GoOnAfterFailure"
    /\ \A b \in Kept(a) : Settled(b)
    /\ (~\E b \in Agents : st[b] = "handing_over") \/ Break = "TwoAtOnce"
    /\ st' = [st EXCEPT ![a] = "handing_over"]
    /\ act' = [act EXCEPT ![a] = "open"]
    /\ UNCHANGED <<safe, refusals, held>>

\* The refresh's stop refused it: the act settles as not begun and the agent waits again.
Refused(a) ==
    /\ act[a] = "open" /\ refusals[a] < MaxRefusals
    /\ act' = [act EXCEPT ![a] = "none"]
    /\ st' = [st EXCEPT ![a] = "waiting"]
    /\ refusals' = [refusals EXCEPT ![a] = @ + 1]
    /\ safe' = [safe EXCEPT ![a] = FALSE]
    /\ UNCHANGED held

\* The old process is gone and the new one is up.
Up(a) ==
    /\ act[a] = "open"
    /\ act' = [act EXCEPT ![a] = "up"]
    /\ UNCHANGED <<st, safe, refusals, held>>

\* Its status line reports the wanted release and model.
Reported(a) ==
    /\ act[a] = "up"
    /\ act' = [act EXCEPT ![a] = "moved"]
    /\ UNCHANGED <<st, safe, refusals, held>>

\* The new start failed or reported another: back on the old program, or left down.
Fails(a) ==
    /\ act[a] \in {"open", "up"}
    /\ \E r \in {"back", "failed"} : act' = [act EXCEPT ![a] = r]
    /\ UNCHANGED <<st, safe, refusals, held>>

\* The queue reads the act: done once the wanted release and model were reported (under
\* EarlyNext once the new process is up).
Done(a) ==
    /\ st[a] = "handing_over"
    /\ act[a] = "moved" \/ (Break = "EarlyNext" /\ act[a] = "up")
    /\ st' = [st EXCEPT ![a] = "done"]
    /\ UNCHANGED <<act, safe, refusals, held>>

\* A failed act fails the agent and holds the rest (under EarlyNext an agent counted done may
\* fail later; under GoOnAfterFailure the rest do not wait for its release).
Failed(a) ==
    /\ st[a] \in {"handing_over", "done"} /\ act[a] \in {"back", "failed"}
    /\ st' = [st EXCEPT ![a] = "failed"]
    /\ held' = held \cup {a}
    /\ UNCHANGED <<act, safe, refusals>>

\* A person releases a failure: the rest go on, and the failed agent stays as it is.
Release(a) ==
    /\ a \in held
    /\ held' = held \ {a}
    /\ UNCHANGED <<st, act, safe, refusals>>

Next ==
    \E a \in Agents :
        \/ Cue(a) \/ Begin(a) \/ Refused(a) \/ Up(a) \/ Reported(a) \/ Fails(a)
        \/ Done(a) \/ Failed(a) \/ Release(a)

\* Checked where each agent's safe moment comes back (a main always busy stays waiting, as it
\* should); the Mover and the queue take their own steps.
Fairness ==
    \A a \in Agents :
        /\ WF_vars(~safe[a] /\ Cue(a))
        /\ SF_vars(Begin(a))
        /\ WF_vars(Refused(a) \/ Up(a) \/ Fails(a)) /\ WF_vars(Reported(a) \/ Fails(a))
        /\ WF_vars(Done(a)) /\ WF_vars(Failed(a))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ st \in [Agents -> {"current", "waiting", "handing_over", "done", "failed"}]
    /\ act \in [Agents -> {"none", "open", "up", "moved", "back", "failed"}]
    /\ safe \in [Agents -> BOOLEAN]
    /\ refusals \in [Agents -> 0..MaxRefusals]
    /\ held \subseteq Agents

\* One agent at a time: at most one refresh runs, from its call to its report or its end.
OneAtATime == Cardinality({a \in Agents : Running(a)}) <= 1

\* An agent is done only once it reported the wanted release and model.
DoneIsVerified == \A a \in Agents : st[a] = "done" => act[a] = "moved"

\* An agent begins only once every agent before it is settled: `first` in turn, `last` after
\* every other one.
OrderKept ==
    [][\A a \in Agents : (act[a] # "open" /\ act'[a] = "open") =>
                           \A b \in Before(a) : Settled(b)]_vars

\* A failure holds the rest: nothing begins until a person released it.
FailureHolds ==
    [][\A a \in Agents : (act[a] # "open" /\ act'[a] = "open") => held = {}]_vars

\* The queue ends: every agent runs what is wanted, or a failure holds it for a person.
QueueEnds == <>(held # {} \/ \A a \in Agents : st[a] \in {"current", "done"})
=============================================================================
