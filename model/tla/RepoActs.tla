------------------------------ MODULE RepoActs ------------------------------
(***************************************************************************)
(* Acts on a configured git-backed records repo (F-492). An app keeps a    *)
(* repo of records with its own script, and its main sessions run the      *)
(* script's acts through the `records` verb. One process per repo takes    *)
(* each call in turn. A turn first cleans the checkout to                  *)
(* `origin/<branch>` as fetched (it aborts a rebase or a merge left over,  *)
(* checks out detached with force, resets hard and removes untracked      *)
(* files), then runs the act's argv. `next_number` runs in the same turn:  *)
(* the highest number in a folder at `origin/<branch>`, or the highest     *)
(* ever handed out there, plus one, so numbers only grow. The number is    *)
(* reserved until a land names a path holding it or until its deadline.    *)
(*                                                                         *)
(* Before a land's act runs, the turn checks each number its paths hold    *)
(* (F-600). A path already on the remote is an edit, and passes. A new     *)
(* path passes only with a number handed out to its caller. A holder's     *)
(* first land of its number is refused when the remote already holds that  *)
(* number: someone else wrote it. A holder may land past its deadline, as  *)
(* no one else is ever handed the number.                                  *)
(*                                                                         *)
(* A land may name the folder itself (F-612): it lands every file the      *)
(* checkout holds there that differs from the remote, new or changed, as   *)
(* the turn's first act left them. The check reads those files before the  *)
(* land's act runs, as it reads named paths, and holds each to the same    *)
(* rule; it never reads the folder's own name as a number.                 *)
(*                                                                         *)
(* A turn's task may crash, or a command may pass its timeout: the turn    *)
(* ends then, and its act's process group ends with it (`Shell`'s timeout, *)
(* or the reaper when the task dies), before the next turn starts. An act  *)
(* that fails or is cut may leave the checkout dirty, which the next       *)
(* turn's clean undoes.                                                    *)
(*                                                                         *)
(* Rules: acts on a repo never overlap, a cut act's program included;      *)
(* every act starts from a clean checkout of the remote as fetched; a      *)
(* reserved number is held once, and only a writer outside puts it on the  *)
(* remote before its land; no number is ever handed out twice, an ended    *)
(* reservation's included; a reservation ends by a land or by its          *)
(* deadline, never otherwise; a new record lands only with its caller's    *)
(* own number, and a holder's first land never replaces another's record;  *)
(* a land is refused only for a number its caller may not land.           *)
(*                                                                         *)
(* Models CodingAgentFramework.RepoActs (its one process per repo, its     *)
(* turn of clean, fetch and act, its task's crash, `next_number/4` and the *)
(* land's check) and CodingAgentFramework.RepoActs.Table (the              *)
(* reservations).                                                          *)
(*                                                                         *)
(* Left abstract: the act's own work, but for a land, which adds the       *)
(* numbers it names to the remote; a land of a `then` pair is the second   *)
(* act of the same turn, so it is one more act inside the turn. A folder   *)
(* land's files are chosen with its call: inside the turn no one else      *)
(* writes the checkout, so the files the check reads are the files the     *)
(* act adds. One file holds one number. The clean, the fetch and the       *)
(* checkout are one step: all run inside the turn, and a failed one (a     *)
(* left `index.lock` among them) ends the turn before the act. Acts' rows: *)
(* a cut turn settles its row unknown. Each caller holds one number at a   *)
(* time, which keeps the state space small; a second number is a second    *)
(* caller. A caller that holds no number may still ask to land any number: *)
(* an edit of one on the remote, or one it chose by hand. With `Pushes`, a *)
(* writer outside the framework puts one reserved number on the remote by  *)
(* hand, once, between turns: inside a turn its push would make the act's  *)
(* own push fail, a failed act.                                            *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_RepoActs_<value>.cfg that TLC must fail.                    *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Callers,   \* the main sessions that call the repo's acts
    MaxNum,    \* the highest number handed out, to keep the state space finite
    Hold,      \* how long a reservation lasts
    MaxTime,   \* the clock stops here
    Pushes,    \* TRUE: a writer outside the framework may push one record by hand
    Folders,   \* TRUE: a land may name its folder, and lands every file it adds there
    Break      \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "TwoAtOnce",       \* a call enters the turn while another is inside it
    "GiveTwice",       \* the next number ignores the reservations
    "ReuseExpired",    \* the next number counts only live reservations
    "NoFetch",         \* an act runs on the checkout as it was
    "NoClean",         \* the turn fetches and checks out, but keeps what an act left
    "NoReaper",        \* a cut turn's program runs on
    "DropEarly",       \* a reservation ends before its deadline with no land
    "LandAny",         \* a land runs with no check of the numbers it names
    "LandUnreserved",  \* a new path may hold a number no one was handed
    "EditOver",        \* every path on the remote passes as an edit, a holder's first land's too
    "FolderByName",    \* a folder land's check reads the folder's name, not its files
    "FolderUnchecked"  \* a folder land runs with no check of the files it adds
}

ASSUME Break \in Breaks /\ Pushes \in BOOLEAN /\ Folders \in BOOLEAN

None == 0

VARIABLES
    now,       \* the clock
    pc,        \* c -> "idle", "queued", "in", "acting" or "done"
    op,        \* c -> "next", "land" (a named path) or "folder", the call it made
    inside,    \* the callers inside the repo's turn, as its process knows
    running,   \* the callers whose act's program runs
    checkout,  \* the numbers the checkout holds, as it was last checked out
    dirty,     \* an act left the checkout changed
    remote,    \* the numbers `origin/<branch>` holds in the folder
    res,       \* the live reservations, each [n, by, until]
    top,       \* the highest number ever handed out (the table's rows, ended ones too)
    given,     \* n -> how many times n was handed out, at most 2
    held,      \* c -> the number it was handed and has not landed, None before
    ends,      \* how each ended reservation ended: [how, early], early before its deadline
    want,      \* c -> the numbers its land adds, {} for a next number
    owner,     \* n -> the caller it was handed to, "" before (the table's `by`)
    landed,    \* the numbers their holder has landed (the table's `ended_by` "land")
    outside,   \* the numbers a writer outside the framework put on the remote
    taken,     \* the numbers a land put on the remote new, not handed to its caller
    clobbered, \* the numbers a holder's first land wrote over a record already there
    wrong      \* a land was refused though its caller may land every number it adds

vars == <<now, pc, op, inside, running, checkout, dirty, remote, res, top, given, held, ends,
          want, owner, landed, outside, taken, clobbered, wrong>>

\* The variables only lands and the outside writer change.
landVars == <<want, owner, landed, outside, taken, clobbered, wrong>>

Max(s) == IF s = {} THEN 0 ELSE CHOOSE m \in s : \A x \in s : x <= m

-----------------------------------------------------------------------------

Init ==
    /\ now = 0
    /\ pc = [c \in Callers |-> "idle"]
    /\ op = [c \in Callers |-> "next"]
    /\ inside = {}
    /\ running = {}
    /\ checkout = {}
    /\ dirty = FALSE
    /\ remote = {}
    /\ res = {}
    /\ top = 0
    /\ given = [n \in 1..MaxNum |-> 0]
    /\ held = [c \in Callers |-> None]
    /\ ends = {}
    /\ want = [c \in Callers |-> {}]
    /\ owner = [n \in 1..MaxNum |-> ""]
    /\ landed = {}
    /\ outside = {}
    /\ taken = {}
    /\ clobbered = {}
    /\ wrong = FALSE

Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<pc, op, inside, running, checkout, dirty, remote, res, top, given, held, ends>>
    /\ UNCHANGED landVars

\* A caller asks for a next number, or lands the one it holds. One that holds
\* none may instead land any number: an edit, or one it chose by hand. With
\* `Folders`, a land may name its folder: it adds a set of numbers, its
\* holder's own among them, or any set for a caller that holds none.
Ask(c, o, w) ==
    /\ pc[c] = "idle"
    /\ IF held[c] # None
       THEN \/ o = "land" /\ w = {held[c]}
            \/ Folders /\ o = "folder" /\ held[c] \in w
       ELSE \/ o = "next" /\ w = {}
            \/ o = "land" /\ Cardinality(w) = 1
            \/ Folders /\ o = "folder" /\ w # {}
    /\ pc' = [pc EXCEPT ![c] = "queued"]
    /\ op' = [op EXCEPT ![c] = o]
    /\ want' = [want EXCEPT ![c] = w]
    /\ UNCHANGED <<now, inside, running, checkout, dirty, remote, res, top, given, held, ends>>
    /\ UNCHANGED <<owner, landed, outside, taken, clobbered, wrong>>

\* The repo's process takes the next call once the last one left.
Enter(c) ==
    /\ pc[c] = "queued"
    /\ inside = {} \/ Break = "TwoAtOnce"
    /\ inside' = inside \cup {c}
    /\ pc' = [pc EXCEPT ![c] = "in"]
    /\ UNCHANGED <<now, op, running, checkout, dirty, remote, res, top, given, held, ends>>
    /\ UNCHANGED landVars

\* The clean, `git fetch` and `git checkout --detach origin/<branch>`; the
\* act's program starts.
Fetch(c) ==
    /\ pc[c] = "in"
    /\ checkout' = IF Break = "NoFetch" THEN checkout ELSE remote
    /\ dirty' = IF Break \in {"NoFetch", "NoClean"} THEN dirty ELSE FALSE
    /\ pc' = [pc EXCEPT ![c] = "acting"]
    /\ running' = running \cup {c}
    /\ UNCHANGED <<now, op, inside, remote, res, top, given, held, ends>>
    /\ UNCHANGED landVars

Reserved == {r.n : r \in res}

\* The highest number the next one must pass.
Floor ==
    CASE Break = "GiveTwice" -> Max(checkout)
      [] Break = "ReuseExpired" -> Max(checkout \cup Reserved)
      [] OTHER -> Max(checkout \cup {top})

\* The holder's first land of its number, live or past its deadline.
First(c, n) == owner[n] = c /\ n \notin landed

\* The land's rule for one number, on the remote as fetched. A number there
\* is an edit, unless this is its holder's first land; a new one must be
\* the caller's.
Rule(c, n) == IF n \in checkout THEN ~First(c, n) ELSE owner[n] = c

Owns(c, n) ==
    CASE Break = "LandAny" -> TRUE
      [] Break = "EditOver" -> n \in checkout \/ owner[n] = c
      [] Break = "LandUnreserved" ->
            IF n \in checkout THEN ~First(c, n) ELSE owner[n] \in {c, ""}
      [] OTHER -> Rule(c, n)

\* The land's check: each number the land adds, a folder land's files too.
Check(c) ==
    CASE op[c] = "folder" /\ Break = "FolderByName" -> FALSE
      [] op[c] = "folder" /\ Break = "FolderUnchecked" -> TRUE
      [] OTHER -> \A n \in want[c] : Owns(c, n)

\* The act's work: a next number, or a land, which puts its numbers on the
\* remote and ends the caller's own reservations of them. A land the check
\* refuses runs nothing, and its caller lets the number go.
Work(c) ==
    IF op[c] = "next"
    THEN LET n == Floor + 1
         IN /\ n <= MaxNum
            /\ res' = res \cup {[n |-> n, by |-> c, until |-> now + Hold]}
            /\ top' = IF n > top THEN n ELSE top
            /\ given' = [given EXCEPT ![n] = IF @ < 2 THEN @ + 1 ELSE 2]
            /\ owner' = [owner EXCEPT ![n] = c]
            /\ held' = [held EXCEPT ![c] = n]
            /\ UNCHANGED <<remote, ends, landed, outside, taken, clobbered, wrong>>
    ELSE LET w == want[c]
             gone == {r \in res : r.n \in w /\ r.by = c}
         IN IF Check(c)
            THEN /\ remote' = remote \cup w
                 /\ res' = res \ gone
                 /\ ends' = ends \cup {[how |-> "land", early |-> now < r.until] : r \in gone}
                 /\ held' = [held EXCEPT ![c] = None]
                 /\ landed' = landed \cup {n \in w : owner[n] = c}
                 /\ taken' = taken \cup {n \in w : n \notin remote /\ owner[n] # c}
                 /\ clobbered' = clobbered \cup {n \in w : n \in remote /\ First(c, n)}
                 /\ UNCHANGED <<top, given, owner, outside, wrong>>
            ELSE /\ held' = [held EXCEPT ![c] = None]
                 /\ wrong' = (wrong \/ \A n \in w : Rule(c, n))
                 /\ UNCHANGED <<remote, res, ends, top, given, owner, landed, outside>>
                 /\ UNCHANGED <<taken, clobbered>>

\* The act succeeds, or the land's check refuses it.
Act(c) ==
    /\ pc[c] = "acting"
    /\ Work(c)
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ running' = running \ {c}
    /\ UNCHANGED <<now, op, inside, checkout, dirty, want>>

\* The act fails: it may leave the checkout changed, and does nothing else.
Fail(c) ==
    /\ pc[c] = "acting"
    /\ dirty' = TRUE
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ running' = running \ {c}
    /\ UNCHANGED <<now, op, inside, checkout, remote, res, top, given, held, ends>>
    /\ UNCHANGED landVars

\* The turn's task crashes, or a command passes its timeout: the turn ends,
\* its row unknown. Its work may have been done or not. The act's group ends
\* with it, by Shell's timeout or the reaper; with the guard removed, it runs on.
Cut(c) ==
    /\ pc[c] \in {"in", "acting"}
    /\ inside' = inside \ {c}
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ running' = IF Break = "NoReaper" THEN running ELSE running \ {c}
    /\ dirty' = TRUE
    /\ \/ /\ UNCHANGED <<remote, res, top, given, held, ends>>
          /\ UNCHANGED <<owner, landed, outside, taken, clobbered, wrong>>
       \/ pc[c] = "acting" /\ Work(c)
    /\ UNCHANGED <<now, op, checkout, want>>

\* A cut act's program that runs on does its work, unseen by the process.
Orphan(c) ==
    /\ c \in running
    /\ pc[c] # "acting"
    /\ running' = running \ {c}
    /\ dirty' = TRUE
    /\ \/ /\ UNCHANGED <<remote, res, top, given, held, ends>>
          /\ UNCHANGED <<owner, landed, outside, taken, clobbered, wrong>>
       \/ op[c] \in {"land", "folder"} /\ want[c] # {} /\ Work(c)
    /\ UNCHANGED <<now, pc, op, inside, checkout, want>>

Leave(c) ==
    /\ pc[c] = "done"
    /\ inside' = inside \ {c}
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ op' = [op EXCEPT ![c] = "next"]
    /\ want' = [want EXCEPT ![c] = {}]
    /\ UNCHANGED <<now, running, checkout, dirty, remote, res, top, given, held, ends>>
    /\ UNCHANGED <<owner, landed, outside, taken, clobbered, wrong>>

\* A reservation past its deadline ends; the guard removed, any one may.
Expire(r) ==
    /\ now >= r.until \/ Break = "DropEarly"
    /\ res' = res \ {r}
    /\ ends' = ends \cup {[how |-> "deadline", early |-> now < r.until]}
    /\ UNCHANGED <<now, pc, op, inside, running, checkout, dirty, remote, top, given, held>>
    /\ UNCHANGED landVars

\* A writer outside the framework pushes a record of `n` by hand, once,
\* between turns. Only a reserved number's push is a new case: one of any
\* other number is a record already there, which a land edits.
Outside(n) ==
    /\ Pushes
    /\ outside = {}
    /\ \A c \in Callers : pc[c] # "acting"
    /\ n \in Reserved
    /\ n \notin remote
    /\ remote' = remote \cup {n}
    /\ outside' = {n}
    /\ UNCHANGED <<now, pc, op, inside, running, checkout, dirty, res, top, given, held, ends>>
    /\ UNCHANGED <<want, owner, landed, taken, clobbered, wrong>>

Next ==
    \/ Tick
    \/ \E c \in Callers :
          \/ \E o \in {"next", "land", "folder"}, w \in SUBSET (1..MaxNum) : Ask(c, o, w)
          \/ Enter(c) \/ Fetch(c) \/ Act(c) \/ Fail(c) \/ Cut(c) \/ Orphan(c) \/ Leave(c)
    \/ \E r \in res : Expire(r)
    \/ \E n \in 1..MaxNum : Outside(n)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ now \in 0..MaxTime
    /\ pc \in [Callers -> {"idle", "queued", "in", "acting", "done"}]
    /\ op \in [Callers -> {"next", "land", "folder"}]
    /\ inside \subseteq Callers
    /\ running \subseteq Callers
    /\ remote \subseteq 1..MaxNum
    /\ top \in 0..MaxNum
    /\ given \in [1..MaxNum -> 0..2]
    /\ held \in [Callers -> 0..MaxNum]
    /\ want \in [Callers -> SUBSET (1..MaxNum)]
    /\ owner \in [1..MaxNum -> Callers \cup {""}]
    /\ landed \subseteq 1..MaxNum
    /\ outside \subseteq 1..MaxNum
    /\ taken \subseteq 1..MaxNum
    /\ clobbered \subseteq 1..MaxNum
    /\ wrong \in BOOLEAN

\* Acts on a repo never overlap: the turn's caller and any program still
\* running are one.
OneAtATime == Cardinality(inside \cup running) <= 1

\* Every act starts from a clean checkout of the remote as fetched: inside
\* the turn nothing else writes the remote.
StartsFetched ==
    \A c \in Callers : pc[c] = "acting" => checkout = remote /\ ~dirty

\* A reserved number is held by one reservation, and only a writer outside
\* the framework puts it on the remote before its land.
ReservedOnce ==
    /\ \A r1, r2 \in res : r1.n = r2.n => r1 = r2
    /\ \A r \in res : r.n \in remote => r.n \in outside

\* No number is ever handed out twice, an ended reservation's included.
HeldOnce == \A n \in 1..MaxNum : given[n] <= 1

\* A reservation ends by a land or by its deadline.
EndsByLandOrDeadline == \A e \in ends : e.how = "land" \/ ~e.early

\* A new record lands only with a number handed to its caller, and a
\* holder's first land never writes over a record someone else put there.
NewIsOwn == taken = {}
NoReplace == clobbered = {}
LandsOwn == NewIsOwn /\ NoReplace

\* A land is refused only when it adds a number its caller may not land: a
\* folder land of its caller's own numbers passes (F-612).
RefusesOnlyForeign == ~wrong

=============================================================================
