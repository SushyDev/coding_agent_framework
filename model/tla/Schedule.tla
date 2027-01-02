------------------------------ MODULE Schedule ------------------------------
(***************************************************************************)
(* Leases from one scheduler: every agent start, heavy run and landing     *)
(* asks for one first. A lease is a durable row; a grant is one write      *)
(* transaction that checks capacity and inserts the row; a release is a    *)
(* compare-and-set on the lease id, so it happens once. After a restart a  *)
(* row is released only when its process has ended, never because time     *)
(* passed. The lease id grows strictly, so it is a fencing token.          *)
(*                                                                         *)
(* A request is answered at once: granted, queued, or refused with a       *)
(* reason. A queued request gets one more answer, granted or refused, and  *)
(* no position updates. Requests are idempotent by request id: the queue   *)
(* is in memory, so a requester waiting through a restart asks again with  *)
(* the same id, and is handed the lease it already has, never a second.    *)
(*                                                                         *)
(* Models CodingAgentFramework.Scheduler (F-135): its `leases` table      *)
(* (durable: `leases`, whose length is the last id given out); its queue  *)
(* per class, the rotation across modules in each class, each queued       *)
(* request's deadline as a tick-down timer, the answer it owes each        *)
(* requester, and the monitors on the holders (all in memory, gone at a    *)
(* restart); and the row of the work each lease admits (an agent row, a    *)
(* job row), which its owner keeps and settles by Holder.Process's record  *)
(* and which outlives the scheduler (Scheduler.Holders, and the owners'    *)
(* readings in Delegates.Work and Jobs.Work); and the fence a heavy run's *)
(* wrapper takes on its host before it runs (F-139: Jobs' wrapper).        *)
(*                                                                         *)
(* The classes, in order: 1 a person's main session, 2 a landing's gates,  *)
(* 3 a delegate, 4 a heavy run. No class takes back another's lease. A     *)
(* class is served only when no waiting request of a higher class can be   *)
(* granted, and a grant takes no unit a waiting request of a higher class  *)
(* needs: a waiting landing holds the next free unit of each resource it   *)
(* needs. Inside a class the modules that ask take turns, and one module's *)
(* requests go in the order they came. Aging is left abstract: it          *)
(* reorders only inside a class, which `ClassOrder` checks, and a request  *)
(* that waits too long is refused at its deadline.                         *)
(*                                                                         *)
(* Pressure and each account's budget are the environment: they change at  *)
(* any step, so the spec holds for every history of them, and the          *)
(* thresholds behind them are measured, not modeled. `high` admits no new  *)
(* heavy run; `severe` admits nothing new but a person's main session,    *)
(* which is always admitted. A spent budget is refused at once, and a      *)
(* queued request whose budget is spent is refused then. A refusal is      *)
(* final for its id and holds nothing. Pressure that bars a request's     *)
(* class does not refuse it (F-276): it queues like any other, keeps its   *)
(* place, and is served in order once pressure eases, or refused at its    *)
(* deadline (`KeepsPlace`). `high`'s bar on heavy runs is checked by       *)
(* `NoHeavyUnderHigh`.                                                     *)
(*                                                                         *)
(* The caller (F-276, shape "Barred"). A request carries its caller's      *)
(* deadline, the bound of the caller's own wait (`caf-run --wait`, or      *)
(* Runs.Plug's `:wait`, F-292; Jobs' `:lease_wait`). The caller goes at any *)
(* step while it waits: its deadline passes, or its process dies (`caller` *)
(* "gone"). The scheduler reads that at the grant, its clock against the   *)
(* deadline the request carries and whether the process lives, so it never *)
(* grants to a caller gone (`NoGrantToGone`); its timer and its monitor    *)
(* tell it later, and it refuses the request then (`Expire`) and frees its *)
(* place. Only shape "Barred" lets a caller go, so the other shapes keep   *)
(* their state spaces; there `NoGrantToGone` holds as no caller goes.      *)
(*                                                                         *)
(* The mailbox (F-306, shape "Barred"). A call waits in the scheduler's   *)
(* mailbox between its send and its receipt, and its caller may go        *)
(* between them: its call's bound passes while the scheduler is busy. The  *)
(* call carries the time its caller stops waiting, so the receipt reads    *)
(* the caller as the grant does, and a call read once its caller went is   *)
(* refused `caller_gone`, holds nothing and writes no row                  *)
(* (`LateHoldsNothing`). The other shapes decide a call at its send.       *)
(*                                                                         *)
(* A lease names the row of the work it admits, which the requester's      *)
(* owner writes `starting` before it asks. The owner starts the work only  *)
(* once its requester was told `granted` (the row is then `live`), or      *)
(* settles a start that never ran as `ended`; live work ends at any step.  *)
(* The lease lasts as long as that row's work: the monitor releases it     *)
(* when the owner settles the row ended, and after a restart the reclaimer *)
(* asks the owner about each unreleased row, releases it if the work ended *)
(* and monitors it again if not. A row still starting counts as live.      *)
(*                                                                         *)
(* The fence (F-139, shape "Fence": heavy runs on one slot, as Jobs runs   *)
(* them). A heavy run's start is sent to a host and may land there late,   *)
(* after its owner read the host and found nothing running. Before it      *)
(* sends the start the owner writes a fence beside the job, holding the    *)
(* lease id (`fence` "set"). The job's wrapper takes the fence before it   *)
(* runs anything, and runs only when it took it and the id is its own; an  *)
(* owner that would settle a start as never run takes the fence first, and *)
(* settles it so only when it took it. The take is one step on the host    *)
(* (mkdir), so exactly one of the two takes it. A wrapper that finds the   *)
(* fence taken exits without running (`run` "fenced"). With the fence, a   *)
(* job runs only under its unreleased lease (`NoRunUnleased`), and the     *)
(* slots the running jobs use never pass the capacity (`HostCapacity`),    *)
(* even when a start lands after its deadline, which Copy.tla assumes      *)
(* never happens (NeverLands). In the other shapes the host is left out.   *)
(*                                                                         *)
(* The native wrapper (F-171, shape "Native": heavy runs on one slot, as  *)
(* `caf-run` runs them). A heavy `Bash` command is rewritten into a        *)
(* wrapper on the workstation, which asks under the tool call's id with    *)
(* its own process as the holder (`work` is that process as its owner      *)
(* reads it, by pid and start time). It prints one line while queued; told *)
(* granted, it becomes the command (exec, so the pid stays) and `run` is   *)
(* "running"; told refused, it exits without running. It may end at any    *)
(* step, waiting or running: an exit, a crash or a kill (`run` "done" or   *)
(* "killed"). The owner reads that end from the process itself, so every   *)
(* end releases the lease (`GoneIsReleased`), and only an end does         *)
(* (`NoRunUnleased`). Under EndByPost the owner reads only the wrapper's  *)
(* own post of its end, which a kill never sends, and the lease is held    *)
(* past the command's end.                                                 *)
(*                                                                         *)
(* The stop's drain (F-340, shape "Drain": the native wrapper's shape      *)
(* with one stop of the tree). Runs.Plug shares the hooks' listener, and   *)
(* a wrapper queued for its lease keeps a chunked response open there. At  *)
(* a stop the tree's Scheduler.Drain, right after the Scheduler, stops     *)
(* first (`rest_for_one`), and its drain refuses every queued request      *)
(* `stopping` in one step of the Scheduler (`DrainStarts`); from then a    *)
(* request that would queue is refused so too. Each such wrapper is owed   *)
(* its line, since F-412 a retry line (below), and the listener's stop     *)
(* lets a handler with its answer in hand write it, so a stop that drained *)
(* leaves no queued wrapper open to be cut (`DrainedStop`). `Stops` is the *)
(* stop and the next start: the Scheduler's memory goes, as a restart's    *)
(* does, and the drain ends with it; a stop that began ends (fair). A run  *)
(* already started is not touched: its wrapper became the command, so it  *)
(* has no stream, and its lease is read by the reclaimer after the next    *)
(* start, as after any restart. No restart comes while a stop drains (a    *)
(* supervisor that is stopping its children restarts none).               *)
(*                                                                         *)
(* The wrapper through a stop (F-412, shape "Restart": two heavy runs of   *)
(* one module on one slot, one stop, each caller free to go). Runs.Plug    *)
(* answers a wrapper the drain refused `retry` (`ans` "retry"), never      *)
(* `stopping`: the wrapper (the script Runs writes) is not ended. It asks  *)
(* again under the same id (Reask from "retry"), carrying the time of its  *)
(* first ask, at any step while its own wait lasts, during the stop and    *)
(* after it; a re-ask the draining Scheduler reads is answered `retry`     *)
(* again, and one nobody reads (the node gone) is no step. The new         *)
(* Scheduler looks the id's lease up first, so a grant written before the  *)
(* stop is handed back, never a second (NoDoubleGrant), and                *)
(* Scheduler.Queue orders the request by its first ask time, so it        *)
(* keeps its place among the requests first asked after it (KeepsOrder).   *)
(* A wrapper whose wait passes in the gap goes (CallerGone) and ends with  *)
(* its own deadline's line. A plug that finds no Scheduler within its      *)
(* bound answers `retry` too (GiveUp). `ans` "gone" is the old end, a      *)
(* wrapper ended 75 by a stop or a restart while it waited; only the       *)
(* Break StopRefuses gives it, and RestartEndsNoWaiter forbids it.         *)
(* The first ask time is a stamp in the order the requests first asked     *)
(* (`firstAsk`), the clock's reading being left abstract; only "Restart"   *)
(* and "Place" stamp, so the other shapes keep their state spaces.        *)
(*                                                                         *)
(* A place kept after a wait ran out (F-451, shape "Place": three heavy    *)
(* runs of one module on one slot, the first and third under one place     *)
(* key, the second under none; shape "Chain": all three under it). A       *)
(* wrapper whose own wait passed is refused `caller_gone`, and its caller  *)
(* usually asks again at once, as a new request. When the ended request    *)
(* had a key, the Scheduler keeps its first ask's stamp under that key     *)
(* (`place`, in memory) for a grace; a new request under the same key in   *)
(* the grace takes it and the place goes (`PlaceOnce`), so it is queued    *)
(* before the requests first asked after it (KeepsOrder). The grace ends   *)
(* at any step (GraceEnds): from then, as under another key or none, the   *)
(* ask is new. The new request's own deadline starts at its ask (Decide).  *)
(* A chain of re-asks is bounded by a count: a request carries how many    *)
(* times its stamp was kept (`kept`), and a wait that ends with `kept` at  *)
(* MaxKeeps keeps no place (KeepsBounded); NoKeepBound drops that check.   *)
(* MaxKeeps is 1 here and 2 in slow/Schedule_ChainTwo (`KeepsTwo`): the   *)
(* code's count is the instance's `place_keeps`, 24 by default (F-607),   *)
(* and the bound is the same rule at any count.                            *)
(* A count, not an age: the waits differ per run (seconds to an hour), so  *)
(* a fixed age would cut one run's first re-ask and let another re-ask     *)
(* many times, and a count needs no clock. Only an ended wait's place is   *)
(* kept, and that request never runs (PlaceFromEnded). A wait that ends at *)
(* its class's deadline keeps a place too, under the same count (F-452):   *)
(* its request is refused, final, so it never runs either.                 *)
(*                                                                         *)
(* A requeue keeps its place (F-607, shape "Requeue": a heavy run killed   *)
(* while queued, a delegate run under the same key, and the heavy run      *)
(* asked again). A builder that merges the trunk stops its queued run and  *)
(* asks again from the same worktree at a new head. Its caller's death     *)
(* ends its wait as its own deadline does, so it keeps its place too       *)
(* (Expire, on any end of its caller). The same unit is the same module,   *)
(* the same class and the same key: the app forms the key from the run's   *)
(* worktree and command, never its head. A request of another class under  *)
(* the key takes no place (PlaceSameUnit; under AnyClass it does). A kept  *)
(* place is a row, not memory: the ended wait's refused row names its key, *)
(* so a restart or a stop keeps it, and only its grace or a take ends it   *)
(* (RestartKeepsPlace; under PlaceInMemory a restart loses it, as before). *)
(*                                                                         *)
(* A taken place through a stop (F-452, shape "PlaceStop": "Place" with    *)
(* one stop). The queued answer is the call's reply, so the plug holds the *)
(* stamp the request is ordered by and its count from the moment it is     *)
(* queued; its `retry` line carries both, and the wrapper sends them when  *)
(* it asks again. The take is durable: the ended wait's refused row names  *)
(* the request that took its place (`keptFrom`, the row's `taken_by`, a    *)
(* compare-and-set), and each row keeps its stamp and count. The new       *)
(* Scheduler reads the row this id took. A carried pair must be that row's *)
(* stamp with its count one more; a request that carries none is ordered   *)
(* by that row too, since only this id took it, so a queued answer lost    *)
(* between the take and the reply costs nothing (shape "PlaceCrash":       *)
(* "Place" with one crash, and no stop). Any other pair is refused by name *)
(* (`place_unknown`): a stamp earlier than the place, or a place this id   *)
(* did not take. The wrapper here may send any such pair (Forges), or      *)
(* none. With no take a carried count must be 0, and the stamp is the      *)
(* wrapper's own first ask, trusted as F-412 trusts it. A request asked    *)
(* again with no take may take a kept place, as the code does, but only    *)
(* one first asked before its own first ask, so the stamp it takes is the  *)
(* row's (TakenIsRow); under TakeLater it takes any, ordered by the        *)
(* earlier stamp, and its stamp is not the row's. Under OwnFirst the       *)
(* Scheduler orders a request asked again by the wrapper's own first ask,  *)
(* the rows unread, as before F-452, and loses its order; under            *)
(* TrustCarried any pair is taken.                                         *)
(*                                                                         *)
(* A pool run keeps its place too (F-653, shape "Pool": "Place" with the   *)
(* keyed runs sent to the pool). A wrapper run with `--pool` asks through  *)
(* its job: Runs.Plug hands it to Runs.Remote, whose job asks the lease    *)
(* (Jobs' pool request, `job:run-<id>-<n>`) with the wrapper's key. The    *)
(* Scheduler keeps and takes a place by module, class and key whatever the *)
(* route, so a pooled wait that ends keeps its place as a local one does,  *)
(* and its ask again, a new job id, takes it (PooledKeepsPlace). Under     *)
(* PoolDropsPlace the route drops the key, as before F-653: the ended wait *)
(* keeps nothing, and the ask again goes to the back of the queue.         *)
(*                                                                         *)
(* A kept place passes the queue's bound (F-765, shape "PlaceBound": five  *)
(* heavy runs of one module that never fit, two under each of two place    *)
(* keys and one under none; QueueBound 1). A wait that ends frees its spot *)
(* in the queue, and another request may fill it. The ask again that takes *)
(* the kept place, or an id's ask again after a restart under the place    *)
(* it took, is still queued, at its place (KeptPasses): every other        *)
(* refusal stays. So only requests that hold a taken place are past        *)
(* QueueBound (PastBoundKept). A key's requester asks one run at a time    *)
(* (OneAsks), so each key has one entry queued at most (KeyOnce), and the  *)
(* queue holds at most QueueBound plus the place keys (QueueBounded): a    *)
(* population, not a setting. Breaks: KeptRefused (a kept place is        *)
(* refused at the bound, as before F-765) fails KeptPasses; AnyPlacePasses *)
(* (any ask passes while some place is kept) fails PastBoundKept;          *)
(* OneKeyBound (the bound taken as QueueBound plus one) fails QueueBounded *)
(* at a queue of QueueBound + 2, which shows that state is reached.        *)
(*                                                                         *)
(* The plug through a restart (F-350, shape "Drain" with MaxCrashes 1,     *)
(* Schedule_Rejoin, slow/Schedule_RejoinLiveness). While its wrapper       *)
(* waits, Runs.Plug monitors the                                           *)
(* Scheduler. At its end the plug finds the new one, the way it found the  *)
(* first, within a bound, and asks again under the same id with the time   *)
(* it has left (Reask). The new Scheduler looks the id's lease up first,   *)
(* so a grant written before the restart is handed back, never a second    *)
(* (NoDoubleGrant); else the request is decided as any other. A plug that  *)
(* finds no Scheduler within its bound answers `retry scheduler_gone`      *)
(* (GiveUp, `ans` "retry"; before F-412 `refused scheduler_gone -`, an     *)
(* exit 75): its wrapper asks again under the same id, so a lease written  *)
(* for it before the restart is handed back. At a stop the Scheduler stays *)
(* through the listener's stop, so a wrapper it no longer holds is         *)
(* answered so within the plug's bound, which is under the listener's, and *)
(* none is cut (DrainedStop). Under NoWatch the plug does not watch: such  *)
(* a wrapper waits on the Scheduler that is gone, and the stop cuts it.    *)
(* The re-ask's deadline is the class's (MaxWait) here: the time the       *)
(* wrapper has left is at most that, so every bound still holds.           *)
(*                                                                         *)
(* The drain's reopen (F-739, shape "Reopen": one heavy run, one stop).    *)
(* Each start of Scheduler.Drain sends the Scheduler its reopen and goes   *)
(* on; the reopen lands at a later step of the Scheduler or never          *)
(* (ReopenLands, not fair), as a Scheduler busy with its start's sweep     *)
(* reads it late. It ends a drain the Scheduler still holds: after the     *)
(* child's own restart (DrainBack), not after the tree's (Stops), whose    *)
(* Scheduler starts open. The tree's start never waits for it              *)
(* (TreeStarts), and while it is pending the closed Scheduler queues       *)
(* nothing (ClosedQueuesNone) and answers each ask at once                 *)
(* (AskIsAnswered). The reopen is a message in the Scheduler's mailbox,    *)
(* so a drain the same child sends later is read after it: DrainStarts and *)
(* Stops wait for it. Under ReopenAtStart the child's start waits for the *)
(* answer within its bound, as before F-739, and a late one fails the      *)
(* tree's start. A reopen read while the store is busy still ends the      *)
(* drain (F-756, ReopenOpens); under ReopenReverts it puts the drain back, *)
(* and the queue stays closed with no reopen left to send.                 *)
(*                                                                         *)
(* The sweep's bound (F-442, shape "Gone": one heavy run, one restart).    *)
(* The owner may answer `unknown` (Runs.states when `ps` fails or takes    *)
(* over its bound, as under load), and for work that ended it may answer   *)
(* so forever (`reading` "unknown"). The Scheduler counts the answers in  *)
(* a row that were unknown (`unknownFor`, durable: the lease row's        *)
(* `unknown_since`; a `live` answer restarts it, and a restart or a stop   *)
(* keeps it, since one comes at every deploy), and at the bound counts the *)
(* holder                                                                  *)
(* gone and releases its lease `holder_gone` (GoneByBound), so a dead     *)
(* holder's lease is released however its owner answers                   *)
(* (`HolderGoneReleased`; under NoUnknownBound it never is). The bound    *)
(* is safe only past the owner's longest outage for live work: the owner  *)
(* of live work answers unknown at most `Outage` times in a row, and       *)
(* `Outage` < `UnknownBound`, so live work is never counted gone           *)
(* (`ReleaseOnce`). Under LongOutage the owner of live work answers        *)
(* unknown for as long as the bound, and a live run's lease is released.   *)
(* The other shapes read every answer.                                     *)
(*                                                                         *)
(* The sweep reads the rows (F-706, shape "Gone"). A busy store met after  *)
(* a grant's commit puts the Scheduler's memory back to before the call or *)
(* tick (Store.Skip): the row stays, its requester asks again and is       *)
(* handed it, but this run's monitor of it is gone (Forget). So the sweep  *)
(* asks about every unreleased row, monitored or not (Reclaim at any       *)
(* step), and a dead holder's lease is still released                     *)
(* (HolderGoneReleased). Under SweepInMemory it asks only about the rows   *)
(* this run holds in memory, those at its start and its own grants: a      *)
(* forgotten lease stays until the next restart.                          *)
(*                                                                         *)
(* A heavy run's turn between landings (F-648, shapes "Turn" and          *)
(* "TurnFree": two landings and one heavy run on two slots). A landing     *)
(* ranks before a heavy run and passes `high`, so landings granted back to *)
(* back starved every heavy run. A landing now passes `severe` too: a      *)
(* memory stall never refuses it. The turn is a bounded rule (F-668): a    *)
(* landing comes before every heavy run on its host (LandingFirst), and    *)
(* after LandingRun landing grants in a row while a heavy run waits        *)
(* (its streak, Passes), no landing is granted until a heavy run is        *)
(* (TurnBars), and a landing so held back holds no unit from it. So the    *)
(* streak never passes LandingRun (HeavyServed). LandingRun is the         *)
(* config's, 2 by default;                                                 *)
(* "Turn", "TurnFree" and "TurnPool" check 1, and "Streak" (three          *)
(* landings and one heavy run on one slot) checks 2. Free memory is the    *)
(* environment's `free`: a heavy run waits under 20%, or under 40% while a *)
(* landing holds a lease (MemBars, NoHeavyUnderLowMemory). `cpu` says      *)
(* `high` comes from the cpu line alone: a heavy run that waited half its  *)
(* deadline passes it (CpuPass), so it is never refused at its deadline    *)
(* while the design would grant it (CpuNeverCutsAged). "Turn" changes      *)
(* `cpu`, "TurnFree" `free`, and there the queue is served before time     *)
(* passes (Served), as the code serves it at each event. Breaks:           *)
(* LandingStarves (the strict rank before F-648), CpuCutsAged (the cpu     *)
(* line bars an aged heavy run) and TurnBeside (F-648's turn: a heavy run  *)
(* waiting beside a landing's lease passes a landing waiting).             *)
(*                                                                         *)
(* A turn is this host's (F-661, shape "TurnPool": a landing the pool      *)
(* placed on another host, a landing here and a heavy run here, on one     *)
(* slot). Only a landing granted on this host counts in the streak         *)
(* (Insert): a landing elsewhere takes no unit here. So a heavy run here   *)
(* passes a landing waiting here only after LandingRun grants here in a    *)
(* row (TurnFromHere). Break: AwayCounts (a landing on any host counts, as *)
(* before F-661). The lander rows a landing asks with (F-668) are          *)
(* Lander.tla's; here a landing is one request of its class.               *)
(*                                                                         *)
(* The streak is in the rows (F-675, shape "TurnRestart": two landings     *)
(* and one heavy run on one slot, LandingRun 1, one restart; and by hand   *)
(* slow/Schedule_StreakRestart, "Streak" with one restart). While it was   *)
(* in memory, a restart started it at 0, so an app that restarts after     *)
(* each landing let landings pass a waiting heavy run for ever. Now a      *)
(* heavy run's streak is the landing grants here since the last heavy      *)
(* grant that came after its first ask (Passes): each landing's row keeps  *)
(* the heavy runs that waited then (`seen`; the code reads the grant's     *)
(* place in the rows against each first ask), so a restart or a stop       *)
(* loses none of it. The turn is owed to a heavy run queued here once its  *)
(* streak reaches LandingRun (TurnDue). A landing granted after a restart  *)
(* but before the heavy run asks again still passes it, as the Scheduler   *)
(* holds no such heavy run then; it counts in the streak, so the turn      *)
(* comes once the heavy run asks again. So HeavyServed bounds the grants   *)
(* made while the heavy run is queued here (`held`, a ghost), across       *)
(* restarts. Break: RestartResetsStreak (a restart reads only the rows of  *)
(* its own run, as the memory did).                                        *)
(*                                                                         *)
(* A slot kept for landings (F-672, shape "Reserve": two slots, one kept,  *)
(* a heavy run the pool placed on this workstation, a local heavy run and  *)
(* two landings; "ReserveTurn": one heavy run and three landings on the    *)
(* same slots). Before it, the slots were shared: a landing held a         *)
(* unit only once it waited, so heavy runs and pool grants asked before it *)
(* could take every slot. Now LandingReserve units of the slot are kept:   *)
(* a grant of any other class takes a slot only while the other classes'  *)
(* leases, with it, hold no more than the capacity less LandingReserve     *)
(* (KeepsReserve, ReserveKept), a pool grant here as a local run does. So  *)
(* a landing that asks while the landings' leases hold fewer than          *)
(* LandingReserve can be granted at once (LandingFindsSlot), and else it   *)
(* waits for a landing or a slot any class could take. A landing that fits *)
(* in the kept units takes no unit a heavy run could take: the turn holds  *)
(* it back from none, and it adds nothing to the streak (Insert), so       *)
(* HeavyServed, LandingFirst and TurnFromHere hold as before. Breaks:      *)
(* PoolIgnoresReserve (a pool grant here does not read the reserve) fails  *)
(* ReserveKept; TurnHoldsReserve (the turn holds back a landing that fits  *)
(* in the kept units) fails LandingFindsSlot; KeptPassesTurn (with a kept  *)
(* unit, no turn holds a landing back) fails HeavyServed.                  *)
(* A waiting request that does not leave the kept slots holds no slot from *)
(* a lower class (HigherNeed, F-676; shape "ReserveMain": a main session   *)
(* with a slot, a heavy run and a landing): it could not take one. Break:  *)
(* HoldsFullShare (it holds the slot anyway) fails LandingFindsSlot. The   *)
(* code: Scheduler.Reserve (the rule) and Scheduler.Queue (the hold).      *)
(* The reserve serves a set of classes, KeptFor (F-970): landings, and in  *)
(* the shapes "ReserveClasses" (two heavy runs, a landing and a delegate)  *)
(* and "ReserveClassesTurn" (a heavy run, two landings and a delegate)     *)
(* delegates too, a landing's own test parts. A served lease is in no      *)
(* share of the other classes. The order stays the classes': a landing     *)
(* that waits goes before a delegate. The turn and the streak stay those   *)
(* of landings: a heavy run whose share is full holds no slot, so its turn *)
(* keeps no kept slot from a served delegate. Breaks: KeptForAny (a grant  *)
(* takes every class as served) fails ReserveKept; KeptForLanding (a grant *)
(* takes a served delegate as not served) and TurnHoldsServed (the turn    *)
(* holds back a served delegate that fits) fail LandingFindsSlot.          *)
(*                                                                         *)
(* Both reserves on one slot pool (F-680, shape "Reserves": two long heavy *)
(* runs, a short heavy run and a long landing; "ReservesLand": a long and  *)
(* a short heavy run and two long landings; each on three slots, one kept  *)
(* for short runs and one for landings). A run is short or long by its     *)
(* estimate (ShortSlot.tla reads it; here each request's is fixed). The    *)
(* two reserves are separate units. A grant reads three shares            *)
(* (KeepsReserve): a long run's leases, with it, hold no more than the     *)
(* capacity less ShortReserve; a run that is not a landing, the capacity   *)
(* less LandingReserve; a long run that is not a landing, the capacity     *)
(* less both. So the leases always fit on the slots with the short slots   *)
(* holding only short runs and the kept slots only landings                *)
(* (ReservesApart). A short run that asks while the short runs' leases     *)
(* hold fewer than ShortReserve is granted at once (ShortFindsSlot), as a  *)
(* landing in the kept slots is (LandingFindsSlot). The two reserves must  *)
(* leave a long run that is not a landing one slot (RoomLeft, a check of   *)
(* the configuration), so such a run that waits while no slot is held can *)
(* be granted (OthersFindSlot). A landing is in the kept slots by the      *)
(* landings' leases alone (InReserve), short or long. A waiting request    *)
(* whose share is full holds no slot (HigherNeed), and a heavy run passes  *)
(* a waiting landing only on its turn or when the landing's own share is   *)
(* full (LandingFirst). Breaks: TwoChecks (the long runs that are not      *)
(* landings are not checked against both reserves) fails ShortFindsSlot;   *)
(* LandingTakesShort (a long landing does not read the short reserve)      *)
(* fails ReservesApart; NoRoomCheck (two slots, both kept) fails           *)
(* OthersFindSlot.                                                         *)
(*                                                                         *)
(* A pool grant on this workstation is estimated as a local heavy run is   *)
(* (F-747, shape "ReservesPool": a long local heavy run, two pool grants   *)
(* this workstation takes, one short and one with no estimate, and a long  *)
(* landing, on the same three slots). The grant reads a request as the     *)
(* lease's row will say (TakenShort): short only by a short estimate of    *)
(* its key, and long with no estimate. So a short pool grant here takes    *)
(* the short slot, and the invariants of "Reserves" hold with the pool     *)
(* grants among the runs. Breaks: PoolAlwaysLong (a pool grant here is     *)
(* long whatever its estimate, as F-741 built it) fails ShortFindsSlot;    *)
(* NoEstimateShort (a request with no estimate is taken as short) fails    *)
(* ReservesApart.                                                          *)
(*                                                                         *)
(* A kept slot lent to a short heavy run (F-1101, `lend:` in the option;   *)
(* shapes "Lend": a long heavy run, two short ones and a landing, and      *)
(* "LendLong": two long ones, a short one and a landing, and "LendTurn": a *)
(* long one, a short one and two landings, each on two slots with one kept; *)
(* "LendBoth": on the three slots of "Reserves", with a run that is long for *)
(* the short slot and short for a loan). Nothing can land before its tests *)
(* passed, and the tests are heavy runs, which waited behind the empty slot. *)
(* A heavy run whose estimate is under the option's bound (LendShort) may  *)
(* take a kept slot (MayLend) while no request of a class it serves waits  *)
(* and the run fits no ordinary slot; its row says `lent`. At most         *)
(* LandingReserve slots are lent (LoansWithin), and a lent lease is in no  *)
(* share of the other classes, so a long run finds the room it had         *)
(* (LongFindsSlot). A loan takes no turn: the rotation and the streaks stay *)
(* as they were, and every other heavy grant goes to the first of its      *)
(* module's queue (LoanTakesNoTurn). So short runs that keep coming take a *)
(* long run's place in nothing.                                            *)
(* A landing that asks while the slot is lent waits (WaitsLent) for the    *)
(* loans then under way at most: no new one is made while it waits         *)
(* (NoLoanWhileWaits), and the first slot that ends goes to it before any  *)
(* heavy run (LandingNext, LentGoesFirst). With none lent it is granted at *)
(* once, as before (LandingFindsSlot). It still counts as a landing in the *)
(* kept slots, so no turn holds it back and it adds nothing to a streak; a *)
(* long run then waits for that loan's end, the one price. A loan is never *)
(* taken back, so an estimate that was wrong is waited out. Breaks:        *)
(* LendsPastLanding (a loan reads no landing that waits) fails             *)
(* NoLoanWhileWaits; LendsToLong fails LentIsShort; LendsSecond (a short run *)
(* takes a loan beside another, with an ordinary slot free) fails          *)
(* LoansWithin; FreedToHeavy (a landing waits for the lent slot alone) fails *)
(* LandingNext; LoanTakesTurn (a loan moves the rotation and ends the      *)
(* streaks, as any heavy grant) fails LoanTakesNoTurn.                     *)
(*                                                                         *)
(* Neither Claim nor Hold is instanced. A lease is not a claim: a claim is *)
(* one per state of a target, acted on once while current, while a lease  *)
(* is units of a resource counted against a capacity, held as long as a    *)
(* process lives. A queued request is not a hold: a hold has a durable row *)
(* and exactly one response, and settles lost or unknown after a cut; a    *)
(* queued request has no row, may be answered queued and then once more,  *)
(* and after a restart is asked again under its id rather than settled.    *)
(*                                                                         *)
(* Left abstract: the reason a refusal names and its retry time (one       *)
(* "refused"); backfill (a lower class taking a held unit it would give    *)
(* back in time); how the scheduler reads pressure and budgets; how the    *)
(* owner reads its row's process (Holder.Process); and hosts: every       *)
(* resource here is one host's, and HostSlots.tla checks each host's      *)
(* slots apart (F-292).                                                    *)
(*                                                                         *)
(* Fairness: the scheduler's steps (Receive, Insert, Tell, Expire, Tick,   *)
(* Release, Reclaim) and a waiting requester's asking again after a restart. First  *)
(* requests, the owner's settling of its row, a caller's going, pressure   *)
(* and budgets get none. A restart is never fair, and MaxCrashes bounds    *)
(* it.                                                                     *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Schedule_<value>.cfg that TLC must fail.                    *)
(*                                                                         *)
(* The Scheduler box's contract (F-163): the units held within capacity    *)
(* (CapacityHolds), one lease per request id (NoDoubleGrant), a release    *)
(* once and only after the work ended (ReleaseOnce), a gang whole          *)
(* (GangAtomic), every request answered and every ended lease released     *)
(* (QueuedIsAnswered, EndedIsReleased), the order and gates (ClassOrder,   *)
(* NoHeavyUnderHigh, NoStartUnderSevere, NoStartWithoutBudget), and a job  *)
(* run only under its lease (NoRunUnleased), and a native wrapper's lease  *)
(* released on any end of its process (GoneIsReleased). Assumed of the     *)
(* owners (`work`, the environment here): a row is "ended" only once no    *)
(* process of its work runs; a native wrapper's owner reads its process.   *)
(* Boxes.tla's Start and Release are Insert with Tell                      *)
(* and Release, its WorkEnded this spec's `work`; its SeatsHold is         *)
(* CapacityHolds with that assumption. The assumption is checked in        *)
(* Dialog.tla for a start on a dialog, in Boxes.tla for its statuses, and  *)
(* in Delegate.tla for every status Delegates.Work answers ended           *)
(* (WorkEndedIsFree, F-163's new-1, F-164). F-276 adds a barred request's  *)
(* place (KeepsPlace) and no grant to a caller gone (NoGrantToGone), and   *)
(* F-306 nothing held by a call read after its caller went                 *)
(* (LateHoldsNothing).                                                     *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Shape,            \* the table of requests: "Safety", "Mains", "Liveness", "Hold", "Fence",
                      \* "Native", "Barred", "Drain", "Restart", "Gone"
                      \* "Place", "Chain", "PlaceStop", "PlaceCrash", "Requeue", "Pool", "Turn",
                      \* "TurnFree", "TurnPool", "Streak", "TurnRestart", "Reserve", "ReserveTurn",
                      \* "ReserveMain", "ReserveClasses", "ReserveClassesTurn", "Reserves",
                      \* "ReservesLand", "ReservesPool", "Lend", "LendLong", "LendTurn" or "LendBoth"
    QueueBound,       \* the most requests one class's queue holds
    MaxWait,          \* a queued request's deadline, in ticks
    MaxCrashes,       \* the most restarts of the scheduler in one behavior
    Break             \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoCapacityCheck",    \* a grant does not check capacity
    "CountInMemory",      \* a grant counts the leases this run monitors, not the rows
    "NotIdempotent",      \* a request asked again does not look for its lease
    "RefuseBeforeLookup", \* a request asked again is checked for refusal before its lease is looked up
    "NoCompareAndSet",    \* a release writes whether or not the row was released
    "ReclaimByTime",      \* after a restart a row is released whether or not its process ended
    "Piecemeal",          \* a landing takes the resources that are free now, the rest later
    "NoDeadline",         \* a queued request is never refused at its deadline
    "NoClassOrder",       \* a grant does not look at whether a higher class could be granted
    "NoHold",             \* a grant takes the units a waiting request of a higher class needs
    "NoSevereGate",       \* a grant does not look at severe pressure
    "NoHighGate",         \* a grant does not look at high pressure
    "StartingIsEnded",    \* after a restart a row still starting counts as ended
    "NoBudgetGate",       \* a grant does not look at the account's budget
    "NoReask",            \* a requester waiting through a restart does not ask again
    "NoReclaim",          \* after a restart no row is read again
    "NoFence",            \* a wrapper runs without taking the fence; an owner settles without it
    "EndByPost",          \* the native wrapper's end is read from its post, not its process
    "GrantAfterCaller",   \* a grant does not look at whether the caller is gone
    "NoCallerDeadline",   \* a call carries no deadline: one read after its caller went is taken as waiting
    "BarredSkipsQueue",   \* pressure that bars a request refuses it at once, and its requester asks again
    "NoDrain",            \* a stop's drain refuses nothing: the listener stops with wrappers queued
    "ReopenAtStart",      \* the drain's child waits for its reopen's answer at its start (F-739)
    "ReopenReverts",      \* a busy store at the reopen puts the drain back, as before F-756
    "NoWatch",            \* the plug does not watch the Scheduler: after a restart it neither asks again nor answers
    "StopRefuses",        \* a stop and a lost Scheduler end a waiting wrapper (75), as before F-412
    "NewKey",             \* a wrapper asks again under a new id: its lease and its place are not looked for
    "NoFirst",            \* a wrapper asks again with no first ask time: it is queued as the newest
    "NoUnknownBound",     \* an owner's unknown answers are never counted: a dead holder's lease stays
    "LongOutage",         \* the owner of live work answers unknown for as long as the bound
    "SweepInMemory",      \* the sweep asks only about the rows at this run's start and its own grants
    "NoKeepBound",        \* a wait that ends keeps its place however often it was kept before
    "PlaceTwice",         \* a place taken stays: a second request under the key takes it too
    "OwnFirst",           \* a request asked again is ordered by the wrapper's own first ask, rows unread
    "TrustCarried",       \* a carried stamp and count are taken whatever the rows say
    "TakeLater",          \* an ask again takes a kept place first asked after it, at its own stamp
    "AnyClass",           \* a request of another class under the key takes the place (F-607)
    "PlaceInMemory",      \* a restart or a stop loses a place not yet taken (F-607)
    "PoolDropsPlace",     \* a pool run's request carries no place key (F-653)
    "LandingStarves",     \* a landing always ranks first: no heavy run's turn (F-648)
    "CpuCutsAged",        \* the cpu line bars a heavy run however long it waited (F-648)
    "AwayCounts",         \* a landing granted on another host counts in the streak here (F-661)
    "TurnBeside",         \* a heavy run waiting beside a landing's lease has the turn (F-648)
    "PoolIgnoresReserve", \* a pool grant on this workstation does not read the landings' kept unit (F-672)
    "TurnHoldsReserve",   \* the turn holds back a landing that fits in the kept unit (F-672)
    "KeptPassesTurn",     \* with a kept unit, the turn holds no landing back (F-672)
    "KeptForAny",         \* a grant takes every class as one the kept unit serves (F-970)
    "KeptForLanding",     \* a grant takes a served delegate as not served (F-970)
    "TurnHoldsServed",    \* the turn holds back a served delegate that fits in the kept unit (F-970)
    "RestartResetsStreak", \* a restart reads no landing granted before it in the streak (F-675)
    "HoldsFullShare",     \* a waiting request holds a slot the reserve keeps it from taking (F-676)
    "TwoChecks",          \* a long run that is not a landing is not checked against both reserves (F-680)
    "LandingTakesShort",  \* a long landing does not read the short runs' reserve (F-680)
    "NoRoomCheck",        \* the reserves may keep every slot: two slots, both kept (F-680)
    "PoolAlwaysLong",     \* a pool grant on this workstation is long whatever its estimate (F-747)
    "NoEstimateShort",    \* a request with no estimate is taken as short (F-747)
    "LendsPastLanding",   \* a loan does not read the landings that wait (F-1101)
    "LendsToLong",        \* a loan does not read the run's estimate (F-1101)
    "LendsSecond",        \* a short run takes a loan beside another and with an ordinary slot free (F-1101)
    "FreedToHeavy",       \* a landing waiting for a lent slot takes and holds no other slot (F-1101)
    "LoanTakesTurn",      \* a loan moves the rotation and ends every streak (F-1101)
    "KeptRefused",        \* a kept place is refused at the queue's bound, as before F-765
    "AnyPlacePasses",     \* any ask passes the bound while some place is kept (F-765)
    "OneKeyBound"         \* the queue's bound is taken as QueueBound plus one (F-765)
}

ASSUME Break \in Breaks
ASSUME Shape \in {"Safety", "Mains", "Liveness", "Hold", "Fence", "Native", "Barred", "Drain", "Restart",
                  "Gone", "Place", "Chain", "PlaceStop", "PlaceCrash", "Requeue", "Pool", "Turn",
                  "TurnFree", "TurnPool", "Streak", "TurnRestart", "Reserve", "ReserveTurn",
                  "ReserveMain", "ReserveClasses", "ReserveClassesTurn", "Reserves", "ReservesLand",
                  "ReservesPool", "Reopen", "PlaceBound"} \cup
                 {"Lend", "LendLong", "LendTurn", "LendBoth"}
ASSUME QueueBound \in Nat \ {0} /\ MaxWait \in Nat \ {0} /\ MaxCrashes \in Nat

Main == 1
Landing == 2
Delegate == 3
Heavy == 4
Classes == {Main, Landing, Delegate, Heavy}

\* The shapes with a slot kept for landings (F-672), and those with a slot
\* kept for short runs on the same pool too (F-680, F-747).
Both == {"Reserves", "ReservesLand", "ReservesPool", "LendBoth"}
\* Those whose kept slot is lent to a short heavy run (F-1101).
Lending == Shape \in {"Lend", "LendLong", "LendTurn", "LendBoth"}
Classed == {"ReserveClasses", "ReserveClassesTurn"}
Reserving == {"Reserve", "ReserveTurn", "ReserveMain", "Lend", "LendLong", "LendTurn"}
             \cup Classed \cup Both

Resources == {"seat", "slot", "lock"}
Need(seat, slot, lock) == [seat |-> seat, slot |-> slot, lock |-> lock]

\* Each request by id: its class, the module that asks, its account, and the
\* units of each resource it needs. A landing needs a slot and the lock.
Table ==
    CASE Shape = "Safety" ->
           << [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 1)],
              [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)] >>
      [] Shape = "Mains" ->
           << [class |-> Main,    module |-> 1, account |-> "a1", units |-> Need(1, 0, 0)],
              [class |-> Delegate, module |-> 2, account |-> "a1", units |-> Need(1, 0, 0)] >>
      [] Shape = "Liveness" ->
           << [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 1)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* A delegate, not a heavy run, beside the landings: a heavy run waiting
      \* passed by a landing has its turn (F-648, F-668), so only a delegate is held off.
      [] Shape = "Hold" ->
           << [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 1)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 1)],
              [class |-> Delegate, module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* Two landings, each of its own project (no shared lock), and a heavy
      \* run, on two slots (F-648): the second landing is the one that would pass
      \* the heavy run a second time, past LandingRun 1.
      [] Shape \in {"Turn", "TurnFree"} ->
           << [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* F-661: the first landing is placed on another host by the pool, so it
      \* takes no unit here (Away); the second landing and the heavy run are
      \* this host's, on one slot.
      [] Shape = "TurnPool" ->
           << [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 0, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)] >>
      [] Shape \in {"Fence", "Native", "Drain"} ->
           << [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* Two heavy runs of one module on one slot: the second's place behind the
      \* first, and each caller may go.
      [] Shape \in {"Barred", "Restart"} ->
           << [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* One heavy run whose owner may not answer (F-442).
      \* "Reopen" (F-739): one native heavy run through a drain and its reopen.
      [] Shape \in {"Gone", "Reopen"} ->
           << [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* Three heavy runs of one module on one slot (F-451): in "Place" the first
      \* and third ask under one place key (Keyed), in "Chain" all three, so a
      \* chain of two keeps is possible, one more than MaxKeeps.
      \* "PlaceStop" (F-452) is "Place" with one stop, "PlaceCrash" with one crash.
      \* "Pool" (F-653) is "Place" with the first and third sent to the pool.
      [] Shape \in {"Place", "Chain", "PlaceStop", "PlaceCrash", "Pool"} ->
           << [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "Requeue" (F-607): all three under the key; the first's caller is
      \* killed, the second asks as a delegate, the third is the first asked again.
      [] Shape = "Requeue" ->
           << [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Delegate, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "Streak" (F-668): three landings and a heavy run on one slot, LandingRun 2:
      \* the third landing is the one that would pass the heavy run a third time.
      \* "TurnRestart" (F-675): two landings and a heavy run on one slot, LandingRun
      \* 1, with a restart: the second landing would pass the heavy run again after it.
      [] Shape = "TurnRestart" ->
           << [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)] >>
      [] Shape = "Streak" ->
           << [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "Reserve" (F-672): a heavy run the pool placed on this workstation (WsPool),
      \* a local heavy run, and two landings, each of its own project, on two
      \* slots with one kept: the heavy runs asked first take no kept slot.
      [] Shape = "Reserve" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "ReserveTurn" (F-672): one heavy run and three landings on the same two
      \* slots, the kept slot beside the turn: the second landing passes the heavy
      \* run, and the third fits in the kept slot during its turn, or would pass
      \* it a second time.
      [] Shape = "ReserveTurn" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "ReserveMain" (F-676): a main session that takes a slot, a heavy run and a
      \* landing on the same two slots. Once the heavy run holds the other
      \* classes' one slot, the main session waits for a slot it may not take,
      \* and must not hold the kept slot from the landing.
      [] Shape = "ReserveMain" ->
           << [class |-> Main,    module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "ReserveClasses" (F-970): two heavy runs, a landing and a delegate the kept
      \* slot serves (KeptFor), on the same two slots.
      [] Shape = "ReserveClasses" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Delegate, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "ReserveClassesTurn" (F-970): the second landing passes the heavy run, whose
      \* turn is then owed, and the delegate asks for the kept slot during it.
      [] Shape = "ReserveClassesTurn" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Delegate, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "Reserves" (F-680): two long heavy runs, a short heavy run (ShortReqs) and a
      \* long landing, on three slots, one kept for short runs and one for
      \* landings. The long heavy runs take one slot between them, so the short
      \* run and the landing each find theirs.
      [] Shape = "Reserves" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "ReservesLand" (F-680): a long and a short heavy run and two long landings
      \* on the same three slots. The second landing is past the kept slot: it
      \* may not take the short slot, and it passes the heavy runs in the streak.
      [] Shape = "ReservesLand" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "ReservesPool" (F-747): a long local heavy run, two pool grants this
      \* workstation takes (WsPool), the first estimated short (ShortReqs) and the
      \* second with no estimate (NoEstimate), and a long landing, on the same
      \* three slots. The short pool grant finds the short slot beside the long run.
      [] Shape = "ReservesPool" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 3, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 3, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "Lend" (F-1101): a long heavy run takes the one ordinary slot, a short one
      \* (LendShort) the kept slot, and a second short one and a landing wait.
      [] Shape = "Lend" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 3, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "LendLong" (F-1101): the same with a second long run, which the short one
      \* passes for the loan alone.
      [] Shape = "LendLong" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 3, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "LendTurn" (F-1101): a second landing, past the kept slot.
      [] Shape = "LendTurn" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 3, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "LendBoth" (F-1101): a long heavy run, one long for the short slot and short
      \* for a loan, a short one and a long landing, on three slots as "Reserves".
      [] Shape = "LendBoth" ->
           << [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 2, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Heavy,   module |-> 3, account |-> "a1", units |-> Need(0, 1, 0)],
              [class |-> Landing, module |-> 1, account |-> "a1", units |-> Need(0, 1, 0)] >>
      \* "PlaceBound" (F-765): five heavy runs of one module that each need two
      \* slots of the one, so none is granted and the queue changes only by asks
      \* and ends. The first and fourth ask under one key, the second and fifth
      \* under another, the third under none (KeyOf).
      [] Shape = "PlaceBound" ->
           [r \in 1..5 |-> [class |-> Heavy, module |-> 1, account |-> "a1", units |-> Need(0, 2, 0)]]

\* "Hold" has two slots: a landing holds the lock and a slot, a second landing
\* waits for the lock, and a delegate must not take the slot it needs.
\* "Turn" and "TurnFree" have two, so two landings could hold at once.
\* "Reserve" and "ReserveTurn" have two, one of them kept for landings.
\* "Reserves", "ReservesLand" and "ReservesPool" have three, one kept for short runs and one
\* for landings; under NoRoomCheck two, both kept.
Capacity == [seat |-> 1,
             slot |-> CASE Shape \in Both -> IF Break = "NoRoomCheck" THEN 2 ELSE 3
                       [] Shape \in {"Hold", "Turn", "TurnFree"} \cup Reserving -> 2
                       [] OTHER -> 1,
             lock |-> 1]
\* The slots kept for landings (F-672): the config's `landing_reserve`, none
\* by default; the reserving shapes check 1.
LandingReserve == IF Shape \in Reserving THEN 1 ELSE 0
\* The classes the kept slots serve (F-970): the config's `classes`, landings
\* alone by default.
KeptFor == IF Shape \in Classed THEN {Landing, Delegate} ELSE {Landing}
\* The slots kept for short runs (F-438, F-680): the config's `short:`, none
\* by default; the shapes in Both check 1, on the same slots.
ShortReserve == IF Shape \in Both THEN 1 ELSE 0
\* The requests whose estimate is short (F-680); every other is long.
ShortReqs == CASE Shape = "Reserves" -> {3}
               [] Shape = "ReservesLand" -> {2}
               [] Shape = "ReservesPool" -> {2}
               [] Shape = "LendBoth" -> {3}
               [] OTHER -> {}
\* The requests whose estimate is under the loan's own bound (F-1101).
LendShort == CASE Shape = "Lend" -> {2, 3}
               [] Shape = "LendLong" -> {3}
               [] Shape = "LendTurn" -> {2}
               [] Shape = "LendBoth" -> {2, 3}
               [] OTHER -> {}
\* The requests whose key has no times and that declare no bound (F-747): no
\* estimate, so long.
NoEstimate == IF Shape = "ReservesPool" THEN {3} ELSE {}
\* The configuration's check (F-680): the two reserves together leave a long
\* run that is not a landing at least one slot. The Scheduler refuses any
\* other at its start; under NoRoomCheck it does not.
RoomLeft == ShortReserve + LandingReserve < Capacity["slot"]
ASSUME RoomLeft \/ Break = "NoRoomCheck"
\* Whether the queue is served before time passes (F-648): in "Turn" `cpu`
\* changes, in "TurnFree" `free`, each with the turn; two shapes keep each small.
\* "TurnPool" (F-661), "Streak" (F-668) and "TurnRestart" (F-675) have one slot
\* here, and neither changes.
\* The landing grants in a row a heavy run waits through (F-668): the
\* config's, 2 by default; "Streak" checks 2 and the other shapes 1.
LandingRun == IF Shape = "Streak" THEN 2 ELSE 1
Turning == Shape \in {"Turn", "TurnFree", "TurnPool", "Streak", "TurnRestart"} \cup Reserving
\* A request the pool placed on another host (F-661): its lease is a row of
\* this table, as the code's is, and holds none of this host's units.
Away(r) == Shape = "TurnPool" /\ r = 1
\* A request the pool placed on this workstation (F-619, F-672): its lease
\* takes a slot from the same ledger as a local heavy run's.
WsPool(r) == (Shape = "Reserve" /\ r = 1) \/ (Shape = "ReservesPool" /\ r \in {2, 3})

Reqs == 1..Len(Table)

\* Whether the host's wrapper and fence are in the shape.
Hosted == Shape = "Fence"
\* Whether the requester is the native wrapper, its process the holder.
Native == Shape \in {"Native", "Drain", "Restart", "Reopen"}
\* Whether the tree stops once, draining first (F-340, shape "Drain").
Stopping == Shape \in {"Drain", "Restart", "PlaceStop", "Reopen"}
\* Whether each start of the drain's child sends a reopen (F-739, shape "Reopen").
Reopening == Shape = "Reopen"
\* Whether a caller may go while it waits (shape "Barred").
CallersGo == Shape \in {"Barred", "Restart", "Place", "Chain", "PlaceStop", "Requeue", "Pool"}
\* Whether a call waits in the scheduler's mailbox before it is read (F-306):
\* only where its caller may go meanwhile.
Split == Shape = "Barred"
\* Whether a request carries its first ask time (F-412, shape "Restart").
Stamped == Shape \in {"Restart", "Place", "Chain", "PlaceStop", "PlaceCrash", "Requeue", "Pool", "PlaceBound"}
\* The requests that ask under the place key (F-451), and the most times one
\* request's stamp may have been kept before its own ended wait keeps none.
Keyed == CASE Shape \in {"Place", "PlaceStop", "PlaceCrash", "Pool"} -> {1, 3}
           [] Shape \in {"Chain", "Requeue"} -> {1, 2, 3}
           [] Shape = "PlaceBound" -> {1, 2, 4, 5}
           [] OTHER -> {}
\* The keyed requests sent to the pool (F-653): their wrapper's key reaches the
\* Scheduler on their job's lease request. The requests whose request names
\* the key: every keyed one, but a pooled one under PoolDropsPlace.
Pooled == IF Shape = "Pool" THEN Keyed ELSE {}
Carried == {r \in Keyed : r \notin Pooled \/ Break # "PoolDropsPlace"}
\* Whether a wrapper asking again may send any stamp and count (F-452).
Forges == Shape = "PlaceStop"
\* The callers that may go in a placing shape (CallerGone): in "Requeue"
\* only the first, the run its builder stops.
Goers == CASE Shape = "PlaceStop" -> {}
           [] Shape = "Requeue" -> {1}
           [] OTHER -> Keyed
\* The places a shape keeps (F-451), the rest of the environment fixed there.
Placing == Shape \in {"Place", "Chain", "PlaceStop", "PlaceCrash", "Requeue", "Pool", "PlaceBound"}
MaxKeeps == 1
\* The larger bound slow/Schedule_ChainTwo checks (`MaxKeeps <- KeepsTwo`):
\* a chain of three keyed runs reaches it.
KeepsTwo == 2
\* No place kept: `from` 0 names no request.
NoPlace == [has |-> FALSE, at |-> 0, kept |-> 0, from |-> 0]
\* The place keys (F-765): two in shape "PlaceBound", one elsewhere, and the
\* key a keyed request asks under. Each key keeps its own place.
PlaceKeys == IF Shape = "PlaceBound" THEN {1, 2} ELSE {1}
KeyOf(r) == IF Shape = "PlaceBound" /\ r \in {2, 5} THEN 2 ELSE 1
NoPlaces == [k \in PlaceKeys |-> NoPlace]
\* A key's requester asks one run at a time (F-765, shape "PlaceBound"): a
\* builder's runs under one worktree and command follow each other.
OneAsks == Shape = "PlaceBound"
\* In shape "PlaceBound" (F-765) the queue changes by asks and ends alone: no
\* run is granted, so no work ends (WorkEnds), and the runs first ask in the
\* order of their ids, which keeps the shape small. The ids are the roles: a
\* wait that ends under each key, one with no key that fills, then the asks
\* again under each key.
Bounding == Shape = "PlaceBound"
\* Whether the owner may answer unknown (F-442, shape "Gone"). The bound is
\* in the sweep's asks; the owner's outage for live work is shorter, but
\* under LongOutage.
Unread == Shape = "Gone"
UnknownBound == 2
Outage == 1
Accounts == {Table[r].account : r \in Reqs}
NModules == LET ms == {Table[r].module : r \in Reqs} IN CHOOSE m \in ms : \A k \in ms : k <= m

\* "retry": a stop or a Scheduler lost told the wrapper to ask again (F-412);
\* "gone": the wrapper was ended so, with nothing run (only under StopRefuses).
Answers == {"idle", "asking", "queued", "granted", "refused", "retry", "gone"}

VARIABLES
    leases,     \* durable: the rows, by id, [req, units, n (ghost: its releases), seen, held (ghost), lent]
                \* (F-675: the heavy runs a landing's grant passed, Seen and HeldPast;
                \* F-1101: whether it is a loan of a kept slot)
    queue,      \* in memory: class -> its queued requests, in the order they came
    rot,        \* in memory: class -> the module whose turn it is
    wait,       \* in memory: r -> the ticks left before its deadline, while queued
    pending,    \* in memory: r -> the answer owed to its requester: "none", "queued", "granted", "refused",
                \* "retry" or "gone"
    monitored,  \* in memory: the lease ids whose holder this run monitors
    ans,        \* the requester's: r -> the last answer it read ("asking" before any)
    work,       \* the owner's row of the work r admits: "starting", "live" or "ended"
    run,        \* the host's: r's wrapper: "none", "sent", "running", "done" or "fenced";
                \* a native wrapper's process: "none" (alive, not running the command),
                \* "running", "done" (ended and posted its end) or "killed" (ended unposted)
    fence,      \* the host's: r's fence: "none", "set" (holds its lease id), "taken" or "revoked"
    pressure,   \* environment: "ok", "high" or "severe"
    budgetOk,   \* environment: account -> its budget has room
    crashes,    \* the restarts so far
    caller,     \* the requester's: r -> "waits", or "gone" (its deadline passed, or it died)
    before,     \* ghost: r -> the requests whose requesters waited when r was first taken
    inbox,      \* in memory: r -> its call in the scheduler's mailbox: "none" or "sent"
    late,       \* ghost: r -> its call was read after its caller had gone
    draining,   \* in memory: a stop's drain has begun (F-340)
    reopen,     \* the drain's child's reopen: "none", "sent" (in the Scheduler's mailbox), "landed"
                \* (read, until the next drain, F-756), or
                \* "failed" (under ReopenAtStart its start failed waiting for it, F-739)
    stops,      \* the stops so far
    cut,        \* ghost: r -> the Scheduler held it queued when the listener stopped
    firstAsk,   \* the requester's: r -> the stamp it is ordered by, which its asks carry (F-412):
                \* its first ask's, or the place's it took (F-451); durable in its rows
    reading,    \* environment: r -> whether its owner can read its work now: "known" or "unknown"
    unknownFor, \* durable: r -> the owner's answers in a row about r's lease that were unknown
    place,      \* durable: key -> the place kept under it (F-451, F-765): its stamp, its count, its request
    kept,       \* the request's: r -> how many times its stamp was kept before it asked; carried and
                \* durable in its rows as firstAsk is (F-452)
    keptFrom,   \* durable: r -> the request whose place r took, or 0: that row's `taken_by` (F-452)
    own,        \* the wrapper's: r -> the stamp of its own first ask, which its wait runs from (F-452)
    boot,       \* in memory: the rows at this run's start, read only under RestartResetsStreak (F-675)
                \* and SweepInMemory (F-706)
    cpu,        \* environment: `high` comes from the cpu line alone (F-648)
    free        \* environment: free memory, "plenty", "under40" or "under20" (F-648)

vars == <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure, budgetOk,
          crashes, caller, before, inbox, late, draining, reopen, stops, cut, firstAsk, reading, unknownFor,
          place, kept, keptFrom, own, boot, cpu, free>>

\* What only the stop's steps change: every other step keeps it. Only an ask
\* changes the first ask time (Stamps). Only the sweep's own steps, the
\* environment's reading change the sweep's count (F-442).
drainVars == <<draining, stops, cut>>
goneVars == <<reading, unknownFor>>
\* Only the environment changes `cpu` and `free` (F-648), and only a restart
\* or a stop changes `boot` (F-675, F-706).
turnVars == <<boot, cpu, free>>
Kept(A) == A /\ UNCHANGED <<draining, reopen, stops, cut, firstAsk, reading, unknownFor, place, kept, keptFrom, own>>
             /\ UNCHANGED turnVars
Stamps(A) == A /\ UNCHANGED <<draining, reopen, stops, cut, reading, unknownFor>> /\ UNCHANGED turnVars
\* Only a queued request's end at its wait keeps a place (F-451, Expire).
Ends(A) == A /\ UNCHANGED <<draining, reopen, stops, cut, firstAsk, reading, unknownFor, kept, keptFrom, own>>
           /\ UNCHANGED turnVars
\* A grant (Insert) writes the heavy runs a landing passed in its row (F-675).
Grants(A) == A /\ UNCHANGED <<draining, reopen, stops, cut, firstAsk, reading, unknownFor, place, kept, keptFrom,
                              own, boot, cpu, free>>
\* The environment's pressure and free memory (F-648).
Felt(A) == A /\ UNCHANGED <<draining, reopen, stops, cut, firstAsk, reading, unknownFor, place, kept, keptFrom,
                            own, boot>>

-----------------------------------------------------------------------------
(* Reading the state *)

Ids == 1..Len(leases)
Released(i) == leases[i].n > 0
HasLease(r) == \E i \in Ids : leases[i].req = r

\* The units of x held by the unreleased leases among ids I.
HeldIn(x, I) ==
    LET f[k \in 0..Len(leases)] ==
          IF k = 0 THEN 0
          ELSE f[k - 1] + (IF k \in I /\ ~Released(k) THEN leases[k].units[x] ELSE 0)
    IN f[Len(leases)]

Held(x) == HeldIn(x, Ids)

InQueue(r) == \E k \in 1..Len(queue[Table[r].class]) : queue[Table[r].class][k] = r
Queued == {r \in Reqs : InQueue(r)}
Remove(s, r) == SelectSeq(s, LAMBDA q : q # r)

\* r placed by its first ask's stamp t, after every request first asked no
\* later (F-412): a queue is in the order its requests first asked. Where
\* nothing is stamped every stamp is 0, and r goes last.
Place(s, r, t) ==
    LET n == Cardinality({k \in 1..Len(s) : firstAsk[s[k]] <= t})
    IN  SubSeq(s, 1, n) \o <<r>> \o SubSeq(s, n + 1, Len(s))

\* A landing holds a lease on this host now (F-661), which free memory's 40%
\* line reads; under AwayCounts a lease on any host counts.
LandingHere ==
    \E i \in Ids : ~Released(i) /\ Table[leases[i].req].class = Landing /\ ~Away(leases[i].req)
LandingHolds ==
    IF Break = "AwayCounts"
    THEN \E i \in Ids : ~Released(i) /\ Table[leases[i].req].class = Landing
    ELSE LandingHere
HeavyWaits == \E h \in Queued : Table[h].class = Heavy
\* The units of x the unreleased leases of the requests P names hold.
HeldBy(x, P(_)) ==
    LET f[k \in 0..Len(leases)] ==
          IF k = 0 THEN 0
          ELSE f[k - 1] + (IF ~Released(k) /\ P(leases[k].req) THEN leases[k].units[x] ELSE 0)
    IN f[Len(leases)]
\* The kinds of lease the shares count (F-680, F-970): long runs, runs of a
\* class the kept slots serve, runs of any other, long ones of these, and
\* short runs.
IsLong(r) == r \notin ShortReqs
IsServed(r) == Table[r].class \in KeptFor
NotServed(r) == ~IsServed(r)
LongOther(r) == IsLong(r) /\ NotServed(r)
IsShort(r) == r \in ShortReqs
\* Whether the grant takes r as short (F-747): the lease's row keeps it, and
\* the shares count each lease by it. By its estimate alone, a pool grant on
\* this workstation's as a local run's. Under PoolAlwaysLong a pool grant
\* here is long; under NoEstimateShort a request with no estimate is short.
TakenShort(r) ==
    \/ IsShort(r) /\ ~(Break = "PoolAlwaysLong" /\ WsPool(r))
    \/ Break = "NoEstimateShort" /\ r \in NoEstimate
TakenLong(r) == ~TakenShort(r)
\* Whether the grant takes r as a run the kept slots do not serve (F-970): by
\* its class. Under KeptForAny it takes none so; under KeptForLanding every
\* run that is not a landing.
TakenOther(r) ==
    CASE Break = "KeptForAny" -> FALSE
      [] Break = "KeptForLanding" -> Table[r].class # Landing
      [] OTHER -> NotServed(r)
TakenLongOther(r) == TakenLong(r) /\ TakenOther(r)
\* r holds a kept slot as a loan (F-1101), as its row says: it is in no share
\* of the other classes. Ordinary: a run that they do count.
IsLent(r) == Lending /\ \E i \in Ids : leases[i].req = r /\ ~Released(i) /\ leases[i].lent
Ordinary(r) == NotServed(r) /\ ~IsLent(r)
LongOrdinary(r) == LongOther(r) /\ ~IsLent(r)
\* r, of a served class, fits in the kept slots (F-672): the served classes'
\* leases, with it, hold no more than LandingReserve, so it takes no slot
\* another class could take.
InReserve(r) ==
    /\ LandingReserve > 0 /\ IsServed(r)
    /\ HeldBy("slot", IsServed) + Table[r].units["slot"] <= LandingReserve
\* r leaves the kept slots (F-672, F-680): a grant takes a slot only while
\* each share r is in, with it, holds no more than its part of the capacity:
\* the long runs' share the capacity less ShortReserve, the other classes'
\* the capacity less LandingReserve, and the long runs of the other classes
\* the capacity less both. A served run is in no share of the other classes,
\* and a short run in no share of the long runs. With ShortReserve 0 only the
\* second is read, as before. Under TwoChecks the third share is not read;
\* under LandingTakesShort a landing does not read the first.
KeepsReserve(r) ==
    LET u == Table[r].units["slot"]
    IN  /\ (ShortReserve > 0 /\ TakenLong(r) /\ ~(Break = "LandingTakesShort" /\ IsServed(r)))
             => HeldBy("slot", TakenLong) + u <= Capacity["slot"] - ShortReserve
        /\ TakenOther(r) => HeldBy("slot", LAMBDA q : TakenOther(q) /\ ~IsLent(q)) + u <= Capacity["slot"] - LandingReserve
        /\ (ShortReserve > 0 /\ TakenLongOther(r) /\ Break # "TwoChecks")
             => HeldBy("slot", LAMBDA q : TakenLongOther(q) /\ ~IsLent(q)) + u <= Capacity["slot"] - ShortReserve - LandingReserve
\* r, a short run, fits in the short slots (F-680): the short runs' leases,
\* with it, hold no more than ShortReserve.
InShort(r) ==
    /\ ShortReserve > 0 /\ IsShort(r)
    /\ HeldBy("slot", IsShort) + Table[r].units["slot"] <= ShortReserve
\* r fits in the kept slots, but for the slots of them that are lent (F-1101).
WaitsLent(r) ==
    /\ Lending /\ InReserve(r)
    /\ HeldBy("slot", IsServed) + HeldBy("slot", IsLent) + Table[r].units["slot"] > LandingReserve
\* No heavy run was granted after row i (F-675): a heavy grant ends a streak,
\* but a loan does not (F-1101).
SinceHeavy(i) ==
    \A j \in (i + 1)..Len(leases) :
        Table[leases[j].req].class # Heavy \/ (leases[j].lent /\ Break # "LoanTakesTurn")
\* h's streak, as the Scheduler reads it in the rows (F-668, F-675): the
\* landing grants here since the last heavy grant that came after h's first
\* ask. Under RestartResetsStreak only the rows of this run count.
Passes(h) ==
    Cardinality({i \in Ids : h \in leases[i].seen /\ SinceHeavy(i)
                             /\ (Break = "RestartResetsStreak" => i > boot)})
\* The landing grants here since the last heavy grant while h was queued
\* here (the ghost `held`): what HeavyServed bounds.
PassesHeld(h) == Cardinality({i \in Ids : h \in leases[i].held /\ SinceHeavy(i)})
\* A heavy run's turn (F-668): a heavy run queued here was passed by
\* LandingRun landings: no landing is granted until a heavy run is. Under
\* TurnBeside, F-648's turn: a heavy run waiting beside a landing's lease has
\* it too.
TurnDue == \E h \in Queued : Table[h].class = Heavy /\ Passes(h) >= LandingRun
TurnOwed == TurnDue \/ (Break = "TurnBeside" /\ HeavyWaits /\ LandingHolds)
\* The design holds a landing back for the turn; under LandingStarves the
\* grant does not, and the landing holds its units as before. A landing that
\* fits in the kept slots is held back from none (F-672): no heavy run could
\* take them. Under TurnHoldsReserve it is; under KeptPassesTurn a kept slot
\* turns the turn off.
TurnBars(r) ==
    /\ Table[r].class = Landing \/ (Break = "TurnHoldsServed" /\ IsServed(r))
    /\ TurnOwed
    /\ ~InReserve(r) \/ Break \in {"TurnHoldsReserve", "TurnHoldsServed"}
    /\ ~(Break = "KeptPassesTurn" /\ LandingReserve > 0)
HeldBack(r) ==
    \/ TurnBars(r) /\ Break # "LandingStarves"
    \/ Break = "FreedToHeavy" /\ WaitsLent(r)
\* r, queued, waited half its deadline or more (its timer counts down).
Aged(r) == InQueue(r) /\ wait[r] > 0 /\ 2 * wait[r] <= MaxWait
\* `high` from the cpu line alone does not bar a heavy run so aged.
CpuPass(r) == cpu /\ Table[r].class = Heavy /\ Aged(r)
\* Free memory holds a heavy run: under 20%, or under 40% beside a landing.
MemBars(r) == Table[r].class = Heavy /\ (free = "under20" \/ (free = "under40" /\ LandingHolds))

\* The units of x the waiting requests of a class higher than c need: the next
\* free units, which they hold. A landing the turn holds back holds none. With
\* a slot kept for landings (F-676), a request that does not leave the kept
\* slots (~KeepsReserve) holds no slot: it could not take one, and holding it
\* would keep a kept slot from a landing. The same holds for each of the
\* three shares (F-680): a long request whose share is full holds no short
\* slot. Under HoldsFullShare it holds it.
HoldsUnit(k, x) ==
    \/ x # "slot" \/ (LandingReserve = 0 /\ ShortReserve = 0) \/ KeepsReserve(k)
    \/ Break = "HoldsFullShare"
HigherNeed(x, c) ==
    LET f[k \in 0..Len(Table)] ==
          IF k = 0 THEN 0
          ELSE f[k - 1] + (IF InQueue(k) /\ Table[k].class < c /\ ~HeldBack(k) /\ HoldsUnit(k, x)
                           THEN Table[k].units[x] ELSE 0)
    IN f[Len(Table)]

\* r is the unit that kept the place (F-607): the same module and class as
\* the request whose wait ended (the key is one). Under AnyClass any class.
SameUnit(r) ==
    /\ Table[r].module = Table[place[KeyOf(r)].from].module
    /\ Table[r].class = Table[place[KeyOf(r)].from].class \/ Break = "AnyClass"

\* r's units fit beside the held ones and those its higher classes hold.
Leaves(r, held(_)) ==
    \A x \in Resources : held(x) + Table[r].units[x] + HigherNeed(x, Table[r].class) <= Capacity[x]

\* The design's own reading of whether r may be granted now: its units fit,
\* and it leaves the landings' kept slots (F-672).
Fits(r) == Leaves(r, Held) /\ KeepsReserve(r)
\* A request the kept slots serve waits for a slot here (F-1101): a landing, or
\* a delegate they serve, whatever holds it.
ServedWaits ==
    \E q \in Queued : IsServed(q) /\ caller[q] = "waits" /\ Table[q].units["slot"] > 0
\* The grant may lend heavy run r a kept slot (F-1101). A run long by the short
\* reserve's bound still leaves the short slots.
MayLend(r) ==
    LET u == Table[r].units["slot"]
    IN  /\ Lending /\ Table[r].class = Heavy
        /\ r \in LendShort \/ Break = "LendsToLong"
        /\ ~ServedWaits \/ Break = "LendsPastLanding"
        /\ \/ ~Fits(r) /\ HeldBy("slot", IsLent) + u <= LandingReserve
           \/ Break = "LendsSecond"
        /\ (ShortReserve > 0 /\ TakenLong(r))
             => HeldBy("slot", TakenLong) + u <= Capacity["slot"] - ShortReserve
        /\ Leaves(r, Held) \/ (Break = "LendsPastLanding" /\ Held("slot") + u <= Capacity["slot"])
\* A landing passes `severe` too: a memory stall never refuses it (F-648).
SevereBars(r) == pressure = "severe" /\ Table[r].class \notin {Main, Landing}
HighBars(r) == pressure = "high" /\ Table[r].class = Heavy /\ ~CpuPass(r)
Admitted(r) == /\ ~SevereBars(r) /\ ~HighBars(r) /\ budgetOk[Table[r].account]
               /\ ~MemBars(r) /\ ~TurnBars(r)
CanGrant(r) == Fits(r) /\ Admitted(r)

\* The grant's reading, with a guard removed under a Break.
GrantFits(r) ==
    CASE Break = "NoCapacityCheck" -> TRUE
      [] Break = "CountInMemory" -> Leaves(r, LAMBDA x : HeldIn(x, monitored))
      [] Break = "NoHold" ->
           \A x \in Resources : Held(x) + Table[r].units[x] <= Capacity[x]
      [] Break = "Piecemeal" ->
           \E x \in Resources : Table[r].units[x] > 0 /\ Held(x) + Table[r].units[x] <= Capacity[x]
      [] Break = "PoolIgnoresReserve" /\ WsPool(r) -> Leaves(r, Held)
      [] OTHER -> Fits(r) \/ MayLend(r)

\* What the grant takes: all of r's units, or under Piecemeal what is free now.
Taken(r) ==
    IF Break = "Piecemeal"
    THEN [x \in Resources |-> IF Held(x) + Table[r].units[x] <= Capacity[x]
                              THEN Table[r].units[x] ELSE 0]
    ELSE Table[r].units

GrantAdmits(r) ==
    /\ \/ ~HighBars(r) /\ ~(Break = "CpuCutsAged" /\ pressure = "high" /\ Table[r].class = Heavy)
       \/ Break = "NoHighGate"
    /\ ~SevereBars(r) \/ Break = "NoSevereGate"
    /\ budgetOk[Table[r].account] \/ Break = "NoBudgetGate"
    /\ ~MemBars(r)
    /\ ~HeldBack(r)

CanInsert(r) == GrantFits(r) /\ GrantAdmits(r)

\* A waiting request of a higher class that could be granted now.
HigherWaits(r) == \E q \in Queued : Table[q].class < Table[r].class /\ CanInsert(q)

\* r is next in its class: its module comes first in the rotation among the
\* modules with a request that could be granted, and r is that module's first.
NextInClass(r) ==
    LET c == Table[r].class
        E == {q \in Queued : Table[q].class = c /\ CanInsert(q)}
        d(q) == (Table[q].module - rot[c] + NModules) % NModules
        at(q) == CHOOSE k \in 1..Len(queue[c]) : queue[c][k] = q
    IN  /\ \A q \in E : d(r) <= d(q)
        /\ \A q \in E : Table[q].module = Table[r].module => at(r) <= at(q)

-----------------------------------------------------------------------------
(* The scheduler *)

Init ==
    /\ leases = <<>>
    /\ queue = [c \in Classes |-> <<>>]
    /\ rot = [c \in Classes |-> 1]
    /\ wait = [r \in Reqs |-> 0]
    /\ pending = [r \in Reqs |-> "none"]
    /\ monitored = {}
    /\ ans = [r \in Reqs |-> "idle"]
    /\ work = [r \in Reqs |-> "starting"]
    /\ run = [r \in Reqs |-> "none"]
    /\ fence = [r \in Reqs |-> "none"]
    /\ pressure = "ok"
    /\ budgetOk = [a \in Accounts |-> TRUE]
    /\ crashes = 0
    /\ caller = [r \in Reqs |-> "waits"]
    /\ before = [r \in Reqs |-> {}]
    /\ inbox = [r \in Reqs |-> "none"]
    /\ late = [r \in Reqs |-> FALSE]
    /\ draining = FALSE
    /\ reopen = "none"
    /\ stops = 0
    /\ cut = [r \in Reqs |-> FALSE]
    /\ firstAsk = [r \in Reqs |-> 0]
    /\ reading = [r \in Reqs |-> "known"]
    /\ unknownFor = [r \in Reqs |-> 0]
    /\ place = NoPlaces
    /\ kept = [r \in Reqs |-> 0]
    /\ keptFrom = [r \in Reqs |-> 0]
    /\ own = [r \in Reqs |-> 0]
    /\ boot = 0
    /\ cpu = FALSE
    /\ free = "plenty"

\* The owner's answer about r's work (F-442): unknown while it cannot read it,
\* which for live work lasts at most Outage answers in a row (but under
\* LongOutage); else "ended", or "live" for work starting or live. Only a
\* failing read is this unknown: a fixed answer (a key not the owner's, as
\* after a host's name changed) counts toward no bound, so it is not here.
Owner(r) ==
    IF /\ reading[r] = "unknown"
       /\ work[r] = "ended" \/ unknownFor[r] < Outage \/ Break = "LongOutage"
    THEN "unknown"
    ELSE IF work[r] = "ended" THEN "ended" ELSE "live"

\* r's requester still waits for a lease: it asked, holds none, was not
\* refused, and has not gone.
Waits(r) ==
    /\ ans[r] \in {"asking", "queued", "retry"} /\ pending[r] # "refused"
    /\ caller[r] = "waits" /\ ~HasLease(r)

\* The scheduler decides r's first answer at once: the lease r already has;
\* refused for a spent budget or a full queue; or queued, with its deadline
\* started, barred by pressure or not. Under NotIdempotent the lease is not
\* looked for; under RefuseBeforeLookup it is looked for last. While a
\* stop drains (F-340) a request that would queue is answered `retry`
\* (F-412; under StopRefuses refused `stopping`, "gone"), but under NoDrain.
\* A request is queued by its stamp `t` (Place). Under
\* BarredSkipsQueue a request pressure bars is refused for it and holds no
\* place: its requester asks again later, as an app's poll does (modeled as
\* no answer owed, so it may Reask). `fresh`: the request is taken as a new
\* id's (NewKey), so its lease is not looked for. `ok`: the stamp and count
\* it carries are the rows' (F-452, Accepts); else it is refused
\* `place_unknown`, after its lease is looked for. `held`: the request takes
\* a kept place in this ask, or its id took one (F-765): a full queue does
\* not refuse it, and every other refusal stays (KeptPasses).
StopAnswer == IF Break = "StopRefuses" THEN "gone" ELSE "retry"

Decide(r, fresh, t, ok, held) ==
    LET c == Table[r].class
        stop == draining /\ Break # "NoDrain"
        refused == ~budgetOk[Table[r].account] \/ (Len(queue[c]) >= QueueBound /\ ~held)
        barred == Break = "BarredSkipsQueue" /\ (SevereBars(r) \/ HighBars(r))
        found == HasLease(r) /\ Break # "NotIdempotent" /\ ~fresh
        answer(a) == pending' = [pending EXCEPT ![r] = a] /\ UNCHANGED <<queue, wait>>
    IN  IF found /\ Break # "RefuseBeforeLookup" THEN answer("granted")
        ELSE IF ~ok THEN answer("refused")
        ELSE IF stop THEN answer(StopAnswer)
        ELSE IF refused THEN answer("refused")
        ELSE IF found THEN answer("granted")
        ELSE IF barred THEN UNCHANGED <<queue, wait, pending>>
        ELSE /\ queue' = [queue EXCEPT ![c] = Place(@, r, t)]
             /\ wait' = [wait EXCEPT ![r] = MaxWait]
             /\ pending' = [pending EXCEPT ![r] = "queued"]

\* The requester's call is sent. Where callers go (shape "Barred") it waits
\* in the scheduler's mailbox until Receive, and its caller may go first
\* (F-306); elsewhere the scheduler decides it in the same step, so those
\* shapes keep their state spaces.
Send(r, fresh, t, ok, held) ==
    IF Split
    THEN inbox' = [inbox EXCEPT ![r] = "sent"] /\ UNCHANGED <<queue, wait, pending, late, before>>
    ELSE Decide(r, fresh, t, ok, held) /\ UNCHANGED <<inbox, late, before>>

\* Whether r's ask passes a full queue (F-765): it takes a kept place in this
\* ask (`takes`), or its id took one. Under KeptRefused none passes, as
\* before F-765; under AnyPlacePasses any ask does while some place is kept.
KeptPass(r, takes) ==
    CASE Break = "KeptRefused" -> FALSE
      [] Break = "AnyPlacePasses" -> takes \/ keptFrom[r] # 0 \/ \E k \in PlaceKeys : place[k].has
      [] OTHER -> takes \/ keptFrom[r] # 0

\* A requester asks for the first time, its owner's row written `starting`.
\* In shapes "Restart" and "Place" its ask is stamped after every earlier
\* first ask (`own`, the wrapper's). Under the place key while a place is
\* kept (F-451) it takes that place's stamp and count, one more, and the
\* place goes (but under PlaceTwice); the take is written in the ended
\* request's row (`keptFrom`, F-452). Its deadline still starts now
\* (Decide). It takes it only when it is queued: a full queue no longer
\* refuses it (F-765; under KeptRefused it does), and in "PlaceStop" a
\* stop's drain refuses it. Under OneAsks it asks once no other request of
\* its key waits.
Ask(r) ==
    LET k == KeyOf(r)
        takes == /\ r \in Carried /\ place[k].has /\ SameUnit(r)
                 /\ Len(queue[Table[r].class]) < QueueBound \/ Break # "KeptRefused"
                 /\ ~(draining /\ Break # "NoDrain")
        mine == IF Stamped THEN Cardinality({q \in Reqs : ans[q] # "idle"}) + 1 ELSE 0
        t == IF takes THEN place[k].at ELSE mine
    IN
    /\ ans[r] = "idle" /\ work[r] = "starting" /\ run[r] = "none"
    /\ OneAsks /\ r \in Keyed => \A q \in Keyed \ {r} : KeyOf(q) = k => ~Waits(q)
    /\ Bounding => \A q \in Reqs : q < r => ans[q] # "idle"
    /\ ans' = [ans EXCEPT ![r] = "asking"]
    /\ firstAsk' = [firstAsk EXCEPT ![r] = t]
    /\ own' = [own EXCEPT ![r] = mine]
    /\ IF takes
       THEN /\ kept' = [kept EXCEPT ![r] = place[k].kept + 1]
            /\ keptFrom' = [keptFrom EXCEPT ![r] = place[k].from]
            /\ place' = IF Break = "PlaceTwice" THEN place ELSE [place EXCEPT ![k] = NoPlace]
       ELSE UNCHANGED <<place, kept, keptFrom>>
    /\ Send(r, FALSE, t, TRUE, KeptPass(r, takes))
    /\ UNCHANGED <<leases, rot, monitored, work, run, fence, pressure, budgetOk, crashes, caller>>

\* A requester still waiting after a restart asks again under the same id.
\* Only a restart leaves a waiting requester that the scheduler does not hold
\* (and, under BarredSkipsQueue, a bar of pressure). A caller gone asks no more.
\* A native wrapper's plug asks again only when it watches the Scheduler
\* (F-350): under NoWatch it waits on the one gone.
Unheld(r) ==
    /\ ans[r] \in {"asking", "queued"} /\ work[r] = "starting" /\ run[r] = "none"
    /\ ~InQueue(r) /\ pending[r] = "none" /\ caller[r] = "waits" /\ inbox[r] = "none"

\* The wrapper read `retry` (F-412) and has not gone: its own wait lasts.
Between(r) ==
    /\ ans[r] = "retry" /\ work[r] = "starting" /\ run[r] = "none"
    /\ ~InQueue(r) /\ pending[r] = "none" /\ caller[r] = "waits" /\ inbox[r] = "none"

Watches == ~(Native /\ Break = "NoWatch")

\* What a wrapper asking again carries (F-452): the stamp it is ordered by
\* and its count, which the plug's queued answer gave it, or none (`none`,
\* its own first ask and count 0): the answer was lost between the take and
\* the reply. Under OwnFirst it carries none. Where it Forges, a keyed one
\* may send any other stamp with a count. A count of 0 is no pair: its own
\* first ask is trusted as F-412 trusts it, so a forged one is left out.
Pair(t, k) == [t |-> t, k |-> k]

Carries(r) ==
    LET honest == Pair(firstAsk[r], kept[r])
        none == Pair(own[r], 0)
        forged == {p \in [t : 1..Len(Table), k : 1..MaxKeeps] : p # honest}
    IN  IF Break = "OwnFirst" THEN {none}
        ELSE {honest, none} \cup (IF Forges /\ r \in Carried THEN forged ELSE {})

\* The row an id took (F-452): the ended request's stamp, its count one more.
Row(r) == Pair(firstAsk[keptFrom[r]], kept[keptFrom[r]] + 1)

\* The new Scheduler takes a carried pair only as the rows say (F-452): no
\* pair, or for an id that took a place that row's. Under OwnFirst and
\* TrustCarried it takes any.
Accepts(r, p) ==
    \/ Break \in {"OwnFirst", "TrustCarried"}
    \/ p.k = 0
    \/ keptFrom[r] # 0 /\ p = Row(r)

\* What a pair taken orders the request by: an id that took a place by its
\* row, whatever it carried, since only it took that row; else the pair.
Ordered(r, p) ==
    IF keptFrom[r] # 0 /\ Break \notin {"OwnFirst", "TrustCarried"} THEN Row(r) ELSE p

\* The plug's ask again (Unheld, F-350) keeps the request it holds, with the
\* stamp and count its queued answer gave, or none when a crash lost that
\* answer. The wrapper's (Between, F-412) carries the id and its pair
\* (Carries); under NewKey it is a new id's, and under NewKey or NoFirst it
\* carries no first ask time and is queued as the newest ask (`firstAsk`
\* keeps the true one). A pair taken sets the count. A keyed request that
\* took no place may take a kept one when it is queued, as in Ask, but only
\* one first asked before its own stamp (under TakeLater any, at the earlier
\* stamp), so the stamp it takes is the place's (TakenIsRow). A full queue
\* refuses neither it nor an id that took a place (F-765, KeptPass).
Reask(r) ==
    LET wrapper == Between(r)
        P == place[KeyOf(r)]
        fresh == wrapper /\ Break = "NewKey"
        pairs == IF ~wrapper THEN {Pair(firstAsk[r], kept[r]), Pair(own[r], 0)}
                 ELSE IF Stamped /\ Break \in {"NewKey", "NoFirst"} THEN {Pair(Len(Table) + 1, 0)}
                 ELSE Carries(r)
    IN
    /\ Break # "NoReask" /\ Watches
    /\ Unheld(r) \/ wrapper
    /\ \E p \in pairs :
         LET ok == Accepts(r, p)
             o == Ordered(r, p)
             takes == /\ ok /\ r \in Carried /\ keptFrom[r] = 0 /\ P.has /\ ~HasLease(r)
                      /\ SameUnit(r)
                      /\ P.at < o.t \/ Break = "TakeLater"
                      /\ Len(queue[Table[r].class]) < QueueBound \/ Break # "KeptRefused"
                      /\ ~(draining /\ Break # "NoDrain")
             at == IF P.at < o.t THEN P.at ELSE o.t
             n == IF takes THEN Pair(at, P.kept + 1) ELSE o
         IN /\ Send(r, fresh, n.t, ok, KeptPass(r, takes))
            /\ kept' = [kept EXCEPT ![r] = IF ok THEN n.k ELSE @]
            /\ IF takes
               THEN /\ firstAsk' = [firstAsk EXCEPT ![r] = at]
                    /\ keptFrom' = [keptFrom EXCEPT ![r] = P.from]
                    /\ place' = [place EXCEPT ![KeyOf(r)] = NoPlace]
               ELSE UNCHANGED <<firstAsk, keptFrom, place>>
    /\ UNCHANGED <<leases, rot, monitored, ans, work, run, fence, pressure, budgetOk, crashes, caller,
                   own>>

\* The plug finds no Scheduler within its bound after the one it watched
\* ended (F-350): it answers `retry scheduler_gone`, and its wrapper asks
\* again (F-412; under StopRefuses `refused scheduler_gone -`, and it runs
\* nothing). The bound may pass however soon the restart comes, so this is
\* not fair. A lease granted before the restart is the new ask's answer.
GiveUp(r) ==
    /\ Native /\ Watches /\ Unheld(r)
    /\ ans' = [ans EXCEPT ![r] = StopAnswer]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, work, run, fence, pressure,
                   budgetOk, crashes, caller, before, inbox, late>>

\* The scheduler reads a call from its mailbox (shape "Barred", F-306). The
\* call carries the time its caller stops waiting, on the clock the scheduler
\* reads, and the caller's process. A call read once its caller has gone is
\* refused `caller_gone`: it writes no row, is not queued and owes no
\* answer, since none would be read. A call read in time is decided as
\* above. The ghost `late` keeps that a call was read after its caller
\* went, and `before` who the scheduler held as waiting then, for
\* KeepsPlace. Under NoCallerDeadline the call carries no deadline: it is
\* decided as if its caller waits, and the scheduler takes it as waiting
\* until its grant, as the receipt did before F-306.
Receive(r) ==
    LET gone == caller[r] = "gone"
    IN
    /\ inbox[r] = "sent"
    /\ inbox' = [inbox EXCEPT ![r] = "none"]
    /\ late' = [late EXCEPT ![r] = @ \/ gone]
    /\ before' = [before EXCEPT ![r] = {q \in Reqs \ {r} : Waits(q) /\ inbox[q] = "none"}]
    /\ IF gone /\ Break # "NoCallerDeadline" THEN UNCHANGED <<queue, wait, pending>>
       ELSE Decide(r, FALSE, firstAsk[r], TRUE, KeptPass(r, FALSE))
    /\ UNCHANGED <<leases, rot, monitored, ans, work, run, fence, pressure, budgetOk, crashes, caller>>

\* The heavy runs r's grant passes (F-668, F-675): only a landing granted
\* here (F-661; under AwayCounts any) that takes no kept slot (F-672) passes
\* any. `seen`: those that wait, queued here or not, as their requesters
\* see it (the code: first asked before the grant); `held`: those queued here.
Passing(r) == Table[r].class = Landing /\ (~Away(r) \/ Break = "AwayCounts") /\ ~InReserve(r)
Seen(r) == IF Passing(r) THEN {h \in Reqs : Table[h].class = Heavy /\ (Waits(h) \/ InQueue(h))} ELSE {}
HeldPast(r) == IF Passing(r) THEN {h \in Queued : Table[h].class = Heavy} ELSE {}

\* The grant: one transaction that checks capacity and inserts the row,
\* with all of a landing's resources. Its id is the next, and its holder is
\* monitored from now. It reads whether r's caller is gone (its deadline,
\* carried in the request, against the clock; its process alive), and
\* grants none to a caller gone. Under GrantAfterCaller it does not read it;
\* under NoCallerDeadline it takes a call read after its caller went as waiting.
\* A landing's row keeps the heavy runs it passed (F-668, F-675; Seen and
\* HeldPast), and a heavy run's grant ends every streak (SinceHeavy). A loan
\* (F-1101) says so in its row, and moves neither the rotation nor a streak.
Insert(r) ==
    LET c == Table[r].class
        id == Len(leases) + 1
    IN  /\ InQueue(r)
        /\ caller[r] = "waits" \/ Break = "GrantAfterCaller" \/ (Break = "NoCallerDeadline" /\ late[r])
        /\ CanInsert(r)
        /\ \/ ~HigherWaits(r) \/ Break = "NoClassOrder"
           \/ Break = "LendsPastLanding" /\ MayLend(r)
        /\ NextInClass(r)
        /\ leases' = Append(leases, [req |-> r, units |-> Taken(r), n |-> 0,
                                     seen |-> Seen(r), held |-> HeldPast(r),
                                     lent |-> MayLend(r)])
        /\ queue' = [queue EXCEPT ![c] = Remove(@, r)]
        /\ wait' = [wait EXCEPT ![r] = 0]
        /\ pending' = [pending EXCEPT ![r] = "granted"]
        /\ monitored' = monitored \cup {id}
        /\ rot' = IF MayLend(r) /\ Break # "LoanTakesTurn" THEN rot
                  ELSE [rot EXCEPT ![c] = (Table[r].module % NModules) + 1]
        /\ UNCHANGED <<ans, work, run, fence, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* The answer owed reaches the requester: one message.
Tell(r) ==
    /\ pending[r] # "none"
    /\ ans' = [ans EXCEPT ![r] = pending[r]]
    /\ pending' = [pending EXCEPT ![r] = "none"]
    /\ UNCHANGED <<leases, queue, rot, wait, monitored, work, run, fence, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* r would be granted now: Insert's own guards.
GrantNow(r) ==
    /\ InQueue(r) /\ caller[r] = "waits" /\ CanInsert(r)
    /\ ~HigherWaits(r) \/ Break = "NoClassOrder"
    /\ NextInClass(r)

\* In shapes "Turn" and "TurnFree" the queue is served before time passes,
\* as the code serves it at each event (F-648): no tick and no deadline while
\* a request would be granted. The other shapes leave the two in any order.
Served(r) == ~Turning \/ ~GrantNow(r)

\* Time passes for every queued request. It cannot pass a deadline: a timer
\* at 1 is answered first (Expire). Under NoDeadline it can.
Tick ==
    /\ Queued # {}
    /\ \A q \in Queued : Served(q)
    /\ \A q \in Queued : wait[q] > (IF Break = "NoDeadline" THEN 0 ELSE 1)
    /\ wait' = [q \in Reqs |-> IF q \in Queued THEN wait[q] - 1 ELSE wait[q]]
    /\ UNCHANGED <<leases, queue, rot, pending, monitored, ans, work, run, fence, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* A queued request is refused at its deadline, once its budget is spent, or
\* once its caller is gone (`caller_gone`, by its timer or its monitor), and
\* its place is free. A request under the place key refused `caller_gone`
\* keeps its stamp under the key for the grace (F-451), unless its stamp was
\* kept MaxKeeps times already (but under NoKeepBound). The code keeps it
\* at the wait and at a death its monitor saw (F-607), as here.
\* A request refused at its class's deadline keeps one so too (F-452): it is
\* refused, final, and never runs, as a caller gone never does.
Expire(r) ==
    LET gone == caller[r] = "gone" /\ ~(Break = "NoCallerDeadline" /\ late[r])
        deadline == wait[r] = 1 /\ Break # "NoDeadline" /\ Served(r)
    IN
    /\ InQueue(r)
    /\ \/ deadline
       \/ ~budgetOk[Table[r].account]
       \/ gone
    /\ queue' = [queue EXCEPT ![Table[r].class] = Remove(@, r)]
    /\ wait' = [wait EXCEPT ![r] = 0]
    /\ pending' = [pending EXCEPT ![r] = "refused"]
    /\ place' = IF /\ gone \/ deadline
                   /\ r \in Carried /\ (kept[r] < MaxKeeps \/ Break = "NoKeepBound")
                THEN [place EXCEPT ![KeyOf(r)] = [has |-> TRUE, at |-> firstAsk[r], kept |-> kept[r], from |-> r]]
                ELSE place
    /\ UNCHANGED <<leases, rot, monitored, ans, work, run, fence, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* The compare-and-set on the lease id: it writes only an unreleased row.
\* Under NoCompareAndSet it writes any.
Unreleased(i) == ~Released(i) \/ Break = "NoCompareAndSet"
ReleaseRow(i) == leases' = [leases EXCEPT ![i].n = @ + 1]

\* The monitor sees the owner settle the work's row ended, and releases its lease.
Release(i) ==
    /\ i \in monitored /\ Unreleased(i)
    /\ Owner(leases[i].req) = "ended"
    /\ ReleaseRow(i)
    /\ monitored' = monitored \ {i}
    /\ UNCHANGED <<queue, rot, wait, pending, ans, work, run, fence, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* The sweep asks the owner about a row no monitor watches, after a restart
\* and at any step after it (F-706: every unreleased row): released if its
\* work ended, else monitored again; a row still starting is live. Under
\* ReclaimByTime it is released whatever its work; under StartingIsEnded a
\* starting row counts as ended. An unknown answer decides nothing here
\* (AskUnknown). Under SweepInMemory the sweep asks only about the rows this
\* run holds in memory: those it monitors and those of its start.
Swept(i) == Break # "SweepInMemory" \/ i \in monitored \/ i <= boot

Reclaim(i) ==
    LET w == work[leases[i].req]
    IN
    /\ Break # "NoReclaim"
    /\ i \in Ids /\ i \notin monitored /\ Unreleased(i) /\ Swept(i)
    /\ Owner(leases[i].req) # "unknown"
    /\ IF w = "ended" \/ Break = "ReclaimByTime" \/ (w = "starting" /\ Break = "StartingIsEnded")
       THEN ReleaseRow(i) /\ UNCHANGED monitored
       ELSE monitored' = monitored \cup {i} /\ UNCHANGED leases
    /\ UNCHANGED <<queue, rot, wait, pending, ans, work, run, fence, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* The sweep (F-442) asks the owner about an unreleased lease, monitored or
\* not, and reads unknown: one more in a row, up to the bound.
AskUnknown(i) ==
    LET r == leases[i].req
    IN
    /\ Unread /\ ~Released(i) /\ Swept(i)
    /\ Owner(r) = "unknown" /\ unknownFor[r] < UnknownBound
    /\ unknownFor' = [unknownFor EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure,
                   budgetOk, crashes, caller, before, inbox, late, draining, reopen, stops, cut, firstAsk,
                   reading, place, kept, keptFrom, own>>
    /\ UNCHANGED turnVars

\* A `live` answer restarts the count.
ReadLive(i) ==
    LET r == leases[i].req
    IN
    /\ Unread /\ ~Released(i) /\ Swept(i)
    /\ Owner(r) = "live" /\ unknownFor[r] > 0
    /\ unknownFor' = [unknownFor EXCEPT ![r] = 0]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure,
                   budgetOk, crashes, caller, before, inbox, late, draining, reopen, stops, cut, firstAsk,
                   reading, place, kept, keptFrom, own>>
    /\ UNCHANGED turnVars

\* An unknown answer at the bound counts the holder gone: the lease is
\* released `holder_gone`, by the compare-and-set. Never under NoUnknownBound.
GoneByBound(i) ==
    LET r == leases[i].req
    IN
    /\ Unread /\ Break # "NoUnknownBound" /\ Unreleased(i) /\ Swept(i)
    /\ Owner(r) = "unknown" /\ unknownFor[r] >= UnknownBound
    /\ ReleaseRow(i)
    /\ monitored' = monitored \ {i}
    /\ UNCHANGED <<queue, rot, wait, pending, ans, work, run, fence, pressure, budgetOk, crashes,
                   caller, before, inbox, late, draining, reopen, stops, cut, firstAsk, reading, unknownFor, place, kept,
                   keptFrom, own>>
    /\ UNCHANGED turnVars

\* A busy store met after a grant's commit (F-706, shape "Gone"): Store.Skip
\* puts the Scheduler's memory back to before the call or tick, so its
\* monitor of the lease goes while the row stays and its holder runs. Never
\* fair: it comes at any step or not at all.
Forget(i) ==
    /\ Unread /\ i \in monitored
    /\ monitored' = monitored \ {i}
    /\ UNCHANGED <<leases, queue, rot, wait, pending, ans, work, run, fence, pressure, budgetOk,
                   crashes, caller, before, inbox, late, draining, reopen, stops, cut, firstAsk, reading,
                   unknownFor, place, kept, keptFrom, own, boot, cpu, free>>

\* A restart: the queue, the timers, the answers owed, the monitors and the
\* mailbox go; the leases (the sweep's count in them, F-442), the
\* requesters and the owners' rows stay. Where places are kept, a wait that
\* ended was told its refusal in the step that kept its place (the
\* Scheduler's message is sent then), so that refusal stays: only a call's
\* reply is lost, as between a take and its reply (shape "PlaceCrash").
\* A kept place is in the rows and stays (F-607), but under PlaceInMemory.
Crash ==
    /\ crashes < MaxCrashes /\ ~draining
    /\ crashes' = crashes + 1
    /\ queue' = [c \in Classes |-> <<>>]
    /\ rot' = [c \in Classes |-> 1]
    /\ wait' = [r \in Reqs |-> 0]
    /\ pending' = [r \in Reqs |-> IF Placing /\ pending[r] = "refused" THEN "refused" ELSE "none"]
    /\ monitored' = {}
    /\ inbox' = [r \in Reqs |-> "none"]
    /\ UNCHANGED <<leases, ans, work, run, fence, pressure, budgetOk, caller, before, late, draining, reopen,
                   stops, cut, firstAsk, reading, unknownFor, kept, keptFrom, own, cpu, free>>
    /\ boot' = IF Break \in {"RestartResetsStreak", "SweepInMemory"} THEN Len(leases) ELSE boot
    /\ place' = IF Break = "PlaceInMemory" THEN NoPlaces ELSE place

-----------------------------------------------------------------------------
(* The environment *)

\* The owner starts the work once its requester was told granted. On a host
\* (shape "Fence") it writes the fence with the lease id, then sends the start.
\* A native wrapper still alive becomes the command.
WorkStarts(r) ==
    /\ work[r] = "starting" /\ ans[r] = "granted"
    /\ Native => run[r] = "none"
    /\ work' = [work EXCEPT ![r] = "live"]
    /\ CASE Hosted ->
              run' = [run EXCEPT ![r] = "sent"] /\ fence' = [fence EXCEPT ![r] = "set"]
         [] Native -> run' = [run EXCEPT ![r] = "running"] /\ UNCHANGED fence
         [] OTHER -> UNCHANGED <<run, fence>>
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* The owner settles its row ended: live work's process ended, or a start that
\* never ran (refused, failed, or cut), at any step after it asked. On a host,
\* live work is settled ended only by its end read there, or as a start that
\* never ran once the owner took its fence; under NoFence, also while the
\* start is sent and has not landed yet, as a read of the host then finds.
\* A native wrapper's work ends only once its process ended, read from the
\* process; under EndByPost only once it posted its end, which a kill skips.
WorkEnds(r) ==
    /\ work[r] # "ended" /\ ans[r] # "idle" /\ ~Bounding
    /\ Native => run[r] \in IF Break = "EndByPost" THEN {"done"} ELSE {"done", "killed"}
    /\ work' = [work EXCEPT ![r] = "ended"]
    /\ IF Hosted /\ work[r] = "live"
       THEN \/ run[r] = "done" /\ UNCHANGED <<run, fence>>
            \/ Break # "NoFence" /\ fence[r] = "set"
               /\ fence' = [fence EXCEPT ![r] = "revoked"] /\ UNCHANGED run
            \/ Break = "NoFence" /\ run[r] = "sent" /\ UNCHANGED <<run, fence>>
       ELSE UNCHANGED <<run, fence>>
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* A sent start lands on the host, at any step, however late: its wrapper
\* takes the fence and runs, or finds it taken and exits without running.
\* Under NoFence it runs without the fence.
WrapperRuns(r) ==
    /\ run[r] = "sent"
    /\ IF Break = "NoFence"
       THEN run' = [run EXCEPT ![r] = "running"] /\ UNCHANGED fence
       ELSE IF fence[r] = "set"
       THEN run' = [run EXCEPT ![r] = "running"] /\ fence' = [fence EXCEPT ![r] = "taken"]
       ELSE run' = [run EXCEPT ![r] = "fenced"] /\ UNCHANGED fence
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* The job exits, and its end is on the host for the owner to read.
WrapperExits(r) ==
    /\ run[r] = "running"
    /\ run' = [run EXCEPT ![r] = "done"]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, fence, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* A native wrapper's process ends at any step once it asked: the command
\* exits or crashes, the wrapper exits after a refusal, or a kill ends it
\* waiting or running. A kill posts nothing.
WrapperEnds(r) ==
    /\ Native /\ ans[r] # "idle" /\ run[r] \in {"none", "running"}
    /\ \E how \in {"done", "killed"} : run' = [run EXCEPT ![r] = how]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, fence, pressure, budgetOk, crashes, caller, before, inbox, late>>

\* A caller waiting for its answer goes, at any step (shapes "Barred" and
\* "Restart"): the deadline its request carries passes, or its process dies;
\* in "Restart" also between its asks after a `retry`, as its own wait ends.
\* In "Place" and "Chain" only a caller under the place key goes (F-451): a
\* caller with no key going adds nothing to the place, and the state space
\* stays small. In "PlaceStop" none goes (F-452): the first's place comes from
\* its class's deadline, and a caller going is shape "Place"'s and "Restart"'s.
CallerGone(r) ==
    /\ CallersGo /\ (Keyed = {} \/ r \in Goers)
    /\ caller[r] = "waits" /\ ans[r] \in {"asking", "queued", "retry"}
    /\ caller' = [caller EXCEPT ![r] = "gone"]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure,
                   budgetOk, crashes, before, inbox, late>>

\* Pressure changes. In shape "Turn" `high` may come from the cpu line alone.
Pressure(p, c) ==
    /\ ~Placing /\ (p # pressure \/ c # cpu)
    /\ c => (Shape = "Turn" /\ p = "high")
    /\ pressure' = p
    /\ cpu' = c
    /\ UNCHANGED free
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, budgetOk, crashes, caller, before, inbox, late>>

Budget(a) ==
    /\ ~Placing /\ ~Turning
    /\ budgetOk' = [budgetOk EXCEPT ![a] = ~@]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure, crashes, caller, before, inbox, late>>

\* Free memory changes, in shape "TurnFree" alone (F-648). There, as pressure, only
\* while a request waits: a change while none waits reads the same.
Free(m) ==
    /\ Shape = "TurnFree" /\ m # free /\ Queued # {}
    /\ free' = m
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure, budgetOk,
                   crashes, caller, before, inbox, late, cpu>>

\* The owner's reader fails or comes back, at any step (shape "Gone"): `ps`
\* failing or over its bound under load. It may fail and stay so forever.
Reader(r) ==
    /\ Unread
    /\ reading' = [reading EXCEPT ![r] = IF @ = "known" THEN "unknown" ELSE "known"]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure,
                   budgetOk, crashes, caller, before, inbox, late, draining, reopen, stops, cut, firstAsk,
                   unknownFor, place, kept, keptFrom, own>>
    /\ UNCHANGED turnVars

\* A kept place's grace ends, at any step (F-451): from then an ask under the
\* key is new.
GraceEnds(k) ==
    /\ place[k].has
    /\ place' = [place EXCEPT ![k] = NoPlace]
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure,
                   budgetOk, crashes, caller, before, inbox, late, draining, reopen, stops, cut, firstAsk,
                   reading, unknownFor, kept, keptFrom, own>>
    /\ UNCHANGED turnVars

-----------------------------------------------------------------------------
(* The stop (F-340, shape "Drain") *)

\* The tree's stop begins: Scheduler.Drain, right after the Scheduler, stops
\* first, and its one call refuses every queued request `stopping` and
\* frees its place; each requester is owed the plug's line for it, `retry`
\* (F-412; under StopRefuses `refused stopping -`, "gone"), and a request
\* that would queue from now is answered so too (Decide). Under NoDrain it
\* refuses nothing.
DrainStarts ==
    /\ Stopping /\ ~draining /\ stops = 0 /\ reopen \in {"none", "landed"}
    /\ draining' = TRUE
    /\ reopen' = "none"
    /\ IF Break = "NoDrain"
       THEN UNCHANGED <<queue, wait, pending>>
       ELSE /\ queue' = [c \in Classes |-> <<>>]
            /\ wait' = [r \in Reqs |-> 0]
            /\ pending' = [r \in Reqs |-> IF InQueue(r) THEN StopAnswer ELSE pending[r]]
    /\ UNCHANGED <<leases, rot, monitored, ans, work, run, fence, pressure, budgetOk, crashes,
                   caller, before, inbox, late, stops, cut, firstAsk, reading, unknownFor, place,
                   kept, keptFrom, own, boot, cpu, free>>

\* The Scheduler stops, then the listener, and the tree starts again. A
\* handler with its answer in hand writes it within the listener's bound,
\* so each answer owed is read; a wrapper the Scheduler still held queued
\* is cut (`cut`). A wrapper it no longer holds (after a restart, before
\* its plug asked again) is answered `retry scheduler_gone` by its plug,
\* whose bound is under the listener's, and is cut only under NoWatch
\* (F-350). The Scheduler's memory goes, as at a restart, and the drain
\* with it; the rows (the sweep's count and a kept place among them, F-607), the owners' rows and the wrappers stay. A wrapper
\* between its asks has no ask open to cut.
Stops ==
    /\ draining /\ reopen \in {"none", "landed"}
    \* The new drain's child sends its reopen (F-739); this Scheduler is open.
    /\ reopen' = IF Reopening THEN "sent" ELSE "none"
    /\ cut' = [r \in Reqs |-> cut[r] \/ InQueue(r) \/ (~Watches /\ Unheld(r))]
    /\ ans' = [r \in Reqs |-> IF pending[r] # "none" THEN pending[r]
                              ELSE IF Watches /\ Unheld(r) THEN StopAnswer
                              ELSE ans[r]]
    /\ pending' = [r \in Reqs |-> "none"]
    /\ queue' = [c \in Classes |-> <<>>]
    /\ rot' = [c \in Classes |-> 1]
    /\ wait' = [r \in Reqs |-> 0]
    /\ monitored' = {}
    /\ inbox' = [r \in Reqs |-> "none"]
    /\ draining' = FALSE
    /\ stops' = stops + 1
    /\ UNCHANGED <<leases, work, run, fence, pressure, budgetOk, crashes, caller, before, late,
                   firstAsk, reading, unknownFor, kept, keptFrom, own, cpu, free>>
    /\ boot' = IF Break \in {"RestartResetsStreak", "SweepInMemory"} THEN Len(leases) ELSE boot
    /\ place' = IF Break = "PlaceInMemory" THEN NoPlaces ELSE place

\* The drain's child starts again alone after its drain, while the
\* Scheduler stays closed (F-739): the child sends its reopen and its start
\* goes on at once. The tree's other parts start with it.
DrainBack ==
    /\ Reopening /\ draining /\ reopen = "none" /\ stops = 0
    /\ reopen' = "sent"
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure,
                   budgetOk, crashes, caller, before, inbox, late, draining, stops, cut, firstAsk,
                   reading, unknownFor, place, kept, keptFrom, own, boot, cpu, free>>

\* The Scheduler reads the reopen, at any later step or never: requests
\* queue again. It holds nothing queued to serve, since a closed Scheduler
\* queues nothing. The store may be busy then (F-756): the drain is memory
\* alone and ends all the same, and only the serve waits for the next event.
\* Under ReopenReverts a busy store puts the drain back, as before F-756, and
\* nothing sends the reopen again.
ReopenLands ==
    /\ reopen = "sent"
    /\ reopen' = "landed"
    /\ \E busy \in BOOLEAN : draining' = (Break = "ReopenReverts" /\ busy)
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure,
                   budgetOk, crashes, caller, before, inbox, late, stops, cut, firstAsk,
                   reading, unknownFor, place, kept, keptFrom, own, boot, cpu, free>>

\* Under ReopenAtStart the child's start waits for the reopen's answer
\* within its bound. The Scheduler has not read it when the bound passes:
\* the child fails to start, and the tree's start with it.
ReopenTimesOut ==
    /\ Break = "ReopenAtStart" /\ reopen = "sent"
    /\ reopen' = "failed"
    /\ UNCHANGED <<leases, queue, rot, wait, pending, monitored, ans, work, run, fence, pressure,
                   budgetOk, crashes, caller, before, inbox, late, draining, stops, cut, firstAsk,
                   reading, unknownFor, place, kept, keptFrom, own, boot, cpu, free>>

Next ==
    \/ Stamps(\E r \in Reqs : Ask(r) \/ Reask(r))
    \/ Ends(\E r \in Reqs : Expire(r))
    \/ Grants(\E r \in Reqs : Insert(r))
    \/ Kept(\/ \E r \in Reqs : Receive(r) \/ Tell(r)
                \/ WorkStarts(r) \/ WorkEnds(r) \/ WrapperRuns(r)
                \/ WrapperExits(r) \/ WrapperEnds(r) \/ CallerGone(r) \/ GiveUp(r)
            \/ Tick
            \/ \E i \in Ids : Release(i) \/ Reclaim(i)
            \/ \E a \in Accounts : Budget(a))
    \/ Felt(\/ \E p \in {"ok", "high", "severe"}, c \in BOOLEAN :
                 (Turning => Shape = "Turn" /\ p # "severe" /\ Queued # {}) /\ Pressure(p, c)
            \/ \E m \in {"plenty", "under40", "under20"} : Free(m))
    \/ Crash
    \/ \E i \in Ids : AskUnknown(i) \/ ReadLive(i) \/ GoneByBound(i) \/ Forget(i)
    \/ \E r \in Reqs : Reader(r)
    \/ DrainStarts
    \/ Stops
    \/ DrainBack
    \/ ReopenLands
    \/ ReopenTimesOut
    \/ \E k \in PlaceKeys : GraceEnds(k)

\* A stop's start is never fair: it comes at any step or not at all. A stop
\* that began ends: the supervisor stops each child within its bound.
Fairness ==
    /\ WF_vars(Stops)
    /\ \A r \in Reqs : /\ WF_vars(Stamps(Reask(r))) /\ WF_vars(Kept(Receive(r)))
                       /\ WF_vars(Grants(Insert(r))) /\ WF_vars(Kept(Tell(r)))
                       /\ WF_vars(Ends(Expire(r)))
    /\ WF_vars(Kept(Tick))
    /\ WF_vars(Kept(\E i \in Ids : Release(i)))
    /\ WF_vars(Kept(\E i \in Ids : Reclaim(i)))
    \* The sweep asks on its interval (F-442); the owner's reader is never fair.
    \* One ask acts on whichever answer comes, so a reader that fails and comes
    \* back for ever still meets an ask that releases: the ask is one step,
    \* fair whatever its answer, not each answer's step alone.
    /\ WF_vars(\E i \in Ids : AskUnknown(i))
    /\ WF_vars(\E i \in Ids : ReadLive(i))
    /\ WF_vars(\E i \in Ids : GoneByBound(i))
    /\ WF_vars(\E i \in Ids : \/ Kept(Release(i)) \/ Kept(Reclaim(i)) \/ AskUnknown(i)
                              \/ ReadLive(i) \/ GoneByBound(i))
    \* The owner of a native wrapper's lease is its process, read on the
    \* scheduler's interval: an end is read.
    /\ \A r \in Reqs : Native => WF_vars(Kept(WorkEnds(r)))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ \A i \in Ids : /\ leases[i].req \in Reqs
                      /\ leases[i].units \in [Resources -> 0..1]
                      /\ leases[i].n \in Nat
                      /\ leases[i].lent \in BOOLEAN
                      /\ leases[i].seen \subseteq Reqs /\ leases[i].held \subseteq leases[i].seen
    /\ \A c \in Classes : \A k \in 1..Len(queue[c]) : Table[queue[c][k]].class = c
    /\ rot \in [Classes -> 1..NModules]
    /\ wait \in [Reqs -> 0..MaxWait]
    /\ pending \in [Reqs -> {"none", "queued", "granted", "refused", "retry", "gone"}]
    /\ monitored \subseteq Ids
    /\ ans \in [Reqs -> Answers]
    /\ work \in [Reqs -> {"starting", "live", "ended"}]
    /\ run \in [Reqs -> {"none", "sent", "running", "done", "fenced", "killed"}]
    /\ fence \in [Reqs -> {"none", "set", "taken", "revoked"}]
    /\ pressure \in {"ok", "high", "severe"}
    /\ budgetOk \in [Accounts -> BOOLEAN]
    /\ crashes \in 0..MaxCrashes
    /\ caller \in [Reqs -> {"waits", "gone"}]
    /\ before \in [Reqs -> SUBSET Reqs]
    /\ inbox \in [Reqs -> {"none", "sent"}]
    /\ late \in [Reqs -> BOOLEAN]
    /\ draining \in BOOLEAN
    /\ reopen \in {"none", "sent", "landed", "failed"}
    /\ stops \in 0..1
    /\ cut \in [Reqs -> BOOLEAN]
    /\ firstAsk \in [Reqs -> 0..Len(Table)]
    /\ reading \in [Reqs -> {"known", "unknown"}]
    /\ unknownFor \in [Reqs -> 0..UnknownBound]
    /\ place \in [PlaceKeys -> [has : BOOLEAN, at : 0..Len(Table), kept : 0..Len(Table), from : 0..Len(Table)]]
    /\ kept \in [Reqs -> 0..Len(Table)]
    /\ keptFrom \in [Reqs -> 0..Len(Table)]
    /\ own \in [Reqs -> 0..Len(Table)]
    /\ boot \in 0..Len(Table)
    /\ cpu \in BOOLEAN
    /\ free \in {"plenty", "under40", "under20"}

\* For every resource, the units the unreleased rows hold never pass its capacity.
CapacityHolds == \A x \in Resources : Held(x) <= Capacity[x]

\* Each request id has at most one lease, across restarts.
NoDoubleGrant == \A i, j \in Ids : leases[i].req = leases[j].req => i = j

\* Each lease is released at most once, and only after its work ended.
ReleaseOnce ==
    \A i \in Ids : /\ leases[i].n <= 1
                   /\ Released(i) => work[leases[i].req] = "ended"

\* A lease holds all of its request's resources, or (released) none.
GangAtomic == \A i \in Ids : ~Released(i) => leases[i].units = Table[leases[i].req].units

\* No queued request's timer reaches zero: each is answered by its deadline.
AnsweredByDeadline == \A r \in Queued : wait[r] > 0

\* A refusal is final and holds nothing: its requester records a refusal,
\* never a run that started (and so never one that failed).
RefusedIsNotFailed == \A r \in Reqs : ans[r] = "refused" => ~HasLease(r)

\* The request a step grants a new lease to, if it does.
NewLease == Len(leases') > Len(leases)
NewReq == leases'[Len(leases')].req

\* A grant goes to a class only when no waiting request of a higher class
\* could be granted, and takes no unit a waiting request of a higher class
\* needs: what the grant leaves free covers every such request's needs.
ClassOrder ==
    [][NewLease =>
         /\ ~\E q \in Queued : Table[q].class < Table[NewReq].class /\ CanGrant(q)
         /\ \A x \in Resources :
              Held(x) + Table[NewReq].units[x] + HigherNeed(x, Table[NewReq].class)
                <= Capacity[x]]_vars

\* No new heavy run under high pressure, but one aged past half its deadline
\* while `high` comes from the cpu line alone (F-648).
NoHeavyUnderHigh ==
    [][NewLease => pressure # "high" \/ Table[NewReq].class # Heavy \/ CpuPass(NewReq)]_vars

\* No new lease under severe pressure but a person's main session's and a
\* landing's (F-648: a memory stall never refuses a landing).
NoStartUnderSevere ==
    [][NewLease => pressure # "severe" \/ Table[NewReq].class \in {Main, Landing}]_vars

\* No new heavy run while free memory holds it (F-648): under 20%, or under
\* 40% beside a landing's lease, aged or not.
NoHeavyUnderLowMemory == [][NewLease => ~MemBars(NewReq)]_vars

\* A heavy run queued here was passed by LandingRun landing grants here at
\* most while it was queued (F-668), counted in the rows across restarts and
\* stops (F-675): the bound holds however long landings keep coming.
HeavyServed == \A h \in Queued : Table[h].class = Heavy => PassesHeld(h) <= LandingRun

\* A landing waiting on a host comes before every heavy run there (F-668): a
\* heavy run here passes it only on its turn. A landing whose own share is
\* full (F-680: a long landing beside a full long runs' share) may take no
\* free slot, so a short run may take the short slot past it; with no short
\* reserve a landing's share is never full, and this reads as before.
LandingAhead(l) == Table[l].class = Landing /\ ~Away(l) /\ KeepsReserve(l)
LandingFirst ==
    [][NewLease /\ Table[NewReq].class = Heavy
         /\ (\E l \in Queued : LandingAhead(l))
         => TurnDue]_vars

\* A heavy run here passes a landing waiting here only by a turn landings here
\* gave (F-661): the LandingRun grants before its own are landings here.
TurnFromHere ==
    [][NewLease /\ Table[NewReq].class = Heavy
         /\ (\E l \in Queued : LandingAhead(l))
         => /\ Len(leases) >= LandingRun
            /\ \A j \in (Len(leases) - LandingRun + 1)..Len(leases) :
                 Table[leases[j].req].class = Landing /\ ~Away(leases[j].req)]_vars

\* The kept slots are kept (F-672): the leases of every class they do not
\* serve, a pool grant on this workstation's among them and a loan (F-1101)
\* left out, never hold more
\* slots than the capacity less LandingReserve.
ReserveKept == HeldBy("slot", Ordinary) <= Capacity["slot"] - LandingReserve

\* A landing that asks while a kept slot is free is granted at once (F-672):
\* while a landing waits here and fits in the kept slots, some landing here
\* can be granted now, and the queue is served before time passes (Served),
\* so it is granted before its wait runs down at all. Only budget and pressure
\* could hold it, and in shape "Reserve" neither changes. A request of a
\* higher class that can be granted now goes first (F-676, shape
\* "ReserveMain"): it leaves the kept slots, so the landing still fits after it.
\* The same holds for a delegate they serve (F-970), after a waiting landing.
\* One that a lent slot is in the way of waits for it (F-1101, below).
LandingFindsSlot ==
    \A l \in Queued :
        (~Away(l) /\ caller[l] = "waits" /\ InReserve(l) /\ ~WaitsLent(l))
            => \E k \in Queued : Table[k].class <= Table[l].class /\ GrantNow(k)

\* A landing that waits for a lent slot takes the first slot that ends, the lent
\* one or another that it may take (F-1101): while one is free, it is granted
\* before time passes, as LandingFindsSlot says.
LentGoesFirst ==
    \A l \in Queued :
        (/\ ~Away(l) /\ caller[l] = "waits" /\ WaitsLent(l) /\ KeepsReserve(l)
         /\ Held("slot") + Table[l].units["slot"] <= Capacity["slot"])
            => \E k \in Queued : Table[k].class <= Table[l].class /\ GrantNow(k)

\* No heavy run is granted, by a loan or not, while such a landing could take
\* the slot (F-1101): not even one with its turn.
LandingNext ==
    [][NewLease /\ Table[NewReq].class = Heavy
         => ~\E l \in Queued : ~Away(l) /\ caller[l] = "waits" /\ InReserve(l) /\ KeepsReserve(l)]_vars

\* No slot is lent from the moment a request it is kept for waits (F-1101). So
\* the loans a landing waits for are those under way when it asked, at most.
NoLoanWhileWaits == [][(NewLease /\ leases'[Len(leases')].lent) => ~ServedWaits]_vars

\* Only a heavy run with a short estimate holds a loan (F-1101), and the loans
\* hold no more slots than are kept.
LentIsShort ==
    \A i \in Ids : leases[i].lent => Table[leases[i].req].class = Heavy /\ leases[i].req \in LendShort
LoansWithin == HeldBy("slot", IsLent) <= LandingReserve

\* The room of the long runs is what it was without loans (F-1101): a heavy run
\* that waits while the ordinary leases leave it a slot, and one is free, can
\* be granted now, or one before it can. Only a waiting landing goes first.
LongFindsSlot ==
    \A h \in Queued :
        (/\ Table[h].class = Heavy /\ caller[h] = "waits" /\ ~ServedWaits /\ KeepsReserve(h)
         /\ Held("slot") + Table[h].units["slot"] <= Capacity["slot"])
            => \E k \in Queued : GrantNow(k) /\ ~MayLend(k)

\* A loan takes nothing from the queue (F-1101): the modules' turns and every
\* waiting run's streak stay as they were, and each heavy grant that is no loan
\* goes to the run its module asked first. So a short run passes a long one
\* for a lent slot alone, however many short ones keep coming.
LoanTakesNoTurn ==
    [][NewLease /\ Table[NewReq].class = Heavy =>
         IF leases'[Len(leases')].lent
         THEN rot' = rot /\ \A h \in Queued \ {NewReq} : Passes(h)' = Passes(h)
         ELSE \A k \in 1..Len(queue[Heavy]) :
                Table[queue[Heavy][k]].module = Table[NewReq].module
                  => \E j \in 1..k : queue[Heavy][j] = NewReq]_vars

\* The two reserves stay apart (F-680): the leases always fit on the slots
\* with the short slots holding only short runs and the kept slots only
\* landings. By Hall's rule that is the three shares within their parts and
\* every lease within the capacity: the long runs leave the short slots, the
\* other classes leave the kept slots, and their long runs leave both. A loan
\* (F-1101) is in a kept slot, and if it is long it leaves the short slots.
ReservesApart ==
    /\ HeldBy("slot", IsLong) <= Capacity["slot"] - ShortReserve
    /\ HeldBy("slot", Ordinary) <= Capacity["slot"] - LandingReserve
    /\ HeldBy("slot", LongOrdinary) <= Capacity["slot"] - ShortReserve - LandingReserve
    /\ Held("slot") <= Capacity["slot"]

\* A short run that asks while a short slot is free is granted at once
\* (F-680), as a landing in the kept slots is: while a short run waits here
\* and fits in the short slots, some request of its class or a higher one can
\* be granted now, and the queue is served before time passes (Served).
ShortFindsSlot ==
    \A s \in Queued :
        (caller[s] = "waits" /\ InShort(s))
            => \E k \in Queued : Table[k].class <= Table[s].class /\ GrantNow(k)

\* The reserves leave the other classes room (F-680, RoomLeft): a long run
\* that is not a landing and waits while no slot is held can be granted now,
\* or a request of its class or a higher one can.
OthersFindSlot ==
    Held("slot") = 0 =>
        \A k \in Queued :
            (LongOther(k) /\ caller[k] = "waits" /\ Table[k].units["slot"] > 0)
                => \E q \in Queued : Table[q].class <= Table[k].class /\ GrantNow(q)

\* A heavy run is never refused at its deadline while the design would grant
\* it (F-648): `high` from the cpu line alone does not hold it once it waited
\* half its deadline. Checked in shape "Turn", where the queue is served
\* before time passes.
HeavyRefused(h) ==
    /\ Table[h].class = Heavy /\ InQueue(h) /\ ~InQueue(h)' /\ pending'[h] = "refused"

CpuNeverCutsAged ==
    [][\A h \in Reqs : HeavyRefused(h) =>
          ~(CanGrant(h) /\ ~\E q \in Queued : q # h /\ Table[q].class < Heavy /\ CanGrant(q))]_vars

\* No new lease on an account whose budget is spent.
NoStartWithoutBudget == [][NewLease => budgetOk[Table[NewReq].account]]_vars

\* No new lease to a request whose caller is gone (F-276).
NoGrantToGone == [][NewLease => caller[NewReq] = "waits"]_vars

\* A call read after its caller had gone holds nothing (F-306): it is not
\* queued and no lease is granted to it, then or later, nor an answer owed.
LateHoldsNothing ==
    \A r \in Reqs : late[r] => ~InQueue(r) /\ ~HasLease(r) /\ pending[r] = "none"

\* A request pressure bars keeps its place (F-276): no grant goes to a
\* request of the same class and module while one whose requester waited
\* when it asked still waits. A restart loses the queue and so its order
\* (decided), so this is read until the first.
KeepsPlace ==
    [][NewLease /\ crashes = 0 =>
         \A r \in before[NewReq] :
            ~(/\ Table[r].class = Table[NewReq].class
              /\ Table[r].module = Table[NewReq].module
              /\ Waits(r))]_vars

\* A restart that is not too long (F-412): no wrapper waiting with its own
\* wait not passed is ended by a stop or a restart. It reads `retry` and
\* asks again; only its own deadline or its end ends it.
RestartEndsNoWaiter == \A r \in Reqs : ans[r] # "gone"

\* A re-asked request keeps its place (F-412): no grant goes to a request
\* while one of the same class and module first asked before it is queued
\* and its caller waits. Only shape "Restart" stamps the first asks.
KeepsOrder ==
    [][NewLease =>
         \A q \in Queued :
            (/\ Table[q].class = Table[NewReq].class
             /\ Table[q].module = Table[NewReq].module
             /\ caller[q] = "waits")
            => firstAsk[q] >= firstAsk[NewReq]]_vars

\* Every waiting requester is answered, granted or refused (or, under
\* StopRefuses, ended by a stop), unless its owner settles its row ended
\* first, or it has gone. Never left waiting on a Scheduler that is gone
\* (F-350), nor told to ask again forever (F-412).
QueuedIsAnswered ==
    \A r \in Reqs : ans[r] \in {"asking", "queued", "retry"}
                      ~> (ans[r] \in {"granted", "refused", "gone"} \/ work[r] = "ended"
                          \/ caller[r] = "gone")

\* Every lease whose work ended is released, by the monitor or the reclaimer.
EndedIsReleased ==
    \A r \in Reqs : (\E i \in Ids : leases[i].req = r /\ ~Released(i) /\ work[r] = "ended")
                      ~> (\A i \in Ids : leases[i].req = r => Released(i))

\* A lease whose holder is gone is released, though its owner may answer
\* unknown forever (F-442, shape "Gone"): the sweep's bound counts it gone.
\* The holder is gone once its work ended; each lease id is one request's.
HolderGone(i) == work[leases[i].req] = "ended"

HolderGoneReleased ==
    \A i \in 1..Len(Table) : (i \in Ids /\ ~Released(i) /\ HolderGone(i))
                               ~> (i \in Ids /\ Released(i))

\* A native wrapper's process that ended, however it ended, holds no lease
\* (shape "Native").
GoneIsReleased ==
    \A r \in Reqs : run[r] \in {"done", "killed"}
                      ~> (\A i \in Ids : leases[i].req = r => Released(i))

\* A job runs on its host only under its own unreleased lease (shape "Fence"),
\* and a native wrapper's command only under its own (shape "Native").
NoRunUnleased ==
    \A r \in Reqs : run[r] = "running" => \E i \in Ids : leases[i].req = r /\ ~Released(i)

\* A stop that drained leaves no waiting wrapper open to be cut (F-340): each
\* queued one was refused `stopping` and read it before the listener went,
\* and each its plug watched through a restart was held again or read
\* `scheduler_gone` (F-350).
DrainedStop == \A r \in Reqs : ~cut[r]

\* The tree starts whether the drain's reopen is answered late or never
\* (F-739): no start waits for it.
TreeStarts == reopen # "failed"

\* A Scheduler closed by a drain queues nothing (F-739): while its reopen is
\* pending, or if it never lands, no request waits in its queue for it.
ClosedQueuesNone == draining => Queued = {}

\* A reopen the Scheduler read leaves it open until the next drain (F-756):
\* a busy store never keeps the queue closed.
ReopenOpens == reopen = "landed" => ~draining

\* Each ask is answered while the reopen is pending or never lands (F-739):
\* granted, queued and then answered, or told to ask again, never left
\* waiting on the drain.
AskIsAnswered ==
    \A r \in Reqs : ans[r] \in {"asking", "queued"}
                      ~> (ans[r] \in {"granted", "refused", "retry", "gone"} \/ work[r] = "ended")

\* An ended wait's place is kept by one request at most (F-451): two requests
\* never take the place of the same ended request.
PlaceOnce ==
    \A a, b \in Reqs : a # b /\ keptFrom[a] # 0 => keptFrom[a] # keptFrom[b]

\* A request that took a place is ordered by that place's stamp and holds its
\* count one more (F-452), so the row it took is what it carries.
TakenIsRow ==
    \A r \in Reqs : keptFrom[r] # 0 => Pair(firstAsk[r], kept[r]) = Row(r)

\* A chain of re-asks keeps a place at most MaxKeeps times (F-451), so no key
\* holds an old stamp for ever.
KeepsBounded == \A r \in Reqs : kept[r] <= MaxKeeps

\* A place is taken only by the unit that kept it (F-607): the same module
\* and the same class as the request whose wait ended.
PlaceSameUnit ==
    \A r \in Reqs : keptFrom[r] # 0 => /\ Table[keptFrom[r]].module = Table[r].module
                                       /\ Table[keptFrom[r]].class = Table[r].class

\* A kept place outlives a restart and a stop (F-607): only its grace, a take
\* or a later ended wait under the key ends it, never a step that loses memory.
RestartKeepsPlace == [][(crashes' > crashes \/ stops' > stops) => place' = place]_vars

\* A place comes only from a request whose wait ended (F-451, F-452): its
\* caller went, or it was refused, which is final. It holds no lease and is
\* never granted one: the place is never a second run.
PlaceFromEnded ==
    \A r \in Reqs :
        LET e == keptFrom[r]
        IN  e # 0 => /\ caller[e] = "gone" \/ "refused" \in {ans[e], pending[e]}
                     /\ ~HasLease(e)

\* A run asked under a place key, local or pooled, whose queued wait ends at
\* its caller's end or its deadline keeps its place (F-653), up to the
\* count's bound: the step that refuses it leaves the place kept from it. A
\* pooled run's ask again then takes it, as a local one's does.
PooledKeepsPlace ==
    [][\A r \in Keyed :
         (/\ InQueue(r) /\ ~InQueue(r)' /\ pending'[r] = "refused"
          /\ caller[r] = "gone" \/ wait[r] = 1
          /\ kept[r] < MaxKeeps)
         => place'[KeyOf(r)].has /\ place'[KeyOf(r)].from = r]_vars

\* A full queue never refuses the ask that takes a kept place (F-765): a
\* wait that ended frees its spot, and another request may fill it before
\* the ask again comes. Only a spent budget or a stop refuses it then.
KeptPasses ==
    [][\A r \in Carried :
         (/\ ans[r] = "idle" /\ ans'[r] = "asking" /\ ~Split
          /\ place[KeyOf(r)].has /\ SameUnit(r)
          /\ budgetOk[Table[r].account] /\ ~draining)
         => pending'[r] # "refused"]_vars

\* Only a request that holds a taken place is past the queue's bound (F-765):
\* the requests of a class that took none never number more than QueueBound.
PastBoundKept ==
    \A c \in Classes :
        Cardinality({r \in Reqs : InQueue(r) /\ Table[r].class = c /\ keptFrom[r] = 0}) <= QueueBound

\* Each place key has one entry in the queue at most (F-765), since its
\* requester asks one run at a time (OneAsks).
KeyOnce ==
    \A k \in PlaceKeys : Cardinality({r \in Keyed : InQueue(r) /\ KeyOf(r) = k}) <= 1

\* So a class's queue holds at most QueueBound plus the place keys (F-765):
\* the requesters that already waited, not a setting. Under OneKeyBound the
\* bound is taken as QueueBound plus one, and TLC reaches QueueBound + 2.
QueueBounded ==
    \A c \in Classes :
        Len(queue[c]) <= QueueBound + (IF Break = "OneKeyBound" THEN 1 ELSE Cardinality(PlaceKeys))

\* The units the running jobs use never pass a resource's capacity.
HostCapacity ==
    \A x \in Resources :
        LET f[k \in 0..Len(Table)] ==
              IF k = 0 THEN 0
              ELSE f[k - 1] + (IF run[k] = "running" THEN Table[k].units[x] ELSE 0)
        IN f[Len(Table)] <= Capacity[x]

=============================================================================
