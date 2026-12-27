------------------------------ MODULE HostMail ------------------------------
(***************************************************************************)
(* One message in the mail of an instance, to an agent on another host     *)
(* (F-929). Mailbox alone writes the message's row. The link of a host     *)
(* alone writes the orders and the word on each message. The rules:        *)
(*                                                                         *)
(* 1. A mark comes first: the row is `sending`, with the number of the     *)
(*    hand, the agent's host and the agent's fence.                        *)
(* 2. The order carries the hand and the fence of its mark. The link's     *)
(*    commit takes a hand once, and none of an older fence, and none for a *)
(*    message whose word says that it went in. So Mailbox asks again with  *)
(*    the same hand until it reads that hand in the table. It needs no     *)
(*    answer, and nothing in memory.                                       *)
(* 3. A word counts for the hand it was given for. The word of the hand    *)
(*    before stays in the table until the order is written.                *)
(* 4. The row follows the word:                                            *)
(*      done, late   delivered                                             *)
(*      refused      due again                                             *)
(*      unknown      unknown, and it is not sent again                     *)
(* 5. The agent was given up (its fence moved). An order that was never    *)
(*    written never will be: the row is due again. One that was written    *)
(*    and has no word is `unknown`: nobody waits for that host.            *)
(* 6. A row that is `unknown` still follows a word: `done` or `late` makes *)
(*    it delivered, `refused` makes it undelivered. It is never due again, *)
(*    since its sender may have sent the text anew.                        *)
(* 7. The sender is told of `unknown`, and of each change after it. The    *)
(*    notice is stored before the row, under a key of its own, so a        *)
(*    restart between the two tells it once.                               *)
(* 8. A message to an agent with no process is given up at the bound: the  *)
(*    row is undelivered, and the sender is told.                          *)
(*                                                                         *)
(* The code marks less than the model: a refused row goes only to another  *)
(* run than the one that refused it. While that run lives, rule 8's bound  *)
(* holds for the row. Each step of the code is one of the model's.         *)
(* A `now` message that an older node refused by its kind may go to the    *)
(* same run, as `next_turn`: HostLanes.tla, which also says which messages *)
(* to one agent may be under way together.                                 *)
(*                                                                         *)
(* Models CodingAgentFramework.Mailbox, Mailbox.Table,                     *)
(* Mailbox.Transport.Host and Sessions.Hosts (`orders/3`, `apply_fact/4`,  *)
(* `lost/3`, `passed/3`).                                                  *)
(*                                                                         *)
(* What it abstracts. The node is an order that gets an outcome, and a     *)
(* text that may turn up after `unknown`. That `refused` is certain is     *)
(* PassedOver.tla's: there a message is in twice only when a person sent   *)
(* it again after `unknown`. That facts cross once and in turn is          *)
(* Link.tla's. A message that rides with another has the same hand and the *)
(* same word, in the same commits. A new message with the same text is     *)
(* another message.                                                        *)
(*                                                                         *)
(* A call to the link may be read long after it was made, and also after   *)
(* one made later. A restart of the link or of the instance loses calls.   *)
(*                                                                         *)
(* Fairness: the steps of the mail and of the link. The node's too, but    *)
(* not in a configuration with Away. None for a give-up, a restart, a lost *)
(* store, a pass, the bound, or a text that turns up.                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostMail_<value>.cfg that TLC must fail.                        *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxHands,    \* marks of the message
    MaxFences,   \* the agent's fences: each but the first is a give-up
    MaxCrashes,  \* restarts of the instance
    MaxLosses,   \* times a node loses its store
    MaxPasses,   \* facts that a person passes over
    Away,        \* TRUE: a host may never answer
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "NoHand",       \* a word counts for whatever mark the row has
    "FenceAtWrite", \* an order takes the fence that the link finds, not that of its mark
    "Rewrites",     \* the link takes a hand it had already
    "UnknownBack",  \* a message is due again after `unknown`
    "GivenBack",    \* a message whose order was written is due again at a give-up
    "GivenWaits",   \* a give-up settles no message
    "RowFirst",     \* the row is written before the notice
    "LateDropped"   \* a row that is unknown reads no word any more
}

ASSUME Break \in Breaks /\ Away \in BOOLEAN

Hosts == {1, 2}
Fences == 1..MaxFences
HostOf(f) == IF f % 2 = 1 THEN 1 ELSE 2
Hands == 0..MaxHands
Words == {"none", "open", "done", "refused", "unknown", "late"}

VARIABLES
    \* Mailbox's row
    row, hand, mark,   \* mark: the fence of the last mark, 0 before the first
    told,              \* the notices that are stored: what the sender knows
    owes,              \* memory: notices to store after the row (for RowFirst)
    \* the link's store
    fence,             \* the agent's fence, which says its host
    has,               \* host -> [hand, word]: the last order for the message, and its word
    calls,             \* the calls to the link that it did not read yet: <<hand, fence>>
    \* the hosts
    ord,               \* hand -> its order at the node: "none", "open", "in", "over", or "lost"
                       \*         with the node's store
    at,                \* hand -> the host of its order, 0 for none
    facts,             \* host -> the facts on their way: <<kind, hand>>
    limbo,             \* the hands whose text may still turn up
    \* ghosts
    turns,             \* how often the agent took the message
    crashes, losses, passes

mail == <<row, hand, mark, told, owes>>
link == <<fence, has, calls>>
nodes == <<ord, at, facts, limbo, turns>>
counts == <<crashes, losses, passes>>
vars == <<mail, link, nodes, counts>>

Init ==
    /\ row = "queued" /\ hand = 0 /\ mark = 0 /\ told = {} /\ owes = {}
    /\ fence = 1 /\ has = [h \in Hosts |-> [hand |-> 0, word |-> "none"]] /\ calls = {}
    /\ ord = [k \in 1..MaxHands |-> "none"] /\ at = [k \in 1..MaxHands |-> 0]
    /\ facts = [h \in Hosts |-> <<>>]
    /\ limbo = {} /\ turns = 0
    /\ crashes = 0 /\ losses = 0 /\ passes = 0

-----------------------------------------------------------------------------
(* The mail *)

WentIn == \E h \in Hosts : has[h].word \in {"done", "late"}

Marks ==
    /\ row = "queued" /\ hand < MaxHands /\ ~WentIn
    /\ row' = "sending" /\ hand' = hand + 1 /\ mark' = fence
    /\ UNCHANGED <<told, owes, link, nodes, counts>>

Here == has[HostOf(mark)]
Written == Here.hand = hand

\* It asks while its hand is not in the table.
Asks ==
    /\ row = "sending" /\ ~Written /\ <<hand, mark>> \notin calls
    /\ calls' = calls \union {<<hand, mark>>}
    /\ UNCHANGED <<mail, fence, has, nodes, counts>>

GivenUp == mark # fence

\* The word on this hand, as the mail reads it.
Word == IF WentIn /\ Break # "NoHand" THEN "late"
        ELSE IF Written \/ (Break = "NoHand" /\ Here.word # "none") THEN Here.word ELSE "none"

\* What the row becomes, or the same when nothing is decided.
Next_ ==
    CASE row = "sending" ->
           CASE Word \in {"done", "late"} -> "delivered"
             [] Word = "refused" -> "queued"
             [] Word = "unknown" -> IF Break = "UnknownBack" THEN "queued" ELSE "unknown"
             [] Word = "none" /\ GivenUp -> IF Break = "GivenWaits" THEN row ELSE "queued"
             [] Word = "open" /\ GivenUp ->
                  IF Break = "GivenBack" THEN "queued"
                  ELSE IF Break = "GivenWaits" THEN row ELSE "unknown"
             [] OTHER -> row
      [] row = "unknown" /\ Break # "LateDropped" ->
           CASE Word \in {"done", "late"} -> "delivered"
             [] Word = "refused" -> "undelivered"
             [] OTHER -> row
      [] row \in {"queued", "undelivered"} -> IF WentIn THEN "delivered" ELSE row
      [] OTHER -> row

\* What the sender must know of that change.
Notice ==
    CASE Next_ = "unknown" -> {"unknown"}
      [] Next_ = "undelivered" -> {"out"}
      [] Next_ = "delivered" /\ row \in {"unknown", "undelivered"} -> {"in"}
      [] OTHER -> {}

\* First the notice, then the row: two commits, and a restart may fall between them.
Tells ==
    /\ Next_ # row /\ Break # "RowFirst" /\ ~(Notice \subseteq told)
    /\ told' = told \union Notice
    /\ UNCHANGED <<row, hand, mark, owes, link, nodes, counts>>

Follows ==
    /\ Next_ # row /\ (Break = "RowFirst" \/ Notice \subseteq told)
    /\ row' = Next_
    /\ owes' = IF Break = "RowFirst" THEN owes \union Notice ELSE owes
    /\ UNCHANGED <<hand, mark, told, link, nodes, counts>>

TellsAfter ==
    /\ owes # {} /\ told' = told \union owes /\ owes' = {}
    /\ UNCHANGED <<row, hand, mark, link, nodes, counts>>

\* The bound. No process of the agent runs, which is not in this model: it may come at any time.
Expires ==
    /\ row = "queued" /\ ~WentIn
    /\ row' = "undelivered" /\ told' = told \union {"out"}
    /\ UNCHANGED <<hand, mark, owes, link, nodes, counts>>

Crashes ==
    /\ crashes < MaxCrashes /\ crashes' = crashes + 1
    /\ calls' = {} /\ owes' = {}
    /\ UNCHANGED <<row, hand, mark, told, fence, has, nodes, losses, passes>>

-----------------------------------------------------------------------------
(* The link, and a person *)

\* The link reads a call, in any order. A call that it refuses changes nothing. The mail may have
\* asked twice, so one more may be there.
Writes(c) ==
    LET k == c[1]
        f == IF Break = "FenceAtWrite" THEN fence ELSE c[2]
        h == HostOf(f)
        takes == /\ f = fence /\ HostOf(c[2]) = h
                 /\ has[h].hand < k \/ (Break = "Rewrites" /\ has[h].hand = k)
                 /\ ~WentIn
    IN /\ c \in calls /\ calls' \in {calls, calls \ {c}}
       /\ IF takes
            THEN /\ has' = [has EXCEPT ![h] = [hand |-> k, word |-> "open"]]
                 /\ ord' = [ord EXCEPT ![k] = "open"] /\ at' = [at EXCEPT ![k] = h]
            ELSE UNCHANGED <<has, ord, at>>
       /\ UNCHANGED <<mail, fence, facts, limbo, turns, counts>>

\* The word after the word `k`: `late` stays, as in PassedOver.tla.
After(h, k) == IF has[h].word = "late" /\ k \in {"refused", "unknown"} THEN "late" ELSE k

Applies(h) ==
    /\ facts[h] # <<>> /\ facts' = [facts EXCEPT ![h] = Tail(@)]
    /\ has' = [has EXCEPT ![h].word = After(h, Head(facts[h])[1])]
    /\ UNCHANGED <<mail, fence, calls, ord, at, limbo, turns, counts>>

\* A person passes over a fact: an outcome is unknown, and `late` is still late.
Passes(h) ==
    /\ passes < MaxPasses /\ passes' = passes + 1
    /\ facts[h] # <<>> /\ facts' = [facts EXCEPT ![h] = Tail(@)]
    /\ has' = [has EXCEPT ![h].word =
                 After(h, IF Head(facts[h])[1] = "late" THEN "late" ELSE "unknown")]
    /\ UNCHANGED <<mail, fence, calls, ord, at, limbo, turns, crashes, losses>>

GivesUp ==
    /\ fence < MaxFences /\ fence' = fence + 1
    /\ UNCHANGED <<mail, has, calls, nodes, counts>>

-----------------------------------------------------------------------------
(* The hosts *)

GoesIn(k) ==
    /\ ord[k] = "open" /\ ord' = [ord EXCEPT ![k] = "in"] /\ turns' = turns + 1
    /\ UNCHANGED <<mail, link, at, facts, limbo, counts>>

\* The outcome: `done` once it is in, `refused` when it certainly is not, `unknown` for both.
Settles(k, w) ==
    /\ \/ ord[k] = "in" /\ w \in {"done", "unknown"}
       \/ ord[k] = "open" /\ w \in {"refused", "unknown"}
    /\ limbo' = IF ord[k] = "open" /\ w = "unknown" THEN limbo \union {k} ELSE limbo
    /\ facts' = [facts EXCEPT ![at[k]] = Append(@, <<w, k>>)]
    /\ ord' = [ord EXCEPT ![k] = "over"]
    /\ UNCHANGED <<mail, link, at, turns, counts>>

\* A node with a new store does not know the message, so it tells nothing.
TurnsUp(k) ==
    /\ k \in limbo /\ limbo' = limbo \ {k} /\ turns' = turns + 1
    /\ facts' = IF ord[k] = "lost" THEN facts
                  ELSE [facts EXCEPT ![at[k]] = Append(@, <<"late", k>>)]
    /\ UNCHANGED <<mail, link, ord, at, counts>>

\* Its open orders and what was on its way are unknown.
LosesStore(h) ==
    /\ losses < MaxLosses /\ losses' = losses + 1
    /\ LET open == \/ has[h].hand > 0 /\ ord[has[h].hand] \in {"open", "in"}
                   \/ \E i \in 1..Len(facts[h]) : facts[h][i][1] # "late"
       IN has' = [has EXCEPT ![h].word = IF open THEN After(h, "unknown") ELSE @]
    /\ ord' = [k \in 1..MaxHands |-> IF at[k] = h THEN "lost" ELSE ord[k]]
    /\ facts' = [facts EXCEPT ![h] = <<>>]
    /\ limbo' = limbo \union {k \in 1..MaxHands : at[k] = h /\ ord[k] = "open"}
    /\ UNCHANGED <<mail, fence, calls, at, turns, crashes, passes>>

-----------------------------------------------------------------------------

Node(k) == GoesIn(k) \/ \E w \in {"done", "refused", "unknown"} : Settles(k, w)

Next ==
    \/ Marks \/ Asks \/ Tells \/ Follows \/ TellsAfter \/ Expires \/ Crashes \/ GivesUp
    \/ \E c \in calls : Writes(c)
    \/ \E h \in Hosts : Applies(h) \/ Passes(h) \/ LosesStore(h)
    \/ \E k \in 1..MaxHands : Node(k) \/ TurnsUp(k)

Fairness ==
    /\ WF_vars(Asks) /\ WF_vars(Tells) /\ WF_vars(Follows) /\ WF_vars(TellsAfter)
    /\ \A k \in 1..MaxHands, f \in Fences : WF_vars(<<k, f>> \in calls /\ Writes(<<k, f>>))
    /\ \A h \in Hosts : WF_vars(Applies(h))
    /\ ~Away => \A k \in 1..MaxHands : WF_vars(Node(k))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ row \in {"queued", "sending", "unknown", "delivered", "undelivered"}
    /\ hand \in Hands /\ mark \in 0..MaxFences /\ fence \in Fences
    /\ told \subseteq {"unknown", "in", "out"} /\ owes \subseteq {"unknown", "in", "out"}
    /\ has \in [Hosts -> [hand : Hands, word : Words]]
    /\ calls \subseteq (1..MaxHands) \X Fences
    /\ ord \in [1..MaxHands -> {"none", "open", "in", "over", "lost"}]
    /\ at \in [1..MaxHands -> {0} \union Hosts]
    /\ limbo \subseteq 1..MaxHands /\ turns \in Nat
    /\ crashes \in 0..MaxCrashes /\ losses \in 0..MaxLosses /\ passes \in 0..MaxPasses

\* The message goes in once at most.
OnceIn == turns <= 1

\* A row that reads delivered is one the agent took.
DeliveredIsTrue == row = "delivered" => turns = 1

\* A row that is due, or given up as not delivered, is in nowhere and will not be, or the mail
\* reads the word that says so in its next step.
OutIsTrue ==
    row \in {"queued", "undelivered"} /\ ~WentIn =>
        /\ turns = 0 /\ limbo = {} /\ \A k \in 1..MaxHands : ord[k] \notin {"open", "in"}

\* The sender of a message with no certain outcome was told.
UnknownIsTold == row = "unknown" ~> "unknown" \in told

\* ... and is told what became of it, when that is known after all.
ChangeIsTold == (row = "unknown" /\ WentIn) ~> (row = "delivered" /\ "in" \in told)

\* No message stays `sending`, unless its host never answers and nobody gives the agent up.
RowSettles == row = "sending" ~> (row # "sending" \/ (Away /\ ~GivenUp))

=============================================================================
