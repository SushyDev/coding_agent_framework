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
(* (the moves by framework events), F-432 (the import of old keys) and    *)
(* F-558 (an app's own table and guards) and F-578 (a feature's type and *)
(* its key words): CodingAgentFramework.Records and Records.Status.       *)
(*                                                                         *)
(* A key is a kind and a number. Each kind has one sequence that only      *)
(* grows, and a delete leaves the record as a tombstone, so its key is     *)
(* never handed out again and a link to it, or an alias of it, still names *)
(* it. A link is asked by a call and written by the one writer, which      *)
(* checks it in the transaction that writes it: both ends there and not    *)
(* deleted, and, for `contains` and `blocks`, no cycle with the links      *)
(* written so far. A link to a record deleted later is kept, and reads     *)
(* broken.                                                                 *)
(*                                                                         *)
(* The status table is a constant (F-558; `Records.Status`): its states,   *)
(* its final states (possibly none), the state a create writes, and its    *)
(* edges, each taken by an event or by hand only. An edge to "left" goes   *)
(* back to the state left for a blocking state. A feature's status moves   *)
(* only along the table, by a framework event (only along event edges) or  *)
(* by hand (an operator or a main session), when the app's guard holds,    *)
(* read in the write's own transaction; each move records who moved it    *)
(* and why. DefaultEdges is caf's feature table, where `landed` is final;  *)
(* AppEdges is an app's table with no final state, where done reopens.     *)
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
(* A feature's key words (F-578): the words that name the feature kind,  *)
(* `FEAT` always, the instance's shown word and its aliases (`WORK`).     *)
(* Every word names the same record for a number, and a key that resolved *)
(* once always resolves to it (KeyResolvesForever). A feature's type is   *)
(* in the instance's declared set or none (TypeInSet); when the instance  *)
(* requires one, a create by hand without it is refused                   *)
(* (TypedWhenRequired). The part's own filing of a request writes no      *)
(* type, and a feature made before the instance declared types has none:  *)
(* both stay valid.                                                       *)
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
    Statuses,     \* the table's states
    Finals,       \* the states no edge leaves; possibly none
    Start,        \* the state a create writes
    TEdges,       \* the table's edges: <<from, to, how>>, `to` "left" for the state left
    StartTargets, \* the states a delegate's start may name
    Guarded,      \* the states the example guard reads the links for
    Closed,       \* the states the example guard counts as closed
    FeatureWords, \* the words that name the feature kind: "FEAT", the shown one, aliases
    Types,        \* the feature types the instance declares; possibly none
    AskTypes,     \* the types a call may name: Types and some outside it
    TypeRequired, \* a create by hand must name a type
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "ReuseKey",      \* a create takes the lowest number no live record holds
    "AliasTaken",    \* an import adds an alias another record already has
    "CycleAllowed",  \* a contains or blocks link is written with no cycle check
    "CheckAtAsk",    \* the cycle check reads the links when the call asks, not in the write
    "DropLinks",     \* a delete removes the record's links
    "Jump",          \* an event moves a feature to its target from any status
    "NoReason",      \* a move by hand is written with no reason
    "NoRecord",      \* a Stop on an unmarked prompt passes with no record written
    "NoSweep",       \* the part's start writes no record for a turn that ended while it was down
    "NoKept",        \* a start read again is applied again, its kept outcome not checked
    "GuardAtAsk",    \* a hand move's guard reads the links when the call asks, not in the write
    "DropAlias",     \* a create drops the alias words, so a key that resolved stops resolving
    "TypeOutside"    \* a create or an update writes a type outside the declared set
}

\* How an edge may be taken: "event" by an event or by hand, "hand" by hand only.
Hows == {"event", "hand"}

ASSUME Break \in Breaks
ASSUME "feature" \in Kinds
ASSUME LinkTypes \subseteq {"contains", "proves", "relates", "blocks", "supersedes", "split_from"}
ASSUME "left" \notin Statuses /\ "none" \notin Statuses
ASSUME Finals \subseteq Statuses /\ Start \in Statuses
ASSUME TEdges \subseteq Statuses \X (Statuses \cup {"left"}) \X Hows
\* The start's check (`Status.new/1`): no edge leaves a final state.
ASSUME \A e \in TEdges : e[1] \notin Finals
ASSUME "FEAT" \in FeatureWords /\ Types \subseteq AskTypes /\ "none" \notin AskTypes
ASSUME TypeRequired \in BOOLEAN
ASSUME StartTargets \subseteq Statuses /\ Guarded \subseteq Statuses /\ Closed \subseteq Statuses

Keys == Kinds \X (1..MaxPerKind)
Features == {k \in Keys : k[1] = "feature"}
NoKey == <<"none", 0>>

\* The states a move into keeps the state it left: those with an edge back to it.
Blocking == {e[1] : e \in {x \in TEdges : x[2] = "left"}}

\* The edges as pairs, "left" read as any state (for Jump's targets and TypeOK).
EventEdges == {<<e[1], e[2]>> : e \in {x \in TEdges : x[3] = "event"}}

\* caf's feature table (the default; `Records.Status`). `landed` is final.
DefaultStatuses == {"triage", "research", "development", "review", "test", "landing",
                    "landed", "blocked", "dropped"}
DefaultActive == {"triage", "research", "development", "review", "test", "landing"}
DefaultEdges ==
    {<<e[1], e[2], "event">> :
        e \in {<<"triage", "research">>, <<"triage", "development">>,
               <<"research", "development">>, <<"development", "review">>,
               <<"development", "test">>, <<"review", "test">>, <<"test", "landing">>,
               <<"landing", "landed">>, <<"review", "development">>,
               <<"test", "development">>, <<"landing", "development">>}}
    \cup {<<"research", "triage", "hand">>, <<"development", "research", "hand">>}
    \cup {<<s, "blocked", "hand">> : s \in DefaultActive}
    \cup {<<"blocked", "left", "hand">>}
    \cup {<<s, "dropped", "hand">> : s \in DefaultActive \cup {"blocked"}}
    \cup {<<"dropped", "triage", "hand">>}

\* An embedding app's table (F-558): no final state, and done and dropped
\* reopen to the backlog.
AppStatuses == {"backlog", "active", "blocked", "done", "dropped"}
AppEdges ==
    {<<"backlog", "active", "event">>, <<"active", "backlog", "hand">>,
     <<"backlog", "blocked", "hand">>, <<"active", "blocked", "hand">>,
     <<"blocked", "left", "hand">>, <<"active", "done", "hand">>,
     <<"backlog", "dropped", "hand">>, <<"active", "dropped", "hand">>,
     <<"blocked", "dropped", "hand">>, <<"done", "backlog", "hand">>,
     <<"dropped", "backlog", "hand">>}

HandMovers == {"operator", "main"}
Movers == HandMovers \cup {"event", "records"}

Starts == 1..MaxStarts

VARIABLES
    next,         \* kind -> the next number of its sequence
    made,         \* keys written, tombstones included
    gone,         \* keys deleted: tombstones
    times,        \* key -> how many records were written under it (ghost)
    status,       \* feature -> its status, "none" before it is made
    blockedFrom,  \* feature -> the state it left for a blocking state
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
    applied,      \* start -> how many moves it made (ghost)
    asked,        \* hand moves asked and checked, not yet written (GuardAtAsk only)
    words,        \* the words a lookup reads as the feature kind now
    ftype,        \* feature -> its type, or "none"
    maker         \* feature -> "hand" or "records", who created it (ghost)

startVars == <<starts, src, tie, place, done, pendq, applied>>

vars == <<next, made, gone, times, status, blockedFrom, last, alias, links, kept, pending,
          asks, moves, creates, rq, cut, mark, up, restarts, starts, src, tie, place, done,
          pendq, applied, asked, words, ftype, maker>>

typeVars == <<words, ftype, maker>>

Live == made \ gone

\* The moves feature f may make now by `hows`: "left" is the state it left.
Taken(f, hows) == {<<e[1], IF e[2] = "left" THEN blockedFrom[f] ELSE e[2]>> :
                      e \in {x \in TEdges : x[3] \in hows}}

\* The keys reached from S by one link of type ty or more, within n steps.
Succ(L, S, ty) == {l[2] : l \in {x \in L : x[3] = ty /\ x[1] \in S}}
RECURSIVE Closure(_, _, _, _)
Closure(L, S, ty, n) == IF n = 0 THEN S ELSE Closure(L, S \cup Succ(L, S, ty), ty, n - 1)
Reach0(L, a, ty) == Closure(L, {a}, ty, Cardinality(Keys))
Reach1(L, a, ty) == Closure(L, Succ(L, {a}, ty), ty, Cardinality(Keys))

\* The link types the write checks for cycles.
Acyclic == {"contains", "blocks"}

\* Writing l to L would close a cycle of its type: its source is reached from
\* its target, itself included.
MakesCycle(L, l) == l[3] \in Acyclic /\ l[1] \in Reach0(L, l[2], l[3])

\* The guard (F-558): an app's predicate, read by the write in its own
\* transaction, on the record, the move and its links. The design's other
\* rules never read it, so they hold for any guard; this one stands for the
\* app's "done needs every child closed", so that it reads what links write.
Children(f) == {l[2] : l \in {x \in links : x[1] = f /\ x[3] = "contains"}}
GuardOK(f, to) == to \in Guarded => \A c \in Children(f) \cap Features : status[c] \in Closed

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
    /\ asked = {}
    /\ words = FeatureWords
    /\ ftype = [f \in Features |-> "none"]
    /\ maker = [f \in Features |-> "none"]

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
Write(k, by, ty) ==
    LET key == <<k, Number(k)>> IN
    /\ made' = made \cup {key}
    /\ gone' = gone \ {key}
    /\ next' = [next EXCEPT ![k] = Number(k) + 1]
    /\ times' = [times EXCEPT ![key] = @ + 1]
    /\ IF k = "feature"
       THEN /\ status' = [status EXCEPT ![key] = Start]
            /\ last' = [last EXCEPT ![key] =
                          [from |-> status[key], to |-> Start, by |-> by, why |-> TRUE]]
            /\ ftype' = [ftype EXCEPT ![key] = ty]
            /\ maker' = [maker EXCEPT ![key] = IF by \in HandMovers THEN "hand" ELSE by]
       ELSE UNCHANGED <<status, last, ftype, maker>>
    \* Under DropAlias a create after the first leaves only the word "FEAT".
    /\ words' = IF Break = "DropAlias" /\ made # {} THEN {"FEAT"} ELSE words

\* The types a create or an update may write: one in the declared set; under
\* TypeOutside, any a call names.
Writable == IF Break = "TypeOutside" THEN AskTypes ELSE Types

\* A create of kind k may take type ty: a feature's is in the set, or none
\* when the instance does not require one; another kind takes none.
CreateType(k, ty) ==
    IF k = "feature" THEN ty \in Writable \cup (IF TypeRequired THEN {} ELSE {"none"})
    ELSE ty = "none"

\* A create by hand: an operator or a main session.
Create(k, by) ==
    /\ UNCHANGED startVars
    /\ up
    /\ creates < MaxCreates
    /\ CanCreate(k)
    /\ \E ty \in AskTypes \cup {"none"} : CreateType(k, ty) /\ Write(k, by, ty)
    /\ creates' = creates + 1
    /\ UNCHANGED <<blockedFrom, alias, links, kept, pending, asks, moves, rq, cut, mark, up,
                   restarts, asked>>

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
                   moves, creates, rq, cut, mark, up, restarts, asked>>

\* An import adds an old key as an alias of a record.
AddAlias(a, k) ==
    /\ UNCHANGED startVars
    /\ up
    /\ k \in made
    /\ k \notin alias[a]
    /\ Break = "AliasTaken" \/ alias[a] = {}
    /\ alias' = [alias EXCEPT ![a] = @ \cup {k}]
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, links, kept, pending,
                   asks, moves, creates, rq, cut, mark, up, restarts, asked>>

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
                   creates, rq, cut, mark, up, restarts, asked>>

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
                   creates, rq, cut, mark, up, restarts, asked>>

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
                   creates, rq, cut, mark, up, restarts, asked>>

\* The writer moves f to `to`, by `by`, with a reason when `why`. A move into
\* a blocking state keeps the state it left.
MoveTo(f, to, by, why) ==
    /\ status' = [status EXCEPT ![f] = to]
    /\ blockedFrom' = IF to \in Blocking THEN [blockedFrom EXCEPT ![f] = status[f]]
                      ELSE blockedFrom
    /\ last' = [last EXCEPT ![f] = [from |-> status[f], to |-> to, by |-> by, why |-> why]]
    /\ moves' = moves + 1
    /\ UNCHANGED <<next, made, gone, times, alias, links, kept, pending, asks, creates, rq, cut,
                   mark, up, restarts>>

\* A framework event (F-431) moves a live feature along its edge, from the
\* status it reads, when the guard holds; else it moves nothing. Under Jump
\* it moves the feature to its target whatever the status.
Event(f, to) ==
    /\ UNCHANGED startVars
    /\ up
    /\ moves < MaxMoves
    /\ f \in Live
    /\ IF Break = "Jump"
       THEN to \in {e[2] : e \in EventEdges} /\ to # status[f]
       ELSE <<status[f], to>> \in Taken(f, {"event"})
    /\ GuardOK(f, to)
    /\ MoveTo(f, to, "event", TRUE)
    /\ UNCHANGED asked

\* A move by hand, through the verb or the app, along any edge of the table,
\* its guard read in the write.
HandMove(f, to, by) ==
    /\ UNCHANGED startVars
    /\ Break # "GuardAtAsk"
    /\ up
    /\ moves < MaxMoves
    /\ f \in Live
    /\ <<status[f], to>> \in Taken(f, Hows)
    /\ GuardOK(f, to)
    /\ \E why \in IF Break = "NoReason" THEN BOOLEAN ELSE {TRUE} :
          MoveTo(f, to, by, why)
    /\ UNCHANGED asked

\* Under GuardAtAsk a move by hand is checked when the call asks: its edge
\* and its guard, on what is written then.
HandAsk(f, to, by) ==
    /\ UNCHANGED startVars
    /\ Break = "GuardAtAsk"
    /\ up
    /\ moves < MaxMoves
    /\ f \in Live
    /\ <<status[f], to>> \in Taken(f, Hows)
    /\ GuardOK(f, to)
    /\ <<f, to, by>> \notin asked
    /\ asked' = asked \cup {<<f, to, by>>}
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, rq, cut, mark, up, restarts>>

\* ... and written later along its edge, its guard not read again.
HandWrite(f, to, by) ==
    /\ UNCHANGED startVars
    /\ up
    /\ moves < MaxMoves
    /\ <<f, to, by>> \in asked
    /\ asked' = asked \ {<<f, to, by>>}
    /\ f \in Live
    /\ <<status[f], to>> \in Taken(f, Hows)
    /\ MoveTo(f, to, by, TRUE)

\* An update sets or changes a live feature's type, to one in the set (F-578).
SetType(f, ty) ==
    /\ up
    /\ f \in Live
    /\ ty \in Writable
    /\ ty # ftype[f]
    /\ ftype' = [ftype EXCEPT ![f] = ty]
    /\ UNCHANGED <<words, maker>>
    /\ UNCHANGED startVars
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, rq, cut, mark, up, restarts, asked>>

\* A person asks in a chat; the turn starts, whether or not the framework runs.
Ask(r) ==
    /\ UNCHANGED startVars
    /\ rq[r] = "idle"
    /\ rq' = [rq EXCEPT ![r] = "open"]
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, cut, mark, up, restarts, asked>>

\* The agent marks its prompt with a feature that is there, or a new one.
Record(r) ==
    /\ UNCHANGED startVars
    /\ up
    /\ rq[r] = "open"
    /\ mark[r] = NoKey
    /\ \/ \E f \in Live \cap Features :
             /\ mark' = [mark EXCEPT ![r] = f]
             /\ UNCHANGED <<next, made, gone, times, status, last, typeVars>>
       \/ /\ CanCreate("feature")
          /\ \E ty \in AskTypes \cup {"none"} : CreateType("feature", ty) /\ Write("feature", "main", ty)
          /\ mark' = [mark EXCEPT ![r] = <<"feature", Number("feature")>>]
    /\ UNCHANGED <<blockedFrom, alias, links, kept, pending, asks, moves, creates, rq, cut, up,
                   restarts, asked>>

\* The records part writes a triage feature from the prompt and marks it:
\* before any pass of a Stop on an unmarked prompt (`Fallback`), and in its
\* sweep after a start, for a turn that ended while it was down (`Sweep`).
Kept(r) ==
    /\ UNCHANGED startVars
    /\ up
    /\ mark[r] = NoKey
    /\ CanCreate("feature")
    /\ Write("feature", "records", "none")
    /\ mark' = [mark EXCEPT ![r] = <<"feature", Number("feature")>>]
    /\ UNCHANGED <<blockedFrom, alias, links, kept, pending, asks, moves, creates, rq, cut, up,
                   restarts, asked>>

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
                   pending, asks, moves, creates, cut, mark, up, restarts, asked>>

\* The framework is down: a Stop hook's post fails and the turn ends.
Cut(r) ==
    /\ UNCHANGED startVars
    /\ ~up
    /\ rq[r] = "open"
    /\ rq' = [rq EXCEPT ![r] = "ended"]
    /\ cut' = [cut EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, mark, up, restarts, asked>>

\* The framework goes down; a call under way is lost, the rows stay.
Crash ==
    /\ UNCHANGED startVars
    /\ up
    /\ restarts < MaxRestarts
    /\ up' = FALSE
    /\ pending' = {}
    /\ asked' = {}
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
                   pending, asks, moves, creates, rq, cut, mark, restarts, asked>>
    /\ UNCHANGED <<starts, src, tie, done, pendq, applied>>
    /\ UNCHANGED typeVars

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
                   pending, asks, moves, creates, rq, cut, mark, up, restarts, asked>>

\* A pending start settles, whether or not the framework runs.
Settle(s) ==
    /\ src[s] = "pending"
    /\ \E state \in {"started", "never"} : src' = [src EXCEPT ![s] = state]
    /\ UNCHANGED <<starts, tie, place, done, pendq, applied>>
    /\ UNCHANGED <<next, made, gone, times, status, blockedFrom, last, alias, links, kept,
                   pending, asks, moves, creates, rq, cut, mark, up, restarts, asked>>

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
                           creates, rq, cut, mark, up, restarts, asked>>
       ELSE IF src[s] = "pending"
       THEN /\ pendq' = pendq \cup {s}
            /\ UNCHANGED <<done, applied, status, blockedFrom, last, moves>>
            /\ UNCHANGED <<next, made, gone, times, alias, links, kept, pending, asks,
                           creates, rq, cut, mark, up, restarts, asked>>
       ELSE LET f == tie[s][1]
                to == tie[s][2]
            IN /\ done' = done \cup {s}
               /\ pendq' = pendq \ {s}
               /\ IF src[s] = "started" /\ f \in Live /\ <<status[f], to>> \in Taken(f, {"event"})
                     /\ GuardOK(f, to)
                  THEN /\ MoveTo(f, to, "event", TRUE)
                       /\ UNCHANGED asked
                       /\ applied' = [applied EXCEPT ![s] = @ + 1]
                  ELSE /\ UNCHANGED <<applied, status, blockedFrom, last, moves>>
                       /\ UNCHANGED <<next, made, gone, times, alias, links, kept, pending,
                                      asks, creates, rq, cut, mark, up, restarts, asked>>

\* The steps that write a type or the key words: creates and updates.
TypeNext ==
    \/ \E k \in Kinds, by \in HandMovers : Create(k, by)
    \/ \E r \in Requests : Record(r) \/ Fallback(r) \/ Sweep(r)
    \/ \E f \in Features, ty \in AskTypes : SetType(f, ty)

\* Every other step leaves them as they are.
OtherNext ==
    \/ \E k \in Keys : Delete(k)
    \/ \E a \in Aliases, k \in Keys : AddAlias(a, k)
    \/ \E f \in Keys, t \in Keys, ty \in LinkTypes :
          LinkAsk(<<f, t, ty>>) \/ LinkWrite(<<f, t, ty>>) \/ Unlink(<<f, t, ty>>)
    \/ \E f \in Features, to \in Statuses :
          \/ Event(f, to)
          \/ \E by \in HandMovers :
                HandMove(f, to, by) \/ HandAsk(f, to, by) \/ HandWrite(f, to, by)
    \/ \E r \in Requests :
          Ask(r) \/ StopPass(r) \/ Cut(r)
    \/ Announce
    \/ \E s \in Starts : Settle(s) \/ ReadStart(s)
    \/ Crash
    \/ Restart

Next == TypeNext \/ (OtherNext /\ UNCHANGED typeVars)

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
    /\ \A f \in Features : blockedFrom[f] \in Statuses \cup {"none"}
    /\ links \subseteq Keys \X Keys \X LinkTypes
    /\ \A r \in Requests : mark[r] \in Features \cup {NoKey}

\* No key is written twice, deletes included, and an alias resolves to one
\* record, a tombstone or not.
KeysUnique ==
    /\ \A k \in Keys : times[k] <= 1
    /\ \A a \in Aliases : Cardinality(alias[a]) <= 1 /\ alias[a] \subseteq made

\* Nothing contains itself, however indirectly; broken links count.
ContainsAcyclic == \A k \in Keys : k \notin Reach1(links, k, "contains")

\* Nothing blocks itself, however indirectly (F-558): an app's blocking reads them.
BlocksAcyclic == \A k \in Keys : k \notin Reach1(links, k, "blocks")

\* Every link written and not unlinked is there; one whose end is a
\* tombstone reads broken (Broken), and is never removed by the delete.
Broken(l) == l[1] \in gone \/ l[2] \in gone
NoLostLink == kept \subseteq links

\* Every change of a feature's status is its create (to Start) or an edge of
\* the table, whatever the table: an event's only along an event edge, an
\* edge to "left" only to the state left, with its mover and reason recorded.
MoveLegal(f) ==
    status'[f] # status[f] =>
        /\ last'[f] = [from |-> status[f], to |-> status'[f], by |-> last'[f].by, why |-> TRUE]
        /\ last'[f].by \in Movers
        /\ \/ status[f] = "none" /\ status'[f] = Start
           \/ /\ <<status[f], status'[f]>> \in Taken(f, Hows)
              /\ last'[f].by = "event" => <<status[f], status'[f]>> \in Taken(f, {"event"})

StatusMovesLegal == [][\A f \in Features : MoveLegal(f)]_vars

\* A final state is never left: `landed` in caf's table; none in an app's
\* table that reopens.
FinalStays == [][\A f \in Features : status[f] \in Finals => status'[f] = status[f]]_vars

\* Every move held its guard on the links and statuses as written when it was
\* written, not as they read when it was asked.
GuardsHeld ==
    [][\A f \in Features :
         status[f] # "none" /\ status'[f] # status[f] => GuardOK(f, status'[f])]_vars

\* A turn that ended through its hold ended with its prompt marked with a
\* feature record.
RequestKept == \A r \in Requests : rq[r] = "ended" /\ ~cut[r] => mark[r] \in made

\* A prompt's mark names a feature that was written.
MarkIsRecord == \A r \in Requests : mark[r] # NoKey => mark[r] \in made

\* Each start of a delegate moves its feature at most once, however often its
\* row is read: again after a restart from an older place, or while pending.
EventOnce == \A s \in Starts : applied[s] <= 1

\* The record a key `word-n` names: the feature of number n while `word` is
\* one of the words, a tombstone included; none otherwise.
Resolve(w, n) == IF w \in words /\ <<"feature", n>> \in made THEN <<"feature", n>> ELSE NoKey

\* Every word names the same record for a number.
WordsOneRecord ==
    \A w1, w2 \in words, n \in 1..MaxPerKind :
        Resolve(w1, n) # NoKey => Resolve(w2, n) = Resolve(w1, n)

\* A key that resolved once resolves to the same record ever after (F-578).
KeyResolvesForever ==
    [][\A w \in FeatureWords, n \in 1..MaxPerKind :
         Resolve(w, n) # NoKey => Resolve(w, n)' = Resolve(w, n)]_vars

\* A feature's type is one the instance declares, or none.
TypeInSet == \A f \in Features : ftype[f] \in Types \cup {"none"}

\* When the instance requires a type, every feature created by hand has one;
\* the part's own filing of a request ("records") may have none.
TypedWhenRequired ==
    TypeRequired => \A f \in Features : maker[f] = "hand" => ftype[f] # "none"

\* Every request asked is a feature record in the end, a turn that ended
\* while the framework was down included.
RequestEventuallyKept == \A r \in Requests : rq[r] # "idle" ~> mark[r] # NoKey

=============================================================================
