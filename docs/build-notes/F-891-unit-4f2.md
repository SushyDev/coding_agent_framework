# F-891 unit 4f2: what an instance runs for each other host

The second part of unit 4f. The models are `Carrier.tla` and `Link.tla`, and neither changed. The parts of the
link were built in 4b to 4d. This unit puts them together for one host, then for all hosts. No instance starts
it yet: 4f does.

## What was built

- **`Link.Host`**, the three parts of one host: `Heard`, `Link` and `Carrier`. They start again together
  (`:one_for_all`). `Heard` and `Link` each know what the other missed, and a new `Link` has no carrier.
- **A `Link` on a busy store starts closed.** It opens at a later request. So no loaded minute spends a restart.
- **`Link.Hosts`** runs a `Link.Host` for each host, each with a budget of its own, the config's `restarts`. A
  host that spends it stays down, and so does one that could not start. Its end is counted by no supervisor
  (`:temporary`), so neither another host nor the tree sees it.
- **A host that is down is in sight.** `Link.Hosts.read/1` gives what ended last and since when, a cue goes out,
  and one line is logged with both numbers of the budget. What ended last is a name only, since a crash's reason
  can hold a person's text. It is `:not_known` when no word of it came.
- **It starts again only when asked**, by `Link.Hosts.start/2`. What was written for it waits in the store.
- **The tree's start waits for no host.** The hosts start after `init/1` has returned.
- **`Link.Hosts.part/3`** gives the process of a part now. A caller asks at each use and never keeps it. On a
  refusal, or when the process is gone, it asks again at its next cue.
- **`gone` has no list of undelivered messages any more** (new-1 of 4e7). A message's fate comes from its order.

## What a busy store does

A store is busy when another connection holds its write lock for longer than the bound.

| Where | What happens |
|---|---|
| `Heard`, `Carrier` | Neither uses the store |
| `Link` starts | It starts closed |
| A request to a closed `Link` | One attempt to open, then the answer of an open `Link` or `{:refused, {:sqlite, :busy}}` |
| `write` or `status` of an open `Link` | It answers the refusal, and nothing is stored |
| A line comes in, or rows are to be sent | The link is cut with `:store_busy`, and the carrier dials again. Nothing is lost: the rows are sent again |
| The carrier connects to a closed `Link` | The dial ends with `:store_busy` |

To the node, a closed `Link` is a dial that failed, which `Carrier.tla` has already. So no model changed.

**Open is all or nothing.** When the row of the host is busy after the file opened, the connection is closed
again.

**How long a caller waits.** One attempt is bounded at 3 s: 1 s for the open and 2 s for the row's transaction.
A failed attempt answers every request that was sent before it ended. So the carrier's `connect` waits for one
attempt at most when it comes behind others, and answers within its own 5 s.

**What a caller of `Link.Hosts.start/2` sees.** When the store is busy, the host reads `:running` with a closed
`Link`. `Heard` says after its bound that the host is not heard. `:running` alone would mislead a person, so the
surface must show both.

## What was run

`bin/run --heavy -- mix test --warnings-as-errors` with all of the link's tests in `caf_link` and
`facts_test.exs` of `caf_sessions`: 74 passed, 0 failed. No host was dialed: ssh is a script, or it goes to a
test `sshd` on loopback. The run before it, on the same code, had `node_test.exs` of `caf_sessions` and
`node_test.exs`, `config_test.exs` and `surface_test.exs` of `caf_surface` too, which passed. In that run four
tests of the closed `Link` failed, each by a fault of its own setup, and two compiler warnings in tests.

After the run with 74 passed, one assertion was added: nothing runs of a host that spent its budget. The branch
also moved off the models of 4f. The forced compile in dev and test, the format check and `mix caf.deps` passed
after that.

Then, on the head that this part ends with, the same command with all of the link's tests, `facts_test.exs` and
`node_test.exs` of `caf_sessions`, and `node_test.exs` of `caf_surface`: 112 passed, 0 failed.

**Each rule taken out of the code**, four at a time in two runs. The tests that failed in each:

| Run | Taken out | Failed |
|---|---|---|
| First, 4 of 24 | The three parts start again together | `a host's three parts start again together` |
| | One failed attempt answers all who wait | `one attempt answers all who wait` |
| | No supervisor starts a host again | `a host that spends its budget stays down` |
| | The dial says `:store_busy` | `a closed Link is a dial that failed` |
| Second, 6 of 10 | A busy row closes the `Link` and does not crash it | `a lock taken between the open and the host's row`, `one attempt answers all who wait` |
| | The ended line holds only a name | `a host that spends its budget stays down`, `a host whose store does not open is down` |
| | A group that was gone reads as not known | `a group that was gone before it was watched is down` |
| | A stop waits for the parts | `a stop ends every part before it returns` |

Not run: the declared gates and the whole suite.

One rule has a test, and is not taken out: the tree's start waits for no host. Without it the test would hang
until its timeout.

## Findings

### new-1. The prompt for a spent budget is not built

The design gives a spent restart budget a `restarts` prompt with one choice, start again. `Prompts` has no such
kind, for an agent on the workstation or for a host. So today a host that is down is only read and logged. I
built nothing for it.
Recommendation: a unit of its own, for agents and hosts alike. It must be in before the first agent runs on a
second host.
