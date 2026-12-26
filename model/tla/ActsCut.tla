------------------------------ MODULE ActsCut ------------------------------
(***************************************************************************)
(* The cut of a part's last life (F-949). A part that restarts closes the  *)
(* claims its last life left open in Acts: their calls ended with it, so   *)
(* no one acts on them or settles them. A busy store may refuse the cut.   *)
(* It is then tried later, when this life may hold claims of its own.      *)
(*                                                                         *)
(* So the cut has a bound: the newest id in the table, read as the part    *)
(* starts, before its first claim. A read does not wait for the store's    *)
(* write lock. The cut takes ids up to the bound only. This is right when  *)
(* each claim gets a greater id than every row before it. A clock would    *)
(* not do: it can be set back.                                             *)
(*                                                                         *)
(* A skipped row (a state seen and not acted on) holds no claim, and a     *)
(* later claim of its state takes over. That claim is a new row, and the   *)
(* skipped one is set aside as a record, its state free.                   *)
(*                                                                         *)
(* Models CodingAgentFramework.Acts (newest/2, interrupt/3 with `upto:`,   *)
(* claim/6 over a skipped row), and the starts of Sessions (`:adopt`, then *)
(* the owed `{:cut, upto}`) and Delegates (`prepared/1`, which makes no    *)
(* claim until its cut is taken: one of the orders here).                  *)
(*                                                                         *)
(* Left abstract: what a claim guards, and that a cut claim is never acted *)
(* on after a restart (Claim.tla); a read of the newest id with no answer, *)
(* after which Sessions takes no cut and the claims stay open until the    *)
(* framework's next start; the actors, since a cut takes one actor's rows. *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_ActsCut_<value>.cfg that TLC must fail.                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    MaxId,      \* rows the table may hold
    MaxLives,   \* the part's lives
    MaxFaults,  \* cuts that meet a busy store
    Break       \* "none", or one of Breaks

Breaks == {
    "none",
    "LateCut",   \* the cut has no bound: a late one closes this life's claims too
    "KeepId",    \* a claim over a skipped row keeps that row's id (before F-949)
    "LateRead",  \* the newest id is read after this life may have claimed
    "AskOnce"    \* a cut that met a busy store is not tried again (Sessions before F-949)
}

ASSUME Break \in Breaks /\ {MaxId, MaxLives, MaxFaults} \subseteq Nat

VARIABLES
    rows,    \* the table, by id: [life, st]; st "skipped", "aside", "claimed", "settled", "cut"
    life,    \* the part's life
    holds,   \* in memory: the ids this life claimed and has not settled
    read,    \* this life read the newest id
    bound,   \* the id it read
    owed,    \* its cut is not taken yet
    faults

vars == <<rows, life, holds, read, bound, owed, faults>>

Ids == DOMAIN rows
With(st) == {i \in Ids : rows[i].st = st}
Row(st) == [life |-> life, st |-> st]

Init ==
    /\ rows = <<>> /\ life = 1 /\ holds = {} /\ read = FALSE /\ bound = 0
    /\ owed = TRUE /\ faults = 0

Restart ==
    /\ life < MaxLives /\ life' = life + 1
    /\ holds' = {} /\ read' = FALSE /\ bound' = 0 /\ owed' = TRUE
    /\ UNCHANGED <<rows, faults>>

Read ==
    /\ ~read /\ read' = TRUE /\ bound' = Len(rows)
    /\ UNCHANGED <<rows, life, holds, owed, faults>>

\* A state seen and not acted on. One such state is enough.
Skip ==
    /\ Len(rows) < MaxId /\ With("skipped") = {}
    /\ rows' = Append(rows, Row("skipped"))
    /\ UNCHANGED <<life, holds, read, bound, owed, faults>>

MayClaim == read \/ Break = "LateRead"

\* A claim of a state with no row.
Claim ==
    /\ MayClaim /\ Len(rows) < MaxId
    /\ rows' = Append(rows, Row("claimed"))
    /\ holds' = holds \cup {Len(rows) + 1}
    /\ UNCHANGED <<life, read, bound, owed, faults>>

\* A claim of the skipped state: that row is set aside, and the claim is a new one.
ClaimSkipped(i) ==
    /\ MayClaim /\ i \in With("skipped")
    /\ IF Break = "KeepId"
       THEN rows' = [rows EXCEPT ![i] = Row("claimed")] /\ holds' = holds \cup {i}
       ELSE /\ Len(rows) < MaxId
            /\ rows' = Append([rows EXCEPT ![i].st = "aside"], Row("claimed"))
            /\ holds' = holds \cup {Len(rows) + 1}
    /\ UNCHANGED <<life, read, bound, owed, faults>>

\* The call ends, and its claim is settled.
Settle(i) ==
    /\ i \in holds /\ holds' = holds \ {i}
    /\ rows' = [rows EXCEPT ![i].st = IF @ = "claimed" THEN "settled" ELSE @]
    /\ UNCHANGED <<life, read, bound, owed, faults>>

CutBusy ==
    /\ read /\ owed /\ faults < MaxFaults /\ faults' = faults + 1
    /\ owed' = (Break # "AskOnce")
    /\ UNCHANGED <<rows, life, holds, read, bound>>

Cut ==
    /\ read /\ owed /\ owed' = FALSE
    /\ rows' = [i \in Ids |->
                  IF rows[i].st = "claimed" /\ (i <= bound \/ Break = "LateCut")
                  THEN [rows[i] EXCEPT !.st = "cut"] ELSE rows[i]]
    /\ UNCHANGED <<life, holds, read, bound, faults>>

Next ==
    \/ Restart \/ Read \/ Skip \/ Claim \/ CutBusy \/ Cut
    \/ \E i \in Ids : ClaimSkipped(i) \/ Settle(i)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Read) /\ WF_vars(Cut) /\ WF_vars(\E i \in Ids : Settle(i))

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ \A i \in Ids : /\ rows[i].life \in 1..MaxLives
                      /\ rows[i].st \in {"skipped", "aside", "claimed", "settled", "cut"}
    /\ Len(rows) <= MaxId /\ life \in 1..MaxLives /\ holds \subseteq Ids
    /\ read \in BOOLEAN /\ bound \in 0..MaxId /\ owed \in BOOLEAN /\ faults \in 0..MaxFaults

\* No claim of this life is cut: while its call runs, its row says so.
LiveKept == \A i \in holds : rows[i] = Row("claimed")

\* The claims of every earlier life are closed in the end.
OldClosed == <>[](\A i \in Ids : rows[i].st = "claimed" => rows[i].life = life)

=============================================================================
