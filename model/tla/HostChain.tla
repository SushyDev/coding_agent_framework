----------------------------- MODULE HostChain -----------------------------
(***************************************************************************)
(* When the report of an agent on another host is told (F-891, unit 7i).   *)
(* The turn of its first message can leave work open, and its reply is no  *)
(* report then. The node knows the commands of the agent's event log. The  *)
(* instance knows its tool calls, its runs, jobs and held waits, and their *)
(* ends, which go to the agent as messages. The rules:                     *)
(*                                                                         *)
(* 1. The node tells the first message's turn once its chain is closed: no *)
(*    command that it left is open. So it does with the turn of a message  *)
(*    that carries an end. Its order says so.                              *)
(* 2. When the process is gone, or a bound is over, it tells such a turn   *)
(*    with the names of what is open. `gone` is told after the turns.      *)
(* 3. The instance holds the stored turn while work of its own is open, or *)
(*    an end is in no stored turn. It asks for the work first and for the  *)
(*    ends after, since an end is stored before its work is forgotten.     *)
(* 4. A call that is owed is open work: it may be the one that begins a    *)
(*    wait. The facts come in turn, so its row is there before the turn.   *)
(*    `owed` here stands for three states of the row in `host_calls`:      *)
(*    `owed`, `mail`, and `answered` with `early` = 0 until its order has  *)
(*    its outcome. That order may be refused, and the row becomes `mail`.  *)
(* 5. Once `gone` is stored no turn comes any more. The parent hears of    *)
(*    the last reply, with the names of what is open.                      *)
(* 6. A person removes the host: a call that was owed is over with it, and *)
(*    no turn comes any more.                                              *)
(* 7. A turn that a person passed over took its end. Its reply is lost.    *)
(* 8. The instance has a bound too. It runs with the link down as well.    *)
(* 9. A later turn of the chain that ends at a usage limit, or with the    *)
(*    login lost, moves nothing on: the node tells the first turn then, as *)
(*    stopped. The parent hears why, and it is no report.                  *)
(*                                                                         *)
(* Models CodingAgentFramework.Sessions.Facts on the node, and what        *)
(* CodingAgentFramework.Delegates.HostReports asks before it takes one.    *)
(*                                                                         *)
(* What it abstracts. How the reply gets to the parent once, the notice of *)
(* a start with no turn and a resume are HostReport.tla's: here that       *)
(* notice is "silent". Nothing goes on by itself after a limit, as on a    *)
(* node today. Neither module has an end that a run took and died with,     *)
(* before the resume's own turn: Rules.held and its tests hold that one.   *)
(* The mark that an end was delivered is Delegate.tla's (RowMarked). That  *)
(* facts cross once and in turn is Link.tla's. A fact and the node's note *)
(* of it are one commit, and the log is read again after a restart, so a   *)
(* restart of the node changes one thing: its bound begins again. A bound  *)
(* may end at any time here. One call, one piece of work and one end stand *)
(* for all.                                                                *)
(*                                                                         *)
(* Fairness: every step of caf. The agent's turns too. The commands, the   *)
(* instance's work and the link, but not in a configuration with Away. The *)
(* bound comes where there is one. None for an exit, a call, a removal, a  *)
(* pass, a restart or a link that goes down.                               *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostChain_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxDowns,    \* times the link goes down
    MaxCrashes,  \* restarts of the instance
    MaxPasses,   \* facts that a person passes over
    MayExit,     \* TRUE: the agent's process may end
    MayRemove,   \* TRUE: a person may remove the host
    MayBound,    \* TRUE: the bounds may end
    Away,        \* TRUE: the link may stay down, and work may never end
    Break        \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "ToldAtResult",   \* the node tells the first turn at its result, with a command open
    "EndToldAtResult",\* it does so with the turn that took an end
    "OwedUncounted",  \* a call that is owed is no open work
    "EndsFirst",      \* the instance asks for the ends first and for the work after
    "GoneFirst",      \* the node tells `gone` before the turn
    "GoneWaits",      \* the instance waits for a turn after `gone`
    "RemovalOwes",    \* a removal leaves the call owed
    "PassedWaits",    \* the end of a turn that was passed over is in no turn
    "BoundNeedsLink", \* the instance's bound rests while the link is down
    "LimitWaits"      \* the node holds a turn whose chain stopped at a limit
}

ASSUME /\ Break \in Breaks /\ {MaxDowns, MaxCrashes, MaxPasses} \subseteq Nat
       /\ {MayExit, MayRemove, MayBound, Away} \subseteq BOOLEAN

VARIABLES
    \* the host
    live,
    b,        \* the first message's turn: "runs", "open" (it left a command), "closed" or "limited"
    e,        \* the turn that the end began: "none", or as `b`
    bt, et,   \* it told that turn
    gt,       \* it told `gone`
    \* the link
    up,
    facts,    \* on their way, each a <<kind, how>>, `how` as in `tb`
    \* the instance's rows
    call,     \* "none", "sent" (its fact), "owed" or "done"
    work,     \* "none", "open" or "over"
    note,     \* the end's message is stored
    in,       \* the turn it went into: "none", "b" or "e"
    tb, te,   \* the stored turns: "none", "done", "open", "stopped" or "passed"
    gone, out,
    report,   \* what the parent has: "none", "reply", "named" (what is open),
              \* "stopped" (why) or "silent"
    \* the instance's memory: one look
    at, saw,
    \* ghosts and bounds
    early,    \* a reply was taken as the report with something still due
    downs, crashes, passes

host == <<live, b, e, bt, et, gt>>
link == <<up, facts>>
rows == <<call, work, note, in, tb, te, gone, out>>
look == <<at, saw>>
counts == <<downs, crashes, passes>>
vars == <<host, link, rows, report, look, early, counts>>

Init ==
    /\ live = TRUE /\ b = "runs" /\ e = "none" /\ bt = FALSE /\ et = FALSE /\ gt = FALSE
    /\ up = TRUE /\ facts = <<>>
    /\ call = "none" /\ work = "none" /\ note = FALSE /\ in = "none"
    /\ tb = "none" /\ te = "none" /\ gone = FALSE /\ out = FALSE
    /\ report = "none" /\ at = "idle" /\ saw = FALSE /\ early = FALSE
    /\ downs = 0 /\ crashes = 0 /\ passes = 0

-----------------------------------------------------------------------------
(* The host *)

Tells(kind, how) == facts' = Append(facts, <<kind, how>>)

Calls ==
    /\ live /\ b = "runs" /\ call = "none" /\ call' = "sent" /\ Tells("call", "done")
    /\ UNCHANGED <<host, up, work, note, in, tb, te, gone, out, report, look, early, counts>>

Ends(t) == t = "runs" /\ live

TurnEnds ==
    /\ \/ Ends(b) /\ b' \in {"open", "closed", "limited"} /\ UNCHANGED e
       \/ Ends(e) /\ e' \in {"open", "closed", "limited"} /\ UNCHANGED b
    /\ UNCHANGED <<live, bt, et, gt, link, rows, report, look, early, counts>>

\* The command ends, and a turn takes that in, or ends at a limit.
Closes ==
    /\ live
    /\ \/ b = "open" /\ b' \in {"closed", "limited"} /\ UNCHANGED e
       \/ e = "open" /\ e' \in {"closed", "limited"} /\ UNCHANGED b
    /\ UNCHANGED <<live, bt, et, gt, link, rows, report, look, early, counts>>

Exits ==
    /\ MayExit /\ live /\ live' = FALSE
    /\ UNCHANGED <<b, e, bt, et, gt, link, rows, report, look, early, counts>>

Over(t) == t = "closed" \/ (t = "limited" /\ Break # "LimitWaits")

How(t, early_told) ==
    IF t = "limited" THEN "stopped" ELSE IF t = "open" /\ ~early_told THEN "open" ELSE "done"

\* Rules 1, 2 and 9. With `Break` the turn is told as if nothing were open.
TellsB ==
    /\ ~bt /\ b # "runs" /\ bt' = TRUE
    /\ Over(b) \/ ~live \/ Break = "ToldAtResult"
    /\ Tells("b", How(b, Break = "ToldAtResult"))
    /\ UNCHANGED <<live, b, e, et, gt, up, rows, report, look, early, counts>>

TellsE ==
    /\ ~et /\ e \notin {"none", "runs"} /\ et' = TRUE
    /\ Over(e) \/ ~live \/ Break = "EndToldAtResult"
    /\ Tells("e", How(e, Break = "EndToldAtResult"))
    /\ UNCHANGED <<live, b, e, bt, gt, up, rows, report, look, early, counts>>

NodeBound ==
    /\ MayBound
    /\ \/ ~bt /\ b = "open" /\ bt' = TRUE /\ Tells("b", "open") /\ UNCHANGED et
       \/ ~et /\ e = "open" /\ et' = TRUE /\ Tells("e", "open") /\ UNCHANGED bt
    /\ UNCHANGED <<live, b, e, gt, up, rows, report, look, early, counts>>

TellsGone ==
    /\ ~live /\ ~gt /\ gt' = TRUE /\ Tells("gone", "done")
    /\ \/ (b = "runs" \/ bt) /\ (e \in {"none", "runs"} \/ et)
       \/ Break = "GoneFirst"
    /\ UNCHANGED <<live, b, e, bt, et, up, rows, report, look, early, counts>>

-----------------------------------------------------------------------------
(* The link *)

Goes ==
    /\ up /\ downs < MaxDowns /\ up' = FALSE /\ downs' = downs + 1
    /\ UNCHANGED <<host, facts, rows, report, look, early, crashes, passes>>

Comes ==
    /\ ~up /\ up' = TRUE
    /\ UNCHANGED <<host, facts, rows, report, look, early, counts>>

Takes(passed) ==
    /\ up /\ ~out /\ facts # <<>> /\ facts' = Tail(facts)
    /\ LET kind == Head(facts)[1]
           t == IF passed THEN "passed" ELSE Head(facts)[2]
       IN /\ call' = IF kind = "call" THEN (IF passed THEN "done" ELSE "owed") ELSE call
          /\ tb' = IF kind = "b" THEN t ELSE tb
          /\ te' = IF kind = "e" THEN t ELSE te
          /\ gone' = (gone \/ kind = "gone")
    /\ UNCHANGED <<host, up, work, note, in, out, report, look, early>>

Applies == Takes(FALSE) /\ UNCHANGED counts

Passes ==
    /\ passes < MaxPasses /\ facts # <<>> /\ Head(facts)[1] # "gone"
    /\ Takes(TRUE) /\ passes' = passes + 1 /\ UNCHANGED <<downs, crashes>>

\* The end goes to the agent: into the turn that runs, or it begins one.
Delivers ==
    /\ up /\ ~out /\ live /\ note /\ in = "none" /\ e = "none"
    /\ IF b = "runs" THEN in' = "b" /\ UNCHANGED e ELSE in' = "e" /\ e' = "runs"
    /\ UNCHANGED <<live, b, bt, et, gt, link, call, work, note, tb, te, gone, out, report, look,
                   early, counts>>

-----------------------------------------------------------------------------
(* The instance *)

\* The call is made. It may begin work, which is there before the call is over.
Acts ==
    /\ call = "owed" /\ (Break = "RemovalOwes" => ~out)
    /\ call' = "done" /\ work' \in {"none", "open"}
    /\ UNCHANGED <<host, link, note, in, tb, te, gone, out, report, look, early, counts>>

\* The end's message first. Work may also end with nothing to tell.
Stores ==
    /\ work = "open" /\ ~note /\ note' = TRUE
    /\ UNCHANGED <<host, link, call, work, in, tb, te, gone, out, report, look, early, counts>>

Forgets ==
    /\ work = "open" /\ work' = "over"
    /\ UNCHANGED <<host, link, call, note, in, tb, te, gone, out, report, look, early, counts>>

\* Rule 6.
Removes ==
    /\ MayRemove /\ ~out /\ out' = TRUE
    /\ call' = IF call = "owed" /\ Break # "RemovalOwes" THEN "done" ELSE call
    /\ UNCHANGED <<host, link, work, note, in, tb, te, gone, report, look, early, counts>>

OpenWork == (call = "owed" /\ Break # "OwedUncounted") \/ work = "open"

\* An end that no stored turn took.
Untaken ==
    note /\ CASE in = "b" -> tb = "none"
              [] in = "e" -> te = "none" \/ (te = "passed" /\ Break = "PassedWaits")
              [] OTHER -> TRUE

\* Something that the last reply does not have yet, in truth.
Due ==
    \/ b # "closed"
    \/ e \in {"runs", "open"} /\ te # "passed"
    \/ call \in {"sent", "owed"} \/ work = "open"
    \/ note /\ in = "none"

\* A look is two reads, and anything may fall between them.
Asks ==
    /\ at = "idle" /\ report = "none" /\ tb \in {"done", "open", "stopped"}
    /\ at' = "asked" /\ saw' = IF Break = "EndsFirst" THEN Untaken ELSE OpenWork
    /\ UNCHANGED <<host, link, rows, report, early, counts>>

Reads ==
    /\ at = "asked" /\ at' = "idle" /\ saw' = FALSE
    /\ LET due == saw \/ (IF Break = "EndsFirst" THEN OpenWork ELSE Untaken)
           last == (gone \/ out) /\ Break # "GoneWaits"
       IN report' = IF report # "none" THEN report
                    ELSE IF "stopped" \in {tb, te} THEN "stopped"
                    ELSE IF "open" \in {tb, te} THEN "named"
                    ELSE IF ~due THEN "reply"
                    ELSE IF last THEN "named" ELSE "none"
    /\ early' = (early \/ (report = "none" /\ report' = "reply" /\ Due))
    /\ UNCHANGED <<host, link, rows, counts>>

\* Rule 8.
Bound ==
    /\ MayBound /\ report = "none" /\ tb = "done" /\ (OpenWork \/ Untaken)
    /\ Break = "BoundNeedsLink" => up
    /\ report' = "named"
    /\ UNCHANGED <<host, link, rows, look, early, counts>>

\* HostReport.tla's notice: no turn of the first message was stored, and none comes.
Silent ==
    /\ report = "none" /\ (tb = "passed" \/ (tb = "none" /\ (gone \/ out)))
    /\ report' = "silent"
    /\ UNCHANGED <<host, link, rows, look, early, counts>>

Crashes ==
    /\ crashes < MaxCrashes /\ crashes' = crashes + 1 /\ at' = "idle" /\ saw' = FALSE
    /\ UNCHANGED <<host, link, rows, report, early, downs, passes>>

-----------------------------------------------------------------------------

Look == Asks \/ Reads

Next ==
    \/ Calls \/ TurnEnds \/ Closes \/ Exits \/ TellsB \/ TellsE \/ NodeBound \/ TellsGone
    \/ Goes \/ Comes \/ Applies \/ Passes \/ Delivers
    \/ Acts \/ Stores \/ Forgets \/ Removes \/ Look \/ Bound \/ Silent \/ Crashes

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(TurnEnds) /\ WF_vars(TellsB) /\ WF_vars(TellsE) /\ WF_vars(TellsGone)
    /\ WF_vars(Applies) /\ WF_vars(Delivers) /\ WF_vars(Acts)
    /\ WF_vars(Look) /\ WF_vars(Bound) /\ WF_vars(Silent)
    /\ Away \/ (WF_vars(Closes) /\ WF_vars(Forgets) /\ WF_vars(Comes))

Turns == {"none", "done", "open", "stopped", "passed"}

TypeOK ==
    /\ {live, bt, et, gt, up, note, gone, out, saw, early} \subseteq BOOLEAN
    /\ b \in {"runs", "open", "closed", "limited"}
    /\ e \in {"none", "runs", "open", "closed", "limited"}
    /\ call \in {"none", "sent", "owed", "done"} /\ work \in {"none", "open", "over"}
    /\ in \in {"none", "b", "e"} /\ {tb, te} \subseteq Turns
    /\ report \in {"none", "reply", "named", "stopped", "silent"} /\ at \in {"idle", "asked"}
    /\ Len(facts) <= 4

\* A reply is the report only when nothing is due any more.
ReplyIsLast == ~early

\* The parent is told that there is no report only when none was made, or none can come.
SilentIsTrue == report = "silent" => b = "runs" \/ out \/ tb = "passed"

\* No call of a removed host is waited for.
RemovedOwesNothing == out => call # "owed"

\* A turn that ended is heard of.
ReportArrives == (b # "runs") ~> (report # "none")

\* One that was stored is, whatever the link and the work do.
StoredArrives == (tb # "none") ~> (report # "none")

=============================================================================
