------------------------------ MODULE StartTree ------------------------------
(***************************************************************************)
(* How a start makes its worktree, and takes it back (F-901). Start.tla    *)
(* has the add as one step that works or fails. On a loaded host it is     *)
(* long: git may pass its bound, or the framework may die in the middle,   *)
(* and a half-made tree and a new branch stay. One name here, so one path  *)
(* and one branch; its starts come one after another (Start.tla's row).    *)
(*                                                                         *)
(* Models `CodingAgentFramework.Sessions`' task of a start's worktree and  *)
(* `Sessions.Worktree`, with git and Shell.Reaper:                         *)
(*   Read      the mark, `git worktree list` and whether the path is there *)
(*   Mark      one `git update-ref --stdin` transaction: the start's mark  *)
(*             and, when the branch is not there, the branch at its base.  *)
(*             The mark says whether this start made the branch            *)
(*   Add       `git worktree add --no-checkout`: the directory and git's   *)
(*             record of it, a short step that writes no file of the tree  *)
(*   Checkout  `git reset --hard` in the tree: the long step, with a bound *)
(*             of its own. A cut one leaves the record, so git still knows *)
(*             the tree. git removes nothing by itself here, as it does    *)
(*             when a plain `worktree add` gets a TERM                     *)
(*   Drop      the mark goes: the tree is whole. The setup and the agent   *)
(*             come only after it, so a marked tree holds no one's work    *)
(*   Gone      past the bound the git's group gets TERM, then KILL, and    *)
(*             the start waits, for a bounded time, until it is gone       *)
(*   TakeTree  an empty directory goes by `rmdir`. One with the tree's own *)
(*             .git file is renamed to a new name under a directory that   *)
(*             only the framework makes, in one step. Anything else stays  *)
(*   Forget    `git worktree remove --force --force` of the missing path,  *)
(*             which drops git's record of it and of no other tree         *)
(*   TakeRefs  one transaction: the mark, and the branch if this start     *)
(*             made it and it still stands on its base                     *)
(*   Clear     what was renamed is deleted, by path: it is ours by its     *)
(*             place. No answer waits for it. One that fails or is cut is  *)
(*             tried again at a later start or sweep                       *)
(*                                                                         *)
(* The rename is there because `git worktree remove` deletes file by file. *)
(* One cut after the .git file went leaves a "husk": git refuses to remove *)
(* it again, and nothing at the path says whose it is (RemoveInPlace).     *)
(*                                                                         *)
(* A start that finds a mark takes back first, then reads again. So a mark *)
(* a restart left, or one a failed cleaning left, is cleared by the next   *)
(* start of the name, by the same steps.                                   *)
(*                                                                         *)
(* `git` is the checkout's process: "run", or "dying" once KILL was sent.  *)
(* A running one may write again after a removal. A dying one finishes at  *)
(* most the call it is in: it can make a removal fail, never undo one. A   *)
(* restart makes a running git dying: Shell.Reaper ends its group.         *)
(*                                                                         *)
(* A directory is "none", "ours", "husk" (above) or "theirs". People may   *)
(* make a directory at a free path, delete ours, put their own in its      *)
(* place, and commit on the branch (`MaxOutside` such acts). Assumed: no   *)
(* one keeps work of their own inside a tree that is still marked.         *)
(*                                                                         *)
(* Left abstract: the fetch and the base's freshness (Start.tla), a tree   *)
(* that is reused, the setup's outcome, the sweep, and an add cut so early *)
(* that git's folder for the tree names no path yet: git lists no such     *)
(* record, and it holds neither the path nor the branch.                   *)
(*                                                                         *)
(* Fairness: the framework's steps happen while they stay possible, and a  *)
(* killed git ends. No one else has to act.                                *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_StartTree_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxStarts,    \* starts of the name
    MaxRestarts,  \* restarts of the framework
    MaxOutside,   \* acts of people at the path and on the branch
    Break

Breaks == {
    "none",
    "NoMark",             \* no mark is written, as before F-901
    "ListedIsWhole",      \* a tree git lists is taken as whole, as before F-901
    "RemoveWhileRunning", \* the taking back does not wait for git's end
    "RemoveInPlace",      \* git removes the tree at its path, file by file, and may be cut
    "RemoveByPath",       \* the directory at the path is removed, whoever made it
    "DeleteFound",        \* a branch that was there before the start is deleted
    "DeleteMoved",        \* a branch with a commit of its own is deleted
    "RefsFirst",          \* the mark and the branch go before the tree
    "SetupBeforeDrop",    \* the setup and the agent start while the mark stands
    "SayDone"             \* a taking back that did not finish is not named
}
ASSUME Break \in Breaks
ASSUME {MaxStarts, MaxRestarts, MaxOutside} \subseteq Nat

VARIABLES
    pc,       \* in memory: the start's step
    starts, restarts, outside, \* the bounds' counts
    git,      \* the checkout's process: "none", "run" or "dying"
    dir,      \* disk: the path: "none", "ours", "husk" or "theirs"
    aside,    \* disk: a tree was renamed away and is not deleted yet
    record,   \* git: the worktree list has the path
    whole,    \* disk: the checkout finished
    finished, \* ghost: a start made its tree whole. The next start reuses it (Start.tla)
    work,     \* disk: an agent's work is in the tree
    branch,   \* git: "none", "base" (at the commit it was made from) or "moved"
    byStart,  \* ghost: a start made the branch
    mark,     \* git: "none", "made" (the start made the branch) or "found"
    first,    \* in memory: the taking back is of an earlier start's mark
    answer,   \* the last start's answer: "none", "ok", "taken", "refused" or "left"
    badly,    \* ghost: a "refused" was answered with something of the start's still there
    lost,     \* ghost: something not the start's own was removed
    halfSetup, \* ghost: a setup ran in a tree that was not whole
    wrongTaken \* ghost: a start was refused for its own name's leftover

counts == <<starts, restarts, outside>>
ghosts == <<badly, lost, halfSetup, wrongTaken, finished>>
disk == <<dir, record, whole, work, aside>>
refs == <<branch, byStart, mark>>
vars == <<pc, counts, git, disk, refs, first, answer, ghosts>>

\* Something a start of this name made and did not finish is there. What was
\* renamed away is at no path a start uses, and does not count.
Leftover == dir \in {"ours", "husk"} \/ record \/ mark # "none" \/ (branch = "base" /\ byStart)

Answer(a) ==
    /\ pc' = "idle" /\ answer' = a /\ first' = FALSE

-----------------------------------------------------------------------------
(* The start *)

Start ==
    /\ pc = "idle" /\ starts < MaxStarts /\ (finished => mark # "none")
    /\ starts' = starts + 1 /\ pc' = "read" /\ first' = FALSE /\ answer' = "none"
    /\ UNCHANGED <<restarts, outside, git, disk, refs, ghosts>>

\* A mark: take back first. A path git does not list with something at it is
\* someone's: refused, with nothing made. Else the mark is next.
Read ==
    /\ pc = "read"
    /\ IF mark # "none"
         THEN /\ pc' = IF Break = "RefsFirst" THEN "refs" ELSE "tree"
              /\ first' = TRUE /\ UNCHANGED <<answer, wrongTaken>>
       ELSE IF dir # "none" \/ record
         THEN /\ Answer("taken")
              /\ wrongTaken' = (wrongTaken \/ dir # "theirs")
       ELSE pc' = "mark" /\ UNCHANGED <<first, answer, wrongTaken>>
    /\ UNCHANGED <<counts, git, disk, refs, badly, lost, halfSetup, finished>>

Mark ==
    /\ pc = "mark"
    /\ mark' = IF Break = "NoMark" THEN "none"
               ELSE IF branch = "none" \/ Break = "DeleteFound" THEN "made" ELSE "found"
    /\ byStart' = (byStart \/ branch = "none")
    /\ branch' = IF branch = "none" THEN "base" ELSE branch
    /\ pc' = "add"
    /\ UNCHANGED <<counts, git, disk, first, answer, ghosts>>

\* The short add. It fails at a path taken since the read, or it is cut: with
\* nothing made, with an empty directory, or with the record too.
Add ==
    /\ pc = "add"
    /\ \/ /\ dir = "none"
          /\ dir' = "ours" /\ record' = TRUE /\ git' = "run" /\ pc' = "checkout"
       \/ /\ pc' = "tree" /\ UNCHANGED git
          /\ \/ UNCHANGED <<dir, record>>
             \/ dir = "none" /\ dir' = "ours" /\ record' \in BOOLEAN
    /\ UNCHANGED <<counts, whole, work, aside, refs, first, answer, ghosts>>

\* The long step ends whole, fails, or passes its bound with git running.
Checkout ==
    /\ pc = "checkout"
    /\ \/ /\ git = "run" /\ dir = "ours" /\ record
          /\ whole' = TRUE /\ git' = "none" /\ pc' = "drop"
       \/ /\ git' = "none" /\ pc' = "tree" /\ UNCHANGED whole
       \/ /\ git' = IF Break = "RemoveWhileRunning" THEN git ELSE "dying"
          /\ pc' = IF Break = "RemoveWhileRunning" THEN "tree"
                   ELSE IF Break = "ListedIsWhole" /\ record THEN "drop" ELSE "gone"
          /\ UNCHANGED whole
    /\ UNCHANGED <<counts, dir, record, work, aside, refs, first, answer, ghosts>>

\* The start sees the killed git gone, or its bounded wait passes: then
\* nothing is removed, and the answer names what is there.
Gone ==
    /\ pc = "gone"
    /\ \/ git = "none" /\ pc' = "tree" /\ UNCHANGED <<first, answer>>
       \/ git = "dying" /\ Answer("left")
    /\ UNCHANGED <<counts, git, disk, refs, ghosts>>

\* The tree is whole: its mark goes, then the setup runs and the agent works.
Drop ==
    /\ pc = "drop"
    /\ mark' = IF Break = "SetupBeforeDrop" THEN mark ELSE "none"
    /\ pc' = "setup" /\ finished' = TRUE
    /\ UNCHANGED <<counts, git, disk, branch, byStart, first, answer, badly, lost, halfSetup,
                   wrongTaken>>

Setup ==
    /\ pc = "setup"
    /\ halfSetup' = (halfSetup \/ (dir = "ours" /\ ~whole))
    /\ work' = (dir = "ours")
    /\ Answer("ok")
    /\ UNCHANGED <<counts, git, dir, record, whole, aside, refs, badly, lost, wrongTaken,
                   finished>>

-----------------------------------------------------------------------------
(* The taking back *)

Refuse(left) ==
    IF first /\ ~left
      THEN pc' = "read" /\ first' = FALSE /\ UNCHANGED <<answer, badly>>
      ELSE /\ Answer(IF left /\ Break # "SayDone" THEN "left" ELSE "refused")
           /\ badly' = (badly \/ (answer' = "refused" /\ (Leftover')))

\* Our directory leaves the path in one step. Any step here may fail: it stops
\* there, the mark stays, and what is at the path is named. Under RemoveInPlace
\* git deletes at the path: a cut removal leaves a husk, and every later one
\* is refused, which is a start stopped by its own name's leftover.
TakeTree ==
    /\ pc = "tree"
    /\ UNCHANGED <<counts, git, refs, halfSetup, finished>>
    /\ \/ /\ dir \in {"none", "ours"} \/ Break = "RemoveByPath"
          /\ dir' = "none" /\ whole' = FALSE /\ work' = FALSE
          /\ aside' = (aside \/ (dir # "none" /\ Break # "RemoveInPlace"))
          /\ lost' = (lost \/ dir = "theirs" \/ work)
          /\ pc' = "record"
          /\ UNCHANGED <<record, first, answer, badly, wrongTaken>>
       \* A directory that was taken before our add: nothing of ours is at it.
       \/ /\ dir = "theirs" /\ ~record /\ Break # "RemoveByPath"
          /\ pc' = "refs" /\ UNCHANGED <<disk, lost, first, answer, badly, wrongTaken>>
       \/ /\ (dir = "theirs" /\ record) \/ dir \in {"ours", "husk"}
          /\ dir' = IF Break = "RemoveInPlace" /\ dir = "ours" THEN "husk" ELSE dir
          /\ wrongTaken' = (wrongTaken \/ dir = "husk")
          /\ UNCHANGED <<record, whole, work, aside, lost>> /\ Refuse(TRUE)

\* The record of the path, whose directory is gone. A directory someone made
\* there since makes git refuse, as any failure does: the mark stays.
Forget ==
    /\ pc = "record"
    /\ UNCHANGED <<counts, git, dir, whole, work, aside, refs, lost, halfSetup, wrongTaken,
                   finished>>
    /\ \/ /\ dir = "none" \/ ~record
          /\ record' = FALSE
          /\ IF Break = "RefsFirst"
               THEN Refuse(FALSE)
               ELSE pc' = "refs" /\ UNCHANGED <<first, answer, badly>>
       \/ UNCHANGED record /\ Refuse(TRUE)

\* The mark and the branch in one transaction. A branch that has moved stays,
\* and is named. The transaction may fail: then both stay.
TakeRefs ==
    /\ pc = "refs"
    /\ UNCHANGED <<counts, git, disk, halfSetup, wrongTaken, finished>>
    /\ LET mine == mark = "made" /\ (branch = "base" \/ Break = "DeleteMoved")
           moved == mark = "made" /\ branch = "moved" /\ ~mine
       IN \/ /\ mark' = "none"
             /\ branch' = IF mine THEN "none" ELSE branch
             /\ byStart' = (byStart /\ ~mine)
             /\ lost' = (lost \/ (mine /\ (branch = "moved" \/ (branch # "none" /\ ~byStart))))
             /\ IF Break = "RefsFirst"
                  THEN pc' = "tree" /\ UNCHANGED <<first, answer, badly>>
                  ELSE Refuse(moved /\ ~first)
          \/ /\ UNCHANGED <<refs, lost>> /\ Refuse(TRUE)

\* What was renamed away is deleted, now or later.
Clear ==
    /\ aside /\ aside' = FALSE
    /\ UNCHANGED <<pc, counts, git, dir, record, whole, work, refs, first, answer, ghosts>>

-----------------------------------------------------------------------------
(* The outside *)

\* A restart loses the start; the reaper ends its git.
Restart ==
    /\ restarts < MaxRestarts /\ pc # "idle"
    /\ restarts' = restarts + 1 /\ pc' = "idle" /\ first' = FALSE /\ answer' = "none"
    /\ git' = IF git = "run" THEN "dying" ELSE git
    /\ UNCHANGED <<starts, outside, disk, refs, ghosts>>

GitEnds ==
    /\ git = "dying" /\ git' = "none"
    /\ UNCHANGED <<pc, counts, disk, refs, first, answer, ghosts>>

\* A git still running writes files at a path that was taken back.
GitWrites ==
    /\ git = "run" /\ pc # "checkout" /\ dir = "none"
    /\ dir' = "ours"
    /\ badly' = (badly \/ answer = "refused")
    /\ UNCHANGED <<pc, counts, git, record, whole, work, aside, refs, first, answer, lost,
                   halfSetup, wrongTaken, finished>>

People ==
    /\ outside < MaxOutside /\ outside' = outside + 1
    /\ \/ /\ dir = "none" /\ dir' = "theirs" /\ UNCHANGED <<record, whole, work, branch>>
       \* Ours is deleted by hand, or replaced by a directory of theirs.
       \/ /\ dir = "ours" /\ dir' \in {"none", "theirs"}
          /\ whole' = FALSE /\ work' = FALSE /\ UNCHANGED <<record, branch>>
       \/ /\ branch = "base" /\ branch' = "moved" /\ UNCHANGED <<dir, record, whole, work>>
    /\ UNCHANGED <<pc, starts, restarts, git, aside, byStart, mark, first, answer, ghosts>>

-----------------------------------------------------------------------------

Init ==
    /\ pc = "idle" /\ starts = 0 /\ restarts = 0 /\ outside = 0
    /\ git = "none" /\ dir \in {"none", "theirs"} /\ record = FALSE /\ whole = FALSE
    /\ work = FALSE /\ branch \in {"none", "base", "moved"} /\ byStart = FALSE
    /\ mark = "none" /\ first = FALSE /\ answer = "none"
    /\ badly = FALSE /\ lost = FALSE /\ halfSetup = FALSE /\ wrongTaken = FALSE
    /\ finished = FALSE /\ aside = FALSE

Steps ==
    Read \/ Mark \/ Add \/ Checkout \/ Gone \/ Drop \/ Setup \/ TakeTree \/ Forget \/ TakeRefs

Next == Start \/ Steps \/ Restart \/ GitEnds \/ GitWrites \/ People \/ Clear

Spec == Init /\ [][Next]_vars /\ WF_vars(Steps) /\ WF_vars(GitEnds)

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ pc \in {"idle", "read", "mark", "add", "checkout", "gone", "drop", "setup", "tree", "record",
               "refs"}
    /\ starts \in 0..MaxStarts /\ restarts \in 0..MaxRestarts /\ outside \in 0..MaxOutside
    /\ git \in {"none", "run", "dying"} /\ dir \in {"none", "ours", "husk", "theirs"}
    /\ {aside, record, whole, work, byStart, first, badly, lost, halfSetup, wrongTaken,
        finished} \subseteq BOOLEAN
    /\ branch \in {"none", "base", "moved"} /\ mark \in {"none", "made", "found"}
    /\ answer \in {"none", "ok", "taken", "refused", "left"}

\* A start refused with nothing named left nothing of its own behind: no
\* directory, no record, no mark, no branch it made that holds no commit.
RefusedIsClean == ~badly

\* Never removed: a directory someone else made, a branch that was there
\* before the start, one with a commit of its own, an agent's work.
OnlyOwnRemoved == ~lost

\* A setup, and the agent after it, runs only in a whole tree.
SetupInWhole == ~halfSetup

\* A start is refused for what is at its path only when that is another's:
\* a half-made tree of the name's own never stops its next start, and no
\* taking back leaves one that no later start can take back.
OwnNeverBlocks == ~wrongTaken

\* A marked tree holds no work, so taking it back loses none.
MarkedIsEmpty == mark # "none" => ~work

\* Every start answers, or a restart loses it.
StartEnds == (pc # "idle") ~> (pc = "idle")

=============================================================================
