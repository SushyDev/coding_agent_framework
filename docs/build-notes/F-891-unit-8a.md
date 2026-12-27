# F-891 unit 8a: a tool says where it runs

The first part of unit 8, caf's and the app's tools for an agent on another host.

## What was built

- `Extension.check/3` takes three more keys on a tool.
- `place:` is `:node` or `:instance`. Any other value is refused `{:extension, name, {:place, tool}}`. A tool
  without the key is taken, and its `place` is nil. There is no default. A later release refuses it.
- `moment: true` marks a call that must not act late. Any value but true and false is refused
  `{:moment, tool}`. Without the key a call may come late.
- With `place: :node`, `later` is refused, since a node has no mail. So is `moment: true`, since no such call waits
  for the link.
- `commit: true` gives the tool the commit that the caller's branch is at, as the argument `caller_commit`. A schema
  that names `caller_commit` is refused `{:commit, tool}`, and so is any value but true and false. What the agent
  sends under that name is dropped.
- `UnitGit.commit/2` reads it: the branch of the agent's row, or the checkout's `HEAD` for a main session, whose
  row names no branch. With no repository, no commit yet or no such branch the tool gets nil, and decides. A git
  that fails or times out is the call's answer, `{:caller_commit, why}`, and the tool does not run.
- `commit: true` is taken with `place: :node` too. It means the same there, so a tool that runs on the
  node acts on one commit while the agent's branch goes on.
- The framework's own `records` tool says `place: :instance`.

Nothing reads `place` and `moment` yet: no agent on another host can call a tool. Unit 8b reads them, and refuses
such an agent's call of a tool that names no place. `commit` works
for the agents on this host now. A tool without it costs no git call.

## What an app does

1. It takes this release. Before it, the check refuses `place` as an unknown key.
2. It gives each of its tools a `place:`, `moment: true` where a late call would do harm, and `commit: true` where it
   acts on the caller's branch. Such a tool then takes the commit from `caller_commit`.
3. Only then does it take the release that requires `place:` (unit 8e).

| The tool | Its place |
|---|---|
| Reads or writes the caller's worktree, or runs a program there | `:node` |
| Reads the app's tables, the tree or the mail, lands, or pushes | `:instance` |
| Does both | Two tools, or `:instance` with the content as an argument |

## What was run

The tests of `caf_grants` and `caf_unit_git`, `mcp_extensions_test.exs` and `mcp_test.exs` of `caf_mcp`, and
`records_test.exs` of `caf_records`: 125 passed, 0 failed. Format, both compiles and `caf.deps` pass. Not run: the
other apps' tests and `mix test.real`. No model changed.

## Findings

None.
