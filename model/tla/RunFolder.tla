----------------------------- MODULE RunFolder -----------------------------
(***************************************************************************)
(* Where the instance keeps the tree of an agent's heavy run that goes to  *)
(* another host (F-891, unit 10d): numbered folders of the agent. The      *)
(* snapshot itself is RunTree.tla's. The rules:                            *)
(*                                                                         *)
(*   1. A run takes the lowest number that no open run of its agent holds. *)
(*      So it never waits for another run. Its row holds the number until  *)
(*      the run is over: the run's next job, its fetch and its sync after  *)
(*      a lost host all read the folder.                                   *)
(*   2. A step that fills a folder says whole with its last write, and     *)
(*      names the run. A folder that is not whole for its run is filled    *)
(*      again.                                                             *)
(*   3. A step that fills or removes holds the folder's lock. It can       *)
(*      outlive the instance, so the next step waits for that lock.        *)
(*   4. A folder goes once its agent has no row, or an ended one, and no   *)
(*      open run holds it. The instance looks at each end of an agent and  *)
(*      at its own start, at the folders that are there: a lost store has  *)
(*      forgotten them.                                                    *)
(*   5. The runs of an ended agent end, and only then its folders go.      *)
(*   6. The look reads the folder's mark, and only then the rows. The       *)
(*      removal gets the lock later, and removes only under the same mark. *)
(*      A step that fills, or finds its folder whole, writes a new mark.   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    N,           \* how many runs, and so how many folders at most
    MaxCrashes,  \* how often the instance ends and starts again
    MaxWipes,    \* how often its store is lost, at a crash
    Break

Breaks == {
    "none",
    "HeldInMemory",  \* a restart forgets which run holds which folder
    "FreeOnceSent",  \* a folder is free once its first sync is done, not once its run is over
    "NoLock",        \* a step does not wait for one that an earlier run left
    "PartIsWhole",   \* a folder that a cut step left is taken as whole
    "RemoveOpen",    \* an ended agent's folder goes while a run holds it
    "LateRemoval",   \* the removal does not compare the mark once it has the lock
    "SameMark",      \* a step that finds its folder whole leaves the mark as it is
    "NoSweep"        \* after a lost store no folder is looked for
}

ASSUME Break \in Breaks /\ {N, MaxCrashes, MaxWipes} \subseteq Nat /\ N > 0

Runs == 1..N

\* A folder is None, Part of a tree, or the run whose tree it holds.
None == 0
Part == -1
NoLook == -2
\* A look whose mark is no longer the folder's.
Old == -3

VARIABLES
    agent,   \* TRUE: its row says that it lives
    up,      \* the instance runs
    st,      \* each run: "new", "open", "ready" (its folder is whole) or "over"
    num,     \* its number while it is open, or 0
    known,   \* only for a break: the instance took the number since its start
    dir,     \* each folder
    fills,   \* each living step that fills: its run, and its folder
    looks,   \* each folder's mark as a look read it whose removal waits for the lock, or NoLook
    clears,  \* the folders with a living step that removes them
    lost,    \* only for a break: the store was lost
    crashes, wipes

bounds == <<crashes, wipes>>
vars == <<agent, up, st, num, known, dir, fills, looks, clears, lost, bounds>>

Open(r) == st[r] \in {"open", "ready"}

Holds(r, f) ==
    /\ Open(r) /\ num[r] = f
    /\ Break = "HeldInMemory" => known[r]
    /\ Break = "FreeOnceSent" => st[r] = "open"

Free(f) == \A r \in Runs: ~Holds(r, f)
Locked(f) == f \in clears \/ \E r \in Runs: <<r, f>> \in fills

Init ==
    /\ agent = TRUE /\ up = TRUE /\ st = [r \in Runs |-> "new"] /\ num = [r \in Runs |-> 0]
    /\ known = [r \in Runs |-> FALSE] /\ dir = [f \in Runs |-> None]
    /\ looks = [f \in Runs |-> NoLook]
    /\ fills = {} /\ clears = {} /\ lost = FALSE /\ crashes = 0 /\ wipes = 0

-----------------------------------------------------------------------------

\* Rule 1.
Take(r) ==
    /\ up /\ agent /\ st[r] = "new"
    /\ \E f \in Runs:
         /\ Free(f) /\ \A g \in 1..(f - 1): ~Free(g)
         /\ num' = [num EXCEPT ![r] = f]
    /\ st' = [st EXCEPT ![r] = "open"] /\ known' = [known EXCEPT ![r] = Break = "HeldInMemory"]
    /\ UNCHANGED <<agent, up, dir, fills, clears, looks, lost, bounds>>

\* Rules 2 and 3.
Fill(r) ==
    /\ up /\ st[r] = "open" /\ <<r, num[r]>> \notin fills /\ dir[num[r]] # r
    /\ ~Locked(num[r]) \/ Break = "NoLock"
    /\ fills' = fills \cup {<<r, num[r]>>} /\ dir' = [dir EXCEPT ![num[r]] = Part]
    /\ UNCHANGED <<agent, up, st, num, known, clears, looks, lost, bounds>>

\* The step goes on without its instance, and after its run.
Filled(r, f) ==
    /\ <<r, f>> \in fills /\ fills' = fills \ {<<r, f>>} /\ dir' = [dir EXCEPT ![f] = r]
    /\ UNCHANGED <<agent, up, st, num, known, clears, looks, lost, bounds>>

FillFails(r, f) ==
    /\ <<r, f>> \in fills /\ fills' = fills \ {<<r, f>>}
    /\ UNCHANGED <<agent, up, st, num, known, dir, clears, looks, lost, bounds>>

\* Rule 6: the step that says so has the lock, and wrote a new mark.
Ready(r) ==
    /\ up /\ st[r] = "open" /\ (~Locked(num[r]) \/ Break = "NoLock")
    /\ dir[num[r]] = r \/ (Break = "PartIsWhole" /\ dir[num[r]] = Part)
    /\ st' = [st EXCEPT ![r] = "ready"]
    /\ looks' = IF looks[num[r]] = NoLook \/ Break = "SameMark" THEN looks
                ELSE [looks EXCEPT ![num[r]] = Old]
    /\ UNCHANGED <<agent, up, num, known, dir, fills, clears, lost, bounds>>

Over(r) ==
    /\ up /\ Open(r) /\ st' = [st EXCEPT ![r] = "over"] /\ num' = [num EXCEPT ![r] = 0]
    /\ UNCHANGED <<agent, up, known, dir, fills, clears, looks, lost, bounds>>

\* Rule 5.
EndOfEnded(r) == ~agent /\ Over(r)

AgentEnds ==
    /\ up /\ agent /\ agent' = FALSE
    /\ UNCHANGED <<up, st, num, known, dir, fills, clears, looks, lost, bounds>>

\* Another agent of that name.
AgentAgain ==
    /\ up /\ ~agent /\ agent' = TRUE
    /\ UNCHANGED <<up, st, num, known, dir, fills, clears, looks, lost, bounds>>

\* Rule 4. A mark that is older than the rows only makes the removal give up.
Look(f) ==
    /\ up /\ ~agent /\ dir[f] # None /\ looks[f] = NoLook
    /\ (\A r \in Runs: ~(Open(r) /\ num[r] = f)) \/ Break = "RemoveOpen"
    /\ ~(Break = "NoSweep" /\ lost)
    /\ looks' = [looks EXCEPT ![f] = dir[f]]
    /\ UNCHANGED <<agent, up, st, num, known, dir, fills, clears, lost, bounds>>

\* Rule 6. The step goes on without its instance.
Clear(f) ==
    /\ looks[f] # NoLook /\ ~Locked(f) /\ looks' = [looks EXCEPT ![f] = NoLook]
    /\ clears' = IF dir[f] = looks[f] \/ (Break = "LateRemoval" /\ dir[f] # None)
                 THEN clears \cup {f} ELSE clears
    /\ UNCHANGED <<agent, up, st, num, known, dir, fills, lost, bounds>>

Cleared(f) ==
    /\ f \in clears /\ clears' = clears \ {f} /\ dir' = [dir EXCEPT ![f] = None]
    /\ UNCHANGED <<agent, up, st, num, known, fills, looks, lost, bounds>>

Crash ==
    /\ up /\ crashes < MaxCrashes /\ up' = FALSE /\ crashes' = crashes + 1
    /\ known' = [r \in Runs |-> FALSE]
    /\ UNCHANGED <<agent, st, num, dir, fills, clears, looks, lost, wipes>>

\* The rows of the agent and its runs are gone. What the runs read ended with the instance. A node tells
\* an open run again, so it is new.
Wipe ==
    /\ ~up /\ wipes < MaxWipes /\ wipes' = wipes + 1 /\ agent' = FALSE
    /\ lost' = (Break = "NoSweep") /\ num' = [r \in Runs |-> 0]
    /\ st' = [r \in Runs |-> IF Open(r) THEN "new" ELSE st[r]]
    /\ UNCHANGED <<up, known, dir, fills, looks, clears, crashes>>

StartUp ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<agent, st, num, known, dir, fills, clears, looks, lost, bounds>>

-----------------------------------------------------------------------------

Next ==
    \/ \E r \in Runs: Take(r) \/ Fill(r) \/ Ready(r) \/ Over(r)
    \/ \E r, f \in Runs: Filled(r, f) \/ FillFails(r, f)
    \/ \E f \in Runs: Look(f) \/ Clear(f) \/ Cleared(f)
    \/ AgentEnds \/ AgentAgain \/ Crash \/ Wipe \/ StartUp

\* A step that fails each time leaves its run open: the run's own wait ends it. So a run's fill is
\* strongly fair. All else stays enabled until it is done. Each strong fairness doubles what TLC checks.
Spec ==
    /\ Init /\ [][Next]_vars /\ WF_vars(StartUp)
    /\ \A r \in Runs:
         /\ WF_vars(Fill(r)) /\ WF_vars(Ready(r)) /\ WF_vars(EndOfEnded(r))
         /\ SF_vars(\E f \in Runs: Filled(r, f))
         /\ \A f \in Runs: WF_vars(Filled(r, f) \/ FillFails(r, f))
    /\ \A f \in Runs: WF_vars(Look(f)) /\ WF_vars(Clear(f)) /\ WF_vars(Cleared(f))

TypeOK ==
    /\ {agent, up, lost} \subseteq BOOLEAN
    /\ st \in [Runs -> {"new", "open", "ready", "over"}] /\ num \in [Runs -> 0..N]
    /\ known \in [Runs -> BOOLEAN] /\ dir \in [Runs -> Part..N]
    /\ looks \in [Runs -> Old..N]
    /\ fills \subseteq Runs \X Runs /\ clears \subseteq Runs

\* While a run is open its folder holds its own tree, from the moment it is whole.
OwnTree == \A r \in Runs: st[r] = "ready" => dir[num[r]] = r

\* A run finds a free number at once, so none waits for another.
NeverWaits == \E f \in Runs: Free(f) \/ \A r \in Runs: st[r] # "new"

\* An agent that is gone for good leaves no folder.
Gone == <>[](~agent) => <>[](\A f \in Runs: dir[f] = None)

\* An open run gets its folder, or ends.
Served == \A r \in Runs: st[r] = "open" ~> st[r] # "open"

=============================================================================
