# F-891 unit 7i: a start's first turn is told when its work is done

An agent can start a command in the background and end its turn. Its reply is no report then: the command's end
begins another turn, which has the result. A node told the first turn at once, so a parent on another host would
have read "the tests run" as the report.

## What was built

- **The model, `HostChain.tla`.** It says when a node tells such a turn, and when the instance may take it as the report.
- **The node holds the turn** of a start's first message (`Sessions.Facts`). It tells it once the chain of commands is
  closed, with the chain's last reply. `outside` is the reply of another message's turn that closed the chain.
- **`open`** names the commands when the process is gone, or when the bound is over: `open_bound:`, 4 hours by default,
  as in `Delegates`. A node that starts again counts it anew.
- **`stopped`** is `limit` or `logged_out` for a turn that ended so. It is told at once, and it is no report. A held
  turn is told with it once a later turn ends so.
- **`chain: true`** in the body of a `message` order makes the node hold that message's turn too. An order that carries
  an end will say so. Without it, the turn is told as it ends.
- **`host_turns`** has the columns `outside`, `open` and `stopped`.

- **`Sessions.Hosts.messages/1`** gives an agent's rows of `host_turns` the shape of a `Stream` fold's `messages`. So
  `Delegates.Turn.ends/4` reads an agent on a host as it reads one here. A turn with `stopped` has no result there, and one
  of an older fence is left out. One with `open` stays open for good, since the node tells a turn once: what to do then
  is for `HostSeats.Reports`. It came as a unit of its own, after F-975. Nothing calls it yet.

`gone` is still told after the turns. The agent's own turns are told as they end, so a held turn can have a higher
number than a turn that ended after it. A reader goes by the messages that a turn names.

## Which build may run where

- A node of an older build tells the first turn at once. So this belongs in every build that a node may go back to, like
  `setting`.
- An older node refuses an order with `chain`, with the reason `{:bad, "chain"}`. So one release has the nodes that read
  it, and only a later one has the instance that sends it. No code sends it yet.

## What is not there yet

- The instance's half of the model, rules 3 to 8 and what it does with `stopped`, which is for `HostSeats.Reports`. It counts an `owed` or `mail` row of
  `host_calls` as open work, and the message `mcp-call:<id>` as an end.

## Checked

- `bin/check-model HostChain`: 14 of 14 configurations as expected, each in at most 5 s. The largest has 63,552
  states.

| Break | What fails |
|---|---|
| `ToldAtResult`, `EndToldAtResult`, `OwedUncounted`, `EndsFirst` | `ReplyIsLast` |
| `GoneFirst` | `SilentIsTrue` |
| `RemovalOwes` | `RemovedOwesNothing` |
| `GoneWaits`, `PassedWaits`, `BoundNeedsLink`, `LimitWaits` | a temporal property: the report never arrives |

- All 527 tests of `caf_sessions` passed.
- `mix format`, the forced compiles in both environments and `mix caf.deps` passed. The new tests were not run against
  the old code.

Two remarks on unit 8h. Its three new tests were not run against the old code. That the mailbox ends an early tool's late
outcome was read, not tested.

## Findings

### new-1. A later turn that ended at a limit left the first one held

The chain's last command ends and begins a turn of the agent's own. That turn ends at a usage limit or with the login
lost. `Stream.Fold` moves no chain for such a turn, so the chain stayed open. The node held the first turn until
another turn closed the chain, the process was gone, or the 4 hours were over.

It was decided to end this in the same unit. The node now tells the held turn with `stopped` and the chain's last reply.
It looks at the latest turn alone, so a turn of another message that ends so counts too: the account is the same.

This holds while nothing on a node goes on by itself after a limit. Once a node heals limits, as the healer does on the
workstation, the chain goes on after one, and the turn must wait for that.
