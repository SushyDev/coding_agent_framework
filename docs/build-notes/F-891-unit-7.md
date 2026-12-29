# F-891 unit 7: `start_delegate` with a host

An agent can be started on another host. This note holds the plan, and what each piece brought. The plan
is accepted.

## The pieces

| | What it gives | Spec |
|---|---|---|
| 7a | The missing steps in two specs | `HostSeat.tla`, `HostGit.tla` |
| 7b | The node starts an agent in the worktree made for that start. It refuses a start with a later end stored, and tells the branch's head | both |
| 7c | `Recoveries` on a node, for its ends alone | `HostSeat.tla`, rule 7 |
| 7d | The instance's record of a start: its reason to wait, seat, fence, order, resume and give-up. The answer to "where is this agent" | `HostSeat.tla` |
| 7e | The process that moves those rows: push, worktree, order, fetch, one resume, release, removal | both |
| 7g | Between 7e and 7f: the node runs the project's `setup:` in a new worktree (below) | decided there |
| 7h | Between 7e and 7f: a person removes a host that never comes back. Until then its rows keep their seats until a word on each. If the host comes back, a person takes it back | `HostSeat.tla`, rule 9; `LinkReturn.tla` |
| 7f | `start_delegate` with `host:`, its end, and its report to the parent | – |

Since 7c, the node ends by itself the process that an `unknown` end left (`F-891-unit-7c.md`).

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

**For 7e, its first commit: `Again` is two steps, not one.** In the model, the instance's row and the mark
on the host change together. In the code they are two places, and the call between them can be cut.

- *Mark first, and its answer is lost.* The host is at use 2 and the instance at 1. Each later removal names
  1, and is refused for ever.
- *Row first, and the late removal runs before the mark.* The tree is gone, and the start would go on in
  nothing.

So the instance writes the new number first. The host's mark only ever rises, and answers `gone` when the tree
is not there. The order to start is written only once the mark was answered. A mark with no answer is asked
again with the same number. A removal names the instance's newest number. The model gets the split, with a
break for each of the two cases.

**For 7e: the end of a start that was refused with no process run.** The start's base is its end only when it
is the first start in that worktree, `given_up` too. A later start refused in the same worktree says nothing
about the branch: the `head` of the last run stays the end. Each case gets a test.

**For 7g: `setup:` on a host.** The node's config names the commands, as `setup:` and `setup_timeout:`, the
names used on this side. The node runs them after `tree` and before the agent, once for each worktree made,
with the runner of `Sessions.Worktree`. A mark says that they are done. A run that was cut begins again. A
failure refuses the start, with the command and the end of its output. The start's deadline counts their time.

### 7g, first commit. The setup in the model

`HostSeat.tla` has the setup now, as rules 10 to 12. `HostGit.tla` gets no step: a removal is asked only once the
start is over, and no setup lives then.

- A start in a tree with no mark runs the setup first, and its order stays open. After the setup the node looks
  again for an end and at the commit, and only then starts the agent.
- An end that is stored during the setup ends it. The start is `given_up`, and the end is settled after it. The
  start's own task does both, so nobody else reads that agent's orders meanwhile.
- A failed setup is refused once its processes are gone. If they can't be ended, the start is unknown and keeps
  its seat, until the node tells `gone`.
- A setup outlives a restart of the node. The node ends it first, then begins the start again. A deadline that is
  over by then is a setup that fails. One that can't be ended leaves the start unknown, as above.

Five breaks: an agent beside its setup, no second look for an end, `refused` while the setup lives, a second setup
beside the first after a restart, and a cut setup that counts as done. The mark and the setup's end are one step: a
node that is cut between them finds no mark, which is the cut setup again.

**For the code, decided:**

- The mark is a ref named by the start's id, beside `made` and `use`.
- A process group is stored with the boot and its leader's start time. "Could not read" is not "gone".
- Files that the setup leaves uncommitted, tracked ones too, refuse the start. The first 20 names and the count are
  told. The look comes before the mark, so a repaired setup runs again.
- The refusal has the end of the output, bounded. So a setup must print no secret. Its commands get no login and
  none of the node's own secrets, and a test looks at what a command sees.

### 7g, the setup in the code

`Sessions.Setup` runs the commands and ends their groups. `Sessions.Setups` is the node's table of those groups.
`Sessions.Node` calls both in the start's own act. `HostGit.setup/3` and `set_up/3` read and write the mark. A node's
config takes `projects` for this, and checks each at its start. `docs/design.md` has the rules.

- *The program waits for a line.* Its group is stored before that line is sent, so a node that dies in between
  leaves a program that ran nothing, and that ends at the end of its input.
- *The row goes before the agent starts.* One that stayed would tell later that a running agent never ran.
- *The start's process ends with its node process.* Else a node process that starts again would run a second setup
  beside the first. The new one ends the group it finds, then begins again.
- *A setup that can't be ended* leaves the start `unknown`. Its group has the same bound as in 7c: three tries, then
  `left`. A person's end gives three more. The model has all this only as "goes in the end".
- *`gone` with `ran: false`.* Without it, the instance took the end of a hung setup for an agent's: it waited for a head
  that never comes, and would have resumed an agent that never ran. The model has `never ran` now, the invariant
  `ResumesRun` and the break `SetupResumed`. **An instance that is older than this reads it as an agent's end. So the
  instance must run this release before a node does.** An older node does not say `ran`, and is read as before.
- *Why no removal meets a setup:* a removal is asked only for a start that is over. A start with a setup is over
  only by `refused` or `gone`, and both are told once the group is gone (rule 11).
- *Joined in the model:* the setup's last command and its mark. A node that is cut between them finds no mark, and
  runs the setup again.

**Each new test was seen to fail** with the line it is for taken out, all six in one run:

| Test | Fails without |
|---|---|
| the setup runs once in a new worktree | the mark that skips it: the second start is refused |
| an end stops a setup | the look that the node hands to the start's process |
| a node that starts again ends the setup that runs | the end of the stored group: the second setup finds the first beside it |
| a setup that can't be ended is told left | the start's outcome `unknown`: it stays open, and `left` is not told |
| `SetupResumed`, on the instance | the reading of `ran: false` |
| a node runs its project's setup in the worktree | the refusal of a setup that leaves files |

Not tried that way: the tests of `Sessions.Setup` alone, the one of a setup that fails, and the config's.

`Sessions.Setup` first named a module that does not exist, in the line that lets go of an ended group. Its tests gave
no reaper, so they missed it, and a compile from nothing found it. The test in `caf_surface` has the real reaper.

**Limits:**

- A group is known by its leader's pid and start time. `ps` counts that time from the clock, so a clock that is set
  while a setup runs can make a living group read as gone.
- A setup that failed leaves its files. The next part has their removal.

**The model:** `bin/check-model HostSeat`, 27 of 27. `HostSeat_Setup` has 1,109,629 states in 27 s,
`HostSeat_SetupLost` 6,243 in 1 s.

### 7g, last commit. The files of a setup that failed

A removal refuses a worktree with uncommitted files, since they may be an agent's. So a setup that failed and left
files kept its worktree until a person cleaned it. Now the setup says so itself, in a ref named `setting` beside
`setup`, with the commit it begins at.

- *`begin_setup/3` writes it only in a worktree as it was made:* no changed file, on its branch, at the commit it was
  made at. So files that an agent left before a project had a `setup:` are never taken for the setup's. Such a start
  is refused.
- *`set_up/3` writes `setup` and deletes `setting`* in one `update-ref --stdin`.
- *A removal clears the worktree only* where `setting` is, `setup` is not, and the branch is at the commit that
  `setting` names. A setup that made a commit keeps its files, and is a `host_work` for a person.
- *`tree/3` answers `{:setting, path}`*, so the node reads it for every start. A resume, and a start whose project has
  no setup any more, are refused there: `{:setup, :not_done}`.
- *The removal comes after the setup's processes are gone:* it is asked only for a start that is over, and rule 11 of
  `HostSeat.tla` tells `refused` or `gone` only then.

**The model:** `HostGit.tla` has rule 13, the constant `Setup` and the property `FilesKept`. The breaks are
`ClearsUnsaid`, a removal that takes a missing mark for a proof, and `BesideSetting`, an agent that starts while
`setting` stands. In both an agent's files are deleted, and `FilesKept` fails. `HostGit_Setup` has 50,800 states in
5 s. All 26 configurations pass; `slow/HostGit_Apart` was not run again, since `Setup` is false there and adds no step.

**Each guard was taken out of the code**, and a test failed for it:

| Taken out | What fails |
|---|---|
| the check in `begin_setup/3` | "with no word of a setup…": it begins in a worktree with an agent's file |
| the delete of `setting` in `set_up/3` | "the end of a setup takes its word away…" |
| the branch compare in the removal | "a setup that made a commit keeps its files": the file is deleted |
| `! has setup` in the removal | "files are kept where a setup is done…": the file is deleted |
| `setting` in the removal, so that a missing `setup` is enough | that same file, an agent's, and one more test |
| the refusal `{:setup, :not_done}` | "no agent starts where a setup is not done…" |

The first four and the last were out at once, each with a test of its own. No step leaves both refs, so the test of
`! has setup` writes the second one itself.

**Limit: an older build.** A node that goes back to a build from before this commit does not know `setting`. Its
`tree/3` says that the worktree is ready, so it starts an agent there. A later removal then takes that agent's
uncommitted files for the setup's. It cannot happen before 7f, since no agent runs on a node.

## 7b. A start on the node

**The worktree.** The order carries `start_id`, the start's row in `HostGit.Starts`. Before the node starts
the agent it asks its own git whether the worktree was made for that start (`HostGit.tree/3`). An older start
of the same name had the same folder. The answer is refused `not_made`, `gone` or `path`, or the agent runs
there. The worktrees of a node lie under the node's home, so `dir` of `HostGit` is the home that the host's
entry names. The login is the account's own copy there: the order names the account alone.

**A start that nobody wants** is refused, `given_up`. The node looks for an end behind it in the transaction
that begins it (`Link.Node.behind/2`). The orders it read before may be older. The end behind it is then
refused, `no_session`, where the model says that it is done. 7d takes both as the end.

**The head.** Once a run is over, the node looks for processes in the groups of all runs in that worktree
(`Holder.Process.left/3`), and only then reads the branch (`HostGit.head/3`). It is one act, and no start of
that agent begins while it runs. `Sessions.Heads` says when it is due and what is told.

| What the host answers | The `head` fact |
|---|---|
| Nothing is left, and the branch is there | The commit, and the checkout's other branches with theirs, 50 at most |
| The branch or the worktree is not there | The reason, `final` |
| A process is left, or no answer came, for a minute | The processes by pid and name, or the reason, and since when. The node goes on asking |

- The node keeps each run's group in the agent's row of `agents_told`, since the next start writes over the
  record of the last. A group of an earlier boot is gone. One whose leader is another program now is not
  ours: the kernel gives no new process the number of a group that still has members.
- Once it was told what holds the commit up, the node asks once a minute for that run. A build's daemon may
  stay in the group for good, and each ask lists every process. A new run, a restart of the node, and a cue
  that names the agent's row or session ask at once. A cue of another agent does not: an agent at work gives
  many each second.
- A process is told by the name of its program. Its arguments may hold anything.
- A resume does not wait for the head. The group of the first run stays in the list.
- The instance keeps the newest one in `host_heads`. It counts only while its run is the agent's.
- The other branches are all told, since only the instance knows which of them a start holds. 7f shows the
  rest.

## 7d, first part. The record of a start, up to its seat

`CodingAgentFramework.HostSeats` (a new app, `caf_host_seats`) keeps one row for each start on another host,
in the instance's store. It is functions on a table. The process that calls them comes with 7e.

| Function | The spec's step | What it does |
|---|---|---|
| `ask/3` | `Ask` | Writes the row, `waiting`, and the row in `HostGit.Starts` that holds the branch, in one transaction |
| `waits/3` | – | Says what the start waits for, and since when |
| `order/3` | `Grant` | Gives the seat and answers the order, in the transaction of `Link.write/2` |
| `stop/3` | `Stop` | Closes a start that waits, or answers its end |
| `home/2` | – | Says where an agent is, for its mail |

- *Where the cap of a parent is added up:* in `ask/3`. It counts its own rows, and those that the caller's
  `holding:` reads of this host, in the transaction that writes the row. `Delegates` counts `holding/2` in the
  transaction that writes its own row: 7f does that, with the start that chooses between the two.
  `Store.transaction/3` does not nest. `Delegates` counts outside of one today, so it has to open one there.
- *The order's body* is made at `ask/3` and checked there as the node will check it. So a start that no node
  could read is refused at once. It has the brief, so only `order/3` reads it. It names an account, and has no
  login.
- *The cue* `host_agents:<host>` is the caller's, after `Link.write/2` answered: a cue from inside would come
  before the row is stored.
- *Who is next* among the waiting is the caller's too. A start whose push fails must hold up no other.

## 7d, second part. What the node tells, and what a person says

The same module moves the rows on. `apply_fact/4`, `lost/3` and `passed/3` go into the link in place of those of
`Sessions.Hosts`, and call them first. So the seat moves in the commit that keeps the fact.

| What comes | The start |
|---|---|
| Its end is done, or the node never had the agent (`no_session`) | Over, and its seat is free |
| `gone`, the first time, with no end ordered | Waits for its one resume, and keeps its seat |
| `gone` else | Over |
| Refused: the node runs another commit | Waits again, and keeps its seat |
| Refused for another reason | Over |
| Any outcome that is `unknown` | As before: the process may run |
| The node lost its store | `lost`. Only a person's word frees the seat |
| A person's word (`word/2`) | Over. Refused while the node still answers for the agent |
| A give-up (`give_up/2`) | `given_up`: the seat stays until the end is told. The name and the branch are free |

- *A branch never stays held unseen.* `prepare/2` says that something may be on the host. A start that is
  stopped before that frees its branch in the same step. Each other start that is over and still holds its
  branch is in `owed/1`, which 7e's process works off.
- *A give-up moves the fence twice.* The row of the host that is left gets the next number, and the new start
  the one after it. So the mail settles what was on its way there before the new start is asked for.
- *Why a host can't say* whether a process runs is on the start's own row, `doubt`, by the fact's fence.
  `host_agents` has one row for a name, so a newer start would overwrite it, or lend its own. `passed/3` goes
  into the link too.
- *A name that was given up on a host* can't be asked for there again until its end is told (`still_there`):
  the node would refuse it while the old process lives.
- *A resume* needs a first message from the caller, and goes on in the session that the node told. A process
  that died before it told one gets the first order again.

**For 7e:**

- *A symptom for a person.* `unsure/1` names each start whose host can't say whether its process runs, with
  why: `store_lost`, `passed`, or `left` with the tries. A symptom needs a process that writes it to the
  `Watch`, so 7e's process does. It must be there before 7f. The same goes for a `head` that is `held`.
- *`Starts.told/3`* is called for a `head`, once `Again` is split: only then does the row say which run counts.
- A test that a crash prints no order's body: 7e has the first process that holds one.

## 7e, first commit. Taking a tree up again, step by step

`HostGit.tla` had this as one step, `Again`. It is now what the code can do, with a call in the middle that can
be cut:

| Step | Where | What |
|---|---|---|
| `Again` | Instance | Takes the branch again and writes the use's new number, in one transaction |
| `Marks` | Host | Raises its mark to that number, and answers. Or answers `gone`: the tree is not there |
| `MarksUnheard` | Host | The same with its answer lost, or late. The instance asks again with the same number |
| `GoesOn` | Instance | Orders the start, only after the answer |
| `Begins`, `Refuses` | Host | Starts the run, or refuses the order with no process run |
| `Hears` | Instance | The new run began: the earlier end counts no more. Or it was refused: that end stays |
| `Stops` | Instance | A person stops it before the order. The earlier end stays the start's end |

- *The number of the use and the run are two things.* The number rises before anything runs. A head that comes
  in between is of the last run, and still counts. If the number decided that, a start given up in between
  would never get its end, and its tree would stay for ever.
- *A removal names the instance's newest number*, and the host refuses one below its mark. After a mark that
  never arrived, the host's mark is the lower one, and the removal goes through.
- *While it waits for the mark*, the branch neither lands nor is released, and no removal is asked.
- *After `gone`* the start is over. Its end was told and fetched, or the tree could not have been removed.

## 7e, second commit. The mark in the code

`HostGit.use_again/3` marks a use: `refs/caf/starts/<start>/use` names a blob with the number. It runs under the
checkout's lock, as the removal does. `HostGit.remove/3` names the row's `use`, and is refused `{:used, use}`
after a later one. The rows (`HostGit.Starts`) have a function for each step of the instance:

| Function | The spec's step |
|---|---|
| `again/2` | `Again` |
| `marked/3` | The answer of `Marks`. One for an older number is refused |
| `goes_on/2` | `GoesOn`, in the transaction of `HostSeats.order/3`, which refuses a resume with no mark |
| `ran/2` | `Hears`, when the run began or may have, in the transaction of the fact |
| `stays/2` | `Stops` in `HostSeats.stop/3`, and `Hears` when the order was refused with nothing run |
| `removing/2`, `removed/3` | `AskRemove` and the answer of `Removes` |

`land/2` and `release/2` are refused `:again` from the new number until the host said what became of the
order.

**The instance keeps the earlier end**, and the node does not tell it again. The first version cleared it with
the order. A host that then refuses the order, for a login or another commit of the app, tells no other end,
and the branch would be held for good. The end stays on the row, and only the word that a run began takes it
away. The other way, a node that tells its last head again at a refusal, needs a second rule for when a fact
that was told is told once more. The model has the refusal now, with a break: `EndForgotten`.

A start that is ordered to go on can be given up, though its row still has an end. That end may be over.

## 7e, third commit. An end that no host will tell

The outcome of an order to go on, or the `head` of a run, may never come: a person passed over it, or the host
lost its store. Two tests showed it: the start stayed `ordered` for ever, and its branch was held.

- *The outcome is not awaited.* `HostSeats.passed/3` and `word/2` take the run as one that may have begun
  (`Starts.ran/2`, `by_word/2`). The earlier end counts no more.
- *The end by a person's word.* The word says that nothing of the agent runs there. `Starts.by_word/2` writes
  it on the row, with a number. The next fetch gives the end, if it began after that: its caller hands the row
  that it read before the fetch to `fetched/4`, and the numbers must be equal. A restart loses nothing.
- *A head that comes after all* is the end until that fetch gave one. Later it is refused `{:told, commit}`,
  which 7e's process logs, and the row stays: that commit may be landing.
- *Who may give the word.* `headless` says that no head comes by itself. `unsure/1` names such a start as
  `no_head` once it is over. While its head can still come, the word is refused.
- *A give-up of a start that is over* frees its branch when it has no end. If the host comes back, the word and
  a fetch still give the end. That commit is kept and never lands, and then the tree can be removed.
- *A branch that is not there* is the start's loss (`lost`), as before. The word stays on the row.
- *An earlier start's outcome never comes after a new order.* A node settles an order once, with one outcome. It
  tells `gone` only when no order is open and the outcome of the run's start was told. A new order needs that
  `gone`, or a refusal. So `hears/3` does not compare orders.

In the model: `Passes`, `Says`, and a fetch of two steps, which only the configurations with `Words` take.

## 7e, fourth commit. The way up to the order

`HostSeats.Moves` is the process that moves the rows. This part takes a start that waits up to its order. Resumes,
fetching, release, removal and the symptoms are the next parts.

- *One pass for each host at a time*, in a task with its own connection. A host that is off or slow holds up its
  own starts alone. No start on this machine calls this process.
- *The oldest first.* One that can't go on says why in its row, and the next may take the free seat. So one start
  whose worktree can't be made never blocks its host.
- *Asked before anything is sent.* `HostSeats.ready/3` is `order/3`'s own check, also called before the git. A
  start that waits for a seat, the node's commit or the end of quiet hours has nothing on the host.
- *Asked again right before the order*, since the git may have taken minutes. The node's own check of the commit
  still stands behind it.
- *A failed step is tried again* every `every:` ms, or when the process is told to look. Its reason stays on
  the row, as `[step, "refused" | "unknown", reason]`.
- *A stop meanwhile* wins: `order/3` reads the row in its own transaction. The tree is then in `owed/1`.
- *No brief in a crash.* `order/3` reads the start's body in the link's process, so neither this process nor a
  pass ever holds one.

- *A busy store* ends neither the process nor a pass. The process never opens the store itself. One start that
  meets a busy store is "not now", with one line in the log, and the next one is tried.
- *A start that crashes its pass each time* does block the ones behind it on its host. That is a fault to mend, with
  a crash report at each try, and stopping that start frees the others.
- *An order whose answer is lost* may be written. The pass asks the link once more, which answers only after it took
  the order, and then reads the row. When the link doesn't answer that either, an order written later sends no cue.
  The node's next fact about the agent does.
- *A link that crashed at the order* leaves `["order", "unknown", "exit"]`. Its exit reason stays out of the row: it
  may hold the order's text, or a reference, which can't be stored and made each pass crash in a first version.
- *The words of a failed step* are cut to their last 500 characters. They can differ at each try, by a pid or a
  port. So the step and the kind alone say whether the reason is a new one: `since` stays, and no cue goes out.

**The resume**, in the same pass. The seat is kept, so it waits for the node's commit and quiet hours alone.

- *The number first, then the mark, then the order* (`Again`, `Marks`, `GoesOn`). A mark with no answer is asked
  again with the same number. `order/3` refuses a resume with no mark, so no crash in between can order one.
- *The tree is gone:* the start is over, at the end it had. The two rows are two commits. After a crash between
  them, `again/2` is refused `{:removal, "gone"}`, and the next pass writes the second.
- *Its first message* is the caller's, by `first:`. It is the framework's word to go on, so a pass may hold it.
  7f says which word, and stores it as a message.
- *Trunk is not pushed again*, so the resumed agent sees the trunk that is there.

**The times that 7f gives it**, not measured yet:

- `every:` 30 s. A pass over a host that is not heard, is quiet or is full only reads rows. So the pace costs
  little, and a person sees a start go on within half a minute of the cause being gone.
- `timeout:` 5 minutes for each step, since the first push of a project carries its whole history. A start has four:
  checkout, trunk, base and worktree. A step that fails ends that start's turn, so a host that hangs costs each
  start in a pass one bound. One that is merely slow could take four, 20 minutes, while the next waits.

It adds no step to the models: the git steps are `HostGit.tla`'s, and the order is `Grant` of `HostSeat.tla`.

## 7e, fifth commit. The end that a node tells

`HostSeats.apply_fact/4` gives a `head` to `Starts.told/3`, in the link's transaction.

- *By its run.* The row keeps `run_n`, the number of the order that began the last run, or may have. A run's key
  has that number. So a head of an earlier run counts for nothing, and one of a start that was given up finds its
  own row, though `host_agents` has a newer start under that name.
- *A head that is refused* is one line in the log, with both commits.
- *A head that will never come* (`final`: the branch or the tree is not there) leaves the end to a person's word. One
  that is `held` still comes.
- *No agent ever ran* (`run_n` is nil): the end is the base (`Starts.never_ran/2`). That is a first start that was
  refused with no run, given up or not, and one that was stopped after its tree was prepared. After a run, a
  later refused start says nothing about the branch, and the head of the last run is the end.

**For the symptoms**, with those named above: `tree_gone`. The agent was not done, and what it had not committed is
gone with its tree. A person reads the agent, the host and the last commit that is known. In 7f the parent is told
the same.

## 7e, sixth commit. What comes back, and what goes

After the starts that wait, a pass does the steps of git that others are due (`HostSeats.due/2`): `Fetch`, then
`Release`, then `AskRemove` and `Removes`. All are steps that `HostGit.tla` has, so no model changed.

- *When a fetch is due.* When something is new since the host last answered one: a turn ended, an end was told, or a
  person gave their word. The row keeps what the last answered fetch was for (`asked`: the newest turn, the end
  and the count of words). So a step that got no answer stays owed over a restart, and one that was answered is
  not asked again by itself.
- *After a word* the fetch is due also when the commit there was fetched before. Only that fetch gives the end.
- *The release comes before the removal.* It needs no host, so a host that is off keeps no branch whose commit is
  here. In the same pass the removal follows, before the next start on that host.
- *A removal* that was refused with a named reason (work not committed, a moved branch and so on) is not asked
  again. After any other answer, or none, it stays asked, and the start stays over.
- *What a person has to see* is `stuck` in the row, with its time: `lost`, `moved` or `kept`. A step that failed is there
  too, and goes once it works. Each change sends the cue. A new word asks a host again that had lost the
  branch after an earlier one.
- *Quiet hours and the node's commit* hold none of this up: no build runs, and no order goes out.

**For the symptoms**, with those above: `stuck` with `lost`, `moved` or `kept`.

**For 7f:** its link calls `Moves.look/2` when a turn, a `head` or an end was told. Without it, the fetch begins after
`every:` at the latest. From 7f on the tables are in use, so a new column needs its own step for a table that is
there.

**7f's order of deployment:** every build that a node may go back to when 7f goes on must know `setting` ("7g, last
commit"). So a build with that commit is on every node, and is the one it goes back to, before 7f is.

**For 7h** (built, below): one act of a person, "ask the host again", for `kept`, `moved` and a `lost` with a known end. Until then
nothing asks the host again after those. For a `moved` one the act names the commit that becomes the end. It must be one of the
two on the row, the one told or the one fetched. There is no default, and any other is refused by name. The panel
shows both. The act never deletes the one not chosen: its branch or ref stays until a person removes it. If the told
one lacks commits that only the fetched one has, the answer says how many.

**Limit.** A host that is off costs each start that is due a step one failed connection in
each pass.

## 7e, seventh commit. What a person has to see

`HostSeats.Symptoms` reads the rows, and `Moves` writes the symptoms to the `Watch` every `every:` ms. Nothing acts on
one. Each names the agent, the host, the branch, the parent, why, and the commits that are known.

| Kind | When |
|---|---|
| `host_unsure` | Nobody can say whether the process still runs: `store_lost`, `passed` or `left` |
| `host_no_head` | The start is over, and no host will tell its last commit |
| `host_head_held` | The last commit is late, with the processes that hold it and since when |
| `host_work` | The start is over, and its row is `stuck` by `lost`, `moved` or `kept` |
| `host_tree_gone` | The tree was gone when the agent was to go on |

- *A `lost` while the agent runs* is none: the fetch after its next turn settles it. Nor is one while the end of a start
  that is over is still to be told, since that end gets its own fetch.
- *A state is one occurrence*, by the start and when it began (`doubted`, `stuck_since`), since the `Watch` never opens
  a state twice.
- *A late head* is kept on the start's own row (`held`), so one of a start that was given up is seen too.
- *`host_tree_gone`* passes once a later start has the name or the branch. A person who wants neither can't clear it:
  the `Watch` clears only what it asked a person for. A kind that is shown only is never asked.
- *A step that keeps failing* is no symptom. Its row says so, with the time it began.

**For 7h too** (built, below): a person's act that clears a `host_tree_gone`, and the cue `host_agents:<host>` for the host that was
left when a person gives a start up.

*No order's body is printed.* The link's process builds it. Two tests: the store refuses the order after its body was
built, and the link crashes after it wrote one. Neither the log nor the row has the brief.

## 7h, first commit. What a person does about a start that is over

`HostSeats.Acts` has the acts. Each runs in the caller's process, and hands on the cue `host_agents:<host>` itself.
The panel that calls them is a unit of its own.

- *`ask_again/3`*, for a `stuck` of `kept`, `moved` or `lost` with a known end. The branch is fetched first, always: a
  tree that was kept for its files may have a new commit since. Then the removal is due again.
- *`choose/5`*, for `moved`. The caller gives the two commits that the person was shown, and which of them is taken. Any
  other is refused by its name, and a page that is old is refused `:changed`.
- *Both commits get a ref first:* `refs/caf/kept/<host>/<start>/told/<commit>` and `…/fetched/<commit>`. Nothing in this
  library removes them. A told commit that no branch of the host has any more is still fetched, by its name: the
  checkout there allows it (`uploadpack.allowAnySHA1InWant`). If its disk does not have it, the answer is
  `{:not_here, commit}`.
- *The answer's `without`* is how many commits the other one has and the end does not.
- *`seen/3`* clears a `host_tree_gone`, and *`give_up/4`* is `HostSeats.give_up/2` with its cue.

**Other than planned:** after the told commit was chosen, the worktree goes too. The row has a `tip` now, the commit
fetched last, and a removal names that one. The host's branch is there, and that commit has a ref here. So no tree
stays behind for a choice.

**The model.** Rules 6 and 8 of `HostGit.tla` changed, and `Choose` takes the place of the word that took only a commit
that contains the told one. With `Rewrites` a process that was left may rewrite the branch after its head was told.
TLC found one mistake of mine: a run that went on after a choice, and ended at the commit not chosen, was never
fetched, since that commit was the last one fetched. So a new run takes the choice away.

| Break | What fails |
|---|---|
| `ToldDropped`: the told commit gets no ref | `LandedWhole` |
| `FetchedDropped`: the fetched one gets none | `NoneLost` |
| `ChoiceStays`: a new run leaves the choice | `AllDone` |
| `WordAny`: a commit fetched before the end is offered | `EndIsEnd` |

`HostGit_Choice` has 56,890 states, 5 s. `slow/HostGit_ChoiceTwo`, with two starts, has 2,744,280 in 109 s.
`HostGit_Again` grew from 791,443 states to 2,067,365, too many for the fast set. It is `slow/HostGit_AgainLarge` now.
The fast one has one commit in place of two: 374,018 states, 7 s. Only the slow one has two commits of a start
together with lost answers (`Cuts`) or with a third run. `HostGit_Choice` and `HostGit_Word` have two commits, with two
runs and no lost answer. Every break still fails in the fast set.

*Joined into one step:* `Choose` is the refs and then the row. The refs are only added, under names that no other step
reads, and the row is compared again in the transaction that changes it.

**Each guard was taken out of the code**, and a test failed for it:

| Taken out | The test that fails |
|---|---|
| the told commit's ref | "Choose: the fetched commit is the end, and the told one is kept" |
| the fetched commit's ref | "Choose: the told commit of a rewritten branch is the end, and the fetched one is kept" |
| a fetch with nothing new keeps the choice | "a choice stays when the host is asked again and has nothing new" |
| `ask_again` fetches first | "a kept tree whose branch moved is fetched before it is asked for again" |
| a resume with the same end is fetched again | "a resume that ends where the run before ended is fetched again" |
| a new run clears `tip` | "ChoiceStays: a run that goes on after a choice has an end and a fetch of its own" |
| the removal names `tip` | "Choose: the told commit of a rewritten branch is the end, and the fetched one is kept" |
| a give-up's cue only for a start that is there | "a give-up with no answer from the link tells the page only of a start that is there" |

**For the panel's unit:** it shows `without`, what the end would lack, before the person chooses, where it can.

## 7h, second part. A person removes a host

`HostSeats.Removals` is one act of a person, for a host that does not come back. They read what it closes
(`shown/3`) and give the counts back. If one differs by then, the answer is the new list and nothing has changed.
A host that is quiet or asleep is never removed by itself.

**What it does, in one transaction on the host's link** (`Link.remove/2`):

- the link lets its carrier go, and takes no carrier and no order any more, also after a restart;
- each open order is `unknown` with the reason `removed`. The sender of a message reads that the host was removed and
  may still run the agent;
- each start is over, and one that had a seat is `noted`. A noted agent holds no seat, no name and no branch. A
  person can close the list of them, and the rows stay noted.

**What was confirmed is not what the host has.** In the model a removal knows what the host stored. The instance
knows only what the node confirmed, and that word may be what was lost. So no open order is ever called "never
sent", and a start among them may have run. `HostSeat.tla` does not model this.

**No ssh goes there.** `Dial` asks the link before it starts ssh. After `removed` the carrier sets no timer and
reads `dial: :removed`. After a restart it asks once more, and starts no ssh. `Link.status/1`, `Link.Heard.read/1` and
`host_links/1` read `removed` too: no time counts as unheard, no notice is due, and the symptom `stuck_link` passes.
`host_down` stays as it was. It says that the processes here ended, which is true of a removed host as well.

**A message to an agent there** ends once, and its sender reads that the host was removed and the message was not
sent. `HostSeats.home/2` answers `{:unknown, {:removed, host}}`, for one that waited and for one sent later. A row that
was marked, and whose order the link then refused, goes the same way. What the link had is `unknown`, as before.

**A fact that meets the removal.** Before the transaction it is applied and confirmed. After it, neither: the
node hears nothing, so it keeps the fact.

**A last commit that is only on the host** keeps its branch. The start reads `["lost", "removed"]` with the commit, or
`no_head` when no end was told. That is read from the rows, not stored: a fetch that began before the removal and
failed after it would write over it. A person gives the start up, and the answer names the told commit and the
fetched one. `Drops` in `HostGit.tla` lets a person do so on any host. The code is stricter: elsewhere it is refused
`:told`, because the commit can still be fetched. `AllDone` assumes that a person does give up such a start.

**Not in it.** The host comes back in the third part. The page for all this is a unit of its own.
Asking the host again, choosing a commit and a word are refused `{:removed, host}`. Each needs a fetch.

`bin/check-model HostSeat` is 37 of 37, `HostGit` 34 of 34. The new configurations:

| Configuration | States generated | Seconds |
|---|---|---|
| `HostSeat_Removed` | 145,861 | 16 |
| `HostSeat_RemovedLost` | 385,444 | 30 |
| `HostSeat_RemovedTwice` | 616,608 | 51 |
| `HostGit_Dropped` | 302,743 | 11 |
| `HostGit_Again` (smaller) | 374,018 | 6 |

The old `HostGit_Again` is `slow/HostGit_AgainLarge` now. It was not run again under that name. The new breaks:

| Break | What it does | Fails |
|---|---|---|
| `SentLater` | an order that the host never got is sent at the return | `NoneSent` |
| `OldGoneClears` | a `gone` from before the return clears the agent | `NoLateEnd` |
| `OldGoneOpens` | such a `gone` opens the start again | `OldIsOver` |
| `AnyEnd` | of two removals, the first one's end clears too | `NoLateEnd` |
| `EndByFence` | the end answers "over" while the process lives | `SeatCovers` |
| `EmptyClears` | a host with an empty store clears its agents | `SeatCovers` |
| `CloseForgets` | closing the list forgets the agents | `SeatCovers` |
| `ClearedSilent` | an end is not told to who removed the host | `RemoverHears` |
| `DroppedUnfetched` | a start with a lost commit can't be given up | `AllDone` |
| `GoneWaits` | a replaced disk is waited for | `AllDone` |
| `ByBranch` | the cleanup goes by the branch, not the start | `TreeStays` |

`HostSeat.tla` has no fences. In `EndByFence` an end that the node judges by its fence is one that answers too early.

**Each guard was taken out, and a test failed:**

| Taken out | What failed |
|---|---|
| the link refuses a carrier; an order; both after a restart | a removed host gets no carrier and no order |
| the carrier is let go | a fact is applied before the removal, and not after it |
| an unconfirmed order is among the open ones | an order that the node stored, with its word on that lost |
| `ask/3` refuses the host | the host takes no start |
| no fetch and no cleanup is due there | a commit that is only on the removed host; a start that never ran there |
| an open start order may have run | an order with no word from the host may run there |
| only a start with a seat is noted | the person gives back what they were shown |
| the agent's fence moves | the host takes no start |
| a lost agent did run | an agent that was lost before stays lost |
| the branch that is held shows as `lost`, or `no_head` | a commit that is only on the removed host; an order with no word |
| what only the host can settle is not shown | what only the host could still settle |
| a word is refused | an order with no word from the host |
| a told start is not given up on another host, by either function | a host that is not removed is asked for the commit |
| the counts | the person gives back what they were shown |
| a commit that is here needs no give-up | a host that is not removed is asked for the commit |
| `ask_again/3` and `choose/5` are refused | the host takes no start |
| a message that was read and not answered gets its word | with no answer the sender is told once |
| the link is asked before ssh; no timer after `removed` | a host that was removed is let go, and no ssh goes to it again |
| the link reads `removed`, and says so at each start | a removed host gets no carrier and no order |
| the link says so at the removal, before the cut | a host that a person removed is not unheard; the cut of a removal starts no count |
| `Heard` takes it, keeps it, and drops its count | the same two |
| a stuck fact is over there | a stuck link whose host a person removed is stuck no more |
| `home/2` names the removed host; the rows end | the tests of `mailbox_removed_test.exs` |
| a marked row, and what rides it, go back when the link refuses | a marked message that the link of a removed host refuses |

## 7h, third part. The host comes back

`Removals.take_back/2` is a person's act too. A host that is heard again is never taken back by itself.

**The numbers are a spec of their own,** `LinkReturn.tla`. In `HostSeat.tla` a removal knows what the host stored. The
instance knows only what was confirmed. The node takes the next number alone, and drops one that it has. So:

1. each order that was never confirmed keeps its number and is an end `now`, for the agent and fence it had;
2. behind those goes one new end for each noted agent. Its number is above every one ever written, so the host
   can't have it;
3. only the answer to that number clears the agent. The answer to a number that was replaced may be about the
   order that stood there before. The link takes it, and tells nobody;
4. a second removal and return do the same again, and the end of the first return clears nothing.

The model replaces orders only when its one agent is noted. The code does it for every unconfirmed order of the
host, whatever its kind and agent. Else a number would be missing, or a message would go out late.

**The first text of a replaced order is gone.** Its `kind` and `body` are written over. That it was replaced stays in
sight: its outcome is `unknown`, its detail `removed`, and `link_replaced` has the range of numbers with the time.

**The new end** goes out under the fence as the removal moved it. The node judges an end by the agent's name.
`done` clears, and so does `refused` with `no_session`, since nothing of it runs there. After an `unknown` the node goes on
ending the process, so a later `gone` clears. After `left`, an answer that was passed over, or a refusal with any other reason,
nothing more comes. It shows with that reason, and a person's word clears. A node refuses so when the name is no
delegate's there, or when it can't read the order.

**No `unknown` of an end is left alone by the node** (read, not tested as a whole). It is stored for the run that
the row names, in the commit of the outcome, and `Recoveries.Ends` reads that until the row says that no process runs.
A loss of power settles the row, and `gone` is told. An earlier `left` does not count, since each end has tries of its
own. A node passes over no order. A row with no start order would be left alone, and a node writes none.

**An agent whose host had lost its store** gets no end, at the return or later. An empty store answers `no_session`
whatever runs there. Only a person's word clears it. The same holds when the new store shows itself after the return.

**Until each noted agent is cleared, the host takes no start:** `{:refused, {:returning, host, agents}}`. Elsewhere the
name is free, as before.

**The work left there** comes in by the steps that were there before. The fetch is due again, and the head of the
last run is taken though the start is over. No worktree is removed while the agent may still run in it. The list of
the host is open again, also when it was closed. It tells the person of each agent: cleared or not, the commit told,
and the commit fetched.

**The carrier dials again at once.** The link says `:returned`, and the host's tree hands it on. If the return comes
before the carrier heard of the removal, it is kept until then. After a restart between the commit and the first
dial, the carrier starts as ever, and the link no longer refuses it.

**Each guard was taken out, and a test failed:**

| Taken out | What failed |
|---|---|
| an unconfirmed order becomes an end | an order that was never confirmed goes out as an end; two more |
| nobody hears of the word on a replaced number | the word on a number that was replaced; a second removal and return |
| the link opens again, also after a restart | an order that was never confirmed; a second removal and return |
| the link says `returned`, and the host's tree hands it on | a host that a person takes back is dialed at once |
| a return that comes before the end of the last dial is kept | a host that is back before the carrier heard of its removal |
| the count of the time without a word starts again | a host that is taken back is unheard after the same time |
| `ask/3` refuses until each agent is cleared | only the answer to the new end clears; two more |
| a host that is back is no removed one, in both reads | five tests for one read, eight for the other |
| only the newest number clears | only the answer to the new end clears; a second removal and return |
| a `gone` from before clears nothing | only the answer to the new end clears |
| a lost agent gets no end | an agent that was lost gets no end at the return |
| a new store after the return makes it lost | a host that is back with a new store |
| no worktree is removed under a noted agent | the work of an agent comes in after the return |
| with no run there, its end is asked for | a host that knows no run of it |
| a refusal keeps its reason | a new end that the host refuses |
| a setup that is gone has no head | one whose setup alone ran |
| an answer that was passed over is a doubt | an answer that was passed over proves nothing |
| a noted agent shows for `left`, `passed` and a lost store, and for nothing else | one that the host could not end; after an unknown end |
| a word is refused while the answer can come | only the answer to the new end clears; after an unknown end |
| the word asks for the end too | one that the host could not end |
| the closed list opens again | the work of an agent comes in after the return |
| a second removal of one host is taken | a second removal and return |
| the cue for the host's agents | after an unknown end |

## 7f, first commit. An end that the host refuses

A node can refuse an end for another reason than `no_session`. Before, the instance took no notice: the agent kept
its seat, and nobody was told why. Now the reason is the row's doubt, `["refused", reason]`, and `unsure/1` shows the
agent. A person looks at the host, and their word frees the seat. A doubt that is shown already stays. One that
is not shown, an earlier end with the outcome `unknown`, is replaced, since the node says nothing more after a refusal.

| Guard taken out | The test that fails |
|---|---|
| the clause itself | an end that the host refuses keeps the seat with its reason |
| it replaces a doubt that is not shown | the same |
| it keeps a doubt that is shown | the same |

## 7f, second commit. The report's model

`HostReport.tla` says how the report of an agent on a host gets to its parent, before the code. Its header has the
rules. What it settles:

- **The report is the first of the start's turns that the instance stored**: the brief's, or the one of the resume's
  word when the first run ended with no turn. A later turn goes to the parent as well, under its own key. Which
  is the first is read from the stored turns. Read from what the parent has already, a restart between the reply
  and the cursor would give the parent one turn twice (`KeyByRow`).
- **A notice never takes the report's key.** After a give-up or a removal the host may still have the report. It gets
  to the parent whenever it comes, and the notice says that it may.
- **Whether a start is over is read before its turns**, as in `HostReply.tla`.
- **A turn that a person passed over is told to the parent.** The first version of the model had no such rule, and a
  check failed: the agent idles, its start is not over, and its parent waits for ever.

| The case | Where |
|---|---|
| a turn's fact that comes after `gone` | `HostReport_Lag` |
| a resume between the turn and its report | all four, each with a restart of the instance |
| an end that is asked while the turn is on its way | `HostReport_Ended`, `HostReport_Lag` |
| a give-up, a removal and a return with a turn still at the node | `HostReport_Away`; a removal in `HostReport_Lag` too |
| a lost store, and a fact that was passed over | `HostReport_Lost` |

The parent itself has no state in the model. A report goes to a name, and the mail keeps it while that agent is moved
or ended, as for a delegate here.

| Configuration | Distinct states | Depth | Seconds, on a loaded machine |
|---|---|---|---|
| `HostReport_Ended` | 3,209 | 26 | 5 |
| `HostReport_Away` | 13,531 | 28 | 8 |
| `HostReport_Lag` | 51,743 | 32 | 23 |
| `HostReport_Lost` | 140,775 | 33 | 50 |

| Break | Fails |
|---|---|
| `CursorFirst`, `OnlyRunning`, `TurnsFirst`, `GoneTells`, `UnsureFinal` | `NoFalseAlarm` |
| `KeyByRow` | `NoneTwice` |
| `TakesKey` | `TurnArrives` |
| `UnsureSilent` | `OverIsHeard` |
| `SkipSilent` | `ParentHears` |

## 7f, third commit. What a start with a host reads

Four reads and one entry of the config, each used by a later part of 7f. Nothing calls them yet.

- **`HostSeats.here/2`** is new-7's answer. A start on this host calls it in the transaction that writes its own row.
  It marks the name's newest row on a host, and `home/2` answers `:here` from then on. It is refused while a host
  has the agent. When the name goes to a host again, that new row has no mark. The mark changes nothing else: a run that was
  given up keeps its seat until its host tells its end.
- **`HostSeats.edges/1`** has the agents of the hosts as `Grants` reads the tree: name, project and parent of each
  name's newest start. One that is over stays in, as an ended agent here does. One that started here since is left
  to `Sessions.Agents`.
- **`HostSeats.unheld/1`** names the branches in a host's checkout that no start on that host holds. It reads the newest
  `head` of each project there. A node tells one at the end of a run alone, so each entry has the time it was told.
- **`node: %{home: dir, cap: n}`** says how many agents a host takes at once. Without `cap` it takes none, so a host that
  has a node today changes nothing.

`here` is a new column. The table is in use on no instance before 7f is, so it needs no step of its own.

| Guard taken out | The test that fails |
|---|---|
| `here/2` is refused while a host has the agent | a name that starts here is here |
| `here/2` marks the row | the same |
| `home/2` reads the mark | the same |
| `edges/1` leaves a marked row out | the same |
| `unheld/1` counts the held branches of its own host alone | the branches that no start holds |
| `unheld/1` leaves out a held branch, and only while it is held | the same |
| `unheld/1` takes a project's newest head alone | the same |
| an empty list counts as the newest | the same |
| `unheld/1` leaves a removed host out | the same |
| a `cap` is a positive integer | a host's entry names its node's home |

## 7f, fourth commit. A start with a host

`Delegates.start_delegate` takes `host:`. The start gets a row in `host_seats` and none in `delegates`, and answers at
once. An instance without `on_host:` refuses each host with `no_node` and opens no table of the hosts. The app does not
give it yet, so nothing changes on a running instance. `Delegates.OnHost` has what a start on a host asks for beside the
checks that every start has.

- **The cap is one over all hosts.** A start here counts the hosts' agents in the transaction that writes its row, and
  `HostSeats.ask/3` counts the agents here in its own. Both starts go through `Delegates`, one at a time.
- **The account** is the one with the most room, by the function that a start here uses. It picks among those that the
  host is lent and that its own check read as logged in. With all of them at their limit the start is refused with the
  time, and does not wait.
- **The host** must have a node and a `cap`. While a person holds it, or it has quiet hours, the start is refused with
  the reason, and for quiet hours with their end. A host that does not answer refuses nothing: the start waits there.
- **The commit** that the branch begins at may need a fetch. It runs in the caller's process, so it holds up no other start.
- **A name** goes to a host once no delegate of it is left here. One whose process is gone with no report still counts,
  since it may be resumed here. Its parent ends it first.
- **Options.** An order carries the launch variables alone. Each other option, `interactive:` and `keep:` are refused by
  name.
- **A project that the node's config does not have.** The instance can't know it before the order, since no fact names a
  node's projects. The node made the agent run without the project's setup, and said nothing. Now it refuses the start
  with `unknown_project` and the name. The parent hears that by the notice of a refused start, which 7f-5 brings.
- **A repeated start** is looked for first, before the host, the commit and the accounts. A caller whose first answer
  was `unknown` may ask again in quiet hours or at a limit, and must not read that nothing started.
- **Messages that an earlier agent of the name never took** end, as at a start here. That comes once all
  of `HostSeats.may/3` has passed, and never on a repeat: those messages are the running agent's. A start that is
  refused after it, as another start holds the branch or an option does not fit an order, has ended them too. That
  harms nothing, since that agent is over.
- **A resume here** is refused with `{:taken, host}` while a host has the name. An agent whose row here ended frees its
  name, though its row in `Delegates` may still ask for a resume. All three paths of `Delegates` check it before they
  store the word to go on: the resume after a kill, the word after a limit, and the parent's resume after a lost
  login. A move does not check it yet (new-10).

| Guard taken out | The test that fails |
|---|---|
| a start here counts the hosts' agents before its pick | a start on another host waits there |
| a start here is refused while a host has the name, before its pick | the same |
| a start there counts the agents here | an agent here holds its name and its parent's cap |
| the claim counts in its own transaction | the claim of a start here |
| the claim marks the name as one of here, at a start | a name goes to another host once it is free here |
| the same, at a start that waits at a limit | a start that waits at a limit here |
| a refused claim writes no row | the claim of a start here |
| a name that has a row in `delegates` is refused there | a start that waits at a limit here |
| a name that has an agent's row alone is refused there | an agent here holds its name and its parent's cap |
| the same start again is the first one, for its parent alone | a start on another host waits there |
| a repeat is looked for before the host and the commit | a repeated start on a host is the first one |
| the same, again after the fetch | a start stored while the same one looks for its commit |
| messages of an earlier agent end | a start on a host ends what an earlier agent never took |
| they stay when the start is refused | the same |
| no resume after a kill while a host has the name | a killed delegate is not resumed here |
| no word after a limit then | a delegate at a limit takes no word here |
| no resume after a lost login then | a parent resumes no delegate with a lost login here |
| only an account that is logged in there | a start on another host is refused by the reason |
| `cap`, a hold and quiet hours, each | the same |
| `interactive:`, `keep:` and other options, each | the same |
| the node refuses a project it does not have | the node's test of a worktree of its own |

## 7f, fifth commit. A turn that stopped is no report

`HostReport.tla`, rules 2 and 9. A turn may stop at a usage limit, or with the login lost. It was the report when it was
stored first. Now the parent is told why, and the first turn after it that did not stop is the report, whichever
message began it. `HostChain.tla`, rule 4, names all three states of a call that count as open work.

| Configuration | Distinct states | Depth | Seconds |
|---|---|---|---|
| `HostReport_Stops`, new: a turn stops, and a later message brings the work | 40,844 | 34 | 7 |
| `HostReport_Lost`, the largest, with no turn that stops | 140,775, as before | 33 | 21 |

The new breaks each fail: `StopReports` (a stopped turn is the report), `StopSilent` (nobody is told of it),
`FirstStored` (with the first stored turn stopped there is no report) and `LaterUnread` (the turn of a later message is
never the report). One later message stands for all of them, and it comes only after a turn that stopped.
`bin/check-model HostReport`: 18 of 18.

## 7f, sixth commit. What the parent is told

`Delegates.HostReports` is one process for each instance, and its rules are pure (`HostReports.Rules`). It reads the
turns and the seats that the link stored, and stores the report, a later reply or a notice in `Mailbox`. The table
`host_reports` has what was told of each start. Nothing starts it yet: the wiring is a later commit.

- It is in `caf_delegates`, since the chain's rules are there. The model's header names it so.
- A step goes to `Mailbox` first, under a key of its own, and then to the start's row. A restart between the two
  stores the same key again, which changes nothing.
- **A start whose rows can't be read** holds up none behind it. Its step takes any exception, logs the start's id, the
  exception's kind and the calls it came through, and is tried again in the next pass. Before, it ended the task, and
  each later pass ended at the same start. The task's crash report was looked at too: it had the exception's message,
  with the agent's own words in it. So neither the message nor a call's arguments are logged.
- A start is read before its turns, since a run's turns are stored before its end.
- A notice names the brief when no agent got it. Else it says that a report which still comes is given.
- The notice of a stopped turn says what to do: send a message, once the limit is over. A node tells no time of its
  own. The turn's text has it as a rule, and is quoted.
- `host_seats` got `skipped`, a turn that a person passed over, since the `doubt` goes with the agent's next word. It
  got `began` too, when the start was asked for. No row of the mail has the brief, whose time bounds a report here.
- **One turn goes to one agent once.** After a turn that stopped, the report may be the turn of the parent's own later
  message, which `Mailbox` answers too. Either may be stored first. The mail's row now has `host_turn`, the turn that it
  was read from, and the second one is `carried` by the first. The turn is compared and not the text alone, since the
  report's key is the brief, which that turn does not name. A report that says more, as what is still open, is given
  whole. This is `Reply.tla`'s OneCopy in one process, so no new step was needed in a model.
- The same holds for two messages of one agent in one turn: the second answer is carried.
- `HomeMove.Encoded` lists the tables with a `host` column. `host_reports` has none: its key is the start's.

Each guard was taken out, and its test failed:

| Guard | What fails without it |
|---|---|
| a later turn of a first message is a reply of its own | rule 2's test, and the doctest |
| a turn that stopped is no report | rule 9's test, and two more |
| after a stopped turn, the turn of any message is the report | rule 9's test |
| with none stopped, only a first message's turn is | the doctest of `Rules.turn/4` |
| a passed-over turn makes it `unsure`, also once the run is over | both tests of rule 8 |
| the mark `skipped` | the same |
| a removed start that waited had no order | both tests of a removal |
| a turn of an earlier start's fence is left out | the test of a second start |
| the report's turn, for an answer that came first | the test of the parent's own message |
| the answer's turn, for a report that came first | the mail's test of that order |
| a message counts only since the start was asked for | the test of an earlier agent's message |
| a look during a pass asks for one more | the test that holds a pass up |
| one start's raise is its own | the test of a start that raises |

`told` in `host_reports` has no such test. Without it `Mailbox` is asked again at each pass and stores nothing, since the
key is the same.

What is still held back is not here: a report is told though a run or a call of the agent is open. That is the next
commit. No agent can start on a host before the wiring.

## 7f, seventh commit. A report waits for the agent's open work

`HostChain.tla`, rules 3 to 9, in `Delegates.HostReports` and its `Rules.held/6`. The node holds a turn for the
commands that it left open. The instance now holds the stored turn for what only it knows: a run, a job, a held wait,
a tool call, or the end of one that is in no turn yet. Nothing starts the process before the wiring.

- `host_reports` keeps the turn that is `held` and `since` when. A restart goes on from there. The report is stored
  under the brief's key once nothing is due, with the reply of the last turn that took an end.
- One look reads the calls, then the runs, then the ends that are owed, and the stored ends last. A call can begin a
  run, and an end is stored before its work is forgotten. The model reads all the work in one step.
- The turns are found by the messages they name, so an end's turn that was stored before the brief's own counts.
- The brief on a host is no row of the mail, so `Mailbox.notices/4` takes a time, `since:`, in place of its uuid.
- `MCP.HostCalls.open/4` lists the calls: `owed`, `mail`, and `answered` with `early` = 0 until its order has its outcome.
- The names of work and of ends moved from `Delegates` to `Delegates.Turn`, where both read them. F-983's names of a
  call that was told "later" are the same for a call of an agent on a host.
- When a start is over, the report is told with the names of what is open. The first `gone` does not end a start that
  has its one resume left: the run that is resumed may still take an end, so the report stays held.
- `open_bound:` ends the wait too, with the names. The time of an open run is not counted, as for an agent here
  (F-918), so a run that never ends holds the report for as long as `Runs` says it is open. That of a call or a
  held wait is counted.
- A turn with commands still `open` is the node's last word on it, so it is told at once, with every name.
- An end's turn that stopped is told as rule 9 says, and the next turn is the report. One of another message that
  stopped changes nothing while a report is held.
- A turn of the resume's word that comes while a report is held takes its place, if it says something. The parent then
  gets one report and not two. Once the report was told, such a turn is a reply of its own, as before.
- An end that a run took and died with has no turn, and its row stays delivered. So once the resume's word has its
  turn, an end that went in before the resume was ordered holds nothing (`Hosts.went_in_before/4`, by the numbers of
  the orders and words, not by a clock). One that was stored before the resume and that the resumed run took still
  holds. A turn of the run before carries nothing on past that of the word. `HostChain.tla` and `HostReport.tla`
  don't check this case, and the header of the first says so.
- A turn that a person passed over names no messages here. So an end that was delivered to such a start holds nothing up,
  and the report names it, since it is not known whether that turn took it.
- A report that names open work is told beside an answer of the same turn that the parent has: it says more, and
  `Mailbox` lets only an equal text carry it. An answer that comes after the report is carried by it.

Each guard was taken out, and its test failed:

| Guard | What fails without it |
|---|---|
| an end of the run before holds nothing after the resume's turn | the test of a run that died with it |
| an end that the resumed run took holds | the test of an end stored before the resume |
| that end holds nothing either when the resume's turn had no text | the test of a word with no text |
| a turn of the run before is older than the resume's | its test, and that of a turn with no text |
| a call counts as open work | OwedUncounted, GoneWaits |
| the calls are read before the runs, and the ends last | EndsFirst |
| an end that a stopped turn took is not waited for again | rule 9's test of an end |
| once a start is over, no mark of delivery is waited for | the test of an end whose delivery was not told |
| once a start is over, nothing is waited for | GoneWaits |
| an end delivered to a start with a passed-over turn does not hold | PassedWaits |
| the bound, the time of an open run, and when the last run ended | rule 8's test, for each |
| a turn with a command open is told at once | its test |
| an end's turn that stopped is told, one of another message is not | rule 9's test of an end, for each |
| the resume's word takes the place of a held turn, with a text only | its test, for each |
| what is held is told before a later turn of a first message is read | rule 2's test |
| while turns are still to be read, a start that is over does not end the wait | the test of what is read at once |
| a held report is looked at after an unsure notice too | its test |
| an `early` answer is no open call | the test of `HostCalls.open/4` |
| ends count from `since:` on | the mail's test of `notices` |

For the wiring (7f-7): `runs:` and `run_ends:` are the functions that `Delegates` has, `calls:` is
`&MCP.HostCalls.open/4`, and `open_bound:` is that of `Delegates`. The table `host_calls` must be there before the
first pass. An end that only a run or a wait tells is seen at the next pass, `every:` ms later at most.

## 7f, eighth commit. A finished agent there ends by itself: the model

`HostIdle.tla`, before its code. `HostSeat.tla` keeps the seat, and `Ending.tla` a delegate that ends here.

- The orders of one agent go in turn. An own end that was written before a cut would so be carried out before a
  message that was stored during it. Its order names the connection, and the node refuses it in any other.
- The instance may believe for a while that a dead connection lives. The end then has the old name.
- The node refuses the end also when a message is stored behind it.
- A held report keeps the agent. The bound begins once it was told, and `open_bound:` ends each hold.
- A person's or a parent's end is ordered also while an own end is on its way. Else it is lost when that one is
  `stale`. The one that finds the run over is `done`. `Sessions.Orders` answers so today, for a row that is free.
- What the model has as the one allowed gap: a message stored after the end was written, and not yet at the node.
  Each side sees a cut on its own, so this can also be just after a cut, before the node saw it.
- An older node refuses a `how` that it does not know as `bad`, and ends nothing (`Orders.read/1`).

Each break changes one rule, and TLC fails it: `NoName`, `BehindUnread`, `StoredUnseen`, `WorkUnseen`, `HeldEnds`,
`StaleStays`, `OldNode`, `OwnSwallows`, `LostSilent`, `SecondFault`.

## 7f, ninth commit. A connection has a name

For the own end, rule 4 and rule 7 of `HostIdle.tla`. No name that both sides know was there: `hello` in
`Link.Side` is a reference of each side's own. The version of the protocol stays 1, since a side reads only the
fields of a hello that it knows. `knows:` is given to `Link.Node` once a node carries own ends out.

| Guard of the connection's name, taken out | What fails |
|---|---|
| the name goes at a cut, and none is there while nothing is carried | the test of two connections, for each |
| another name each time | that test, and the one of a restart |
| a name that is no text is none, and `knows` is a list | the test of a name that is no text, for each |
| a side says what it knows | the test of what each side knows |

## 7f, tenth commit. The node carries an own end out

An end with `how: "own"` has a `connection`. `Orders.own/3` judges it in the transaction that begins it, so the
name and what is stored behind the end are of one moment. That transaction runs in the link's process, which can't
be asked there, so `Link.Node.write/2` gives the connection to a function of two. The plan that the node makes
before the transaction has no connection. It writes in either case, and is made again inside.

It is stale also for an agent that is not at rest, or that has a command running (since the nineteenth commit; new-14).
A person's or a parent's end names none, and is never stale. An end behind the own one does not make it stale.
A node says `own_end` in its hello (`Orders.knows/0`).

| Guard, taken out | What fails |
|---|---|
| the name is compared | the test of a later connection |
| a message behind the end makes it stale | the test of a message behind it |
| another end behind it does not | the example of `Orders.own/3` |
| an agent that is not at rest gets `stale` and no wait | the test of an agent that is not at rest |
| the look is made at all | the tests of a later connection and of a message behind it |
| the connection goes into the transaction | the test of an own end that is carried out |

## 7f, eleventh commit. The instance orders the own end

`Delegates.HostIdle` says when an agent on a host is at rest, and `HostReports` looks at each finished one in its
pass, after the reports. `host_idle` has since when. It is in the store, so unlike here (F-437) a restart of the
app does not begin the bound again.

- The calls, the runs and their ends are read first. The messages, the turns, the report and the seat are read in
  the transaction that writes the end, once more.
- The name of the connection is read before that transaction. It may be an old one by then, and the node refuses it.
- `ending` in `host_seats` is `own` for it, so there is no new column. `stale` makes it nil again. It is no
  symptom and no notice, and the agent's row in `host_agents` says nothing of it.
- A link that comes and goes gets one own end for each `end_bound:` at most, since the bound begins again in full.
- `stop/3` and `give_up/2` order their end beside an own one.
- An agent whose process is gone while its own end is on its way is over, and is not resumed.
- A removal closes the order as it closes any other. No code was needed for it.
- `finished` agents in `agents`, with the host and since when, and the refusal at the cap come with the next part.

For the wiring (7f-7): `end_bound:` is that of `Delegates`, and `link:` answers the `Link` of a host, or nil.

## 7f, twelfth commit. An end that is asked for, and the finished agents that hold a seat

- **A stop orders one more end** where the last one came to nothing: the node refused it, gave up (`left`), or its
  outcome was passed over. That is `Again` of `HostSeat.tla`, so the model did not change. The doubt goes with
  it, since the new end has an outcome of its own. While an end is on its way a stop orders nothing. An end that is
  `unknown` is on its way too: the node goes on ending that process.
- `HostSeats.Acts.stop/4` is the stop for a parent and a person. It says `ordered`, `on_its_way`, `over` or `lost`,
  and why the end before came to nothing.
- `HostIdle.finished/1` lists the finished agents on hosts, each with its host, since when it is idle, and its
  end that is on its way. The time is that of its last turn, so a bound that began again does not move it.
- The refusal at a parent's cap says `finished` for those. A start that waits for a seat of the host has the names
  in its reason already, and `finished/1` says which of them are finished.
- The guards of the eleventh commit: 17 of 19 failed a test. The other two were needed by nothing, and are gone: the
  time of the seat row in the key of the bound, since the order drops that row, and that no report is held, since
  none is held once one was told.
- `keep:` with a host was refused before (`{:not_on_a_host, :keep}`).
- A start whose seat row is gone loses its `host_idle` row, so no pass fails at it for ever.

What acts on idle or finished delegates here, and whether it sees one on a host:

| here | on a host |
| --- | --- |
| a finished one ends by itself (F-437) | yes, `HostIdle` |
| the parent's cap, where a finished one holds no place | it holds one until its end is told, and the refusal names it |
| the seat of a finished one (F-301) | it keeps its seat on that host until its end is told |
| the cue at an ended delegate | yes, `host_agents:<host>` |
| open runs, waits and calls hold it back | yes, `HostReports` |
| a command that it left running holds it back | yes, by the node, which answers `stale` (since the nineteenth commit) |
| `StuckBackgrounds`, for such a command that hangs | no; the parent is told after an hour (new-11) |
| `agents`, `look`, `wait` and `end` in `MCP` | with the wiring, by `finished/1` and `Acts.stop/4` |
| `Waits`, `Services` and `Ends` at an ended agent | the thirteenth commit |

## 7f, thirteenth commit. A name is here or on a host, for each part that asks

This is the first part of the wiring. No agent starts on a host yet.

- **Each start here marks the name.** `Sessions` has the option `on_hosts:`, with the functions `here` and `tell`.
  `Sessions.Table.starting/5` calls `here` in the transaction that writes the row of a start or a resume. A move calls
  it in the transaction that writes its fields. The instance gives `HostSeats.here/2`, and a node gives none. While
  a host has the name, the answer is `{:refused, {:taken, host}}`, nothing is written, and the claim in `Acts` is
  settled. This solves new-10, and new-2 of `F-891-unit-11-edges.md`.
- **The mark is told.** `tell` cues the host whose row was marked, after the commit. Without it the `Tracker` keeps the
  row as it was, and shows the agent on the host again once it ended here. It also cues all hosts as `Sessions` starts,
  since the one before may have died between a commit and its cue. These are `Delegates.OnHost.tell/2` and `started/1`.
- **A name that a move resumes is taken.** An agent at a limit whose process is gone may read `ended`, and an ended
  agent frees its name. A start on a host now refuses it while its row has a move.
- **One function says which agents ended.** `HostSeats.ended_names/3` reads the rows here and on the hosts in one
  statement, by the rule of `edges/2`. `Services`, `Ends` and `Waits` ask it. This solves new-3 of the edges' note.
  `Ends` also gets the cue `host_agents:<host>`. `Waits` asks at each of its looks, as before.
- **A start that a person gave up counts as ended.** Its process may still run on the host. The person's word is
  that the agent does not go on, so its waits are canceled and its services get their owner's end.
- **`HostSeats.Moves` cues a whole host.** It does so for each host at its start, and for the host of a pass that
  ended early. A row written then may have lost its cue. The cue has no `ids`, so a part reads all of the host.
  `Moves.look/2` must not be called at such a cue, or a pass that always breaks would begin again at once.

## 7f, fourteenth commit. What serves an agent on a host is wired

The wiring comes in three units, so that no pin has a start that can't be seen or ended: what serves an agent on a
host, what shows and ends one, and last what starts one. This is the first.

- The mail asks `HostSeats.home/2` where an agent is. So a message to one on a host goes out as an order, and the
  refusal `{:on_host, host}` is left only for an instance with no node's host in its config any more.
- `Delegates.HostReports` runs in an instance with a node's host, after the links, so its end restarts no other part
  but the detector of stuck links. It looks at each cue `host_agents:<host>`, and every 30 seconds. Both its bounds
  are those of `Delegates` (`Delegates.bounds/0`).
- `MCP.HostCaller` told an outcome as said when the mail refused it, since a refusal meant that nobody is left. It
  now keeps the call when the refusal is `{:on_host, host}`, and tries it again.
- `start_delegate` and `run_delegate` refuse the argument `host` as `{:bad_option, :host, :not_yet}`. Before, it was
  passed over, and the start began here.
- A cue of a whole host asks only for that host's ended agents (`{:host, host}`). With 3,000 ended agents here, 300 on
  one host and 3 on another, the read of all took 2.1 ms at the median, and that of a host 0.6 ms and 0.3 ms. `Ends`
  then acts on 300 or 3 names, not on 3,303.

Two old tests ended at 5,000 ms in a full run (`node_test` of `caf_sessions`, `lost_message`, and `mover_test`,
`file_says`). Both bounds are the test's own, the default of `TestHost.await/2`, `scaled(5_000)`. It was 5,000 since
the factor was 1: the load was read as 16 to 22 on 24 cores when the VM began, and rose after. No bound of the product
ran out.

## 7f, fifteenth commit. What shows and ends an agent on a host

- `end` reaches such an agent. `Delegates.HostEnds` is a module with no process: its state, the check and the order,
  for `Acts.fix/6`. So the claim, the rights and the outcome's message are those of an end here.
- An end that came to nothing leaves its claim behind: the state has `doubted`, so the next end is a new claim.
- The order is `now`, for a parent too. Whether `after_messages` would wait for a command that hangs was not measured
  (new-14). The check has seen no turn and no open message. A message stored after it may not be taken,
  as `design.md` says of an own end.
- `agents` and `look` show `HostIdle.finished/1`. `look` has the brief and the resume's word (`HostEnds.told/3`).
- The links give each fact to `HostSeats` now, and it gives it to `Sessions.Hosts`, as 7d planned. Before, an end that
  the node told left the seat taken here.
- A forced end of one here settles the messages in its hand. For one on a host the link tells what became of each, so
  the tool leaves its mail alone. It answered `refused` before, though the end had gone out.
- No tool waits for an agent's end. The waits of the framework read `ended_names/3`.
- A message that the end left behind is told by the text "not delivered: message <id> to <agent>: its session ended
  (<why>), and no process of it runs. Start <agent> again, then send the message again." To an agent it goes as mail.
  For a person it is `kept`, and `Mailbox.reply/2` of their message now answers it. Until now that read said `no_answer`,
  also for an agent here.
- A second `end` answers `{:on_its_way, host}` and orders nothing. One beside an own end goes out as `now`, and finds
  the run over at worst. The parent gets no second notice.
- `interrupt`, `resume` and `answer` of a delegate there are still refused `{:on_host, host}`.

One test makes its start through `HostSeats` and not through the tool: `node_test`, "an agent on a node is ended by the
tool of the instance". It runs a real instance and a real node.

## 7f, sixteenth commit. What brings a start to its host

- `HostSeats.Moves` runs in the instance's tree, as its last part. Its end restarts no other part, and the others find
  it at each look.
- `HostStarts` is a module with no process: what is known of a host for the tool's answer (`asked/4`), for a step that
  goes there (`now/3`), and the commit that a branch begins at (`base/4`).
- A held or quiet host delays a start. `OnHost.host/2` refused it before, as `host_held` and `host_quiet`. `Moves` has
  `closed:` now, a function of its own, asked before `host:`. So a start on a host that is off says that it is held, and
  not that its programs were not read. The steps after a turn or an end never ask it.
- An answer of the `Scheduler` that is `unknown` makes the start wait with `["open","unknown",…]`. The beat of
  `Moves` asks again.
- `MCP.HostCaller` gets the real `commit:`. It reads this host's repository alone, so a commit that is here already is
  found with the host off.
- A host whose config lost its `cap` has the cap 0 for `Moves`: its starts wait, and the ends of its agents go on.
- No tool starts an agent there yet. The next commit does, with the test from the start to the end.

## 7f, seventeenth commit. The tool that starts an agent on a host

- `start_delegate` and `run_delegate` take `host`, and `Delegates` checks it. The reply `not_yet` is gone.
- `MCP.HostWaits` has the words for why a start waits, for the start's answer and for `look`. It has no process.
- `run_delegate` waits for the report as for an agent here, since `HostReports` stores it as the answer to the brief.
  It answers at once for a start that waits for a host that is closed. At its timeout it does not ask `Delegates` for
  the open work, as that has no row of such an agent.
- A repeated start is answered with its `brief_uuid` too. Without it `run_delegate` had no clause for that answer.
- `host_start_test` runs a real instance and a real node, from the start to the end. Claude Code and ssh are
  played. The ssh runs each command here, with the host's fixed folders put under the test's own.
- Not in this commit: a person's functions for hosts' starts and removals. They are in the twenty-first commit.

## 7f, eighteenth commit. A parent is told where the commit is

- new-13, as it was accepted. `HostSeats.Commits.newest/2` reads where the newest commit of a start is: here with its
  ref, there with the last try that failed, or lost. `HostSeats.fetched?/3` compares what the last fetch was for with
  what is there now, so an earlier commit is never given as the newest.
- `Rules.commit/2` has the words, for the report, the notice and `look`. A failed try is named by its step and kind.
  What the program printed is not in it.
- `Mailbox.report/6` takes the line as `tail:`. It adds the line after it looked whether the parent has the text already.
  With the line in the text, a reply that the agent had sent as a message would reach the parent twice.
- A commit before it: `look` crashed on a start with a plain reason, `new` or `gone`. `HostEnds.told/3` gives a list alone.
- A commit after it, a test alone: on a node with scopes, a heavy command under another agent's name is refused, and
  one under its own is `proven`. It runs where the user's systemd starts a scope.

## 7f, nineteenth commit. A command keeps a finished agent on a host, and its parent is told

- The repair of new-14, with new-11. `Orders` asks `Turn.stream/1`, as `Delegates` does, so one rule holds on both
  hosts. Each has a test with the same steps: there the end is refused, here the agent is kept.
- So an agent that was logged out is kept on a node too, as here. What its parent is told is in the twentieth
  commit.
- The refusal `stale` of an end has `commands`, the open ones by id and name. It is an empty list when something else
  is the cause. A node of an older build has no such key.
- `HostSeats.Busy` keeps, in the new column `busy`, since when each command has held the end. The parent is told once
  that is `stay_bound:` (an hour by default), once for each command, and the symptom `host_busy` begins. With an
  older node all its refusals count from the first.
- The time begins again when the command is not named any more, and with new work. No timer is new: the next refusal
  brings the look. So the notice comes up to `end_bound:` after the hour.
- Nothing is ended for it. The parent's `end` ends the agent and the command.
- `HostIdle.tla` has rule 10: a finished agent is over in the end, or its parent is told. The notice may come at any
  time after a refusal, never without one.

## 7f, twentieth commit. A lost login keeps a finished agent there too, and its parent is told

The nineteenth section first said that the parent was told of the lost login at that turn. That is wrong once the report was
told, and an own end needs a told report. Measured, before this commit:

- a finished agent on the instance's side got a later message, and that turn found the login lost. Three own ends were
  refused with no command, over two hours. The parent had the report alone, no notice, and no symptom began;
- the sender of that message got the turn's own text as the reply. The parent hears of it only when it is the sender.
- the node told that turn with its `error` and with no `stopped`, which only a turn that a report waits for has.

What is so now:

- The refusal `stale` has a `cause`: `commands`, `login` or `passing`. `login` is a last turn that found the login
  lost, for an agent at rest: the fold keeps its last result while the next turn runs. `passing` is another connection,
  a message behind the end, or a turn that runs.
- A lost login counts as a command does: after `stay_bound:` the parent is told that the account's login there is
  lost, and `host_busy` begins with `login` as its `why`.
- A `passing` refusal is no part of that time. It starts none, ends none and puts none off, so cuts never add up to a
  notice. The rule before let such a refusal end the time of a command that still ran.
- A node of an older build has no `cause`. There every refusal counts, those of a cut too, and the notice says that the
  host gives no reason.
- A look that changes nothing in `busy` opens no write transaction.
- `HostIdle.tla`, rule 10: a passing refusal changes nothing. The new break `PassingCounts` lets it count, and
  `NoteIsTrue` fails. The lost login is a command that never quits there.

## 7f, twenty-first commit. A person's functions for hosts' starts and removals

- `host_start/4` does one act about a start that a symptom names: `:ask_again`, `{:choose, …}`, `:seen`, `:word` or
  `:give_up`. `host_removal/2`, `remove_host/4`, `take_back_host/3`, `removed_hosts/1` and `close_removed_host/3` are for a
  host that does not come back. A panel has none of them yet.
- `HostActs` finds the parts. `HostSeats.Acts` and `Removals` decide, as before. Each act runs in the caller, on a
  connection of its own.
- Each act is a row of `Acts` on `host:<host>`, claimed before it and settled by its answer. Every ask has a row of its
  own, so a caller that died in the middle blocks no later one. The store refuses what may not be done twice.
- After an act the starts of that host are looked at once, without a wait for the next pass. `HostSeats.word/2` sends no
  cue, so `HostActs` does.
- The path of the store is the config's, so a removed host's list is read and closed, and its starts are given up, also
  once no host of the config has a node. A choice needs the host's place, which `HostSeats.Moves.place/3` answers.
- An agent on a host is ended by the tool `end`, so there is no second way here.
- The tests are in `host_start_test`, with a real instance and a real node. One follows a lost login from the node to the
  notice of the parent and the symptom. In one the branch moves after its end was fetched.

## 7f, twenty-second commit. A person finds each word on their message

- new-12, as it was accepted. `Mailbox.reply/2` answers the notice that stands for a reply, by what the message is now:

| the message | the notice |
|---|---|
| `ended` | not delivered, or not sent since its host was removed |
| `undelivered` | not read, or given up on at the deliver bound |
| `unknown` | not known whether it was read |
| `delivered` | read, and no reply came |

- The reply itself comes first. A message that was read after all has no notice until its reply comes.
- `held`, `away` and `read after all` stand for no answer, since a reply may still come.
- The deliver bound told a sender of all its messages in one notice, with no key. The operator now gets one for each.
  `Delivery.tla`'s `TellExpired` has one for each message already. An agent still gets one for all, as each costs a turn.
- A message that is `unknown` on this host has no notice at all, before and after this commit. Its status says it.

## What was checked

`bin/check-model LinkReturn`: 5 of 5. `LinkReturn_Twice` has 138,896 states and takes 2 seconds. Of its breaks,
`SentLater`, `Gap`, `Reused` and `ReplacedClears` each fail.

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

For 7e, `bin/check-model HostGit` again: 19 of 19. `HostGit_Again` has 26,528 distinct states now, depth 35.
Then it got a third use of the tree (`MaxRuns = 3`). With two, no start is stopped before its order and taken
up once more, so a late removal of use 2 never meets use 3. It passes: 141,417 states, depth 41, 7 seconds. So
it stays among the fast ones, with that value. The breaks still have two.
The other two have as many as before, since they have one run. The new breaks:

- `MarkFirst`, the mark before the row: `AllDone` fails. The host is at use 2 and the instance at 1, so each
  removal is refused and the tree stays.
- `StartUnmarked`, the order before the answer: `TreeStays` fails. A late removal took the tree.

Then the refused order and the person's word: 23 of 23. `HostGit_Again` has 168,932 states now, depth 45, 12
seconds. `HostGit_Word` is new: one start, two uses, 5,109 states, 2 seconds. The new breaks:

- `EndForgotten`, the end cleared with the order: `AllDone` fails.
- `OutcomeAwaited`, a start that stays ordered: `AllDone` fails.
- `EarlyFetch`, a fetch from before the word gives the end: `EndIsEnd` fails.

`slow/HostGit_Apart` was not run again. It has one run, so no new step is ever taken there.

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

7f, thirteenth commit: I took out each of its 15 guards in turn, and each time a test failed. They are the mark at a
start and at a move, the settled claim, the three calls of `tell`, the name that a move holds, the four parts of
`ended_names/3`, the two cues of `Moves`, the instance's `on_hosts:`, and the cue of `Ends`. One of them, an agent
here that has not ended wins, first had no test: it is reached by a main session that is declared and has no start.

Of the fourteenth commit, each guard was taken out, and a test failed: where a name lives, for the mail; the cues
that wake the reports; the bounds of an agent here; no link for a host with none; an outcome that stays with a caller
on a host; the tool's `host` argument; a cue of a whole host in `ended_names`, and in the ends.

Of the fifteenth, each of these was taken out, and a test failed:

| Guard | The test that fails |
|---|---|
| no end in a turn, with a message on its way, or without a report; no link | `host_reports_test`, an end by the parent |
| none with a held report, but by `force` | an end waits for a report that is held |
| a new claim after an end that came to nothing; a lost store; one that is over | a finished one ends, and again |
| a second end orders nothing; the order is `now` | an end beside an own one |
| a start that was given up | the doctest of `HostEnds.check/2` |
| the resume's word only after a resume | what it was told first |
| the tool lets `end` through, and takes the host's functions; `finished=` and `host=` for one there | `mcp_host_reads_test` |
| the tool is wired; a forced end leaves this host's mail alone | `node_test`, ended by the tool |
| the link gives a fact, a lost store and a fact passed over to the seats | `node_test`, a link moves the seat |
| a person reads the notice, and not of a message that was read after all | `mailbox_hosts_test`, a person reads |

A test of `delegates_test` failed once in a run of five apps, "a call of Sessions answered store_busy is made again,
and the start runs". It read `finished` where it expects `running`: the stand-in had answered 83 ms after the row was
stored, before the test read it. The stand-in now holds its answer in that test.

Of the sixteenth, each of these was taken out, and a test failed:

| Guard | The test that fails |
|---|---|
| `closed:` is asked before `host:` | `moves_test`, nothing goes to a host for a start that could not be ordered |
| a `Scheduler` that does not answer makes the start wait | the same |
| the cue of the `Scheduler` begins a pass | `moves_test`, a start goes on once its host is released |
| only a hold and quiet hours are passed on as they are | `host_starts_test`, a host is closed by what the Scheduler answers |
| only the logins of that host count | `host_starts_test`, a start is answered from the config |
| the cap is 0 with none in the config; a commit only from a link that is `up` | `host_starts_test`, a host that is not heard |
| the trunk is fetched before the branch begins | `host_starts_test`, a branch begins at the remote's trunk |
| `Delegates` has the hosts' functions; `MCP.HostCaller` has the real `commit:` | `node_test`, a start on a held host |
| the surface hands `Moves` the `Scheduler`'s cues | `surface_test`, hands each part every cue it needs |
| the answer has `waits:` | `delegates_test`, a start on a host that is closed now |

At first no test failed without the check for `up`. A link that disagrees with its node after the hello knows the
node's commit too, and carries nothing. The test has that state now.

Of the seventeenth, each of these was taken out, and a test failed:

| Guard | The test that fails |
|---|---|
| `host` goes on to `Delegates`; one that is no text is refused | `mcp_delegates_test`, a host goes to Delegates |
| the answer has `waits`, in words; `run_delegate` answers a waiting start at once; `look` has the reason | `host_start_test`, on a held host |
| no read of open work here for an agent there | `host_start_test`, a call that wants the report |
| a repeated start has its `brief_uuid` | `delegates_test`, a start on another host waits there |

Of the eighteenth, and the commits beside it, each of these was taken out, and a test failed:

| Guard | The test that fails |
|---|---|
| only a list is `waits` | `host_reports_test`, a start whose host was not looked at yet |
| a fetch for older work does not count; a commit that is lost; a start that never ran has none | `host_reports_test`, the report and `look` say where |
| the step that failed is named | the same |
| the line in the report; the one in the notice | `host_reports_test`, a report told after the fetch; the notice of an end |
| the text is compared without the line | `mailbox_copy_test`, a line that the framework adds |
| a node with scopes reads whose a wrapper is | `host_start_test`, on a node with scopes |

Of the nineteenth, each of these was taken out, and a test failed. With nothing taken out both files passed.

| Guard | The test that fails |
|---|---|
| a node wants no open command; the refusal names it | `node_test`, stale while a command of the agent runs |
| this host wants no open command | `delegates_test`, a finished delegate is kept |
| the bound; the parent was told, so the symptom begins | `host_reports_test`, rule 10, told once it held for the bound |
| a command that is not named any more | the same, not named any more |
| new work, at the look and at the next order; the notice's key | the same, new work begins the time again |
| a node that names no command | the same, all its refusals count |
| an agent that is over has no symptom | the same, the symptom passes |
| the column in an older store | `host_seats_test`, a store of an older build |
| a config's bound | `caf_surface`'s `node_test`, an instance tells a parent the report |

After the twenty-second commit I took out eight guards, and each time a test failed: the notice for a removed host, an ended
agent, a refusal of the host, the deliver bound, an unknown outcome and no reply, that only what the message is now counts,
and one notice for each message of the operator.

After the twenty-first commit I took out seven guards, and each time a test failed: the look after an act, the cue after
a word, the give-up on a removed host, the numbers of a removal, no node in the config, the outcome of an act, and a row
for each ask.

`bin/check-model HostIdle` after the twentieth commit: 19 of 19. New: `Break_HostIdle_PassingCounts`. I took out each of
its nine guards, and each time a test failed: the login as a cause, only for an agent at rest, the word `passing`, that
it counts for nothing, that it ends nothing, the count of the login, its words, the older node, and the look that takes no
write lock. The test that runs the lost login from a node to the instance in one piece is in the
twenty-first commit.

`bin/check-model HostIdle`: 18 of 18. The largest has 33,407 states and takes 3 seconds. New: `HostIdle_Hangs` (a
command that never ends) and `HostIdle_Unsaid` (a node that names none). The breaks: `NoteEarly` fails
`NoteHasCause`, `NoteNever` fails `LeftIsSaid`, and `HeldStays` fails `HeldIsCurrent`.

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

### new-4. Only an end `now` makes a start doomed

What happened: `HostSeat.tla`, rule 5, says that a start is refused when an end of the same agent is stored
behind it. Taken by the letter, this also refuses a start with an end `after_messages` behind it. Why: the
model has one kind of end. That second kind waits for the agent's messages, and the start's first message is
one of them. A node that was away for a while gets both at once, and the work is still wanted. What I did: only
an end `now` refuses the start. What the design should change: the rule's text says "an end `now`". Accepted,
and the text is changed.

### new-5. The project's `setup:` does not run in a worktree on a host

What happened: a worktree made here runs the project's `setup:` commands before its agent starts, for example
to fetch packages. `HostGit.make/3` runs none, and the order names none. Why: the step was not in the plan.
What I did: nothing. An agent on a host begins in a bare worktree. What the design should change: decide before
7f whether the order carries those commands, or whether the node's config names its own. Decided: the config,
in 7g.

### new-6. The worktree of a start that was refused can't be removed

What happened: a start can be refused after its worktree was made, for example when its account is not
prepared. No process ran, so no `head` is told. `HostGit.remove/3` refuses a start whose end was not told, and a
start that was given up is refused `live` once its worktree is made. So that worktree stays for ever, and holds
the branch. Why: the mark `made` says that an agent may have worked there, and only the outcome says that none
did. What I did: nothing on the instance's side. A refusal after a process ran does get a head. What the design
should change: for a refusal without `ran`, 7e takes the start's base as its end. The removal compares that
commit with the branch, so a wrong guess removes nothing. Accepted for the first start in a worktree alone.

### new-7. A name that ended on a host and starts here again

What happened: the mail asks `HostSeats.home/2` where an agent is, by its name alone. An agent that ended for
good on a host is still answered with that host, so that its node can say what became of a message. When the
same name is then started on this host, its mail would still go to the old one. Why: the record knows nothing
of the agents here. What I did: nothing, since nothing starts an agent on a host yet. What the design should
change: in 7f, a start here of a name that has a row says so in the transaction that writes its own, and
`home/2` then answers `:here`.

### new-8. A clock that is set makes a living setup read as gone

What happens: a setup's process group is known by its leader's pid and start time, as `ps` prints it. Linux's `ps`
adds the start to a boot time that a clock step moves. So after a step the time differs, and the group reads as
replaced, which counts as gone. A start could then be refused, or an agent begin, beside a setup that still runs. Why:
the row stores the printed time. What I did: nothing; it was found by reading, and not seen. What the design should
change: store the start in ticks since the boot on Linux, with the boot's id beside it, which the row has already.

### new-9. A removed host with `pool: true` is still read for the job pool

What happens: `Hosts.Beat` goes by the config, so it goes on reading a host that a person removed. Why: it serves the
job pool, and the removal is about the agents and the link. What I did: left it. What the design should change: the
page for removals tells the person to take the host out of the config too. That is for the panel's unit.

### new-10. A move may resume an agent here whose name a host has

What happens: `Sessions.begin_move/4` takes an agent at a usage limit whose process is gone, also when its row says
`ended`. `Mover` then resumes it by `Sessions.resume/6`, and neither looks at the hosts' seats. Why: an ended agent
frees its name, so a host may have it by then. Two agents of one name would run. What I did: guarded the three
resumes of `Delegates`, and left the move, which is another part. What the design should change: a move is refused
`{:taken, host}` while a host has the name, by the same function (`HostSeats.here/2`), before it stores anything.
Done in the thirteenth commit of 7f.

### new-11. A command that hangs keeps a finished agent on a host for ever

This was not so when it was written, and no test had shown it. It said that a node reads an agent with a command
running as not at rest, so its own end is `stale`. What is so: `Fold` sets `idle` at the turn's result, also while a
command runs. The node looked at `idle` alone. Measured on a node with the stand-in: a finished agent got a later
message, and that turn left a command running. The own end was `done`, and it took the command with it (new-14).

It is so since the repair of new-14, and is built with it. What a node still lacks: `StuckBackgrounds`, which ends
such a command on this host. It reads `/proc`, so it could serve nodes on Linux, never those on macOS. It
needs `Acts` and `Watch`, which a node does not start. What the design should change: say whether nodes on Linux get it.

### new-12. A person does not find each word on their message

`Mailbox.reply/2` is how an app reads the answer to a person's message. A notice on a message that is `unknown`,
`undelivered` or not sent has a key of its own (`key:host-out:`, `key:host-unknown:` and others), or none at the deliver
bound. So `reply/2` says `no_answer`, and the person sees the status alone. This unit repaired it for `ended`. The
design should say which of the others stand in the place of an answer. Built in the twenty-second commit, and the design
says it.

### new-13. A parent is not told where the commit of its agent on a host is

What happened: the end-to-end test looked for the agent's branch in the project's checkout here, and there is none.
The commit is at `refs/caf/hosts/<host>/<start>/<branch>`. Why: a name under `refs/heads` could meet a branch of
this host, so 7 gave each fetched commit a ref of its own. No answer, report or `look` names it. What I did: the test
reads that ref. It was accepted, and the eighteenth commit builds it. What the design should change: `look` and the notice of the report name the
ref, or the commit's id, once it was fetched.

### new-14. A node ended a finished agent whose command still ran, and this host keeps one

What happened: the same steps on both hosts, with a command that a later message's turn left running. On this host
the delegate never became quiet, was `running` after its bound, and ended by itself once the command was over. On a
node its own end was `done` at once. Why: `Delegates` asks `Turn.stream/1`, which wants no open command. The node asked
for `idle` alone. An agent that reports, and then waits on a long run of its own, would have lost that run on a host.
What I did: measured both, and the repair was accepted (the nineteenth commit). What the design should change: nothing more.

Not measured: an end `after_messages` on a node while such a command runs. Nothing here orders one for an agent on a
host, as `HostEnds` sends `now`.
