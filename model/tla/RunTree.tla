------------------------------ MODULE RunTree ------------------------------
(***************************************************************************)
(* The tree of a heavy run that goes to another host (F-891, unit 10d): a *)
(* snapshot of the agent's worktree, on the agent's host. It is a commit   *)
(* in a bare repository of the run's own, a folder named by the run, so    *)
(* the agent's repository gets no object and no ref. The instance fetches  *)
(* it from there. The rules:                                               *)
(*                                                                         *)
(*   1. The run's row is written before its folder is made.                *)
(*   2. The folder's ref is its last write. With it the snapshot is whole. *)
(*   3. A whole snapshot is never made again: the run is the tree as it    *)
(*      was when the agent asked. A part of one is removed, and made again.*)
(*   4. The instance hears of the run only with the snapshot's commit, in  *)
(*      the same commit of the store as the row's `whole`. It keeps the    *)
(*      first commit it hears of. Another, or a folder that is gone, means *)
(*      that the tree is gone: the run then has its own host alone, as in  *)
(*      rule 8. A fetch that failed for another reason is tried again.     *)
(*   5. The folder goes once the run is over, and the row is forgotten     *)
(*      only after it.                                                     *)
(*   6. A step that writes or removes holds the folder's lock. It can      *)
(*      outlive the node, so the next step waits for that lock.            *)
(*   7. At its start the node removes each folder that no row names.       *)
(*   8. A step that failed, or is late, is not waited for: the instance    *)
(*      hears of the run with no commit, and it has its own host alone.    *)
(*                                                                         *)
(* One run is enough: each has a folder of its own. The link's order and   *)
(* the lease are HostRun.tla's. The folder on the instance is not here.    *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxEdits,    \* how often the agent changes its worktree
    MaxCrashes,  \* how often the node ends and starts again
    MaxWipes,    \* how often its store is lost, at a crash
    Break

Breaks == {
    "none",
    "FolderFirst",       \* the folder is made before the row
    "SnapAgain",         \* a start of the node makes a whole snapshot again
    "RemoveWhole",       \* the folder goes once the instance was told, not once the run is over
    "ForgetFirst",       \* the row is forgotten before the folder is gone
    "RemoveUnderWriter", \* a removal does not wait for the lock
    "SweepAll",          \* the start removes the folders of open runs too
    "NoSweep",           \* the start removes no folder
    "WaitForTree",      \* a run whose snapshot failed is not told
    "AloneGoes",        \* the instance sends a run elsewhere that was told with no commit
    "NewTree",           \* the instance takes another commit for a run it knows
    "FetchedOnce"        \* a fetch that fails, as on a link that is cut, means that the tree is gone
}

ASSUME Break \in Breaks /\ {MaxEdits, MaxCrashes, MaxWipes} \subseteq Nat

\* A folder is None, Part of a snapshot, or the version of the worktree that it holds.
None == 0
Part == -1
\* A fact with no commit.
Alone == -2

VARIABLES
    cur,     \* the version of the agent's worktree
    wrap,    \* the run's process: "asks" or "over"
    up,      \* the node runs
    row,     \* "none", "asked", "whole", "over" or "gone": over, and its folder removed
    dir,     \* the folder
    writer,  \* a step that writes the snapshot lives, and holds the lock
    fact,    \* the commit on its way to the instance, or None
    inst,    \* its row: "none", "open", "alone", "has" (fetched), or "gone": its tree is, and it has its own host alone
    want,    \* the commit in it
    got,     \* the commit it fetched
    first,   \* only to state rule 3: the first whole snapshot
    crashes, wipes

node == <<up, row, dir, writer>>
there == <<inst, want, got>>
bounds == <<crashes, wipes>>
vars == <<cur, wrap, node, fact, there, first, bounds>>

Init ==
    /\ cur = 1 /\ wrap = "asks" /\ up = TRUE /\ row = "none" /\ dir = None /\ writer = FALSE
    /\ fact = None /\ inst = "none" /\ want = None /\ got = None /\ first = None
    /\ crashes = 0 /\ wipes = 0

-----------------------------------------------------------------------------
\* The agent.

Edit ==
    /\ cur <= MaxEdits /\ cur' = cur + 1
    /\ UNCHANGED <<wrap, node, fact, there, first, bounds>>

\* The run ended, was refused, or was killed.
End ==
    /\ wrap = "asks" /\ wrap' = "over"
    /\ UNCHANGED <<cur, node, fact, there, first, bounds>>

-----------------------------------------------------------------------------
\* The node.

\* Rule 1. After a lost store the same process asks as if for the first time.
Ask ==
    /\ up /\ wrap = "asks" /\ row = "none" /\ row' = "asked"
    /\ UNCHANGED <<cur, wrap, up, dir, writer, fact, there, first, bounds>>

Begin ==
    /\ up /\ ~writer /\ dir = None /\ wrap = "asks"
    /\ row = "asked" \/ (Break = "FolderFirst" /\ row = "none")
    /\ dir' = Part /\ writer' = TRUE
    /\ UNCHANGED <<cur, wrap, up, row, fact, there, first, bounds>>

\* Rule 2. The step goes on without its node.
Finish ==
    /\ writer /\ writer' = FALSE /\ dir' = cur
    /\ first' = IF first = None THEN cur ELSE first
    /\ UNCHANGED <<cur, wrap, up, row, fact, there, bounds>>

\* The step fails, or is cut at its timeout.
Fail ==
    /\ writer /\ writer' = FALSE
    /\ UNCHANGED <<cur, wrap, up, row, dir, fact, there, first, bounds>>

\* Rule 3.
ClearPart ==
    /\ up /\ ~writer /\ row = "asked" /\ dir = Part /\ dir' = None
    /\ UNCHANGED <<cur, wrap, up, row, writer, fact, there, first, bounds>>

\* Rule 4.
Tell ==
    /\ up /\ ~writer /\ row = "asked" /\ dir > None /\ row' = "whole" /\ fact' = dir
    /\ UNCHANGED <<cur, wrap, up, dir, writer, there, first, bounds>>

\* Rule 8. A late step may still write, and a removal waits for it.
TellAlone ==
    /\ up /\ row = "asked" /\ dir = Part /\ Break # "WaitForTree"
    /\ row' = "whole" /\ fact' = Alone
    /\ UNCHANGED <<cur, wrap, up, dir, writer, there, first, bounds>>

SeeOver ==
    /\ up /\ wrap = "over" /\ row \in {"asked", "whole"}
    /\ row' = IF Break = "ForgetFirst" THEN "gone" ELSE "over"
    /\ UNCHANGED <<cur, wrap, up, dir, writer, fact, there, first, bounds>>

\* Rules 5 and 6.
RemoveDir ==
    /\ up /\ row = "over" /\ (~writer \/ Break = "RemoveUnderWriter")
    /\ dir' = None /\ row' = "gone"
    /\ UNCHANGED <<cur, wrap, up, writer, fact, there, first, bounds>>

RemoveEarly ==
    /\ Break = "RemoveWhole" /\ up /\ row = "whole" /\ dir # None /\ dir' = None
    /\ UNCHANGED <<cur, wrap, up, row, writer, fact, there, first, bounds>>

Crash ==
    /\ up /\ crashes < MaxCrashes /\ up' = FALSE /\ crashes' = crashes + 1
    /\ UNCHANGED <<cur, wrap, row, dir, writer, fact, there, first, wipes>>

\* What the instance had not applied is lost with the store.
Wipe ==
    /\ ~up /\ wipes < MaxWipes /\ wipes' = wipes + 1 /\ row' = "none" /\ fact' = None
    /\ UNCHANGED <<cur, wrap, up, dir, writer, there, first, crashes>>

\* Rules 6 and 7, before the node takes any ask. A tree that nobody was told of is no first one.
StartUp ==
    LET unnamed == row \in {"none", "gone"} /\ Break # "NoSweep"
        again == Break = "SnapAgain" /\ row = "asked"
        sweeps == unnamed \/ again \/ Break = "SweepAll"
    IN  /\ ~up /\ ~writer /\ up' = TRUE
        /\ dir' = IF sweeps THEN None ELSE dir
        /\ first' = IF unnamed /\ want = None THEN None ELSE first
        /\ UNCHANGED <<cur, wrap, row, writer, fact, there, bounds>>

-----------------------------------------------------------------------------
\* The instance. A fetch needs the host, not the node.

\* Rule 4.
Apply ==
    /\ fact # None /\ fact' = None
    /\ CASE inst = "none" /\ fact = Alone ->
                inst' = (IF Break = "AloneGoes" THEN "open" ELSE "alone") /\ UNCHANGED want
         [] inst = "none" /\ fact # Alone -> inst' = "open" /\ want' = fact
         [] inst = "open" /\ fact \notin {want, Alone} ->
                IF Break = "NewTree" THEN want' = fact /\ UNCHANGED inst
                                     ELSE inst' = "gone" /\ UNCHANGED want
         [] OTHER -> UNCHANGED <<inst, want>>
    /\ UNCHANGED <<cur, wrap, node, got, first, bounds>>

\* It asks for the commit by its id, so a folder with another tree answers as one that is gone.
Fetch ==
    /\ inst = "open"
    /\ IF dir = want /\ Break # "FetchedOnce" THEN inst' = "has" /\ got' = want ELSE inst' = "gone" /\ UNCHANGED got
    /\ UNCHANGED <<cur, wrap, node, fact, want, first, bounds>>

-----------------------------------------------------------------------------

Framework ==
    \/ Ask \/ Begin \/ Finish \/ ClearPart \/ Tell \/ TellAlone \/ SeeOver \/ RemoveDir \/ StartUp \/ Apply
    \/ Fetch

Next == Framework \/ Edit \/ End \/ Fail \/ RemoveEarly \/ Crash \/ Wipe

\* A step may fail each time, but it ends.
Spec ==
    /\ Init /\ [][Next]_vars /\ WF_vars(Ask) /\ WF_vars(Begin) /\ WF_vars(Finish \/ Fail)
    /\ WF_vars(ClearPart) /\ WF_vars(Tell) /\ SF_vars(TellAlone) /\ WF_vars(SeeOver) /\ WF_vars(RemoveDir)
    /\ WF_vars(StartUp) /\ WF_vars(Apply) /\ WF_vars(Fetch)

TypeOK ==
    /\ cur \in 1..(MaxEdits + 1) /\ wrap \in {"asks", "over"}
    /\ row \in {"none", "asked", "whole", "over", "gone"} /\ {up, writer} \subseteq BOOLEAN
    /\ dir \in Part..(MaxEdits + 1) /\ {want, got, first} \subseteq 0..(MaxEdits + 1)
    /\ fact \in Alone..(MaxEdits + 1) /\ fact # Part
    /\ inst \in {"none", "open", "alone", "has", "gone"}

\* A run elsewhere has the first whole snapshot, whatever the agent changed since.
FirstTree == inst = "has" => got = first /\ got # None

\* A run that still asks finds its snapshot, unless the node's store was lost.
Kept == inst = "gone" => wrap = "over" \/ wipes > 0

\* No folder stays once its run is over.
Gone == (wrap = "over") ~> [](dir = None)

\* Each run that asks is fetched or has its own host alone, or it ends.
Served == (wrap = "asks") ~> (inst \in {"alone", "has", "gone"} \/ wrap = "over")

=============================================================================
