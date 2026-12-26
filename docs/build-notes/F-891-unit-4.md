# F-891 unit 4: `Sessions` behind the link

The shape and its model (unit 4a). The code comes in the units after it. `F-891.md` (B.3, C) has the
rules, and `Link.tla` the protocol. Line counts are guesses.

## Orders

The instance makes every id: the message's uuid, as today, and the start's first uuid. No path, program,
environment or login is in an order. The node takes those from its own config.

| Kind | Body | Done when | Refused: it surely did not happen | Unknown |
|---|---|---|---|---|
| `start` | the commit, account, project, branch, model, effort, parent, meta, `first: {uuid, text}`, `resume`, a session's id, or none, `permission_mode`, `viewer`, the terminal's columns and rows, and `variables` | the agent's row runs and its first line was replayed | what `Sessions.start` or `resume` refuses; `no_conversation` (new-17) | its deadline passed, or power was lost after it began |
| `message` | uuid, text | its uuid was replayed, or is in the transcript | no process, or its line was never claimed | it was claimed, the process is gone, and neither the log nor the transcript has it; or power was lost |
| `end` | `how`: `after_messages` or `now` | the process is gone and its socket is dead | the agent has no row | the stop's deadline passed with the process alive |

- The permission mode, the viewer's size and the launch variables are what the instance decided for that
  agent. The node keeps no copy of the instance's config. `Sessions.Orders` has the short list of the
  variables' names, and refuses any other. Today it is the test databases' prefix alone. So no secret and
  no path gets into an order that way.
- The kind of the fact that settles an order is one of `done`, `refused` and `unknown`. The reason is in
  its body.
- The first message has no order of its own. It shares the outcome of its start.
- **When a line was "never claimed".** Claiming is the feeder's step that takes the spool file away. A
  line counts as never claimed only once no feeder can claim it: its process is gone, or the node took
  the file back. It takes a file back by renaming it. A rename that finds no file means that the line was
  claimed, and it is judged as claimed. After a loss of power a file in the spool proves nothing.
- **An end `now`** refuses each message that is not begun, and takes back each line that is not claimed.
  Then it ends the process, whatever that does. Unit 7's give-up and a person's forced end use it.
- **An end behind a start that hangs** waits for the start's outcome, so at most until the start's
  deadline. `now` does not cut a start short: the start keeps its own outcome.
- **A start that is refused after its process ran** says so in its reason. The pid record is newer than the
  row then. The refusal is right for the message, but somebody may look for what the process did.
- **A start whose row ended and never ran** is `unknown`, and not `done`. The row's reason tells the two
  apart.
- A row of over 1 MiB is refused by `Link.write` before it is stored (`Wire.fits/2`). The sender gets that
  answer.

## Facts

| Kind | `about` | Body | Read from |
|---|---|---|---|
| `done`, `refused`, `unknown` | the order | the reason | the act's row, with `agents` and `stream_delegates` |
| `agent` | no | status, reason, session id, account, model, times | `agents` |
| `turn` | no | the turn's number and id, its messages, report and error, and the log's offset. No cost (F-891-unit-4e5, new-1) | the stream's fold |
| `gone` | no | the reason, and the uuids whose turn had no result. A message that never went in is in its order's outcome | `agents` and the fold, once the log is read to its end |
| `accounts` | no | the names of the node's accounts | the node's config |
| `login` | no | as today | `logins` |

- **One outcome for each order.** What is learned after an `unknown` comes as an `agent` or a `turn`
  fact, with no `about`. So an agent's state is read from its own row, never from an order's outcome.
- **One order of writing.** For one agent, one transaction writes the outcomes, then `agent`, `turn` and
  `gone`. A `gone` never comes before the report of its last turn.
- **A long report.** A `turn` whose report does not fit a row has the first part, `cut: true` and the
  whole size. Without this rule the node could store no fact after it.

## Who owns what

**On the node.** One new process, `Sessions.Node`, and two pure modules.

| Part | Job |
|---|---|
| `Link.Node` | As now. Its `take` stores the order and answers. Its `took` event is only a cue |
| `Sessions.Node` | Reads the orders from the rows, at its start and at each cue. Runs each act in a task with a deadline, one at a time for each agent, side by side for two agents. Writes the facts that are due |
| `Sessions.Orders` (pure) | From the rows, the next step of an agent: begin, wait, settle |
| `Sessions.Facts` (pure) | From the rows and what was told, the facts that are due, as `Logins.Facts` does |
| `Sessions`, `Stream` | As now, on `node.db`. They alone read files and `/proc` |

Two tables in `node.db`: `node_acts` (the order's number, its state `begun` or `handed`, the boot's id, the
deadline) and `agents_told`. A mark in either is one commit with its fact (`Link.Node.write/2`).

After a restart of `Sessions.Node`, for an order that is `begun`:

- *A start.* The agent's row names its order, in a new column, since an earlier run may have left a row
  of the same name. The column is a key: `Sessions` refuses a start whose order its row names. So while no
  row names the order, the node calls again, after a loss of power too. Rows are synced, so such a start
  was surely not made.
- *A message or an end, the same boot.* The evidence decides.
- *Another boot.* Only evidence that is there counts. Else it is `unknown`. A refused row is no evidence:
  the record that a process ran may be what was lost.

**A place for unit 7.** A start that an end behind it has made useless need not run (`NoDoomedStart` in
`Link.tla`). The transaction that marks a start begun in `node_acts` is the place to look for a later
end. Unit 4 does not look.

**The node's store only grows.** From release to release its tables, columns and kinds of facts are only
added to, never renamed, removed or given another meaning. Unit 6a goes back to the release before, and
that one must still read the store.

**On the instance.**

| Part | Job |
|---|---|
| One supervisor for each host, `:one_for_all` | `Link`, `Link.Heard`, `Link.Carrier`. Two hosts share nothing |
| `Sessions.Hosts` (functions) | The table `host_agents`, for `apply:` and `lost:`, like `Logins.Hosts` |
| `CodingAgentFramework` | One `apply:` that gives each fact to its owner by kind. An unknown kind is refused, and the link is stuck in sight |

- `host_agents` has the key `{host, name}` and the fence. It has no number of a fact: the row and the
  link's cursor are one commit (unit 4f3). A fact of an older fence changes no row. The integer ids
  of `node.db` never cross.
- It is a table of its own, and not rows of `agents`. The home move reads each pid in `agents` without
  its host (`home_move/drain.ex:189`), so it would take a pid of another host for one of its own.
- `link_orders` keeps its rows. The key there is the host, the era and the number.

Nothing writes a start, a message or an end yet: `Delegates` and `Mailbox` do from unit 7 on. So no agent
starts on a node before its hooks are there (unit 5). The tests write the orders.

**Unit 5 reads the agent's row from `agents` in `node.db`.** `Sessions` writes it before the process
starts. It needs no table of its own.

## Logins

- `accounts` goes when the names differ from what was told, and first of all facts in a new store. The
  instance removes that host's `host_logins` rows with other names. At its start it removes the rows of
  hosts that are not in the config. `lent_logins` stays, for its number must never go back.
- The node asks each account's check once, at the first connection after its start.
- A `waiting` fact clears the hash in `lent_logins`, in the link's transaction, and moves a count there.
  A send stores its hash only if the count is as it was when the send began. Else the answer of a send
  from before a host was set up again would hide that the copy is gone.

## The model

Two new specs, `StartLink` and `StreamLink`. Each extends the spec of today (`Start`, `Stream`) and changes
nothing in it: its steps are the old ones, as far as the orders allow them, and the node's own. The first
plan was a constant `Linked` in each old spec. This is better, since the old files stay as they are and
their states cannot change. `Link.tla` proves that each order and fact comes once and in turn, so here
they only come late, and a cut is a delay with no end known. A restart of the node and a loss of power are
steps. `LentLogin.tla` is changed in place.

The constant that names a removed rule is `LinkBreak` in the two new specs. The old `Break` stays "none".

| Spec | Break | What it does | What must fail |
|---|---|---|---|
| `StartLink` | `BeginsAgain` | A begun start is called again after a restart, its row unread | A start's order makes at most one process |
| | `OldRowSettles` | An earlier run's row of the same name settles the start | `done` only for its own process |
| | `CallIsStart` | The start is `done` once the call was made | `done` only for a process that ran |
| | `StoppedIsDone` | A row that ended settles its start as `done`, though it never ran | `done` only for a process that ran |
| | `DarkRedone` | After a power loss, a begun start is made again | A start's order makes at most one process |
| | `RanUnsaid` | A refusal does not say that a process ran | `refused` says so when one ran |
| | `StartHolds` | A start whose row is unknown keeps its turn | Each order gets an outcome |
| | `SettlesTwice` | A row that runs late settles an `unknown` start again | One outcome for each order |
| | `SilenceEnds` | The instance takes a cut as the end | Shown as ended only after the node said so |
| | `ToldApart` | The mark "told" is stored before its fact | The instance learns the last state |
| `StreamLink` | `HandsAgain` | A handed message is handed again after a restart | A line is written once |
| | `ClaimedIsBack` | A claimed line with no evidence is `refused` | `refused` only if it did not go in |
| | `DarkIsBack` | After a power loss, a file in the spool settles its line as `refused` | `refused` only if it did not go in |
| | `NoTakeBack` | An end refuses an unclaimed line and leaves its file | `refused` only if it never goes in |
| | `WritesAnyway` | A claim that had the file open writes its line although the file was taken back | `refused` only if it never goes in |
| | `EndWaits` | An end `now` waits behind a message for a turn that never ends | The end is carried out |
| | `PassedSilent` | A message that an end passed gets no outcome | Each sender learns an outcome |
| | `GoneFirst` | `gone` is told before the log is read to its end | The last report comes before `gone` |
| `LentLogin` | `KeepsHash` | A `waiting` fact clears nothing; a new step sets the host up again | The agent works again |
| | `OldAnswer` | A send from before the fact stores its hash | The agent works again |
| | `ClearsAlways` | The hash is cleared for as long as the account waits | The same copy goes at most once more for each fact |

### Results

Each break above fails on the property that its row names. Every configuration without a break passes.
One worker, on a host with a load of 145 to 175 on 12 cores, unless the row says otherwise.

| Configuration | What it has | Distinct states | Depth | Seconds |
|---|---|---|---|---|
| `StreamLink_After` | A message, an end that waits, a restart | 1,176 | 26 | 14 |
| `StreamLink_Now` | Two messages, an end that passes them, an agent that may hang, a restart | 5,215 | 38 | 38 |
| `StreamLink_OffAfter` | As `After`, with a loss of power | 2,707 | 26 | 19 |
| `StreamLink_Off` | A message, an end that passes it, a loss of power | 4,409 | 25 | 25 |
| `StartLink_Restarts` | A start, an end, the next start, a restart | 6,090 | 30 | 12 |
| `StartLink_Off` | The same with a loss of power | 13,739 | 31 | 32 |
| `StartLink_Told` | A start and an end that the instance learns, a restart | 8,372 | 23 | 27 |
| `slow/StartLink_Large` | All of it: three orders, told, a restart and a loss of power | 1,100,510 | 37 | 127 on another host, 4 workers |

**The claim in two steps, added later.** The command that claims a line first opens its file and then
removes it. The model had both as one step, so it could not show a rename between the two. `StreamLink`
now has `Opens`, `Removes` and `RemoveFails` in place of `Stream`'s `Claim`. `Stream.tla` is not changed.
The table above has the counts of the one step. These are the counts of both, at a load of 64 to 80 on
12 cores, one worker:

| Configuration | Distinct states, one step | Two steps | Depth now | Seconds now |
|---|---|---|---|---|
| `StreamLink_After` | 1,176 | 1,366 | 27 | 7 |
| `StreamLink_Now` | 5,215 | 6,352 | 40 | 17 |
| `StreamLink_OffAfter` | 2,707 | 3,331 | 27 | 8 |
| `StreamLink_Off` | 4,409 | 6,416 | 27 | 11 |

`bin/check-model StreamLink` ran 12 configurations: these four pass, and the eight breaks fail as they
must. The new one, `WritesAnyway`, fails on `RefusedIsTrue`. So the model does reach a file taken back
while a command has it open.

The old specs, before and after:

`Start.tla`, `Stream.tla` and their configurations are not changed: the linked layer is in modules that
extend them. So the counts after are the counts before. They were measured once, on this branch, at a
load of 71 to 170 on 12 cores. The slow configurations of both specs were not run again.

| Configuration | Distinct states, before and after | Depth | Seconds |
|---|---|---|---|
| `Stream_Messages` | 9,152 | 41 | 32 |
| `Stream_Requests` | 6,334 | 38 | 22 |
| `Stream_Resume` | 9,459 | 36 | 30 |
| `Stream_Resumes` | 14,171 | 39 | 51 |
| `Start_Bare` | 19,367 | 24 | 57 |
| `Start_Busy` | 4,423 | 21 | 14 |
| `Start_FailedEnds` | 3,547 | 21 | 22 |
| `Start_Restarts` | 43,671 | 22 | 132 |
| `Start_SharedTree` | 172,951 | 32 | 559 |
| `Start_SharedTreeEnds` | 172,951 | 32 | 678 |
| `Start_Sweep` | 283,302 | 39 | 996 |
| `Start_Worktrees` | 85,797 | 29 | 222 |
| `Start_Yields` | 44,399 | 23 | 121 |

A property can pass because its case never comes. So each outcome was also looked for alone, as an
invariant that says it never happens. That was 31 checks in five scenarios: `StreamLink_After`, `_Now`
and `_Off`, `StartLink_Restarts` and `_Off`. Each case was reached. Among them are a line taken back,
an end `now` after a turn took the message, a third order that runs, and a start that a loss of power
leaves `unknown`. `StreamLink_OffAfter` and `StartLink_Told` had no such check. These checks were made
by hand and are not in the repository.

`LentLogin` changed in place. Its `Refused` now writes a fact, and a program's write and its answer are
two steps, so the states grow with no host set up again too:

| Configuration | Distinct states before | After |
|---|---|---|
| `LentLogin_Cuts` | 5,986 | 29,941 |
| `LentLogin_Loss` | 1,966 | 10,732 |
| `LentLogin_Wipe` (new) | none | 3,783 |

Its seven older breaks still fail. `OldReplaces` now fails on `NeverOlder`, where it failed on
`KnownIsThere` before.

**The check of the finished unit.** These three modules are all that the unit adds or changes. Each was
checked by its name, breaks included, on commit b1d8db7fe:

| Command | Configurations run | Passed | Failed |
|---|---|---|---|
| `bin/check-model StartLink` | 13 | 13 | 0 |
| `bin/check-model StreamLink` | 11 | 11 | 0 |
| `bin/check-model LentLogin` | 13 | 13 | 0 |

`bin/check-model all` did not finish. It was cut at its deadline of about an hour, on a busy host. Of 1,642
fast configurations, 1,279 passed, every break among them, and none failed. The other 363 were not judged:
one was cut and 362 never started.

## The units

| # | Unit | Lines | Needs |
|---|---|---|---|
| 4a | The three specs, their configurations and breaks | 450 | nothing |
| 4b | The end of a program with input still queued (new-18): `Shell.ended/2` answers `{:exited, status}` or `{:exited, :input_left}` for a port's message, and `Link.Dial` uses it | 100 | nothing |
| 4c | The logins: `accounts`, the check at the connection, the rows that go, `waiting` and the hash | 400 | 4a |
| 4d | The node's tree starts `Registry`, `Transcripts`, `Stream`, `Sessions` and what they use, on `node.db` | 300 | nothing |
| 4e | `Sessions.Node`, `Orders` and `Facts` | 480 | 4a, 4d |
| 4f | The instance: a group for each host, `host_agents`, `apply:` and `lost:` | 400 | 4a, 4c |

If 4e passes 500 lines, `Facts` becomes a unit of its own. The tests use a stand-in for Claude Code and two
homes in one test VM.

## Findings

### new-1. `Link.tla` hands a message at any time, and `Stream` only after a turn

What happens: rule 10 lets an end pass each message that was *handed*. `Stream.write` refuses a message
while a turn runs. So a message to a busy agent is not handed yet, and it would hold up the end behind it.
Why: `Link.tla` has no turns. What I propose: an end says `after_messages` or `now`. The first waits its
turn, as a delegate's stop does today. The second passes each message that is not handed. Those are settled
as `refused`, since they never went in.

### new-2. `Stream.tla` and `Link.tla` disagree on a message with no replay at an exit

What happens: `Stream.tla` settles it by the transcript, and calls it undelivered when that does not have
it. There a line is read and is in the transcript in one step. `Link.tla` allows a process that reads the
line and dies before it wrote anything, so it says `unknown` (`F-891.md`, new-15). What I propose: the node
follows `Link.tla`. A line that was never claimed is `refused`; a claimed one with no evidence is `unknown`.
`Stream`'s fold drops a line once it is claimed (`Fold.phase/3`), so at the exit it can keep which of the
two it was. The workstation's own delegates stay as they are.

### new-3. The home move reads every pid as one of its own host

What happens: the move reads `name, pid, proc_start` from `agents` and looks for these processes on this
host (`home_move/drain.ex:189`). It reads each `cwd` in the same way. The table has a `host` column, and
neither query names it. Why: until now every agent ran on the host of its store. A row of an agent on
another host would make the move wait for, or act on, a process that is not that agent. What I did: agents
of other hosts are in `host_agents`, so this unit adds no such row. What the design should change: the
move's queries should name the host. This is a gap in the move itself.

### new-4. After a loss of power the event log may be shorter than the stored offset

What can happen: `Stream` stores its offset in SQLite, which is synced, and Claude Code writes the log,
which is not. After a loss of power the log may end before the offset. A resume appends to that log, and
`Stream` reads it from the offset on (`stream.ex:558`), so the first events of the resumed process are
never read. It may also begin in the middle of a line. I have not seen it; it follows from the code. What I
propose: at a resume, `Stream` compares the log's size with the offset, and starts from the smaller one.
Nothing is built. `StreamLink` leaves it out, for it has no resume.
