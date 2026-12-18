-------------------------------- MODULE Worktree -------------------------------
(***************************************************************************)
(* The tidy pass over the framework's worktrees (F-689): a tree whose      *)
(* agent ended, or whose row is gone, is removed once nothing in it can be *)
(* lost: it is clean, and its branch head is landed on trunk or pushed.    *)
(* No main has to release it first.                                        *)
(*                                                                         *)
(* A pass reads each tree with no lock (`Check`): git's status, whether    *)
(* the head is landed or pushed, and the agent's row. What it read may be  *)
(* stale by the time it acts. So a tree it found removable goes to the     *)
(* sweep's queue, and the sweep takes the tree's path in `Sessions`'       *)
(* process (`Take`), where every start and resume is decided, only when    *)
(* no row at the path is live. From the take until the sweep ends, a       *)
(* start or resume of the name is refused `removing`. The sweep then       *)
(* reads the tree again (`Recheck`) and removes it (`Remove`) only when it *)
(* is still clean and still landed or pushed.                              *)
(*                                                                         *)
(* Work in a tree is made only by its live agent: it edits (dirty), and    *)
(* commits (unpushed). Anyone may push or land the branch at any time.     *)
(* The branch itself is never deleted.                                     *)
(*                                                                         *)
(* Models `CodingAgentFramework.Sessions.tidy/2` (the pass),               *)
(* `Sessions`' sweep queue (`next_sweep`, the take) and its sweep task     *)
(* (`sweep_tree`, the recheck and removal), `Sessions.Worktree.tidy/1`     *)
(* (the verdict), and a start or resume of the name (`Sessions.start/4`,  *)
(* `resume/5`).                                                            *)
(*                                                                         *)
(* Left abstract: the order of trees in a pass and its cap (each tree is   *)
(* checked on its own); the heavy-run refusal, a read at the pass's start; *)
(* a process outside the framework in the tree (read at the check and the  *)
(* recheck, with no lock against it: a finding); a person's edit in an    *)
(* ended tree (`git worktree remove` refuses a dirty tree itself); the     *)
(* acts and copies, which `Start.tla` models.                              *)
(*                                                                         *)
(* Break: "none" is the design. "NoRecheck" removes on the pass's own      *)
(* read; "NoTake" lets a resume start while the sweep holds the path;      *)
(* "LiveTaken" takes a path whose agent is live. Each Break config must    *)
(* fail.                                                                   *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Trees,  \* the worktrees, one per agent name
    Break   \* "none", "NoRecheck", "NoTake" or "LiveTaken"

ASSUME Break \in {"none", "NoRecheck", "NoTake", "LiveTaken"}

Heads == {"landed", "pushed", "unpushed"}

VARIABLES
    agent,    \* the name's rows at the tree: "none" (no row), "live" or "ended"
    present,  \* the tree is on disk and listed
    dirty,    \* the tree has uncommitted or untracked files
    head,     \* where the branch head is: "landed", "pushed" or "unpushed"
    found,    \* the pass found the tree removable and queued it
    taken,    \* the sweep took the tree's path in Sessions' process
    checked,  \* the sweep's recheck passed
    lost,     \* ghost: trees removed with work not landed, pushed or committed
    liveGone  \* ghost: trees removed while their agent was live

vars == <<agent, present, dirty, head, found, taken, checked, lost, liveGone>>

TypeOK ==
    /\ agent \in [Trees -> {"none", "live", "ended"}]
    /\ present \in [Trees -> BOOLEAN]
    /\ dirty \in [Trees -> BOOLEAN]
    /\ head \in [Trees -> Heads]
    /\ found \in [Trees -> BOOLEAN]
    /\ taken \in [Trees -> BOOLEAN]
    /\ checked \in [Trees -> BOOLEAN]
    /\ lost \subseteq Trees
    /\ liveGone \subseteq Trees

\* Nothing in the tree can be lost: clean, and its head on trunk or the remote.
Safe(t) == ~dirty[t] /\ head[t] \in {"landed", "pushed"}

Init ==
    /\ agent \in [Trees -> {"none", "live", "ended"}]
    /\ present = [t \in Trees |-> TRUE]
    /\ dirty \in [Trees -> BOOLEAN]
    /\ head \in [Trees -> Heads]
    /\ found = [t \in Trees |-> FALSE]
    /\ taken = [t \in Trees |-> FALSE]
    /\ checked = [t \in Trees |-> FALSE]
    /\ lost = {}
    /\ liveGone = {}

(* The live agent's own work. *)
Edit(t) ==
    /\ agent[t] = "live" /\ present[t]
    /\ dirty' = [dirty EXCEPT ![t] = TRUE]
    /\ UNCHANGED <<agent, present, head, found, taken, checked, lost, liveGone>>

Commit(t) ==
    /\ agent[t] = "live" /\ present[t] /\ dirty[t]
    /\ dirty' = [dirty EXCEPT ![t] = FALSE]
    /\ head' = [head EXCEPT ![t] = "unpushed"]
    /\ UNCHANGED <<agent, present, found, taken, checked, lost, liveGone>>

(* A push or a landing, by the agent, its main or a person. *)
Push(t) ==
    /\ head[t] = "unpushed"
    /\ head' = [head EXCEPT ![t] = "pushed"]
    /\ UNCHANGED <<agent, present, dirty, found, taken, checked, lost, liveGone>>

Land(t) ==
    /\ head[t] # "landed"
    /\ head' = [head EXCEPT ![t] = "landed"]
    /\ UNCHANGED <<agent, present, dirty, found, taken, checked, lost, liveGone>>

(* A start or resume of the name, decided in Sessions' process: refused     *)
(* `removing` while the sweep holds the path. A tree gone is added anew      *)
(* from trunk.                                                               *)
Start(t) ==
    /\ agent[t] # "live"
    /\ ~taken[t] \/ Break = "NoTake"
    /\ agent' = [agent EXCEPT ![t] = "live"]
    /\ IF present[t]
         THEN UNCHANGED <<present, dirty, head>>
         ELSE /\ present' = [present EXCEPT ![t] = TRUE]
              /\ dirty' = [dirty EXCEPT ![t] = FALSE]
              /\ head' = [head EXCEPT ![t] = "landed"]
    /\ UNCHANGED <<found, taken, checked, lost, liveGone>>

End(t) ==
    /\ agent[t] = "live"
    /\ agent' = [agent EXCEPT ![t] = "ended"]
    /\ UNCHANGED <<present, dirty, head, found, taken, checked, lost, liveGone>>

(* The pass's read, with no lock: the row not live, the tree clean and safe. *)
Check(t) ==
    /\ present[t] /\ ~found[t] /\ ~taken[t]
    /\ agent[t] # "live" /\ Safe(t)
    /\ found' = [found EXCEPT ![t] = TRUE]
    /\ UNCHANGED <<agent, present, dirty, head, taken, checked, lost, liveGone>>

(* The sweep's take, in Sessions' process, where starts are decided. A tree  *)
(* whose row is live is passed, and its queue entry dropped.                 *)
Take(t) ==
    /\ found[t] /\ ~taken[t]
    /\ found' = [found EXCEPT ![t] = FALSE]
    /\ IF agent[t] # "live" \/ Break = "LiveTaken"
         THEN taken' = [taken EXCEPT ![t] = TRUE]
         ELSE UNCHANGED taken
    /\ UNCHANGED <<agent, present, dirty, head, checked, lost, liveGone>>

(* The sweep's read again, after the take. A tree no longer safe is kept,    *)
(* and its path given back.                                                  *)
Recheck(t) ==
    /\ taken[t] /\ ~checked[t]
    /\ IF Safe(t) \/ Break = "NoRecheck"
         THEN /\ checked' = [checked EXCEPT ![t] = TRUE]
              /\ UNCHANGED taken
         ELSE /\ taken' = [taken EXCEPT ![t] = FALSE]
              /\ UNCHANGED checked
    /\ UNCHANGED <<agent, present, dirty, head, found, lost, liveGone>>

(* `git worktree remove` without --force, then the path given back. *)
Remove(t) ==
    /\ taken[t] /\ checked[t]
    /\ present' = [present EXCEPT ![t] = FALSE]
    /\ taken' = [taken EXCEPT ![t] = FALSE]
    /\ checked' = [checked EXCEPT ![t] = FALSE]
    /\ lost' = IF Safe(t) THEN lost ELSE lost \cup {t}
    /\ liveGone' = IF agent[t] = "live" THEN liveGone \cup {t} ELSE liveGone
    /\ UNCHANGED <<agent, dirty, head, found>>

Next ==
    \E t \in Trees :
        \/ Edit(t) \/ Commit(t) \/ Push(t) \/ Land(t)
        \/ Start(t) \/ End(t)
        \/ Check(t) \/ Take(t) \/ Recheck(t) \/ Remove(t)

Spec == Init /\ [][Next]_vars

(* No tree with uncommitted, unpushed or unlanded work is ever removed. *)
NoWorkLost == lost = {}

(* A removal racing a start or resume of the same name never removes a     *)
(* live agent's tree.                                                       *)
NoLiveRemoved == liveGone = {}

(* A live agent always has its tree. *)
LiveHasTree == \A t \in Trees : agent[t] = "live" => present[t]

=============================================================================
