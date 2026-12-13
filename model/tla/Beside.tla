------------------------------- MODULE Beside -------------------------------
(***************************************************************************)
(* A run's group of trees on its job's host (F-611, F-615). A project's    *)
(* build may read sibling checkouts beside its own top level, each by its  *)
(* checkout's folder name. A run's copy is a group,                        *)
(* `copies/<project>/<copy name>/`: its own tree sits in it at its         *)
(* checkout's folder name, and each sibling the run names (`caf-run        *)
(* --beside <checkout>`) at its own folder name, so every repository is at *)
(* its checkout name, as on the workstation. The group has one turn and    *)
(* one lock: the run takes the turn once, then syncs each sibling and its  *)
(* own tree in turn under it, each a sync as Copy.tla models it, its host  *)
(* side under the group's lock, a cut sync's turn kept until its host side *)
(* can no longer take the lock. The job starts in its own tree.            *)
(*                                                                         *)
(* Two runs of one project in two worktrees have two groups, so they never *)
(* share a sibling's folder. Two runs of one worktree share its group, and *)
(* the turn keeps them apart.                                              *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Copies.Held  ready/4: the group's turn taken, each sibling then its   *)
(*                own tree synced, in order; a refusal of any refuses the  *)
(*                run; one refused before its sync began gives the turn    *)
(*                back;                                                    *)
(*   Copies       take/3, sync/5 and give_back/3 as they are, tree/1 for   *)
(*                a tree's folder in its group; the turn's row (durable)   *)
(*                and its settle at a restart;                             *)
(*   the host's side of a sync: the group's lock, which a side may wait    *)
(*                for until its deadline and hold past its caller's end.   *)
(*                                                                         *)
(* Left abstract (Copy.tla checks them): the push, the reset and the rsync *)
(* are one host side; the record, the job's run and its end; the           *)
(* connection, whose drop is one step that cuts a sync's call. A cut side  *)
(* that holds the lock either completes or stops partway. Time is the      *)
(* lock's deadline, which passes at any step for a side still waiting.     *)
(* The name check (`Copies.beside/2`) is assumed: no sibling is named as   *)
(* the run's own checkout, and none twice.                                 *)
(*                                                                         *)
(* Fairness: the framework's and the host's steps happen while they stay   *)
(* possible, and the lock's deadline comes. Asks, drops and restarts       *)
(* happen or not.                                                          *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Beside_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,        \* "none", or the guard removed (see Breaks)
    MaxRestarts   \* restarts of the framework

Breaks == {
    "none",
    "SkipRefused",      \* a tree whose sync was refused is passed over and the job starts
    "GiveBackAtCut",    \* a cut sync gives the group's turn back at once
    "KeepTaken",        \* a sync refused before it began keeps the group's turn taken
    "SharedSibling",    \* a sibling goes to one folder every group shares, as before F-615
    "OwnAtWorktreeName" \* the run's own tree sits at its worktree's name, not its checkout's
}

ASSUME Break \in Breaks /\ MaxRestarts \in Nat

\* r1 and r2 work in two worktrees of one project, w1 and w2; r3 is a second run in w1.
Runs == {"r1", "r2", "r3"}
Groups == {"w1", "w2"}
Group == [r \in Runs |-> IF r = "r2" THEN "w2" ELSE "w1"]
\* The project's checkout's folder name, the one its siblings' builds look for.
Checkout == "app"
\* r1 names two sibling checkouts, r2 one of the same: in one shared folder they would meet.
Sibs == [r \in Runs |-> CASE r = "r1" -> {"s", "t"} [] r = "r2" -> {"s"} [] OTHER -> {}]
Names == {Checkout, "s", "t"}
\* A folder on the host: a group and a name inside it.
Folders == Groups \X (Names \cup Groups)
None == "none"
NoFolder == <<None, None>>

\* The name check refused a sibling named as the run's own checkout.
ASSUME \A r \in Runs : Checkout \notin Sibs[r]

\* Where run r's sync of tree n writes (`Copies.tree/1`): in its group, at the tree's name.
Place(r, n) ==
    CASE Break = "SharedSibling" /\ n # Checkout -> <<"w1", n>>
      [] Break = "OwnAtWorktreeName" /\ n = Checkout -> <<Group[r], Group[r]>>
      [] OTHER -> <<Group[r], n>>

\* The group a folder is in, whose turn and lock guard it.
GroupOf(f) == f[1]

\* idle: not asked; sibs: syncing its siblings; own: syncing its own tree; ready: its own tree
\* synced, the start being sent; started: its job
\* was sent; refused: nothing ran; gone: a restart ended its call before it started.
Pcs == {"idle", "sibs", "own", "ready", "started", "refused", "gone"}
Ends == {"started", "refused", "gone"}
\* The group's row: Copies.Table's state.
Rows == {"free", "taken", "syncing", "synced", "cut"}
\* A sync call's view of its host side: busy, done (completed), lockless (it never took the
\* lock and has exited: the turn goes back at once), cut (a drop cut the call).
Locals == {"none", "busy", "done", "lockless", "cut"}

VARIABLES
    pc,        \* r -> one of Pcs
    todo,      \* r -> the siblings r has still to sync
    cur,       \* r -> the tree r's call syncs now, or None
    local,     \* r -> one of Locals
    turn,      \* g -> the run whose turn the group's row holds, or None (durable)
    row,       \* g -> one of Rows (durable)
    side,      \* r -> r's host side: "none", "waiting" for the lock, or "holding" it
    dest,      \* r -> the folder r's host side writes, or NoFolder
    lock,      \* g -> the run whose host side holds the group's lock, or None
    restarts,  \* restarts so far
    synced     \* ghost: r -> the folders whose sync by r completed

vars == <<pc, todo, cur, local, turn, row, side, dest, lock, restarts, synced>>

-----------------------------------------------------------------------------

Init ==
    /\ pc = [r \in Runs |-> "idle"]
    /\ todo = [r \in Runs |-> {}]
    /\ cur = [r \in Runs |-> None]
    /\ local = [r \in Runs |-> "none"]
    /\ turn = [g \in Groups |-> None]
    /\ row = [g \in Groups |-> "free"]
    /\ side = [r \in Runs |-> "none"]
    /\ dest = [r \in Runs |-> NoFolder]
    /\ lock = [g \in Groups |-> None]
    /\ restarts = 0
    /\ synced = [r \in Runs |-> {}]

\* A run is asked for, once, and takes its group's turn (Copies.take/3): a free row is taken; a
\* held one refuses the run at once (turn_held).
Ask(r) ==
    LET g == Group[r] IN
    /\ pc[r] = "idle"
    /\ IF row[g] = "free"
       THEN /\ pc' = [pc EXCEPT ![r] = IF Sibs[r] = {} THEN "own" ELSE "sibs"]
            /\ todo' = [todo EXCEPT ![r] = Sibs[r]]
            /\ row' = [row EXCEPT ![g] = "taken"]
            /\ turn' = [turn EXCEPT ![g] = r]
       ELSE /\ pc' = [pc EXCEPT ![r] = "refused"]
            /\ UNCHANGED <<todo, row, turn>>
    /\ UNCHANGED <<cur, local, side, dest, lock, restarts, synced>>

\* The tree r syncs next: a sibling still to sync, or, once none is left, its own.
Next(r) ==
    IF pc[r] = "sibs" THEN todo[r] ELSE IF pc[r] = "own" THEN {Checkout} ELSE {}

\* Copies.sync/5 begins on tree n: the row says syncing, and its host side is sent to n's
\* folder; it waits for the group's lock.
Begin(r, n) ==
    LET g == Group[r] IN
    /\ cur[r] = None
    /\ n \in Next(r)
    /\ row[g] \in {"taken", "synced"} /\ turn[g] = r
    /\ side[r] = "none"
    /\ cur' = [cur EXCEPT ![r] = n]
    /\ row' = [row EXCEPT ![g] = "syncing"]
    /\ side' = [side EXCEPT ![r] = "waiting"]
    /\ dest' = [dest EXCEPT ![r] = Place(r, n)]
    /\ local' = [local EXCEPT ![r] = "busy"]
    /\ UNCHANGED <<pc, todo, turn, lock, restarts, synced>>

\* Copies.sync/5 refuses before it begins (no git on the host, a folder that is not a
\* checkout, an index git cannot write): nothing was sent, so the group's turn goes back.
Unready(r) ==
    LET g == Group[r] IN
    /\ cur[r] = None
    /\ pc[r] \in {"sibs", "own"}
    /\ row[g] \in {"taken", "synced"} /\ turn[g] = r
    /\ pc' = [pc EXCEPT ![r] = "refused"]
    /\ row' = IF Break = "KeepTaken" THEN row ELSE [row EXCEPT ![g] = "free"]
    /\ turn' = IF Break = "KeepTaken" THEN turn ELSE [turn EXCEPT ![g] = None]
    /\ UNCHANGED <<todo, cur, local, side, dest, lock, restarts, synced>>

\* The host side takes the group's lock, while it is free, and writes its folder.
SideLock(r) ==
    LET g == Group[r] IN
    /\ side[r] = "waiting"
    /\ lock[g] = None
    /\ side' = [side EXCEPT ![r] = "holding"]
    /\ lock' = [lock EXCEPT ![g] = r]
    /\ UNCHANGED <<pc, todo, cur, local, turn, row, dest, restarts, synced>>

\* The host side completes and lets the lock go. Its call, if it still waits, reads it done.
SideDone(r) ==
    /\ side[r] = "holding"
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ lock' = [lock EXCEPT ![Group[r]] = None]
    /\ dest' = [dest EXCEPT ![r] = NoFolder]
    /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "done"] ELSE local
    /\ UNCHANGED <<pc, todo, cur, turn, row, restarts, synced>>

\* A host side whose call was cut or ended notices, and stops partway.
SideStops(r) ==
    /\ side[r] = "holding"
    /\ local[r] # "busy"
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ lock' = [lock EXCEPT ![Group[r]] = None]
    /\ dest' = [dest EXCEPT ![r] = NoFolder]
    /\ UNCHANGED <<pc, todo, cur, local, turn, row, restarts, synced>>

\* The lock's deadline passes for a side still waiting: it exits, never having taken it, and
\* says so to its call if that still waits (`caf-copies: lock not taken`).
SideExpires(r) ==
    /\ side[r] = "waiting"
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ dest' = [dest EXCEPT ![r] = NoFolder]
    /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "lockless"] ELSE local
    /\ UNCHANGED <<pc, todo, cur, turn, row, lock, restarts, synced>>

\* A drop cuts the sync's call; its host side may still wait for the lock or write.
Cut(r) ==
    /\ local[r] = "busy"
    /\ local' = [local EXCEPT ![r] = "cut"]
    /\ UNCHANGED <<pc, todo, cur, turn, row, side, dest, lock, restarts, synced>>

\* Copies' finish, then Held.ready's next step. A tree synced leaves the row synced, under the
\* run's turn, and the run goes on to its next tree. A lockless sync's turn goes back at once
\* and a cut one's is kept (`cut`); either refuses the run.
Finish(r) ==
    LET g == Group[r]
        n == cur[r]
        refusedOn == local[r] \in {"lockless", "cut"}
        goOn == local[r] = "done" \/ (refusedOn /\ n # Checkout /\ Break = "SkipRefused")
        left == todo[r] \ {n}
    IN
    /\ n # None
    /\ local[r] \in {"done", "lockless", "cut"}
    /\ row[g] = "syncing" /\ turn[g] = r
    /\ synced' = IF local[r] = "done"
                 THEN [synced EXCEPT ![r] = @ \cup {Place(r, n)}] ELSE synced
    /\ local' = [local EXCEPT ![r] = "none"]
    /\ cur' = [cur EXCEPT ![r] = None]
    /\ IF goOn
       THEN /\ row' = [row EXCEPT ![g] = "synced"]
            /\ UNCHANGED turn
            /\ todo' = [todo EXCEPT ![r] = left]
            /\ pc' = [pc EXCEPT ![r] =
                    IF n = Checkout THEN "ready" ELSE IF left = {} THEN "own" ELSE "sibs"]
       ELSE /\ row' = [row EXCEPT ![g] =
                         IF local[r] = "cut" /\ Break # "GiveBackAtCut" THEN "cut" ELSE "free"]
            /\ turn' = [turn EXCEPT ![g] =
                          IF local[r] = "cut" /\ Break # "GiveBackAtCut" THEN r ELSE None]
            /\ pc' = [pc EXCEPT ![r] = "refused"]
            /\ UNCHANGED todo
    /\ UNCHANGED <<side, dest, lock, restarts>>

\* The job's start, in its own tree synced; the turn goes back once the start is settled
\* (Copy.tla checks the settle; here it is one step).
Start(r) ==
    LET g == Group[r] IN
    /\ pc[r] = "ready"
    /\ row[g] = "synced" /\ turn[g] = r
    /\ pc' = [pc EXCEPT ![r] = "started"]
    /\ row' = [row EXCEPT ![g] = "free"]
    /\ turn' = [turn EXCEPT ![g] = None]
    /\ UNCHANGED <<todo, cur, local, side, dest, lock, restarts, synced>>

\* A cut sync's turn frees itself once its host side can no longer take the lock.
CutFree(g) ==
    /\ row[g] = "cut"
    /\ turn[g] # None
    /\ side[turn[g]] = "none"
    /\ row' = [row EXCEPT ![g] = "free"]
    /\ turn' = [turn EXCEPT ![g] = None]
    /\ UNCHANGED <<pc, todo, cur, local, side, dest, lock, restarts, synced>>

\* A restart ends every call: a run not started is gone. Copies' settle: a sync under way is
\* cut, its turn kept; a row taken or synced goes back. Host sides live on.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ pc' = [r \in Runs |-> IF pc[r] \in {"sibs", "own", "ready"} THEN "gone" ELSE pc[r]]
    /\ cur' = [r \in Runs |-> None]
    /\ local' = [r \in Runs |-> "none"]
    /\ row' = [g \in Groups |->
                 IF row[g] = "syncing" THEN "cut"
                 ELSE IF row[g] \in {"taken", "synced"} THEN "free" ELSE row[g]]
    /\ turn' = [g \in Groups |->
                  IF row[g] \in {"syncing", "cut"} THEN turn[g] ELSE None]
    /\ UNCHANGED <<todo, side, dest, lock, synced>>

Step ==
    \/ \E r \in Runs :
          \/ Ask(r) \/ Unready(r) \/ Cut(r) \/ Finish(r) \/ Start(r)
          \/ SideLock(r) \/ SideDone(r) \/ SideStops(r) \/ SideExpires(r)
          \/ \E n \in Names : Begin(r, n)
    \/ \E g \in Groups : CutFree(g)
    \/ Restart

Spec ==
    /\ Init /\ [][Step]_vars
    /\ \A r \in Runs :
          /\ WF_vars(\E n \in Names : Begin(r, n))
          /\ WF_vars(Finish(r)) /\ WF_vars(Start(r))
          /\ WF_vars(SideLock(r) \/ SideExpires(r))
          /\ WF_vars(SideDone(r) \/ SideStops(r))
    /\ \A g \in Groups : WF_vars(CutFree(g))

-----------------------------------------------------------------------------

TypeOK ==
    /\ pc \in [Runs -> Pcs]
    /\ \A r \in Runs : todo[r] \subseteq Sibs[r]
    /\ cur \in [Runs -> Names \cup {None}]
    /\ local \in [Runs -> Locals]
    /\ turn \in [Groups -> Runs \cup {None}]
    /\ row \in [Groups -> Rows]
    /\ side \in [Runs -> {"none", "waiting", "holding"}]
    /\ dest \in [Runs -> Folders \cup {NoFolder}]
    /\ lock \in [Groups -> Runs \cup {None}]
    /\ restarts \in 0..MaxRestarts
    /\ \A r \in Runs : synced[r] \subseteq Folders

\* A run's job starts only once each of its siblings, and its own tree, was synced by it.
StartsAfterSiblings ==
    \A r \in Runs :
        pc[r] = "started" => \A n \in Sibs[r] \cup {Checkout} : Place(r, n) \in synced[r]

\* Each tree of a started run sits in the run's own group, and from any of them a build finds
\* every other at `../<its checkout name>`: the own tree by the project's checkout name, each
\* sibling by its own, all synced by that run.
ResolvesInGroup ==
    \A r \in Runs :
        pc[r] = "started" =>
            \A a, b \in Sibs[r] \cup {Checkout} :
                /\ GroupOf(Place(r, a)) = Group[r]
                /\ <<GroupOf(Place(r, a)), b>> \in synced[r]

\* Only the run that holds a group's turn writes in it on the host: a cut sync's host side
\* never writes under the next run's turn, and no run writes in another run's group.
WritesUnderTurn ==
    /\ \A g \in Groups : lock[g] # None => turn[g] = lock[g]
    /\ \A r \in Runs : side[r] = "holding" => turn[GroupOf(dest[r])] = r

\* Two runs never hold one group: neither its turn nor a host side writing in it at once.
OneRunPerGroup ==
    \A r1, r2 \in Runs, g \in Groups :
        LET holds(r) == turn[g] = r \/ (side[r] # "none" /\ GroupOf(dest[r]) = g)
        IN r1 # r2 => ~(holds(r1) /\ holds(r2))

\* Every run ends: its job started, or it was refused, or a restart ended its call.
RunsEnd == <>(\A r \in Runs : pc[r] \in Ends \cup {"idle"})

\* No turn is kept for ever: a refused, cut or ended run's turn goes back, so the group is
\* never left held.
TurnsGoBack == \A g \in Groups : row[g] # "free" ~> row[g] = "free"

=============================================================================
