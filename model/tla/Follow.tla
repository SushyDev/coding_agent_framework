------------------------------- MODULE Follow -------------------------------
(***************************************************************************)
(* A service that follows a branch (F-707). The service declares a branch *)
(* of its worktree's repository and a prepare command. After a merge to    *)
(* that branch, the service moves to the branch's new head: it is synced,  *)
(* prepared and started there, and the old version ends.                   *)
(*                                                                         *)
(* Two slots. A following service has two copies, slot a and slot b. The   *)
(* row names the slot that serves and the commit it serves. A follow       *)
(* syncs and prepares the other slot, while the served slot and its        *)
(* program stay as they were. Only a prepare that succeeds leads to the    *)
(* swap: the old program ends (the row `restarting`, as a restart writes   *)
(* it) and the new one starts in the other slot. A prepare that fails, by  *)
(* its exit or its bound, leaves the served slot untouched, marks the      *)
(* commit failed and tells the row's owner. A failed commit is not tried   *)
(* again; a newer head is.                                                  *)
(*                                                                         *)
(* The trigger. A merge through the framework cues the service; a merge    *)
(* elsewhere does not, so a bounded poll wakes the service too. Either is  *)
(* only a wake-up. The follow reads the branch's head itself and follows   *)
(* only a commit newer than the served one, so a late cue never moves it   *)
(* back. Merges that land while a follow runs are taken by the next one,   *)
(* which reads the newest head.                                            *)
(*                                                                         *)
(* One follow at a time. A follow begins by writing its claim to the row,  *)
(* in the part's own process, only while the row has none. Each later     *)
(* write of the follow expects that claim and the row's state. A stop or   *)
(* an owner's end before the swap makes the follow's write fail, and the   *)
(* follow ends with nothing started. The swap's start reads the owner's    *)
(* end as every start does, and a started program whose owner has ended    *)
(* is ended. A restart of the framework ends every follow's process; its   *)
(* claim stays in the row until the part's settle clears it.               *)
(*                                                                         *)
(* The swap tells the row's owner its answer, whatever it is: the new      *)
(* commit serves, the start was refused, or the old program's end or the   *)
(* new start has no answer yet (F-732). Such a row stays `restarting`, and *)
(* the part's settle makes it running or refused once the start's bound    *)
(* has passed, or ended when no start was sent.                            *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Services     follow/3 (the claim, the read of the head, the sync and  *)
(*                prepare of the other slot, the swap as a restart into    *)
(*                that slot, the tell); start/5's `follow` and `prepare`;  *)
(*                the settle that clears a claim whose process is gone,    *)
(*                and the one that settles a start left with no answer;    *)
(*                stop/4, restart/4, owner_ended/3 and hand/4 beside it.   *)
(*   Copies       sync/5 and setup/5 of the other slot's copy.             *)
(*                                                                         *)
(* Left abstract (Copy.tla and CopySetup.tla check them): the copy's turn  *)
(* and lock, which keep a cut sync or prepare from writing under the next  *)
(* one; a cut here leaves the slot unknown, for the next follow to redo.   *)
(* A commit is a number: a merge makes the next one, so the head only      *)
(* grows. A branch moved to a commit that does not descend from the        *)
(* served one is not followed (the code reads ancestry; not modeled).      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,     \* "none", or the deliberate bug a Break_ configuration checks
    MaxHead,   \* the newest commit a merge makes; the service starts at 1
    MaxCuts,   \* how many calls a drop cuts and restarts the owner makes, at most
    MaxCrash   \* how many restarts of the framework, at most

Breaks == {"none", "TrustCue", "PrepareInPlace", "NoTell", "NoClaim", "NoExpect",
           "StartAfterEnd", "NoSettle", "StopFirst", "NoSwapTell"}
ASSUME Break \in Breaks
ASSUME MaxHead \in 2..4 /\ MaxCuts \in 0..2 /\ MaxCrash \in 0..1

None == 0
Nobody == "none"
NoProc == [slot |-> "none", commit |-> 0]
Commits == 1..MaxHead
Slots == {"a", "b"}
Other(s) == IF s = "a" THEN "b" ELSE "a"
\* Two follow processes: one is all the design allows, two let a break show a second.
Followers == {1, 2}
Owners == {"p", "q"}
\* The row's state: running; restarting (the swap or a restart: the old program ended, the new
\* one not yet started); ending (a stop or an owner's end); ended; refused (a start that failed).
States == {"running", "restarting", "ending", "ended", "refused"}
\* A follow's step: idle (no process), read (it reads the head), sync, prepare, swap (the old
\* program ends), start (the new one starts).
Pcs == {"idle", "read", "sync", "prepare", "swap", "start"}
\* A slot's files: a commit, or Broken (a cut sync left it partly written).
Broken == MaxHead + 1

VARIABLES
    head,      \* the branch's head on its repository
    cues,      \* the commits of merges whose cue has not yet woken the service
    state,     \* the row's state (durable)
    served,    \* the row's commit (durable)
    slot,      \* the row's slot (durable)
    owner,     \* the row's owner, or Nobody once ended (durable)
    ownerEnd,  \* the owner's end was seen (the embedding app's durable row)
    claim,     \* the row's follow claim: the follower that holds it, or None (durable)
    restartBy, \* whose restart the row's `restarting` is: "follow" or "fix"
    files,     \* s -> the commit slot s's copy holds, None, or Broken
    prepared,  \* s -> the commit slot s was prepared at, or None
    proc,      \* the program that runs: [slot, commit], or NoProc
    pc,        \* f -> one of Pcs
    to,        \* f -> the commit follower f moves to, or None
    failed,    \* the commits whose prepare failed
    told,      \* the owner's messages, as <<commit, owner>>: each sent, its answer kept
    cuts,      \* calls cut and restarts by the owner so far
    crashes,   \* restarts of the framework so far
    stopped    \* ghost: a stop or an owner's end took the running service

vars == <<head, cues, state, served, slot, owner, ownerEnd, claim, restartBy, files, prepared,
          proc, pc, to, failed, told, cuts, crashes, stopped>>

Row == <<state, served, slot, owner, claim, restartBy>>

TypeOK ==
    /\ head \in Commits /\ cues \subseteq Commits
    /\ state \in States /\ served \in Commits /\ slot \in Slots
    /\ owner \in Owners \cup {Nobody} /\ ownerEnd \in BOOLEAN
    /\ claim \in Followers \cup {None} /\ restartBy \in {"follow", "fix", "none"}
    /\ files \in [Slots -> Commits \cup {None, Broken}]
    /\ prepared \in [Slots -> Commits \cup {None}]
    /\ proc \in [slot: Slots, commit: Commits] \cup {NoProc}
    /\ pc \in [Followers -> Pcs] /\ to \in [Followers -> Commits \cup {None}]
    /\ failed \subseteq Commits /\ told \subseteq (Commits \X Owners)
    /\ cuts \in 0..MaxCuts /\ crashes \in 0..MaxCrash /\ stopped \in BOOLEAN

Init ==
    /\ head = 1 /\ cues = {}
    /\ state = "running" /\ served = 1 /\ slot = "a" /\ owner = "p" /\ ownerEnd = FALSE
    /\ claim = None /\ restartBy = "none"
    /\ files = [s \in Slots |-> IF s = "a" THEN 1 ELSE None]
    /\ prepared = [s \in Slots |-> IF s = "a" THEN 1 ELSE None]
    /\ proc = [slot |-> "a", commit |-> 1]
    /\ pc = [f \in Followers |-> "idle"] /\ to = [f \in Followers |-> None]
    /\ failed = {} /\ told = {} /\ cuts = 0 /\ crashes = 0 /\ stopped = FALSE

Live == state \notin {"ended", "refused"}
\* The slot a follower writes: the other one, or with PrepareInPlace the served one.
Target == IF Break = "PrepareInPlace" THEN slot ELSE Other(slot)

-----------------------------------------------------------------------------
\* The world.

\* A merge lands. One through the framework's merge cues the service; one elsewhere does not.
Merge ==
    /\ head < MaxHead
    /\ head' = head + 1
    /\ \/ cues' = cues \cup {head + 1}
       \/ UNCHANGED cues
    /\ UNCHANGED <<Row, ownerEnd, files, prepared, proc, pc, to, failed, told, cuts, crashes,
                   stopped>>

\* A stop by the owner or its parent: written `ending` before it is sent (Copy.tla), then done.
Stop ==
    /\ state = "running"
    /\ state' = "ending" /\ stopped' = TRUE
    /\ UNCHANGED <<head, cues, served, slot, owner, ownerEnd, claim, restartBy, files, prepared,
                   proc, pc, to, failed, told, cuts, crashes>>

Ended ==
    /\ state = "ending"
    /\ state' = "ended" /\ owner' = Nobody /\ proc' = NoProc
    /\ UNCHANGED <<head, cues, served, slot, ownerEnd, claim, restartBy, files, prepared, pc, to,
                   failed, told, cuts, crashes, stopped>>

\* The owner ends: owner_ended/3 takes a running service (ends it; `keep` would hand it, which
\* changes only the owner, as Hand does). A start under way reads the end when it settles.
OwnerEnds ==
    /\ ~ownerEnd /\ owner # Nobody
    /\ ownerEnd' = TRUE
    /\ state' = IF state = "running" THEN "ending" ELSE state
    /\ stopped' = (stopped \/ state = "running")
    /\ UNCHANGED <<head, cues, served, slot, owner, claim, restartBy, files, prepared, proc, pc,
                   to, failed, told, cuts, crashes>>

\* A hand to another agent, once: only the owner moves. A tell goes to the owner of its moment.
Hand ==
    /\ state = "running" /\ ~ownerEnd /\ owner = "p"
    /\ owner' = "q"
    /\ UNCHANGED <<head, cues, state, served, slot, ownerEnd, claim, restartBy, files, prepared,
                   proc, pc, to, failed, told, cuts, crashes, stopped>>

\* A restart by the owner: it ends the program and starts it again in the same slot. It counts
\* as a cut does, so restarts do not starve the follows forever.
Fix ==
    /\ state = "running" /\ cuts < MaxCuts
    /\ state' = "restarting" /\ restartBy' = "fix" /\ proc' = NoProc /\ cuts' = cuts + 1
    /\ UNCHANGED <<head, cues, served, slot, owner, ownerEnd, claim, files, prepared, pc, to,
                   failed, told, crashes, stopped>>

FixStarts ==
    /\ state = "restarting" /\ restartBy = "fix"
    /\ restartBy' = "none"
    /\ IF ownerEnd
         THEN state' = "ended" /\ owner' = Nobody /\ proc' = NoProc
         ELSE state' = "running" /\ proc' = [slot |-> slot, commit |-> files[slot]]
              /\ UNCHANGED owner
    /\ UNCHANGED <<head, cues, served, slot, ownerEnd, claim, files, prepared, pc, to, failed,
                   told, cuts, crashes, stopped>>

\* A restart of the framework ends every follow's process. The row and the host stay. A slot
\* whose sync or prepare was under way is left as a cut leaves it.
Crash ==
    /\ crashes < MaxCrash
    /\ crashes' = crashes + 1
    /\ pc' = [f \in Followers |-> "idle"] /\ to' = [f \in Followers |-> None]
    /\ LET busy == {Target : f \in {g \in Followers : pc[g] \in {"sync", "prepare"}}}
       IN /\ files' = [s \in Slots |-> IF s \in busy THEN Broken ELSE files[s]]
          /\ prepared' = [s \in Slots |-> IF s \in busy THEN None ELSE prepared[s]]
    /\ UNCHANGED <<head, cues, Row, ownerEnd, proc, failed, told, cuts, stopped>>

\* The settle after a restart: a claim whose process is gone is cleared; a restart a restart cut
\* is ended, not started again (as Services' settle does).
Settle ==
    /\ Break # "NoSettle"
    /\ \/ /\ claim # None /\ pc[claim] = "idle"
          /\ claim' = None
          /\ IF state = "restarting" /\ restartBy = "follow"
               THEN state' = "ended" /\ owner' = Nobody /\ restartBy' = "none"
               ELSE UNCHANGED <<state, owner, restartBy>>
    /\ UNCHANGED <<head, cues, served, slot, ownerEnd, files, prepared, proc, pc, to, failed,
                   told, cuts, crashes, stopped>>

-----------------------------------------------------------------------------
\* A follow.

\* A wake-up, by a cue or by the poll, begins a follow: its claim is written only while the row
\* has none. It takes a pending cue, if any; the follow reads the newest head, whatever woke it.
Begin(f) ==
    /\ pc[f] = "idle" /\ state = "running"
    /\ IF Break = "NoClaim" THEN TRUE ELSE claim = None
    /\ claim' = f /\ pc' = [pc EXCEPT ![f] = "read"]
    /\ \/ /\ cues # {} /\ cues' = cues \ {CHOOSE c \in cues : TRUE}
          /\ to' = [to EXCEPT ![f] = IF Break = "TrustCue" THEN CHOOSE c \in cues : TRUE
                                     ELSE None]
       \/ /\ UNCHANGED cues /\ to' = [to EXCEPT ![f] = None]
    /\ UNCHANGED <<head, state, served, slot, owner, ownerEnd, restartBy, files, prepared, proc,
                   failed, told, cuts, crashes, stopped>>

\* The follow's end with nothing started: its claim goes, when it still holds it.
Done(f) ==
    /\ pc' = [pc EXCEPT ![f] = "idle"] /\ to' = [to EXCEPT ![f] = None]
    /\ claim' = IF claim = f THEN None ELSE claim

\* It reads the head. Only a newer commit than the served one, not failed, is followed.
Read(f) ==
    /\ pc[f] = "read"
    /\ LET c == IF Break = "TrustCue" /\ to[f] # None THEN to[f] ELSE head
       IN IF (Break = "TrustCue" /\ c # served) \/ (c > served /\ c \notin failed)
            THEN /\ to' = [to EXCEPT ![f] = c] /\ pc' = [pc EXCEPT ![f] = "sync"]
                 /\ UNCHANGED claim
            ELSE Done(f)
    /\ UNCHANGED <<head, cues, state, served, slot, owner, ownerEnd, restartBy, files, prepared,
                   proc, failed, told, cuts, crashes, stopped>>

\* The sync of the target slot from a checkout of `to`: whole, or cut (the slot unknown, the
\* follow ends with nothing told; the next wake-up does it again).
Sync(f) ==
    /\ pc[f] = "sync"
    /\ prepared' = [prepared EXCEPT ![Target] = None]
    /\ \/ /\ files' = [files EXCEPT ![Target] = to[f]]
          /\ pc' = [pc EXCEPT ![f] = "prepare"]
          /\ UNCHANGED <<to, claim, cuts>>
       \/ /\ cuts < MaxCuts /\ cuts' = cuts + 1
          /\ files' = [files EXCEPT ![Target] = Broken]
          /\ Done(f)
    /\ UNCHANGED <<head, cues, state, served, slot, owner, ownerEnd, restartBy, proc, failed,
                   told, crashes, stopped>>

\* Prepare in the target slot, bounded: it succeeds, or fails (its exit or its bound), or a drop
\* cuts the call. A failure marks the commit failed and tells the row's owner of the moment.
Prepare(f) ==
    /\ pc[f] = "prepare"
    /\ \/ /\ prepared' = [prepared EXCEPT ![Target] = to[f]]
          /\ pc' = [pc EXCEPT ![f] = "swap"]
          /\ UNCHANGED <<to, claim, failed, told, cuts, proc>>
       \/ /\ prepared' = [prepared EXCEPT ![Target] = None]
          /\ failed' = failed \cup {to[f]}
          /\ told' = IF Break = "NoTell" \/ owner = Nobody THEN told
                     ELSE told \cup {<<to[f], owner>>}
          /\ Done(f)
          /\ proc' = IF Break = "StopFirst" THEN NoProc ELSE proc
          /\ UNCHANGED cuts
       \/ /\ cuts < MaxCuts /\ cuts' = cuts + 1
          /\ prepared' = [prepared EXCEPT ![Target] = None]
          /\ Done(f)
          /\ UNCHANGED <<failed, told, proc>>
    /\ UNCHANGED <<head, cues, state, served, slot, owner, ownerEnd, restartBy, files,
                   crashes, stopped>>

\* The swap's end: the old program ends, the row says `restarting` into the target slot at `to`,
\* written only while the row is running and holds this follow's claim.
Swap(f) ==
    /\ pc[f] = "swap"
    /\ IF Break = "NoExpect" \/ (state = "running" /\ claim = f)
         THEN /\ state' = "restarting" /\ restartBy' = "follow"
              /\ served' = to[f] /\ slot' = Target /\ proc' = NoProc
              /\ pc' = [pc EXCEPT ![f] = "start"]
              /\ UNCHANGED <<to, claim>>
         ELSE /\ Done(f)
              /\ UNCHANGED <<state, restartBy, served, slot, proc>>
    /\ UNCHANGED <<head, cues, owner, ownerEnd, files, prepared, failed, told, cuts, crashes, stopped>>

\* The swap's start in the new slot. It reads the owner's end as every start does: a program
\* whose owner ended is ended. A start that fails leaves the row `refused`. An old program's
\* end or a start whose call has no answer leaves the row `restarting`, for SettleStart. Each
\* answer is told to the owner of its moment, the one the row named before the start.
Start(f) ==
    /\ pc[f] = "start"
    /\ Done(f)
    /\ told' = IF Break = "NoSwapTell" \/ owner = Nobody THEN told
               ELSE told \cup {<<served, owner>>}
    /\ \/ /\ restartBy' = "none"
          /\ IF ownerEnd /\ Break # "StartAfterEnd"
               THEN state' = "ended" /\ owner' = Nobody /\ proc' = NoProc
               ELSE state' = "running" /\ proc' = [slot |-> slot, commit |-> served]
                    /\ UNCHANGED owner
       \/ /\ restartBy' = "none"
          /\ state' = "refused" /\ proc' = NoProc /\ owner' = Nobody
       \/ /\ UNCHANGED <<state, restartBy, owner, proc>>
    /\ UNCHANGED <<head, cues, served, slot, ownerEnd, files, prepared, failed, cuts, crashes, stopped>>

\* The part's settle of a swap whose end or start had no answer, once no follow holds the row.
\* A start that was sent is read on the host once its bound has passed: the row is made running
\* (or ended, when its owner ended), or refused. A start never sent, as when the old program's
\* end was not seen within its grace, is ended, as a restart that a restart cut. It tells no
\* one: the swap's answer was told already.
SettleStart ==
    /\ state = "restarting" /\ restartBy = "follow" /\ claim = None
    /\ restartBy' = "none"
    /\ \/ /\ IF ownerEnd
               THEN state' = "ended" /\ owner' = Nobody /\ proc' = NoProc
               ELSE state' = "running" /\ proc' = [slot |-> slot, commit |-> served]
                    /\ UNCHANGED owner
       \/ /\ state' = "refused" /\ proc' = NoProc /\ owner' = Nobody
       \/ /\ state' = "ended" /\ proc' = NoProc /\ owner' = Nobody
    /\ UNCHANGED <<head, cues, served, slot, ownerEnd, claim, files, prepared, pc, to, failed,
                   told, cuts, crashes, stopped>>

Follow(f) == Begin(f) \/ Read(f) \/ Sync(f) \/ Prepare(f) \/ Swap(f) \/ Start(f)

Next ==
    \/ Merge \/ Stop \/ Ended \/ OwnerEnds \/ Hand \/ Fix \/ FixStarts \/ Crash \/ Settle
    \/ SettleStart \/ \E f \in Followers : Follow(f)

\* The poll wakes the service again and again, so each follow step and the settle are fair; a
\* stop, an owner's end and a restart, once begun, finish.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A f \in Followers : WF_vars(Follow(f))
    /\ WF_vars(Settle) /\ WF_vars(SettleStart) /\ WF_vars(Ended) /\ WF_vars(FixStarts)

-----------------------------------------------------------------------------
\* Properties.

\* The served commit only moves forward.
ServedForward == [][served' >= served]_served

\* The program that runs is the row's: its slot and commit, on files synced and prepared for
\* that commit. So no follow writes under the served program, and a failed prepare, which only
\* writes the other slot, leaves the old commit served.
ServedIntact ==
    proc # NoProc =>
        /\ proc.slot = slot /\ proc.commit = served
        /\ files[slot] = served /\ prepared[slot] = served

\* A prepare that fails keeps the program that ran, and the row's commit.
FailKeepsServed ==
    [][\A f \in Followers : (pc[f] = "prepare" /\ failed' # failed) =>
           (proc' = proc /\ served' = served)]_vars

\* A failed commit was told to the owner of its moment (while the service had one).
FailTold == \A c \in failed : (\E o \in Owners : <<c, o>> \in told) \/ owner = Nobody

\* Every swap's start tells the owner of its moment its answer: the new commit serves, it was
\* refused, or it has no answer yet (F-732). Only a restart of the framework cuts a start
\* before it answers, and that swap is ended (Settle).
SwapTold ==
    [][\A f \in Followers :
         (pc[f] = "start" /\ pc'[f] = "idle" /\ crashes' = crashes /\ owner # Nobody)
             => <<served, owner>> \in told']_vars

\* At most one follow per service runs.
OneFollow == Cardinality({f \in Followers : pc[f] # "idle"}) <= 1

\* A stop or an owner's end is final: no follow starts the service again.
EndHolds == stopped => state \in {"ending", "ended"}

\* No program runs for a row that ended, or whose owner ended once its start settled.
EndedRunsNothing == ~Live => proc = NoProc
OwnerEndTaken == (ownerEnd /\ state = "running") => FALSE

\* Every merge is eventually served (by it or a newer commit), or reported as failed (it or a
\* newer commit that took it in), or the service has ended.
EveryMergeAnswered ==
    \A c \in Commits :
        (head >= c) ~> (served >= c \/ (\E d \in failed : d >= c) \/ ~Live)

=============================================================================
