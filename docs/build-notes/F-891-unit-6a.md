# F-891 unit 6a: deploying the node

The plan and the model (6a-1), both accepted by framework-main, `build` (6a-3), the keeper (6a-2), the
host's service (6a-5), and `switch` (6a-4). `F-891.md` ("Unit 6a,
deploying the node", B.5) says what is fixed. This page says who decides each step and how the work
splits. Nothing here was tried on a host or measured.

## 1. The calls

Both are functions of the instance, for the app's own code and for the operator. No agent gets a tool
for them. **The host's folder is the truth, and the instance gets no new table.** A build is a row of
`Jobs` as well, as each job on a host is.

```
<caf home>/node/releases/<commit>/        a built release; `good` in it after its first hello
<caf home>/node/current, previous         links to two of them
<caf home>/node/began                     the keeper's mark: commit, boot id, failed starts, id of the start
<caf home>/node/clean                     the id of the start that was asked to stop
<caf home>/node/open                      the node's word that its store and its hook socket are open
<caf home>/node/failed                    the commit last given up
<caf home>/node/lock                      an empty file, for the lock on it while it is open
<caf home>/node/running                   the same, for the keeper's lock: held while it or its node is there
```

| | `build(host, commit)` | `switch(host, commit)` |
|---|---|---|
| The one step that decides | The rename of the finished folder to `releases/<commit>` | The rename of the link `current`, under a lock on the host |
| Yes | `{:ok, :built}`, also when it is there already | `{:ok, :running}`, once a hello names the commit |
| No | `{:quiet_hours, until}`, `{:no_commit, commit}`, `{:build_failed, log}`, and what `Jobs` refuses | `{:not_built, commit}`, `{:went_back, to}`, `{:keeps_failing, commit}`, `{:replaced_by, commit}`, and the host's own (section 8) |
| Not known | `{:unheard, since}`, `{:timeout, ms}` | `:no_answer` of ssh, `{:timeout, ms}`, and `{:no_hello, commit}`: the host was asked, and no hello came |
| The same call again meanwhile | Waits for the same job. `Jobs` has one live job for each key, here the host and the commit | Changes no link and waits for the same hello. It ends the node only if that one runs another release: then the first call was cut after its rename |
| Another commit meanwhile | A job of its own, one after the other, since both use one copy | The later one wins. The first caller gets `replaced_by` |

**A build.** The instance makes a clean worktree of the commit in its own home and `Copies` syncs it. An
agent's worktree would bring its uncommitted files, and the commit would no longer name the build. One
copy on each host keeps the compiled files for the next build. The app's config names the project, the
command and the folder it makes. The job copies that folder beside its place, syncs it, and renames it.
A build cut anywhere before the rename left nothing that counts, and the next build removes it.

- The command gets the commit as `CAF_BUILD_COMMIT`. A release has no git, and a node needs its `commit:`,
  so the app writes it into the release, in the step that assembles it. In a module's body it would be
  wrong: a module that did not change is not compiled again, and keeps the commit of an earlier build.
- The kept compiled files are of another commit. A new worktree gives each file a new time, but by the
  instance's clock. With that clock behind the host's, a changed file looks older than what was made of
  the one before, and the old module stays. So the host gives every tracked file a new time before the
  command, and removes the release folder of the build before. The test makes every file one of 2001.
- A build whose time limit reaches into the host's quiet hours is refused. The limit is all it may take:
  the wait for the pool, two syncs' time and the command's.
- A build is a heavy run like any other there. It asks the pool for its place and waits behind test runs.
  How long it waits at most is the app's `lease_wait`. How long it waits in practice is not measured.
- The builder is one process, `Deploy.Builder`, for the callers of one job and for the worktrees here. It
  keeps no table, and finds a build under way by its key in `Jobs`.
- A job's end is one cue, so an end that `Jobs` did not answer is read again, by a timer too. Two cases of
  that have no test: a job whose row is gone answers its callers at once, and a build that no caller waits
  for any more is let go.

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

**The keeper's script**, at each start, does all of this under the switch's lock, its first read too. So
it needs no second read, and it cannot undo a switch that came in between:

1. It reads `current` and `began`. The start before counts as failed when `began` names the same commit
   and the same boot, is not marked clean, and the release is not good. A count for another commit is zero.
2. At two failed starts it writes `failed`, and then names `previous` again. With no `previous` it keeps
   trying, with a growing wait of its own, and the host reads `failed`.
3. It writes `began` for this start, lets go of the lock, and starts the node.

**The keeper is the node's parent** (`nix/host/node/caf-node-keeper.sh`). A stop asked of the service comes
to it first. It marks that start clean, passes the stop on, and kills a node that has not ended 30 s later.
So a stop by a person or by a switch counts nothing, whatever state the node is in. The mark is a file of its
own, `clean`, since a switch may write `began` at the same moment. A reboot counts nothing, since the boot is
another. A switch sets the count to zero, and a good release has none.

A node writes `open` once its tree has started. The keeper kills one that has not within 60 s, and that start
failed. The plan was that the node ends itself, but one that hangs in its start cannot be relied on for that.

With no `previous`, the wait begins at 5 s and doubles up to 300 s. It holds no lock, and a stop ends it.

**What makes a release good:** `Deploy.Folder.heard/2`, which the node calls when its side of the link is
`up`. That is an answered hello of a version it knows. No other state counts: a release that the instance
cannot work with must not become the way back.

**The lock** is one on an open file, so it ends with its holder, and no lock file blocks anybody. On Linux
the script uses `flock` of the user's profile. macOS has no such command of its own, and the host module's
profile brings the same `flock` there. A test of 6a-2 kills the holder, and the next one gets the lock.

Two points of framework-main for 6a-2, neither in the model:

1. **The lock's descriptor must not reach the node**, nor anything the switch's script starts. Such a lock
   ends when the last copy of its descriptor is closed, so a node that has one would hold the lock as long
   as it runs. The keeper closes it by number before the start. Test: a keeper starts a stand-in node that
   goes on running, and a switch gets the lock.
2. **A cut between the link and `began`** must read right. `current` is `previous` again then, and `began`
   still names the failed commit with its full count. The next keeper sees another commit and counts zero.
   The test of a stop between each two writes begins with this case, and the one with no `previous` is next.

## 2. The merges

| # | Merge | Lines | Needs |
|---|---|---|---|
| 6a-1 | The model: `NodeRelease.tla` (section 3) | 300 of TLA+ and 400 of configurations | Nothing |
| 6a-2 | On the host: the folder, the keeper's script, good, the way back, the removal | 450 | 6a-1 |
| 6a-3 | `build` | 400 | 6a-1 |
| 6a-4 | `switch` | 900, of which 470 are tests, and 280 of the model | 6a-2, and 4f for the hello on the instance |
| 6a-5 | The host module: the node's service, with a map of variables that the app names, and Claude Code in the profile. The measurement's program | 250 | 6a-2 |

systemd stops starting a service that fails too often in a short time, and then the keeper's promise
ends. So the service of 6a-5 turns that limit off (`StartLimitIntervalSec=0`), and the growing wait is the
script's. A check of the module's text holds it.

**Unit 7's first start on a Linux host needs all five.** Only the removal of old releases may come later.
The order is 6a-1, 6a-3, 6a-2, 6a-5, and 6a-4 once 4f is there.

## 3. The model

`NodeSwitch.tla` holds the agent and its hook across one switch. The rest is a spec of its own,
`NodeRelease.tla`: in one spec each step of a build would multiply the steps of the hook. Its rules are in
its header.

| Case | Held by | Broken by |
|---|---|---|
| A build cut halfway | `OnlyWhole`: what is named or runs is complete | `PublishFirst` |
| Two switches at once, also with a switch back between (`Back`) | `BackIsGood`: the way back leads to a good release. `CallerAnswered` | `PreviousAny`, `LockStays` |
| A switch cut between its steps | `NodeBack`: in the end the release that is named runs | `NamedIsRun` |
| A switch while the node is unheard | `YesIsTrue`: a yes comes from a hello of that release, heard since the call began | `NamedIsYes`, `OldHello` |
| A service that ended, as there was no release or a person stopped it | `SwitchStarts`: a switch leaves it on | `ServiceStays`, `StartsOnly` |
| The keeper and a switch at once | `NoSwitchUndone` | `KeeperReadsFirst` |
| What counts as a failed start | `OnlyBadIsGivenUp`: a release that is fine is never given up | `TriesStay`, `CountsBoot`, `CountsStop` |
| A release that never comes up, or ends before its hello | `NodeBack` | `NoWayBack` |
| The keeper alone ends, killed or out of memory | `OnlyBadIsGivenUp` | `OldNodeStays` |
| `previous` missing | `FailShown` | `FailUnsaid` |
| A removal at any time | `BackIsGood`, `OnlyWhole` | `RemovesPrevious`, `RemovesRunning`, `RemoveUnlocked` |

**What writing it showed.** A switch that is cut after its rename leaves the old node running under a link
that names the new one. The plan said that the same call again changes nothing, and that would have left it
so for ever. Now the call looks at what runs, by `began`, and ends a node of another release. For the same
reason the removal keeps the release that `began` names.

**Added with 6a-2:** a release whose first starts fail and which is good later (`Flaky`). It kept its count of
two, so one end more gave it up although it was good. Now a good release has no count (`GoodStays`, broken by
`GoodCounts`).

**A keeper that ends alone** (found in the review of 6a-2). Its node would run on and hold the home. The next
two starts would be refused it, and a release that runs would be given up. Now a watcher beside the node
reads a pipe that only the keeper holds open. At the pipe's end it kills the node, and until the node is
gone it holds the lock on `running`, which the next keeper takes first. The node itself needs no code for
this, so it holds for any program the app names, and for a node that hangs. The end counts as one failed
start, as a crash of the node does. A watcher and a keeper that are both killed at once are not covered:
then the node stays. On Linux systemd kills what is left of the service.

**Two faults that the tests on macOS showed.**

- The node's agent held the lock on `running`, so the next keeper waited 60 s and gave up. The node was
  started by `/bin/sh -c 'exec "$@" 3<&- 6>&- 8>&-'`. On macOS that shell is bash 3.2.57. `lsof` on a program
  started so showed copies of all three files, as descriptors 10, 11 and 12. With a closing `exec` of its own
  before it there was none, and with bash 5.3.20 there was none either. Now the keeper's own shell closes them
  and becomes the node. That shell must be a new bash, which the script's header says.
- A timer that was ended as it started could leave its `sleep` behind, with the keeper's output open. The
  keeper itself ended in time, but who reads its output waited up to 60 s for the end: 6 of 150 stops by
  hand on Linux. Now that `sleep` has no output: 0 of 600. One that is left holds no lock and ends by itself.

**Added with 6a-4:** the service as a state of its own, the hello as a step of its own, and a third release.
`StartsOnly` is the first deploy's race: a keeper that found no release is about to end, and a plain start then
does nothing. A switch that asks for a restart instead passes.

**What it does not hold:** the keeper is one step, so a power loss between its writes is not in it. 6a-2
writes `failed` before the link, and `began` last, and tests a stop between each two.

**Checked** with `bin/check-model NodeRelease` (26 of 26) and `bin/check-model NodeSwitch` (9 of 9; only a
comment changed there). Each break fails by the rule it stands beside in the table.

| Configuration | Distinct states | Depth |
|---|---|---|
| `Two`: two callers, two releases that are fine | 185,734 | 39 |
| `Same`: two callers, one release | 45,023 | 23 |
| `Bad`: one never comes up, the other ends before its hello | 135,928 | 46 |
| `BadThenGood`: one never comes up, the other is fine | 147,882 | 38 |
| `FirstDeploy`: nothing to go back to | 191,360 | 34 |
| `Flaky`: a first release that fails and is good later, with three faults | 282,208 | 26 |
| `Back`: three releases, and a switch back to the first, with one fault | 449,734 | 41 |

Each other one has at most two faults, and all have `MaxTries` 2. On a loaded machine (load 66 to 105) they
took 31 to 254 s each.

`KeeperReadsFirst` was too weak at first: it read the release's name before the lock and counted after it.
A switch sets the count to zero, so that keeper never went back. It now reads both before the lock.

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
  and `previous` never go, nor does the one that `began` names, which may still run.
- The removal is the last step of a build, under the switch's lock. So no switch can name a release that
  is being removed.
- **nix must keep what a release uses.** Its Erlang and its native libraries point into `/nix/store`, and
  a cleanup there could take them from a release in use. So a build registers the store paths it finds in
  the release as roots of the user, before the rename. They lie in `<caf home>/node/roots/<commit>/` and
  not in the release: nix knows a root by the path it was made at, and the rename would break it. The
  removal of a release removes its roots after it. The tests play `nix-store` with a stand-in, so that the
  real one needs no root here is still to be tried on a host. A path that stands only in a compressed
  module is not found.
- The hook's program is text in the account's settings and no file of a release. A test of 6a-2 reads the
  command lines of a running agent and its account's settings, and finds no path of the node's own code. It
  removes no release under a running agent: the tests' node is no release.

## 6. The measurement

- **Seconds from the node's end to its first answered hook.** On the host, by its own clock: a program
  asks the hook every 100 ms, as Claude Code would, and the end is the exit of the old node's process.
  Ten switches with an empty store and ten with a store of a busy day; the median and the longest, against
  the 10 s of B.5. The time until the hello is noted beside it. First on a test host with the loop, then
  once on a real one.
- **The build's CPU time**: user and system time of the build's command and all its children, read at its
  end. Once with an empty copy, once after a small change, and the elapsed time beside each.

**The programs for it.** `caf-hook-gap` (`nix/host/node/caf-hook-gap.sh`) takes the first number, one switch
at a time, and is in the user's profile on a node's host. Its head says how to call it. A test runs it
around a node that stops and starts. The build's time needs no program. For the measured builds the app's
command is `["bash", "-c", "TIMEFORMAT='user %U system %S elapsed %R'; time <the command>"]`, and the
build's log ends with the three numbers. The two were not run on a host.

## 7. The host's service (6a-5)

`nix/host/README.md` ("The node") says what a person sets. Why it is as it is:

- **A unit of the user, in the user's own folder.** So `switch` can start it with no root. NixOS'
  `systemd.user.services` would give the unit to every user of the host. The module links it, and the user
  lingers, so it starts at boot. After a rebuild a running node keeps its old service until it stops.
- **`Restart=always` but for exit 3.** That is a host with no release yet, which waits for its first switch.
  So `switch` starts the service when it is not running. launchd has no such rule: it tries every 10 s.
- **A pause of 2 s between two starts**, since a good release has no count and the keeper then waits for
  nothing. `switch` does not pay it: a start that somebody asks for has no pause. launchd's own is 10 s.
- **`KillMode=mixed` and not `process`.** The agents are in scopes of their own, so systemd may kill all
  that is left of the service. When the keeper alone is killed, that is its node too. On macOS only the
  keeper's watcher does it.
- **Where an agent leaves the service.** `Holder.hold/4` starts each agent's holder, and the agent's own
  commands are its children. With `scope: :systemd_user` that start is a `systemd-run --user --scope`. One
  that fails refuses the start by name, `{:scope, output}` or `{:scope_loaded, unit}`, and never holds the
  agent without a scope. With `scope: :none` the agent would be in the service, so `Deploy.Service`
  refuses a node with that config when it runs in `caf-node.service`. A job that the instance sends to the
  host comes over ssh and is in no unit of the node.
- **The keeper's shell** is bash from the nix store on both systems, 5.3p20, and so is the tests' bash.
- **A test on a real user systemd** (`node_service_test.exs`) runs the keeper as a unit with the module's
  stop settings, and a stand-in node that holds an agent as `Holder` does. A stop of the unit, and a KILL
  of the keeper alone, each end the node and leave the agent. An agent with no scope ends with the unit.
- **launchd**, by its manual and not tried: when a job's process ends, it kills what is left in the job's
  process group, unless `AbandonProcessGroup` is set. It is set. The holder makes a session of its own,
  which is another process group, so an agent is outside in either case. What the key saves is the
  keeper's watcher, which must outlive a keeper that was killed. The first real Mac must show both.
- **One pin of Claude Code**, `nix/host/claude-code.nix`, which `devenv.nix` reads too. The host gets the
  release that the tests ran with. It is the one unfree package, and only it is allowed.

What holds it: `nixos-node` and `darwin-node` read the two services and show that eight wrong settings are
refused. shellcheck reads the scripts. `systemd-analyze --user verify` read the unit by hand and named no
fault in it, while it named both faults put in a copy. A test runs the keeper as a unit of its own, but the
module's own service was never started, on Linux or on macOS.

**With the option off** the module removes both links on NixOS (`r` rules), and `nixos-node` checks it. They
stayed before, so the node would have started at each boot. A node that runs then goes on until it is stopped.

## 8. The switch (6a-4)

`CodingAgentFramework.switch_node/3` calls `Deploy.Switch`. Its docs name every answer. Why it is as it is:

- **The node tells no fact of what it runs.** The hello names it. A release that failed with none before it
  has no node that is up to tell a fact, so the caller reads the host's folder over ssh in each case.
- **A yes needs a hello heard since the call began.** Not since the script ended: a fast node says hello
  before the script's answer is back. One of before the call counts only when the script found this release
  open and started nothing. The link's status names each hello by a reference, so two can be told apart.
- **A hello of another release ends nothing.** The old node may still say it. The caller then reads the
  folder: `current` names ours and `failed` does not, so it waits on.
- **`went_back` names no log.** The service has one log for all releases, and the README says where it is.
- **`open` goes with its node.** It stayed after a crash, so a switch in that moment would have taken the dead
  node for one that runs. The keeper now removes it. `clean` says the same of a node that is about to stop.
- **macOS.** Only root may restart the job, so the script ends the keeper, and launchd starts it again. It
  reads the process's command before the signal, since the pid may be another's by then. The user's profile
  has no `launchctl`, so the script adds `/bin` at the end of its `PATH`.
- **The wait has a process of its own**, which ends with the caller. The caller may be subscribed to the same
  cues, and must not lose them.
- **Quiet hours, which host first, and one at a time** are the caller's to decide. `switch` looks at none.

**`launchctl print` names the pid without root.** framework-main read one of the system's own jobs so, on macOS
27.0.1. The job's own lines have one tab. Its parts have a `state` too, with two, so the script reads the first
kind alone.

**Not shown by any test:** a job of our own user under `UserName`, a TERM to its keeper, and the start that
follows. The first real Mac must show them. If launchd names no pid there, the answer is `{:refused, :no_pid}`
and nothing changed. Nor was the module's own service switched on a real host.

## The questions, and what was decided

1. **May a build still run when quiet hours begin?** No: a build whose time limit reaches into the window is
   refused `{:quiet_hours, until}`. So no build runs in the window, and the window ends no running work.
2. **Is a release that runs but is never heard a failed one?** No. It may be the instance that is away, and
   the hooks work. The caller gets `no_hello`, and may `switch` to the release before.
3. **Does a build read checkouts beside its own, or private packages?** Both are refused in the first
   version. The commit does not name the first, and a host has no forge login for the second. The app that
   uses this needs neither.

## Findings

### new-1. A build that waits long for the pool cannot start in the evening

A build is refused when all it may take reaches into the quiet hours, and `lease_wait` is part of that. With
a wait of two hours, no build is taken in the last hours before the window, also when the pool is free.
What I did: nothing more, as it is the rule that was decided. What the design could change: the build's own
time limit is bound enough, counted from the moment the pool grants the place and checked again at the
grant. The wait before the grant runs nothing on the host.
