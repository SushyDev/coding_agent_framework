# F-891 unit 11, edges (a): agents on hosts in the grants' tree

`look`, `transcript`, `message` and `interrupt` of a parent on its delegate on another host ended at `unknown_agent`,
since `Grants` read only the agents of this host. Now the tree has both. The tools still refuse such an agent, but by
its host's name and in words. Part (b) shows these agents in the `Tracker`'s tree.

## What was built

- **`HostSeats.edges/2`** reads the whole tree for `Grants`: the rows of `agents` and the newest start of each name on a
  host (`host_seats`). It is one SQL statement, not a transaction, so an agent that goes from one table to the other is
  never missing. No process is called. The ask for a start wrote the row, so the edge is there before the agent runs,
  and stays after its end.
- **`Sessions.Agents.with_hosts/2`**, pure, is the rule for one entry for each name. An agent here that has not ended
  wins. One that ended gives way to the host's start, unless the name was started here since (the seat's `here`).
- **`Grants`**: a name with two parents has no edge. A check that names it is refused `{:two_parents, name}`, and all
  other checks go on. Before, one such name refused every check of every agent. `on_host/2` says which host an agent is
  on, from the reading that the check used. The reading is one map now, in place of three.
- **The tools.** Each tool of the framework with an `agent` is refused `{:refused, {:on_host, host}}`, in one place before
  the tool's own code (`MCP`'s `of_this_host`). `MCP.text/1` has the words, and an agent gets them as a line after the
  answer, also an agent on a node. The `deny` of `permission:host:<id>` goes on as before. An app's own tools are left
  out, since the framework does not know what their arguments mean.
- **`Mailbox`** refuses `message` and `notify` to such an agent with the same reason, before a row is stored, as long as
  its `hosts:` option says that the agent's mail stays here.
- **The surface** reads as before when no host of the config has a node and the store has no `host_seats` table. That
  is looked up once, at the start. A host that left the config keeps its agents' edges.

No model changed. Nothing here is over time but the two tables, and they are read in one statement. `Team.tla` has the
edges and `HostSeat.tla` has the seat that is taken, ended, and started here since.

## What was measured

One check of `Grants` with 3,000 agents, in a store of its own. 100 of the 300 seats have the name of an agent that
was here too. The figure is the CPU time of the whole VM per check, over 400 checks. The host was busy (a load of about
70), so wall-clock times say little. Two rounds each, in ms:

| | Before | After, no host ever | After, no seats | After, 300 seats |
|---|---|---|---|---|
| The read alone | 4.21, 4.44 | not measured | not measured | 5.90, 6.15 |
| The check, no seats | 5.76, 5.61 | 4.45, 4.92 | 4.87, 5.18 | |
| The check, 300 seats | 5.51, 5.80 | | | 6.42, 6.50 |

So a check costs about 0.8 ms more with 300 seats, and about 1 ms less with no host. A first form, which read the kind
and status of each row, cost 2.6 ms more. An index with all columns of the seats saved 0.1 ms of 0.7, so none was added.

## For 7f-7

- `mail/2` in the surface gives `Mailbox` `home: fn _name -> :here end`. With `HostSeats.home/2` there, the refusal of
  `message` and `notify` ends by itself.
- `of_this_host` in `MCP` has to let through what `HostSeats.Acts` can do by then.

## The breaks

Each guard was taken out, and the named test failed. There were two runs, with five and six breaks, by `bin/run --heavy
-- mix test` on the test files of `Grants`, `HostSeats`, `Agents`, `Mailbox`' hosts, `MCP` and the node. Each had 9
failures in 283 tests, and each failure was of one of these guards. With the guards back, all passed.

| Guard taken out | The test that fails |
|---|---|
| a name with two parents is found | a name with two parents has no edge, and refuses nobody else |
| an ended agent here gives way | the tree has each name once |
| the mail refuses an agent of a host | nothing is stored for an agent on a host that the mail does not reach yet |
| a tool refuses an agent of a host | every tool on an agent on another host is refused by its host's name |
| the surface reads the hosts' starts | a tool call of an agent on a node; an instance reads the hosts' starts only once there were any |
| the climb to the main session stops at a name with two parents | a name with two parents has no edge |
| an agent here that has not ended wins | the tree has each name once |
| a name that started here since is not the host's | an agent that started here after its time on a host stands |
| `notify` too refuses an agent of a host | nothing is stored for an agent on a host |
| the store's table is looked for when no host has a node | an instance reads the hosts' starts only once there were any |
| the answer to a host's permission request goes on | every tool on an agent on another host is refused |

## Findings

### new-1. No order interrupts a turn on a host

What happens: a parent's `interrupt` of its delegate on a host can't be carried out, also once 7f-7 wires the rest.
Why: the orders of the link are a start, a message, a `now` message and an end. An end `now` ends the agent, not its
turn. What I did: `interrupt` is refused `{:on_host, host}` as the others are. What the design should change: an order
kind `interrupt`, checked in a model first. A node of the release before does not know it, so the nodes take that
release first.

### new-2. A main session's start and a move do not say that the name is here

What happens: when a main session, or an agent that a move resumes, takes a name that a host had, the seat stays the
host's. The tree is still right while that agent lives, since one here that has not ended wins. Once it ended, the
host's older start wins again, with that start's parent. Why: only `Delegates` calls `HostSeats.here/2` (unit 7's
new-10 has the move). I read this in the code. What I did: nothing there. What the design should change: each start
here marks the name in the transaction that writes its row. Done, in unit 7's thirteenth commit of 7f.

### new-3. Some parts do not learn that an agent on a host ended

What happens: `Services` (`ended:`), `Ends` and `Waits` ask `Sessions.Agents` whether an agent ended, and that reads
the rows of this host only. An agent on a host never reads as ended there, so a wait that it holds is not canceled at
its end. Why: they were written before agents ran elsewhere. I read this in the code and did not see it happen, since
no agent starts on a host yet. What I did: nothing. What the design should change: these three ask one function that
reads both tables, by the rule of `with_hosts/2`. Done, in the same commit.

### new-4. A late outcome is dropped when its mail is refused

What happens: `MCP.HostCaller` tells a host's agent the outcome of a late call by `Mailbox.notify/4`, and takes each
refusal as "nobody is left to tell". While the mail does not go to hosts, that refusal is `{:on_host, host}`, and the
outcome is marked as told. Before, it was `unknown_agent`, with the same end. Why: it was written for an agent that
left the tree. I read this in the code. What I did: nothing, since no agent starts on a host before 7f-7. What the
design should change: 7f-7 sets `home:` before the first start on a host, and `HostCaller` takes `on_host` as "not
stored".

## Not run

- The four gates, when this was written. The tests of the changed parts passed.
- No model check, since no model changed.
- Nothing with a real host, a real login or a real Claude Code.
