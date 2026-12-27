-------------------------------- MODULE Carried -------------------------------
(***************************************************************************)
(* What becomes of a `carried` row when the row that carries it ends      *)
(* without being delivered (F-965). Reply.tla says when a row is carried: *)
(* another row of the delegate's to the same agent holds its text. There  *)
(* every row sent arrives. Here it may not.                               *)
(*                                                                         *)
(* The rows of one delegate to one agent, in the order they were stored:  *)
(* a message of its own (`say`), which names no head, and a report or a   *)
(* reply (`walk`), which may name one. One row is `sending` at a time. It *)
(* is then delivered, due again, or `unknown`: it may have arrived.       *)
(* A queued row may be given up on (`undelivered`), and ends (`ended`)    *)
(* once the agent is gone for good. Both are bad ends. A word from        *)
(* another host may still say, after `unknown` or a bad end, that the row *)
(* was read (HostMail.tla).                                               *)
(*                                                                         *)
(* The rule, `Free`, is one step with the carrier's bad end, and with a   *)
(* newer head that supersedes the carrier. Of the rows it carried, each   *)
(* one that a later row naming another head replaces is `superseded` by   *)
(* that one. The newest of the rest is due again, and carries the others. *)
(* It keeps the name of its old carrier in `by`. When that one was read   *)
(* after all, a row not sent yet is carried again (`Retake`).             *)
(* Under an `unknown` carrier the carried rows stay as they are.          *)
(*                                                                         *)
(* Models `Mailbox.Table.free/2` and `retake/2`, `Mailbox`'s `write/3`,   *)
(* `walk_put/3` and `end_rows/4`. The table is the whole state and each   *)
(* action is one transaction, so a restart changes nothing here.          *)
(* Left abstract: turns (a row is carried by any row with its text), the  *)
(* transports, and other agents' rows.                                    *)
(*                                                                         *)
(* Break: "none" is the design. "LeaveCarried" leaves the rows of a bad   *)
(* end as they are, as before F-965, and "LeaveLoop" those of a carrier   *)
(* that is superseded: NotLeft fails. "FreeAll" makes each of them due:   *)
(* OneDue fails. "FreeUnknown" frees them under an unknown carrier, and   *)
(* "NoRetake" leaves a row due when its old carrier was read after all:   *)
(* NoSilentCopy fails. "FreeStale" asks for no newer head: FreedIsNewest  *)
(* fails.                                                                 *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    MaxRows,   \* rows stored
    MaxHead,   \* the highest head of the worktree; 0 is no head
    Texts,     \* what a row says
    Break      \* "none", or one of the breaks above

ASSUME Break \in {"none", "LeaveCarried", "LeaveLoop", "FreeAll", "FreeUnknown", "NoRetake",
                  "FreeStale"}

VARIABLES
    rows,  \* the rows, in the order they were stored
    head,  \* the worktree's head
    gone   \* the agent the rows are for is gone for good

vars == <<rows, head, gone>>

Bad == {"undelivered", "ended"}
\* The text went to the agent, may have, or still will.
Active == {"queued", "sending", "unknown", "delivered"}
Carries == {"queued", "sending", "delivered"}

Max(S) == CHOOSE x \in S : \A y \in S : y <= x
Min(S) == CHOOSE x \in S : \A y \in S : x <= y

-----------------------------------------------------------------------------
(* The rule *)

\* The later rows that name another head than row i does.
Newer(rs, i) ==
    IF rs[i].head = 0 THEN {}
    ELSE {n \in 1..Len(rs) : n > i /\ rs[n].head \notin {0, rs[i].head} /\ rs[n].st \notin Bad}

Free(rs, x) ==
    LET carried == {i \in 1..Len(rs) : rs[i].st = "carried" /\ rs[i].by = x}
        stale == IF Break = "FreeStale" THEN {} ELSE {i \in carried : Newer(rs, i) # {}}
        rest == carried \ stale
    IN [i \in 1..Len(rs) |->
          IF i \in stale THEN [rs[i] EXCEPT !.st = "superseded", !.by = Max(Newer(rs, i))]
          ELSE IF i \in rest /\ (i = Max(rest) \/ Break = "FreeAll")
            THEN [rs[i] EXCEPT !.st = "queued"]
          ELSE IF i \in rest THEN [rs[i] EXCEPT !.by = Max(rest)]
          ELSE rs[i]]

RECURSIVE FreeEach(_, _)
FreeEach(rs, xs) ==
    IF xs = {} THEN rs ELSE FreeEach(Free(rs, Min(xs)), xs \ {Min(xs)})

\* Row i, and those that were due in its place and are in its place again.
RECURSIVE Retake(_, _)
Retake(rs, x) ==
    LET back == {i \in 1..Len(rs) : rs[i].by = x /\ rs[i].st \in Bad \cup {"queued"}}
        sent == {i \in 1..Len(rs) : rs[i].by = x /\ rs[i].st \in Active \ {"queued"}}
        now == [i \in 1..Len(rs) |->
                  IF i \in back THEN [rs[i] EXCEPT !.st = "carried"]
                  ELSE IF i \in sent THEN [rs[i] EXCEPT !.twice = TRUE]
                  ELSE rs[i]]
        RECURSIVE Each(_, _)
        Each(r, S) == IF S = {} THEN r ELSE Each(Retake(r, Min(S)), S \ {Min(S)})
    IN Each(now, back)

BadEnd(i, st) ==
    LET now == [rows EXCEPT ![i].st = st]
    IN rows' = IF Break = "LeaveCarried" THEN now ELSE Free(now, i)

-----------------------------------------------------------------------------

Row(kind, t, h, st, by) ==
    [kind |-> kind, t |-> t, head |-> h, st |-> st, by |-> by, twice |-> FALSE]

Say(t) ==
    /\ Len(rows) < MaxRows
    /\ rows' = Append(rows, Row("say", t, 0, "queued", 0))
    /\ UNCHANGED <<head, gone>>

\* A report or a reply is stored: carried by the first row that holds its text, if any. Naming a
\* head, it supersedes the queued ones that name another, its own carrier too.
Store(t, h) ==
    /\ Len(rows) < MaxRows
    /\ LET by == {i \in 1..Len(rows) : rows[i].t = t /\ rows[i].st \in Carries}
           new == IF by = {} THEN Row("walk", t, h, "queued", 0)
                  ELSE Row("walk", t, h, "carried", Min(by))
           n == Len(rows) + 1
           old == {i \in 1..Len(rows) :
                     h # 0 /\ rows[i].st = "queued" /\ rows[i].head \notin {0, h}}
           now == [i \in 1..n |->
                     IF i = n THEN new
                     ELSE IF i \in old THEN [rows[i] EXCEPT !.st = "superseded", !.by = n]
                     ELSE rows[i]]
       IN rows' = IF Break = "LeaveLoop" THEN now ELSE FreeEach(now, old)
    /\ UNCHANGED <<head, gone>>

Commit == head < MaxHead /\ head' = head + 1 /\ UNCHANGED <<rows, gone>>

Mark(i) ==
    /\ ~gone /\ rows[i].st = "queued"
    /\ \A j \in 1..Len(rows) : rows[j].st # "sending"
    /\ rows' = [rows EXCEPT ![i].st = "sending"]
    /\ UNCHANGED <<head, gone>>

Delivered(i) ==
    /\ rows[i].st = "sending"
    /\ rows' = [rows EXCEPT ![i].st = "delivered"]
    /\ UNCHANGED <<head, gone>>

DueAgain(i) ==
    /\ rows[i].st = "sending"
    /\ rows' = [rows EXCEPT ![i].st = "queued"]
    /\ UNCHANGED <<head, gone>>

Unknown(i) ==
    /\ rows[i].st = "sending"
    /\ LET now == [rows EXCEPT ![i].st = "unknown"]
       IN rows' = IF Break = "FreeUnknown" THEN Free(now, i) ELSE now
    /\ UNCHANGED <<head, gone>>

\* Given up on while queued, or an unknown one that its host then says it refused.
GivenUp(i) ==
    /\ rows[i].st \in {"queued", "unknown"}
    /\ BadEnd(i, "undelivered")
    /\ UNCHANGED <<head, gone>>

\* A late word: the row was read after all.
ReadAfterAll(i) ==
    /\ rows[i].st \in {"unknown", "undelivered"}
    /\ LET now == [rows EXCEPT ![i].st = "delivered"]
       IN rows' = IF Break = "NoRetake" THEN now ELSE Retake(now, i)
    /\ UNCHANGED <<head, gone>>

Gone == ~gone /\ gone' = TRUE /\ UNCHANGED <<rows, head>>

End(i) ==
    /\ gone /\ rows[i].st = "queued"
    /\ BadEnd(i, "ended")
    /\ UNCHANGED <<head, gone>>

Init == rows = <<>> /\ head = 1 /\ gone = FALSE

Next ==
    \/ \E t \in Texts : Say(t) \/ Store(t, 0) \/ Store(t, head)
    \/ Commit \/ Gone
    \/ \E i \in 1..Len(rows) :
         Mark(i) \/ Delivered(i) \/ DueAgain(i) \/ Unknown(i) \/ GivenUp(i) \/ ReadAfterAll(i)
           \/ End(i)

Fairness ==
    \A i \in 1..MaxRows :
        /\ SF_vars(i <= Len(rows) /\ Mark(i))
        /\ SF_vars(i <= Len(rows) /\ Delivered(i))
        /\ WF_vars(i <= Len(rows) /\ End(i))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ head \in 1..MaxHead /\ gone \in BOOLEAN
    /\ \A i \in 1..Len(rows) :
         /\ rows[i].st \in Active \cup Bad \cup {"carried", "superseded"}
         /\ rows[i].by \in 0..Len(rows)

\* A row is carried only while the row it names went in, may have, or may still go in.
NotLeft ==
    \A i \in 1..Len(rows) :
        rows[i].st = "carried" => rows[rows[i].by].st \in Active \cup {"carried"}

\* Of the rows one carrier left, one goes in the place of all.
OneDue ==
    \A i, j \in 1..Len(rows) :
        (i # j /\ rows[i].by # 0 /\ rows[i].by = rows[j].by
           /\ rows[i].st \in Active /\ rows[j].st \in Active) => FALSE

\* A row goes in its old carrier's place only while that one is known not to have gone in. A row
\* that was sent before the late word came is `twice`: that word is told.
NoSilentCopy ==
    \A i \in 1..Len(rows) :
        (rows[i].by # 0 /\ rows[i].st \in Active /\ rows[rows[i].by].st \in Active)
            => rows[i].twice

\* A row that is due again is not older than a row that names another head.
FreedIsNewest ==
    [][\A i \in 1..Len(rows) :
          (rows[i].st = "carried" /\ rows'[i].st = "queued") => Newer(rows', i) = {}]_vars

\* No row waits for ever: with the agent gone, it ends.
Settles == \A i \in 1..MaxRows : <>[](i <= Len(rows) => rows[i].st \notin {"queued", "sending"})

=============================================================================
