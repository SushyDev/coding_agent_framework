------------------------------ MODULE HeldWait ------------------------------
(***************************************************************************)
(* A wait the framework holds for an agent (F-888). An agent asks to be    *)
(* woken when a thing ends: a run, a job, a process, a log line, a service *)
(* or a thing the app declares. The wait is a row, so no shell of the      *)
(* session waits, and it outlives a restart of the framework, of the       *)
(* session, and a move.                                                    *)
(*                                                                         *)
(* Pull, not push. An end is read from its source, at the ask, at every    *)
(* start and on an interval; a cue only brings the read forward. So an end *)
(* that came before the wait was stored, or while the framework was down,  *)
(* is read later. A kind the app declares is a read too: the app keeps the *)
(* record its read answers from, so no end is only told.                   *)
(*                                                                         *)
(* A read is made in a task, so it begins, looks at the thing and lands    *)
(* apart. The bound may pass, or the wait be canceled, in between: a read  *)
(* decides at the bound only when it began after it, and writes only an    *)
(* open row. One task reads all open waits of a kind, so their steps come  *)
(* together there. Here each wait has its own, which allows all of that    *)
(* and more. A kind that hangs is a source that does not answer (`away`).  *)
(*                                                                         *)
(* An agent has one open wait per thing, so an ask made again after its    *)
(* answer was lost finds the first one. The agent's own cancel is quiet.   *)
(* The operator's wakes the agent, which may have ended its turn on it.    *)
(*                                                                         *)
(* A move may hold a wait for the agent, for a command it is about to end  *)
(* (ScriptCut.tla). The row says who asked, in `holder`. A command that    *)
(* goes on needs no such wait, so the move cancels it, which wakes nobody: *)
(* the agent never asked. But the agent may ask for the same thing, before *)
(* the move or after it. Then the one open wait is the agent's own, and no *)
(* move cancels it.                                                        *)
(*                                                                         *)
(* The wake is two writes in two tables: the row's end, then a Mailbox row *)
(* under the wait's own key. A crash between them leaves an ended row not  *)
(* marked told, which the next start tells again; the key makes the second *)
(* store no second message. Mailbox keeps its keys for good, so a wait's   *)
(* id is never given again. A tell with no answer may have stored it or    *)
(* not: the row stays untold, and it is told again.                        *)
(*                                                                         *)
(* Models CodingAgentFramework.Waits and its Waits.Table, and who holds a  *)
(* wait for a move (CodingAgentFramework.Mover.Cuts).                      *)
(*                                                                         *)
(* Left abstract: how Mailbox brings one stored row to a session once      *)
(* (Delivery.tla), here one step while the session is up. Time: a wait's   *)
(* bound passes at any moment (`BoundPasses`).                             *)
(* A session that never comes back: its wake stays queued in Mailbox. An   *)
(* ask whose thing reads ended is answered so and stores no row; one whose *)
(* thing cannot be read stores none either.                                *)
(*                                                                         *)
(* Left out: a delegate. Its turn's end with no work open is its report    *)
(* (Delegate.tla), and its name may start again. The agent here is a main  *)
(* session, whose name never runs again once it ended.                     *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_HeldWait_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Waits,       \* the waits the agent may ask for, each once
    Things,      \* what they wait on
    MaxCrashes,  \* the framework's restarts
    MaxGone,     \* how often the session is away: a move or a restart of it
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "CueOnly",        \* an end is known only from its cue, never read
    "TellInMemory",   \* an ended row is told only by the life that ended it
    "NoKey",          \* a wake told again is stored again
    "ToldUnsaid",     \* a tell with no answer marks its row told
    "PushToProcess",  \* the wake goes to the process, not through Mailbox
    "GoneIsEnded",    \* a thing with no record left reads as ended
    "NoBound",        \* a wait has no bound
    "WriteBlind",     \* a read that lands writes a row that has ended
    "EarlyRead",      \* a read from before the bound decides at the bound
    "SilentCancel",   \* the operator's cancel wakes no one
    "IdAgain",        \* a removed row's id is given to a later wait
    "AskTwice",       \* an ask again opens a second wait
    "CancelsAny",     \* a move cancels the wait that is there, whoever asked for it
    "NotTaken"        \* a wait that the agent asks for too stays the move's
}

ASSUME Break \in Breaks

VARIABLES
    on,       \* w -> the thing it waits on, chosen at the start
    src,      \* t -> "live", "ended", or "gone": no record of it is left
    ended,    \* ghost: the things that did end
    away,     \* the source does not answer now
    row,      \* w -> "none", "waiting", or how it ended
    due,      \* the waits whose bound passed
    late,     \* ghost: those of them whose thing had ended before
    read,     \* w -> its read under way: [says, due]. says is "none" with no
              \*   read, "asked" until it has looked
    quiet,    \* ghost: the waits whose end is told to no one, rightly
    holder,   \* the waits that a move holds, by their rows
    asked,    \* ghost: the waits that the agent asked for
    told,     \* the ended rows marked told
    msg,      \* w -> its Mailbox rows: [queued, taken, lost], each a count
    tree,     \* the framework: "up" or "down"
    crashes,
    mem,      \* what this life of the framework remembers: cues and ends
    sess,     \* the session: "up", "away" (a move, a restart) or "ended"
    gone      \* how often it was away

vars == <<on, src, ended, away, row, due, late, read, quiet, holder, asked,
          told, msg, tree, crashes, mem, sess, gone>>

source == <<src, ended, away>>
bound == <<due, late>>
framework == <<tree, crashes>>
session == <<sess, gone>>
whose == <<holder, asked>>

Final == {"ended", "unknown", "expired", "canceled"}
NoMsg == [queued |-> 0, taken |-> 0, lost |-> 0]
NoRead == [says |-> "none", due |-> FALSE]

\* The key of a wait's wake in Mailbox, and whether a wake is stored under it.
\* The key names the host too, `wait:<host>:<id>`. Each host has a table of its
\* own, and a Mailbox may serve several: a session that moved from one to
\* another could else meet one id twice, which is IdAgain.
Key(w) == IF Break = "IdAgain" THEN "wait:1" ELSE w
Stored(w) == \E v \in Waits : Key(v) = Key(w) /\ msg[v] # NoMsg

-----------------------------------------------------------------------------

\* A thing may have ended before anything here began.
Init ==
    /\ on \in [Waits -> Things]
    /\ src \in [Things -> {"live", "ended"}]
    /\ ended = {t \in Things : src[t] = "ended"}
    /\ away = FALSE
    /\ row = [w \in Waits |-> "none"]
    /\ due = {} /\ late = {} /\ quiet = {}
    /\ holder = {} /\ asked = {}
    /\ read = [w \in Waits |-> NoRead]
    /\ told = {}
    /\ msg = [w \in Waits |-> NoMsg]
    /\ tree = "up" /\ crashes = 0
    /\ mem = {}
    /\ sess = "up" /\ gone = 0

-----------------------------------------------------------------------------
(* The things *)

\* A thing ends, at any time or never. Its cue reaches a framework that is up.
ThingEnds(t) ==
    /\ src[t] = "live"
    /\ src' = [src EXCEPT ![t] = "ended"]
    /\ ended' = ended \cup {t}
    /\ mem' = IF tree = "up"
                THEN mem \cup {w \in Waits : on[w] = t /\ row[w] = "waiting"}
                ELSE mem
    /\ UNCHANGED <<on, whose, away, row, bound, read, quiet, told, msg, framework,
                   session>>

\* Its record goes: a log rotated away, a row removed, a host made anew.
RecordGoes(t) ==
    /\ src[t] # "gone"
    /\ src' = [src EXCEPT ![t] = "gone"]
    /\ UNCHANGED <<on, whose, ended, away, row, bound, read, quiet, told, msg,
                   framework, mem, session>>

\* The source stops answering, and may answer again.
Answers ==
    /\ away' = ~away
    /\ UNCHANGED <<on, whose, src, ended, row, bound, read, quiet, told, msg,
                   framework, mem, session>>

-----------------------------------------------------------------------------
(* The wait *)

\* The tool's call: the row is stored before it answers. An ask while a wait
\* for the same thing is open answers that one, so it is no step here.
Ask(w) ==
    /\ tree = "up" /\ sess = "up"
    /\ row[w] = "none"
    /\ \/ Break = "AskTwice"
       \/ \A v \in Waits : on[v] = on[w] => row[v] # "waiting"
    /\ row' = [row EXCEPT ![w] = "waiting"]
    /\ asked' = asked \cup {w}
    /\ UNCHANGED <<on, holder, source, bound, read, quiet, told, msg, framework, mem,
                   session>>

\* A move asks for the agent, whose turn may have ended. The row says that a move holds it.
MoveAsks(w) ==
    /\ tree = "up" /\ sess # "ended" /\ row[w] = "none"
    /\ \A v \in Waits : on[v] = on[w] => row[v] # "waiting"
    /\ row' = [row EXCEPT ![w] = "waiting"]
    /\ holder' = holder \cup {w}
    /\ UNCHANGED <<on, asked, source, bound, read, quiet, told, msg, framework, mem,
                   session>>

\* The agent asks for what a move waits on for it: that wait is its own from then on.
AskAgain(w) ==
    /\ tree = "up" /\ sess = "up" /\ row[w] = "waiting" /\ w \in holder
    /\ asked' = asked \cup {w}
    /\ holder' = IF Break = "NotTaken" THEN holder ELSE holder \ {w}
    /\ UNCHANGED <<on, source, row, bound, read, quiet, told, msg, framework, mem,
                   session>>

BoundPasses(w) ==
    /\ Break # "NoBound"
    /\ row[w] = "waiting" /\ w \notin due
    /\ due' = due \cup {w}
    /\ late' = IF on[w] \in ended THEN late \cup {w} ELSE late
    /\ UNCHANGED <<on, whose, source, row, read, quiet, told, msg, framework, mem,
                   session>>

\* What a read of the thing says now.
Reading(t) ==
    IF away THEN "no_answer"
    ELSE IF src[t] = "gone" /\ Break = "GoneIsEnded" THEN "ended"
    ELSE src[t]

Seen(w) ==
    IF Break = "CueOnly" THEN (IF w \in mem THEN "ended" ELSE "live")
    ELSE Reading(on[w])

\* A read in a task of its own, one at a time for a wait. It notes first
\* whether the bound had passed.
ReadBegins(w) ==
    /\ tree = "up" /\ row[w] = "waiting" /\ read[w] = NoRead
    /\ read' = [read EXCEPT ![w] = [says |-> "asked", due |-> w \in due]]
    /\ UNCHANGED <<on, whose, source, row, bound, quiet, told, msg, framework, mem,
                   session>>

ReadLooks(w) ==
    /\ tree = "up" /\ read[w].says = "asked"
    /\ read' = [read EXCEPT ![w].says = Seen(w)]
    /\ UNCHANGED <<on, whose, source, row, bound, quiet, told, msg, framework, mem,
                   session>>

\* What the read decides: an end and a missing record at once, a live thing
\* or no answer only at the bound.
Outcome(w) ==
    LET past == IF Break = "EarlyRead" THEN w \in due ELSE read[w].due IN
    CASE read[w].says = "ended" -> "ended"
      [] read[w].says = "gone" -> "unknown"
      [] read[w].says = "live" /\ past -> "expired"
      [] read[w].says = "no_answer" /\ past -> "unknown"
      [] OTHER -> "waiting"

\* It writes a row that is still open, and leaves one that ended meanwhile.
ReadLands(w) ==
    LET writes == /\ Outcome(w) # "waiting"
                  /\ row[w] = "waiting" \/ Break = "WriteBlind"
    IN
    /\ tree = "up" /\ read[w].says \notin {"none", "asked"}
    /\ read' = [read EXCEPT ![w] = NoRead]
    /\ row' = IF writes THEN [row EXCEPT ![w] = Outcome(w)] ELSE row
    /\ mem' = IF writes THEN mem \cup {w} ELSE mem
    /\ UNCHANGED <<on, whose, source, bound, quiet, told, msg, framework, session>>

\* The agent takes its wait back; it is not woken for it.
Cancel(w) ==
    /\ tree = "up" /\ sess = "up" /\ row[w] = "waiting"
    /\ row' = [row EXCEPT ![w] = "canceled"]
    /\ told' = told \cup {w} /\ quiet' = quiet \cup {w}
    /\ UNCHANGED <<on, whose, source, bound, read, msg, framework, mem, session>>

\* The command goes on, so the move takes its wait back. Nobody asked for that wake.
MoveCancels(w) ==
    /\ tree = "up" /\ row[w] = "waiting" /\ (w \in holder \/ Break = "CancelsAny")
    /\ row' = [row EXCEPT ![w] = "canceled"]
    /\ told' = told \cup {w} /\ quiet' = quiet \cup ({w} \ asked)
    /\ UNCHANGED <<on, whose, source, bound, read, msg, framework, mem, session>>

\* The operator cancels it. The agent does not know, so it is woken.
OperatorCancels(w) ==
    /\ tree = "up" /\ sess # "ended" /\ row[w] = "waiting"
    /\ row' = [row EXCEPT ![w] = "canceled"]
    /\ told' = IF Break = "SilentCancel" THEN told \cup {w} ELSE told
    /\ mem' = mem \cup {w}
    /\ UNCHANGED <<on, whose, source, bound, read, quiet, msg, framework, session>>

\* The wake is stored in Mailbox, under the wait's key: a second store of it
\* is none. To an agent that ended Mailbox refuses it, and the row says lost.
Tell(w) ==
    /\ tree = "up" /\ row[w] \in Final /\ w \notin told
    /\ Break = "TellInMemory" => w \in mem
    /\ msg' =
         IF Stored(w) /\ Break # "NoKey" THEN msg
         ELSE IF sess = "ended" \/ (Break = "PushToProcess" /\ sess # "up")
           THEN [msg EXCEPT ![w].lost = @ + 1]
         ELSE [msg EXCEPT ![w].queued = @ + 1]
    /\ UNCHANGED <<on, whose, source, row, bound, read, quiet, told, framework, mem,
                   session>>

\* A write of its own, after the store answered.
MarkTold(w) ==
    /\ tree = "up" /\ row[w] \in Final /\ w \notin told
    /\ Stored(w) \/ Break = "ToldUnsaid"
    /\ told' = told \cup {w}
    /\ UNCHANGED <<on, whose, source, row, bound, read, quiet, msg, framework, mem,
                   session>>

-----------------------------------------------------------------------------
(* The session and the framework *)

\* Mailbox hands a queued row to a session that is up and not moving.
Take(w) ==
    /\ tree = "up" /\ sess = "up" /\ msg[w].queued > 0
    /\ msg' = [msg EXCEPT ![w].queued = @ - 1, ![w].taken = @ + 1]
    /\ UNCHANGED <<on, whose, source, row, bound, read, quiet, told, framework, mem,
                   session>>

SessionLeaves ==
    /\ sess = "up" /\ gone < MaxGone
    /\ sess' = "away" /\ gone' = gone + 1
    /\ UNCHANGED <<on, whose, source, row, bound, read, quiet, told, msg, framework,
                   mem>>

SessionBack ==
    /\ sess = "away" /\ sess' = "up"
    /\ UNCHANGED <<on, whose, source, row, bound, read, quiet, told, msg, framework,
                   mem, gone>>

\* The agent ends for good. Mailbox ends its queued rows, each named lost.
AgentEnds ==
    /\ tree = "up" /\ sess = "up" /\ sess' = "ended"
    /\ msg' = [w \in Waits |->
         [msg[w] EXCEPT !.queued = 0, !.lost = @ + msg[w].queued]]
    /\ UNCHANGED <<on, whose, source, row, bound, read, quiet, told, framework, mem,
                   gone>>

\* Its open waits are canceled: none is read for no one.
OwnerEnded(w) ==
    /\ tree = "up" /\ sess = "ended" /\ row[w] = "waiting"
    /\ row' = [row EXCEPT ![w] = "canceled"]
    /\ told' = told \cup {w} /\ quiet' = quiet \cup {w}
    /\ UNCHANGED <<on, whose, source, bound, read, msg, framework, mem, session>>

\* A read under way goes with the framework's life.
Crash ==
    /\ tree = "up" /\ crashes < MaxCrashes
    /\ tree' = "down" /\ crashes' = crashes + 1 /\ mem' = {}
    /\ read' = [w \in Waits |-> NoRead]
    /\ UNCHANGED <<on, whose, source, row, bound, quiet, told, msg, session>>

Recover ==
    /\ tree = "down" /\ tree' = "up"
    /\ UNCHANGED <<on, whose, source, row, bound, read, quiet, told, msg, crashes, mem,
                   session>>

Next ==
    \/ \E t \in Things :
         ThingEnds(t) \/ RecordGoes(t)
    \/ Answers
    \/ \E w \in Waits :
         \/ Ask(w) \/ MoveAsks(w) \/ AskAgain(w) \/ MoveCancels(w) \/ BoundPasses(w)
         \/ ReadBegins(w) \/ ReadLooks(w) \/ ReadLands(w)
         \/ Cancel(w) \/ OperatorCancels(w) \/ OwnerEnded(w)
         \/ Tell(w) \/ MarkTold(w) \/ Take(w)
    \/ SessionLeaves \/ SessionBack \/ AgentEnds \/ Crash \/ Recover

\* No fairness on a thing's end, a source's answer, the agent's calls, the
\* operator's cancel or a crash. The framework's own steps go on, and a session away comes back.
Fairness ==
    /\ WF_vars(Recover) /\ WF_vars(SessionBack)
    /\ \A w \in Waits :
         /\ WF_vars(BoundPasses(w))
         /\ WF_vars(ReadBegins(w)) /\ WF_vars(ReadLooks(w))
         /\ WF_vars(ReadLands(w))
         /\ WF_vars(Tell(w) /\ ~Stored(w)) /\ WF_vars(MarkTold(w))
         /\ WF_vars(OwnerEnded(w)) /\ SF_vars(Take(w))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ on \in [Waits -> Things]
    /\ src \in [Things -> {"live", "ended", "gone"}]
    /\ ended \subseteq Things
    /\ away \in BOOLEAN
    /\ row \in [Waits -> {"none", "waiting"} \cup Final]
    /\ read \in [Waits -> [says : {"none", "asked", "live", "ended", "gone",
                                   "no_answer"},
                           due : BOOLEAN]]
    /\ due \subseteq Waits /\ late \subseteq due /\ quiet \subseteq Waits
    /\ told \subseteq Waits /\ mem \subseteq Waits
    /\ holder \subseteq Waits /\ asked \subseteq Waits
    /\ tree \in {"up", "down"} /\ crashes \in 0..MaxCrashes
    /\ sess \in {"up", "away", "ended"} /\ gone \in 0..MaxGone

\* One wake per wait, whatever is told again.
WakeOnce ==
    \A w \in Waits : msg[w].queued + msg[w].taken + msg[w].lost <= 1

\* A wait says ended only of a thing that ended.
EndedIsReal == \A w \in Waits : row[w] = "ended" => on[w] \in ended

\* A wait says expired only of a thing that still ran when its bound passed:
\* an end that could be read is never called a bound passed.
ExpiredIsLive == \A w \in Waits : row[w] = "expired" => w \notin late

\* An agent has one open wait for a thing.
OneOpen ==
    \A v, w \in Waits :
        v # w /\ on[v] = on[w] => ~(row[v] = "waiting" /\ row[w] = "waiting")

\* A row marked told has its own wake in Mailbox, or is told to no one.
ToldIsStored == \A w \in told : w \in quiet \/ msg[w] # NoMsg

\* A wait taken back wakes no one, and how a wait ended never changes.
QuietStays == \A w \in quiet : msg[w] = NoMsg

EndStands ==
    [][\A w \in Waits : row[w] \in Final => row'[w] = row[w]]_vars

\* A wake is lost only when the agent it was for ended.
LostIsNamed == \A w \in Waits : msg[w].lost > 0 => sess = "ended"

\* Every wait ends, and its agent is woken by it or has ended.
EveryWaitEnds ==
    \A w \in Waits : row[w] = "waiting" ~> row[w] \in Final

EveryEndWakes ==
    \A w \in Waits :
        row[w] \in Final /\ w \notin quiet
            ~> msg[w].taken = 1 \/ sess = "ended"

=============================================================================
