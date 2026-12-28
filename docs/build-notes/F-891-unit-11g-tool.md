# F-891 unit 11g: the tool that interrupts an agent on another host

The tool `interrupt` reaches an agent on another host. It stores one order for the open turn, waits for the outcome,
and says in words what was stopped. The node's half is unit 11f. The branch has two commits: a fix in `Stream`, and
the instance's half with the tool.

## What was built

- **`Stream`, its own commit**: it looks at the bound once more between the save of the line's row and the claim of
  the line. A row that was saved late is taken back there, and no line is written.
- **`HostSeats.Interrupts`**: the rules, over the instance's store. It names the turn, gives the order of a call or
  joins the open one, and reads the outcome. It also has the list of all reasons.
- **`HostInterrupts`**: the call. It looks at the link and at the node's hello, writes the row in `Acts`, then the
  order. It waits for a cue, 5 s at most.
- **`Delegates.HostReports`**: each pass settles the rows of calls that were late or cut. The surface gives it `acts:`.
  `Acts` starts before it in a `:rest_for_one` tree, so a restart of `Acts` restarts it too.
- **`MCP.Interrupted`**: the words, through `MCP.text/1`. `look` has the last interrupt of such an agent under
  `interrupt`, with its outcome and its words.
- **`Link.orders/5`**, **`Link.replaced?/3`** and **`Sessions.Hosts.open_turn/3`** read what the rules need.
  `Hosts.orders/3` refuses an interrupt under an older fence, and `Hosts` logs each outcome.
- **`InterruptAsk.tla`**: the instance's half. `HostInterrupt.tla` stays as it was.

There is no new table and no new column.

## The answers

`{:ok, %{interrupted: what, host: host, subagents: names, count: n}}`, where `what` is `:turn`, `:own_turn` or
`:subagents`. All else is `{:refused | :unknown, {:interrupt, host, why}}`. That one shape lets `MCP.text/1` know an
interrupt's reason from another tool's, also when it comes as JSON.

## What settles a row

| The call | What settles its row | Outcome |
|---|---|---|
| got its answer | the call | the node's |
| was late | a pass, once the order has an outcome | the node's |
| was cut before its order | a pass, once the call's bound is over | refused, `not_sent` |
| joined another call's order | the call or a pass, each row by itself | the same as the first call's |
| the agent was given up | the call or a pass | unknown, `given_up` |
| the host was removed or lost its store | the call or a pass | unknown, `removed` or `store_lost` |
| the host was removed and taken back before a pass | a pass | unknown, `removed` |

A pass looks at a row with no order under the store's write lock. An order is stored only within the bound, so none
comes after `not_sent`. Passes run on a timer too, so such a row needs no cue.

A take-back turns each order that the host never confirmed into an `end`, so the row finds no order then. The host may
have carried it out, so `not_sent` would be false. `Link.replaced?/3` tells that case.

Nobody sends the outcome that comes after `late`. Its words say that `look` shows it, for a person too.

## The race in `Stream`, and `LateLine`

`Stream` looked at the bound, saved the row, and then claimed the line with at least 1 ms left. A slow save could so
write a line after the bound. The second look closes that. The node settles `late` in a write transaction that reads
the row again, so a line that was claimed in time is never called `late`.

It is not a case of `LateLine` in `HostInterrupt.tla`. That break writes a line that may have been written before a
restart. The model takes the bound, the look and the row as one step, so it could not show this race. It was left as
it is.

The bound is counted on the wall clock from the node's mark, and on the monotonic clock in `Stream`. A clock that is
set back is in neither model.

## What was run

- **The test folders of the seven changed apps** (`caf_stream`, `caf_link`, `caf_sessions`, `caf_host_seats`,
  `caf_delegates`, `caf_mcp`, `caf_surface`), after the rebase onto main: 1989 tests, 0 failures, 19 excluded.
  Before it, one run had 2 failures of `lost_message/1` in `caf_sessions/test/node_test.exs`, which F-1019 repairs.
- **The gates**: `mix format --check-formatted`, both compiles with `--warnings-as-errors`, and `mix caf.deps` passed.
- **`bin/check-model InterruptAsk`**: 6 of 6 passed. The design with two calls has 9,362 distinct states. TLC found the
  counterexample of each of the five breaks.
- **`bin/check-model slow/InterruptAsk_Three`**, the design with three calls: 2,085,027 distinct states in 126 s, no
  error.
- **The test of the race was wrong at first.** With the second look removed it still passed, since it called
  `Stream.read`, which takes a marked line back itself. It now reads the rows directly. With the second look removed
  it failed, and with it in place it passed.
- **Each break below was made, and its test failed.** They ran in four groups, and
  the last two alone.

| Break | Test that failed |
|---|---|
| The hello is not looked at | "when the node's hello does not name interrupts" |
| `may_fix` comes after the call | "interrupt is of the agent's parent and a person, …" |
| An interrupt goes out under an older fence | "under an older fence is refused, …"; "a give-up settles …" |
| A reason has no words | "each reason has its own, …" |
| `unknown` reads as "not interrupted" | "each reason has its own, …" |
| An order is stored after the bound | "EarlyPass, LateWrite: …" |
| A pass does not wait for the bound | "EarlyPass, LateWrite: …" |
| A row with no order is never settled | "EarlyPass, LateWrite: …" |
| A row that is still `claimed` is passed over | "EarlyPass, LateWrite: …" |
| A pass settles one row only | "FirstOnly: …" |
| `look` is silent about an open interrupt | "FirstOnly: …" |
| A call after the outcome gets the old one | "a call that comes after the outcome …" |
| A call joins only an open order | "JoinOpen, NoJoin: …" |
| A row reads the last order, not its own | "JoinOpen, NoJoin: …" |
| Each call stores an order | "OneOpen, RowTrue: …" |
| A give-up does not end the wait | "a give-up settles …" |
| The log line leaves out the give-up | "the outcome of an interrupt changes no row, …" |
| A take-back is not looked at | "a host that was taken back leaves it unknown, …" |
| The surface gives `HostReports` no `acts:` | "an instance settles the rows of interrupts …", and 17 more: the instance does not start |

**Not run:** the full suite. No test has a real node and a real instance together for an interrupt: the test plays the
node on a real link.

## Findings

### new-1. An agent with a command open can't be stopped from here

`commands_open` refuses an interrupt while a command of another message is open. The design's way out is `end`, but
that tool still refuses an agent on another host with `on_host`. So the words name no way, and say to wait.
**Recommendation:** the unit that wires `end` for such an agent adds it to the words of `commands_open`.
