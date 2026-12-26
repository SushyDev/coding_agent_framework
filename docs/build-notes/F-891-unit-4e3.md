# F-891 unit 4e3: end a delegate now, whatever its turn does

The third part of unit 4e, and one that the plan did not have. The model is `StreamLink.tla`, rule 5 and its
step `Kills` (unit 4a). An end `now` must end the process whatever it does. But each way of `Sessions.stop/3`
refused a delegate while a turn ran. The orders, facts and node parts come after it.

## What was built

- **`Sessions.stop(sessions, name, for: :now, press: …)`** sends SIGTERM to the delegate's process by its pid
  and start time. It reads no turn and waits for no row to it. Then it waits for the exit as every stop does.
- A start that was never confirmed is ended too, as `for: :end` does.
- A session that is no delegate is refused `{:not_delegate, role}`.
- **Asked again**, it answers `{:ok, :stopped}` when the row says that no process of it lives. So a node that
  restarts may ask a second time. Each other way still answers `{:refused, {:not_running, status}}`, since
  callers match on it.

It cuts a running turn, and that turn's report is lost. Nothing calls it yet.

## What was run

All with `bin/run --heavy -- mix test`. The code is the one before the rebase, which changed none of it.

| Tests | Code | Result |
|---|---|---|
| `sessions_stop_now_test.exs`, `sessions_headless_test.exs`, `sessions_test.exs` | 404825c5a, without the loop over `:end` and `:move` in one test | 43 tests, 0 failures, 1 excluded |
| `sessions_stop_now_test.exs` | 8b515a816, rules 1 to 3 taken out together | 3 of 3 failed |
| The same | 404825c5a, rules 4 and 5 taken out together | 2 of 4 failed |
| The same | 404825c5a, rule 6 taken out | 1 of 4 failed |

| Rule taken out | What the test then got |
|---|---|
| 1. It reads no turn | `{:refused, {:not_idle, :waiting}}` in the middle of a turn |
| 2. It ends a start that never confirmed | `{:refused, {:not_running, "starting"}}` |
| 3. It is for a delegate alone | `{:refused, {:not_running, "starting"}}`, and not the refusal by role |
| 4. The signal goes by pid and start time | A signal by pid alone ended a process that the row did not name |
| 5. Only `:now` answers the same when asked again | A plain stop answered `{:ok, :stopped}` for an agent that did not run |
| 6. Asked again, it answers the same | `{:refused, {:not_running, "stopped"}}` |

## Not run

- A process that ignores SIGTERM. See new-1.
- A stop `now` while another stop of the same agent waits.

## Findings

### new-1. On a node nothing ends a process that ignores SIGTERM

A stop whose process is alive at its deadline answers `{:unknown, {:no_exit, sent}}`, and the row stays
`stopping`. On the workstation `Recoveries` then ends that process. A node has no `Recoveries`
(`Config.node_parts/0`), so there the process runs on, and the end's outcome is `unknown`. That is true, and
the model allows it. But the agent keeps its worktree and its memory until a person looks.

I built nothing. Recommendation: `Recoveries` runs on a node too, for its ends alone, in the unit that brings
the give-up (unit 7). It must not resume agents there, since only orders make starts on a node.
