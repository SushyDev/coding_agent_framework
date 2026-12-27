# F-891 unit 8b2: calls from a host that come late

On top of 8b. It adds what a call of an agent on another host needs when it was stored for a while: its age, its
order, and the commit it is about. The node's side is 8c, so the tests play the node.

## What was built

- **The age on the link's rows.** The node adds `age` to each fact as it sends it: its own clock now, less the time that
  the fact was stored at. A row that is sent again says its age then. The instance gives it to `apply:`. An `age` that is
  no number is `:bad_row`. A node of an earlier release says none, and its facts are taken as before.
- **`moment`.** `MCP` has the list of caf's own calls of the moment, from the table of the shape. An app says which of
  its own are. A call older than 60 s, or of negative age, is refused `{:too_old, ms}`.
- **`after`.** The fact `call` must name the earlier calls that it comes after, `[]` for none. `HostCalls.due/2` leaves
  a call out while one of them is `owed`, and its row's `waits` has their ids. The outcome's own cue goes on with it.
- **`commit: true`.** The fact has the commit. `HostCaller` holds the call up to 60 s until that commit is here, and the
  tool gets it as `caller_commit`. `HostSeats.Commits.look/6` says whether it is, and asks for one fetch for a call. It
  answers whether it asked, and the next look is told so. Without that word a commit could read as rewritten though no
  fetch began after the call.
  `Starts.wanted/2` counts up `words`, so a fetch that runs already does not count.
- The refusal is `{:commit_not_here, commit, why}`. `why` is what the seat's row is stuck at, `:not_fetched`, or
  `{:rewritten, now}`. The last comes at once.

## The model

`CallOrder.tla` is new: up to four calls of one agent, a link that delivers, and a person who passes over a fact.
`HostCall.tla` has one call by itself, and has had the age and the commit since 8b.

| Configuration | Distinct states | |
|---|---|---|
| `CallOrder_Four` | 79,032 | Passes |
| `Break_CallOrder_Ignored` | 385 | `InOrder` fails, as it should |
| `Break_CallOrder_NewestOnly` | 5,704 | `InOrder` fails, as it should |
| `Break_CallOrder_UnknownHolds` | 37,099 | `AllBegin` fails, as it should |

`NewestOnly` is why `after` is a list. Two calls made at once do not name each other. If the next call named only the
newest of them, it could begin before the other one.

## What differs from the shape

- **The age is judged in one place, just before the act.** The shape has it judged as the fact is applied too. The age
  is stored then, and only grows. So the one check refuses the same calls, and `MCP` alone knows which tools they are.
- **A row can wait only for an earlier row.** A call that names itself, or a later one, is not held by it. So a fault
  of a node can't hold a call for ever.
- **`run_delegate` gives no early answer.** It waits for its delegate, so a later call that names it waits as long.

- **The time that a fact is under way counts in no age.** The node says the age as it sends the row, and the instance
  adds the time from its arrival. A connection that says nothing is given up after about 24 s. So a call can act up to
  that much past the 60 s.

## What is not there yet

- The seats are not wired into the instance (7f). Until then `commit:` waits with `:no_start`, so such a call is
  refused `commit_not_here` after 60 s. 7f gives `HostSeats.Commits.look/6` with its `place:` and `look:`.
- The removal of a host, which ends its calls, comes once the removal itself is landed.

## Findings

### new-1. A call can wait for a whole `run_delegate`

What happened: `run_delegate` answers only when its delegate has reported or its time is over. Only `start_delegate`
and an app's tool with `later` answer early. Why it matters: an agent whose `run_delegate` was told `later` makes a
second call. That one names the first, and does not begin for as long as the delegate works, up to the tool's timeout.
What I did: nothing beyond the rule. What the design should change: decided: in 8c the
node leaves out of `after` each call whose answer waits for another agent's work. Today that is `run_delegate` alone.
The cost is that a later call may begin before that delegate has started. One that names the delegate can then be
refused as for an unknown agent, and the agent sends it again. 8c writes that into the design.

## Results

All through the queue, on top of 8b.

- `check-model CallOrder`, one worker: 4 of 4 as they should.
- All tests of `caf_link`, `caf_mcp`, `caf_host_git`, `caf_host_seats` and `caf_surface`: 749 of 751 passed.
  - One failure was this unit's: the table in `surface_test.exs` of who reads which cue did not have
    `MCP.HostCaller` for `host_agents`. It has it now.
  - The other is "holds reads two leases with their jobs" (`surface_test.exs:610`). It failed once and passed in the
    next run, with nothing changed that it reads. It takes the newest ended lease and the count of held ones, and
    expects the lease with the highest id. A likely cause is that the two are read one after the other. Not
    looked into further.
- `surface_test.exs` and `mcp_host_calls_test.exs` once more after that: 105 passed.
- Format, both compiles and `caf.deps` pass. Not run: other apps' tests, the other specs, `mix test.real`.
- After the review's fix (`asked?`): `moves_test.exs`, `mcp_host_calls_test.exs` and the surface's `node_test.exs`, 100
  passed. A first look that can't read git now asks for the fetch, and the call is made.
