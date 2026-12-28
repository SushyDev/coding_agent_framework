# F-891 unit 11e: `Stream` interrupts the turn that its caller names

The line that interrupts Claude Code names no turn. A node writes it for an order that was made on another host, so the
turn may have ended by then. This unit is the step at `Stream`, and what the fold says after it. `HostInterrupt.tla`
is its model. The order of a node, and the instance's half with the tool, are units of their own.

## What was built

- **`Stream.interrupt_turn/5`.** In one step it reads the log to its end, looks, and writes one line with the caller's
  request id. The same id again writes nothing. A call that waited past its bound does nothing.
- **`Stream.Interrupt`**, a pure module. `ask/3` is the look, with a refusal for each reason. `outcome/2` says from the
  fold what the line stopped: the named turn, a turn of the agent's own, only subagents, or nothing.
- **The fold** keeps the last interrupt. So a `Stream` that starts again still has its outcome. A row of an older build
  has none, and reads as before.
- **A line that may not have been written** is never claimed later. The next start takes it back, or finds that it
  went in and waits for its answer.
- **At most 20 names** of subagents are kept, with the count of all.

`Stream.interrupt/3`, which an agent on this host gets, is as it was.

## What was run

- **`apps/caf_stream/test` and `apps/caf_sessions/test`**: 664 tests, 0 failures, 2 excluded.
- **The gates**: `mix format --check-formatted`, both compiles with `--force --warnings-as-errors`, and `mix caf.deps`
  passed. The full suite did not run.
- **Each break below was made, and its test failed:**

| Break | Test that failed |
|---|---|
| The look does not compare the turn | "refuses another turn, …" |
| It skips a message that waits | "refuses another turn, …" |
| It skips what another turn left open | "NoCommands: …" |
| It does not read the log first | "an interrupt that names its turn …" |
| It has no bound | "an interrupt that names its turn …" |
| The same id is written again | "an interrupt that names its turn …" |
| A second interrupt goes while one is open | "a second one waits …" |
| A start claims the line again | "a line that a restart left marked …" |
| A line that went in is not marked so | "a line that a restart left marked …" |
| The answer is the outcome | "AnswerIsDone: …" |
| Only `[Request interrupted by user]` counts, not `… for tool use` | "AnswerIsDone: …" |
| A stopped turn needs no user line | "ReasonAlone: …" |
| A turn of the agent's own is told as the named one | "HitRefused: …" |
| Any end of a task counts as stopped | "SubsRefused, AnyNote: …" |
| Only subagents were stopped, and it is refused | "after the word subagents …" |
| The process's end is not told | "is unknown when the process ended first, …" |

The breaks ran four at a time, but for one that ran alone.

## What it ran into

- **A test that could not fail.** The test of the log's read passed without the read. The stand-in writes `init` once
  for a process, so its second turn never looked open. The test writes that `init` itself now, and then it failed.

- **Every user line was looked at, and an odd one could raise.** The review found it. A line is looked at now only while
  an answered interrupt waits for its turn's result. One of another shape is no such line. A test has the shapes.

## Findings

### new-1. An interrupt can stay open while a live process's log is cut

What happened: this is read from the code, not from a run. `Stream` reads nothing of a live process whose log is
shorter than the place it had read to. The answer of an interrupt is not read then either.

Why: the place is gone, and what was written there is not known (`StreamCut.tla`).

What I did: nothing. While the log is cut, a new call answers `{:unknown, {:log_place_gone, offset}}` and writes nothing.
If the log grows past the place again and the answer was lost with the cut, the outcome stays open until the process
ends. A new interrupt is refused as `interrupt_open` until then.

What the design should change: nothing now. The end `now` still ends such an agent.
