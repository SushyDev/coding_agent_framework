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
(*    fetched last, also when the end is another one. The host removes it, *)
(*    and the branch with it, only if its process ended and the branch    *)
(*    still ends there.                                                   *)
(* 7. git lets one worktree of a checkout hold a branch. So a start on a   *)
(*    host where an older worktree still holds it waits until that one is  *)
(*    removed.                                                             *)
(* 8. The head that a report names is read once every process that a run of*)
(*    the start left in its group is gone, those of earlier runs too. It   *)
(*    counts for its own run alone. A process that left its group can still*)
(*    commit after that, and may rewrite the branch. Then nothing lands,   *)
(*    until a person names the commit that is the end: the told one, or the*)
(*    one that a fetch brought since. The other one stays here under a ref *)
(*    of its own, which no step removes. A run that begins later has an end*)
(*    of its own, which is fetched again.                                  *)
(* 9. The same name may take its tree up again, as a resume does. It takes *)
(*    the branch again first. A start whose removal was asked is over: it  *)
(*    is taken up again only after the host refused the removal. After no  *)
(*    answer, the removal is asked again.                                  *)
(* 10. A removal that was given up may still run on the host. So taking a  *)
(*    tree up again gives the use a number. The instance writes it first,  *)
(*    then marks it on the host, and orders the start only once the mark   *)
(*    was answered. A mark with no answer is asked again with the same     *)
(*    number. The host's mark only rises, and it answers `gone` when the   *)
(*    tree is not there: then the start is over, at the end it had. A      *)
(*    person may stop it until it is ordered. The end that was told is the *)
(*    end until the instance hears that the new run began: the host may    *)
(*    refuse the order, and then no other end is ever told.                *)
(*    A removal names the instance's newest number. The host refuses one   *)
(*    that is lower than its mark.                                         *)
(* 11. A fact that would tell the end may never come: a person passed over *)
(*    it, or the host lost its store. Then a person may say that nothing of*)
(*    the agent runs there. The end is the commit that a fetch brings which*)
(*    began after that word. A head that comes before that is the end. One *)
(*    that comes after it changes nothing.                                 *)
(* 12. A give-up moves the agent's fence in the row of the host that it    *)
(*    leaves, too. A message on its way there settles by that row.         *)
(*    A start whose end was told, and never fetched, may be given up while *)
(*    its host is away, so no branch waits for a host that stays away. The *)
(*    answer names that commit. If the host comes back, it is fetched under*)
(*    its own ref before its worktree goes, and it does not land.          *)
(*    If the host has the commit no more, its word on that ends the        *)
(*    cleanup, and the person is told. A cleanup is of the start's own tree,*)
(*    never of the branch, which another start may have there by then.     *)
(* 13. A project's setup runs before the first agent of a tree (see        *)
(*    HostSeat.tla). Before its first command it writes at the tree that it*)
(*    is setting it up, and at which commit. Its end takes that word away. *)
(*    No agent starts while the word stands. So files in such a tree are   *)
(*    the setup's, and a removal clears them, if the branch is still at    *)
(*    that commit. A tree with no such word is never cleared: an agent may *)
(*    have worked there, started by a node that knows no setup.            *)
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
(* all, and its process here is ended when it is given up. With Words it is*)
(* two, since a word may come in between. A push is two,                   *)
(* because its other half runs on the host. A branch that its agent        *)
(* rewrites while it works is not modeled: the fetch follows it, as the    *)
(* agent wished. One rewritten after its head was told is (Rewrites).      *)
(* A choice is one step: it first brings the told commit and writes the ref*)
(* of its own, which nothing else reads, and then compares both commits    *)
(* with the row, in the transaction that changes it.                       *)
(* Nor is who asks for a release, or for a removal, which here comes in    *)
(* the end; nor a host whose disk is lost, nor a commit that a power loss  *)
(* took. Uncommitted files are there or not: a removal is refused while    *)
(* they are, and a person cleans them in the end.                          *)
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
    MaxRuns,    \* uses of one start's tree, and so its runs
    Leaves,     \* TRUE: an agent may leave processes behind, which commit
    Cuts,       \* TRUE: a removal may be given up here and still run there
    Joins,      \* TRUE: two pairs of steps are one step each (see ReadTells and RemovesNow)
    Words,      \* TRUE: a fact that tells an end may never come, and a person's word does
    Setup,      \* TRUE: a setup may run in a new tree before its agent
    Rewrites,   \* TRUE: a process that was left may rewrite the branch after the head was told
    Drops,      \* TRUE: a start whose end was told, and is not here, may be given up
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
    "BesideOld",      \* a worktree is made beside an older one that holds the branch
    "HeadAtEnd",      \* the head is read when the agent's own process has ended
    "OwnGroup",       \* the head waits for the last run's group alone
    "AnyRun",         \* the head of an earlier run counts
    "WordAny",        \* a person is offered a commit that was fetched before the end was told
    "ToldDropped",    \* the fetched commit is chosen, and the told one gets no ref
    "FetchedDropped", \* the told commit is chosen, and the fetched one gets no ref
    "DroppedUnfetched", \* what a start had told when it was given up is fetched no more
    "GoneWaits",      \* the cleanup of a start waits for a commit that its host has no more
    "ByBranch",       \* a cleanup takes the tree that has the branch, whichever start made it
    "ChoiceStays",    \* a new run's end gets no fetch where a person chose for an earlier one
    "AnyUse",         \* a removal names no use of the tree
    "MarkFirst",      \* the host's mark is raised before the instance wrote the number
    "StartUnmarked",  \* the start is ordered before the mark was answered
    "OutcomeAwaited", \* a start whose order's outcome never comes stays ordered
    "EarlyFetch",     \* a fetch that began before the word gives the end
    "EndForgotten",   \* the end that was told counts no more once a new run is ordered
    "OldFenceStays",  \* a give-up does not move the fence in the row of the host it leaves
    "ClearsUnsaid",   \* a removal clears any tree whose setup is not marked as done
    "BesideSetting"   \* an agent starts while the word of a setup stands
}

ASSUME /\ MaxStarts \in Nat \ {0} /\ MaxCommits \in Nat /\ MaxOthers \in Nat
       /\ MaxRuns \in Nat \ {0} /\ Leaves \in BOOLEAN /\ Cuts \in BOOLEAN
       /\ Words \in BOOLEAN /\ (Words => ~Joins)
       /\ Joins \in BOOLEAN /\ (Joins => MaxRuns = 1 /\ ~Leaves /\ ~Cuts)
       /\ Setup \in BOOLEAN /\ (Setup => ~Joins)
       /\ Rewrites \in BOOLEAN /\ (Rewrites => Leaves) /\ Drops \in BOOLEAN
       /\ Break \in Breaks

Fences == 1..MaxStarts
Runs == 1..MaxRuns
\* Commits: 0 is where trunk began, f * 10 + n is an agent's, 100 + n another branch's.
Mine(f) == {f * 10 + n : n \in 1..MaxCommits}
Commits == {0} \cup UNION {Mine(f) : f \in Fences} \cup {100 + n : n \in 1..MaxOthers}
\* A removal: the commit it names, and the use of the tree it was asked in.
Removals == [c : SUBSET Commits, u : Runs]

VARIABLES
    \* On the workstation.
    trunk,   \* trunk's commits
    others,  \* landings of other branches so far
    fence,   \* the starts asked so far
    holder,  \* the fence that holds the branch, or 0
    at,      \* f -> its host (any host while it is not asked)
    base,    \* f -> the commits it was asked to begin at
    given,   \* the starts a person gave up
    run,     \* f -> its run
    doubt,   \* the starts where a fact that would tell the end was passed over
    owe,     \* the starts whose end the next fetch gives, by a person's word
    way,     \* f -> a fetch on its way, as a set of one or none: the commits it brings, and
             \* whether it began after the word
    go,      \* f -> "no", or what became of its order to go on: "sent", "ran" or "refused". The
             \* instance knows that it is not "no", and hears which
    use,     \* f -> the number of its tree's newest use, as the instance wrote it
    told,    \* f -> the commit its last run ended at, as the instance takes it, or {}
    got,     \* f -> the commits of the ref fetched for it, or the told ones that a person chose
    last,    \* f -> what the last fetch brought, or {} since a new run began
    kept,    \* f -> the refs here of what a person did not choose
    landed,  \* the starts whose branch landed
    rem,     \* f -> its removal: "none", "asked", "refused" or "gone"
    seen,    \* h -> the fence in the instance's row of the agent on that host
    \* On the hosts.
    copy,    \* h -> its copy of trunk
    mark,    \* f -> the use that is marked at its tree
    late,    \* h -> pushes of trunk on their way: the values they carry
    has,     \* f -> the base's commits that arrived on its host
    st,      \* f -> "none", "asked", "setup" (its tree is made, and no agent began), "live",
             \* "ended", "void" (given up before it was made),
             \* "again" (its new use is written here), "marked" (and the host answered it) or
             \* "sent" (and it is ordered)
    tip,     \* f -> the commits of its branch there
    tree,    \* the starts whose worktree is on its host
    rest,    \* f -> the runs that left a process in their group
    read,    \* f -> the head of its last run was read
    heads,   \* f -> heads on their way to the instance: <<run, commits>>
    dirty,   \* the starts whose worktree has uncommitted files
    sets,    \* f -> what its tree says of a setup: "no" word, "setting" or "done"
    cur,     \* f -> the removal whose answer the instance waits for, as a set of one or none
    cut,     \* f -> removals that it gave up, and that may still run
    \* Ghosts.
    worked,  \* the starts whose agent ran
    said,    \* f -> the commit that the node told for its last run
    stray    \* the starts where a process that left its group committed after the head was read

\* What few steps change.
aside == <<sets, worked, cur, cut, stray>>
picks == <<last, kept>>
byword == <<doubt, owe, way, picks>>
here == <<trunk, others, fence, holder, at, byword, base, given, run, use, go, told, got, landed, rem, seen,
          said>>
there == <<copy, mark, late, has, st, tip, tree, rest, read, heads, dirty, aside>>
vars == <<here, there>>

Init ==
    /\ trunk = {0} /\ others = 0 /\ fence = 0 /\ holder = 0
    /\ at = [f \in Fences |-> CHOOSE h \in Hosts : TRUE]
    /\ base = [f \in Fences |-> {}]
    /\ given = {} /\ landed = {} /\ dirty = {} /\ stray = {}
    /\ sets = [f \in Fences |-> "no"] /\ worked = {}
    /\ run = [f \in Fences |-> 1] /\ use = run /\ mark = run
    /\ go = [f \in Fences |-> "no"]
    /\ doubt = {} /\ owe = {} /\ way = [f \in Fences |-> {}]
    /\ rem = [f \in Fences |-> "none"]
    /\ told = [f \in Fences |-> {}] /\ said = told
    /\ got = [f \in Fences |-> {}] /\ last = got /\ kept = got
    /\ seen = [h \in Hosts |-> 0]
    /\ copy = [h \in Hosts |-> {0}]
    /\ late = [h \in Hosts |-> {}]
    /\ has = [f \in Fences |-> {}]
    /\ st = [f \in Fences |-> "none"]
    /\ tip = [f \in Fences |-> {}]
    /\ tree = {}
    /\ rest = [f \in Fences |-> {}] /\ read = [f \in Fences |-> FALSE]
    /\ heads = [f \in Fences |-> {}]
    /\ cur = [f \in Fences |-> {}] /\ cut = [f \in Fences |-> {}]

-----------------------------------------------------------------------------
\* Trunk.

OtherLands ==
    /\ others < MaxOthers
    /\ others' = others + 1 /\ trunk' = trunk \cup {100 + others + 1}
    /\ UNCHANGED <<fence, holder, at, byword, base, given, run, use, go, told, got, landed, rem,
                   seen, said, there>>

\* What a push of trunk leaves as it is.
Still == <<mark, has, st, tip, tree, rest, read, heads, dirty, aside>>

\* A push of trunk starts. One given up here may still run there, so two may be on their way.
PushTrunk(h) ==
    /\ copy[h] # trunk /\ trunk \notin late[h] /\ Cardinality(late[h]) < 2
    /\ late' = [late EXCEPT ![h] = @ \cup {trunk}]
    /\ UNCHANGED <<here, copy, Still>>

TrunkArrives(h) ==
    \E p \in late[h] :
        /\ late' = [late EXCEPT ![h] = @ \ {p}]
        /\ copy' = IF copy[h] \subseteq p \/ Break = "TrunkForced"
                     THEN [copy EXCEPT ![h] = p] ELSE copy
        /\ UNCHANGED <<here, Still>>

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
       /\ at' = [at EXCEPT ![f] = h] /\ seen' = [seen EXCEPT ![h] = f]
       /\ \E b \in {trunk} \cup {trunk \cup got[g] : g \in 1..fence} :
             base' = [base EXCEPT ![f] = b]
       /\ st' = [st EXCEPT ![f] = "asked"]
    /\ UNCHANGED <<trunk, others, byword, given, run, use, go, told, got, landed, rem, said>>
    /\ UNCHANGED <<copy, mark, late, has, tip, tree, rest, read, heads, dirty, aside>>

PushBase(f) ==
    /\ st[f] = "asked" /\ has[f] # base[f]
    /\ has' = [has EXCEPT ![f] = base[f]]
    /\ UNCHANGED <<here, copy, mark, late, st, tip, tree, rest, read, heads, dirty, sets, worked,
                   cur, cut,
                   stray>>

Make(f) ==
    /\ st[f] = "asked"
    /\ has[f] = base[f] \/ Break = "AnyBase"
    /\ (\A g \in tree : at[g] # at[f]) \/ Break = "BesideOld"
    /\ st' = [st EXCEPT ![f] = IF Setup THEN "setup" ELSE "live"]
    /\ worked' = IF Setup THEN worked ELSE worked \cup {f}
    /\ tip' = [tip EXCEPT ![f] = has[f] \cup (base[f] \cap copy[at[f]])]
    /\ tree' = tree \cup {f}
    /\ UNCHANGED <<here, copy, mark, late, has, rest, read, heads, dirty, sets, cur, cut, stray>>

\* The setup writes its word. After a restart of the node it finds it, and begins again.
SetupBegins(f) ==
    /\ st[f] = "setup" /\ sets[f] = "no"
    /\ sets' = [sets EXCEPT ![f] = "setting"]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tip, tree, rest, read, heads, dirty, worked,
                   cur, cut, stray>>

\* It leaves files that are not committed, or commits.
SetupWrites(f) ==
    /\ st[f] = "setup" /\ sets[f] = "setting"
    /\ \/ f \notin dirty /\ dirty' = dirty \cup {f} /\ UNCHANGED tip
       \/ /\ tip[f] = base[f] /\ Mine(f) # {} /\ UNCHANGED dirty
          /\ tip' = [tip EXCEPT ![f] = @ \cup {f * 10 + 1}]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tree, rest, read, heads, sets, worked, cur, cut,
                   stray>>

\* Its end takes the word away, in one step with the mark that it is done.
SetupEnds(f) ==
    /\ st[f] = "setup" /\ sets[f] = "setting" /\ f \notin dirty /\ tip[f] = base[f]
    /\ sets' = [sets EXCEPT ![f] = "done"]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tip, tree, rest, read, heads, dirty, worked,
                   cur, cut, stray>>

\* The start is refused, once nothing of its setup runs. Its base is its end.
SetupFails(f) ==
    /\ st[f] = "setup" /\ st' = [st EXCEPT ![f] = "ended"]
    /\ told' = [told EXCEPT ![f] = base[f]] /\ said' = [said EXCEPT ![f] = base[f]]
    /\ read' = [read EXCEPT ![f] = TRUE]
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, go, got, landed,
                   rem, seen>>
    /\ UNCHANGED <<copy, mark, late, has, tip, tree, rest, heads, dirty, sets, worked, cur, cut,
                   stray>>

\* No agent starts in a tree whose setup says that it is not done.
Ready(f) == sets[f] # "setting" \/ Break = "BesideSetting"

\* The tree's first agent. With no word there, its project has no setup, or its node knows none.
First(f) ==
    /\ st[f] = "setup" /\ Ready(f)
    /\ st' = [st EXCEPT ![f] = "live"] /\ worked' = worked \cup {f}
    /\ UNCHANGED <<here, copy, mark, late, has, tip, tree, rest, read, heads, dirty, sets, cur, cut,
                   stray>>

Sets(f) == SetupBegins(f) \/ SetupWrites(f) \/ SetupEnds(f) \/ SetupFails(f) \/ First(f)

\* No process of the start's last run is the agent's any more, and no new one began.
Idle(f) == st[f] \in {"ended", "again", "marked", "sent"}

\* The start is not to go on, as the instance knows it.
Over(f) == st[f] = "ended" /\ go[f] = "no"

\* The same start is to go on in its tree: a resume, or the same name again. The branch is taken
\* again, and the number of the new use is written, in one transaction. The instance does not know
\* whether the tree is still there.
Again(f) ==
    /\ Break # "MarkFirst"
    /\ Over(f) /\ f \notin given \cup landed \cup owe /\ use[f] < MaxRuns
    /\ holder \in {0, f} /\ \A g \in (f + 1)..fence : g \in given
    /\ rem[f] \in {"none", "refused"}
    /\ st' = [st EXCEPT ![f] = "again"] /\ use' = [use EXCEPT ![f] = @ + 1] /\ holder' = f
    /\ UNCHANGED <<trunk, others, fence, at, byword, base, given, run, go, told, got, landed, rem,
                   seen, said>>
    /\ UNCHANGED <<copy, mark, late, has, tip, tree, rest, read, heads, dirty, aside>>

\* The host marks the use, or says that the tree is gone, and the instance hears it.
Marks(f) ==
    /\ st[f] = "again"
    /\ IF f \in tree
         THEN /\ mark' = [mark EXCEPT ![f] = use[f]]
              /\ st' = [st EXCEPT ![f] = "marked"] /\ UNCHANGED rem
         ELSE /\ rem' = [rem EXCEPT ![f] = "gone"]
              /\ st' = [st EXCEPT ![f] = "ended"] /\ UNCHANGED mark
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, go, told, got,
                   landed, seen, said>>
    /\ UNCHANGED <<copy, late, has, tip, tree, rest, read, heads, dirty, aside>>

\* The host marks the use and its answer is lost, or the mark arrives after its wait was given up.
\* One of an older number changes nothing, since the mark only rises.
MarksUnheard(f) ==
    /\ Cuts /\ f \in tree /\ mark[f] < use[f]
    /\ mark' = [mark EXCEPT ![f] = use[f]]
    /\ UNCHANGED <<here, copy, late, has, st, tip, tree, rest, read, heads, dirty, aside>>

\* The break: the host is marked with a number that the instance has not written, and the answer
\* that would make it write is lost.
MarksFirst(f) ==
    /\ Break = "MarkFirst" /\ st[f] = "ended" /\ f \in tree /\ use[f] < MaxRuns
    /\ mark' = [mark EXCEPT ![f] = use[f] + 1]
    /\ UNCHANGED <<here, copy, late, has, st, tip, tree, rest, read, heads, dirty, aside>>

\* The start is ordered. What an earlier run told is still the end.
GoesOn(f) ==
    /\ st[f] = "marked" \/ (Break = "StartUnmarked" /\ st[f] = "again")
    /\ st' = [st EXCEPT ![f] = "sent"] /\ go' = [go EXCEPT ![f] = "sent"]
    /\ IF Break = "EndForgotten"
         THEN told' = [told EXCEPT ![f] = {}] /\ said' = [said EXCEPT ![f] = {}]
         ELSE UNCHANGED <<told, said>>
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, got, landed,
                   rem, seen>>
    /\ UNCHANGED <<copy, mark, late, has, tip, tree, rest, read, heads, dirty, aside>>

\* The node starts the run, in a tree that is there. The head of an earlier run is read no more.
Begins(f) ==
    /\ st[f] = "sent" /\ f \in tree /\ Ready(f) /\ worked' = worked \cup {f}
    /\ st' = [st EXCEPT ![f] = "live"] /\ go' = [go EXCEPT ![f] = "ran"]
    /\ run' = [run EXCEPT ![f] = @ + 1] /\ read' = [read EXCEPT ![f] = FALSE]
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, use, told, got, landed,
                   rem, seen, said>>
    /\ UNCHANGED <<copy, mark, late, has, tip, tree, rest, heads, dirty, sets, cur, cut, stray>>

\* The node refuses the order, and no process ran: another commit of the app, a login, no tree.
Refuses(f) ==
    /\ st[f] = "sent"
    /\ st' = [st EXCEPT ![f] = "ended"] /\ go' = [go EXCEPT ![f] = "refused"]
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, told, got,
                   landed, rem, seen, said>>
    /\ UNCHANGED <<copy, mark, late, has, tip, tree, rest, read, heads, dirty, aside>>

\* The instance hears what became of the order. Only a run that began takes the end away, and what
\* was chosen with it: the new end gets a fetch of its own.
Hears(f) ==
    /\ go[f] \in {"ran", "refused"} /\ go' = [go EXCEPT ![f] = "no"]
    /\ IF go[f] = "ran"
         THEN /\ told' = [told EXCEPT ![f] = {}] /\ said' = [said EXCEPT ![f] = {}]
              /\ last' = IF Break = "ChoiceStays" THEN last ELSE [last EXCEPT ![f] = {}]
         ELSE UNCHANGED <<told, said, last>>
    /\ UNCHANGED <<trunk, others, fence, holder, at, doubt, owe, way, kept, base, given, run, use,
                   got, landed, rem, seen, there>>

\* A person stops it before it was ordered. The end that the run before told stays its end.
Stops(f) ==
    /\ st[f] \in {"again", "marked"} /\ st' = [st EXCEPT ![f] = "ended"]
    /\ UNCHANGED <<here, copy, mark, late, has, tip, tree, rest, read, heads, dirty, sets, worked,
                   cur, cut,
                   stray>>

-----------------------------------------------------------------------------
\* The work.

\* The agent commits, or a process that it left in its group. One that left the group may do so
\* after the head was read.
Commit(f) ==
    /\ f \in tree
    /\ \/ (st[f] = "live" \/ rest[f] # {}) /\ UNCHANGED stray
       \/ Leaves /\ read[f] /\ stray' = stray \cup {f}
    /\ \E c \in Mine(f) \ tip[f] :
        /\ \A d \in Mine(f) \ tip[f] : c <= d
        /\ tip' = [tip EXCEPT ![f] = @ \cup {c}]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tree, rest, read, heads, dirty, sets, worked,
                   cur, cut>>

\* A process that left its group puts another commit in the place of the last one.
Rewrite(f) ==
    /\ Rewrites /\ f \in tree /\ read[f] /\ stray' = stray \cup {f}
    /\ \E d \in Mine(f) \cap tip[f], c \in Mine(f) :
        /\ \A e \in Mine(f) \cap tip[f] : e <= d
        /\ c = d + 1 /\ tip' = [tip EXCEPT ![f] = (@ \ {d}) \cup {c}]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tree, rest, read, heads, dirty, sets, worked,
                   cur, cut>>

\* Files that are not committed come and go.
Files(f) ==
    /\ Cuts /\ st[f] = "live"
    /\ dirty' = IF f \in dirty THEN dirty \ {f} ELSE dirty \cup {f}
    /\ UNCHANGED <<here, copy, mark, late, has, st, tip, tree, rest, read, heads, aside>>

Clean(f) ==
    /\ Idle(f) /\ f \in dirty /\ dirty' = dirty \ {f}
    /\ UNCHANGED <<here, copy, mark, late, has, st, tip, tree, rest, read, heads, aside>>

End(f) ==
    /\ st[f] = "live" /\ st' = [st EXCEPT ![f] = "ended"]
    /\ \/ UNCHANGED rest
       \/ Leaves /\ rest' = [rest EXCEPT ![f] = @ \cup {run[f]}]
    /\ UNCHANGED <<here, copy, mark, late, has, tip, tree, read, heads, dirty, aside>>

\* The last process of a run's group is gone.
Quiet(f) ==
    /\ Idle(f)
    /\ \E r \in rest[f] : rest' = [rest EXCEPT ![f] = @ \ {r}]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tip, tree, read, heads, dirty, aside>>

\* The node reads the branch's head, and tells it.
Read(f) ==
    /\ ~Joins /\ Idle(f) /\ ~read[f] /\ read' = [read EXCEPT ![f] = TRUE]
    /\ \/ rest[f] = {} \/ Break = "HeadAtEnd"
       \/ Break = "OwnGroup" /\ run[f] \notin rest[f]
    /\ heads' = [heads EXCEPT ![f] = @ \cup {<<run[f], tip[f]>>}]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tip, tree, rest, dirty, aside>>

\* The facts of one agent come in turn: the head of a run comes after the word that it began.
Tell(f) ==
    \E m \in heads[f] :
        /\ go[f] = "ran" => m[1] < run[f]
        /\ heads' = [heads EXCEPT ![f] = @ \ {m}]
        /\ IF (m[1] = run[f] \/ Break = "AnyRun") /\ told[f] = {}
             THEN /\ told' = [told EXCEPT ![f] = m[2]] /\ said' = [said EXCEPT ![f] = m[2]]
                  /\ owe' = owe \ {f}
             ELSE UNCHANGED <<told, said, owe>>
        /\ UNCHANGED <<trunk, others, fence, holder, at, doubt, way, picks, base, given, run, use,
                   go, got, landed, rem, seen>>
        /\ UNCHANGED <<copy, mark, late, has, st, tip, tree, rest, read, dirty, aside>>

\* Read and Tell in one step. Read writes only `read` and `heads`. With one run and nothing left
\* behind, no step but Tell uses them, a give-up neither, and no commit moves the branch after the
\* end. So each Read could as well come right before its Tell.
ReadTells(f) ==
    /\ Joins /\ st[f] = "ended" /\ ~read[f] /\ read' = [read EXCEPT ![f] = TRUE]
    /\ told' = [told EXCEPT ![f] = tip[f]] /\ said' = [said EXCEPT ![f] = tip[f]]
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, go, got, landed,
                   rem, seen>>
    /\ UNCHANGED <<copy, mark, late, has, st, tip, tree, rest, heads, dirty, aside>>

\* A person passes over what the node told, or its store is lost: the outcome of an order to go on,
\* or the head of the last run. The run may have begun, so an earlier end counts no more.
Passes(f) ==
    /\ Words /\ doubt' = doubt \cup {f}
    /\ \/ /\ go[f] \in {"ran", "refused"} /\ UNCHANGED heads
          /\ go' = [go EXCEPT ![f] = IF Break = "OutcomeAwaited" THEN "unheard" ELSE "no"]
          /\ told' = [told EXCEPT ![f] = {}] /\ said' = [said EXCEPT ![f] = {}]
          /\ last' = [last EXCEPT ![f] = {}]
       \/ /\ go[f] \in {"no", "unheard"} /\ UNCHANGED <<go, told, said, last>>
          /\ \E m \in heads[f] : m[1] = run[f] /\ heads' = [heads EXCEPT ![f] = @ \ {m}]
    /\ UNCHANGED <<trunk, others, fence, holder, at, owe, way, kept, base, given, run, use, got, landed,
                   rem, seen>>
    /\ UNCHANGED <<copy, mark, late, has, st, tip, tree, rest, read, dirty, aside>>

\* A person looked on the host: nothing of the agent runs there.
Says(f) ==
    /\ f \in doubt \ owe /\ told[f] = {} /\ go[f] \in {"no", "unheard"}
    /\ st[f] = "ended" /\ rest[f] = {}
    /\ owe' = owe \cup {f}
    /\ way' = [way EXCEPT ![f] = {[c |-> m.c, after |-> FALSE] : m \in @}]
    /\ UNCHANGED <<trunk, others, fence, holder, at, doubt, picks, base, given, run, use, go, told, got,
                   landed, rem, seen, said, there>>

FetchBegins(f) ==
    /\ Words /\ f \in tree /\ way[f] = {} /\ (last[f] # tip[f] \/ f \in owe)
    /\ way' = [way EXCEPT ![f] = {[c |-> tip[f], after |-> f \in owe]}]
    /\ UNCHANGED <<trunk, others, fence, holder, at, doubt, owe, picks, base, given, run, use, go, told,
                   got, landed, rem, seen, said, there>>

FetchEnds(f) ==
    \E m \in way[f] :
        /\ way' = [way EXCEPT ![f] = {}] /\ got' = [got EXCEPT ![f] = m.c]
        /\ last' = [last EXCEPT ![f] = m.c]
        /\ IF f \in owe /\ (m.after \/ Break = "EarlyFetch")
             THEN /\ told' = [told EXCEPT ![f] = m.c] /\ said' = [said EXCEPT ![f] = m.c]
                  /\ owe' = owe \ {f}
             ELSE UNCHANGED <<told, said, owe>>
        /\ UNCHANGED <<trunk, others, fence, holder, at, doubt, kept, base, given, run, use, go, landed,
                       rem, seen, there>>

\* It is cut, or the app restarts. The word is written down, so the next one gives the end.
FetchCut(f) ==
    /\ way[f] # {} /\ way' = [way EXCEPT ![f] = {}]
    /\ UNCHANGED <<trunk, others, fence, holder, at, doubt, owe, picks, base, given, run, use, go, told,
                   got, landed, rem, seen, said, there>>

Fetch(f) ==
    /\ ~Words /\ f \in tree /\ last[f] # tip[f]
    /\ ~(Break = "DroppedUnfetched" /\ f \in given /\ told[f] # {})
    /\ last' = [last EXCEPT ![f] = tip[f]]
    /\ got' = [g \in Fences |->
                 IF g = f \/ (Break = "OneRef" /\ g \in 1..fence /\ at[g] = at[f]) THEN tip[f]
                 ELSE got[g]]
    /\ UNCHANGED <<trunk, others, fence, holder, at, doubt, owe, way, kept, base, given, run, use,
                   go, told, landed, rem, seen, said, there>>

\* Something committed after the head, so a person names the commit that is the end. A commit that
\* was fetched before the end was told is older, and is not offered. While the tree is there, so is
\* the told commit, whatever became of the branch.
Choose(f) ==
    /\ go[f] = "no" /\ told[f] # {} /\ got[f] \notin {{}, told[f]} /\ f \in tree
    /\ (got[f] = last[f] /\ ~(got[f] \subseteq told[f])) \/ Break = "WordAny"
    /\ \/ /\ told' = [told EXCEPT ![f] = got[f]] /\ UNCHANGED got
          /\ kept' = IF Break = "ToldDropped" THEN kept
                     ELSE [kept EXCEPT ![f] = @ \cup {told[f]}]
       \/ /\ got' = [got EXCEPT ![f] = told[f]] /\ UNCHANGED told
          /\ kept' = IF Break = "FetchedDropped" THEN kept
                     ELSE [kept EXCEPT ![f] = @ \cup {got[f]}]
    /\ UNCHANGED <<trunk, others, fence, holder, at, doubt, owe, way, last, base, given, run, use,
                   go, landed, rem, seen, said, there>>

\* The commit that the instance takes for the end is fetched.
Fetched(f) == told[f] # {} /\ got[f] = told[f]

\* A person gives the agent up. The branch is free for another; what the old one still does is
\* fetched and kept. One that was not made yet is not made.
GiveUp(f) ==
    /\ st[f] \in {"asked", "setup", "live"} \/ Idle(f)
    /\ \/ told[f] = {} \/ go[f] # "no"
       \/ Drops /\ Over(f) /\ ~Fetched(f) /\ f \notin landed
    /\ f \notin given
    /\ given' = given \cup {f}
    /\ holder' = IF holder = f THEN 0 ELSE holder
    /\ seen' = IF Break = "OldFenceStays" \/ seen[at[f]] > f THEN seen
               ELSE [seen EXCEPT ![at[f]] = f + 1]
    /\ st' = [st EXCEPT ![f] = IF @ = "asked" THEN "void"
                                   ELSE IF @ \in {"again", "marked"} THEN "ended" ELSE @]
    /\ UNCHANGED <<trunk, others, fence, at, byword, base, run, use, go, told, got, landed, rem,
                   said>>
    /\ UNCHANGED <<copy, mark, late, has, tip, tree, rest, read, heads, dirty, aside>>

\* The branch is let go with no landing. The commits it ended at are here, for the next start.
Release(f) ==
    /\ holder = f /\ Over(f) /\ Fetched(f)
    /\ holder' = 0
    /\ UNCHANGED <<trunk, others, fence, at, byword, base, given, run, use, go, told, got, landed,
                   rem, seen, said, there>>

\* The branch lands, and its holder's row goes. One that a later start took over does not.
Land(f) ==
    /\ Over(f) /\ told[f] # {} /\ f \notin given /\ f \notin landed
    /\ (\A g \in (f + 1)..fence : g \in given) \/ Break = "LandOlder"
    /\ Fetched(f) \/ Break = "LandFetched"
    /\ trunk' = trunk \cup got[f] /\ landed' = landed \cup {f}
    /\ holder' = IF holder = f THEN 0 ELSE holder
    /\ UNCHANGED <<others, fence, at, byword, base, given, run, use, go, told, got, rem, seen, said,
                   there>>

-----------------------------------------------------------------------------
\* The removal.

\* The disk of a host that was away is replaced: the trees of its starts that are over are gone,
\* with what was not fetched.
DiskGone(h) ==
    /\ Drops /\ \E f \in tree : at[f] = h
    /\ \A f \in Fences : at[f] = h => st[f] \in {"none", "void"} \/ (Over(f) /\ told[f] # {})
    /\ LET gone == {f \in tree : at[f] = h} IN
       /\ tree' = tree \ gone
       /\ sets' = [f \in Fences |-> IF f \in gone THEN "wiped" ELSE sets[f]]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tip, rest, read, heads, dirty, worked, cur, cut,
                   stray>>

\* The host says that it has neither the commit nor the tree. That ends the start's cleanup, and the
\* person is told. The host looks for the start's own tree: another start may have the branch there.
SaysGone(f) ==
    /\ sets[f] = "wiped" /\ rem[f] # "gone" /\ rem' = [rem EXCEPT ![f] = "gone"]
    /\ Fetched(f) \/ Break # "GoneWaits"
    /\ tree' = IF Break = "ByBranch" THEN {g \in tree : at[g] # at[f]} ELSE tree
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, go, told, got,
                   landed, seen, said>>
    /\ UNCHANGED <<copy, mark, late, has, st, tip, rest, read, heads, dirty, aside>>

\* The order to remove names the commit fetched last, or the end where a new run needed no fetch,
\* and the use of the tree. After no answer, or a refusal, it is asked again.
AskRemove(f) ==
    /\ ~Joins
    /\ f \in tree \/ rem[f] = "asked"
    /\ Over(f) /\ rem[f] # "gone" /\ cur[f] = {}
    /\ Fetched(f) \/ Break = "RemoveAtEnd"
    /\ rem' = [rem EXCEPT ![f] = "asked"]
    /\ cur' = [cur EXCEPT ![f] = {[c |-> IF last[f] = {} THEN told[f] ELSE last[f],
                                         u |-> use[f]]}]
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, go, told, got,
                   landed, seen, said>>
    /\ UNCHANGED <<copy, mark, late, has, st, tip, tree, rest, read, heads, dirty, sets, worked,
                   cut, stray>>

\* What is uncommitted there is a setup's, as its own word says, and the branch did not move since.
Clears(f) ==
    \/ sets[f] = "setting" /\ tip[f] = base[f]
    \/ Break = "ClearsUnsaid" /\ sets[f] # "done"

\* The host compares: the branch still ends there, nothing is uncommitted that is not a setup's, and
\* no later use of the tree is marked.
Fits(f, m) ==
    \/ Break = "RemoveAtEnd"
    \/ tip[f] = m.c /\ (f \notin dirty \/ Clears(f)) /\ (m.u >= mark[f] \/ Break = "AnyUse")

Removes(f) ==
    \E m \in cur[f] :
        /\ cur' = [cur EXCEPT ![f] = {}]
        /\ LET goes == f \in tree /\ Fits(f, m) IN
           /\ tree' = IF goes THEN tree \ {f} ELSE tree
           /\ rem' = [rem EXCEPT ![f] = IF goes \/ f \notin tree THEN "gone" ELSE "refused"]
        /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, go, told,
                       got, landed, seen, said>>
        /\ UNCHANGED <<copy, mark, late, has, st, tip, rest, read, heads, dirty, sets, worked, cut,
                       stray>>

\* AskRemove and Removes in one step. AskRemove writes only `rem` and `cur`. With one run and no
\* cut, no step but Removes uses them. What it needs stays true: the end is told and fetched, no
\* commit follows, and a start whose end was told is not given up. So each AskRemove could as well
\* come right before its Removes.
RemovesNow(f) ==
    /\ Joins /\ f \in tree /\ st[f] = "ended"
    /\ (Fetched(f) /\ got[f] = tip[f]) \/ Break = "RemoveAtEnd"
    /\ tree' = tree \ {f} /\ rem' = [rem EXCEPT ![f] = "gone"]
    /\ UNCHANGED <<trunk, others, fence, holder, at, byword, base, given, run, use, go, told, got,
                   landed, seen, said>>
    /\ UNCHANGED <<copy, mark, late, has, st, tip, rest, read, heads, dirty, aside>>

\* The instance gives the wait up. The removal may run at any later time, or never.
GivesWaitUp(f) ==
    /\ Cuts /\ cur[f] # {} /\ Cardinality(cut[f]) < 2
    /\ cut' = [cut EXCEPT ![f] = @ \cup cur[f]] /\ cur' = [cur EXCEPT ![f] = {}]
    /\ UNCHANGED <<here, copy, mark, late, has, st, tip, tree, rest, read, heads, dirty, sets,
                   worked, stray>>

RemovesLate(f) ==
    \E m \in cut[f] :
        /\ cut' = [cut EXCEPT ![f] = @ \ {m}]
        /\ tree' = IF Fits(f, m) THEN tree \ {f} ELSE tree
        /\ UNCHANGED <<here, copy, mark, late, has, st, tip, rest, read, heads, dirty, sets,
                       worked, cur, stray>>

-----------------------------------------------------------------------------

Next ==
    \/ OtherLands
    \/ \E h \in Hosts : PushTrunk(h) \/ TrunkArrives(h) \/ Ask(h) \/ DiskGone(h)
    \/ \E f \in Fences :
         \/ PushBase(f) \/ Make(f) \/ Sets(f) \/ Commit(f) \/ Rewrite(f) \/ Files(f)
         \/ Clean(f) \/ End(f)
         \/ Again(f) \/ Marks(f) \/ MarksUnheard(f) \/ MarksFirst(f) \/ GoesOn(f) \/ Stops(f)
         \/ Begins(f) \/ Refuses(f) \/ Hears(f)
         \/ Passes(f) \/ Says(f) \/ FetchBegins(f) \/ FetchEnds(f) \/ FetchCut(f)
         \/ Quiet(f) \/ Read(f) \/ Tell(f) \/ Fetch(f) \/ Choose(f) \/ GiveUp(f) \/ Release(f)
         \/ Land(f) \/ AskRemove(f) \/ Removes(f) \/ GivesWaitUp(f) \/ RemovesLate(f)
         \/ ReadTells(f) \/ RemovesNow(f) \/ SaysGone(f)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A h \in Hosts : WF_vars(PushTrunk(h)) /\ WF_vars(TrunkArrives(h))
    /\ \A f \in Fences :
         /\ WF_vars(PushBase(f)) /\ WF_vars(Make(f)) /\ WF_vars(Sets(f))
         /\ WF_vars(End(f)) /\ WF_vars(Tell(f))
         /\ WF_vars(Fetch(f)) /\ WF_vars(Land(f)) /\ WF_vars(Clean(f)) /\ WF_vars(Quiet(f))
         /\ WF_vars(Read(f)) /\ WF_vars(Choose(f)) /\ WF_vars(AskRemove(f)) /\ SF_vars(Removes(f))
         /\ WF_vars(ReadTells(f)) /\ WF_vars(RemovesNow(f))
         /\ WF_vars(SaysGone(f)) /\ WF_vars(sets[f] = "wiped" /\ GiveUp(f))
         /\ WF_vars(Marks(f)) /\ WF_vars(GoesOn(f)) /\ WF_vars(Begins(f) \/ Refuses(f))
         /\ WF_vars(Hears(f)) /\ WF_vars(Says(f)) /\ WF_vars(FetchBegins(f))
         /\ SF_vars(FetchEnds(f))

-----------------------------------------------------------------------------

TypeOK ==
    /\ trunk \subseteq Commits /\ others \in 0..MaxOthers
    /\ fence \in 0..MaxStarts /\ holder \in 0..MaxStarts
    /\ at \in [Fences -> Hosts] /\ base \in [Fences -> SUBSET Commits]
    /\ given \subseteq Fences /\ landed \subseteq Fences /\ run \in [Fences -> Runs]
    /\ told \in [Fences -> SUBSET Commits] /\ got \in [Fences -> SUBSET Commits]
    /\ last \in [Fences -> SUBSET Commits]
    /\ \A f \in Fences : \A c \in kept[f] : c \in SUBSET Commits
    /\ rem \in [Fences -> {"none", "asked", "refused", "gone"}]
    /\ seen \in [Hosts -> 0..(MaxStarts + 1)]
    /\ copy \in [Hosts -> SUBSET Commits] /\ late \in [Hosts -> SUBSET SUBSET Commits]
    /\ has \in [Fences -> SUBSET Commits] /\ tip \in [Fences -> SUBSET Commits]
    /\ sets \in [Fences -> {"no", "setting", "done", "wiped"}] /\ worked \subseteq Fences
    /\ st \in [Fences -> {"none", "asked", "setup", "live", "ended", "void", "again",
                          "marked", "sent"}]
    /\ go \in [Fences -> {"no", "sent", "ran", "refused", "unheard"}]
    /\ doubt \subseteq Fences /\ owe \subseteq Fences
    /\ \A f \in Fences : \A m \in way[f] : m.c \in SUBSET Commits /\ m.after \in BOOLEAN
    /\ tree \subseteq Fences /\ use \in [Fences -> Runs] /\ mark \in [Fences -> Runs]
    /\ \A f \in Fences : run[f] <= use[f]
    /\ rest \in [Fences -> SUBSET Runs] /\ read \in [Fences -> BOOLEAN]
    /\ \A f \in Fences : \A m \in heads[f] : m[1] \in Runs /\ m[2] \in SUBSET Commits
    /\ \A f \in Fences : \A m \in cur[f] \cup cut[f] : m.c \in SUBSET Commits /\ m.u \in Runs
    /\ dirty \subseteq Fences /\ stray \subseteq Fences /\ said \in [Fences -> SUBSET Commits]

\* One agent at a time works on the branch, those that were given up aside.
OneHolder ==
    Cardinality({f \in Fences \ given : st[f] \in {"asked", "setup", "live"}
                                        \/ (Idle(f) /\ st[f] # "ended")}) <= 1

\* git holds: one worktree of a host's checkout has the branch.
OneTree == \A f, g \in tree : at[f] = at[g] => f = g

\* An agent begins at the commit it was asked to begin at.
RightBase == \A f \in Fences : st[f] = "live" \/ Idle(f) => base[f] \subseteq tip[f]

\* What landed is all that the report named, unless a person chose another end. Then what it named
\* has a ref of its own.
LandedWhole == \A f \in landed : said[f] \subseteq trunk \/ said[f] \in kept[f]

\* A start lands only when each later start was given up, also after a later one was released.
LandsInOrder ==
    [][\A f \in landed' \ landed : \A g \in (f + 1)..fence : g \in given]_vars

\* A commit whose worktree is gone is on the workstation, under a ref of its own start, unless
\* the disk went with it.
NoneLost ==
    \A f \in Fences : (Idle(f) /\ f \notin tree /\ sets[f] # "wiped") =>
                         tip[f] \in kept[f] \cup {got[f]}

\* An agent keeps the tree it works in, whatever removal still comes.
TreeStays == \A f \in Fences : st[f] = "live" => f \in tree

\* An end that the instance knows is the end: nothing runs, and the branch stands there, unless a
\* process left its group, or the word that a new run began is on its way. A setup that failed may
\* have made a commit: a person looks at that one.
EndIsEnd ==
    \A f \in Fences : told[f] # {} /\ go[f] # "ran" =>
        Idle(f) /\ (f \in stray \/ sets[f] = "setting" \/ told[f] = tip[f])

\* No removal deletes files that an agent may have written.
FilesKept == [][\A f \in tree \ tree' : f \in dirty => f \notin worked]_vars

\* No row of a host shows a given-up start as the agent's.
GivenIsSeen == \A f \in given : seen[at[f]] > f

\* A host's trunk never moves back.
TrunkForward == [][\A h \in Hosts : copy[h] \subseteq copy'[h]]_vars

\* In the end every host has trunk, every start was made or voided, each landed that was not given
\* up nor taken over by a later one, and no worktree is left.
TrunkFollows == <>[](\A h \in Hosts : copy[h] = trunk)
AllDone ==
    <>[](/\ tree = {}
         /\ \A f \in 1..fence : sets[f] = "wiped" => rem[f] = "gone"
         /\ \A f \in 1..fence :
              \/ st[f] = "void"
              \/ /\ st[f] = "ended"
                 /\ f \in given \cup landed \/ \E g \in (f + 1)..fence : g \notin given)

=============================================================================
