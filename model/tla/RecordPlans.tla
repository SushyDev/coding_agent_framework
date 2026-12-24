---------------------------- MODULE RecordPlans ----------------------------
(***************************************************************************)
(* Records hold a plan (F-883): the order of a container's members, who    *)
(* set it, one plan of several steps written all or none, and the facts a  *)
(* reader pages through to see what changed.                               *)
(*                                                                         *)
(* Models the part of CodingAgentFramework.Records to come: `place`,       *)
(* `edit`, `plan` and `changes`, and the facts `link` and `unlink` write.  *)
(* It is a spec of its own, and not more of Records.tla, because its rules *)
(* read the order as a sequence and the facts as a growing list, which     *)
(* would multiply every configuration of Records.tla, whose rules read     *)
(* neither. What Records.tla checks (keys, the cycle of `contains`, legal  *)
(* moves, guards, requests) is not checked again here.                     *)
(*                                                                         *)
(* One container, Box, holds members in an order. A member made before the *)
(* order existed is loose: it has no place. The first write to the order   *)
(* gives every loose member a place (Seal), a blocker before what it       *)
(* blocks. The code seals sooner, at the open that adds the column: a run  *)
(* here whose first step seals, so what holds after any Seal holds there.  *)
(* A new member goes last or before a named one when the call says         *)
(* so, and is refused where that contradicts a `blocks` link. When the     *)
(* call says neither ("any"), it takes the last position that contradicts  *)
(* none, and is refused only when there is no such position.               *)
(* A tombstone keeps its place, blocks nothing, and is never named by a    *)
(* step but an unlink.                                                     *)
(* A place the operator set is a pin. A main neither moves, unlinks nor    *)
(* deletes a pinned member, and moves no other member across one. A member *)
(* a main unlinks from an order with a pin leaves its slot, which no       *)
(* answer shows: linked again by a main, it is a move from that slot, so   *)
(* it crosses no pin either. A record that was never there goes anywhere.  *)
(* The slots go with the last pin. A deleted member pins nothing.          *)
(*                                                                         *)
(* A plan is a call: steps, the caller's `seen`, and a key. The writer     *)
(* takes one call at a time (queue), in the order sent. A caller may give  *)
(* up on a call that is still queued or already written, reads `changes`   *)
(* or not, and sends the same plan again under the same key.               *)
(*                                                                         *)
(* `seen` is what a caller claims to have read; `knew` (ghost) is what it  *)
(* did read. NoLostUpdate compares the two. A caller reads one project's   *)
(* changes, so its plan changes only that project's records.               *)
(*                                                                         *)
(* A plan has no delete: only the app deletes, by a single act.            *)
(*                                                                         *)
(* Left abstract: titles, bodies and statuses (an edit and a move are only *)
(* facts of their kind); local names for created records; the limit of 100 *)
(* steps; reasons; several containers (a `blocks` link is checked in each  *)
(* container that holds both ends, each as here).                          *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_RecordPlans_<value>.cfg that TLC must fail.                 *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    Items,         \* the records that may be members
    LooseItems,    \* members at the start, with no place
    Callers,       \* main sessions that send plans
    SingleBy,      \* who writes single acts: "op", "main", "event"
    SingleSteps,   \* the steps a single act may be
    PlanSet,       \* the plans a caller may send, each a sequence of steps
    MaxSingles,    \* single acts, counted only with KeepFacts
    MaxPlans,      \* plans sent, each under its own key
    MaxRetries,    \* times a caller sends one plan again
    PageSize,      \* facts in one page of `changes`
    Far,           \* the records of the other project
    ReadAll,       \* the callers read every project, not only their own
    KeepFacts,     \* FALSE drops the facts, so the order's states are finite
    Break

Breaks == {
    "none",
    "HalfPlan",        \* a refused plan keeps the steps before the refused one
    "NoSeen",          \* a plan is written whatever changed since `seen`
    "SeenAtAsk",       \* `seen` is checked when the call is sent, not in the write
    "AnswerNewest",    \* a plan's answer gives the newest fact as `seen`, read or not
    "ChangedNewest",   \* a caller told `changed` takes the newest fact as `seen`, unread
    "AnyProject",      \* a plan changes a record of a project its caller did not read
    "NoKey",           \* a plan's key is not looked up
    "KeyAfterSeen",    \* the key is looked up after the check of `seen`
    "NextNewest",      \* a page's `next` is the newest fact, not the last one given
    "SinceInclusive",  \* a page gives the fact `since` names again
    "FromOnly",        \* a link's fact belongs only to the project of its source
    "BlockUnchecked",  \* a `blocks` link does not read the order
    "PlaceUnchecked",  \* a place does not read the `blocks` links
    "LinkUnchecked",   \* a new member goes where the call names, whatever it blocks
    "AlwaysLast",      \* a new member with no position named goes to the end, whatever it blocks
    "SealAsListed",    \* loose members get places as listed, whatever blocks them
    "MainPlaces",      \* a main moves a member the operator placed
    "MainCrosses",     \* a main moves a member across one the operator placed
    "MainUnlinks",     \* a main unlinks a member the operator placed
    "MainDeletes",     \* a main deletes a member the operator placed
    "UnlinkForgets"    \* a main's unlink leaves no slot, so a link again crosses a pin
}

ASSUME Break \in Breaks
ASSUME LooseItems \subseteq Items /\ KeepFacts \in BOOLEAN /\ ReadAll \in BOOLEAN

Box == "box"
None == "none"

\* The order `list` shows loose members in: priority, kind, number.
Listed == <<"a", "b", "c">>
ASSUME Items \subseteq {Listed[i] : i \in DOMAIN Listed}

Step(act, a, b) == [act |-> act, a |-> a, b |-> b]

\* Steps and plans the configurations name.
OrderSteps ==
    {Step("in", x, y) : x \in Items, y \in Items \cup {"last", "any"}}
    \cup {Step("place", x, y) : x \in Items, y \in Items \cup {"last"}}
    \cup {Step(act, x, None) : act \in {"out", "release", "delete"}, x \in Items}
    \cup {Step(act, x, y) : act \in {"block", "unblock"}, x \in Items, y \in Items}
UpTo2(S) == {<<s>> : s \in S} \cup {<<s, t>> : s \in S, t \in S}

EditSteps == {Step("create", "new", None), Step("edit", "a", None), Step("move", "a", None)}
EditPlansWide == UpTo2(EditSteps)
EditPlans == {<<Step("create", "new", None)>>, <<Step("edit", "a", None)>>,
              <<Step("edit", "a", None), Step("move", "a", None)>>}
EventSteps == {Step("move", "a", None), Step("edit", "a", None)}

MixSteps == {Step("in", "b", "any"), Step("place", "b", "a"), Step("block", "a", "b"),
             Step("edit", "a", None)}
MixPlans == UpTo2(MixSteps)
MixSingles == {Step("in", "a", "any"), Step("in", "b", "any"), Step("out", "b", None),
               Step("block", "a", "b")}

FarSteps == {Step("edit", "a", None), Step("edit", "b", None), Step("block", "a", "b"),
             Step("block", "b", "a"), Step("unblock", "b", "a")}
FarPlans == {<<Step("edit", "a", None)>>, <<Step("edit", "b", None)>>,
             <<Step("block", "a", "b")>>}
NoPlans == {}
NoSteps == {}

VARIABLES
    w,        \* what is written: order (slots included), loose, slots, pins, blocks,
              \* gone, facts, and noops (ghost)
    opPins,   \* the live members the operator placed, by its own acts alone (ghost)
    sides,    \* <<x, y>>: x stood before y, one of them placed by the operator (ghost)
    kept,     \* the plans applied: key and the `seen` of the answer
    queue,    \* calls sent, not yet taken by the writer
    call,     \* caller -> its last call: st, key, steps, tries
    seen,     \* caller -> the newest fact it claims to have read
    knew,     \* caller -> the facts it did read, its own plans' included (ghost)
    paged,    \* caller -> the facts `changes` gave it (ghost)
    twice,    \* a page gave a caller a fact it had been given (ghost)
    singles, asks

vars == <<w, opPins, sides, kept, queue, call, seen, knew, paged, twice, singles, asks>>

-----------------------------------------------------------------------------
(* The order                                                               *)

Range(o) == {o[i] : i \in DOMAIN o}
Pos(o, x) == CHOOSE i \in DOMAIN o : o[i] = x
Without(o, x) == SelectSeq(o, LAMBDA y : y # x)
Insert(o, x, before) ==
    LET r == Without(o, x) IN
    IF before = "last" THEN Append(r, x)
    ELSE LET i == Pos(r, before)
         IN SubSeq(r, 1, i - 1) \o <<x>> \o SubSeq(r, i, Len(r))

\* The live pairs of o the blocks links bl put the other way round.
Wrong(o, bl, dead) ==
    {p \in bl : /\ p[1] \in Range(o) \ dead /\ p[2] \in Range(o) \ dead
                /\ Pos(o, p[1]) > Pos(o, p[2])}

\* The blocks links that name x: a place or a new link is checked on these alone.
Of(bl, x) == {p \in bl : x \in {p[1], p[2]}}

\* Loose members get places in the order listed, each after what blocks it.
RECURSIVE Topo(_, _, _)
Topo(o, left, bl) ==
    IF left = {} THEN o
    ELSE LET free == IF Break = "SealAsListed" THEN left
                     ELSE {x \in left : ~\E y \in left : <<y, x>> \in bl}
             x == Listed[CHOOSE i \in DOMAIN Listed :
                           /\ Listed[i] \in free
                           /\ \A j \in 1..(i - 1) : Listed[j] \notin free]
         IN Topo(Append(o, x), left \ {x}, bl)
\* x put at each position of o that contradicts no blocks link, by position.
At(o, x, i) == SubSeq(o, 1, i - 1) \o <<x>> \o SubSeq(o, i, Len(o))
Fitting(o, x, bl, dead) ==
    {i \in 1..(Len(o) + 1) : Wrong(At(o, x, i), Of(bl, x), dead) = {}}

Seal(v) == [v EXCEPT !.order = Topo(v.order, v.loose, v.blocks), !.loose = {}]

\* The records reached from S by blocks links.
RECURSIVE Reach(_, _, _)
Reach(bl, S, n) ==
    IF n = 0 THEN S ELSE Reach(bl, S \cup {p[2] : p \in {q \in bl : q[1] \in S}}, n - 1)
Cycle(bl, a, b) == a \in Reach(bl, {b}, Cardinality(Items))

Refused(v) == [ok |-> FALSE, did |-> FALSE, v |-> v]
Did(v) == [ok |-> TRUE, did |-> TRUE, v |-> v]
Already(v) == [ok |-> TRUE, did |-> FALSE, v |-> v]

LivePins(v) == v.pins \ v.gone

\* The live pins before x in o: a main's act never changes them.
PinsBefore(v, o, x) == {p \in LivePins(v) \ {x} : Pos(o, p) < Pos(o, x)}
Crosses(v, from, o, x) == PinsBefore(v, from, x) # PinsBefore(v, o, x)

\* With no live pin left, the slots go.
Tidy(v) == IF LivePins(v) # {} THEN v
           ELSE [v EXCEPT !.order = SelectSeq(@, LAMBDA y : y \notin v.slots), !.slots = {}]

\* What step s by `by` does to v: refused, done, or already so.
Do(v, s, by) ==
    LET a == s.a
        b == s.b
        dead == v.gone
        members == (Range(v.order) \ v.slots) \cup v.loose
        z == Seal(v)
    IN
    CASE s.act = "create" -> Did(v)
      [] s.act \in {"edit", "move"} -> IF a \in dead THEN Refused(v) ELSE Did(v)
      [] s.act = "delete" ->
           IF a \in dead \/ (by # "op" /\ a \in v.pins /\ Break # "MainDeletes") THEN Refused(v)
           ELSE Did(Tidy([v EXCEPT !.gone = @ \cup {a}]))
      [] s.act = "in" ->
           IF a \in dead \/ (b \notin {"last", "any"} /\ (b = a \/ b \notin members \ dead))
           THEN Refused(v)
           ELSE IF a \in members THEN Already(v)
           ELSE LET slots == v.slots \ {a}
                    rest == Without(z.order, a)
                    fit == Fitting(rest, a, v.blocks, dead \cup slots)
                    \* With no position that fits, the end, which the check below refuses.
                    o == IF b # "any" THEN Insert(z.order, a, b)
                         ELSE IF fit = {} \/ Break = "AlwaysLast" THEN Append(rest, a)
                         ELSE At(rest, a, CHOOSE i \in fit : \A j \in fit : j <= i)
                    unread == \/ Break = "LinkUnchecked" /\ b # "any"
                              \/ Break = "AlwaysLast" /\ b = "any"
                IN IF \/ by # "op" /\ a \in v.slots /\ Crosses(v, z.order, o, a)
                      \/ ~unread /\ Wrong(o, Of(v.blocks, a), dead \cup slots) # {}
                   THEN Refused(v)
                   ELSE Did([z EXCEPT !.order = o, !.slots = slots,
                                      !.pins = IF by = "op" /\ b # "any" THEN @ \cup {a} ELSE @])
      [] s.act = "out" ->
           IF a \notin members THEN Already(v)
           ELSE IF by # "op" /\ a \in LivePins(v) /\ Break # "MainUnlinks" THEN Refused(v)
           ELSE IF /\ by # "op" /\ a \notin dead /\ LivePins(v) \ {a} # {}
                   /\ Break # "UnlinkForgets"
           THEN Did([v EXCEPT !.slots = @ \cup {a}, !.pins = @ \ {a}])
           ELSE Did(Tidy([v EXCEPT !.order = Without(@, a), !.loose = @ \ {a}, !.pins = @ \ {a}]))
      [] s.act = "place" ->
           IF \/ a \notin members \ dead
              \/ b # "last" /\ (b = a \/ b \notin members \ dead)
              \/ by # "op" /\ a \in v.pins /\ Break # "MainPlaces"
           THEN Refused(v)
           ELSE LET o == Insert(z.order, a, b)
                    pins == IF by = "op" THEN v.pins \cup {a} ELSE v.pins
                IN IF \/ /\ by # "op" /\ a \notin v.pins /\ Crosses(v, z.order, o, a)
                         /\ Break # "MainCrosses"
                      \/ Break # "PlaceUnchecked" /\ Wrong(o, Of(v.blocks, a), dead \cup v.slots) # {}
                   THEN Refused(v)
                   ELSE IF o = v.order /\ pins = v.pins THEN Already(v)
                   ELSE Did([z EXCEPT !.order = o, !.pins = pins])
      [] s.act = "release" ->
           IF by # "op" \/ a \notin members \ dead THEN Refused(v)
           ELSE IF a \notin v.pins THEN Already(v)
           ELSE Did(Tidy([v EXCEPT !.pins = @ \ {a}]))
      [] s.act = "block" ->
           IF a \in dead \/ b \in dead \/ Cycle(v.blocks, a, b) THEN Refused(v)
           ELSE IF <<a, b>> \in v.blocks THEN Already(v)
           ELSE IF Break # "BlockUnchecked" /\ Wrong(v.order, {<<a, b>>}, dead \cup v.slots) # {} THEN Refused(v)
           ELSE Did([v EXCEPT !.blocks = @ \cup {<<a, b>>}])
      [] s.act = "unblock" ->
           IF <<a, b>> \notin v.blocks THEN Already(v)
           ELSE Did([v EXCEPT !.blocks = @ \ {<<a, b>>}])

-----------------------------------------------------------------------------
(* The facts                                                               *)

\* What a step changes: two steps with the same touch change the same thing.
Touch(s) ==
    CASE s.act \in {"edit", "move"} -> <<s.act, s.a, None>>
      [] s.act = "delete" -> <<"all", s.a, None>>
      [] s.act = "create" -> <<"new", None, None>>
      [] s.act \in {"in", "out", "place", "release"} -> <<"order", Box, None>>
      [] s.act \in {"block", "unblock"} -> <<"pair", s.a, s.b>>

\* The record a fact is of, and the other one it names.
Rec(s) == IF s.act \in {"in", "out"} THEN Box ELSE s.a
Other(s) == CASE s.act \in {"in", "out"} -> s.a
              [] s.act \in {"place", "release"} -> Box
              [] s.act \in {"block", "unblock"} -> s.b
              [] OTHER -> None

Conflict(s, f) ==
    CASE s.act = "create" -> FALSE
      [] OTHER -> f.touch = Touch(s)

\* The facts newer than n that change what a step of the plan changes.
Newer(steps, n, facts) ==
    {i \in DOMAIN facts : i > n /\ \E j \in DOMAIN steps : Conflict(steps[j], facts[i])}

\* A fact belongs to the project of each record it names.
Belongs(f) == ReadAll \/ f.rec \notin Far \/ (f.other # None /\ f.other \notin Far)
Given(f) == IF Break = "FromOnly" THEN ReadAll \/ f.rec \notin Far ELSE Belongs(f)

\* A step may be in a plan of a caller that read only its own project: every
\* fact that changes what the step changes belongs to that project.
Mine(s) == ReadAll \/ CASE s.act \in {"in", "out", "place", "release"} -> Box \notin Far
                         [] s.act \in {"block", "unblock"} -> s.a \notin Far \/ s.b \notin Far
                         [] OTHER -> s.a \notin Far

\* Step i of plan `key` (0 for a single act) written, with its one fact.
Written(r, s, by, key, i, stale) ==
    IF ~KeepFacts THEN r.v
    ELSE IF r.did
    THEN [r.v EXCEPT !.facts = Append(@, [touch |-> Touch(s), rec |-> Rec(s), other |-> Other(s),
                                          by |-> by, plan |-> key, step |-> i, stale |-> stale])]
    ELSE [r.v EXCEPT !.noops = @ \cup {<<key, i>>}]

-----------------------------------------------------------------------------

Idle == [st |-> "idle", key |-> 0, steps |-> <<>>, tries |-> 0]

Acyclic(bl) == \A p \in bl : ~Cycle(bl \ {p}, p[1], p[2])

Init ==
    /\ \E bl \in SUBSET {p \in LooseItems \X LooseItems : p[1] # p[2]} :
          /\ Acyclic(bl)
          /\ w = [order |-> <<>>, loose |-> LooseItems, slots |-> {}, pins |-> {}, blocks |-> bl,
                  gone |-> {}, facts |-> <<>>, noops |-> {}]
    /\ opPins = {}
    /\ sides = {}
    /\ kept = {}
    /\ queue = <<>>
    /\ call = [c \in Callers |-> Idle]
    /\ seen = [c \in Callers |-> 0]
    /\ knew = [c \in Callers |-> {}]
    /\ paged = [c \in Callers |-> {}]
    /\ twice = FALSE
    /\ singles = 0
    /\ asks = 0

\* What the operator placed after its act s, read from its acts alone.
PinsAfter(s, did) ==
    CASE s.act = "place" \/ (s.act = "in" /\ did /\ s.b # "any") -> opPins \cup {s.a}
      [] s.act \in {"out", "release", "delete"} -> opPins \ {s.a}
      [] OTHER -> opPins

\* The sides seen so far, with those of v's members now. An act of the
\* operator on a member forgets that member's sides.
SidesAfter(v, pins, forget) ==
    LET shown == Range(v.order) \ (v.slots \cup v.gone)
        now == {p \in shown \X shown : p[1] # p[2] /\ Pos(v.order, p[1]) < Pos(v.order, p[2])}
        old == {p \in sides : p[1] \notin forget /\ p[2] \notin forget}
    IN {p \in old \cup now : p[1] \in pins \/ p[2] \in pins}

\* One act of its own, in its own transaction.
Single(by, s) ==
    /\ KeepFacts => singles < MaxSingles
    /\ LET r == Do(w, s, by) IN
       /\ r.did
       /\ w' = Written(r, s, by, 0, 0, FALSE)
       /\ opPins' = IF by = "op" THEN PinsAfter(s, r.did) ELSE opPins
       /\ sides' = SidesAfter(w', opPins', IF by = "op" THEN {s.a} ELSE {})
    /\ singles' = IF KeepFacts THEN singles + 1 ELSE singles
    /\ UNCHANGED <<kept, queue, call, seen, knew, paged, twice, asks>>

Request(c, key, steps) ==
    [by |-> c, key |-> key, steps |-> steps, seen |-> seen[c], knew |-> knew[c]]

\* A caller sends a new plan. Under SeenAtAsk what changed is read here.
Ask(c) ==
    /\ call[c].st \in {"idle", "applied", "refused"}
    /\ asks < MaxPlans
    /\ \E steps \in PlanSet :
          /\ Break = "SeenAtAsk" => Newer(steps, seen[c], w.facts) = {}
          /\ call' = [call EXCEPT ![c] = [st |-> "wait", key |-> asks + 1, steps |-> steps, tries |-> 0]]
          /\ queue' = Append(queue, Request(c, asks + 1, steps))
    /\ asks' = asks + 1
    /\ UNCHANGED <<w, opPins, sides, kept, seen, knew, paged, twice, singles>>

\* The caller's call times out, written or not: an unknown answer.
GiveUp(c) ==
    /\ call[c].st = "wait"
    /\ call[c].tries < MaxRetries
    /\ call' = [call EXCEPT ![c].st = "unknown"]
    /\ UNCHANGED <<w, opPins, sides, kept, queue, seen, knew, paged, twice, singles, asks>>

\* It sends the same steps under the same key, with the `seen` it has now.
Retry(c) ==
    /\ call[c].st = "unknown"
    /\ call' = [call EXCEPT ![c].st = "wait", ![c].tries = @ + 1]
    /\ queue' = Append(queue, Request(c, call[c].key, call[c].steps))
    /\ UNCHANGED <<w, opPins, sides, kept, seen, knew, paged, twice, singles, asks>>

\* The steps from i on, each on what the ones before it wrote.
RECURSIVE Run(_, _, _)
Run(v, q, i) ==
    IF i > Len(q.steps) THEN [ok |-> TRUE, v |-> v]
    ELSE LET s == q.steps[i]
             r == Do(v, s, "main")
             stale == \E j \in DOMAIN w.facts : Conflict(s, w.facts[j]) /\ j \notin q.knew
         IN IF ~r.ok THEN [ok |-> FALSE, v |-> v]
            ELSE Run(Written(r, s, "main", q.key, i, stale), q, i + 1)

\* The answer reaches the caller while it waits, and this is its last call.
Answer(q, st, ans) ==
    /\ IF call[q.by].st = "wait" /\ ~\E i \in 2..Len(queue) : queue[i].by = q.by
       THEN /\ call' = [call EXCEPT ![q.by].st = st]
            /\ seen' = [seen EXCEPT ![q.by] = IF ans > @ THEN ans ELSE @]
            /\ knew' = [knew EXCEPT ![q.by] =
                          @ \cup {i \in DOMAIN w'.facts : w'.facts[i].plan = q.key}]
       ELSE UNCHANGED <<call, seen, knew>>

\* The writer takes the next call and writes it in one transaction: the key
\* first, then what changed since `seen`, then the steps.
Take ==
    /\ queue # <<>>
    /\ LET q == Head(queue)
           done == {k \in kept : k.key = q.key}
           changed == /\ Break \notin {"NoSeen", "SeenAtAsk"}
                      /\ Newer(q.steps, q.seen, w.facts) # {}
           away == Break # "AnyProject" /\ \E i \in DOMAIN q.steps : ~Mine(q.steps[i])
           again == done # {} /\ Break # "NoKey" /\ ~(Break = "KeyAfterSeen" /\ changed)
       IN IF again
          THEN /\ UNCHANGED <<w, kept>>
               /\ Answer(q, "applied", (CHOOSE k \in done : TRUE).seen)
          ELSE IF changed \/ away
          THEN /\ UNCHANGED <<w, kept>>
               /\ Answer(q, "refused", IF Break = "ChangedNewest" THEN Len(w.facts) ELSE 0)
          ELSE LET r == Run(w, q, 1)
                   \* Nothing of its project was written between `seen` and this plan.
                   all == ~\E i \in DOMAIN w.facts : i > q.seen /\ Belongs(w.facts[i])
                   ans == IF all \/ Break = "AnswerNewest" THEN Len(r.v.facts) ELSE q.seen
               IN IF r.ok
                  THEN /\ w' = r.v
                       /\ kept' = kept \cup {[key |-> q.key, seen |-> ans]}
                       /\ Answer(q, "applied", ans)
                  ELSE /\ w' = IF Break = "HalfPlan" THEN r.v ELSE w
                       /\ UNCHANGED kept
                       /\ Answer(q, "refused", 0)
    /\ queue' = Tail(queue)
    /\ sides' = SidesAfter(w', opPins, {})
    /\ UNCHANGED <<opPins, paged, twice, singles, asks>>

\* A caller reads one page of `changes` from its `seen`.
Read(c) ==
    /\ call[c].st # "wait"
    /\ LET from == IF Break = "SinceInclusive" THEN seen[c] ELSE seen[c] + 1
           there == {i \in DOMAIN w.facts : i >= from /\ Given(w.facts[i])}
           page == {i \in there : Cardinality({j \in there : j < i}) < PageSize}
           last == CHOOSE i \in page : \A j \in page : j <= i
       IN /\ page # {}
          /\ seen' = [seen EXCEPT ![c] = IF Break = "NextNewest" THEN Len(w.facts) ELSE last]
          /\ knew' = [knew EXCEPT ![c] = @ \cup page]
          /\ paged' = [paged EXCEPT ![c] = @ \cup page]
          /\ twice' = (twice \/ page \cap paged[c] # {})
    /\ UNCHANGED <<w, opPins, sides, kept, queue, call, singles, asks>>

Next ==
    \/ \E by \in SingleBy, s \in SingleSteps : Single(by, s)
    \/ \E c \in Callers : Ask(c) \/ GiveUp(c) \/ Retry(c) \/ Read(c)
    \/ Take

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold                                                          *)

TypeOK ==
    /\ Range(w.order) \cap w.loose = {} /\ Range(w.order) \cup w.loose \subseteq Items
    /\ Cardinality(Range(w.order)) = Len(w.order)
    /\ w.pins \subseteq Range(w.order) \ w.slots /\ w.slots \subseteq Range(w.order)
    /\ LivePins(w) = {} => w.slots = {}
    /\ \A c \in Callers : seen[c] \in 0..Len(w.facts)

\* The steps of plan `key` that were written, or found already so.
StepsOf(key) == {w.facts[i].step : i \in {j \in DOMAIN w.facts : w.facts[j].plan = key}}
                \cup {n[2] : n \in {m \in w.noops : m[1] = key}}

\* A plan is written whole or not at all.
AllOrNone == \A c \in Callers :
    call[c].key # 0 => StepsOf(call[c].key) \in {{}, DOMAIN call[c].steps}

\* No step of a plan changes what a fact its caller never read had changed.
NoLostUpdate == \A i \in DOMAIN w.facts : ~w.facts[i].stale

\* No live member stands before a live member that blocks it.
OrderKeepsBlocks == Wrong(w.order, w.blocks, w.gone \cup w.slots) = {}

\* What the operator placed is there until the operator takes it out, and no
\* member is ever seen on its other side but by an act of the operator on one
\* of the two, however often a main unlinks it and links it again.
OperatorOrder ==
    /\ LivePins(w) = opPins
    /\ \A p \in sides : <<p[2], p[1]>> \notin sides

\* A plan sent twice under one key is written once.
PlanOnce == \A i, j \in DOMAIN w.facts :
    /\ w.facts[i].plan # 0
    /\ w.facts[i].plan = w.facts[j].plan
    /\ w.facts[i].step = w.facts[j].step
    => i = j

\* A caller told `refused` has nothing written; told `applied`, all of it.
AnswerTrue == \A c \in Callers :
    /\ call[c].st = "refused" => StepsOf(call[c].key) = {}
    /\ call[c].st = "applied" => StepsOf(call[c].key) = DOMAIN call[c].steps

\* `changes` skips no fact of the project, and gives none twice.
PagesWhole ==
    /\ ~twice
    /\ \A c \in Callers, i \in DOMAIN w.facts :
          i <= seen[c] /\ Belongs(w.facts[i]) => i \in knew[c]

=============================================================================
