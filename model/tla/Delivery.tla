------------------------------ MODULE Delivery ------------------------------
(***************************************************************************)
(* Mailbox's one mark and settle. Everything the framework hands an agent  *)
(* is one row: a message, a delegate's reply or the framework's notice in  *)
(* its place, a resumed process's word to go on, and the report, which is *)
(* the reply to the brief. Mailbox picks the oldest due row per addressee, *)
(* in order per sender and addressee, a row made due again going first,    *)
(* one row in flight per addressee. It marks the row sending, with its     *)
(* transport and the process it is for, then hands it on. A refusal undoes *)
(* the mark; anything else keeps it until the evidence settles it. Only    *)
(* the transport differs:                                                  *)
(*                                                                         *)
(*   stream  a headless session's FIFO line (Stream.tla has the spool, the *)
(*           claim and the FIFO per process). Settled by the replay the    *)
(*           fold reads while its process runs; once that process is gone, *)
(*           by the transcript: there, delivered; not there, undelivered,  *)
(*           which is final, and the row is due again first. A restart     *)
(*           leaves the claim on disk; a line not yet claimed is claimed   *)
(*           again (Reclaim).                                              *)
(*           A row in Long (its line past `Stream.Line`'s bound) goes as a *)
(*           line naming its file, as a typed one does; one in Wide ends   *)
(*           by WaitBound at once (F-1026).                                *)
(*   waiter  the answer to an interactive session's waiting Stop hook      *)
(*           (Hold.tla's waiter kind in Intake). Claude Code queues it and *)
(*           takes it: into a turn of its own once its turn has ended, or  *)
(*           into a person's turn still running, at its next tool          *)
(*           boundary (measured for F-127). Nothing is typed, so a waiter's*)
(*           row is marked into an ended turn or a running one. Settled by *)
(*           the transcript's take: the line there, delivered; not there   *)
(*           and no answer still on its way to a turn, due again. A        *)
(*           restart settles it the same way.                              *)
(*   typed   the Inlet's checked write, for an interactive session with no *)
(*           waiter, into an ended turn only: its text pasted, any number  *)
(*           of lines, then Enter (F-279). A row in Long (past the paste's *)
(*           bound, `Transport.Typed.bound/0`) is written to a file the    *)
(*           session may read, and the line pasted names it (F-142);       *)
(*           which is pasted is left abstract. Refused when the check      *)
(*           fails; unknown keeps the mark, and is never typed again;      *)
(*           settled as waiter: its line delivers it, its turn ended or    *)
(*           not (F-277), since Mailbox may read no ended turn before the  *)
(*           next one starts (SettleAtIdle). A row in Wide has no pointer  *)
(*           line to paste (no home to write its file in, F-240): it is    *)
(*           never typed. An idle session with no waiter starts none       *)
(*           until a turn of it ends, and a restart cuts the one it had,   *)
(*           so the wake line, a short fixed line, is typed once in its    *)
(*           place (Wake): its turn's end brings a waiter, which carries   *)
(*           the row. It waits for a waiter for a bound only. Past it, the *)
(*           row is undelivered and its sender gets a notice (WaitBound);  *)
(*           the rows behind it wait no longer than that.                  *)
(*           A session in Blinds has a pane the Inlet cannot read (a       *)
(*           terminal whose redraw went wrong reads unrecognized, F-540),  *)
(*           so its screen check refuses every write while the session     *)
(*           file reads idle (ScreenRefused). The refusal marks the row    *)
(*           `blind`, kept on the row: it is stuck as a Wide row is, never *)
(*           typed again, and the wake line and the wait bound settle it.  *)
(*           Under ScreenAgain a screen refusal only undoes the mark, as   *)
(*           the code did before F-540: the row is marked and refused for  *)
(*           ever, and every row behind it waits.                          *)
(*           Before that refusal, once per spell, the Inlet sends its      *)
(*           redraw key and reads again (Inlet.tla, F-548): a session in   *)
(*           Blinds still reads unrecognized, so the write is unknown with *)
(*           no text sent (ScreenUnknown), and the row settles as any      *)
(*           unknown typed row. The spell is the Inlet's memory (`redrawn` *)
(*           on the row stands for it), which a restart forgets. The       *)
(*           notice Mailbox stores to the parent is counted in Inlet.tla.  *)
(*                                                                         *)
(* A waiter connects only once a turn of its process has ended (`turned`): *)
(* each turn's end starts the next one, and nothing starts one before the  *)
(* first turn. A new interactive process's first row goes by launch        *)
(* (F-137); a row to a session with no waiter, long or not, goes by the    *)
(* typed write, so none waits for a person's prompt. Since the pointer     *)
(* (F-142) a first row would arrive by the typed write too: the launch is  *)
(* the quicker path, with no screen to read, and its one Break is its      *)
(* settle's (LaunchBound).                                                 *)
(*                                                                         *)
(* A headless process in Launched (F-152) writes its system/init only      *)
(* after it read its first line, and Sessions says its row running, so     *)
(* Mailbox marks to it, only after that init (`Ready`). So its first row   *)
(* is marked by stream before its start, while no process runs, and the    *)
(* start writes it right after the hold, as launch's start carries its     *)
(* prompt; it settles by the replay as any stream row. BriefAfterInit      *)
(* starts it bare and waits for the init first: nothing ever goes in.      *)
(*   launch  the prompt argument of an interactive session's start (and of *)
(*           its resume): the first row to it goes in as the start itself, *)
(*           and Claude Code runs it as the session's first turn. Marked   *)
(*           before the start; a start refused undoes the mark, under the  *)
(*           same key; settled as waiter, by the transcript's user line,   *)
(*           and with no line due again only once its process is gone: no  *)
(*           bound stands for its take (LaunchBound, F-153). A caller that *)
(*           lost the mark's answer makes no start and undoes the mark     *)
(*           (MarkLost; LostMark, F-284); a brief marked for a start that  *)
(*           a restart left with no process is ended (NoStart).            *)
(*   call    the answer of a waiting run_delegate, inside the turn that    *)
(*           called. Delivered when the endpoint's write succeeded and the *)
(*           calling process still runs; a failed write, the end of the    *)
(*           handler that waits, or a restart makes it due again, for the  *)
(*           waiter. A write that may have reached the agent before that is *)
(*           recorded (unsure): the one case of a text it gets twice.      *)
(*                                                                         *)
(* A headless session's turn that a row started ends with a result that   *)
(* names it, or with its process's end. Mailbox stores the reply to the   *)
(* row's key (`re`) from the result that names the row, or the            *)
(* framework's notice when the process ended first; one of them per key,  *)
(* kept by the table's key. A brief whose turn the process's end cut is   *)
(* not answered by a notice: the resumed process gets a row to go on      *)
(* under the brief's key, so the report is the reply to the brief across  *)
(* a resume, and a second end in that turn gives the notice (the second   *)
(* kill's report).                                                         *)
(*                                                                         *)
(* A turn that ends with a background command it started still running    *)
(* (F-406): its session file says `shell`, not `idle`, until the command  *)
(* ends, which may be never (a bare `cat` on stdin). Claude Code takes a  *)
(* typed line then as at `idle` (measured on 2.1.322, F-142), so Mailbox's *)
(* delivery reads it as an ended turn (`Ended`): the typed write and the  *)
(* wake line go in. The stop's idle read keeps it running (IdleRead): its *)
(* SIGTERM would end the command, which Move.tla checks (NothingLost,     *)
(* Break_Move_ShellIsIdle). Alone, the sessions in Shells have no waiter  *)
(* (an interactive delegate's), so only the typed write reaches them; a   *)
(* command ends or not (ShellEnds, no fairness). IntoShell: a row due to  *)
(* such a session arrives. ShellRunning reads `shell` as running for the  *)
(* delivery too, as the code did before F-406: a row waits as long as the *)
(* command runs, for ever.                                                 *)
(*                                                                         *)
(* A session whose row is stopping gets no row: Mailbox does not mark one *)
(* for it, and Sessions' idle read before the SIGTERM waits until no row  *)
(* to it is sending (F-118's new-2; F-122's new-1). A session that ended  *)
(* for good gets none either: a due row says it ended first.              *)
(*                                                                         *)
(* The operator's forced end (F-170; Team.tla's, its act alone): a session *)
(* that never takes a turn (one not logged in, say) never settles the row  *)
(* in flight to it, so its stop would wait forever. A forced stop waits    *)
(* for its turn to have ended, or never begun, not for the rows sending   *)
(* (ForcedEnd), and the session ends for good. Each row still sending to  *)
(* it then settles unknown (ForceSettled): never due again, so never sent *)
(* twice (AtMostOnce, UnknownStays), and never counted delivered. Mailbox  *)
(* settles them itself, at its own settle, by the forced end's row in      *)
(* Acts, so a restart between the end and the settle leaves none sending   *)
(* (ForcedSettles, F-172).                                                 *)
(* ForceEnded settles it ended, which says it never went in.               *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework (R7 and R8 build them):    *)
(*   Mailbox   the table of rows (durable); the mark, the hand-on in       *)
(*             memory, one module per transport with its restart policy;   *)
(*             the replies and notices, keyed by the answered row;         *)
(*   Intake    only whether a waiter of the session's current process is  *)
(*             connected (Hold.tla checks the hold itself);                *)
(*   Inlet     the typed write's check and its three answers;              *)
(*   MCP       the run_delegate call: it waits, the row is taken for it,   *)
(*             the endpoint writes, and the handler tells the outcome;     *)
(*   Sessions  the addressee's process, its turn, its stopping row and its *)
(*             end, which an instancing spec gives with its own state.     *)
(*                                                                         *)
(* Instanced by Delegate.tla (the report to the parent, by waiter, typed   *)
(* or call), Team.tla (messages along the tree's edges, and replies),      *)
(* Stream.tla (the stream transport's mark and settle) and Move.tla (rows  *)
(* to a main session across a move). The steps an instancing spec takes   *)
(* change only this module's own variables; the addressee's (`up`, `pr`, *)
(* `idle`, `stopping`, `over`) are read, and the instancing spec changes  *)
(* them in the same step (a take starts a turn, say).                     *)
(*                                                                         *)
(* Alone, the spec has senders that store rows, interactive and headless  *)
(* addressees whose processes end and are resumed, person's prompts,      *)
(* turns a headless session starts by itself, a stop by SIGTERM after an  *)
(* idle read, a session's end for good, run_delegate calls, and restarts. *)
(*                                                                         *)
(* Left abstract: time, but for one bound: an answer handed to a waiter, *)
(* or keys typed, reach a turn or never will by the time the framework     *)
(* reads the transcript for it (`wire` empty for the row; F-122's new-2).  *)
(* What a text says. The log's offset and the claim command (Stream.tla).  *)
(* Accounts and the transcript's copy (Move.tla). Who may send what       *)
(* (Team.tla). The waiter's own deadline and its one response (Hold.tla). *)
(*                                                                         *)
(* Fairness, alone: the framework's steps, Claude Code's take of a text,  *)
(* turns' ends, resumes and a stop once asked happen while possible; the  *)
(* mark and the hand-on are strongly fair, since a prompt or a waiter's   *)
(* timeout may take away their chance again and again. Stores, prompts,   *)
(* ends, calls and restarts happen or not.                                *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_Delivery_<value>.cfg that TLC must fail.                   *)
(*                                                                         *)
(* Defense in depth, with no Break: a row made due again goes before the  *)
(* other rows to its addressee. Per sender and addressee it is already    *)
(* the oldest, and one row in flight per addressee keeps it so; going     *)
(* first keeps a resend in the turn it was meant for (Stream.tla).        *)
(*                                                                         *)
(* The Mailbox box's contract (F-163): a row at most once (AtMostOnce),    *)
(* only into an ended turn but for the call and the waiter                 *)
(* (OnlyIntoEndedTurn), never into a session whose row is stopping         *)
(* (NotCutByStop), only to the process it was marked for                   *)
(* (OnlyToItsProcess), in order (InOrder), delivered only on its evidence  *)
(* (DeliveredWasTaken), every row in flight settled and every due row      *)
(* delivered or ended (SendingSettles, Arrives), one answer per key.       *)
(* Assumed of Sessions: the addressee's process, turn and stopping row,    *)
(* read and changed by the instancing spec. Boxes.tla's Mark, Hand,        *)
(* Answered and SettleRow are this spec's mark, hand-on and settle, every  *)
(* transport one hand.                                                     *)
(*                                                                         *)
(* A hand cut by its addressee's own restart (F-163's new-2, F-164). Once  *)
(* each agent has its own process (B4), the write of a stream, waiter,     *)
(* typed or launch row runs in the addressee's agent process, whose crash  *)
(* alone cuts it and answers {:unknown, :restarted}: AgentCut, beside the  *)
(* whole Restart. The write may have gone out before the crash, so the    *)
(* mark is kept and the evidence settles the row, as for any unknown;     *)
(* Mailbox's own memory, the calls' connections and every other           *)
(* addressee's hands run on. Mailbox stays one process (design,            *)
(* "Processes and restarts"): its own restart is the whole one. Boxes.tla's *)
(* CutCalls and its Break UnknownUndoes are this step at the contract       *)
(* level; AgentCutUndoes here breaks it against the transports.            *)
(*                                                                         *)
(* The settle pass (F-289). Mailbox's evidence for a row is read by a task *)
(* of its own (Read): Stream's fold, the transcript, the process. Mailbox  *)
(* applies it later, in a step of its own (Apply), and only to the row as  *)
(* it was read and with no hand of it under way; a row written since is    *)
(* read again. So the read is no step of Mailbox, and a call waits on none *)
(* (CallInBound): a call is answered in Mailbox's next step, which writes  *)
(* only its own table. ReadInMailbox reads in Mailbox's own step, as the   *)
(* code did before: a call waits through every read, and a read takes as   *)
(* long as the host makes it, past any bound. StaleEvidence applies the    *)
(* read to a row written since, here by a forced end, which it undoes.     *)
(* Delivery alone checks the pass; an instancing spec settles in one step  *)
(* (SettleReplay, SettleExit, SettleSeen), a refinement of Read then Apply *)
(* with nothing between them.                                              *)
(*                                                                         *)
(* The deliver bound (F-440, F-458). No row stays open for ever with no    *)
(* sign of going in while no process of its addressee runs: the target is  *)
(* gone, or idle with no session. A row to a target whose process runs is  *)
(* never given up on: a turn that works for hours gets it by a tool call's *)
(* context or at its end (WorkingGets, under WorkSpec, whose running turns *)
(* make tool calls); AliveNeverExpires says so, and ExpireWorking breaks   *)
(* it. Past `deliver_bound:` (Expire) a row still due, or sending by a     *)
(* waiter or a typed write with no text on its way and none in its         *)
(* transcript, is undelivered, final. Its sender gets an `expired` notice  *)
(* under a key of its own, so a reply that comes later still lands. A row  *)
(* with a sign of going in waits for its evidence: a launch row while its  *)
(* start's process lives, a stream row written to its process, a row in a  *)
(* hand or taken by a call. BoundSpec drops every fairness of the          *)
(* sessions' steps, a turn's end among them; OpenSettles and               *)
(* ToldOnlyIfNotIn hold there. NoDeliverBound has no bound: a row waits    *)
(* for a turn's end, for ever. ExpireWentIn gives up on any open row, as   *)
(* the first build did, and tells the sender of a row that went in.        *)
(*                                                                         *)
(* A launch's window (F-440). A launch row's settle reads the transcript   *)
(* from the offset its mark held, and a live store showed a held offset    *)
(* past the file's end, so the line was never read and the row stayed      *)
(* sending. Those rows were briefs. Why is not shown; Read may read a      *)
(* brief's launch row so (`stale`, Reported). The turn it started is       *)
(* evidence too, read apart from the window (`took`): its end, by a result *)
(* or its process's end. In the code that is the report stored under the   *)
(* brief's key. A message's or a resume's launch row is read through its   *)
(* window as before (F-440's findings). WindowOnly reads the window alone: *)
(* a stale read after the process is gone makes the row due again, and it  *)
(* is sent twice.                                                          *)
(*                                                                         *)
(* A now row (F-458): a message its sender stored with mode now. Into a    *)
(* running turn it goes as the additionalContext of that turn's next held  *)
(* PostToolUse hook answer. ToolContextTake: the hold takes a non-empty    *)
(* prefix, in id order, of the now rows due to the session, and Mailbox    *)
(* marks them sending, via tool_context. Intake keeps them with the hold   *)
(* (the row's `hook`, Intake's memory, which a restart of Intake clears).  *)
(* ToolContextHand: Intake hands the answer to the plug; ToolContextWrite: *)
(* the plug writes it; ToolContextSettle: it said so, and they are         *)
(* delivered. An answer lost after its write leaves them delivered, never  *)
(* sent again (the ghost `lost` names them). ToolContextPutBack: on every  *)
(* path where Intake knows the answer was never handed to the plug (a      *)
(* release, the deadline, a drain, an answer that came with no hold) they  *)
(* are due again. Where the write is not known they are unknown, never due *)
(* and never left sending: the plug ended after it was handed the answer   *)
(* (ToolContextPlugGone), or no hold settled them within Mailbox's bound,  *)
(* past the hold's deadline (ToolContextTimeout: a take answered after     *)
(* Intake gave up on the call, a restart of Intake alone, of Mailbox       *)
(* alone, or of both). MarkerSettle settles an unknown row by its marker   *)
(* in the transcript: there, delivered; its turn ended with none, due      *)
(* again. A held hook holds its turn, so no write comes after that turn's  *)
(* end. A turn that ends with no tool call leaves them due, and the next   *)
(* turn's delivery takes them as any row; an idle session gets them so     *)
(* too. The hook takes them only while no row to the session is in flight  *)
(* or unknown, so now rows keep their order. They may go before their      *)
(* sender's queued rows, which is what mode now is for: InOrder holds per  *)
(* sender and mode. SettleFirst marks the rows delivered at the take: one  *)
(* put back is delivered with nothing in the transcript. ToolContextTwice  *)
(* loses the mark after the write went in: the row is due again, and the   *)
(* next turn sends it twice. ToolContextStuck has no bound: a row an       *)
(* Intake restart left sending stays so. UnknownUnread makes an unknown    *)
(* row due again once its turn ended, its marker unread: one whose answer  *)
(* went in goes twice.                                                     *)
(*                                                                         *)
(* The answer to a now row (F-950). An interactive session's transcript    *)
(* has the row, so its turn is found there. A headless one's result names  *)
(* only what went in as a line. So the hook puts its waking rows into the  *)
(* fold before its answer goes out (ToolContextFold), and the turn's       *)
(* result is theirs too. A row that is due again goes in later as a line   *)
(* under the same name, so it is out of the fold first: a hold that was    *)
(* released takes it out and then puts it back (ToolContextRelease,        *)
(* ToolContextOut), and so does a read that found no marker (MarkerOut).   *)
(* The turn may end between the release and the two. HookNotFolded puts    *)
(* nothing in: the answer never comes. BackInFold leaves the row in: the   *)
(* next line reads delivered before it went in. QuietFolded puts in quiet  *)
(* rows too, and one that asked for no answer gets one. The hook may be of *)
(* the brief's own turn: its result is the report and the answer, each     *)
(* under its own key (BriefReported). HookTakesReport gives it to the      *)
(* hook's rows alone, and the report is lost. HookFolds turns all this on; *)
(* off, the older configurations have the states they had. That the log is *)
(* read to its end first is HostNow.tla's (FoldLags).                      *)
(*                                                                         *)
(* Quiet rows (F-488). A row its sender stored with `wake: false` (a       *)
(* status line no one needs to answer, a delegate's turn of its own after  *)
(* its report) never starts a turn by itself: Mailbox never marks it on    *)
(* its own. It rides the next row that wakes its addressee, whatever that  *)
(* row's transport (stream, waiter, typed or launch): at that row's mark,  *)
(* each quiet row due to the addressee that no waking row precedes is      *)
(* marked sending by `ride`, `at` the carrier, and its text goes in the    *)
(* carrier's, ahead of it, in the order of the pick (Rides). It settles    *)
(* as its carrier does (RideSettles): delivered with it; due again, first, *)
(* when the carrier did not go in; unknown with it at a forced end. A call *)
(* carries none, so a row a call would take waits while a quiet row is     *)
(* due ahead of it. A quiet row is never given up on by the deliver bound  *)
(* (it waits for a carrier, not for a turn's end), and a row to an         *)
(* addressee that ended is ended, as any due row. A person's prompt or a   *)
(* bare resume starts a turn Mailbox did not hand, so it carries none: the *)
(* quiet row waits for the next carrier (F-488's findings). QuietWakes     *)
(* marks a quiet row alone, and its turn starts with it; QuietDropped       *)
(* settles the rides at the mark but leaves them out of the text.          *)
(*                                                                         *)
(* A quiet now row (F-591) is also taken by a tool call's context, as any  *)
(* now row: a turn that runs, its own or a person's, takes it at its next  *)
(* tool call. A tool call starts no turn, so the row stays quiet. Before   *)
(* F-591 the take left it for a waking row, and a delegate that took turns *)
(* of its own but got no waking row never got it (QuietSkipped: the take  *)
(* skips quiet rows, and QuietByToolCall and WorkingGets fail).            *)
(*                                                                         *)
(* One turn for every row due (F-638). Before F-638 only quiet rows rode a *)
(* carrier, and every other row waited for its own mark: four notices to   *)
(* an idle main went in one per turn, each turn minutes after the last.    *)
(* Now every row due to the carrier's addressee rides its mark, by any     *)
(* transport but a call, and the text goes in the pick's order, the        *)
(* carrier's in its place (AllInOneTurn). While a brief or a word to go on *)
(* is due to the addressee, or is the carrier, only the quiet rows ride:   *)
(* the turn a brief or a word starts is the report's, and answers no other *)
(* row. A waking message that rode is answered by the turn it went in     *)
(* with, as the carrier is. OnePerTurn lets only the quiet rows ride, as  *)
(* before.                                                                 *)
(*                                                                         *)
(* News (F-1033). A row that asks nothing and tells no failure is stored   *)
(* as news: it is quiet, so it rides, until its bound. NewsDue makes one   *)
(* still due then a waking row, by a write of the row, so a restart loses  *)
(* nothing, and it carries what is due with it. Only NewsSpec has that     *)
(* step: there every quiet row is news. One that the step has not met yet  *)
(* is as a quiet row, which has no bound. NewsWaits leaves the bound out:  *)
(* a row that no other row comes for is never seen. Which rows are news is *)
(* Owed.tla's.                                                             *)
(*                                                                         *)
(* The operator takes a message back (F-1099). Withdraw is one step of the *)
(* table, as a mark is, so the two race once: a row still due and in no    *)
(* hand is `withdrawn`, final; any other is refused. Only WithdrawSpec has *)
(* that step. WithdrawSending takes a row that is sending back too. A wake *)
(* line typed for a row before it was taken back may still start a turn,   *)
(* which does not get the row.                                             *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Ids,           \* the rows, 1..n, taken in order
    Addrs,         \* the sessions rows go to
    Headless,      \* the headless ones, by stream; the others are interactive
    Senders,       \* alone: who stores rows (beside replies and notices)
    MaxSent,       \* alone: rows the senders store; the rest are answers and resumes
    Awaited,       \* rows a run_delegate call may wait on
    ClientLeaves,  \* the client may give up on a call before its deadline
    SelfTurns,     \* alone: a headless session may start a turn by itself
    Continues,     \* alone: an app answers a waiter itself, and the turn goes on
    MaxRestarts,   \* alone: restarts of the framework and of an addressee's agent process
    MaxEnds,       \* alone: processes that end by themselves (a crash, a kill)
    MaxPrompts,    \* alone: a person's prompts
    MaxStops,      \* alone: stops by SIGTERM
    Long,          \* rows past the bound of the typed write's paste (F-279) or of a stream line
    Wide,          \* the Long rows with no pointer line to send (F-240, F-1026)
    Launched,      \* alone: sessions with no process at first, started with their first row
    Shells,        \* alone: interactive sessions with no waiter whose turn may end with a
                   \* background command still running (F-406)
    NowIds,        \* alone: rows stored with mode now (F-458)
    Blinds,        \* alone: interactive sessions whose pane the Inlet cannot read (F-540)
    Quiets,        \* alone: a sender may store a message quiet, `wake: false` (F-488)
    HookFolds,     \* a hook's rows to a headless session go through its fold (F-950)
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "IntoRunningTurn",       \* a row is marked while its addressee's turn runs
    "MarkWhileStopping",     \* a row is marked for a session whose row is stopping
    "StopWhileSending",      \* the stop's idle read does not wait for rows sending
    "AnyProcess",            \* a text handed for one process reaches the next one
    "NoOrder",               \* the oldest due row per sender is not the one picked
    "RedeliverAfterRestart", \* a restart makes a waiter's or typed row due again, unread
    "SettleEarly",           \* a waiter's row is due again while its answer is on its way
    "UnknownUndone",         \* an unknown typed write undoes the mark
    "LogOnlyAtExit",         \* at a stream's exit, no replay read is undelivered, transcript unread
    "AnsweredOnFailure",     \* a call's failed write is delivered
    "CallerNotChecked",      \* a call's write is delivered though its process ended
    "NoCallerWatch",         \* the end of the handler that waits is not watched
    "NoRestartHold",         \* a restart leaves a call's row sending
    "TakeAfterDeadline",     \* a row is taken for a call past its deadline
    "EndedUnsettled",        \* a row still sending is marked ended, unsettled
    "NoEndedMark",           \* a due row to a session that ended is never marked ended
    "ReplyInMemory",         \* a reply's once-check is a set in memory, not the table's key
    "ReplyAndNotice",        \* a notice is read from the process's end, not the fold
    "SelfReply",             \* a reply is the last result since the row, whatever it names
    "NoNotice",              \* a row whose turn ended with no result gets no notice
    "ResumeOwnKey",          \* a resumed process's row is keyed by itself, not the brief
    "NoPointer",             \* a long row gets no pointer line: it waits for ever (F-132, F-1026)
    "BriefAfterInit",        \* a headless start waits for its init before its first row
    "LaunchBound",           \* a launch with no line is due again while its process lives (F-153)
    "OldWindow",             \* a launch's line is read in the session before its start (F-282)
    "AgentCutUndoes",        \* a hand its addressee's agent process's crash cut is due again
    "ForceEnded",            \* a row a forced end left sending is settled ended, not unknown
    "SettleInCall",          \* a forced end's rows settle only in the operator's call, which a restart cuts
    "WaitForever",           \* a row too wide to type waits for a waiter with no bound (F-240)
    "WakeInMemory",          \* the wake line's mark is memory: a restart types it again (F-240)
    "SettleAtIdle",          \* a typed row's line delivers it only while its turn reads ended (F-277)
    "LostMark",              \* a start that lost its mark's answer tells Mailbox nothing (F-284)
    "ReadInMailbox",         \* a settle's read is a step of Mailbox: a call waits through it (F-289)
    "StaleEvidence",         \* a read is applied to a row written since it was read (F-289)
    "ShellRunning",          \* the delivery reads a turn ended with a command running as running (F-406)
    "NoDeliverBound",        \* an open row has no bound: it waits for its turn for ever (F-440)
    "WindowOnly",            \* a launch row is read through its window alone, not its session's fold (F-440)
    "ExpireWentIn",          \* the deliver bound gives up on a row that went in or is on its way (F-440)
    "ExpireWorking",         \* the deliver bound gives up on a row whose target's process runs (F-458)
    "ToolContextTwice",      \* a now row's settle is lost after its write went in, and it is due again (F-458)
    "ToolContextStuck",      \* a now row no hold settles is never bounded, and an Intake restart strands it sending (F-458)
    "SettleFirst",           \* a now row is marked delivered at its take, before its answer is written (F-458)
    "UnknownUnread",         \* an unknown now row is due again once its turn ended, its marker unread (F-458)
    "HookNotFolded",         \* a headless turn's fold never has the now rows its hook brought (F-950)
    "BackInFold",            \* a now row is due again while the fold still has it (F-950)
    "HookTakesReport",       \* a hook's rows take the result from the brief whose turn it is (F-950)
    "QuietFolded",           \* a quiet now row is put into the fold, and is answered (F-950)
    "ScreenAgain",           \* a typed write the screen refused is typed again, with no bound (F-540)
    "QuietWakes",            \* a quiet row is marked by itself, and starts a turn (F-488)
    "QuietDropped",          \* a quiet row is settled at its carrier's mark, its text left out (F-488)
    "QuietSkipped",          \* a tool call's context skips quiet now rows, as before F-591
    "NewsWaits",             \* news has no bound: it waits for a carrier for ever (F-1033)
    "OnePerTurn",            \* only quiet rows ride a carrier: one turn per waking row (F-638)
    "WithdrawSending",       \* a row that is sending is taken back, and the operator told ok (F-1099)
    "RideJumps"              \* a ride its refused carrier left goes due again first, ahead of it
}

ASSUME Break \in Breaks
ASSUME Headless \subseteq Addrs /\ Awaited \subseteq Ids /\ Long \subseteq Ids
ASSUME Wide \subseteq Long
ASSUME Launched \subseteq Addrs
ASSUME Shells \subseteq Addrs \ Headless
ASSUME NowIds \subseteq Ids
ASSUME Blinds \subseteq Addrs \ Headless
ASSUME ClientLeaves \in BOOLEAN /\ SelfTurns \in BOOLEAN /\ Continues \in BOOLEAN
ASSUME Quiets \in BOOLEAN /\ HookFolds \in BOOLEAN

Framework == "framework"
Nobody == "nobody"
OwnTurn == 0     \* a result that names no row: a turn a session started by itself
NoResult == -1   \* no result since the last row went in
Transports == {"stream", "waiter", "typed", "launch", "call"}
NoRow == [from |-> Nobody, to |-> Nobody, kind |-> "none", re |-> 0, src |-> NoResult,
          st |-> "none", via |-> "none", at |-> 0, again |-> FALSE, woke |-> FALSE, wakes |-> 0,
          unheard |-> FALSE, hook |-> "none", blind |-> FALSE, redrawn |-> FALSE,
          quiet |-> FALSE]

VARIABLES
    \* The addressee: an instancing spec gives its own state for these.
    up,        \* the framework runs
    pr,        \* a -> the number of a's process that runs, or 0
    idle,      \* a -> a's turn has ended
    stopping,  \* a -> a's row in Sessions says stopping
    over,      \* a -> a's session ended for good
    turned,    \* a -> a turn of a's current process has ended
    \* Mailbox and its transports
    row,       \* table: i -> [from, to, kind, re (its key), src, st, via, at, again]
    hand,      \* memory: rows marked whose transport has not answered yet
    claimed,   \* disk: stream rows whose line is claimed (the spool is gone)
    wire,      \* outside: i -> copies of i's text on their way to a turn
    waiter,    \* Intake: a -> the process whose waiter is connected, or 0
    call,      \* MCP: i -> "none", "waiting", "timedout", "writing", "wrote", "failed",
               \*      "gone" (its handler ended), "done"
    \* the evidence
    tx,        \* a -> the rows in a's transcript, in order
    fold,      \* the fold of a headless log: i -> "none", "turn", "result", "exited"
    \* what the wrong readers hold (ReplyInMemory, SelfReply only)
    rmem,      \* memory: rows answered
    last,      \* a -> the last result's name since a row went in
    \* ghosts
    unsure,    \* rows made due again while a call's write may have reached the agent
    lost,      \* <<i, why>>: a call's write succeeded to a client that had gone
    wrong,     \* what a guard should have refused
    \* alone only: the sessions, Sessions' stop, and restarts
    restarts, lives, ends, prompts, stops, readAt,
    forced,    \* alone: the sessions whose end the operator forced (F-170), kept in Acts
    fcall,     \* alone, memory: the forced ends whose operator's call still runs (SettleInCall)
    shell,     \* a -> a background command a turn of a's process started still runs (F-406)
    \* alone: the settle pass (F-289)
    ev,        \* memory: i -> the evidence the pass's reader read for i, not yet applied
    asks,      \* a call waits for Mailbox's answer
    late       \* ghost: a call waited through a read

dvars == <<row, hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>
avars == <<up, pr, idle, stopping, over, turned>>
alone == <<restarts, lives, ends, prompts, stops, readAt, forced, fcall, shell>>
pvars == <<ev, asks, late>>
vars == <<avars, dvars, alone, pvars>>

-----------------------------------------------------------------------------
(* Reading the table *)

Stored == {i \in Ids : row[i].st # "none"}
NextId == Cardinality(Stored) + 1
To(a) == {i \in Ids : row[i].to = a}
InTx(i) == row[i].to \in Addrs /\ \E k \in DOMAIN tx[row[i].to] : tx[row[i].to][k] = i
Count(i) == Cardinality(UNION {{<<a, k>> : k \in {n \in DOMAIN tx[a] : tx[a][n] = i}}
                                : a \in Addrs})
Answered(k) == {j \in Ids : row[j].kind \in {"reply", "notice"} /\ row[j].re = k}
InTurn(a) == {i \in To(a) : fold[i] = "turn"}
LastIn(a) == IF tx[a] = <<>> THEN 0 ELSE tx[a][Len(tx[a])]

\* Row j goes before row i: due to the same addressee, made due again while
\* i was not, or else from the same sender and older.
Precedes(j, i) ==
    /\ j # i /\ row[j].to = row[i].to /\ row[j].st = "due" /\ Break # "NoOrder"
    /\ \/ row[j].again /\ ~row[i].again
       \/ row[j].again = row[i].again /\ row[j].from = row[i].from /\ j < i

\* Sessions says a's row running, so Mailbox marks to it by stream: for a
\* headless process in Launched, once it wrote its init, which comes only
\* after it read its first line (a row taken by the process that runs).
Ready(a) == a \notin Launched \/ \E i \in To(a) : row[i].at = pr[a] /\ InTx(i)

\* A row marked for a start: launch's, or stream's first row to a headless
\* session in Launched, marked while no process runs (`at` is 0).
ForStart(i) == row[i].via = "launch" \/ (row[i].via = "stream" /\ row[i].at = 0)

\* Mailbox's delivery reads a's turn ended: the file says `idle`, or `shell`,
\* a turn ended with a background command still running, which takes a typed
\* line as `idle` does (F-406). ShellRunning reads `shell` as running.
Ended(a) == idle[a] /\ (~shell[a] \/ Break # "ShellRunning")

\* The row Mailbox picks for its addressee: no row to it in flight, no
\* waking row before it. A quiet row is never picked: it rides (F-488).
First(i) ==
    /\ row[i].st = "due"
    /\ ~row[i].quiet \/ Break = "QuietWakes"
    /\ ~\E j \in To(row[i].to) : row[j].st = "sending"
                                     \/ (row[j].st = "unknown" /\ row[j].via = "tool_context")
    /\ ~\E j \in Ids : Precedes(j, i) /\ ~row[j].quiet

\* The quiet rows that ride row c's mark (F-488): every one due to c's
\* addressee that no waking row due to it precedes.
QuietRides(c) ==
    {q \in To(row[c].to) \ {c} :
        /\ row[q].st = "due" /\ row[q].quiet
        /\ ~\E j \in To(row[c].to) : row[j].st = "due" /\ ~row[j].quiet /\ Precedes(j, q)}

\* A brief and a word to go on: their turn's answer is the report.
Reports == {"brief", "resume"}

\* A brief or a word to go on is due to a, or is c.
ReportDue(c) == row[c].kind \in Reports \/ \E j \in To(row[c].to) : row[j].st = "due"
                                                                   /\ row[j].kind \in Reports

\* The rows that ride row c's mark (F-638): every other row due to c's
\* addressee. With a brief or a word to go on due, only the quiet rows, and
\* OnePerTurn lets only those ride any carrier, as before F-638.
Rides(c) ==
    IF Break = "OnePerTurn" \/ ReportDue(c) THEN QuietRides(c)
    ELSE {q \in To(row[c].to) \ {c} : row[q].st = "due"}

\* The rows a carrier's mark took along, still sending with it.
Riding(c) == {q \in Ids : row[q].st = "sending" /\ row[q].via = "ride" /\ row[q].at = c}

\* Row j is ahead of row i in the pick: made due again while i was not, or
\* else older.
Ahead(j, i) == (row[j].again /\ ~row[i].again) \/ (row[j].again = row[i].again /\ j < i)

\* The rows of S in the pick's order. An id is compared only with an id from
\* the same sender (F-670): Delegate.tla's ids are model values, which have no
\* order, and there two senders' rows take CHOOSE's order, which no check of
\* that spec reads. For ids that are numbers the order is Ahead's, as TLC's
\* CHOOSE takes the lowest number first.
SameSenderAhead(j, i) ==
    /\ j # i
    /\ \/ row[j].again /\ ~row[i].again
       \/ row[j].again = row[i].again /\ row[j].from = row[i].from /\ j < i
RECURSIVE InPick(_)
InPick(S) ==
    IF S = {} THEN <<>>
    ELSE LET h == CHOOSE i \in S : ~\E j \in S : SameSenderAhead(j, i)
         IN <<h>> \o InPick(S \ {h})

\* What the transport needs to reach i's addressee, a, at its process p now.
Reaches(i, t) ==
    LET a == row[i].to IN
    CASE t = "stream" -> /\ a \in Headless
                         /\ (i \notin Long \/ Break # "NoPointer") /\ i \notin Wide
      [] t = "waiter" -> a \notin Headless /\ waiter[a] = pr[a]
      [] t = "typed"  -> a \notin Headless /\ waiter[a] # pr[a]
                         /\ (i \notin Long \/ Break # "NoPointer") /\ i \notin Wide
                         /\ ~row[i].blind
      [] t = "launch" -> a \notin Headless
      [] t = "call"   -> /\ i \in Awaited
                         /\ \/ call[i] = "waiting"
                            \/ Break = "TakeAfterDeadline" /\ call[i] = "timedout"

\* The hand-on is possible: the process it was marked for still takes it,
\* and its row is not stopping. A row for a start: no process runs.
Open(i) ==
    LET a == row[i].to  p == row[i].at IN
    /\ ~stopping[a] \/ Break = "MarkWhileStopping"
    /\ CASE ForStart(i)            -> pr[a] = 0 /\ ~over[a]
         [] row[i].via = "stream" -> pr[a] = p
         [] row[i].via = "waiter" -> waiter[a] = p
         [] OTHER                 -> pr[a] = p /\ Ended(a) /\ waiter[a] # p

Due(i) == [row[i] EXCEPT !.st = "due", !.via = "none", !.at = 0, !.unheard = FALSE,
                                !.hook = "none"]
DueAgain(i) == [Due(i) EXCEPT !.again = TRUE]
Delivered(i) == [row[i] EXCEPT !.st = "delivered"]

-----------------------------------------------------------------------------
(* The steps an instancing spec takes: each changes only this module's     *)
(* variables, and reads the addressee's.                                   *)

\* A row stored: due to a session, or kept for one that is no session (the
\* operator reads its replies; it is no agent's addressee).
StoreRow(j, f, t, k, r, s) ==
    row' = [row EXCEPT ![j] = [NoRow EXCEPT !.from = f, !.to = t, !.kind = k, !.re = r,
                                            !.src = s,
                                            !.st = IF t \in Addrs THEN "due" ELSE "kept"]]

Store(i, f, t, k) ==
    /\ up /\ row[i].st = "none" /\ i = NextId
    /\ StoreRow(i, f, t, k, i, NoResult)
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The mark: the row says sending, with its transport and the process it is
\* for, before anything goes out. Into an ended turn only (a call answers
\* inside the turn that called, and Claude Code queues a waiter's answer into
\* a running turn), and never to a session whose row is stopping. A launch,
\* or the first stream row to a headless session in Launched, is marked
\* while no process runs, for the one its start makes; a later stream row
\* only once that process is Ready.
\* The rows due to its addressee ride the mark (F-488, F-638): marked
\* sending by `ride`, `at` the carrier, their text in the carrier's. A call
\* carries none, so it takes no row while a quiet one is due ahead of it.
\* QuietDropped settles them at the mark and leaves their text out.
Mark(i, t) ==
    LET a == row[i].to
        start == t = "launch" \/ (t = "stream" /\ a \in Launched /\ Break # "BriefAfterInit")
        rides == IF t = "call" THEN {} ELSE Rides(i)
        rode == IF Break = "QuietDropped" THEN [st |-> "delivered", via |-> "none"]
                                          ELSE [st |-> "sending", via |-> "ride"]
    IN
    /\ up /\ a \in Addrs /\ First(i) /\ ~over[a]
    /\ IF pr[a] = 0 THEN start ELSE t # "launch" /\ (t # "stream" \/ Ready(a))
    /\ Ended(a) \/ t \in {"call", "waiter"} \/ Break = "IntoRunningTurn"
    /\ ~stopping[a] \/ Break = "MarkWhileStopping"
    /\ Reaches(i, t)
    /\ t = "call" => QuietRides(i) = {}
    /\ row' = [j \in Ids |->
                 IF j = i THEN [row[i] EXCEPT !.st = "sending", !.via = t, !.at = pr[a]]
                 ELSE IF j \in rides THEN [row[j] EXCEPT !.st = rode.st, !.via = rode.via, !.at = i]
                 ELSE row[j]]
    /\ hand' = hand \cup {i}
    /\ call' = IF t = "call" /\ call[i] = "waiting" THEN [call EXCEPT ![i] = "writing"] ELSE call
    /\ wrong' = wrong \cup (IF idle[a] \/ t \in {"call", "waiter"} THEN {} ELSE {"running turn"})
    /\ UNCHANGED <<claimed, wire, waiter, tx, fold, rmem, last, unsure, lost>>

\* The Inlet's screen check: a session in Blinds shows a screen it cannot
\* read, before any key goes (F-540).
SeesNothing(i) == row[i].via = "typed" /\ row[i].to \in Blinds

\* The Inlet's spell of a's pane is spent: a redraw key went since a's last
\* recognized read, in this run of the Inlet (F-548). A pane in Blinds is
\* never read again, so its spell ends only with a restart.
Redrawn(a) == \E j \in To(a) : row[j].redrawn

\* The transport hands it on: a stream line claimed for its process's FIFO,
\* a waiter of its process answered, or the Inlet's write done.
Handed(i) ==
    LET a == row[i].to IN
    /\ up /\ i \in hand /\ row[i].via \in {"stream", "waiter", "typed"} /\ ~ForStart(i)
    /\ Open(i) /\ ~SeesNothing(i)
    /\ hand' = hand \ {i}
    /\ wire' = [wire EXCEPT ![i] = @ + 1]
    /\ claimed' = IF row[i].via = "stream" THEN claimed \cup {i} ELSE claimed
    /\ waiter' = IF row[i].via = "waiter" THEN [waiter EXCEPT ![a] = 0] ELSE waiter
    /\ UNCHANGED <<row, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* launch: the start is the hand-on. The row's text is the start's prompt
\* argument, for the process p the start makes (the instancing spec starts
\* it in the same step: a new process, idle, no turn of it ended yet). A
\* stream row for a start is written into the new process's FIFO right
\* after the hold, before the start waits for the init: one step here. A
\* restart between the two leaves a process with no init, which Sessions
\* never confirms and Recoveries ends (Start.tla).
Launch(i, p) ==
    /\ up /\ i \in hand /\ ForStart(i) /\ Open(i) /\ ~row[i].unheard
    /\ hand' = hand \ {i}
    /\ wire' = [wire EXCEPT ![i] = @ + 1]
    /\ row' = [row EXCEPT ![i].at = p]
    /\ claimed' = IF row[i].via = "stream" THEN claimed \cup {i} ELSE claimed
    /\ UNCHANGED <<waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The transport refuses: nothing went out, and the mark is undone. A start
\* may be refused whatever its check read (a setup that failed, say). A
\* start whose mark's answer its caller never heard is undone too: under
\* LostMark its caller tells nothing, and the row stays in hand for good.
Refused(i) ==
    /\ up /\ i \in hand
    /\ \/ row[i].via \in {"stream", "waiter", "typed"} /\ ~ForStart(i) /\ ~Open(i)
       \/ ForStart(i) /\ (~row[i].unheard \/ Break # "LostMark")
    /\ hand' = hand \ {i}
    /\ row' = [row EXCEPT ![i] = Due(i)]
    /\ UNCHANGED <<claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The caller of a start's mark gave up on its answer (its call's timeout,
\* while Mailbox was busy) after Mailbox made the mark (F-284): it makes no
\* start, so Launch never comes for it. The caller tells Mailbox so in its
\* next call (`Mailbox.launch_lost/3`), and Mailbox takes the two in the
\* order sent, since one process sends both: that is Refused, the mark
\* undone. The caller then settles the start's rows as for any refused
\* start (EndedFirst's, by `Mailbox.ended/3`), so its next start of the
\* name finds no row sending.
MarkLost(i) ==
    /\ up /\ i \in hand /\ ForStart(i) /\ ~row[i].unheard
    /\ row' = [row EXCEPT ![i].unheard = TRUE]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* A brief marked for a start that never made a process (`at` 0) and that
\* no start will now make (out of hand: a restart took the memory of its
\* call), past the start's deadline in the code, with no agent row: nothing
\* of it went in, and nothing will, since a later start stores a brief of
\* its own. So it is ended rather than due again to an agent no start runs
\* (F-284). Another row waits for the next start, due again (SettleSeen).
\* The code knows no start comes by the deadline, or earlier by the word of
\* the mark's caller (`launch_lost/3`) for a start a restart of the whole
\* tree cut before `Sessions` took it (F-593, Delegate.tla's CutSettled);
\* the step here is the same either way.
NoStart(i) ==
    /\ up /\ row[i].st = "sending" /\ ForStart(i) /\ i \notin hand /\ row[i].at = 0
    /\ wire[i] = 0 /\ row[i].kind = "brief"
    /\ row' = [row EXCEPT ![i].st = "ended"]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The Inlet answers unknown: the keys may have gone in. The mark stays, for
\* the evidence; under UnknownUndone it is undone.
Unknown(i) ==
    /\ up /\ i \in hand /\ row[i].via = "typed" /\ Open(i) /\ ~SeesNothing(i)
    /\ hand' = hand \ {i}
    /\ wire' \in {wire, [wire EXCEPT ![i] = @ + 1]}
    /\ row' = IF Break = "UnknownUndone" THEN [row EXCEPT ![i] = Due(i)] ELSE row
    /\ UNCHANGED <<claimed, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The Inlet refuses on the screen while its turn check passes: nothing
\* went out. The mark is undone, and the row is marked `blind`, kept on the
\* row, so it is stuck (Stuck) and never typed again. Under ScreenAgain only
\* the mark is undone, and the next pass types it again.
ScreenRefused(i) ==
    /\ up /\ i \in hand /\ Open(i) /\ SeesNothing(i) /\ Redrawn(row[i].to)
    /\ hand' = hand \ {i}
    /\ row' = [row EXCEPT ![i] = [Due(i) EXCEPT !.blind = Break # "ScreenAgain"]]
    /\ UNCHANGED <<claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The Inlet's redraw, once per spell (F-548): the screen reads unrecognized
\* while the turn check passes, its key goes, and the pane still reads
\* unrecognized. The answer is unknown, `{:unknown, {:screen,
\* :unrecognized}}`, with no text sent: the mark stays, and the row settles
\* as any unknown typed row (SettleSeen: no line, due again). Its next write
\* finds the spell spent, and is ScreenRefused.
ScreenUnknown(i) ==
    /\ up /\ i \in hand /\ Open(i) /\ SeesNothing(i) /\ ~Redrawn(row[i].to)
    /\ hand' = hand \ {i}
    /\ row' = [row EXCEPT ![i].redrawn = TRUE]
    /\ UNCHANGED <<claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* After a restart, a stream row whose line is not claimed is claimed again:
\* the spool is still there, so nothing of it went in.
Reclaim(i) ==
    /\ up /\ row[i].st = "sending" /\ row[i].via = "stream" /\ i \notin hand /\ i \notin claimed
    /\ hand' = hand \cup {i}
    /\ UNCHANGED <<row, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* Claude Code takes a text handed to its process: it goes into the
\* transcript and a turn starts with it (the instancing spec starts it). A
\* stream line joins a running turn, and so does a waiter's answer, queued
\* until the turn's next tool boundary; typed keys start a turn once the
\* session's own has ended.
\* The rows riding it go in with it, all in the pick's order (F-488,
\* F-638). The turn answers each waking one as it answers the carrier; a
\* quiet one asks for no answer. A quiet row taken by itself starts a turn
\* (`quiet woke`), which only QuietWakes allows.
Take(i) ==
    LET a == row[i].to IN
    /\ wire[i] > 0 /\ pr[a] # 0 /\ (pr[a] = row[i].at \/ Break = "AnyProcess")
    /\ row[i].via \in {"stream", "waiter"} \/ idle[a]
    /\ wire' = [wire EXCEPT ![i] = @ - 1]
    /\ tx' = [tx EXCEPT ![a] = @ \o InPick(Riding(i) \cup {i})]
    /\ fold' = [j \in Ids |-> IF j = i \/ (j \in Riding(i) /\ ~row[j].quiet) THEN "turn"
                                                                         ELSE fold[j]]
    /\ last' = IF Break = "SelfReply" THEN [last EXCEPT ![a] = NoResult] ELSE last
    /\ wrong' = wrong \cup (IF pr[a] # row[i].at THEN {"other process"} ELSE {})
                      \cup (IF row[i].quiet THEN {"quiet woke"} ELSE {})
    /\ UNCHANGED <<row, hand, claimed, waiter, call, rmem, unsure, lost>>

\* stream: the replay of the line, read by the fold while its process runs.
SettleReplay(i) ==
    LET a == row[i].to IN
    /\ up /\ row[i].st = "sending" /\ row[i].via = "stream" /\ i \notin hand
    /\ InTx(i) /\ pr[a] = row[i].at
    /\ row' = [row EXCEPT ![i] = Delivered(i)]
    /\ claimed' = claimed \ {i}
    /\ UNCHANGED <<hand, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* stream: its process is gone with no replay read; the transcript decides.
\* Not there, the row is undelivered, which is final: due again, first.
SettleExit(i, has) ==
    LET a == row[i].to IN
    /\ up /\ row[i].st = "sending" /\ row[i].via = "stream" /\ i \notin hand
    /\ pr[a] # row[i].at
    /\ row' = [row EXCEPT ![i] = IF has /\ Break # "LogOnlyAtExit" THEN Delivered(i)
                                                                  ELSE DueAgain(i)]
    /\ claimed' = claimed \ {i}
    /\ wire' = [wire EXCEPT ![i] = 0]
    /\ UNCHANGED <<hand, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* waiter, typed and launch: the transcript (`has`): a waiter's take line (a
\* dequeue or a remove), a launch's user line and a typed write's user line,
\* at once, whether the turn it started has ended or not. Mailbox settles at
\* its cues, and a turn's end may show it no ended turn: the next one starts
\* first, by the app's own answer to the waiter (Continued) or a prompt. So
\* under SettleAtIdle, which waits for an ended turn as the code did before
\* F-277, a typed row stays sending for good, and every row behind it waits.
\* There, delivered; not there, due
\* again once no answer of it is on its way to a turn, or the process it was
\* for is gone (a launch whose start a restart cut never made it). The code
\* reads "on its way" by a take bound for the waiter and the typed write; a
\* launch has none, since a startup dialog holds its first turn for as long
\* as a person takes, so its prompt is on its way while its process lives.
\* LaunchBound reads a bound for it too, as the first end-to-end run's code
\* did (F-153): the bound passed while the trust dialog waited, the row was
\* due again, and the waiter gave it once more after the first turn. A row
\* to a session whose end the operator forced, once that session ended, is
\* ForceSettled's alone (F-172): unknown, as the design says, never made due
\* again by its process's end and then ended, which would say it never went in.
\* `has` is the transcript of the process the row went to. A launch's mark is
\* made before its start, so the session it names, and the offset it read,
\* may be the agent's session before: a new start writes its line in a new
\* one (F-282). OldWindow reads that window, which never shows the line; with
\* no line, the code keeps a launch row while its process lives, so the row
\* stays sending for as long as it does.
SettleSeen(i, read) ==
    LET a == row[i].to  gone == pr[a] # row[i].at
        blind == Break = "OldWindow" /\ row[i].via = "launch"
        has == read /\ ~blind
    IN
    /\ up /\ row[i].st = "sending" /\ row[i].via \in {"waiter", "typed", "launch"}
    /\ i \notin hand /\ ~(a \in forced /\ over[a])
    /\ \/ has /\ (Break # "SettleAtIdle" \/ idle[a] \/ gone \/ row[i].via # "typed")
          /\ row' = [row EXCEPT ![i] = Delivered(i)]
       \/ ~has /\ ((wire[i] = 0 /\ ~blind) \/ gone \/ Break = "SettleEarly"
                   \/ (Break = "LaunchBound" /\ row[i].via = "launch"))
          /\ row' = [row EXCEPT ![i] = DueAgain(i)]
    /\ wire' = IF gone THEN [wire EXCEPT ![i] = 0] ELSE wire
    /\ UNCHANGED <<hand, claimed, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* A row riding carrier c settles as c did (F-488), read from the table
\* alone: delivered with it; unknown with it at a forced end; due again when
\* c did not go in (due again, refused, ended by NoStart, or given up on), so
\* it rides the next carrier. Never dropped. It keeps its place against c
\* (F-638): it is first again only if it or c was, so a row that rode
\* behind a carrier whose mark was refused never goes ahead of it.
RideSettles(q) ==
    LET c == row[q].at IN
    /\ up /\ row[q].st = "sending" /\ row[q].via = "ride" /\ row[c].st # "sending"
    /\ row' = [row EXCEPT ![q] =
                 CASE row[c].st = "delivered" -> Delivered(q)
                   [] row[c].st = "unknown"   -> [row[q] EXCEPT !.st = "unknown"]
                   [] OTHER -> IF Break = "RideJumps" THEN DueAgain(q)
                               ELSE [Due(q) EXCEPT !.again = row[q].again \/ row[c].again]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* A row the typed write refused for good: in Wide (F-240), or refused on
\* its session's screen (`blind`, F-540).
Waits(i) == i \in Wide \/ row[i].blind

\* Such a row, first to its interactive addressee, whose process runs idle
\* with no waiter, waits for a waiter.
Stuck(i) ==
    LET a == row[i].to IN
    /\ up /\ Waits(i) /\ First(i) /\ a \notin Headless
    /\ pr[a] # 0 /\ Ended(a) /\ waiter[a] # pr[a]

\* The wake line: a short fixed line typed in the row's place, once per row.
\* Its mark (`woke`) is in the table, written before the keys go, so a
\* restart never types it again; `wakes` counts the lines typed (a ghost).
\* The instancing spec says whether the session took it: a turn starts, and
\* its end brings a waiter, which carries the row as any row. Under
\* WakeInMemory the mark is memory, and a restart forgets it.
Wake(i) ==
    /\ Stuck(i) /\ ~stopping[row[i].to] /\ ~row[i].woke
    /\ row' = [row EXCEPT ![i].woke = TRUE, ![i].wakes = @ + 1]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The wait bound: time is abstract, so it passes at any step the row is
\* still stuck. The row is undelivered, never due again: it was never typed
\* or read. Its sender is told by a notice of its own, under the row's key,
\* when the table has room for one, and the rows behind it go on. A waiter
\* that connects first takes it, as any row. Under WaitForever it waits
\* with no bound.
\* A headless session has no waiter to wait for, so there the row is
\* undelivered as soon as it is first and its session is ready (F-1026).
WaitBound(i) ==
    LET r == [row EXCEPT ![i].st = "undelivered"]
        to == row[i].from
        a == row[i].to
    IN
    /\ \/ Stuck(i)
       \/ up /\ i \in Wide /\ First(i) /\ a \in Headless /\ pr[a] # 0 /\ Ready(a) /\ Ended(a)
    /\ Break # "WaitForever"
    /\ row' = IF NextId \in Ids
                THEN [r EXCEPT ![NextId] =
                        [NoRow EXCEPT !.from = Framework, !.to = to, !.kind = "notice",
                                      !.re = row[i].re,
                                      !.st = IF to \in Addrs THEN "due" ELSE "kept"]]
                ELSE r
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The table r with row i's sender told that the deliver bound gave up on
\* it: an `expired` notice naming i (src), when the table has room for one.
\* It is stored under a key of its own, never in i's answer slot, so a
\* reply that comes later still lands (Answered counts no expired row).
TellExpired(i, r) ==
    LET to == row[i].from IN
    IF NextId \in Ids /\ row[i].kind \in {"msg", "brief", "resume"}
      THEN [r EXCEPT ![NextId] =
              [NoRow EXCEPT !.from = Framework, !.to = to, !.kind = "expired", !.re = row[i].re,
                            !.src = i, !.st = IF to \in Addrs THEN "due" ELSE "kept"]]
      ELSE r

\* Whether row i shows no sign of going in: no text of it on its way and
\* none in its transcript. Code reads a waiter's or a typed row's `enqueue`
\* line and its take; a text that shows neither past the take bound is
\* taken as never sent, as the take bound already does.
NoSign(i) == wire[i] = 0 /\ ~InTx(i)

\* The deliver bound (F-440): time is abstract, so it passes at any step a
\* row is still due, or still sending by a waiter or a typed write with no
\* sign of going in, whatever its addressee's turn, seat or transport. A row
\* in a hand waits for that answer. A row a call took waits for that call
\* (its deadline, its handler's end, a restart). A launch row waits while
\* its start's process lives, and once it is gone its row is due again
\* first. A stream row written to its process waits for that process. The
\* row is undelivered, final, and its sender is told. Only while no process
\* of its target runs (F-458): the target is gone, or idle with no session.
\* A row to a target that works waits for its next tool call or its turn's end, for
\* as long as the target lives. NoDeliverBound has no bound; ExpireWentIn
\* gives up on any open row, as the first build did; ExpireWorking gives up
\* while the target's process runs.
Expire(i) ==
    /\ up /\ Break # "NoDeliverBound" /\ i \notin hand
    /\ \/ row[i].st = "due" /\ ~row[i].quiet
       \/ row[i].st = "sending" /\ row[i].via \in {"waiter", "typed"} /\ NoSign(i)
       \/ Break = "ExpireWentIn" /\ row[i].st = "sending" /\ row[i].via # "call"
    /\ pr[row[i].to] = 0 \/ Break = "ExpireWorking"
    /\ row' = TellExpired(i, [row EXCEPT ![i].st = "undelivered"])
    /\ claimed' = claimed \ {i}
    /\ UNCHANGED <<hand, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The operator takes a message back (F-1099): a row still due, in no hand,
\* is withdrawn, final, in one step of the table, so a mark comes before it
\* or never. The act answers ok in this step alone. A row that is sending,
\* or in a hand, or that a call may have written, is refused: its text may be
\* in. WithdrawSending answers ok for one that is sending.
Withdraw(i) ==
    /\ up /\ row[i].kind = "msg" /\ i \notin hand /\ i \notin unsure
    /\ row[i].st = "due" \/ (Break = "WithdrawSending" /\ row[i].st = "sending")
    /\ row' = [row EXCEPT ![i].st = "withdrawn"]
    /\ claimed' = claimed \ {i}
    /\ UNCHANGED <<hand, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

-----------------------------------------------------------------------------
(* Now rows (F-458) *)

\* The now rows due to a, which a's held PostToolUse hook may take, quiet
\* or not (F-591). QuietSkipped leaves the quiet ones for a waking row.
ToolContextDue(a) ==
    {i \in To(a) : /\ i \in NowIds /\ row[i].st = "due"
                   /\ ~(row[i].quiet /\ Break = "QuietSkipped")}

\* The rows of a set, in the order of their ids.
InIdOrder(S) == [k \in 1..Cardinality(S) |-> CHOOSE i \in S : Cardinality({j \in S : j <= i}) = k]

\* The now rows to a whose hold is at `phase`: Intake's memory of its holds.
Hooked(a, phase) == {i \in To(a) : row[i].hook = phase}

\* A now row whose write is not known: a hold's plug ended after it was
\* handed the answer, or no hold settled it within Mailbox's bound. Open,
\* and settled by its marker in the transcript (MarkerSettle).
ToolContextUnknown(i) == row[i].st = "unknown" /\ row[i].via = "tool_context"

\* The take: a tool call of a's running turn, whose PostToolUse hook Intake
\* holds, takes a non-empty prefix, in id order, of the now rows due to a
\* (those that fit the answer's room). Mailbox marks them sending, via
\* tool_context, for the process that runs, and the hold keeps them. Only while no
\* row to a is in flight or unknown, so now rows keep their order. Under
\* SettleFirst they are marked delivered here, before anything is written.
ToolContextTake(a) ==
    /\ up /\ pr[a] # 0 /\ ~idle[a] /\ ~over[a]
    /\ ~\E j \in To(a) : row[j].st = "sending" \/ ToolContextUnknown(j)
    /\ \E P \in SUBSET ToolContextDue(a) :
          /\ P # {}
          /\ \A i \in P, j \in ToolContextDue(a) : j < i => j \in P
          /\ row' = [i \in Ids |-> IF i \in P
                                     THEN [row[i] EXCEPT !.st = IF Break = "SettleFirst"
                                                                  THEN "delivered" ELSE "sending",
                                                         !.via = "tool_context", !.at = pr[a],
                                                         !.hook = "held"]
                                     ELSE row[i]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The sessions whose hooks' rows go through the fold.
Folding == IF HookFolds THEN Headless ELSE {}

\* Headless: before the answer goes out, the waking rows go into the fold of
\* the turn that the hook holds, so its result is theirs (F-950).
ToolContextFold(a) ==
    LET S == Hooked(a, "held") IN
    /\ up /\ a \in Folding /\ S # {} /\ ~idle[a] /\ \A i \in S : row[i].at = pr[a]
    /\ row' = [i \in Ids |-> IF i \in S THEN [row[i] EXCEPT !.hook = "folded"] ELSE row[i]]
    /\ fold' = [i \in Ids |-> IF /\ i \in S /\ Break # "HookNotFolded"
                                 /\ ~row[i].quiet \/ Break = "QuietFolded"
                                THEN "turn" ELSE fold[i]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, rmem, last, unsure, lost, wrong>>

\* Intake hands the answer that carries them to the hold's plug.
ToolContextHand(a) ==
    LET S == Hooked(a, IF a \in Folding THEN "folded" ELSE "held") IN
    /\ up /\ S # {} /\ ~idle[a] /\ \A i \in S : row[i].at = pr[a]
    /\ row' = [i \in Ids |-> IF i \in S THEN [row[i] EXCEPT !.hook = "handed"] ELSE row[i]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The plug writes the answer into the turn the rows were taken for, which
\* the held hook holds. Claude Code adds them to the turn (`went`), or the
\* answer is lost after its write, and the ghost `lost` names them.
ToolContextWrite(a, went) ==
    LET S == Hooked(a, "handed") IN
    /\ up /\ S # {} /\ ~idle[a] /\ \A i \in S : row[i].at = pr[a]
    /\ row' = [i \in Ids |-> IF i \in S THEN [row[i] EXCEPT !.hook = "wrote"] ELSE row[i]]
    /\ tx' = IF went THEN [tx EXCEPT ![a] = @ \o InIdOrder(S)] ELSE tx
    /\ lost' = IF went THEN lost ELSE lost \cup {<<i, "hook">> : i \in S}
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, fold, rmem, last, unsure, wrong>>

\* The settle: the plug said it wrote the answer (`written`), so the rows
\* are delivered, whether they were still sending or Mailbox's bound had
\* made them unknown. The turn goes on: no turn starts, and the end of this
\* one answers them. Under ToolContextTwice the mark is lost after the write went in,
\* and the rows are due again.
ToolContextSettle(a) ==
    LET S == Hooked(a, "wrote") IN
    /\ up /\ S # {}
    /\ row' = [i \in Ids |-> IF i \in S
                               THEN IF row[i].st \notin {"sending", "unknown"}
                                      THEN [row[i] EXCEPT !.hook = "none"]
                                    ELSE IF Break = "ToolContextTwice" THEN Due(i)
                                    ELSE [row[i] EXCEPT !.st = "delivered", !.hook = "none"]
                               ELSE row[i]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* Headless: the hold is released with no answer of ours, and its turn goes
\* on, or ends, while the rows are still in the fold.
ToolContextRelease(a) ==
    LET S == Hooked(a, "held") \cup Hooked(a, "folded") IN
    /\ up /\ a \in Folding /\ S # {}
    /\ row' = [i \in Ids |-> IF i \in S THEN [row[i] EXCEPT !.hook = "released"] ELSE row[i]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

Unfolded(S) == [i \in Ids |-> IF i \in S /\ Break # "BackInFold" THEN "none" ELSE fold[i]]

\* Then they come out of the fold, with the result it may have given them.
ToolContextOut(a) ==
    LET S == Hooked(a, "released") IN
    /\ up /\ S # {}
    /\ row' = [i \in Ids |-> IF i \in S THEN [row[i] EXCEPT !.hook = "out"] ELSE row[i]]
    /\ fold' = Unfolded(S)
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, rmem, last, unsure, lost, wrong>>

\* The put back: Intake knows nothing of the answer was handed to the plug
\* (the hold released, its deadline passed, a drain, an answer that came
\* with no hold), so the rows are due again, as they were, and the next
\* ended turn's transport takes them as any row. A row no longer open
\* (under SettleFirst, delivered at the take) is left as it is. Under
\* ToolContextStuck nothing puts them back. A headless one's are out of the
\* fold first (F-950).
ToolContextPutBack(a) ==
    LET S == Hooked(a, IF a \in Folding THEN "out" ELSE "held") IN
    /\ up /\ S # {} /\ Break # "ToolContextStuck"
    /\ row' = [i \in Ids |-> IF i \notin S THEN row[i]
                             ELSE IF row[i].st \in {"sending", "unknown"} THEN Due(i)
                             ELSE [row[i] EXCEPT !.hook = "none"]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The plug ended after it was handed the answer and before it said it was
\* written: the answer went in, or not. The rows are unknown.
ToolContextPlugGone(a) ==
    LET S == Hooked(a, "handed") \cup Hooked(a, "wrote") IN
    /\ up /\ S # {}
    /\ row' = [i \in Ids |-> IF i \notin S THEN row[i]
                             ELSE IF row[i].st = "sending"
                               THEN [row[i] EXCEPT !.st = "unknown", !.hook = "none"]
                             ELSE [row[i] EXCEPT !.hook = "none"]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* A hold's steps after its take: each hold ends, whatever its turn does.
ToolContextHold(a) ==
    \/ ToolContextFold(a) \/ ToolContextHand(a)
    \/ (\E went \in BOOLEAN : ToolContextWrite(a, went))
    \/ ToolContextSettle(a) \/ ToolContextRelease(a) \/ ToolContextOut(a)
    \/ ToolContextPutBack(a) \/ ToolContextPlugGone(a)

\* Mailbox's bound: a now row still sending that no hold settles. The
\* bound is past the hold's deadline, so no hold still holds the rows
\* before it handed their answer; one that handed it may still settle them.
\* That covers a take Mailbox answered after Intake gave up on the call,
\* and a restart of Intake, of Mailbox or of both. Under ToolContextStuck
\* nothing bounds the row.
ToolContextTimeout(i) ==
    /\ up /\ row[i].st = "sending" /\ row[i].via = "tool_context"
    /\ row[i].hook \notin {"held", "folded", "released", "out"}
    /\ Break # "ToolContextStuck"
    /\ row' = [row EXCEPT ![i].st = "unknown"]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The marker settle: an unknown now row whose `[delivery <uuid>]` is in
\* its addressee's transcript is delivered. With no marker it is due again,
\* first, once no write of it can still come: its turn has ended (or its
\* process is gone), and a held hook holds its turn; or no hold carries it
\* (`hook` none: its plug is gone, or Intake restarted), so a turn that
\* works for ever still gets it (F-458). The code reads the second only
\* past the hook's own timeout and a line's latency. Under UnknownUnread the
\* row is due again once its turn ended, its transcript unread. A headless
\* one's is out of the fold first (MarkerOut, F-950).
NoWriteComes(i) ==
    LET a == row[i].to IN idle[a] \/ pr[a] # row[i].at \/ row[i].hook = "none"

MarkerOut(i) ==
    /\ up /\ ToolContextUnknown(i) /\ row[i].to \in Folding
    /\ ~InTx(i) /\ NoWriteComes(i) /\ fold[i] # "none" /\ Break # "BackInFold"
    /\ fold' = Unfolded({i})
    /\ UNCHANGED <<row, hand, claimed, wire, waiter, call, tx, rmem, last, unsure, lost, wrong>>

MarkerSettle(i) ==
    /\ up /\ ToolContextUnknown(i)
    /\ IF InTx(i) /\ Break # "UnknownUnread"
         THEN row' = [row EXCEPT ![i].st = "delivered"]
         ELSE /\ NoWriteComes(i)
              /\ row[i].to \in Folding => fold[i] = "none" \/ Break = "BackInFold"
              /\ row' = [row EXCEPT ![i] = DueAgain(i)]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* Intake's holds end, and their plugs with them. A plug handed an answer
\* with now rows wrote it before it ended, or not (W, its addressees): one
\* answer carries every row of its take, so they went in together (F-950).
HooksEnd ==
    LET S(a) == {i \in Hooked(a, "handed") : row[i].at = pr[a] /\ ~idle[a]} IN
    \E W \in SUBSET {a \in Addrs : S(a) # {}} :
        tx' = [a \in Addrs |-> IF a \in W THEN tx[a] \o InIdOrder(S(a)) ELSE tx[a]]

\* Intake restarts alone. The rows stay sending: Mailbox's bound makes them
\* unknown.
IntakeRestart ==
    /\ up /\ restarts < MaxRestarts /\ NowIds # {}
    /\ restarts' = restarts + 1
    /\ HooksEnd
    /\ row' = [i \in Ids |-> [row[i] EXCEPT !.hook = "none"]]
    /\ UNCHANGED <<avars, hand, claimed, wire, waiter, call, fold, rmem, last, unsure, lost, wrong,
                   lives, ends, prompts, stops, readAt, forced, fcall, shell>>

\* Mailbox restarts alone, while no other transport's hand-on or call is
\* under way (those are Restart's). Mailbox keeps nothing of a now row in
\* memory: its rows and Intake's holds stay as they are. Its pass's reader
\* ends with it (MailboxDies).
MailboxRestart ==
    /\ up /\ restarts < MaxRestarts /\ NowIds # {}
    /\ hand = {} /\ \A i \in Ids : call[i] \in {"none", "timedout", "done"}
    /\ restarts' = restarts + 1 /\ rmem' = {}
    /\ UNCHANGED <<avars, row, hand, claimed, wire, waiter, call, tx, fold, last, unsure, lost,
                   wrong, lives, ends, prompts, stops, readAt, forced, fcall, shell>>

-----------------------------------------------------------------------------
(* The call transport: a run_delegate that waits on a row *)

callOthers == <<claimed, wire, waiter, fold, rmem, last, wrong>>

\* The agent calls run_delegate, in a turn (the instancing spec's guard).
CallWaits(i) ==
    /\ up /\ i \in Awaited /\ call[i] = "none"
    /\ call' = [call EXCEPT ![i] = "waiting"]
    /\ UNCHANGED <<row, hand, tx, unsure, lost, callOthers>>

\* The call's deadline: it answers the timeout, and the row goes another way.
Deadline(i) ==
    /\ up /\ call[i] = "waiting"
    /\ call' = [call EXCEPT ![i] = "timedout"]
    /\ UNCHANGED <<row, hand, tx, unsure, lost, callOthers>>

\* The endpoint writes the answer. The agent has it while the calling
\* process runs; the write fails on a reset connection; or it succeeds to a
\* client that had gone, its process ended or, under ClientLeaves, given up.
Written(i) ==
    LET a == row[i].to  runs == pr[a] = row[i].at IN
    /\ call[i] = "writing"
    /\ \/ /\ runs
          /\ call' = [call EXCEPT ![i] = "wrote"]
          /\ tx' = [tx EXCEPT ![a] = Append(@, i)]
          /\ UNCHANGED lost
       \/ /\ call' = [call EXCEPT ![i] = "failed"]
          /\ UNCHANGED <<tx, lost>>
       \/ /\ ~runs \/ ClientLeaves
          /\ call' = [call EXCEPT ![i] = "wrote"]
          /\ lost' = lost \cup {<<i, IF runs THEN "left" ELSE "gone">>}
          /\ UNCHANGED tx
    /\ UNCHANGED <<row, hand, unsure, callOthers>>

\* The handler tells the outcome: delivered when the write succeeded and the
\* calling process still runs after it; due again otherwise.
Told(i) ==
    LET a == row[i].to
        ok == \/ call[i] = "wrote" /\ (pr[a] = row[i].at \/ Break = "CallerNotChecked")
              \/ Break = "AnsweredOnFailure"
    IN
    /\ up /\ i \in hand /\ row[i].via = "call" /\ call[i] \in {"wrote", "failed"}
    /\ hand' = hand \ {i}
    /\ call' = [call EXCEPT ![i] = "done"]
    /\ row' = [row EXCEPT ![i] = IF ok THEN Delivered(i) ELSE DueAgain(i)]
    /\ unsure' = IF ~ok /\ call[i] = "wrote" THEN unsure \cup {i} ELSE unsure
    /\ UNCHANGED <<tx, lost, callOthers>>

\* The handler that waits ends, at any step of its call.
CallerEnds(i) ==
    /\ call[i] \in {"waiting", "writing", "wrote", "failed"}
    /\ call' = [call EXCEPT ![i] = "gone"]
    /\ UNCHANGED <<row, hand, tx, unsure, lost, callOthers>>

\* Mailbox watches the handler from the take: at its end the row is due
\* again, and its write may have reached the agent.
CallerSeen(i) ==
    /\ up /\ Break # "NoCallerWatch"
    /\ call[i] = "gone" /\ i \in hand /\ row[i].via = "call" /\ row[i].st = "sending"
    /\ hand' = hand \ {i}
    /\ call' = [call EXCEPT ![i] = "done"]
    /\ row' = [row EXCEPT ![i] = DueAgain(i)]
    /\ unsure' = unsure \cup {i}
    /\ UNCHANGED <<tx, lost, callOthers>>

\* A restart ended the call it was taken for: due again, for the waiter.
SettleCut(i) ==
    /\ up /\ Break # "NoRestartHold"
    /\ row[i].st = "sending" /\ row[i].via = "call" /\ i \notin hand
    /\ row' = [row EXCEPT ![i] = DueAgain(i)]
    /\ UNCHANGED <<hand, call, tx, unsure, lost, callOthers>>

-----------------------------------------------------------------------------
(* The waiter, the fold, a restart and a session's end *)

\* A turn's end starts the session's next waiter, which connects: never
\* before a turn of the process has ended. A session in Shells has none.
Connects(a) ==
    /\ up /\ a \notin Headless /\ a \notin Shells /\ pr[a] # 0 /\ idle[a] /\ turned[a] /\ waiter[a] # pr[a]
    /\ waiter' = [waiter EXCEPT ![a] = pr[a]]
    /\ UNCHANGED <<row, hand, claimed, wire, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* Alone: the app answers a's waiter itself, as an app's own Stop answer
\* that blocks does, and the turn goes on at once (F-277). Unbounded, so a
\* turn's end may never be read ended for as long as the app answers so.
Continued(a) ==
    /\ Continues /\ up /\ a \notin Headless /\ pr[a] # 0 /\ idle[a] /\ waiter[a] = pr[a]
    /\ idle' = [idle EXCEPT ![a] = FALSE] /\ waiter' = [waiter EXCEPT ![a] = 0]
    /\ UNCHANGED <<up, pr, stopping, over, turned, alone>>
    /\ UNCHANGED <<row, hand, claimed, wire, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* The waiter's own deadline, or its program gone.
WaiterEnds(a) ==
    /\ waiter[a] # 0
    /\ waiter' = [waiter EXCEPT ![a] = 0]
    /\ UNCHANGED <<row, hand, claimed, wire, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* a's turn ends with a result, which names the rows whose turn it was.
Result(a) ==
    /\ fold' = [i \in Ids |-> IF i \notin InTurn(a) THEN fold[i]
                              ELSE IF /\ Break = "HookTakesReport" /\ row[i].via # "tool_context"
                                      /\ \E j \in InTurn(a) : row[j].via = "tool_context"
                                THEN "none" ELSE "result"]
    /\ last' = IF Break = "SelfReply"
                 THEN [last EXCEPT ![a] = IF InTurn(a) = {} THEN OwnTurn
                                                            ELSE CHOOSE i \in InTurn(a) : TRUE]
                 ELSE last
    /\ UNCHANGED <<row, hand, claimed, wire, waiter, call, tx, rmem, unsure, lost, wrong>>

\* a's process ends: a turn it ran has no result, and never will; its
\* waiter's connection closes with it. A stop's SIGTERM (`term`) that cuts
\* a turn a row started has cut a delivery, but for a row the deliver bound
\* gave up on: its sender was told it is undelivered (F-440).
Exited(a, term) ==
    /\ fold' = [i \in Ids |-> IF i \in InTurn(a) THEN "exited" ELSE fold[i]]
    /\ waiter' = [waiter EXCEPT ![a] = 0]
    /\ wrong' = wrong \cup (IF term /\ InTurn(a) # {} THEN {"cut"} ELSE {})
    /\ UNCHANGED <<row, hand, claimed, wire, call, tx, rmem, last, unsure, lost>>

\* What a restart does to Mailbox: its memory goes, the waiters' and the
\* calls' connections end with the node. Intake's holds end with it, and a
\* plug handed an answer with now rows wrote it before it ended, or not (`Written`);
\* the rows stay sending, for Mailbox's bound. Under RedeliverAfterRestart a
\* row a restart left sending by waiter or typed is made due again, unread;
\* under WakeInMemory a wake line's mark is forgotten. The Inlet's spells
\* are its memory, and go with it (F-548).
Restart ==
    LET forgot == [i \in Ids |-> [row[i] EXCEPT !.redrawn = FALSE]]
        kept == IF Break = "RedeliverAfterRestart"
                  THEN [i \in Ids |-> IF row[i].st = "sending"
                                           /\ row[i].via \in {"waiter", "typed", "launch"}
                                        THEN [DueAgain(i) EXCEPT !.redrawn = FALSE]
                                        ELSE forgot[i]]
                  ELSE IF Break = "WakeInMemory"
                  THEN [i \in Ids |-> [forgot[i] EXCEPT !.woke = FALSE]]
                  ELSE forgot
    IN
    /\ hand' = {}
    /\ waiter' = [a \in Addrs |-> 0]
    /\ call' = [i \in Ids |-> IF call[i] \in {"none", "timedout", "done"} THEN call[i] ELSE "done"]
    /\ unsure' = unsure \cup {i \in Ids : call[i] \in {"wrote", "gone"} /\ row[i].via = "call"
                                          /\ row[i].st = "sending"}
    /\ rmem' = {}
    /\ IF NowIds = {} THEN UNCHANGED tx ELSE HooksEnd
    /\ row' = IF NowIds = {} THEN kept ELSE [i \in Ids |-> [kept[i] EXCEPT !.hook = "none"]]
    /\ UNCHANGED <<claimed, wire, fold, last, lost, wrong>>

\* What a restart of a's agent process does to Mailbox (B4): the hand of a
\* row to a under way there is cut, and answers {:unknown, :restarted}. Its
\* write went out before the crash, or not (`went`): a stream line claimed, a
\* waiter answered, keys typed, each only while the hand-on was possible; a
\* launch's start that was made is Launch's step, and one not made made no
\* process. Either way the mark is kept, for the evidence. One row at most
\* is in flight to a. Under AgentCutUndoes the cut row is due again.
AgentCut(a, went) ==
    LET cut == {i \in hand : row[i].to = a /\ row[i].via \notin {"call", "tool_context"}}
        out == IF went
                 THEN {i \in cut : row[i].via \in {"stream", "waiter", "typed"} /\ ~ForStart(i)
                                   /\ Open(i)}
                 ELSE {}
    IN
    /\ hand' = hand \ cut
    /\ wire' = [i \in Ids |-> IF i \in out THEN wire[i] + 1 ELSE wire[i]]
    /\ claimed' = claimed \cup {i \in out : row[i].via = "stream"}
    /\ waiter' = IF \E i \in out : row[i].via = "waiter" THEN [waiter EXCEPT ![a] = 0] ELSE waiter
    /\ row' = IF Break = "AgentCutUndoes"
                THEN [i \in Ids |-> IF i \in cut THEN DueAgain(i) ELSE row[i]]
                ELSE row
    /\ UNCHANGED <<call, tx, fold, rmem, last, unsure, lost, wrong>>

\* A due row to a session that ended for good is marked ended: it never went
\* in. Under EndedUnsettled a row still sending is marked too.
EndedFirst(i) ==
    /\ up /\ Break # "NoEndedMark"
    /\ row[i].to \in Addrs /\ over[row[i].to]
    /\ \/ row[i].st = "due"
       \/ Break = "EndedUnsettled" /\ row[i].st = "sending" /\ i \notin hand
    /\ row' = [row EXCEPT ![i].st = "ended"]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

\* A row still sending to a session whose end the operator forced (F-170),
\* once that session ended for good: its text may or may not have gone in,
\* and no evidence will come that Mailbox would read for it. It settles
\* unknown, with reason ended_while_sending: never due again, never
\* delivered. A hand of it still under way answers into nothing.
\* ForceEnded settles it ended, which says it never went in. It is Mailbox's
\* own step, at any settle, read from the forced end's row in Acts (F-172),
\* so a restart between the end and the operator's call leaves nothing
\* sending; under SettleInCall only the call settles, and a restart cuts it.
ForceSettled(i) ==
    /\ up /\ row[i].st = "sending" /\ row[i].to \in forced /\ over[row[i].to]
    /\ Break = "SettleInCall" => row[i].to \in fcall
    /\ row' = [row EXCEPT ![i].st = IF Break = "ForceEnded" THEN "ended" ELSE "unknown"]
    /\ hand' = hand \ {i}
    /\ UNCHANGED <<claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

-----------------------------------------------------------------------------
(* Alone: the settle pass (F-289) *)

\* A launch row of a brief: `Delegates` reads the turn it started and stores
\* its report under the brief's key. A resume settles by its window alone.
Reported(i) == row[i].via = "launch" /\ row[i].kind = "brief"

NoEv == [read |-> FALSE, r |-> NoRow, has |-> FALSE, gone |-> FALSE, quiet |-> FALSE,
         ended |-> FALSE, took |-> FALSE]

\* The pass's reader reads i's evidence: whether its line is in the
\* transcript, whether the process it went to is gone, whether nothing of
\* it is on its way to a turn (the take bound passed), and whether its
\* addressee's end was forced and is over (Acts, Sessions). Under
\* ReadInMailbox the read is Mailbox's own step, so a call waiting then
\* waits through it. A stream row's evidence is the fold while its process
\* runs: whatever the fold has of it reads as in (F-950). A launch row's window may miss its line (`stale`,
\* F-440); its turn, read apart from the window, does not (`took`).
Read(i) ==
    LET a == row[i].to IN
    /\ up /\ row[i].st = "sending" /\ row[i].via \in {"stream", "waiter", "typed", "launch"}
    /\ i \notin hand /\ ~ev[i].read
    /\ \E stale \in IF Reported(i) THEN BOOLEAN ELSE {FALSE} :
          ev' = [ev EXCEPT ![i] = [read |-> TRUE, r |-> row[i],
                                   has |-> IF HookFolds /\ row[i].via = "stream" /\ pr[a] = row[i].at
                                             THEN fold[i] # "none" ELSE InTx(i) /\ ~stale,
                                   gone |-> pr[a] # row[i].at, quiet |-> wire[i] = 0,
                                   ended |-> a \in forced /\ over[a],
                                   took |-> fold[i] \in {"result", "exited"}
                                            /\ Reported(i) /\ Break # "WindowOnly"]]
    /\ late' = (late \/ (asks /\ Break = "ReadInMailbox"))
    /\ UNCHANGED <<avars, dvars, alone, asks>>

\* What evidence e decides for the row it was read of: SettleReplay's,
\* SettleExit's and SettleSeen's rules on the values read, and `ended`,
\* whether its addressee's end was forced and is over.
Decision(i, e, ended) ==
    LET a == e.r.to
        blind == Break = "OldWindow" /\ e.r.via = "launch"
        has == (e.has \/ (e.r.via = "launch" /\ e.took)) /\ ~blind
        \* A brief's launch row a process took may be read through a stale
        \* window: quiet is no evidence that it never went in (F-440).
        stale == e.r.via = "launch" /\ e.r.kind = "brief" /\ e.r.at # 0
    IN
    IF e.r.via = "stream"
      THEN IF ~e.gone THEN IF e.has THEN "delivered" ELSE "keep"
           ELSE IF e.has /\ Break # "LogOnlyAtExit" THEN "delivered" ELSE "again"
    ELSE IF ended THEN "keep"
    ELSE IF has /\ (Break # "SettleAtIdle" \/ idle[a] \/ e.gone \/ e.r.via # "typed")
      THEN "delivered"
    ELSE IF ~has /\ ((e.quiet /\ ~blind /\ ~stale) \/ e.gone \/ Break = "SettleEarly"
                     \/ (Break = "LaunchBound" /\ e.r.via = "launch"))
      THEN "again"
    ELSE "keep"

\* Mailbox applies the read, in a step of its own, to the row as it was
\* read with no hand of it under way, its addressee's forced end read again
\* (Mailbox's own ForceSettled goes first); else it decides nothing, and the
\* next pass reads the row again. StaleEvidence applies what was read alone
\* to the row as it is now.
Apply(i) ==
    LET e == ev[i]
        d == CASE Break = "StaleEvidence"           -> Decision(i, e, e.ended)
               [] e.r = row[i] /\ i \notin hand      -> Decision(i, e, e.r.to \in forced
                                                                       /\ over[e.r.to])
               [] OTHER                              -> "keep"
    IN
    /\ up /\ e.read
    /\ ev' = [ev EXCEPT ![i] = NoEv]
    /\ row' = CASE d = "delivered" -> [row EXCEPT ![i] = Delivered(i)]
                [] d = "again"     -> [row EXCEPT ![i] = DueAgain(i)]
                [] OTHER           -> row
    /\ claimed' = IF d # "keep" /\ e.r.via = "stream" THEN claimed \ {i} ELSE claimed
    /\ wire' = IF d # "keep" /\ e.gone THEN [wire EXCEPT ![i] = 0] ELSE wire
    /\ UNCHANGED <<hand, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>
    /\ UNCHANGED <<avars, alone, asks, late>>

\* A call to Mailbox (a message, a launch, an end): Mailbox answers it in a
\* step of its own, which writes only its table.
CallIn ==
    /\ up /\ ~asks /\ asks' = TRUE
    /\ UNCHANGED <<avars, dvars, alone, ev, late>>

CallOut ==
    /\ asks /\ asks' = FALSE
    /\ UNCHANGED <<avars, dvars, alone, ev, late>>

-----------------------------------------------------------------------------
(* Replies and notices, one per key; a resumed process's row to go on *)

\* The result Mailbox takes as row i's reply: the one the fold keeps on i.
\* SelfReply reads the last result since i went in, whatever it names.
ReplySource(i) ==
    IF Break = "SelfReply"
      THEN IF LastIn(row[i].to) = i THEN last[row[i].to] ELSE NoResult
      ELSE IF fold[i] = "result" THEN i ELSE NoResult

Answerable(i) ==
    /\ up /\ row[i].to \in Headless /\ row[i].st = "delivered"
    /\ row[i].kind \in {"msg", "brief", "resume"}
    /\ NextId \in Ids

answerOthers == <<hand, claimed, wire, waiter, call, tx, fold, last, unsure, lost, wrong>>

\* The reply: from the session to the row's sender, under the row's key.
ReplyStored(i) ==
    LET src == ReplySource(i) IN
    /\ Answerable(i) /\ src # NoResult
    /\ IF Break = "ReplyInMemory" THEN i \notin rmem ELSE Answered(row[i].re) = {}
    /\ StoreRow(NextId, row[i].to, row[row[i].re].from, "reply", row[i].re, src)
    /\ rmem' = IF Break = "ReplyInMemory" THEN rmem \cup {i} ELSE rmem
    /\ UNCHANGED answerOthers

\* The process ended in i's turn with no result: the framework's notice,
\* under the same key. ReplyAndNotice reads the process's end after i, not
\* the fold, and checks only for a notice.
NoticeStored(i) ==
    LET a == row[i].to IN
    /\ Answerable(i) /\ Break # "NoNotice" /\ row[i].kind \in {"msg", "resume"}
    /\ IF Break = "ReplyAndNotice"
         THEN /\ pr[a] # row[i].at /\ LastIn(a) = i /\ fold[i] # "turn"
              /\ ~\E j \in Answered(row[i].re) : row[j].kind = "notice"
         ELSE fold[i] = "exited" /\ Answered(row[i].re) = {}
    /\ StoreRow(NextId, Framework, row[row[i].re].from, "notice", row[i].re, NoResult)
    /\ UNCHANGED <<rmem>> /\ UNCHANGED answerOthers

\* A brief whose turn its process's end cut: the resumed process gets a row
\* to go on, under the brief's key, so its result is the report.
GoOn(i) ==
    LET a == row[i].to IN
    /\ Answerable(i) /\ row[i].kind = "brief" /\ fold[i] = "exited"
    /\ pr[a] # 0 \/ (a \in Launched /\ ~over[a])
    /\ ~\E j \in To(a) : row[j].kind = "resume" /\ row[j].re = row[i].re
    /\ Answered(row[i].re) = {}
    /\ StoreRow(NextId, Framework, a, "resume",
                IF Break = "ResumeOwnKey" THEN NextId ELSE row[i].re, NoResult)
    /\ UNCHANGED <<rmem>> /\ UNCHANGED answerOthers

-----------------------------------------------------------------------------
(* Alone: senders, sessions, Sessions' stop, restarts *)

Init ==
    /\ up = TRUE /\ restarts = 0
    /\ pr = [a \in Addrs |-> IF a \in Launched THEN 0 ELSE 1]
    /\ lives = [a \in Addrs |-> IF a \in Launched THEN 0 ELSE 1]
    /\ idle = [a \in Addrs |-> TRUE] /\ stopping = [a \in Addrs |-> FALSE]
    /\ over = [a \in Addrs |-> FALSE] /\ turned = [a \in Addrs |-> FALSE]
    /\ ends = 0 /\ prompts = 0 /\ stops = 0 /\ readAt = [a \in Addrs |-> 0] /\ forced = {}
    /\ fcall = {} /\ shell = [a \in Addrs |-> FALSE]
    /\ row = [i \in Ids |-> NoRow] /\ hand = {} /\ claimed = {}
    /\ wire = [i \in Ids |-> 0] /\ waiter = [a \in Addrs |-> 0]
    /\ call = [i \in Ids |-> "none"]
    /\ tx = [a \in Addrs |-> <<>>] /\ fold = [i \in Ids |-> "none"]
    /\ rmem = {} /\ last = [a \in Addrs |-> NoResult]
    /\ unsure = {} /\ lost = {} /\ wrong = {}
    /\ ev = [i \in Ids |-> NoEv] /\ asks = FALSE /\ late = FALSE

Mailbox(A) == A /\ UNCHANGED <<avars, alone>>

\* A sender stores a row; the first to a headless session is its brief. A
\* message may be quiet (F-488), a brief never. A quiet row may be a now row
\* (F-591): a tool call's context takes it, and else a waking row carries it.
Sends(i, s, a) ==
    LET kind == IF a \in Headless \cup Launched /\ To(a) = {} THEN "brief" ELSE "msg" IN
    /\ i <= MaxSent /\ ~over[a]
    /\ up /\ row[i].st = "none" /\ i = NextId
    /\ \E quiet \in IF Quiets /\ kind = "msg" THEN BOOLEAN ELSE {FALSE} :
          row' = [row EXCEPT ![i] = [NoRow EXCEPT !.from = s, !.to = a, !.kind = kind, !.re = i,
                                                  !.src = NoResult, !.st = "due",
                                                  !.quiet = quiet]]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>
    /\ UNCHANGED <<avars, alone>>

\* A take starts a turn; a call's write goes into the turn that called.
\* The wake line goes in, and the session takes it (a turn starts) or not.
\* A session in Blinds refuses it on its screen, as it refused the row.
Woken(i, took) ==
    /\ Wake(i) /\ (took => row[i].to \notin Blinds)
    /\ idle' = IF took THEN [idle EXCEPT ![row[i].to] = FALSE] ELSE idle
    /\ UNCHANGED <<up, pr, stopping, over, turned, alone>>

Takes(i) == Take(i) /\ idle' = [idle EXCEPT ![row[i].to] = FALSE]
            /\ UNCHANGED <<up, pr, stopping, over, turned, alone>>

Prompted(a) ==
    /\ a \notin Headless /\ pr[a] # 0 /\ idle[a] /\ prompts < MaxPrompts
    /\ idle' = [idle EXCEPT ![a] = FALSE] /\ prompts' = prompts + 1
    /\ UNCHANGED <<up, pr, stopping, over, turned, dvars, restarts, lives, ends, stops, readAt,
                   forced, fcall, shell>>

SelfStarts(a) ==
    /\ SelfTurns /\ a \in Headless /\ pr[a] # 0 /\ idle[a]
    /\ idle' = [idle EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<up, pr, stopping, over, turned, dvars, alone>>

\* A turn of a session in Shells may end with a background command it
\* started still running (`bg`): its session file then says `shell`. A
\* held PostToolUse hook holds its turn until its answer is written.
TurnEnds(a) ==
    /\ pr[a] # 0 /\ ~idle[a]
    /\ Hooked(a, "held") \cup Hooked(a, "folded") \cup Hooked(a, "handed") = {}
    /\ idle' = [idle EXCEPT ![a] = TRUE] /\ turned' = [turned EXCEPT ![a] = TRUE] /\ Result(a)
    /\ \E bg \in IF a \in Shells THEN BOOLEAN ELSE {FALSE} :
          shell' = [shell EXCEPT ![a] = @ \/ bg]
    /\ UNCHANGED <<up, pr, stopping, over, restarts, lives, ends, prompts, stops, readAt, forced,
                   fcall>>

\* a's background command ends, or never does (no fairness: a bare `cat` on
\* stdin runs until its process ends).
ShellEnds(a) ==
    /\ shell[a] /\ shell' = [shell EXCEPT ![a] = FALSE]
    /\ UNCHANGED <<avars, dvars, restarts, lives, ends, prompts, stops, readAt, forced, fcall>>

\* The process ends, by itself (Ends) or by the stop's SIGTERM (Term), and
\* its background commands with it.
ProcEnds(a, term) ==
    /\ pr' = [pr EXCEPT ![a] = 0] /\ idle' = [idle EXCEPT ![a] = TRUE]
    /\ turned' = [turned EXCEPT ![a] = FALSE] /\ shell' = [shell EXCEPT ![a] = FALSE]
    /\ readAt' = [readAt EXCEPT ![a] = 0] /\ Exited(a, term)

Ends(a) ==
    /\ pr[a] # 0 /\ ends < MaxEnds /\ ends' = ends + 1 /\ ProcEnds(a, FALSE)
    /\ UNCHANGED <<up, stopping, over, restarts, lives, prompts, stops, forced, fcall>>

\* Sessions starts a new process of the session, its turn not begun. A
\* launched session starts only by a launch, which carries its first row.
NewProcess(a) ==
    /\ lives' = [lives EXCEPT ![a] = @ + 1] /\ pr' = [pr EXCEPT ![a] = lives[a] + 1]
    /\ idle' = [idle EXCEPT ![a] = TRUE] /\ stopping' = [stopping EXCEPT ![a] = FALSE]
    /\ turned' = [turned EXCEPT ![a] = FALSE] /\ shell' = [shell EXCEPT ![a] = FALSE]

\* A launched session starts only with its first row; under BriefAfterInit
\* a headless one starts bare.
Resumed(a) ==
    /\ up /\ pr[a] = 0 /\ ~over[a]
    /\ a \notin Launched \/ (a \in Headless /\ Break = "BriefAfterInit")
    /\ NewProcess(a)
    /\ UNCHANGED <<up, over, dvars, restarts, ends, prompts, stops, readAt, forced, fcall>>

Launches(i) ==
    LET a == row[i].to IN
    /\ a \in Addrs /\ Launch(i, lives[a] + 1) /\ NewProcess(a)
    /\ UNCHANGED <<up, over, restarts, ends, prompts, stops, readAt, forced, fcall>>

\* The stop: the row says stopping first; the idle read waits until the
\* turn has ended and no row to the session is sending; then the SIGTERM,
\* a step of its own, which cuts a turn a prompt started in between.
StopAsked(a) ==
    /\ up /\ pr[a] # 0 /\ ~stopping[a] /\ stops < MaxStops
    /\ stopping' = [stopping EXCEPT ![a] = TRUE] /\ stops' = stops + 1
    /\ UNCHANGED <<up, pr, idle, over, turned, dvars, restarts, lives, ends, prompts, readAt,
                   forced, fcall, shell>>

\* The stop's idle read reads `shell` as running, not as Ended does: its
\* SIGTERM would end the background command (F-142; Move.tla's NothingLost).
IdleRead(a) ==
    /\ up /\ stopping[a] /\ pr[a] # 0 /\ idle[a] /\ ~shell[a] /\ readAt[a] = 0
    /\ Break = "StopWhileSending" \/ ~\E i \in To(a) : row[i].st = "sending"
    /\ readAt' = [readAt EXCEPT ![a] = pr[a]]
    /\ UNCHANGED <<avars, dvars, restarts, lives, ends, prompts, stops, forced, fcall, shell>>

Term(a) ==
    /\ readAt[a] # 0 /\ readAt[a] = pr[a] /\ ProcEnds(a, TRUE)
    /\ UNCHANGED <<up, stopping, over, restarts, lives, ends, prompts, stops, forced, fcall>>

\* The operator's forced end (F-170): a stop that does not wait for the rows
\* sending to the session. Once its turn has ended, or none ever began (a
\* new process is idle until it takes its first row: a session that is not
\* logged in never takes it), its process ends by SIGTERM and the session
\* ends for good, in one step. The rows still sending to it settle unknown
\* (ForceSettled). A turn not ended is one that stands at a dialog (F-1092):
\* StopClaim.tla holds that no other is ended so.
ForcedEnd(a) ==
    /\ up /\ a \notin Headless /\ stopping[a] /\ pr[a] # 0 /\ (idle[a] => ~shell[a])
    /\ over' =[over EXCEPT ![a] = TRUE] /\ forced' = forced \cup {a}
    /\ fcall' = fcall \cup {a}
    /\ ProcEnds(a, FALSE)
    /\ UNCHANGED <<up, stopping, restarts, lives, ends, prompts, stops>>

\* A headless session ends for good (a delegate's end): rows still due to
\* it are marked ended; one in flight is settled first.
Over(a) ==
    /\ up /\ a \in Headless /\ ~over[a] /\ pr[a] # 0
    /\ over' = [over EXCEPT ![a] = TRUE] /\ ProcEnds(a, FALSE)
    /\ UNCHANGED <<up, stopping, restarts, lives, ends, prompts, stops, forced, fcall>>

FrameworkDies ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1 /\ readAt' = [a \in Addrs |-> 0]
    /\ Restart /\ fcall' = {}
    /\ UNCHANGED <<pr, idle, stopping, over, turned, lives, ends, prompts, stops, forced, shell>>

FrameworkStarts ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<pr, idle, stopping, over, turned, dvars, alone>>

\* a's agent process crashes and its supervisor starts it again, in one step
\* (nothing reads its memory in between): the hand under way to a is cut,
\* and the stop's idle read made there is lost; its row and process stay.
AgentRestart(a) ==
    /\ up /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1 /\ readAt' = [readAt EXCEPT ![a] = 0]
    /\ \E went \in BOOLEAN : AgentCut(a, went)
    /\ UNCHANGED <<up, pr, idle, stopping, over, turned, lives, ends, prompts, stops, forced, fcall,
                   shell>>

\* The agent calls run_delegate in a turn, on a row stored for it.
CallMade(i) ==
    /\ row[i].st \in {"due", "sending"} /\ row[i].to \notin Headless
    /\ pr[row[i].to] # 0 /\ ~idle[row[i].to]
    /\ Mailbox(CallWaits(i))

\* The pass's reader and its calls end with the node.
Dies == FrameworkDies /\ ev' = [i \in Ids |-> NoEv] /\ asks' = FALSE /\ UNCHANGED late
MailboxDies == MailboxRestart /\ ev' = [i \in Ids |-> NoEv] /\ asks' = FALSE /\ UNCHANGED late

\* Every step but the pass's, which leave the pass's variables as they are.
Kept(A) == A /\ UNCHANGED pvars

Steps ==
    \/ FrameworkStarts
    \/ \E a \in Addrs : \/ Prompted(a) \/ SelfStarts(a) \/ TurnEnds(a) \/ Ends(a)
                        \/ Resumed(a) \/ StopAsked(a) \/ IdleRead(a) \/ Term(a) \/ Over(a)
                        \/ ForcedEnd(a) \/ Continued(a) \/ ShellEnds(a)
                        \/ Mailbox(Connects(a)) \/ Mailbox(WaiterEnds(a))
                        \/ AgentRestart(a)
                        \/ Mailbox(ToolContextTake(a) \/ ToolContextHand(a) \/ ToolContextSettle(a) \/ ToolContextPutBack(a)
                                   \/ ToolContextPlugGone(a))
                        \/ Mailbox(ToolContextFold(a) \/ ToolContextRelease(a) \/ ToolContextOut(a))
                        \/ \E went \in BOOLEAN : Mailbox(ToolContextWrite(a, went))
    \/ \E i \in Ids : \/ \E s \in Senders, a \in Addrs : Sends(i, s, a)
                      \/ \E t \in Transports : Mailbox(Mark(i, t))
                      \/ Mailbox(Handed(i) \/ Refused(i) \/ Unknown(i) \/ Reclaim(i))
                      \/ Mailbox(ScreenRefused(i) \/ ScreenUnknown(i))
                      \/ Mailbox(MarkLost(i) \/ NoStart(i))
                      \/ Launches(i)
                      \/ Takes(i)
                      \/ CallMade(i)
                      \/ Mailbox(Deadline(i) \/ Written(i) \/ Told(i) \/ CallerEnds(i)
                                 \/ CallerSeen(i) \/ SettleCut(i))
                      \/ Mailbox(EndedFirst(i)) \/ Mailbox(ForceSettled(i))
                      \/ Mailbox(ReplyStored(i) \/ NoticeStored(i) \/ GoOn(i))
                      \/ Mailbox(WaitBound(i)) \/ \E took \in BOOLEAN : Woken(i, took)
                      \/ Mailbox(ToolContextTimeout(i) \/ MarkerSettle(i) \/ MarkerOut(i))
                      \/ Mailbox(RideSettles(i))
    \/ IntakeRestart

Next ==
    \/ Kept(Steps) \/ Dies \/ MailboxDies \/ CallIn \/ CallOut
    \/ \E i \in Ids : Read(i) \/ Apply(i)

\* One row's steps after its mark and hand-on, but the take: each is the
\* next one the row can take, so one fairness for them all is enough, and
\* keeps TLC fast. The take is strongly fair: a prompt may take the turn
\* each time an answer waits for it. The pass's Read and Apply are fair
\* each on their own: they are possible at every step a row is sending,
\* so in that one fairness they would stand for the step the row needs.
\* A turn's end is strongly fair with now rows: a held hook holds its turn,
\* and a tool call's hold may take its rows and put them back again and
\* again, while a turn has only so many tool calls.
RowSteps(i) ==
    \/ Kept(Mailbox(\/ Refused(i) \/ Reclaim(i) \/ Deadline(i) \/ Written(i) \/ Told(i)
                    \/ CallerSeen(i) \/ SettleCut(i) \/ EndedFirst(i) \/ ReplyStored(i)
                    \/ NoticeStored(i) \/ GoOn(i) \/ ForceSettled(i) \/ WaitBound(i)
                    \/ ToolContextTimeout(i) \/ MarkerSettle(i) \/ MarkerOut(i)
                    \/ RideSettles(i)))

Fairness ==
    /\ WF_vars(Kept(FrameworkStarts))
    /\ \A a \in Addrs : /\ WF_vars(Kept(TurnEnds(a) \/ Resumed(a) \/ IdleRead(a) \/ Term(a)))
                        /\ NowIds # {} => SF_vars(Kept(TurnEnds(a)))
                        /\ WF_vars(Kept(Mailbox(Connects(a))))
                        /\ WF_vars(Kept(Mailbox(ToolContextHold(a))))
    /\ \A i \in Ids : /\ SF_vars(Kept(\E t \in Transports : Mailbox(Mark(i, t))))
                     /\ SF_vars(Kept(Mailbox(Handed(i) \/ ScreenRefused(i) \/ ScreenUnknown(i))))
                     /\ SF_vars(Kept(Takes(i)))
                     /\ SF_vars(Kept(Launches(i)))
                     /\ WF_vars(RowSteps(i))
                     /\ WF_vars(Read(i)) /\ WF_vars(Apply(i))

Spec == Init /\ [][Next]_vars /\ Fairness

\* The deliver bound's spec (F-440): no fairness for any step of a session,
\* its turn's end, its take, a waiter's connect, a resume or a stop. Only
\* the framework's own steps: its start again, each hand's answer (one
\* fairness for its three, since a prompt may take one from the other) and
\* settle, and the bound, strongly fair, as time passes for a row that a
\* mark and a refusal may take back and forth.
BoundFairness ==
    /\ WF_vars(Kept(FrameworkStarts))
    /\ \A a \in Addrs : WF_vars(Kept(Mailbox(ToolContextHold(a))))
    /\ \A i \in Ids : /\ WF_vars(RowSteps(i))
                     /\ WF_vars(Kept(Mailbox(Handed(i) \/ Refused(i) \/ ScreenRefused(i)
                                              \/ ScreenUnknown(i))
                                      \/ Launches(i)))
                     /\ WF_vars(Read(i)) /\ WF_vars(Apply(i))
                     /\ SF_vars(Kept(Mailbox(Expire(i))))

\* The bound is a step of BoundSpec alone: the design configurations check
\* delivery with no row given up on, at their old cost, and BoundSpec checks
\* every invariant with it.
NextBound == Next \/ \E i \in Ids : Kept(Mailbox(Expire(i)))

BoundSpec == Init /\ [][NextBound]_vars /\ BoundFairness

\* A target that works (F-458): BoundSpec, whose turns need never end, with
\* the tool calls of a running turn strongly fair, each take and each
\* hold's hand of its answer, as a long turn makes a call at each step.
WorkFairness ==
    \A a \in Addrs : /\ SF_vars(Kept(Mailbox(ToolContextTake(a))))
                    /\ SF_vars(Kept(Mailbox(ToolContextHand(a))))

WorkSpec == BoundSpec /\ WorkFairness

\* News past its bound wakes (F-1033): the row is written, whoever restarts.
\* One that rides a carrier is on its way, and is asked again once it is due.
NewsDue(i) ==
    /\ up /\ row[i].st = "due" /\ row[i].quiet /\ Break # "NewsWaits"
    /\ row' = [row EXCEPT ![i].quiet = FALSE]
    /\ UNCHANGED <<hand, claimed, wire, waiter, call, tx, fold, rmem, last, unsure, lost, wrong>>

NextNews == Next \/ \E i \in Ids : Kept(Mailbox(NewsDue(i)))

NewsSpec == /\ Init /\ [][NextNews]_vars /\ Fairness
            /\ \A i \in Ids : SF_vars(Kept(Mailbox(NewsDue(i))))

\* The operator may take back any message, at any step, or never (F-1099): a
\* step of WithdrawSpec alone, as the bound is of BoundSpec, with no fairness.
NextWithdraw == Next \/ \E i \in Ids : Kept(Mailbox(Withdraw(i)))

WithdrawSpec == Init /\ [][NextWithdraw]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ \A i \in Ids : /\ row[i].st \in {"none", "due", "sending", "delivered", "ended", "kept",
                                       "unknown", "undelivered", "withdrawn"}
                      /\ row[i].wakes \in 0..2
                      /\ row[i].redrawn \in BOOLEAN
                      /\ row[i].hook \in {"none", "held", "folded", "released", "out", "handed",
                                          "wrote"}
                      /\ row[i].via \in Transports \cup {"none", "tool_context", "ride"}
                      /\ row[i].quiet \in BOOLEAN
                      /\ row[i].kind \in {"none", "msg", "brief", "resume", "reply", "notice",
                                         "ask", "answer", "expired"}
    /\ hand \subseteq Ids /\ claimed \subseteq Ids /\ unsure \subseteq Ids
    /\ wire \in [Ids -> 0..2]
    /\ call \in [Ids -> {"none", "waiting", "timedout", "writing", "wrote", "failed", "gone",
                         "done"}]
    /\ fold \in [Ids -> {"none", "turn", "result", "exited"}]
    /\ shell \in [Addrs -> BOOLEAN]

\* Each row is in a transcript at most once. The one exception is a call's
\* write that may have reached the agent before its row was due again.
AtMostOnce == \A i \in Ids : Count(i) <= 1 \/ i \in unsure

\* A row is marked only when its addressee's turn has ended, but for a call
\* (it answers inside the turn that called) and a waiter (Claude Code queues
\* its answer into a running turn; nothing is typed). IntoRunningTurn breaks
\* it through the typed write and the stream.
OnlyIntoEndedTurn == "running turn" \notin wrong

\* No turn a row started is cut by a stop's SIGTERM: nothing goes into a
\* session whose row is stopping once its idle read is made.
NotCutByStop == "cut" \notin wrong

\* A text reaches only the process it was marked for.
OnlyToItsProcess == "other process" \notin wrong

\* A sender's rows to one addressee go in in the order stored, per mode: a
\* now row may go before its sender's queued rows, which is what mode now
\* is for (F-458).
InOrder ==
    \A a \in Addrs : \A k, l \in DOMAIN tx[a] :
        LET m == tx[a][k]  n == tx[a][l] IN
        k < l /\ row[m].from = row[n].from /\ (m \in NowIds <=> n \in NowIds) => m <= n

\* A row is delivered only on its evidence: it is in the transcript, but
\* for a call's write to a client that gave up by its own limit, and a
\* now row whose hook's answer was lost after its write (F-458).
DeliveredWasTaken ==
    \A i \in Ids : row[i].st = "delivered" => InTx(i) \/ <<i, "left">> \in lost \/ <<i, "hook">> \in lost

\* A row that says its session ended first is in no transcript.
EndedNotDelivered == \A i \in Ids : row[i].st = "ended" => Count(i) = 0

\* A withdrawn row is in no transcript, and no text of it is on its way
\* (F-1099). It stays withdrawn: no mark, launch, hook, call or restart
\* takes it, so it starts no turn. WithdrawSending breaks the first.
WithdrawnNotIn ==
    \A i \in Ids : row[i].st = "withdrawn" => NoSign(i) /\ i \notin hand
WithdrawnStays ==
    [][\A i \in Ids : row[i].st = "withdrawn" => row'[i] = row[i]]_row

\* One answer per key: at most one reply, and never a reply and a notice.
ReplyOnce == \A k \in Ids : Cardinality({j \in Answered(k) : row[j].kind = "reply"}) <= 1
ReplyOrNotice == \A k \in Ids : \A j, l \in Answered(k) : row[j].kind = row[l].kind

\* A reply is the result that names a row under its key, never a turn the
\* session started by itself.
ReplyNamesItsRow ==
    \A j \in Ids : row[j].kind = "reply" => row[j].src > 0 /\ row[row[j].src].re = row[j].re

\* Every answer is keyed by a message or a brief: the report is the reply
\* to the brief, across a resume.
AnswersTheBrief ==
    \A j \in Ids : row[j].kind \in {"reply", "notice"} => row[row[j].re].kind \in {"msg", "brief"}

\* A row a forced end settled unknown stays so: it is never due again, so
\* never sent twice, and never counted delivered (F-170). So does a row the
\* wait bound made undelivered (F-240). An unknown now row is open: its
\* marker settles it (F-458).
UnknownStays ==
    [][\A i \in Ids : row[i].st \in {"unknown", "undelivered"} /\ row[i].via # "tool_context"
                     => row'[i].st = row[i].st]_row

\* A row in flight to a session whose end the operator forced settles, once
\* that session ended, whatever restart comes between (F-172).
ForcedSettles ==
    \A i \in Ids : (row[i].st = "sending" /\ row[i].to \in forced /\ over[row[i].to])
                     ~> row[i].st # "sending"

\* No call waits through a settle's read (F-289): the read is the pass's
\* reader's step, never Mailbox's. ReadInMailbox breaks it.
CallInBound == ~late

\* No row stays open for ever with no sign of going in while no process of
\* its addressee runs (F-440, F-458): checked under BoundSpec, with no
\* fairness for a session's step. A row that went in, or whose text is on
\* its way, waits for its evidence, as its sender would; a row to a target
\* whose process runs waits for it (WorkingGets). A quiet row waits for a
\* carrier instead (F-488). NoDeliverBound breaks it.
OpenSettles ==
    \A i \in Ids :
        []<>(row[i].quiet \/ ~(row[i].st \in {"due", "sending"} /\ NoSign(i) /\ pr[row[i].to] = 0))

\* The deliver bound never gives up on a row while its target's process
\* runs (F-458): a target that works and replies keeps its rows. A wide or blind
\* row's wait bound is apart (F-240). ExpireWorking breaks it.
AliveNeverExpires ==
    [][\A i \in Ids : ~Waits(i) /\ row[i].st # "undelivered" /\ row'[i].st = "undelivered"
                       => pr[row[i].to] = 0]_vars

\* A target whose turn runs and makes tool calls gets its now rows, by a
\* tool call's context or at its turn's end, however long the turn (F-458):
\* checked under WorkSpec, which drops a turn's end and keeps the tool
\* calls. A due now row is not left due for ever while its target works,
\* in a turn a row started: a person's prompt may keep a typed row in
\* flight for the whole turn, which blocks every take (F-458's new-16).
WorkingGets ==
    \A i \in NowIds : []<>~(row[i].st = "due" /\ pr[row[i].to] # 0 /\ ~idle[row[i].to])

\* The sender of a row that went in, or whose text is on its way, is never
\* told it is undelivered (F-440). ExpireWentIn breaks it.
ToldOnlyIfNotIn ==
    \A i \in Ids : row[i].st = "undelivered" => NoSign(i)

\* A delivered row stays delivered: the bound never gives up on a row its
\* evidence settled (F-440).
DeliveredStays == [][\A i \in Ids : row[i].st = "delivered" => row'[i].st = "delivered"]_row

\* A row in flight settles.
SendingSettles == \A i \in Ids : row[i].st = "sending" ~> row[i].st # "sending"

\* A now row whose write is unknown settles by its marker (F-458).
UnknownSettles == \A i \in Ids : ToolContextUnknown(i) ~> ~ToolContextUnknown(i)

\* A now row taken leaves sending: written, put back or unknown, whether
\* or not its target lives (F-458). ToolContextStuck breaks it: OpenSettles no
\* longer does, since a row to a live target need not settle.
ToolContextLeaves == \A i \in NowIds : row[i].st = "sending" /\ row[i].via = "tool_context"
                                    ~> ~(row[i].st = "sending" /\ row[i].via = "tool_context")

\* A due row is delivered, or marked ended once its session ended. None
\* waits for a person's prompt: a long row is typed as a pointer (F-142).
\* NoPointer breaks it. A row in flight at the operator's forced end of its
\* session is settled unknown instead (F-170), and a row too wide to type
\* that no waiter took within the wait bound is undelivered (F-240).
\* WaitForever breaks it: that row, and every row behind it, waits for
\* ever. Spec has no deliver bound: there a row is undelivered only by the
\* wait bound, so only a wide one. BoundSpec checks OpenSettles.
Settled(i) ==
    \/ row[i].st \in {"delivered", "ended", "withdrawn"}
    \/ row[i].st = "unknown" /\ row[i].via # "tool_context" /\ row[i].to \in forced
    \/ row[i].st = "undelivered" /\ Waits(i)

Arrives == \A i \in Ids : (row[i].st = "due" /\ ~row[i].quiet) ~> Settled(i)

\* A row due to a session whose turn ended with a background command still
\* running arrives, whether or not the command ever ends (F-406): the typed
\* write goes into that ended turn. ShellRunning breaks it.
IntoShell ==
    \A i \in Ids : (row[i].st = "due" /\ row[i].to \in Shells /\ idle[row[i].to]
                    /\ shell[row[i].to])
                     ~> Settled(i)

\* A row other than a now row is unknown only by a forced end, and under
\* Spec undelivered only by the wait bound, so only a wide row (F-240).
UnknownWhy ==
    \A i \in Ids : /\ row[i].st = "unknown" /\ row[i].via # "tool_context" => row[i].to \in forced
                   /\ row[i].st = "undelivered" => Waits(i)

\* A row to a session whose pane the Inlet cannot read settles, though its
\* process runs and so its rows never expire (F-540): by a waiter, or
\* undelivered at the wait bound with its sender told. ScreenAgain breaks
\* it: the row is marked and refused for ever, and the rows behind it wait.
BlindSettles ==
    \A i \in Ids : (row[i].st \in {"due", "sending"} /\ row[i].to \in Blinds) ~> Settled(i)

\* Under BoundSpec the deliver bound may give up on any row (F-440).
UnknownWhyBound ==
    \A i \in Ids : row[i].st = "unknown" /\ row[i].via # "tool_context" => row[i].to \in forced

\* An undelivered row's sender is told (when the table had room): by a
\* notice under its key at the wait bound, by an expired notice naming it at
\* the deliver bound.
UndeliveredTold ==
    \A i \in Ids : row[i].st = "undelivered" /\ Cardinality(Stored) < Cardinality(Ids)
                     => \/ \E j \in Answered(row[i].re) : row[j].kind = "notice"
                        \/ \E j \in Ids : row[j].kind = "expired" /\ row[j].src = i

\* The wake line is typed at most once per row, whatever restarts come
\* between (F-240). WakeInMemory breaks it.
WakeOnce == \A i \in Ids : row[i].wakes <= 1

\* Quiet rows (F-488). A quiet row is delivered exactly once: a delivered
\* one is in its addressee's transcript once, or, as any now row, its hook's
\* answer was lost after its write (F-591). QuietDropped breaks it.
QuietOnce ==
    \A i \in Ids : row[i].quiet /\ row[i].st = "delivered" =>
        Count(i) = 1 \/ (Count(i) = 0 /\ <<i, "hook">> \in lost)

\* A quiet row never starts a turn: no take hands it on by itself.
\* QuietWakes breaks it.
QuietNeverWakes == "quiet woke" \notin wrong

\* A quiet row goes in no later than the start of the next turn Mailbox
\* hands its addressee: while a waking row is in flight to it, by any
\* transport but a call, no quiet row it could carry is left due ahead of it.
\* A tool call's context starts no turn: QuietByToolCall is its rule.
QuietByNextTurn ==
    \A c \in Ids :
        row[c].st = "sending" /\ row[c].via \notin {"ride", "call", "tool_context"}
          /\ ~row[c].quiet
          => ~\E q \in To(row[c].to) :
                 /\ row[q].st = "due" /\ row[q].quiet /\ Ahead(q, c)
                 /\ ~\E j \in To(row[c].to) : row[j].st = "due" /\ ~row[j].quiet /\ Precedes(j, q)

\* A quiet row is never dropped: ended only once its addressee ended,
\* unknown only by a forced end or as a now row whose write is not known
\* (its marker settles it, F-591), and never given up on.
QuietKept ==
    \A i \in Ids : row[i].quiet =>
        /\ row[i].st = "ended" => over[row[i].to]
        /\ row[i].st = "unknown" => row[i].to \in forced \/ ToolContextUnknown(i)
        /\ row[i].st # "undelivered"

\* A quiet now row goes in with its addressee's next tool call (F-591): a
\* take of a tool call's context leaves no quiet now row to it due ahead of
\* a row it takes. A step, not a state: a row taken with it may be due again
\* later (a lost write, then its marker unread) while the other still reads
\* sending. QuietSkipped breaks it.
QuietByToolCall ==
    [][\A c \in Ids :
         (/\ row[c].st = "due"
          /\ row'[c].st \in {"sending", "delivered"} /\ row'[c].via = "tool_context")
           => ~\E q \in To(row[c].to) :
                  q \in NowIds /\ row'[q].quiet /\ row'[q].st = "due" /\ q < c]_vars

\* A quiet row due while a waking row its addressee will take is due, one
\* that does not go before it, goes in or ends with its addressee.
QuietArrives ==
    \A q \in Ids :
        (/\ row[q].quiet /\ row[q].st = "due"
         /\ \E c \in To(row[q].to) : row[c].st = "due" /\ ~row[c].quiet /\ ~Precedes(c, q))
          ~> Settled(q)

\* News is seen, with no other row to carry it (F-1033): under NewsSpec, where
\* every quiet row is news, one that is due goes in, or ends with its
\* addressee. NewsWaits breaks it.
NewsSeen == \A i \in Ids : (row[i].st = "due" /\ row[i].quiet) ~> Settled(i)

\* N rows due to one addressee cost it one turn, not N (F-638): a mark of a
\* waking row, by any transport but a call, with no brief or word to go on
\* due or marked, leaves no other row due to its addressee. OnePerTurn
\* breaks it.
AllInOneTurn ==
    [][\A c \in Ids :
         (/\ row[c].st = "due" /\ ~row[c].quiet /\ ~ReportDue(c)
          /\ row'[c].st = "sending" /\ row'[c].via \notin {"call", "tool_context", "ride"})
           => \A q \in To(row[c].to) \ {c} : row'[q].st # "due"]_vars

\* A delivered row whose turn ends, with a result or with its process's
\* end, is answered under its key, unless its session ended for good.
AnswerComes ==
    \A i \in Ids : (row[i].st = "delivered" /\ row[i].kind \in {"msg", "brief", "resume"}
                    /\ row[i].to \in Headless /\ fold[i] \in {"result", "exited"})
                       ~> (Answered(row[i].re) # {} \/ (row[i].to \in Addrs /\ over[row[i].to]))

\* A waking now row that a hook brought into a headless turn is answered at
\* that turn's end, unless the session ended for good (F-950). One whose
\* hook's answer was lost after its write is not promised an answer: the
\* agent never saw it. HookNotFolded breaks it.
HookAnswered ==
    \A i \in NowIds : (/\ row[i].st = "delivered" /\ row[i].via = "tool_context"
                       /\ row[i].kind = "msg" /\ row[i].to \in Headless /\ ~row[i].quiet
                       /\ <<i, "hook">> \notin lost)
                         ~> (Answered(row[i].re) # {} \/ (row[i].to \in Addrs /\ over[row[i].to]))

\* A brief is answered, its report or the notice, unless the session ended
\* for good, also when its turn's result answers a hook's row too (F-950).
\* HookTakesReport breaks it.
BriefReported ==
    \A i \in Ids : (row[i].st = "delivered" /\ row[i].kind = "brief")
                     ~> (Answered(row[i].re) # {} \/ (row[i].to \in Addrs /\ over[row[i].to]))

\* A quiet row asks for no answer and gets none, whichever way it went in.
\* QuietFolded breaks it.
QuietUnanswered == \A i \in Ids : row[i].quiet => Answered(row[i].re) = {}

=============================================================================
