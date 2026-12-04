------------------------------ MODULE Records ------------------------------
(***************************************************************************)
(* Records (F-429): features, knowledge articles, proofs and releases,     *)
(* each with a key, typed links between them, a feature's status and its   *)
(* moves, imported aliases, and the rule that a request a person asks in   *)
(* a chat is a feature record before the turn that was asked ends.         *)
(*                                                                         *)
(* Models the records part to come ("Records" in docs/design.md): its one  *)
(* writer and its tables (records, their links, their aliases, the marks   *)
(* of the prompts asked), the part's sweep at its start, and the rule it   *)
(* gives a turn's held Stop. Built in F-430 (the part and its verb), F-431 *)
(* (the moves by framework events) and F-432 (the import of old keys).    *)
(*                                                                         *)
(* A key is a kind and a number. Each kind has one sequence that only      *)
(* grows, and a delete leaves the record as a tombstone, so its key is     *)
(* never handed out again and a link to it, or an alias of it, still names *)
(* it. A link is asked by a call and written by the one writer, which      *)
(* checks it in the transaction that writes it: both ends there and not    *)
(* deleted, and, for `contains`, no cycle with the links written so far.   *)
(* A link to a record deleted later is kept, and reads broken.             *)
(*                                                                         *)
(* A feature's status moves only along Edges below, by a framework event   *)
(* (only along EventEdges) or by hand (an operator or a main session),     *)
(* and each move records who moved it and why. A blocked feature goes      *)
(* back only to the status it was blocked from, or is dropped. `landed` is *)
(* final; `dropped` is left only by hand, to `triage`.                     *)
(*                                                                         *)
(* The starts of delegates (F-431): a start is a row another part writes,  *)
(* pending until it settles as started or never; a started one is tied to  *)
(* a feature and a target by its start's meta. The reader reads the rows   *)
(* past its place in order and the pending ones again, and keeps each      *)
(* settled start, with its move, in one step. A restart may read from an   *)
(* older place (a place lost), so a start may be read again: one kept is   *)
(* never applied again (EventOnce).                                        *)
(*                                                                         *)
(* A request: a person's prompt opens a turn. The agent marks the prompt   *)
(* with a feature in the turn (a new one, or one that is there). A Stop    *)
(* that finds the prompt unmarked is blocked once; any pass of a Stop on   *)
(* an unmarked prompt writes a triage feature from the prompt first        *)
(* (Fallback). The framework may go down: a turn then ends with no hold    *)
(* (Cut), and the part's sweep after its start writes the feature. So a    *)
(* turn that ends through the hold has its record before it ends           *)
(* (RequestKept), and every request asked has one in the end               *)
(* (RequestEventuallyKept).                                                *)
(*                                                                         *)
(* Left abstract: titles, bodies and the project prefix, a field read by a *)
(* pure function at each lookup (`CAT-FEAT-12` resolves to FEAT-12 only   *)
(* while FEAT-12's project has the prefix CAT); which prompt is a request  *)
(* and the `no_request` mark (every prompt here is one); the one block     *)
(* before the fallback (a step that changes nothing); search, list and the *)
(* answers' shapes; who may delete (the operator, through the app). The   *)
(* writer is one process, so each write is one step.                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Records_<value>.cfg that TLC must fail.                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Kinds,        \* the kinds of record; "feature" among them
    MaxPerKind,   \* the numbers each kind's sequence hands out
    LinkTypes,    \* the link types checked
    Aliases,      \* imported old keys
    Requests,     \* prompts a person asks, one turn each
    MaxCreates,   \* creates by hand
    MaxLinks,     \* link and unlink calls
    MaxMoves,     \* status moves, by events and by hand
    MaxRestarts,  \* times the framework goes down
    MaxStarts,    \* starts of delegates the other part writes
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "ReuseKey",      \* a create takes the lowest number no live record holds
    "AliasTaken",    \* an import adds an alias another record already has
    "CycleAllowed",  \* a contains link is written with no cycle check
    "CheckAtAsk",    \* the cycle check reads the links when the call asks, not in the write
    "DropLinks",     \* a delete removes the record's links
    "Jump",          \* an event moves a feature to its target from any status
    "NoReason",      \* a move by hand is written with no reason
    "NoRecord",      \* a Stop on an unmarked prompt passes with no record written
    "NoSweep",       \* the part's start writes no record for a turn that ended while it was down
    "NoKept"         \* a start read again is applied again, its kept outcome not checked
}

ASSUME Break \in Breaks
ASSUME "feature" \in Kinds
ASSUME LinkTypes \subseteq {"contains", "proves", "relates", "blocks", "supersedes", "split_from"}

Keys == Kinds \X (1..MaxPerKind)
Features == {k \in Keys : k[1] = "feature"}
NoKey == <<"none", 0>>

Statuses == {"triage", "research", "development", "review", "test", "landing", "landed",
             "blocked", "dropped"}

\* The statuses work goes through, before it lands.
Active == {"triage", "research", "development", "review", "test", "landing"}

Forward == {<<"triage", "research">>, <<"triage", "development">>,
            <<"research", "development">>, <<"development", "review">>,
            <<"development", "test">>, <<"review", "test">>, <<"test", "landing">>,
            <<"landing", "landed">>}

Back == {<<"research", "triage">>, <<"development", "research">>,
         <<"review", "development">>, <<"test", "development">>,
         <<"landing", "development">>}

Hold == {<<s, "blocked">> : s \in Active} \cup {<<"blocked", s>> : s \in Active}

Drop == {<<s, "dropped">> : s \in Active \cup {"blocked"}} \cup {<<"dropped", "triage">>}

\* The transition table: every move a feature's status may make.
Edges == Forward \cup Back \cup Hold \cup Drop

\* The moves a framework event makes: a research delegate starts (triage to
\* research), a builder starts (to development, again after a review, a test
\* or the gates), a reviewer starts (review), a proof is linked (test), the
\* lander's gates run (landing), the merge (landed). An event never blocks,
\* unblocks, drops or revives.
EventEdges == Forward \cup {<<"review", "development">>, <<"test", "development">>,
                            <<"landing", "development">>}

HandMovers == {"operator", "main"}
Movers == HandMovers \cup {"event", "records"}

ASSUME EventEdges \subseteq Edges

\* The statuses a start's role moves a feature to: research, builder, reviewer.
StartTargets == {"research", "development", "review"}
Starts == 1..MaxStarts

VARIABLES
    next,         \* kind -> the next number of its sequence
    made,         \* keys written, tombstones included
    gone,         \* keys deleted: tombstones
    times,        \* key -> how many records were written under it (ghost)
    status,       \* feature -> its status, "none" before it is made
    blockedFrom,  \* feature -> the status it was blocked from
    last,         \* feature -> its last move: from, to, by, why
    alias,        \* alias -> the keys it resolves to
    links,        \* the links written: <<from, to, type>>
    kept,         \* the links written and not unlinked (ghost)
    pending,      \* links asked, not yet written or refused
    asks,         \* link and unlink calls so far
    moves,        \* status moves so far
    creates,      \* creates by hand so far
    rq,           \* request -> "idle", "open" (its turn runs), "ended"
    cut,          \* request -> its turn ended with the framework down
    mark,         \* request -> the feature its prompt is marked with, or NoKey
    up,           \* the framework runs
    restarts,     \* times it went down
    starts,       \* the starts written so far, numbered 1..starts
    src,          \* start -> "pending", "started" or "never", as its row reads
    tie,          \* start -> <<feature, target>>, its meta
    place,        \* the reader's place: the newest start it read in order (durable)
    done,         \* the starts kept with their outcome (durable)
    pendq,        \* the starts kept pending, read again by id (durable)
    applied       \* start -> how many moves it made (ghost)

startVars == <<starts, src, tie, place, done, pendq, applied>>

vars == <<next, made, gone, times, status, blockedFrom, last, alias, links, kept, pending,
          asks, moves, creates, rq, cut, mark, up, restarts, starts, src, tie, place, done,
          pendq, applied>>

Live == made \ gone

\* The keys reached from S by one contains link or more, within n steps.
Succ(L, S) == {l[2] : l \in {x \in L : x[3] = "contains" /\ x[1] \in S}}
RECURSIVE Closure(_, _, _)
Closure(L, S, n) == IF n = 0 THEN S ELSE Closure(L, S \cup Succ(L, S), n - 1)
Reach0(L, a) == Closure(L, {a}, Cardinality(Keys))
Reach1(L, a) == Closure(L, Succ(L, {a}), Cardinality(Keys))

\* Writing l to L would close a contains cycle: its source is reached from
\* its target, itself included.
MakesCycle(L, l) == l[3] = "contains" /\ l[1] \in Reach0(L, l[2])

-----------------------------------------------------------------------------

Init ==
    /\ next = [k \in Kinds |-> 1]
    /\ made = {}
    /\ gone = {}
    /\ times = [k \in Keys |-> 0]
    /\ status = [f \in Features |-> "none"]
    /\ blockedFrom = [f \in Features |-> "none"]
    /\ last = [f \in Features |-> [from |-> "none", to |-> "none", by |-> "none", why |-> TRUE]]
    /\ alias = [a \in Aliases |-> {}]
    /\ links = {}
    /\ kept = {}
    /\ pending = {}
    /\ asks = 0
    /\ moves = 0
    /\ creates = 0
    /\ rq = [r \in Requests |-> "idle"]
    /\ cut = [r \in Requests |-> FALSE]
    /\ mark = [r \in Requests |-> NoKey]
    /\ up = TRUE
    /\ restarts = 0
    /\ starts = 0
    /\ src = [s \in Starts |-> "none"]
    /\ tie = [s \in Starts |-> NoKey]
    /\ place = 0
    /\ done = {}
    /\ pendq = {}
    /\ applied = [s \in Starts |-> 0]

\* The number a create of kind k takes: the sequence's next, which only
\* grows. Under ReuseKey, the lowest number no live record holds.
Number(k) ==
    IF Break = "ReuseKey"
    THEN LET free == {i \in 1..MaxPerKind : <<k, i>> \notin Live}
         IN IF free = {} THEN MaxPerKind + 1
            ELSE CHOOSE i \in free : \A j \in free : i <= j
    ELSE next[k]

CanCreate(k) == Number(k) <= MaxPerKind

\* The writer's create of a record of kind k by mover `by`, under the key it
\* answers; the other variables are the caller's.
Write(k, by) ==
    LET key == <<k, Number(k)>> IN
    /\ made' = made \cup {key}
    /\ gone' = gone \ {key}
    /\ next' = [next EXCEPT ![k] = Number(k) + 1]
    /\ times' = [times EXCEPT ![key] = @ + 1]
    /\ IF k = "feature"
       THEN /\ status' = [status EXCEPT ![key] = "triage"]
            /\ last' = [last EXCEPT ![key] =
                          [from |-> status[key], to |-> "triage", by |-> by, why |-> TRUE]]
       ELSE UNCHANGED <<status, last>>

\* A create by hand: an operator or a main session.
Create(k, by) ==
    /\ UNCHANGED startVars
    /\ up
    /\ creates < MaxCreates
    /\ CanCreate(k)
    /\ Write(k, by)
    /\ creates' = creates + 1
    /\ UNCHANGED <<blockedFrom, alias, links, kept, pending, asks, moves, rq, cut, mark, up,
                   restarts>>

\* A delete leaves the record as a tombstone, its links kept.
Delete(k) ==
    /\ UNCHANGED startVars
    /\ up
    /\ k \in Live
    /\ gone' = gone \cup {k}
    /\ IF Break = "DropLinks"
       THEN links' = {l \in links : l[1] # k /\ l[2] # k}
       ELSE UNCHANGED links
    /\ UNCHANGED <<next, made, times, status, blockedFrom, last, alias, kept, pending, asks,
                   moves, creates, rq, cut, mark, up, restarts>>

\* An import adds an old key as an alias of a record.
AddAlias(a, k) ==
    /\ UNCHANGED startVars
    /\ up
    /\ k \in made
    /\ k \notin alias[a]
    /\ Break = "AliasTaken" \/ alias[a] = {}
    /\ alias' = [alias EXCEPT ![a] = @ \cup {k}]
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, links, kept, pending,
                   asks, moves, creates, rq, cut, mark, up, restarts>>

\* A call asks for a link. Under CheckAtAsk the cycle check runs here, on
\* the links written so far, and not in the write.
LinkAsk(l) ==
    /\ UNCHANGED startVars
    /\ up
    /\ asks < MaxLinks
    /\ l[1] \in Live /\ l[2] \in Live
    /\ l \notin links /\ l \notin pending
    /\ Break = "CheckAtAsk" => ~MakesCycle(links, l)
    /\ pending' = pending \cup {l}
    /\ asks' = asks + 1
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept, moves,
                   creates, rq, cut, mark, up, restarts>>

\* The writer writes an asked link, or refuses it, in one transaction: both
\* ends live and, for contains, no cycle with what is written.
LinkWrite(l) ==
    /\ UNCHANGED startVars
    /\ up
    /\ l \in pending
    /\ pending' = pending \ {l}
    /\ IF /\ l[1] \in Live /\ l[2] \in Live
          /\ Break \in {"CycleAllowed", "CheckAtAsk"} \/ ~MakesCycle(links, l)
       THEN /\ links' = links \cup {l}
            /\ kept' = kept \cup {l}
       ELSE UNCHANGED <<links, kept>>
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, asks, moves,
                   creates, rq, cut, mark, up, restarts>>

\* An unlink, broken links too. It counts as a link call.
Unlink(l) ==
    /\ UNCHANGED startVars
    /\ up
    /\ asks < MaxLinks
    /\ l \in links
    /\ links' = links \ {l}
    /\ kept' = kept \ {l}
    /\ asks' = asks + 1
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, pending, moves,
                   creates, rq, cut, mark, up, restarts>>

\* The writer moves f to `to`, by `by`, with a reason when `why`.
MoveTo(f, to, by, why) ==
    /\ status' = [status EXCEPT ![f] = to]
    /\ blockedFrom' = IF to = "blocked" THEN [blockedFrom EXCEPT ![f] = status[f]]
                      ELSE blockedFrom
    /\ last' = [last EXCEPT ![f] = [from |-> status[f], to |-> to, by |-> by, why |-> why]]
    /\ moves' = moves + 1
    /\ UNCHANGED <<next, made, gone, times, alias, links, kept, pending, asks, creates, rq, cut,
                   mark, up, restarts>>

\* A framework event (F-431) moves a live feature along its edge, from the
\* status it reads; from any other status it moves nothing. Under Jump it
\* moves the feature to its target whatever the status.
Event(f, to) ==
    /\ UNCHANGED startVars
    /\ up
    /\ moves < MaxMoves
    /\ f \in Live
    /\ IF Break = "Jump"
       THEN to \in {e[2] : e \in EventEdges} /\ to # status[f]
       ELSE <<status[f], to>> \in EventEdges
    /\ MoveTo(f, to, "event", TRUE)

\* A move by hand, through the verb or the app, along any edge of the table;
\* a blocked feature goes back only where it was blocked from, or is dropped.
HandMove(f, to, by) ==
    /\ UNCHANGED startVars
    /\ up
    /\ moves < MaxMoves
    /\ f \in Live
    /\ <<status[f], to>> \in Edges
    /\ status[f] = "blocked" => to \in {blockedFrom[f], "dropped"}
    /\ \E why \in IF Break = "NoReason" THEN BOOLEAN ELSE {TRUE} :
          MoveTo(f, to, by, why)

\* A person asks in a chat; the turn starts, whether or not the framework runs.
Ask(r) ==
    /\ UNCHANGED startVars
    /\ rq[r] = "idle"
    /\ rq' = [rq EXCEPT ![r] = "open"]
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, cut, mark, up, restarts>>

\* The agent marks its prompt with a feature that is there, or a new one.
Record(r) ==
    /\ UNCHANGED startVars
    /\ up
    /\ rq[r] = "open"
    /\ mark[r] = NoKey
    /\ \/ \E f \in Live \cap Features :
             /\ mark' = [mark EXCEPT ![r] = f]
             /\ UNCHANGED <<next, made, gone, times, status, last>>
       \/ /\ CanCreate("feature")
          /\ Write("feature", "main")
          /\ mark' = [mark EXCEPT ![r] = <<"feature", Number("feature")>>]
    /\ UNCHANGED <<blockedFrom, alias, links, kept, pending, asks, moves, creates, rq, cut, up,
                   restarts>>

\* The records part writes a triage feature from the prompt and marks it:
\* before any pass of a Stop on an unmarked prompt (`Fallback`), and in its
\* sweep after a start, for a turn that ended while it was down (`Sweep`).
Kept(r) ==
    /\ UNCHANGED startVars
    /\ up
    /\ mark[r] = NoKey
    /\ CanCreate("feature")
    /\ Write("feature", "records")
    /\ mark' = [mark EXCEPT ![r] = <<"feature", Number("feature")>>]
    /\ UNCHANGED <<blockedFrom, alias, links, kept, pending, asks, moves, creates, rq, cut, up,
                   restarts>>

Fallback(r) == rq[r] = "open" /\ Kept(r)

Sweep(r) == Break # "NoSweep" /\ rq[r] = "ended" /\ Kept(r)

\* The turn's Stop passes once its prompt is marked. Under NoRecord it
\* passes unmarked.
StopPass(r) ==
    /\ UNCHANGED startVars
    /\ up
    /\ rq[r] = "open"
    /\ mark[r] # NoKey \/ Break = "NoRecord"
    /\ rq' = [rq EXCEPT ![r] = "ended"]
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, cut, mark, up, restarts>>

\* The framework is down: a Stop hook's post fails and the turn ends.
Cut(r) ==
    /\ UNCHANGED startVars
    /\ ~up
    /\ rq[r] = "open"
    /\ rq' = [rq EXCEPT ![r] = "ended"]
    /\ cut' = [cut EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, mark, up, restarts>>

\* The framework goes down; a call under way is lost, the rows stay.
Crash ==
    /\ UNCHANGED startVars
    /\ up
    /\ restarts < MaxRestarts
    /\ up' = FALSE
    /\ pending' = {}
    /\ restarts' = restarts + 1
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept, asks,
                   moves, creates, rq, cut, mark>>

\* The framework comes back. Its place may read older than what it kept (a
\* place lost, or read from the source's start), so it reads starts again.
Restart ==
    /\ ~up
    /\ up' = TRUE
    /\ place' \in 0..place
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, rq, cut, mark, restarts>>
    /\ UNCHANGED <<starts, src, tie, done, pendq, applied>>

\* The other part writes a start: pending (its call under way), started, or
\* never (refused), tied by its meta to a feature and a target.
Announce ==
    /\ up
    /\ starts < MaxStarts
    /\ starts' = starts + 1
    /\ \E state \in {"pending", "started", "never"}, f \in Features, to \in StartTargets :
          /\ src' = [src EXCEPT ![starts + 1] = state]
          /\ tie' = [tie EXCEPT ![starts + 1] = <<f, to>>]
    /\ UNCHANGED <<place, done, pendq, applied>>
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, rq, cut, mark, up, restarts>>

\* A pending start settles, whether or not the framework runs.
Settle(s) ==
    /\ src[s] = "pending"
    /\ \E state \in {"started", "never"} : src' = [src EXCEPT ![s] = state]
    /\ UNCHANGED <<starts, tie, place, done, pendq, applied>>
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, rq, cut, mark, up, restarts>>

\* The reader reads start s, the next past its place or one kept pending, and
\* keeps it with its move in one step. A start kept is passed over; under
\* NoKept it is applied again. A started one moves its live feature along its
\* edge, or nothing (event_not_moved).
ReadStart(s) ==
    /\ up
    /\ moves < MaxMoves
    /\ \/ s = place + 1 /\ s <= starts
       \/ s \in pendq
    /\ place' = IF s > place THEN s ELSE place
    /\ UNCHANGED <<starts, src, tie>>
    /\ IF s \in done /\ Break # "NoKept"
       THEN /\ UNCHANGED <<done, pendq, applied, status, blockedFrom, last, moves>>
            /\ UNCHANGED <<next, made, gone, times, alias, links, kept, pending, asks,
                           creates, rq, cut, mark, up, restarts>>
       ELSE IF src[s] = "pending"
       THEN /\ pendq' = pendq \cup {s}
            /\ UNCHANGED <<done, applied, status, blockedFrom, last, moves>>
            /\ UNCHANGED <<next, made, gone, times, alias, links, kept, pending, asks,
                           creates, rq, cut, mark, up, restarts>>
       ELSE LET f == tie[s][1]
                to == tie[s][2]
            IN /\ done' = done \cup {s}
               /\ pendq' = pendq \ {s}
               /\ IF src[s] = "started" /\ f \in Live /\ <<status[f], to>> \in EventEdges
                  THEN /\ MoveTo(f, to, "event", TRUE)
                       /\ applied' = [applied EXCEPT ![s] = @ + 1]
                  ELSE /\ UNCHANGED <<applied, status, blockedFrom, last, moves>>
                       /\ UNCHANGED <<next, made, gone, times, alias, links, kept, pending,
                                      asks, creates, rq, cut, mark, up, restarts>>

Next ==
    \/ \E k \in Kinds, by \in HandMovers : Create(k, by)
    \/ \E k \in Keys : Delete(k)
    \/ \E a \in Aliases, k \in Keys : AddAlias(a, k)
    \/ \E f \in Keys, t \in Keys, ty \in LinkTypes :
          LinkAsk(<<f, t, ty>>) \/ LinkWrite(<<f, t, ty>>) \/ Unlink(<<f, t, ty>>)
    \/ \E f \in Features, to \in Statuses :
          \/ Event(f, to)
          \/ \E by \in HandMovers : HandMove(f, to, by)
    \/ \E r \in Requests :
          Ask(r) \/ Record(r) \/ Fallback(r) \/ Sweep(r) \/ StopPass(r) \/ Cut(r)
    \/ Announce
    \/ \E s \in Starts : Settle(s) \/ ReadStart(s)
    \/ Crash
    \/ Restart

Spec == Init /\ [][Next]_vars

\* The deadline of a Stop's hold and the sweep come; the framework comes back.
LiveSpec ==
    /\ Spec
    /\ WF_vars(Restart)
    /\ \A r \in Requests : WF_vars(Fallback(r)) /\ WF_vars(Sweep(r))

-----------------------------------------------------------------------------
(* What must hold                                                          *)

TypeOK ==
    /\ made \subseteq Keys /\ gone \subseteq made
    /\ \A f \in Features : status[f] \in Statuses \cup {"none"}
    /\ links \subseteq Keys \X Keys \X LinkTypes
    /\ \A r \in Requests : mark[r] \in Features \cup {NoKey}

\* No key is written twice, deletes included, and an alias resolves to one
\* record, a tombstone or not.
KeysUnique ==
    /\ \A k \in Keys : times[k] <= 1
    /\ \A a \in Aliases : Cardinality(alias[a]) <= 1 /\ alias[a] \subseteq made

\* Nothing contains itself, however indirectly; broken links count.
ContainsAcyclic == \A k \in Keys : k \notin Reach1(links, k)

\* Every link written and not unlinked is there; one whose end is a
\* tombstone reads broken (Broken), and is never removed by the delete.
Broken(l) == l[1] \in gone \/ l[2] \in gone
NoLostLink == kept \subseteq links

\* Every change of a feature's status is its create (to triage) or an edge
\* of the table, an event's only along EventEdges, out of blocked only to
\* where it was blocked from or dropped, with its mover and reason recorded.
MoveLegal(f) ==
    status'[f] # status[f] =>
        /\ last'[f] = [from |-> status[f], to |-> status'[f], by |-> last'[f].by, why |-> TRUE]
        /\ last'[f].by \in Movers
        /\ \/ status[f] = "none" /\ status'[f] = "triage"
           \/ /\ <<status[f], status'[f]>> \in Edges
              /\ status[f] = "blocked" => status'[f] \in {blockedFrom[f], "dropped"}
              /\ last'[f].by = "event" => <<status[f], status'[f]>> \in EventEdges

StatusMovesLegal == [][\A f \in Features : MoveLegal(f)]_vars

\* A turn that ended through its hold ended with its prompt marked with a
\* feature record.
RequestKept == \A r \in Requests : rq[r] = "ended" /\ ~cut[r] => mark[r] \in made

\* A prompt's mark names a feature that was written.
MarkIsRecord == \A r \in Requests : mark[r] # NoKey => mark[r] \in made

\* Each start of a delegate moves its feature at most once, however often its
\* row is read: again after a restart from an older place, or while pending.
EventOnce == \A s \in Starts : applied[s] <= 1

\* Every request asked is a feature record in the end, a turn that ended
\* while the framework was down included.
RequestEventuallyKept == \A r \in Requests : rq[r] # "idle" ~> mark[r] # NoKey

=============================================================================
