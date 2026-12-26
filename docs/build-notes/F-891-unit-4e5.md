# F-891 unit 4e5: what a node tells of an agent

The fifth part of unit 4e. The models are `StartLink.tla` and `StreamLink.tla` (unit 4a: their steps `Tells`,
`TellsTurn` and `TellsGone`). `Sessions.Node` comes after it, and nothing calls this module yet.

## What was built

`Sessions.Facts` is pure. `Sessions.Node` is to read the rows, and to store the facts and what was told in one
transaction.

- **`outcome/3`** is the fact that settles an order. When a process ran before a start was refused, its body
  says `ran: true`.
- **`due/2`** takes what was told and what the rows say now. It answers the facts that are due, in the order
  they are stored: `agent`, each `turn`, then `gone`.
- **A turn** has a number that counts on through a resume, since the session stays the same. It also has an id
  that stays the same: the least uuid of the messages it answers, or its result's own uuid.
- **`gone`** is told once for each run. It is not told of a run whose start was `refused`: the outcome said all.
  It is told when that outcome is `unknown`, as `Link.tla` says.
- **A long report** has its first 128 KiB, `cut: true` and the whole `size`. In JSON a byte takes 6 at most, so
  the line stays under the link's 1 MiB. A reason has at most 4 KiB.

## What was run

All with `bin/run --heavy -- mix test`.

| Tests | Code | Result |
|---|---|---|
| `facts_test.exs` and `orders_test.exs` | The modules as they are | 32 tests, 0 failures |
| `facts_test.exs` | Rules 1 to 8 taken out together | 8 of 11 failed |
| The same | Rule 9 taken out, with a longer first part | 5 of 11 failed |
| The same | Rule 10 taken out | 2 of 11 failed |
| The same | Rule 11 taken out | 8 of 11 failed |
| The same | Rule 12 taken out | 1 of 11 failed |

| Rule taken out | What the test then got |
|---|---|
| 1. `gone` comes after the turns | `agent`, `gone`, `turn` |
| 2. `gone` waits for each order that was begun and for the start's outcome | A `gone` while an order was open |
| 3. A refused start has no `gone` | A `gone` |
| 4. A result that answers two messages is one turn | Not one turn with both messages |
| 5. Another session counts its turns from 1 | Not turn 1 |
| 6. A cut leaves whole characters | A report that ends in a part of a character |
| 7. A reason is cut | One of 9,000 bytes |
| 8. A row that no order made tells nothing | Facts of that row |
| 9. `gone` waits until the process is over and the log is read | A `gone` for a process that may live |
| 10. `gone` is told once for a run | It was told again |
| 11. The agent's row is told when it changed only | It was told again |
| 12. A report is cut | One of 1 MiB |

## Not run

- The module against a real `Stream`, `Sessions` or link. The rows in the tests are written by hand.
- The declared gates on this part.
- A model check. No model changed.

## Findings

### new-1. The cost of a turn is not in the stream's fold

The shape note gave the `turn` fact a cost. `Stream`'s fold does not keep one, and `caf_stream` has no code that
reads it. On the workstation the costs come from the transcripts (`TurnCosts`). So the fact has no cost, and
the note's table says so now. Recommendation: the instance needs the costs of a node's agents at the latest when
they count against a limit. Then a unit should let the node read its transcripts as the workstation does, and
tell the costs in a fact of their own. A second way to count them would give other numbers.

### new-2. `gone` can't say which messages were never claimed

The shape note gave `gone` the uuids that were never claimed. The fold does not know it once the process ended:
it drops the lines, and each message reads `undelivered`, claimed or not. The outcome of each message's order
says it, and comes before. So `gone` has the uuids that read `undelivered`, and those whose turn began and had
no result (`exited`). The instance must read the orders' outcomes to give a message back, and never `gone`.
I changed the note's table.

### new-3. Two turns that one read finds may be told in another order

The fold keeps the results of messages and the results of turns that no message began in two places, with no
order between them. When the node finds one of each at one time, it tells the message's turn first. The number
of a turn is then the order in which the node told it. I built nothing. It matters only to a view that shows
the turns by their number.
