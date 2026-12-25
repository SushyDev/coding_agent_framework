------------------------------- MODULE HostGit -------------------------------
(***************************************************************************)
(* A branch's work between the workstation and the other hosts (F-891,     *)
(* unit 6). An agent on a host works in a worktree of that host's own      *)
(* checkout. Hosts have no login to the git forge: the workstation runs    *)
(* git over ssh, pushes to a host what an agent there starts from, and     *)
(* fetches what it committed. The rules:                                   *)
(*                                                                         *)
(* 1. A branch has one holder over all hosts: a row in the instance, taken *)
(*    when the start is asked. No host's own list of worktrees decides it. *)
(* 2. A start names the commit it begins at. The workstation pushes it to  *)
(*    the host under a ref of its own, and the worktree is made only when  *)
(*    the host has it. It never begins at what the host happens to have.   *)
(* 3. A host's copy of trunk moves forward only. A push that was given up  *)
(*    here may still arrive there, after a newer one: it is refused.       *)
(* 4. Each start's commits are fetched into a ref of their own, which      *)
(*    names the host, the branch and the start that made the worktree. So  *)
(*    the late work of an agent that was given up never replaces           *)
(*    another's, nor is replaced.                                          *)
(* 5. The report names the commit it ended at. A landing takes the branch  *)
(*    only once the ref fetched here holds that commit.                    *)
(*    A branch that does not land yet can be released once that commit is  *)
(*    fetched: its holder's row goes, and another start may go on with it. *)
(*    From then on the older start's report no longer lands, unless each   *)
(*    later start was given up.                                            *)
(* 6. A worktree is removed on its host by an order that names the commit  *)
(*    fetched. The host removes it, and the branch with it, only if its    *)
(*    process ended and the branch still ends there.                       *)
(* 7. git lets one worktree of a checkout hold a branch. So a start on a   *)
(*    host where an older worktree still holds it waits until that one is  *)
(*    removed.                                                             *)
(*                                                                         *)
(* Models CodingAgentFramework.HostGit: the pushes, the worktree, the      *)
(* fetch and the removal on a host; and                                    *)
(* CodingAgentFramework.HostGit.Starts: the row of a branch's holder,      *)
(* which takes over from the local list of                                 *)
(* CodingAgentFramework.Sessions.Worktree.branch_free/3 in unit 7.         *)
(*                                                                         *)
(* What it abstracts. One branch and trunk. A tip is the set of commits    *)
(* it reaches, so a merge and a squash look the same. How orders and facts *)
(* cross, and what a cut, a crash or a power loss does to them, is         *)
(* Link.tla's; here each step may come late, which is what a cut looks     *)
(* like. A fetch is one step: it writes its ref here at its end or not at  *)
(* all, and its process here is ended when it is given up. A push is two,  *)
(* because its other half runs on the host. A branch that its agent        *)
(* rewrites is not modeled: the fetch follows it, as the agent wished.     *)
(* Nor is a resume, which goes on in the same worktree under the same ref; *)
(* who asks for a release, or for a removal, which here comes in the end;  *)
(* the same agent started again in its own worktree; a host whose disk     *)
(* is lost; a commit that a power loss took; and uncommitted files.        *)
(*                                                                         *)
(* Fairness: all that the framework does, and an agent's end. A commit, a  *)
(* start, a give-up, a release and another's landing get none.             *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one rule and has *)
(* a Break_HostGit_<value>.cfg that TLC must fail.                         *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Hosts,
    MaxStarts,  \* starts on the branch, each with a fence of its own
    MaxCommits, \* commits of one agent
    MaxOthers,  \* landings of other branches on trunk
    Break       \* "none", or the rule removed (see Breaks)

Breaks == {
    "none",
    "LocalList",      \* only the worktrees of the same host say whether the branch is held
    "AnyBase",        \* the worktree is made at whatever of the commit the host has
    "TrunkForced",    \* a push that arrives late moves a host's trunk back
    "OneRef",         \* the fetched ref names the host and the branch, and no fence
    "LandFetched",    \* a landing takes what was fetched last, whatever the report names
    "LandOlder",      \* the older start's branch lands though a later start took it over
    "RemoveAtEnd",    \* a host removes a worktree when its process has ended
    "BesideOld"       \* a worktree is made beside an older one that holds the branch
}

ASSUME /\ MaxStarts \in Nat \ {0} /\ MaxCommits \in Nat /\ MaxOthers \in Nat
       /\ Break \in Breaks

Fences == 1..MaxStarts
\* Commits: 0 is where trunk began, f * 10 + n is an agent's, 100 + n another branch's.
Mine(f) == {f * 10 + n : n \in 1..MaxCommits}
Commits == {0} \cup UNION {Mine(f) : f \in Fences} \cup {100 + n : n \in 1..MaxOthers}

VARIABLES
    \* On the workstation.
    trunk,   \* trunk's commits
    others,  \* landings of other branches so far
    fence,   \* the starts asked so far
    holder,  \* the fence that holds the branch, or 0
    at,      \* f -> its host (any host while it is not asked)
    base,    \* f -> the commits it was asked to begin at
    given,   \* the starts a person gave up
    told,    \* f -> the instance knows that its process ended, and the commit it ended at
    got,     \* f -> the commits of the ref fetched for it
    landed,  \* the starts whose branch landed
    \* On the hosts.
    copy,    \* h -> its copy of trunk
    late,    \* h -> pushes of trunk on their way: the values they carry
    has,     \* f -> the base's commits that arrived on its host
    st,      \* f -> "none", "asked", "live", "ended" or "void" (given up before it was made)
    tip,     \* f -> the commits of its branch there
    tree     \* the starts whose worktree is on its host

here == <<trunk, others, fence, holder, at, base, given, told, got, landed>>
there == <<copy, late, has, st, tip, tree>>
vars == <<here, there>>

Init ==
    /\ trunk = {0} /\ others = 0 /\ fence = 0 /\ holder = 0
    /\ at = [f \in Fences |-> CHOOSE h \in Hosts : TRUE]
    /\ base = [f \in Fences |-> {}]
    /\ given = {} /\ landed = {}
    /\ told = [f \in Fences |-> FALSE]
    /\ got = [f \in Fences |-> {}]
    /\ copy = [h \in Hosts |-> {0}]
    /\ late = [h \in Hosts |-> {}]
    /\ has = [f \in Fences |-> {}]
    /\ st = [f \in Fences |-> "none"]
    /\ tip = [f \in Fences |-> {}]
    /\ tree = {}

-----------------------------------------------------------------------------
\* Trunk.

OtherLands ==
    /\ others < MaxOthers
    /\ others' = others + 1 /\ trunk' = trunk \cup {100 + others + 1}
    /\ UNCHANGED <<fence, holder, at, base, given, told, got, landed, there>>

\* A push of trunk starts. One given up here may still run there, so two may be on their way.
PushTrunk(h) ==
    /\ copy[h] # trunk /\ trunk \notin late[h] /\ Cardinality(late[h]) < 2
    /\ late' = [late EXCEPT ![h] = @ \cup {trunk}]
    /\ UNCHANGED <<here, copy, has, st, tip, tree>>

TrunkArrives(h) ==
    \E p \in late[h] :
        /\ late' = [late EXCEPT ![h] = @ \ {p}]
        /\ copy' = IF copy[h] \subseteq p \/ Break = "TrunkForced"
                     THEN [copy EXCEPT ![h] = p] ELSE copy
        /\ UNCHANGED <<here, has, st, tip, tree>>

-----------------------------------------------------------------------------
\* A start.

Free(h) ==
    IF Break = "LocalList"
      THEN \A f \in tree : at[f] # h
      ELSE holder = 0

\* It begins at trunk, or goes on from what was fetched of the one before.
Ask(h) ==
    /\ fence < MaxStarts /\ Free(h)
    /\ LET f == fence + 1 IN
       /\ fence' = f /\ holder' = f
       /\ at' = [at EXCEPT ![f] = h]
       /\ \E b \in {trunk} \cup {trunk \cup got[g] : g \in 1..fence} :
             base' = [base EXCEPT ![f] = b]
       /\ st' = [st EXCEPT ![f] = "asked"]
    /\ UNCHANGED <<trunk, others, given, told, got, landed, copy, late, has, tip, tree>>

PushBase(f) ==
    /\ st[f] = "asked" /\ has[f] # base[f]
    /\ has' = [has EXCEPT ![f] = base[f]]
    /\ UNCHANGED <<here, copy, late, st, tip, tree>>

Make(f) ==
    /\ st[f] = "asked"
    /\ has[f] = base[f] \/ Break = "AnyBase"
    /\ (\A g \in tree : at[g] # at[f]) \/ Break = "BesideOld"
    /\ st' = [st EXCEPT ![f] = "live"]
    /\ tip' = [tip EXCEPT ![f] = has[f] \cup (base[f] \cap copy[at[f]])]
    /\ tree' = tree \cup {f}
    /\ UNCHANGED <<here, copy, late, has>>

-----------------------------------------------------------------------------
\* The work.

Commit(f) ==
    /\ st[f] = "live"
    /\ \E c \in Mine(f) \ tip[f] :
        /\ \A d \in Mine(f) \ tip[f] : c <= d
        /\ tip' = [tip EXCEPT ![f] = @ \cup {c}]
    /\ UNCHANGED <<here, copy, late, has, st, tree>>

End(f) ==
    /\ st[f] = "live" /\ st' = [st EXCEPT ![f] = "ended"]
    /\ UNCHANGED <<here, copy, late, has, tip, tree>>

\* The fact of the end arrives, with the commit the branch ends at.
Tell(f) ==
    /\ st[f] = "ended" /\ ~told[f] /\ told' = [told EXCEPT ![f] = TRUE]
    /\ UNCHANGED <<trunk, others, fence, holder, at, base, given, got, landed, there>>

Fetch(f) ==
    /\ f \in tree /\ got[f] # tip[f]
    /\ got' = [g \in Fences |->
                 IF g = f \/ (Break = "OneRef" /\ g \in 1..fence /\ at[g] = at[f]) THEN tip[f]
                 ELSE got[g]]
    /\ UNCHANGED <<trunk, others, fence, holder, at, base, given, told, landed, there>>

\* A person gives the agent up. The branch is free for another; what the old one still does is
\* fetched and kept. One that was not made yet is not made.
GiveUp(f) ==
    /\ st[f] \in {"asked", "live", "ended"} /\ ~told[f] /\ f \notin given
    /\ given' = given \cup {f}
    /\ holder' = IF holder = f THEN 0 ELSE holder
    /\ st' = IF st[f] = "asked" THEN [st EXCEPT ![f] = "void"] ELSE st
    /\ UNCHANGED <<trunk, others, fence, at, base, told, got, landed, copy, late, has, tip, tree>>

\* The branch is let go with no landing. The commits it ended at are here, for the next start.
Release(f) ==
    /\ holder = f /\ told[f] /\ got[f] = tip[f]
    /\ holder' = 0
    /\ UNCHANGED <<trunk, others, fence, at, base, given, told, got, landed, there>>

\* The branch lands, and its holder's row goes. One that a later start took over does not.
Land(f) ==
    /\ told[f] /\ f \notin given /\ f \notin landed
    /\ (\A g \in (f + 1)..fence : g \in given) \/ Break = "LandOlder"
    /\ got[f] = tip[f] \/ Break = "LandFetched"
    /\ trunk' = trunk \cup got[f] /\ landed' = landed \cup {f}
    /\ holder' = IF holder = f THEN 0 ELSE holder
    /\ UNCHANGED <<others, fence, at, base, given, told, got, there>>

\* The order to remove names the commit fetched; the host compares it with the branch.
Remove(f) ==
    /\ f \in tree /\ st[f] = "ended"
    /\ (told[f] /\ got[f] = tip[f]) \/ Break = "RemoveAtEnd"
    /\ tree' = tree \ {f}
    /\ UNCHANGED <<here, copy, late, has, st, tip>>

-----------------------------------------------------------------------------

Next ==
    \/ OtherLands
    \/ \E h \in Hosts : PushTrunk(h) \/ TrunkArrives(h) \/ Ask(h)
    \/ \E f \in Fences :
         \/ PushBase(f) \/ Make(f) \/ Commit(f) \/ End(f) \/ Tell(f)
         \/ Fetch(f) \/ GiveUp(f) \/ Release(f) \/ Land(f) \/ Remove(f)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A h \in Hosts : WF_vars(PushTrunk(h)) /\ WF_vars(TrunkArrives(h))
    /\ \A f \in Fences :
         /\ WF_vars(PushBase(f)) /\ WF_vars(Make(f)) /\ WF_vars(End(f)) /\ WF_vars(Tell(f))
         /\ WF_vars(Fetch(f)) /\ WF_vars(Land(f)) /\ WF_vars(Remove(f))

-----------------------------------------------------------------------------

TypeOK ==
    /\ trunk \subseteq Commits /\ others \in 0..MaxOthers
    /\ fence \in 0..MaxStarts /\ holder \in 0..MaxStarts
    /\ at \in [Fences -> Hosts] /\ base \in [Fences -> SUBSET Commits]
    /\ given \subseteq Fences /\ landed \subseteq Fences
    /\ told \in [Fences -> BOOLEAN] /\ got \in [Fences -> SUBSET Commits]
    /\ copy \in [Hosts -> SUBSET Commits] /\ late \in [Hosts -> SUBSET SUBSET Commits]
    /\ has \in [Fences -> SUBSET Commits] /\ tip \in [Fences -> SUBSET Commits]
    /\ st \in [Fences -> {"none", "asked", "live", "ended", "void"}] /\ tree \subseteq Fences

\* One agent at a time works on the branch, those that were given up aside.
OneHolder == Cardinality({f \in Fences \ given : st[f] \in {"asked", "live"}}) <= 1

\* git holds: one worktree of a host's checkout has the branch.
OneTree == \A f, g \in tree : at[f] = at[g] => f = g

\* An agent begins at the commit it was asked to begin at.
RightBase == \A f \in Fences : st[f] \in {"live", "ended"} => base[f] \subseteq tip[f]

\* What landed is all that the report named.
LandedWhole == \A f \in landed : tip[f] \subseteq trunk

\* A start lands only when each later start was given up, also after a later one was released.
LandsInOrder ==
    [][\A f \in landed' \ landed : \A g \in (f + 1)..fence : g \in given]_vars

\* A commit whose worktree is gone is on the workstation, under the ref of its own start.
NoneLost == \A f \in Fences : (st[f] = "ended" /\ f \notin tree) => got[f] = tip[f]

\* A host's trunk never moves back.
TrunkForward == [][\A h \in Hosts : copy[h] \subseteq copy'[h]]_vars

\* In the end every host has trunk, every start was made or voided, each landed that was not given
\* up nor taken over by a later one, and no worktree is left.
TrunkFollows == <>[](\A h \in Hosts : copy[h] = trunk)
AllDone ==
    <>[](/\ tree = {}
         /\ \A f \in 1..fence :
              \/ st[f] = "void"
              \/ /\ st[f] = "ended"
                 /\ f \in given \cup landed \/ \E g \in (f + 1)..fence : g \notin given)

=============================================================================
