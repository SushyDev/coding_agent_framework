----------------------------- MODULE HostLanes -----------------------------
(***************************************************************************)
(* The messages to one agent on another host, of both modes (F-937). A     *)
(* `now` message goes in with the answer to a tool call's hook. A          *)
(* `next_turn` message waits for the turn's end. HostMail.tla has one      *)
(* message, with its marks and words. Here are several, and which of them  *)
(* may be under way together. The rules:                                   *)
(*                                                                         *)
(* 1. One message of each mode is under way at a time, the oldest first.   *)
(*    So a `now` message does not wait for a `next_turn` one, whose order  *)
(*    is open until the turn has ended. Two of one mode are never under    *)
(*    way together: a call to the link may be read late, so the second     *)
(*    could go in first.                                                   *)
(* 2. The order's kind is the mode that the row had at its mark.           *)
(* 3. An older node does not know the order `now`, and refuses it by its   *)
(*    kind. That refusal is certain: the text is in nowhere. In the commit *)
(*    that makes the row due again it also becomes `next_turn`, and the    *)
(*    same run may have it again. A row refused for another reason waits   *)
(*    for another run (HostMail.tla).                                      *)
(* 4. Only the word on the row's own hand counts, as in HostMail.tla. The  *)
(*    refusal of the `now` order stays in the table until the next order   *)
(*    is written, and must not make the row due once more.                 *)
(*                                                                         *)
(* Models CodingAgentFramework.Mailbox (`deliver/3` for a host, `order/2`) *)
(* and Mailbox.Transport.Host (`settle/3`).                                *)
(*                                                                         *)
(* What it abstracts. A give-up, a lost store, an outcome that is          *)
(* `unknown`, a refusal for another reason and the notices are             *)
(* HostMail.tla's: each is of one message. After `unknown` the next        *)
(* message of the mode goes, so the text of the first may still turn up    *)
(* behind it. How a hook takes an order and gives it back is HostNow.tla:  *)
(* here it is one step. A quiet message rides with one of these and has    *)
(* its mark. A node that is replaced by one of another build is not here:  *)
(* a message that became `next_turn` stays so, and a later `now` one may   *)
(* pass it on the new node.                                                *)
(*                                                                         *)
(* Fairness: the steps of the mail and of the link, a tool call, and the   *)
(* node's refusal. The turn's end only with TurnsEnd. None for a restart.  *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostLanes_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxRows,     \* messages, numbered in the order they were stored
    MaxHands,    \* marks of one message
    MaxCrashes,  \* restarts of the instance
    Old,         \* TRUE: the node does not know the order `now`
    TurnsEnd,    \* FALSE: the turn that runs may never end
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "OneMark",    \* one message is under way, of whatever mode
    "ManyNow",    \* every `now` message may be under way
    "StaysNow",   \* a message refused by its kind stays `now`
    "HeldByRun",  \* a message refused by its kind waits for another run
    "TurnsEarly", \* a `now` message becomes `next_turn` before its order is refused
    "OldWord"     \* the word of the hand before counts too
}

ASSUME Break \in Breaks /\ Old \in BOOLEAN /\ TurnsEnd \in BOOLEAN

Rows == 1..MaxRows
Modes == {"now", "next_turn"}

VARIABLES
    \* Mailbox's rows
    first,     \* row -> the mode that its sender gave it (never changes)
    mode,      \* row -> its mode
    row,       \* row -> "queued", "sending" or "delivered"
    hand,      \* row -> the number of its last mark
    \* the link
    calls,     \* the calls that the link did not read yet: <<row, hand, mode>>
    ords,      \* the orders, as written: [r, hand, kind, st], st: "open", "refused" or "done"
    \* the node
    busy,      \* a turn runs
    went,      \* ghost: the messages, in the order that they went in
    crashes

mail == <<first, mode, row, hand>>
vars == <<mail, calls, ords, busy, went, crashes>>

Init ==
    /\ first \in [Rows -> Modes] /\ mode = first
    /\ row = [r \in Rows |-> "queued"] /\ hand = [r \in Rows |-> 0]
    /\ calls = {} /\ ords = <<>> /\ busy = TRUE /\ went = <<>> /\ crashes = 0

-----------------------------------------------------------------------------
(* The mail *)

Beside(r) ==
    {q \in Rows \ {r} :
        /\ row[q] = "sending"
        /\ \/ Break = "OneMark"
           \/ mode[q] = mode[r] /\ ~(Break = "ManyNow" /\ mode[r] = "now")}

Marks(r) ==
    /\ row[r] = "queued" /\ hand[r] < MaxHands /\ Beside(r) = {}
    /\ \A q \in Rows : q < r /\ mode[q] = mode[r] => row[q] # "queued"
    /\ Break = "HeldByRun" => hand[r] = 0
    /\ row' = [row EXCEPT ![r] = "sending"] /\ hand' = [hand EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<first, mode, calls, ords, busy, went, crashes>>

\* The last order for the message, or one of hand 0.
Last(r) ==
    LET of == {i \in 1..Len(ords) : ords[i].r = r}
    IN IF of = {} THEN [r |-> r, hand |-> 0, kind |-> "none", st |-> "none"]
       ELSE ords[CHOOSE i \in of : \A j \in of : j <= i]

Asks(r) ==
    /\ row[r] = "sending" /\ Last(r).hand # hand[r]
    /\ <<r, hand[r], mode[r]>> \notin calls
    /\ calls' = calls \union {<<r, hand[r], mode[r]>>}
    /\ UNCHANGED <<mail, ords, busy, went, crashes>>

Word(r) == IF Last(r).hand = hand[r] \/ Break = "OldWord" THEN Last(r).st ELSE "none"

Follows(r) ==
    /\ row[r] = "sending"
    /\ \/ /\ Word(r) = "done"
          /\ row' = [row EXCEPT ![r] = "delivered"] /\ UNCHANGED mode
       \/ /\ \/ Word(r) = "refused"
             \/ Break = "TurnsEarly" /\ Word(r) = "open" /\ mode[r] = "now"
          /\ row' = [row EXCEPT ![r] = "queued"]
          /\ mode' = IF Break = "StaysNow" THEN mode ELSE [mode EXCEPT ![r] = "next_turn"]
    /\ UNCHANGED <<first, hand, calls, ords, busy, went, crashes>>

Crashes ==
    /\ crashes < MaxCrashes /\ crashes' = crashes + 1 /\ calls' = {}
    /\ UNCHANGED <<mail, ords, busy, went>>

-----------------------------------------------------------------------------
(* The link reads the calls in any order. It takes a hand once, and none after the text is in. *)

Writes(c) ==
    /\ c \in calls /\ calls' = calls \ {c}
    /\ ords' = IF Last(c[1]).hand < c[2] /\ Last(c[1]).st # "done"
                 THEN Append(ords, [r |-> c[1], hand |-> c[2], kind |-> c[3], st |-> "open"])
                 ELSE ords
    /\ UNCHANGED <<mail, busy, went, crashes>>

-----------------------------------------------------------------------------
(* The node *)

Open(i) == i \in 1..Len(ords) /\ ords[i].st = "open"
Knows(i) == ~(Old /\ ords[i].kind = "now")
Oldest(i, S) == i \in S /\ \A j \in S : i <= j
OpenNow == {i \in 1..Len(ords) : Open(i) /\ ords[i].kind = "now"}
OpenAny == {i \in 1..Len(ords) : Open(i)}

GoesIn(i) ==
    /\ ords' = [ords EXCEPT ![i].st = "done"] /\ went' = Append(went, ords[i].r)
    /\ UNCHANGED <<mail, calls, crashes>>

\* A tool call of the turn that runs. It passes the messages that wait for the turn's end.
ToolCall ==
    /\ busy /\ ~Old /\ UNCHANGED busy
    /\ \E i \in OpenNow : Oldest(i, OpenNow) /\ GoesIn(i)

TurnEnds == busy /\ busy' = FALSE /\ UNCHANGED <<mail, calls, ords, went, crashes>>

\* No turn runs: the oldest order goes in as a line, and begins a turn.
Line ==
    /\ ~busy /\ busy' = TRUE
    /\ \E i \in OpenAny : Oldest(i, OpenAny) /\ Knows(i) /\ GoesIn(i)

\* It may come at once, and must come when no older order waits.
Refuses(i) ==
    /\ Open(i) /\ ~Knows(i) /\ ords' = [ords EXCEPT ![i].st = "refused"]
    /\ UNCHANGED <<mail, calls, busy, went, crashes>>

-----------------------------------------------------------------------------

Next ==
    \/ \E r \in Rows : Marks(r) \/ Asks(r) \/ Follows(r)
    \/ \E c \in calls : Writes(c)
    \/ \E i \in 1..Len(ords) : Refuses(i)
    \/ ToolCall \/ TurnEnds \/ Line \/ Crashes

Fairness ==
    /\ \A r \in Rows : WF_vars(Marks(r)) /\ WF_vars(Asks(r)) /\ WF_vars(Follows(r))
    /\ \A r \in Rows, h \in 1..MaxHands, m \in Modes : WF_vars(Writes(<<r, h, m>>))
    /\ WF_vars(\E i \in OpenAny : Oldest(i, OpenAny) /\ Refuses(i))
    /\ WF_vars(ToolCall) /\ WF_vars(Line)
    /\ TurnsEnd => WF_vars(TurnEnds)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ first \in [Rows -> Modes] /\ mode \in [Rows -> Modes]
    /\ row \in [Rows -> {"queued", "sending", "delivered"}]
    /\ hand \in [Rows -> 0..MaxHands]
    /\ calls \subseteq Rows \X (1..MaxHands) \X Modes
    /\ \A i \in 1..Len(ords) : ords[i].st \in {"open", "refused", "done"}
    /\ busy \in BOOLEAN /\ crashes \in 0..MaxCrashes

\* Each message goes in once at most.
OnceIn == \A i, j \in 1..Len(went) : went[i] = went[j] => i = j

In(r) == \E i \in 1..Len(went) : went[i] = r

\* Two messages that were sent in one mode go in as they were stored.
InOrder ==
    \A i \in 1..Len(went), r \in Rows :
        r < went[i] /\ first[r] = first[went[i]] => \E j \in 1..i : went[j] = r

\* The design needs no third mark, so MaxHands = 3 cuts nothing off.
TwoMarks == \A r \in Rows : hand[r] <= 2

\* Each message goes in, when turns end.
AllGoIn == \A r \in Rows : <>In(r)

\* A `now` message goes in while the turn runs that never ends.
NowPasses == \A r \in Rows : (first[r] = "now") ~> In(r)

=============================================================================
