-------------------------------- MODULE Pool --------------------------------
(***************************************************************************)
(* One shared queue of runs over a pool of hosts (F-366). A run declares   *)
(* what it needs; a host declares what it has, registers, and is beaten    *)
(* (renewed) by the framework; a host that goes the bound without a beat   *)
(* expires, and comes back by registering again. Each beat carries what    *)
(* the host measured: its free cores and whether its pressure vetoes new   *)
(* work. The next run goes to a host that fits its needs, is registered    *)
(* and not expired, is not vetoed, and has room both by what it declared   *)
(* (the leases it holds) and by what it measured. Each grant writes the    *)
(* host and a fence, the lease id, which only goes up, as the run's        *)
(* current one. Placement comes after the grant: a placement the host      *)
(* refuses (gone at the send) releases the lease with nothing sent, and    *)
(* the run waits in the queue again. A host that expires after its job     *)
(* was sent loses that job's lease to the run: the run is granted again    *)
(* only after the expiry, and only while its caller still waits. A result  *)
(* is written only when its fence is the run's current one, so a lost      *)
(* host's late result never overwrites a newer grant's.                    *)
(*                                                                         *)
(* Models CodingAgentFramework.Scheduler (the grant: one step that reads   *)
(* the last beats, the needs and the leases, and writes the lease with its *)
(* host and fence; a request's `where: :pool`; the lost mark and the       *)
(* release past the bound; F-370; the away mark, F-394; the run's own      *)
(* lease read at the grant, F-399; a request's `run`; its copy's leases    *)
(* read at the grant, F-400, read only for a request alone and written on  *)
(* every lease, F-402; a request's `copy`),                                *)
(* CodingAgentFramework.Scheduler.Pool                                     *)
(* (the beat rows and the leases read as each host's room, fresh beats     *)
(* only, not marked away, and which leases are lost or past the bound),    *)
(* CodingAgentFramework.Pool.Place (the needs, the filters `Fits`, with   *)
(* its labels `Covers` (F-613),                                            *)
(* `Alone`, `DeclaredRoom` and the measure, and the ranking among the      *)
(* hosts left), CodingAgentFramework.Hosts (registration, the beat, the    *)
(* expiry, the measured room and veto), CodingAgentFramework.Jobs (the     *)
(* placement after the grant, the away mark it asks of the Scheduler when  *)
(* the placement finds the host away, the result written by a compare on   *)
(* the fence) and CodingAgentFramework.Runs.Plug (a run's needs, its       *)
(* wait, and the re-grant while it still waits). Jobs' compare on the      *)
(* fence is                                                                *)
(* built (F-371: the end and its fetch are the run's only under the run's *)
(* current fence, and a grant is written only while the run holds no end, *)
(* both in Jobs' process; RemoteRun.tla's RemoteRun_Regrant checks it with *)
(* the job's call, its settle and its fetch); Runs.Plug's is F-373's.     *)
(*                                                                         *)
(* The grant reads only a fresh beat: a host whose last beat is one period *)
(* old (`age` 1, late) takes no grant until its next beat, as the code     *)
(* reads a beat only before its `late_at` (F-370).                         *)
(*                                                                         *)
(* A placement refused because its host did not answer (`host_away`)       *)
(* marks that host away to the grant, as a late beat does: no grant goes   *)
(* to it until its next beat (`away`; F-394). A host whose sshd stopped    *)
(* keeps a fresh beat until its next beat fails, and without the mark a    *)
(* run asked again is granted it at once, refused, and granted again.      *)
(* `AwayOncePerBeat` bounds the grants a run gets on such a host to one    *)
(* per beat, by `tried`. For a host that did not answer the code keeps the *)
(* mark alone, which bars every run.                                       *)
(*                                                                         *)
(* A placement may be refused for two other reasons (F-891).               *)
(* "run": every host would refuse the run, such as for a project with no   *)
(* checkout. The run is refused at once, and never asked for again         *)
(* (`RefusedIsLast`; Break RunAskedAgain).                                 *)
(* "pair": any other name, also one the code does not know. The host       *)
(* answered, so the cause may be the host's (a program is gone) or this    *)
(* one run's (its tree can't be copied). So the refusal bars this run from *)
(* this host until its next beat (`tried`; Break PairUnread), and no other *)
(* run (`FreeHostTaken`; Break PairMarksHost). The run goes back to the    *)
(* queue, a landing too (`RefusalEndsNone`; Break PairEndsRun). A held     *)
(* host and a busy copy refuse in this way too.                            *)
(* Models CodingAgentFramework.Jobs (`refused_by/1`) and the Scheduler,    *)
(* which keeps the pairs in its memory by the run's own id.                *)
(*                                                                         *)
(* A run takes no grant on a host where a lease of its copy is (F-400):    *)
(* the job of that lease, running or not yet read ended, holds the copy,   *)
(* and with one job per copy the placement would be refused `copy_busy` at *)
(* once, a row and a lease per ask. That job may be the run's own older    *)
(* one, under a lost lease (F-399), or another run's of the same copy (two *)
(* runs of one agent, `alone`). The grant reads it from the leases it      *)
(* already reads, and the host takes the run again once that lease is      *)
(* released, so with no other host the run waits in the queue             *)
(* (`NoGrantBesideOwn`). Every lease carries its copy, a run's not alone   *)
(* too, and only a run `alone` reads it, as one job per copy refuses only  *)
(* a job alone (F-402): a run alone waits behind a job of its copy not     *)
(* alone, and a run not alone is kept off only where its own lease is.     *)
(*                                                                         *)
(* The one copy refusal left is a lease released past the bound           *)
(* (`ReleaseLost`) whose job's end is not yet read: its copy still reads   *)
(* busy to the placement, which the grant no longer sees, so a run alone   *)
(* granted that host when it beats again is refused there ("pair").        *)
(*                                                                         *)
(* A lost lease whose host never answers again is released once the host   *)
(* has been expired for a bound (`Gone`, `ReleaseLost`; F-370). The bound  *)
(* is the environment's promise that no job runs there any longer: each    *)
(* job's wrapper ends it on its host at its own timeout, whether or not    *)
(* the host answers, and the bound is longer than any job's timeout. So a  *)
(* host is `gone` only once no job sent there still runs, and a lease is   *)
(* never released while its job may run (`RunningKeepsLease`).             *)
(*                                                                         *)
(* What it abstracts. A run's needs are its `os`, a named `host` or any,   *)
(* `whole` (a host with nothing else of the pool on it), its cores, its    *)
(* memory per core and the labels it needs (`has`, F-613); a host has an   *)
(* `os`, cores, memory and the labels it declares. A host covers a run's   *)
(* labels when it declares every one (`Covers`). The config is refused at  *)
(* start for a label no pool host declares (CodingAgentFramework.Config,   *)
(* not modeled), so no run waits on such a label. Two hosts and two runs,  *)
(* fixed below, keep it small; `Shape` sets whether run 2 takes            *)
(* host a whole or needs what run 1 does, and whether it shares run 1's    *)
(* copy, and whether run 1 is alone (below). Ranking by estimated          *)
(* completion time from run history is a choice: the grant takes any       *)
(* fitting host with room, so every rule here holds for every ranking.     *)
(* Time is beats and expiries: a host's `age` is 0 just after a beat, 1    *)
(* once one beat period passed without one, and the next period without    *)
(* one expires it. The measure is one number of free cores, the            *)
(* environment's, any value up to what the host has, set at each beat;     *)
(* memory is held to what the host declared. A measure misses work granted *)
(* but not yet running, so the declared room (the leases' cores and        *)
(* memory against the host's) is what `RoomHolds` rests on, and the        *)
(* measured room only bars more. A grant takes its cores off the measure   *)
(* it read, so two grants between beats never both count the same free     *)
(* cores. Pressure only vetoes: a host vetoed at its last beat takes no    *)
(* grant. The beat is pulled by the framework over its ssh connection      *)
(* (decided); the model does not depend on push or pull: a beat is one     *)
(* step at any time while the host is registered, and a beat that does not *)
(* come (the host asleep, off the network, slow to answer) is time passing *)
(* without one. Whether the host answers a placement, and when it answers  *)
(* the read of a job's end, is the environment's too: a placement is sent  *)
(* or refused at any step, and an end is read at any step after the job    *)
(* ended on its host, which it does whether or not the host answers. A     *)
(* lease whose host expired after its job was sent is `lost`: the run no   *)
(* longer counts it as its grant, but it still holds its host's room until *)
(* its job's end is read there, or its host passes the bound (below),      *)
(* since the job may still run until then (RemoteRun.tla                   *)
(* keeps the slot so for a host away mid-run). The queue's order, classes, *)
(* restarts and the request id's idempotence are Schedule.tla's; the       *)
(* host's side of a start (the fence the wrapper takes before it runs) is  *)
(* Schedule.tla's shape "Fence".                                           *)
(*                                                                         *)
(* `NoDoubleGrant` is defense in depth behind the re-grant only after the  *)
(* expiry (`RegrantOnlyAfterExpiry`) and the release at a refused          *)
(* placement: it fails only when one of those two is removed, and          *)
(* Break_Pool_PlaceKeepsLease checks it.                                   *)
(*                                                                         *)
(* An operator holds a pool host (F-465; CodingAgentFramework.Scheduler's  *)
(* `hold_host/4` and `release_host/3`, its `host_holds` rows, and          *)
(* Scheduler.Pool's host filter): no new grant of any class goes there     *)
(* until it is released (`NoGrantWhileHeld`). The hold is a row, so a      *)
(* restart of the Scheduler reads it again (`seen`, what the grant reads,  *)
(* is rebuilt from `held`, the rows). A hold keeps the work already        *)
(* granted there (`KeptUnlessEnded`), unless it asks `end`: then every     *)
(* lease on the host not yet released is marked to end (`stop`; `leases`   *)
(* holds only those, as the code marks each granted lease with no          *)
(* release). A marked lease not yet placed is refused (`Place` reads the   *)
(* mark: Jobs reads the lease just before the start, and refuses the       *)
(* placement `held`, Refuse's "pair"). The job of a marked lease that      *)
(* runs is ended on its host (`End`, fair for such a lease: Jobs reads     *)
(* the mark at each slice of the job's wait, and, once its waiter is gone  *)
(* or a restart cut it, at each settle of its owed row, and cancels the    *)
(* job; `StopEnds`), and the run's waiter is told `lost held` (`Tell`,     *)
(* state "lost"). The lease is released only once that end is read, as     *)
(* any lease's (`RunningKeepsLease`). The shape "held" asks only run 1,    *)
(* which fits either host, and only host a is held, which keeps it small.  *)
(*                                                                         *)
(* A held host with no unreleased lease is drained (F-716): the Scheduler  *)
(* says so (`Drained`, `said`), and the operator may power it off. It is   *)
(* said only when no lease on it is unreleased, and stays so until its     *)
(* release, as no grant goes there (`DrainedIsIdle`; Break_Pool_DrainEarly *)
(* says it with a lease open).                                             *)
(*                                                                         *)
(* Fairness: a run that can be granted is granted, and a queued run is     *)
(* refused at its caller's deadline (a deadline always comes). A job       *)
(* whose lease is marked to end ends, and its waiter is told. Beats,       *)
(* expiries, placements, other jobs' ends and reads, holds, releases,      *)
(* restarts and a caller's going get none.                                 *)
(*                                                                         *)
(* The workstation as a pool member (F-619, the shape "ws"). Its room is   *)
(* its heavy slots (`WsRoom`), one ledger with the local heavy leases it   *)
(* already holds: a pool grant there and a local lease each count every    *)
(* lease on it, pool and local, in the one step that writes theirs         *)
(* (`WsRoomHolds`). It has no beat and never expires: its liveness is the  *)
(* app's. Its veto is the workstation's pressure, which bars the heavy     *)
(* class, pool runs included, and not a landing. A landing on it is a      *)
(* local lease of a higher class, and the queue's hold keeps its unit:     *)
(* while it waits, no heavy grant there, local or pool, takes the unit it  *)
(* needs (`LandingNotPassed`). A grant there runs the job in the run's     *)
(* own worktree under the wrapper's own holder, as a local heavy run does: *)
(* nothing is placed or sent, so it is never refused away nor lost, and   *)
(* it ends when the wrapper's run ends (`WsEnd`). It writes a fence as any *)
(* grant does, so a lost job's late result elsewhere is still dropped.     *)
(* Models CodingAgentFramework.Scheduler (the workstation's member, its    *)
(* room from the slot's capacity, the leases held and the units reserved,  *)
(* its pressure veto, and the grant's holder there), its Queue (the hold), *)
(* CodingAgentFramework.Pool.Place (the workstation ranked as any member), *)
(* CodingAgentFramework.Jobs (a grant there handed back with nothing run)  *)
(* and CodingAgentFramework.Runs.Remote (its `granted` line).              *)
(*                                                                         *)
(* A pool request takes no unit of the workstation's own (F-623). A grant  *)
(* on a remote member writes a lease that holds no workstation unit        *)
(* (`ws`), and only a grant on the workstation takes one: so the units in  *)
(* use there are its local leases and its own pool grants, no more         *)
(* (`WsUnitsOwn`). Models CodingAgentFramework.Runs.Plug (a pool run's     *)
(* units, the app's `pool_units:`) and CodingAgentFramework's              *)
(* `pool_units/3` (the class's units less its host's room).                *)
(*                                                                         *)
(* A whole run is alone on the workstation too (F-959, the shape           *)
(* "wswhole", with two slots). It takes every slot there (`WsNeeds`): so it*)
(* is granted only while no lease holds one, a pool run's, a build's or a  *)
(* landing's, and nothing that needs one joins it (`WsWholeAlone`; Breaks  *)
(* WsWholeJoins and WsJoinsWhole, one for each direction). A lease that    *)
(* takes no slot is not in the model: it neither bars a whole run nor waits*)
(* for one. A waiting landing keeps its slot, so it still goes first. The  *)
(* workstation is a whole run's last choice (`WsIsLast`; Break WsFirst): it*)
(* goes there only when no remote member can take it now. Models           *)
(* CodingAgentFramework.Scheduler (the workstation's units for a whole run,*)
(* and the choice of its host).                                            *)
(*                                                                         *)
(* A slot request that names a pool host (F-623's question, the shape      *)
(* "named"): a host-ordered entry's run asks for host b's own slot, beside *)
(* the pool, which grants b by its own room alone. The Scheduler refuses   *)
(* it `{:pool_host, b}` (F-370), so b's room is counted by the pool only.  *)
(* Its Break NamedOnPool grants it, and the two pass b's room together.    *)
(* Models CodingAgentFramework.Scheduler (its `host_of` refusal).          *)
(*                                                                         *)
(* A request no member can take before its deadline is refused at once   *)
(* (F-635, the shape "member"): at its ask, and at each placement pass     *)
(* while it waits (`NoMember`), `{:no_member, reasons}`. A member may      *)
(* still take it in time (`InTime`) when it is out only for a reason that  *)
(* can end before the deadline: its room or measure (full), a lease of the *)
(* run's copy there, its pressure veto, no fresh beat or an away mark (the *)
(* next beat may come), or a quiet window that opens before the deadline   *)
(* (`quiet` "soon"). It cannot when it lacks a need, is held, or is in a   *)
(* window that opens after the deadline (`quiet` "late"). A window's time  *)
(* against the deadline is `Pool.Quiet.until/3`'s; here it is `quiet`, set *)
(* as the window starts, and "soon" ends before the deadline. The         *)
(* deadline is not fair in this shape (`MemberSpec`): it may be an hour   *)
(* off, and a request that waits for it silently is the bug. Only this    *)
(* shape reads it, so the other shapes check as before. Models            *)
(* CodingAgentFramework.Scheduler (the refusal at the ask and at each      *)
(* pass), CodingAgentFramework.Scheduler.Pool (each member and why it is   *)
(* out) and CodingAgentFramework.Pool.Place (`why_not/2`, the one filter   *)
(* the ranking and the reasons read).                                      *)
(*                                                                         *)
(* A host's most runs at once (F-820, the shape "runs"): a host's entry    *)
(* may name `runs: n`, and the declared room then also holds the number of *)
(* its unreleased leases under n (`DeclaredRoom`). A measure moves only at *)
(* the next beat, and a run's declared cores may be fewer than it uses, so *)
(* the count is what keeps a host from taking many runs at once. It counts *)
(* every lease on the host until its release, granted or sent, running,    *)
(* lost or ended with its end not yet read, and a run that names the host  *)
(* as any other. The count is read from the rows (`leases`), so a restart  *)
(* loses none of it. A host with no `runs:` has no limit, as before. The   *)
(* shape asks both runs, the second naming host a, and only a registers,   *)
(* with room for both by its cores and memory and a limit of one run: so   *)
(* only the limit keeps the second off a while the first holds its lease   *)
(* (`RunsHold`). Break RunsIgnored (the grant does not read the limit)     *)
(* fails it. Models CodingAgentFramework.Pool.Place (the limit, `:full`)   *)
(* and CodingAgentFramework.Scheduler.Pool (`granted.runs`, over the       *)
(* unreleased rows the grant reads).                                       *)
(*                                                                         *)
(* On a host with a limit the measure bars nothing (F-902): it only orders *)
(* the hosts in the ranking, which this model leaves a choice. Free cores  *)
(* come from the load, which counts every process that waits a moment, so  *)
(* one run could take a host's measure to none while most of its cores     *)
(* idled. The limit, the declared room and the veto bar there             *)
(* (`MeasureOnlyOrders`). Break MeasureBars (the measure bars there too)   *)
(* fails it.                                                              *)
(*                                                                         *)
(* Waiting for a faster host (F-904, the shape "faster"). A request may    *)
(* leave a free host for a faster one that is out only for its room        *)
(* (`OutForRoom`), while it is expected to end sooner there (`HeldBack`).  *)
(* What the code reads from the history, the leases' starts and the        *)
(* requests ahead is one free choice here (`worth`), so every rule holds   *)
(* however wrong the estimates are. The bound's time passes at any step    *)
(* (`PastBound`); when it starts to run is the code's. Host b is fast and  *)
(* takes one run, host a is slow. Run 1 names b and fills it, run 2 has    *)
(* history on both, and run 3 has none and names a. A run past its bound   *)
(* takes the free host (`WaitIsBounded`; Break WaitPastBound). None waits  *)
(* for a host that is vetoed, held, quiet, late or expired, or whose only  *)
(* lease is lost (`NoWaitForOut`; Break WaitForOut). A run with no history *)
(* is held back neither by its own wait nor by another's (`OthersPass`;    *)
(* Break HeldBackBlocks). A run that may wait is not granted the slow host *)
(* (`FasterIsWaitedFor`; Break SlowAtOnce, the rule before F-904). The     *)
(* invariants say what the grant may do, not how long a run waits in all:  *)
(* run 3 may take the last place on host a while run 2 waits for b.        *)
(* Models CodingAgentFramework.Scheduler (the grant and its bound),        *)
(* CodingAgentFramework.Pool.Faster (the wait) and                         *)
(* CodingAgentFramework.Pool.Place (`{:slower, host, until}`).             *)
(*                                                                         *)
(* A whole run's turn (F-969, the shapes "turn", "turns" and "load"). A    *)
(* whole run needs a host with no lease at all, and small runs that keep   *)
(* asking may never leave it one. Once it waited past a bound (`past`),    *)
(* one host takes no new run until it is granted, refused, canceled or     *)
(* gone (`Kept`). Nothing of this is stored: each grant works it out from  *)
(* the waiting requests, the leases and the clock. The host is, among      *)
(* those the run fits and that are out for their room alone or not at all, *)
(* the one whose newest grant is oldest, its lease released or not         *)
(* (`Pick`). A reserved host gets no newer grant, and every other host only*)
(* newer ones, so between hosts that stay open the choice does not move. A *)
(* host that is held, vetoed, quiet, away or late is passed over. A landing*)
(* (run 4) still goes to the reserved host, and does not count in the      *)
(* choice. Reading unreleased leases alone is not enough: a loaded host    *)
(* that takes small runs would look oldest again at each end there (shape  *)
(* "load"). A host with no lease for long that still has no room is        *)
(* loaded from outside the pool (`idle`), and is passed over as well. The  *)
(* runs 1 and 3 ask again as soon as they end, for ever, so a lease id is  *)
(* its run's number here, and `ord` keeps the hosts' last grants. A job     *)
(* is one step (`Finish`). The model assumes that holds stop changing at   *)
(* some time (`Settles`), that beats come, and that one landing comes:     *)
(* landings without end have no bound on the wait. Checked:                *)
(* `WholeIsServed` (Break NoTurn; Break LoadHeld, which waits for the      *)
(* loaded host), `KeptForWaiting` (Break TurnOutlives, a reservation that  *)
(* stays when its request is gone), `KeptTakesNone` and `LandingPasses`.   *)
(* Models CodingAgentFramework.Pool.Turn (the request and the host) and    *)
(* CodingAgentFramework.Scheduler (the grant that reads it).               *)
(*                                                                         *)
(* A whole run that accepts a share (F-1030, the shapes "share" and        *)
(* "shares"). Run 2 may give, beside its whole need, the share it takes    *)
(* instead (`HasShare`). It closes a host to every other run, so it may do *)
(* that only while the others have somewhere to go (`Closable`): another   *)
(* host takes runs (`TakesRuns`), and each other waiting run that fits the *)
(* host fits such another one too. A host that is held, late, away or      *)
(* quiet, that a whole run has, or that is kept for another request, takes *)
(* none. Only then is a host kept for run 2 or granted to it whole. While  *)
(* no host can be, the run takes its share at once, and past its bound it  *)
(* takes it too when another request has the turn (`ShareDue`). Nothing of *)
(* this is stored but the grant's own answer, the lease's `whole`, by which*)
(* its room is counted. Runs 1 and 3 ask for ever and fit both hosts, run 4*)
(* asks for ever and names host a, and either host may be held. In "shares"*)
(* run 3 is a strict whole run instead, ahead of run 2. Checked:           *)
(* `AloneTakesOthers` (Breaks KeptAlone and LeftOut), `WholeNeedsOther`    *)
(* (Break WholeAnyway), `ShareNotHeldUp` (Break ShareWaits), `ShareIsLast` *)
(* (Break ShareFirst), `StrictIsWhole` (Break StrictShared), `GrantStays`  *)
(* (Break WholeCut) and `ShareIsServed`. The queue's order is not in the   *)
(* model: that run 2 is served is under strong fairness of its grant, which*)
(* stands for the pass that asks the oldest request first. A host under    *)
(* pressure or full from outside the pool, and the workstation, are left to*)
(* the tests. Models CodingAgentFramework.Pool.Turn (who takes runs, and the*)
(* turn) and CodingAgentFramework.Scheduler (the grant's needs).           *)
(*                                                                         *)
(* A host's own run (F-891, the shape "own"). A command that an agent on a *)
(* pool host runs there itself holds a lease of that host, and it has no   *)
(* timeout (HostRun.tla). So the promise of the bound above does not hold  *)
(* for it: the host may be `gone` while the command runs. `ReleaseLost`    *)
(* leaves such a lease out (`RunningKeepsLease`; Break OwnReleased). Its   *)
(* end is told by its host, or a person removes the host, and both are     *)
(* HostRun.tla's. Until then it holds its room there, and it is not asked  *)
(* again. Here both runs name host a, which alone registers, and run 1 is  *)
(* its own. Models CodingAgentFramework.Scheduler (`lose`, by the holder). *)
(*                                                                         *)
(* A run whose wrapper is on a pool host may run there, or go elsewhere    *)
(* (F-891, the shape "elsewhere"): one request, and one grant. A grant on  *)
(* the wrapper's own host is held by the wrapper (`own`), as above, and    *)
(* one on another host is held by its job (`OwnIsHome`; Break OwnForOther).*)
(* The wrapper hears of its grant over the link to its host. That link and *)
(* the host's beat are apart, so the own host is granted only while the    *)
(* link is up (`OwnNeedsLink`; Break OwnUnlinked): a slot there would      *)
(* stand empty, while another host could take the run. A link that is cut  *)
(* later changes nothing of a lease. After a grant of the own host the run *)
(* is asked for no more, however long the host is silent: the command may  *)
(* run there (`OwnIsLast`; Break OwnAskedAgain). Here run 1's wrapper is   *)
(* on host a. Models CodingAgentFramework.Scheduler (`local:` with a host, *)
(* the pool's `links:`).                                                   *)
(*                                                                         *)
(* The workstation may take such a run too, where the app's config says so *)
(* (the shape "elsewherews"; without that yes, "elsewhereoff", it never    *)
(* does: `WsAsked`; Break WsUnasked). The run is a job there, as on any    *)
(* host that is not the wrapper's: the lease is the job's (`WsIsAJob`;     *)
(* Break WsForWrapper). It takes the slot from the same ledger, beside the *)
(* local requests, which it never passes. The workstation comes last, as   *)
(* for a whole run (`WsIsLast`): only when no other member can take the    *)
(* run now (`Able`). A member that is alive but full can't, nor can the    *)
(* wrapper's own host while its link is down, so the run does not wait for *)
(* one while the workstation is free (`FreeWsTaken`; Break WsWaitsFull). A *)
(* link that is down holds up no grant there. It has no beat, so its lease *)
(* is never lost. A restart of the workstation ends the job with no exit   *)
(* file: the lease goes, and the run is told `unknown`, once, and is never *)
(* granted again (`WsRestartIsEnd`, `UnknownIsLast`; Break WsRunAgain).    *)
(* The grant there reads the copy's leases as one elsewhere does           *)
(* (`WsCopyFree`). With one run no state shows that guard, and a second    *)
(* one is too large to check. The test "NoGrantBesideOwn: a run of another *)
(* host waits for its copy on the workstation" in own_host_pool_test.exs   *)
(* has two runs of one agent.                                              *)
(* A start there with no reply marks the workstation (`wsaway`; Break      *)
(* WsUnmarked), and a refusal bars the pair (`wstried`; Breaks             *)
(* WsPairUnread, WsPairMarks), as on any host. With no beat, both end when *)
(* a bound has passed, a beat's period by the Scheduler's clock            *)
(* (`WsMarkEnds`). So a run gets one grant there per period                *)
(* (`WsOncePerMark`), and a mark does end (`WsMarkIsShort`; Break          *)
(* WsMarkStays). The code counts the bound of each from its own refusal.   *)
(* The shape "wsmark" has the workstation alone, as no host registers, and *)
(* two runs of other hosts, so that it can give many grants and stay       *)
(* small. The other shapes leave these out. The shape "wsone" is           *)
(* "elsewherews" with host a alone, the wrapper's own, for the fast set.   *)
(* Models CodingAgentFramework.Scheduler (`ranked`, `member`) and          *)
(* CodingAgentFramework.Jobs (a pool job on its own host).                 *)
(*                                                                         *)
(* The workstation under pressure comes last (F-1035, the shape            *)
(* "pressed"). Its pressure bars heavy runs and never a landing, whose     *)
(* suite may start there on a busy host while another one is idle. So      *)
(* while it is pressed, a run it does not bar goes there only when no      *)
(* other member can take the run now (`PressedIsLast`; Break               *)
(* PressureUnread). With none the run is granted there as before           *)
(* (`PressedIsTaken`; Break PressedBars). A run that passes over a pressed *)
(* workstation, which could take it, waits for no faster host either, as   *)
(* the pressure should cost it no wait (`PassedOverIsGranted`; Break       *)
(* PressedWaits). The shape is "faster" with the workstation beside the    *)
(* two hosts, without run 3. Run 2 is a landing, and a local landing may   *)
(* hold the one slot. The model lets a run take a free workstation at any  *)
(* time when no rule here bars it. The code may hold it back there for a   *)
(* faster host, as F-904 has it. Models CodingAgentFramework.Scheduler     *)
(* (`ranked` and `faster`).                                                *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Pool_<value>.cfg that TLC must fail.                        *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Break,     \* "none", or the guard removed (see Breaks)
    MaxGrants, \* the last lease id the model gives out
    Shape      \* "whole": run 2 takes host a whole; "shared": it needs what run 1 does;
               \* "copy": it needs what run 1 does, in run 1's copy; "mixed": as "copy",
               \* with run 1 not alone; "held": run 1 only, host a may be held; "labels":
               \* as "shared", with run 1 needing a label only host a declares (F-613);
               \* "ws": the workstation is a member beside host b (F-619); "named": as
               \* "ws", with a slot request naming host b (F-623); "wswhole": as "ws",
               \* with two slots, and run 2 takes its host whole (F-959); "member": as "held", with
               \* run 1 needing the label only a declares, and a quiet window (F-635); "runs":
               \* both runs on host a alone, which takes one run at a time (F-820); "faster":
               \* three runs, one of which may leave the slow host a for the fast b (F-904);
               \* "turn": a whole run on host a beside small runs that never stop asking (F-969);
               \* "turns": the same on two hosts, one of which may be held; "load": two hosts, one
               \* with load from outside the pool; "own": run 1 is host a's own, with no timeout;
               \* "share": a whole run that accepts a share, on two hosts, either of which may
               \* be held; "shares": the same beside a strict whole run (F-1030);
              \* "elsewhere": run 1 only, whose wrapper is on host a, and which fits b too;
               \* "elsewherews": the same, and the workstation may take it as a job;
               \* "elsewhereoff": the same, and the config does not let it;
               \* "wsone": as "elsewherews", and host a alone registers;
               \* "wsmark": as "elsewherews", with two runs, and no host registers;
               \* "pressed": as "faster", without run 3 and beside the workstation (F-1035)

Breaks == {
    "none",
    "NoFence",          \* a result is written whatever its fence
    "GrantExpired",     \* the grant does not read whether the host is registered and not expired
    "RegrantEarly",     \* a run is granted again once its host is late, before it expired
    "WholeShared",      \* the grant does not keep a whole run alone on its host
    "VetoIgnored",      \* the grant does not read the host's veto
    "PlaceKeepsLease",  \* a placement the host refused keeps its lease
    "NeedsIgnored",     \* the grant does not read the run's needs
    "RoomIgnored",      \* the grant reads only the measured room, not the declared
    "ReleaseEarly",     \* a lost lease is released before its host passed the bound
    "AwayUnmarked",     \* a placement refused away does not mark its host away to the grant
    "BesideOwn",        \* the grant does not read whether the run's copy holds a lease on the host
    "RunOnly",          \* the grant reads only the run's own leases, not its copy's (F-399's rule)
    "CopyUnwritten",    \* a lease of a run not alone carries no copy (F-400's rule)
    "GrantWhileHeld",   \* the grant does not read whether the host is held (F-465)
    "HoldInMemory",     \* the hold is in the Scheduler's memory only, lost at a restart
    "LabelsIgnored",    \* the grant reads the run's other needs but not its labels (F-613)
    "WsApart",          \* the workstation's pool grants and local leases each count only their own
    "WsWholeJoins",     \* a whole run is granted the workstation while another lease has a slot
    "WsJoinsWhole",     \* a whole run on the workstation holds one slot, not every one
    "WsFirst",          \* a whole run takes the workstation while a remote member could take it
    "LandingRoomTaken", \* a pool grant on the workstation does not read the units a landing holds
    "RemoteTakesWs",    \* a grant on a remote member also takes a workstation unit (F-619's new-2)
    "NamedOnPool",      \* a slot request naming a pool host is granted, by that host's slot alone
    "SilentWait",       \* a request no member can take in time waits for its deadline (F-635)
    "EarlyRefuse",      \* a request is refused `no_member` while a member may still take it in time
    "DrainEarly",       \* a held host is said drained while a lease on it is unreleased (F-716)
    "RunsIgnored",      \* the grant does not read a host's most runs at once (F-820)
    "MeasureBars",      \* the measure bars a host that names its most runs (F-902)
    "SlowAtOnce",       \* a run takes the free host though a faster one is worth its wait (F-904)
    "WaitPastBound",    \* a run waits for a faster host with no bound
    "WaitForOut",       \* a run waits for a full host without reading why else it is out
    "HeldBackBlocks",   \* a run held back also holds up the runs behind it
    "NoTurn",           \* no host is kept for a whole run past its bound (F-969)
    "TurnOutlives",     \* a host stays kept when the whole run's request is gone
    "LoadHeld",         \* a host with load from outside the pool stays kept
    "KeptAlone",        \* a host is kept for a run with a share while no other takes runs (F-1030)
    "LeftOut",          \* one is kept though a waiting run fits no other host that takes runs
    "WholeAnyway",      \* a run with a share is granted whole without reading the other hosts
    "ShareWaits",       \* it takes its share only past its bound
    "ShareFirst",       \* it takes its share while a host may still be had whole
    "StrictShared",     \* a run that gave no share is granted a host that is not its alone
    "WholeCut",         \* a whole lease becomes a share when the other host is held
    "OwnReleased",      \* a lost lease of a host's own run is released past the bound (F-891)
    "OwnForOther",      \* a grant on another host is held by the wrapper too, as its own host's is
    "OwnUnlinked",      \* the own host is granted while its link is down
    "OwnAskedAgain",    \* a run is asked for again when its own host falls silent
    "WsUnasked",        \* the workstation takes a run of another host without the config's yes
    "WsForWrapper",     \* its lease there is the wrapper's, which is not there to run it
    "WsWaitsFull",      \* it waits for a host that is only alive, while the workstation is free
    "WsRunAgain",       \* it is asked for again after a restart of the workstation ended its job
    "PairUnread",       \* the grant does not read that the host refused this run
    "PairMarksHost",    \* that refusal bars every run from the host
    "PairEndsRun",      \* that refusal ends the run
    "RunAskedAgain",    \* a run that every host would refuse is asked for again
    "WsUnmarked",       \* a start with no reply does not mark the workstation
    "WsPairUnread",     \* the grant does not read that the workstation refused this run
    "WsPairMarks",      \* that refusal bars every run from the workstation
    "WsMarkStays",      \* the workstation's marks never end
    "PressureUnread",   \* a landing takes the pressed workstation while another member could take it
    "PressedBars",      \* the workstation's pressure bars a landing too
    "PressedWaits"      \* a run that passes over the pressed workstation waits for a faster host
}

ASSUME Break \in Breaks
ASSUME MaxGrants \in Nat
ASSUME Shape \in {"whole", "shared", "copy", "mixed", "held", "labels", "ws", "wswhole", "named",
                  "member", "runs", "faster", "turn", "turns", "load", "share", "shares", "own", "elsewhere",
                  "elsewherews", "elsewhereoff", "wsone", "wsmark", "pressed"}

\* The shape "held" (F-465): host a may be held by the operator. The shape "member" (F-635)
\* asks run 1 alone too, and may hold host a.
HeldShape == Shape = "held"
MemberShape == Shape = "member"
ElsewhereShape == Shape \in {"elsewhere", "elsewherews", "elsewhereoff", "wsone", "wsmark"}
\* The workstation takes the run as a job, or is a member that the config does not let take it.
WsMarkShape == Shape = "wsmark"
WsOneShape == Shape = "wsone"
WsJobShape == Shape = "elsewherews" \/ WsOneShape \/ WsMarkShape
WsOffShape == Shape = "elsewhereoff"
OneRun == HeldShape \/ MemberShape \/ (ElsewhereShape /\ ~WsMarkShape)

\* The shape "ws" (F-619): the workstation is a member, and host b the one remote member.
\* The shape "named" (F-623) is "ws" with a slot request naming host b.
\* The shape "wswhole" (F-959) is "ws" with two slots, and run 2 whole.
WsShape == Shape \in {"ws", "wswhole", "named"}
WsWholeShape == Shape = "wswhole"
NamedShape == Shape = "named"

\* The shape "runs" (F-820): host a alone registers, and takes one run at a time.
RunsShape == Shape = "runs"

\* The shape "own" (F-891): run 1 is host a's own. In both shapes its wrapper is on host a.
OwnShape == Shape = "own"
HasHome(r) == (OwnShape \/ ElsewhereShape) /\ r = 1
Home(r) == IF HasHome(r) THEN "a" ELSE "none"

\* The shape "faster" (F-904): run 2 may leave the slow host for the fast one.
FasterShape == Shape \in {"faster", "pressed"}
\* The shape "pressed" (F-1035): the workstation is a member too, and run 2 is a landing.
PressedShape == Shape = "pressed"
FastHost == "b"
SlowHost == "a"
WithHistory == IF FasterShape THEN {2} ELSE {}
\* What keeps the shape small: only run 1's job is sent, a caller does not leave, a host is not said
\* drained, and one thing at a time (a veto, a hold, a quiet window) bars the fast host. The other
\* shapes check those steps.
\* The shapes "turn", "turns" and "load" send none: a job there is one step (F-969).
\* So do "share" and "shares", where a whole run accepts a share (F-1030).
ShareShape == Shape \in {"share", "shares"}
TurnShape == Shape \in {"turn", "turns", "load"} \/ ShareShape
Sends(r) == (FasterShape => r = 1) /\ ~TurnShape

\* The remote members, which beat. The workstation is none of them.
Hosts == IF WsShape THEN {"b"} ELSE {"a", "b"}
OsOf == [h \in Hosts |-> IF h = "a" THEN "linux" ELSE "macos"]
CoresOf == [h \in Hosts |-> IF h = "a" \/ TurnShape THEN 2 ELSE 1]
MemOf == [h \in Hosts |-> IF h = "a" \/ TurnShape THEN 4 ELSE 2]
\* The labels each host declares (F-613): a database on a, a browser on b.
HasOf == [h \in Hosts |-> IF h = "a" THEN {"postgres"} ELSE {"browser"}]
\* The hosts whose entry names `runs:` (F-820), and its value: none outside the shape "runs".
Limited == IF RunsShape THEN {"a"} ELSE {}
RunsOf == [h \in Limited |-> 1]

\* Run 1 needs one core and two units of memory per core, on any host: a or b. A second lease of
\* run 1 on a, beside its lost one, fits a's room: only the run's own lease there keeps it off
\* (F-399). In the shape "whole" run 2 needs Linux, names host a, and takes it whole. In
\* "shared" it needs what run 1 does and takes no host whole, so the two runs' leases on b pass
\* its cores, and only the declared room keeps them apart there (Break_Pool_RoomIgnored). In
\* "copy" it needs what run 1 does, in run 1's copy (two runs of one agent, F-400): no two
\* leases of the two runs share a host, and only the copy's lease keeps run 2 off a host where
\* run 1's job is (Break_Pool_RunOnly). "mixed" is "copy" with run 1 not alone (F-402): run 2,
\* alone, is kept off a host where run 1's job holds their copy only by the copy run 1's lease
\* carries (Break_Pool_CopyUnwritten), while run 1 may be granted beside run 2's lease. In
\* "labels" the runs need what they do in "shared", and run 1 also needs the label only host a
\* declares (F-613): b fits run 1 in every other need, so only the labels keep it off b
\* (Break_Pool_LabelsIgnored).
\* In the shapes of a whole run's turn (F-969) run 2 is whole, 1 and 3 ask for ever, 4 is a landing.
Runs == IF Shape \in {"faster", "load"} THEN 1..3 ELSE IF TurnShape THEN 1..4 ELSE 1..2
\* In "share" 4 is no landing: it asks for ever too, and names host a. In "shares" 3 is whole.
Again == CASE Shape = "share" -> {1, 3, 4} [] Shape = "shares" -> {1, 4}
           [] OTHER -> IF TurnShape THEN {1, 3} ELSE {}
Landing(r) == TurnShape /\ ~ShareShape /\ r = 4
\* The cores of host h that work from outside the pool takes.
Load(h) == IF Shape = "load" /\ h = "a" THEN 1 ELSE 0
WholeShape == Shape = "whole"
CopyOf == [r \in Runs |-> IF Shape \in {"copy", "mixed"} THEN 1 ELSE r]
IsAlone == [r \in Runs |-> ~(Shape = "mixed" /\ r = 1)]
NeedOs == [r \in Runs |-> IF r = 2 /\ WholeShape THEN "linux" ELSE "any"]
\* In the shape "runs" run 2 names host a (F-820): its lease counts there as any other.
\* In the shape "faster" run 1 names the fast host, and run 3 the slow one (F-904).
NeedHost == [r \in Runs |->
    IF FasterShape THEN (CASE r = 1 -> FastHost [] r = 3 -> SlowHost [] OTHER -> "any")
    ELSE IF OwnShape \/ (r = 2 /\ (WholeShape \/ RunsShape)) \/ (r = 4 /\ ShareShape) THEN "a"
    ELSE "any"]
Whole == [r \in Runs |->
    (r = 2 /\ (WholeShape \/ TurnShape \/ WsWholeShape)) \/ (r = 3 /\ Shape = "shares")]
NeedCores == [r \in Runs |-> IF Whole[r] /\ TurnShape THEN 2 ELSE 1]
\* Run 2 accepts a share of one core (F-1030).
HasShare(r) == ShareShape /\ r = 2
\* The cores run r takes when it is granted whole, or not.
CoresAs(r, whole) == IF HasShare(r) /\ ~whole THEN 1 ELSE NeedCores[r]
NeedMemPerCore == [r \in Runs |-> IF r = 1 \/ ~WholeShape THEN 2 ELSE 1]
NeedMem(r) == NeedCores[r] * NeedMemPerCore[r]
MemAs(r, whole) == CoresAs(r, whole) * NeedMemPerCore[r]
NeedHas == [r \in Runs |-> IF r = 1 /\ (Shape \in {"labels", "member"} \/ WsShape)
                             THEN {"postgres"} ELSE {}]

\* The workstation (F-619): one heavy slot, the label "postgres", which b lacks, so run 1 goes
\* only to it and run 2 to either. Its local requests: a landing and a heavy run, each one unit.
\* Beside them, in the shape "named", a slot request naming host b (F-623): one heavy run there,
\* one core, under b's own slot, which only it leases. They are the requests outside the pool.
WsRoom == IF WsWholeShape THEN 2 ELSE 1
\* What a pool run needs there: one slot, and every slot for a whole one (F-959).
WsNeeds(r) == IF Whole[r] THEN WsRoom ELSE 1
WsHas == {"postgres"}
WsLocals == {"land", "heavy"}
Locals == WsLocals \cup {"named"}
NamedHost == "b"
LocalStates == {"idle", "queued", "held", "done", "refused"}

\* idle: not asked; queued; granted: holds a lease, its placement not yet sent; sent: its job
\* was sent to its host; done: a result was written; refused: at its caller's deadline, or its
\* placement refused once its caller was gone; lost: its job was ended by a hold that asked
\* `end`, and its waiter was told `lost held`; local: granted the workstation, where it runs
\* under its wrapper (F-619); nomember: refused at once, as no member can take it before its
\* deadline (F-635).
States == {"idle", "queued", "granted", "sent", "done", "refused", "lost", "local", "nomember",
           "unknown"}

\* Where a member's quiet window is against a run's deadline (F-635): none holds now, one holds
\* and opens before the deadline, or one holds and opens after it.
Quiets == {"no", "soon", "late"}

\* A host's hold: none, held keeping its work, or held with its work ended.
Holds == {"no", "keep", "end"}

\* A host: none (never registered), live (registered, not expired), expired, gone (expired
\* for the bound, so no job sent there runs any longer).
HostStates == {"none", "live", "expired", "gone"}

\* A lease: its run, host and fence; `st` granted (nothing sent), running (its job runs on the
\* host) or ended (its job ended there, its end not yet read); `lost` once its host expired
\* after its job was sent; `stop` once a hold that asked `end` marked it (F-465); `ws` when it
\* holds a unit of the workstation's too, which only the break RemoteTakesWs writes (F-623); `own`
\* when the run's wrapper holds it, not a job (F-891); `whole` when it was granted its host whole.
Leases == [r : Runs, h : Hosts, f : 1..MaxGrants, st : {"granted", "running", "ended"},
           lost : BOOLEAN, stop : BOOLEAN, ws : BOOLEAN, own : BOOLEAN, whole : BOOLEAN]

\* What bars every run from a host: nothing, a host that did not answer, or, only under
\* PairMarksHost and WsPairMarks, a refusal of one run.
Marks == {"no", "silent", "pair"}

VARIABLES
    rq,      \* r -> one of States
    waits,   \* r -> its caller still waits
    fence,   \* r -> its current fence, the id of its last grant, 0 before any
    result,  \* r -> the fence of the result written, 0 before any
    next,    \* the next lease id
    leases,  \* the unreleased leases
    hs,      \* h -> one of HostStates
    age,     \* h -> beat periods since its last beat, 0 or 1
    meas,    \* h -> the free cores its last beat measured, less what was granted since
    veto,    \* h -> its pressure vetoed new work at its last beat
    away,    \* h -> one of Marks since its last beat (the Scheduler's mark)
    tried,   \* h -> the runs whose placement there was refused since its last beat
    held,    \* h -> one of Holds: the operator's hold, its `host_holds` row (F-465)
    seen,    \* h -> the grant reads h held: rebuilt from the rows at a restart
    wsp,     \* the runs whose pool lease on the workstation is unreleased (F-619)
    lq,      \* n -> one of LocalStates: the requests outside the pool, the workstation's and b's
    wsveto,  \* the workstation's pressure bars the heavy class
    quiet,   \* h -> one of Quiets (F-635)
    said,    \* h -> the Scheduler said the held host h drained (F-716)
    worth,   \* r -> the fast host is expected to end r sooner than the free one, its wait counted
    past,    \* r -> the bound on r's wait has passed: for a faster host (F-904), or before a host
             \* is kept for the whole run r (F-969)
    idle,    \* h -> it has had no lease for long, and beats came since (F-969)
    ord,     \* the hosts granted a run but a landing, the last granted last (F-969)
    link,    \* the link to the wrapper's own host is up (F-891)
    wsjob,   \* run 1's job on the workstation; "gone": a restart ended it. "own": the wrapper's
    wsaway,  \* one of Marks for the workstation, within the mark's bound
    wstried  \* the runs whose placement there was refused within the bound

mark == <<wsaway, wstried>>
vars == <<rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried, held, seen, said,
          wsp, lq, wsveto, quiet, worth, past, idle, ord, link, wsjob, mark>>
fvars == <<worth, past, idle, ord, link, wsjob, mark>>
wsvars == <<wsp, lq, wsveto>>

-----------------------------------------------------------------------------

On(h) == {l \in leases : l.h = h}

RECURSIVE CoresIn(_), MemIn(_)
CoresIn(S) == IF S = {} THEN 0 ELSE LET l == CHOOSE l \in S : TRUE IN
              CoresAs(l.r, l.whole) + CoresIn(S \ {l})
MemIn(S) == IF S = {} THEN 0 ELSE LET l == CHOOSE l \in S : TRUE IN
            MemAs(l.r, l.whole) + MemIn(S \ {l})

\* Host h declares every label run r needs (F-613).
Covers(r, h) == NeedHas[r] \subseteq HasOf[h]

\* What host h has, against what run r needs, the labels aside.
FitsBare(r, h) ==
    /\ NeedOs[r] \in {"any", OsOf[h]}
    /\ NeedHost[r] \in {"any", h}
    /\ NeedCores[r] <= CoresOf[h]
    /\ NeedMem(r) <= MemOf[h]

\* What host h has, against what run r needs.
Fits(r, h) == FitsBare(r, h) /\ Covers(r, h)

\* The declared room: the host's unreleased leases, lost ones included, leave room for r, and,
\* on a host that names its most runs, are fewer than that (F-820; not under RunsIgnored).
DeclaredRoomAs(r, h, whole) ==
    /\ CoresIn(On(h)) + CoresAs(r, whole) <= CoresOf[h]
    /\ MemIn(On(h)) + MemAs(r, whole) <= MemOf[h]
    /\ h \in Limited /\ Break # "RunsIgnored" => Cardinality(On(h)) + 1 <= RunsOf[h]
DeclaredRoom(r, h) == DeclaredRoomAs(r, h, Whole[r])

\* The measured room: the beat's free cores, less those granted since, hold r. A host that
\* names its most runs has that limit in its place (F-902; not under MeasureBars).
MeasuredRoomAs(r, h, whole) ==
    CoresAs(r, whole) <= meas[h] \/ (h \in Limited /\ Break # "MeasureBars")
MeasuredRoom(r, h) == MeasuredRoomAs(r, h, Whole[r])

\* A whole run takes a host with nothing else on it, and nothing goes beside one.
AloneAs(h, whole) ==
    /\ whole => On(h) = {}
    /\ \A l \in On(h) : ~l.whole
Alone(r, h) == AloneAs(h, Whole[r])

\* The copy a lease carries: its run's, whether the run is alone or not (F-402); under
\* CopyUnwritten, none (0) for a run not alone, as F-400 wrote it.
LeaseCopy(l) == IF IsAlone[l.r] \/ Break # "CopyUnwritten" THEN CopyOf[l.r] ELSE 0

\* The run holds no lease on the host (F-399), and, when it is alone, no lease there carries
\* its copy: no job of that copy, another run's (F-400) or one not alone (F-402), running or not
\* yet read ended, holds it there. Under RunOnly only the run's own leases are read.
CopyFree(r, h) ==
    /\ \A l \in On(h) : l.r # r
    /\ IsAlone[r] /\ Break # "RunOnly" => \A l \in On(h) : LeaseCopy(l) # CopyOf[r]

\* The same on the workstation, where the leases are those of the runs in `wsp`.
WsCopyFree(r) == \A q \in wsp : q # r /\ (IsAlone[r] => CopyOf[q] # CopyOf[r])

\* Member h may still take run r before r's deadline (F-635): it fits, and is out, if at all,
\* only for its room or measure, a lease of the run's copy, its pressure veto, no fresh beat
\* or an away mark, or a quiet window that opens before the deadline. Held, or a window that
\* opens after the deadline: it cannot. `Pool.Place.final?/2` over `why_not/2`'s reasons.
InTime(r, h) ==
    /\ Fits(r, h)
    /\ ~seen[h]
    /\ quiet[h] # "late"

NoneInTime(r) == \A h \in Hosts : ~InTime(r, h)

\* The lease that is r's current grant.
Current(r) == {l \in leases : l.r = r /\ l.f = fence[r]}

\* The workstation's local leases held, and every lease holding one of its units (F-619): its
\* own pool grants, and a remote member's, which only RemoteTakesWs writes (F-623).
LocalHeld == Cardinality({n \in WsLocals : lq[n] = "held"})
WsHolds(r) == IF Break = "WsJoinsWhole" THEN 1 ELSE WsNeeds(r)
WsPoolHeld == LET whole == {r \in wsp : Whole[r]}
              IN Cardinality(wsp \ whole) + Cardinality(whole) * WsHolds(2)
WsUsed == WsPoolHeld + LocalHeld + Cardinality({l \in leases : l.ws})

\* The units the queue's hold keeps for a class below the landing: one per landing waiting.
Reserved == IF lq["land"] = "queued" THEN 1 ELSE 0

\* A beat's measure: any free cores up to what the host has, and a veto or none. In the shape
\* "faster" every core is free and only the fast host is vetoed, which keeps it small. In a whole
\* run's turn it is what the leases and the outside load leave, so an end shows at the next beat.
Measure(h) ==
    \E m \in 0..CoresOf[h], v \in BOOLEAN :
        /\ TurnShape => m = CoresOf[h] - Load(h) - CoresIn(On(h)) /\ ~v
        /\ FasterShape => m = CoresOf[h] /\ (v => h = FastHost /\ ~seen[h] /\ quiet[h] = "no")
        /\ meas' = [meas EXCEPT ![h] = m]
        /\ veto' = [veto EXCEPT ![h] = v]

\* A beat clears the host's away mark, and who was refused there.
Cleared(h) ==
    /\ away' = [away EXCEPT ![h] = "no"]
    /\ tried' = [tried EXCEPT ![h] = {}]

Init ==
    /\ rq = [r \in Runs |-> "idle"]
    /\ waits = [r \in Runs |-> FALSE]
    /\ fence = [r \in Runs |-> 0]
    /\ result = [r \in Runs |-> 0]
    /\ next = 1
    /\ leases = {}
    /\ hs = [h \in Hosts |-> "none"]
    /\ age = [h \in Hosts |-> 0]
    /\ meas = [h \in Hosts |-> 0]
    /\ veto = [h \in Hosts |-> FALSE]
    /\ away = [h \in Hosts |-> "no"]
    /\ tried = [h \in Hosts |-> {}]
    /\ held = [h \in Hosts |-> "no"]
    /\ seen = [h \in Hosts |-> FALSE]
    /\ wsp = {}
    /\ lq = [n \in Locals |-> "idle"]
    /\ wsveto = FALSE
    /\ quiet = [h \in Hosts |-> "no"]
    /\ said = [h \in Hosts |-> FALSE]
    /\ worth = [r \in Runs |-> FALSE]
    /\ past = [r \in Runs |-> FALSE]
    /\ idle = [h \in Hosts |-> FALSE]
    /\ ord = <<>>
    /\ link = TRUE
    /\ wsjob = "none"
    /\ wsaway = "no"
    /\ wstried = {}

\* A run is asked for with its needs, into the one queue. The shapes "held" and "member" ask
\* run 1 only. One no member can take before its deadline is refused at once (F-635).
Ask(r) ==
    /\ rq[r] = "idle"
    /\ ~OneRun \/ r = 1
    /\ IF MemberShape /\ NoneInTime(r) /\ Break # "SilentWait"
         THEN /\ rq' = [rq EXCEPT ![r] = "nomember"]
              /\ UNCHANGED waits
         ELSE /\ rq' = [rq EXCEPT ![r] = "queued"]
              /\ waits' = [waits EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, fence, result, next, leases, hs, age, meas, veto, away, tried>>

\* A host registers, first or after it expired, with a first beat. In the shape "member" b,
\* which lacks run 1's label whatever its beat, never does, which keeps the shape small.
\* (A missing beat keeps a run waiting there, F-635.)
Register(h) ==
    /\ hs[h] \in {"none", "expired", "gone"}
    /\ ~WsMarkShape
    /\ WsOneShape \/ MemberShape \/ RunsShape \/ OwnShape \/ Shape = "turn" => h = "a"
    /\ hs' = [hs EXCEPT ![h] = "live"]
    /\ age' = [age EXCEPT ![h] = 0]
    /\ Measure(h)
    /\ Cleared(h)
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, rq, waits, fence, result, next, leases>>

\* The framework beats a live host: renewed, with a new measure.
Beat(h) ==
    /\ hs[h] = "live"
    /\ age' = [age EXCEPT ![h] = 0]
    /\ Measure(h)
    /\ Cleared(h)
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, rq, waits, fence, result, next, leases, hs>>

\* A beat period passes with no beat.
Late(h) ==
    /\ hs[h] = "live"
    /\ FasterShape => h = FastHost
    /\ ~TurnShape
    /\ age[h] = 0
    /\ age' = [age EXCEPT ![h] = 1]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, rq, waits, fence, result, next, leases, hs, meas, veto, away, tried>>

\* The next period passes with no beat: the host expires, and every lease whose job was sent
\* there is lost to its run.
Expire(h) ==
    /\ hs[h] = "live"
    /\ age[h] = 1
    /\ hs' = [hs EXCEPT ![h] = "expired"]
    /\ leases' = {IF l.h = h /\ l.st # "granted" THEN [l EXCEPT !.lost = TRUE] ELSE l :
                    l \in leases}
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, rq, waits, fence, result, next, age, meas, veto, away, tried>>

\* The expired host passes the bound. Every job sent there has ended on it by then, by its own
\* timeout, which is the environment's promise the bound rests on. The host's own run has none.
Gone(h) ==
    /\ hs[h] = "expired"
    /\ \A l \in On(h) : l.st # "running" \/ l.own
    /\ hs' = [hs EXCEPT ![h] = "gone"]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, rq, waits, fence, result, next, leases, age, meas, veto, away, tried>>

\* A lost lease of a host past the bound is released (`host_lost`), its end never read.
ReleaseLost(l) ==
    /\ l \in leases
    /\ l.lost
    /\ hs[l.h] = "gone" \/ Break = "ReleaseEarly"
    /\ ~l.own \/ Break = "OwnReleased"
    /\ leases' = leases \ {l}
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, rq, waits, fence, result, next, hs, age, meas, veto, away, tried>>

\* Host f is out for run r only for its room, as a lease on it not lost holds that (F-904).
OutForRoom(r, f) ==
    /\ hs[f] = "live" /\ age[f] = 0 /\ ~veto[f] /\ away[f] = "no" /\ ~seen[f] /\ quiet[f] = "no"
    /\ Fits(r, f) /\ CopyFree(r, f) /\ r \notin tried[f]
    /\ ~DeclaredRoom(r, f)
    /\ \E l \in On(f) : ~l.lost

\* Run r has history on both hosts, and is expected to end sooner on the fast one than on h.
Worthy(r, h) == r \in WithHistory /\ h = SlowHost /\ worth[r]

\* The workstation's pressure bars run r: a landing's never is (F-1035).
WsBars(r) == wsveto /\ ~(PressedShape /\ r = 2 /\ Break # "PressedBars")

\* The workstation has a slot for the landing r, and is under pressure: it is passed over for a
\* member that can take r now.
PassesOver(r) ==
    /\ PressedShape /\ r = 2 /\ wsveto
    /\ WsUsed + 1 + Reserved <= WsRoom

\* Run r may leave the free host h for the faster one: the design's rule, whatever the break.
MayWait(r, h) == Worthy(r, h) /\ ~past[r] /\ OutForRoom(r, FastHost) /\ ~PassesOver(r)

\* The grant's own reading of it.
HeldBack(r, h) ==
    CASE Break = "SlowAtOnce" -> FALSE
      [] Break = "WaitPastBound" -> Worthy(r, h) /\ OutForRoom(r, FastHost)
      [] Break = "PressedWaits" -> Worthy(r, h) /\ ~past[r] /\ OutForRoom(r, FastHost)
      [] Break = "WaitForOut" -> Worthy(r, h) /\ ~past[r] /\ ~DeclaredRoom(r, FastHost)
      [] OTHER -> MayWait(r, h)

\* A run asked before r is held back, which bars r only under HeldBackBlocks.
BehindHeld(r) == \E q \in Runs, h \in Hosts : q < r /\ rq[q] = "queued" /\ MayWait(q, h)

\* Host h takes runs (F-1030): it answers, nobody holds it, no whole run has it, and it is not in
\* `kept`, the hosts kept for another request. A full one does: its runs end.
TakesRuns(h, kept) ==
    /\ hs[h] = "live" /\ age[h] = 0 /\ away[h] = "no" /\ ~seen[h] /\ quiet[h] = "no"
    /\ h \notin kept
    /\ \A l \in On(h) : ~l.whole

\* Run r may close host h to every other run: another host takes runs, and so does one for each
\* other waiting run that fits h.
Closable(r, h, kept) ==
    LET others == {g \in Hosts \ {h} : TakesRuns(g, kept)} IN
    /\ others # {}
    /\ \A p \in Runs \ {r} : rq[p] = "queued" /\ Fits(p, h) => \E g \in others : Fits(p, g)

\* The turn's own reading of it.
MayClose(r, h, kept) ==
    CASE ~HasShare(r) \/ Break = "KeptAlone" -> TRUE
      [] Break = "LeftOut" -> \E g \in Hosts \ {h} : TakesRuns(g, kept)
      [] OTHER -> Closable(r, h, kept)

\* Host h may be kept for the whole run q: it fits, and is out for its room alone, or not at all.
\* One with no lease for long and still no room by its measure has load from outside the pool.
MayKeepBut(q, h, kept) ==
    /\ h \notin kept
    /\ MayClose(q, h, kept)
    /\ hs[h] = "live" /\ age[h] = 0 /\ ~veto[h] /\ away[h] = "no" /\ ~seen[h] /\ quiet[h] = "no"
    /\ Fits(q, h) /\ CopyFree(q, h) /\ q \notin tried[h]
    /\ On(h) = {} /\ idle[h] /\ Break # "LoadHeld" => MeasuredRoom(q, h)
MayKeep(q, h) == MayKeepBut(q, h, {})

\* The place in `ord` of host h's newest grant that is not a landing's, 0 with none.
Newest(h) ==
    IF \E i \in 1..Len(ord) : ord[i] = h THEN CHOOSE i \in 1..Len(ord) : ord[i] = h ELSE 0

\* The host kept for q: the one whose newest grant is oldest, a before b.
Pick(q, h) ==
    /\ MayKeep(q, h)
    /\ \A g \in Hosts \ {h} : MayKeep(q, g) =>
         Newest(h) < Newest(g) \/ (Newest(h) = Newest(g) /\ h = "a")

\* Host h is kept for a whole run past its bound that still waits (F-969): the design's rule.
WaitsPast(q) == TurnShape /\ Whole[q] /\ past[q] /\ rq[q] = "queued"
\* The turn is the first one's that has such a host. Run 3 is ahead of run 2 (F-1030).
HasTurn(q) ==
    /\ WaitsPast(q) /\ \E h \in Hosts : MayKeep(q, h)
    /\ ~\E p \in Runs : p > q /\ WaitsPast(p) /\ \E h \in Hosts : MayKeep(p, h)
Kept(h) == \E q \in Runs : HasTurn(q) /\ Pick(q, h)
\* The hosts kept from run r: another run's.
KeptOff(r) == {h \in Hosts : \E q \in Runs \ {r} : HasTurn(q) /\ Pick(q, h)}

\* The run r with a share takes it (F-1030): no host can be had whole, or its bound has passed
\* and the turn is another run's.
ShareDue(r) ==
    \/ ~\E h \in Hosts : MayKeepBut(r, h, KeptOff(r))
    \/ past[r] /\ ~HasTurn(r)

\* A run is granted host h whole: one with a share when it may close h and h is free for it whole.
WholeHere(r, h) ==
    IF HasShare(r)
      THEN /\ Closable(r, h, KeptOff(r)) \/ Break = "WholeAnyway"
           /\ MeasuredRoomAs(r, h, TRUE) /\ DeclaredRoomAs(r, h, TRUE) /\ AloneAs(h, TRUE)
      ELSE Whole[r] /\ (Break = "StrictShared" => Closable(r, h, KeptOff(r)))

\* The grant's own reading of when a run takes no whole host.
ShareGiven(r) ==
    CASE Break = "ShareWaits" -> ShareDue(r) /\ past[r]
      [] Break = "ShareFirst" -> TRUE
      [] OTHER -> ShareDue(r)

\* The grant's own reading of it.
KeptFrom(r, h) ==
    /\ TurnShape /\ ~Landing(r)
    /\ CASE Break = "NoTurn" -> FALSE
         [] Break = "TurnOutlives" ->
              ~Whole[r] /\ \E q \in Runs : Whole[q] /\ past[q] /\ Pick(q, h)
         [] OTHER -> h \in KeptOff(r)

\* A lease's id. A run that asks for ever has one lease at a time, so its number serves (F-969).
Id(r) == IF TurnShape THEN r ELSE next

\* The grant: one step that reads the host's state and last beat, the run's needs, and the
\* host's leases, and writes the lease with its host and a new fence. Only a fresh beat counts.
Grant(r, h) == LET whole == WholeHere(r, h) IN
    /\ rq[r] = "queued"
    /\ waits[r]
    /\ next <= MaxGrants
    /\ (hs[h] = "live" /\ age[h] = 0) \/ Break = "GrantExpired"
    /\ FitsBare(r, h) \/ Break = "NeedsIgnored"
    /\ Covers(r, h) \/ Break \in {"NeedsIgnored", "LabelsIgnored"}
    /\ ~veto[h] \/ Break = "VetoIgnored"
    /\ away[h] = "no"
    \* `tried` holds the runs of a silent host too, which the code does not keep (AwayUnmarked).
    /\ r \notin tried[h] \/ Break \in {"AwayUnmarked", "PairUnread"}
    /\ ~seen[h] \/ Break = "GrantWhileHeld"
    /\ quiet[h] = "no"
    /\ HasShare(r) /\ ~whole => ShareGiven(r)
    /\ MeasuredRoomAs(r, h, whole)
    /\ DeclaredRoomAs(r, h, whole) \/ Break = "RoomIgnored"
    /\ AloneAs(h, whole) \/ Break = "WholeShared"
    /\ CopyFree(r, h) \/ Break = "BesideOwn"
    /\ h = Home(r) => link \/ Break = "OwnUnlinked"
    /\ ~HeldBack(r, h)
    /\ ~KeptFrom(r, h)
    /\ Break = "HeldBackBlocks" => ~BehindHeld(r)
    \* Under RemoteTakesWs the request carries a workstation unit, which the queue checks too.
    /\ Break = "RemoteTakesWs" => WsUsed + 1 + Reserved <= WsRoom
    /\ rq' = [rq EXCEPT ![r] = "granted"]
    /\ fence' = [fence EXCEPT ![r] = Id(r)]
    /\ next' = IF TurnShape THEN next ELSE next + 1
    /\ leases' = leases \cup {[r |-> r, h |-> h, f |-> Id(r), st |-> "granted", lost |-> FALSE,
                                stop |-> FALSE, ws |-> Break = "RemoteTakesWs", whole |-> whole,
                                own |-> h = Home(r) \/ (Break = "OwnForOther" /\ HasHome(r))]}
    /\ meas' = [meas EXCEPT ![h] = IF @ < CoresAs(r, whole) THEN 0 ELSE @ - CoresAs(r, whole)]
    /\ idle' = [idle EXCEPT ![h] = FALSE]
    /\ ord' = IF TurnShape /\ ~Landing(r) THEN Append(SelectSeq(ord, LAMBDA g : g # h), h) ELSE ord
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, worth, past, link, wsjob, mark, held, seen, said, waits, result, hs, age, veto, away, tried>>

\* The placement on the granted host, sent once the host answers while it is live and its
\* lease is not marked to end (F-465: Jobs reads the mark just before the start). A wrapper on its
\* own host hears of the grant over the link, and starts the command.
Place(l) ==
    /\ l \in leases
    /\ l.st = "granted"
    /\ Sends(l.r)
    /\ rq[l.r] = "granted"
    /\ hs[l.h] = "live"
    /\ l.own => link
    /\ ~l.stop
    /\ leases' = (leases \ {l}) \cup {[l EXCEPT !.st = "running"]}
    /\ rq' = [rq EXCEPT ![l.r] = "sent"]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, waits, fence, result, next, hs, age, meas, veto, away, tried>>

\* The placement refused, nothing sent: `why` "away" when the host did not answer at the send or
\* is no longer live, which marks it away to the grant until its next beat (not under
\* AwayUnmarked). "pair" when it answered and refused, which bars this run alone until then.
\* "run" when every host would refuse the run, which ends it.
\* The lease is released, and the run is back in the queue while its caller waits.
RefusedRun(r, why) ==
    LET ends == ~waits[r] \/ why = "run" \/ (why = "pair" /\ Break = "PairEndsRun") IN
    /\ rq' = [rq EXCEPT ![r] = IF ends THEN "refused" ELSE "queued"]
    /\ waits' = [waits EXCEPT ![r] = @ /\ ~ends]

Refuse(l, why) ==
    /\ l \in leases
    /\ l.st = "granted"
    /\ Sends(l.r)
    /\ rq[l.r] = "granted"
    /\ leases' = IF Break = "PlaceKeepsLease" THEN leases ELSE leases \ {l}
    /\ RefusedRun(l.r, why)
    /\ away' = [away EXCEPT ![l.h] =
                  CASE why = "away" /\ Break # "AwayUnmarked" -> "silent"
                    [] why = "pair" /\ Break = "PairMarksHost" -> "pair"
                    [] OTHER -> @]
    /\ tried' = IF why = "run" THEN tried ELSE [tried EXCEPT ![l.h] = @ \cup {l.r}]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, fence, result, next, hs, age, meas, veto>>

\* A job ends on its host, whether or not the host answers.
End(l) ==
    /\ l \in leases
    /\ l.st = "running"
    /\ leases' = (leases \ {l}) \cup {[l EXCEPT !.st = "ended"]}
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, rq, waits, fence, result, next, hs, age, meas, veto, away, tried>>

\* A job's end is read from its host once it answers, and the lease is released. Its result
\* is written only when its fence is the run's current one; else it is dropped. A run refused
\* keeps that answer; its late result is still written, as a late end is handed on.
Read(l) ==
    /\ l \in leases
    /\ l.st = "ended"
    /\ l.own => link
    /\ leases' = leases \ {l}
    /\ IF l.f = fence[l.r] \/ Break = "NoFence"
         THEN /\ result' = [result EXCEPT ![l.r] = l.f]
              /\ rq' = [rq EXCEPT ![l.r] = IF @ \in {"queued", "sent"} THEN "done" ELSE @]
         ELSE UNCHANGED <<result, rq>>
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, waits, fence, next, hs, age, meas, veto, away, tried>>

\* A run whose current lease was lost goes back to the queue while its caller waits, to be
\* granted again. Under RegrantEarly a host only late is taken as lost.
Requeue(r) ==
    /\ rq[r] = "sent"
    /\ waits[r]
    /\ \E l \in Current(r) :
        /\ ~l.own \/ Break = "OwnAskedAgain"
        /\ \/ l.lost
           \/ Break = "RegrantEarly" /\ hs[l.h] = "live" /\ age[l.h] = 1
    /\ rq' = [rq EXCEPT ![r] = "queued"]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, waits, fence, result, next, leases, hs, age, meas, veto, away, tried>>

\* A queued run's caller reaches its deadline, or goes: refused, holding nothing.
Deadline(r) ==
    /\ rq[r] = "queued"
    /\ TurnShape => Whole[r]
    /\ rq' = [rq EXCEPT ![r] = "refused"]
    /\ waits' = [waits EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, fence, result, next, leases, hs, age, meas, veto, away, tried>>

\* The caller of a granted or sent run stops waiting; its run goes on, and is not granted again.
Leave(r) ==
    /\ ~FasterShape /\ ~TurnShape
    /\ rq[r] \in {"granted", "sent"}
    /\ waits[r]
    /\ waits' = [waits EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, rq, fence, result, next, leases, hs, age, meas, veto, away, tried>>

\* The operator holds host a (F-465): one write of its row, read by every grant after it.
\* `how` "end" also marks to end every lease on the host not yet released (every one `leases`
\* holds); "keep" changes no lease.
Hold(h, how) ==
    /\ (OneRun /\ ~ElsewhereShape /\ h = "a") \/ (Shape = "turns" /\ h = "a" /\ how = "keep") \/ (ShareShape /\ how = "keep") \/ (FasterShape /\ h = FastHost /\ how = "keep" /\ ~veto[h] /\ quiet[h] = "no")
    /\ held[h] = "no"
    /\ held' = [held EXCEPT ![h] = how]
    /\ seen' = [seen EXCEPT ![h] = TRUE]
    /\ leases' = IF how = "end"
                   THEN {IF l.h = h THEN [l EXCEPT !.stop = TRUE] ELSE l : l \in leases}
                   ELSE IF Break = "WholeCut" THEN {[l EXCEPT !.whole = FALSE] : l \in leases}
                   ELSE leases
    /\ UNCHANGED <<said, wsp, lq, wsveto, quiet, fvars, rq, waits, fence, result, next, hs, age, meas, veto, away, tried>>

\* The operator releases the host: its row goes, and grants go there again. A lease marked to
\* end stays so.
Release(h) ==
    /\ held[h] # "no"
    /\ held' = [held EXCEPT ![h] = "no"]
    /\ seen' = [seen EXCEPT ![h] = FALSE]
    /\ said' = [said EXCEPT ![h] = FALSE]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried>>

\* The Scheduler restarts and reads the hold rows again. Under HoldInMemory nothing is read
\* back, and the hold is lost. (The away mark's loss at a restart is F-394's, and not modeled
\* here.)
Restart ==
    /\ HeldShape
    /\ seen' = [h \in Hosts |-> held[h] # "no" /\ Break # "HoldInMemory"]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried,
                   held, said>>

\* The Scheduler says the held host drained (F-716): the hosts' read shows it, and `notify` is
\* told once, at the release that left the host no lease, or at the hold when it had none. It
\* reads the rows in the same step. Under DrainEarly it says so with a lease still open.
Drained(h) ==
    /\ ~FasterShape /\ ~TurnShape
    /\ held[h] # "no"
    /\ ~said[h]
    /\ On(h) = {} \/ Break = "DrainEarly"
    /\ said' = [said EXCEPT ![h] = TRUE]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, rq, waits, fence, result, next, leases, hs, age, meas,
                   veto, away, tried, held, seen>>

\* Jobs reads its lease marked to end while its job runs: it cancels the job (`End`, fair for
\* such a lease) and tells the run's waiter `lost held`. The run's end is then that answer.
Tell(r) ==
    /\ rq[r] = "sent"
    /\ waits[r]
    /\ \E l \in Current(r) : l.stop /\ l.st = "running"
    /\ rq' = [rq EXCEPT ![r] = "lost"]
    /\ waits' = [waits EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, fence, result, next, leases, hs, age, meas, veto, away, tried>>

-----------------------------------------------------------------------------
\* No member in time (F-635).

\* A quiet window starts on host a, opening before run 1's deadline or after it.
QuietStarts(h, when) ==
    /\ (MemberShape /\ h = "a") \/ (FasterShape /\ h = FastHost /\ when = "soon" /\ ~veto[h] /\ ~seen[h])
    /\ quiet[h] = "no"
    /\ quiet' = [quiet EXCEPT ![h] = when]
    /\ UNCHANGED <<fvars, wsp, lq, wsveto, rq, waits, fence, result, next, leases, hs, age, meas, veto,
                   away, tried, held, seen, said>>

\* A window that opens before the deadline opens. One that opens after it holds till then.
QuietEnds(h) ==
    /\ quiet[h] = "soon"
    /\ quiet' = [quiet EXCEPT ![h] = "no"]
    /\ UNCHANGED <<fvars, wsp, lq, wsveto, rq, waits, fence, result, next, leases, hs, age, meas, veto,
                   away, tried, held, seen, said>>

\* A placement pass finds no member that can take the waiting run before its deadline, and
\* refuses it `no_member`. Under EarlyRefuse it refuses as soon as no member takes it now.
NoMember(r) ==
    /\ MemberShape /\ rq[r] = "queued"
    /\ Break # "SilentWait"
    /\ IF Break = "EarlyRefuse"
         THEN \A h \in Hosts : ~ENABLED Grant(r, h)
         ELSE NoneInTime(r)
    /\ rq' = [rq EXCEPT ![r] = "nomember"]
    /\ waits' = [waits EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, fence, result, next, leases, hs, age, meas,
                   veto, away, tried>>

MemberNext ==
    \/ \E h \in Hosts, when \in {"soon", "late"} : QuietStarts(h, when)
    \/ \E h \in Hosts : QuietEnds(h)
    \/ \E r \in Runs : NoMember(r)

-----------------------------------------------------------------------------
\* Waiting for a faster host (F-904).

\* A lease starts, ends or overruns, or a request ahead comes or goes: what run r expects of the
\* fast host changes, either way.
Expect(r) ==
    /\ r \in WithHistory /\ rq[r] = "queued"
    /\ worth' = [worth EXCEPT ![r] = ~@]
    /\ UNCHANGED <<past, idle, ord, link, wsjob, mark, quiet>>
    /\ UNCHANGED <<wsp, lq, wsveto, rq, waits, fence, result, next, leases, hs, age, meas, veto,
                   away, tried, held, seen, said>>

\* The bound on run r's wait passes.
PastBound(r) ==
    /\ r \in WithHistory \/ (TurnShape /\ Whole[r])
    /\ rq[r] = "queued" /\ ~past[r]
    /\ past' = [past EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<worth, idle, ord, link, wsjob, mark, quiet>>
    /\ UNCHANGED <<wsp, lq, wsveto, rq, waits, fence, result, next, leases, hs, age, meas, veto,
                   away, tried, held, seen, said>>

FasterNext == \E r \in Runs : Expect(r) \/ PastBound(r)

-----------------------------------------------------------------------------
\* A whole run's turn (F-969).

\* A run ends and its lease is released. One that asks for ever is in the queue again.
Finish(l) ==
    /\ TurnShape /\ l \in leases
    /\ leases' = leases \ {l}
    /\ rq' = [rq EXCEPT ![l.r] = IF l.r \in Again THEN "queued" ELSE "done"]
    /\ UNCHANGED fvars /\ UNCHANGED quiet
    /\ UNCHANGED <<wsp, lq, wsveto, waits, fence, result, next, hs, age, meas, veto, away, tried,
                   held, seen, said>>

\* Host h has had no lease for long: longer than a beat's period, so its measure shows its last end.
IdleLong(h) ==
    /\ TurnShape /\ ~ShareShape /\ hs[h] = "live" /\ On(h) = {} /\ ~idle[h]
    /\ meas[h] = CoresOf[h] - Load(h)
    /\ idle' = [idle EXCEPT ![h] = TRUE]
    /\ UNCHANGED <<worth, past, ord, link, wsjob, mark, quiet>>
    /\ UNCHANGED <<wsp, lq, wsveto, rq, waits, fence, result, next, leases, hs, age, meas, veto,
                   away, tried, held, seen, said>>

TurnNext == (\E l \in leases : Finish(l)) \/ (\E h \in Hosts : IdleLong(h))

-----------------------------------------------------------------------------
\* The workstation as a member (F-619).

\* The same without the mark that bars every run.
Unbarred(r, h) ==
    /\ rq[r] = "queued" /\ waits[r] /\ next <= MaxGrants
    /\ hs[h] = "live" /\ age[h] = 0 /\ ~veto[h] /\ ~seen[h] /\ quiet[h] = "no"
    /\ r \notin tried[h]
    /\ Fits(r, h) /\ DeclaredRoom(r, h) /\ Alone(r, h) /\ CopyFree(r, h)

\* Host h is open to queued run r: every guard of the grant but the measure and the wait for a
\* faster host, whatever the break.
Open(r, h) ==
    /\ away[h] = "no" /\ Unbarred(r, h)

\* Host h can take run r now. The wrapper's own host can't while its link is down (F-891).
Able(r, h) == Open(r, h) /\ MeasuredRoom(r, h) /\ (h = Home(r) => link)

\* Under WsApart each grant counts only its own kind: a pool grant the pool's leases there, a
\* local one the local leases.
PoolCounts == IF Break = "WsApart" THEN WsPoolHeld ELSE WsUsed
LocalCounts == IF Break = "WsApart" THEN LocalHeld ELSE WsUsed

\* A local request is asked for on the workstation, into the same queue; in the shape "named",
\* the slot request naming b too.
AskLocal(n) ==
    /\ WsShape \/ WsJobShape \/ (PressedShape /\ n = "land")
    /\ n = "named" => NamedShape
    /\ lq[n] = "idle"
    /\ lq' = [lq EXCEPT ![n] = "queued"]
    /\ UNCHANGED <<wsp, wsveto, quiet, fvars>>
    /\ UNCHANGED <<rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried, held,
                   seen, said>>

\* A local lease: the landing within the room; the heavy run within the room less the landing's
\* hold, and only while the pressure does not bar the heavy class.
GrantLocal(n) ==
    /\ n \in WsLocals
    /\ lq[n] = "queued"
    /\ n = "heavy" => ~wsveto
    /\ LocalCounts + 1 + (IF n = "heavy" THEN Reserved ELSE 0) <= WsRoom
    /\ lq' = [lq EXCEPT ![n] = "held"]
    /\ UNCHANGED <<wsp, wsveto, quiet, fvars>>
    /\ UNCHANGED <<rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried, held,
                   seen, said>>

\* A local lease's holder ends, which releases it.
EndLocal(n) ==
    /\ lq[n] = "held"
    /\ lq' = [lq EXCEPT ![n] = "done"]
    /\ UNCHANGED <<wsp, wsveto, quiet, fvars>>
    /\ UNCHANGED <<rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried, held,
                   seen, said>>

\* The slot request naming b (F-623): refused `{:pool_host, b}`, since b is a pool host, and
\* under NamedOnPool granted by b's own slot, which no pool lease counts, as the pool's room
\* counts no slot lease. Its run ends at `EndLocal`.
GrantNamed ==
    /\ lq["named"] = "queued"
    /\ Break = "NamedOnPool"
    /\ lq' = [lq EXCEPT !["named"] = "held"]
    /\ UNCHANGED <<wsp, wsveto, quiet, fvars>>
    /\ UNCHANGED <<rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried, held,
                   seen, said>>

RefuseNamed ==
    /\ lq["named"] = "queued"
    /\ Break # "NamedOnPool"
    /\ lq' = [lq EXCEPT !["named"] = "refused"]
    /\ UNCHANGED <<wsp, wsveto, quiet, fvars>>
    /\ UNCHANGED <<rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried, held,
                   seen, said>>

\* The pool grants run r the workstation: one step that reads every lease on it and the units the
\* landing holds, and writes the lease with a new fence. Its pressure vetoes it, as a beat's
\* veto does a remote member's. Nothing is placed: the run's wrapper runs it. A run whose wrapper
\* is on another host has a job here (F-891).
GrantWs(r) ==
    /\ WsShape \/ WsJobShape \/ PressedShape \/ (WsOffShape /\ Break = "WsUnasked")
    /\ NeedHost[r] = "any"
    /\ rq[r] = "queued"
    /\ waits[r]
    /\ next <= MaxGrants
    /\ NeedHas[r] \subseteq WsHas \/ Break \in {"NeedsIgnored", "LabelsIgnored"}
    /\ ~WsBars(r) \/ Break = "VetoIgnored"
    /\ WsCopyFree(r)
    /\ wsaway = "no"
    /\ r \notin wstried \/ Break \in {"WsUnmarked", "WsPairUnread"}
    \* F-959: a whole run takes a remote member that can take it now before the workstation.
    /\ (Whole[r] \/ WsJobShape) /\ Break # "WsFirst" => ~\E h \in Hosts : Able(r, h)
    /\ PassesOver(r) /\ Break # "PressureUnread" => ~\E h \in Hosts : Able(r, h)
    /\ Break = "WsWaitsFull" => ~\E h \in Hosts : hs[h] = "live" /\ Fits(r, h)
    /\ PoolCounts + (IF Break = "WsWholeJoins" THEN 1 ELSE WsNeeds(r))
         + (IF Break = "LandingRoomTaken" THEN 0 ELSE Reserved) <= WsRoom
    /\ rq' = [rq EXCEPT ![r] = IF ElsewhereShape THEN "granted" ELSE "local"]
    /\ fence' = [fence EXCEPT ![r] = next]
    /\ next' = next + 1
    /\ wsp' = wsp \cup {r}
    /\ wsjob' = IF ~ElsewhereShape THEN wsjob
                ELSE IF Break = "WsForWrapper" THEN "own" ELSE "granted"
    /\ UNCHANGED <<lq, wsveto, quiet, worth, past, idle, ord, link, mark>>
    /\ UNCHANGED <<held, seen, said, waits, result, leases, hs, age, meas, veto, away, tried>>

\* The run's wrapper ends: its lease is released and its end is the run's, under its fence.
WsEnd(r) ==
    /\ WsShape
    /\ r \in wsp
    /\ wsp' = wsp \ {r}
    /\ result' = [result EXCEPT ![r] = fence[r]]
    /\ rq' = [rq EXCEPT ![r] = "done"]
    /\ UNCHANGED <<lq, wsveto, quiet, fvars>>
    /\ UNCHANGED <<held, seen, said, waits, fence, next, leases, hs, age, meas, veto, away, tried>>

\* Run r's job on the workstation is `from`, and is `to` next.
WsJobTurns(r, from, to) ==
    /\ r \in wsp /\ wsjob = from /\ wsjob' = to
    /\ UNCHANGED <<lq, wsveto, quiet, worth, past, idle, ord, link>>
    /\ UNCHANGED <<held, seen, said, fence, next, leases, hs, age, meas, veto, away, tried>>

\* The job is sent there. No link is needed: its log and its end wait for the link.
WsPlace(r) ==
    /\ WsJobTurns(r, "granted", "running")
    /\ rq' = [rq EXCEPT ![r] = "sent"]
    /\ UNCHANGED <<wsp, result, waits, mark>>

\* The placement is refused, or cut before anything was sent, as any host's `Refuse`. "away" is
\* a start with no reply, whose fence was taken.
WsRefuse(r, why) ==
    /\ WsJobTurns(r, "granted", "none")
    /\ wsp' = wsp \ {r}
    /\ RefusedRun(r, why)
    /\ IF why \in {"away", "pair"} /\ WsMarkShape
         THEN /\ wstried' = wstried \cup {r}
              /\ wsaway' = CASE why = "away" /\ Break # "WsUnmarked" -> "silent"
                             [] why = "pair" /\ Break = "WsPairMarks" -> "pair"
                             [] OTHER -> wsaway
         ELSE UNCHANGED mark
    /\ UNCHANGED result

\* The marks' bound has passed.
WsMarkEnds ==
    /\ (wsaway # "no" \/ wstried # {}) /\ Break # "WsMarkStays"
    /\ wsaway' = "no" /\ wstried' = {}
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, worth, past, idle, ord, link, wsjob>>
    /\ UNCHANGED <<rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried, held,
                   seen, said>>

\* The job ends with an exit file, or the workstation restarts, and there is none.
WsJobEnds(r) ==
    /\ WsJobTurns(r, "running", "over") \/ WsJobTurns(r, "running", "gone")
    /\ UNCHANGED <<wsp, rq, result, waits, mark>>

\* Its end is read, and the lease is released.
WsRead(r) ==
    /\ UNCHANGED <<waits, mark>>
    /\ \/ /\ WsJobTurns(r, "over", "none")
          /\ wsp' = wsp \ {r}
          /\ result' = [result EXCEPT ![r] = fence[r]]
          /\ rq' = [rq EXCEPT ![r] = "done"]
       \/ /\ WsJobTurns(r, "gone", "none")
          /\ wsp' = wsp \ {r}
          /\ rq' = [rq EXCEPT ![r] = IF Break = "WsRunAgain" /\ waits[r] THEN "queued" ELSE "unknown"]
          /\ UNCHANGED result

\* The workstation's pressure rises past the heavy class's level, or falls back.
WsPressure ==
    /\ WsShape \/ WsJobShape \/ PressedShape
    /\ wsveto' = ~wsveto
    /\ UNCHANGED <<wsp, lq, quiet, fvars>>
    /\ UNCHANGED <<rq, waits, fence, result, next, leases, hs, age, meas, veto, away, tried, held,
                   seen, said>>

WsNext ==
    \/ \E n \in Locals : AskLocal(n) \/ GrantLocal(n) \/ EndLocal(n)
    \/ \E r \in Runs : GrantWs(r) \/ WsEnd(r)
    \/ \E r \in Runs : WsPlace(r) \/ WsJobEnds(r) \/ WsRead(r)
    \/ \E r \in Runs, why \in {"away", "pair", "run"} : WsRefuse(r, why)
    \/ WsMarkEnds
    \/ GrantNamed \/ RefuseNamed
    \/ WsPressure

\* The link to the wrapper's own host is cut, or is back (F-891). The host's beat does not use it.
LinkTurns ==
    /\ ElsewhereShape
    /\ link' = ~link
    /\ UNCHANGED <<worth, past, idle, ord, wsjob, mark, quiet>>
    /\ UNCHANGED <<wsp, lq, wsveto, rq, waits, fence, result, next, leases, hs, age, meas, veto, away,
                   tried, held, seen, said>>

\* Only under RunAskedAgain: a run refused for its own reason goes back to the queue.
AskAgain(r) ==
    /\ Break = "RunAskedAgain" /\ rq[r] = "refused"
    /\ rq' = [rq EXCEPT ![r] = "queued"]
    /\ waits' = [waits EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<wsp, lq, wsveto, quiet, fvars, held, seen, said, fence, result, next, leases, hs, age, meas, veto, away, tried>>

Next ==
    \/ LinkTurns
    \/ \E r \in Runs : Ask(r) \/ Requeue(r) \/ Deadline(r) \/ Leave(r) \/ Tell(r) \/ AskAgain(r)
    \/ \E r \in Runs, h \in Hosts : Grant(r, h)
    \/ \E h \in Hosts : Register(h) \/ Beat(h) \/ Late(h) \/ Expire(h) \/ Gone(h)
    \/ \E l \in leases : Place(l) \/ End(l) \/ Read(l) \/ ReleaseLost(l)
    \/ \E l \in leases, why \in {"away", "pair", "run"} : Refuse(l, why)
    \/ \E h \in Hosts, how \in {"keep", "end"} : Hold(h, how)
    \/ \E h \in Hosts : Release(h) \/ Drained(h)
    \/ Restart
    \/ WsNext
    \/ MemberNext
    \/ FasterNext
    \/ TurnNext

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A r \in Runs : WF_vars((\E h \in Hosts : Grant(r, h)) \/ GrantWs(r)) /\ WF_vars(Deadline(r))
    /\ \A r \in Runs : WF_vars(Tell(r))
    /\ \A f \in 1..MaxGrants : WF_vars(\E l \in leases : l.f = f /\ l.stop /\ End(l))

\* The shape "member" (F-635): a pass that finds no member in time is fair, a deadline is not.
MemberSpec ==
    /\ Init /\ [][Next]_vars
    /\ \A r \in Runs : WF_vars(\E h \in Hosts : Grant(r, h)) /\ WF_vars(NoMember(r))

\* The shape "wsmark": the mark's bound passes.
MarkSpec == Spec /\ WF_vars(WsMarkEnds)

\* A whole run's turn (F-969): hosts register and are beaten, runs end, the bound passes. No
\* deadline is fair, as a refusal is not the turn the whole run waits for.
TurnSpec ==
    /\ Init /\ [][Next]_vars
    /\ \A r \in Runs : WF_vars(\E h \in Hosts : Grant(r, h)) /\ WF_vars(PastBound(r))
    /\ \A r \in {q \in Runs : HasShare(q)} : SF_vars(\E h \in Hosts : Grant(r, h))
    /\ \A r \in Runs : WF_vars(\E l \in leases : l.r = r /\ Finish(l))
    /\ \A h \in Hosts : WF_vars(Register(h)) /\ WF_vars(Beat(h)) /\ WF_vars(IdleLong(h))

-----------------------------------------------------------------------------

TypeOK ==
    /\ rq \in [Runs -> States]
    /\ waits \in [Runs -> BOOLEAN]
    /\ fence \in [Runs -> 0..MaxGrants]
    /\ result \in [Runs -> 0..MaxGrants]
    /\ next \in 1..(MaxGrants + 1)
    /\ leases \subseteq Leases
    /\ hs \in [Hosts -> HostStates]
    /\ age \in [Hosts -> 0..1]
    /\ \A h \in Hosts : meas[h] \in 0..CoresOf[h]
    /\ veto \in [Hosts -> BOOLEAN]
    /\ away \in [Hosts -> Marks]
    /\ tried \in [Hosts -> SUBSET Runs]
    /\ held \in [Hosts -> Holds]
    /\ seen \in [Hosts -> BOOLEAN]
    /\ wsp \subseteq Runs
    /\ lq \in [Locals -> LocalStates]
    /\ wsveto \in BOOLEAN
    /\ quiet \in [Hosts -> Quiets]
    /\ said \in [Hosts -> BOOLEAN]
    /\ worth \in [Runs -> BOOLEAN]
    /\ past \in [Runs -> BOOLEAN]
    /\ idle \in [Hosts -> BOOLEAN]
    /\ link \in BOOLEAN
    /\ wsjob \in {"none", "own", "granted", "running", "over", "gone"}
    /\ wsaway \in Marks /\ wstried \subseteq Runs
    /\ Len(ord) <= Cardinality(Hosts) /\ \A i \in 1..Len(ord) : ord[i] \in Hosts

\* A result written is the run's current grant's: a lost host's late result never overwrites
\* a newer one.
ResultIsNewest == \A r \in Runs : result[r] \in {0, fence[r]}

\* Every lease's host fits its run's needs.
FitsNeeds == \A l \in leases : Fits(l.r, l.h)

\* A whole run's lease is the only one on its host.
WholeAlone == \A l \in leases : l.whole => On(l.h) = {l}

\* The run of a slot request naming host h, as one core on h while its lease is held (F-623).
NamedOn(h) == IF h = NamedHost /\ lq["named"] = "held" THEN 1 ELSE 0

\* The leases on a host, lost ones included, and a slot lease naming it (F-623), never pass
\* what it declared it has.
RoomHolds ==
    \A h \in Hosts :
        /\ CoresIn(On(h)) + NamedOn(h) <= CoresOf[h]
        /\ MemIn(On(h)) <= MemOf[h]

\* A host that names its most runs never holds more unreleased leases than that (F-820): every
\* lease not yet released, so every one whose job has not ended or whose end is not yet read.
RunsHold == \A h \in Limited : Cardinality(On(h)) <= RunsOf[h]

\* A host that names its most runs takes a run its limit, its declared room and its veto leave
\* room for, whatever its last beat measured free (F-902).
MeasureOnlyOrders ==
    \A r \in Runs, h \in Limited : Open(r, h) => ENABLED Grant(r, h)

\* A host that answers takes every run that it did not refuse itself: a refusal of one run keeps
\* off no other (F-891).
FreeHostTaken ==
    \A r \in Runs, h \in Hosts :
        Unbarred(r, h) /\ MeasuredRoom(r, h) /\ away[h] # "silent" => ENABLED Grant(r, h)

\* Host h would take run r now, but for a wait for a faster host (F-904).
Free(r, h) == Open(r, h) /\ MeasuredRoom(r, h)

\* A run past its bound takes the free host.
WaitIsBounded ==
    \A r \in WithHistory, h \in Hosts : Free(r, h) /\ past[r] => ENABLED Grant(r, h)

\* A run is held back only for a host that is out for its room alone.
NoWaitForOut ==
    \A r \in WithHistory, h \in Hosts :
        Free(r, h) /\ ~OutForRoom(r, FastHost) => ENABLED Grant(r, h)

\* A run with no history to go by takes the free host at once, whoever is held back before it.
OthersPass ==
    \A r \in Runs \ WithHistory, h \in Hosts : Free(r, h) => ENABLED Grant(r, h)

\* A host is kept from a run only while a whole run past its bound still waits (F-969).
KeptForWaiting ==
    \A r \in Runs, h \in Hosts :
        TurnShape /\ ~Whole[r] /\ Free(r, h) /\ ~(\E q \in Runs : WaitsPast(q)) =>
            ENABLED Grant(r, h)

\* A landing goes to a kept host too, and a whole run is not kept off by its own turn.
LandingPasses ==
    \A r \in Runs, h \in Hosts :
        (Landing(r) \/ Whole[r]) /\ Free(r, h) => ENABLED Grant(r, h)

\* One host at a time is kept in the whole pool.
OneKept == Cardinality({h \in Hosts : Kept(h)}) <= 1

\* A run has at most one lease it still counts as its grant.
NoDoubleGrant ==
    \A r \in Runs :
        Cardinality({l \in leases : l.r = r /\ ~l.lost}) + (IF r \in wsp THEN 1 ELSE 0) <= 1

\* A wrapper holds its run's lease exactly on its own host: on any other host a job does (F-891).
OwnIsHome == \A l \in leases : l.own <=> l.h = Home(l.r)

\* The leases a step adds as granted: a grant's, a fence no lease had before (a hold's mark
\* changes a lease, and adds none).
New == {l \in leases' : l.st = "granted" /\ ~\E m \in leases : m.f = l.f}

\* A grant goes only to a host whose labels cover every label its run needs (F-613).
GrantCoversLabels == [][\A l \in New : NeedHas[l.r] \subseteq HasOf[l.h]]_vars

\* A run that may wait for a faster host is not granted the slow one (F-904).
FasterIsWaitedFor == [][\A l \in New : ~MayWait(l.r, l.h)]_vars

\* No grant goes to a host that is not registered or has expired.
NoGrantToExpired == [][\A l \in New : hs[l.h] = "live"]_vars

\* A run's own host is granted only while its wrapper can be told (F-891).
OwnNeedsLink == [][\A l \in New : l.h = Home(l.r) => link]_vars

\* A run whose own host was granted is asked for no more while that lease stands: its command may
\* run there, whatever the host's silence (F-891).
OwnIsLast == [][\A l \in leases : l.own => rq'[l.r] # "queued" \/ l \notin leases']_vars

\* No grant goes to a host its last beat vetoed.
NoGrantUnderVeto == [][\A l \in New : ~veto[l.h]]_vars

\* A run whose placement on a host was refused away is not granted that host again until the
\* host's next beat: at most one such grant per beat, so no run spins on a host that is away.
AwayOncePerBeat == [][\A l \in New : l.r \notin tried[l.h]]_vars

\* A host's refusal, or its silence, ends no run whose caller waits.
RefusalEndsNone ==
    [][\A r \in Runs :
         waits[r] /\ (r \in wstried' \ wstried \/ \E h \in Hosts : r \in tried'[h] \ tried[h])
             => rq'[r] = "queued"]_vars

\* A run that was refused is asked for no more.
RefusedIsLast == [][\A r \in Runs : rq[r] = "refused" => rq'[r] = "refused"]_vars

\* A run that the workstation refused gets no grant there while its mark holds, which ends.
WsOncePerMark == [][\A r \in wsp' \ wsp : r \notin wstried]_vars
WsMarkIsShort == wsaway # "no" \/ wstried # {} ~> wsaway = "no" /\ wstried = {}

\* No grant goes to a run on a host where its own lease still is (F-399), nor to a run alone on
\* a host where a lease of its copy still is: that lease's job, another run's alone (F-400) or
\* not (F-402), running or not yet read ended, holds the copy, so the placement would be
\* refused `copy_busy`.
NoGrantBesideOwn ==
    [][\A l \in New : \A m \in leases : m.h = l.h =>
         /\ m.r # l.r
         /\ IsAlone[l.r] => CopyOf[m.r] # CopyOf[l.r]]_vars

\* A run is granted again only once every lease it held before was lost to its host's expiry.
RegrantOnlyAfterExpiry ==
    [][\A r \in Runs : fence'[r] # fence[r] => \A l \in leases : l.r = r => l.lost]_vars

\* A lease whose job may still run on its host is never released: its room stays held.
RunningKeepsLease ==
    [][\A l \in leases : l.st = "running" => \E m \in leases' : m.f = l.f]_vars

\* Every queued run is answered within its wait: granted, or refused at its deadline.
QueuedIsAnswered == \A r \in Runs : rq[r] = "queued" ~> rq[r] # "queued"

\* No grant goes to a host the operator holds, through a restart too (F-465).
NoGrantWhileHeld == [][\A l \in New : held[l.h] = "no"]_vars

\* A lease is marked to end only by a hold that asks it, so a hold that does not keeps every
\* job running on the host; with RunningKeepsLease, no hold releases a lease whose job may run.
KeptUnlessEnded ==
    [][\A m \in leases' : m.stop =>
         \/ \E l \in leases : l.f = m.f /\ l.stop
         \/ held[m.h] = "no" /\ held'[m.h] = "end"]_vars

\* A held host is said drained only while no lease on it is unreleased, and, as no grant goes
\* to a held host (NoGrantWhileHeld), it stays so until its release (F-716).
DrainedIsIdle == \A h \in Hosts : said[h] => held[h] # "no" /\ On(h) = {}

\* A job whose lease a hold marked to end does end on its host.
StopEnds ==
    \A f \in 1..MaxGrants :
        (\E l \in leases : l.f = f /\ l.stop /\ l.st = "running")
            ~> ~\E l \in leases : l.f = f /\ l.st = "running"

\* The workstation's leases, pool and local together, never pass its room (F-619).
WsRoomHolds == WsUsed <= WsRoom

\* The workstation's units in use are its local leases and its own pool grants: a grant on a
\* remote member takes none of them (F-623).
WsUnitsOwn == WsUsed = LocalHeld + WsPoolHeld

\* While a whole run is on the workstation, no other lease has a slot there (F-959).
WsWholeAlone == \A r \in wsp : Whole[r] => wsp = {r} /\ LocalHeld = 0

\* A whole run goes to the workstation only when no remote member could take it (F-959), and so
\* does a run whose wrapper is on another host (F-891).
WsIsLast ==
    [][\A r \in wsp' \ wsp : Whole[r] \/ WsJobShape => ~\E h \in Hosts : Able(r, h)]_vars

\* While it is under pressure, so does a landing (F-1035).
PressedIsLast ==
    [][\A r \in wsp' \ wsp : PressedShape /\ wsveto => ~\E h \in Hosts : Able(r, h)]_vars

\* The landing has a caller that waits, and the pressed workstation could take it.
Passing(r) == PassesOver(r) /\ rq[r] = "queued" /\ waits[r] /\ next <= MaxGrants

\* With no other member that can, the pressed workstation takes it.
PressedIsTaken ==
    \A r \in Runs : Passing(r) /\ ~(\E h \in Hosts : Able(r, h)) => ENABLED GrantWs(r)

\* A member that can take it is granted it at once, however fast another one is.
PassedOverIsGranted ==
    \A r \in Runs, h \in Hosts : Passing(r) /\ Able(r, h) => ENABLED Grant(r, h)

\* That run waits for no host that can't take it now while the workstation can.
FreeWsTaken ==
    \A r \in Runs :
        /\ WsJobShape /\ rq[r] = "queued" /\ waits[r] /\ next <= MaxGrants
        /\ ~wsveto /\ wsaway # "silent" /\ r \notin wstried /\ WsUsed + 1 + Reserved <= WsRoom
        /\ ~\E h \in Hosts : Able(r, h)
        => ENABLED GrantWs(r)

\* The workstation takes no such run that the config did not let it take.
WsAsked == WsOffShape => wsp = {}

\* Its lease there is its job's: no wrapper is there to run it.
WsIsAJob == \A r \in wsp : wsjob # "own"

\* A job that a restart ended has no result, and its run is asked for no more.
WsRestartIsEnd ==
    [][\A r \in wsp \ wsp' : wsjob = "gone" => rq'[r] = "unknown" /\ result'[r] = result[r]]_vars
UnknownIsLast ==
    [][\A r \in Runs : rq[r] = "unknown" => rq'[r] = "unknown" /\ result'[r] = result[r]]_vars

\* A grant on the workstation goes only to a run whose labels it covers, under no veto.
WsGrantFits == [][\A r \in wsp' \ wsp : NeedHas[r] \subseteq WsHas /\ ~wsveto]_vars

\* A landing waiting on the workstation is never queued behind a pool grant there that came
\* after it: once such a grant is written, the landing's unit is still free.
LandingNotPassed ==
    [][\A r \in wsp' \ wsp : lq["land"] = "queued" => WsUsed' + 1 <= WsRoom]_vars

\* A waiter told `lost held` was told so only for a job a hold ended.
LostOnlyByHold ==
    [][\A r \in Runs : rq'[r] = "lost" /\ rq[r] # "lost" =>
         \E l \in Current(r) : l.stop]_vars

\* A run asked when no member can take it before its deadline is refused at once, never queued
\* (F-635). A run back in the queue after a refused placement asks again in the code; here the
\* next pass refuses it (NoSilentWait).
AskedInTime == [][\A r \in Runs : rq[r] = "idle" /\ rq'[r] = "queued" => ~NoneInTime(r)]_vars

\* A run no member can take before its deadline is never left waiting for it (F-635).
NoSilentWait == \A r \in Runs : []<>~(rq[r] = "queued" /\ NoneInTime(r))

\* A run is refused `no_member` only when no member can take it before its deadline (F-635).
NoMemberOnlyNoneInTime ==
    [][\A r \in Runs : rq[r] # "nomember" /\ rq'[r] = "nomember" => NoneInTime(r)]_vars

\* A kept host takes no new run but a landing and the whole run itself (F-969).
KeptTakesNone == [][\A l \in New : l.h \in KeptOff(l.r) => Landing(l.r)]_vars

\* From some time on host a is held for good, or free for good.
Settles == <>[](held["a"] = "no") \/ <>[](held["a"] # "no")

\* A whole run that fits a host is served, while others never stop asking (F-969).
WholeIsServed ==
    Settles => \A r \in Runs : Whole[r] /\ rq[r] = "queued" ~> rq[r] # "queued"

-----------------------------------------------------------------------------
\* A whole run that accepts a share (F-1030).

\* A run that gave no share is granted its host whole, whatever the other hosts do.
StrictIsWhole == \A l \in leases : Whole[l.r] /\ ~HasShare(l.r) => l.whole

\* No host is kept from a run that has no other one to go to, for a run that accepts a share.
AloneTakesOthers ==
    \A r \in Runs, h \in Hosts :
        /\ ShareShape /\ ~Whole[r] /\ Free(r, h)
        /\ ~\E q \in Runs : ~HasShare(q) /\ WaitsPast(q)
        /\ ~\E g \in Hosts \ {h} : TakesRuns(g, {}) /\ Fits(r, g)
        => ENABLED Grant(r, h)

\* A run that accepts a share closes a host only while every other waiting run has another.
WholeNeedsOther ==
    [][\A l \in New : HasShare(l.r) /\ l.whole => Closable(l.r, l.h, KeptOff(l.r))]_vars

\* Where the rule gives the share and a host has room for it, nothing holds the run up.
ShareNotHeldUp ==
    \A r \in Runs, h \in Hosts :
        /\ HasShare(r) /\ rq[r] = "queued" /\ ShareDue(r)
        /\ TakesRuns(h, KeptOff(r)) /\ Fits(r, h)
        /\ DeclaredRoomAs(r, h, FALSE) /\ MeasuredRoomAs(r, h, FALSE)
        => ENABLED Grant(r, h)

\* It gets its share only then: while a host can be had whole within its bound, it waits for it.
ShareIsLast == [][\A l \in New : HasShare(l.r) /\ ~l.whole => ShareDue(l.r)]_vars

\* What a lease was granted as stays until its release, whatever the other host does.
GrantStays == [][\A l \in leases, m \in leases' : m.f = l.f => m.whole = l.whole]_vars

\* From some time on the holds stay as they are, and leave one host free.
OneStays == \E off \in {{}, {"a"}, {"b"}} : <>[]({h \in Hosts : held[h] # "no"} = off)

\* A whole run is served, with a share or without, while small runs never stop asking.
ShareIsServed ==
    OneStays => \A r \in Runs : Whole[r] /\ rq[r] = "queued" ~> rq[r] # "queued"

=============================================================================
