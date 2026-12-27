# F-891 unit 8b: the instance makes the calls of agents on other hosts

The instance's side of `HostCall.tla`. The node's side is 8c, so no such call comes yet: the tests play the node.

## What was built

- **`MCP.HostCalls`**, the table `host_calls` in the instance's store. The link's transaction alone writes it. A fact
  `call` makes a row `owed`. The outcome and the order `answer` are one commit. An answer that was refused, or may
  not have been read, leaves the row `mail`, and the outcome goes out as a message.
- **`MCP.HostCaller`**, a part of the instance after `Link.Hosts`, there only when a host has a node. It makes each
  owed call in a process of its own and sends the messages. A step that fails is logged and done again after 5 s.
- **`MCP.call_once/6`**. The call log has a new column `key`, unique for each agent. The row is written before the
  act. A call whose row is there is answered from it, and is never made again.
- **`HostLinks`** sends a fact `call`, and the word on an `answer`, to `HostCalls`. The fence is that of
  `host_agents`. A call for an agent or a fence that nobody ordered makes the link stuck, as any such fact does.
- **`Sessions.Node`** leaves an order `answer` alone. It would have refused it as a kind that it does not know, and
  an `end` behind it would have waited.
- An app's tool with no `place:` is refused `{:no_place, name}` for an agent on a host, and one with `place: :node`
  `{:on_node, name}`. A tool with `commit: true` is refused `{:no_caller_commit, name}` until 8b2. Git is not read
  here for such a call.

The fact is `call`, with the body `{call, tool, args}`. The order is `answer`, with `{call, outcome}`. The id is a uuid
of the node's. A number is refused: the message of a call made here has the key `mcp-call:<number>`.

An outcome over 1,000,000 bytes keeps its `ok`, `refused` or `unknown`. Its value is `{too_large, call}`, in the answer
and in the message.

## What differs from the shape

- **The row of the agent's parent and project needs no function of its own.** `Grants` already gets the tree as a
  function. Once 7f puts an agent on a host into the tree, its calls are decided as any other's. Until then they
  are refused as an unknown agent's.
- **The model's `Said` changed in one line.** An early call whose outcome is in the log is answered with that outcome,
  not with the early answer. Its message is stored already under the same key, so no second one follows.
- **The kinds of tool that a node must refuse are 8c's**, such as `unit_git` `push` and `service_start`. The instance does
  not refuse them by itself.
- **A command's call has no message.** That comes with 8d, which sends the first one.

## What was run

All tests of `caf_sessions`, `caf_mcp` and `caf_surface`: 1,024 passed, 0 failed, 4 excluded by their tags. `bin/check-model HostCall`, one worker: 18 of 18.
Format, both compiles from scratch and `caf.deps` pass. Not run: the other apps' tests and `mix test.real`.

## Findings

### new-1. Calls that waited for the link begin together

An agent whose link is down can be told `later` for two calls, one after the other. Once the link is back both are
owed, and each has a process of its own. They begin in the order they came, but the second may act first: two
messages can arrive the other way round. With the link up the agent has the first answer before it makes the
second call, unless it made both at once.

I built nothing. The design could say that a call told `later` acts only after the earlier ones of its agent that were
told `later`. The node knows which those are, so the fact would name the call before it.

### new-2. The rule for the `setting` commit is not in design.md

I was to write the rule on builds and kinds of fact beside it. This base has no such text. I wrote the rule under "Where
the links stand in the instance's tree", and the other one can go beside it.
