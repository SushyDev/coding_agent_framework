# F-891 unit 4c: the logins of the hosts

A host's login rows go when their account or their node goes. A host that waits for its lent login gets
the copy again. The model is `LentLogin.tla`, rules 8 and 9 (unit 4a).

## What was built

- **`accounts`, a new kind of fact.** `Logins.Facts` tells the names of a node's accounts when they differ
  from what it told, and first of all in a new store. The mark is a new table, `accounts_told`. The
  instance removes that host's rows of every other account (`Logins.Hosts.apply_fact/4`). The node forgets
  what it told of an account that went, so one that comes back is told anew.
- **Rows of a host with no node.** At its start an instance removes the rows of each host that its config
  names no node on (`Logins.Hosts.keep/2`).
- **`lent_logins` keeps its rows**, since the number of a send must never go back.
- **A `waiting` fact clears the hash**, in the link's transaction, and adds one to a new column, `waits`.
  The `Lender` notes that count when a send begins. `Table.sent/4` keeps the hash only if the count is
  still the same.
- **One check for each account.** When its link is first up after its start, a node checks each account's
  login, one after the other, in a process beside `Logins.Facts`.

## What was run

Each run was `bin/run --heavy -- mix test --warnings-as-errors` on four files: `node_test.exs` of
`caf_surface`, and `login_facts_test.exs`, `lent_test.exs` and `logins_test.exs` of `caf_logins`.

| Code | Result |
|---|---|
| As built, before the change of a test below | 60 tests, 0 failures |
| Breaks 1 to 3 together | 2 of 60 failed |
| Breaks 3 to 6 together, with the changed test | 6 of 60 failed |

The declared gates (`bin/run --gates`) passed on 51091ace0, the code as it is now: the format, both compiles
with warnings as errors, and the full suite, with 4,595 tests, 0 failures and 115 excluded. This note is the
only change after it.

| Break | Tests that failed |
|---|---|
| 1. An answer is kept whatever `waits` says | `lent_test.exs:209` |
| 2. No rows are removed at the instance's start | `node_test.exs:273`, at its last read of the prompts |
| 3. What was told of an account that went is not forgotten | none at first, then `login_facts_test.exs:63` |
| 4. A `waiting` fact does not clear the hash | `lent_test.exs:192` and `:209` |
| 5. An `accounts` fact removes no rows | `login_facts_test.exs:137` |
| 6. No check when the link comes up | `login_facts_test.exs:115`, and `node_test.exs:273` at its first wait |

Several breaks were in one run. So which break failed which test is read from the line that failed, not
from a run of each break alone.

Break 3 first passed every test. The test changed the login while its account was gone, so it was told
again in any case. The test now puts the login back as it was last told, and the break fails it.

## Not run

- The model: this unit changes no spec. Its checks are in the note of unit 4a.
- An older instance with a newer node. By the code it refuses the kind `accounts`, and its link is then
  stuck. No test shows it.
- Any real login, host or Claude Code. The tests use stand-ins and two homes in one test VM.

## Findings

### new-1. A test with a window of 50 ms failed once

In the first full run of unit 4b's gates, 1 of 4,591 tests failed: `refusals_once_test.exs:247`. It read
`unknown` where it expects `expired_unused`. The file then passed alone (9 tests), and the next full run on
the same commit passed (4,566 tests, 0 failures). The test gives a grant a real window of 50 ms. The log of
the failed run also says that a start waited 2,315 ms for a `caf.db`.

A slow disk is a likely cause, but no run proves it. I changed nothing. Recommendation: give that test a
clock that it moves itself, so its window does not end by real time.

### new-2. On macOS a node's check of a login asks the Keychain

**What happens.** A node runs `claude auth status` for each account when its link is first up. Before a
start or a resume, `Logins.usable/3` runs it again. Claude Code on macOS keeps a login in the Keychain and
runs the program `security` to read it (F-884, new-3). The operator's rule is that no real Keychain is
touched. This was found by reading. No node has run on a Mac.

**What the check would read for a lent account.** The login is lent as a file, `.credentials.json`.

- Recorded for unit 3, with 2.1.322 on macOS and a stand-in for `security` that answers "not found":
  Claude Code then reads the file. So for a lent account the Keychain has nothing to give, but it is asked.
- With a `HOME` that has no login keychain, the system opened a dialog on the screen (F-884, new-3). A
  service user may be such a case.
- Not known: which of the two wins when the Keychain has an item too, how 2.1.354 calls `security`, and
  what a real service user's Keychain answers.

**Can the check be left out for a lent account?** Yes, I think so, in both places.

- The instance sent the copy, so it knows that the host has it and when it ends.
- `Accounts.login/2` on the node says whether the file is there, and opens nothing.
- A login that the service refuses is not found by the check anyway: in unit 3's recording it exited
  0 with a token that had ended. The refused turn of an agent tells it, as a `lost` login.

The node must then know that an account is lent. Today only the instance does.

**The agent's own Claude Code** has the same question, and leaving out the check does not answer it. Each
run of Claude Code there may ask the Keychain. No variable that turns this off was found in either release
(F-884). A `security` of the node's own, first on the `PATH`, that always answers "not found" would keep
2.1.322 away from it, for that release calls it by name. 2.1.354 holds the text `/usr/bin/security`, and a
call by that path would pass it.

**Recommendation.** No node starts on a Mac until the operator has decided this. If lent logins are the
only ones there, decide two things together: no check for a lent account, and what stands in for
`security` for every run of Claude Code. Record 2.1.354 on macOS with a stand-in first. I built nothing.
