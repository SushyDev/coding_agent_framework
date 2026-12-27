# F-891 unit 9c: no hook waits for a person on a node

A node cannot ask a person what a hook asks. So a hook that only a person answers is no longer held there.

## What was wrong

`Intake` held three kinds of hooks for a person, on a node too. Nobody read them there: `Prompts` and `Refusals` are no
parts of a node. Each would have stopped its agent until the deadline, 570 s. This was read in the code. No agent was seen to
wait.

## What was built

With `closed: true`, which only a node sets:

| Hook | Now | Its row |
|---|---|---|
| `PermissionDenied`, the classifier's denial | Stored, and answered empty at once. The denial stands | `hold` nil, actor `nobody` |
| `PermissionRequest` | Stored, and answered empty at once. Claude Code goes on without the hook | `hold` nil, actor `nobody` |
| `Stop`, when the app's rule blocks at the cap | The turn ends at once, as it would at the deadline | `hold` `passed`, actor `nobody` |

- **The row says that nobody was asked.** A row with no `hold` was never held, and `nobody` says why. `Intake.answer/4` refuses it.
- **The instance is as before.** There the first two are held, and the cap is a person's prompt.
- **Where a denial is seen:** in the agent's transcript, whose line carries the denial. No prompt and no refusal row tells of
  it at the instance.

## Every hook that can hold, on a node

| Hook | Who answers it there | At its deadline |
|---|---|---|
| `PreToolUse` | The app's rules, on the node (`NodeRules`) | 5 s: a deny |
| `PostToolUse` | The app's `post_tool_use`, and `Sessions.Node` with a `now` message | 5 s: an empty answer |
| `SessionStart` | The app's `session_start`. Without one it is not held | 5 s: an empty answer |
| `Stop` | The app's `stop`. Without one it is not held | 570 s: the turn ends |
| `Stop` at the cap | Nobody. No longer held | – |
| `Stop` under a pause (`Intake.pause/4`) | Whoever lifts the pause. No part of the framework sets one, on a node or here | 570 s: the turn ends |
| `PermissionRequest` | Nobody. No longer held | – |
| `PermissionDenied` | Nobody. No longer held | – |
| The waiter, a main session's second `Stop` hook | `Mailbox`, which is no part of a node. A node starts no main session, so none comes before unit 17 | 7,080 s |

An app's `stop` that never answers holds a turn for 570 s, here as on a node.

## What was run

- `mix test --warnings-as-errors apps/caf_intake/test apps/caf_surface/test/node_test.exs`: 291 tests, 0 failures.
- The four gates, before the rebase onto unit 10: 6149 tests, 0 failures, 157 excluded. They ran on a macOS host. The
  tests that need systemd or Linux's `/proc` were left out there.
- With both rules taken out, the closed tests, `intake_test.exs` and `node_test.exs`: 3 of 101 failed, the three new ones.

| New test | What it shows |
|---|---|
| `intake_closed_test.exs`, "no hook waits for a person" | A node's `Intake` answers both hooks empty, and their rows say `nobody` |
| `intake_closed_test.exs`, "a Stop at the cap ends the turn" | The second block in a row, at a cap of 2, passes and is no prompt |
| `node_test.exs`, "a hook that only a person answers" | A whole node stores both, and a whole instance holds both |

The two specs changed in their headers only.

## What waits

**The one-time allow of a denied call, for a headless agent in mode `auto`.** Neither model nor code is written. No app starts
such an agent today. Headless agents run in `manual`, where each request is a `can_use_tool` (9b). Its shape:

1. The node holds the denial again and tells it, named `<session>:<tool_use_id>`, never by the number of the hold.
2. A person's allow crosses as an order. In one transaction the node stores the grant (`Intake.Once`) and settles the order.
3. The agent gets the message "repeat the exact call now". The grant's window starts when that message is delivered.
4. The outcome is `ran`, `expired_unused` or `unknown`. The model is `AllowOnce.tla`'s, with a crash of the node, a give-up
   and a late order.
5. An allow that comes after the hold has ended is refused, and reads `stale`. The person reads that the agent went on
   without the call.

It rests on one answer, which 9a's new-2 measures. In `claude -p`, mode `auto`, with the real classifier: does a refused call run
when it is repeated under a `PreToolUse` `allow`? It does if its line has no `toolDenialKind` of the classifier's, for
`Bash` and for an MCP tool. If it does not run, this part falls away.

**The `PermissionRequest` hook of an interactive agent** goes with unit 12, model and code. Until then no agent on a host has
that dialog. Its rules are decided: "sent", "stale" only when the call's own line contradicts, and "answer it on the
agent's screen" after a restart of the node. Unit 12 must let the node hold this hook again.

## Findings

### new-1. Whether a headless session posts `PermissionRequest` is not known

What happened: a headless agent asks by `can_use_tool`. Whether Claude Code also posts the hook then is not recorded in this
repository; F-189's new-2 left it open. Why it matters: on the instance the hook is held for 570 s, and the same request
would be two prompts. What I did: a node answers the hook at once, so it does not matter there. What the design should
change: nothing for a node. The next real run of a headless agent could read whether `Intake` has such a row.
