------------------------------ MODULE Delegate ------------------------------
(***************************************************************************)
(* A parent session, the delegates it starts, and restarts of the         *)
(* framework: the start with its checks and its row written first, the    *)
(* brief, a delegate's finish, a kill resumed once and a second kill       *)
(* reported, the report handed to Mailbox, and the end of a delegate once  *)
(* its report is delivered. The report is a row of Delivery.tla's          *)
(* (instanced as D): the reply to the brief, to the parent, by its waiter, *)
(* the typed write, or the answer of a run_delegate call that waits on it. *)
(* Mailbox's mark and settle, the call's write and its restart policy are  *)
(* Delivery's; this spec checks that the protocol hands every report on    *)
(* once and ends a delegate only after it is delivered.                    *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Delegates the delegate protocol and its table: each delegate's status *)
(*             and its resumes, durable; its calls of Sessions under way   *)
(*             and the Stop events it has not handled yet, in memory; the  *)
(*             report handed to Mailbox once (`taken`, R7);                *)
(*   Mailbox   the report's row, to the parent (Delivery.tla); a message   *)
(*             to a delegate, refused at send when none will take it       *)
(*   Parents   whether a parent process runs and whether its turn runs;    *)
(*             a move (Move.tla) is the parent's process ending and a new  *)
(*             one running later, which has no waiter until a turn of it   *)
(*             ends (`parentTurned`). A report may be long (Delivery's     *)
(*             Long is every report), so it reaches a parent with no       *)
(*             waiter as the typed pointer to its file (F-142);            *)
(*             NoPointer leaves it waiting for a person's prompt;          *)
(*   Sessions  the start and the resume of a delegate, which write their   *)
(*             own row first and run on through a restart of Delegates     *)
(*             (Start.tla models them), and are cut by a restart of the    *)
(*             delegate's own agent process, whose row is then adopted;    *)
(*   Recoveries the end of an orphan, a process held with no line;         *)
(*   Delegates.Work what the row's owner answers the Scheduler;            *)
(*   Stream    the turn's message (the brief, or what a resumed process    *)
(*             takes), marked in its table under the uuid Delegates chose  *)
(*             and wrote in its row first, and refused a second time       *)
(*             under that uuid (Stream.tla models it).                     *)
(*                                                                         *)
(* A headless process writes its system/init only after it read its first *)
(* line (Claude Code 2.1.322), and Sessions confirms its start only by     *)
(* that init. So its turn's message is marked before Sessions is called,   *)
(* and Sessions writes it into the FIFO right after the hold, before it    *)
(* waits for the init (F-152; Delivery.tla's stream row for a start).      *)
(* BriefAfterInit writes it only once the row is running: each waits on    *)
(* the other, and the start never settles.                                 *)
(*                                                                         *)
(* Left abstract: the parent's pid, account and transcript copy           *)
(* (Move.tla); the start's account, worktree, setup and dtach steps        *)
(* (Start.tla); the clock: the caller's deadline passes as one step, and   *)
(* the row's deadline, later, is Settled's refusal of a row with no        *)
(* Sessions row once no request of it waits in time; a call's give-up     *)
(* once Sessions took it (the row then waits for Sessions' row, as after a *)
(* restart); the text of a report; the delegate's subagents                *)
(* and tokens; messages to a delegate and its replies (Team.tla,          *)
(* Delivery.tla). A delegate takes one turn's message per process and     *)
(* finishes once. The Stop event stands for the result in the delegate's  *)
(* event log, which a kill before its line is written loses. The          *)
(* framework reads the parent's transcript exactly. A run_delegate call   *)
(* is made in a parent's turn, on a delegate in Awaited; the handler that  *)
(* waits is Delivery's, and the client's own limit is ClientLeaves. A     *)
(* waiter leaves only with its process or a restart: its own deadline is   *)
(* Delivery.tla's, where the typed write takes its place.                 *)
(*                                                                         *)
(* An interactive delegate (Interactive, F-137) runs Claude Code's        *)
(* terminal interface. Its turn's message is not written through Stream:  *)
(* the brief, or a resumed process's word to go on, is marked by launch    *)
(* before Sessions is called, and the start carries it as its prompt      *)
(* argument (Delivery.tla's launch transport checks that mark and its      *)
(* settle). A person may attach and type, so after its first turn it may  *)
(* run turns of a person's; each turn's end posts a Stop. Its report is   *)
(* the reply to the brief's key, read from its transcript: the result of  *)
(* the turn the brief, or the word to go on, started, never a later turn's *)
(* (ReportAnswersTheBrief). Later rows to it go by its waiter or the typed *)
(* write, as to a main session (Delivery.tla's Delivery_Launch).          *)
(*                                                                         *)
(* A turn ends at the transcript's turn-end line after its reply (F-269), *)
(* as a headless one's ends at its result (F-184). A background command   *)
(* the turn started may run on after it (`shell`). A turn that ended with *)
(* background work open is not the agent's answer: the work's end wakes   *)
(* it, a turn of its own (F-543). So an interactive report is the reply of *)
(* the first turn of its chain that ended with no background work open    *)
(* (`reportTurn`): the brief's turn (or the word to go on's), or an own turn *)
(* that followed it. A headless report is taken by the same rule (F-943,  *)
(* which reverses F-184's report at the first result). A turn that        *)
(* ended with work open is progress, which sends the parent nothing: the  *)
(* parent pulls it (Watchdog.tla, F-673; left abstract here).             *)
(* A hung command never ends (BackgroundEnds has no fairness),            *)
(* so past the app's bound (OpenBound, fair) the row is settled with a     *)
(* notice that says so and holds the last reply (rsrc "bound"; BoundTrue, *)
(* BoundHoldsReply, BareBound). With no work open there, the last reply is *)
(* the report ("last"): the process went with its work, or the work ended *)
(* and began no turn (NoWake). NoReportFromOpenTurn,                      *)
(* ReportFromFirstClosedTurn, ClosedWithNothingOpen (HeadlessOpen) and    *)
(* FirstClosedReported; OpenTaken takes the reply of a turn that ended    *)
(* with work open. BackgroundHolds also waits until the session file no   *)
(* longer reads `shell`, which an own turn after the report's may hold for *)
(* ever (ReportArrives fails).                                             *)
(*                                                                         *)
(* The chain's work may end while a turn outside the chain runs (F-622):   *)
(* a person's, which stands here for a typed row's. Its notification joins *)
(* that turn, so no turn of its own wakes. That turn's end closes the      *)
(* chain (`absorbed`, AbsorbedReports, F-943), and its report holds the    *)
(* chain's last reply and that turn's. AbsorbedWaits leaves it to the      *)
(* bound, whose notice then names work that is not open. A person's other  *)
(* turns are never in the chain.                                           *)
(*                                                                         *)
(* A run of the framework's (Runs, F-943) is background work too: the      *)
(* report waits while one is open (`fwrun`) or its end is untold, and the  *)
(* turn that takes its notice closes the chain. RunOpen does not wait.     *)
(* The notice may go into a turn that runs, of either kind of delegate    *)
(* (RunJoins; a headless one's by a hook, F-975). Until that turn ends    *)
(* the end is not taken, and nothing else stands as the report            *)
(* (StandsAfterTurns). JoinStands takes it as the notice goes in.         *)
(* That turn may be over before Mailbox marks the notice's row delivered   *)
(* (`unmarked`). A settle that looks then finds the end not taken, and its *)
(* wake is spent (LooksTooSoon). The mark brings the next (RowMarked).     *)
(* Without that cue the report never comes (MarkUncued).                   *)
(* A held wait is such work too (F-960). An end that is told is a          *)
(* notice: told by its part, stored, then in a turn, or its row rests      *)
(* unknown. A run may end with nothing to tell. Once a settle has looked   *)
(* twice and nothing is left to come, the last reply is the report         *)
(* (LastStands, StandsWithNothingDue; GoneHolds, LooksOnce). A rerun's     *)
(* notice closes nothing (RerunCloses). A run's own time puts the bound    *)
(* off, but a held wait's does not, nor a notice's that rests              *)
(* (WaitUncounted, RestHolds).                                             *)
(*                                                                         *)
(* A tool call that was told "later" (Later.tla, F-983) is a held wait     *)
(* here, and needs no state of its own. It takes the same steps: it is     *)
(* open (`wait`), its outcome is stored to d as a notice (`ended`), and a  *)
(* turn takes that notice. Its time counts toward the bound too. Its work  *)
(* has a limit, but its row stays open when its message can't be stored.   *)
(* So its end is not fair here either. A call is never seen as `untold`:   *)
(* its message is stored before its row closes (Later.tla's OwedOrStored), *)
(* so it has fewer behaviors than a held wait, and none that is new.       *)
(*                                                                         *)
(* A parent's stop of an idle delegate whose report is ready but not yet   *)
(* read (F-641, StopTakes) takes the report itself, as the walk would, and *)
(* ends the process at once; the agent row ends once the report is         *)
(* delivered. StopWaitsWalk leaves the report to the walk alone, so the    *)
(* stop is refused until the walk reads it, for ever if it never does      *)
(* (EndTakesReport).                                                       *)
(*                                                                         *)
(* A stop is served between two rows of a settle (F-344), and an          *)
(* unreported one writes its row ended there (F-454). The settle walks     *)
(* each row as it reads it at that row's step, so it never walks an ended  *)
(* row as running (EndedStays). StaleWalk walks the copy the settle read   *)
(* at its start (`copy`): its process gone, the row reads killed, and      *)
(* KillSeen resumes a delegate its parent's end answered ok (F-622).      *)
(* The idle pass after the walk serves stops between its rows too, and   *)
(* reads each row again at its step, so it tells no idle notice of an     *)
(* ended delegate (IdleToldRunning). StaleIdle tells from the copy the    *)
(* pass read at its start: the parent hears "idle with no report" of a    *)
(* delegate it has just ended (F-627).                                    *)
(* A turn the waiter's text begins (a person's turn stands for it) is      *)
(* never the chain's, though that text begins with a                      *)
(* `<task-notification>`, as an own wake's does: its reply answers the    *)
(* row and is never the report (MessageReplyNotReport). MessageJoins      *)
(* counts it in the chain (F-627). A row queued into an own turn leaves   *)
(* that turn the chain's, so an own turn that ends with no work open is   *)
(* the report's (OwnTurnReports): the model's own turn stands for one     *)
(* with a queued row too. QueuedLeaves gives every own turn a queued row  *)
(* and takes the turn out of the chain, so the report is never read.      *)
(*                                                                         *)
(* A delegate idle with no report (F-150, item 14): a turn of its may end *)
(* with nothing the framework reads as its report (TurnEndsBare: an       *)
(* interactive turn with no reply text, say), and nothing is due to it.   *)
(* Delegates tells its parent once per such idle state, by a notice in    *)
(* Mailbox stored under a key of that state, after a bound the app sets   *)
(* (BoundPasses, Delegates' wake, in memory: a restart starts it again).  *)
(* It never kills or nudges the delegate. The state ends when a turn      *)
(* starts, here the resumed process's after a kill, or the delegate ends. *)
(* The notice's own delivery is Delivery.tla's, as any message's.        *)
(* IdleToldOnce and IdleNoticed. Left abstract: a person's turn and a     *)
(* message into an idle delegate (Team.tla), which also end the state.    *)
(*                                                                         *)
(* A delegate's own turn after its report (F-155): a background command   *)
(* of its own wakes it (OwnWakes) and its turn answers no message. Its    *)
(* last reply goes to the parent as a notice in Mailbox, once per such    *)
(* turn, stored under the turn's key (its result's uuid), which Mailbox   *)
(* takes once (`keys`, as F-150's idle notice is); never as the report,   *)
(* unless it is the report's turn (`reportTurn`, above), which is not told as  *)
(* its own. A turn after the report's turn is told only once the report   *)
(* is handed on, so it never goes before it; one before it, which ended   *)
(* with work open, is progress, never told (F-673). TurnToldOnce,        *)
(* TurnNotReport                                                           *)
(* and TurnNoticed. TurnNotReport's guard is ReplyTurn's, which           *)
(* Break_Delegate_LastReply removes.                                      *)
(*                                                                         *)
(* A start idempotent per branch (F-150): a second start of a delegate    *)
(* whose session is live answers that delegate and writes nothing, so it  *)
(* is no step here. One whose row has no report and whose process is gone *)
(* does not count as running: a new start of it goes on (StartAgain), as  *)
(* a new row, under the cap that already counts it, and the old row is    *)
(* history, never resumed.                                                 *)
(*                                                                         *)
(* What moved to Delivery.tla (R6): the report's sending mark and its      *)
(* settle from the parent's transcript, the typed write (DeliveryTyped),   *)
(* the call's take, write and tell, and with them DeliveredAtMostOnce,     *)
(* OnlyIntoEndedTurn, AnsweredNotSent, AnsweredStays, AnsweredWasWritten   *)
(* and TwiceOnlyIfUnsure, and their Breaks. This spec still checks the     *)
(* first two and Delivery's DeliveredWasTaken on its own state.            *)
(*                                                                         *)
(* Fairness: the framework's steps happen while they stay possible; the    *)
(* parent runs again after it stops and its turns end; Mailbox's as in     *)
(* Delivery.tla.                                                           *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Delegate_<value>.cfg that TLC must fail.                    *)
(*                                                                         *)
(* Defense in depth, with no Break: StopHandled's check that the row still *)
(* says "running", and TranscriptRead's wait for no held Stop event. Each  *)
(* alone keeps a Stop event and the fallback from giving two reports; with *)
(* both removed, a late Stop event revives an ended delegate.              *)
(* KillSeen's and InputWritten's checks that no call of Sessions is under *)
(* way: in the design a row with a call under way says starting or        *)
(* resuming, which their checks for "running" refuse; ResumeBeforeRow      *)
(* needs KillSeen's, to ask the resume once.                              *)
(*                                                                         *)
(* The Team box's contract for delegates (F-163): a report kept,           *)
(* delivered once and before its delegate ends (ReportKept,                *)
(* EndsAfterDelivery, ReportArrives), a resume at most once and a second   *)
(* kill reported (ResumedAtMostOnce, SecondKillNotRetried), the cap        *)
(* (CapHeld), nothing held for a refused start (RefusedHoldsNothing),      *)
(* every call settled (CallSettles), an idle delegate told once            *)
(* (IdleToldOnce, IdleNoticed), a turn of its own after its report told    *)
(* once and never as the report (TurnToldOnce, TurnNotReport,              *)
(* TurnNoticed, F-155). Boxes.tla takes a delegate's start and resume as   *)
(* Sessions' and leaves the report to Delivery.tla. The owner's            *)
(* promise the Scheduler's release rests on is checked here, where the     *)
(* owner's statuses are (F-163's new-1): work the owner says ended has no  *)
(* process (WorkEndedIsFree). Delegates.Work answers a refused, finished   *)
(* or failed row ended only once Sessions' row of it is free; with the     *)
(* status alone (StatusEndsWork) a finished delegate's lease goes while    *)
(* its process lives.                                                      *)
(*                                                                         *)
(* The request in Sessions' queue (F-166, F-164's new-1): a call of        *)
(* Sessions is a request in its mailbox until Sessions takes it, and it    *)
(* stays there through Delegates' restart and its call's give-up. The      *)
(* request carries the caller's deadline, which passes before the row's    *)
(* (CallerLate). Sessions refuses a request it takes past that deadline    *)
(* and writes nothing (Called), so a row refused with no Sessions row,     *)
(* at its own deadline, stays without a process: RefusedHoldsNothing is    *)
(* checked against the late take. TakeStale starts it anyway, under a row  *)
(* Delegates already refused.                                              *)
(*                                                                         *)
(* Restarts (F-164): the whole framework's (FrameworkDies, Delegates' own  *)
(* memory: Sessions is another process and its calls run on), and an       *)
(* agent's own process's (B4): a delegate's (RestartAgent), which cuts     *)
(* Delegates' call of it and Sessions' start or resume under way, and the  *)
(* parent's (RestartParent), which cuts a hand of a report to it. Each     *)
(* re-adopts from the row and starts nothing; all are bounded together by *)
(* MaxRestarts.                                                            *)
(*                                                                         *)
(* A start whose lease is queued answers at once (F-170). The start asks  *)
(* the Scheduler for a lease (Schedule.tla's request): granted, it goes on *)
(* as above; queued, exactly one more answer comes later, the lease or a  *)
(* refusal (Schedule.tla's QueuedIsAnswered). For a delegate in Queued the *)
(* caller does not wait for it: the start answers queued at once, and the  *)
(* row says first that its parent is owed the start's outcome (`owed`,     *)
(* durable). Delegates waits for the one more answer in memory (call is    *)
(* "lease"); a restart loses that wait, the Scheduler's answer then        *)
(* reaches no one, and the row is refused at its deadline (Settled). Since *)
(* F-646 the row keeps its request and a restart asks its lease again,     *)
(* which StartQueue.tla models; this spec keeps the cut, which is still    *)
(* the path of a start a restart cut after its lease was granted. Once     *)
(* the row leaves starting, the outcome (running, or refused with its      *)
(* reason) is told to the parent as a notice stored under the row's key,   *)
(* which Mailbox takes once (`keys`), and the mark is cleared after.       *)
(* StartToldOnce and StartNoticed; StartOwedInMemory forgets the mark at a *)
(* restart, and StartNoKey stores the notice under no key. Left abstract:  *)
(* a caller that waits for a queued lease (the code's default for the      *)
(* operator), whose answer is the outcome itself; the queue's position;    *)
(* a start again (StartAgain), whose lease is granted at once here.        *)
(*                                                                         *)
(* A finished delegate frees its seat (F-301). For a delegate in Seats,    *)
(* its lease ends when its turn ends with the report delivered, not when   *)
(* its agent row is free: Delegates.Work answers a finished row whose      *)
(* seat is free ended while its process idles. The seat, durable on the    *)
(* row, is held, closing, free or asking. Once the report is delivered and *)
(* its process idles with no row to it, Delegates writes closing, which    *)
(* Mailbox reads as a closed gate (Mailbox's mark of a row reads the seat  *)
(* in its own step), then reads again: still idle with no row, free; else  *)
(* held. A row to it (a message: Team.tla's) stored while the seat is free *)
(* waits in Mailbox; Delegates writes asking, then asks the Scheduler for  *)
(* a lease under an id of that ask, queued or granted like a start's;      *)
(* granted, held, and the row goes in; refused, free again, and only a row *)
(* stored after that ask asks again (askedFor). A restart loses the wait   *)
(* for the answer, not the asking: Delegates asks again under the same id, *)
(* which answers the lease if it was granted. The Scheduler is another     *)
(* process: Release is its release of every lease of a row whose work the *)
(* owner says ended (Schedule.tla's compare-and-set: once). A delegate not *)
(* in Seats holds its seat until it ends, as before. NoTurnWithoutGrant,   *)
(* FreeIsReleased and FreesOnceIdle. NoGate marks a row while the seat is  *)
(* free; NoClosing frees on one read with the gate open; AskWhileFree asks *)
(* with the seat still free, so the grant is released at once;            *)
(* RefusedOpens opens the gate on a refusal; SeatInMemory keeps the seat   *)
(* in memory. Left open: a turn of the delegate's own (OwnWakes) and a     *)
(* person's turn (PersonTypes) may run while its seat is free, since       *)
(* nothing the framework writes starts them; the stale start lease may be  *)
(* unreleased for a step when a new ask is granted (two held at once).     *)
(* Left abstract: the parent's notice of a refused ask.                    *)
(*                                                                         *)
(* A finished delegate ends by itself (F-437). Once its report is          *)
(* delivered, its process idles in an ended turn and nothing is due to it  *)
(* (no row to it stored or written in, no turn running), Delegates reads  *)
(* that state and, past the app's bound from that read (BoundPasses437,   *)
(* in memory: a restart starts it again), ends it through the end a stop  *)
(* takes. Any turn, a row stored to it, or a restart starts the bound     *)
(* again, so a parent may still message it. One whose process is gone, or *)
(* a failed one, ends at once, as before. FinishedEnds; EndsWithNothingDue *)
(* is the stop's own guard (no row to it open), which a self end keeps.   *)
(* NoSelfEnd leaves the end to a parent's stop that may never come;        *)
(* EndsWithMessage ends it with a row in flight. A delegate the parent or  *)
(* the operator kept (`keep`) never ends by itself: left abstract, its end *)
(* is a stop's, as before. The end is one step here: the model does not   *)
(* represent a stop that is refused or never answered; the code tries     *)
(* such an end again while the delegate stays quiet. The cap counts a      *)
(* delegate until its report is handed to Mailbox (Working), and one taken *)
(* up again by a message or a turn while that lasts (Reused, in Active):   *)
(* one whose report was taken holds no slot while it is quiet, ended or   *)
(* not. So a reused delegate may bring the count over the cap after a     *)
(* start the cap let in; CapHeld bounds the delegates at work, which only *)
(* a start adds to.                                                        *)
(*                                                                         *)
(* A row to a delegate its own end strands (F-556). The end reads Mailbox  *)
(* for rows open to it (EndRead), and its stop comes in a later step.      *)
(* The stop's own guard reads only a row written in, as an interactive     *)
(* stop's does (a headless stop reads every open row, which is stricter).  *)
(* So a row stored after the read and before the stop is not seen, and     *)
(* once the delegate ended Mailbox writes it ended (RowsEnded). Mailbox    *)
(* answers each such row to its sender as not delivered, with the reason,  *)
(* before it writes it ended; a row sent to a delegate that ended is       *)
(* refused at send (MessageRefused), which is its answer. NeverJustEnded   *)
(* and EndedRowsAnswered. EndsWithNothingDue keeps the stop's own guard:   *)
(* no turn running and no row written in; a row only stored at the end is *)
(* NeverJustEnded's. EndedSilent writes the rows ended and tells no one,   *)
(* as the code did before F-556.                                           *)
(*                                                                         *)
(* A row no process will take is refused at send (F-639). The own end's    *)
(* stop ends the process first (EndStops), and the row's end comes in a    *)
(* later step, which in the code may be minutes later. A delegate is gone  *)
(* (Unreachable) once it ended, or once it is finished or failed with its  *)
(* process gone. Mailbox refuses a message to a gone delegate at send, and *)
(* answers the rows open to it at once, not at the row's end. A quiet row  *)
(* (`wake: false`, qinbox) waits for a waking one to carry it, and holds   *)
(* no seat and no end (Delivery.tla's Rides; open_to/3 leaves it out). To  *)
(* a finished delegate whose seat is closing or free, with no waking row   *)
(* to it, nothing the framework writes will carry it, so it is refused at  *)
(* send too (Free). NeverUnreached. HeldWhileEnding stores a message to a  *)
(* finished delegate whose process the stop ended, and answers it only at  *)
(* the row's end; QuietHeld stores a quiet row to a free seat. Left        *)
(* abstract: a quiet row's ride with a waking one, which can only take it  *)
(* sooner; here it waits for the end, which answers it.                    *)
(*                                                                         *)
(* A running row whose agent row another start took (F-542). A name has   *)
(* one agent row, which every start or resume of it writes anew. One by   *)
(* another caller (a move's resume, a start of the name elsewhere) that    *)
(* Sessions refused, once the process was gone, leaves that row refused   *)
(* with no session of this row's process (NameTaken, for a delegate in    *)
(* Taken). Nothing then reads its report or resumes it: the Stop event,    *)
(* the transcript and the resume all need that session. Delegates settles  *)
(* such a row failed, as a refused resume is: no report will come, and its *)
(* notice, naming the agent row's status and reason, is the report. So    *)
(* its seat frees (OrphanSettles). Only an agent row free of a process and *)
(* with no session counts: one stopping or orphan (F-461's not_settled),   *)
(* or one free with its session (a kill, the resume path's), never does.   *)
(* NoOrphanSettle never settles it, and the row holds its seat for ever.   *)
(*                                                                         *)
(* A start a restart of the whole framework cut (F-593). FrameworkDies is  *)
(* either Delegates' restart alone, Sessions' process and its mailbox      *)
(* running on, or the whole tree's (`whole`), with a new start id. The     *)
(* tree gives Delegates Sessions' pid, and a whole restart ends that       *)
(* process: every request in its mailbox goes, and the task that would    *)
(* send one died with the Delegates that started it. Each call writes the  *)
(* start id it was made under into its row (`prior` is FALSE then, TRUE   *)
(* once a whole restart made a new one). So a starting row whose start id *)
(* is not the current one, with no call of it in memory and no Sessions    *)
(* row of its call, never reached Sessions and never will: it is settled  *)
(* refused at once (CutSettled), not at its deadline. With the same start  *)
(* id, Delegates cannot tell a request still queued from none, and the     *)
(* row waits for its deadline (Settled). CutNeverReached: a start settled *)
(* at once (`early`) has no request waiting and no Sessions row. Left      *)
(* abstract: a resuming row, which keeps its deadline. SettleEager settles *)
(* at once with the start id unread, so a request Sessions' live mailbox  *)
(* still holds is taken after its row was refused.                         *)
(*                                                                         *)
(* A row a start again made history (F-608). StartAgain stands for both    *)
(* starts of a name over a running row whose process is gone: `again`     *)
(* (its agent row free) and `new` (its agent row ended). The old row keeps *)
(* its own start lease (`hist`), apart from the new row's, and is no      *)
(* longer its name's latest, so no settle walks it again. Delegates writes *)
(* it stopped in the step that writes the new row: finished, unreported,   *)
(* reason replaced. Its owner then says its work ended, and the Scheduler  *)
(* releases its lease (ReleaseHistory). ReplacedRuns leaves it running, as *)
(* the code did before: its lease is live for ever, and its seat leaks.   *)
(* Rows an earlier build left so (Leaked) are settled by Delegates' first  *)
(* settle after each start (RowsRepaired). NoRepair never settles them.    *)
(* ReplacedStops and HistorySeatsFree.                                     *)
(*                                                                         *)
(* A running row whose agent row Sessions ended itself (F-608), as an end  *)
(* of the agent that owns it ends what it owns (AgentRowEnded, for a       *)
(* delegate in Taken). Sessions refuses its resume, so it is an orphan as  *)
(* a taken one is (Orphaned): OrphanSettled settles it failed, with its    *)
(* notice, and its seat frees (OrphanSettles). EndedRuns settles only a    *)
(* taken one, as the code did before: the row runs for ever.               *)
(*                                                                         *)
(* The wake that reads a report (F-620). Delegates reads a running row's   *)
(* report only in a settle, and a settle runs only when something wakes   *)
(* it (`wake`, in memory): its own start, which settles every row, a cue   *)
(* of a part that wrote, or the row's own write. The Stop event is such a  *)
(* cue. Its settle passes a row still starting, whose call is under way    *)
(* (StopHandled takes it and writes nothing), so a delegate whose turn     *)
(* ended before its start's answer came has had its only cue. The answer   *)
(* that writes the row running therefore wakes a settle of it, and so      *)
(* does Settled's, which writes the same answer (CallAnswered, Settled).   *)
(* TranscriptRead, the read a settle makes, waits for a wake. A restart of *)
(* the agent's process loses a Stop event, not the cue of the read that    *)
(* showed it (RestartAgent). StartedSettles: a row whose report is ready  *)
(* is settled with no wake but its own; no stutter holds it. AnswerUncued  *)
(* sends no wake with the answer, as the code did before: the row waits    *)
(* for an unrelated cue that may never come. Left abstract: a settle that *)
(* finds nothing ready keeps the wake; the cue of the turn's end comes     *)
(* after the report is ready on every path, so this hides no lost wake.    *)
(* The other steps a settle makes keep their fairness without a wake.      *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Delegates,       \* the delegates the parent may start
    Cap,             \* delegates of the parent at once, not yet ended
    MaxRestarts,     \* restarts of the framework and of an agent's process
    MaxKills,        \* kills of delegate processes
    MaxParentStops,  \* times the parent's process ends: a move, or an exit
    Awaited,         \* the delegates a run_delegate call waits on, once each
    ClientLeaves,    \* the client may give up on a call before its deadline
    Interactive,     \* the delegates started interactive: true
    MaxPersonTurns,  \* turns a person starts in a delegate, or a message to a headless one
    Stalls,          \* the delegates whose turn may end with no report (F-150)
    MaxAgain,        \* starts of a branch again, its row with no report and its process gone
    MaxWakes,        \* turns of a delegate's own, a background command's wake (F-155)
    Queued,          \* the delegates whose start's lease is queued, the caller not waiting (F-170)
    Seats,           \* the delegates whose seat frees once finished (F-301)
    MaxMsgs,         \* rows stored to a finished delegate in Seats
    Taken,           \* the delegates whose agent row a later refused start takes (F-542), or
                     \*   Sessions ends while the row runs (F-608)
    Leaked,          \* the delegates with a history row an earlier build left running (F-608)
    Runs,            \* the delegates that may leave a run of the framework's open (F-943)
    Break            \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "StopUnread",            \* a parent's stop of a delegate with no report ignores a turn not yet read
    "AbsorbedWaits",         \* work that ends in a person's turn leaves the report to the bound (F-943)
    "HeadlessOpen",          \* a headless report is taken with background work open (F-943)
    "RunOpen",               \* a report is taken with a run open, or its end untold (F-943)
    "RerunCloses",           \* the notice of a run's rerun closes the work (F-960)
    "LooksOnce",             \* an end stored between the settle's two reads is lost (F-960)
    "GoneHolds",             \* a run that ends with no notice leaves the report open (F-960)
    "WaitUncounted",         \* a held wait's time puts the bound off (F-960)
    "RestHolds",             \* a notice that rests unknown puts the bound off (F-960)
    "JoinStands",            \* an end counts as taken while the turn it went into runs (F-975)
    "MarkUncued",            \* the mark of an end's row wakes no settle of its delegate (F-975)
    "NoWake",                \* work that ends and begins no turn: the report never comes (F-943)
    "BareBound",             \* the notice at the bound leaves out the last reply (F-943)
    "StopWaitsWalk",         \* a stop of an idle delegate waits for the walk to read its report
    "StaleWalk",             \* a settle walks the copy of a row it read at its start (F-622)
    "StaleIdle",             \* the idle pass tells from the copy of a row it read at its start (F-627)
    "MessageJoins",          \* a turn the waiter's text began joins the brief's chain (F-627)
    "QueuedLeaves",          \* an own turn a row was queued into leaves the chain (F-627)
    "EndBeforeDelivery",     \* a finished delegate is ended before its report is delivered
    "ResumeAgain",           \* every kill is resumed, the second too
    "HeldInMemory",          \* a report not yet stored is kept in memory, not in the table
    "NoTranscriptFallback",  \* a lost Stop event is not replaced by the transcript's last reply
    "NoCap",                 \* a start does not check the cap
    "CapSkipsStarting",      \* the cap counts no start still under way
    "SettleEarly",           \* after a restart, a row is settled while Sessions' call still runs
    "SettleEager",           \* after a restart, a start is settled at once with its start id unread
    "ResumeBeforeRow",       \* the resume is asked before the row counts it
    "NewUuid",               \* the turn's message is written again under a new uuid
    "LastReply",             \* an interactive delegate's report is its transcript's last reply
    "NoPointer",             \* a report too long to type waits for a waiter (F-132), never typed
    "IdleInMemory",          \* the idle notice's mark is kept in memory, not as Mailbox's key
    "IdlePerDelegate",       \* the idle notice's key names the delegate, not its idle state
    "StartOverLive",         \* a second start of a branch goes on while its session is live
    "BriefAfterInit",        \* a headless start waits for its init before its message
    "StatusEndsWork",        \* the lease's owner says a refused, finished or failed row ended
    "TurnInMemory",          \* an own turn's notice mark is kept in memory, not as Mailbox's key
    "TakeStale",             \* Sessions takes a request whose caller's deadline passed
    "StartOwedInMemory",     \* the parent owed a queued start's outcome is kept in memory only
    "StartNoKey",            \* a queued start's outcome is told under no key Mailbox checks
    "BackgroundHolds",       \* an interactive report's turn ends by its session file (F-269)
    "OpenTaken",             \* the report is the reply of a turn that ended with work open (F-543)
    "NoGate",                \* Mailbox marks a row to a delegate whose seat is free (F-301)
    "NoClosing",             \* the seat frees on one read, the gate open in between
    "AskWhileFree",          \* a seat is asked for with the row still free
    "RefusedOpens",          \* a refused ask leaves the seat held, the gate open
    "SeatInMemory",          \* the seat is kept in memory: a restart reads it held
    "NoSelfEnd",             \* a finished delegate ends only by a parent's stop (F-437)
    "EndsWithMessage",       \* its own end comes with a row to it in flight or a turn running
    "EndedSilent",           \* a row its end strands is written ended and its sender not told
    "HeldWhileEnding",       \* a message to a delegate whose process its stop ended is stored (F-639)
    "QuietHeld",             \* a quiet message to a finished delegate's free seat is stored (F-639)
    "NoOrphanSettle",        \* a running row whose agent row another start took is never settled
    "ReplacedRuns",          \* a row a start again made history stays running (F-608)
    "NoRepair",              \* a history row an earlier build left running is never settled
    "EndedRuns",             \* a running row whose agent row Sessions ended is never settled
    "AnswerUncued"           \* a start's or resume's running answer wakes no settle (F-620)
}

ASSUME Break \in Breaks
ASSUME Interactive \subseteq Delegates /\ MaxPersonTurns \in Nat
ASSUME Cap \in Nat /\ MaxRestarts \in Nat /\ MaxKills \in Nat /\ MaxParentStops \in Nat
ASSUME Awaited \subseteq Delegates /\ ClientLeaves \in BOOLEAN
ASSUME Stalls \subseteq Delegates /\ MaxAgain \in Nat /\ MaxWakes \in Nat
ASSUME Queued \subseteq Delegates
ASSUME Seats \subseteq Delegates /\ MaxMsgs \in Nat
ASSUME Taken \subseteq Delegates
ASSUME Leaked \subseteq Delegates
ASSUME Runs \subseteq Delegates

Parent == "parent"

VARIABLES
    up,           \* the framework runs
    restarts,     \* restarts so far
    parentRuns,   \* a parent process runs
    turn,         \* the parent's turn runs
    parentStops,  \* the parent's process ended so far
    parentTurned, \* a turn of the parent's current process has ended
    status,       \* table: d -> "none", "refused", "starting", "running", "resuming",
                  \*          "finished", "failed", "ended"
    held,         \* in memory: delegates whose report waits to be stored (HeldInMemory only)
    resumes,      \* table: d -> resumes so far
    proc,         \* d -> the delegate's process: "none", "waiting" (held, no message taken),
                  \*      "working" (the turn of its message), "person" (a person's turn),
                  \*      "idle" (after its last reply), "stalled" (its turn ended with no
                  \*      report), "own" (a turn its own background command woke), "dead"
    reply,        \* d -> the transcript's last reply, by the turn it ends: "none" (the
                  \*      current message's turn has not replied), "brief" (that turn's),
                  \*      "person" (a person's later turn's), "own" (its own turn's)
    kills,        \* kills so far
    shell,        \* the interactive delegates whose session file reads `shell`: a background
                  \* command of an ended turn still runs (F-269)
    persons,      \* a person's turns so far
    rsrc,         \* table: d -> the turn its report was read from: "none" (a notice),
                  \*          "brief", "person"
    stops,        \* in memory: delegates whose Stop event Intake holds, not yet handled
    wake,         \* in memory: delegates whose row a settle is owed, for its report (F-620)
    call,         \* in memory: d -> "none", "start", "resume": Delegates' call of Sessions;
                  \*            "lease": its wait for a queued lease's one more answer
    queue,        \* Sessions' mailbox: d -> the request of the latest call not yet taken:
                  \*           "none", "start", "resume"
    late,         \* d -> the caller's deadline of that request has passed
    sess,         \* Sessions: d -> its row of the latest call: "none", "start" or "resume"
                  \*           (written, under way), "held" (a headless process held,
                  \*           its init not read), "running", "refused" (free), "orphan"
                  \*           (a process held with no line, for Recoveries), "taken"
                  \*           (free, written anew by another start refused, F-542), "ended"
                  \*           (ended by Sessions itself, F-608)
    marked,       \* Stream's table: d -> the turn's message is marked under the row's uuid
    pipe,         \* d -> message lines in the current process's FIFO, not yet taken
    taken,        \* d -> turn messages the delegate's processes took
    resumed,      \* d -> resumes Sessions made
    idles,        \* d -> its idle states so far: the current one's number
    overdue,      \* in memory: d -> Delegates' wake at the bound came in the current idle state
    told,         \* d -> notices told in the current idle state
    keys,         \* Mailbox's table: the keys the idle notices are stored under
    againStarts,  \* starts of a branch again so far
    woken,        \* d -> its own turns begun so far: the current one's number
    ownDone,      \* the log or transcript: <<d, n>> whose own turn n ended, with its result
    ownTold,      \* <<d, n>> -> notices told of that own turn
    sched,        \* the Scheduler: d -> "none", or "queued" (its request waits in the queue)
    owed,         \* table: d -> the parent is owed the queued start's outcome
    atOnce,       \* ghost: d -> the start answered queued at once
    startTold,    \* ghost: d -> notices told of the queued start's outcome
    \* A finished delegate's seat (F-301)
    seat,         \* table: d -> "held", "closing", "free", "asking"
    inbox,        \* Mailbox: d -> rows to d stored, not yet marked
    mpipe,        \* d -> such rows written into its current process, not yet taken
    stored,       \* d -> rows stored to d so far (a row's id, in order)
    askedFor,     \* table: d -> stored[d] when the last seat ask was made
    ask,          \* the Scheduler: d -> "none", or "queued" (the seat ask waits in its queue)
    waitAsk,      \* in memory: d -> Delegates waits for the seat ask's answer
    askGrant,     \* the Scheduler's table: d -> the current seat ask's lease was granted
    startRel,     \* the Scheduler's table: d -> the start's lease is released
    turnHeld,     \* the Scheduler's table: d -> seat asks' leases granted, not released
    \* A finished delegate's own end (F-437)
    bound,        \* in memory: d -> the bound passed since Delegates read it quiet
    cut,          \* ghost: delegates ended while their live process had something due
    unrep,        \* ghost: delegates a parent's stop ended with no report (F-454)
    copy,         \* in memory: delegates a settle under way read running, ended since by a
                  \*   stop served between two rows: StaleWalk and StaleIdle only (F-622, F-627)
    endRead,      \* d -> the own end's task read no row open to d, and has not stopped it (F-556)
    answered,     \* d -> rows to d answered to their sender as not delivered (F-556)
    silent,       \* ghost: d -> rows to d written ended with no answer to their sender
    qinbox,       \* Mailbox: d -> quiet rows to d stored, waiting for a waking one (F-639)
    unreached,    \* ghost: d -> rows stored to d when nothing would take them (F-639)
    \* F-543: the report's turn
    reportTurn,   \* the transcript or the log: d -> the first turn from its brief that ended with
                  \*   no background work open: "none", "brief", "own" or "person"
    absorbed,     \* the transcript: delegates whose chain's background work ended in the person's
                  \*   turn that runs (F-622), so that turn's end closes the chain (F-943)
    fwrun,        \* d -> what d waits for of the framework's: "no"; "open", a run; "wait", a held
                  \*   wait; "untold", its end known to the part that will tell it; "ended", its
                  \*   notice stored to d and not yet in a turn of d; "rests", that notice unknown
                  \*   for good; "gone", a run that ended with nothing to tell d (F-943, F-960)
    unmarked,     \* Mailbox's table: delegates whose turn has a notice of an end, its row not yet
                  \*   marked delivered (F-975)
    look,         \* memory: d -> how far a settle found nothing left to come: "no", "rows" (no
                  \*   notice of an end in Mailbox) or "parts" (and then none open or untold)
    \* F-593: a start a whole restart cut
    prior,        \* table: d -> the row's call was made under an earlier start id
    early,        \* ghost: d -> its start was settled at once, before its deadline
    \* F-608: the rows a start again made history
    hist,         \* the Scheduler's table: d -> history rows' start leases not released
    histRun,      \* table: d -> history rows still running
    repair,       \* in memory: Delegates' first settle since its start has not run yet, and
                  \*   finds a history row running
    \* Delivery's, for the reports: row d is d's report
    row, hand, claimed, wire, waiter, dcall, tx, fold, rmem, last, unsure, lost, wrong

parentVars == <<parentRuns, turn, parentStops, parentTurned>>
delegateVars == <<status, held, resumes, proc, reply, kills, shell, persons, rsrc>>
callVars == <<call, queue, late, sess, marked, pipe, taken, resumed>>
\* Item 14's: the idle notice and the start idempotent per branch (F-150); the
\* queued start's lease and its notice (F-170).
policyVars == <<idles, overdue, told, keys, againStarts, woken, ownDone, ownTold,
                sched, owed, atOnce, startTold>>
leaseVars == <<sched, owed, atOnce, startTold>>
dvars == <<row, hand, claimed, wire, waiter, dcall, tx, fold, rmem, last, unsure, lost, wrong>>
seatVars == <<seat, inbox, mpipe, stored, askedFor, ask, waitAsk, askGrant, startRel, turnHeld,
              qinbox, unreached>>
endVars == <<bound, cut, unrep, copy, endRead, answered, silent>>
cutVars == <<prior, early>>
histVars == <<hist, histRun, repair>>
chainVars == <<reportTurn, absorbed, fwrun, unmarked, look>>
notHist == <<up, restarts, parentVars, delegateVars, stops, wake, callVars, policyVars, dvars,
             seatVars, endVars, chainVars, cutVars>>
vars == <<notHist, histVars>>

\* The parent's process Mailbox sees: one number per process.
ParentProc == IF parentRuns THEN parentStops + 1 ELSE 0

D == INSTANCE Delivery WITH
       Ids <- Delegates, Addrs <- {Parent}, Headless <- {}, Senders <- Delegates,
       MaxSent <- 0, Awaited <- Awaited, ClientLeaves <- ClientLeaves, SelfTurns <- FALSE,
       Continues <- FALSE,
       MaxRestarts <- 0, MaxEnds <- 0, MaxPrompts <- 0, MaxStops <- 0,
       Break <- IF Break = "NoPointer" THEN "NoPointer" ELSE "none",
       up <- up,
       pr <- [a \in {Parent} |-> ParentProc],
       idle <- [a \in {Parent} |-> ~turn],
       stopping <- [a \in {Parent} |-> FALSE],
       over <- [a \in {Parent} |-> FALSE],
       turned <- [a \in {Parent} |-> parentTurned], Long <- Delegates, Wide <- {}, Blinds <- {},
       Launched <- {},
       call <- dcall,
       restarts <- 0, lives <- 0, ends <- 0, prompts <- 0, stops <- 0, readAt <- 0,
       forced <- {}, fcall <- {},
       Shells <- {}, NowIds <- {}, Quiets <- FALSE, HookFolds <- FALSE,
       shell <- [a \in {Parent} |-> FALSE],
       ev <- 0, asks <- FALSE, late <- FALSE

\* Delegates at work: started, or starting, and their report not yet handed to Mailbox.
Working == {d \in Delegates :
              \/ status[d] \in {"starting", "running", "resuming"}
              \/ status[d] \in {"finished", "failed"} /\ row[d].st = "none"}

\* F-437: a finished delegate whose report was taken, taken up again: its live process is not
\* idle with its report delivered and nothing due to it (the code's `quiet_state` reads `busy`).
Reused(d) ==
    /\ status[d] = "finished" /\ row[d].st # "none" /\ proc[d] \notin {"none", "dead"}
    /\ ~(row[d].st = "delivered" /\ proc[d] = "idle" /\ inbox[d] = 0 /\ mpipe[d] = 0
         /\ pipe[d] = 0)

\* Delegates that count against the cap at a start: those at work, and those taken up again.
\* One whose report was taken holds no slot while it is quiet, ended or not.
Active == Working \cup {d \in Delegates : Reused(d)}
Counted == IF Break = "CapSkipsStarting"
             THEN {d \in Active : status[d] # "starting"} ELSE Active

\* The turn's message is marked before Sessions is called, for the start to
\* carry or write; under BriefAfterInit a headless one's is not.
MarkedFirst(d) == d \in Interactive \/ Break # "BriefAfterInit"

\* The report is handed to Mailbox: its row is stored.
Stored(d) == row[d].st # "none"

\* Idle with no report: its row is running, with no call under way, and its
\* turn ended with no report, its message taken, so nothing is due to it.
Idle(d) == status[d] = "running" /\ call[d] = "none" /\ proc[d] = "stalled" /\ pipe[d] = 0

\* The key the idle notice is stored under: the delegate's current idle
\* state, which Mailbox takes once. IdlePerDelegate names the delegate only.
IdleKey(d) == IF Break = "IdlePerDelegate" THEN <<d, 0>> ELSE <<d, idles[d]>>

\* What Delegates.Work answers the Scheduler of a delegate's lease (F-163's
\* new-1): ended once the row never called (none) or ended, or once it is
\* refused, finished or failed and Sessions' row of it is free, so no
\* process of it may live. Under StatusEndsWork the status alone answers.
SessionsFree(d) == sess[d] \in {"none", "refused", "taken", "ended"}
\* F-542, F-608: the name's agent row is free with no process of this row to come: another
\* start wrote it anew, or Sessions ended it.
Orphaned(d) == sess[d] \in {"taken", "ended"}
WorkEnded(d) ==
    \/ status[d] \in {"none", "ended"}
    \/ status[d] \in {"refused", "finished", "failed"} /\ (SessionsFree(d) \/ Break = "StatusEndsWork")
    \* F-301: a finished delegate whose seat is free.
    \/ status[d] = "finished" /\ seat[d] = "free"

\* The leases the Scheduler holds for d's row: its start's, from its call to
\* its release, and its seat asks' granted since.
StartHeld(d) == status[d] \notin {"none", "refused"} /\ ~startRel[d]
Held(d) == (IF StartHeld(d) THEN 1 ELSE 0) + turnHeld[d]

\* Mailbox's gate: a row to d is marked only while its seat is held (or
\* closing's check, checked, under NoClosing).
Gated(d) == seat[d] \in {"held", "checked"} \/ Break = "NoGate"

\* Finished, its report delivered, its process idle with nothing due to it.
Quiet(d) ==
    /\ status[d] = "finished" /\ row[d].st = "delivered"
    /\ proc[d] = "idle" /\ inbox[d] = 0 /\ mpipe[d] = 0 /\ pipe[d] = 0

\* F-639: no process of d will take a row: it ended, or it is finished or failed and its
\* process is gone (a stop ended it, or it exited), which is never resumed. In the code: its
\* agent row ended, or its Delegates row finished or failed and its agent row stopping or free.
Unreachable(d) ==
    \/ status[d] = "ended"
    \/ status[d] \in {"finished", "failed"} /\ proc[d] \in {"none", "dead"}

\* What Mailbox reads as gone: under HeldWhileEnding only an ended row, as before F-639.
Gone(d) == IF Break = "HeldWhileEnding" THEN status[d] = "ended" ELSE Unreachable(d)

\* F-639: a quiet row to d has nothing to carry it: the seat is closing or free (nothing asked
\* for a lease, so no turn the framework writes will start) and no waking row to d is stored.
Free(d) == ~Unreachable(d) /\ seat[d] \in {"closing", "free"} /\ inbox[d] = 0

\* The key an own turn's notice is stored under: its result's uuid.
TurnKey(d, n) == <<"turn", d, n>>
Turns == Delegates \X (1..MaxWakes)

\* The key a queued start's notice is stored under: its row's.
StartKey(d) == <<"start", d>>

-----------------------------------------------------------------------------
Init ==
    /\ up = TRUE /\ restarts = 0
    /\ parentRuns = TRUE /\ turn = FALSE /\ parentStops = 0 /\ parentTurned = TRUE
    /\ status = [d \in Delegates |-> "none"]
    /\ held = {}
    /\ resumes = [d \in Delegates |-> 0]
    /\ proc = [d \in Delegates |-> "none"]
    /\ reply = [d \in Delegates |-> "none"]
    /\ kills = 0 /\ persons = 0
    /\ shell = {}
    /\ rsrc = [d \in Delegates |-> "none"]
    /\ stops = {} /\ wake = {}
    /\ call = [d \in Delegates |-> "none"]
    /\ queue = [d \in Delegates |-> "none"]
    /\ late = [d \in Delegates |-> FALSE]
    /\ sess = [d \in Delegates |-> "none"]
    /\ marked = [d \in Delegates |-> FALSE]
    /\ pipe = [d \in Delegates |-> 0]
    /\ taken = [d \in Delegates |-> 0]
    /\ resumed = [d \in Delegates |-> 0]
    /\ idles = [d \in Delegates |-> 0]
    /\ overdue = [d \in Delegates |-> FALSE]
    /\ told = [d \in Delegates |-> 0]
    /\ keys = {}
    /\ againStarts = 0
    /\ woken = [d \in Delegates |-> 0] /\ ownDone = {} /\ ownTold = [t \in Turns |-> 0]
    /\ sched = [d \in Delegates |-> "none"] /\ owed = [d \in Delegates |-> FALSE]
    /\ atOnce = [d \in Delegates |-> FALSE] /\ startTold = [d \in Delegates |-> 0]
    /\ row =[d \in Delegates |-> D!NoRow] /\ hand = {} /\ claimed = {}
    /\ wire = [d \in Delegates |-> 0] /\ waiter = [a \in {Parent} |-> 0]
    /\ dcall = [d \in Delegates |-> "none"]
    /\ tx = [a \in {Parent} |-> <<>>] /\ fold = [d \in Delegates |-> "none"]
    /\ rmem = {} /\ last = [a \in {Parent} |-> D!NoResult]
    /\ unsure = {} /\ lost = {} /\ wrong = {}
    /\ seat = [d \in Delegates |-> "held"] /\ inbox = [d \in Delegates |-> 0]
    /\ mpipe = [d \in Delegates |-> 0] /\ stored = [d \in Delegates |-> 0]
    /\ askedFor = [d \in Delegates |-> 0] /\ ask = [d \in Delegates |-> "none"]
    /\ waitAsk = [d \in Delegates |-> FALSE] /\ askGrant = [d \in Delegates |-> FALSE]
    /\ startRel = [d \in Delegates |-> FALSE] /\ turnHeld = [d \in Delegates |-> 0]
    /\ bound = [d \in Delegates |-> FALSE] /\ cut = {} /\ unrep = {} /\ copy = {}
    /\ endRead = [d \in Delegates |-> FALSE]
    /\ answered = [d \in Delegates |-> 0] /\ silent = [d \in Delegates |-> 0]
    /\ qinbox = [d \in Delegates |-> 0] /\ unreached = [d \in Delegates |-> 0]
    /\ reportTurn = [d \in Delegates |-> "none"] /\ absorbed = {}
    /\ fwrun = [d \in Delegates |-> "no"] /\ unmarked = {}
    /\ look = [d \in Delegates |-> "no"]
    /\ prior = [d \in Delegates |-> FALSE] /\ early = [d \in Delegates |-> FALSE]
    /\ hist = [d \in Delegates |-> IF d \in Leaked THEN 1 ELSE 0]
    /\ histRun = hist
    /\ repair = (Leaked # {})

-----------------------------------------------------------------------------
(* The framework: its tables survive a restart; what it holds in memory does not *)

\* Sessions is another process: a call it took runs on, and a request in its
\* mailbox waits there to be taken (F-166). Under HeldInMemory
\* the reports not yet stored go with the memory. The wake at an idle
\* delegate's bound is in memory, so the bound starts again; under
\* IdleInMemory the notices' marks go too, and under TurnInMemory the own
\* turns' notices' marks. A restart of the whole tree (F-593) also ends
\* Sessions' process, whose mailbox goes with it, and makes a new start id,
\* which no row's call was made under. Sessions' rows stay, adopted as before.
FrameworkDies ==
    /\ up /\ restarts < MaxRestarts
    /\ \E whole \in BOOLEAN :
         IF whole
           THEN /\ queue' = [d \in Delegates |-> "none"]
                /\ prior' = [d \in Delegates |-> TRUE]
           ELSE UNCHANGED <<queue, prior>>
    /\ UNCHANGED early
    /\ up' = FALSE /\ restarts' = restarts + 1
    /\ stops' = {} /\ wake' = {}
    /\ call' = [d \in Delegates |-> "none"]
    /\ held' = {}
    /\ overdue' = [d \in Delegates |-> FALSE]
    /\ keys' = CASE Break = "IdleInMemory" -> {}
                 [] Break = "TurnInMemory" -> {k \in keys : k[1] # "turn"}
                 [] OTHER -> keys
    \* The Scheduler is another process: its queue runs on. Under StartOwedInMemory
    \* the parent owed a queued start's outcome is forgotten.
    /\ owed' = IF Break = "StartOwedInMemory" THEN [d \in Delegates |-> FALSE] ELSE owed
    /\ D!Restart
    /\ UNCHANGED <<parentVars, status, resumes, proc, reply, kills, shell, persons, rsrc,
                   late, sess, marked, pipe, taken, resumed, idles, told, againStarts,
                   woken, ownDone, ownTold, sched, atOnce, startTold>>

\* F-620: Delegates' first settle reads every row.
FrameworkStarts ==
    /\ ~up /\ up' = TRUE
    /\ wake' = Delegates
    /\ UNCHANGED <<restarts, parentVars, delegateVars, stops, callVars, policyVars, dvars>>

\* A delegate's agent process crashes and its supervisor starts it again
\* (B4), in one step: nothing reads its memory in between. Delegates' call
\* of it under way answers {:unknown, :restarted}, so the row waits for
\* Settled; a Stop event of it not yet passed on may be lost, for the
\* transcript's reply. Sessions' start or resume under way is cut, and its
\* row adopted at its deadline (Start.tla's Adopt): refused with nothing
\* held, or confirmed once its message went in with the hold, which
\* SessionsDecides and Confirmed still stand for; or an orphan, a headless
\* process held with no line when the crash fell between the hold and the
\* write, which never confirms and which Recoveries ends (OrphanEnded). A
\* request not yet taken goes with the process's mailbox. Delegates' own wait
\* for a queued lease is not the agent's, and runs on.
RestartAgent(d) ==
    /\ up /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ call' = [call EXCEPT ![d] = IF @ = "lease" THEN @ ELSE "none"]
    /\ queue' = [queue EXCEPT ![d] = "none"]
    /\ stops' \in {stops, stops \ {d}}
    \* F-620: the event is lost, not the cue of the read that showed it.
    /\ wake' = wake \cup (stops \ stops')
    /\ \/ UNCHANGED <<sess, proc, resumed>>
       \/ /\ sess[d] \in {"start", "resume"} /\ d \notin Interactive
          /\ sess' = [sess EXCEPT ![d] = "orphan"]
          /\ proc' = [proc EXCEPT ![d] = "waiting"]
          /\ resumed' = [resumed EXCEPT ![d] = IF sess[d] = "resume" THEN @ + 1 ELSE @]
    /\ UNCHANGED <<up, parentVars, status, held, resumes, reply, kills, shell, persons, rsrc, late,
                   marked, pipe, taken, policyVars, dvars>>

\* The parent's agent process crashes and its supervisor starts it again: a
\* hand of a report to the parent under way is cut, its mark kept
\* (Delivery.tla's AgentCut). Its turn and its process outside run on.
RestartParent ==
    /\ up /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ \E went \in BOOLEAN : D!AgentCut(Parent, went)
    /\ UNCHANGED <<up, parentVars, delegateVars, stops, wake, callVars, policyVars>>

\* Recoveries ends an orphan's process by its record, or finds it gone;
\* Sessions' row is then stopped, free.
OrphanEnded(d) ==
    /\ up /\ sess[d] = "orphan"
    /\ sess' = [sess EXCEPT ![d] = "refused"]
    /\ proc' = [proc EXCEPT ![d] = "dead"]
    /\ UNCHANGED <<up, restarts, parentVars, stops, wake, policyVars, dvars, status, held, resumes,
                   reply, kills, shell, persons, rsrc, call, queue, late, marked, pipe, taken,
                   resumed>>

-----------------------------------------------------------------------------
(* The parent: its turns, and its process ending and running again (a move) *)

PromptSent ==
    /\ parentRuns /\ ~turn /\ turn' = TRUE
    /\ UNCHANGED <<up, restarts, parentRuns, parentStops, parentTurned, delegateVars, stops, wake,
                   callVars, policyVars, dvars>>

TurnEnds ==
    /\ turn /\ turn' = FALSE /\ parentTurned' = TRUE
    /\ UNCHANGED <<up, restarts, parentRuns, parentStops, delegateVars, stops, wake, callVars,
                   policyVars, dvars>>

ParentStops ==
    /\ parentRuns /\ parentStops < MaxParentStops
    /\ parentRuns' = FALSE /\ turn' = FALSE /\ parentStops' = parentStops + 1
    /\ D!Exited(Parent, FALSE)
    /\ UNCHANGED <<up, restarts, parentTurned, delegateVars, stops, wake, callVars, policyVars>>

ParentRuns ==
    /\ ~parentRuns /\ parentRuns' = TRUE
    /\ parentTurned' = FALSE
    /\ UNCHANGED <<up, restarts, turn, parentStops, delegateVars, stops, wake, callVars, policyVars,
                   dvars>>

-----------------------------------------------------------------------------
(* A delegate's start, its resume, and Sessions' part in them *)

others == <<up, restarts, parentVars, stops, wake, policyVars, dvars>>

\* Delegates calls Sessions: its call waits in memory, and the request, in
\* Sessions' mailbox, carries the caller's deadline, not yet passed.
Request(d, kind) ==
    /\ call' = [call EXCEPT ![d] = kind]
    /\ queue' = [queue EXCEPT ![d] = kind]
    /\ late' = [late EXCEPT ![d] = FALSE]

\* In a turn the parent calls start_delegate. The project and branch
\* checks may refuse it, and the cap must when it is reached. The row is
\* written first, as starting, and its lease asked. Granted, the call of
\* Sessions begins. The brief is marked before the call: by launch for an
\* interactive delegate, whose start carries it, and by stream for a
\* headless one, whose start writes it right after the hold (under
\* BriefAfterInit, only once it runs). Queued, for a delegate in Queued: the
\* row says its parent is owed the outcome, Delegates waits for the lease in
\* memory, and the start answers queued at once.
StartAsked(d) ==
    /\ up /\ parentRuns /\ turn /\ status[d] = "none"
    /\ \/ /\ status' = [status EXCEPT ![d] = "refused"]
          /\ UNCHANGED <<call, queue, late, marked, leaseVars>>
       \/ /\ Cardinality(Counted) < Cap \/ Break = "NoCap"
          /\ status' = [status EXCEPT ![d] = "starting"]
          /\ Request(d, "start")
          /\ marked' = [marked EXCEPT ![d] = MarkedFirst(d)]
          /\ UNCHANGED leaseVars
       \/ /\ d \in Queued /\ (Cardinality(Counted) < Cap \/ Break = "NoCap")
          /\ status' = [status EXCEPT ![d] = "starting"]
          /\ call' = [call EXCEPT ![d] = "lease"]
          /\ sched' = [sched EXCEPT ![d] = "queued"]
          /\ owed' = [owed EXCEPT ![d] = TRUE]
          /\ atOnce' = [atOnce EXCEPT ![d] = TRUE]
          /\ UNCHANGED <<queue, late, marked, startTold>>
    /\ UNCHANGED <<up, restarts, parentVars, stops, wake, idles, overdue, told, keys, againStarts,
                   woken, ownDone, ownTold, dvars, held, resumes, proc, reply, kills, shell,
                   persons, rsrc, sess, pipe, taken, resumed>>

\* The queued lease's one more answer (Schedule.tla's Tell). Delegates waits
\* for it in memory: granted, the call of Sessions begins as StartAsked's
\* does; refused, the row is refused with the reason and nothing held. With
\* no wait in memory (a restart), the answer reaches no one, and the row is
\* refused at its deadline (Settled).
LeaseAnswered(d) ==
    /\ sched[d] = "queued"
    /\ sched' = [sched EXCEPT ![d] = "none"]
    /\ IF call[d] = "lease"
         THEN \/ /\ Request(d, "start")
                 /\ marked' = [marked EXCEPT ![d] = MarkedFirst(d)]
                 /\ UNCHANGED status
              \/ /\ status' = [status EXCEPT ![d] = "refused"]
                 /\ call' = [call EXCEPT ![d] = "none"]
                 /\ UNCHANGED <<queue, late, marked>>
         ELSE UNCHANGED <<status, call, queue, late, marked>>
    /\ UNCHANGED <<up, restarts, parentVars, stops, wake, idles, overdue, told, keys, againStarts,
                   woken, ownDone, ownTold, owed, atOnce, startTold, dvars, held, resumes, proc,
                   reply, kills, shell, persons, rsrc, sess, pipe, taken, resumed>>

\* In a turn the parent starts the branch again. While the delegate's
\* session is live the start answers it and writes nothing: no step. A row
\* with no report whose process is gone does not count as running, so the
\* start goes on, as a new row with its own brief, under the cap that
\* counts it already; the old row is history, and its resume never comes.
\* StartOverLive goes on while the process lives. F-608: the old row's start lease
\* stays its own; the new row's is granted at once. The old row is written stopped
\* in this step, so no history row is left running; ReplacedRuns leaves it so.
StartAgain(d) ==
    /\ up /\ parentRuns /\ turn /\ status[d] = "running" /\ call[d] = "none"
    /\ reply[d] = "none" /\ againStarts < MaxAgain
    /\ againStarts' = againStarts + 1
    /\ proc[d] = "dead" \/ Break = "StartOverLive"
    \* The new row holds no process until Sessions starts one; a live one runs on.
    /\ proc' = [proc EXCEPT ![d] = IF @ = "dead" THEN "none" ELSE @]
    /\ status' = [status EXCEPT ![d] = "starting"]
    /\ resumes' = [resumes EXCEPT ![d] = 0]
    /\ Request(d, "start")
    /\ sess' = [sess EXCEPT ![d] = "none"]
    /\ marked' = [marked EXCEPT ![d] = MarkedFirst(d)]
    /\ taken' = [taken EXCEPT ![d] = 0]
    /\ resumed' = [resumed EXCEPT ![d] = 0]
    /\ hist' = [hist EXCEPT ![d] = @ + IF startRel[d] THEN 0 ELSE 1]
    /\ histRun' = [histRun EXCEPT ![d] = IF Break = "ReplacedRuns" THEN @ + 1 ELSE @]
    /\ UNCHANGED <<up, restarts, parentVars, stops, wake, idles, overdue, told, keys, woken,
                   ownDone, ownTold, leaseVars, dvars, held, reply, kills, shell, persons, rsrc,
                   pipe, repair>>

\* Sessions takes the request from its mailbox, whether Delegates runs or
\* not. In the caller's time it writes its own row first (Start.tla). Past
\* the caller's deadline it answers {:refused, :caller_gone} and writes
\* nothing, so a row Delegates refused with no Sessions row stays without a
\* process. TakeStale takes it as one in time.
Called(d) ==
    /\ queue[d] # "none" /\ sess[d] = "none"
    /\ queue' = [queue EXCEPT ![d] = "none"]
    /\ IF late[d] /\ Break # "TakeStale"
         THEN UNCHANGED sess
         ELSE sess' = [sess EXCEPT ![d] = queue[d]]
    /\ UNCHANGED <<others, delegateVars, call, late, marked, pipe, taken, resumed>>

\* The caller's deadline passes while the request waits in Sessions' mailbox.
\* It comes before the row's, so the row is not refused before it.
CallerLate(d) ==
    /\ queue[d] # "none" /\ ~late[d]
    /\ late' = [late EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<others, delegateVars, call, queue, sess, marked, pipe, taken, resumed>>

\* The caller's wait ends after its deadline: Delegates' call answers
\* {:unknown, {:timeout, wait}}, and the row waits for Settled while the
\* request may still wait in Sessions' mailbox.
CallGivesUp(d) ==
    /\ up /\ call[d] # "none" /\ queue[d] # "none" /\ late[d]
    /\ call' = [call EXCEPT ![d] = "none"]
    /\ UNCHANGED <<others, delegateVars, queue, late, sess, marked, pipe, taken, resumed>>

\* Sessions holds the process, which waits for its first message, or
\* refuses. A resumed process reads a FIFO of its own: no line written for
\* the process before reaches it (Stream.tla). An interactive process
\* starts with its message as the prompt argument the launch marked, and
\* its session file confirms it. A headless process is held first, and
\* the message marked before the call goes into its FIFO in the same step.
SessionsDecides(d) ==
    /\ sess[d] \in {"start", "resume"}
    /\ \/ /\ sess' = [sess EXCEPT ![d] = IF d \in Interactive THEN "running" ELSE "held"]
          /\ proc' = [proc EXCEPT ![d] = "waiting"]
          /\ pipe' = [pipe EXCEPT ![d] = IF marked[d] THEN 1 ELSE 0]
          /\ resumed' = [resumed EXCEPT ![d] = IF sess[d] = "resume" THEN @ + 1 ELSE @]
       \/ /\ sess' = [sess EXCEPT ![d] = "refused"]
          /\ UNCHANGED <<proc, pipe, resumed>>
    /\ UNCHANGED <<others, status, held, resumes, reply, kills, shell, persons, rsrc, call, queue,
                   late, marked, taken>>

\* A held headless process's init, once it read its first line, confirms
\* the start; a process gone first is never confirmed, and the call is
\* refused (no process of it runs).
Confirmed(d) ==
    /\ sess[d] = "held"
    /\ \/ proc[d] \in {"working", "idle"} /\ sess' = [sess EXCEPT ![d] = "running"]
       \/ proc[d] = "dead" /\ sess' = [sess EXCEPT ![d] = "refused"]
    /\ UNCHANGED <<others, delegateVars, call, queue, late, marked, pipe, taken, resumed>>

\* What a settled call writes: a start runs or is refused; a resume runs,
\* or its refusal is the report, as a second kill's is.
Outcome(d, s) ==
    IF status[d] = "starting"
      THEN IF s = "running" THEN "running" ELSE "refused"
      ELSE IF s = "running" THEN "running" ELSE "failed"

\* The report is handed to Mailbox: the reply to the brief, from d to the
\* parent, stored as its row, read from the turn `src` ("none" for the
\* framework's notice). Under HeldInMemory it waits in memory first.
Report(d, src) ==
    /\ rsrc' = [rsrc EXCEPT ![d] = src]
    /\ IF Break = "HeldInMemory"
         THEN held' = held \cup {d} /\ UNCHANGED dvars
         ELSE /\ D!StoreRow(d, d, Parent, "reply", d, d)
              /\ UNCHANGED <<held, hand, claimed, wire, waiter, dcall, tx, fold, rmem, last,
                             unsure, lost, wrong>>

NoReport == UNCHANGED <<held, dvars, rsrc>>

\* The turn the report is read from: the reply to the brief's key, the
\* result of the first turn of its chain (the brief's or the word to go on's,
\* then its own turns) that ended with no background work open (F-543).
\* LastReply reads the transcript's last reply, whatever turn it ends; a read
\* before any such turn (OpenTaken's) is of a turn that ended with work open.
ReplyTurn(d) ==
    CASE Break = "LastReply" -> reply[d]
      [] reportTurn[d] = "none"   -> "open"
      [] OTHER               -> reportTurn[d]

\* Nothing of the framework's is left to wait for.
Over == {"no", "gone"}

\* A turn of d that ends with `sh` its background work closes its report's
\* chain: no report yet, no turn of the chain closed it before, and no
\* background command runs on, no run is open and no run's end is untold (F-943).
Closes(d, sh) ==
    /\ status[d] \in {"starting", "running", "resuming"} /\ reportTurn[d] = "none"
    /\ d \notin sh \/ (Break = "HeadlessOpen" /\ d \notin Interactive)
    /\ \/ fwrun'[d] \in Over \/ Break = "RunOpen"
       \/ Break = "RerunCloses" /\ proc[d] = "own" /\ fwrun'[d] = "open"

\* The background work a turn's end may leave running: a headless delegate's only where its
\* wakes are modeled, since its end is a turn of its own.
Leaves(d) == IF d \in Interactive \/ MaxWakes > 0 THEN {shell, shell \cup {d}} ELSE {shell}

\* ... and a run of the framework's or a held wait: a new one, or the one it had.
LeavesRun(d) ==
    fwrun' \in IF d \in Runs /\ fwrun[d] \in Over
                 THEN {fwrun, [fwrun EXCEPT ![d] = "open"], [fwrun EXCEPT ![d] = "wait"]}
                 ELSE {fwrun}

\* What of d's work is open now, as the notice at the bound may say.
OpenNow(d) == proc[d] # "dead" /\ (d \in shell \/ fwrun[d] \in {"open", "wait"})

\* F-622: the chain's background work ends while a turn outside the chain runs
\* (a person's here, which stands for a typed row's too): its notification joins
\* that turn, so no turn of its own wakes for it. That turn's end closes the chain
\* (F-943), unless it leaves work open itself.
Absorbs(d) ==
    /\ status[d] = "running" /\ reportTurn[d] = "none"
    /\ d \in shell /\ d \notin shell' /\ proc[d] = "person" /\ proc'[d] = "person"

\* The steps that write `fwrun` themselves: a turn's end, and an own turn that begins.
RunKept ==
    IF \E d \in Delegates :
          \/ proc[d] \in {"working", "person", "own"} /\ proc'[d] = "idle"
          \/ proc[d] = "idle" /\ proc'[d] = "own"
    THEN TRUE ELSE UNCHANGED fwrun

\* A turn that begins or ends, and a row settled, drop what a settle found of d.
LookKept ==
    look' = [d \in Delegates |->
                IF up' /\ status'[d] = "running" /\ proc[d] = "idle" /\ proc'[d] = "idle"
                  THEN look[d] ELSE "no"]

\* F-543: each step keeps `reportTurn`, but a turn that ends and closes the chain: the
\* brief's (proc working), its own (proc own), or a person's that the work ended in (F-943).
TurnKept ==
    /\ RunKept /\ LookKept
    \* The notice of an end begins an own turn: its row is not marked yet.
    /\ unmarked' = unmarked \cup {d \in Delegates : fwrun[d] = "ended" /\ fwrun'[d] = "no"}
    /\ reportTurn' = [d \in Delegates |->
                     IF /\ \/ proc[d] = "working"
                           \/ proc[d] = "own" /\ Break # "QueuedLeaves"
                           \/ /\ proc[d] = "person"
                              /\ \/ d \in absorbed /\ Break # "AbsorbedWaits"
                                 \/ Break = "MessageJoins"
                        /\ proc'[d] = "idle"
                        /\ Closes(d, shell')
                       THEN reply'[d] ELSE reportTurn[d]]
    /\ absorbed' = {d \in Delegates : (d \in absorbed \/ Absorbs(d)) /\ proc'[d] = "person"}

Settle(d, s) ==
    /\ status' = [status EXCEPT ![d] = Outcome(d, s)]
    /\ IF Outcome(d, s) = "failed" THEN Report(d, "none") ELSE NoReport

\* F-620: an answer that runs the row wakes a settle of it, which reads its report. The cue
\* of a turn that ended before the answer met the row starting, and was spent. AnswerUncued
\* wakes none.
Wakes(d, s) == wake' = IF s = "running" /\ Break # "AnswerUncued" THEN wake \cup {d} ELSE wake

\* Sessions answered the call under way: its row settled, or, with no row, a
\* request taken past the caller's deadline while the call still waited.
CallAnswered(d) ==
    /\ up /\ call[d] \in {"start", "resume"}
    /\ \/ sess[d] \in {"running", "refused"}
       \/ sess[d] = "none" /\ queue[d] = "none"
    /\ call' = [call EXCEPT ![d] = "none"]
    /\ IF status[d] \in {"starting", "resuming"}
         THEN Settle(d, sess[d]) /\ UNCHANGED resumes
         \* ResumeBeforeRow: the row learns of the resume only now.
         ELSE /\ resumes' = [resumes EXCEPT ![d] = @ + 1]
              /\ UNCHANGED status /\ NoReport
    /\ Wakes(d, sess[d])
    /\ UNCHANGED <<up, restarts, parentVars, stops, proc, reply, kills, shell, persons, queue,
                   late, sess, marked, pipe, taken, resumed, policyVars>>

\* After a restart or a call's give-up, a row whose call was cut off is
\* settled by Sessions' row of that call, once that row is settled; with
\* none by the row's deadline, which a request waiting in the caller's time
\* has not reached, the call never reached Sessions, and it is not made again.
Settled(d) ==
    /\ up /\ call[d] = "none" /\ status[d] \in {"starting", "resuming"}
    /\ \/ sess[d] \in {"running", "refused"}
       \/ sess[d] = "none" /\ (queue[d] = "none" \/ late[d])
       \/ Break = "SettleEarly"
    /\ Settle(d, sess[d]) /\ Wakes(d, sess[d])
    /\ UNCHANGED <<up, restarts, parentVars, stops, resumes, proc, reply, kills, shell, persons,
                   callVars, policyVars>>

\* F-593: at Delegates' start, or any settle after, a starting row whose
\* call was made under an earlier start id, with no call of it in memory and
\* no Sessions row of its call, is refused at once: no request of it waits
\* and none will come. SettleEager reads no start id.
CutSettled(d) ==
    /\ up /\ call[d] = "none" /\ status[d] = "starting" /\ sess[d] = "none"
    /\ prior[d] \/ Break = "SettleEager"
    /\ Settle(d, "none")
    /\ early' = [early EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<up, restarts, parentVars, stops, wake, resumes, proc, reply, kills, shell,
                   persons, callVars, policyVars, prior>>

\* Every other step: a call made in it is made under the current start id.
StartIdKept ==
    /\ prior' = [d \in Delegates |-> prior[d] /\ call'[d] \in {"none", call[d]}]
    /\ UNCHANGED early

\* A headless delegate's message goes in through Stream under the uuid the
\* row holds, which Stream refuses a second time. Under NewUuid each write
\* has a uuid of its own.
InputWritten(d) ==
    /\ up /\ d \notin Interactive /\ status[d] = "running" /\ call[d] = "none"
    /\ proc[d] \in {"waiting", "working", "idle"} /\ pipe[d] = 0
    /\ ~marked[d] \/ Break = "NewUuid"
    /\ marked' = [marked EXCEPT ![d] = TRUE]
    /\ pipe' = [pipe EXCEPT ![d] = 1]
    /\ UNCHANGED <<others, delegateVars, call, queue, late, sess, taken, resumed>>

\* The delegate takes its message and starts a turn.
InputTaken(d) ==
    /\ proc[d] \in {"waiting", "idle"} /\ pipe[d] > 0
    /\ pipe' = [pipe EXCEPT ![d] = @ - 1]
    /\ proc' = [proc EXCEPT ![d] = "working"]
    /\ reply' = [reply EXCEPT ![d] = "none"]
    /\ taken' = [taken EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<others, status, held, resumes, kills, shell, persons, rsrc, call, queue, late,
                   sess, marked, resumed>>

\* A person attached to an interactive delegate types a prompt once its
\* turn has ended: a turn of its own, after the brief's. A headless one's
\* stands for a message sent to it, whose turn is no turn of the chain (F-975).
PersonTypes(d) ==
    /\ proc[d] = "idle" /\ persons < MaxPersonTurns
    /\ proc' = [proc EXCEPT ![d] = "person"]
    /\ persons' = persons + 1
    /\ UNCHANGED <<others, status, held, resumes, reply, kills, shell, rsrc, callVars>>

\* Its turn ends with its last reply, and its Stop event (the result in its
\* log, or an interactive session's Stop hook) comes. A kill before that is
\* written loses it; here, with the framework down the event reaches nothing.
\* A headless start reads the init every 200 ms while it waits, and a turn
\* takes longer than that: the init is read before the turn it began ends.
\* A turn that ended and a process that exited within one read would leave
\* the start refused and the reply unread (F-152's build note, new-2).
\* An interactive turn's transcript ends with Claude Code's turn-end line
\* (`turn_duration`, after the reply and the Stop hooks' summary), written as
\* the turn ends; a background command the turn started may run on, and its
\* session file then reads `shell` (F-269).
DelegateFinishes(d) ==
    /\ proc[d] \in {"working", "person"}
    /\ sess[d] # "held"
    /\ proc' = [proc EXCEPT ![d] = "idle"]
    /\ reply' = [reply EXCEPT ![d] = IF proc[d] = "working" THEN "brief" ELSE "person"]
    /\ stops' = IF up THEN stops \cup {d} ELSE stops
    /\ shell' \in Leaves(d) /\ LeavesRun(d)
    /\ UNCHANGED <<up, restarts, parentVars, status, held, resumes, kills, persons, rsrc, callVars,
                   policyVars, dvars, wake>>

\* That background command ends. A hung one (a server, a watcher) never does,
\* so this step has no fairness.
BackgroundEnds(d) ==
    /\ d \in shell
    /\ shell' = shell \ {d}
    /\ UNCHANGED <<others, status, held, resumes, proc, reply, kills, persons, rsrc, callVars>>

\* Its turn ends with nothing the framework reads as its report (an
\* interactive turn with no reply text): an idle state of its own begins.
\* As in DelegateFinishes, the init is read before a turn ends.
TurnEndsBare(d) ==
    /\ d \in Stalls /\ proc[d] = "working"
    /\ sess[d] # "held"
    /\ proc' = [proc EXCEPT ![d] = "stalled"]
    /\ idles' = [idles EXCEPT ![d] = @ + 1]
    /\ overdue' = [overdue EXCEPT ![d] = FALSE]
    /\ told' = [told EXCEPT ![d] = 0]
    /\ UNCHANGED <<up, restarts, parentVars, status, held, resumes, reply, kills, shell, persons,
                   rsrc, stops, wake, callVars, keys, againStarts, woken, ownDone, ownTold,
                   leaseVars, dvars>>

\* A background command of its own ends and wakes it: a turn that answers no
\* message (F-155). Its row may still be running, its report not yet read.
\* The notice of a run's end begins one too, or waits for the next (F-943).
OwnWakes(d) ==
    /\ proc[d] = "idle" /\ status[d] \in {"running", "finished"} /\ woken[d] < MaxWakes
    /\ fwrun' \in IF fwrun[d] = "ended" THEN {fwrun, [fwrun EXCEPT ![d] = "no"]} ELSE {fwrun}
    /\ proc' = [proc EXCEPT ![d] = "own"]
    /\ woken' = [woken EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<up, restarts, parentVars, status, held, resumes, reply, kills, shell, persons,
                   rsrc, stops, wake, callVars, idles, overdue, told, keys, againStarts, ownDone,
                   ownTold, leaseVars, dvars>>

\* A run of d's ends: it has a limit, so this is fair. Its part tells d, or has nothing to tell:
\* a waiter of d's read the end, or no agent is named to be told (F-960).
RunEnds(d) ==
    /\ fwrun[d] = "open"
    /\ \E e \in {"untold", "gone"} : fwrun' = [fwrun EXCEPT ![d] = e]
    /\ UNCHANGED <<reportTurn, absorbed, unmarked, look>>

\* A held wait of d's ends, or a call told "later" (F-983). What a wait waits on may take days, so
\* it is not fair.
WaitEnds(d) ==
    /\ fwrun[d] = "wait"
    /\ fwrun' = [fwrun EXCEPT ![d] = "untold"]
    /\ UNCHANGED <<reportTurn, absorbed, unmarked, look>>

\* The notice of the end is stored to d.
EndStored(d) ==
    /\ fwrun[d] = "untold"
    /\ fwrun' = [fwrun EXCEPT ![d] = "ended"]
    /\ UNCHANGED <<reportTurn, absorbed, unmarked, look>>

\* Its write has no answer for good (a forced end, a waiter past its bound): the row rests
\* unknown, and no turn is known to take it.
EndRests(d) ==
    /\ fwrun[d] = "ended"
    /\ fwrun' = [fwrun EXCEPT ![d] = "rests"]
    /\ UNCHANGED <<reportTurn, absorbed, unmarked, look>>

\* A settle looks for what is left to come: the notices in Mailbox, then what the parts know. An
\* end stored between the two reads is in neither, so the notices are read again (LastStands).
\* A look with a run or a wait open ends there, so none begins here: the end that comes after it
\* is untold first, and a look may begin then. Only a delegate of Runs has any of these.
Looks(d) ==
    /\ up /\ status[d] = "running" /\ proc[d] = "idle" /\ d \in Runs \ shell
    /\ reply[d] # "none" /\ reportTurn[d] = "none"
    /\ \/ /\ look[d] = "no" /\ fwrun[d] \in Over \cup {"untold"}
          /\ look' = [look EXCEPT ![d] = "rows"]
       \/ /\ look[d] = "rows"
          /\ look' = [look EXCEPT ![d] = IF fwrun[d] \in {"open", "wait", "untold"}
                                           THEN "no" ELSE "parts"]
    /\ UNCHANGED <<reportTurn, absorbed, fwrun, unmarked>>

\* That notice goes into the turn that runs, a headless one's by a hook (F-975): a person's or a
\* message's, whose end then closes the chain, or its own.
RunJoins(d) ==
    /\ fwrun[d] = "ended" /\ proc[d] \in {"person", "own"}
    /\ UNCHANGED look
    /\ fwrun' = [fwrun EXCEPT ![d] = "no"] /\ unmarked' = unmarked \cup {d}
    /\ absorbed' = IF proc[d] = "person" /\ reportTurn[d] = "none" /\ status[d] = "running"
                   THEN absorbed \cup {d} ELSE absorbed
    /\ UNCHANGED reportTurn

\* Mailbox reads that a turn took the notice and marks its row delivered. The mark announces
\* itself, and Delegates' next settle looks at d again (F-975). While Delegates is down the cue is
\* lost, but its start settles every row.
RowMarked(d) ==
    /\ d \in unmarked
    /\ unmarked' = unmarked \ {d}
    /\ wake' = IF up /\ status[d] = "running" /\ Break # "MarkUncued" THEN wake \cup {d} ELSE wake
    /\ UNCHANGED <<up, restarts, parentVars, delegateVars, stops, callVars, policyVars, dvars,
                   seatVars, endVars, cutVars, histVars, reportTurn, absorbed, fwrun, look>>

\* That turn ends with its last reply and its result, which the log or the
\* transcript keeps, and its Stop event comes. An interactive one may end
\* with a background command it started still running (F-543). The turn
\* that closes the report's chain is the report's, not told as its own.
OwnTurnEnds(d) ==
    /\ proc[d] = "own"
    /\ proc' = [proc EXCEPT ![d] = "idle"]
    /\ reply' = [reply EXCEPT ![d] = "own"]
    /\ shell' \in Leaves(d) /\ LeavesRun(d)
    /\ ownDone' = IF Closes(d, shell') THEN ownDone ELSE ownDone \cup {<<d, woken[d]>>}
    /\ stops' = IF up THEN stops \cup {d} ELSE stops
    /\ UNCHANGED <<up, restarts, parentVars, status, held, resumes, kills, persons, rsrc,
                   callVars, idles, overdue, told, keys, againStarts, woken, ownTold, leaseVars,
                   dvars, wake>>

DelegateKilled(d) ==
    /\ proc[d] \in {"waiting", "working", "person", "idle", "stalled", "own", "msg"}
    /\ kills < MaxKills
    /\ proc' = [proc EXCEPT ![d] = "dead"]
    /\ kills' = kills + 1
    /\ shell' = shell \ {d}
    /\ UNCHANGED <<others, status, held, resumes, reply, persons, rsrc, callVars>>

-----------------------------------------------------------------------------
(* Delegates: from a finish or a kill to the report handed to Mailbox *)

\* An interactive report's turn has ended once its transcript shows the
\* turn-end line after the reply (F-269), whatever its session file reads:
\* that line comes with the turn's end, so the reply read here is in an ended
\* turn. Under BackgroundHolds the session file decides, and while a
\* background command runs it reads `shell`, which holds the report.
ReportTurnEnded(d) == d \notin shell \/ Break # "BackgroundHolds"

\* F-543: a report is read only once a turn of its chain ended with no
\* background work open. OpenTaken reads it from any turn that ended.
ReportReady(d) == IF Break = "OpenTaken" THEN reply[d] # "none" ELSE reportTurn[d] # "none"

\* F-975: the end's row is not marked delivered yet, so the end does not count as taken. Once the
\* process is gone, the log or the transcript itself says which ends a turn took.
MarkAwaited(d) == d \in unmarked /\ proc[d] # "dead"

\* The Stop event is the cue to read the report. Only a running delegate's
\* row changes, so the event and the transcript fallback give one report.
\* F-620: its settle serves every wake queued before it, and passes a row
\* whose call is under way: the cue is spent, and the row keeps no wake.
StopHandled(d) ==
    /\ up /\ d \in stops
    /\ status[d] = "running" => ReportReady(d) /\ ReportTurnEnded(d) /\ ~MarkAwaited(d)
    \* F-542: the event is read through the session, which a taken agent row no longer names.
    /\ status[d] = "running" => ~Orphaned(d)
    /\ stops' = stops \ {d}
    /\ wake' = wake \ {d}
    /\ IF status[d] = "running"
         THEN status' = [status EXCEPT ![d] = "finished"] /\ Report(d, ReplyTurn(d))
         ELSE UNCHANGED status /\ NoReport
    /\ UNCHANGED <<up, restarts, parentVars, resumes, proc, reply, kills, shell, persons, callVars,
                   policyVars>>

\* A restart lost the Stop event, or its cue was spent on a row still
\* starting: the transcript's reply is the report. F-620: a settle reads it,
\* so the step waits for a wake.
TranscriptRead(d) ==
    /\ up /\ Break # "NoTranscriptFallback"
    /\ status[d] = "running" /\ ReportReady(d) /\ d \notin stops /\ ReportTurnEnded(d)
    /\ ~Orphaned(d) /\ d \in wake /\ ~MarkAwaited(d)
    /\ wake' = wake \ {d}
    /\ status'= [status EXCEPT ![d] = "finished"] /\ Report(d, ReplyTurn(d))
    /\ UNCHANGED <<up, restarts, parentVars, resumes, proc, reply, kills, shell, persons, stops,
                   callVars, policyVars>>

\* F-975: a settle reads the turn that took an end while the end's row is not marked delivered
\* yet. It finds the end not taken, so there is no report, and the wake is spent.
LooksTooSoon(d) ==
    /\ up /\ status[d] = "running" /\ ReportReady(d) /\ ReportTurnEnded(d) /\ ~Orphaned(d)
    /\ MarkAwaited(d) /\ d \in stops \cup wake
    /\ stops' = stops \ {d} /\ wake' = wake \ {d}
    /\ NoReport
    /\ UNCHANGED <<up, restarts, parentVars, status, resumes, proc, reply, kills, shell, persons,
                   callVars, policyVars>>

\* F-543: the chain is still open past the app's bound: a turn of it has a
\* reply, but none ended with no background work open. With work open now (a
\* command that never ends) the row is settled with the framework's notice, which
\* names that work and holds the last reply in full ("bound"). With none (the process
\* gone with its work, or work that ended and began no turn, F-943) the last
\* reply is the report ("last"), at a bound of its own. Time is abstract: the
\* bound passes, so the step is fair.
OpenBound(d) ==
    /\ up /\ status[d] = "running" /\ call[d] = "none"
    /\ reply[d] # "none" /\ reportTurn[d] = "none"
    /\ Break = "NoWake" => OpenNow(d)
    \* A run's own time is not counted; a held wait's is, and so is a notice's that rests.
    /\ fwrun[d] # "open"
    /\ Break = "WaitUncounted" => fwrun[d] # "wait"
    /\ Break = "RestHolds" => fwrun[d] # "rests"
    \* With nothing left to come, the next settles take the last reply, with no bound.
    /\ ~(fwrun[d] = "gone" /\ proc[d] = "idle" /\ d \notin shell)
    /\ status' = [status EXCEPT ![d] = "finished"]
    /\ Report(d, CASE Break = "BareBound" -> "bare"
                   [] OpenNow(d) \/ Break = "AbsorbedWaits" -> "bound"
                   [] OTHER -> "last")
    /\ UNCHANGED <<up, restarts, parentVars, resumes, proc, reply, kills, shell, persons, stops,
                   wake, callVars, policyVars>>

\* F-960: nothing of d's is open, untold or on its way to it, so no turn will come of its work:
\* its last reply is the report ("stands"). JoinStands reads an end that went into a turn as
\* taken before that turn ends.
LastStands(d) ==
    /\ up /\ status[d] = "running" /\ call[d] = "none"
    /\ \/ proc[d] = "idle" /\ look[d] = "parts" /\ Break # "GoneHolds"
       \/ /\ Break = "JoinStands" /\ proc[d] \in {"person", "own"} /\ d \in Runs
          /\ reportTurn[d] = "none"
    /\ fwrun[d] \in Over \/ Break = "LooksOnce"
    /\ d \notin unmarked \/ Break = "JoinStands"
    /\ status' = [status EXCEPT ![d] = "finished"] /\ Report(d, "stands")
    /\ UNCHANGED <<up, restarts, parentVars, resumes, proc, reply, kills, shell, persons, stops,
                   wake, callVars, policyVars>>

\* Under HeldInMemory: the report waits in memory, then is stored.
HeldStored(d) ==
    /\ up /\ d \in held
    /\ held' = held \ {d}
    /\ D!StoreRow(d, d, Parent, "reply", d, d)
    /\ UNCHANGED <<up, restarts, parentVars, status, resumes, proc, reply, kills, shell, persons,
                   rsrc, stops, wake, callVars, policyVars, hand, claimed, wire, waiter, dcall, tx,
                   fold, rmem, last, unsure, lost, wrong>>

\* A process killed before its last reply is resumed once: the row counts
\* the resume, as resuming, before Sessions is asked, with the next turn's
\* message under a uuid of its own (marked by launch for an interactive
\* one, by stream for a headless one). A second kill is the report.
KillSeen(d) ==
    /\ up /\ call[d] = "none" /\ reply[d] = "none"
    /\ \/ status[d] = "running" /\ proc[d] = "dead"
       \* StaleWalk: the copy reads running; its process is gone, as a killed one's is.
       \/ Break = "StaleWalk" /\ d \in copy /\ proc[d] = "none"
    /\ ~Orphaned(d)
    /\ IF resumes[d] = 0 \/ Break = "ResumeAgain"
         THEN /\ Request(d, "resume")
              /\ sess' = [sess EXCEPT ![d] = "none"]
              /\ marked' = [marked EXCEPT ![d] = MarkedFirst(d)]
              /\ IF Break = "ResumeBeforeRow"
                   THEN UNCHANGED <<status, resumes>>
                   ELSE /\ status' = [status EXCEPT ![d] = "resuming"]
                        /\ resumes' = [resumes EXCEPT ![d] = @ + 1]
              /\ NoReport
         ELSE /\ status' = [status EXCEPT ![d] = "failed"]
              /\ Report(d, "none")
              /\ UNCHANGED <<resumes, call, queue, late, sess, marked>>
    /\ UNCHANGED <<up, restarts, parentVars, proc, reply, kills, shell, persons, stops, wake, pipe,
                   taken, resumed, policyVars>>

\* Delegates' wake at the bound the app sets, from when it first read the
\* idle state: kept in memory, so a restart starts it again.
BoundPasses(d) ==
    /\ up /\ Idle(d) /\ ~overdue[d]
    /\ overdue' = [overdue EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<up, restarts, parentVars, delegateVars, stops, wake, callVars, idles, told, keys,
                   againStarts, woken, ownDone, ownTold, leaseVars, dvars>>

\* Past the bound, the parent is told once per idle state: a notice stored
\* in Mailbox under the state's key, which Mailbox takes once. Nothing is
\* done to the delegate.
IdleTold(d) ==
    \* StaleIdle: the pass's copy reads running, and the bound passed before the stop.
    /\ up /\ (Idle(d) \/ (Break = "StaleIdle" /\ d \in copy)) /\ overdue[d]
    /\ IdleKey(d) \notin keys
    /\ keys' = keys \cup {IdleKey(d)}
    /\ told' = [told EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<up, restarts, parentVars, delegateVars, stops, wake, callVars, idles, overdue,
                   againStarts, woken, ownDone, ownTold, leaseVars, dvars>>

\* An own turn's last reply goes to the parent once the report is handed
\* on: a notice stored under the turn's key, which Mailbox takes once. One
\* that ended before the report's chain closed, with work open, is progress,
\* told at once (F-543).
TurnTold(d, n) ==
    /\ up /\ <<d, n>> \in ownDone /\ TurnKey(d, n) \notin keys
    /\ Stored(d) \/ (status[d] = "running" /\ reportTurn[d] = "none")
    /\ keys' = keys \cup {TurnKey(d, n)}
    /\ ownTold' = [ownTold EXCEPT ![<<d, n>>] = @ + 1]
    /\ UNCHANGED <<up, restarts, parentVars, delegateVars, stops, wake, callVars, idles, overdue,
                   told, againStarts, woken, ownDone, leaseVars, dvars>>

\* A queued start's outcome, once its row has left starting: a notice to the
\* parent stored under the row's key, which Mailbox takes once. StartNoKey
\* stores it whether or not the key was taken.
StartTold(d) ==
    /\ up /\ owed[d] /\ status[d] # "starting"
    /\ StartKey(d) \notin keys \/ Break = "StartNoKey"
    /\ keys' = keys \cup {StartKey(d)}
    /\ startTold' = [startTold EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<up, restarts, parentVars, delegateVars, stops, wake, callVars, idles, overdue,
                   told, againStarts, woken, ownDone, ownTold, sched, owed, atOnce, dvars>>

\* The row's mark cleared once Mailbox has the notice: a write of its own, so
\* a restart may fall between the two.
StartCleared(d) ==
    /\ up /\ owed[d] /\ StartKey(d) \in keys
    /\ owed' = [owed EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<up, restarts, parentVars, delegateVars, stops, wake, callVars, idles, overdue,
                   told, keys, againStarts, woken, ownDone, ownTold, sched, atOnce, startTold,
                   dvars>>

\* F-437: nothing due to a finished delegate: its process idles in an ended turn, and no row
\* to it is stored or written in. What a stop's guard reads (no row to it open).
Done(d) == proc[d] = "idle" /\ inbox[d] = 0 /\ mpipe[d] = 0 /\ pipe[d] = 0

\* F-556: what the stop's own guard reads at the end: no turn running and no row written in.
Idles(d) == proc[d] = "idle" /\ mpipe[d] = 0 /\ pipe[d] = 0

\* Quiet for its own end: finished, its report delivered, nothing due to it.
EndQuiet(d) ==
    /\ status[d] = "finished" /\ Done(d)
    /\ row[d].st = "delivered" \/ Break = "EndBeforeDelivery"

\* The delegate ends, its process with it, only once its report is delivered: a failed one,
\* or one whose process is gone, at once; a finished one whose process lives by itself, once
\* its bound passed while it stayed quiet (F-437), through the end a stop takes (EndStops).
\* EndsWithMessage ends it whatever is due.
DelegateEnds(d) ==
    /\ up /\ status[d] \in {"finished", "failed"}
    /\ row[d].st = "delivered" \/ Break = "EndBeforeDelivery"
    /\ \/ status[d] = "failed" \/ proc[d] = "dead"
       \/ Break = "EndsWithMessage"
    /\ status' = [status EXCEPT ![d] = "ended"]
    /\ proc' = [proc EXCEPT ![d] = "none"]
    /\ shell' = shell \ {d}
    /\ UNCHANGED <<others, held, resumes, reply, kills, persons, rsrc, callVars>>

\* The own end's stop (F-437): its task read Mailbox first (EndRead), and the stop's guard
\* reads only what is written in (F-556). The process ends here, and the row's end comes in
\* a later step (F-639: in the code, at a later settle of Delegates). NoSelfEnd leaves the end
\* to a parent's stop, which may never come.
EndStops(d) ==
    /\ up /\ Break # "NoSelfEnd" /\ endRead[d] /\ status[d] = "finished" /\ Idles(d)
    /\ proc' = [proc EXCEPT ![d] = "dead"]
    /\ shell' = shell \ {d}
    /\ UNCHANGED <<others, status, held, resumes, reply, kills, persons, rsrc, callVars>>

\* F-454: a parent's stop of a delegate that has no report. Its turn that the brief began
\* ended with nothing the framework reads as a report (an interactive turn with no reply
\* text), and its later work went to the parent as replies to messages, which are never a
\* report. Without this step the row reads running for ever and holds its place under the
\* cap. The stop ends it only while it is idle with nothing due to it, no report stored or
\* held, and no turn ended that a report could still be read from (`reply` none, no Stop
\* event held): never a turn's report not yet read. StopUnread drops that last guard, and
\* the stop then drops a report the framework was about to read (NoReportLost). A parent's
\* choice, so the step has no fairness.
\* F-943: a chain whose work ended in a person's turn has its report from that turn's end, so
\* the stop takes it (StopTakes) and never ends such a delegate as unreported.
StopUnreported(d) ==
    /\ up /\ status[d] = "running" /\ call[d] = "none"
    /\ proc[d] \in {"idle", "stalled"} /\ inbox[d] = 0 /\ mpipe[d] = 0 /\ pipe[d] = 0
    /\ ~Stored(d) /\ d \notin held
    /\ \/ reply[d] = "none" /\ d \notin stops
       \/ Break = "StopUnread"
    /\ status' = [status EXCEPT ![d] = "ended"]
    /\ proc' = [proc EXCEPT ![d] = "none"]
    /\ shell' = shell \ {d}
    /\ UNCHANGED <<others, held, resumes, reply, kills, persons, rsrc, callVars>>

\* F-641: a parent's stop of an idle delegate whose report is ready but not yet read. A turn of
\* its chain ended with no work open, it idles with nothing due to it and its session file reads
\* idle, but the walk has not read the report yet: a slow walk held such a stop for hours. The
\* stop takes the report itself, from that turn, as the walk would; the row is then finished, so
\* the walk's later read of it hands nothing again. It ends the process at once (Sessions' stop),
\* with the report stored but not yet delivered, and the agent row ends only once it is
\* (DelegateEnds, EndsAfterDelivery). StopWaitsWalk leaves the report to the walk alone, so the
\* stop is refused until the walk reads it, for ever if the walk never does (EndTakesReport). A
\* parent's choice, so the step has no fairness.
StopTakes(d) ==
    /\ up /\ Break # "StopWaitsWalk" /\ d \in Interactive
    /\ status[d] = "running" /\ call[d] = "none" /\ ~Orphaned(d)
    /\ proc[d] \in {"idle", "stalled"} /\ inbox[d] = 0 /\ mpipe[d] = 0 /\ pipe[d] = 0
    /\ d \notin shell /\ ~Stored(d) /\ d \notin held
    /\ ReportReady(d) /\ ReportTurnEnded(d)
    /\ status' = [status EXCEPT ![d] = "finished"] /\ Report(d, ReplyTurn(d))
    /\ proc' = [proc EXCEPT ![d] = "dead"]
    /\ UNCHANGED <<up, restarts, parentVars, resumes, reply, kills, shell, persons, stops, wake,
                   callVars, policyVars>>

\* F-542: another caller's start or resume of the name (a move's resume, a start elsewhere),
\* which Sessions refused. Sessions takes a start of a name only once no process of it may
\* live, so only after the kill. It writes the name's one agent row anew: refused, free, with
\* no session of this row's process. Sessions' step, so whether Delegates runs or not.
NameTaken(d) ==
    /\ d \in Taken /\ status[d] = "running" /\ proc[d] = "dead"
    /\ sess[d] \in {"running", "refused"}
    /\ sess' = [sess EXCEPT ![d] = "taken"]
    /\ UNCHANGED <<others, delegateVars, call, queue, late, marked, pipe, taken, resumed>>

\* F-608: Sessions ends the name's agent row by itself, as an end of the agent that owns it
\* ends what it owns, once no process of it lives. Sessions refuses a resume of an ended row.
\* Sessions' step, so whether Delegates runs or not.
AgentRowEnded(d) ==
    /\ d \in Taken /\ status[d] = "running" /\ proc[d] = "dead"
    /\ sess[d] \in {"running", "refused"}
    /\ sess' = [sess EXCEPT ![d] = "ended"]
    /\ UNCHANGED <<others, delegateVars, call, queue, late, marked, pipe, taken, resumed>>

\* F-542: a running row whose agent row is free with no session of its process: no report can
\* be read and no resume made. Delegates settles it failed on the cue that shows the agent row,
\* or at the next settle, as a refused resume is: its notice, which names the agent row's
\* status and reason, is the report. NoOrphanSettle never settles it. F-608: one whose agent
\* row ended is settled the same way. EndedRuns settles only a taken one, as the code did.
OrphanSettled(d) ==
    /\ up /\ Break # "NoOrphanSettle"
    /\ status[d] = "running" /\ call[d] = "none"
    /\ IF Break = "EndedRuns" THEN sess[d] = "taken" ELSE Orphaned(d)
    /\ status' = [status EXCEPT ![d] = "failed"]
    /\ Report(d, "none")
    /\ UNCHANGED <<up, restarts, parentVars, resumes, proc, reply, kills, shell, persons, stops,
                   wake, callVars, policyVars>>

-----------------------------------------------------------------------------
(* A finished delegate's seat (F-301) *)

baseVars == <<up, restarts, parentVars, delegateVars, stops, wake, callVars, policyVars, dvars>>
\* F-639's quiet rows and ghost: no step before it moves them.
oldVars == <<baseVars, qinbox, unreached>>

\* Delegates' memory goes with a restart: its wait for a seat ask's answer.
\* Under SeatInMemory the seat goes too, and reads held after.
SeatRestart ==
    /\ waitAsk' = [d \in Delegates |-> FALSE]
    /\ seat' = IF Break = "SeatInMemory" THEN [d \in Delegates |-> "held"] ELSE seat
    /\ UNCHANGED <<inbox, mpipe, stored, askedFor, ask, askGrant, startRel, turnHeld, qinbox,
                   unreached>>

\* A row to a finished delegate is stored in Mailbox (a message, Team.tla's), unless its
\* process is gone (F-639: MessageRefused answers it). HeldWhileEnding stores it anyway.
MessageStored(d) ==
    /\ d \in Seats /\ status[d] = "finished" /\ stored[d] < MaxMsgs /\ ~Gone(d)
    /\ inbox' = [inbox EXCEPT ![d] = @ + 1]
    /\ stored' = [stored EXCEPT ![d] = @ + 1]
    /\ unreached' = [unreached EXCEPT ![d] = @ + IF Unreachable(d) THEN 1 ELSE 0]
    /\ UNCHANGED <<baseVars, qinbox, seat, mpipe, askedFor, ask, waitAsk, askGrant, startRel,
                   turnHeld>>

\* F-639: a quiet row (`wake: false`) to a finished delegate is stored while something may
\* carry it: a waking row to it, or a seat held or asked for. To a seat closing or free with
\* no waking row, MessageRefused answers it; QuietHeld stores it anyway.
QuietStored(d) ==
    /\ d \in Seats /\ status[d] = "finished" /\ stored[d] < MaxMsgs /\ ~Unreachable(d)
    /\ ~Free(d) \/ Break = "QuietHeld"
    /\ qinbox' = [qinbox EXCEPT ![d] = @ + 1]
    /\ stored' = [stored EXCEPT ![d] = @ + 1]
    /\ unreached' = [unreached EXCEPT ![d] = @ + IF Free(d) THEN 1 ELSE 0]
    /\ UNCHANGED <<baseVars, seat, inbox, mpipe, askedFor, ask, waitAsk, askGrant, startRel,
                   turnHeld>>

\* Mailbox marks it and writes it into an ended turn of the live process, in
\* one step of its own that reads the seat: only while the seat is held.
MessageMarked(d) ==
    /\ inbox[d] > 0 /\ proc[d] = "idle" /\ mpipe[d] = 0 /\ pipe[d] = 0
    /\ status[d] = "finished" /\ Gated(d)
    /\ inbox' = [inbox EXCEPT ![d] = @ - 1]
    /\ mpipe' = [mpipe EXCEPT ![d] = 1]
    /\ UNCHANGED <<oldVars, seat, stored, askedFor, ask, waitAsk, askGrant, startRel, turnHeld>>

\* The delegate takes it: a turn starts, and ends.
MessageTaken(d) ==
    /\ proc[d] = "idle" /\ mpipe[d] > 0
    /\ mpipe' = [mpipe EXCEPT ![d] = @ - 1]
    /\ proc' = [proc EXCEPT ![d] = "msg"]
    /\ UNCHANGED <<up, restarts, parentVars, status, held, resumes, reply, kills, shell, persons,
                   rsrc, stops, wake, callVars, policyVars, dvars, seat, inbox, stored, askedFor,
                   ask, waitAsk, askGrant, startRel, turnHeld, qinbox, unreached>>

MessageTurnEnds(d) ==
    /\ proc[d] = "msg"
    /\ proc' = [proc EXCEPT ![d] = "idle"]
    /\ UNCHANGED <<up, restarts, parentVars, status, held, resumes, reply, kills, shell, persons,
                   rsrc, stops, wake, callVars, policyVars, dvars, seatVars>>

\* Delegates closes the gate first: closing, durable, which Mailbox reads as
\* not held and the Scheduler's owner as live. Under NoClosing the check is
\* made with the gate open (checked) and the write after trusts it.
SeatCloses(d) ==
    /\ up /\ d \in Seats /\ seat[d] = "held" /\ Quiet(d)
    /\ seat' = [seat EXCEPT ![d] = IF Break = "NoClosing" THEN "checked" ELSE "closing"]
    /\ UNCHANGED <<oldVars, inbox, mpipe, stored, askedFor, ask, waitAsk, askGrant, startRel,
                   turnHeld>>

\* ... then reads again: still idle with nothing due, free; else held, and
\* the rows go in.
SeatFrees(d) ==
    /\ up /\ seat[d] \in {"closing", "checked"}
    /\ seat' = [seat EXCEPT ![d] = IF Quiet(d) \/ Break = "NoClosing" THEN "free" ELSE "held"]
    /\ UNCHANGED <<oldVars, inbox, mpipe, stored, askedFor, ask, waitAsk, askGrant, startRel,
                   turnHeld>>

\* A row waits for a free seat, stored after the last ask: Delegates writes
\* asking, then asks the Scheduler under this ask's id. AskWhileFree asks
\* with the row still free.
SeatAsked(d) ==
    /\ up /\ seat[d] = "free" /\ status[d] = "finished" /\ inbox[d] > 0
    /\ stored[d] > askedFor[d] /\ ~waitAsk[d]
    /\ seat' = [seat EXCEPT ![d] = IF Break = "AskWhileFree" THEN "free" ELSE "asking"]
    /\ askedFor' = [askedFor EXCEPT ![d] = stored[d]]
    /\ ask' = [ask EXCEPT ![d] = "queued"]
    /\ waitAsk' = [waitAsk EXCEPT ![d] = TRUE]
    /\ askGrant' = [askGrant EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<oldVars, inbox, mpipe, stored, startRel, turnHeld>>

\* After a restart, a row still asking asks again under the same id: the
\* lease is looked up first, so a grant written before answers at once; a
\* request still queued is the same one, its answer now to this process.
SeatAskedAgain(d) ==
    /\ up /\ seat[d] = "asking" /\ ~waitAsk[d] /\ ask[d] \in {"none", "queued"}
    /\ IF askGrant[d]
         THEN seat' = [seat EXCEPT ![d] = "held"] /\ UNCHANGED <<ask, waitAsk>>
         ELSE /\ ask' = [ask EXCEPT ![d] = "queued"]
              /\ waitAsk' = [waitAsk EXCEPT ![d] = TRUE]
              /\ UNCHANGED seat
    /\ UNCHANGED <<oldVars, inbox, mpipe, stored, askedFor, askGrant, startRel, turnHeld>>

\* The Scheduler's one more answer: granted, its row written first, or
\* refused (its deadline, a full queue, the allowance), holding nothing.
\* The message to Delegates is in flight after (ask "granted", "refused").
SeatGranted(d) ==
    /\ ask[d] = "queued"
    /\ ask' = [ask EXCEPT ![d] = "granted"]
    /\ askGrant' = [askGrant EXCEPT ![d] = TRUE]
    /\ turnHeld' = [turnHeld EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<oldVars, seat, inbox, mpipe, stored, askedFor, waitAsk, startRel>>

SeatRefused(d) ==
    /\ ask[d] = "queued"
    /\ ask' = [ask EXCEPT ![d] = "refused"]
    /\ UNCHANGED <<oldVars, seat, inbox, mpipe, stored, askedFor, waitAsk, askGrant, startRel,
                   turnHeld>>

\* Delegates takes the answer while it waits for it: granted, held, and the
\* rows go in; refused, free again, and the rows wait for one stored after
\* this ask (RefusedOpens leaves the gate open). With no wait in memory (a
\* restart) the answer reaches no one, and the row stays asking.
SeatTold(d) ==
    /\ ask[d] \in {"granted", "refused"}
    /\ ask' = [ask EXCEPT ![d] = "none"]
    /\ IF waitAsk[d] /\ up /\ status[d] = "finished"
         THEN /\ seat' = [seat EXCEPT ![d] = IF ask[d] = "granted" \/ Break = "RefusedOpens"
                                             THEN "held" ELSE "free"]
              /\ waitAsk' = [waitAsk EXCEPT ![d] = FALSE]
         ELSE /\ waitAsk' = [waitAsk EXCEPT ![d] = IF up THEN FALSE ELSE @]
              /\ UNCHANGED seat
    /\ UNCHANGED <<oldVars, inbox, mpipe, stored, askedFor, askGrant, startRel, turnHeld>>

\* The Scheduler asks the row's owner about each lease it holds, and
\* releases every one whose work ended, each once (Schedule.tla).
Release(d) ==
    /\ d \in Seats /\ Held(d) > 0 /\ WorkEnded(d)
    /\ startRel' = [startRel EXCEPT ![d] = StartHeld(d) \/ @]
    /\ turnHeld' = [turnHeld EXCEPT ![d] = 0]
    /\ UNCHANGED <<oldVars, seat, inbox, mpipe, stored, askedFor, ask, waitAsk, askGrant>>

\* F-608: the Scheduler releases a history row's lease once its owner says its work ended: a
\* row no longer its name's latest has ended unless it is still running.
ReleaseHistory(d) ==
    /\ hist[d] > histRun[d]
    /\ hist' = [hist EXCEPT ![d] = @ - 1]
    /\ UNCHANGED <<notHist, histRun, repair>>

\* F-608: Delegates' first settle after its start writes every history row still running
\* stopped, as a start again now does, and logs each. NoRepair leaves them running.
RowsRepaired ==
    /\ up /\ repair /\ Break # "NoRepair"
    /\ repair' = FALSE
    /\ histRun' = [d \in Delegates |-> 0]
    /\ UNCHANGED <<notHist, hist>>

Seat(d) ==
    \/ MessageStored(d) \/ QuietStored(d)
    \/ MessageMarked(d) \/ MessageTaken(d) \/ MessageTurnEnds(d)
    \/ SeatCloses(d) \/ SeatFrees(d) \/ SeatAsked(d) \/ SeatAskedAgain(d)
    \/ SeatGranted(d) \/ SeatRefused(d) \/ SeatTold(d) \/ Release(d)

-----------------------------------------------------------------------------
(* Mailbox: the report into the parent (Delivery.tla) *)

Mailbox(A) ==
    A /\ UNCHANGED <<up, restarts, parentVars, delegateVars, stops, wake, callVars, policyVars>>

\* Claude Code takes the report: a turn of the parent starts with it.
Takes(d) ==
    /\ D!Take(d) /\ turn' = TRUE
    /\ UNCHANGED <<up, restarts, parentRuns, parentStops, parentTurned, delegateVars, stops, wake,
                   callVars, policyVars>>

\* In a turn, the agent calls run_delegate on a delegate it started, whose
\* report is not yet in flight.
CallWaits(d) ==
    /\ parentRuns /\ turn /\ status[d] \notin {"none", "refused"}
    /\ row[d].st \in {"none", "due"}
    /\ Mailbox(D!CallWaits(d))

\* One report's steps after its mark and hand-on, but the take (see
\* Delivery.tla).
RowSteps(d) ==
    Mailbox(\/ D!Refused(d) \/ D!Unknown(d) \/ D!SettleSeen(d, D!InTx(d))
               \/ D!Deadline(d) \/ D!Written(d) \/ D!Told(d) \/ D!CallerSeen(d)
               \/ D!SettleCut(d))

Mailboxes(d) ==
    \/ \E t \in {"waiter", "typed", "call"} : Mailbox(D!Mark(d, t))
    \/ Mailbox(D!Handed(d))
    \/ Takes(d) \/ RowSteps(d)
    \/ CallWaits(d) \/ Mailbox(D!CallerEnds(d))

-----------------------------------------------------------------------------
Framework(d) ==
    \/ CallAnswered(d) \/ CallGivesUp(d) \/ Settled(d) \/ InputWritten(d)
    \/ StopHandled(d) \/ TranscriptRead(d) \/ HeldStored(d) \/ KillSeen(d) \/ OrphanSettled(d)
    \/ LooksTooSoon(d)
    \/ OpenBound(d) \/ LastStands(d)
    \/ DelegateEnds(d) \/ EndStops(d) \/ BoundPasses(d) \/ IdleTold(d)
    \/ \E n \in 1..MaxWakes : TurnTold(d, n)
    \/ StartTold(d) \/ StartCleared(d)

Steps ==
    \/ FrameworkStarts \/ RestartParent
    \/ PromptSent \/ TurnEnds \/ ParentStops \/ ParentRuns
    \/ Mailbox(D!Connects(Parent))
    \/ \E d \in Delegates : StartAsked(d) \/ Called(d) \/ CallerLate(d)
                            \/ LeaseAnswered(d)
                            \/ SessionsDecides(d) \/ Confirmed(d)
                            \/ InputTaken(d) \/ PersonTypes(d) \/ DelegateFinishes(d)
                            \/ TurnEndsBare(d) \/ DelegateKilled(d) \/ BackgroundEnds(d)
                            \/ RestartAgent(d) \/ OrphanEnded(d)
                            \/ OwnWakes(d) \/ OwnTurnEnds(d)
                            \/ StopUnreported(d) \/ StopTakes(d)
                            \/ NameTaken(d) \/ AgentRowEnded(d)
                            \/ Framework(d)
                            \/ Mailboxes(d)

-----------------------------------------------------------------------------
(* A finished delegate's own end (F-437) *)

\* Delegates' wake at the app's bound, from when it first read the delegate quiet: kept in
\* memory, so a restart starts it again.
BoundPasses437(d) ==
    /\ up /\ EndQuiet(d) /\ ~bound[d]
    /\ bound' = [bound EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<oldVars, seatVars, cut, unrep, copy, endRead, answered, silent>>

\* F-556: past the bound, the own end's task reads Mailbox and finds no row open to d. Its stop
\* comes in a later step (DelegateEnds), so a row may be stored in between. The task is not
\* Delegates' memory: it runs on through a restart, as Sessions' calls do.
EndRead(d) ==
    /\ up /\ Break # "NoSelfEnd" /\ EndQuiet(d) /\ bound[d] /\ ~endRead[d]
    /\ endRead' = [endRead EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<oldVars, seatVars, bound, cut, unrep, copy, answered, silent>>

\* F-556: Mailbox writes the rows to an ended delegate ended, and first answers each to its
\* sender as not delivered, with the reason, under a key of the row's own. EndedSilent tells
\* no one. F-639: so too once its process is gone (Gone), quiet rows with the rest.
RowsEnded(d) ==
    /\ up /\ Gone(d) /\ inbox[d] + qinbox[d] > 0
    /\ inbox' = [inbox EXCEPT ![d] = 0]
    /\ qinbox' = [qinbox EXCEPT ![d] = 0]
    /\ IF Break = "EndedSilent"
         THEN silent' = [silent EXCEPT ![d] = @ + inbox[d] + qinbox[d]] /\ UNCHANGED answered
         ELSE answered' = [answered EXCEPT ![d] = @ + inbox[d] + qinbox[d]] /\ UNCHANGED silent
    /\ UNCHANGED <<baseVars, unreached, seat, mpipe, stored, askedFor, ask, waitAsk, askGrant,
                   startRel, turnHeld>>

\* F-556: a row sent to a delegate that ended is refused at send, its answer, and not stored.
\* F-639: so too one to a delegate whose process is gone, and a quiet one to a free seat with
\* nothing to carry it (a quiet send); each answer names the delegate's status and report.
MessageRefused(d) ==
    /\ d \in Seats /\ stored[d] < MaxMsgs
    /\ \/ Gone(d)
       \/ status[d] = "finished" /\ Free(d) /\ Break # "QuietHeld"
    /\ stored' = [stored EXCEPT ![d] = @ + 1]
    /\ answered' = [answered EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<oldVars, seat, inbox, mpipe, askedFor, ask, waitAsk, askGrant, startRel,
                   turnHeld, silent>>

Strand(d) == RowsEnded(d) \/ MessageRefused(d)

\* Every other step: the bound holds only while the delegate stays quiet, so a turn or a row
\* to it starts it again; the ghost notes an end that cut a turn or a row written into a live
\* process. The own end's read holds until a turn starts, a row is written in, or it ends.
EndsKept ==
    /\ bound' = [d \in Delegates |-> bound[d] /\ EndQuiet(d)']
    /\ endRead' = [d \in Delegates |-> endRead[d] /\ status'[d] = "finished" /\ Idles(d)']
    /\ cut' = cut \cup {d \in Delegates :
                          /\ status'[d] = "ended" /\ status[d] = "finished"
                          /\ proc[d] \notin {"none", "dead"}
                          /\ ~Idles(d)}
    /\ unrep' = unrep \cup {d \in Delegates : status'[d] = "ended" /\ status[d] = "running"}
    \* StaleWalk, StaleIdle: a row a settle under way read running keeps that copy until its step.
    /\ copy' = IF Break \in {"StaleWalk", "StaleIdle"}
                THEN {d \in Delegates : status'[d] = "ended" /\ (d \in copy \/ status[d] = "running")}
                ELSE {}

\* F-593: the settle at once, which keeps the seat's state as a step before F-301 does.
C(A) == A /\ UNCHANGED seatVars /\ EndsKept /\ TurnKept /\ UNCHANGED <<answered, silent>>
        /\ UNCHANGED histVars

\* F-943, F-960: a step of a run or a held wait, of its notice, or of a settle's look for them.
R(A) == A /\ UNCHANGED <<up, restarts, parentVars, delegateVars, stops, wake, callVars, policyVars,
                          dvars, seatVars, endVars, cutVars, histVars>>

\* The steps before F-301 leave the seat's state as it is; a restart of the
\* framework takes Delegates' memory of it too.
Next ==
    \/ FrameworkDies /\ SeatRestart /\ bound' = [d \in Delegates |-> FALSE]
       /\ UNCHANGED <<cut, unrep, chainVars, endRead, answered, silent>>
       \* The settle under way ends with the process, and its copy of the rows.
       /\ copy' = {}
       \* A repair that finds no history row running writes nothing: it is no step.
       /\ repair' = (\E d \in Delegates : histRun[d] > 0) /\ UNCHANGED <<hist, histRun>>
    \/ Steps /\ UNCHANGED seatVars /\ EndsKept /\ TurnKept /\ UNCHANGED <<answered, silent>>
       /\ StartIdKept /\ UNCHANGED histVars
    \/ \E d \in Delegates : C(CutSettled(d))
    \/ \E d \in Delegates : Seat(d) /\ EndsKept /\ TurnKept /\ UNCHANGED <<answered, silent>>
                            /\ UNCHANGED <<cutVars, histVars>>
    \/ \E d \in Delegates : BoundPasses437(d)
                            /\ UNCHANGED <<chainVars, cutVars, histVars>>
    \/ \E d \in Delegates : EndRead(d) /\ UNCHANGED <<chainVars, cutVars, histVars>>
    \/ \E d \in Delegates : Strand(d) /\ EndsKept /\ TurnKept /\ UNCHANGED <<cutVars, histVars>>
    \/ \E d \in Delegates : StartAgain(d) /\ UNCHANGED seatVars /\ EndsKept /\ TurnKept
                            /\ UNCHANGED <<answered, silent>> /\ StartIdKept
    \/ \E d \in Delegates : ReleaseHistory(d)
    \/ RowsRepaired
    \* F-943: a run's end, and its notice into a turn that runs.
    \/ \E d \in Delegates : R(RunEnds(d) \/ WaitEnds(d) \/ EndStored(d) \/ EndRests(d)
                              \/ RunJoins(d) \/ Looks(d))
    \/ \E d \in Delegates : RowMarked(d)

\* Sessions decides a call it took, and a delegate reads its stdin. A call
\* that waits is taken or reaches its deadline. The agent's call and the
\* handler's end need not happen. K is a step from before F-301, which leaves
\* the seat's state as it is; E is a seat's step. Each keeps F-437's bound as
\* Next does.
K(A) == A /\ UNCHANGED seatVars /\ EndsKept /\ TurnKept /\ UNCHANGED <<answered, silent>>
        /\ StartIdKept /\ UNCHANGED histVars
E(A) == A /\ EndsKept /\ TurnKept /\ UNCHANGED <<answered, silent, cutVars, histVars>>

Fairness ==
    /\ WF_vars(K(FrameworkStarts)) /\ WF_vars(K(ParentRuns)) /\ WF_vars(K(TurnEnds))
    /\ SF_vars(K(Mailbox(D!Connects(Parent))))
    /\ \A d \in Delegates :
         /\ WF_vars(K(Called(d))) /\ WF_vars(K(SessionsDecides(d))) /\ WF_vars(K(Confirmed(d)))
         /\ WF_vars(K(OrphanEnded(d)))
         /\ WF_vars(K(CallAnswered(d)))
         /\ WF_vars(K(Settled(d))) /\ WF_vars(K(InputWritten(d))) /\ WF_vars(K(InputTaken(d)))
         /\ WF_vars(C(CutSettled(d)))
         /\ WF_vars(K(StopHandled(d))) /\ WF_vars(K(TranscriptRead(d)))
         /\ WF_vars(K(OpenBound(d))) /\ WF_vars(K(LastStands(d)))
         /\ WF_vars(R(RunEnds(d))) /\ WF_vars(R(EndStored(d))) /\ WF_vars(R(Looks(d)))
         /\ WF_vars(RowMarked(d))
         /\ WF_vars(K(HeldStored(d)))
         /\ WF_vars(K(KillSeen(d))) /\ WF_vars(K(DelegateEnds(d))) /\ WF_vars(K(EndStops(d)))
         /\ WF_vars(K(OrphanSettled(d)))
         /\ WF_vars(K(BoundPasses(d))) /\ WF_vars(K(IdleTold(d)))
         /\ \A n \in 1..MaxWakes : WF_vars(K(TurnTold(d, n)))
         /\ WF_vars(K(LeaseAnswered(d))) /\ WF_vars(K(StartTold(d)))
         /\ WF_vars(K(StartCleared(d)))
         /\ SF_vars(K(\E t \in {"waiter", "typed", "call"} : Mailbox(D!Mark(d, t))))
         /\ SF_vars(K(Mailbox(D!Handed(d)))) /\ SF_vars(K(Takes(d)))
         /\ SF_vars(K(RowSteps(d)))
         \* F-301: the seat's steps, Mailbox's marks and the Scheduler's answer and release.
         /\ WF_vars(E(SeatCloses(d))) /\ WF_vars(E(SeatFrees(d))) /\ WF_vars(E(SeatAsked(d)))
         /\ WF_vars(E(SeatAskedAgain(d))) /\ WF_vars(E(SeatGranted(d) \/ SeatRefused(d)))
         /\ WF_vars(E(SeatTold(d))) /\ WF_vars(E(Release(d)))
         /\ WF_vars(E(MessageMarked(d))) /\ WF_vars(E(MessageTaken(d)))
         /\ WF_vars(E(MessageTurnEnds(d)))
         \* F-437: Delegates' wake at the bound.
         /\ WF_vars(BoundPasses437(d) /\ UNCHANGED <<chainVars, cutVars, histVars>>)
         \* F-556: the own end's read, and Mailbox's pass over an ended delegate's rows.
         /\ WF_vars(EndRead(d) /\ UNCHANGED <<chainVars, cutVars, histVars>>)
         /\ WF_vars(RowsEnded(d) /\ EndsKept /\ TurnKept /\ UNCHANGED <<cutVars, histVars>>)
         \* F-608: the Scheduler's release of a history row's lease.
         /\ WF_vars(ReleaseHistory(d))
    /\ WF_vars(RowsRepaired)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ up \in BOOLEAN /\ parentRuns \in BOOLEAN /\ turn \in BOOLEAN /\ parentTurned \in BOOLEAN
    /\ status \in [Delegates -> {"none", "refused", "starting", "running", "resuming",
                                 "finished", "failed", "ended"}]
    /\ held \subseteq Delegates
    /\ shell \subseteq Delegates /\ fwrun \in [Delegates -> {"no", "open", "wait", "untold",
                                                                   "ended", "rests", "gone"}]
    /\ look \in [Delegates -> {"no", "rows", "parts"}] /\ unmarked \subseteq Runs
    /\ \A d \in Delegates \ Runs : fwrun[d] = "no"
    /\ proc \in [Delegates -> {"none", "waiting", "working", "person", "idle", "stalled", "own",
                               "msg", "dead"}]
    /\ seat \in [Delegates -> {"held", "closing", "checked", "free", "asking"}]
    /\ \A d \in Delegates \ Seats : seat[d] = "held" /\ inbox[d] = 0 /\ Held(d) <= 1
    /\ inbox \in [Delegates -> Nat] /\ mpipe \in [Delegates -> 0..1]
    /\ stored \in [Delegates -> 0..MaxMsgs] /\ askedFor \in [Delegates -> 0..MaxMsgs]
    /\ ask \in [Delegates -> {"none", "queued", "granted", "refused"}]
    /\ waitAsk \in [Delegates -> BOOLEAN] /\ askGrant \in [Delegates -> BOOLEAN]
    /\ startRel \in [Delegates -> BOOLEAN] /\ turnHeld \in [Delegates -> Nat]
    /\ reply \in [Delegates -> {"none", "brief", "person", "own"}]
    /\ rsrc \in [Delegates -> {"none", "brief", "person", "own", "open", "bound", "last",
                               "bare", "stands"}]
    /\ reportTurn \in [Delegates -> {"none", "brief", "own", "person"}] /\ absorbed \subseteq Delegates
    /\ call \in [Delegates -> {"none", "start", "resume", "lease"}]
    /\ sched \in [Delegates -> {"none", "queued"}] /\ owed \in [Delegates -> BOOLEAN]
    /\ atOnce \in [Delegates -> BOOLEAN] /\ startTold \in [Delegates -> Nat]
    /\ queue \in [Delegates -> {"none", "start", "resume"}]
    /\ late \in [Delegates -> BOOLEAN]
    /\ \A d \in Delegates : queue[d] # "none" => sess[d] = "none"
    /\ sess \in [Delegates -> {"none", "start", "resume", "held", "running", "refused", "orphan",
                               "taken", "ended"}]
    /\ stops \subseteq Delegates /\ wake \subseteq Delegates
    /\ idles \in [Delegates -> Nat] /\ overdue \in [Delegates -> BOOLEAN]
    /\ told \in [Delegates -> Nat] /\ againStarts \in Nat
    /\ keys \subseteq (Delegates \X Nat) \cup ({"turn"} \X Delegates \X Nat)
                      \cup ({"start"} \X Delegates)
    /\ woken \in [Delegates -> Nat] /\ ownDone \subseteq Turns /\ ownTold \in [Turns -> Nat]
    /\ turn => parentRuns
    /\ bound \in [Delegates -> BOOLEAN] /\ cut \subseteq Delegates /\ unrep \subseteq Delegates
    /\ copy \subseteq Delegates
    /\ endRead \in [Delegates -> BOOLEAN]
    /\ answered \in [Delegates -> Nat] /\ silent \in [Delegates -> Nat]
    /\ qinbox \in [Delegates -> Nat] /\ unreached \in [Delegates -> Nat]
    /\ prior \in [Delegates -> BOOLEAN] /\ early \in [Delegates -> BOOLEAN]
    /\ hist \in [Delegates -> Nat] /\ histRun \in [Delegates -> Nat] /\ repair \in BOOLEAN
    /\ \A d \in Delegates : histRun[d] <= hist[d]
    /\ D!TypeOK

\* Delivery's, on the reports: each in the parent's transcript once (but a
\* call's write that may have reached it), only into an ended turn, and
\* delivered only on its evidence.
DeliveredAtMostOnce == D!AtMostOnce
OnlyIntoEndedTurn == D!OnlyIntoEndedTurn
DeliveredWasTaken == D!DeliveredWasTaken

\* A delegate ends only after its report is delivered.
EndsAfterDelivery ==
    \A d \in Delegates : status[d] = "ended" => row[d].st = "delivered" \/ d \in unrep

\* A finished or failed delegate's report is never dropped, by a restart
\* or otherwise.
ReportKept ==
    \A d \in Delegates : status[d] \in {"finished", "failed", "ended"} => Stored(d) \/ d \in held
                                                                           \/ d \in unrep

\* F-454: a parent's stop of a delegate with no report never drops a report: no turn of it
\* had ended with a reply the framework could still read, and none is stored after.
NoReportLost == \A d \in unrep : reply[d] = "none" /\ ~Stored(d)

\* F-641: a parent's end of an idle interactive delegate whose report is ready, its turn ended
\* and its session file idle, goes at once, whether the walk has read the report or not: the
\* end takes it. Never refused until a walk that may never come.
ReportUnread(d) ==
    /\ up /\ d \in Interactive /\ status[d] = "running" /\ call[d] = "none" /\ ~Orphaned(d)
    /\ proc[d] \in {"idle", "stalled"} /\ inbox[d] = 0 /\ mpipe[d] = 0 /\ pipe[d] = 0
    /\ d \notin shell /\ ~Stored(d) /\ d \notin held
    /\ ReportReady(d) /\ ReportTurnEnded(d)
EndTakesReport == \A d \in Delegates : ReportUnread(d) => ENABLED StopTakes(d)

\* F-622: an ended delegate stays ended: no resume, start or settle takes a delegate whose
\* end its parent was answered ok, reported or unreported.
EndedStays == [][\A d \in Delegates : status[d] = "ended" => status'[d] = "ended"]_vars

\* A killed delegate is resumed at most once, and a second kill is reported,
\* not retried. A row failed with no resume is one whose agent row was taken (F-542).
ResumedAtMostOnce == \A d \in Delegates : resumes[d] <= 1 /\ resumed[d] <= 1
SecondKillNotRetried ==
    \A d \in Delegates : status[d] = "failed" => (resumes[d] = 1 \/ Orphaned(d))
                                                 /\ proc[d] = "dead"

CapHeld == Cardinality(Working) <= Cap

\* An interactive delegate's report is the reply to its brief: never a later turn a person
\* started in it, but the one its brief's work ended in (F-943).
ReportAnswersTheBrief ==
    \A d \in Delegates : rsrc[d] = "person" => reportTurn[d] = "person"

\* No process runs for a delegate whose start was refused: a held process
\* always has a row that reports it.
RefusedHoldsNothing ==
    \A d \in Delegates : status[d] = "refused" => proc[d] \in {"none", "dead"}

\* F-593: a start that may have reached Sessions is never settled before its
\* deadline. One settled at once has no request in Sessions' mailbox and no
\* Sessions row, and a refused row is never called again.
CutNeverReached == \A d \in Delegates : early[d] => queue[d] = "none" /\ sess[d] = "none"

\* The owner's promise the Scheduler's release rests on (Schedule.tla's
\* `work`, Boxes.tla's SeatsHold): work it says ended has no process. A
\* finished delegate's process lives until it ends, so StatusEndsWork fails.
\* F-301: one whose seat is free has a process that idles, or runs a turn
\* nothing the framework wrote started (its own, a person's).
WorkEndedIsFree ==
    \A d \in Delegates :
        WorkEnded(d) => \/ proc[d] \in {"none", "dead"}
                        \/ seat[d] = "free" /\ proc[d] \in {"idle", "own", "person"}

\* F-301: a turn a row to a finished delegate started runs only under a lease
\* granted for it, which the owner says is live, so none is released under it.
\* A stop ends its process, and what was written into it with it.
NoTurnWithoutGrant ==
    \A d \in Seats : status[d] = "finished" /\ (proc[d] = "msg" \/ mpipe[d] > 0)
                       => Held(d) >= 1 /\ ~WorkEnded(d)

\* A seat free is released: no lease of the row's stays held.
FreeIsReleased == \A d \in Seats : seat[d] = "free" ~> (Held(d) = 0 \/ seat[d] # "free")

\* A finished delegate, its report delivered and nothing due to it, frees its
\* seat while that lasts, whatever restarts come.
FreesOnceIdle ==
    \A d \in Seats : (Quiet(d) /\ seat[d] = "held") ~> (seat[d] = "free" \/ ~Quiet(d))

\* A row stored to it while its seat is free goes in, or waits only after an
\* ask for it was refused, or the delegate ends.
RowGoes ==
    \A d \in Seats : inbox[d] > 0 ~> (\/ inbox[d] = 0 \/ status[d] = "ended"
                                      \/ seat[d] = "free" /\ askedFor[d] = stored[d])

\* Each process takes one turn's message: the brief, or a resumed one's.
OneMessagePerProcess == \A d \in Delegates : taken[d] <= resumed[d] + 1

\* Every finished delegate's report, and a second kill's report too, reaches
\* the parent's transcript: as a call's answer or by the waiter or the typed
\* write. The exceptions: a call's write to a client that gave up by
\* its own limit, under ClientLeaves, and a delegate its parent's stop ended unreported,
\* which has none to send: its replies were all progress (F-622).
ReportArrives ==
    \A d \in Delegates : (reply[d] # "none" \/ status[d] = "failed")
                           ~> (D!InTx(d) \/ <<d, "left">> \in lost \/ d \in unrep)

\* With the cap (no ClientLeaves), there is no other exception.
ReportArrivesUnderCap ==
    \A d \in Delegates : (reply[d] # "none" \/ status[d] = "failed") ~> (D!InTx(d) \/ d \in unrep)

\* A delegate whose report is delivered ends by itself, with no stop (F-437), unless something
\* is due to it or a turn runs: a row to it (which goes in first or, refused a seat, waits for
\* the next one), or a turn of a message's, its own or a person's, which no step here need end.
\* Once that passes it must end again.
FinishedEnds ==
    \A d \in Delegates :
        row[d].st = "delivered" ~> \/ status[d] = "ended"
                                   \/ inbox[d] > 0 \/ mpipe[d] > 0
                                   \/ proc[d] \in {"own", "person", "msg"}

\* F-437: the stop's own guard, which a delegate's own end keeps: no finished delegate is ended
\* while its live process has a turn running or a row written in. A row only stored at the
\* end is NeverJustEnded's (F-556).
EndsWithNothingDue == cut = {}

\* F-556: every row to a delegate goes in, waits, or is answered to its sender as not
\* delivered, with the reason: never written ended with no answer ...
NeverJustEnded == \A d \in Delegates : silent[d] = 0

\* ... and a row to a delegate that ended does not wait: it is written ended and answered.
\* F-639: so too a row to one whose process is gone, quiet or not.
EndedRowsAnswered ==
    \A d \in Delegates : (Unreachable(d) /\ inbox[d] + qinbox[d] > 0) ~> inbox[d] + qinbox[d] = 0

\* F-639: no row is stored to a delegate that nothing will take it into: one whose process is
\* gone, or a quiet one to a free seat with no waking row. Its sender is answered at send, with
\* the delegate's status and its report's state, so it starts it again or sends a waking row.
NeverUnreached == \A d \in Delegates : unreached[d] = 0

\* F-542: a running row whose agent row another start took, free with no session of its
\* process, settles, and its lease's owner then says its work ended, so its seat frees.
OrphanSettles ==
    \A d \in Delegates : (status[d] = "running" /\ Orphaned(d))
                           ~> (status[d] # "running" /\ WorkEnded(d))

\* F-608: a start again never leaves the row it made history running; only a row an earlier
\* build left so is, until Delegates' first settle ...
ReplacedStops == \A d \in Delegates : histRun[d] <= IF d \in Leaked THEN 1 ELSE 0

\* ... and every history row's lease is released, so its seat frees.
HistorySeatsFree == \A d \in Delegates : hist[d] > 0 ~> hist[d] = 0

\* F-620: a started row whose report is ready is settled with no wake but its own: its Stop
\* event's, its answer's, Delegates' start, or a restart's read. No row waits for an
\* unrelated cue, and no stutter holds it while its report is ready.
ReportPending(d) ==
    status[d] = "running" /\ ReportReady(d) /\ ReportTurnEnded(d) /\ ~Orphaned(d)
StartedSettles == \A d \in Delegates : ReportPending(d) ~> status[d] # "running"

\* Every start and resume settles.
CallSettles ==
    \A d \in Delegates : status[d] \in {"starting", "resuming"}
                           ~> status[d] \notin {"starting", "resuming"}

\* A delegate idle with no report is told to its parent at most once per
\* idle state, whatever restarts come.
IdleToldOnce == \A d \in Delegates : told[d] <= 1

\* ... and always once the bound passes while the state lasts: it is told,
\* or the state ends (a turn starts, a report, or the delegate ends).
IdleNoticed == \A d \in Delegates : Idle(d) ~> (told[d] >= 1 \/ ~Idle(d))

\* F-627: an idle notice is told only of a running delegate, never of one its parent's stop
\* ended between two rows of the idle pass.
IdleToldRunning == [][\A d \in Delegates : told'[d] > told[d] => status[d] = "running"]_vars

\* F-627: a turn the waiter's text began never closes the brief's chain, so its reply is
\* never the report, unless the chain's work ended in it (F-943) ...
MessageReplyNotReport ==
    [][\A d \in Delegates : reportTurn[d] = "none" /\ reportTurn'[d] = "person"
                               => d \in absorbed]_vars

\* ... and then it always does, when it leaves no work open itself.
AbsorbedReports ==
    [][\A d \in Delegates :
          (d \in absorbed /\ proc[d] = "person" /\ proc'[d] = "idle" /\ Closes(d, shell'))
             => reportTurn'[d] = "person"]_vars

\* F-943: no turn closes the chain with a command, a subagent or a run open, or with a run's
\* end untold ...
ClosedWithNothingOpen ==
    [][\A d \in Delegates : reportTurn'[d] # reportTurn[d]
                               => d \notin shell' /\ fwrun'[d] \in Over]_vars

\* F-960: a last reply stands as the report only with nothing left to come ...
StandsWithNothingDue ==
    [][\A d \in Delegates : rsrc[d] # "stands" /\ rsrc'[d] = "stands"
                               => d \notin shell /\ fwrun[d] \in Over]_vars

\* ... and only between turns: an end that went into a turn is told by that turn's reply ...
StandsAfterTurns ==
    [][\A d \in Delegates : rsrc[d] # "stands" /\ rsrc'[d] = "stands" => proc[d] = "idle"]_vars

\* ... a notice says work is open only when some is ...
BoundTrue ==
    [][\A d \in Delegates : rsrc[d] # "bound" /\ rsrc'[d] = "bound" => OpenNow(d)]_vars

\* ... and holds the last reply.
BoundHoldsReply == \A d \in Delegates : rsrc[d] # "bare"

\* F-627: an own turn that ends with no work open closes it, a row queued into it or not.
OwnTurnReports ==
    [][\A d \in Delegates : proc[d] = "own" /\ proc'[d] = "idle" /\ Closes(d, shell')
                               => reportTurn'[d] = "own"]_vars

\* A delegate's own turn is told to its parent at most once, whatever
\* restarts come (F-155) ...
TurnToldOnce == \A t \in Turns : ownTold[t] <= 1

\* ... never as its report, unless it closed the report's chain (F-543) ...
TurnNotReport == \A d \in Delegates : rsrc[d] = "own" => reportTurn[d] = "own"

\* ... and always: every own turn that ended is told, but a progress turn of a delegate its
\* parent's stop ended unreported first, which the stop does not wait for (F-622).
TurnNoticed == \A t \in Turns : t \in ownDone ~> (ownTold[t] >= 1 \/ t[1] \in unrep)

\* F-543: a report is never the reply of a turn that ended with background
\* work open ...
NoReportFromOpenTurn == \A d \in Delegates : rsrc[d] # "open"

\* ... it is the reply of the first turn of its chain that ended with none
\* open, never a later one's ...
ReportFromFirstClosedTurn ==
    \A d \in Delegates : rsrc[d] \in {"brief", "own", "person"} => rsrc[d] = reportTurn[d]

\* ... and once that turn has ended, its reply is taken as the report.
FirstClosedReported ==
    \A d \in Delegates : (status[d] = "running" /\ reportTurn[d] # "none") ~> rsrc[d] = reportTurn[d]

\* A start answered queued at once has its outcome told to its parent at most
\* once, whatever restarts come (F-170) ...
StartToldOnce == \A d \in Delegates : startTold[d] <= 1

\* ... and always: its row leaves starting, and the outcome is told.
StartNoticed == \A d \in Delegates : atOnce[d] ~> startTold[d] >= 1

=============================================================================
