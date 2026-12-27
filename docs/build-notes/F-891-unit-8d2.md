# F-891 unit 8d2: `caf-call`, a command that waits for a tool's outcome

An app's script on a host has to make a tool call and wait for it, for example for a landing. A shell has no MCP. This
unit gives it a command, over the kept calls of unit 8d1.

## What was built

- **`MCP.Command`** writes the script `<home>/bin/caf-call` (mode 0700). It is `sh` with `curl`, as `caf-run` is. A node
  writes it before its listener starts.
- **The listener** has two new paths on a node: `POST /call` gives an id, and `POST /call/<tool>?id=<id>&wait=<ms>` makes the
  call or joins it. The body is the arguments. The answer is the outcome, and its status is what the script reads.
- **`MCP.OnNode.take/6`** says where such a call is made, with the same refusals as an agent's own tool call. All of them
  come before anything is stored.
- **The token's file.** `MCP.issue/3` writes `<agent>.header` (mode 0600) beside the agent's MCP config. `curl` reads it,
  so no command line has the token. It stays on disk after the agent's end, as `<agent>.json` does (new-1).
- **The environment.** A start on a node has `CAF_CALL`, the script's path, and `CAF_CALL_HEADER`. An agent that is not on a
  node has neither.
- **An agent's row on a node keeps its branch** (new-1 of 8c2), in a commit of its own. So the commit of a call is the
  branch's, whatever the worktree has checked out.

## What a script reads

| Status | What it says |
|---|---|
| 0 | `ok` |
| 1 | `refused`, also for an id that the node does not know |
| 64 | A wrong command, or no token |
| 69 | `unknown`, or no outcome within `--timeout`. The id is on the standard error |
| 75 | Nothing was made. It may be tried again |

- **The id is known however the script ends.** It comes from the node before the call is made. After 5 s with no outcome
  the script names it on the standard error.
- **75 is said only when it is known.** Once an ask may have been stored, or the caller gave the id, the end is 69.
- **A refusal may come too late.** A run can end, or a commit become unreadable, between two asks. The node then looks
  whether it has the call, before it refuses the second ask.
- **A tool that is made on the node** is refused `not_by_command`. That is about where the call is recorded, not about
  rights. No row keeps its outcome under the caller's id, so a second ask would act twice.
- **An empty `--id`** is a wrong command. A new call in its place could act twice. So is an empty standard input after `-`:
  a pipe that failed is not a call with no arguments.

## Checked

- All of `caf_mcp` and the surface's `node_test.exs`: 275 tests passed. The script's tests run the real script against a real
  listener. They passed on Linux, and on macOS in a run of their own.
- All of `caf_sessions` passed one commit earlier. Nothing in that app changed after it.
- `mix format`, the compile in both environments and `mix caf.deps` passed. No spec changed. The other apps' tests were
  not run.

## Findings

### new-1. The token of an agent that ended still works, with the agent's rights

What happened: only a new token of the same agent replaces its row in `mcp_tokens`, and nothing removes it or its files.
`Sessions.Agents.holds?/1` keeps an ended agent in the tree of rights. So the listener takes that token, on the workstation
as on a node. It was read in the code, not tested. It is older than this unit, which adds the second file. What I did:
nothing. It is F-988.
