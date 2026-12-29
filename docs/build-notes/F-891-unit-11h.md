# F-891 unit 11h: an interrupt between a real node and a real instance

Unit 11g's tests play the node. This unit adds one test in `node_test.exs` that plays neither side. Only Claude Code
is a stand-in, and the test writes the lines that Claude Code would write after an interrupt.

## What the test covers

1. With no turn open, `interrupt` is refused `no_turn`.
2. A person interrupts an open turn. The agent takes the line right after its message, and the call answers that the
   turn was stopped.
3. In the next turn nothing answers within the call's 5 s, so the call says `late`, and `look` says the same. Then the
   agent stops, and `look` has the outcome and its words.
4. With the node gone, `interrupt` is refused `host_cut`. No order and no row in `Acts` is stored for it.

The test writes the order of each message itself, and does not send it through `Mailbox`. It also writes the `init` of
each later turn: Claude Code writes one for each turn, and the stand-in one for each process. Without that line the
node refused the interrupt with `turn_ended`.

No code of the interrupt had to change. One doc was wrong: `Operator.interrupt/2` named a `look/2` that `Operator` does not
have. It now names `MCP.operate/3` with `look`.

## What was run

- The test folders of `caf_mcp` and `caf_surface`: 263 and 401 passed, 0 failures, 2 excluded.
- Both forced compiles with `--warnings-as-errors` and `mix caf.deps` passed after the rebase onto main. The later
  changes were compiled in both environments too.
- Three runs before failed in the new test alone, each by a mistake in the test: the missing `init`, a wrong pattern
  for the row of `Stream`, and the `look/2` that does not exist.

**Not run:** the full suite, and a model check, since no protocol changed. No break was made for this test.

## What is left of unit 11

**11j, the panel's age of a host: closed, nothing is missing.** `host_links/1` has `heard` with its `state` and `since`.
A row of the tree for an agent on a silent host has `host_state` with `since` and `last`. A prompt has `unheard`. A
refused read has `{:host_off, host, since}`.

**11i, the log of a run on a host: planned, not built.** Nothing in the framework needs it today. The
app may rather hand the log over itself when it attaches a proof. That would also hold while the
host is off.

What there is now:

- The framework keeps no log of a heavy run on the agent's own host. The command becomes the wrapper's process, and
  its output goes to the agent's Bash call.
- For a run that the pool sent to another host, the node has `run-logs/<run>/<job>.log`. It feeds the wrapper, and goes
  once the node sees that the wrapper is gone.
- So the log that a proof names is the app's own file, and only the app knows where it is.

The plan, as agreed:

- **The run's id.** The wrapper gives the command one more variable, `CAF_RUN_ID`, so that the app can name its file
  by it.
- **Config of a node.** `run_logs:` is a folder. `run_log:` is a function of the agent, its worktree and the run, which
  answers `{:ok, path}` or `{:refused, :no_log}`. The node reads only a regular file inside that folder, links
  followed. Without the config the answer is `{:refused, :no_run_logs}`.
- **The question** is a read kind of its own, `run_log`, with the agent, its fence, the run, and `from` or `last`. No
  question, answer or refusal has a path.
- **Whose run it is** says the node's row in `node_runs`: it must have that agent and that fence, else
  `{:refused, :unknown_run}`. The right of the asker is checked on the instance first, as for `transcript`.
- **Bounds** are those of a transcript's raw bytes: 16 KiB and one more byte a part, 5 s, in the same two places.
- **Once the file is gone** the answer is `{:refused, :log_gone}`. A row that is over goes after 7 days, and then the
  run is `unknown_run`.
- **One call for both kinds of agent**, `CodingAgentFramework.run_log/4`, also for one on the instance's own host. It
  needs a row there that names the agent of a run. Whether there is one was not checked.
- An older node answers `other_release`. There is no new table or column, and neither side stores or logs what was
  read.

## Findings

None.
