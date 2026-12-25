# F-891 unit 4e1: a start names the order it carries out

The first of three parts of unit 4e. The model is `StartLink.tla`, rule 2 (unit 4a). Nothing gives a start
an order yet: `Sessions.Node` does in the third part.

## What was built

- **`order:` in the launch of `Sessions.start/5` and `resume/6`.** It is a string of the caller's, unique for
  each start it asks for. It goes on the agent's row in the row's own write, in a new column, `start_order`.
- **The refusal.** A start whose key the row has answers `{:refused, {:order_made, key}}`, whatever became of
  the first one. It is read in the same call that writes the row. So a caller that lost the answer may call
  again, and at most one process is made.
- A value that is no key is refused `{:bad, :order}`. A start that names no order leaves the column empty, so
  the workstation's own starts are as they were.

The key is text and not the order's number. The link numbers its orders from 1 again in a new era, so the
number alone could name two orders. The caller is to put the era in it, such as `3:17`.

The column only adds to the table. `start_order` is not sent to the feed of agents.

## What was run

| Command | Code | Result |
|---|---|---|
| `bin/run --heavy -- mix test` on `sessions_order_test.exs` and the test files for the launch settings, late starts and headless starts | Before the changes of a test below | 30 tests, 0 failures (1 excluded) |
| The same on `sessions_order_test.exs` | de9f8b52e | 4 tests, 0 failures |
| The same | de9f8b52e, the check of the key taken out | 2 of 4 failed |

With the check taken out, the call for an agent that runs answers `{:exists, "running"}`. The call after the
first process ended answers `{:ok, …}` with a new pid, which is the second process that the rule forbids.

The second of these tests was wrong twice before. First it stood behind the other one's failure. Then it only
marked the row as over while the process lived, so the live socket refused the start and not the key. It now
ends the process with `Sessions.stop/3` and waits until its socket is gone.

The declared gates ran on 8fb92b54b, before the rebase: 2 of 4,574 tests failed. One was a fault of this
unit. A store from before the `agents` table no longer opened, since the step that takes over its rows
read `start_order` from the old table. The column is now left out there, as each later column is, and
`agents_test.exs:22` is the test that found it. The other failure is new-2.

## Not run

- The declared gates on this part alone, after the fix. They run on the parts of 4e together, and the note
  of the third part has the result.
- A start in a worktree with an order, and a resume with one. Both go through the same check and the same
  write of the row, and no test shows it.
- A crash of `Sessions` between the write of the row and the hold. `StartLink.tla` has it.

## Findings

### new-1. A start that names no order clears the one on the row

A later start or resume with no `order:` empties the column. If one came while the node still waits for the
outcome of an order, the node would find no row that names it and would call again. On a node only orders make
starts today: `Config.node_parts/0` has no `Recoveries` and no `Mover`. Recommendation: a unit that brings a
part to the node which resumes agents by itself must first say whose key the row keeps.

### new-2. A test of the held refusals reads a record too early

`refusals_held_test.exs:187` failed once, in the gates above: `config_change` was not in what the stand-in
had recorded. The stand-in posts its hook, waits for the answer, and then records `config_change`. The post
itself lets the hold answer, so the test can read the record before it is written. This unit touches neither.
I changed nothing. Recommendation: the test waits for the record.
