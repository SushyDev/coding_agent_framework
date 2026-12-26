# F-891 unit 4f3: what an instance keeps of an agent on another host

The third part of unit 4f. A node tells the instance of its agents in facts. This unit has the three tables they
go into, and the functions that the link calls to write them. Nothing calls these yet: the wiring comes later.

## The models

- **`HostAgents.tla`** is new. It has the agent's row, the outcomes of its starts and of its last end, and its
  turns. Its invariant `LivesIsShown` says that a process that lives, of any run and under any fence, is in sight.
- **`PassedOver.tla`** has the link and the mail as two writers now (rule 7). The link stores its last word on a
  message, and an order for that message clears it. The mail reads the word in a step of its own, and hands on
  no message whose word is `late`. The property `LateLeavesMail` says that such a message leaves the mail. The
  model also has a step that loses the node's store (rule 8).

## What was built

- **`Sessions.Hosts`** has the tables `host_agents`, `host_turns` and `host_messages`.
  - `apply_fact/4` writes what a fact changes, and `lost/3` what a node's new store does.
  - `orders/3` runs inside `Link.write/2`. A start brings the agent's fence, and a message loses its old word, in
    the commit that stores the order.
  - `fence/4` moves the fence for a give-up.
- **The state comes from `agent` facts alone.** How the last start and the last end went stands beside it.
- **No row has the number of its fact.** The plan of unit 4 had one. It is not needed: the row and the link's
  cursor are one commit, so a fact changes a row once. A test makes the write of the cursor fail: no row changed.
  Then it lets the write pass, and each fact was applied once.
- **An `agent` or `gone` fact names its `run`**, by the key of the order that began it.
- **The cue is `host_agents:<host>`**, its `ids` the names. It is not `sessions:<host>`: an app reads the `ids` of
  that one as ids of rows in `agents`.
- **No read walks a whole table.** Each reads by host and agent, or by message, and has an index. A test asks
  SQLite for its plan.

## What `orders/3` refuses

It looks in the transaction that stores the order, so a fact that came since the caller's own read counts.

| Order | Refused with |
|---|---|
| A message, or a start's first message, whose word is `late` or `done` on any host | `{:went_in, message, host}` |
| A start or a message under an older fence. The node may still run the agent that was given up | `{:old_fence, now}` |
| A message or an end for an agent that no start was ordered for | `{:not_ordered, agent, fence}` |

An end under an older fence goes out: that is the end of the run that was given up.

## A process that a lost store left behind

A node with a new store knows nothing of a process that the old one started. So a lost store writes an end that
is `unknown`, with the reason `store_lost`, beside `lost`. It stays through all that says nothing of that process:

- a give-up, which moves the fence and clears `lost`;
- the node's refusal of the end that goes out, since it has no row of the agent;
- a start that is refused, because the old process still answers under the agent's name;
- an end that is `done` for the row of such a start, or its `gone`.

Only a start that is `done` clears it: `Holder` refuses a start while a process answers under that name.
If the old process ends by itself, the row reads `unknown` until the next start there.

## What the instance reads where something is missing

| What | Read as |
|---|---|
| An `agent` fact with no `run`, from an older build of a node | A run that may still live, whatever was told gone before. So a lost store shows the agent as lost, which may be too much and never too little |
| A fact of an agent or a fence that no order was written for | Refused. The link is stuck in sight, and the fact stays at the node |
| A kind of fact that is not known, or a body out of shape | The same |
| A turn that is told again | The turn that is there already. Its id stays the same |

## When a row may go

Nothing removes a row yet. The rule for the part that will:

| Table | A row may go when |
|---|---|
| `host_turns` | `Delegates` stored its report for the parent, or wrote down that nobody is to get it, and the agent's run was told gone. **A report that nobody read is never removed** |
| `host_messages` | `Mailbox` acted on its word, the message is no longer in the mail, and the agent's run was told gone. A `late` fact that comes after that writes the row again |
| `host_agents` | The agent's own record is closed, its run was told gone, no order for it is open, its turns are gone, and its last end is not `unknown` |

A host that leaves the config keeps its rows: a report there may be unread.

## What is stored and not acted on yet

- The word on a message. `Mailbox` does not read it, so a `refused` message does not go back to the mail, and a
  `late` one does not leave it. That is a unit of its own, before unit 7's part for worktrees.
- The turns and their reports. No parent gets one.
- `lost`, `end_outcome` and `start_outcome`. No page shows them. After an end that is `unknown` the process may
  still run on that host, and the text must say so.
- The end that goes out after a lost store is an order like any other, and is carried out.

## What was run

`bin/run --heavy -- mix test --warnings-as-errors` with `hosts_test.exs`, `facts_test.exs`, `orders_test.exs` and
`node_test.exs` of `caf_sessions`: 84 passed, 0 failed. The run before it had one failure, in `facts_test.exs`: the
test did not know yet that a new run is told by an `agent` fact before its `gone`.

`bin/check-model HostAgents`: 17 of 17 configurations as intended. The 13 breaks each violate a property.

| Design | Distinct states | Depth |
|---|---|---|
| `HostAgents_Again` | 105,873 | 32 |
| `HostAgents_GivenUp` | 231,107 | 33 |
| `HostAgents_Left` | 64,448 | 30 |
| `HostAgents_Lost` | 243,359 | 33 |

`bin/check-model PassedOver`: 17 of 17 configurations as intended. The 14 breaks each violate a property.

| Design | Distinct states | Depth |
|---|---|---|
| `PassedOver_Again` | 12,369 | 33 |
| `PassedOver_Lost` | 4,394 | 29 |
| `PassedOver_Next` | 44,512 | 30 |

The run before it failed in `PassedOver_Lost`: a message went into one session twice. The fault was in the spec. A
text goes in, the node loses its store, a person sends the message again, and the process ends with the second line
claimed. `Stream` and `Stream.tla` look in the transcript at an exit, find the text and call it delivered. `PassedOver.tla`
did not look there, and before the step that loses the store it made no difference. It looks there now, and the
break `LogOnly` takes that out.

**Each rule taken out of the code.** `hosts_test.exs` ran with several rules out at once, so a test may fail for more
than one of them. The first two runs were before the rules on a lost store's process and on a message that went
in, when the file had 25 tests. For each rule, a test that failed in its run:

| Run | Taken out | Failed |
|---|---|---|
| 1, 14 of 25 | The index on a host's turns | `a read finds an agent's rows by an index` |
| | An order clears the word of its message | `a message has the link's last word` |
| | `gone` counts only for its own run | `the state is gone until another run is told` |
| | An `agent` fact ends `lost` | `a node with a new store is lost again until it tells of the agent` |
| | A fact under an older fence says nothing of the state | `the state is not of a fact under an older fence` |
| | `gone` clears an end that is unknown | `an end that is unknown says so until its run is gone` |
| | A turn of an older fence is not the agent's | `a turn of an older fence is kept` |
| | A lost store numbers its runs from 1 again | `a node with a new store numbers from 1 again` |
| | A start counts before its row is told | `a node with a new store after a start that is done, before its row` |
| 2, 11 of 25 | `orders/3` throws its refusal | `on a link an order that its owner refuses is not stored` |
| | A fact of a newer fence is refused | `a fact that breaks a rule is refused` |
| | An outcome does not change the state | `the state comes from the agent's facts` |
| | A start that is done clears the last end | `an end that is unknown says so until … another one runs` |
| | A turn of an older fence is kept | `a turn of an older fence is kept` |
| | A turn told again is not a second one | `a turn is kept before its start has an outcome, and once` |
| | A lost store settles each open order | `a node with a new store makes each open order unknown` |
| | A run that was told gone is not lost | `a node with a new store after a run that was told gone` |
| | The link's cursor is in the same commit | `on a link a change and the link's cursor are one commit` |
| 3, 6 of 31 | `gone` leaves an end that is `store_lost` | `a node with a new store leaves a process that is in sight` |
| | A refused end leaves an unknown one | `an end that is refused leaves one that is unknown` |
| | A `late` word stays | `a message that is late stays so` |
| | `orders/3` looks at the word | `a message that went in is ordered to no host again` |
| | A message under an older fence is refused | `a message under an older fence is refused` |
| | A lost store marks an older end that was unknown | `a node with a new store leaves an older run in sight` |
| 4, 2 of 31 | An end that is done leaves one that is `store_lost` | `a node with a new store leaves a process that is in sight` |
| | The word counts on every host | `a message that went in is ordered to no host again` |
| 5, 2 of 31 | A lost store writes the unknown end | `a node with a new store leaves a process that is in sight` |
| | A word that is `done` refuses an order too | `a message that went in is ordered to no host again` |

Not run: the declared gates and the whole suite.

## Findings

None.
