----------------------------- MODULE HookSecret -----------------------------
(***************************************************************************)
(* The hooks' secret is replaced while sessions run (F-878). The home has  *)
(* one secret file. Each tree start reads it, writes it into the settings  *)
(* files and serves with it. A session posts its http hooks with the       *)
(* secret its settings held when its process started, for its whole life.  *)
(* Its command hooks read the secret's file each time they run. So a       *)
(* session that runs across a replacement posts both secrets.              *)
(*                                                                         *)
(* A replacement is a sequence of steps, each one atomic on disk:          *)
(*   1. Link: the current secret's file also gets the previous one's name; *)
(*   2. Declare: the config names that file and an absolute end time;      *)
(*   3. Stop: the tree ends;                                               *)
(*   4. Swap: a new secret is renamed over the secret's file;              *)
(*   5. Start: the tree reads both, and accepts both until the end.        *)
(* After the end, Drop removes the previous file and Undeclare its config. *)
(* The tree can stop, crash and start between any two steps, and whoever   *)
(* does the steps can stop after any of them. Each step is allowed by what *)
(* is on disk alone, so it can be asked again after a crash.               *)
(*                                                                         *)
(* A post is accepted when it holds the secret the running tree read, or   *)
(* the previous one it read, before the end. `ended` is a history of when  *)
(* each secret stops being good, which only a Swap decides. No post of a   *)
(* live session is refused before that time, and every one is after it.    *)
(*                                                                         *)
(* The tree says of each session: `previous`, `current`, or `unknown` when *)
(* it posted no http hook since the start. Only an http hook's post tells: *)
(* a command hook's says what the file holds, not what the session holds.  *)
(*                                                                         *)
(* Models CodingAgentFramework.Intake.Secrets, Intake.secrets/3,           *)
(* Intake.Plug, Runs.Plug and the tree's start in CodingAgentFramework.    *)
(* Link is Intake.keep_previous/3, Swap is replace_secret/1 there and      *)
(* Intake.replace_secret/3, and `seen` is Intake.SecretPosts.              *)
(*                                                                         *)
(* Left abstract: a post's connection (a request accepted before the end   *)
(* runs on to its own deadline); the comparison's constant time; a run's   *)
(* wrapper, which reads its file at each ask, and the start writes that    *)
(* file before it listens, so it posts what `settings` holds; the steps of *)
(* a start before it listens, since the next start does them all again.    *)
(* The clock never goes back.                                              *)
(*                                                                         *)
(* Break: "none" is the design. Every other value removes one guard and    *)
(* has a Break_HookSecret_<value>.cfg that TLC must fail.                  *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Sessions,    \* the sessions, by name; a resume keeps the name
    MaxTime,     \* the clock stops here, to keep the state space finite
    Overlap,     \* how long after Declare the declared end is
    MaxSecrets,  \* the secrets there can ever be
    Break        \* "none", or the guard removed (see Breaks)

Breaks == {
    "none",
    "MoveCurrent",     \* step 1 renames the current file away, so a start finds none
    "SwapWhileUp",     \* the file is swapped while a tree serves the old secret alone
    "SwapUndeclared",  \* the file is swapped with no previous secret declared
    "SwapAfterEnd",    \* the file is swapped though the declared end has passed
    "SwapAgain",       \* a swap asked again after it was done swaps a second time
    "DropEarly",       \* the previous file is removed before its end
    "UndeclaredRead",  \* a previous file is accepted though the config declares none
    "SilentStart",     \* a previous file that cannot be read is left out, with no refusal
    "EndFromStart",    \* the end is counted from each start, not declared as a time
    "EndAtStartOnly",  \* the end is checked when the tree starts, and never again
    "CommandSettles",  \* a command hook's post says which secret the session holds
    "KeepEvidence",    \* what a session posted before this start still counts
    "UnknownAsDone"    \* a session that posted nothing since the start shows `current`
}

ASSUME Break \in Breaks

None == 0
Secrets == 1..MaxSecrets

VARIABLES
    now,       \* the host's clock
    cur,       \* the secret in the secret's file, None when it is missing
    prev,      \* the secret in the previous one's file, None when it is missing
    legible,   \* whether the previous file can be read
    declared,  \* the end the config declares for the previous secret, None without one
    up,        \* whether the tree runs
    serves,    \* the running tree's secret
    also,      \* the previous secret the running tree read, None without one
    until,     \* the end the running tree holds for it
    settings,  \* the secret in the settings files
    held,      \* s -> the secret its process started with
    seen,      \* s -> what its posts showed: "unknown", "current" or "previous"
    made,      \* the newest secret made
    ended,     \* history: secret -> when it stops being good, None while it does not
    late       \* history: a swap gave its old secret no time

vars == <<now, cur, prev, legible, declared, up, serves, also, until, settings,
          held, seen, made, ended, late>>

disk == <<cur, prev, legible, declared, made, ended, late>>
tree == <<up, serves, also, until, settings>>

-----------------------------------------------------------------------------

Init ==
    /\ now = 1
    /\ cur = 1 /\ prev = None /\ legible = TRUE /\ declared = None
    /\ up = TRUE /\ serves = 1 /\ also = None /\ until = None
    /\ settings = 1
    /\ held = [s \in Sessions |-> 1]
    /\ seen = [s \in Sessions |-> "unknown"]
    /\ made = 1
    /\ ended = [x \in Secrets |-> None]
    /\ late = FALSE

Accepts(x) ==
    \/ x = serves
    \/ x = also /\ (now < until \/ Break = "EndAtStartOnly")

-----------------------------------------------------------------------------
(* The replacement's steps *)

\* A link fails when the name is taken, so an earlier previous secret is
\* never lost to a new one.
Link ==
    /\ prev = None /\ cur # None
    /\ prev' = cur
    /\ cur' = IF Break = "MoveCurrent" THEN None ELSE cur
    /\ legible' = TRUE
    /\ UNCHANGED <<now, declared, made, ended, late, held, seen>>
    /\ UNCHANGED tree

Declare ==
    /\ declared = None
    /\ prev # None /\ prev = cur
    /\ declared' = now + Overlap
    /\ UNCHANGED <<now, cur, prev, legible, made, ended, late, held, seen>>
    /\ UNCHANGED tree

\* Only while the two files hold one secret: a swap done is not done again.
Swap ==
    /\ ~up \/ Break = "SwapWhileUp"
    /\ cur # None /\ prev # None /\ legible
    /\ prev = cur \/ Break = "SwapAgain"
    /\ declared # None \/ Break = "SwapUndeclared"
    /\ now < declared \/ Break \in {"SwapAfterEnd", "SwapUndeclared"}
    /\ made < MaxSecrets
    /\ made' = made + 1
    /\ cur' = made + 1
    /\ prev' = cur
    /\ ended' = [ended EXCEPT ![cur] = declared]
    /\ late' = (late \/ (declared # None /\ now >= declared))
    /\ UNCHANGED <<now, legible, declared, held, seen>>
    /\ UNCHANGED tree

\* The clean-up, once the previous secret has ended. An end is undeclared only
\* after it passed, so a config with none says so too.
Drop ==
    /\ prev # None /\ prev # cur
    /\ declared = None \/ now >= declared \/ Break = "DropEarly"
    /\ prev' = None
    /\ UNCHANGED <<now, cur, legible, declared, made, ended, late, held, seen>>
    /\ UNCHANGED tree

Undeclare ==
    /\ declared # None /\ now >= declared
    /\ declared' = None
    /\ UNCHANGED <<now, cur, prev, legible, made, ended, late, held, seen>>
    /\ UNCHANGED tree

-----------------------------------------------------------------------------
(* The tree *)

\* A planned stop or a crash, at any time.
Stop ==
    /\ up
    /\ up' = FALSE
    /\ UNCHANGED <<now, serves, also, until, settings, held, seen>>
    /\ UNCHANGED disk

\* A previous secret counts only while it is declared and its end is ahead.
Wanted == declared # None /\ (now < declared \/ Break = "EndFromStart")

\* A declared previous secret that cannot be read refuses the start.
MayStart == Wanted => (prev # None /\ legible) \/ Break = "SilentStart"

\* A missing current secret is made, as a home's first start makes it. The
\* settings files are written before the tree listens.
Start ==
    /\ ~up /\ MayStart
    /\ cur # None \/ made < MaxSecrets
    /\ LET mine == IF cur = None THEN made + 1 ELSE cur IN
        /\ cur' = mine
        /\ made' = IF cur = None THEN made + 1 ELSE made
        /\ serves' = mine
        /\ settings' = mine
    /\ up' = TRUE
    /\ also' = IF (Wanted \/ Break = "UndeclaredRead") /\ legible THEN prev ELSE None
    /\ until' = IF ~Wanted THEN None
                ELSE IF Break = "EndFromStart" THEN now + Overlap ELSE declared
    /\ seen' = IF Break = "KeepEvidence" THEN seen
               ELSE [s \in Sessions |-> "unknown"]
    /\ UNCHANGED <<now, prev, legible, declared, ended, late, held>>

-----------------------------------------------------------------------------
(* The sessions *)

\* A session starts or resumes: its process keeps what the settings hold now.
\* A launch begun before a stop may read them while no tree runs.
Launch(s) ==
    /\ held[s] # settings
    /\ held' = [held EXCEPT ![s] = settings]
    /\ UNCHANGED <<now, seen>>
    /\ UNCHANGED disk /\ UNCHANGED tree

\* An http hook's post, accepted.
PostHttp(s) ==
    /\ up /\ Accepts(held[s])
    /\ seen' = [seen EXCEPT ![s] =
                    IF held[s] = serves THEN "current" ELSE "previous"]
    /\ UNCHANGED <<now, held>>
    /\ UNCHANGED disk /\ UNCHANGED tree

\* A command hook's post, accepted: the waiter, or a session's start hook.
\* In the design it changes nothing the tree says.
PostCommand(s) ==
    /\ Break = "CommandSettles"
    /\ up /\ Accepts(cur)
    /\ seen' = [seen EXCEPT ![s] =
                    IF cur = serves THEN "current" ELSE "previous"]
    /\ UNCHANGED <<now, held>>
    /\ UNCHANGED disk /\ UNCHANGED tree

-----------------------------------------------------------------------------
(* The world *)

\* The previous file loses its mode or its owner, and a person mends it.
Spoil ==
    /\ prev # None /\ legible
    /\ legible' = FALSE
    /\ UNCHANGED <<now, cur, prev, declared, made, ended, late, held, seen>>
    /\ UNCHANGED tree

Mend ==
    /\ ~legible
    /\ legible' = TRUE
    /\ UNCHANGED <<now, cur, prev, declared, made, ended, late, held, seen>>
    /\ UNCHANGED tree

Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<held, seen>>
    /\ UNCHANGED disk /\ UNCHANGED tree

Next ==
    \/ Link \/ Declare \/ Swap \/ Drop \/ Undeclare
    \/ Stop \/ Start
    \/ Spoil \/ Mend \/ Tick
    \/ \E s \in Sessions : Launch(s) \/ PostHttp(s) \/ PostCommand(s)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* What must hold *)

TypeOK ==
    /\ now \in 1..MaxTime
    /\ cur \in {None} \cup Secrets /\ prev \in {None} \cup Secrets
    /\ legible \in BOOLEAN /\ up \in BOOLEAN /\ late \in BOOLEAN
    /\ serves \in Secrets /\ also \in {None} \cup Secrets
    /\ settings \in Secrets /\ made \in Secrets
    /\ held \in [Sessions -> Secrets]
    /\ seen \in [Sessions -> {"unknown", "current", "previous"}]

Good(x) == ended[x] = None \/ now < ended[x]

\* No live session's http hook is refused while its secret is good.
HeldAccepted == up => \A s \in Sessions : Good(held[s]) => Accepts(held[s])

\* A command hook reads the file when it runs, and is never refused.
FileAccepted == up => Accepts(cur)

\* A secret is refused from its end on, after a restart too.
EndHolds ==
    up => \A x \in Secrets : (ended[x] # None /\ now >= ended[x]) => ~Accepts(x)

\* With no previous secret declared, a start accepts only the current one.
OnlyDeclared == [][(~up /\ up' /\ declared = None) => also' = None]_vars

\* Every step leaves a good current secret, and a home whose files can be
\* read starts.
OneGood == cur # None
NeverStuck == (~up /\ legible) => MayStart

\* A swap always gives the old secret some time.
SomeOverlap == ~late

\* What the tree says of a session.
Shown(s) ==
    IF seen[s] = "unknown" /\ Break = "UnknownAsDone" THEN "current" ELSE seen[s]

\* A session shown as done holds the secret the tree serves.
DoneIsTrue == up => \A s \in Sessions : Shown(s) = "current" => held[s] = serves

=============================================================================
