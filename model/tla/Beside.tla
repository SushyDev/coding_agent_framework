------------------------------- MODULE Beside -------------------------------
(***************************************************************************)
(* A run's sibling copies, synced before its job (F-611). A project's      *)
(* build may read sibling checkouts beside its own top level. A run that   *)
(* names them (`caf-run --beside <checkout>`) syncs each into a copy of    *)
(* its own on the job's host, `copies/<project>/<basename>`, beside the    *)
(* run's own copy, before it syncs its own copy and starts its job. Each   *)
(* sibling sync is a sync as Copy.tla models it: the copy's turn taken     *)
(* first, its host side under the copy's lock, a cut sync's turn kept      *)
(* until its host side can no longer take the lock. A sibling copy is      *)
(* shared by every run of the project on that host, so two runs meet on    *)
(* it; once a sibling's sync completed, its turn goes back at once, since  *)
(* nothing starts in that copy.                                            *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Copies.Held  ready/4: each sibling taken, synced and given back, in   *)
(*                turn, before the run's own copy is taken; a sibling      *)
(*                whose take or sync is refused refuses the run;           *)
(*   Copies       take/3, sync/5 and give_back/3 as they are; the turn's   *)
(*                row (durable) and its settle at a restart;               *)
(*   the host's side of a sync: the copy's lock, which a side may wait     *)
(*                for until its deadline and hold past its caller's end.   *)
(*                                                                         *)
(* Left abstract (Copy.tla checks them): the push, the reset and the rsync *)
(* are one host side; the record, the job's run and its end; the           *)
(* connection, whose drop is one step that cuts a sync's call. A cut side  *)
(* that holds the lock either completes or stops partway. Time is the      *)
(* lock's deadline, which passes at any step for a side still waiting.     *)
(*                                                                         *)
(* Allowed by the design, not checked (Copy.tla's F-70 new-1): a later     *)
(* run's sync of a sibling changes its files under a job that started on   *)
(* it, as a later sync of the run's own copy does.                         *)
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
    "SkipRefused",   \* a sibling whose sync was refused is passed over and the job starts
    "GiveBackAtCut", \* a cut sibling sync gives its turn back at once
    "KeepTaken"      \* a sibling sync refused before it began keeps the turn taken
}

ASSUME Break \in Breaks /\ MaxRestarts \in Nat

Runs == {"r1", "r2"}
Own == [r \in Runs |-> IF r = "r1" THEN "o1" ELSE "o2"]
\* r1 names two sibling checkouts, r2 one of the same: they meet on "s".
Sibs == [r \in Runs |-> IF r = "r1" THEN {"s", "t"} ELSE {"s"}]
Copies == {"o1", "o2", "s", "t"}
None == "none"

\* A sibling is never the run's own copy: the name check refuses that before anything runs.
ASSUME \A r \in Runs : Own[r] \notin Sibs[r]

\* idle: not asked; sibs: syncing its siblings; own: syncing its own copy; started: its job
\* was sent; refused: nothing ran; gone: a restart ended its call before it started.
Pcs == {"idle", "sibs", "own", "started", "refused", "gone"}
Ends == {"started", "refused", "gone"}
\* The turn's row: Copies.Table's state.
Rows == {"free", "taken", "syncing", "synced", "cut"}
\* A sync call's view of its host side: busy, done (completed), lockless (it never took the
\* lock and has exited: the turn goes back at once), cut (a drop cut the call).
Locals == {"none", "busy", "done", "lockless", "cut"}

VARIABLES
    pc,        \* r -> one of Pcs
    todo,      \* r -> the siblings r has still to sync
    cur,       \* r -> the copy r's call syncs now, or None
    local,     \* r -> one of Locals
    turn,      \* c -> the run whose turn the row holds, or None (durable)
    row,       \* c -> one of Rows (durable)
    side,      \* c -> r -> "none", "waiting" for the lock, or "holding" it, on the host
    lock,      \* c -> the run whose host side holds the copy's lock, or None
    restarts,  \* restarts so far
    synced     \* ghost: r -> the copies whose sync by r completed

vars == <<pc, todo, cur, local, turn, row, side, lock, restarts, synced>>

-----------------------------------------------------------------------------

Init ==
    /\ pc = [r \in Runs |-> "idle"]
    /\ todo = [r \in Runs |-> {}]
    /\ cur = [r \in Runs |-> None]
    /\ local = [r \in Runs |-> "none"]
    /\ turn = [c \in Copies |-> None]
    /\ row = [c \in Copies |-> "free"]
    /\ side = [c \in Copies |-> [r \in Runs |-> "none"]]
    /\ lock = [c \in Copies |-> None]
    /\ restarts = 0
    /\ synced = [r \in Runs |-> {}]

\* A run is asked for, once: it syncs its siblings first, each in turn.
Ask(r) ==
    /\ pc[r] = "idle"
    /\ pc' = [pc EXCEPT ![r] = "sibs"]
    /\ todo' = [todo EXCEPT ![r] = Sibs[r]]
    /\ UNCHANGED <<cur, local, turn, row, side, lock, restarts, synced>>

\* The copy r takes next: a sibling still to sync, or, once none is left, its own.
Next(r) ==
    IF pc[r] = "sibs" THEN todo[r] ELSE IF pc[r] = "own" THEN {Own[r]} ELSE {}

\* Copies.take/3: a free row is taken; a held one refuses the run at once (turn_held). The
\* refusal of a sibling's take refuses the run, as its own copy's does.
Take(r, c) ==
    /\ cur[r] = None
    /\ c \in Next(r)
    /\ c \notin synced[r]
    /\ IF row[c] = "free"
       THEN /\ row' = [row EXCEPT ![c] = "taken"]
            /\ turn' = [turn EXCEPT ![c] = r]
            /\ cur' = [cur EXCEPT ![r] = c]
            /\ UNCHANGED pc
       ELSE /\ pc' = [pc EXCEPT ![r] = "refused"]
            /\ UNCHANGED <<row, turn, cur>>
    /\ UNCHANGED <<todo, local, side, lock, restarts, synced>>

\* Copies.sync/5 begins: its row says syncing, and its host side is sent; it waits for the lock.
Begin(r) ==
    /\ cur[r] # None
    /\ row[cur[r]] = "taken" /\ turn[cur[r]] = r
    /\ local[r] = "none"
    /\ row' = [row EXCEPT ![cur[r]] = "syncing"]
    /\ side' = [side EXCEPT ![cur[r]][r] = "waiting"]
    /\ local' = [local EXCEPT ![r] = "busy"]
    /\ UNCHANGED <<pc, todo, cur, turn, lock, restarts, synced>>

\* Copies.sync/5 refuses before it begins (no git on the host, a folder that is not a
\* checkout, an index git cannot write): nothing was sent, so the turn goes back at once.
Unready(r) ==
    LET c == cur[r]
        keep == Break = "KeepTaken" /\ c \in Sibs[r]
    IN
    /\ c # None
    /\ row[c] = "taken" /\ turn[c] = r
    /\ local[r] = "none"
    /\ pc' = [pc EXCEPT ![r] = "refused"]
    /\ cur' = [cur EXCEPT ![r] = None]
    /\ row' = IF keep THEN row ELSE [row EXCEPT ![c] = "free"]
    /\ turn' = IF keep THEN turn ELSE [turn EXCEPT ![c] = None]
    /\ UNCHANGED <<todo, local, side, lock, restarts, synced>>

\* The host side takes the copy's lock, while it is free, and writes.
SideLock(c, r) ==
    /\ side[c][r] = "waiting"
    /\ lock[c] = None
    /\ side' = [side EXCEPT ![c][r] = "holding"]
    /\ lock' = [lock EXCEPT ![c] = r]
    /\ UNCHANGED <<pc, todo, cur, local, turn, row, restarts, synced>>

\* The host side completes and lets the lock go. Its call, if it still waits, reads it done.
SideDone(c, r) ==
    /\ side[c][r] = "holding"
    /\ side' = [side EXCEPT ![c][r] = "none"]
    /\ lock' = [lock EXCEPT ![c] = None]
    /\ local' = IF cur[r] = c /\ local[r] = "busy"
                THEN [local EXCEPT ![r] = "done"] ELSE local
    /\ UNCHANGED <<pc, todo, cur, turn, row, restarts, synced>>

\* A host side whose call was cut or ended notices, and stops partway.
SideStops(c, r) ==
    /\ side[c][r] = "holding"
    /\ ~(cur[r] = c /\ local[r] = "busy")
    /\ side' = [side EXCEPT ![c][r] = "none"]
    /\ lock' = [lock EXCEPT ![c] = None]
    /\ UNCHANGED <<pc, todo, cur, local, turn, row, restarts, synced>>

\* The lock's deadline passes for a side still waiting: it exits, never having taken it, and
\* says so to its call if that still waits (`caf-copies: lock not taken`).
SideExpires(c, r) ==
    /\ side[c][r] = "waiting"
    /\ side' = [side EXCEPT ![c][r] = "none"]
    /\ local' = IF cur[r] = c /\ local[r] = "busy"
                THEN [local EXCEPT ![r] = "lockless"] ELSE local
    /\ UNCHANGED <<pc, todo, cur, turn, row, lock, restarts, synced>>

\* A drop cuts the sync's call; its host side may still wait for the lock or write.
Cut(r) ==
    /\ local[r] = "busy"
    /\ local' = [local EXCEPT ![r] = "cut"]
    /\ UNCHANGED <<pc, todo, cur, turn, row, side, lock, restarts, synced>>

\* Copies' finish, then Held.ready's next step. A sibling synced gives its turn back at once
\* and the run goes on; its own copy synced waits for the start. A lockless sync's turn goes
\* back at once and a cut one's is kept (`cut`); either refuses the run.
Finish(r) ==
    LET c == cur[r]
        sib == c \in Sibs[r]
        refusedOn == local[r] \in {"lockless", "cut"}
        goOn == local[r] = "done" \/ (refusedOn /\ sib /\ Break = "SkipRefused")
        left == todo[r] \ {c}
    IN
    /\ c # None
    /\ local[r] \in {"done", "lockless", "cut"}
    /\ row[c] = "syncing" /\ turn[c] = r
    /\ synced' = IF local[r] = "done" THEN [synced EXCEPT ![r] = @ \cup {c}] ELSE synced
    /\ local' = [local EXCEPT ![r] = "none"]
    /\ row' = [row EXCEPT ![c] =
                 IF local[r] = "cut" /\ Break # "GiveBackAtCut" THEN "cut"
                 ELSE IF local[r] = "done" /\ ~sib THEN "synced"
                 ELSE "free"]
    /\ turn' = [turn EXCEPT ![c] =
                  IF (local[r] = "cut" /\ Break # "GiveBackAtCut")
                     \/ (local[r] = "done" /\ ~sib)
                  THEN r ELSE None]
    /\ IF ~goOn
       THEN /\ pc' = [pc EXCEPT ![r] = "refused"]
            /\ cur' = [cur EXCEPT ![r] = None]
            /\ UNCHANGED todo
       ELSE IF sib
       THEN /\ todo' = [todo EXCEPT ![r] = left]
            /\ cur' = [cur EXCEPT ![r] = None]
            /\ pc' = [pc EXCEPT ![r] = IF left = {} THEN "own" ELSE "sibs"]
       ELSE UNCHANGED <<pc, todo, cur>>
    /\ UNCHANGED <<side, lock, restarts>>

\* The job's start, on its own copy synced; the turn goes back once the start is settled
\* (Copy.tla checks the settle; here it is one step).
Start(r) ==
    /\ pc[r] = "own"
    /\ cur[r] = Own[r]
    /\ row[Own[r]] = "synced" /\ turn[Own[r]] = r
    /\ pc' = [pc EXCEPT ![r] = "started"]
    /\ cur' = [cur EXCEPT ![r] = None]
    /\ row' = [row EXCEPT ![Own[r]] = "free"]
    /\ turn' = [turn EXCEPT ![Own[r]] = None]
    /\ UNCHANGED <<todo, local, side, lock, restarts, synced>>

\* A cut sync's turn frees itself once its host side can no longer take the lock.
CutFree(c) ==
    /\ row[c] = "cut"
    /\ turn[c] # None
    /\ side[c][turn[c]] = "none"
    /\ row' = [row EXCEPT ![c] = "free"]
    /\ turn' = [turn EXCEPT ![c] = None]
    /\ UNCHANGED <<pc, todo, cur, local, side, lock, restarts, synced>>

\* A restart ends every call: a run not started is gone. Copies' settle: a sync under way is
\* cut, its turn kept; a row taken or synced goes back. Host sides live on.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ pc' = [r \in Runs |-> IF pc[r] \in {"sibs", "own"} THEN "gone" ELSE pc[r]]
    /\ cur' = [r \in Runs |-> None]
    /\ local' = [r \in Runs |-> "none"]
    /\ row' = [c \in Copies |->
                 IF row[c] = "syncing" THEN "cut"
                 ELSE IF row[c] \in {"taken", "synced"} THEN "free" ELSE row[c]]
    /\ turn' = [c \in Copies |->
                  IF row[c] \in {"syncing", "cut"} THEN turn[c] ELSE None]
    /\ UNCHANGED <<todo, side, lock, synced>>

Step ==
    \/ \E r \in Runs : Ask(r) \/ Begin(r) \/ Unready(r) \/ Cut(r) \/ Finish(r) \/ Start(r)
    \/ \E r \in Runs, c \in Copies :
          Take(r, c) \/ SideLock(c, r) \/ SideDone(c, r) \/ SideStops(c, r) \/ SideExpires(c, r)
    \/ \E c \in Copies : CutFree(c)
    \/ Restart

Spec ==
    /\ Init /\ [][Step]_vars
    /\ \A r \in Runs :
          /\ WF_vars(\E c \in Copies : Take(r, c))
          /\ WF_vars(Begin(r)) /\ WF_vars(Finish(r)) /\ WF_vars(Start(r))
    /\ \A r \in Runs, c \in Copies :
          /\ WF_vars(SideLock(c, r) \/ SideExpires(c, r))
          /\ WF_vars(SideDone(c, r) \/ SideStops(c, r))
    /\ \A c \in Copies : WF_vars(CutFree(c))

-----------------------------------------------------------------------------

TypeOK ==
    /\ pc \in [Runs -> Pcs]
    /\ \A r \in Runs : todo[r] \subseteq Sibs[r]
    /\ cur \in [Runs -> Copies \cup {None}]
    /\ local \in [Runs -> Locals]
    /\ turn \in [Copies -> Runs \cup {None}]
    /\ row \in [Copies -> Rows]
    /\ side \in [Copies -> [Runs -> {"none", "waiting", "holding"}]]
    /\ lock \in [Copies -> Runs \cup {None}]
    /\ restarts \in 0..MaxRestarts
    /\ \A r \in Runs : synced[r] \subseteq Copies

\* A run's job starts only once each of its siblings, and its own copy, was synced by it.
StartsAfterSiblings ==
    \A r \in Runs : pc[r] = "started" => Sibs[r] \cup {Own[r]} \subseteq synced[r]

\* Only the run that holds a copy's turn writes it on the host: a cut sync's host side never
\* writes under the next run's turn, on a sibling shared by two runs as on a run's own copy.
WritesUnderTurn ==
    \A c \in Copies : lock[c] # None => turn[c] = lock[c]

\* A run holds at most one copy's turn at a time, and no sibling's once it started.
OneTurnPerRun ==
    \A r \in Runs :
        /\ Cardinality({c \in Copies : turn[c] = r /\ row[c] # "cut"}) <= 1
        /\ pc[r] = "started" => \A c \in Sibs[r] : turn[c] # r

\* Every run ends: its job started, or it was refused, or a restart ended its call.
RunsEnd == <>(\A r \in Runs : pc[r] \in Ends \cup {"idle"})

\* No turn is kept for ever: a refused, cut or ended run's turn goes back, so a sibling shared
\* by every run of the project is never left held.
TurnsGoBack == \A c \in Copies : row[c] # "free" ~> row[c] = "free"

=============================================================================
