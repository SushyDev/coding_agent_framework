# F-891 unit 6a: deploying the node (plan)

A plan, no code yet. `F-891.md` ("Unit 6a, deploying the node", B.5) says what is fixed. This page says
who decides each step, what the model lacks, and how the work splits. Nothing here was tried or measured.

## 1. The calls

Both are functions of the instance, for the app's own code and for the operator. No agent gets a tool
for them. **The host's folder is the truth, and the instance gets no new table.** A build is a row of
`Jobs` as well, as each job on a host is.

```
<caf home>/node/releases/<commit>/        a built release; `good` in it after its first hello
<caf home>/node/current, previous         links to two of them
<caf home>/node/tries, failed             failed starts of `current`; the commit last gone back from
```

| | `build(host, commit)` | `switch(host, commit)` |
|---|---|---|
| The one step that decides | The rename of the finished folder to `releases/<commit>` | The rename of the link `current`, under a lock on the host |
| Yes | `{:ok, :built}`, also when it is there already | `{:ok, :running}`, once a hello names the commit |
| No | `{:quiet_hours, until}`, `{:no_commit, commit}`, `{:build_failed, log}`, and what `Jobs` refuses | `{:not_built, commit}`, `{:went_back, to, log}`, `{:replaced_by, commit}` |
| Not known | `{:unheard, since}`, `{:timeout, ms}` | The same, and `{:no_hello, commit}`: ssh answers, the node is started, no hello came |
| The same call again meanwhile | Waits for the same job. `Jobs` has one live job for each key, here the host and the commit | Changes nothing and waits for the same hello. The node is not started twice |
| Another commit meanwhile | A job of its own, one after the other, since both use one copy | The later one wins. The first caller gets `replaced_by` |

**A build.** The instance makes a clean worktree of the commit in its own home and `Copies` syncs it. An
agent's worktree would bring its uncommitted files, and the commit would no longer name the build. One
copy on each host keeps the compiled files for the next build. The app's config names the project, the
command and the folder it makes. The job copies that folder beside its place, syncs it, and renames it.
A build cut anywhere before the rename left nothing that counts, and the next build removes it.

**A switch** goes over ssh and not as an order of the link, so a node that hangs can be replaced too. The
host's script takes the lock, checks that the release is there, sets `previous` to `current` if that one
is good, renames `current`, and asks the user's own systemd to start the node again. That needs no root.

**A restart of the instance in the middle:**

| In the middle of | What is left | Who takes it up |
|---|---|---|
| A build, before its job began | A row that `Jobs` settles as not run | The app's next `build` |
| A build, its job running | The job goes on: it is held on the host. `Jobs` reads its end later | The next `build` waits for that job, or finds the folder |
| A switch, before the rename | Nothing changed | The app's next `switch` |
| A switch, after the rename | The host goes on alone: keeper, new node, and the way back if needed | The next `switch` finds `current` named and waits for the hello |

The app calls `switch` for each host after each of its own starts, so nothing is owed in the instance.
Nothing is tried again by itself, and a host that comes back is an event the app gets.

**The keeper's script**, at each start: if `current` is not good, it adds one to `tries`. At the third
start it writes `failed`, names `previous` again and starts that. With no `previous` it keeps trying,
with a growing wait, and the host reads `failed`. A node that has not opened its store and its hook
socket within 60 s ends itself, so a start that hangs counts as a failed one.

## 2. The merges

| # | Merge | Lines | Needs |
|---|---|---|---|
| 6a-1 | The model: `NodeSwitch.tla` with the steps of section 3 | 300 | Nothing |
| 6a-2 | On the host: the folder, the keeper's script, good, the way back, the removal | 450 | 6a-1 |
| 6a-3 | `build` | 400 | 6a-1 |
| 6a-4 | `switch`, and the node's fact that says what it runs and what failed | 400 | 6a-2, and 4f for the hello on the instance |
| 6a-5 | The host module: the node's service, Claude Code in the profile. The measurement's program | 250 | 6a-2 |

**Unit 7's first start on a Linux host needs all five.** Only the removal of old releases may come later.
6a-3 needs nothing of 6a-2, so the two can be built at the same time.

## 3. The model

`NodeSwitch.tla` holds one switch, one crash, a release that never comes up, the way back after
`MaxTries`, and the hook across all of it. It leaves out the build and who asks. What each case needs:

| Case | Today | To add |
|---|---|---|
| A build cut halfway | Left out | `Build`, `BuildCut`, `Publish`. A switch names only a published release (`OnlyWhole`) |
| Two switches at once | One switch only | A second, to a third release, at any step of the first. `previous` stays the last good one (`BackIsGood`) |
| A switch while the node is unheard | No link in it | `heard`, which a hello needs. A switch still ends with a node up. Its caller has an answer or `no_hello`, never a wrong yes (`YesIsTrue`) |
| Good after the first hello | A release that comes up never fails later | `good` as a step of its own. A new release may come up, end before its hello, and count as a failed start |
| `previous` missing | The old one is always there | The first deploy, with no `previous`: no way back, and the state says so (`FailShown`) |
| `previous` removed | No removal | `Remove`, at any time. It never takes `current`, `previous` or one being switched to (`KeepsBoth`) |

Each new rule gets a break that must fail. `AgentLives`, `NotLetThrough` and `Answered` stay as they are.
`NodeBack` stays too, for a host that has a good release.

## 4. What needs a person

- **A rebuild of each host's system** with the new host module, once: the service, Claude Code, and what
  the build needs on the user's `PATH` (nix and devenv, through the module's `packages`). A new pinned
  Claude Code is a rebuild again.
- **The first try and the measurement on a real host**: a person says when, and on which one.
- **A login lent to a host**, before the first agent starts there.

Nothing in `build` or `switch` needs root. I change nothing on a real host and nothing in a real caf home.
In the tests a loop plays systemd, so the service itself is first tried by a person.

**On macOS (unit 13):** a launchd job whose program lies in `/nix/store` can fail at boot with 78,
`spawn failed`: that volume is not mounted yet, and launchd does not try again. Jobs that start through
`/bin/wait4path /nix/store` did not fail so. The keeper there must start that way. This was read on
another project's Mac, not by us.

## 5. How releases are kept

- **Three stay**: `current`, `previous`, and the newest that is built and not switched to yet. `current`
  and `previous` never go.
- The removal is the last step of a build, under the switch's lock. So no switch can name a release that
  is being removed.
- **nix must keep what a release uses.** Its Erlang and its native libraries point into `/nix/store`, and
  a cleanup there could take them from a release in use. So each release registers its store paths as
  roots of the user, before the rename, and they go with it. To be tried in 6a-3: that this needs no root.
- The hook's program is text in the account's settings and no file of a release. 6a-2 checks with a test
  that an agent started under a release goes on after that release is removed.

## 6. The measurement

- **Seconds from the node's end to its first answered hook.** On the host, by its own clock: a program
  asks the hook every 100 ms, as Claude Code would, and the end is the exit of the old node's process.
  Ten switches with an empty store and ten with a store of a busy day; the median and the longest, against
  the 10 s of B.5. The time until the hello is noted beside it. First on a test host with the loop, then
  once on a real one.
- **The build's CPU time**: user and system time of the build's command and all its children, read at its
  end. Once with an empty copy, once after a small change, and the elapsed time beside each.

## Questions, each with a recommendation

1. **May a build still run when quiet hours begin?** "No build runs in quiet hours" and "the window ends
   no running work" disagree here. Recommendation: refuse a build whose time limit reaches into the
   window. Then neither rule is broken.
2. **Is a release that runs but is never heard a failed one?** It may be the instance that is away.
   Recommendation: no. The hooks work, so the host does not go back by itself. The caller gets
   `no_hello`, and may `switch` to the release before.
3. **Does the app's build read checkouts beside its own, or private packages?** A checkout beside it is not
   named by the commit, and a host has no forge login. Recommendation: refuse both in the first version.
   The app's main should say whether its build needs either.
