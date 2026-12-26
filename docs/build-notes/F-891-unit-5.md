# F-891 unit 5: the hooks on the node

On another host an agent's `PreToolUse` hook is answered by that host's node. It fails closed: only the
rules' word lets a call run. The workstation's hooks keep their behavior. This note has the model's
change, the shape and what is built: 5a, 5b and 5c.

## Built: 5a

- `Intake` takes `closed: true`, and the table under "`Intake` on a node" holds. `Intake.Plug` answers
  503 where a closed hook gets no word. 5c starts it with this option.
- A second post of a call's id joins the one being decided, and both get the answer. The rules are
  asked once. A post that breaks off leaves its rules running, and their word is stored for the next.
- The deny without a row says that the row may still come, to repeat once, and to stop and report it if
  it is refused again. It is logged once per session.
- `Store.Hushed` is the crash hiding that `Link.Wire` had, moved so that `Intake` uses the same. It hides
  a crash of `Intake` on the workstation too. The rules' own crash is hidden only on a node.
- The rules' crash is logged by its exception's name, with no message and no stack.
- `docs/design.md` and F-162's decision 9 name the exception for a node.

Checked: the tests of `caf_intake`, `caf_link` and `caf_store` pass, 374 in all, 13 of them new. The
crash test fails when the stack's arguments are left in, and when the state is. No other app's tests
were run.

## Built: 5b

- `Intake.closed_hook/4` is the program under "The hook program". `Accounts` writes it as the one
  `PreToolUse` hook when `intake:` has `closed: true`, for an app without `:pre_tool_use` too. 5c
  passes it.
- Its clock is the shell's own age by `ps`. No change of the host's clock moves it, and an age that cannot
  be read refuses the call. `ps` counts whole seconds, so the bound falls up to a second late.
- A word must also be a JSON object. Claude Code reads other text on stdout with exit 0 as no decision, so
  another program that took the node's port could let a call run with a plain page.
- curl ignores the person's `.curlrc` and proxy, so the secret goes to this host alone.
- The input reaches curl by the shell's builtin `printf`, so no argument holds the call or the secret.

Checked: the tests of `caf_intake` and `caf_accounts` pass, 291 in all, 8 of them new. They ran on Linux
only, with devenv's sh (bash) and curl. No other app's tests were run, and no real Claude Code took the
hook. One run failed 5a's busy-store test: the plug's own bound gave the 503 while `Intake` still tried
the store, which then took the rules' word, and the next post read it. That is right, so the test now
holds the store until `Intake` has dropped the call. It passed 6 times since.

## Built: 5c

- A node starts `Intake` with `closed: true`, the hooks' listener, the drain and `LoginEvents`. The
  listener serves the hooks alone: `/runs` is a path it does not know. The accounts there get 5b's hook.
- `NodeRules` is the table under "The rules on the node". It does not use the instance's wrappers, since
  they take a rule that raises as a pass. On a node a raise must reach `Intake`, which refuses the call.
- A heavy command is judged on what the call would run with, so a rule that corrects a call to a heavy
  one is denied too. An `ask` is denied as well: a person's yes would run it without a lease.
- An app says which calls it decides from the instance's state by `reads_instance/2`, a callback beside
  `pre_tool_use/3`. It is asked per call, because an app has one `pre_tool_use/3` for all its rules. A
  yes for the whole module would deny every call. The framework cannot see an app that says nothing.
- A node's config takes `tool_hooks` and `heavy`. The hosts that a heavy entry names are not checked
  there, so an app can give the instance's own list.
- `Logins.lost/4` refuses a lent account with `{:lent, name}`.
- A node has no mail context and no previous secret.

Checked: the tests of `caf_intake`, `caf_accounts` and `caf_logins`, those of `LoginEvents`, and four
test files of `caf_surface` pass, 535 in all, on the new base. In `node_test.exs` the hook that the
account's settings name runs in a real `sh` against a real node. No other app's tests were run, and no
real Claude Code took the hook.

## Built: 5d

- `Intake.Once` is the grant's row, in the table `intake_once` of the node's store: `free`, `held` by a
  call's id, `used` or `unknown`. The shape's `back` is `free` again, with the window it had.
- `Intake.give_once/3` stores one, for a closed `Intake` only. A call that the rules pass, allow or ask
  about takes it in the transaction that stores its `allow`. A deny and a correction leave it.
- A repeat waits while another call holds the grant. It is decided again once the grant is settled, or
  refused at its deadline.
- `Refusals.OnceEnds` is the reader, a part of a node only (`once_ends`). It reads the held calls' own
  transcripts, a subagent's in its own file, by the table in its module doc. It reads the agent's row
  before the file, so a line written at the process's end is not missed.
- A line that a later process of the session wrote is no evidence, since a resume writes one for a call
  that was cut.
- `unknown` and the fact `allow_unknown` are one commit. The fact names the grant, the account, the
  session, the call's id and the tool, and never the call's input.
- The grants of the workstation stay in `Intake`'s memory, as they were.
- No model changed. The reader looks only at calls that hold a grant, which is a part of the model's
  `EndRead`. The model's `LateRowBack` is not needed: a late take is settled by its line like any other.

Not built: how a person's allow reaches a node (unit 9), and what the instance does with the fact
(new-5).

Checked on the final code, on macOS: the tests of `caf_intake` (236) and `caf_refusals` (59), and
`node_test`, `config_test` and `surface_test` of `caf_surface` (149). All 444 passed. The run still
ended red under `--warnings-as-errors`: the compiler warns of a `send(…) && …` in `node_test`, a
line of the step before this one, which this step leaves alone. Format, both forced compiles and
`caf.deps` pass. No model file changed. Not run: the other apps' tests, and the real Claude Code.

## What an app declares for a node

| The app gives | What it is for | Without it, or until then |
|---|---|---|
| `tool_hooks` | Its rules, the same module as on the instance. They run on the node | No rule of the app runs there. Claude Code's own rules decide |
| `reads_instance/2` in that module | True for each call whose rule reads what only the instance has: its jobs, its queue, its records, its other agents | The framework cannot see it, and the rule runs on the node. There it finds no such part. If it raises or gives no answer in 5 s, the call is refused. If it takes the missing part as a yes, the call runs |
| `heavy` | Its heavy commands, the instance's own list | A heavy command runs on the node with no lease |
| `role: :node`, `commit`, `accounts`, `lent` | Unit 3's and 4's keys | The start is refused, or the account is not lent |

What a node denies today, whatever the app says:

| The call | Until |
|---|---|
| One that `reads_instance/2` answers true for | Unit 8 |
| One that matches `heavy`, also when the rule asks, or corrects a call to a heavy one | Unit 10 |
| One whose rule raises, answers out of shape, or takes more than 5 s | Stays |
| One of a session with no agent's row on the node | Stays |
| A background command whose stdin is open | Stays, as on the workstation |

A node also has no drain of a move (unit 15) and adds no mail context. So the app's side is one task: go
through each rule of `pre_tool_use/3`, and name in `reads_instance/2` those that read the instance.

## What the models lacked

| Spec | It lacked | Now |
|---|---|---|
| `Intake.tla` | The agent's row in the node's store | Rule 9: a call is allowed only while the row is there, read in the decision's own transaction. `OnlyKnown`, break `UnknownAsked` |
| `Intake.tla` | A node that has the call and hangs. The hook's bound passed only while it had no connection | The bound counts from the hook's start. No step of the node on a call in hand is assumed to come, and each call still ends (`NodeCallsEnd`). Break `BoundWhileApart` |
| `Intake.tla` | That the person is told of an unknown grant | `UnknownIsTold`, across a restart. Break `ToldInMemory` |
| `NodeSwitch.tla` | A repeated call was the same call, and found the old row | It has a new id and is decided anew. `RepeatIsNew`, break `SameId` |
| `NodeSwitch.tla` | The node's own deadline, and a bound while a node has the call | Both refuse. Break `OpenDeadline` |

Rule 5's evidence names the classifier too. `CallRuns` had that step already: Claude Code refuses the
call after the hook allowed it.

## The model checks

Fast configurations, one TLC at a time with one worker. The host was busy (load 99 to 216 on 12 cores), so
the seconds are high.

| Configuration | Distinct states | Before | Depth | Seconds |
|---|---|---|---|---|
| `Intake_NodeGrant` | 40,168 | 16,155 | 22 | 131 |
| `Intake_NodeSeat` | 38,832 | 17,170 | 22 | 120 |
| `NodeSwitch_Good` | 126 | 99 | 9 | 3 |
| `NodeSwitch_Bad` | 174 | 139 | 11 | 3 |

`bin/check-model Intake`: 38 of 38. `bin/check-model NodeSwitch`: 9 of 9. The five new breaks each fail on
their own rule: `BoundWhileApart` and `ToldInMemory` on a temporal property, `UnknownAsked` on
`OnlyKnown`, `SameId` on `RepeatIsNew`, `OpenDeadline` on `NotLetThrough`. After these runs only a comment
in `Intake.tla` changed.

The slow configurations have three calls and check the two new properties too. They ran on another host
with 4 workers, and both passed.

| Configuration | Distinct states | Depth | Seconds |
|---|---|---|---|
| `slow/Intake_NodeGrant3` | 1,580,542 | 29 | 1,828 |
| `slow/Intake_NodeSeat3` | 1,634,402 | 30 | 1,892 |

## The shape

### The hook program

- On a node `PreToolUse` is a `command` hook with `onFailure: "block"` and a `timeout` of 15 s. The other
  events stay as they are.
- It is `sh` around `curl`, as the start's hook is. The secret comes from its file by the shell's own
  `read` and reaches `curl` on file descriptor 3. The command's text names only the file.
- It reads the hook's input once. Then it posts, and posts again after a short pause, until 10 s after
  its start. Each `curl` gets only the time that is left. The call's `tool_use_id` is in the input, so
  each post has the same id.
- Only status 200 with a body is an answer, and is printed. Anything else is no word: an empty body, a 401,
  a 503, a broken connection. At the bound it writes the text to stderr and exits with 2.
- A secret's file that cannot be read refuses the call too. Today's hooks exit with 0 there.
- The text is always "caf gave no answer in time. Repeat the call."

### `Intake` on a node

One option, `closed: true`. Without it nothing changes.

| Case | Workstation | Node |
|---|---|---|
| The deadline (5 s) | Empty body | A stored deny with the text |
| The callback crashes, or answers out of shape | Empty body | The same stored deny |
| The callback passes | Empty body, no decision in the row | A stored `{}`: the rules have no objection, and Claude Code's own rules decide |
| A second post of the call's id | The row's decision, or an empty body | The row's decision, or it waits for the one being made |
| The store is busy past the deadline | Empty body | 503: no word, since nothing is stored |
| The node stops | Empty body | 503 for a `PreToolUse`, so the hook asks the next node |
| No row for the session's agent | The callback is asked, with no agent | A stored deny, and the callback is not asked |

A row that a restart left as held has no decision. The next post of its id is decided anew.

### The agent's row

`Intake` already takes `agent:`, a lookup by account and session. On a node it reads `Sessions`' own row in
`agents` of `node.db`, in the transaction that writes the decision. Unit 4 writes that row before the
process starts. Unit 5 writes nothing there and adds no table for it. Its tests write the row themselves
until unit 4d has landed.

### The rules on the node

- The app's `pre_tool_use`, `post_tool_use` and `stop` run as they are.
- The check of a background command's stdin runs. It reads only the call.
- A heavy command is denied with a reason, until unit 10.
- A move's drain does not run, until unit 15.
- A rule that reads the instance's state says so when it is registered, and is denied with a reason.
  Unit 8 gives it a way to ask.

### What an allow took

- The grant is a row in the node's store: bound to a call's id in the transaction that stores the
  decision, then `held`, `used`, `back` or `unknown`.
- The call's line in the transcript settles it. `permission-rule` and the classifier's three kinds
  (`automode-blocked`, `automode-unavailable`, `automode-parsing-error`) give it back. A result with no
  denial kind says used. `user-rejected`, a kind that is not known, and a process that is gone with no
  line say unknown.
- `unknown` is written with its fact for the instance in one commit (`Link.Node.write/2`), which shows it
  to the person. So a restart forgets none.
- How a person's allow reaches a node is unit 9's order. Until then the grant is given by a call on the
  node, in tests.
- No seat is built. No allow takes one today.

### A lent account

On a node only a `StopFailure` marks a lent account. `LoginEvents` runs there, and a mark from a screen
is refused for a lent account.

### Secrets

`Intake` hides its state, its last message and its stack's arguments in a crash. The secret goes to
`curl` only, and no function takes it with the command's text.

## The split

| Part | What | Lines | Needs |
|---|---|---|---|
| 5a | `Intake` closed: the table above, the deny without a row, the crash hides. The design's lines on decision 9 | 400 | Nothing |
| 5b | The hook program, and `Accounts` writes it for a node. Tested with a real `sh` and `curl` against a listener that is down, hangs, breaks and answers | 300 | Nothing |
| 5c | The tree: `Intake`, its listener and its drain on a node, the rules above, `LoginEvents` and the lent account | 400 | 5a, 5b, unit 4d |
| 5d | The grant's row, the reader of the evidence, the fact for the person | 450 | 5a; unit 4d, which starts `Transcripts` there |

5a and 5b can be built at the same time. The lines are guesses.

## Findings

### new-1. The hook's timeout must leave room for its last ask

What happened: today's tool hooks have a `timeout` of 10 s, and the closed hook holds a call for 10 s. Why:
with both at 10 s, Claude Code could end the program before it prints its text. The call is refused either
way, but the agent does not read what to do. What I did: the shape gives this one hook 15 s. What the
design should change: nothing.

### new-2. A row that says "passed" does not say who let the call go

What happened: today a pass by the callback, a crash of it and an answer out of shape are all stored as
`passed` with no decision. Why: on the workstation all three have the same effect. On a node only the first
is the rules' word. What I did: the shape stores a decision for each on a node. What the design should
change: nothing on the workstation.

### new-3. On the workstation a crash of the app's rules prints the call

What happened: the process that asks the app's `pre_tool_use` crashes with its own report, and that
report can hold the call's input. Why: only a node's ask catches the crash. What I did: nothing on the
workstation, since its hooks keep their behavior. What the design should change: decide whether the
report there also names the exception alone. It costs the stack that an app's author reads.

### new-4. What a hook's allow does before the classifier is not measured

What happened: the grant is stored as an `allow`, since a headless session takes a hook's `ask` as a
deny (F-660). Why: a node's agents are headless, and nobody there can answer. Whether the classifier
still refuses a call that the hook allowed is not measured. What I did: the reader takes such a refusal
as a call that never ran, so the grant is free again. What the design should change: unit 9 measures it
before a person's allow reaches a node. If the classifier refuses it each time, the allow has no effect.

### new-5. The instance must know `allow_unknown` before any node gives a grant

What happened: a node writes the new fact, and nothing on the instance applies it. Why: the instance's
end of the link is wired by a later unit, and a fact it cannot apply holds back all later facts of that
host. What I did: nothing gives a grant on a node outside the tests, so no node writes the fact. What the
design should change: the unit that wires the instance's end applies it and shows it to the person. It
lands before unit 9's order.
