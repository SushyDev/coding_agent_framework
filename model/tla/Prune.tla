------------------------------- MODULE Prune --------------------------------
(***************************************************************************)
(* The pruning of Intake's event rows (F-341, from F-314's new-4), against *)
(* the parts that read those rows. Intake.tla models how a row comes to be *)
(* and how a hold settles, with each event's rows as a count and no        *)
(* reader; this spec is the rows by id, their readers' places, and the     *)
(* prune, a step that may run at any time.                                 *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Intake         its prune, on its own timer: a row goes only when its  *)
(*                  hold is settled (or it was never held), it is at or    *)
(*                  before the stored place of every reader of its event   *)
(*                  whose place is not stale, and a later row of its       *)
(*                  session is there (a session's newest row stays); the   *)
(*                  pruned ids are cued; and place/5, which stores a       *)
(*                  reader's place in its table. A post-tool row is one    *)
(*                  more kind, pruned by the same step (F-351: the sweep   *)
(*                  that took it with no guard and no cue is gone);        *)
(*   Interventions  a reader that keeps a place: it takes its event's next *)
(*                  row past its place, records the row's fact (Acts),     *)
(*                  then moves its place, and gives Intake the place to    *)
(*                  store; it gives the place again on its own timer,      *)
(*                  moved or not (F-351); a restart starts it at the       *)
(*                  stored place;                                          *)
(*   the Tracker's  intake source (Tracker.TableSource over                *)
(*                  Intake.Table.meta/0), which reads rows by the ids a    *)
(*                  cue names and drops an id it reads absent; at its      *)
(*                  start it reads the rows there.                         *)
(* The fixes' `session/4` and HooksSilent's `newest/4` read a session's    *)
(* newest row, which NewestKept keeps.                                     *)
(*                                                                         *)
(* Left abstract: which rows a metric reads (they are kept by a guard as   *)
(* the held rows are); the newest row by `written_at` beside the newest by *)
(* id (the code keeps both by the same rule); a batch, which is one        *)
(* statement in the code and here a run of single prunes (each row's      *)
(* guard holds before the batch, and a session's newest row is never in    *)
(* it, so it holds after each one); the rows a Tracker's view shows at its *)
(* start (here every row there); the gap between the delete and its cue   *)
(* inside one Intake step. A miss is a ghost flag set where it happens: a  *)
(* take that steps over a pruned row of the reader's events past its      *)
(* place, or a restart at a stored place past the last row whose fact was  *)
(* recorded.                                                               *)
(*                                                                         *)
(* Time (F-351). Untimed (Timed FALSE), a prune may take a row at any      *)
(* time: the kept span only makes it rarer. Timed, time passes in Ticks of *)
(* half `place_stale:`, which is the kept span (the bound is twice it). A  *)
(* row written before the last Tick may be past the kept span (`old`); a   *)
(* place's `age` counts the Ticks since it was last written, and at 2 it   *)
(* may be past the bound: stale, and it no longer holds the prune. Both    *)
(* are read early, which only lets the prune take more. A live reader      *)
(* writes its place within half the bound (Refresh, or a Store): a Tick    *)
(* waits for it. A reader in Stoppable may stop for ever (Stop); no Tick   *)
(* waits for it, and its place goes stale.                                 *)
(*                                                                         *)
(* The readers and the Tracker are apart (neither reads the other), so a   *)
(* configuration checks the readers (Tracked FALSE: no cue is kept) or the *)
(* Tracker (no Readers), which keeps each search small.                    *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Prune_<value>.cfg that TLC must fail: "PastPlace" prunes    *)
(* past a reader's stored place; "StoreBeforeRecord" stores a reader's     *)
(* place before the fact of the row it took is recorded, so a restart     *)
(* skips it; "PruneHeld" prunes a held row; "PruneNewest" prunes a         *)
(* session's newest row; "NoCue" prunes with no cue, so the Tracker keeps  *)
(* showing the row; "Sweep" is the sweep F-351 removed, which deleted a    *)
(* tool row with none of the guards and no cue; "NoRefresh" is a live      *)
(* reader that gives its place only when it moves, so an idle one goes     *)
(* stale and the prune takes a row it has not read.                        *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxRows,      \* rows written, ids 1..MaxRows in order
    Sessions,     \* the sessions a row may name; "none" is a row with no session
    Kinds,        \* the events a row may be
    Readers,      \* the readers that keep a place
    Reads,        \* rd -> the events rd reads
    Tracked,      \* the Tracker reads the rows
    MaxRestarts,  \* restarts of the readers and of the Tracker, together
    Timed,        \* time passes in Ticks: the kept span and the stale bound
    Stoppable,    \* the readers that may stop for ever
    Break

Breaks == {"none", "PastPlace", "StoreBeforeRecord", "PruneHeld", "PruneNewest", "NoCue",
           "Sweep", "NoRefresh"}

ASSUME Break \in Breaks
ASSUME Timed \in BOOLEAN /\ Stoppable \subseteq Readers /\ (Stoppable # {} => Timed)
ASSUME MaxRows \in Nat /\ MaxRestarts \in Nat /\ Tracked \in BOOLEAN
ASSUME "none" \notin Sessions

\* The configurations' readers: "interventions" reads the prompts alone, as
\* Interventions reads UserPromptSubmit; any other reads every event.
ByName == [rd \in Readers |-> IF rd = "interventions" THEN {"prompt"} ELSE Kinds]

Ids == 1..MaxRows
Min(S) == CHOOSE i \in S : \A j \in S : i <= j
Max(S) == CHOOSE i \in S : \A j \in S : j <= i

VARIABLES
    next,      \* the id the next row gets
    sess,      \* table: i -> its session, or "none"
    kind,      \* table: i -> its event
    hold,      \* table: i -> "none" (never held), "held", "settled"
    gone,      \* table: the pruned ids
    place,     \* in memory: rd -> the id whose fact it recorded last, its place
    pending,   \* in memory: rd -> the id it took, its fact not yet recorded, or 0
    stored,    \* table: rd -> its place as Intake stored it
    missed,    \* ghost: a reader moved past a row of its events it never recorded
    view,      \* the Tracker's ids
    cue,       \* the ids cued to the Tracker, not yet read
    restarts,
    old,       \* by time: the ids that may be past the kept span
    age,       \* by time: rd -> Ticks since its place was written, at most 2
    stopped    \* rd stopped for ever

vars == <<next, sess, kind, hold, gone, place, pending, stored, missed, view, cue, restarts,
          old, age, stopped>>
time == <<old, age, stopped>>

Written == 1..(next - 1)
Present == Written \ gone

\* A place not written for the bound no longer holds the prune.
Stale(rd) == age[rd] = 2

\* A cue to the Tracker, kept only when it reads.
Cued(ids) == cue' = IF Tracked THEN cue \cup ids ELSE cue

Init ==
    /\ next = 1
    /\ sess = [i \in Ids |-> "none"]
    /\ kind = [i \in Ids |-> CHOOSE k \in Kinds : TRUE]
    /\ hold = [i \in Ids |-> "none"]
    /\ gone = {}
    /\ place = [rd \in Readers |-> 0]
    /\ pending = [rd \in Readers |-> 0]
    /\ stored = [rd \in Readers |-> 0]
    /\ missed = FALSE
    /\ view = {}
    /\ cue = {}
    /\ restarts = 0
    /\ old = {}
    /\ age = [rd \in Readers |-> 0]
    /\ stopped = [rd \in Readers |-> FALSE]

-----------------------------------------------------------------------------
(* Intake: a row is written and cued; a held row settles *)

Write ==
    /\ next <= MaxRows
    /\ \E s \in Sessions \cup {"none"}, k \in Kinds, h \in {"none", "held"} :
         /\ sess' = [sess EXCEPT ![next] = s]
         /\ kind' = [kind EXCEPT ![next] = k]
         /\ hold' = [hold EXCEPT ![next] = h]
    /\ next' = next + 1
    /\ Cued({next})
    /\ UNCHANGED <<gone, place, pending, stored, missed, view, restarts, time>>

Settle(i) ==
    /\ i \in Present /\ hold[i] = "held"
    /\ hold' = [hold EXCEPT ![i] = "settled"]
    /\ Cued({i})
    /\ UNCHANGED <<next, sess, kind, gone, place, pending, stored, missed, view, restarts, time>>

\* The prune: one row whose every guard holds. A stale place does not hold it. Under Sweep, a
\* tool row goes as the removed sweep took it: past every guard, with no cue.
Prune(i) ==
    /\ i \in Present
    /\ i \in old \/ ~Timed
    /\ LET swept == Break = "Sweep" /\ kind[i] = "tool" IN
       /\ hold[i] # "held" \/ Break = "PruneHeld" \/ swept
       /\ \A rd \in Readers :
            kind[i] \in Reads[rd] => i <= stored[rd] \/ Stale(rd) \/ Break = "PastPlace" \/ swept
       /\ \/ sess[i] = "none"
          \/ \E j \in Present : j > i /\ sess[j] = sess[i]
          \/ Break = "PruneNewest"
          \/ swept
       /\ gone' = gone \cup {i}
       /\ IF Break = "NoCue" \/ swept THEN UNCHANGED cue ELSE Cued({i})
    /\ UNCHANGED <<next, sess, kind, hold, place, pending, stored, missed, view, restarts, time>>

\* Half the bound passes: each row written before may be past the kept span, and each place
\* is a Tick older. It waits for every live reader to have written its place since the last
\* Tick, which is the rule: a live reader writes within half the bound. Under NoRefresh an
\* idle reader writes none, and time passes all the same.
Tick ==
    /\ Timed
    /\ \A rd \in Readers : ~stopped[rd] => age[rd] = 0 \/ Break = "NoRefresh"
    /\ old' = Written
    /\ age' = [rd \in Readers |-> IF age[rd] = 2 THEN 2 ELSE age[rd] + 1]
    /\ <<old', age'>> # <<old, age>>
    /\ UNCHANGED <<next, sess, kind, hold, gone, place, pending, stored, missed, view, cue,
                   restarts, stopped>>

-----------------------------------------------------------------------------
(* A reader that keeps a place (Interventions) *)

Live(rd) == ~stopped[rd]

\* It takes the first row of its events past its place, as the table has it;
\* a pruned row of its events between is one it never reads.
Take(rd) ==
    /\ Live(rd) /\ pending[rd] = 0
    /\ LET past == {i \in Present : i > place[rd] /\ kind[i] \in Reads[rd]}
       IN /\ past # {}
          /\ pending' = [pending EXCEPT ![rd] = Min(past)]
          /\ missed' = (missed \/ \E i \in gone :
                          place[rd] < i /\ i < Min(past) /\ kind[i] \in Reads[rd])
    /\ UNCHANGED <<next, sess, kind, hold, gone, place, stored, view, cue, restarts, time>>

\* Its fact is recorded (Acts), then the place moves to the row.
Record(rd) ==
    /\ Live(rd) /\ pending[rd] # 0
    /\ place' = [place EXCEPT ![rd] = pending[rd]]
    /\ pending' = [pending EXCEPT ![rd] = 0]
    /\ UNCHANGED <<next, sess, kind, hold, gone, stored, missed, view, cue, restarts, time>>

\* Intake stores the place the reader gave it, which writes the place's time. Under
\* StoreBeforeRecord the reader gives the row it took before its fact is recorded.
Store(rd) ==
    /\ Live(rd)
    /\ \/ stored' = [stored EXCEPT ![rd] = place[rd]]
       \/ Break = "StoreBeforeRecord" /\ pending[rd] # 0
          /\ stored' = [stored EXCEPT ![rd] = pending[rd]]
    /\ stored' # stored
    /\ age' = [age EXCEPT ![rd] = 0]
    /\ UNCHANGED <<next, sess, kind, hold, gone, place, pending, missed, view, cue, restarts,
                   old, stopped>>

\* Its own timer gives the stored place again, moved or not: the place's time is written.
\* Under NoRefresh it gives a place only when it moves (Store).
Refresh(rd) ==
    /\ Timed /\ Live(rd) /\ age[rd] # 0 /\ Break # "NoRefresh"
    /\ age' = [age EXCEPT ![rd] = 0]
    /\ UNCHANGED <<next, sess, kind, hold, gone, place, pending, stored, missed, view, cue,
                   restarts, old, stopped>>

\* A restart loses what it held in memory, and starts at the stored place: a
\* miss when that is past the last row whose fact it recorded.
ReaderRestarts(rd) ==
    /\ Live(rd) /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ missed' = (missed \/ stored[rd] > place[rd])
    /\ place' = [place EXCEPT ![rd] = stored[rd]]
    /\ pending' = [pending EXCEPT ![rd] = 0]
    /\ UNCHANGED <<next, sess, kind, hold, gone, stored, view, cue, time>>

\* It stops for ever and writes its place no more; no Tick waits for it, so its place goes
\* stale (Intake logs it), and its place row stays.
Stop(rd) ==
    /\ rd \in Stoppable /\ Live(rd)
    /\ stopped' = [stopped EXCEPT ![rd] = TRUE]
    /\ UNCHANGED <<next, sess, kind, hold, gone, place, pending, stored, missed, view, cue,
                   restarts, old, age>>

-----------------------------------------------------------------------------
(* The Tracker's intake source *)

\* A read of a cued id: the row as it is, or the id dropped when it is absent.
TrackerReads(i) ==
    /\ Tracked /\ i \in cue
    /\ view' = IF i \in Present THEN view \cup {i} ELSE view \ {i}
    /\ cue' = cue \ {i}
    /\ UNCHANGED <<next, sess, kind, hold, gone, place, pending, stored, missed, restarts, time>>

\* A restart loses the cues and reads the rows there.
TrackerRestarts ==
    /\ Tracked /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ view' = Present
    /\ cue' = {}
    /\ UNCHANGED <<next, sess, kind, hold, gone, place, pending, stored, missed, time>>

-----------------------------------------------------------------------------
Next ==
    \/ Write
    \/ \E i \in Ids : Settle(i) \/ Prune(i) \/ TrackerReads(i)
    \/ \E rd \in Readers :
         Take(rd) \/ Record(rd) \/ Store(rd) \/ Refresh(rd) \/ ReaderRestarts(rd) \/ Stop(rd)
    \/ Tick
    \/ TrackerRestarts

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ next \in 1..(MaxRows + 1)
    /\ sess \in [Ids -> Sessions \cup {"none"}]
    /\ kind \in [Ids -> Kinds]
    /\ hold \in [Ids -> {"none", "held", "settled"}]
    /\ gone \subseteq Written
    /\ place \in [Readers -> 0..MaxRows] /\ pending \in [Readers -> 0..MaxRows]
    /\ stored \in [Readers -> 0..MaxRows]
    /\ missed \in BOOLEAN
    /\ view \subseteq Written /\ cue \subseteq Written
    /\ restarts \in 0..MaxRestarts
    /\ old \subseteq Written
    /\ age \in [Readers -> 0..2] /\ stopped \in [Readers -> BOOLEAN]

\* No live reader moves past a row of its events whose fact it did not record. A reader that
\* stopped reads no more, so it misses nothing it reads.
NoMiss == ~missed

\* A live reader's place never goes stale.
LiveFresh == \A rd \in Readers : ~stopped[rd] => ~Stale(rd)

\* No held row goes: its hold settles on its row.
HeldKept == \A i \in gone : hold[i] # "held"

\* Each session's newest row stays: a fix's offset and a silence's check read it.
NewestKept ==
    \A s \in Sessions :
        LET own == {i \in Written : sess[i] = s} IN own # {} => Max(own) \notin gone

\* The Tracker shows only rows that are there, unless a cue of the id is on its way.
ViewTrue == \A i \in view : i \in Present \/ i \in cue

=============================================================================
