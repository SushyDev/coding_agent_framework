------------------------------ MODULE StopClaim ------------------------------
(***************************************************************************)
(* What a stop of a delegate checks between its claim and its act (F-513), *)
(* and what the operator's forced stop skips of it (F-516), and the way   *)
(* out of a stop whose act ran but whose end was not confirmed (F-631),   *)
(* and a parent's stop that says no report came (F-688).                  *)
(*                                                                         *)
(* A parent or the operator stops one delegate: it reads the delegate's    *)
(* state, claims it, and the act reads the state again and goes on only   *)
(* while the two are the same. The delegate's log can still grow at any   *)
(* time: hook output, a notice the framework relays, a message delivered  *)
(* that starts a turn, the end of that turn. Each such write moves the     *)
(* log's offset and nothing else of what the claim holds.                  *)
(*                                                                         *)
(* A stop must never end a turn that runs (NoCutTurn), forced or not: a    *)
(* forced stop still ends a session only once it reads idle (F-170). What  *)
(* tells a turn that runs differs by kind:                                 *)
(*   headless     `Stream`'s fold of the log, which may be one interval   *)
(*                old. The act reads the log again and compares offsets: *)
(*                equal offsets say the fold's turn is the turn now, and  *)
(*                `end_session` checks that turn.                          *)
(*   interactive  the session file, which `Sessions` reads in the step    *)
(*                that ends the process. The offset is Intake's newest    *)
(*                hook row, and it says nothing that read does not.       *)
(* So a headless stop compares the offset, and an interactive stop leaves *)
(* it out (InteractiveStops).                                              *)
(*                                                                         *)
(* The report, as the act reads it (`report`, the row's own or Mailbox's):*)
(*   none        no reply: the brief's turn ended with none (F-454)        *)
(*   readable    a reply the framework can still read as the report; it   *)
(*               is taken only when TakeComes (not, the f-488 case)        *)
(*   held        taken from the delegate, its delivery to the parent due  *)
(*   delivered   the parent has it                                         *)
(*   stuck       Mailbox settled it unknown, ended or kept: never clears  *)
(*   unreported  a stop ended the delegate with none (F-454)               *)
(* A stop that is not forced goes on only once the report is delivered or *)
(* unreported, or, of an interactive delegate, is none (F-454), and with  *)
(* no row open to the delegate. The operator's forced stop skips both     *)
(* checks; a report none or readable is written unreported, and a held one*)
(* stays held and is delivered as before: ending the process loses no     *)
(* report taken from it. A row still starting has no turn the framework   *)
(* knows of; its stop, forced or not, ends its held program (F-152) and   *)
(* the start settles refused.                                              *)
(*                                                                         *)
(* A parent's stop with `unreported: true` (F-688) is the parent's word   *)
(* that the delegate's work reached it another way, by a message or a     *)
(* reply. It also lets an interactive delegate's readable report go: a    *)
(* chain the framework may still read a report from but never takes, as  *)
(* when its last turn left work open that no line ever ends. It writes   *)
(* that report unreported. It keeps every other check: a held or stuck   *)
(* report, or a row open to the delegate, still refuses it.               *)
(*                                                                         *)
(* A quiet row (`wake: false`, F-488) is not open: it starts no turn, and *)
(* waits for a waking row to carry it, so while the delegate idles it may *)
(* wait for good. It holds no stop, and once the delegate ends `Mailbox`  *)
(* ends it and tells its sender (F-556). QuietBlocks counts it as open, as*)
(* F-738's field case was first read: a parent's own quiet row then keeps *)
(* its unreported stop refused for ever (UnreportedStops).                 *)
(*                                                                         *)
(* Models these parts of CodingAgentFramework:                             *)
(*   Delegates  `claimed/5` and `fix/5`'s compare, `unmoved/5`, the        *)
(*              report checks of `fix_check/2` and of the stop's act      *)
(*              (`unreported/4`), `stop_starting/3`,                       *)
(*              and `end_quiet/5`, its own end of a delegate quiet past its *)
(*              bound, which claims as a parent's stop does (F-952);       *)
(*   Sessions   an interactive stop's idle read of the session file;      *)
(*   Stream     its fold of a headless log, and `end_session`'s check;    *)
(*   Mailbox    the rows open to the delegate, the report's delivery;     *)
(*   MCP        the tool `end` of a delegate, asked again after a refusal; *)
(*   Acts       `claim/6`'s `over:`, which takes over a settled row.       *)
(*                                                                         *)
(* A stop's act may answer unknown while the process stays up (LostAct,  *)
(* at most once): its claim settles not_verified with an act's time, and  *)
(* the state it claimed is still the delegate's, until a line moves the   *)
(* offset its key holds. A later stop of that state takes the settled row *)
(* over (`Acts.claim/6`'s `over: :unverified`), and the operator's forced *)
(* stop takes over any settled row of its state (`over: :settled`), a     *)
(* settled claim of another fix too (`spent` "other" at the start). An    *)
(* open claim still refuses both, so two stops never act at once, and a   *)
(* stop of a delegate already stopped acts on nothing (F-461). WayOut:    *)
(* while the process runs, a stop can always claim its state.             *)
(*                                                                         *)
(* Left abstract: the claim's row in `Acts` (Claim.tla, Team.tla); how a  *)
(* report is read from a transcript (Delegate.tla); restarts. The act is  *)
(* one step, as `Sessions` checks idle and the rows sending in one step;  *)
(* the row's `unreported` write comes just before it in the code, so a cue*)
(* after the process ends does not resume it (F-454).                      *)
(*                                                                         *)
(* Fairness: the framework's steps and a turn's end happen while they stay *)
(* possible, and the stop is asked again after each refusal. A write is   *)
(* not fair and can come forever, between any claim and its act. The take *)
(* of a readable report is fair only when TakeComes.                       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value is one wrong check and  *)
(* has a Break_StopClaim_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Kind,       \* "interactive" or "headless"
    MaxMsgs,    \* messages sent to the delegate over the run
    Force,      \* the stop is the operator's forced one
    Reports,    \* the reports the delegate may have when the stop begins
    Starting,   \* whether the row may still be starting when the stop begins
    TakeComes,  \* a readable report is taken in the end
    Unreported, \* the stop is a parent's with `unreported: true` (F-688)
    Break       \* "none", or the wrong check (see Breaks)

Breaks == {
    "none",
    "OffsetInStopClaim",  \* an interactive stop compares the offset too (the bug F-513 fixed)
    "NoOffsetHeadless",   \* a headless stop leaves the offset out
    "ForceChecksReport",  \* a forced stop still checks the report (the bug F-516 fixed)
    "StopSkipsReport",    \* a stop that is not forced skips the report check
    "StartingRefused",    \* a stop of a starting row is refused report none
    "KeepsUnverified",    \* a settled not_verified stop keeps its state from the next (F-631)
    "ForceKeepsSettled",  \* the forced stop is refused by any settled claim of its state
    "UnreportedInFlight", \* an unreported stop ends one whose report is held, on its way
    "QuietBlocks"         \* a quiet row queued to the delegate refuses its stop (F-738)
}

AllReports == {"none", "readable", "held", "delivered", "stuck", "unreported"}

ASSUME /\ Kind \in {"interactive", "headless"} /\ MaxMsgs \in Nat /\ Break \in Breaks
       /\ Force \in BOOLEAN /\ Reports \subseteq AllReports /\ Starting \in BOOLEAN
       /\ TakeComes \in BOOLEAN /\ Unreported \in BOOLEAN

VARIABLES
    turn,      \* "idle" or "running": the delegate's turn
    open,      \* a Mailbox row to it is queued or sending
    msgs,      \* the messages sent so far
    behind,    \* a line came since Stream last folded the log
    foldTurn,  \* the turn as Stream last folded it
    pc,        \* the stop: "none", "claimed" or "stopped"
    moved,     \* the offset now differs from the one the claim read
    ended,     \* the delegate's process ended
    cut,       \* ghost: the stop ended a turn that ran
    report,    \* the report (see above)
    starting,  \* the row is still starting: its start not confirmed
    early,     \* the stop claimed the row while it was starting
    atStop,    \* ghost: <<report, open>> when the stop acted, or <<>>
    spent,     \* the settled claim that holds the state's key: "none", "end" or "other"
    lost,      \* a stop's act answered unknown with the process still up
    quiet      \* the parent's quiet row (`wake: false`) is queued to the delegate (F-738)

vars == <<turn, open, msgs, behind, foldTurn, pc, moved, ended, cut, report, starting, early,
          atStop, spent, lost, quiet>>

\* Whether the stop's compare holds the offset.
OffsetCompared ==
    IF Kind = "interactive" THEN Break = "OffsetInStopClaim" ELSE Break # "NoOffsetHeadless"

\* What the act reads as idle: the session file now, or Stream's fold.
ReadIdle == IF Kind = "interactive" THEN turn = "idle" ELSE foldTurn = "idle"

\* The report checks of `fix_check/2` and the act: delivered, unreported, or an
\* interactive delegate's none (F-454; its act already reads it idle).
ReportLets ==
    \/ report \in {"delivered", "unreported"}
    \/ report = "none" /\ Kind = "interactive"
    \* F-688: the parent's word that no report will come lets a readable one go too.
    \/ report = "readable" /\ Kind = "interactive" /\ Unreported
    \/ report = "held" /\ Unreported /\ Break = "UnreportedInFlight"

\* What the act writes of the report: none or readable is written unreported.
Written ==
    IF \/ report \in {"none", "readable"}
       \/ report = "held" /\ Unreported /\ Break = "UnreportedInFlight"
      THEN "unreported" ELSE report

\* What a forced stop skips: the report checks and the open rows.
Skips == (Force /\ Break # "ForceChecksReport") \/ Break = "StopSkipsReport"

TypeOK ==
    /\ turn \in {"idle", "running"} /\ open \in BOOLEAN /\ msgs \in 0..MaxMsgs
    /\ behind \in BOOLEAN /\ foldTurn \in {"idle", "running"}
    /\ pc \in {"none", "claimed", "stopped"}
    /\ moved \in BOOLEAN /\ ended \in BOOLEAN /\ cut \in BOOLEAN
    /\ report \in AllReports /\ starting \in BOOLEAN /\ early \in BOOLEAN
    /\ atStop \in {<<>>} \cup (AllReports \X BOOLEAN)
    /\ spent \in {"none", "end", "other"} /\ lost \in BOOLEAN /\ quiet \in BOOLEAN

Init ==
    /\ turn = "idle" /\ open = FALSE /\ msgs = 0
    /\ behind = FALSE /\ foldTurn = "idle"
    /\ pc = "none" /\ moved = FALSE /\ ended = FALSE /\ cut = FALSE
    /\ starting \in IF Starting THEN BOOLEAN ELSE {FALSE}
    \* A starting row has no report yet.
    /\ report \in IF starting THEN {"none"} ELSE Reports
    /\ early = FALSE /\ atStop = <<>> /\ lost = FALSE /\ quiet = FALSE
    \* Another fix's settled claim may hold the state the forced stop reads.
    /\ spent \in IF Force THEN {"none", "other"} ELSE {"none"}

\* A line is written to the log: the offset moves past the fold and the claim, and the
\* state's key is a new one, which no claim holds.
Line == behind' = TRUE /\ moved' = TRUE /\ spent' = "none"

Kept == UNCHANGED <<report, starting, early, atStop, lost, quiet>>

\* Bytes with no new turn: hook output, a relayed notice.
Write ==
    /\ ~ended /\ ~starting /\ Line
    /\ UNCHANGED <<turn, open, msgs, foldTurn, pc, ended, cut>> /\ Kept

Send ==
    /\ ~ended /\ msgs < MaxMsgs /\ ~open
    /\ open' = TRUE /\ msgs' = msgs + 1
    /\ UNCHANGED <<turn, behind, foldTurn, pc, moved, ended, cut, spent>> /\ Kept

\* F-738: the parent's own message with `wake: false`. It starts no turn, and waits queued for
\* the next waking row to carry it (F-488). Not fair: a parent may send one or none.
SendQuiet ==
    /\ ~ended /\ ~quiet
    /\ quiet' = TRUE
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, pc, moved, ended, cut, report, starting,
                   early, atStop, spent, lost>>

\* The row goes into the idle delegate and starts a turn; a quiet row rides it.
Deliver ==
    /\ ~ended /\ ~starting /\ open /\ turn = "idle"
    /\ open' = FALSE /\ turn' = "running" /\ Line /\ quiet' = FALSE
    /\ UNCHANGED <<msgs, foldTurn, pc, ended, cut, report, starting, early, atStop, lost>>

\* `Mailbox` ends a quiet row its addressee's end strands, and tells its sender (F-556).
QuietEnded ==
    /\ ended /\ quiet
    /\ quiet' = FALSE
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, pc, moved, ended, cut, report, starting,
                   early, atStop, spent, lost>>

TurnEnds ==
    /\ ~ended /\ turn = "running"
    /\ turn' = "idle" /\ Line
    /\ UNCHANGED <<open, msgs, foldTurn, pc, ended, cut>> /\ Kept

Fold ==
    /\ behind
    /\ behind' = FALSE /\ foldTurn' = turn
    /\ UNCHANGED <<turn, open, msgs, pc, moved, ended, cut, spent>> /\ Kept

\* The start is confirmed. Not fair: a start whose init never comes stays.
Confirm ==
    /\ starting /\ ~ended
    /\ starting' = FALSE
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, pc, moved, ended, cut,
                   report, early, atStop, spent, lost, quiet>>

\* `Delegates` takes a readable report from the delegate; it needs no process.
Take ==
    /\ report = "readable" /\ TakeComes
    /\ report' = "held"
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, pc, moved, ended, cut,
                   starting, early, atStop, spent, lost, quiet>>

\* `Mailbox` delivers a held report to the parent; it needs no process.
Hand ==
    /\ report = "held"
    /\ report' = "delivered"
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, pc, moved, ended, cut,
                   starting, early, atStop, spent, lost, quiet>>

\* The stop reads the state and claims it. A headless state is Stream's fold,
\* which is behind when a line came since; an interactive one is read from
\* Intake's table, current. A starting row is claimed by its row alone. A
\* settled claim of the state is taken over as Over says, else it refuses.
Over ==
    \/ spent = "none"
    \/ spent = "end" /\ Break \notin {"KeepsUnverified", "ForceKeepsSettled"}
    \/ spent = "other" /\ Force /\ Break # "ForceKeepsSettled"

Claim ==
    /\ pc = "none" /\ ~ended /\ Over
    /\ pc' = "claimed"
    /\ moved' = (~starting /\ Kind = "headless" /\ behind)
    /\ early' = starting
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, ended, cut, report, starting, atStop,
                   spent, lost, quiet>>

\* The act of a starting row (`stop_starting/3`): its held program ends, and the
\* start settles refused. Refused report none under StartingRefused.
StopStarting ==
    /\ pc = "claimed" /\ starting
    /\ IF Break = "StartingRefused" /\ ~Force
         THEN pc' = "none" /\ UNCHANGED <<ended, atStop>>
         ELSE pc' = "stopped" /\ ended' = TRUE /\ atStop' = <<report, open>>
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, moved, cut, report, starting, early,
                   spent, lost, quiet>>

\* The act: refused moved when the compare sees a change (a start confirmed
\* since a claim of the starting row too), refused by the
\* report or an open row unless they are skipped, and refused while the
\* delegate reads busy; else its process ends, a report none or readable
\* written unreported. A refusal lets the claim go, and the stop is asked again.
Refused ==
    \/ early
    \/ OffsetCompared /\ moved
    \/ ~Skips /\ (~ReportLets \/ open)
    \* F-738: the field's wrong guess, a quiet row counted as open to the delegate.
    \/ ~Skips /\ quiet /\ Break = "QuietBlocks"
    \/ ~ReadIdle

Act ==
    /\ pc = "claimed" /\ ~starting
    /\ IF Refused
         THEN /\ pc' = "none"
              /\ UNCHANGED <<ended, cut, report, atStop>>
         ELSE /\ pc' = "stopped" /\ ended' = TRUE
              /\ cut' = (turn = "running")
              /\ report' = Written
              /\ atStop' = <<report, open>>
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, moved, starting, early, spent, lost, quiet>>

\* F-631's field case: the act ran, the row written as it is before the stop is handed
\* on, and the stop answered unknown with the process still up. The claim settles
\* not_verified with an act's time, and its row holds the state's key.
LostAct ==
    /\ pc = "claimed" /\ ~starting /\ ~lost /\ ~Refused
    /\ pc' = "none" /\ lost' = TRUE /\ spent' = "end"
    /\ report' = Written
    /\ UNCHANGED <<turn, open, msgs, behind, foldTurn, moved, ended, cut, starting, early,
                   atStop, quiet>>

Next ==
    \/ Write \/ Send \/ Deliver \/ TurnEnds \/ Fold \/ Confirm \/ Take \/ Hand
    \/ Claim \/ StopStarting \/ Act \/ LostAct \/ SendQuiet \/ QuietEnded

Fairness ==
    /\ WF_vars(Deliver) /\ WF_vars(TurnEnds) /\ WF_vars(Fold)
    /\ WF_vars(Take) /\ WF_vars(Hand) /\ WF_vars(QuietEnded)
    /\ WF_vars(Claim) /\ WF_vars(Act) /\ WF_vars(StopStarting)

Spec == Init /\ [][Next]_vars /\ Fairness

\* While the delegate's process runs and no stop holds a claim, a stop can claim its
\* state: no settled claim shuts every end out (F-631).
WayOut == (~ended /\ pc = "none") => ENABLED Claim

\* A stop never ends a turn that runs, forced or not.
NoCutTurn == ~cut

\* A stop that is not forced keeps every check it had: it ends a delegate only
\* with its report delivered or unreported, or an interactive one's none, and
\* no row open to it; or a row still starting.
StopChecks ==
    (~Force /\ ~Unreported /\ atStop # <<>> /\ ~starting) =>
        /\ atStop[1] \in {"delivered", "unreported"} \/ (atStop[1] = "none" /\ Kind = "interactive")
        /\ ~atStop[2]

\* A parent's unreported stop (F-688) ends a delegate only with no report on its way
\* (none held or stuck), a readable one only if interactive, and no row open to it.
UnreportedChecks ==
    (~Force /\ Unreported /\ atStop # <<>> /\ ~starting) =>
        /\ atStop[1] \notin {"held", "stuck"}
        /\ atStop[1] = "readable" => Kind = "interactive"
        /\ ~atStop[2]

\* No stop loses a report taken from the delegate: a held report stays held
\* until it is delivered, and a delivered one stays delivered.
ReportKept ==
    [][/\ report = "held" => report' \in {"held", "delivered"}
       /\ report = "delivered" => report' = "delivered"
       /\ report = "stuck" => report' = "stuck"]_vars

\* A held report is delivered, the delegate ended or not.
HeldDelivered == (report = "held") ~> (report = "delivered")

\* A finished interactive delegate whose report was delivered is stopped,
\* though its log may grow between every claim and its act.
InteractiveStops == Kind = "interactive" => <>(pc = "stopped")

\* The operator's forced stop ends an interactive delegate whatever its report:
\* one that will never report (none, a reply never taken, stuck) included.
ForcedStops == (Force /\ Kind = "interactive") => <>(pc = "stopped")

\* A parent's unreported stop ends an interactive delegate whose report never comes,
\* unless its report is stuck: that one is not the parent's to drop.
UnreportedStops ==
    (Unreported /\ Kind = "interactive") => ([](report # "stuck") => <>(pc = "stopped"))

\* F-738: a quiet row the delegate's end strands is ended, never left queued for good.
QuietEndsWithIt == (ended /\ quiet) ~> ~quiet

\* A stop that claimed a row still starting ends it, unless the start was
\* confirmed first: its act is then refused moved, and the stop asked again.
StartingStops == (pc = "claimed" /\ early) ~> (pc = "stopped" \/ ~starting)
=============================================================================
