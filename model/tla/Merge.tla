------------------------------- MODULE Merge -------------------------------
(***************************************************************************)
(* A main session's merge of a pull request (F-481): the framework reads  *)
(* the pull request, asks the app's check, claims the head it read in     *)
(* Acts, and asks GitHub to squash it with that head as a precondition.   *)
(* The answer may be lost, and the call asked again.                      *)
(*                                                                         *)
(* Models CodingAgentFramework.Merge (merge/4) and its rows in            *)
(* CodingAgentFramework.Acts, one row per head under Acts' unique index   *)
(* (Claim.tla's OneClaimPerState). GitHub is the environment: it merges   *)
(* a request only while the pull request is open and its head is the      *)
(* request's, at once, and a request it holds may land after its caller  *)
(* stopped waiting or restarted. A person may push a new head, or merge   *)
(* in GitHub's page, at any step.                                          *)
(*                                                                         *)
(* What Claim.tla does not cover, and this spec does: an act's answer     *)
(* lost while the act may still land, and a retry that reads the target   *)
(* first. A lost answer keeps its row's head claimed (unknown, acted), so *)
(* a retry on the same head never sends a second request; a retry that   *)
(* reads the pull request merged answers ok and sends none.               *)
(*                                                                         *)
(* The base: a person may retarget an open pull request at any step.      *)
(* GitHub's merge has no base precondition, so a call refuses a base that *)
(* is not the trunk when it reads, and reads again after its claim, just  *)
(* before its request. A retarget between that second read and GitHub's   *)
(* merge is the window left open; MergedTrunk names it (`late`).          *)
(*                                                                         *)
(* Left abstract: the check's own facts (it passes or refuses, freely);   *)
(* the branch's deletion after a merge, which changes no state read here. *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_Merge_<value>.cfg that TLC must fail.                       *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Callers,  \* the calls that may run at once (one main session's, or two)
    MaxHead,  \* the last head a push reaches
    Break     \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "NoSha",     \* the request carries no head, so GitHub merges whatever head it has then
    "NoClaim",   \* the call takes no row before its request
    "FreeLost",  \* a lost answer frees its head, as a refusal does
    "NoRead",    \* the call does not read the pull request before it acts
    "NoBase"     \* the call never reads the base
}

ASSUME Break \in Breaks

Heads == 0..MaxHead
None == -1

VARIABLES
    head,      \* the pull request's head now
    base,      \* the pull request's base now: "trunk" or "other"
    mergedOn,  \* the base GitHub merged into, or "none"
    late,      \* ghost: a retarget came while a request of ours was on its way
    merged,    \* "no", "framework" (a request of ours) or "person"
    mergedAt,  \* the head GitHub merged, or None
    checked,   \* the heads the app's check passed
    rows,      \* Acts: head -> "none", "claimed", "verified", "unknown" or "interrupted"
    pc,        \* caller -> "idle", "check", "claim", "reread", "put" or "wait"
    sha,       \* caller -> the head it read
    after,     \* caller -> its call began once the pull request was merged
    held,      \* GitHub's requests not yet done: [c (a caller or "none"), s (a head or None)]
    result,    \* caller -> "none", "merged" or "refused": GitHub's answer on its way
    twice,     \* ghost: a request went for a head while an earlier one for it might merge
    wrong      \* ghost: a call that began after a merge answered a refusal

vars == <<head, base, mergedOn, late, merged, mergedAt, checked, rows, pc, sha, after, held, result, twice, wrong>>

Init ==
    /\ head = 0 /\ base = "trunk" /\ mergedOn = "none" /\ late = FALSE /\ merged = "no" /\ mergedAt = None /\ checked = {}
    /\ rows = [h \in Heads |-> "none"]
    /\ pc = [c \in Callers |-> "idle"]
    /\ sha = [c \in Callers |-> None]
    /\ after = [c \in Callers |-> FALSE]
    /\ held = {}
    /\ result = [c \in Callers |-> "none"]
    /\ twice = FALSE
    /\ wrong = FALSE

\* A call ends with a refusal: wrong when it began after a merge, which it should have read.
Refuse(c) ==
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ wrong' = (wrong \/ after[c])

\* The call reads the pull request. Merged, it answers ok (its own row acted) or
\* already_merged, and acts on nothing. Open on a base that is not the trunk, it answers
\* not_trunk. Open on the trunk, it goes on with the head it read. Under NoRead it goes on
\* without reading; under NoBase it does not look at the base.
Read(c) ==
    /\ pc[c] = "idle"
    /\ IF (merged # "no" \/ (base # "trunk" /\ Break # "NoBase")) /\ Break # "NoRead"
       THEN UNCHANGED <<pc, sha, after>>
       ELSE /\ pc' = [pc EXCEPT ![c] = "check"]
            /\ sha' = [sha EXCEPT ![c] = head]
            /\ after' = [after EXCEPT ![c] = (merged # "no")]
    /\ UNCHANGED <<head, base, mergedOn, late, merged, mergedAt, checked, rows, held, result,
                   twice, wrong>>

\* The app's check of the head read: it passes, or refuses.
Check(c) ==
    /\ pc[c] = "check"
    /\ \/ /\ checked' = checked \cup {sha[c]}
          /\ pc' = [pc EXCEPT ![c] = "claim"]
          /\ UNCHANGED wrong
       \/ Refuse(c) /\ UNCHANGED checked
    /\ UNCHANGED <<head, base, mergedOn, late, merged, mergedAt, rows, sha, after, held, result,
                   twice>>

\* The row before the request: refused while the head has one. Under NoClaim no row is read.
Claim(c) ==
    /\ pc[c] = "claim"
    /\ IF rows[sha[c]] = "none" \/ Break = "NoClaim"
       THEN /\ rows' = [rows EXCEPT ![sha[c]] = "claimed"]
            /\ pc' = [pc EXCEPT ![c] = "reread"]
            /\ UNCHANGED wrong
       ELSE Refuse(c) /\ UNCHANGED rows
    /\ UNCHANGED <<head, base, mergedOn, late, merged, mergedAt, checked, sha, after, held,
                   result, twice>>

\* The second read, just before the request: a head or a base that changed since the check
\* frees the row and refuses, since nothing was sent. Under NoBase the base is not looked at.
Reread(c) ==
    /\ pc[c] = "reread"
    /\ IF head = sha[c] /\ (base = "trunk" \/ Break = "NoBase")
       THEN /\ pc' = [pc EXCEPT ![c] = "put"]
            /\ UNCHANGED <<rows, wrong>>
       ELSE /\ rows' = [rows EXCEPT ![sha[c]] = "none"]
            /\ Refuse(c)
    /\ UNCHANGED <<head, base, mergedOn, late, merged, mergedAt, checked, sha, after, held,
                   result, twice>>

\* The request goes to GitHub with the head read as its precondition (none under NoSha).
Put(c) ==
    /\ pc[c] = "put"
    /\ held' = held \cup {[c |-> c, s |-> IF Break = "NoSha" THEN None ELSE sha[c]]}
    /\ twice' = (twice \/ \E r \in held : r.s = sha[c] \/ (merged = "framework" /\ mergedAt = sha[c]))
    /\ pc' = [pc EXCEPT ![c] = "wait"]
    /\ UNCHANGED <<head, base, mergedOn, late, merged, mergedAt, checked, rows, sha, after,
                   result, wrong>>

\* GitHub does a request: it merges only an open pull request whose head is the request's,
\* into whatever base it has then. Its answer goes to the caller still waiting on it, else
\* nowhere.
Land(r) ==
    /\ r \in held
    /\ held' = held \ {r}
    /\ LET merges == merged = "no" /\ (r.s = None \/ r.s = head) IN
       /\ IF merges
          THEN merged' = "framework" /\ mergedAt' = head /\ mergedOn' = base
          ELSE UNCHANGED <<merged, mergedAt, mergedOn>>
       /\ IF r.c # "none"
          THEN result' = [result EXCEPT ![r.c] = IF merges THEN "merged" ELSE "refused"]
          ELSE UNCHANGED result
    /\ UNCHANGED <<head, base, late, checked, rows, pc, sha, after, twice, wrong>>

\* The answer comes: merged settles the row verified; a refusal frees its head (settled
\* failed with no act, `free: true`).
Answer(c) ==
    /\ pc[c] = "wait" /\ result[c] # "none"
    /\ result' = [result EXCEPT ![c] = "none"]
    /\ IF result[c] = "merged"
       THEN /\ rows' = [rows EXCEPT ![sha[c]] = "verified"]
            /\ pc' = [pc EXCEPT ![c] = "idle"]
            /\ UNCHANGED wrong
       ELSE /\ rows' = [rows EXCEPT ![sha[c]] = "none"]
            /\ Refuse(c)
    /\ UNCHANGED <<head, base, mergedOn, late, merged, mergedAt, checked, sha, after, held,
                   twice>>

\* The answer is lost, before or after GitHub does the request: the call answers unknown and
\* its row settles unknown with its head kept. Under FreeLost the head is freed.
Lose(c) ==
    /\ pc[c] = "wait"
    /\ rows' = [rows EXCEPT ![sha[c]] = IF Break = "FreeLost" THEN "none" ELSE "unknown"]
    /\ pc' = [pc EXCEPT ![c] = "idle"]
    /\ result' = [result EXCEPT ![c] = "none"]
    /\ held' = {IF r.c = c THEN [r EXCEPT !.c = "none"] ELSE r : r \in held}
    /\ UNCHANGED <<head, base, mergedOn, late, merged, mergedAt, checked, sha, after, twice,
                   wrong>>

\* A restart: every call goes; a row still claimed ends interrupted, its head kept. GitHub
\* keeps what it holds.
Restart ==
    /\ pc' = [c \in Callers |-> "idle"]
    /\ rows' = [h \in Heads |-> IF rows[h] = "claimed" THEN "interrupted" ELSE rows[h]]
    /\ held' = {[r EXCEPT !.c = "none"] : r \in held}
    /\ result' = [c \in Callers |-> "none"]
    /\ UNCHANGED <<head, base, mergedOn, late, merged, mergedAt, checked, sha, after, twice,
                   wrong>>

\* A person pushes a new head, retargets the pull request, or merges in GitHub's page.
Push ==
    /\ merged = "no" /\ head < MaxHead
    /\ head' = head + 1
    /\ UNCHANGED <<base, mergedOn, late, merged, mergedAt, checked, rows, pc, sha, after, held,
                   result, twice, wrong>>

\* `late` marks the window the second read cannot close: a retarget while a request of ours,
\* past that read, is on its way.
Retarget ==
    /\ merged = "no"
    /\ base' = IF base = "trunk" THEN "other" ELSE "trunk"
    /\ late' = (late \/ held # {} \/ \E c \in Callers : pc[c] = "put")
    /\ UNCHANGED <<head, mergedOn, merged, mergedAt, checked, rows, pc, sha, after, held, result,
                   twice, wrong>>

PersonMerges ==
    /\ merged = "no"
    /\ merged' = "person" /\ mergedAt' = head /\ mergedOn' = base
    /\ UNCHANGED <<head, base, late, checked, rows, pc, sha, after, held, result, twice, wrong>>

Next ==
    \/ \E c \in Callers :
          Read(c) \/ Check(c) \/ Claim(c) \/ Reread(c) \/ Put(c) \/ Answer(c) \/ Lose(c)
    \/ \E r \in held : Land(r)
    \/ Restart \/ Push \/ Retarget \/ PersonMerges

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------

TypeOK ==
    /\ head \in Heads
    /\ base \in {"trunk", "other"}
    /\ mergedOn \in {"none", "trunk", "other"}
    /\ late \in BOOLEAN
    /\ merged \in {"no", "framework", "person"}
    /\ mergedAt \in Heads \cup {None}
    /\ checked \subseteq Heads
    /\ rows \in [Heads -> {"none", "claimed", "verified", "unknown", "interrupted"}]
    /\ pc \in [Callers -> {"idle", "check", "claim", "reread", "put", "wait"}]
    /\ sha \in [Callers -> Heads \cup {None}]
    /\ after \in [Callers -> BOOLEAN]
    /\ held \subseteq [c : Callers \cup {"none"}, s : Heads \cup {None}]
    /\ result \in [Callers -> {"none", "merged", "refused"}]
    /\ twice \in BOOLEAN
    /\ wrong \in BOOLEAN

\* The framework merges only a head the app's check passed.
MergedChecked == merged = "framework" => mergedAt \in checked

\* The framework merges only into the trunk, unless a person retargeted the pull request while
\* a request of ours was on its way: the window GitHub's API leaves open.
MergedTrunk == (merged = "framework" /\ mergedOn # "trunk") => late

\* A request never goes for a head while an earlier one for it may still land or has merged:
\* a lost answer and its retry never send a second that could merge.
NoSecondRequest == ~twice

\* A call that began once the pull request was merged answers ok or already_merged, never a
\* refusal.
MergedAnswersOk == ~wrong

=============================================================================
