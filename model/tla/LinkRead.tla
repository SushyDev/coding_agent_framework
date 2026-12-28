------------------------------ MODULE LinkRead ------------------------------
(***************************************************************************)
(* A read over the link to another host (F-891, unit 8f): one question     *)
(* with one answer, on the open connection. Neither side stores it, and    *)
(* it is never sent again.                                                 *)
(*                                                                         *)
(* The first of them is a rule that reads the instance. A PreToolUse hook  *)
(* on a node waits for the app's rule, which has to run at the instance.   *)
(* The call runs only on an answer to its own question. A rule waits for   *)
(* the link and for a free place within its own bound, as long as nothing  *)
(* was sent. So a short cut of the link refuses no call. The other reads   *)
(* (pages of a conversation and files: unit 11) are refused at once, and   *)
(* have places of their own.                                               *)
(*                                                                         *)
(* This spec has one direction, with both classes in it. The code has the  *)
(* same part on each side.                                                 *)
(*                                                                         *)
(* How a question ends:                                                    *)
(*   answer    the other side's word came in time;                         *)
(*   refused   nothing was sent: no link, or no place;                     *)
(*   unknown   it was sent, and the link was cut or the bound passed;      *)
(*   gone      the asking part ended, and its callers saw that.            *)
(* A rule's call is denied after each of them but an answer that allows.   *)
(*                                                                         *)
(* Models the questions of CodingAgentFramework.Link.Reads, the lines `q`  *)
(* and `a` that CodingAgentFramework.Link.Side passes on, and the use that *)
(* CodingAgentFramework.HostRules and CodingAgentFramework.NodeRules make  *)
(* of an answer. CodingAgentFramework.HostReads asks the other reads. A    *)
(* page, a file or a part of a log is the answer of a run by its fence, as *)
(* a rule is. Several that are asked together go one after the other, and  *)
(* each is a question of its own, with what is left of one bound.          *)
(*                                                                         *)
(* Left abstract: the sizes, the kinds that a side names in its hello, and *)
(* the link's rows but one (Link.tla). A cut is one step here. In fact the *)
(* answering side may see it later: so its work may outlive a cut, and its *)
(* answer may go out on the next connection.                               *)
(*                                                                         *)
(* Time is urgent where this side acts alone: a timer, a send, a row and   *)
(* the end of overdue work come before time moves on. A line on its way    *)
(* and the work on a question may take any time. So an answering part that *)
(* ends, and its work with it, is no step of its own.                      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_LinkRead_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Rules,        \* questions a hook waits for
    Reads,        \* every other question
    RulePlaces,   \* rules that may be sent and not yet ended
    ReadPlaces,   \* the same for the other questions
    Bound,        \* steps from the ask to the end, at most
    MaxTime,
    MaxCuts,
    MaxRestarts,  \* of the asking part, while the link lives
    HasRow,       \* the answering side writes a row of the link
    MovesOn,      \* the instance may get a newer run of the agent
    Break         \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "SendsAgain",      \* a question that was sent when the link was cut is sent again
    "RefusesAtOnce",   \* a rule does not wait for the link
    "SharedPlaces",    \* the other reads take the rules' places
    "RunsUnanswered",  \* a rule with no answer lets its call run
    "LateAnswer",      \* an answer counts after its question has ended
    "RefsStartOver",   \* a new asking part numbers its questions from the start
    "NoTimer",         \* nothing ends a question that has no answer
    "WaitsForRead",    \* the answering side sends no row while it works on a question
    "AnyFence",        \* an agent's older run is answered
    "NoWorkBound"      \* the work on a question has no end
}

ASSUME Break \in Breaks
ASSUME Rules \cap Reads = {}
ASSUME RulePlaces \in Nat \ {0} /\ ReadPlaces \in Nat \ {0}
ASSUME Bound \in Nat \ {0} /\ MaxTime >= Bound

Questions == Rules \cup Reads
None == -1

VARIABLES
    now,         \* the clock
    up,          \* a connection is there, and both hellos agree
    cuts,        \* how often it was cut
    inc,         \* which asking part this is
    next,        \* the number of its next question
    st,          \* q -> "new", "waiting" (nothing sent), "sent", "ended"
    out,         \* q -> how it ended, or "none"
    by,          \* q -> its deadline
    ref,         \* q -> the name it was sent under
    sends,       \* q -> how often it was sent
    took,        \* q -> the answer it took: whose, and its word
    ran,         \* q -> the call of this rule ran
    asks,        \* questions on their way
    work,        \* questions the answering side works on
    answers,     \* answers on their way
    older,       \* the instance has a newer run of the agent, or gave it up
    row,         \* a row of the answering side: "none", "written", "there"
    \* What must never be seen:
    early,       \* a rule was refused before its bound
    passedOver,  \* time moved on while a rule could have been sent
    rowHeld,     \* time moved on while a row could have been sent
    oldAllowed   \* an older run was given an answer

asking == <<inc, next, st, out, by, early, ref, sends, took, ran>>
seen == <<passedOver, rowHeld, oldAllowed>>
vars == <<now, up, cuts, asking, asks, work, answers, older, row, seen>>

Init ==
    /\ now = 0
    /\ up \in BOOLEAN
    /\ cuts = 0
    /\ inc = 0
    /\ next = 0
    /\ st = [q \in Questions |-> "new"]
    /\ out = [q \in Questions |-> "none"]
    /\ by = [q \in Questions |-> None]
    /\ early = FALSE
    /\ ref = [q \in Questions |-> <<None, None>>]
    /\ sends = [q \in Questions |-> 0]
    /\ took = [q \in Questions |-> <<"none", "none">>]
    /\ ran = [q \in Questions |-> FALSE]
    /\ asks = {}
    /\ work = {}
    /\ answers = {}
    /\ older = FALSE
    /\ row = "none"
    /\ passedOver = FALSE
    /\ rowHeld = FALSE
    /\ oldAllowed = FALSE

Sent(class) == Cardinality({q \in class : st[q] = "sent"})
RuleFree == Sent(Rules) < RulePlaces
Free(q) ==
    IF q \in Reads THEN Sent(Reads) < ReadPlaces
    ELSE IF Break = "SharedPlaces" THEN Sent(Questions) < RulePlaces ELSE RuleFree

Open(q) == st[q] \in {"waiting", "sent"}

\* The question goes out under a name that no other asking part gives.
Put(q, deadline) ==
    /\ st' = [st EXCEPT ![q] = "sent"]
    /\ ref' = [ref EXCEPT ![q] = <<IF Break = "RefsStartOver" THEN 0 ELSE inc, next>>]
    /\ next' = next + 1
    /\ sends' = [sends EXCEPT ![q] = @ + 1]
    \* What is left of the bound crosses, never a time of this side's clock.
    /\ asks' = asks \cup {[ref |-> ref'[q], q |-> q, left |-> deadline - now]}

Refuse(q) ==
    /\ st' = [st EXCEPT ![q] = "ended"]
    /\ out' = [out EXCEPT ![q] = "refused"]
    /\ early' = (early \/ q \in Rules)

AskRule(q) ==
    /\ q \in Rules
    /\ st[q] = "new"
    /\ now + Bound <= MaxTime
    /\ IF Break = "RefusesAtOnce" /\ ~up
         THEN Refuse(q) /\ UNCHANGED by
         ELSE /\ st' = [st EXCEPT ![q] = "waiting"]
              /\ by' = [by EXCEPT ![q] = now + Bound]
              /\ UNCHANGED <<out, early>>
    /\ UNCHANGED <<now, up, cuts, inc, next, ref, sends, took, ran, asks, work, answers,
                   older, row, seen>>

AskRead(q) ==
    /\ q \in Reads
    /\ st[q] = "new"
    /\ now + Bound <= MaxTime
    /\ IF up /\ Free(q)
         THEN /\ Put(q, now + Bound)
              /\ by' = [by EXCEPT ![q] = now + Bound]
              /\ UNCHANGED <<out, early>>
         ELSE Refuse(q) /\ UNCHANGED <<by, ref, next, sends, asks>>
    /\ UNCHANGED <<now, up, cuts, inc, took, ran, work, answers, older, row, seen>>

CanSend(q) == st[q] = "waiting" /\ up /\ now < by[q] /\ Free(q)

Send(q) ==
    /\ CanSend(q)
    /\ Put(q, by[q])
    /\ UNCHANGED <<now, up, cuts, inc, out, by, early, took, ran, work, answers, older,
                   row, seen>>

\* The bound passed. Nothing is known of a question that was sent.
Due(q) == Open(q) /\ now >= by[q] /\ Break # "NoTimer"

End(q) ==
    /\ Due(q)
    /\ st' = [st EXCEPT ![q] = "ended"]
    /\ out' = [out EXCEPT ![q] = IF sends[q] = 0 THEN "refused" ELSE "unknown"]
    /\ by' = [by EXCEPT ![q] = None]
    /\ ran' = [ran EXCEPT ![q] = Break = "RunsUnanswered" /\ q \in Rules]
    /\ UNCHANGED <<now, up, cuts, inc, next, early, ref, sends, took, asks, work, answers,
                   older, row, seen>>

\* The answering side gets a question. It answers only the run that the
\* instance has.
Begin(a) ==
    /\ a \in asks
    /\ asks' = asks \ {a}
    /\ LET word == IF older /\ Break # "AnyFence" THEN "refused" ELSE "allow" IN
         /\ work' = work \cup {[ref |-> a.ref, q |-> a.q, word |-> word, by |-> now + a.left]}
         /\ oldAllowed' = (oldAllowed \/ (older /\ word = "allow"))
    /\ UNCHANGED <<now, up, cuts, asking, answers, older, row, passedOver, rowHeld>>

Finish(w) ==
    /\ w \in work
    /\ work' = work \ {w}
    /\ answers' = IF up THEN answers \cup {[ref |-> w.ref, q |-> w.q, word |-> w.word]}
                  ELSE answers
    /\ UNCHANGED <<now, up, cuts, asking, asks, older, row, seen>>

Overdue(w) == now >= w.by /\ Break # "NoWorkBound"

Stop(w) ==
    /\ w \in work
    /\ Overdue(w)
    /\ work' = work \ {w}
    /\ UNCHANGED <<now, up, cuts, asking, asks, answers, older, row, seen>>

Counts(q) == st[q] = "sent" \/ (Break = "LateAnswer" /\ out[q] = "unknown")

\* An answer that names no question sent and still open is dropped.
Take(a) ==
    /\ a \in answers
    /\ answers' = answers \ {a}
    /\ LET mine == {q \in Questions : Counts(q) /\ ref[q] = a.ref}
       IN IF mine = {}
            THEN UNCHANGED <<st, out, by, took, ran>>
            ELSE \E q \in mine :
                   /\ st' = [st EXCEPT ![q] = "ended"]
                   /\ out' = [out EXCEPT ![q] = IF st[q] = "sent" THEN "answer" ELSE @]
                   /\ by' = [by EXCEPT ![q] = None]
                   /\ took' = [took EXCEPT ![q] = <<a.q, a.word>>]
                   /\ ran' = [ran EXCEPT ![q] = q \in Rules /\ a.word = "allow"]
    /\ UNCHANGED <<now, up, cuts, inc, next, early, ref, sends, asks, work, older, row, seen>>

\* A question that was sent ends with its connection. One that still waits
\* goes on waiting.
Cut ==
    /\ up
    /\ cuts < MaxCuts
    /\ up' = FALSE
    /\ cuts' = cuts + 1
    /\ asks' = {}
    /\ answers' = {}
    /\ IF Break = "SendsAgain"
         THEN /\ st' = [q \in Questions |-> IF st[q] = "sent" THEN "waiting" ELSE st[q]]
              /\ UNCHANGED <<out, by>>
         ELSE /\ st' = [q \in Questions |-> IF st[q] = "sent" THEN "ended" ELSE st[q]]
              /\ out' = [q \in Questions |-> IF st[q] = "sent" THEN "unknown" ELSE out[q]]
              /\ by' = [q \in Questions |-> IF st[q] = "sent" THEN None ELSE by[q]]
    /\ UNCHANGED <<now, inc, next, early, ref, sends, took, ran, work, older, row, seen>>

Connect ==
    /\ ~up
    /\ up' = TRUE
    /\ UNCHANGED <<now, cuts, asking, asks, work, answers, older, row, seen>>

\* The asking part ends and starts, and the link lives on: what was on its
\* way still comes.
Restart ==
    /\ inc < MaxRestarts
    /\ inc' = inc + 1
    /\ next' = 0
    /\ st' = [q \in Questions |-> IF Open(q) THEN "ended" ELSE st[q]]
    /\ out' = [q \in Questions |-> IF Open(q) THEN "gone" ELSE out[q]]
    /\ by' = [q \in Questions |-> None]
    /\ UNCHANGED <<now, up, cuts, early, ref, sends, took, ran, asks, work, answers, older,
                   row, seen>>

MoveOn ==
    /\ MovesOn
    /\ ~older
    /\ older' = TRUE
    /\ UNCHANGED <<now, up, cuts, asking, asks, work, answers, row, seen>>

WriteRow ==
    /\ HasRow
    /\ row = "none"
    /\ row' = "written"
    /\ UNCHANGED <<now, up, cuts, asking, asks, work, answers, older, seen>>

CanSendRow == up /\ row = "written" /\ (Break = "WaitsForRead" => work = {})

SendRow ==
    /\ CanSendRow
    /\ row' = "there"
    /\ UNCHANGED <<now, up, cuts, asking, asks, work, answers, older, seen>>

Tick ==
    /\ now < MaxTime
    /\ \A q \in Questions : ~Due(q) /\ ~CanSend(q)
    /\ \A w \in work : ~Overdue(w)
    /\ ~CanSendRow
    /\ now' = now + 1
    /\ passedOver' = (passedOver \/ \E q \in Rules :
                        st[q] = "waiting" /\ up /\ now < by[q] /\ RuleFree)
    /\ rowHeld' = (rowHeld \/ (up /\ row = "written"))
    /\ UNCHANGED <<up, cuts, asking, asks, work, answers, older, row, oldAllowed>>

Next ==
    \/ \E q \in Questions : AskRule(q) \/ AskRead(q) \/ Send(q) \/ End(q)
    \/ \E a \in asks : Begin(a)
    \/ \E w \in work : Finish(w) \/ Stop(w)
    \/ \E a \in answers : Take(a)
    \/ Cut \/ Connect \/ Restart \/ MoveOn \/ WriteRow \/ SendRow \/ Tick

\* What this side does alone is fair. The link, the other side's work and
\* the lines on their way are not.
Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ \A q \in Questions : WF_vars(Send(q)) /\ WF_vars(End(q))
    /\ WF_vars(\E w \in work : Stop(w))
    /\ WF_vars(SendRow)
    /\ WF_vars(Tick)

TypeOK ==
    /\ now \in 0..MaxTime
    /\ up \in BOOLEAN
    /\ cuts \in 0..MaxCuts
    /\ inc \in 0..MaxRestarts
    /\ next \in Nat
    /\ st \in [Questions -> {"new", "waiting", "sent", "ended"}]
    /\ out \in [Questions -> {"none", "answer", "refused", "unknown", "gone"}]
    /\ by \in [Questions -> {None} \cup (0..MaxTime)]
    /\ sends \in [Questions -> Nat]
    /\ ran \in [Questions -> BOOLEAN]
    /\ row \in {"none", "written", "there"}
    /\ \A q \in Reads : st[q] # "waiting"

\* A call runs only on an answer to its own question that allows it.
RunsOnWord == \A q \in Questions : ran[q] => out[q] = "answer" /\ took[q] = <<q, "allow">>
OwnAnswer == \A q \in Questions : out[q] = "answer" => took[q][1] = q

SentOnce == \A q \in Questions : sends[q] <= 1

\* A question is over at its deadline, whatever the other side does.
EndsInTime == \A q \in Questions : Open(q) => now <= by[q]

\* Nothing was sent of a refused question, and a rule used its whole bound.
RefusedLast == ~early /\ \A q \in Questions : out[q] = "refused" => sends[q] = 0

\* A rule waits for the link and for other rules, never for another read.
RulesHavePlaces == ~passedOver
PlacesKept == Break # "SharedPlaces" => Sent(Rules) <= RulePlaces /\ Sent(Reads) <= ReadPlaces

\* A slow read holds up no row.
RowsGoOn == ~rowHeld

NoOldRun == ~oldAllowed
WorkEnds == \A w \in work : now <= w.by

EveryEnd == \A q \in Questions : Open(q) ~> st[q] = "ended"
=============================================================================
