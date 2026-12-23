------------------------------- MODULE TurnKept -------------------------------
(***************************************************************************)
(* A turn `Delegates` keeps for a row (F-758). A settle asks the          *)
(* transcripts reader to read the row's session, then reads the reader's  *)
(* stamp for it: the account, the fold's offset, and how many rewrites   *)
(* the reader has found in the file. When the stamp equals the one kept   *)
(* with the row's turn, the kept turn is answered and no text is read.    *)
(* Otherwise the transcript's text is read, as it is now, and the turn    *)
(* found is kept with the stamp read before it, but only when the text's  *)
(* bytes are shown to continue the reader's fold: the text is read from   *)
(* the fold's seam, and `Transcripts.text/5` answers `folded: true` when  *)
(* the seam is there. A text the reader has not folded is used, not kept, *)
(* and the turn kept before it is dropped (Break "KeepUnfolded").         *)
(*                                                                         *)
(* Why a kept turn stays true (KeptTrue): the turn is a fold of the       *)
(* file's bytes. While the stamp stands, the reader took no new line and  *)
(* found no new file, so the kept turn is from the file the reader folded *)
(* or from the file as it is now.                                         *)
(*  - A rewrite to the same size as the fold's offset: the reader's       *)
(*    sizing takes the file as unchanged (TranscriptPass.tla's Blind), so *)
(*    the reader's own fold is as stale as the kept turn, and both catch  *)
(*    up once the file grows. KeptTrue allows only this.                  *)
(*  - A rewrite between the reader's sizing and its read, back to the     *)
(*    fold's offset: the read finds it by its seam and folds the new file *)
(*    to the same offset. The offset does not move, so the stamp holds    *)
(*    the count of rewrites the reader found (Break "NoRewrites").        *)
(*  - A move to another account: the copy is the same bytes, but the     *)
(*    other account's reader may not be blind where this one is. The      *)
(*    stamp holds the account, so the first settle after a move reads the *)
(*    text again (Break "NoAccount").                                     *)
(* A text read after the stamp may be newer than the fold. Kept, it could *)
(* outlive the file: a rewrite the reader is blind to, then one after the *)
(* next settle's sizing, leaves the kept turn in neither the file nor the *)
(* fold. So only a text of the file the reader folded is kept.            *)
(*                                                                         *)
(* Models CodingAgentFramework.Delegates: `turn_of/4`, `stamp/2`,         *)
(* `kept/4`, `keep/5`; and Transcripts: `reached/4`, the read's rewrites, *)
(* and `text/5`'s `folded`.                                               *)
(*                                                                         *)
(* Left abstract: the turn itself (the file's generation stands for its   *)
(* bytes), the mark a turn is read from, the row's other kept reads       *)
(* (`turns_read/4` keeps its turns under the same stamp), the timer pass  *)
(* beyond its one sizing and read, restarts (Delegates keeps nothing      *)
(* across one, and the reader's stamp is its stored fold's), and `forget` *)
(* of a done row, which only drops what is kept.                          *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_TurnKept_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxSize,   \* a file's largest size, in lines
    Rewrites,  \* the most times a file is rewritten
    Moves,     \* the most moves of the session to the other account
    Break      \* "none", "NoRewrites", "NoAccount" or "KeepUnfolded"

ASSUME Break \in {"none", "NoRewrites", "NoAccount", "KeepUnfolded"}

Accts == {"a", "b"}
Other(x) == IF x = "a" THEN "b" ELSE "a"
Sizes == 0..MaxSize
Gens == 0..Rewrites
None == <<"none", -1, -1>>

VARIABLES
    acct,      \* the account the session runs in now
    size,      \* each account's file: its size
    gen,       \* each account's file: its generation (its bytes)
    nextGen,   \* the generation the next rewrite makes
    off,       \* the reader's fold of each account's file: its offset
    fgen,      \* the generation that fold read
    rw,        \* the rewrites the reader found in each account's file
    rphase,    \* the reader: "idle", or "sized" (its read not yet run)
    racct,     \* the account the reader sized
    pending,   \* the sized file differed from the fold's offset
    dphase,    \* the settle: "idle", "calling", "read" or "stamped"
    held,      \* the stamp a settle read, for the text it reads next
    kstamp,    \* the stamp kept with the turn, or None
    kgen,      \* the generation the kept turn was read from
    rewrites,  \* the rewrites so far
    moves      \* the moves so far

vars == <<acct, size, gen, nextGen, off, fgen, rw, rphase, racct, pending,
          dphase, held, kstamp, kgen, rewrites, moves>>

\* What a settle reads of the reader, with no file read (`Transcripts.reached/4`).
Stamp(x) ==
    CASE Break = "NoRewrites" -> <<x, off[x], 0>>
      [] Break = "NoAccount"  -> <<"a", off[x], rw[x]>>
      [] OTHER                -> <<x, off[x], rw[x]>>

-----------------------------------------------------------------------------

Init ==
    /\ acct = "a"
    /\ size = [x \in Accts |-> 0] /\ gen = [x \in Accts |-> 0] /\ nextGen = 1
    /\ off = [x \in Accts |-> 0] /\ fgen = [x \in Accts |-> 0] /\ rw = [x \in Accts |-> 0]
    /\ rphase = "idle" /\ racct = "a" /\ pending = FALSE
    /\ dphase = "idle" /\ held = None /\ kstamp = None /\ kgen = 0
    /\ rewrites = 0 /\ moves = 0

\* Claude Code appends a line to the session's file in its account.
Append ==
    /\ size[acct] < MaxSize
    /\ size' = [size EXCEPT ![acct] = @ + 1]
    /\ UNCHANGED <<acct, gen, nextGen, off, fgen, rw, rphase, racct, pending,
                   dphase, held, kstamp, kgen, rewrites, moves>>

\* The file is rewritten at any size: new bytes.
Rewrite ==
    /\ rewrites < Rewrites
    /\ \E n \in Sizes :
          /\ size' = [size EXCEPT ![acct] = n]
          /\ gen' = [gen EXCEPT ![acct] = nextGen]
    /\ nextGen' = nextGen + 1
    /\ rewrites' = rewrites + 1
    /\ UNCHANGED <<acct, off, fgen, rw, rphase, racct, pending,
                   dphase, held, kstamp, kgen, moves>>

\* A move copies the file, the same bytes, to the other account, and the
\* session goes on there (`Transcripts.Copy`). No settle is reading then.
Move ==
    /\ moves < Moves /\ dphase = "idle"
    /\ acct' = Other(acct)
    /\ size' = [size EXCEPT ![Other(acct)] = size[acct]]
    /\ gen' = [gen EXCEPT ![Other(acct)] = gen[acct]]
    /\ moves' = moves + 1
    /\ UNCHANGED <<nextGen, off, fgen, rw, rphase, racct, pending,
                   dphase, held, kstamp, kgen, rewrites>>

\* The reader sizes one account's file (TranscriptPass.tla): its timer pass.
Sizing(x) ==
    /\ rphase = "idle"
    /\ rphase' = "sized" /\ racct' = x
    /\ pending' = (size[x] # off[x])

TimerSize ==
    /\ \E x \in Accts : Sizing(x)
    /\ UNCHANGED <<acct, size, gen, nextGen, off, fgen, rw, dphase, held,
                   kstamp, kgen, rewrites, moves>>

\* A settle asks the reader to read the session (`Transcripts.read/3`).
Call ==
    /\ dphase = "idle" /\ Sizing(acct)
    /\ dphase' = "calling"
    /\ UNCHANGED <<acct, size, gen, nextGen, off, fgen, rw, held,
                   kstamp, kgen, rewrites, moves>>

\* The reader's read: a changed file is folded to its end as it is now. A
\* new file under a fold with an offset is found by its seam and counted.
ReaderRead ==
    /\ rphase = "sized"
    /\ IF pending
         THEN /\ off' = [off EXCEPT ![racct] = size[racct]]
              /\ fgen' = [fgen EXCEPT ![racct] = gen[racct]]
              /\ rw' = [rw EXCEPT ![racct] =
                          IF fgen[racct] # gen[racct] /\ off[racct] > 0 THEN @ + 1 ELSE @]
         ELSE UNCHANGED <<off, fgen, rw>>
    /\ rphase' = "idle"
    /\ dphase' = IF dphase = "calling" THEN "read" ELSE dphase
    /\ UNCHANGED <<acct, size, gen, nextGen, racct, pending, held, kstamp,
                   kgen, rewrites, moves>>

\* The settle reads the stamp: the kept turn while it stands, else on to
\* read the text.
Answer ==
    /\ dphase = "read"
    /\ IF kstamp = Stamp(acct)
         THEN dphase' = "idle" /\ UNCHANGED held
         ELSE dphase' = "stamped" /\ held' = Stamp(acct)
    /\ UNCHANGED <<acct, size, gen, nextGen, off, fgen, rw, rphase, racct,
                   pending, kstamp, kgen, rewrites, moves>>

\* The text as it is now, read from the fold's seam. The seam is there only
\* in the file the reader folded (abstract: it tells every new file apart).
\* A fold at offset 0 has no seam, and its reader counts no rewrite there,
\* so a text of it is never folded.
Folded == off[acct] > 0 /\ gen[acct] = fgen[acct]

\* Kept with the stamp read before it when folded; else the kept is dropped.
Text ==
    /\ dphase = "stamped"
    /\ IF Folded \/ Break = "KeepUnfolded"
         THEN kstamp' = held /\ kgen' = gen[acct]
         ELSE kstamp' = None /\ UNCHANGED kgen
    /\ dphase' = "idle"
    /\ UNCHANGED <<acct, size, gen, nextGen, off, fgen, rw, rphase, racct,
                   pending, held, rewrites, moves>>

Next == Append \/ Rewrite \/ Move \/ TimerSize \/ Call \/ ReaderRead \/ Answer \/ Text

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ acct \in Accts
    /\ size \in [Accts -> Sizes] /\ off \in [Accts -> Sizes]
    /\ gen \in [Accts -> Gens] /\ fgen \in [Accts -> Gens] /\ rw \in [Accts -> 0..Rewrites + Moves]
    /\ nextGen \in 1..Rewrites + 1
    /\ rphase \in {"idle", "sized"} /\ racct \in Accts /\ pending \in BOOLEAN
    /\ dphase \in {"idle", "calling", "read", "stamped"}
    /\ kgen \in Gens /\ rewrites \in 0..Rewrites /\ moves \in 0..Moves

\* The reader's own blind spot (TranscriptPass.tla's Blind): a new file at
\* the size its fold read to, which its sizing takes as unchanged.
Blind(x) == fgen[x] # gen[x] /\ size[x] = off[x]

\* A kept turn the settle would answer is from the file the reader folded,
\* or from the file as it is now: never from bytes neither holds, unless
\* the reader itself is blind to the file.
KeptTrue ==
    (dphase = "read" /\ kstamp = Stamp(acct))
        => kgen \in {fgen[acct], gen[acct]} \/ Blind(acct)

=============================================================================
