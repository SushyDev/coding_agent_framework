------------------------------ MODULE TurnCopy ------------------------------
(***************************************************************************)
(* The copy of the turn costs an earlier build keyed by account too        *)
(* (F-892), while the reader goes on writing. A session that moved has its *)
(* older turns in the old table once per account. The old tables are set   *)
(* aside, and new ones, with one row per turn, begin empty. The reader,    *)
(* their one writer, copies the old rows oldest first, a few per step, and *)
(* stores in the same transaction how far it got. Between two steps it     *)
(* writes the turns its reads find. A write first brings over the old rows *)
(* of the same turn that are not copied yet, in its own transaction, and   *)
(* takes them out of the old table. The reader can end within a step, and  *)
(* starts again from what is stored.                                       *)
(*                                                                         *)
(* Models CodingAgentFramework.TurnCosts.Repair and the write of           *)
(* CodingAgentFramework.TurnCosts, run by CodingAgentFramework.Transcripts.*)
(*                                                                         *)
(* Left abstract: the tool calls, copied and brought over the same way     *)
(* under a place of their own; the fold saved with a write, and what a     *)
(* write does with no old table, which are TurnCost.tla's.                 *)
(*                                                                         *)
(* Break: "none" is the design. "NoLookBack" writes a turn without looking *)
(* in the old table. "LeavesOld" brings the old rows over and leaves them  *)
(* there, so the copy merges them again. Each Break_TurnCopy_*.cfg must    *)
(* fail.                                                                   *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    Messages,  \* the turns, 1..Messages
    Uses,      \* a turn's usage, 1..Uses, growing as it is written
    PerStep,   \* the old rows one step copies
    Writes,    \* the most writes the reads bring
    Break      \* "none", "NoLookBack" or "LeavesOld"

ASSUME Break \in {"none", "NoLookBack", "LeavesOld"}

Accounts == {1, 2}
Msgs == 1..Messages
OldRow == [msg : Msgs, acct : Accounts, use : 1..Uses]

\* The old table in the order its rows were stored: one per turn and account.
OldTables ==
    {t \in UNION {[1..n -> OldRow] : n \in 0..(2 * Messages)} :
        \A i, j \in DOMAIN t : i # j => <<t[i].msg, t[i].acct>> # <<t[j].msg, t[j].acct>>}

NoRow == [acct |-> 0, use |-> 0, cause |-> "none"]

VARIABLES
    old,      \* the old table as it was set aside
    taken,    \* the places in it a write brought over and took out
    copied,   \* the stored place: every row up to it is copied
    reading,  \* the place the step under way copies up to, 0 when none is
    dropped,  \* whether the old table is gone
    rows,     \* the new table: msg -> [acct, use, cause]
    writes,   \* the writes so far
    first,    \* ghost: msg -> the account that first stored it, 0 for none
    most,     \* ghost: msg -> its furthest usage, of the old rows and the writes
    renamed   \* ghost: the turns whose own account wrote them again, so with today's cause

vars == <<old, taken, copied, reading, dropped, rows, writes, first, most, renamed>>

Places(m) == {i \in DOMAIN old : old[i].msg = m}
Low(S) == CHOOSE i \in S : \A j \in S : i <= j
Max(a, b) == IF a > b THEN a ELSE b

RECURSIVE Furthest(_)
Furthest(S) == IF S = {} THEN 0 ELSE LET i == Low(S) IN Max(old[i].use, Furthest(S \ {i}))

Init ==
    /\ old \in OldTables
    /\ taken = {}
    /\ copied = 0
    /\ reading = 0
    /\ dropped = FALSE
    /\ rows = [m \in Msgs |-> NoRow]
    /\ writes = 0
    /\ first = [m \in Msgs |-> IF Places(m) = {} THEN 0 ELSE old[Low(Places(m))].acct]
    /\ most = [m \in Msgs |-> Furthest(Places(m))]
    /\ renamed = {}

\* TurnCost.tla's Put: the first account stays; only its own readings change the cause.
Put(r, acct, use, cause) ==
    IF r.acct = 0 THEN [acct |-> acct, use |-> use, cause |-> cause]
    ELSE [acct |-> r.acct, use |-> Max(r.use, use),
          cause |-> IF r.acct = acct THEN cause ELSE r.cause]

\* The old rows at the places S put into t, oldest first.
RECURSIVE Merged(_, _)
Merged(t, S) ==
    IF S = {} THEN t
    ELSE LET i == Low(S)
             o == old[i]
         IN Merged([t EXCEPT ![o.msg] = Put(@, o.acct, o.use, "old")], S \ {i})

Step ==
    /\ reading = 0
    /\ copied < Len(old)
    /\ reading' = IF copied + PerStep < Len(old) THEN copied + PerStep ELSE Len(old)
    /\ UNCHANGED <<old, taken, copied, dropped, rows, writes, first, most, renamed>>

\* The rows and the place, in one transaction.
Save ==
    /\ reading > 0
    /\ rows' = Merged(rows, ((copied + 1)..reading) \ taken)
    /\ copied' = reading
    /\ reading' = 0
    /\ UNCHANGED <<old, taken, dropped, writes, first, most, renamed>>

\* The reader ends within a step, and starts again from the stored place.
Restart ==
    /\ reading > 0
    /\ reading' = 0
    /\ UNCHANGED <<old, taken, copied, dropped, rows, writes, first, most, renamed>>

Drop ==
    /\ ~dropped
    /\ reading = 0
    /\ copied = Len(old)
    /\ dropped' = TRUE
    /\ UNCHANGED <<old, taken, copied, reading, rows, writes, first, most, renamed>>

\* A read of either account's file stores the turn m.
Write(m, acct, use) ==
    /\ reading = 0
    /\ writes < Writes
    /\ LET left == IF Break = "NoLookBack" THEN {}
                   ELSE {i \in Places(m) : i > copied /\ i \notin taken}
           t == Merged(rows, left)
       IN /\ rows' = [t EXCEPT ![m] = Put(@, acct, use, "today")]
          /\ taken' = IF Break = "LeavesOld" THEN taken ELSE taken \cup left
    /\ writes' = writes + 1
    /\ first' = [first EXCEPT ![m] = IF @ = 0 THEN acct ELSE @]
    /\ most' = [most EXCEPT ![m] = Max(@, use)]
    /\ renamed' = IF first[m] \in {0, acct} THEN renamed \cup {m} ELSE renamed
    /\ UNCHANGED <<old, copied, reading, dropped>>

Next ==
    \/ Step \/ Save \/ Restart \/ Drop
    \/ \E m \in Msgs, a \in Accounts, u \in 1..Uses : Write(m, a, u)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ copied \in 0..Len(old) /\ reading \in 0..Len(old) /\ taken \subseteq DOMAIN old
    /\ writes \in 0..Writes /\ dropped \in BOOLEAN
    /\ \A m \in Msgs : rows[m].acct \in {0} \cup Accounts /\ rows[m].use \in 0..Uses

\* A turn in the new table is under the account that first stored it, also while the copy runs.
FirstAccount == \A m \in Msgs : rows[m].acct # 0 => rows[m].acct = first[m]

\* Its cause is the first row's, or what its own account wrote since: the copy takes nothing back.
CauseKept ==
    \A m \in Msgs : rows[m].acct # 0 => rows[m].cause = (IF m \in renamed THEN "today" ELSE "old")

\* Once the old table is gone, every turn ever stored has its row, with its furthest usage.
AllCopied ==
    dropped => \A m \in Msgs : first[m] # 0 => rows[m].acct # 0 /\ rows[m].use = most[m]

=============================================================================
