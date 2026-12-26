-------------------------------- MODULE Link --------------------------------
(***************************************************************************)
(* The link between the instance, which holds the tree, the mail and the   *)
(* scheduler, and the node of one other host, which holds an agent's       *)
(* process, its files and its worktree (F-891). Each side has a store of   *)
(* its own. The instance tells the node what to do by orders (start, hand  *)
(* a message, answer a call, end), and the node tells the instance what    *)
(* happened by facts (an order settled, a report, a tool call, a process   *)
(* gone). The link may be cut at any step, either side may restart at any  *)
(* step, and the host may lose its power or its disk.                      *)
(*                                                                         *)
(* The rules:                                                              *)
(*                                                                         *)
(* 1. An order and a fact are rows, numbered in order on the side that     *)
(*    writes them, before they are sent. They are sent again until the     *)
(*    other side says it stored them. The other side takes only the next   *)
(*    number, so one sent twice is taken once.                             *)
(* 2. A side says "stored" only once its own row is on its disk, and the   *)
(*    writer drops a row only after that word.                             *)
(* 3. The node marks an order begun before it acts, and settled after. A   *)
(*    restart in between reads the evidence of the act (the process's      *)
(*    record, the message's claimed file) and never acts again blind. A    *)
(*    power loss can take evidence that was not yet on the disk, so after  *)
(*    one only evidence that is there counts, and its absence proves       *)
(*    nothing. The order is then settled as unknown: it is not done again, *)
(*    and the sender is told that it is not known. A start settled so is   *)
(*    followed by its process's end, and the resume of rule 9 takes it up. *)
(* 4. The instance writes what a fact changes and its cursor over the      *)
(*    facts in one transaction. The node writes a fact and its offset in   *)
(*    the agent's log in one transaction.                                  *)
(* 5. A tool call the instance must answer waits at the node. Past its     *)
(*    bound, or when the node restarts, the agent is told the outcome will *)
(*    come later, and the late answer goes to it as a message.             *)
(* 6. The node starts nothing by itself, at its boot either: only an order *)
(*    starts a process.                                                    *)
(* 7. Silence is not an end. The instance never starts the agent again     *)
(*    elsewhere because the link is down. Only a person's word does (the   *)
(*    give-up). It moves the agent's fence on, so the old process's report *)
(*    never becomes the agent's, and it writes an end for the old process. *)
(*    The node carries that order out once its host answers again, and the *)
(*    old process's commits and its stale report are kept and shown. A     *)
(*    call under an older fence changes nothing. A message or an answer    *)
(*    that surely did not go in is handed back to the mail, which tells    *)
(*    the sender or gives it to the agent started elsewhere.               *)
(* 8. A node's store has an id of its own, made with it. A node that comes *)
(*    back with another id lost its store: the instance starts both        *)
(*    numberings again and shows the agent as lost. It writes an end for   *)
(*    whatever process of that name is left there, and starts the agent    *)
(*    again only by a person's word, since a lost store does not say       *)
(*    whether the process ran on. In the same transaction it settles what  *)
(*    it had sent: each order with no applied outcome is unknown, since    *)
(*    the lost store may have carried it out, and its sender is told so.   *)
(*    What waited for a resume (rule 9) surely did not go in, and is       *)
(*    handed back as not delivered.                                        *)
(* 9. A message or an answer that finds no process is refused. If the      *)
(*    agent is resumed, the instance writes it again after the resume.     *)
(* 10. A message and an answer leave the line of orders once they are      *)
(*     handed to the process, and the orders behind them go on. So an      *)
(*     agent that hangs can be ended. The agent's own word (the replay)    *)
(*     comes later and settles them. If the process ends with no such      *)
(*     word, the outcome is unknown. It may come after the fact that the   *)
(*     process is gone. So the instance writes a resume, and with it what  *)
(*     a gone process did not take, only once every order before it has    *)
(*     its outcome. While it owes that resume it writes no new message or  *)
(*     answer: each would be one more order to wait for. They stay in the  *)
(*     mail and are written after the resume, which keeps the messages in  *)
(*     their order too. Several may wait for the agent's word at once:     *)
(*     each replay names its own message.                                  *)
(* 11. A fact that the instance can't take changes nothing, and it takes   *)
(*     none after it: the link is stuck. Its orders still go out. Only a   *)
(*     person passes over that fact, by the id of the node's store and the *)
(*     fact's number as they read them. The number alone may be another    *)
(*     fact's by then, since a lost store numbers from 1 again. The fact   *)
(*     is kept whole with that act, and the cursor moves past it in the    *)
(*     same transaction. What it said is not known here. So an order it    *)
(*     was about is unknown, and its sender is told so. A call is answered *)
(*     that its outcome is not known, or the agent would wait for good.    *)
(*     After any other fact of the agent's own fence the agent is shown as *)
(*     lost: its state, its report or its end may be what was passed over. *)
(*     No resume and no end is written for that. The pass lets the         *)
(*     connection go, since what came behind the fact was dropped and is   *)
(*     sent again only after a hello.                                      *)
(*                                                                         *)
(* Models CodingAgentFramework.Link (the instance's side: the orders'      *)
(* rows, the facts' cursor, the hello), CodingAgentFramework.Link.Node (the *)
(* node's side: the inbox, the outbox) and CodingAgentFramework.Sessions.  *)
(* Node (the worker of the orders). The resume once and the give-up, in    *)
(* CodingAgentFramework.Delegates, do not exist yet.                       *)
(*                                                                         *)
(* What it abstracts. One host, one agent, one message or two, and one     *)
(* tool call.                                                              *)
(* One row at a time is on its way in each direction; a connection keeps   *)
(* the order of what it carries, so a window of many adds no behavior      *)
(* the rule of the next number does not already refuse. A restart of the   *)
(* instance is a cut: its rows are its only state, and each step here      *)
(* writes whole transactions. An agent makes one commit; keeping it is a   *)
(* fetch, which here is the fact that names it. A host that sleeps is a    *)
(* cut too: nothing on it runs meanwhile, which is a behavior where its    *)
(* steps come late. How long a cut lasts is not modeled: no rule may read  *)
(* it. What a view shows while the link is down is the last fact applied   *)
(* and its age, which needs no rule here. A power loss takes a report that *)
(* was not read yet, or leaves it; an offset past the end of a log that    *)
(* lost its tail is not modeled. A process that dies by itself, with the   *)
(* host up, is a power loss that took no evidence, which is one of its two *)
(* choices: what the log and the disk hold is read, and only a message     *)
(* handed with no replay is unknown. A message in the node's hand that     *)
(* was not handed yet is then refused, as one the node takes up just after *)
(* a power loss is. The link and the node are up again after a power loss, *)
(* and what was on the wire is sent again, so that it was down adds no     *)
(* outcome. Left out are a cut or a restart of the node after such an end, *)
(* and the end of the resumed process too. How a start, a message and an   *)
(* end act on the process are Start.tla's, Stream.tla's and                *)
(* Delivery.tla's; here a start and an end are one act each, and a message *)
(* is handed, then taken. How the fetch of the commits, the lease of the   *)
(* agent's seat and a tool call held for a person's permission go are      *)
(* specs of their own, and so is an instance whose store was put back from *)
(* an older copy.                                                          *)
(*                                                                         *)
(* Fairness: every step that is not a fault or a person's choice happens   *)
(* once it can. Cuts, restarts, a power loss, a lost disk, a give-up, the  *)
(* parent's message, a call's bound and a fact that can't be taken get     *)
(* none, and the faults are bounded. A person who is shown a stuck link    *)
(* does act in the end: with nobody there, it stays stuck. Under HangSpec  *)
(* the agent may hang: what it takes, calls and reports gets none either.  *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_Link_<value>.cfg that TLC must fail.                            *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxCuts,     \* cuts of the link, a restart of the instance among them
    MaxRestarts, \* restarts of the node alone: the agent's process lives on
    MaxOffs,     \* power losses of the host: the process ends, both stores stay
    MaxWipes,    \* times the host comes back with its store lost
    Talks,       \* what else goes on: "message" (the parent sends one), "next" (and a second
                 \*   one after it), "call" (a tool call), "stuck" (the instance can't take a
                 \*   fact), "again" (nor one after that, which may be the same one)
    GivesUp,     \* TRUE: a person may give the agent up while the link is down
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "ResendRuns",    \* an order that comes a second time is taken as new
    "AckFirst",      \* the node says "stored" before its row is on its disk
    "PruneAtSend",   \* the node drops a fact once it is sent
    "ApplyApart",    \* the instance writes a fact's effect and its cursor in two transactions
    "FactApart",     \* the node writes the report's fact and the log's offset in two
    "DoneFirst",     \* the node settles an order before it acts
    "BlindRedo",     \* after a restart the node acts again without reading the evidence
    "UnknownRedone", \* an order whose evidence a power loss took is done again
    "UnknownIsRefused", \* a message whose evidence a power loss took counts as not taken
    "UnknownSilent", \* nobody is told that an order's outcome is not known
    "LostMailSilent", \* what was sent to a lost store is dropped, and nobody is told
    "WaitingDropped", \* what waits for a resume is dropped when none can come any more
    "LostMailIsBack", \* what was sent to a lost store counts as surely not delivered
    "LateDropped",   \* an answer that comes after its call's bound is dropped
    "RefusedDropped", \* what a gone process did not take is not written again after the resume
    "NodeResumes",   \* the node starts its agent again by itself when the host boots
    "SilentIsGone",  \* the instance starts the agent elsewhere because the link is down
    "StaleCounts",   \* a report under an older fence is taken as the agent's
    "StaleCallActs", \* a call under an older fence acts at the instance
    "StaleDropped",  \* what comes under an older fence is dropped, commits and all
    "LeftRunning",   \* a give-up writes no end for the old process
    "KeepsTurn",     \* an order that waits for the agent's word holds up the orders behind it
    "HandedIsIn",    \* a message that was handed counts as taken
    "GoneIsBack",    \* what has no outcome is written again on the word that the process is gone
    "ResumesAtOnce", \* the resume is written before the orders before it have their outcome
    "SameNode",      \* the instance does not read the node's id at the hello
    "CallUnanswered", \* a call that was passed over gets no answer
    "PassedOpen",    \* an order whose outcome was passed over stays open
    "PassedSilent",  \* a pass over what a fact said of the agent leaves the agent as it is shown
    "NumberOnly"     \* a person passes over a fact by its number alone
}

ASSUME
    /\ {MaxCuts, MaxRestarts, MaxOffs, MaxWipes} \subseteq Nat
    /\ Talks \subseteq {"message", "next", "call", "stuck", "again"} /\ GivesUp \in BOOLEAN
    /\ Break \in Breaks

\* The most orders one node is sent: start, msg, reply, start (the resume), end, and the message
\* and the answer once more. A second message adds two.
Second == IF "next" \in Talks THEN 2 ELSE 0
MaxOrd == 7 + Second
Ords == 1..MaxOrd
\* The most facts one node writes: seven settled orders, the call, the report, a process gone,
\* and one more that only FactApart writes.
MaxFacts == 11 + Second

VARIABLES
    conn,    \* the link is up
    \* The instance's rows.
    ord,     \* the orders to this node, each [k: its kind, f: its fence]
    acked,   \* the orders the node said it stored
    applied, \* the facts applied
    knows,   \* the node id that `ord`, `acked` and `applied` belong to
    fence,   \* the agent's current fence
    result,  \* the fences of the reports taken as the agent's, in order
    given,   \* a person gave the agent up
    other,   \* the agent was started again elsewhere, under the current fence
    kept,    \* the instance holds the commit made on the host, or shows it
    closed,  \* the orders whose outcome is applied
    told,    \* what the sender of an order knows, <<its kind, the outcome>>: "in", "unknown", or
             \*   "back" (it surely did not go in, and the mail has it again)
    stale,   \* ghost: a call under an older fence acted
    lost,    \* the agent is shown as lost: its node lost its store, or a fact of it was passed over
    due,     \* the refused orders to write again if the agent is resumed, in order
    owes,    \* the process is gone, and its resume waits for the outcome of each order before it
    \* The node's rows.
    nid,     \* the id of the node's store
    inbox,   \* the orders stored: the first `inbox` of them
    did,     \* o -> "none", "begun", "waits" (handed, the agent's word is not there yet), "done",
             \*   "refused" (no process to act on) or "unknown"
    facts,   \* the facts written, each [k: its kind, f: its fence, o: the order it is about,
             \*   w: whether the branch's head it names holds the commit]
    pruned,  \* the facts dropped: the instance said it applied them
    call,    \* the agent's tool call: "none", "open" (the agent waits), "later" (it was told the
             \*   outcome comes later) or "heard"
    read,    \* the report was read from the agent's log
    noted,   \* the process's end was written as a fact
    \* The host's world.
    proc,    \* the agent's process: "none", "live", "gone" (it died) or "ended" (by an order)
    runs,    \* the fence the process was started under
    wrote,   \* the agent wrote its report to its log
    made,    \* the agent made a commit in its worktree there
    line,    \* the messages and answers handed to the process that it did not take yet, in order
    dark,    \* the orders whose evidence is not on the disk, and never will be: begun before a
             \*   power loss, or handed to a process that ended with no word of them
    \* The node's memory.
    hand,    \* the order its worker has in hand, or 0
    \* On the wire, 0 when nothing is.
    down, up, dack, uack,
    \* The fact that the instance can't take.
    stuck,   \* the instance holds such a fact, and takes no other on this connection
    seen,    \* what a person read of it: <<the node id, the number>>
    skipped, \* the orders whose outcome was passed over
    \* Bounds and ghosts.
    refusals,
    amiss,   \* ghost: a person passed over another fact than the one they read of
    cuts, restarts, offs, wipes,
    ran,     \* ghost: o -> how many times order o acted on the world, or was taken by the agent
    counted, \* ghost: n -> how many times fact n changed the instance
    twice,   \* ghost: a process was started over a live one
    sent,    \* ghost: "msg" and "reply" once the instance wrote such an order, to any store
    went     \* ghost: the kinds of the orders that acted, whatever store carried them out

mail == <<kept, closed, told, stale, lost, due, owes>>
inst == <<ord, acked, applied, knows, fence, result, given, other, mail>>
node == <<nid, inbox, did, facts, pruned, call, read, noted>>
world == <<proc, runs, wrote, made, dark, line>>
wire == <<down, up, dack, uack>>
faults == <<cuts, restarts, offs, wipes>>
ghosts == <<ran, counted, twice, sent, went>>
pass == <<stuck, seen, skipped, refusals, amiss>>
vars == <<conn, inst, node, world, hand, wire, pass, faults, ghosts>>

-----------------------------------------------------------------------------

Order(k, f) == [k |-> k, f |-> f]
\* A fact names the head of the agent's branch, so the commit on it, as it is when it is written.
Fact(k, f, o) == [k |-> k, f |-> f, o |-> o, w |-> made]
HasOrder(k) == \E o \in 1..Len(ord) : ord[o].k = k
Starts == {o \in 1..Len(ord) : ord[o].k = "start"}
\* The node's store knows the agent's process: a store made anew does not.
Watched == \E o \in 1..inbox : o <= Len(ord) /\ ord[o].k = "start" /\ did[o] # "none"
Settled(o) == did[o] \in {"done", "refused", "unknown"}
\* The order is no longer in the line.
Left(o) == Settled(o) \/ (did[o] = "waits" /\ Break # "KeepsTurn")
\* An order that only the agent's word settles.
Talk(o) == ord[o].k \in {"msg", "next", "reply"}
In(s) == {s[i] : i \in 1..Len(s)}
\* The fence of the last start the node took up.
StartFence ==
    LET S == {o \in 1..inbox : ord[o].k = "start" /\ did[o] # "none"}
    IN ord[CHOOSE o \in S : \A p \in S : p <= o].f
NoWire == down' = 0 /\ up' = 0 /\ dack' = 0 /\ uack' = 0

Init ==
    /\ conn = FALSE
    /\ ord = <<Order("start", 1)>> /\ acked = 0 /\ applied = 0 /\ knows = 1
    /\ fence = 1 /\ result = <<>> /\ given = FALSE /\ other = FALSE
    /\ lost = FALSE /\ due = <<>> /\ owes = FALSE
    /\ kept = FALSE /\ closed = {} /\ told = {} /\ stale = FALSE
    /\ nid = 1 /\ inbox = 0 /\ did = [o \in Ords |-> "none"] /\ facts = <<>> /\ pruned = 0
    /\ call = "none" /\ read = FALSE /\ noted = FALSE
    /\ proc = "none" /\ runs = 0 /\ wrote = FALSE /\ made = FALSE /\ dark = {}
    /\ line = <<>>
    /\ hand = 0
    /\ down = 0 /\ up = 0 /\ dack = 0 /\ uack = 0
    /\ stuck = FALSE /\ seen = <<0, 0>> /\ skipped = {} /\ refusals = 0 /\ amiss = FALSE
    /\ cuts = 0 /\ restarts = 0 /\ offs = 0 /\ wipes = 0
    /\ ran = [o \in Ords |-> 0] /\ counted = [n \in 1..MaxFacts |-> 0]
    /\ twice = FALSE /\ sent = {} /\ went = {}

-----------------------------------------------------------------------------
\* The link.

\* What an order with no applied outcome is, once the store it was sent to is lost.
LostOutcome == IF Break = "LostMailIsBack" THEN "back" ELSE "unknown"

\* Orders that surely did not go in are handed back.
Back(q) == {<<q[i].k, "back">> : i \in 1..Len(q)}
\* So is what waits for a resume, when none can come any more.
Waiting == IF Break = "WaitingDropped" THEN {} ELSE Back(due)

\* The link comes up. The node's hello names its id. Another id than the one the numbers belong
\* to is a node that lost its store: both numberings start again, with an end for a process that
\* may be left there, and an agent with no report that was not given up is lost. What the lost
\* store had been sent is settled here, or nobody would ever hear of it.
Connect ==
    /\ ~conn /\ conn' = TRUE
    /\ IF nid = knows \/ Break = "SameNode"
         THEN UNCHANGED <<inst, counted>>
         ELSE /\ knows' = nid /\ acked' = 0 /\ applied' = 0
              /\ counted' = [n \in 1..MaxFacts |-> 0]
              /\ ord' = <<Order("end", fence)>> /\ due' = <<>> /\ lost' = (result = <<>> /\ ~given)
              /\ closed' = {} /\ owes' = FALSE
              /\ told' = IF Break = "LostMailSilent" THEN told
                         ELSE told \cup Waiting \cup
                              {<<ord[o].k, LostOutcome>> :
                                 o \in {p \in 1..Len(ord) \ closed : ord[p].k # "end"}}
              /\ UNCHANGED <<fence, result, given, other, kept, stale>>
    /\ UNCHANGED <<node, world, hand, wire, faults, ran, twice, sent, went>>

\* A cut loses what is on the wire, in either direction. A restart of the instance is one.
Cut ==
    /\ conn /\ cuts < MaxCuts
    /\ conn' = FALSE /\ cuts' = cuts + 1 /\ NoWire
    /\ UNCHANGED <<inst, node, world, hand, restarts, offs, wipes, ghosts>>

SendOrder ==
    /\ conn /\ down = 0 /\ dack = 0 /\ acked < Len(ord)
    /\ down' = acked + 1
    /\ UNCHANGED <<conn, inst, node, world, hand, up, dack, uack, faults, ghosts>>

\* The node stores the next order and says so. One it holds already is only said again, and one
\* past the next is not taken.
TakeOrder ==
    /\ conn /\ down # 0
    /\ down' = 0 /\ dack' = IF down <= inbox + 1 THEN down ELSE 0
    /\ inbox' = IF down = inbox + 1 THEN down ELSE inbox
    /\ ran' = IF Break = "ResendRuns" /\ down <= inbox THEN [ran EXCEPT ![down] = @ + 1] ELSE ran
    /\ UNCHANGED <<conn, inst, nid, did, facts, pruned, call, read, noted, world, hand, up, uack,
                   faults, counted, twice, sent, went>>

\* AckFirst: the word goes out and a restart comes before the row is on the disk.
AckUnstored ==
    /\ Break = "AckFirst" /\ conn /\ down = inbox + 1 /\ restarts < MaxRestarts
    /\ acked' = down /\ restarts' = restarts + 1
    /\ conn' = FALSE /\ hand' = 0 /\ NoWire
    /\ UNCHANGED <<ord, applied, knows, fence, result, given, other, mail, node, world,
                   cuts, offs, wipes, ghosts>>

AckOrder ==
    /\ conn /\ dack # 0
    /\ dack' = 0 /\ acked' = IF dack > acked THEN dack ELSE acked
    /\ UNCHANGED <<conn, ord, applied, knows, fence, result, given, other, mail, node,
                   world, hand, down, up, uack, faults, ghosts>>

SendFact ==
    /\ conn /\ up = 0 /\ uack = 0 /\ pruned < Len(facts)
    /\ up' = pruned + 1
    /\ pruned' = IF Break = "PruneAtSend" THEN pruned + 1 ELSE pruned
    /\ UNCHANGED <<conn, inst, nid, inbox, did, facts, call, read, noted, world, hand, down, dack,
                   uack, faults, ghosts>>

\* What a fact changes at the instance. The commit it names is kept whatever its fence.
Effect(fact) ==
    /\ kept' = (kept \/ (fact.w /\ (Break = "StaleDropped" => fact.f = fence)))
    /\ closed' = IF fact.o = 0 THEN closed ELSE closed \cup {fact.o}
    /\ told' = CASE fact.k = "settled" -> told \cup {<<ord[fact.o].k, "in">>}
                 [] fact.k = "unknown" /\ Break # "UnknownSilent" ->
                      told \cup {<<ord[fact.o].k, "unknown">>}
                 [] fact.k = "refused" /\ fact.f # fence -> told \cup Back(<<ord[fact.o]>>)
                 [] OTHER -> told
    /\ stale' = (stale \/ (fact.k = "call" /\ fact.f # fence /\ Break = "StaleCallActs"))
    /\ LET gone == fact.k = "gone" /\ fact.f = fence /\ result = <<>> /\ Cardinality(Starts) = 1
           \* No process took it: kept for a resume.
           back == IF fact.k = "refused" /\ fact.f = fence /\ Break # "RefusedDropped"
                     THEN <<ord[fact.o]>> ELSE <<>>
           open == {p \in 1..Len(ord) \ closed' : ord[p].k # "end"}
           \* The process died with no report: it is resumed once, on its host, in its worktree,
           \* when each order before the resume has its outcome.
           resume == (owes \/ gone) /\ (open = {} \/ Break \in {"GoneIsBack", "ResumesAtOnce"})
           again == IF Break = "GoneIsBack" THEN SelectSeq(ord, LAMBDA x : x.k # "start") ELSE <<>>
           late == Break = "ResumesAtOnce" /\ back # <<>> /\ \E p \in Starts : p > fact.o
       IN /\ owes' = ((owes \/ gone) /\ ~resume)
          /\ due' = IF resume \/ late THEN <<>> ELSE due \o back
          /\ CASE resume -> ord' = Append(ord, Order("start", fence)) \o again \o due \o back
               [] late -> ord' = ord \o back
               [] fact.k = "call" /\ (fact.f = fence \/ Break = "StaleCallActs") ->
                    ord' = Append(ord, Order("reply", fact.f))
               [] fact.k = "report" /\ (fact.f = fence \/ Break = "StaleCounts") ->
                    ord' = IF HasOrder("end") THEN ord ELSE Append(ord, Order("end", fact.f))
               [] OTHER -> UNCHANGED ord
    /\ sent' = IF fact.k = "call" /\ (fact.f = fence \/ Break = "StaleCallActs")
                 THEN sent \cup {"reply"} ELSE sent
    /\ result' = IF fact.k = "report" /\ (fact.f = fence \/ Break = "StaleCounts")
                   THEN Append(result, fact.f) ELSE result

\* The instance applies the next fact, its effect and the cursor in one transaction, and says so.
\* One it applied already is only said again.
ApplyFact ==
    /\ conn /\ up # 0 /\ ~stuck
    /\ up' = 0 /\ uack' = up
    /\ IF up = applied + 1
         THEN /\ applied' = up
              /\ counted' = [counted EXCEPT ![up] = @ + 1]
              /\ Effect(facts[up])
         ELSE UNCHANGED <<applied, counted, ord, result, due, owes, kept, closed, told, stale,
                          sent>>
    /\ UNCHANGED <<conn, acked, knows, fence, given, other, lost, node, world, hand, down, dack,
                   faults, ran, twice, went>>

\* ApplyApart: the effect is written and a restart comes before the cursor is.
ApplyUncounted ==
    /\ Break = "ApplyApart" /\ conn /\ up = applied + 1 /\ cuts < MaxCuts
    /\ counted' = [counted EXCEPT ![up] = @ + 1]
    /\ Effect(facts[up])
    /\ conn' = FALSE /\ cuts' = cuts + 1 /\ NoWire
    /\ UNCHANGED <<acked, applied, knows, fence, given, other, lost, node, world, hand, restarts,
                   offs, wipes, ran, twice, went>>

AckFact ==
    /\ conn /\ uack # 0
    /\ uack' = 0 /\ pruned' = IF uack > pruned THEN uack ELSE pruned
    /\ UNCHANGED <<conn, inst, nid, inbox, did, facts, call, read, noted, world, hand, down, up,
                   dack, faults, ghosts>>

\* The instance can't take the next fact, and holds it until the connection ends. The same fact may
\* be taken after the next hello, by a new release of the instance.
Refuse ==
    /\ "stuck" \in Talks /\ refusals < (IF "again" \in Talks THEN 2 ELSE 1)
    /\ conn /\ up = applied + 1 /\ ~stuck
    /\ stuck' = TRUE /\ refusals' = refusals + 1
    /\ UNCHANGED <<conn, inst, node, world, hand, wire, seen, skipped, amiss, faults, ghosts>>

\* A person reads which fact it is.
Look ==
    /\ stuck /\ seen # <<knows, up>>
    /\ seen' = <<knows, up>>
    /\ UNCHANGED <<conn, inst, node, world, hand, wire, stuck, skipped, refusals, amiss, faults,
                   ghosts>>

\* And passes over it, some time after. Its effect is that of an outcome that is not known, or none.
\* A call has its answer: here one that says the outcome is not known.
Pass ==
    /\ stuck /\ seen[2] = up /\ (seen[1] = knows \/ Break = "NumberOnly")
    /\ LET fact == facts[up]
           about == fact.o # 0 /\ Break # "PassedOpen"
           asks == fact.k = "call"
       IN /\ Effect(CASE about -> [fact EXCEPT !.k = "unknown"]
                      [] asks /\ Break # "CallUnanswered" -> fact
                      [] OTHER -> [fact EXCEPT !.k = "passed", !.o = 0])
          /\ lost' = (lost \/ (fact.o = 0 /\ ~asks /\ fact.f = fence /\ Break # "PassedSilent"))
          /\ skipped' = IF about THEN skipped \cup {fact.o} ELSE skipped
    /\ applied' = up /\ counted' = [counted EXCEPT ![up] = @ + 1]
    /\ amiss' = (amiss \/ seen[1] # knows)
    /\ conn' = FALSE /\ NoWire /\ stuck' = FALSE /\ seen' = <<0, 0>>
    /\ UNCHANGED <<acked, knows, fence, given, other, node, world, hand, refusals, faults, ran,
                   twice, went>>

\* Every other step. The fact is held by its connection, and a lost store's orders are gone.
Beside ==
    /\ stuck' = (stuck /\ conn') /\ skipped' = IF knows' = knows THEN skipped ELSE {}
    /\ UNCHANGED <<seen, refusals, amiss>>

-----------------------------------------------------------------------------
\* The instance's own acts.

\* The parent sends the agent a message, once. While a resume is owed it stays in the mail. An
\* answer needs no such guard here: it is written in the step that applies its call, and the node
\* tells a process's calls before its end.
Message ==
    /\ "message" \in Talks /\ ~HasOrder("msg") /\ ~HasOrder("end") /\ Len(ord) > 0 /\ ~given
    /\ ~owes
    /\ ord' = Append(ord, Order("msg", fence)) /\ sent' = sent \cup {"msg"}
    /\ UNCHANGED <<conn, acked, applied, knows, fence, result, given, other, mail, node,
                   world, hand, wire, faults, ran, counted, twice, went>>

\* And a second one, while the first may still be on its way.
NextMessage ==
    /\ "next" \in Talks /\ "msg" \in sent /\ "next" \notin sent /\ ~HasOrder("end") /\ ~given
    /\ ~owes
    /\ ord' = Append(ord, Order("next", fence)) /\ sent' = sent \cup {"next"}
    /\ UNCHANGED <<conn, acked, applied, knows, fence, result, given, other, mail, node,
                   world, hand, wire, faults, ran, counted, twice, went>>

\* A person gives the agent up while its host does not answer, or once it is lost: it starts
\* again elsewhere under a new fence, and an end waits for the old process. What waited for a
\* resume there is handed back.
GiveUp ==
    /\ ~conn \/ lost
    /\ ~other /\ result = <<>>
    /\ GivesUp \/ Break = "SilentIsGone"
    /\ given' = (Break # "SilentIsGone") /\ other' = TRUE /\ fence' = fence + 1
    /\ ord' = IF HasOrder("end") \/ Break = "LeftRunning"
                THEN ord ELSE Append(ord, Order("end", fence))
    /\ due' = <<>> /\ owes' = FALSE /\ told' = told \cup Waiting
    /\ UNCHANGED <<conn, acked, applied, knows, result, kept, closed, stale, lost, node, world,
                   hand, wire, faults, ghosts>>

\* The agent elsewhere reports.
OtherReports ==
    /\ other /\ \A i \in 1..Len(result) : result[i] # fence
    /\ result' = Append(result, fence)
    /\ UNCHANGED <<conn, ord, acked, applied, knows, fence, given, other, mail, node,
                   world, hand, wire, faults, ghosts>>

-----------------------------------------------------------------------------
\* The node's worker: the orders in turn, one in hand.

\* The order can act: a start and an end always, a message and an answer only on a live process.
Acts(o) == ord[o].k \in {"start", "end"} \/ proc = "live"

Begin(o) ==
    /\ hand = 0 /\ o <= inbox /\ did[o] = "none" /\ \A p \in 1..(o - 1) : Left(p)
    /\ hand' = o
    /\ IF Break = "DoneFirst"
         THEN /\ did' = [did EXCEPT ![o] = "done"]
              /\ facts' = Append(facts, Fact("settled", ord[o].f, o))
         ELSE /\ did' = [did EXCEPT ![o] = "begun"] /\ UNCHANGED facts
    /\ UNCHANGED <<conn, inst, nid, inbox, pruned, call, read, noted, world, wire, faults, ghosts>>

\* The agent takes the orders of S, in one step.
Taken(S) ==
    /\ ran' = [o \in Ords |-> IF o \in S THEN ran[o] + 1 ELSE ran[o]]
    /\ went' = went \cup {ord[o].k : o \in S}
HasReply(S) == \E o \in S : ord[o].k = "reply"

\* The process ends with what is still in its line. It may have taken the first of these with no
\* word in its log, so nothing tells whether it did.
Unread == {{line[i] : i \in 1..n} : n \in 0..Len(line)}

\* What an order does to the world. A message or an answer is only handed.
Do(o) ==
    CASE ord[o].k = "start" ->
           /\ proc' = "live" /\ runs' = ord[o].f /\ noted' = FALSE
           /\ twice' = (twice \/ proc = "live")
           /\ ran' = [ran EXCEPT ![o] = @ + 1]
           /\ UNCHANGED <<call, went, line, dark>>
      [] ord[o].k = "end" ->
           /\ proc' = "ended" /\ line' = <<>> /\ dark' = dark \cup In(line)
           /\ \E S \in Unread :
                /\ Taken(S \cup {o}) /\ call' = IF HasReply(S) THEN "heard" ELSE call
           /\ UNCHANGED <<runs, noted, twice>>
      [] OTHER ->
           /\ line' = Append(line, o)
           /\ UNCHANGED <<proc, runs, noted, call, twice, ran, went, dark>>

\* The order acted, as the node reads on its disk: a process's record, or a message's file that
\* was claimed.
Acted(o) == ran[o] > 0 \/ o \in In(line)

Act(o) ==
    /\ hand = o /\ Acts(o)
    /\ IF o \in dark THEN Break = "UnknownRedone" ELSE ~Acted(o)
    /\ Do(o)
    /\ UNCHANGED <<conn, inst, nid, inbox, did, facts, pruned, read, wrote, made, hand,
                   wire, faults, counted, sent>>

\* An order is settled by its evidence, with its fact, in one transaction. One with no process to
\* act on is refused, and the instance's mail decides what becomes of its text. One whose
\* evidence is lost, or never came, is unknown.
Outcome(o) ==
    IF o \in dark
      THEN IF Break = "UnknownIsRefused" /\ ord[o].k # "start" THEN "refused" ELSE "unknown"
      ELSE IF Acted(o) THEN "done" ELSE "refused"
SettleAs(o) ==
    /\ did' = [did EXCEPT ![o] = Outcome(o)]
    /\ facts' = Append(facts, Fact(IF Outcome(o) = "done" THEN "settled" ELSE Outcome(o),
                                   ord[o].f, o))

\* The order in hand is settled. One that was handed to the agent only leaves the line.
Settle(o) ==
    /\ hand = o /\ (o \in dark \/ Acted(o) \/ ~Acts(o))
    /\ hand' = 0
    /\ CASE did[o] # "begun" -> UNCHANGED <<did, facts>>
         [] did[o] = "begun" /\ Talk(o) /\ Acted(o) /\ o \notin dark /\ Break # "HandedIsIn" ->
              did' = [did EXCEPT ![o] = "waits"] /\ UNCHANGED facts
         [] OTHER -> SettleAs(o)
    /\ UNCHANGED <<conn, inst, nid, inbox, pruned, call, read, noted, world, wire, faults, ghosts>>

\* The node reads the agent's word for an order that waits, or that the process ended without it.
Hears(o) ==
    /\ did[o] = "waits" /\ (o \in dark \/ ran[o] > 0)
    /\ SettleAs(o)
    /\ UNCHANGED <<conn, inst, nid, inbox, pruned, call, read, noted, world, hand, wire, faults,
                   ghosts>>

\* After a restart, an order left begun is taken in hand again. Act reads the evidence
\* (`Acted`) first; under BlindRedo it does not.
Again(o) ==
    /\ hand = 0 /\ did[o] = "begun"
    /\ hand' = o
    /\ IF Break = "BlindRedo" /\ Acts(o)
         THEN Do(o)
         ELSE UNCHANGED <<ran, went, proc, runs, noted, call, twice, line, dark>>
    /\ UNCHANGED <<conn, inst, nid, inbox, did, facts, pruned, read, wrote, made, wire,
                   faults, counted, sent>>

-----------------------------------------------------------------------------
\* The agent, and what the node reads of it.

\* The agent takes what is first in its line, and its log says so.
Take ==
    /\ proc = "live" /\ line # <<>> /\ line' = Tail(line)
    /\ Taken({Head(line)})
    /\ call' = IF HasReply({Head(line)}) /\ ~(Break = "LateDropped" /\ call = "later")
                 THEN "heard" ELSE call
    /\ UNCHANGED <<conn, inst, nid, inbox, did, facts, pruned, read, noted, proc, runs, wrote,
                   made, dark, hand, wire, faults, counted, twice, sent>>

\* The agent calls a tool the instance answers: the node writes the call as a fact and holds it.
Call ==
    /\ "call" \in Talks /\ proc = "live" /\ ~wrote /\ call = "none" /\ Watched
    /\ call' = "open" /\ facts' = Append(facts, Fact("call", runs, 0))
    /\ UNCHANGED <<conn, inst, nid, inbox, did, pruned, read, noted, world, hand, wire, faults,
                   ghosts>>

\* The call's bound passes: the agent is told the outcome comes later, and its turn goes on.
CallBound ==
    /\ call = "open" /\ call' = "later"
    /\ UNCHANGED <<conn, inst, nid, inbox, did, facts, pruned, read, noted, world, hand, wire,
                   faults, ghosts>>

\* The agent commits, or never does.
Commit ==
    /\ proc = "live" /\ ~wrote /\ ~made
    /\ made' = TRUE
    /\ UNCHANGED <<conn, inst, node, proc, runs, wrote, dark, line, hand, wire, faults, ghosts>>

\* The agent ends its turn with its report, in its log.
Finish ==
    /\ proc = "live" /\ ~wrote /\ call # "open"
    /\ wrote' = TRUE
    /\ UNCHANGED <<conn, inst, node, proc, runs, made, dark, line, hand, wire, faults, ghosts>>

\* The node reads the report from the log: its fact and the log's offset in one transaction.
ReadReport ==
    /\ wrote /\ ~read /\ Watched
    /\ read' = TRUE /\ facts' = Append(facts, Fact("report", runs, 0))
    /\ UNCHANGED <<conn, inst, nid, inbox, did, pruned, call, noted, world, hand, wire, faults,
                   ghosts>>

\* FactApart: the fact is written and a restart comes before the offset is.
ReadUnsaved ==
    /\ Break = "FactApart" /\ wrote /\ ~read /\ Watched /\ restarts < MaxRestarts
    /\ facts' = Append(facts, Fact("report", runs, 0))
    /\ restarts' = restarts + 1 /\ hand' = 0 /\ conn' = FALSE /\ NoWire
    /\ UNCHANGED <<inst, nid, inbox, did, pruned, call, read, noted, world, cuts, offs, wipes,
                   ghosts>>

\* The process died: written once the log is read to its end, so a report in it goes first. A
\* start settled as unknown has no process after the power loss, whether it had one or not.
NoteGone ==
    /\ \/ proc = "gone"
       \/ proc = "none" /\ \E o \in 1..inbox : ord[o].k = "start" /\ did[o] = "unknown"
    /\ ~noted /\ (wrote => read) /\ Watched
    /\ noted' = TRUE /\ facts' = Append(facts, Fact("gone", StartFence, 0))
    /\ UNCHANGED <<conn, inst, nid, inbox, did, pruned, call, read, world, hand, wire, faults,
                   ghosts>>

-----------------------------------------------------------------------------
\* The host's faults.

\* What any end of the node's process does: its memory and its connections are gone, the agent's
\* call to it among them. S is what the agent took with no word of it.
Drop(S) ==
    /\ conn' = FALSE /\ hand' = 0 /\ NoWire
    /\ call' = IF HasReply(S) THEN "heard" ELSE IF call = "open" THEN "later" ELSE call

\* The node restarts. The agent's process is held apart from it and lives on.
NodeRestart ==
    /\ restarts < MaxRestarts /\ restarts' = restarts + 1
    /\ Drop({})
    /\ UNCHANGED <<inst, nid, inbox, did, facts, pruned, read, noted, world, cuts, offs, wipes,
                   ghosts>>

\* The host loses its power and boots. The process is gone and the node's store stays. What was
\* written to the agent's files and not synced may be lost: the evidence of the order in hand and
\* of those that wait, and a report not read yet. An act that never happened left none, which
\* looks the same. An end needs no evidence: no process lives through a power loss. The node
\* starts nothing by itself.
PowerOff ==
    /\ offs < MaxOffs /\ offs' = offs + 1
    /\ \E S \in Unread : Drop(S) /\ Taken(S)
    /\ line' = <<>>
    /\ proc' = IF proc = "live" THEN "gone" ELSE proc
    /\ LET B == {o \in 1..inbox : did[o] \in {"begun", "waits"} /\ ord[o].k # "end"}
       IN \E D \in {B, {o \in B : ran[o] = 0}} : dark' = dark \cup D
    /\ wrote' \in {wrote, wrote /\ read}
    /\ UNCHANGED <<inst, nid, inbox, did, facts, pruned, read, noted, runs, made, cuts, restarts,
                   wipes, counted, twice, sent>>

\* NodeResumes: the node told the end and starts the agent again with no order.
NodeResume ==
    /\ Break = "NodeResumes" /\ proc = "gone" /\ noted
    /\ proc' = "live"
    /\ UNCHANGED <<conn, inst, node, runs, wrote, made, dark, line, hand, wire, faults, ghosts>>

\* The node comes back with its store lost, under a new id: with the host's disk, so nothing of
\* the agent is left, or alone, so the process may run on with nobody to watch it.
Wipe ==
    /\ wipes < MaxWipes /\ wipes' = wipes + 1
    /\ \E S \in Unread : Drop(S) /\ went' = went \cup {ord[o].k : o \in S}
    /\ nid' = nid + 1 /\ inbox' = 0 /\ did' = [o \in Ords |-> "none"] /\ facts' = <<>>
    /\ pruned' = 0 /\ read' = FALSE /\ noted' = FALSE
    /\ \/ proc' = "none" /\ runs' = 0 /\ wrote' = FALSE /\ made' = FALSE
       \/ UNCHANGED <<proc, runs, wrote, made>>
    /\ dark' = {} /\ line' = <<>>
    /\ ran' = [o \in Ords |-> 0]
    /\ UNCHANGED <<inst, cuts, restarts, offs, counted, twice, sent>>

-----------------------------------------------------------------------------

\* The steps that go on by themselves: the framework's, and the agent's.
Links ==
    \/ Connect \/ SendOrder \/ TakeOrder \/ AckOrder \/ SendFact \/ ApplyFact \/ AckFact
    \/ OtherReports
    \/ \E o \in Ords : o <= inbox /\ (Begin(o) \/ Act(o) \/ Settle(o) \/ Hears(o) \/ Again(o))
    \/ ReadReport \/ NoteGone
Framework == Links /\ Beside
Agent == (Take \/ Call \/ Finish) /\ Beside
Others ==
    \/ Cut \/ NodeRestart \/ PowerOff \/ Wipe
    \/ Message \/ NextMessage \/ GiveUp \/ CallBound \/ Commit
    \/ AckUnstored \/ ApplyUncounted \/ ReadUnsaved \/ NodeResume

Next ==
    \/ Framework \/ Agent \/ (Others /\ Beside)
    \/ Refuse \/ Look \/ Pass

\* The person has a fairness of their own: the framework may always have something to do.
Spec == Init /\ [][Next]_vars /\ WF_vars(Framework \/ Agent) /\ WF_vars(Look \/ Pass)

\* An agent that hangs takes nothing and says nothing more.
HangSpec == Init /\ [][Next]_vars /\ WF_vars(Framework) /\ WF_vars(Look \/ Pass)

-----------------------------------------------------------------------------

TypeOK ==
    /\ conn \in BOOLEAN /\ given \in BOOLEAN /\ other \in BOOLEAN
    /\ Len(ord) <= MaxOrd
    /\ \A o \in 1..Len(ord) :
         ord[o].k \in {"start", "msg", "next", "reply", "end"} /\ ord[o].f \in 1..2
    /\ acked \in 0..MaxOrd /\ inbox \in 0..MaxOrd
    /\ Len(facts) <= MaxFacts /\ applied \in 0..MaxFacts /\ pruned \in 0..MaxFacts
    /\ knows \in 1..2 /\ nid \in 1..2 /\ fence \in 1..2 /\ Len(result) <= 2
    /\ lost \in BOOLEAN /\ Len(due) <= 3 /\ owes \in BOOLEAN /\ twice \in BOOLEAN
    /\ did \in [Ords -> {"none", "begun", "waits", "done", "refused", "unknown"}]
    /\ dark \subseteq Ords /\ In(line) \subseteq Ords /\ stale \in BOOLEAN /\ closed \subseteq Ords
    /\ told \subseteq {"start", "msg", "next", "reply", "end"} \X {"in", "unknown", "back"}
    /\ sent \subseteq {"msg", "next", "reply"} /\ went \subseteq {"msg", "next", "reply", "end"}
    /\ call \in {"none", "open", "later", "heard"}
    /\ read \in BOOLEAN /\ noted \in BOOLEAN /\ wrote \in BOOLEAN /\ made \in BOOLEAN
    /\ kept \in BOOLEAN
    /\ proc \in {"none", "live", "gone", "ended"} /\ runs \in 0..2
    /\ hand \in 0..MaxOrd /\ down \in 0..MaxOrd /\ dack \in 0..MaxOrd
    /\ up \in 0..MaxFacts /\ uack \in 0..MaxFacts
    /\ stuck \in BOOLEAN /\ (stuck => conn /\ up = applied + 1)
    /\ skipped \subseteq closed /\ refusals \in 0..2

\* No order acts twice, no process starts over a live one, and no fact changes the instance
\* twice.
OnceEach ==
    /\ ~twice
    /\ \A o \in Ords : ran[o] <= 1
    /\ \A n \in 1..MaxFacts : counted[n] <= 1

\* What one side was told is stored, the other side holds; what the node dropped, the instance
\* applied. Between a lost disk and the next hello the instance cannot know better.
NoneLost ==
    knows = nid => acked <= inbox /\ pruned <= applied

\* An order that reads done acted, or its worker is about to act.
DoneActed == \A o \in Ords : did[o] = "done" => ran[o] >= 1 \/ hand = o

\* A message and an answer go in once, though they may be written to the node twice.
OnceIn ==
    \A k \in {"msg", "next", "reply"} :
      Cardinality({o \in 1..Len(ord) : ord[o].k = k /\ ran[o] > 0}) <= 1

\* What was handed back as not delivered never went in, a lost store's work included.
BackIsTrue == \A k \in went : <<k, "back">> \notin told

\* What its sender was told went in did go in.
InIsTrue == \A k \in {"msg", "next", "reply"} : <<k, "in">> \in told => k \in went

\* The agent never takes the first message after the second one.
MessagesInOrder == [][ "msg" \in went' \ went => "next" \notin went ]_vars

\* No call of a process that was given up acts.
CallCurrent == ~stale

\* The agent has one report, and it is of its current fence.
OneResult ==
    /\ Len(result) <= 1
    /\ \A i \in 1..Len(result) : result[i] = fence

\* An answer that went in was heard, however late it came.
AnswerHeard ==
    \A o \in 1..Len(ord) : ord[o].k = "reply" /\ ran[o] > 0 => call = "heard"

\* A person passes over the fact they read of, and no other.
PassedIsSeen == ~amiss

\* The agent runs in two places only by a person's word, never by silence.
NoSilentSecond == other /\ proc = "live" => given

\* In the end the link is up and everything written was stored, done and applied.
AllSettled ==
    <>[](/\ conn /\ acked = Len(ord) /\ applied = Len(facts) /\ pruned = Len(facts)
         /\ \A o \in 1..Len(ord) : Settled(o))

\* The agent's report arrives, after a resume where its process died, or the agent is shown as
\* lost. No configuration ends the process twice, since a second end is a failure with no resume.
Reported == <>(result # <<>> \/ lost)

\* The sender of an order whose outcome is not known is told so.
UnknownTold == <>[](\A o \in 1..Len(ord) : did[o] = "unknown" => <<ord[o].k, "unknown">> \in told)

\* Every message and answer that was ever sent, to a store that is lost too, has an outcome its
\* sender knows, or waits in sight for a resume of its agent.
SenderKnows ==
    <>[](\A k \in sent :
           \/ \E x \in {"in", "unknown", "back"} : <<k, x>> \in told
           \/ \E i \in 1..Len(due) : due[i].k = k)

\* So it is for an agent that hangs and is given up.
GivenSenderKnows ==
    given ~> (\A k \in sent : \E x \in {"in", "unknown", "back"} : <<k, x>> \in told)

\* An end that is on its host is carried out, though the agent hangs.
EndCarriedOut ==
    (\E o \in 1..inbox : ord[o].k = "end") ~>
      (\E o \in 1..inbox : ord[o].k = "end" /\ did[o] = "done")

\* What a gone process did not take goes in after the resume. A given-up agent's mail goes to the
\* one started elsewhere, which is the mail's own rule. A refusal that was passed over is not known.
RefusedGoesIn ==
    <>[](given \/ \A o \in 1..Len(ord), p \in Starts :
           did[o] = "refused" /\ o \notin skipped /\ p > o => \E q \in 1..Len(ord) : q > p /\ ord[q].k = ord[o].k)

\* A commit made on the host is kept, a given-up or lost agent's too, unless the disk is lost.
WorkKept == <>[](made => kept)

\* A process whose agent was given up, or whose node lost its store, ends once its host answers
\* again. One that is lost by a pass alone may run on: a person ends it, or it goes on.
LeftoverEnds == [](given \/ (lost /\ knows # 1) => <>[](proc # "live"))

=============================================================================
