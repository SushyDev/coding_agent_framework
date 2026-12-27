# F-891 unit 8a: a tool says where it runs

The first part of unit 8, caf's and the app's tools for an agent on another host.

## What was built

- `Extension.check/3` takes two more keys on a tool.
- `place:` is `:node` or `:instance`. Any other value is refused `{:extension, name, {:place, tool}}`. A tool
  without the key is taken, and its `place` is nil. There is no default. A later release refuses it.
- `moment: true` marks a call that must not act late. Any value but true and false is refused
  `{:moment, tool}`. Without the key a call may come late.
- With `place: :node`, `later` is refused, since a node has no mail. So is `moment: true`, since no such call waits
  for the link.
- The framework's own `records` tool says `place: :instance`.

Nothing reads the two keys yet: no agent on another host can call a tool. Unit 8b reads them, and refuses
such an agent's call of a tool that names no place. For the agents on this host nothing changes.

## What an app does

1. It takes this release. Before it, the check refuses `place` as an unknown key.
2. It gives each of its tools a `place:`, and `moment: true` where a late call would do harm.
3. Only then does it take the release that requires `place:` (unit 8e).

| The tool | Its place |
|---|---|
| Reads or writes the caller's worktree, or runs a program there | `:node` |
| Reads the app's tables, the tree or the mail, lands, or pushes | `:instance` |
| Does both | Two tools, or `:instance` with the content as an argument |

## What was run

The tests of `caf_grants`, `records_test.exs` of `caf_records` and `mcp_extensions_test.exs` of `caf_mcp`: 57 passed,
0 failed. Format, both compiles and `caf.deps` pass. Not run: the other apps' tests and `mix test.real`. No
model changed.

## Findings

None.
