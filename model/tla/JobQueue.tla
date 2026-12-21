------------------------------ MODULE JobQueue ------------------------------
(***************************************************************************)
(* One durable job queue (F-725): every heavy run, landing, light run and  *)
(* delegate start is a row. A waiting job is a row, never a process, so a  *)
(* restart of the node loses no job and moves none back in the queue.      *)
(*                                                                         *)
(* A job is asked once: its row is written `queued` with its first ask's   *)
(* time, its kind, its hosts and its owner. A grant is one write: the row  *)
(* goes `granted` with a host and a new fence (the row's fence plus one),  *)
(* and the worker is told that fence. The worker claims the job by a       *)
(* compare of the row's state and fence: the row goes `running` and the    *)
(* work starts on the host. Its keeper reads the work live, which is its   *)
(* beat. A grant no worker claims within the claim bound is withdrawn to   *)
(* `queued`, keeping its place. A running job whose work is read gone for  *)
(* the beat bound goes back to `queued` when its kind may repeat, else it  *)
(* fails `worker_gone`. A job whose owner is gone is skipped by the grant  *)
(* and, past the owner's grace, canceled `owner_gone`. A job has no queue  *)
(* deadline, but each states its run timeout (F-735): at it the worker     *)
(* ends the work and writes the row `failed` `timeout` under its fence.    *)
(*                                                                         *)
(* The grant: on each host and slot class, the head of the queue among the *)
(* jobs it may take: a heavy run with its turn first (the oldest), else    *)
(* the highest priority (landing, then delegate start, then heavy and      *)
(* light), oldest first. A heavy run's streak on a host is the landing     *)
(* grants there while it waited, since the last heavy grant there. At      *)
(* `LandingRun` it has the turn. A held host, and a host whose beat        *)
(* expired, is granted nothing. A lost host's running jobs keep their      *)
(* units until every job sent there has ended by its own timeout (the      *)
(* pool's `lost` bound), and then go back to `queued` or fail `host_lost`. *)
(*                                                                         *)
(* Models these modules of CodingAgentFramework (to be built, F-725's      *)
(* migration list in docs/design.md, "The job queue"):                     *)
(*   JobQueue        ask/2, the grant, withdraw of an unclaimed grant, the *)
(*                   sweep of a running job read gone, a host's lost       *)
(*                   release, hold_host/4 and release_host/3, the cancel   *)
(*                   of a job whose owner is gone, and its start after a   *)
(*                   restart (it reads the rows and keeps no queue);       *)
(*   JobQueue.Table  the rows: state, first ask, fence, host, reason;      *)
(*   JobQueue.Grant  the pure order: the head, the turn, the filters;      *)
(*   JobQueue.Claim  claim/3, beat/3 and finish/4, each a compare of the   *)
(*                   row's id, state and fence;                            *)
(*   the workers     Runs.Plug (a heavy or light run on this host),        *)
(*                   Jobs (a run on another host or the pool), Delegates   *)
(*                   (a delegate's start), the app's lander (a landing).   *)
(*                                                                         *)
(* Left abstract: the pressure and budget checks, the short and landing    *)
(* reserves, labels and needs, the quiet window (a hold the clock sets;    *)
(* HostQuiet.tla keeps its timing), the module rotation inside a priority, *)
(* a gang job's lock (one slot unit here), a cancel by a person and a      *)
(* hold's `end: true` (both `end_asked`), a job no member can ever take    *)
(* (failed `no_member` at its ask), a run's exit code (done either way),   *)
(* the on-host fence directory (F-139; here the claim's compare), and     *)
(* time:                                                                   *)
(* the claim, beat and lost bounds are steps whose guards say what the     *)
(* bound promises. The beat bound promises that live work is read live     *)
(* within it (Break ShortBound drops that), and the lost bound that every  *)
(* job sent to a lost host has ended by then (Break LostReleasedEarly).    *)
(*                                                                         *)
(* Shapes: "Turn" (one host, one slot: a heavy run and two landings),      *)
(* "Streak" (the same with three landings, for LandingRun 2), "Pool" (the  *)
(* workstation w and a pool host m, one slot each and a seat on w: a       *)
(* heavy run that may go to either, a landing on w and a delegate start)   *)
(* and "Restart" (one host: two heavy runs on one slot, a light run on its *)
(* own slot class).                                                        *)
(*                                                                         *)
(* Invariants: NoDoubleGrant (at most one run of a job, and it holds the   *)
(* row's fence and host), SlotCapacity (per host and class, the rows      *)
(* granted or running and the work on the host fit the capacity),         *)
(* NoLostJob (a restart drops no row), KeepsOrder (no grant passes a job   *)
(* of the same priority first asked earlier, but for the turn),            *)
(* HeavyServed (a heavy run is passed by at most LandingRun landings on a  *)
(* host), LandingFirst (a heavy run passes a waiting landing only with its *)
(* turn), TimeoutFrees (a job failed at its run timeout runs nowhere, so   *)
(* its unit is free), SaysWhy (every failed or canceled row has a reason). *)
(* Action properties: NoGrantHeld (a held or lost host is granted nothing),*)
(* NoGrantToGone (no grant to a job whose owner is gone). Liveness: Served *)
(* (every queued job is granted, or ends with a reason) and Ends (every    *)
(* asked job ends: done, failed or canceled).                              *)
(*                                                                         *)
(* Breaks: NoFence (the claim compares the state only): NoDoubleGrant.     *)
(* ShortBound (the sweep fires while the work lives): NoDoubleGrant.       *)
(* LostReleasedEarly (a lost host's jobs go back while their work may run  *)
(* there): NoDoubleGrant. CountGrantedOnly (capacity counts running rows   *)
(* only): SlotCapacity. QueueInMemory (a restart drops the queued jobs):   *)
(* NoLostJob. RestartNewPlace (a restart asks again at the back):          *)
(* KeepsOrder. LandingStarves (a landing always first): HeavyServed.       *)
(* GrantHeld (the grant does not read the hold): NoGrantHeld. GrantNoOwner *)
(* (the grant does not read the owner): NoGrantToGone. NoWithdraw (an      *)
(* unclaimed grant is never withdrawn): Ends. NoTimeout (a job states no   *)
(* run timeout, so hung work runs for ever): Ends.                         *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Shape,        \* "Turn", "Streak", "Pool" or "Restart"
    LandingRun,   \* landing grants on a host that give a waiting heavy run the turn
    MaxRestarts,  \* restarts of the node
    MaxDeaths,    \* workers that die, before or after their claim
    MaxSlow,      \* workers slower than a bound (a late claim)
    MaxHolds,     \* holds a person places
    MaxDowns,     \* beats that expire
    MaxLeaves,    \* owners that go away
    MaxHangs,     \* work that hangs until its run timeout
    Break         \* "none", or one of Breaks

Breaks == {"NoFence", "ShortBound", "LostReleasedEarly", "CountGrantedOnly", "QueueInMemory",
           "RestartNewPlace", "LandingStarves", "GrantHeld", "GrantNoOwner", "NoWithdraw",
           "NoTimeout"}

ASSUME Break \in Breaks \cup {"none"}
ASSUME Shape \in {"Turn", "Streak", "Pool", "Restart"}
ASSUME LandingRun \in Nat \ {0}
ASSUME \A n \in {MaxRestarts, MaxDeaths, MaxSlow, MaxHolds, MaxDowns, MaxLeaves, MaxHangs} :
           n \in Nat

-----------------------------------------------------------------------------
(* The shape *)

Jobs == IF Shape = "Streak" THEN {"a", "b", "c", "d"} ELSE {"a", "b", "c"}
Hosts == IF Shape = "Pool" THEN {"w", "m"} ELSE {"w"}
Beating == Hosts \ {"w"}     \* the workstation has no beat; a pool host does

Kind(j) ==
    CASE Shape \in {"Turn", "Streak"} -> IF j = "a" THEN "heavy" ELSE "landing"
      [] Shape = "Pool" -> CASE j = "a" -> "heavy" [] j = "b" -> "landing" [] OTHER -> "start"
      [] OTHER -> IF j = "c" THEN "light" ELSE "heavy"

\* The hosts a job may be granted: a named host, or the pool's members.
Where(j) == IF Shape = "Pool" /\ j = "a" THEN {"w", "m"} ELSE {"w"}

Class(j) == CASE Kind(j) \in {"heavy", "landing"} -> "slot"
              [] Kind(j) = "light" -> "light"
              [] OTHER -> "seat"
Classes == {"slot", "light", "seat"}

Cap(h, c) == IF c = "slot" \/ h = "w" THEN 1 ELSE 0

Prio(j) == CASE Kind(j) = "landing" -> 1 [] Kind(j) = "start" -> 2 [] OTHER -> 3

\* A kind its asker declared safe to run again from the start.
Repeats(j) == Kind(j) \in {"heavy", "light"}

States == {"none", "queued", "granted", "running", "done", "failed", "canceled", "lost"}
Ended == {"done", "failed", "canceled"}
Reasons == {"none", "worker_gone", "host_lost", "owner_gone", "timeout"}

VARIABLES
    up,        \* the node runs
    clock,     \* the time of each ask, as a count
    st,        \* row: its state
    at,        \* row: the time it is ordered by (its first ask)
    fence,     \* row: its fence, raised by each grant
    host,      \* row: the host of its grant, or "none"
    why,       \* row: the reason it failed or was canceled
    owner,     \* the owner lives (or came back within its grace)
    tickets,   \* workers told a grant, not yet claimed: [j, f, h]
    procs,     \* work running on a host: [j, f, h]
    held,      \* hosts a person holds (a row)
    down,      \* hosts whose beat expired
    count,     \* bounded events: restarts, deaths, slow, holds, downs, leaves
    streak,    \* job -> host -> landing grants there while it waited (from the rows)
    first,     \* ghost: each job's first ask
    jumped,    \* ghost: a grant passed a job of its priority first asked earlier
    cut,       \* ghost: a heavy run passed a waiting landing without its turn
    hung       \* work that hangs: only its run timeout ends it

vars == <<up, clock, st, at, fence, host, why, owner, tickets, procs, held, down, count, streak,
          first, jumped, cut, hung>>

Init ==
    /\ up = TRUE /\ clock = 0
    /\ st = [j \in Jobs |-> "none"]
    /\ at = [j \in Jobs |-> 0]
    /\ fence = [j \in Jobs |-> 0]
    /\ host = [j \in Jobs |-> "none"]
    /\ why = [j \in Jobs |-> "none"]
    /\ owner = [j \in Jobs |-> TRUE]
    /\ tickets = {} /\ procs = {}
    /\ held = {} /\ down = {}
    /\ count = [e \in {"restarts", "deaths", "slow", "holds", "downs", "leaves", "hangs"} |-> 0]
    /\ streak = [j \in Jobs |-> [h \in Hosts |-> 0]]
    /\ first = [j \in Jobs |-> 0]
    /\ jumped = FALSE /\ cut = FALSE /\ hung = {}

Bump(e) == [count EXCEPT ![e] = @ + 1]
Bounded(e, max) == count[e] < max

-----------------------------------------------------------------------------
(* The grant *)

\* The units of a class on a host the grant counts: the rows granted or
\* running there (CountGrantedOnly: running only).
Counted(h, c) ==
    {j \in Jobs : host[j] = h /\ Class(j) = c
                  /\ st[j] \in (IF Break = "CountGrantedOnly" THEN {"running"}
                                ELSE {"granted", "running"})}
Free(h, c) == Cardinality(Counted(h, c)) < Cap(h, c)

\* A host the grant may use: not held (GrantHeld: held too) and its beat fresh.
Open(h) == (h \notin held \/ Break = "GrantHeld") /\ h \notin down

\* The jobs that wait for a unit of class c on host h: queued, their owner
\* live (GrantNoOwner: any), h among their hosts.
Waiting(h, c) ==
    {j \in Jobs : st[j] = "queued" /\ (owner[j] \/ Break = "GrantNoOwner")
                  /\ h \in Where(j) /\ Class(j) = c}

\* The heavy runs on h with the turn (LandingStarves: none ever has it).
Turn(h) ==
    IF Break = "LandingStarves" THEN {}
    ELSE {k \in Waiting(h, "slot") : Kind(k) = "heavy" /\ streak[k][h] >= LandingRun}

Oldest(S) == {j \in S : \A k \in S : at[j] <= at[k]}

\* The head for a unit of class c on h: the oldest heavy run with the turn,
\* else the oldest of the highest priority.
Head(h, c) ==
    LET W == Waiting(h, c)
        T == IF c = "slot" THEN Turn(h) ELSE {}
        top == {j \in W : \A k \in W : Prio(j) <= Prio(k)}
    IN IF T # {} THEN Oldest(T) ELSE Oldest(top)

\* One write: the row granted on h under a new fence, and its worker told.
Grant(j, h) ==
    /\ up /\ Open(h) /\ h \in Where(j)
    /\ j \in Head(h, Class(j))
    /\ Free(h, Class(j))
    /\ LET f == fence[j] + 1
           W == Waiting(h, "slot")
           T == IF Class(j) = "slot" THEN Turn(h) ELSE {}
       IN /\ st' = [st EXCEPT ![j] = "granted"]
          /\ fence' = [fence EXCEPT ![j] = f]
          /\ host' = [host EXCEPT ![j] = h]
          /\ tickets' = tickets \cup {[j |-> j, f |-> f, h |-> h]}
          /\ streak' = [k \in Jobs |-> [g \in Hosts |->
                          IF g # h \/ Class(j) # "slot" THEN streak[k][g]
                          ELSE IF Kind(j) = "heavy" THEN 0
                          ELSE IF Kind(k) = "heavy" /\ k \in W THEN streak[k][g] + 1
                          ELSE streak[k][g]]]
          /\ jumped' = (jumped \/ \E k \in Waiting(h, Class(j)) \ {j} :
                                    Prio(k) = Prio(j) /\ first[k] < first[j]
                                    /\ (k \in T <=> j \in T))
          /\ cut' = (cut \/ (Kind(j) = "heavy" /\ streak[j][h] < LandingRun
                             /\ \E l \in W : Kind(l) = "landing"))
    /\ UNCHANGED <<up, clock, at, why, owner, procs, held, down, count, first, hung>>

-----------------------------------------------------------------------------
(* The workers *)

\* A job is asked: its row is written queued, with its first ask's time.
Ask(j) ==
    /\ up /\ st[j] = "none"
    /\ clock' = clock + 1
    /\ st' = [st EXCEPT ![j] = "queued"]
    /\ at' = [at EXCEPT ![j] = clock + 1]
    /\ first' = [first EXCEPT ![j] = clock + 1]
    /\ UNCHANGED <<up, fence, host, why, owner, tickets, procs, held, down, count, streak,
                   jumped, cut, hung>>

\* A told worker claims: only while the row is granted under its fence
\* (NoFence: granted under any fence), and its host's beat is fresh. The
\* work starts on the ticket's host. A claim that fails is told so and ends.
Claim(t) ==
    /\ up /\ t \in tickets /\ t.h \notin down
    /\ tickets' = tickets \ {t}
    /\ IF st[t.j] = "granted" /\ (fence[t.j] = t.f \/ Break = "NoFence")
         THEN /\ st' = [st EXCEPT ![t.j] = "running"]
              /\ procs' = procs \cup {t}
         ELSE UNCHANGED <<st, procs>>
    /\ UNCHANGED <<up, clock, at, fence, host, why, owner, held, down, count, streak, first,
                   jumped, cut, hung>>

\* A told worker dies before its claim.
DropTicket(t) ==
    /\ t \in tickets /\ Bounded("deaths", MaxDeaths)
    /\ tickets' = tickets \ {t} /\ count' = Bump("deaths")
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, owner, procs, held, down, streak, first,
                   jumped, cut, hung>>

\* The work ends on its host and its keeper reads it: the row is done when
\* it still holds this fence and host (NoFence: whatever it holds).
End(p) ==
    /\ up /\ p \in procs /\ p \notin hung /\ p.h \notin down
    /\ procs' = procs \ {p}
    /\ st' = IF st[p.j] = "running" /\ ((fence[p.j] = p.f /\ host[p.j] = p.h) \/ Break = "NoFence")
               THEN [st EXCEPT ![p.j] = "done"] ELSE st
    /\ UNCHANGED <<up, clock, at, fence, host, why, owner, tickets, held, down, count, streak,
                   first, jumped, cut, hung>>

\* The work dies with its worker (a killed wrapper, a host powered off).
Die(p) ==
    /\ p \in procs /\ Bounded("deaths", MaxDeaths)
    /\ procs' = procs \ {p} /\ hung' = hung \ {p} /\ count' = Bump("deaths")
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, owner, tickets, held, down, streak, first,
                   jumped, cut>>

\* The work hangs: it would run for ever, and nothing but its run timeout
\* ends it.
Hang(p) ==
    /\ p \in procs /\ p \notin hung /\ Bounded("hangs", MaxHangs)
    /\ hung' = hung \cup {p} /\ count' = Bump("hangs")
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, owner, tickets, procs, held, down, streak,
                   first, jumped, cut>>

\* The job's own run timeout passes, counted from its claim. The work ends
\* on its host: the wrapper's deadline ends it there even when the host's
\* beat expired. While that beat is fresh, the worker writes the row failed
\* timeout under its fence and host, so its unit is free; on a host whose
\* beat expired the row is the lost release's. NoTimeout: a job states no
\* run timeout, so this step never comes.
Timeout(p) ==
    /\ up /\ p \in procs /\ Break # "NoTimeout"
    /\ procs' = procs \ {p} /\ hung' = hung \ {p}
    /\ IF st[p.j] = "running" /\ fence[p.j] = p.f /\ host[p.j] = p.h /\ p.h \notin down
         THEN /\ st' = [st EXCEPT ![p.j] = "failed"]
              /\ why' = [why EXCEPT ![p.j] = "timeout"]
         ELSE UNCHANGED <<st, why>>
    /\ UNCHANGED <<up, clock, at, fence, host, owner, tickets, held, down, count, streak, first,
                   jumped, cut>>

\* Back to queued with its first ask's time, so it keeps its place.
Requeue(j, reason) ==
    /\ st' = [st EXCEPT ![j] = IF Repeats(j) THEN "queued" ELSE "failed"]
    /\ why' = [why EXCEPT ![j] = IF Repeats(j) THEN "none" ELSE reason]
    /\ host' = [host EXCEPT ![j] = "none"]

\* The claim bound passed with no claim: withdrawn to queued, its place
\* kept. A slow worker may still hold its ticket; its fence is now old. At
\* a host's lost beat its grants are withdrawn at once. NoWithdraw: never.
Withdraw(j) ==
    /\ up /\ st[j] = "granted" /\ Break # "NoWithdraw"
    /\ LET told == \E t \in tickets : t.j = j /\ t.f = fence[j]
           slow == told /\ host[j] \notin down
       IN /\ slow => Bounded("slow", MaxSlow)
          /\ count' = IF slow THEN Bump("slow") ELSE count
    /\ st' = [st EXCEPT ![j] = "queued"]
    /\ host' = [host EXCEPT ![j] = "none"]
    /\ UNCHANGED <<up, clock, at, fence, why, owner, tickets, procs, held, down, streak, first,
                   jumped, cut, hung>>

\* The beat bound passed with the work read gone: a kind that repeats goes
\* back to queued, any other fails worker_gone. A host whose beat expired is
\* the lost release's, not the sweep's. ShortBound: the sweep may also take
\* live work, read late under load.
Sweep(j) ==
    /\ up /\ st[j] = "running" /\ host[j] \notin down
    /\ LET live == \E p \in procs : p.j = j /\ p.f = fence[j]
       IN IF Break = "ShortBound"
            THEN /\ live => Bounded("slow", MaxSlow)
                 /\ count' = IF live THEN Bump("slow") ELSE count
            ELSE /\ ~live
                 /\ UNCHANGED count
    /\ Requeue(j, "worker_gone")
    /\ UNCHANGED <<up, clock, at, fence, owner, tickets, procs, held, down, streak, first,
                   jumped, cut, hung>>

-----------------------------------------------------------------------------
(* Owners, holds, beats and restarts *)

OwnerLeaves(j) ==
    /\ owner[j] /\ st[j] \in {"queued", "granted"} /\ Bounded("leaves", MaxLeaves)
    /\ owner' = [owner EXCEPT ![j] = FALSE] /\ count' = Bump("leaves")
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, tickets, procs, held, down, streak, first,
                   jumped, cut, hung>>

\* The owner attaches again under the job's key, within its grace.
OwnerBack(j) ==
    /\ ~owner[j] /\ st[j] = "queued"
    /\ owner' = [owner EXCEPT ![j] = TRUE]
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, tickets, procs, held, down, count, streak,
                   first, jumped, cut, hung>>

\* The owner's grace passed: the queued job is canceled owner_gone.
OwnerGone(j) ==
    /\ up /\ ~owner[j] /\ st[j] = "queued"
    /\ st' = [st EXCEPT ![j] = "canceled"]
    /\ why' = [why EXCEPT ![j] = "owner_gone"]
    /\ UNCHANGED <<up, clock, at, fence, host, owner, tickets, procs, held, down, count, streak,
                   first, jumped, cut, hung>>

Hold(h) ==
    /\ up /\ h \notin held /\ Bounded("holds", MaxHolds)
    /\ held' = held \cup {h} /\ count' = Bump("holds")
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, owner, tickets, procs, down, streak, first,
                   jumped, cut, hung>>

Release(h) ==
    /\ up /\ h \in held
    /\ held' = held \ {h}
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, owner, tickets, procs, down, count, streak,
                   first, jumped, cut, hung>>

\* A pool host's beat expires. Its work may run on or may have died.
Down(h) ==
    /\ h \in Beating /\ h \notin down /\ Bounded("downs", MaxDowns)
    /\ down' = down \cup {h} /\ count' = Bump("downs")
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, owner, tickets, procs, held, streak, first,
                   jumped, cut, hung>>

Recover(h) ==
    /\ h \in down
    /\ down' = down \ {h}
    /\ UNCHANGED <<up, clock, st, at, fence, host, why, owner, tickets, procs, held, count, streak,
                   first, jumped, cut, hung>>

\* The lost bound passed on a host whose beat expired: every job sent there
\* has ended by its own timeout (LostReleasedEarly: not yet), so its rows
\* go back to queued or fail host_lost, and their units free.
LostRelease(h) ==
    /\ up /\ h \in down
    /\ Break = "LostReleasedEarly" \/ \A p \in procs : p.h # h
    /\ \E j \in Jobs : st[j] = "running" /\ host[j] = h
    /\ st' = [j \in Jobs |-> IF st[j] = "running" /\ host[j] = h
                               THEN (IF Repeats(j) THEN "queued" ELSE "failed") ELSE st[j]]
    /\ why' = [j \in Jobs |-> IF st[j] = "running" /\ host[j] = h /\ ~Repeats(j)
                                THEN "host_lost" ELSE why[j]]
    /\ host' = [j \in Jobs |-> IF st[j] = "running" /\ host[j] = h THEN "none" ELSE host[j]]
    /\ UNCHANGED <<up, clock, at, fence, owner, tickets, procs, held, down, count, streak, first,
                   jumped, cut, hung>>

\* The node stops. Rows, workers outside it and their work stay; an owner
\* inside it attaches again at its start (an owner that does not is
\* OwnerLeaves). QueueInMemory: the queued jobs were memory, and are lost.
Restart ==
    /\ up /\ Bounded("restarts", MaxRestarts)
    /\ up' = FALSE /\ count' = Bump("restarts")
    /\ st' = IF Break = "QueueInMemory"
               THEN [j \in Jobs |-> IF st[j] = "queued" THEN "lost" ELSE st[j]]
               ELSE st
    /\ UNCHANGED <<clock, at, fence, host, why, owner, tickets, procs, held, down, streak, first,
                   jumped, cut, hung>>

\* The node starts and reads the rows. RestartNewPlace: each waiting job is
\* asked again, at the back, in no set order.
Up ==
    /\ ~up /\ up' = TRUE
    /\ IF Break = "RestartNewPlace"
         THEN /\ at' = [j \in Jobs |-> IF st[j] = "queued" THEN clock + 1 ELSE at[j]]
              /\ clock' = clock + 1
         ELSE UNCHANGED <<at, clock>>
    /\ UNCHANGED <<st, fence, host, why, owner, tickets, procs, held, down, count, streak, first,
                   jumped, cut, hung>>

Next ==
    \/ \E j \in Jobs : Ask(j) \/ Withdraw(j) \/ Sweep(j) \/ OwnerLeaves(j) \/ OwnerBack(j)
                       \/ OwnerGone(j)
    \/ \E j \in Jobs, h \in Hosts : Grant(j, h)
    \/ \E t \in tickets : Claim(t) \/ DropTicket(t)
    \/ \E p \in procs : End(p) \/ Die(p) \/ Hang(p) \/ Timeout(p)
    \/ \E h \in Hosts : Hold(h) \/ Release(h) \/ Down(h) \/ Recover(h) \/ LostRelease(h)
    \/ Restart \/ Up

\* Fair: the queue's own steps, a claim, the end of work, a run timeout, a
\* release of a hold, a host's return or its lost release, the node's
\* start. Not fair: an ask, a death, a hang, a hold, an expiry, an owner
\* leaving or coming back.
Fair ==
    /\ \A j \in Jobs : /\ WF_vars(\E h \in Hosts : Grant(j, h))
                       /\ WF_vars(Withdraw(j)) /\ WF_vars(Sweep(j)) /\ WF_vars(OwnerGone(j))
    /\ WF_vars(\E t \in tickets : Claim(t))
    /\ WF_vars(\E p \in procs : End(p))
    /\ WF_vars(\E p \in procs : Timeout(p))
    /\ \A h \in Hosts : WF_vars(Release(h)) /\ WF_vars(Recover(h)) /\ WF_vars(LostRelease(h))
    /\ WF_vars(Up)

Spec == Init /\ [][Next]_vars /\ Fair

-----------------------------------------------------------------------------
(* What must hold *)

Ticket == [j : Jobs, f : Nat, h : Hosts]

TypeOK ==
    /\ st \in [Jobs -> States] /\ at \in [Jobs -> Nat] /\ fence \in [Jobs -> Nat]
    /\ host \in [Jobs -> Hosts \cup {"none"}] /\ why \in [Jobs -> Reasons]
    /\ owner \in [Jobs -> BOOLEAN]
    /\ tickets \subseteq Ticket /\ procs \subseteq Ticket /\ hung \subseteq procs
    /\ held \subseteq Hosts /\ down \subseteq Beating
    /\ streak \in [Jobs -> [Hosts -> Nat]]

\* At most one run of a job, and that run holds the row's claim: the row
\* is running under its fence, on its host.
NoDoubleGrant ==
    /\ \A j \in Jobs : Cardinality({p \in procs : p.j = j}) <= 1
    /\ \A p \in procs : st[p.j] = "running" /\ fence[p.j] = p.f /\ host[p.j] = p.h

\* Per host and class, the jobs granted or running there and the work
\* running there fit the capacity.
SlotCapacity ==
    \A h \in Hosts, c \in Classes :
        Cardinality({j \in Jobs : st[j] \in {"granted", "running"} /\ host[j] = h
                                  /\ Class(j) = c}
                    \cup {p.j : p \in {q \in procs : q.h = h /\ Class(q.j) = c}})
          <= Cap(h, c)

\* A restart drops no row.
NoLostJob == \A j \in Jobs : st[j] # "lost"

\* No grant passes a job of the same priority first asked earlier, but for
\* the turn.
KeepsOrder == ~jumped

\* A waiting heavy run is passed by at most LandingRun landing grants on a
\* host it may run on.
HeavyServed ==
    \A k \in Jobs, h \in Hosts :
        (Kind(k) = "heavy" /\ st[k] = "queued") => streak[k][h] <= LandingRun

\* A heavy run passes a waiting landing only with its turn.
LandingFirst == ~cut

\* A job failed at its run timeout runs nowhere, so its unit, which the
\* grant counts only for rows granted or running, is free.
TimeoutFrees ==
    \A j \in Jobs : (st[j] = "failed" /\ why[j] = "timeout") => \A p \in procs : p.j # j

\* Every failed or canceled row says why.
SaysWhy == \A j \in Jobs : st[j] \in {"failed", "canceled"} => why[j] # "none"

\* A held host, and a host whose beat expired, is granted nothing.
NoGrantHeld ==
    [][\A j \in Jobs : (st[j] # "granted" /\ st'[j] = "granted")
                         => (host'[j] \notin held /\ host'[j] \notin down)]_vars

\* No grant to a job whose owner is gone.
NoGrantToGone ==
    [][\A j \in Jobs : (st[j] = "queued" /\ st'[j] = "granted") => owner[j]]_vars

\* Every queued job is granted, or ends with a reason.
Served == \A j \in Jobs : st[j] = "queued" ~> st[j] \in {"granted", "running"} \cup Ended

\* Every asked job ends.
Ends == \A j \in Jobs : st[j] \in {"queued", "granted", "running"} ~> st[j] \in Ended

=============================================================================
