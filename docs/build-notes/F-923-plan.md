# F-923: The plan of the fixed copies, and its model

Status: a plan and its model. The sync by content is a branch of its own.

## The idea

A run's copy no longer has the worktree's name. Each project has numbered copies on each host,
`+copy-1`, `+copy-2` and so on. Their paths never change. A run picks a free one and stores its
name on the job's row. All later steps read that name.

## Who decides each step, and what a cut leaves

| Step | Who decides | A cut after it leaves |
| --- | --- | --- |
| 1. A host is granted | `Scheduler`, as today, without looking at copies | an `asked` row with a host and no copy; it becomes `interrupted`, as today |
| 2. The free copies are ranked | the run's own process: it reads the `Copies` rows and asks the local git | nothing: the rank is only a hint |
| 3. The copy is picked | `Jobs`, in one step: the first ranked copy no run holds, else the lowest number no run holds | an `asked` row with its copy; it becomes `interrupted`, and the copy is free |
| 4. The turn is taken, and the row forgets which worktree is in the copy | `Copies`, in one write | a copy of "unknown" content: the next run cleans it |
| 5. The commit is pushed, the copy is cleaned if its worktree changes, the files are synced and checked | the host's script, under the copy's lock | the same as after 4 |
| 6. The row records the worktree and commit in it | `Copies`, only after the check passed | a copy that is known, and free |
| 7. Setup, start, end, fetch, compare | as today, with the copy on the job's row | as today |
| 8. The run's hold ends | `Jobs`: `done` when the run's client says so, `unfetched` when no client is left and the bound passed; a lost job's hold only once its end is read | a hold that goes on until its bound |

`Jobs` picks because only its rows say where a job may still run and which run holds a copy. Two runs that pick at the
same time are two steps of one process, so they never get the same copy. The pick never waits
and never refuses: a number that is not used yet is always there.

An eviction may take a picked copy's turn between steps 3 and 4. Then the run waits for the turn
as F-746 has it. That is the only wait on a copy that is left.

## How long a run keeps its copy

A numbered copy could be taken the moment its job ends, while the run still fetches from it. So a
run **holds** its copy. `CopyPick.tla` states the rules.

- **One pick per run and host.** All jobs of a run on a host use the copy it picked first. So its
  second job finds what the first one built.
- **The hold outlives the job.** It goes on over the compare and the fetch.
- **It ends by a name.** `done`: the run's client says that the run ended.
  `unfetched`: no client is left, no job of the run is open, and the bound has passed.
- **Who knows the end when the client dies?** `Jobs`. It watches the client's process, and the
  hold is a row, so a restart reads it again. `Runs.Follow` is a new client: it adopts the run and
  fetches, and then says `done`.
- **A fetch claims the hold first.** A claimed hold does not end. A fetch that comes after
  `unfetched` is refused by that name, and never reads another run's files.
- **A lost job is not an ended job.** Its host was not heard for so long, and its processes may
  still run there. The run goes on elsewhere and does not wait. But its hold on that copy ends
  neither by `done` nor by the bound: it becomes `lost`. It becomes `ended` once `Jobs` reads on
  the host that no process of the job's group is left, or that the host booted anew. `Jobs` does
  that when the host is heard again. It is built in merge 5a. An eviction counts such a copy as
  one that is in use. A host that is never heard again keeps its copy.
- **The bound** is 30 minutes, and an app may give another. A copy held too long costs disk, and
  more: the next number may be a copy that builds from nothing, some minutes of a whole host.
  That is rare, since `Runs.Follow` adopts the run and ends it.
- **A job that did not end by itself** (a stop, a timeout, a loss) marks its copy. The next sync
  removes the build too, and takes the mark off last.
- **No service starts in a numbered copy**, also not one started from inside a test run. A name
  of the form `+copy-N` is refused for a service.

## The ten points

1. **Number.** `copies: 3` on the project, 2 when it is not given. Copies are made when needed.
2. **Which one.** The copy with this worktree, else the closest, else any. "Closest" is the
   fewest files that differ between the copy's commit and the run's: one local `git diff-tree`
   per free copy. It took 12 to 15 ms each here, for 1 to 200 commits apart. No host is asked.
   A commit the local git does not have ranks last. A git that fails or is late ranks nothing.
3. **No limit.** With every copy taken, the run gets the next number. An extra copy is an
   ordinary copy with a number above the declared one. It stays and is used again. It is the
   first to go when F-667 removes copies.
4. **Two runs of one worktree and commit** pick two copies by step 3. It is an invariant of
   the model.
5. **Stored once.** The job's row gets a column `copy`. A restart, F-913's way back, the fetch
   and the compare all build their context from the row.
6. **Cleaning.** When the worktree changes, `git clean -ffdx` runs in the copy with one `-e` per
   declared path. Paths git tracked or a sync sent before, also under a declared path, go by the
   list the row already keeps. A failed clean refuses the run. Each sibling tree has its own
   worktree on the row and its own list. A sibling the new run does not name is removed whole:
   else a build would find it there. Only numbered copies are cleaned: a service may keep its
   data in a named one.
7. **Nothing stale.** The sync compares content and no longer copies times: rsync `-c` in place
   of `-t`. A file with other content is written, and so gets the time of the sync. A file with
   the same content is not touched. See the next section.
8. **Built from nothing.** `Copies.fresh/3` removes one numbered copy of a project on a host, named
   or the one used last, by an eviction's step. It is refused while something may run in it. The
   surface offers it to an app and a person. The next run that takes that number builds it all.
9. **Services** keep their named copies. So do deploy builds.
10. **Removal** keeps F-667's moment, limits, batch and refusals. Only the order changes: first
    the numbered copies above the declared number, then all others, each by the oldest use. The
    first plan also put copies named by a worktree first. But a name does not tell a deploy build's or
    a stopped service's copy from a worktree's, and an old worktree copy becomes the oldest by itself.

## Point 7: what was tried

A small Mix project was synced twice into one copy, with a real compile after each sync. The
second worktree's files had an older time.

| Case | Today (`-t`) | By content (`-c`) |
| --- | --- | --- |
| Module A with another text of the same size, and module B removed | right | right |
| `mix.exs` with another text of the same size, read by A as it compiles | **stale: the first text** | right |
| A is a link, and the link points to another file of the same size | not tried | **stale: the first text** |

So today's sync is not safe for shared copies: Mix takes a `mix.exs` as changed only when its
time is newer. The change of flag repairs it.

**The link case is not covered by point 7 as written.** The link changes, but Mix reads the time
of the file it points to, and that file did not change. Recommended: when a sync writes a link
that differs, or a link that was not there, the tree's declared paths are removed, so that tree
builds from nothing. rsync names those links. It is rare, and it needs no list of cases.

Two more cases it does not cover:

- **A host's clock that goes back** gives a new file a time older than the last build. Nothing
  is proposed. Today's sync does not have this one.
- **A value read from the environment during a compile** is not a file. It is already so today
  between two runs of one worktree. An app that gives each agent another value would now see it
  between agents. Such a value must be read at run time. The design text will say so.

A changed `mix.lock` changes no file in `deps`. The project's `copy_setup` step or its command
fetches them, as today. The test uses a git dependency in a local folder. What a setup step
installs must be in the declared paths: its marker stays, so it would not run again.

**A build that was cut.** A dependency build killed at five moments was built right by the next
run each time. A build cut between its compiled files and its manifest was not: when the first
text came back, Mix kept the second one's file. That cut was made by hand, not by a kill. The mark
of a killed job covers it.

A checksum sync of this repository (3,942 files, 35 MB) took 237 to 288 ms, against 183 ms by
time. Both were on one machine, with warm files.

## The config

```elixir
projects: %{
  "app_alpha" => %{
    copies: 3,
    copy_keep: %{
      own: ["_build", "deps", ".devenv", ".devenv/state/mix", ".devenv/state/hex"],
      drop: [".devenv/state"],
      beside: %{"lib_beta" => ["_build", "deps"]}
    }
  }
}
```

A name without `/` stays at any depth. A path with `/` starts at the tree's root. An absolute
path, `..`, `!` and wildcards are refused as `{:bad, :copy_keep, {project, why}}`. Without
`copy_keep` nothing stays: a copy that changes worktrees builds from nothing.

`drop` names what goes from inside a kept path. Between `own` and `drop` the longest path wins. So
the example keeps the tools' own folders and drops the rest of the state. The same path in both is
refused.

## What remains of F-908

Its reason goes: a run's copy never makes a host busy. Removed: the clause for a busy host in
`Scheduler.waitable?`, `Pool.Faster.holds_copy?/2` with its use, and `slow/Pool_Busy` with its
breaks. Runs no longer send `copy` and `alone`. `Pool.members` keeps both marks for deploy builds
only: they have one named copy, and a second build waits for the first. The wait for a full
faster host (F-904) and the rule of one lease per run and host (F-399) stay.

## How the old copies leave

- A job row without a `copy` uses its `name`. So a run that goes on across the restart is read,
  fetched and compared in its old copy.
- New runs never pick a copy named by a worktree. It goes when its worktree is swept, as today,
  or first in an eviction.
- Each numbered copy builds from nothing once: about 2.5 minutes by the numbers of the brief.
  Git objects come from a copy beside it (F-662). A rename would keep old paths in the build.

## What finds a copy by its worktree today

| Place | Change |
| --- | --- |
| `Jobs`: context, open rows of a copy, `live_copies` | reads the row's `copy`, else its `name` |
| The surface's path of a job | the same |
| The sweep of a worktree | still removes the old named copy; for a numbered one it only clears the worktree on the row, so a new worktree of that name is cleaned for |
| What keeps a worktree (F-311) | no change: its live jobs are found by the worktree's path |
| `caf-run`'s owner, port forwards, databases | no change: all are keyed by the job's id |
| The home move | no change: it moves folders and never names a worktree's copy |

A test database with a fixed name, without `CAF_DB_PREFIX`, would be shared by two runs on one
host. Until now the one copy kept two runs of a worktree apart. The design text will say that an
app must use the prefix.

## The merges

Each is under 500 lines and leaves `main` working.

| # | Merge | Lines, about |
| --- | --- | --- |
| 1 | The sync by content (its own branch) | 550 |
| 2 | Model: `CopyPick.tla`, and held copies in `Evict.tla` | 450 |
| 3 | `copy_keep`, the worktree and commit on the copy's row, the clean, the mark of a killed job | 450 |
| 4 | The job row's `copy` and everything that reads it; nothing else changes | 300 |
| 5a | The hold: its row, its ends, the claim of a fetch, the read of a lost job's end | 400 |
| 5b | The pick, `copies`, runs that use them and ask `clean_on_link`; no service in them | 400 |
| 6 | F-908's parts and `slow/Pool_Busy` removed | 100, and 300 removed |
| 7a | `copies`, and the order of eviction: copies above the number first | 200 |
| 7b | `fresh`, the sweep of a worktree | 200 |

7a stands on 5b and needs nothing of 6, so it can go in before it.

## Findings

### new-1. A sync by time can test a stale `mix.exs`

A `mix.exs` that comes back with an older time does not make Mix compile again. It was seen in the
probe above, with two worktrees. The sync by content repairs it for every copy.

### new-2. A service and a run of one worktree share a folder

Both use the copy named by the worktree. So nothing may clean a named copy: a service's data that
git does not track would go. The first form of the sync by content did that after a changed link.
Numbered copies end the sharing for runs. **Recommended:** before a deploy build asks for a
removal, check who else uses its copy.
