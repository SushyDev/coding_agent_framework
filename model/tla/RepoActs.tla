------------------------------ MODULE RepoActs ------------------------------
(***************************************************************************)
(* Acts on a configured git-backed records repo (F-492). An app keeps      *)
(* a repo of records with its own script, and its main sessions run        *)
(* the script's acts through the `records` verb. One process per           *)
(* repo takes each call in turn. A turn first cleans the checkout to       *)
(* `origin/<branch>` as fetched (it aborts a rebase or a merge left over,  *)
(* checks out detached with force, resets hard and removes untracked       *)
(* files), then runs the act's argv. `next_number` runs in the same turn:  *)
(* the highest number in a folder at `origin/<branch>`, or the highest     *)
(* ever handed out there, plus one, so numbers only grow. The number       *)
(* is reserved until a land names a path holding it or until its deadline. *)
(*                                                                         *)
(* Before a land's act runs, the turn checks each number its paths hold    *)
(* (F-600). A path already on the remote is an edit, and passes. A new     *)
(* path passes only with a number handed out to its caller. A holder's     *)
(* first land of its number is refused when the remote already holds that  *)
(* number: someone else wrote it. A holder may land past its deadline,     *)
(* as no one else is ever handed the number.                               *)
(*                                                                         *)
(* A land that passes its check is three steps (F-804). The turn marks     *)
(* each reservation the land ends with the blob of the file that holds     *)
(* its number, runs the land's act, whose program pushes, and then ends    *)
(* those reservations by land. A busy store refuses the land at the mark,  *)
(* before its push. Once the push went, a busy store at the end, or a      *)
(* cut turn, leaves the reservation standing while its record is on the    *)
(* remote: pushed, not recorded. The holder's next land of that number     *)
(* repairs it. The check finds the number on the remote, and the blob      *)
(* that added it there is the mark's, so the record is the holder's own:   *)
(* the land passes as an edit and ends the reservation. A writer outside   *)
(* never adds the mark's blob unless it pushed the holder's very bytes,    *)
(* so the repair never takes another's words for the holder's. A mark      *)
(* stays when the act fails: a later outside record holds other bytes,     *)
(* so the holder's land is still refused.                                  *)
(*                                                                         *)
(* A row from before the mark (`Legacy`) has no blob to compare. The       *)
(* operator confirms one: it names the commit that added the record,       *)
(* the code checks that the commit is on the remote, added that file       *)
(* and that the row is its holder's with no mark, and writes that          *)
(* commit's blob as the row's mark. The holder's next land then repairs    *)
(* it. Whether the record is the holder's push only a person can tell.     *)
(*                                                                         *)
(* A land may name the folder itself (F-612): it lands every file the      *)
(* checkout holds there that differs from the remote, new or changed,      *)
(* as the turn's first act left them. The check reads those files before   *)
(* the land's act runs, as it reads named paths, and holds each to the     *)
(* same rule; it never reads the folder's own name as a number.            *)
(*                                                                         *)
(* A turn's task may crash, or a command may pass its timeout: the         *)
(* turn ends then, and its act's process group ends with it (`Shell`'s     *)
(* timeout, or the reaper when the task dies), before the next turn        *)
(* starts. An act that fails or is cut may leave the checkout dirty,       *)
(* which the next turn's clean undoes.                                     *)
(*                                                                         *)
(* Rules: acts on a repo never overlap, a cut act's program included;      *)
(* every act starts from a clean checkout of the remote as fetched;        *)
(* a reserved number is held once, and only a writer outside, or its       *)
(* holder's land not yet recorded, puts it on the remote while it is       *)
(* reserved; no number is ever handed out twice, an ended reservation's    *)
(* included, and none on the remote is handed out; a reservation ends      *)
(* by a land or by its deadline, never otherwise; a new record lands       *)
(* only with its caller's own number, and a holder's first land never      *)
(* replaces another's record; a land is refused only for a number          *)
(* its caller may not land, so a holder whose land was pushed but not      *)
(* recorded is never locked out.                                           *)
(*                                                                         *)
(* Models CodingAgentFramework.RepoActs (its one process per repo, its     *)
(* turn of clean, fetch and act, its task's crash, `next_number/4`,        *)
(* and the land's check, mark, push and end, with the check's repair       *)
(* and the operator's confirm) and CodingAgentFramework.RepoActs.Table     *)
(* (the reservations and their marks).                                     *)
(*                                                                         *)
(* Left abstract: the act's own work, but for a land, which adds the       *)
(* numbers it names to the remote; a land of a `then` pair is the second   *)
(* act of the same turn, so it is one more act inside the turn. A folder   *)
(* land's files are chosen with its call: inside the turn no one else      *)
(* writes the checkout, so the files the check reads are the files the     *)
(* act adds. One file holds one number. A blob is who wrote it: a file     *)
(* its holder lands is the holder's blob, and a writer outside writes      *)
(* another. The clean, the fetch and the checkout are one step: all run    *)
(* inside the turn, and a failed one (a left `index.lock` among them)      *)
(* ends the turn before the act. A mark with no push comes from a failed   *)
(* act or from a turn cut before its act ran; both leave the same rows,    *)
(* so a failed act alone makes one. Acts' rows: a cut turn settles its     *)
(* row unknown. Each caller holds one number at a time, which keeps the    *)
(* state space small; a second number is a second caller. A caller that    *)
(* holds no number may still ask to land any number: an edit of one on     *)
(* the remote, or one it chose by hand. With `Pushes`, a writer outside    *)
(* the framework puts one reserved number on the remote by hand, once,     *)
(* between turns: inside a turn its push would make the act's own push     *)
(* fail, a failed act.                                                     *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard        *)
(* and has a Break_RepoActs_<value>.cfg that TLC must fail.                *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Callers,   \* the main sessions that call the repo's acts
    MaxNum,    \* the highest number handed out, to keep the state space finite
    Hold,      \* how long a reservation lasts
    MaxTime,   \* the clock stops here
    Pushes,    \* TRUE: a writer outside the framework may push one record by hand
    Folders,   \* TRUE: a land may name its folder, and lands every file it adds there
    Legacy,    \* TRUE: a land may push with no mark, as before F-804, and a person confirms it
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
    "FolderUnchecked", \* a folder land runs with no check of the files it adds
    "NoRepair",        \* the check never repairs a land pushed but not recorded
    "MarkOnly",        \* the repair takes a mark for the land, whoever's blob is on the remote
    "ConfirmEdit"      \* a confirm takes the blob of a commit that edited the file, not added it
}

ASSUME Break \in Breaks /\ Pushes \in BOOLEAN /\ Folders \in BOOLEAN /\ Legacy \in BOOLEAN

None == 0

VARIABLES
    now,       \* the clock
    pc,        \* c -> "idle", "queued", "in", "acting", "pushed" or "done"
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
    mark,      \* n -> the blob its row's mark holds, "" for none (the table's `landing`)
    adder,     \* n -> the blob of the commit that added n's record to the remote, "" before
    edited,    \* the numbers whose record a later commit on the remote changed
    confirmed, \* the numbers a person confirmed as their holder's push, with no mark
    outside,   \* the numbers a writer outside the framework put on the remote
    taken,     \* the numbers a land put on the remote new, not handed to its caller
    clobbered, \* the numbers a holder's first land wrote over a record someone else wrote
    stale,     \* the numbers handed out while the remote held them
    wrong      \* a land was refused though its caller may land every number it adds

vars == <<now, pc, op, inside, running, checkout, dirty, remote, res, top, given, held, ends,
          want, owner, landed, mark, adder, edited, confirmed, outside, taken, clobbered, stale,
          wrong>>

\* What the turn's steps write: the remote, the table, and the facts the invariants read.
work == <<remote, res, top, given, held, ends, owner, landed, mark, adder, edited, confirmed,
          outside, taken, clobbered, stale, wrong>>

\* A blob stands for who wrote the file's bytes: a caller, a writer outside, or
\* an edit, whose bytes no add holds.
Blobs == Callers \cup {"outside", "edit"}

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
    /\ mark = [n \in 1..MaxNum |-> ""]
    /\ adder = [n \in 1..MaxNum |-> ""]
    /\ edited = {}
    /\ confirmed = {}
    /\ outside = {}
    /\ taken = {}
    /\ clobbered = {}
    /\ stale = {}
    /\ wrong = FALSE

Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<pc, op, inside, running, checkout, dirty, want>>
    /\ UNCHANGED work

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
    /\ UNCHANGED <<now, inside, running, checkout, dirty>>
    /\ UNCHANGED work

\* The repo's process takes the next call once the last one left.
Enter(c) ==
    /\ pc[c] = "queued"
    /\ inside = {} \/ Break = "TwoAtOnce"
    /\ inside' = inside \cup {c}
    /\ pc' = [pc EXCEPT ![c] = "in"]
    /\ UNCHANGED <<now, op, running, checkout, dirty, want>>
    /\ UNCHANGED work

\* The clean, `git fetch` and `git checkout --detach origin/<branch>`; the
\* act's program starts.
Fetch(c) ==
    /\ pc[c] = "in"
    /\ checkout' = IF Break = "NoFetch" THEN checkout ELSE remote
    /\ dirty' = IF Break \in {"NoFetch", "NoClean"} THEN dirty ELSE FALSE
    /\ pc' = [pc EXCEPT ![c] = "acting"]
    /\ running' = running \cup {c}
    /\ UNCHANGED <<now, op, inside, want>>
    /\ UNCHANGED work

Reserved == {r.n : r \in res}

\* The highest number the next one must pass.
Floor ==
    CASE Break = "GiveTwice" -> Max(checkout)
      [] Break = "ReuseExpired" -> Max(checkout \cup Reserved)
      [] OTHER -> Max(checkout \cup {top})

\* The holder's first land of its number, live or past its deadline.
First(c, n) == owner[n] = c /\ n \notin landed

\* A land of `n` pushed but not recorded: its row holds a mark, and the blob
\* the commit that added `n` to the remote holds is the mark's. A writer
\* outside who pushed the very bytes the holder marked passes too: the record
\* is byte for byte the holder's own file, so its land replaces no one else's
\* words, and the outside commit stays in the remote's history.
Repaired(n) == mark[n] # "" /\ mark[n] = adder[n]

\* The land's rule for one number, on the remote as fetched. A number there
\* is an edit, unless this is its holder's first land and the record is not
\* its own; a new one must be the caller's.
Rule(c, n) == IF n \in checkout THEN ~First(c, n) \/ Repaired(n) ELSE owner[n] = c

Owns(c, n) ==
    CASE Break = "LandAny" -> TRUE
      [] Break = "EditOver" -> n \in checkout \/ owner[n] = c
      [] Break = "LandUnreserved" ->
            IF n \in checkout THEN ~First(c, n) \/ Repaired(n) ELSE owner[n] \in {c, ""}
      [] Break = "NoRepair" -> IF n \in checkout THEN ~First(c, n) ELSE owner[n] = c
      [] Break = "MarkOnly" ->
            IF n \in checkout THEN ~First(c, n) \/ mark[n] # "" ELSE owner[n] = c
      [] OTHER -> Rule(c, n)

\* The land's check: each number the land adds, a folder land's files too.
Check(c) ==
    CASE op[c] = "folder" /\ Break = "FolderByName" -> FALSE
      [] op[c] = "folder" /\ Break = "FolderUnchecked" -> TRUE
      [] OTHER -> \A n \in want[c] : Owns(c, n)

\* The rows a land marks: its caller's numbers it has not landed and the
\* remote does not hold. A repair's land edits a record already there, so it
\* keeps the mark of the push that added it. The marks of one land are one
\* transaction: a land of two numbers marks both or neither, and never pushes
\* a number with no mark.
Marks(c) == {n \in want[c] : First(c, n) /\ n \notin checkout}

Marked(c) == [n \in 1..MaxNum |-> IF n \in Marks(c) THEN c ELSE mark[n]]

\* A next number, reserved and handed out.
Give(c) ==
    LET n == Floor + 1
    IN /\ n <= MaxNum
       /\ res' = res \cup {[n |-> n, by |-> c, until |-> now + Hold]}
       /\ top' = IF n > top THEN n ELSE top
       /\ given' = [given EXCEPT ![n] = IF @ < 2 THEN @ + 1 ELSE 2]
       /\ owner' = [owner EXCEPT ![n] = c]
       /\ held' = [held EXCEPT ![c] = n]
       /\ stale' = IF n \in remote THEN stale \cup {n} ELSE stale
       /\ UNCHANGED <<remote, ends, landed, mark, adder, edited, confirmed, outside, taken>>
       /\ UNCHANGED <<clobbered, wrong>>

\* The mark, written before the land's program runs: the rows the land ends
\* take the blob of the file that holds each number.
Mark(c) ==
    /\ mark' = Marked(c)
    /\ UNCHANGED <<remote, res, top, given, held, ends, owner, landed, adder, edited, confirmed>>
    /\ UNCHANGED <<outside, taken, clobbered, stale, wrong>>

\* The land's program, after its mark, or with none (`marking` FALSE) as
\* before F-804: it pushes the numbers it adds, with the caller's blobs. A
\* number new on the remote is added; one already there is edited.
Push(c, marking) ==
    LET w == want[c]
    IN /\ remote' = remote \cup w
       /\ mark' = IF marking THEN Marked(c) ELSE mark
       /\ adder' = [n \in 1..MaxNum |-> IF n \in w /\ n \notin remote THEN c ELSE adder[n]]
       /\ edited' = edited \cup (w \cap remote)
       /\ taken' = taken \cup {n \in w : n \notin remote /\ owner[n] # c}
       /\ clobbered' = clobbered \cup {n \in w : n \in remote /\ First(c, n) /\ adder[n] # c}
       /\ UNCHANGED <<res, top, given, held, ends, owner, landed, confirmed, outside, stale>>
       /\ UNCHANGED wrong

PushAny(c) == Push(c, TRUE) \/ (Legacy /\ Push(c, FALSE))

\* The land's end, after its push: it ends the caller's own reservations of
\* the numbers it added, and its caller holds none. One transaction: a land
\* of two numbers ends both or neither.
Record(c) ==
    LET gone == {r \in res : r.n \in want[c] /\ r.by = c}
    IN /\ res' = res \ gone
       /\ ends' = ends \cup {[how |-> "land", early |-> now < r.until] : r \in gone}
       /\ held' = [held EXCEPT ![c] = None]
       /\ landed' = landed \cup {n \in want[c] : owner[n] = c}
       /\ UNCHANGED <<remote, top, given, owner, mark, adder, edited, confirmed, outside, taken>>
       /\ UNCHANGED <<clobbered, stale, wrong>>

\* The check refuses the land: it runs nothing, and its caller lets the
\* number go.
Refuse(c) ==
    /\ held' = [held EXCEPT ![c] = None]
    /\ wrong' = (wrong \/ \A n \in want[c] : Rule(c, n))
    /\ UNCHANGED <<remote, res, top, given, ends, owner, landed, mark, adder, edited, confirmed>>
    /\ UNCHANGED <<outside, taken, clobbered, stale>>

\* The act succeeds: a next number, a land's mark and push, or the check's
\* refusal.
Act(c) ==
    /\ pc[c] = "acting"
    /\ running' = running \ {c}
    /\ \/ op[c] = "next" /\ Give(c) /\ pc' = [pc EXCEPT ![c] = "done"]
       \/ op[c] # "next" /\ Check(c) /\ PushAny(c) /\ pc' = [pc EXCEPT ![c] = "pushed"]
       \/ op[c] # "next" /\ ~Check(c) /\ Refuse(c) /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ UNCHANGED <<now, op, inside, checkout, dirty, want>>

\* The pushed land's end is written.
End(c) ==
    /\ pc[c] = "pushed"
    /\ Record(c)
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ UNCHANGED <<now, op, inside, running, checkout, dirty, want>>

\* The pushed land's end meets a busy store: the reservations stand, and the
\* caller still holds its number.
Unrecorded(c) ==
    /\ pc[c] = "pushed"
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ UNCHANGED <<now, op, inside, running, checkout, dirty, want>>
    /\ UNCHANGED work

\* The act fails: it may leave the checkout changed, and pushes nothing. A
\* land whose check passed may have written its mark first; the mark stays.
Fail(c) ==
    /\ pc[c] = "acting"
    /\ dirty' = TRUE
    /\ pc' = [pc EXCEPT ![c] = "done"]
    /\ running' = running \ {c}
    /\ \/ UNCHANGED work
       \/ op[c] # "next" /\ Check(c) /\ Mark(c)
    /\ UNCHANGED <<now, op, inside, checkout, want>>

\* The turn's task crashes, or a command passes its timeout: the turn ends,
\* its row unknown. Its act may have run or not; a land cut after its push
\* is not recorded. The act's group ends with it, by Shell's timeout or the
\* reaper; with the guard removed, it runs on.
Cut(c) ==
    /\ pc[c] \in {"in", "acting", "pushed"}
    /\ inside' = inside \ {c}
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ running' = IF Break = "NoReaper" THEN running ELSE running \ {c}
    /\ dirty' = TRUE
    /\ \/ UNCHANGED work
       \/ pc[c] = "acting" /\ op[c] = "next" /\ Give(c)
       \/ pc[c] = "acting" /\ op[c] # "next" /\ Check(c) /\ PushAny(c)
       \/ pc[c] = "acting" /\ op[c] # "next" /\ ~Check(c) /\ Refuse(c)
    /\ UNCHANGED <<now, op, checkout, want>>

\* A cut land's program that runs on pushes, unseen by the process: nothing
\* records it.
Orphan(c) ==
    /\ c \in running
    /\ pc[c] # "acting"
    /\ running' = running \ {c}
    /\ dirty' = TRUE
    /\ \/ UNCHANGED work
       \/ op[c] # "next" /\ want[c] # {} /\ Check(c) /\ PushAny(c)
    /\ UNCHANGED <<now, pc, op, inside, checkout, want>>

Leave(c) ==
    /\ pc[c] = "done"
    /\ inside' = inside \ {c}
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ op' = [op EXCEPT ![c] = "next"]
    /\ want' = [want EXCEPT ![c] = {}]
    /\ UNCHANGED <<now, running, checkout, dirty>>
    /\ UNCHANGED work

\* A reservation past its deadline ends; the guard removed, any one may.
Expire(r) ==
    /\ now >= r.until \/ Break = "DropEarly"
    /\ res' = res \ {r}
    /\ ends' = ends \cup {[how |-> "deadline", early |-> now < r.until]}
    /\ UNCHANGED <<now, pc, op, inside, running, checkout, dirty, want>>
    /\ UNCHANGED <<remote, top, given, held, owner, landed, mark, adder, edited, confirmed>>
    /\ UNCHANGED <<outside, taken, clobbered, stale, wrong>>

\* A writer outside the framework pushes a record of `n` by hand, once,
\* between turns: bytes of its own, or the very bytes its holder marked.
\* Only a reserved number's push is a new case: one of any other number is a
\* record already there, which a land edits.
Outside(n, b) ==
    /\ Pushes
    /\ outside = {}
    /\ \A c \in Callers : pc[c] \notin {"acting", "pushed"}
    /\ n \in Reserved
    /\ n \notin remote
    /\ b \in {"outside", owner[n]}
    /\ remote' = remote \cup {n}
    /\ outside' = {n}
    /\ adder' = [adder EXCEPT ![n] = b]
    /\ UNCHANGED <<now, pc, op, inside, running, checkout, dirty, want>>
    /\ UNCHANGED <<res, top, given, held, ends, owner, landed, mark, edited, confirmed, taken>>
    /\ UNCHANGED <<clobbered, stale, wrong>>

\* The operator confirms a row from before the mark (F-804): it names the
\* number and a commit on the remote. The code checks that the commit added
\* the number's file, the add the repair reads, and that the row is its
\* holder's, not landed, with no mark; then the row's mark is that commit's
\* blob. Whether the record is the holder's push no code can tell: a person
\* reads it from the holder's act and the commit, so the step takes only a
\* row whose record its holder added. With the guard removed, a commit that
\* edited the file may be taken.
Confirm(n, k) ==
    /\ Legacy
    /\ inside = {}
    /\ n \in remote /\ owner[n] # "" /\ n \notin landed /\ mark[n] = ""
    /\ k = "add" \/ (Break = "ConfirmEdit" /\ k = "edit" /\ n \in edited)
    /\ adder[n] = owner[n]
    /\ mark' = [mark EXCEPT ![n] = IF k = "add" THEN adder[n] ELSE "edit"]
    /\ confirmed' = confirmed \cup {n}
    /\ UNCHANGED <<now, pc, op, inside, running, checkout, dirty, want>>
    /\ UNCHANGED <<remote, res, top, given, held, ends, owner, landed, adder, edited, outside>>
    /\ UNCHANGED <<taken, clobbered, stale, wrong>>

Next ==
    \/ Tick
    \/ \E c \in Callers :
          \/ \E o \in {"next", "land", "folder"}, w \in SUBSET (1..MaxNum) : Ask(c, o, w)
          \/ Enter(c) \/ Fetch(c) \/ Act(c) \/ End(c) \/ Unrecorded(c) \/ Fail(c)
          \/ Cut(c) \/ Orphan(c) \/ Leave(c)
    \/ \E r \in res : Expire(r)
    \/ \E n \in 1..MaxNum, b \in Blobs : Outside(n, b)
    \/ \E n \in 1..MaxNum, k \in {"add", "edit"} : Confirm(n, k)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ now \in 0..MaxTime
    /\ pc \in [Callers -> {"idle", "queued", "in", "acting", "pushed", "done"}]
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
    /\ mark \in [1..MaxNum -> Blobs \cup {""}]
    /\ adder \in [1..MaxNum -> Blobs \cup {""}]
    /\ edited \subseteq 1..MaxNum
    /\ confirmed \subseteq 1..MaxNum
    /\ outside \subseteq 1..MaxNum
    /\ taken \subseteq 1..MaxNum
    /\ clobbered \subseteq 1..MaxNum
    /\ stale \subseteq 1..MaxNum
    /\ wrong \in BOOLEAN

\* Acts on a repo never overlap: the turn's caller and any program still
\* running are one.
OneAtATime == Cardinality(inside \cup running) <= 1

\* Every act starts from a clean checkout of the remote as fetched: inside
\* the turn nothing else writes the remote.
StartsFetched ==
    \A c \in Callers : pc[c] = "acting" => checkout = remote /\ ~dirty

\* A reserved number is held by one reservation. Only a writer outside the
\* framework, or its holder's land not yet recorded, puts it on the remote
\* while it is reserved.
ReservedOnce ==
    /\ \A r1, r2 \in res : r1.n = r2.n => r1 = r2
    /\ \A r \in res : r.n \in remote => r.n \in outside \/ adder[r.n] = r.by

\* No number is ever handed out twice, an ended reservation's included, and
\* none the remote holds is handed out, a land's not yet recorded included.
HeldOnce == \A n \in 1..MaxNum : given[n] <= 1
FreshNumbers == stale = {}

\* A reservation ends by a land or by its deadline.
EndsByLandOrDeadline == \A e \in ends : e.how = "land" \/ ~e.early

\* A new record lands only with a number handed to its caller, and a
\* holder's first land never writes over a record someone else wrote: one
\* whose bytes are not its own.
NewIsOwn == taken = {}
NoReplace == clobbered = {}
LandsOwn == NewIsOwn /\ NoReplace

\* A land is refused only when it adds a number its caller may not land: a
\* folder land of its caller's own numbers passes (F-612), and so does a
\* holder's land of a record it pushed but did not record (F-804), so no
\* holder with a mark is locked out of its own record. A row from before the
\* mark stays refused until a person confirms it.
RefusesOnlyForeign == ~wrong

\* A confirmed row is repaired: its holder's next land passes.
ConfirmRepairs == \A n \in confirmed : Repaired(n)

=============================================================================
