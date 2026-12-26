---------------------------- MODULE OwnersAsked ----------------------------
(***************************************************************************)
(* How one check of the Scheduler asks the leases' owners (F-944). A lease *)
(* names its holder, a kind and a key, and each kind has one owner. The    *)
(* check reads the unreleased leases, asks each kind once for all its keys *)
(* in one read, and then acts on its answers lease by lease. Before F-944  *)
(* it asked once for each lease, with up to three reads each.              *)
(*                                                                         *)
(* One read of many keys brings what one read of one key did not have:     *)
(*   - an answer may leave out one key, or say it is unknown, while the    *)
(*     others are known: such a key's work never counts as ended;          *)
(*   - the owner's file may be busy, for all of its keys at once: its      *)
(*     leases stay as they are, and the other kinds are asked all the same;*)
(*   - the Scheduler's own store may turn busy halfway through the acts:   *)
(*     the leases acted on stay so, and the answers left over are dropped. *)
(* A key may hold a lease again once its last one is released, as a        *)
(* delegate's row does for its next turn. So an answer is worth nothing    *)
(* after its check: kept, it would end the next lease.                     *)
(*                                                                         *)
(* Models CodingAgentFramework.Scheduler: check/1 (Look, Finish), the      *)
(* read of one kind (`ask_kind/3`: Ask, LeavesOut, KindBusy) and the acts  *)
(* on its answers (`answered/3`: Act, StoreBusy); and the owners' answers, *)
(* CodingAgentFramework.Delegates.Work, CodingAgentFramework.Jobs.Work,    *)
(* CodingAgentFramework.Mains.Work and CodingAgentFramework.Runs, each its *)
(* `states/2`.                                                             *)
(*                                                                         *)
(* Left abstract: how long an unknown answer may last (Schedule.tla's      *)
(* GoneByBound); what a mark holds (PassSkip.tla): here it is only whether *)
(* one is kept; that the work of a key ends once for each of its leases    *)
(* (Delegate.tla). A grant is the Scheduler's own step, so none comes      *)
(* between a check's read of the leases and its acts.                      *)
(*                                                                         *)
(* Breaks: "KeepsAnswers" (the answers of a check that a busy store ended  *)
(* are used by the next) and "LeftOutIsEnded" (a key that the answer       *)
(* leaves out counts as ended) fail ReleasesOnlyEnded; "SilentMarks" (a    *)
(* check with an answer missing keeps its mark) fails NoMarkWhenMissed;    *)
(* "BusyStopsAll" (a kind's busy file ends the check, as before F-944)     *)
(* fails EndedIsReleased.                                                  *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxTurns,  \* the leases a key holds, one after another
    MaxFails,  \* the reads and writes that fail and later succeed
    Stuck,     \* the kinds whose file is always busy
    Break      \* "none", or the bug checked

Kinds == {"a", "b"}
Keys == {"a1", "a2", "b1"}
KindOf(k) == IF k = "b1" THEN "b" ELSE "a"

VARIABLES
    work,    \* key -> "live" or "ended", in its owner's table
    held,    \* key -> it has an unreleased lease
    turns,   \* key -> its turns so far
    phase,   \* "idle", "ask" (a kind is asked next), "act" (its answers are acted on)
    todo,    \* the kinds this check has not asked yet
    left,    \* the keys whose answers are not acted on yet
    got,     \* key -> the answer: "live", "ended", "out" (left out), or "none"
    missed,  \* an answer of this check is missing
    mark,    \* the last check left a mark
    fails

vars == <<work, held, turns, phase, todo, left, got, missed, mark, fails>>

-----------------------------------------------------------------------------

Nothing == [k \in Keys |-> "none"]

Init ==
    /\ work = [k \in Keys |-> "ended"]
    /\ held = [k \in Keys |-> FALSE]
    /\ turns = [k \in Keys |-> 0]
    /\ phase = "idle"
    /\ todo = {}
    /\ left = {}
    /\ got = Nothing
    /\ missed = FALSE
    /\ mark = FALSE
    /\ fails = 0

\* The owner writes its row live before the lease is asked for.
Begin(k) ==
    /\ work[k] = "ended"
    /\ ~held[k]
    /\ turns[k] < MaxTurns
    /\ work' = [work EXCEPT ![k] = "live"]
    /\ turns' = [turns EXCEPT ![k] = @ + 1]
    /\ UNCHANGED <<held, phase, todo, left, got, missed, mark, fails>>

Grant(k) ==
    /\ phase = "idle"
    /\ work[k] = "live"
    /\ ~held[k]
    /\ held' = [held EXCEPT ![k] = TRUE]
    /\ UNCHANGED <<work, turns, phase, todo, left, got, missed, mark, fails>>

\* The work ends at any time, also between the owner's answer and the act on it.
WorkEnds(k) ==
    /\ held[k]
    /\ work[k] = "live"
    /\ work' = [work EXCEPT ![k] = "ended"]
    /\ UNCHANGED <<held, turns, phase, todo, left, got, missed, mark, fails>>

\* A check starts: it reads the unreleased leases. A kind that holds none is not asked.
Look ==
    /\ phase = "idle"
    /\ phase' = "ask"
    /\ todo' = {KindOf(k) : k \in {j \in Keys : held[j]}}
    /\ missed' = FALSE
    /\ mark' = FALSE
    /\ UNCHANGED <<work, held, turns, left, got, fails>>

Of(kind) == {k \in Keys : held[k] /\ KindOf(k) = kind}

Answer(k) == IF Break = "KeepsAnswers" /\ got[k] # "none" THEN got[k] ELSE work[k]

\* The kinds are asked in any order: no rule leans on one.
Ask(kind) ==
    /\ phase = "ask"
    /\ kind \in todo
    /\ kind \notin Stuck
    /\ phase' = "act"
    /\ todo' = todo \ {kind}
    /\ left' = Of(kind)
    /\ got' = [k \in Keys |-> IF k \in Of(kind) THEN Answer(k) ELSE got[k]]
    /\ UNCHANGED <<work, held, turns, missed, mark, fails>>

\* The answer leaves out one key, or says that it could not read it.
LeavesOut(kind, out) ==
    /\ phase = "ask"
    /\ kind \in todo
    /\ kind \notin Stuck
    /\ out \in Of(kind)
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ phase' = "act"
    /\ todo' = todo \ {kind}
    /\ left' = Of(kind)
    /\ got' = [k \in Keys |->
                 IF k = out THEN "out" ELSE IF k \in Of(kind) THEN Answer(k) ELSE got[k]]
    /\ missed' = TRUE
    /\ UNCHANGED <<work, held, turns, mark>>

\* The kind's file is busy: none of its leases is touched, and the next kind is asked.
KindBusy(kind) ==
    /\ phase = "ask"
    /\ kind \in todo
    /\ \/ /\ kind \in Stuck
          /\ UNCHANGED fails
       \/ /\ kind \notin Stuck
          /\ fails < MaxFails
          /\ fails' = fails + 1
    /\ missed' = TRUE
    /\ IF Break = "BusyStopsAll"
       THEN phase' = "idle" /\ todo' = {}
       ELSE phase' = phase /\ todo' = todo \ {kind}
    /\ UNCHANGED <<work, held, turns, left, got, mark>>

Ends(k) == got[k] = "ended" \/ (Break = "LeftOutIsEnded" /\ got[k] = "out")

Act(k) ==
    /\ phase = "act"
    /\ k \in left
    /\ held' = IF Ends(k) THEN [held EXCEPT ![k] = FALSE] ELSE held
    /\ left' = left \ {k}
    /\ UNCHANGED <<work, turns, phase, todo, got, missed, mark, fails>>

Acted ==
    /\ phase = "act"
    /\ left = {}
    /\ phase' = "ask"
    /\ UNCHANGED <<work, held, turns, todo, left, got, missed, mark, fails>>

Dropped == IF Break = "KeepsAnswers" THEN got ELSE Nothing

\* The Scheduler's own store turns busy at an act: the check ends there.
StoreBusy ==
    /\ phase = "act"
    /\ left # {}
    /\ fails < MaxFails
    /\ fails' = fails + 1
    /\ phase' = "idle"
    /\ todo' = {}
    /\ left' = {}
    /\ got' = Dropped
    /\ missed' = TRUE
    /\ UNCHANGED <<work, held, turns, mark>>

Finish ==
    /\ phase = "ask"
    /\ todo = {}
    /\ phase' = "idle"
    /\ got' = Nothing
    /\ mark' = (~missed \/ Break = "SilentMarks")
    /\ UNCHANGED <<work, held, turns, todo, left, missed, fails>>

Asks == \E kind \in Kinds : Ask(kind) \/ KindBusy(kind) \/ \E k \in Keys : LeavesOut(kind, k)
Acts == (\E k \in Keys : Act(k)) \/ Acted \/ StoreBusy
Check == Look \/ Asks \/ Acts \/ Finish

Next ==
    \/ \E k \in Keys : Begin(k) \/ Grant(k) \/ WorkEnds(k)
    \/ Check

\* The tick brings a check again and again, and each check ends.
Spec == Init /\ [][Next]_vars /\ WF_vars(Check)

-----------------------------------------------------------------------------

TypeOK ==
    /\ work \in [Keys -> {"live", "ended"}]
    /\ held \in [Keys -> BOOLEAN]
    /\ turns \in [Keys -> 0..MaxTurns]
    /\ phase \in {"idle", "ask", "act"}
    /\ todo \subseteq Kinds
    /\ left \subseteq Keys
    /\ got \in [Keys -> {"none", "live", "ended", "out"}]
    /\ missed \in BOOLEAN
    /\ mark \in BOOLEAN
    /\ fails \in 0..MaxFails

\* No lease is released while its work lives.
ReleasesOnlyEnded == [][\A k \in Keys : held[k] /\ ~held'[k] => work[k] = "ended"]_vars

\* A check with an answer missing leaves no mark, so the next check passes.
NoMarkWhenMissed == phase = "idle" /\ mark => ~missed

\* A lease whose work ended is released, whatever file of another kind stays busy.
EndedIsReleased ==
    \A k \in Keys :
        KindOf(k) \notin Stuck => ((held[k] /\ work[k] = "ended") ~> ~held[k])

=============================================================================
