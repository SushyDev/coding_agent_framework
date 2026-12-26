--------------------------- MODULE BackgroundStop ---------------------------
(***************************************************************************)
(* A person's stop of one background command, down to its processes        *)
(* (F-888). BackgroundOwner.tla has the stop as two steps on one process;  *)
(* here a command is a tree of processes, in several groups and sessions.  *)
(*                                                                         *)
(* A round is a read, a store and the signals. The read finds the          *)
(* command's processes: those that descend from one it knows, and those in *)
(* a group or a session it knows, whose parent may have ended. What it     *)
(* finds is on the row, by pid and start time, before any signal, so a     *)
(* restart goes on from it. The numbers of a found member's group and      *)
(* session are followed in the same read, as a live member proves them;    *)
(* they are never kept for a later one. Linux gives both numbers, macOS    *)
(* the group's alone (`Sessions`).                                         *)
(*                                                                         *)
(* The first round sends TERM to all, and the rounds after the grace send  *)
(* KILL. Within the grace the host is read too (Poll): such a read stores  *)
(* what it found and signals nothing. Only a read that finds nothing says  *)
(* "stopped". After MaxRounds rounds of KILL the answer is "unknown" and   *)
(* names what is left, and the stop may be asked again: it keeps what is   *)
(* stored and begins with TERM.                                            *)
(*                                                                         *)
(* A move's stop of a command that only waits begins past the TERM, with a *)
(* round of KILL (`By`). TERM would run the client's trap, which cancels   *)
(* its run, and the move keeps that run (RunFollow.tla's `EndClient`).     *)
(*                                                                         *)
(* A group is signaled by its number only while its leader has its pid and *)
(* start time. With its leader gone, each member is signaled by its own.   *)
(* A process that is not the command's ends the descent: another recorded  *)
(* command, an agent's process, caf, a tmux or dtach server. A group with  *)
(* such a one in it is signaled member by member, without it.              *)
(*                                                                         *)
(* Models CodingAgentFramework.Backgrounds.Stop, which runs one stop, and  *)
(* CodingAgentFramework.Backgrounds.Tree, which finds the processes.       *)
(*                                                                         *)
(* Left abstract: time, so the grace passes at any moment; the instant     *)
(* between the check of a pid and its signal; who may stop (Grants); what  *)
(* a process that is not the command's starts in the command's own group.  *)
(* Not found, and so not promised: a process in a session of its own whose *)
(* parent ended before any read saw it. `seen` is what some read could     *)
(* see, and the rules speak of that.                                       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_BackgroundStop_<value>.cfg that TLC must fail.              *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Procs,       \* the processes that may be, Root among them
    Root,        \* the command's own process: it leads its group and session
    Clients,     \* which of them may be a `caf-run` client, or "none"
    Ways,        \* how one may start: see Start
    Stuck,       \* TRUE: a process may outlive KILL
    Sessions,    \* whether the host gives a process's session
    MaxRounds,   \* the rounds of KILL
    MaxAsks,     \* how often the stop is asked
    MaxCrashes,  \* the framework's restarts
    By,          \* who asks the stops: "person" or "move"
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "FirstGroup",    \* only the command's own group is read and signaled
    "ReadOnce",      \* the tree is read for the TERM alone
    "SaidEarly",     \* "stopped" is said after the KILL, with no read
    "StoredLate",    \* what a round found is stored after its signals
    "PidAlone",      \* a signal goes to a pid, whatever its start time
    "NumberAlone",   \* a known group is read by its number, whoever leads it now
    "NoGuard",       \* the descent goes on into what is not the command's
    "WholeGroup",    \* a group is signaled with what is not the command's in it
    "DescentOnly",   \* a process whose parent ended is not looked for
    "LeadersOnly",   \* a found member's own group is not followed
    "LeftUnstored",  \* what an "unknown" names is not stored
    "PollForgets",   \* a read in the grace does not store what it found
    "NoBound",       \* the rounds of KILL have no end
    "SaidCanceled",  \* a run whose client was signaled is said to be canceled
    "MoveTermsToo"   \* a move's stop begins with TERM, as a person's does
}

ASSUME Break \in Breaks /\ Root \in Procs /\ By \in {"person", "move"}

VARIABLES
    \* the host
    st,       \* p -> "none", "run" or "gone"
    up,       \* p -> its parent
    grp,      \* p -> the leader of its group
    ses,      \* p -> the leader of its session
    other,    \* the processes that are not the command's
    reused,   \* the gone ones whose pid another program has now
    client,   \* the `caf-run` client, or "none"
    trapped,  \* the client got TERM, and its trap runs
    run,      \* the client's run: "on" or "canceled"
    \* the row
    stop,     \* "none", "asked", "termed", "killed", or the answer
    stored,   \* the leaders, and the members with no leader, found so far
    round,    \* the rounds of KILL sent
    said,     \* of the run: "none", "not_known" or "canceled"
    left,     \* what an "unknown" names
    asks,
    \* this life of the framework
    tree,     \* "up" or "down"
    pc,       \* "none", "read", "signal" or "wait"
    todo,     \* the targets of this round not signaled yet
    crashes,
    \* ghosts
    seen,     \* what some read of the whole tree saw
    sig,      \* the targets signaled
    hit       \* a signal reached a process that is not the command's

host == <<st, up, grp, ses, other, reused, client>>
theRun == <<trapped, run>>
theRow == <<stop, stored, round, said, left, asks>>
life == <<tree, crashes>>
ghosts == <<seen, sig, hit>>
vars == <<host, theRun, theRow, life, pc, todo, ghosts>>

Answers == {"stopped", "gone", "unknown"}
UnderWay == {"asked", "termed", "killed"}
Live == {p \in Procs : st[p] = "run"}

-----------------------------------------------------------------------------

Init ==
    /\ st = [p \in Procs |-> IF p = Root THEN "run" ELSE "none"]
    /\ up = [p \in Procs |-> p] /\ grp = up /\ ses = up
    /\ other = {} /\ reused = {}
    /\ client \in Clients
    /\ trapped = FALSE /\ run = "on"
    /\ stop = "none" /\ stored = {} /\ round = 0 /\ said = "none" /\ left = {}
    /\ asks = 0
    /\ tree = "up" /\ pc = "none" /\ todo = {} /\ crashes = 0
    /\ seen = {} /\ sig = {} /\ hit = FALSE

-----------------------------------------------------------------------------
(* The host *)

\* A process starts another: in its group, in a group of its own (`set -m`), or
\* in a session of its own (`setsid`). One that is not the command's, such as an
\* agent's process, leads its own session, and what it starts is not either; or it
\* is "beside" the command, in its group, as a server held in the foreground is.
\* A shell puts the later commands of a pipeline in the first one's group (`joined`).
Start(p, q) ==
    /\ st[p] = "none" /\ q \in Live
    /\ st' = [st EXCEPT ![p] = "run"]
    /\ up' = [up EXCEPT ![p] = q]
    /\ \E way \in Ways :
         /\ way \in {"other", "beside"} => p # client
         /\ q \in other => ses[q] = q /\ way \in {"same", "other"}
         /\ grp' = [grp EXCEPT ![p] = IF way \in {"same", "beside"} THEN grp[q] ELSE p]
         /\ ses' = [ses EXCEPT ![p] =
                      IF way \in {"same", "group", "beside"} THEN ses[q] ELSE p]
         /\ other' = IF way \in {"other", "beside"} \/ q \in other
                       THEN other \cup {p} ELSE other
    /\ UNCHANGED <<reused, client, theRun, theRow, life, pc, todo, ghosts>>

Joined(p, q, r) ==
    /\ st[p] = "none" /\ {q, r} \subseteq Live \ other
    /\ ses[r] = ses[q] /\ grp[r] # grp[q]
    /\ st' = [st EXCEPT ![p] = "run"]
    /\ up' = [up EXCEPT ![p] = q]
    /\ grp' = [grp EXCEPT ![p] = grp[r]]
    /\ ses' = [ses EXCEPT ![p] = ses[q]]
    /\ UNCHANGED <<other, reused, client, theRun, theRow, life, pc, todo, ghosts>>

\* A process ends by itself, at any time or never.
Ends(p) ==
    /\ p \in Live
    /\ st' = [st EXCEPT ![p] = "gone"]
    /\ UNCHANGED <<up, grp, ses, other, reused, client, theRun, theRow, life, pc,
                   todo, ghosts>>

\* Its pid is given again, but never while a group or a session has that number.
Reuse(p) ==
    /\ st[p] = "gone" /\ p \notin reused
    /\ \A q \in Live : grp[q] # p /\ ses[q] # p
    /\ reused' = reused \cup {p}
    /\ UNCHANGED <<st, up, grp, ses, other, client, theRun, theRow, life, pc,
                   todo, ghosts>>

\* The client's trap asks the cancel of its run. A KILL before that cuts it.
TrapAsks ==
    /\ trapped /\ client \in Live /\ run = "on"
    /\ run' = "canceled"
    /\ UNCHANGED <<host, trapped, theRow, life, pc, todo, ghosts>>

-----------------------------------------------------------------------------
(* A read of the host *)

\* One step out from the processes `f`: their children, and who is in a group or
\* a session whose number is known. A number in use is never given again, so it
\* still means the same group. Break "none", or what this read leaves out.
Step(f, break) ==
    LET known == f \cup stored \cup {Root}
        wide == break # "LeadersOnly"
        groups == known \cup (IF wide THEN {grp[q] : q \in f} ELSE {})
        sessions == known \cup (IF wide THEN {ses[q] : q \in f} ELSE {})
        near(p) ==
            \/ p \in known \/ up[p] \in f
            \/ /\ break # "DescentOnly"
               /\ grp[p] \in groups \/ (Sessions /\ ses[p] \in sessions)
    IN  f \cup {p \in Live : near(p) /\ (break = "NoGuard" \/ p \notin other)}

RECURSIVE Closure(_, _, _)
Closure(f, break, n) == IF n = 0 THEN f ELSE Closure(Step(f, break), break, n - 1)

\* What a read of the whole tree sees now, whatever the break.
Whole == Closure({}, "none", Cardinality(Procs))

\* What this framework's read finds. A number whose leader has another start time
\* is another program's group by now: it is left out.
Found ==
    CASE Break = "FirstGroup" -> {p \in Live : grp[p] = Root}
      [] Break = "ReadOnce" /\ stop # "asked" ->
           {p \in Live : p \in stored \/ grp[p] \in stored}
      [] Break = "NumberAlone" -> Whole \cup (reused \cap (stored \cup {Root}))
      [] OTHER -> Closure({}, Break, Cardinality(Procs))

Mixed(g) == Break # "WholeGroup" /\ \E p \in Live \cap other : grp[p] = g

\* A group by its leader; or a member by itself, once its leader is gone or with
\* what is not the command's in the group.
Targets(f) == {IF grp[p] \in Live /\ ~Mixed(grp[p]) THEN grp[p] ELSE p : p \in f}

-----------------------------------------------------------------------------
(* The framework *)

\* A move's is written as one whose TERM and grace are over, so no restart sends it either.
Ask ==
    /\ tree = "up" /\ stop \in {"none", "unknown"} /\ asks < MaxAsks
    /\ stop' = IF By = "move" /\ Break # "MoveTermsToo" THEN "termed" ELSE "asked"
    /\ asks' = asks + 1
    /\ round' = 0 /\ left' = {} /\ pc' = "read"
    /\ UNCHANGED <<host, theRun, stored, said, life, todo, ghosts>>

\* What it says of the run: only what the run's own record says.
RunSaid ==
    IF said = "none" THEN "none"
    ELSE IF run = "canceled" \/ Break = "SaidCanceled" THEN "canceled"
    ELSE "not_known"

\* A read that finds nothing is the answer: "gone" when no read found anything.
\* Else what it found is stored first; also by the last one, for a stop asked again.
Read ==
    /\ tree = "up" /\ pc = "read"
    /\ seen' = seen \cup Whole
    /\ LET f == Found
           over == stop # "asked" /\ round = MaxRounds /\ Break # "NoBound"
       IN  \/ /\ f = {}
              /\ stop' = IF stored = {} THEN "gone" ELSE "stopped"
              /\ said' = RunSaid
              /\ pc' = "none"
              /\ UNCHANGED <<stored, left, todo>>
           \/ /\ f # {} /\ over
              /\ stop' = "unknown" /\ left' = f
              /\ stored' = IF Break = "LeftUnstored" THEN stored ELSE stored \cup Targets(f)
              /\ said' = RunSaid
              /\ pc' = "none"
              /\ UNCHANGED todo
           \/ /\ f # {} /\ ~over
              /\ todo' = Targets(f)
              /\ stored' = IF Break = "StoredLate" THEN stored ELSE stored \cup Targets(f)
              /\ said' = IF client \in f THEN "not_known" ELSE said
              /\ pc' = "signal"
              /\ UNCHANGED <<stop, left>>
    /\ UNCHANGED <<host, theRun, round, asks, life, sig, hit>>

\* The processes one signal to `t` reaches. A gone one gets none. The group is
\* looked at again as the signal goes.
Reached(t) ==
    IF t \notin Live THEN {}
    ELSE IF grp[t] = t /\ ~Mixed(t) THEN {p \in Live : grp[p] = t}
    ELSE {t}

\* TERM ends some of them, or none. The client's trap runs first. KILL ends all,
\* but for what the host cannot end.
Signal(t) ==
    /\ tree = "up" /\ pc = "signal" /\ t \in todo
    /\ LET r == Reached(t)
           term == stop = "asked"
       IN  \E dead \in SUBSET r :
             /\ term => client \notin dead
             /\ ~term /\ ~Stuck => dead = r
             /\ st' = [p \in Procs |-> IF p \in dead THEN "gone" ELSE st[p]]
             /\ trapped' = (trapped \/ (term /\ client \in r))
             /\ hit' = (hit \/ r \cap other # {} \/ (Break \in {"PidAlone", "NumberAlone"} /\ t \in reused))
    /\ sig' = sig \cup {t}
    /\ todo' = todo \ {t}
    /\ UNCHANGED <<up, grp, ses, other, reused, client, run, theRow, life, pc, seen>>

\* All of the round is signaled: the row says so, and the grace begins.
Sent ==
    /\ tree = "up" /\ pc = "signal" /\ todo = {}
    /\ stored' = IF Break = "StoredLate" THEN stored \cup sig ELSE stored
    /\ IF stop = "asked"
         THEN stop' = "termed" /\ UNCHANGED <<round, said, seen>> /\ pc' = "wait"
         ELSE /\ round' = IF round < MaxRounds THEN round + 1 ELSE round
              /\ IF Break = "SaidEarly"
                   THEN /\ stop' = "stopped" /\ said' = RunSaid
                        /\ seen' = seen \cup Whole /\ pc' = "none"
                   ELSE stop' = "killed" /\ pc' = "wait" /\ UNCHANGED <<said, seen>>
    /\ UNCHANGED <<host, theRun, left, asks, life, todo, sig, hit>>

\* A read in the grace: it stores what it found, and signals nothing. One that finds
\* nothing answers at once, which is Grace and then Read.
Poll ==
    /\ tree = "up" /\ pc = "wait" /\ Found # {}
    /\ seen' = seen \cup Whole
    /\ stored' = IF Break = "PollForgets" THEN stored ELSE stored \cup Targets(Found)
    /\ said' = IF client \in Found THEN "not_known" ELSE said
    /\ UNCHANGED <<host, theRun, stop, round, left, asks, life, pc, todo, sig, hit>>

Grace ==
    /\ tree = "up" /\ pc = "wait"
    /\ pc' = "read"
    /\ UNCHANGED <<host, theRun, theRow, life, todo, ghosts>>

Crash ==
    /\ tree = "up" /\ crashes < MaxCrashes
    /\ tree' = "down" /\ crashes' = crashes + 1
    /\ pc' = "none" /\ todo' = {}
    /\ UNCHANGED <<host, theRun, theRow, ghosts>>

\* A start goes on from the row.
Recover ==
    /\ tree = "down" /\ tree' = "up"
    /\ pc' = CASE stop = "asked" -> "read"
               [] stop \in {"termed", "killed"} -> "wait"
               [] OTHER -> "none"
    /\ UNCHANGED <<host, theRun, theRow, crashes, todo, ghosts>>

Next ==
    \/ \E p, q \in Procs : Start(p, q) \/ \E r \in Procs : Joined(p, q, r)
    \/ \E p \in Procs : Ends(p) \/ Reuse(p) \/ Signal(p)
    \/ TrapAsks \/ Ask \/ Read \/ Sent \/ Poll \/ Grace \/ Crash \/ Recover

\* No fairness on the host, the person or a crash.
Fairness ==
    /\ WF_vars(Read) /\ WF_vars(Sent) /\ WF_vars(Grace) /\ WF_vars(Recover)
    /\ WF_vars(\E p \in Procs : Signal(p))

Spec == Init /\ [][Next]_vars /\ Fairness

\* A constraint for the break with four processes: no pid is used again, and none
\* starts once the first read is over.
Small == reused = {} /\ (stop = "asked" /\ pc # "read" => \A p \in Procs : st[p] # "none")

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ st \in [Procs -> {"none", "run", "gone"}]
    /\ up \in [Procs -> Procs] /\ grp \in [Procs -> Procs] /\ ses \in [Procs -> Procs]
    /\ other \subseteq Procs /\ reused \subseteq Procs
    /\ client \in Procs \cup {"none"}
    /\ trapped \in BOOLEAN /\ run \in {"on", "canceled"}
    /\ stop \in {"none"} \cup UnderWay \cup Answers
    /\ stored \subseteq Procs /\ todo \subseteq Procs /\ left \subseteq Procs
    /\ round \in 0..MaxRounds /\ said \in {"none", "not_known", "canceled"}
    /\ tree \in {"up", "down"} /\ pc \in {"none", "read", "signal", "wait"}
    /\ crashes \in 0..MaxCrashes /\ asks \in 0..MaxAsks
    /\ seen \subseteq Procs /\ sig \subseteq Procs /\ hit \in BOOLEAN

\* "stopped" and "gone" are said, and stay true, of all that a read could see.
StoppedIsTrue == stop \in {"stopped", "gone"} => seen \cap Live = {}

\* Only the command's own processes are signaled.
OnlyItsOwn == ~hit

\* Each target is on the row before its signal.
StoredFirst == sig \subseteq stored

\* An "unknown" names what is left.
UnknownNames == stop = "unknown" => left # {}

\* A run is said to be canceled only when it is, and only of a client found.
CancelIsTrue ==
    /\ said = "canceled" => run = "canceled"
    /\ said # "none" => client \in seen

\* A move's stop never runs the client's trap, so its run goes on.
MoveKeepsRun == By = "move" => ~trapped /\ run = "on"

\* Where KILL ends every process, a stop does not end as "unknown".
KillEnds == ~Stuck => stop # "unknown"

\* Every stop has its answer, through a restart too.
StopEnds == stop \in UnderWay ~> stop \in Answers

=============================================================================
