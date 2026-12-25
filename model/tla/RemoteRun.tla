------------------------------ MODULE RemoteRun ------------------------------
(***************************************************************************)
(* A heavy command run on another host (F-296). An agent's `caf-run` asks *)
(* the plug, the plug runs the command there as a job (Jobs.run/6), under *)
(* that host's slot, streams the job's log back line by line and ends     *)
(* with the job's exit code. The host may go away at any step, the agent  *)
(* may interrupt its wrapper at any step, and the wrapper's stream may be *)
(* cut at any step.                                                        *)
(*                                                                         *)
(* F-456: what follows a run after the drain (its durable row, the follow  *)
(* at boot, the rerun and the deadline) is RunFollow.tla's, kept apart so  *)
(* each state space stays small.                                           *)
(*                                                                         *)
(* Models CodingAgentFramework.Runs.Remote (the remote path: the run in a *)
(* process of its own, the log read from an offset and sent as lines, the *)
(* end line only after the log's last line, the give-up once the host     *)
(* reads away for its bound, and the run's process ended when the wrapper  *)
(* is gone, with the job's cancel asked of Jobs), CodingAgentFramework.Runs *)
(* (the wrapper's `ended` line and its exit codes), and                    *)
(* CodingAgentFramework.Jobs (a caller's process that ends leaves the row  *)
(* owed; an owed row is settled from the host once it answers; a cancel   *)
(* ends the job's group through the host; an end is written only to a row *)
(* that holds none; a run with `alone:` is refused while its copy has a    *)
(* job not yet read ended; the lease's holder is the row, released once it *)
(* holds the job's end).                                                   *)
(*                                                                         *)
(* F-308: a job nobody reads any more (its wrapper gone, or given up) is   *)
(* ended on its host: its process group is killed through the host and its *)
(* exit file reads `canceled`, and its lease is released only once Jobs    *)
(* reads that end there. One copy runs one job at a time: a run whose copy *)
(* has a job not yet read ended is refused (`copy_busy`), never started    *)
(* beside it. The run's call and Jobs may both read the job's end, since   *)
(* the call's write may still be on its way when its process is ended;     *)
(* the row takes the first, once.                                          *)
(*                                                                         *)
(* Alone, the spec has one other host with two slots and two runs on it,   *)
(* both in one copy (one agent's reruns): the slots alone would let both   *)
(* run, so the copy's rule is what keeps them apart. HostSlots.tla checks  *)
(* the slot per host, Host.tla the placement, Schedule.tla's Fence a start *)
(* that lands late, and Copy.tla a restart of the framework, which leaves  *)
(* the row owed with no cancel. The placement, the lease and the start are *)
(* one step (Grant). A job on the host runs on while the host is away from *)
(* the workstation: away is a lost connection or a host asleep, not a host *)
(* that ended its jobs.                                                    *)
(*                                                                         *)
(* The exit the wrapper gives: the job's own code; "unknown" (69) once    *)
(* the host was away for the plug's bound or the stream was cut; "refused" *)
(* (75) when nothing ran; "killed" when the agent ended it (Ctrl-C).       *)
(*                                                                         *)
(* F-354: a stop of the tree. Also models CodingAgentFramework.Runs.Drain *)
(* (the child right after Jobs, so rest_for_one stops it before Jobs and  *)
(* before the hooks' listener: its terminate ends each followed stream)   *)
(* and Runs.Plug's followers. The drain ends every stream it follows with *)
(* `ended unknown stopping`, so the wrapper exits 69, and ends the run's  *)
(* process with no cancel: the job runs on, its row owed and its slot     *)
(* held, as a restart leaves them, for the next start's settle. F-359: a  *)
(* wrapper still queued for its lease, whose row the end of its process   *)
(* leaves interrupted with nothing run, is answered `refused stopping`    *)
(* (75) instead, never unknown (`StopRefusesQueued`). A wrapper           *)
(* that asks after the drain is refused (75) with nothing run (both told  *)
(* to ask again since F-414, below). Then the                             *)
(* listener stops, cutting any stream still open, and the tree starts     *)
(* again. One stop at most; only the Stop configurations and their       *)
(* Breaks take it (`Stops <- WithStop`), so the other configurations keep *)
(* their state space. Rule `StopDrained`: no wrapper is cut by the       *)
(* listener across a                                                       *)
(* stop that drained.                                                     *)
(*                                                                         *)
(* F-414: a waiting run outlives the stop. The wrapper still queued, and  *)
(* one that asks once the drain ran, is answered `retry` (F-412's line),  *)
(* not refused: it waits through the gap and, once the tree is back, asks *)
(* again with its first ask's time, until its own wait passes (then 75,   *)
(* its deadline's, not the stop's: `RestartEndsNoWaiter`). The ask again  *)
(* writes a new job row of the same run (the job id's next `n`), never    *)
(* the interrupted one again, and only while no job of the run was sent   *)
(* (Runs.Remote reads the run's rows; one sent is answered its end, as    *)
(* F-371 reads it). Why a new id: the Scheduler answers an id's lease     *)
(* from its ledger, released or not. A request whose grant came as its    *)
(* caller died (`old`, "held") has that lease released once its row reads *)
(* interrupted; the same id asked again would be handed the released      *)
(* lease and start under it (Break `SameId`). A new id is a new request:  *)
(* the old grant, held for a moment beside it, belongs to a row that can  *)
(* never send, and the new row's lease is the run's newest fence, so      *)
(* F-371's run end is kept (no row of the run held an end). Rules         *)
(* `RestartEndsNoWaiter` and `NoSecondStart`; the slot of a held old      *)
(* grant counts toward the host's until it is released.                   *)
(*                                                                         *)
(* F-418: the Scheduler alone ends (a crash). The queued run's call reads *)
(* its end (`scheduler_ended`) and its row is refused, nothing sent; the  *)
(* drain may come only after, as rest_for_one stops the parts after the   *)
(* Scheduler, so the run itself answers `retry scheduler_gone`, never 75  *)
(* (`SchedulerEnds`, Break `SchedulerRefuses`). The drain and the restart *)
(* that follow are the stop's steps; the told wrapper asks again as at a  *)
(* stop. Only the Stop configurations take it.                             *)
(*                                                                         *)
(* F-371: a run granted again. A run in `Regrants` whose host is away     *)
(* past the bound while its caller waits (Pool.tla's lost lease) is        *)
(* granted again on another host, under a newer fence: a second job row,  *)
(* of the same run, with a lease of its own, whose call reads its end.    *)
(* Each job's row carries its lease's fence, and the run's current fence  *)
(* is its newest grant's. A job's end, and its fetch, are the run's only  *)
(* when the job's fence is the run's current one; an end under an older   *)
(* fence is written to its own row only (stale), so its lease is still    *)
(* released, and never becomes the run's result (`ResultIsNewest`, as     *)
(* Pool.tla's). Both are one step in Jobs' process: the end's write, and  *)
(* the newer grant's write on its row, which is refused once the run      *)
(* holds an end, so no grant comes after the run's end. A lost host may   *)
(* never answer again: its lease is released at the lost bound, once its  *)
(* job ended there by its own timeout (Pool.tla's `Gone` and              *)
(* `ReleaseLost`), so it is never held for ever (`SlotFreed`). Only       *)
(* RemoteRun_Regrant.cfg and its Break take it (`Regrants <-              *)
(* WithRegrant`). The second job's stream and the plug's own re-grant are *)
(* F-373's: here that job runs, ends and is read, on a host that answers. *)
(*                                                                         *)
(* F-745: an id used again. A second caller's first ask (`again=0`)     *)
(* under the id of a run that already has a row is not that run's: its  *)
(* caller chose an id another run used. Runs.Remote refuses it           *)
(* `run_exists` (75), and nothing runs (`NoCodeUnstarted`). Before F-745 *)
(* it was answered the older run's end, as an ask again is, so a caller  *)
(* whose job never started exited 0 (Break `ReusedId`). Only            *)
(* RemoteRun_Reuse.cfg and its Break take it (`Reuses <- WithReuse`).    *)
(*                                                                         *)
(* F-759: an ask again is checked too. A run's rows keep the wrapper that  *)
(* asked first, its pid and start time. The second caller may ask again    *)
(* (`again=1`, its first ask's answer lost): with rows of another caller   *)
(* it is refused (Break `CallerUnchecked`). Rows from before F-759 keep no *)
(* caller (`Legacy`): an ask again is refused while no job of the run was  *)
(* sent, and its end is unknown (69) once one was, since nothing says     *)
(* whose it is (Break `LegacyTrusted`). Reuse.cfg has no stop, so a run's  *)
(* own ask again over legacy rows after a stop is left out.                *)
(*                                                                         *)
(* F-759: a lost answer. A wrapper whose stream is cut before any line     *)
(* reached it (`Lost`) asks again under its id (`AskAgain`), as its no-   *)
(* answer path does. The run's process was abandoned as at a cut. The ask *)
(* again answers 69 whether or not the row holds the job's end: an end    *)
(* read late reached the wrapper with none of its log (`WholeStream`;     *)
(* Break `LateCode`, which hands it the code).                            *)
(*                                                                         *)
(* F-825: an unknown lease. The lease request answers unknown (a store     *)
(* busy, a timeout) before anything was sent, the tree still running       *)
(* (`LeaseUnknown`). The row is refused, and the wrapper is told to ask    *)
(* again under the real reason; it asks again as a new job id, the run's   *)
(* rows read as after a stop (`Reask`), or ends 75 at its own wait         *)
(* (`RetryEnds`). A grant written late is held (`old`), its holder the     *)
(* refused row, so the holder check releases it (F-419) and the ask        *)
(* again is never handed it. Before F-825 the run ended 75 at once         *)
(* (Break `UnknownRefuses`, which fails `RestartEndsNoWaiter`). Only       *)
(* RemoteRun_Unknown.cfg and its Breaks take it                            *)
(* (`Unknowns <- WithUnknown`).                                            *)
(* The asks may cycle (retry, Reask, LeaseUnknown, retry), so `RetryEnds`  *)
(* is enabled only now and then: it has strong fairness here, as the       *)
(* wait is one clock over all asks. `Runs.Plug`'s lease reckons each       *)
(* ask's wait from the first ask's time (`first`), which the wrapper       *)
(* sends back on each ask again, so no ask restarts it (Break              *)
(* `BoundRestarts`, weak fairness, fails `WrapperEnds`).                   *)
(*                                                                         *)
(* F-874: a Scheduler slow to read. The lease request is a call, and a call*)
(* waits in the Scheduler's mailbox behind the messages sent before it     *)
(* (`mail`: "sent", then "next", then "stands" once it is read and queued).*)
(* Before F-874 the call had a bound of its own, 5 s, far under the run's  *)
(* wait. While the mailbox was longer than that, each ask was given up     *)
(* unread (`CallBound`) and the next went to the mailbox's end, so no      *)
(* request of the run ever stood (Break `ShortCall`, fails `LateStands`).  *)
(* The call's bound is now the run's own wait: the one request keeps its   *)
(* place in the mailbox until it is read. That wait runs from the ask, not *)
(* from the read: once it passed (`over`), a request read late is never    *)
(* granted (`NoGrantPastWait`, Break `WaitFromRead`). A busy store still   *)
(* answers unknown, but only to a request it read (`LeaseUnknown`). Only   *)
(* RemoteRun_Late.cfg and its Breaks take it (`Delay <- WithLate`).        *)
(* `WaitPasses` has no fairness: the wait may be longer than any delay, so *)
(* `LateStands` is not met by the wait's end alone.                        *)
(*                                                                         *)
(* F-874: Jobs does not answer, before anything of the run was sent        *)
(* (`JobsUnknown`). Nothing says how the run's end would come, since it has*)
(* no job: its wrapper is told to ask again, as for an unknown lease.      *)
(* Before F-874 it was told to follow the run's row, which nothing would   *)
(* ever send, and Runs.Follow ended it at the kind's bound from its first  *)
(* ask, `refused deadline`, under the run's own wait (Break                *)
(* `FollowUnsent`, fails `RestartEndsNoWaiter`).                           *)
(*                                                                         *)
(* F-894: a job that changed its copy. The end of a job is written with    *)
(* what the compare of its copy said (CopyVerify.tla), by the run's call   *)
(* (`Put`) or by the settle of an end read late (`Settle`). The wrapper    *)
(* that exits with the job's code is told of the change first, on its      *)
(* errors (`ChangeTold`, Break `ChangeUnsaid`). A wrapper that exits 69    *)
(* gets no code, so nothing says its run was clean. Only                   *)
(* RemoteRun_Changed.cfg and its Break take it (`Dirties <- WithDirty`).   *)
(* A light run's wrapper is told so too, and exits `changed` (73) in place *)
(* of the code, so an exit 0 never hides a change (`LightSaysChange`,      *)
(* Break `ChangeHidden`). RemoteRun_Light.cfg takes it (`Lights <-         *)
(* WithLight`).                                                            *)
(*                                                                         *)
(* Fairness: the job ends (its exit or the host's timeout), a killed group *)
(* dies, the host comes back, a deadline comes, a write on its way         *)
(* arrives; the stream, the end, the give-up, the read, the cancel and the *)
(* settle each happen if they stay possible often enough. Going away, a    *)
(* cut and an interrupt get none.                                          *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_RemoteRun_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break   \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "FreeOnAway",     \* the give-up releases the slot while the job may still run on the host
    "KeepSlot",       \* the give-up leaves the row to nobody, so its slot is never freed
    "ReportSuccess",  \* the give-up exits 0, as if the job had passed
    "CodeBeforeLog",  \* the end line goes once the run answers, before the log's last lines
    "NoCancel",       \* the wrapper gone ends the run's process alone: the job runs on, unread
    "EndAtCancel",    \* the cancel's send is taken as the job's end, before it is read dead
    "SharedCopy",     \* a run starts in a copy whose job is not yet read ended
    "Rewrite",        \* the call's end, on its way, is written to a row that already holds one
    "SkipStream",     \* the stop's drain ends no stream: the listener cuts the wrapper
    "UnknownQueued",  \* the stop's drain answers a wrapper still queued unknown, as one running
    "StaleEnd",       \* an end under an older fence is written as the run's
    "GrantAfterEnd",  \* a run is granted again after it holds its end
    "StopRefuses",    \* the stop ends a waiting wrapper refused (75), as before F-414
    "SameId",         \* the ask again after a stop reuses the interrupted job's id
    "RetryRunning",   \* a wrapper whose job was sent is told to ask again, and its ask again
                      \* reads no rows of the run
    "SchedulerRefuses", \* a run whose Scheduler alone ended is refused (75), as before F-418
    "ReusedId",       \* a first ask under a used id is answered that run's end, as before F-745
    "CallerUnchecked", \* an ask again is answered the run's end whoever asked first
    "LegacyTrusted",  \* an ask again over rows with no caller is answered the run's end
    "LateCode",       \* an ask again after a lost answer exits with the end read late
    "UnknownRefuses", \* a run whose lease request answered unknown is refused (75), as before
                      \* F-825
    "BoundRestarts",  \* each ask again restarts the wrapper's wait: weak fairness of RetryEnds
    "ShortCall",      \* the lease request's call is given up unread at a bound under the wait, as
                      \* before F-874
    "WaitFromRead",   \* the wait of a request read late runs from its read, not from its ask
    "ChangeUnsaid",   \* a wrapper exits with the code of a job that changed its copy, unsaid
    "ChangeHidden",   \* a light run's wrapper exits with the code of a job that changed its copy
    "FollowUnsent"    \* a run with nothing sent, whose Jobs did not answer, is followed to the
                      \* follow's deadline, as before F-874
}

ASSUME Break \in Breaks

\* Whether a stop of the tree comes (F-354): FALSE here, WithStop in slow/RemoteRun_Stop.cfg,
\* RemoteRun_StopOne.cfg and their Breaks.
Stops == FALSE
WithStop == TRUE

\* The runs that may be granted again (F-371): none here, WithRegrant in RemoteRun_Regrant.cfg.
Regrants == {}
WithRegrant == {1}

\* The runs whose id a second caller asks under (F-745): none here, WithReuse in
\* RemoteRun_Reuse.cfg.
Reuses == {}
WithReuse == {1}

\* The runs whose rows were written before F-759, with no caller: none here, WithLegacy in
\* RemoteRun_Legacy.cfg.
Legacy == {}
WithLegacy == {1}

\* Whether the lease request may answer unknown with the tree running (F-825): FALSE here,
\* WithUnknown in RemoteRun_Unknown.cfg and its Break.
Unknowns == FALSE
WithUnknown == TRUE

\* Whether the lease request waits in the Scheduler's mailbox before it is read (F-874): FALSE
\* here (it is read at once), WithLate in RemoteRun_Late.cfg and its Breaks.
Delay == FALSE
WithLate == TRUE

\* The runs whose job may change files of its copy (F-894): none here, WithDirty in
\* RemoteRun_Changed.cfg.
Dirties == {}
WithDirty == {1}

\* The light runs (F-894): none here, WithLight in RemoteRun_Light.cfg and its Break.
Lights == {}
WithLight == {1}

Runs == 1..2
\* One run (F-414): the stop's fast check, RemoteRun_StopOne.cfg (`Runs <- OneRun`).
OneRun == 1..1
Cap == 2
Lines == 1
Codes == {"0"}
Outs == Codes \cup {"none", "unknown", "refused", "killed", "changed"}

VARIABLES
    w,      \* r -> "idle", "queued", "running", "retry" (told to ask again, F-414) or "done":
            \*      the wrapper and its ask
    out,    \* r -> the wrapper's exit (Outs), "none" until it exits
    job,    \* r -> "none", "live" or "ended": the job on the host
    code,   \* r -> the code the job exited with, "canceled", or "none"
    wrote,  \* r -> the lines the job wrote to its log on the host
    sent,   \* r -> the lines the plug streamed to the wrapper
    row,    \* r -> Jobs' row: "none", "asked", "run" (its call watches), "owed", "ended", or
            \*      "refused" (nothing ran)
    call,   \* r -> the run's call: "none", "watch" (it waits for the job's end), or "read" (it
            \*      read the end, and its write to the row is on its way)
    cancel, \* r -> "no", "asked" (Jobs owes the job's end on its host) or "sent" (its group
            \*      was signaled there)
    ends,   \* r -> how many times the job's end was written to its row
    lease,  \* r -> r's lease holds the host's slot
    up,     \* the host answers the workstation
    stop,   \* "run", "drained" (the stop's drain ran, the listener still up) or "started" (the
            \*      listener stopped and the tree started again)
    cut,    \* ghost: the wrappers the listener cut at the stop
    kept,   \* ghost: the runs whose job the stop left on the host, owed with no cancel
    job2,   \* r -> "none", "live", "ended" or "read": the job of r's second grant, on another
            \*      host, under the newer fence (F-371); "read" once its end is written
    result, \* r -> the fence of the end written as the run's, 0 before any
    copy,   \* r -> the fence of the fetch written into the run's worktree, 0 before any
    old,    \* r -> the ledger's lease of r's interrupted job id (F-414): "none", "held" (granted
            \*      as its caller died, its answer read by nobody) or "released"
    starts, \* ghost: r -> how many of r's jobs were started under its first grant's path
    gone,   \* ghost: the waiting wrappers ended refused (75) before their own wait passed: by the
            \*      stop itself, the Scheduler's end (F-418) or an unknown lease (F-825)
    twin,   \* r -> the exit of a second caller's wrapper asking under r's id (F-745), "none"
            \*      until it exits
    mail,   \* r -> the queued run's lease request (F-874): "sent" (in the Scheduler's mailbox,
            \*      behind others), "next" (the messages before it are read) or "stands" (read
            \*      and queued); "none" when r waits for no lease, or without Delay
    over,   \* r -> r's own wait passed while its request was out (F-874)
    dirty,  \* the runs whose first job changed its copy (F-894)
    told    \* the runs whose wrapper was told so

vars == <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up, stop, cut, kept,
          job2, result, copy, old, starts, gone, twin, mail, over,
          dirty, told>>

\* The variables of the run's record (F-371).
record == <<job2, result, copy>>

\* The variables only a stop and the ask again change (F-414).
again == <<old, gone>>

\* F-894, beside every step: a job that exits with a code may have changed its copy, and a wrapper
\* that exits with that job's code, or `changed` in its place, is told so first.
Exited(r) == job[r] = "live" /\ job'[r] = "ended" /\ code'[r] \in Codes
Coded(r) ==
    /\ w[r] # "done" /\ w'[r] = "done"
    /\ out'[r] \in Codes \cup {"changed"} /\ result[r] = 1
Changes ==
    /\ \E d \in SUBSET {r \in Dirties : Exited(r)} : dirty' = dirty \cup d
    /\ told' = told \cup {r \in dirty : Coded(r) /\ Break # "ChangeUnsaid"}

\* Every step but F-874's own: an ask puts its request in the mailbox, and a run that no longer
\* waits for its lease has none there.
Mails ==
    /\ mail' = [r \in Runs |->
                  IF w'[r] # "queued" THEN "none"
                  ELSE IF w[r] = "queued" THEN mail[r]
                  ELSE IF Delay THEN "sent" ELSE "none"]
    /\ UNCHANGED over
/\ Changes

-----------------------------------------------------------------------------

\* The host's slots held: the runs' leases, and a held old grant until it is released.
Held == Cardinality({r \in Runs : lease[r]}) + Cardinality({r \in Runs : old[r] = "held"})

\* r's copy has a job of another run not yet read ended (the one copy both runs share).
Busy(r) == \E o \in Runs \ {r} : row[o] \in {"asked", "run", "owed"}

\* The run's current fence: its first grant's (1), or its second's (2) once granted again.
Fence(r) == IF job2[r] = "none" THEN 1 ELSE 2

\* No run was granted again: until then the host comes back. A host lost to a run's second
\* grant (it expired) may never answer again.
NoRegrant == \A r \in Runs : job2[r] = "none"

\* The first job's end, just written to its row, is the run's only under the run's current
\* fence, and so is its fetch (`fetch`: the call's write, which fetches; Jobs' settle does not).
\* Under an older one the end stays its row's: stale. The fetch is kept only for a run that may
\* be granted again: any other run's fence is always its first, so the rule holds of it as it
\* is, and the other configurations keep their state space.
Decide(r, fetch) ==
    IF Fence(r) = 1 \/ Break = "StaleEnd"
      THEN /\ result' = [result EXCEPT ![r] = 1]
           /\ copy' = IF fetch /\ r \in Regrants THEN [copy EXCEPT ![r] = 1] ELSE copy
      ELSE UNCHANGED <<result, copy>>

Init ==
    /\ w = [r \in Runs |-> "idle"]
    /\ out = [r \in Runs |-> "none"]
    /\ job = [r \in Runs |-> "none"]
    /\ code = [r \in Runs |-> "none"]
    /\ wrote = [r \in Runs |-> 0]
    /\ sent = [r \in Runs |-> 0]
    /\ row = [r \in Runs |-> "none"]
    /\ call = [r \in Runs |-> "none"]
    /\ cancel = [r \in Runs |-> "no"]
    /\ ends = [r \in Runs |-> 0]
    /\ lease = [r \in Runs |-> FALSE]
    /\ up = TRUE
    /\ stop = "run"
    /\ cut = {}
    /\ kept = {}
    /\ job2 = [r \in Runs |-> "none"]
    /\ result = [r \in Runs |-> 0]
    /\ copy = [r \in Runs |-> 0]
    /\ old = [r \in Runs |-> "none"]
    /\ starts = [r \in Runs |-> 0]
    /\ gone = {}
    /\ twin = [r \in Runs |-> "none"]
    /\ mail = [r \in Runs |-> "none"]
    /\ over = [r \in Runs |-> FALSE]
    /\ dirty = {}
    /\ told = {}

\* The wrapper asks. Once the stop's drain ran (F-354) no drain would follow the run: nothing is
\* asked, and the wrapper is told to ask again (F-414), or refused (75) under the Break. Else a
\* host away refuses the placement at once, and a copy busy refuses the ask before its row:
\* nothing ran (75). Otherwise the row is written `asked`, its lease asked for.
Ask(r) ==
    /\ w[r] = "idle"
    /\ CASE stop = "drained" /\ Break # "StopRefuses" ->
              w' = [w EXCEPT ![r] = "retry"] /\ UNCHANGED <<out, row, gone>>
         [] stop = "drained" ->
              /\ w' = [w EXCEPT ![r] = "done"]
              /\ out' = [out EXCEPT ![r] = "refused"]
              /\ gone' = gone \cup {r}
              /\ UNCHANGED row
         [] up /\ (~Busy(r) \/ Break = "SharedCopy") ->
              /\ w' = [w EXCEPT ![r] = "queued"]
              /\ row' = [row EXCEPT ![r] = "asked"]
              /\ UNCHANGED <<out, gone>>
         [] OTHER ->
              /\ w' = [w EXCEPT ![r] = "done"]
              /\ out' = [out EXCEPT ![r] = "refused"]
              /\ UNCHANGED <<row, gone>>
    /\ UNCHANGED <<job, code, wrote, sent, call, cancel, ends, lease, up, old, starts>>

\* Placed, leased and started in one step: the row is the lease's holder, the call watches. Only a
\* request that stands is granted, and never once its caller's wait passed (F-874).
Grant(r) ==
    /\ Delay => mail[r] = "stands" /\ (~over[r] \/ Break = "WaitFromRead")
    /\ w[r] = "queued"
    /\ row[r] = "asked"
    /\ up
    /\ Held < Cap
    /\ w' = [w EXCEPT ![r] = "running"]
    /\ lease' = [lease EXCEPT ![r] = TRUE]
    /\ row' = [row EXCEPT ![r] = "run"]
    /\ call' = [call EXCEPT ![r] = "watch"]
    /\ job' = [job EXCEPT ![r] = "live"]
    /\ starts' = [starts EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<out, code, wrote, sent, cancel, ends, up>>

\* A queued ask ends at its wait: refused, nothing ran.
Expire(r) ==
    /\ w[r] = "queued"
    /\ Delay => over[r]
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = "refused"]
    /\ row' = [row EXCEPT ![r] = "refused"]
    /\ UNCHANGED <<job, code, wrote, sent, call, cancel, ends, lease, up>>

\* The job writes a line on the host, whether or not the host answers the workstation.
Write(r) ==
    /\ job[r] = "live"
    /\ wrote[r] < Lines
    /\ wrote' = [wrote EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<w, out, job, code, sent, row, call, cancel, ends, lease, up>>

\* The job exits on the host with a code, or the host's timeout ends it.
Exit(r) ==
    /\ job[r] = "live"
    /\ \E c \in Codes : code' = [code EXCEPT ![r] = c]
    /\ job' = [job EXCEPT ![r] = "ended"]
    /\ UNCHANGED <<w, out, wrote, sent, row, call, cancel, ends, lease, up>>

\* The plug reads one more line of the log and sends it.
Stream(r) ==
    /\ w[r] = "running"
    /\ up
    /\ sent[r] < wrote[r]
    /\ sent' = [sent EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<w, out, job, code, wrote, row, call, cancel, ends, lease, up>>

\* The run's call reads the job dead on the host, and its end: its write to the row is on its way.
Read(r) ==
    /\ call[r] = "watch"
    /\ up
    /\ job[r] = "ended"
    /\ call' = [call EXCEPT ![r] = "read"]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, cancel, ends, lease, up>>

\* The call's write of the end arrives, even from a process since ended. It is the row's end only
\* while the row holds none; a row already ended keeps the end it has. It, and the call's fetch
\* after it, are the run's only under its current fence (F-371).
Put(r) ==
    /\ call[r] = "read"
    /\ call' = [call EXCEPT ![r] = "none"]
    /\ IF row[r] \in {"run", "owed"} \/ Break = "Rewrite"
         THEN /\ row' = [row EXCEPT ![r] = "ended"]
              /\ ends' = [ends EXCEPT ![r] = @ + 1]
              /\ Decide(r, TRUE)
         ELSE UNCHANGED <<row, ends, result, copy>>
    /\ UNCHANGED <<w, out, job, code, wrote, sent, cancel, lease, up, job2>>

\* The run answered the end its call wrote, as the run's; the plug sends the end line once the
\* log is read to its end, and the wrapper exits with the job's code. A light run whose job
\* changed its copy exits `changed` (F-894).
Finish(r) ==
    /\ w[r] = "running"
    /\ up
    /\ row[r] = "ended"
    /\ result[r] = 1
    /\ sent[r] = wrote[r] \/ Break = "CodeBeforeLog"
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = IF r \in Lights \cap dirty /\ Break # "ChangeHidden"
                                   THEN "changed" ELSE code[r]]
    /\ UNCHANGED <<job, code, wrote, sent, row, call, cancel, ends, lease, up>>

\* The plug ends the run's process because nobody will read the job: its row, while it holds no
\* end, is owed, and Jobs is asked to end the job on its host. A write the call already sent
\* still arrives.
Abandon(r) ==
    /\ call' = [call EXCEPT ![r] = IF @ = "read" THEN "read" ELSE "none"]
    /\ IF row[r] = "run"
         THEN /\ row' = [row EXCEPT ![r] = "owed"]
              /\ cancel' = [cancel EXCEPT ![r] = IF Break = "NoCancel" THEN "no" ELSE "asked"]
         ELSE UNCHANGED <<row, cancel>>

\* The host read away for the plug's bound: the run is abandoned, and the wrapper exits 69.
GiveUp(r) ==
    /\ w[r] = "running"
    /\ ~up
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = IF Break = "ReportSuccess" THEN "0" ELSE "unknown"]
    /\ CASE Break = "FreeOnAway" /\ row[r] = "run" ->
              row' = [row EXCEPT ![r] = "ended"] /\ UNCHANGED <<call, cancel>>
         [] Break = "KeepSlot" ->
              call' = [call EXCEPT ![r] = "none"] /\ UNCHANGED <<row, cancel>>
         [] OTHER -> Abandon(r)
    /\ UNCHANGED <<job, code, wrote, sent, ends, lease, up>>

\* The wrapper's stream is cut by the ask's bound, and the wrapper exits 69, never running the
\* command again: a wrapper gone, found at the plug's next write.
Cut(r) ==
    /\ w[r] = "running"
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = "unknown"]
    /\ Abandon(r)
    /\ UNCHANGED <<job, code, wrote, sent, ends, lease, up>>

\* The agent's Ctrl-C ends the wrapper. Queued, its ask leaves the queue and nothing ran; running,
\* the plug's next write fails and it abandons the run.
Interrupt(r) ==
    /\ w[r] \in {"queued", "running"}
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = "killed"]
    /\ IF w[r] = "queued"
         THEN row' = [row EXCEPT ![r] = "refused"] /\ UNCHANGED <<call, cancel>>
         ELSE Abandon(r)
    /\ UNCHANGED <<job, code, wrote, sent, ends, lease, up>>

\* Jobs ends an owed job whose cancel is asked: through the host, it takes the exit file's turn
\* (`canceled`) and kills the job's group. The row holds no end yet: that is read once the job is
\* dead.
Cancel(r) ==
    /\ cancel[r] = "asked"
    /\ row[r] = "owed"
    /\ up
    /\ job[r] = "live"
    /\ cancel' = [cancel EXCEPT ![r] = "sent"]
    /\ IF Break = "EndAtCancel"
         THEN /\ row' = [row EXCEPT ![r] = "ended"]
              /\ ends' = [ends EXCEPT ![r] = @ + 1]
         ELSE UNCHANGED <<row, ends>>
    /\ UNCHANGED <<w, out, job, code, wrote, sent, call, lease, up>>

\* The killed group dies on the host, whether or not the host answers the workstation.
Die(r) ==
    /\ cancel[r] = "sent"
    /\ job[r] = "live"
    /\ job' = [job EXCEPT ![r] = "ended"]
    /\ code' = [code EXCEPT ![r] = "canceled"]
    /\ UNCHANGED <<w, out, wrote, sent, row, call, cancel, ends, lease, up>>

\* Jobs settles an owed row from the host once it answers and the job has ended: a late end, the
\* run's under its current fence (handed on), else its own row's only. Nothing is fetched.
Settle(r) ==
    /\ row[r] = "owed"
    /\ up
    /\ job[r] = "ended"
    /\ row' = [row EXCEPT ![r] = "ended"]
    /\ ends' = [ends EXCEPT ![r] = @ + 1]
    /\ Decide(r, FALSE)
    /\ UNCHANGED <<w, out, job, code, wrote, sent, call, cancel, lease, up, job2>>

\* The Scheduler reads the row's end and releases the lease.
Release(r) ==
    /\ lease[r]
    /\ row[r] = "ended"
    /\ lease' = [lease EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, up>>

Go ==
    /\ up
    /\ up' = FALSE
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease>>

Back ==
    /\ ~up
    /\ up' = TRUE
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease>>

\* F-371. The host away past the bound with r's job sent and its caller waiting: r is granted
\* again on another host under a newer fence, its job started there. Jobs writes the grant on
\* the new row only while the run holds no end; else the row is refused and nothing runs.
Regrant(r) ==
    /\ r \in Regrants
    /\ job2[r] = "none"
    /\ w[r] = "running"
    /\ ~up
    /\ result[r] = 0 \/ Break = "GrantAfterEnd"
    /\ job2' =[job2 EXCEPT ![r] = "live"]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up, result,
                   copy>>

\* The second job ends on its host.
Exit2(r) ==
    /\ job2[r] = "live"
    /\ job2' = [job2 EXCEPT ![r] = "ended"]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up, result,
                   copy>>

\* Its call reads its end, which its row takes; under the run's current fence, it and its fetch
\* are the run's, and its own lease is released with it.
Read2(r) ==
    /\ job2[r] = "ended"
    /\ job2' = [job2 EXCEPT ![r] = "read"]
    /\ result' = [result EXCEPT ![r] = 2]
    /\ copy' = [copy EXCEPT ![r] = 2]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up>>

\* The wrapper exits with the run's end, the second job's.
Finish2(r) ==
    /\ w[r] = "running"
    /\ result[r] = 2
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = "0"]
    /\ UNCHANGED <<job, code, wrote, sent, row, call, cancel, ends, lease, up, job2, result, copy>>

\* A host lost to a second grant (it expired) may never answer again: each lease on it is
\* released at the lost bound while it still does not, once its job has ended there by its own
\* timeout (the bound's promise), its end never read. F-370 releases every lease on such a host.
ReleaseLost(r) ==
    /\ ~NoRegrant
    /\ lease[r]
    /\ ~up
    /\ job[r] = "ended"
    /\ lease' = [lease EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, up, job2, result,
                   copy>>

\* F-354. A wrapper the stop finds: queued (its lease not granted) or running (its stream open).
Followed(r) == w[r] \in {"queued", "running"}

\* The run's process is ended with no cancel, as a restart ends it: a row still `asked` sent
\* nothing (interrupted), and one running is owed its end, the job going on with its slot held.
\* A write the call already sent still arrives. At the drain (`refuse`, F-359), a wrapper whose
\* row is still `asked` is told to ask again (F-414; refused, 75, under StopRefuses); the
\* listener's cut tells nobody anything. Its request's grant may have come as its process died,
\* its answer read by nobody: the ledger then holds a lease for its id (`old`).
Retried(r) == row[r] = "asked" \/ (Break = "RetryRunning" /\ row[r] = "run")

Leave(S, refuse) ==
    /\ w' = [r \in Runs |->
               IF r \notin S THEN w[r]
               ELSE IF refuse /\ Retried(r) /\ Break \notin {"UnknownQueued", "StopRefuses"}
                 THEN "retry"
               ELSE "done"]
    /\ out' = [r \in Runs |->
                 IF r \notin S THEN out[r]
                 ELSE IF refuse /\ Retried(r) /\ Break # "UnknownQueued"
                   THEN IF Break = "StopRefuses" THEN "refused" ELSE out[r]
                 ELSE "unknown"]
    /\ gone' = gone \cup {r \in S : refuse /\ Retried(r) /\ Break = "StopRefuses"}
    /\ row' = [r \in Runs |->
                 IF r \in S /\ row[r] = "asked" THEN "refused"
                 ELSE IF r \in S /\ row[r] = "run" THEN "owed"
                 ELSE row[r]]
    /\ call' = [r \in Runs |-> IF r \in S /\ call[r] = "watch" THEN "none" ELSE call[r]]
    /\ kept' = kept \cup {r \in S : row[r] = "run"}
    /\ \E g \in SUBSET {r \in S : row[r] = "asked"} :
         old' = [r \in Runs |-> IF r \in g THEN "held" ELSE old[r]]

\* The stop's drain (`Runs.Drain`'s terminate, before Jobs and the listener stop): each followed
\* stream ends `ended unknown stopping` and the wrapper exits 69; one still queued, whose row the
\* end of its process leaves interrupted, reads `retry stopping` (F-414) and asks again later.
Drain ==
    /\ Stops
    /\ stop = "run"
    /\ stop' = "drained"
    /\ Leave(IF Break = "SkipStream" THEN {} ELSE {r \in Runs : Followed(r)}, TRUE)
    /\ UNCHANGED <<job, code, wrote, sent, cancel, ends, lease, up, cut, job2, result, copy,
                   starts>>

\* The listener stops, cutting any stream still open (the wrapper exits 69, `cut`), and the tree
\* starts again: Jobs settles the owed rows from the host (Settle), and the slots go with them.
Restart ==
    /\ stop = "drained"
    /\ stop' = "started"
    /\ cut' = {r \in Runs : Followed(r)}
    /\ Leave({r \in Runs : Followed(r)}, FALSE)
    /\ UNCHANGED <<job, code, wrote, sent, cancel, ends, lease, up, job2, result, copy, starts>>

\* F-414. The Scheduler releases a held old grant: its holder, the interrupted row, holds an end.
\* Under SameId the row is the ask again's too, so it is released only while that row holds one.
ReleaseOld(r) ==
    /\ old[r] = "held"
    /\ Break # "SameId" \/ row[r] \in {"refused", "ended"}
    /\ old' = [old EXCEPT ![r] = "released"]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up, stop, cut,
                   kept, job2, result, copy, starts, gone>>

\* F-418. The Scheduler alone ends, with r still queued for its lease: r's call reads its end
\* before any drain (rest_for_one stops the drain after it, `Drain` here), its row is refused
\* with nothing sent, and its wrapper is told to ask again, `retry scheduler_gone` (refused, 75,
\* under SchedulerRefuses). The grant may have been written as the Scheduler ended, its answer
\* read by nobody (`old`), and is released once the Scheduler reads the row's end.
SchedulerEnds(r) ==
    /\ Stops
    /\ stop = "run"
    /\ w[r] = "queued"
    /\ row[r] = "asked"
    /\ row' = [row EXCEPT ![r] = "refused"]
    /\ IF Break = "SchedulerRefuses"
         THEN /\ w' = [w EXCEPT ![r] = "done"]
              /\ out' = [out EXCEPT ![r] = "refused"]
              /\ gone' = gone \cup {r}
         ELSE /\ w' = [w EXCEPT ![r] = "retry"]
              /\ UNCHANGED <<out, gone>>
    /\ \E h \in {old[r], "held"} : old' = [old EXCEPT ![r] = h]
    /\ UNCHANGED <<job, code, wrote, sent, call, cancel, ends, lease, up, stop, cut, kept, job2,
                   result, copy, starts>>

\* F-825. The lease request answers unknown with the tree running (a store busy, a timeout):
\* nothing was sent, r's row is refused and its wrapper is told to ask again under the real
\* reason (refused, 75, under UnknownRefuses). A grant may have been written late, its answer
\* read by nobody (`old`): its holder is the refused row, so the Scheduler releases it.
LeaseUnknown(r) ==
    /\ Unknowns
    /\ Delay => mail[r] = "next"
    /\ stop = "run"
    /\ w[r] = "queued"
    /\ row[r] = "asked"
    /\ row' = [row EXCEPT ![r] = "refused"]
    /\ IF Break = "UnknownRefuses"
         THEN /\ w' = [w EXCEPT ![r] = "done"]
              /\ out' = [out EXCEPT ![r] = "refused"]
              /\ gone' = gone \cup {r}
         ELSE /\ w' = [w EXCEPT ![r] = "retry"]
              /\ UNCHANGED <<out, gone>>
    /\ \E h \in {old[r], "held"} : old' = [old EXCEPT ![r] = h]
    /\ UNCHANGED <<job, code, wrote, sent, call, cancel, ends, lease, up, stop, cut, kept, job2,
                   result, copy, starts>>

\* F-874. The Scheduler read the messages before r's request. A request that stays in the mailbox
\* is reached (weak fairness); one asked anew starts at the mailbox's end.
Reach(r) ==
    /\ w[r] = "queued"
    /\ mail[r] = "sent"
    /\ mail' = [mail EXCEPT ![r] = "next"]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up, stop, cut,
                   kept, job2, result, copy, old, starts, gone, twin, over, dirty, told>>

\* The Scheduler reads r's request, its caller still waiting, and queues it: it stands. One read
\* once its caller's wait passed holds nothing (Schedule.tla's LateHoldsNothing).
Stand(r) ==
    /\ w[r] = "queued"
    /\ mail[r] = "next"
    /\ ~over[r] \/ Break = "WaitFromRead"
    /\ mail' = [mail EXCEPT ![r] = "stands"]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up, stop, cut,
                   kept, job2, result, copy, old, starts, gone, twin, over, dirty, told>>

\* The run's own wait passes, its request out: read or not.
WaitPasses(r) ==
    /\ Delay
    /\ w[r] = "queued"
    /\ ~over[r]
    /\ over' = [over EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up, stop, cut,
                   kept, job2, result, copy, old, starts, gone, twin, mail, dirty, told>>

\* Before F-874 (ShortCall): the call's own bound passes with the request unread. The row is
\* refused and the wrapper told to ask again; the request, read later, holds nothing.
CallBound(r) ==
    /\ Break = "ShortCall"
    /\ w[r] = "queued"
    /\ mail[r] = "sent"
    /\ w' = [w EXCEPT ![r] = "retry"]
    /\ row' = [row EXCEPT ![r] = "refused"]
    /\ UNCHANGED <<out, job, code, wrote, sent, call, cancel, ends, lease, up, stop, cut, kept,
                   job2, result, copy, old, starts, gone>>

\* F-874. Jobs answers one call of the run unknown before its start: nothing was sent, and the end
\* of the run's process leaves the row interrupted. Its wrapper is told to ask again. Under
\* FollowUnsent the follow ends it refused before its own wait passed. The run calls Jobs before
\* its lease request goes, or once it is granted (`old`: that grant is released with the row),
\* never while the request waits, so Delay, which asks about that wait, leaves it out.
JobsUnknown(r) ==
    /\ Unknowns
    /\ ~Delay
    /\ w[r] = "queued"
    /\ row[r] = "asked"
    /\ row' = [row EXCEPT ![r] = "refused"]
    /\ IF Break = "FollowUnsent"
         THEN /\ w' = [w EXCEPT ![r] = "done"]
              /\ out' = [out EXCEPT ![r] = "refused"]
              /\ gone' = gone \cup {r}
         ELSE /\ w' = [w EXCEPT ![r] = "retry"]
              /\ UNCHANGED <<out, gone>>
    /\ \E h \in {old[r], "held"} : old' = [old EXCEPT ![r] = h]
    /\ UNCHANGED <<job, code, wrote, sent, call, cancel, ends, lease, up, stop, cut, kept, job2,
                   result, copy, starts>>

\* The told wrapper's own wait passes, the tree back or not: 75 at its deadline, its own end.
RetryEnds(r) ==
    /\ w[r] = "retry"
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = "refused"]
    /\ UNCHANGED <<job, code, wrote, sent, row, call, cancel, ends, lease, up, stop, cut, kept,
                   job2, result, copy, old, starts, gone>>

\* The told wrapper asks again once the tree is back (an ask in the gap is told again, a
\* stutter here), or at once when its lease answered unknown with the tree running (F-825). Runs.Remote reads the run's rows: only when none was sent (`job` none) does it
\* ask again, as a new row, the job id's next `n`, placed as a first ask is. Under SameId the
\* interrupted id is asked again: the Scheduler hands back its ledger's lease at once, held
\* (one lease) or released (started unleased). Under RetryRunning the rows are not read.
Reask(r) ==
    /\ w[r] = "retry"
    /\ ~over[r]
    /\ stop = "started" \/ (Unknowns /\ stop = "run")
    /\ job[r] = "none" \/ Break = "RetryRunning"
    /\ IF Break = "SameId" /\ old[r] # "none" /\ up
         THEN /\ w' = [w EXCEPT ![r] = "running"]
              /\ row' = [row EXCEPT ![r] = "run"]
              /\ call' = [call EXCEPT ![r] = "watch"]
              /\ job' = [job EXCEPT ![r] = "live"]
              /\ lease' = [lease EXCEPT ![r] = old[r] = "held"]
              /\ old' = [old EXCEPT ![r] = "none"]
              /\ starts' = [starts EXCEPT ![r] = @ + 1]
              /\ UNCHANGED out
         ELSE /\ IF up /\ ~Busy(r)
                   THEN /\ w' = [w EXCEPT ![r] = "queued"]
                        /\ row' = [row EXCEPT ![r] = "asked"]
                        /\ UNCHANGED out
                   ELSE /\ w' = [w EXCEPT ![r] = "done"]
                        /\ out' = [out EXCEPT ![r] = "refused"]
                        /\ UNCHANGED row
              /\ UNCHANGED <<call, job, lease, old, starts>>
    /\ UNCHANGED <<code, wrote, sent, cancel, ends, up, stop, cut, kept, job2, result, copy,
                   gone>>

\* The run's end as Jobs.result/2 reads it: the code of a job that ended with one, else unknown.
RunEnd(r) == IF row[r] = "ended" /\ code[r] \in Codes THEN code[r] ELSE "unknown"

\* F-745: a second caller asks under r's id, once r's run has a row. Its own job never starts. A
\* first ask is refused `run_exists` (75). F-759: so is an ask again over rows that name their
\* caller; over legacy rows it is refused while no job was sent, else unknown (69). Each Break
\* answers it the run's end instead, as before.
Reuse(r) ==
    /\ r \in Reuses
    /\ twin[r] = "none"
    /\ row[r] # "none"
    /\ \E asked \in BOOLEAN :
         twin' = [twin EXCEPT ![r] =
                    CASE ~asked -> IF Break = "ReusedId" THEN RunEnd(r) ELSE "refused"
                      [] r \notin Legacy -> IF Break = "CallerUnchecked" THEN RunEnd(r) ELSE "refused"
                      [] Break = "LegacyTrusted" -> RunEnd(r)
                      [] job[r] = "none" -> "refused"
                      [] OTHER -> "unknown"]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up, stop, cut,
                   kept, job2, result, copy, old, starts, gone, mail, over, dirty, told>>

\* F-759: the wrapper's stream is cut before any line of it reached the wrapper, so it read no
\* answer: it asks again under its id. The plug abandons the run's process, as at a cut.
Lost(r) ==
    /\ w[r] = "running"
    /\ sent[r] = 0
    /\ w' = [w EXCEPT ![r] = "again"]
    /\ Abandon(r)
    /\ UNCHANGED <<out, job, code, wrote, sent, ends, lease, up>>

\* The ask again finds the run's rows, its own: the run's end read late, or none yet. Either way
\* none of the log reached the wrapper, so it exits 69 (`caf-run: the run ended <code>; its log
\* was not read`, or `job_exists`). Under LateCode it exits with the code.
AskAgain(r) ==
    /\ w[r] = "again"
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = IF Break = "LateCode" THEN RunEnd(r) ELSE "unknown"]
    /\ UNCHANGED <<job, code, wrote, sent, row, call, cancel, ends, lease, up>>

\* The steps before F-354 keep the stop's variables, and those before F-371 the run's record;
\* those before F-414 its own, and those before F-745 the second caller's.
Kept(A) == A /\ UNCHANGED twin /\ Mails
Same(A) == Kept(A) /\ UNCHANGED <<stop, cut, kept>> /\ UNCHANGED again
Old(A) == Same(A) /\ UNCHANGED record /\ UNCHANGED starts

Next ==
    \/ /\ \/ \E r \in Runs :
               \/ Old(
                   \/ Expire(r) \/ Write(r) \/ Exit(r) \/ Stream(r) \/ Read(r)
                   \/ Finish(r) \/ GiveUp(r) \/ Cut(r) \/ Interrupt(r) \/ Cancel(r) \/ Die(r)
                   \/ Release(r) \/ Lost(r) \/ AskAgain(r))
               \/ Ask(r) /\ UNCHANGED <<stop, cut, kept>> /\ UNCHANGED record
               \/ Grant(r) /\ UNCHANGED <<stop, cut, kept>> /\ UNCHANGED record /\ UNCHANGED again
               \/ Same(
                   \/ Put(r) \/ Settle(r) \/ Regrant(r) \/ Exit2(r) \/ Read2(r) \/ Finish2(r)
                   \/ ReleaseLost(r)) /\ UNCHANGED starts
               \/ ReleaseOld(r) \/ RetryEnds(r) \/ Reask(r) \/ SchedulerEnds(r)
               \/ LeaseUnknown(r) \/ JobsUnknown(r) \/ CallBound(r)
          \/ Old(Go \/ Back)
          \/ Drain \/ Restart
       /\ UNCHANGED twin
       /\ Mails
    \/ \E r \in Runs : Reuse(r) \/ Reach(r) \/ Stand(r) \/ WaitPasses(r)

\* The steps fairness is stated over, one group each, so the check stays small: the host's own
\* (the job ends, a killed group dies), the plug's (each ends the wrapper or nears its end, and
\* the log is finite), and the readers' of the host (the call's read, Jobs' cancel and settle).
\* A stop gets none: it may never come. Nor does a re-grant. A told wrapper's wait passes.
OnHost(r) == Old(Exit(r) \/ Die(r))
Plug(r) == Old(Stream(r) \/ Finish(r) \/ GiveUp(r)) \/ (Same(Finish2(r)) /\ UNCHANGED starts)
Reader(r) == Old(Read(r) \/ Cancel(r)) \/ (Same(Settle(r)) /\ UNCHANGED starts)
Second(r) == Same(Exit2(r) \/ Read2(r) \/ ReleaseLost(r)) /\ UNCHANGED starts

\* F-825: the wrapper's wait is one clock over all its asks, so a told wrapper whose asks cycle
\* still meets its end. Only where a lease may answer unknown: elsewhere the conjunct is never
\* enabled, and the older configurations check as before. Not with Delay, which asks what a run
\* gets while its wait lasts.
OneClock == Unknowns /\ ~Delay /\ Break # "BoundRestarts"

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Old(Back) /\ NoRegrant)
    /\ \A r \in Runs :
        /\ WF_vars(Old(Expire(r))) /\ WF_vars(OnHost(r)) /\ WF_vars(Old(Release(r)))
        /\ WF_vars(Old(AskAgain(r)))
        /\ WF_vars(Same(Put(r)) /\ UNCHANGED starts) /\ WF_vars(Second(r))
        /\ SF_vars(Plug(r)) /\ SF_vars(Reader(r))
        /\ WF_vars(Kept(RetryEnds(r))) /\ WF_vars(Kept(ReleaseOld(r)))
        /\ SF_vars(Kept(RetryEnds(r)) /\ OneClock)
        \* F-874: the mailbox moves on, and the store is not busy at every read.
        /\ WF_vars(Reach(r)) /\ SF_vars(Stand(r))

-----------------------------------------------------------------------------

TypeOK ==
    /\ w \in [Runs -> {"idle", "queued", "running", "retry", "again", "done"}]
    /\ out \in [Runs -> Outs]
    /\ job \in [Runs -> {"none", "live", "ended"}]
    /\ code \in [Runs -> Codes \cup {"none", "canceled"}]
    /\ wrote \in [Runs -> 0..Lines]
    /\ sent \in [Runs -> 0..Lines]
    /\ row \in [Runs -> {"none", "asked", "run", "owed", "ended", "refused"}]
    /\ call \in [Runs -> {"none", "watch", "read"}]
    /\ cancel \in [Runs -> {"no", "asked", "sent"}]
    /\ ends \in [Runs -> 0..2]
    /\ lease \in [Runs -> BOOLEAN]
    /\ up \in BOOLEAN
    /\ stop \in {"run", "drained", "started"}
    /\ cut \subseteq Runs
    /\ kept \subseteq Runs
    /\ job2 \in [Runs -> {"none", "live", "ended", "read"}]
    /\ result \in [Runs -> 0..2]
    /\ copy \in [Runs -> 0..2]
    /\ old \in [Runs -> {"none", "held", "released"}]
    /\ starts \in [Runs -> 0..2]
    /\ gone \subseteq Runs
    /\ twin \in [Runs -> Outs]
    /\ mail \in [Runs -> {"none", "sent", "next", "stands"}]
    /\ over \in [Runs -> BOOLEAN]
    /\ dirty \subseteq Dirties
    /\ told \subseteq dirty

\* The jobs running on the host never pass its slots, a host away or not.
HostCapacity == Cardinality({r \in Runs : job[r] = "live"}) <= Cap

\* A job runs on the host only under its unreleased lease.
NoRunUnleased == \A r \in Runs : job[r] = "live" => lease[r]

\* A wrapper exits with a code only when the run's end is a job's that exited with that code:
\* the first job's, or the second's (F-371).
TrueCode ==
    \A r \in Runs : out[r] \in Codes =>
        \/ result[r] = 1 /\ job[r] = "ended" /\ code[r] = out[r]
        \/ result[r] = 2 /\ job2[r] = "read"

\* A wrapper exits with the first job's code only once every line of its log reached it.
WholeStream == \A r \in Runs : out[r] \in Codes /\ result[r] # 2 => sent[r] = wrote[r]

\* F-894: a wrapper that exits with the code of a job that changed its copy was told so.
ChangeTold == \A r \in dirty : out[r] \in Codes \cup {"changed"} /\ result[r] = 1 => r \in told

\* F-894: a light run never exits with the code of a job that changed its copy, and exits
\* `changed` only for one that did.
LightSaysChange ==
    \A r \in Lights :
        /\ r \in dirty /\ result[r] = 1 => out[r] \notin Codes
        /\ out[r] = "changed" => r \in dirty

\* F-745: a wrapper whose own ask started no job never exits with a code: a second caller under
\* a used id is refused, never handed the older run's end.
NoCodeUnstarted == \A r \in Runs : twin[r] \notin Codes

\* One copy runs one job at a time: a job started and not yet read ended has the copy alone.
OneJobPerCopy == Cardinality({r \in Runs : job[r] # "none" /\ row[r] \in {"run", "owed"}}) <= 1

\* A job nobody reads any more (its row owed: the run's process was ended) is ended on its host:
\* while it lives, its cancel is owed or sent. A job a stop left (F-354) runs on, as after a
\* restart: its row is owed to the next start, with no cancel.
OrphanEnded ==
    \A r \in Runs : row[r] = "owed" /\ job[r] = "live" /\ r \notin kept => cancel[r] # "no"

\* No wrapper is cut by the listener across a stop that drained (F-354).
StopDrained == cut = {}

\* The stop leaves a job on its host as a restart does: never canceled, never taken as ended.
StopKeepsJob == \A r \in kept : cancel[r] = "no" /\ (row[r] = "ended" => job[r] = "ended")

\* A wrapper reads unknown only for a job that started on the host: a stop before the start
\* answers retry (F-359, F-414), and every other end of a queued ask refused.
StopRefusesQueued == \A r \in Runs : out[r] = "unknown" => job[r] # "none"

\* F-414: the stop ends no waiting wrapper: one queued, or asking in the gap, is told to ask
\* again; it ends at its own deadline, or with what its ask again gives. Nor does the end of the
\* Scheduler alone (F-418): a run it held queued is told to ask again too. Nor does an unknown
\* answer to the lease request (F-825), or of Jobs before anything was sent (F-874).
RestartEndsNoWaiter == gone = {}

\* A run starts its job once: the ask again after a stop never starts a second (the rows are
\* read, so a run whose job was sent is never asked again; its end is F-371's).
NoSecondStart == \A r \in Runs : starts[r] <= 1

\* F-874: a run whose own wait passed before its grant is never started: a request read late waits
\* no longer than its caller does.
NoGrantPastWait == \A r \in Runs : over[r] => w[r] # "running"

\* The end read from the host is the row's end once, whoever read it.
EndOnce == \A r \in Runs : ends[r] <= 1

\* The run's end, and the fetch written into its worktree, are its current grant's: a lost
\* host's late end never overwrites a newer grant's (F-371, as Pool.tla's).
ResultIsNewest == \A r \in Runs : result[r] \in {0, Fence(r)} /\ copy[r] \in {0, Fence(r)}

\* The run's end, once written, is never replaced: no grant follows it, so neither its end nor
\* the fetch after it is written over by a newer job's (F-371).
RunEndKept ==
    [][\A r \in Runs : /\ result[r] # 0 => result'[r] = result[r]
                       /\ copy[r] # 0 => copy'[r] = copy[r]]_vars

\* Every wrapper exits.
WrapperEnds == \A r \in Runs : w[r] \in {"queued", "running", "retry", "again"} ~> w[r] = "done"

\* F-874: a lease request in a slow Scheduler's mailbox comes to stand in its queue, unless the
\* wrapper ends first. No fairness makes the wait pass, so a run that asks for ever, each request
\* given up unread, fails it.
LateStands == \A r \in Runs : mail[r] = "sent" ~> (mail[r] = "stands" \/ w[r] = "done")

\* Every slot is freed, a host away, a cut or an interrupt included: once the job's end is read,
\* or, for a lease lost to a second grant whose host never answers, at the lost bound (F-371).
SlotFreed == \A r \in Runs : lease[r] ~> ~lease[r]

\* Every end on the host becomes the row's, the wrapper there or not, unless its host never
\* answers again and its lease was released at the lost bound.
EndRead == \A r \in Runs : job[r] = "ended" ~> (row[r] = "ended" \/ ~lease[r])

=============================================================================
