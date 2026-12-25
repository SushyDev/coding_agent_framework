# F-891 unit 4e6: the process that carries out a node's orders

The sixth part of unit 4e. The models are `StartLink.tla` and `StreamLink.tla` (unit 4a). `Sessions.Orders`
(4e4) says the next step and `Sessions.Facts` (4e5) what is due. The tree of a node does not start this
process yet: see new-1.

## What was built

- **`Sessions.Node`** reads the rows, stores each step and makes the act. It reads at its start, at each cue
  of `Sessions` and `Stream`, when an order came, and every 5 s while an order is open.
- **The mark comes first.** An act runs only when `node_acts` says it was begun. So a node that starts again
  finds each act it may have made, and makes it again under the same key.
- **One commit** has an outcome, the facts it makes due and what was told (`agents_told`). The plan is made
  again inside that commit. So a write whose answer was lost, or that commits late, tells nothing twice.
- **One act at a time for an agent**, each in a process of its own. Two agents do not wait for each other.
- **The bound of an end.** A start's deadline is its mark, plus its timeout, plus `Sessions.start_wait/2`. The
  last call that `Sessions` takes for it still answers by then. An end behind a start waits no longer.
- **A mark goes** once its order is gone from the link's store. What was told of the start stays with the
  agent, so `gone` is still told when no order is left.
- **The place for unit 7** (`NoDoomedStart`) is a comment where a start is marked begun.

Small additions to the parts below it:

- `Sessions.ran/3`: whether the record of a held program is as new as the row.
- `size:` in a launch: the viewer's size for that start.
- `Stream.Table.get/3`: one session's row.
- The key of a start has the id of the node's store, and no longer the era (4e1 and 4e4 say era). The rows
  are in that same store, so the two name the same thing, and `Link` did not have to tell its era.
- `Orders` waits with a start until the log of the run before it is read to the end. Else the next
  start would replace the row, and the run's `gone` could no more be told.
- `Orders` makes an end again when `Sessions.stop/3` met a busy store, since it then did nothing.

The headers of the three link specs name the modules that are there now.

## What was run

All with `bin/run --heavy -- mix test`. The first runs were on a macOS host and the later ones on a Linux
host, as the queue chose. A stand-in played Claude Code.

| Tests | Code | Result |
|---|---|---|
| `node_test.exs` | The modules as they are | 14 tests, 0 failures |
| All of `caf_sessions` and `caf_stream` | The same | 464 tests, 0 failures |

`mix caf.deps` passes. The declared gates and the whole suite were not run on this commit.

In the three specs only the headers changed. Each was checked by its name, breaks included:

| Command | Configurations run | Passed | Failed |
|---|---|---|---|
| `bin/check-model StartLink` | 13 | 13 | 0 |
| `bin/check-model StreamLink` | 11 | 11 | 0 |
| `bin/check-model Link` | 40 | 40 | 0 |

Each rule was taken out in the working tree, a few at a time, and `node_test.exs` run:

| Rule taken out | What the test then got |
|---|---|
| The mark is stored before the act | A call of `Sessions` with no mark stored |
| The plan is made again in the commit | The test of the late write failed |
| An answer settles no order that is settled | Outcomes of orders 1, 2 and 2 |
| `gone` is due before the next start's mark | No `gone` of the first run |
| An open order is read again with no cue | No second call |
| An act that must wait is not made again at once | The node did not come to rest within 5 s |
| One act at a time for an agent | A second call while the first ran |
| A mark goes with its order | The mark was still there |
| The start's outcome is kept with the agent | No `gone` |
| An agent with no order left is read too | No `gone` |
| A refusal says that a process ran | A reason without `ran` |
| The last call answers by the deadline | A call that could answer 1 ms after it |
| The order's size is the viewer's | Another width |
| A start waits for the log of the run before (`orders_test.exs`) | The start at once |

## Not run

- A node under a real carrier, and one in its tree: it is not wired.
- A loss of power. `orders_test.exs` covers what is decided after one, with a boot id of the test's.
- `Sessions.Node.boot/0` on a macOS host. It is refused there, since the kernel gives no such file.

## Findings

### new-1. A node knows no project, so it can't make a worktree

What happens: an order to start names a project and a branch. `Config` refuses the key `projects` on a node,
and the checkouts on another host are unit 6's (`HostGit`), which nothing calls yet. A delegate's `mcp` token
is the instance's too. What I did: `Sessions.Node` takes a function `launch:` that answers what this host adds
to a start, or a refusal. What I propose: the tree of a node starts this process now, with a `launch:` that
answers `{:refused, :no_checkout}`. So an order to start is refused by name and never lost, and messages and
ends work. The unit that calls `HostGit` gives the function its checkout.

### new-2. A program that ends at once is `unknown`, and only at the deadline

What happens: a start whose program exits at once stays `starting` until its deadline. `Sessions` then says
`unknown`, reason `no_first_event`, and so does the outcome. A `refused` that says a process ran comes only
when `Sessions` itself started again during the start (`interrupted`), or when it was stopped. Why: `Sessions`
waits for the first event and does not look at the process before the deadline. The outcome is true, but an
order behind it waits for the whole start. The workstation does the same: its delegates start through the
same `Sessions.start`, whose check reads a dead program as one not confirmed yet, until the deadline
(`check/3`). I read this in the code and did not run it there. I built nothing. What I propose: `Sessions`
ends the wait once the held process is gone and its log is read, for both. That is a unit of its own.

### new-3. A turn may be told before the outcome of its start

What happens: `Stream` may read the log before `Sessions` has written that the start is confirmed. I saw the
fact `turn` stored before the start's `done` in three runs. Both are true, and `gone` still comes last. What
4f must do: take a `turn` of an agent whose start has no outcome yet, as a step of its model too.

### new-4. Each cue reads the whole fold of each agent that is not gone

What happens: a look reads the row and the fold of every agent whose run was not told gone. A cue of `Stream`
does not name the session that changed. Many cues that wait make one look, and a look that finds nothing
writes nothing. I did not measure it. What I propose: measure it with the seats of one host and long sessions
before anything is changed.
