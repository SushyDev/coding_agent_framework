# F-891 unit 8c2: a node serves its agents' tools

On top of 8c. An agent on another host now has the framework's tools. Its calls go to its own node.

## What was built

- **The listener.** A node starts `MCP` and its HTTP listener, before the part that makes starts. `MCP` keeps its tokens
  and its call log in the node's one file (`db:`). A node's config needs `ports.mcp`, and takes `extensions` and `margin`.
- **The token.** `Sessions.Node` asks `mcp:` for the agent's MCP config just before each start. `MCP.issue/3` takes
  `start:`, the key of that start. The same start gets the same token, since a start can be made twice.
- **`MCP.OnNode`** says where each call is made. `where/4` is a pure function: here, refused by name, or at the instance.
  `MCP.Plug` takes it as `call:`.
- **A tool with `place: :node`** runs through the node's own `MCP`. So it has the timeout, the scope's check, the row
  before the act and `cut` after a restart, as on the workstation.
- **`commit: true`.** The node reads the commit as the call comes, and the fact has it. With no commit the call is
  refused `{:caller_commit, :none}`, and nothing is stored.
- **The operator's tools** are refused `:operator_only` at the node, before anything is stored. `login_send` has a
  login's code. The call log masks it, but the rows and the fact of a call would have kept it.
- **The texts** of `later`, `link_down` and `not_on_this_host`, as the shape has them.
- **`NodeCaller` reads the link's state itself**: at each event, at each call, and before it says that the link is down
  for long. A part is known to the link only once its start returned. So a change in between was told to nobody, and
  each call would have heard "no link" until the next change.

## What was measured

Nothing. A call adds one read of the link's state and one commit on the node.

## What I ran into

The first call over a real link was answered with HTTP 500. `MCP.Plug` reads an outcome as a tuple, and the instance's comes
as JSON. `OnNode` makes the tuple again. The tests of 8c could not see it, as they play the connection.

## What is not there yet

- An agent on a host is in no tree of the instance until 7f. So each call that reaches the instance is refused
  `unknown_agent`. The test over a real link reads that answer.
- `place: nil` is refused `{:no_place, name}` at the node. The app gives each tool its place (8a).

## Findings

### new-1. The commit of a call is the worktree's, not the branch's

What happened: the row of an agent on a node names no branch, since a start's order does not put it there. Why it
matters: `UnitGit.commit/2` then reads `HEAD`. An agent that checked out something else sends that commit. The instance
finds that its branch does not have it, and refuses the call, `commit_not_here`. Nothing wrong acts. What I did:
nothing. What the design should change: the start's row on a node keeps the branch, which its order has.

## Checked

All tests of caf_mcp, caf_sessions, caf_recoveries and caf_surface: 1199 passed. No spec changed.
After the operator's tools were refused at the node: all of caf_mcp and the surface's node_test.exs, 250 passed.
