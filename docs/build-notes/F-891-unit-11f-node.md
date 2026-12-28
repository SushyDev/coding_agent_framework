# F-891 unit 11f: a node carries out an order to interrupt a turn

The order `interrupt` names a turn, by the message that began it, and the connection that it was made in. The node
marks it, and `Stream.interrupt_turn/5` (unit 11e) looks and writes. The fact of its outcome says what was stopped. No
instance makes such an order yet: that is the next unit, with the tool.

## What was built

- **`Orders`**: the kind `interrupt`. It passes the messages before it, and those go on once it is written. One interrupt
  of an agent goes at a time. What came of it is read from the fold, so a node that starts again still tells it.
- **`Sessions.Node`**: the order is marked only in the connection that it names. Its line is written within
  `interrupt_within:` of the mark, 5 s by default.
- **`Facts`**: `done` has `interrupted` (`turn`, `own_turn` or `subagents`), the names of the `subagents` and their
  `count`. A name has at most 200 bytes.
- **`Orders.knows/0`** names `interrupt`. The hello has it, so an instance can tell a node of an older release.

## The reasons that a node can send

The tool's words need one text for each.

| Outcome | Reason | When |
|---|---|---|
| refused | `stale` | another connection than the order's |
| refused | `no_process` | the agent ended, or runs under a newer fence, before the order was begun |
| refused | `ended` | an end `now` waits |
| refused | `late` | nothing was written within the bound |
| refused | `not_written` | the line was taken back after a failure or a restart |
| refused | `turn_ended` | the turn ended by itself, before the look or before the line was read |
| refused | `other_turn` | the turn of something else runs |
| refused | `message_waiting` | a message has no turn yet |
| refused | `commands_open`, with `open` and `count` | something is open that is not the message's |
| refused | `no_message` | this session has no such message |
| refused | `interrupt_open` | an earlier one has no outcome yet |
| refused | `gone`, `not_followed` | the process ended, or `Stream` does not have it |
| refused | `["bad", field]` | the order's body is not one |
| unknown | `exited` | the process ended first, or the agent was started again after the mark |
| unknown | `row_unreadable` | the row of `Stream` can't be read |

`count` is 0 in `commands_open` when a command has just ended and the turn that this begins is still to come.
`interrupt_open` should not be seen, since the node sends one at a time.

## What was run

- **`apps/caf_stream/test` and `apps/caf_sessions/test`**: 677 tests, 0 failures, 2 excluded.
- **The gates**: `mix format --check-formatted`, both compiles with `--warnings-as-errors`, and `mix caf.deps` passed.
  The full suite did not run.
- **Each break below was made, and its test failed:**

| Break | Test that failed |
|---|---|
| The connection is not compared | "is refused with its reason, …" |
| The fence of an order that was not begun is not compared | "of an earlier run is refused …" |
| Nor that of one that was begun | "of an earlier run is refused …" |
| It waits behind a message | "passes the messages before it, …" |
| A message behind it waits for its outcome | "passes the messages before it, …" |
| An end `now` that waits does not count | "is not made after its deadline, …" |
| It is made after its deadline | "is not made after its deadline, …" |
| `late` is said of a line that may have been read | "LateLine: …" |
| Two are marked at a time | "goes one at a time, …" |
| A name is not cut | "the outcome of an interrupt says …" |
| The hello does not name `interrupt` | the doctest of `Orders.knows/0` |

They ran in three groups. The old form of `Interrupt.line/2` was put back too: its new test, "a user line of another
shape …", failed with a `FunctionClauseError`.

## Findings

None.
