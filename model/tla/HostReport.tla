----------------------------- MODULE HostReport -----------------------------
(***************************************************************************)
(* The report of a delegate that was started on another host (F-891, unit  *)
(* 7f). HostSeat.tla starts, resumes and ends it. HostReply.tla has the    *)
(* answers to the messages it gets later. The rules:                       *)
(*                                                                         *)
(* 1. A start's first messages are its brief and, after its one resume,    *)
(*    the resume's word. The turn of each is told by the node and stored   *)
(*    by the link, once, in the order they come.                           *)
(* 2. The first of these turns that did not stop is the report. It is      *)
(*    stored under the brief's key. A later one goes to the parent too,    *)
(*    under its own key.                                                   *)
(*    Which is the first is read from the stored turns, which never        *)
(*    change, and not from what the parent has already. So a restart       *)
(*    between the reply and the cursor stores nothing twice.               *)
(* 3. It does so whatever the start says by then: over, given up, or on a  *)
(*    host that was removed and is back.                                   *)
(* 4. When a start is over and it has no report, the parent is             *)
(*    told once. `certain`: the node said that the run ended, or never     *)
(*    was. `unsure`: a give-up, a removal or a person's word. The host may *)
(*    still have a report then, and the notice says so.                    *)
(* 5. The notice has a key of its own, so a report that comes later still  *)
(*    gets to the parent.                                                  *)
(* 6. A start whose run is gone and that waits for its resume is not over. *)
(*    The parent hears nothing yet.                                        *)
(* 7. The process reads first whether the start is over, and the turns     *)
(*    after it. A run's turns are told before its end, so one that is not  *)
(*    there then was not told.                                             *)
(* 8. A person may pass over a turn that names a first message. The report    *)
(*    is lost then, while the agent may stay idle for ever. So the parent  *)
(*    is told `unsure`, though the start is not over.                      *)
(* 9. A turn that stopped, at a usage limit or with the login lost, is no  *)
(*    report. The parent is told why, under that turn's key. While there   *)
(*    is no report, the turn of a later message counts as one of a first   *)
(*    message does: it brings the work. With a report, it is only the      *)
(*    answer to its sender (HostReply.tla).                                *)
(*                                                                         *)
(* The parent is a name. The mail keeps what is stored for it, also while  *)
(* it is moved or ended, as for a delegate here. So it has no state here.  *)
(*                                                                         *)
(* Models CodingAgentFramework.Delegates.HostReports, which reads the      *)
(* rows of CodingAgentFramework.HostSeats and the turns of Sessions.Hosts. *)
(*                                                                         *)
(* What it abstracts. One start: a later start of the name has a brief of  *)
(* its own. Seats, commits and setups are HostSeat.tla's. An order is at   *)
(* the node at once, but the node may take it late. That facts cross once  *)
(* and in turn is Link.tla's. A node with a new store may tell a turn      *)
(* again, or for the first time. One later message stands for all, and it  *)
(* comes only after a turn that stopped.                                   *)
(*                                                                         *)
(* Fairness: the steps of the instance. The node's too, but not in a       *)
(* configuration with Away. None for an exit, an end, a give-up, a         *)
(* removal, a return, a person's word, a restart, a lost store, a pass, or *)
(* a later message.                                                        *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostReport_<value>.cfg that TLC must fail.                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxCrashes,  \* restarts of the instance
    MaxLosses,   \* times the node loses its store
    MaxPasses,   \* facts that a person passes over
    MayEnd,      \* TRUE: the parent may end the agent
    MayGiveUp,   \* TRUE: the start may be given up
    MayRemove,   \* TRUE: the host may be removed, and may come back
    MayLag,      \* TRUE: the node may tell an end before a turn of that run
    MayStop,     \* TRUE: a turn may stop at a limit, or with the login lost
    Away,        \* TRUE: the host may never answer
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "CursorFirst",  \* the cursor moves before the reply is stored
    "KeyByRow",     \* the report is the turn that finds no report stored
    "OnlyRunning",  \* a turn of a start that is over is no reply
    "TurnsFirst",   \* the turns are read first, then whether the start is over
    "TakesKey",     \* the notice takes the brief's key
    "GoneTells",    \* the parent is told at the first `gone`, before the resume
    "UnsureSilent", \* nobody is told of a give-up or a removal
    "UnsureFinal",  \* the notice of a give-up says that no report comes
    "SkipSilent",   \* nobody is told of a turn that was passed over
    "StopReports",  \* a turn that stopped is the report
    "StopSilent",   \* nobody is told of a turn that stopped
    "FirstStored",  \* the report is the first stored turn, or none when that one stopped
    "LaterUnread"   \* the turn of a later message is never the report
}

ASSUME Break \in Breaks
ASSUME {MayEnd, MayGiveUp, MayRemove, MayLag, MayStop, Away} \subseteq BOOLEAN

Firsts == {1, 2}  \* the brief, and the resume's word
Later == 3        \* a message that somebody sent after a turn stopped
All == Firsts \union {Later}
Notice == 4       \* what TakesKey stores as the report

VARIABLES
    \* the instance's rows
    start,    \* "running", "waits" (for its resume), "certain" or "unsure": both are over
    ending,   \* an end was ordered
    blind,    \* only a person's word ends this start: the store was lost, or a fact passed over
    cut,      \* the host was removed
    skipped,  \* a turn was passed over
    turns,    \* the messages whose turns were stored, in the order they came
    \* what the parent has
    report,   \* 0, or the message whose turn is the report
    also,     \* the later turns that it got
    halts,    \* the turns that stopped, of which it was told why
    told,     \* "none", "certain" or "unsure": the notice
    cursor,
    \* the process's memory: one pass
    at,       \* "idle", "turns", "tell", or "over" (for TurnsFirst)
    seen,     \* `start` as this pass read it
    put,      \* the next turn was stored by this pass
    due,      \* a turn to store after the cursor moved (for CursorFirst)
    \* the host
    st,       \* of each message: "none", "open", "in", "result", "stopped", "exit" or "never"
    live,
    known,    \* the runs that the node's store knows
    tturn,    \* the turns it told
    tend,     \* the runs that it told gone
    answered, \* it gave its word on the end that was ordered
    facts,    \* on their way: <<kind, message>>
    \* ghosts
    behind,   \* an end was told before a turn of its run
    crashes, losses, passes

rows == <<start, ending, blind, cut, skipped, turns>>
parent == <<report, also, halts, told, cursor>>
memory == <<at, seen, put, due>>
host == <<st, live, known, tturn, tend, answered>>
counts == <<crashes, losses, passes>>
vars == <<rows, parent, memory, host, facts, behind, counts>>

Init ==
    /\ start = "running" /\ ending = FALSE /\ blind = FALSE /\ cut = FALSE
    /\ skipped = FALSE /\ turns = <<>>
    /\ report = 0 /\ also = {} /\ halts = {} /\ told = "none" /\ cursor = 0
    /\ at = "idle" /\ seen = "running" /\ put = FALSE /\ due = 0
    /\ st = [f \in All |-> IF f = 1 THEN "open" ELSE "none"]
    /\ live = FALSE /\ known = {1} /\ tturn = {} /\ tend = {} /\ answered = FALSE
    /\ facts = <<>> /\ behind = FALSE /\ crashes = 0 /\ losses = 0 /\ passes = 0

IsOver(s) == s \in {"certain", "unsure"}
Took(f) == \E i \in 1..Len(turns) : turns[i] = f
Heard == report # 0 \/ told # "none"

\* A stored turn says whether it stopped, and that never changes.
Stopped(f) == st[f] = "stopped"

-----------------------------------------------------------------------------
(* The process that reports *)

Ends == CASE Break = "GoneTells" /\ start = "waits" -> "certain"
          [] Break = "UnsureSilent" /\ start = "unsure" -> "running"
          [] Break = "UnsureFinal" /\ start = "unsure" -> "certain"
          [] skipped /\ ~IsOver(start) /\ Break # "SkipSilent" -> "unsure"
          [] OTHER -> start

\* It may begin at any time, for a reason of another start too.
Begins ==
    /\ at = "idle" /\ (cursor < Len(turns) \/ ~Heard)
    /\ at' = "turns" /\ seen' = IF Break = "TurnsFirst" THEN "running" ELSE Ends
    /\ UNCHANGED <<rows, parent, put, due, host, facts, behind, counts>>

NextTurn == turns[cursor + 1]

\* The first stored turn that is a report, or 0.
ReportTurn ==
    LET counts_(f) == \/ Break = "FirstStored"
                      \/ (~Stopped(f) \/ Break = "StopReports") /\ (f # Later \/ Break # "LaterUnread")
        good == SelectSeq(turns, counts_)
    IN IF good = <<>> THEN 0 ELSE good[1]

\* The key of a stored turn. What is stored under it already stays.
Stores(f) ==
    LET first == IF Break = "KeyByRow" THEN report = 0 ELSE ReportTurn = f
    IN CASE Stopped(f) /\ Break # "StopReports" ->
              /\ halts' = IF Break = "StopSilent" THEN halts ELSE halts \union {f}
              /\ UNCHANGED <<report, also>>
         [] first /\ (~Stopped(f) \/ Break = "StopReports") ->
              /\ report' = IF report = 0 THEN f ELSE report
              /\ UNCHANGED <<also, halts>>
         [] OTHER ->
              /\ also' = IF f = Later THEN also ELSE also \union {f}
              /\ UNCHANGED <<report, halts>>

\* First the reply, then the cursor: two commits, and a restart may fall between them.
Replies ==
    /\ at = "turns" /\ cursor < Len(turns) /\ ~put /\ Break # "CursorFirst"
    /\ put' = TRUE
    /\ IF Break = "OnlyRunning" /\ IsOver(start) THEN UNCHANGED <<report, also, halts>>
                                                 ELSE Stores(NextTurn)
    /\ UNCHANGED <<rows, told, cursor, at, seen, due, host, facts, behind, counts>>

Moves ==
    /\ at = "turns" /\ cursor < Len(turns) /\ due = 0 /\ (put \/ Break = "CursorFirst")
    /\ cursor' = cursor + 1 /\ put' = FALSE
    /\ due' = IF Break = "CursorFirst" THEN NextTurn ELSE 0
    /\ UNCHANGED <<rows, report, also, halts, told, at, seen, host, facts, behind, counts>>

\* For CursorFirst alone.
RepliesAfter ==
    /\ due # 0 /\ due' = 0 /\ Stores(due)
    /\ UNCHANGED <<rows, told, cursor, at, seen, put, host, facts, behind, counts>>

TookAll ==
    /\ at = "turns" /\ cursor = Len(turns) /\ due = 0
    /\ at' = IF Break = "TurnsFirst" THEN "over" ELSE "tell"
    /\ UNCHANGED <<rows, parent, seen, put, due, host, facts, behind, counts>>

\* For TurnsFirst alone: a commit of the link may fall between the two reads.
ReadsOver ==
    /\ at = "over" /\ at' = "tell" /\ seen' = Ends
    /\ UNCHANGED <<rows, parent, put, due, host, facts, behind, counts>>

\* The notice, if one is due, and the pass is over.
Tells ==
    /\ at = "tell" /\ at' = "idle" /\ seen' = "running"
    /\ LET now == IsOver(seen) /\ ~Heard
       IN /\ told' = IF now THEN seen ELSE told
          /\ report' = IF now /\ Break = "TakesKey" THEN Notice ELSE report
    /\ UNCHANGED <<rows, also, halts, cursor, put, due, host, facts, behind, counts>>

Crashes ==
    /\ crashes < MaxCrashes /\ crashes' = crashes + 1
    /\ at' = "idle" /\ seen' = "running" /\ put' = FALSE /\ due' = 0
    /\ UNCHANGED <<rows, parent, host, facts, behind, losses, passes>>

-----------------------------------------------------------------------------
(* The seats and the link: each step is one commit *)

Fact == Head(facts)

\* What the node's word on a run makes of the start (HostSeat.tla, rules 3 and 6).
Says(k) ==
    IF start # "running" \/ blind THEN start
    ELSE CASE k = "gone" /\ ~ending /\ st[2] = "none" -> "waits"
           [] k = "refused" /\ ending -> start
           [] OTHER -> "certain"

Applies ==
    /\ facts # <<>> /\ ~cut /\ facts' = Tail(facts)
    /\ IF Fact[1] = "turn"
         THEN /\ turns' = IF Took(Fact[2]) THEN turns ELSE Append(turns, Fact[2])
              /\ start' = start
         ELSE turns' = turns /\ start' = Says(Fact[1])
    /\ UNCHANGED <<ending, blind, cut, skipped, parent, memory, host, behind, counts>>

\* A person passes over a fact. An end that was passed over is told by nobody else.
Passes ==
    /\ passes < MaxPasses /\ passes' = passes + 1
    /\ facts # <<>> /\ ~cut /\ facts' = Tail(facts)
    /\ blind' = (blind \/ (Fact[1] # "turn" /\ start = "running"))
    /\ skipped' = (skipped \/ Fact[1] = "turn")
    /\ UNCHANGED <<start, ending, cut, turns, parent, memory, host, behind, crashes, losses>>

Resumes ==
    /\ start = "waits" /\ ~cut /\ start' = "running"
    /\ st' = [st EXCEPT ![2] = "open"] /\ known' = known \union {2}
    /\ UNCHANGED <<ending, blind, cut, skipped, turns, parent, memory, live, tturn, tend,
                   answered, facts, behind, counts>>

\* The worktree of a start that waits is gone.
TreeGone ==
    /\ start = "waits" /\ start' = "certain"
    /\ UNCHANGED <<ending, blind, cut, skipped, turns, parent, memory, host, facts, behind, counts>>

\* Nothing of a start that waits runs, so its end is no order.
AsksEnd ==
    /\ MayEnd /\ ~ending /\ ~cut /\ start \in {"running", "waits"}
    /\ ending' = TRUE /\ start' = IF start = "waits" THEN "certain" ELSE start
    /\ UNCHANGED <<blind, cut, skipped, turns, parent, memory, host, facts, behind, counts>>

OverUnsure == start' = IF IsOver(start) THEN start ELSE "unsure"

GivesUp ==
    /\ MayGiveUp /\ ~IsOver(start) /\ OverUnsure
    /\ UNCHANGED <<ending, blind, cut, skipped, turns, parent, memory, host, facts, behind, counts>>

Word ==
    /\ blind /\ ~IsOver(start) /\ OverUnsure
    /\ UNCHANGED <<ending, blind, cut, skipped, turns, parent, memory, host, facts, behind, counts>>

Removes ==
    /\ MayRemove /\ ~cut /\ cut' = TRUE /\ OverUnsure
    /\ UNCHANGED <<ending, blind, skipped, turns, parent, memory, host, facts, behind, counts>>

\* What the node had to tell is still there.
Returns ==
    /\ cut /\ cut' = FALSE
    /\ UNCHANGED <<start, ending, blind, skipped, turns, parent, memory, host, facts, behind,
                   counts>>

-----------------------------------------------------------------------------
(* The host *)

Tell(k, f) == facts' = Append(facts, <<k, f>>)

Takes(f) ==
    /\ ~live /\ st[f] = "open" /\ f \in known /\ ~ending
    /\ live' = TRUE /\ st' = [st EXCEPT ![f] = "in"]
    /\ UNCHANGED <<rows, parent, memory, known, tturn, tend, answered, facts, behind,
                   counts>>

\* For an end behind it, or for a reason of its own. The end has a word of its own.
Refuses(f) ==
    /\ st[f] = "open" /\ f \in known
    /\ st' = [st EXCEPT ![f] = "never"] /\ Tell("refused", f)
    /\ UNCHANGED <<rows, parent, memory, live, known, tturn, tend, answered, behind, counts>>

TurnEnds(f) ==
    /\ live /\ st[f] = "in" /\ st' = [st EXCEPT ![f] = "result"]
    /\ UNCHANGED <<rows, parent, memory, live, known, tturn, tend, answered, facts, behind,
                   counts>>

\* At a usage limit, or with the login lost. The process stays.
TurnStops(f) ==
    /\ MayStop /\ live /\ st[f] = "in" /\ st' = [st EXCEPT ![f] = "stopped"]
    /\ UNCHANGED <<rows, parent, memory, live, known, tturn, tend, answered, facts, behind,
                   counts>>

\* Somebody saw that a turn stopped, and tells the agent to go on. It goes to the process that runs.
Sends ==
    /\ st[Later] = "none" /\ start = "running" /\ ~ending /\ ~cut
    /\ \E f \in Firsts : Took(f) /\ Stopped(f)
    /\ st' = [st EXCEPT ![Later] = "open"]
    /\ UNCHANGED <<rows, parent, memory, live, known, tturn, tend, answered, facts, behind,
                   counts>>

TakesLater ==
    /\ live /\ st[Later] = "open" /\ ~ending /\ \A f \in All : st[f] # "in"
    /\ st' = [st EXCEPT ![Later] = "in"]
    /\ UNCHANGED <<rows, parent, memory, live, known, tturn, tend, answered, facts, behind,
                   counts>>

\* By itself, or by the end that was ordered.
Exits ==
    /\ live /\ live' = FALSE
    /\ st' = [f \in All |-> IF st[f] = "in" THEN "exit" ELSE st[f]]
    /\ UNCHANGED <<rows, parent, memory, known, tturn, tend, answered, facts, behind,
                   counts>>

Missed(f) == st[f] \in {"result", "stopped"} /\ f \notin tturn

TellsTurn(f) ==
    /\ Missed(f) /\ tturn' = tturn \union {f} /\ Tell("turn", f)
    /\ UNCHANGED <<rows, parent, memory, st, live, known, tend, answered, behind, counts>>

\* The later message is of the run that takes it.
TellsGone(f) ==
    LET missed == Missed(f) \/ Missed(Later) IN
    /\ ~live /\ f \in known \ tend /\ st[f] \in {"result", "stopped", "exit"}
    /\ missed => MayLag
    /\ behind' = (behind \/ missed)
    /\ tend' = tend \union {f} /\ Tell("gone", f)
    /\ UNCHANGED <<rows, parent, memory, st, live, known, tturn, answered, counts>>

\* Its word on an end comes once nothing runs, also when the start was refused before.
AnswersEnd ==
    LET missed == \E f \in known \union {Later} : Missed(f)
    IN /\ ending /\ ~answered /\ ~live /\ known # {}
       /\ \A f \in known : st[f] # "open"
       /\ missed => MayLag
       /\ behind' = (behind \/ missed)
       /\ answered' = TRUE /\ Tell("done", 1)
       /\ UNCHANGED <<rows, parent, memory, st, live, known, tturn, tend, counts>>

\* The node's store and what was on its way are gone. A process may live on.
LosesStore ==
    /\ losses < MaxLosses /\ losses' = losses + 1
    /\ facts' = <<>> /\ known' = {} /\ tturn' = {}
    /\ blind' = (blind \/ start = "running")
    /\ answered' = ending
    /\ st' = [f \in All |-> IF st[f] = "open" THEN "never" ELSE st[f]]
    /\ UNCHANGED <<start, ending, cut, skipped, turns, parent, memory, live, tend, behind, crashes,
                   passes>>

-----------------------------------------------------------------------------

Next ==
    \/ Begins \/ Replies \/ Moves \/ RepliesAfter \/ TookAll \/ ReadsOver \/ Tells \/ Crashes
    \/ Applies \/ Passes \/ Resumes \/ TreeGone \/ AsksEnd \/ GivesUp \/ Word \/ Removes \/ Returns
    \/ Exits \/ AnswersEnd \/ LosesStore \/ Sends \/ TakesLater
    \/ \E f \in Firsts : Takes(f) \/ Refuses(f) \/ TellsGone(f)
    \/ \E f \in All : TurnEnds(f) \/ TurnStops(f) \/ TellsTurn(f)

Fairness ==
    /\ WF_vars(Begins) /\ WF_vars(Replies) /\ WF_vars(Moves) /\ WF_vars(RepliesAfter)
    /\ WF_vars(TookAll) /\ WF_vars(ReadsOver) /\ WF_vars(Tells) /\ WF_vars(Applies)
    /\ WF_vars(Resumes)
    /\ ~Away => /\ WF_vars(ending /\ Exits) /\ WF_vars(AnswersEnd)
                /\ \A f \in Firsts : /\ WF_vars(Takes(f)) /\ WF_vars(ending /\ Refuses(f))
                                     /\ WF_vars(TellsGone(f))
                /\ \A f \in All : /\ WF_vars(TurnEnds(f) \/ TurnStops(f))
                                  /\ WF_vars(TellsTurn(f))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ start \in {"running", "waits", "certain", "unsure"}
    /\ {ending, blind, cut, skipped, put, live, behind, answered} \subseteq BOOLEAN
    /\ Len(turns) <= 3 /\ report \in 0..Notice /\ also \subseteq Firsts /\ halts \subseteq All
    /\ told \in {"none", "certain", "unsure"} /\ cursor \in 0..Len(turns)
    /\ at \in {"idle", "turns", "over", "tell"} /\ due \in 0..3
    /\ seen \in {"running", "waits", "certain", "unsure"}
    /\ st \in [All -> {"none", "open", "in", "result", "stopped", "exit", "never"}]
    /\ {known, tend} \subseteq SUBSET Firsts /\ tturn \subseteq All
    /\ crashes \in 0..MaxCrashes /\ losses \in 0..MaxLosses /\ passes \in 0..MaxPasses

\* What the parent has as a turn is one that ended, and not one that stopped.
ReportIsTrue ==
    /\ \A f \in All : (report = f \/ f \in also) => st[f] = "result"
    /\ \A f \in halts : Stopped(f)

\* No turn is given to the parent twice, and a later one never without a report.
NoneTwice == (report \notin also) /\ (also # {} => report # 0)

\* "It ended without a report" is true, when nothing went wrong on the way.
NoFalseAlarm ==
    told = "certain" =>
        \/ \A f \in All : st[f] # "result"
        \/ behind \/ losses > 0 \/ passes > 0

\* Each turn that crossed gets to the parent, whatever the start and the notice say.
TurnArrives == \A f \in Firsts : Took(f) ~> (report = f \/ f \in also \/ f \in halts)

\* The work gets there as the report, whichever message's turn brings it.
WorkArrives == \A f \in All : (Took(f) /\ st[f] = "result") ~> report # 0

\* The parent of a start that is over hears something.
OverIsHeard == IsOver(start) ~> Heard

\* And so does every parent whose host answers. After a lost store or a pass a person's word is needed.
\* A turn that stopped is told, though the agent may wait for a word for ever.
ParentHears == ~Away => <>(Heard \/ halts # {} \/ blind)

=============================================================================
