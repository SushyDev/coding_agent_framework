# F-891 unit 3: the node role, and the lent login

Two parts, in order. 3a: the app starts as an instance or as another host's node, and each host's
logins are rows of their own. 3b: the workstation lends a host its login (section D of `F-891.md`).

## 3a. What was built

| Where | What |
|---|---|
| `Config` | `role`, `commit`, `node_parts/0`; a host entry's `node: true`. A node's config refuses by name each key that only an instance reads |
| `CodingAgentFramework` | The tree in two lists, `host_parts` and `instance_parts`. A node starts what it uses of the first, then `Link.Node` and `Logins.Facts` |
| `Home`, `Store.Places` | A third kind of home, `node`. Its one database is `node.db`, and that file is its mark |
| `Logins.Hosts` | `host_logins`, one row per host and account: functions for the `apply:` and `lost:` of `Link` |
| `Logins.Facts` | On a node: one fact for each login that changed since it was last told |
| `Prompts` | A prompt for each refused login of another host |
| `Hosts` | The check of a host's git and netcat, for an entry with `node: true` |

- **Two tables, one writer each.** `logins` stays as it was, and only `Logins` writes it.
  `host_logins` is written only in the link's transaction. A fact that names the instance's own host
  is refused `{:own_host, host}`, so one login never has two rows.
- **No id changed.** The workstation's prompt keeps `login:<account>:<refused_at>`. So a prompt that
  is open when the new build starts is the same prompt, and an answer stored for it stays its own.
  No table is rebuilt. An older build opens the file and never reads `host_logins`: the other hosts'
  prompts are gone there until the new build runs again.
- **Order by the link, not by a clock.** A row holds the number of the fact it came from, and a fact
  with a number at or below it changes nothing. A node with a new store numbers from 1, so `lost:`
  sets that host's rows to 0. A new store also has no memory of what was told, so it tells each row.
- **Told once.** The node reads its logins, compares them with what it told, and stores the fact and
  the mark in one transaction (`Link.Node.write/2`).
- **What a check printed stays on its host.** A fact has a problem only for a login lost in a session.
- **The host check runs once for each published profile.** The read of the host's files also prints
  the profile's path in the store, by shell builtins. Only a new path costs one more ssh. A check
  with no whole answer is `{:unknown, {:node_check, host}}`, and nothing is kept from it.

A node checks a login when it is asked. Nothing on a node asks yet: unit 7 starts agents there.
The instance does not start its end of a link yet, so the tests carry the lines (`LinkPair`).

`git diff -w` shows the split of the tree without its new indentation.

## 3a. What was measured

On another Linux host, no real Claude Code: the tests of the link, logins, store, hosts and prompts
apps, and of the tree, its home, its config and the node: 355 passed, 0 failed. The whole suite was
not run. macOS was not run.

## 3b. What was built

| Rule of `LentLogin.tla` | Where |
|---|---|
| 1, a copy has no renewal token | `Logins.Lent.copy/1` takes named fields only, and refuses to lend what is itself a copy |
| 2, the workstation renews | `Logins.Lender` runs `ClaudeCLI.renew/2` for a token near its end, then has `Logins` check the login |
| 3, written beside and renamed | The script in `Lent.send/4`, under a lock in the account's folder |
| 4, a number for each send | `lent_logins.n`, stored before the send. The host keeps its highest in `.caf-lent` |
| 5, there once the program said so | The answer's hash is compared with the copy's, then stored |
| 6, an ended copy waits | `Logins` with `lent:`, the state `waiting` |
| 7, only the workstation's login is lost | The `Lender` sends and renews nothing for an account refused here |

- **The hash is git's** (`git hash-object`). Every host has git, and Linux and macOS have no other
  hash program of one name.
- **The copy is read by the shell itself**, one line with its end, so no program has it as an
  argument. A line without its end is a cut.
- **The host keeps the number before it renames the copy.** A program that ends between the two
  leaves the old copy, and the next send has a higher number. The model has this step.
- **When a wait ends.** The node looks at the time of the file, and never at its content. A copy
  newer than the last check is checked once. A turn that failed within a minute of a new copy may
  have asked with the old one, so it marks nothing. The next failure does.
- **Settings.** The instance's host entry has `lend: %{home: dir, accounts: names}`. The node's config
  has `lent: names`. With no `lend` the instance starts no `Lender`.

## 3b. What was measured

**The command that renews.** Claude Code 2.1.354 on Linux, placeholder tokens and the scripted
server (`cli_renew_login_test.exs`, tagged `cli: :record`). Each command ran on a login with one
minute left:

| Command | Renewed | What it asked the service for |
|---|---|---|
| `auth status` | the first time only | the token, the profile |
| `mcp list` | yes | the token, the profile |
| `plugin list` | yes | the token, the profile |
| `-p /status` | yes | those and 4 more |
| `-p /cost` | yes | those and 5 more |
| `-p /usage` | yes | those and 6 more |
| `-p /context` | yes | those, 4 more, and 30 requests to the model's endpoint |
| `-p "go ready"` | yes | those, 4 more, and one turn of the model |

- A plain turn, `mcp list` and `plugin list` renewed with 240 s left and with a token that had ended.
  With 360 s left they did not. So the `Lender` asks at 4 minutes.
- `auth status` renewed as the first command in a new folder. After that it asked for nothing at any
  distance, a token that had ended among them, and still exited 0. So the framework's own check of a
  login never renews it.
- The framework runs `plugin list`. `mcp list` asks for as little, but it is about the account's tool
  servers, which a renewal has no business with.
- **2.1.322, on Linux and on macOS**, recorded by the main agent. On macOS a stand-in played the
  Keychain's program, so the login was a file. On both, `plugin list` did as on 2.1.354: one renewal
  with 240 s left, with 60 s left and after the end, none with 360 s or 900 s left, and no request to
  the model, in about 0.15 s. On macOS `mcp list` did the same, and `auth status` renewed only as the
  first command in a new folder.
- Not recorded: an account with plugins, and 2.1.354 on macOS.

**Tests**, on Linux, with no real login: those of the logins, CLI, hosts and tree apps pass at 3b's
head. An earlier run of the logins and CLI tests, the copy's script among them, was on macOS; its one
failure there was a fault in a test, since fixed. The whole suite was not run.

## For unit 4

- On the instance, `Link.Heard` is fed by its `Link`'s events. One that restarts alone misses what the
  other knew. So a host's `Link`, `Heard` and `Carrier` are one group that restarts together
  (`:one_for_all`), and each host has its own group.
- A row of `host_logins` never goes away. An account the node no longer has keeps its row, and so does
  a host taken out of the config. A refused one keeps its prompt open, and nobody can answer it. Unit 4
  removes the rows of hosts not in the config at a start, and needs a way for a node to say which
  accounts it has.

## Findings

### new-1. A fact of a host has no agent

A link's fact has an `agent` and a `fence`. A login belongs to the host, so `Logins.Facts` gives
`agent: ""` and `fence: 0`. It works, as the link reads neither for a fact. The design should say so,
or let both be left out, before a second kind of host fact comes.

### new-2. A node tells of a login only once something checks it

`Logins` checks an account when a start asks. A node starts no agent until unit 7, so until then its
first rows come only when its `check` is called. The unit that connects the link should ask for each
account once at the connection, so the instance never has to guess what "no row" means.

### new-3. The test carrier mixed up two links

`LinkPair` took every line in the test's mailbox as its own pair's. With two nodes in one test, a
line of one went to the other. It now takes only the lines of its two sides.

### new-4. `mix caf.deps` is red on the base

`caf_real` declared `caf_shell` for its tests, and no test of it named a module of `caf_shell`. Main
removes it. The recording of 3b uses `Shell`, so 3b declares it again.

### new-5. A host that lost its copy waits until the next renewal

`lent_logins` says which copy a host has. A host that was set up again has none, and the workstation
does not know. The node tells `waiting`, but nothing reads that as a reason to send. The unit that
connects the link should have a `waiting` fact clear that host's hash, so the copy goes again.
Decided: unit 4 does it, model first, and the same copy goes again at most once per `waiting` fact.

### new-6. A workstation on macOS has nothing to lend

Claude Code keeps the login in the Keychain there, so there is no file to copy. Decided: the
framework never reads the Keychain. `Lender` logs one line for an account with no file to lend.

### new-7. An old screen can start a wait

`Logins.lost/4` has no time of the failure, only of the look at the screen. A screen that still shows
"Login expired" long after a new copy came would mark the account `waiting` until the next copy. A
node's agents should be marked by their `StopFailure` alone, which has its time. Decided: unit 5
does it.
