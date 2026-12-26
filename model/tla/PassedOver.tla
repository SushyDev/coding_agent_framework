----------------------------- MODULE PassedOver -----------------------------
(***************************************************************************)
(* A message that did not go in, and the session that goes on without it,  *)
(* on another host (F-891, unit 4). A resume keeps a session's messages.   *)
(* On the workstation Mailbox sends an undelivered one again, and Stream   *)
(* lets no other message in before it. A node never sends one again, so    *)
(* there the old message is passed over. The rules:                        *)
(*                                                                         *)
(* 1. Stream passes over a message only at the node's word. The node gives *)
(*    it once the message's outcome is stored: not because time passed,    *)
(*    and not because a resume came.                                       *)
(* 2. A word is owed while Stream's row says undelivered and the message's *)
(*    order has its outcome. Both are stored, so a node that starts again  *)
(*    reads which words it owes. Stream answers a word given twice as it   *)
(*    did the first. No start and no message of the agent goes on while a  *)
(*    word is owed.                                                        *)
(* 3. A message passed over is not delivered, and Stream does not send it  *)
(*    again. The instance may, by a new order.                             *)
(* 4. The node stores which messages had another outcome than `done`, in   *)
(*    the commit of that outcome. If one of them reads as delivered later, *)
(*    the node tells it once, as a late fact.                              *)
(* 5. The instance gives a message back to the mail by itself only when it *)
(*    was refused. After `unknown` only a person sends it again.           *)
(* 6. At a late fact the instance takes the message out of the mail, as    *)
(*    delivered. If another agent has it by then, it can't be taken back:  *)
(*    the sender is told that it went in twice.                            *)
(* 7. The link and the mail are two writers. The link stores the last word *)
(*    on each message, in the commit that applies the fact. The mail reads *)
(*    it in a step of its own. An order for the message clears the word in *)
(*    its own commit, and the mail hands no message on whose word is late. *)
(* 8. `late` stays. An order still open may end as refused or unknown      *)
(*    after it, when the node lost its store: that takes no text out again. *)
(*                                                                         *)
(* Models CodingAgentFramework.Stream and Stream.Fold (the state of a      *)
(* message), Sessions.Orders and Sessions.Node (the outcome and the word)  *)
(* and Sessions.Facts (the late fact), and Sessions.Hosts (the word, on    *)
(* the instance's side). That Mailbox reads the word does not exist yet.   *)
(*                                                                         *)
(* What it abstracts. One session on the node, and one other agent that    *)
(* takes a message at once. How a line is spooled, claimed and judged is   *)
(* StreamLink.tla's: here a line that was claimed, with no evidence when   *)
(* its process ends, is `unknown`, and any other is `refused`. That orders *)
(* and facts cross once and in turn is Link.tla's. The order of two        *)
(* messages is Link.tla's too. The first message of a run, which its start *)
(* carries, is a message like any other here. Its order may be `unknown`   *)
(* while the process lives, at the start's deadline (SettlesEarly).        *)
(*                                                                         *)
(* A text turns up late in two ways. The process of a start that is        *)
(* `unknown` takes it after all. Or a later run brings up a line that was  *)
(* claimed and left no evidence (TurnsUp): that is not known to happen,    *)
(* and a step here lets it. The session's transcript has the text then, so *)
(* Claude Code drops a line of the same uuid (Stream.tla, DropMsg).        *)
(*                                                                         *)
(* Fairness: the steps of the node, of Stream and of the instance. None    *)
(* for an exit, a resume, a restart, a deadline, a person, or a text that  *)
(* turns up.                                                               *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_PassedOver_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxMsgs,     \* messages, 1..MaxMsgs
    MaxHands,    \* orders for one message to this session
    MaxResumes,  \* resumes of the session
    MaxRestarts, \* restarts of the node
    MaxLosses,   \* times the node loses its store
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "NoWord",           \* the node gives no word, and an old message stays in the way
    "WordFirst",        \* the word is given before the outcome is stored
    "WordLost",         \* that a word is owed is in memory only, and a restart loses it
    "StartFirst",       \* a start does not wait for the word that is owed
    "PassedIsDone",     \* a message passed over reads as delivered
    "LateSilent",       \* a text that turned up late is told to nobody
    "LateLost",         \* which messages may turn up is in memory only, and a restart loses it
    "LateStaysInMail",  \* at a late fact the message stays in the mail
    "TwiceSilent",      \* a late fact on a message that another agent has is dropped
    "UnknownIsBack",    \* the instance gives a message back to the mail after `unknown`
    "WordKept",         \* an order leaves the word of the order before it
    "LateReplaced",     \* a later outcome takes the place of `late`
    "HandsUnread",      \* the mail hands a message on without a look at its word
    "LogOnly"           \* at an exit Stream does not look in the transcript
}

ASSUME Break \in Breaks
ASSUME \A c \in {MaxMsgs, MaxHands, MaxResumes, MaxRestarts, MaxLosses} : c \in Nat

Msgs == 1..MaxMsgs

VARIABLES
    \* the instance's tables
    mail,      \* m -> "due" (in the mail), "sent" (an order), "other" (another agent has it),
               \*      "done", or "unknown" (the sender is told so)
    hands,     \* m -> the orders written for it
    word,      \* the link's table: m -> the last word on it: "none", its order's outcome, or "late"
    lateKnown, \* ghost: the messages whose late fact is applied
    twiceTold, \* the messages whose sender knows that they went in twice
    \* the link: the facts on their way, oldest first
    facts,
    \* the node
    up, restarts,
    losses,    \* the stores it lost
    ord,       \* table: m -> its order: "none", "stored", "begun", "handed", "settled"
    unsure,    \* table: the messages settled as other than `done`, and not told as late
    mem,       \* memory: the messages settled in this run of the node (for WordLost)
    \* Stream's table: m -> "none", "writing", "undelivered", "delivered", "passed"
    fold,
    \* the session
    alive, resumes,
    line,      \* m -> its line: "none", "spooled", "claimed"
    limbo,     \* the messages whose claimed line left no evidence: their text may turn up
    heard,     \* the messages the transcript holds
    \* ghosts
    turns,     \* m -> how often this session took it
    others,    \* m -> how often another agent took it
    judged,    \* the messages that had an outcome other than `done`
    byPerson,  \* the messages that a person sent again
    blocked    \* the messages refused because an old one was in the way

instance == <<mail, hands, word, lateKnown, twiceTold>>
node == <<up, restarts, ord, unsure, mem>>
session == <<alive, resumes, line, limbo, heard>>
ghosts == <<turns, others, judged, byPerson, blocked>>
vars == <<instance, facts, node, losses, fold, session, ghosts>>

Init ==
    /\ mail = [m \in Msgs |-> "due"] /\ hands = [m \in Msgs |-> 0]
    /\ word = [m \in Msgs |-> "none"]
    /\ lateKnown = {} /\ twiceTold = {} /\ facts = <<>>
    /\ up = TRUE /\ restarts = 0 /\ losses = 0
    /\ ord = [m \in Msgs |-> "none"] /\ unsure = {} /\ mem = {}
    /\ fold = [m \in Msgs |-> "none"]
    /\ alive = TRUE /\ resumes = 0 /\ line = [m \in Msgs |-> "none"] /\ limbo = {} /\ heard = {}
    /\ turns = [m \in Msgs |-> 0] /\ others = [m \in Msgs |-> 0]
    /\ judged = {} /\ byPerson = {} /\ blocked = {}

-----------------------------------------------------------------------------
(* The instance *)

\* The mail's look at the word, in the step that hands the message on.
MayGo(m) == word[m] \notin {"late", "done"} \/ Break = "HandsUnread"

\* An order for this session. One message has one order at a time.
Sends(m) ==
    /\ mail[m] = "due" /\ hands[m] < MaxHands /\ ord[m] \in {"none", "settled"} /\ MayGo(m)
    /\ mail' = [mail EXCEPT ![m] = "sent"] /\ hands' = [hands EXCEPT ![m] = @ + 1]
    /\ word' = IF Break = "WordKept" THEN word ELSE [word EXCEPT ![m] = "none"]
    /\ ord' = [ord EXCEPT ![m] = "stored"]
    /\ UNCHANGED <<lateKnown, twiceTold, facts, up, restarts, unsure, mem, fold, session, ghosts>>

\* A message that came back goes to another agent, which takes it.
SendsElsewhere(m) ==
    /\ mail[m] = "due" /\ hands[m] > 0 /\ MayGo(m)
    /\ mail' = [mail EXCEPT ![m] = "other"] /\ others' = [others EXCEPT ![m] = @ + 1]
    /\ UNCHANGED <<hands, word, lateKnown, twiceTold, facts, node, fold, session, turns, judged,
                   byPerson, blocked>>

\* A person reads that the outcome is unknown, and sends the message again.
PersonSends(m) ==
    /\ mail[m] = "unknown"
    /\ mail' = [mail EXCEPT ![m] = "due"] /\ byPerson' = byPerson \union {m}
    /\ UNCHANGED <<hands, word, lateKnown, twiceTold, facts, node, fold, session, turns, others,
                   judged, blocked>>

\* The word after the word `k` came. Of the outcomes, only `done` says more than `late`.
After(m, k) ==
    IF word[m] = "late" /\ k \in {"refused", "unknown"} /\ Break # "LateReplaced"
      THEN "late" ELSE k

\* The link applies a fact: the word on its message.
Applies ==
    /\ facts # <<>> /\ facts' = Tail(facts)
    /\ LET k == Head(facts)[1]
           m == Head(facts)[2]
       IN /\ word' = [word EXCEPT ![m] = After(m, k)]
          /\ lateKnown' = IF k = "late" THEN lateKnown \union {m} ELSE lateKnown
    /\ UNCHANGED <<mail, hands, twiceTold, node, fold, session, ghosts>>

\* The mail takes the word. A word it took already changes nothing.
MailReads(m) ==
    LET k == word[m]
        late == k = "late" /\ Break # "LateStaysInMail"
    IN /\ k # "none"
       /\ mail' = [mail EXCEPT ![m] =
             CASE @ = "sent" /\ k \in {"done", "late"} -> "done"
               [] @ = "sent" /\ k = "refused" -> "due"
               [] @ = "sent" /\ k = "unknown" ->
                    IF Break = "UnknownIsBack" THEN "due" ELSE "unknown"
               [] @ \in {"due", "unknown"} /\ late -> "done"
               [] OTHER -> @]
       /\ twiceTold' = IF k = "late" /\ mail[m] = "other" /\ Break # "TwiceSilent"
                         THEN twiceTold \union {m} ELSE twiceTold
       /\ <<mail', twiceTold'>> # <<mail, twiceTold>>
       /\ UNCHANGED <<hands, word, lateKnown, facts, node, fold, session, ghosts>>

-----------------------------------------------------------------------------
(* The node *)

\* The words that the node owes Stream, read from the two tables.
Owed == {m \in Msgs : /\ fold[m] = "undelivered" /\ ord[m] = "settled"
                      /\ Break # "NoWord" /\ (Break = "WordLost" => m \in mem)}

InTheWay(m) == \E o \in Msgs \ {m} : fold[o] = "undelivered"

\* Stream lets a message in once no other one is under way or in the way.
Begins(m) ==
    /\ up /\ alive /\ ord[m] = "stored" /\ Owed = {}
    /\ fold[m] \in {"none", "passed"}
    /\ \A o \in Msgs \ {m} : fold[o] \notin {"writing", "undelivered"}
    /\ ~(Break = "PassedIsDone" /\ fold[m] = "passed")
    /\ ord' = [ord EXCEPT ![m] = "begun"]
    /\ fold' = [fold EXCEPT ![m] = "writing"] /\ line' = [line EXCEPT ![m] = "spooled"]
    /\ UNCHANGED <<instance, facts, up, restarts, unsure, mem, alive, resumes, limbo, heard,
                   ghosts>>

Handed(m) ==
    /\ up /\ ord[m] = "begun" /\ line[m] = "claimed"
    /\ ord' = [ord EXCEPT ![m] = "handed"]
    /\ UNCHANGED <<instance, facts, up, restarts, unsure, mem, fold, session, ghosts>>

Delivered(m) == fold[m] = "delivered" \/ (Break = "PassedIsDone" /\ fold[m] = "passed")

\* The outcome that the rows say, or "none" while they do not say it.
Judged(m) ==
    IF Delivered(m) THEN "done"
    ELSE IF alive THEN IF ord[m] = "stored" /\ InTheWay(m) THEN "refused" ELSE "none"
    ELSE IF ord[m] = "stored" \/ fold[m] \in {"none", "passed"} THEN "refused"
    ELSE IF line[m] = "claimed" THEN "unknown" ELSE "refused"

\* One commit: the outcome, its fact, and whether the message may still turn up.
Settle(m, outcome) ==
    /\ ord' = [ord EXCEPT ![m] = "settled"] /\ mem' = mem \union {m}
    /\ facts' = Append(facts, <<outcome, m>>)
    /\ unsure' = IF outcome = "done" THEN unsure \ {m} ELSE unsure \union {m}
    /\ judged' = IF outcome = "done" THEN judged ELSE judged \union {m}
    /\ blocked' = IF alive /\ outcome = "refused" THEN blocked \union {m} ELSE blocked
    /\ UNCHANGED <<instance, up, restarts, fold, session, turns, others, byPerson>>

Settles(m) ==
    /\ up /\ ord[m] \in {"stored", "begun", "handed"} /\ Judged(m) # "none"
    /\ Settle(m, Judged(m))

\* The deadline of a start passes, and its first message has no replay. The process lives on.
SettlesEarly(m) ==
    /\ up /\ alive /\ ord[m] \in {"begun", "handed"} /\ fold[m] = "writing"
    /\ Settle(m, "unknown")

\* Stream takes the word, one commit of its own. It changes only a message found undelivered, so
\* a word given twice says the same.
Word(m) ==
    /\ up
    /\ \/ m \in Owed
       \/ Break = "WordFirst" /\ ~alive /\ fold[m] = "undelivered"
    /\ fold' = [fold EXCEPT ![m] = "passed"]
    /\ UNCHANGED <<instance, facts, node, session, ghosts>>

\* One commit: the late fact, and that it is told.
TellsLate(m) ==
    /\ up /\ m \in unsure /\ Delivered(m) /\ Break # "LateSilent"
    /\ facts' = Append(facts, <<"late", m>>) /\ unsure' = unsure \ {m}
    /\ UNCHANGED <<instance, up, restarts, ord, mem, fold, session, ghosts>>

NodeDies ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1 /\ mem' = {}
    /\ unsure' = IF Break = "LateLost" THEN {} ELSE unsure
    /\ UNCHANGED <<instance, facts, ord, fold, session, ghosts>>

NodeStarts ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<instance, facts, restarts, ord, unsure, mem, fold, session, ghosts>>

\* The node comes back with a new store. What was on its way is lost with the old one, and each
\* order with no outcome at the instance is unknown. The agent is lost, so its session is over here.
Open(m) ==
    \/ ord[m] \in {"stored", "begun", "handed"}
    \/ \E i \in 1..Len(facts) : facts[i][2] = m /\ facts[i][1] # "late"

LosesStore ==
    /\ up /\ losses < MaxLosses /\ losses' = losses + 1
    /\ word' = [m \in Msgs |-> IF Open(m) THEN After(m, "unknown") ELSE word[m]]
    /\ facts' = <<>> /\ ord' = [m \in Msgs |-> "none"] /\ unsure' = {} /\ mem' = {}
    /\ fold' = [m \in Msgs |-> "none"] /\ line' = [m \in Msgs |-> "none"] /\ alive' = FALSE
    /\ limbo' = limbo \union {m \in Msgs \ heard : fold[m] = "writing" /\ line[m] = "claimed"}
    /\ UNCHANGED <<mail, hands, lateKnown, twiceTold, up, restarts, resumes, heard, ghosts>>

-----------------------------------------------------------------------------
(* The session *)

\* A claim command took the line. It needs no node.
Claims(m) ==
    /\ alive /\ fold[m] = "writing" /\ line[m] = "spooled"
    /\ line' = [line EXCEPT ![m] = "claimed"]
    /\ UNCHANGED <<instance, facts, node, fold, alive, resumes, limbo, heard, ghosts>>

\* The process takes the line, and Stream reads its replay. A text that the transcript has is
\* dropped, with a replay and no turn.
Takes(m) ==
    /\ up /\ alive /\ fold[m] = "writing" /\ line[m] = "claimed"
    /\ fold' = [fold EXCEPT ![m] = "delivered"]
    /\ turns' = IF m \in heard THEN turns ELSE [turns EXCEPT ![m] = @ + 1]
    /\ heard' = heard \union {m} /\ limbo' = limbo \ {m}
    /\ UNCHANGED <<instance, facts, node, alive, resumes, line, others, judged, byPerson, blocked>>

\* The text of an old line turns up in a later run, and Stream reads it. A new order for the same
\* message may be under way then: its uuid is the same, so it is delivered.
TurnsUp(m) ==
    /\ up /\ alive /\ m \in limbo
    /\ limbo' = limbo \ {m} /\ heard' = heard \union {m}
    /\ turns' = [turns EXCEPT ![m] = @ + 1] /\ fold' = [fold EXCEPT ![m] = "delivered"]
    /\ UNCHANGED <<instance, facts, node, alive, resumes, line, others, judged, byPerson, blocked>>

\* The process ends, and Stream reads its log to the end, then the transcript. What neither has is
\* undelivered. The transcript has the text of a message that went in before its node lost its store
\* and that a person sent again.
Exits ==
    /\ up /\ alive /\ alive' = FALSE
    /\ LET there == IF Break = "LogOnly" THEN {} ELSE heard
           writing == {m \in Msgs : fold[m] = "writing"}
       IN /\ fold' = [m \in Msgs |-> IF m \notin writing THEN fold[m]
                                      ELSE IF m \in there THEN "delivered" ELSE "undelivered"]
          /\ limbo' = limbo \union {m \in writing \ there : line[m] = "claimed"}
    /\ UNCHANGED <<instance, facts, node, resumes, line, heard, ghosts>>

\* The instance writes a resume once each order before it has its outcome (Link.tla, rule 10).
Resumes ==
    /\ up /\ ~alive /\ resumes < MaxResumes
    /\ \A m \in Msgs : mail[m] # "sent"
    /\ Owed = {} \/ Break = "StartFirst"
    /\ alive' = TRUE /\ resumes' = resumes + 1
    /\ UNCHANGED <<instance, facts, node, fold, line, limbo, heard, ghosts>>

-----------------------------------------------------------------------------

Keeps ==
    \/ Applies \/ NodeDies \/ NodeStarts \/ Exits \/ Resumes
    \/ \E m \in Msgs :
         \/ Sends(m) \/ SendsElsewhere(m) \/ PersonSends(m) \/ MailReads(m) \/ Begins(m) \/ Handed(m) \/ Settles(m)
         \/ SettlesEarly(m) \/ Word(m) \/ TellsLate(m) \/ Claims(m) \/ Takes(m) \/ TurnsUp(m)

Same == UNCHANGED losses
Next == (Keeps /\ Same) \/ LosesStore

Fairness ==
    /\ WF_vars(Applies /\ Same) /\ WF_vars(NodeStarts /\ Same)
    /\ \A m \in Msgs :
         /\ WF_vars(Begins(m) /\ Same) /\ WF_vars(Handed(m) /\ Same) /\ WF_vars(Settles(m) /\ Same)
         /\ WF_vars(Word(m) /\ Same) /\ WF_vars(TellsLate(m) /\ Same)
         /\ WF_vars(MailReads(m) /\ Same)
         /\ WF_vars(Claims(m) /\ Same) /\ WF_vars(Takes(m) /\ Same)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ mail \in [Msgs -> {"due", "sent", "other", "done", "unknown"}]
    /\ hands \in [Msgs -> 0..MaxHands]
    /\ word \in [Msgs -> {"none", "done", "refused", "unknown", "late"}]
    /\ up \in BOOLEAN /\ restarts \in 0..MaxRestarts /\ losses \in 0..MaxLosses
    /\ ord \in [Msgs -> {"none", "stored", "begun", "handed", "settled"}]
    /\ fold \in [Msgs -> {"none", "writing", "undelivered", "delivered", "passed"}]
    /\ alive \in BOOLEAN /\ resumes \in 0..MaxResumes
    /\ line \in [Msgs -> {"none", "spooled", "claimed"}]
    /\ \A s \in {unsure, mem, lateKnown, twiceTold, limbo, heard, judged, byPerson, blocked} :
         s \subseteq Msgs

\* No message is kept out by an old one.
NoneBlocked == blocked = {}

\* A message is passed over only once its outcome is stored.
PassedHasOutcome == \A m \in Msgs : fold[m] = "passed" => m \in judged

\* What reads as delivered was taken, here or by the other agent.
DoneIsTrue == \A m \in Msgs : mail[m] = "done" => turns[m] + others[m] > 0

\* This session takes no message twice.
OnceHere == \A m \in Msgs : turns[m] <= 1

\* A message goes in twice only when a person sent one again whose outcome was unknown.
TwiceOnlyByPerson == \A m \in Msgs : turns[m] + others[m] > 1 => m \in byPerson

\* Once the instance knows that a text turned up, it sends that message no more.
NoSendAfterLate ==
    [][\A m \in lateKnown : hands'[m] = hands[m] /\ others'[m] = others[m]]_vars

\* Such a message also leaves the mail: it does not stay there, due or unknown, with nobody to send
\* it. One that another agent has can't be taken back (TwiceIsTold).
LateLeavesMail ==
    \A m \in Msgs : (m \in lateKnown /\ mail[m] # "other") ~> mail[m] = "done"

\* The sender of each message learns what became of it.
SenderKnows == \A m \in Msgs : mail[m] = "sent" ~> mail[m] # "sent"

\* A sender who was told `unknown` is told when the message turns up after all. This and
\* `TwiceIsTold` hold while the node keeps its store: a new one knows of no message before it.
LateIsTold == \A m \in Msgs : (mail[m] = "unknown" /\ turns[m] > 0) ~> mail[m] # "unknown"

\* A message that went in twice is told to its sender.
TwiceIsTold == \A m \in Msgs : turns[m] + others[m] > 1 ~> m \in twiceTold

=============================================================================
