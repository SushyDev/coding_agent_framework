----------------------------- MODULE HostPrompt -----------------------------
(***************************************************************************)
(* A permission request of an agent on another host, answered by a person  *)
(* here (F-891, unit 9). The request waits in the agent's process there.   *)
(* It crosses as a fact and is a prompt at the instance. The answer        *)
(* crosses back as an order. Either may take hours, and the request may be *)
(* over before the answer comes. The rules:                                *)
(*                                                                         *)
(* 1. The instance opens one prompt for each request, by the request's own *)
(*    id. A refused call that is repeated asks with a new id, so it is a   *)
(*    new prompt, and no answer to the first one counts for it. No id is   *)
(*    used again, also not by a node whose store was lost: it would open   *)
(*    no prompt.                                                           *)
(* 2. A prompt is answered once. The answer's order is written in the      *)
(*    transaction that takes the prompt from open to answering, whether    *)
(*    the host is heard or not. A second answer is refused.                *)
(* 3. The node hands an answer to the request it names, once, and only     *)
(*    while it knows of no end of that request. Otherwise it refuses the   *)
(*    order, and the prompt reads stale: the answer changed nothing.       *)
(* 4. Handed is not read. The request may have ended a moment before, and  *)
(*    then the process drops the answer. So the process's own record says  *)
(*    what ended the request: the answer, or something else. If the        *)
(*    process is gone and its record says nothing, the outcome is unknown, *)
(*    and the person is told.                                              *)
(* 5. A request that ends there with no answer closes its prompt here. If  *)
(*    an answer is on its way, the prompt waits for that order's outcome.  *)
(* 6. A give-up closes the open prompts of the agent, and a request that   *)
(*    is heard of later opens none. An answer on its way is not forgotten: *)
(*    its outcome is applied and shown, since an allow may have acted.     *)
(* 7. The node refuses an answer while an end of the agent is not carried  *)
(*    out, so no tool runs by an allow for an agent nobody wants. It looks *)
(*    in the transaction that marks the answer as taken. An end that is    *)
(*    stored after the mark finds the answer on its way in: it is then     *)
(*    settled by rule 4, and never refused. The end is one `now`. An end   *)
(*    after the agent's messages waits for the turn, and the turn waits    *)
(*    for this answer, so it refuses nothing.                              *)
(* 8. A handed answer leaves the line of orders and waits for the record   *)
(*    beside it. The orders behind it go on. So the end of an agent whose  *)
(*    process hangs is carried out, and that end settles the answer.       *)
(* 9. A node that starts again puts in an answer that it marked and did    *)
(*    not put in. Stream has a mark of its own, so its fold says which one *)
(*    that is, and it takes no answer twice.                               *)
(*                                                                         *)
(* Models CodingAgentFramework.Prompts.Hosts on the instance, with what    *)
(* Prompts and HostLinks do with it, and Prompts.Node on the node. The     *)
(* requests are a headless session's can_use_tool requests in its log, and *)
(* PermissionRequest hooks, held by the node's Intake. The code for the    *)
(* hooks comes with interactive agents on a host (unit 12). Until then a   *)
(* node holds none of them, so none waits for a person who is not asked.   *)
(* A restart of the node cuts a held hook, and its dialog stays on the     *)
(* agent's screen. That is an end of the request here: its prompt closes,  *)
(* and only the screen answers it (F-891's note).                          *)
(*                                                                         *)
(* What it abstracts. One host and one agent. That orders and facts come   *)
(* once and in turn, and may come late, is Link.tla's, as are the unknown  *)
(* outcome after a power loss and a lost store. Who may answer, and that   *)
(* two answers at once are one, is Prompt.tla's. PreToolUse comes before   *)
(* the request and is Intake.tla's closed hook: a call it refused asks for *)
(* nothing. What the answer says is any. What else ends a request is one   *)
(* act: the hold's deadline, a person at the screen, an interrupt. A crash *)
(* of the node alone loses nothing that was written. That a line Stream    *)
(* has marked goes in once, though the node ends first, is Stream.tla's.   *)
(*                                                                         *)
(* Fairness: the instance, the node and its keeper go on, and a process    *)
(* that lives writes its record. A request, its end, an answer, a death, a *)
(* resume, a crash and a give-up get none. Under HangSpec the process may  *)
(* hang: its record gets none either.                                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostPrompt_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxReqs,    \* requests of the agent, each with an id of its own
    MaxDeaths,  \* ends of the agent's process that no order asked for
    MaxCrashes, \* crashes of the node alone
    GivesUp,    \* TRUE: a person may give the agent up
    Break       \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "AnyRequest",    \* an answer whose request is over goes to another one that waits
    "TwoAnswers",    \* a prompt whose answer is on its way takes another one
    "HandsAgain",    \* a node that starts again hands the answer once more
    "MarkIsHanded",  \* it takes an answer that it only marked for one that was put in
    "HandedIsRead",  \* an answer that was handed counts as read
    "SilentIsStale", \* no record after the process is gone counts as an answer that changed nothing
    "OverUntold",    \* a request that ends there leaves its prompt open
    "OverCloses",    \* it closes the prompt though an answer is on its way
    "AsksForGiven",  \* a request heard of after the give-up opens a prompt
    "GiveUpDrops",   \* a give-up closes the prompts whose answer is on its way too
    "AllowsDoomed",  \* the node hands an answer though it has stored the agent's end
    "KeepsTurn"      \* a handed answer holds up the orders behind it until the record is there
}

ASSUME /\ MaxReqs \in Nat \ {0} /\ MaxDeaths \in Nat /\ MaxCrashes \in Nat
       /\ GivesUp \in BOOLEAN /\ Break \in Breaks

Reqs == 1..MaxReqs

VARIABLES
    \* The instance's rows.
    pr,      \* r -> its prompt: "none", "open", "answering", "answered", "stale", "unknown", or
             \*   "closed" (its request ended, or its agent was given up, with no answer taken)
    given,   \* the agent was given up
    ord,     \* the orders, in turn: the request an answer names, or 0 for the end
    \* The agent's process.
    alive,
    req,     \* r -> "none", "waiting", "answer" (an answer ended it), "other", or "gone"
    record,  \* r -> what the process wrote: "none", "asked", then "answer" or "other"
    cut,     \* the requests whose process ended before it wrote what ended them
    deaths,
    \* The node.
    up,
    crashes,
    stored,  \* how many orders it has stored
    did,     \* how many have left the line: refused, marked or carried out
    awaits,  \* the requests whose answer was marked and is not settled
    toPut,   \* those of them whose answer Stream does not have yet
    view,    \* r -> what the node has read: "none", "open", "answer", "other" or "nothing"
    facts,   \* its facts on their way, oldest first: <<what, r>>
    \* Ghosts.
    hands,   \* r -> how often an answer was handed to the process for it
    wrong,   \* an answer went to a request it did not name
    doomed   \* an answer was marked though the agent's end was stored

inst == <<pr, given, ord>>
proc == <<alive, req, record, cut, deaths>>
node == <<up, crashes, stored, did, awaits, toPut, view>>
ghosts == <<hands, wrong, doomed>>
vars == <<inst, proc, node, facts, ghosts>>

Init ==
    /\ pr = [r \in Reqs |-> "none"] /\ given = FALSE /\ ord = <<>>
    /\ alive = TRUE /\ req = [r \in Reqs |-> "none"] /\ record = [r \in Reqs |-> "none"]
    /\ cut = {} /\ deaths = 0
    /\ up = TRUE /\ crashes = 0 /\ stored = 0 /\ did = 0
    /\ awaits = {} /\ toPut = {}
    /\ view = [r \in Reqs |-> "none"] /\ facts = <<>>
    /\ hands = [r \in Reqs |-> 0] /\ wrong = FALSE /\ doomed = FALSE

-----------------------------------------------------------------------------
\* The agent's process.

\* A call asks for permission. A repeated call asks again, with a new id.
Ask(r) ==
    /\ alive /\ req[r] = "none" /\ \A q \in Reqs : q < r => req[q] # "none"
    /\ req' = [req EXCEPT ![r] = "waiting"] /\ record' = [record EXCEPT ![r] = "asked"]
    /\ UNCHANGED <<inst, alive, cut, deaths, node, facts, ghosts>>

\* The hold's deadline, a person at the screen or an interrupt ends the request.
EndsOther(r) ==
    /\ alive /\ req[r] = "waiting" /\ req' = [req EXCEPT ![r] = "other"]
    /\ UNCHANGED <<inst, alive, record, cut, deaths, node, facts, ghosts>>

\* The process writes what ended the request, soon but not at once.
Records(r) ==
    /\ alive /\ r \notin cut /\ record[r] = "asked" /\ req[r] \in {"answer", "other"}
    /\ record' = [record EXCEPT ![r] = req[r]]
    /\ UNCHANGED <<inst, alive, req, cut, deaths, node, facts, ghosts>>

\* The process is gone, and its waiting requests with it.
ProcessEnds ==
    /\ alive' = FALSE
    /\ req' = [r \in Reqs |-> IF req[r] = "waiting" THEN "gone" ELSE req[r]]
    /\ cut' = cut \cup {r \in Reqs : record[r] = "asked"}
    /\ UNCHANGED record

Die ==
    /\ alive /\ deaths < MaxDeaths /\ deaths' = deaths + 1 /\ ProcessEnds
    /\ UNCHANGED <<inst, node, facts, ghosts>>

\* The agent is resumed on this host, by an order of its own (HostSeat.tla). The node has read the
\* old process's record to its end before it says "gone", so the resume comes after that.
Resume ==
    /\ ~alive /\ ~given /\ \A r \in cut : view[r] \notin {"none", "open"}
    /\ alive' = TRUE
    /\ UNCHANGED <<inst, req, record, cut, deaths, node, facts, ghosts>>

-----------------------------------------------------------------------------
\* The node.

Say(what, r) == facts' = Append(facts, <<what, r>>)

\* The node reads the process's record, and stores what it says with the fact.
Read(r) ==
    /\ up
    /\ \/ /\ view[r] = "none" /\ record[r] # "none"
          /\ view' = [view EXCEPT ![r] = "open"] /\ Say("asked", r)
       \/ /\ view[r] = "open" /\ (record[r] # "asked" \/ r \in cut)
          /\ view' = [view EXCEPT ![r] = IF record[r] = "asked" THEN "nothing" ELSE record[r]]
          /\ Say("over", r)
    /\ UNCHANGED <<inst, proc, up, crashes, stored, did, awaits, toPut, ghosts>>

Store ==
    /\ up /\ stored < Len(ord) /\ stored' = stored + 1
    /\ UNCHANGED <<inst, proc, up, crashes, did, awaits, toPut, view, facts, ghosts>>

Next1 == ord[did + 1]
EndStored == \E i \in (did + 1)..stored : ord[i] = 0
\* The next order may be taken up: no answer that was handed holds it up.
Turn == up /\ did < stored /\ (awaits = {} \/ Break # "KeepsTurn")
IsAnswer == Turn /\ Next1 # 0

\* The request is over, or the agent's end is stored: the answer changes nothing.
Refuse ==
    /\ IsAnswer
    /\ view[Next1] # "open" \/ (EndStored /\ Break # "AllowsDoomed")
    /\ did' = did + 1 /\ Say("stale", Next1)
    /\ IF Break = "AnyRequest" /\ \E q \in Reqs : req[q] = "waiting"
         THEN /\ req' = [req EXCEPT ![CHOOSE q \in Reqs : req[q] = "waiting"] = "answer"]
              /\ wrong' = TRUE
         ELSE UNCHANGED <<req, wrong>>
    /\ UNCHANGED <<inst, alive, record, cut, deaths, up, crashes, stored, awaits, toPut, view,
                   hands, doomed>>

\* One transaction: it looks for the request's end and the agent's, marks the answer as taken, and
\* the order leaves the line.
Mark ==
    /\ IsAnswer /\ view[Next1] = "open"
    /\ ~EndStored \/ Break = "AllowsDoomed"
    /\ did' = did + 1 /\ awaits' = awaits \cup {Next1} /\ toPut' = toPut \cup {Next1}
    /\ doomed' = (doomed \/ EndStored)
    /\ UNCHANGED <<inst, proc, up, crashes, stored, view, facts, hands, wrong>>

\* The answer goes to the process, which reads it if the request still waits, else drops it. The
\* agent's end may be stored by now, or carried out: then no process reads it.
Put(r) ==
    /\ up /\ r \in toPut /\ view[r] = "open" /\ toPut' = toPut \ {r}
    /\ IF alive /\ r \notin cut
         THEN /\ req' = [req EXCEPT ![r] = IF @ = "waiting" THEN "answer" ELSE @]
              /\ hands' = [hands EXCEPT ![r] = @ + 1]
         ELSE UNCHANGED <<req, hands>>
    /\ UNCHANGED <<inst, alive, record, cut, deaths, up, crashes, stored, did, awaits, view, facts,
                   wrong, doomed>>

\* HandsAgain: a node that started again does not look, and hands it once more.
HandAgain(r) ==
    /\ Break = "HandsAgain" /\ up /\ crashes > 0 /\ r \in awaits /\ alive /\ hands[r] = 1
    /\ req' = [req EXCEPT ![r] = IF @ = "waiting" THEN "answer" ELSE @]
    /\ hands' = [hands EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<inst, alive, record, cut, deaths, node, facts, wrong, doomed>>

\* The record says what became of a handed answer, whatever order was carried out since.
Settle(r) ==
    /\ up /\ r \in awaits
    /\ view[r] # "open" \/ (Break = "HandedIsRead" /\ r \notin toPut)
    /\ awaits' = awaits \ {r} /\ toPut' = toPut \ {r}
    /\ Say(CASE view[r] = "answer" \/ Break = "HandedIsRead" -> "answered"
             [] view[r] = "other" \/ Break = "SilentIsStale" -> "stale"
             [] OTHER -> "unknown", r)
    /\ UNCHANGED <<inst, proc, up, crashes, stored, did, view, ghosts>>

\* The end is carried out.
End ==
    /\ Turn /\ Next1 = 0 /\ did' = did + 1
    /\ ProcessEnds
    /\ UNCHANGED <<inst, deaths, up, crashes, stored, awaits, toPut, view, facts, ghosts>>

Crash ==
    /\ up /\ crashes < MaxCrashes /\ crashes' = crashes + 1 /\ up' = FALSE
    /\ toPut' = IF Break = "MarkIsHanded" THEN {} ELSE toPut
    /\ UNCHANGED <<inst, proc, stored, did, awaits, view, facts, ghosts>>

Start ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<inst, proc, crashes, stored, did, awaits, toPut, view, facts, ghosts>>

-----------------------------------------------------------------------------
\* The instance.

\* A person answers, whether the host is heard or not.
Answer(r) ==
    /\ pr[r] = "open" \/ (Break = "TwoAnswers" /\ pr[r] = "answering" /\ Len(ord) < 3)
    /\ pr' = [pr EXCEPT ![r] = "answering"] /\ ord' = Append(ord, r)
    /\ UNCHANGED <<given, proc, node, facts, ghosts>>

GiveUp ==
    /\ GivesUp /\ ~given /\ given' = TRUE /\ ord' = Append(ord, 0)
    /\ pr' = [r \in Reqs |->
                IF pr[r] = "open" \/ (Break = "GiveUpDrops" /\ pr[r] = "answering")
                THEN "closed" ELSE pr[r]]
    /\ UNCHANGED <<proc, node, facts, ghosts>>

\* The next fact is applied. What became of an answer is applied after a give-up too.
Apply ==
    /\ facts # <<>> /\ facts' = Tail(facts)
    /\ LET what == Head(facts)[1]
           r == Head(facts)[2]
           now == CASE what = "asked" ->
                         IF given /\ Break # "AsksForGiven" THEN "closed" ELSE "open"
                    [] what = "over" ->
                         IF \/ pr[r] = "open" /\ Break # "OverUntold"
                            \/ pr[r] = "answering" /\ Break = "OverCloses"
                         THEN "closed" ELSE pr[r]
                    [] OTHER -> IF pr[r] = "answering" THEN what ELSE pr[r]
       IN pr' = [pr EXCEPT ![r] = now]
    /\ UNCHANGED <<given, ord, proc, node, ghosts>>

-----------------------------------------------------------------------------

Next ==
    \/ \E r \in Reqs : Ask(r) \/ EndsOther(r) \/ Records(r) \/ Read(r) \/ Answer(r)
                    \/ Put(r) \/ HandAgain(r) \/ Settle(r)
    \/ Die \/ Resume \/ Store \/ Refuse \/ Mark \/ End \/ Crash \/ Start
    \/ GiveUp \/ Apply

\* A process that hangs never writes its record: only its end settles what waits for it.
HangSpec ==
    /\ Init /\ [][Next]_vars
    /\ \A r \in Reqs : WF_vars(Read(r)) /\ WF_vars(Put(r)) /\ WF_vars(Settle(r))
    /\ WF_vars(Store) /\ WF_vars(Refuse) /\ WF_vars(Mark)
    /\ WF_vars(End) /\ WF_vars(Start) /\ WF_vars(Apply)

Spec == HangSpec /\ \A r \in Reqs : WF_vars(Records(r))

-----------------------------------------------------------------------------

TypeOK ==
    /\ pr \in [Reqs -> {"none", "open", "answering", "answered", "stale", "unknown", "closed"}]
    /\ given \in BOOLEAN /\ \A i \in 1..Len(ord) : ord[i] \in 0..MaxReqs
    /\ alive \in BOOLEAN /\ req \in [Reqs -> {"none", "waiting", "answer", "other", "gone"}]
    /\ record \in [Reqs -> {"none", "asked", "answer", "other"}] /\ cut \subseteq Reqs
    /\ deaths \in 0..MaxDeaths /\ up \in BOOLEAN /\ crashes \in 0..MaxCrashes
    /\ did <= stored /\ stored <= Len(ord)
    /\ awaits \subseteq Reqs /\ toPut \subseteq awaits
    /\ view \in [Reqs -> {"none", "open", "answer", "other", "nothing"}]
    /\ hands \in [Reqs -> Nat] /\ wrong \in BOOLEAN /\ doomed \in BOOLEAN

\* A prompt has one answer, and that is handed once at most, to the request it names.
OneAnswer == \A r \in Reqs : Cardinality({i \in 1..Len(ord) : ord[i] = r}) <= 1
HandedOnce == \A r \in Reqs : hands[r] <= 1
OnlyNamed == ~wrong

\* What a prompt says is true. An answer that ended its request is never shown as one that did
\* not, and the other way around.
PromptIsTrue ==
    \A r \in Reqs :
      /\ pr[r] = "answered" => req[r] = "answer"
      /\ pr[r] \in {"stale", "closed"} => req[r] # "answer"

\* Nobody is asked for an agent that was given up.
NotAskedForGiven == given => \A r \in Reqs : pr[r] # "open"

\* No answer is taken once the agent's end is on its host.
NotDoomed == ~doomed

\* Whoever answered hears what became of it.
AnswersSettle ==
    \A r \in Reqs : pr[r] = "answering" ~> pr[r] \in {"answered", "stale", "unknown"}

\* An end that is on its host is carried out, though an answer waits for its record.
EndCarriedOut == (\E i \in 1..stored : ord[i] = 0) ~> (\E i \in 1..did : ord[i] = 0)

\* After a give-up every answer settles, though the process hung.
GivenSettle ==
    \A r \in Reqs :
      given /\ pr[r] = "answering" ~> pr[r] \in {"answered", "stale", "unknown"}

\* A prompt does not stay open after its request ended.
PromptCloses ==
    \A r \in Reqs : pr[r] = "open" /\ req[r] \in {"other", "gone"} ~> pr[r] # "open"

=============================================================================
