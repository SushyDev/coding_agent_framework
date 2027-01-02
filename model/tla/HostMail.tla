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
(* 9. An order that the link can't take for its length is never written:   *)
(*    the row is undelivered. No word can say then that the message went   *)
(*    in (UnwrittenIsOut), so nobody has to look.                          *)
(* 10. Each write of an order or a word gives it a number, one more than   *)
(*    the highest (F-972). A pass looks at a row that is due or `sending`, *)
(*    and at one with a word past the cursor. No other row costs a read.   *)
(* 11. The cursor is in memory. At its start the mail takes the highest    *)
(*    number first and then looks at every row once.                       *)
(* 12. The cursor passes a word once its row was looked at, whatever the   *)
(*    row became, or while a call for the row is under way: that row is    *)
(*    `sending`, so it is looked at again. Only a busy store stops it.     *)
(* 13. A node writes a text that no line takes to a file, and its line     *)
(*    names that file (F-1036): it goes in like any other. A node that     *)
(*    can't refuses the order for its text, the word `text`. The row is    *)
(*    then undelivered and its sender is told: no later order of the same  *)
(*    text gets in sooner.                                                 *)
(* 14. No message ends for the length of the others in its order. One that *)
(*    is short enough alone is due again, once, and that order has no      *)
(*    other text. So rule 9 holds for an order with one message only. The  *)
(*    others are due again too, each for itself.                           *)
(* 15. The operator takes back a message that is due, and that no word     *)
(*    says went in (F-1099). Nothing takes back an order that was written, *)
(*    so one that is `sending` is refused, also while its host is away.    *)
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
(* The numbers are not here, only which words are past the cursor. That a  *)
(* number is never used twice is the table's: see Sessions.Hosts. A busy   *)
(* store is a step that does not come yet.                                 *)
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
    Text,        \* "own": nothing refuses the message for its text, but for rule 9's bound; "rides": too
                 \* long only with the others in its order; "long": too long alone, and in no file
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
    "LateDropped",  \* a row that is unknown reads no word any more
    "NoNumber",     \* a word that replaces another one gets no new number
    "StartsAtNewest", \* a start looks at no row, only at the words that come
    "NumberLast",   \* a start looks at the rows first, and then takes the highest number
    "BusyPasses",   \* the cursor passes a word although the store was busy
    "TextWaits",    \* a row that a node refused for its text is due again
    "RidesEnd",     \* a row ends for the length of the others in its order
    "WithdrawsSent" \* a message that is `sending` is taken back too
}

ASSUME Break \in Breaks /\ Away \in BOOLEAN /\ Text \in {"own", "rides", "long"}

Hosts == {1, 2}
Fences == 1..MaxFences
HostOf(f) == IF f % 2 = 1 THEN 1 ELSE 2
Hands == 0..MaxHands
Words == {"none", "open", "done", "refused", "text", "unknown", "late"}

VARIABLES
    \* Mailbox's row
    row, hand, mark,   \* mark: the fence of the last mark, 0 before the first
    alone,             \* the hands whose order has the text of this message only
    told,              \* the notices that are stored: what the sender knows
    owes,              \* memory: notices to store after the row (for RowFirst)
    \* Mailbox's memory of the words
    news,              \* the hosts whose word on the message is past the cursor
    took,              \* TRUE: such a word is taken, and its row not looked at yet
    start,             \* "rows" while a start looks at every row, then "over"; "number" is for
                       \*         NumberLast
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

mail == <<row, hand, mark, alone, told, owes>>
words == <<news, took, start>>
link == <<fence, has, calls>>
nodes == <<ord, at, facts, limbo, turns>>
counts == <<crashes, losses, passes>>
vars == <<mail, words, link, nodes, counts>>

Init ==
    /\ row = "queued" /\ hand = 0 /\ mark = 0 /\ alone = {} /\ told = {} /\ owes = {}
    /\ news = {} /\ took = FALSE /\ start = "over"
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
    /\ UNCHANGED <<alone, told, owes, words, link, nodes, counts>>

Here == has[HostOf(mark)]
Written == Here.hand = hand

\* It asks while its hand is not in the table.
Asks ==
    /\ row = "sending" /\ ~Written /\ <<hand, mark>> \notin calls
    /\ calls' = calls \union {<<hand, mark>>}
    /\ UNCHANGED <<mail, words, fence, has, nodes, counts>>

GivenUp == mark # fence

\* The word on this hand, as the mail reads it.
Word == IF WentIn /\ Break # "NoHand" THEN "late"
        ELSE IF Written \/ (Break = "NoHand" /\ Here.word # "none") THEN Here.word ELSE "none"

\* The message is short enough without the others in its order. It goes alone from its next hand on.
Shorter == Text = "rides" /\ hand \notin alone
AloneNext == alone' = alone \union {hand + 1}

\* What the row becomes, or the same when nothing is decided.
Next_ ==
    CASE row = "sending" ->
           CASE Word \in {"done", "late"} -> "delivered"
             [] Word = "refused" -> "queued"
             [] Word = "text" ->
                  IF Break = "TextWaits" \/ (Shorter /\ Break # "RidesEnd") THEN "queued"
                  ELSE "undelivered"
             [] Word = "unknown" -> IF Break = "UnknownBack" THEN "queued" ELSE "unknown"
             [] Word = "none" /\ GivenUp -> IF Break = "GivenWaits" THEN row ELSE "queued"
             [] Word = "open" /\ GivenUp ->
                  IF Break = "GivenBack" THEN "queued"
                  ELSE IF Break = "GivenWaits" THEN row ELSE "unknown"
             [] OTHER -> row
      [] row = "unknown" /\ Break # "LateDropped" ->
           CASE Word \in {"done", "late"} -> "delivered"
             [] Word \in {"refused", "text"} -> "undelivered"
             [] OTHER -> row
      [] row \in {"queued", "undelivered"} -> IF WentIn THEN "delivered" ELSE row
      [] OTHER -> row

\* What the sender must know of that change.
Notice ==
    CASE Next_ = "unknown" -> {"unknown"}
      [] Next_ = "undelivered" -> {"out"}
      [] Next_ = "delivered" /\ row \in {"unknown", "undelivered"} -> {"in"}
      [] OTHER -> {}

\* The row is one that this pass looks at.
Looks == row \in {"queued", "sending"} \/ took \/ start = "rows"

\* First the notice, then the row: two commits, and a restart may fall between them.
Tells ==
    /\ Looks /\ Next_ # row /\ Break # "RowFirst" /\ ~(Notice \subseteq told)
    /\ told' = told \union Notice
    /\ UNCHANGED <<row, hand, mark, alone, owes, words, link, nodes, counts>>

Follows ==
    /\ Looks /\ Next_ # row /\ (Break = "RowFirst" \/ Notice \subseteq told)
    /\ row' = Next_
    /\ owes' = IF Break = "RowFirst" THEN owes \union Notice ELSE owes
    /\ IF row = "sending" /\ Word = "text" /\ Next_ = "queued" /\ Shorter
         THEN AloneNext ELSE alone' = alone
    /\ UNCHANGED <<hand, mark, told, words, link, nodes, counts>>

TellsAfter ==
    /\ owes # {} /\ told' = told \union owes /\ owes' = {}
    /\ UNCHANGED <<row, hand, mark, alone, words, link, nodes, counts>>

\* The next word past the cursor.
Takes(h) ==
    /\ start = "over" /\ ~took /\ h \in news
    /\ news' = news \ {h} /\ took' = TRUE
    /\ UNCHANGED <<start, mail, link, nodes, counts>>

\* The cursor passes the word that was taken.
PassesWord ==
    /\ took /\ took' = FALSE
    /\ \/ Next_ = row
       \/ row = "sending" /\ <<hand, mark>> \in calls
       \/ Break = "BusyPasses"
    /\ UNCHANGED <<news, start, mail, link, nodes, counts>>

\* The start looked at every row.
LookedAtAll ==
    /\ start = "rows" /\ Next_ = row
    /\ start' = IF Break = "NumberLast" THEN "number" ELSE "over"
    /\ UNCHANGED <<news, took, mail, link, nodes, counts>>

NumberAfter ==
    /\ start = "number" /\ start' = "over" /\ news' = {}
    /\ UNCHANGED <<took, mail, link, nodes, counts>>

\* The link has no room for the order of this hand, and wrote nothing.
\* With others in its order the message is due again, and goes alone.
TooLong(c) ==
    /\ c \in calls /\ calls' = calls \ {c}
    /\ row = "sending" /\ ~Written /\ c = <<hand, mark>>
    /\ Text = "rides" => Shorter
    /\ IF Shorter /\ Break # "RidesEnd"
         THEN row' = "queued" /\ AloneNext /\ told' = told
         ELSE row' = "undelivered" /\ told' = told \union {"out"} /\ alone' = alone
    /\ UNCHANGED <<hand, mark, owes, words, fence, has, nodes, counts>>

\* The bound. No process of the agent runs, which is not in this model: it may come at any time.
Expires ==
    /\ row = "queued" /\ ~WentIn
    /\ row' = "undelivered" /\ told' = told \union {"out"}
    /\ UNCHANGED <<hand, mark, alone, owes, words, link, nodes, counts>>

\* The operator takes the message back. No step here reaches a host.
Withdraws ==
    /\ row = "queued" \/ (Break = "WithdrawsSent" /\ row = "sending")
    /\ ~WentIn /\ row' = "withdrawn"
    /\ UNCHANGED <<hand, mark, alone, told, owes, words, link, nodes, counts>>

\* A start takes the highest number at once. A word that comes before it does is one that the look at
\* every row finds.
Crashes ==
    /\ crashes < MaxCrashes /\ crashes' = crashes + 1
    /\ calls' = {} /\ owes' = {} /\ news' = {} /\ took' = FALSE
    /\ start' = IF Break = "StartsAtNewest" THEN "over" ELSE "rows"
    /\ UNCHANGED <<row, hand, mark, alone, told, fence, has, nodes, losses, passes>>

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
                 /\ news' = news \union {h}
            ELSE UNCHANGED <<has, ord, at, news>>
       /\ UNCHANGED <<mail, took, start, fence, facts, limbo, turns, counts>>

\* The word after the word `k`: `late` stays, as in PassedOver.tla.
After(h, k) == IF has[h].word = "late" /\ k \in {"refused", "text", "unknown"} THEN "late" ELSE k

\* The word on `h` is `w` from now on, under a new number when it is another one.
Says(h, w) ==
    /\ has' = [has EXCEPT ![h].word = w]
    /\ news' = IF w = has[h].word \/ (Break = "NoNumber" /\ has[h].word # "open")
                 THEN news ELSE news \union {h}

Applies(h) ==
    /\ facts[h] # <<>> /\ facts' = [facts EXCEPT ![h] = Tail(@)]
    /\ Says(h, After(h, Head(facts[h])[1]))
    /\ UNCHANGED <<mail, took, start, fence, calls, ord, at, limbo, turns, counts>>

\* A person passes over a fact: an outcome is unknown, and `late` is still late.
Passes(h) ==
    /\ passes < MaxPasses /\ passes' = passes + 1
    /\ facts[h] # <<>> /\ facts' = [facts EXCEPT ![h] = Tail(@)]
    /\ Says(h, After(h, IF Head(facts[h])[1] = "late" THEN "late" ELSE "unknown"))
    /\ UNCHANGED <<mail, took, start, fence, calls, ord, at, limbo, turns, crashes, losses>>

GivesUp ==
    /\ fence < MaxFences /\ fence' = fence + 1
    /\ UNCHANGED <<mail, words, has, calls, nodes, counts>>

-----------------------------------------------------------------------------
(* The hosts *)

\* No line takes the text of this order, and the node can't write its file.
Refuses(k) == Text = "long" \/ (Text = "rides" /\ k \notin alone)

GoesIn(k) ==
    /\ ~Refuses(k)
    /\ ord[k] = "open" /\ ord' = [ord EXCEPT ![k] = "in"] /\ turns' = turns + 1
    /\ UNCHANGED <<mail, words, link, at, facts, limbo, counts>>

\* The outcome: `done` once it is in, `refused` when it certainly is not, `unknown` for both.
Settles(k, w) ==
    /\ \/ ord[k] = "in" /\ w \in {"done", "unknown"}
       \/ ord[k] = "open" /\ w \in {"refused", "unknown"}
       \/ ord[k] = "open" /\ w = "text" /\ Refuses(k)
    /\ limbo' = IF ord[k] = "open" /\ w = "unknown" THEN limbo \union {k} ELSE limbo
    /\ facts' = [facts EXCEPT ![at[k]] = Append(@, <<w, k>>)]
    /\ ord' = [ord EXCEPT ![k] = "over"]
    /\ UNCHANGED <<mail, words, link, at, turns, counts>>

\* A node with a new store does not know the message, so it tells nothing.
TurnsUp(k) ==
    /\ ~Refuses(k)
    /\ k \in limbo /\ limbo' = limbo \ {k} /\ turns' = turns + 1
    /\ facts' = IF ord[k] = "lost" THEN facts
                  ELSE [facts EXCEPT ![at[k]] = Append(@, <<"late", k>>)]
    /\ UNCHANGED <<mail, words, link, ord, at, counts>>

\* Its open orders and what was on its way are unknown.
LosesStore(h) ==
    /\ losses < MaxLosses /\ losses' = losses + 1
    /\ LET open == \/ has[h].hand > 0 /\ ord[has[h].hand] \in {"open", "in"}
                   \/ \E i \in 1..Len(facts[h]) : facts[h][i][1] # "late"
       IN Says(h, IF open THEN After(h, "unknown") ELSE has[h].word)
    /\ ord' = [k \in 1..MaxHands |-> IF at[k] = h THEN "lost" ELSE ord[k]]
    /\ facts' = [facts EXCEPT ![h] = <<>>]
    /\ limbo' = limbo \union {k \in 1..MaxHands : at[k] = h /\ ord[k] = "open"}
    /\ UNCHANGED <<mail, took, start, fence, calls, at, turns, crashes, passes>>

-----------------------------------------------------------------------------

Node(k) == GoesIn(k) \/ \E w \in {"done", "refused", "text", "unknown"} : Settles(k, w)

Next ==
    \/ Marks \/ Asks \/ Tells \/ Follows \/ TellsAfter \/ Expires \/ Withdraws
    \/ Crashes \/ GivesUp
    \/ PassesWord \/ LookedAtAll \/ NumberAfter
    \/ \E c \in calls : Writes(c) \/ TooLong(c)
    \/ \E h \in Hosts : Takes(h) \/ Applies(h) \/ Passes(h) \/ LosesStore(h)
    \/ \E k \in 1..MaxHands : Node(k) \/ TurnsUp(k)

Fairness ==
    /\ WF_vars(Asks) /\ WF_vars(Tells) /\ WF_vars(Follows) /\ WF_vars(TellsAfter)
    /\ WF_vars(PassesWord) /\ WF_vars(LookedAtAll) /\ WF_vars(NumberAfter)
    /\ \A h \in Hosts : WF_vars(Takes(h))
    /\ \A k \in 1..MaxHands, f \in Fences : WF_vars(<<k, f>> \in calls /\ Writes(<<k, f>>))
    /\ \A h \in Hosts : WF_vars(Applies(h))
    /\ ~Away => \A k \in 1..MaxHands : WF_vars(Node(k))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ row \in {"queued", "sending", "unknown", "delivered", "undelivered", "withdrawn"}
    /\ alone \subseteq 1..(MaxHands + 1)
    /\ hand \in Hands /\ mark \in 0..MaxFences /\ fence \in Fences
    /\ told \subseteq {"unknown", "in", "out"} /\ owes \subseteq {"unknown", "in", "out"}
    /\ news \subseteq Hosts /\ took \in BOOLEAN /\ start \in {"rows", "number", "over"}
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

\* A message that was taken back never goes in, whatever a host or a word does later.
WithdrawnIsOut ==
    row = "withdrawn" =>
        /\ turns = 0 /\ ~WentIn /\ limbo = {}
        /\ \A k \in 1..MaxHands : ord[k] \notin {"open", "in"}

\* While the order of a hand is not written, no word says that the message went in.
UnwrittenIsOut == row = "sending" /\ ~Written => ~WentIn

\* A probe: no word comes for a row that is undelivered.
ClosedStaysOut == row = "undelivered" => ~WentIn

\* The sender of a message with no certain outcome was told.
UnknownIsTold == row = "unknown" ~> "unknown" \in told

\* ... and is told what became of it, when that is known after all.
ChangeIsTold ==
    (row \in {"unknown", "undelivered"} /\ WentIn) ~> (row = "delivered" /\ "in" \in told)

\* A refusal for the text itself is told to the sender. Another order of it would be refused too.
TextIsTold == (Text = "long" /\ row = "sending" /\ Word = "text") ~> told # {}

\* The length of the others ends no message. From `sending`, only a length makes a row undelivered.
OthersEndNone == [][Text = "rides" /\ row = "sending" => row' # "undelivered"]_vars

\* No message stays `sending`, unless its host never answers and nobody gives the agent up.
RowSettles == row = "sending" ~> (row # "sending" \/ (Away /\ ~GivenUp))

=============================================================================
