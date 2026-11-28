------------------------------ MODULE RemoteRun ------------------------------
(***************************************************************************)
(* A heavy command run on another host (F-296). An agent's `caf-run` asks *)
(* the plug, the plug runs the command there as a job (Jobs.run/6), under *)
(* that host's slot, streams the job's log back line by line and ends     *)
(* with the job's exit code. The host may go away at any step, the agent  *)
(* may interrupt its wrapper at any step, and the wrapper's stream may be *)
(* cut at any step.                                                        *)
(*                                                                         *)
(* Models CodingAgentFramework.Runs.Remote (the remote path: the run in a *)
(* process of its own, the log read from an offset and sent as lines, the *)
(* end line only after the log's last line, the give-up once the host     *)
(* reads away for its bound, and the run's process ended when the wrapper  *)
(* is gone, with the job's cancel asked of Jobs), CodingAgentFramework.Runs *)
(* (the wrapper's `ended` line and its exit codes), and                    *)
(* CodingAgentFramework.Jobs (a caller's process that ends leaves the row  *)
(* owed; an owed row is settled from the host once it answers; a cancel   *)
(* ends the job's group through the host; an end is written only to a row *)
(* that holds none; a run with `alone:` is refused while its copy has a    *)
(* job not yet read ended; the lease's holder is the row, released once it *)
(* holds the job's end).                                                   *)
(*                                                                         *)
(* F-308: a job nobody reads any more (its wrapper gone, or given up) is   *)
(* ended on its host: its process group is killed through the host and its *)
(* exit file reads `canceled`, and its lease is released only once Jobs    *)
(* reads that end there. One copy runs one job at a time: a run whose copy *)
(* has a job not yet read ended is refused (`copy_busy`), never started    *)
(* beside it. The run's call and Jobs may both read the job's end, since   *)
(* the call's write may still be on its way when its process is ended;     *)
(* the row takes the first, once.                                          *)
(*                                                                         *)
(* Alone, the spec has one other host with two slots and two runs on it,   *)
(* both in one copy (one agent's reruns): the slots alone would let both   *)
(* run, so the copy's rule is what keeps them apart. HostSlots.tla checks  *)
(* the slot per host, Host.tla the placement, Schedule.tla's Fence a start *)
(* that lands late, and Copy.tla a restart of the framework, which leaves  *)
(* the row owed with no cancel. The placement, the lease and the start are *)
(* one step (Grant). A job on the host runs on while the host is away from *)
(* the workstation: away is a lost connection or a host asleep, not a host *)
(* that ended its jobs.                                                    *)
(*                                                                         *)
(* The exit the wrapper gives: the job's own code; "unknown" (69) once    *)
(* the host was away for the plug's bound or the stream was cut; "refused" *)
(* (75) when nothing ran; "killed" when the agent ended it (Ctrl-C).       *)
(*                                                                         *)
(* Fairness: the job ends (its exit or the host's timeout), a killed group *)
(* dies, the host comes back, a deadline comes, a write on its way         *)
(* arrives; the stream, the end, the give-up, the read, the cancel and the *)
(* settle each happen if they stay possible often enough. Going away, a    *)
(* cut and an interrupt get none.                                          *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_RemoteRun_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Break   \* "none", or the rule changed (see Breaks)

Breaks == {
    "none",
    "FreeOnAway",     \* the give-up releases the slot while the job may still run on the host
    "KeepSlot",       \* the give-up leaves the row to nobody, so its slot is never freed
    "ReportSuccess",  \* the give-up exits 0, as if the job had passed
    "CodeBeforeLog",  \* the end line goes once the run answers, before the log's last lines
    "NoCancel",       \* the wrapper gone ends the run's process alone: the job runs on, unread
    "EndAtCancel",    \* the cancel's send is taken as the job's end, before it is read dead
    "SharedCopy",     \* a run starts in a copy whose job is not yet read ended
    "Rewrite"         \* the call's end, on its way, is written to a row that already holds one
}

ASSUME Break \in Breaks

Runs == 1..2
Cap == 2
Lines == 1
Codes == {"0"}
Outs == Codes \cup {"none", "unknown", "refused", "killed"}

VARIABLES
    w,      \* r -> "idle", "queued", "running" or "done": the wrapper and its ask
    out,    \* r -> the wrapper's exit (Outs), "none" until it exits
    job,    \* r -> "none", "live" or "ended": the job on the host
    code,   \* r -> the code the job exited with, "canceled", or "none"
    wrote,  \* r -> the lines the job wrote to its log on the host
    sent,   \* r -> the lines the plug streamed to the wrapper
    row,    \* r -> Jobs' row: "none", "asked", "run" (its call watches), "owed", "ended", or
            \*      "refused" (nothing ran)
    call,   \* r -> the run's call: "none", "watch" (it waits for the job's end), or "read" (it
            \*      read the end, and its write to the row is on its way)
    cancel, \* r -> "no", "asked" (Jobs owes the job's end on its host) or "sent" (its group
            \*      was signaled there)
    ends,   \* r -> how many times the job's end was written to its row
    lease,  \* r -> r's lease holds the host's slot
    up      \* the host answers the workstation

vars == <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease, up>>

-----------------------------------------------------------------------------

Held == Cardinality({r \in Runs : lease[r]})

\* r's copy has a job of another run not yet read ended (the one copy both runs share).
Busy(r) == \E o \in Runs \ {r} : row[o] \in {"asked", "run", "owed"}

Init ==
    /\ w = [r \in Runs |-> "idle"]
    /\ out = [r \in Runs |-> "none"]
    /\ job = [r \in Runs |-> "none"]
    /\ code = [r \in Runs |-> "none"]
    /\ wrote = [r \in Runs |-> 0]
    /\ sent = [r \in Runs |-> 0]
    /\ row = [r \in Runs |-> "none"]
    /\ call = [r \in Runs |-> "none"]
    /\ cancel = [r \in Runs |-> "no"]
    /\ ends = [r \in Runs |-> 0]
    /\ lease = [r \in Runs |-> FALSE]
    /\ up = TRUE

\* The wrapper asks. A host away refuses the placement at once, and a copy busy refuses the ask
\* before its row: nothing ran (75). Otherwise the row is written `asked`, its lease asked for.
Ask(r) ==
    /\ w[r] = "idle"
    /\ IF up /\ (~Busy(r) \/ Break = "SharedCopy")
         THEN /\ w' = [w EXCEPT ![r] = "queued"]
              /\ row' = [row EXCEPT ![r] = "asked"]
              /\ UNCHANGED out
         ELSE /\ w' = [w EXCEPT ![r] = "done"]
              /\ out' = [out EXCEPT ![r] = "refused"]
              /\ UNCHANGED row
    /\ UNCHANGED <<job, code, wrote, sent, call, cancel, ends, lease, up>>

\* Placed, leased and started in one step: the row is the lease's holder, the call watches.
Grant(r) ==
    /\ w[r] = "queued"
    /\ row[r] = "asked"
    /\ up
    /\ Held < Cap
    /\ w' = [w EXCEPT ![r] = "running"]
    /\ lease' = [lease EXCEPT ![r] = TRUE]
    /\ row' = [row EXCEPT ![r] = "run"]
    /\ call' = [call EXCEPT ![r] = "watch"]
    /\ job' = [job EXCEPT ![r] = "live"]
    /\ UNCHANGED <<out, code, wrote, sent, cancel, ends, up>>

\* A queued ask ends at its wait: refused, nothing ran.
Expire(r) ==
    /\ w[r] = "queued"
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = "refused"]
    /\ row' = [row EXCEPT ![r] = "refused"]
    /\ UNCHANGED <<job, code, wrote, sent, call, cancel, ends, lease, up>>

\* The job writes a line on the host, whether or not the host answers the workstation.
Write(r) ==
    /\ job[r] = "live"
    /\ wrote[r] < Lines
    /\ wrote' = [wrote EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<w, out, job, code, sent, row, call, cancel, ends, lease, up>>

\* The job exits on the host with a code, or the host's timeout ends it.
Exit(r) ==
    /\ job[r] = "live"
    /\ \E c \in Codes : code' = [code EXCEPT ![r] = c]
    /\ job' = [job EXCEPT ![r] = "ended"]
    /\ UNCHANGED <<w, out, wrote, sent, row, call, cancel, ends, lease, up>>

\* The plug reads one more line of the log and sends it.
Stream(r) ==
    /\ w[r] = "running"
    /\ up
    /\ sent[r] < wrote[r]
    /\ sent' = [sent EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<w, out, job, code, wrote, row, call, cancel, ends, lease, up>>

\* The run's call reads the job dead on the host, and its end: its write to the row is on its way.
Read(r) ==
    /\ call[r] = "watch"
    /\ up
    /\ job[r] = "ended"
    /\ call' = [call EXCEPT ![r] = "read"]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, cancel, ends, lease, up>>

\* The call's write of the end arrives, even from a process since ended. It is the row's end only
\* while the row holds none; a row already ended keeps the end it has.
Put(r) ==
    /\ call[r] = "read"
    /\ call' = [call EXCEPT ![r] = "none"]
    /\ IF row[r] \in {"run", "owed"} \/ Break = "Rewrite"
         THEN /\ row' = [row EXCEPT ![r] = "ended"]
              /\ ends' = [ends EXCEPT ![r] = @ + 1]
         ELSE UNCHANGED <<row, ends>>
    /\ UNCHANGED <<w, out, job, code, wrote, sent, cancel, lease, up>>

\* The run answered the end its call wrote; the plug sends the end line once the log is read to
\* its end, and the wrapper exits with the job's code.
Finish(r) ==
    /\ w[r] = "running"
    /\ up
    /\ row[r] = "ended"
    /\ sent[r] = wrote[r] \/ Break = "CodeBeforeLog"
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = code[r]]
    /\ UNCHANGED <<job, code, wrote, sent, row, call, cancel, ends, lease, up>>

\* The plug ends the run's process because nobody will read the job: its row, while it holds no
\* end, is owed, and Jobs is asked to end the job on its host. A write the call already sent
\* still arrives.
Abandon(r) ==
    /\ call' = [call EXCEPT ![r] = IF @ = "read" THEN "read" ELSE "none"]
    /\ IF row[r] = "run"
         THEN /\ row' = [row EXCEPT ![r] = "owed"]
              /\ cancel' = [cancel EXCEPT ![r] = IF Break = "NoCancel" THEN "no" ELSE "asked"]
         ELSE UNCHANGED <<row, cancel>>

\* The host read away for the plug's bound: the run is abandoned, and the wrapper exits 69.
GiveUp(r) ==
    /\ w[r] = "running"
    /\ ~up
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = IF Break = "ReportSuccess" THEN "0" ELSE "unknown"]
    /\ CASE Break = "FreeOnAway" /\ row[r] = "run" ->
              row' = [row EXCEPT ![r] = "ended"] /\ UNCHANGED <<call, cancel>>
         [] Break = "KeepSlot" ->
              call' = [call EXCEPT ![r] = "none"] /\ UNCHANGED <<row, cancel>>
         [] OTHER -> Abandon(r)
    /\ UNCHANGED <<job, code, wrote, sent, ends, lease, up>>

\* The wrapper's stream is cut by the ask's bound, and the wrapper exits 69, never running the
\* command again: a wrapper gone, found at the plug's next write.
Cut(r) ==
    /\ w[r] = "running"
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = "unknown"]
    /\ Abandon(r)
    /\ UNCHANGED <<job, code, wrote, sent, ends, lease, up>>

\* The agent's Ctrl-C ends the wrapper. Queued, its ask leaves the queue and nothing ran; running,
\* the plug's next write fails and it abandons the run.
Interrupt(r) ==
    /\ w[r] \in {"queued", "running"}
    /\ w' = [w EXCEPT ![r] = "done"]
    /\ out' = [out EXCEPT ![r] = "killed"]
    /\ IF w[r] = "queued"
         THEN row' = [row EXCEPT ![r] = "refused"] /\ UNCHANGED <<call, cancel>>
         ELSE Abandon(r)
    /\ UNCHANGED <<job, code, wrote, sent, ends, lease, up>>

\* Jobs ends an owed job whose cancel is asked: through the host, it takes the exit file's turn
\* (`canceled`) and kills the job's group. The row holds no end yet: that is read once the job is
\* dead.
Cancel(r) ==
    /\ cancel[r] = "asked"
    /\ row[r] = "owed"
    /\ up
    /\ job[r] = "live"
    /\ cancel' = [cancel EXCEPT ![r] = "sent"]
    /\ IF Break = "EndAtCancel"
         THEN /\ row' = [row EXCEPT ![r] = "ended"]
              /\ ends' = [ends EXCEPT ![r] = @ + 1]
         ELSE UNCHANGED <<row, ends>>
    /\ UNCHANGED <<w, out, job, code, wrote, sent, call, lease, up>>

\* The killed group dies on the host, whether or not the host answers the workstation.
Die(r) ==
    /\ cancel[r] = "sent"
    /\ job[r] = "live"
    /\ job' = [job EXCEPT ![r] = "ended"]
    /\ code' = [code EXCEPT ![r] = "canceled"]
    /\ UNCHANGED <<w, out, wrote, sent, row, call, cancel, ends, lease, up>>

\* Jobs settles an owed row from the host once it answers and the job has ended.
Settle(r) ==
    /\ row[r] = "owed"
    /\ up
    /\ job[r] = "ended"
    /\ row' = [row EXCEPT ![r] = "ended"]
    /\ ends' = [ends EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, call, cancel, lease, up>>

\* The Scheduler reads the row's end and releases the lease.
Release(r) ==
    /\ lease[r]
    /\ row[r] = "ended"
    /\ lease' = [lease EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, up>>

Go ==
    /\ up
    /\ up' = FALSE
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease>>

Back ==
    /\ ~up
    /\ up' = TRUE
    /\ UNCHANGED <<w, out, job, code, wrote, sent, row, call, cancel, ends, lease>>

Next ==
    \/ \E r \in Runs :
        \/ Ask(r) \/ Grant(r) \/ Expire(r) \/ Write(r) \/ Exit(r) \/ Stream(r) \/ Read(r)
        \/ Put(r) \/ Finish(r) \/ GiveUp(r) \/ Cut(r) \/ Interrupt(r) \/ Cancel(r) \/ Die(r)
        \/ Settle(r) \/ Release(r)
    \/ Go \/ Back

\* The steps fairness is stated over, one group each, so the check stays small: the host's own
\* (the job ends, a killed group dies), the plug's (each ends the wrapper or nears its end, and
\* the log is finite), and the readers' of the host (the call's read, Jobs' cancel and settle).
OnHost(r) == Exit(r) \/ Die(r)
Plug(r) == Stream(r) \/ Finish(r) \/ GiveUp(r)
Reader(r) == Read(r) \/ Cancel(r) \/ Settle(r)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Back)
    /\ \A r \in Runs :
        /\ WF_vars(Expire(r)) /\ WF_vars(OnHost(r)) /\ WF_vars(Release(r)) /\ WF_vars(Put(r))
        /\ SF_vars(Plug(r)) /\ SF_vars(Reader(r))

-----------------------------------------------------------------------------

TypeOK ==
    /\ w \in [Runs -> {"idle", "queued", "running", "done"}]
    /\ out \in [Runs -> Outs]
    /\ job \in [Runs -> {"none", "live", "ended"}]
    /\ code \in [Runs -> Codes \cup {"none", "canceled"}]
    /\ wrote \in [Runs -> 0..Lines]
    /\ sent \in [Runs -> 0..Lines]
    /\ row \in [Runs -> {"none", "asked", "run", "owed", "ended", "refused"}]
    /\ call \in [Runs -> {"none", "watch", "read"}]
    /\ cancel \in [Runs -> {"no", "asked", "sent"}]
    /\ ends \in [Runs -> 0..2]
    /\ lease \in [Runs -> BOOLEAN]
    /\ up \in BOOLEAN

\* The jobs running on the host never pass its slots, a host away or not.
HostCapacity == Cardinality({r \in Runs : job[r] = "live"}) <= Cap

\* A job runs on the host only under its unreleased lease.
NoRunUnleased == \A r \in Runs : job[r] = "live" => lease[r]

\* A wrapper exits with a code only when the job exited with that code.
TrueCode == \A r \in Runs : out[r] \in Codes => job[r] = "ended" /\ code[r] = out[r]

\* A wrapper exits with the job's code only once every line of the log reached it.
WholeStream == \A r \in Runs : out[r] \in Codes => sent[r] = wrote[r]

\* One copy runs one job at a time: a job started and not yet read ended has the copy alone.
OneJobPerCopy == Cardinality({r \in Runs : job[r] # "none" /\ row[r] \in {"run", "owed"}}) <= 1

\* A job nobody reads any more (its row owed: the run's process was ended) is ended on its host:
\* while it lives, its cancel is owed or sent.
OrphanEnded == \A r \in Runs : row[r] = "owed" /\ job[r] = "live" => cancel[r] # "no"

\* The end read from the host is the row's end once, whoever read it.
EndOnce == \A r \in Runs : ends[r] <= 1

\* Every wrapper exits.
WrapperEnds == \A r \in Runs : w[r] \in {"queued", "running"} ~> w[r] = "done"

\* Every slot is freed, a host away, a cut or an interrupt included: once the job's end is read.
SlotFreed == \A r \in Runs : lease[r] ~> ~lease[r]

\* Every end on the host becomes the row's, the wrapper there or not.
EndRead == \A r \in Runs : job[r] = "ended" ~> row[r] = "ended"

=============================================================================
