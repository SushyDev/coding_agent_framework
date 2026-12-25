-------------------------- MODULE BackgroundOwner --------------------------
(***************************************************************************)
(* Every background command of a session has an owner, is named while it   *)
(* runs, and can be stopped by a person (F-888).                           *)
(*                                                                         *)
(* The main path is a parked subagent. It starts a command, ends its turn  *)
(* and is parked: Claude Code keeps the command running and wakes the      *)
(* subagent when it ends, and the subagent may start more. The framework   *)
(* records who started each. At a park it tells the session once for each  *)
(* command, with no wake. It wakes the session only for a command still    *)
(* running a short bound after the park.                                   *)
(*                                                                         *)
(* A command that runs on is named again at every bound (1 h, 2 h, 4 h),   *)
(* from the second on also to whom the agent answers to: its parent, or    *)
(* the operator. An agent or the operator may say to keep it, for a time.  *)
(*                                                                         *)
(* The framework ends no work on its own. A person's stop ends any         *)
(* command: TERM, then KILL, each by pid and start time, since a pid alone *)
(* may be another program's by then. The stop is a row, so a restart in    *)
(* the middle of it goes on. A move ends by itself only what the framework *)
(* declared a wait, stored first as a held wait (HeldWait.tla). A text     *)
(* that looks like a wait is shown to people and decides nothing.          *)
(*                                                                         *)
(* The record comes from a hook, which is lost while the framework is      *)
(* down. So the running commands are read too: one with no record becomes  *)
(* the session's own. So does one that outlived its session's process.     *)
(* The hook may also come late: a stop of another agent of the session can *)
(* list a command before that command's own hook is heard. Its hook then   *)
(* still says who owns it.                                                 *)
(*                                                                         *)
(* Models CodingAgentFramework.Backgrounds and its table, and the blockers *)
(* of CodingAgentFramework.Mover's drain: the shape is in                  *)
(* docs/build-notes/F-888.md.                                              *)
(*                                                                         *)
(* Left abstract: the move's own phases (Move.tla): here it is asked, and  *)
(* done once nothing runs. A tell's two writes (HeldWait.tla's Tell), and  *)
(* the way of a stored notice to its session (Delivery.tla). Who may stop  *)
(* or keep (Grants). A host whose processes cannot be read. A child that   *)
(* left its command's group. A process that KILL does not end.             *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_BackgroundOwner_<value>.cfg that TLC must fail.             *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Commands,     \* the background commands, each started once at most
    Subagents,
    With,         \* the parts this configuration runs (see Parts)
    MaxAge,       \* how many of a command's bounds may pass
    MaxCrashes,   \* the framework's restarts
    MaxMoves,
    MaxReplaced,  \* how often the session's process dies with commands open
    Break         \* "none", or the guard removed (see Breaks)

Parts == {"age", "keep", "stop", "declare"}

Breaks == {
    "none",
    "LeftParked",        \* a park is told to no one: Claude Code's behavior
    "WakeAtPark",        \* every park wakes the session
    "NotedPerSubagent",  \* a park is told once per subagent, not per command
    "NeverWakes",        \* a command left past the short bound wakes no one
    "NamedOnce",         \* only the first bound is named
    "NamedToAgentOnly",  \* the later bounds are not told to its parent
    "KeepIgnored",       \* a kept command is named all the same
    "KeepForever",       \* a keep has no end
    "TermOnly",          \* a stop sends no KILL
    "StopInMemory",      \* a restart forgets a stop on its way
    "HooksOnly",         \* a command the hook did not record is never found
    "FirstRowWins",      \* a hook that comes after its command was found is dropped
    "RowsGoWithSession", \* a replaced session's rows are dropped
    "RecordOnly",        \* a move names the recorded, not the running
    "GuessFromText",     \* a command that looks like a wait is taken as one
    "WaitsHold",         \* a move ends no declared wait
    "EndBeforeStore",    \* a declared wait is ended before it is stored
    "PidAlone"           \* a signal goes by pid, whatever its start time
}

ASSUME Break \in Breaks
ASSUME With \subseteq Parts

Session == "session"
Owners == Subagents \cup {Session}
ASSUME Session \notin Subagents

VARIABLES
    sub,       \* a -> "running", "parked" or "ended"
    known,     \* a -> the same, as the framework last read it
    proc,      \* c -> "none", "running" or "gone"
    starter,   \* ghost, c -> who started it
    declared,  \* the commands whose whole text the framework wrote, to wait
    looks,     \* the commands whose text looks like a wait
    left,      \* the commands that outlived their session's process
    owner,     \* c -> its recorded owner, "none" with no record
    hook,      \* the commands whose hook is posted and not heard yet
    told,      \* c -> "no", "own" (told it is the session's) or "left"
    noted,     \* the commands whose park the session was told, with no wake
    late,      \* the commands past the short bound of the present park
    woke,      \* the commands the session was woken for
    age,       \* c -> how many of its bounds passed
    named,     \* c -> the last bound it was named at
    up,        \* the commands named to the agent's parent too
    kept,      \* the commands someone said to keep, until a time
    stop,      \* c -> a person's stop: "none", "asked", "termed" or its answer
    asked,     \* ghost: the commands a person asked to stop
    held,      \* the declared waits stored as held waits
    aim,       \* the commands a move's signal is on its way to
    reused,    \* the gone commands whose pid another program took
    hit,       \* ghost: a signal reached another program
    cut,       \* ghost: the work the framework ended with no one's word
    move,      \* "none" or "asked"
    moves,
    missed,    \* ghost: what ran at a move's ask and its answer left out
    replaced,
    tree,      \* the framework: "up" or "down"
    crashes

agents == <<sub, known>>
text == <<starter, declared, looks>>
record == <<owner, hook, told>>
parks == <<noted, woke>>
bounds == <<age, named, up, kept>>
stops == <<stop, asked>>
waits == <<held, aim>>
signals == <<hit, cut>>
moving == <<move, moves, missed>>
framework == <<tree, crashes>>

vars == <<agents, proc, text, left, record, parks, late, bounds, stops, waits,
          reused, signals, moving, replaced, framework>>

Running == {c \in Commands : proc[c] = "running"}
Parked(c) == starter[c] \in Subagents /\ sub[starter[c]] = "parked"

-----------------------------------------------------------------------------

Init ==
    /\ sub = [a \in Subagents |-> "running"] /\ known = sub
    /\ proc = [c \in Commands |-> "none"]
    /\ starter = [c \in Commands |-> "none"]
    /\ declared = {}
    \* Only GuessFromText reads a text, so only it varies them.
    /\ looks \in IF Break = "GuessFromText" THEN SUBSET Commands ELSE {{}}
    /\ left = {}
    /\ owner = [c \in Commands |-> "none"]
    /\ hook = {}
    /\ told = [c \in Commands |-> "no"]
    /\ noted = {} /\ late = {} /\ woke = {}
    /\ age = [c \in Commands |-> 0] /\ named = age
    /\ up = {} /\ kept = {}
    /\ stop = [c \in Commands |-> "none"] /\ asked = {}
    /\ held = {} /\ aim = {} /\ reused = {}
    /\ hit = FALSE /\ cut = {}
    /\ move = "none" /\ moves = 0 /\ missed = {}
    /\ replaced = 0
    /\ tree = "up" /\ crashes = 0

-----------------------------------------------------------------------------
(* The session *)

\* A background call of a running subagent or of the session's own turn. Its
\* hook names the starter (Record); with the framework down no one hears it.
\* During a move the framework denies the call.
Start(c, a) ==
    /\ proc[c] = "none" /\ move = "none"
    /\ a \in Subagents => sub[a] = "running"
    /\ proc' = [proc EXCEPT ![c] = "running"]
    /\ starter' = [starter EXCEPT ![c] = a]
    /\ \/ declared' = declared
       \/ "declare" \in With /\ declared' = declared \cup {c}
    /\ hook' = IF tree = "up" THEN hook \cup {c} ELSE hook
    /\ UNCHANGED <<agents, looks, left, owner, told, parks, late, bounds, stops, waits,
                   reused, signals, moving, replaced, framework>>

\* A command is gone, by whatever way: Claude Code wakes its parked subagent.
\* That park is over, and so is its short bound.
Gone(c) ==
    /\ proc' = [proc EXCEPT ![c] = "gone"]
    /\ IF Parked(c)
         THEN /\ sub' = [sub EXCEPT ![starter[c]] = "running"]
              /\ late' = {d \in late : starter[d] # starter[c]}
         ELSE UNCHANGED <<sub, late>>

\* It ends by itself, or the agent stops it.
Ends(c) ==
    /\ proc[c] = "running" /\ Gone(c)
    /\ UNCHANGED <<known, text, left, record, parks, bounds, stops, waits,
                   reused, signals, moving, replaced, framework>>

PidTaken(c) ==
    /\ proc[c] = "gone" /\ c \notin reused
    /\ reused' = reused \cup {c}
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, bounds, stops,
                   waits, signals, moving, replaced, framework>>

\* A subagent ends its turn: parked while a command of it runs, else ended.
TurnEnds(a) ==
    /\ sub[a] = "running"
    /\ sub' = [sub EXCEPT ![a] =
         IF \E c \in Running : starter[c] = a THEN "parked" ELSE "ended"]
    /\ UNCHANGED <<known, proc, text, left, record, parks, late, bounds, stops,
                   waits, reused, signals, moving, replaced, framework>>

\* The session's process dies and another takes its place: a crash, or a move
\* of one gone at its limit. No subagent outlives it; a command may.
Replaced(S) ==
    /\ replaced < MaxReplaced /\ move = "none" /\ Running # {}
    /\ replaced' = replaced + 1
    /\ S \subseteq Running
    /\ proc' = [c \in Commands |->
         IF c \in Running \ S THEN "gone" ELSE proc[c]]
    /\ left' = left \cup S
    /\ sub' = [a \in Subagents |-> "ended"]
    /\ late' = {}
    /\ owner' = IF Break = "RowsGoWithSession"
                  THEN [c \in Commands |-> "none"] ELSE owner
    /\ UNCHANGED <<known, text, hook, told, parks, bounds, stops, waits, reused,
                   signals, moving, framework>>

-----------------------------------------------------------------------------
(* The framework: owners and parks *)

\* The hook is heard: the row has its owner, also when the command was found and
\* told of before. One told to be left by a process that is gone stays the
\* session's: its subagent went with that process.
Record(c) ==
    /\ tree = "up" /\ c \in hook
    /\ hook' = hook \ {c}
    /\ owner' = IF told[c] = "left" \/ (Break = "FirstRowWins" /\ owner[c] # "none")
                  THEN owner ELSE [owner EXCEPT ![c] = starter[c]]
    /\ UNCHANGED <<agents, proc, text, left, told, parks, late, bounds, stops,
                   waits, reused, signals, moving, replaced, framework>>

\* What a subagent does now, by its hooks or, after a restart, its transcript.
Learn(a) ==
    /\ tree = "up" /\ known[a] # sub[a]
    /\ known' = [known EXCEPT ![a] = sub[a]]
    /\ UNCHANGED <<sub, proc, text, left, record, parks, late, bounds, stops,
                   waits, reused, signals, moving, replaced, framework>>

KnownParked(c) == owner[c] \in Subagents /\ known[owner[c]] = "parked"

\* One notice for each command, stored with no wake.
NotePark(c) ==
    /\ Break # "LeftParked"
    /\ tree = "up" /\ proc[c] = "running" /\ KnownParked(c) /\ c \notin noted
    /\ Break = "NotedPerSubagent" =>
         \A d \in noted : starter[d] # starter[c]
    /\ noted' = noted \cup {c}
    /\ woke' = IF Break = "WakeAtPark" THEN woke \cup {c} ELSE woke
    /\ UNCHANGED <<agents, proc, text, left, record, late, bounds, stops, waits,
                   reused, signals, moving, replaced, framework>>

ShortBoundPasses(c) ==
    /\ proc[c] = "running" /\ Parked(c) /\ c \notin late
    /\ late' = late \cup {c}
    /\ UNCHANGED <<agents, proc, text, left, record, parks, bounds, stops, waits,
                   reused, signals, moving, replaced, framework>>

WakeFor(c) ==
    /\ Break # "NeverWakes"
    /\ tree = "up" /\ proc[c] = "running" /\ KnownParked(c)
    /\ c \in late \ (woke \cup kept)
    /\ woke' = woke \cup {c}
    /\ UNCHANGED <<agents, proc, text, left, record, noted, late, bounds, stops,
                   waits, reused, signals, moving, replaced, framework>>

\* The session owns it from now on, and is told: a command with no record, or
\* of a subagent that ended, or one that outlived its session's process.
Adopt(c) ==
    /\ tree = "up" /\ proc[c] = "running"
    /\ \/ owner[c] = "none" /\ Break # "HooksOnly" /\ c \notin left
       \/ owner[c] \in Subagents /\ known[owner[c]] = "ended"
       \/ c \in left /\ told[c] # "left" /\ Break # "RowsGoWithSession"
    /\ owner' = [owner EXCEPT ![c] = Session]
    /\ told' = [told EXCEPT ![c] = IF c \in left THEN "left" ELSE "own"]
    /\ UNCHANGED <<agents, proc, text, left, hook, parks, late, bounds, stops, waits,
                   reused, signals, moving, replaced, framework>>

-----------------------------------------------------------------------------
(* The framework: bounds and a keep *)

BoundPasses(c) ==
    /\ "age" \in With
    /\ proc[c] = "running" /\ age[c] < MaxAge
    /\ age' = [age EXCEPT ![c] = @ + 1]
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, named, up, kept,
                   stops, waits, reused, signals, moving, replaced, framework>>

\* Bounds that passed while it was kept, or the framework down, are one name.
Name(c) ==
    /\ tree = "up" /\ proc[c] = "running" /\ named[c] < age[c]
    /\ c \notin kept \/ Break = "KeepIgnored"
    /\ Break = "NamedOnce" => named[c] = 0
    /\ named' = [named EXCEPT ![c] = age[c]]
    /\ up' = IF age[c] > 1 /\ Break # "NamedToAgentOnly" THEN up \cup {c} ELSE up
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, age, kept, stops,
                   waits, reused, signals, moving, replaced, framework>>

Keep(c) ==
    /\ "keep" \in With
    /\ tree = "up" /\ proc[c] = "running" /\ c \notin kept
    /\ kept' = kept \cup {c}
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, age, named, up,
                   stops, waits, reused, signals, moving, replaced, framework>>

KeepEnds(c) ==
    /\ Break # "KeepForever"
    /\ c \in kept /\ kept' = kept \ {c}
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, age, named, up,
                   stops, waits, reused, signals, moving, replaced, framework>>

-----------------------------------------------------------------------------
(* A person's stop *)

StopWay == {"asked", "termed"}
StopAnswers == {"stopped", "gone"}

\* Written on the row before any signal. A stop under way is not asked again.
StopAsk(c) ==
    /\ "stop" \in With
    /\ tree = "up" /\ proc[c] # "none" /\ stop[c] \notin StopWay
    /\ c \notin asked \/ proc[c] = "running"
    /\ stop' = [stop EXCEPT ![c] = "asked"]
    /\ asked' = asked \cup {c}
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, bounds, waits,
                   reused, signals, moving, replaced, framework>>

\* The process at that pid is checked by its start time as each signal goes.
Hits(c) == hit \/ (Break = "PidAlone" /\ proc[c] = "gone" /\ c \in reused)

\* TERM: the command ends of it, or does not.
StopTerm(c) ==
    /\ tree = "up" /\ stop[c] = "asked"
    /\ hit' = Hits(c)
    /\ IF proc[c] = "running"
         THEN /\ stop' = [stop EXCEPT ![c] = "termed"]
              /\ Gone(c) \/ UNCHANGED <<proc, sub, late>>
         ELSE /\ stop' = [stop EXCEPT ![c] = "gone"]
              /\ UNCHANGED <<proc, sub, late>>
    /\ UNCHANGED <<known, text, left, record, parks, bounds, asked, waits,
                   reused, cut, moving, replaced, framework>>

\* Its grace over, KILL; or it was read gone. Then the stop has its answer.
StopKill(c) ==
    /\ tree = "up" /\ stop[c] = "termed"
    /\ Break = "TermOnly" => proc[c] = "gone"
    /\ hit' = Hits(c)
    /\ stop' = [stop EXCEPT ![c] = "stopped"]
    /\ IF proc[c] = "running" THEN Gone(c) ELSE UNCHANGED <<proc, sub, late>>
    /\ UNCHANGED <<known, text, left, record, parks, bounds, asked, waits,
                   reused, cut, moving, replaced, framework>>

-----------------------------------------------------------------------------
(* The framework: a move *)

\* The answer names every command that runs, by the process groups.
MoveAsked ==
    /\ tree = "up" /\ move = "none" /\ moves < MaxMoves
    /\ move' = "asked" /\ moves' = moves + 1
    /\ missed' = IF Break = "RecordOnly"
                   THEN {c \in Running : owner[c] = "none"} ELSE {}
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, bounds, stops,
                   waits, reused, signals, replaced, framework>>

OnlyWaits(c) ==
    c \in declared \/ (Break = "GuessFromText" /\ c \in looks)

\* A declared wait is stored as a held wait before anything ends it.
Store(c) ==
    /\ tree = "up" /\ move = "asked" /\ proc[c] = "running"
    /\ OnlyWaits(c) /\ c \notin held
    /\ held' = held \cup {c}
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, bounds, stops,
                   aim, reused, signals, moving, replaced, framework>>

\* The end is chosen by a read, and the signal goes after it.
Aim(c) ==
    /\ Break # "WaitsHold"
    /\ tree = "up" /\ move = "asked" /\ proc[c] = "running"
    /\ OnlyWaits(c) /\ c \notin aim
    /\ c \in held \/ Break = "EndBeforeStore"
    /\ aim' = aim \cup {c}
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, bounds, stops,
                   held, reused, signals, moving, replaced, framework>>

Signal(c) ==
    /\ tree = "up" /\ c \in aim
    /\ aim' = aim \ {c}
    /\ hit' = Hits(c)
    /\ cut' = IF proc[c] = "running" /\ c \notin declared \cup asked
                THEN cut \cup {c} ELSE cut
    /\ IF proc[c] = "running" THEN Gone(c) ELSE UNCHANGED <<proc, sub, late>>
    /\ UNCHANGED <<known, text, left, record, parks, bounds, stops, held,
                   reused, moving, replaced, framework>>

\* The session's process is replaced only once no command of it runs, so a
\* move leaves no row open. No subagent goes along.
MoveDone ==
    /\ tree = "up" /\ move = "asked" /\ Running = {}
    /\ move' = "none"
    /\ sub' = [a \in Subagents |-> "ended"]
    /\ UNCHANGED <<known, proc, text, left, record, parks, late, bounds, stops,
                   waits, reused, signals, moves, missed, replaced, framework>>

\* A move given up, or canceled, leaves the work running.
MoveGivenUp ==
    /\ tree = "up" /\ move = "asked" /\ \E c \in Running : ~OnlyWaits(c)
    /\ move' = "none"
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, bounds, stops,
                   waits, reused, signals, moves, missed, replaced, framework>>

Crash ==
    /\ tree = "up" /\ crashes < MaxCrashes
    /\ tree' = "down" /\ crashes' = crashes + 1
    /\ aim' = {}
    /\ stop' = IF Break = "StopInMemory"
                 THEN [c \in Commands |->
                        IF stop[c] \in StopWay THEN "forgotten" ELSE stop[c]]
                 ELSE stop
    \* A hook not heard by now is lost.
    /\ hook' = {}
    /\ UNCHANGED <<agents, proc, text, left, owner, told, parks, late, bounds, asked,
                   held, reused, signals, moving, replaced>>

Recover ==
    /\ tree = "down" /\ tree' = "up"
    /\ UNCHANGED <<agents, proc, text, left, record, parks, late, bounds, stops,
                   waits, reused, signals, moving, replaced, crashes>>

-----------------------------------------------------------------------------

Next ==
    \/ \E c \in Commands :
         \/ \E a \in Owners : Start(c, a)
         \/ Ends(c) \/ PidTaken(c)
         \/ Record(c) \/ NotePark(c) \/ ShortBoundPasses(c) \/ WakeFor(c) \/ Adopt(c)
         \/ BoundPasses(c) \/ Name(c) \/ Keep(c) \/ KeepEnds(c)
         \/ StopAsk(c) \/ StopTerm(c) \/ StopKill(c)
         \/ Store(c) \/ Aim(c) \/ Signal(c)
    \/ \E a \in Subagents : TurnEnds(a) \/ Learn(a)
    \/ \E S \in SUBSET Commands : Replaced(S)
    \/ MoveAsked \/ MoveDone \/ MoveGivenUp \/ Crash \/ Recover

\* No fairness on what the session or a person does, on a command's end, on a
\* bound, or on a move's ask or give-up. The framework's own steps go on.
Fairness ==
    /\ WF_vars(Recover) /\ WF_vars(MoveDone)
    /\ \A a \in Subagents : WF_vars(Learn(a))
    /\ \A c \in Commands :
         /\ WF_vars(Record(c)) /\ WF_vars(Adopt(c))
         /\ WF_vars(NotePark(c)) /\ WF_vars(WakeFor(c))
         /\ WF_vars(Name(c)) /\ WF_vars(KeepEnds(c))
         /\ WF_vars(StopTerm(c)) /\ WF_vars(StopKill(c))
         /\ WF_vars(Store(c)) /\ WF_vars(Aim(c)) /\ WF_vars(Signal(c))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ sub \in [Subagents -> {"running", "parked", "ended"}]
    /\ known \in [Subagents -> {"running", "parked", "ended"}]
    /\ proc \in [Commands -> {"none", "running", "gone"}]
    /\ starter \in [Commands -> Owners \cup {"none"}]
    /\ owner \in [Commands -> Owners \cup {"none"}]
    /\ told \in [Commands -> {"no", "own", "left"}]
    /\ UNION {declared, looks, left, hook, noted, late, woke, up, kept, asked, held,
              aim, reused, cut, missed} \subseteq Commands
    /\ age \in [Commands -> 0..MaxAge] /\ named \in [Commands -> 0..MaxAge]
    /\ stop \in [Commands -> {"none", "forgotten"} \cup StopWay \cup StopAnswers]
    /\ hit \in BOOLEAN
    /\ move \in {"none", "asked"} /\ moves \in 0..MaxMoves
    /\ replaced \in 0..MaxReplaced
    /\ tree \in {"up", "down"} /\ crashes \in 0..MaxCrashes

\* The framework ends no work that no person asked it to end.
NoWorkEnded == cut = {}

\* A signal reaches no program but the one it was meant for.
NoOtherHit == ~hit

\* A move's answer names all that runs when it is asked for.
AskNamesAll == missed = {}

\* What the framework ends goes on as a held wait.
EndedIsHeld == aim \subseteq held

\* A stop answers only once its command is gone.
StopIsTrue == \A c \in Commands : stop[c] \in StopAnswers => proc[c] = "gone"

\* From the second bound on, the agent's parent is told too.
ParentIsTold == \A c \in Commands : named[c] > 1 => c \in up

\* A recorded owner is who started it, or the session once it was told.
OwnerIsTrue ==
    \A c \in Commands :
        owner[c] # "none" =>
            owner[c] = starter[c] \/ (owner[c] = Session /\ told[c] # "no")

\* A hook that is heard says who owns its command, however late it comes.
HookIsTaken ==
    [][\A c \in hook \ hook' :
         tree' = "up" => owner'[c] = starter[c] \/ told[c] = "left"]_vars

\* The session is woken only for a command past the short bound of a park.
WakesOnlyLate == [][woke' \ woke \subseteq late]_vars

\* What was said to be kept is not named, and wakes no one, until then.
KeepIsQuiet ==
    [][\A c \in kept : named'[c] = named[c] /\ (c \in woke' => c \in woke)]_vars

Quiet(c) == proc[c] = "gone" \/ c \in kept

\* A command its subagent parked on is told to the session.
ParkIsTold ==
    \A c \in Commands :
        (proc[c] = "running" /\ Parked(c))
          ~> (c \in noted \/ told[c] # "no" \/ proc[c] = "gone" \/ ~Parked(c))

\* One left past the short bound wakes it, unless kept.
LateWakes ==
    \A c \in Commands :
        c \in late ~> (c \in woke \/ told[c] # "no" \/ c \notin late \/ Quiet(c))

\* No command runs on with an owner that ended, or with none: its hook names an
\* owner that has not ended, or the session is told that it is its own.
NoneOrphaned ==
    \A c \in Commands :
        (/\ proc[c] = "running"
         /\ \/ owner[c] = "none" \/ c \in left
            \/ owner[c] \in Subagents /\ sub[owner[c]] = "ended")
          ~> \/ proc[c] = "gone"
             \/ owner[c] \in Subagents /\ sub[owner[c]] # "ended"
             \/ /\ owner[c] = Session
                /\ told[c] # "no" \/ starter[c] = Session
                /\ c \in left => told[c] = "left"

\* Every bound that passes is named, not only the first.
EveryBoundNamed ==
    \A c \in Commands : \A n \in 1..MaxAge :
        age[c] >= n ~> (named[c] >= n \/ Quiet(c))

KeepHasEnd == \A c \in Commands : c \in kept ~> c \notin kept

\* A stop ends the command and says so, through a restart too.
StopEnds ==
    \A c \in Commands : stop[c] = "asked" ~> stop[c] \in StopAnswers

\* Only work holds a move: with none running, it is done.
OnlyWorkHolds ==
    move = "asked" ~> (move = "none" \/ \E c \in Running : c \notin declared)

=============================================================================
