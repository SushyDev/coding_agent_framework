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
(* A report may quote the reply of the turn that ended the work (F-1070):  *)
(* `q` is that text, and `t` is the last reply to the brief, or "none".    *)
(* The parent wakes once for `q`. A reply with it stored after the report *)
(* is carried by the report. A report stored after such a reply tells `t`  *)
(* alone, so it is news (`w`), and it names a reply that went in, in place *)
(* of the text (`names`). With no `t` it is carried by the reply. A reply  *)
(* that is news itself (Owed.tla) wakes nobody, so the report wakes then.  *)
(* These rules are here and not in Owed.tla: they hang on what becomes of  *)
(* the row that has the text, which Owed.tla leaves abstract.              *)
(*                                                                         *)
(* Models `Mailbox.Table.free/2` and `retake/2`, `Mailbox`'s `write/3`,   *)
(* `walk_put/3` `told_in_part/2` and `end_rows/4`. The table is the whole  *)
(* state and each action is one transaction, so a restart changes nothing.*)
(* Left abstract: turns (a row is carried by any row with its text), the  *)
(* transports, other agents' rows, an error (it wakes, and carries and is  *)
(* carried as before), and which turn a reply answers: the code compares   *)
(* the texts of one turn alone.                                            *)
(*                                                                         *)
(* Break: "none" is the design. "LeaveCarried" leaves the rows of a bad   *)
(* end as they are, as before F-965, and "LeaveLoop" those of a carrier   *)
(* that is superseded: NotLeft fails. "FreeAll" makes each of them due:   *)
(* OneDue fails. "FreeUnknown" frees them under an unknown carrier, and   *)
(* "NoRetake" leaves a row due when its old carrier was read after all:   *)
(* NoSilentCopy fails. "FreeStale" asks for no newer head: FreedIsNewest  *)
(* fails. "QuoteUnread" does not look for a reply's text in a report:       *)
(* WakesOnce fails. "QuoteWakes" lets a report wake for a text that the    *)
(* parent has: WakesOnce fails. "QuoteCarried" lets the reply carry a      *)
(* report that tells more: NewPartKept fails. "NameQueued" names a reply   *)
(* that has not gone in: NamedWentIn fails. "NewsOnNews" makes a report    *)
(* news behind a reply that is news: NewsHasWaker fails.                   *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    MaxRows,   \* rows stored
    MaxHead,   \* the highest head of the worktree; 0 is no head
    Texts,     \* what a row says
    Wakes,     \* how a reply is stored: "now", or "news" too
    Quotes,    \* whether a report may quote a reply
    Break      \* "none", or one of the breaks above

ASSUME Break \in {"none", "LeaveCarried", "LeaveLoop", "FreeAll", "FreeUnknown", "NoRetake",
                  "FreeStale", "QuoteUnread", "QuoteWakes", "QuoteCarried", "NameQueued",
                  "NewsOnNews"}
ASSUME Wakes \subseteq {"now", "news"} /\ Quotes \in BOOLEAN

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

\* Row x stands for the rows S: news that stands for a waking row wakes.
Hand(rs, x, S) ==
    IF \E i \in S : rs[i].w = "now" THEN [rs EXCEPT ![x].w = "now"] ELSE rs

RECURSIVE HandEach(_, _)
HandEach(rs, S) ==
    IF S = {} THEN rs
    ELSE LET i == Min(S) IN HandEach(Hand(rs, Max(Newer(rs, i)), {i}), S \ {i})

Free(rs, x) ==
    LET carried == {i \in 1..Len(rs) : rs[i].st = "carried" /\ rs[i].by = x}
        stale == IF Break = "FreeStale" THEN {} ELSE {i \in carried : Newer(rs, i) # {}}
        rest == carried \ stale
        now == [i \in 1..Len(rs) |->
          IF i \in stale THEN [rs[i] EXCEPT !.st = "superseded", !.by = Max(Newer(rs, i))]
          ELSE IF i \in rest /\ (i = Max(rest) \/ Break = "FreeAll")
            THEN [rs[i] EXCEPT !.st = "queued"]
          ELSE IF i \in rest THEN [rs[i] EXCEPT !.by = Max(rest)]
          ELSE rs[i]]
        due == IF rest = {} THEN now ELSE Hand(now, Max(rest), rest)
    IN HandEach(due, stale)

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
    [kind |-> kind, t |-> t, head |-> h, st |-> st, by |-> by, twice |-> FALSE,
     q |-> "none", names |-> 0, w |-> "now"]

\* The rows that hold text t, whole or as the quote of a report, and went or may still go.
Holders(rs, t) ==
    {i \in 1..Len(rs) : rs[i].st \in Carries
        /\ (rs[i].t = t \/ (rs[i].q = t /\ Break # "QuoteUnread"))}

Say(t) ==
    /\ Len(rows) < MaxRows
    /\ rows' = Append(rows, Row("say", t, 0, "queued", 0))
    /\ UNCHANGED <<head, gone>>

\* Row `new` is stored. Naming a head, it supersedes the queued ones that name another, its own
\* carrier too.
Put(new) ==
    /\ LET n == Len(rows) + 1
           h == new.head
           old == {i \in 1..Len(rows) :
                     h # 0 /\ rows[i].st = "queued" /\ rows[i].head \notin {0, h}}
           put == [i \in 1..n |->
                     IF i = n THEN new
                     ELSE IF i \in old THEN [rows[i] EXCEPT !.st = "superseded", !.by = n]
                     ELSE rows[i]]
           own == IF new.st = "carried" THEN Hand(put, new.by, {n}) ELSE put
           now == Hand(own, n, old)
       IN rows' = IF Break = "LeaveLoop" THEN now ELSE FreeEach(now, old)
    /\ UNCHANGED <<head, gone>>

\* A report or a reply is stored: carried by the first row that holds its text, if any.
Store(t, h, w) ==
    /\ Len(rows) < MaxRows
    /\ LET by == Holders(rows, t)
           new == IF by = {} THEN Row("walk", t, h, "queued", 0)
                  ELSE Row("walk", t, h, "carried", Min(by))
       IN Put([new EXCEPT !.w = w])

\* The one report that quotes q. Its own part t may be "none".
Report(t, q, h) ==
    /\ Quotes /\ Len(rows) < MaxRows
    /\ \A i \in 1..Len(rows) : rows[i].kind # "report"
    /\ LET by == {i \in Holders(rows, q) : rows[i].kind = "walk"}
           new == [Row("report", t, h, "queued", 0) EXCEPT !.q = q]
           x == Min(by)
           in == rows[x].st = "delivered"
       IN Put(IF by = {} \/ Break = "QuoteWakes" THEN new
              ELSE IF t = "none" \/ Break = "QuoteCarried"
                THEN [new EXCEPT !.st = "carried", !.by = x]
              ELSE IF in \/ Break = "NameQueued"
                THEN [new EXCEPT !.q = "none", !.names = x, !.w = "news"]
              ELSE IF rows[x].w = "now" \/ Break = "NewsOnNews" THEN [new EXCEPT !.w = "news"]
              ELSE new)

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
    \/ \E t \in Texts : Say(t) \/ \E w \in Wakes : Store(t, 0, w) \/ Store(t, head, w)
    \/ \E q \in Texts : \E t \in Texts \cup {"none"} : \E h \in {0, head} : t # q /\ Report(t, q, h)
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
         /\ rows[i].by \in 0..Len(rows) /\ rows[i].names \in 0..Len(rows)
         /\ rows[i].w \in {"now", "news"}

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

\* A row stored now does not wake for a text that another reply or report holds, unless it
\* stands for a waking row that it superseded, superseded its own carrier (F-965), or the
\* row that has the text wakes nobody yet.
New(i) == i = Len(rows') /\ Len(rows') > Len(rows)
WakesNow(i) == rows'[i].st = "queued" /\ rows'[i].w = "now"
Says(r) == {r.t, r.q} \ {"none"}
WakesOnce ==
    [][\A i \in 1..Len(rows') : (New(i) /\ rows'[i].kind # "say" /\ WakesNow(i)) =>
          LET told == IF rows'[i].kind = "report" THEN {rows'[i].q} ELSE {rows'[i].t}
          IN \A j \in 1..Len(rows) :
               (rows[j].kind \in {"walk", "report"} /\ rows[j].st \in Carries
                  /\ Says(rows[j]) \cap told # {})
                 => \/ \E k \in 1..Len(rows) : rows[k].w = "now" /\ rows[k].st # "superseded"
                                                  /\ rows'[k].st = "superseded"
                    \/ rows'[i].by # 0 /\ rows'[rows'[i].by].st = "superseded"
                    \/ rows[j].st # "delivered" /\ rows[j].w = "news"]_vars

\* A report with a part that the reply does not tell is never carried by that reply.
NewPartKept ==
    \A i \in 1..Len(rows) :
        (rows[i].kind = "report" /\ rows[i].t # "none") => rows[i].st # "carried"

\* A report names only a reply that went in, so the text is never lost.
NamedWentIn ==
    \A i \in 1..Len(rows) : rows[i].names # 0 => rows[rows[i].names].st = "delivered"

\* A report is news only when a row with its quoted text went in, or wakes the parent.
NewsHasWaker ==
    [][\A i \in 1..Len(rows') : (New(i) /\ rows'[i].kind = "report" /\ rows'[i].w = "news"
                                   /\ rows'[i].st = "queued") =>
          \/ rows'[i].names # 0
          \/ \E j \in 1..Len(rows) : rows[j].t = rows'[i].q /\ rows[j].st \in Carries
                                       /\ rows[j].w = "now"]_vars

\* No row waits for ever: with the agent gone, it ends.
Settles == \A i \in 1..MaxRows : <>[](i <= Len(rows) => rows[i].st \notin {"queued", "sending"})

=============================================================================
