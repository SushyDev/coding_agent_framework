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
(* The healer marks each running delegate on an account with the limit    *)
(* Usage holds (F-416b), and the delegate's mailbox holds while the mark   *)
(* stands. The mark follows the account's record (F-498c, Unmark): it      *)
(* clears at its reset, and once Usage no longer holds that limit. It      *)
(* needs no reading of the delegate's own session, which an idle one never *)
(* draws (MarkFollowsRecord), and a mark the record holds stays            *)
(* (MarkKeptWhileHeld).                                                    *)
(*                                                                         *)
(* A window is the whole account's (five-hour, weekly) or one model's      *)
(* (F-564: `seven_day_opus`, `seven_day_sonnet`), its scope. Usage holds  *)
(* one limit per scope, and a delegate row runs on one model. A row is    *)
(* marked only by an account's window or by its own model's (MarkOwnModel), *)
(* so an account with only one model's limit still has room for the       *)
(* others. The status line reads only the account's windows, so only a     *)
(* limit of the account's scope is checked against a reading. ModelMarksAll *)
(* (a model's window marks every row, the design before) fails.            *)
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
(* DropOlderReading (a reading older than the record decides, which would  *)
(* drop a limit the account reached), and KeepMark (a row's mark clears    *)
(* only at its reset, the design before F-498c), and ModelMarksAll.       *)
(*                                                                         *)
(* Models CodingAgentFramework.Usage (take_lines/3, take_limit/4,          *)
(* drop_foreign/2, row/3), CodingAgentFramework.Transcripts.Copy (the      *)
(* copy's marker, copied_at/1) and CodingAgentFramework.Limits (mark/2,    *)
(* step_limited/5 and dropped?/3, for an account's mark), and the scope   *)
(* of a window: Usage.Limit.model/1 and Usage.Room.room/3's `model:`.      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Accounts,   \* the accounts
    MaxWin,     \* windows each account renews into, past the first
    MaxT,       \* the last tick
    MaxCopies,  \* copies made in a behavior
    MaxRestarts,
    Models,     \* the models delegate rows run on
    ModelWins,  \* the models with a window of their own (F-564)
    Break

Breaks == {"none", "MoveCopyTaken", "ResumeCopyTaken", "TakeLate", "KeepAgainstReading",
           "DropOlderReading", "KeepMark", "ModelMarksAll"}

ASSUME Break \in Breaks /\ ModelWins \subseteq Models

\* A window's scope: the whole account's, or one model's.
Scopes == {"account"} \cup ModelWins

\* A window of scope s limits a row on model g.
Applies(s, g) == s = "account" \/ s = g

\* ... as the healer reads it: under ModelMarksAll a model's window limits every row.
Marks(s, g) == Applies(s, g) \/ Break = "ModelMarksAll"

Hows == {"move", "resume", "outside"}
Copies == {"none"} \cup Hows

\* A limit record: the account, scope and window it was reached on (its reset), its time, and
\* how it came to this account's transcripts ("none": written here).
Lines == [from : Accounts, scope : Scopes, win : 0..MaxWin, at : 0..MaxT, copy : Copies]
NoLimit == [from |-> "-", scope |-> "account", win |-> 0, at |-> 0, copy |-> "none"]
\* The account's own reading: its window, whether full, its time.
Readings == [win : 0..MaxWin, full : BOOLEAN, at : 0..MaxT, ok : BOOLEAN]
NoReading == [win |-> 0, full |-> FALSE, at |-> 0, ok |-> FALSE]

VARIABLES
    t,          \* the clock
    win,        \* each account's current window, per scope
    full,       \* each account's current window really at its limit, per scope
    lines,      \* the limit records in each account's transcripts
    seen,       \* the records Usage has read, per account (in memory)
    held,       \* each account's limit per scope, as Usage holds it
    rd,         \* each account's reading of its own ("account") window, as Usage holds it
    copies,
    restarts,
    mark        \* the limit the healer marked a delegate row on each account and model with
                \* (F-416b)

vars == <<t, win, full, lines, seen, held, rd, copies, restarts, mark>>

Has(h) == h.from # "-"
\* Its reset is ahead.
Current(h) == Has(h) /\ h.win = win[h.from][h.scope]

\* Reading r is the account's current window, under its limit.
Under(x, r) == r.ok /\ r.win = win[x]["account"] /\ ~r.full

\* The reading decides against record h of the account's scope: it names another window's reset,
\* or it is newer.
Drops(x, h, r) ==
    /\ Has(h) /\ h.scope = "account" /\ Under(x, r)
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
    /\ LET h == held[x][l.scope] IN ~Current(h) \/ l.from = x \/ h.from # x

Init ==
    /\ t = 0
    /\ win = [x \in Accounts |-> [s \in Scopes |-> 0]]
    /\ full = [x \in Accounts |-> [s \in Scopes |-> FALSE]]
    /\ lines = [x \in Accounts |-> {}]
    /\ seen = [x \in Accounts |-> {}]
    /\ held = [x \in Accounts |-> [s \in Scopes |-> NoLimit]]
    /\ rd = [x \in Accounts |-> NoReading]
    /\ copies = 0
    /\ restarts = 0
    /\ mark = [x \in Accounts |-> [g \in Models |-> NoLimit]]

Tick ==
    /\ t < MaxT
    /\ t' = t + 1
    /\ UNCHANGED <<win, full, lines, seen, held, rd, copies, restarts, mark>>

\* An agent on x hits its window's limit of scope s and writes the record into its transcript.
Hit(x, s) ==
    /\ ~full[x][s]
    /\ full' = [full EXCEPT ![x][s] = TRUE]
    /\ lines' = [lines EXCEPT ![x] = @ \cup
                   {[from |-> x, scope |-> s, win |-> win[x][s], at |-> t, copy |-> "none"]}]
    /\ UNCHANGED <<t, win, seen, held, rd, copies, restarts, mark>>

\* x's window of scope s resets: the whole room again.
Renew(x, s) ==
    /\ win[x][s] < MaxWin
    /\ win' = [win EXCEPT ![x][s] = @ + 1]
    /\ full' = [full EXCEPT ![x][s] = FALSE]
    /\ UNCHANGED <<t, lines, seen, held, rd, copies, restarts, mark>>

\* A transcript copied from x to y: by a move, by a resume on y, or with no marker.
Copy(x, y, how) ==
    /\ x # y /\ copies < MaxCopies /\ lines[x] # {}
    /\ lines' = [lines EXCEPT ![y] = @ \cup {[l EXCEPT !.copy = how] : l \in lines[x]}]
    /\ copies' = copies + 1
    /\ UNCHANGED <<t, win, full, seen, held, rd, restarts, mark>>

\* The account's status line (or a headless session's stream) gives a newer reading; a held
\* record it decides against is dropped.
Read(x) ==
    /\ ~rd[x].ok \/ rd[x].at < t
    /\ LET r == [win |-> win[x]["account"], full |-> full[x]["account"], at |-> t, ok |-> TRUE]
       IN /\ rd' = [rd EXCEPT ![x] = r]
          /\ held' = IF Break # "KeepAgainstReading" /\ Drops(x, held[x]["account"], r)
                     THEN [held EXCEPT ![x]["account"] = NoLimit] ELSE held
    /\ UNCHANGED <<t, win, full, lines, seen, copies, restarts, mark>>

\* Usage reads a limit line under x once, and takes it or not.
TakeLine(x, l) ==
    /\ l \in lines[x] \ seen[x]
    /\ seen' = [seen EXCEPT ![x] = @ \cup {l}]
    /\ held' = IF Takes(x, l) THEN [held EXCEPT ![x][l.scope] = l] ELSE held
    /\ UNCHANGED <<t, win, full, lines, rd, copies, restarts, mark>>

\* A held limit past its reset reads as none.
Expire(x, s) ==
    /\ Has(held[x][s]) /\ ~Current(held[x][s])
    /\ held' = [held EXCEPT ![x][s] = NoLimit]
    /\ UNCHANGED <<t, win, full, lines, seen, rd, copies, restarts, mark>>

\* Usage restarts: the lines it read are forgotten; its table (held, rd) stays.
Restart ==
    /\ restarts < MaxRestarts
    /\ restarts' = restarts + 1
    /\ seen' = [x \in Accounts |-> {}]
    /\ UNCHANGED <<t, win, full, lines, held, rd, copies, mark>>

\* The healer marks a running delegate on x and model g that has no limit of its own with a
\* limit x holds whose scope applies to g (Limits' mark/2, F-416b). Its mailbox holds while the
\* mark stands.
MarkRow(x, g, s) ==
    /\ Marks(s, g) /\ Current(held[x][s]) /\ ~Has(mark[x][g])
    /\ mark' = [mark EXCEPT ![x][g] = held[x][s]]
    /\ UNCHANGED <<t, win, full, lines, seen, held, rd, copies, restarts>>

\* Usage still holds the limit row g on x is marked with.
Held(x, g) == mark[x][g] = held[x][mark[x][g].scope]

\* The mark follows the account's record (F-498c): it clears at its reset, and once Usage no
\* longer holds that limit (dropped, expired or replaced). The row's own session draws no reading
\* for this: an idle delegate draws none. Under KeepMark it clears only at its reset, the design
\* before.
Unmark(x, g) ==
    /\ Has(mark[x][g])
    /\ ~Current(mark[x][g]) \/ (Break # "KeepMark" /\ ~Held(x, g))
    /\ mark' = [mark EXCEPT ![x][g] = NoLimit]
    /\ UNCHANGED <<t, win, full, lines, seen, held, rd, copies, restarts>>

Next ==
    \/ Tick \/ Restart
    \/ \E x \in Accounts : Read(x)
    \/ \E x \in Accounts, s \in Scopes : Hit(x, s) \/ Renew(x, s) \/ Expire(x, s)
    \/ \E x \in Accounts, g \in Models : Unmark(x, g) \/ \E s \in Scopes : MarkRow(x, g, s)
    \/ \E x, y \in Accounts, how \in Hows : Copy(x, y, how)
    \/ \E x \in Accounts, l \in Lines : TakeLine(x, l)

\* The healer runs at each cue of Usage (its `usage` topic), so an enabled Unmark is taken.
Spec == Init /\ [][Next]_vars /\ \A x \in Accounts, g \in Models : WF_vars(Unmark(x, g))

TypeOK ==
    /\ t \in 0..MaxT
    /\ win \in [Accounts -> [Scopes -> 0..MaxWin]]
    /\ full \in [Accounts -> [Scopes -> BOOLEAN]]
    /\ \A x \in Accounts : lines[x] \subseteq Lines /\ seen[x] \subseteq Lines
    /\ held \in [Accounts -> [Scopes -> Lines \cup {NoLimit}]]
    /\ rd \in [Accounts -> Readings]
    /\ mark \in [Accounts -> [Models -> Lines \cup {NoLimit}]]

\* (F-498c) A row's mark that the account's record no longer holds clears, with no reading of
\* the row's own session: its mailbox never holds on a limit Usage has dropped.
MarkFollowsRecord ==
    \A x \in Accounts, g \in Models :
        (Has(mark[x][g]) /\ ~Held(x, g)) ~> (~Has(mark[x][g]) \/ Held(x, g))

\* A mark the account's record still holds, its reset ahead, stays.
MarkKeptWhileHeld ==
    [][\A x \in Accounts, g \in Models :
          (Current(mark[x][g]) /\ Held(x, g)) => mark'[x][g] = mark[x][g]]_vars

\* (F-564) A row is marked only by an account's window or by its own model's: one model's limit
\* leaves the account's room to every other model.
MarkOwnModel ==
    \A x \in Accounts, g \in Models : Has(mark[x][g]) => Applies(mark[x][g].scope, g)

\* (a) A record a move or a resume copied is never the account's limit.
NoCopyHeld == \A x \in Accounts, s \in Scopes : held[x][s].copy \notin {"move", "resume"}

\* (b) No held limit stands against the account's own reading of its window under the limit.
NoHeldUnderReading == \A x \in Accounts : ~Drops(x, held[x]["account"], rd[x])

\* A limit the account reached, once read, holds it limited until its window resets.
OwnLimitHeld ==
    \A x \in Accounts, s \in Scopes :
        (full[x][s] /\ \E l \in seen[x] :
            l.from = x /\ l.scope = s /\ l.win = win[x][s] /\ l.copy = "none")
            => Current(held[x][s])
=============================================================================
