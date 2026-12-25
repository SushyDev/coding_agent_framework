# F-891 unit 4e4: what a node does next for an agent

The fourth part of unit 4e. The models are `StartLink.tla` and `StreamLink.tla` (unit 4a). `Sessions.Facts` and
`Sessions.Node` come after it, and nothing calls this module yet.

## What was built

`Sessions.Orders` is pure. It reads no row, makes no act and writes nothing. `Sessions.Node` does.

- **`read/1`** checks an order's body. A missing, a wrong and an unknown field are each refused by name. A
  launch variable that is not on the module's list is refused, and so is a value that is not of its shape.
- **`next/3`** takes an agent's orders, what the node's store says of each act, and what the agent's rows
  say. It answers one step: settle an order, make an act, or wait.
- **`answered/4`** says what an act's answer settles.
- **`key/2` and `fence/1`** make the key that a start puts on its row (unit 4e1), and read the fence back. The
  key is the era, the order's number and the fence, such as `3:17:2`.

Two choices are not in the shape note:

- A refusal that may pass, such as a turn that runs, answers `:wait` and not `:look`. The same act asked again
  at once would get the same answer, so the node waits for its next cue.
- A message whose fence is not the fence of the run on the row is refused. It is for another run.

The unit has more than 500 lines with its tests. The module is one table of rules, and half of it would settle
no order.

## What was run

All with `bin/run --heavy -- mix test` on `apps/caf_sessions/test/orders_test.exs`.

| Code | Result |
|---|---|
| The module as it is | 21 tests, 0 failures |
| Rules 1 to 10 taken out together | 11 of 21 failed |
| Rules 11 to 16 taken out together | 6 of 21 failed |
| Rules 17 and 18 taken out together | 2 of 21 failed |

| Rule taken out | The test that failed |
|---|---|
| 1. A variable's value is checked to its very end | only a known launch variable goes |
| 2. A start for another build is refused | a start for another build |
| 3. An end after the messages waits for each outcome | an end after the messages |
| 4. A message is for the run of its own fence | a message is for the run of its own fence |
| 5. A refused start says that a process ran | a start that was refused with its first line marked, and a start is judged by its own row |
| 6. An end `now` takes a line back | an end now passes the messages |
| 7. An end is `unknown` when the row is | an end is judged by the row |
| 8. A message that was claimed and has no replay is `unknown` | a message is judged by its evidence |
| 9. A message behind an undelivered one is refused | a message goes again after a resume |
| 10. A turn that runs is asked again at a cue only | an answer that settles nothing |
| 11. Only a row that names the start judges it | a start goes while no row names it |
| 12. After a loss of power an unclaimed message is `unknown` | a message is judged by its evidence |
| 13. The same for a take-back's answer | an answer that settles nothing |
| 14. The same for a refused start | a start is judged by its own row |
| 15. An unknown field is refused | a missing, a wrong and an unknown field |
| 16. An end `now` passes the messages before it | an end now passes the messages |
| 17. A start that no row names ends at its deadline | a start is judged by its own row |
| 18. A refused start whose first line was claimed is `unknown` | a start that was refused with its first line marked |

## Not run

- The module against a real `Stream`, `Sessions` or link. The folds in the tests are made with `Stream.Fold`,
  and the rows are written by hand.
- The declared gates on this part.
- A model check. No model changed.

## Findings

### new-1. After a resume, an old undelivered message keeps every other one out

`Stream` refuses a message while another one of the session reads `undelivered`: that one goes again first,
under its own uuid (`Fold.check/2`). A resume keeps that state (`Fold.again/1`). On the workstation `Mailbox`
sends the message again.

On a node nobody may do so. A message that the node settled as `unknown` must not go in again. One that was
taken back goes to the instance's mail, which may give it to another agent. So after the resume the first
line is refused. The code of `Sessions` then leaves the start to its deadline (`write_first/2`). Each message
after it is refused `{:undelivered, uuid}`. The unit's test shows this for a message. For the first line I
only read the code.

The models do not show it. `StreamLink.tla` has no resume, and `StartLink.tla` has no messages.

I built nothing. `next/3` refuses such a message with that reason, which is true, since it surely did not go in.
Recommendation: a small unit before unit 7, model first. The node tells `Stream` that a message has its
outcome, and `Fold.check/2` then passes over it. The transaction that settles the order is not `Stream`'s, so
the word must be safe to say twice, and it is said again before each resume.

Built in unit 4e7.
