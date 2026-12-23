-------------------------------- MODULE Feed --------------------------------
(***************************************************************************)
(* A feed (F-754), as docs/design.md "Feeds" sets it: a snapshot with a   *)
(* version, then batches of table rows read at the feed's position, each  *)
(* naming the version before it.                                           *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework, to be built by F-755:    *)
(*   Store          the clock row and its bump in the writer's            *)
(*                  transaction, the tombstones and their floor;          *)
(*   Feed           the feed process: its position, its scope map, the    *)
(*                  read at a wake-up, the batches, the bounded mailbox   *)
(*                  check, a busy read, its start and its end;            *)
(*   Feed.subscribe the snapshot call;                                    *)
(*   the embedding app's one subscriber per feed: the chain check.        *)
(*                                                                         *)
(* Left abstract: a row's values (it is its scope and version); the       *)
(* wake-up, as `dirty` (lost when the feed is down; its start reads all); *)
(* a tombstone's age (a prune at any step); one subscriber, the node's,    *)
(* in scope `Watched`: a project, or "all"; the subscribe's catch-up of   *)
(* other subscriptions; the busy bound (a read is busy or not).            *)
(*                                                                         *)
(* Breaks, each a rule a property rests on: "VersionLater" (rule 2, a     *)
(* change stamped apart from its transaction) and "SilentCut" (a slow     *)
(* subscriber cut with no word) break Quiet; "SnapshotOldVersion" (rule 1)*)
(* "KeepOnLeave" (rule 5, no delete when a row leaves the scope) and      *)
(* "NoFloorCheck" (tombstones read past their prune) break Consistent;    *)
(* "NoChainCheck" (rule 4) breaks VersionNeverBack; "BusySilent" (a busy  *)
(* read tells no one) breaks BusyTold.                                    *)
(* A bounded run may end quietly, every bound used and nothing enabled,   *)
(* so deadlock is not checked: Converge is what rules out a stall.        *)
(* Feeds.Agents maps agents and delegates onto these rows: a delegate's   *)
(* version is the largest of its own, its name's other rows' and its      *)
(* agent row's, so a project change is a Put of each key at one version.  *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS
    Ids,         \* the rows' keys
    Scopes,      \* the scopes a row can be in
    Watched,     \* the subscriber's scope: one of Scopes, or "all" for every scope
    MaxVersion,  \* the writes, at most
    MaxBox,      \* the subscriber's mailbox bound
    MaxCrash,    \* the feed's ends, at most
    MaxBusy,     \* the busy reads, at most
    MaxExtra,    \* the subscriber's subscribes while live, at most
    Break        \* "none", or the bug checked

NoScope == "gone"
Vers == 0..MaxVersion
Row == [scope : Scopes \cup {NoScope}, ver : Vers]
Empty == [id \in Ids |-> [scope |-> NoScope, ver |-> 0]]

VARIABLES
    clock,     \* the store's clock: the version of the last change
    rows,      \* the table: each key's scope and version, NoScope when absent
    tombs,     \* each key's tombstone version, 0 for none
    floor,     \* the newest tombstone version pruned
    hist,      \* ghost: the table at each version
    up,        \* the feed process runs
    pos,       \* the feed's position: the version it read the table at
    known,     \* the feed's scope of each key at pos
    dirty,     \* a wake-up came since the last read, or a read was busy
    busyOn,    \* the last read was busy
    reg,       \* the feed's subscription: ep 0 for none
    box,       \* the subscriber's mailbox
    sub,       \* the subscriber: "none", "live", or "redo" (it must subscribe)
    subEp,     \* its subscription's id
    subVer,    \* the version of its rows
    subRows,   \* its rows, as <<key, version>> pairs
    stale,     \* it was told the feed is behind
    eps,       \* subscriptions made so far
    crashes, busies, extras

vars == <<clock, rows, tombs, floor, hist, up, pos, known, dirty, busyOn, reg, box,
          sub, subEp, subVer, subRows, stale, eps, crashes, busies, extras>>
table == <<clock, rows, tombs, floor, hist>>
subscriber == <<sub, subEp, subVer, subRows, stale>>

NoReg == [ep |-> 0, sent |-> 0, cut |-> FALSE, told |-> FALSE]
\* A row is in the subscriber's scope; "all" holds every row present, so none leaves it.
In(sc) == IF Watched = "all" THEN sc # NoScope ELSE sc = Watched
Scoped(r) == {<<id, r[id].ver>> : id \in {i \in Ids : In(r[i].scope)}}
Msg(k, ep, prev, ver, ups, dels, why) ==
    [k |-> k, ep |-> ep, prev |-> prev, ver |-> ver, ups |-> ups, dels |-> dels, why |-> why]

-----------------------------------------------------------------------------

Init ==
    /\ clock = 0 /\ rows = Empty /\ tombs = [id \in Ids |-> 0] /\ floor = 0
    /\ hist = [v \in Vers |-> Empty]
    /\ up = TRUE /\ pos = 0 /\ known = [id \in Ids |-> NoScope]
    /\ dirty = FALSE /\ busyOn = FALSE /\ reg = NoReg /\ box = <<>>
    /\ sub = "none" /\ subEp = 0 /\ subVer = 0 /\ subRows = {} /\ stale = FALSE
    /\ eps = 0 /\ crashes = 0 /\ busies = 0 /\ extras = 0

\* The version a change is stamped with: the clock's bump, in the same transaction.
Stamp == IF Break = "VersionLater" THEN clock ELSE clock + 1

\* A writer's change, then the wake-up: to the live feed, else lost.
Change(new, newTombs) ==
    /\ clock' = clock + 1
    /\ rows' = new
    /\ tombs' = newTombs
    /\ hist' = [hist EXCEPT ![clock + 1] = new]
    /\ dirty' = (up \/ dirty)
    /\ UNCHANGED <<floor, up, pos, known, busyOn, reg, box, eps, crashes, busies, extras>>
    /\ UNCHANGED subscriber

Put(id, sc) ==
    /\ clock < MaxVersion
    /\ Change([rows EXCEPT ![id] = [scope |-> sc, ver |-> Stamp]], tombs)

Delete(id) ==
    /\ clock < MaxVersion
    /\ rows[id].scope # NoScope
    /\ Change([rows EXCEPT ![id] = [scope |-> NoScope, ver |-> 0]], [tombs EXCEPT ![id] = Stamp])

\* The writer prunes old tombstones and raises the floor.
Prune(f) ==
    /\ f > floor /\ f <= clock
    /\ floor' = f
    /\ tombs' = [id \in Ids |-> IF tombs[id] <= f THEN 0 ELSE tombs[id]]
    /\ UNCHANGED <<clock, rows, hist, up, pos, known, dirty, busyOn, reg, box, eps, crashes,
                   busies, extras>>
    /\ UNCHANGED subscriber

\* The feed reads the table at the clock, from its position, and sends the subscriber its
\* scope's net change as one batch. With tombstones pruned past its position, it reads every
\* key and compares with its scope map. A subscriber whose mailbox is full is cut, with a word.
ReadOk ==
    /\ up /\ dirty
    /\ LET full == floor > pos /\ Break # "NoFloorCheck"
           seen == IF full THEN Ids
                   ELSE {id \in Ids : rows[id].ver > pos \/ tombs[id] > pos}
           ups == {<<id, rows[id].ver>> :
                     id \in {i \in seen : In(rows[i].scope) /\ rows[i].ver > pos}}
           dels == {id \in seen : In(known[id]) /\ ~In(rows[id].scope)
                                   /\ (Break # "KeepOnLeave" \/ rows[id].scope = NoScope)}
           send == reg.ep > 0 /\ ~reg.cut /\ (ups # {} \/ dels # {} \/ reg.told)
           room == Len(box) < MaxBox
       IN /\ box' = IF ~send THEN box
                    ELSE IF room THEN Append(box, Msg("batch", reg.ep, reg.sent, clock, ups, dels, "-"))
                    ELSE IF Break = "SilentCut" THEN box
                    ELSE Append(box, Msg("behind", reg.ep, 0, 0, {}, {}, "slow"))
          /\ reg' = IF ~send THEN reg
                    ELSE IF room THEN [reg EXCEPT !.sent = clock, !.told = FALSE]
                    ELSE [reg EXCEPT !.cut = TRUE]
          /\ known' = [id \in Ids |-> IF id \in seen THEN rows[id].scope ELSE known[id]]
    /\ pos' = clock
    /\ dirty' = FALSE
    /\ busyOn' = FALSE
    /\ UNCHANGED table
    /\ UNCHANGED <<up, eps, crashes, busies, extras>>
    /\ UNCHANGED subscriber

\* A busy read: the feed tells the subscriber once that it is behind, and reads again.
ReadBusy ==
    /\ up /\ dirty /\ busies < MaxBusy
    /\ busies' = busies + 1
    /\ busyOn' = TRUE
    /\ LET tell == reg.ep > 0 /\ ~reg.cut /\ ~reg.told
       IN IF Break = "BusySilent"
          THEN /\ dirty' = FALSE /\ UNCHANGED <<box, reg>>
          ELSE /\ box' = IF tell THEN Append(box, Msg("behind", reg.ep, 0, 0, {}, {}, "busy"))
                         ELSE box
               /\ reg' = IF tell THEN [reg EXCEPT !.told = TRUE] ELSE reg
               /\ UNCHANGED dirty
    /\ UNCHANGED table
    /\ UNCHANGED <<up, pos, known, eps, crashes, extras>>
    /\ UNCHANGED subscriber

\* The feed ends: its subscriber's monitor fires after every message it sent.
Crash ==
    /\ up /\ crashes < MaxCrash
    /\ up' = FALSE
    /\ crashes' = crashes + 1
    /\ box' = IF reg.ep > 0 THEN Append(box, Msg("down", reg.ep, 0, 0, {}, {}, "-")) ELSE box
    /\ reg' = NoReg
    /\ dirty' = FALSE
    /\ busyOn' = FALSE
    /\ UNCHANGED table
    /\ UNCHANGED <<pos, known, eps, busies, extras>>
    /\ UNCHANGED subscriber

\* The feed starts: it reads the whole table, so a wake-up lost while it was down is not needed.
Start ==
    /\ ~up
    /\ up' = TRUE
    /\ pos' = clock
    /\ known' = [id \in Ids |-> rows[id].scope]
    /\ UNCHANGED table
    /\ UNCHANGED <<dirty, busyOn, reg, box, eps, crashes, busies, extras>>
    /\ UNCHANGED subscriber

\* The subscribe call: the feed reads its position up to the clock and answers the scope's
\* rows at it, as a new subscription. Messages of the old one stay in the mailbox.
Snapshot ==
    /\ up
    /\ eps' = eps + 1
    /\ IF Break = "SnapshotOldVersion"
       THEN /\ reg' = [ep |-> eps + 1, sent |-> pos, cut |-> FALSE, told |-> FALSE]
            /\ subVer' = pos
            /\ UNCHANGED <<pos, known, dirty, busyOn>>
       ELSE /\ reg' = [ep |-> eps + 1, sent |-> clock, cut |-> FALSE, told |-> FALSE]
            /\ subVer' = clock
            /\ pos' = clock
            /\ known' = [id \in Ids |-> rows[id].scope]
            /\ dirty' = FALSE
            /\ busyOn' = FALSE
    /\ sub' = "live" /\ subEp' = eps + 1 /\ subRows' = Scoped(rows) /\ stale' = FALSE
    /\ UNCHANGED table
    /\ UNCHANGED <<up, box, crashes, busies>>

SubscribeNeeded == sub \in {"none", "redo"} /\ Snapshot /\ UNCHANGED extras
SubscribeAgain == sub = "live" /\ extras < MaxExtra /\ extras' = extras + 1 /\ Snapshot

\* A subscribe whose read is busy: `{:unknown, :store_busy}`, and nothing changes.
SubscribeBusy ==
    /\ up /\ busies < MaxBusy /\ sub # "live"
    /\ busies' = busies + 1
    /\ UNCHANGED table
    /\ UNCHANGED <<up, pos, known, dirty, busyOn, reg, box, eps, crashes, extras>>
    /\ UNCHANGED subscriber

\* The subscriber takes its oldest message.
Receive ==
    /\ box # <<>>
    /\ box' = Tail(box)
    /\ LET m == Head(box)
           mine == m.ep = subEp /\ sub = "live"
           chained == mine /\ m.prev = subVer
       IN CASE m.k = "down" ->
                 /\ sub' = IF m.ep = subEp THEN "none" ELSE sub
                 /\ UNCHANGED <<subEp, subVer, subRows, stale>>
            [] m.k = "behind" ->
                 /\ stale' = (stale \/ mine)
                 /\ sub' = IF mine /\ m.why = "slow" THEN "redo" ELSE sub
                 /\ UNCHANGED <<subEp, subVer, subRows>>
            [] OTHER ->
                 IF chained \/ (Break = "NoChainCheck" /\ sub = "live")
                 THEN /\ subRows' = {r \in subRows : r[1] \notin m.dels
                                                     /\ r[1] \notin {u[1] : u \in m.ups}}
                                    \cup m.ups
                      /\ subVer' = m.ver
                      /\ stale' = FALSE
                      /\ UNCHANGED <<sub, subEp>>
                 ELSE /\ sub' = IF mine THEN "redo" ELSE sub   \* a gap in the chain
                      /\ UNCHANGED <<subEp, subVer, subRows, stale>>
    /\ UNCHANGED table
    /\ UNCHANGED <<up, pos, known, dirty, busyOn, reg, eps, crashes, busies, extras>>

Next ==
    \/ \E id \in Ids, sc \in Scopes : Put(id, sc)
    \/ \E id \in Ids : Delete(id)
    \/ \E f \in Vers : Prune(f)
    \/ ReadOk \/ ReadBusy \/ Crash \/ Start
    \/ SubscribeNeeded \/ SubscribeAgain \/ SubscribeBusy
    \/ Receive

Fairness ==
    /\ WF_vars(ReadOk) /\ WF_vars(Start) /\ WF_vars(SubscribeNeeded) /\ WF_vars(Receive)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------

Kinds == {"batch", "behind", "down"}
Message == [k : Kinds, ep : Nat, prev : Vers, ver : Vers, ups : SUBSET (Ids \X Vers),
            dels : SUBSET Ids, why : {"slow", "busy", "-"}]

TypeOK ==
    /\ clock \in Vers /\ rows \in [Ids -> Row] /\ tombs \in [Ids -> Vers] /\ floor \in Vers
    /\ hist \in [Vers -> [Ids -> Row]]
    /\ up \in BOOLEAN /\ pos \in Vers /\ known \in [Ids -> Scopes \cup {NoScope}]
    /\ dirty \in BOOLEAN /\ busyOn \in BOOLEAN
    /\ reg \in [ep : Nat, sent : Vers, cut : BOOLEAN, told : BOOLEAN]
    /\ box \in Seq(Message)
    /\ sub \in {"none", "live", "redo"} /\ subEp \in Nat /\ subVer \in Vers
    /\ subRows \subseteq Ids \X Vers /\ stale \in BOOLEAN

\* A hole is always seen: a live subscriber's rows are the table's scope at its version.
\* So a row it holds was not deleted, nor moved out, at or before that version.
Consistent == sub = "live" => subRows = Scoped(hist[subVer])

\* A deleted row never comes back: no row a live subscriber holds was deleted between its
\* own version and the subscriber's.
NoResurrect ==
    sub = "live" =>
        \A r \in subRows : \A v \in (r[2] + 1)..subVer : hist[v][r[1]].scope # NoScope

\* "Nothing changed" is told from "events stopped": a live subscriber that was told nothing,
\* has no message waiting, and whose feed runs and owes no read, holds the table's scope now.
Quiet ==
    (sub = "live" /\ ~stale /\ box = <<>> /\ up /\ ~dirty /\ reg.ep = subEp)
        => subRows = Scoped(rows)

\* A busy store is told: while the feed's last read was busy, its live subscriber knows.
BusyTold ==
    (busyOn /\ up /\ reg.ep = subEp /\ reg.ep > 0 /\ ~reg.cut /\ sub = "live")
        => (stale \/ \E i \in 1..Len(box) : box[i].k = "behind" /\ box[i].ep = subEp)

\* No row leaves "all": its every delete is of a row the table no longer holds.
AllOnlyDeletes ==
    Watched = "all" =>
        \A i \in 1..Len(box) :
            box[i].k = "batch" => \A id \in box[i].dels : hist[box[i].ver][id].scope = NoScope

\* A version never goes back within one subscription.
VersionNeverBack ==
    [][(sub = "live" /\ sub' = "live" /\ subEp' = subEp) => subVer' >= subVer]_vars

\* A subscriber that stays subscribed ends with exactly the table's current rows in its scope.
Converge == <>[](sub = "live" /\ subRows = Scoped(rows))

=============================================================================
