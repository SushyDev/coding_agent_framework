----------------------------- MODULE ToolToken -----------------------------
(***************************************************************************)
(* One agent's name, its tool token, and the starts and ends of its runs   *)
(* (F-988). The rules:                                                     *)
(*                                                                         *)
(* 1. A start makes the token first, then writes the agent's row live,     *)
(*    then starts the process.                                             *)
(* 2. The listener takes a token only when it is the one kept and the row  *)
(*    is live. So the row is the refusal, from the moment it is written.   *)
(* 3. A row that cannot be read refuses nothing by name: the call is       *)
(*    answered "unknown", and nothing acts.                                *)
(* 4. The tidying of an end removes the token and its file only while the  *)
(*    row reads ended, and only when the row's last start came after they  *)
(*    were made. Any other token is that of a start under way. An end can  *)
(*    be written late, after the next start made its token, so "made       *)
(*    before the end" is not enough. The token of a start that never wrote *)
(*    its row stays, is refused, and goes with the next one.               *)
(*                                                                         *)
(* Modules: MCP (issue, who, the row of a call, the tidying), MCP.Table,   *)
(* Sessions.Agents (free?), Ends.                                          *)
(*                                                                         *)
(* Left out: what a call does, and a call that began before the end, which *)
(* goes on. A start that a restart cut is a start that failed. Every start *)
(* is one here, whether a new one, a resume or a move's.                   *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_ToolToken_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxRuns,         \* starts of this name
    MaxWrong,        \* times the row is settled while the process lives
    Break

Breaks == {
    "none",
    "NoRowRead",     \* the listener looks at the token alone, as before F-988
    "RowFirst",      \* a start writes the row live before it makes the token
    "ProcessFirst",  \* a start runs the process before the row is live
    "BusyIsEnded",   \* a row that cannot be read is refused by name
    "TidyByName",    \* the tidying removes whatever token the name has
    "TidyByEnd"      \* it removes what was made before the end
}

ASSUME Break \in Breaks /\ {MaxRuns, MaxWrong} \subseteq Nat

VARIABLES
    row,      \* "none", "live", "stopped" or "ended"
    before,   \* the number of the last token made before the row's last end
    pc,       \* the start: "idle", "file", "made", "rowed" or "up"
    made,     \* the number of the last token made; 0 is none
    tok,      \* the number of the token kept, 0 for none
    file,     \* that of the token in the config file, 0 for none
    proc,     \* the token of the process that lives, 0 for none
    run,      \* the token of the run that the row was last written live for
    owed,     \* an end whose tidying is owed
    \* Ghosts and bounds.
    named,    \* a live run's call was refused by name
    wrong

vars == <<row, before, pc, made, tok, file, proc, run, owed, named, wrong>>

Init ==
    /\ row = "none" /\ before = 0 /\ pc = "idle" /\ made = 0 /\ tok = 0 /\ file = 0
    /\ proc = 0 /\ run = 0 /\ owed = FALSE /\ named = FALSE /\ wrong = 0

-----------------------------------------------------------------------------
\* A start. The file comes first, so a token is kept only once its agent can read it.

First == IF Break = "RowFirst" THEN "rowed" ELSE "idle"

WriteFile ==
    /\ pc = First /\ made < MaxRuns /\ (Break = "RowFirst" \/ (row # "live" /\ proc = 0))
    /\ made' = made + 1 /\ file' = made + 1 /\ pc' = "file"
    /\ UNCHANGED <<row, before, tok, proc, run, owed, named, wrong>>

KeepToken ==
    /\ pc = "file" /\ tok' = file /\ pc' = "made"
    /\ UNCHANGED <<row, before, made, file, proc, run, owed, named, wrong>>

WriteRow ==
    /\ \/ pc = "made" /\ Break \notin {"RowFirst", "ProcessFirst"}
       \/ pc = "idle" /\ Break = "RowFirst" /\ row # "live" /\ proc = 0 /\ made < MaxRuns
       \/ pc = "up" /\ Break = "ProcessFirst" /\ row # "live"
    /\ row' = "live" /\ run' = (IF Break = "RowFirst" THEN made + 1 ELSE made)
    /\ pc' = IF pc = "up" THEN "up" ELSE "rowed"
    /\ UNCHANGED <<before, made, tok, file, proc, owed, named, wrong>>

Spawn ==
    /\ pc = IF Break \in {"RowFirst", "ProcessFirst"} THEN "made" ELSE "rowed"
    /\ proc' = made /\ pc' = "up"
    /\ UNCHANGED <<row, before, made, tok, file, run, owed, named, wrong>>

\* A start that fails before its process: a row that was written live is settled.
Fail ==
    /\ pc \in {"file", "made", "rowed"} /\ pc' = "idle"
    /\ row' = IF row = "live" THEN "stopped" ELSE row
    /\ UNCHANGED <<before, made, tok, file, proc, run, owed, named, wrong>>

-----------------------------------------------------------------------------
\* The run's end. The row leaves "live" only once no process lives, but for a wrong settle.

Die ==
    /\ pc = "up" /\ proc # 0 /\ row = "live" /\ proc' = 0
    /\ UNCHANGED <<row, before, pc, made, tok, file, run, owed, named, wrong>>

Settle ==
    /\ pc = "up" /\ row = "live" /\ row' = "stopped" /\ pc' = "idle"
    /\ \/ proc = 0 /\ UNCHANGED wrong
       \/ proc # 0 /\ wrong < MaxWrong /\ wrong' = wrong + 1
    /\ UNCHANGED <<before, made, tok, file, proc, run, owed, named>>

\* A process that caf holds for ended goes some time.
WrongDies ==
    /\ pc = "idle" /\ proc # 0 /\ proc' = 0
    /\ UNCHANGED <<row, before, pc, made, tok, file, run, owed, named, wrong>>

\* An end is written also while a start of the name makes its token.
End ==
    /\ row = "stopped" /\ pc \in {"idle", "file", "made"} /\ row' = "ended"
    /\ before' = made /\ owed' = TRUE
    /\ UNCHANGED <<pc, made, tok, file, proc, run, named, wrong>>

\* It reads the row once and removes in one step of the listener. A restart owes it again, and it
\* may come at any time after the end, also in the middle of the next start.
Goes(t) ==
    \/ Break = "TidyByName"
    \/ Break = "TidyByEnd" /\ t <= before
    \/ row = "ended" /\ t <= run

Tidy ==
    /\ owed /\ owed' = FALSE
    /\ tok' = IF Goes(tok) THEN 0 ELSE tok
    /\ file' = IF Goes(file) THEN 0 ELSE file
    /\ UNCHANGED <<row, before, pc, made, proc, run, named, wrong>>

-----------------------------------------------------------------------------
\* The calls.

Takes(n) == tok = n /\ (row = "live" \/ Break = "NoRowRead")

\* The live process calls while the store is busy.
BusyCall ==
    /\ proc # 0 /\ row = "live" /\ Break = "BusyIsEnded" /\ named' = TRUE
    /\ UNCHANGED <<row, before, pc, made, tok, file, proc, run, owed, wrong>>

Next ==
    \/ WriteFile \/ KeepToken \/ WriteRow \/ Spawn \/ Fail
    \/ Die \/ Settle \/ WrongDies \/ End \/ Tidy \/ BusyCall

Spec == Init /\ [][Next]_vars /\ WF_vars(Tidy)

-----------------------------------------------------------------------------
TypeOK ==
    /\ row \in {"none", "live", "stopped", "ended"} /\ before \in 0..MaxRuns
    /\ pc \in {"idle", "file", "made", "rowed", "up"} /\ made \in 0..MaxRuns
    /\ tok \in 0..MaxRuns /\ file \in 0..MaxRuns
    /\ proc \in 0..MaxRuns /\ run \in 0..MaxRuns /\ owed \in BOOLEAN /\ named \in BOOLEAN
    /\ wrong \in 0..MaxWrong

\* A script that outlives its run keeps that run's token. It is never taken again.
OldNeverTaken == \A n \in 1..made : Takes(n) => row = "live" /\ n = run

\* A process that lives can call, from its first moment until its row is settled.
LiveIsTaken ==
    /\ proc # 0 /\ pc = "up" => Takes(proc)
    /\ ~named

\* Its config file is the one with its token.
LiveHasFile == proc # 0 /\ pc = "up" => file = proc

\* An end's tidying leaves nothing of the run that ended, or of one before it.
Tidied == row = "ended" /\ ~owed => \A t \in {tok, file} : t = 0 \/ t > run

AlwaysTidied == owed ~> ~owed
=============================================================================
