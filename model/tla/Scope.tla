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
(* Models CodingAgentFramework.Holder.Process (`settle_scope/3`: its read *)
(* and its `systemctl --user stop`), CodingAgentFramework.Holder (the      *)
(* `{:scope_loaded, unit}` refusal of `hold/4`), and the step of           *)
(* CodingAgentFramework.Sessions' start and resume that settles the scope  *)
(* before the hold.                                                        *)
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
(* as F-573 did. Each has a Break_Scope_<value>.cfg that TLC must fail.    *)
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
    stoppedLive \* a stop ran while the agent or its dtach still ran

vars == <<agent, dtach, kids, scope, record, start, stoppedLive>>

Starts == {"idle", "settling", "stopping", "holding", "held", "refused", "unknown"}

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
    /\ stoppedLive = FALSE

\* A start or a resume of the name is asked for; a call under way is not asked again.
Ask ==
    /\ start \in {"idle", "held", "refused", "unknown"}
    /\ start' = "settling"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, stoppedLive>>

\* The read finds no unit of the name: the hold goes on.
ReadFree ==
    /\ start = "settling"
    /\ scope = "none"
    /\ start' = "holding"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, stoppedLive>>

\* The read of a loaded unit succeeds: a live socket or a live agent refuses the start, a
\* missing record is an unknown, and only an agent gone with its dtach is stopped.
ReadLoaded ==
    /\ start = "settling"
    /\ scope = "loaded"
    /\ start' =
        IF MayStop THEN "stopping"
        ELSE IF dtach = "running" \/ agent = "running" THEN "refused"
        ELSE "unknown"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, stoppedLive>>

\* A read of a loaded unit that fails: an unknown, and nothing is stopped.
ReadFails ==
    /\ start = "settling"
    /\ scope = "loaded"
    /\ start' = "unknown"
    /\ UNCHANGED <<agent, dtach, kids, scope, record, stoppedLive>>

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
    /\ UNCHANGED record

\* The stop's outcome is not known in time: an unknown, whether or not it ran.
StopUnknown ==
    /\ start = "stopping"
    /\ start' = "unknown"
    /\ \/ Stopped
       \/ UNCHANGED <<agent, dtach, kids, scope, stoppedLive>>
    /\ UNCHANGED record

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
    /\ UNCHANGED stoppedLive

\* The agent starts a child that may outlive it.
Spawn ==
    /\ agent = "running"
    /\ kids' = "running"
    /\ UNCHANGED <<agent, dtach, scope, record, start, stoppedLive>>

AgentEnds ==
    /\ agent = "running"
    /\ agent' = "gone"
    /\ UNCHANGED <<dtach, kids, scope, record, start, stoppedLive>>

DtachEnds ==
    /\ agent = "gone"
    /\ dtach = "running"
    /\ dtach' = "gone"
    /\ UNCHANGED <<agent, kids, scope, record, start, stoppedLive>>

KidsEnd ==
    /\ kids = "running"
    /\ kids' = "none"
    /\ UNCHANGED <<agent, dtach, scope, record, start, stoppedLive>>

\* A scope with nothing in it is collected.
Collect ==
    /\ scope = "loaded"
    /\ ~InScope
    /\ scope' = "none"
    /\ UNCHANGED <<agent, dtach, kids, record, start, stoppedLive>>

Next ==
    \/ Ask \/ ReadFree \/ ReadLoaded \/ ReadFails \/ Stop \/ StopUnknown \/ Hold
    \/ Spawn \/ AgentEnds \/ DtachEnds \/ KidsEnd \/ Collect

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Ask) /\ WF_vars(ReadFree) /\ WF_vars(Hold)
    /\ SF_vars(ReadLoaded) /\ SF_vars(Stop)

-----------------------------------------------------------------------------

TypeOK ==
    /\ agent \in {"running", "gone"}
    /\ dtach \in {"running", "gone"}
    /\ kids \in {"none", "running"}
    /\ scope \in {"none", "loaded"}
    /\ record \in {"kept", "none"}
    /\ start \in Starts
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

=============================================================================
