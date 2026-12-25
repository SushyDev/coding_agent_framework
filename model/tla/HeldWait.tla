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
(* The wake is two writes in two tables: the row's end, then a Mailbox row *)
(* under the wait's own key. A crash between them leaves an ended row not  *)
(* marked told, which the next start tells again; the key makes the second *)
(* store no second message.                                                *)
(*                                                                         *)
(* Models CodingAgentFramework.Waits and its table, not built yet: the     *)
(* shape is in docs/build-notes/F-888.md.                                  *)
(*                                                                         *)
(* Left abstract: how Mailbox brings one stored row to a session once      *)
(* (Delivery.tla), here one step while the session is up. Time: a wait's   *)
(* bound passes at any moment (`BoundPasses`).                             *)
(* A session that never comes back: its wake stays queued in Mailbox.      *)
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
    "PushToProcess",  \* the wake goes to the process, not through Mailbox
    "GoneIsEnded",    \* a thing with no record left reads as ended
    "NoBound"         \* a wait has no bound
}

ASSUME Break \in Breaks

VARIABLES
    on,       \* w -> the thing it waits on, chosen at the start
    src,      \* t -> "live", "ended", or "gone": no record of it is left
    ended,    \* ghost: the things that did end
    away,     \* the source does not answer now
    row,      \* w -> "none", "waiting", or how it ended
    due,      \* the waits whose bound passed
    read,     \* ghost, w -> what the read that ended it said
    told,     \* the ended rows marked told
    msg,      \* w -> its Mailbox rows: [queued, taken, lost], each a count
    tree,     \* the framework: "up" or "down"
    crashes,
    mem,      \* what this life of the framework remembers: cues and ends
    sess,     \* the session: "up", "away" (a move, a restart) or "ended"
    gone      \* how often it was away

vars == <<on, src, ended, away, row, due, read, told, msg, tree, crashes,
          mem, sess, gone>>

source == <<src, ended, away>>
framework == <<tree, crashes>>
session == <<sess, gone>>

Final == {"ended", "unknown", "expired", "canceled"}
NoMsg == [queued |-> 0, taken |-> 0, lost |-> 0]

-----------------------------------------------------------------------------

\* A thing may have ended before anything here began.
Init ==
    /\ on \in [Waits -> Things]
    /\ src \in [Things -> {"live", "ended"}]
    /\ ended = {t \in Things : src[t] = "ended"}
    /\ away = FALSE
    /\ row = [w \in Waits |-> "none"]
    /\ due = {}
    /\ read = [w \in Waits |-> "none"]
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
    /\ UNCHANGED <<on, away, row, due, read, told, msg, framework, session>>

\* Its record goes: a log rotated away, a row removed, a host made anew.
RecordGoes(t) ==
    /\ src[t] # "gone"
    /\ src' = [src EXCEPT ![t] = "gone"]
    /\ UNCHANGED <<on, ended, away, row, due, read, told, msg,
                   framework, mem, session>>

\* The source stops answering, and may answer again.
Answers ==
    /\ away' = ~away
    /\ UNCHANGED <<on, src, ended, row, due, read, told, msg,
                   framework, mem, session>>

-----------------------------------------------------------------------------
(* The wait *)

\* The tool's call: the row is stored before it answers. An ask again for the
\* same thing answers the row that stands, so it is no step here.
Ask(w) ==
    /\ tree = "up" /\ sess = "up"
    /\ row[w] = "none"
    /\ row' = [row EXCEPT ![w] = "waiting"]
    /\ UNCHANGED <<on, source, due, read, told, msg, framework, mem, session>>

BoundPasses(w) ==
    /\ Break # "NoBound"
    /\ row[w] = "waiting" /\ w \notin due
    /\ due' = due \cup {w}
    /\ UNCHANGED <<on, source, row, read, told, msg, framework, mem, session>>

\* What a read of the thing says now.
Reading(t) ==
    IF away THEN "no_answer"
    ELSE IF src[t] = "gone" /\ Break = "GoneIsEnded" THEN "ended"
    ELSE src[t]

Seen(w) ==
    IF Break = "CueOnly" THEN (IF w \in mem THEN "ended" ELSE "live")
    ELSE Reading(on[w])

\* What the read decides: an end and a missing record at once, a live thing
\* or no answer only at the bound. The bound's own read is the last one.
Outcome(w) ==
    CASE Seen(w) = "ended" -> "ended"
      [] Seen(w) = "gone" -> "unknown"
      [] Seen(w) = "live" /\ w \in due -> "expired"
      [] Seen(w) = "no_answer" /\ w \in due -> "unknown"
      [] OTHER -> "waiting"

Settle(w) ==
    /\ tree = "up" /\ row[w] = "waiting" /\ sess # "ended"
    /\ Outcome(w) # "waiting"
    /\ row' = [row EXCEPT ![w] = Outcome(w)]
    /\ read' = [read EXCEPT ![w] = IF away THEN "no_answer" ELSE src[on[w]]]
    /\ mem' = mem \cup {w}
    /\ UNCHANGED <<on, source, due, told, msg, framework, session>>

\* The agent takes its wait back; it is not woken for it.
Cancel(w) ==
    /\ tree = "up" /\ sess = "up" /\ row[w] = "waiting"
    /\ row' = [row EXCEPT ![w] = "canceled"]
    /\ told' = told \cup {w}
    /\ UNCHANGED <<on, source, due, read, msg, framework, mem, session>>

\* The wake is stored in Mailbox, under the wait's key: a second store of it
\* is none. To an agent that ended Mailbox refuses it, and the row says lost.
Tell(w) ==
    /\ tree = "up" /\ row[w] \in Final /\ w \notin told
    /\ Break = "TellInMemory" => w \in mem
    /\ msg' =
         IF msg[w] # NoMsg /\ Break # "NoKey" THEN msg
         ELSE IF sess = "ended" \/ (Break = "PushToProcess" /\ sess # "up")
           THEN [msg EXCEPT ![w].lost = @ + 1]
         ELSE [msg EXCEPT ![w].queued = @ + 1]
    /\ UNCHANGED <<on, source, row, due, read, told, framework, mem, session>>

\* A write of its own, after the store answered.
MarkTold(w) ==
    /\ tree = "up" /\ row[w] \in Final /\ w \notin told
    /\ msg[w] # NoMsg
    /\ told' = told \cup {w}
    /\ UNCHANGED <<on, source, row, due, read, msg, framework, mem, session>>

-----------------------------------------------------------------------------
(* The session and the framework *)

\* Mailbox hands a queued row to a session that is up and not moving.
Take(w) ==
    /\ tree = "up" /\ sess = "up" /\ msg[w].queued > 0
    /\ msg' = [msg EXCEPT ![w].queued = @ - 1, ![w].taken = @ + 1]
    /\ UNCHANGED <<on, source, row, due, read, told, framework, mem, session>>

SessionLeaves ==
    /\ sess = "up" /\ gone < MaxGone
    /\ sess' = "away" /\ gone' = gone + 1
    /\ UNCHANGED <<on, source, row, due, read, told, msg, framework, mem>>

SessionBack ==
    /\ sess = "away" /\ sess' = "up"
    /\ UNCHANGED <<on, source, row, due, read, told, msg, framework, mem, gone>>

\* The agent ends for good. Mailbox ends its queued rows, each named lost.
AgentEnds ==
    /\ tree = "up" /\ sess = "up" /\ sess' = "ended"
    /\ msg' = [w \in Waits |->
         [msg[w] EXCEPT !.queued = 0, !.lost = @ + msg[w].queued]]
    /\ UNCHANGED <<on, source, row, due, read, told, framework, mem, gone>>

\* Its open waits are canceled: none is read for no one.
OwnerEnded(w) ==
    /\ tree = "up" /\ sess = "ended" /\ row[w] = "waiting"
    /\ row' = [row EXCEPT ![w] = "canceled"]
    /\ told' = told \cup {w}
    /\ UNCHANGED <<on, source, due, read, msg, framework, mem, session>>

Crash ==
    /\ tree = "up" /\ crashes < MaxCrashes
    /\ tree' = "down" /\ crashes' = crashes + 1 /\ mem' = {}
    /\ UNCHANGED <<on, source, row, due, read, told, msg, session>>

Recover ==
    /\ tree = "down" /\ tree' = "up"
    /\ UNCHANGED <<on, source, row, due, read, told, msg, crashes, mem, session>>

Next ==
    \/ \E t \in Things :
         ThingEnds(t) \/ RecordGoes(t)
    \/ Answers
    \/ \E w \in Waits :
         \/ Ask(w) \/ BoundPasses(w) \/ Settle(w) \/ Cancel(w)
         \/ Tell(w) \/ MarkTold(w) \/ Take(w) \/ OwnerEnded(w)
    \/ SessionLeaves \/ SessionBack \/ AgentEnds \/ Crash \/ Recover

\* No fairness on a thing's end, a source's answer, the agent's calls or a
\* crash. The framework's own steps go on, and a session away comes back.
Fairness ==
    /\ WF_vars(Recover) /\ WF_vars(SessionBack)
    /\ \A w \in Waits :
         /\ WF_vars(BoundPasses(w)) /\ WF_vars(Settle(w))
         /\ WF_vars(Tell(w) /\ msg[w] = NoMsg) /\ WF_vars(MarkTold(w))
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
    /\ read \in [Waits -> {"none", "live", "ended", "gone", "no_answer"}]
    /\ due \subseteq Waits /\ told \subseteq Waits /\ mem \subseteq Waits
    /\ tree \in {"up", "down"} /\ crashes \in 0..MaxCrashes
    /\ sess \in {"up", "away", "ended"} /\ gone \in 0..MaxGone

\* One wake per wait, whatever is told again.
WakeOnce ==
    \A w \in Waits : msg[w].queued + msg[w].taken + msg[w].lost <= 1

\* A wait says ended only of a thing that ended.
EndedIsReal == \A w \in Waits : row[w] = "ended" => on[w] \in ended

\* A wait says expired only of a thing its last read found live: an end that
\* could be read is never called a bound passed.
ExpiredIsLive == \A w \in Waits : row[w] = "expired" => read[w] = "live"

\* A wake is lost only when the agent it was for ended.
LostIsNamed == \A w \in Waits : msg[w].lost > 0 => sess = "ended"

\* Every wait ends, and its agent is woken by it or has ended.
EveryWaitEnds ==
    \A w \in Waits : row[w] = "waiting" ~> row[w] \in Final

EveryEndWakes ==
    \A w \in Waits :
        row[w] \in Final \ {"canceled"} ~> msg[w].taken = 1 \/ sess = "ended"

=============================================================================
