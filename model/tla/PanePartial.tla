----------------------------- MODULE PanePartial -----------------------------
(***************************************************************************)
(* An agent's text as Claude Code writes it, read from its pane while     *)
(* someone watches the session (F-751). Each read takes the transcript    *)
(* first, then the screen, and sends at most one event: a partial of the  *)
(* message being written, an unreadable screen, or a final once the       *)
(* message is in the transcript. Events are derived, never stored.        *)
(*                                                                         *)
(* A partial names its message by its place among its turn's text         *)
(* messages (`index`), never by its text: a text the transcript does not  *)
(* hold yet has no uuid. The screen's last block is the text of the       *)
(* message at `index`, the turn's first with no final, only when (a) the  *)
(* transcript did not grow across the screen's read, and (b) since that   *)
(* message's place opened (the watch's first read, the last final, a new  *)
(* turn) the reader read a block that is no message: the prompt's echo or *)
(* a tool call (`fresh`). Text drawn after such a block is new. A message *)
(* written whole between two reads therefore gets only its final.         *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework:                          *)
(*   Screen.Partial  read/3, the pure reading of the last block;           *)
(*   PanePartial     step/3, run on each read of a watched pane (F-750's   *)
(*                   reader): the transcript's turn, the screen, the event. *)
(*                                                                         *)
(* Left abstract: the text itself (a message grows to MaxLen steps); the   *)
(* read's rate (F-750 bounds it); several subscribers (each gets the same *)
(* events); a tool call's output, which is one block. The screen may lag  *)
(* the transcript: a prompt's echo and a tool call's line are drawn in    *)
(* steps of their own, before or after their transcript lines; a message  *)
(* is drawn before its line is written. A read in flight may end after an *)
(* unwatch. A transcript that changes under a watch (another path, or a   *)
(* file shorter than the reader's place) is an unwatch and a watch:       *)
(* PaneWatch starts its PanePartial again, its seq kept.                   *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_PanePartial_<value>.cfg that TLC must fail:                 *)
(*   NoRecheck      a screen read counts though the transcript grew       *)
(*                  across it: a new turn's text goes out under the old   *)
(*                  turn (PartialTrue);                                    *)
(*   NoFresh        any text may be the message: one already whole, still *)
(*                  the screen's last block, goes out as the next one     *)
(*                  (PartialTrue);                                         *)
(*   AfterUnwatch   a read that ends after the unwatch sends (OnlyWatched);*)
(*   SeqPerWatch    a watch starts seq again (SeqRises);                   *)
(*   NoNilFinal     a message the turn ended before the transcript held   *)
(*                  it never gets its final (PartialEnds).                 *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    MaxTurns,    \* turns of the session
    MaxMsgs,     \* text messages a turn writes at most
    MaxLen,      \* steps a message grows by on the screen
    MaxGarbles,  \* times the screen turns unreadable
    MaxWatches,  \* watches of the session
    Break        \* "none", or the bug checked

Turns == 1..MaxTurns
Idx == 0..(MaxMsgs - 1)
Ids == Turns \X Idx
NoId == <<0, 0>>
Blank == [kind |-> "none", id |-> NoId, len |-> 0]
Snap0 == [turn |-> 0, written |-> [t \in Turns |-> 0], ended |-> [t \in Turns |-> FALSE],
          bytes |-> 0]

VARIABLES
    \* Claude Code: its transcript, and its screen's last block above the box.
    turn,        \* the current turn, 0 before the first prompt
    written,     \* each turn's text messages in the transcript
    ended,       \* each turn's end is in the transcript
    open,        \* the current turn's last transcript line is its prompt or a tool call
    live,        \* a message is being written on the screen and is not in the transcript
    bytes,       \* the transcript's lines, for the recheck
    truth,       \* the last block as drawn: [kind, id, len]
    garbled,     \* the screen reads unreadable
    garbles,
    \* The reader of one agent.
    watched,
    watches,
    phase,       \* "idle", or "screen" once its transcript read is taken
    snap,        \* that transcript read
    rTurn,       \* the turn it sends for; 0 until a watch's first read
    nextFinal,   \* rTurn's first message with no final sent
    partialOpen, \* a partial went out for nextFinal
    fresh,       \* it read a block that is no message since its last final
    last,        \* its last event in seqTurn, to send only a change
    seq, seqTurn,
    ghost        \* what the events did: [partialed, finalled, top, bad]

world == <<turn, written, ended, open, live, bytes, truth, garbled, garbles>>
reader == <<watched, watches, phase, snap, rTurn, nextFinal, partialOpen, fresh, last, seq,
            seqTurn, ghost>>
vars == <<world, reader>>

\* What a screen read gives.
Shown == IF garbled THEN [kind |-> "unreadable", id |-> NoId, len |-> 0] ELSE truth

\* The id of the message being written now.
Writing == <<turn, written[turn]>>

-----------------------------------------------------------------------------

Init ==
    /\ turn = 0
    /\ written = [t \in Turns |-> 0]
    /\ ended = [t \in Turns |-> FALSE]
    /\ open = FALSE
    /\ live = FALSE
    /\ bytes = 0
    /\ truth = Blank
    /\ garbled = FALSE
    /\ garbles = 0
    /\ watched = FALSE
    /\ watches = 0
    /\ phase = "idle"
    /\ snap = Snap0
    /\ rTurn = 0
    /\ nextFinal = 0
    /\ partialOpen = FALSE
    /\ fresh = FALSE
    /\ last = <<"none", 0, 0>>
    /\ seq = 0
    /\ seqTurn = 0
    /\ ghost = [partialed |-> {}, finalled |-> {}, top |-> <<0, 0>>, bad |-> {}]

\* ---- Claude Code ----

\* A prompt is written; its echo is drawn in a step of its own (Echo).
Prompt ==
    /\ turn < MaxTurns
    /\ IF turn = 0 THEN TRUE ELSE ended[turn]
    /\ turn' = turn + 1
    /\ open' = TRUE
    /\ bytes' = bytes + 1
    /\ UNCHANGED <<written, ended, live, truth, garbled, garbles>>

Echo ==
    /\ turn >= 1
    /\ truth.kind = "text" /\ truth.id[1] < turn
    /\ truth' = Blank
    /\ UNCHANGED <<turn, written, ended, open, live, bytes, garbled, garbles>>

\* A message begins on the screen, after its turn's prompt or a tool call's result.
Start ==
    /\ turn >= 1 /\ ~ended[turn] /\ open /\ ~live
    /\ written[turn] < MaxMsgs
    /\ live' = TRUE
    /\ truth' = [kind |-> "text", id |-> Writing, len |-> 1]
    /\ UNCHANGED <<turn, written, ended, open, bytes, garbled, garbles>>

Grow ==
    /\ live /\ truth.id = Writing /\ truth.len < MaxLen
    /\ truth' = [truth EXCEPT !.len = @ + 1]
    /\ UNCHANGED <<turn, written, ended, open, live, bytes, garbled, garbles>>

\* The message is whole: its line is in the transcript. Its text stays on the screen.
Write ==
    /\ live
    /\ written' = [written EXCEPT ![turn] = @ + 1]
    /\ open' = FALSE
    /\ live' = FALSE
    /\ bytes' = bytes + 1
    /\ UNCHANGED <<turn, ended, truth, garbled, garbles>>

\* A tool call's line, and its block on the screen, each in a step of its own.
ToolWritten ==
    /\ turn >= 1 /\ ~ended[turn] /\ ~live /\ ~open
    /\ open' = TRUE
    /\ bytes' = bytes + 1
    /\ UNCHANGED <<turn, written, ended, live, truth, garbled, garbles>>

ToolDrawn ==
    /\ turn >= 1 /\ ~ended[turn] /\ ~live /\ truth.kind # "tool"
    /\ truth' = [kind |-> "tool", id |-> NoId, len |-> 0]
    /\ UNCHANGED <<turn, written, ended, open, live, bytes, garbled, garbles>>

\* The turn ends; a message still being written was cut (an interrupt) and is in no line.
End ==
    /\ turn >= 1 /\ ~ended[turn]
    /\ ended' = [ended EXCEPT ![turn] = TRUE]
    /\ live' = FALSE
    /\ bytes' = bytes + 1
    /\ UNCHANGED <<turn, written, open, truth, garbled, garbles>>

Garble ==
    /\ ~garbled /\ garbles < MaxGarbles
    /\ garbled' = TRUE
    /\ garbles' = garbles + 1
    /\ UNCHANGED <<turn, written, ended, open, live, bytes, truth>>

Mend ==
    /\ garbled
    /\ garbled' = FALSE
    /\ UNCHANGED <<turn, written, ended, open, live, bytes, truth, garbles>>

\* ---- The reader ----

\* A watch starts with no turn: its first read takes one. seq goes on within a turn.
Watch ==
    /\ ~watched /\ watches < MaxWatches
    /\ watched' = TRUE
    /\ watches' = watches + 1
    /\ rTurn' = 0
    /\ partialOpen' = FALSE
    /\ fresh' = FALSE
    /\ last' = <<"none", 0, 0>>
    /\ seq' = IF Break = "SeqPerWatch" THEN 0 ELSE seq
    /\ UNCHANGED <<world, phase, snap, nextFinal, seqTurn, ghost>>

\* A read in flight goes on.
Unwatch ==
    /\ watched
    /\ watched' = FALSE
    /\ UNCHANGED <<world, watches, phase, snap, rTurn, nextFinal, partialOpen, fresh, last, seq,
                   seqTurn, ghost>>

Snap ==
    /\ watched /\ phase = "idle"
    /\ phase' = "screen"
    /\ snap' = [turn |-> turn, written |-> written, ended |-> ended, bytes |-> bytes]
    /\ UNCHANGED <<world, watched, watches, rTurn, nextFinal, partialOpen, fresh, last, seq,
                   seqTurn, ghost>>

\* A block that is no message, read whole: the prompt's echo or a tool call. Text drawn after
\* one is a new message.
Past == Shown.kind \in {"none", "tool"}

Checks == {"PartialTrue", "NeverEmpty", "OnlyWatched", "SeqRises", "FinalOnce", "FinalLast",
           "FinalTrue"}

\* One event of turn t: seq rises within t, and starts at 1 in a new turn. The ghost keeps
\* what the checks need, and the name of each check this event breaks.
Send(t, i, kind, len, uuid) ==
    LET s == IF seqTurn = t THEN seq + 1 ELSE 1
        id == <<t, i>>
        broken(c) ==
            CASE c = "PartialTrue" ->
                   kind = "partial"
                   /\ ~(Shown.kind = "text" /\ Shown.id = id /\ Shown.len >= len)
              [] c = "NeverEmpty" -> kind = "partial" /\ len < 1
              [] c = "OnlyWatched" -> ~watched
              [] c = "SeqRises" -> ghost.top[1] = t /\ s <= ghost.top[2]
              [] c = "FinalOnce" -> kind = "final" /\ id \in ghost.finalled
              [] c = "FinalLast" -> kind = "partial" /\ id \in ghost.finalled
              [] c = "FinalTrue" ->
                   kind = "final"
                   /\ ~(IF uuid = "uuid" THEN i < written[t]
                        ELSE ended[t] /\ written[t] = i)
    IN /\ seq' = s
       /\ seqTurn' = t
       /\ last' = <<kind, i, len>>
       /\ ghost' = [partialed |-> IF kind = "partial" THEN ghost.partialed \cup {id}
                                  ELSE ghost.partialed,
                    finalled |-> IF kind = "final" THEN ghost.finalled \cup {id}
                                 ELSE ghost.finalled,
                    top |-> <<t, s>>,
                    bad |-> ghost.bad \cup {c \in Checks : broken(c)}]

\* The screen's read, and what it sends.
Look ==
    /\ phase = "screen"
    /\ phase' = "idle"
    /\ snap' = Snap0
    /\ UNCHANGED <<world, watched, watches>>
    /\ CASE ~watched /\ Break # "AfterUnwatch" ->
              UNCHANGED <<rTurn, nextFinal, partialOpen, fresh, last, seq, seqTurn, ghost>>
         [] bytes # snap.bytes /\ Break # "NoRecheck" ->
              UNCHANGED <<rTurn, nextFinal, partialOpen, fresh, last, seq, seqTurn, ghost>>
         \* The watch's first read: its turn, and the messages already whole are not sent.
         [] rTurn = 0 ->
              /\ rTurn' = snap.turn
              /\ nextFinal' = IF snap.turn = 0 THEN 0 ELSE snap.written[snap.turn]
              /\ fresh' = Past
              /\ UNCHANGED <<partialOpen, last, seq, seqTurn, ghost>>
         [] nextFinal < snap.written[rTurn] ->
              /\ Send(rTurn, nextFinal, "final", 0, "uuid")
              /\ nextFinal' = nextFinal + 1
              /\ partialOpen' = FALSE
              /\ fresh' = Past
              /\ UNCHANGED rTurn
         [] partialOpen /\ (snap.ended[rTurn] \/ snap.turn > rTurn) /\ Break # "NoNilFinal" ->
              /\ Send(rTurn, nextFinal, "final", 0, "nil")
              /\ partialOpen' = FALSE
              /\ fresh' = Past
              /\ UNCHANGED <<rTurn, nextFinal>>
         [] snap.turn > rTurn ->
              /\ rTurn' = snap.turn
              /\ nextFinal' = 0
              /\ partialOpen' = FALSE
              /\ fresh' = Past
              /\ UNCHANGED <<last, seq, seqTurn, ghost>>
         [] Shown.kind = "unreadable" /\ last[1] # "unreadable" ->
              /\ Send(rTurn, nextFinal, "unreadable", 0, "nil")
              /\ UNCHANGED <<rTurn, nextFinal, partialOpen, fresh>>
         [] Shown.kind = "text" /\ ~snap.ended[rTurn]
            /\ (fresh \/ partialOpen \/ Break = "NoFresh")
            /\ last # <<"partial", nextFinal, Shown.len>> ->
              /\ Send(rTurn, nextFinal, "partial", Shown.len, "nil")
              /\ partialOpen' = TRUE
              /\ UNCHANGED <<rTurn, nextFinal, fresh>>
         [] OTHER ->
              /\ fresh' = (fresh \/ Past)
              /\ UNCHANGED <<rTurn, nextFinal, partialOpen, last, seq, seqTurn, ghost>>

ClaudeCode ==
    /\ \/ Prompt \/ Echo \/ Start \/ Grow \/ Write \/ ToolWritten \/ ToolDrawn \/ End
       \/ Garble \/ Mend
    /\ UNCHANGED reader

Next ==
    \/ ClaudeCode
    \/ Watch \/ Unwatch \/ Snap \/ Look

\* The reader reads while watched, and Claude Code ends what it writes.
Spec == Init /\ [][Next]_vars /\ WF_vars(Snap) /\ WF_vars(Look)
            /\ WF_vars((Write \/ End) /\ UNCHANGED reader)

-----------------------------------------------------------------------------

TypeOK ==
    /\ turn \in 0..MaxTurns
    /\ written \in [Turns -> 0..MaxMsgs]
    /\ ended \in [Turns -> BOOLEAN]
    /\ {open, live, garbled, watched, partialOpen, fresh} \subseteq BOOLEAN
    /\ truth.kind \in {"none", "text", "tool"}
    /\ phase \in {"idle", "screen"}
    /\ rTurn \in 0..MaxTurns
    /\ nextFinal \in 0..MaxMsgs
    /\ ghost.partialed \subseteq Turns \X (0..MaxMsgs)
    /\ ghost.finalled \subseteq Turns \X (0..MaxMsgs)
    /\ ghost.bad \subseteq Checks

\* A partial is the text on the screen of the message it names, never another's.
PartialTrue == "PartialTrue" \notin ghost.bad

\* A partial has text: an unreadable screen is its own event.
NeverEmpty == "NeverEmpty" \notin ghost.bad

OnlyWatched == "OnlyWatched" \notin ghost.bad

\* seq rises within a turn, in the order the events go out, across watches too.
SeqRises == "SeqRises" \notin ghost.bad

FinalOnce == "FinalOnce" \notin ghost.bad

\* No partial of a message goes out after its final.
FinalLast == "FinalLast" \notin ghost.bad

\* A final's uuid is its message's line; a final with none is a message its turn ended
\* without writing.
FinalTrue == "FinalTrue" \notin ghost.bad

\* Every message with a partial gets its final while the watch lasts.
PartialEnds ==
    \A id \in Ids : (id \in ghost.partialed) ~> (id \in ghost.finalled \/ ~watched)

=============================================================================
