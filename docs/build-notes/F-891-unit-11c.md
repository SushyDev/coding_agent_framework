# F-891 unit 11c: an agent on a host reads no agent on a host

An agent on a host makes its calls at the instance. The outcome of such a call is stored on both sides until the agent
has it (`HostCall.tla`). What is read over the link is stored nowhere (`LinkRead.tla`). A `look` from a host at an agent
on a host would break the second rule. This is the finding new-1 of unit 11b.

## What was built

- **The refusal.** `look` and `transcript` of an agent on a host, called by an agent on a host, answer
  `{:refused, {:read_from_host, host}}`. It holds for the caller itself, and for a neighbor on its host too. `MCP.text/1`
  has the words: ask your parent, and your own transcript is a file on your host.
- **How it knows the caller.** Only `HostCaller` makes a call with a key, and only for an agent on a host. So the refusal
  does not ask the tree where the caller is.
- **Removed: `not_kept`.** Unit 11b answered it to a call that was asked again under its id. Only calls with a key are
  asked again, and none of them reads a host any more.
- **Removed: the host's words on a node's endpoint** (`MCP.Plug`'s `words:`). No agent there gets an answer that they are
  for. The instance's endpoint keeps them.
- **A test of unit 11b** could fail, and has a commit of its own. It wrote the agent's seat after the last cue of its
  host, so the tree did not always read it. It writes the seat first now.

## What was run

- **Tests** of the changed parts, `mcp_host_reads_test`, `mcp_test`, `mcp_host_calls_test`, `host_reads_test` and
  `node_test`: 166 tests, 0 failures.
- **`node_test`** makes the calls of an agent on a node over a real link. It reads the outcome that the node keeps for a
  call by the command, the five in `mcp_calls`, and those that `host_calls` still has. Each is only the refusal.
- **The guard taken out**: "an agent on a host reads no agent on a host, nor itself, and no host is asked" failed, and so
  did "an agent on a node reads none on a host, and both stores hold only the refusal".
- **Not run**: a model check, since no model changed, and, when this was written, the four gates.

## Findings

None.
