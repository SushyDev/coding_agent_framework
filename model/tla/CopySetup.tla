----------------------------- MODULE CopySetup -----------------------------
(***************************************************************************)
(* A copy's setup steps on its job's host (F-617). The embedding app       *)
(* declares, per project, steps for the project's own tree and for a       *)
(* sibling tree a run names with `--beside`, such as `npm ci` in a folder  *)
(* of the tree. Each step names key files, such as a lockfile, whose       *)
(* content decides whether the step is needed.                             *)
(*                                                                         *)
(* Once every tree of the run's group is synced, under the group's turn,   *)
(* each step runs as one host side under the group's lock. That side      *)
(* reads the digest of the key files in the synced tree on the host and    *)
(* compares it with the step's marker, kept in the group outside every     *)
(* tree. A match skips the step. Otherwise the side removes the marker,    *)
(* runs the step in its tree, and writes the digest as the marker only     *)
(* when the step exits 0. A step that fails refuses the run, and its turn  *)
(* goes back. A cut call keeps the turn until its host side can no longer  *)
(* hold the lock, as a cut sync does. The job starts only after every      *)
(* step of the group has run or been skipped.                              *)
(*                                                                         *)
(* The side prints its verdict, `caf-setup: ran` or `skipped`, as its last *)
(* line, after the marker is written or matched. Its status can still be   *)
(* lost after that line reached the call: ssh ends 255 when the side's     *)
(* outer shell is killed on the host (F-651). A call that read the verdict *)
(* settles as the verdict says, whatever the status. A cut with no verdict *)
(* line stays a cut.                                                       *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Copies.Held  ready/4: the steps, in order, after the group's trees    *)
(*                are synced and before the start is marked; the first     *)
(*                refusal refuses the run;                                 *)
(*   Copies       setup/5: one step's turn row (begun as a sync's, then    *)
(*                synced, freed or cut) and its host side;                 *)
(*   Copies.Setup the host side's script: the digest read on the host, the *)
(*                compare, the marker removed, the step, the marker        *)
(*                written on exit 0; outcome/2, the verdict read from the  *)
(*                side's last line, with its status or with a lost one.    *)
(*                                                                         *)
(* Left abstract (Beside.tla and Copy.tla check them): a sync of the       *)
(* group's trees is one step under the lock; restarts, which settle a      *)
(* step under way as cut, as a drop does here. A key's content is one of   *)
(* two values, and its digest is the content itself. What a step leaves   *)
(* in its tree is `built`: the key content its outputs were made for, or   *)
(* "broken" for a step that failed or stopped partway.                     *)
(*                                                                         *)
(* Fairness: the framework's and the host's steps happen while they stay   *)
(* possible, and the lock's deadline comes. Asks, edits, drops, a lost     *)
(* status and a step's failure happen or not.                              *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_CopySetup_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Break,     \* "none", or the guard removed (see Breaks)
    MaxEdits   \* edits of the workstation's key files

Breaks == {
    "none",
    "StartBeforeSetup",  \* the job starts once the trees are synced, before their steps end
    "MarkOnFailure",     \* a step that fails writes the marker too
    "KeepOldMarker",     \* the marker is not removed before the step runs
    "WorkstationDigest", \* the digest is read from the workstation, before the sync
    "ReadCutAsRan"       \* a cut with no verdict line is read as the step's verdict
}

ASSUME Break \in Breaks /\ MaxEdits \in Nat

\* Two runs of one worktree share its group; each names the sibling, so both trees have a step.
Runs == {"r1", "r2"}
Trees == {"own", "sib"}
Keys == {"A", "B"}
None == "none"

Other(k) == IF k = "A" THEN "B" ELSE "A"

\* idle: not asked; sync: the group's turn taken, its trees not yet synced; setup: its steps run;
\* ready: every step ran or was skipped; started: its job was sent; refused: nothing ran.
Pcs == {"idle", "sync", "setup", "ready", "started", "refused"}
Ends == {"started", "refused"}
\* The group's row: free, held by a run (taken or synced), syncing (a step's side under way), or
\* cut (a cut step's side may still hold the lock).
Rows == {"free", "held", "syncing", "cut"}
\* A step call's view of its host side. lost: the side's verdict reached the call, its status not.
Locals == {"none", "busy", "ok", "failed", "lockless", "cut", "lost"}
\* A host side: waiting for the lock, or running its step under it.
Sides == {"none", "waiting", "running"}

VARIABLES
    ws,       \* t -> the key content in the workstation's checkout
    host,     \* t -> the key content synced into the tree on the host, or None
    built,    \* t -> what the step's outputs in the tree were made for: None, a key, or "broken"
    marker,   \* t -> the step's marker in the group, or None (durable on the host)
    edits,    \* edits so far
    pc,       \* r -> one of Pcs
    todo,     \* r -> the trees whose step r has still to run
    cur,      \* r -> the tree whose step r runs now, or None; a cut one keeps it for its side
    local,    \* r -> one of Locals
    digest,   \* r -> the digest r's host side compares and writes, or None
    turn,     \* the run whose turn the group's row holds, or None (durable)
    row,      \* one of Rows (durable)
    side,     \* r -> r's host side, one of Sides
    lock,     \* the run whose host side holds the group's lock, or None
    setUp     \* ghost: r -> at r's start, every tree's outputs were made for its synced keys

vars == <<ws, host, built, marker, edits, pc, todo, cur, local, digest, turn, row, side, lock,
          setUp>>

-----------------------------------------------------------------------------

Init ==
    /\ ws = [t \in Trees |-> "A"]
    /\ host = [t \in Trees |-> None]
    /\ built = [t \in Trees |-> None]
    /\ marker = [t \in Trees |-> None]
    /\ edits = 0
    /\ pc = [r \in Runs |-> "idle"]
    /\ todo = [r \in Runs |-> {}]
    /\ cur = [r \in Runs |-> None]
    /\ local = [r \in Runs |-> "none"]
    /\ digest = [r \in Runs |-> None]
    /\ turn = None
    /\ row = "free"
    /\ side = [r \in Runs |-> "none"]
    /\ lock = None
    /\ setUp = [r \in Runs |-> FALSE]

Host == <<host, built, marker>>
Call == <<pc, todo, cur, local, digest>>

\* Someone edits a key file in the workstation's checkout, at any time.
Edit(t) ==
    /\ edits < MaxEdits
    /\ edits' = edits + 1
    /\ ws' = [ws EXCEPT ![t] = Other(@)]
    /\ UNCHANGED <<Host, Call, turn, row, side, lock, setUp>>

\* A run is asked for and takes the group's turn; a held row refuses it at once.
Ask(r) ==
    /\ pc[r] = "idle"
    /\ IF row = "free"
       THEN /\ pc' = [pc EXCEPT ![r] = "sync"]
            /\ row' = "held"
            /\ turn' = r
       ELSE /\ pc' = [pc EXCEPT ![r] = "refused"]
            /\ UNCHANGED <<row, turn>>
    /\ UNCHANGED <<ws, Host, edits, todo, cur, local, digest, side, lock, setUp>>

\* The group's trees are synced under its lock (Beside.tla): the host gets the workstation's keys.
Sync(r) ==
    /\ pc[r] = "sync" /\ turn = r /\ row = "held"
    /\ lock = None
    /\ host' = ws
    /\ pc' = [pc EXCEPT ![r] = "setup"]
    /\ todo' = [todo EXCEPT ![r] = Trees]
    /\ UNCHANGED <<ws, built, marker, edits, cur, local, digest, turn, row, side, lock, setUp>>

\* A cut step's side still holds the lock: the sync's side waits past its deadline, and the sync
\* is refused before it wrote; its turn goes back at once.
SyncLockless(r) ==
    /\ pc[r] = "sync" /\ turn = r /\ row = "held"
    /\ lock # None
    /\ pc' = [pc EXCEPT ![r] = "refused"]
    /\ row' = "free"
    /\ turn' = None
    /\ UNCHANGED <<ws, Host, edits, todo, cur, local, digest, side, lock, setUp>>

\* Copies.setup/5 begins tree t's step: the row says syncing, and its host side is sent. Under
\* WorkstationDigest the call reads the digest now, from the workstation's file.
Begin(r, t) ==
    /\ pc[r] = "setup" /\ t \in todo[r] /\ cur[r] = None
    /\ turn = r /\ row = "held"
    /\ side[r] = "none"
    /\ cur' = [cur EXCEPT ![r] = t]
    /\ local' = [local EXCEPT ![r] = "busy"]
    /\ digest' = [digest EXCEPT ![r] = IF Break = "WorkstationDigest" THEN ws[t] ELSE None]
    /\ row' = "syncing"
    /\ side' = [side EXCEPT ![r] = "waiting"]
    /\ UNCHANGED <<ws, Host, edits, pc, todo, turn, lock, setUp>>

\* The host side takes the lock and reads the digest of the key files in its tree. A marker that
\* matches skips the step, and the side exits. Otherwise the marker goes, and the step runs.
SideLock(r) ==
    LET t == cur[r]
        d == IF Break = "WorkstationDigest" THEN digest[r] ELSE host[t]
    IN
    /\ side[r] = "waiting"
    /\ lock = None
    /\ t # None
    /\ digest' = [digest EXCEPT ![r] = d]
    /\ IF marker[t] = d
       THEN /\ side' = [side EXCEPT ![r] = "none"]
            /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "ok"] ELSE local
            /\ UNCHANGED <<lock, marker, built>>
       ELSE /\ side' = [side EXCEPT ![r] = "running"]
            /\ lock' = r
            /\ marker' = IF Break = "KeepOldMarker" THEN marker ELSE [marker EXCEPT ![t] = None]
            /\ UNCHANGED <<local, built>>
    /\ UNCHANGED <<ws, host, edits, pc, todo, cur, turn, row, setUp>>

\* The step exits 0: its outputs are made for the tree's keys, and the marker says the digest.
SideOk(r) ==
    LET t == cur[r] IN
    /\ side[r] = "running"
    /\ built' = [built EXCEPT ![t] = host[t]]
    /\ marker' = [marker EXCEPT ![t] = digest[r]]
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ lock' = None
    /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "ok"] ELSE local
    /\ UNCHANGED <<ws, host, edits, pc, todo, cur, digest, turn, row, setUp>>

\* The step exits non-zero: what it left is broken, and no marker is written.
SideFails(r) ==
    LET t == cur[r] IN
    /\ side[r] = "running"
    /\ built' = [built EXCEPT ![t] = "broken"]
    /\ marker' = IF Break = "MarkOnFailure" THEN [marker EXCEPT ![t] = digest[r]] ELSE marker
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ lock' = None
    /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "failed"] ELSE local
    /\ UNCHANGED <<ws, host, edits, pc, todo, cur, digest, turn, row, setUp>>

\* A side whose call was cut stops partway: what it left is broken, and no marker is written.
SideStops(r) ==
    LET t == cur[r] IN
    /\ side[r] = "running"
    /\ local[r] # "busy"
    /\ built' = [built EXCEPT ![t] = "broken"]
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ lock' = None
    /\ UNCHANGED <<ws, host, marker, edits, pc, todo, cur, local, digest, turn, row, setUp>>

\* The lock's deadline passes for a side still waiting: it exits, never having taken it.
SideExpires(r) ==
    /\ side[r] = "waiting"
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "lockless"] ELSE local
    /\ UNCHANGED <<ws, Host, edits, pc, todo, cur, digest, turn, row, lock, setUp>>

\* A drop, or the step's bound, cuts the call; its host side may still wait or run.
Cut(r) ==
    /\ local[r] = "busy"
    /\ local' = [local EXCEPT ![r] = "cut"]
    /\ UNCHANGED <<ws, Host, edits, pc, todo, cur, digest, turn, row, side, lock, setUp>>

\* The side's verdict reached the call, and then its status was lost: its outer shell was killed
\* on the host, and ssh ends 255 with the whole output.
LoseStatus(r) ==
    /\ local[r] = "ok"
    /\ local' = [local EXCEPT ![r] = "lost"]
    /\ UNCHANGED <<ws, Host, edits, pc, todo, cur, digest, turn, row, side, lock, setUp>>

\* Copies' finish, then Held.ready's next step. A step that ran or was skipped leaves the row
\* held, and the run goes on; once no step is left it is ready (under StartBeforeSetup, it was
\* ready after its sync). A verdict read with a lost status reads as that verdict. A side that
\* failed or never took the lock has exited: the turn goes back. A cut one keeps the turn.
\* Either refuses the run. Under ReadCutAsRan a cut reads as the verdict too.
Finish(r) ==
    LET t == cur[r]
        left == todo[r] \ {t}
        done == local[r] \in {"ok", "lost"} \/ (Break = "ReadCutAsRan" /\ local[r] = "cut")
    IN
    /\ t # None
    /\ local[r] \in {"ok", "lost", "failed", "lockless", "cut"}
    /\ row = "syncing" /\ turn = r
    /\ local' = [local EXCEPT ![r] = "none"]
    /\ cur' = [cur EXCEPT ![r] = IF local[r] = "cut" /\ ~done THEN t ELSE None]
    /\ IF done
       THEN /\ row' = "held"
            /\ UNCHANGED turn
            /\ todo' = [todo EXCEPT ![r] = left]
            /\ pc' = [pc EXCEPT ![r] = IF left = {} THEN "ready" ELSE "setup"]
       ELSE /\ row' = IF local[r] = "cut" THEN "cut" ELSE "free"
            /\ turn' = IF local[r] = "cut" THEN r ELSE None
            /\ pc' = [pc EXCEPT ![r] = "refused"]
            /\ UNCHANGED todo
    /\ UNCHANGED <<ws, Host, edits, digest, side, lock, setUp>>

\* The job starts in its own tree, and the turn goes back once its start is settled (one step
\* here, as in Beside.tla). Under StartBeforeSetup a run whose trees are synced starts at once.
Start(r) ==
    /\ \/ pc[r] = "ready"
       \/ Break = "StartBeforeSetup" /\ pc[r] = "setup" /\ cur[r] = None
    /\ turn = r /\ row = "held"
    /\ pc' = [pc EXCEPT ![r] = "started"]
    /\ setUp' = [setUp EXCEPT ![r] = \A t \in Trees : built[t] = host[t]]
    /\ row' = "free"
    /\ turn' = None
    /\ UNCHANGED <<ws, Host, edits, todo, cur, local, digest, side, lock>>

\* A cut step's turn frees itself once its host side can no longer hold the lock.
CutFree ==
    /\ row = "cut"
    /\ turn # None
    /\ side[turn] = "none"
    /\ row' = "free"
    /\ turn' = None
    /\ UNCHANGED <<ws, Host, edits, Call, side, lock, setUp>>

Step ==
    \/ \E t \in Trees : Edit(t)
    \/ \E r \in Runs :
          \/ Ask(r) \/ Sync(r) \/ SyncLockless(r) \/ Finish(r) \/ Start(r) \/ Cut(r)
          \/ LoseStatus(r)
          \/ SideLock(r) \/ SideOk(r) \/ SideFails(r) \/ SideStops(r) \/ SideExpires(r)
          \/ \E t \in Trees : Begin(r, t)
    \/ CutFree

\* A step's own end, success or failure, is the host's: some side that runs ends either way.
Spec ==
    /\ Init /\ [][Step]_vars
    /\ \A r \in Runs :
          /\ WF_vars(Sync(r) \/ SyncLockless(r))
          /\ WF_vars(\E t \in Trees : Begin(r, t))
          /\ WF_vars(Finish(r)) /\ WF_vars(Start(r))
          /\ WF_vars(SideLock(r) \/ SideExpires(r))
          /\ WF_vars(SideOk(r) \/ SideFails(r) \/ SideStops(r))
    /\ WF_vars(CutFree)

-----------------------------------------------------------------------------

TypeOK ==
    /\ ws \in [Trees -> Keys]
    /\ host \in [Trees -> Keys \cup {None}]
    /\ built \in [Trees -> Keys \cup {None, "broken"}]
    /\ marker \in [Trees -> Keys \cup {None}]
    /\ edits \in 0..MaxEdits
    /\ pc \in [Runs -> Pcs]
    /\ \A r \in Runs : todo[r] \subseteq Trees
    /\ cur \in [Runs -> Trees \cup {None}]
    /\ local \in [Runs -> Locals]
    /\ digest \in [Runs -> Keys \cup {None}]
    /\ turn \in Runs \cup {None}
    /\ row \in Rows
    /\ side \in [Runs -> Sides]
    /\ lock \in Runs \cup {None}
    /\ setUp \in [Runs -> BOOLEAN]

\* A job starts only once every step of its group has succeeded at the digest of the keys synced
\* into its tree: what each step left there was made for those keys.
StartsSetUp == \A r \in Runs : pc[r] = "started" => setUp[r]

\* A marker never claims more than the tree holds: when there is one, the step's outputs were
\* made for its digest. So a failed or cut step never leaves a marker behind, and a later run
\* whose digest matches skips only a step that succeeded.
MarkerTrue == \A t \in Trees : marker[t] # None => built[t] = marker[t]

\* Only the run that holds the group's turn runs a step there.
StepsUnderTurn == lock # None => turn = lock

\* Every run ends: its job started, or it was refused.
RunsEnd == <>(\A r \in Runs : pc[r] \in Ends \cup {"idle"})

\* No turn is kept for ever.
TurnsGoBack == row # "free" ~> row = "free"

=============================================================================
