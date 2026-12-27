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
    "NoSweep"        \* after a lost store no folder is looked for
}

ASSUME Break \in Breaks /\ {N, MaxCrashes, MaxWipes} \subseteq Nat /\ N > 0

Runs == 1..N

\* A folder is None, Part of a tree, or the run whose tree it holds.
None == 0
Part == -1

VARIABLES
    agent,   \* TRUE: its row says that it lives
    up,      \* the instance runs
    st,      \* each run: "new", "open", "ready" (its folder is whole) or "over"
    num,     \* its number, or 0
    known,   \* only for a break: the instance took the number since its start
    dir,     \* each folder
    fills,   \* the runs with a living step that fills their folder
    clears,  \* the folders with a living step that removes them
    lost,    \* the store was lost
    crashes, wipes

bounds == <<crashes, wipes>>
vars == <<agent, up, st, num, known, dir, fills, clears, lost, bounds>>

Open(r) == st[r] \in {"open", "ready"}

Holds(r, f) ==
    /\ Open(r) /\ num[r] = f
    /\ Break = "HeldInMemory" => known[r]
    /\ Break = "FreeOnceSent" => st[r] = "open"

Free(f) == \A r \in Runs: ~Holds(r, f)
Locked(f) == f \in clears \/ \E r \in fills: num[r] = f

Init ==
    /\ agent = TRUE /\ up = TRUE /\ st = [r \in Runs |-> "new"] /\ num = [r \in Runs |-> 0]
    /\ known = [r \in Runs |-> FALSE] /\ dir = [f \in Runs |-> None]
    /\ fills = {} /\ clears = {} /\ lost = FALSE /\ crashes = 0 /\ wipes = 0

-----------------------------------------------------------------------------

\* Rule 1.
Take(r) ==
    /\ up /\ agent /\ st[r] = "new"
    /\ \E f \in Runs:
         /\ Free(f) /\ \A g \in 1..(f - 1): ~Free(g)
         /\ num' = [num EXCEPT ![r] = f]
    /\ st' = [st EXCEPT ![r] = "open"] /\ known' = [known EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<agent, up, dir, fills, clears, lost, bounds>>

\* Rules 2 and 3.
Fill(r) ==
    /\ up /\ st[r] = "open" /\ r \notin fills /\ dir[num[r]] # r
    /\ ~Locked(num[r]) \/ Break = "NoLock"
    /\ fills' = fills \cup {r} /\ dir' = [dir EXCEPT ![num[r]] = Part]
    /\ UNCHANGED <<agent, up, st, num, known, clears, lost, bounds>>

\* The step goes on without its instance, and after its run.
Filled(r) ==
    /\ r \in fills /\ fills' = fills \ {r} /\ dir' = [dir EXCEPT ![num[r]] = r]
    /\ UNCHANGED <<agent, up, st, num, known, clears, lost, bounds>>

FillFails(r) ==
    /\ r \in fills /\ fills' = fills \ {r}
    /\ UNCHANGED <<agent, up, st, num, known, dir, clears, lost, bounds>>

Ready(r) ==
    /\ up /\ st[r] = "open" /\ r \notin fills
    /\ dir[num[r]] = r \/ (Break = "PartIsWhole" /\ dir[num[r]] = Part)
    /\ st' = [st EXCEPT ![r] = "ready"]
    /\ UNCHANGED <<agent, up, num, known, dir, fills, clears, lost, bounds>>

Over(r) ==
    /\ up /\ Open(r) /\ st' = [st EXCEPT ![r] = "over"]
    /\ UNCHANGED <<agent, up, num, known, dir, fills, clears, lost, bounds>>

\* Rule 5.
EndOfEnded(r) == ~agent /\ Over(r)

AgentEnds ==
    /\ up /\ agent /\ agent' = FALSE
    /\ UNCHANGED <<up, st, num, known, dir, fills, clears, lost, bounds>>

\* Another agent of that name.
AgentAgain ==
    /\ up /\ ~agent /\ agent' = TRUE
    /\ UNCHANGED <<up, st, num, known, dir, fills, clears, lost, bounds>>

\* Rule 4: the look, which takes the lock, and then the removal itself.
Clear(f) ==
    /\ up /\ ~agent /\ dir[f] # None /\ ~Locked(f)
    /\ (\A r \in Runs: ~(Open(r) /\ num[r] = f)) \/ Break = "RemoveOpen"
    /\ ~(Break = "NoSweep" /\ lost)
    /\ clears' = clears \cup {f}
    /\ UNCHANGED <<agent, up, st, num, known, dir, fills, lost, bounds>>

Cleared(f) ==
    /\ f \in clears /\ clears' = clears \ {f} /\ dir' = [dir EXCEPT ![f] = None]
    /\ UNCHANGED <<agent, up, st, num, known, fills, lost, bounds>>

Crash ==
    /\ up /\ crashes < MaxCrashes /\ up' = FALSE /\ crashes' = crashes + 1
    /\ known' = [r \in Runs |-> FALSE]
    /\ UNCHANGED <<agent, st, num, dir, fills, clears, lost, wipes>>

\* The rows of the agent and its runs are gone. What the runs read ended with the instance.
Wipe ==
    /\ ~up /\ wipes < MaxWipes /\ wipes' = wipes + 1 /\ lost' = TRUE /\ agent' = FALSE
    /\ st' = [r \in Runs |-> IF Open(r) THEN "over" ELSE st[r]]
    /\ UNCHANGED <<up, num, known, dir, fills, clears, crashes>>

StartUp ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<agent, st, num, known, dir, fills, clears, lost, bounds>>

-----------------------------------------------------------------------------

Next ==
    \/ \E r \in Runs: Take(r) \/ Fill(r) \/ Filled(r) \/ FillFails(r) \/ Ready(r) \/ Over(r)
    \/ \E f \in Runs: Clear(f) \/ Cleared(f)
    \/ AgentEnds \/ AgentAgain \/ Crash \/ Wipe \/ StartUp

\* A step that fails each time leaves its run open: the run's own wait ends it.
Spec ==
    /\ Init /\ [][Next]_vars /\ WF_vars(StartUp)
    /\ \A r \in Runs:
         /\ WF_vars(Fill(r)) /\ SF_vars(Filled(r)) /\ WF_vars(Ready(r)) /\ WF_vars(EndOfEnded(r))
    /\ \A f \in Runs: WF_vars(Clear(f)) /\ WF_vars(Cleared(f))

TypeOK ==
    /\ {agent, up, lost} \subseteq BOOLEAN
    /\ st \in [Runs -> {"new", "open", "ready", "over"}] /\ num \in [Runs -> 0..N]
    /\ known \in [Runs -> BOOLEAN] /\ dir \in [Runs -> Part..N]
    /\ fills \subseteq Runs /\ clears \subseteq Runs

\* While a run is open its folder holds its own tree, from the moment it is whole.
OwnTree == \A r \in Runs: st[r] = "ready" => dir[num[r]] = r

\* A run finds a free number at once, so none waits for another.
NeverWaits == \E f \in Runs: Free(f) \/ \A r \in Runs: st[r] # "new"

\* An agent that is gone for good leaves no folder.
Gone == <>[](~agent) => <>[](\A f \in Runs: dir[f] = None)

\* An open run gets its folder, or ends.
Served == \A r \in Runs: st[r] = "open" ~> st[r] # "open"

=============================================================================
