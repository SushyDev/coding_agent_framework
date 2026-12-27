------------------------------ MODULE HostCall ------------------------------
(***************************************************************************)
(* One tool call of an agent on another host, answered by the instance     *)
(* (F-891, unit 8). The agent calls the node's own listener. The call      *)
(* crosses as a fact, the instance acts, and the answer crosses back as an *)
(* order. The rules:                                                       *)
(*                                                                         *)
(* 1. The node stores the call's row and its fact in one commit, under an  *)
(*    id of the call's own. Only then is the call made.                    *)
(* 2. The instance stores the call `owed` with the cursor over the facts,  *)
(*    once for each id. A call under an older fence is refused by name     *)
(*    there, and once more just before it acts. It changes nothing.        *)
(* 3. The row in the call log is written, under the same id, before the    *)
(*    act. A worker that finds such a row does not act: it answers what    *)
(*    the row says, or that the outcome is not known.                      *)
(* 4. The answer's order and the instance's row are one commit, written    *)
(*    after the call log has the outcome.                                  *)
(* 5. The node writes the answer to the call's connection only while the   *)
(*    call is open. It marks that before it writes. Past the bound, or     *)
(*    when the node starts again, the call is `later`. The row says so     *)
(*    before the agent is told.                                            *)
(* 6. An answer that finds no open call is refused, and one that may not   *)
(*    have been read is unknown. For both the instance sends the outcome   *)
(*    as a message, stored under the call's key. So an agent may hear an   *)
(*    outcome twice, by its connection and by a message, and never not at  *)
(*    all.                                                                 *)
(* 7. A tool that answers at once (Later.tla) sends its outcome as that    *)
(*    message by itself. Its early answer is never sent as a message: it   *)
(*    would take the key, and the outcome would be dropped.                *)
(* 8. A small command that waits (a landing, a proof) names its own id. It *)
(*    asks again under that id when its connection breaks, and joins the   *)
(*    call. Its answer is kept in the node's row before anybody reads it.  *)
(*    This is the exception to rule 6: a call with an id of the caller's   *)
(*    own is told to whoever asks, and to nobody else. No message follows, *)
(*    so the instance knows such a call by its fact. The row says it, not  *)
(*    the tool as here, also when a person passed the fact over.           *)
(*    The row goes some days after its outcome, never before it has one. A *)
(*    call that is asked again after that has its answer once more, from   *)
(*    the instance's row (rule 2). One may also ask with the id alone. When *)
(*    the node has no such row, that is refused, and it makes no call.     *)
(*    "Nothing was made" is said only of a call that was not stored: a     *)
(*    script that hears it calls again under a new id.                     *)
(*                                                                         *)
(* 9. A call of the moment (an interrupt, an answer to a prompt) does not  *)
(*    act once it is too old. That is read as the fact is applied, and     *)
(*    once more just before the act. The node says the age as it sends the *)
(*    fact, by its own clock, and the instance adds the time that it held  *)
(*    the call. No clock is compared with another host's.                  *)
(* 10. A call about the caller's branch names the commit that the branch   *)
(*    was at. It acts only once that commit is here: it is what was        *)
(*    fetched, or what was fetched contains it. Past a bound it is         *)
(*    refused, with the commit's name.                                     *)
(* 11. A person removes the host (HostSeat.tla, rule 9). In that commit    *)
(*    its calls are over: one that had not begun is not made, and one that *)
(*    began keeps its row in the call log. No message is owed, since the   *)
(*    agents there are lost. The link takes no fact and no order of it.    *)
(*    A command there that asks for its call hears nothing: its own bound  *)
(*    ends the wait, and the outcome is unknown to it.                     *)
(*                                                                         *)
(* Models CodingAgentFramework.MCP.NodeCalls and MCP.NodeCaller on the     *)
(* node, MCP.HostCalls and MCP.HostCaller on the instance, and what they   *)
(* use of MCP and MCP.Table.                                               *)
(*                                                                         *)
(* What it abstracts. That orders and facts come once and in turn, and may *)
(* come late, is Link.tla's. A cut is a step that does not come yet, and   *)
(* one more reason for the bound. A power loss is a restart of the node    *)
(* here: each row is synced, and the connection is gone either way. How a  *)
(* commit is fetched is HostGit.tla's: here it comes, or it does not. How a *)
(* message reaches the agent is HostMail.tla's. How an early answer waits  *)
(* for its claim is Later.tla's. The look at the fence and the call log's  *)
(* row are one step here. In the code a give-up can come between the two,  *)
(* and then it came as the call began. So can a removal. An answer that the *)
(* node had stored may still reach its agent after a removal; here it does *)
(* not. What a host that comes back tells is HostSeat.tla's. A repeat of a *)
(* call by the agent itself, under a new id, is a new call, as today       *)
(* (LateCall.tla).                                                         *)
(*                                                                         *)
(* Fairness: every step of the framework, and a command that asks again.   *)
(* None for a restart, a client that goes, a give-up, a lost store, a      *)
(* person's pass or removal, the age or the fetch, nor for the bound of the *)
(* agent's wait. The bound of the wait for a commit does come.             *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostCall_<value>.cfg that TLC must fail.                        *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Tool,            \* "plain", "early" (it answers at once), or "command" (it asks again)
    MaxNodeRestarts,
    MaxRestarts,     \* restarts of the instance
    MaxGone,         \* times the client's connection ends with the node up
    MaxWipes,        \* times the node's store is lost
    MaxAges,         \* times the node drops a kept answer for its age
    MayPass,         \* TRUE: a person may pass over the call's fact
    MayGiveUp,
    MayRemove,       \* TRUE: a person may remove the host
    Moment,          \* TRUE: a call of the moment, which must not act late
    Commit,          \* TRUE: a call about the commit that the caller's branch is at
    Break            \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "StaleActs",      \* a call under an older fence acts
    "ActsAgain",      \* a worker that finds the call log's row acts again
    "CutIsSilent",    \* and one that finds it cut writes no answer
    "LaterFirst",     \* the agent is told "later" before the row says so
    "StaysOpen",      \* a node that starts again leaves the call open
    "RefusedDropped", \* an answer that found no open call is not sent as a message
    "UnknownDropped", \* nor one that may not have been read
    "NoKey",          \* the message has no key
    "EarlyMailed",    \* an early answer that was refused is sent as the message
    "AskIsNew",       \* a command that asks again makes another call
    "ToldFirst",      \* a command is told its answer before the row has it
    "OpenAged",       \* the age drops a call that has no outcome yet
    "CommandMailed",  \* the instance takes a command's call for any other
    "OpenIsUnmade",   \* a command whose node goes while it waits hears that nothing was made
    "LateActs",       \* the age is read as the fact is applied, and not again before the act
    "RowsStay",       \* a removal leaves the call's row as it is
    "OldHead",        \* a call acts though its commit is not here
    "IdPerStore"      \* the instance takes an id that it knows as new, after a lost store
}

ASSUME /\ Tool \in {"plain", "early", "command"} /\ Break \in Breaks
       /\ {MaxNodeRestarts, MaxRestarts, MaxGone, MaxWipes, MaxAges} \subseteq Nat
       /\ {MayPass, MayGiveUp, MayRemove, Moment, Commit} \subseteq BOOLEAN

VARIABLES
    client,  \* "none", "waits", "broken", "later" (told so), "got", "denied" (no such id)
             \* or "unmade" (told that nothing was made)
    \* The node.
    row,     \* "none", "open", "later", "writing" or "answered"
    kept,    \* a command's answer, kept in the row
    fact,    \* the call's fact: "none", "sent", "applied" or "lost" with the store
    ord,     \* the answer's order: "none", "sent", "done", "refused", "unknown" or "closed"
    \* The instance.
    owed,    \* its row: "none", "owed", "answered", "mail" (a message is owed) or "told"
    val,     \* what the answer says: "none", "real", "early", "unknown", or why it was refused:
             \* "stale", "old" or "nothere"
    log,     \* the call log's row: "none", "called", "later", "answered" or "cut"
    work,    \* the worker, in memory: "none", "before", "acted" or "said"
    mail,    \* the messages stored under the call's key
    mailed,  \* what the first of them says
    given,   \* the agent was given up: the call's fence is an older one
    old,     \* the call is older than one of the moment may be
    here,    \* the call's commit was fetched
    out,     \* the host was removed
    \* Ghosts and bounds.
    acts, stale, late, nodes, restarts, gones, wipes, ages, passed

node == <<row, kept>>
inst == <<owed, val, log, work, mail, mailed>>
ghosts == <<acts, stale, late>>
world == <<given, old, here, out>>
bounds == <<nodes, restarts, gones, wipes, ages, passed>>
vars == <<client, node, fact, ord, inst, world, ghosts, bounds>>

Init ==
    /\ client = "none" /\ row = "none" /\ kept = "none" /\ fact = "none" /\ ord = "none"
    /\ owed = "none" /\ val = "none" /\ log = "none" /\ work = "none" /\ mail = 0
    /\ mailed = "none" /\ given = FALSE /\ old = FALSE /\ here = FALSE
    /\ out = FALSE
    /\ acts = 0 /\ stale = FALSE /\ late = FALSE
    /\ nodes = 0 /\ restarts = 0 /\ gones = 0 /\ wipes = 0 /\ ages = 0
    /\ passed = FALSE

-----------------------------------------------------------------------------
\* The agent and the node.

\* Rule 1.
Call ==
    /\ client = "none" /\ client' = "waits" /\ row' = "open" /\ fact' = "sent"
    /\ UNCHANGED <<kept, ord, inst, world, ghosts, bounds>>

\* The bound, or a link that is not heard: the row first, then the word to the agent.
Bound ==
    /\ Tool # "command" /\ row = "open" /\ client = "waits"
    /\ IF Break = "LaterFirst" THEN client' = "later" /\ UNCHANGED row
       ELSE row' = "later" /\ UNCHANGED client
    /\ UNCHANGED <<kept, fact, ord, inst, world, ghosts, bounds>>

SayLater ==
    /\ row = "later" /\ client = "waits" /\ client' = "later"
    /\ UNCHANGED <<node, fact, ord, inst, world, ghosts, bounds>>

\* The client gives up, or its turn is interrupted. A command's answer may be lost with its shell.
Gone ==
    /\ client = "waits" \/ (Tool = "command" /\ client = "got")
    /\ gones < MaxGone /\ client' = "broken" /\ gones' = gones + 1
    /\ UNCHANGED <<node, fact, ord, inst, world, ghosts, nodes, restarts, wipes, ages, passed>>

\* A command asks again under its id. A node that lost its store takes it as the first time.
AskAgain ==
    /\ Tool = "command" /\ client = "broken" /\ client' = "waits"
    /\ IF Break = "AskIsNew"
         THEN /\ row' = "open" /\ kept' = "none" /\ fact' = "sent" /\ ord' = "none"
              /\ owed' = "none" /\ val' = "none" /\ log' = "none" /\ work' = "none"
         ELSE /\ IF row = "none" THEN row' = "open" /\ fact' = "sent" ELSE UNCHANGED <<row, fact>>
              /\ UNCHANGED <<kept, ord, owed, val, log, work>>
    /\ UNCHANGED <<mail, mailed, world, ghosts, bounds>>

\* It asks with the id alone, so an id that the node does not know can make no call.
TakeUp ==
    /\ Tool = "command" /\ client = "broken"
    /\ client' = IF row = "none" THEN "denied" ELSE "waits"
    /\ UNCHANGED <<node, fact, ord, inst, world, ghosts, bounds>>

\* The kept answer is too old. Nobody waits for one that is there.
Drop ==
    /\ Tool = "command" /\ ages < MaxAges /\ ages' = ages + 1
    /\ (kept # "none" /\ client # "waits") \/ (Break = "OpenAged" /\ row = "open")
    /\ row' = "none" /\ kept' = "none"
    /\ UNCHANGED <<client, fact, ord, inst, world, ghosts, nodes, restarts, gones, wipes, passed>>

ReadKept ==
    /\ Tool = "command" /\ client = "waits" /\ kept # "none" /\ client' = "got"
    /\ UNCHANGED <<node, fact, ord, inst, world, ghosts, bounds>>

\* The answer's order comes. Whether the client waits is read just before the write.
TakeAnswer ==
    /\ ord = "sent"
    /\ CASE Break = "ToldFirst" /\ Tool = "command" /\ client = "waits" ->
              client' = "got" /\ UNCHANGED <<row, kept, ord>>
         [] Tool = "command" /\ row # "none" ->
              /\ row' = "answered" /\ kept' = val /\ ord' = "done" /\ UNCHANGED client
         [] row = "open" /\ (client = "waits" \/ Break \in {"LaterFirst", "StaysOpen"}) ->
              /\ row' = "writing" /\ UNCHANGED <<client, kept, ord>>
         \* A store that was lost keeps no row for a call it does not know: the command asks again.
         [] OTHER ->
              /\ row' = (IF row = "none" THEN "none" ELSE "answered") /\ ord' = "refused"
              /\ UNCHANGED <<client, kept>>
    /\ UNCHANGED <<fact, inst, world, ghosts, bounds>>

\* The write returns once the socket took it. A client that is gone meanwhile fails the write.
Write ==
    /\ row = "writing" /\ client = "waits" /\ client' = "got"
    /\ UNCHANGED <<node, fact, ord, inst, world, ghosts, bounds>>

Wrote ==
    /\ row = "writing" /\ client # "waits" /\ row' = "answered"
    /\ ord' = IF client = "got" \/ Break \in {"LaterFirst", "StaysOpen"} THEN "done" ELSE "unknown"
    /\ UNCHANGED <<client, kept, fact, inst, world, ghosts, bounds>>

NodeRestart ==
    /\ nodes < MaxNodeRestarts /\ row # "none" /\ nodes' = nodes + 1
    /\ client' = CASE client # "waits" -> client
                   [] Break = "OpenIsUnmade" -> "unmade"
                   [] OTHER -> "broken"
    /\ row' = CASE row = "open" /\ Tool # "command" /\ Break # "StaysOpen" -> "later"
                [] row = "writing" -> "answered"
                [] OTHER -> row
    /\ ord' = IF row = "writing" THEN "unknown" ELSE ord
    /\ UNCHANGED <<kept, fact, inst, world, ghosts, restarts, gones, wipes, ages, passed>>

\* The store is lost. An order that had no applied outcome is unknown (Link.tla, rule 8).
Wipe ==
    /\ wipes < MaxWipes /\ row # "none" /\ wipes' = wipes + 1
    /\ client' = IF client = "waits" THEN "broken" ELSE client
    /\ row' = "none" /\ kept' = "none"
    /\ fact' = IF fact = "sent" THEN "lost" ELSE fact
    /\ ord' = IF ord \in {"none", "closed"} THEN ord ELSE "unknown"
    /\ UNCHANGED <<inst, world, ghosts, nodes, restarts, gones, ages, passed>>

-----------------------------------------------------------------------------
\* The instance.

\* Rule 2. An id that is known makes no second call. It has its answer once more, if there is one.
Apply ==
    /\ ~out /\ fact = "sent" /\ ord \in {"none", "closed"} /\ fact' = "applied"
    /\ CASE owed = "none" \/ Break = "IdPerStore" ->
              IF (given /\ Break # "StaleActs") \/ (Moment /\ old)
                THEN /\ owed' = "answered" /\ ord' = "sent" /\ UNCHANGED <<log, work>>
                     /\ val' = IF given /\ Break # "StaleActs" THEN "stale" ELSE "old"
                ELSE owed' = "owed" /\ log' = "none" /\ work' = "none" /\ UNCHANGED <<val, ord>>
         [] owed = "owed" -> UNCHANGED <<owed, val, ord, log, work>>
         [] OTHER -> ord' = "sent" /\ UNCHANGED <<owed, val, log, work>>
    /\ UNCHANGED <<client, node, mail, mailed, world, ghosts, bounds>>

\* A person passes over the call's fact (Link.tla, rule 11). Nothing acts.
Pass ==
    /\ MayPass /\ ~out /\ ~passed /\ fact = "sent" /\ owed = "none"
    /\ passed' = TRUE /\ fact' = "applied"
    /\ owed' = "answered" /\ val' = "unknown" /\ ord' = "sent"
    /\ UNCHANGED <<client, node, log, work, mail, mailed, world, ghosts, nodes, restarts, gones,
                   wipes, ages>>

\* What the worker answers to a call that the log knows.
Said ==
    CASE log = "answered" -> "real"
      [] log = "later" -> "early"
      [] OTHER -> "unknown"

Refused(why) ==
    owed' = "answered" /\ val' = why /\ ord' = "sent" /\ UNCHANGED <<log, work, stale, late>>

\* Rules 3, 9 and 10.
Begin ==
    /\ owed = "owed" /\ work = "none"
    /\ log = "none" => (given \/ (Moment /\ old) \/ ~Commit \/ here \/ Break = "OldHead")
    /\ CASE given /\ log = "none" /\ Break # "StaleActs" ->
              Refused("stale")
         [] Moment /\ old /\ log = "none" /\ Break # "LateActs" -> Refused("old")
         [] log = "none" \/ Break = "ActsAgain" ->
              /\ log' = "called" /\ work' = "before" /\ stale' = (stale \/ given)
              /\ late' = (late \/ (Moment /\ old) \/ (Commit /\ ~here))
              /\ UNCHANGED <<owed, val, ord>>
         [] log = "cut" /\ Break = "CutIsSilent" ->
              /\ owed' = "told" /\ UNCHANGED <<val, ord, log, work, stale, late>>
         [] OTHER ->
              /\ owed' = "answered" /\ val' = Said /\ ord' = "sent"
              /\ UNCHANGED <<log, work, stale, late>>
    /\ UNCHANGED <<client, node, fact, mail, mailed, world, acts, bounds>>

\* Rule 10: the commit did not come within the bound. Nothing acted.
NotHere ==
    /\ Commit /\ ~here /\ owed = "owed" /\ work = "none" /\ log = "none" /\ Refused("nothere")
    /\ UNCHANGED <<client, node, fact, mail, mailed, world, acts, bounds>>

Act ==
    /\ work = "before" /\ work' = "acted" /\ acts' = acts + 1
    /\ log' = IF Tool = "early" THEN "later" ELSE log
    /\ UNCHANGED <<client, node, fact, ord, owed, val, mail, mailed, world, stale, late, bounds>>

\* A message under the call's key: a second one is not stored.
Store(what) ==
    /\ mail' = IF mail = 0 \/ Break = "NoKey" THEN mail + 1 ELSE mail
    /\ mailed' = IF mail = 0 THEN what ELSE mailed

\* The outcome of a plain call goes to the log, that of an early one to the mail and then the log.
Log ==
    /\ work = "acted" /\ Tool # "early" /\ log' = "answered" /\ work' = "said"
    /\ UNCHANGED <<client, node, fact, ord, owed, val, mail, mailed, world, ghosts, bounds>>

EarlyTold ==
    /\ work = "acted" /\ Tool = "early" /\ log = "later"
    /\ Store("real") /\ log' = "answered"
    /\ UNCHANGED <<client, node, fact, ord, owed, val, work, world, ghosts, bounds>>

\* Rule 4.
Reply ==
    /\ owed = "owed" /\ (work = "said" \/ (Tool = "early" /\ work = "acted"))
    /\ owed' = "answered" /\ val' = (IF Tool = "early" THEN "early" ELSE "real") /\ ord' = "sent"
    /\ UNCHANGED <<client, node, fact, log, work, mail, mailed, world, ghosts, bounds>>

\* The worker of an early call that is over leaves; a plain one leaves with its reply.
Leave ==
    /\ owed # "owed" /\ work # "none" /\ (Tool = "early" => log = "answered") /\ work' = "none"
    /\ UNCHANGED <<client, node, fact, ord, owed, val, log, mail, mailed, world, ghosts, bounds>>

\* Rules 6 to 8, in the commit that applies the order's outcome.
Hear ==
    /\ ord \in {"done", "refused", "unknown"} /\ ord' = "closed"
    /\ LET drops == \/ ord = "done" \/ (Tool = "command" /\ Break # "CommandMailed")
                    \/ (val = "early" /\ Break # "EarlyMailed")
                    \/ (ord = "refused" /\ Break = "RefusedDropped")
                    \/ (ord = "unknown" /\ Break = "UnknownDropped")
       IN owed' = IF owed = "answered" THEN (IF drops THEN "told" ELSE "mail") ELSE owed
    /\ UNCHANGED <<client, node, fact, val, log, work, mail, mailed, world, ghosts, bounds>>

\* The message, then the row. A restart between the two stores it again under the same key.
Mail ==
    /\ owed = "mail" /\ (mail = 0 \/ Break = "NoKey" \/ Tool = "early") /\ mail < 2
    /\ Store(val)
    /\ UNCHANGED <<client, node, fact, ord, owed, val, log, work, world, ghosts, bounds>>

MailTold ==
    /\ owed = "mail" /\ mail > 0 /\ owed' = "told"
    /\ UNCHANGED <<client, node, fact, ord, val, log, work, mail, mailed, world, ghosts, bounds>>

\* MCP's start marks a call cut, and tells one that is `later` unknown, as today.
Restart ==
    /\ restarts < MaxRestarts /\ owed # "none" /\ restarts' = restarts + 1 /\ work' = "none"
    /\ log' = CASE log = "called" -> "cut" [] log = "later" -> "answered" [] OTHER -> log
    /\ IF log = "later" THEN Store("unknown") ELSE UNCHANGED <<mail, mailed>>
    /\ UNCHANGED <<client, node, fact, ord, owed, val, world, ghosts, nodes, gones, wipes, ages,
                   passed>>

GiveUp ==
    /\ MayGiveUp /\ ~given /\ fact # "none" /\ given' = TRUE
    /\ UNCHANGED <<client, node, fact, ord, inst, old, here, out, ghosts, bounds>>

Age ==
    /\ Moment /\ ~old /\ client # "none" /\ old' = TRUE
    /\ UNCHANGED <<client, node, fact, ord, inst, given, here, out, ghosts, bounds>>

Fetch ==
    /\ Commit /\ ~here /\ owed = "owed" /\ here' = TRUE
    /\ UNCHANGED <<client, node, fact, ord, inst, given, old, out, ghosts, bounds>>

\* Rule 11. A call that had no outcome is unknown, should its id be told again.
Remove ==
    /\ MayRemove /\ ~out /\ fact # "none" /\ out' = TRUE
    /\ ord' = IF ord = "none" THEN "none" ELSE "closed"
    /\ IF owed = "none" \/ Break = "RowsStay" THEN UNCHANGED <<owed, val>>
       ELSE /\ owed' = "told"
            /\ val' = IF owed = "owed" THEN "unknown" ELSE val
    /\ UNCHANGED <<client, node, fact, log, work, mail, mailed, given, old, here, ghosts, bounds>>

-----------------------------------------------------------------------------

Framework ==
    \/ SayLater \/ ReadKept \/ TakeAnswer \/ Write \/ Wrote \/ Apply \/ Begin \/ NotHere \/ Act
    \/ Log \/ EarlyTold \/ Reply \/ Leave \/ Hear \/ Mail \/ MailTold \/ AskAgain \/ TakeUp

Next ==
    \/ Call \/ Framework
    \/ Bound \/ Gone \/ NodeRestart \/ Wipe \/ Drop \/ Pass \/ Restart \/ GiveUp \/ Age \/ Fetch
    \/ Remove

Spec == Init /\ [][Next]_vars /\ WF_vars(Framework)

Refusals == {"stale", "old", "nothere"}

TypeOK ==
    /\ {given, old, here, out} \subseteq BOOLEAN
    /\ client \in {"none", "waits", "broken", "later", "got", "denied", "unmade"}
    /\ row \in {"none", "open", "later", "writing", "answered"}
    /\ {kept, val, mailed} \subseteq {"none", "real", "early", "unknown"} \cup Refusals
    /\ fact \in {"none", "sent", "applied", "lost"}
    /\ ord \in {"none", "sent", "done", "refused", "unknown", "closed"}
    /\ owed \in {"none", "owed", "answered", "mail", "told"}
    /\ log \in {"none", "called", "later", "answered", "cut"}
    /\ work \in {"none", "before", "acted", "said"}
    /\ mail \in 0..2 /\ acts \in 0..3

\* A call is carried out at most once.
OnceActed == acts <= 1

\* None is carried out for an agent that was given up before it began.
NoStaleAct == ~stale

\* None of the moment acts once it is too old, and none about a commit that is not here.
NoLateAct == ~late

\* What is said is true: a real outcome is of an act, and a refusal is of none.
SaidIsTrue ==
    /\ val \in {"real", "early"} => acts > 0
    /\ val \in Refusals => acts = 0
    /\ mailed = "real" => acts > 0

\* One message at most.
OneMessage == mail <= 1

\* An agent that was told "later" has a row that says so.
LaterIsStored == client = "later" => row \in {"later", "answered", "none"}

\* Of a host that was removed nothing is made and no message is owed.
RemovedOwesNothing == out => owed \in {"none", "told"}

\* The message carries an outcome, never an early answer.
OutcomeMailed == mailed # "early"

\* What a command was told is in its row, for the next one that asks, until the row goes.
ToldIsKept == Tool = "command" /\ client = "got" => kept # "none" \/ row = "none"

\* A call that crossed is never said to be unmade.
UnmadeIsTrue == client = "unmade" => fact = "none"

\* A command's outcome is never a message.
CommandNotMailed == Tool = "command" => mail = 0

\* The outcome is heard: by the connection, or as a message. A command reads it in the end. Only a
\* call whose fact went with the node's store has none, and it never acted.
\* After a removal nobody is told. Nor is one that asks with the id alone for a row that is gone.
Heard ==
    \/ client = "got" /\ Tool # "early"
    \/ mail > 0
    \/ client = "got" /\ val \in Refusals \cup {"unknown"}
    \/ client = "denied"
    \/ fact = "lost" /\ acts = 0
    \/ out
AllHeard == (client = "waits") ~> Heard

=============================================================================
