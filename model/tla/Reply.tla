--------------------------------- MODULE Reply --------------------------------
(***************************************************************************)
(* An interactive delegate's turns, as its transcript shows them, and the *)
(* framework's reading of them (F-257, F-642). Claude Code writes the     *)
(* transcript; the framework reads it at any moment and stores what it    *)
(* reads in Mailbox, one row per key. A turn begins with a user line: the *)
(* brief, a background command's wake (a `<task-notification>` with no    *)
(* delivery mark), or a parent's message handed to the waiter into an     *)
(* idle session (a user line with the message's mark). A message handed  *)
(* to the waiter while a turn runs, a turn of its own that a wake began   *)
(* after the waiter was held, joins that turn as a `queued_command`       *)
(* attachment with its mark, and opens none (measured for F-127). In a    *)
(* turn the delegate may send its parent a message of its own, which      *)
(* Mailbox stores at once. A turn ends with its reply, or the process     *)
(* ends in it. The delegate's worktree has a head, which moves at any     *)
(* moment (a commit or a rebase).                                         *)
(*                                                                         *)
(* F-914: Claude Code compacts the conversation at any moment, in a turn  *)
(* or between two. It then writes a boundary line and its summary, a user *)
(* line of its own (`isCompactSummary`). The turn that ran goes on after  *)
(* it, so the summary's line begins no turn. Here both lines are one, and *)
(* the marks the summary quotes are read by nothing (F-858).              *)
(*                                                                         *)
(* The reading: the brief's turn, once ended with a reply, is the report. *)
(* Each later turn that has ended (a later turn began, the session reads  *)
(* idle, or the process is gone) answers every message whose mark is in   *)
(* it, its opener's or a queued one's: its reply under the message's key, *)
(* or with the process gone and no reply, the framework's notice under    *)
(* that key. A turn a wake began is told as a turn of its own, under its  *)
(* reply's uuid, only when no message's mark is in it.                    *)
(*                                                                         *)
(* F-642: the report and each reply (the walk's rows) name the head the   *)
(* worktree has as they are stored. A turn's reply reaches the parent     *)
(* once: a row of it whose text a message of the delegate's in that turn,  *)
(* or a row of that turn stored before, already holds is stored           *)
(* `carried`, naming that row, and never delivered. A walk row stored     *)
(* supersedes each earlier one not yet delivered that names another head: *)
(* that one is `superseded`, naming the new one, and never delivered.     *)
(*                                                                         *)
(* Models the reading of `Transcripts.Fold.turns/2` and `reply_to/2` (the *)
(* line rule both share, `opens?/1`) and `Delegates`                      *)
(* (`answer_turns`, `tell_turns`, `hand`), and `Mailbox.report/6` and     *)
(* `Mailbox.answered/5`'s keys and statuses. The waiter is Hold.tla's and *)
(* Delivery.tla's, its take of a row here one step, as is the parent's    *)
(* read of a row (`Deliver`); Delivery.tla's Answerable stores the reply  *)
(* of a headless session's turn, read from its Stream fold, which this    *)
(* spec leaves out.                                                       *)
(*                                                                         *)
(* Left abstract: how the report's turn is chosen (Delegate.tla's          *)
(* ReportAnswersTheBrief and ReportReady); a person's turn, which no      *)
(* message is in and which is not told; a resume after the process's end; *)
(* restarts, since the reading is of the transcript and the Mailbox alone *)
(* and each row goes in under its key once; the text of a reply, which is *)
(* its line's place in the transcript, and what it says, one of `Texts`.  *)
(*                                                                         *)
(* Break: "none" is the design. "NoReply" reads no reply to a message, as *)
(* before F-257: ReplyArrives fails. "OpenerOnly" judges a turn its own   *)
(* by its opener alone, as before F-257: a message queued into a turn of  *)
(* its own is told as that turn, and NotToldAsOwn fails. "SendBoth"       *)
(* stores no row carried, as before F-642: a turn whose message held its  *)
(* reply reaches the parent twice, and OneCopy fails. "KeepStale"         *)
(* supersedes no row, as before F-642: a reply naming an old head is      *)
(* delivered after one naming a newer head was stored, and                *)
(* StaleNeverDelivered fails. "SummaryOpens" reads a compaction's summary *)
(* as a turn's first line, as before F-914: the brief's turn is closed    *)
(* with no reply, its reply is read as another turn's, and ReportArrives  *)
(* fails. Each has a Break_Reply_<value>.cfg that TLC must fail.          *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Msgs,        \* the parent's messages to the delegate, ids > 0
    MaxWakes,    \* turns a background command of its own begins
    MaxSays,     \* messages the delegate sends its parent
    MaxCommits,  \* moves of the worktree's head
    MaxCompacts, \* compactions of the conversation
    Texts,       \* what a reply or a message says
    Break        \* "none", or one of the breaks above

ASSUME Break \in {"none", "NoReply", "OpenerOnly", "SendBoth", "KeepStale", "SummaryOpens"}
ASSUME MaxCompacts \in Nat
ASSUME Msgs \subseteq Nat \ {0} /\ MaxWakes \in Nat /\ MaxSays \in Nat /\ MaxCommits \in Nat
ASSUME Texts # {} /\ 0 \notin Texts

VARIABLES
    log,      \* the transcript: a sequence of entries
    running,  \* a turn runs
    alive,    \* the process runs
    held,     \* a waiter is held: since the last turn's end, until it takes a row
    due,      \* the messages not yet handed to the waiter
    wakes,    \* turns a wake began
    says,     \* messages the delegate sent its parent
    head,     \* the worktree's head
    rows      \* Mailbox's rows to the parent: the delegate's messages and what the reading stored

vars == <<log, running, alive, held, due, wakes, says, head, rows>>

Open(by, m) == [k |-> "open", by |-> by, m |-> m, t |-> 0]
Queued(m) == [k |-> "queued", by |-> "none", m |-> m, t |-> 0]
ReplyLine(t) == [k |-> "reply", by |-> "none", m |-> 0, t |-> t]
SayLine(t) == [k |-> "say", by |-> "none", m |-> 0, t |-> t]
Summary == [k |-> "summary", by |-> "none", m |-> 0, t |-> 0]

None == <<"none", 0>>

\* The walk's rows: the report and a reply to a message. They name a head, and are carried or
\* superseded; a notice and a turn of its own are told as before.
WalkKinds == {"report", "reply"}
Walk(r) == r.kind \in WalkKinds
Sent == {"queued", "delivered"}

-----------------------------------------------------------------------------
(* The transcript's turns *)

Openers == {i \in 1..Len(log) : log[i].k = "open"}

\* The line after the last of turn i, when `openers` begin the turns: the next opener, or one
\* past the end.
After(i, openers) ==
    LET later == {j \in openers : j > i}
    IN IF later = {} THEN Len(log) + 1
       ELSE CHOOSE j \in later : \A x \in later : j <= x

Lines(i, openers) == i..(After(i, openers) - 1)

\* The turn that runs now: the last opener.
Current == CHOOSE i \in Openers : \A x \in Openers : i >= x

\* The messages whose marks are in `lines`, a turn's: its opener's and each queued one's.
MarksIn(lines) == {log[j].m : j \in {x \in lines : log[x].k \in {"open", "queued"} /\ log[x].m # 0}}

Marks(i) == MarksIn(Lines(i, Openers))

\* The uuid of the reply in `lines`, a turn's: its line's place, or 0 for none.
ReplyIn(lines) ==
    LET r == {j \in lines : log[j].k = "reply"}
    IN IF r = {} THEN 0 ELSE CHOOSE j \in r : \A x \in r : j >= x

ReplyOf(i) == ReplyIn(Lines(i, Openers))

\* What turn i's reply says, or 0 for none.
TextOf(i) == IF ReplyOf(i) = 0 THEN 0 ELSE log[ReplyOf(i)].t

-----------------------------------------------------------------------------
(* Claude Code *)

\* A background command of its own ends: a turn begins, once the report's turn ended.
Wake ==
    /\ alive /\ ~running /\ wakes < MaxWakes
    /\ log' = Append(log, Open("wake", 0))
    /\ running' = TRUE /\ wakes' = wakes + 1
    /\ UNCHANGED <<alive, held, due, says, head, rows>>

\* The waiter takes message m: into an idle session it begins a turn; into a running turn (a
\* wake began it while the waiter was held) it is queued into that turn.
Take(m) ==
    /\ alive /\ held /\ m \in due
    /\ IF running
         THEN log' = Append(log, Queued(m)) /\ UNCHANGED running
         ELSE log' = Append(log, Open("msg", m)) /\ running' = TRUE
    /\ held' = FALSE /\ due' = due \ {m}
    /\ UNCHANGED <<alive, wakes, says, head, rows>>

\* In a running turn the delegate sends its parent a message saying t; Mailbox stores it at once.
Say(t) ==
    /\ alive /\ running /\ says < MaxSays
    /\ log' = Append(log, SayLine(t))
    /\ says' = says + 1
    /\ rows' = rows \cup {[key |-> <<"say", Len(log) + 1>>, kind |-> "say", text |-> 0, t |-> t,
                           turn |-> Current, head |-> 0, status |-> "queued", by |-> None]}
    /\ UNCHANGED <<running, alive, held, due, wakes, head>>

\* The turn ends with its reply, saying t; the turn's end starts the next waiter.
TurnEnds(t) ==
    /\ alive /\ running
    /\ log' = Append(log, ReplyLine(t))
    /\ running' = FALSE /\ held' = TRUE
    /\ UNCHANGED <<alive, due, wakes, says, head, rows>>

\* The process ends, in a turn or not; its waiter goes with it.
Exit ==
    /\ alive
    /\ alive' = FALSE /\ held' = FALSE
    /\ UNCHANGED <<log, running, due, wakes, says, head, rows>>

\* A commit or a rebase in the worktree moves its head. Heads only grow here, so a row naming a
\* higher head is a later one.
Commit ==
    /\ head < MaxCommits
    /\ head' = head + 1
    /\ UNCHANGED <<log, running, alive, held, due, wakes, says, rows>>

\* The conversation is compacted, in a turn, which goes on, or between two.
Compact ==
    /\ alive
    /\ Cardinality({i \in 1..Len(log) : log[i].k = "summary"}) < MaxCompacts
    /\ log' = Append(log, Summary)
    /\ UNCHANGED <<running, alive, held, due, wakes, says, head, rows>>

-----------------------------------------------------------------------------
(* The framework's reading, at any moment *)

\* The lines the reading takes as a turn's first (`opens?/1`).
ReadOpeners ==
    IF Break = "SummaryOpens" THEN {i \in 1..Len(log) : log[i].k \in {"open", "summary"}}
    ELSE Openers

ReadLines(i) == Lines(i, ReadOpeners)

Closed(i) == After(i, ReadOpeners) <= Len(log)

\* Ended: a later turn began, the session reads idle, or the process is gone.
Ended(i) == Closed(i) \/ ~running \/ ~alive

\* What the reading takes as turn i's messages, its reply, and what that says.
ReadMarks(i) == IF Break = "OpenerOnly" THEN {log[i].m} \ {0} ELSE MarksIn(ReadLines(i))
ReadReply(i) == ReplyIn(ReadLines(i))
ReadText(i) == IF ReadReply(i) = 0 THEN 0 ELSE log[ReadReply(i)].t

Own(i) == log[i].by = "wake" /\ ReadMarks(i) = {}

\* The turns after the report's.
Later == ReadOpeners \ {1}

\* What the reading stores now: the report, each ended turn's answers to its messages, and each
\* ended turn of its own with a reply, under its reply's uuid.
Answers ==
    {[key |-> <<"report", 0>>, kind |-> "report", text |-> ReadReply(1), t |-> ReadText(1),
      turn |-> 1] : x \in {x \in {1} : Ended(1) /\ ReadReply(1) # 0}}
    \cup
    {[key |-> <<"msg", m>>, kind |-> "reply", text |-> ReadReply(i), t |-> ReadText(i),
      turn |-> i] :
        <<i, m>> \in {<<i, m>> \in Later \X Msgs :
                        Break # "NoReply" /\ Ended(i) /\ m \in ReadMarks(i) /\ ReadReply(i) # 0}}
    \cup
    {[key |-> <<"msg", m>>, kind |-> "notice", text |-> 0, t |-> 0, turn |-> i] :
        <<i, m>> \in {<<i, m>> \in Later \X Msgs :
                        Break # "NoReply" /\ ~alive /\ ~Closed(i) /\ m \in ReadMarks(i)
                        /\ ReadReply(i) = 0}}
    \cup
    {[key |-> <<"own", ReadReply(i)>>, kind |-> "own", text |-> ReadReply(i), t |-> ReadText(i),
      turn |-> i] :
        i \in {i \in Later : Ended(i) /\ Own(i) /\ ReadReply(i) # 0}}

Keys == {r.key : r \in rows}

New == {a \in Answers : a.key \notin Keys}

\* Mailbox stores a batch's rows in key order: a reply to an older message first.
Before(x, a) == x.key[1] = a.key[1] /\ x.key[2] < a.key[2]

\* The row that already holds walk row a's text: a message of the delegate's in a's turn saying
\* the same, else a walk row of that turn saying the same that Mailbox holds or stores first.
Carrier(a) ==
    LET said == {r \in rows : r.kind = "say" /\ r.turn = a.turn /\ r.t = a.t}
        first == {x \in rows \cup New : Walk(x) /\ x.turn = a.turn /\ x.t = a.t
                                         /\ ((x \in rows /\ x.status \in Sent) \/ Before(x, a))}
    IN IF Break = "SendBoth" \/ ~Walk(a) THEN None
       ELSE IF said # {} THEN (CHOOSE r \in said : \A y \in said : r.key[2] <= y.key[2]).key
       ELSE IF first # {} THEN (CHOOSE x \in first : \A y \in first : ~Before(y, x)).key
       ELSE None

Stored(a) ==
    [key |-> a.key, kind |-> a.kind, text |-> a.text, t |-> a.t, turn |-> a.turn,
     head |-> IF Walk(a) THEN head ELSE 0,
     status |-> IF Carrier(a) = None THEN "queued" ELSE "carried", by |-> Carrier(a)]

\* A walk row stored supersedes each earlier walk row not yet delivered that names another head.
Superseded(r, by) ==
    IF Break # "KeepStale" /\ by # None /\ Walk(r) /\ r.status = "queued" /\ r.head # head
      THEN [r EXCEPT !.status = "superseded", !.by = by]
      ELSE r

\* Mailbox's unique key: a row under a key stored before is not stored again.
Read ==
    /\ New # {}
    /\ LET walk == {a \in New : Walk(a)}
           by == IF walk = {} THEN None ELSE (CHOOSE a \in walk : TRUE).key
       IN rows' = {Superseded(r, by) : r \in rows} \cup {Stored(a) : a \in New}
    /\ UNCHANGED <<log, running, alive, held, due, wakes, says, head>>

\* The parent reads every row not yet delivered, as a main session's ended turn takes them.
Deliver ==
    /\ \E r \in rows : r.status = "queued"
    /\ rows' = {IF r.status = "queued" THEN [r EXCEPT !.status = "delivered"] ELSE r : r \in rows}
    /\ UNCHANGED <<log, running, alive, held, due, wakes, says, head>>

-----------------------------------------------------------------------------

Init ==
    /\ log = <<Open("brief", 0)>>
    /\ running = TRUE /\ alive = TRUE /\ held = FALSE
    /\ due = Msgs /\ wakes = 0 /\ says = 0 /\ head = 0 /\ rows = {}

Next ==
    \/ Wake \/ (\E m \in Msgs : Take(m)) \/ (\E t \in Texts : Say(t) \/ TurnEnds(t))
    \/ Exit \/ Commit \/ Compact \/ Read \/ Deliver

Fairness == WF_vars(\E t \in Texts : TurnEnds(t)) /\ WF_vars(Read) /\ WF_vars(Deliver)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ running \in BOOLEAN /\ alive \in BOOLEAN /\ held \in BOOLEAN
    /\ due \subseteq Msgs /\ wakes \in 0..MaxWakes /\ says \in 0..MaxSays
    /\ head \in 0..MaxCommits
    /\ \A r \in rows : r.kind \in {"report", "reply", "notice", "own", "say"}
    /\ \A r \in rows : r.status \in {"queued", "delivered", "carried", "superseded"}

\* The turn message m's mark is in, once it went in.
TurnOf(m) == CHOOSE i \in Openers : m \in Marks(i)

\* One row per message: a reply or the notice in its place, never both.
OneAnswer == \A m \in Msgs : Cardinality({r \in rows : r.key = <<"msg", m>>}) <= 1

\* A reply to m is the reply of the turn m went into.
ReplyIsItsTurns ==
    \A r \in rows : r.kind = "reply" =>
        \E m \in Msgs : r.key = <<"msg", m>> /\ m \notin due /\ r.text = ReplyOf(TurnOf(m))

\* A turn told as its own holds no message: its reply is never a message's reply told as a turn.
NotToldAsOwn ==
    \A r \in rows : r.kind = "own" =>
        \A i \in Openers : ReplyOf(i) = r.text => Marks(i) = {}

\* F-642: a turn's reply reaches the parent once: one walk row of it is sent at most, and none
\* when a message of the delegate's in that turn said the same.
OneCopy ==
    \A i \in Openers :
        LET sent == {r \in rows : Walk(r) /\ r.turn = i /\ r.status \in Sent}
        IN /\ Cardinality(sent) <= 1
           /\ sent # {} => ~\E s \in rows : s.kind = "say" /\ s.turn = i /\ s.t = TextOf(i)

\* A row carried or superseded names the row that holds it: one of its turn saying the same, or
\* a later walk row naming another head. Nothing is dropped without a trace.
NamesItsCarrier ==
    \A r \in rows :
        /\ r.status = "carried" =>
             \E c \in rows : c.key = r.by /\ c.turn = r.turn /\ c.t = r.t
        /\ r.status = "superseded" =>
             \E c \in rows : c.key = r.by /\ Walk(c) /\ c.head > r.head

\* F-642: a walk row is never delivered once a later walk row naming another head is stored.
StaleNeverDelivered ==
    [][\A r \in rows :
          (Walk(r) /\ r.status = "queued" /\ [r EXCEPT !.status = "delivered"] \in rows')
              => ~\E n \in rows : Walk(n) /\ n.head > r.head]_vars

\* F-914: the report is the reply that ended the brief's turn, compacted in between or not ...
ReportIsTheBriefs == \A r \in rows : r.kind = "report" => r.text = ReplyOf(1)

\* ... and it arrives whenever that turn ended with one.
ReportArrives == (ReplyOf(1) # 0) ~> (\E r \in rows : r.kind = "report")

\* Each message that went in is answered: its reply, or the notice once the process ended first.
ReplyArrives == \A m \in Msgs : (m \notin due) ~> (\E r \in rows : r.key = <<"msg", m>>)

\* Each turn of its own with a reply, no message in it, is told.
OwnTold ==
    \A i \in 2..(2 * (Cardinality(Msgs) + MaxWakes) + 2 + MaxSays + MaxCompacts) :
        (i \in Openers /\ log[i].by = "wake" /\ Marks(i) = {} /\ ReplyOf(i) # 0)
            ~> (\E r \in rows : r.key = <<"own", ReplyOf(i)>>)

\* Nothing is held back for ever: every row stored is in the end delivered, carried or
\* superseded, and a superseded one names a later row (NamesItsCarrier).
AllSettle == <>[](\A r \in rows : r.status # "queued")

=============================================================================
