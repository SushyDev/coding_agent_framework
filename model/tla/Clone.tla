------------------------------- MODULE Clone -------------------------------
(***************************************************************************)
(* A run's own database on a pool host (F-372, F-386, F-408). The host's   *)
(* PostgreSQL server (F-378) holds one template per migrations digest,     *)
(* built once by running the app's migrate command against a fresh         *)
(* database, then marked a template that takes no connection, and renamed  *)
(* into its name `caf_<instance>_tpl_<digest>` only once whole. A new      *)
(* digest makes a new template; none is rebuilt in place. Each run clones  *)
(* its own database, `caf_<instance>_job_<id>`, from its digest's template *)
(* before its command starts, and the clone is dropped once the run's end  *)
(* is read. At its start, `Jobs` sweeps the host: it drops every build a   *)
(* restart cut, every clone whose job is not open (ended, or its row       *)
(* gone), and every template unused for the bound that is not the newest   *)
(* (the one last built or cloned from) of its migrations.                  *)
(*                                                                         *)
(* A run's extra databases (F-408): while it runs, a run may make more     *)
(* databases under its own prefix, `caf_<instance>_x<hash>_`, the hash     *)
(* the first 8 hex digits of a SHA-256 of its job's id. The drop after its *)
(* end drops every database of its prefix with its clone, and the sweep    *)
(* drops every prefix whose run is not open. Two ids may hash alike: a     *)
(* run's clone is refused while another run of its prefix whose row is     *)
(* there holds one (`prefix_taken`). The spec gives j1 and j2 one prefix.  *)
(*                                                                         *)
(* Every name holds the `Jobs` instance's own name (F-386), and a sweep    *)
(* reads only its own instance's names, so instances on one server share   *)
(* no database: the spec is one instance's.                                *)
(*                                                                         *)
(* Models CodingAgentFramework.Jobs (run/6's `db:` steps: the template's   *)
(* build, the clone, the drop once the row holds its end, the sweep at its *)
(* start, the prefix's guard) and CodingAgentFramework.Jobs.Database (the  *)
(* host-side steps).                                                       *)
(*                                                                         *)
(* Two runs that need the same template while it is being built: the one  *)
(* that created the build database builds it, and the other is refused    *)
(* `template_busy` at once (decided, F-372: no hidden wait). The build's   *)
(* create is atomic in the server. A run that checked for the template     *)
(* before another's build was renamed may build again: its rename then     *)
(* finds the name taken, and it drops its own build and clones the one     *)
(* there, so the template is never replaced.                               *)
(*                                                                         *)
(* A template's retirement is only in the sweep at a start: a restart has  *)
(* ended every run not started, so no run is between its template's check  *)
(* and its clone then. The bound is not modeled: any template not the      *)
(* newest may be past it. Its digest's next run builds it again.           *)
(*                                                                         *)
(* Alone, the spec has three runs and two digests, each run asked once.    *)
(* The job's own start, fence and end are Copy.tla's and RemoteRun.tla's;  *)
(* here a run starts, or is refused before its start, and ends. A restart  *)
(* ends every run not yet started (interrupted) and leaves a running one   *)
(* owed; its sweep follows in the same step, as `Jobs`' start does.        *)
(*                                                                         *)
(* Fairness: the drop of an ended run's clone (each settle tries it        *)
(* again), the steps of a run under way. Asks, the end of a running job,   *)
(* an extra database's create, restarts and a row's removal get none.      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Clone_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break   \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "Shared",       \* the clone is named for the digest, so runs of one digest share it
    "DropEarly",    \* the clone is dropped once the run's end is asked for, while it may still run
    "RetireAnytime", \* a template is retired away from a start, while a run may still clone from it
    "CloneOnly",    \* the drop and the sweep drop the clone alone, not the run's prefix
    "PrefixTaken"   \* a run clones while another run of its prefix holds a clone
}

ASSUME Break \in Breaks

Jobs == {"j1", "j2", "j3"}
Digests == {"d1", "d2"}
None == "none"

\* The database a run's clone is: its own job's, or (Shared) its digest's.
Name(j, d) == IF Break = "Shared" THEN d ELSE j
Names == Jobs \cup Digests

\* The run's prefix: j1's and j2's ids hash alike.
Prefixes == {"p12", "p3"}
Prefix(j) == IF j = "j3" THEN "p3" ELSE "p12"

\* idle: not asked; asked: its row written, its copy synced; building: it builds its digest's
\* template; built: its build is in place (or another's was); cloned: its clone made, its
\* start not yet sent; running: its command may run; ended: its row holds an end (exited, refused, interrupted, ...); gone: its row removed.
States == {"idle", "asked", "building", "built", "cloned", "running", "ended", "gone"}
Open == {"asked", "building", "built", "cloned", "running"}

VARIABLES
    state,     \* j -> one of States
    dig,       \* j -> the digest its migrations hash to, or None before it is asked
    ready,     \* d -> the template caf_<instance>_tpl_<d> is there, whole
    building,  \* d -> the run whose build database caf_<instance>_tpl_<d>_build is there, or None
    gen,       \* ghost: d -> how many times d's template was put in place
    dbs,       \* n -> the runs that use database n (a clone); {} when it is not there
    latest,    \* the digest whose template was last put in place or cloned from, or None
    extra      \* p -> some database of prefix p is there (a run's extras, any number)

vars == <<state, dig, ready, building, gen, dbs, latest, extra>>

\* Run j may yet clone from d's template: it is asked, builds, or has its template and no clone.
MayClone(j, d) == dig[j] = d /\ state[j] \in {"asked", "building", "built"}

\* Run j's clone is there.
HasClone(j) == \E n \in Names : j \in dbs[n]

\* Another run of j's prefix, whose row is there, holds a clone: j's clone is refused.
PrefixTaken(j) ==
    \E k \in Jobs \ {j} : Prefix(k) = Prefix(j) /\ state[k] # "gone" /\ HasClone(k)

-----------------------------------------------------------------------------

Init ==
    /\ state = [j \in Jobs |-> "idle"]
    /\ dig = [j \in Jobs |-> None]
    /\ ready = [d \in Digests |-> FALSE]
    /\ building = [d \in Digests |-> None]
    /\ gen = [d \in Digests |-> 0]
    /\ dbs = [n \in Names |-> {}]
    /\ latest = None
    /\ extra = [p \in Prefixes |-> FALSE]

\* The run's row is written and its copy synced; its digest is of the files the app names.
Ask(j) ==
    /\ state[j] = "idle"
    /\ \E d \in Digests :
        /\ dig' = [dig EXCEPT ![j] = d]
        /\ state' = [state EXCEPT ![j] = "asked"]
    /\ UNCHANGED <<ready, building, gen, dbs, latest, extra>>

\* The run creates its digest's build database: one create succeeds. Its check for the
\* template came first and may be stale, so the template may already be there.
BuildStart(j) ==
    /\ state[j] = "asked"
    /\ building[dig[j]] = None
    /\ building' = [building EXCEPT ![dig[j]] = j]
    /\ state' = [state EXCEPT ![j] = "building"]
    /\ UNCHANGED <<dig, ready, gen, dbs, latest, extra>>

\* Another run's build is there: refused template_busy, at once.
Busy(j) ==
    /\ state[j] = "asked"
    /\ ~ready[dig[j]]
    /\ building[dig[j]] \notin {None, j}
    /\ state' = [state EXCEPT ![j] = "ended"]
    /\ UNCHANGED <<dig, ready, building, gen, dbs, latest, extra>>

\* The migrate command exited 0: the build is marked a template and renamed into place, and its
\* comment names it used now. A name already taken keeps its template, and this build is dropped.
BuildDone(j) ==
    /\ state[j] = "building"
    /\ building[dig[j]] = j
    /\ building' = [building EXCEPT ![dig[j]] = None]
    /\ ready' = [ready EXCEPT ![dig[j]] = TRUE]
    /\ gen' = [gen EXCEPT ![dig[j]] = IF ready[dig[j]] THEN @ ELSE @ + 1]
    /\ latest' = IF ready[dig[j]] THEN latest ELSE dig[j]
    /\ state' = [state EXCEPT ![j] = "built"]
    /\ UNCHANGED <<dig, dbs, extra>>

\* The migrate command failed: the build is dropped, and the run refused.
BuildFail(j) ==
    /\ state[j] = "building"
    /\ building[dig[j]] = j
    /\ building' = [building EXCEPT ![dig[j]] = None]
    /\ state' = [state EXCEPT ![j] = "ended"]
    /\ UNCHANGED <<dig, ready, gen, dbs, latest, extra>>

\* The clone: the template's comment names it used now, then CREATE DATABASE
\* caf_<instance>_job_<id> TEMPLATE caf_<instance>_tpl_<digest>. A name already there is
\* refused; under Shared the run takes the one there. A template no longer there (only a
\* retirement away from a start drops one under a run) refuses the clone. Before it, the row's
\* write of its clone's name is refused prefix_taken while another run of its prefix whose row is
\* there names a clone (PrefixTaken: not).
MakeClone(j) ==
    /\ \/ state[j] = "built"
       \/ state[j] = "asked" /\ ready[dig[j]]
    /\ IF ~ready[dig[j]] \/ (PrefixTaken(j) /\ Break # "PrefixTaken")
       THEN /\ state' = [state EXCEPT ![j] = "ended"]
            /\ UNCHANGED <<dbs, latest>>
       ELSE /\ latest' = dig[j]
            /\ LET n == Name(j, dig[j]) IN
                IF dbs[n] = {} \/ Break = "Shared"
                THEN /\ dbs' = [dbs EXCEPT ![n] = @ \cup {j}]
                     /\ state' = [state EXCEPT ![j] = "cloned"]
                ELSE /\ state' = [state EXCEPT ![j] = "ended"]
                     /\ UNCHANGED dbs
    /\ UNCHANGED <<dig, ready, building, gen, extra>>

\* The start is sent, or refused before it (fence, forward, a row no longer asked).
Start(j) ==
    /\ state[j] = "cloned"
    /\ state' = [state EXCEPT ![j] = "running"]
    /\ UNCHANGED <<dig, ready, building, gen, dbs, latest, extra>>

Refuse(j) ==
    /\ state[j] = "cloned"
    /\ state' = [state EXCEPT ![j] = "ended"]
    /\ UNCHANGED <<dig, ready, building, gen, dbs, latest, extra>>

\* The job's end is read and written to its row.
End(j) ==
    /\ state[j] = "running"
    /\ state' = [state EXCEPT ![j] = "ended"]
    /\ UNCHANGED <<dig, ready, building, gen, dbs, latest, extra>>

\* The running job makes an extra database under its prefix, `CAF_DB_PREFIX`.
MakeExtra(j) ==
    /\ state[j] = "running"
    /\ ~extra[Prefix(j)]
    /\ extra' = [extra EXCEPT ![Prefix(j)] = TRUE]
    /\ UNCHANGED <<state, dig, ready, building, gen, dbs, latest>>

\* The drop of the run's clone and of every database of its prefix, once its row holds its end
\* (DropEarly: while it runs; CloneOnly: the clone alone). The code drops the prefix first and
\* the clone then; a drop not answered leaves the row naming its clone, and is tried again.
Drop(j) ==
    /\ state[j] \in IF Break = "DropEarly" THEN {"running", "ended"} ELSE {"ended"}
    /\ \E n \in Names :
        /\ j \in dbs[n]
        /\ dbs' = [dbs EXCEPT ![n] = {}]
    /\ extra' = IF Break = "CloneOnly" THEN extra ELSE [extra EXCEPT ![Prefix(j)] = FALSE]
    /\ UNCHANGED <<state, dig, ready, building, gen, latest>>

\* A row is removed (an app's cleanup), maybe before its clone's drop got through.
Gone(j) ==
    /\ state[j] = "ended"
    /\ state' = [state EXCEPT ![j] = "gone"]
    /\ UNCHANGED <<dig, ready, building, gen, dbs, latest, extra>>

\* A restart: a run not yet started is interrupted; a running one is owed, and stays. Then the
\* sweep drops every build, every clone none of whose runs is open, every prefix none of whose
\* runs is open (CloneOnly: not), and any templates past the bound but the newest (which ones
\* are past it is not modeled).
Restart ==
    /\ \E j \in Jobs : state[j] \in Open
    /\ state' = [j \in Jobs |-> IF state[j] \in {"asked", "building", "built", "cloned"}
                                 THEN "ended" ELSE state[j]]
    /\ building' = [d \in Digests |-> None]
    /\ dbs' = [n \in Names |-> IF \E j \in dbs[n] : state'[j] \in Open THEN dbs[n] ELSE {}]
    /\ extra' = [p \in Prefixes |->
                    /\ extra[p]
                    /\ \/ Break = "CloneOnly"
                       \/ \E j \in Jobs : Prefix(j) = p /\ state'[j] \in Open]
    /\ \E old \in SUBSET {d \in Digests : ready[d] /\ d # latest} :
        ready' = [d \in Digests |-> ready[d] /\ d \notin old]
    /\ UNCHANGED <<dig, gen, latest>>

\* RetireAnytime: the retirement away from a start, as on a beat, where a run may be between its
\* template's check and its clone.
Retire(d) ==
    /\ Break = "RetireAnytime"
    /\ ready[d]
    /\ d # latest
    /\ ready' = [ready EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<state, dig, building, gen, dbs, latest, extra>>

\* Every run has ended and every clone is dropped: nothing is left to do.
Done ==
    /\ \A j \in Jobs : state[j] \in {"ended", "gone"}
    /\ UNCHANGED vars

Next ==
    \/ \E j \in Jobs :
        \/ Ask(j) \/ BuildStart(j) \/ Busy(j) \/ BuildDone(j) \/ BuildFail(j)
        \/ MakeClone(j) \/ Start(j) \/ Refuse(j) \/ End(j) \/ MakeExtra(j) \/ Drop(j) \/ Gone(j)
    \/ Restart
    \/ \E d \in Digests : Retire(d)
    \/ Done

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A j \in Jobs :
        /\ WF_vars(Drop(j))
        /\ WF_vars(BuildStart(j) \/ Busy(j) \/ MakeClone(j))
        /\ WF_vars(BuildDone(j) \/ BuildFail(j))
        /\ WF_vars(Start(j) \/ Refuse(j))

-----------------------------------------------------------------------------

TypeOK ==
    /\ state \in [Jobs -> States]
    /\ dig \in [Jobs -> Digests \cup {None}]
    /\ ready \in [Digests -> BOOLEAN]
    /\ building \in [Digests -> Jobs \cup {None}]
    /\ gen \in [Digests -> 0..Cardinality(Jobs)]
    /\ dbs \in [Names -> SUBSET Jobs]
    /\ latest \in Digests \cup {None}
    /\ extra \in [Prefixes -> BOOLEAN]

\* A run's clone is there from before its start until its end is read.
CloneBeforeStart ==
    \A j \in Jobs : state[j] = "running" => \E n \in Names : j \in dbs[n]

\* No two runs share a clone.
NoSharedClone == \A n \in Names : Cardinality(dbs[n]) <= 1

\* A template is put in place whole and never replaced while it is there: a later build of its
\* digest is dropped. Only a sweep at a start retires one.
TemplateImmutable ==
    /\ [](\A d \in Digests : ready[d] => gen[d] >= 1)
    /\ [][\A d \in Digests : ready[d] /\ ready'[d] => gen'[d] = gen[d]]_vars

\* A template in use, one a run may yet clone from, or the newest, is never dropped.
TemplateKeptWhileUsed ==
    [][\A d \in Digests : ready[d] /\ ~ready'[d] =>
            /\ d # latest
            /\ ~\E j \in Jobs : MayClone(j, d) /\ state'[j] = state[j]]_vars

\* A clone is made only from a template there, whole.
CloneFromTemplate ==
    [][\A j \in Jobs : state[j] # "cloned" /\ state'[j] = "cloned" => ready[dig[j]]]_vars

\* A run whose row holds its end has its clone dropped, unless its row is gone first.
DropAfterEnd ==
    \A j \in Jobs : state[j] = "ended" ~> (state[j] = "gone" \/ \A n \in Names : j \notin dbs[n])

\* The sweep at a start leaves no clone, and no database of a prefix, without an open run.
SweepDropsOrphans ==
    [][Restart =>
        /\ \A n \in Names : \A j \in dbs'[n] : state'[j] \in Open
        /\ \A p \in Prefixes : extra'[p] => \E j \in Jobs : Prefix(j) = p /\ state'[j] \in Open]_vars

\* No database of a run's prefix outlives its clone: a prefix's databases are there only while a
\* run of the prefix holds its clone. With DropAfterEnd, the drop after a run's end leaves none,
\* and with SweepDropsOrphans, a run whose row went first leaves none past the next start.
NoExtraWithoutClone ==
    \A p \in Prefixes : extra[p] => \E j \in Jobs : Prefix(j) = p /\ HasClone(j)

\* A running job's extra databases are never dropped under it: not by another run's drop.
ExtrasKeptWhileRunning ==
    [][\A j \in Jobs :
        state[j] = "running" /\ state'[j] = "running" /\ extra[Prefix(j)] => extra'[Prefix(j)]]_vars

=============================================================================
