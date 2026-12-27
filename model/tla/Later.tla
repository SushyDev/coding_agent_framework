------------------------------ MODULE Later ------------------------------
(***************************************************************************)
(* A tool call that answers at once and delivers its outcome by message    *)
(* (F-709): an agent's `end` of a delegate, and `records` with a `then`    *)
(* step. Both used to hold the agent's turn for the whole act: an end for  *)
(* its claim, its stop and its settle, a records call for the repo's wait, *)
(* its clean, its fetch and both acts. An agent's `start_delegate` that    *)
(* does not wait (F-708) held its turn for its lease, its worktree, its    *)
(* setup and its first event; its point is its row's write, the claim of   *)
(* the delegate's name.                                                    *)
(*                                                                         *)
(* One call. Its row in `mcp_calls` is written `called` before it acts. A  *)
(* worker does the work. Once the work passed its point of no early        *)
(* refusal (an end's claim is taken; a records call's args read well), the *)
(* row is written `later`, and only then does the call answer at once with *)
(* its id. A refusal that comes before that point is the call's answer,    *)
(* as before, and no message follows. Once the work is done, its outcome   *)
(* is stored in `Mailbox` under the key of the call's id, and then the row *)
(* is written `answered`.                                                  *)
(*                                                                         *)
(* A restart may come at any step. It kills the worker, or, when only the  *)
(* MCP server restarted, leaves it running. At start, a row still `called` *)
(* is `cut`, as before: no answer reached the agent. Each row still        *)
(* `later` gets the outcome unknown, stored under the same key, and is     *)
(* written `answered`. `Mailbox` stores one row per key, so an outcome     *)
(* the worker stored before the restart, or stores after it, is never a    *)
(* second message.                                                         *)
(*                                                                         *)
(* A report of the calling agent waits for its open calls (F-983). It      *)
(* reads the rows `later` first and the stored messages after. So the      *)
(* order of the two writes matters (OwedOrStored): the message is stored   *)
(* first, and the row closes after. Between the two the call is in both.   *)
(* Closed first, it would be in neither, and the report would go early.    *)
(*                                                                         *)
(* Models these parts of CodingAgentFramework:                             *)
(*   MCP         `answer/5` and the worker that `MCP.Later` starts: the   *)
(*               early answer, the outcome's message;                      *)
(*   MCP.Table   the call's row: `called`, `later`, `answered`, `cut`, and *)
(*               the sweep of `later` rows at start;                       *)
(*   Mailbox     `notify/3`'s `key:`, one row per key;                     *)
(*   Acts        `fix/6`'s `claimed:`, called once the claim is taken;     *)
(*   Delegates   `start_delegate/7`'s `claimed:`, called once its row is   *)
(*               written `starting` (F-708);                               *)
(*   Records.Extension  the tool's `later`, which reads the args first.   *)
(*                                                                         *)
(* Left abstract: what the work does (StopClaim.tla for an end's act,     *)
(* RepoActs.tla for a records turn); the outcome's value; the agent's      *)
(* next turn. A restart's time is bounded by MaxRestarts.                  *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Later_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxRestarts, \* restarts over the run
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "LostOutcome",       \* no sweep at start: a row `later` whose worker died gets nothing
    "DoubledOutcome",    \* the outcome is stored with no key: the sweep's and the worker's both
    "ClosedFirst",       \* the row is written `answered` before the message is stored (F-983)
    "AnswerBeforeClaim"  \* the call answers at once before its row is written `later`
}

ASSUME MaxRestarts \in Nat /\ Break \in Breaks

VARIABLES
    up,       \* the MCP server runs
    row,      \* the call's row: "none", "called", "later", "answered" or "cut"
    work,     \* the worker: "none", "before" (no claim yet), "after", "done", "told", "gone"
    early,    \* the work ended before its point of no early refusal
    answer,   \* what the call answered: "none", "early", "sync" or "broken" (a restart cut it)
    stored,   \* outcome messages stored for the call, at most 2
    restarts

vars == <<up, row, work, early, answer, stored, restarts>>

TypeOK ==
    /\ up \in BOOLEAN
    /\ row \in {"none", "called", "later", "answered", "cut"}
    /\ work \in {"none", "before", "after", "done", "told", "gone"}
    /\ early \in BOOLEAN
    /\ answer \in {"none", "early", "sync", "broken"}
    /\ stored \in 0..2
    /\ restarts \in 0..MaxRestarts

Init ==
    /\ up = TRUE /\ row = "none" /\ work = "none" /\ early = FALSE
    /\ answer = "none" /\ stored = 0 /\ restarts = 0

\* Stores an outcome under the call's key: a second one with that key is dropped.
Store == stored' = IF Break = "DoubledOutcome" THEN stored + 1 ELSE 1

\* The call's row is written `called`, and the worker starts.
Call ==
    /\ up /\ row = "none"
    /\ row' = "called" /\ work' = "before"
    /\ UNCHANGED <<up, early, answer, stored, restarts>>

\* The work passes its point of no early refusal: an end's claim is taken, or a
\* start's row is written.
Claim ==
    /\ up /\ work = "before"
    /\ work' = "after"
    /\ UNCHANGED <<up, row, early, answer, stored, restarts>>

\* The work is refused before that point: that is the call's answer, with no message.
Refuse ==
    /\ up /\ work = "before"
    /\ work' = "done" /\ early' = TRUE
    /\ UNCHANGED <<up, row, answer, stored, restarts>>

SyncAnswer ==
    /\ up /\ work = "done" /\ early /\ answer = "none" /\ row = "called"
    /\ answer' = "sync" /\ row' = "answered" /\ work' = "told"
    /\ UNCHANGED <<up, early, stored, restarts>>

\* The worker writes the row `later` once the claim is taken.
MarkLater ==
    /\ up /\ work \in {"after", "done"} /\ ~early /\ row = "called"
    /\ row' = "later"
    /\ UNCHANGED <<up, work, early, answer, stored, restarts>>

\* The call answers at once with its id: only once its row is `later`.
EarlyAnswer ==
    /\ up /\ answer = "none" /\ ~early /\ work \in {"after", "done", "told"}
    /\ IF Break = "AnswerBeforeClaim" THEN row \in {"called", "later"} ELSE row = "later"
    /\ answer' = "early"
    /\ UNCHANGED <<up, row, work, early, stored, restarts>>

Act ==
    /\ work = "after"
    /\ work' = "done"
    /\ UNCHANGED <<up, row, early, answer, stored, restarts>>

\* The worker stores the outcome's message, once its row is `later`.
Tell ==
    /\ work = "done" /\ ~early /\ row \in {"later", "answered"}
    /\ Store /\ work' = "told"
    /\ UNCHANGED <<up, row, early, answer, restarts>>

\* Then it writes the row `answered`.
MarkAnswered ==
    /\ up /\ ~early /\ row = "later"
    /\ work = "told" \/ (Break = "ClosedFirst" /\ work = "done")
    /\ row' = "answered"
    /\ UNCHANGED <<up, work, early, answer, stored, restarts>>

\* The MCP server stops: the call's answer, if not yet written, is cut; the
\* worker dies with the tree, or runs on when only the server restarted.
Restart ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ restarts' = restarts + 1
    /\ answer' = IF answer = "none" THEN "broken" ELSE answer
    /\ \/ work' = IF work \in {"before", "after", "done"} THEN "gone" ELSE work
       \/ UNCHANGED work
    /\ UNCHANGED <<row, early, stored>>

\* At start a row `called` is cut, and each row `later` gets the outcome unknown.
Start ==
    /\ ~up
    /\ up' = TRUE
    /\ row' = CASE row = "called" -> "cut"
                [] row = "later" /\ Break # "LostOutcome" -> "answered"
                [] OTHER -> row
    /\ IF row = "later" /\ Break # "LostOutcome" THEN Store ELSE UNCHANGED stored
    /\ UNCHANGED <<work, early, answer, restarts>>

Next ==
    \/ Call \/ Claim \/ Refuse \/ SyncAnswer \/ MarkLater \/ EarlyAnswer \/ Act \/ Tell
    \/ MarkAnswered \/ Restart \/ Start

Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(Call) /\ WF_vars(Claim) /\ WF_vars(SyncAnswer) /\ WF_vars(MarkLater)
    /\ WF_vars(EarlyAnswer) /\ WF_vars(Act) /\ WF_vars(Tell) /\ WF_vars(MarkAnswered)
    /\ WF_vars(Start)

\* No call's outcome is stored twice.
NoDoubled == stored <= 1

\* A call answered at once names a row that is `later` or settled: never one a
\* restart would cut with no message.
EarlyNamesLater == answer = "early" => row \in {"later", "answered"}

\* A row that closed has its outcome's message stored, or was answered in the call itself. So a
\* call that answered at once is always seen: by its row, or by its message (F-983).
OwedOrStored == row = "answered" => answer = "sync" \/ stored >= 1

\* A call answered with its refusal gets no message too.
SyncAlone == answer = "sync" => stored = 0

\* Every call answered at once gets its outcome's message.
Delivered == (answer = "early") ~> (stored >= 1)

=============================================================================
