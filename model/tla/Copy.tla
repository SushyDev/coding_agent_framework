-------------------------------- MODULE Copy --------------------------------
(***************************************************************************)
(* A host's copy of one worktree, and the jobs and services that run in    *)
(* it: the sync that brings the copy in step before each start, the start  *)
(* held by dtach on the host, a job's log, exit or timeout and its fetch   *)
(* back, a service ended by its owner, by its owner's end or by a restart. *)
(* The ssh connection to the host drops at any step and comes back or      *)
(* not, and the framework restarts at any step.                            *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework (none built yet):          *)
(*   Copies    the copy's turn (durable): taken by a run before its sync   *)
(*             and given back once its start is settled, so two runs on    *)
(*             one copy take turns; the sync itself (rsync over ssh, in    *)
(*             memory), the record it takes of each named fetch path       *)
(*             before it sends, and whether it completed; since F-329 the  *)
(*             sync's first two commands, the push of the worktree's head  *)
(*             into the copy's own .git and the reset of the copy's HEAD   *)
(*             and index to it, each on the host under the copy's lock;    *)
(*   Jobs      each job's row (durable): asked, syncing, synced, starting, *)
(*             running, then its end as read from the host (exited with    *)
(*             its code, timed out, or lost); the run call (in memory),    *)
(*             which waits for that end, fetches each named path the       *)
(*             worktree still holds as the sync recorded it, answers the   *)
(*             others as a conflict, and answers;                          *)
(*   Services  each service's row, owner and keep flag (durable); its      *)
(*             start, which is a run like a job's; its end when its owner  *)
(*             ends without keep, and its restart (an end, then a start);  *)
(*   Shell     over ssh: one connection per host, which a drop or a        *)
(*             restart of the framework cuts. A command cut in flight may  *)
(*             still have run on the host; the local rsync ends with its   *)
(*             caller (Shell.Reaper);                                      *)
(*   the host's side of a sync: rsync's server, under a lock of the copy   *)
(*             it holds for its whole life. It may wait for the lock and   *)
(*             write on after its local side ended, until it notices; the  *)
(*             next sync takes the lock under its deadline;                *)
(*   Holder    dtach -n on the host: a held job or service outlives the    *)
(*             connection and the framework. A job's wrapper on the host   *)
(*             ends what is left of the job's process group when its       *)
(*             command exits, before it reaps the command, then writes the *)
(*             exit code (or "timeout") to a file and exits; at the job's  *)
(*             timeout it ends the group.                                  *)
(*   Services  a service's forward (F-89's design, not built yet, F-91):   *)
(*             an ssh -N -L with ExitOnForwardFailure, held by dtach on    *)
(*             the workstation, started once the service's start is       *)
(*             settled; the start answers once the forward is open, and a *)
(*             forward that fails there ends the service, whose start then *)
(*             answers refused. A service's end or restart ends its        *)
(*             forward first, and sends its own end once the forward's     *)
(*             socket reads dead;                                          *)
(*   Recoveries a forward whose socket reads dead while its service runs: *)
(*             claimed (the row says reopening, durable, with the state    *)
(*             it claims: the service's start and the forward's open      *)
(*             count), then reopened once if the claim is still current;   *)
(*             a reopen that fails, or a claim a restart cut off, waits    *)
(*             for a person (the row says failed).                         *)
(*   Jobs      a job's forwards (F-330): a job that names forwards opens   *)
(*             its own ssh once its copy is synced, with an -R per forward *)
(*             and ExitOnForwardFailure, after a check that each local     *)
(*             socket listens; its start is sent only once that ssh says   *)
(*             every forward is up, and one that fails, or drops before    *)
(*             the start, refuses the job. Its remote side waits on the    *)
(*             host for the job's wrapper to be gone, or for a start that  *)
(*             never came past the start's deadline, then removes the      *)
(*             remote sockets and exits, so the ssh ends with the job with *)
(*             no part of the framework alive. It drops on its own         *)
(*             (JfDrops), counted with MaxFwdDrops; a job it dropped under *)
(*             runs on without it.                                         *)
(*                                                                         *)
(* The forward is open when its own ssh listens on the local port (the     *)
(* listener's pid is the forward's), not when the port listens: another    *)
(* program may hold it (OpenByPort). Its ssh binds the local port without  *)
(* the service listening, so the forward need not start first. Its own ssh *)
(* drops (FwdDrops) apart from Shell's connection, and fails to connect    *)
(* while that connection is down. A dtach -n of the forward is local: a    *)
(* restart of the framework before its answer ends it held or never held.  *)
(*                                                                         *)
(* Runs are Jobs and Svcs: each job is asked once; a service is started    *)
(* once and restarted up to MaxSvcRestarts times. A run that has asked     *)
(* waits for the copy's turn, syncs, sends its start, and gives the turn   *)
(* back once the start is settled: the start's reply, or after a cut the   *)
(* host's read. A cut sync is refused at once, and gives the turn back     *)
(* once its host side can no longer take the lock. `whole` says no sync   *)
(* is writing the copy or was cut while writing since the last one         *)
(* completed. `fresh[r]` is a ghost: a sync that began after r asked has   *)
(* completed since.                                                        *)
(*                                                                         *)
(* A command in flight (`cmd` "busy") is cut by a drop ("cut") or ended by *)
(* a restart ("none"). A start or an end that was sent may land on the     *)
(* host after the cut (`inflight`), up to its deadline; past it, it never  *)
(* lands (NeverLands). That is the one assumption about time beside the    *)
(* deadline flags: the host runs a command it got within the command's     *)
(* deadline, or never. A sync's host side (`hs`) is the same kind of       *)
(* command, and the lock (`lock`) is what keeps it apart from the next.    *)
(*                                                                         *)
(* Assumed, not modeled (F-72's build note, Findings): a host does not     *)
(* restart; a wrapper killed before it writes the exit file takes the      *)
(* job's group with it; the fetch's compare of one path and its write of   *)
(* that path are one step. A service does not exit by itself. A start      *)
(* that dtach refuses is a refused answer like a cut sync, and is left     *)
(* out. The order of the wrapper's end of the group before its reap of     *)
(* the command, so a kill never reaches a reused id, is Shell.tla's.       *)
(*                                                                         *)
(* Left abstract: the files of a sync (the host's side takes the lock and  *)
(* begins writing in one step, completes in one, and a cut leaves the copy *)
(* partly synced), the log and its offset (read by the same reads), the    *)
(* job's argv, the port numbers (a forward's local port is free, its       *)
(* own, or another program's), the message an unknown answer is followed  *)
(* by, and claims (Team.tla; a forward's reopen, under one, is not cut by  *)
(* the service's end or restart). Time is a flag per job, `past`:          *)
(* its timeout has passed, at any step after its run asked; the call and   *)
(* the host's wrapper keep that one deadline. A call's own deadline is the *)
(* job's timeout, or for a service start any time; at it, with the         *)
(* connection down, the call answers unknown{dropped}, or the end it read  *)
(* with its fetch unknown (GiveUp). The lock's deadline passes at any      *)
(* step another sync's host side holds the lock. The worktree has paths,   *)
(* which the agent edits at any time (Edit), and the fetch writes back.    *)
(*                                                                         *)
(* Allowed by the design, not checked (F-70's build note, new-1): a later  *)
(* run's sync changes files under a job or service still running.          *)
(*                                                                         *)
(* Fairness: the framework's and the host's steps happen while they stay   *)
(* possible, and time passes. The connection's return, drops, the agents'  *)
(* calls and edits, a job's own exit, a wrapper killed, an owner's end,    *)
(* restarts of the framework, a forward's drop and another program taking  *)
(* its port happen or not. A forward's ssh binds or fails while it can.    *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Copy_<value>.cfg that TLC must fail.                        *)
(*                                                                         *)
(* Defense in depth, with no Break: SyncBegins' check that no command of   *)
(* the run is in flight, behind the row: a run in "asked" has sent         *)
(* nothing. EndSent's check that the socket is live, behind EndConfirmed,  *)
(* which takes a dead one first: a second kill would reach nothing of      *)
(* ours, as the kill is by the service's own pid and start time.           *)
(*                                                                         *)
(* Recoveries' claim of a forward's loss is Claim.tla's (RF), on the state *)
(* Key(s): its row, the call that holds it, the check that it is current,  *)
(* a restart that cuts it, and OneReopenPerState (Claim's                  *)
(* OneActPerState). Defense in depth, with no Break: the claim's row, the  *)
(* table's one claim per state, behind the forward's row: a loss is        *)
(* claimed only while the row says open, which after a reopen it says only *)
(* once the open count has moved, so the state is new. A reopen that      *)
(* failed and is taken as a new loss (RetryFailed) is refused by the       *)
(* claim's row on its state, and then waits for no one: ForwardReopened    *)
(* finds it.                                                               *)
(*                                                                         *)
(* The copy as a checkout (F-329): the worktree's head is a commit number  *)
(* the agent moves (Commit); a sync reads it, pushes it, resets the copy   *)
(* to it, then sends the files, three commands each of whose host sides    *)
(* takes the lock, does its step (GitDoes) or is refused by an old git     *)
(* (GitRefuses), and exits. A cut push or reset is left for the next sync, *)
(* which does both again. A run starts only on a copy whose head is its    *)
(* sync's commit (StartsOnCheckout). Left abstract: the files of the       *)
(* commit, and a worktree with no commit (the copy's head is then unborn   *)
(* too). Left inside GitDoes (F-662): the push's host side first seeds a   *)
(* copy with no pushed commit by a local fetch from a sibling copy on the  *)
(* host, under this copy's lock, so the push sends less. The seed reads    *)
(* only git's whole objects and adds objects the copy may lack; a cut or   *)
(* failed seed is a cut or plain push, and the reset still checks the      *)
(* head it set, so no state or step changes.                               *)
(*                                                                         *)
(* The sync's bound (F-711): Held.ready reads once, under the turn,       *)
(* whether the group has a completed sync on its host (Copies.first?), and *)
(* gives every sync of the run the first bound or the usual one. It is     *)
(* one value per sync, set before its `until` and kept by all its host     *)
(* sides, and time here is flags that pass at any step, so a longer bound  *)
(* is the same steps: no state or step changes, and LockSettled holds as   *)
(* it is.                                                                  *)
(*                                                                         *)
(* The index (F-343) goes with the head as one value, <<c, s>>: the agent  *)
(* stages (Stage) or commits (Commit, which makes the index the new head's *)
(* tree); a sync reads both at its start, its one push carries the index's *)
(* commit beside the head's, and its one reset sets both. The reset is one *)
(* step: on the host its commands run under the lock and the sync checks   *)
(* the head and the tree it printed, so a cut one leaves the copy refused  *)
(* or stale for the next sync, never started on (IndexFromHead).           *)
(*                                                                         *)
(* The Hosts box's contract (F-163): a run only on a synced copy           *)
(* (StartsOnSyncedCopy), one sync writing at a time, an answer only what   *)
(* the host holds (AnswerIsReal), fetches only named paths after the end   *)
(* with no edit lost, one process per service and none once ended, a       *)
(* forward only to the current service, every call answered and a job      *)
(* ended at its timeout. Assumed of the Scheduler: a start never lands     *)
(* after its deadline (NeverLands), which Schedule.tla's fence makes hold  *)
(* (NoRunUnleased). Boxes.tla needs nothing more of Hosts. No gap.         *)
(*                                                                         *)
(* The turn's holder (F-652): a run's call is the process that took the    *)
(* copy's turn, and it may end by itself at any step while the framework   *)
(* lives (CallerEnds, up to MaxCallerEnds times), as when its client is    *)
(* stopped. Its local command ends with it (Shell.Reaper); what it sent to *)
(* the host stays there. Copies watches that process, so its turn settles  *)
(* as after a restart, for that run alone (SettleUnasked): free at once if *)
(* nothing of the sync is on the host, or once the sync's host side can no *)
(* longer take the lock (its `until`); a start being sent stays for its    *)
(* row's settle by a read of the host (SettleStarting). Copies' "taken"    *)
(* (the turn taken, nothing sent yet) is "synced" here: in both, nothing   *)
(* of the run is under way on the host.                                    *)
(*                                                                         *)
(* The turn marked starting (F-746): Copies keeps a turn that reads        *)
(* starting at its holder's end, for the job row's settle from the host.   *)
(* So it marks the turn starting only in the step that writes the row      *)
(* starting (StartSent), never while the row still reads synced: a row     *)
(* that ends there is refused and owes no settle, and nothing would give   *)
(* its turn back (Break_Copy_StartingBeforeRow).                           *)
(*                                                                         *)
(* A turn kept from before (F-760): a store written before F-746 may hold  *)
(* a turn marked starting whose row settled owing nothing (Kept). At their *)
(* start, once their rows are settled, Jobs and Services give back such a  *)
(* turn of their own rows (GiveBackKept). A turn whose row is live or      *)
(* owed, or a cut sync's, is left (Break_Copy_GiveBackLive).               *)
(*                                                                         *)
(* A host side's own exit (F-1000): a sync step whose answer carries its   *)
(* host side's own status, a git step's or the lock's give-up, says that   *)
(* side has exited, so the turn goes back at once (sideExit, LockSettled). *)
(* A drop's ssh status (255) says nothing of the side, nor does a status   *)
(* that never came: the turn waits for until (Break_Copy_ExitOn255).       *)
(*                                                                         *)
(* No time left (F-1012): LockSettled reads until as the time after which  *)
(* no host side can take the lock. That holds only when each is sent       *)
(* before until less the lock wait. So a command with no time left in the  *)
(* sync's bound is not sent (Begins, Done). The earlier sides answered 0,  *)
(* so none is on the host, and the turn goes back at once                  *)
(* (Break_Copy_SendAtBound). Assumed: the push's own upkeep of the copy's  *)
(* .git runs inside the push. A detached one inherits the lock's file and  *)
(* keeps the lock after the push's 0.                                      *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Jobs,           \* job names, each asked once
    Svcs,           \* service names
    Paths,          \* the worktree's paths
    Fetched,        \* the paths each job's run names in fetch:
    Codes,          \* the exit codes a job may end with, as strings
    MaxDrops,       \* drops of the ssh connection
    MaxRestarts,    \* restarts of the framework
    MaxEdits,       \* the agent's edits of the worktree
    MaxLost,        \* job wrappers killed on the host before they write the exit file
    MaxSvcRestarts, \* service_restart calls
    Fwds,           \* the services started with forward:, whose port is forwarded
    MaxFwdDrops,    \* drops of a forward's own ssh
    MaxFwdFails,    \* a forward's ssh that fails to connect while the connection is up
    MaxTaken,       \* another program taking a forward's local port
    JFwds,          \* the jobs whose run names forwards (F-330)
    MaxCommits,     \* the agent's commits in the worktree, which move its head (F-329)
    MaxStages,      \* the agent's staged changes over the head, which move its index (F-343)
    GitOld,         \* the host's git fails every step of the checkout (missing or too old)
    MaxCallerEnds,  \* ends of a run's call by its own process, the framework alive (F-652)
    Break          \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "SkipSync",             \* a run whose copy is whole from an earlier sync starts without its own
    "StartOnCut",           \* a sync that a drop cut is taken as complete
    "NoTurn",               \* a run syncs while another run's sync or start is under way
    "TurnInMemory",         \* the copy's turn is held in memory, so a restart frees it
    "SettleEarly",          \* a cut start is settled before its deadline, while it may still land
    "DropAsExit",           \* a dropped connection's ssh status (255) is answered as the job's exit
    "SocketAsExit",         \* a dead socket is read as exit 0, without the exit file
    "ReadFileFirst",        \* the exit file is read before the socket, in two reads
    "EndAtDeadline",        \* the timeout is taken as the job's end, before the host ended it
    "FetchAll",             \* the fetch copies the whole copy back, not the named paths
    "TimeoutFromFramework", \* the framework ends a job at its timeout over ssh, not the host's wrapper
    "ReadInCall",           \* a job is read only while its call waits, so a restart leaves it unread
    "NoGiveUp",             \* a call has no deadline of its own while the connection is down
    "EndOnce",              \* a service's end is marked ended when sent, without reading the host
    "EndInMemory",          \* the end of an owner's service is held in memory, so a restart loses it
    "StartBeforeEnd",       \* a restart starts the new process without the old one's end confirmed
    "FetchBlind",           \* the fetch writes a named path without checking the record
    "RecordAfterSync",      \* the record is taken once the sync completes, not before it sends
    "NoHostLock",           \* the host's side of a sync writes without the copy's lock
    "NoGroupEnd",           \* the wrapper reaps the command and leaves the rest of its group
    "CutBeforeDeadline",    \* a cut sync gives the turn back while its host side may still lock
    "ForwardEarly",         \* the forward starts before its service's start is settled
    "ServiceEndFirst",      \* the service's end is sent before its forward is read dead
    "OpenByPort",           \* a forward is taken as open when its local port listens
    "FailKeepsService",     \* a forward that fails at the start refuses the start, the service left held
    "ActWithoutCheck",      \* a reopen acts on its claim without reading that the service still runs
    "RetryFailed",          \* a reopen that failed is taken as a new loss, not sent to a person
    "ReopenInMemory",       \* a reopen is held in memory: the row still says open while it runs
    "NoReopen",             \* Recoveries does not reopen a dropped forward
    "NoCheckout",           \* the sync sends the files only, so the copy is no git checkout
    "GitWithoutLock",       \* the push and the reset run on the host without the copy's lock
    "GitFallback",          \* a push or reset the host's git refused goes on to the files
    "TrustHead",            \* a sync skips push and reset when the row says the copy has the head
    "IndexFromHead",        \* the reset sets the copy's index to the head's tree, not the worktree's index
    "StartBeforeForward",   \* a job's start is sent before its forward connection is up
    "FailRunsAnyway",       \* a job whose forward failed runs without it
    "ForwardUntilCall",     \* a job's forward ends only when its call reads the job's end
    "HolderUnwatched",      \* the end of the turn holder's process leaves the turn as it is
    "StartingBeforeRow",    \* the turn reads starting while the job's row still reads synced
    "GiveBackLive",         \* a start gives back a turn whose holder's row is live or owed
    "ExitOn255",            \* ssh's 255 of a cut sync step is read as its host side's own exit
    "SendAtBound"           \* a command is sent with no time left, so its side may lock past `until`
}

ASSUME Break \in Breaks
ASSUME Jobs \cap Svcs = {} /\ Fetched \subseteq Paths /\ Fwds \subseteq Svcs /\ JFwds \subseteq Jobs
ASSUME "none" \notin Codes /\ "timeout" \notin Codes
ASSUME /\ MaxDrops \in Nat /\ MaxRestarts \in Nat /\ MaxEdits \in Nat /\ MaxLost \in Nat
       /\ MaxSvcRestarts \in Nat /\ MaxFwdDrops \in Nat /\ MaxFwdFails \in Nat /\ MaxTaken \in Nat
       /\ MaxCommits \in Nat /\ MaxStages \in Nat /\ GitOld \in BOOLEAN /\ MaxCallerEnds \in Nat

None == "none"
Runs == Jobs \cup Svcs

\* The row's states. Final: a job's end, read from the host.
Rows == {"idle", "asked", "syncing", "synced", "starting", "running", "exited", "timedout",
         "lost", "refused", "ending", "restarting", "ended"}
Final == {"exited", "timedout", "lost"}
\* What a job's exit file on the host holds.
FileVals == Codes \cup {None, "timeout"}
\* A code an answer may carry: "0" is what SocketAsExit makes up, "255" ssh's own status.
CodeVals == Codes \cup {None, "0", "255"}
\* run's answers, as "Hosts" lists them: ok, unknown{timeout}, unknown{dropped},
\* unknown{no_exit}, refused{sync}; "restart" is the MCP bridge's error, and
\* "started" a service's start. A fetch is none, done, conflict or unknown.
Kinds == {None, "ok", "timeout", "no_exit", "refused", "dropped", "restart", "started"}
Answers == [k : Kinds, code : CodeVals, fetch : {None, "done", "conflict", "unknown"}]
Say(k) == [k |-> k, code |-> None, fetch |-> None]
\* A forward as its service's row says: none yet for this start, starting,
\* open (and its local port reported), reopening under Recoveries' claim, or
\* failed, a reopen that failed, waiting for a person.
FwdRows == {None, "starting", "open", "reopening", "failed"}
\* No forward command under way: a service's first start is gen 1.
NoCmd == 0
\* A copy with no .git, or no head read yet.
NoHead == <<-1, -1>>
\* What a sync reads of the worktree and sets in the copy, as one value: the
\* head commit and the index, <<c, s>>, s = 0 the head's tree, s > 0 an index
\* with s staged changes over it (F-343).
Heads == {NoHead} \cup ((0..MaxCommits) \X (0..MaxStages))
\* A sync's three commands, each on the host under the copy's lock: the push
\* of the head's objects (with the copy's git init), the reset of HEAD and the
\* index to that commit, and the rsync of the files.
Steps == {None, "push", "reset", "rsync"}

VARIABLES
    \* The workstation, durable
    row,        \* [Runs -> Rows]
    rcode,      \* [Runs -> CodeVals]: the exit code the row read
    turn,       \* the run holding the copy's turn, or None
    owner,      \* [Svcs -> {None, "agent", "parent"}]
    keep,       \* [Svcs -> BOOLEAN]
    alive,      \* the services' owner agent has not ended
    \* The framework's memory
    call,       \* [Runs -> {None, "waiting", "fetching"}]
    cmd,        \* [Runs -> {None, "busy", "cut"}]: the run's ssh command
    rd,         \* [Runs -> {None, "dead", "nofile"} \cup Codes \cup {"timeout"}]: a read under way
    fetchLeft,  \* [Runs -> SUBSET Paths]
    skipped,    \* [Jobs -> SUBSET Paths]: the fetch's conflicts so far
    stale,      \* [Jobs -> SUBSET Paths]: paths whose worktree file is no longer what the
                \* record of j's sync says (its size, time and hash); no fetch reads it after
                \* its call ended
    \* The connection and the framework
    up,         \* the ssh connection to the host is up
    fw,         \* "up" or "down"
    \* The host
    inflight,   \* [Runs -> {None, "start", "end"}]: a command sent that may still land
    held,       \* [Runs -> 0..2]: the run's processes dtach holds (a job's is its wrapper)
    grp,        \* [Jobs -> BOOLEAN]: the job's process group has a process left
    hs,         \* [Runs -> {None, "waiting", "writing", "wrote"}]: the host's side of the
                \* run's current command of its sync ("wrote": a git step done, lock held)
    lock,       \* the run whose sync's host side holds the copy's lock, or None
    file,       \* [Runs -> FileVals]: a job's exit file
    past,       \* [Runs -> BOOLEAN]: a job's timeout has passed
    whole,      \* the copy's last sync completed and none wrote it since
    \* Counters
    drops, restarts, edits, lost, svcRestarts,
    \* Ghosts, for the properties; the framework never reads them
    answer,     \* [Runs -> Answers]: the call's last answer
    fresh,      \* [Runs -> BOOLEAN]
    cover,      \* [Runs -> SUBSET Runs]: the runs that had asked when r's sync began
    badStart,   \* runs that started on a copy not whole or not fresh for them
    fetched,    \* the fetch's writes: [r, p, ended]
    since,      \* [Jobs -> SUBSET Paths]: paths the agent edited after j's sync began
    clobbered,  \* paths a fetch wrote over such an edit
    \* A service's forward. The service's row, durable:
    gen,        \* [Svcs -> Nat]: the row's count of its starts, its pid and start time
    frow,       \* [Svcs -> FwdRows]: the forward of the current start, as the row says
    opens,      \* [Svcs -> Nat]: the forward's opens for the current start
    \* The framework's memory:
    fcmd,       \* [Svcs -> Nat]: a local dtach -n of the forward under way, and the
                \* start (the row's gen) it was sent for, or NoCmd
    \* Recoveries' claims, as Claim.tla's variables (RF); a state is Key(s):
    fclaims,    \* its table: the claims, [by, t (the service), s (the state), act, n]
    facting,    \* its memory: the claims it has not acted on or let go
    fdone,      \* its table: the claims acted on or let go
    \* The workstation:
    fproc,      \* [Svcs -> {None, "pending", "bound"}]: the forward's ssh, held by dtach;
                \* "pending" until it listens on its local port
    port,       \* [Svcs -> {"free", "fwd", "other"}]: who listens on the forward's local port
    fdrops, ffails, taken,
    \* Ghosts:
    fto,        \* [Svcs -> Nat]: the start the held forward was started for
    reopened,   \* the states <<s, Key(s)>> a reopen acted on
    twice,      \* a reopen acted on a state a reopen acted on before
    fcut,       \* the states whose claim a restart cut off before a reopen
    badReport,  \* services whose row reported a forward open while its ssh did not hold the port
    \* The copy as a git checkout (F-329). The worktree:
    whead,      \* its head commit and index, <<c, s>> in Heads
    \* The framework's memory:
    scommit,    \* [Runs -> Heads]: the head and index the run's sync read before it pushed
    ph,         \* [Runs -> Steps]: the step of the run's sync whose command is under way
    \* The workstation, durable, only under TrustHead:
    known,      \* the head the copies table says the copy has
    \* The host:
    cobjs,      \* the heads and indexes whose commits the copy's own .git holds
    chead,      \* the copy's HEAD and index, one value, or NoHead: the copy is no checkout
    \* Ghost:
    badHead,    \* runs that started on a copy whose head is not their sync's commit
    \* A job's forwards (F-330): the job's own ssh with its -R forwards, on the
    \* workstation, whose remote side ends once the job is gone from the host.
    jf,         \* [Jobs -> {"none", "opening", "up", "failed", "ended"}]
    \* Ghost:
    bare,       \* jobs whose start was sent while their forward connection was not up
    \* The turn's holder (F-652). Counter:
    callerEnds, \* the calls that ended by their own process's end
    \* Only under HolderUnwatched, what Copies does not see: the runs whose call
    \* ended so, with no restart since to settle their turn.
    callerGone,
    \* Only under StartingBeforeRow: the runs whose turn Copies marked starting
    \* while their row still read synced (durable, as the turn's row is).
    early,
    \* From a start of the framework until its parts gave back the turns they
    \* keep for rows that owe nothing (F-760).
    boot,
    \* F-1000: the runs whose sync's host side exited by its own status, read
    \* from the step's answer. A status that never came sets nothing.
    sideExit

jfvars == <<jf, bare>>

hvars == <<callerEnds, callerGone, early, boot, sideExit>>

fclaimVars == <<fclaims, facting, fdone, reopened, twice, fcut>>

fvars == <<gen, frow, opens, fcmd, fclaimVars, fproc, port, fdrops, ffails, taken, fto,
           badReport, jfvars>>

gvars == <<whead, scommit, ph, known, cobjs, chead, badHead>>

vars == <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale, up, fw,
          inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
          svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered, fvars, gvars,
          hvars>>

TypeOK ==
    /\ row \in [Runs -> Rows]
    /\ rcode \in [Runs -> CodeVals]
    /\ turn \in Runs \cup {None}
    /\ owner \in [Svcs -> {None, "agent", "parent"}]
    /\ keep \in [Svcs -> BOOLEAN]
    /\ alive \in BOOLEAN
    /\ call \in [Runs -> {None, "waiting", "fetching"}]
    /\ cmd \in [Runs -> {None, "busy", "cut"}]
    /\ rd \in [Runs -> {None, "dead", "nofile", "timeout"} \cup Codes]
    /\ fetchLeft \in [Runs -> SUBSET Paths]
    /\ skipped \in [Jobs -> SUBSET Paths]
    /\ stale \in [Jobs -> SUBSET Paths]
    /\ up \in BOOLEAN /\ fw \in {"up", "down"}
    /\ inflight \in [Runs -> {None, "start", "end"}]
    /\ held \in [Runs -> 0..2]
    /\ grp \in [Jobs -> BOOLEAN]
    /\ hs \in [Runs -> {None, "waiting", "writing", "wrote"}]
    /\ lock \in Runs \cup {None}
    /\ file \in [Runs -> FileVals]
    /\ past \in [Runs -> BOOLEAN]
    /\ whole \in BOOLEAN
    /\ answer \in [Runs -> Answers]
    /\ fresh \in [Runs -> BOOLEAN]
    /\ cover \in [Runs -> SUBSET Runs]
    /\ since \in [Jobs -> SUBSET Paths]
    /\ gen \in [Svcs -> Nat] /\ frow \in [Svcs -> FwdRows] /\ opens \in [Svcs -> Nat]
    /\ fcmd \in [Svcs -> Nat]
    /\ fclaims \subseteq [by : {"recoveries"}, t : Svcs, s : Nat \X Nat, act : {"reopen"},
                          n : {1}]
    /\ facting \subseteq fclaims /\ fdone \subseteq fclaims /\ facting \cap fdone = {}
    /\ \A c, d \in facting : c.t = d.t => c = d
    /\ fproc \in [Svcs -> {None, "pending", "bound"}]
    /\ port \in [Svcs -> {"free", "fwd", "other"}]
    /\ fto \in [Svcs -> Nat] /\ reopened \subseteq Svcs \X (Nat \X Nat)
    /\ twice \in BOOLEAN /\ fcut \subseteq Svcs \X (Nat \X Nat) /\ badReport \subseteq Svcs
    /\ whead \in Heads \ {NoHead} /\ scommit \in [Runs -> Heads] /\ ph \in [Runs -> Steps]
    /\ known \in Heads /\ cobjs \subseteq Heads /\ chead \in Heads
    /\ badHead \subseteq Runs
    /\ jf \in [Jobs -> {"none", "opening", "up", "failed", "ended"}] /\ bare \subseteq Jobs
    /\ callerEnds \in Nat /\ callerGone \subseteq Runs /\ early \subseteq Runs
    /\ sideExit \subseteq Runs
    /\ boot \in BOOLEAN

Init ==
    /\ row = [r \in Runs |-> "idle"]
    /\ rcode = [r \in Runs |-> None]
    /\ turn = None
    /\ owner = [s \in Svcs |-> None]
    /\ keep = [s \in Svcs |-> FALSE]
    /\ alive = TRUE
    /\ call = [r \in Runs |-> None]
    /\ cmd = [r \in Runs |-> None]
    /\ rd = [r \in Runs |-> None]
    /\ fetchLeft = [r \in Runs |-> {}]
    /\ skipped = [j \in Jobs |-> {}]
    /\ stale = [j \in Jobs |-> {}]
    /\ up = TRUE /\ fw = "up"
    /\ inflight = [r \in Runs |-> None]
    /\ held = [r \in Runs |-> 0]
    /\ grp = [j \in Jobs |-> FALSE]
    /\ hs = [r \in Runs |-> None]
    /\ lock = None
    /\ file = [r \in Runs |-> None]
    /\ past = [r \in Runs |-> FALSE]
    /\ whole = FALSE
    /\ drops = 0 /\ restarts = 0 /\ edits = 0 /\ lost = 0 /\ svcRestarts = 0
    /\ answer = [r \in Runs |-> Say(None)]
    /\ fresh = [r \in Runs |-> FALSE]
    /\ cover = [r \in Runs |-> {}]
    /\ badStart = {} /\ fetched = {}
    /\ since = [j \in Jobs |-> {}]
    /\ clobbered = {}
    /\ gen = [s \in Svcs |-> 0] /\ frow = [s \in Svcs |-> None] /\ opens = [s \in Svcs |-> 0]
    /\ fcmd = [s \in Svcs |-> NoCmd]
    /\ fclaims = {} /\ facting = {} /\ fdone = {} /\ fcut = {}
    /\ fproc = [s \in Svcs |-> None] /\ port = [s \in Svcs |-> "free"]
    /\ fdrops = 0 /\ ffails = 0 /\ taken = 0
    /\ fto = [s \in Svcs |-> 0] /\ reopened = {}
    /\ twice = FALSE /\ badReport = {}
    /\ whead = <<0, 0>> /\ scommit = [r \in Runs |-> NoHead] /\ ph = [r \in Runs |-> None]
    /\ known = NoHead /\ cobjs = {} /\ chead = NoHead /\ badHead = {}
    /\ jf = [j \in Jobs |-> "none"] /\ bare = {}
    /\ callerEnds = 0 /\ callerGone = {} /\ early = {} /\ boot = FALSE
    /\ sideExit = {}

Link == up /\ fw = "up"

\* A job's start may be sent: it names no forward, or its forward connection
\* is up. Under StartBeforeForward the start does not wait for it; under
\* FailRunsAnyway a forward that failed is run without. (An IF, not a
\* disjunction: TLC tries every disjunct of an action, and a service has no jf.)
ForwardsReady(r) ==
    IF r \notin JFwds THEN TRUE
    ELSE \/ jf[r] = "up"
         \/ Break = "StartBeforeForward"
         \/ Break = "FailRunsAnyway" /\ jf[r] = "failed"

\* The job is gone from the host, or will never come: nothing of it is held
\* or in flight, and its start is not about to be sent. The forward's remote
\* side waits for the job's record longer than the start's deadline, so it
\* never ends before a start that may still land.
JobGone(j) ==
    /\ held[j] = 0 /\ inflight[j] = None
    /\ ~(row[j] = "synced" /\ call[j] = "waiting")

\* The turn goes back once the run's start is settled.
Release(r) == turn' = IF turn = r THEN None ELSE turn

\* A cut sync's host side can no longer take the lock. The framework knows
\* it at once when the step's answer carried the side's own exit (`sideExit`,
\* F-1000), and else by the time: once `until` passed, the side holds the
\* lock, has exited, or its lock deadline has passed. The spec reads `hs` for
\* the time, since time here is flags that pass at any step.
LockSettled(r) == r \in sideExit \/ hs[r] # "waiting" \/ Break = "CutBeforeDeadline"

\* A cut sync gives the turn back now, or once its host side cannot lock (TurnBack).
ReleaseCut(r) == IF LockSettled(r) THEN Release(r) ELSE UNCHANGED turn

\* Under HolderUnwatched, Copies never learns that r's call ended by its own
\* process's end: r's turn row stays as it was, until a restart settles it.
Unwatched(r) == Break = "HolderUnwatched" /\ r \in callerGone

\* Under StartingBeforeRow, Copies reads r's turn as a start being sent, and
\* keeps it for a settle that r's row, never started, does not owe.
KeptStarting(r) == r \in early

\* F-760: whether the store holds turns an older version marked starting
\* before their row did, as StartingBeforeRow does, before the restart that runs
\* this version. A config turns it on with `Kept <- KeptOn`.
Kept == FALSE
KeptOn == TRUE

\* What Copies does with r's turn as r's row settles before its start.
SettleTurn(r) == IF Unwatched(r) \/ KeptStarting(r) THEN UNCHANGED turn ELSE ReleaseCut(r)

\* An answer ends the call.
Answer(r, a) ==
    /\ answer' = [answer EXCEPT ![r] = a]
    /\ call' = [call EXCEPT ![r] = None]

\* The record of a job's named paths: from now on, a change to one is stale.
Record(r) == stale' = IF r \in Jobs THEN [stale EXCEPT ![r] = {}] ELSE stale

\* A service's end is sent once its forward's socket reads dead, with no
\* start of the forward under way.
FwdGone(s) ==
    \/ s \notin Fwds
    \/ fproc[s] = None /\ fcmd[s] = NoCmd
    \/ Break = "ServiceEndFirst"

\* The state a reopen is once per: the service's held process (the row's
\* start) and the forward's open count.
Key(s) == <<gen[s], opens[s]>>

\* Recoveries' claims of a forward's loss, on the state Key(s).
RF == INSTANCE Claim WITH
        Targets <- Svcs, Actors <- {"recoveries"}, MaxState <- 0,
        now <- [s \in Svcs |-> Key(s)], rows <- fclaims, acting <- facting, done <- fdone,
        acted <- reopened, twice <- twice, cut <- fcut,
        Break <- CASE Break = "ActWithoutCheck" -> "Stale"
                   [] Break = "ReopenInMemory" -> "InMemory"
                   [] OTHER -> "none"

\* The claims of s that Recoveries holds in memory: one at most.
Acting(s) == {c \in facting : c.t = s}

----------------------------------------------------------------------------
\* The agent's calls

AskJob(j) ==
    /\ fw = "up" /\ row[j] = "idle"
    /\ row' = [row EXCEPT ![j] = "asked"]
    /\ call' = [call EXCEPT ![j] = "waiting"]
    /\ fresh' = [fresh EXCEPT ![j] = FALSE]
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* service_start, with keep: or without.
AskService(s) ==
    /\ fw = "up" /\ alive /\ row[s] = "idle"
    /\ row' = [row EXCEPT ![s] = "asked"]
    /\ call' = [call EXCEPT ![s] = "waiting"]
    /\ fresh' = [fresh EXCEPT ![s] = FALSE]
    /\ owner' = [owner EXCEPT ![s] = "agent"]
    /\ \E k \in BOOLEAN : keep' = [keep EXCEPT ![s] = k]
    /\ UNCHANGED <<rcode, turn, alive, cmd, rd, fetchLeft, skipped, stale, up, fw, inflight, held,
                   grp, hs, lock, file, past, whole, drops, restarts, edits, lost, svcRestarts,
                   answer, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* service_restart by its owner: the row says restarting before the end is sent.
AskRestart(s) ==
    /\ fw = "up" /\ alive /\ owner[s] = "agent" /\ row[s] = "running" /\ call[s] = None
    /\ svcRestarts < MaxSvcRestarts
    /\ row' = [row EXCEPT ![s] = IF Break = "StartBeforeEnd" THEN "asked" ELSE "restarting"]
    /\ call' = [call EXCEPT ![s] = "waiting"]
    /\ fresh' = [fresh EXCEPT ![s] = FALSE]
    /\ svcRestarts' = svcRestarts + 1
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   answer, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The agent, or a subagent, edits a path of the worktree: the file no longer
\* matches any job's record of it.
Edit(p) ==
    /\ edits < MaxEdits
    /\ edits' = edits + 1
    /\ stale' = [j \in Jobs |-> stale[j] \cup {p}]
    /\ since' = [j \in Jobs |-> since[j] \cup {p}]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

----------------------------------------------------------------------------
\* The sync and the start

\* Whether a sync's next command is sent. Under SendAtBound, one with no time left
\* is, and the framework takes its side as gone while it still waits for the lock.
Sends(late) == ~late \/ Break = "SendAtBound"

\* The run takes the turn (written before rsync starts), records its named
\* paths, reads the worktree's head, and sends the push of that commit, whose
\* host side first waits for the copy's lock. Every sync pushes and resets,
\* whatever an earlier sync left: under TrustHead, a sync whose row says the
\* copy has the head goes to the files at once.
\* When `late`, the sync has no time left for the command (F-1012): slow reads of
\* the worktree or earlier commands took its whole bound.
Begins(r, late) ==
    /\ Link /\ row[r] = "asked" /\ call[r] = "waiting" /\ cmd[r] = None
    /\ turn = None \/ Break = "NoTurn"
    /\ row' = [row EXCEPT ![r] = "syncing"]
    /\ turn' = r
    /\ cmd' = [cmd EXCEPT ![r] = IF late THEN "cut" ELSE "busy"]
    /\ hs' = [hs EXCEPT ![r] = IF Sends(late) THEN "waiting" ELSE None]
    /\ cover' = [cover EXCEPT ![r] = {q \in Runs : ~fresh[q]}]
    /\ IF Break = "RecordAfterSync" THEN UNCHANGED stale ELSE Record(r)
    /\ since' = IF r \in Jobs THEN [since EXCEPT ![r] = {}] ELSE since
    /\ scommit' = [scommit EXCEPT ![r] = whead]
    /\ ph' = [ph EXCEPT ![r] = IF Break = "NoCheckout" \/ (Break = "TrustHead" /\ known = whead)
                               THEN "rsync" ELSE "push"]
    /\ UNCHANGED <<rcode, owner, keep, alive, call, rd, fetchLeft, skipped, up, fw, inflight, held,
                   grp, lock, file, past, whole, drops, restarts, edits, lost, svcRestarts, answer,
                   fresh, badStart, fetched, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<whead, known, cobjs, chead, badHead>>
    /\ callerGone' = callerGone \ {r}
    /\ early' = early \ {r}
    /\ sideExit' = IF late THEN sideExit \cup {r} ELSE sideExit \ {r}
    /\ UNCHANGED <<callerEnds, boot>>

SyncBegins(r) == \E late \in BOOLEAN : Begins(r, late)

\* Under SkipSync, a copy whole from an earlier sync is taken as in step.
SyncSkipped(r) ==
    /\ Break = "SkipSync"
    /\ Link /\ row[r] = "asked" /\ call[r] = "waiting" /\ cmd[r] = None /\ turn = None /\ whole
    /\ row' = [row EXCEPT ![r] = "synced"]
    /\ turn' = r
    /\ UNCHANGED <<rcode, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The host's side of the sync's current command takes the copy's lock and
\* begins writing: the copy's .git for a push or a reset, its files for the
\* rsync. It may do so after its local side ended, until it notices.
NoLock(r) ==
    \/ Break = "NoHostLock" /\ ph[r] = "rsync"
    \/ Break = "GitWithoutLock" /\ ph[r] \in {"push", "reset"}

HostLocks(r) ==
    /\ hs[r] = "waiting"
    /\ lock = None \/ NoLock(r)
    /\ hs' = [hs EXCEPT ![r] = "writing"]
    /\ lock' = IF NoLock(r) THEN lock ELSE r
    /\ whole' = IF ph[r] = "rsync" THEN FALSE ELSE whole
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, file, past, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The host's git does the step, and its host side still holds the lock: the
\* push brings the commit's objects into the copy's .git (made by git init on
\* the copy's first push), and in the same push the index's commit when the
\* index is not the head's tree (F-343); the reset sets the copy's HEAD to the
\* commit and its index to the index's tree, and leaves its files alone. A
\* reset of a commit the copy lacks fails. Under IndexFromHead the reset leaves
\* the index at the head's tree, as before F-343.
GitDoes(r) ==
    /\ ~GitOld /\ hs[r] = "writing"
    /\ ph[r] = "push" \/ (ph[r] = "reset" /\ scommit[r] \in cobjs)
    /\ hs' = [hs EXCEPT ![r] = "wrote"]
    /\ IF ph[r] = "push"
       THEN /\ cobjs' = cobjs \cup {scommit[r]}
            /\ UNCHANGED chead
       ELSE /\ chead' = IF Break = "IndexFromHead" THEN <<scommit[r][1], 0>> ELSE scommit[r]
            /\ UNCHANGED cobjs
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<whead, scommit, ph, known, badHead, hvars>>

\* The host's git refuses the step (missing, too old, or a reset of a commit
\* the copy lacks) and its host side exits non-zero: the sync is cut, and the
\* run refused (SyncCut). Under GitFallback, the sync goes on to the files.
\* The side's own status comes back with the step's answer while its command
\* is live (F-1000): the framework knows the side has exited (`sideExit`).
\* After a drop it never comes, and the framework knows nothing.
GitRefuses(r) ==
    /\ hs[r] = "writing" /\ ph[r] \in {"push", "reset"}
    /\ GitOld \/ (ph[r] = "reset" /\ scommit[r] \notin cobjs)
    /\ lock' = IF lock = r THEN None ELSE lock
    /\ IF Break = "GitFallback" /\ cmd[r] = "busy"
       THEN /\ hs' = [hs EXCEPT ![r] = "waiting"]
            /\ ph' = [ph EXCEPT ![r] = "rsync"]
            /\ UNCHANGED <<cmd, sideExit>>
       ELSE /\ hs' = [hs EXCEPT ![r] = None]
            /\ cmd' = [cmd EXCEPT ![r] = IF cmd[r] = "busy" THEN "cut" ELSE cmd[r]]
            /\ sideExit' = IF cmd[r] = "busy" THEN sideExit \cup {r} ELSE sideExit
            /\ UNCHANGED ph
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<whead, scommit, known, cobjs, chead, badHead, callerEnds, callerGone, early,
                   boot>>

\* The push or the reset answered 0: its host side exits, freeing the lock,
\* and the next command is sent, whose host side waits for the lock again.
\* The turn, held all along, keeps every other sync out between the two.
\* With no time left (`late`), it is not sent, and the sync is cut.
Done(r, late) ==
    /\ cmd[r] = "busy" /\ hs[r] = "wrote" /\ ph[r] \in {"push", "reset"}
    /\ hs' = [hs EXCEPT ![r] = IF Sends(late) THEN "waiting" ELSE None]
    /\ cmd' = [cmd EXCEPT ![r] = IF late THEN "cut" ELSE "busy"]
    /\ sideExit' = IF late THEN sideExit \cup {r} ELSE sideExit
    /\ lock' = IF lock = r THEN None ELSE lock
    /\ ph' = [ph EXCEPT ![r] = IF ph[r] = "push" THEN "reset" ELSE "rsync"]
    \* Under TrustHead, the row takes the copy as at the head once the reset is sent.
    /\ known' = IF Break = "TrustHead" /\ ph[r] = "push" THEN scommit[r] ELSE known
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<whead, scommit, cobjs, chead, badHead, callerEnds, callerGone, early, boot>>

StepDone(r) == \E late \in BOOLEAN : Done(r, late)

\* The agent commits in the worktree: its head moves, and the index is the new
\* head's tree; its files stay.
Commit ==
    /\ whead[1] < MaxCommits
    /\ whead' = <<whead[1] + 1, 0>>
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts,
                   edits, lost, svcRestarts, answer, fresh, cover, badStart, fetched, since,
                   clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<scommit, ph, known, cobjs, chead, badHead, hvars>>

\* The agent stages a change (F-343): the index moves, the head and files stay.
Stage ==
    /\ whead[2] < MaxStages
    /\ whead' = <<whead[1], whead[2] + 1>>
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts,
                   edits, lost, svcRestarts, answer, fresh, cover, badStart, fetched, since,
                   clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<scommit, ph, known, cobjs, chead, badHead, hvars>>

\* The lock's deadline passes while another sync's host side holds it: the
\* host's side exits non-zero, and the local rsync with it. Its status says
\* the lock was not taken (`caf-copies: lock not taken`), so the framework
\* knows the side has exited.
HostGivesUp(r) ==
    /\ hs[r] = "waiting" /\ lock \notin {None, r} /\ cmd[r] = "busy"
    /\ hs' = [hs EXCEPT ![r] = None]
    /\ cmd' = [cmd EXCEPT ![r] = "cut"]
    /\ sideExit' = sideExit \cup {r}
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, stale, up,
                   fw, inflight, held, grp, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, callerEnds, callerGone, early, boot>>

\* A host side whose local side ended (a drop, a restart, or its own give-up)
\* notices and exits, and the lock goes with it.
HostSideEnds(r) ==
    /\ hs[r] # None /\ cmd[r] # "busy"
    /\ hs' = [hs EXCEPT ![r] = None]
    /\ lock' = IF lock = r THEN None ELSE lock
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* rsync completed: the host's side wrote every file and exits, freeing the lock.
SyncCompletes(r) ==
    /\ row[r] = "syncing" /\ cmd[r] = "busy" /\ hs[r] = "writing" /\ ph[r] = "rsync"
    /\ row' = [row EXCEPT ![r] = "synced"]
    /\ cmd' = [cmd EXCEPT ![r] = None]
    /\ hs' = [hs EXCEPT ![r] = None]
    /\ ph' = [ph EXCEPT ![r] = None]
    /\ lock' = IF lock = r THEN None ELSE lock
    /\ whole' = \A q \in Runs \ {r} : ~(hs[q] = "writing" /\ ph[q] = "rsync")
    /\ fresh' = [q \in Runs |-> fresh[q] \/ q \in cover[r]]
    /\ IF Break = "RecordAfterSync" THEN Record(r) ELSE UNCHANGED stale
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, up, fw, inflight,
                   held, grp, file, past, drops, restarts, edits, lost, svcRestarts, answer, cover,
                   badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<whead, scommit, known, cobjs, chead, badHead, hvars>>

\* rsync exited non-zero: the copy stays partly synced, and nothing ran. The
\* refusal is answered at once; only the turn waits for the host's side.
SyncCut(r) ==
    /\ fw = "up" /\ row[r] = "syncing" /\ cmd[r] = "cut"
    /\ cmd' = [cmd EXCEPT ![r] = None]
    /\ IF Break = "StartOnCut"
       THEN /\ row' = [row EXCEPT ![r] = "synced"]
            /\ UNCHANGED <<turn, call, answer>>
       ELSE /\ row' = [row EXCEPT ![r] = "refused"]
            /\ SettleTurn(r)
            /\ IF call[r] = "waiting" THEN Answer(r, Say("refused"))
                                      ELSE UNCHANGED <<call, answer>>
    /\ UNCHANGED <<rcode, owner, keep, alive, rd, fetchLeft, skipped, stale, up, fw, inflight, held,
                   grp, hs, lock, file, past, whole, drops, restarts, edits, lost, svcRestarts,
                   fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The start's row is written, then `ssh host dtach -n …` is sent. A job
\* that names forwards sends it only while its forward connection is up.
StartSent(r) ==
    /\ Link /\ row[r] = "synced" /\ call[r] = "waiting" /\ cmd[r] = None
    /\ ForwardsReady(r)
    /\ bare' = IF r \in JFwds /\ jf[r] # "up" THEN bare \cup {r} ELSE bare
    /\ UNCHANGED jf
    /\ row' = [row EXCEPT ![r] = "starting"]
    /\ cmd' = [cmd EXCEPT ![r] = "busy"]
    /\ inflight' = [inflight EXCEPT ![r] = "start"]
    /\ IF r \in Fwds
       THEN /\ gen' = [gen EXCEPT ![r] = gen[r] + 1]
            /\ frow' = [frow EXCEPT ![r] = None]
            /\ opens' = [opens EXCEPT ![r] = 0]
       ELSE UNCHANGED <<gen, frow, opens>>
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, stale, up, fw,
                   held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED <<fcmd, fclaimVars, fproc, port, fdrops, ffails, taken, fto,
                   badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* The host runs a command it got: a start holds a process (a job's command
\* in a process group of its own), an end kills one.
Lands(r) ==
    /\ inflight[r] # None
    /\ inflight' = [inflight EXCEPT ![r] = None]
    /\ IF inflight[r] = "start"
       THEN /\ held' = [held EXCEPT ![r] = held[r] + 1]
            /\ grp' = IF r \in Jobs THEN [grp EXCEPT ![r] = TRUE] ELSE grp
            /\ badStart' = IF whole /\ fresh[r] THEN badStart ELSE badStart \cup {r}
            /\ badHead' = IF chead = scommit[r] THEN badHead ELSE badHead \cup {r}
       ELSE /\ held' = [held EXCEPT ![r] = IF held[r] > 0 THEN held[r] - 1 ELSE 0]
            /\ UNCHANGED <<grp, badStart, badHead>>
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, hs, lock, file, past, whole, drops, restarts, edits, lost, svcRestarts,
                   answer, fresh, cover, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<whead, scommit, ph, known, cobjs, chead, hvars>>

\* A command cut before the host ran it, past its deadline, never runs.
NeverLands(r) ==
    /\ inflight[r] # None /\ cmd[r] # "busy"
    /\ inflight' = [inflight EXCEPT ![r] = None]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* dtach -n answered 0 over the connection: the process is held.
StartReplies(r) ==
    /\ fw = "up" /\ row[r] = "starting" /\ cmd[r] = "busy" /\ inflight[r] = None
    /\ row' = [row EXCEPT ![r] = "running"]
    /\ cmd' = [cmd EXCEPT ![r] = None]
    /\ Release(r)
    /\ IF r \in Svcs \ Fwds /\ call[r] = "waiting" THEN Answer(r, Say("started"))
                                            ELSE UNCHANGED <<call, answer>>
    /\ UNCHANGED <<rcode, owner, keep, alive, rd, fetchLeft, skipped, stale, up, fw, inflight, held,
                   grp, hs, lock, file, past, whole, drops, restarts, edits, lost, svcRestarts,
                   fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* A cut command whose deadline passed: the framework may act on its row again.
CutCleared(r) ==
    /\ fw = "up" /\ cmd[r] = "cut" /\ inflight[r] = None
    /\ row[r] # "syncing" /\ call[r] # "fetching"
    /\ cmd' = [cmd EXCEPT ![r] = None]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, stale, up,
                   fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* A start whose reply a drop or a restart cut is settled by reading the host,
\* once its deadline has passed: held, or never started.
SettleStarting(r) ==
    /\ Link /\ row[r] = "starting" /\ cmd[r] = None
    /\ inflight[r] = None \/ Break = "SettleEarly"
    /\ Break = "ReadInCall" => call[r] # None
    /\ LET ran == held[r] > 0 \/ file[r] # None
       IN /\ row' = [row EXCEPT ![r] = IF ran THEN "running" ELSE "refused"]
          /\ IF call[r] = "waiting" /\ ~ran THEN Answer(r, Say("refused"))
             ELSE IF call[r] = "waiting" /\ r \in Svcs \ Fwds THEN Answer(r, Say("started"))
             ELSE UNCHANGED <<call, answer>>
    /\ Release(r)
    /\ UNCHANGED <<rcode, owner, keep, alive, cmd, rd, fetchLeft, skipped, stale, up, fw, inflight,
                   held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* A row before its start whose call ended (a restart, a give-up, or its own
\* process's end) is refused; a sync a restart or that end cut gives the turn
\* back as SyncCut does.
SettleUnasked(r) ==
    /\ fw = "up" /\ call[r] = None /\ cmd[r] = None
    /\ row[r] \in {"asked", "syncing", "synced"}
    /\ row' = [row EXCEPT ![r] = "refused"]
    /\ SettleTurn(r)
    /\ UNCHANGED <<rcode, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* A refused run still holding the turn gives it back once its sync's host
\* side can no longer take the lock.
TurnBack(r) ==
    /\ fw = "up" /\ turn = r /\ row[r] = "refused" /\ hs[r] # "waiting"
    /\ ~Unwatched(r) /\ ~KeptStarting(r)
    /\ Release(r)
    /\ UNCHANGED <<row, rcode, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

----------------------------------------------------------------------------
\* A job on the host

Tick(j) ==
    /\ ~past[j] /\ (row[j] \in {"starting", "running"} \/ held[j] > 0 \/ call[j] # None)
    /\ past' = [past EXCEPT ![j] = TRUE]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, hs, lock, file, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The command exits, leaving a child in its group or not. Its wrapper ends
\* what is left of the group before it reaps the command, writes the code,
\* then exits, and dtach removes the socket. Under NoGroupEnd a child lives on.
JobExits(j, c) ==
    /\ held[j] > 0
    /\ held' = [held EXCEPT ![j] = 0]
    /\ grp' = IF Break = "NoGroupEnd" THEN grp ELSE [grp EXCEPT ![j] = FALSE]
    /\ file' = [file EXCEPT ![j] = c]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, hs, lock, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The wrapper on the host ends the job's group at its timeout and writes "timeout".
HostTimesOut(j) ==
    /\ Break # "TimeoutFromFramework"
    /\ past[j] /\ held[j] > 0
    /\ held' = [held EXCEPT ![j] = 0]
    /\ grp' = [grp EXCEPT ![j] = FALSE]
    /\ file' = [file EXCEPT ![j] = "timeout"]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, hs, lock, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* Under TimeoutFromFramework, the framework sends the end over ssh instead.
FrameworkTimesOut(j) ==
    /\ Break = "TimeoutFromFramework"
    /\ Link /\ past[j] /\ held[j] > 0
    /\ held' = [held EXCEPT ![j] = 0]
    /\ grp' = [grp EXCEPT ![j] = FALSE]
    /\ file' = [file EXCEPT ![j] = "timeout"]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, hs, lock, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The wrapper is killed on the host before it writes the exit file; its
\* group goes with it (assumed: F-72's build note).
WrapperLost(j) ==
    /\ held[j] > 0 /\ lost < MaxLost
    /\ held' = [held EXCEPT ![j] = 0]
    /\ grp' = [grp EXCEPT ![j] = FALSE]
    /\ lost' = lost + 1
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, hs, lock, file, past, whole, drops, restarts, edits,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The row a read of the exit file makes.
Ended(j, v) ==
    /\ row' = [row EXCEPT ![j] = CASE v = "timeout" -> "timedout"
                                   [] v \in {None, "nofile"} -> "lost"
                                   [] OTHER -> "exited"]
    /\ rcode' = [rcode EXCEPT ![j] = IF v \in Codes THEN v ELSE None]

ReadCan(j) ==
    /\ Link /\ j \in Jobs /\ row[j] = "running" /\ cmd[j] = None
    /\ Break = "ReadInCall" => call[j] # None

\* The socket read dead (a live one changes nothing). The file is written
\* before the socket goes, so it is read after.
ReadSocket(j) ==
    /\ ReadCan(j) /\ Break # "ReadFileFirst" /\ rd[j] = None /\ held[j] = 0
    /\ IF Break = "SocketAsExit"
       THEN /\ row' = [row EXCEPT ![j] = "exited"]
            /\ rcode' = [rcode EXCEPT ![j] = "0"]
            /\ UNCHANGED rd
       ELSE /\ rd' = [rd EXCEPT ![j] = "dead"]
            /\ UNCHANGED <<row, rcode>>
    /\ UNCHANGED <<turn, owner, keep, alive, call, cmd, fetchLeft, skipped, stale, up, fw, inflight,
                   held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

ReadFile(j) ==
    /\ ReadCan(j) /\ rd[j] = "dead"
    /\ Ended(j, file[j])
    /\ rd' = [rd EXCEPT ![j] = None]
    /\ UNCHANGED <<turn, owner, keep, alive, call, cmd, fetchLeft, skipped, stale, up, fw, inflight,
                   held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* Under ReadFileFirst: the file first, kept in memory, then the socket.
ReadFileEarly(j) ==
    /\ Break = "ReadFileFirst" /\ ReadCan(j) /\ rd[j] = None
    /\ rd' = [rd EXCEPT ![j] = IF file[j] = None THEN "nofile" ELSE file[j]]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, fetchLeft, skipped, stale, up,
                   fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

ReadSocketLate(j) ==
    /\ Break = "ReadFileFirst" /\ ReadCan(j) /\ rd[j] \notin {None, "dead"}
    /\ IF held[j] = 0 THEN Ended(j, rd[j]) ELSE UNCHANGED <<row, rcode>>
    /\ rd' = [rd EXCEPT ![j] = None]
    /\ UNCHANGED <<turn, owner, keep, alive, call, cmd, fetchLeft, skipped, stale, up, fw, inflight,
                   held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* Under EndAtDeadline, the framework takes the timeout as the job's end.
DeadlineTaken(j) ==
    /\ Break = "EndAtDeadline"
    /\ fw = "up" /\ j \in Jobs /\ row[j] = "running" /\ past[j]
    /\ row' = [row EXCEPT ![j] = "timedout"]
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale, up,
                   fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* What the call answers for a job's end, with the fetch's outcome.
EndAnswer(j, f) ==
    [k |-> CASE row[j] = "exited" -> "ok" [] row[j] = "timedout" -> "timeout"
                [] OTHER -> "no_exit",
     code |-> rcode[j], fetch |-> f]

\* No fetch: the call answers the end it read.
AnswerJob(j) ==
    /\ fw = "up" /\ j \in Jobs /\ call[j] = "waiting" /\ row[j] \in Final
    /\ Fetched = {} \/ row[j] = "lost"
    /\ Answer(j, EndAnswer(j, None))
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* rsync of the named paths, from the copy into the worktree, after the end was read.
FetchBegins(j) ==
    /\ Link /\ j \in Jobs /\ call[j] = "waiting" /\ cmd[j] = None
    /\ row[j] \in {"exited", "timedout"} /\ Fetched # {}
    /\ call' = [call EXCEPT ![j] = "fetching"]
    /\ cmd' = [cmd EXCEPT ![j] = "busy"]
    /\ fetchLeft' = [fetchLeft EXCEPT ![j] = IF Break = "FetchAll" THEN Paths ELSE Fetched]
    /\ skipped' = [skipped EXCEPT ![j] = {}]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, rd, stale, up, fw, inflight, held, grp, hs,
                   lock, file, past, whole, drops, restarts, edits, lost, svcRestarts, answer,
                   fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* One path: written into the worktree (rsync writes it whole, then renames it)
\* if the worktree's file is still what the record says, or else a conflict,
\* and the copy's version stays on the host. A write changes the file under
\* every other job's record.
FetchPath(j, p) ==
    /\ call[j] = "fetching" /\ cmd[j] = "busy" /\ p \in fetchLeft[j]
    /\ fetchLeft' = [fetchLeft EXCEPT ![j] = fetchLeft[j] \ {p}]
    /\ IF p \in stale[j] /\ Break # "FetchBlind"
       THEN /\ skipped' = [skipped EXCEPT ![j] = skipped[j] \cup {p}]
            /\ UNCHANGED <<stale, fetched, clobbered>>
       ELSE /\ fetched' = fetched \cup {[r |-> j, p |-> p, ended |-> held[j] = 0 /\ ~grp[j]]}
            /\ clobbered' = IF p \in since[j] THEN clobbered \cup {p} ELSE clobbered
            /\ stale' = [q \in Jobs |-> IF q = j THEN stale[q] ELSE stale[q] \cup {p}]
            /\ UNCHANGED skipped
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, up, fw, inflight, held, grp,
                   hs, lock, file, past, whole, drops, restarts, edits, lost, svcRestarts, answer,
                   fresh, cover, badStart, since>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

FetchDone(j) ==
    /\ call[j] = "fetching" /\ cmd[j] = "busy" /\ fetchLeft[j] = {}
    /\ Answer(j, EndAnswer(j, IF skipped[j] = {} THEN "done" ELSE "conflict"))
    /\ cmd' = [cmd EXCEPT ![j] = None]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* A drop cut the fetch: the end is answered, and the fetch as unknown.
FetchCut(j) ==
    /\ fw = "up" /\ call[j] = "fetching" /\ cmd[j] = "cut"
    /\ Answer(j, EndAnswer(j, "unknown"))
    /\ cmd' = [cmd EXCEPT ![j] = None]
    /\ fetchLeft' = [fetchLeft EXCEPT ![j] = {}]
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, rd, skipped, stale, up, fw, inflight, held,
                   grp, hs, lock, file, past, whole, drops, restarts, edits, lost, svcRestarts,
                   fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The process of a call that holds the copy's turn ends by itself, the
\* framework alive (F-652), as when its client is stopped: nobody gets its
\* answer. Its local command ends with it (Shell.Reaper); what it sent to the
\* host stays: a host side, or a start in flight. Copies sees the end, and the
\* row settles as after a restart: SettleUnasked, or SettleStarting.
CallerEnds(r) ==
    /\ fw = "up" /\ call[r] = "waiting" /\ row[r] \in {"syncing", "synced", "starting"}
    /\ callerEnds < MaxCallerEnds
    /\ callerEnds' = callerEnds + 1
    /\ call' = [call EXCEPT ![r] = None]
    /\ cmd' = [cmd EXCEPT ![r] = IF cmd[r] = "busy" THEN None ELSE cmd[r]]
    /\ callerGone' = IF Break = "HolderUnwatched" THEN callerGone \cup {r} ELSE callerGone
    /\ UNCHANGED <<early, boot, sideExit>>
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED gvars

\* Under StartingBeforeRow, Copies marks the turn starting once the sync
\* completed, while the job's row still reads synced: steps of the run come
\* between (a database, a fence, forwards) before the row says starting.
MarkEarly(r) ==
    \* An older version marks only before the start that runs this one.
    /\ Break = "StartingBeforeRow" \/ (Kept /\ restarts = 0)
    /\ r \in Jobs
    /\ fw = "up" /\ turn = r /\ row[r] = "synced" /\ call[r] = "waiting" /\ r \notin early
    /\ early' = early \cup {r}
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED <<fvars, gvars, callerEnds, callerGone, boot, sideExit>>

\* The call's deadline with the connection down: unknown{dropped}, or the end
\* already read with its fetch unknown. A job's call waits for its timeout; one
\* that has not started its run may give up at any time.
GiveUp(r) ==
    /\ Break # "NoGiveUp"
    /\ fw = "up" /\ ~up /\ call[r] = "waiting"
    /\ r \in Svcs \/ past[r] \/ row[r] \in {"asked", "syncing", "synced"}
    /\ Answer(r, IF r \in Jobs /\ row[r] \in Final THEN EndAnswer(r, "unknown")
                 ELSE IF Break = "DropAsExit" /\ r \in Jobs
                 THEN [k |-> "ok", code |-> "255", fetch |-> None]
                 ELSE Say("dropped"))
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

----------------------------------------------------------------------------
\* A service's end

\* The agent that owns the services ends (Sessions' row, durable).
OwnerEnds ==
    /\ Svcs # {} /\ alive
    /\ alive' = FALSE
    /\ UNCHANGED <<row, rcode, turn, owner, keep, call, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* Services reads the owner's end: a kept service goes to the owner's parent,
\* and any other is ended. One whose start is under way is taken once settled.
OwnerSeen(s) ==
    /\ fw = "up" /\ ~alive /\ owner[s] = "agent"
    /\ row[s] \in {"running", "restarting", "refused"}
    /\ IF keep[s]
       THEN /\ owner' = [owner EXCEPT ![s] = "parent"]
            /\ UNCHANGED row
       ELSE /\ owner' = [owner EXCEPT ![s] = None]
            /\ row' = [row EXCEPT ![s] = IF row[s] = "refused" THEN "refused" ELSE "ending"]
    /\ UNCHANGED <<rcode, turn, keep, alive, call, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The end over ssh: the service's process, by its pid and start time, read
\* live on the host. Under EndOnce the row is marked ended as it is sent.
EndSent(s) ==
    /\ Link /\ row[s] \in {"ending", "restarting"} /\ cmd[s] = None /\ inflight[s] = None
    /\ held[s] > 0 /\ FwdGone(s)
    /\ cmd' = [cmd EXCEPT ![s] = "busy"]
    /\ inflight' = [inflight EXCEPT ![s] = "end"]
    /\ row' = IF Break = "EndOnce" /\ row[s] = "ending" THEN [row EXCEPT ![s] = "ended"] ELSE row
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, stale, up, fw,
                   held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* After an end, a restart's row is asked again, and goes for the turn.
AfterEnd(s) == row' = [row EXCEPT ![s] = CASE row[s] = "restarting" -> "asked"
                                           [] row[s] = "ending" -> "ended"
                                           [] OTHER -> row[s]]

\* The end's reply: the process is gone and its socket with it.
EndReplies(s) ==
    /\ fw = "up" /\ s \in Svcs /\ cmd[s] = "busy" /\ inflight[s] = None
    /\ row[s] \in {"ending", "restarting", "ended"}
    /\ cmd' = [cmd EXCEPT ![s] = None]
    /\ AfterEnd(s)
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* With no command in flight, a socket read dead confirms the end: after a
\* cut end, after a restart, or when the process was gone already.
EndConfirmed(s) ==
    /\ Link /\ row[s] \in {"ending", "restarting"} /\ cmd[s] = None /\ inflight[s] = None
    /\ held[s] = 0 /\ FwdGone(s)
    /\ AfterEnd(s)
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale, up,
                   fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* A restart call whose service the owner's end ended answers refused.
EndedCallAnswered(s) ==
    /\ fw = "up" /\ s \in Svcs /\ call[s] = "waiting" /\ row[s] = "ended"
    /\ Answer(s, Say("refused"))
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

----------------------------------------------------------------------------
\* A service's forward, on the workstation: ssh -N -L held by dtach

FwdOthers == <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale, up,
               fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
               svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>

\* Once the service's start is settled, the row says starting, then the
\* forward's dtach -n runs on the workstation.
FwdStartSent(s) ==
    /\ fw = "up" /\ s \in Fwds /\ frow[s] = None /\ fcmd[s] = NoCmd /\ fproc[s] = None
    /\ row[s] = "running" \/ (Break = "ForwardEarly" /\ row[s] = "starting")
    /\ frow' = [frow EXCEPT ![s] = "starting"]
    /\ fcmd' = [fcmd EXCEPT ![s] = gen[s]]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, opens, fclaimVars, fproc, port, fdrops, ffails, taken, fto,
                   badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* dtach -n answered: the ssh is held, not yet listening. A restart of the
\* framework before this step ends the local dtach -n, which then never holds.
FwdLands(s) ==
    /\ fcmd[s] # NoCmd
    /\ fcmd' = [fcmd EXCEPT ![s] = NoCmd]
    /\ fproc' = [fproc EXCEPT ![s] = "pending"]
    /\ fto' = [fto EXCEPT ![s] = fcmd[s]]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, frow, opens, fclaimVars, port, fdrops, ffails, taken,
                   badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* The ssh connects and listens on the local port, if it is free.
SshBinds(s) ==
    /\ fproc[s] = "pending" /\ port[s] = "free" /\ up
    /\ fproc' = [fproc EXCEPT ![s] = "bound"]
    /\ port' = [port EXCEPT ![s] = "fwd"]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, frow, opens, fcmd, fclaimVars, fdrops, ffails, taken, fto,
                   badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* With ExitOnForwardFailure the ssh exits when the port is taken, and ssh
\* exits when it cannot connect; dtach's socket goes with it.
SshFails(s) ==
    /\ fproc[s] = "pending"
    /\ port[s] # "free" \/ ~up \/ ffails < MaxFwdFails
    /\ fproc' = [fproc EXCEPT ![s] = None]
    /\ ffails' = IF port[s] = "free" /\ up THEN ffails + 1 ELSE ffails
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, frow, opens, fcmd, fclaimVars, port, fdrops, taken, fto,
                   badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* The forward's own ssh drops, at any time.
FwdDrops(s) ==
    /\ fproc[s] = "bound" /\ fdrops < MaxFwdDrops
    /\ fproc' = [fproc EXCEPT ![s] = None]
    /\ port' = [port EXCEPT ![s] = "free"]
    /\ fdrops' = fdrops + 1
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, frow, opens, fcmd, fclaimVars, ffails, taken, fto, badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* Another program on the workstation takes the local port while it is free.
OtherTakes(s) ==
    /\ s \in Fwds /\ port[s] = "free" /\ taken < MaxTaken
    /\ port' = [port EXCEPT ![s] = "other"]
    /\ taken' = taken + 1
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, frow, opens, fcmd, fclaimVars, fproc, fdrops, ffails, fto,
                   badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* Is the forward open, as the framework reads it: its own ssh listens on the
\* local port (the listener's pid is the forward's). Under OpenByPort, any
\* listener on the port.
FwdReadsOpen(s) ==
    IF Break = "OpenByPort" THEN fproc[s] # None /\ port[s] # "free" ELSE fproc[s] = "bound"

\* The framework reads a forward's start or reopen: open, and the row
\* reports the local port; or its socket dead. A start whose forward failed
\* ends the service, and its call answers refused once it is ended
\* (EndedCallAnswered). A reopen that failed waits for a person.
FwdSettles(s) ==
    /\ fw = "up" /\ s \in Fwds /\ row[s] = "running"
    /\ frow[s] \in {"starting", "reopening"} /\ fcmd[s] = NoCmd /\ Acting(s) = {}
    /\ FwdReadsOpen(s) \/ fproc[s] = None
    /\ IF FwdReadsOpen(s)
       THEN /\ frow' = [frow EXCEPT ![s] = "open"]
            /\ opens' = [opens EXCEPT ![s] = opens[s] + 1]
            /\ badReport' = IF port[s] = "fwd" /\ fproc[s] = "bound" THEN badReport
                            ELSE badReport \cup {s}
            /\ IF frow[s] = "starting" /\ call[s] = "waiting" THEN Answer(s, Say("started"))
                                                              ELSE UNCHANGED <<call, answer>>
            /\ UNCHANGED row
       ELSE /\ UNCHANGED <<opens, badReport>>
            /\ IF frow[s] = "reopening"
               THEN /\ frow' = [frow EXCEPT ![s] = IF Break = "RetryFailed" THEN "open"
                                                                       ELSE "failed"]
                    /\ UNCHANGED <<row, call, answer>>
               ELSE IF Break = "FailKeepsService"
               THEN /\ row' = [row EXCEPT ![s] = "refused"]
                    /\ frow' = [frow EXCEPT ![s] = None]
                    /\ IF call[s] = "waiting" THEN Answer(s, Say("refused"))
                                              ELSE UNCHANGED <<call, answer>>
               ELSE /\ row' = [row EXCEPT ![s] = "ending"]
                    /\ UNCHANGED <<frow, call, answer>>
    /\ UNCHANGED <<rcode, turn, owner, keep, alive, cmd, rd, fetchLeft, skipped, stale, up, fw,
                   inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED <<jfvars, gen, fcmd, fclaimVars, fproc, port, fdrops, ffails, taken, fto>>
    /\ UNCHANGED <<gvars, hvars>>

\* A forward whose socket reads dead while its service runs and its row says
\* open is a loss. Recoveries claims it: the row says reopening, durable,
\* before it acts. Under ReopenInMemory only Recoveries' memory says so.
FwdLost(s) == s \in Fwds /\ row[s] = "running" /\ frow[s] = "open" /\ fproc[s] = None

FwdLossClaimed(s) ==
    /\ Break # "NoReopen"
    /\ fw = "up" /\ FwdLost(s) /\ fcmd[s] = NoCmd /\ Acting(s) = {}
    /\ RF!Take("recoveries", s, "reopen")
    /\ frow' = IF Break = "ReopenInMemory" THEN frow ELSE [frow EXCEPT ![s] = "reopening"]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, opens, fcmd, fproc, port, fdrops, ffails, taken, fto,
                   badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* The claim is still current: the row runs the start it was claimed for,
\* with the same open count (RF!Current). Under ActWithoutCheck, only that
\* the row runs: a claim made before a restart of the service then acts on
\* the new start.
ClaimCurrent(c) == row[c.t] = "running" /\ RF!Current(c)

\* The act, under its claim, reads the claim still current and runs dtach -n
\* for the start the claim names.
FwdReopens(s) ==
    /\ fw = "up"
    /\ \E c \in Acting(s) : /\ ClaimCurrent(c) /\ RF!Act(c)
                            /\ fcmd' = [fcmd EXCEPT ![s] = c.s[1]]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, frow, opens, fproc, port, fdrops, ffails, taken, fto, badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* The act reads the claim no longer current (the service ended or
\* restarted): it does nothing, and lets the claim go. The row's next start
\* clears the reopening (StartSent).
FwdReopenMoot(s) ==
    /\ fw = "up"
    /\ \E c \in Acting(s) : ~ClaimCurrent(c) /\ RF!LetGo(c)
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, frow, opens, fcmd, fproc, port, fdrops, ffails, taken, fto, badReport>>
    /\ UNCHANGED <<gvars, hvars>>

\* The service's end, or its restart, ends its forward first: by the
\* forward's pid and start time, on the workstation.
FwdEnd(s) ==
    /\ fw = "up" /\ s \in Fwds /\ row[s] \in {"ending", "restarting"}
    /\ fproc[s] # None /\ fcmd[s] = NoCmd
    /\ fproc' = [fproc EXCEPT ![s] = None]
    /\ port' = [port EXCEPT ![s] = IF port[s] = "fwd" THEN "free" ELSE port[s]]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<jfvars, gen, frow, opens, fcmd, fclaimVars, fdrops, ffails, taken, fto,
                   badReport>>
    /\ UNCHANGED <<gvars, hvars>>

----------------------------------------------------------------------------
\* A job's forwards (F-330): the job's own ssh, with an -R per forward

JfRest == <<gen, frow, opens, fcmd, fclaimVars, fproc, port, ffails, taken, fto, badReport>>

\* Once the copy is synced (its push, reset and files), the run checks that
\* each local socket listens and opens the job's own ssh, with
\* ExitOnForwardFailure.
JfOpens(j) ==
    /\ Link /\ j \in JFwds /\ row[j] = "synced" /\ call[j] = "waiting" /\ cmd[j] = None
    /\ jf[j] = "none"
    /\ jf' = [jf EXCEPT ![j] = "opening"]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<JfRest, fdrops, bare>>
    /\ UNCHANGED <<gvars, hvars>>

\* Every remote listener is bound, and the remote side sees each socket.
JfUp(j) ==
    /\ jf[j] = "opening" /\ up
    /\ jf' = [jf EXCEPT ![j] = "up"]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<JfRest, fdrops, bare>>
    /\ UNCHANGED <<gvars, hvars>>

\* A local socket that does not listen, a remote bind that fails, or no
\* connection: the forward connection exits before it is up.
JfFails(j) ==
    /\ jf[j] = "opening"
    /\ jf' = [jf EXCEPT ![j] = "failed"]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<JfRest, fdrops, bare>>
    /\ UNCHANGED <<gvars, hvars>>

\* A forward that failed, or one that dropped before the start was sent,
\* refuses the job: nothing ran, and the turn goes back. No retry, and no run
\* without it.
JfRefuses(j) ==
    /\ fw = "up" /\ j \in JFwds /\ row[j] = "synced" /\ call[j] = "waiting" /\ cmd[j] = None
    /\ jf[j] = "ended" \/ (jf[j] = "failed" /\ Break # "FailRunsAnyway")
    /\ row' = [row EXCEPT ![j] = "refused"]
    /\ Release(j)
    /\ Answer(j, Say("refused"))
    /\ UNCHANGED <<rcode, owner, keep, alive, cmd, rd, fetchLeft, skipped, stale, up, fw, inflight,
                   held, grp, hs, lock, file, past, whole, drops, restarts, edits, lost,
                   svcRestarts, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The forward connection drops, at any time: the job, if it runs, runs on
\* without what it reached through it.
JfDrops(j) ==
    /\ jf[j] = "up" /\ fdrops < MaxFwdDrops
    /\ jf' = [jf EXCEPT ![j] = "ended"]
    /\ fdrops' = fdrops + 1
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<JfRest, bare>>
    /\ UNCHANGED <<gvars, hvars>>

\* The forward connection's remote side waits on the host for the job's
\* wrapper to be gone, then removes the remote sockets and exits, and the
\* connection ends with it: with the framework down or its call ended, the
\* same. Under ForwardUntilCall it is ended only by the call, once the call
\* has read the job's end.
JfEnds(j) ==
    /\ jf[j] = "up" /\ JobGone(j)
    /\ Break = "ForwardUntilCall" => call[j] # None /\ row[j] \in Final
    /\ jf' = [jf EXCEPT ![j] = "ended"]
    /\ UNCHANGED FwdOthers
    /\ UNCHANGED <<JfRest, fdrops, bare>>
    /\ UNCHANGED <<gvars, hvars>>

----------------------------------------------------------------------------
\* The connection and the framework

Drop ==
    /\ up /\ drops < MaxDrops
    /\ up' = FALSE
    /\ cmd' = [r \in Runs |-> IF cmd[r] = "busy" THEN "cut" ELSE cmd[r]]
    /\ drops' = drops + 1
    \* Under ExitOn255, ssh's own status 255 of a cut sync step is read as its
    \* host side's exit (F-1000).
    /\ sideExit' = IF Break = "ExitOn255"
                   THEN sideExit \cup {r \in Runs : cmd[r] = "busy" /\ hs[r] # None}
                   ELSE sideExit
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, rd, fetchLeft, skipped, stale, fw,
                   inflight, held, grp, hs, lock, file, past, whole, restarts, edits, lost,
                   svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, callerEnds, callerGone, early, boot>>

Reconnect ==
    /\ fw = "up" /\ ~up
    /\ up' = TRUE
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, hvars>>

\* The framework's node dies: its memory, its calls (each agent's MCP bridge
\* answers its call with an error) and its connection go; the reaper ends the
\* local rsync. Tables, the host (a sync's host side among it) and what is in
\* flight to it stay.
FrameworkDies ==
    /\ fw = "up" /\ restarts < MaxRestarts
    /\ fw' = "down" /\ up' = FALSE
    /\ restarts' = restarts + 1
    /\ cmd' = [r \in Runs |-> None]
    /\ rd' = [r \in Runs |-> None]
    /\ fetchLeft' = [r \in Runs |-> {}]
    /\ skipped' = [j \in Jobs |-> {}]
    /\ call' = [r \in Runs |-> None]
    /\ answer' = [r \in Runs |-> IF call[r] # None THEN Say("restart") ELSE answer[r]]
    /\ turn' = IF Break = "TurnInMemory" THEN None ELSE turn
    /\ row' = IF Break = "EndInMemory"
              THEN [r \in Runs |-> IF row[r] = "ending" THEN "running" ELSE row[r]]
              ELSE row
    /\ fcmd' = [s \in Svcs |-> NoCmd]
    /\ RF!Restart
    /\ UNCHANGED <<rcode, owner, keep, alive, stale, inflight, held, grp, hs, lock, file, past,
                   whole, drops, edits, lost, svcRestarts, fresh, cover, badStart, fetched, since,
                   clobbered>>
    /\ UNCHANGED <<jfvars, gen, frow, opens, fproc, port, fdrops, ffails, taken, fto,
                   badReport>>
    /\ UNCHANGED gvars
    \* Copies' start settles every turn row (HolderUnwatched's included).
    /\ callerGone' = {}
    \* ... but keeps a turn marked starting for its row's settle.
    /\ UNCHANGED <<callerEnds, early, boot, sideExit>>

FrameworkStarts ==
    /\ fw = "down"
    /\ fw' = "up"
    /\ boot' = TRUE
    /\ UNCHANGED <<row, rcode, turn, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED fvars
    /\ UNCHANGED <<gvars, callerEnds, callerGone, early, sideExit>>

\* F-760: once the framework is up again and its rows are settled (Jobs' start
\* writes a row that never started interrupted), Jobs and Services give back
\* the turn Copies keeps as starting when its holder's row is settled and owes
\* nothing. A turn whose row is live or owed, or a cut sync's, is left.
Unsettled(r) == call[r] = None /\ row[r] \in {"asked", "syncing", "synced"}
OwesNothing(r) == row[r] \in Final \cup {"refused", "ended"}
GivesBack(r) ==
    IF Break = "GiveBackLive" THEN TRUE ELSE r \in early /\ OwesNothing(r) /\ LockSettled(r)

GiveBackKept ==
    /\ fw = "up" /\ boot /\ \A r \in Runs : ~Unsettled(r)
    /\ boot' = FALSE
    /\ IF turn # None /\ GivesBack(turn)
       THEN /\ turn' = None
            /\ early' = early \ {turn}
       ELSE UNCHANGED <<turn, early>>
    /\ UNCHANGED <<row, rcode, owner, keep, alive, call, cmd, rd, fetchLeft, skipped, stale,
                   up, fw, inflight, held, grp, hs, lock, file, past, whole, drops, restarts, edits,
                   lost, svcRestarts, answer, fresh, cover, badStart, fetched, since, clobbered>>
    /\ UNCHANGED <<fvars, gvars, callerEnds, callerGone, sideExit>>

----------------------------------------------------------------------------

Next ==
    \/ \E j \in Jobs : AskJob(j)
    \/ \E s \in Svcs : AskService(s) \/ AskRestart(s)
    \/ \E p \in Paths : Edit(p)
    \/ Commit
    \/ Stage
    \/ \E r \in Runs :
        \/ SyncBegins(r) \/ SyncSkipped(r) \/ SyncCompletes(r) \/ SyncCut(r)
        \/ HostLocks(r) \/ HostGivesUp(r) \/ HostSideEnds(r)
        \/ GitDoes(r) \/ GitRefuses(r) \/ StepDone(r)
        \/ StartSent(r) \/ Lands(r) \/ NeverLands(r) \/ StartReplies(r) \/ CutCleared(r)
        \/ SettleStarting(r) \/ SettleUnasked(r) \/ TurnBack(r) \/ GiveUp(r)
        \/ CallerEnds(r) \/ MarkEarly(r)
    \/ GiveBackKept
    \/ \E j \in Jobs :
        \/ Tick(j) \/ HostTimesOut(j) \/ FrameworkTimesOut(j) \/ WrapperLost(j)
        \/ \E c \in Codes : JobExits(j, c)
        \/ ReadSocket(j) \/ ReadFile(j) \/ ReadFileEarly(j) \/ ReadSocketLate(j)
        \/ DeadlineTaken(j)
        \/ AnswerJob(j) \/ FetchBegins(j) \/ FetchDone(j) \/ FetchCut(j)
        \/ \E p \in Paths : FetchPath(j, p)
        \/ JfOpens(j) \/ JfUp(j) \/ JfFails(j) \/ JfRefuses(j) \/ JfDrops(j) \/ JfEnds(j)
    \/ OwnerEnds
    \/ \E s \in Svcs : OwnerSeen(s) \/ EndSent(s) \/ EndReplies(s) \/ EndConfirmed(s)
                     \/ EndedCallAnswered(s)
    \/ \E s \in Svcs :
        \/ FwdStartSent(s) \/ FwdLands(s) \/ SshBinds(s) \/ SshFails(s) \/ FwdDrops(s)
        \/ OtherTakes(s) \/ FwdSettles(s) \/ FwdLossClaimed(s) \/ FwdReopens(s)
        \/ FwdReopenMoot(s) \/ FwdEnd(s)
    \/ Drop \/ Reconnect \/ FrameworkDies \/ FrameworkStarts

Fairness ==
    /\ WF_vars(FrameworkStarts) /\ WF_vars(GiveBackKept)
    /\ \A r \in Runs :
         /\ WF_vars(SyncBegins(r)) /\ WF_vars(SyncSkipped(r)) /\ WF_vars(SyncCompletes(r))
         /\ WF_vars(SyncCut(r)) /\ WF_vars(HostLocks(r)) /\ WF_vars(HostGivesUp(r))
         /\ WF_vars(HostSideEnds(r)) /\ WF_vars(StartSent(r)) /\ WF_vars(Lands(r))
         /\ WF_vars(GitDoes(r)) /\ WF_vars(GitRefuses(r)) /\ WF_vars(StepDone(r))
         /\ WF_vars(NeverLands(r)) /\ WF_vars(StartReplies(r)) /\ WF_vars(CutCleared(r))
         /\ WF_vars(SettleStarting(r)) /\ WF_vars(SettleUnasked(r)) /\ WF_vars(TurnBack(r))
         /\ WF_vars(GiveUp(r))
    /\ \A j \in Jobs :
         /\ WF_vars(Tick(j)) /\ WF_vars(HostTimesOut(j)) /\ WF_vars(FrameworkTimesOut(j))
         /\ WF_vars(ReadSocket(j)) /\ WF_vars(ReadFile(j))
         /\ WF_vars(ReadFileEarly(j)) /\ WF_vars(ReadSocketLate(j)) /\ WF_vars(DeadlineTaken(j))
         /\ WF_vars(AnswerJob(j)) /\ WF_vars(FetchBegins(j)) /\ WF_vars(FetchDone(j))
         /\ WF_vars(FetchCut(j)) /\ \A p \in Paths : WF_vars(FetchPath(j, p))
         /\ WF_vars(JfOpens(j)) /\ WF_vars(JfUp(j)) /\ WF_vars(JfFails(j))
         /\ WF_vars(JfRefuses(j)) /\ WF_vars(JfEnds(j))
    /\ \A s \in Svcs :
         /\ WF_vars(OwnerSeen(s)) /\ WF_vars(EndSent(s)) /\ WF_vars(EndReplies(s))
         /\ WF_vars(EndConfirmed(s)) /\ WF_vars(EndedCallAnswered(s))
         /\ WF_vars(FwdStartSent(s)) /\ WF_vars(FwdLands(s)) /\ WF_vars(SshBinds(s))
         /\ WF_vars(SshFails(s)) /\ WF_vars(FwdSettles(s)) /\ WF_vars(FwdLossClaimed(s))
         /\ WF_vars(FwdReopens(s)) /\ WF_vars(FwdReopenMoot(s)) /\ WF_vars(FwdEnd(s))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
\* Safety

\* A job or service starts only on a copy whose last sync completed after the
\* run asked, and that no sync has written since.
StartsOnSyncedCopy == badStart = {}

\* A job or service starts only on a copy that is a git checkout of the head
\* and index its sync read: HEAD at that commit (F-329), the index the
\* worktree's (F-343). A push or a reset that a drop or a restart cut leaves
\* the copy for the next sync to repair, never a start on a mixed index.
StartsOnCheckout == badHead = {}

\* The copy is written by one sync at a time, counting the host's side of a
\* sync whose local side a drop or a restart ended, and a git step's.
OneSyncWrites == Cardinality({r \in Runs : hs[r] \in {"writing", "wrote"}}) <= 1

\* Every held process is one the framework tracks under a live row.
NoUntrackedProcess ==
    \A r \in Runs : held[r] > 0 => row[r] \in {"starting", "running", "ending", "restarting"}

\* An answer or a row says only what the host holds: ok carries the job's own
\* exit code, timeout comes once the host ended the job at its timeout, and
\* no_exit once the job is gone with no exit file. Nothing else answers an end.
AnswerIsReal ==
    \A j \in Jobs :
        /\ answer[j].k = "ok" => row[j] = "exited" /\ answer[j].code = file[j]
        /\ answer[j].k = "timeout" => held[j] = 0 /\ file[j] = "timeout"
        /\ answer[j].k = "no_exit" => held[j] = 0 /\ file[j] = None
        /\ row[j] = "exited" => held[j] = 0 /\ rcode[j] = file[j]
        /\ row[j] = "timedout" => held[j] = 0 /\ file[j] = "timeout"
        /\ row[j] = "lost" => held[j] = 0 /\ file[j] = None

\* Nothing of a job is left to write in the copy once its end is read: no
\* child its command left in the group runs during the fetch or after.
JobGoneAtEnd == \A j \in Jobs : row[j] \in Final => ~grp[j]

\* A fetch writes only the paths its run named, and only after its job ended.
FetchOnlyNamed == \A f \in fetched : f.p \in Fetched
FetchOnlyAfterEnd == \A f \in fetched : f.ended

\* No edit is lost: a fetch never writes a path the agent edited after the
\* job's sync began. A sync is not a snapshot, so such an edit may not have
\* reached the copy; the spec counts it as not sent.
NoEditLost == clobbered = {}

\* A service has at most one process, and an ended row has none.
OneProcess == \A r \in Runs : held[r] <= 1
EndedIsEnded == \A s \in Svcs : row[s] = "ended" => held[s] = 0

\* A forward is held only while its service's current start is: started
\* for it, and its process still held on the host.
ForwardOnlyToCurrent ==
    \A s \in Fwds : fproc[s] # None => held[s] > 0 /\ fto[s] = gen[s]

\* No forward outlives its service: once the service's end is done, or its
\* start refused, its forward is ended too.
ForwardEndsWithService ==
    \A s \in Fwds : row[s] \in {"ended", "refused"} => fproc[s] = None

\* The local port a row reports is one its forward's own ssh held when the
\* row said open.
PortIsTheForwards == badReport = {}

\* A dropped forward is reopened at most once per state: the service's held
\* process and the forward's open count. A reopen that failed waits for a
\* person, and is not acted on again.
OneReopenPerState == RF!OneActPerState

\* A job that names forwards starts only once its forward connection is up
\* (F-330): its start is never sent while the connection is opening, failed
\* or gone.
StartsWithForwards == bare = {}

\* A forward that did not come up refuses its job: nothing of the job is
\* held or sent, and its call answers refused (or unknown, or the restart's
\* error), never an end.
FailedForwardRefuses ==
    \A j \in JFwds :
        jf[j] = "failed" =>
            /\ row[j] \in {"synced", "refused"} /\ held[j] = 0 /\ inflight[j] = None
            /\ answer[j].k \in {None, "refused", "dropped", "restart"}

\* Liveness

\* A forward never outlives its job: once the job is gone from the host, or
\* will never start, its forward connection ends, whatever the framework, its
\* call or Shell's connection do.
ForwardEndsWithJob == \A j \in JFwds : (jf[j] = "up" /\ JobGone(j)) ~> jf[j] # "up"

\* A running service whose forward dropped gets one reopen: its forward is
\* held again, or the reopen failed and waits for a person, unless the
\* service stops running first.
ForwardReopened ==
    \A s \in Fwds : FwdLost(s) ~> (fproc[s] # None \/ row[s] # "running" \/ frow[s] = "failed")

\* Every call is answered: with the host's answer, or unknown at its deadline.
RunAnswered == \A r \in Runs : call[r] # None ~> call[r] = None

\* A turn whose holder's call has ended before its start was sent frees (F-652),
\* whether a restart, a give-up or its own process's end ended it: at once
\* when nothing of its sync is on the host, else once the sync's host side can
\* no longer take the lock, so LockSettled still holds and OneSyncWrites with it.
HolderEnded(r) == turn = r /\ call[r] = None /\ row[r] \in {"syncing", "synced", "refused"}
TurnFreesWithHolder == \A r \in Runs : HolderEnded(r) ~> turn # r

\* A turn kept as starting from before, whose row owes nothing, frees at the
\* framework's next start (F-760).
KeptSettled(r) == turn = r /\ r \in early /\ OwesNothing(r)
KeptFreedAtStart == \A r \in Runs : (boot /\ KeptSettled(r)) ~> turn # r

\* A job is never left running past its timeout, whatever the connection does.
JobEndsAtTimeout == \A j \in Jobs : (past[j] /\ held[j] > 0) ~> held[j] = 0

\* Once the connection comes back for good, every job's row gets its real end
\* from the host, across restarts and calls that answered unknown.
ConnectionReturns == <>[]up
JobSettles ==
    ConnectionReturns =>
        \A j \in Jobs : row[j] \in {"starting", "running"} ~> row[j] \in Final \cup {"refused"}

\* A service whose owner ended without keep is ended, once the connection is back.
ServiceEndsWithOwner ==
    ConnectionReturns =>
        \A s \in Svcs : (~alive /\ ~keep[s] /\ held[s] > 0) ~> held[s] = 0
=============================================================================
