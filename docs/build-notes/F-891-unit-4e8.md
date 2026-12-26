# F-891 unit 4e8: a node starts the part that carries out its orders

The last part of unit 4e. `Sessions.Node` was built in 4e4 to 4e7, and nothing started it. Now a node's tree
does. No model changed: this unit wires what `StartLink.tla`, `StreamLink.tla` and `PassedOver.tla` describe.

## What was built

- **The part `:orders`** stands after `:link` in the tree of a node. An instance has none.
- **What makes it look.** A cue of `Stream`, a cue of `Sessions`, and each order that the link stored
  (`{:took, n}`). Such an order changes nothing else on the node, so no other cue would come for it.
- **One commit.** Its rows, the facts and the link's numbers are in `node.db`. It writes through
  `Link.Node.write/2`, so an act's state and the fact that tells it are stored together.
- **Every start is refused, `:no_checkout`.** Nothing brings a commit to a node until it calls `HostGit`. The
  refusal is an outcome like any other: the instance is told, and nothing ran.
- **The id of a boot** is read on macOS too, by `sysctl -n kern.bootsessionuuid`. An empty id is refused, as
  it would make two boots look like one. This changes nothing about when a node may start on macOS: that
  waits for the question of the logins there.

## What was run

`bin/run --heavy -- mix test --warnings-as-errors --include measure` with `node_look_measure_test.exs` and
`node_test.exs` of `caf_sessions`, and `node_test.exs`, `config_test.exs` and `surface_test.exs` of
`caf_surface`, on 474ee1241: 165 passed, 0 failed. No real Claude Code ran.

Then rules were taken out of the code, in two more runs on copies of 474ee1241. The first took out three at
once, each with a test of its own: `node_test.exs` of `caf_sessions` had 1 failure of 16, and `node_test.exs`
and `surface_test.exs` of `caf_surface` had 2 of 105. The second took out the last one: 1 failure of 16.

| Rule taken out | The test that failed | What it then got |
|---|---|---|
| An order that the link stored makes the node look | "a node carries out an order of its instance, …" | No outcome |
| The part is on the list of those that a cue reaches | "an app that wires only the parts' declarations …" | Another list for the topic `stream` |
| An empty id of a boot is refused | "a boot has one id, …" | `{:ok, ""}` |
| macOS is asked by `sysctl` | "a boot has one id, …" | The Linux file, read as empty |

Two runs before that were not green. In the first, the measurement wrote rows without a column that the table
requires. The second I stopped before it began, for a compiler warning in a test.

The forced compile in dev and test, the format check and `mix caf.deps` pass. Not run: the declared gates and
the whole suite.

## What one look costs

One cue makes one look, which reads the row and the whole fold of each agent whose run was not told gone. The
test `node_look_measure_test.exs` (tag `:measure`, not a gate) times it with 20 agents that run. Each turn has
a report of 4 KB. The host was loaded: 39 on 15 cores.

| Turns per agent | Fold of one agent | A look with nothing new, median of 50 | Slowest of the 50 | The first look, which tells every turn |
|---|---|---|---|---|
| 5 | 25 KB | 1.8 ms | 2.9 ms | 13.0 ms |
| 25 | 110 KB | 3.3 ms | 5.2 ms | 29.9 ms |
| 100 | 426 KB | 8.1 ms | 9.0 ms | 89.5 ms |
| 400 | 1,695 KB | 35.5 ms | 42.3 ms | 377.6 ms |

- A look with nothing new stays under 50 ms in each case. By these numbers it would reach 50 ms at about 560
  turns for each of 20 agents. That is an estimate, not measured.
- The first look passes 50 ms from 100 turns on. It is a catch-up: it writes 2,000 to 8,000 turns there.
- Cues per minute were not measured. From the code it is about 30 a minute at the default interval of 2 s, and
  one more for each write of `Sessions`. At 400 turns those 30 looks are about 1 s of work a minute.

## Findings

### new-1. A look reads whole folds although nothing moved

Its cost grows with all the turns an agent ever had, not with what is new. For 20 agents a look with nothing
new took 1.8 ms at 5 turns each and 35.5 ms at 400. `Sessions.Node` reads each agent's fold to find that every
turn was told. I changed nothing.
Recommendation: a look first asks which streams changed since the last one, and reads only their folds. That is
a unit of its own, and not needed yet.
