# F-891 unit 7: `start_delegate` with a host

An agent can be started on another host. This note holds the plan, and what each piece brought. The plan
is accepted by framework-main.

## The pieces

| | What it gives | Spec |
|---|---|---|
| 7a | The missing steps in two specs | `HostSeat.tla`, `HostGit.tla` |
| 7b | The node starts an agent in the worktree made for that start. It refuses a start with a later end stored, and tells the branch's head | both |
| 7c | `Recoveries` on a node, for its ends alone | `HostSeat.tla`, rule 7 |
| 7d | The instance's record of a start: its reason to wait, seat, fence, order, resume and give-up. The answer to "where is this agent" | `HostSeat.tla` |
| 7e | The process that moves those rows: push, worktree, order, fetch, one resume, release, removal | both |
| 7f | `start_delegate` with `host:`, its end, and its report to the parent | – |

Until 7c, the text of an `unknown` end says that the process may still run on that host.

## 7a. The two specs

**`HostSeat.tla`: when a seat goes.** It had one refusal and no `unknown`.

| What happened | The seat |
|---|---|
| The node refused the start, for a reason other than its commit | Free. The start is over |
| The start or the end is `unknown` | Kept. The process may run. It goes at the run's `gone`, or at an end that is done |
| An end was `unknown`, and the process lives | The node's healer ends it, and its `gone` frees the seat |
| The node lost its store | Kept until a person's word. That node knows nothing of the process, so neither an end nor a `gone` from it counts |
| A person removed the host | Noted, and free. A host that comes back gets no new seat until each agent noted was ended there and told |

**The seat is a column of the start's own row**, not a lease of `Scheduler`. The seat and the order are one
transaction, and `Scheduler` writes its leases in a process of its own. It also frees a lease after an hour
in which the owner is not known, which a silent host would run into.

**`HostGit.tla`: the end of a run, and its tree.**

- *The head is a fact of its own*, `head`, after `gone`. The node reads it once every process that a run
  left in its group is gone, those of earlier runs too. `gone` does not wait for that, so a process left
  behind holds up no resume. It counts for its own run alone.
- *A process that left its group* can commit after the head was read. Then nothing lands, until a person's
  word takes the fetched commit. It must contain the told one.
- *A start goes on in its own tree*, as a resume or as the same name again. It takes the branch again, and
  what an earlier run told counts no more.
- *A removal may be given up here and still run there.* So it names the use of the tree it was asked in
  (new-1).
- *A give-up moves the agent's fence in the row of the host it leaves too.* The mail settles a message on its
  way by that row. If the fence stayed, the message would wait for ever, and every later one behind it.

**For 7d:**

- *A head that does not come is shown.* After a bound, the row says which process holds it, on which host
  and since when. It never turns into a head that nobody read.
- *A project's `cap:` counts agents on every host.* The starts of `Delegates` and those of the new record are
  rows of one store file. Each side counts both and writes its own row in one transaction, so two that ask at
  once never both pass. Today `Delegates` counts first and writes after. No spec is needed for this.

## What was checked

`bin/check-model HostSeat` (16 of 16) and `bin/check-model HostGit` (17 of 17). Each break fails on what it
should. On 4 workers of a loaded machine of 24 cores:

| Configuration | Distinct states | Before | Depth | Seconds |
|---|---|---|---|---|
| `HostSeat_Deploy` | 40,103 | 7,607 | 41 | 6 |
| `HostSeat_Three` | 183,638 | 64,771 | 49 | 19 |
| `HostSeat_Lost` | 8,584 | new | 35 | 2 |
| `HostSeat_Removed` | 8,919 | new | 35 | 2 |
| `HostGit_TwoHosts` | 279,196 | 279,196 | 28 | 16 |
| `HostGit_Commits` | 22,532 | 22,532 | 26 | 2 |
| `HostGit_Again` | 15,176 | new | 33 | 2 |
| `slow/HostGit_Apart` | 522,368 | new | 32 | 25 |

`HostSeat_Three` has no `unknown` outcome (`Unsure = FALSE`).

**Two pairs of steps are joined** in the configurations with one run, nothing left behind and no cut
(`Joins`). `HostGit_TwoHosts` and `HostGit_Commits` are two of them. Each first step can be moved to just
before its second one, and nobody sees a difference:

- *The head's reading and its fact.* The reading writes only `read` and `heads`. No step but the fact's uses
  them, a give-up neither, and no commit moves the branch after the end.
- *A removal and its answer.* The asking writes only `rem` and `cur`, which no step but the answer's uses.
  What it needs stays true: the end is told and fetched, and a start whose end was told is not given up.

`slow/HostGit_Apart` is `HostGit_TwoHosts` with each step on its own. It passes too. `HostGit_Again` joins
nothing.

**What they do not hold:** two hosts in `HostSeat`, who is next in line, the text of a message on its way (the
mail's own spec has that), and a branch that its agent rewrote.

## Findings

### new-1. "Only after `refused`" does not keep a late removal off a tree

What happened: the decided rule says that a start is taken up again only after its removal answered `refused`,
and that an unanswered removal is asked again. TLC finds a way past it (`Break_HostGit_AnyUse`). A first
removal gets no answer and still runs on the host. A second one is refused, since a file is not committed. The
start is taken up again, and the file goes away. The commit is the same and the tree is clean, so the first
removal now takes the tree from the running agent. Why: the refusal answers the second removal, and says
nothing of the first. What I did: a rule in the model. Taking a tree up again first marks the new use on the
host, under the checkout's lock, and a removal names the use it was asked in. The host refuses one of an
earlier use. The decided rule stays as well. What the design should change: `HostGit.remove/3` compares that
mark, and a step that takes a tree up again writes it, in 7e.

### new-2. With that mark, the wait for `refused` is not needed

What happened: with the mark in place I let a start be taken up again while its removal had no answer. All
rules still held (`HostGit_Again` with that one change, 17,754 states). Why: the late removal is refused by
the mark, or it ran first and the tree is gone. What I did: nothing. The rule stays as it was decided. What
the design should change: it can go, if someone wants a shorter wait. The start then finds its tree or
begins a new one.

### new-3. After a lost store, the end written at the hello frees no seat

What happened: F-891's note says that the seat stays until that end is settled. `HostAgents.tla`, rule 7, came
later and says that no end and no `gone` of that node says anything of the old process. Why: the node lost the
process with its store. What I did: the later rule. The seat stays until a person's word. What the design
should change: a node can already see that a process answers under an agent's name, since it refuses a start
then. An end that looks the same way could free the seat with no person.
