# F-891 unit 8h: a removed host's tool calls are over

A person removes a host that does not come back. Its agents' calls were still tried here, every 5 s and for ever,
since the link of such a host takes no write.

## What was built

- **`HostCalls.removed/2`** sets each row of the host to `told`, in the removal's own commit. A row with no outcome
  gets `unknown`, `removed`. A host that comes back and tells the id again reads that, and no second call is made.
- **`Removals.remove/3` takes `calls:`**, the function that does so. It is required, so nobody can forget it.
  `caf_host_seats` does not depend on `caf_mcp`, so the app gives it `&HostCalls.removed/2`.
- **`HostCaller` reads the row again** before it asks for a commit, before the call, and after a write that failed. So
  a call that waited is not made, and one that is over is not tried again.
- **The reader has no extra check for a removed host.** All its rows are `told`, and the link stores no new ones.
- **The model:** rule 11 of `HostCall.tla`, the invariant `RemovedOwesNothing`, two configurations and one break.

## What I ran into

**A removal raised when an `answer` was open.** `HostSeats.removed/3` gives each open order to `Sessions.Hosts`, which has
no clause for that kind. So the host could not be removed at all. `Removals` now keeps those orders from it. The
person still reads them in the list of what is closed.

## What is not there yet

- Nothing in the app's tree calls `Removals.remove/3` yet. Whoever wires it gives `calls: &MCP.HostCalls.removed/2`.
- A call that began just before the removal goes on to its end. An early tool's outcome is still a message then. The
  mailbox ends it, as it does each message to an agent there.

## Checked

`bin/check-model HostCall`: 21 of 21 configurations as expected. All tests of `caf_mcp` (201) and of `caf_host_seats` (104),
and `mailbox_removed_test.exs` (4) passed. After the last change, in tests alone, `caf_host_seats` and
`mcp_host_calls_test.exs` ran again.

## Findings

None.
