# F-891 unit 11, edges (b): agents on hosts in the `Tracker`'s tree

The tree of `Tracker.agents/2` had only the agents of this host. Now it has the ones on other hosts too, each with
its state as its node told it, and it says when that host is not heard. Part (a) gave `Grants` the same edges.

## What was built

- **`HostSeats.Shown`** reads one row for each name of a host, of its newest start there. `state/3` is the pure rule
  for the state, from the seat and from what the node told of that same start.
- **`HostAgentsSource`** is a source of the `Tracker`, one for each host with a node. Its topic is
  `host_agents:<host>` and its kind is `:host_agents`. It reads the instance's own store and asks no host.
- **`Tracker.Tree`** puts these rows in the tree by the rule that `Grants` has (`Sessions.Agents.with_hosts/2`). Of two
  hosts' rows the one with the higher fence counts. `hosts: false` leaves them out, and `agent_rows/2` uses it: the row
  of a run that ended here keeps its turn when its name is on a host now.
- **`Link.Heard.known/2`** says from a table whether a host is heard: `:heard`, `:removed` or `{:unheard, since}`. The
  table is the instance's, and `Link.Heard` writes it before it tells the event. A row whose process is gone reads
  `{:unheard, nil}`. So no read of the tree waits for a host's process.
- **`Link.Hosts`** tells `{host, {part, :started}}` for each start of a part of a host.
- **The two cues that were missing.** `Delegates` cues `host_agents:<host>` after each commit of its own that changes a
  row there: a start on the host, and a start or a resume here of a name that the host had.
- **The cue without ids.** A process that ends between its commit and its cue loses the cue. So `Delegates` cues every
  row of each host once it starts, and so does each host's `Link`.

The cue of the `Link` comes at its start and not at each hello. Only a process that ends can lose a cue: the cue is
sent in the same process, right after the commit. A link that flaps ends no `Link`, so it makes the `Tracker` read
nothing.

No model changed but for a comment. `TrackerCue.tla` has a write and its cue, a writer that ends between the two, and
the cue of every row at its start. `HostSeat.tla` has the states of the seat, and `Team.tla` has the edges.

## For the app

What `Tracker.agents/2` can answer for an agent on another host, and never did before:

| Field | Value |
|---|---|
| `host` | the host's name |
| `state` | `starting`, `working`, `idle`, `gone`, `unread`, `ended`, `unheard` |
| `host_state` | `%{why, since}`, and `last` too when the state is `unheard`. It is nil for an agent here |

| `state` | `why` |
|---|---|
| `starting` | `new`, `ordered`, or what the start waits for: `quiet`, or the JSON of a list as `["cap", 1, ["a"]]`, `["no_project", name]` or `[step, "refused" or "unknown", words]` |
| `working`, `idle` | nil |
| `gone` | the seat's reason, `gone`, or the node's |
| `unread` | `store_lost`, `given_up`, the seat's doubt as JSON (`["end", reason]`, `["left", tries, reason]`, `["refused", reason]`, `["passed", what]`), or why the start's own end is unknown |
| `ended` | `ended`, `stopped`, `gone`, `removed`, `tree_gone`, `never_ran`, `given_up`, `word`, or why its order was refused |
| `unheard` | the `why` of the state in `last`, which is `starting`, `working` or `idle` |

- `since` is in ms or nil. For `unheard` it is when the host fell silent, and nil when nobody can say.
- An agent on a host has `id: nil`, and all that is read of an agent here is empty for it.
- The kind `:host_agents` is one more of a view (`Tracker.Tree.kinds/0`), and `host_agents:<host>` one more topic.
  Its cue can come with no `ids`: then any row of that host may have changed.
- Each function given to `Link.Hosts` as `notify:` gets `{host, {part, :started}}`. In this repository that is the
  surface's own and the stand-in of `link_hosts_test.exs`. Both take it.
- **A limit.** A host is unheard only 15 s after its cut was noticed, which is at most about 24 s after its last word.
  The 15 s count from the app's start too. Until then an old state looks current. I read this in the code.

## What was measured

One store with 3,000 agents here and 300 seats on one host with 20 turns each, all idle. The figure is the CPU time of
the whole VM. The host was busy (a load of about 99 on 12 cores), so wall-clock times say little. Two rounds, in ms:

| | |
|---|---|
| The source reads all 300 rows | 58.9, 58.7 |
| The same, with the fold of the `Tracker` | 60.6, 64.0 |
| The source reads one row | 0.31, 0.29 |
| The source reads no row | 0.0, 0.001 |
| The tree with no agent on a host | 1.98, 1.90 |
| The tree with 300 agents on a host | 5.2, 3.75 |

So one cue without ids costs about 60 ms of CPU at 300 seats, about 0.2 ms for each seat. It comes once for each start
of `Delegates` or of a host's `Link`. The measurement was made before the last change to `Shown.state/3`, which adds no
read. Its test is not in the branch.

## The breaks

Each guard was taken out, and the named test failed. There were four runs, with eight, nine,
five and two breaks, by `bin/run --heavy -- mix test` on the test files of the changed parts.

| Guard taken out | The test that fails |
|---|---|
| the table is written before the event is told | the table says it with no call, at the latest when the event comes |
| `Link.Hosts` tells each start of a part | a host that spends its budget stays down, and no other sees it |
| a turn is over with its run | a turn is open from the message that went in until a turn names it, or its run is over |
| a start whose end is unknown is `unread` | what nobody can say is unread with its reason, never idle |
| a silent host's agent is `unheard` | an agent on another host is unheard with its last state while its host is |
| a view of rows takes each host's row of the name | a row of an agent goes with each host's row of its name |
| the cue of every row at the start of `Delegates` | a write whose cue was lost with its process is cued by the next one's start |
| the cue of every row at the start of the `Link` | the instance's tree has a node's agent; what a person reads of a link is cued |
| the cue after a start here | a start here cues the row of the host that had the name |
| the cue after a start here that waits | a start that waits at a limit here makes the name one of here |
| the cue after a resume here | a resume here cues the row of the host that had the name, if any had |
| no cue of `links` for the start of another part | what a person reads of a link is cued, and a row on its way is not |
| a name that started here since is not the host's | an agent on another host does not come back from an older host |
| `hosts: false` in the tree | an agent on another host is left out with `hosts: false` |
| a start that waits for its resume is `gone` | a start waits, is ordered, runs, and is over |
| a host that lost its store is `unread` | what nobody can say is unread; the instance's tree has a node's agent |
| a start that was given up is `unread` | what nobody can say is unread with its reason, never idle |
| the higher fence counts | an agent on another host is in the tree once: where it started last |
| the cue after a start on a host | a start on another host cues its row there once it is stored |
| a waiting start does not show the older run's session | what the node said of an older start is not said of the newest |
| `hosts: false` in `agent_rows/2` | the instance's tree has a node's agent |

The first run's break of `Delegates`' start cue failed a test that had four subjects, at another of them. I made four
tests of it. The break of `Shown`'s check of the fence failed no test in the second and third runs. The order of a new
start clears the node's row in the same transaction, so an older run can only show its session and account while the
new start waits. The test asks for that now, and the fourth run had this break again.

## Findings

### new-1. `HostSeats.Moves` sends no cue of every row at its start

What happens: a pass of `Moves` writes a row and then cues it. When its task ends in between, the cue is lost, and the
tree keeps the old state until the next cue of that row. Why: `Moves` has no cue without ids at its start, as
`TrackerCue.tla` asks of each writer that the `Tracker` outlives. I read this in the code. What I did: nothing, since
no start is ordered on a host before 7f-7. What the design should change: `Moves` cues `host_agents:<host>` once
without ids for each host at its start, and after a pass that ended by a raise. It is due with 7f-7.

### new-2. A test of the reports from a host can lose a race

What happens: `host_reports_test.exs`, "rule 6: after `stale` …", failed once in a run of this unit. It compares whole
rows of `messages` before and after. `Mailbox` wrote its first try to deliver (`attempt`, `updated_at`) 12 ms after the
row was first read. Why: the test does not wait for that first try. What I did: nothing, since the test is not of this
unit. What the design should change: the test waits for the first try, or compares the columns that the rule is about.

### new-3. A read of every row asks the store three times for each name

What happens: `Shown.read/3` reads the seat, the node's row and the open turn of each name on their own. Why: it uses
the reads that `HostSeats` and `Sessions.Hosts` have. What I did: I kept it, at 60 ms for each start of a writer. What
the design should change: nothing at 300 seats. One joined statement would be the step at some thousands.

### new-4. Two tests failed once in the gates at a high load

What happens: the first run of the gates had 2 failures in 6,486 tests, at a load of about 160 on 15 cores. In
`node_test.exs`, "a tool call of an agent on a node …", `Sessions.stop/3` was refused `:turn_running`. In
`mcp_delegates_test.exs`, "run_delegate at its timeout …", the call answered this in place of `unknown`:

```
{"ok": {"delegate": "app-unit-one", "status": "failed", "report": "Delegate app-unit-one has no report: its
process is gone while background work it started was still open (wait). Its last reply, which is not a report:

done <uuid>"}}
```

Why: the first test never waited for the end of the agent's first turn before it stopped the agent. The second relies
on no settle within its timeout, which grows with the load. I did not find what settled it. What I did: nothing on
this branch. The first test waits since unit 11b. What the design should change: nothing. The second test is still to
be looked at.

## Not run

- When this was written, the four gates to a green end. The second run, at the branch's last commit, had 6,524 tests and
  0 failures.
- No model check: `TrackerCue.tla` has a new comment and no other change.
- Nothing with a real host, a real login or a real Claude Code.
