---------------------------- MODULE MergeBranch ----------------------------
(***************************************************************************)
(* What becomes of a merged pull request's branch (F-985). Other open     *)
(* requests may have that branch as their base, and the forge closes each *)
(* of them when the branch is deleted. So a call points each one at the   *)
(* merged one's own base first, and deletes the branch only when none is  *)
(* left on it.                                                             *)
(*                                                                         *)
(* Models CodingAgentFramework.Merge (what follows its merge) and its row *)
(* in CodingAgentFramework.Acts, act `merge_branch`. It begins where      *)
(* Merge.tla ends: the pull request is merged. No step here merges.       *)
(*                                                                         *)
(* A call claims the row, then looks: it reads the branch's head, then    *)
(* the list of requests on the branch. With none it deletes. With some it *)
(* changes each and looks once more. Anything refused, lost, cut or late  *)
(* ends the call with the branch kept, and a later call may claim again   *)
(* (Acts' `over: :unverified`): a kept row, and one a restart cut. A row  *)
(* `verified` is done and is never claimed again.                          *)
(*                                                                         *)
(* The forge is the environment. A person may push to the branch, make it *)
(* again once it is gone, or put a request on it, at any step. A delete   *)
(* whose answer is lost may still land.                                    *)
(*                                                                         *)
(* The window left open: the forge's delete takes no precondition. What a *)
(* person does between the last reads and the delete is not seen. The     *)
(* ghosts lateReqs and latePush name exactly that.                         *)
(*                                                                         *)
(* Left abstract: the bound on the whole call, which is Stop at any step; *)
(* a call that dies alone, whose row stays claimed until a restart, as    *)
(* Merge.tla's; a branch whose name is unsafe, which is never looked at.  *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_MergeBranch_<value>.cfg that TLC must fail.                 *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Callers,  \* the calls that may run at once
    Reqs,     \* the requests that may have the branch as their base
    Break     \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoList",     \* the branch is deleted with no look at the requests on it
    "CutWhole",   \* a list that was cut is taken as whole
    "NoHead",     \* the branch's head is not compared with the merged one
    "OneLook",    \* after the changes the call deletes with no second look
    "Trust",      \* the second look leaves out what this call changed
    "NoClaim",    \* a call goes on beside another
    "NoOver",     \* a kept or cut row refuses every later claim
    "OldRow"      \* a merge row of a build before this one is taken as owed
}

ASSUME Break \in Breaks

VARIABLES
    branch,    \* "merged" (at the head that was merged), "moved" (at another) or "gone"
    on,        \* the open requests whose base is the branch
    closed,    \* the requests the forge closed as our delete landed, but for late ones
    wrongHead, \* ghost: our delete took a branch that was not at the merged head
    wasGone,   \* ghost: the branch was gone at some time
    owed,      \* the merge's row says the branch is owed (an older build's does not)
    row,       \* Acts: "none", "claimed", "verified", "kept" or "interrupted"
    pc,        \* caller -> "idle", "head", "list", "change", "delete" or "wait"
    todo,      \* caller -> the listed requests not asked for yet
    moved,     \* caller -> the requests it changed
    failed,    \* caller -> a change was refused
    again,     \* caller -> this is its second look
    sent,      \* a delete of ours that has not landed
    lateReqs,  \* ghost: requests put on the branch after the last list
    latePush,  \* ghost: a push after the last read of the head
    stuck,     \* ghost: a call was refused with none at work and the branch not done
    touched    \* ghost: a call worked on the branch of an older build's merge

forge == <<branch, on, closed, wrongHead, wasGone, sent>>
mine == <<todo, moved, failed, again>>
ghosts == <<lateReqs, latePush, stuck, touched>>
vars == <<forge, owed, row, pc, mine, ghosts>>

Init ==
    /\ branch \in {"merged", "moved", "gone"}
    /\ on \in SUBSET Reqs
    /\ (branch = "gone" => on = {})
    /\ closed = {} /\ wrongHead = FALSE /\ wasGone = (branch = "gone")
    /\ owed \in BOOLEAN
    /\ row = "none"
    /\ pc = [c \in Callers |-> "idle"]
    /\ todo = [c \in Callers |-> {}]
    /\ moved = [c \in Callers |-> {}]
    /\ failed = [c \in Callers |-> FALSE]
    /\ again = [c \in Callers |-> FALSE]
    /\ sent = FALSE
    /\ lateReqs = {} /\ latePush = FALSE /\ stuck = FALSE /\ touched = FALSE

Goto(c, step) == pc' = [pc EXCEPT ![c] = step]

\* The call ends, and its row with it: "verified" (the branch is gone) or "kept".
End(c, as) == Goto(c, "idle") /\ row' = as

Free ==
    \/ row = "none"
    \/ row \in {"kept", "interrupted"} /\ Break # "NoOver"
    \/ row = "claimed" /\ Break = "NoClaim"

\* The first call after its merge, or a later one that reads the pull request merged.
Claim(c) ==
    /\ pc[c] = "idle"
    /\ owed \/ Break = "OldRow"
    /\ IF Free
       THEN /\ row' = "claimed"
            /\ Goto(c, "head")
            /\ todo' = [todo EXCEPT ![c] = {}]
            /\ moved' = [moved EXCEPT ![c] = {}]
            /\ failed' = [failed EXCEPT ![c] = FALSE]
            /\ again' = [again EXCEPT ![c] = FALSE]
            /\ touched' = (touched \/ ~owed)
            /\ UNCHANGED stuck
       ELSE /\ stuck' = (stuck \/ (row # "verified" /\ \A d \in Callers : pc[d] = "idle"))
            /\ UNCHANGED <<row, pc, mine, touched>>
    /\ UNCHANGED <<forge, owed, lateReqs, latePush>>

\* The branch's head. Gone, the call is done. At another head than the merged one, or with no
\* merged head known, the branch is kept.
Head(c) ==
    /\ pc[c] = "head"
    /\ latePush' = (latePush /\ sent)
    /\ CASE branch = "gone" -> End(c, "verified")
         [] branch = "moved" /\ Break # "NoHead" -> End(c, "kept")
         [] OTHER -> /\ Goto(c, IF Break = "NoList" THEN "delete" ELSE "list")
                     /\ UNCHANGED row
    /\ UNCHANGED <<forge, owed, mine, lateReqs, stuck, touched>>

Listed(c, found) ==
    LET left == IF Break = "Trust" THEN found \ moved[c] ELSE found IN
    IF left = {} THEN Goto(c, "delete") /\ UNCHANGED <<row, todo>>
    ELSE IF again[c] THEN End(c, "kept") /\ UNCHANGED todo
    ELSE Goto(c, "change") /\ todo' = [todo EXCEPT ![c] = left] /\ UNCHANGED row

\* The list, whole or cut. A cut one keeps the branch, and changes nothing.
List(c) ==
    /\ pc[c] = "list"
    /\ lateReqs' = IF sent THEN lateReqs ELSE {}
    /\ \/ Listed(c, on)
       \/ /\ on # {}
          /\ IF Break = "CutWhole"
             THEN \E part \in SUBSET on : part # on /\ Listed(c, part)
             ELSE End(c, "kept") /\ UNCHANGED todo
    /\ UNCHANGED <<forge, owed, moved, failed, again, latePush, stuck, touched>>

\* One request's change: made, or refused, and the call goes on to the next.
Change(c) ==
    /\ pc[c] = "change"
    /\ \E r \in todo[c] :
          /\ todo' = [todo EXCEPT ![c] = @ \ {r}]
          /\ \/ /\ on' = on \ {r}
                /\ moved' = [moved EXCEPT ![c] = @ \cup {r}]
                /\ UNCHANGED failed
             \/ /\ failed' = [failed EXCEPT ![c] = TRUE]
                /\ UNCHANGED <<on, moved>>
    /\ UNCHANGED <<branch, closed, wrongHead, wasGone, sent, owed, row, pc, again, ghosts>>

\* Every listed one was asked for. One refused keeps the branch; else the call looks again.
Changed(c) ==
    /\ pc[c] = "change" /\ todo[c] = {}
    /\ IF failed[c]
       THEN End(c, "kept")
       ELSE Goto(c, IF Break = "OneLook" THEN "delete" ELSE "head") /\ UNCHANGED row
    /\ again' = [again EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<forge, owed, todo, moved, failed, ghosts>>

Send(c) ==
    /\ pc[c] = "delete"
    /\ sent' = TRUE
    /\ Goto(c, "wait")
    /\ UNCHANGED <<branch, on, closed, wrongHead, wasGone, owed, row, mine, ghosts>>

\* The forge deletes the branch, and closes every request on it.
Land ==
    /\ sent
    /\ sent' = FALSE
    /\ branch' = "gone" /\ wasGone' = TRUE
    /\ wrongHead' = (wrongHead \/ (branch = "moved" /\ ~latePush))
    /\ closed' = closed \cup (on \ lateReqs)
    /\ on' = {}
    /\ UNCHANGED <<owed, row, pc, mine, ghosts>>

Answer(c) ==
    /\ pc[c] = "wait" /\ ~sent
    /\ End(c, "verified")
    /\ UNCHANGED <<forge, owed, mine, ghosts>>

\* A read, a change or the delete with no answer, or the call's bound: the branch is kept. A
\* change with no answer may have been made.
Stop(c) ==
    /\ pc[c] # "idle"
    /\ End(c, "kept")
    /\ \/ UNCHANGED on
       \/ pc[c] = "change" /\ \E r \in todo[c] : on' = on \ {r}
    /\ UNCHANGED <<branch, closed, wrongHead, wasGone, sent, owed, mine, ghosts>>

Restart ==
    /\ pc' = [c \in Callers |-> "idle"]
    /\ row' = IF row = "claimed" THEN "interrupted" ELSE row
    /\ UNCHANGED <<forge, owed, mine, ghosts>>

\* A person pushes to the branch, or makes one of its name again.
Push ==
    /\ branch' = "moved"
    /\ latePush' = (latePush \/ sent \/ \E c \in Callers : pc[c] \in {"list", "delete"})
    /\ UNCHANGED <<on, closed, wrongHead, wasGone, sent, owed, row, pc, mine, lateReqs, stuck,
                   touched>>

\* A person opens a request on the branch, or points one at it.
Open(r) ==
    /\ branch # "gone" /\ r \notin on /\ r \notin closed
    /\ on' = on \cup {r}
    /\ lateReqs' = IF sent \/ \E c \in Callers : pc[c] = "delete"
                   THEN lateReqs \cup {r} ELSE lateReqs
    /\ UNCHANGED <<branch, closed, wrongHead, wasGone, sent, owed, row, pc, mine, latePush,
                   stuck, touched>>

Next ==
    \/ \E c \in Callers :
          \/ Claim(c) \/ Head(c) \/ List(c) \/ Change(c) \/ Changed(c)
          \/ Send(c) \/ Answer(c) \/ Stop(c)
    \/ \E r \in Reqs : Open(r)
    \/ Land \/ Restart \/ Push

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ branch \in {"merged", "moved", "gone"}
    /\ on \subseteq Reqs /\ closed \subseteq Reqs /\ lateReqs \subseteq Reqs
    /\ row \in {"none", "claimed", "verified", "kept", "interrupted"}
    /\ pc \in [Callers -> {"idle", "head", "list", "change", "delete", "wait"}]
    /\ todo \in [Callers -> SUBSET Reqs] /\ moved \in [Callers -> SUBSET Reqs]
    /\ failed \in [Callers -> BOOLEAN] /\ again \in [Callers -> BOOLEAN]
    /\ {wrongHead, wasGone, owed, sent, latePush, stuck, touched} \subseteq BOOLEAN

\* Our delete closes no open request, but for one put on the branch in the window.
NoneClosed == closed = {}

\* Our delete takes only the head that was merged, but for a push in the window.
OnlyMerged == ~wrongHead

\* A row says the branch is done only once it was gone.
DoneIsGone == row = "verified" => wasGone

\* One call at a time works on the branch.
OneAtWork == Cardinality({c \in Callers : pc[c] # "idle"}) <= 1

\* While the branch is not done and no call is at work, a later call may take it.
CanFinish == ~stuck

\* The branch of a merge by an older build is left as it is.
OldLeft == ~touched

=============================================================================
