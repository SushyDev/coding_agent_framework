# F-917b, unit 2: the Tracker's start reads a bounded part of leases, jobs and calls

At its start, the `Tracker` read every lease, every job and every timed call of a host. The
tables keep these rows for good, so the start's read grew without end. Now each source reads
what its views need, with a bound of 200 where a view needs only the newest rows. A read by id,
as a cue makes, still answers any row.

## What was built

- **Leases** (`Scheduler.Table.shown/2`, the meta's `all:`): every granted lease not yet
  released, whatever its age, and the 200 newest others, released or refused.
- **Jobs** (`Jobs.Table.shown/2`): every job of a run that has a live job (`asked`, `starting`
  or `running`), the live ones among them; every job whose end is owed (`late` is `owed`); and
  the 200 newest other jobs, by the table's own order.
- **Calls** (`Intake.Table.shown/3`'s `durations`): each session's 200 newest post-tool rows that
  report a time. A new partial index `intake_events_calls` on `(host, account, session_id, id,
  event, tool_use_id, duration_ms) WHERE duration_ms IS NOT NULL` replaces
  `intake_events_durations`.
- **`past_bound`** in `Tracker.view/2`'s answer with `rows:`: a named id with no row in the
  `Tracker`, of a source whose meta says `bounded: true` (the leases and the jobs). Such a row may
  be in its table; a read by id tells. Every other source's id stays in `missing`, the events'
  among them, as the app's main asked: it takes an id in `missing` as gone for the kinds the tree
  reads.
- The bounds are each meta's own attribute (`@ended`, `@calls`), 200 each. The app's main has
  read every place that reads the `Tracker` and says 200 fits all three.

## What keeps each open thing

| Row | Kept by |
|---|---|
| An unreleased lease, however old | the held read: `outcome = 'granted' AND released_at IS NULL` |
| A live job | the run read: its own `COALESCE(run, id)` is a live job's run |
| An ended job of a run with a live job | the run read, by `jobs_run` |
| A job lost with its host (`lost`; its process may still run) | its lease is released once the job is not live (`Jobs.Work.state/2`), so nothing open names it. When its end is owed to its caller (`late` is `owed`), the owed read keeps it. Else only the 200 newest keep it. |
| A run waiting between two jobs, with no live job | nothing open: the runs are in their own file (`Runs`), which the jobs read does not join. Its last job is kept only while it is among the 200 newest. |

The ended leases and jobs stay in their tables: this unit deletes nothing, and the app's main
counts from there over weeks.

## `missing` for events

`Tracker.view(rows:)` answers from what the `Tracker` holds and reads nothing by id. Since
F-318, the events' whole read takes only what the views show, so after a restart an event the
views never showed is in `missing` while still in its table. A call past its session's newest
200 joins those rows. The app names agents there, never events. `view/2`'s doc now says so, and
a test pins it.

## What was measured

On files a script made, at load 35 to 120 on 24 cores, so single numbers vary by up to two times.

The start's reads, median of 5, at the live row counts:

| Source | Rows | Whole read | Bounded read | Rows held |
|---|---|---|---|---|
| Leases | 28,000 | 235–478 ms | 1.4–5.8 ms | 228 |
| Jobs | 12,000 | 74–113 ms | 4.2–5.0 ms | 246 |
| Calls (1 M events, 41,666 timed, 125 sessions of 333) | 41,866 | 93–120 ms | 92–107 ms | 25,300 |

- The leases and the jobs read about 1 % of their rows, and the start saves about 0.1 to 0.5 s.
- The calls read takes the same time as before: it still walks every timed row of the account in
  the partial index, and it keeps fewer. It holds what a session's view can show, not less work.
  At the live 42 k timed rows, a session with fewer than 200 calls loses none.
- The partial index's first creation on 1 M rows: 177–480 ms (4 rounds), against 1,200–1,796 ms
  for the index it replaces. It holds only the timed rows.
- A hook's write, median of 200: 11.4–17.3 ms with the partial index and 9.9–20.0 ms with the
  old one, alternating rounds. No difference shows above the load's noise.

The query plans:

- Calls: `SEARCH intake_events USING COVERING INDEX intake_events_calls (host=? AND account=?)`,
  with no temporary B-tree. A window that numbers rows newest first sorted every row again
  (`USE TEMP B-TREE FOR LAST TERM OF ORDER BY`), so the read counts each row's later rows in the
  index's own order. `IntakeTableIndexTest` checks the covering plan.
- Jobs: `SEARCH jobs USING INDEX jobs_run (<expr>=?)` with its list from
  `SCAN jobs USING INDEX jobs_open_copy` (a partial index of the live jobs), and
  `SEARCH jobs USING INDEX jobs_owed (late=?)`. One statement with `OR` was `SCAN jobs`.
- Leases: `SEARCH leases USING COVERING INDEX leases_held`.
- The 200 newest of each: `SCAN` in the table's own order, newest first, which stops at the
  200th ended row. That is the 200 rows when nearly every row has ended.

## Tests

- `Scheduler.TableShownTest`: an unreleased lease older than 200 newer ended ones is in the read;
  a released one past the bound is not, and a read by id answers it.
- `Jobs.TableShownTest`: an ended job of a run with a live job, and an owed lost job, are in the
  read past 250 newer ended jobs; a lone ended job past the bound is not.
- `BoundedSourcesTest`: an id past a bounded source's read is in `past_bound` and not in
  `missing`, and a cue brings it; a session with 250 calls shows its 200 newest calls' times;
  an events id with no row in the `Tracker` is in `missing`, and a cue brings it.
- `IntakeTableIndexTest`: the durations read takes the partial index, covering.

## Findings

None.
