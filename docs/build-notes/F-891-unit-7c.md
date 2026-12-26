# F-891 unit 7c: a node ends by itself what an unknown end left

An end can be told `unknown` while the agent's process lives on. The instance then keeps the agent's
seat, and only the process's `gone` frees it (`HostSeat.tla`, rule 7). Until now nothing on a node ended
that process. This unit adds the part that does.

## What was built

- **`Recoveries.Ends`**, one more part of a node (`:node_ends`, after `:orders`). It ends the processes
  that are owed an end, each by its record alone: the pid and the start time. It does nothing else of
  `Recoveries`, which is unchanged. The workstation does not start the new part.
- **`Sessions.Node` stores which run an unknown end was for**, with the order's number, in the commit of
  that outcome. `Sessions.Node.ends_owed/2` reads the runs that are owed an end: those, and orphans.
- **The fact `left`**, for an end that the node could not finish. `Sessions.Hosts` keeps the end
  `unknown`, with `["left", tries, reason]` as its reason. The seat stays.
- **`HostSeat.tla`**: the healer may give up, a person may order one more end, and a process may still end
  by itself after that.

How it goes:

| What the node reads or does | What follows |
|---|---|
| The process is gone, or another process has its pid | No try and no signal. `Sessions` is cued, settles the row, and `gone` is told |
| It lives | A try: a row in `Acts`, then TERM, 5 s, KILL |
| The read failed | A used try with the reason `read_failed`. No signal |
| A restart cut a try | A used try, `interrupted` |
| Three tries are used up, 60 s apart | `left`, told once. No signal from then on, but the process is still read every 60 s |
| The row names no process | `left` at once, with 0 tries |
| A person orders another end | It has a number of its own, and three tries of its own |

It looks at its start, at each cue of `Sessions`, and after each write of `Sessions.Node`. The last one is
needed because an outcome may change no row, so nothing else cues it.

**A condition of 7f:** 7d raises a symptom for an end with the reason `left`. Until then a person sees it
only in the row of `host_agents`. 7f must not land before that.

## What was checked

`bin/check-model HostSeat`: 19 of 19. The three new breaks each fail on what they should:

| Break | What it does | What fails |
|---|---|---|
| `LeftSilent` | The healer gives up and tells nobody | A temporal property (`WaitsEnd`, `AllOver`; TLC does not say which) |
| `LeftFrees` | `left` frees the seat | `SeatCovers` |
| `AgainIgnored` | An end that a person orders after it gives no new tries | A temporal property (`WaitsEnd`, `AllOver`; TLC does not say which) |

The four configurations that must hold:

| Configuration | Distinct states | Depth | Time |
|---|---|---|---|
| `HostSeat_Deploy` | 114,127 | 54 | 5 s |
| `HostSeat_Lost` | 20,320 | 48 | 2 s |
| `HostSeat_Removed` | 21,011 | 49 | 2 s |
| `HostSeat_Three` | 183,638 | 49 | 17 s |

The tests run on real processes that dtach holds, and wait on announced events. `Recoveries.Ends` takes
its number of tries, its time apart and its clock as options, so no test waits a minute. The tests of the
part and of the node ran on Linux and on macOS.

Each new test was seen to fail with a part of the code broken on purpose:

| Broken | Tests that failed |
|---|---|
| An unknown end stores nothing | The stop that a restart lost, and 8 of the 9 tests of the part |
| A process that is gone is tried like a live one | The one that is gone already, the pid that another process has |
| No time between two tries | The tries are apart |
| `Sessions.Hosts` takes `left` for a new `unknown` | The reason of an end that the node could not finish |
| No declaration of the cues it reads | The one that checks each part's cues |
| No look after a write that changed no row | The refused start of `node_test.exs` in `caf_surface` |
| A cut try is not taken up | The try that a restart cut |
| The mark of `left` is not stored | `left` is told once |
| No `left` for a run with no process | The orphan that names none |
| The reason `read_failed` says `not_dead` | The read that failed |
| No timer after `left` | The process that ends by itself after `left`, after a restart |
| The key of a try has no number of the end | An end ordered later goes on |
| The part looks for runs of another host | The orphan that a node ends once it starts again |
| Orphans are not owed, and a start under way is | The orphan with no order |

## Findings

### new-1. A restart of `Sessions` could lose an end that was told `unknown`

What happened: a stop answers `deadline` before `Sessions` writes on the row that it was late, when the
store is busy. A restart between the two loses that write. The next `Sessions` reads a stop that a restart
cut, and makes the row `running` again. `Sessions.ends_owed/2` then names nothing, and nobody ends the
process, though the instance was told `unknown`. Why: the row says what `Sessions` knows of its stop, not
what the instance was told. What I did: a test showed it first. Now the outcome's own commit stores the run
and the order's number, and the node reads what is owed from there. What the design should change: nothing
more on a node. On a workstation the same row goes back to `running` too, and its caller was told `unknown`.

### new-2. `ends_owed` of `Sessions` is not used on a node

What happened: the plan was to read `Sessions.ends_owed/2` and add the stored ends to it. Why: a stop that
is late always gets the outcome `unknown`, so the stored ends name it already. Only its orphans were left,
and the same tables name those. Two sources would also have counted one end twice: first with no number,
then with its own. What I did: one read of the node's store. What the design should change: nothing.

### new-3. A pid with its start time is exact to a second

What happened: a test gave a run the pid of another process that began in the same second, and the node
ended that one. Why: a start time has whole seconds, as `ps` prints it. What I did: nothing in the code,
and the test now uses an earlier start. A host would have to use one pid twice in a second. What the design
should change: nothing now. `Holder.Process` can compare clock ticks too, if a host ever needs it.

### new-4. A long grace holds up the other ends

What happened: the part ends one process at a time, as `Recoveries` does. One that does not take TERM holds
up the next for its grace. Why: `Holder.Process.end_held/5` waits. What I did: nothing. An owed end is
rare, and each one waits for some seconds. What the design should change: nothing, unless many agents of
one host lose their ends at once.
