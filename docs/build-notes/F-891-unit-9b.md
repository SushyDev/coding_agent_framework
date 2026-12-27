# F-891 unit 9b: a node tells its agents' requests and gives the answers

The node's half of `HostPrompt.tla`, for headless agents. It stands on 9a, the instance's half.

## What was built

- **`Prompts.Node`**, one process on a node. It reads the folds of `Stream` and the orders `decide`. It writes two
  tables in the node's store, each in one commit with the facts that tell it:
  - `node_asked`: the requests that the instance was told of and that still wait;
  - `node_decides`: the answers that were taken, `marked` or `over`.
- **The fact `asked`**, once for each `can_use_tool` request, with the tool and its input as JSON text. The text is cut at
  16 KB, and `cut` says so.
- **The fact `over`**, once, when the request waits no more. That is also so when the process ended, or when its
  session is followed no more (9a's new-5).
- **An answer**, in this order: the look and the mark in one transaction, then the line through `Stream.answer/5`, then
  the outcome from the log. `answered` is `done`, `canceled` is `refused`, `lost` is `unknown`.
- **`Sessions.Node`** leaves `decide` to it, as it leaves `answer` to `MCP.NodeCaller`. So an answer never waits behind a
  message in the agent's line.

## The model

The model had one step that marked an answer and handed it over. The code has two, with a crash possible between them.
So the step is split into `Mark` and `Put`, and a node that starts again puts in what it marked. A new break,
`MarkIsHanded`, takes the mark for the act.

| Configuration | Result |
| --- | --- |
| `HostPrompt_GiveUp`, `HostPrompt_Hang` | pass, 130,857 distinct states each, depth 31 |
| `HostPrompt_Repeat` | passes, 99,612 distinct states, depth 31 |
| `slow/HostPrompt_CrashGiveUp` | passes, 392,571 distinct states, depth 33 |
| the 12 breaks | each fails, as it must |

After these runs only comments changed.

## What was chosen

- **An end `now` ahead of the answer refuses it too.** An ordered end `now` leaves the agent's fence as it is. So the
  answer's fence does not show that the agent is ending.
- **An end `after_messages` refuses nothing.** It waits for the turn, and the turn waits for the answer.
- **An end that is stored after the mark refuses nothing.** The log says whether the process read the answer first.
- **`Stream`'s own mark decides whether an answer was given.** It marks the request before it writes the line. A request that
  is still `held` never had its answer, so a restart gives it. No second mark is kept.
- **A request is named `<session>:<id>`, with Claude Code's own id.** The instance opens no request twice. So a name that comes
  again, from a node whose store was lost, would show nothing, and its agent would wait for ever. How Claude Code makes
  its id is not known: no recorded line has one, and its program does not show it. With the session in front the name
  needs only what `Stream` needs already, that the id is used once in a session. **For 9c:** the id of an `Intake` hold is a
  number of the node's store, so it must not be the name.
- **The instance closes the open rows of given-up agents** when another request of that host is written. They were hidden
  before, and never went.
- **No log line has an input.** A step that failed is logged with the session, or with the order's number and agent.

## Which release runs where first

The instance, with 9a, before a node with this unit. An older instance does not know `asked` and `over`: it refuses the
fact, and that host's link is stuck. The two tables are new, so a node that goes back to the build before leaves them
unread. That build refuses a `decide` as an unknown kind, and the prompt reads `stale`.

## What was run

- `prompts_node_test`, `node_test` and `surface_test` together: 141 tests, one failed. That test expected a cut at the wrong
  byte. With the test mended it passed, in a run with four of the breaks below, none of which touches it.
- `node_test` has the real pair: an instance, a node, the link's lines and a stand-in agent. The agent asks, a person
  allows at the instance, the agent goes on, and the prompt is answered.
- **Breaks.** Each of these was made in the code, and its test was seen to fail:
  1. an answer is taken though the agent has an end `now`;
  2. an end `now` that is ahead of the answer is not seen;
  3. an end `after_messages` refuses the answer;
  4. an answer for another run of the agent is taken;
  5. an answer that was marked before a restart is not given;
  6. an answer is given again though the request has it;
  7. a request whose process ended and said nothing makes the answer `refused`;
  8. a session that is followed no more leaves its requests open;
  9. a settled answer's row is never dropped;
  10. the cut falls inside a character;
  11. a step that failed is not tried again;
  12. `Sessions.Node` takes `decide` too;
  13. a request is named by Claude Code's id alone;
  14. the open row of a given-up agent is not closed.
- After the name of a request got its session, and with the closing of those rows, `prompts_node_test`, `prompts_hosts_test`
  and `node_test` passed: 63 tests. Breaks 13 and 14 came after that, in one run: 5 of 16 tests failed.
- **Unit 9a's gates**, on `8b235c556`: gates 1 to 3 passed each time, and the full suite was red twice, each time on tests that
  unit 9a does not touch. The first run failed 1 of 6123 tests, `RunningHoldsRoom` in `jobs_test.exs`: the test killed a job's
  wrapper before its command ignored the hang-up (F-989). The second failed 2 of 6155, in `mcp_node_calls_test.exs`
  and `heavy_turn_test.exs`: both raced with a loaded host (F-991).

Not run: `mix test.real`. No agent of the real Claude Code asked on a node.

## Findings

### new-1. Each cue of `Stream` decodes the folds that changed

What happened: `Prompts.Node` decodes the whole fold of each session that a cue names, beside `Sessions.Node`, which does
the same. Why: the requests are inside the fold. What I did: it reads only the rows of the cue, and all rows at its start
and after a failed step. The cost was not measured. What the design should change: the look that asks first which streams
changed (unit 4e's follow-up) could serve both readers.

### new-2. An interactive agent on a host still asks nobody here

What happened: this unit tells the requests in a headless agent's log. A `PermissionRequest` hook on a node is held by its
`Intake`, and nothing tells it. Why: that is 9c, with the one-time grant. What I did: the model's header says that its code
does not exist yet. What the design should change: nothing before 9c.
