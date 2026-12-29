------------------------------ MODULE HostSeat ------------------------------
(***************************************************************************)
(* The seats of the agents on another host (F-891, unit 7). A host takes a *)
(* number of agents at once, its cap. The instance keeps a seat for each,  *)
(* and the host's node starts, resumes and ends them by orders. The rules: *)
(*                                                                         *)
(* 1. A start that was asked waits as a row of the instance, with its      *)
(*    reason: no seat is free, or the node runs another commit of the app. *)
(*    It is no order yet and holds no seat. Once both reasons are gone,    *)
(*    the seat and the order are written in one transaction.               *)
(* 2. Only the node's word frees a seat: the agent ended by an order, or   *)
(*    it is gone and will not be resumed. Silence never does, however long *)
(*    it lasts. Nor does a give-up: it moves the agent's work elsewhere,   *)
(*    but its process may still run here, so the seat goes with the end of *)
(*    that process. (A host that never comes back is removed by a person,  *)
(*    with all its seats.)                                                 *)
(* 3. An agent whose process is gone is resumed once, in the seat it has.  *)
(*    If the commits differ then, the resume waits and keeps the seat.     *)
(* 4. An order to start names the commit it was written under. A node that *)
(*    runs another one refuses it, and the start waits again (rule 1): an  *)
(*    order can lie unsent while the app and the node are upgraded. It     *)
(*    keeps its seat meanwhile, so no other start passes it.               *)
(* 5. The node refuses to start an agent when an end "now" of the same     *)
(*    agent is stored behind the start. Nobody wants that agent any more,  *)
(*    and its first turn would be paid for nothing. The end is then done   *)
(*    at once. An end that waits for the agent's messages refuses no       *)
(*    start: the start's first message is one of them. The model has the   *)
(*    end "now" alone.                                                     *)
(* 6. A start that the node refused for another reason is over, and frees  *)
(*    its seat. A start or an end that is unknown keeps the seat: the      *)
(*    process may run. It goes at the run's `gone`, or at a later end.     *)
(* 7. After an end that is unknown, the node's own healer ends what is     *)
(*    left. Its `gone` tells the instance. When its last try failed, it    *)
(*    says so once, `left`, and tries no more. The seat stays, and the     *)
(*    instance shows the agent to a person. They end the process on the    *)
(*    host, or order one more end, which gives the healer new tries.       *)
(* 8. When the node lost its store, each agent with an open order or a run *)
(*    keeps its seat. That node knows nothing of the process, so neither   *)
(*    an end nor a `gone` of it frees the seat. A person's word does.      *)
(* 9. When a person removes the host, its starts are over and its seats    *)
(*    are noted. That changes the instance's rows alone: the host may be   *)
(*    off, and goes on later with the orders it has stored. One that it    *)
(*    has not is never sent. If the host comes back, each agent noted gets *)
(*    one more end, and the host no new seat until each of them is over.   *)
(*    What the host tells of the time before that end proves nothing: a    *)
(*    stored resume may come after a `gone`. Nothing it tells opens a      *)
(*    start again. The end is for the name, whatever fence its process has *)
(*    there. A host that is back with an empty store knows nothing, so     *)
(*    there only a person's word counts. The person is told of each. They  *)
(*    may close the list of a host that stays away: the notes stay.        *)
(* 10. A project's setup commands run in a new worktree before its first   *)
(*    agent. A mark in the tree says that they are done, and with it they  *)
(*    never run again. No agent starts beside a setup that lives, and no   *)
(*    second setup does. An end that is stored meanwhile ends the setup,   *)
(*    and after a setup the node looks for one again (rule 5).             *)
(* 11. A setup that failed is refused only once its processes are gone.    *)
(*    Else the start is unknown and keeps its seat (rule 6). The node goes *)
(*    on ending those processes, and then tells that no agent ran. So the  *)
(*    start is over, and nothing resumes it.                               *)
(* 12. A setup outlives a restart of the node. The node then ends it, and  *)
(*    begins the start again: it looks for an end and at the commit, and   *)
(*    runs the setup from its first command. If it can't be ended, the     *)
(*    start is unknown, as in rule 11. A setup's shell may be gone before  *)
(*    its command began. Nothing of that command ran, so the start is not  *)
(*    refused: once the shell's group is gone, it is begun again too.      *)
(*                                                                         *)
(* Models CodingAgentFramework.HostSeats, the instance's record of a start *)
(* on another host, whose row holds the seat, so that the seat and the     *)
(* order can be one transaction; HostSeats.Removals, for rule 9; and       *)
(* HostSeats.Moves, the process that moves those rows.                     *)
(* CodingAgentFramework.Scheduler knows nothing of these seats. The node's *)
(* side is CodingAgentFramework.Sessions.Node, and the healer is           *)
(* CodingAgentFramework.Recoveries.Ends.                                   *)
(*                                                                         *)
(* What "commit" stands for (F-1056). It is the word that the two sides    *)
(* compare for a start or a resume, and for nothing else. An app may give  *)
(* both sides such a word, `runs_with`, which stays the same over deploys  *)
(* that change nothing the node runs. Such a deploy is no Deploy here: no  *)
(* variable changes. The node tells its word in its hello. One that tells  *)
(* none, of an older release for example, is compared by the commit of its *)
(* build.                                                                  *)
(* No check changes, since the rules only ask whether two words are the    *)
(* same. The order names the word that the instance compared. A node takes *)
(* an order that names its own word or the commit of its build. So an      *)
(* order from an instance that compared commits is taken by that same      *)
(* build alone. A node that is switched before it reads the order, to a    *)
(* newer or an older release, has the same word or another one: that is    *)
(* rule 4, and "other" is its answer in every release. The order has no    *)
(* new field, since an older node would refuse that for good, and the      *)
(* start would be over (rule 6).                                           *)
(*                                                                         *)
(* What it abstracts. One host. How orders and facts cross, and what a     *)
(* cut, a crash, a power loss or a lost store does to them, is Link.tla's: *)
(* here each comes once, in turn for one agent, and may come late, which   *)
(* is what a cut looks like. The orders of two agents have no order        *)
(* between them, so one slow end holds up nobody else. A start is one act  *)
(* where no setup runs. What a setup leaves uncommitted is a failure of    *)
(* it, and its time limit is too. The mark is written with the setup's     *)
(* end: a node cut between them finds no mark, as after a cut setup. A     *)
(* worktree is made for one agent here, and is not removed.                *)
(* Who is next among the waiting is StartQueue.tla's. Where a given-up     *)
(* agent goes on is not modeled, nor are quiet hours, which are one more   *)
(* reason to wait, and a node that goes back to an older release, which is *)
(* NodeSwitch.tla's. The healer's tries for one end are one step, which    *)
(* ends the process or gives up. How many they are is not here. A person   *)
(* orders one more end once for an agent, so the orders stay few. Their    *)
(* word on a lost agent is one step: they looked on the host, and ended    *)
(* what ran. A lost store and the hello after it are one step too, as in   *)
(* HostAgents.tla. The cap of a project, over all hosts, is not here.      *)
(*                                                                         *)
(* Fairness: all that the instance and the node do, the node's switch to   *)
(* the app's commit, an end of each agent that was started, by its parent  *)
(* or a person, a person's act on an agent that is shown, and their word   *)
(* on a lost one. That the healer gives up gets none. A start asked, a     *)
(* process's death, a deploy of the app, a lost store, and the removal and *)
(* return of a host get none. So a host may stay away for ever.            *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostSeat_<value>.cfg that TLC must fail.                        *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Agents,
    Cap,        \* the agents the host takes at once
    MaxDeploys, \* deploys of the app
    MaxLosses,  \* times the node loses its store
    MaxRemoves, \* times a person removes the host
    Unsure,     \* TRUE: a start and an end may be unknown
    Setup,      \* TRUE: the project has setup commands
    MaxRestarts, \* restarts of the node while a setup runs, beside those of its switch, and
                 \* setups whose shell was gone before its command began
    Break       \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "SilenceFrees",  \* a seat whose host is silent for long is given away
    "GiveUpFrees",   \* a give-up frees the seat at once
    "GoneFrees",     \* a seat is freed when the process is gone, though a resume follows
    "GoneKeeps",     \* a seat stays when the process is gone for the second time
    "AnyCommit",     \* the node starts an agent whatever commit the order names
    "StartsDoomed",  \* the node starts an agent whose end it has stored
    "RefusedKeeps",  \* a seat stays when the node refused the start
    "StartFrees",    \* a start that is unknown frees the seat
    "EndFrees",      \* an end that is unknown frees the seat
    "NoHealer",      \* nobody ends what an unknown end left
    "LeftSilent",    \* the healer gives up and does not say so
    "LeftFrees",     \* the seat goes when the healer gives up
    "AgainIgnored",  \* one more end gives the healer no new tries
    "LostFrees",     \* a lost store frees the seats
    "BackAtOnce",    \* a host that comes back gets new seats at once
    "SentLater",     \* an order that a removed host has not stored is sent once it is back
    "OldGoneClears", \* a `gone` from before the new end clears an agent noted
    "OldGoneOpens",  \* such a `gone` lets the agent resume
    "AnyEnd",        \* the answer to an end from an earlier return clears, with a newer one on its way
    "EndByFence",    \* a process under an older fence than that of the new end is passed over
    "EmptyClears",   \* a host that is back with an empty store clears what was noted
    "CloseForgets",  \* a person who closes the list takes the notes away
    "ClearedSilent", \* the person who removed the host is not told what became of an agent
    "AgentBeside",   \* the agent starts while its setup still runs
    "LooksOnce",     \* the node looks for an end before the setup, and not after it
    "RefusedLive",   \* a start is refused while its setup's processes live
    "BesideOld",     \* a restarted node begins a setup beside the one that still runs
    "MissedLives",   \* a setup is begun again though the one that began still runs
    "CutIsDone",     \* a setup that a restart cut counts as done
    "SetupResumed"   \* the end of a setup is taken for the end of an agent's process
}

ASSUME /\ Cap \in Nat \ {0} /\ MaxDeploys \in Nat /\ MaxLosses \in Nat /\ MaxRemoves \in Nat
       /\ Unsure \in BOOLEAN /\ Setup \in BOOLEAN /\ MaxRestarts \in Nat /\ Break \in Breaks

VARIABLES
    \* The instance's rows.
    app,     \* the commit the instance runs: the word that it compares, as the header says
    want,    \* a -> "none", "waiting" (with its reason), "ordered" or "over"
    seat,    \* the agents that hold a seat
    ord,     \* a -> its orders, each [k: "start", "end" or "clear" (the end of an agent noted),
             \* c: the commit it was written under]
    resumed, \* the agents that had their one resume
    lost,    \* the agents that a lost store left without a word
    shown,   \* the agents whose process the node could not end, for a person to see
    gone,    \* TRUE: a person removed the host
    old,     \* the agents noted: they held a seat when the host was removed, not told over since
    tried,   \* those of them whose new end is unknown, so what is told now is later than it
    noted,   \* a ghost: the agents that were ever noted
    news,    \* the agents noted of which the person who removed the host was told
    \* The host.
    commit,  \* the commit the node runs
    stored,  \* a -> how many of its orders the node has stored
    did,     \* a -> how many of them it has settled
    facts,   \* a -> the facts on their way to the instance, oldest first
    proc,    \* a -> its process: "none", "live", "gone" (it died) or "ended" (by an order)
    owed,    \* the agents whose end was unknown, whose process lives, and that the healer tries
    \* Ghosts and counts.
    doomed,  \* a process was started though its end was stored
    other,   \* a process was started under another commit than its order names
    losses, removes,
    \* The setup.
    act,     \* a -> "none", "runs" (the node waits for its setup) or "left" (by a restart)
    crew,    \* a -> how many setups of it live
    mark,    \* the agents whose worktree says that its setup is done
    whole,   \* a ghost: the agents whose setup ran to its end
    restarts

past == <<old, tried, noted, news>>
inst == <<app, want, seat, ord, resumed, lost, shown, gone, past>>
host == <<commit, stored, did, facts, proc, owed>>
counts == <<doomed, other, losses, removes>>
prep == <<act, crew, mark, whole, restarts>>
ghosts == <<counts, prep>>
vars == <<inst, host, ghosts>>

Init ==
    /\ app = 1 /\ commit = 1
    /\ want = [a \in Agents |-> "none"] /\ seat = {} /\ resumed = {}
    /\ lost = {} /\ shown = {} /\ gone = FALSE /\ owed = {}
    /\ old = {} /\ tried = {} /\ noted = {} /\ news = {}
    /\ ord = [a \in Agents |-> <<>>] /\ facts = [a \in Agents |-> <<>>]
    /\ stored = [a \in Agents |-> 0] /\ did = [a \in Agents |-> 0]
    /\ proc = [a \in Agents |-> "none"]
    /\ doomed = FALSE /\ other = FALSE /\ losses = 0 /\ removes = 0
    /\ act = [a \in Agents |-> "none"] /\ crew = [a \in Agents |-> 0]
    /\ mark = {} /\ whole = {} /\ restarts = 0

-----------------------------------------------------------------------------
\* The instance.

HasEnd(a) == \E i \in 1..Len(ord[a]) : ord[a][i].k = "end"

Ask(a) ==
    /\ ~gone /\ want[a] = "none" /\ want' = [want EXCEPT ![a] = "waiting"]
    /\ UNCHANGED <<app, seat, ord, resumed, lost, shown, gone, past, host, ghosts>>

\* The seat and the order, in one transaction. A resume has its seat already.
Grant(a) ==
    /\ want[a] = "waiting" /\ commit = app
    /\ old = {} \/ Break = "BackAtOnce"
    /\ \/ a \in seat \/ Cardinality(seat) < Cap
       \/ Break = "GoneFrees" /\ a \in resumed
    /\ want' = [want EXCEPT ![a] = "ordered"] /\ seat' = seat \cup {a}
    /\ ord' = [ord EXCEPT ![a] = Append(@, [k |-> "start", c |-> app])]
    /\ UNCHANGED <<app, resumed, lost, shown, gone, past, host, ghosts>>

\* The agent is not wanted any more: its parent ends it, or a person gives it up, whether its host
\* answers or not. A start that still waits has no process, so its row just closes.
Stop(a) ==
    /\ \/ /\ want[a] = "waiting"
          /\ want' = [want EXCEPT ![a] = "over"] /\ seat' = seat \ {a} /\ UNCHANGED ord
       \/ /\ want[a] = "ordered" /\ ~HasEnd(a) /\ a \notin lost
          /\ ord' = [ord EXCEPT ![a] = Append(@, [k |-> "end", c |-> app])]
          /\ seat' = IF Break = "GiveUpFrees" THEN seat \ {a} ELSE seat
          /\ UNCHANGED want
    /\ UNCHANGED <<app, resumed, lost, shown, gone, past, host, ghosts>>

\* A person orders one more end of an agent that is shown, and waits for what becomes of it.
Again(a) ==
    /\ a \in shown /\ want[a] = "ordered"
    /\ Cardinality({i \in 1..Len(ord[a]) : ord[a][i].k = "end"}) = 1
    /\ ord' = [ord EXCEPT ![a] = Append(@, [k |-> "end", c |-> app])] /\ shown' = shown \ {a}
    /\ UNCHANGED <<app, want, seat, resumed, lost, gone, past, host, ghosts>>

\* SilenceFrees: no answer for long, and the seat is given away.
Silence(a) ==
    /\ Break = "SilenceFrees" /\ a \in seat /\ seat' = seat \ {a}
    /\ UNCHANGED <<app, want, ord, resumed, lost, shown, gone, past, host, ghosts>>

Over(a) == want' = [want EXCEPT ![a] = "over"] /\ seat' = seat \ {a} /\ UNCHANGED resumed

\* The next fact of an agent is applied. One that comes while its end is on its way changes
\* nothing, but for `gone`: that run is over, and nobody wants another.
Apply(a) ==
    /\ ~gone /\ a \notin old
    /\ facts[a] # <<>> /\ facts' = [facts EXCEPT ![a] = Tail(@)]
    /\ LET told == Head(facts[a])
           f == IF told = "never ran" /\ Break = "SetupResumed" THEN "gone" ELSE told IN
       CASE f \in {"ended", "never ran"} \/ (f = "gone" /\ HasEnd(a)) -> Over(a)
         [] f = "gone" /\ ~HasEnd(a) /\ a \notin resumed ->
              /\ want' = [want EXCEPT ![a] = "waiting"] /\ resumed' = resumed \cup {a}
              /\ seat' = IF Break = "GoneFrees" THEN seat \ {a} ELSE seat
         [] f = "gone" /\ ~HasEnd(a) /\ a \in resumed ->
              /\ want' = [want EXCEPT ![a] = "over"] /\ UNCHANGED resumed
              /\ seat' = IF Break = "GoneKeeps" THEN seat ELSE seat \ {a}
         \* The node runs another commit: the start waits again. It has no process, and keeps
         \* its seat, so nobody passes it.
         [] f = "other" /\ ~HasEnd(a) ->
              /\ want' = [want EXCEPT ![a] = "waiting"] /\ UNCHANGED <<seat, resumed>>
         [] f = "no" /\ ~HasEnd(a) ->
              /\ want' = [want EXCEPT ![a] = "over"] /\ UNCHANGED resumed
              /\ seat' = IF Break = "RefusedKeeps" THEN seat ELSE seat \ {a}
         [] \/ f = "start unknown" /\ Break = "StartFrees"
            \/ f = "end unknown" /\ Break = "EndFrees"
            \/ f = "left" /\ Break = "LeftFrees" ->
              seat' = seat \ {a} /\ UNCHANGED <<want, resumed>>
         [] OTHER -> UNCHANGED <<want, seat, resumed>>
    /\ LET f == Head(facts[a]) IN
       shown' = IF f = "left" THEN shown \cup {a}
                ELSE IF f \in {"gone", "ended", "never ran"} THEN shown \ {a} ELSE shown
    /\ UNCHANGED <<app, ord, lost, gone, past, commit, stored, did, proc, owed, ghosts>>

Deploy ==
    /\ app <= MaxDeploys /\ app' = app + 1
    /\ UNCHANGED <<want, seat, ord, resumed, lost, shown, gone, past, host, ghosts>>

-----------------------------------------------------------------------------
\* A lost store, and a host that is removed.

\* Nothing is on its way any more, in either direction.
Drop ==
    /\ stored' = [a \in Agents |-> Len(ord[a])] /\ did' = stored'
    /\ facts' = [a \in Agents |-> <<>>] /\ owed' = {} /\ shown' = {}
    /\ act' = [a \in Agents |-> "none"] /\ UNCHANGED <<crew, mark, whole, restarts>>

\* The node comes back with an empty store. What it had not told is never told. The instance hears
\* of it at the hello, so of a host that was removed when that is back.
Lose ==
    /\ losses < MaxLosses /\ losses' = losses + 1 /\ Drop
    /\ lost' = lost \cup old \cup {a \in Agents : want[a] = "ordered"}
    /\ seat' = IF Break = "LostFrees" THEN seat \ lost' ELSE seat
    /\ UNCHANGED <<app, want, ord, resumed, gone, past, commit, proc, doomed, other, removes>>

Clears(a) ==
    /\ old' = old \ {a} /\ tried' = tried \ {a} /\ UNCHANGED noted
    /\ news' = IF a \in old /\ Break # "ClearedSilent" THEN news \cup {a} ELSE news

\* A person looked on the host: nothing of this agent runs there now.
Word(a) ==
    /\ ~gone /\ a \in lost /\ lost' = lost \ {a} /\ Clears(a)
    /\ proc' = [proc EXCEPT ![a] = IF @ = "live" THEN "ended" ELSE @]
    /\ want' = [want EXCEPT ![a] = "over"] /\ seat' = seat \ {a}
    /\ crew' = [crew EXCEPT ![a] = 0]
    /\ UNCHANGED <<app, ord, resumed, shown, gone, commit, stored, did, facts, owed, counts,
                   act, mark, whole, restarts>>

\* The instance's rows alone. Its orders that the host has not stored are closed, and never sent.
Remove ==
    /\ ~gone /\ removes < MaxRemoves /\ removes' = removes + 1 /\ gone' = TRUE
    /\ old' = old \cup seat /\ noted' = noted \cup seat /\ seat' = {} /\ shown' = {}
    /\ want' = [a \in Agents |-> IF want[a] = "none" THEN "none" ELSE "over"]
    /\ ord' = IF Break = "SentLater" THEN ord
              ELSE [a \in Agents |-> SubSeq(ord[a], 1, stored[a])]
    /\ UNCHANGED <<app, resumed, lost, tried, news, host, doomed, other, losses, prep>>

\* A person takes the host back. Each agent noted gets its new end in the same transaction. One of a
\* host whose store is empty gets none that counts: it waits for a person's word.
Return ==
    /\ gone /\ gone' = FALSE /\ tried' = {}
    /\ ord' = [a \in Agents |-> IF a \in old \ lost THEN Append(ord[a], [k |-> "clear", c |-> app])
                                                  ELSE ord[a]]
    /\ UNCHANGED <<app, want, seat, resumed, lost, shown, old, noted, news, host, ghosts>>

\* A fact of an agent noted is about its newest end: every other one has its answer. The instance knows
\* it by the order's number.
Newest(a) ==
    \/ Break = "AnyEnd"
    \/ /\ \A i \in (did[a] + 1)..Len(ord[a]) : ord[a][i].k # "clear"
       /\ \A i \in 2..Len(facts[a]) : facts[a][i] \notin {"cleared", "clear unknown"}

\* A fact of an agent noted. Its new end is done, or was unknown and the process is gone since.
Clear(a) ==
    /\ ~gone /\ a \in old /\ facts[a] # <<>> /\ facts' = [facts EXCEPT ![a] = Tail(@)]
    /\ LET f == Head(facts[a])
           over == f \in {"gone", "never ran"} IN
       /\ IF (f = "cleared" /\ Newest(a)) \/ (over /\ (a \in tried \/ Break = "OldGoneClears"))
            THEN Clears(a)
            ELSE /\ tried' = IF f = "clear unknown" /\ Newest(a) THEN tried \cup {a} ELSE tried
                 /\ UNCHANGED <<old, noted, news>>
       /\ shown' = IF f = "left" THEN shown \cup {a}
                   ELSE IF over \/ f = "cleared" THEN shown \ {a} ELSE shown
       /\ want' = IF f = "gone" /\ Break = "OldGoneOpens"
                    THEN [want EXCEPT ![a] = "waiting"] ELSE want
    /\ UNCHANGED <<app, seat, ord, resumed, lost, gone, commit, stored, did, proc, owed, ghosts>>

\* Two breaks: the empty store of a host that is back, or a person who closes the list of one that
\* stays away, takes the note off. In the design the list is closed for the eye alone.
Forgets(a) ==
    /\ a \in old
    /\ \/ Break = "EmptyClears" /\ ~gone /\ a \in lost
       \/ Break = "CloseForgets" /\ gone
    /\ Clears(a) /\ lost' = lost \ {a}
    /\ UNCHANGED <<app, want, seat, ord, resumed, shown, gone, host, ghosts>>

-----------------------------------------------------------------------------
\* The host.

\* The node starts anew. A setup that ran lives on, and nobody waits for it.
Anew ==
    /\ act' = [a \in Agents |-> IF act[a] = "runs" THEN "left" ELSE act[a]]
    /\ mark' = IF Break = "CutIsDone" THEN mark \cup {a \in Agents : act[a] = "runs"} ELSE mark
    /\ UNCHANGED <<crew, whole>>

\* The node follows the app. Its agents live on.
Switch ==
    /\ commit # app /\ commit' = app /\ Anew
    /\ UNCHANGED <<inst, stored, did, facts, proc, owed, counts, restarts>>

Restart ==
    /\ restarts < MaxRestarts /\ \E a \in Agents : act[a] = "runs"
    /\ restarts' = restarts + 1 /\ Anew
    /\ UNCHANGED <<inst, host, counts>>

Store(a) ==
    /\ ~gone /\ stored[a] < Len(ord[a]) /\ stored' = [stored EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<inst, commit, did, facts, proc, owed, ghosts>>

Say(a, f) == facts' = [facts EXCEPT ![a] = Append(@, f)]

\* The order that is next, and whether an end is stored behind it.
Turn(a) == ord[a][did[a] + 1]
Ends(a) == \E i \in (did[a] + 2)..stored[a] : ord[a][i].k # "start"

\* The next order of an agent is carried out and settled. An end takes what is left of a setup too.
Take(a) ==
    /\ did[a] < stored[a]
    /\ did' = [did EXCEPT ![a] = @ + 1]
    /\ act[a] = "none" \/ (Break = "AgentBeside" /\ act[a] = "runs")
    /\ LET o == Turn(a)
           ends == Ends(a)
           same == UNCHANGED <<proc, owed, doomed, other, crew>>
       IN IF o.k # "start"
            THEN \/ /\ Say(a, IF o.k = "end" THEN "ended" ELSE "cleared")
                    /\ \/ proc' = [proc EXCEPT ![a] = "ended"]
                       \/ Break = "EndByFence" /\ o.k = "clear" /\ UNCHANGED proc
                    /\ crew' = [crew EXCEPT ![a] = 0] /\ owed' = owed \ {a}
                    /\ UNCHANGED <<doomed, other>>
                 \/ /\ Unsure /\ (proc[a] = "live" \/ crew[a] > 0)
                    /\ LET first == \A i \in 1..did[a] : ord[a][i].k # "end"
                       IN owed' = IF Break = "AgainIgnored" /\ ~first THEN owed ELSE owed \cup {a}
                    /\ Say(a, IF o.k = "end" THEN "end unknown" ELSE "clear unknown")
                    /\ UNCHANGED <<proc, doomed, other, crew>>
          ELSE IF ends /\ Break # "StartsDoomed" /\ ~(Break = "LooksOnce" /\ a \in mark)
            THEN Say(a, "refused") /\ same
          ELSE IF o.c # commit /\ Break # "AnyCommit"
            THEN Say(a, "other") /\ same
          ELSE /\ ~Setup \/ a \in mark \/ (Break = "AgentBeside" /\ act[a] = "runs")
               /\ \/ Say(a, "no") /\ same
                  \/ Unsure /\ Say(a, "start unknown") /\ same
                  \/ /\ proc' = [proc EXCEPT ![a] = "live"] /\ UNCHANGED <<owed, crew>>
                     /\ Say(a, "settled") \/ (Unsure /\ Say(a, "start unknown"))
                     /\ doomed' = (doomed \/ ends) /\ other' = (other \/ o.c # commit)
    /\ UNCHANGED <<inst, commit, stored, losses, removes, act, mark, whole, restarts>>

\* The setup of a start that is wanted, in a tree with no mark. Its order stays open.
SetupBegins(a) ==
    /\ Setup /\ a \notin mark /\ act[a] = "none" /\ did[a] < stored[a]
    /\ Turn(a).k = "start" /\ Turn(a).c = commit /\ ~Ends(a)
    /\ crew[a] = 0 \/ Break \in {"BesideOld", "MissedLives"}
    /\ act' = [act EXCEPT ![a] = "runs"] /\ crew' = [crew EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<inst, host, counts, mark, whole, restarts>>

\* Take(a) is next, and looks again.
SetupDone(a) ==
    /\ act[a] = "runs" /\ act' = [act EXCEPT ![a] = "none"] /\ crew' = [crew EXCEPT ![a] = 0]
    /\ mark' = mark \cup {a} /\ whole' = whole \cup {a}
    /\ UNCHANGED <<inst, host, counts, restarts>>

\* The start is settled with no process of the agent.
Settles(a, f) ==
    /\ act' = [act EXCEPT ![a] = "none"]
    /\ did' = [did EXCEPT ![a] = @ + 1] /\ Say(a, f)
    /\ UNCHANGED <<inst, commit, stored, proc, owed, counts, mark, whole, restarts>>

\* A command failed, or the time is over. The last disjunct: what is left of it can't be ended.
SetupFails(a) ==
    /\ act[a] = "runs"
    /\ \/ /\ Settles(a, "no")
          /\ crew' = IF Break = "RefusedLive" THEN crew ELSE [crew EXCEPT ![a] = 0]
       \/ Unsure /\ Settles(a, "start unknown") /\ UNCHANGED crew

\* An end came meanwhile.
SetupStops(a) ==
    /\ act[a] = "runs" /\ Ends(a) /\ Settles(a, "refused") /\ crew' = [crew EXCEPT ![a] = 0]

\* The shell was gone before its command began: its group is ended, and the start begins again. A
\* group that can't be ended is SetupFails. The start's deadline bounds these in the code.
SetupMissed(a) ==
    /\ act[a] = "runs" /\ restarts < MaxRestarts /\ restarts' = restarts + 1
    /\ act' = [act EXCEPT ![a] = "none"]
    /\ crew' = IF Break = "MissedLives" THEN crew ELSE [crew EXCEPT ![a] = 0]
    /\ UNCHANGED <<inst, host, counts, mark, whole>>

\* After a restart: the setup that still runs is ended, and the start begins again. The last
\* disjunct: it can't be ended, or nobody can say whether it was.
Sweep(a) ==
    /\ act[a] = "left"
    /\ \/ /\ act' = [act EXCEPT ![a] = "none"]
          /\ crew' = IF Break = "BesideOld" THEN crew ELSE [crew EXCEPT ![a] = 0]
          /\ UNCHANGED <<inst, host, counts, mark, whole, restarts>>
       \/ Unsure /\ Settles(a, "start unknown") /\ UNCHANGED crew

\* What an unknown start or end left of a setup goes in the end, by the node or by itself. A node
\* that lost its store does not know of it.
SetupGoes(a) ==
    /\ act[a] = "none" /\ crew[a] > 0 /\ a \notin lost
    /\ crew' = [crew EXCEPT ![a] = 0] /\ owed' = owed \ {a} /\ Say(a, "never ran")
    /\ UNCHANGED <<inst, commit, stored, did, proc, counts, act, mark, whole, restarts>>

\* A process dies by itself, or with its host. The node says so, of one that it knows.
Die(a) ==
    /\ proc[a] = "live" /\ proc' = [proc EXCEPT ![a] = "gone"] /\ owed' = owed \ {a}
    /\ IF a \in lost THEN UNCHANGED facts ELSE Say(a, "gone")
    /\ UNCHANGED <<inst, commit, stored, did, ghosts>>

Heal(a) ==
    /\ a \in owed /\ proc[a] = "live" /\ Break # "NoHealer" /\ owed' = owed \ {a}
    /\ proc' = [proc EXCEPT ![a] = "ended"] /\ Say(a, "gone")
    /\ UNCHANGED <<inst, commit, stored, did, ghosts>>

\* The healer had its last try, and the process lives. It sends nothing more.
Fail(a) ==
    /\ a \in owed /\ Break # "NoHealer" /\ owed' = owed \ {a}
    /\ IF Break = "LeftSilent" THEN UNCHANGED facts ELSE Say(a, "left")
    /\ UNCHANGED <<inst, commit, stored, did, proc, ghosts>>

\* A person ends, on the host, the process of an agent that is shown. The node says so, as of any
\* process that ends.
Look(a) ==
    /\ a \in shown /\ proc[a] = "live"
    /\ proc' = [proc EXCEPT ![a] = "gone"] /\ Say(a, "gone") /\ owed' = owed \ {a}
    /\ UNCHANGED <<inst, commit, stored, did, ghosts>>

-----------------------------------------------------------------------------

Next ==
    \/ Deploy \/ Switch \/ Restart \/ Lose \/ Remove \/ Return
    \/ \E a \in Agents :
         \/ Ask(a) \/ Grant(a) \/ Stop(a) \/ Silence(a) \/ Apply(a) \/ Word(a) \/ Clear(a)
         \/ Forgets(a)
         \/ Store(a) \/ Take(a) \/ Die(a) \/ Heal(a) \/ Fail(a)
         \/ Again(a) \/ Look(a)
         \/ SetupBegins(a) \/ SetupDone(a) \/ SetupFails(a) \/ SetupStops(a) \/ Sweep(a)
         \/ SetupGoes(a) \/ SetupMissed(a)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Switch)
    /\ \A a \in Agents :
         /\ WF_vars(Grant(a))
         /\ WF_vars(want[a] = "ordered" /\ Stop(a))
         /\ WF_vars(Apply(a)) /\ WF_vars(Store(a)) /\ WF_vars(Take(a))
         /\ WF_vars(Heal(a)) /\ WF_vars(Again(a) \/ Look(a))
         /\ WF_vars(Word(a)) /\ WF_vars(Clear(a))
         /\ WF_vars(SetupBegins(a)) /\ WF_vars(SetupDone(a) \/ SetupFails(a) \/ SetupStops(a))
         /\ WF_vars(Sweep(a)) /\ WF_vars(SetupGoes(a))

-----------------------------------------------------------------------------

TypeOK ==
    /\ app \in 1..(MaxDeploys + 1) /\ commit \in 1..app
    /\ want \in [Agents -> {"none", "waiting", "ordered", "over"}]
    /\ seat \subseteq Agents /\ resumed \subseteq Agents /\ lost \subseteq Agents
    /\ shown \subseteq Agents /\ gone \in BOOLEAN
    /\ tried \subseteq old /\ old \subseteq noted /\ noted \subseteq Agents /\ news \subseteq noted
    /\ \A a \in Agents :
         /\ \A i \in 1..Len(ord[a]) :
              /\ ord[a][i].k \in {"start", "end", "clear"}
              /\ ord[a][i].c \in 1..app
         /\ did[a] <= stored[a] /\ stored[a] <= Len(ord[a])
         /\ proc[a] \in {"none", "live", "gone", "ended"}
         /\ a \in owed => proc[a] = "live" \/ crew[a] > 0
         /\ act[a] \in {"none", "runs", "left"} /\ crew[a] \in 0..2
    /\ mark \subseteq Agents /\ whole \subseteq Agents /\ restarts \in 0..MaxRestarts
    /\ doomed \in BOOLEAN /\ other \in BOOLEAN
    /\ losses \in 0..MaxLosses /\ removes \in 0..MaxRemoves

\* The host never runs more agents than its cap, given-up ones included.
CapHolds == Cardinality({a \in Agents : proc[a] = "live"}) <= Cap

\* A live process, a setup's too, has its seat, whatever the instance has heard of it. One on a host
\* that was removed is noted instead.
SeatCovers == \A a \in Agents : proc[a] = "live" \/ crew[a] > 0 => a \in seat \cup old

\* No setup runs beside its agent, or beside another setup of the same tree.
Alone == \A a \in Agents : crew[a] <= 1 /\ (proc[a] = "live" => crew[a] = 0)

\* An agent starts only in a tree whose setup ran to its end.
SetUp == Setup => \A a \in Agents : proc[a] = "live" => a \in whole

\* Only an agent that ran is resumed.
ResumesRun == \A a \in resumed : proc[a] # "none"

\* A start that waits for its first process holds no seat, unless a node refused it for its commit.
WaitsWithout == \A a \in Agents : want[a] = "waiting" /\ ord[a] = <<>> => a \notin seat

\* No agent is started when its end is already on its host.
NoDoomedStart == ~doomed

\* An agent starts under the commit it was ordered under.
RightCommit == ~other

\* Nothing opens the start of an agent noted again.
OldIsOver == \A a \in noted : want[a] = "over"

\* No start is on its way to a host that was removed.
NoneSent == \A a \in noted : \A i \in (stored[a] + 1)..Len(ord[a]) : ord[a][i].k # "start"

\* No end is on its way for an agent that is no longer noted: it would end the next one of its name.
NoLateEnd ==
    \A a \in noted \ old : \A i \in (did[a] + 1)..Len(ord[a]) : ord[a][i].k # "clear"

\* Whoever removed the host hears of each agent noted, once that is known.
RemoverHears == noted \subseteq old \cup news

\* A start that waits is granted or closed in the end, and in the end no seat is left. Only a host
\* that stays removed may still run something.
WaitsEnd == \A a \in Agents : want[a] = "waiting" ~> want[a] # "waiting"
AllOver ==
    <>[](/\ seat = {} /\ (gone \/ old = {})
         /\ \A a \in Agents : /\ want[a] \in {"none", "over"}
                              /\ proc[a] = "live" \/ crew[a] > 0 => gone /\ a \in old)

=============================================================================
