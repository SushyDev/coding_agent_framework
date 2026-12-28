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
(* 4. A token keeps which start its agent's row named when it was given.   *)
(*    The tidying of an end removes the token and its files only while the *)
(*    row is over and names another start: the token's own run is then the *)
(*    one that is over, or an earlier one. With the same start named, the  *)
(*    token is that of a start under way, or of one that never wrote its   *)
(*    row. That one stays, is refused, and goes with a later one. Starts   *)
(*    are compared for being the same, so no clock's order counts.         *)
(* 5. The listener reads the row and removes with no token given between.  *)
(*    The row itself may be written between.                               *)
(* 6. A node may make one start twice, and gives it the same token again.  *)
(*    The token then keeps the start that the row names at the second try. *)
(* 7. On a node no row is ever written ended, so there a stopped row is    *)
(*    over. It is live again only by a start, which makes its token first. *)
(*                                                                         *)
(* Modules: MCP (issue, who, tidy), MCP.Table, Sessions.Agents (live,      *)
(* last_run), Ends.                                                        *)
(*                                                                         *)
(* Left out: what a call does, and a call that began before the end, which *)
(* goes on. A start that a restart cut is a start that failed. Every start *)
(* is one here, whether a new one, a resume or a move's. The code names a  *)
(* row's start by its time in ms. Two starts of one name with the same ms  *)
(* would leave a token that is refused.                                    *)
(*                                                                         *)
(* Break: "none" is the design. Every other value changes one rule and has *)
(* a Break_ToolToken_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxRuns,         \* times a token of this name is given
    MaxWrong,        \* times the row is settled while the process lives
    OnNode,
    Break

Breaks == {
    "none",
    "NoRowRead",     \* the listener looks at the token alone, as before F-988
    "RowFirst",      \* a start writes the row live before it makes the token
    "ProcessFirst",  \* a start runs the process before the row is live
    "BusyIsEnded",   \* a row that cannot be read is refused by name
    "TidyByName",    \* the tidying removes whatever token the name has
    "TidyByEnd",     \* it removes what was made before the end
    "KeepsStart",    \* a token that is given again keeps the start of its first time
    "ReadsBefore"    \* the row is read before the listener's step, so a token may be given between
}

ASSUME Break \in Breaks /\ {MaxRuns, MaxWrong} \subseteq Nat /\ OnNode \in BOOLEAN

VARIABLES
    row,      \* "none", "live", "stopped" or "ended"
    begun,    \* the start that the row names, 0 for none
    before,   \* the last token made before the row's last end
    pc,       \* the start: "idle", "file", "made", "rowed" or "up"
    now,      \* the number of times a token was given
    tok,      \* the token kept, named by the time it was made; 0 for none
    past,     \* the start that the row named when it was last given
    file,     \* the token in the config file, 0 for none
    mine,     \* the token of the last start
    proc,     \* the token of the process that lives, 0 for none
    run,      \* the token of the run that the row was last written live for
    owed,     \* an end whose tidying is owed
    seen,     \* the start that a tidying read in a row that is over, 0 for no tidying under way
    \* Ghosts and bounds.
    named,    \* a live run's call was refused by name
    wrong

vars == <<row, begun, before, pc, now, tok, past, file, mine, proc, run, owed, seen, named,
          wrong>>

Init ==
    /\ row = "none" /\ begun = 0 /\ before = 0 /\ pc = "idle" /\ now = 0 /\ tok = 0
    /\ past = 0 /\ file = 0 /\ mine = 0 /\ proc = 0 /\ run = 0
    /\ owed = FALSE /\ seen = 0 /\ named = FALSE /\ wrong = 0

\* The status of a row that is over.
Over == IF OnNode THEN "stopped" ELSE "ended"

-----------------------------------------------------------------------------
\* A start. The files come first, so a token is kept only once its agent can read it.

First == IF Break = "RowFirst" THEN "rowed" ELSE "idle"

\* The listener is in no other step.
Free == seen = 0 \/ Break = "ReadsBefore"

WriteFile ==
    /\ Free /\ pc = First /\ now < MaxRuns
    /\ Break = "RowFirst" \/ (row # "live" /\ proc = 0)
    /\ now' = now + 1 /\ file' = now + 1 /\ mine' = now + 1 /\ pc' = "file"
    /\ UNCHANGED <<row, begun, before, tok, past, proc, run, owed, seen, named, wrong>>

KeepToken ==
    /\ Free /\ pc = "file" /\ tok' = file /\ past' = begun /\ pc' = "made"
    /\ UNCHANGED <<row, begun, before, now, file, mine, proc, run, owed, seen, named, wrong>>

\* The same start again, also while its first try runs: that one is not started twice.
GiveAgain ==
    /\ Free /\ Break # "RowFirst" /\ now < MaxRuns /\ tok # 0 /\ tok = mine /\ file = tok
    /\ \/ pc = "idle" /\ row # "live" /\ proc = 0 /\ pc' = "made"
       \/ pc = "up" /\ UNCHANGED pc
    /\ now' = now + 1 /\ past' = IF Break = "KeepsStart" THEN past ELSE begun
    /\ UNCHANGED <<row, begun, before, tok, file, mine, proc, run, owed, seen, named, wrong>>

WriteRow ==
    /\ \/ pc = "made" /\ Break \notin {"RowFirst", "ProcessFirst"}
       \/ pc = "idle" /\ Break = "RowFirst" /\ row # "live" /\ proc = 0 /\ now < MaxRuns
       \/ pc = "up" /\ Break = "ProcessFirst" /\ row # "live"
    /\ row' = "live" /\ begun' = begun + 1
    /\ run' = (IF Break = "RowFirst" THEN now + 1 ELSE mine)
    /\ pc' = IF pc = "up" THEN "up" ELSE "rowed"
    /\ UNCHANGED <<before, now, tok, past, file, mine, proc, owed, seen, named, wrong>>

Spawn ==
    /\ pc = IF Break \in {"RowFirst", "ProcessFirst"} THEN "made" ELSE "rowed"
    /\ proc' = mine /\ pc' = "up"
    /\ UNCHANGED <<row, begun, before, now, tok, past, file, mine, run, owed, seen, named,
                   wrong>>

\* A start that fails before its process: a row that was written live is settled.
Fail ==
    /\ pc \in {"file", "made", "rowed"} /\ pc' = "idle"
    /\ row' = IF row = "live" THEN "stopped" ELSE row
    /\ owed' = (owed \/ (OnNode /\ row = "live"))
    /\ UNCHANGED <<begun, before, now, tok, past, file, mine, proc, run, seen, named, wrong>>

-----------------------------------------------------------------------------
\* The run's end. The row leaves "live" only once no process lives, but for a wrong settle.

Die ==
    /\ pc = "up" /\ proc # 0 /\ row = "live" /\ proc' = 0
    /\ UNCHANGED <<row, begun, before, pc, now, tok, past, file, mine, run, owed, seen, named,
                   wrong>>

Settle ==
    /\ pc = "up" /\ row = "live" /\ row' = "stopped" /\ pc' = "idle"
    /\ \/ proc = 0 /\ UNCHANGED wrong
       \/ proc # 0 /\ wrong < MaxWrong /\ wrong' = wrong + 1
    /\ owed' = (owed \/ OnNode)
    /\ UNCHANGED <<begun, before, now, tok, past, file, mine, proc, run, seen, named>>

\* A process that caf holds for ended goes some time.
WrongDies ==
    /\ pc = "idle" /\ proc # 0 /\ proc' = 0
    /\ UNCHANGED <<row, begun, before, pc, now, tok, past, file, mine, run, owed, seen, named,
                   wrong>>

\* An end is written also while a start of the name makes its token.
End ==
    /\ ~OnNode /\ row = "stopped" /\ pc \in {"idle", "file", "made"} /\ row' = "ended"
    /\ before' = now /\ owed' = TRUE
    /\ UNCHANGED <<begun, pc, now, tok, past, file, mine, proc, run, seen, named, wrong>>

\* The tidying comes at any time after the end, also in the middle of the next start, but not
\* between the files and the token of one: the listener does those in one step. A restart owes
\* it again.
Look ==
    /\ owed /\ seen = 0 /\ pc # "file" /\ owed' = FALSE
    /\ seen' = IF row = Over \/ Break \in {"TidyByName", "TidyByEnd"} THEN begun ELSE 0
    /\ UNCHANGED <<row, begun, before, pc, now, tok, past, file, mine, proc, run, named, wrong>>

\* The files go with the token, and files with no token are of a start that failed.
Goes ==
    CASE Break = "TidyByName" -> TRUE
      [] Break = "TidyByEnd" -> tok <= before
      [] OTHER -> tok = 0 \/ past # seen

Remove ==
    /\ seen # 0 /\ pc # "file" /\ seen' = 0
    /\ tok' = (IF Goes THEN 0 ELSE tok)
    /\ file' = (IF Goes THEN 0 ELSE file)
    /\ UNCHANGED <<row, begun, before, pc, now, past, mine, proc, run, owed, named, wrong>>

-----------------------------------------------------------------------------
\* The calls.

Takes(n) == tok = n /\ (row = "live" \/ Break = "NoRowRead")

\* The live process calls while the store is busy.
BusyCall ==
    /\ proc # 0 /\ row = "live" /\ Break = "BusyIsEnded" /\ named' = TRUE
    /\ UNCHANGED <<row, begun, before, pc, now, tok, past, file, mine, proc, run, owed, seen,
                   wrong>>

Next ==
    \/ WriteFile \/ KeepToken \/ GiveAgain \/ WriteRow \/ Spawn \/ Fail
    \/ Die \/ Settle \/ WrongDies \/ End \/ Look \/ Remove \/ BusyCall

\* The listener's own step is done or cut, so it does not stay between the files and the token.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Look) /\ WF_vars(Remove) /\ WF_vars(KeepToken)

-----------------------------------------------------------------------------
TypeOK ==
    /\ row \in {"none", "live", "stopped", "ended"}
    /\ pc \in {"idle", "file", "made", "rowed", "up"}
    /\ {begun, before, now, tok, past, file, mine, proc, run, seen} \subseteq 0..MaxRuns
    /\ owed \in BOOLEAN /\ named \in BOOLEAN /\ wrong \in 0..MaxWrong

\* A script that outlives its run keeps that run's token. It is never taken again.
OldNeverTaken == \A n \in 1..now : Takes(n) => row = "live" /\ n = run

\* A process that lives can call, from its first moment until its row is settled.
LiveIsTaken ==
    /\ proc # 0 /\ pc = "up" => Takes(proc)
    /\ ~named

\* Its config file is the one with its token.
LiveHasFile == proc # 0 /\ pc = "up" => file = proc

\* A tidying leaves nothing of the run that ended, or of one before it. What stays was given
\* after the row's last start.
Tidied ==
    row = Over /\ ~owed /\ seen = 0 =>
        /\ tok = 0 \/ past = begun
        /\ file = 0 \/ file > run \/ (file = tok /\ past = begun)

AlwaysTidied == (owed \/ seen # 0) ~> (~owed /\ seen = 0)
=============================================================================
