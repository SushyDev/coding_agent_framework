------------------------------- MODULE TurnKept -------------------------------
(***************************************************************************)
(* A turn `Delegates` keeps for a row (F-758, F-834). A settle reads the  *)
(* transcripts reader's stamp for the row's session, with no call and no  *)
(* file read: the account, the fold's offset, how many rewrites the       *)
(* reader has found in the file, and the lineage of the reader's row for  *)
(* the session. When the stamp equals the one kept with the row's turn,   *)
(* the step does nothing (F-834): no call, no text. Otherwise the         *)
(* transcript's text is read, as it is now, and the turn found is kept    *)
(* with the stamp read before it, but only when the text's bytes are      *)
(* shown to continue the reader's fold: the text is read from the fold's  *)
(* seam, and `Transcripts.text/5` answers `folded: true` when the seam is *)
(* there. A text the reader has not folded is used, not kept, and the     *)
(* turn kept before it is dropped (Break "KeepUnfolded").                 *)
(*                                                                         *)
(* A kept turn whose stamp moved on goes on (F-1096): only the bytes past *)
(* its offset are read, and folded into what is kept. It does so only     *)
(* when the account and the count of rewrites stand, the text is folded,  *)
(* and the last bytes the kept read took, its own seam, are still before  *)
(* the new ones. Else the text is read whole, from the turn's first line. *)
(* Without that seam (Break "NoPlaceSeam") a file rewritten while the     *)
(* reader's table was wiped, whose counts start at 0 again, would be      *)
(* folded into a turn of the old file.                                    *)
(*                                                                         *)
(* The reader reads the sessions it holds at its timed pass. A session it *)
(* does not hold has no stamp (`reached/4` answers refused): the settle   *)
(* asks the reader to read it, once per session key and reader start, so *)
(* the row is never left unread for ever (Break "AskOnce": once in all),  *)
(* and never asks at every settle (Break "CallEachSettle", as before      *)
(* F-834). A session key is its account and id, so a move asks again.    *)
(* An ask counts only once its answer shows the session read. A call can  *)
(* be lost: the reader takes it past its deadline and reads nothing, or   *)
(* the caller's timeout ends it with the read not known. After a lost ask *)
(* the row rests, then asks again (Break "AskedAtCall": counted at the    *)
(* call, so a lost ask leaves the row unread for ever).                   *)
(*                                                                         *)
(* The kept turn and its stamp are stored with the row, so they outlive a *)
(* restart of Delegates. The reader's offsets and rewrites are stored in  *)
(* its table, so they outlive a restart of the reader. A table wiped or   *)
(* new starts every count at 0, and a file of the same size gives the old *)
(* offset again, so the stamp holds the lineage the reader's row was      *)
(* created with, which a new row never shares (Break "NoLineage").        *)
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
(*  - A wiped table: the lineage, above.                                  *)
(* A text read after the stamp may be newer than the fold. Kept, it could *)
(* outlive the file: a rewrite the reader is blind to, then one after the *)
(* next settle's sizing, leaves the kept turn in neither the file nor the *)
(* fold. So only a text of the file the reader folded is kept.            *)
(*                                                                         *)
(* Models CodingAgentFramework.Delegates: `reading_of/4`, `read_more/5`,  *)
(* `stamp/2`, `kept/4`, `keep/5`, the kept turn and stamp its row stores, *)
(* and its ask of a session the reader does not hold; and Transcripts:    *)
(* `read/3`, `reached/4`, the read's rewrites, its rows' lineage, and     *)
(* `text/5`'s `folded`.                                                   *)
(*                                                                         *)
(* Left abstract: the turn itself (the file's generation stands for its   *)
(* bytes), the mark a turn is read from and the place the reading has     *)
(* come to (`TurnPlace.tla`), the row's second reading, from a word to go *)
(* on (it has a stamp of its own), the timer pass beyond its one sizing   *)
(* and read, the live sessions the pass reads too (a session read         *)
(* once is held), and `forget` of a done row, which only drops what is    *)
(* kept. A kept write that meets the busy store keeps the pair before it. *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_TurnKept_<value>.cfg that TLC must fail.                   *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    MaxSize,         \* a file's largest size, in lines
    Rewrites,        \* the most times a file is rewritten
    Moves,           \* the most moves of the session to the other account
    Restarts,        \* the most restarts of Delegates
    ReaderRestarts,  \* the most restarts of the reader, each with its table kept or wiped
    LostAsks,        \* the most asks that end with the read not known
    Break            \* "none", or the guard removed

ASSUME Break \in {"none", "NoRewrites", "NoAccount", "KeepUnfolded", "NoLineage",
                  "CallEachSettle", "AskOnce", "AskedAtCall", "NoPlaceSeam"}

Accts == {"a", "b"}
Other(x) == IF x = "a" THEN "b" ELSE "a"
Sizes == 0..MaxSize
Gens == 0..Rewrites
None == <<"none", -1, -1, -1>>
NoAsk == <<"none", -1>>

VARIABLES
    acct,      \* the account the session runs in now
    size,      \* each account's file: its size
    gen,       \* each account's file: its generation (its bytes)
    nextGen,   \* the generation the next rewrite makes
    off,       \* the reader's fold of each account's file: its offset
    fgen,      \* the generation that fold read
    rw,        \* the rewrites the reader found in each account's file
    lin,       \* the lineage of the reader's row for each account's session
    rheld,     \* whether the reader holds each account's session
    rinc,      \* the reader's start: a new one at each restart
    rphase,    \* the reader: "idle", or "sized" (its read not yet run)
    racct,     \* the account the reader sized
    pending,   \* the sized file differed from the fold's offset
    dphase,    \* the settle: "idle", "calling", "read" or "stamped"
    held,      \* the stamp a settle read, for the text it reads next
    kstamp,    \* the stamp kept with the turn, or None: stored with the row
    kgens,     \* the generations the kept turn's bytes were read from: stored with it
    asked,     \* the session key and reader start of the last ask answered read
    resting,   \* a lost ask's rest: no ask again until it ends
    lost,      \* the lost asks so far
    calls,     \* ghost: the settle's calls of the reader
    rewrites,  \* the rewrites so far
    moves,     \* the moves so far
    restarts,  \* the restarts of Delegates so far
    rrestarts  \* the restarts of the reader so far

fileVars == <<acct, size, gen, nextGen, rewrites, moves>>
readerVars == <<off, fgen, rw, lin, rheld, rinc, rphase, racct, pending, rrestarts>>
settleVars == <<dphase, held, kstamp, kgens, asked, resting, lost, calls, restarts>>
vars == <<fileVars, readerVars, settleVars>>

\* The ghost count of calls stops one past the most CallsBounded allows, so a break that
\* calls at every settle has finite states. It never hides a violation: any count over the
\* bound reads as CallCap, which is over it too.
CallCap == Restarts + ReaderRestarts + Moves + LostAsks + 2
Called == IF calls < CallCap THEN calls + 1 ELSE calls

\* What a settle reads of the reader, with no file read (`Transcripts.reached/4`).
Stamp(x) ==
    LET l == IF Break = "NoLineage" THEN 0 ELSE lin[x] IN
    CASE Break = "NoRewrites" -> <<x, off[x], 0, l>>
      [] Break = "NoAccount"  -> <<"a", off[x], rw[x], l>>
      [] OTHER                -> <<x, off[x], rw[x], l>>

-----------------------------------------------------------------------------

Init ==
    /\ acct = "a"
    /\ size = [x \in Accts |-> 0] /\ gen = [x \in Accts |-> 0] /\ nextGen = 1
    /\ off = [x \in Accts |-> 0] /\ fgen = [x \in Accts |-> 0] /\ rw = [x \in Accts |-> 0]
    /\ lin = [x \in Accts |-> 0] /\ rheld = [x \in Accts |-> FALSE] /\ rinc = 0
    /\ rphase = "idle" /\ racct = "a" /\ pending = FALSE
    /\ dphase = "idle" /\ held = None /\ kstamp = None /\ kgens = {}
    /\ asked = NoAsk /\ resting = FALSE /\ lost = 0 /\ calls = 0
    /\ rewrites = 0 /\ moves = 0 /\ restarts = 0 /\ rrestarts = 0

\* Claude Code appends a line to the session's file in its account.
Append ==
    /\ size[acct] < MaxSize
    /\ size' = [size EXCEPT ![acct] = @ + 1]
    /\ UNCHANGED <<acct, gen, nextGen, rewrites, moves>>
    /\ UNCHANGED readerVars /\ UNCHANGED settleVars

\* The file is rewritten at any size: new bytes.
Rewrite ==
    /\ rewrites < Rewrites
    /\ \E n \in Sizes :
          /\ size' = [size EXCEPT ![acct] = n]
          /\ gen' = [gen EXCEPT ![acct] = nextGen]
    /\ nextGen' = nextGen + 1
    /\ rewrites' = rewrites + 1
    /\ UNCHANGED <<acct, moves>> /\ UNCHANGED readerVars /\ UNCHANGED settleVars

\* A move copies the file, the same bytes, to the other account, and the
\* session goes on there (`Transcripts.Copy`). No settle is reading then.
Move ==
    /\ moves < Moves /\ dphase = "idle"
    /\ acct' = Other(acct)
    /\ size' = [size EXCEPT ![Other(acct)] = size[acct]]
    /\ gen' = [gen EXCEPT ![Other(acct)] = gen[acct]]
    /\ moves' = moves + 1
    /\ UNCHANGED <<nextGen, rewrites>> /\ UNCHANGED readerVars /\ UNCHANGED settleVars

\* The reader sizes one account's file (TranscriptPass.tla).
Sizing(x) ==
    /\ rphase = "idle"
    /\ rphase' = "sized" /\ racct' = x
    /\ pending' = (size[x] # off[x])

\* Its timer pass, over the sessions it holds.
TimerSize ==
    /\ \E x \in Accts : rheld[x] /\ Sizing(x)
    /\ UNCHANGED fileVars /\ UNCHANGED <<off, fgen, rw, lin, rheld, rinc, rrestarts>>
    /\ UNCHANGED settleVars

\* A session the reader does not hold: the settle asks the reader to read it
\* (`Transcripts.read/3`), once per session key and reader start, and not while resting.
Ask ==
    /\ dphase = "idle" /\ ~rheld[acct] /\ ~resting
    /\ IF Break = "AskOnce" THEN asked = NoAsk ELSE asked # <<acct, rinc>>
    /\ Sizing(acct)
    /\ dphase' = "calling" /\ calls' = Called
    /\ asked' = IF Break = "AskedAtCall" THEN <<acct, rinc>> ELSE asked
    /\ UNCHANGED fileVars /\ UNCHANGED <<off, fgen, rw, lin, rheld, rinc, rrestarts>>
    /\ UNCHANGED <<held, kstamp, kgens, resting, lost, restarts>>

\* An ask is lost: the reader took it past its deadline and read nothing
\* (`{:unknown, :late}`), or the caller's timeout ended it and the read may
\* still run. The reader stands, and the row rests.
LostAsk ==
    /\ dphase = "calling" /\ lost < LostAsks
    /\ dphase' = "idle" /\ resting' = TRUE /\ lost' = lost + 1
    /\ \/ rphase' = "idle"
       \/ UNCHANGED rphase
    /\ UNCHANGED fileVars /\ UNCHANGED <<off, fgen, rw, lin, rheld, rinc, racct, pending, rrestarts>>
    /\ UNCHANGED <<held, kstamp, kgens, asked, calls, restarts>>

\* The rest ends with time (F-834a's rest: a minute, doubling to five).
RestEnds ==
    /\ resting
    /\ resting' = FALSE
    /\ UNCHANGED fileVars /\ UNCHANGED readerVars
    /\ UNCHANGED <<dphase, held, kstamp, kgens, asked, lost, calls, restarts>>

\* Under CallEachSettle, a held session is read at every settle too, as before F-834.
CallAgain ==
    /\ Break = "CallEachSettle"
    /\ dphase = "idle" /\ rheld[acct]
    /\ Sizing(acct)
    /\ dphase' = "calling" /\ calls' = Called
    /\ UNCHANGED fileVars /\ UNCHANGED <<off, fgen, rw, lin, rheld, rinc, rrestarts>>
    /\ UNCHANGED <<held, kstamp, kgens, asked, resting, lost, restarts>>

\* The free check found the stamp moved: on to read the text. While it stands, the
\* settle takes no step for the row at all.
Look ==
    /\ dphase = "idle" /\ rheld[acct]
    /\ kstamp # Stamp(acct)
    /\ dphase' = "stamped" /\ held' = Stamp(acct)
    /\ UNCHANGED fileVars /\ UNCHANGED readerVars
    /\ UNCHANGED <<kstamp, kgens, asked, resting, lost, calls, restarts>>

\* The reader's read: a changed file is folded to its end as it is now. A
\* new file under a fold with an offset is found by its seam and counted.
\* The session read is held from then on. An ask it answers counts as asked.
ReaderRead ==
    /\ rphase = "sized"
    /\ IF pending
         THEN /\ off' = [off EXCEPT ![racct] = size[racct]]
              /\ fgen' = [fgen EXCEPT ![racct] = gen[racct]]
              /\ rw' = [rw EXCEPT ![racct] =
                          IF fgen[racct] # gen[racct] /\ off[racct] > 0 THEN @ + 1 ELSE @]
         ELSE UNCHANGED <<off, fgen, rw>>
    /\ rheld' = [rheld EXCEPT ![racct] = TRUE]
    /\ rphase' = "idle"
    /\ dphase' = IF dphase = "calling" THEN "read" ELSE dphase
    /\ asked' = IF dphase = "calling" THEN <<racct, rinc>> ELSE asked
    /\ UNCHANGED fileVars /\ UNCHANGED <<lin, rinc, racct, pending, rrestarts>>
    /\ UNCHANGED <<held, kstamp, kgens, resting, lost, calls, restarts>>

\* After a call, the settle reads the stamp: the kept turn while it stands, else on
\* to read the text.
Answer ==
    /\ dphase = "read"
    /\ IF kstamp = Stamp(acct)
         THEN dphase' = "idle" /\ UNCHANGED held
         ELSE dphase' = "stamped" /\ held' = Stamp(acct)
    /\ UNCHANGED fileVars /\ UNCHANGED readerVars
    /\ UNCHANGED <<kstamp, kgens, asked, resting, lost, calls, restarts>>

\* The text as it is now, read from the fold's seam. The seam is there only
\* in the file the reader folded (abstract: it tells every new file apart).
\* A fold at offset 0 has no seam, and its reader counts no rewrite there,
\* so a text of it is never folded.
Folded == off[acct] > 0 /\ gen[acct] = fgen[acct]

\* The kept turn goes on with the new bytes alone. Its seam, its last bytes, tells every other
\* file apart (abstract, as above).
GoesOn ==
    /\ kstamp # None
    /\ kstamp[1] = held[1] /\ kstamp[3] = held[3] /\ kstamp[2] \in 1..(held[2] - 1)
    /\ kgens = {gen[acct]} \/ Break = "NoPlaceSeam"

\* Kept with the stamp read before it when folded; else the kept is dropped.
\* A write that meets the busy store keeps the pair stored before it.
Text ==
    /\ dphase = "stamped"
    /\ \/ IF Folded \/ Break = "KeepUnfolded"
            THEN /\ kstamp' = held
                 /\ kgens' = (IF GoesOn THEN kgens ELSE {}) \cup {gen[acct]}
            ELSE kstamp' = None /\ UNCHANGED kgens
       \/ UNCHANGED <<kstamp, kgens>>
    /\ dphase' = "idle"
    /\ UNCHANGED fileVars /\ UNCHANGED readerVars
    /\ UNCHANGED <<held, asked, resting, lost, calls, restarts>>

\* Delegates restarts: its memory goes, what its rows store stays.
Restart ==
    /\ restarts < Restarts
    /\ restarts' = restarts + 1
    /\ dphase' = "idle" /\ held' = None /\ asked' = NoAsk /\ resting' = FALSE
    /\ UNCHANGED fileVars /\ UNCHANGED readerVars /\ UNCHANGED <<kstamp, kgens, lost, calls>>

\* The reader restarts, and a call under way fails. Its table is kept, and it holds
\* again what the table holds; or the table is wiped or new, and it holds nothing, its
\* counts start at 0, and its rows are created with a new lineage.
ReaderRestart ==
    /\ rrestarts < ReaderRestarts
    /\ rrestarts' = rrestarts + 1 /\ rinc' = rinc + 1
    /\ rphase' = "idle"
    /\ dphase' = IF dphase = "calling" THEN "idle" ELSE dphase
    /\ \/ UNCHANGED <<off, fgen, rw, lin, rheld>>
       \/ /\ off' = [x \in Accts |-> 0] /\ fgen' = gen /\ rw' = [x \in Accts |-> 0]
          /\ lin' = [x \in Accts |-> lin[x] + 1] /\ rheld' = [x \in Accts |-> FALSE]
    /\ UNCHANGED fileVars /\ UNCHANGED <<racct, pending>>
    /\ UNCHANGED <<held, kstamp, kgens, asked, resting, lost, calls, restarts>>

\* A settle and a reader with nothing under way may do nothing: a run that has used up its
\* bounded steps ends here, not in a deadlock. Liveness still asks each fair step to come.
Done == dphase = "idle" /\ rphase = "idle" /\ UNCHANGED vars

Next ==
    \/ Append \/ Rewrite \/ Move \/ TimerSize \/ Ask \/ LostAsk \/ RestEnds \/ CallAgain
    \/ Look \/ ReaderRead \/ Answer \/ Text \/ Restart \/ ReaderRestart \/ Done

\* The settle's steps happen while they can; an ask may wait for the reader's pass.
\* A lost ask is not fair: only so many happen (LostAsks).
Fairness ==
    /\ SF_vars(Ask) /\ WF_vars(ReaderRead) /\ WF_vars(Answer) /\ WF_vars(Text)
    /\ WF_vars(Look) /\ WF_vars(RestEnds)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ acct \in Accts
    /\ size \in [Accts -> Sizes] /\ off \in [Accts -> Sizes]
    /\ gen \in [Accts -> Gens] /\ fgen \in [Accts -> Gens] /\ rw \in [Accts -> 0..Rewrites + Moves]
    /\ lin \in [Accts -> 0..ReaderRestarts] /\ rheld \in [Accts -> BOOLEAN]
    /\ rinc \in 0..ReaderRestarts
    /\ nextGen \in 1..Rewrites + 1
    /\ rphase \in {"idle", "sized"} /\ racct \in Accts /\ pending \in BOOLEAN
    /\ dphase \in {"idle", "calling", "read", "stamped"}
    /\ kgens \subseteq Gens /\ calls \in 0..CallCap /\ resting \in BOOLEAN /\ lost \in 0..LostAsks
    /\ rewrites \in 0..Rewrites /\ moves \in 0..Moves
    /\ restarts \in 0..Restarts /\ rrestarts \in 0..ReaderRestarts

\* The reader's own blind spot (TranscriptPass.tla's Blind): a new file at
\* the size its fold read to, which its sizing takes as unchanged.
Blind(x) == fgen[x] # gen[x] /\ size[x] = off[x]

\* A kept turn the settle would answer, after a call or at its free check, is from
\* the file the reader folded, or from the file as it is now: never from bytes
\* neither holds, unless the reader itself is blind to the file.
KeptTrue ==
    ((dphase = "read" \/ (dphase = "idle" /\ rheld[acct])) /\ kstamp = Stamp(acct))
        => kgens \in {{fgen[acct]}, {gen[acct]}} \/ Blind(acct)

\* The settle calls the reader at most once per start of either, per move, and per
\* lost ask, each of which came after a rest.
CallsBounded == calls <= restarts + rrestarts + moves + lost + 1

\* A session the reader does not hold is held again: its row is not skipped for ever.
HeldAgain == ~rheld[acct] ~> rheld[acct]

=============================================================================
