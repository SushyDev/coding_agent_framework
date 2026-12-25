----------------------------- MODULE CopyVerify -----------------------------
(***************************************************************************)
(* A copy's check against the worktree's tree before a run starts on it    *)
(* (F-740). A sync's rsync compares each file by its size and its time,    *)
(* and sends what differs. It can still leave a tracked path not as the    *)
(* worktree has it: a file whose size and time match and whose content    *)
(* does not, a path its deletions reach by another name (a host whose     *)
(* file system ignores case), or a path a process on the host changed     *)
(* while or after rsync read it. So after the rsync, the sync checks the   *)
(* copy: the workstation writes the worktree's tracked files as a tree,    *)
(* and one host side under the copy's lock writes the copy's tracked files *)
(* as a tree. Equal trees let the run start. Trees that differ refuse it,  *)
(* naming the paths. A cut check is a cut sync: the run is refused, and    *)
(* the turn waits for its host side.                                       *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Copies  sync/5: the rsync, then the check, each one host side under   *)
(*           the copy's lock, while the run holds the copy's turn; the     *)
(*           tree the check expects, read from the worktree after the      *)
(*           rsync; its outcome: equal, `{:copy_differs, paths}`, or cut;  *)
(*   Copies.Held  ready/4: a run starts only once its sync answered ok.    *)
(*                                                                         *)
(* F-894: a second compare, once the run's job ended. Nothing a job writes *)
(* in its copy comes back but the paths its fetch names, and the next sync *)
(* writes over the rest, so a job that changed a file the worktree's git   *)
(* does not ignore would lose the change unsaid. The sync's check keeps    *)
(* the copy as it was, a tree in the copy's own git. Once the job is read  *)
(* dead, and before its end is written, one host side compares the copy    *)
(* with that tree. The end's write frees the copy for the next run (a run  *)
(* alone is refused while another job of the copy has no end), so a        *)
(* compare after it could read the next run's files. A compare cut says    *)
(* unknown, never clean. It models Jobs' two writers of an end, run/6 and  *)
(* the settle of an end read late, as one.                                 *)
(*                                                                         *)
(* Left abstract (Copy.tla checks them): the push and the reset before the *)
(* rsync, the start's own settle, restarts (a restart cuts as a drop       *)
(* does), and the fetch. The worktree's tracked files are one value of     *)
(* two; the copy's are one of those or "bad", a tree no worktree had.      *)
(*                                                                         *)
(* Assumed, not checked: nothing on the host writes the copy between the   *)
(* check's read and the job's start but the framework. A job or service    *)
(* of an earlier run may still run in the copy and write there (Copy.tla,  *)
(* "Allowed by the design"); no check before the start sees a write after  *)
(* it.                                                                     *)
(*                                                                         *)
(* Fairness: the framework's and the host's steps happen while they stay   *)
(* possible, and the lock's deadline comes. Asks, edits, drops and an      *)
(* rsync that leaves a path wrong happen or not.                           *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_CopyVerify_<value>.cfg that TLC must fail.                  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,     \* "none", or the guard removed (see Breaks)
    MaxEdits,  \* edits of the worktree's tracked files
    MaxMisses, \* rsyncs that complete and leave a tracked path wrong
    MaxWrites  \* jobs that change a file of the copy

Breaks == {
    "none",
    "NoCheck",       \* the run starts once its rsync answered 0, unchecked
    "CutAsEqual",    \* a cut check is taken as equal
    "NoCompare",     \* a job's end is written with no compare of its copy, as before F-894
    "EndFirst",      \* the end is written, and the copy free, before the compare
    "CutAsClean"     \* a cut compare is taken as no change
}

ASSUME Break \in Breaks /\ MaxEdits \in Nat /\ MaxMisses \in Nat /\ MaxWrites \in Nat

Runs == {"r1", "r2"}
Keys == {"A", "B"}
None == "none"

Other(k) == IF k = "A" THEN "B" ELSE "A"

\* idle: not asked; rsync, check: the sync's command under way; ready: its sync answered ok;
\* started: its job was sent; refused: nothing ran.
Pcs == {"idle", "rsync", "check", "ready", "started", "refused"}
Ends == {"started", "refused"}
\* The copy's row: free, held by a run between its commands, syncing (a command under way), or
\* cut (a cut command's host side may still take the lock).
Rows == {"free", "held", "syncing", "cut"}
\* A command's answer: none yet (busy), ok, differs (the check's trees differ), lockless (its
\* side never took the lock and exited), cut (a drop or the bound; its side may still run).
Locals == {"none", "busy", "ok", "differs", "lockless", "cut"}
\* A host side: waiting for the lock, or writing the copy under it (only the rsync writes).
Sides == {"none", "waiting", "writing"}
\* A run's job: none, live on the host, dead with its end not yet written, or ended (its row).
Jobs == {"none", "live", "dead", "ended"}
\* What the compare said of the copy: nothing yet, clean, changed, or unknown (it was cut).
Says == {"none", "clean", "changed", "unknown"}

VARIABLES
    ws,      \* the worktree's tracked files
    files,   \* the copy's tracked files: a key, "bad", or "job" (a job changed them)
    edits,   \* edits so far
    misses,  \* rsyncs that left a path wrong so far
    pc,      \* r -> one of Pcs
    local,   \* r -> one of Locals
    expect,  \* r -> the tree r's check compares with, read from the worktree, or None
    side,    \* r -> r's host side, one of Sides
    turn,    \* the run whose turn the copy's row holds, or None (durable)
    row,     \* one of Rows (durable)
    lock,    \* the run whose host side holds the copy's lock, or None
    good,    \* ghost: r -> at r's start, the copy held the tree its sync answered for
    job,     \* r -> r's job, one of Jobs
    said,    \* r -> what r's compare said, one of Says
    wrote    \* ghost: the runs whose job changed the copy

vars == <<ws, files, edits, misses, pc, local, expect, side, turn, row, lock, good,
          job, said, wrote>>

\* The variables only a started job's steps change (F-894).
after == <<job, said, wrote>>

-----------------------------------------------------------------------------

Init ==
    /\ ws = "A"
    /\ files = "bad"
    /\ edits = 0
    /\ misses = 0
    /\ pc = [r \in Runs |-> "idle"]
    /\ local = [r \in Runs |-> "none"]
    /\ expect = [r \in Runs |-> None]
    /\ side = [r \in Runs |-> "none"]
    /\ turn = None
    /\ row = "free"
    /\ lock = None
    /\ good = [r \in Runs |-> FALSE]
    /\ job = [r \in Runs |-> "none"]
    /\ said = [r \in Runs |-> "none"]
    /\ wrote = {}

\* The agent edits the worktree, at any time, a sync under way included.
Edit ==
    /\ edits < MaxEdits
    /\ edits' = edits + 1
    /\ ws' = Other(ws)
    /\ UNCHANGED <<files, misses, pc, local, expect, side, turn, row, lock, good>>

\* A job of the copy whose end is not written holds the copy (Jobs' `alone`).
Holds == \E q \in Runs : job[q] \in {"live", "dead"}

\* A run is asked for: it takes the copy's turn and sends its rsync, or a held row, or another
\* run's job not yet read ended, refuses it.
Ask(r) ==
    /\ pc[r] = "idle"
    /\ IF row = "free" /\ ~Holds
       THEN /\ pc' = [pc EXCEPT ![r] = "rsync"]
            /\ row' = "syncing"
            /\ turn' = r
            /\ local' = [local EXCEPT ![r] = "busy"]
            /\ side' = [side EXCEPT ![r] = "waiting"]
       ELSE /\ pc' = [pc EXCEPT ![r] = "refused"]
            /\ UNCHANGED <<row, turn, local, side>>
    /\ UNCHANGED <<ws, files, edits, misses, expect, lock, good>>

\* The rsync's side takes the lock and writes the copy.
RsyncLocks(r) ==
    /\ side[r] = "waiting" /\ pc[r] = "rsync" /\ lock = None
    /\ side' = [side EXCEPT ![r] = "writing"]
    /\ lock' = r
    /\ files' = "bad"
    /\ UNCHANGED <<ws, edits, misses, pc, local, expect, turn, row, good>>

\* The rsync's side ends with every file it was sent: a file edited while it read comes in
\* either version, so the copy holds the worktree's tree as it is now. Or (RsyncMisses) it
\* ends 0 and leaves a tracked path wrong. A side whose call was cut may stop partway.
RsyncDone(r) ==
    /\ side[r] = "writing"
    /\ files' = ws
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ lock' = None
    /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "ok"] ELSE local
    /\ UNCHANGED <<ws, edits, misses, pc, expect, turn, row, good>>

RsyncMisses(r) ==
    /\ side[r] = "writing" /\ misses < MaxMisses
    /\ misses' = misses + 1
    /\ files' = "bad"
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ lock' = None
    /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "ok"] ELSE local
    /\ UNCHANGED <<ws, edits, pc, expect, turn, row, good>>

RsyncStops(r) ==
    /\ side[r] = "writing" /\ local[r] # "busy"
    /\ files' = "bad"
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ lock' = None
    /\ UNCHANGED <<ws, edits, misses, pc, local, expect, turn, row, good>>

\* The check's side takes the lock, writes the copy's tracked files as a tree, compares it with
\* the expected one, prints what differs, and exits, freeing the lock. Defense in depth, with no
\* Break: the lock. The check follows its own rsync, which took the lock after every earlier cut
\* side had stopped writing, and the turn keeps every later sync out.
CheckReads(r) ==
    /\ side[r] = "waiting" /\ pc[r] = "check"
    /\ lock = None
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ local' = IF local[r] = "busy"
                THEN [local EXCEPT ![r] = IF files = expect[r] THEN "ok" ELSE "differs"]
                ELSE local
    /\ UNCHANGED <<ws, files, edits, misses, pc, expect, turn, row, lock, good>>

\* The lock's deadline passes for a side still waiting: it exits, never having taken it.
SideExpires(r) ==
    /\ side[r] = "waiting"
    /\ side' = [side EXCEPT ![r] = "none"]
    /\ local' = IF local[r] = "busy" THEN [local EXCEPT ![r] = "lockless"] ELSE local
    /\ UNCHANGED <<ws, files, edits, misses, pc, expect, turn, row, lock, good>>

\* A drop, or the sync's bound, cuts the call; its host side may still wait or write.
Cut(r) ==
    /\ local[r] = "busy"
    /\ local' = [local EXCEPT ![r] = "cut"]
    /\ UNCHANGED <<ws, files, edits, misses, pc, expect, side, turn, row, lock, good>>

\* The rsync answered 0: the workstation writes the worktree's tracked files as a tree, the
\* tree the check expects, and sends the check. Under NoCheck the run is ready at once, for
\* the tree it read.
RsyncFinish(r) ==
    /\ pc[r] = "rsync" /\ local[r] = "ok" /\ turn = r /\ row = "syncing"
    /\ local' = [local EXCEPT ![r] = IF Break = "NoCheck" THEN "none" ELSE "busy"]
    /\ expect' = [expect EXCEPT ![r] = ws]
    /\ IF Break = "NoCheck"
       THEN /\ pc' = [pc EXCEPT ![r] = "ready"]
            /\ row' = "held"
            /\ UNCHANGED side
       ELSE /\ pc' = [pc EXCEPT ![r] = "check"]
            /\ side' = [side EXCEPT ![r] = "waiting"]
            /\ UNCHANGED row
    /\ UNCHANGED <<ws, files, edits, misses, turn, lock, good>>

\* Equal trees: the sync answers ok. Under CutAsEqual a cut check reads as equal too.
CheckFinish(r) ==
    /\ pc[r] = "check" /\ turn = r /\ row = "syncing"
    /\ local[r] = "ok" \/ (Break = "CutAsEqual" /\ local[r] = "cut")
    /\ local' = [local EXCEPT ![r] = "none"]
    /\ pc' = [pc EXCEPT ![r] = "ready"]
    /\ row' = "held"
    /\ UNCHANGED <<ws, files, edits, misses, expect, side, turn, lock, good>>

\* Any other answer refuses the run. A side that exited (differs, lockless) gives the turn back
\* at once; a cut one keeps it until its side can no longer take the lock (CutFree).
Refuse(r) ==
    /\ pc[r] \in {"rsync", "check"} /\ turn = r /\ row = "syncing"
    /\ \/ local[r] \in {"differs", "lockless"}
       \/ local[r] = "cut" /\ ~(Break = "CutAsEqual" /\ pc[r] = "check")
    /\ local' = [local EXCEPT ![r] = "none"]
    /\ pc' = [pc EXCEPT ![r] = "refused"]
    /\ row' = IF local[r] = "cut" THEN "cut" ELSE "free"
    /\ turn' = IF local[r] = "cut" THEN r ELSE None
    /\ UNCHANGED <<ws, files, edits, misses, expect, side, lock, good>>

\* The job starts, and the turn goes back once its start is settled (one step here).
Start(r) ==
    /\ pc[r] = "ready" /\ turn = r /\ row = "held"
    /\ pc' = [pc EXCEPT ![r] = "started"]
    /\ good' = [good EXCEPT ![r] = files = expect[r]]
    /\ job' = [job EXCEPT ![r] = "live"]
    /\ row' = "free"
    /\ turn' = None
    /\ UNCHANGED <<ws, files, edits, misses, local, expect, side, lock, said, wrote>>

\* The job changes a file of the copy.
JobWrites(r) ==
/\ job[r] = "live" /\ Cardinality(wrote) < MaxWrites
/\ files' = "job"
/\ wrote' = wrote \cup {r}
/\ UNCHANGED <<ws, edits, misses, pc, local, expect, side, turn, row, lock, good, job, said>>

JobEnds(r) ==
/\ job[r] = "live"
/\ job' = [job EXCEPT ![r] = "dead"]
/\ UNCHANGED <<ws, files, edits, misses, pc, local, expect, side, turn, row, lock, good, said,
               wrote>>

\* The job read dead, one host side compares the copy with the tree the check kept, under the
\* copy's lock. The copy is still the run's, so nothing else wrote it. Under EndFirst it comes
\* after the end's write.
Compare(r) ==
/\ job[r] = IF Break = "EndFirst" THEN "ended" ELSE "dead"
/\ said[r] = "none" /\ lock = None
/\ said' = [said EXCEPT ![r] = IF files = expect[r] THEN "clean" ELSE "changed"]
/\ UNCHANGED <<ws, files, edits, misses, pc, local, expect, side, turn, row, lock, good, job,
               wrote>>

\* The compare is cut, or the host does not answer it.
CompareCut(r) ==
/\ job[r] = "dead" /\ said[r] = "none"
/\ said' = [said EXCEPT ![r] = IF Break = "CutAsClean" THEN "clean" ELSE "unknown"]
/\ UNCHANGED <<ws, files, edits, misses, pc, local, expect, side, turn, row, lock, good, job,
               wrote>>

\* The end is written with what the compare said, and the copy is free.
EndWritten(r) ==
/\ job[r] = "dead"
/\ said[r] # "none" \/ Break \in {"NoCompare", "EndFirst"}
/\ job' = [job EXCEPT ![r] = "ended"]
/\ said' = IF Break = "NoCompare" THEN [said EXCEPT ![r] = "clean"] ELSE said
/\ UNCHANGED <<ws, files, edits, misses, pc, local, expect, side, turn, row, lock, good, wrote>>

\* A cut command's turn frees once its host side can no longer take the lock: it holds it, or
\* has exited (Copies' rule for a cut sync).
CutFree ==
    /\ row = "cut"
    /\ turn # None
    /\ side[turn] # "waiting"
    /\ row' = "free"
    /\ turn' = None
    /\ UNCHANGED <<ws, files, edits, misses, pc, local, expect, side, lock, good>>

Step ==
    \/ Edit /\ UNCHANGED after
    \/ \E r \in Runs :
          \/ /\ \/ Ask(r) \/ RsyncLocks(r) \/ RsyncDone(r) \/ RsyncMisses(r) \/ RsyncStops(r)
                \/ CheckReads(r) \/ SideExpires(r) \/ Cut(r)
                \/ RsyncFinish(r) \/ CheckFinish(r) \/ Refuse(r)
             /\ UNCHANGED after
          \/ Start(r) \/ JobWrites(r) \/ JobEnds(r) \/ Compare(r) \/ CompareCut(r) \/ EndWritten(r)
    \/ CutFree /\ UNCHANGED after

Spec ==
    /\ Init /\ [][Step]_vars
    /\ \A r \in Runs :
          /\ WF_vars((RsyncLocks(r) \/ CheckReads(r) \/ SideExpires(r)) /\ UNCHANGED after)
          /\ WF_vars((RsyncDone(r) \/ RsyncStops(r)) /\ UNCHANGED after)
          /\ WF_vars(RsyncFinish(r) /\ UNCHANGED after)
          /\ WF_vars(CheckFinish(r) /\ UNCHANGED after)
          /\ WF_vars(Refuse(r) /\ UNCHANGED after)
          /\ WF_vars(Start(r))
          /\ WF_vars(JobEnds(r)) /\ WF_vars(Compare(r) \/ CompareCut(r)) /\ WF_vars(EndWritten(r))
    /\ WF_vars(CutFree /\ UNCHANGED after)

-----------------------------------------------------------------------------

TypeOK ==
    /\ ws \in Keys
    /\ files \in Keys \cup {"bad", "job"}
    /\ edits \in 0..MaxEdits
    /\ misses \in 0..MaxMisses
    /\ pc \in [Runs -> Pcs]
    /\ local \in [Runs -> Locals]
    /\ expect \in [Runs -> Keys \cup {None}]
    /\ side \in [Runs -> Sides]
    /\ turn \in Runs \cup {None}
    /\ row \in Rows
    /\ lock \in Runs \cup {None}
    /\ good \in [Runs -> BOOLEAN]
    /\ job \in [Runs -> Jobs]
    /\ said \in [Runs -> Says]
    /\ wrote \subseteq Runs

\* A job starts only on a copy that holds the tree its sync answered for: the worktree's tracked
\* files as the workstation wrote them after the rsync.
StartsOnItsTree == \A r \in Runs : pc[r] = "started" => good[r]

\* One host side writes the copy at a time.
OneWriter == \A r, q \in Runs : side[r] = "writing" /\ side[q] = "writing" => r = q

\* F-894: a job that changed a file of its copy is never said to have changed none, and one that
\* changed none is never said to have changed one.
ChangeSaid ==
    \A r \in Runs : /\ said[r] = "clean" => r \notin wrote
                    /\ said[r] = "changed" => r \in wrote

\* Every job's end is written, with what its compare said.
EndsWritten == \A r \in Runs : job[r] = "live" ~> job[r] = "ended" /\ said[r] # "none"

\* Every run ends: its job started, or it was refused.
RunsEnd == <>(\A r \in Runs : pc[r] \in Ends \cup {"idle"})

\* No turn is kept for ever.
TurnsGoBack == row # "free" ~> row = "free"

=============================================================================
