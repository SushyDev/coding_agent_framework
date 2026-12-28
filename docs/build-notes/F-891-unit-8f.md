# F-891 unit 8f, part 1: a read over the link

A `PreToolUse` rule of an app may have to read the instance. On a node it can't, so such a call is always denied today.
This part builds the question and its answer over the link. Part 2 uses it for the rule. Nothing asks yet.

## What was built

- **`Link.Reads`**, one for each side of a link. It asks what the other side answers, and answers what this side offers.
  On the instance it is the fourth part of `Link.Host`. The node's own is started in part 2.
- **Its start waits for nothing.** It sends its kinds to the link as a message, and is `:down` until the link tells it
  more. So a link that waits for a busy store fails no start of its host.
- **Two lines**, `q` and `a`, in `Link.Wire`. `Link.Side` only passes them on. It never waits for a read.
- **The hello names the kinds** that a side answers, in `reads`. The version stays 1.

| What happens | The answer | Was it sent? |
|---|---|---|
| The other side answered | `{:ok, map}` or `{:refused, {:said, map}}` | yes |
| No link: at once, or at the bound for a kind that waits | `{:refused, :no_link}` | no |
| No free place, in the same way | `{:refused, :busy}` | no |
| The other side's hello does not name the kind | `{:refused, :unknown_read}` | no |
| The question is over 256 KiB | `{:refused, {:too_large, size, bound}}` | no |
| The link was cut | `{:unknown, :cut}` | yes |
| The bound passed | `{:unknown, {:timeout, ms}}` | yes |

- **A kind that waits** (`wait: true`) waits for the link and for a place, but only while nothing was sent. So a short cut
  refuses no call, and nothing is ever sent twice.
- **Places are per kind.** Another kind of read never takes a rule's place.
- **An answer belongs to one question.** Its name has a random part of the process that asked. So an answer to a process
  before this one is dropped.
- **The other side ends its work** when the asker's time is over, or at a cut.
- **No text of a question** or an answer is in a log line, a refusal or a crash report.

## The model

`LinkRead.tla`, with three designs and ten breaks. Each break is one guard taken out.

| Design | What is in it |
|---|---|
| `LinkRead_Cut` | Two rules, one place, two cuts, a newer run of the agent at any step |
| `LinkRead_Restart` | Two rules, and the asking part starts again with an answer on its way |
| `LinkRead_Places` | One rule, two other reads, one row of the link |

| Break | What goes wrong | The rule that TLC says is violated |
|---|---|---|
| `SendsAgain` | A rule's question is sent twice after a cut | `SentOnce` |
| `SharedPlaces` | A read has the rule's place | `RulesHavePlaces` |
| `RefusesAtOnce` | A short cut refuses a call that could wait | `RefusedLast` |
| `RunsUnanswered` | A call runs without an answer | `RunsOnWord` |
| `LateAnswer` | An answer after the bound lets the call run | `RunsOnWord` |
| `RefsStartOver` | A new asking part takes the answer to an older question | `RunsOnWord` |
| `NoTimer` | A question stays open past its bound | `EndsInTime` |
| `WaitsForRead` | A slow read holds up the rows | `RowsGoOn` |
| `AnyFence` | A call of an older run is allowed | `NoOldRun` |
| `NoWorkBound` | The other side works on for nobody | `WorkEnds` |

`AnyFence` and `RunsUnanswered` are about what part 2 does with an answer.

## What was run

- `bin/check-model LinkRead`: 13 of 13 configurations as expected, each break by its own rule. States: `Cut` 16,658,
  `Restart` 2,716, `Places` 23,754.
- `mix test --warnings-as-errors apps/caf_link/test apps/caf_surface/test/node_test.exs`: 146 tests, 0 failures.
- `link_reads_test.exs`, 10 tests, with guards taken out of `Link.Reads`:

| Guard taken out | The test that failed |
|---|---|
| The random part of a question's name | an answer to a process before this one is not taken |
| A rule waits for the link | `RefusedLast`, and the test of a side that names no reads |
| The work's own timer | `RowsGoOn, WorkEnds` |
| A cut ends what was sent | `SentOnce` |
| Places per kind | `RulesHavePlaces` |

The first four were taken out in one run, together with the fifth. `RulesHavePlaces` passed there, so it was too weak. It
now looks at the rule while the other read is still open. A second run without the fifth guard failed in that test alone.

The review found that `Link.Reads` called the link while it started, and so failed with a link that was held. The test "a
link that is held fails no start of its host" failed on that code: `failed to start child: :reads`, `{:timeout, 5000}`.

**Not run**: a read between two real hosts, and a real `Link.Host` with a kind to answer. Nothing asks before part 2.

## Findings

### new-1. `Store.Hushed` warns in a process without `handle_cast`

- **What happened:** `@before_compile Store.Hushed` in `Link.Reads` gave the compiler's warning "calling super for GenServer
  callback handle_cast/2 is deprecated". The gates take it as an error.
- **Why:** it wraps each callback of its list, also one that only `use GenServer` defines.
- **What was done:** `Link.Reads` calls `Hushed.run/1` in its two callbacks.
- **What the design should change:** nothing. The helper could wrap only the callbacks that the module defines itself.
