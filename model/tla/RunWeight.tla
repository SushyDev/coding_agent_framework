------------------------------ MODULE RunWeight ------------------------------
(***************************************************************************)
(* The processor weight of a run that holds a lease (F-1004). The wrapper  *)
(* asks for the lease in its agent's scope. Once granted, it asks systemd  *)
(* for a scope of the run's own, made with the raised weight and bound to  *)
(* the agent's scope (`BindsTo=`), and becomes its command there. The unit *)
(* is named by the lease, so two runs of one agent share nothing.          *)
(*                                                                         *)
(* The wrapper waits for that scope up to a bound. A call that fails, or   *)
(* passes the bound, leaves the run where it is, with no weight. A call    *)
(* past its bound may still make the scope later.                          *)
(*                                                                         *)
(* A run's scope goes with its last process, and its weight with it. Two   *)
(* cases leave a raised scope with no lease: a child that outlives the     *)
(* run, and a lease lost while the run goes on. A pass of the framework    *)
(* lowers these: it lists the raised scopes, then reads the leases, then   *)
(* lowers each listed one whose lease is not held. It keeps nothing, so a  *)
(* restart at any step loses only the pass under way.                      *)
(*                                                                         *)
(* When the agent's scope has no process left, or is stopped, systemd ends *)
(* what is bound to it. A run that has no scope of its own keeps the       *)
(* agent's loaded. So a stop settles the scope once the agent's program is *)
(* gone, as a start does (Scope.tla), and is answered only when the unit   *)
(* is not loaded any more.                                                 *)
(*                                                                         *)
(* Models what F-1004 adds to the wrapper of CodingAgentFramework.Runs,    *)
(* and the part that runs the pass. Schedule.tla holds the lease itself:   *)
(* here it is granted once, and released when its process is over or lost. *)
(*                                                                         *)
(* Left abstract: the weight's size, the queue, and who signals a run. A   *)
(* child that moves itself to another scope is not modeled.                *)
(*                                                                         *)
(* Fairness: the framework starts again, passes go on, and a lowering that *)
(* is tried again and again succeeds at some time. Nothing is assumed of   *)
(* the call that makes a scope: it may never answer.                       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_RunWeight_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Runs,        \* the runs of one agent
    MaxCrashes,  \* the framework's restarts
    Break        \* "none", or the rule removed (see Breaks)

Breaks == {
    "none",
    "LeaseWaits",   \* no lease is granted while a weight is still to be lowered
    "WaitsForBus",  \* the wrapper has no bound on its wait for the scope
    "FailsRun",     \* a scope that cannot be made refuses the run
    "OneUnit",      \* the weight is one value for the agent's runs, not one per run
    "LeasesFirst",  \* a pass reads the leases before it lists the scopes
    "CueOnly",      \* a pass runs at a lease's change alone, never by itself
    "Unbound",      \* the run's scope is not bound to the agent's
    "PartOf",       \* it ends with a stop of the agent's scope, not with its last process
    "TellsEarly"    \* a stop is answered once the agent's program is gone
}

ASSUME Break \in Breaks

VARIABLES
    up,       \* whether the framework runs
    crashes,  \* its restarts so far
    agent,    \* the agent's own program: "running" or "gone"
    told,     \* the stop of the agent was answered as done
    proc,     \* run -> its process: "asking", "granted", "running", "ended", "refused"
    place,    \* run -> the scope its process is in, or was last: "agent" or "own"
    kid,      \* run -> the scope of a child it started: "none", "agent", "own"
    call,     \* run -> the call for its scope: "none", "open", "over"
    raised,   \* run -> whether its own scope has the raised weight
    lease,    \* run -> "none", "held", "released"
    cue,      \* a lease changed since the last pass began
    pass,     \* the pass: "idle", "first" (its first read is done), "lowering"
    seen,     \* what its first read found
    low       \* the runs it still has to lower

vars == <<up, crashes, agent, told, proc, place, kid, call, raised, lease, cue, pass, seen, low>>
passing == <<cue, pass, seen, low>>

Alive(r) == proc[r] \in {"asking", "granted", "running"}

\* A scope is loaded while a process is in it.
OwnLoaded(r) == (Alive(r) /\ place[r] = "own") \/ kid[r] = "own"
AgentLoaded ==
    \/ agent = "running"
    \/ \E r \in Runs : (Alive(r) /\ place[r] = "agent") \/ kid[r] = "agent"

NotHeld == {r \in Runs : lease[r] /= "held"}
Raised == {r \in Runs : raised[r]}

-----------------------------------------------------------------------------

Init ==
    /\ up = TRUE
    /\ crashes = 0
    /\ agent = "running"
    /\ told = FALSE
    /\ proc = [r \in Runs |-> "asking"]
    /\ place = [r \in Runs |-> "agent"]
    /\ kid = [r \in Runs |-> "none"]
    /\ call = [r \in Runs |-> "none"]
    /\ raised = [r \in Runs |-> FALSE]
    /\ lease = [r \in Runs |-> "none"]
    /\ cue = FALSE
    /\ pass = "idle"
    /\ seen = {}
    /\ low = {}

\* The grant reads nothing of the weight.
Grant(r) ==
    /\ up
    /\ proc[r] = "asking"
    /\ lease[r] = "none"
    /\ Break = "LeaseWaits" => Raised \cap NotHeld = {}
    /\ lease' = [lease EXCEPT ![r] = "held"]
    /\ proc' = [proc EXCEPT ![r] = "granted"]
    /\ cue' = TRUE
    /\ UNCHANGED <<up, crashes, agent, told, place, kid, call, raised, pass, seen, low>>

\* The wrapper sends the call for the run's scope.
Call(r) ==
    /\ proc[r] = "granted"
    /\ call[r] = "none"
    /\ call' = [call EXCEPT ![r] = "open"]
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, raised, lease, passing>>

\* systemd makes the scope and moves the process into it: in time, or after the wrapper went on.
\* A process that is gone has no scope made.
Made(r) ==
    /\ call[r] = "open"
    /\ Alive(r)
    /\ call' = [call EXCEPT ![r] = "over"]
    /\ place' = [place EXCEPT ![r] = "own"]
    /\ raised' = [raised EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<up, crashes, agent, told, proc, kid, lease, passing>>

CallFails(r) ==
    /\ call[r] = "open"
    /\ call' = [call EXCEPT ![r] = "over"]
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, raised, lease, passing>>

\* The wrapper becomes its command: the call is over, or its bound passed.
GoOn(r) ==
    /\ proc[r] = "granted"
    /\ call[r] /= "none"
    /\ Break = "WaitsForBus" => call[r] = "over"
    /\ proc' = [proc EXCEPT ![r] =
           IF Break = "FailsRun" /\ place[r] = "agent" THEN "refused" ELSE "running"]
    /\ UNCHANGED <<up, crashes, agent, told, place, kid, call, raised, lease, passing>>

\* The command starts a child that may outlive it, in the scope it is in.
Fork(r) ==
    /\ proc[r] = "running"
    /\ kid[r] = "none"
    /\ kid' = [kid EXCEPT ![r] = place[r]]
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, call, raised, lease, passing>>

\* The run's process ends at any step, by itself or killed. An empty scope goes with its weight.
End(r) ==
    /\ Alive(r)
    /\ proc' = [proc EXCEPT ![r] = "ended"]
    /\ raised' = [raised EXCEPT ![r] = @ /\ kid[r] = "own"]
    /\ UNCHANGED <<up, crashes, agent, told, place, kid, call, lease, passing>>

KidEnds(r) ==
    /\ kid[r] /= "none"
    /\ kid' = [kid EXCEPT ![r] = "none"]
    /\ raised' = [raised EXCEPT ![r] = @ /\ Alive(r)]
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, call, lease, passing>>

\* The Scheduler reads the process gone and releases its lease, once.
Release(r) ==
    /\ up
    /\ lease[r] = "held"
    /\ ~Alive(r)
    /\ lease' = [lease EXCEPT ![r] = "released"]
    /\ cue' = TRUE
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, call, raised, pass, seen, low>>

\* The lease is lost or expires while the run goes on.
Lose(r) ==
    /\ up
    /\ lease[r] = "held"
    /\ Alive(r)
    /\ lease' = [lease EXCEPT ![r] = "released"]
    /\ cue' = TRUE
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, call, raised, pass, seen, low>>

-----------------------------------------------------------------------------

\* A pass begins: at a cue or a tick.
Begin ==
    /\ up
    /\ pass = "idle"
    /\ Break = "CueOnly" => cue
    /\ cue' = FALSE
    /\ pass' = "first"
    /\ seen' = IF Break = "LeasesFirst" THEN NotHeld ELSE Raised
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, call, raised, lease, low>>

Second ==
    /\ up
    /\ pass = "first"
    /\ pass' = "lowering"
    /\ low' = seen \cap (IF Break = "LeasesFirst" THEN Raised ELSE NotHeld)
    /\ seen' = {}
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, call, raised, lease, cue>>

\* The unit named by the run's lease gets the plain weight. A unit gone by then is no error.
Lower(r) ==
    /\ up
    /\ r \in low
    /\ low' = low \ {r}
    /\ raised' = IF Break = "OneUnit"
                 THEN [x \in Runs |-> FALSE]
                 ELSE [raised EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, call, lease, cue, pass, seen>>

LowerFails(r) ==
    /\ up
    /\ r \in low
    /\ low' = low \ {r}
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, call, raised, lease, cue, pass, seen>>

Passed ==
    /\ up
    /\ pass = "lowering"
    /\ low = {}
    /\ pass' = "idle"
    /\ UNCHANGED <<up, crashes, agent, told, proc, place, kid, call, raised, lease, cue, seen, low>>

\* The framework ends between any two steps, and all it held in memory goes.
Crash ==
    /\ up
    /\ crashes < MaxCrashes
    /\ up' = FALSE
    /\ crashes' = crashes + 1
    /\ cue' = FALSE
    /\ pass' = "idle"
    /\ seen' = {}
    /\ low' = {}
    /\ UNCHANGED <<agent, told, proc, place, kid, call, raised, lease>>

Restart ==
    /\ ~up
    /\ up' = TRUE
    /\ UNCHANGED <<crashes, agent, told, proc, place, kid, call, raised, lease, passing>>

-----------------------------------------------------------------------------

\* Everything of these runs that is in the scopes `where` ends.
Cleared(runs, where) ==
    /\ proc' = [r \in Runs |->
           IF r \in runs /\ Alive(r) /\ place[r] \in where THEN "ended" ELSE proc[r]]
    /\ kid' = [r \in Runs |->
           IF r \in runs /\ kid[r] \in where THEN "none" ELSE kid[r]]
    /\ raised' = [r \in Runs |-> raised[r] /\ ~(r \in runs /\ "own" \in where)]

\* The agent's program ends, by itself or by the framework's signal to its group. Its runs are in
\* sessions of their own, so no signal reaches them.
AgentGoes ==
    /\ agent = "running"
    /\ agent' = "gone"
    /\ UNCHANGED <<up, crashes, told, proc, place, kid, call, raised, lease, passing>>

\* `systemctl stop` of the agent's scope: with the agent in it, or of what it left behind.
StopScope ==
    /\ AgentLoaded
    /\ agent' = "gone"
    /\ Cleared(Runs, IF Break = "PartOf" THEN {"agent", "own"} ELSE {"agent"})
    /\ UNCHANGED <<up, crashes, told, place, call, lease, passing>>

\* The agent's scope is gone, and systemd ends a scope bound to it.
EndBound(r) ==
    /\ Break \notin {"Unbound", "PartOf"}
    /\ ~AgentLoaded
    /\ OwnLoaded(r)
    /\ Cleared({r}, {"own"})
    /\ UNCHANGED <<up, crashes, agent, told, place, call, lease, passing>>

\* The framework answers the stop as done, once the unit of the agent reads not loaded. systemd
\* keeps that unit loaded while a scope bound to it is there.
Tell ==
    /\ up
    /\ ~told
    /\ agent = "gone"
    /\ Break /= "TellsEarly" => ~AgentLoaded /\ \A r \in Runs : ~OwnLoaded(r)
    /\ told' = TRUE
    /\ UNCHANGED <<up, crashes, agent, proc, place, kid, call, raised, lease, passing>>

-----------------------------------------------------------------------------

Next ==
    \/ \E r \in Runs :
        \/ Grant(r) \/ Call(r) \/ Made(r) \/ CallFails(r) \/ GoOn(r) \/ Fork(r) \/ End(r)
        \/ KidEnds(r) \/ Release(r) \/ Lose(r) \/ Lower(r) \/ LowerFails(r) \/ EndBound(r)
    \/ Begin \/ Second \/ Passed \/ Crash \/ Restart \/ AgentGoes \/ StopScope \/ Tell

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Restart) /\ WF_vars(Begin) /\ WF_vars(Second) /\ WF_vars(Passed)
    /\ WF_vars(Tell)
    /\ WF_vars(agent = "gone" /\ StopScope)
    /\ \A r \in Runs :
        /\ WF_vars(Grant(r)) /\ WF_vars(Release(r)) /\ WF_vars(Call(r)) /\ WF_vars(GoOn(r))
        /\ SF_vars(Lower(r)) /\ WF_vars(EndBound(r))

-----------------------------------------------------------------------------

TypeOK ==
    /\ up \in BOOLEAN
    /\ crashes \in 0..MaxCrashes
    /\ agent \in {"running", "gone"}
    /\ told \in BOOLEAN
    /\ proc \in [Runs -> {"asking", "granted", "running", "ended", "refused"}]
    /\ place \in [Runs -> {"agent", "own"}]
    /\ kid \in [Runs -> {"none", "agent", "own"}]
    /\ call \in [Runs -> {"none", "open", "over"}]
    /\ raised \in [Runs -> BOOLEAN]
    /\ lease \in [Runs -> {"none", "held", "released"}]
    /\ cue \in BOOLEAN
    /\ pass \in {"idle", "first", "lowering"}
    /\ seen \subseteq Runs
    /\ low \subseteq Runs

\* The raised weight is only ever on a loaded scope of a run's own, never on the agent's.
RaisedIsOwn == \A r \in Runs : raised[r] => OwnLoaded(r)

\* A weight is raised only for a run that was granted its lease.
RaisedWasGranted == \A r \in Runs : raised[r] => lease[r] /= "none"

\* A weight that cannot be set never fails a run.
NeverRefused == \A r \in Runs : proc[r] /= "refused"

\* A lease never waits for a weight: an asking run may be granted in every state.
LeaseNeverWaits == \A r \in Runs : up /\ proc[r] = "asking" => ENABLED Grant(r)

\* An answered stop is whole: nothing of the runs is alive then, and nothing starts after it.
ToldIsWhole == told => \A r \in Runs : ~Alive(r) /\ kid[r] = "none"

\* A run that holds its lease keeps its weight for as long as its scope is there.
HeldKeepsWeight ==
    [][\A r \in Runs :
        raised[r] /\ lease[r] = "held" /\ ~raised'[r] => ~OwnLoaded(r)']_vars

\* A raised weight with no held lease is lowered, whatever was restarted in between.
WeightGoesBack == \A r \in Runs : (raised[r] /\ lease[r] /= "held") ~> ~raised[r]

\* A granted run starts, even when systemd never answers.
GrantedRuns == \A r \in Runs : proc[r] = "granted" ~> proc[r] /= "granted"

\* Once the agent is gone, so is everything of its runs.
EndsWithAgent ==
    agent = "gone" ~> \A r \in Runs : ~Alive(r) /\ kid[r] = "none" /\ ~raised[r]

\* A stop is answered at some time.
IsTold == agent = "gone" ~> told

=============================================================================
