----------------------------- MODULE HostAgents -----------------------------
(***************************************************************************)
(* What the instance keeps of one agent on another host (F-891, unit 4):   *)
(* its row, its starts' outcomes and its turns, all from the node's facts. *)
(* The rules:                                                              *)
(*                                                                         *)
(* 1. The agent's state comes from its `agent` facts alone. A start's      *)
(*    outcome is kept beside it and never changes it: a start is refused   *)
(*    while an earlier run lives on, too.                                  *)
(* 2. An order to start changes nothing in the state either. The node      *)
(*    tells a state once, so one that is wiped here never comes again.     *)
(* 3. A turn is kept whenever it comes. It may come before the outcome of  *)
(*    its start: the log is read before the start is confirmed.            *)
(* 4. A fact under an older fence changes no state. Its turn is kept, and  *)
(*    is not the agent's. A new fence begins with no state.                *)
(* 5. `gone` belongs to one run. The state of another run ends it.         *)
(*    So each `agent` and `gone` fact names the order that began its run.  *)
(* 6. When the node lost its store, an agent is lost if a run of it may    *)
(*    live: the one its row shows, or a later one that has its start's     *)
(*    outcome and no row yet. Each order with no outcome is unknown. An    *)
(*    end goes out for what may be left there. Only an `agent` fact ends   *)
(*    "lost".                                                              *)
(* 7. A run that may live is shown, under any fence. The last end stands   *)
(*    beside the state: a give-up clears the state and leaves it. A lost   *)
(*    store makes it `left`: a process may be there that the node knows    *)
(*    nothing of. No end and no `gone` says anything of that one. Only a   *)
(*    start that is done ends `left`: a start is refused while a process   *)
(*    answers under the agent's name, known to the node or not. A refused  *)
(*    end takes away no `unknown` either.                                  *)
(* 8. When a person passes over a fact (Link.tla, rule 11), an outcome     *)
(*    counts as unknown: an end so passed over leaves its process in sight.*)
(*    After any other fact of the agent's fence, a `gone` too, the row     *)
(*    keeps what it last said and the agent reads as lost. The next        *)
(*    `agent` fact says what is true again, and ends it. A turn that was   *)
(*    passed over stays with the facts that were, and is no row here.      *)
(*                                                                         *)
(* Models CodingAgentFramework.Sessions.Hosts, in the callbacks `apply:`   *)
(* and `lost:` of CodingAgentFramework.Link.                               *)
(*                                                                         *)
(* What it abstracts. That each order and fact crosses once and in turn,   *)
(* and that the change and the cursor are one commit, is Link.tla's. How   *)
(* the node starts and ends a process is StartLink.tla's: here a start     *)
(* comes to any of its outcomes. The messages are PassedOver.tla's. Who    *)
(* resumes an agent and who takes its report are not built yet. The store  *)
(* is lost and the link comes back in one step.                            *)
(*                                                                         *)
(* Fairness: the node's steps, its writes and that each fact is applied.   *)
(* None for a person, an exit, a turn, a late run or a lost store.         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_HostAgents_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxStarts, \* orders to start the agent
    MaxTurns,  \* turns of one run
    MaxWipes,  \* times the node loses its store
    GivesUp,   \* TRUE: a person may give the agent up, once
    MaxPasses, \* facts that a person passes over
    Break      \* "none", or the rule removed (see Breaks)

Breaks == {
    "none",
    "OutcomeIsState", \* a start's outcome is written as the agent's state
    "OrderResets",    \* an order to start wipes the state
    "TurnNeedsDone",  \* a turn whose start has no outcome yet is dropped
    "StaleCounts",    \* a state under an older fence is taken
    "StaleDropped",   \* a turn under an older fence is dropped
    "StaleIsMine",    \* a turn under an older fence counts as the agent's
    "GoneStays",      \* `gone` of an earlier run stays on the row of the next
    "LostSilent",     \* a lost store changes no row
    "LostByRow",      \* whether an agent is lost is read from its row alone
    "LostStays",      \* an agent that runs again still reads as lost
    "LeftUnsaid",     \* a lost store leaves the last end as it was
    "RefusedHides",   \* an end that was refused takes the place of `left`
    "EndHides",       \* an end that is done, or a `gone`, takes the place of `left`
    "PassedOpen",     \* an order whose outcome was passed over stays open
    "PassedSilent"    \* an agent of which a fact was passed over does not read as lost
}

ASSUME Break \in Breaks /\ GivesUp \in BOOLEAN
ASSUME {MaxStarts, MaxTurns, MaxWipes, MaxPasses} \subseteq Nat

VARIABLES
    \* the instance's rows
    ords,   \* the orders, each [k: "start" or "end", f: its fence]
    out,    \* o -> the outcome applied, or "none"
    fence,  \* the agent's fence
    given,  \* a person gave it up
    row,    \* [st: the state, run: the run it is of, gone: that run was told gone]
    lost,   \* the agent is shown as lost
    ended,  \* [v: how the last end went, or "none"; f: its fence]. "left" is the `unknown` of a
            \* lost store
    base,   \* the orders written before the store was lost: their numbers say nothing now
    kept,   \* the turns kept, each <<run, number>>
    mine,   \* those taken as the agent's
    \* the facts on their way, oldest first: [k, f, o: the order or the run, v]
    facts,
    \* the node's rows
    taken,  \* the orders it is done with
    nrow,   \* [st, run, out: the outcome of the run's start]
    owed,   \* the outcomes not written yet, <<order, outcome>>
    turns,  \* the turns of this run that ended
    tstate, \* the state last told, <<st, run>>
    tturns, \* the turns of this run that were told
    tgone,  \* the run last told gone, or 0
    \* bounds and ghosts
    wipes,
    behind, \* a process of a lost store lives, and the node does not know of it
    told,   \* the turns written as facts, less those a lost store took
    goneOf, \* the runs whose `gone` was applied
    passes,
    over    \* the turns that were passed over

inst == <<ords, out, fence, given, row, lost, ended, base, kept, mine>>
node == <<taken, nrow, owed, turns, tstate, tturns, tgone>>
ghosts == <<wipes, behind, told, goneOf>>
pass == <<passes, over>>
vars == <<inst, facts, node, ghosts, pass>>

MaxOrd == 2 * MaxStarts + MaxWipes
Ords == 1..MaxOrd
NoRow == [st |-> "none", run |-> 0, gone |-> FALSE]
NoRun == [st |-> "none", run |-> 0, out |-> "none"]
States == {"none", "starting", "unknown", "running", "stopped", "refused"}
Living == {"starting", "unknown", "running"}
Outcomes == {"none", "done", "refused", "unknown"}
NoEnd == [v |-> "none", f |-> 0]

Init ==
    /\ ords = <<>> /\ out = [o \in Ords |-> "none"] /\ fence = 1 /\ given = FALSE
    /\ row = NoRow /\ lost = FALSE /\ ended = NoEnd /\ base = 0 /\ kept = {} /\ mine = {}
    /\ facts = <<>>
    /\ taken = 0 /\ nrow = NoRun /\ owed = <<>> /\ turns = 0
    /\ tstate = <<"none", 0>> /\ tturns = 0 /\ tgone = 0
    /\ wipes = 0 /\ behind = FALSE /\ told = {} /\ goneOf = {}
    /\ passes = 0 /\ over = {}

-----------------------------------------------------------------------------
(* The instance *)

IsStart(o) == ords[o].k = "start"
Starts == {o \in 1..Len(ords) : IsStart(o)}
Open == {o \in 1..Len(ords) : out[o] = "none"}
Order(k, f) == Append(ords, [k |-> k, f |-> f])

\* A start is written once each order before it has its outcome (Link.tla, rule 10). The run before
\* it may live on all the same, when its end is unknown.
OrdersStart ==
    /\ Open = {} /\ Cardinality(Starts) < MaxStarts
    /\ ords' = Order("start", fence)
    /\ row' = IF Break = "OrderResets" THEN NoRow ELSE row
    /\ UNCHANGED <<out, fence, given, lost, ended, base, kept, mine, facts, node, ghosts>>

OrdersEnd ==
    /\ ords # <<>> /\ IsStart(Len(ords))
    /\ ords' = Order("end", ords[Len(ords)].f)
    /\ UNCHANGED <<out, fence, given, row, lost, ended, base, kept, mine, facts, node, ghosts>>

\* The give-up moves the fence, and an end goes to the old run.
GiveUp ==
    /\ GivesUp /\ ~given /\ given' = TRUE
    /\ ords # <<>> /\ fence' = fence + 1 /\ row' = NoRow /\ lost' = FALSE
    /\ ords' = IF IsStart(Len(ords)) THEN Order("end", fence) ELSE ords
    /\ UNCHANGED <<out, ended, base, kept, mine, facts, node, ghosts>>

\* What an outcome or a `gone` leaves of the last end.
EndAfter(x) ==
    CASE x.k = "outcome" /\ IsStart(x.o) -> IF x.v = "done" THEN NoEnd ELSE ended
      [] x.k = "outcome" /\ ~IsStart(x.o) ->
           IF \/ ended.v = "left" /\ ~(Break = "RefusedHides" /\ x.v = "refused")
                                  /\ ~(Break = "EndHides" /\ x.v = "done")
              \/ ended.v = "unknown" /\ x.v = "refused"
             THEN ended ELSE [v |-> x.v, f |-> x.f]
      [] x.k = "gone" /\ ended.f = x.f /\ (ended.v = "unknown" \/ Break = "EndHides") -> NoEnd
      [] OTHER -> ended

\* What a fact changes, in one commit.
Applies ==
    /\ facts # <<>> /\ facts' = Tail(facts)
    /\ LET x == Head(facts)
           now == x.f = fence
       IN /\ out' = IF x.k = "outcome" THEN [out EXCEPT ![x.o] = x.v] ELSE out
          /\ ended' = EndAfter(x)
          /\ row' =
               CASE x.k = "agent" /\ (now \/ Break = "StaleCounts") ->
                      [st |-> x.v, run |-> x.o,
                       gone |-> row.gone /\ (row.run = x.o \/ Break = "GoneStays")]
                 [] x.k = "gone" /\ now -> [row EXCEPT !.gone = TRUE]
                 [] x.k = "outcome" /\ Break = "OutcomeIsState" /\ now /\ IsStart(x.o) ->
                      [row EXCEPT !.st = IF x.v = "done" THEN "running" ELSE x.v]
                 [] OTHER -> row
          /\ lost' = (lost /\ ~(x.k = "agent" /\ now /\ Break # "LostStays"))
          /\ LET drop == \/ Break = "TurnNeedsDone" /\ x.k = "turn" /\ out[x.o] = "none"
                         \/ Break = "StaleDropped" /\ ~now
             IN /\ kept' = IF x.k = "turn" /\ ~drop THEN kept \cup {<<x.o, x.v>>} ELSE kept
                /\ mine' = IF x.k = "turn" /\ ~drop /\ (now \/ Break = "StaleIsMine")
                             THEN mine \cup {<<x.o, x.v>>} ELSE mine
          /\ goneOf' = IF x.k = "gone" THEN goneOf \cup {x.o} ELSE goneOf
    /\ UNCHANGED <<ords, fence, given, base, node, wipes, behind, told>>

\* A person passes over the next fact.
Passes ==
    /\ passes < MaxPasses /\ passes' = passes + 1
    /\ facts # <<>> /\ facts' = Tail(facts)
    /\ LET x == Head(facts)
           about == x.k = "outcome"
       IN /\ out' = IF about /\ Break # "PassedOpen" THEN [out EXCEPT ![x.o] = "unknown"] ELSE out
          /\ ended' = IF about THEN EndAfter([x EXCEPT !.v = "unknown"]) ELSE ended
          /\ lost' = (lost \/ (~about /\ x.f = fence /\ Break # "PassedSilent"))
          /\ over' = IF x.k = "turn" THEN over \cup {<<x.o, x.v>>} ELSE over
    /\ UNCHANGED <<ords, fence, given, row, base, kept, mine, node, ghosts>>

-----------------------------------------------------------------------------
(* The node *)

Written == owed = <<>> /\ tstate = <<nrow.st, nrow.run>> /\ tturns = turns
Next1 == taken + 1
Has(k) == Next1 <= Len(ords) /\ ords[Next1].k = k

GoneDue == nrow.st \in {"stopped", "refused"} /\ nrow.out \in {"done", "unknown"} /\ tgone # nrow.run

\* All that is due, in one commit: the outcomes, the state, the turns and `gone`.
Writes ==
    /\ ~Written \/ GoneDue
    /\ LET f == ords[nrow.run].f
           outs == [i \in 1..Len(owed) |->
                      [k |-> "outcome", f |-> ords[owed[i][1]].f, o |-> owed[i][1], v |-> owed[i][2]]]
           state == IF tstate = <<nrow.st, nrow.run>> THEN <<>>
                    ELSE <<[k |-> "agent", f |-> f, o |-> nrow.run, v |-> nrow.st]>>
           reports == [i \in 1..(turns - tturns) |->
                        [k |-> "turn", f |-> f, o |-> nrow.run, v |-> tturns + i]]
           gone == IF GoneDue THEN <<[k |-> "gone", f |-> f, o |-> nrow.run, v |-> 0]>> ELSE <<>>
       IN facts' = facts \o outs \o state \o reports \o gone
    /\ owed' = <<>> /\ tstate' = <<nrow.st, nrow.run>> /\ tturns' = turns
    /\ tgone' = IF GoneDue THEN nrow.run ELSE tgone
    /\ told' = told \cup {<<nrow.run, i>> : i \in (tturns + 1)..turns}
    /\ UNCHANGED <<inst, taken, nrow, turns, wipes, behind, goneOf>>

\* An act is made once all before it is written. A run that lives on refuses the start.
Begins ==
    /\ Has("start") /\ Written /\ ~GoneDue /\ nrow.run # Next1
    /\ IF nrow.st \in Living
         THEN /\ owed' = <<<<Next1, "refused">>>> /\ taken' = Next1
              /\ UNCHANGED <<nrow, turns, tturns>>
         ELSE /\ nrow' = [st |-> "starting", run |-> Next1, out |-> "none"]
              /\ turns' = 0 /\ tturns' = 0 /\ UNCHANGED <<owed, taken>>
    /\ UNCHANGED <<inst, facts, tstate, tgone, ghosts>>

\* It runs, it is refused, or its deadline passes with nothing known. It never runs beside a process
\* that answers under the same name.
Settles(st, outcome) ==
    /\ Has("start") /\ nrow.run = Next1 /\ nrow.st = "starting"
    /\ nrow' = [nrow EXCEPT !.st = st, !.out = outcome]
    /\ owed' = Append(owed, <<Next1, outcome>>) /\ taken' = Next1
    /\ UNCHANGED <<inst, facts, turns, tstate, tturns, tgone, ghosts>>

StartSettles == (~behind /\ Settles("running", "done")) \/ Settles("refused", "refused")
                \/ Settles("unknown", "unknown")

RunsLate ==
    /\ nrow.st = "unknown" /\ ~behind /\ nrow' = [nrow EXCEPT !.st = "running"]
    /\ UNCHANGED <<inst, facts, taken, owed, turns, tstate, tturns, tgone, ghosts>>

\* The log is read as soon as it is written, also before the start is confirmed.
TurnEnds ==
    /\ nrow.st \in Living /\ turns < MaxTurns /\ turns' = turns + 1
    /\ UNCHANGED <<inst, facts, taken, nrow, owed, tstate, tturns, tgone, ghosts>>

Exits ==
    /\ nrow.st \in {"running", "unknown"} /\ nrow' = [nrow EXCEPT !.st = "stopped"]
    /\ UNCHANGED <<inst, facts, taken, owed, turns, tstate, tturns, tgone, ghosts>>

ExitsBehind ==
    /\ behind /\ behind' = FALSE
    /\ UNCHANGED <<inst, facts, node, wipes, told, goneOf>>

\* An end is done, or unknown when the process outlives its deadline.
Ends ==
    /\ Has("end") /\ Written /\ taken' = Next1
    /\ \/ nrow.st \in Living /\ nrow' = [nrow EXCEPT !.st = "stopped"]
          /\ owed' = <<<<Next1, "done">>>>
       \/ nrow.st \in Living /\ owed' = <<<<Next1, "unknown">>>> /\ UNCHANGED nrow
       \/ nrow.st \notin Living /\ UNCHANGED nrow
          /\ owed' = <<<<Next1, IF nrow.st = "none" THEN "refused" ELSE "done">>>>
    /\ UNCHANGED <<inst, facts, turns, tstate, tturns, tgone, ghosts>>

\* The node comes back with a new store. What was on its way is lost with the old one.
ByRow == row.st \notin {"none", "refused"} /\ ~row.gone

\* A start of the agent's that may have begun a run which was not told gone.
ByStart ==
    \E o \in Starts :
        /\ o > base /\ ords[o].f = fence /\ out[o] # "refused"
        /\ o > row.run \/ (o = row.run /\ ~row.gone)

NotOver == lost \/ ByRow \/ (IF Break = "LostByRow" THEN FALSE ELSE ByStart)

\* An open end is `left` too, with each other open order.
Left ==
    IF Break = "LeftUnsaid" THEN ended
    ELSE IF NotOver THEN [v |-> "left", f |-> fence]
    ELSE IF \E o \in Open : ~IsStart(o)
      THEN [v |-> "left", f |-> ords[CHOOSE o \in Open : ~IsStart(o)].f]
    ELSE IF ended.v = "unknown" THEN [ended EXCEPT !.v = "left"] ELSE ended

Wipe ==
    /\ wipes < MaxWipes /\ wipes' = wipes + 1 /\ ords # <<>>
    /\ facts' = <<>> /\ told' = told \cap kept
    /\ out' = [o \in Ords |-> IF o \in Open THEN "unknown" ELSE out[o]]
    /\ behind' = (behind \/ nrow.st \in Living) /\ ended' = Left /\ base' = Len(ords)
    /\ taken' = Len(ords) /\ nrow' = NoRun /\ owed' = <<>> /\ turns' = 0
    /\ tstate' = <<"none", 0>> /\ tturns' = 0 /\ tgone' = 0
    /\ IF NotOver /\ Break # "LostSilent"
         THEN lost' = TRUE /\ ords' = Order("end", fence)
         ELSE UNCHANGED <<lost, ords>>
    /\ UNCHANGED <<fence, given, row, kept, mine, goneOf>>

-----------------------------------------------------------------------------

Steps ==
    \/ OrdersStart \/ OrdersEnd \/ GiveUp \/ Applies \/ Writes \/ Begins \/ StartSettles
    \/ RunsLate \/ TurnEnds \/ Exits \/ ExitsBehind \/ Ends \/ Wipe

Beside == UNCHANGED pass
Next == (Steps /\ Beside) \/ Passes

Fairness ==
    /\ WF_vars(Applies /\ Beside) /\ WF_vars(Writes /\ Beside) /\ WF_vars(Begins /\ Beside)
    /\ WF_vars(StartSettles /\ Beside) /\ WF_vars(Ends /\ Beside)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ Len(ords) <= MaxOrd /\ out \in [Ords -> Outcomes] /\ fence \in 1..2
    /\ row.st \in States /\ row.gone \in BOOLEAN /\ lost \in BOOLEAN /\ behind \in BOOLEAN
    /\ ended.v \in Outcomes \cup {"left"} /\ ended.f \in 0..2 /\ base \in 0..MaxOrd
    /\ mine \subseteq kept /\ taken \in 0..MaxOrd /\ nrow.st \in States /\ nrow.out \in Outcomes

\* The agent shows as over only when that run is.
ShownIsTrue ==
    row.st \in {"stopped", "refused"} /\ row.run = nrow.run /\ nrow.run # 0 => nrow.st \notin Living

\* A process that lives, of any run and under any fence, is in sight: by an open order, by the row,
\* or by an end of which nothing is known.
LivesIsShown ==
    nrow.st \in Living \/ behind => Open # {} \/ NotOver \/ ended.v \in {"unknown", "left"}

\* `gone` on the row is of the run the row shows, unless the agent reads as lost: the state that
\* began its run may have been passed over.
GoneIsOfRun == row.gone /\ ~lost => row.run \in goneOf

\* Only a turn under the agent's fence becomes the agent's.
OnlyMine == [][\A x \in mine' \ mine : ords[x[1]].f = fence]_vars

\* No run of the agent's is left behind in a lost store without a word.
LeftIsShown ==
    [][wipes' # wipes /\ nrow.st \in Living /\ ords[nrow.run].f = fence => lost']_vars

\* Each order gets its outcome.
EverySettles == \A o \in Ords : (o \in Open) ~> (out[o] # "none")

\* No turn that the node told is dropped. One that was passed over is with the facts that were.
TurnsKept == <>[](told \subseteq kept \cup over)

\* The row says in the end what the agent's run is, or that it is lost.
InstanceLearns ==
    <>[](IF nrow.run # 0 /\ ords[nrow.run].f = fence
           THEN \/ row.st = nrow.st /\ row.run = nrow.run /\ ~lost
                \/ passes > 0 /\ lost
           ELSE lost \/ row.st \in {"none", "refused"} \/ row.gone)

=============================================================================
