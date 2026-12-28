----------------------------- MODULE TrackerCue -----------------------------
(***************************************************************************)
(* A writer's rows as the Tracker's view shows them (F-766). A writer      *)
(* writes a row, then cues its id; the Tracker reads the cued ids again    *)
(* from the table. A read can fail (a busy store, a raise): the fold       *)
(* keeps the rows it had and shows the source's problem. The bug: a        *)
(* failed read dropped its ids, and the next read that answered cleared    *)
(* the problem, so a row written once more (a start confirmed) read as     *)
(* before, as current, until the writer wrote that row again. A            *)
(* delegate's row read `starting` for ten minutes this way while it        *)
(* worked.                                                                 *)
(*                                                                         *)
(* With Loads, a start does not wait on the first reads (F-866). Every     *)
(* source starts loading, and one linked loader reads each in full and     *)
(* sends its rows. They may be older than a write cued meanwhile, so a     *)
(* cue for a loading source is owed, and its id is read once the rows are  *)
(* folded. A call that asks for a loading or failed source is told so,     *)
(* and gets no rows. A load that fails, or whose loader dies, leaves the   *)
(* source failed, with its problem; its next cue or call starts a new      *)
(* loader. A source that ran out of its time is read last in the next load.*)
(*                                                                         *)
(* A writer can die after a write and before its cue, while the Tracker    *)
(* lives on (F-905). Nothing else says that row changed. So a writer that  *)
(* starts cues its topic once, with no ids, after the start's own writes,  *)
(* and the Tracker reads every row of it.                                  *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Tracker        cue/2 and its read of the cued ids with the owed       *)
(*                  ones; with ViewReads, the read of the owed ids each    *)
(*                  view call makes first; a restart loses the cues in     *)
(*                  its mailbox and reads every row; with Loads, the       *)
(*                  start of the loader, the fold of what it sends, its    *)
(*                  exit, and what a call answers meanwhile;               *)
(*   Tracker.Loader the one process that reads sources in full, one at a   *)
(*                  time, and sends each outcome;                          *)
(*   Tracker.Fold   read/4, which on a failed read keeps the rows, shows   *)
(*                  the problem and owes the ids, and clears the problem   *)
(*                  only once no id is owed; owed/2; a source's status;    *)
(*   any writer     (Sessions, Delegates, Stream, ...): a write, then a    *)
(*                  cue naming its row's id;                               *)
(*   Jobs, Scheduler, Delegates, Link   the writers the Tracker outlives:  *)
(*                  a start's own writes, then its cue of every row. Of    *)
(*                  the agents on a host (HostAgentsSource) two write:     *)
(*                  Delegates, whose start cues each host, and the host's  *)
(*                  Link, whose start Link.Hosts tells and HostLinks.cue/1 *)
(*                  turns into the cue.                                    *)
(*                                                                         *)
(* Left abstract: a row as a count of its writes; a cue as one id (a cue   *)
(* of several ids, or of none, which reads them all, is the same read of   *)
(* each); cues in flight as a set, delivered in any order; without Loads,  *)
(* a restart's own read as one that answers (a failed one leaves the       *)
(* source unread, and its next read reads every row, as the code did       *)
(* before). The order of a load is any order. A source with no table yet   *)
(* answers unread, not rows, and is read as before; it is not modeled. A   *)
(* read that never returns is not modeled: the code must end its loader,   *)
(* which is a death here. Read marks set only an age (ReadMark.tla).       *)
(*                                                                         *)
(* Break "DropOnFail" (the bug: a failed read owes nothing) and            *)
(* "ClearOnAnswer" (a cue reads its own ids alone, and any read that       *)
(* answers clears the problem) break ViewTrue and OwedShown. The load's:   *)
(*   "LoadForgets"   the load's rows clear the ids cued during it, as a    *)
(*                   read of every row does: ViewTrue;                     *)
(*   "ReadInLoad"    a cue during the load reads its id at once, and the   *)
(*                   load's older rows then replace it: ViewTrue;          *)
(*   "AnswerLoading" a call answers a loading source's rows: NoEmpty;      *)
(*   "AnswerFailed"  a call answers a failed source's rows: NoEmpty;       *)
(*   "FailAsRead"    a failed load leaves its source read, with no         *)
(*                   problem: ViewTrue and NoEmpty;                        *)
(*   "DeathUnseen"   the loader's death changes no source: LoadingServed;  *)
(*   "NoReload"      no cue or call loads a failed source: ReadAgain.      *)
(* The writer's: "StartUncued", a writer that starts cues nothing, breaks  *)
(* ViewTrue.                                                               *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    Sources,      \* the sources, each the set of its rows' ids; no id is in two
    MaxWrites,    \* the writes in all
    MaxFails,     \* the failed reads and the loader's deaths in all
    MaxRestarts,  \* the Tracker's restarts
    MaxDeaths,    \* the writers' deaths in all
    ViewReads,    \* whether a view call reads the owed ids first
    Loads,        \* whether a start loads its sources beside the Tracker, or reads them in it
    Break         \* "none", or the bug checked

Ids == UNION Sources
Of(i) == CHOOSE s \in Sources : i \in s

ASSUME \A s, t \in Sources : s # {} /\ (s = t \/ s \cap t = {})

\* The fold holds no such row: what a source shows before its first read.
Absent == -1

VARIABLES
    table,     \* each row's writes so far
    writes,    \* the writes in all
    cues,      \* the ids cued and not yet read by the Tracker
    shown,     \* each row as the Tracker's fold holds it
    owed,      \* the ids a failed read left, or cued during a load, read with the next read
    problem,   \* per source: the fold shows its problem, its rows may be old
    fails,     \* the failed reads and the loader's deaths in all
    restarts,  \* the Tracker's restarts
    status,    \* per source: "loading", "failed" (its load gave no rows) or "read"
    loader,    \* "none", "up", or "down": it ended, and the Tracker has not seen its exit
    rest,      \* the sources the loader has not read yet
    sent,      \* per source: "none", or the loader's outcome in the mailbox, "rows" or "failed"
    snap,      \* the rows of an outcome in the mailbox, as the table had them at the read
    dead,      \* the sources whose writer is down, or up and not yet done with its start
    deaths     \* the writers' deaths in all

load == <<status, loader, rest, sent, snap>>
writer == <<dead, deaths>>
vars == <<table, writes, cues, shown, owed, problem, fails, restarts, load, writer>>

-----------------------------------------------------------------------------

\* What a start sets: every source read, or, with Loads, loading, and its loader up.
Start ==
    [shown |-> IF Loads THEN [i \in Ids |-> Absent] ELSE table,
     status |-> [s \in Sources |-> IF Loads THEN "loading" ELSE "read"],
     loader |-> IF Loads THEN "up" ELSE "none",
     rest |-> IF Loads THEN Sources ELSE {}]

Init ==
    /\ table = [i \in Ids |-> 0]
    /\ writes = 0
    /\ cues = {}
    /\ shown = Start.shown
    /\ owed = {}
    /\ problem = [s \in Sources |-> FALSE]
    /\ fails = 0
    /\ restarts = 0
    /\ status = Start.status
    /\ loader = Start.loader
    /\ rest = Start.rest
    /\ sent = [s \in Sources |-> "none"]
    /\ snap = [i \in Ids |-> Absent]
    /\ dead = {}
    /\ deaths = 0

\* A writer's step: one write of row i, then its cue.
Write(i) ==
    /\ Of(i) \notin dead
    /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ table' = [table EXCEPT ![i] = @ + 1]
    /\ cues' = cues \cup {i}
    /\ UNCHANGED <<shown, owed, problem, fails, restarts, load>>

\* The writer of s dies, with no write open, or after a write of its row i and before the cue.
\* The cues it sent before are still on their way.
Die(s) ==
    /\ s \notin dead /\ deaths < MaxDeaths
    /\ dead' = dead \cup {s}
    /\ deaths' = deaths + 1
    /\ \/ UNCHANGED <<table, writes>>
       \/ /\ writes < MaxWrites
          /\ writes' = writes + 1
          /\ \E i \in s : table' = [table EXCEPT ![i] = @ + 1]
    /\ UNCHANGED <<cues, shown, owed, problem, fails, restarts, load>>

\* A write of the writer's start, before the start's cue. It counts on no cue of its own.
StartWrite(i) ==
    /\ Of(i) \in dead
    /\ writes < MaxWrites
    /\ writes' = writes + 1
    /\ table' = [table EXCEPT ![i] = @ + 1]
    /\ UNCHANGED <<cues, shown, owed, problem, fails, restarts, load, writer>>

\* The start is done: one cue with no ids, which is a cue of each row.
Started(s) ==
    /\ s \in dead
    /\ dead' = dead \ {s}
    /\ cues' = IF Break = "StartUncued" THEN cues ELSE cues \cup s
    /\ UNCHANGED <<table, writes, shown, owed, problem, fails, restarts, load, deaths>>

\* One read of `ids`, all of source s, and its fold: the rows as the table has them now, or,
\* failed, the rows as they were, the problem shown and the ids owed to the next read.
Read(s, ids, ok) ==
    /\ ok \/ fails < MaxFails
    /\ fails' = IF ok THEN fails ELSE fails + 1
    /\ shown' = IF ok THEN [j \in Ids |-> IF j \in ids THEN table[j] ELSE shown[j]] ELSE shown
    /\ owed' = CASE ok -> owed \ ids
                 [] Break = "DropOnFail" -> owed
                 [] OTHER -> owed \cup ids
    /\ problem' = [problem EXCEPT ![s] =
                     IF ok /\ Break = "ClearOnAnswer" THEN FALSE ELSE owed' \cap s # {} \/ ~ok]

Failed == {s \in Sources : status[s] = "failed"}

\* A failed source is loaded again only while no loader runs, so there is one at most.
CanReload == Failed # {} /\ loader = "none" /\ Break # "NoReload"

\* A new loader for every failed source. It reads after every write cued so far, so what these
\* sources owe is what is cued from here on. Their problem stays until rows come.
Reload ==
    /\ status' = [s \in Sources |-> IF s \in Failed THEN "loading" ELSE status[s]]
    /\ loader' = "up"
    /\ rest' = Failed
    /\ owed' = owed \ UNION Failed
    /\ UNCHANGED <<shown, problem, fails, sent, snap>>

\* The Tracker takes a cue. Of a source it has read, it reads the cued id and every id owed. Of
\* one still loading it owes the id. Of a failed one, which owes every id, it starts a loader.
Deliver(i, ok) ==
    LET s == Of(i) IN
    /\ i \in cues
    /\ cues' = cues \ {i}
    /\ UNCHANGED <<table, writes, restarts>>
    /\ CASE status[s] = "read" ->
              /\ Read(s, IF Break = "ClearOnAnswer" THEN {i} ELSE {i} \cup (owed \cap s), ok)
              /\ UNCHANGED load
         [] status[s] = "loading" /\ Break = "ReadInLoad" ->
              /\ ok
              /\ shown' = [shown EXCEPT ![i] = table[i]]
              /\ UNCHANGED <<owed, problem, fails, load>>
         [] status[s] = "loading" /\ Break # "ReadInLoad" ->
              /\ ok
              /\ owed' = owed \cup {i}
              /\ UNCHANGED <<shown, problem, fails, load>>
         [] status[s] = "failed" /\ CanReload -> ok /\ Reload
         [] OTHER -> ok /\ UNCHANGED <<shown, owed, problem, fails, load>>

\* A view call (`view/2`, `agents/2`) reads the owed ids first, when it does at all.
View(s, ok) ==
    /\ ViewReads /\ status[s] = "read" /\ owed \cap s # {}
    /\ Read(s, owed \cap s, ok)
    /\ UNCHANGED <<table, writes, cues, restarts, load>>

\* Any call, once it has its answer, has the failed sources loaded again.
Ask ==
    /\ CanReload
    /\ Reload
    /\ UNCHANGED <<table, writes, cues, restarts>>

\* The loader reads one source in full and sends the rows, or that the read failed.
LoadRead(s, ok) ==
    /\ loader = "up" /\ s \in rest
    /\ ok \/ fails < MaxFails
    /\ fails' = IF ok THEN fails ELSE fails + 1
    /\ rest' = rest \ {s}
    /\ sent' = [sent EXCEPT ![s] = IF ok THEN "rows" ELSE "failed"]
    /\ snap' = IF ok THEN [j \in Ids |-> IF j \in s THEN table[j] ELSE snap[j]] ELSE snap
    /\ UNCHANGED <<table, writes, cues, shown, owed, problem, restarts, status, loader>>

\* The loader ends: it has read every source, or it dies before.
LoaderEnds ==
    /\ loader = "up"
    /\ rest = {} \/ fails < MaxFails
    /\ fails' = IF rest = {} THEN fails ELSE fails + 1
    /\ loader' = "down"
    /\ UNCHANGED <<table, writes, cues, shown, owed, problem, restarts, status, rest, sent, snap>>

\* What a load that gave no rows leaves: each source failed, with its problem, every id owed.
Fail(some) ==
    /\ status' = [s \in Sources |-> IF s \notin some THEN status[s]
                                    ELSE IF Break = "FailAsRead" THEN "read" ELSE "failed"]
    /\ problem' = [s \in Sources |-> IF s \in some THEN Break # "FailAsRead" ELSE problem[s]]
    /\ owed' = IF Break = "FailAsRead" THEN owed \ UNION some ELSE owed \cup UNION some

\* The Tracker takes the loader's outcome for s. It folds the rows, then, in the same step, reads
\* the ids cued during the load, which those rows may predate; that read can fail as any other.
Take(s, ok) ==
    /\ sent[s] # "none"
    /\ sent' = [sent EXCEPT ![s] = "none"]
    /\ snap' = [j \in Ids |-> IF j \in s THEN Absent ELSE snap[j]]
    /\ UNCHANGED <<table, writes, cues, restarts, loader, rest>>
    /\ IF sent[s] = "failed"
       THEN ok /\ Fail({s}) /\ UNCHANGED <<shown, fails>>
       ELSE LET ids == IF Break = "LoadForgets" THEN {} ELSE owed \cap s IN
            /\ ok \/ (ids # {} /\ fails < MaxFails)
            /\ fails' = IF ok THEN fails ELSE fails + 1
            /\ status' = [status EXCEPT ![s] = "read"]
            /\ shown' = [j \in Ids |-> CASE j \in ids /\ ok -> table[j]
                                         [] j \in s /\ ~(j \in ids /\ ok) -> snap[j]
                                         [] OTHER -> shown[j]]
            /\ owed' = IF ok THEN owed \ s ELSE owed
            /\ problem' = [problem EXCEPT ![s] = ~ok]

\* The Tracker sees the loader's exit. Its outcomes came first, as one process's signals keep
\* their order, so a source still loading now has no outcome coming.
LoaderSeen ==
    /\ loader = "down"
    /\ \A s \in Sources : sent[s] = "none"
    /\ loader' = "none"
    /\ rest' = {}
    /\ IF Break = "DeathUnseen"
       THEN UNCHANGED <<status, problem, owed>>
       ELSE Fail({s \in Sources : status[s] = "loading"})
    /\ UNCHANGED <<table, writes, cues, shown, fails, restarts, sent, snap>>

\* A restart: the cues and the outcomes in its mailbox are gone, and its loader with it. It reads
\* every row again.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ cues' = {}
    /\ shown' = Start.shown
    /\ owed' = {}
    /\ problem' = [s \in Sources |-> FALSE]
    /\ status' = Start.status
    /\ loader' = Start.loader
    /\ rest' = Start.rest
    /\ sent' = [s \in Sources |-> "none"]
    /\ snap' = [i \in Ids |-> Absent]
    /\ UNCHANGED <<table, writes, fails>>

LoaderReads == \E s \in Sources, ok \in BOOLEAN : LoadRead(s, ok)
TrackerTakes == \E s \in Sources, ok \in BOOLEAN : Take(s, ok)

WriterSteps ==
    \/ \E s \in Sources : Die(s) \/ Started(s)
    \/ \E i \in Ids : StartWrite(i)

Next ==
    \/ WriterSteps
    \/ /\ UNCHANGED writer
       /\ \/ \E i \in Ids : Write(i)
          \/ \E i \in Ids, ok \in BOOLEAN : Deliver(i, ok)
          \/ \E s \in Sources, ok \in BOOLEAN : View(s, ok)
          \/ Ask
          \/ LoaderReads
          \/ LoaderEnds
          \/ TrackerTakes
          \/ LoaderSeen
          \/ Restart

Spec == Init /\ [][Next]_vars

\* The loader and the Tracker go on, and calls keep coming.
FairSpec ==
    /\ Spec
    /\ WF_vars(LoaderReads /\ UNCHANGED writer)
    /\ WF_vars(LoaderEnds /\ UNCHANGED writer)
    /\ WF_vars(TrackerTakes /\ UNCHANGED writer)
    /\ WF_vars(LoaderSeen /\ UNCHANGED writer)
    /\ WF_vars(Ask /\ UNCHANGED writer)

-----------------------------------------------------------------------------

\* What a call that asks for the sources `asked` gets now: that some are loading, that a load of
\* some gave no rows, or their rows. `agents/2` asks for the tree's sources, `view/2` for its
\* parts'.
Answer(asked) ==
    LET loading == {s \in asked : status[s] = "loading" /\ Break # "AnswerLoading"}
        failed == {s \in asked : status[s] = "failed" /\ Break # "AnswerFailed"} IN
    IF loading # {} THEN "loading" ELSE IF failed # {} THEN "unread" ELSE "rows"

TypeOK ==
    /\ table \in [Ids -> 0..MaxWrites]
    /\ writes \in 0..MaxWrites
    /\ cues \subseteq Ids
    /\ shown \in [Ids -> Absent..MaxWrites]
    /\ owed \subseteq Ids
    /\ problem \in [Sources -> BOOLEAN]
    /\ fails \in 0..MaxFails
    /\ restarts \in 0..MaxRestarts
    /\ status \in [Sources -> {"loading", "failed", "read"}]
    /\ loader \in {"none", "up", "down"}
    /\ rest \subseteq Sources
    /\ sent \in [Sources -> {"none", "rows", "failed"}]
    /\ snap \in [Ids -> Absent..MaxWrites]
    /\ dead \subseteq Sources
    /\ deaths \in 0..MaxDeaths

\* The fold never shows a write the table does not have.
NoFuture == \A i \in Ids : shown[i] <= table[i]

\* A row the fold holds as it was, not as the table has it, has a read still coming: a cue on
\* its way, or an id owed while the view shows the source's problem. A view never shows an old
\* row as current, and nothing is left to a later write of the same row. A loading source shows
\* no rows (NoEmpty); from the step its load is done, a write cued during the load is held to
\* this as any other. While a row's writer is down its start is still to come, which cues every row.
ViewTrue ==
    \A i \in Ids :
        \/ status[Of(i)] = "loading"
        \/ shown[i] = table[i]
        \/ i \in cues
        \/ (i \in owed /\ problem[Of(i)])
        \/ Of(i) \in dead

\* While an id is owed, the view shows the source's problem, unless the source is loading.
OwedShown ==
    \A s \in Sources : owed \cap s # {} /\ status[s] # "loading" => problem[s]

\* No call answers a source's rows as absent before they were read, not even with its problem:
\* a list built from such an answer reads as "nothing runs".
NoEmpty ==
    \A asked \in SUBSET Sources :
        Answer(asked) = "rows" =>
            \A s \in asked : \A i \in s : shown[i] # Absent

\* A source whose load gave no rows names its problem and owes every row.
FailedShown == \A s \in Failed : problem[s] /\ s \subseteq owed

\* A loading source has an outcome coming: in the mailbox, from the loader, or its exit.
LoadingServed ==
    \A s \in Sources :
        status[s] = "loading" => sent[s] # "none" \/ (loader # "none" /\ s \in rest)

\* No source loads for ever, and one whose load failed is read in the end.
LoadEnds == \A s \in Sources : status[s] = "loading" ~> status[s] # "loading"
ReadAgain == \A s \in Sources : status[s] = "failed" ~> status[s] = "read"

=============================================================================
