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

`caf_real` declares `caf_shell` for its tests, and no test of it names a module of `caf_shell`. 3a
does not touch that app. The recording of 3b uses `Shell`, which ends the finding.
