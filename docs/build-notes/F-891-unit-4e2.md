# F-891 unit 4e2: `Stream` takes back a line that no claim took

The second of three parts of unit 4e. The model is `StreamLink.tla`, rules 3 to 5 (unit 4a). Nothing calls it
yet: `Sessions.Node` does in the third part, for an end that says `now`.

## What was built

- **`Stream.take_back(stream, session, uuid)`** renames the message's spool file to `<file>.back`. It also works
  once the process is gone.

  | Answer | Meaning |
  |---|---|
  | `{:ok, :back}` | No claim took the line and none will. The message reads `undelivered`. |
  | `{:refused, :claimed}` | A claim was first. The log and the transcript say what became of it. |
  | `{:refused, :no_message}`, `{:refused, :not_followed}` | `Stream` never marked it, or knows no such session. |
  | `{:unknown, reason}` | It may or may not be back. Ask again. |

- **Asked again, it answers the same**, since `<file>.back` stays. So an answer that was lost costs nothing.
- **A claim that finds `<file>.back` writes nothing**, and the row then reads the message as taken back. This is
  for a `Stream` that died after the rename and before it saved the row.
- **A line written again under its uuid is a new one.** Its write removes `<file>.back` first.
- **A marked line** has no file yet, and no claim starts before its file is written. So it is taken back without
  a rename.
- **`Stream.Spool`** is a new pure module with the three shell commands of a spooled line: write, claim and take
  back. They were in `Stream`. A test can now race the very commands that `Stream` runs.

The turn of a message taken back still reads as running. Only an end `now` takes a message back, and it ends the
process next.

`Stream` now needs `mv` among its programs. `Programs` had it already.

## Why the two can't both win

A claim opens the file, removes it, and only then writes. A take-back renames it. The system lets only one of the
remove and the rename find the file. If the rename comes between the open and the remove, the remove fails and the
claim writes nothing.

## What was run

All with `bin/run --heavy -- mix test`.

| Tests | Code | Result |
|---|---|---|
| `apps/caf_stream/test` | The code of b2ddcdc7d | 79 tests, 0 failures |
| The same | Four rules taken out together (1 to 4 below) | 5 of 79 failed |
| The same | Two rules taken out together (5 and 6) | 3 of 79 failed |
| `stream_take_back_test.exs` | Rule 3 taken out alone | 1 of 10 failed |

The race test runs a claim and a take-back at the same time on one real file, and starts over with a new file
until each side has won 25 times. It fails when both win, or when one side does not win 25 times in 3,000 rounds.

| Rule taken out | What failed |
|---|---|
| 1. A claim writes only if its remove found the file | The race, and the test that stops a claim between its open and its remove |
| 2. A line written again forgets the earlier take-back | The test that writes a line again |
| 3. A marked line is taken back without a file | The test of marked and spooled lines |
| 4. A missing file means claimed | The test of a claimed line |
| 5. The take-back moves the file (it copied it instead) | The race, and the stopped claim |
| 6. A claim tells a line taken back from a claimed one | The restart after a rename |

`MIX_ENV=test mix caf.deps` passes.

## Not run

- The declared gates: not run when this was written.
- A loss of power. After one, `{:ok, :back}` proves nothing of a message marked before it, because a claim's remove
  may not be on the disk (rule 4). `Stream` can't see that. `Sessions.Node` must judge it, and the function's doc
  says so.

## Findings

### new-1. The model claims in one step, the command in two

In `Stream.tla` a claim is one step. The command opens the file and then removes it, and a rename can come between.
The tests cover this case: one stops a claim there, and with rule 1 out the race met it by itself. The model does
not. Recommendation: split the claim into two steps in `StreamLink.tla`, with a break that writes although the
remove failed. Its header should then name `Stream.Spool` too. That file is not on this branch.

### new-2. A message marked just before its process ended may read as claimed

`Stream` drops the lines of a process that is gone. If a message was marked and its file not yet written, a later
take-back finds no file and answers `{:refused, :claimed}`. The node then judges by the log and the transcript, and
says `unknown` for a message that never went in. That errs on the safe side: nobody is told `refused` wrongly. It
needs `Stream` to stop, or a write of the file to fail, in the moment between the two. Recommendation: leave it.

### new-3. A take-back waits for a write that is under way

`Stream` does one thing at a time. A write into a process that does not read holds it up to the write's deadline, 5 s
by default. An end `now` waits that long before it can take a line back. Recommendation: count it in the bound that
the third part gives for an end.
