# F-891 unit 4e7: a message that a resumed session passes over

The seventh part of unit 4e, and the answer to new-1 of 4e4. The model is `PassedOver.tla`. A message that did
not go in kept every later one out of its session, also after a resume. Now a node tells `Stream` to pass over
it, and only once the message's outcome is stored.

## What was built

- **`Stream.pass_over/3`** marks an undelivered message `passed`. Others then go in. It still reads
  `undelivered` for every reader of `Fold.outcome/2`. Asked again, it answers the same.
- **When a word is owed** is read from the rows, so there is no table of words. An undelivered message that no
  open order names has its outcome. `Orders.next/3` then answers `{:word, uuid}` before any other step of that
  agent. A node that starts again finds the same rows and gives the word again.
- **The outcome comes first.** `Sessions.Node` makes a job only from a plan that has nothing left to store.
- **A word that is not taken** is given again after 5 s. It is logged.
- **The new fact `late`** has the uuid of a message whose outcome was `refused` or `unknown` and that reads as
  delivered after all. The node keeps those uuids with what it told (`unsure`), in the outcome's commit. The
  fact is told once, before the message's turn.
- **The same uuid may be ordered again** by the instance, as before. The old mark then says nothing of the new
  order.

The workstation's path is as it was: nothing there calls `pass_over/3`, and `Mailbox` sends the old message
again.

## Can a late arrival be told safely

Yes, in the model. A message goes in twice only when a person sends it again after `unknown`
(`TwiceOnlyByPerson`). The instance must keep two rules, which 4f builds:

1. It gives back to the mail by itself only what was `refused`, never what is `unknown`.
2. At a `late` fact it takes the message out of the mail as delivered. If another agent has it by then, the
   sender is told that it went in twice.

One way to a late arrival is seen in a test: a start is `unknown` at its deadline, its process lives on, and
then reads the message. The model has a second way, a claimed line that turns up in a later run. I do not know
that it happens.

## What was run

`bin/run --heavy --timeout 3400 -- bin/check-model PassedOver`: 12 configurations run, 12 passed, 0 failed.

| Configuration | Distinct states | Depth |
|---|---|---|
| `PassedOver_Next` | 25,792 | 26 |
| `PassedOver_Again` | 8,344 | 29 |

The other ten are breaks, and each fails on the rule it breaks: `NoWord`, `WordFirst`, `WordLost`, `StartFirst`,
`PassedIsDone`, `LateSilent`, `LateLost`, `LateStaysInMail`, `TwiceSilent` and `UnknownIsBack`.

`bin/run --heavy -- mix test --warnings-as-errors apps/caf_sessions/test apps/caf_stream/test`: 82 passed in
`caf_stream` and 390 in `caf_sessions`, 0 failed. A stand-in played Claude Code.

Each rule was then taken out of the code in the working tree, one at a time. `node_test.exs`,
`orders_test.exs`, `facts_test.exs`, `stream_fold_test.exs` and `stream_take_back_test.exs` ran for each, 87
tests:

| Rule taken out | Failed | What the test then got |
|---|---|---|
| `Orders`: the word waits for the outcome | 6 | The word in place of the outcome |
| `Node`: the word waits until the outcome is stored | 1 | A word under way while the store refused every write |
| `Node`: the word is owed by the rows, not by this process | 1 | The resume never went on after the restart |
| `Facts`: `late` is told | 2 | A turn, and nobody told |
| `Node`: `unsure` is stored with the outcome | 1 | The same |
| `Fold`: a passed message reads undelivered | 1 | It read as delivered |
| `Orders`: a start waits for the word | 1 | The start before the word |
| `Node`: a word that is not taken waits | 1 | The word given again with no pause |

Three runs of the new test failed before that, each by a fault of the test. It waited for a cue that only an
app gives, its program ended before its message was marked, and the node read another clock than `Sessions`.

`mix caf.deps` ends with exit code 0. Not run: the declared gates and the whole suite.

## Findings

### new-1. What `gone` lists as undelivered depends on when the word came

`gone` lists the messages that read `undelivered`, and leaves out those passed over. The word may come before
`gone` or after it, so the same loss may be listed or not. Nothing is lost by it: `gone` waits for every open
order, so each such message has its own outcome by then. I changed nothing.
Recommendation: 4f takes a message's fate from its order alone. Then drop the list from `gone`.

### new-2. The list of messages that may turn up only grows

A uuid leaves `unsure` when the message is `done` or `late`. One that never turns up stays with its agent's
row. That is one uuid for each lost message. I changed nothing.
Recommendation: let it go with the rows of the agent, when retention for a node's store is built.
