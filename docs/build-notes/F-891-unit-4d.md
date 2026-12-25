# F-891 unit 4d: a node runs delegates

The tree of a node starts the parts that hold and read an agent, on its own file. Nothing orders an
agent there yet: the orders over the link are unit 4c, and the hooks' listener is unit 5.

## What was built

- A node also starts `Stream`, `Registry`, `Transcripts` and `Sessions`, on `node.db`. They stand where
  they stand in an instance's tree (`Config.node_parts/0`).
- `Sessions` is the same process in both roles. What it asks of an instance's parts and config is now a
  list of its own, `instance_sessions/3`, and a node's is empty: no `Inlet`, no mail, no waiter hook, no
  sweep, no tidy pass and no copies. Those options were optional before, so `Sessions` did not change.
- A node makes `d/`, where the held programs' sockets are. The tmux server of its home starts with the
  first viewer, as an instance's does.
- At its start a node rebuilds the settings file of each live agent, as an instance does. So a new build's
  rules reach an agent at its next start or resume.
- A login's window on a node stays refused `:no_login`. It was refused because there was no tmux server.
  Now the tree says so itself: a person logs in from a panel, and a node has none.

`Sessions.stop/3` refuses a call with no `press:`, `{:bad, :press}`, for a delegate too. So the node's part
that carries out an end (unit 4c) passes one, though a node has no `Inlet`.

An instance's tree is the same: the same parts in the same order, each with the same options.

## What was tested

Two nodes in one test VM, each with its own home and a stand-in for Claude Code. Each runs a delegate
`d1`, whose row has the same id in both files. One node's tree stops and starts again. Its delegate is
the same process, and reads a message sent before and one sent after. Each message goes in once, and
none reaches the other host's delegate. Neither home gets a `caf.db`.

## Findings

### new-1. A node does not know the instance's permission modes, viewer size or test databases

`permission_modes`, `viewer` and `test_dbs` are keys that only an instance's config takes. A node's
`Sessions` therefore uses the defaults: a delegate starts in `manual`, whatever the instance declares. The
prefix of a project's test databases is missing too. Nothing starts there yet, so nothing is wrong today.
I did nothing about it. Recommendation: the order to start carries what the instance decides for that
agent, its permission mode and its launch variables, and the node keeps no copy of the instance's config.
