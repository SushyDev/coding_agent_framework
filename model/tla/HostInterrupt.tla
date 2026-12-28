--------------------------- MODULE HostInterrupt ---------------------------
(***************************************************************************)
(* A parent interrupts the turn of an agent on another host (F-891, 11d).  *)
(* The line that Claude Code reads names no turn, so the order names it    *)
(* and the node looks. The rules:                                          *)
(*                                                                         *)
(* 1. An order names the agent's run, the connection and the turn, by the  *)
(*    message that began it. That turn is also each turn that the agent    *)
(*    begins by itself while a command or a background subagent of that    *)
(*    message is open. The instance has one open order for a turn.         *)
(* 2. The node marks the act `begun`, in the order's connection. Then it   *)
(*    looks and writes in one step of `Stream`: it reads the log to its    *)
(*    end, looks, and writes one line. That step comes a few seconds after *)
(*    the mark at most, or never. One interrupt of an agent goes at a time.*)
(* 3. It writes no line, and refuses, when the process is gone, for        *)
(*    another connection, when the named turn does not run, while a        *)
(*    command or a subagent is open that is not the named message's (its   *)
(*    end begins a turn, and the line would end the subagent), and while a *)
(*    message waits that has no turn yet.                                  *)
(* 4. The outcome is what the log has. Claude Code answers the line's id,  *)
(*    also when it stops nothing. The turn that is open at the answer was  *)
(*    stopped if the user line of an interrupt came between the answer and *)
(*    the turn's result. The reason in the result does not tell, since a   *)
(*    Stop hook that stops a turn gives the same one.                      *)
(* 5. The word is `turn` for the named turn, `own_turn` for one that the   *)
(*    agent began by itself after it, `subagents` when the line stopped no *)
(*    turn and only ended background subagents, and `refused` only when it *)
(*    did neither. Each word but the last names the subagents that ended:  *)
(*    those that the log calls `stopped` between the line and its answer.  *)
(*    One that ended by itself just then is `completed`, and is not named. *)
(* 6. A line that may not have been written is never written later: the    *)
(*    turn may be another one by then. It is taken back, and exactly one   *)
(*    of the two holds: it is back, and the order is refused, or it was    *)
(*    written, and its answer comes. So a node that starts again knows.    *)
(* 7. A process that ends before the outcome is known: `unknown`.          *)
(* 8. The claim is freed by the word, or by the give-up of the host, which *)
(*    writes `unknown` in the same step. A word that comes later is only   *)
(*    logged.                                                              *)
(*                                                                         *)
(* The one gap, which rule 5 tells: the named turn ends between the look   *)
(* and the line, and the agent begins a turn by itself that no message has *)
(* to do with. The line stops that one, and ends what it began. It never   *)
(* stops a turn or a subagent of another message.                          *)
(*                                                                         *)
(* What was recorded of Claude Code, 2.1.322 and 2.1.354: it takes lines   *)
(* in order; an interrupt that finds no turn is answered and forgotten; a  *)
(* message that waits behind a stopped turn has its own turn next; a turn  *)
(* that is about to end may end by itself after the answer. A turn that is *)
(* open at the answer has its `init` in the log before it. Every           *)
(* interrupt ends the background subagents, also one that finds no turn;   *)
(* the log says so before the answer, and no turn follows. A background    *)
(* command lives on.                                                       *)
(*                                                                         *)
(* Models CodingAgentFramework.Sessions.Orders, Sessions.Node, Stream and  *)
(* Stream.Fold at the node, and Sessions.Hosts and Acts at the instance.   *)
(*                                                                         *)
(* What it abstracts. Orders and facts cross once: Link.tla. Each side     *)
(* sees a cut on its own: HostIdle.tla. An end that wins over the order is *)
(* a process that is gone. A later run has a pipe of its own: HostSeat.tla.*)
(*                                                                         *)
(* What it leaves out, by name. A permission that is asked is withdrawn,   *)
(* and its turn is stopped as any other. A subagent that the turn waits    *)
(* for ends with it. A compaction is stopped with its turn; a typed one    *)
(* has no `init` and no user line, and the look refuses it, since its      *)
(* message still waits. The connection may be cut between the mark and the *)
(* line, and another one be there: the look is what protects then. A       *)
(* message has one command or one subagent open at most. A subagent or a   *)
(* command that the agent stops by itself between the line and the answer  *)
(* would be named too. After an interrupt that only ended subagents the    *)
(* node waits up to `Stream`'s `wake:` for a turn that does not come:      *)
(* Remedies.tla.                                                           *)
(*                                                                         *)
(* Fairness: every step but a cut, a restart, a death, a give-up and new   *)
(* work. So Claude Code reads its lines. One that never does keeps the     *)
(* order open until its process ends or the host is given up.              *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    MaxMsgs,
    MaxAsks,
    MaxCuts,
    MaxOwn,      \* turns that the agent begins by itself, out of no message
    MaxWork,     \* commands and background subagents that turns leave open
    MayRestart,  \* a step of the node may be cut, by its restart or by a run with no answer
    MayDie,
    MayGiveUp,
    MayHook,     \* a Stop hook may stop a turn
    Break

Breaks == {
    "none",
    "NoLook",        \* the node writes the line whatever runs
    "OldLook",       \* it looks at what it read before
    "NoName",        \* it does not look at the connection
    "NoCommands",    \* it does not look at the commands of another message
    "NoWaiting",     \* it does not look at a message that waits
    "SecondLine",    \* it writes again a line that may not have been written
    "LateLine",      \* it writes later a line that was not written
    "NoSettle",      \* it refuses a line that may not have been written
    "AnswerIsDone",  \* the answer to the line's id is taken for the stop
    "ReasonAlone",   \* the reason is taken for the stop
    "HitRefused",    \* a stopped turn of the agent's own is told as a refusal
    "SubsRefused",   \* the end of subagents alone is told as a refusal
    "AnyNote",       \* each subagent that ended is named, however it ended
    "KeepsClaim"     \* the give-up does not free the claim
}

ASSUME /\ Break \in Breaks /\ {MaxMsgs, MaxAsks} \subseteq (Nat \ {0})
       /\ {MaxCuts, MaxOwn, MaxWork} \subseteq Nat
       /\ {MayRestart, MayDie, MayGiveUp, MayHook} \subseteq BOOLEAN

Msgs == 1..MaxMsgs
Asks == 1..MaxAsks
None == <<"none", 0>>

VARIABLES
    conn,     \* the connection's number
    \* Claude Code
    live,
    pipe,     \* the lines it has not read: <<"msg", m>> or <<"int", k>>
    queue,    \* the messages it read while a turn ran
    turn,     \* None, <<"msg", m>>, or <<"own", m>> of message m, 0 for of none
    phase,    \* "runs", "ends" (its text is finished) or "stops" (it was interrupted)
    began,    \* the messages that had their turn begin
    cmds,     \* what is open, by the message whose turn left it, 0 for of none
    subs,     \* those of cmds that are a background subagent at work
    woken,    \* those of cmds that ended, with no turn for it yet
    owns, works,
    \* the node
    sent,     \* the messages 1..sent were written
    seen,     \* what the node last read of the log
    act,      \* of each order: "none", "begun", "unsure", "written" or "settled"
    ans,      \* the turn open at the answer: <<>>, or <<turn>>
    res,      \* its result: <<>>, or <<reason, whether the user line came>>
    note,     \* the subagents that ended between the line and its answer: <<m, how>>
    said,     \* the node's word
    \* the instance
    asked,
    of,       \* the message whose turn the order names
    name,     \* the connection it names
    out,      \* the orders on their way
    back,     \* the words on their way
    claim,    \* of each message's turn: its open order, or 0
    word,     \* "none", "turn", "own_turn", "subagents", "refused" or "unknown"
    given,
    \* what only the properties read
    lines,    \* how many lines were written for the order
    hit,      \* the turn that it stopped
    ended,    \* the subagents that it ended
    stale,    \* an order was begun in another connection than its own
    blind     \* a line was written though the log said that the named turn does not run

cc == <<live, pipe, queue, turn, phase, began, cmds, subs, woken, owns, works>>
node == <<seen, act, ans, res, note, said>>
inst == <<asked, of, name, back, claim, word, given>>
seenOnly == <<hit, ended, stale, blind>>
vars == <<conn, cc, sent, node, inst, out, lines, seenOnly>>

View == [turn |-> turn, began |-> began, cmds |-> cmds]

Init ==
    /\ conn = 1 /\ live = TRUE /\ pipe = <<>> /\ queue = <<>> /\ turn = None /\ phase = "runs"
    /\ began = {} /\ cmds = {} /\ woken = {} /\ owns = 0 /\ works = 0 /\ sent = 0
    /\ subs = {} /\ seen = View /\ note = [k \in Asks |-> {}] /\ ended = [k \in Asks |-> {}]
    /\ act = [k \in Asks |-> "none"] /\ ans = [k \in Asks |-> <<>>] /\ res = [k \in Asks |-> <<>>]
    /\ said = [k \in Asks |-> "none"]
    /\ asked = 0 /\ of = [k \in Asks |-> 0] /\ name = [k \in Asks |-> 0]
    /\ out = <<>> /\ back = {} /\ claim = [m \in Msgs |-> 0] /\ word = [k \in Asks |-> "none"]
    /\ given = FALSE
    /\ lines = [k \in Asks |-> 0] /\ hit = [k \in Asks |-> None] /\ stale = FALSE
    /\ blind = FALSE

---------------------------------------------------------------------------
\* Claude Code.
Begins(t) == turn' = t /\ phase' = "runs"

\* A message that is read while a turn runs waits for its own turn.
ReadsMsg ==
    /\ live /\ pipe # <<>> /\ Head(pipe)[1] = "msg" /\ pipe' = Tail(pipe)
    /\ LET m == Head(pipe)[2] IN
       IF turn = None /\ queue = <<>>
         THEN Begins(<<"msg", m>>) /\ began' = began \cup {m} /\ queue' = queue
         ELSE queue' = Append(queue, m) /\ UNCHANGED <<turn, phase, began>>
    /\ UNCHANGED <<conn, live, cmds, subs, woken, owns, works, sent, node, inst, out, lines,
                   seenOnly>>

\* What the log says of subagents that end, for each order whose answer is not there yet.
Notes(ms, how) ==
    note' = [k \in Asks |-> IF act[k] \in {"unsure", "written"} /\ ans[k] = <<>>
                              THEN note[k] \cup {<<m, how>> : m \in ms} ELSE note[k]]

\* A turn whose text is finished is stopped, or ends by itself after the answer. The background
\* subagents end in each case.
ReadsInt ==
    /\ live /\ pipe # <<>> /\ Head(pipe)[1] = "int" /\ pipe' = Tail(pipe)
    /\ LET k == Head(pipe)[2] IN
       /\ ans' = [ans EXCEPT ![k] = <<turn>>]
       /\ ended' = [ended EXCEPT ![k] = @ \cup subs]
       /\ \/ /\ turn # None /\ phase # "stops"
             /\ phase' = "stops" /\ hit' = [hit EXCEPT ![k] = turn]
          \/ /\ turn = None \/ phase # "runs"
             /\ UNCHANGED <<phase, hit>>
    /\ Notes(subs, "stopped") /\ subs' = {} /\ cmds' = cmds \ subs
    /\ UNCHANGED <<conn, live, queue, turn, began, woken, owns, works, sent, seen, act, res, said,
                   inst, out, lines, stale, blind>>

TurnFinishes ==
    /\ live /\ turn # None /\ phase = "runs" /\ phase' = "ends"
    /\ UNCHANGED <<conn, live, pipe, queue, turn, began, cmds, subs, woken, owns, works, sent, node,
                   inst, out, lines, seenOnly>>

\* What the log may have of a turn's end, as it was recorded.
Results(stopped) ==
    IF stopped THEN {<<"aborted", TRUE>>, <<"hook", TRUE>>}
    ELSE {<<"completed", FALSE>>} \cup IF MayHook THEN {<<"hook", FALSE>>} ELSE {}

\* The result is in the log. Each order whose answer found this turn open has it.
TurnEnds ==
    /\ live /\ turn # None /\ phase # "runs"
    /\ \E r \in Results(phase = "stops") :
         res' = [k \in Asks |-> IF ans[k] = <<turn>> /\ res[k] = <<>> THEN r ELSE res[k]]
    /\ IF queue # <<>>
         THEN Begins(<<"msg", Head(queue)>>) /\ queue' = Tail(queue)
              /\ began' = began \cup {Head(queue)}
         ELSE turn' = None /\ phase' = "runs" /\ UNCHANGED <<queue, began>>
    /\ UNCHANGED <<conn, live, pipe, cmds, subs, woken, owns, works, sent, seen, act, ans, note,
                   said, inst, out, lines, seenOnly>>

\* A turn leaves a command or a background subagent open. Its end begins a turn of the same message,
\* once none runs.
Opens ==
    /\ live /\ turn # None /\ phase = "runs" /\ works < MaxWork
    /\ turn[2] \notin cmds /\ cmds' = cmds \cup {turn[2]} /\ works' = works + 1
    /\ subs' \in {subs, subs \cup {turn[2]}}
    /\ UNCHANGED <<conn, live, pipe, queue, turn, phase, began, woken, owns, sent, node, inst, out,
                   lines, seenOnly>>
CommandEnds ==
    /\ live /\ \E m \in cmds : m \notin woken \cup subs /\ woken' = woken \cup {m}
    /\ UNCHANGED <<conn, live, pipe, queue, turn, phase, began, cmds, subs, owns, works, sent, node,
                   inst, out, lines, seenOnly>>
SubagentEnds ==
    /\ live /\ \E m \in subs : /\ subs' = subs \ {m} /\ woken' = woken \cup {m}
                               /\ Notes({m}, "completed")
    /\ UNCHANGED <<conn, live, pipe, queue, turn, phase, began, cmds, owns, works, sent, seen, act,
                   ans, res, said, inst, out, lines, seenOnly>>
Wakes ==
    /\ live /\ turn = None
    /\ \E m \in woken : /\ Begins(<<"own", m>>)
                        /\ woken' = woken \ {m} /\ cmds' = cmds \ {m}
    /\ UNCHANGED <<conn, live, pipe, queue, began, subs, owns, works, sent, node, inst, out, lines,
                   seenOnly>>

\* A turn for a reason of its own. It counts as one of a message that has something open (rule 1),
\* else it is one that no message has to do with.
OwnTurn ==
    /\ live /\ turn = None /\ owns < MaxOwn /\ owns' = owns + 1
    /\ \E m \in IF cmds = {} THEN {0} ELSE cmds : Begins(<<"own", m>>)
    /\ UNCHANGED <<conn, live, pipe, queue, began, cmds, subs, woken, works, sent, node, inst, out,
                   lines, seenOnly>>

Dies ==
    /\ MayDie /\ live /\ live' = FALSE /\ pipe' = <<>> /\ queue' = <<>> /\ turn' = None
    /\ phase' = "runs" /\ cmds' = {} /\ subs' = {} /\ woken' = {}
    /\ UNCHANGED <<conn, began, owns, works, sent, node, inst, out, lines, seenOnly>>

---------------------------------------------------------------------------
\* The node.
Cut == /\ conn <= MaxCuts /\ conn' = conn + 1
       /\ UNCHANGED <<cc, sent, node, inst, out, lines, seenOnly>>

Reads == /\ seen # View /\ seen' = View
         /\ UNCHANGED <<conn, cc, sent, act, ans, res, note, said, inst, out, lines, seenOnly>>

Waiting(view) == (1..sent) \ view.began # {}

\* A message's line is written once the node reads that no turn runs and no message waits.
WritesMsg ==
    /\ live /\ sent < MaxMsgs /\ seen.turn = None /\ ~Waiting(seen)
    /\ sent' = sent + 1 /\ pipe' = Append(pipe, <<"msg", sent + 1>>)
    /\ UNCHANGED <<conn, live, queue, turn, phase, began, cmds, subs, woken, owns, works, node,
                   inst, out, lines, seenOnly>>

Line(k) == pipe' = Append(pipe, <<"int", k>>) /\ lines' = [lines EXCEPT ![k] = @ + 1]
Tells(k, w) == /\ act' = [act EXCEPT ![k] = "settled"] /\ said' = [said EXCEPT ![k] = w]
               /\ back' = back \cup {<<k, w>>}

\* Rule 2, the mark. The connection is looked at in its transaction.
Marks ==
    /\ out # <<>> /\ out' = Tail(out)
    /\ LET k == Head(out) IN
       IF name[k] = conn \/ Break = "NoName"
         THEN /\ act' = [act EXCEPT ![k] = "begun"] /\ stale' = (stale \/ name[k] # conn)
              /\ UNCHANGED <<said, back>>
         ELSE Tells(k, "refused") /\ UNCHANGED stale
    /\ UNCHANGED <<conn, cc, sent, seen, ans, res, note, asked, of, name, claim, word, given, lines,
                   hit, ended, blind>>

\* Rule 3.
Goes(k, view) ==
    /\ live
    /\ \/ Break = "NoLook"
       \/ /\ view.turn # None /\ view.turn[2] = of[k]
          /\ view.cmds \subseteq {of[k]} \/ Break = "NoCommands"
          /\ ~Waiting(view) \/ Break = "NoWaiting"

Blind(k) == blind' = (blind \/ turn = None \/ turn[2] # of[k])
Looks(k) ==
    /\ act[k] = "begun" /\ \A j \in Asks : act[j] \notin {"unsure", "written"}
    /\ seen' = IF Break = "OldLook" THEN seen ELSE View
    /\ IF Goes(k, seen')
         THEN /\ \/ Line(k) /\ Blind(k) /\ act' = [act EXCEPT ![k] = "written"]
                 \/ /\ MayRestart /\ act' = [act EXCEPT ![k] = "unsure"]
                    /\ (Line(k) /\ Blind(k)) \/ UNCHANGED <<pipe, lines, blind>>
              /\ UNCHANGED <<said, back>>
         ELSE Tells(k, "refused") /\ UNCHANGED <<pipe, lines, blind>>
    /\ UNCHANGED <<conn, live, queue, turn, phase, began, cmds, subs, woken, owns, works, sent, ans,
                   res, note, asked, of, name, out, claim, word, given, hit, ended, stale>>

\* The step comes too late after its mark, so it does nothing.
IsLate(k) ==
    /\ MayRestart /\ act[k] = "begun" /\ Tells(k, "refused")
    /\ UNCHANGED <<conn, cc, sent, seen, ans, res, note, asked, of, name, out, claim, word, given,
                   lines, seenOnly>>

\* Rule 6.
TakesBack(k) ==
    /\ act[k] = "unsure"
    /\ \/ /\ (lines[k] = 0 /\ Break # "LateLine") \/ Break = "NoSettle"
          /\ Tells(k, "refused") /\ UNCHANGED <<pipe, lines, blind>>
       \/ /\ lines[k] # 0 /\ Break \notin {"SecondLine", "NoSettle"}
          /\ act' = [act EXCEPT ![k] = "written"] /\ UNCHANGED <<pipe, lines, blind, said, back>>
       \/ /\ live /\ \/ lines[k] # 0 /\ Break = "SecondLine"
                     \/ lines[k] = 0 /\ Break = "LateLine"
          /\ Line(k) /\ Blind(k) /\ act' = [act EXCEPT ![k] = "written"] /\ UNCHANGED <<said, back>>
    /\ UNCHANGED <<conn, live, queue, turn, phase, began, cmds, subs, woken, owns, works, sent,
                   seen, ans, res, note, asked, of, name, out, claim, word, given, hit, ended,
                   stale>>

\* Rule 4.
Stopped(k) ==
    /\ res[k] # <<>>
    /\ IF Break = "ReasonAlone" THEN res[k][1] # "completed" ELSE res[k][2]
\* The subagents that the word names (rule 5).
Names(k) == {m \in 0..MaxMsgs : \/ <<m, "stopped">> \in note[k]
                                \/ Break = "AnyNote" /\ <<m, "completed">> \in note[k]}
Word(k) ==
    IF Break = "AnswerIsDone" THEN "turn"
    ELSE IF ~Stopped(k)
      THEN IF Names(k) = {} \/ Break = "SubsRefused" THEN "refused" ELSE "subagents"
    ELSE IF ans[k][1][2] = of[k] THEN "turn"
    ELSE IF Break = "HitRefused" THEN "refused" ELSE "own_turn"

Settles(k) ==
    /\ act[k] = "written" /\ ans[k] # <<>>
    /\ ans[k] = <<None>> \/ res[k] # <<>> \/ Break = "AnswerIsDone"
    /\ Tells(k, Word(k))
    /\ UNCHANGED <<conn, cc, sent, seen, ans, res, note, asked, of, name, out, claim, word,
                   given, lines, seenOnly>>

\* Rule 7.
SettlesGone(k) ==
    /\ act[k] \in {"unsure", "written"} /\ ~live /\ ans[k] # <<None>> /\ res[k] = <<>>
    /\ Tells(k, "unknown")
    /\ UNCHANGED <<conn, cc, sent, seen, ans, res, note, asked, of, name, out, claim, word,
                   given, lines, seenOnly>>

---------------------------------------------------------------------------
\* The instance. It names any message that was written: the node looks.
Ask(m) ==
    /\ m <= sent /\ asked < MaxAsks /\ claim[m] = 0
    /\ asked' = asked + 1 /\ claim' = [claim EXCEPT ![m] = asked + 1]
    /\ of' = [of EXCEPT ![asked + 1] = m] /\ name' = [name EXCEPT ![asked + 1] = conn]
    /\ out' = Append(out, asked + 1)
    /\ UNCHANGED <<conn, cc, sent, node, back, word, given, lines, seenOnly>>

\* Rule 8. A word after the give-up changes nothing: it is logged.
Hears ==
    /\ \E f \in back :
         /\ back' = back \ {f}
         /\ IF word[f[1]] = "none"
              THEN /\ word' = [word EXCEPT ![f[1]] = f[2]]
                   /\ claim' = [claim EXCEPT ![of[f[1]]] = 0]
              ELSE UNCHANGED <<word, claim>>
    /\ UNCHANGED <<conn, cc, sent, node, asked, of, name, given, out, lines, seenOnly>>

GiveUp ==
    /\ MayGiveUp /\ ~given /\ given' = TRUE
    /\ word' = [k \in Asks |-> IF k <= asked /\ word[k] = "none" THEN "unknown" ELSE word[k]]
    /\ claim' = IF Break = "KeepsClaim" THEN claim ELSE [m \in Msgs |-> 0]
    /\ UNCHANGED <<conn, cc, sent, node, asked, of, name, out, back, lines, seenOnly>>

---------------------------------------------------------------------------
Next == \/ ReadsMsg \/ ReadsInt \/ TurnFinishes \/ TurnEnds \/ Opens \/ CommandEnds \/ Wakes
        \/ SubagentEnds
        \/ OwnTurn \/ Dies \/ Cut \/ Reads \/ WritesMsg \/ Marks \/ Hears \/ GiveUp
        \/ \E k \in Asks : Looks(k) \/ IsLate(k) \/ TakesBack(k) \/ Settles(k) \/ SettlesGone(k)
        \/ \E m \in Msgs : Ask(m)

Spec == /\ Init /\ [][Next]_vars
        /\ WF_vars(ReadsMsg) /\ WF_vars(ReadsInt) /\ WF_vars(TurnFinishes) /\ WF_vars(TurnEnds)
        /\ WF_vars(Reads) /\ WF_vars(Marks) /\ WF_vars(Hears)
        /\ \A k \in Asks : /\ WF_vars(Looks(k)) /\ WF_vars(TakesBack(k))
                           /\ WF_vars(Settles(k)) /\ WF_vars(SettlesGone(k))

---------------------------------------------------------------------------
Turns == {None} \cup ({"msg"} \X Msgs) \cup ({"own"} \X (0..MaxMsgs))
Words == {"none", "turn", "own_turn", "subagents", "refused", "unknown"}
TypeOK == /\ conn \in 1..(MaxCuts + 1) /\ turn \in Turns /\ phase \in {"runs", "ends", "stops"}
          /\ began \subseteq 1..sent /\ woken \subseteq cmds /\ cmds \subseteq 0..MaxMsgs
          /\ subs \subseteq cmds \ woken /\ ended \in [Asks -> SUBSET (0..MaxMsgs)]
          /\ sent \in 0..MaxMsgs /\ asked \in 0..MaxAsks
          /\ act \in [Asks -> {"none", "begun", "unsure", "written", "settled"}]
          /\ hit \in [Asks -> Turns]
          /\ word \in [Asks -> Words] /\ said \in [Asks -> Words]
          /\ claim \in [Msgs -> 0..MaxAsks]
          /\ {live, given, stale, blind} \subseteq BOOLEAN

\* No turn of a message that the order does not name is stopped, and no subagent of one is ended.
OnlyTheGap ==
    \A k \in Asks : /\ hit[k] = None \/ hit[k][2] = of[k] \/ hit[k] = <<"own", 0>>
                    /\ ended[k] \subseteq {0, of[k]}

OneLine == \A k \in Asks : lines[k] <= 1

\* No order is begun in another connection than its own.
InItsConnection == ~stale

\* When the line is written, the named turn runs.
LooksFirst == ~blind

\* The node's word, also after it was told. `unknown` promises nothing.
WordIsTrue ==
    \A k \in Asks :
      /\ said[k] = "turn" => hit[k] # None /\ hit[k][2] = of[k]
      /\ said[k] = "own_turn" => hit[k] = <<"own", 0>>
      /\ said[k] = "subagents" => hit[k] = None /\ Names(k) # {}
      /\ said[k] = "refused" => hit[k] = None /\ ended[k] = {}

\* Each subagent that the line ended is named, and none that ended by itself.
NamesAreTrue ==
    \A k \in Asks : said[k] \in {"turn", "own_turn", "subagents"} => Names(k) = ended[k]

\* The instance's word is the node's, or `unknown` after the give-up.
WordIsHis == \A k \in Asks : word[k] \in {"none", said[k]} \/ (given /\ word[k] = "unknown")

\* A claim is held only by an order with no word.
ClaimIsFreed == \A m \in Msgs : claim[m] # 0 => word[claim[m]] = "none"

\* Each message that was written has its turn, whatever was stopped before it.
MessageHasTurn == \A m \in Msgs : (sent >= m) ~> (m \in began \/ ~live)

OrderSettles == \A k \in Asks : (asked >= k) ~> (word[k] # "none")

\* Not true: the gap is there. A configuration shows it.
NoGap == \A k \in Asks : hit[k] # <<"own", 0>>
=============================================================================
