---------------------------- MODULE AccountLimit ----------------------------
(***************************************************************************)
(* An account's usage limit as Usage holds it (F-498): which limit records *)
(* it takes as the account's, and when it drops one it holds.              *)
(*                                                                         *)
(* An agent that hits its account's limit writes a record into its         *)
(* transcript, naming the window and its reset. Usage reads every          *)
(* transcript under an account as that account's. A move (the Mover) and   *)
(* a resume on another account (Mains) copy the transcript, its records    *)
(* included, under the other account. Copies made before this unit, or by  *)
(* hand, carry no marker. Usage keeps the lines it has read in memory      *)
(* only, so after a restart it reads each transcript's last limit line     *)
(* again, however old.                                                     *)
(*                                                                         *)
(* The design closes every path by which a record that is not the          *)
(* account's holds it limited:                                             *)
(*   (a) A copy marks what it copied (Transcripts.Copy writes the copy's   *)
(*       time beside the transcript). A limit line written before that     *)
(*       time is not the account's and is never taken (Marked).            *)
(*   (b) The account's own reading of the limit's window, under its limit, *)
(*       decides against a record that names another window's reset, or   *)
(*       that is older than the reading (Drops). Such a record is not      *)
(*       taken, and one held is dropped when such a reading comes.         *)
(* A limit the account reached is never dropped: a reading after it shows *)
(* the window full, and a reading before it is older (OwnLimitHeld).       *)
(*                                                                         *)
(* Readings are taken as true at their time. A window's reset is the pair  *)
(* (account, window); resets are not ordered here, so a record of another  *)
(* window never replaces the account's own current one. In the code a     *)
(* later reset replaces an earlier one, which keeps the account limited at *)
(* least as long.                                                          *)
(*                                                                         *)
(* One Break per path: MoveCopyTaken and ResumeCopyTaken (a copy's lines   *)
(* taken, the design before), TakeLate (a line older than a reading under  *)
(* the limit taken, as after a restart or from an unmarked copy),          *)
(* KeepAgainstReading (a held record never checked against the reading),   *)
(* and DropOlderReading (a reading older than the record decides, which    *)
(* would drop a limit the account reached).                                *)
(*                                                                         *)
(* Models CodingAgentFramework.Usage (take_lines/3, take_limit/4,          *)
(* drop_foreign/2, row/3) and CodingAgentFramework.Transcripts.Copy (the   *)
(* copy's marker, copied_at/1).                                            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Accounts,   \* the accounts
    MaxWin,     \* windows each account renews into, past the first
    MaxT,       \* the last tick
    MaxCopies,  \* copies made in a behavior
    MaxRestarts,
    Break

Breaks == {"none", "MoveCopyTaken", "ResumeCopyTaken", "TakeLate", "KeepAgainstReading",
           "DropOlderReading"}

ASSUME Break \in Breaks

Hows == {"move", "resume", "outside"}
Copies == {"none"} \cup Hows

\* A limit record: the account and window it was reached on (its reset), its time, and how it
\* came to this account's transcripts ("none": written here).
Lines == [from : Accounts, win : 0..MaxWin, at : 0..MaxT, copy : Copies]
NoLimit == [from |-> "-", win |-> 0, at |-> 0, copy |-> "none"]
\* The account's own reading: its window, whether full, its time.
Readings == [win : 0..MaxWin, full : BOOLEAN, at : 0..MaxT, ok : BOOLEAN]
NoReading == [win |-> 0, full |-> FALSE, at |-> 0, ok |-> FALSE]

VARIABLES
    t,          \* the clock
    win,        \* each account's current window
    full,       \* each account's current window really at its limit
    lines,      \* the limit records in each account's transcripts
    seen,       \* the records Usage has read, per account (in memory)
    held,       \* each account's limit, as Usage holds it
    rd,         \* each account's reading, as Usage holds it
    copies,
    restarts

vars == <<t, win, full, lines, seen, held, rd, copies, restarts>>

Has(h) == h.from # "-"
\* Its reset is ahead.
Current(h) == Has(h) /\ h.win = win[h.from]

\* Reading r is the account's current window, under its limit.
Under(x, r) == r.ok /\ r.win = win[x] /\ ~r.full

\* The reading decides against record h: it names another window's reset, or it is newer.
Drops(x, h, r) ==
    /\ Has(h) /\ Under(x, r)
    /\ \/ ~(h.from = x /\ h.win = r.win)
       \/ r.at > h.at
       \/ Break = "DropOlderReading"

\* A line a caf copy wrote: before the copy's marker.
Marked(l) ==
    \/ l.copy = "move" /\ Break # "MoveCopyTaken"
    \/ l.copy = "resume" /\ Break # "ResumeCopyTaken"

Takes(x, l) ==
    /\ ~Marked(l)
    /\ Current(l)
    /\ Break = "TakeLate" \/ ~Drops(x, l, rd[x])
    /\ ~Current(held[x]) \/ l.from = x \/ held[x].from # x

Init ==
    /\ t = 0
    /\ win = [x \in Accounts |-> 0]
    /\ full = [x \in Accounts |-> FALSE]
    /\ lines = [x \in Accounts |-> {}]
    /\ seen = [x \in Accounts |-> {}]
    /\ held = [x \in Accounts |-> NoLimit]
    /\ rd = [x \in Accounts |-> NoReading]
    /\ copies = 0
    /\ restarts = 0

Tick ==
    /\ t < MaxT
    /\ t' = t + 1
    /\ UNCHANGED <<win, full, lines, seen, held, rd, copies, restarts>>

\* An agent on x hits its window's limit and writes the record into its transcript.
Hit(x) ==
    /\ ~full[x]
    /\ full' = [full EXCEPT ![x] = TRUE]
    /\ lines' = [lines EXCEPT ![x] = @ \cup {[from |-> x, win |-> win[x], at |-> t, copy |-> "none"]}]
    /\ UNCHANGED <<t, win, seen, held, rd, copies, restarts>>

\* x's window resets: the whole room again.
Renew(x) ==
    /\ win[x] < MaxWin
    /\ win' = [win EXCEPT ![x] = @ + 1]
    /\ full' = [full EXCEPT ![x] = FALSE]
    /\ UNCHANGED <<t, lines, seen, held, rd, copies, restarts>>

\* A transcript copied from x to y: by a move, by a resume on y, or with no marker.
Copy(x, y, how) ==
    /\ x # y /\ copies < MaxCopies /\ lines[x] # {}
    /\ lines' = [lines EXCEPT ![y] = @ \cup {[l EXCEPT !.copy = how] : l \in lines[x]}]
    /\ copies' = copies + 1
    /\ UNCHANGED <<t, win, full, seen, held, rd, restarts>>

\* The account's status line (or a headless session's stream) gives a newer reading; a held
\* record it decides against is dropped.
Read(x) ==
    /\ ~rd[x].ok \/ rd[x].at < t
    /\ LET r == [win |-> win[x], full |-> full[x], at |-> t, ok |-> TRUE]
       IN /\ rd' = [rd EXCEPT ![x] = r]
          /\ held' = IF Break # "KeepAgainstReading" /\ Drops(x, held[x], r)
                     THEN [held EXCEPT ![x] = NoLimit] ELSE held
    /\ UNCHANGED <<t, win, full, lines, seen, copies, restarts>>

\* Usage reads a limit line under x once, and takes it or not.
TakeLine(x, l) ==
    /\ l \in lines[x] \ seen[x]
    /\ seen' = [seen EXCEPT ![x] = @ \cup {l}]
    /\ held' = IF Takes(x, l) THEN [held EXCEPT ![x] = l] ELSE held
    /\ UNCHANGED <<t, win, full, lines, rd, copies, restarts>>

\* A held limit past its reset reads as none.
Expire(x) ==
    /\ Has(held[x]) /\ ~Current(held[x])
    /\ held' = [held EXCEPT ![x] = NoLimit]
    /\ UNCHANGED <<t, win, full, lines, seen, rd, copies, restarts>>

\* Usage restarts: the lines it read are forgotten; its table (held, rd) stays.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ seen' = [x \in Accounts |-> {}]
    /\ UNCHANGED <<t, win, full, lines, held, rd, copies>>

Next ==
    \/ Tick \/ Restart
    \/ \E x \in Accounts : Hit(x) \/ Renew(x) \/ Read(x) \/ Expire(x)
    \/ \E x, y \in Accounts, how \in Hows : Copy(x, y, how)
    \/ \E x \in Accounts, l \in Lines : TakeLine(x, l)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ t \in 0..MaxT
    /\ win \in [Accounts -> 0..MaxWin]
    /\ full \in [Accounts -> BOOLEAN]
    /\ \A x \in Accounts : lines[x] \subseteq Lines /\ seen[x] \subseteq Lines
    /\ held \in [Accounts -> Lines \cup {NoLimit}]
    /\ rd \in [Accounts -> Readings]

\* (a) A record a move or a resume copied is never the account's limit.
NoCopyHeld == \A x \in Accounts : held[x].copy \notin {"move", "resume"}

\* (b) No held limit stands against the account's own reading of its window under the limit.
NoHeldUnderReading == \A x \in Accounts : ~Drops(x, held[x], rd[x])

\* A limit the account reached, once read, holds it limited until its window resets.
OwnLimitHeld ==
    \A x \in Accounts :
        (full[x] /\ \E l \in seen[x] : l.from = x /\ l.win = win[x] /\ l.copy = "none")
            => Current(held[x])
=============================================================================
