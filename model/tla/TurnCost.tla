------------------------------ MODULE TurnCost ------------------------------
(***************************************************************************)
(* A turn's token cost, one row per API message of a session's transcript *)
(* (F-487). Claude Code writes an API message as several lines, one per   *)
(* content block, each with the message's usage so far, so a message's    *)
(* usage is its last line's. The reader folds whole lines from its stored *)
(* offset; a message's lines can be cut across two reads. The reader     *)
(* saves its fold (the offset) and the rows of the messages it read in one *)
(* transaction, writing each row by the message's id in place of any row  *)
(* with that id. It can crash between reads, losing what it held in       *)
(* memory, and starts again from the stored fold. A fold that has read    *)
(* nothing takes the file from a cut near its end, and the rows of that   *)
(* read are marked partial. The file can be rewritten (shrunk or          *)
(* replaced): the reader folds the new file from a new fold, and the rows *)
(* it wrote stay, since those turns were paid.                            *)
(*                                                                         *)
(* A session can move to the other account (F-892): its file is copied     *)
(* there and grows there, the file left behind stays as it was, and each   *)
(* account's file is read under a fold of its own. A turn is one row by    *)
(* the message's id, whichever account's file it is read from. The row     *)
(* keeps the account that first stored it. A later reading changes its     *)
(* usage only when it read further, and one under another account never    *)
(* changes its partial mark.                                               *)
(*                                                                         *)
(* Models CodingAgentFramework.Transcripts (its read and save) and         *)
(* CodingAgentFramework.TurnCosts (its write of `turn_costs`).             *)
(*                                                                         *)
(* Left abstract: a line cut inside itself (the fold reads whole lines    *)
(* only, and keeps a seam to find a rewrite; both are F-244's and         *)
(* `Fold`'s own tests'). Subagents' files, each read the same way under   *)
(* its own offset in the same fold and the same transaction. The causes,  *)
(* the tools and the attribution, which are values of a row, not of when  *)
(* it is written.                                                         *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_TurnCost_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Messages,  \* API messages per file, 1..Messages
    LinesPer,  \* lines per message, its usage 1..LinesPer, the last the whole
    Rewrites,  \* the most times the file is rewritten
    Moves,     \* the most times the session moves to the other account
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "RowsOutsideFold",  \* the rows are written in a step after the fold is saved
    "InsertNotUpsert",  \* a message's row is added again, not written in place
    "AccountInKey",     \* a row is found by its account too: a moved session's turn is stored again
    "LastReadWins"      \* a reading that read less of a message replaces its usage
}

ASSUME Break \in Breaks

Accounts == {1, 2}
Gens == 0..Rewrites
Msgs == Gens \X (1..Messages)
Lines == Messages * LinesPer

\* The k-th line of the file in its generation g.
Line(g, k) == [msg |-> <<g, (k - 1) \div LinesPer + 1>>, use |-> ((k - 1) % LinesPer) + 1]

\* The line a message ends on.
Last(m) == m[2] * LinesPer

NoRow == [n |-> 0, use |-> 0, partial |-> FALSE, by |-> {}, first |-> 0]

VARIABLES
    acct,     \* the account the session runs on
    moves,    \* the moves so far
    gen,      \* per account, its file's generation: a rewrite makes a new one
    written,  \* per account, the whole lines in its file's generation
    rewrites, \* the rewrites so far
    saved,    \* per account, the stored fold: [gen, off, cut], cut the line
              \* its first read began after
    mem,      \* the folds in the reader's memory, the same shape
    reading,  \* the account whose file the read under way read, 1 when none is
    pending,  \* the rows of the last read, not yet written: msg -> [use, partial]
    phase,    \* "idle", "read" (read, not saved), "saved" (Break RowsOutsideFold only)
    rows,     \* the table: msg -> [n (rows with that id), use, partial, by (the accounts they
              \* are under), first (the account that first stored it)]
    seen,     \* ghost: msg -> the highest usage of it a saved fold read, 0 for none
    pmark     \* ghost: the messages a partial read of the row's own account read and a save kept

vars == <<acct, moves, gen, written, rewrites, saved, mem, reading, pending, phase, rows,
          seen, pmark>>

Fresh == [gen |-> 0, off |-> 0, cut |-> 0]

-----------------------------------------------------------------------------

Init ==
    /\ acct = 1
    /\ moves = 0
    /\ gen = [a \in Accounts |-> 0]
    /\ written = [a \in Accounts |-> 0]
    /\ rewrites = 0
    /\ saved = [a \in Accounts |-> Fresh]
    /\ mem = [a \in Accounts |-> Fresh]
    /\ reading = 1
    /\ pending = <<>>
    /\ phase = "idle"
    /\ rows = [m \in Msgs |-> NoRow]
    /\ seen = [m \in Msgs |-> 0]
    /\ pmark = {}

\* Claude Code writes the next line.
Append ==
    /\ written[acct] < Lines
    /\ written' = [written EXCEPT ![acct] = @ + 1]
    /\ UNCHANGED <<acct, moves, gen, rewrites, saved, mem, reading, pending, phase, rows, seen,
                   pmark>>

\* The file is shrunk or replaced: a new generation, read from its start.
Rewrite ==
    /\ rewrites < Rewrites
    /\ rewrites' = rewrites + 1
    /\ gen' = [gen EXCEPT ![acct] = rewrites + 1]
    /\ written' = [written EXCEPT ![acct] = 0]
    /\ UNCHANGED <<acct, moves, saved, mem, reading, pending, phase, rows, seen, pmark>>

\* The session moves: its file is copied to the other account, over any older copy there, and
\* grows there from now on.
Move ==
    /\ moves < Moves
    /\ moves' = moves + 1
    /\ acct' = 3 - acct
    /\ gen' = [gen EXCEPT ![3 - acct] = gen[acct]]
    /\ written' = [written EXCEPT ![3 - acct] = written[acct]]
    /\ UNCHANGED <<rewrites, saved, mem, reading, pending, phase, rows, seen, pmark>>

\* The rows a read of lines from+1..to of generation g gives: per message with
\* a line read, its last such line's usage.
ReadRows(g, from, to, p) ==
    LET ks == (from + 1)..to
        ms == {Line(g, k).msg : k \in ks}
    IN [m \in ms |->
          [use |-> Line(g, CHOOSE k \in ks : Line(g, k).msg = m
                                  /\ \A j \in ks : Line(g, j).msg = m => j <= k).use,
           partial |-> p]]

\* A read of either account's file: every whole line written since the fold's
\* offset. A fold that has read nothing, or one of an older generation (the file was
\* rewritten), starts again from a new fold, from a cut anywhere in what is written; a cut past
\* the start makes that read partial.
Read ==
    /\ phase = "idle"
    /\ \E a \in Accounts : \E cut \in 0..written[a] :
        LET fresh == mem[a].off = 0 \/ mem[a].gen # gen[a]
            from == IF fresh THEN cut ELSE mem[a].off
            p == fresh /\ cut > 0
        IN /\ fresh \/ cut = 0
           /\ from <= written[a]
           /\ reading' = a
           /\ pending' = ReadRows(gen[a], from, written[a], p)
           /\ mem' = [mem EXCEPT ![a] = [gen |-> gen[a], off |-> written[a],
                                         cut |-> IF fresh THEN cut ELSE mem[a].cut]]
    /\ phase' = "read"
    /\ UNCHANGED <<acct, moves, gen, written, rewrites, saved, rows, seen, pmark>>

\* Whether the read under way is the first of a message, or of the account its row is under.
Own(r) == r.n = 0 \/ r.first = reading

\* A message's row written: in place of any row with its id, or (Break InsertNotUpsert) as one
\* more, or (Break AccountInKey) as one more for each account it is read under.
Put(r, new) ==
    [n |-> CASE Break = "InsertNotUpsert" -> r.n + 1
             [] Break = "AccountInKey" -> Cardinality(r.by \cup {reading})
             [] OTHER -> 1,
     use |-> IF Break = "LastReadWins" \/ new.use > r.use THEN new.use ELSE r.use,
     partial |-> r.partial \/ (Own(r) /\ new.partial),
     by |-> IF r.n = 0 \/ Break = "AccountInKey" THEN r.by \cup {reading} ELSE r.by,
     first |-> IF r.n = 0 THEN reading ELSE r.first]

Written == [m \in Msgs |-> IF m \in DOMAIN pending THEN Put(rows[m], pending[m]) ELSE rows[m]]

Seen == [m \in Msgs |->
    IF m \in DOMAIN pending /\ pending[m].use > seen[m] THEN pending[m].use ELSE seen[m]]

Marked == pmark \cup {m \in DOMAIN pending : pending[m].partial /\ Own(rows[m])}

\* The design: the fold and the rows in one transaction.
Save ==
    /\ phase = "read"
    /\ saved' = mem
    /\ seen' = Seen
    /\ pmark' = Marked
    /\ IF Break = "RowsOutsideFold"
         THEN /\ phase' = "saved"
              /\ UNCHANGED <<rows, pending, reading>>
         ELSE /\ rows' = Written
              /\ pending' = <<>>
              /\ reading' = 1
              /\ phase' = "idle"
    /\ UNCHANGED <<acct, moves, gen, written, rewrites, mem>>

\* Break RowsOutsideFold: the rows written after the fold, in a step of their own.
WriteRows ==
    /\ phase = "saved"
    /\ rows' = Written
    /\ pending' = <<>>
    /\ reading' = 1
    /\ phase' = "idle"
    /\ UNCHANGED <<acct, moves, gen, written, rewrites, saved, mem, seen, pmark>>

\* The reader ends at any step and starts again from what it stored.
Crash ==
    /\ phase # "idle" \/ mem # saved
    /\ mem' = saved
    /\ pending' = <<>>
    /\ reading' = 1
    /\ phase' = "idle"
    /\ UNCHANGED <<acct, moves, gen, written, rewrites, saved, rows, seen, pmark>>

Next == Append \/ Rewrite \/ Move \/ Read \/ Save \/ WriteRows \/ Crash

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ acct \in Accounts /\ reading \in Accounts /\ moves \in 0..Moves
    /\ gen \in [Accounts -> Gens] /\ rewrites \in Gens /\ written \in [Accounts -> 0..Lines]
    /\ phase \in {"idle", "read", "saved"}
    /\ \A m \in Msgs : rows[m].n \in 0..(Lines + 1) /\ rows[m].use \in 0..LinesPer
    /\ \A m \in Msgs : seen[m] \in 0..LinesPer
    /\ pmark \subseteq Msgs

\* No message has two rows, whichever accounts' files it was read from.
NoDouble == \A m \in Msgs : rows[m].n <= 1

\* Every message a saved fold read has its row, and the row's usage is the furthest
\* line of it read: no row is lost to a crash or a rewrite, and no usage to a file
\* a move left behind.
NoRowLost ==
    phase = "idle" => \A m \in Msgs : seen[m] > 0 => rows[m].n >= 1 /\ rows[m].use = seen[m]

\* Each finished message a saved fold read past its cut has exactly one row,
\* with its whole usage.
FinishedOneRow ==
    \A m \in Msgs, a \in Accounts :
        (m[1] = saved[a].gen /\ Last(m) <= saved[a].off /\ Last(m) > saved[a].cut /\ phase = "idle")
            => rows[m].n = 1 /\ rows[m].use = LinesPer

\* A row is marked partial exactly when a partial read of its own account's file
\* read its message.
PartialMarked ==
    \A m \in Msgs : rows[m].n > 0 /\ phase = "idle" => (rows[m].partial <=> m \in pmark)

\* A row, once written, stays.
RowsKept == [][\A m \in Msgs : rows[m].n > 0 => rows'[m].n > 0]_vars

\* A row stays under the account that first stored it.
AccountKept == [][\A m \in Msgs : rows[m].n > 0 => rows'[m].by = rows[m].by]_vars

=============================================================================
