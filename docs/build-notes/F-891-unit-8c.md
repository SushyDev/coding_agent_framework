# F-891 unit 8c: the node carries a call and its answer

On top of 8b2. It is the node's half of `HostCall.tla`: from the agent's connection to the fact `call`, and from the
order `answer` back to the connection. The tests play the link, the instance and the connections.

## What was built

- **`MCP.NodeCalls`**: two tables of the node's store. `node_calls` has the calls with no outcome yet, `open` or
  `later`. `node_answers` has the orders `answer`, `writing` or `settled`, until their order is gone.
- **`MCP.NodeCaller`**: one process that knows who waits. `call/3` runs in the request's own process, since only that one
  can write to the connection.
- **`after`** names the agent's calls that are `later` still. `run_delegate` is left out, by a list in `NodeCalls` of the
  tools whose answer waits for another agent's work.
- **The link is down.** After 15 s each call that waits is told `later`, and a new one is told so at once. A call with
  `when_down: :refuse` is refused `{:link_down, since}`, and is not stored.
- **A request that is over says so**, `{:left, pid}`, even when its write raised. Its process may live on with the
  connection, so its end alone does not tell.
- **A write that failed is owed.** It goes first in the next write of any kind, in the same commit. So a later call can't
  miss an earlier one in its `after`.

## What differs from the shape

- **It is two units.** This half is about 730 lines with its tests. The listener, the token, the tools with
  `place: :node`, the refusals by name and the texts are 8c2. Until then nothing calls `NodeCaller`.
- **An agent can hear `later` before its row says so**, in one case: the store or the link refused that write. The model
  has the row first. The write is owed then, and a restart makes the row `later` as well. The outcome comes as a message
  either way.
- **An answer that can't be marked `writing` is not written.** The agent hears `later`, and the order is refused.

## What is not there yet

- A row of `node_calls` whose answer never comes stays in the store: its agent was given up, or its host was removed.
  The unit that sweeps old rows of the stores should remove them.
- The wiring into the node's tree, and with it any test over a real link.
- The removal's part of 8b2, which waits for the removal.

## Checked

All tests of `caf_mcp`: 198 passed, 9 of them new. `bin/check-model HostCall`: 18 of 18 configurations as expected. In
the spec its comment alone changed.

## Findings

None.
