---------------------------- MODULE NodeRelease ----------------------------
(***************************************************************************)
(* The releases of a host's node: how one is built there, how a switch     *)
(* names it, how the keeper starts it and goes back, and how old ones are   *)
(* removed (F-891, unit 6a). What a switch does to an agent and to the call *)
(* of its hook is NodeSwitch.tla's.                                        *)
(*                                                                         *)
(* All of it is kept on the host, in one folder: the releases, the links    *)
(* `current` and `previous`, the mark `good` in a release, the name of the  *)
(* release that failed, and the mark `began`. The rules:                    *)
(*                                                                         *)
(* 1. A build is made beside its place and renamed there once it is whole. *)
(* 2. The switch, the keeper and the removal each take one lock, and read   *)
(*    what they decide by only once they have it. The lock ends with its    *)
(*    holder.                                                              *)
(* 3. A switch checks that the release is there, makes `current` the       *)
(*    `previous` if it is good, names the new one, and then ends a node     *)
(*    that runs another. So a switch cut between the last two is finished   *)
(*    by the same call made again.                                         *)
(* 4. The caller hears yes only from a hello that names its release and was *)
(*    heard since its call began, or that stands while the script finds     *)
(*    that release open. What the instance holds of a node may be of one    *)
(*    that has ended.                                                       *)
(* 5. The keeper writes `began` before each start: the release, the boot    *)
(*    and the count. A node that was asked to stop marks it clean. The      *)
(*    start before counts as failed when its mark is there for the same     *)
(*    release and the same boot, and is not clean, and the release is not   *)
(*    good. A count is of one release, and a switch starts it at zero. A    *)
(*    release that is good has none: it may have failed before its hello.   *)
(* 6. At MaxTries the keeper writes which release failed, and names         *)
(*    `previous`. With no previous it goes on trying, and that name shows   *)
(*    it. A release is good after its first hello.                         *)
(* 7. The removal keeps `current`, `previous` and the release in `began`,   *)
(*    which a node may still run.                                          *)
(* 8. A keeper that ends alone takes its node with it, and the next keeper  *)
(*    starts nothing while that node still runs: it holds the home, so each *)
(*    start beside it would fail, and a release that is fine be given up.   *)
(* 9. A keeper that finds no release ends its service, and so does a person *)
(*    who stops it. A switch leaves the service on. It asks for a restart   *)
(*    when the last start was of another release, or there was none: a      *)
(*    plain start does nothing to a service that is about to end.           *)
(*                                                                         *)
(* Models Deploy.Build and Deploy.Builder, Deploy.Folder, the keeper's      *)
(* script nix/host/node/caf-node-keeper.sh, and Deploy.Switch.              *)
(*                                                                         *)
(* What it abstracts. Three releases and three callers. The keeper and the  *)
(* removal are one step each under the lock, and the switch is one step for *)
(* each thing it writes. Who calls, the quiet hours and the build's log     *)
(* need no rule here. That the removal keeps the newest one not switched to *)
(* is a comfort and not a rule: a switch to one that is gone is refused.    *)
(* An answer `no_hello` may come at any time, since its bound has no length *)
(* here. `heard` is the link alone: a switch goes over an ssh of its own.   *)
(* `up` is a link that works: an instance that answers with another word    *)
(* makes no release good. A restart that was asked for ends the node later, *)
(* and the lock is free by then.                                           *)
(*                                                                         *)
(* Faults: at most MaxFaults of a crash of the node or of its keeper alone  *)
(* (one of the two at most, fewer than MaxTries, so a release that is fine  *)
(* never fails MaxTries times), a stop asked by a                           *)
(* person, a reboot, a switch whose script is killed, a cut build and a cut *)
(* link.                                                                    *)
(*                                                                         *)
(* Fairness: the keeper, a node that starts, its hello and the answer to it,*)
(* a service that ends or restarts, the switch's steps and answer, and a    *)
(* caller whose switch was cut, who asks again. A build,                    *)
(* a removal, a fault, a link that comes back and a first ask get none.     *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has  *)
(* a Break_NodeRelease_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Old,       \* the release that runs at first and is good, or "none": the first deploy
    First,     \* what the first caller asks for
    Second,    \* what the second caller asks for
    Third,     \* what the third caller asks for, or "none": there are two
    NoStart,   \* the releases that never come up
    Ends,      \* the releases that come up and end before their hello
    Flaky,     \* the releases whose start may fail until they are good, each time a fault
    MaxTries,  \* failed starts before the keeper goes back
    MaxFaults,
    Break

Breaks == {
    "none",
    "PublishFirst",   \* a build is made in its place
    "RemoveUnlocked", \* the removal does not take the lock
    "RemovesPrevious",\* the removal keeps `current` alone, beside the one that runs
    "RemovesRunning", \* the removal does not look at `began`
    "LockStays",      \* a lock file that outlives its holder
    "KeeperReadsFirst",\* the keeper reads `current` and counts before it has the lock, and not again
    "PreviousAny",    \* `previous` is what was current, good or not
    "NamedIsRun",     \* the same switch again looks at the link alone
    "NamedIsYes",     \* the caller hears yes once the link names its release
    "OldHello",       \* the caller hears yes from a hello of before its call
    "ServiceStays",   \* a switch leaves a service that ended as it is
    "StartsOnly",     \* a switch only starts a service that runs no node
    "TriesStay",      \* the count goes on from one release to the next
    "GoodCounts",     \* a release keeps its count when it is good
    "CountsBoot",     \* a start after a reboot counts as failed
    "CountsStop",     \* a start after a stop that was asked counts as failed
    "OldNodeStays",   \* a keeper that ends alone leaves its node, and the next one does not wait
    "NoWayBack",      \* the keeper never goes back
    "FailUnsaid"      \* with no previous, nothing says that the release failed
}

Rels == {"a", "b", "c"}
None == "none"
Callers == IF Third = None THEN {1, 2} ELSE {1, 2, 3}
To(i) == CASE i = 1 -> First [] i = 2 -> Second [] OTHER -> Third

ASSUME
    /\ Old \in Rels \cup {None} /\ First \in Rels /\ Second \in Rels
    /\ Third \in Rels \cup {None}
    /\ NoStart \subseteq Rels \ {Old} /\ Ends \subseteq Rels \ {Old} /\ Flaky \subseteq Rels \ {Old}
    /\ MaxTries \in Nat /\ MaxTries > 1 /\ MaxFaults \in Nat /\ Break \in Breaks

VARIABLES
    built,   \* the releases that have a folder in its place
    whole,   \* those whose folder is complete
    half,    \* the release being built, or none
    cur,     \* the link `current`
    prev,    \* the link `previous`
    good,    \* the releases marked good
    failed,  \* the release last given up, or none
    began,   \* the keeper's mark
    kseen,   \* the release and the count the keeper read before it had the lock (only in the break)
    node,    \* "down", "starting" or "up"
    run,     \* the release it is, or none
    left,    \* the release of a node whose keeper ended and that still runs, or none
    lock,    \* the caller whose switch holds the lock, or 0
    st,      \* each caller: "idle", the switch's next step ("prev", "name", "end"), "named" (it waits),
             \*   "cut", or its answer
    svc,     \* the service: "on", "leaving" (its keeper found no release), "empty" (it ended so),
             \*   or "stopped" by a person
    ending,  \* a restart was asked for, and what runs has not ended yet
    fresh,   \* the callers for whom a hello of their release counts
    heard,   \* the link is there
    boot, crashed, faults

files == <<built, whole, half, cur, prev, good, failed, began>>
proc == <<kseen, left, node, run, svc, ending>>
world == <<heard, boot, crashed, faults>>
vars == <<files, proc, fresh, lock, st, world>>

Steps == {"prev", "name", "end"}
Unread == [rel |-> None, n |-> 0]
Answers == {"yes", "back", "replaced", "nohello", "notbuilt"}

Init ==
    /\ built = {Old} \ {None} /\ whole = built /\ half = None
    /\ cur = Old /\ prev = None /\ good = built /\ failed = None
    /\ began = [rel |-> Old, boot |-> 0, n |-> 0, clean |-> FALSE]
    /\ kseen = Unread /\ left = None /\ node = (IF Old = None THEN "down" ELSE "up") /\ run = Old
    /\ svc = "on" /\ ending = FALSE /\ fresh = {}
    /\ lock = 0 /\ st = [i \in Callers |-> "idle"]
    /\ heard \in BOOLEAN /\ boot = 0 /\ crashed = FALSE /\ faults = 0

Fault == faults < MaxFaults /\ faults' = faults + 1

Asking == {i \in Callers : st[i] \in Steps \cup {"named"}}

-----------------------------------------------------------------------------
\* The build and the removal.

Build(r) ==
    /\ half = None /\ r \notin built /\ half' = r
    /\ built' = IF Break = "PublishFirst" THEN built \cup {r} ELSE built
    /\ UNCHANGED <<whole, cur, prev, good, failed, began, proc, fresh, lock, st, world>>

BuildCut ==
    /\ half # None /\ Fault /\ half' = None
    /\ UNCHANGED <<built, whole, cur, prev, good, failed, began, proc, fresh, lock, st>>
    /\ UNCHANGED <<heard, boot, crashed>>

Publish ==
    /\ half # None /\ half' = None
    /\ built' = built \cup {half} /\ whole' = whole \cup {half}
    /\ UNCHANGED <<cur, prev, good, failed, began, proc, fresh, lock, st, world>>

Kept ==
    {cur} \cup (IF Break = "RemovesPrevious" THEN {} ELSE {prev})
          \cup (IF Break = "RemovesRunning" THEN {} ELSE {began.rel})

Remove(r) ==
    /\ lock = 0 \/ Break = "RemoveUnlocked"
    /\ r \in whole \ Kept
    /\ built' = built \ {r} /\ whole' = whole \ {r} /\ good' = good \ {r}
    /\ UNCHANGED <<half, cur, prev, failed, began, proc, fresh, lock, st, world>>

-----------------------------------------------------------------------------
\* The switch, a script on the host.

\* The call begins here, so no hello of before it counts.
Take(i) ==
    /\ lock = 0 /\ st[i] \in {"idle", "cut"}
    /\ LET next == IF cur = To(i) THEN (IF Break = "NamedIsRun" THEN "named" ELSE "end")
                   ELSE IF To(i) \notin built THEN "notbuilt" ELSE "prev"
       IN st' = [st EXCEPT ![i] = next] /\ lock' = IF next \in Steps THEN i ELSE 0
    /\ fresh' = IF Break = "OldHello" /\ To(i) \in good THEN fresh \cup {i} ELSE fresh \ {i}
    /\ UNCHANGED <<files, proc, world>>

SetPrev(i) ==
    /\ st[i] = "prev" /\ st' = [st EXCEPT ![i] = "name"]
    /\ prev' = IF cur \in good \/ Break = "PreviousAny" THEN cur ELSE prev
    /\ UNCHANGED <<built, whole, half, cur, good, failed, began, proc, fresh, lock, world>>

SetCur(i) ==
    /\ st[i] = "name" /\ st' = [st EXCEPT ![i] = "end"]
    /\ cur' = To(i) /\ failed' = IF failed = To(i) THEN None ELSE failed
    /\ began' = IF Break = "TriesStay" THEN began ELSE [began EXCEPT !.n = 0]
    /\ UNCHANGED <<built, whole, half, prev, good, proc, fresh, lock, world>>

\* It asks for the service's restart or start, which goes on without it, and lets go of the lock. A hello
\* from before the call counts here, if there is one: the release is open, so it says what is true.
AskService(i) ==
    LET restart == began.rel # cur
    IN
    /\ st[i] = "end" /\ st' = [st EXCEPT ![i] = "named"] /\ lock' = 0
    /\ ending' = (ending \/ (restart /\ node # "down"))
    /\ svc' = IF Break = "ServiceStays" THEN svc
              ELSE IF svc = "leaving" /\ (~restart \/ Break = "StartsOnly") THEN svc ELSE "on"
    /\ fresh' = IF ~restart /\ node = "up" /\ ~ending THEN fresh \cup {i} ELSE fresh
    /\ UNCHANGED <<files, kseen, left, node, run, world>>

Killed(i) ==
    /\ st[i] \in Steps \cup {"named"} /\ Fault /\ st' = [st EXCEPT ![i] = "cut"]
    /\ lock' = IF lock = i /\ Break # "LockStays" THEN 0 ELSE lock
    /\ UNCHANGED <<files, proc, fresh, heard, boot, crashed>>

Answer(i) ==
    /\ st[i] = "named"
    /\ \/ /\ i \in fresh \/ (Break = "NamedIsYes" /\ cur = To(i))
          /\ st' = [st EXCEPT ![i] = "yes"]
       \/ /\ failed = To(i) /\ (cur # To(i) \/ prev = None) /\ st' = [st EXCEPT ![i] = "back"]
       \/ /\ failed # To(i) /\ cur # To(i) /\ st' = [st EXCEPT ![i] = "replaced"]
       \/ /\ cur = To(i) /\ st' = [st EXCEPT ![i] = "nohello"]
    /\ fresh' = fresh \ {i}
    /\ UNCHANGED <<files, proc, lock, world>>

-----------------------------------------------------------------------------
\* The keeper and the node.

StartFailed(c) ==
    /\ began.rel = c /\ c \notin good
    /\ began.boot = boot \/ Break = "CountsBoot"
    /\ ~began.clean \/ Break = "CountsStop"

Tries(c) ==
    LET kept == IF c \in good /\ Break # "GoodCounts" THEN 0
                ELSE IF began.rel = c \/ Break = "TriesStay" THEN began.n ELSE 0
    IN IF StartFailed(c) THEN kept + 1 ELSE kept

Starts == node = "down" /\ svc = "on" /\ ~ending

KeeperReads ==
    /\ Break = "KeeperReadsFirst" /\ Starts /\ kseen = Unread /\ cur # None
    /\ kseen' = [rel |-> cur, n |-> Tries(cur)]
    /\ UNCHANGED <<files, left, node, run, svc, ending, fresh, lock, st, world>>

Keeper ==
    LET early == Break = "KeeperReadsFirst"
        c == IF early THEN kseen.rel ELSE cur
        n == IF early THEN kseen.n ELSE Tries(c)
        over == n >= MaxTries
        back == over /\ prev # None /\ Break # "NoWayBack"
        next == IF back THEN prev ELSE cur
    IN
    /\ Starts /\ lock = 0 /\ c # None
    /\ left = None \/ Break = "OldNodeStays"
    /\ cur' = next
    /\ failed' = IF back \/ (over /\ prev = None /\ Break # "FailUnsaid") THEN c ELSE failed
    /\ began' = [rel |-> next, boot |-> boot, clean |-> FALSE,
                 n |-> IF back THEN 0 ELSE IF over THEN MaxTries ELSE n]
    /\ node' = "starting" /\ run' = next /\ kseen' = Unread
    /\ UNCHANGED <<built, whole, half, prev, good, left, svc, ending, fresh, lock, st, world>>

\* No release is named. The service does not start a keeper again that ended for this.
KeeperEmpty ==
    /\ Starts /\ lock = 0 /\ cur = None /\ svc' = "leaving"
    /\ UNCHANGED <<files, kseen, left, node, run, ending, fresh, lock, st, world>>

ServiceEnds ==
    /\ svc = "leaving" /\ svc' = "empty"
    /\ UNCHANGED <<files, kseen, left, node, run, ending, fresh, lock, st, world>>

Down == node' = "down" /\ run' = None

\* The restart that a switch asked for: a stop that somebody asked, so it is clean.
Restarts ==
    /\ ending /\ ending' = FALSE /\ Down
    /\ began' = IF node = "down" THEN began ELSE [began EXCEPT !.clean = TRUE]
    /\ UNCHANGED <<built, whole, half, cur, prev, good, failed, kseen, left, svc, fresh, lock, st, world>>

Open ==
    /\ node = "starting"
    /\ IF run \in NoStart \/ left # None THEN Down ELSE node' = "up" /\ run' = run
    /\ UNCHANGED <<files, kseen, left, svc, ending, fresh, lock, st, world>>

OpenFails ==
    /\ node = "starting" /\ run \in Flaky \ good /\ Fault /\ Down
    /\ UNCHANGED <<files, kseen, left, svc, ending, fresh, lock, st, heard, boot, crashed>>

EndsEarly ==
    /\ node = "up" /\ run \in Ends /\ Down
    /\ UNCHANGED <<files, kseen, left, svc, ending, fresh, lock, st, world>>

\* The instance hears the hello of a caller's release. Any later hello of the same node changes nothing.
Hello ==
    LET hears == {i \in Asking : To(i) = run} IN
    /\ node = "up" /\ heard /\ run \notin Ends /\ ~(hears \subseteq fresh)
    /\ fresh' = fresh \cup hears
    /\ UNCHANGED <<files, proc, lock, st, world>>

\* The node hears the instance's answer: its release is good. A caller may have its yes before that.
Answered ==
    /\ node = "up" /\ heard /\ run \notin Ends /\ run \notin good
    /\ good' = good \cup {run} /\ failed' = IF failed = run THEN None ELSE failed
    /\ UNCHANGED <<built, whole, half, cur, prev, began, proc, fresh, lock, st, world>>

-----------------------------------------------------------------------------
\* What else happens to them.

Crash ==
    /\ node = "up" /\ ~crashed /\ Fault /\ crashed' = TRUE /\ Down
    /\ UNCHANGED <<files, kseen, left, svc, ending, fresh, lock, st, heard, boot>>

\* The keeper alone ends, killed or out of memory. The service starts another one.
KeeperEnds ==
    /\ node \in {"starting", "up"} /\ left = None /\ ~crashed /\ Fault /\ crashed' = TRUE
    /\ left' = run /\ Down
    /\ UNCHANGED <<files, kseen, svc, ending, fresh, lock, st, heard, boot>>

LeftEnds ==
    /\ left # None /\ Break # "OldNodeStays" /\ left' = None
    /\ UNCHANGED <<files, kseen, node, run, svc, ending, fresh, lock, st, world>>

\* A person restarts the service, or stops it: then it stays so until a switch or the next boot.
StopAsked ==
    /\ node = "up" /\ Fault /\ Down /\ svc' \in {"on", "stopped"} /\ ending' = FALSE
    /\ began' = [began EXCEPT !.clean = TRUE]
    /\ UNCHANGED <<built, whole, half, cur, prev, good, failed, kseen, left, fresh, lock, st>>
    /\ UNCHANGED <<heard, boot, crashed>>

Reboot ==
    /\ Fault /\ boot' = boot + 1 /\ Down /\ left' = None /\ kseen' = Unread /\ half' = None
    /\ svc' = "on" /\ ending' = FALSE
    /\ st' = [i \in Callers |-> IF st[i] \in Steps THEN "cut" ELSE st[i]] /\ lock' = 0
    /\ UNCHANGED <<built, whole, cur, prev, good, failed, began, fresh, heard, crashed>>

LinkCut ==
    /\ heard /\ Fault /\ heard' = FALSE
    /\ UNCHANGED <<files, kseen, left, node, run, svc, ending, fresh, lock, st, boot, crashed>>

LinkBack ==
    /\ ~heard /\ heard' = TRUE
    /\ UNCHANGED <<files, proc, fresh, lock, st, boot, crashed, faults>>

-----------------------------------------------------------------------------

Next ==
    \/ \E r \in Rels : Build(r) \/ Remove(r)
    \/ BuildCut \/ Publish
    \/ \E i \in Callers : Take(i) \/ SetPrev(i) \/ SetCur(i) \/ AskService(i) \/ Killed(i) \/ Answer(i)
    \/ KeeperReads \/ Keeper \/ KeeperEmpty \/ ServiceEnds \/ Restarts
    \/ Open \/ OpenFails \/ EndsEarly \/ Hello \/ Answered
    \/ Crash \/ KeeperEnds \/ LeftEnds \/ StopAsked \/ Reboot \/ LinkCut \/ LinkBack

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(KeeperReads) /\ WF_vars(Keeper) /\ WF_vars(KeeperEmpty) /\ WF_vars(ServiceEnds)
    /\ WF_vars(Restarts) /\ WF_vars(Open) /\ WF_vars(EndsEarly) /\ WF_vars(LeftEnds)
    /\ WF_vars(Hello) /\ WF_vars(Answered)
    /\ \A i \in Callers :
         /\ WF_vars(SetPrev(i)) /\ WF_vars(SetCur(i)) /\ WF_vars(AskService(i)) /\ WF_vars(Answer(i))
         /\ WF_vars(st[i] = "cut" /\ Take(i))

-----------------------------------------------------------------------------

TypeOK ==
    /\ built \subseteq Rels /\ whole \subseteq built /\ half \in Rels \cup {None}
    /\ cur \in Rels \cup {None} /\ prev \in Rels \cup {None} /\ good \subseteq Rels
    /\ failed \in Rels \cup {None} /\ kseen \in [rel : Rels \cup {None}, n : 0..(MaxTries + 1)]
    /\ began \in [rel : Rels \cup {None}, boot : 0..MaxFaults, n : 0..MaxTries, clean : BOOLEAN]
    /\ node \in {"down", "starting", "up"} /\ run \in Rels \cup {None} /\ left \in Rels \cup {None}
    /\ lock \in {0} \cup Callers /\ st \in [Callers -> {"idle", "named", "cut"} \cup Steps \cup Answers]
    /\ svc \in {"on", "leaving", "empty", "stopped"} /\ ending \in BOOLEAN
    /\ fresh \subseteq Callers
    /\ heard \in BOOLEAN /\ boot \in 0..MaxFaults /\ crashed \in BOOLEAN /\ faults \in 0..MaxFaults

\* What is named or runs is a complete release: no half build, and none that was removed.
OnlyWhole == {cur, run, left} \subseteq whole \cup {None}

\* The way back leads to a good release that is there.
BackIsGood == prev # None => prev \in whole /\ prev \in good

\* A release that is fine is never given up.
OnlyBadIsGivenUp == failed \in NoStart \cup Ends \cup {None}

\* A good release is never given up, also one that failed before it was good.
GoodStays == [][failed' # failed /\ failed' # None => failed' \notin good]_vars

\* The keeper gives up the release that is named at that moment, so it never undoes a switch.
NoSwitchUndone == [][failed' # failed /\ failed' # None => failed' = cur]_vars

\* A caller hears yes from a hello that counts, and one counts only from a node of its release that was up
\* since it asked. That node may have ended a moment ago.
YesIsTrue ==
    [][\A i \in Callers :
        /\ st'[i] = "yes" /\ st[i] # "yes" => i \in fresh
        /\ i \in fresh' \ fresh => node = "up" /\ run = To(i)]_vars

\* A switch that was not cut leaves the service on, whatever ended it before.
SwitchStarts == [][\A i \in Callers : st[i] = "end" /\ st'[i] = "named" => svc' = "on"]_vars

\* Once a release is named the service runs, but for a person who stopped it.
Served == cur # None ~> svc \in {"on", "stopped"}

\* Every caller has an answer in the end, also one whose switch was cut.
CallerAnswered ==
    \A i \in Callers : (st[i] \notin Answers \cup {"idle"}) ~> (st[i] \in Answers)

\* In the end a node runs, and it is the release that is named. For a host that has a good one, and
\* where no person stopped the service.
NodeBack == <>[](node = "up" /\ run = cur) \/ <>[](svc = "stopped")

\* A host with nothing to go back to says that its release failed.
FailShown == \A r \in NoStart : (cur = r /\ prev = None) ~> (failed = r \/ cur # r \/ svc = "stopped")

=============================================================================
