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
(* 5. The node refuses to start an agent when an end of the same agent is  *)
(*    stored behind the start. Nobody wants that agent any more, and its   *)
(*    first turn would be paid for nothing. The end is then done at once.  *)
(*                                                                         *)
(* Models modules that do not exist yet: the seat {"seat", host} of        *)
(* CodingAgentFramework.Scheduler, the waiting start and the resume of     *)
(* CodingAgentFramework.Delegates, and the start of                        *)
(* CodingAgentFramework.Link.Node (unit 7).                                *)
(*                                                                         *)
(* What it abstracts. One host. How orders and facts cross, and what a     *)
(* cut, a crash, a power loss or a lost store does to them, is Link.tla's: *)
(* here each comes once, in turn for one agent, and may come late, which   *)
(* is what a cut looks like. The orders of two agents have no order        *)
(* between them, so one slow end holds up nobody else. A start is one act. *)
(* Who is next among the waiting is StartQueue.tla's. Where a given-up     *)
(* agent goes on is not modeled, nor are quiet hours, which are one more   *)
(* reason to wait, and a node that goes back to an older release, which is *)
(* NodeSwitch.tla's.                                                       *)
(*                                                                         *)
(* Fairness: all that the instance and the node do, the node's switch to   *)
(* the app's commit, and an end of each agent that was started, by its     *)
(* parent or a person. A start asked, a process's death and a deploy of    *)
(* the app get none.                                                       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostSeat_<value>.cfg that TLC must fail.                        *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Agents,
    Cap,        \* the agents the host takes at once
    MaxDeploys, \* deploys of the app
    Break       \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "SilenceFrees",  \* a seat whose host is silent for long is given away
    "GiveUpFrees",   \* a give-up frees the seat at once
    "GoneFrees",     \* a seat is freed when the process is gone, though a resume follows
    "GoneKeeps",     \* a seat stays when the process is gone for the second time
    "AnyCommit",     \* the node starts an agent whatever commit the order names
    "StartsDoomed"   \* the node starts an agent whose end it has stored
}

ASSUME Cap \in Nat \ {0} /\ MaxDeploys \in Nat /\ Break \in Breaks

VARIABLES
    \* The instance's rows.
    app,     \* the commit the instance runs
    want,    \* a -> "none", "waiting" (with its reason), "ordered" or "over"
    seat,    \* the agents that hold a seat
    ord,     \* a -> its orders, each [k: "start" or "end", c: the commit it was written under]
    resumed, \* the agents whose resume was asked
    \* On the host.
    commit,  \* the commit the node runs
    stored,  \* a -> how many of its orders the node has stored
    did,     \* a -> how many of them it has settled
    facts,   \* a -> the facts on their way to the instance, oldest first
    proc,    \* a -> its process: "none", "live", "gone" (it died) or "ended" (by an order)
    \* Ghosts.
    doomed,  \* a process was started though its end was stored
    other    \* a process was started under another commit than its order names

inst == <<app, want, seat, ord, resumed>>
host == <<commit, stored, did, facts, proc>>
ghosts == <<doomed, other>>
vars == <<inst, host, ghosts>>

Init ==
    /\ app = 1 /\ commit = 1
    /\ want = [a \in Agents |-> "none"] /\ seat = {} /\ resumed = {}
    /\ ord = [a \in Agents |-> <<>>] /\ facts = [a \in Agents |-> <<>>]
    /\ stored = [a \in Agents |-> 0] /\ did = [a \in Agents |-> 0]
    /\ proc = [a \in Agents |-> "none"]
    /\ doomed = FALSE /\ other = FALSE

-----------------------------------------------------------------------------
\* The instance.

HasEnd(a) == \E i \in 1..Len(ord[a]) : ord[a][i].k = "end"

Ask(a) ==
    /\ want[a] = "none" /\ want' = [want EXCEPT ![a] = "waiting"]
    /\ UNCHANGED <<app, seat, ord, resumed, host, ghosts>>

\* The seat and the order, in one transaction. A resume has its seat already.
Grant(a) ==
    /\ want[a] = "waiting" /\ commit = app
    /\ \/ a \in seat \/ Cardinality(seat) < Cap
       \/ Break = "GoneFrees" /\ a \in resumed
    /\ want' = [want EXCEPT ![a] = "ordered"] /\ seat' = seat \cup {a}
    /\ ord' = [ord EXCEPT ![a] = Append(@, [k |-> "start", c |-> app])]
    /\ UNCHANGED <<app, resumed, host, ghosts>>

\* The agent is not wanted any more: its parent ends it, or a person gives it up, whether its host
\* answers or not. A start that still waits has no process, so its row just closes.
Stop(a) ==
    /\ \/ /\ want[a] = "waiting"
          /\ want' = [want EXCEPT ![a] = "over"] /\ seat' = seat \ {a} /\ UNCHANGED ord
       \/ /\ want[a] = "ordered" /\ ~HasEnd(a)
          /\ ord' = [ord EXCEPT ![a] = Append(@, [k |-> "end", c |-> app])]
          /\ seat' = IF Break = "GiveUpFrees" THEN seat \ {a} ELSE seat
          /\ UNCHANGED want
    /\ UNCHANGED <<app, resumed, host, ghosts>>

\* SilenceFrees: no answer for long, and the seat is given away.
Silence(a) ==
    /\ Break = "SilenceFrees" /\ a \in seat /\ seat' = seat \ {a}
    /\ UNCHANGED <<app, want, ord, resumed, host, ghosts>>

\* The next fact of an agent is applied. One that comes while its end is on its way changes
\* nothing: the end's own fact closes the row.
Apply(a) ==
    /\ facts[a] # <<>> /\ facts' = [facts EXCEPT ![a] = Tail(@)]
    /\ LET f == Head(facts[a]) IN
       CASE f = "ended" ->
              /\ want' = [want EXCEPT ![a] = "over"] /\ seat' = seat \ {a}
              /\ UNCHANGED resumed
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
         [] OTHER -> UNCHANGED <<want, seat, resumed>>
    /\ UNCHANGED <<app, ord, commit, stored, did, proc, ghosts>>

Deploy ==
    /\ app <= MaxDeploys /\ app' = app + 1
    /\ UNCHANGED <<want, seat, ord, resumed, host, ghosts>>

-----------------------------------------------------------------------------
\* The host.

\* The node follows the app. Its agents live on.
Switch ==
    /\ commit # app /\ commit' = app
    /\ UNCHANGED <<inst, stored, did, facts, proc, ghosts>>

Store(a) ==
    /\ stored[a] < Len(ord[a]) /\ stored' = [stored EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<inst, commit, did, facts, proc, ghosts>>

\* The next order of an agent is carried out and settled.
Take(a) ==
    /\ did[a] < stored[a]
    /\ did' = [did EXCEPT ![a] = @ + 1]
    /\ LET o == ord[a][did[a] + 1]
           ends == \E i \in (did[a] + 2)..stored[a] : ord[a][i].k = "end"
           say(f) == facts' = [facts EXCEPT ![a] = Append(@, f)]
       IN IF o.k = "end"
            THEN /\ proc' = [proc EXCEPT ![a] = "ended"] /\ say("ended")
                 /\ UNCHANGED ghosts
          ELSE IF ends /\ Break # "StartsDoomed"
            THEN say("refused") /\ UNCHANGED <<proc, ghosts>>
          ELSE IF o.c # commit /\ Break # "AnyCommit"
            THEN say("other") /\ UNCHANGED <<proc, ghosts>>
          ELSE /\ proc' = [proc EXCEPT ![a] = "live"] /\ say("settled")
               /\ doomed' = (doomed \/ ends) /\ other' = (other \/ o.c # commit)
    /\ UNCHANGED <<inst, commit, stored>>

\* A process dies by itself, or with its host. The node says so.
Die(a) ==
    /\ proc[a] = "live" /\ proc' = [proc EXCEPT ![a] = "gone"]
    /\ facts' = [facts EXCEPT ![a] = Append(@, "gone")]
    /\ UNCHANGED <<inst, commit, stored, did, ghosts>>

-----------------------------------------------------------------------------

Next ==
    \/ Deploy \/ Switch
    \/ \E a \in Agents :
         \/ Ask(a) \/ Grant(a) \/ Stop(a) \/ Silence(a) \/ Apply(a)
         \/ Store(a) \/ Take(a) \/ Die(a)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Switch)
    /\ \A a \in Agents :
         /\ WF_vars(Grant(a))
         /\ WF_vars(want[a] = "ordered" /\ Stop(a))
         /\ WF_vars(Apply(a)) /\ WF_vars(Store(a)) /\ WF_vars(Take(a))

-----------------------------------------------------------------------------

TypeOK ==
    /\ app \in 1..(MaxDeploys + 1) /\ commit \in 1..app
    /\ want \in [Agents -> {"none", "waiting", "ordered", "over"}]
    /\ seat \subseteq Agents /\ resumed \subseteq Agents
    /\ \A a \in Agents :
         /\ \A i \in 1..Len(ord[a]) : ord[a][i].k \in {"start", "end"} /\ ord[a][i].c \in 1..app
         /\ did[a] <= stored[a] /\ stored[a] <= Len(ord[a])
         /\ proc[a] \in {"none", "live", "gone", "ended"}
    /\ doomed \in BOOLEAN /\ other \in BOOLEAN

\* The host never runs more agents than its cap, given-up ones included.
CapHolds == Cardinality({a \in Agents : proc[a] = "live"}) <= Cap

\* A live process has its seat, whatever the instance has heard of it.
SeatCovers == \A a \in Agents : proc[a] = "live" => a \in seat

\* A start that waits for its first process holds no seat, unless a node refused it for its commit.
WaitsWithout == \A a \in Agents : want[a] = "waiting" /\ ord[a] = <<>> => a \notin seat

\* No agent is started when its end is already on its host.
NoDoomedStart == ~doomed

\* An agent starts under the commit it was ordered under.
RightCommit == ~other

\* A start that waits is granted or closed in the end, and in the end no seat is left.
WaitsEnd == \A a \in Agents : want[a] = "waiting" ~> want[a] # "waiting"
AllOver == <>[](seat = {} /\ \A a \in Agents : want[a] \in {"none", "over"} /\ proc[a] # "live")

=============================================================================
