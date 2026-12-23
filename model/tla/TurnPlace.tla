------------------------------- MODULE TurnPlace -------------------------------
(***************************************************************************)
(* The place a finished delegate's transcript is read from (F-834). The   *)
(* turns a finished delegate takes after its report are read from its     *)
(* transcript: first the line its report's message marked, then each turn *)
(* after it. A turn is told to the parent once a later prompt closes it;  *)
(* the report's own turn never is. Before, each read ran from byte 0 (or  *)
(* from the mark) to the end, in one read: on a long transcript a read    *)
(* that ran out of its row's budget kept nothing, and the next started    *)
(* again, so it never ended. Every place was in memory, and a restart     *)
(* read every finished delegate's transcript from byte 0 again.           *)
(*                                                                         *)
(* Now a read takes at most `Chunk` bytes from the row's stored place:    *)
(* where the reading has come to, whether the mark is found, the turn     *)
(* open there, and that turn's lines folded so far. It takes the whole    *)
(* lines in the chunk, and a line cut at the chunk's end is left for the  *)
(* next read, which starts at that line (Breaks "CutLost", "CutTwice").   *)
(* A chunk that holds no whole line is a line longer than the chunk: that *)
(* line is read whole by itself, so the reading still moves               *)
(* (Break "BigLineStuck"). A read that ran out of its budget is one not   *)
(* made: what earlier chunks stored stands, and the next read goes on     *)
(* from it (Break "Unchunked": one read to the end, which a bound smaller *)
(* than the file always cuts).                                            *)
(*                                                                         *)
(* A read's turns are told first, through Mailbox, and only then is the   *)
(* place written, in a step of its own: a Mailbox that cannot take them   *)
(* leaves the place where it was, so the next read tells them again, and  *)
(* Mailbox, keyed by the turn, stores each once (Break "WriteFirst": a    *)
(* place written before its turns are told loses them). A write that      *)
(* meets the busy store leaves the place too. A place is written only     *)
(* when it moved, once per chunk at most. It is stored, so a restart goes *)
(* on from it (Break "PlaceInMemory"). A rewritten file starts a new      *)
(* place: the place names the file it was read in.                        *)
(*                                                                         *)
(* Models CodingAgentFramework.Delegates: the finished row's reads of its *)
(* turns (`turns_read/4`, `turn_of/4`, `report_turn/3`) from the place    *)
(* its row stores (`Delegates.Table`); Transcripts' `text/5` with `max:`; *)
(* and Mailbox's store of a turn told, keyed by its uuid.                 *)
(*                                                                         *)
(* Left abstract: bytes (a line is its kind and its length), what a turn  *)
(* says (a turn is its lines), when its stamp says the file moved         *)
(* (`TurnKept.tla`: a read is made only then), the open last turn's end   *)
(* (told when its session reads it ended, as before), and a line too long *)
(* for any one read, which the reader passes over as its fold does. A     *)
(* rewrite starts the file empty; what it held does not matter, since the *)
(* place starts again.                                                    *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and   *)
(* has a Break_TurnPlace_<value>.cfg that TLC must fail.                  *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    MaxLines,  \* the most lines the file holds
    Lens,      \* the lengths a line may have, in bytes, its newline in it
    Chunk,     \* the most bytes one read takes
    Restarts,  \* the most restarts of Delegates
    Rewrites,  \* the most rewrites of the file
    Break      \* "none", or the guard removed

ASSUME Break \in {"none", "Unchunked", "CutLost", "CutTwice", "BigLineStuck",
                  "WriteFirst", "PlaceInMemory"}

\* A line: "m" the line the report's message marked, "u" another prompt, "a" anything else.
Kinds == {"m", "u", "a"}
Lines == [k : Kinds, n : Lens]

\* The place of a file not read yet.
Fresh(g) == [gen |-> g, to |-> 0, found |-> FALSE, turn |-> 0, acc |-> <<>>]

VARIABLES
    file,      \* the transcript: a sequence of lines
    fgen,      \* the file's generation: a rewrite makes a new one
    rewrites,  \* the rewrites so far
    place,     \* the row's stored place
    dphase,    \* the settle: "idle", or "write" (its place not yet written)
    next,      \* the place the read found, for its write
    told,      \* Mailbox's turns told, by file generation and turn number
    wrong,     \* ghost: a turn was told with lines that are not that turn's
    hwm,       \* ghost: the furthest place written in the file now
    restarts   \* the restarts so far

vars == <<file, fgen, rewrites, place, dphase, next, told, wrong, hwm, restarts>>

-----------------------------------------------------------------------------
(* The file's bytes *)

RECURSIVE Sum(_)
Sum(s) == IF s = <<>> THEN 0 ELSE Head(s).n + Sum(Tail(s))

Size == Sum(file)
Start(i) == Sum(SubSeq(file, 1, i - 1))
End(i) == Start(i) + file[i].n

Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Max(S) == CHOOSE x \in S : \A y \in S : x >= y
Range(a, b) == [j \in 1..(b - a + 1) |-> a + j - 1]
Ord(S) == IF S = {} THEN <<>> ELSE Range(Min(S), Max(S))

\* The first line that starts at byte p or after it.
Starting(p) == {i \in 1..Len(file) : Start(i) >= p}
First(p) == IF Starting(p) = {} THEN Len(file) + 1 ELSE Min(Starting(p))

\* The lines a chunk from byte p holds whole, and the one its end cuts.
Whole(p) == {i \in Starting(p) : End(i) <= p + Chunk}
Partial(p) == {i \in Starting(p) : Start(i) < p + Chunk /\ End(i) > p + Chunk}

\* The turns: the mark's line begins the report's turn (1), each prompt after it the next.
HasMark == \E i \in 1..Len(file) : file[i].k = "m"
Mark == CHOOSE i \in 1..Len(file) : file[i].k = "m"
Prompts == IF HasMark THEN {i \in Mark..Len(file) : file[i].k \in {"m", "u"}} ELSE {}
PromptAt(k) == CHOOSE i \in Prompts : Cardinality({j \in Prompts : j <= i}) = k
Closed(k) == k + 1 <= Cardinality(Prompts)
Right(k, acc) == Closed(k) /\ acc = Range(PromptAt(k), PromptAt(k + 1) - 1)

-----------------------------------------------------------------------------
(* A read *)

\* The place a read starts from: the stored one while it is of this file.
From == IF place.gen = fgen THEN place ELSE Fresh(fgen)

\* The lines one read takes from byte p, in order.
Taken(p) ==
    CASE Break = "Unchunked" -> Range(First(p), Len(file))
      [] Break \in {"CutLost", "BigLineStuck"} -> Ord(Whole(p))
      [] Break = "CutTwice" /\ Whole(p) # {} -> Ord(Whole(p)) \o Ord(Partial(p))
      [] OTHER ->
           IF Whole(p) # {} THEN Ord(Whole(p))
           ELSE IF First(p) <= Len(file) THEN <<First(p)>> ELSE <<>>

\* Where the next read starts: after the last whole line taken.
NewTo(p, t) ==
    LET last == IF t = <<>> THEN p ELSE End(t[Len(t)]) IN
    CASE Break = "CutLost" /\ Partial(p) # {} -> p + Chunk
      [] Break = "CutTwice" /\ Whole(p) # {} /\ Partial(p) # {} -> Start(Min(Partial(p)))
      [] OTHER -> last

\* One line folded into the place: before the mark, only the mark counts; after it, a
\* prompt closes the turn open (told unless it is the report's) and opens the next.
Step(st, i) ==
    IF ~st.found
      THEN IF file[i].k = "m"
             THEN [st EXCEPT !.found = TRUE, !.turn = 1, !.acc = <<i>>]
             ELSE st
      ELSE IF file[i].k \in {"m", "u"}
             THEN [st EXCEPT !.tells = IF st.turn >= 2 THEN @ \cup {<<st.turn, st.acc>>} ELSE @,
                             !.turn = @ + 1, !.acc = <<i>>]
             ELSE [st EXCEPT !.acc = Append(@, i)]

RECURSIVE Fold(_, _)
Fold(st, t) == IF t = <<>> THEN st ELSE Fold(Step(st, Head(t)), Tail(t))

Read == LET p == From.to
            t == Taken(p)
            st == Fold([found |-> From.found, turn |-> From.turn, acc |-> From.acc,
                        tells |-> {}], t)
        IN [place |-> [gen |-> fgen, to |-> NewTo(p, t), found |-> st.found,
                       turn |-> st.turn, acc |-> st.acc],
            tells |-> st.tells]

Written(np) ==
    /\ place' = np
    /\ hwm' = IF hwm.gen = np.gen THEN [hwm EXCEPT !.to = IF np.to > @ THEN np.to ELSE @]
              ELSE [gen |-> np.gen, to |-> np.to]

-----------------------------------------------------------------------------

Init ==
    /\ file = <<>> /\ fgen = 0 /\ rewrites = 0
    /\ place = Fresh(0) /\ dphase = "idle" /\ next = Fresh(0)
    /\ told = {} /\ wrong = FALSE /\ hwm = [gen |-> 0, to |-> 0] /\ restarts = 0

\* Claude Code appends a line. Only one line is the mark's.
AppendLine ==
    /\ Len(file) < MaxLines
    /\ \E l \in Lines :
          /\ l.k = "m" => ~HasMark
          /\ file' = Append(file, l)
    /\ UNCHANGED <<fgen, rewrites, place, dphase, next, told, wrong, hwm, restarts>>

\* The file is rewritten: new bytes, from empty.
Rewrite ==
    /\ rewrites < Rewrites
    /\ file' = <<>> /\ fgen' = fgen + 1 /\ rewrites' = rewrites + 1
    /\ UNCHANGED <<place, dphase, next, told, wrong, hwm, restarts>>

\* A read whose place would move. An unchunked read larger than the bound is cut, and
\* keeps nothing: it is the same as no read. Mailbox takes the turns it told.
ReadOk ==
    /\ dphase = "idle"
    /\ Read.place # From
    /\ Break = "Unchunked" => Size - From.to <= Chunk
    /\ told' = told \cup {<<fgen, x[1]>> : x \in Read.tells}
    /\ wrong' = (wrong \/ \E x \in Read.tells : ~Right(x[1], x[2]))
    /\ IF Break = "WriteFirst"
         THEN Written(Read.place) /\ UNCHANGED <<dphase, next>>
         ELSE dphase' = "write" /\ next' = Read.place /\ UNCHANGED <<place, hwm>>
    /\ UNCHANGED <<file, fgen, rewrites, restarts>>

\* Mailbox could not store the turns (its store busy): nothing is told, and the place stays.
ReadBusy ==
    /\ dphase = "idle"
    /\ Read.place # From /\ Read.tells # {}
    /\ Break = "Unchunked" => Size - From.to <= Chunk
    /\ IF Break = "WriteFirst"
         THEN Written(Read.place)
         ELSE UNCHANGED <<place, hwm>>
    /\ UNCHANGED <<file, fgen, rewrites, dphase, next, told, wrong, restarts>>

\* The place is written, in its own guard, with no file read under it.
WriteOk ==
    /\ dphase = "write"
    /\ Written(next)
    /\ dphase' = "idle"
    /\ UNCHANGED <<file, fgen, rewrites, next, told, wrong, restarts>>

\* The write met the busy store: the place stays where it was.
WriteBusy ==
    /\ dphase = "write"
    /\ dphase' = "idle"
    /\ UNCHANGED <<file, fgen, rewrites, place, next, told, wrong, hwm, restarts>>

\* Delegates restarts: what was in memory is gone, the stored place stays.
Restart ==
    /\ restarts < Restarts
    /\ restarts' = restarts + 1
    /\ dphase' = "idle"
    /\ place' = IF Break = "PlaceInMemory" THEN Fresh(-1) ELSE place
    /\ UNCHANGED <<file, fgen, rewrites, next, told, wrong, hwm>>

Next == AppendLine \/ Rewrite \/ ReadOk \/ ReadBusy \/ WriteOk \/ WriteBusy \/ Restart

\* A read Mailbox takes, and a write the store takes, come at last, though either may
\* meet a busy store between.
Fairness == SF_vars(ReadOk) /\ SF_vars(WriteOk)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ file \in Seq(Lines) /\ Len(file) <= MaxLines
    /\ fgen \in 0..Rewrites /\ rewrites \in 0..Rewrites /\ restarts \in 0..Restarts
    /\ dphase \in {"idle", "write"}
    /\ place.found \in BOOLEAN /\ place.to \in Nat
    /\ told \subseteq (0..Rewrites) \X (2..MaxLines)
    /\ wrong \in BOOLEAN

\* A turn told holds that turn's lines, each once: none lost at a chunk's end, none twice.
ToldRight == ~wrong

\* The reading never goes back in a file it has read: a restart goes on from where it was.
NoRefold == hwm.gen = fgen => From.to >= hwm.to

\* Every turn of its own a later prompt closed is told, unless the file is rewritten first.
AllTold ==
    \A g \in 0..Rewrites, k \in 2..MaxLines :
        (fgen = g /\ Closed(k)) ~> (<<g, k>> \in told \/ fgen # g)

=============================================================================
