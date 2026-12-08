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
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "RowsOutsideFold",  \* the rows are written in a step after the fold is saved
    "InsertNotUpsert"   \* a message's row is added again, not written in place
}

ASSUME Break \in Breaks

Gens == 0..Rewrites
Msgs == Gens \X (1..Messages)
Lines == Messages * LinesPer

\* The k-th line of the file in its generation g.
Line(g, k) == [msg |-> <<g, (k - 1) \div LinesPer + 1>>, use |-> ((k - 1) % LinesPer) + 1]

\* The line a message ends on.
Last(m) == m[2] * LinesPer

NoRow == [n |-> 0, use |-> 0, partial |-> FALSE]

VARIABLES
    gen,      \* the file's generation: a rewrite makes a new one
    written,  \* the whole lines written to the file in its generation
    rewrites, \* the rewrites so far
    saved,    \* the stored fold: [gen, off, cut], cut the line its first read began after
    mem,      \* the fold in the reader's memory, the same shape
    pending,  \* the rows of the last read, not yet written: msg -> [use, partial]
    phase,    \* "idle", "read" (read, not saved), "saved" (Break RowsOutsideFold only)
    rows,     \* the table: msg -> [n (rows with that id), use, partial]
    seen,     \* ghost: msg -> the highest usage of it a saved fold read, 0 for none
    pmark     \* ghost: the messages a partial read read and a save kept

vars == <<gen, written, rewrites, saved, mem, pending, phase, rows, seen, pmark>>

Fresh == [gen |-> 0, off |-> 0, cut |-> 0]

-----------------------------------------------------------------------------

Init ==
    /\ gen = 0
    /\ written = 0
    /\ rewrites = 0
    /\ saved = Fresh
    /\ mem = Fresh
    /\ pending = <<>>
    /\ phase = "idle"
    /\ rows = [m \in Msgs |-> NoRow]
    /\ seen = [m \in Msgs |-> 0]
    /\ pmark = {}

\* Claude Code writes the next line.
Append ==
    /\ written < Lines
    /\ written' = written + 1
    /\ UNCHANGED <<gen, rewrites, saved, mem, pending, phase, rows, seen, pmark>>

\* The file is shrunk or replaced: a new generation, read from its start.
Rewrite ==
    /\ rewrites < Rewrites
    /\ gen' = gen + 1
    /\ rewrites' = rewrites + 1
    /\ written' = 0
    /\ UNCHANGED <<saved, mem, pending, phase, rows, seen, pmark>>

\* The rows a read of lines from+1..to of generation g gives: per message with
\* a line read, its last such line's usage.
ReadRows(g, from, to, p) ==
    LET ks == (from + 1)..to
        ms == {Line(g, k).msg : k \in ks}
    IN [m \in ms |->
          [use |-> Line(g, CHOOSE k \in ks : Line(g, k).msg = m
                                  /\ \A j \in ks : Line(g, j).msg = m => j <= k).use,
           partial |-> p]]

\* A read of every whole line written since the fold's offset. A fold that has
\* read nothing, or one of an older generation (the file was rewritten), starts
\* again from a new fold, from a cut anywhere in what is written; a cut past
\* the start makes that read partial.
Read ==
    /\ phase = "idle"
    /\ \E cut \in 0..written :
        LET fresh == mem.off = 0 \/ mem.gen # gen
            from == IF fresh THEN cut ELSE mem.off
            p == fresh /\ cut > 0
        IN /\ fresh \/ cut = 0
           /\ from <= written
           /\ pending' = ReadRows(gen, from, written, p)
           /\ mem' = [gen |-> gen, off |-> written,
                      cut |-> IF fresh THEN cut ELSE mem.cut]
    /\ phase' = "read"
    /\ UNCHANGED <<gen, written, rewrites, saved, rows, seen, pmark>>

\* A message's row written: in place of any row with its id, or (Break
\* InsertNotUpsert) as one more.
Put(r, new) ==
    [n |-> IF Break = "InsertNotUpsert" THEN r.n + 1 ELSE 1,
     use |-> new.use,
     partial |-> r.partial \/ new.partial]

Written == [m \in Msgs |-> IF m \in DOMAIN pending THEN Put(rows[m], pending[m]) ELSE rows[m]]

Seen == [m \in Msgs |-> IF m \in DOMAIN pending THEN pending[m].use ELSE seen[m]]

Marked == pmark \cup {m \in DOMAIN pending : pending[m].partial}

\* The design: the fold and the rows in one transaction.
Save ==
    /\ phase = "read"
    /\ saved' = mem
    /\ seen' = Seen
    /\ pmark' = Marked
    /\ IF Break = "RowsOutsideFold"
         THEN /\ phase' = "saved"
              /\ UNCHANGED <<rows, pending>>
         ELSE /\ rows' = Written
              /\ pending' = <<>>
              /\ phase' = "idle"
    /\ UNCHANGED <<gen, written, rewrites, mem>>

\* Break RowsOutsideFold: the rows written after the fold, in a step of their own.
WriteRows ==
    /\ phase = "saved"
    /\ rows' = Written
    /\ pending' = <<>>
    /\ phase' = "idle"
    /\ UNCHANGED <<gen, written, rewrites, saved, mem, seen, pmark>>

\* The reader ends at any step and starts again from what it stored.
Crash ==
    /\ phase # "idle" \/ mem # saved
    /\ mem' = saved
    /\ pending' = <<>>
    /\ phase' = "idle"
    /\ UNCHANGED <<gen, written, rewrites, saved, rows, seen, pmark>>

Next == Append \/ Rewrite \/ Read \/ Save \/ WriteRows \/ Crash

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ gen \in Gens /\ rewrites \in Gens /\ written \in 0..Lines
    /\ phase \in {"idle", "read", "saved"}
    /\ \A m \in Msgs : rows[m].n \in 0..(Lines + 1) /\ rows[m].use \in 0..LinesPer
    /\ \A m \in Msgs : seen[m] \in 0..LinesPer
    /\ pmark \subseteq Msgs

\* No message has two rows.
NoDouble == \A m \in Msgs : rows[m].n <= 1

\* Every message a saved fold read has its row, and the row's usage is the last
\* line of it read: no row is lost to a crash or a rewrite.
NoRowLost ==
    phase = "idle" => \A m \in Msgs : seen[m] > 0 => rows[m].n >= 1 /\ rows[m].use = seen[m]

\* Each finished message the saved fold read past its cut has exactly one row,
\* with its whole usage.
FinishedOneRow ==
    \A m \in Msgs :
        (m[1] = saved.gen /\ Last(m) <= saved.off /\ Last(m) > saved.cut /\ phase = "idle")
            => rows[m] \in {[n |-> 1, use |-> LinesPer, partial |-> p] : p \in BOOLEAN}

\* A row is marked partial exactly when a partial read read its message.
PartialMarked ==
    \A m \in Msgs : rows[m].n > 0 /\ phase = "idle" => (rows[m].partial <=> m \in pmark)

\* A row, once written, stays.
RowsKept == [][\A m \in Msgs : rows[m].n > 0 => rows'[m].n > 0]_vars

=============================================================================
