------------------------------ MODULE HoldBusy ------------------------------
(***************************************************************************)
(* Hold.tla's holds on a store another connection may keep busy (F-805).   *)
(* Each of the holder's row writes either is made at once, or, while the  *)
(* store is busy or the row has a write owed before it, is owed: kept in  *)
(* memory, in order, and made later (Repay). The requester never waits on *)
(* the store for an empty response, and a decision waits for its row:     *)
(*                                                                         *)
(*   - Held, busy: the request gets an empty response at once, a pass, and *)
(*     its insert is owed with the row's end, passed. No decider sees a   *)
(*     request whose row is not written.                                   *)
(*   - Asked, busy: the decision is owed (asked), and nothing goes out.    *)
(*     Decides takes only a row that says deciding. The wait is bounded by *)
(*     the deadline: Expires hands out the empty response and drops the   *)
(*     owed decision, and the row's end, expired, is owed in its place.    *)
(*   - Marked, Expires, Passed, busy: the response goes out at once, and  *)
(*     the row's end is owed.                                              *)
(*                                                                         *)
(* What is owed is in memory, so a Cut loses it, and the next start's      *)
(* Settles settles the rows as written: held lost, deciding unknown.       *)
(* Crashes FALSE leaves out every Cut: no busy store ends the holder.     *)
(*                                                                         *)
(* Models Intake's writes of its holds' rows (Intake.Table.insert/5 and    *)
(* move/7) and their owed queue in Intake. Hold.tla is instanced for the  *)
(* steps on a free store, so its configurations and Intake.tla's keep     *)
(* their state counts. Left out: the drain (Hold.tla's alone), and the    *)
(* cap on owed writes, which no run here reaches (each row owes at most  *)
(* three); past the cap a write is dropped, and the code says so.         *)
(*                                                                         *)
(* Fairness: the holder's steps happen while they stay possible, Repay    *)
(* among them. StoreBusy and StoreFree have none, so the store may stay    *)
(* busy for good.                                                          *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_HoldBusy_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS
    Reqs,     \* the requests, by id
    MaxBusy,  \* how many times the store may become busy
    Crashes,  \* whether the holder may die (a Cut)
    Break     \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "CrashOnBusy",   \* a write that meets the busy store ends the holder, as before F-805
    "AllowNoRow",    \* an owed decision goes out before its row says deciding
    "WaitForStore"   \* the deadline waits while a decision is owed
}

ASSUME Break \in Breaks /\ MaxBusy \in Nat /\ Crashes \in BOOLEAN

VARIABLES
    conn, row, marking, out, wrong,   \* Hold.tla's
    owed,    \* in memory: r -> the row's writes not yet made, oldest first
    asked,   \* in memory: the requests whose decision waits for its row to say deciding
    busy,    \* another connection holds the store's write lock
    busies   \* how many times it did

H == INSTANCE Hold WITH draining <- FALSE, Break <- "none"

holdVars == <<conn, row, marking, out, wrong>>
storeVars == <<owed, asked, busy, busies>>
vars == <<holdVars, storeVars>>

\* A write for r is made at once only on a free store with nothing owed for r before it.
Free(r) == ~busy /\ owed[r] = <<>>

\* The row as the holder knows it: its last write, made or owed.
Known(r) == IF owed[r] = <<>> THEN row[r] ELSE owed[r][Len(owed[r])]

Owe(r, to) == owed' = [owed EXCEPT ![r] = Append(@, to)]

\* Owing is the design; under CrashOnBusy a write the store refuses ends the holder instead.
Owes == Break # "CrashOnBusy"

-----------------------------------------------------------------------------

Posts(r) ==
    /\ row[r] = "none" /\ ~conn[r] /\ out[r] = <<>> /\ owed[r] = <<>>
    /\ H!Opens(r, TRUE)
    /\ UNCHANGED storeVars

Held(r) ==
    /\ conn[r] /\ Known(r) = "none"
    /\ \/ Free(r) /\ H!Held(r) /\ UNCHANGED storeVars
       \/ /\ ~Free(r) /\ Owes
          /\ out' = [out EXCEPT ![r] = Append(@, "empty")]
          /\ conn' = [conn EXCEPT ![r] = FALSE]
          /\ Owe(r, "passed")
          /\ UNCHANGED <<row, marking, wrong, asked, busy, busies>>

\* A decision meant for r, which it names.
Asked(r) ==
    /\ Known(r) = "held" /\ r \notin asked
    /\ \/ Free(r) /\ H!Asked(r, r) /\ UNCHANGED storeVars
       \/ /\ ~Free(r) /\ Owes
          /\ asked' = asked \cup {r}
          /\ Owe(r, "deciding")
          /\ UNCHANGED <<holdVars, busy, busies>>

\* Only a row that says deciding: Hold.tla's guard. Under AllowNoRow an owed decision goes out.
Decides(r) ==
    \/ H!Decides(r) /\ UNCHANGED storeVars
    \/ /\ Break = "AllowNoRow" /\ r \in asked /\ conn[r] /\ r \notin marking
       /\ out' = [out EXCEPT ![r] = Append(@, "decision")]
       /\ conn' = [conn EXCEPT ![r] = FALSE]
       /\ marking' = marking \cup {r}
       /\ UNCHANGED <<row, wrong, storeVars>>

Marked(r) ==
    /\ r \in marking
    /\ \/ Free(r) /\ H!Marked(r) /\ UNCHANGED storeVars
       \/ /\ ~Free(r) /\ Owes
          /\ marking' = marking \ {r}
          /\ Owe(r, "answered")
          /\ UNCHANGED <<conn, row, out, wrong, asked, busy, busies>>

\* An empty response to a request held, or whose decision is owed, and its row's end. An
\* owed decision is dropped: its move would find the row no longer held.
Empty(r, end) ==
    /\ conn[r] /\ (Known(r) = "held" \/ r \in asked)
    /\ out' = [out EXCEPT ![r] = Append(@, "empty")]
    /\ conn' = [conn EXCEPT ![r] = FALSE]
    /\ \/ Free(r) /\ row' = [row EXCEPT ![r] = end] /\ UNCHANGED <<owed, asked>>
       \/ /\ ~Free(r) /\ Owes
          /\ owed' = [owed EXCEPT ![r] = Append(SelectSeq(@, LAMBDA w : w # "deciding"), end)]
          /\ asked' = asked \ {r}
          /\ UNCHANGED row
    /\ UNCHANGED <<marking, wrong, busy, busies>>

Expires(r) == (r \notin asked \/ Break # "WaitForStore") /\ Empty(r, "expired")

Passed(r) == r \notin asked /\ Empty(r, "passed")

\* The oldest owed write of r, once the store is free.
Repay(r) ==
    /\ ~busy /\ owed[r] # <<>>
    /\ row' = [row EXCEPT ![r] = Head(owed[r])]
    /\ owed' = [owed EXCEPT ![r] = Tail(@)]
    /\ asked' = IF Head(owed[r]) = "deciding" THEN asked \ {r} ELSE asked
    /\ UNCHANGED <<conn, marking, out, wrong, busy, busies>>

\* The next start's settle, of rows written: what was owed went with the holder.
Settles(r) == Free(r) /\ H!Settles(r) /\ UNCHANGED storeVars

Lose(R) ==
    /\ H!Cut(R)
    /\ owed' = [r \in Reqs |-> IF r \in R THEN <<>> ELSE owed[r]]
    /\ asked' = asked \ R
    /\ UNCHANGED <<busy, busies>>

Cut(R) == Crashes /\ Lose(R)

\* Before F-805: a write that meets the busy store raises, and the holder dies with every hold.
BusyCrash == Break = "CrashOnBusy" /\ busy /\ (\E r \in Reqs : conn[r]) /\ Lose(Reqs)

StoreBusy ==
    /\ ~busy /\ busies < MaxBusy
    /\ busy' = TRUE /\ busies' = busies + 1
    /\ UNCHANGED <<holdVars, owed, asked>>

StoreFree == busy /\ busy' = FALSE /\ UNCHANGED <<holdVars, owed, asked, busies>>

-----------------------------------------------------------------------------

Init ==
    /\ H!Init
    /\ owed = [r \in Reqs |-> <<>>] /\ asked = {}
    /\ busy = FALSE /\ busies = 0

Next ==
    \/ \E r \in Reqs : \/ Posts(r) \/ Held(r) \/ Asked(r) \/ Decides(r) \/ Marked(r)
                       \/ Expires(r) \/ Passed(r) \/ Repay(r) \/ Settles(r) \/ Cut({r})
    \/ Cut(Reqs) \/ BusyCrash \/ StoreBusy \/ StoreFree

Fairness ==
    \A r \in Reqs : /\ WF_vars(Held(r)) /\ WF_vars(Decides(r)) /\ WF_vars(Marked(r))
                    /\ WF_vars(Expires(r)) /\ WF_vars(Repay(r)) /\ WF_vars(Settles(r))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ H!TypeOK
    /\ \A r \in Reqs : \A i \in 1..Len(owed[r]) : owed[r][i] \in H!Rows
    /\ asked \subseteq Reqs /\ busy \in BOOLEAN /\ busies \in 0..MaxBusy

OneResponse == H!OneResponse
LateDropped == H!LateDropped
AnsweredWasSent == H!AnsweredWasSent
PassedWasSent == H!PassedWasSent

\* Hold.tla's Decides, kept on a busy store: a decision goes out only once its row says
\* deciding, so a cut after it settles the row unknown, never lost.
DecisionHadRow ==
    \A r \in Reqs : out[r] # <<>> /\ out[r][1] = "decision" =>
                        row[r] \in {"deciding", "answered", "unknown"}

\* With no crash, every request gets its response, though the store stays busy for good.
Answered == \A r \in Reqs : conn[r] ~> out[r] # <<>>

\* With crashes, every request still closes.
Closes == \A r \in Reqs : conn[r] ~> ~conn[r]

=============================================================================
