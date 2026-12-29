------------------------------ MODULE HostLog ------------------------------
(***************************************************************************)
(* A run that an agent on a host with a node asked for, and that the pool  *)
(* may place on another host (F-891, unit 10e). The job's log crosses to a *)
(* file on the agent's host, and the wrapper there prints it. The rules:   *)
(*                                                                         *)
(* 1. The node has one file for each job of the run. It makes the file as  *)
(*    it takes the order that names the job. The file holds the job's log  *)
(*    as it is, so its length is the offset to read from next.             *)
(* 2. The instance appends at an offset, one append at a time. An append   *)
(*    at another offset than the file's length changes nothing, also one   *)
(*    that comes late, and one to a file that is not there makes none. A   *)
(*    part of an append may be written. When the instance does not know    *)
(*    the length, after a restart, a cut link or an append with no answer, *)
(*    it reads it first.                                                   *)
(* 3. The end is an order with the log's length. The instance gives it     *)
(*    once the job ended and its whole log is in the file. The node says   *)
(*    it to the wrapper only after that much. When the rest can't come,    *)
(*    as the log or the file is lost, the end says that some is missing.   *)
(*    A file that is shorter than the length in the end has lost some: the *)
(*    node says so at once, and waits for nothing.                         *)
(* 4. A wrapper whose connection was cut asks again with the count of what *)
(*    it printed of this job, and gets what comes after it.                *)
(* 5. A link that is down ends nothing. The job runs on, the lines wait.   *)
(* 6. The node removes the files once the wrapper is gone, and not before. *)
(*    A file that no row knows, as after a lost store, it leaves alone:    *)
(*    it goes by its age, which is not here.                               *)
(* 7. A grant of the wrapper's own host is an order too. If the link is    *)
(*    cut before the wrapper hears it, the wrapper hears it later, or is   *)
(*    gone, and then `run_over` ends the lease.                            *)
(* 8. Once the instance stored that the wrapper is gone, it ends the run's *)
(*    job. It looks for such runs in its rows, so a restart forgets none.  *)
(*    Nothing else ends a job: no cut, no silence and no restart.          *)
(* 9. A stop of the run, by a signal or by `kill_own`, ends its wrapper,   *)
(*    and rule 8 does the rest. It may come at each stage. The node tells  *)
(*    of a run only while its row is open. An ask that may still place the *)
(*    job ends first, and only then is the job canceled. So none starts    *)
(*    after the cancel found none.                                         *)
(*                                                                         *)
(* Models CodingAgentFramework.Runs.HostAsker and Runs.HostRuns on the     *)
(* instance, and Runs.NodeAsker, NodeRuns and NodePlug on the node.        *)
(*                                                                         *)
(* What it abstracts. The ask, its row and the Scheduler are HostRun.tla's *)
(* and Pool.tla's: here the ask is out until one step grants it. An ask    *)
(* for the second job, after a lost one, is one step (KeptCancel.tla).     *)
(* The files that come back are RunBack.tla's: they are there or given up  *)
(* before the end is given. That orders and facts are stored, and come     *)
(* once and in turn, is Link.tla's.                                        *)
(* The job's own end, and that it is always read, is RunFollow.tla's. Its  *)
(* lease on the other host is held by its row in Jobs, and goes only when  *)
(* the job reads ended (`NoRunUnleased` in RemoteRun.tla). The cancel that *)
(* is asked until then is KeptCancel.tla's: here it is one step. The       *)
(* bound of the file's size is not here. A `line` is the least that is     *)
(* written whole. That an append compares and writes in one step is the    *)
(* file's lock. A loss of power may leave a wrong end in the file, and     *)
(* that is not here either.                                                *)
(*                                                                         *)
(* Fairness: every step of the framework, a link that comes back, and the  *)
(* job's end while its wrapper is there. A job whose wrapper is gone may   *)
(* run for ever, so only a cancel is sure to end it. None for a cut, a     *)
(* restart, a lost store, log or file, a lost job, or a wrapper that is    *)
(* killed. An append without an answer has a bound here. In the code one   *)
(* that fails for long ends the copy, and the end then says that some is   *)
(* missing.                                                                *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_HostLog_<value>.cfg that TLC must fail.                         *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Lines,      \* the lines of each job's log
    MaxCuts,    \* times the link goes down
    MaxStarts,  \* restarts of the instance, of the node, and lost stores of the node, together
    MaxUnheard, \* appends whose answer does not come
    MayLose,    \* TRUE: the run's first job may be lost, and the pool asked again
    MayMiss,    \* TRUE: a job's log, or a file on the agent's host, may be lost
    Break

Breaks == {
    "none",
    "OneFile",        \* the run's second job writes on in the file of the first
    "AppendBlind",    \* an append does not compare its offset
    "AppendMakes",    \* an append makes the file that is not there
    "HidesGap",       \* an end whose log is not whole does not say so
    "WaitsForLost",   \* the node waits for a file that is shorter than the end says
    "EndAtOnce",      \* the node says the end without a look at the lines
    "EndWithJob",     \* the instance gives the end as the job ends, with the length so far
    "FromTheStart",   \* a wrapper that asks again gives no count
    "CutIsEnd",       \* a link that is down ends the run as unknown
    "RemovedEarly",   \* the node removes a file with no row in its store
    "OverUntold",     \* a wrapper that goes with the link down is told to nobody
    "OverForgotten",  \* an instance that starts again does not look for jobs to end
    "SilenceEnds",    \* the instance ends the job when the link is down
    "CancelFirst",    \* the job is canceled while the ask may still place one
    "ReadyReopens"    \* the node tells of a run whose snapshot is ready, also when the run is over
}

ASSUME Break \in Breaks /\ {Lines, MaxCuts, MaxStarts, MaxUnheard} \subseteq Nat /\ {MayLose, MayMiss} \subseteq BOOLEAN

Jobs == 1..2

\* No file is not the same as an empty one.
Nothing == << <<0, 0>> >>

VARIABLES
    link,
    \* The world.
    log,     \* job -> how many lines its log has
    ended,   \* job -> it ended
    unread,  \* job -> its log can't be read any more
    hurt,    \* a log or a file was lost
    stopped, \* the instance ended a job
    \* The instance.
    run,     \* the fact of the run: "none", "told" by the node or "heard"; and with a rule removed "late",
             \* told once it was over, and "again", heard then
    grant,   \* "none", "asks" (the ask is out), "own" or "away"
    job,     \* the run's job elsewhere, or 0
    lease,   \* the lease of the wrapper's own host, never the job's: "none", "held" or "released"
    at,      \* the length of the file as the instance knows it, or NotKnown
    late,    \* an append that has not come yet: its job and offset, or job 0
    gone,    \* the instance was told that the file is not there: nobody reads
    over,    \* it stored `run_over`: the wrapper is gone
    closed,  \* it stored that the job of such a run was ended, or that there is none: it looks no more
    ord,     \* the order: [kind, job, size], and whether it was taken
    \* The node.
    row,     \* "open", "none" (its store was lost) or "over"
    line,    \* the last order it took, of the same shape
    file,    \* job -> the lines in its file, or Nothing
    conn,    \* the wrapper's connection is there
    pos,     \* job -> how many lines were sent on it, or are skipped
    \* The wrapper.
    wrap,    \* "waits", "runs" (it is the command) or "over"
    out,     \* the lines that it printed, each <<job, n>>
    said,    \* the end it heard: "none", "ended", "short" (some is missing), "unknown"
    cuts, starts, unheard

world == <<log, ended, unread, hurt, stopped>>
inst == <<run, grant, job, lease, at, late, gone, over, closed, ord>>
node == <<row, line, file, conn, pos>>
wrapper == <<wrap, out, said>>
bounds == <<cuts, starts, unheard>>
vars == <<link, world, inst, node, wrapper, bounds>>

NotKnown == Lines + 1
Empty == [kind |-> "none", job |-> 0, size |-> 0, new |-> FALSE]
Order(kind, j, size) == [kind |-> kind, job |-> j, size |-> size, new |-> TRUE]
FileOf(j) == IF Break = "OneFile" THEN 1 ELSE j
Printed(j) == Len(SelectSeq(out, LAMBDA l : l[1] = j))

Init ==
    /\ link = TRUE
    /\ log = [j \in Jobs |-> 0] /\ ended = [j \in Jobs |-> FALSE]
    /\ unread = [j \in Jobs |-> FALSE] /\ hurt = FALSE /\ stopped = FALSE /\ late = [job |-> 0, at |-> 0]
    /\ run = "none" /\ closed = FALSE /\ grant = "none" /\ job = 0 /\ lease = "none" /\ at = NotKnown /\ gone = FALSE /\ over = FALSE
    /\ ord = Empty
    /\ row = "open" /\ line = Empty /\ file = [j \in Jobs |-> Nothing]
    /\ conn = TRUE /\ pos = [j \in Jobs |-> 0]
    /\ wrap = "waits" /\ out = <<>> /\ said = "none"
    /\ cuts = 0 /\ starts = 0 /\ unheard = 0

-----------------------------------------------------------------------------
\* The job. Once its wrapper is gone it may run for ever: only rule 8 is sure to end it.

Write ==
    /\ job # 0 /\ ~over /\ ~ended[job] /\ log[job] < Lines /\ log' = [log EXCEPT ![job] = @ + 1]
    /\ UNCHANGED <<link, ended, unread, hurt, stopped, inst, node, wrapper, bounds>>

JobEnds ==
    /\ job # 0 /\ ~over /\ ~ended[job] /\ log[job] = Lines /\ ended' = [ended EXCEPT ![job] = TRUE]
    /\ UNCHANGED <<link, log, unread, hurt, stopped, inst, node, wrapper, bounds>>

\* The job's host is gone for good, or its log is.
LoseLog ==
    /\ MayMiss /\ ~hurt /\ job # 0 /\ hurt' = TRUE
    /\ unread' = [unread EXCEPT ![job] = TRUE] /\ ended' = [ended EXCEPT ![job] = TRUE]
    /\ UNCHANGED <<link, log, stopped, inst, node, wrapper, bounds>>

LoseFile ==
    /\ MayMiss /\ ~hurt /\ job # 0 /\ hurt' = TRUE /\ file' = [file EXCEPT ![FileOf(job)] = Nothing]
    /\ UNCHANGED <<link, log, ended, unread, stopped, inst, row, line, conn, pos, wrapper, bounds>>

-----------------------------------------------------------------------------
\* The instance.

HearRun ==
    /\ link
    /\ \/ run = "told" /\ run' = "heard" /\ UNCHANGED <<over, closed>>
       \* It came after `run_over`, so to the instance it is a run that is open.
       \/ run = "late" /\ over /\ over' = FALSE /\ closed' = FALSE /\ run' = "again"
    /\ UNCHANGED <<link, world, grant, job, lease, at, late, gone, ord, node, wrapper, bounds>>

Ask ==
    /\ grant = "none" /\ run \in {"heard", "again"} /\ ~over /\ grant' = "asks"
    /\ UNCHANGED <<link, world, run, job, lease, at, late, gone, over, closed, ord, node, wrapper, bounds>>

\* Rule 9.
EndAsk ==
    /\ grant = "asks" /\ over /\ grant' = "none"
    /\ UNCHANGED <<link, world, run, job, lease, at, late, gone, over, closed, ord, node, wrapper, bounds>>

GrantOwn ==
    /\ grant = "asks" /\ ~over /\ link /\ grant' = "own" /\ lease' = "held"
    /\ ord' = Order("granted", 0, 0)
    /\ UNCHANGED <<link, world, run, job, at, late, gone, over, closed, node, wrapper, bounds>>

\* The job is sent. The ask does not look whether the run is over by now: only its end stops it. A run
\* that is over gets no order.
GrantAway ==
    /\ grant = "asks" /\ grant' = "away" /\ job' = 1
    /\ ord' = IF over THEN ord ELSE Order("started", 1, 0)
    /\ UNCHANGED <<link, world, run, lease, at, late, gone, over, closed, node, wrapper, bounds>>

\* The first job is lost with its host, and the run gets another.
Again ==
    /\ MayLose /\ job = 1 /\ ~ended[1] /\ ~over /\ job' = 2 /\ ord' = Order("started", 2, 0)
    /\ at' = NotKnown /\ gone' = FALSE
    /\ UNCHANGED <<link, world, run, grant, lease, late, over, closed, node, wrapper, bounds>>

Copies == job # 0 /\ ~over /\ ~gone /\ link /\ ord.kind = "started" /\ ~ord.new

\* Rule 2. A file that is not there, once the node took the order, was removed.
ReadLength ==
    /\ Copies /\ at = NotKnown
    /\ LET f == file[FileOf(job)] IN
         IF f = Nothing
           THEN IF Break = "AppendMakes" THEN at' = 0 /\ UNCHANGED gone ELSE gone' = TRUE /\ UNCHANGED at
           ELSE at' = (IF Len(f) > Lines THEN Lines ELSE Len(f)) /\ UNCHANGED gone
    /\ UNCHANGED <<link, world, run, grant, job, lease, late, over, closed, ord, node, wrapper, bounds>>

\* The file of job j once `n` lines were appended at offset `o`.
Fits(j, o) ==
    LET f == file[FileOf(j)] IN
      IF f = Nothing THEN Break = "AppendMakes" /\ o = 0 ELSE Len(f) = o \/ Break = "AppendBlind"
Grown(j, o, n) ==
    LET f == file[FileOf(j)] IN
      [file EXCEPT ![FileOf(j)] = (IF f = Nothing THEN <<>> ELSE f) \o [i \in 1..n |-> <<j, o + i>>]]
Unread == log[job] - at

\* An append of all that the instance has not sent. The answer comes when all of it was written.
Put ==
    /\ Copies /\ at # NotKnown /\ Unread > 0 /\ ~unread[job]
    /\ IF Fits(job, at) THEN file' = Grown(job, at, Unread) /\ at' = log[job]
                        ELSE at' = NotKnown /\ UNCHANGED file
    /\ UNCHANGED <<link, world, run, grant, job, lease, late, gone, over, closed, ord, row, line, conn, pos, wrapper, bounds>>

\* No answer: `n` lines were written, or none yet, and then the append may come later.
PutUnheard(n) ==
    /\ unheard < MaxUnheard /\ unheard' = unheard + 1
    /\ Copies /\ at # NotKnown /\ Unread >= n /\ Unread > 0 /\ ~unread[job] /\ Fits(job, at)
    /\ file' = IF n = 0 THEN file ELSE Grown(job, at, n)
    /\ late' = IF n = 0 THEN [job |-> job, at |-> at] ELSE late
    /\ at' = NotKnown
    /\ UNCHANGED <<link, world, run, grant, job, lease, gone, over, closed, ord, row, line, conn, pos, wrapper, cuts, starts>>

LatePut ==
    /\ late.job # 0 /\ late' = [job |-> 0, at |-> 0]
    /\ file' = IF Fits(late.job, late.at) THEN Grown(late.job, late.at, 1) ELSE file
    /\ UNCHANGED <<link, world, run, grant, job, lease, at, gone, over, closed, ord, row, line, conn, pos, wrapper, bounds>>

\* Rule 3.
GiveEnd ==
    /\ job # 0 /\ ~over /\ ord.kind = "started" /\ ended[job]
    /\ LET whole == Copies /\ at = log[job] /\ ~unread[job]
           short == gone \/ (Copies /\ at # NotKnown /\ unread[job])
           size == IF gone THEN 0 ELSE at
       IN /\ whole \/ short \/ (Break = "EndWithJob" /\ at # NotKnown)
          /\ ord' = Order(IF short /\ Break # "HidesGap" THEN "short" ELSE "ended", job, size)
    /\ UNCHANGED <<link, world, run, grant, job, lease, at, late, gone, over, closed, node, wrapper, bounds>>

CutIsEnd ==
    /\ Break = "CutIsEnd" /\ job # 0 /\ ~link /\ ord.kind = "started" /\ ord' = Order("unknown", job, 0)
    /\ UNCHANGED <<link, world, run, grant, job, lease, at, late, gone, over, closed, node, wrapper, bounds>>

\* `run_over`, and the lease's owner that answers by it. It comes once, and after the fact `run`. One of a
\* run that the instance never heard of changes nothing.
HearOver ==
    /\ link /\ row = "over" /\ ~over /\ over' = TRUE /\ run \notin {"told", "again"}
    /\ lease' = IF lease = "held" THEN "released" ELSE lease
    /\ UNCHANGED <<link, world, run, grant, job, at, late, gone, closed, ord, node, wrapper, bounds>>

\* Rules 8 and 9. When there is no job, there is nothing to end, and it looks no more.
EndJob ==
    /\ ~closed /\ (over \/ (Break = "SilenceEnds" /\ ~link /\ job # 0))
    /\ (grant # "asks" \/ Break = "CancelFirst") /\ (Break = "OverForgotten" => starts = 0)
    /\ closed' = TRUE
    /\ IF job # 0 /\ ~ended[job] THEN ended' = [ended EXCEPT ![job] = TRUE] /\ stopped' = TRUE
                                 ELSE UNCHANGED <<ended, stopped>>
    /\ UNCHANGED <<link, log, unread, hurt, run, grant, job, lease, at, late, gone, over, ord, node, wrapper, bounds>>

-----------------------------------------------------------------------------
\* The node.

\* The snapshot is made, or there is none: the instance is told of the run (rule 9).
Ready ==
    /\ run = "none"
    /\ \/ row = "open" /\ run' = "told"
       \/ Break = "ReadyReopens" /\ row = "over" /\ run' = "late"
    /\ UNCHANGED <<link, world, grant, job, lease, at, late, gone, over, closed, ord, node, wrapper, bounds>>

\* Rule 1. An order for a run that the node lost gives it its row back, and its file is still there.
TakeOrder ==
    /\ link /\ ord.new /\ ord' = [ord EXCEPT !.new = FALSE]
    /\ IF row = "over" THEN UNCHANGED <<row, line, file>>
       ELSE /\ row' = "open" /\ line' = ord'
            /\ file' = IF ord.kind = "started" /\ file[FileOf(ord.job)] = Nothing
                         THEN [file EXCEPT ![FileOf(ord.job)] = <<>>] ELSE file
    /\ UNCHANGED <<link, world, run, grant, job, lease, at, late, gone, over, closed, conn, pos, wrapper, bounds>>

\* The wrapper's process prints what its connection brings: one line of its current job.
Send ==
    /\ conn /\ wrap = "waits" /\ row = "open" /\ line.job # 0
    /\ LET f == file[FileOf(line.job)] IN
         /\ f # Nothing /\ pos[line.job] < Len(f)
         /\ out' = Append(out, f[pos[line.job] + 1])
         /\ pos' = [pos EXCEPT ![line.job] = @ + 1]
    /\ UNCHANGED <<link, world, inst, row, line, file, conn, wrap, said, bounds>>

SayEnd ==
    /\ conn /\ wrap = "waits" /\ row = "open" /\ line.kind \in {"ended", "short", "unknown"}
    /\ pos[line.job] >= line.size \/ Break = "EndAtOnce"
    /\ wrap' = "over" /\ said' = line.kind
    /\ UNCHANGED <<link, world, inst, node, out, bounds>>

\* The end is given only when the file has all of it. So a shorter file has lost some since, and no
\* wait would bring it.
SayShort ==
    /\ conn /\ wrap = "waits" /\ row = "open" /\ line.kind = "ended" /\ Break # "WaitsForLost"
    /\ LET f == file[FileOf(line.job)]
           there == IF f = Nothing THEN 0 ELSE Len(f)
       IN there < line.size /\ pos[line.job] >= there /\ pos[line.job] < line.size
    /\ wrap' = "over" /\ said' = "short"
    /\ UNCHANGED <<link, world, inst, node, out, bounds>>

SayGrant ==
    /\ conn /\ wrap = "waits" /\ row = "open" /\ line.kind = "granted" /\ wrap' = "runs"
    /\ UNCHANGED <<link, world, inst, node, out, said, bounds>>

\* Rule 4. It joins its row, or after a lost store has a new one.
Join ==
    /\ ~conn /\ wrap = "waits" /\ conn' = TRUE
    /\ row' = "open"
    /\ pos' = [j \in Jobs |-> IF Break = "FromTheStart" THEN 0 ELSE Printed(j)]
    /\ UNCHANGED <<link, world, inst, line, file, wrapper, bounds>>

\* Rules 6 and 7, in one commit. A row that was lost comes back by the order, and then ends here.
SeeOver ==
    /\ wrap = "over" /\ row = "open"
    /\ row' = IF Break = "OverUntold" /\ ~link THEN "none" ELSE "over"
    /\ file' = [j \in Jobs |-> Nothing]
    /\ UNCHANGED <<link, world, inst, line, conn, pos, wrapper, bounds>>

SweepUnknown ==
    /\ Break = "RemovedEarly" /\ row = "none" /\ file' = [j \in Jobs |-> Nothing]
    /\ UNCHANGED <<link, world, inst, row, line, conn, pos, wrapper, bounds>>

-----------------------------------------------------------------------------
\* What goes wrong.

Cut ==
    /\ link /\ cuts < MaxCuts /\ link' = FALSE /\ cuts' = cuts + 1 /\ at' = NotKnown
    /\ UNCHANGED <<world, run, grant, job, lease, late, gone, over, closed, ord, node, wrapper, starts, unheard>>

LinkBack ==
    /\ ~link /\ link' = TRUE
    /\ UNCHANGED <<world, inst, node, wrapper, bounds>>

\* The ask ends with it, and is made again.
RestartInstance ==
    /\ starts < MaxStarts /\ starts' = starts + 1 /\ at' = NotKnown
    /\ grant' = IF grant = "asks" THEN "none" ELSE grant
    /\ UNCHANGED <<link, world, run, job, lease, late, gone, over, closed, ord, node, wrapper, cuts, unheard>>

RestartNode ==
    /\ starts < MaxStarts /\ starts' = starts + 1 /\ conn' = FALSE
    /\ UNCHANGED <<link, world, inst, row, line, file, pos, wrapper, cuts, unheard>>

\* With its store the node loses the row, and a fact that was not sent. The instance writes the order again (HostRun.tla's rule 6).
Wipe ==
    /\ starts < MaxStarts /\ starts' = starts + 1 /\ row # "over" /\ row' = "none" /\ line' = Empty
    /\ conn' = FALSE /\ ord' = [ord EXCEPT !.new = ord.kind # "none"]
    /\ run' = IF run = "told" THEN "none" ELSE run
    /\ UNCHANGED <<link, world, grant, job, lease, at, late, gone, over, closed, file, pos, wrapper, cuts, unheard>>

Killed ==
    /\ wrap = "waits" /\ wrap' = "over"
    /\ UNCHANGED <<link, world, inst, node, out, said, bounds>>

CommandEnds ==
    /\ wrap = "runs" /\ wrap' = "over"
    /\ UNCHANGED <<link, world, inst, node, out, said, bounds>>

-----------------------------------------------------------------------------

Framework ==
    \/ Ready \/ HearRun \/ Ask \/ EndAsk
    \/ Write \/ (wrap # "over" /\ JobEnds) \/ GrantOwn \/ GrantAway \/ ReadLength \/ Put \/ GiveEnd \/ HearOver \/ EndJob
    \/ LatePut \/ TakeOrder \/ Send \/ SayEnd \/ SayShort \/ SayGrant \/ Join \/ SeeOver \/ LinkBack

Next ==
    \/ Framework \/ JobEnds \/ (\E n \in 0..Lines : PutUnheard(n)) \/ LoseLog \/ LoseFile \/ Again \/ CutIsEnd
    \/ SweepUnknown \/ Cut \/ RestartInstance \/ RestartNode \/ Wipe \/ Killed \/ CommandEnds

Spec == Init /\ [][Next]_vars /\ WF_vars(Framework)

TypeOK ==
    /\ {link, gone, over, closed, conn, hurt} \subseteq BOOLEAN /\ run \in {"none", "told", "heard", "late", "again"}
    /\ log \in [Jobs -> 0..Lines] /\ ended \in [Jobs -> BOOLEAN]
    /\ grant \in {"none", "asks", "own", "away"} /\ job \in 0..2 /\ lease \in {"none", "held", "released"}
    /\ at \in 0..NotKnown /\ row \in {"open", "none", "over"} /\ wrap \in {"waits", "runs", "over"}
    /\ said \in {"none", "ended", "short", "unknown"}

\* The wrapper prints each job's lines in turn, from the first, and none twice.
InTurn ==
    \A i \in 1..Len(out) : out[i][2] = 1 + Len(SelectSeq(SubSeq(out, 1, i - 1), LAMBDA l : l[1] = out[i][1]))

\* It hears the end only after the last line of the job that ended.
WholeLog == said = "ended" => Printed(job) = Lines

\* An end says that some is missing only when a log or a file was lost.
ShortIsTrue == said = "short" => hurt

\* An outage does not end a run whose job runs.
EndIsTheJobs == said # "unknown"

\* The own command runs under its lease.
LeaseCoversRun == wrap = "runs" => lease = "held"

\* Each wrapper hears an answer, or was killed.
Served == wrap = "waits" ~> wrap # "waits"

\* No lease stays with a wrapper that is gone.
LeaseEnds == wrap = "over" ~> lease # "held"

\* Only a stored `run_over` ends a job that did not end by itself.
OnlyOver == stopped => over

\* No job runs on for a wrapper that is gone.
JobGoes == wrap = "over" ~> [](job = 0 \/ ended[job])

\* No file stays once the wrapper is gone.
LogGoes == wrap = "over" ~> [](\A j \in Jobs : file[j] = Nothing)

=============================================================================
