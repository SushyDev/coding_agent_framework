------------------------------ MODULE HostNow ------------------------------
(***************************************************************************)
(* A `now` message at the node of a working agent (F-937). HostMail.tla    *)
(* brings an order there and takes its outcome back, and HostReply.tla     *)
(* takes the turn's answer back. This is what is between: two ways into    *)
(* the session, of which each message takes one. The rules:                *)
(*                                                                         *)
(* 1. A `now` order goes in by the answer to a tool call's hook, or as a   *)
(*    line once no turn runs. The node's store says which: `hooked` is     *)
(*    written before the hook has the text. No line is written for an      *)
(*    order that is `hooked`.                                              *)
(* 2. A hook takes the oldest `now` orders, passes the messages that wait  *)
(*    for the turn's end, and takes none while one is `hooked` or an end   *)
(*    is there.                                                            *)
(* 3. Before the text leaves, Stream reads the log to its end and puts     *)
(*    the message into the fold. The hook holds its turn, so the next      *)
(*    result is that turn's, and it is the message's.                      *)
(* 4. An answer that was written: `done`, by the hook. One that surely was *)
(*    not: first out of the fold, then open again. One that may have been, *)
(*    or that nobody settled by the deadline: `unknown`, out of the fold,  *)
(*    and never sent again. The deadline is past the hold's own bound.     *)
(* 5. No turn is told while an order is `hooked`.                          *)
(* 6. A node that does not know the order refuses it by its name. Nothing  *)
(*    went in, so the mail sends it to the same run as a `message`.        *)
(*                                                                         *)
(* A subagent's tool call is not here: its hook's context goes to the      *)
(* subagent, so Intake never takes for it, and it is a call with no hook.  *)
(*                                                                         *)
(* A turn that its process's end cut has no result; HostReply.tla has it.  *)
(* So does the give-up: here it is an end that is stored behind the orders.*)
(*                                                                         *)
(* It models CodingAgentFramework.Sessions.Node and Sessions.Orders (act,  *)
(* out, end), Intake's `tool_context:` (hold), Stream.Fold (fold, ft),     *)
(* Sessions.Facts (told, names) and Mailbox's Resends.                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxMsgs,
    MaxTurns,
    MaxLosses,  \* a hold whose settle never comes: a node or an Intake that starts again
    MayCut,     \* a request may close at any time, and a turn may be interrupted
    MayGiveUp,
    Old,        \* the node does not know the order
    Break

Msgs == 1..MaxMsgs
Turns == 1..MaxTurns

VARIABLES
    sent,    \* the orders 1..sent are at the node
    kind,    \* "now" or "message"
    act,     \* "none", "hooked" or "settled"
    out,     \* "none", "done", "refused" or "unknown"
    way,     \* which way the outcome says: "none", "hook" or "line"
    late,    \* the messages told as in after all
    end,     \* "none", "stored" or "done"
    \* the agent's process
    turn, runs,
    in,      \* how many times the text went in
    went,    \* the turn it went into
    by,      \* the way it took
    \* the log and what is read of it
    ended,   \* the turns whose result is in the log
    read,    \* those that the fold has
    fold,    \* the messages that the fold has as in
    ft,      \* the turn whose result the fold gave a message, 0 for none yet
    told,    \* the turns told
    names,   \* the messages that a turn's fact names
    \* the tool call's hook
    hold,    \* [st, ms, turn]
    losses

vars == <<sent, kind, act, out, way, late, end, turn, runs, in, went, by, ended, read, fold, ft,
          told, names, hold, losses>>
node == <<sent, kind, act, out, way, late, end>>
agent == <<turn, runs, in, went, by>>
log == <<ended, read, fold, ft, told, names>>

NoHold == [st |-> "none", ms |-> {}, turn |-> 0]

Init ==
    /\ sent = 0 /\ kind = [m \in Msgs |-> "now"] /\ act = [m \in Msgs |-> "none"]
    /\ out = [m \in Msgs |-> "none"] /\ way = [m \in Msgs |-> "none"] /\ late = {}
    /\ end = "none" /\ turn = 0 /\ runs = FALSE
    /\ in = [m \in Msgs |-> 0] /\ went = [m \in Msgs |-> 0] /\ by = [m \in Msgs |-> "none"]
    /\ ended = 0 /\ read = 0 /\ fold = {} /\ ft = [m \in Msgs |-> 0]
    /\ told = 0 /\ names = [t \in Turns |-> {}] /\ hold = NoHold /\ losses = 0

Hooked == {m \in Msgs : act[m] = "hooked"}
Waits(m) == m <= sent /\ act[m] = "none"
Set(f, ms, v) == [m \in Msgs |-> IF m \in ms THEN v ELSE f[m]]
Settle(ms, o, w) ==
    act' = Set(act, ms, "settled") /\ out' = Set(out, ms, o) /\ way' = Set(way, ms, w)

(* The orders *)

\* Which of the two kinds: a message that waits for the turn's end may be before a `now` one.
Stores(k) ==
    /\ sent < MaxMsgs /\ end = "none"
    /\ sent' = sent + 1 /\ kind' = [kind EXCEPT ![sent + 1] = k]
    /\ UNCHANGED <<act, out, way, late, end, agent, log, hold, losses>>

GivesUp ==
    /\ MayGiveUp /\ end = "none" /\ end' = "stored"
    /\ UNCHANGED <<sent, kind, act, out, way, late, agent, log, hold, losses>>

\* Rule 6, and an end `now` that passes the orders before it.
Refuses(m) ==
    /\ Waits(m) /\ (end # "none" \/ (Old /\ kind[m] = "now"))
    /\ Settle({m}, "refused", "none")
    /\ UNCHANGED <<sent, kind, late, end, agent, log, hold, losses>>

Resends(m) ==
    /\ Old /\ kind[m] = "now" /\ out[m] = "refused" /\ end = "none"
    /\ kind' = IF Break = "OldAgain" THEN kind ELSE [kind EXCEPT ![m] = "message"]
    /\ act' = [act EXCEPT ![m] = "none"] /\ out' = [out EXCEPT ![m] = "none"]
    /\ UNCHANGED <<sent, way, late, end, agent, log, hold, losses>>

(* The turns *)

\* The turn's end is read, so the oldest open order goes in as a line. What the line's own steps
\* are is StreamLink.tla's.
Line(m) ==
    /\ m <= sent /\ end = "none" /\ ~runs /\ read = ended /\ turn < MaxTurns
    /\ ~(Old /\ kind[m] = "now")
    /\ act[m] = "none" \/ (Break = "LineToo" /\ act[m] = "hooked")
    /\ \A n \in 1..(m - 1) : ~Waits(n)
    /\ turn' = turn + 1 /\ runs' = TRUE
    /\ in' = [in EXCEPT ![m] = @ + 1] /\ went' = [went EXCEPT ![m] = turn + 1]
    /\ by' = [by EXCEPT ![m] = "line"]
    /\ fold' = fold \cup {m}
    /\ Settle({m}, "done", "line")
    /\ UNCHANGED <<sent, kind, late, end, ended, read, ft, told, names, hold, losses>>

\* A turn of the agent's own, which waits for no read. Enough turns are left for the messages.
OwnTurn ==
    /\ ~runs /\ end # "done"
    /\ turn + Cardinality({m \in Msgs : act[m] # "settled" \/ (Old /\ kind[m] = "now")}) < MaxTurns
    /\ turn' = turn + 1 /\ runs' = TRUE
    /\ UNCHANGED <<node, in, went, by, log, hold, losses>>

\* A held hook holds its turn, unless somebody interrupts it.
EndsTurn ==
    /\ runs /\ (MayCut \/ hold.st \in {"none", "written", "back"})
    /\ runs' = FALSE /\ ended' = turn
    /\ UNCHANGED <<node, turn, in, went, by, read, fold, ft, told, names, hold, losses>>

EndsRun ==
    /\ end = "stored" /\ \A m \in 1..sent : act[m] # "none"
    /\ end' = "done" /\ runs' = FALSE
    /\ UNCHANGED <<sent, kind, act, out, way, late, turn, in, went, by, log, hold, losses>>

\* The next result is that of each message in the fold that has none.
Given(r) ==
    [m \in Msgs |-> IF m \in fold /\ ft[m] = 0 /\ r > read THEN read + 1 ELSE ft[m]]

Reads ==
    /\ read < ended /\ read' = read + 1 /\ ft' = Given(ended)
    /\ UNCHANGED <<node, agent, ended, fold, told, names, hold, losses>>

\* Rule 5.
TellsTurn ==
    /\ told < read /\ (Hooked = {} \/ Break = "TellsEarly")
    /\ told' = told + 1
    /\ names' = [names EXCEPT ![told + 1] = {m \in fold : ft[m] = told + 1}]
    /\ UNCHANGED <<node, agent, ended, read, fold, ft, hold, losses>>

\* PassedOver.tla: a message whose outcome was not `done` turns up in the fold.
TellsLate(m) ==
    /\ out[m] \in {"refused", "unknown"} /\ m \in fold /\ m \notin late
    /\ late' = late \cup {m}
    /\ UNCHANGED <<sent, kind, act, out, way, end, agent, log, hold, losses>>

(* The hook *)

\* Rules 1 and 2. The first `now` orders, as many as fit.
Takes(ms) ==
    /\ runs /\ hold = NoHold /\ end = "none" /\ ~Old /\ Hooked = {}
    /\ ms # {} /\ \A m \in ms : Waits(m) /\ kind[m] = "now"
    /\ \A m \in ms, n \in Msgs : (n < m /\ Waits(n) /\ kind[n] = "now") => n \in ms
    /\ act' = IF Break = "NoMark" THEN act ELSE Set(act, ms, "hooked")
    /\ hold' = [st |-> "marked", ms |-> ms, turn |-> turn]
    /\ UNCHANGED <<sent, kind, out, way, late, end, agent, log, losses>>

Held == runs /\ turn = hold.turn

\* Rule 3.
Folds ==
    /\ hold.st = "marked" /\ Held
    /\ fold' = fold \cup hold.ms
    /\ IF Break = "FoldLags" THEN UNCHANGED <<read, ft>> ELSE read' = ended /\ ft' = Given(ended)
    /\ hold' = [hold EXCEPT !.st = "ready"]
    /\ UNCHANGED <<node, agent, ended, told, names, losses>>

Hands ==
    /\ hold.st = "ready" /\ hold' = [hold EXCEPT !.st = "handed"]
    /\ UNCHANGED <<node, agent, log, losses>>

Writes ==
    /\ hold.st = "handed" /\ Held
    /\ in' = [m \in Msgs |-> in[m] + IF m \in hold.ms THEN 1 ELSE 0]
    /\ went' = Set(went, hold.ms, turn) /\ by' = Set(by, hold.ms, "hook")
    /\ hold' = [hold EXCEPT !.st = "written"]
    /\ UNCHANGED <<node, turn, runs, log, losses>>

Written ==
    /\ hold.st = "written" /\ hold' = NoHold
    /\ Settle(hold.ms, "done", "hook")
    /\ UNCHANGED <<sent, kind, late, end, agent, log, losses>>

Forgets(ms) == fold' = fold \ ms /\ ft' = Set(ft, ms, 0)

\* Rule 4: it surely did not leave. Two commits, the fold's and then the node's.
GoesBack ==
    /\ hold.st \in {"marked", "ready"} /\ (MayCut \/ ~Held)
    /\ Forgets(hold.ms) /\ hold' = [hold EXCEPT !.st = "back"]
    /\ UNCHANGED <<node, agent, ended, read, told, names, losses>>

IsBack ==
    /\ hold.st = "back" /\ hold' = NoHold
    /\ act' = Set(act, hold.ms, "none")
    /\ UNCHANGED <<sent, kind, out, way, late, end, agent, log, losses>>

Unknown(ms) ==
    /\ IF Break = "KeepsFold" THEN UNCHANGED <<fold, ft>> ELSE Forgets(ms)
    /\ UNCHANGED <<sent, kind, late, end, agent, ended, read, told, names>>
    /\ IF Break = "UnsureBack"
         THEN act' = Set(act, ms, "none") /\ UNCHANGED <<out, way>>
         ELSE Settle(ms, "unknown", "none")

\* The request closed after the answer was handed on: it may be in or not.
Cut ==
    /\ hold.st \in {"handed", "written"} /\ (MayCut \/ (hold.st = "handed" /\ ~Held))
    /\ Unknown(hold.ms) /\ hold' = NoHold /\ UNCHANGED losses

Loses ==
    /\ hold.st # "none" /\ losses < MaxLosses
    /\ losses' = losses + 1 /\ hold' = NoHold
    /\ UNCHANGED <<node, agent, log>>

Deadline ==
    /\ Break # "NoDeadline" /\ Hooked # {} /\ hold = NoHold
    /\ Unknown(Hooked) /\ UNCHANGED <<hold, losses>>

Next ==
    \/ \E k \in {"now", "message"} : Stores(k)
    \/ GivesUp \/ OwnTurn \/ EndsTurn \/ EndsRun \/ Reads \/ TellsTurn
    \/ \E m \in Msgs : Refuses(m) \/ Resends(m) \/ Line(m) \/ TellsLate(m)
    \/ \E ms \in SUBSET Msgs : Takes(ms)
    \/ Folds \/ Hands \/ Writes \/ Written \/ GoesBack \/ IsBack \/ Cut \/ Loses \/ Deadline

\* Nothing makes an agent call a tool, a person interrupt it, or a settle get lost.
Fairness ==
    /\ WF_vars(EndsTurn) /\ WF_vars(EndsRun) /\ WF_vars(Reads) /\ WF_vars(TellsTurn)
    /\ \A m \in Msgs :
         WF_vars(Refuses(m)) /\ WF_vars(Resends(m)) /\ WF_vars(Line(m)) /\ WF_vars(TellsLate(m))
    /\ WF_vars(Folds) /\ WF_vars(Hands) /\ WF_vars(Writes) /\ WF_vars(Written)
    /\ WF_vars(GoesBack /\ ~Held) /\ WF_vars(IsBack) /\ WF_vars(Cut /\ ~Held) /\ WF_vars(Deadline)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK ==
    /\ sent \in 0..MaxMsgs /\ kind \in [Msgs -> {"now", "message"}]
    /\ act \in [Msgs -> {"none", "hooked", "settled"}]
    /\ out \in [Msgs -> {"none", "done", "refused", "unknown"}]
    /\ way \in [Msgs -> {"none", "hook", "line"}] /\ by \in [Msgs -> {"none", "hook", "line"}]
    /\ late \subseteq Msgs /\ end \in {"none", "stored", "done"}
    /\ turn \in 0..MaxTurns /\ runs \in BOOLEAN /\ told <= read /\ read <= ended /\ ended <= turn
    /\ in \in [Msgs -> 0..2] /\ went \in [Msgs -> 0..MaxTurns] /\ ft \in [Msgs -> 0..MaxTurns]
    /\ fold \subseteq Msgs /\ names \in [Turns -> SUBSET Msgs]
    /\ hold.st \in {"none", "marked", "ready", "handed", "written", "back"}
    /\ hold.ms \subseteq Msgs /\ losses \in 0..MaxLosses

OnceIn == \A m \in Msgs : in[m] <= 1

\* The word is true, and says the way that the text took.
WordIsTrue ==
    \A m \in Msgs : /\ out[m] = "done" => in[m] = 1 /\ way[m] = by[m]
                    /\ out[m] = "refused" => in[m] = 0
                    /\ m \in late => in[m] = 1

\* A turn's fact names a message only if it went into that turn ...
AnswerIsTrue == \A t \in Turns : \A m \in names[t] : in[m] = 1 /\ went[m] = t

\* ... and each one that is `done` and went into it.
AnswerIsThere ==
    \A m \in Msgs : (out[m] = "done" /\ went[m] <= told) => m \in names[went[m]]

\* Once the run is over, nothing goes in.
NoneAfterEnd == [][end = "done" => in' = in]_vars

\* Each order gets its outcome, and keeps it.
Settles == <>[](\A m \in 1..sent : out[m] # "none")

\* Each turn that ended with a result is told.
TurnIsTold == \A t \in Turns : (ended >= t) ~> (told >= t)

=============================================================================
