---------------------------- MODULE RegistryStart ----------------------------
(***************************************************************************)
(* The starts a Registry keeps between its reads (F-898). A session file   *)
(* names a process by its pid and its start in clock ticks. Every check    *)
(* and signal compares the form `ps` prints, which is the host's boot      *)
(* time plus the ticks. A read keeps each pair's form, so a read in which  *)
(* nothing moved starts no ps. Two things can make a kept form wrong: the  *)
(* pid is taken by another process, and the clock is stepped, which moves  *)
(* the boot time and so the form of every process that runs.              *)
(*                                                                         *)
(* A read takes the files, then each pid's stat file (its ticks, compared *)
(* exactly), then the boot time. The kept forms are used only when every   *)
(* live pair has one kept under that boot time. Else one ps gives the      *)
(* forms of all of them, between two reads of the stat files and of the    *)
(* boot time, and they are kept only when the boot time stood.             *)
(*                                                                         *)
(* Models CodingAgentFramework.Registry (`take/1`, `by_ticks/4`, what     *)
(* `ended/3` keeps) and CodingAgentFramework.Holder.Process               *)
(* (`from_ticks/3`, `judge_stats/2`).                                      *)
(*                                                                         *)
(* A process is a number, its ticks, used once. The boot time is a number  *)
(* that each clock step raises, so a form is the boot time it was made     *)
(* with. Left abstract: two steps inside one ps that undo each other to    *)
(* the second; a start in the ps form, which is checked by a ps at each    *)
(* read; who shares a read and the table's write (RegistryRead.tla).      *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_RegistryStart_<value>.cfg that TLC must fail.               *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    Pids,      \* the pids
    MaxProcs,  \* the processes started in all
    MaxSteps,  \* the clock's steps in all
    Fails,     \* the reads of a stat file, a boot time or a ps that fail, in all
    Restarts,  \* the restarts of the Registry
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "TrustKept",       \* a kept pair is live with no look at its stat file
    "KeepAcrossStep",  \* a kept form is used whatever the boot time
    "KeepGone",        \* a pair stays kept once its file is gone
    "MixForms",        \* the ps gives the forms of the new pairs alone
    "BootOnce"         \* a form is kept under the boot time before the ps alone
}

ASSUME Break \in Breaks

None == -1
Procs == 1..MaxProcs
Boots == 0..MaxSteps

VARIABLES
    proc,      \* each pid's process, or 0
    file,      \* the process each pid's session file names, or 0
    started,   \* the processes started so far
    boot,      \* the host's boot time
    kept,      \* the forms kept: <<pid, process, form>>
    at,        \* the boot time they are kept under, or None
    phase,     \* the read: "idle", "files", "stats", "ps", "again"
    took,      \* the files as the read took them
    verdict,   \* what the read knows of each pid's pair
    before,    \* the boot time before the ps
    form,      \* each pid's form in the read, or None
    ran,       \* ghost: every <<pid, process>> that ran during the read
    boots,     \* ghost: every boot time there was during the read
    fails, restarts

vars == <<proc, file, started, boot, kept, at, phase, took, verdict, before, form, ran, boots,
          fails, restarts>>
host == <<proc, file, started, boot>>

Now == {<<p, proc[p]>> : p \in {q \in Pids : proc[q] # 0}}
Pairs == {<<p, took[p]>> : p \in {q \in Pids : took[q] # 0}}
Live == {p \in Pids : verdict[p] = "live"}

Init ==
    /\ proc = [p \in Pids |-> 0] /\ file = [p \in Pids |-> 0]
    /\ started = 0 /\ boot = 0
    /\ kept = {} /\ at = None
    /\ phase = "idle" /\ took = [p \in Pids |-> 0]
    /\ verdict = [p \in Pids |-> "none"] /\ before = None
    /\ form = [p \in Pids |-> None]
    /\ ran = {} /\ boots = {} /\ fails = 0 /\ restarts = 0

-----------------------------------------------------------------------------
(* The host. The ghosts note what holds while a read runs. *)

Seen == IF phase = "idle" THEN UNCHANGED <<ran, boots>>
                          ELSE ran' = ran \cup Now' /\ boots' = boots \cup {boot'}

Reader == <<kept, at, phase, took, verdict, before, form, fails, restarts>>

Start(p) ==
    /\ proc[p] = 0 /\ started < MaxProcs
    /\ started' = started + 1
    /\ proc' = [proc EXCEPT ![p] = started + 1]
    /\ UNCHANGED <<file, boot>> /\ Seen /\ UNCHANGED Reader

WriteFile(p) ==
    /\ proc[p] # 0 /\ file[p] # proc[p]
    /\ file' = [file EXCEPT ![p] = proc[p]]
    /\ UNCHANGED <<proc, started, boot>> /\ Seen /\ UNCHANGED Reader

\* A process ends. Its file goes with it, or stays when it was killed.
Exit(p) ==
    /\ proc[p] # 0
    /\ proc' = [proc EXCEPT ![p] = 0]
    /\ file' \in {file, [file EXCEPT ![p] = 0]}
    /\ UNCHANGED <<started, boot>> /\ Seen /\ UNCHANGED Reader

Step ==
    /\ boot < MaxSteps
    /\ boot' = boot + 1
    /\ UNCHANGED <<proc, file, started>> /\ Seen /\ UNCHANGED Reader

-----------------------------------------------------------------------------
(* The read *)

\* A stat file's or the boot time's reading may fail.
Fail == fails < Fails /\ fails' = fails + 1

\* The shell takes the files.
Files ==
    /\ phase = "idle"
    /\ phase' = "files" /\ took' = file
    /\ verdict' = [p \in Pids |-> "none"] /\ form' = [p \in Pids |-> None]
    /\ before' = None
    /\ ran' = Now /\ boots' = {boot}
    /\ UNCHANGED <<host, kept, at, fails, restarts>>

Judged(p) ==
    IF took[p] = 0 THEN "none"
    ELSE IF Break = "TrustKept" /\ \E k \in kept : k[1] = p /\ k[2] = took[p] THEN "live"
    ELSE IF proc[p] = 0 THEN "gone"
    ELSE IF proc[p] = took[p] THEN "live" ELSE "replaced"

\* Then each pid's stat file; one that cannot be read is unknown.
Stats ==
    /\ phase = "files"
    /\ \/ verdict' = [p \in Pids |-> Judged(p)] /\ UNCHANGED fails
       \/ /\ Fail
          /\ \E q \in Pids : verdict' = [p \in Pids |->
                 IF p = q /\ took[p] # 0 THEN "unknown" ELSE Judged(p)]
    /\ phase' = "stats"
    /\ UNCHANGED <<host, kept, at, took, before, form, ran, boots, restarts>>

Usable(b) == IF b # None /\ (at = b \/ (Break = "KeepAcrossStep" /\ at # None))
             THEN kept ELSE {}
Has(k, p) == \E x \in k : x[1] = p /\ x[2] = took[p]
FormOf(k, p) == (CHOOSE x \in k : x[1] = p /\ x[2] = took[p])[3]

\* Then the boot time. Every live pair with a form kept under it: the read is done, with no ps.
Decide(b) ==
    /\ phase = "stats"
    /\ LET use == Usable(b)
           have == {p \in Live : Has(use, p)}
       IN IF have = Live
          THEN /\ phase' = "idle"
               /\ form' = [p \in Pids |-> IF p \in Live THEN FormOf(use, p) ELSE None]
               /\ kept' = IF Break = "KeepGone" THEN use
                          ELSE {k \in use : <<k[1], k[2]>> \in Pairs}
               /\ at' = IF Break = "KeepAcrossStep" /\ b # None /\ at # None THEN at ELSE b
          ELSE /\ phase' = "ps"
               /\ form' = [p \in Pids |-> IF Break = "MixForms" /\ p \in have
                                          THEN FormOf(use, p) ELSE None]
               /\ UNCHANGED <<kept, at>>
    /\ UNCHANGED <<host, took, verdict, before, ran, boots, restarts>>

Boot == \/ Decide(boot) /\ UNCHANGED fails
        \/ Decide(None) /\ Fail

\* `from_ticks/3`: the boot time and the stat files, and the ps after them.
Before ==
    /\ phase = "ps" /\ before = None
    /\ before' = boot
    /\ verdict' = [p \in Pids |-> IF p \in Live THEN Judged(p) ELSE verdict[p]]
    /\ UNCHANGED <<host, kept, at, phase, took, form, ran, boots, fails, restarts>>

\* The ps gives every live pair's form at one boot time, or fails and leaves them unknown.
Ps ==
    /\ phase = "ps" /\ before # None
    /\ \/ /\ form' = [p \in Pids |-> IF p \in Live /\ form[p] = None THEN boot ELSE form[p]]
          /\ UNCHANGED <<verdict, fails>>
       \/ /\ Fail
          /\ verdict' = [p \in Pids |-> IF p \in Live THEN "unknown" ELSE verdict[p]]
          /\ form' = [p \in Pids |-> None]
    /\ phase' = "again"
    /\ UNCHANGED <<host, kept, at, took, before, ran, boots, restarts>>

\* The stat files and the boot time again. The forms are kept only when the boot time stood.
Again ==
    /\ phase = "again"
    /\ LET v == [p \in Pids |-> IF p \in Live THEN Judged(p) ELSE verdict[p]]
           now == {p \in Pids : v[p] = "live"}
           stood == before = boot \/ Break = "BootOnce"
       IN /\ verdict' = v
          /\ form' = [p \in Pids |-> IF p \in now THEN form[p] ELSE None]
          /\ kept' = IF stood THEN {<<p, took[p], form[p]>> : p \in now} ELSE {}
          /\ at' = IF stood THEN before ELSE None
    /\ phase' = "idle"
    /\ UNCHANGED <<host, took, before, ran, boots, fails, restarts>>

\* The Registry restarts: its read ends, and it keeps nothing.
Restart ==
    /\ restarts < Restarts
    /\ restarts' = restarts + 1
    /\ kept' = {} /\ at' = None
    /\ phase' = "idle" /\ took' = [p \in Pids |-> 0]
    /\ verdict' = [p \in Pids |-> "none"] /\ before' = None
    /\ form' = [p \in Pids |-> None] /\ ran' = {} /\ boots' = {}
    /\ UNCHANGED <<host, fails>>

Next ==
    \/ \E p \in Pids : Start(p) \/ WriteFile(p) \/ Exit(p)
    \/ Step \/ Files \/ Stats \/ Boot \/ Before \/ Ps \/ Again \/ Restart

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold, of each read's answer (phase "idle") *)

TypeOK ==
    /\ proc \in [Pids -> 0..MaxProcs] /\ file \in [Pids -> 0..MaxProcs]
    /\ boot \in Boots /\ at \in Boots \cup {None}
    /\ kept \subseteq (Pids \X Procs \X Boots)
    /\ phase \in {"idle", "files", "stats", "ps", "again"}
    /\ verdict \in [Pids -> {"none", "live", "replaced", "gone", "unknown"}]
    /\ form \in [Pids -> Boots \cup {None}]

\* A pair answered live ran during the read: a reused pid is never taken for it.
LiveRan == phase = "idle" => \A p \in Live : <<p, took[p]>> \in ran

\* A live row's form is the one `ps` gave at some moment of the read.
FormTrue == phase = "idle" => \A p \in Live : form[p] \in boots

\* One read never holds the forms of two clocks.
OneClock == phase = "idle" => \A p, q \in Live : form[p] = form[q]

\* A form is kept only under the boot time it was made with.
KeptTrue == \A k \in kept : k[3] = at

\* What is kept is of the last read's files alone.
KeptBounded == phase = "idle" => \A k \in kept : <<k[1], k[2]>> \in Pairs

=============================================================================
