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
(* F-851: the holder is one process, and one of its steps can hold it     *)
(* long. A try that meets the busy store waits the store's busy bound,    *)
(* 2 s; a slow write, a prune or another row's repay take time too. Stall *)
(* and StallEnds are such a step, from any cause; meanwhile the holder    *)
(* reads nothing. The deadline is a timer (Deadline), read by the holder  *)
(* once it is free (Expires). The plug has a bound of its own, the        *)
(* deadline plus a margin, in case the holder stops answering. For a      *)
(* request in Short (a margin of 1.5 s: PreToolUse, PostToolUse,          *)
(* SessionStart) a stall can outlast the margin, so the plug may end the  *)
(* request first (PlugBound). For the others (5 s) the margin covers a    *)
(* stall: a holder that met the busy store skips the store for one repay *)
(* interval, and reads its queue then.                                     *)
(*                                                                         *)
(* The decider's answer is a message (Answers) the holder reads later      *)
(* (Asked). One sent before the deadline is read before the deadline's   *)
(* timer, which comes after it in the holder's queue; one sent after it   *)
(* is never read, since the deadline ends the request first. A deny the   *)
(* decider gives before the deadline goes to the plug too, which keeps it *)
(* (kept), so the plug's own bound ends in that deny, not in the empty    *)
(* response. The decider's process reads the clock and sends both in one *)
(* step. What the holder sends to a request the plug already ended goes  *)
(* nowhere (gone); its row still ends by the holder's steps.               *)
(*                                                                         *)
(* What is owed is in memory, so a Cut loses it, and the next start's      *)
(* Settles settles the rows as written: held lost, deciding unknown. A    *)
(* plug that reads its holder's end sends its kept deny, so a row that    *)
(* settles lost may have had its deny go out: lost says its holder ended *)
(* before it wrote the row's end, not that no response went out.          *)
(* Crashes FALSE leaves out every Cut: no busy store ends the holder.     *)
(*                                                                         *)
(* Models Intake's writes of its holds' rows (Intake.Table.insert/5 and    *)
(* move/7) and their owed queue in Intake, the callback's process Intake  *)
(* starts for a tool call, and the plug's wait in Intake.Plug. Hold.tla   *)
(* is instanced for the steps on a free store. Left out: the drain        *)
(* (Hold.tla's alone), and the cap on owed writes, which no run here      *)
(* reaches (each row owes at most three); past the cap a write is         *)
(* dropped, and the code says so.                                          *)
(*                                                                         *)
(* Fairness: the holder's steps happen while they stay possible, Repay    *)
(* and a stall's end among them, and each deadline's timer fires.         *)
(* StoreBusy and StoreFree have none, so the store may stay busy for      *)
(* good. PlugBound has none: it is a race with the holder.                 *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_HoldBusy_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS
    Reqs,      \* the requests, by id
    Tools,     \* the requests a tool call's hook makes: a subset of Reqs
    Short,     \* the requests whose plug's margin a stall can outlast: a subset of Reqs
    MaxBusy,   \* how many times the store may become busy
    MaxStalls, \* how many times one step may hold the holder long
    Crashes,   \* whether the holder may die (a Cut)
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "CrashOnBusy",     \* a write that meets the busy store ends the holder, as before F-805
    "AllowNoRow",      \* an owed decision goes out before its row says deciding
    "WaitForStore",    \* the deadline waits while a decision is owed
    "BusyPassesTool",  \* a tool's request is passed at once, as any other, when its insert is busy
    "DenyDropped",     \* an owed deny becomes an empty response at the deadline
    "PlugEmpty",       \* the plug keeps no deny: its bound is the empty response, as before F-851
    "KeptAtRead",      \* the holder, not the decider's process, gives the plug the deny it reads
    "KeptLate",        \* the plug keeps a deny the decider gave after the deadline
    "DownEmpty"        \* a plug whose holder ended sends the empty response, its deny kept
}

ASSUME /\ Break \in Breaks /\ Tools \subseteq Reqs /\ Short \subseteq Reqs
       /\ MaxBusy \in Nat /\ MaxStalls \in Nat /\ Crashes \in BOOLEAN

Verdicts == {"allow", "deny"}

VARIABLES
    conn, row, marking, out, wrong,   \* Hold.tla's
    owed,     \* in memory: r -> the row's writes not yet made, oldest first
    posting,  \* in memory: the tools' requests whose insert waits for the store
    asked,    \* in memory: the requests whose decision waits for its row to say deciding
    denies,   \* ghost: the requests the decider denied while open, before the deadline
    busy,     \* another connection holds the store's write lock
    busies,   \* how many times it did
    due,      \* the requests whose deadline's timer fired; the holder reads it when free
    answer,   \* r -> the decider's answer: "none", a verdict not read yet, or "read"
    early,    \* the requests whose decider answered before the deadline
    kept,     \* the plug's: the requests whose plug keeps the decider's deny
    gone,     \* the requests the plug ended at its own bound
    stalled,  \* one step holds the holder, which reads nothing meanwhile
    stalls    \* how many times one did

H == INSTANCE Hold WITH draining <- FALSE, Break <- "none"

holdVars == <<conn, row, marking, out, wrong>>
storeVars == <<owed, posting, asked, denies, busy, busies>>
plugVars == <<due, answer, early, kept, gone, stalled, stalls>>
vars == <<holdVars, storeVars, plugVars>>

\* A write for r is made at once only on a free store with nothing owed for r before it.
Free(r) == ~busy /\ owed[r] = <<>>

\* The row as the holder knows it: its last write, made or owed.
Known(r) == IF owed[r] = <<>> THEN row[r] ELSE owed[r][Len(owed[r])]

Owe(r, to) == owed' = [owed EXCEPT ![r] = Append(@, to)]

\* Owing is the design; under CrashOnBusy a write the store refuses ends the holder instead.
Owes == Break # "CrashOnBusy"

\* Whether a busy insert makes r's request wait for the store, or passes it at once.
Waits(r) == r \in Tools /\ Break # "BusyPassesTool"

\* A response the holder hands r's request. None reaches a request the plug ended.
Send(r, res) == out' = IF r \in gone THEN out ELSE [out EXCEPT ![r] = Append(@, res)]

\* An answer the holder reads before the deadline's timer: one sent before it fired.
Readable(r) == r \notin due \/ r \in early

KeepsAtAnswer == Break \notin {"PlugEmpty", "KeptAtRead"}

-----------------------------------------------------------------------------

Posts(r) ==
    /\ row[r] = "none" /\ ~conn[r] /\ out[r] = <<>> /\ owed[r] = <<>>
    /\ H!Opens(r, TRUE)
    /\ UNCHANGED <<storeVars, plugVars>>

Held(r) ==
    /\ ~stalled /\ conn[r] /\ Known(r) = "none" /\ r \notin posting
    /\ \/ Free(r) /\ H!Held(r) /\ UNCHANGED storeVars
       \/ /\ ~Free(r) /\ Owes /\ Waits(r)
          /\ posting' = posting \cup {r}
          /\ UNCHANGED <<holdVars, owed, asked, denies, busy, busies>>
       \/ /\ ~Free(r) /\ Owes /\ ~Waits(r)
          /\ Send(r, "empty")
          /\ conn' = [conn EXCEPT ![r] = FALSE]
          /\ Owe(r, "passed")
          /\ UNCHANGED <<row, marking, wrong, posting, asked, denies, busy, busies>>
    /\ UNCHANGED plugVars

\* The decider's answer for r, sent from a process of its own, so a stall does not delay it.
\* A deny before the deadline goes to the plug too (kept); under KeptLate a later one as well.
Answers(r, v) ==
    /\ conn[r] /\ Known(r) = "held" /\ answer[r] = "none"
    /\ answer' = [answer EXCEPT ![r] = v]
    /\ early' = IF r \notin due THEN early \cup {r} ELSE early
    /\ denies' = IF v = "deny" /\ r \notin due THEN denies \cup {r} ELSE denies
    /\ kept' = IF v = "deny" /\ KeepsAtAnswer /\ (r \notin due \/ Break = "KeptLate")
               THEN kept \cup {r}
               ELSE kept
    /\ UNCHANGED <<holdVars, owed, posting, asked, busy, busies, due, gone, stalled, stalls>>

\* The holder reads the decider's answer and moves the row to deciding, or owes the move.
\* Under KeptAtRead the holder gives the plug a deny here, which a stall before it delays.
Asked(r) ==
    /\ ~stalled /\ answer[r] \in Verdicts /\ Readable(r) /\ Known(r) = "held"
    /\ r \notin asked
    /\ answer' = [answer EXCEPT ![r] = "read"]
    /\ kept' = IF Break = "KeptAtRead" /\ answer[r] = "deny" /\ r \notin gone
               THEN kept \cup {r}
               ELSE kept
    /\ \/ Free(r) /\ H!Asked(r, r) /\ UNCHANGED <<owed, posting, asked, busy, busies>>
       \/ /\ ~Free(r) /\ Owes
          /\ asked' = asked \cup {r}
          /\ Owe(r, "deciding")
          /\ UNCHANGED <<holdVars, posting, busy, busies>>
    /\ UNCHANGED <<denies, due, early, gone, stalled, stalls>>

\* Only a row that says deciding: Hold.tla's guard. To a request the plug ended, the decision
\* goes nowhere. Its row is marked once the plug says it wrote its kept deny; otherwise it
\* settles unknown when the plug's request closes. Under AllowNoRow an owed decision goes out.
Decides(r) ==
    /\ ~stalled
    /\ \/ r \notin gone /\ H!Decides(r) /\ UNCHANGED storeVars
       \/ /\ r \in gone /\ row[r] = "deciding" /\ conn[r] /\ r \notin marking
          /\ conn' = [conn EXCEPT ![r] = FALSE]
          /\ marking' = IF r \in kept THEN marking \cup {r} ELSE marking
          /\ UNCHANGED <<row, out, wrong, storeVars>>
       \/ /\ Break = "AllowNoRow" /\ r \in asked /\ conn[r] /\ r \notin marking
          /\ Send(r, "decision")
          /\ conn' = [conn EXCEPT ![r] = FALSE]
          /\ marking' = marking \cup {r}
          /\ UNCHANGED <<row, wrong, storeVars>>
    /\ UNCHANGED plugVars

Marked(r) ==
    /\ ~stalled /\ r \in marking
    /\ \/ Free(r) /\ H!Marked(r) /\ UNCHANGED storeVars
       \/ /\ ~Free(r) /\ Owes
          /\ marking' = marking \ {r}
          /\ Owe(r, "answered")
          /\ UNCHANGED <<conn, row, out, wrong, posting, asked, denies, busy, busies>>
    /\ UNCHANGED plugVars

\* A response `res` to a request held, waiting for its insert, or whose decision is owed,
\* and its row's end. An owed decision is dropped: its move would find the row no longer held.
Ends(r, res, end) ==
    /\ ~stalled /\ conn[r] /\ (Known(r) = "held" \/ r \in posting \cup asked)
    /\ Send(r, res)
    /\ conn' = [conn EXCEPT ![r] = FALSE]
    /\ \/ Free(r) /\ row' = [row EXCEPT ![r] = end] /\ UNCHANGED <<owed, asked>>
       \/ /\ ~Free(r) /\ Owes
          /\ owed' = [owed EXCEPT ![r] = Append(SelectSeq(@, LAMBDA w : w # "deciding"), end)]
          /\ asked' = asked \ {r}
          /\ UNCHANGED row
    /\ posting' = posting \ {r}
    /\ UNCHANGED <<marking, wrong, denies, busy, busies, plugVars>>

\* The deadline's timer fires. The holder reads it when free, after any answer sent before it.
Deadline(r) ==
    /\ conn[r] /\ r \notin due
    /\ due' = due \cup {r}
    /\ UNCHANGED <<holdVars, storeVars, answer, early, kept, gone, stalled, stalls>>

\* The deadline, read. An owed deny goes out as the deny (under DenyDropped, as an empty
\* response); anything else gets the empty response.
Expires(r) ==
    /\ r \in due /\ ~(r \in early /\ answer[r] \in Verdicts)
    /\ r \notin asked \/ Break # "WaitForStore"
    /\ IF r \in asked \cap denies /\ Break # "DenyDropped"
       THEN Ends(r, "decision", "answered")
       ELSE Ends(r, "empty", "expired")

\* The decider passes a request it saw: its row was held.
Passed(r) == answer[r] = "none" /\ r \notin posting \cup asked /\ Ends(r, "empty", "passed")

\* The plug's own bound, past the deadline, while a stall keeps the holder from reading it: the
\* plug's kept deny, or the empty response. A request whose decision went out waits no more.
PlugBound(r) ==
    /\ r \in Short /\ stalled /\ r \in due /\ conn[r] /\ r \notin gone
    /\ Known(r) = "held" \/ r \in posting \cup asked
    /\ out' = [out EXCEPT ![r] = Append(@, IF r \in kept THEN "decision" ELSE "empty")]
    /\ gone' = gone \cup {r}
    /\ UNCHANGED <<conn, row, marking, wrong, storeVars>>
    /\ UNCHANGED <<due, answer, early, kept, stalled, stalls>>

\* The oldest owed write of r, or the insert a tool's request waits for, once the store is free.
Repay(r) ==
    /\ ~stalled /\ ~busy
    /\ \/ /\ owed[r] # <<>>
          /\ row' = [row EXCEPT ![r] = Head(owed[r])]
          /\ owed' = [owed EXCEPT ![r] = Tail(@)]
          /\ asked' = IF Head(owed[r]) = "deciding" THEN asked \ {r} ELSE asked
          /\ UNCHANGED <<conn, marking, out, wrong, posting, denies, busy, busies>>
       \/ /\ r \in posting
          /\ H!Held(r)
          /\ posting' = posting \ {r}
          /\ UNCHANGED <<owed, asked, denies, busy, busies>>
    /\ UNCHANGED plugVars

\* The next start's settle, of rows written: what was owed went with the holder.
Settles(r) == ~stalled /\ Free(r) /\ H!Settles(r) /\ UNCHANGED <<storeVars, plugVars>>

\* The holder of the requests in R dies, as Hold.tla's Cut. With `down`, the holder alone ended,
\* and each plug still waiting reads its end: it sends its kept deny, else the empty response
\* (under DownEmpty, the empty response always). Without it the node ended with the plugs, and
\* each requester reads an error.
Lose(R, down) ==
    /\ conn' = [r \in Reqs |-> IF r \in R THEN FALSE ELSE conn[r]]
    /\ marking' = marking \ R
    /\ out' = [r \in Reqs |->
                 IF r \in R /\ down /\ conn[r] /\ r \notin gone
                 THEN Append(out[r], IF r \in kept /\ Break # "DownEmpty" THEN "decision"
                                                                         ELSE "empty")
                 ELSE out[r]]
    /\ owed' = [r \in Reqs |-> IF r \in R THEN <<>> ELSE owed[r]]
    /\ posting' = posting \ R
    /\ asked' = asked \ R
    /\ UNCHANGED <<row, wrong, denies, busy, busies, plugVars>>

Cut(R) == Crashes /\ \E down \in BOOLEAN : Lose(R, down)

\* Before F-805: a write that meets the busy store raises, and the holder dies with every hold.
BusyCrash ==
    /\ Break = "CrashOnBusy" /\ busy /\ (\E r \in Reqs : conn[r])
    /\ \E down \in BOOLEAN : Lose(Reqs, down)

StoreBusy ==
    /\ ~busy /\ busies < MaxBusy
    /\ busy' = TRUE /\ busies' = busies + 1
    /\ UNCHANGED <<holdVars, owed, posting, asked, denies, plugVars>>

StoreFree ==
    /\ busy /\ busy' = FALSE
    /\ UNCHANGED <<holdVars, owed, posting, asked, denies, busies, plugVars>>

\* One step of the holder's that takes long: a try on the busy store, a slow write, a prune.
Stall ==
    /\ ~stalled /\ stalls < MaxStalls
    /\ stalled' = TRUE /\ stalls' = stalls + 1
    /\ UNCHANGED <<holdVars, storeVars, due, answer, early, kept, gone>>

StallEnds ==
    /\ stalled /\ stalled' = FALSE
    /\ UNCHANGED <<holdVars, storeVars, due, answer, early, kept, gone, stalls>>

-----------------------------------------------------------------------------

Init ==
    /\ H!Init
    /\ owed = [r \in Reqs |-> <<>>] /\ posting = {} /\ asked = {} /\ denies = {}
    /\ busy = FALSE /\ busies = 0
    /\ due = {} /\ answer = [r \in Reqs |-> "none"] /\ early = {} /\ kept = {} /\ gone = {}
    /\ stalled = FALSE /\ stalls = 0

Next ==
    \/ \E r \in Reqs : \/ Posts(r) \/ Held(r) \/ Asked(r) \/ Decides(r) \/ Marked(r)
                       \/ Deadline(r) \/ Expires(r) \/ Passed(r) \/ PlugBound(r)
                       \/ Repay(r) \/ Settles(r) \/ Cut({r})
                       \/ \E v \in Verdicts : Answers(r, v)
    \/ Cut(Reqs) \/ BusyCrash \/ StoreBusy \/ StoreFree \/ Stall \/ StallEnds

Fairness ==
    /\ \A r \in Reqs : /\ WF_vars(Held(r)) /\ WF_vars(Asked(r)) /\ WF_vars(Decides(r))
                       /\ WF_vars(Marked(r)) /\ WF_vars(Deadline(r)) /\ WF_vars(Expires(r))
                       /\ WF_vars(Repay(r)) /\ WF_vars(Settles(r))
    /\ WF_vars(StallEnds)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ H!TypeOK
    /\ \A r \in Reqs : \A i \in 1..Len(owed[r]) : owed[r][i] \in H!Rows
    /\ posting \subseteq Tools /\ asked \subseteq Reqs /\ denies \subseteq Reqs
    /\ busy \in BOOLEAN /\ busies \in 0..MaxBusy
    /\ due \subseteq Reqs /\ answer \in [Reqs -> Verdicts \cup {"none", "read"}]
    /\ early \subseteq Reqs /\ kept \subseteq Reqs /\ gone \subseteq Short
    /\ stalled \in BOOLEAN /\ stalls \in 0..MaxStalls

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

\* A deny given to an open request before its deadline reaches it as the deny, or not at all (the
\* node ended with its plug), never as an empty response: however long one step holds the
\* holder, and when the holder alone ends.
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
