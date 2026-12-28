-------------------------------- MODULE Scope --------------------------------
(***************************************************************************)
(* A held agent's scope unit, and a start of its name while that unit is   *)
(* still loaded (F-695). On a host whose `scope` is `:systemd_user`, each  *)
(* hold runs in a scope of its own, named by the holder's directory and    *)
(* the agent's name. The scope stays loaded while any process is in it.    *)
(* An agent can start children that outlive it, such as a dev server. Its  *)
(* scope then stays loaded after the agent and its dtach master ended, and *)
(* `systemd-run` refuses every later start of the name.                    *)
(*                                                                         *)
(* A start first settles the scope. It reads the unit, the name's socket,  *)
(* the holder's record of the agent (pid and start time), whether that     *)
(* process runs, and the pids in the scope's cgroup. It stops the unit     *)
(* only when the record says the agent is gone, the socket is not live and *)
(* no dtach master of the name is in the scope. Then what is left in the   *)
(* scope is the ended session's children. A read that fails, or a scope    *)
(* with no record, is an unknown: nothing is stopped. A stop whose outcome *)
(* is not known is an unknown too, and the stop may or may not have run.   *)
(* After a stop, the hold goes on once; a unit loaded again by then        *)
(* refuses it.                                                             *)
(*                                                                         *)
(* A stop of the agent ends its program, and the same settle comes before  *)
(* the stop is answered (F-1016). So "stopped" says that no process of the *)
(* scope is left, and no unit. An outcome that is not known leaves the     *)
(* stop unknown, with what still lives, and the settle is tried again.     *)
(*                                                                         *)
(* Models CodingAgentFramework.Holder.Process (`settle_scope/3`: its read  *)
(* and its `systemctl --user stop`), CodingAgentFramework.Holder (the      *)
(* `{:scope_loaded, unit}` refusal of `hold/4`), and the step of           *)
(* CodingAgentFramework.Sessions' start and resume that settles the scope  *)
(* before the hold, and of its stop before the answer. A stop and a start  *)
(* of one name never run at once: Sessions refuses the second.             *)
(*                                                                         *)
(* One name. The agent's dtach master ends after the agent, never before.  *)
(* Children start only while the agent runs, and may end at any time or    *)
(* never. A scope with nothing in it is collected (`--collect`). The       *)
(* record is the holder's own file: a hold writes it, and nothing else     *)
(* removes it. A record lost before this unit (an older start cleared it   *)
(* at a refused hold) is an initial state.                                 *)
(*                                                                         *)
(* Fairness: a caller asks again (the Mover does until its deadline, a     *)
(* person at will); a read and a stop succeed infinitely often when tried  *)
(* infinitely often (strong); a hold and a not-loaded read are taken.      *)
(* Ends of the agent, its dtach and its children get none.                 *)
(*                                                                         *)
(* Break: "none" is the design. "StopLiveAgent" stops a loaded scope       *)
(* without reading its agent. "AlwaysRefuse" refuses every loaded scope,   *)
(* as F-573 did. "TellsEarly" answers a stop once the program is gone, as  *)
(* before F-1016. "UnknownIsDone" answers it when the settle's outcome is  *)
(* not known. Each has a Break_Scope_<value>.cfg that TLC must fail.       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANT Break

VARIABLES
    agent,    \* the record's process: "running" or "gone"
    dtach,    \* the name's dtach master, whose socket is live while it runs
    kids,     \* children the agent started, left in its scope: "none" or "running"
    scope,    \* the scope unit: "none" or "loaded"
    record,   \* the holder's record of the agent: "kept" or "none"
    start,    \* the caller's start of the name
    stop,     \* the caller's stop of the name
    stoppedLive \* a stop ran while the agent or its dtach still ran

vars == <<agent, dtach, kids, scope, record, start, stop, stoppedLive>>

Starts == {"idle", "settling", "stopping", "holding", "held", "refused", "unknown"}
Stops == {"idle", "ending", "stopping", "stopped", "unknown"}

InScope == agent = "running" \/ dtach = "running" \/ kids = "running"

\* What the read must see before a stop: the agent gone by its record, no dtach master.
MayStop ==
    CASE Break = "StopLiveAgent" -> TRUE
      [] Break = "AlwaysRefuse" -> FALSE
      [] OTHER -> record = "kept" /\ agent = "gone" /\ dtach = "gone"

-----------------------------------------------------------------------------

\* Nothing runs, or an ended agent's children are left in its loaded scope, with or without
\* the record.
Init ==
    /\ agent = "gone"
    /\ dtach = "gone"
    /\ kids \in {"none", "running"}
    /\ scope = IF kids = "running" THEN "loaded" ELSE "none"
    /\ record \in {"kept", "none"}
    /\ start = "idle"
    /\ stop = "idle"
    /\ stoppedLive = FALSE

\* A start or a resume of the name is asked for; a call under way is not asked again.
Ask ==
    /\ start \in {"idle", "held", "refused", "unknown"}
    /\ stop \in {"idle", "stopped"}
    /\ stop' = "idle"
    /\ start' = "settling"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, stoppedLive>>

\* The read finds no unit of the name: the hold goes on.
ReadFree ==
    /\ start = "settling"
    /\ scope = "none"
    /\ start' = "holding"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, stop, stoppedLive>>

\* The read of a loaded unit succeeds: a live socket or a live agent refuses the start, a
\* missing record is an unknown, and only an agent gone with its dtach is stopped.
ReadLoaded ==
    /\ start = "settling"
    /\ scope = "loaded"
    /\ start' =
        IF MayStop THEN "stopping"
        ELSE IF dtach = "running" \/ agent = "running" THEN "refused"
        ELSE "unknown"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, stop, stoppedLive>>

\* A read of a loaded unit that fails: an unknown, and nothing is stopped.
ReadFails ==
    /\ start = "settling"
    /\ scope = "loaded"
    /\ start' = "unknown"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, stop, stoppedLive>>

\* `systemctl --user stop` ends everything in the unit, and the unit goes.
Stopped ==
    /\ stoppedLive' = (stoppedLive \/ agent = "running" \/ dtach = "running")
    /\ agent' = "gone"
    /\ dtach' = "gone"
    /\ kids' = "none"
    /\ scope' = "none"

Stop ==
    /\ start = "stopping"
    /\ Stopped
    /\ start' = "holding"
    /\ UNCHANGED <<record, stop>>

\* The stop's outcome is not known in time: an unknown, whether or not it ran.
StopUnknown ==
    /\ start = "stopping"
    /\ start' = "unknown"
    /\ \/ Stopped
       \/ UNCHANGED <<agent, dtach, kids, scope, stoppedLive>>
    /\ UNCHANGED <<record, stop>>

\* `systemd-run` and dtach: a unit still loaded refuses the hold; else the agent runs in a new
\* scope, and its record is written.
Hold ==
    /\ start = "holding"
    /\ IF scope = "loaded"
       THEN /\ start' = "refused"
            /\ UNCHANGED <<agent, dtach, kids, scope, record>>
       ELSE /\ start' = "held"
            /\ agent' = "running"
            /\ dtach' = "running"
            /\ scope' = "loaded"
            /\ record' = "kept"
            /\ UNCHANGED kids
    /\ UNCHANGED <<stop, stoppedLive>>

\* A stop is asked for: the program is signaled, and ends when it does. No start is under way.
AskStop ==
    /\ start = "held"
    /\ stop = "idle"
    /\ stop' = "ending"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, start, stoppedLive>>

Over == agent = "gone" /\ dtach = "gone"

\* The settle of a stop, once the program and its dtach are gone: no unit is left, so the stop
\* is answered; or a unit is, and it is stopped. One that was unknown is settled again.
SettleStop ==
    /\ stop \in {"ending", "unknown"}
    /\ Over
    /\ stop' = IF scope = "none" \/ Break = "TellsEarly" THEN "stopped"
                ELSE IF MayStop THEN "stopping" ELSE "unknown"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, start, stoppedLive>>

EndLeft ==
    /\ stop = "stopping"
    /\ Stopped
    /\ stop' = "stopped"
    /\ UNCHANGED <<record, start>>

\* A read or a stop that failed, or that passed its bound: the outcome is not known.
EndUnknown ==
    /\ stop = "stopping"
    /\ stop' = IF Break = "UnknownIsDone" THEN "stopped" ELSE "unknown"
    /\ \/ Stopped
       \/ UNCHANGED <<agent, dtach, kids, scope, stoppedLive>>
    /\ UNCHANGED <<record, start>>

\* The agent starts a child that may outlive it.
Spawn ==
    /\ agent = "running"
    /\ kids' = "running"
    /\ UNCHANGED <<agent, dtach, scope, record, start, stop, stoppedLive>>

AgentEnds ==
    /\ agent = "running"
    /\ agent' = "gone"
    /\ UNCHANGED <<dtach, kids, scope, record, start, stop, stoppedLive>>

DtachEnds ==
    /\ agent = "gone"
    /\ dtach = "running"
    /\ dtach' = "gone"
    /\ UNCHANGED <<agent, kids, scope, record, start, stop, stoppedLive>>

KidsEnd ==
    /\ kids = "running"
    /\ kids' = "none"
    /\ UNCHANGED <<agent, dtach, scope, record, start, stop, stoppedLive>>

\* A scope with nothing in it is collected.
Collect ==
    /\ scope = "loaded"
    /\ ~InScope
    /\ scope' = "none"
    /\ UNCHANGED <<agent, dtach, kids, record, start, stop, stoppedLive>>

Next ==
    \/ Ask \/ ReadFree \/ ReadLoaded \/ ReadFails \/ Stop \/ StopUnknown \/ Hold
    \/ Spawn \/ AgentEnds \/ DtachEnds \/ KidsEnd \/ Collect
    \/ AskStop \/ SettleStop \/ EndLeft \/ EndUnknown

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Ask) /\ WF_vars(ReadFree) /\ WF_vars(Hold)
    /\ SF_vars(ReadLoaded) /\ SF_vars(Stop)
    /\ WF_vars(SettleStop) /\ SF_vars(EndLeft)

-----------------------------------------------------------------------------

TypeOK ==
    /\ agent \in {"running", "gone"}
    /\ dtach \in {"running", "gone"}
    /\ kids \in {"none", "running"}
    /\ scope \in {"none", "loaded"}
    /\ record \in {"kept", "none"}
    /\ start \in Starts
    /\ stop \in Stops
    /\ stoppedLive \in BOOLEAN

\* A scope is stopped only when no agent process of it lives: neither the agent nor its dtach.
NoStopWhileAgentLives == ~stoppedLive

\* A live agent always has its scope and its record.
LiveIsScoped == agent = "running" => scope = "loaded" /\ record = "kept" /\ dtach = "running"

\* A held start runs in a scope of its own: the hold never shares a unit still loaded.
HoldInFreshScope ==
    [][start = "holding" /\ start' = "held" => scope = "none"]_vars

\* An ended agent's scope left loaded by its children, with its record kept, is started again.
LeftoverStartsAgain ==
    (scope = "loaded" /\ agent = "gone" /\ dtach = "gone" /\ record = "kept")
        ~> agent = "running"

\* A stop answered as done is whole: nothing of the agent's scope is alive, and no unit is left.
ToldIsWhole == stop = "stopped" => ~InScope /\ scope = "none"

\* A stop whose program ended is answered as done at some time.
StopIsTold == (stop = "ending" /\ Over) ~> stop = "stopped"

=============================================================================
