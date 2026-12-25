# F-891 unit 4: `Sessions` behind the link

The shape, before any code. Nothing here is built or checked yet. `F-891.md` (B.3, C) has the rules, and
`Link.tla` the protocol. Line counts are guesses.

## Orders

The instance makes every id: the message's uuid, as today, and the start's first uuid. No path, program,
environment or login is in an order. The node takes those from its own config.

| Kind | Body | Done when | Refused: it surely did not happen | Unknown |
|---|---|---|---|---|
| `start` | the commit, account, project, branch, model, effort, parent, meta, `first: {uuid, text}`, and `resume`, a session's id, or none | the agent's row runs and its first line was replayed | what `Sessions.start` or `resume` refuses; `no_conversation` (new-17) | its deadline passed, or power was lost after it began |
| `message` | uuid, text | its uuid was replayed, or is in the transcript | no process, or its line was never claimed | it was claimed, the process is gone, and neither the log nor the transcript has it; or power was lost |
| `end` | `how`: `after_messages` or `now` | the process is gone and its socket is dead | the agent has no row | the stop's deadline passed with the process alive |

- The kind of the fact that settles an order is one of `done`, `refused` and `unknown`. The reason is in
  its body.
- The first message has no order of its own. It shares the outcome of its start.
- A row of over 1 MiB is refused by `Link.write` before it is stored (`Wire.fits/2`). The sender gets that
  answer.

## Facts

| Kind | `about` | Body | Read from |
|---|---|---|---|
| `done`, `refused`, `unknown` | the order | the reason | the act's row, with `agents` and `stream_delegates` |
| `agent` | no | status, reason, session id, account, model, times | `agents` |
| `turn` | no | the turn's number, its report, error, cost, and the log's offset | the stream's fold |
| `gone` | no | the reason, and the uuids that were never claimed | `agents` and the fold, once the log is read to its end |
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

- *The same boot.* The evidence decides. For a start that is an agent's row that names the order, in a new
  column, since an earlier run may have left a row of the same name. A call may still be on its way to
  `Sessions`, so "no row" counts only after the call's deadline. Then the start was surely not made, and
  is `refused`.
- *Another boot.* Only evidence that is there counts. Else it is `unknown`.

**On the instance.**

| Part | Job |
|---|---|
| One supervisor for each host, `:one_for_all` | `Link`, `Link.Heard`, `Link.Carrier`. Two hosts share nothing |
| `Sessions.Hosts` (functions) | The table `host_agents`, for `apply:` and `lost:`, like `Logins.Hosts` |
| `CodingAgentFramework` | One `apply:` that gives each fact to its owner by kind. An unknown kind is refused, and the link is stuck in sight |

- `host_agents` has the key `{host, name}`, the fence, and the fact's number. A fact of an older fence
  changes no row. The integer ids of `node.db` never cross.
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

A constant `Linked` in each spec. With `FALSE` nothing changes, so each configuration of today must keep
its number of states. With `TRUE` the calls come as orders. `Link.tla` proves that each order and fact
comes once and in turn, so here they only come late, and a cut is a delay with no end known. A restart of
the node and a loss of power are steps.

| Spec | Break | What it does | What must fail |
|---|---|---|---|
| `Start` | `BeginsAgain` | A begun start is called again after a restart, its row unread | A start's order makes at most one process |
| | `OldRowSettles` | An earlier run's row of the same name settles the start | `done` only for its own process |
| | `CallIsStart` | The start is `done` once the call was made | `done` only for a process that ran |
| | `DarkRedone` | After a power loss, a begun start is made again | A start's order makes at most one process |
| | `SilenceEnds` | The instance takes a cut as the end | Shown as ended only after the node said so |
| | `ToldApart` | The mark "told" is stored before its fact | The instance learns each end |
| `Stream` | `HandsAgain` | A handed message is handed again after a restart | A line is written once |
| | `ClaimedIsBack` | A claimed line with no evidence is `refused` | `refused` only if it did not go in |
| | `EndWaits` | An end `now` waits behind a message for a turn that never ends | The end is carried out |
| | `PassedSilent` | A message that an end passed gets no outcome | Each sender learns an outcome |
| | `GoneFirst` | `gone` is told before the log is read to its end | The last report comes before `gone` |
| | `SettlesTwice` | A late replay settles an `unknown` order again | One outcome for each order |
| `LentLogin` | `KeepsHash` | A `waiting` fact clears nothing; a new step sets the host up again | The agent works again |
| | `OldAnswer` | A send from before the fact stores its hash | The agent works again |
| | `ClearsAlways` | The hash is cleared for as long as the account waits | The same copy goes at most once more for each fact |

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
