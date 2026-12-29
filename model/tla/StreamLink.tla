----------------------------- MODULE StreamLink -----------------------------
(***************************************************************************)
(* A headless delegate on another host (F-891, unit 4): Stream.tla, where  *)
(* each message and the end come as orders over the link, and the node     *)
(* tells what became of them. The rules:                                   *)
(*                                                                         *)
(* 1. The node marks an order begun, then acts. It begins a message once   *)
(*    each order before it left the line and the turn has ended. A message *)
(*    leaves the line once its line is claimed.                            *)
(* 2. Each order gets one outcome. `done`: the evidence says so.           *)
(*    `refused`: it did not go in and never will. `unknown`: neither.      *)
(* 3. A line that no feeder claimed is `refused` once none can claim it:   *)
(*    its process is gone, or the node took its file back. A claimed line  *)
(*    whose process is gone is `unknown`, unless the log or the transcript *)
(*    has it.                                                              *)
(* 4. After a loss of power only evidence that is there counts. A file     *)
(*    still in the spool proves nothing: its removal may be what was lost. *)
(* 5. An end `after` waits for the outcome of each message before it. An   *)
(*    end `now` waits for none: it refuses each message that is not begun, *)
(*    and takes back each line that is not claimed, by a rename. A rename  *)
(*    that finds no file leaves that line to its evidence.                 *)
(*    A claim is a command with two steps: it opens the file, then removes *)
(*    it. Only one of its remove and a rename finds the file, and it       *)
(*    writes only if its remove did.                                       *)
(* 6. The report of each turn is told before `gone`, and `gone` only once  *)
(*    the log is read to its end and each message begun has its outcome.   *)
(*                                                                         *)
(* Models CodingAgentFramework.Sessions.Node, .Orders and .Facts, over     *)
(* CodingAgentFramework.Stream and Stream.Spool (Stream.tla) and           *)
(* CodingAgentFramework.Link.Node (Link.tla).                              *)
(*                                                                         *)
(* It extends Stream.tla and changes nothing in it. A step here is one of  *)
(* Stream's that `Follows` allows, or a step of the node. Message m of     *)
(* Stream is order m, and the last order is the end. Mailbox's row of a    *)
(* message is here the node's: it is stored once the order is begun.       *)
(*                                                                         *)
(* What it abstracts. That each order and fact crosses once and in turn is *)
(* Link.tla's. So an order comes at any time after the one before it, and  *)
(* a cut is a long wait. The first message, which its start carries, is    *)
(* StartLink.tla's. No resume: what is written again after one is the      *)
(* instance's (Link.tla, rule 9). A loss of power takes any part of the    *)
(* transcript, of the log past the offset and of the renames in the spool. *)
(* It may also take a part of the log that was read, which is left out: it *)
(* matters only to a resume.                                               *)
(*                                                                         *)
(* Fairness: Stream's, the node's steps, and that each order comes. With   *)
(* `Hangs` the agent need not read its input or end its turn.              *)
(*                                                                         *)
(* LinkBreak: "none" is the design. Every other value removes one rule and *)
(* has a Break_StreamLink_<value>.cfg that TLC must fail.                  *)
(***************************************************************************)
EXTENDS Stream

CONSTANTS
    How,       \* the end's order says "after" (after_messages) or "now"
    Hangs,     \* the agent may stop reading and never end its turn
    MaxOffs,   \* losses of power
    LinkBreak  \* "none", or the rule removed (see LinkBreaks)

LinkBreaks == {
    "none",
    "HandsAgain",    \* after a restart a claimed line is written again
    "ClaimedIsBack", \* a claimed line with no evidence is refused
    "DarkIsBack",    \* after a loss of power, a file in the spool says that its line did not go in
    "NoTakeBack",    \* an end refuses a line that is not claimed, and leaves its file
    "WritesAnyway",  \* a claim writes its line although its remove found no file
    "EndWaits",      \* an end `now` waits for the outcome of each message before it
    "PassedSilent",  \* a message that an end passed gets no outcome
    "GoneFirst"      \* `gone` is told once the process is gone, its log unread
}

ASSUME How \in {"after", "now"} /\ Hangs \in BOOLEAN /\ MaxOffs \in Nat
ASSUME LinkBreak \in LinkBreaks /\ MaxResumes = 0

VARIABLES
    inbox,    \* table: the orders stored, 1..inbox
    did,      \* table: o -> "none" or "begun"
    out,      \* table: o -> "none", or its outcome
    back,     \* disk: the messages whose spool file the node took back
    told,     \* table: the turns told
    goneTold, \* table: `gone` is told
    dark,     \* table: the orders begun under a boot that a loss of power ended
    offs,     \* the losses so far
    opened    \* the messages whose file a claim command has open and has not removed

linkVars == <<inbox, did, out, back, told, goneTold, dark, offs, opened>>
lvars == <<vars, linkVars>>

End == MaxMsgs + 1
Orders == 1..End

LInit ==
    /\ Init
    /\ inbox = 0 /\ did = [o \in Orders |-> "none"] /\ out = [o \in Orders |-> "none"]
    /\ back = {} /\ told = 0 /\ goneTold = FALSE /\ dark = {} /\ offs = 0
    /\ opened = {}

Results(n) == Cardinality({i \in 1..n : log[i].k = "result"})
Claimed(m) == \E g \in Gens : spool[<<m, g>>] = "claimed"
\* An end that passes the messages before it is stored.
Passed == How = "now" /\ inbox = End
\* The process is gone, and all it said is read.
Over == (gone \/ Unseen) /\ offset = Len(log) /\ reading = 0
Left(o) == out[o] # "none" \/ (o \in Msgs /\ Writing(o) /\ Claimed(o))

-----------------------------------------------------------------------------
(* Stream's steps, as the node's orders allow them *)

Follows ==
    /\ UNCHANGED linkVars
    /\ \A m \in Msgs :
         \* Its row is stored, and its line marked, for an order in hand only.
         /\ row[m].st # row'[m].st /\ row'[m].st \in {"due", "sending"} /\ ~row'[m].again
              => did[m] = "begun" /\ out[m] = "none"
         \* Stream's Claim is one step; here it is Opens and Removes.
         /\ \A g \in Gens : spool'[<<m, g>>] = spool[<<m, g>>]
    \* The turn's fact stands for the delivery of the report (TellTurn).
    /\ ~(report = "ready" /\ report' = "delivered")
    /\ ending = "none" /\ ending' = "marked" => How = "after" /\ did[End] = "begun"

F(A) == A /\ Follows

-----------------------------------------------------------------------------
(* The node *)

Arrives ==
    /\ up /\ inbox < End /\ inbox' = inbox + 1
    /\ UNCHANGED <<vars, did, out, back, told, goneTold, dark, offs, opened>>

BeginsMsg(m) ==
    /\ up /\ m <= inbox /\ did[m] = "none" /\ out[m] = "none"
    /\ \A p \in 1..(m - 1) : Left(p)
    /\ idle /\ ~Over /\ ~Passed
    /\ did' = [did EXCEPT ![m] = "begun"]
    /\ UNCHANGED <<vars, inbox, out, back, told, goneTold, dark, offs, opened>>

\* The line's file can't be written. The mark is undone, and the node settles the order as
\* refused: the message leaves no row, and what comes behind it goes on. With no turn here
\* yet, the last report is that of the start's own turn, which was told. A node that ends
\* between the two takes the step without this answer (F(Next)), and writes the line again.
RefusesWrite(m) ==
    /\ out[m] = "none"
    /\ WriteFailsTo(m, [row[m] EXCEPT !.st = "ended", !.via = "none"],
                    IF undo.report = "none" THEN "delivered" ELSE undo.report)
    /\ out' = [out EXCEPT ![m] = "refused"]
    /\ UNCHANGED <<inbox, did, back, told, goneTold, dark, offs, opened>>

\* Stream's Claim, in two steps. The node starts the command, which opens the file.
\* A node that restarts may start a second one. Of two, one alone removes the file.
Opens(m) ==
    /\ up /\ Writing(m) /\ spool[Line(m)] = "none" /\ m \notin back
    /\ opened' = opened \cup {m} /\ mine' = mine \cup {Line(m)} /\ hand' = hand \ {m}
    /\ undo' = Cleared
    /\ UNCHANGED <<cc, disk, up, restarts, resumes, offset, idle, seen, gone, row, gen, hold,
                   report, ending, reading, wmem, begun, telling, ghosts>>
    /\ UNCHANGED <<inbox, did, out, back, told, goneTold, dark, offs>>

\* It removes the file, whether or not the node still runs. That is the claim.
Removes(m) ==
    /\ m \in opened /\ m \notin back /\ Marked(resumes) /\ opened' = opened \ {m}
    /\ spool' = [spool EXCEPT ![Line(m)] = "claimed"]
    /\ cat' = [cat EXCEPT ![Line(m)] = "running"]
    /\ cfifo' = [cfifo EXCEPT ![Line(m)] = resumes]
    /\ UNCHANGED <<cc, aspool, fw, ghosts, inbox, did, out, back, told, goneTold, dark, offs>>

\* The rename came between the two, so there is nothing to remove, and it ends.
RemoveFails(m) ==
    /\ m \in opened /\ m \in back /\ opened' = opened \ {m}
    /\ cat' = IF LinkBreak = "WritesAnyway" THEN [cat EXCEPT ![Line(m)] = "running"] ELSE cat
    /\ UNCHANGED <<cc, spool, cfifo, aspool, fw, ghosts>>
    /\ UNCHANGED <<inbox, did, out, back, told, goneTold, dark, offs>>

\* The rename that takes a line's file back. It finds the file only while no feeder claimed it.
TakesBack(m) ==
    /\ up /\ Passed /\ out[m] = "none" /\ m \notin back
    /\ Writing(m) /\ ~Claimed(m) /\ LinkBreak # "NoTakeBack"
    /\ back' = back \union {m}
    /\ UNCHANGED <<vars, inbox, did, out, told, goneTold, dark, offs, opened>>

\* What a message's rows and files say, or "none" while they do not say it yet.
Judged(m) ==
    IF row[m].st = "delivered" THEN "done"
    ELSE IF m \in back /\ m \notin dark THEN "refused"
    ELSE IF did[m] = "none"
      THEN IF Passed /\ LinkBreak = "PassedSilent" THEN "none"
           ELSE IF Passed \/ Over THEN "refused" ELSE "none"
    ELSE IF LinkBreak = "NoTakeBack" /\ Passed /\ Writing(m) /\ ~Claimed(m) THEN "refused"
    ELSE IF ~Over \/ Writing(m) THEN "none"
    ELSE IF ~Undelivered(m) THEN "refused" \* it was never marked, and the mark is a synced row
    ELSE IF m \in dark THEN IF LinkBreak = "DarkIsBack" /\ ~Claimed(m) THEN "refused" ELSE "unknown"
    ELSE IF Claimed(m) /\ LinkBreak # "ClaimedIsBack" THEN "unknown"
    ELSE "refused"

SettlesMsg(m) ==
    /\ up /\ m <= inbox /\ out[m] = "none" /\ Judged(m) # "none"
    /\ out' = [out EXCEPT ![m] = Judged(m)]
    /\ UNCHANGED <<vars, inbox, did, back, told, goneTold, dark, offs, opened>>

BeginsEnd ==
    /\ up /\ inbox = End /\ did[End] = "none"
    /\ \A m \in Msgs :
         IF How = "now" /\ LinkBreak # "EndWaits" THEN Left(m) \/ LinkBreak = "PassedSilent"
                                                  ELSE out[m] # "none"
    /\ did' = [did EXCEPT ![End] = "begun"]
    /\ UNCHANGED <<vars, inbox, out, back, told, goneTold, dark, offs, opened>>

\* An end `now` ends the process by its record, whatever it does.
Kills == up /\ How = "now" /\ did[End] = "begun" /\ F(Exit)

SettlesEnd ==
    /\ up /\ did[End] = "begun" /\ out[End] = "none" /\ ~alive
    /\ out' = [out EXCEPT ![End] = "done"]
    /\ UNCHANGED <<vars, inbox, did, back, told, goneTold, dark, offs, opened>>

\* The facts of the turns read so far, one commit with the mark that they are told.
TellsTurn ==
    /\ up /\ ~goneTold /\ told < Results(offset)
    /\ told' = Results(offset)
    /\ report' = IF report = "ready" THEN "delivered" ELSE report
    /\ UNCHANGED <<cc, disk, up, restarts, resumes, offset, idle, seen, gone, row, gen, hold, ending,
                   reading, mine, wmem, begun, undo, telling, hand, ghosts>>
    /\ UNCHANGED <<inbox, did, out, back, goneTold, dark, offs, opened>>

TellsGone ==
    /\ up /\ ~goneTold /\ ~alive
    /\ \/ LinkBreak = "GoneFirst"
       \/ /\ Over /\ told = Results(offset)
          /\ \A m \in Msgs : did[m] = "begun" => out[m] # "none"
    /\ goneTold' = TRUE
    /\ UNCHANGED <<vars, inbox, did, out, back, told, dark, offs, opened>>

\* The host loses its power. The rows are synced, and nothing else is.
PowerOff ==
    /\ offs < MaxOffs /\ offs' = offs + 1
    /\ Die /\ up' = FALSE
    /\ \E n \in offset..Len(log) :
         log' = SubSeq(log, 1, n) /\ handled' = SubSeq(handled, 1, n)
    /\ \E lost \in SUBSET heard : heard' = heard \ lost
    /\ \E lost \in SUBSET {l \in Lines : spool[l] = "claimed"} :
         spool' = [l \in Lines |-> IF l \in lost THEN "none" ELSE spool[l]]
    /\ cat' = [l \in Lines |-> IF cat[l] = "none" THEN "none" ELSE "done"]
    /\ back' \in {back, {}}
    /\ dark' = dark \union {o \in Orders : did[o] = "begun" /\ out[o] = "none"}
    /\ reading' = 0 /\ mine' = {} /\ wmem' = <<0, 0>> /\ begun' = {} /\ telling' = FALSE
    /\ hand' = {} /\ opened' = {} /\ undo' = Cleared
    /\ UNCHANGED <<lives, fifos, turn, turns, ansTaken, cfifo, aspool, restarts, resumes, offset, idle, seen,
                   gone, row, gen, hold, report, ending, written, awritten, partialRead, malformed,
                   dwrong, wrong, endCut, endEarly, endLost, joined, inbox, did, out, told, goneTold>>

\* Under HandsAgain: the node reads that the order is begun, and not that its line went in.
ForgetsClaim(m) ==
    /\ LinkBreak = "HandsAgain" /\ up /\ did[m] = "begun" /\ out[m] = "none" /\ Writing(m)
    /\ spool[Line(m)] = "claimed" /\ Line(m) \notin mine
    /\ spool' = [spool EXCEPT ![Line(m)] = "none"]
    /\ UNCHANGED <<cc, cat, cfifo, aspool, fw, ghosts, linkVars>>

-----------------------------------------------------------------------------

LNext ==
    \/ F(Next) \/ Arrives \/ BeginsEnd \/ Kills \/ SettlesEnd \/ TellsTurn \/ TellsGone \/ PowerOff
    \/ \E m \in Msgs : BeginsMsg(m) \/ TakesBack(m) \/ SettlesMsg(m) \/ ForgetsClaim(m)
                       \/ Opens(m) \/ Removes(m) \/ RemoveFails(m) \/ RefusesWrite(m)

LFairness ==
    /\ WF_lvars(F(FrameworkStarts)) /\ WF_lvars(F(Read)) /\ WF_lvars(F(EventWritten))
    /\ WF_lvars(F(LiveSeen)) /\ WF_lvars(F(HeldTold)) /\ WF_lvars(F(ExitSeen))
    /\ WF_lvars(F(MsgStored)) /\ WF_lvars(F(EndMarked)) /\ WF_lvars(F(EndClaimed))
    /\ WF_lvars(F(PipeOpens))
    /\ \A l \in Lines : WF_lvars(F(CatBegins(l))) /\ WF_lvars(F(CatEnds(l)))
    /\ \A m \in Msgs : /\ WF_lvars(F(Mark(m)))
                       /\ WF_lvars(Opens(m)) /\ WF_lvars(Removes(m)) /\ WF_lvars(RemoveFails(m))
                       /\ WF_lvars(BeginsMsg(m)) /\ WF_lvars(TakesBack(m)) /\ WF_lvars(SettlesMsg(m))
    /\ WF_lvars(Arrives) /\ WF_lvars(BeginsEnd) /\ WF_lvars(Kills) /\ WF_lvars(SettlesEnd)
    /\ WF_lvars(TellsTurn) /\ WF_lvars(TellsGone)
    /\ ~Hangs => /\ WF_lvars(F(TakeMsg)) /\ WF_lvars(F(TurnEnds)) /\ WF_lvars(F(TakeEnd))

LSpec == LInit /\ [][LNext]_lvars /\ LFairness

-----------------------------------------------------------------------------
(* What must hold *)

LTypeOK ==
    /\ TypeOK
    /\ inbox \in 0..End /\ did \in [Orders -> {"none", "begun"}]
    /\ out \in [Orders -> {"none", "done", "refused", "unknown"}]
    /\ back \subseteq Msgs /\ dark \subseteq Orders /\ goneTold \in BOOLEAN /\ offs \in 0..MaxOffs
    /\ opened \subseteq Msgs

\* `done` is said only of a message the agent took.
DoneIsTrue == \A m \in Msgs : out[m] = "done" => turns[m] = 1

\* `refused` is said only of a message that did not go in, and it never does later.
RefusedIsTrue == \A m \in Msgs : out[m] = "refused" => \A g \in Gens : written[<<m, g>>] = 0

\* The end is `done` only once the process is gone.
EndIsTrue == out[End] = "done" => ~alive

\* `gone` comes after the report of the last turn.
GoneAfterReport == goneTold => told >= Results(Len(log))

\* An order has one outcome.
OneOutcome == [][\A o \in Orders : out[o] # "none" => out'[o] = out[o]]_lvars

\* The sender of each message learns what became of it.
SenderKnows == \A m \in Msgs : inbox >= m ~> out[m] # "none"

\* An end is carried out: `now` with an agent that hangs too.
EndCarriedOut == inbox = End ~> out[End] = "done"

\* The instance learns that the process is gone.
GoneIsTold == ~alive ~> goneTold

=============================================================================
