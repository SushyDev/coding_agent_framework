------------------------------ MODULE HoldBusy ------------------------------
(***************************************************************************)
(* Hold.tla's holds on a store another connection may keep busy (F-805).   *)
(* Each of the holder's row writes either is made at once, or, while the  *)
(* store is busy or the row has a write owed before it, is owed: kept in  *)
(* memory, in order, and made later (Repay). No request waits on the      *)
(* store past its own deadline:                                            *)
(*                                                                         *)
(*   - Held, busy, a tool's request (Tools): the post is owed whole and    *)
(*     waits, since its hook is where the app's policy may deny the call. *)
(*     Its deadline, counted from its receipt, bounds the wait: then it    *)
(*     gets the empty response, the call goes unjudged, and its row's end, *)
(*     expired, is owed.                                                   *)
(*   - Held, busy, any other request (a prompt, a Stop, a waiter): the     *)
(*     empty response at once, a pass, and its insert owed as passed.      *)
(*     No decider sees a request whose row is not written.                 *)
(*   - Asked, busy: the decision is owed (asked), and nothing goes out.    *)
(*     Decides takes only a row that says deciding. The deadline bounds    *)
(*     the wait: an owed deny goes out as the deny, and its row's end,     *)
(*     answered, is owed; an owed allow is dropped, the request gets the  *)
(*     empty response, and expired is owed. So an allow never goes out     *)
(*     before its row says deciding (DecisionHadRow); a deny may, since   *)
(*     the call it stops never runs.                                       *)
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
    Tools,    \* the requests a tool call's hook makes: a subset of Reqs
    MaxBusy,  \* how many times the store may become busy
    Crashes,  \* whether the holder may die (a Cut)
    Break     \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "CrashOnBusy",     \* a write that meets the busy store ends the holder, as before F-805
    "AllowNoRow",      \* an owed decision goes out before its row says deciding
    "WaitForStore",    \* the deadline waits while a decision is owed
    "BusyPassesTool",  \* a tool's request is passed at once, as any other, when its insert is busy
    "DenyDropped"      \* an owed deny becomes an empty response at the deadline
}

ASSUME Break \in Breaks /\ Tools \subseteq Reqs /\ MaxBusy \in Nat /\ Crashes \in BOOLEAN

Verdicts == {"allow", "deny"}

VARIABLES
    conn, row, marking, out, wrong,   \* Hold.tla's
    owed,     \* in memory: r -> the row's writes not yet made, oldest first
    posting,  \* in memory: the tools' requests whose insert waits for the store
    asked,    \* in memory: the requests whose decision waits for its row to say deciding
    denies,   \* ghost: the requests the decider denied while open (a later deny is dropped)
    busy,     \* another connection holds the store's write lock
    busies    \* how many times it did

H == INSTANCE Hold WITH draining <- FALSE, Break <- "none"

holdVars == <<conn, row, marking, out, wrong>>
storeVars == <<owed, posting, asked, denies, busy, busies>>
vars == <<holdVars, storeVars>>

\* A write for r is made at once only on a free store with nothing owed for r before it.
Free(r) == ~busy /\ owed[r] = <<>>

\* The row as the holder knows it: its last write, made or owed.
Known(r) == IF owed[r] = <<>> THEN row[r] ELSE owed[r][Len(owed[r])]

Owe(r, to) == owed' = [owed EXCEPT ![r] = Append(@, to)]

\* Owing is the design; under CrashOnBusy a write the store refuses ends the holder instead.
Owes == Break # "CrashOnBusy"

\* Whether a busy insert makes r's request wait for the store, or passes it at once.
Waits(r) == r \in Tools /\ Break # "BusyPassesTool"

-----------------------------------------------------------------------------

Posts(r) ==
    /\ row[r] = "none" /\ ~conn[r] /\ out[r] = <<>> /\ owed[r] = <<>>
    /\ H!Opens(r, TRUE)
    /\ UNCHANGED storeVars

Held(r) ==
    /\ conn[r] /\ Known(r) = "none" /\ r \notin posting
    /\ \/ Free(r) /\ H!Held(r) /\ UNCHANGED storeVars
       \/ /\ ~Free(r) /\ Owes /\ Waits(r)
          /\ posting' = posting \cup {r}
          /\ UNCHANGED <<holdVars, owed, asked, denies, busy, busies>>
       \/ /\ ~Free(r) /\ Owes /\ ~Waits(r)
          /\ out' = [out EXCEPT ![r] = Append(@, "empty")]
          /\ conn' = [conn EXCEPT ![r] = FALSE]
          /\ Owe(r, "passed")
          /\ UNCHANGED <<row, marking, wrong, posting, asked, denies, busy, busies>>

\* A decision meant for r, which it names.
Asked(r, v) ==
    /\ Known(r) = "held" /\ r \notin asked
    /\ denies' = IF v = "deny" /\ conn[r] THEN denies \cup {r} ELSE denies
    /\ \/ Free(r) /\ H!Asked(r, r) /\ UNCHANGED <<owed, posting, asked, busy, busies>>
       \/ /\ ~Free(r) /\ Owes
          /\ asked' = asked \cup {r}
          /\ Owe(r, "deciding")
          /\ UNCHANGED <<holdVars, posting, busy, busies>>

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
          /\ UNCHANGED <<conn, row, out, wrong, posting, asked, denies, busy, busies>>

\* A response `res` to a request held, waiting for its insert, or whose decision is owed,
\* and its row's end. An owed decision is dropped: its move would find the row no longer held.
Ends(r, res, end) ==
    /\ conn[r] /\ (Known(r) = "held" \/ r \in posting \cup asked)
    /\ out' = [out EXCEPT ![r] = Append(@, res)]
    /\ conn' = [conn EXCEPT ![r] = FALSE]
    /\ \/ Free(r) /\ row' = [row EXCEPT ![r] = end] /\ UNCHANGED <<owed, asked>>
       \/ /\ ~Free(r) /\ Owes
          /\ owed' = [owed EXCEPT ![r] = Append(SelectSeq(@, LAMBDA w : w # "deciding"), end)]
          /\ asked' = asked \ {r}
          /\ UNCHANGED row
    /\ posting' = posting \ {r}
    /\ UNCHANGED <<marking, wrong, denies, busy, busies>>

\* The deadline. An owed deny goes out as the deny (under DenyDropped, as an empty response);
\* anything else gets the empty response.
Expires(r) ==
    /\ r \notin asked \/ Break # "WaitForStore"
    /\ IF r \in asked \cap denies /\ Break # "DenyDropped"
       THEN Ends(r, "decision", "answered")
       ELSE Ends(r, "empty", "expired")

\* The decider passes a request it saw: its row was held.
Passed(r) == r \notin posting \cup asked /\ Ends(r, "empty", "passed")

\* The oldest owed write of r, or the insert a tool's request waits for, once the store is free.
Repay(r) ==
    /\ ~busy
    /\ \/ /\ owed[r] # <<>>
          /\ row' = [row EXCEPT ![r] = Head(owed[r])]
          /\ owed' = [owed EXCEPT ![r] = Tail(@)]
          /\ asked' = IF Head(owed[r]) = "deciding" THEN asked \ {r} ELSE asked
          /\ UNCHANGED <<conn, marking, out, wrong, posting, denies, busy, busies>>
       \/ /\ r \in posting
          /\ H!Held(r)
          /\ posting' = posting \ {r}
          /\ UNCHANGED <<owed, asked, denies, busy, busies>>

\* The next start's settle, of rows written: what was owed went with the holder.
Settles(r) == Free(r) /\ H!Settles(r) /\ UNCHANGED storeVars

Lose(R) ==
    /\ H!Cut(R)
    /\ owed' = [r \in Reqs |-> IF r \in R THEN <<>> ELSE owed[r]]
    /\ posting' = posting \ R
    /\ asked' = asked \ R
    /\ UNCHANGED <<denies, busy, busies>>

Cut(R) == Crashes /\ Lose(R)

\* Before F-805: a write that meets the busy store raises, and the holder dies with every hold.
BusyCrash == Break = "CrashOnBusy" /\ busy /\ (\E r \in Reqs : conn[r]) /\ Lose(Reqs)

StoreBusy ==
    /\ ~busy /\ busies < MaxBusy
    /\ busy' = TRUE /\ busies' = busies + 1
    /\ UNCHANGED <<holdVars, owed, posting, asked, denies>>

StoreFree == busy /\ busy' = FALSE /\ UNCHANGED <<holdVars, owed, posting, asked, denies, busies>>

-----------------------------------------------------------------------------

Init ==
    /\ H!Init
    /\ owed = [r \in Reqs |-> <<>>] /\ posting = {} /\ asked = {} /\ denies = {}
    /\ busy = FALSE /\ busies = 0

Next ==
    \/ \E r \in Reqs : \/ Posts(r) \/ Held(r) \/ Decides(r) \/ Marked(r) \/ Expires(r)
                       \/ Passed(r) \/ Repay(r) \/ Settles(r) \/ Cut({r})
                       \/ \E v \in Verdicts : Asked(r, v)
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
    /\ posting \subseteq Tools /\ asked \subseteq Reqs /\ denies \subseteq Reqs
    /\ busy \in BOOLEAN /\ busies \in 0..MaxBusy

OneResponse == H!OneResponse
LateDropped == H!LateDropped
AnsweredWasSent == H!AnsweredWasSent
PassedWasSent == H!PassedWasSent

\* Hold.tla's Decides, kept on a busy store for allows: an allow goes out only once its row
\* says deciding, so a cut after it settles the row unknown, never lost. A deny may go out at
\* its deadline before that: the call it stops never runs.
DecisionHadRow ==
    \A r \in Reqs \ denies : out[r] # <<>> /\ out[r][1] = "decision" =>
                                 row[r] \in {"deciding", "answered", "unknown"}

\* A deny given to an open request reaches it as the deny, or not at all (a cut), never as an
\* empty response. One given after a cut, to a row still held, is Hold.tla's late decision.
DenyKept == \A r \in denies : \A i \in 1..Len(out[r]) : out[r][i] = "decision"

\* A tool's request is passed only by its decider, which saw its row held: a busy store never
\* passes it. At its deadline it ends expired, which says the call went unjudged.
DeciderPasses ==
    \A r \in Tools : row[r] = "none" => \A i \in 1..Len(owed[r]) : owed[r][i] # "passed"

\* With no crash, every request gets its response, though the store stays busy for good.
Answered == \A r \in Reqs : conn[r] ~> out[r] # <<>>

\* With crashes, every request still closes.
Closes == \A r \in Reqs : conn[r] ~> ~conn[r]

=============================================================================
