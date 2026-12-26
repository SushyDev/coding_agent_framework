----------------------------- MODULE ScriptCut -----------------------------
(***************************************************************************)
(* A move cuts a script that only waits for its run on another host, and   *)
(* what the script would have done with the run's end is done for it       *)
(* (F-888). The script starts the wrapper (`caf-run`), waits for it, and   *)
(* then writes its results: a file other programs read, a log. An app says *)
(* which of its scripts may be cut, and writes the results of a cut one in *)
(* a callback once the run ended.                                          *)
(*                                                                         *)
(* Exactly one of the two writes. So the cut first stops every process of  *)
(* the command where it stands (SIGSTOP), from the top down, which no trap *)
(* sees. Then it looks: while the wrapper is there, the script has not     *)
(* passed its run. Only then the command's row says that it is cut, the    *)
(* run's row is marked, and KILL is sent. With the wrapper gone, the       *)
(* script is at its results: it goes on (SIGCONT), nothing is marked, and  *)
(* the move waits for it.                                                  *)
(*                                                                         *)
(* The run may end after that look. An ended run is not marked: its        *)
(* command goes on, and the script writes its results. So the end of a     *)
(* marked run always comes after the mark, and its results are owed before *)
(* anybody reads that end. Two ways tell an agent the end of a run: the    *)
(* wait that the move holds for it, and the follow itself, once the        *)
(* wrapper's stream dropped. Neither tells a cut run's end before its      *)
(* results: the wait reads on while they are owed, and the follow leaves   *)
(* that end to the wait. Of a run that is not cut, either may tell the end *)
(* while the script still writes, as with no move at all.                  *)
(*                                                                         *)
(* A process may take SIGSTOP late, or never read as stopped. So the wait  *)
(* for it has a bound, and then the command goes on. SIGCONT goes to all   *)
(* that were sent a SIGSTOP, since it also drops one not taken yet. A      *)
(* restart in that wait lets the command go on at once.                    *)
(*                                                                         *)
(* KILL and SIGCONT go from the bottom up. When a process ends and leaves  *)
(* a process group below it orphaned with a stopped member, the kernel     *)
(* sends that group SIGHUP and SIGCONT, and a trap runs. And a shell with  *)
(* `set -m` that runs while its child is stopped goes on without it.       *)
(*                                                                         *)
(* A run whose job was lost asks for a host again (F-913), and its place   *)
(* in that queue ends with its wrapper (F-924). So a run whose last        *)
(* request is not sent is not marked: its command goes on, and holds the   *)
(* move. The part that marks also writes each request, so it knows. A job  *)
(* lost after the mark is as one lost after the cut (RunFollow.tla). A     *)
(* request made between the mark and KILL ends with the wrapper, and that  *)
(* run is no worse off.                                                    *)
(*                                                                         *)
(* The callback is owed on the run's row once the run ended and its row is *)
(* marked. It has one deadline, which is on the row too, so a restart runs *)
(* it again within it: it may run twice. The agent is woken when it        *)
(* returned, failed or passed its deadline, and the wake says which.       *)
(*                                                                         *)
(* Models CodingAgentFramework.Mover.Cuts (a move's asks at its drain's    *)
(* bound), CodingAgentFramework.Backgrounds.Cut (a stop by a move),        *)
(* CodingAgentFramework.Backgrounds.Cuts (what may be cut), the            *)
(* mark and the owed results in CodingAgentFramework.Runs.Follow, their    *)
(* callback in CodingAgentFramework.Runs.Results, and the read of a held   *)
(* wait on such a run (CodingAgentFramework.Waits.Kinds).                  *)
(*                                                                         *)
(* Left to other specs: which processes are the command's, and a process   *)
(* that outlives KILL (BackgroundStop.tla); the run's own end, lost or     *)
(* read (RunFollow.tla); the held wait, stored before the cut, and its     *)
(* delivery (HeldWait.tla). Left abstract: a process started while the     *)
(* others are stopped, which the next read finds; time, so the deadline    *)
(* passes at any moment; how a request ends, by a new job or by the lost   *)
(* one found again. A run loses one job at most. The script is one         *)
(* process; a chain of them is stopped in the same order.                  *)
(*                                                                         *)
(* Left out: a SIGCONT that somebody else sends to a command which is cut. *)
(* Before the KILL that is a moment, and it may be long while the          *)
(* framework is down. The script may then see the run's end and write,     *)
(* though the app writes too, and no step here can undo that. A restart    *)
(* asks for the mark as always. Once the run is marked, its results are    *)
(* the app's, so the command is ended and its script writes no more.       *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_ScriptCut_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break,       \* "none", or the rule removed (see Breaks)
    MaxCrashes   \* the framework's restarts

Breaks == {
    "none",
    "NoStill",        \* KILL is sent to processes that run
    "WrapperFirst",   \* the wrapper is stopped before the script above it
    "NoLook",         \* the stopped script is cut though its wrapper is gone
    "KillFirst",      \* KILL is sent before the row is marked
    "MarkFirst",      \* the run's row is marked before the command's row says it is cut
    "MarkEnded",      \* a run that ended is marked, though its wait may have told the end
    "MarkTold",       \* a run that ended is marked, though the follow told the end
    "MarkAsks",       \* a run is marked while its last request is not sent
    "FollowTells",    \* the follow tells the end of a cut run too
    "ParentFirst",    \* KILL is sent to the script before the wrapper below it
    "ContFirst",      \* SIGCONT is sent to the script before the wrapper below it
    "LeftStill",      \* a script found past its run is not let go on
    "NoStillBound",   \* the wait for a process that does not stop has no end
    "ContStopped",    \* SIGCONT goes only to what read as stopped
    "AlwaysCallback", \* the callback runs for a script that was not cut too
    "WakeFirst",      \* the agent is woken before the callback returned
    "NoDeadline",     \* a callback that never returns holds the wake
    "OwedInMemory",   \* a restart forgets the callback that was running
    "SaidWritten"     \* the wake says "written" for a callback that did not return
}

ASSUME Break \in Breaks

VARIABLES
    \* the host
    script,   \* "waits", "past" (it saw its wrapper end), "half", "done" or "killed"
    wrapper,  \* "on", "gone" (it read the end) or "killed"
    still,    \* which of the two are stopped where they stand
    due,      \* which of the two were sent a SIGSTOP that they have not taken
    job,      \* the run's job: "on", "lost", "again" (the next one), "ended" or "canceled"
    place,    \* its request for the next job: "none", "waits", "late" (made once the run was
              \* marked), or "lost" (the move ended one that waited)
    \* durable
    ended,    \* the run's row has its end
    cut,      \* the run's row is marked: its script was cut
    stop,     \* the move's stop: "none", "stilling", "cut", "works" or "over"
    owed,     \* the results: "none", "owed", "written" or "unwritten"
    \* this life of the framework
    up,
    call,     \* the callback: "none", "runs" or "wrote"
    crashes,
    wake,     \* what the held wait told: "none", "plain" (only the end), "written" or "unwritten"
    told,     \* the follow told the agent the end
    \* ghosts
    wrote     \* who began to write the results

run == <<job, place>>
host == <<script, wrapper, still, due, run>>
rows == <<ended, cut, stop, owed>>
life == <<up, crashes>>
word == <<wake, told>>
vars == <<host, rows, life, call, word, wrote>>

Both == {"script", "wrapper"}
ScriptRuns == script \in {"waits", "past", "half"}
Live == (IF ScriptRuns THEN {"script"} ELSE {}) \cup (IF wrapper = "on" THEN {"wrapper"} ELSE {})

Init ==
    /\ script = "waits" /\ wrapper = "on" /\ still = {} /\ due = {} /\ job = "on"
    /\ place = "none"
    /\ ended = FALSE /\ cut = FALSE /\ stop = "none" /\ owed = "none"
    /\ up = TRUE /\ call = "none" /\ crashes = 0
    /\ wake = "none" /\ told = FALSE
    /\ wrote = {}

-----------------------------------------------------------------------------
(* The hosts *)

JobEnds ==
    /\ job \in {"on", "again"} /\ job' = "ended"
    /\ UNCHANGED <<script, wrapper, still, due, place, rows, life, call, word, wrote>>

\* Its host restarts, or keeps no record of it.
JobLost ==
    /\ job = "on" /\ job' = "lost"
    /\ UNCHANGED <<script, wrapper, still, due, place, rows, life, call, word, wrote>>

\* The wrapper's stream asks for a host again. It runs in the framework, so it does so for a
\* wrapper that is stopped too. The run's row says it.
AsksAgain ==
    /\ up /\ job = "lost" /\ place = "none" /\ wrapper = "on" /\ ~ended
    /\ place' = IF cut THEN "late" ELSE "waits"
    /\ UNCHANGED <<script, wrapper, still, due, job, rows, life, call, word, wrote>>

Sent ==
    /\ up /\ place \in {"waits", "late"}
    /\ place' = "none" /\ job' = "again"
    /\ UNCHANGED <<script, wrapper, still, due, rows, life, call, word, wrote>>

\* The wrapper reads the end, copies the rest of the log, and exits.
WrapperEnds ==
    /\ wrapper = "on" /\ "wrapper" \notin still /\ ended
    /\ wrapper' = "gone"
    /\ UNCHANGED <<script, still, due, run, rows, life, call, word, wrote>>

\* Somebody kills the wrapper while the run goes on. The script goes on from its exit code. So a
\* run that is open does not say that its wrapper is there.
WrapperDies ==
    /\ wrapper = "on" /\ "wrapper" \notin still /\ ~ended /\ script # "killed"
    /\ wrapper' = "gone" /\ place' = "none"
    /\ UNCHANGED <<script, still, due, job, rows, life, call, word, wrote>>

\* The script goes on once its wrapper ended, however it did. A shell with `set -m` goes on
\* too when its child is stopped.
ScriptPasses ==
    /\ script = "waits" /\ "script" \notin still
    /\ wrapper # "on" \/ "wrapper" \in still
    /\ script' = "past"
    /\ UNCHANGED <<wrapper, still, due, run, rows, life, call, word, wrote>>

\* It writes its results in more than one step, and ends.
ScriptWrites ==
    /\ script \in {"past", "half"} /\ "script" \notin still
    /\ script' = IF script = "past" THEN "half" ELSE "done"
    /\ wrote' = wrote \cup {"script"}
    /\ UNCHANGED <<wrapper, still, due, run, rows, life, call, word>>

\* A SIGSTOP is taken a moment later, or never while the process hangs in the kernel.
Takes(p) ==
    /\ p \in due \cap Live
    /\ still' = still \cup {p} /\ due' = due \ {p}
    /\ UNCHANGED <<script, wrapper, run, rows, life, call, word, wrote>>

\* A wrapper that runs after the program above it ended may get SIGHUP from the kernel, or TERM
\* from that program. A trap on either cancels the run (RunFollow.tla).
Orphaned ==
    /\ script = "killed" /\ wrapper = "on" /\ "wrapper" \notin still
    /\ job \in {"on", "lost", "again"}
    /\ job' = "canceled" /\ place' = "none"
    /\ UNCHANGED <<script, wrapper, still, due, rows, life, call, word, wrote>>

-----------------------------------------------------------------------------
(* The move's stop *)

\* Its held wait is stored, and the agent told. A stop is written before it acts.
Ask ==
    /\ up /\ stop = "none"
    /\ stop' = IF Break = "NoStill" THEN "cut" ELSE "stilling"
    /\ cut' = (Break = "NoStill")
    /\ UNCHANGED <<host, ended, owed, life, call, word, wrote>>

\* From the top down: one is sent it once what is above it reads as stopped.
Still(p) ==
    /\ up /\ stop = "stilling" /\ p \in Live \ (still \cup due)
    /\ p = "wrapper" => ("script" \in still \/ ~ScriptRuns \/ Break = "WrapperFirst")
    /\ p = "script" => (Break = "WrapperFirst" => ("wrapper" \in still \/ wrapper # "on"))
    /\ due' = due \cup {p}
    /\ UNCHANGED <<script, wrapper, still, run, rows, life, call, word, wrote>>

\* A read finds each live process of the command stopped. With the wrapper among them the
\* command's row says that it is cut; else the script is at its results, or the command ended.
Look ==
    /\ up /\ stop = "stilling" /\ Live \subseteq still
    /\ IF "wrapper" \in Live \/ (Break = "NoLook" /\ Live # {})
         THEN IF Break = "MarkFirst" /\ ~cut THEN cut' = TRUE /\ UNCHANGED stop
              ELSE stop' = "cut" /\ UNCHANGED cut
         ELSE stop' = "works" /\ UNCHANGED cut
    /\ UNCHANGED <<host, ended, owed, life, call, word, wrote>>

\* The bound of the wait passed, at any moment: the command is let go on.
GiveUp ==
    /\ up /\ stop = "stilling" /\ Break # "NoStillBound"
    /\ stop' = "works"
    /\ UNCHANGED <<host, ended, cut, owed, life, call, word, wrote>>

\* The run's row is marked, by another part than the one that holds the command's row. After a
\* restart it is marked again, which changes nothing. The part that marks also writes the end,
\* one after the other, so it knows whether the run ended. It writes the requests too.
Markable ==
    \/ ~ended /\ (place = "none" \/ Break = "MarkAsks")
    \/ Break = "MarkEnded" /\ ~told
    \/ Break = "MarkTold" /\ told

Mark ==
    /\ up /\ stop = "cut" /\ ~cut /\ Markable
    /\ cut' = TRUE
    /\ UNCHANGED <<host, ended, stop, owed, life, call, word, wrote>>

\* The mark of a run that ended or asks again is refused, so nothing was marked, and the command is let go on.
NotMarked ==
    /\ up /\ stop = "cut" /\ ~cut /\ ~Markable
    /\ stop' = "works"
    /\ UNCHANGED <<host, ended, cut, owed, life, call, word, wrote>>

\* The rounds of KILL, from the bottom up: a stopped process runs no trap and sees no end. The
\* end of the script would let a stopped wrapper go on.
Kill(p) ==
    /\ up /\ stop = "cut" /\ p \in Live
    /\ p = "script" => (wrapper # "on" \/ Break = "ParentFirst")
    /\ cut \/ Break = "KillFirst"
    /\ p \in still \/ Break = "NoStill"
    /\ script' = IF p = "script" THEN "killed" ELSE script
    /\ wrapper' = IF p = "wrapper" THEN "killed" ELSE wrapper
    /\ still' = IF p = "script" THEN {} ELSE still \ {p}
    /\ place' = IF p # "wrapper" THEN place ELSE IF place = "waits" THEN "lost" ELSE "none"
    /\ UNCHANGED <<due, job, rows, life, call, word, wrote>>

Killed ==
    /\ up /\ stop = "cut" /\ Live = {}
    /\ stop' = "over"
    /\ UNCHANGED <<host, ended, cut, owed, life, call, word, wrote>>

\* The command goes on, from the bottom up. SIGCONT also drops a SIGSTOP that is due.
Cont(p) ==
    /\ up /\ stop = "works" /\ Break # "LeftStill"
    /\ p \in still \/ (p \in due /\ Break # "ContStopped")
    /\ p = "script" => ("wrapper" \notin still \cup due \/ Break \in {"ContFirst", "ContStopped"})
    /\ still' = still \ {p} /\ due' = due \ {p}
    /\ UNCHANGED <<script, wrapper, run, rows, life, call, word, wrote>>

\* The stop answers that the command works. Written after the signals, so a restart between
\* them sends them again.
GoOn ==
    /\ up /\ stop = "works" /\ Break # "LeftStill"
    /\ still = {} /\ (due = {} \/ Break = "ContStopped")
    /\ stop' = "over"
    /\ UNCHANGED <<host, ended, cut, owed, life, call, word, wrote>>

-----------------------------------------------------------------------------
(* The run's end and its results *)

\* The follow writes the end, with the run's paths fetched. A lost job ends its run once no
\* stream asks again, or once that request is refused, which may be at any moment.
Ends ==
    /\ up /\ ~ended /\ job \notin {"on", "again"}
    /\ job = "lost" => (wrapper # "on" \/ place # "none")
    /\ ended' = TRUE /\ place' = IF place = "lost" THEN "lost" ELSE "none"
    /\ UNCHANGED <<script, wrapper, still, due, job, cut, stop, owed, life, call, word, wrote>>

\* The callback is written as owed, with its deadline, before it runs. After a restart one
\* that is owed runs again.
Call ==
    /\ up /\ ended /\ call = "none"
    /\ cut \/ (Break = "AlwaysCallback" /\ script # "waits")
    /\ owed \in (IF Break = "OwedInMemory" THEN {"none"} ELSE {"none", "owed"})
    /\ owed' = "owed" /\ call' = "runs"
    /\ UNCHANGED <<host, ended, cut, stop, life, word, wrote>>

CallWrites ==
    /\ up /\ call = "runs" /\ call' = "wrote"
    /\ wrote' = wrote \cup {"app"}
    /\ UNCHANGED <<host, rows, life, word>>

CallReturns ==
    /\ up /\ call = "wrote" /\ call' = "none"
    /\ owed' = "written"
    /\ UNCHANGED <<host, ended, cut, stop, life, word, wrote>>

\* It raised, answered unknown, or its deadline passed: it is ended, and not run again.
CallFails ==
    /\ up /\ call # "none" /\ Break # "NoDeadline"
    /\ call' = "none"
    /\ owed' = IF Break = "SaidWritten" THEN "written" ELSE "unwritten"
    /\ UNCHANGED <<host, ended, cut, stop, life, word, wrote>>

\* The held wait, stored before the stop is asked, reads the run's end. That of a cut run it
\* reads only once nothing is owed. The move cancels the wait of a command that goes on, a
\* moment later or, after a restart, not at all: so it may tell the end of that run too.
Wake ==
    /\ up /\ wake = "none" /\ ended /\ stop # "none"
    /\ cut => (owed \in {"written", "unwritten"} \/ Break = "WakeFirst")
    /\ wake' = IF ~cut THEN "plain" ELSE IF owed = "unwritten" THEN "unwritten" ELSE "written"
    /\ UNCHANGED <<host, rows, life, call, told, wrote>>

\* The follow tells the end of a run whose wrapper's stream dropped, which may be at any moment.
\* The end of a cut run it leaves to the held wait.
Tells ==
    /\ up /\ ended /\ ~told
    /\ ~cut \/ Break = "FollowTells"
    /\ told' = TRUE
    /\ UNCHANGED <<host, rows, life, call, wake, wrote>>

-----------------------------------------------------------------------------

Crash ==
    /\ up /\ crashes < MaxCrashes
    /\ up' = FALSE /\ crashes' = crashes + 1 /\ call' = "none"
    /\ UNCHANGED <<host, rows, word, wrote>>

\* The first thing a start does: a command it finds in the wait is let go on, and one that is
\* cut is ended. While the framework is down, nothing does either.
Recover ==
    /\ ~up /\ up' = TRUE
    /\ stop' = IF stop = "stilling" THEN "works" ELSE stop
    /\ UNCHANGED <<host, ended, cut, owed, crashes, call, word, wrote>>

Next ==
    \/ JobEnds \/ JobLost \/ AsksAgain \/ Sent
    \/ WrapperEnds \/ WrapperDies \/ ScriptPasses \/ ScriptWrites \/ Orphaned
    \/ Ask \/ Look \/ GiveUp \/ Mark \/ NotMarked \/ Killed \/ GoOn
    \/ \E p \in Both : Still(p) \/ Takes(p) \/ Kill(p) \/ Cont(p)
    \/ Ends \/ Call \/ CallWrites \/ CallReturns \/ CallFails \/ Wake \/ Tells
    \/ Crash \/ Recover

\* No fairness on the move, on a crash, on a lost job or a send, on a process that takes its SIGSTOP, or on a callback
\* that writes and returns. A process that a SIGSTOP is due to may end the step it is in, but
\* nothing says that it does.
Fairness ==
    /\ WF_vars(JobEnds) /\ WF_vars(AsksAgain) /\ WF_vars(WrapperEnds /\ "wrapper" \notin due)
    /\ WF_vars(ScriptPasses /\ "script" \notin due) /\ WF_vars(ScriptWrites /\ "script" \notin due)
    /\ \A p \in Both : WF_vars(Still(p)) /\ WF_vars(Kill(p)) /\ WF_vars(Cont(p))
    /\ WF_vars(Look) /\ WF_vars(GiveUp) /\ WF_vars(Mark)
    /\ WF_vars(NotMarked) /\ WF_vars(Killed) /\ WF_vars(GoOn)
    /\ WF_vars(Ends) /\ WF_vars(Call) /\ WF_vars(CallFails) /\ WF_vars(Wake)
    /\ WF_vars(Recover)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ script \in {"waits", "past", "half", "done", "killed"}
    /\ wrapper \in {"on", "gone", "killed"} /\ still \subseteq Both /\ due \subseteq Both
    /\ job \in {"on", "lost", "again", "ended", "canceled"}
    /\ place \in {"none", "waits", "late", "lost"}
    /\ ended \in BOOLEAN /\ cut \in BOOLEAN /\ up \in BOOLEAN
    /\ stop \in {"none", "stilling", "cut", "works", "over"}
    /\ owed \in {"none", "owed", "written", "unwritten"}
    /\ call \in {"none", "runs", "wrote"} /\ crashes \in 0..MaxCrashes
    /\ wake \in {"none", "plain", "written", "unwritten"} /\ told \in BOOLEAN
    /\ wrote \subseteq {"script", "app"}

\* The script and the callback never both write the results.
OneWriter == Cardinality(wrote) <= 1

\* A script never goes on from a wrapper that the move ended or stopped.
SeesNoCut == script \in {"past", "half", "done"} => wrapper = "gone"

\* A script that is at its results is not cut.
WorkIsNotCut == script = "killed" => wrapper # "gone"

\* What was killed is marked, so its results are owed.
KilledIsMarked == "killed" \in {script, wrapper} => cut

\* The move never cancels the run.
RunIsKept == job # "canceled"

\* The move never ends a request that waited when it cut the command.
PlaceIsKept == place # "lost"

\* The wake says "written" only of a callback that returned.
WakeIsTrue == wake = "written" => (owed = "written" /\ wrote = {"app"})

\* The held wait of a cut run never tells the bare end, so its agent reads no results early.
WaitTellsResults == cut => wake # "plain"

\* The follow tells no end of a cut run.
FollowIsQuiet == cut => ~told

\* What the move stopped is let go on or ended, through a restart too.
NoneLeftStill == still # {} ~> still = {}

\* The agent of a cut script is woken, whatever the callback does.
WakeComes == cut ~> wake \in {"written", "unwritten"}

\* The results are written by one of the two, or the agent is told that they are not.
ResultsOrWord == <>(script = "done" \/ wake \in {"written", "unwritten"})

=============================================================================
