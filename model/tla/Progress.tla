------------------------------- MODULE Progress -------------------------------
(***************************************************************************)
(* A delegate's progress, told to its parent, and the report that replaces *)
(* it (F-644). A turn of the report's chain that ended with background     *)
(* work open is progress, never the report (Delegate.tla's ReportReady).   *)
(* Delegates tells its reply to the parent at once, a notice under its     *)
(* turn's key. The notice is stored quiet (`wake: false`, F-488): Mailbox  *)
(* never hands it on by itself, so it starts no turn of the parent's. It   *)
(* rides the next row that wakes the parent, ahead of that row's text      *)
(* (Delivery.tla's Rides). The chain's report (its reply, or the           *)
(* framework's notice in its place: the open bound's, a gone process's, a *)
(* second kill's) wakes the parent, as any other row may (a message here). *)
(* The report names the keys of its chain's progress, and Mailbox drops,   *)
(* in the step that stores it, each of those notices still due: written   *)
(* `dropped`, never handed on. A notice already riding a carrier settles  *)
(* as that carrier does; its text is in the carrier's already.            *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                           *)
(*   Delegates `progress_told` (the quiet notice) and `finish`/`hand`      *)
(*             (the report with its chain's progress keys);               *)
(*   Mailbox   `notify/4` with `wake: false`, `report/6` with `drops:`,   *)
(*             the carrier's pick and mark (`carrier`, `with_rides`) and  *)
(*             `settle_rides`.                                             *)
(*                                                                         *)
(* Left abstract: the transport (Delivery.tla: waiter, typed, stream; a   *)
(* notice is a `next_turn` row, so no tool call takes it); a person's     *)
(* turn, which carries no ride; restarts (each row is in the table, a     *)
(* notice stored once under its key, and a dropped one keeps its key, so  *)
(* a notice told again is stored before); a delegate's own turns after   *)
(* its report (Reply.tla), quiet already. A carrier's hand that does not *)
(* go in (Fails) makes it due again, and its rides due again in a later  *)
(* settle; a notice riding when its report is stored therefore may go in *)
(* with the report, ahead of it.                                          *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Progress_<value>.cfg that TLC must fail:                    *)
(*   ProgressWakes  the notice is stored waking, as before F-644: a turn  *)
(*                  of the parent starts with only a notice of progress    *)
(*                  (ProgressStartsNoTurn);                                *)
(*   NoDrop         the report drops nothing: a notice due when its report *)
(*                  is stored goes in with it (ReplacedNeverGoes);        *)
(*   DropApart      the drop is a step after the report's store: the      *)
(*                  report may be marked first and carry the notice        *)
(*                  (ReplacedNeverGoes);                                   *)
(*   DropAll        the report drops every quiet row due to the parent,    *)
(*                  another chain's progress too (OnlyOwnDropped);         *)
(*   DropRiding     the report drops a notice riding a carrier too: its   *)
(*                  text went in, and the row says it did not              *)
(*                  (DroppedNeverWent).                                    *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Chains,       \* the report chains to the one parent: a delegate's each
    MaxProgress,  \* progress notices told per chain before its report
    MaxMsgs,      \* other rows that wake the parent (messages)
    MaxFails,     \* a carrier's hand that did not go in
    Break         \* "none", or the guard removed (see the header)

Breaks == {"none", "ProgressWakes", "NoDrop", "DropApart", "DropAll", "DropRiding"}

ASSUME Break \in Breaks
ASSUME MaxProgress \in Nat /\ MaxMsgs \in Nat /\ MaxFails \in Nat

N == Cardinality(Chains) * (MaxProgress + 1) + MaxMsgs
Ids == 1..N
None == "none"
NoRow == [kind |-> None, chain |-> None, st |-> None, via |-> None, at |-> 0, quiet |-> FALSE]

VARIABLES
    row,       \* Mailbox's table: i -> [kind ("progress", "report", "msg"), chain, st ("due",
               \*   "sending", "delivered", "dropped"), via ("carrier", "ride"), at (its carrier),
               \*   quiet (stored with `wake: false`)]
    told,      \* Delegates: c -> progress notices of chain c told so far
    reported,  \* Delegates: c -> chain c's report is stored
    msgs,      \* other waking rows stored so far
    fails,     \* hands that did not go in so far
    turn,      \* the parent: "ended" (idle) or "runs"
    load,      \* the carrier's text: i -> the rows whose text the mark of i put in it
    went,      \* ghost: rows whose text went into a turn of the parent
    starters,  \* ghost: the kinds of the rows whose hand started a turn
    replaced,  \* ghost: progress notices still due when their chain's report was stored
    apart      \* DropApart only: chains whose drop is a step still to come

vars == <<row, told, reported, msgs, fails, turn, load, went, starters, replaced, apart>>

Stored == {i \in Ids : row[i].st # None}
NextId == Cardinality(Stored) + 1
Due(i) == row[i].st = "due"
ChainProgress(c) == {i \in Ids : row[i].kind = "progress" /\ row[i].chain = c}

\* What the report's store drops: its chain's progress still due. The breaks widen or empty it.
Drops(c) ==
    CASE Break \in {"NoDrop", "DropApart"} -> {}
      [] Break = "DropAll" -> {i \in Ids : Due(i) /\ row[i].quiet}
      [] Break = "DropRiding" -> {i \in ChainProgress(c) : row[i].st \in {"due", "sending"}}
      [] OTHER -> {i \in ChainProgress(c) : Due(i)}

Dropped(s) == [i \in Ids |-> IF i \in s THEN [row[i] EXCEPT !.st = "dropped"] ELSE row[i]]

TypeOK ==
    /\ row \in [Ids -> [kind : {None, "progress", "report", "msg"}, chain : Chains \cup {None},
                        st : {None, "due", "sending", "delivered", "dropped"},
                        via : {None, "carrier", "ride"}, at : 0..N, quiet : BOOLEAN]]
    /\ told \in [Chains -> 0..MaxProgress] /\ reported \in [Chains -> BOOLEAN]
    /\ msgs \in 0..MaxMsgs /\ fails \in 0..MaxFails /\ turn \in {"ended", "runs"}
    /\ load \in [Ids -> SUBSET Ids] /\ went \subseteq Ids
    /\ replaced \subseteq Ids /\ apart \subseteq Chains

Init ==
    /\ row = [i \in Ids |-> NoRow]
    /\ told = [c \in Chains |-> 0]
    /\ reported = [c \in Chains |-> FALSE]
    /\ msgs = 0 /\ fails = 0 /\ turn = "ended"
    /\ load = [i \in Ids |-> {}]
    /\ went = {} /\ starters = {} /\ replaced = {} /\ apart = {}

-----------------------------------------------------------------------------
(* Delegates *)

\* A turn of chain c ended with work open: its reply is told as progress, quiet.
TellProgress(c) ==
    /\ ~reported[c] /\ told[c] < MaxProgress
    /\ row' = [row EXCEPT ![NextId] = [NoRow EXCEPT !.kind = "progress", !.chain = c,
                                       !.st = "due", !.quiet = (Break # "ProgressWakes")]]
    /\ told' = [told EXCEPT ![c] = @ + 1]
    /\ UNCHANGED <<reported, msgs, fails, turn, load, went, starters, replaced, apart>>

\* Chain c's report is handed to Mailbox, which drops its progress still due in the same step.
Report(c) ==
    /\ ~reported[c]
    /\ LET d == Drops(c) IN
       row' = [Dropped(d) EXCEPT ![NextId] = [NoRow EXCEPT !.kind = "report", !.chain = c,
                                               !.st = "due"]]
    /\ reported' = [reported EXCEPT ![c] = TRUE]
    /\ replaced' = replaced \cup {i \in ChainProgress(c) : Due(i)}
    /\ apart' = IF Break = "DropApart" THEN apart \cup {c} ELSE apart
    /\ UNCHANGED <<told, msgs, fails, turn, load, went, starters>>

\* DropApart: the drop as a step of its own, after the report's store.
LateDrop(c) ==
    /\ c \in apart
    /\ row' = Dropped({i \in ChainProgress(c) : Due(i)})
    /\ apart' = apart \ {c}
    /\ UNCHANGED <<told, reported, msgs, fails, turn, load, went, starters, replaced>>

\* Another sender's row that wakes the parent.
Msg ==
    /\ msgs < MaxMsgs
    /\ row' = [row EXCEPT ![NextId] = [NoRow EXCEPT !.kind = "msg", !.st = "due"]]
    /\ msgs' = msgs + 1
    /\ UNCHANGED <<told, reported, fails, turn, load, went, starters, replaced, apart>>

-----------------------------------------------------------------------------
(* Mailbox and the parent *)

\* One row in flight to the parent, a waking one, into an ended turn. The quiet rows due
\* ahead of it ride its mark, their text ahead of its own.
Mark(i) ==
    LET rides == {q \in Ids : q < i /\ Due(q) /\ row[q].quiet} IN
    /\ turn = "ended" /\ Due(i) /\ ~row[i].quiet
    /\ ~\E j \in Ids : row[j].st = "sending"
    /\ row' = [j \in Ids |->
                 IF j = i THEN [row[i] EXCEPT !.st = "sending", !.via = "carrier"]
                 ELSE IF j \in rides THEN [row[j] EXCEPT !.st = "sending", !.via = "ride", !.at = i]
                 ELSE row[j]]
    /\ load' = [load EXCEPT ![i] = rides]
    /\ UNCHANGED <<told, reported, msgs, fails, turn, went, starters, replaced, apart>>

\* The carrier's text went in: it starts the parent's turn, with every row its mark put in it.
WentIn(i) ==
    /\ row[i].st = "sending" /\ row[i].via = "carrier"
    /\ row' = [row EXCEPT ![i].st = "delivered"]
    /\ went' = went \cup {i} \cup load[i]
    /\ starters' = starters \cup {row[i].kind}
    /\ turn' = "runs"
    /\ UNCHANGED <<told, reported, msgs, fails, load, replaced, apart>>

\* The carrier's hand did not go in: due again. Its rides wait for a settle.
Fails(i) ==
    /\ fails < MaxFails /\ row[i].st = "sending" /\ row[i].via = "carrier"
    /\ row' = [row EXCEPT ![i].st = "due"]
    /\ fails' = fails + 1
    /\ UNCHANGED <<told, reported, msgs, turn, load, went, starters, replaced, apart>>

\* `settle_rides`: a ride settles as its carrier did, delivered or due again.
SettleRide(q) ==
    /\ row[q].st = "sending" /\ row[q].via = "ride"
    /\ row[row[q].at].st # "sending"
    /\ row' = [row EXCEPT ![q].st = IF row[row[q].at].st = "delivered" THEN "delivered" ELSE "due",
                          ![q].via = IF row[row[q].at].st = "delivered" THEN "ride" ELSE None,
                          ![q].at = IF row[row[q].at].st = "delivered" THEN row[q].at ELSE 0]
    /\ UNCHANGED <<told, reported, msgs, fails, turn, load, went, starters, replaced, apart>>

TurnEnds ==
    /\ turn = "runs"
    /\ turn' = "ended"
    /\ UNCHANGED <<row, told, reported, msgs, fails, load, went, starters, replaced, apart>>

Next ==
    \/ \E c \in Chains : TellProgress(c) \/ Report(c) \/ LateDrop(c)
    \/ Msg
    \/ \E i \in Ids : Mark(i) \/ WentIn(i) \/ Fails(i) \/ SettleRide(i)
    \/ TurnEnds

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A c \in Chains : WF_vars(Report(c)) /\ WF_vars(LateDrop(c))
    /\ WF_vars(\E i \in Ids : Mark(i))
    /\ \A i \in Ids : WF_vars(WentIn(i)) /\ WF_vars(SettleRide(i))
    /\ WF_vars(TurnEnds)

-----------------------------------------------------------------------------
(* Properties *)

\* A notice of progress never starts a turn of the parent's: only a row that wakes it does.
ProgressStartsNoTurn == "progress" \notin starters

\* A notice still due when its chain's report is stored never goes in.
ReplacedNeverGoes == replaced \cap went = {}

\* A dropped row's text never went into a turn.
DroppedNeverWent == \A i \in Ids : row[i].st = "dropped" => i \notin went

\* Only its own chain's report drops a notice, and only a notice of progress.
OnlyOwnDropped ==
    \A i \in Ids : row[i].st = "dropped" => row[i].kind = "progress" /\ reported[row[i].chain]

\* Every notice of progress ends delivered or dropped: none waits for ever for a carrier.
ProgressSettles ==
    \A i \in Ids : [](row[i].kind = "progress" => <>(row[i].st \in {"delivered", "dropped"}))

\* Every chain's report reaches the parent.
ReportArrives ==
    \A c \in Chains : <>(\E i \in Ids : row[i].kind = "report" /\ row[i].chain = c
                                         /\ row[i].st = "delivered")
=============================================================================
