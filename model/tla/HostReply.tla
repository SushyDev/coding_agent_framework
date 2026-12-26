----------------------------- MODULE HostReply -----------------------------
(***************************************************************************)
(* The answer to a message that went in to an agent on another host        *)
(* (F-931). HostMail.tla brings the message there. The rules:              *)
(*                                                                         *)
(* 1. A turn's fact answers each message that it names. The link stores    *)
(*    the turn. Mailbox reads the turns in the order they came, stores a   *)
(*    reply under the message's key, and then moves its cursor.            *)
(* 2. It does so whatever the message's row says by then.                  *)
(* 3. A turn that names a message says that it went in. The link gives it  *)
(*    the word `late` when it has no word that says so.                    *)
(* 4. The link writes, on each message that went in, that its run is over  *)
(*    (`over`), in the commit of what ended it:                            *)
(*      gone      `exited` for a message that the fact names, else `end`   *)
(*      a lost store, a give-up, a turn or a `gone` passed over: `end`     *)
(*    A message whose word comes later is over at once when its fence was  *)
(*    given up. With the word `late` it is over also when no run is shown. *)
(*    Mailbox can't read this from the agent's row: a message's `done` may *)
(*    come before the fact that shows its run.                             *)
(* 5. A row that is delivered waits for an answer (`owed`) until it has    *)
(*    one, or its sender was told that none came. So the rows that Mailbox *)
(*    looks at are only those that wait.                                   *)
(* 6. Mailbox reads `over` first and the turns after it. A run's turns are *)
(*    told before its `gone`, so a turn that is not there then was not     *)
(*    told.                                                                *)
(* 7. `exited` is certain: the notice takes the reply's key. `end` is not: *)
(*    the notice has a key of its own, and a reply that comes later still  *)
(*    gets to the sender.                                                  *)
(*                                                                         *)
(* Models CodingAgentFramework.Mailbox, Mailbox.Table and Sessions.Hosts.  *)
(*                                                                         *)
(* What it abstracts. How the order is written and what a refusal does are *)
(* HostMail.tla's: here each message has one order, which is at the node.  *)
(* That facts cross once and in turn is Link.tla's. A message that rides   *)
(* with another has the same word, the same `over` and the same turn. The  *)
(* answer to a brief, or to the first message of a start, is Delegates',   *)
(* and is not here.                                                        *)
(*                                                                         *)
(* One commit of the node tells the outcomes first, then the run, the late *)
(* messages, the turns and `gone`. So a message's outcome comes before its *)
(* turn. A node with a new store owes nothing: it may tell a turn again.   *)
(*                                                                         *)
(* Fairness: the steps of the mail and of the link. The node's too, but    *)
(* not in a configuration with Away. None for an exit, a new run, a        *)
(* give-up, a restart, a lost store, a pass, or a text that turns up.      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostReply_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxMsgs,     \* messages to the agent
    MaxRuns,     \* runs of the agent on this host
    MaxCrashes,  \* restarts of the instance
    MaxLosses,   \* times the node loses its store
    MaxPasses,   \* facts that a person passes over
    MayGiveUp,   \* TRUE: the agent may be given up on this host
    MayTurnUp,   \* TRUE: the text of a message whose outcome is unknown may turn up
    Away,        \* TRUE: the host may never answer
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "CursorFirst",   \* the cursor moves before the reply is stored
    "OnlyDelivered", \* a turn answers only a row that reads delivered by then
    "TurnNoWord",    \* a turn says nothing of whether its message went in
    "RowRead",       \* the mail takes the agent's row for the end of the message's run
    "TurnsFirst",    \* the mail reads the turns first, then `over`
    "LateWaits",     \* a late message is not over when no run is shown
    "GivenWaits",    \* a give-up ends no message's run
    "LostWaits",     \* a lost store ends no message's run
    "PassWaits",     \* a turn or a `gone` passed over ends no message's run
    "EndIsFinal"     \* the notice after `end` takes the reply's key
}

ASSUME Break \in Breaks /\ {MayGiveUp, MayTurnUp, Away} \subseteq BOOLEAN

Msgs == 1..MaxMsgs

VARIABLES
    \* Mailbox's rows
    row,      \* "sending", "unknown" or "delivered"
    owed,     \* the rows that wait for an answer
    cursor,   \* the turns it took
    answer,   \* what is stored under the message's key: "none", "reply" or "notice"
    told,     \* the messages whose sender was told that no reply came
    \* Mailbox's memory: one pass
    at,       \* "idle", "turns" (it read `over`), "tell" (it took the turns), or "over"
              \*         (for TurnsFirst)
    seen,     \* `over` as this pass read it
    due,      \* a reply to store after the cursor moved (for CursorFirst)
    \* the link's store
    word,     \* "open", "done", "unknown" or "late"
    over,     \* "no", "exited" or "end"
    turns,    \* the messages of the turns, in the order they came
    still,    \* no run is shown: it was told gone, or what it does is not known
    given,    \* the agent's fence moved
    \* the host
    st,       \* "open", "in" (its turn runs), "result", "exit", or "limbo" (it may turn up)
    said,     \* the messages whose outcome was told
    tturn,    \* the messages whose turn was told
    live, run, shown, tgone,   \* the run lives, its number, whether it was told, and told gone
    lost,     \* the node lost its store, and knows none of these messages
    facts,    \* on their way: <<kind, message, exited>>
    \* ghosts
    islate,   \* the messages that a late fact was told of
    crashes, losses, passes

mail == <<row, owed, cursor, answer, told>>
memory == <<at, seen, due>>
link == <<word, over, turns, still, given>>
node == <<st, said, tturn, live, run, shown, tgone, lost>>
counts == <<crashes, losses, passes>>
vars == <<mail, memory, link, node, facts, islate, counts>>

None == [m \in Msgs |-> "no"]

Init ==
    /\ row = [m \in Msgs |-> "sending"] /\ owed = {} /\ cursor = 0
    /\ answer = [m \in Msgs |-> "none"] /\ told = {}
    /\ at = "idle" /\ seen = None /\ due = 0
    /\ word = [m \in Msgs |-> "open"] /\ over = None /\ turns = <<>>
    /\ still = FALSE /\ given = FALSE
    /\ st = [m \in Msgs |-> "open"] /\ said = {} /\ tturn = {}
    /\ live = TRUE /\ run = 1 /\ shown = TRUE /\ tgone = FALSE /\ lost = FALSE
    /\ facts = <<>> /\ islate = {}
    /\ crashes = 0 /\ losses = 0 /\ passes = 0

Took(m) == \E i \in 1..Len(turns) : turns[i] = m
IsIn(w) == w \in {"done", "late"}

-----------------------------------------------------------------------------
(* The mail *)

\* The row follows the word (HostMail.tla, rules 4 to 6), and waits from then on.
Follows(m) ==
    LET next == IF IsIn(word[m]) THEN "delivered"
                ELSE IF word[m] = "unknown" \/ given THEN "unknown" ELSE row[m]
    IN /\ row[m] # "delivered" /\ next # row[m]
       /\ row' = [row EXCEPT ![m] = next]
       /\ owed' = IF next = "delivered" /\ answer[m] = "none" THEN owed \union {m} ELSE owed
       /\ UNCHANGED <<cursor, answer, told, memory, link, node, facts, islate, counts>>

\* What it takes for the end of the message's run.
Ends == IF Break = "RowRead"
          THEN [m \in Msgs |-> IF over[m] # "no" THEN over[m] ELSE IF still THEN "end" ELSE "no"]
          ELSE over

\* A pass starts: it reads `over` of the rows that wait.
Begins ==
    /\ at = "idle" /\ (owed # {} \/ cursor < Len(turns))
    /\ at' = "turns" /\ seen' = IF Break = "TurnsFirst" THEN None ELSE Ends
    /\ UNCHANGED <<mail, due, link, node, facts, islate, counts>>

NextTurn == turns[cursor + 1]

\* First the reply, then the cursor: two commits, and a restart may fall between them.
Replies ==
    /\ at = "turns" /\ cursor < Len(turns) /\ Break # "CursorFirst"
    /\ answer[NextTurn] = "none" /\ (Break = "OnlyDelivered" => row[NextTurn] = "delivered")
    /\ answer' = [answer EXCEPT ![NextTurn] = "reply"] /\ owed' = owed \ {NextTurn}
    /\ UNCHANGED <<row, cursor, told, memory, link, node, facts, islate, counts>>

Moves ==
    /\ at = "turns" /\ cursor < Len(turns) /\ due = 0
    /\ \/ Break = "CursorFirst" \/ answer[NextTurn] # "none"
       \/ Break = "OnlyDelivered" /\ row[NextTurn] # "delivered"
    /\ cursor' = cursor + 1
    /\ due' = IF Break = "CursorFirst" THEN NextTurn ELSE 0
    /\ UNCHANGED <<row, owed, answer, told, at, seen, link, node, facts, islate, counts>>

RepliesAfter ==
    /\ due # 0 /\ due' = 0
    /\ answer' = IF answer[due] = "none" THEN [answer EXCEPT ![due] = "reply"] ELSE answer
    /\ owed' = owed \ {due}
    /\ UNCHANGED <<row, cursor, told, at, seen, link, node, facts, islate, counts>>

\* It read no turn past its cursor.
TookAll ==
    /\ at = "turns" /\ cursor = Len(turns) /\ due = 0
    /\ at' = IF Break = "TurnsFirst" THEN "over" ELSE "tell"
    /\ UNCHANGED <<mail, seen, due, link, node, facts, islate, counts>>

\* For TurnsFirst alone: a commit of the link may fall between the two reads.
ReadsOver ==
    /\ at = "over" /\ at' = "tell" /\ seen' = Ends
    /\ UNCHANGED <<mail, due, link, node, facts, islate, counts>>

Untold(m) == m \in owed /\ seen[m] # "no"

\* The notice, and then the row, which waits no more. A restart between them stores no second
\* notice, since each has a key.
Tells(m) ==
    /\ at = "tell" /\ Untold(m)
    /\ IF seen[m] = "exited" \/ Break = "EndIsFinal"
         THEN /\ answer' = [answer EXCEPT ![m] = IF @ = "none" THEN "notice" ELSE @]
              /\ told' = told
         ELSE told' = told \union {m} /\ answer' = answer
    /\ owed' \in {owed, owed \ {m}}
    /\ UNCHANGED <<row, cursor, memory, link, node, facts, islate, counts>>

Rests ==
    /\ at = "tell" /\ ~\E m \in Msgs : Untold(m)
    /\ at' = "idle" /\ seen' = None
    /\ UNCHANGED <<mail, due, link, node, facts, islate, counts>>

Crashes ==
    /\ crashes < MaxCrashes /\ crashes' = crashes + 1
    /\ at' = "idle" /\ seen' = None /\ due' = 0
    /\ UNCHANGED <<mail, link, node, facts, islate, losses, passes>>

-----------------------------------------------------------------------------
(* The link: each step is one commit *)

\* Each message that went in and is not over yet is over now.
Over(w, exited) ==
    [m \in Msgs |-> IF over[m] = "no" /\ IsIn(w[m])
                      THEN IF m \in exited THEN "exited" ELSE "end" ELSE over[m]]

\* `late` stays (PassedOver.tla, rule 8).
After(m, w) == [word EXCEPT ![m] = IF @ = "late" /\ w = "unknown" THEN @ ELSE w]

\* The word `w` on message m, and whether its run is over by then.
Words(m, w) ==
    LET ends == IsIn(w) /\ (given \/ (w = "late" /\ still /\ Break # "LateWaits"))
    IN /\ word' = After(m, w)
       /\ over' = IF ends /\ over[m] = "no" THEN [over EXCEPT ![m] = "end"] ELSE over

Fact == Head(facts)

Applies ==
    /\ facts # <<>> /\ facts' = Tail(facts)
    /\ LET k == Fact[1]
           m == Fact[2]
       IN \/ /\ k \in {"done", "unknown", "late"} /\ Words(m, k)
             /\ UNCHANGED <<turns, still>>
          \/ /\ k = "turn" /\ turns' = IF Took(m) THEN turns ELSE Append(turns, m)
             /\ word' = IF IsIn(word[m]) \/ Break = "TurnNoWord" THEN word
                        ELSE [word EXCEPT ![m] = "late"]
             /\ UNCHANGED <<over, still>>
          \/ /\ k = "gone" /\ over' = Over(word, Fact[3]) /\ still' = TRUE
             /\ UNCHANGED <<word, turns>>
          \/ /\ k = "agent" /\ still' = FALSE /\ UNCHANGED <<word, over, turns>>
    /\ UNCHANGED <<mail, memory, given, node, islate, counts>>

\* A person passes over a fact. What the run does is not known until the next one is shown.
Passes ==
    /\ passes < MaxPasses /\ passes' = passes + 1
    /\ facts # <<>> /\ facts' = Tail(facts)
    /\ LET k == Fact[1]
           m == Fact[2]
       IN \/ /\ k \in {"done", "unknown"} /\ Words(m, "unknown") /\ UNCHANGED still
          \/ /\ k = "late" /\ Words(m, "late") /\ UNCHANGED still
          \/ /\ k \in {"turn", "gone"} /\ still' = TRUE /\ UNCHANGED word
             /\ over' = IF Break = "PassWaits" THEN over ELSE Over(word, {})
          \/ k = "agent" /\ still' = TRUE /\ UNCHANGED <<word, over>>
    /\ UNCHANGED <<mail, memory, turns, given, node, islate, crashes, losses>>

GivesUp ==
    /\ MayGiveUp /\ ~given /\ given' = TRUE
    /\ over' = IF Break = "GivenWaits" THEN over ELSE Over(word, {})
    /\ UNCHANGED <<mail, memory, word, turns, still, node, facts, islate, counts>>

-----------------------------------------------------------------------------
(* The host *)

Tell(k, m, exited) == facts' = Append(facts, <<k, m, exited>>)

GoesIn(m) ==
    /\ live /\ st[m] = "open" /\ ~\E o \in Msgs : st[o] = "in"
    /\ st' = [st EXCEPT ![m] = "in"]
    /\ UNCHANGED <<mail, memory, link, said, tturn, live, run, shown, tgone, lost, facts, islate,
                   counts>>

TurnEnds(m) ==
    /\ live /\ st[m] = "in" /\ st' = [st EXCEPT ![m] = "result"]
    /\ UNCHANGED <<mail, memory, link, said, tturn, live, run, shown, tgone, lost, facts, islate,
                   counts>>

Exits ==
    /\ live /\ live' = FALSE /\ tgone' = FALSE
    /\ st' = [m \in Msgs |-> IF st[m] = "in" THEN "exit" ELSE st[m]]
    /\ UNCHANGED <<mail, memory, link, said, tturn, run, shown, lost, facts, islate, counts>>

\* `unknown` for one that may be in: here only one that no run took.
Settles(m) ==
    /\ ~lost /\ m \notin said /\ said' = said \union {m}
    /\ \/ /\ st[m] \in {"in", "result", "exit"} /\ Tell("done", m, {}) /\ st' = st
       \/ /\ st[m] = "open" /\ MayTurnUp /\ Tell("unknown", m, {})
          /\ st' = [st EXCEPT ![m] = "limbo"]
    /\ UNCHANGED <<mail, memory, link, tturn, live, run, shown, tgone, lost, islate, counts>>

\* The text of an unknown message was read after all: now, or in a run that is over.
TurnsUp(m) ==
    /\ st[m] = "limbo" /\ ~\E o \in Msgs : st[o] = "in"
    /\ live => shown
    /\ st' = [st EXCEPT ![m] = IF live THEN "in" ELSE "exit"]
    /\ IF lost THEN UNCHANGED <<facts, islate>>
               ELSE Tell("late", m, {}) /\ islate' = islate \union {m}
    /\ UNCHANGED <<mail, memory, link, said, tturn, live, run, shown, tgone, lost, counts>>

ShowsRun ==
    /\ ~lost /\ ~shown /\ shown' = TRUE /\ Tell("agent", 1, {})
    /\ UNCHANGED <<mail, memory, link, st, said, tturn, live, run, tgone, lost, islate, counts>>

\* A node with a new store may tell a turn again, or for the first time.
TellsTurn(m) ==
    /\ st[m] = "result" /\ m \notin tturn /\ shown /\ (m \in said \/ lost)
    /\ tturn' = tturn \union {m}
    /\ Tell("turn", m, {})
    /\ UNCHANGED <<mail, memory, link, st, said, live, run, shown, tgone, lost, islate, counts>>

Exited == {m \in Msgs : st[m] = "exit"}

TellsGone ==
    /\ ~lost /\ ~live /\ ~tgone /\ shown /\ tgone' = TRUE
    /\ \A m \in Msgs : (st[m] # "open" => m \in said) /\ (st[m] = "result" => m \in tturn)
    /\ Tell("gone", 1, Exited)
    /\ UNCHANGED <<mail, memory, link, st, said, tturn, live, run, shown, lost, islate, counts>>

\* A run is told gone before the next one starts.
Starts ==
    /\ ~lost /\ ~live /\ tgone /\ run < MaxRuns
    /\ live' = TRUE /\ run' = run + 1 /\ shown' = FALSE /\ tgone' = FALSE
    /\ UNCHANGED <<mail, memory, link, st, said, tturn, lost, facts, islate, counts>>

\* The node's store and what was on its way are gone. The link's `lost:` is one commit.
LosesStore ==
    /\ losses < MaxLosses /\ losses' = losses + 1
    /\ lost' = TRUE /\ facts' = <<>> /\ shown' = TRUE /\ still' = TRUE
    /\ word' = [m \in Msgs |-> IF word[m] = "open" THEN "unknown" ELSE word[m]]
    /\ over' = IF Break = "LostWaits" THEN over ELSE Over(word, {})
    /\ st' = [m \in Msgs |-> IF st[m] = "open" THEN "limbo" ELSE st[m]]
    /\ tturn' = {}
    /\ UNCHANGED <<mail, memory, turns, given, said, live, run, tgone, islate, crashes, passes>>

-----------------------------------------------------------------------------

Node(m) == GoesIn(m) \/ TurnEnds(m) \/ Settles(m) \/ TellsTurn(m)

Next ==
    \/ Begins \/ Replies \/ Moves \/ RepliesAfter \/ TookAll \/ ReadsOver \/ Rests \/ Crashes
    \/ Applies \/ Passes \/ GivesUp
    \/ Exits \/ ShowsRun \/ TellsGone \/ Starts \/ LosesStore
    \/ \E m \in Msgs : Follows(m) \/ Tells(m) \/ Node(m) \/ TurnsUp(m)

\* A notice whose row did not follow is told again, and the row follows in the end.
TellsDone(m) == Tells(m) /\ m \notin owed'

Fairness ==
    /\ WF_vars(Begins) /\ WF_vars(Replies) /\ WF_vars(Moves) /\ WF_vars(RepliesAfter)
    /\ WF_vars(TookAll) /\ WF_vars(ReadsOver) /\ WF_vars(Rests) /\ WF_vars(Applies)
    /\ \A m \in Msgs : WF_vars(Follows(m)) /\ WF_vars(TellsDone(m))
    /\ ~Away => /\ WF_vars(ShowsRun) /\ WF_vars(TellsGone)
                /\ \A m \in Msgs : /\ WF_vars(TurnEnds(m)) /\ WF_vars(Settles(m))
                                   /\ WF_vars(~lost /\ TellsTurn(m))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ row \in [Msgs -> {"sending", "unknown", "delivered"}] /\ owed \subseteq Msgs
    /\ cursor \in 0..Len(turns) /\ answer \in [Msgs -> {"none", "reply", "notice"}]
    /\ told \subseteq Msgs /\ at \in {"idle", "turns", "over", "tell"} /\ due \in 0..MaxMsgs
    /\ seen \in [Msgs -> {"no", "exited", "end"}] /\ over \in [Msgs -> {"no", "exited", "end"}]
    /\ word \in [Msgs -> {"open", "done", "unknown", "late"}] /\ Len(turns) <= MaxMsgs
    /\ {still, given, live, shown, tgone, lost} \subseteq BOOLEAN
    /\ st \in [Msgs -> {"open", "in", "result", "exit", "limbo"}]
    /\ {said, tturn, islate} \subseteq SUBSET Msgs /\ run \in 1..MaxRuns
    /\ crashes \in 0..MaxCrashes /\ losses \in 0..MaxLosses /\ passes \in 0..MaxPasses

\* A reply is of a turn that ended, and a certain notice of a message that has no result.
AnswerIsTrue ==
    \A m \in Msgs : /\ answer[m] = "reply" => st[m] = "result"
                    /\ answer[m] = "notice" => st[m] = "exit"

\* Only a row that is delivered and has no answer waits.
OwedWaits == \A m \in owed : row[m] = "delivered" /\ answer[m] # "reply"

\* Nobody is told that no reply came when nothing went wrong on the way.
NoFalseAlarm ==
    \A m \in told : given \/ losses > 0 \/ passes > 0 \/ m \in islate

\* Nobody is told so of a message whose turn is there and was there when the run ended.
NoneIsNone == [][\A m \in told' \ told : ~Took(m) \/ given \/ losses > 0 \/ passes > 0]_vars

\* The report of a turn that crossed gets to the sender.
ReplyArrives == \A m \in Msgs : Took(m) ~> answer[m] = "reply"

\* ... and its message reads as delivered.
TurnIsRead == \A m \in Msgs : Took(m) ~> row[m] = "delivered"

\* The sender of a message that went in hears something, unless its host never answers and nobody
\* gives the agent up. So no row waits for ever.
SenderHears ==
    \A m \in Msgs : (row[m] = "delivered" /\ (~Away \/ given))
                        ~> (answer[m] # "none" \/ m \in told)
OwedEnds == \A m \in Msgs : (m \in owed /\ (~Away \/ given)) ~> m \notin owed

=============================================================================
