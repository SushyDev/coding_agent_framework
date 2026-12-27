# coding_agent_framework: design

This is the plan the framework is built from. The order of its units is at the end; each unit
built so far has a build note in `docs/build-notes/`.

## What it is

A framework for running and supervising a tree of Claude Code agents on one workstation, spread
across several Claude accounts, with jobs and services on any number of hosts. It gives each
project:

- **a main session**: the chat a person works in, on the project's trunk. It moves from one
  account to another with one press, or on its own before a limit, and keeps its name and Remote
  Control. Main sessions of different projects talk to each other, and one can start a main
  session for a project that has none;
- **delegates**: real Claude Code sessions a main session starts through the framework, on the
  usable account with the most room, each in its own worktree. To the main session a delegate
  acts like a subagent: a brief goes in, a report comes back. Inside it, Claude Code's own
  subagents delegate further, on the delegate's account;
- **a tree that talks along its edges**: an agent talks to its parent and its children, and main
  sessions to each other, all through one strict set of tools; any agent can see the whole tree
  and each agent's state;
- **jobs and services on hosts**: a main session or a delegate runs a test, a build or a kept
  program on the workstation or on another machine, on an exact copy of its worktree;
- **tmux, dtach and git worktrees** working together on the workstation;
- **stacked pull requests** (`gh stack`) for a main session's work, merged into trunk, which the
  main session then pulls;
- **state for LiveView frontends** that never lags, drifts or shows what is not so;
- **a TLA+ model**, checked with TLC, of how tmux, dtach, Claude Code, worktrees, stacks, jobs
  and services fit together, written before the code it models.

A project declares itself as data: its repository, trunk, branch pattern, setup commands and the
checks its stacks must pass. The framework holds no project's policy.

## Concepts

Each word below names one thing, and the design, the code and the views use it only for that.
Where a later section defines a term in full, the entry here says it in short and names that
section. An app shows its own words; across the seam it uses these.

**Agents**

- **Agent**: a Claude Code session the framework runs and holds: a main session or a delegate.
  Every agent runs on the workstation, held by dtach.
- **Main session**: a top agent of a project, named by the app that starts it; a project may
  have several, one per piece of work the app runs (an epic, say). It runs Claude Code's terminal
  interface with Remote Control, because a person works in it. It sits on the project's trunk
  and does no work there itself: work happens in worktrees, and once merged, the main session
  pulls trunk, so it always holds the project's latest trunk. It is never archived; the
  operator alone ends one, once its delegates have ended (the tool `end`, F-143, F-519).
- **Delegate**: an agent a main session starts through the framework, on any account, in its
  own worktree. By default it runs headless: it reads JSON messages on stdin and writes JSON
  events on stdout, and nothing reads its screen. Started `interactive: true`, it runs Claude
  Code's terminal interface as a main session does, held the same way, so a person can attach
  and type, and what the framework hands it goes in as a main session's does, but it never has
  Remote Control (F-275): a person looks at it through the app's panel. It acts like a subagent
  of its main session: it gets a brief and gives its reports.
- **Builder** and **reviewer**: roles an app gives the delegates it starts, not kinds the
  framework knows. A builder is a delegate that does the work; a reviewer is a delegate that
  checks it. Every delegate, whatever its role, asks for its start's lease in the `Scheduler`'s
  class `delegate` ("Classes" under "A lease"). A record's `role: builder` means any delegate
  that builds the feature ("Records"). `delegate`'s `review` option, a fresh reviewer that is
  read-only by its launch and checks against an acceptance list the builder cannot edit, is
  decided and not built ("The agent's surface").
- **Operator**: a person or the app acting on agents from outside the tree (from a view, say).
  It acts through the same checks and claims as a parent, as a parent of every main session and
  so of every agent, and every act names it as the actor.
- **Subagent**: Claude Code's own subagent, run inside an agent by Claude Code, on that agent's
  account. The framework does not start subagents; it reads and counts them.
- **Parent** and **child**: the link between two levels. A main session is the parent of its
  delegates, and a delegate the parent of its subagents. Neither word names a kind of agent.
- **The tree**: every project's main session, its delegates and their subagents. Main sessions
  are its roots.
- **Brief** and **report**: the first message a delegate is given, and its last reply, which
  goes to its parent.
- **Message**: text one agent sends another along an edge of the tree with the `message` verb,
  stored before it goes and delivered once ("Messages" under "Agents working together").
- **Notice**: a delivery from the framework itself, sender `framework`, telling an agent about
  another (a child idle with no report, a turn that ended with no result); no turn answers it.
- **Ask**: an agent's question to a person through the `ask` verb. It opens a prompt, and the
  person's answer comes back to the agent as a delivery ("An ask" under "Agents working
  together").
- **Widget**: how a panel shows a text no person typed: a delivery, a compact summary, or a
  block Claude Code writes into a prompt, each as one envelope `%{v: 1, kind, ref, at, source,
  data}` (`CodingAgentFramework.Widget`; "Widgets" under "Records").

**Machines and work**

- **Workstation**: the person's computer. Every agent, the framework, its tmux server, its
  dtach directory, every checkout and every worktree are on it.
- **Host**: a machine that runs jobs and services for agents, reached over ssh, or the
  workstation itself. No agent ever runs on a host other than the workstation.
- **Job**: a one-off command an agent runs on a host, on a copy of its worktree, ending with an
  exit code and a log, such as a test run or a build.
- **Service**: a program an agent starts on a host and keeps running, such as a dev server or a
  database, held by dtach, owned by one agent at a time, with a log.
- **Copy**: a host's copy of one worktree, kept in step by rsync before each job or service
  starts: every file git does not ignore, edits not yet committed included, but none in a
  fetch's temporary folder (F-655), as a git checkout of the worktree's head with the
  worktree's index. Build outputs stay in the copy between runs, except in a folder gone from
  the worktree, which goes from the copy whole. Nothing comes back from a copy but the paths a
  job names to fetch.
- **Pool host**: a host set up by the `nix/host` flake and marked `pool: true`, whose beat the
  framework reads; the `Scheduler` grants a pool run to whichever pool host has room ("Hosts",
  and "The pool" under "A lease").
- **Resource** and **lease**: a resource is a thing with a capacity the `Scheduler` counts (an
  agent's seat, a heavy slot, a lock). A lease is one grant of a resource's capacity units to one
  holder, asked before the work starts and released after ("A lease").
- **Slot**: one capacity unit of a host for heavy runs; each host's slots are counted apart
  ("Slots per host" under "A lease"). A **seat** is one capacity unit for agents.
- **Heavy command**: an agent's `Bash` command that the app's list names as heavy; the framework
  rewrites it into a wrapper that takes a slot's lease before it runs ("Intercepted, not
  added").
- **Landing**: the job that merges a stack into trunk, which the app runs; the main session pulls
  trunk after it.
- **Gate**: one check a unit or a landing must pass, run as a heavy command or a job. The
  `Scheduler`'s own checks are the **budget check** and the **pressure check**, never gates
  ("The pressure and budget checks" under "A lease").

**Accounts**

- **Account**: a Claude account, known by its own config directory under the framework home.
- **Allowance**: an account's weekly share of use. Agents are balanced across accounts by it: a
  main session on one account starts a delegate on another. A subagent runs on its agent's
  account.
- **Move**: ending a main session on one account and resuming it on another.

**Code**

- **Project**: a repository and its trunk, declared as data.
- **Trunk**: the project's main branch, such as `main`.
- **Checkout**: the framework's own clone of a project's repository, on the workstation, at
  `<home>/checkouts/<dir>`, `dir` being the project's `dir:` or by default its repository's
  name (F-156), so a `CLAUDE.md` that imports a sibling repository's file by relative path
  finds it among the checkouts as among the person's own clones; made once from the project's
  repository. Two projects never name one directory, and a directory has one owner on a home
  (F-229): a project whose path a checkout row of another project holds, from an earlier
  config, is refused, and a directory there whose `origin` is not the project's is never taken,
  but reads `failed` for a person to decide. `dir:` is how two origins of one name get a
  directory each. A project's
  repository is the remote its stacks land on (its `origin`), never the person's own clone, so
  the pull after a landing pulls what landed. The main session runs
  there on trunk, and every worktree of the project is made from it. The framework never runs
  git in the person's own clone.
- **Worktree**: a git worktree of the project's checkout, on one branch, on the workstation,
  under the framework home; each delegate has its own.
- **Stack**: a chain of branches and pull requests (`gh stack`) that lands into trunk.
- **Unit**: one build branch of work with its tests and docs, reviewed once and merged as one
  pull request ("Order of the first units"). A unit builds part of a feature; it is not a
  record. "Unit" alone means only this: a resource's share is a **capacity unit**, and a unit
  systemd runs is a **systemd unit**, each written in full.

**Records** ("Records")

- **Record**: a numbered thing agents and the operator create and link, so a request is kept even
  when a chat is compacted. It has one of four kinds, each with its own key.
- **Feature** (`FEAT-n`): a piece of work a person asked for, with a status that moves from
  `triage` to `landed`.
- **Knowledge** (`KB-n`): an article that states something learned.
- **Proof** (`PRF-n`): the evidence that a feature works, linked to it by `proves`.
- **Release** (`REL-n`): a record that `contains` the features shipped together. A version of
  Claude Code is written "Claude Code version", never "release", in text. Code names keep
  `release`: the option, the row column and `Inlet`'s `:no_release` and `{:unknown_release, r}`.

**Holding and viewing**

- **Embedding app**: the Elixir application that runs the framework's parts in its supervision
  tree and hands them their settings. The framework is a set of libraries; it starts nothing of
  its own.
- **Framework home**: one directory per framework instance, on the workstation, given by the
  embedding app. It holds each account's Claude config directory, the dtach directory, the checkouts,
  the worktrees and the SQLite files. The framework never reads or writes `~/.claude` or any config directory
  outside it. Every tool the framework runs keeps its state there too (F-155, the operator's
  rule: the framework needs only a system with nix; devenv brings every program, and every
  program's data stays in the home, never in the person's own folders): the GitHub CLI's login
  (`<home>/gh`, its token a file there and never the OS keyring), git's global config with the author agents commit as and its signing key
  (`<home>/git/`), ssh's config and known hosts (`<home>/ssh/`), the XDG directories
  (`<home>/xdg/`), and each checkout's agent memory (`<home>/memory/`). `ToolHome` names them.
- **Server**: a tmux server, `tmux -L <name>`. Pane ids are unique only within one server, and a
  restarted server counts from `%0` again.
- **Viewer**: the tmux pane that shows a held agent: a main session's own screen (`dtach -a`),
  or a readable rendering of a delegate's event log. It can die, be reopened or be opened twice;
  the agent runs on.
- **Claim**: an actor's hold on one of its targets (a child, a service, a broken state), in one
  state, taken before an act, so that only one act on that state runs. Every claim is a row in
  `Acts`, whoever the actor: an agent's fix, the operator's act, a recovery. A claim fences
  only the acts that claim the same state, so every act that changes a delegate's row claims
  one key, `Delegates.fix_state/3`'s state, read the same way by each path: its parent's or
  the operator's fixes, the inbox's `end`, way out and `leave`, and its own end. While one is in
  flight, any other is refused `{:claimed, by}` (F-569, `DelegateClaim.tla`). Each path takes it
  through `Acts.fix/6`, but the own end, which claims it inside `Delegates`. A move of a
  delegate claims that key too (F-580): MCP's `move` reads it and `Mover` claims it as the
  move's act (`key:`), refused `{:claimed, by}` while another path holds it. The move holds it
  from its answer until its act settles, while the process stops and starts under it: while
  the act is open, `fix_state/3` answers `{:claimed, by}`, the move's actor, to every path.
  Once the act settled, moved, refused or unknown, the state names that move (`moved`), so the
  key the move kept is never the one the next act claims. A main session's move, and the limit
  healer's of any agent, still claim a key of their own (F-580's new-1 and new-2).
- **Delivery**: text the framework hands an agent (a message, a reply, a notice, a report, a
  delegate's brief and its word to go on after a resume, the app's word), one row in `Mailbox`,
  marked before it goes and settled from evidence after (F-122's new-4). A message's row is
  stored with kind `msg`, and an ask's push to its main session with kind `notify`; a later unit
  renames them `message` and `notice` (`docs/research/taxonomy.md`, R6). How
  it goes in is its **transport**: a `Stream` line, the waiter's answer, the `Inlet`'s checked
  write, the prompt argument of an interactive session's start (`launch`), or the answer of a
  waiting `run_delegate`.
- **Hold**: a request held open with a deadline, answered exactly once by a named decider, and
  settled when its holder dies. `Intake` keeps seven kinds.

**Boxes and verbs** (F-162)

- **Box**: one of the seven single-purpose parts the framework is seen as from outside ("The
  boxes"), with a handful of public functions, the tables it owns and the spec that is its
  contract. The parts below are inside the boxes, and no box reaches into another but through
  its interface.
- **Verb**: one of the tools an agent sees beside native Claude Code ("The agent's surface"):
  `delegate`, `message`, `ask`, `look`, `wait_for` and `serve`, and the fixes on its own
  subtree, `interrupt`, `resume`, `end` and `move`. A verb takes options rather than becoming
  more tools.
- **Intercept**: the framework's answer to a native tool call by a hook (`PreToolUse`'s
  decision or `updatedInput`, `additionalContext`), so the agent goes on with the tool it
  already knows.
- **Fact**: a recorded thing that happened, never changed: a row's status written, kept in its
  table's history by the row's writer, or an outside event, kept in the `Ledger`'s `facts`.
- **Act**: the `Ledger`'s other kind of row: one fix, recovery, kill, resume, start or raised
  error by an actor on a target, written before it acts and settled after ("An act"). A verb's
  `act:` option (an extension's `records(act: move)`) names the action
  the call takes, and need not write an `Acts` row.
- **Prompt**: anything waiting on a person or on an agent's parent, at any depth of the tree (a
  permission request, a question, a startup dialog, a plan to approve, a remedy not on the
  allow-list), one row in `Prompts`, answered once from one place. Text a person types into
  Claude Code is **typed input**, not a prompt.
- **Agent process**: the one BEAM process that owns one agent's row and life, under a dynamic
  supervisor; the agent itself, Claude Code, runs outside the BEAM under dtach.
- **Subscription**: an agent's `wait_for` on an event, one row in `Mailbox`, fired once and
  delivered as any row is.
- **Symptom**: a named bad state the `Watch` reads from facts and acts (an idle delegate its
  parent was not told of, a session stuck on a dialog), with its evidence.
- **Remedy**: an act on a symptom's target that a person approved for that symptom, taken once
  per state, verified after, and capped per hour.
- **Extension**: a bundle an app registers to give agents a power of its own (a knowledge base,
  an issue tracker): at most one verb, a skill, context at the right moment, events in and
  guards, scoped per role and project.

## The parts

### Principles

Every part follows these, and a unit that cannot is a finding, not an exception.

1. **An agent sees native Claude Code and the verbs, and every tool call is checked before it
   runs.** What it already does (its own Bash, background commands, subagents) is intercepted,
   not replaced, by policies that are the app's data, correcting a call rather than refusing it
   where they can; what is not its to do is not on its list.
2. **Every act is a row before it acts, and the `Ledger` is the only truth**: a claim, a
   delivery, a lease, a remedy, a tool call's decision, written first, settled by evidence
   after; recorded real runs are replayed against new code in the gates.
3. **Every protocol is modeled before it is built, and enforced as modeled**: one mechanism is
   one spec that others instance or read, and each verb is legal only where the spec's
   transitions allow it, refused with a reason elsewhere.
4. **One writer per row, one interface per box.** Only the owning part's functions read or write
   a row, and one process runs them (the table's part, or an agent's own process for its row); a
   box is read and driven only through its interface, and what is inside may change without its
   users knowing. The one other process that runs them is `Link`, for what a fact from another
   host changes ("Inside the boxes").
5. **Every outcome is explicit**: `{:ok, …}`, `{:refused, reason}` or `{:unknown, reason}`, with
   a finite timeout. No hidden retry, wait or fallback. A stated bound is a bound by the clock:
   a wait takes its deadline once (`System.monotonic_time`, or one sleep of the whole bound in a
   host's shell) and checks it, and never counts tries or sleeps, which wake late under load
   (F-216, F-217). A deadline that lives only inside one call is on `System.monotonic_time`, so
   a step of the OS clock does not move it; one a row keeps (`start_until`, `deadline`,
   `end_until`) is on OS time, or a part's `clock:`, since it must outlive a restart (F-218).
6. **Nothing by guesswork.** Work is placed by a lease, acted on by a claim, ended by its pid and
   start time, and answered by its named decider or a person; never by a pattern, a timer alone
   or a screen read once.
7. **Metrics are folds of what is recorded, and healing is bounded.** Every symptom is detected
   and kept with its evidence; a crash of the framework's own code is restarted by OTP within a
   budget; a bad state outside is acted on only by a remedy a person approved, once per state,
   capped; everything else is a prompt to a person.
8. **Nothing global, and a crash stays local.** Every box is per instance, started by one
   supervisor from one config; each agent, host and account has its own processes, and a
   restart re-adopts from the row, never relaunches.

### The boxes

Seven boxes, each named by what it does for its user. Each is a small interface over a
reliable, modeled inside. The columns say what is public; everything else in the box's apps is
internal: still `def` where Elixir needs it, but `@moduledoc false`, and the boundary gate
(`mix caf.deps`, B2 below) refuses a call into it from outside the box.

| Box | Does, for whom | Interface | Owns | Contract | Holds today's apps |
|---|---|---|---|---|---|
| **`Sessions`** | runs a Claude Code session and reaches into it, one agent process per agent: start, resume, stop, move, a dialog's press, a held hook's answer, a line into its turn; for `Team`, `Mailbox`, `Prompts` and `Watch` | `start/2`, `read/2`, `hand/3`, `PaneWatch.watch/3`, `PaneWatch.unwatch/3` | `agents` (each row written by its agent process), `intake_events`, `stream_delegates`, the readers' tables | `Start`, `Agent`, `Move`, `Dialog`, `Stream`, `Intake` with `Hold`, `PaneWatch` | `caf_sessions`, `caf_mover`, `caf_stream`, `caf_inlet`, `caf_screen`, `caf_intake`, `caf_registry`, `caf_transcripts`, `caf_sampler`, `caf_cli`, `caf_accounts`, `caf_tmux`, `caf_pane_watch` |
| **`Mailbox`** | hands an agent text once, in order, into an ended turn, and fires what it waits for; for `Team`, `Prompts` and `Watch` | `send/3`, `subscribe/3`, `read/2` | `messages`, `subscriptions` | `Delivery` | `caf_mailbox` |
| **`Prompts`** | everything waiting on a person or a parent, at any depth, answered once from one place; for the app and `answer` | `open/2`, `answer/3`, `read/2` | `prompts` | `Prompt` (new, B1), instancing `Hold` and `Claim` | `Mailbox`'s asks, `Sessions.Dialog`'s answers, `Intake`'s permission answers (their mechanisms stay where they are) |
| **`Team`** | the tree: who works for whom, what each may do, and the verbs; for agents and the app | `operate/4`, `tree/2`, `tools/2` | `delegates`, `checkouts`, `main_starts`, `mcp_tokens`, `mcp_calls`, `extensions` | `Delegate`, `Team`, `Checkout` (`Stack` when built) | `caf_delegates`, `caf_mains`, `caf_grants`, `caf_mcp` |
| **`Scheduler`** | admits work in order, within capacity and allowance, on an account; for `Team` and `Hosts` | `request/2`, `read/2` | `leases` | `Schedule` | `caf_scheduler`, `caf_usage` |
| **`Hosts`** | runs commands and services on any host, in a copy of the worktree; for `Team` | `run/3`, `serve/3`, `send/3`, `restart/2`, `stop/2`, `hand/3`, `read/2` | `copies`, `jobs`, `services` | `Copy`, `Shell` | `caf_copies`, `caf_jobs`, `caf_services`, `caf_runs` |
| **`Watch`** | shows what runs, measures it, and heals only as approved; for the app and `look` | `view/2`, `metrics/2`, `digest/2`, `remedies/3`, `clear/3` | `remedies` | `Heal` (new, B1) | `caf_tracker`, `caf_recoveries` |

Under the boxes is a base every box stands on: `caf_shell` (`Shell`, `Programs`,
`Shell.Reaper`), `caf_tool_home` (`ToolHome`: where every tool the framework runs keeps its
state, in the home; pure, using only `caf_shell`), `caf_holder` (`Holder`, `Holder.Process`),
`caf_store` (`Store`, `Reader`) and the **`Ledger`** (`caf_acts` and `caf_cues`): every act and
fact a row, and a cue per write.
It is the floor, not a box: no agent sees it, and the app reads it only through its own surface
(`query/2`, `subscribe/2`). Its contract is `Claim.tla`.

What each interface does:

- **`Ledger`** (the base). `claim(ledger, %{actor, target, state, act})` answers `{:ok, id}` or
  `{:refused, {:claimed, by}}`; `settle(ledger, id, outcome)` by `Acts.answered/4`'s one rule;
  `record(ledger, fact)` writes a fact from outside (an extension's event) with a cue;
  `query(ledger, filter)` reads acts and facts; `subscribe(ledger, topics)` sends the caller a
  cue per write, `{topic, ids}`, never the data. A status fact is written by the table's own
  writer: `Store` appends it to that table's history (`<table>_facts`) in the transaction of
  each status column it changes, so a table that keeps one row per thing still has its history
  and every table keeps one writer; `query` reads the histories through their owners'
  metadata, as the `Tracker`'s sources do (F-162's new-5).
- **`Sessions`.** `start(sessions, spec)` starts or adopts a session by its spec (kind, name,
  parent, project, account, launch, first row);
  `read(sessions, name_or_filter)` the agent row, its turn state, its screen or rendered log,
  its transcript from an offset, and the evidence a delivery settles by; `hand(sessions, name,
  row)` hands one marked row to the session by the transport its kind chooses, and answers
  sent, refused or unknown. Hooks come in here, and the policies other boxes give at start (the
  app's `PreToolUse`, a move's drain, a budget, an extension's guard) decide them. Whatever
  waits on a person (a held permission request, a startup dialog) is opened in `Prompts`, and
  its answer comes back through `Team.operate/4`, as the `answer` fix.
  `PaneWatch.watch(watch, agent, subscriber)` and `unwatch(watch, agent, subscriber)` send a
  subscriber what the agent's pane shows it doing, as `pane.activity` events, for the chat that
  is open. The watch is lossy, has one reader per agent, reads at most four times a second, and
  reads nothing with no subscriber (F-750, `PaneWatch.tla`). The tree starts one `PaneWatch`
  per instance, last of its parts, except with `agents: false`. Its `locate` reads the agent's
  row on a connection of its own, for the release its running session started with and its
  session (F-768). The app only calls `watch_pane/3` and `unwatch_pane/3`. `watch_pane/3`
  answers the `PaneWatch`'s pid: its subscriptions live in memory, so the app monitors it and
  watches again at its `:DOWN`. The same reads send the reply being written, before the
  transcript has it, as `pane.partial` events: a reply's partials, then its final with the
  transcript's text, or with no uuid when its turn ended first (F-751, `PanePartial.tla`).
- **`Mailbox`.** `send(mailbox, %{from, to, kind, text, key})` stores a row (a message, a
  reply, a notice, a brief, a report, a word to go on, a prompt's answer to an agent that
  asked); `subscribe(mailbox, agent, event)` stores a subscription; `read` is a row's status, a
  reply's text and the open subscriptions. It marks, hands through `Sessions.hand/3` and
  settles by `Sessions.read/2`'s evidence.
- **`Prompts`.** `open(prompts, prompt)` stores a prompt under its owner's key, so one state is
  opened once: the asker's path in the tree (main session, delegate, its Claude Code
  subagent), the kind, the question, the options, a default, a deadline and the owner (the box
  whose mechanism applies the answer); `answer(prompts, id, %{by, choice, text})` is the one
  answer function, for a person through the app, or a parent through `answer`; `read` the open
  prompts by path, kind or age. Every write cues the topic `prompts`, so an app renders one
  inbox ("Prompts" below).
- **`Team`.** `operate(team, actor, verb, args)` is the one entry for every verb, whoever the
  actor: an agent (by its token), the operator, the app, or the `Watch`'s healer. It checks the
  edge (`Grants`), takes the claim, asks the `Scheduler`, and drives the other boxes.
  `tree(team, opts)` is the tree; `tools(team, agent)` is the verbs and extension verbs that
  agent sees, for its MCP endpoint.
- **`Scheduler`.** `request(scheduler, request)` as "A lease" says; `read` the leases, the
  queue and the gates. A release is internal: the owner's row ending, read from the `Ledger`'s
  facts.
- **`Hosts`.** `run(hosts, owner, %{host, argv, timeout, class, fetch})` a job under a lease;
  `serve(hosts, owner, %{name, argv, host, forward, keep})` a service; a service's fixes
  `send(hosts, name, input)`, `restart(hosts, name)`, `stop(hosts, name)` and `hand(hosts, name,
  to)`; `read(hosts, name, what)` a
  log from an offset or the rows. A wait on a service is a subscription in `Mailbox`, fed by its
  facts (B9).
- **`Watch`.** `view(watch, scope)` the `Tracker`'s fold for a view and for `look`;
  `metrics(watch, query)` a named metric over a window; `digest(watch, window)` the symptoms and
  their counts, worst first; `remedies(watch, :list | {:approve, symptom, remedy, cap} |
  {:revoke, …})` the allow-list, widened only by the operator and narrowed on its own when a
  remedy fails; `clear(watch, symptom, by)` a person's clear of a symptom that waits on one.

**Measured today** (F-162): 29 library apps and `caf_example`; 577 public functions in the
libraries (OTP callbacks left out), from 3 in `caf_screen` to 79 in `caf_sessions` and 53 in
`caf_mailbox`; 142 pairs of apps that call each other, by about 770 call sites; 25 MCP tools,
two of them the operator's alone; an embedding app that wires 25 children by hand in a 612-line
supervisor module, 1,766 lines in all; 15 specs, 8,935 lines; one `Sessions` process for every
agent. The seven boxes' interfaces are 26 functions, and the `Ledger`'s 5 in the base. What
becomes internal: every function of `Stream`, `Inlet`, `Screen`, `Intake`,
`Registry`, `Transcripts`, `TmuxSampler`, `Tmux`, `ClaudeCLI`, `Accounts`, `Mover`,
`Delegates`, `Mains`, `Grants`, `MCP`, `Jobs`, `Copies`, `Services`, `Usage`, `Recoveries` and
the `Tracker` but through their box's interface; `Sessions`' 79 become 4, `Mailbox`'s 53
become 3.

The boxes call each other along few arrows: `Team` drives `Sessions`, `Mailbox`, the
`Scheduler` and `Hosts`; `Mailbox` hands rows through `Sessions`; `Hosts` asks the
`Scheduler`; `Sessions`, `Mailbox` and the `Watch` open prompts, and `Prompts` hands each
answer to its owner through `Team.operate/4`; every box records in the `Ledger`; the `Watch`
reads the `Ledger` and acts only through `Team.operate/4`, as an actor with the same checks and
claims as the operator.

**Contracts and one composed spec** (decided). Each box's spec states its contract: what the box
promises at its interface (a row delivered at most once and only into an ended turn; a lease
within capacity; a prompt answered once by its rightful answerer) and what it assumes of the
boxes it calls. One composed spec, `Boxes.tla`, checks the boxes together through those
contracts, not their insides: a delivery during a move, a lease held across a dialog, a prompt
across an agent's restart, a remedy racing a parent's fix, and restarts of one agent and of the
whole. Faults that show only when protocols meet are checked there, and because it composes
contracts rather than whole specs, it stays small enough for TLC.

### The agent's surface

Small is not weak. An agent keeps full control of its own subtree: it starts, briefs, messages,
interrupts, answers, resumes, stops and moves its own delegates, runs and holds services, and
sees the whole tree. What leaves its list is only what is not its to do (another subtree's acts,
the operator's) and what the framework already does for it deterministically (a lease, a
resume after a kill, a reconnect, a placement).

An answer's size is paid on every later turn: it stays in the agent's context and is read again
as cached input until a compaction (F-428's new-4). So a read answers by default the least that
serves the decision, and the rest on request (`look`'s `events` and `raw`, F-435).

**The verbs**, each one obvious job with options, served by `Team.operate/4`:

| Verb | Job | Options | Replaces today's tools |
|---|---|---|---|
| `delegate(brief, opts)` | hand off work and get the report | `project`, `branch`, `model`, `effort` (`low`, `medium`, `high`, `xhigh` or `max`, as `claude --effort`; built, F-200), `interactive`, `wait` (seconds to hold the call for the report), `review: true` (decided: a fresh-context reviewer, read-only by its launch's settings, not by its brief, checks the work against the brief's objective and an acceptance list stored as data the builder cannot edit, runs the checks itself, and its verdict goes up with the report; a builder's "tests pass" is a claim, not a verdict), `variants: n` with `select:` (decided: `:review`, `:gates` or an app's check, and `take: :first_passing \| :compare`; refused `{:refused, :no_selector}` without one; all variants under one shared budget), `budget` and `steps` (decided: tokens, cost, time and a cap on tool calls; reaching one is told to the parent and counted, never a kill), `fresh` (decided: a context reset of the branch's delegate, whose new session's first prompt is the brief, the progress note the agent keeps in its worktree, the branch and its last results, all recorded in the `Ledger`; not a prose summary), `main: name` (a main session of a project, no report) | `start_delegate`, `run_delegate`, `start_main` |
| `message(to, text, key, ref, quiet, mode, wake)` | say something along an edge; `mode` `now`, the default, puts it into the target's running turn at its next tool call (`next_turn` waits for the turn's end); a `key` (at most 128 bytes, per sender and recipient) makes a send again after `unknown` safe; `ref` names the unit or record it is about and `quiet` marks a progress report, both carried in its widget ("Widgets"); `wake: false` stores it quiet, to go in with the target's next waking row, or as a `now` row at a running turn's next tool call (F-488, F-591) | `urgent` (a nudge: interrupt, then this message ahead of every due row, as one checked step) | `message` |
| `ask(questions)` | ask a person; opens a prompt, and the answer comes as a message ending with its marker `[answer <id> <uuid>]` ("An answer's marker" below) | as today | `ask` |
| `look(target, opts)` | see the tree, an agent, a service; read the stored answer to your ask by its id (`ask`, F-468) | `what`: `tree`, `state`, `screen`, `transcript`, `diff`, `cost`, `leases`, `stuck`, `logs`, `services`; `from` or `before` a cursor (a transcript answers conversation entries, F-435), `events` and `raw` for the log and the bytes; `all` | `agents`, `look`, `screen`, `transcript`, `services`, `service_logs` |
| `interrupt(target)`, `resume(target)`, `end(target)`, `move(target, to)` | the fixes on its own subtree, each its own tool | `interrupt` is a pause: the turn ends, and the agent waits for its next row; `answer` answers a child's open prompt by id and label, through `Prompts`; a context reset is `delegate`'s `fresh`; a service's fixes stay `service_send`, `service_restart`, `service_stop` and `service_hand` | `interrupt`, `answer`, `resume`, `end`, `move` |
| `wait_for(event, opts)` | be told when something happens, never poll | `event`: a delegate idle or its report, a job done, a service's line, port or exit, an answer, and an extension's events (a CI run, a review, a merge) | `service_wait` |
| `serve(name, argv, opts)` | hold a program that outlives a turn | `host`, `forward`, `local`, `keep`, `timeout` | `service_start` |

`wait_for` answers at once with the subscription's id; when the event fires, the agent gets one
message, so an idle agent wakes to it and no agent ever polls. An event that already happened
since the moment the call names fires at once.

**A call that answers at once** (F-709, `Later.tla`, `MCP.Later`). An agent's `end` of a
delegate, and `records` with a `then` step, held the agent's turn for their whole act: an end
took 13 s at the median and up to 50 s, and a records call with a `then` up to 57 s. Each now
answers `ok{call, outcome: message}` (an end adds its `claim`) once it can no longer be refused
early: an end once its claim is taken, a records call once its args read well. A refusal before
that point is still the call's answer. The outcome, the same value the call would have
answered, then comes as one message from the framework, `Outcome of your <tool> call <id>:
<json>`. The call's row in `mcp_calls` is written `later` before the answer, and `answered` after
the message is stored. The message is stored under the key `mcp-call:<id>`, and `Mailbox`
stores one row per key. At start, `MCP` sends each row still `later` the outcome `unknown{cut}`
under that key, so a worker the restart killed loses no outcome, and one that ran on adds no
second message. The message is stored before the row closes (`OwedOrStored`), so a delegate's
report can wait for such a call: it looks at the row first and at the message after (F-983).
The message is a `now` row (F-859), so a caller whose turn still runs reads it at
its next tool call. An outcome `Mailbox` did not store is logged with its call's id. The operator's calls answer their outcome as before, since no message reaches
the operator. An extension's tool opts in with `later`, a function of the args. A plain
`records` read stays synchronous.

**A call whose caller is gone** (F-853, `LateCall.tla`). While the app restarts, a tool call
can wait in the listening socket's backlog past its client's timeout. At that timeout the
client closes its connection and reads "timed out", and it may make the call again. So
`MCP.answer/6` checks the caller once the call's row is written `called`, just before the act.
The endpoint reads the connection's TCP state from the kernel, which takes no byte from the
socket. A closed or reset connection is gone: the call is refused `caller_gone`, nothing acts,
and its row is `answered` with that refusal. An open connection waits, and its call acts. A
state the endpoint cannot read lets the call act, and the row's `client` says why. The check
cannot see a client that gives up after it, while the act runs. That client reads "timed out"
for a call that acted.

An agent's `start_delegate` takes the same path (F-708). Over the 7 days to 2026-12-19 it had
2601 calls, 8 s at the median and 300 s at the 95th percentile, 24.8 hours of blocked turns.
178 of them hit the start's 300 s bound and answered `unknown{timeout}`. Its point is the write
of its `starting` row, the claim of the delegate's name: `Delegates.start_delegate/7` calls
its `claimed:` with the row's id and the name, before the lease and the launch. The call then
answers `ok{delegate, act, call, outcome: message}`, `act` the row's id. Its message carries
the start's answer as before: `ok{delegate}` once started (with `queued` or `waiting`, whose
own outcome still comes later as a notice), the refusal, or `unknown` with its reason, such as
`{timeout, 300000}` at the start's bound. A refusal before the row, such as a bad argument, the
cap or a delegate already running, is the call's answer. `wait: true` holds the call for the
outcome, as before, and so does the operator's start.

**The verbs are the model's monitor** (decided). Each verb's act is legal only in the states the
spec's transitions allow it from: a `resume` of a delegate that is running, a `message`
along no edge, an `end` before the report is handed, a `delegate` under a parent that ended.
`Team.operate/4` checks the act against the target's state, read before the claim, and refuses
anything else with `{:refused, {:not_legal, state, act}}`, so the protocol checked in TLC is the
one enforced at run time. The table of legal acts per state is written once beside the spec it
comes from, and a test checks it against the spec's actions, so the two cannot drift. Today's
`fix_check/2` and `Grants` checks are its first rows.

**Every tool call is checked before it runs** (decided). The framework's `PreToolUse` hook sees
every call of every agent and answers by policy: allow, correct (`updatedInput`), deny with a
reason that names what to do instead, or hold for a decider. Policies are the app's data, per
role and project, beside the extensions' guards; the framework's own (a move's drain, a budget,
a heavy command's wrapper) are policies too. Each decision is a row, written before the
answer, so every check is counted and replayed. A rule that must never be broken is a
permission deny rule in each agent's Claude Code settings, from the app's config, which Claude
Code enforces itself and which holds while the framework is down (decided, F-162's new-9);
hooks keep the soft and helpful work (corrections, context, counts, leases) and fail open. On
another host's node `PreToolUse` alone fails closed (the operator's decision, F-891 unit 5): a
call runs only by the rules' stored word, and is refused after 10 s without one. No hook waits
for a person on a node, since nobody there can ask one (unit 9c): a denial by the classifier
stands at once, a `PermissionRequest` goes on without the hook, and a `Stop` at the cap ends the
turn. The row's actor is `nobody`. No
supervised session is launched with `--bare`, which skips hooks.

**Intercepted, not added.** Native Claude Code goes on as the agent knows it, with the
framework's hooks deciding:

- a heavy `Bash` command is rewritten (`updatedInput`) into a wrapper that takes a lease, runs
  where the `Scheduler` places it, streams its output and exits with its code (F-157), so the
  `run` tool goes once that is built. Built in F-171 on the workstation (`Runs`): the app's
  list of heavy commands (a pattern and a class each) rewrites a matching call, after the app's
  own callback lets it run, the pattern anchored at the command's start (it begins with `^` or
  `\A`, F-348, and is compiled with PCRE's `anchored` option, so every branch matches only
  there, F-349; an entry out of shape is `{:bad, :heavy, {reason, i}}`, `reason` one of
  `:entry`, `:regex`, `:unanchored`, `:host`, `:forwards` and `i` its index) so a heredoc's
  body or a `grep`'s argument that holds its words never matches, into
  `'<home>/bin/caf-run' <class> <tool_use_id> <agent> -- '<command>'`; the wrapper asks for the lease over the intake's port under the tool call's id,
  prints one `queued` line while it waits, then `exec`s the command, so its output and exit
  code are the command's and the lease's holder is that process (`{"run", "<pid> <start>"}`),
  released once on any end, a kill included, read by `ps` (`Schedule.tla`'s shape `Native`);
  a refusal prints one line with its whole reason (a pressure refusal's level and reading,
  F-276) and retry time and exits 75, and a queued line says when pressure bars it. Its wait
  is its own, `caf-run --wait <seconds>` or `CAF_RUN_WAIT` (the flag first), whole seconds, or
  else the plug's `:wait` (600 s); the plug takes none over its `:max_wait` (an hour by
  default) and refuses it `long_wait` at once (F-292). Its run timeout on another host is its
  own too, `caf-run --timeout <seconds>` (F-734, "the run timeout" below). The wait is the request's `wait`, the
  caller's deadline (F-276): the lease is waited for until the class's `max_wait` or this
  wait, whichever ends first, so a class that allows more keeps a wrapper's place as long as
  the wrapper says. At its own wait the request is refused `caller_gone` and the wrapper
  exits 75, never runs without a lease; with `--place <key>` its place is kept for an ask
  again under that key (F-451, "A run asked again after its wait ran out keeps its place"
  below), and a wait that ends with no place kept says so and why (F-653): the plug holds
  the ask 2 s past the wait, so the `Scheduler`'s refusal is what the wrapper reads, and a
  pool run's job waits for its lease 2 s past its wait for the same reason; the plug's own
  `unknown no_answer`
  only says the `Scheduler` did not answer by then (decided, F-292, F-276's new-3). With no
  answer, or an `unknown` one (no `Scheduler`, as while the app restarts), it asks again once a
  second until its no-answer bound has passed by the clock since its first such ask: 30 s, or
  its wait when that is longer (F-217). Then it exits 75 with the reason, and nothing ran
  (F-302, the operator's rule). A `retry` line (a stop's drain, or a `Scheduler` lost; F-412,
  "A waiting wrapper outlives a stop" below) is not an end: from it the wrapper asks again
  under the same id with its first ask's time, pausing 1 s, then 2, 4 and 8 s, and its bound
  is what is left of its own wait; past it, it prints the line its deadline gives, `not run:
  the lease was refused (caller_gone); try again after <time>`, and exits 75. It fails
  closed, not open as a hook does. A wrapper that ran
  unleased whenever the `Scheduler` was slow or restarting let every waiting heavy command on
  the host start at once, which raised the load that made it slow. `CAF_RUN_UNLEASED=1` in its
  environment is the caller's explicit choice to run unleased at that bound. One ask is bound by
  curl's `--max-time`, its wait and 5 s, and an ask cut there is no answer (F-218). The plug
  answers 127.0.0.1 alone, so every wrapper runs on the plug's own host, the workstation, and
  its lease is that host's slot (`Runs.Plug`'s `host:`, the config's `workstation`; F-292).
  A heavy command the app's list places on another host runs there (F-296, `RemoteRun.tla`),
  and one it sends to the pool runs where the pool's grant says (F-388, `RemotePlace.tla`'s
  `PoolSpec`, `Pool.tla`):
  - **the host** is the entry's, `%{match: ~r/^mix test\b/, class: :heavy, host: "mac"}`, a
    host of the config's `hosts` (else `{:bad, :heavy, {:no_host, name}}`); the rewrite adds
    `--host 'mac'`, and the plug runs it there only when its own match of the command names
    that host, else refuses it `bad_host`, so a wrapper never names a host the app did not;
  - **hosts in order** (F-304, `RemotePlace.tla`): an entry may name a list, `host: ["mac",
    "ws"]`, the workstation by its `workstation` name, and the rewrite names the first. The run
    goes to the first host from the wrapper's on that the operator does not hold
    (`Scheduler.held_hosts/2`, F-624, the workstation's hold too, and a member in its quiet
    window, F-621) and `Hosts` does not hold away or lacking (`Hosts.held/2`, from what it keeps, no ssh; a host whose `retry` is due
    is not held). When every host not held is away or lacking, it goes to the first of them,
    as before. A held host is never placed (`RemotePlace.tla`'s `NoPlaceOnHeld`): with every
    host held the run is refused `held`, and the wrapper prints `caf-run: not run (held)`. A
    passed-over host prints `caf-run: mac held; running on ws`. A host order may not name a
    pool host, which takes only pool requests (`Config`'s `{:pool_host, name, i}`). A
    placement there refused `host_away` with no job row, so nothing was sent, goes to the next
    host not held once, and the wrapper
    prints `caf-run: mac away; running on ws`; on the workstation it then runs as any local
    heavy command, under that slot. A job that was sent is never moved, and a run holds one
    host's slot at a time, since a placement comes before its lease (a pool request's grant
    comes before its placement instead, "The pool" under "A lease", F-370);
  - **its forwards** (F-334) are the entry's too, `forwards: [%{unix: path, env: [...]}]` in
    the shape `Jobs.run/6` takes (F-330, "Hosts"), checked by `Runs.new/3` with `Jobs`' own
    check: the plug passes the matched entry's to the job, so a suite on `mac` reaches the
    workstation's database through `PGHOST`. Only the app's list names them, never the
    wrapper's line. A forward that does not come up ends the run `refused forward_<reason> -`
    and the wrapper exits 75 with nothing run; a run on the workstation ignores them, since
    the socket is already there;
  - **its needs and its history** (F-369, ahead of the pool's grant, F-370): an entry may say
    what a run needs of a pool host, `needs: %{os: "linux" | "darwin", host: name, whole:
    boolean, cores: n, mem_per_core: bytes, has: [label]}`, each optional (any OS, any host, not
    whole, one core, no memory, no label by default), and a `name:`, its history key (its
    pattern's source without one); either out of shape is `{:bad, :heavy, {:needs, i}}` or
    `{:name, i}`. A run that needs labels goes only to a pool host whose `has:` declares each
    one (F-613, `Pool.tla`'s `GrantCoversLabels`), and a label no configured pool host declares
    is `{:bad, :heavy, {:unmet, label, i}}` when the config is checked, since no run of the
    entry could be granted. A pool entry whose named `host` and labels no one pool host meets
    together, though some host declares each label, is `{:bad, :heavy, {:no_fit, %{host:, has:},
    i}}` (F-618), by `Pool.Place.declared?/2`, which the grant reads too. The config does not
    check the OS, cores or memory: they come from a host's beat. The plug passes
    the key to the job, and `Jobs` writes one `run_history` row (key, host, time from start
    sent to end read, exit) when the run's own call reads an exit or a timeout, keeping the last
    `history_keep` (20) of each key and host; a canceled or lost job and an end read late write
    none. `Pool.Place.rank/3` (`caf_scheduler`, pure) orders the hosts a run may go to by them,
    and the pool's grant reads them for a pool entry (F-370, below);
  - **the pool** (F-388, `RemotePlace.tla`'s `PoolSpec`, `Pool.tla`): an entry with `pool:
    true` and no `host` (both is `{:bad, :heavy, {:pool_and_host, i}}`, and one in a config
    with no pool host `{:bad, :heavy, {:no_pool_host, i}}`, F-398) is rewritten with
    `--pool`, and its run is a job that asks the pool itself (`Jobs.run/6`'s pool lease, F-387),
    job `run-<id>-<n>` of run `run-<id>` for its `n`th grant, and runs where the grant says,
    with the entry's `db:` (F-372) there. A placement refused after the grant, or a lease lost
    while its host was quiet, asks again as the next job while the wrapper's wait lasts and
    the run holds no end (F-366's new-5, F-371's new-3). A copy's turn held (`{:turn_held, …}`)
    is waited on first, within the same wait, until `Copies` answers that it is free
    (`Copies.await_free/3`, F-746), and then asked again; once the wait runs out, the run is
    refused with the holder and its time named. The run's end is `Jobs.result/2`'s, a
    lost job's late end stale under the newer fence. A lost job whose host answers again before
    the next one is sent is the run's again (F-913, below). A pool run is never ended `host_away` at
    the plug's `away:`: it waits for its job's answer. Past the wait it exits 75 `not run
    (pool_deadline)`, or 69 `no end (lost)` once a job of it may still run. A job refused
    before its command ran on its granted host says why first (F-629, `StatedEnd`): `caf-run:
    <job> on <host>: <stage> failed (<reason>); <final | wait>`, the stage `ssh`, `sync`,
    `setup` or `start`, `wait` when asking again unchanged may pass (`Jobs.refusal_class/1`),
    then up to five lines of what that stage printed, `caf-run: <job> on <host>: | <line>`.
    A refused sync names what cut it, `sync:lock`, `sync:status`, `sync:git_reset`, ….
    The job's row keeps the same reason. Neither `caf-run` nor the plug runs a pool command
    anywhere but on the granted host, or in the wrapper's worktree when the pool grants the
    workstation (F-619) or no host takes a light run now (F-894, below). Whether asking again
    unchanged may pass, by the refusal's `why`:

    | `why` | class |
    |---|---|
    | the copy's turn: `{:turn_held, holder, until}`, `{:cut, until}`, `{:turn, …}`, `{:copy_busy, job}` | wait |
    | a host-side lock: `{:sync, {:lock, _}}`, `{:setup, tree, {:lock, _}}` | wait |
    | no answer: a sync or setup step's `{:timeout, ms}` or status 255 (ssh's), `{:host, {:unknown, _}}` | wait |
    | the pool: `{:placement, :host_away \| :copy_busy \| :held \| {:unknown, _}}`, `{:lease, _}`, `{:fence, _}`, `{:start, :not_held}` | wait |
    | a sibling's `{:beside, name, why}` | as its `why` |
    | a sync step's own failure: `{:sync, {:git, step, status, _}}`, `{:sync, {:status, status, _}}`, `{:sync, {:git_config, …}}` | final |
    | a setup step's: `{:setup, tree, {:exit \| :status, status, _}}`, `{:no_key, path}`, `{:marker, _}` | final |
    | the start's own steps (`{:host, …}`, `{:forward, …}`, `{:db, …}`), the worktree's git (`{:index, …}`, `{:git, …}`), `{:run_ended, job}`, any other | final |
  - **light runs** (F-894, `RemotePlace.tla`'s `Here`, `RemoteRun.tla`'s `LightSaysChange`): an
    entry of class `light` is a small command that changes no tracked file, such as a model check.
    It names a `name:`, a `timeout:` in ms and a `match:` written `\A…\z`; without them it is
    `{:bad, :heavy, {:name | :timeout | :whole, i}}`, and with a `host:` `{:host, i}`. The
    `PreToolUse` rewrite passes over it, so a plain command never becomes one. A caller asks for it
    by name: `caf-run --as <name> [--pool] light <id> <agent> -- '<command>'`. The plug finds the
    entry by that name, and its `match:` must take the whole command, else the run is refused
    `unlisted` (75) and nothing ran. Without `--pool` it runs here, with no lease. With it the run
    is a pool run, in the queue's class `heavy`, whose ask never waits (`now:`, F-635 below). When
    no host takes it now, or its copy there is another run's, it runs here with no lease and says
    why: `caf-run: no host takes it now: host_b quiet until 07:30Z; ws full; running here`
    (`Scheduler.Pool.none_now/1`). A run that may have started on a host never runs here too: its
    end is unknown (69). A sync, setup or start that fails refuses it (75), as it does a heavy run.
    The entry's `timeout:` bounds it on another host, or a shorter `--timeout`; a longer one is
    refused `bad_timeout`. A light run that ended but changed a file of its copy, or whose compare
    got no answer, exits 73, and the wrapper names the command's own code. A timeout stays 124 and
    an unknown end 69. The plug cannot tell a landing's worktree from another, so the app that
    lands sends no light run from one: the run would hold the copy the landing needs;
  - **the tree** is the agent's copy on that host (its project, the agent's name as the copy's),
    synced from its worktree by `Jobs.run/6` before each run, as a job's is. The copy is a group
    folder, `copies/<project>/<copy>` (F-615), and the worktree's tree sits in it at the
    project's checkout folder name (`Copies.own_tree/2`, from the project's configured checkout
    path), so the run's directory there is `<group>/<checkout name>/<relative directory>`. A
    run no agent asks for (the app's own lander or script, F-304) is placed by the wrapper's directory
    (`Runs.folder/2`): at or under a configured project's checkout, the copy `+checkout` of that
    project, a name no agent can have; at or under `<home>/worktrees/<project>/<name>`, that
    worktree's copy, the one an agent working there has. Any other folder is refused
    `no_worktree`. The copy is the git worktree the directory is in, its own top level, the
    folder `git rev-parse --show-toplevel` names (F-460): a folder below a root, the directory
    included, that is itself a git work tree root is its own copy, never the root's, the
    nearest one above the directory taken. A root is what git takes for one: a `.git` file that
    starts `gitdir: `, as Claude Code's `<checkout>/.claude/worktrees/<name>` has, or a `.git`
    directory that holds `HEAD`; any other `.git` is passed over. Its name is the root's copy's name and the
    folders from the root to it, joined by `+` (`+checkout+.claude+worktrees+w1`), so it too is
    one no agent can have; a folder on the way whose own name holds a `+` is refused, so no two
    share a name, and a name past 250 bytes is refused `name_too_long`, since it is one folder
    on the host and its lock adds `.lock`. The embedding app can so send a run, and take a landing lease, from any git
    worktree inside a known checkout or worktree. The directory is matched as written,
    `..` taken out, against each root as written and as resolved once by the tree
    (`Runs.known/3`), and is refused if, resolved, it is not under the copy's top level
    resolved, or that is not under the root resolved, so a symlink in it cannot lead outside,
    or if a work tree root lies between the top level resolved and it resolved, so a symlink
    cannot place one tree's run in another's copy. Taking `..` out by text is sound since the
    directory is the shell's `$PWD`, which holds no `.` or `..` part.
    Every path the framework resolves goes through one resolver, `PhysicalPath.resolve/1`
    (`caf_shell`): each symlink followed as the kernel does, `..` taken out against the physical
    folder reached, and a link loop `{:error, :loop}`. The directory is the wrapper's `$PWD`, a form field the plug cannot check,
    but only a process that reads the secret asks, and the plug syncs the known folder, never
    the one named, so a caller cannot make it copy any other as the run's tree. The checkouts
    `--beside` names are synced as named (below, F-611's new-4). The command runs
    as `sh -c` at the wrapper's directory relative to the worktree, with the host's
    environment. Nothing is fetched back but the paths the wrapper names, `caf-run --fetch
    out/events.json …` (repeated, F-304), relative to the worktree, an absolute one or one with
    `..` refused `bad_fetch` before anything runs; `Jobs.run/6` brings them back once the end
    is read (`fetch:`), and the wrapper prints `caf-run: fetch done`, `none` or `not_fetched
    <why>` (a conflict, a cut, an end unknown). A run on the workstation fetches nothing: its
    files are already there. The job's lease is that host's slot, its row the holder;
  - **siblings beside** (F-611, F-615, `Beside.tla`): a build may read sibling checkouts beside
    its own top level, each by its checkout's folder name. `caf-run --beside <checkout>`
    (repeated) names absolute paths of checkouts on the workstation. The run's group takes its
    one turn, then each sibling is synced by `Copies.sync/5` into the group's tree named by its
    last folder, `<group>/<name>`, beside the run's own tree, and then the own tree: each under
    the group's lock, with the same push, reset and rsync. So every repository sits at its
    checkout name, as on the workstation, and a sibling's build finds the own tree at
    `../<checkout name>`. Each run syncs its siblings into its own group, so two runs never
    share a sibling's folder or turn; a repeated sync of an unchanged sibling sends little. One
    out of shape, named as the project's checkout folder, or named twice is refused
    `bad_beside:<why>` before any row; a sibling whose sync is refused refuses the run
    `beside:<name>:<why>`, and nothing ran. A sync refused before it began gives the group's
    turn back. A run on the workstation ignores them;
  - **setup steps** (F-617, `CopySetup.tla`): a tree may need a step after its sync before a
    build can use it, such as `npm ci` in a sibling's folder for its untracked packages. The
    app declares them per project as `copy_setup` (`Copies.Setup`): a `timeout` and steps for
    the own tree (`own`) and for each sibling by its folder name (`beside`), each `%{dir: dir,
    argv: argv, key: paths}`. Once every tree of the group is synced, under the group's turn,
    `Held.ready/4` runs each step of the run's trees (each sibling's in `--beside` order, then
    the own tree's) through `Copies.setup/5`, as one host side under the group's lock, in the
    host's environment. The side reads the digest of the `key` files in the synced tree with
    the host's `git hash-object`, never the workstation's, which may have changed since the
    sync. It skips the step when the step's marker holds that digest, and otherwise removes
    the marker, runs `argv` in `<tree>/<dir>`, and writes the marker only on exit 0. The
    marker, `<group>/.caf-setup/<tree>/<n>`, sits in the group outside every tree, so no sync
    writes or deletes it. A step that fails, finds no key file, or misses the lock refuses the
    run `setup:<tree>:<why>` and gives the turn back; one cut at its `timeout` keeps the turn
    as a cut sync does. No marker is written, so the next run tries again. A why with a status
    carries it (F-647): `exit_<n>` is the step's own, `status_<n>` the side's when it ended
    with no verdict, 255 being ssh's. The run's stream says it with the side's last lines
    (`StatedEnd`, below). A step must leave no process behind: one that outlives its command may write
    in the copy when another run has it. The verdict, `caf-setup: ran` or `skipped`, is the side's last
    line, printed once the marker is written or matched. A side whose last line is the verdict
    reads as that verdict with status 0, or with 128 and over: a signal that ended the side
    after it, or ssh's 255 when the side's outer shell was killed on the host (F-651). The step
    is done, and the turn is not held. A run that asks while another run holds the copy's turn ends
    `refused turn_held - by <run>`, then `until <time>` when a sync or setup side holds the
    turn or was cut there; the turn is free by then. A shape out of order is refused when the
    config is checked, `{:bad, :copy_setup, {project, why}}`. A job or a service in a copy on
    any host, the workstation's included, runs the steps;
  - **the stream**: the plug reads the job's log from an offset every second (one ssh
    connection each) and sends it line by line, and the wrapper prints it on its output (the
    job's output and errors as one).
    The end goes only after the log's last line (`WholeStream`): the job's own code; 124 when
    the host ended the job at its timeout, the line `ended timeout <seconds>` naming it and the
    wrapper printing `caf-run: the job on mac passed its timeout of 14400 s, and the host ended
    it`; 69 when its end is unknown, or read late with none of its log (`ended unread
    <code>`, F-759); 75 when it was refused and nothing ran;
  - **the run timeout** (F-734): `caf-run --timeout <seconds>` or `CAF_RUN_TIMEOUT` (the flag
    first), whole seconds from 1 to 99 999 999 (else exit 64), is the job's own timeout, sent
    as the request's `timeout` field and held in ms as the ask's `timeout`, the field F-725's
    queue takes. Without one the job's timeout is the plug's `remote_timeout:` (an hour,
    `Runs.remote_timeout/0`), or for a pool run its `pool_timeout:`, which the surface sets to
    the hour or the pool's `lost` less 5 s, the shorter. The plug refuses a timeout over its
    `max_timeout:` `bad_timeout` before anything runs; the surface's config states that
    bound, `run_timeout_bound`, a day by default. The wrapper's one ask runs 300 s past the
    job's timeout, so a long job's stream is not cut by its own ask. A pool job must still end
    before its lease could be released `host_lost`: with `Jobs`' 5 s start bound its timeout
    must fit the pool's `lost`, else it is refused `too_long_for_pool` before any row and
    nothing runs. So a job longer than `lost` needs an app whose pool `lost` is longer, and
    then a host that went silent holds its slots that long too. A run on the workstation has
    no run timeout: one that names one runs without it, and the wrapper says so first;
  - **the host away mid-run**: the log's reads fail, and once they have failed 30 s in a row
    the run ends `unknown` and the wrapper exits 69 at once. The job may still run on the
    host, so its slot is held until `Jobs` reads its end there (its row owed), never freed
    before (`NoRunUnleased`); a host away takes no new work meanwhile, so the hold costs
    nothing until it answers again (decided, F-296). Nobody reads that job any more, so it is
    canceled as below once the host answers (F-308). A run followed (below) keeps its job
    instead (F-562, `RunFollow.tla`'s `GiveUp`): the operator decided this, and it reverses
    F-296's cancel for followed runs. Its wrapper is told `follow`, the job keeps its lease,
    and the follow reads its end from the host's status file once the host answers again,
    bounded by the job's own timeout, as after a restart. The runs row's `cut` reads
    `host_away`;
  - **the agent's Ctrl-C** (or Claude Code's own timeout) ends the wrapper; the plug's next
    write fails and it ends the run's process, then cancels the job (`Jobs.cancel/2`, F-308).
    A job not started never starts; one started is ended on its host: `Jobs` takes its exit
    file's turn as the timeout's timer does, writes `canceled` and kills its group, the
    wrapper's pid and start time checked in the same shell (or, for a wrapper that died alone,
    the group it left; F-921). Its row reads `canceled` once the
    job reads dead, and only then is its slot freed (`NoRunUnleased`). The run's call and
    `Jobs` may both read the end, the call's write still on its way when its process ended; a
    row that holds an end keeps it, so the end is the row's once (`EndOnce`). A restart of the
    framework asks no cancel: its row is owed, and the job runs to its own end. A run followed
    (below) asks none either once its wrapper was told `followed` (F-559, `RunFollow.tla`'s
    `Cut`): that wrapper does not end when its stream is cut, but reads its run's row, so a
    failed write ends only the run's process. The job keeps its lease, and the follow reads
    its end from the host's status file, as after a restart. The runs row's `cut` keeps the
    failed write's reason, `timeout` (the listener's write bound) or `closed`. A Ctrl-C
    reads the same as a cut there, so the wrapper traps INT and TERM (F-562, `Cancel`). A
    followed job is canceled only so, or by its owner's `kill_own` (`CancelOnlyAsked`);
  - **a cancel is kept until it is taken** (F-879, `model/tla/KeptCancel.tla`). The trap's first
    step makes a mark, an empty file in the instance's `runs/cancels/` named by the run's id and
    the wrapper's pid and start time. A framework that is busy, or down, so loses no cancel, and
    neither does a KILL after that step. The wrapper then ignores INT and TERM, asks
    `cancel=run-<id>` with its pid and start time, and exits 130 or 143. `Runs.Follow` reads the
    marks at its start, at each interval and at the ask. It takes a mark only for the row of the
    same caller, writes the cancel on that row, and then removes the mark. The ask is answered
    once the row holds the cancel, before the job is ended. A row with a cancel sends no job and
    is not rerun, and `Jobs.cancel/2` is asked at each read until the job reads ended. A mark
    with no row waits, and goes by its age. A mark that cannot be made is said: `interrupted;
    not marked; <answer>`. A caller that stops a wrapper must signal its process group: a shell
    runs its trap only once the command it waits on ends. A KILL with no TERM asks nothing: the
    run goes on, and its owner ends it with `kill_own`;
  - **a run's owner is proven** (F-879, `model/tla/RunOwner.tla`). At a run's first ask,
    `Own.owner/2` reads the scope of the wrapper's pid and then its start time, which must be the
    ask's. The scope is one agent's, so it names the owner, kept on the run's row and its job
    rows. The agent typed on the wrapper's line and the copy's name prove nothing. A wrapper in
    no agent's scope, and a host with no scopes, give a run with no owner;
  - **a stop of the framework** (F-354, `RemoteRun.tla`'s `Drain` and `StopDrained`) answers
    the wrapper before the hooks' listener goes, never a cut. The plug's process that streams
    a run registers with `Runs.Drain` (the plug's `drain:`), a child right after `Jobs`, so
    `rest_for_one` stops it before `Jobs` and before the listener. Its `terminate` tells each
    stream it follows to end: the plug ends the run's process with no cancel and writes `ended
    unknown stopping`, and the wrapper prints `caf-run: run on mac not followed to its end
    (stopping); job run-<id> may still be running` and exits 69. The job runs on, its row owed
    and its slot held, as a restart leaves them, and the next start's `Jobs` settles the row
    from the host, which frees the slot. A run whose job the plug never read started, still
    queued for its lease inside `Jobs.run/6` (F-359, `StopRefusesQueued`), reads the job's row
    once its process is dead: a row `asked` or `interrupted`, or none, was never sent, so the
    stream ends `retry stopping …` and the wrapper asks again once the node is back (F-414,
    "A waiting wrapper outlives a stop" below; before it `refused stopping -`, 75); any other
    row, none read within its bound, or a pool run one of whose jobs was lost, keeps the 69.
    The wait is bound by the config's `intake_drain` `timeout`. A run asked once the drain is
    gone, or before it starts, is told `retry stopping …` too, with nothing run. A local run is
    not followed: its wrapper `exec`'d its command. With a `Runs.Follow` (below) the stream of
    a job that may still run ends `follow` instead, never 69;
  - **a run followed through restarts** (F-456, `model/tla/RunFollow.tla`; step 1 of durable
    waits). The app's `Runs.Follow`, a child right after `Jobs`, owns the `runs` table: one
    durable row per run, written before each act. The row holds the waiter agent, the first
    ask's time, the current job id and its fence (the lease id), the state (`queued`, `sent`,
    `ended`, `lost`, `refused` or `unknown`) and `deadline_at`. `Runs.Remote` writes it `queued` at the
    first ask, names each job it sends, marks it `sent` once the job reads started, and writes
    the end it streams. Pull, not push: at every start and on its interval, the follow reads
    each open row nobody streams from `Jobs`, each in a process of its own, so calls are
    answered meanwhile: a new request is a new run, and an ask again for a run with a job sent
    starts nothing. `Jobs` reads the job's status file on its host (the wrapper's exit file, by
    job id, under its lease's fence, written to a temporary file and moved into place; an empty
    or unreadable one reads unknown). `Jobs`' `lost`, `refused` and `interrupted` rows are
    trusted as no record, since `Jobs` took the job's fence for each. An
    end is adopted, and the run's paths are fetched against the record the sync kept on the
    job's row (`Jobs.fetch/3`); a job still running is followed on; no record (no live pid and
    no status file) decides only once it lasted the grace. `caf-run` is then a thin client: told
    `follow` (a stop, a cut after its `followed` line, or any `ended unknown` while a follow
    runs), it reads its run's row by run id, `follow=run-<id>`, until the row ends, within its
    own wait, through any restart. Past that wait it prints `caf-run: run on mac not followed
    to its end (<why>); job run-<id> may still be running` and exits 69. **The rerun:** a run
    whose host has no record of its job is run again once, under a new job id and so a new
    fence, only when its kind is safe to repeat (a bare `mix test …` or `bin/e2e …`; a landing,
    or anything that pushes, never) and the host proves that no job of the run is live (every
    job of it reads no record once settled); a passed deadline alone is no proof. The rerun
    runs linked to the follow, with a deadline of its own, the run's bound from now, and its
    stored options are data only. The waiter is told (`:tell`, the app's `Mailbox` notice) of
    the rerun, and again at its end, `lost` included; a tell that fails is told again at the
    next read of the rows. **The deadline:**
    `deadline_at` is the first ask plus the largest of the kind's declared bound (`:bounds`, by
    the heavy entry's key), twice the 95th percentile of its past times (`run_history`), and
    the floor. Past it the host is read: a job alive moves the deadline on, and only no record
    decides `lost`. **No answer** (F-715): a read that `Jobs` or the host does not answer
    decides nothing. Past the deadline the quiet starts, and the row is read again at each
    interval for `:quiet` (60 s); an end read then is the run's end, and a job read alive moves
    the deadline on. No answer by the quiet's end: the kill starts, and for `:quiet` more each
    read first asks `Jobs.cancel/2`. The run ends `ended killed no_answer` (the wrapper exits
    137) once its job reads canceled or gone, and an end read first is still its end. A job not
    read stopped by then ends the row `ended unknown not_stopped <reason> job <job> host <host>
    lease <fence>` (exit 69), so a person can stop it. A run a stream follows is only read there (its job's row), never
    settled nor fetched. A `queued` row nobody asks for any more is refused at its deadline. Steps 2
    to 5 of durable waits (a wakes table and its sweep, a Stop gate, a durable `Scheduler`
    queue, boot reconciliation) build on this row;
  - **one job per copy** (F-308, `OneJobPerCopy`; F-923, `CopyPick.tla`): the run asks `Jobs` with
    `numbered: true`. It takes a numbered copy that no other run has, so a rerun while the first
    job runs goes at once, in a copy of its own. A run keeps its copy, so a second job of the
    same run finds the first one there. It is refused `copy_busy` before its sync while the
    first is not yet read ended, and the wrapper exits 75;
  The `run` tool, its late end and `MCP.caller/3` were removed in F-176 (F-171's new-3); the
  operator keeps no
  `run`, since a landing is the app's own `Jobs.run/6`;
- `run_in_background` and `Monitor` stay native; during a move's drain they are denied with a
  reason (as today). Claude Code gives a background command a stdin that never closes, so a
  program that reads it waits for ever and holds a delegate's report; so every background
  `Bash` command must run as `exec </dev/null; <command>`, a check of the framework's own,
  always on (`Intake.Background`, F-180). One that lacks it, and that the app's callback does
  not deny, is denied with a reason that gives the exact command to send, `Send exactly this
  command: exec </dev/null; <command>`, and why; the agent sends it, and it goes through the
  app's callback again, as written. The call is never rewritten: under Claude Code's auto mode
  a hook that changes a call's input after the classifier reviewed it gets the call refused,
  which cost a refused call and a resend each time (F-512). A command is closed when it starts
  with `exec </dev/null;`, or reaches it after only plain `cd <arg> &&` or `cd <arg>;` steps
  (`<arg>` one word or one quoted string with nothing the shell expands): `cd x && exec
  </dev/null; bar` is closed, `cd x && foo && exec </dev/null; bar` is not;
- Claude Code's own question tool (`AskUserQuestion`), in a session no person attends, opens a
  prompt as `ask` does and is denied with a reason that says the answer comes as a message, so
  the agent asks with its natural tool. Until B10 builds this, its dialog is read off the screen
  as a menu (F-230, below): the stopgap that keeps a main session's question from waiting
  unseen while a delegate's report queues behind it (F-223's new-5). It stays right after B10:
  where a person attends, or runs a session by hand, the dialog is drawn and nothing intercepts
  it, and the screen is then the only place it shows;
- Claude Code's `Agent` tool stays native, its subagents read and counted; for subagent types
  the app names, the hook denies with a reason that names the `delegate` call to make, since
  `updatedInput` can change a call's input but not the tool (F-162's new-4);
- a budget or step cap reached denies the next tool call with a reason, and the parent is told
  once; the same calls repeated with the same input are raised by the framework itself as a
  `stuck` event, told to the parent with the calls as its facts (decided); neither ever ends the
  agent.

A hook that corrects a call (`updatedInput`, or a deny whose reason names the call to make)
is preferred to a bare deny, and context a hook adds states facts ("the parent sent …"), never
orders, and stays under Claude Code's limit for added context (a longer text goes as a
pointer to its file). Claude Code's hooks fail open: a hook that times out or errs lets the
call go on, and the design keeps `onFailure` at "continue" so a framework that is down never
refuses a tool call. So an intercept is enforced only while the framework answers; what must
hold regardless is a deny rule in the launch settings, never a hook alone, and a call that went
on unanswered is a fact the `Watch` counts (F-162's new-9). This holds for an agent on the
instance's own host. On another host the node answers `PreToolUse`, with `onFailure` at "block":
a node that is down, hangs or has no row for the agent refuses the call (`Intake.tla`'s closed
tool hook, F-891 unit 5). The app's rules run there (`NodeRules`). A call that the app says it decides from the instance's state
(`reads_instance/2`) is denied there. A heavy command goes through its wrapper, as on the instance.

A person's allow of one call is a row there (`Intake.Once`), since a node restarts under its agents.
The call takes it in the transaction that stores its allow. A node cannot know that its allow arrived.
So the call's line in the transcript settles the grant (`Refusals.OnceEnds`). A refusal by Claude
Code's own check gives it back, a result says used, and any other end leaves it unknown. An unknown
grant stays gone, and the fact `allow_unknown` tells the instance in the same commit. A repeat of the
call waits while another call holds the grant, up to its deadline.

**A merge is the framework's act, not a raw command** (decided, F-481; `Merge.tla`). Claude
Code's auto mode rightly refuses a raw `gh pr merge`, so a main session lands an approved pull
request with `merge(pr)`: the number of a pull request in its own project's repository (the
project's `origin`), so no other repository is reachable. No delegate sees it, and there is no
approve tool: approval stays the operator's, through the ask the app's check reads. The
framework reads the pull request, refuses a base other than the project's trunk and a fork's
head, asks the config's `merge_check` (none refuses every merge `:no_merge_check`, never a
default allow), claims the head it read in `Acts` (act `merge`, state `head:<sha>`), reads the
pull request again, and asks GitHub's API for a squash with that head as `sha` and the
framework's own title and message, with the home's gh login; then it finishes the branch (below).
GitHub takes no base precondition, so a retarget during that last request
is the one window left. Answers: `{:ok, %{sha, pr}}`, `{:ok, :already_merged}`,
`{:refused, reason}` (the check's, `{:not_trunk, base}`, `:fork`, `:not_mergeable`,
`:head_moved`, `:not_main`), or
`{:unknown, reason}` when GitHub's answer was lost. A lost answer keeps its head claimed, and
the next call reads the pull request first: merged, it answers ok and sends nothing, so it
never asks GitHub twice for a head that might merge. Every merge is a row of the acts log.

**A merged branch goes only once no open pull request stands on it** (F-985, `MergeBranch.tla`).
GitHub closes each open pull request whose base is a branch that is deleted. So `merge` first
points each of them at the merged one's own base, a fork's too. It deletes the branch when none is
left, its name is safe, and its head is still the one merged. If a read or a change is refused or
has no answer, or the list is longer than 5 pages of 100, the branch stays. The merge is still
told as merged, and the answer names what was left and why (`branch: "kept"`, `why`, `left`,
`left_count`). This work has its own row in `Acts` (act `merge_branch`), written after the merge's
is settled, and one bound for all its calls. A later `merge` of the same pull request finishes a
kept branch, or one whose work a restart cut, and never merges again. The delete takes no
precondition, so a push or a new pull request between the last reads and the delete is not seen.

**Off the agents' list**, to the app's surface: `answer_startup` (a prompt the app answers),
`withdraw` (built: since F-176 `MCP.tools/2` lists these operator-only tools to the
operator alone, and `MCP.operate/3` serves them; F-172's new-5), a main session's
move and resume (the operator's alone, as decided), the leases (asked by `Team` for every
start, `Hosts` for every job). `reload_tools` stays on every agent's list: an agent calls it to
reconnect its own tools (F-162's new-2). `MCP` serves 40 tools; 14 are the operator's alone, so a
main session's list holds 26 and a delegate's 25, without `merge`. At most one verb per extension.

**Renamed tools** strand no running session (F-557). A client reads its tool list once, at its
start, so a session started before a rename still offers its agent the old name. A rename
therefore keeps each old name in one table, `MCP.Renamed`, as a refusal with a hint. A call of
a renamed tool answers `{:refused, {:renamed, old, new}}`, and a renamed argument answers
`{:refused, {:renamed_argument, tool, old, new}}`, even beside the new one. The answer's last
text item tells the agent to call `reload_tools`, then the new name. The reload tool is the one
exception: its old names stay working aliases, since a session whose list lacks `reload_tools`
has no other way to refresh it. An alias runs as its tool, `list_changed` included, and the
call log names the tool it ran as. No list shows an old name or an alias, and no app tool may
take one. The table holds `stop` and `end_main` (now `end`, F-519), `answer`'s `dialog` (now
`request`, F-550), and the alias `reload` (F-550). An entry stays until a later unit removes it,
once every embedding app is pinned past the rename. This is the one exception to breaking
changes over compatibility: it keeps no old behavior, only the way to the new one.

### Metrics and healing

Both are folds of what is already recorded: every act a row in the `Ledger`, every status write
a fact, nothing pruned. No metric is counted by code sprinkled through the parts.

**Metrics** are named folds, each with its evidence (the rows it counted), queried by
`Watch.metrics/2` over a window (built in F-199 as `CodingAgentFramework.metrics/2` over
`Watch.Metrics.fold/2`, below) and summed by `Watch.digest/2`. The first named symptoms:

| Symptom | Evidence |
|---|---|
| `idle_untold` | a delegate idle with no report, and the time until its parent was told (F-150's notice) or acted |
| `stuck_dialog` | a session on a startup dialog, a held permission request or a screen `Screen` cannot read, and how long |
| `start_failed` | a start or resume refused or unknown, by reason |
| `resent` | a row made due again, a row settled unknown, a row nearly delivered twice (two marks of one key) |
| `waiter_lost` | a waiter cut with a row due, and the time the row waited |
| `typed_refused` | a typed write refused or unknown |
| `lease_wait` | each grant's wait, each refusal by reason, by class and module |
| `ended_hard` | kills, ends by `Recoveries`, restarts of the framework, raised errors |
| `guard_fired` | an extension's guard that denied or corrected a call, by guard |
| `stuck` | one agent's same tool call with the same input, or the same result, many times in a row, from the hooks' rows; told to its parent as an event |
| `capped` | a budget or step cap reached, and a `Stop` hold at Claude Code's cap of blocks |
| `unenforced` | a held hook that went on unanswered (the framework down or past its deadline) |
| `restarted` | an agent's, host's or account's process restarted by its supervisor, and one whose restart budget ran out |
| `prompt_wait` | each prompt's time open, by kind and depth, and the ones past their deadline |
| `limited` | each usage limit of an account: its window and reset, the agents it ended, the time each waited and the remedy taken ("Usage limits") |

**Every answer and a person's interventions are rows** (F-194, from F-179's new-4, so the
metrics read who did what and when from the ledger, never from a guess). Each answer through
`answer/4`, of every kind, is one row in `Acts`, claimed before its owner takes it and settled
by the owner's answer (`Prompts.answering/4`): actor who answered, target the prompt's agent,
act `answer`, and in its detail the prompt's id and kind, the choice and when the prompt
opened; the row's `claimed_at` is when it was answered. A person's intervention is one row of
actor `person` (or the name an app gives, `parts: %{interventions: %{person: …}}`), target the
agent, written once per fact by `Interventions` (one per host, in `caf_recoveries`):

- `typed`: a `UserPromptSubmit` of an interactive agent's session whose typed input carries no mark
  of a row `Mailbox` handed that agent (every text the framework puts into a session carries
  `[delivery <uuid>]`);
- `interrupt`: Claude Code's interrupt line in an interactive agent's transcript (`[Request
  interrupted by user]`, or `… for tool use]`, both checked by name in the 2.1.322 binary) on a
  turn no `interrupt` act of the framework's was claimed in. A check reads only the transcripts
  that moved since a check that recorded looked at them, ended agents' too (F-870):
  `Transcripts.all_reached/1` says how far each was read, and `Transcripts` moves that before it
  cues. A check whose write or read failed keeps no such place for what it missed.

- `attach` (F-199, from F-194's new-2): a viewer attached, written by `TmuxSampler`, which reads
  the server's clients (`list-clients`) at each sample: a client not there at the last sample
  is one row, target the agent whose tagged pane its session shows, under its key
  `attach:<host>:<server>:<tty>:<created>`, so a restart writes none twice. No hook is set: a
  framework that was down reads the attach at its next sample.

**One reading of the metrics** (F-199, from F-194's new-1): `CodingAgentFramework.metrics(config,
since:, until:, by:)`, the `Watch` box's `metrics/2`, reads the rows once, in one read-only
snapshot of the instance's store, and folds them (`Watch.Metrics.fold/2`, a pure module with no
table of its own). The rules are those of the baseline an app measured itself by before it
moved onto the framework, so the two compare (decided in F-199's brief):

- **Cuts** are UTC: `by: :day`, `:week` (ISO, Monday to Sunday) or `:all`. A delegate counts in
  the period it started, a recovery in the period it acted, a prompt in the period it opened, a
  person's act in the period it was claimed, a usage limit in the period it began (the last two
  confirmed in F-202, from F-199's new-4).
- **Stalled**: a delegate on which a stall's symptom fired, once, by its own row, the bound the
  symptom's own; a stall that cleared before any symptom fired is not counted. Its other
  symptom is a `Stop` that never came, its report taken from the transcript by a recovery.
- **Late**: a report that reached the parent by a recovery's path: (a) its `Stop` lost and the
  report taken from the transcript by a recovery, (b) held behind a background command and
  released by its healer, (c) relayed more than 60 s after it was taken. Each says which.
- **Killed**: a kill of a delegate's process with no act of the framework's, a crash included,
  a delegate killed twice counted twice; restarted by a recovery, the resumes after such a kill.

| Metric | Rows | Rule |
|---|---|---|
| `started` | `delegates` | each row, by its `created_at` |
| `reported` | `delegates`; `messages` | the reply or notice to the row's `brief_uuid`; its time, that row's `created_at` less the delegate's |
| `stalled` | `delegates`; `symptoms` | `stuck_background` on the delegate's name while the row is the name's latest; or a `Stop` that never came, the row's `taken_by` `transcript` |
| `late` | `delegates`; `messages`; `acts` | (a) the row's `taken_by` `transcript`; (b) the report stored after the `stuck_backgrounds` healer's `end` on its delegate; (c) the report's `delivered_at` more than 60 s after it was stored |
| `killed`, `restarted` | `delegates`; `acts` | each `killed` record of `Delegates`, keyed by the row and its resumes, and no `end` or `move` claimed on its name since the kill before it (or its start); each resume after such a kill by its outcome |
| `dropped` | `messages` | a report settled `unknown`, or made due again |
| `limited`, `moves` | `symptoms`; `acts` | each `limited` symptom, its account and window, and its time from the reset to its pass; each `move` of `Limits`, by outcome |
| `prompts` | `messages`; `symptoms`; `holds`; `acts` | each ask, remedy prompt, hold (by its `held_at`), open `Prompts` recorded (act `opened`) and prompt an answer row names, opened and answered, by kind, with who answered and the time to answer; a hold settled by an actor was answered by it |
| `recoveries` | `acts`; `symptoms` | each act of a healer (`recoveries:`, `absent_mains:`, `stuck_backgrounds:`, `limits:`, `delegates:`) or a person's remedy, by outcome; and each symptom asked of a person |
| `interventions` | `acts` | each answer of `answer/4`, each `typed`, `interrupt` and `attach` fact under its own key, and the operator's `end`, by act and by actor |

A rule whose fact no row holds yet counts nothing, and its metric names it in `unread`, so a
zero is never read as measured; since F-202 no rule has one. Each metric carries its evidence,
the rows it counted.

**The facts the rules read** (F-202, from F-199's new-1, 2, 3, 5 and 6 and F-194's new-4), each
written once, when it happens: `Delegates` writes `taken_by` on the row with its report
(`result`, `transcript` once its process was gone, `turn_end` for an interactive turn read
ended) and records each kill it sees in `Acts` (act `killed`, keyed
`killed:<host>:<row>:<resumes>`) before it decides between a resume and a failure; `Intake`
writes a hold's `held_at` with its row, never moved by its settle; `Mailbox` writes
`delivered_at` with `delivered`; `Prompts` records each prompt's open in `Acts` the first time it
lists it (act `opened`, keyed `opened:<host>:<prompt id>`, its kind, agent and `opened_at`). A
row written before F-202 has none of them, and is read as F-199 read it.

Time in each state (per agent, per status) is a fold of the status facts. `look(what: :stuck)`
is the agent-facing view of the same folds for its own subtree.

**Healing**, in three tiers:

1. **Detect and record, always.** A symptom found is a fact with its evidence, shown in the
   digest, whatever happens next.
2. **Act only by an approved remedy**, triggered only by facts in the `Ledger` (a fold, never a
   model's reading of a log). The allow-list is rows the operator writes: a symptom, a
   remedy (an act of `Team.operate/4`, such as reopening a lost viewer, ending an orphan by its
   record, telling a parent of an idle child), and a cap per hour. A remedy is claimed in the
   `Ledger` on the symptom's state, so it acts once per state; its precondition is checked
   against the state read before the claim (`Team.tla`'s `Needed`); it is verified after; when
   the cap trips, the healer stops acting on that symptom and opens a prompt.
3. **Prompt for everything else**: a prompt of kind `remedy` with the evidence and a proposed
   remedy, whose answers are "act once", "add to the allow-list" and "leave it".

The list narrows on its own and widens only by the operator (decided): a remedy whose verify
fails is dropped from its symptom's list at once, with a note to the operator saying why, and
comes back only by the operator's approval.

This tier is for the world outside the BEAM (a lost viewer, an orphan, an idle child). A crash
of the framework's own code is OTP's to heal, within its restart budget ("Processes and
restarts"); the two meet at the top, where a host's budget run out is a prompt too (F-958).

The healer never ends a working agent (a remedy whose target's turn runs is refused before the
claim), never changes code, and never retries: a remedy that did not help is a new symptom for a
person. Today's `Recoveries` (detect, act once, verify) is the healer, and its acts are the
default allow-list the app may narrow. `Heal.tla` (F-182) is its contract: it instances `Claim`,
and checks `OncePerState`, `RecordedFirst` (the remedy's row before its act),
`UnknownNotRetried` (an unknown outcome is a prompt, never tried again), `CapToPrompt` (no kind
passes its cap in a bound, and the next is asked), `NarrowsAlone` (no widening but the
operator's, and a remedy whose verify failed is off the list), `OnlyApproved`, `OnlyOnSymptom`
(`Boxes.tla`'s `NeverWorking`) and, as liveness, that every symptom state is acted on or asked
(`ActedOrAsked`), each with a `Break_Heal_*` configuration. `Boxes.tla` instances it with the
stuck turn as its one kind, so the parent's fix and the healer's remedy race on one `Ledger`.

**One shape for every remedy** (F-182). A remedy is never a mechanism of its own: it is an
entry on the allow-list (a symptom kind, its one remedy, its cap per bound), and the healer
takes it in one order. The symptom's state is recorded in `Watch` first; a state with a row in
`Acts` is decided by that row's outcome; a kind off the list, or past its cap, is asked; else
the remedy is claimed in `Acts` on the symptom's state (its key the symptom's), acts, and its
answer is read: ok is verified after, and a failed verify drops the kind from the list and asks;
refused, unknown or cut by a restart is asked. A kind whose remedy is nil is shown, never asked.
The cap's count is a fold of the healer's rows in `Acts` within the bound, so a restart keeps
it. A `remedy` prompt's answers are "approve" (the kind back on the list, the operator's
widening) and "leave". A prompt asked for its bound (the cap reached, or a main absent again
within it) offers "act" and "leave" instead (F-190, from F-189's new-7), since its kind is on
the list and "approve" would widen nothing: "act" is the person's act, the remedy once, which
the healer takes at its next check while the state is still read, under a claim in `Acts` whose
actor is the person, never counted in the healer's cap (`Heal.tla`'s `AnswerAct` and
`ActOnlyForBound`, `Break_Heal_ActAnyPrompt`, `Break_Heal_ActAsHealer`). A prompt stays while
its target shows the kind at all, and passes with it.

**A person's act, read** (decided in F-192, from F-190's new-1, new-2 and new-4). The answer
"act" is `{:ok, :answered}` before the act runs: the act's outcome is its row in `Acts`, the
person's claim and then how it ended, and the inbox shows the prompt answered and, once the act
settles, the act's row. A person's claim names its healer in its `detail` (`healer`, the
healer's actor, `Acts.claim/6`'s `healer:`), and each healer's `init` closes, through
`Acts.interrupt/2`, the claims its restart cut whose actor is its own or whose `detail` names
it. So a healer cut between a person's claim and its act leaves the row `interrupted`, never
acted on, not `claimed` until the framework's next start (`Heal.tla`'s `SettleCut`, which
settles any claim; `Break_Heal_CutOwnOnly` settles only the healer's own and fails
`ClaimsEnd`). A person's act is verified as the healer's is, and one that fails its verify
narrows the list as the healer's does, since narrowing is always safe; only the operator's
approve widens it again. Built in F-192: the claim's `healer` and its close. Not built: the
inbox's reading of the act, which is not yet one function of the rows (F-192's new-1); until
then the act's row is read with the console's `acts(caf, …)`.

Built so far (F-182): `Heal.tla`; `Watch` (`caf_watch`) with the record, the list from the
config's `remedies` and `remedy_bound`, and the cue `watch`; `Recoveries` as the healer of its
two acts (`lost_viewer` by `reopen`, `end_owed` by `end`, the default list, 10 per hour); the
`remedy` kind in `Prompts`; the app's `symptoms/2` and `remedies/2`.

**One clear** (F-182's new-2, built in F-183). A `remedy` prompt's answer is the person's clear
of its state (`Watch.clear/3` is the answer "leave"), and `Recoveries.clear/2` is gone: a viewer
lost a third time within its window, or an end whose outcome is unknown, is acted on again from
the answer's time, which the healer copies onto its own row in `Acts` (`cleared_at`), where its
keys and counts read it. A prompt that passed with its target clears its state the same way,
since no answer can come to it (F-183's new-3). A claim of the healer's that ended badly with
its state still open is asked (`Heal.tla`'s `Ended`), so a cut ask is not lost. A person's
answer elsewhere that already decided the state is its clear too (F-206): an absent main's
resume that waited at a limit and that a person left (`leave` on its `limit` prompt) is
asked and cleared at once as that person (`Heal.tla`'s SettledLeft), so no `remedy` prompt asks
them again.

Built in F-183: `absent_main` (`AbsentMains`, in `caf_recoveries`, after `Mains` in the tree),
modeled with `stuck_background` in `Remedies.tla`, which instances `Heal.tla` beside
`Boxes.tla`'s stuck turn, with `ResumeOncePerBound` and every property of `Heal.tla` through
it. An absence is a main's agent row `stopped` with reason `exited`, one state per process
that went (its `started_at`); its resume is `Mains.resume_main/3`, which takes the
`Scheduler`'s lease; an ok is verified from the row at once.

**A resume a busy store refused** (F-945, `Remedies.tla`'s `ActBusy` and `FreeBusy`). `Mains`
answers `{:unknown, :store_busy}` only when the resume made nothing. So `AbsentMains` keeps the
claim open for 5 s (`again_after:`), then frees it (`Acts.settle/5`'s `free: true`), and its next
check claims the absence again. A freed claim counts neither for the cap nor as a resume within
the bound. After three in one absence the next one is an unknown like any other: it keeps its
claim, and a person is asked (`Break_Remedies_BusyForever`). Any other unknown may have run, so
its claim is never freed (`Break_Remedies_FreeRan`).

When `Acts` itself is too busy to write the claim, nothing was claimed or resumed. The check then
answers that unknown, and its timer brings the next check after `again_after:` (F-949).

**A report waits for the work of its brief** (F-943, `Delegate.tla`'s `ReportArrives`,
`ClosedWithNothingOpen` and `BoundHoldsReply`). A headless turn that starts a background `Bash`
command writes its `result` while the command runs (measured on Claude Code 2.1.322, F-184).
F-184 took that result as the report, so that no command could hold it up. That is reversed.
The result said "the tests run", it woke the parent, and the real end was told quietly, so the
parent acted on work that was not done. F-184's fear is met by the bound instead: past
`open_bound:`, or once the process is gone, the parent gets a notice with the last reply in
full, and it names what is open. So that result is progress, which the parent pulls with
`look`. The report is the reply of the first turn that ends with no command of the brief's
open (`Stream.Fold.chain/2`). A delegate with nothing in the background reports at its result,
as before. One whose report waits still counts for its parent's cap: it works.
`run_delegate` at its own limit answers `last_reply` and `open`, not a bare timeout. When the
process is gone and no settle has read that yet, it answers `gone` too, and `next`: no report
comes, the notice follows, and the parent checks what is left and starts it again (F-981). A row
reported before this rule keeps its report and gets no second one.

A report waits for work of the framework's too (F-960, F-975, `StandsWithNothingDue`): a
run, a job or a held wait of the delegate's that is open, and an end of one that no turn has
taken in yet. The turn that takes the end closes the chain, and its reply is the report. When
the work ends with nothing to tell, the last reply of the chain is the report. `Delegates` asks
the parts first and `Mailbox`'s rows after, both fresh. A part forgets an end only once its row
is stored, so an end between the two reads is seen; the other way round it is lost
(`Break_Delegate_LooksOnce`). A rerun's notice closes nothing (`RerunCloses`). A run's own time
does not count toward `open_bound:`. A held wait's does (`WaitUncounted`), and so does the time
of an end whose row rests `unknown` (`RestHolds`). Past the bound a held wait brings the notice,
which names `wait <id>`; a resting row brings the last reply as the report. A parent's `end`
meanwhile is refused with `why: "work"` and the names in `work`. A tool call of the delegate's
that was told its outcome comes later is held work too, as a held wait is (F-983). It is open
while its row in `mcp_calls` is `later` (`MCP.later_calls/3`), and its message `mcp-call:<id>` is
its end. The notice at the bound names it `call <id>`. The parts are asked once in
60 s, and at once when a turn has ended since. So work that ends with no notice is seen up to
60 s later.

A headless delegate's held result needs no store of its own (F-975). It is a line of the log, and
`Stream` writes its fold, with each message's result, in one transaction with the log's offset.
So a restart reads the result there and asks the parts and `Mailbox` again. An end is a message
too, and its result in the fold is the reply of the turn that took it. One that a hook brings
into a running turn is taken only at that turn's end (`StandsAfterTurns`,
`Break_Delegate_JoinStands`). When another's message began that turn, the report holds the last
reply to the brief and that turn's. A command such a turn leaves open holds the report as well.
While `Mailbox` or a part does not answer, no report is taken, since an end may be in it. The
question is asked again after `again_after:`, for either kind of delegate.

A turn may be over before `Mailbox` marks the row of the end it took as delivered. The report
waits for that mark, which comes as a `mailbox` cue and brings the next ask at once (`RowMarked`,
`Break_Delegate_MarkUncued`). Once the process is gone, no mark is waited for.

The operator's forced stop takes no report, but it drops no reply that is held. The last reply
goes to the parent in a notice that names the open work, as at the bound. The delegate's row keeps
the notice as `held` before the stop, and the settle hands it over. So the stop waits for no
`Mailbox`, and a restart in between tells it once. When the reply can't be read, the stop goes on
and the notice says so.

The command's end
(`task_notification`, and `background_tasks_changed` listing none) starts a turn of Claude
Code's own, which opens with a new `system`/`init` and ends with a `result` that names no
message: `Stream.Fold` reads that init as a turn running, so nothing is written into it, and
its result closes the brief's work, or is told to the parent as a turn of its own once the
report is taken (F-155), never as a second report or a reply (`Remedies.tla`'s `OneReport`,
`Break_Remedies_LastResult`). The process meanwhile holds
its cap and lease, and `Sessions.stop/2` refuses it `turn_running`. Only a stop `for: :now` ends a
delegate whatever it does, by SIGTERM to its pid and start time (F-891, `StreamLink.tla`'s `Kills`).

**When a delegate reads idle after a background command** (F-204, from F-196's new-6). The
command's end and the init of the turn it begins are two events in the log, and a read can
fall between them. So a command's end read while the turn reads ended makes the fold
`waking`, stamped with that read's time: busy, not idle, until that turn's init begins it and
its `result` ends it. Only then does the delegate read idle again, and `Mailbox` hands a
parent's message on only on an idle read, so none goes into that turn (`Remedies.tla`'s
`NoMessageIntoOwnTurn`, `Break_Remedies_IdleAtEnd`). An end during a running turn joins that
turn and changes nothing. A release that starts no turn at the end would leave the delegate
busy for ever, so the wait is bounded: past `Stream`'s `wake:` (30 s by default, the config's
`parts` `stream` `wake`) with no init read, the delegate reads idle again and the fold counts
it in `unwoken` (`ReadsIdleAgain`, `Break_Remedies_NoBound`). The model takes the bound as
longer than the gap between an end and its init, so it passes only where no init comes; the
release check records that gap with the background command.

**An agent's compaction while it runs** (F-884, `Compaction.tla`). Each agent in the tree has
`compacting`, and `conversation/3` answers the same value as `compaction`: nil, or `%{state,
since, trigger, why}`. `Sessions.Compaction.of/2` reads it. `state` is `:running`, or `:unknown`
when it ran and nothing says yet that it ended; an app may say "may be compacting" for that. `why`
says which: `restart` (nothing was read since the tree came up), `unread` (the last read failed) or
`retrying` (a retry line is drawn in the spinner's place). `since` is wall-clock ms. `trigger` is
nil while it runs, since no source names it; the transcript's `compact_boundary` does at the end.

- **An interactive session's** is the agent row's `compacting`, written by the look that reads its
  pane for a menu every `look:` ms, so no pane is read more. The spinner sets it. Any other screen
  that can be placed clears it. A retry line, a failed read or a screen that cannot be placed makes
  a running one unknown (`Settles`, `Break_Compaction_KeepAtFailed`). `since` is the read's time
  less the spinner's clock, and is kept while the clock agrees within 10 s.
- **A headless session's** is its `Stream` row's `compacting`, written with its fold. A
  `system`/`status` line of `compacting` sets it. A `status: null` line with a `compact_result`,
  `compact_boundary`, `result`, a new `init`, the exit or a resume clears it. A `status: null` with
  no `compact_result` is something else, such as a change of the permission mode.
- **A start of the tree** makes a stored `running` unknown until a read of this life
  (`SeenThisLife`). A field that names another start of the agent, or a row that is not running,
  reads nil (`OwnStart`, `NotGone`).
- **No hook is asked.** `PreCompact` comes for a subagent's compaction and for a summary made
  ahead too, and no hook says that one failed or was interrupted (`Break_Compaction_Hooks`,
  `Break_Compaction_HooksEnd`). A compaction that succeeds also posts a `SubagentStop` with an
  empty `agent_type`: its summary's, for an agent nobody started.
- **How late.** A pane's start and end show within `look:` ms and the read; a compaction shorter
  than that may never show. An open chat has both within a quarter second by `watch_pane/3`, whose
  `pane.activity` says `compacting`. The feed of agents holds the agent row, so it has an
  interactive session's. A headless one's is in the tree, cued on `stream:<host>`.

**An agent's background commands in the tree** (F-259, `Background.tla`). `Tracker.agents/2`
gives each agent `background`: `%{count, since, source, groups}`, or `{:unknown, reason}` where
no source can know, never a count of 0. A headless delegate's is its `Stream` fold's `tasks`, each
stamped with the read that saw it start (`source` `stream`). An interactive session's comes from
two sources, measured on Claude Code 2.1.322's bundle. The `Stop` input's `background_tasks`
lists each task in flight; a command is one of type `shell`. The session file says `shell` while
a `local_bash` task is not finished after the turn, and `idle` once none is, and stamps
`statusUpdatedAt` at each write. No hook fires when a command ends between turns. So a file
whose status was written after the newest `Stop` row says the count now (`session_file`):
`idle` is 0, `shell` at least 1. Otherwise the newest `Stop` says it (`stop`). With no `Stop`
row and no such file, it is `{:unknown, :no_stop}`. A `Stop` body is decoded once, when its row
enters the `Tracker`'s view: the view keeps the ids of its shells and not the rest of the body,
which `Intake`'s table still has (F-935). A post-tool row's time is read once too. A `busy` file
says nothing of commands
from before its turn, and an older file never empties a newer `Stop`
(`Break_Background_StaleFile`). An agent with no process has none (`process`). `groups` is a
host's read of the process's groups (`StuckBackgrounds.Groups`), asked with `agents/2`'s
`groups:` option: a count on Linux, `{:unknown, :no_proc}` on macOS, nil when not asked. It
decides nothing, since a group may be an MCP server (F-259's new-1).

**What a session waits on, itemized** (F-443). Beside `background`, each agent in the tree has
`background_open` and `subagents_open`, read from its transcript's fold (`Transcripts.Fold`'s
`shells` and `subagents`), oldest first. A background command is a `Bash` call with
`run_in_background: true`, or one whose result says it was moved to the background (at its
timeout, or by a person): `%{id, summary, started_at, until}`, its `id` the task id its result
names (`toolUseResult.backgroundTaskId` on 2.1.322), its `summary` the call's `description` or
its command's first 80 characters. A subagent is an `Agent` call not yet ended: `%{id,
description, started_at, until}`, `id` its `agent_id`. `until` is a hint only when the call
gives one: its own `timeout` (ms) from `started_at`, and nil for a moved command, whose
`timeout` bounded only its foreground wait. A flag's unit of measure depends on its program (`mix
test --timeout` counts ms), so a flag counts only for a program the embedding app lists in its
`Tracker`'s `open_work: [until_flags: [{program, flag}]]` (default `[]`; the config's
`parts: %{tracker: %{open_work: …}}`, which the tree passes to its start, F-446): `flag <s>` or
`flag=<s>` of whole seconds after a word whose base name is `program`, in the same simple
command. The nearest bound wins; a subagent's `until` is always nil. An item closes on the
`<task-notification>` that names its task id or its call, on a `TaskStop` of its id (or a
subagent's name) whose result is not an error, or when the session is `ended` or `gone`. Claude
Code ends a process's commands when it exits and writes no notification, so an item started
before the agent row's newest start (`started_at`, which a resume writes) is left out; this
reads the framework's own record of the start rather than a resume line in the transcript,
which no unit has measured. `count` stays as it was. This is a fold over a file, so a fold
rebuilt from the transcript gives the same lists; closing depends on no timing, so there is no
model. A fold whose first read was bounded (F-244) does not know commands started before its
part.

**A background command has an owner** (F-888, `BackgroundOwner.tla`). Claude Code keeps the
commands of a subagent that ends its turn normally: the subagent is parked, and wakes when one of
them ends. An interactive session puts no bound on that, so a forgotten command once held a move
for days. `Backgrounds` (`caf_backgrounds`, one per host) keeps one row per background command in
the table `backgrounds`: its agent, session, task, command, and the subagent that started it. A row
is made from the `PostToolUse` row of the call, which `Intake` keeps with the subagent's
`agent_id` and the task. A process never makes a row, so the framework's own waiter hook, which
runs under the session too, is never listed and never taken for a command.

A `Bash` command's process is the one that leads its own group and has the task's output file as
its stdout (`Backgrounds.Processes`, one shell on the host: `/proc` on Linux, `lsof` on macOS). When
the call's response names no file, it is taken from beside the session's scratchpad. From then on its
pid and start time say whether it runs, read each `interval:` (60 s) while a command is open. A command
with no known process says why (`unread`: a `Monitor` never has one). It is taken as ended when the
list of a `Stop` or `SubagentStop` of its session leaves its task out, or when its session's process
is gone. The stop of the agent that started it counts at once. Another agent's counts only when it
was posted over 5 s after the command's start, as its list may be older than the command.

A `SubagentStop` whose `agent_id` owns open commands parks them. Claude Code posts one for its
internal forks too, which own none. The subagent's next tool call ends the park. The session's
agent is told of each command once, 10 s after the park (`settle:`) with `wake: false`, so a
command that ended by then costs nothing. One still parked after 10 min (`parked_bound:`) wakes the
agent, once. The framework ends none of them by itself: the text names the task, which `TaskStop`
ends. A notice's key is the command's, so a restart tells nothing twice.

**A command with no record** has one from the first `Stop` or `SubagentStop` that lists it (`Adopt`).
Those lists also name shells that ended long ago, so its row stays only when a process has its output
file. The row says `found: "listed"`, its `owner` is nil, and `started_at` is when it was listed. The
call's hook may still come, as another agent's stop can be heard first. It then names the owner
(`Record`). With none 10 s after the listing, the agent is told once, with `wake: false`, that the
command counts as its own. A `Monitor` is never found so, since it has no output file.

**A command whose session's process is gone** may run on. The row then has `left_at`, the command is
the session's own, and its park ends. The agent is told once, 10 s later and in the same way. Such a
command holds no move, and `TaskStop` does not know it. A hook that is older than the start of its
agent's process was an earlier process's, so its command has `left_at` from the start. So the agent itself may end it with
`stop_background`, which refuses an agent its own command in every other case (`not_left`).

**A command that runs on is named again and again** (`Pass`): 1 h after its start (`bound:`), then
1 h, 2 h, 4 h and so on after the notice before, so never twice within an hour. Its agent is told
with `wake: false`. From the second notice on, a delegate's
parent is told too, and woken, with the command's text cut to one short line. A main session has no
parent, and `Mailbox` takes no message to the operator. So the row says it: `named` (how often)
and `named_at`, with the cue `backgrounds`. What came due while the framework was down is named
once. A command whose process was looked for and not found is not named, as it may have ended. Each
text that names a tool says to call `reload_tools` once when the session does not have it.

**A command whose run waits or goes on is not named** (F-918, `WaitIsQuiet` and `FullHour`). A
`caf-run` client below the command is known by its pid and start time, which its run was asked
under. Each look asks `Runs.Open` once for all clients it found. It reads the `Scheduler`'s queued
requests and held leases (`open_runs/2`), and the follow's rows not ended (`Runs.Follow.open_runs/2`).
The command's row keeps the answer: `run` is `open`, `over` or `unread`, and `run_at` when that
changed. The hour counts from the first look that reads the run over, also after a restart. With no
answer the row reads `unread` and the hour starts again, once. The notice after it says that it is
not known whether the run waits. A run once read over stays so through a look with no answer. Such a
command is still open work: a move and an agent's end see it as before.

`keep_background(task, timeout, why)` (`Backgrounds.keep/5`, `Keep`) quiets these notices and the 10 min
wake until a time, 24 h at most. A session's agent keeps its own command, and the operator any. When it
ends, what passed meanwhile is named once. A second keep replaces the first. Nothing is ended by it.

`background_commands/2` (`Backgrounds.running/3`) lists the open commands, cued on `backgrounds`.
A command whose hook did not reach the framework has no row until a stop lists it, so an empty list
never means that none runs.
`looks_like` is `"wait"` when the text reads as a sleep or a waiting loop: for display only,
and nothing is ended, or moved, because of it (`Break_BackgroundOwner_GuessFromText`).

**Which commands only wait** (F-888, `Backgrounds.waiting/4`, `Backgrounds.Cuts`) is read when asked, and
no row keeps it. A command is work until one of two rules says that it waits:

- **The framework wrote the whole command**: its rewrite gives the run the call's own `tool_use_id` as id.
- **The app says so**, by the config's `cuts`. Its `cut/2` is given the command's processes with their
  arguments, and its runs, and answers what the command waits for as `hold_wait` takes it. It has 5 s
  in a process of its own. No answer, or any other, is `unknown`, which holds a move as work does.

The framework checks both. A wait for a run needs that run to be `sent`, and its client to be the only
`caf-run` client of the command. A run whose job was lost waits for a host again, and its place in that queue
ends with its client. `Runs.Follow.called/2` says `queued` of it until its next job is read running, or it
follows the lost one again, so its command holds the move (F-924). Any other wait needs a command with no client. One ask takes many
commands, in one time for all. The answer is old at once, so nothing is ended by it: a cut looks again
once the command stands still (`Break_ScriptCut_NoLook`).

**The results of a cut run** (F-888, `Runs.Results`, `ScriptCut.tla`). A script often writes what its run
gave, once its `caf-run` ended. A cut script writes nothing, so the app does it. The script gives what the
app needs for that as it starts the run: `caf-run --data <text>`, one line of UTF-8, 2 000 bytes at most,
which is kept on the run's row.

- **Owed.** The write of a cut run's end also says `results = owed`, with a deadline 5 min later. It does so
  only for a run with data, and when the app's `cuts` has `results/2`.
- **Written.** `Runs.Results` copies the job's whole log to a file, and calls `results/2` with the run's exit,
  data, fetched paths and that file. A log that cannot be read, or one over 256 MiB (`:too_large`), is said to
  the app, which is still called.
  `{:ok, text}` gives the agent a line of 500 bytes at most.
- **Not written.** A raise, another answer, or none by the deadline ends the debt, with why. It is not called
  again. A restart calls it again until the same deadline, so the app must allow a second call.
- **The wake.** A held wait on the run stays open while results are owed, and its wake says what became of
  them. A cut run that owes nothing wakes at its end, and the wake names its job and host. `Runs.Follow`
  does not itself tell the agent the end of a cut run: the held wait does.

**A stop of a background command** (F-888, `Backgrounds.stop/5`, `BackgroundStop.tla`; the tool
`stop_background`) is asked by a person, or by a parent for its delegate. It ends every process of the
command, since a runner puts its work in process groups of their own. Each round reads the host
(`Backgrounds.Processes`), works out what is the command's (`Backgrounds.Tree`), stores the new ones on
the row by pid and start time, and only then signals them. TERM goes to all first. What still runs
after 5 s gets KILL, for at most three rounds. The reads within the 5 s store what is new too, since its
parent may end before the next one. Only a read that finds nothing says `stopped`. Past the
last round the answer is unknown, names what is left, and the stop may be asked again. The stop runs in
a process of its own (`Backgrounds.Stop`), so the part answers other calls meanwhile. A restart goes on
from the row.

- **What is the command's**: what descends from it, and what is in a process group or a session of one
  of its processes. A known number is not followed when the host started again since, as a daemon's
  group may then have it.
- **Never signaled**: an agent's process, the framework, another recorded command, a tmux or dtach
  server, and what runs below one of them. The answer names each one it met, and a server's socket.
  A command whose own process is one is refused `protected`. When it became one after a signal, the
  answer is unknown, since a refusal says that nothing was done.
- **A run**: a `caf-run` client below the command cancels its run at TERM. The row says before the stop
  that a client is there (`cancels_run`). The answer says `canceled` only when the run's row holds the
  cancel (`Runs.Follow.called/2`), and else `not_known`.
- **No known process**, as a `Monitor`'s: refused `no_pid`, naming `TaskStop` by its agent. Asked again
  with `ask: true`, the framework sends the agent that ask as a message that wakes it. The command may
  still run, so its row stays open. On macOS one is not found when `lsof` escapes a character of its
  output file's path.
- **Not found**: a process in a session of its own whose parent ended before a read saw it. macOS gives
  no session numbers, so there it is one in a process group of its own.

**A cut of a background command** (F-888, `Backgrounds.cut/6`, `ScriptCut.tla`) is a move's stop of a
command that only waits, such as a script that waits for its `caf-run` (`Mover.Cuts`). A stop's TERM
would run the client's trap, which cancels the run. So `Backgrounds.Cut` sends no TERM:

1. **Stop where it stands.** Each process gets SIGSTOP by itself, a parent before its children, until a read
   finds all of them stopped. After 10 s the command goes on, and the answer names those that did not stop.
2. **Look.** With nothing moving, the caller's `look` says whether the command still only waits. It has 5 s.
3. **Mark.** The command's row says `cut`, and then `Runs.Follow.mark_cut/2` marks its runs (`cut_at`).
   It refuses, and marks none, when one of them had ended: its end may be told already. It refuses too when
   one waits for a host again, which the look may have missed (F-924). All marks are one write, so a crash
   leaves all of these runs marked or none.
4. **KILL**, one by one from the bottom up, for at most three rounds.

When 1, 2 or 3 says no, each process gets SIGCONT, from the bottom up, and the answer is a refusal that says
that the command works. A mark with no answer may have been made: the command stands still, and the mark is
asked again each 30 s. Each signal checks the pid and the start time. A stop and a cut never join: each is
refused while the other is on the row.

A restart goes on from the row. Before the look (`stilling`) the command is let go on. After it (`cut`) the
mark is asked again, and its answer decides: the KILL follows, or the command goes on. While the framework
is down, a command in step 1 or 2 stands still. So `Backgrounds.LetGo` starts right after the
instance's `Registry`, before every slower part, and sends the SIGCONT before the start goes on.

**A held wait** (F-888, `HeldWait.tla`). An agent that waits in a shell of its own session keeps that
session from a move. `Waits` (`caf_waits`, one per host) holds the wait instead: one row in the table
`waits`, and one message that wakes the agent when the wait ends. What can be waited on is the start
option `kinds:`. A kind is two functions: `take` makes the key to wait by, and `read` says of all open
keys at once what became of each.

- **The framework's kinds** (`Waits.Kinds`, pure): `run`, a `caf-run` on another host, by its row in
  `Runs.Follow`; `job`, by its row in `Jobs`; and `pid`, any process of this host, by the start time read
  at the ask. A run on this host has no row, so its `pid` is waited on.
- **A line of a file** (`line`, `Waits.Lines`) is waited on from the file's start or from the ask. A read
  takes 16 MiB at most and goes on from its mark, so a large log is not read again. A file replaced, made
  shorter or written anew ends the wait `unknown`, never as "no match".
- **A service** (`service`, `Services.look/5`) is waited on `until` what `service_wait` takes: a log line, a
  port or its exit. The wait names the start that ran at the ask. So a restart between two reads is seen as
  that start's exit.
- **An app's kinds** are the config's `wait_kinds`, by name, each a module that implements `Waits.Kind`: a
  landing by its stack, say, or the app's own next start. A kind may need more values than its own: "the
  app was restarted" needs `since`, the start to see replaced. An ask without one is refused `needs`. Such
  a kind has no cue, so its end is seen within 30 s.
- **Who asks**: a main session, with `hold_wait`. A delegate is refused `not_main`, with what it does
  instead: its report is taken from a turn that ends, so a held wait would end its work.
- **A person** reads the open waits with `CodingAgentFramework.waits/2`, cued on `waits`, and cancels one
  with `Operator.cancel_wait/2`, an act in `Acts`.
- **The tree** shows each agent's open waits as `held_waits`: `%{id, on, note, asked_at, until}`, oldest
  first. The `Tracker` reads them as one more table, at the cue `waits`. A stopped session keeps its waits.
- **Read, not only cued.** A kind is read at the start, after its cues and every 30 s, in one bounded
  process. One that hangs or raises has no answer for its own keys, and delays no other kind.
- **An end is one write on an open row**: `ended`, `expired` (it still ran after `until`; nothing is
  stopped), `unknown` (its record is gone, or no answer after `until`) or `canceled`. Only a read that
  began after `until` may end a wait by it.
- **The wake** has the key `wait:<host>:<id>`, and an id is never given again. Only an answer that says it
  is stored marks the row told. Until then it is told again every 30 s, and `Mailbox` stores it once.
- **A cancel** by the agent is quiet. The operator's wakes the agent, which may have ended its turn on
  that wait. An agent that ended for good has its waits closed.
- **`holder`** names the part that asked for the agent, as a move does. That part's cancel is quiet too.
  Once the agent asks for the same thing, `holder` is nil and only the agent or the operator cancels it.

Built in F-184: `stuck_background` (`StuckBackgrounds`, in `caf_recoveries`, one per host):
a running headless delegate whose fold's turn ended with a result while Claude Code still
lists a task (`Stream.Fold`'s `background`), and a process group its process started that has
used no CPU time for `quiet:` (ten minutes), read from `/proc/<pid>/stat` of the group's
members on Linux (`StuckBackgrounds.Groups`) and `unknown` on macOS, never stuck. Claude Code
spawns each shell command detached, its own group, and no event names its pid, so a group is
any led by a descendant of the delegate's process outside its own group (F-184's new-1). One
state per group (its leader's pid and start time); the remedy is TERM to the group by that
record, once per state; its outcome is read from the next `background_tasks_changed`: a task
gone from it is recovered, all still listed fails the verify. The end it brings lets the
report come, so no partial one goes (`StuckAfterTurn`, F-943). And `hooks_silent` (`HooksSilent`): the newest tool call in an agent's
transcript older than a bound with no `Intake` row of its session written since, shown only;
it reads a transcript's last part again only once `Transcripts.offset/4` moved (F-299).
These two read at the tree's `interval` as well as at their cues (F-190): a hung command writes
nothing to the stream, so no cue would read its group again. Not built: `mcp_dropped` (F-183's
new-2).

The first remedies on this shape, decided (F-180's new-6), each a small unit:

| Symptom | Read from | Remedy | Its bound |
|---|---|---|---|
| `stuck_background` | a delegate whose report was taken while Claude Code still lists a background task of it, and a process group of its process used no CPU time for a bound, read from `/proc` on Linux; on macOS it reads `unknown`, never stuck (F-184) | end that group by its record (its leader's pid and start time); its outcome read from the next `background_tasks_changed`; no partial report; off by default (shown only) until a run on Linux records the group's shape, since a quiet stdio MCP server spawned the same way would read as stuck; an operator turns it on with `remedies:` | once per state |
| `absent_main` | a declared main session whose process is gone while the tree runs | one resume through `Mains` under the `Scheduler` | once per absence; a second absence within a bound is a `remedy` prompt |
| `hooks_silent` | a tool call the transcript shows with no `Intake` row of its session within a bound (F-184) | none: shown only | — |
| `stuck_link` | the link to a host that is stuck at a fact this instance can't take (F-925, `StuckLinks`) | none: a person passes over the fact (`pass_fact/4`) | — |
| `host_down` | a host whose link's processes ended more often than `restarts` allows, or could not start (F-958, `StuckLinks`); never one that is only off | none: a person answers its `restarts` prompt, or starts it from the page | — |
| `mcp_dropped` | an agent's MCP connection gone | none yet: shown only | — |
| `limited` | an account's usage limit ("Usage limits", F-181) | `press_stop`, `go_on`, `move` | as "Usage limits" says |

A usage-limit remedy is an instance of this healer: its symptom `limited`, its remedies
`press_stop`, `go_on` and `move`, each an entry on the list with its cap, recorded, claimed,
verified and asked as every other; `Limit.tla` says when each is legal. A limit kind's ask is
its `limit` prompt on the agent row where `Limit.tla` names one (a press whose outcome is
unknown, a word or a move refused or unknown, a claim a restart cut), never a `remedy` prompt
beside it, so a person is asked about one wait once (F-186's new-4); only a kind off the list
or past its cap is asked in the `Watch`.

**What each turn cost, and what woke it** (F-487, F-736). `TurnCosts` keeps one row per API
message of each transcript, with its tokens, its tools and its cause. A chain of turns begins
at each line that begins a turn: a prompt, or the user line Claude Code writes when it takes a
`<task-notification>` into an ended turn, a Stop hook's block among them. A text queued into a
running turn continues the chain. The chain's `cause_kind` is read from that line's shape,
first match wins:

| `cause_kind` | The line | `cause_id` |
|---|---|---|
| `start` | the session's first such line | the uuid of its mark, if any |
| `compact` | Claude Code's compact summary (`isCompactSummary`), which quotes old marks | none |
| `message` | a `[delivery <uuid>]` mark, typed or in a Stop hook's block | the first mark's uuid |
| `wake` | the framework's wake line, `[wake <uuid>]` | the uuid |
| `operator` | text a person typed remains once `Intake.Injected` removes Claude Code's blocks | none |
| `operator_pasted` | that text is only `<pasted_content>` blocks | none |
| `hook` | a hook's feedback with no mark | the hook's command |
| `task` | a background task's `<task-notification>`, or a subagent's hand-back | the task id |
| `peer` | a message from another Claude session | none |
| `subagent` | any turn of a subagent's own file | the parent's `Agent` call |
| `unknown` | any other shape, and turns before the first line a cut read finds | none |

No shape is `operator` by default. Which row a `start` or `message` delivered is read from
`messages.kind` (brief, resume, msg, reply, notice, answer), never copied: `message_kind` is a
group key of `TurnCosts.read/2` and the `cost` tool. A `cause_id` is the line's first mark, a
riding row's when rows ride (F-638); a conversation entry's `message` is the last, the row
handed on, and its `messages` all of them (`conversation/3`, F-858). A `[quoted delivery
<uuid>]`, as `Mailbox` writes a mark a row's own text holds, is no mark.

**A turn is counted once, whatever account its session moves to** (F-892). A move copies the
transcript, so the same messages are read again under the new account. A row's key is therefore
`host, session_id, message_id`, and a tool call's `host, session_id, tool_use_id`. The row's
`account` is the one that first stored it, where the turn ran. A reading under another account
adds no row. It changes the usage, the model and the tools only when it read further into the
message: more output, or as much output and more calls. It never changes the account, the cause or
the partial mark. The session stays in the key: whether a forked session repeats message ids is
not known.

A file an earlier build made has such turns twice. `Transcripts` sets its old tables aside as it
opens it, in one short transaction, makes empty ones and is started (`TurnCosts.Repair`). Then it
copies the old rows, oldest first, one step of 1,000 rows a message to itself, between its other
work. Each step stores how far it got, so a restart goes on there; a step that failed is logged
and tried again after 5 s, and never ends the part. A write first brings over the old rows of its
turns and calls that are not copied yet, in its own transaction, so the oldest row's account,
cause and agent stay. The last steps drop the old tables, and a `turn_costs:<host>` cue with no
`ids` says so. Until then `TurnCosts.read/2` answers `partial: true`. So a past day's total may go
down once: the doubled turns leave the account the session moved to. Going back to an earlier
build needs the file from before.

### Extensions

An app brings its own powers (a knowledge base, connectors to issue trackers, pull requests and
project boards) as extensions. An extension is a bundle the app registers in its config, built
on what Claude Code already understands, so the agent is told enough every time and never
flooded:

- **one verb at most**, its acts as an option (`issues(act: :comment, …)`), served by
  `Team.operate/4` with the same checks, rows and timeouts as the seven. Its `act:` option
  names the action the call takes, and need not write an `Acts` row ("Act" in "Concepts");
- **a skill** that teaches it: Claude Code shows its one-line description always and reads the
  body when the work calls for it, so the bundle's long text costs nothing until it is needed;
  the framework writes it into the agent's launch, never copied into a repository;
- **context at the right moment**, by the framework: entries relevant to a brief attached to it
  as `delegate` stores it, and entries relevant to a prompt or a tool call given by the hook's
  `additionalContext`, each a short pointer with its id, never a whole record;
- **events in**: an outside event (a CI run ended, a review, a merge) recorded as a fact in the
  `Ledger`, which fires the subscriptions of `wait_for`;
- **guards**: a rule that exists to catch a repeated mistake becomes a `PreToolUse` match that
  corrects the call or denies it with a reason naming the right verb, counted as `guard_fired`
  so a guard that keeps firing is a symptom, not a longer prose rule;
- **scope**: roles (main session, delegate, reviewer) and projects, so an agent sees only the
  verbs, skills and context its work needs.

Built so far (F-154): the bundle in the config as `CodingAgentFramework.Extension` (a name,
a scope, and its tools, each a name under the bundle's, a schema, a description and a function
of the caller and the arguments), served on the agents' MCP endpoint beside the framework's
tools, listed and called only where its scope holds the agent (`Grants.may_call?/3`), each call
a row in `mcp_calls`, its crash and its deadline answered `unknown`. The config names each
bundle as data, `{module, opts}` (F-188): the tree makes it with the module's `bundle/2`, given
a lookup of the parts that a tool calls when it runs, so the config holds no function. Several tools per bundle
stand until B5 makes the verbs (F-154's new-1). The app's `PreToolUse` callback corrects a
call (F-169): `{:allow, updated_input: map, additional_context: text}` and `{:deny, reason,
additional_context: text}`, written as Claude Code's `updatedInput` and `additionalContext`
(at most 10,000 characters; a longer one, or any answer out of shape, a value that does not
encode as JSON among them (F-201), is a pass whose row's `problem` names why, never a crash).

Each tool says where it runs for an agent on another host (F-891): `place: :node`, on that host in
the agent's worktree, or `place: :instance`, in the app. There is no default. One release takes a
tool that says nothing, so that an app can add the key, and a later one refuses it. `moment: true`
marks a call that must not act late. `commit: true` gives the tool the commit that the caller's branch
is at, as the argument `caller_commit`, on this host too, or nil when there is none.

An extension adds no protocol of its own: its events go through `Mailbox`'s subscriptions, its
acts through `Team`'s claims, its questions to a person through `Prompts`, and its context is a
pure function of the brief or the prompt. One that needs a protocol over time models it first,
as any part does.

Where a rule goes is decided by what it is: always true and short, the root instructions; needed
for a kind of work, a skill or the brief; needed at a known event, a hook's context; with no
exception, a guard, not text.

### Processes and restarts

The framework is an OTP application in shape as well as in name: what can fail alone runs alone,
and a crash is healed by its supervisor, deterministically, from the rows.

- **One build, two roles** (F-891). The config's `role` starts the app as an *instance* or as the
  *node* of another host. The tree is two lists of children, one after the other: the parts that
  run beside the agents, then the parts that hold a row or a decision of the whole instance. An
  instance starts both. A node starts those of the first list it has a use for, then its own:
  its end of the link (`Link.Node`), `Sessions.Node`, which carries out the instance's orders,
  `Runs.NodeAsker`, which asks the instance for the leases of heavy commands, `Prompts.Node`,
  `Recoveries.Ends`, `Logins.Facts`, and the reader of failed logins (`Config.node_parts/0`). `Registry`,
  `Transcripts`, `Stream` and `Sessions` run there as they do in an instance, for delegates only.
  So its `Sessions` has no `Inlet`, and nothing of the instance's mail, leases, projects or copies:
  it refuses a sweep, `:no_uses`, and runs no tidy pass. A delegate's viewer opens on a tmux server
  of the node's own home. `Link.Listener`, its last part, opens the socket that the instance's ssh
  comes to, `<home>/link/node.sock`, in a folder that only its user may enter. The instance knows
  that home from the host's entry, `node: %{home: dir, cap: n}`, where `n` is how many agents the
  host takes at once, and none without `cap`. The node's home is its own, with one
  database, `node.db`, which is also the mark of its kind: a node is refused on an instance's home
  and an instance on a node's, `{:home_kind, recorded}`, before either writes anything.
- **One agent process per agent.** `Sessions` keeps a `DynamicSupervisor` of agent processes,
  each a small `GenServer` found by the agent's name in a `Registry` of the instance's own (named
  from the app's instance name, never a fixed atom). It owns its agent's row and life: the start
  and its settle, the stop, the move's phase, its startup dialogs, its idle bound, its turn
  state, the reads of its pane. It is the one writer of its row. The real agent, Claude Code,
  stays outside the BEAM under dtach, so no crash of the framework ends it. Today one `Sessions`
  process serves every agent, and one slow pane read or one stuck agent delays the rest (as
  F-153's run showed); after B4 one agent's trouble stays its own.
- **A restart re-adopts, never relaunches.** An agent process's `init` reads its row and its
  `Holder.Process` record and settles by `Start.tla`'s adoption, as a whole restart of the
  framework does today: a live process is adopted, a gone one settled, a start under way
  settled at its deadline. Nothing is started again because a process restarted. A call to it
  that a crash cut answers `{:unknown, :restarted}` to its caller.
- **A held process leaves the app's cgroup where the host says so** (F-274). On Linux, an app run
  as a systemd user unit with `KillMode=control-group` keeps every process it starts in that
  systemd unit's cgroup, and each stop or restart of the systemd unit sends them TERM, then KILL:
  every `dtach -n` holder, and so every agent and service, ended with the app. A host whose `scope`
  is `:systemd_user` (`Host`; the config's `scope` for the workstation) starts each holder through
  `systemd-run --user --scope --collect --expand-environment=no --unit=caf-<key>-<name>`, `<key>`
  from the holder's directory so two instances never share a systemd unit, and each tmux client that
  may start the server through a scope of its own. A `systemd-run` that fails (no user bus, no
  lingering) refuses the start, `{:refused, {:scope, output}}`; it never starts the holder
  without a scope. A systemd unit of that name still loaded, a process of the name's last start
  still in it, refuses it by the unit's name, `{:refused, {:scope_loaded, unit}}` (F-573). A
  move's resume waits it out as an unknown, up to the resume's deadline ("How `Mover` does
  it"). `:none` is the default, and macOS has no
  cgroup to leave. `KillMode=process` on the app's systemd unit is not the fix: it leaves the app's
  own child watchers behind, and it is the app's choice, not the library's.
  - **A scope an ended agent's children kept** (F-695, `model/tla/Scope.tla`). An agent can
    start children that outlive it, such as a dev server, and they keep its unit loaded: every
    later start of the name was refused `scope_loaded` until a person stopped the unit. So each
    start and resume in `Sessions` settles the scope first (`Holder.Process.settle_scope/3`),
    and the move's resume and the operator's resume both pass there. One shell on the host reads
    the unit (`systemctl --user show`: loaded and active), the name's socket, the holder's own
    record of the agent (`<name>.pid`: pid and start time), whether that process runs, and the
    unit's cgroup (`ControlGroup`, then its `cgroup.procs` and each pid's command line). The
    unit is stopped only when it is this name's unit, the socket is not live, the record is
    there and its process is gone, and the cgroup holds neither the record's pid nor a dtach
    master of the socket. What is left is then the ended session's children. The stop is
    `systemctl --user stop`, bounded (15 s), and the start's act notes what was stopped,
    `scope_stopped` (the unit and each pid with its command line, read before the stop); then
    the hold goes on once. A live socket refuses the start `{:live, name}`; a live agent, a
    dtach master in the unit or a unit already stopping refuses it `{:scope_loaded, unit}`; a
    read that fails or is unclear, such as no record, answers `{:unknown, reason}`, and the row
    is written `refused` with `{:scope_unknown, reason}`. None of these stops anything, and a
    process is never found by its name. The record, not the row, is what is read: a start
    clears the row's pid before its hold, while the record stays until the next hold runs. Jobs,
    services and copies do not settle their scopes.
  - The scope changes nothing for a stop by the framework: `Holder.Process` still signals the
    held program's process group by its record, and the scope, empty, is collected.
  - On the app's restart, the holders, their sessions and the tmux server live on in their
    scopes, and the app re-adopts them by their records and sockets, as above. A viewer pane is
    the tmux server's child, so it lives on too.
  - `systemd-run` and `systemctl` are the host's own programs, found on its `PATH` with the
    rest, never ones devenv brings: they are clients of the running user manager, which only the
    host's own systemd is, and a host without systemd has neither.
- **The restart budget is the healing budget.** The processes of one host's link run under a
  supervisor of their own with an intensity, the config's `restarts` (`Link.Hosts`). Past it that
  supervisor gives up, nothing starts it again by itself, and a person gets a prompt of kind
  `restarts` (F-958, `HostDown.tla`). It names the host and what ended last, and its one answer,
  `start`, starts them with a new budget. There is one prompt for each time the host is down. It
  closes once the host runs, whoever started it. The agents there run on meanwhile.
- **Not built: the same per agent and per account.** No agent has a process of its own yet (B4), so
  no supervisor counts one agent's crashes. `Sessions`, `Registry`, `Transcripts` and `Usage` are
  each one part of the instance's tree, for every agent and account. So a crash of one counts
  against the tree's one budget, and past it the whole tree ends ("The top", below). No prompt
  opens then, since the inbox ends with the tree. The agents run on under dtach, and the next
  start of the instance re-adopts them. B4 gives each agent such a supervisor. Then its `restarts`
  prompt is one more row that `Prompts` reads.
- **A read never waits on a host** (F-728, `Job.tla`'s `ReadsAnswered`). `Jobs` does its host
  work (the start's sweep, the settle of owed rows, a clone's drop) in a process of its own,
  linked to it, one work at a time in the order asked. The work writes rows through `Jobs`,
  which takes a write only from the work it runs now, and an end only on a row that holds
  none. Until the start's sweep ended, a run is refused `:sweeping` (class `wait`), so the
  sweep never drops what a run makes. `Jobs.host_work/1` shows the work and its queue.
- **The top.** The instance's supervisor is `:rest_for_one` in the order each box needs, the
  base first. Escalation goes up the tree as OTP's does; a restart of the whole instance is the
  restart every spec already models, and past the top's intensity the app's own supervisor
  decides, which for the example is a person.
- **A start waits on nothing** (F-739, after F-721). A part's `init` checks its options and
  opens its own store; it makes no call to another part. A failed `init` while the tree starts
  ends the whole start, and nothing restarts it, so one slow part, such as a `Scheduler` busy in
  its sweep, once stopped the app from starting at all. Each call a start needs goes in the
  part's `handle_continue`, which runs before any message is read, under the same bound as
  before. What its answer decides:
  - A part the tree depends on (`Delegates`, `Mains`, `Interventions`, a host's beat) stops on
    a refusal, with its reason. That is a crash after the start, so its supervisor restarts it,
    and the later parts with it. A drain's reopen logs its outcome and runs on, as F-721
    decided ("A stop drains the queue first").
  - **An unknown is owed** (F-936, F-940). Such a part does not stop on `{:unknown, _}`, as from
    a busy store. It keeps the step, logs one warning, and tries again each `again_after:`. A
    restart gains nothing there: the store is as busy for the next life, and the later parts
    would go down with it. Until the step is done, no answer says "there is none":
    - `Mains` keeps the rows it has not declared (`Checkout.tla`'s `Busy`). Each call answers
      `{:unknown, :store_busy}`, and no checkout is cloned or pulled.
    - `Delegates` runs its whole step again: the questions to its readers, an earlier build's
      table, and the claims of its last life (`StartQueue.tla`'s `UpBusy`). Each call answers
      `{:unknown, :store_busy}`. A cue is dropped, since the first settle reads every row.
    - `Interventions` reads its recorded facts again. A check answers `{:unknown, :store_busy}`.
    - A host's beat asks `Hosts` for its times again. It serves no call. The host has no new
      beat meanwhile, as when it does not answer.
  - **The cut of a last life's claims has a bound** (F-949, `ActsCut.tla`). A part that restarts
    closes the claims its last life left open in `Acts`. It reads the newest id in `Acts` first
    (`Acts.newest/2`, a read, which waits for no write lock), and the cut takes only ids up to
    it (`Acts.interrupt/3`'s `upto:`). So a cut that met a busy store is tried again later, and
    leaves the claims of the new life. This needs every claim to have a greater id than the
    rows before it, so a claim never takes over a `skipped` row: it sets that row aside, as a
    record with no state, and writes its own. A time would be no bound, since a clock can be
    set back. `Sessions` serves calls while its cut is owed. `Delegates` claims nothing before
    its start's step is done, and uses the same bound.
  - A healer (`Recoveries`, `AbsentMains`, `Limits`, `StuckBackgrounds`) logs the answer and
    runs on (`Recoveries.Cut`). It acts on nothing until its restart cut is taken, and each of
    its checks asks for the cut again; its checks come at its interval or its cues, so the next
    one is the explicit next try. A healer never takes later parts down with it.
  - **A busy store is waited for** (F-855). The open in an `init` waits up to 30 s for a file
    another connection holds (`Store.start_bound/0`), not the 2 s of a running part's writes.
    The later parts need the same file, so the start loses nothing by it. The wait covers the
    whole open: the schema, the added columns, and what the writer converts of an earlier
    build's rows (`Store.open/3`'s `finish:`). `Home.mark/1`, the tree's first write, waits the
    same. An open that took 2 s or more logs one line with its file and its time. Past the
    bound the part stops with `{:sqlite, {:busy, path, ms}}`, and no part runs without its
    store. A restarted part's `init` waits the same, so a busy store no longer spends the
    budget there; the tree's supervisor answers no `parts/1` meanwhile. No part can hold the
    file while it waits for this start: a write lock lasts one function's transaction, and no
    part's transaction calls another process. An app's `Records` guard runs inside one, so it
    must not ask the tree for its parts.
  - **The budget and the bounds.** A call that times out costs its whole bound, 5 s or more, so
    a part that stops only on its own timeouts stops at most once in each 5 s after a restart.
    Since F-940 none of the parts above does so at its start.
    OTP counts restarts in whole seconds, so at most two fall in any 5 s: the default budget,
    three in 5 s, is never spent by one such part. Two cases can spend it: an answer that comes
    at once, such as a `Stream` with no interval, and several parts that time out on their own
    bounds at about one time, as when the store is busy. Past the budget the tree ends, and the
    app's supervisor decides, as above. In `s` seconds one such part restarts at most
    `div(s, 5) + 1` times, so a config whose `restarts` allows fewer, such as one in 10 s, can
    be spent by one part alone.
  - The start order changes no spec: every spec already models a part's restart, its memory lost
    and its rows kept. `Checkout.tla` and `StartQueue.tla` model a start that is owed.

**How the specs meet OTP.** Every spec already has a restart of the framework: all memory lost,
the rows kept, every row re-read. A crash of one agent process is the same step for one agent:
its in-memory state (monitors, calls under way, timers, a press's task) lost, its row kept, and
the others untouched. B1 makes the restart in `Start.tla`, `Delegate.tla`, `Dialog.tla` and
`Move.tla` a step per agent (`Restart(a)`, named `RestartAgent` as in `Boxes.tla`; built in
F-164) beside the whole one, and checks every invariant under any interleaving of them, bounded
by `MaxRestarts`, which counts both. The budget is a bound, not fairness: a
`gave_up` agent leaves the liveness properties, which then require a prompt (`Prompt.tla`'s
`Escalated`). `Delivery.tla` keeps `Mailbox` one process: its one hand-on in flight per addressee is
its state, and a restart of it is the whole one already checked; the addressee's own restart
cuts the hand under way in its agent process (`AgentCut`), and the mark is kept for the
evidence (F-163's new-2). So the specs say what a crash may do, and OTP only decides when.

### Prompts

Everything that waits on a person, or on an agent's parent, is one prompt in one inbox,
answered from one place, whatever asked and however deep in the tree. Today an ask, a held
permission request and a startup dialog are three mechanisms with three answer functions; each
keeps its mechanism (the `Mailbox` row, `Intake`'s hold, `Sessions`' checked press), and
`Prompts` is the one front of all three and of every kind after them.

A prompt is a row: its owner's key (so one state opens one prompt), the asker's path (main
session, delegate, the delegate's own Claude Code subagent), its kind, the question, the options
by label, a default, a deadline, its owner and its status (`open`, `answering`, `answered`,
`expired`, `withdrawn`, `lost`). Its kinds and owners:

| Kind | Opened by | Its answer goes to |
|---|---|---|
| `permission` | `Sessions`, from a held `PermissionRequest`, a subagent's included (the hook names it); a headless delegate's `can_use_tool` request held in its `Stream` fold (F-190) | `Intake`'s hold; `Stream.answer/5` |
| `question` | `ask`, and Claude Code's question tool intercepted | `Mailbox`, a row to the agent |
| `startup` | `Sessions`, from a dialog read on the pane: trust, imports, a new account's onboarding screens (`theme`, `security_notes`, F-499, which the operator's rule presses), and a numbered menu no rule names before the session file, an onboarding menu say (`start_menu`, F-203, its options, no default); and any numbered menu no rule names on a running interactive session's screen (F-198), its options and `esc`, with no default and no deadline | `Sessions`' checked press; a menu's read back, the marker on the label before Enter |
| `plan` | `Sessions`, from a held call of Claude Code's plan exit | `Intake`'s hold |
| `elicitation` | `Sessions`, from an MCP server's request for input, held by its hook | `Intake`'s hold |
| `limit` | the start's owner (`Delegates`, `Mains`), for a start or resume every usable account refuses at a usage limit: its row `waiting` for the soonest reset, `wait` (its default at its deadline, the reset plus a margin) or `leave` (F-196); `Sessions`, with no deadline, for a `limited` agent past its bound of go-ons, a menu still shown after a press whose outcome is unknown, or a wait still shown past its reset ("Usage limits"); for a main session limited past `move_after` with another account that has room, offering "move to <account>" beside "wait" (F-181), one prompt per account and limit for all its mains (`limit:account:<account>:<until>`, each main ticked; F-416c) | the owner's row: it waits and picks its account again at its deadline, or is refused `left`; `Sessions`: go on now (the press cleared, the bound started again), move (a main's, only by this answer), or leave it; the account's: the mains to move, each once, or `wait` (none), with no deadline |
| `usage_credits` | `Sessions`, at Claude Code's limit menu, only where the account's record allows credits | `Sessions`' checked press of the label answered: "stop and wait" (its default at the deadline) or the credits |
| `login` | `Logins`, from an account whose `claude auth status`, read before a start or a resume, says it is not logged in (F-181), or whose session's screen, or headless delegate's result (F-570), ended a turn on "Login expired" or "Not logged in" (F-563, `Login.tla`), or whose session's `StopFailure` names `authentication_failed` (F-857, `LoginEvents`); its text then says the plan may have lapsed, which draws the same line | a person, at `bin/caf-login` or from the panel (`login_start`, F-482), then `check`: the login is checked again, and the prompt closes once a check finds it logged in, and rows held to a session that shows the line then go in (F-582); it closes too at a later `Stop` of a session that failed under it, and at a check a person's `/login` in such a session's pane runs (F-857) |
| `exit` | `Sessions`, from Claude Code's own exit prompt read on the pane | `Sessions`' checked press |
| `unreadable` | `Sessions`, on its running row, when `Mailbox`'s typed write answers that the screen still reads unrecognized after the `Inlet`'s one redraw (F-503c, `Inlet.tla`); one per agent, kept while open, no default and no deadline | `redraw` and `interrupt`: `Inlet.mend/4`, a read first and a key only over an unrecognized one; `end`: the agent's end by its kind |
| `remedy` | the `Watch`, for a symptom state its healer leaves to a person (F-182) | the `Watch`: "approve" puts the kind's remedy back on the allow-list; "leave"; for a state asked for its bound, "act" (the remedy once, under the person's claim, F-190) in place of "approve" |
| `restarts` | `StuckLinks`, for a host whose processes ended for good: its open `host_down` symptom (F-958); an agent's comes with B4 | `start`: the act of `start_host_link/3`, for that one end; no default and no deadline |
| `stop_cap` | the `Stop` hold, at Claude Code's cap of 8 blocks in a row, in place of being overridden (decided) | `Intake`'s hold: go on, or let the turn end |
| `policy` | the app (confirm a landing, say) | the app's callback |

**The rules.** A prompt is answered once, by its rightful answerer: a person, through the app,
for every kind; the asker's parent, through `answer`, for `permission`, `plan` and
`elicitation`, as a fix under a claim (`Grants`). An answer is checked against the prompt read
before its claim (a label it offers, a prompt still `open`), marked `answering`, handed to its
owner, and settled by the owner's answer: answered, refused (back to `open`), or unknown (kept,
never sent again). A person who answers on the pane first makes it `withdrawn`, read by its
owner. At its deadline a prompt whose kind declares a safe default (a `limit`'s wait) takes it,
recorded as the framework's; any other is `expired` and stays shown, since Claude Code no
longer reads the hold. A restart keeps every `open` row and settles an `answering` one by its
owner's evidence, as a dialog's press is settled today. Every write cues `prompts`.

**When an answered prompt leaves** (F-196, from F-192's new-1 and F-193's new-2): once its
owner's row no longer waits on the answer, the same read that showed it. A hold leaves once it
is not `held`, a dialog once its press was sent, an ask once its answer or withdrawal is
stored, a start's wait once it is answered for this reset (and opens again at a newer limit),
a login once a check finds it logged in. A `remedy` answered `act` is the healer's to take at
its next check: it stays, `answering`, while the person's act has no row in `Acts` or that
row is open, and leaves once the row has ended; its outcome is that row, a fault in the fault
ledger when it failed, interrupted or was not verified. A state the healer no longer reads
before it takes the act (the viewer came back, the main resumed by itself) passes, by the
`open` row's rule (`Watch.pass/4`, F-203), and its prompt leaves then with no row in `Acts`,
its outcome "passed before its act". Any other `remedy` answer leaves at once, its act the
`Watch`'s own.

Built so far (F-179, B6's first part, `caf_prompts`): `Prompts` keeps no table. A prompt is
its owner's row read by one function: `Intake`'s hold of a `PermissionRequest` (kind
`permission`, a subagent's named) or of a `Stop` at the cap (`stop_cap`), `Sessions`' agent
row on a startup dialog (`dialog`), and `Mailbox`'s ask (`ask`); each names its agent, the
agent's parent and project, its text and options, when it opened and its deadline (`Intake`
keeps a hold's on its row). `CodingAgentFramework.prompts/2` reads them (filters `agent`,
`subtree`, `kind`), every read that opens, moves or closes one cues `prompts`, and
`CodingAgentFramework.answer/4` (instance, id, choice, who) checks the prompt read now and hands
the choice to its owner, whose own guard lets one answer in (a hold moves only from `held`, an
ask's answer and withdrawal share a key, a dialog's press is marked first); a late or second
answer is refused `{:refused, :settled}`, and `{:withdraw, reason}` withdraws an ask. When a
delegate's prompt opens, its parent gets one notice through `Mailbox` (kind `prompt`, from the
delegate, keyed by the prompt). The operator's `answer_startup` and `withdraw` go through it.
F-182 added the `remedy` kind: the `Watch`'s symptom row the healer asked, open while it is
`asked`, answered by `Watch.answer/5`; it is not told to the agent's parent, since it is the
`Watch`'s wait, not the agent's. F-590 writes its text in plain sentences (`Watch.Words`, a
pure module): what the symptom is and why the healer left it, a time as a UTC clock time, and
a reason it does not know as a generic sentence, never the raw term. The raw kind, target,
reason and remedy stay on the prompt as `symptom`, for tools to match on. F-181 added the `login` kind: `Logins`' row of an account a
check found not logged in, id `login:<account>:<the refused check's time>`, as a menu's id names the
read that found it, so an account refused again after a login is a new prompt with its own id
(F-205), no agent, answered `check` (`Logins.recheck/3`). A login is a host's (F-891): what another
host's node told of its own is a row of `host_logins`, one per host and account, which only the link's
transaction writes and which never names the instance's own host. Its prompt is
`login:<host>:<account>:<refused_at>`, and a `check` of it is refused `{:on_host, host}`: it closes once
that host tells the account logged in. The workstation's own login keeps the id without a host.

What an agent on another host asks of a person is a row of `host_prompts` (F-891, `HostPrompt.tla`,
`Prompts.Hosts`), which only that host's link writes. Its prompt has the name of the host as `host`, nil for
one of here, and as `unheard` since when the host is not heard. The ids:

- `permission:host:<row>` is a permission request. The answer is stored as an order, whether the host is
  heard or not, and the prompt is `answering` until the node says what became of it. It is `stale` when the
  request was over first, and `unknown` when nobody knows whether the agent read the answer. Both stay
  until a person hides them.
- `denied:host:<row>` says that nobody knows whether a call ran that a person allowed once. It takes no
  answer.

On the node, `Prompts.Node` tells each `can_use_tool` request of a headless agent, once, and its end. It names the
request by the session and Claude Code's own id. What a node names a request by is never used again, also not after
its store was lost, since the instance opens no request twice. It takes
an answer in the transaction that looks whether the request still waits and whether the agent has an end
`now` that is not carried out. With no such request, or with such an end, it refuses the answer. An end `now`
that comes later refuses nothing. What the process's own log says is the outcome: it read the answer (`done`),
something else ended the request (`refused`), or it ended and said nothing (`unknown`). `Stream` answers with the
whole input that it holds. A node that starts again gives an answer that it took and had not given.

The row's number is never used again. The input is cut at the node, for the eye alone, and an answer
never sends it back. A request whose input can't be read may only be denied. Only a person allows on
another host: an agent's `answer` with an allow is refused `operator_only` before anything is stored.
A row is kept for 30 days after it is over.

F-563 opens a `login` prompt from a session's screen too:
a look that reads either logged-out line marks the account `lost` (`Logins.lost/4`) once per
start, the row records it, and nothing is typed into that session while the line shows. F-857
reads the line past helpers' notices drawn under it (the `Agent` call's "Backgrounded agent"
block and the line that waits for them), but never past a later prompt's echo or reply. F-570
reads a headless delegate's result too: since F-857, a result whose turn's last assistant line
carries `error: "authentication_failed"` (`Stream.Fold.logged_out/1`), whatever its text, a line
no table holds read as expired, marks the account, ends the turn `failed` with reason
`{:logged_out, reason}` and a notice to its parent, and `Sessions.Turn` reads it `:logged_out`, not
ended, so nothing is written into it. F-857 adds a second source for any session:
`LoginEvents` reads each `StopFailure` that names `authentication_failed` from `Intake`'s rows
and marks the row's account (`Logins.failed/4`), by the row's own time, so one written at or
before the last login marks nothing. A person may type `/login` into the pane: its screen
then reads `login: :success` while the echo and its success line are the last block (as
recorded on 2.1.322 and 2.1.354), and the look asks `Logins.pane_login/4` once for that line, which checks
the login when this session failed under the mark. Claude Code then sends the failed turn
again, and a logged-out line it draws is read from the last result under the echo. F-582
brings both back without typing `/login` or a key.
`Mailbox` holds a row to a session whose look recorded the line while `Logins.marked/3` reads its
account marked; a `done` panel login or a recheck that reads it logged in clears the mark and is
cued on `logins:<host>`, and at that cue the row goes in: the `Inlet` types into the logged-out
screen only when its `logged_out:` reads the record and the mark cleared, and the turn's own
request takes up the new login (F-571's new-1). A mark that does not answer (`{:unknown, _}`)
holds the row too, and `Mailbox` reads it again in a pass 5 s later, since the login's one cue may
be spent (F-881, `UnreadMark` and `PassAgain`). A refused mark holds the row and arms no pass. Each
pass reads an account's mark once, in its task, never in `Mailbox`'s own process; `held` says the
login could not be read. The look then reads the turn's screen and clears
the record. A headless delegate failed on a lost login comes back only by its parent's resume,
once, on its own account: refused `{:login, :lost}` while the account is marked, else its row
runs again and goes on with a word, as a limit's healer's does (`Login.tla`'s Resume).
The tree shows a headless turn read `:logged_out` as `logged_out`, and each agent's
`lost_login` (`"expired"` or `"logged_out"`) stays once its row ended, so a reader still sees
why it ended (F-589).
F-186 added the `limit` and `usage_credits` kinds from the agent row's usage limit, opened by
its healer (`Limits`, not `Sessions` as the table says: `Sessions` is the row's writer), ids
`limit:<agent>:<until>` and `usage_credits:<agent>:<until>`, answered through
`Sessions.answer_limit/6`. F-196 added a start's `limit` prompt: the row of a start or resume
that every usable account refused at a usage limit, `Delegates`' `waiting` row (id
`limit:start:delegate:<row>`, its parent the start's) or `Mains`' (`limit:start:main:<row>`),
open until answered for this reset, its deadline the row's, answered `wait` or `leave` through
the owner's `answer_wait/4`. F-503b made a waiting start its parent's to `end` too
(`Delegates.waiting/2` names the parent while the row has no agent row in the tree), its row
`refused` with reason `stopped`; and a cue of `usage` picks its account again before its
deadline, so a reset two days away never holds it once an account has room. A `remedy` answered `act` kept `answering` until its act's row
ends, read from `Acts`' file (`acts_db:`). F-190 added a headless delegate's permission request: `Prompts` reads each `Stream`
fold's held `can_use_tool` request as kind `permission`, id
`permission:stream:<session>:<request id>`, no deadline (Claude Code waits on the stream),
answered once through `Stream.answer/5` (the fold marks it answering before its line goes, so
a second answer, the parent's through `answer` among them, is refused `settled`), and told to
the parent once as any delegate's prompt. `Prompt.tla`'s header says why no property changes. F-194 made each answer through `answer/4`
a row in `Acts` ("Metrics and healing"). F-198 added any numbered menu on a running interactive session's screen (`Menu.tla`): a menu
`Screen` reads by its shape (kind `menu`) is the agent row's `menu`, which `Sessions` writes
from a read of the pane every `look:` ms; the inbox shows it as kind `dialog`, id
`dialog:<agent>:<at>:menu` (`at` the read that found it), its options' labels and `esc`, no
default and no deadline, open until a press of it is sent, and gone once a read finds no menu,
whoever answered it. A menu or startup dialog whose agent row ended or stopped is no prompt,
though the row keeps the last one read: it reads closed by `{:framework, :ended}` (F-503b,
`Stall.tla`'s `PromptOwnerLive`). `answer/4` hands a label to `Sessions.answer_menu/5`: an act in `Acts`,
the mark `pressing`, then the `Inlet`'s checked press, the marker moved and read back on the
label before Enter (`esc` is Escape); sent, or unknown once its Enter or Escape may have gone,
never pressed again. F-681 lets an unknown whose press went no further than the keys that move
the marker (the marker never read back on the label, so no Enter went: the row's menu keeps
`keys: "marker"`) be answered again, but only while the pane, read at that answer, shows that
very menu (title, detail and options) with the marker on its first option; the answer's act
names the unknown act it follows, so each try is claimed once. F-203 (F-198's new-4) added
such a menu that a start meets before its session file as a startup dialog, kind `start_menu`
(`Sessions.Dialog`), its options with no
`esc`, no default (the app's `dialog:` callback is never asked, and `dialogs:` refuses the
kind) and no deadline, pressed by `answer_dialog/5` as the `Inlet`'s read back of a menu.
F-206 (F-203's new-2) keys a start's menu by its read, as a running one is: its `at` is the
read that found it, kept while the pane shows that menu (its title and options) and its answer
is not sent, so a start that shows several menus one after another asks a person each, its
prompt `dialog:<agent>:<at>:start_menu`, its answer naming that read (`answer_dialog/5`'s
`at:`) and its act's state the read too; each is pressed at most once. F-254 reads closed
prompts and keeps a hidden mark, still with no row of its own. `answered/3` pages the prompts
that closed, newest open first and at most 200 a page, from the ledger alone: each prompt's
`opened` fact (now with its text, options, parent and project, and written by the read before
an answer too) and its `answer` row (choice, who, when; an ask's withdrawal and its reason).
One that left with no answer through the inbox reads `closed`, with no one named. `hide/3` and
`unhide/3` write a fact in `Acts` (act `hide` or `unhide`, target the prompt's id); `read/3`
shows the latest as `hidden: nil | %{by, at}` and filters on `hidden:`. Nothing that answers
reads the mark, so it cannot change what an answer presses, and a closed prompt's marks are
ignored, since they are read only for prompts open now. F-270 (F-254's new-1) names who closed
each prompt, never nil: the read that finds a prompt gone writes a `closed` fact in `Acts`
(actor `prompts:<host>`, keyed by the prompt, so once), its `by` read from the owner's row in
that read: an answer row's actor, a hold's recorded actor, a startup dialog's press's actor, a
`Watch` row's `answered_by`, or `{:framework, why}` for the framework's own close (`expired`
at a deadline with no default, `default` where the kind declares one, `ended` when its agent
ended, `withdrawn` when Claude Code or its screen no longer waits on it with no answer of
ours, `passed` when its owner's row moved on, `logged_in`, `unknown`). `Prompts`' module doc
lists every place a prompt closes and its `by`. A close no read saw is named by the first
`answered/3` page that holds it, from the owner's row as it is then, with no time. That page
takes `agent:` too (the prompt's `agent`, the agent whose wait it was), a term of the
ledger's query on the `opened` fact's target, and a bad key is refused `{:bad, key}`. A page
reads its prompts' `closed` facts by their key, and their `answer` and `grant_end` rows by the
prompt's id, each through an index of that act's rows alone, so it costs what the page holds and
not what its agents ever did (F-785). F-295
(`Inbox.tla`): an owner may take an answer and cue before `answer/5` settles the answer's row
(the `Mailbox` since F-289), so a prompt the last read listed that has left its owner while its
answer's row is open is listed `answering`, and a close whose answer row is open writes no
`closed` fact: the read after the settle writes it, naming the answer's actor. Once the row
settles, `answer/5` has the inbox read again and cues `prompts` with the prompt's id from the
caller, so a restart of the inbox does not lose it. F-297: a caller that ends between the hand
and the settle leaves its row claimed until the next start interrupts it; a prompt gone from
its owner whose last answer row is interrupted is closed `unknown` by that row's actor, in
`answered/3` and in its `closed` fact, never a guessed closer. The inbox's first read after a
start knows again, by one query on `Acts`, each prompt of its host whose answer row is open, or
taken or interrupted with no `closed` fact: an open one is listed `answering` again, and the
others' facts are written then, `late`. So every prompt closed by an answer gets its fact.
F-345: a permission prompt's text stays `<tool> <input>`, its input cut at 300 characters, for
a person; the prompt also carries `tool_name`, the held request's own, and `tool_input`, the
input as JSON cut at the config's `parts.prompts.tool_input_bound` bytes (16 KiB by default, on
a character's boundary), with `tool_input_cut` saying whether it was cut, so an app never
parses the text. Its `opened` fact keeps the three, so `answered/3` reads them; every other
kind, and a fact written before F-345, has them `nil`. An ask's
option needs its description, as `ask` says; the app checks an ask first with
`CodingAgentFramework.check_ask/1`, the same function `Mailbox` refuses one by. Not yet: the parent's answer through `Prompts` (still the `answer` fix under `Grants`' claim), the
`expired` prompts kept shown, and the kinds that need a reading first.

**A screen unreadable** (F-503c, `Inlet.tla`'s Open, Look, Way and End). A typed write's
spell sends one redraw key (F-548); a screen still unrecognized after it opens one
`unreadable` prompt for that agent, the `unreadable` field of its running agent row
(`Sessions.unreadable/3`), id `unreadable:<agent>:<at>`. A field already open is kept, so an
`Inlet` restart's new spell opens no second one. The inbox lists it only for a live row, so an
ended agent has none (`NoPromptForEnded`). A delegate's parent is told once, as for any
delegate's prompt, and the text names the prompt and its ways out. A main session has no
parent: its prompt reaches the app through `CodingAgentFramework.prompts/2`, where its
`limit` prompt does. It closes when `Sessions`' look reads the screen recognized, when the
agent ends, or when a way out is picked:

- `redraw`, the parent's (`answer` with the prompt's id as `request`) or a person's: the
  `Inlet` reads the screen and sends the redraw key only over an unrecognized read
  (`NoKeyOverText`), then reads again. `{:ok, :readable}` (no key went) or `{:ok, :mended}`
  closes the prompt; `{:unknown, {:screen, :unrecognized}}` means the key began a new spell, and
  that spell's prompt opens in the old one's place.
- `interrupt`, the parent's or a person's: Escape the same way. Still unrecognized, it ends the
  spell and closes the prompt, so the next typed write sends its own key.
- `end`: a delegate's is its parent's `end`. A person's through the inbox is the same act
  (F-561): the state read, checked and claimed in `Acts` (act `end`, actor the person), then
  `Delegates.fix/5` as the parent, settled as MCP settles a fix. While another end or fix holds
  that state's claim, it answers `{:refused, {:claimed, by}}` and the prompt stays open. A main
  session's stays the operator's, through `Mains`.

Each answers `{:ok, …}`, `{:refused, why}` with no key sent (`:settled`, `:no_redraw_key`, the
`Inlet`'s or the end's refusal), or `{:unknown, why}` once a key may have gone.

**A refused call** (F-381) waits on no one, so it is no prompt: it is a row of its own,
`Refusals`' (`caf_refusals`), which the operator reads beside the inbox so that a later unit
(F-382) can allow exactly that action from there. A refusal is a tool call Claude Code's
permission check refused: a `deny` rule, a mode that refuses (don't ask) or the auto mode's
classifier. On 2.1.322 no hook carries the first two (`PermissionDenied` fires only for the
classifier's, and no `PostToolUse*` fires for a call that never ran), and every one is a line of
the transcript: the call's error result with its `toolDenialKind`. So `Transcripts`' fold keeps
each (`refusals`, with the call's input from its `tool_use`), and `Refusals` writes one row per
refusal, once, on the `transcripts` cue: `refusal_id` (`refusal:<account>:<session>:<call>`),
the agent, a subagent's id, the account and session, `tool_name`, `tool_input` and
`tool_input_cut` (cut as a permission prompt's, `parts.refusals.tool_input_bound`), `reason`
(what the agent read), `kind` (Claude Code's `toolDenialKind`) and `at`. A hook's deny reads
`permission-rule` in the transcript too, so the framework's own (the app's `PreToolUse` deny, a
permission answered deny) is told by `Intake`'s row of that call, whose decision is written
before its response goes (`Hold.tla`), and is kept `own`, never read. `refusals/2` reads them
newest first, at most 200, by `agent:`; each one added is cued on `refusals:<host>`. A person's
"No" at a dialog is not a refusal. It is a reader of rows other parts write, with no wait or
answer of its own, so no spec changes.

**An allowed call** (F-382, `Allow.tla`; the rule and its read-back built in F-384, the
operations in F-385). The operator allows a
refusal from the panel (`allow_action(agent, refusal_id)`), and no agent can, so an allow never
launders a permission. The rule is the narrowest Claude Code accepts for that call, from the
row's `tool_name` and `tool_input` (`Refusals.Rule.text/1`, pure): `Bash(<exact command>)`,
`Edit(//<absolute path>)` for an `Edit` or a `Write` (2.1.322 checks a file write against `Edit`
rules only, so a `Write(…)` rule matches nothing: F-588), `Read(//…)`, an MCP tool's exact name,
`Artifact(url:<url>)` for a call that names a URL. Any other tool is refused `{:no_narrow_rule,
:tool}`, and the reason names each other call no rule names: a command empty (`:empty_command`) or with any `*` (`:star`; an escaped `\*` until a real test shows how it matches), a relative path (`:relative_path`) or one with a glob character (`:glob_path`),
an `Artifact` call with no URL (`:no_url`), and an input that was cut (`:input_cut`) or is no JSON object (`:not_object`). It goes
into the agent's working directory's `.claude/settings.local.json`, the narrowest source a
running session watches: Claude Code 2.1.322 never watches a `--settings` file, so the
framework's own settings reach a session only at its start or resume. Claude Code sees the
change once the file is still for 1 s, posts `ConfigChange` (`source` `local_settings`, the
path) from each session that watches it, and then applies it. That post, from the agent's
session, after the write, is the read-back; only then is the agent told to retry, once, through
the `Mailbox`, naming the call. With no read-back by the act's deadline the act answers `{:unknown,
:no_read_back}` and no notice goes. `remove_allowed(rule_id)` takes a rule out the same way, and
`allowed_actions/2` lists each rule with its agent, session, text, refusal, actor, time and
removal. A rule found before the auto mode classifier runs lets the call through without it, so
a classifier's refusal is allowed the same way, but for a tool that declares `classifierOnly()`
or a rule auto mode sets aside as dangerous (F-382's "Auto mode's classifier and allow rules").

Built in F-385: `Refusals` is the rules' one writer, with a row per rule (`allowed`: its agent,
session, directory, file, text, refusal, actor, time, the act that wrote it and the one that
removed it), and the three are operator-only tools of `MCP` (`Operator.allow_action/3`,
`remove_allowed/2`, `allowed_actions/2`; the app's read is `allowed_actions/2`). An allow
refuses, writing nothing, `:not_found`, `:ended` (the agent's row ended or runs another
session), `:denied_by_rule` (deny is checked first), `:classifier_only`, `:input_cut` (kept
apart from `:no_narrow_rule` so the operator sees why), `{:no_narrow_rule, reason}`, `:no_worktree`,
`:shared_directory` (another live agent works in the same directory: F-382's new-2, so main
sessions of one checkout cannot share a rule), `{:not_git, cwd, why}` (`git rev-parse` failed in
the agent's folder `cwd`; `why` is git's own message, F-598), `:tracked` (git tracks the file),
`:bad_settings`, and `{:allowed, rule_id}` when a rule not removed already puts the same text in
the same file and is not yet read back (F-389, F-385's new-5: one command refused twice is two
refusals and one text, and a second write would change nothing, so no `ConfigChange` could read
it back; the first rule applies, and once it is removed the text may be allowed again). Once
that rule was read back, the press is decided by when the call was refused (F-588, `Allow.tla`'s
`PressAgain`): before the read-back's post, the rule in force lets its retry run, so the press
claims its act, writes nothing, tells the agent to retry and answers `{:ok, %{rule_id, rule,
already: true}}`; after it, the session applied the rule and auto mode's classifier refused
the call all the same, so no rule lets it through, and the press answers `{:refused,
:classifier_holds}` with nothing written or claimed. And `{:removing, rule_id}` while
that rule's removal still waits on its read-back (F-392, F-389's new-2: Claude Code may fold the
removal's write and the allow's into one change, so one post would read back both; once the
removal settles, read back or unknown, the text is written as any allow). Otherwise it claims its act in `Acts` (state `allow:<refusal_id>`, so a
refusal is allowed once), writes its row, adds `/<prefix>.claude/settings.local.json` to the
checkout's `info/exclude` (F-382's new-4), and merges the rule into the file by a temporary
file and a rename, every other key and rule kept. The read-back is looked for on each `intake`
cue and once at the deadline, without blocking the writer; the notice is `Mailbox.notify/4`
under the key `allow:<rule_id>`, so a restart stores it once. A removal waits the same way while
the session runs, answers at once when it no longer does, and is refused `:removed` or
`:waiting` (its allow still waits); a text another live row of the file names stays in it. When
an agent's row settles ended its rules are removed, each as an act of `framework` (F-382's
new-3).

**The verdict before the press** (F-514). An allow that can never work is not offered as one.
`Refusals.Rule.verdict/1` is what an allow answers from the call alone, in the allow's order:
`{:refused, :classifier_only}`, then `{:refused, :input_cut}`, then `Rule.text/1`'s rule or
`{:refused, {:no_narrow_rule, reason}}`. Each refusal row `Refusals.read/3` answers carries it
as `rule`, after a deny rule's `{:refused, :denied_by_rule}`, and so does each `denied` prompt,
whose `"allow"` writes the same rule (`nil` for every other kind). It is computed at each read,
never stored. An app grays the button and names the reason; an allow it still presses may be
refused for the agent's state (`:ended`, `:shared_directory`, `{:not_git, cwd, why}`, `:tracked`,
…).

**A blocked call** (F-490, `BlockedCall.tla`; the research is `docs/research/F-490.md`). The
operator decides, from the panel, a tool call Claude Code blocked: a permission prompt
(a held `PermissionRequest` or `can_use_tool` request), or the auto mode classifier's
denial, which `Intake` holds as a `PermissionDenied` for the permission hold's 570 s. The
operator approves it once (from F-490e; before it, an approval keeps its rule), approves
it with the exact rule, or denies it with a reason. Each decision claims, in `Acts`,
`allow:refusal:<account>:<session>:<tool_use_id>`, the state a later `allow_action`
of the call's refusal row claims too, so a blocked call is decided once. A `PreToolUse`
allow cannot pass the classifier on 2.1.322, so a denial's approval is the exact rule,
written into the local file as `allow_action` writes it, read back, then `retry`. A denial
whose rule is in force and read back is decided with nothing written (F-588, `BlockedCall.tla`'s
`PressAgain`): denied before the read-back, its hold answers `retry`; denied after it, the
classifier holds the call under its rule, and the approval answers `{:refused,
:classifier_holds}`, which leaves the deny. An
approve-once rule lets its call run once: the framework's `PreToolUse` hook claims the
rule's one-use token for the first matching call and denies each later identical call,
"approved once; it already ran", until the rule leaves the file once the framework reads
the call's run or the turn's end. Rules go only into the agent's working directory's
`.claude/settings.local.json`, never a per-kind file. Two choices wait on the operator,
and the model checks both ways of each: what a permission hold answers at its deadline
(`TimeoutAction`: a deny, or nothing so the dialog stays), and whether a parent may still
answer its delegate's permission prompt (`ParentMayAnswer`).

F-490d built the held denial. `Intake` holds every `PermissionDenied` (its post does
not say whether the classifier gave a verdict, and Claude Code ignores `retry` without
one); the hook waits 600 s. The hold is the inbox's `denied` prompt, whose text adds
the classifier's reason. The operator answers it through `Prompts.answer/5`. Its text says
that `"allow"` keeps the rule until it is removed.

F-567: the agent's parent may deny the held denial, and only the operator may allow it
(`BlockedCall.tla`'s `ParentMay`, `ParentNeverAllowsDenied`). A deny never widens what the
agent may do, so no agent's allow launders a permission. The parent's notice of the prompt
("The parent told once") ends "deny (an allow is the operator's)" in place of the operator's
choices, and names the prompt's id, `denied:<n>`. The parent's `answer` with that id as
`request` goes from `MCP` to `Refusals.decide_held/6`, as the operator's does, and claims the
same key. A deny answers the hold no retry at once, and the agent reads "Your parent denied
your <tool> call". The answer is refused, in the model's order, `{:operator_only, id}` for an
allow, `{:settled, id}` once the hold ended or its deadline passed, and `{:claimed, by}` while
another decision holds the call.
`Refusals.decide_held/6` decides it: `"allow"` writes the exact rule with every refusal
`allow_action` has, and its `ConfigChange` read-back answers the hold `retry` in place of
the notice; a deny answers no retry and tells the agent the reason through `Mailbox` (key
`deny:<refusal_id>`). A deny whose hold ended before its answer frees its claim (`Acts`'
`free: true`), so the refusal row may still be allowed. Its deadline answers an empty body:
the denial stands and nothing is claimed, so its refusal row may still be allowed. Until
F-490e, `"allow"` writes a rule that stays, listed and removable, as `allow_action`'s does;
the one-use token and the once rule's removal are F-490e's.

F-660: allow once lets a held denial's call run once with no rule written (`BlockedCall.tla`'s
`AllowOnce`, `GrantAsk`, `GrantSpend`, `GrantExpire`; invariants `OnceWritesNoRule`,
`OnceSettlesOne`, `OnceInBound`). It serves the call no narrow rule names, such as a command
with a `*`. F-659 measured the path on 2.1.322: in an interactive auto mode session a
`PreToolUse` `ask` raises the permission prompt in place of the classifier, and that prompt's
`PermissionRequest` `allow` runs the call and writes no rule. `Refusals.decide_held/6` with
`:allow_once` claims `allow:<refusal_id>` as an allow does, and `Intake.answer/4` with
`{:retry_once, wait}` answers the hold `retry` and keeps a grant in `Intake`'s memory, by the
hold's id, for the call's account, session, agent, tool and whole input. The grant is spent
once, by the first matching call (the held `PreToolUse` above), and ends unspent at its
deadline (F-691, below) or when `Intake` restarts; a second identical call meets the classifier
again. The answer is `{:ok, :allowed_once}`, or refused, in this order:
`:classifier_only` or `:input_cut` (`Rule.once/1`, from the call alone), `:headless` (a
delegate's headless session reads a hook's `ask` as a deny), the claim's refusals, and
`:pre_tool_use_not_held` (an `Intake` started with no `pre_tool_use:` callback, which then frees
the claim). A `denied` prompt offers `~w(allow allow_once deny)` and carries `once` beside
`rule`: `:ok`, `{:refused, :classifier_only | :input_cut | :pre_tool_use_not_held}`, or
`{:unknown, reason}` when `Intake` did not answer; every other kind carries `nil`. Its
`"allow_once"` answers as `decide_held/6` does. The parent's notice still offers only deny.

F-691: allow once tells the agent to repeat the call (`AllowOnce.tla`). The denial's hold is
Claude Code's `PermissionDenied` hook, which it waits on inside the tool call, so the call is
still pending while the operator decides. But that hook's only answer is `retry`, one line
saying the agent may retry; the denial stands. Agents are told not to retry a denial, so the
grants of F-660 expired unspent. So `Refusals` also sends the agent a message through
`Mailbox`, key `once:<refusal_id>`, that begins "allowed once: repeat the exact call now" and
names the call. The agent may be mid-turn and read it late, so the grant's window starts at
delivery: until then its deadline is a backstop, `grant_wait:` (the `Refusals` option, 600 s)
plus one window. On the `mailbox` cue that shows the message `delivered`, `Refusals` arms it
(`Intake.grant/4`'s `:arm`): the deadline becomes now plus `grant_deadline:` (the `Intake`
option, 120 s). `Refusals` ends the grant (`:end`) once it was spent (an `intake` cue), at its
deadline, once the message is given up, or at `grant_wait:` with the message still on its way.
The end is a fact in `Acts`, act `grant_end`, keyed `grant:<refusal_id>`, whose `end` is
`ran`, `expired_unused`, or `unknown` when `Intake` lost the grant. A closed `denied` prompt
answered `allow_once` carries it as `grant`, or `open` before the end.

F-500: an `"allow"` with no read-back by its bound (30 s, the `Prompts` option `read_back:`)
answers the hold no retry at once (`BlockedCall.tla`'s `GiveUp`, checked by
`DecidedSettles`). The denial stands, the rule stays written and listed, and the answer is
`{:unknown, :no_read_back}`, which the closed prompt shows as `unknown` with that reason. A
session started before its hooks named `ConfigChange` never reads a rule back; before F-500 its
call stayed held, its prompt open and its decision refused, until the 570 s deadline. So every
answer to a `denied` prompt settles: allowed, denied, refused with its reason, or unknown with
its reason.

**A denial only a deny can answer** (F-665, `DenyOnly.tla`). A held denial is deny-only when
every choice but a deny is refused by that choice's own check, from the call and from facts
fixed before the hold (`Refusals.deny_only/3`). The other choices are `"allow"` and
`"allow_once"` (F-660). The allow's check refuses `Rule.verdict/1`'s `:classifier_only`,
`:input_cut` and `{:no_narrow_rule, reason}`, and `:classifier_holds` (the call's exact rule was
read back before the call was denied, and not removed by then). Allow once's check refuses
`Rule.once/1`'s `:classifier_only` and `:input_cut`, and a delegate's headless session. So a
call that only lacks a narrow rule, or that the classifier held under its rule, is deny-only in
a delegate's session and a prompt in an interactive one. The allow's checks of the agent's state
(`:shared_directory`, `:tracked`, a rule still waiting on its read-back) can change while the
hold waits, so they leave the prompt open. Allow once's `:pre_tool_use_not_held` is a fact of
`Intake`, not of the call, so it is not read here either.

Such a hold is never a prompt. `Prompts` leaves it out of every read by the same verdict (its
`refusals_db:` option), so no card opens and no parent is asked. `Refusals` denies it as soon
as an `intake` cue names its account, and at its start, through `decide_held/6`'s deny path:
it claims the call's key in `Acts` with the actor `refusals` and the reason `{:deny_only,
why}` in the act's detail, answers the hold no retry (the hold's row names `refusals`), and
tells the agent "The framework denied your <tool> call: only a deny can answer it: …". Then,
for a delegate, its parent gets one message (key `deny_only:<refusal_id>`) that names the
agent, the tool, the command (at most 300 characters) and why, so the parent can start the
delegate afresh or change its brief. A main session has no parent: the agent's own notice is
all, and the operator is not told. A hold that ended before the answer frees the claim and
tells nobody, as an operator's deny does.

`Prompt.tla` (B1) is its contract: it instances `Hold` (one response, its deadline, its holder's
death) and `Claim` (once per state), and checks `OneAnswer`, `OnlyRightful`, `NotAfterDeadline`,
`DefaultOnlyDeclared`, `KeptAcrossRestart` and `Escalated` (a budget run out is a prompt), with
liveness that every prompt is answered, expired or withdrawn; `Dialog.tla`'s answer and
`Team.tla`'s `Ask` and `AnswerClaimed` become its instances.

### The app's surface

One config and one supervisor in; a few calls and one stream of cues out.

- **In.** `CodingAgentFramework.child_spec(config)`: one config, checked whole at start with each
  refusal naming its key (the home, hosts, accounts, projects, ports, capacities, the
  dialogs' answers, the callbacks for `PreToolUse` and `Stop`, the idle bound, the restart
  budget, the remedies' allow-list and the extensions; the table below). One supervisor starts every box in its order; the
  app wires nothing else. The config's `instance` names the tree: it is unique per app (a
  second start of a running name is refused `{:instance_running, name}`) and 1 to 100 bytes
  with no control character, as `Config.new/1` checks it (F-174's new-3). A start while a tree
  of that name still exits (its parent's restart of a tree just killed) waits for its named
  `Registry` to end, up to `restart_wait`, so the restart is not refused (F-195).
  A home belongs to one tree at a time (F-215, `HomeLock.tla`): two trees on one home would
  share its `caf.db`, its tmux and dtach sockets, its leases and its tool home. A tree takes the
  home before it opens anything in it and holds it for its whole life; a start on a home
  another tree holds, in this VM or another, is refused `{:home_held, holder}` at once and
  touches nothing. The take is one try that gets the lock or is refused, and the lock is one
  the operating system gives back when its holder dies, so a death leaves nothing a person
  must clear, and the next start takes the home. A tree that ends in a VM that lives on has
  given the lock back by the time its end is announced (F-423).
- **Calls.** `operate(caf, actor, verb, args)`: the seven verbs as the operator, and the
  operator's own: a main session's `end`, `move` and `resume`, a remedy's `approve` and
  `revoke`, a symptom's `clear`. `answer(caf, prompt, choice)` answers any prompt, in place of
  `answer_startup`, an ask's answer and a request's answer. `hide(caf, prompt, who)` and
  `unhide(caf, prompt, who)` set an open prompt aside for a person's console and bring it back
  (F-254). `prompts(caf, filter)`, `answered(caf, page)` (the prompts that closed, F-254),
  `view(caf, scope)`, `metrics(caf, query)`, `digest(caf, window)`, `query(caf, filter)` and
  `holds(caf, opts)` (the leases, their jobs, the copies and the pressure, F-266) read.
- **Cues.** `subscribe(caf, topics)`: one stream of `{topic, ids}` for every write, from the
  `Ledger`. The app re-reads by id, as every view does; `prompts` is the inbox's topic. Every
  topic a part writes is subscribable (each part's `writes/0`). A subscription lives and dies
  with the tree: `subscribe/2` answers `{:ok, %{ref: ref, tree: pid}}`, the tree's supervisor,
  which the app monitors, and on its exit it subscribes again once the tree is back and
  re-reads; nothing claims to keep a subscription across a restart of the whole tree (F-176).

Built so far (F-169, B3's start): `CodingAgentFramework.child_spec/1` and `start_link/1` in
`caf_surface`, from one `CodingAgentFramework.Config` checked whole by `Config.new/1` (a key
it does not know, the tool callbacks, the extensions by `MCP.extensions/3`, and a home too long
for its tmux socket are each refused by name); the supervisor is the tree `caf_example` used
to wire, `Ends` included, since an app that left it out would keep an ended owner's services
(F-169's new-1). `caf_example` keeps its config file, its console and `Run`. F-174 built the
cues: `subscribe/2`, `unsubscribe/2` and `topics/1`, the instance found by its name in its own
`Registry` (the tree's `:names` child, after the reaper), the subscriptions held by `Cues` in a
table the tree's supervisor owns, and a topic no part declares refused. F-176 made every
written topic subscribable (`writes/0`, the cue table in `subscribe/2`'s doc), named the tree
in `subscribe/2`'s answer, listed the operator's own tools to the operator alone, and removed
`run`. F-179 built `prompts/2` and `answer/4`, whose fourth argument names who answers
("Prompts"), and the `prompts` topic. F-182 added `symptoms/2` (the `Watch`'s record), `remedies/2`
(the allow-list, and the operator's `approve` and `revoke`), the config's `remedies` and
`remedy_bound`, and the topic `watch`. F-195 added a tree with no agents (`agents: false`:
the reaper, the instance's `Registry`, `Cues`, `Acts`, the `Tracker`, the `Scheduler`,
`Copies` and `Jobs`, the `Scheduler` asking only `Jobs` about a lease), `agent_rows/1` (the
agent and delegate rows read once through a read-only connection to the store the config
names, as `processes/1` reads the holder's records), the tool hooks as `{module, opts}`
(`CodingAgentFramework.ToolHooks`, each callback given the live `part` lookup), and the
restart that waits for the old tree's `Registry`. F-197 made `post_tool_use/3`'s answer a
replacement of the call's output (`{:replace, response}`, "A held `PostToolUse`"). F-201, from
an app's first run on the tree: each tool hook's event carries the `cwd` Claude Code posted (nil
without one, never guessed), so a rewrite of a command that depends on where it runs can apply;
a config with `agents: false` needs only the keys that tree reads (the table below) and makes
no tool home; `agent_rows/1` also takes the instance's name, read from the config its running
tree keeps in its `Registry`, since a hook's `opts` are plain data and a struct there, the
config among them, is refused by name (`{:not_data, module, {:struct, struct}}`); and
`post_tool_use/3` may answer `{:context, text}`. F-265 added `agent_rows/2`, for an app that
keeps its records by Claude Code's session id or by a key in an agent's `meta`: `session_id: id`
or `meta: {key, value}` (a string or an integer, of JSON's same type), filtered in the store's
query (`Sessions.Table.by/3`; the session id by the index `agents_session`, a `meta` key with
no index), each row with its `turn`, the tree's state as `Tracker.agents/2` reads it, from the
`Tracker` the tree registers in the instance's `Registry`. A row resumed into a new session id
is found by its current id only. F-236 added `session_start/3`, answering
`{:context, text}` for a session's start, carried by a `command` hook since Claude Code runs no
`http` hook there ("A held `SessionStart`"). F-214 made the rule F-195's new-2 asked for
a check: a home is agentful or agentless for its whole life, since an agentless tree asks no
owner of a delegate's, main's or run's lease and would leave an agentful tree's unreclaimed.
`CodingAgentFramework.Home` keeps one row in the home's own database (`home`, in `caf.db`),
written by the first start on the home before any part starts and read by every later one: a
home with no mark and no agent, delegate or main rows takes the kind of the tree that starts
on it, one with such rows (it ran before the mark) is marked `agents`, and `start_link/1` of
the other kind than the mark answers `{:refused, {:home_kind, recorded}}` with nothing
started and no row of the tree's own written. `home_kind/1` reads the kind (`:agents`,
`:agentless` or `:new`) with no process started, since `agent_rows/1` answers no rows for an
agentless home and for a new one alike. The kind is judged by rows, not by the tables an
agentful tree made, because a lease follows its owner's row: a delegate's lease names its row
in `delegates`, written before the lease is asked for, and a main's names its start over the
main's agent row, so a home whose tables hold no row has no lease an agentless tree would leave
unasked (F-214's new-3). F-215 made a home one tree's at a time (`HomeLock.tla`):
`CodingAgentFramework.Home.Lock`, the tree's first child and so its last to stop, takes
SQLite's write lock on `<home>/home.lock`, an empty file of its own, by an immediate
transaction it never commits (`Store.hold/1`, one try with no busy wait), before `Home.mark/1`
or any other open under the home, and keeps it for the tree's life. The OS gives that lock
back when the VM dies, and the holder's connection is closed when it ends; the tree ends when
its holder does. F-423 gave the holder a keeper, a process that shares its one connection and
is the tree's very first child: each closes the connection when the other ends, and the tree
ends only after the keeper, so a tree that ends in a VM that lives on, whatever of it was
killed, has given its home back before its end is announced. A connection no process refers to
is closed only when it is collected, after its process's `:DOWN`, which is why one process
alone could not promise that. A refusal names the holder's record, `<home>/home.holder` (its
instance, its VM's OS pid, its node and when it took the home), which a normal stop removes. A
start of the same name waits for the old holder and keeper to end within `restart_wait`, as it
waits for the old `Registry`. `home_kind/1` takes no lock. F-260 added `conversation/3`: an agent's
conversation as entries (`prompt`, `assistant`, `tool_call`, `notice`, `interrupt`, `system`),
each read by the fold's own rules (`Transcripts.Fold.entries/2`), a delivered message's entry
with its row's uuid (F-858: every line caf handed in with a mark is a `prompt` entry, whatever
transport wrote it; `messages` has all its marks in order, the rows riding it and then the row
handed on, and `message` is the last of them), an opaque cursor for what came since, and the rows still queued for the
agent. The read runs in the host's `Transcripts` (`Transcripts.conversation/3`), through that
host's shell, at most `limit` entries and `max_bytes` per file, so no call reads a whole
transcript again; a cursor whose bytes changed, or of another file, starts that file again
from its end and says so (`reset`). F-267 made a read with no cursor read the file's last
`max_bytes` and answer the newest entries, with a `next` cursor that reads forward and an
`older` one that reads back one block a call (`before:`), its edge at a whole line's start;
and `queued` adds Claude Code's own queue (its `queue-operation` lines enqueued and not yet
taken, read by the one parser `Fold.queue_operation/1`), each entry with its `source`. F-744
made a `system` entry keep what a panel draws as one line: a `turn_duration` line's
`duration_ms`, and a `stop_hook_summary` line's `hook_count`, `hooks` (each hook's program
name and `duration_ms`), `hook_errors` (a count) and `prevented`. A hook's command and its
errors' text stay in the file, since a command can carry a secret. The
agent's row and the rows queued for it are one `Store.snapshot/2`: a read-only reader of the
WAL file reads the last commit while a writer holds the lock, and only a lock that shuts
readers out makes it wait, at most `busy_bound`, before `{:refused, {:sqlite, :busy}}`. F-453
made a first read with `subagents: true` read each subagent's file from its end, as the session's
own: its newest entries while `limit` has room, and for the rest only the size the one listing
gave, where a newer read goes on and an older one reads back from. This is the only behavior, not
an option: a read from a subagent's start answered its oldest entries, and an app that read on
until nothing was new read every subagent's whole file, call after call. The `older` cursor pages
back through the session's file and each subagent's together; a subagent file that appears after
the first read is read from its start, since all of it is newer. A read with `subagents: false`
lists no subagent file. The read runs in the caller's process, through the reader's host and
programs, which the reader sets once at its start in its table: it reads files and no row, so it
never waits behind the reader's reads of the folds, and `timeout:` bounds the whole call. A
`before:` read reads no message row, since it answers no queue. The
agent's row names its host; only the workstation has a `Transcripts`
today, so a session on another host answers `{:unknown, {:host, {:no_reader, host}}}`. F-266
added `holds/2`, an app's panel of what holds the machine: every unreleased lease and the last
`ended:` released ones (at most 200), each with its class, module, holder, capacity units, grant and
release times, and for a job's lease the job's command, copy, log path (both on its host),
state and exit code; the first 200 copies with their paths and turns; each resource's capacity,
held capacity units and waiting requests, `%{capacity, held, waiting}` (`Scheduler.waiting/2`,
F-300); and `Scheduler.pressure/2`. The leases, the jobs and the copies are read once
each, read-only, from their parts' files, leases first (the held and the ended ones in one
snapshot, so a lease that ends meanwhile is in the answer once, F-981), and the pressure from the running
`Scheduler`. A job's row keeps its command (`argv`) from its ask. A heavy command's lease
(`caf-run`) shows its agent, its tool call's id, its process and its release; its command and
log are kept nowhere (F-266's new-1). The other calls are B3's rest.
The config answers the room the home leaves for an agent's name (`Config.name_room/1`, F-172), and the tree hands it to `Delegates` and
`Mains`, which refuse a longer name `{:bad, :name, {:longer_than, n}}` before any row;
sockets stay in the home. A service's socket is named by the first 16 hex digits of the SHA-256
of its name (`Services.socket_key/1`, F-205), not by the name, so its path is 31 bytes after its
host's directory whatever the name (the workstation's is `<home>/ws`): a name has no room to
keep, and only a directory longer than 72 bytes refuses a service's start, `{:refused,
{:socket_path_too_long, path}}`. A home longer than 69 is that for the workstation, so
`Config.new/1` refuses it for a tree that runs services, `{:bad, :home, {:longer_than, 69}}`
(F-207), not at the first service's start. The name stays in the row and the log.

**The config** (`CodingAgentFramework.Config`, whose module doc gives each key's example).
Every setting the tree reads is a key here, checked once by `Config.new/1`; a value out of
shape is refused `{:bad, key}`, or `{:bad, key, reason}` where the reason says more. The tree
takes nothing else from the app (F-188): a part's process is never handed in, only options.

| key | what | default |
| --- | --- | --- |
| `home` | the framework home, absolute, at most 69 bytes (93 with `agents: false`, which runs no service, F-207) | required |
| `instance` | the tree's name in the app, unique, 1 to 100 bytes | required |
| `programs`, `workstation` | the workstation's programs, and its host name | required, `"ws"` |
| `hosts` | the other hosts, name to `%{host, dir}`, each found when work is placed there (`Hosts`, F-280) | none |
| `accounts` | the Claude accounts' names | required, unless `agents: false` |
| `projects`, `mains` | the projects, and the main sessions declared on them | none |
| `main_model`, `operator` | a main session's model; the operator's name | `"opus"`, `"operator"` |
| `refused_models` | words; a model with one as a part of its name is refused `{:model_refused, name}` wherever the framework gives Claude Code a model (F-915) | none |
| `permission_modes` | each role's `--permission-mode` (`main`, `interactive`, `headless`), pinned, not the account's own default; `manual` asks before a tool runs, so the request reaches the inbox (F-227) | `auto`, `auto`, `manual` |
| `ports` | `%{intake, mcp}` on 127.0.0.1: the listeners bind it, or take the app's own socket for it (`parts`' `fd`, F-413), read before each start to be 127.0.0.1 on that port or the start is refused. They serve HTTP/1 only and close a connection that opens with the HTTP/2 preface (F-626) | required, unless `agents: false` |
| `git` | the author agents commit as, and each project's override | no author |
| `claude`, `env`, `user` | what every launch shares; the OS user (required on macOS), the one the tree runs as and its home's owner, or every start is refused `not_caf_user` (F-467) | required, `env` with its `path` for every tree (F-203); with `agents: false` only `env` (F-201) |
| `operator_user` | the operator's own OS user, which the tree's tmux server admits to attach and type, its socket opened to the group (F-467) | none: no other user is admitted |
| `tool_timeout`, `margin` | Claude Code's MCP tool timeout, and what `run_delegate` keeps under it | 1 h, 1 min |
| `interval` | ms between the timed readers' reads | 2 s |
| `resources`, `lease`, `job_lease` | the `Scheduler`'s capacities and the capacity units each start asks for | seat 4, slot 2; another host's `{"slot", host}`, none by default (F-292) |
| `pressure` | how the workstation's pressure is read; another host's is taken as `ok` (F-292) | the host's own |
| `tool_hooks` | the app's `pre_tool_use`, `post_tool_use`, `stop` and `session_start` (F-236) callbacks, as `{module, opts}` (`ToolHooks`, F-195) | none |
| `usable` | which accounts the app lets a start or a resume use, as `{module, opts}`: `usable?(account, opts, part)` answers `true` or `{false, reason}`, and the tree hands it to `Mains`, `Delegates` and the `Mover` beside `Logins.usable/3`, an account usable only if both say so (`Usable`, F-207) | none: the framework's check alone |
| `merge_check` | whether a main session's `merge` may happen, as `{module, opts}`: `merge_check(args, opts, part)` answers `:ok` or `{:refused, reason}`, given the caller, project, repository, pull request and head read (F-481) | none: every merge refused `:no_merge_check` |
| `wait_kinds` | what an agent may wait for with `hold_wait` beside `run`, `job`, `pid`, `line` and `service`, as `%{name => {module, opts}}`; the module implements `Waits.Kind` (F-888) | none |
| `cuts` | which of the app's background commands only wait, so a move may end them, as `{module, opts}`; the module implements `Backgrounds.Cuts`, and its `results/2` writes what a cut script would have (F-888) | none: only a heavy command that the framework wrapped whole |
| `heavy` | the app's heavy commands, run under a lease | none |
| `extensions` | the app's bundles, each `{module, opts}`, made by the module's `bundle/2` | none |
| `dialogs` | a startup dialog's kind to the label pressed; any other waits on a person | none |
| `secret_file` | the file of the hooks' secret, never the secret itself | `<home>/intake.secret` |
| `previous_secret` | the file of the secret it replaced and the UTC time its overlap ends, `%{file, until}` (F-878) | none |
| `restarts` | the tree's `%{max_restarts, max_seconds}` | 3 in 5 s |
| `parts` | each part's own bounds and deadlines, by its key (`Config.parts/0`); the two listeners' `shutdown_timeout` (F-314) and `fd` (F-413); the stop's drain's `timeout` (`intake_drain`, F-335), which bounds the queue's drain's call too (F-340) and the remote runs' drain's wait (F-354); the `Registry`'s `follow`, its next read while a turn is in flight, at most 60 s (F-731) | each part's; `follow` 1 s |
| `remedies`, `remedy_bound` | the healer's allow-list and its caps' window | the healer's acts, 1 h |
| `viewer` | every viewer's `{columns, rows}`, handed to `Sessions` and `Recoveries` alike (F-190) | `{200, 50}` |
| `press_see` | ms each read of a dialog press or a typed write waits for the screen to show its keys: the tree's `Inlet`'s `see:`, set there alone: every bound that waits on a press is derived from the `Inlet`'s (F-242, F-245) | 10 s |
| `undeclared_cues` | `:route` or `:raise` a cue on a topic no part declares | `:route` |
| `role` | `:node` starts the app as another host's node, with `Config.node_parts/0` alone and a home of its own (F-891); a key only an instance reads is refused `{:bad, key}` there | `:instance` |
| `commit` | the app's build, which the two ends of a link compare; a node needs it, and an instance with a host that has a node (F-891) | none |
| `lent` | a node's accounts whose login there is a copy its instance sends (F-891); on an instance, or with a name not in `accounts`, `{:bad, :lent}` | none |
| `agents` | `false` starts only the parts a lease needs (`Config.agentless/0`), none that runs or reads an agent (F-195), and no tool home, so its config needs only `home`, `instance`, `programs` and `env`'s `path` (F-201), and refuses `usable`, `tool_hooks`, `extensions` and `dialogs`, which no part of it reads, `{:bad, key}` (F-209); a home keeps its kind for its life, the first start records it and `start_link/1` of the other kind is refused `{:home_kind, recorded}` (F-214) | `true` |
| `restart_wait` | ms a start waits for an instance of its name still exiting, before it is refused `{:instance_running, name}` (F-195) | 5 s |
| `run_timeout_bound` | ms, the longest run timeout `caf-run --timeout` may name for a run on another host or the pool, past which it is refused `bad_timeout` (F-734) | 1 day |

An app like a development loop's (views, builders, gates, landings) needs nothing more: a
builder is a `delegate`, a gate is a heavy command or a job, a landing a job of
class landing that opens a `policy` prompt where the app wants a person to confirm, the inbox
`prompts` re-read on its cue, and each view a `view` or a `digest` re-read on a cue.

### Inside the boxes

Each part is one OTP process or one pure module, with one job, and is the one writer of the
table it owns. A part reads another part's state only through that part's functions, never by
opening its table, and a list of statuses (which statuses hold an agent, which have ended) lives
once, in the part that owns them. So a status renamed in one part fails at compile time there,
not at run time in three others.

**A write in another part's transaction** (F-891). What a fact from another host changes and the
cursor over the facts are one commit, or a crash between them would apply the fact twice or never
(`model/tla/Link.tla`, rule 4). So `Link` runs the transaction, and the owning parts' functions,
called with its connection, write their own tables in it. `Link` names no other part's table. Four
conditions hold for such a function:

- It opens no transaction: `Link` holds one, and SQLite refuses a second inside it.
- Each write compares in the statement itself (the row's status or fence in its `WHERE`), or with a
  value read inside this same transaction, which holds the write lock. A value read before it is not
  safe, since the owner may have written the same row on its own connection.
- It answers the cues of what it wrote, and `Link` announces them after the commit. An owner that
  keeps rows in memory reads them again on that cue.
- It calls no other process, no file and no host: it holds the store's write lock.

**Remodel.** The table below is the target shape F-115 proposed and F-116 took. The code reaches
it through units R1 to R12 ("Order of the first units"); until a unit lands, its part runs in
the shape it was built in (F-115's build note says where each one is today). Each later unit is
built on the target shape: a new hold is a kind of `Intake`'s one hold, a new way into a session
is a transport of `Mailbox`, a new act is a row kind of `Acts`, and a new reading of a session is
a function of `Sessions`.

The repository is a Mix umbrella with one OTP application per part (or per small set of parts
that only make sense together), under `apps/`. An app declares, directly, every app it uses and only those; `gate-deps` checks it
(Elixir alone accepts a module from any app in the dependency tree), a use outside the tree does
not compile, and the layers stay one way: base (`caf_shell`,
`caf_tmux`, `caf_holder` with `Holder.Process`, `caf_store` with `Reader`, `caf_cues`,
`caf_tool_home`, `caf_link`, which uses only `caf_shell` and `caf_store`), then
readers and writers (`caf_registry`, `caf_transcripts`, `caf_usage`, `caf_accounts`, `caf_cli`,
`caf_screen`, `caf_inlet`, `caf_stream`, `caf_intake`, `caf_sampler`, `caf_acts`,
`caf_scheduler`, which uses only `caf_store`: the owners' answers and the allowance are
functions the embedding app hands it), then
`caf_sessions`, then `caf_tracker` (its sources made from the tables' metadata: the readers',
`Acts`', `Sessions`' and `Delegates`') and `caf_recoveries`, then the parts built later
(`caf_settings`, which uses `caf_accounts`, `caf_intake` and `caf_sessions`, among them). The remodel adds `caf_store` (R1),
`caf_acts` (R10, in place of `Grants.Claims` and `Recoveries`' table) and `caf_cues` (R11), and
`caf_control` becomes `caf_inlet` (R8), which uses `caf_screen`'s pure reading. Shared test aids that use no part above `caf_shell` live in `caf_test`,
used only in tests; setup a part's tests share with a higher app's tests lives in that part's
`test/support/`, compiled only for tests. A test double is a test aid: it lives in
`test/support/` or `caf_test`, never in a library's `lib/` (`Tmux.Fake` moves in R1 or R2). Module names stay `CodingAgentFramework.*`. Each app
has its own tests and docs; a test of a Tracker source, or of two parts together, belongs to the
higher app; the
model (`model/tla/`), `bin/check-model`, devenv and the design stay at the root, and the gates
run across every app. The pool host flake (`nix/host`, "Hosts") is a flake of its own beside
devenv, checked by `bin/check-host-flake` whenever `nix/host` changes. No app starts a process of its own: the embedding app's supervision tree
starts each part.

The umbrella is how the framework is developed: each part's app declares what it uses, and the
gates keep the layers one way. It is used as one package, `coding_agent_framework`: one Mix
project that compiles every part as one OTP app, by a git tag first and from Hex later. It runs
on the Elixir and OTP versions it declares and tests; a version it needs is named with why.

| Part | Job | Owns |
|---|---|---|
| `Hosts` | the workstation and the other hosts, how each is reached, and its shell | — |
| `Shell` | the only module that starts programs, locally or over ssh, each leading a process group of its own, which a timeout ends | — |
| `Shell.Reaper` | one per host: ends a running command's group when its caller dies first or the VM dies | — |
| `Programs` | the absolute path of tmux, dtach, claude, git, gh, rsync, ssh, flock, sh, sleep, rm, kill, env, ps, cat, tail, curl (the waiter hook and a heavy command's wrapper), ssh-keygen (git's signing) and sysctl (macOS's memory-pressure level) on each host, given (from devenv, as the framework's own development and gates use) or looked up on the host's `PATH`, each checked against its supported versions at start with a clear error per one missing or out of range; no other part names a fixed path. It also names the host's operating system (`uname -s` beside the lookup, the VM's own for a local host), which bounds a launch's argument (F-155) | — |
| `ToolHome` | where every tool the framework runs keeps its state, in the home (F-155): the environment every launch, job and service sets (`GH_CONFIG_DIR`, `GIT_CONFIG_GLOBAL` with `GIT_CONFIG_NOSYSTEM`, the four `XDG_*_HOME`, `GIT_SSH_COMMAND`), the options every ssh to a host takes (`-F <home>/ssh/config -o UserKnownHostsFile=<home>/ssh/known_hosts`), and the git config it writes at the app's start: the author it is given, SSH signing with the home's own key, `gh` as GitHub's credential helper, and each project's override for every repository under its checkout. A pure module | — |
| `Store` | a pure module over SQLite: open with WAL and a busy wait bounded by the monotonic clock (2 s, `Store.busy_bound/0`; then `{:refused, {:sqlite, :busy}}` from `write` and the reads, or `Store.Busy` raised by a statement, within 500 ms of the bound on a loaded host, F-216, F-224). `open`, which a part calls as it starts, waits 30 s, `Store.start_bound/0`, and then answers `{:refused, {:sqlite, {:busy, path, ms}}}` (F-855). A part's periodic tick or cue that meets `Store.Busy` is skipped, counted in its state and logged once per streak, and runs again at its next tick; a `handle_call` that meets it answers `{:unknown, :store_busy}`; neither crashes the part. Work of one write goes back to the state before it; work of several writes with acts between them stops at the busy step and keeps the steps before it (`Store.Skip`, F-469), the schema and its added columns (added with their backfill in one transaction, F-319), `query`, `rows_by_id`, `update`, upsert, a reads row, and a load that fills a newer build's fields with their defaults; every table of the framework is opened through it. A term in a column is stored by one rule (`Store.text/1`): an atom as its name, any other term as canonical JSON, never `inspect` text; a writer converts what an earlier build stored when it opens its file (`Store.convert/3`). The file then marks the table converted, in a table `converted` that two triggers clear when a value that looks like `inspect` text is written, so a later open reads no row of it and takes no write lock (F-319, F-917, `model/tla/ConvertMark.tla`). A slow read names itself in the log (`Store.Reads`, F-897): each process sums its reads by file and statement, and logs one line when one read took 100 ms or its reads took 5 percent of a minute together. The line gives the SQL text, how often it ran, the total and longest time, the rows and the file, never a bound value, and at most one comes a minute per process and statement. In a process's first minute only one cause in about 20 logs, unless a read took 500 ms, since a process that lives for one read is bounded by no minute. A wait for a lock does not count | no table |
| `Reader` | a pure module beside `Store`: the loop every reader runs (read on an interval or a call, diff against what it wrote, write with a reads row, cue), and a `Tracker` source made from the reader's table metadata, whose read in full may be the table's own narrower one (`all:`, F-318). A quiet table's read that changes no row and no reads column but its time writes nothing (`quiet:`, F-325), so its `read_at` is its first read or the last read that changed something: `Registry`'s, `Usage`'s and `Transcripts`' (and `Stream`'s, by its own write, F-322). So each of these readers tells the time of every read, idle or not, in memory: `Reader.mark/3` hands its `read_mark:` option `%{topic, read_at}`, which the app points at `Tracker.read_mark/2` (F-712). `TmuxSampler`'s is not quiet, since `Recoveries` needs each sample's own time (two samples agree, a sample too old, the first sample after an act) | no table; each reader its own |
| `Cues` | one per instance: each part declares the topics it reads and the ones it writes, and `Cues` hands each cue to the `Tracker`, to every part that declared its topic, and to each of the app's processes that subscribed to it (`subscribe/2`, by a plain send, monitored); the order in which the system settles is the library's, not the app's | no table |
| `Accounts` | the Claude accounts, each with its own config directory `<home>/accounts/<account>/claude` | — |
| `Usage` | each account's allowance, its weekly and five-hour windows, from what Claude Code hands its status line and a headless session's `rate_limit_event`, each window from the newest source that has it (F-309), never stale (a window past its reset is whole again); the account limited until its reset, from any agent's limit record ("Usage limits"); `Usage.Room`, the one rule of an account's room (the tighter window, none while limited), which `Usage.pick/4` (the usable account with the most room, F-181) and `Usage.Allowance` (the `Scheduler`'s gate) share; a `Reader` | its readings, with the limit's `limited_until`, window, `can_spend` and evidence |
| `Logins` | each account's login, read with `claude auth status` under the launch's own environment and kept 10 minutes (F-181): `Logins.usable/3` (prepared and logged in) is what `Mains`, `Delegates` and the `Mover` give `Usage.pick/4`, with the app's own check after it when the config has a `usable` (`Usable`, F-207; a refusal reads `{:app, reason}`), and what the `Mover` reads of a named `to:` before its claim, refusing `{:account, to, reason}` with nothing begun (F-190); a refused login is a `login` prompt until a check finds it logged in; a login a session's screen showed lost is marked `lost` (`Logins.lost/4`, F-563), and so is one a session's `StopFailure` named lost (`Logins.failed/4`, F-857), unless it was written at or before the login's `login_at`; one mark per account opens one prompt, and records each session that failed under it; the mark is kept past its age until `recheck/3` or a panel login ends `done`, a later `Stop` of a session that failed under it (`stopped/4`), or the check a person's `/login` in such a session's pane runs (`pane_login/4`), each setting `login_at`, and a panel login of it skips the logged-in check; a login from the panel (F-482, `Login.tla`): `claude auth login` in a window of the instance's tmux server, one per account, its screen and URL read by its id or by its account (F-572) and one line typed into it by the operator alone, a start refused while one runs naming it (`{:login_running, id}`), `done` once `claude auth status` reads it logged in, else `failed`, and `failed` `expired` past 15 minutes, its window killed by its pane id, again at each tick until tmux answers, and stored so a restart kills it | `logins`, `login_windows` |
| `Tmux` | sessions, panes, tags, keys and viewers on one server, and the one-command check of every write to a pane; a contract with a CLI (its fake is a test aid) | — |
| `TmuxSampler` | samples each server's panes and each host's held sockets, reports a held agent with no viewer, and cues when a held socket goes away; a `Reader` | `tmux_samples` |
| `Holder` | dtach: hold a process in a clean environment, open a viewer, list sockets and whether each lives | — |
| `Holder.Process` | a held program's record: pid, start time (always as `LC_ALL=C TZ=UTC ps -o lstart=` prints it, its runs of spaces made one) and socket, read in one batch; "dead" as the pid gone and the socket absent or stale, and, for a reader that asks for the program's group as `Jobs` does, nothing of that group running (F-921); an end by TERM, then KILL, only by the record's pid and start time. Every part that holds a program keeps this record on its own row | no table |
| `ClaudeCLI` | the command line and environment of a session, per role and account, and the paths of a headless session's stream directory | — |
| `Registry` | one per host, over every account the framework holds: reads Claude Code's `<config>/sessions/*.json`, and so each held agent's pid and its session file's `status`, each file live by its pid and its `procStart`, written as `ps -o lstart=` in UTC (macOS) or as a bare integer, the start in clock ticks (Linux, F-246); a start in ticks is turned into the `ps` form as it is read, the `ps` text taken between two reads of `/proc/<pid>/stat` that both hold those ticks, else the file is `replaced` and its row has no start (F-252), so every row's start is in the one form every check and signal compares; that form is kept between reads under the host's boot time, so a read in which nothing moved starts one shell and no `ps` on Linux, while each read still compares every pid's stat file with its ticks exactly; a pair with no form, or a clock step, costs one more shell and one `ps` for all pairs (F-898, `model/tla/RegistryStart.tla`); on macOS each read is one shell and one `ps`; a `Reader` | `registry_sessions` |
| `Transcripts` | one per host, over every account: a session's transcript tail, its chats, its subagents and its tool calls (a sidechain's under its agent id, F-235; on 2.1.322 read from each subagent's own file in `<session id>/subagents/`, found by listing it on each read; a file never read whose meta says the subagent finished is not read, and a running one's first read takes at most its last 1 MB, F-237; a subagent ends at the first end its reads find, its call's result, its end notice, a `TaskStop` or its meta's `finished`, and a later one never moves that end or its `ended_at`, F-594; a main transcript with no stored fold is read the first time from its last 1 MB too, its fold `partial`, F-244), and whether a transcript holds a delivery's line; a `Reader`. Each session's offset is also in a table of the instance's own (ETS, no name, ending with its process), which `Transcripts.offset/4` reads in the caller's process, so it never waits behind the reader's file reads (F-405). A read first sizes every file it names, one wc run per 200 sessions, and reads only a session whose sizes differ from what its fold read to; one that cannot be sized is in `failed` as `unsized`, and so is each session of a run whose wc did not start or did not end, with its status (F-898), so an ended session is never read again (F-743, `model/tla/TranscriptPass.tla`). Each call carries its caller's deadline, and one the reader takes past it answers `{:unknown, :late}` unread (F-758). `reached/4` answers a session's offset and the rewrites its fold found, with no file read: a caller keeps a read of the transcript while both stand (F-758, `model/tla/TurnKept.tla`) | `transcripts_sessions` |
| `Refusals` | one per host (F-381): each tool call Claude Code's permission check refused, from the transcripts' folds on their cue, one row written once, the framework's own deny kept `own` and never read; `refusals/2` reads them | `refusals` |
| `Screen` | a pure reading of a main session's screen and dialogs, per Claude Code version, from real fixtures captured with a script: the startup dialogs (trust, and external imports with the paths it lists, and a new account's onboarding screens, the theme picker and the security notes, F-499), any numbered menu by its shape (F-198), typed commands and their result lines, the box before a typed write, a dim prompt suggestion in it read as no text, and a box of more than one line read line by line and a paste fold as text (F-544), so an idle box with text never reads unrecognized; each version names its redraw key as data, which the `Inlet` sends (F-548) | — |
| `Inlet` | the checked typed write into an interactive session with no waiter: `Screen`'s box check, then a paste into a buffer named for the write, under `Tmux`'s one-command check (F-279), one per host; and the typed commands a session's start or a tool needs (a startup dialog's checked press, the interrupt key, and the operator's `/reload-plugins` and `/mcp reconnect <server>`, whose result lines it reads outside its write's step, F-233, F-781), and a read of a pane for `Sessions`. A typed write that reads the screen unrecognized while the turn reads ended sends the release's redraw key once per spell, then reads again: recognized, it goes on; still unrecognized, it is unknown, and the spell refuses the next write with no key (F-548, `Inlet.tla`); an unreadable prompt's ways out are `Inlet.mend/4`, Ctrl-L or Escape, each only over an unrecognized read (F-503c). It is one transport of `Mailbox` | no table |
| `Stream` | a headless session's transport: a FIFO per process, a spool removed as the line's claim, the event log read from an offset, and its `can_use_tool` requests. Its fold of the log (each message's replay, each result) is evidence `Mailbox` and `Sessions` read; it keeps no delivery state of its own. A read that changes no row writes nothing, its time included: `stream_reads` holds the time of the first read or of the last that changed a row (F-322). It reads every log on its own `interval`; `Delegates` never asks for that read (F-360), so it refuses to start with a `Stream` that has none, as `{:bad, :stream_interval}` (F-393) | `stream_delegates` |
| `Intake` | hook events in; one hold, of seven kinds: `permission` (a person's or an agent's `answer`), `tool` (`PreToolUse`, the app's callback), `post_tool` (`PostToolUse`, the app's callback), `start` (`SessionStart`, the app's callback, from a command hook), `stop` (`Stop` held for the app's callback), `denied` (`PermissionDenied`, the operator's decision) and `waiter` (a main session's waiting Stop hook, answered with `Mailbox`'s due text) | `intake_events`, each read by an index: hold, session, event, time (F-314), session and time (F-318); a post-tool row's time and a `Stop`'s shell mark are columns written with the row, each read by its own index (F-321) |
| `Sessions` | the agent row: one row per agent, main session or delegate, with its kind, parent, project, account, launch options, model and effort (the `--effort` its start launched, F-346, then the level its status line reads, F-347, with `effort_source`; nil for neither), held process and status; start, resume, and stop by SIGTERM once idle; the tree as one function of its rows; each session's turn state as one function per kind of session, from its evidence. Other parts read its rows only through `Sessions.Agents`, a pure module over a reader's own connection, which answers what each status means | `agents` |
| `Mover` | drains a session, a main session or a delegate, and moves it between accounts; its phase is a field of the agent row (`move`, with the accounts, its act and its deadline), which `Sessions` writes for it | — |
| `Mains` | each project's main sessions, as agent rows of kind `main` it declares in `Sessions`; the project's checkout, made once, and the pull after a landing; the start of one (`start_main`), through the `Scheduler` and the startup dialogs (F-141, `Checkout.tla`); its resume under a lease of its own, and its end, the operator's (`end`, F-143, `Team.tla`) | `checkouts`: each checkout's reading, for a view; `main_starts`: each start, the holder of its lease |
| `Delegates` | the delegate protocol only: its checks, the cap, the account pick, resume once, report a second kill, a turn at a usage limit no report and its word's resume (F-187); it hands the report to `Mailbox` as the reply to the brief | `delegates`: branch, brief uuid, resumes, whether the report was taken |
| `Mailbox` | every delivery: messages, replies, notices, reports, briefs, the words to go on and the app's word, stored, delivered once, in order per sender and addressee; one mark and settle, with the transport the target's kind chooses. The asks, the briefs, the undelivered rows and the rows of one sender to one addressee are each read by an index (F-900) | `messages` |
| `Acts` | one ledger of acts: an actor's act on a target's state, written before it acts, once per state, settled after, closed as interrupted when a restart cut it, with a cue. Fixes, the operator's acts, recoveries, kills, resumes, starts and raised errors are its rows, and the fault ledger is a query of it. A pass over every actor's open rows of an act reads the partial index `acts_unsettled`, so it costs what is open, not what was ever done (F-900) | `acts` |
| `Scheduler` | one per instance, against `Schedule.tla`: every agent start, heavy run and landing asks it for a lease first ("A lease" below). A grant is one write transaction that checks each resource's capacity and inserts the row, with all of a landing's resources in one lease; a release is a compare-and-set on the lease id, so it happens once; a lease names the row of the work it admits, and is released only when that row's owner says the work ended (by its `Holder.Process` record; a row still starting is live), or when its owner answered unknown for the sweep's whole `unknown_bound` (F-442), never because the work ran long. It reads pressure and each account's budget, never the load average | `leases`: id (the fencing token), request id, outcome (granted or refused), class, module, account, the units of each resource, the holder (the work's row), asked, decided and released times, a refusal's reason and retry time, and a request's history key, estimate, whether it was short and its overrun (F-438) |
| `Stacks` | the worktrees and `gh stack` chains of a main session's work | — |
| `Hosts` | one per instance, against `Host.tla` (F-280): what is known of each other host, `unknown`, `ready`, `away` or `lacking`. Each placement of new work there (a job's run, a service's start or restart) finds the host's programs over ssh within the placement's start timeout, with an rsync of 3.1.3 or later (the copy's times to the nanosecond), and keeps them for the reads of work already placed | no table: memory, found again after a restart |
| `Copies` | a host's copy of each worktree, brought in step by rsync before each job or service, and removed with the worktree | `copies` |
| `Jobs` | one-off commands on a host, in a copy: held, logged, ended by their exit or their timeout; each asks the `Scheduler` for a lease first, in the class its caller names, its row the holder (`Jobs.Work` answers for it), and its wrapper runs only under the fence of that lease ("A lease") | `jobs`, with each row's lease id (its fence), its run and a stale end's newer fence (F-371), and a lease refusal's reason and retry time |
| `Runs` | a heavy native `Bash` command under a lease (F-171): the `PreToolUse` policy that rewrites a call the app lists as heavy into the wrapper `<home>/bin/caf-run`, the wrapper itself, its endpoint on the intake's port (`Runs.Plug`), a match placed on another host run there as a job with its log streamed back (`Runs.Remote`, F-296), and the lease's owner, the wrapper's own process read by `ps` | no table: the lease is the row |
| `Services` | programs agents start and keep on a host, in a copy: held, owned, read, written to, restarted, with ports forwarded to the workstation; the forward is a second `Holder.Process` record of the service | `services` |
| `Tracker` | the state views read: the fold of every reader. A view of some `parts:` (row kinds) builds and copies only those, each as the whole view has it; the tree and the tool calls are folded inside it, so only they reach the caller; a cue's read compares only the rows it names (F-299). A view of some `rows:`, as a cue names them, builds and copies only the agents those rows belong to, with all their rows, found by an index the fold keeps (`Fold.view_of/4`, F-886). It names the ids it holds no row of (`missing`) and the agent rows each other row belongs to (`joined`). `Tracker.Join` is the one rule for what belongs to whom, and the tree reads by it. A session file can pass from one agent to another with no cue for the first, so a caller names beside a `registry:` row the agent rows its last answer joined it to; the fold remembers none of this. `Intake`'s source reads in full only the rows the tree takes: each session's newest, its `Stop` rows that matter, and the post-tool rows' times (F-318). A source's age is from the newer of its table's `read_at` and its reader's newest read mark (`Tracker.read_mark/2`, `Fold.mark/3`, F-712; `ReadMark.tla`): a quiet reader that reads is never stale, one that stops ages from its last read. A mark reads no table and sends no `notify`; the `Tracker` keeps the newest, and a restart loses them, so until its reader's next read a source ages from its table again. A cue's read that fails (answers unknown or raises) keeps the rows and owes its ids to the source's next cue, which reads them with its own (`Fold.owed/2`, F-766; `TrackerCue.tla`): a cue is the only word that a row changed, and a row confirmed during a busy store read as before until its writer wrote it again. The source shows its problem until a read of every owed id answers, the tree names it in `owing`, and `agents` names it in `stale` at once. A view call reads no owed id, since each read could wait out the store's busy bound. So an owed id waits for its source's next cue, with no bound in time, and the view says so meanwhile. Its start waits on no read (F-866): one linked process, `Tracker.Loader`, reads each source in full, the agents' first, and a cue meanwhile is owed. A call that asks for a kind with a source still loading answers `{:unknown, {:loading, topics}}`, and one whose load failed, ran past `load_timeout` or lost its loader `{:unknown, {:unread, topics}}`, never a view without its rows; the source's next cue or any call loads it again, the one that held a load last. A source with no table yet, or that cannot open, is shown `:unread` and holds back nothing. `tracker:loaded` tells an app that a kind is loaded, and `agent_rows/2` answers its rows meanwhile, each with the turn `unread` | — |
| `Watch` | the symptom record and the healer's allow-list (F-182, `Heal.tla`): each symptom state a fact (kind, target, state, since, evidence, source), recorded before anything acts on it and passed when no longer read; the list's acts (the healer's drop, the operator's revoke and approve), so a restart reads it as left; a state the healer leaves to a person is `asked`, the `remedy` prompt `Prompts` reads | `symptoms`, `remedy_acts` |
| `Recoveries` | the healer (F-182): records each broken state in `Watch`, acts only by the allow-list's remedy for its kind and under its cap, takes its act in `Acts`, acts once per state, verifies, drops a remedy whose verify failed, and asks for the rest; reopens a lost viewer, and so starts a host's tmux server again after it dies; ends an orphan's process, or one that did not exit after its end within its stop's deadline, by `Holder.Process` (`Sessions` itself never kills). Two states wait for a person, whose clear (the `remedy` prompt's answer, F-183) makes the next one new: a viewer lost a third time within a window, and an end whose process outlived the KILL (`unknown`, F-118's new-5); the fault ledger shows both | no table of its own |
| `AbsentMains` | the healer of `absent_main` (F-183, `Remedies.tla`): a main session whose process exited by itself, resumed once per absence through `Mains` under the `Scheduler`'s lease, on the same shape as `Recoveries`; a second absence of one main within the bound is asked | no table of its own |
| `Limits` | the healer of a usage limit (F-186, `Limit.tla`): each agent's limit record read onto its row, and each phase's remedy (`press_stop`, `go_on`, and F-191's `move` of a limit far from its reset through the `Mover`) on the same shape, written through `Sessions`, pressed through its checked press, the word stored through `Mailbox` or `Delegates` ("Usage limits") | no table of its own: the phase is the agent row's `usage_limit` |
| `Backgrounds` | each background command's owner, task and process, from `Intake`'s rows and the host's processes; tells an agent of a parked subagent's command, once quietly and once past 10 min; ends one, with every process of it, when a stop or a cut is asked (F-888) | `backgrounds` |
| `Backgrounds.LetGo` | at its start, SIGCONT to each command that a cut had stopped when the framework went down (F-888) | none |
| `Waits` | what agents wait for (F-888): a row per wait, read by its kind at the start, on cues and at an interval; ends it once and wakes its agent once, through `Mailbox` | `waits` |
| `LoginEvents` | the reader of lost logins in `Intake`'s rows (F-857, `Login.tla`'s Take): a `StopFailure` with `error: "authentication_failed"` marks its row's account (`Logins.failed/4`), and every `Stop` goes to `Logins.stopped/4`; rows read in id order from its stored place (`login_events`, `login_events_stop`), moved only once `Logins` answered, an unknown answer read again after 30 s; a first start begins past the last row | — |
| `Refusals.OnceEnds` | on a node only: how each call ended that took a one-time allow, read from the call's transcript at each `intake` cue, and every 500 ms while one is held (F-891) | `intake_once`'s settled states; a call takes its grant in `Intake`'s transaction |
| `Grants` | decides whether a caller may act on a target, by the edges of `Sessions`' tree; a pure module, handed the tree's function, which reads the name, project and parent of each agent. `read/1` reads the tree once for all checks of one request (F-900) | — |
| `MCP` | the agent tools ("Agents working together"); each call is checked by `Grants` once, and each fix takes its act in `Acts` | `mcp_tokens`, `mcp_calls` |
| `Merge` | a main session's squash merge of a pull request of its own project's repository (F-481, `Merge.tla`): reads it, asks the app's `merge_check`, claims the head read in `Acts`, and asks GitHub through `gh api` with that head as the precondition; a pure module | rows in `acts` |
| `TestDbs` | an agent's own test databases (F-699): the prefix its token proves, and the drop and remake of those databases that `test_db_reset` runs, on the server the app declares, and `TestDbs.Projects`, each project's server for an app whose projects declare their own (F-705); pure modules | rows in `acts` (by `MCP`) |
| `Ghostty` | opens or focuses a session's terminal window | — |

**The order in which the system settles** (R11, F-131) is what each part reads. Each part that
settles on another's rows declares it as data, its `reads/0`: the topics (a cue's first word,
or a pattern of words with `*` for any one) and its own `cue/2`. Each part that cues declares
what it writes the same way, its `writes/0`: each topic's whole shape, `*` for each word it
fills in (`acts:*:*`), F-176. The embedding app hands the declarations to `Cues`, and names
each part's process to it as it starts; no part uses `caf_cues`. What an app may subscribe to
is the union of the two. In the framework's own tests (`undeclared_cues: :raise`) a cue on a
topic no part declares it writes raises in the part that wrote it, so a part's undeclared
write fails its tests; an app's default routes it as any other. A cue of each topic reaches:

| Topic | Sent by | Reaches, beside the `Tracker` (which reads every topic) |
|---|---|---|
| `registry:<host>:<account>` | `Registry` | `Sessions`, `Mover` (a move's stop is asked again only on this cue and the stream's) |
| `stream:<host>` | `Stream` | `Sessions`, `Delegates`, `Mailbox`, `Mover`, `Usage` (a headless session's windows and limit), `Limits` (a headless agent's limit), a node's `Sessions.Node` and `Prompts.Node` (F-891) |
| `logins:<host>` | `Logins`; for another host, the link's transaction (F-891) | `Prompts` (a `login` prompt opened or closed), `Mailbox` (a mark cleared: rows held at a logged-out screen go in, F-582), a node's `Logins.Facts` (a login that changed is told to the instance, F-891) |
| `links` | the instance's links to other hosts (`HostLinks`, F-891) | `StuckLinks` (F-925, F-958); an app reads `host_links/1` again |
| `host_agents:<host>` | the link's transaction, for an agent on another host (F-891) | `Mailbox`, `MCP.HostCaller`, `Prompts` (a give-up closes the agent's request) |
| `host_prompts:<host>` | the link's transaction, when an agent there asks a person, its request is over, or an answer's outcome came (F-891) | `Prompts` |
| `host_calls:<host>` | the link's transaction, when a call of an agent there came or its answer is over (F-891) | `MCP.HostCaller` |
| `host_runs:<host>` | the link's transaction, when a command of an agent there asked for a lease or is over (F-891) | `Runs.HostAsker`, `Scheduler` (a run's work ended) |
| `tmux:<host>:<server>` | `TmuxSampler` | `Sessions`, `Recoveries` |
| `owed:<host>` | `Sessions`, while a row owes an end (F-953) | `Recoveries` |
| `watch` | `Watch` | `Prompts` (a `remedy` prompt opened or closed), the healers (`Recoveries`, `AbsentMains`, `StuckBackgrounds`, `Limits`: an answer is their clear) |
| `tracker:loaded` (`part`: a row kind, no `ids`) | `Tracker`, once per kind after its start, when the kind's sources are all read (F-866) | none; an app that was answered `:loading` asks again |
| `sessions:<host>` | `Sessions` | `Delegates`, `Mailbox`, `Mover`, `Scheduler`, `Mains` (a start that runs or is refused), `Prompts`, `AbsentMains`, `Limits` (a limit's phase moved, or a person's answer), a node's `Sessions.Node` (F-891), the app's end of an owner's services |
| `mains:<host>` | `Mains` | `Scheduler` (a main session's start ended) |
| `transcripts:<host>:<account>` | `Transcripts` | `Delegates`, `Mailbox` (a waiter row's lines are read only on this cue, the waiters' and the take bound), `Usage` (a transcript's limit line, F-185), `Limits` (an agent's limit line, and a turn after it), `Interventions` (an interrupt line, F-194), `Refusals` (a refused call, F-381) |
| `delegates:<host>` | `Delegates` | `Mailbox`, `Scheduler` (a delegate's work ended) |
| `mailbox` | `Mailbox` | `Delegates`, `Mover` |
| `intake:<host>:<account>:waiters` | `Intake` | `Mailbox`, `Limits` (a turn ended: its screen read again) |
| `usage:<host>:<account>` | `Usage` | `Scheduler` (a queued request's window ran out) |
| `jobs` | `Jobs` | `Scheduler` (a job's work ended) |
| `intake:<host>:<account>` | `Intake` | `Prompts`, `HooksSilent`, `Limits` (a `StopFailure` or a `quota_auto_resume_*`: the screen read again, F-186), `Interventions` (a prompt a person typed, F-194), `LoginEvents` (a `StopFailure` or a `Stop`: a lost login marked or cleared, F-857), `Backgrounds` (a background call, a `Stop` or a `SubagentStop`, F-888), a node's `Refusals.OnceEnds` (a call that took a one-time allow, F-891) |
| `acts:…`, `services`, `copies`, `refusals:<host>` (F-381), `backgrounds`, `waits` and `runs` (F-888), `scheduler:<host>` (a lease's row, or `pressure: level` at each change of the level) | their parts | none |

No cue says that a host's job or service changed, so `Jobs` and `Services` settle their rows on
their own interval, as a reader reads, and `Stream` reads its logs on one; each of the three
cues its writes like every other part.

The LiveView side is a library of components over the `Tracker`, with one example app.

`caf_example` is the embedding app the example grows from (F-102): its configuration is data
(the framework home, the workstation, other hosts, accounts, projects, ports), read from a
JSON file checked whole at start with each refusal named (its `workstation` and `hosts` keys
name the hosts, each over ssh with its own slot, and a `scheduler.heavy` entry's `host` and
`forwards` send a suite to one and reach this machine's sockets from there, F-337, and its
`pool` and `db` send it to the pool with a database cloned for it, F-395; a host's `pool` and
`postgres` and the top-level `pool` name the pool hosts, their servers and their beat, F-396),
and `bin/caf-example` runs it with
the operator's console in IEx (F-146; the end-to-end run is `docs/e2e.md`); one supervision
tree starts every part in the order each needs, the reaper first, and one `Cues` per instance;
it makes the `start_id` of `Acts` once per start, and reads the hook secret, kept per home
(`Intake.secret/1`: made at the first start, readable only by its user, changed only by a
person, F-146's new-2, built in F-147), so a session held across a restart keeps its hooks.
A replaced secret is accepted beside the current one until the end `previous_secret` declares,
judged at each post (`Intake.Secrets`, `HookSecret.tla`, F-878). `replace_secret/1` makes the
new one while no tree runs, and its doc gives the whole order. Until the field is dropped,
`previous_secret/1` says which secret each session posted last since the start, from `Intake`'s
memory (`Intake.SecretPosts`), and counts the posts refused for their secret by account
(`Intake.RefusedPosts`). It routes no cue by hand:
each part declares the topics it reads, `Cues` routes them, and `Jobs` and `Services` cue like
every other part, so no ticker sends a made-up topic (R11). It opens no part's table: the tree,
an agent's worktree and the agent a hook names are `Sessions`' functions (R9). What it still
wires that the parts do not offer (F-102's findings): it hands `Mains` its projects, each
naming its repository (`origin`), and the main sessions it declares, which `Mains` writes as
agent rows of kind `main` with no parent, so a main session can start its first delegate, and
the projects' `repo` is their checkout (F-141); `Delegates` launches each delegate with its own MCP config, from a
function of the agent's name the app gives it (`MCP.issue/2`); a job's late end is kept in its
job's row, which `Jobs` marks told and cues on `jobs`, for the app that ran the job to read (no
agent's tool runs a job since F-176: an agent's heavy command is its own `Bash` under a lease,
and a landing is the app's `Jobs.run/6`); and when a delegate's end is seen, `Services.owner_ended/3` runs on the cue of
the agent row's end. `Stream` and `Transcripts` are read on an interval, as `Registry` is, so a
delegate's `result` is read without waiting for another cue; that interval is the `Reader`'s
(R2). `Registry` also follows a turn in flight (F-281): a read that leaves a live session file
`busy`, `shell` or `waiting` reads again within `follow` (1 s, never later than the interval), so
the tree shows a turn's end within that and one read's time of the file, whatever the interval
and whichever part read last. A delegate ended after its report (by `end`) is `ended` on its agent row, so the cue
shows it and its services end (F-103's new-2). `on_late_end` answers `:ok` or `{:unknown,
reason}`, and on the second the job stays owed for the next cue: keeping an end never needs a
crash (new-1). A delegate's reply to a message from `framework` goes to its main session, as
any reply does (new-4).

**How the flows go through the parts** (F-115):

- **A session's life.** `Sessions` writes the agent row first (`starting`), holds the program,
  and settles it by `Holder.Process` and the session file or the stream's init: `running`. Its
  turn state is one function per kind (`Sessions.Turn`): a headless session's from `Stream`'s
  fold, an interactive one's from the session file's `status` and `Intake`'s waiter. Only both
  together say an interactive turn `ended`; the file alone that reads idle is `idle`, which a
  write must check again (R8's box check), and the `Tracker`, which holds no waiter, shows that
  one read for a person, never to decide a write (F-113's new-2). Its end is SIGTERM
  once idle (or `end_session` for a headless one), and it is `stopped` once the process is gone
  and the socket dead. `Recoveries` ends an orphan by the same record, under its act in `Acts`.
  A move is a phase on the same row. A main session the app declares is a row `declared`
  until it starts; a delegate done for good is `ended`. The tree is every row of kind `main`
  and every delegate's row with its parent (`Sessions.Agents.tree/1`): an ended delegate
  keeps its edge, so what it kept goes to its parent and a message to it is settled ended,
  but no longer holds its parent's cap. `Grants` reads the tree from the table, and the
  `Tracker` folds its view's rows by the same function.
- **A delivery.** Anything for an agent is a row in `Mailbox`. `Mailbox` picks the oldest due
  row per addressee, marks it `sending` with its transport, and hands it on: a `Stream` line
  for a headless session, the waiter's answer for an interactive one with a waiter, the
  `Inlet`'s checked write for one with none, or the answer of a waiting `run_delegate`
  ("Delivery"). Refused undoes the mark; unknown keeps it for the evidence. The row is the only
  mark: `Stream` keeps its line's claim, which is transport, and no message state; `Delegates`
  keeps no delivery state.
- **A hook.** `Intake` writes the event, then answers, as before. A hook that waits is a hold:
  a key, a deadline under the hook's timeout, a named decider, exactly one response, and a
  settle when the holder or its connection dies (`lost` or `unknown` for a hold with a row,
  nothing for the others). The seven kinds differ only in their decider, deadline and response.
- **An act.** Every fix, recovery, kill, resume, start and raised error is a row in `Acts`,
  `{actor, target, state, act, start_id, status, outcome}`, written before it acts, refused for
  a state already acted on, and `interrupted` when a restart cut it. A start or a resume by
  `Sessions` has no state to claim (each call is an act); `Delegates`' own resume claims the
  delegate's row and resumes; a service's stop or restart claims its running process (pid,
  start time, restarts). Each is settled by its call's answer, by one rule
  (`Acts.answered/4`): ok `verified`, refused `failed`, unknown `unknown`. A raised error is a
  part's process that crashes, as the app sees it, recorded settled `failed`; a part's
  `{:unknown, reason}` is not, since its caller holds it and an act's row settles `unknown`.
- **A lease** (F-134, `Schedule.tla`; built in F-135). "The job queue" below replaces the
  leases for work, one kind per unit of its migration (F-725); until a kind moves, this is
  what runs for it. Nothing starts an agent, a heavy run or a landing
  without a lease from the `Scheduler`; it reads the host's own signals, so work it did not
  start still counts. A request names its request id, class, module, account and the capacity units
  of each resource it needs (an agent's seat, a heavy slot, a lock); every lockable thing is a
  resource with a capacity. The account is read once, by the grant's budget check
  (`Schedule.tla`'s `NoStartWithoutBudget`): no part reads a running lease's account after it
  (what the leases hold is counted per resource, not per account), so a delegate that a resume
  or a move puts on another account keeps its start's lease, whose row names the account the
  grant was read against, not the one it runs on now; the agent row names that (F-210). So the
  example's console says `lease 3: delegate for app asked on work, …` (F-211).
  A request also names its holder: the row of the work the lease
  admits (an agent row, a job row), which its owner writes `starting` before it asks (F-134's
  new-1), and may carry its caller's `wait`, the bound of the caller's own wait for the answer
  (F-276). The answer comes at once: `{:ok, lease}`; `{:queued, %{id: request_id, position: n,
  barred: …}}`, its place when it was queued and the pressure that bars its class then (nil if
  none, so a caller can show why it waits), after which exactly one more answer comes, the
  lease or a refusal, as a message, and no position updates (each message to an idle session
  costs its whole context); or `{:refused, {reason, retry_at}}`, `reason` one of `queue_full`,
  `deadline`, `{:pressure, level, reading}` (its deadline came while pressure barred its
  class), `allowance`, `caller_gone` (its caller died, or its `wait` passed). A queued request
  is never granted once its caller is gone: the grant reads the deadline the request carries
  against the clock and whether the caller's process lives, before its timer or its monitor is
  read (`Schedule.tla`'s `NoGrantToGone`, F-276). The call itself carries the time its caller
  stops waiting (its send time plus its timeout, on the VM's monotonic clock both read), so a
  call that waited in the mailbox past it, or whose caller died, answers `{:refused,
  :caller_gone}` when read, writes no row and is not queued
  (`LateHoldsNothing`, F-306). A caller whose own timer has not
  fired yet still reads it, and `Scheduler.request/3` gives it that timer's `unknown` (F-832).
  A refusal is final for its request
  id, holds nothing, is a row the `Tracker` shows, and is never a failed run. Requests are
  idempotent by request id: the lease is looked up before any refusal is decided, so a second
  request answers the lease already granted.
  - **A stop drains the queue first** (F-340, `Schedule.tla`'s `DrainStarts` and
    `DrainedStop`). A heavy command's wrapper queued for its lease keeps a chunked response
    open on the hooks' listener, which stops after the `Scheduler`. The tree's
    `Scheduler.Drain` starts right after the `Scheduler`, so `rest_for_one` stops it before
    both, and its `terminate` calls `Scheduler.drain/2`: every queued request is refused
    `{:stopping, nil}` (a row with no retry time) and its requester told, and until
    `Scheduler.reopen/1` (the child's next start) every request with no lease yet is refused
    so at once. The plug writes `retry stopping …` (F-412, below; before it `refused stopping
    -`, an exit 75), and the listener then has no queued wrapper
    open. A lease granted before is untouched: a wrapper that became its command has no
    stream, and its row is read by the reclaimer after the next start. The drain's call is
    bound by the config's `intake_drain` `timeout`, one bound for both drains. A crash has no
    drain. A run on another host keeps a stream open instead, and `Runs.Drain`, which stops
    earlier still, ends it `ended unknown stopping` (F-354, "a stop of the framework" above).
  - **The reopen never keeps the queue closed** (F-721, F-756; `Schedule.tla`'s shape
    `Reopen`: `DrainBack`, `ReopenLands`, `TreeStarts`, `ClosedQueuesNone`, `ReopenOpens` and
    `AskIsAnswered`). `Scheduler.Drain` sends `Scheduler.reopen/2` after its start, so a
    `Scheduler` slow to answer never fails the tree's start. The reopen matters only after the
    drain's child restarted alone: a `Scheduler` that started with the tree is open already.
    While the reopen is pending, a drained `Scheduler` refuses each request with no lease at
    once, so none waits in its queue for it. The child logs an answer other than `{:ok, :open}`
    and does not ask again: a timeout leaves the reopen in the `Scheduler`'s mailbox, read in
    turn. So the reopen must land whatever the store does. The drain is memory alone, so the
    reopen ends it and answers `{:ok, :open}` also while the store is busy. Only its serve is
    skipped (`Skip.tick/3`), and the next event serves the queue. Before F-756 a busy store
    put the drain back (`Break_Schedule_ReopenReverts`), and every request was refused until
    the next stop and start.
  - **A queued wrapper asks again through a restart** (F-350, `Schedule.tla`'s `Reask` and
    `GiveUp`, `Schedule_Rejoin`). The queue is the `Scheduler`'s memory, so while a wrapper
    waits `Runs.Plug` monitors the `Scheduler` that holds its request. At its end the plug
    finds the new one the way it found the first (no named process), within its `rejoin:`
    bound (2 s) and the wrapper's own time, and asks again under the same id with the wait it
    has left. The new `Scheduler` reads the ledger first, so a grant written before the end is
    handed back and never a second; a refusal is told before its row is written, so it reached
    the plug before the end did. With no `Scheduler` within the bound the plug writes `retry
    scheduler_gone …` (F-412; before it `refused scheduler_gone -`, an exit 75). The bound sits
    under the listener's stop, so at a stop, when the `Scheduler` stays gone, a wrapper it no
    longer held is answered before the listener would cut it (`DrainedStop`).
  - **A waiting wrapper outlives a stop** (F-412, `Schedule.tla`'s shape `Restart`,
    `RestartEndsNoWaiter`, `KeepsOrder`). The app restarts the node that hosts the tree at each
    of its own landings, so a stop must not end a wrapper whose wait has not passed: one run
    lost to a stop waits again from the start. The plug answers a request the drain refused,
    and one a `Scheduler` lost, `retry <why> <first> <left> <deadline>`: `first` is the
    wall-clock ms of the wrapper's first ask, `left` the whole seconds left of its wait,
    `deadline` its end. The wrapper prints `caf-run: not granted yet (stopping); asking again
    for up to <left> s` once, and asks again under the same id with `first=<first>`, through
    the gap and after it, within `left` (the pauses above). The plug runs the wait from
    `first` (never later than its clock), so a wait that passed is refused `caller_gone` at
    once, and passes `first` to the `Scheduler`, which orders a module's requests by their
    first ask's time (and ages them by it), so the re-asked request keeps its place before
    those first asked after it. It looks the id's lease up first: a grant written before the
    stop is handed back while its holder holds it, `used` otherwise, never a second lease.
    A run on another host (`--host`) or the pool outlives a stop too (F-414, `RemoteRun.tla`'s
    `Reask`, `RestartEndsNoWaiter`, `NoSecondStart`). Its lease is asked inside `Jobs.run/6`,
    so a stop while its job's row is still `asked` (nothing sent) answers it `retry stopping
    …`, as does an ask while the stop's drain is gone or not yet started. Each ask reads the
    run's rows (`Jobs.of_run/2`). Only while every one is `interrupted` or `refused` does it
    ask again, as a new job of the same run, the job id's next `n` (`run-<id>-<n>`), its
    request carrying `first` (`Jobs.run/6`'s `:first`). Never the interrupted job's own id:
    the `Scheduler` answers an id's lease from its ledger, released or not, so a grant that
    came as the old call died would be handed back after its holder's end released it, and
    the job would start unleased (Break `SameId`). The old grant's holder never sends; the
    new row's lease is the run's newest fence, and no row of the run holds an end, so F-371's
    run end is kept. A run with a job sent is never asked again: its stop still ends it
    `ended unknown stopping` (69), and an ask again of it (the wrapper's `again=1`) reads
    the run's end as `Jobs.result/2` gives it. None of the job's log came with that end, so it
    is not the wrapper's exit (`WholeStream`): the stream ends `ended unread <code> fetch
    not_fetched late`, and the wrapper says `caf-run: the run ended <code>; its log was not
    read` and exits 69 (F-759, Break `LateCode`). Each job's row keeps its caller, the asking
    wrapper's pid and start time, and an ask again reads the run's end only when its rows name
    that same wrapper. A first ask whose run already has rows, or an ask again whose rows name
    another wrapper, is a caller that chose an id another run used: it is refused
    `run_exists` (75), and nothing runs (F-745, F-759, `RemoteRun.tla`'s `Reuse`, invariant
    `NoCodeUnstarted`, Breaks `ReusedId` and `CallerUnchecked`). Answered the older run's end, a
    wrapper whose job never started exited 0. Rows written before F-759 name no caller: an ask
    again over them is refused while none of the run's jobs was sent, and ends `ended unknown
    no_caller` (69) once one was, so another run's end is never handed on (Break
    `LegacyTrusted`). The `Scheduler` alone ending (a crash) is the same case for such a run (F-418,
    `RemoteRun.tla`'s `SchedulerEnds`, Break `SchedulerRefuses`): its job's wait for the lease
    ends `scheduler_ended` at once, its row `refused` with nothing sent, often before
    `rest_for_one` stops the drain after the `Scheduler`; `Runs.Remote` answers it `retry
    scheduler_gone …`, as `Runs.Plug` does a slot run, and the wrapper asks again as above.
    The same holds when it ended before the request was queued (F-419): the request's call
    answers `no_scheduler` (already gone) or an unknown exit (gone during the call), and
    the row is `refused`. Nothing was sent, since the request comes before the start. A grant
    the ended `Scheduler` may have written is held by that row and released, and the ask
    again is a new job id, so it is never handed back. `SchedulerEnds` takes any row `asked`,
    queued or not. Every other unknown answer to the lease request, such as `store_busy`, is
    answered the same way under its own word (F-825, `RemoteRun.tla`'s `LeaseUnknown`, Break
    `UnknownRefuses`): `retry store_busy …`. A grant written before the answer (F-706's busy
    store after the commit) is held by the refused row and released at the holder check. A
    `Scheduler` that reads its mailbox late is no unknown answer (F-874, `LateStands`, Break
    `ShortCall`): the request's call is bound by the run's whole wait, not by 5 s, so its one
    request keeps its place in the mailbox. The wait runs from the ask, not from the read
    (`NoGrantPastWait`, Break `WaitFromRead`): the request carries the time it was asked, and
    one read or still unread at the wait's end is refused `caller_gone` (75), with nothing
    granted. A `Jobs` that does not answer before the job's start sent nothing either
    (`JobsUnknown`, Break `FollowUnsent`): the run's process tells `Runs.Remote` when it is
    about to send, so an unknown answer before that is `retry jobs …`, never `follow`. That
    process writes its row `interrupted` after the call that gave up, so a lease `Jobs` reads
    late is released and its job never starts. An ask again that finds a job still `asked` is
    told `retry job_asked …`. `Runs.Follow` ends a run with nothing sent no earlier than its own
    wait. While a run waits, it says why and for how long, each 60 s (`say:` of the plug and of
    `prepare/5`): a `note` line while its stream is open, and the wrapper's `still waiting after
    <n> s (<why>)` between two asks. A wait that ends says `waited <n> s; the last reason:
    <why>`. None of these lines is a start, and none moves a bound. The wrapper's wait is one clock
    over all its asks, each ask again sending its first ask's time, so asks that keep
    answering unknown end 75 at that one wait (the strong fairness of `RetryEnds`, Break
    `BoundRestarts`).
  - **A run asked again after its wait ran out keeps its place** (F-451, `Schedule.tla`'s
    shapes `Place` and `Chain`, `PlaceOnce`, `KeepsBounded`). A heavy run waits at most an
    hour and then ends `caller_gone`; its caller usually asks again at once, and the new ask
    went to the back of the queue, so a run that asked later took the next slot. A wrapper
    given `caf-run --place <key>` or `CAF_RUN_PLACE` (the flag first; 1 to 64 bytes of letters,
    digits, `_`, `.`, `:` and `-`, else `refused bad_place -`) sends the key, and only a run on
    the workstation's slot or the pool does (F-653), of any class it asks for, not only
    `heavy`; a run on a named host sends none. A key names one
    run, such as `fix-1.run-42`, not a kind of run: one key holds one place, so of two queued
    runs under one key the later ended wait's place replaces the earlier's. A request with the
    key refused `caller_gone` at its own wait or at its caller's death (F-607), or `deadline`
    at its class's `max_wait` (F-452: it is refused, final, and never runs, as a caller gone
    never does), keeps its first ask's time in the `Scheduler` under its unit, `{module,
    class, key}`, for `place_grace:` (30 min), and the plug answers `refused caller_gone
    <time> place <key> until <time>`, which
    the wrapper prints as `caf-run: its place is kept until <time> for an ask with --place
    <key>`. A new request of that module and class under that key within the grace takes that
    time when it is queued, so it goes before the requests first asked after it, and the place
    goes: one ended wait's place is kept once. Outside the grace, under another key or of
    another class, the ask is new. A chain of such asks keeps a place at most `place_keeps:`
    (24, a day of hour-long waits) times, so a live but stuck caller holds no old time for
    ever. The bound is a count, not an age: waits run from seconds to an hour,
    so one fixed age would cut one run's first ask again and let another ask many times. Both
    are the instance's, `parts.scheduler.place_keeps` and `place_grace` (F-607), and an app
    whose wrapper asks again in a loop sets `place_keeps` to the count it loops.
    `place_keeps: 0` turns keeping off, and a grace must be above 0.
    **A requeue keeps its place** (F-607, `Schedule.tla`'s shape `Requeue`, `PlaceSameUnit`,
    `RestartKeepsPlace`). A builder that merges its trunk stops its queued run and asks again
    from the same worktree at a new head. Its caller's death ends its wait as its own wait's
    end does, so it keeps its place too. The same unit is the same module, class and key: the
    app forms the key from the worktree and the command, never the head, so a run asked again
    at a new head is the same unit. The grace covers its merge and its gates. The kept place is
    the ended wait's refused row, which names its key (the row's `place`), so a restart keeps
    it, as every landing of the app restarts the node; only its grace, its take or a later
    ended wait under the key ends it. Unlike F-412's `retry`, the new ask's wait runs from the new ask, not from
    the first: F-412's wrapper never stopped waiting, so its deadline is kept, while here the
    wait ended and the caller chose to wait again.
    **A pool run keeps its place too** (F-653, `Schedule.tla`'s shape `Pool`,
    `PooledKeepsPlace`, Break `PoolDropsPlace`). A `--pool` run's lease is its job's request,
    `job:run-<id>-<n>`, so before this its wait ended with no place: each pooled suite queued
    behind a held slot for an hour was refused `caller_gone` and asked again at the back. The
    wrapper now sends its key on the pool route too, the plug passes it to `Runs.Remote`, and
    the job's lease request (`Jobs.run/6`'s pool `lease:`, `place:`) names it, so the refused row
    records the key and the stream ends `refused caller_gone <time> place <key> until <time>`,
    the plug's own line. The next ask is a new run and a new job id, so it takes the place by
    module, class and key, as a local ask again does. A pool job's own wait for its lease runs
    2 s past the wait, as the plug's does, so the `Scheduler`'s refusal is what it reads. A
    run on a named host still sends no key. A wait that ends with no place kept says so in its
    refusal line, on every route, before the time to ask again: `caf-run: not run: the lease
    was refused (caller_gone); its place was not kept (no --place); try again after <time>`,
    the reason `no --place`, `a run on a named host keeps none` or `none kept for --place
    <key>` (its count spent, or its wait ended outside the queue). The line's start and its
    end are as before, so a caller that reads either reads it unchanged.
  - **A taken place survives a stop** (F-452, `Schedule.tla`'s shapes `PlaceStop` and
    `PlaceCrash`, `Accepts`, `TakenIsRow`). The app restarts often, once after each merge of
    it, so a run queued in a kept place must keep it through the stop's `retry`. The queued
    answer is the call's reply, so the plug holds the place from the moment the request is
    queued: the `Scheduler` answers `taken: %{at, kept}`, the time it orders the request by and
    its count. The plug's `retry` line goes on `place <at> <kept>` (a line's shape that changed:
    a wrapper written before it reads the suffix as part of its deadline, and sends no pair),
    and the wrapper sends both back, as `at` and `kept`, with each ask again; the plug's own ask
    again after a restart (F-350) carries them too. The take is durable: each row keeps its
    request's count (`kept`), and the take writes the ended wait's row's `taken_by` once, a
    compare-and-set. Each request under a place key is looked up by the row its id took. With
    one, the request is ordered by that row's time and count plus one, whether it carries the
    pair or not: only this id took that row, so an answer lost to a crash between the take and
    the reply, or a wrapper that sends no pair, keeps the place and its count. A pair that is
    not that row's (an earlier time, another count), or one sent by an id that took no place,
    is refused `place_unknown` after the id's lease is looked up. A request that took no place
    takes a kept one only when that place's time is earlier than its own, so a request asked
    again whose first ask came first is not ordered by a time that is not its row's. A
    wrapper's own first ask with no place taken is trusted as F-412 trusts it. Breaks:
    `OwnFirst` (ordered by the wrapper's own first ask, the rows unread, as before) loses the
    order; `TrustCarried` (any pair taken) lets a forged time go first; `TakeLater` (a request
    asked again takes a place first asked after it) leaves it ordered by a time that is not its
    row's.
  - **A kept place passes a full queue** (F-765, `Schedule.tla`'s shape `PlaceBound`,
    `KeptPasses`, `PastBoundKept`, `KeyOnce`, `QueueBounded`). A wait that ends frees its spot
    in the queue, and another request may fill it before the ask again comes. Refusing that ask
    `queue_full` threw away a wait of five hours. So the request that takes a kept place is
    queued at its place even when its class's queue is full. An id's ask again under the place
    it took passes too, until a refusal other than `stopping` ends that id. Both reads go
    through one function, so the bound and the take see the same row. Every other refusal
    stays, and a refused request takes no place. Only requests holding a taken place are past
    `queue_bound`, and a place key's requester asks one run at a time, so a class's queue holds
    at most `queue_bound` plus its waiting place keys. That limit is a population of requesters
    that waited already, not a setting: nothing new enters until the queue is below the bound
    again. Counting a kept place against the bound instead was rejected: a caller that died
    keeps one too, often with nobody coming back for it, and a full queue whose callers all
    ended would then refuse every new request for the grace with nothing queued. Breaks:
    `KeptRefused` (as before) fails `KeptPasses`; `AnyPlacePasses` (any ask passes while some
    place is kept) fails `PastBoundKept`; `OneKeyBound` (the bound taken as `queue_bound` plus
    one) fails `QueueBounded`, which shows a queue of `queue_bound` + 2 is reached.
  - **Classes**, four and fixed, in this order: `main` (a person's main session), `landing` (a
    landing's gates), `delegate` (every delegate's start, whatever its role, and a job or heavy
    command the app gives that class) and `heavy` (heavy runs).
    A class is served only when no waiting request of a higher class can
    be granted, a grant takes no capacity unit a waiting request of a higher class needs (a waiting
    landing holds the next free capacity unit of each resource it needs, F-134's new-2), and no
    class takes back another's lease. Inside a class the modules that ask take turns (an explicit
    rotation), and aging reorders only inside a class: a request that waited past the age goes
    first in its class, so it never passes the next. A landing takes all its resources as one
    gang lease, in one step, never one at a time.
  - **A heavy run's turn** (F-648, bounded by F-668; `Schedule.tla`'s shapes `Turn`,
    `TurnFree` and `Streak`, `LandingFirst`, `HeavyServed`). On one host with one slot,
    landings granted back to back gave heavy runs no grant for 90 minutes. F-648 gave a heavy
    run the turn after one landing grant, and also while it waited beside a landing's lease.
    Now a waiting landing comes before every heavy run on its host. A heavy run's streak is the
    landing grants on its host since the last heavy grant that came after its first ask. Once
    a heavy run waiting there has a streak of `landing_run` (the instance's
    `parts.scheduler.landing_run`, 2 by default, at least 1), the next grant there goes to the
    oldest heavy run waiting, before any other landing. The heavy run with its turn is served
    right after `main`, holds its units from every other class, and a landing held back holds
    none. The model checks `landing_run` 1 (`Turn`, `TurnFree`, `TurnPool`) and 2 (`Streak`).
    Breaks: `LandingStarves` (a landing always first) passes a heavy run more than the bound;
    `TurnBeside` (F-648's turn beside a lease) passes a waiting landing with no streak.
  - **The streak is in the lease rows** (F-675; `Schedule.tla`'s config `StreakRestart`,
    `HeavyServed`). F-671 kept the streak in memory, so a restart started it at 0. An app that
    restarts after each landing then let landings pass a waiting heavy run for ever at
    `landing_run` 2. Now the streak is read from the lease rows: at its start the `Scheduler`
    reads the last `landing_run` landing leases granted here since the last heavy lease
    (`Table.landings/3`: `class`, `host`, `id`, `decided_at`; no new column). A stop's drain
    keeps it too. A heavy run asked now counts the landing leases with a greater id. One that
    carries an earlier first ask (`first:`, or a kept place's time) counts each landing granted
    at that ms or after, through a restart or a stop. A tie counts, so its turn comes no later
    than the bound. A landing granted after a restart but before a waiting heavy run asks again
    still passes it: the `Scheduler` does not know of it yet. That grant counts in its streak,
    so its turn comes as soon as it asks again. `HeavyServed` bounds the grants made while the
    heavy run is queued here, across restarts. Break: `RestartResetsStreak` (a restart reads
    only its own run's rows) passes a heavy run asking again a third time.
    - **The race after a restart is accepted.** A heavy run starves only if a landing wins
      that race after every restart. The embedding app bounds it by restarting rarely. A
      durable job queue, where waiting requests are rows, would remove it.
    - **A heavy grant on any host ends the streak** (a known looseness, kept from F-671). A
      pool heavy run granted on another host does not serve the heavy run waiting here. So
      that heavy run can be passed up to `landing_run` more times. The model places no heavy
      run on another host.
    The streak is the host's own (F-661, shape `TurnPool`, `TurnFromHere`). Only a landing
    granted on that host counts. A landing the pool placed on another host takes no unit here.
    Free memory's 40% threshold "beside a landing" reads the landings' leases on this host.
    Break: `AwayCounts` (a landing on any host counts) passes a landing waiting here with a
    heavy run that no landing here passed. A landing that fits in a slot kept for landings
    (F-672, "A slot kept for landings" below) passes no heavy run: the turn holds it back from
    none, and it adds nothing to the streak.
  - **Lander rows** (F-668, `Lander.tla`). Landings lost about 6 hours in a week to `deadline` and
    `caller_gone` refusals and to asks again after restarts. A landing that batches units asks
    `Scheduler.request(s, %{class: :landing, lander: id, members: [unit, …], …})`, the usual
    fields beside. `id` is 1 to 64 bytes; `members` is 1 to 64 strings, stored for show. The
    request writes a durable lander row keyed by `id`. It has no deadline, is never refused
    `caller_gone`, and outlives its caller's exit and a restart (`NeverLost`; Breaks
    `CallerGoneEnds`, `RowsInMemory`). The answer is `{:ok, {:granted, %{lease, host,
    granted_at, hold_until}}}` or `{:ok, {:queued, %{place, row}}}`.
    - Asked again while queued, it answers the existing row and keeps its first ask's time
      (`KeepsFirstAsk`); members that differ replace the stored ones (`MembersLatest`). Asked
      again while granted, it is refused `{:lander_busy, lease}` (`LeaseStable`). One batch is
      one lease.
    - `Scheduler.attach(s, id)` makes the caller the row's holder and answers `{:ok, {:queued,
      %{place, row, members}}}`, `{:ok, {:granted, %{lease, host, granted_at, hold_until}}}`
      or `{:refused, {:no_lander, id}}`. `Scheduler.cancel(s, id)` ends a live row: `{:ok,
      :canceled}` or `{:refused, {:no_lander, id}}`. `Scheduler.release(s, lease, outcome:
      :landed | :red | :bisected)` stores the outcome on the row, for show. An ended row is
      kept for show; `attach` and `cancel` answer `no_lander` for it.
    - **Order** (`FirstAskedFirst`). Landers go in the order they first asked. A red batch's
      halves ask with `from: parent_id` and take the parent's first ask's time, so they go
      before the landers first asked after it; a `from` with no row, live or ended, is refused
      `{:no_lander, from}`. Equal times go in insert order. Break: `ChildAtBack`.
    - **Holder** (`WaiterServed`, `IdleBounded`). Only a row whose holder lives is granted, so
      a lander that is gone is handed no lease nobody would use, and its row keeps its place
      until a lander attaches. The holder is read from its process (`Holder.Process`), never
      from a monitor alone, so a restart takes no lease from a live holder (`GraceOnlyDead`).
      A granted row whose holder is dead for `hold_grace` (120 s by default) goes back to place
      1 (`ReturnFirst`, `GraceBounded`). Breaks: `GrantNoWaiter`, `GraceByMonitor`,
      `GraceAtBack`, `NoGrace`.
    - **Hold** (`HoldBounded`, `HolderTold`). A row carries `hold_ms`, 5_400_000 by default and
      3 h at most, counted from its first grant across a return to place 1. At the bound its
      lease is released `{:released, :hold_expired}` and a live holder is told, as the
      message `{:lander, id, {:released, :hold_expired}}`. The holder stops its suite then:
      that is the embedding app's job, since the next lander may be granted the slot at once.
      Breaks: `NoHoldBound`, `SilentExpiry`.
    - **The code** (F-671, `Scheduler.Landers`). The rows are the table `landers` in the
      `Scheduler`'s file. A grant made after the ask's own call is told to the holder as
      `{:lander, id, {:granted, info}}`. The holder is named by its pid and by its VM's OS pid
      and start, so a pid read back in another VM is never taken for it. A lander's lease is
      released only by its row's steps, under the step's name (`landed`, `red`, `bisected`,
      `canceled`, `hold_expired`, `hold_grace`), never by an owner's answer. A row stays queued
      through a stop's drain and is not granted until the reopen. Lander rows go before the
      plain landings of their class; a plain landing keeps today's order, deadline and
      refusals. A lander asks on its host, never the pool: `where: :pool` is refused `{:bad,
      :where}`.
  - **CPU priority** (F-312). A lease decides when work starts; once started, everything the
    framework launched shared the CPU with the app's own node at nice 0, so a busy host
    starved the app's panel. The config gives each class a niceness, 0 to 19, and a default for
    what has no class (a service): `%{default: 10}` unless the app says otherwise, the
    recommended value. A main session runs at `main`'s, a delegate at `delegate`'s, a job and a
    heavy run at their lease's class's. Each starts at it from its first instruction, so all it
    starts inherits it: the held program's wrapper (`Holder.Process.hold/4`), and `caf-run`
    for a heavy command, read their own niceness and exec the program under `nice -n` with the
    difference, so the value is the declared one on any host, over ssh too, and the recorded
    pid stays the program's. Lowering needs no privilege; nothing is raised and nothing
    running is reniced, so a launcher already past the value keeps its own. The app's node is
    never changed.
  - **The pressure and budget checks.** Pressure has three states, read from the host (pressure
    stall time where the host has it, a memory-pressure level where it does not): `ok`; `high`,
    which admits no new heavy run; `severe`, which admits nothing new but a person's main session,
    which is always admitted (decided), and a landing, which no memory stall refuses (F-648). A
    heavy run that waited half its class's `max_wait` is held only by the lines other than
    cpu's (F-648, `CpuNeverCutsAged`): on a host busy with landings the cpu line stays over its
    share, and it alone held every heavy run until its deadline. Its own level, the `rest`, has
    the same window as the level; the pass's timer serves the queue at half its wait (F-941). Breaks:
    `CpuCutsAged` (the cpu line holds it however long it waited).
    **Free memory** (F-648, `NoHeavyUnderLowMemory`) holds a heavy run, aged or not, while
    `MemAvailable` is under 20% of `MemTotal` (`/proc/meminfo`, read with each sample, so every
    process on the host counts, each BEAM too), or under 40% while a landing holds a lease on
    that host (`free_min:`, `free_landing:`). It holds no other class. A heavy run it held at
    its deadline is refused `{:memory, %{file: :meminfo, line: :available, share, threshold,
    landing, at}}`, the threshold the one that held it: 0.2 whenever free memory is under it. Each account's budget is two fixed-reset windows, the
    five-hour and the weekly, from `Usage`'s readings; a request is admitted only while both have
    room. A spent budget is refused at once with `retry_at` the window's reset, never queued, and a
    queued request whose budget runs out is refused then. Pressure that bars a class refuses nothing
    at once (F-276): the request queues like any other, keeps its place, and is served in order
    once the level falls, or refused at its deadline (`KeepsPlace`), so a waiter never polls and
    a freed slot never goes to a later asker. An account with no reading, or a window its reading lacks, has room:
    an account has no reading until a session on it draws its status line. `severe` is taken at
    once; `high` only once each sample of a whole window asked for it (F-135); a lower state
    once no sample of a whole window asked for the current one or above, and then the highest
    any of them asked, so samples that flip between `ok` and `high` take `severe` down to
    `high` (F-273). With stall times, each level is a share of the span between two samples
    (2 s): `severe` is memory `full` (every task waiting on memory) over 1% of it; `high` is a
    `some` line over its share, cpu 25%, memory 10% or io 20%; `ok` is neither. Measured on
    the Linux workstation, memory `full` grew by under 0.001% of any span at rest or under the
    test suite, so 1% reads only a real stall (F-273). A sample at or before the last (a clock
    set back) only starts the next span. A pressure refusal carries the reading that set the
    level, `{:pressure, level, %{file, line, share, threshold, at}}`, in the answer and in the
    lease row's `reason`.
    On macOS the level is `sysctl -n kern.memorystatus_vm_pressure_level`: 1 (normal) `ok`, 2
    (warn) `high`, 4 (critical) `severe`, and any other value unknown, never `ok`: a sample
    that cannot be read changes nothing and is named in `Scheduler.pressure/2`, beside the
    level's source and its last sample's time; each change of the level is cued (F-171).
    `Scheduler.pressure/2` answers `%{level, reading, source, at, unread, shares, aged, free,
    hosts}` (F-300; `aged`, the heavy run's own level and reading, and `free`, the last reading
    of free memory, F-648). `shares` are the numbers behind the level at every level, `ok` included, from the
    last span the `Scheduler` already sampled (no read of its own, nil before a span): each line
    the pressure check reads, `%{file, line, share, threshold, asks, at}`, memory `full` (`asks:
    :severe`) then cpu, memory and io `some` (`asks: :high`). A share is the span's growth of
    `total`, the number its threshold is held to, not the kernel's `avg10`. On macOS they are
    the kernel's level alone, held to the `severe` and the `high` threshold. `hosts` has each
    other host's entry in the same shape, `level: :ok` as the pressure check takes it and `unread:
    :not_sampled`, since its pressure is not read (below).
    The pressure and budget checks stop new starts only: an admitted session is never shed.
    Thresholds, reserves and the windows' figures are measured on the workstation, not modeled: each
    is an option with a default, a placeholder until it is measured (memory `full`'s is, F-273).
  - **The queue** is bounded per class and in memory (decided before F-725, whose durable job
    queue replaces it, "The job queue" below): a restart loses it, and a
    requester told `queued` asks again under its request id, which answers its lease if the
    grant was written before the restart. A queued request is refused at its deadline.
  - **A queued start that does not wait** (F-170; `Delegate.tla`'s `Queued`, `StartTold`,
    `StartToldOnce`, `StartNoticed`). `start_delegate` with `wait: false`, an agent's default
    on the tool (an agent that waits for a seat does no other work meanwhile), answers a queued
    lease at once with `{:ok, %{delegate: name, queued: position}}` and goes on. That answer,
    and a start's `waiting: until` at a usage limit, comes before the delegate has a row in
    `Sessions`, which is written only once the lease is granted (F-331): a `put_meta` on it is
    refused `no_session` until then. An app that tags a delegate passes the start's own
    `meta`, which the row takes when it is written, or waits for the start's notice. The operator's
    start waits by default (`Operator.start_delegate/7`'s `wait:`). The parent is owed the
    start's outcome, a mark on the delegate's row (`tell`) written before the answer, so a
    restart keeps it. Once the start has an outcome, started or refused with its reason and the
    time to ask again, `Delegates` tells the parent once, as a notice stored in `Mailbox` under
    a key of the row's own (`start:<host>:<id>:<created>`), then clears the mark: a restart
    between the two stores nothing twice (`Break_Delegate_StartNoKey`), and a mark kept in
    memory only would leave the parent never told (`Break_Delegate_StartOwedInMemory`).
  - **A queued start survives a restart** (F-646, `StartQueue.tla`). While its lease is
    queued, a start's row keeps the start's request (`start`: its parent, project, options,
    brief, kind, metadata and the account it asked on), whether its caller waits or not. The
    request is cleared just before `Sessions` is called, so a `starting` row that still keeps
    one never had its call made. Before its first settle, `Delegates` takes up each such row: it
    asks the lease again under the row's own request id and holder, with `first`, the row's
    first ask, so it keeps its place among its module's requests whether the `Scheduler` still
    holds its entry or refused it `caller_gone` at the restart (`KeepsPlace`,
    `Break_StartQueue_NewPlace`). Its caller is gone, so the row marks its parent owed the
    outcome. A lease granted before the restart is answered again under the same id, and the
    start goes on. Before F-646 such a row was refused `interrupted` at its deadline, its work
    lost (`NotLost`, `Break_StartQueue_RestartForgets`). A restart between the clear and the
    call of `Sessions` still loses the start, which settles `interrupted` and is told.
  - **A start survives a busy store** (F-757, `StartQueue.tla`). Four places lost one before:
    - `Sessions`' first write of a start met the store's write lock. It made nothing and
      answered `store_busy`, which `Delegates` read as unknown: the row waited for its deadline
      and was refused `interrupted`, with no line in the log. The task that made the call now
      makes it again, under the lease the row holds and until the last moment `Sessions` takes
      the call, with a warning for each try. Past it the start is refused `store_busy`
      (`Break_StartQueue_BusyUnknown`).
    - A step of `Delegates` that met a busy store put its memory back to before the step, and
      with it the wait of a start the step had just queued. A settle now takes up a `starting`
      row that keeps its request and has no wait, as a start of `Delegates` does
      (`Break_StartQueue_NoReask`). Each answer served within a settle, and each row of the idle
      pass, is a step of its own.
    - A lease's or a call's answer that met a busy store outside a settle ended `Delegates`, and
      with it every call of `Sessions` under way. The answer is now put back in its mailbox.
    - The own start of `Delegates` met one and ended it (F-940, `StaysUp`,
      `Break_StartQueue_EndOnBusy`). That step is now owed ("A start waits on nothing"). A start
      asked meanwhile writes no second row (`Break_StartQueue_CallBeforeReady`).

    A refusal at the deadline keeps what the call last answered ("interrupted; its call last
    answered …"), and one log line says when a waiting start got its lease.
  - **The end.** The lease lasts as long as its work. The `Scheduler` asks the owner of the
    work's row whether the work ended, which the owner answers by the row and its
    `Holder.Process` record (`Delegates.Work` for a delegate's row: live while it may still
    start, run or be resumed; ended once refused or done and its agent row free, which the
    row's status alone does not say; `Delegate.tla`'s `WorkEndedIsFree`, F-164; a start that
    reaches `Sessions` after its caller's deadline makes nothing, F-166); a row still starting
    is live until its owner settles it. **A finished delegate frees its seat** (decided,
    F-301; `Delegate.tla`'s `seat`): its lease ends when its turn ends with its report
    delivered, not when its agent row is free. Once its process idles in an ended turn, waiting
    on no person, with no row to it in `Mailbox`, `Delegates` writes its row's seat `closing`
    (a closed gate: `Mailbox` marks no row to a delegate whose seat is not held, read in the
    step that marks), reads again, and writes `free`, which `Delegates.Work` answers ended; else
    held again. A row to it stored after its last ask writes `asking`, then asks for a lease
    under a request id of that ask, queued or granted like a start's; granted, the seat is held
    and the row goes in; refused, the seat stays free, the row waits for a later one, and the
    parent is told once. A running, starting or waiting delegate holds its seat, and a main
    session is never finished, so its lease is as before. Not checked: a turn the delegate's own
    background command starts, and a person's turn in an interactive one
    (`NoTurnWithoutGrant` covers the turns a row starts). While it runs it monitors each lease it holds
    and asks at each cue of the owner's rows; one check answers every cue queued before it,
    since it asks each owner afresh (F-299); after a restart it asks about every unreleased
    row, releases it if the work ended and monitors it again if not. **A check skips a pass that
    would decide the same** (F-941, `PassSkip.tla`, `Scheduler.Mark`). A pass of the queue is a
    function of one value: the facts read, each table once for all the requests that wait, and
    the process's own facts, named in one place. The value a pass decided by is its mark. A
    check reads the facts afresh, so a cue that was lost costs only the time to the next check,
    and passes only when they differ from the mark (`OwnUnnamed`, `MarkIsLater`) or a time in
    it has come (`EdgeUnnamed`). Such a time is a beat going late, a quiet window's start or
    end, a request's age, a wait for a faster host or a whole run's turn, and one timer runs to
    the first. A check that wrote something itself reads again before its pass (`OldReading`).
    No mark is kept from a busy store or a read with no answer (`BusyMarks`), nor where the
    answer drifts with the time: a lease past its estimate, or requests ahead of one held back
    for a faster host. Every `heal:` (30 s by default) one check passes whatever it read. What
    that changes is logged, since it names a fact or a time the mark forgot. **Each kind of owner
    is asked once a check** (F-944, `OwnersAsked.tla`): for all the keys of its leases, in at most
    three reads however many they are. A kind that holds no lease is not asked. A key the answer
    leaves out is unknown, never ended (`LeftOutIsEnded`). An owner whose file is busy leaves all
    its leases as they are, and the other kinds are asked all the same (`BusyStopsAll`). This holds
    for every kind: a busy file is no failed read, so it never counts toward `unknown_bound`
    (F-957). When the
    `Scheduler`'s own store turns busy at an act, the answers left are dropped, since a key may
    hold another lease by the next check (`KeepsAnswers`). In each of these cases the check keeps
    no mark (`SilentMarks`). A kind that is slow holds up the next ones by its own bound once,
    not once for each lease. **The sweep** (decided,
    F-442; `Schedule.tla`'s `HolderGoneReleased`): that check runs at start and on the
    `Scheduler`'s `interval`, over every unreleased row (the rows, not the leases in memory, so
    a lease whose monitor a busy store's rollback dropped is read too: F-706, the Break
    `SweepInMemory`), so a holder that died with no cue is
    read gone there: a run's pid with its start time on its own host, so a reused pid is
    another program's, and a job's end read on its host. An owner answers unknown while it
    cannot read the work (`ps` failing or over its bound under load), and may for ever once the
    work ended. Only such a failed read counts: a fixed answer, as a key of another host after
    its name changed in the config, stays so while the work runs, so it decides nothing and is
    logged once per lease. So the lease row keeps the time of the first of an unbroken line of
    failed reads about its holder (`unknown_since`): a `live` answer ends the line, and a restart,
    as at every deploy, keeps it. An unknown answer `unknown_bound` (per instance) after the
    line's first counts the holder gone, and the lease is released `holder_gone`. A live run is
    never released so while its owner reads it once within the bound, since each `live` answer
    starts the bound again; the bound is set past the longest an owner stays unable to read
    live work (the model's `Outage`; its Break `LongOutage` shows a live run's lease released
    when it is not). On its own host a run's owner reads `/proc` before `ps`, with no program
    run: a pid not there is ended, and a start there that is the recorded one is live; any
    other start is left to `ps`. A run's request with a pid that no host of its kind gives is
    refused (over 99,999 on macOS, 4,194,304 on Linux), and a stored one is never asked of `ps`,
    which can fail for all its pids over one such (F-957). So load turns neither a gone local run nor a live one into
    unknown, and for local runs `Outage` is the time a `/proc` read fails, not `ps`'s; the
    assumption then bears on a reused pid that `ps` cannot read, on another host's runs and on
    jobs, whose ends are read there. Both
    release by `UPDATE … WHERE id = ? AND
    released_at IS NULL`, so exactly one succeeds. A resource the lease guards (a heavy slot's
    script, a lock file) carries the lease id and refuses a holder whose id is not current.
    The first is a heavy run's slot (F-139): `Jobs` writes the lease id beside the job on its
    host before it sends the start; the job's wrapper takes that fence (`mkdir`) before it
    runs anything and runs only with its own id, and a start whose reply was cut is settled as
    never run only once `Jobs` took the fence itself. So a start that lands after its lease was
    released runs nothing, which `Copy.tla` had assumed never happens. The wrapper takes the
    fence as a directory and `Jobs` as a file, each only where nothing is, so the fence says
    whose it is. The first read that takes the fence ends the job as refused,
    `{:start, :not_held}`. Its answer may be cut on a loaded host; asked again, it finds its
    own file and refuses the same, so the job is never `lost` (F-922).
  - **Jobs and landings** (F-139). A job asks in the class its caller names: a landing's
    gates, a delegate's suite, or a heavy run (the default); its row, written `asked` first, is
    the holder. A landing's job asks for every resource the landing needs in one request, the
    app's declaration: in the example a heavy slot and its project's landing lock
    (`land:<project>`, capacity one), so it is one gang lease. The app names the class in its
    `Jobs.run/6` (`CodingAgentFramework.job_units/3`); an agent's heavy command takes its class
    from the app's list of heavy commands (F-171). The class of a landing comes from the app's
    list, never from the asker alone (F-315): a wrapper that asks `landing` is granted it only
    when its command matches an entry of class `:landing` there (the first match deciding, as
    the rewrite reads it), and is refused `landing_unlisted` otherwise, before any request, so
    no agent jumps delegates or passes `high` pressure by typing the class. A run no agent asks
    for (the app's lander) takes its project, and so its landing lock, from its folder, the
    same `Runs.folder/2` answer that places it on another host; a folder the framework does not
    know refuses a landing with the folder's reason. A refused job's row says why and when to
    retry, under a new job id.
  - **Slots per host** (F-292, `HostSlots.tla`). A pool entry's run takes no slot: its lease
    is the pool's grant, by its needs against the host's beat (F-388, `Pool.tla`, "The pool"
    under "A lease"). A resource is declared by its name, the
    workstation's or of no host (a seat, a lock), or for another host as `{name, host}`
    (`{"slot", "mac"} => 2`); a name declared for any host is per host, and its plain name is
    the workstation's. A request names its host, `where: %{host: name}`, absent for the
    `Scheduler`'s own: `Jobs` names its job's, `Runs.Plug` its own. On another host it takes
    that host's capacity unit of each per-host resource it names and the shared ones as they are (a
    landing there takes that host's slot and its project's one lock), and is refused at once
    `{:unknown_resource, {name, host}}` when the host has no such resource and `{:unknown_host,
    host}` when it would take nothing of the host's, so it never falls back on the
    workstation's slot. A row names that host's capacity units `"<name>@<host>"`. A host's slots are
    independent: its grants, holds and queue never wait on another host's. The pressure check covers
    only the workstation's requests; another host's runs are taken as unpressured and bounded
    by their slots alone (decided, F-292: the smaller rule; reading another host's pressure
    over ssh would put an ssh on every sample, and the static slot count is how a macOS host's
    heavy runs are bounded already). A host away refuses a job at its placement, before any
    request, so it never queues and never holds a slot. A pool host (below) takes no such
    request: one that names it is refused `{:pool_host, name}`, so the slots and the pool never
    count one host twice (decided, F-370; `Pool.tla`'s shape "named" checks it, F-623), until
    F-376 removes the slots.
  - **A slot a long run cannot take** (decided, F-438, `ShortSlot.tla`). Full-suite runs of
    seven hours held every heavy slot while a 13-minute landing suite was refused at its
    one-hour deadline. The `Scheduler`'s `short:` option (the config's `parts.scheduler.short`,
    per instance, none by default), `%{resource: "slot", reserve: 1, under: 1_800_000}`, keeps
    `reserve` capacity units of this host's `resource` for short runs. A request that takes it is
    estimated when it is received, and again before each grant while it waits taken as short:
    the times of its history `key:` (the heavy entry's, F-369; `Runs.Plug` and `Jobs` pass it)
    on this host, the median of the last 20 and never under the newest; its own declared
    `bound:` (ms) when larger or when the key has no times, so a bound never hides an overrun;
    else none, which is long. The times are the `Scheduler`'s own leases of that key, from the
    grant to a release by the holder's end (not the reclaimer's after a restart, nor
    `host_lost`), since a run on this host through the wrapper has no `run_history` row. A
    short run takes any free capacity unit; a long run one only while the long runs' leases hold
    fewer than the capacity less `reserve`. A waiting long request of a higher class holds no kept
    capacity unit while the long runs' share is full: it could not take it. A kept capacity unit
    stays free while only long runs wait: that is the rule's price. On
    the measured mix (three slots, runs of 6.5 to 7.6 hours and of 13 minutes), long runs go
    two at a time instead of three, so a third long run waits for one of the two to end, up to
    a third less long-run throughput while long runs queue, and nothing while they do not; a
    short run waits at most for another short run instead of hours. A run past its estimate
    is never ended: its lease's release writes `overrun`, the ms past it, and while it still
    runs past its estimate its time so far is one of its key's times, so the key's next ask
    and its queued short ones read it. A key wrongly taken as short holds the kept capacity unit at
    most once in a row before it is long; it is short again only once its newest time is. The
    overrunning run itself counts as short for as long as it runs.
  - **A slot kept for landings** (F-672, `Schedule.tla`'s shapes `Reserve` and `ReserveTurn`;
    built by F-676, `Scheduler.Reserve`). Local heavy runs, landings and pool grants on the
    workstation (F-619) share its slots. A waiting landing holds the next free slot, but only from grants asked
    after it, so heavy runs and pool grants asked earlier can hold every slot, and the landing
    waits for one of them to end. The config's `parts.scheduler.landing_reserve`, per instance
    and none by default, is `%{resource: "slot", reserve: 1}`: the `short:` shape without
    `under`. It keeps `reserve` units of this host's `resource` for the landing class.
    - **The rule** (`KeepsReserve`, `ReserveKept`). A grant of any other class takes a unit only
      while that class's leases, with it, hold no more than the capacity less `reserve`. A pool
      grant on the workstation is checked the same way as a local heavy run. The code checks
      it as `short:` is checked: one more resource, `{:not_landing, resource}`, with that smaller
      capacity, named by every non-landing request beside the resource itself. `Table.held/2`
      counts it by each lease's class. Out of shape, or with `reserve` at or over the capacity,
      the `Scheduler` stops `{:bad, :landing_reserve}`, so a workstation with one slot cannot
      keep one. As with `short:`, a waiting request of any other class holds no unit of the
      resource while the other classes' share is full: it could not take one. So the heavy run
      with the turn never holds a kept unit from a landing (F-676, `HigherNeed`, shape
      `ReserveMain`: a main session that takes a slot waits beside a heavy run's lease. Break
      `HoldsFullShare`, where it holds the slot anyway, fails `LandingFindsSlot`).
    - **What a landing gets** (`LandingFindsSlot`). A landing that asks while the landings'
      leases hold fewer than `reserve` units is granted at once, after any main session that
      can be granted now: that grant leaves the kept units. Else it waits for a landing to
      end or for a slot any class could take, and it holds that slot as before.
    - **With the turn** (F-668). A landing that fits in the kept units takes no unit a heavy
      run could take. So a heavy run's turn holds it back from none, and its grant counts in
      no heavy run's streak. The streak is read from the rows at a start (F-675), so such a
      lease's row is marked `in_reserve`, and `Table.landings/3` skips it. Any other landing
      counts and is held back as before. `HeavyServed`,
      `LandingFirst` and `TurnFromHere` hold in both shapes. Breaks: `PoolIgnoresReserve` (a
      pool grant does not read the reserve) fails `ReserveKept`; `TurnHoldsReserve` (the turn
      holds back a landing that fits) fails `LandingFindsSlot`; `KeptPassesTurn` (a kept unit
      turns the turn off) fails `HeavyServed`.
    - **The classes it serves** (F-970, `Schedule.tla`'s `KeptFor`, shapes `ReserveClasses` and
      `ReserveClassesTurn`). An app's lander may hold its project's lock as a landing and ask for
      its test parts as delegates, since as landings they would wait for that lock. With `classes:
      [:landing, :delegate]` in the option the kept units serve delegates too: a served lease
      counts in no share of the others (`Reserve.served/1`, read by the check and by
      `Table.units/3`). Left out, it is `[:landing]`, and nothing changes. A waiting landing still
      goes before a delegate. Only a landing is held by a turn or counts in a streak, so `kept?/3`
      is still asked of landings alone. A heavy run with the turn holds no unit while its share is
      full, so a served delegate that fits is granted beside it. `:landing` must be named, each
      class once, and by `lease` and `job_lease` a class outside them takes the resource, else the
      config is refused `{:bad, :parts, {:scheduler, :landing_reserve}}`. Breaks: `KeptForAny`
      fails `ReserveKept`; `KeptForLanding` and `TurnHoldsServed` fail `LandingFindsSlot`.
    - **With `short:`** on the same resource (F-680, `Schedule.tla`'s shapes `Reserves` and
      `ReservesLand`: three slots, one kept for short runs and one for landings). The two
      reserves are separate units, so neither takes the other's guarantee. A request may not
      use a reserve it is not for: the short units are for short runs of any class, and the
      landing units are for landings, short or long. For each set of reserves a request may
      not use, the leases that may not use them, with it, leave all of those units
      (`KeepsReserve`). That is three checks: long runs, landings among them, leave
      `short.reserve` (`{:long, r}`, as now); non-landing runs leave `landing_reserve`
      (`{:not_landing, r}`, as now); and long non-landing runs leave both
      (`{:long_not_landing, r}`, at the capacity less both). A short landing names none of
      the three and uses any free unit. With the three checks the leases always fit on the
      units with the short units holding only short runs and the landing units only landings
      (`ReservesApart`). So a short run that asks while the short runs' leases hold fewer than
      `short.reserve` is granted at once (`ShortFindsSlot`), and a landing that asks while the
      landings' leases hold fewer than `landing_reserve` is too (`LandingFindsSlot`).
      - **The configuration.** `short.reserve` plus `landing_reserve` must be under the
        capacity, so a long non-landing run has at least one unit (`RoomLeft`,
        `OthersFindSlot`). Each option is checked alone first, as now; then the sum. A sum at
        or over the capacity stops the `Scheduler` `{:bad, :landing_reserve}`, and the config
        refuses it `{:bad, :parts, {:scheduler, :landing_reserve}}`.
      - **The hold.** A waiting request holds no unit of the resource while any of its shares
        is full: it could not take one (`HigherNeed`). So a long landing beside a full long
        runs' share holds no short unit, and a short heavy run may take that unit past it
        (`LandingFirst` reads only a landing that may take a free unit).
      - **The streak.** A landing is in the landing units when the landings' leases, with it,
        hold no more than `landing_reserve`, short or long (`kept?/3` and the row's
        `in_reserve`, unchanged). Such a grant passes no heavy run. Any other landing grant,
        a short one in a short unit among them, counts in the streak. Any heavy run's grant,
        short or long, ends every streak, as now. `HeavyServed`, `LandingFirst` and
        `TurnFromHere` hold in both shapes.
      - **Breaks.** `TwoChecks` (no `{:long_not_landing, r}`): two long heavy runs on three
        slots leave one unit that both rules keep, and a short heavy run waits for a long run
        (`ShortFindsSlot`). `LandingTakesShort` (a long landing does not read `{:long, r}`):
        beside a long heavy run and a landing in the kept unit, a second long landing takes
        the short unit (`ReservesApart`). `NoRoomCheck` (two slots, both kept): a long heavy
        run never finds a unit (`OthersFindSlot`).
      - **The price.** Long heavy runs and long pool grants here get the capacity less
        both reserves: one at a time on three slots.
      - **Built** (F-741, `Scheduler.Reserve`). `Reserve.capacity/3` adds `{:long_not_landing,
        r}` when `short:` keeps units of the same resource, and `Reserve.check/3` names it for a
        request whose check names `{:long, r}` and whose class is not landing. `Table.held/2`
        counts it by each lease's `short` and class. The config checks the sum against the
        declared `resources` (the default's two slots leave none).
      - **A pool grant on the workstation** (F-747, shape `ReservesPool`) is estimated by its
        history `key:` as a local heavy run is (`Short.estimate/3`, the key's times on this
        host), when the workstation is checked as its member. A short one may take the short
        units; one with no estimate is long. Its lease keeps the estimate, so the shares count
        it as a local lease. A remote member keeps no short share. Breaks: `PoolAlwaysLong`
        fails `ShortFindsSlot`, `NoEstimateShort` fails `ReservesApart`.
  - **The pool** (F-370, `Pool.tla`'s `Grant`). A run granted a pool host runs there as `caf`, as
    its entry reaches it ("Hosts", F-380), and its placement there reads the host's programs and
    locale from what the module publishes under `/etc/caf-host`, one ssh, nothing probed
    (F-375). A request `where: :pool` carries its run's
    `needs:` (F-369's shape) and its history `key:`, and no capacity unit of a host's (its
    capacity units, if any, are shared ones, such as a landing's lock). `Runs.Plug` asks with
    the app's `pool_units:`, the tree's `pool_units/3`: a job's units less its class's
    `job_lease`, which is a host's room. So a grant on a remote member holds no workstation
    slot, and a tree whose slots are per host grants the request (F-623, `Pool.tla`'s
    `WsUnitsOwn`). The grant comes first and
    the placement after it, on the host the grant chose: the `Scheduler` reads the pool hosts'
    beat rows on a connection of its own (only a fresh beat, before its `late_at`), then one
    transaction reads the unreleased leases, ranks the hosts by `Pool.Place.rank/3` with the
    key's history and each host's labels from the config (F-613), and
    writes the lease on the first with its `host` and `needs`; its id is the fence the job's
    result is later written under. Room is counted both ways the model asks: by the leases
    against what the host has (granted and not yet running included, lost ones included) and
    by the beat's measure less what was granted since that beat. On a host whose entry names
    `runs:` the measured cores bar nothing and only order (F-902, `MeasureOnlyOrders`): its
    limit and its veto hold it. On Linux the measured free
    memory is already the lesser of the host's and its `caf` slice's room (`Hosts.Measure`).
    With no host that takes it, the request waits in the queue like any other and is refused
    `deadline` at its class's `max_wait`. A request may also leave a free host for a faster one
    that is only full (F-904, `Pool.Faster`): its key has history on both, and it is expected to
    end sooner there, its wait counted. The wait comes from the leases' expected ends, each the
    median of its key's times there that it has not outlasted, and from the requests ahead. The
    free host's reason is then `{:slower, faster_host, until_ms}`. It is held back at most the
    difference of its two times, from the first pass that held it back, and it holds up no
    other request. The workstation is passed over so too, never waited for: its times are the
    `Scheduler`'s own leases of the key there, which the ranking reads as well.
    **A whole run gets its turn** (F-969, `Pool.Turn`). A `whole` run needs a host with no lease,
    and runs that ask later may overlap on every host for ever. So once it has waited the pool's
    `whole_after` ms since its first ask (30 minutes by default), one host is kept for it. Every
    other request finds that host out, `{:kept, request_id}`, and the whole run's own reason
    there is `{:full, :kept}`. Both waiting lines say so. One host is kept for one request in
    the whole pool: the oldest past the bound that has a host. Nothing is stored. Each pass and
    each grant works it out from the queue, the leases and the clock, so it ends with the
    request. A restart loses it until the caller asks again with its first ask's time, and
    others may be granted the host until then. The host is one out for its room alone, and of
    these the one whose newest grant is oldest, its lease released or not. It is not the one
    expected to end first: estimates move, so the choice could go back and forth while each
    host is filled again. A kept host gets no newer grant and the others only newer ones, so
    the choice stays. A host that is held, vetoed, quiet, away or late is passed over. So is one
    with no lease for 10 minutes that is still full by its measure, as its load is not the
    pool's. A landing still goes to the kept host. So the wait is at most the bound, the longest run there and the
    landings granted meanwhile. It has no limit under landings without end, and a host that
    goes out, or a restart, starts all but the bound again. The workstation is never kept.
    **Pressure is per host**: a pool grant is vetoed by
    its host's beat (its PSI or memory level, or a revision behind), never by the
    workstation's pressure, which the pressure check reads only for requests on the workstation, as
    before. A lease on a pool host whose beat expired is marked `lost_at` and keeps its room: its
    job may still run there. Its holder's end, read as for any lease, releases it; a host that
    stays expired for the pool's `lost` bound (one hour by default, a placeholder that must
    pass every job's own timeout, since a job's wrapper ends it on its host) has its leases
    released `host_lost` (`Pool.tla`'s `Gone` and `ReleaseLost`, rule `RunningKeepsLease`).
    The mark is cleared at the host's next good beat (F-913, `LostJob.tla`'s `Clear`). A job
    whose host answers its reads stays followed under a marked lease.
    **A pool job asks its own lease** (F-387, `RemotePlace.tla`'s `PoolSpec`): `Jobs.run/6`'s
    `lease: %{where: :pool, needs:, key:, class:, module:, units:}`. Its row is written `asked`
    with no host, and the grant's host is written on it with the lease, in the one step that
    compares against the run's end. The placement then runs on that host; one refused there
    (the host away, or its copy busy there with `alone`) sent nothing: the row is `refused`,
    the lease released, and the call answers `{:refused, {:placement, reason}}` so its caller
    asks again. **A host found away is not granted again before it beats** (F-394, `Pool.tla`'s
    `away` and `AwayOncePerBeat`): a host whose sshd stopped keeps a fresh beat until its next
    beat fails, so before it answers `host_away` the job marks the host away to the grant
    (`Scheduler.away/3`, by its lease id; no ssh), and the grant passes the host over until a
    beat of it written after the mark, as it passes a late one. A run asked again goes to
    another host, or waits for that beat; a refusal for its copy busy marks nothing. The mark
    is in the `Scheduler`'s memory: a restart forgets it, and the host is granted at most once
    more before its next beat. **An operator can hold a pool host** (F-465, `Pool.tla`'s `Hold`,
    `NoGrantWhileHeld`): a beat vetoes a host only for its revision or its own pressure, so the
    operator, whose own machine may be a pool host, has `Scheduler.hold_host/4` and
    `release_host/3`, through the operator's MCP tools of the same names (operator-only, as a
    forced stop is). A held host gets no new grant of any class until it is released. Any host
    the `Scheduler` leases for may be held (F-624): a pool host, the workstation, and a host a
    `{name, host}` resource names; the host order reads the holds too ("hosts in order" under
    "Runs"), and a request that names its host is still granted, since the hold keeps a host
    order off it, not this host's own local runs. `end: true` is a remote pool host's alone,
    `{:no_end, host}` elsewhere: only a pool grant writes its lease's host. The hold
    is a `host_holds` row with its `why` and `since`, which the grant reads in its own
    transaction, so a restart keeps it; `Scheduler.held_hosts/2` is the hosts' view's read.
    Work already granted there goes on, unless the hold asks `end: true`: then each unreleased
    lease on the host is marked (`end_asked`), and a pool job reads its lease at each slice of
    its wait, so within one `lease_read` its job is ended on its host as `Jobs.cancel/2` ends
    one, its call answers `{:unknown, {:held, fence}}`, and a heavy command's wrapper ends
    `ended unknown lost held` (69), not asked again. A job whose call is gone (its waiter
    ended, or a restart cut it) has its row owed, and each settle of that row reads its lease:
    marked, the job is ended the same way. A job marked before its start is not started: its
    lease is read once more just before, and its placement is refused `held`, so the run asks
    the pool again. The lease is released once that end is read, as any (`RunningKeepsLease`).
    **A held host drains** (F-716, `Pool.tla`'s `Drained`, `DrainedIsIdle`): to power a remote
    pool host off, the operator holds it and waits until it is drained. `held_hosts/2` gives
    each held pool host its `state`, `:draining` with `open`, the count of its unreleased
    leases, or `:drained` with none; `notify` is told `drained: host` once, at the release of
    its last lease, or at the hold when it had none. No grant goes to a held pool host, so a
    drained host stays drained until its release. Any other held host takes the requests that
    name it, so its `state` is nil. The MCP `hold_host` answers the host's drain with the hold,
    so the operator asks it again to read it. A held host that no longer answers, as one
    powered off, holds nothing for ever: every read of it is bounded, its waiters are told
    `{:unknown, {:lost, fence}}` once its beat expires, and its leases are released
    `host_lost` past the pool's `lost` bound, as any host gone; then it is drained.
    **A member may have a quiet window** (F-621, `HostQuiet.tla`'s `NoGrantClosed`,
    `WindowKeepsWork`, `WakeAfterWindow`): a pool host's entry, or the workstation's as a member,
    names windows of local time, `quiet: [%{from: "00:00", to: "08:30", tz: "Area/City"}]`, a
    window from `from` up to `to`, crossing midnight when `from` is later. Inside one the member
    is passed over by every grant, as a held host is (the `Scheduler`'s `pool: [quiet: ...]`,
    `Pool.Quiet`), and `held_hosts/2` lists it with `why: :quiet`. The grant reads the window
    from the `Scheduler`'s own `clock:`, and keeps no state of it. Work already granted there
    goes on: the owner asked for no new runs, not for runs to end. No cue marks a window's
    end, so a request waiting only on it is granted by the pass's own timer (F-941), or at the
    first `interval:` tick after it at the latest, and a pool with a quiet window and no `interval:` stops the `Scheduler` at its start
    (`{:bad, :quiet, {name, :no_interval}}`). The library takes no zone data: the zone is
    resolved by the `time_zone_database:` module its caller passes the pool, per instance and
    never as `Calendar`'s global one, and with none only `Etc/UTC` resolves (`{:bad, :quiet,
    {name, :no_tz_database}}`). The tree passes `Tz.TimeZoneDatabase`, from the `tz` package
    in `caf_surface` alone, and `Config` checks each window's zone against it at the start. A
    host order does not read the window yet; F-624 adds it, with the operator's hold.
    **A request no member can take before its deadline is refused at once** (F-635,
    `Pool.tla`'s shape "member", `AskedInTime`, `NoSilentWait`, `NoMemberOnlyNoneInTime`): at
    its ask and at each pass of the queue while it waits, `{:refused, {:no_member, reasons}}`,
    and its row's `reason` holds the same. `reasons` names each member with why it cannot take
    the run, from the one filter the ranking uses (`Pool.Place.why_not/2`): `{:lacks, what}`,
    `{:held, why}`, `{:quiet, until_ms}`, `:no_beat`, `:busy` (a lease of the run's copy is
    there), `{:vetoed, veto}` (a revision veto), `{:pressure, veto}` or `:full`. A pool with no
    member refuses `{:no_member, []}`. The deadline is the caller's `wait` or the class's
    `max_wait`, whichever ends first. **The rule** (`Pool.Place.final?/2`): with a deadline, a
    member cannot take the run in time when it lacks a need, has a revision veto, is held, or
    is in a window that opens after the deadline. Without one, only what no time clears counts:
    a lack or a revision veto, since a hold ends by a person and a window by time. A member only
    full, busy, under pressure, quiet until before the deadline, or with no fresh beat keeps the
    request waiting: a missing beat is transient, and the next beat, the app's start or a
    `Scheduler` restart brings it back, so a run whose host was found away still waits for its
    next beat (F-394). The queued answer's `members` lists every reason
    (`Scheduler.Pool.line/1`: `host_b quiet until 07:30Z; ws full`). Every request has a
    deadline today, since `max_wait` is always a number. A request with `now: true` (F-894)
    never waits: it is granted in the step that reads it, or refused `no_member` for any reason,
    `:others_first` for a member that only the requests asked before it keep it from.
    **A run is not granted a host where its older job still holds
    the copy** (F-399, `Pool.tla`'s `NoGrantBesideOwn`): the request carries the job's `run:`,
    written on its lease, and the grant passes over a host where an unreleased lease of the same
    run is (a lost one, its job not yet read ended), since one job per copy would refuse the
    placement `copy_busy` at once, a row and a lease for every ask again. The grant reads the
    leases it already reads, so no ssh and no mark: the host takes the run again once that lease
    is released, and with no other host the ask waits; with no newer grant, the old job's end is
    then the run's, so that grant is refused `run_ended`. **Nor is a run granted a host where
    another job holds its copy** (F-400, F-402): every pool job carries its copy (`copy:`, its
    project and name), written on its lease, and whether it is `alone:`; the grant passes a job
    alone over a host where an unreleased lease of the same copy is, alone or not, as one job
    per copy refuses only a job alone. A run that takes a numbered copy names none in its ask and
    is not `alone:` there (F-923), so two runs of one worktree may be granted one host at once.
    The run's check stays beside the copy's, for a run not alone and for a lease written before
    F-400, which names no copy. The placement's own `copy_busy` check stays too: the one case
    the grant does not see is a lease released `host_lost` past the bound while its row is still
    open, its end not yet read. A refusal behind such an owed row settles the owed rows at
    once (F-403), so that case costs about one refused row, not one per ask until `Jobs`' next
    tick or cue. A pool job's host that stops answering does not end its call: its lease is read
    until it is marked lost (`{:unknown, {:lost, fence}}`, the row owed) or the host answers,
    so a pool app gives the `Scheduler` an `interval:`, the most the lost mark lags the expiry.
    A job whose start bound and timeout pass the pool's `lost` is refused `too_long_for_pool`
    before any row. Runs.Plug asks for it from F-388; until then nothing asks `where: :pool`.
    **A result is fenced** (F-371, `Pool.tla`'s `Read` and `ResultIsNewest`, `RemoteRun.tla`'s
    `RemoteRun_Regrant`): a run granted again is a new job of the same run (`Jobs.run/6`'s
    `run:`) under a newer lease, and each job's row keeps its lease id. A job's end, and the
    fetch after it, are the run's only while its fence is the greatest of its run's jobs sent (a
    grant with nothing sent does not count, F-913; one on the workstation does);
    under an older one the end is the row's own, `stale`, its lease still released, its call
    answered `{:unknown, {:stale, fence}}` with nothing fetched, and an owed one is not handed
    on. A grant is written on its row, and its job sent, only while the run holds no end, else
    refused `run_ended`. Each compare is one step in `Jobs`' process, so no job follows the run's
    end, and a late end under the current fence (its caller gone, the run queued again, or its
    new request refused at its deadline) is the run's, handed to `on_late_end` as any late end.
    **A lost job that comes back** (F-913, `LostJob.tla`). A lost job may run on, and holds its
    lease, so the run's new request may wait for a unit that only this job holds. While the new
    job is not sent, its caller may take it back (`Jobs.withdraw/2`) and wait for the older
    one again (`Jobs.await/3`): its end is the run's, with its fetch. The withdrawal and the
    send are each one step in `Jobs`' process, so the first wins. The step that writes the send
    asks each older job of the run to stop, in one transaction; it is stopped once its host
    answers. `Runs.Remote` reads the lost job on its host at each tick while the new one is not
    sent (`Jobs.settle/2`). Read running or ended, it is followed again: `caf-run: following
    <job> on <host> again`, its log from where it stopped, then its files and its exit. A job
    that is gone with no end is not gone back to: its row reads `lost`, and nothing of it runs
    (F-921). That row is no end of the run while the new job is not sent (F-920): it stays owed,
    `Jobs.result/2` answers `none`, and the new job goes on, on any host. The step that writes
    the send makes it stale. When the new job is never sent, the row is handed on as the run's
    end, and the run ends `lost`, exit 69. While the lost job's lease holds a unit the new request waits for, each wait line
    ends with `; the run's own lost job <job> on <host> holds <unit>`. After a restart
    `Runs.Follow` reads the last job sent, whatever request its row names.
    **A job whose wrapper died alone** (F-921, `LostJob.tla`'s `Orphan`). A command that ignores
    the terminal's hang-up runs on when only its wrapper is killed. Such a job reads `running`
    and holds its lease while any process of its group runs. The group is the job's own while it
    has no leader and the host has not booted since the job was held; the record names that boot.
    A cancel ends the group with TERM, then KILL. Its timer died with the wrapper, so past the
    row's deadline and 5 s the settle ends the group the same way, and the row reads `timedout`.
    A record with no boot, written before F-921, is read by its process and socket alone.
  - **The workstation as a pool member** (F-619, `Pool.tla`'s shape "ws", `GrantWs`,
    `WsRoomHolds`, `LandingNotPassed`). The config's workstation entry may say `pool: true`, with
    `has:` labels (`Config`'s `workstation_pool`), beside at least one pool host. The grant then
    ranks the workstation with the pool hosts by `Pool.Place.rank/3`, by the same history and
    labels, and the config's labels and one-host checks (F-613, F-618) count it as a member;
    its facts are this machine's, read once at the start. Its room is not a beat's: a
    grant there takes the units of a local heavy run (`job_lease.heavy`), in the grant's one
    transaction, from the same ledger as every local lease, beside the units a waiting request
    of a higher class holds. So a local heavy lease and a pool grant never pass its capacity
    together, and a landing queued on it is never passed by a pool grant asked after it: the
    hold that keeps a landing ahead of a local heavy run keeps it ahead of the pool too. It has
    no beat and is never marked lost; its veto is the workstation's pressure check, for the
    request's class. Only a request that names `local:`, its wrapper's holder, may be granted
    it: `Runs.Remote` asks so, the lease is written under that holder, `Jobs.run/6` ends the
    job's row `refused` `local` (it took the run's fence) and answers `{:ok, %{local: lease}}`,
    and the wrapper reads `granted <lease id>` and runs the command in its own worktree. Nothing
    is synced, copied or forwarded, and no ssh is made. The operator's hold of the workstation
    keeps every pool grant off it, as a hold keeps one off a remote member (F-624,
    `RemotePlace.tla`'s `PoolGrantWs`).
  - **A whole run on the workstation** (F-959, `Pool.tla`'s shape "wswhole", `WsWholeAlone`,
    `WsIsLast`). It takes every slot, not one, those kept for landings (F-672) and for short
    runs (F-438) too. So it starts only while no lease holds a slot, a pool run's, a build's or a
    landing's, and nothing that needs one starts beside it. A lease that takes no slot (a
    light run, a session) neither bars it nor waits for it, so such work may go on beside it. A
    landing already waiting goes first. **The price**: a landing asked while the whole run goes
    waits for its end, at most that run's own timeout. So the workstation is a whole run's last
    choice: it goes there only when no remote member can take it now, however fast the
    workstation is, or when its needs name the workstation. While it waits for a faster remote
    host (F-904) it does not go to the workstation either. When it waits there, it holds no slot
    from anyone.
  - **Accounts.** Holding several Claude accounts and moving work between them is allowed
    (decided), so the account is a resource with several entries; a start's account is
    chosen when it is admitted, and `Mover` moves a session later.

## The job queue

Decided (F-725, `JobQueue.tla`). One durable job queue replaces three queues: the `Scheduler`'s
leases for work, the delegate start queue (F-646) and an embedding app's own landing queue.
Each waiting request becomes a row, so a restart loses nothing. The units in "The migration"
below build it, and each deletes, in the same unit, the patches it makes useless. Until a unit
lands, "A lease" above describes what runs for the work that unit moves.

Two root causes go with it:

- **A waiting request lives in a process.** The lease queue is the `Scheduler`'s memory, a
  heavy command's wait is a stream the hooks' listener holds open, and a queued start waits in
  `Delegates`' memory. So a restart gives up the request's place. The patches for it are
  F-340's drain, F-350's ask again, F-412's `retry` with `first`, F-452's taken place, F-646's
  take-up of a kept start, F-668's lander rows, and F-675's streak read from lease rows. Even
  then a landing granted after a restart can pass a heavy run that has not yet asked again
  ("The race after a restart is accepted" above).
- **Leases expire.** A queued request is refused at its class's `max_wait` or at its caller's
  own wait, and then it holds nothing. So a caller that asks again goes to the back. The
  patches for it are F-451's place key, F-607's kept place and its `place_grace` and
  `place_keeps`, and F-653's pool place. A job in the queue has no deadline. It waits while
  its owner lives, however long that is. Its run is bounded instead: every job states its own
  run timeout ("The run timeout" below).

### A job row

A job is one row of the table `job_queue` in the queue's own SQLite file. The name avoids
`Jobs`' table `jobs` (F-725's new-6). The row's columns:

| Column | What it holds |
|---|---|
| `id` | the job's id, written once |
| `module`, `kind`, `key` | who asks, what it is, and the asker's name for it. One live job per `{module, kind, key}` |
| `owner` | the process that waits for the job, read as `Holder.Process` reads one: pid, VM OS pid and start |
| `where` | `%{host: name}`, or `:pool` with the run's `needs:` and history `key:` |
| `class`, `units` | the slot class and the units of it (and of any lock) the job takes, one gang |
| `priority` | from the kind (below) |
| `repeats` | the asker says the job is safe to run again from the start |
| `state`, `reason` | the state below, and why a job failed or was canceled |
| `first` | the time of the first ask, in ms. The queue orders by it, and nothing changes it |
| `fence` | raised by one at each grant. Every write by a worker compares it |
| `host`, `granted_at`, `worker`, `beat_at`, `lost_at`, `end_asked`, `ended_at` | the grant and its claim |
| `timeout` | the run timeout in ms, from the ask. Every job of every kind has one |
| `payload` | what the worker needs: the command, or a start's request |

**States.** Each transition is one write by one part.

| From | To | Written by | When |
|---|---|---|---|
| (none) | `queued` | the ask | a new key. An ask under a live key answers that job and makes the asker its owner |
| `queued` | `granted` | the grant | the job is the head for a free unit on an open host (below) |
| `granted` | `running` | the worker's claim | the fence still matches |
| `granted` | `queued` | the withdraw | no claim within `claim_bound`, or the host's beat expired |
| `running` | `done` | the worker's finish | the work ended, whatever its exit code. A red gate is `done` with its code |
| `running` | `failed` | the worker, at the run timeout | it ended the work: `timeout` |
| `running` | `queued` or `failed` | the sweep or the lost release | the work was read gone (`worker_gone`) or its host lost (`host_lost`). `queued` only when `repeats` |
| `queued`, `granted` | `canceled` | the queue, a cancel | its owner ended (`owner_gone`), or a cancel (`canceled`) |
| `running` | `canceled` | the worker, at its beat | `end_asked` was set, by a cancel or a hold's `end: true` (`held`) |
| `queued` | `failed` | the ask or a pass | no member can ever take it: `{:no_member, reasons}` (F-635's rule with no deadline) |

`done`, `failed` and `canceled` are final. A job that goes back to `queued` keeps its `first`,
so it keeps its place. A failed job always has a reason (`SaysWhy`).

**The run timeout** (F-725's new-3 and new-7, decided). A job has no queue deadline, but every
job of every kind states its own run timeout, so nothing runs unbounded. The ask refuses a job
with none, `{:bad, :timeout}`, before any row. The timeout counts from the claim. At it the
worker ends the work, as `Jobs.cancel/2` ends a job, and finishes the job `failed` with the
reason `timeout`. A landing's timeout replaces F-668's `hold_ms`. A heavy or light run's is
the wrapper's own, and a run on another host's is the one `Jobs.run/6` already takes. A
delegate start's bounds one hold of its seat: at it the delegate's turn is stopped as a stop
does, and its seat is free. Unit 3 sets that value. A pool job's timeout must stay under the
pool's `lost` bound, or the ask refuses it `too_long_for_pool`, as today. So the lost bound's
promise, that every job sent to a lost host has ended by then, is checked at the ask.

**Kinds.** Four, each with its slot class, priority, worker and owner:

| Kind | Slot class | Priority | Worker | Owner | `repeats` |
|---|---|---|---|---|---|
| landing | `slot` on its host, and its project's landing lock | 1 | the app's lander | the lander's process | no |
| delegate start | `seat` | 2 | `Delegates` | `Delegates` (the delegate's row is the key) | no |
| heavy run | `slot` | 3 | `Runs.Plug` on this host, `Jobs` elsewhere | the wrapper's process | when the asker says so |
| light run | `light` | 3 | as a heavy run | as a heavy run | when the asker says so |

A smaller priority goes first. A main session is never queued: a person's session is always
admitted (decided). Its seat is counted beside the delegate starts' (decided, F-725's
new-2). A delegate start's job stays `running` while the delegate holds its seat, and ends
`done` when the seat is free (F-301). A seat asked again for a row to a finished delegate is a
new job of the same kind. A light run is a command the app lists as light: it waits only for
other light runs.

**The key.** The asker forms it: a heavy run's from its worktree and command, never its head
(as F-607's place key); a delegate start's from its row (`start:<host>:<id>`); a landing's
from the lander's id. An ask again under the key finds the same row: the same place, the same
fence, and a grant already made. So an ask is idempotent by its key, and a place needs no
separate record.

**The order.** On each host and slot class, the grant gives a free unit to the head of the jobs
that may take it now. Such a job is `queued`, its owner lives, its host is among its `where`,
and it passes the filters: the host is open (below), and the pressure, budget, reserve,
`short:`, needs, labels and copy checks pass as "A lease" states them today. The head is:

1. the oldest heavy run with its turn on that host (below);
2. else the smallest priority;
3. inside a priority, the modules take turns, as today;
4. inside a module, the earliest `first`.

A job that may take a unit now holds it from every job after it. A job that may not, because a
filter bars it, holds nothing and keeps its place (today's `HigherNeed`). A landing's units
are one gang, taken in one write.

**The turn** (F-648, F-668, F-675, kept). A waiting landing comes before every heavy run on its
host. A heavy run's streak on a host counts the landing jobs granted there after its `first`
and after the last heavy grant there. A landing in a slot kept for landings (F-672) does not
count. At `landing_run` (2 by default) the heavy run has the turn, and the next unit there goes
to the oldest heavy run with the turn (`HeavyServed`, `LandingFirst`). The streak is read from
the rows at each pass, so a restart keeps it, and the waiting heavy run is a row the first pass
after a start reads. The race after a restart is gone. A pool heavy run has a streak on each
host it may go to, and only a heavy grant on that host ends it there.

### The claim and the beat

The grant is one write transaction. It checks the units and writes the row `granted`, with its
host and its fence raised by one. Then it tells the owner the job id and the fence, on the
cue `job_queue` and in the owner's waiting call. SQLite has one writer, so two grants never
read the same free unit.

- **The claim.** The worker writes `UPDATE job_queue SET state = 'running', worker = ?,
  beat_at = ? WHERE id = ? AND state = 'granted' AND fence = ?`. One row changed is the claim.
  None means the job was withdrawn or granted again: the worker is refused `stale` and runs
  nothing. The claim comes before anything is sent to a host. A run's on-host fence directory
  (F-139) carries the same fence, so a start that arrives late runs nothing.
- **The beat.** The worker's keeper writes `beat_at` each `beat:` (10 s) while it reads the
  work live: `Runs` from the wrapper's pid and start in `/proc`, `Jobs` from the job's state
  on its host, `Delegates` from the session's held process, and the lander from its own
  process. The write compares `id`, `fence` and `state = 'running'`. When it changes no row,
  the claim is gone, and the worker stops the work. When `end_asked` is set, the worker ends
  the work and finishes the job `canceled`.
- **The finish.** `UPDATE … SET state = 'done', … WHERE id = ? AND fence = ? AND state =
  'running'`. A finish under an old fence changes nothing, and its result is `stale` (F-371).
- **A worker that dies before its claim.** No claim comes. The withdraw writes the job back to
  `queued` at `claim_bound` (30 s) after the grant. **Bound:** its unit is free again within
  `claim_bound` plus one `interval:`.
- **A worker that dies after its claim.** No beat comes. The sweep, at each `interval:`, takes a
  running job whose keeper read its work ended, and one whose newest beat is older than
  `beat_bound` (today's `unknown_bound`, one hour), since its keeper could not read it. A job
  that repeats goes back to `queued` at its place; any other fails `worker_gone`. **Bound:**
  the job leaves `running`, and its units are free, within one `interval:` after its keeper
  reads the work ended. When no read succeeds, it leaves within `beat_bound` plus one
  `interval:` after its last beat, or after the queue's start when that is later. A local
  run's keeper reads `/proc`, which load does not stop, so it is the first case. `beat_bound`
  must be longer than the longest a live worker goes unread (the model's `Outage`; Break
  `ShortBound` shows the double run when it is not).
- **No double grant.** A grant is a row, and each claim, beat and finish compares the row's
  fence. So at most one worker runs a job, and it holds the row's fence and host
  (`NoDoubleGrant`). A late claim of a withdrawn grant is refused (Break `NoFence`). The units
  on a host count the rows `granted` and `running` there (`SlotCapacity`; Break
  `CountGrantedOnly`).

### A restart of the node

The queue's process keeps nothing a row does not hold. At its start it reads the rows and
serves at once. It drains nothing at a stop, since nothing waits in it.

- A `queued` row stays, with its `first`, so its place is kept (`KeepsOrder`; Break
  `RestartNewPlace` is today's ask again at the back). Its owner attaches again: a waiting
  wrapper asks again under its key when its stream is cut, and `Delegates` and the lander
  attach at their start. The owner's grace (`owner_grace:`, 30 min) covers the restart.
- A `granted` row keeps its grant. Its `claim_bound` counts from the queue's start, so its
  worker can still claim it.
- A `running` row keeps its units. Its `beat_bound` counts from the queue's start, so a keeper
  that takes up its work after the start beats in time.
- Every grant was written before it was told, so the rows hold every grant there is, and the
  first pass after the start reads them. No job is granted twice, and none is lost
  (`NoLostJob`; Break `QueueInMemory` is the lease queue in memory).

**The owner** (decided). A job whose owner is gone is skipped by the grant, and keeps its
place (`NoGrantToGone`). An owner that attaches again within `owner_grace` keeps the job. A
job whose owner has ended is canceled by the queue, never left waiting: at the first pass
after its owner has been read ended for `owner_grace`, the queue writes it `canceled`
`owner_gone`. The grace exists only so that an owner inside the node, `Delegates` or the
lander, can attach again after a restart. The model's `OwnerGone` is this step, fair, so
`Ends` checks that no such job waits for ever. A caller's own wait ends the caller, never
the job: a wrapper that waited its `wait` exits 75 with `caf-run: still queued as job <id>;
ask again with the same key`, and its next ask finds the same row.

**Liveness.** Every queued job is granted, or ends with a reason (`Served`), and every job ends
(`Ends`). Both assume what the queue does not decide: a hold is released by a person, a lost
host comes back or is released past `lost`, and work ends by its own run timeout.

### Hosts: a hold, a quiet window and a lost host

- **A held host** (F-465, F-624; `NoGrantHeld`). The `host_holds` row stays as it is. The grant
  passes a held host for every job, including a job that names that host (decided, F-725's
  new-1). This replaces F-624's behavior, which still grants a request that names a held
  host. Migration unit 6 changes the code. Its jobs wait and keep their place. With
  `end: true`, each job on the host is marked `end_asked`. A `granted` one is withdrawn at
  once, since nothing was sent. A `running` one is ended by its worker at its next beat,
  within one `beat:`, and is canceled `held`. It is not asked again. **A held host drains**
  (F-716): `held_hosts/2` counts the rows `granted` and `running` there as `open`, and
  `notify` is told `drained: host` once, at the write that leaves none.
- **A quiet window** (F-621). It acts as a hold that the clock sets and clears, with no row:
  the grant passes the member inside its window, and work already there goes on. The next pass
  after the window, which the `interval:` tick brings, grants there. `HostQuiet.tla` keeps the
  window's timing.
- **A lost host** (F-394, F-716; Pool's `lost`). When a host's beat expires, its `granted` jobs
  go back to `queued` at once, since nothing was sent. Its `running` jobs are marked `lost_at`
  and keep their units. Their owners are told `{:unknown, {:lost, fence}}`, and the sweep does
  not take them. A host that beats again within `lost` goes on as before. Past `lost` (1 h, a
  bound that must pass every job's own timeout), its running jobs go back to `queued` when they
  repeat and fail `host_lost` otherwise, and their units are free. **Bound:** a lost host's jobs
  leave `running` within `lost` plus one `interval:` after its beat expired. Break
  `LostReleasedEarly` shows the double run when a job there may still run. A host found away by
  a placement is marked as F-394 says, and the mark is a row now, so a restart keeps it.

### What stays

The pressure and budget checks, the reserves (`short:`, `landing_reserve`), CPU priority, the
pool's ranking, labels, needs and copy checks, and the accounts stay as "A lease" states them.
They become the grant's filters, read in the grant's own transaction as today.

### The migration

Each unit is under 500 changed lines, apart from fixtures. Each runs `bin/check-model JobQueue`
and the specs it changes.

1. **The rows and the claim.** A new app `caf_job_queue`: `JobQueue.Table` (the table, the ask
   by key, the withdraw, the sweep, the lost release) and `JobQueue.Claim` (`claim/3`, `beat/3`,
   `finish/4`). The ask refuses a job with no run timeout. Contract tests on a real store.
   Nothing uses it yet, so it deletes nothing. **Built** (F-735). `JobQueue.tla` gained the
   run timeout's step, `Timeout`: hung work ends at its own timeout, and the row is written
   `failed` `timeout` under its fence (`TimeoutFrees`; Break `NoTimeout` fails `Ends`). The
   table also holds the grant's one write, `Table.grant/4`, which unit 2's grant calls. The
   ask takes `timeout:` in ms, so `caf-run --timeout S` is `timeout: S * 1000`.
2. **The grant.** `JobQueue.Grant`, pure: the head, the turn, the capacity, the filters, which
   call the present `Scheduler.Pressure`, `Pool.Place`, `Scheduler.Reserve` and
   `Scheduler.Short`. `JobQueue`, the process: a pass at each ask, end and `interval:` tick,
   and the start that reads the rows. The tree starts it beside the `Scheduler`. Deletes
   nothing yet.
3. **Delegate starts.** `Delegates` asks a delegate start job and claims it before it calls
   `Sessions`. Deletes F-646's `start` request kept on the delegate's row and its take-up at
   `Delegates`' start, the `Scheduler`'s re-point of a queued entry and its `first:` for
   starts, the `delegate` class's lease path, and the seat's `asking` request id. Deletes
   `StartQueue.tla`: `NotLost` and `KeepsPlace` are `NoLostJob` and `KeepsOrder`, `OneLive` is
   the key. `Delegate.tla`'s `Queued` shape reads the job instead of a lease.
4. **Heavy and light runs on this host.** `Runs.Plug` asks a job under the run's key and claims
   it. Deletes `--place` and `CAF_RUN_PLACE`, `place_keeps`, `place_grace`, the rows'
   `place`, `kept` and `taken_by`, the `retry <why> <first> <left> <deadline> place …` line and
   the wrapper's ask again, `Runs.Plug`'s rejoin, `Scheduler.Drain` and `reopen/1`,
   `caller_gone` and `deadline` for runs, and `max_wait` for the `heavy` class. Deletes
   `Schedule.tla`'s shapes `Place`, `Chain`, `PlaceStop`, `PlaceCrash`, `Requeue`, `Pool`'s
   place, `Rejoin` and `Restart`, with their Breaks. A light run's slot class is new config.
5. **Runs on a named host.** `Jobs.run/6` asks a job `where: %{host: h}`, and `Jobs`' own row
   becomes the worker's record of one claim, keyed by the job and its fence. Deletes the job's
   lease request, `run-<id>-<n>` ids asked again (a run asked again is the same job under a
   new fence), and `Runs.Remote`'s `retry`. Deletes `RemoteRun.tla`'s `Reask` and
   `SchedulerEnds`; `ResultIsNewest` is the finish's fence.
6. **Pool runs, holds and lost hosts.** A pool run asks `where: :pool`. `hold_host/4`,
   `release_host/3` and `held_hosts/2` move to `JobQueue`, over the same `host_holds` rows.
   A hold now stops the jobs that name the held host too, which replaces F-624's grant of them.
   Deletes the pool lease path in the `Scheduler`, the in-memory away mark, the lease's
   `lost_at` and `host_lost` release, and `Pool.tla`'s grant and hold steps, which
   `JobQueue.tla` covers; its placement, labels, needs and copy rules stay in `Pool.tla`.
7. **Landings.** The app's lander asks a landing job under its id, with its members in the
   payload. Deletes `Scheduler.Landers`, the `landers` table, `Scheduler.attach/2`,
   `cancel/2` and `hold_ms` (a landing is bound by its job's own timeout), `Table.landings/3`
   and the leases' `in_reserve`, and `Lander.tla`: `NeverLost`, `FirstAskedFirst` and
   `WaiterServed` are `NoLostJob`, `KeepsOrder` and `NoGrantToGone`. The embedding app
   deletes its own landing queue in its own repository.
8. **The filters in the model.** `JobQueue.tla` gains shapes for the pressure and budget
   checks and the reserves, which carry `Schedule.tla`'s `NoHeavyUnderHigh`,
   `NoStartUnderSevere`, `NoStartWithoutBudget`, `CpuNeverCutsAged`, `NoHeavyUnderLowMemory`,
   `KeepsReserve`, `ReserveKept`, `ReservesApart`, `LandingFindsSlot`, `ShortFindsSlot` and
   `OthersFindSlot`. Model only, before unit 9.
9. **The `Scheduler` ends.** Its lease queue, classes, rotation and `request/2` go. The
   pressure, budget and reserve modules move under `JobQueue`. A main session's start reads
   the seats the jobs hold. Deletes `Schedule.tla`, `Schedule`'s configs, and the leases
   table, after the `Tracker` and `holds/2` read `job_queue`.

Units 3 to 7 each move one kind and leave the others on leases, so any order of them works
after unit 2. Unit 9 comes last.

## Hosts

Agents run only on the workstation; other hosts run jobs and services, the way an editor that
edits files over ssh keeps the editor local and runs commands remotely. Every key still carries
its host, as it has since the first part built, so the workstation is one host among them.

A pool host is set up by one Nix flake, `nix/host` (F-367), the same for NixOS and nix-darwin.
A host joins by importing its module, `caf-host`, through the embedding app's own flake, which
adds the app's toolchain and the revision; the operator applies it, and an agent never does.
The module makes a system user of the framework's own, `caf`, and the framework runs everything
on the host as that user: its programs come from that user's own profile, at the versions
devenv tests, and its config and data live under that user's home. That profile is the user's
whole `PATH`, for its ssh commands and its own systemd units alike, so a program missing from
it is missing, never found at the host's version; the module links into it alone the ones the
system must provide, `systemd-run` and `systemctl` on NixOS and `sysctl` and `caffeinate` on macOS (F-383,
F-663). The module changes nothing
of the host's other users (their `PATH`, shell, git or editor config) and none of the services
the host runs, and its checks show it: turning it on adds nothing to the system's packages, and
every user, `/etc` file and systemd unit it adds is its own. The operator runs the flake's
`caf-leak-check` as each of the host's own users around every apply (snapshot, apply, snapshot,
compare, and `after-run` after a first run), and its VM test shows a join and a run leave such
a user unchanged (F-379). A secret is named by its path on the host,
never by its value, so none reaches the Nix store. The host's `/etc/caf-host/revision` holds the
revision of the flake it runs, one line. Beside it the module publishes what placement reads
(F-375): `/etc/caf-host/programs`, the kernel as `uname -s` names it and each program the
framework runs there by its path in caf's profile, in the lines `Programs.find/3`'s shell prints,
and `/etc/caf-host/locale`, `C.UTF-8`, the locale caf's shell init sets. A path in the profile,
not the store, so a new revision of the module moves none, and the file is built from the
profile, so it names no program the profile lacks. The framework reaches a pool host as `caf` (F-380):
an entry with `pool: true` whose ssh destination names no user is reached as
`caf@<destination>` (`Hosts.declare/1`), with `PATH` set to caf's profile,
`/etc/profiles/per-user/caf/bin`, first in its `env` unless that names a `PATH` of its own. An
entry that names a user (`me@box`) is reached as that user, and an entry without `pool: true`
as its destination says. Nothing is probed for it: `pool: true` is the app's word that the host
runs the module, and the beat checks it, vetoing a host without `/etc/caf-host/revision`
(below). A fallback from one user to another would hide which one a job ran as, so there is
none. Only the destination is read for its user: a `User` that the entry's ssh options or an
ssh config file sets is not consulted, and `caf@` in the destination wins over it, so an entry
that means another user names it in the destination. Work held on a host belongs to the user
that holds it, and its `dir` must be writable by the user that reaches it. An entry that starts
being reached as `caf` (a `pool: true` entry whose destination names no user) cannot see work
held there by another user, whose sockets and processes are that user's: such work reads
unknown or lost after the app restarts. A `dir` outside caf's home fails on permissions. So such
an entry is drained of held work before the change, and its `dir` is under caf's home: `Config`
refuses it `{:bad, :hosts, {name, {:dir_outside_caf_home, dir}}}` otherwise (F-375), caf's home
being `/var/lib/caf` or `/Users/caf`, the module's defaults. Nothing is read from a host at the
start, so its OS is not known there and either home is taken. Joining
by a bare ssh connection to an account of the host's own, with nothing set up there, is gone.
A pool host reached as `caf` is placed on from the two files the module publishes, in one ssh,
never probed (the bullets below). Its programs are the profile paths the file names, even when
the entry's `env` names a `PATH` of its own: that `PATH` is not searched for them, though the
held programs still run with it. Its entry's `locale` must be the published one, `C.UTF-8`. What a job there reaches on
the workstation (a database that listens only on a Unix socket here, a TCP port) still comes to
it through the ssh connection, as the job's forwards (F-330), until those go (F-374).

A macOS host that idle-sleeps, or throttles its network, while work runs there slows a copy's
sync until it times out. An entry with `awake: true` keeps its host awake while caf's work runs
there (F-663): each held program, and each host side of a copy's sync, fetch or setup step,
runs beside `caffeinate -i -s -w <pid>` on its own pid (`Host.awake_argv/3`). A shell starts
caffeinate in the background on its own pid, then execs the program, so the program keeps the
pid, process group, terminal, exit status and signals it has without it, and caffeinate ends
when that pid ends. A held program's record, its end and a cut therefore read as before. Such a
host's programs include `caffeinate`, and a host without it is refused `{:no_program, host,
[:caffeinate]}` at the placement, never run without it. An entry without `awake` runs as
before.

The workstation runs as `caf` too (F-467). All of the framework's data there belongs to that
user: the Claude account homes, the checkouts and every worktree, `caf.db`, the agents'
database and the app with its tmux and dtach sockets. The same module sets it up, with `role =
"workstation"` (NixOS only): it makes `caf`, its home `0750`, and the `caf` group, and puts the
operator's own user, which it names, in that group. It runs the embedding app's service,
`caf-app.service`, and the agents' database, `caf-postgres.service`, as `caf`. The app's unit
is the app's: the module takes its command, environment and the rest of its `[Service]`
section as options and names no app. It sets the user, the mask `0027` (files the group reads
and does not write), caf's profile as the whole `PATH`, and caf's own systemd manager. So the
operator's user reads every file, and only `caf` writes. Its secrets come from a file outside
the store, `app.secretsFile`; the unit's command and environment land in the world-readable
store and never hold one.

The operator reaches the agents through the tree's tmux server alone (`operator_user`). tmux
makes its socket `0600`, keeps a mode set on it after, and admits only its owner and a user
`server-access` names. So with `operator_user` set, `Tmux.CLI` runs `server-access -a` for that
user after each new session, a user already admitted included, and adds the group's read and
write to the socket's mode: the operator attaches and types. With none, no other user is
admitted. dtach's sockets stay caf's alone: dtach makes its own `0600` and sets it again at each
attach. The agents' database is caf's alone, with no role for the operator.

It is enforced. A tree starts only as its config's `user`, on a home that user owns
(`CodingAgentFramework.Home.Owner`). Before the home is taken, the start reads the user it runs
as with the config's `programs`' `id`, and the owner of the home from its file status. Any other
start is refused `{:refused, {:not_caf_user, %{running_as: name, expected: user, home_owner:
owner}}}`, having made and written nothing. A config with no `user` is refused so too: there is
no fallback to the user that started the VM. The home's status is read without following a
link, and a home that is a symbolic link is refused `{:home_is_link, home}`. A home that does
not exist yet has no owner: its nearest existing parent must be the running user's or root's
and not writable by the group or others, else `{:home_parent_open, facts}`. The start makes it
as the declared user, and checks its owner again once the home's lock has made it. The test VM runs as its own user with a config naming
that user. Moving a workstation's existing data to `caf` is a step of its own, done once, with
the tree stopped.

The move is `mix caf.move` (F-470, `CodingAgentFramework.HomeMove`, `HomeMove.tla`), which the
operator runs as root; an agent never does. It names the old and new framework home, each
other tree as an old and a new place (the account homes, the agents' database's data
directory), the folders renamed inside the home (`checkouts` to `projects`), and the user and
group. Without `--apply` it is a dry run: it prints every move, rename, rewrite, repair, chown
and removal with counts, and changes nothing. Its steps are idempotent, and each one's end is
written to `caf-move.journal` in the new home after its work, so a run that dies is started
again and goes on. The move is two calls (F-911). The first holds both homes' `home.lock` from
its check to its end, the seal, so no app starts under it; the old home's lock stays in the old
home. The second, `--after`, runs while agents run, as below. At every first call's start it
checks that it
runs as root, that the user exists with the group as its primary group, and that each home is
drained: no tree holds `home.lock`, no agent or service runs by pid and start time, no job is
open, no agent's move is under way, and no main or delegate start waits or is being made. It
reads each table in the file the app keeps it in (`Store.Places`, F-817): the agents, moves and
starts in `caf.db`, the services and jobs in their parts' own files under `parts/`. A file that
is not there counts as empty only when its directory holds no other database; otherwise the
move looked in the wrong place, and the check is unknown. A refused job is named with its host,
run and deadline and what ends it: an app's start for a job `asked`, a cancel or its deadline
for one that may run. A refused move or start is named with what settles it. Several hosts share
one store, so the move names its own (`host`, the app's `workstation`; F-979): the agents, moves,
starts and services it waits for are that host's, as another's run under a home it does not
touch. An open job refuses it whatever its host, since a job's sync and fetch are programs here in
a worktree of this home. A name that none of the store's rows has is refused, with the hosts
found. On a first run,
git also reads each checkout under the trees (F-907): the repair runs git in each after the copy
and the rewrite, so a `.git` folder that is no repository would refuse the move hours in. A run
that goes on from the journal finds the checkouts moved, and its first run read them. A caller
may give the run a `progress` function, which hears each step's begin and end and its walks'
counts at most once every 10 s, with no path in them (F-907). Then it moves
each tree (a rename, or across filesystems a copy compared and synced before it is renamed into
place), renames the folders, and rewrites every old prefix in the new trees' text files, links and
SQLite values, found by a scan of every text column and never by a list of columns; Claude Code's
project folders are renamed when their name is exactly a moved folder's encoded path. Each renamed
folder's full path is a pair of the rewrite's mapping too, so a stored transcript path names the
renamed folder (F-601's new-1, F-817). The pairs are read from the folders under either name, so a
run that dies after the renames finds the same pairs.
A value a text search cannot read is declared (F-815): `HomeMove.Encoded` lists each encoded
column by file, table and column, with its codec and, for a stored offset, its owner's pure
function. The rewrite decodes each such value, rewrites every binary and character list in
it, and runs the owner's function on every row of its column, whether or not the row holds a
path: `Transcripts.Table.moved/1` makes the next read refold, and
`Mailbox.Table.moved_from_byte/2` makes a row not settled read its transcript from byte 0.
Each is idempotent. In the framework's own files (`Store.Places.ours?/1`), a value that does
not decode, two map keys that would become one, an old path the walk cannot reach, or an
undeclared column holding an old path as bytes, as a compressed term or in base64 refuses the
check before anything changes. In another file it is listed and journaled as foreign.
In those files the rewrite changes the rows of the move's own host alone (F-979), and a row with
no host is this host's: a path in another host's row is a path there. `HomeMove.Encoded` declares
what `host` means in each table that has one: whose row it is, as in `agents`, or where the work
runs, as in `jobs`. In the second kind it also declares the columns that name a place in this
home whatever the row's host, such as the worktree a job is synced from; those are rewritten in
every row. A test fails for a table in neither list, so a new one is a decision. What stays in
another host's rows is listed by table and host in the dry run and in the step's answer.
`Stream`'s event logs (`Stream.logs/1`) are kept as they are, since `Stream` reads them by
byte offset with no seam; the rewrite journals each, and the verify allows the old prefix only
in a kept log the journal records.
A copy clones each file when GNU `cp --reflink=always` can clone one file of the tree to the new
place (F-694), so a copy between subvolumes of one btrfs filesystem takes no space; otherwise it
copies bytes. The run prints and journals which way it copied, and a clone that fails partway
refuses with its file named, never going on by bytes. One `cp` clones many of a directory's files at
once (F-896), their names after `--`; when it fails, the refusal names the first file whose clone is
missing or of another size, and that directory's copy is removed whole, so nothing of it counts as
copied. Both ways keep each file's and folder's modification time, as a rename does, but not a
link's. A change of an entry's mode or owner keeps its times too, or the code says why they do not
matter: Erlang's `chmod`, `chown` and `chgrp` each set the modification time to now, so the chown
step writes owner, group and mode in one `File.write_stat/3` with the entry's own times, and a
clone's mode is set before its time (F-896's new-8).

What the move writes lasts through a power loss before the journal says so (F-896). A rename
can be durable while the bytes it names are not, so a copy is synced before its rename into
place, and a tree at its new name is always whole. The rewrite writes each changed text file to
a temporary beside it and renames it over the file. One sync of a filesystem costs about what
one file's own sync costs, so the temporaries go in batches of up to 1,000 files or 256 MB:
each filesystem they lie on is synced once, all are renamed, and the filesystems are synced
again. After the walk, and after its databases are closed, every filesystem the rewrite wrote
to is synced once more, before its end is journaled. A sync that fails stops the step before
its renames, `{:unknown, {:sync, status, output}}`. On Linux one `sync -f` (`syncfs`) syncs a
filesystem and waits for the disk; elsewhere, as on macOS, a whole sync may return before the
writes are done, so each file is synced on its own. The journal records, synced, that a run
began the rewrite before its first temporary; only a run that finds that record walks the
trees for the temporaries an earlier run left, so a first run walks no more.

A binary file that holds an old path, such as a build's `_build` or `deps`, is never rewritten: the
dry run and the rewrite list it by its build folder and the journal records it, and the user
rebuilds it. It runs `git worktree repair` in each checkout, and `git repack -a -d
--keep-unreachable` in each checkout whose git objects another name links to (a clone from a local
path), so each object has one name the chown reaches. It gives the trees to the user with the
group's read (a tree marked `group_read: false`, such as the agents' database's data directory,
keeps the owner's bits alone). Then it proves what an app reads the moment it starts (F-911,
step `prove`): every value of the framework's own databases reads and holds no old prefix, each
file the move names with `--first` (an account's settings, whose hook names a program) holds
none, no worktree is prunable, and each agent row that may run or resume has its `cwd`. Then it
seals (step `seal`): the old home and each copy's old place are renamed to `<old>.caf-moved` on
their own filesystem, so anything that still uses an old path fails at once instead of reading or
writing there unseen. An old place made again since then refuses the seal and the remove by
name, as something still writes the old path: an app started with the old home, for example. The
operator stops it, makes its configuration name the new home, moves the made place away and runs
the move again; an app's configuration names the new home before it is started. The check
refuses an old place that is a mount point, which no rename moves: on Linux by the kernel's mount
table, since a btrfs subvolume has its own device and a bind mount does not, and elsewhere by a
device other than its parent's. A first run's check refuses a `--first` file missing at its old
path, and a `<old>.caf-moved` already there, by its path. The prove's rows are those that may run
or resume with a `cwd` inside the trees. A row `ended`, `refused` or `declared`, or `stopped`
with no session, is never resumed, and its worktree may have been removed on purpose; the dry run
names a row that holds to a folder already gone, so the operator ends that agent first. The seal
writes a stamp last, `caf-move.sealed` in the new home, and the first call lets go: the app may
start.

The second call, `mix caf.move --apply --after`, is refused until the journal holds the seal. It
takes no hold and drains nothing, as agents run. It verifies: no old prefix left, no value it
cannot read, and every entry the user's and the group's. Its walk passes over an entry removed
while it runs. Each finding is dated by its file's ctime, to the nanosecond, against the stamp's:
a file changed after the stamp was written after the start, by an agent, and is listed, "holds an
old path, and was written after the start", with no cause claimed, and passes; a file of the
same time or earlier counts as the move's and refuses the verify. The list stays in the journal,
and every second call prints it again, a refused one too. A file the chown left alone,
as a name outside the trees links to it, refuses the verify by name until the operator gives it
to the user by hand. A verify that cannot read a file or the stamp is unknown, never a pass.
Only with `--remove-old` does it remove the old places: it trusts the passed verify its journal
holds,
deletes only what its journal records at the sealed places (a copy's old place while it is as it
was copied, and the old home's lock files), then
removes each sealed place with `rmdir`; anything else there refuses the remove by name and stays.
Before the seal, the old places stand. After the rewrite, a tree moved by a rename
goes back only by a move with the pairs swapped, while a copied tree goes back by renaming its
sealed place back. Once an app started at the new home, there is no way back: agents wrote. It
refuses a move whose paths nest, and touches nothing outside its trees: a walk never follows a link
nor leaves its root's device, the chown leaves a file another name links to alone, and no mode it
writes keeps a setuid, setgid or sticky bit.

A journal whose first line is not a plan is `journal_unreadable`. An empty journal is one the
host lost while the run made it, before any step: the operator removes it and runs again. Any
other is one edited by hand: the operator puts back its `plan` line, as the dry run of the same
move would write it, and keeps its other lines.

A move by copy is prepared first, while agents run (F-912, `mix caf.move --prepare`,
`HomeMove.Prepare`, `HomePrepare.tla`). The prepare runs as root, as the move does, or as a
user who may write beside both places. It writes nothing in the old trees. The operator starts
it under `nice -n 19`, and it refuses by name when a program it starts runs at another priority:
a `renice` of the VM's pid would change one thread, not the programs it starts. For each tree to
copy it makes `<new>.caf-move-early`, mode `0700`, with its mark. A parent of it that cannot be
made or written is refused by name before the stamp. A folder made above it belongs to whoever
runs the prepare, and the hold gives it to the move's user. It takes T0 from the ctime of a
stamp it makes beside the old place, so from the filesystem's clock, and counts a ctime equal to
T0 as changed. It lists the old tree, syncs its filesystem, and clones each folder, link and
file, per name, but no SQLite file or its `-wal`, `-shm` and `-journal`. It reads the digest of
each clone, then of its source, then each source's inode and ctime. A clone equal to its source
is digested. One that differs from a
changed source is cloned again under the hold. One that differs from an unchanged source is a
bad clone: the prepare refuses by name and leaves both trees, so a person can look. A source
that cannot be read, or a clone never made, is cloned under the hold, and the answer counts it
apart, so a full disk shows. A clone that is there and cannot be read, of an unchanged source,
is unknown. When `find` cannot list a folder, the answer says the listing is incomplete: what it
missed is cloned under the hold. A cloned folder keeps the mode it was made with; the hold sets
the mode the record holds. Then it renames the home's folders (`checkouts` to `projects`) in the
home's early tree, and runs the move's rewrite on each early tree. The rewrite reads the project
folders' names and pairs from where its trees are, and an early tree stands nowhere the move
maps. So the prepare reads them once, by `find`, from every tree where it is now, and gives each
early tree's rewrite the same. A digested file is done once rewritten. Last, it writes the
record: each entry's path in the early tree, its digest as cloned and as rewritten, and the
names and pairs it used, which the hold compares with its own. A prepare run again starts anew. It
removes an early tree that carries this move's mark, the mark last, so a removal cut short is
still marked. It takes a new T0, as an old record's marks were taken against the old one. It
refuses an early tree without the mark, by name. A prepare stopped at any moment leaves the old
trees as they were.

A pool host is beaten (F-368; `Pool.tla`'s `Register`, `Beat`, `Late` and `Expire`). The app
marks an entry of `hosts:` with `pool: true`, and the tree starts one `Hosts.Beat` for it after
`Hosts`. The framework pulls the beat: no listener runs on the host. Each `pool.interval` the
beat runs one shell command over the host's own ssh connection, bounded by `pool.timeout`, and
reads what the host has (its OS, cores and memory), what it measures (its 1-minute load, the
cores the load leaves free, rounded down, and its free memory), its pressure, and the flake's
revision in `/etc/caf-host/revision`. Free cores come from the load, not the run queue: a run
queue read once swings too far within seconds to stand for a period. Pressure only vetoes: on
Linux each `some avg60` of `/proc/pressure/cpu` and `memory` over its bound vetoes, on macOS a
memory pressure level at or above its bound (critical by default) does, and a pressure that
cannot be read vetoes too, never taken for none. The pool's `revision` is one, or a list of
those the app takes, so hosts can be rebuilt one after the other (F-956). A host that runs none
of them, or tells none, is vetoed `:revision`, as a host behind, and the veto names what is
expected. `Hosts` writes the
latest beat to the host's one row of `host_beats`, with `beat_at`, `late_at` (one interval and
its bound later) and `expires_at` (`pool.expiry` later). A beat that cannot be read writes
nothing, so the host goes late and then expires by time alone, as `Pool.tla`'s `age` does, and
its next beat that is read registers it again. The first failure is logged with its reason and how
long the beat took, and the next ones are not until a beat is good again (F-913). `Hosts.states/2` and the app's panel
(`CodingAgentFramework.holds/2`) show each pool host's beat, whether it is late or expired, and
whether its revision is the expected one. The `Scheduler` grants pool requests from these rows
("The pool", under "A lease"; F-370). On Linux the beat also reads the room of each cgroup
above its shell that caps memory (`memory.max` less `memory.current`, whose inactive file cache
counts as room: F-875), and its free memory is the least of those and `MemAvailable`. An entry
without `pool: true` has no beat and no row. A pool host's entry may declare `has:`, labels of what it offers a run, `["browser",
"postgres"]`, each a non-empty string, none by default (F-613, `Pool.tla`'s `Covers`). They are
the app's word, not measured: the beat does not read them, and the grant reads them from the
config (`Hosts.pool_has/1`, the `Scheduler`'s `pool: [has: ...]`). Labels out of shape, or on
an entry without `pool: true`, are `{:bad, :hosts, {name, :has}}`. A pool host's entry may
declare `runs:`, the most runs it holds at once, a positive integer, no limit by default
(F-820, `Pool.tla`'s shape `runs` and `RunsHold`). The grant counts the host's unreleased
leases, granted or sent, running, lost or ended with its end not yet read, from the rows, so a
restart keeps the count, and a run that names the host counts as any other. At the limit the
host is `:full`, whatever its last beat measured: a measure moves only at the next beat, and
a run's declared cores may be fewer than it uses, so a burst of grants between two beats is
held to the limit (`Hosts.pool_runs/1`, the `Scheduler`'s `pool: [runs: ...]`). Where `runs:` is
named, the measured free cores bar no run (F-902): they come from the load, which counts each
process that waits a moment, so one suite could make a mostly idle host read full. The limit,
the declared cores and memory, the measured memory and the veto bar it. macOS measures no CPU
pressure, so there the limit alone holds the cores. Any other
value, or one on an entry without `pool: true`, is `{:bad, :hosts, {name, :runs}}`. A pool
host's entry, and
the workstation's as a member, may declare `quiet:`, windows of local time in which the pool
grants it no new run (F-621, "The pool", under "A lease"): `[%{from: "00:00", to: "08:30", tz:
"Area/City"}]`, none by default. Out of shape, on an entry without `pool: true`, or in a zone
the tree's database does not hold, it is `{:bad, :quiet, {name, why}}`.


- the workstation has the framework's node, its one tmux server, its dtach directory for agents,
  one `Registry` and one `Transcripts` over every account, and its `Inlet`; every agent's row,
  pane and socket is on it;
- a pane is `{host, server, server_start, pane_id}`, a held process `{host, socket}`; the
  server's start (its start time and pid) is part of a pane's key, so a pane id never matches
  across a restart;
- another host is reached over ssh through `Shell`, one connection per host, and has a
  directory of the framework's own (its copies, its dtach directory for services, and its
  logs). Nothing of Claude Code runs there, so no hook, session file or transcript is read from
  it;
- a pool host's database is one PostgreSQL server of the `caf` user's own, which the module
  runs when its `postgres` options turn it on (F-378), at the major the app's flake picks. It
  is not the host's `services.postgresql`: a host runs one of those, and it stays the host's.
  The server runs as `caf` (a systemd system unit on NixOS, a launchd daemon on darwin), keeps its
  data under the home, and listens on no TCP address, only on one socket in a directory under the
  home with mode `0700`; `caf` is its one role, by peer authentication. That directory is what
  a job's `PGHOST` names there. The module writes it, the port and the server's own `psql` to
  `/etc/caf-host/postgres`, one line by tabs. `Hosts` answers that file as a `pool: true`
  host's `postgres:` without its entry naming it (F-387); an entry that names one keeps its own;
- each run with a database (`Jobs.run/6`'s `db: %{template: paths, migrate: argv}`, F-372,
  `Clone.tla`) clones one of its own on its pool host, so it reaches it without a forward. The
  files `paths` names in the worktree and the app's migrate command hash to a digest, and the
  host keeps one template per digest, `caf_<instance>_tpl_<digest>`: built once, by `argv` run
  in the synced copy against a fresh database, then marked a template that takes no connection
  and renamed into its name only then. It is never rebuilt in place: a new digest makes a new
  template. While one run builds it, another of that digest is refused `template_busy` at
  once, not waited for. The run's clone, `caf_<instance>_job_<id>`, is made from it before the
  start is sent and named in the job's `PGHOST`, `PGPORT`, `PGDATABASE` and `PGUSER` (the user the
  run reaches the host as, read in the ssh that reads the server's file, so the server's peer
  authentication takes it and no client falls back to a default user such as `postgres`; no
  `PGPASSWORD`, since the server takes none; F-380), and dropped once
  the row holds the job's end. The job also gets `CAF_DB_PREFIX` (F-408),
  `caf_<instance>_x<hash>_` (23 bytes, the hash the first 8 hex digits of a SHA-256 of its
  id): it connects as the server's one role, its bootstrap superuser, and a database it makes
  for itself (a fresh one per test run, say) is named with the prefix and at most 40 bytes
  more. The drop after its end drops every database whose name begins with the prefix, then
  the clone. A job that ends sessions ends only its own database's (`current_database()`).
  Two ids may hash alike: a run's clone is refused `prefix_taken` while another row that names
  a clone has its prefix, so one run's drop never takes another's. `db: %{template: [],
  migrate: []}` is an empty clone (F-411), for an app whose tests want an empty database of
  their own and no migrations: the same `caf_<instance>_job_<id>`, made fresh from the
  server's `template0`, with no digest, no build and no template kept; its variables, prefix,
  drop and sweep are any clone's. Half of it, paths with no command or a command with no paths,
  is refused `{:bad, :db}`. Either shape may add `when: :host_has_server` (F-713, `Clone.tla`'s
  shape Hosts), so a pool entry's runs need no `has:` label of a server and take any host the
  grant names: on a host whose server's file is there the run clones as above, and on one
  without it makes no clone and gets none of those variables, so the job's own config finds
  its database elsewhere. Only a read that answers "no file" means no server: a read not
  answered refuses the run as it refuses any `db:`. Without `when`, a host with no server
  refuses the run `no_server`, as before; any other `when` is `{:bad, :db}`. A run with no
  clone was given no prefix, so the sweep keeps a prefix only for an open run that names a
  clone. `<instance>` is the `Jobs`
  instance's own name, eight hex digits made once and kept in the file `instance` beside its
  table (F-386), so two instances on one server, of one app or of two, never make or sweep
  each other's databases. At its start `Jobs` drops, of its own names only, each clone and
  each prefix on such a host whose job is not open, each build a restart cut, and each template no clone was made from for `:template_keep` (a
  week unless set) that is not the one last used of its migrations (its project and `paths`).
  A template's comment holds that family and the time it was last put in place or cloned
  from. Only that sweep retires a template: before it, no run of the instance is between its
  template and its clone. The names of before F-386, of no instance, are swept the same way
  once and never made again;
- another host may be away (asleep, off the network) and may lack programs, so nothing of it is
  read at the tree's start (F-280, `Host.tla`). Each placement of new work there finds its
  programs over ssh with `Programs.find/3`, on the `PATH` the entry's `env` names when it names
  one (F-291), bounded by the placement's start timeout, and answers at once: placed;
  `{:refused, {:no_facts, host, files}}`, a pool host reached as `caf` that lacks
  `/etc/caf-host/programs` or `locale` (`files` names each), or `{:refused, {:other_locale,
  host, locale, published}}`, one whose published locale is not its entry's (such a host is
  read from those files in the same ssh instead, F-375, and is never found as a fallback; the
  module refuses an rsync older than the copy needs, so its version is not asked);
  `{:refused, {:no_program, host, names}}`, naming every program missing;
  `{:refused, {:old_rsync, host, line}}`, an rsync older than 3.1.3 (`line` its `--version`'s
  first); for a pool entry with a `node` (F-891), `{:refused, {:old_git, host, line}}`, a git
  older than 2.43, or `{:refused, {:other_netcat, host, path}}`, a netcat that is not LibreSSL's,
  both asked once for each profile the module publishes, and `{:unknown, {:node_check, host}}`
  when that check gave no whole answer, from which nothing is kept;
  `{:refused, {:no_locale, host, locale, charmap}}`, a host that lacks its locale (the
  next bullet); or `{:refused, {:host_away, host}}`, no answer within the bound. A
  refused placement writes no job row and marks a service's row `refused`. The next placement
  finds the host again, so it joins without a restart. A placement finds a ready host again
  too, since only a find shows that it still answers: one ssh per placement, and one more
  for the version of an rsync not yet checked. A read of work
  already placed (a log, a settle, a service's end) takes the programs kept, and a host not
  ready is found again for such reads at most once each `retry` (30 s), since they run in a
  part's own process on its interval. The app declares a host in the tree's `hosts:` as
  `%{host: host, dir: dir}`, with `env` and `ssh_env` when it needs them, and `pool: true` for a
  pool host, which `Hosts` then reaches as `caf` unless the destination names a user, and no
  programs: the tree hands each part `Hosts` for it, never the entry, so a `programs` beside it
  is not read
  (F-303). Only a part an app starts outside the tree with an entry of its own programs runs
  those programs as they are, and an empty set there is refused `{:no_program, names}`;
- every program the framework starts on another host runs in a UTF-8 locale the framework sets
  itself (F-332); the `caf` user's shell init sets the same, but nothing relies on it. A
  command over a non-interactive ssh starts with an empty `LANG`, in the `C` locale, and a tmux server started there copies
  that into every pane, so a file name, a test's output or a program's terminal past ASCII came
  out mangled. A host declares its `locale` (`Host.ssh/5`), `C.UTF-8` unless it names another,
  which Linux (glibc 2.35 and later) and macOS both have. Every command `Shell` sends there
  starts with `LC_ALL` and `LANG` set to it, and so does every line rsync and git start there
  through their own ssh (a sync's host side), since both are built by one function
  (`Shell.remote_line/2`); `Holder`, which builds a held program's environment from nothing,
  sets the two first, before the caller's own. A tmux server, a held program, a job, a service
  and its input all start from one of these. Each placement reads the host's `locale charmap`
  in that locale beside its programs, in the same ssh: POSIX's `locale` prints `UTF-8` for a
  UTF-8 locale on every system, and the `C` locale's own map for one the host lacks, so a host
  without it is refused at the placement, never run in `C`. A pool host reached as `caf` is not
  asked: its module publishes the locale caf's programs run in, and a host that publishes
  another than its entry's is refused `other_locale` (F-375). The workstation is not changed: its
  programs run in the VM's own locale, and an agent's in the `LANG` its launch sets;
- the library reads no environment, but a program it starts inherits the VM's, and git reads
  some of it before its own flags and config (F-339): `GIT_DIR`, `GIT_WORK_TREE`,
  `GIT_INDEX_FILE`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`,
  `GIT_COMMON_DIR` and `GIT_NAMESPACE` make a `git -C <dir>` act on another repository, and
  `GIT_SSH`, `GIT_SSH_COMMAND`, `GIT_SSH_VARIANT`, `GIT_CONFIG_PARAMETERS` and
  `GIT_CONFIG_COUNT` pick its ssh and settings (a sync's first push went to the real ssh this way, F-329). An embedding app that
  runs inside a git hook has `GIT_DIR` and `GIT_INDEX_FILE` set. So every git the framework
  starts runs without them: one under `env -i` (a worktree's and a checkout's git, built from
  the project's own environment) has none to begin with, and one that keeps the VM's
  environment (a copy's sync, here and on the host) runs under `env` with `Shell.git_env/1`
  first, which removes each one the call does not set itself. The list is in that one function;
- a git on another host reads the workstation's git config, never the host user's own (F-358),
  so a job there sees what it would see here: a suite once failed on a host because its user's
  own config set `diff.external`. Each sync to another host writes the framework's file
  `<dir>/git/config` there, under a temporary name and renamed into place, from the config the
  workstation's jobs read (the home's, `ToolHome`), flattened: `git config --global --list
  --includes` read here, so an include is resolved here and the host needs none of its files.
  Left out are every `credential.*` key, every `include.*` and `includeIf.*` key (resolved
  already, and their paths and conditions are this machine's), and every key whose value names
  a path under this machine's home or the framework home, or starts with `~`: a path here means
  nothing there. When a signing key is left out (`user.signingkey`, `gpg.ssh.allowedSignersFile`,
  a `gpg.*program`), signing goes off there: `commit.gpgsign` and `tag.gpgsign`, and
  `push.gpgSign` when set, are written `false`, so a test that commits in a repository of its
  own succeeds there as it does here. A key that names a program (`diff.external`,
  `core.pager`) is copied as it is; the host is not checked for it, and a tool that runs it fails there as it would here without
  it. Every job and service held there, and every git of the copy's sync there, runs with
  `GIT_CONFIG_GLOBAL` set to that file and `GIT_CONFIG_NOSYSTEM=1` (`Copies.git_env/1`), after
  the host entry's `env` and before the job's own. A workstation's job is unchanged; a host
  reached as `caf` (F-380) gets no copy: the module gives caf its own git config, a fixed identity
  alone (`caf`, `caf@localhost`), so its jobs and gits run with `GIT_CONFIG_NOSYSTEM=1` alone and
  read that, and no `<dir>/git/config` is written there. An entry that names another user keeps the copy;
- a job or service runs in a copy of the worktree it names. The copy is a group folder on the
  host, `copies/<project>/<copy>`, with one turn and one lock, and the worktree's tree sits in it
  at the project's checkout folder name, beside the sibling trees a run names (F-615, "siblings
  beside" above); the job or service runs in that tree. Before a job or a service starts,
  `Copies` brings the copy in step with the worktree by rsync, over every file git does not
  ignore, edits not yet committed included; it compares a file by its content, and build outputs
  stay in the copy between runs. A file it writes has the time of the sync, not the worktree's
  (F-923): a build takes a file as changed by its time, and a changed `mix.exs` with an older
  time was built as the text before it. A first pass finds what differs and writes nothing; the
  send starts in a later second than the sync's first step, since a build may compare whole
  seconds, and a sync with nothing to send does not wait. A link that is new or points to another
  file changes no time of the file behind it. So a caller may ask (`clean_on_link`) that the tree
  then loses all that git does not track, and builds from nothing. Only a numbered copy's sync
  asks. A service may keep its data in its copy, so in a copy named by a worktree a build
  after such a link may be stale. Two more cases are not covered: a host's clock that goes back,
  and a value that a build reads from its environment. An app reads such a value as it runs.
  A **numbered copy**, `+copy-<n>`, changes worktrees (F-923, `CopyPick.tla`). Its row says for
  each tree which worktree and commit it holds. A sync from another worktree first removes all
  that git does not track there, but the paths the project declares as `copy_keep`
  (`Copies.Keep`): `own` for its own tree, `beside` for each sibling, and `drop` for what goes from
  inside a kept path. The longest path wins. A name without `/` stays at any depth. A shape out
  of order is refused when the config is checked, `{:bad, :copy_keep, {project, why}}`. The setup
  steps' markers of the tree go too, so its steps run again. The row forgets the worktree before
  the removal and names the new one after the check, so the sync after a cut one cleans too. A job
  that did not end by itself marks the copy (`Copies.mark_cut/2`), and the next sync of each tree
  keeps nothing. A setup step marks the copy before it starts, and takes the mark off once it ended
  by itself, so a step cut with its caller leaves it. Before a run's first sync, each sibling tree
  that the run does not name goes whole (`Copies.only_trees/5`): a build that looks beside its tree
  would else find another worktree's. No other copy is ever cleaned: `Copies.sync/5` refuses `clean_on_link` for it,
  `{:clean, {:not_numbered, name}}`. No name an agent, a main or a service gives a copy has that
  form, so a release never cleans the copy of a service that an older release started. A
  service's start in a numbered copy is refused `{:numbered_copy, name}`. A job's row
  names its copy (`copy` in `jobs`); a row without one runs in the copy its `name` names
  (`Jobs.Table.copy/1`). A run holds one numbered copy of a host over all its jobs there,
  their compares and their fetches (`Jobs.hold/4`, `Jobs.Holds`): the copy is free once the run ended
  and none of its jobs is open, or `:hold_bound` (30 minutes) after its last job and the last
  process that worked for it. A job that ends by a stop, a timeout or a loss marks its copy before
  its end is written. A fetch from a copy its run no longer holds is refused by how the hold
  ended. A run of `caf-run` on another host takes one (`Jobs.run/6`'s `numbered: true`) once its host is
  granted: its own if it has one, else the first free one of `Copies.nearest/5`'s order, else a
  new number. So no run waits for a copy, and the `Scheduler` hears of none. A copy whose turn
  another holds is not free. A run whose own copy's turn is held waits for that turn (F-746).
  **Two runs of one worktree may now run on one host at once.** Each has files of its own, but
  what a test names outside its copy they share: a port, a folder under `/tmp`, a database. A
  test config that names its database by a fixed name, or by its worktree, lets one run empty
  the other's tables. So it builds the name from `CAF_DB_PREFIX`, which differs per job. A
  service, a deploy build and a caller that asks for no numbered copy keep the copy that their `name` names. The
  workstation runs jobs and services in a copy too, under the framework home, so build outputs
  and a service's files stay apart from the agent's edits on every host, by one path of code.
  Two runs on one copy take turns at the sync, so neither starts on half of the other's files;
  a later run's sync does change files under a job or service still running in the copy, as an
  edit in the worktree changes them under a program on the workstation, so a test can run
  beside its server. A sync is not a snapshot: a file edited while the sync runs comes in
  either version. On the host, a sync holds a lock of its copy for its whole life, and the next
  sync takes that lock under its deadline, so the host's side of a cut sync never writes under
  the next one. A host's side may still be waiting for the lock when its sync is cut, and may
  take it later, so a cut sync gives the copy's turn back only once its host side can no longer
  take the lock: it holds it, has exited, or its lock deadline has passed (the rule the turn
  keeps for a cut start). The refusal is answered at once; only the turn waits. The host side
  takes the lock before rsync's server starts (the server runs under it, as rsync's
  `--rsync-path`), since that server deletes files from the file list before any data arrives.
  The workstation's sync goes through the same host side, by a local stand-in for ssh, so its
  copy has the lock too. A sync deletes only what an earlier sync sent and the worktree no
  longer has, never what was made in the copy, since git's ignore rules cannot tell a build
  output from a file the worktree removed (F-74).
  The copy is a git checkout with the worktree's head, index and files, so a test or a tool that
  runs git there, or reads what is staged, answers as in the worktree (F-329, F-343): before
  the rsync, under the same lock, the sync pushes the worktree's head commit into the copy's
  own `.git` (made by `git init` on its first sync; a push sends only the objects the copy
  lacks). A copy with no pushed commit yet is first seeded on its host, under its own lock: a
  local `git fetch` takes the pushed commit of a sibling copy of the same tree,
  `copies/<project>/*/<tree>`, so a new copy's push sends only what that commit lacks, never the
  whole history over a slow link (F-662). The fetch copies the objects and never names the
  sibling as an alternate, since the sibling may be removed; it only reads the sibling, so it
  takes no lock of the sibling's. A seed that fails, or finds no sibling, leaves the copy as it
  was, and the push sends everything. The sync then resets the copy's HEAD, detached, and its
  index to that commit, leaving its
  files alone; the rsync then lays the worktree's files over them, and its list never names
  `.git`. When the worktree's index differs from its head's tree, the sync writes the index as
  a tree from a copy of the index file (so the worktree's own is never written), makes a commit
  of it with the head as parent and a fixed author and date (the same index, the same commit),
  pushes it in the same push to `caf-sync-index`, and the reset reads its tree into the copy's
  index; an index equal to the head's tree sends nothing more. The three commands share the
  sync's timeout and the turn. Every sync does all three, so a cut push or reset is repaired by
  the next. A host whose git is missing is refused at the placement (`no_program`), and one
  whose git fails a step refuses the sync: no run starts in a copy whose head and index are not
  its sync's (`Copy.tla`, StartsOnCheckout). An index git cannot write as a tree, as in a merge
  with conflicts, refuses the sync (`{:index, status, output}`).
  After the rsync, the sync checks the copy against the worktree's tree (F-740, `CopyVerify.tla`,
  StartsOnItsTree): a process on the
  host may change the copy, and a file may be edited after rsync read it. The workstation writes the worktree's tracked files, as they are
  now, as a tree from a copy of its index. A fourth host side, under the copy's lock, writes the
  copy's tracked files as a tree from an index of the check's own in the copy's `.git`, whose
  stat data spares a hash of each file unchanged since the last check. So, as `git status`, it
  takes a file whose stat data is unchanged as unchanged: a file rewritten in place, its size
  and time put back, in the second of the last check, passes. Equal trees answer the
  sync ok; trees that differ refuse it, `{:copy_differs, paths}` with at most 50 paths, and its
  host side has exited, so the turn goes back at once. A file edited in the worktree after the
  rsync read it differs too. The check shares the sync's timeout; a cut check is a cut sync.
  Untracked files are sent and not checked. Nothing on the host but the framework is assumed to
  write the copy between the check and the start: a job of an earlier run still running there
  may, as "a later run's sync" above may under it.
  **The compare after a run** (F-894, `CopyVerify.tla`, ChangeSaid). Only the paths a run's fetch
  names come back, and the next sync writes over the rest. A command that writes tracked files,
  such as a formatter, would so end 0 with its work lost. So a check that passes also keeps the
  copy as it is, untracked files included, as a tree in the copy's own git. Once a job alone in
  its copy is read dead, `Jobs` compares the copy with that tree, and only then writes the end,
  since that write frees the copy. The answer and the row name the files changed, new or removed
  that git does not ignore and no fetch named: at most 50, with the count of all. A compare that
  gets no answer is `unknown`, never "nothing changed". A canceled or lost job is not compared.
  The wrapper prints the files on one line, and the exit code stays the command's; only a light
  run's is 73. Trees synced
  beside the run's own are not compared, and what a setup step writes counts as the run's.
  A sync has a bound, its `:sync_timeout` (60 s by default). A copy with no sync completed on
  its host, the same new copy as an eviction's (no last use, `Copies.first?/2`), has a longer
  one, `:first_sync_timeout`, since its push sends every object and its rsync every file
  (F-711). `Held.ready/4` reads it once it holds the turn and gives every tree of the run the
  same bound. A first sync that was cut sets no last use, so the next one is first too. The
  surface's config sets both per instance for runs on another host, `sync_bound: %{usual:
  60_000, first: 240_000}` by default; `first` is at most 240 s, so the wrapper's ask, which
  runs 300 s past its job's timeout, still holds the sync, its lock wait and the start.
  A copy is removed with its worktree, by the sweep that removed the tree (F-323, "The
  worktree"), and so are the copies of the git worktrees nested in it, `<name>+…` (F-460). A
  copy nested in a checkout, `+checkout+…`, has no sweep of its own, since Claude Code removes
  its worktrees itself: each sweep that removes copies of a project also removes those of its
  nested checkout copies whose folder is no longer on the workstation. Each removal takes the
  copy's turn, so one is refused while a run holds the copy, and a copy removed is made again
  by its next sync, so no removal loses work.
  A numbered copy stays, and its row forgets the removed tree and each git worktree in it, also
  while a run holds the copy (F-923, `Copies.forget/2`, `CopyPick.tla`'s `Swept`). So a worktree
  made at the same path later is a new one, and its first sync cleans. A sync says on the row which
  worktree it comes from, and writes the name at its end only while that is still there. The sweep
  comes to this only once the tree is known to be gone.
  A person or an app can have one numbered copy built from nothing (F-923, `fresh_copy/4`,
  `Copies.fresh/3`): the named one, or the one used last. It is removed by an eviction's own step, with
  the same refusals. A copy with no number is refused, as a stopped service may keep data there.
  A host's copies are also evicted (F-667, `Evict.tla`). Its entry declares `copies_max`, the
  most copies it keeps (100 by default), and `copies_floor`, the fewest bytes free in its
  `dir` (20 GiB by default; `Hosts.copies/1`). `Copies.Table` keeps each copy's last use,
  `used`: its last sync that completed, or its last start. A run of a new copy (one with no
  last use) evicts once it holds its turn and before any tree is synced (`Copies.evict/4`
  from `Held.ready/4`), so no new process runs it. It removes copies while
  the host passes either bound: first the numbered ones above the number their project declares
  (`copies`, F-923), then all others, each by oldest last use. A named copy has no place of its own in
  that order: its name does not tell a deploy build's or a stopped service's from a worktree's, and one
  that no run uses any more becomes the oldest. The number is no limit on runs. `df -P -k` is read
  after each removal, and a pass tries at most 16. A
  removal takes the copy's turn as `copies:remove`, then reads whether a job or service may
  run there, then runs one host step under the copy's lock, taken at once or not at all: the
  folder is renamed to `<project>/.gone-…`, out of a seed's reach, and the lock file removed;
  the renamed folder is deleted after. A run's push may seed from any copy of its project on
  the host (F-662) under its own lock, not the sibling's, so the guards span the project: a
  removal is refused `{:project_busy, name}` while another run holds a copy of the project,
  and a take of a copy of the project is refused `{:turn_held, "copies:remove", until}`, a
  wait, while a removal holds one. A copy is kept with its reason: its turn held, its project
  busy, `:in_use`, or `:locked`. A cut removal keeps the turn, `cut`, until its step can no
  longer begin, and refuses the evicting run when the copy is of its project. A host without
  `df` (one whose programs are found, not read) is bound by its count alone;
- a host that restarts ends every held job, sync and lock on it; a job it ended has no exit
  file, so its end is unknown (`{:unknown, :no_exit}`), never an exit code;
- a job is held by dtach on its host, so a dropped ssh connection does not end it; its output
  goes to a log on the host, read back from an offset, and it ends with its exit code or its
  timeout, which ends its process group. The job runs in its wrapper's own process group, led
  by the wrapper, so the group's id stays the wrapper's while it lives and cannot have been
  reused (the rule `Shell` keeps). When the command exits, or at the timeout, the wrapper writes
  the exit file, then ends the group with itself in it, so no child of the job is left to write
  in the copy; the fetch begins only once the job's socket reads dead, after that end. A kill of
  the group from outside ends the wrapper and the job together, and no group outlives a wrapper
  that was killed (F-76);
- a job can bring files back: `Jobs.run/6`'s `fetch: [paths]` names paths that rsync copies from the
  host's copy into the worktree after the job ends. Nothing comes back unless named, and nothing
  is written over blind: the sync records each named path's size, time and hash, and the fetch
  writes a path only while the worktree's file is still what the sync sent; it answers the
  others as a conflict and leaves the copy's version on the host. Each path comes in under a
  temporary name, is compared after that write and before its rename into place, so the only
  window left for an edit to be lost is between that compare and the rename;
- `Jobs.run/6` answers `{:ok, %{exit: code, log: tail, fetch: :done | :none | {:conflict, paths} |
  {:unknown, reason}}}`; `{:unknown, {:timeout, %{fetch: f}}}` once the host ended the job at
  its timeout, with the fetch's outcome; `{:unknown, :dropped}` at the call's deadline with the connection
  down; `{:unknown, :no_exit}` for a dead socket with no exit file; `{:refused, {:sync,
  reason}}` for a cut sync, when nothing ran. Once an unknown job's end is read it is handed to
  the embedding app (`on_late_end`), saying that nothing was fetched; a later run fetches
  nothing for an earlier job. The tree keeps it in the job's row, marked told and cued on
  `jobs`, for the app that ran the job to read (F-176). A late end is handed on at least once,
  never lost: a repeat after a crash carries the same job id, so the receiver drops it. A job a restart left
  before anything was sent to the host is handed on once as interrupted, never retried. A
  job's row keeps its worktree's path, so a fetch a restart cut leaves no temporary folder past
  the next start (F-78);
- a client outside the framework starts a job by key (F-576, `Jobs.start/6`, `Job.tla`): it
  names an opaque `key` and hears the job's new id at once, before anything is sent; the job
  then runs as `Jobs.run/6` runs one, in a process `Jobs` links and watches. While a row of
  that key is not ended, a start of it is refused `{:live, id}`: the check and the row's write
  are one step, and a partial unique index of the table refuses a second live row as well. The
  client keeps its own map from its work to its keys and ids, and reads a job by id only, so an
  end of an older job of a key never answers for a newer one. `:timeout` is required, at most a
  day. `Jobs.read/2` answers the row with its end's `reason`, derived from its state (`done`,
  `failed` for a nonzero exit, `not_run` for a job refused or interrupted before it started,
  `timeout`, `canceled`, `host_lost`), its exit code, its log's path and its
  fetch's outcome (the paths fetched, or `not_fetched` with why: `late` for an end read after
  its runner was gone). The end wakes its `starter` through the app's `:on_end`, which the tree
  stores as a Mailbox notice keyed `job:<id>:ended`: told until the row is marked `woke`, so at
  least once, and the key drops a repeat;
- a service on another host is held the same way, and a port it listens on is forwarded to the
  workstation over the host's ssh connection when the service asks for it, so tests on the
  workstation reach it at `127.0.0.1:<port>`;
- input reaches a held service by dtach's push mode, `dtach -p <socket>`, run on its host
  through `Shell`, the same on the workstation: the input is an argument of one host shell,
  which reads the program's pid and start time, as an end does, and pushes the input only while
  they are still the row's, so input never reaches a program a restart put in its place. A
  service has no turn and no input box: "checked" means the row is `running`, the caller is its
  owner or the owner's parent, and that pid check. The input is bytes for the program's
  terminal: a newline is Enter, `\x03` is ctrl-C (no NUL, which an argument cannot carry, and at
  most 64 KiB). It answers `sent` once dtach has handed every byte to the terminal; `refused`
  when the row, the pid or the socket says the program is not the one held, and nothing went
  in; `unknown` on a drop or a timeout, when some, all or none of it may have gone in. It is
  never resent: the caller reads the log before it sends again (F-89);
- a wait on a service polls its host until the service's log has a line that matches a
  pattern, or a port listens on the host's `127.0.0.1` (`nc -z`, a program of the host's that
  only a port wait needs), and its exit, the socket read dead, ends every wait: the log is read
  once more after that read, so a line the program wrote before it ended is still found. A read
  that failed is no answer; the next round reads again, and a wait whose last read failed answers
  `{:unknown, :dropped}` at its timeout, as a job does, in place of `{:unknown, :timeout}`;
- a forward is an `ssh -N -L 127.0.0.1:<local>:127.0.0.1:<port>` with `ExitOnForwardFailure`,
  held by dtach on the workstation in the services' directory there, named for its service, so
  a restart of the framework does not drop it and the `TmuxSampler` reads its socket as it reads
  every held socket. `<local>` is the service's `forward:` port unless the caller names another;
  a local port that is taken fails the forward's start, which ends the service's start as
  refused, and the row reports `{port, local}`. The service's end ends its forward first and is
  done only once both sockets read dead; a forward whose socket reads dead while its service
  runs is a loss `Recoveries` opens again once per state, the state being the service's held
  process and the forward's open count. A workstation service needs no forward. `Copy.tla`
  models the forward beside its service (F-91), and settles: a forward is open only when its own
  ssh holds the local port, read from that process, never from a port that listens (another
  program's listener would read the same); the service's start answers only once its forward is
  open, and a forward that fails at its start ends the service, so no service runs without the
  forward it asked for; a reopen acts only while the state it claimed (the service's current
  start and the forward's open count) is still the row's, never on "the service runs"; a reopen
  that fails or that a restart cut off leaves the forward `failed` for a person, and nothing
  opens it again until the service's next start;
- a job's forwards (F-330, `Jobs.run/6`'s `forwards:`) carry what it reaches on the
  workstation the other way: each is a Unix socket or a TCP listener of the workstation and
  the variables the job reads it from (`%{unix: path, env: [{"PGHOST", :dir}, {"PGPORT",
  "5432"}]}`, or `%{tcp: {host, port}, env: …}` with `:host` and `:port`). Once the copy is
  synced, the run connects to each local socket (one that does not listen refuses the job),
  then opens the job's own ssh with an `-R` per forward and `ExitOnForwardFailure`: a Unix
  socket at `<dir>/jobs/<job>.f<n>/<its name>` on the host, a path short enough for macOS's
  104 bytes or refused, and a TCP forward on `127.0.0.1` at the port the host's sshd allocates.
  The start is sent only once that ssh says every forward is up, and only while it still runs;
  one that fails, or ends first, refuses the job `{:refused, {:forward, reason}}` with nothing
  run, and no run goes without it. The ssh's remote command waits on the host for the job's
  wrapper to be gone (or for a start that never came, past the start's deadline), removes the
  remote sockets (sshd does not) and exits, so the forward ends with the job whether the
  framework, the call or `Shell`'s connection still live: nothing of it outlives the job. A
  call that read the job's end ends it at once; a forward that drops while the job runs is not
  reopened. On a host reached on this machine nothing is opened: the variables name the
  local sockets. `Copy.tla` models it (`StartsWithForwards`, `FailedForwardRefuses`,
  `ForwardEndsWithJob`);
- a reader of a whole host (held sockets, the `TmuxSampler`) has the `Tracker` scope
  `{host, :host}`, beside the `{host, account}` of a reader of one account;
- the `TmuxSampler` reads a host's panes and then its sockets, not in one instant, so a viewer
  opened between the two reads can show as lost for one sample. A recovery acts on a lost viewer
  only when two samples in a row agree. A pane with no tag, or one whose tag names another
  session than its own, is a broken state the sampler reports and `Recoveries` handles;
- a loss is named by its socket, from the sample where its row took that status, or from
  `Recoveries`' last open of that socket's viewer (answered with a pane, or refused because the
  session exists), or a person's clear, whichever is later. A sample older than a maximum age
  (the caller's, 30 s by default) is not acted on, and the loss's row says why. A third loss of
  one socket within a window (the caller's, 60 s by default) ends `failed{repeating}`, and that
  socket is not reopened until a person clears it.

`Copy.tla` models a copy's sync, a job's run and a service's hold on a host, with a dropped
connection at any step, before `Copies`, `Jobs` and remote `Services` are built. The spec
settles (F-70):

- the copy's turn is a row in `Copies`' table, taken before the sync begins and given back only
  once the run's start is settled: by dtach's reply over the connection that sent it, or, after
  a drop or a restart cut that reply, by a read of the host once the start's deadline has
  passed. A start still in flight to the host never lands under the next run's sync;
- a sync that a drop or a restart cut refuses its run, which never started, and leaves the copy
  partly synced for the next run's sync;
- a job's timeout is kept on the host: the wrapper dtach holds ends the job's process group at
  the timeout, so a job ends on time with the connection down and the framework stopped. The
  wrapper writes the job's exit code, or that it timed out, to a file before it exits, and the
  framework reads the job's socket dead first and that file after it. A dead socket with no
  file is a job whose end is unknown, never an exit code;
- a run's call has a deadline of its own, the job's timeout, and at it, with the connection down,
  answers unknown, or the end it read with its fetch as cut. A restart ends every call under
  way, and the job's row is still settled from the host once the connection is back;
- the fetch begins only after the job's end was read, and copies only the paths `fetch:` names;
- a service's end is written to its row before it is sent, and is done only when the service's
  socket is read dead; a restart of a service is such an end, then a start with its own sync.

The spec settles (F-72):

- the sync's record of the named paths is taken before it sends, not once it completes: a record
  taken after takes an edit made during the sync as sent, and the fetch writes over it;
- the fetch compares each named path with the record and writes it in one step per path, and a
  write by one job's fetch makes that path stale for every other job's record;
- a cut sync answers its refusal at once and keeps the copy's turn until its host side can no
  longer take the lock; a turn given back at the cut lets that host side take the lock later and
  write under the next run's sync, which then starts on a copy not whole;
- a job's end is read only once its group is gone: the wrapper ends the group when the command
  exits, at the timeout, and when it is itself killed (assumed of the host, not built).

The spec settles (F-652):

- the copy's turn follows the process that holds it: `Copies` monitors the process that took
  the turn, then the one that begins each sync or setup step. When that process ends with the
  framework alive, as when its client is stopped, the turn settles as at a restart, for that
  run alone. A turn taken or synced is free at once. A sync under way is cut, and frees at its
  `until`, once its host side can no longer take the lock. A start being sent is kept for its
  row's settle by a read of the host. A turn that only a restart frees blocks every later run
  of its copy (`Break_Copy_HolderUnwatched`);
- a turn still `syncing` past its `until` is free, as a cut one is: every host side of the sync
  was sent before `until` less its lock wait, so none can take the lock after it.

The spec settles (F-746):

- a turn reads `starting` only once its run's row does, just before the start is sent
  (`Held.starting/2`). Before that, the run's own steps (a database, a fence, forwards) run on a
  turn `synced`, which frees at once when the run ends. A turn marked `starting` while the row
  still read `asked` outlived a job that ended there: its row owed no settle, so nothing gave it
  back (`Break_Copy_StartingBeforeRow`).

The spec settles (F-760):

- a store from before F-746 may still hold such a turn. At its start, once its own rows are
  settled, `Jobs` and `Services` each give back a turn kept `starting` whose holder is one of
  their rows that is settled and owes nothing (`Held.give_back_kept/3`, `GiveBackKept`). A turn
  whose row is starting, running or owed, or whose holder has no row, is left and logged. A
  cut sync's turn is never `starting`, so it keeps its `until`. Freeing a live row's turn lets
  another run sync under a start in flight (`Break_Copy_GiveBackLive`). The pass runs in
  `handle_continue`, after `init`, as every call to another part at a start does (F-739).

A service may follow a branch (F-707, `Follow.tla`), so a hosted copy of an app or a site moves
to each merge. Its start names the branch (`follow`) and a `prepare` argv. It serves the
branch's head, fetched from its worktree's `origin`, never the worktree's own edits. The program
and prepare read that commit in `CAF_SERVICE_COMMIT`, and the row's `served` names it. The
spec settles:

- two slots. Each slot is a checkout of the branch on the workstation and a copy on the host.
  A follow syncs and prepares the slot that does not serve, while the old program runs on.
  Only a prepare that succeeds leads to the swap: the old program ends, written as a restart
  into the other slot, and the new one starts there. A prepare that fails, by its exit or its
  bound, leaves the served slot untouched (`ServedIntact`, `FailKeepsServed`). The commit is
  kept as `failed`, never tried again, and the row's owner is told, with the tail of prepare's
  output (`FailTold`). A head that does not descend from the served commit is treated the same.
  That is the whole promise: on a failed prepare the old commit's process keeps running and
  the owner is told. Prepare runs in the service's own world, so what it touches outside the
  slot's copy, such as a database the old version still serves from, may not be intact;
- prepare is a setup step of the slot's copy (`Copies.setup/5`) whose key is the copy's
  `.git/HEAD`, so a slot already prepared at a commit is not prepared again;
- the trigger is only a wake-up: the app's call after its merge, or a bounded poll
  (`follow_poll`) for merges that land elsewhere. The follow reads the head itself and follows
  only a newer commit, so a late wake-up never moves it back (`ServedForward`), and merges
  that land during a follow are taken by the next one;
- one follow at a time: its claim is written to the row, in the part's process, only while the
  row runs and has none; each later write of the follow expects it (`OneFollow`). A stop or an
  owner's end before the swap fails that write, and nothing starts (`EndHolds`); a swap's start
  reads the owner's end as every start does (`OwnerEndTaken`). A claim whose process is gone,
  as after a restart of the framework, is cleared by the next settle, so every merge is in the
  end served or told (`EveryMergeAnswered`). A swap that a restart cut is ended, not started
  again, as every restart is.

The tree wires it (F-710). An agent starts such a service with `service_start`'s `follow`,
`prepare` and `prepare_timeout`. The bound is the service's own, 10 minutes unless named, and at
most the MCP tool timeout less its margin, since the first prepare runs within the call. A
follow runs only git, on the workstation, and the declared prepare in the slot's copy. Its fetch
runs with the home's tool environment, which holds the git credentials. The owner gets a
notice from the framework at each swap and each failure (F-732, `SwapTold`): the new commit
serves, the start was refused, or the swap had no answer. A swap with no answer leaves its row
for the settle, which runs, refuses or ends it once no live follow holds it; the settle never
takes a row its follow still holds. A notice the mailbox does not store is an
act on the service, `untold`, with the mailbox's answer and the text, never a silent success.
A follow the poll woke has no caller, so its answer, unless a row, `:current` or another follow
under way, is a `follow` act on the service. `merge` lands only on the project's
trunk, so after each merge that lands, the tree wakes every running service of that project
that follows its trunk. Each such follow runs in the tree's `follows` task supervisor, so the
merge's answer never waits on a prepare. A wake-up that finds a follow under way is refused and
dropped; the poll catches it. The poll is therefore always on: `parts` `services`
`follow_poll`, 120 000 ms by default. This matches `Follow.tla`, where a cue is only one of the
wake-ups and the poll's is the one liveness rests on, so the spec did not change.

## Main sessions

A project may have several main sessions, each named by the app, with the project as one of
its fields. Each runs in the project's checkout, the framework's own
clone under `<home>/checkouts/<dir>` (its repository's name, or its `dir:`), made once from the project's repository, on trunk. It
changes nothing there: its delegates work in worktrees, their branches land into trunk through
stacks, and after each landing the framework pulls trunk in that checkout (fast-forward only,
and only while the checkout is clean; anything else is a state a person sees). So each main
session always holds the project's latest trunk. Several main sessions of one project share the
checkout and change nothing in it; each delegate's parent says whose work it is. Two main
sessions can still brief work on the same files: their briefs keep apart, and stacks and reviews
catch what does not.

A person or the app starts a main session, and a main session can start one with
`start_main(project, name, brief)` for a declared project; a name in use is refused with
`{:refused, {:running, name}}`, as is the reserved name `framework`. The new main session's
brief is its first message.

**How `Mains` does it** (F-141, `Checkout.tla`). The app hands `Mains` its projects, each
naming its repository (`origin`), and the main sessions it declares (name to project), which
`Mains` declares in `Sessions` before it answers its start. A project's checkout is cloned on
trunk under `<home>/checkouts/.<dir>.clone` and renamed into place once whole, so a
checkout at its path is always whole, and a start of `Mains` removes a clone a restart cut. A
pull is owed after a landing (`Mains.landed/2`, which the app calls until `Stacks` is built;
then `Stacks` calls it once it has seen a stack's layer merged into trunk, F-141's new-3) and at each
start of `Mains`, since a landing while it was down told nobody. It is cleared before its
fetch, so a landing during the pull owes the next; it goes only from a reading on trunk, clean
and not ahead, and is `git merge --ff-only`, which refuses a local commit and an edit it would
overwrite and carries any other, so an edit made between the check and the merge is never lost.
Any other reading holds the pull back, still owed, and the read after a person cleans the
checkout pulls; a clone or a fetch that failed waits for the next landing or start. Every git
runs with the project's environment alone (`env -i`); the clone and the fetch reach the remote, so
they also get `GIT_TERMINAL_PROMPT=0`, and a credential no helper answers fails them at once
with git's reason (F-553). The reading
(trunk, branch, clean, ahead and behind `origin/<trunk>` as the last fetch left it, and a state
word) is a row of `checkouts`, read on an interval and at each pull, which the `Tracker` shows.
`start_main` refuses a name any agent row holds but a declared main session of that project, a
start of that name under way, and the reserved names (`framework`, the operator's), all as
`{:running, name}`, and a project whose checkout is not made yet (`{:checkout, state}`). It
picks the account with the most allowance left, declares the agent row, writes its own row
(`main_starts`) `starting`, asks the `Scheduler` for a lease of class main session with that
row as its holder (`Mains.Work`: live while the start is under way and while its agent row may
hold a process or a move of it is under way), stores the brief from the caller, marks it by
`launch` and starts the session interactively in the checkout with the app's MCP config. A new
checkout is a folder Claude Code has not seen, so it shows the trust dialog, and the imports
dialog when its `CLAUDE.md` imports a file outside it; the checkout is the one the app
configured, so the operator's rule has the framework press both (`trusted: :checkout`,
"Startup dialogs", F-286, F-313). A startup dialog that still waits on a person (a start's
menu, or a rule's press that was unknown) makes the start answer `{:unknown, {:dialog,
kind}}`, and its row runs once the agent row does. A row a restart left `starting` is settled by the agent row of its call, or refused
`interrupted` at its deadline. A start refused once its brief was stored settles that one row
`ended` (`Mailbox.settle_row/3`, by its uuid), so it never goes in with a later start, while
other rows to the name stay queued (F-141's new-4). The app names a main session's model (its
launch's `model:`), and `start_main` takes an optional `model` that overrides it (new-8).

**An answer at a busy store** (F-945, `MainAnswers.tla`). A start waits for up to two answers:
its lease's, then its call's. Each comes once, and `Mains` writes the start's row as it takes
one. A write that meets a busy store did nothing, so `Mains` keeps the start's wait and puts the
answer back in its mailbox, behind the later ones. The caller is answered after the write, once.
Two answers can cross: the `Scheduler` grants a lease and then ends. The one read first takes
the start, and the other is dropped. A start that `Mains` refuses itself (no lease, no brief)
gets that refusal as an answer to itself, so its write waits for the store in the same way. When
`Sessions` answers `store_busy`, it made nothing. `Mains` then refuses the row, which frees the
lease, and answers `{:unknown, :store_busy}`: the caller may ask again at once.

A stale `index.lock` in the checkout (a git command a restart cut) or a fetch that failed is a
state a view shows (`locked`, `failed`, with its reason); the framework never removes a file in
the checkout it did not write, and a person clears it. A pull a lock held back stays owed, and
the read after the person clears it pulls (F-141's new-6).

**A checkout under the project's name** (F-156, `Checkout.tla`'s `RenameOld` and `Repair`),
which a build before the directory names made, goes to `<home>/checkouts/<dir>` once, before
anything clones one there (`OneCheckout`), and only while no agent row of the project, nor
any whose cwd is the old checkout, may hold a process (`NoSessionMoved`). Until then the
checkout reads `old`, with the sessions that hold it as its reason, a start in it is refused
`{:checkout, "old"}`, and each read tries again. Claude Code keys what it keeps of a working
directory by its path, so the rename first moves each account's `projects/<encoded old
cwd>/` and the home's memory folder of it to the new path's, entry by entry and never over
one (refused `{:both, path}`), dropping the account's memory link for the next start to make
again, then renames the checkout last, so a restart part way finds it at its old path and
does the rest. Each worktree made from it still names the git directory at the old path:
every read runs `git worktree repair` while one does. The rename is an act in `Acts`
(`rename`, verified with its paths, or failed with each new reason it waited for).

**An import** (F-156): `bin/caf-import <home> <account> <source config dir> [--map <old
cwd>=<project>]... [--name <session id>=<name>]... [--meta <session id>=<json>]... [--db
<path>]` moves an
app's existing Claude Code conversations onto a new host's framework at once
(`Mains.Import`). It copies, never moves, each conversation of a mapped cwd into the
account's `projects/<encoded checkout>/`, with the directory and `session-env` entry beside it,
so `--resume <id>` in the checkout finds it; that cwd's memory into the home's memory folder
of the checkout; and `settings.json`, `CLAUDE.md`, `agents/`, `commands/` and `skills/` where the
account has none. A setting of a copied `settings.json` that names an absolute path this host
lacks (a hook's command, an additional directory) is kept as it is, never rewritten, and the
report names each, its key and the path (F-177). The login stays the account's own. The
checkouts' paths are read from `Mains`' rows in the app's tables (`--db`, by default
`<home>/caf.db`, F-177), so the app starts once on the host first. It is refused while any
agent row of the account may hold a process (`{:running, names}`), and while a Claude Code a
person runs by hand on the account's or the source's config directory may (F-177): their
`sessions/<pid>.json` are read as the `Registry` reads them (`Registry.running/3`), each pid
checked by its start time, never by its name, `{:running, pids}`, and one `ps` lists whose
start time is not known (a file half written) `{:may_run, pids}`. And it is refused with
nothing copied for a file that is there and differs.
Each conversation copied is a manifest file, `<home>/imports/<account>/<session id>.json`,
written last, so a second run says it was imported already. At each start `Mains` has
`Sessions` write each named one as a main session's row, `stopped`, reason `imported`, with
its project, session id, account, checkout and `meta` (`Sessions.import_main/4`), before it
declares the config's main sessions, so the app's start-or-resume finds a session to resume
(`start_main` refuses `{:running, name}`) and `resume_main` takes it up through the
`Scheduler` and the startup dialogs as any resume, with the app's model the first time. The rows go
through `Sessions` at the start, not by a call into the running app: the app runs no named
node, and an import on a new host comes before its sessions ever run.

**A resume** of a main session whose process ended (`Mains.resume_main/3`) is new work: it
writes a start's row and asks the `Scheduler` for a lease of its own, class main session
(always admitted), as a start does, then resumes it in the checkout with its session id and the
model its row keeps (F-141's new-5); its row in `main_starts` names the session id it resumed
(`resume`, F-143's new-5). It runs on the account its agent row names (F-177, `Move.tla`'s
`ResumeHere`, with `Resumes`): a conversation lives only in the account it ran on or was
imported into, and `--resume <id>` on another finds none (`Break_Move_ResumeOnPicked` fails
`TranscriptKept`). Only when that account is refused, not prepared, logged out
(`Accounts.login/2`: Claude Code never ran there) or with a window spent (`allowance:`, the
`Scheduler`'s own gate), does the resume go to the account with the most allowance left among
the others not refused, in one act: the conversation copied there as the `Mover` copies a
move's (`Transcripts.Copy`: the transcript, the directory beside it and `session-env`, each
whole), an act `copy` in `Acts`, then the resume under the same session id. A copy refused
leaves the agent row stopped on its own account, the start refused `{:copy, reason}`; with no
other account, the resume is refused `{:account, account, reason}`. A delegate's resume, after a
kill and with its word to go on after a limit, chooses its account the same way by `usable`
alone, the app's flag among it (F-209): a flagged own account moves the delegate, its
conversation copied to the account the pick finds; with none usable the resume is refused with
its own account's reason, `{:app, reason}` for the app's. No resume runs on an account the app
flags (`Move.tla`'s `NoResumeOnRefused`). The operator's `resume` tool of a main session claims its state in
`Acts` (`Mains.fix_state/3`: its status, session id and last process) and calls `resume_main`
with it, which acts only while that state is still the row's (F-144). A state not `stopped` is
refused `{:not_stopped, status}` before the claim (F-149), and leaves it unclaimed. One
exception (F-692): a row `refused` because the hold refused its resume before any process ran,
reason `{:scope_loaded, unit}` or `{:scope, output}`, is taken up with the id in its `resume`
column, its `session_id` being empty, and only when that transcript is on the row's account
(else `{:no_transcript, account}`). A move's resume needs
none: the start's lease lives while a move of its session is under way.

**A permission request** of a main session is the `PermissionRequest` `Intake` holds for its
session, as an interactive delegate's is (F-146's new-5, built in F-147). The operator's
`answer` of one claims its state (`Mains.fix_state/3`, which also names the requests held) and
calls `Mains.answer/5` with it, which goes to `Intake.answer/4` only while that state is still
the session's and the request is held. `MCP` checks the id against that state's `held` before
the claim (F-148), so an id the session does not hold is refused `{:not_held, id}` and leaves
its state unclaimed. A person may answer the dialog on its screen first.

**An interrupt** of a main session's turn (F-258) is the operator's alone, as a delegate's is its
parent's (`Team.tla`'s `MainInterruptedByOperatorOnly`). The operator's `interrupt` claims the
state an interrupt reads (`Mains.fix_state/3` with `fix: :interrupt`), which also names
`offset`, the newest hook event `Intake` stored for the session, so each turn is a new state. An
answer's or a resume's state has no `offset`: a main session writes many hook events, and none
of them should refuse a person's answer as moved. It calls `Mains.interrupt/3` with it, which presses Escape through
`Inlet.interrupt/3` only while that state is still the session's, as an interactive delegate's
interrupt does. It answers what the screen shows after the press: `{:ok, :sent}` once the turn
ended, else `{:unknown, reason}`. With no turn running no key goes, and it is refused
`{:screen, reading}`, as a delegate's is. A session whose agent row is not `running` is refused
`:gone` before the claim. The interrupt's state also names `interrupted`, the newest of the
operator's interrupts of it whose act ran and settled (F-270, `Team.tla`'s FixActs and
`InterruptRetryOpen`): an Escape that reached a screen that went on running writes no hook
event, so without it the first interrupt's settled claim refused the next as claimed until one
came. Now the next is claimed on a new state once the first settled; while the first is under
way the state is the same and a second is refused as claimed; a claim a restart cut moves
nothing, since its key may have gone. After an interrupt that ended the turn the next is
claimed too, finds no turn running, and is refused `{:screen, reading}` with its claim let go.
A delegate's state names `interrupted` too (F-294, `Delegates.fix_state/3`): the newest
interrupt of it, by its parent or the operator acting as its parent, whose act ran and settled
(`Acts.newest_acted/3`, which `Mains` reads too), so an interactive delegate's second
interrupt is claimed once the first settled. Every fix of a delegate reads that one state, so
an interrupt and an end claim one key (F-569, "Claim"). `Team.tla`'s
`Retried` and `InterruptRetryOpen` cover every agent, and `Break_Team_DelegateRetryBlocked`
keeps a delegate's state and fails.

**Its end** (F-143, `Team.tla`'s `MainEnds`) is the operator's act alone: `end(agent)` of a
main session, the operator's grant on the one `end` tool for every kind (F-519), then
`Mains.end_main/3`, which `Sessions.end_main/3` does. It is refused while a
start of the name is under way, but for a start whose call answered and whose agent row waits
on a startup dialog (F-231, `Dialog.tla`'s AskEnd): that one is ended as a stop of a row on a
dialog ends it (below), and the start is refused, `ended`. It is refused while any delegate of
it has not ended (`{:delegates,
names}`), so no delegate is left with no parent; `Sessions` checks that and moves the row in one
step, and refuses a delegate's start under an ended main session (`{:parent_ended, name}`). A
running session is stopped by SIGTERM once idle, as any stop; a row with no process is ended at
once. The row keeps the end asked (`end_asked`, F-144, `Team.tla`'s `EndSettled`): a stop that
answered unknown, its process outliving the stop's deadline, leaves the row `stopping` with the
mark, and the settle ends it once the process is gone, with no second call; a stop refused, or
cut by a restart before its deadline, takes the mark away with it. One whose deadline passed is
kept as a cut end (reason `end_cut`, F-951, `Start.tla`'s OwedEnd) when its session reads idle:
`Recoveries` ends it, a turn a person begins first takes it back to `running`, and the person may
ask for the end again. No resume takes a row with it. Its agent row is then `ended` (`Sessions.Agents.ended?/1` holds for it), so the app's end
of an owner's services ends every service it owns, kept ones too: a kept service goes to its
owner's parent, a main session has none, and the operator owns nothing. Rows to it are settled
ended, as to any agent that ended. Its name never starts again.

A main session holds, and a view shows:

- its account, tmux session and pane, and whether its MCP tools are connected;
- its checkout: trunk, ahead and behind its remote, and whether it is clean;
- each delegate's worktree: branch, ahead and behind trunk, unpushed commits, uncommitted
  files, and the pull request and stack each is part of;
- the statuses of its delegates and their subagents, its open questions and its stack's checks;
- the command that attaches to its tmux session, and Open in Ghostty.

**Moving it** starts on its own when the account reaches 90 % of its weekly allowance, or with
one press at any level. It goes to the account with the most allowance left. The share step of
`Limits` starts it (F-686, `Share.tla`): the share is its `share:` option (0.9), and each agent
on the account moves once per weekly window, through the `Mover`, while the picked account is
below the share and has more room. An agent moving, limited or showing a dialog is left alone,
and at most `share_cap:` (3) such moves are open at once. The move goes:
1. Drain: no new delegates, background commands or tool calls start. The drain stops what the
   framework starts (decided, F-142's new-2): `Mailbox` and `Delegates` start nothing, and while
   the agent row has a move phase the framework's `PreToolUse` callback (`Mover.pre_tool_use/2`,
   ahead of the app's own) denies a `Bash` call with `run_in_background` and the `Monitor`
   tool, with a reason that says a move is under way. Every account's settings therefore name
   the `PreToolUse` hook.
2. Wait until no background command runs and no `run_delegate` call of the session is under
   way (its report would otherwise be written to a process the move ends). This is read after
   the drain began, so nothing can start after it; a background command is a child of the session's process and ends with it.
   The session file says `shell`, not `idle`, while a background command runs after the turn
   ended, and `idle` once it ends (measured on 2.1.322, F-142), so the idle read of step 3 is
   this wait.
3. End the session by SIGTERM to its pid, by the row's pid and start time, once its session
   file says `idle` (F-114) and no `Mailbox` row to it is `sending`; once the row is `stopping`,
   `Mailbox` neither marks nor hands on a row to it (F-122's new-1: a row marked before the
   stop and handed on after it would start a turn the SIGTERM cuts). Claude Code's shutdown keeps the transcript and fires SessionEnd
   with reason `other`. A prompt through Remote Control that starts a turn between the read
   and the signal is cut off, and what it wrote is kept by the copy in step 5; `Move.tla`
   models this before `Mover` is built.
4. Wait for the old process to exit.
5. Copy the transcript to the other account. Copying after the exit keeps a turn that a prompt
   through Remote Control started before the end.
6. Resume it there with `--resume`, its name and Remote Control on.
7. Ignore the old process's `SessionEnd` that arrives after the new one started.

Running delegates, jobs and services do not hold a move: each runs in its own process and
survives the main session's end. A delegate's report is held in `Mailbox` for its main session until a
process of it runs whose turn has ended, and the hold survives restarts of the framework.

**What the drain waits on, and its bound** (F-690, `Move.tla`'s `DrainBounded`,
`NoMoveOverBlocker` and `Break_Move_UnboundedDrain`). While a move drains or stops, the agent
row's `move_waits` names each blocker: a row being delivered, a `run_delegate` call, the turn,
an open dialog, or a background command with its pid, its command line cut to 120 characters
and when it started (`StuckBackgrounds.Groups`, from `/proc`). `look` and `agents` show them
with their ages. A background command that has a row in `Backgrounds` also has its `task`, which
`stop_background` takes, its `owner` and `looks_like` (`Mover.Background`, F-888).
The framework's own waiter hook is left out, and so is a group below a named command. Where the
groups cannot be read (macOS), each row is named with `unread`, the reason. A move's answer
has the same list, `blockers`, from one read of 5 s at most, so the caller need not wait for
the bound. The `Mover`'s `drain:` option (10 minutes by default) is the bound. Past it,
with a blocker left, the move escalates once: a framework word to the agent names the blocker
and asks it to end or detach it (`Mailbox` delivers that word, and only it, to a moving
session), and a `drain_blocked` symptom in `Watch` names it to the operator. caf ends no blocker
that works; one that only waits is cut first (below). The move's deadline is set from the drain's start. Past the deadline the move is
given up, and its act names what still held it, unless it escalated and only the agent's own
background commands hold it: then it waits for them to end and goes on, or for the operator's
cancel (`move` with `cancel: true`), which ends it refused `{:canceled, by}`. A long run is
named from the start, and only the bound makes it stale.

**A turn after that deadline has a bound of its own** (F-926, `Mover.LateTurn`, `Move.tla`'s
`LateTurnHasItsBound`, `CommandsEndThenMove` and `TurnBoundIsItsOwn`). The end of a command the
move waited for begins a turn, which holds the move too. The first step that finds such a turn
writes its bound on the row: 5 minutes, the `Mover`'s `late_turn:`. Anything that is no background
command counts as the turn: a dialog, a draft, a row being delivered, a `run_delegate` call, a
refused stop. A step that finds only commands takes the bound away. At the bound, a fresh reading
of the session decides, and the move is given up if the turn still holds it.

The bound names its turn by the last reply that ended a turn in the session's transcript. So a turn
that no step saw end does not leave the rest of its bound to the next one. A turn that was cut or
failed leaves no reply, and then the next one has its name. A blocker says since when it holds the
move. The act of a move given up says in `held_ms` how long, and that of a move that went on counts
these turns in `late_turns`, with the last and the longest time.

**A move ends the commands that only wait** (F-888, `Mover.Cuts`, `ScriptCut.tla`, `HeldWait.tla`). Past the
bound, when only background commands hold a main session's move, each step does this before it escalates:

1. **Ask** `Backgrounds.waiting/4` which of them only wait, all in 10 s. One that works or is not known holds
   the move anyway, so then none is ended and the move escalates as above.
2. **Hold** a wait of 24 h in the agent's name for what each waits for. The wait's row says `holder: mover`.
3. **Tell** the agent, with a message that wakes it. A command may be reported as "failed 137". The agent must
   not start it again, since the wait is held and wakes it.
4. **Cut** them side by side (`Backgrounds.cut/6`). The look asks once more, and needs the same thing to wait
   for and the held wait still open.

A refused cut lets its command go on, and cancels its wait without a wake. A command is tried once in a move,
since each try stops it for a moment, and once more when its look got no answer. Then it counts as work. After a cut with no known end the wait stays, so
the agent may hear a run's end twice, and never not at all. When the agent asks for the same wait itself, that
wait becomes its own, and no move cancels it.

The step does all of it in a task of its own, for 70 s or a little more, so no other move waits. Each blocker
says in `cut` what became of it, and `cutting` meanwhile. A cancel is then refused `{:step, :cutting}`. When the
`Mover` ends, `Backgrounds` finishes the cut, and the next `Mover` reads the blockers again.

**A delegate's commands are never cut.** Its report is taken from a turn that ends, so a wait held for it would
end its work. Its blockers say `cut: not_main` from the move's first answer on. That is no fault.

**How `Mover` does it** (F-133, `Move.tla`). A move is an act in `Acts` (act `move`, by the
operator, a delegate's parent, the agent itself or any main session, a heal, `Grants.may_fix?`
with `:move`, F-685), claimed by the `Mover` and not by the caller's turn, on the session's
state, then marked acted, then the phase written on the agent row, `draining`, with the
accounts, the act and a deadline; a restart goes on from the phase. A move's state is the
process (its pid, start time and account) and the count of its moves already ended (decided,
F-133's new-5): a second press while a move runs is refused (`{:moving, phase}` by the row, or
`{:claimed, by}`), and a press after a move that was given up is a new state, not a second
claim of the first. While the row has a phase, `Mailbox` marks no row to the session by the
stream or the waiter, `Delegates` starts no delegate under it and takes a delegate's end for the
move's, not a kill, and `Sessions` does not end it. "No new deliveries" means no row that
would start a turn: a `run_delegate` call already waiting still takes its answer, inside the
turn that called, since the drain waits for that call (decided, F-133's new-8). The drain is
clear once no `Mailbox` row to it is `sending` and no `run_delegate` call of it waits
(`Mailbox.awaited/3`). A wait ends with the process that serves it, and an interactive session's
waits end once its turn is read ended (F-798): a call whose client gave up is not seen to go, and
would hold the drain to its own deadline.

`stopping` is `Sessions.stop` `for: :move`: an interactive session's
SIGTERM as above; a delegate's is SIGTERM too, by its record, once `Stream`'s fold reads its
turn ended and no row to it is sending, since an `end_session` would settle its queued rows
ended. A stop refused while a turn runs is asked again only on a `registry:` or `stream:` cue.
`copying` copies `<config>/projects/<cwd>/<session id>.jsonl`, the directory of that name
beside it and `<config>/session-env/<session id>` (the one other per-session file 2.1.322
keeps, F-133's new-4), each whole under a temporary name and renamed, once the row is free (its process
gone by pid and start time and its socket dead); `resuming` reads the other account by
`usable:` again (F-210: the app may flag it while the drain and the stop take up to the move's
deadline). An unknown (`claude auth status` cannot tell, say) decides nothing: it is asked
again at the `Mover`'s step (5 s) and each cue, up to the resume's own deadline (`resume_wait:`,
5 minutes by default; F-211), which the row's `move_deadline` holds from the phase `resuming`
on, so a restart reads it; a way back writes one of its own (F-581). The same deadline bounds
every other unknown of the resume (F-212): the app's launch (a part it needs has not started),
`Mailbox.launch/4`'s mark, the own word's store, no first line for a headless resume, and a
`Sessions.resume` answered unknown whose row then reads free, `{:resume, why}` (F-581). A
row still `sending` is asked again but never taken as a refusal: `Mailbox` settles it once the
row is free. Then the resume is `Sessions.resume` on it
with the same session id and the app's launch for the agent (a delegate's from
`Delegates.launch/3`), the row's own options and model taken again. The app's launch is given
the `Mover`'s bound, `launch_timeout:` (30 s by default, F-581), which the delegate's launch and
`MCP.issue/3` share: a busy host held `MCP.issue/2` past a fixed 5 s. An interactive session's
first due row goes in as the resume's prompt (`launch`, "Delivery"; F-137's new-1), since the
resumed process has no waiter until a turn of it ends; a row still `sending` settles first. A
headless one's goes as its first line by stream, which Claude Code headless needs before it
writes its init (F-152); with no row due, the move first stores a word of its own, a notice
from `framework` under `move:<agent>:<deadline>` ("This session was moved between Claude
accounts. Go on with your task from where it stopped."), so every headless resume has a first
line (F-193, `Move.tla`'s `Headless`). The key is the row's `move_deadline`, so one resume
stores one word; a word stored for the target's resume and not delivered is due again, and the
way back carries it.
The `Mover`'s own process only answers calls and reads cues (F-573, `Move.tla`'s `Calls`).
Every slow step runs in a task of its own, one per row at a time: the account's pick and its
`usable:` check (`claude auth status`), the drain's reads, the stop, the copy, the app's launch
and the resume. A move call checks the row, claims the act, starts the pick and answers at
once, `{:ok, %{act: id, from: account, to: account}}`, `to` nil while the pick is under way; a
refusal of the pick settles that act, which the caller reads. A second call while the pick runs
is refused `{:moving, :begin}`. A call the `Mover` takes after its caller's bound has passed is
refused `{:refused, :late}` and begins nothing. A cue that comes while a step of its row runs
waits for that step's end, the strongest one kept. As the move ends, a usage limit read on the
account it left is cleared, its counts kept (`Limit.tla`'s `Foreign`), so the moved row is not
shown limited.
The copy leaves the memory: Claude Code keeps a working directory's agent memory once per
account, in `<config>/projects/<cwd>/memory/`, and a move would leave it behind. So the memory
lives once per checkout or worktree in the home, `<home>/memory/<cwd as Claude Code names
it>/`, and before every start or resume on an account `Sessions` makes that account's `memory`
a symlink to it (`Sessions.Memory.link/3`, F-155): a folder already there is moved in once
when the home's holds nothing, never written over, and a start whose account and home both
hold files is refused `{:memory, {:both, …}}` for a person to merge; a file or a link elsewhere
is refused and left as it is.
Each failure settles on one account:

- the drain or the stop not done by the move's deadline, or by a later turn's own bound once the
  move escalated (F-926), while the old process runs: given up,
  the session runs on on its account, the act `failed`, its reason `{:timeout, phase, held}`,
  where `held` is the row's blockers as they were (F-690, F-798);
- the old process ending by itself during the move: the move goes on from the copy;
- a stop whose process outlives its deadline: the row stays `stopping` for `Recoveries`, and
  the move goes on once it is free, whatever the deadline;
- the copy or the resume refused on the other account, `usable:` refusing it at the resume
  included (the app's flag, `{:app, reason}`), or an unknown of the resume past its deadline
  (taken as a refusal, `{:unknown_past_deadline, reason}`, F-211; `reason` names the unknown
  that ran out, `{:usable, _}`, `{:app_launch, _}`, `{:launch, _}`, `{:word, _}` or
  `:no_first_line`, F-212; a scope unit still loaded is such an unknown, `{:scope_loaded,
  unit}`, F-573, and while it is waited out the act's detail names it, `waits_on`, F-589): the
  act `failed`, its `answer` the account that refused it, and the way back
  (F-581, `Move.tla`'s `MoveBack`) resumes the session on its own account, where its transcript
  is, under a `resume_wait:` deadline of its own, an unknown of it past that deadline a refusal
  as well;
- that resume refused too: no process of it runs. The fault ledger has an act `move` `failed`,
  reason `{:stranded, why}`, its detail naming whom it told (F-581, `MoveEndsKnown`): a
  delegate's parent gets a notice once, naming the agent, both accounts and both reasons
  ("Delegate app-unit runs on no account. Its move from work to spare failed: …. Its resume back
  on work failed too: …. Its conversation is on work."); a main session's word is that row
  alone, since `Mailbox` delivers nothing to the operator. The agent row is left `stopped` with
  its session id (F-692, `MoveLeavesResumable`), on the target when the move failed at its
  resume, else on its own account, whichever holds the transcript. It is left down only while
  it is free, so it has no process, no start in flight and no move phase (F-687,
  `StrandedIsDown`). A plain resume takes it up, as for a process that died: a delegate's
  parent's `resume`, or `Mains.resume_main/2` (`StrandedResumes`);
- an agent at a usage limit (F-191, "Usage limits"): its copy or resume refused leaves its
  process gone, never resumed on its own account, which is at its limit; the act `failed` is
  the limit's healer's `limit` prompt, and at the reset its word resumes it.

A resume is asked again only while the row is free, and `Sessions` starts no name whose process
may live, so a restart never runs two. Each `Sessions.resume` a move asks carries its caller
deadline (`resume_timeout:`, 30 s by default; F-687, `Move.tla`'s `Slow`): a call `Sessions`
takes after it starts nothing, so once the resume answers unknown, a row read free stays free,
and a row `Sessions` wrote is waited for and adopted when it runs (`NoSecondLaunch`). On one
host at most `launches:` steps that may launch run at once (2 by default): the copy, the resume
and the way back. The others wait their turn in order, and the resume's deadline is written in
the step that copies, so a row waiting its first turn spends none of it. Background commands (step 2) are read by the stop's idle
read, through the session file (F-133's new-1); a move whose background command outlives its
deadline is given up.

Its chat is never archived.

**Startup dialogs** (F-140, `Dialog.tla`). Any session the framework starts interactively, a
main session, an interactive delegate or a move's resume, may stop before its first turn on
Claude Code's own dialogs: the folder trust dialog, then "Allow external CLAUDE.md file
imports?" when the project's `CLAUDE.md` imports a file outside its folder. Neither sends a hook
event, and on 2.1.322 no session file exists while one is shown, so `Registry` sees nothing.
While an interactive start has no session file, `Sessions` reads its pane through the `Inlet`;
`Screen` reads each dialog's kind, its options by label, the selected one, and the imports
dialog's external paths. On 2.1.322 a path wider than the pane is shortened in its middle with
`…` on one line, never wrapped; `Screen` reads it as one path and names it among `shortened`
(F-144's capture). A dialog makes the agent row `dialog`, with the dialog on the row and
a cue: not started, not idle, and not free, so the `Scheduler` counts its lease held and a view
shows why (`Sessions.Agents.dialog/1`). The start's deadline does not end it, and a restart
leaves it waiting.

The pane is read as the row's Claude Code version draws it (`claude --version`, read before the row
is written), so a start whose version read failed reads no dialog (F-404's new-1). Such a start
reads its version again at each check while it waits, one read at a time in a task, and the
dialog is offered once the version is read (F-410). A read may fail for good: a start whose
version is still not read at its deadline answers `{:unknown, {:release, why}}`, and its row is
`unknown` with reason `release`, never `orphan`, since its pane may show a dialog no one read; a
starting row a restart left is settled the same way. A read that answers after that is written
on the row, and the next read of its pane finds the dialog. The start is not refused at a
failed first read: nothing is held then, but a load spike that slows `claude --version` past
its 5 s bound would refuse a main session's start and drop its brief. The row keeps the
launch's `claude` path, so a version still not read once the call answered (a start confirmed
with no dialog, say) is read again at a settle of the row, running or unknown, after a restart
too (F-424), and a running row's on each look interval as well, so a quiet one needs no cue
(F-426); until then the `Inlet` types nothing to it.

A read of the pane that fails is not a screen with no dialog (F-410's new-1). The pane is read
through the row's viewer, which may not have opened or may be gone, and the `Inlet` may not
answer. A start whose pane read at its deadline fails answers `{:unknown, {:viewer, why}}`, and
its row is `unknown` with reason `viewer`, never `orphan`; a starting row a restart left is
settled the same way, and a later read of the unknown row's pane finds its dialog (F-424). Nor
is a screen `Screen` does not recognize, which may be a dialog a new Claude Code version draws
differently: a start whose pane shows one at its deadline answers `{:unknown, {:screen,
{:unrecognized, release}}}`, and its row is `unknown` with reason `screen`, never `orphan`; a
starting row a restart left on one is settled the same way (F-426). Only a read that recognized a
screen with no dialog makes an orphan.

Nothing answers a startup dialog on its own but the operator's rule below. The app may give
`Sessions` a callback, `fn kind, options -> {:answer, label} | :ask end`, asked once per kind;
its default asks, and the example app asks. On `:ask` the start answers `{:unknown, {:dialog, kind}}` at once and the row waits.
The answer comes from outside, by the option's label: `Sessions.answer_dialog/5`, which the app
calls and the operator's tool `answer_startup` calls (the operator's alone). It is marked on
the row before its press, and the `Inlet` presses it checked: the pane still shows that dialog,
the press lands on the chosen option, and the dialog leaves; otherwise refused (nothing went)
or unknown. No key goes until the dialog has read the same for `Inlet.settle/0` (1 s, F-246,
`Press.tla`): Claude Code draws a dialog again about 150 ms after its first draw and sets its
selection back, which the screen does not show when no key came, and a press before then is
lost and its Enter may confirm the first option. A dialog that never reads the same that long
within `see:` past the settle is refused `unsettled`: no key went. A clock the dialog draws is
not a change (F-664, `Screen.still/2`): 2.1.322's auto mode confirm counts down to an automatic
denial on a line it draws again every second, as often as the settle, and never moves the
marker, so the settle compares the dialog with that clock left out (`Press.tla`'s
`PressedInTime`; `Break_Press_ClockCounts` counts the clock and never presses). Then each of
its two reads,
the marker on the option before Enter and the dialog's leaving after it, waits up to the
`Inlet`'s `see:`, the config's `press_see` (F-242). That
`see:` has one owner, the `Inlet` (F-245), and each bound that waits on a press is the one
below it plus a stated margin: a tmux command's (`Shell.bound/1` of the server's timeout:
the timeout, the wait between TERM and KILL, and the wait for the exit), the `Inlet`'s
(`Inlet.press_bound_at/2`: the settle (F-246), three reads, the seven tmux commands a press
runs, and 1 s), the press's `timeout:` (`Inlet.press_timeout/1`, and 10 s in the `Inlet`'s
queue and 1 s for the answer), and `Sessions`' call (`Sessions.press_wait/1`, and 5 s). The
tree computes the press's `timeout:` once, from the options it starts the `Inlet` with, and
gives it as `press:` to `Sessions` and to every caller of a press: the inbox, the `Limits`
press, `Mains`, `Delegates` and the `Mover`. No caller asks another process for it first,
since a busy process would make that ask the call that times out (F-828, F-828b). The inbox,
the app's `CodingAgentFramework.answer/4` and the
operator's `answer_startup` run in the caller's process and add none, so a press past every
bound answers the `Inlet`'s unknown. A stop's exit press (F-231) is bounded the same way
(F-248): the stop's own steps plus `Sessions.press_wait/1` of its `press:`
(`Sessions.stop_bound/2`), so no
caller of a stop names a number shorter than that; a caller's own deadline (`within:`, the
operator's end of a main session, a move's stop) wins, and a press it cuts answers
`{:unknown, {:cut, :end_press}}`. The `Inlet` runs one call at a time, each in a task, so it
answers the others meanwhile (F-249, `Inlet.tla`). Each call carries its deadline, the
caller's timeout less the 1 s for the answer. A press starts only while its bound fits before
its deadline; one still queued past that is answered `{:refused, :busy}` at once and never
made. A pane gone after the Enter, as "No, exit" leaves it, is the dialog left, answered at
once. The press runs in a task whose answer comes back as a message, as `Mailbox`'s
hand-on does, so `Sessions` answers other calls meanwhile, the mark `pressing`; a row whose
press is under way is not read again until it answers (F-144). Each answer is an act in `Acts`
(F-144): actor the person (the operator's tool names the operator) or the app (its callback,
actor `app`), target the agent, state the row's start, the dialog and the mark the answer is
taken from, so each is answered once. A kind with any mark is never pressed again, and a mark a
restart finds `pressing` is `cut`, its act settled unknown. A person who sees the pane still
show that dialog with its first option selected clears a cut press once
(`Sessions.clear_dialog/4`, which reads the pane again and clears the cut act in `Acts`): it is
`cleared` and may be answered once more, checked as any press, and a press of it cut again is
`unknown`. While the row waits its pane is read again on an interval and at each cue, so the
next dialog becomes the row's; past the dialogs the session file names the process and the row
runs, as a start's confirm makes it. "No, exit" ends the process, and the row is `stopped`. A
person may give up a start without answering: `Sessions.stop/3` of a row on a dialog, or the
operator's `end` of a main session on one, presses the trust dialog's exit option, `No,
exit`, as a person's answer, checked, an act in `Acts` (F-231, `Dialog.tla`'s EndPress). A
dialog with no exit option (the imports dialog, a start's menu), one whose answer is marked, or
a press that did not end the process, gets SIGTERM to its held program's record
(`Holder.Process`, F-144; EndTerm). The row is `stopped` once its process is gone, or `ended`
for an end, and from the ask on it is never confirmed running: a session asked to end runs no
later turn (NoTurnAfterEnd), and an asked end ends or answers unknown (EndEnds).

**A worktree the framework made is trusted before the start** (F-255, `Trust.tla`). Claude
Code 2.1.322 shows no trust dialog in a folder whose real path its account's `.claude.json`
marks `projects[<path>].hasTrustDialogAccepted: true` (a symlinked form of the path is not
read; a folder above a git root does not count; a subfolder of a marked one does). It has no
launch flag or setting for an interactive session's trust. So an interactive start in a
worktree under `<home>/worktrees` writes that mark on its account (`Accounts.trust/3`) once the
tree is set up and before the hold, at every start and resume there, so a move's resume marks it
on the new account; the row's `worktree` says `trusted`, `trusted already`, or why not. Never
for a project's own checkout or any path outside the worktrees, and not for a headless start,
which meets no dialog. Claude Code rewrites the whole file from a read made just before each
write, under the lock `.claude.json.lock` (a directory made by mkdir), and writes without the
lock after about 1.4 s of waiting on it; a plain read-modify-write loses its keys or the mark
(`Break_Trust_Plain`). So the mark takes the same lock, never waits on it, and holds it for one
read and one write: `{:refused, :locked}` while it is held, and refused, writing nothing, when
the file is not there or not JSON. A mark not written leaves the trust dialog to the
operator's rule below.

**A session's due directory is trusted before the start** (F-749, `Trust.tla`). Each
interactive start adds the session's due directory, `<home>/due/<name>`, with `--add-dir`.
Claude Code 2.1.354 asks about an added directory no mark covers before the first turn
("Adding a new directory:", kind `add_dir`), and a Yes holds for that session only. It skips the
dialog when `.claude.json` marks the directory, by its given or its real path, or a folder
above it, with the same `projects[<path>].hasTrustDialogAccepted: true`. So each interactive
start and resume marks its due directory on its account (`Accounts.trust/3`, root
`<home>/due`), after closing the side panel and before the hold, under the same lock. The start
goes on when the mark is not written, and says so in the log. No other added directory is
marked, and no rule answers the dialog: a start that meets it waits on it.

**The framework trusts the folders it starts sessions in** (F-286, `Dialog.tla`'s Rule). The
operator's rule names two kinds of folder, and nothing else: a worktree the framework made for
the start (a `worktree:` launch), and a main session's checkout the app configured (`Mains`
names it by `trusted: :checkout`, which `Sessions` refuses on a delegate or a worktree's start).
The row keeps which (`trust`: `worktree`, `checkout`), and a resume in the same folder keeps
it, a move's among them. The trust dialog of such a folder is pressed by the framework itself,
"Yes, I trust this folder", and so is its imports dialog, "Yes, allow external imports"
(F-313: asked whether the framework should answer the imports dialog itself in the folders it
already trusts, the operator answered "Yes, same scope as trust"). Each goes before the app's
callback is asked: one act in `Acts` per dialog, actor `framework`, its state the dialog's
kind and its detail the rule and the folder (`why: operator_rule`), marked on the row in the
same write as the dialog, so no view shows it waiting, and checked as any press. The start then
goes on to its confirm. A dialog with no such option, or a press refused before its mark, is
left to the app or a person; a press unknown or cut is a person's, as any, and is never made
again by the rule. Any other folder's trust and imports dialogs, and a start's menu, wait on
the app or a person as before (`Break_Dialog_TrustAny`, `Break_Dialog_ImportsAny`). The press
itself trusts the whole repository:
2.1.322 writes the dialog's answer under the git root's real path, the project's checkout for a
worktree (F-255's measure), which the rule names too. The mark above stays first in a
worktree, since a dialog that never shows needs no press; the rule is the press it was the
fallback for. `.claude.json` is never written for a checkout: the press has no lost update.

**The framework passes a new account's onboarding** (F-499, FEAT-112, `Dialog.tla`'s Rule with
`FirstRunKinds`). Claude Code 2.1.322 runs an onboarding at an interactive start while its
account's `.claude.json` lacks `hasCompletedOnboarding: true`, which it writes only once the
onboarding ends, before the trust dialog: the theme picker ("Let's get started." and "Choose
the text style that looks best with your terminal", unnumbered options, the `❯` on the theme in
use), then, on an account that needs no login, "Security notes:" with "Press Enter to
continue…" (F-499's captures). The theme it picks goes into the account's `settings.json`, not
`.claude.json`. Neither screen has a rule or a box, and before F-499 `Screen` read neither, so a
start on one sat `unknown` (reason `screen`) until a person pressed Enter in its pane. `Screen`
reads them as kinds `theme` and `security_notes` (the notes' one option is their footer), only
before the session file, as a start's menu is, and only the onboarding's picker: the one
`/theme` draws on a running session has another title line. The operator's rule presses each
one's selected default, in any folder, the act's detail `rule: first_run`, as it presses the
trust dialog, checked, at most once a start. Any other screen a start meets is as before: a
menu waits on a person, and one `Screen` does not recognize makes the start `unknown`, reason
`screen` (F-499's new-2). The login screens of an account not logged in are such screens.

A numbered menu no rule names that a start meets before its session file (an onboarding menu
on a new account, F-203) is a startup dialog too, kind `start_menu`, which no callback answers.
A new account's onboarding may show several such menus in one start, so a start's menu is
keyed by its read, not its kind (F-206, `Dialog.tla`'s reads): the row keeps the read that
found it (`at`) while the pane shows that menu, by its title and options, and its answer is not
sent; any other menu, or one read after its answer was sent, is a new read. Each read is its
own prompt and its own act, answered by a person and pressed at most once; an answer names its
read (`answer_dialog/5`'s `at:`), so one meant for a menu that has gone never presses the next.
The trust and imports dialogs show once a start, so for them a read and a kind are one key.

**The handover** (F-788, `Handover.tla`). The app may declare `handover: %{release:, agents:
%{name => %{model:, account:}}, first: [], last: [], settings: false}`: the Claude Code release it
wants and, per main session, the model and, optionally, the account. With no `handover` there is no
`Handover` process at all. `Handover` hands each named agent over, one at a time and each at a
safe moment, by the `Mover`'s refresh (`Mover.refresh/5` with `account:`), and verifies each.
A refresh is verified only by a drawing its new process made (F-899, `Move.tla`'s `BaseRead` and
`JudgedOnOwnReport`): the session's status file outlives the old process, so the first drawing
read is the base, its digest (`line_digest`) on the row, and one that differs is the report.
With `restart: true` a refresh restarts the session in place, on the row's own release, model and
account, so that it reads the settings only a start reads (F-899, `Move.tla`'s `Restart`). The
report's release alone ends it, and the act's answer names the model reported.

With `settings: true` the queue asks for that restart by itself (F-895, `Handover.tla`'s
`Declare`). It is `false` by default, so no app sees its mains restart by a default. A main asks
only when its release, model and account are right and `settings_state/1` reads it `:old`; `:unknown`
and `:overridden` never ask, since a restart helps neither. A main not judged yet waits. Each old key
is tried once for each value declared: the row's `settings` keeps the keys of the last hand-over done.
The settings are no part of the target, so a declaration made during an act hides no failure of it
and releases none. An open held wait (F-888) does not stop a restart, since its wake reaches the
new process. Each restart asked for is one log line, with the agent and the old keys.

The rows of `Handover` survive a restart. It is the last part of the tree, so its end restarts no other
part.

`Handover.rows(handover)` answers `{:ok, rows}` or an unknown. A row is `%{agent, state,
reason, since, attempt, target, facts, act, passed, settings}`. `target` and `facts` are `%{release,
model, account}`; with no `account` declared, the agent's own account is right. `passed` is
`nil` or `%{by, at}`. Its cue topic is `handover`, sent on each row change. The states and their
reasons:

- `:current`: its facts read the target. Its reason is `nil`, or `{:still_old, keys}` for settings a
  restart did not change.
- `:waiting`: `{:behind, agent}` (an agent before it is not settled, or another agent's act is
  under way), `{:held, agent}` (a failure holds the queue), `:not_running`, `{:not_read,
  :release | :model | :account | :settings}`, or why the last stop was refused, each by its own name:
  `:turn`, `{:background, id, summary}`, `:sending`, `:draft`, `:dialog`, and `:not_begun` for
  an act the `Mover` swept as not begun.
- `:handing_over`: `:stopping`, `{:verifying, since}`, `{:stopping_new, reason}` (a wrong new
  process, stopped on its safe read), `:returning`.
- `:done`: it reported the target in force now. Its reason is as `:current`'s.
- `:failed`: `%{outcome: :back | :down | :kept, new: reason, old: reason | nil}`. `:kept` means
  the process was never touched: `new` is `{:refused, why}` and `old` is `nil`. Every outcome
  holds the queue.

A person acts on a held queue by `Handover.retry(handover, agent, by:, attempt:, timeout:)`,
only on `:failed`, or `Handover.pass(handover, agent, by:, attempt:, timeout:)`, on `:failed`
or `:waiting`. `attempt` is the one the person saw, so an old button press cannot act on a newer
attempt. Both answer `{:ok, row}`, `{:refused, :no_agent | {:state, state} | {:attempt, now} |
{:sqlite, :busy}}`, or `{:unknown, reason}`.

## The delegate protocol

A main session calls `start_delegate(project, branch, model, brief)`. The framework:

1. checks the project, the branch name, the cap of delegates, and any worktree already at the
   path (reused only when clean, on the branch, and held by no live agent);
2. picks the account with the most allowance left;
3. adds the worktree and runs the project's declared setup in it, so a fresh worktree has its
   dependencies and build state before the first command;
4. stores the brief as a row in `Mailbox` under a uuid it chose, from the parent, before the
   session exists, so it is the first row to it, and has `Mailbox` mark it `sending` by
   `stream` for the start; starts `claude` headless, held by dtach, with `--session-id` set to
   an id the framework chose, writes the brief into its stdin right after the hold, opens a
   viewer of its event log tagged with the session, project and unit, and confirms the start
   by its first event naming that id, which Claude Code writes only after it read that line
   (F-152); the brief's row settles by its replay, as any `stream` row;
5. hands its last message to `Mailbox` when it stops, as the reply to the brief's uuid. When a
   restart lost the stop event, it hands on the transcript's last reply instead, and ends the
   delegate only after the delivery settled. The delegate's row moves from running to finished
   once, by its Stop event or by its transcript's last reply, whichever comes first; a later
   one is ignored. The report is then a delivery like any other ("Delivery"): to the parent's
   waiting Stop hook, held while no waiter is connected, its row in `Mailbox` marked sending
   before the waiter is answered and, after a restart, settled from the parent's transcript once
   the parent's turn that took it has ended: delivered if the report is there, due again if
   not. The row's uuid is the mark the transcript shows. `Delegates` keeps only whether
   `Mailbox` took the report (`held` with its text until it does, then `taken`), and hands it
   again at each cue until then;
6. resumes it once when it is killed before its last reply, and reports a second such kill
   instead of retrying. That report is held and delivered like a finish. A kill after the last
   reply is a finish, read from the transcript.

**A turn at a usage limit is not the report** (F-186's new-1, built in F-187; `Limit.tla`'s
`Report`). Claude Code headless ends a turn at a limit with a `result` whose `api_error` is
`usage_limit_reached`, and exits 1 at once (F-181). `Delegates.Turn.next/2` reads it as
`:limited`: no report, the brief's turn still open, and the exit no kill. At the reset the
limit's healer (`Limits`) hands the word to go on to `Delegates.go_on/5`, which stores it as the
delegate's word to go on (`Mailbox.go_on/4`, first of its rows) under a uuid of the word's key
`limit:<agent>:<until>`, so once per limit, and makes the row's turn that word's; a gone process
is resumed with it as the first line, under the start's lease, as the row's `going_on`, which
`resumes` does not count. A refused one leaves the row `running`, still at its limit, and the
healer asks a person. The word's turn's result is the report, the reply to the brief. An
interactive delegate's turn whose transcript ends with the limit's line, no turn after it, is
read the same way (F-187's new-2, built in F-191): neither a finish nor a kill, whether its
process lives or not; `go_on/5` stores its word, a gone process is resumed with it by launch as
its prompt, and its report is the reply of the word's turn. Before the limit's move the healer
stores the word with no resume (`resume: false`), and the move's resume carries it.

**No `partial` report** (F-184; F-182 had decided one). Claude Code writes a turn's `result`
while a background command of it runs (measured on 2.1.322), so a delegate's report is never
owed behind a hung command, and the healer hands no partial one: `stuck_background` only ends
the hung group ("Metrics and healing"). The turn the command's end begins is Claude Code's own,
told as such, never a second report (`Remedies.tla`'s `OneReport`).

**A second start of a branch** (F-150, `Delegate.tla`'s `StartAgain`) looks up the name's
latest row and its agent row before anything is written. While the parent's delegate of that
branch has a live session, the start answers that delegate with `already: true`, and its brief
is not used. A row with no report whose process is gone does not count as running: the start
goes on as a new row, under the cap that already counts the name, and the old row is history,
never resumed (its `reason` says `replaced`). Its brief and word to go on are settled `ended`
in `Mailbox` first, so the new process takes only its own, and the start is refused `in_flight`
while one is still in flight. A start under way answers it (F-646, `StartQueue.tla`'s
`OneLive`, `Break_StartQueue_SecondStart`): the same parent's second start gets the row of the
first, `again: true`, and nothing is written. A queued row answers `queued:`, its place as the
`Scheduler` last answered it; a row whose call of `Sessions` was made answers `starting:`, its
wall-clock deadline in ms. A caller that got `unknown` and retries so gets the start it made, not
a second delegate of the same work. The row's parent is read from `Delegates`' wait for its
lease or its call, or from the agent row of its call. A resume under way, or a start whose parent
no read names (one a restart cut before `Sessions` took it), refuses it `{:starting, name,
deadline}`, the row's deadline, by which the row settles and the name may start again (F-593).
Another parent's delegate or start refuses it (`other_parent`), as does one neither live nor
gone (a report on its way, a stop or a move under way).

A `running` row whose agent row ended is history too once its name starts again. In the step
that writes the new row, either old row stops: `finished`, report `unreported`, as a parent's
stop of a delegate with no report leaves it (F-454). No settle walks a row that is not its
name's latest, so one left `running` held its lease, its seat, for good (F-608, `Delegate.tla`'s
ReplacedStops and HistorySeatsFree; `Break_Delegate_ReplacedRuns`). The first settle after
`Delegates` starts stops each such row an earlier build left running, with a log line naming
it (RowsRepaired; `Break_Delegate_NoRepair`).

**A delegate idle with no report** (F-150, `Delegate.tla`'s `IdleToldOnce` and `IdleNoticed`):
a running row with no call under way, whose turn has ended by its kind's rule (a headless
one's `Stream` fold; an interactive one's session file, as its report's read takes it), with
no row to it queued or sending in `Mailbox`, for longer than the app's bound (`idle_bound:`),
is told to its parent by a notice from `framework` (`Mailbox.notify/4`). Never a kill, never a
nudge into the delegate. Its idle state is the row with its fix state's offset, which any event
of the delegate moves, so a turn that starts ends it, as a report taken or the delegate's end
does. The bound runs from when `Delegates` first read the state, in memory, so a restart starts
it again; the notice is stored under the state's key, which `Mailbox` takes once, so the parent
is told at most once per idle state across restarts.

**A delegate's status is pulled, not pushed** (F-673, `Watchdog.tla`). While a delegate works,
the framework tells its parent nothing. A turn that ends with background work open used to
send the parent a notice of progress, and a main got dozens of them a night. Now that turn
sends nothing (`NothingOnOpenTurn`). The parent reads the status when it wants it: `look`
answers the delegate's state, its newest conversation entries (its last turn's text) and
`last`, the age of its last event, each read at the call (`PullIsCurrent`). Its report, the
notice in the report's place, and its replies to messages go to the parent as before
(`ReportSent`).

**A stalled delegate** (F-673, `Watchdog.tla`): the same pass that finds an idle delegate is the
stall watchdog. A running row that is not idle has a stall state: its fix state's offset, which
each tool call and each turn's end moves. When the offset has not moved for the app's
`stall_bound:` (none by default), counted from when `Delegates` first read it, the parent is
told once, by a waking notice from `framework` under `stall:<host>:<row id>:<offset>`. The
notice names what the read saw: a turn running, background work still open, a permission
request held, or rows to the delegate waiting to go in. A new offset starts the time again, so
a delegate that makes progress is never told (`StallOnlyPastBound`). `Mailbox` takes the key
once, so a restart tells no stall twice (`StallToldOnce`). A later stall is a new offset and a
new notice. Breaks: `Relay` (a waiting turn tells, as before), `Repeats` (the key names the
pass's memory), `OnProgress` (the time is kept across a new offset), `ReportLost` (the report's
turn sends nothing either) and `Cached` (the pull answers the watchdog's entry).

**A retry is not progress** (F-893, `Watchdog.tla`'s `Retry` and `StallTold`). Each retry of the
API is a line in a headless delegate's log, so it used to move the offset and start the stall's
time again: a delegate that retried for hours was never told. The stall's mark is now the offset
less the retry lines' bytes (`Stream.Fold.progress/1`). A log with no retry gives the same mark as
before, and every other line moves it. Both reads of the pass take this mark (F-877), so a retry
between them leaves the row due. A delegate whose request works moves the mark with its next line,
so within the bound it is not told. The notice claims only what the log says: "its last API
request failed and was tried again (overloaded, attempt 4 of 10)". The last try may have worked
since, with its answer still on the way, and no line says so. Breaks: `RetryCounts` (a retry
starts the time again, as before) and `RetryStays` (an event leaves the delegate reading
`retrying`).

**An open run is not a stall** (F-722, F-918, `Watchdog.tla`'s `WaitNotStall`). A heavy command a
delegate runs asks the `Scheduler` for its lease, and that ask may wait in the queue for hours.
The stall notice and the open bound counted that wait, so delegates that only waited for a heavy
slot were told stalled again and again, and then ended with no report. A job then goes on for as
long with no event of the delegate. So `Delegates` asks `Runs.Open.agent/3` (its `runs:`), the
reader that the notices of a background command use too. A run is the delegate's by its proven
owner (`Own.owner/2`), by a background command of its own whose run was read open, or last by the
name it was asked under. Two agents that ask under one name are mixed up in that last match.
While a run is open, no stall is told, and the open bound starts
again at each read. After it, both bounds count from the run's end, if that came after
their first read: its lease's `released_at`, a refusal's `decided_at`, or the command's `run_at`.
The `Scheduler`'s own `max_wait` bounds the wait, and the job's timeout the job, so nothing waits
for ever. A lease marked lost is not an open run. A
read with no answer decides nothing. Breaks: `WaitCounts` (the pass ignores the runs) and
`QueueOnly` (a job that goes on counts, as before F-918).
The stall watchdog asks only of a row whose stall bound is due, and again 60 s
later while its run is still open (F-877).

**Background work that a turn left open is not a stall** (F-960, `Watchdog.tla`'s `WorkNotStall`,
`Break_Watchdog_WorkCounts`). The delegate waits for its command, and `open_bound:` ends that
wait with a notice that names the command. So no stall is told while that bound counts. Where
it does not count, as when the brief's turn ended with no reply text, a stall is told as before.

**A parent's stop of a delegate with no report** (F-454, `Delegate.tla`'s `StopUnreported`
and `NoReportLost`): an interactive delegate's report is the reply of the turn its brief began.
A delegate that ends that turn with no reply text, waiting on a background command, and does
its work in later turns or in replies to its parent's messages has no report, and never gets
one by that turn. Its row stayed `running` with report `none`, and `end` refused
`{:report, "none"}` for ever, so the delegate held its place under its parent's cap until a
person ended it. So a parent's stop of such a delegate ends it: while it is idle with no
report (as above, read at the stop), and the turn its brief began (and its resume's word, if
any) holds no reply the framework could still read as its report: a later turn (a message,
a run's notice) closed it with no reply, read from the transcript, not from the session file
alone, which may still read idle from before the prompt. The row is written `finished` with
report `unreported` first, so a cue after the process ends does not resume it, and its agent
row is ended once free (no report to wait for), which frees its place under the cap. A stop
cut or refused after that write leaves the row so while its process runs; the parent's next
stop ends it. A delegate whose turn runs is refused as before, and one whose report is still
to be read has it taken by the stop (below). The operator's `force` skips the report checks too
("A forced end", below). Its replies to its parent were already delivered as replies, so nothing
of its work is lost. A headless delegate's turn always ends with a result, its report, so
this applies to interactive delegates only. Taking a later turn's reply as the report is a
separate unit (F-454's findings).

**A parent's stop of a delegate whose report is not read yet** (F-641, `Delegate.tla`'s
`StopTakes` and `EndTakesReport`; `Break_Delegate_StopWaitsWalk`). The walk reads each row in
turn, and on a busy host it reached a finished delegate's row only hours after its turn ended.
Until then the parent's stop was refused `{:report, "none"}`, so the delegate held its place
under its parent's cap, and its parent asked the operator to force its end. So a parent's stop
of an interactive delegate that is idle, with nothing due to it, reads the report itself, by
the walk's own read of that row: the reply of the first turn of its chain that ended with no
work open. The row is written `finished` with that report, handed to `Mailbox` as the walk
hands it (`taken_by` `turn_end`), and the stop ends the process at once. The report is stored,
not yet delivered, so the agent row ends only once it is delivered, as after a forced stop. The
stop answers `{:ok, {:stopped, :report_taken}}`. With no report to take, the stop goes on by the
rules above and below, and a stop that writes `unreported` answers `{:ok, {:stopped,
:unreported}}`, so its parent knows which. A delegate whose turn runs, or whose session file
does not read idle, is refused as before. A report the stop read but `Mailbox` did not store
stays `held`, is handed again at the next cue, and refuses the stop until then.

**A chain whose work ended outside it** (F-622, F-943, `Delegate.tla`'s `absorbed`,
`AbsorbedReports` and `StopTakes`). A brief's turn may end with background work open and a
progress reply. When that work ends while a turn outside the chain runs (a typed row's, or a
person's), Claude Code queues its notification into that turn, so no turn of the chain wakes for
it. That turn's end closes the chain, and the report holds both texts, each named: the chain's
last reply, then that turn's (`Transcripts.Fold.reply_to/2`'s `outside`), which may speak only to
the one who wrote. A parent's stop takes that report as it takes any other not yet read.
A chain whose work is still open, or whose work
ended with no line of it read yet (its own turn is about to wake), is refused as before. A stop
that cannot read the turn answers `{:unknown, {:turn_unread, reason}}`, never a refusal that
lasts: `:no_line` when the transcript holds no line with the brief's mark, or the read's own
answer (a transcript not read, a path refused).

**A stop at an unreadable screen** (F-503b, `Stall.tla`'s `Stop`). A delegate with no report
whose screen no fixture matches (`Inlet.look/4` answers `{:unknown, {:unrecognized, _}}`) is
never read idle, so the rule above never let its parent stop it, and finished delegates held
their seats for hours. Its parent's stop now ends it when the brief's turn holds no reply,
closed or not, and only a row `sending` to it refuses the stop (a `queued` one would wait on
the screen for ever). Its branch and worktree stay. The row is `finished` with report
`unreported`, as above.

**A parent's word that no report is owed** (F-688, `StopClaim.tla`'s `UnreportedChecks` and
`UnreportedStops`; `Break_StopClaim_UnreportedInFlight`). A brief's turn may end with work open
that no line of the transcript ever ends: the command was stopped outside Claude Code's own
`TaskStop`, or it runs on. The chain could still wake for it and give a report, so the rules
above refuse the stop `{:report, "none"}` for good. Meanwhile the delegate gave its answer by a
message or a reply, and only the operator's `force` could end it. So a parent's `end` may
carry `unreported: true`, its word that no report is owed. It is checked under the same claim
as a plain stop, and the claim's detail records the word. An interactive delegate idle with
nothing due to it and report `none` is then ended `finished`, report `unreported`, answering
`{:ok, {:stopped, :unreported}}`, without the read of its turns. A report the stop can take is
taken first, as above. A report taken but not delivered still refuses it: one on its way, and
one `Mailbox` gave up on (`undelivered`). That report exists, and delivering it again is
`Mailbox`'s work, not the stop's. A row open to the delegate refuses it too. `force` with it is
refused as bad arguments. A plain stop (`:end`) is unchanged; since F-738 an MCP `end` carries
the word unless it says otherwise (below).

**An end is the parent's word by default** (F-738). The operator ruled that a parent ends an
idle delegate that answered by message with one call, word or no word. So the MCP `end` of a
delegate, the parent's or the operator's, carries `unreported: true` unless it says
`unreported: false`, which keeps a plain stop's checks. A report the stop can take is still
taken first, and a report on its way or a row open to the delegate still refuses it. The model
does not change: `StopClaim.tla` checks the word (`Unreported`), and only which call carries it
moves.

**A refused end names its cause** (F-738, `StopClaim.tla`'s `quiet`;
`Break_StopClaim_QuietBlocks`). Ten idle delegates that had answered by message were each
refused `{:report, "none"}`, with `unreported: true` too, and held their parent's start places.
Every cause gave that one answer, so the parent could not tell what held the end. Now a stop of
an interactive running delegate with no report, refused in its act, answers `{:refused,
{:report, "none", why}}`. `why` is a map whose `why:` names the cause and whose `next:` says
what the parent can do:

- `open`: rows to it are queued or sending; `rows:` names each (`id`, `from`, `kind`,
  `status`, `wake`). They go in and start a turn: end it once that turn ends.
- `turn`: its turn has not ended; `turn:` is the session file's state. `background` is a
  command of its turn still running: message it to stop the command. With `held:`, it waits on
  a permission request: answer it.
- `reply`: idle with nothing due, but the turn its brief began is not closed, or holds a reply
  the framework may still take as its report. A plain end only: end it with `unreported: true`
  once its answer reached the parent another way.
- `session`: its process is not running (`session:` its agent row's status); the next cue
  resumes or settles it.
- `moving`: a move of it is under way.
- `headless`: a headless delegate's report is its turn's result; wait for that turn to end, and
  for the background work of its brief (F-943).

A state the act could not read is `{:unknown, :state_unread}`, never a refusal. A quiet row
(`wake: false`) still `queued` is no cause: it holds no stop and ends with the delegate, its
sender told (F-488, F-556). So a parent's own quiet message never holds its unreported end.
The model shows why: counted as open, a quiet row queued to an idle delegate waits for a waking
row for ever, and the stop is refused for ever (`UnreportedStops`).

**A fix served late answers busy** (F-738). Each stop's act makes its reads in `Delegates`' own
process, so ten ends at once wait behind each other and behind the settle's row steps. A state
read whose call is not answered within its 15 s answers `{:unknown, {:busy, ms}}`: its reads
end within that bound, so it waited and was never served. A state read or a fix that reaches
`Delegates` after its bound has passed reads nothing, acts on nothing, and answers `{:unknown,
{:busy, ms}}`, `ms` the time since its call. Before, such a call still made every read, which
lengthened the queue, and a read that found no time left answered `{:unknown, {:timeout,
:acts}}`, naming a read that never waited. The caller asks again. The stop's own reads of
`Mailbox` (the report's row, the rows open to the delegate) take what is left of the fix's
bound too, so a slow `Mailbox` no longer holds the process 5 s for each read of each stop. A
read with no time left answers `{:unknown, {:timeout, :mailbox}}`, and nothing is ended.

**The guaranteed end** (F-753, `Ending.tla`; planned, not built yet). About fifteen units
since F-104 each fixed one case of an end that was refused or timed out. They shared one cause:
an end checked the delegate's state and then acted, inline, in the one busy `Delegates`
process. The guaranteed end replaces that path. An end is a row first:

- **Ways to end.** `finish` is the delegate's own tool: its final report is the call's
  argument, stored in the same write. `end` is a parent's end of one delegate, and `purge`
  ends each delegate a parent owns, or each on the operator's host, with one answer per
  delegate. The operator's forced end and the reaper are the other two.
- **One bounded write, answered at once.** Each writes one `ending` row, in a new part
  `Endings` that makes no call to another process. It answers `{:ok, %{ending: id}}`, or
  `{:refused, reason}` when nothing was written, and never unknown (`NoUnknown`). An end of a
  delegate that already has a row answers that row. The outcome follows as an event.
- **One refusal.** A parent's `end` or `purge` refuses only a delegate whose session file reads
  its turn running (`RefusedOnlyWorking`). A delegate whose state cannot be read, at a start
  dialog or with a screen the `Inlet` refuses, is ended. So are its report, in any state, and a
  row open to it. The registry's agent state is not read: it can say `starting` for a delegate
  that works.
- **A carrier apart from `Delegates`.** `Endings` finishes each row in steps:
  1. tell `Mailbox`, which marks no row sending to the delegate from then on, ends each row
     queued to it, and tells each sender it will never be delivered (`Accounted`);
  2. save a reply it can read and has not taken as the report, or note that it could not;
  3. end the process by its pid and start time, SIGTERM and then SIGKILL, never reading the
     screen;
  4. settle a row left sending, telling its sender;
  5. settle the row `ended` once the process is gone and the report is delivered or noted.

  Each step reads the durable state, so a sweep at start and on a timer takes every open row
  up again (`EndingEnds`).
- **Cutting a turn.** A row marked sending before step 1 can start a turn. The end cuts such a
  turn only once a bound passes, or on the delegate's word, the operator's force, or a state it
  cannot read (`NoCutUnlessAllowed`).
- **The reaper.** It counts `end_bound:` from stored times, the brief's turn end or the last
  row delivered to the delegate, never from a write to its screen (`ReaperEnds`).

**A stop is idempotent** (F-461): stopping a delegate that has already stopped answers
`{:ok, :already_stopped}`, and the MCP `end` tool `ok{already_stopped}`, with nothing written
and no claim taken. Already stopped means its row is `finished` or `failed`, its agent row is
free (`stopped` or `ended`) or, for a headless delegate, `Stream` saw its process exit before
`Sessions` settled its agent row, with no move under way and no usage limit on
its agent row. A move holds the agent row free while it copies and then
resumes it (`Move.tla`'s Copied and Resuming), and a move may begin from a free row only when
it holds a usage limit (`LimitMove`, `Sessions.begin_move/4`). So a stop while a move is under
way is refused `{:moving, phase}`, and a stop of a limited free row goes on as before. A parent's
stop after a landing, and a second stop, succeed. `Delegates.fix_check/2` answers it from the
state read, before the claim, and a stop whose state moved after its claim to such a state
answers it too. A finished or failed delegate whose agent row is `stopping` or `orphan` answers
`{:unknown, {:not_settled, status}}` at once, with nothing asked of `Sessions`: the caller asks
again after the next cue, and a stop that stays unsettled is the operator's, whose forced stop
goes on to `Sessions`. A refusal means the delegate may still run: a report not delivered, a
row open to it, a turn that moved, its brief's turn still open, a move under way. A `running`
row whose agent row ended is the resume path's and is refused `{:status, "ended"}`. The model
does not change: `Team.tla`'s `Needed` takes no claim for a stop of an agent that is not idle,
`Delegate.tla` has no step for an ended delegate, and `Sessions.begin_move/4` begins no move from a free row
without a limit, so the stop is a stutter and only its answer is new. One gap stays open: a
headless delegate whose process exited keeps a `running` agent row until `Sessions` settles it,
and a move may begin from that row in the meantime (F-461's new-3).

**What `Delegates` holds** (`Delegate.tla`; F-59's build note):

- The embedding app hands `Delegates` its projects as data when it starts it, each as `Sessions`
  reads it ("The worktree") with two more fields: `branches`, the pattern a delegate's branch
  must match, and `cap`, how many of one parent's delegates may hold it at once. There is no
  table of projects and no default cap. A delegate holds its parent's cap from its row's
  start (or its wait at a usage limit) until its report is taken: starting, running, resuming,
  going_on, and finished or failed with its report still held. One whose report was taken
  holds no slot while it is quiet, ended or not, so a parent is never refused for work that is
  done (F-437, `Delegate.tla`'s `Active`); taken up again by a message (its report not yet
  delivered, a turn running, a row to it open) it counts again until it is quiet. So a reused
  delegate may bring the count over the cap after a start the cap let in. Its agent row stays
  in the tree until it ends.
- A delegate's life is its agent row in `Sessions`: whether its process may live, and whether
  it has `ended`, which `Sessions` writes when `Delegates` asks (`Sessions.ended/3`) once no
  process of it may live: a failed one at once, since it is never resumed again, one whose
  start was refused after its call reached `Sessions` at once too (its process ran and was
  stopped, as a headless start whose init never came; it has no report and no process, so a
  stop refuses it, and with its agent row left `stopped` its parent's end waited on it
  forever: F-153's new-7, `Team.tla`'s `RefusedEnds`), and a finished one once its report was
  delivered and its process stopped. Which rows hold
  an agent is one function there (`Sessions.Agents.holds?/1`, R9): a
  delegate holds its place in the tree from its start (its call under way in `Delegates`, then
  its agent row) until it has ended or its start was refused; the cap counts those of them
  whose report was not taken, and those taken up again. A start past the cap is refused
  `{:cap, cap, holders}` (F-505): each holder is `%{name: name, why: why}`, `why` one of
  `:starting` (its start under way, or its agent row still `starting`), `:waiting` (its start waits at a usage limit),
  `:active` (no report taken yet) or `:busy_after_report` (its report taken, but busy again).
  The start's own name is counted but not listed. MCP shows it as
  `{"refused": ["cap", 1, [{"name": "app-unit-one", "why": "active"}]]}`.
- **A finished delegate ends by itself** (F-437, `Delegate.tla`'s `FinishedEnds`). A main's
  builder start was refused at its cap, again and again, by delegates squashed a week before
  whose sessions no one ended; ending one took a stop a main's own permission gate refused, so
  a person stopped each by hand. Now, once a finished delegate's report was delivered and
  settled, its process idles in an ended turn, waiting on no person, with no row to it open in
  `Mailbox`, and that state lasted `end_bound:` (10 minutes by default) from `Delegates`' first
  read of it, `Delegates` ends it through the end a stop takes: a claim in `Acts` (actor
  `delegates:<host>`, act `end`, on that state), a headless one's log read again just before,
  then, in one task, `Mailbox` read again for any row to it open (queued or sending: `Sessions`
  refuses only a sending one, and an interactive delegate has no log to read; a quiet row
  still queued is not open, since it waits for a carrier and holds no end, F-488, and the end
  answers it to its sender as not delivered, below) and
  `Sessions.stop/3` only when none is, and its agent row `ended` at the next cue. A stop not
  made, or one that did not answer ok, is tried again while the state lasts (the model takes
  the end as one step). One that was asked is tried again 60 s later, whatever cue comes before,
  since each try is a row in `Acts` (F-952). One that was not asked, as when a message came to
  the delegate, is tried at the next settle. A parent's end does not wait for that time;
  while a stop is under way it answers `{:ok, :ending}`. The bound is in memory, so a
  restart starts it again; any event of the delegate, or a row stored to it, starts it again
  too, so a message sent before the end goes in and its turn runs as before
  (`EndsWithNothingDue`: the stop's own guard, no turn running and no row written in, holds for
  its own end; a row only stored as it ends is answered, below). One
  whose process is gone, or a failed one, ends at once, as before. An interactive delegate,
  whose session lives on for a person after its report, ends the same way unless its start said
  `keep: true` (the parent's `start_delegate` or `run_delegate` argument `keep`, or the
  operator's `Operator.start_delegate/7` option; no keep by default, and a headless start that
  names it is refused `{:bad, :keep}`): a kept one ends only by a stop.
- **The bound is the app's** (F-556). `end_bound:` is an option of `Delegates`' start, in
  milliseconds, 600 000 (10 minutes) by default, which an embedding app sets through
  `Config`'s parts, `parts: %{delegates: %{end_bound: 7_200_000}}`. An app raises it when a parent keeps its
  finished delegates longer, such as a main session that reviews each report and queues the
  landing, then messages the delegate to rebase: past the bound that delegate has ended, and
  the parent starts it again on its branch. Which bound fits is the app's choice, so the
  default stays.
- **No message is lost to the own end** (F-556, `Delegate.tla`'s EndRead, RowsEnded,
  `NeverJustEnded` and `EndedRowsAnswered`; `Break_Delegate_EndedSilent`). The end's task
  reads `Mailbox` and then stops the delegate in a later step, and an interactive stop reads
  only rows `sending`. A message stored in between is never taken. Once the delegate ended,
  `Mailbox` answers each such row to its sender as not delivered, with why, and then writes it
  `ended` ("Messages"). The two steps were not made to exclude each other: the answer covers
  every end that strands a queued row, a parent's end and a session's own end as well, in one
  part, while a claim read at the store would cover only this end.
- `Delegates`' own row keeps the marks
  of its own calls (starting, resuming, going_on), the protocol's outcome (running, finished with a
  reply, failed with a notice, refused) and its own facts: branch, model, effort, brief uuid,
  resume uuid, resumes, and whether the report was taken. It reads `Sessions`' state only
  through `Sessions.Agents`.
- A delegate's start names how hard its model thinks, `effort`: optional, one of `low`,
  `medium`, `high`, `xhigh` and `max`, the levels `claude --effort` lists on the pinned Claude Code
  version (`ClaudeCLI.efforts/0` is the one list). `start_delegate` and `run_delegate` take it, and
  so does `Operator.start_delegate`; any other value is refused `{:effort, value}` before any
  row. It goes to the launch as `--effort <level>` and is kept on `Delegates`' row (a column
  added to a file made before it), and a resume, its own or a move's (`Delegates.launch/2`),
  launches with the row's again. A start that names none takes the instance's `default_effort:`,
  `medium` unless the app says (F-508): a delegate works a unit from a brief, which medium serves
  at a lower cost. With a `default_effort:` of nil there is no flag, and Claude Code uses its own. A
  main session names none by default. The
  agent row keeps it too, a main session's and a delegate's alike (F-346): `Sessions` writes the
  level each start and resume launched, takes its row's again on a resume that names none (a
  main session's by `Mains` or a move), and writes nil when none was passed, `effort_source`
  `launch` (F-347). A running interactive session's row then follows its status line: the
  command `Accounts.prepare/3` writes keeps each session's newest input under its session id,
  the `Registry` reads it beside the session's file (`line_effort`), and `Sessions` writes the
  level it names, `effort_source` `status_line`, so the level Claude Code's settings give, or an
  `/effort` in the session sets, shows once the session draws. A headless delegate draws no
  status line, and its row keeps the launch's word. The operator's switch of a running
  interactive session (F-356, `Reload.tla`'s switch) is `Mailbox.set_model/4` and
  `set_effort/4`: it waits, within `switch_wait:`, for a row open to the session to go first and
  a turn under way to end, passes a waiter that holds the ended turn as the reload does, types
  `/model <m>` or `/effort <l>` in one step of the `Inlet` (`Inlet.command/4`), and reads the
  status line back: only a reading whose digest (`line_digest`, the `Registry`'s) differs from
  the one read before the keys, and that names the value, confirms it, within
  `switch_read_back:`, else `{:unknown, :no_read_back}` with the row unchanged. `Sessions`
  (`switched/5`) then writes the operator's word to `model`, or the level to `effort` with
  `effort_source` `status_line`; a model also keeps the confirming reading's `model.id` as
  `model_id` (F-357), nil until a switch confirms one. A switch to the value a reading first
  read within `switch_fresh:` names types nothing, and writes the row from that reading
  (`Reload.tla`'s `SwitchInForce`: the session ran at the value within the bound, not
  necessarily since a person's own switch whose draw has not come). The account's
  `statusLine` setting has `refreshInterval` 10 (seconds; Claude Code takes at least 1), so an
  idle session draws every 10 s and keeps a reading newer than `switch_fresh:` (30 s), at one
  run of `statusline.sh` per session per 10 s. The operator reaches the switch as the
  `set_model` and `set_effort` tools and `Operator.set_model/3` and `set_effort/3`, and a main
  session's start and resume take `effort:` beside `model:` (`Mains`, F-357). The
  tools' schema offers the levels as an `enum`, so a client picks and checks one before the call
  (F-219): `caf_mcp` does not use `caf_cli`, so `MCP.start_link/1` takes `efforts:` (a required
  list of strings, refused `{:bad, :efforts}` when missing, empty or not all strings) and the
  surface hands it `ClaudeCLI.efforts/0`; no other part copies the list, and `Delegates` still
  checks the value.
- An instance refuses the models its app names (F-915): `refused_models: ["fable"]`, a list of
  words, empty by default. `ClaudeCLI.allowed/2` alone decides: a model is refused when a part of
  its name is one of the words, upper and lower case alike. A part ends at each character that is
  no letter and no digit, so `claude-fable-5-2` and `fable[1m]` are refused, and
  `claude-opus-5-6` is not. A word that holds another character, such as `opus-5`, could never
  match, so the start refuses the list and names the word. The answer is
  `{:refused, {:model_refused, name}}`, before anything is written or started, at a start, a
  resume, a move, a refresh and `set_model`. `Sessions` judges every launch, with the row's
  own model when a resume names none; the parts before it judge too, so nothing is
  begun that it would refuse. A stored model that is refused leaves the row and the
  conversation, and no other model is picked. A session that runs is not stopped. A refresh
  away from a refused model has no old model to go back to: its way back runs the old release
  with the new model, and the act names the old one (`model_refused`). A main session whose
  own model is refused goes on with `resume` and a `model`, which its row keeps from then. A
  delegate's `resume` takes none and is refused `{:model_of_a_delegate, agent}`.
  An agent's own `Agent` call that names a refused model is denied by the `PreToolUse` hook
  (`AgentModel`), on an instance and on a node, and the text says to leave `model` out or name
  another. The hook sees only the call. It does not judge a call without a `model`, whose model
  comes from the main agent, the agent's definition file or the environment, nor the agents that a
  workflow's script starts. On an instance, a hook that gives no answer in time lets the call
  through. Also not covered: a word Claude Code turns into a model itself, such as `best`; a
  person's own `/model` in the terminal; a model that Claude Code's settings name; and a command
  of the app's own that starts Claude Code.
- A delegate starts without Claude Code's built-in git instructions, which a main session
  keeps. Claude Code reads the setting as `includeGitInstructions ?? true`, so every delegate's
  settings overlay (`Accounts.overlay/5`, written by `Sessions` at each start and resume, an
  interactive delegate's too, though it runs in the main role) has `includeGitInstructions:
  false` as a default under the account's settings file and the delegate's own options. An app
  that wants them back sets `includeGitInstructions` to true in that delegate's `options`
  settings, which wins; a main session's settings say nothing of it.
- A main session is an agent row of kind `main` with no parent, declared by `Mains`, and the
  delegate's agent row names its parent. `Grants` reads the tree from those
  rows, so a delegate can name only one parent (F-73's new-3 and new-4 end with R9).
- A delegate's session is named `<project>-<branch>`, each character of the branch other than
  a letter, a digit, `_` or `-` written as `-`, so a later start of the branch finds its
  worktree.
- `Delegates`' row is written first, as starting, with the uuid its brief will go in under,
  then the brief's row in `Mailbox` under that uuid, before `Sessions` is called. A resume is
  counted in the row first, as resuming, before `Sessions.resume` is asked; when the brief had
  gone in, the row takes a uuid of its own for the resumed process's word to go on, which is
  stored in `Mailbox` first. `Mailbox` takes one row per uuid and `Stream` refuses a uuid a
  second time (unless found undelivered), so a restart never writes a turn's message twice. The resume is asked only once `Sessions`' row of the killed
  process has ended (`stopped`, by its settle of a running row whose process is gone), since
  `Sessions` starts a name only then; until it has, the delegate stays running.
- A row a restart left starting with its request kept, its lease still queued, is taken up
  instead (F-646, "A queued start survives a restart" above).
- A row a restart left starting, resuming or going_on is settled by `Sessions`' row of its call (one
  written at or after the call), once that row is settled: running, or refused. With no such
  row by the row's deadline, the call never reached `Sessions`, and the row is refused (a
  start), failed (a resume) or running again (a word's `going_on`) as interrupted. A call is never
  made again. That reading is true
  because the call carries a caller's deadline, the row's less its slack (F-166, F-164's
  new-1): a call may wait in `Sessions`' mailbox after its task gave up or `Delegates`
  restarted, and `Sessions` takes one past that deadline only to answer it
  `{:refused, :caller_gone}`, writing nothing, so no process runs under a row already refused
  (`Delegate.tla`'s `Called`, `RefusedHoldsNothing`, `Break_Delegate_TakeStale`). One taken in
  time writes its agent row within seconds, long before the row's deadline. A refused resume is
  failed, and the refusal is its report.
- A start a restart of the whole framework cut settles at once, not at its deadline (F-593,
  `Delegate.tla`'s `CutSettled`, `CutNeverReached`, `Break_Delegate_SettleEager`). Each call of
  a start writes the framework's start id (`Acts`' `start_id`, made once per start of the tree)
  into its row. A `starting` row whose start id is not the current one, with no agent row of its
  call, is refused `interrupted` at `Delegates`' start. That evidence is sound: the tree gives
  `Delegates` the pid of `Sessions`, and a new start id means that process ended, its mailbox
  with it, and the task that would send the request died with the `Delegates` that started it.
  `Sessions` writes its agent row before it holds any process, so no agent row means no process
  of that call. A restart of `Delegates` or `Sessions` alone keeps the start id: a request may
  still wait in a live mailbox, so the row keeps its deadline. A row with no start id, or a
  resuming or going_on row, keeps its deadline too. Before it refuses the row, `Delegates` tells
  `Mailbox` no start comes (`launch_lost/3`), which undoes the brief's mark that an earlier
  `Mailbox` made, unless a start answered it (`Delivery.tla`'s `NoStart`, reached by the
  caller's word in place of the deadline). Without that, the next start of the name would find
  the brief sending until the deadline. When `Mailbox` does not answer, the row waits for the
  next settle, and at the latest for its deadline.
- A headless delegate's Stop is the `result` that ends the turn its message began, read from
  its event log; its text is the report. The log's offset persists, so a restart does not lose
  it; a kill before its line is written does, and the transcript's last reply stands in.
- A waiting `run_delegate` is one transport of the report's delivery (R7). The report is taken
  for the call in the same step of `Mailbox` that marks its row, and only before the call's
  deadline (on the node's clock, as the caller set it): the row is then `sending` by the call,
  never due for a waiter, so it is not also delivered another way. Past the deadline the call
  answers `{:unknown, :timeout}` and the report is due as any other (F-92). The row stays
  `sending` by the call until the endpoint has written the answer to the agent, then
  `delivered`; a write that fails makes it due again, a restart finds it `sending` by the call
  and makes it due again, and so does the end of the process that waits for it, which `Mailbox`
  watches, so it is delivered by the parent's waiter instead. This was the report's own
  `answering` mark in `Delegates`' row (F-92 to F-97); the rule is the same, kept once. A write fails only on a
  connection the client reset: one it closed normally still takes the write (F-95's new-1). So
  what keeps the client from giving up first is the cap: `run_delegate`'s `timeout` stays under
  both limits Claude Code keeps for a remote MCP call, the request's (`MCP_TOOL_TIMEOUT`) and the
  idle one for a call with no progress (`CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT`, 300 s unless set),
  which `ClaudeCLI` sets at launch from one tool timeout (F-92's new-2, F-95's new-2). A report a
  client dropped anyway stays in its row and in the call log, where the read tools find it.
  The client also goes when the main session's process ends during the call, by a move or an
  exit, and a write to it can still succeed (F-97's new-1). So the row is `delivered` only if
  the process that made the call (by pid and start time, as `Sessions` holds it) still runs
  after the write; otherwise it is due again and goes by the parent's waiter. A move's drain waits
  for no `run_delegate` call of the session to be under way.
- A resumed process takes no turn of its own. It is given the brief again, under its uuid, when
  the brief had not gone in (`Mailbox` makes the brief's row due again itself, "undelivered" being
  final), and otherwise a fixed message to go on with its brief: a `Mailbox` row from
  `framework`, stored before the resume, which goes before every other row due to the delegate,
  as a resend does (F-122's new-3), so the resumed process first goes on with its brief. Its
  turn's result is the report, the reply to the brief's uuid, across the resume. That row is
  the resume's first line, marked and written as the start's brief is (F-152).
- **The first line** (F-152; `Delivery.tla`'s stream row for a start, `Delegate.tla`'s
  `Confirmed`, `Break_*_BriefAfterInit`). A headless process writes its `system`/`init` only
  after it read a line, and `Sessions` confirms the start only by that init, while `Mailbox`
  hands a row by `stream` only to a running row: each would wait on the other. So the first
  row due to the delegate (the brief, the word to go on, or the brief again) is marked
  `sending` by `stream` before `Sessions` is called (`Mailbox.launch/4`, `via: :stream`), by the
  start's deadline, and carried to `Sessions` (`first:`), which writes it through `Stream`
  under the row's uuid right after the hold, before it waits for the init. The start's answer
  is told to `Mailbox` (`launched/3`), and from then the session's fold settles the row as any
  `stream` row's: its replay, at the exit the transcript, and no line of it at all makes it due
  again (a start refused before its hold wrote nothing); before the answer, a fold with no line
  of it decides nothing until the start's deadline. The write is made once: one refused leaves the start to its deadline. A
  start or resume with no row due is not made, since it would never be confirmed.
- **A start that is never confirmed can be stopped** (F-152). `end` of a row still
  starting goes to `Sessions.stop/3`, which ends the held program by SIGTERM to its record, as
  a start on a dialog is given up (F-144), once the start is past its hold; the start then
  answers `refused{stopped}` once the process is gone and its socket dead, and `Sessions`' row,
  and so `Delegates`' row, is refused. A start still in its worktree or setup holds nothing yet,
  and the stop is refused. With no start under way (a restart, or an unknown answer), the stop
  writes the row refused the same way.

A start writes its row first, as starting, with its worktree path and socket name, before it
acts. After a restart, a row still starting is adopted when its held process lives and its
session file names it; otherwise its worktree is removed when clean and held by no agent, and
the start answers `refused{interrupted}`. The adoption waits for the start's own deadline
before it decides, since a held process may only be slow to write its file; one with a live
socket and still no file then is kept as an orphan row for `Recoveries`, never left without a
row. A socket and its process end apart (`Start.tla`, F-64): dtach removes its socket a moment
after its process exits, and a dtach killed hard leaves a stale socket while its process may run
on, unheld. So a dead socket whose session file names a live process is an orphan too, at the
start's deadline, with reason `unheld` and the file's pid and start time, so `Recoveries` can end
it by them; a headless delegate's `pid` file names no start time, so its orphan keeps no pid
(F-64's build note, new-3). The row keeps the start's deadline in wall-clock time, so a restart
does not move it. A read that fails decides nothing: the row stays as it was for the next read,
and only a socket read as dead, with no file that names a live process, makes it refused. A hold
that answers unknown waits for the session file like any other start, and its row keeps the
unknown answer's reason, so a refused row tells a hold that failed (dtach finding no pty) from a
program that exited at once. A stop is done, and a row still stopping after a restart is settled
stopped, only when its process is gone by pid and start time and its socket is read as dead, so
a resume right after the stop's answer never meets a live socket; after a restart, one whose
process lives is running again, unless it is a cut end, or a delegate whose `end_session` was
written, which is late at its deadline (F-951). A stop whose deadline passes with its process alive leaves the
row stopping, with its deadline, and a restart does not set it back to running. One whose
deadline passes with its process gone and its socket still live answers
`unknown{socket_live}` and leaves the row stopping for the next settle. `Recoveries` ends an
orphan's process, or one that did not exit after its end within its stop's deadline, and only by
the row's pid and start time; `Sessions` itself never kills. A row that comes to owe such an end
is cued on `owed:<host>` (F-953, `Start.tla`'s OwedEnds). A cue may be lost and the look it
brings may fail, so `Sessions` sends it again 30 s later, then after twice the gap before, up to
10 minutes, for as long as a row owes an end. So an end is looked at again within 30 s after the
first lost or failed look. The gap is one for the host. It starts anew with each row that comes
to owe an end, with a cut end that turned idle again, and at a start of `Sessions`. With nothing
owed no timer runs. A repeated look sends no second signal: the claim is one per state. A
person's clear is looked at by the `Watch`'s own cue, at once. A look that could not read the ends
owed is a failed check, which `Recoveries` makes again after 5 s, as any other. A running row with no call under
way whose process exited by itself (a crash, or a kill) is settled stopped, with reason
`exited`, once its process is gone by pid and start time and its socket is read as dead, so a
delegate killed before its last reply can be resumed; a pid another program took does not keep
it running, a process whose dtach was killed keeps it running, and a read that fails decides
nothing. A start or a stop with no call under way that a settle could not decide is read again by
`Sessions`' own wake (F-964, `Start.tla`'s WakeAgain): at its deadline, and past it after 5 s,
then after twice the gap before, up to a minute, until a read answers. One whose process is gone
while its socket still answers is read again once a minute. One timer serves every such row, each
row has its own gap, and with no such row no timer runs. The wake only reads again: it ends
nothing earlier. The first such read past the deadline is logged as a warning. Else `Sessions`
settles running and stopping rows with no call under way only at a cue: a
`Registry` or `Stream` cue, when a process is gone, and the `TmuxSampler`'s cue
(`tmux:<host>:<server>`, which it sends when its rows change, as when a held socket goes away
or goes stale), so a settle that met a socket dtach had not removed yet is taken again when the
socket goes. A row whose start answered unknown is read again at each `Registry` read until it
is running or gone, and is an orphan, as above, when its socket is dead while its file names a
live process. A name whose row is unknown,
orphan, starting or stopping is not free for a new start: its process may live. A start is confirmed by the session file of
the process whose pid the hold's record names (F-427b), and by the file's `name` only when no
file names that pid and the file's process is the record's child and no other row's (a program
that runs Claude Code as a child, not by exec), never by the name alone, which would take the
file of the session that holds the name (`ConfirmedIsOwn`): Claude Code
writes the `--name` there, unless another live session on the host holds that name, when it
gives the session another (`nameSource` `collision`), and a person's `/rename` changes it at
any time (`Start.tla`'s `Yields`, `RecordFindsFile`). A check against each pinned Claude Code
version confirms that the file carries `--name`, with the Remote Control check. `Start.tla` models the start and its adoption, for every session's start and
resume, with its worktree and setup; `Delegate.tla` leaves the start abstract and relies on it.

**The worktree** of a start (`Start.tla` with `Worktrees`; F-55's build note):

- It lives at `<home>/worktrees/<project>/<name>`, by the session's name, under the framework
  home's physical path (git prints worktree paths with symlinks resolved). The row's `cwd` is
  that path, with the project's checkout and the branch.
- `Sessions` reads a project as `%{name, repo, trunk, remote, setup, setup_timeout, env}`: the
  absolute path of the project's checkout ("Concepts"), where its worktrees are made and never
  the person's own clone, the trunk, the remote in the checkout that trunk lands on (`origin`
  for a checkout `Mains` cloned, or `nil`: the app's explicit choice of the local trunk), the setup as a list of commands (each an argv whose program is an absolute path), one deadline for the whole setup,
  and the environment that the fetch and the setup run in, built from nothing (`env -i`), so nothing
  of the framework's own environment, such as a `GIT_DIR`, reaches the repository. The app's
  project environment holds `ToolHome`'s, so the fetch finds the credential helper as an agent's
  git does; it adds `GIT_TERMINAL_PROMPT=0`, so a credential no helper answers refuses the
  fetch at once. Every other git of the worktree reads the checkout alone and runs with an
  empty environment (F-551). The branch
  pattern and the cap are `Delegates`' checks; `Sessions` checks that the branch is a plain ref
  name.
- A path is held by an agent when a row that has not ended has it as its `cwd`. A start whose
  path another row holds is refused before its row is written.
- "On the branch" is read from `git worktree list --porcelain` of the checkout: the path with
  `branch refs/heads/<branch>`. Never from whether the branch exists. "Clean" is `git status --porcelain --untracked-files=all` listing nothing:
  no change to a tracked file and no untracked file that is not ignored. Ignored files, such as
  the build state the setup made, do not count, and `git worktree remove` deletes them.
- A free path is added on the branch when it exists, as it
  is, with no fetch. When it does not, the start first fetches the trunk from the remote
  (`git fetch <remote> refs/heads/<trunk>:refs/remotes/<remote>/<trunk>`, only forward) and
  makes the branch at `refs/remotes/<remote>/<trunk>`, with no upstream. **A new branch starts
  from the remote trunk as fetched at its start, never from the local trunk branch** (F-510,
  `Start.tla`'s BaseFresh): changes land on the remote and the checkout runs detached, so
  nothing moves the local branch. A fetch that fails refuses the start
  `{:git, :fetch, status, output}`, one past its bound is `unknown`, and neither falls back to
  the local trunk. A path that holds anything else, an empty directory too, is refused
  `{:worktree, {:taken, path}}` with nothing made.
- **The add is made in steps, and is taken back whole** (F-901, `StartTree.tla`,
  `Sessions.Tree`). A mark, the ref `refs/caf/adds/<name>-<hash>/made|found/<branch>`, is written
  in one transaction with the new branch, and says whether this start made it. Then come
  `git worktree add --no-checkout`, `git reset --hard` in the tree, and the repository's
  `post-checkout` hook, with the arguments git gives it after an add. A hook that fails refuses
  nothing. The mark goes last, before the setup, so a marked tree holds no one's work.
- The checkout has 300 s of its own; every other git command has 10 s and the fetch 60 s. A
  checkout of 20,000 files took 60 s with four at once, at nice 19 on a host at 13 times its
  cores' load. So a start's worktree takes at most 577 s before its setup (`Tree.bound/1`).
- An add that fails or passes its bound is taken back before the start answers. First git's whole
  process group is gone. Then the directory is renamed to `<home>/worktrees/.taking-back/`, only
  when its `.git` file is this checkout's, for this path and branch. Then git's record of the path
  goes, and last, in one transaction, the mark and the branch, if this start made it and it still
  stands on its commit. The answer is `{:worktree, {:add, why}}`, or
  `{:worktree, {:add, why, left: […]}}` naming what stays, with the mark. Never
  `git worktree prune`, which drops other trees' records.
- The rename is there because git deletes a tree file by file. A removal that is cut leaves a
  directory without its `.git` file, which git refuses to remove again. The renamed files are
  deleted in a turn of the sweeps, which no answer waits for. A deletion that fails is logged,
  and the next start or sweep goes on with it.
- A start or resume that finds a mark, left by a restart or by a taking back that failed, takes
  that tree back first and then reads again. What it cannot take back refuses it
  `{:worktree, {:half_made, left: […]}}`.
- Whoever waits on a start counts from one function, `Sessions.start_wait/2`: `Sessions.start/5`
  itself, the row's deadline in `Delegates` and in `Mains`, and `Delegates.start_wait/1`, which
  `Delegates.start_delegate/7`, `go_on/5` and MCP's `start_delegate` and `run_delegate` wait by.
- Every start runs the setup, in a reused worktree too, so a project's setup must be safe to run
  again: a setup that failed or passed its deadline leaves the worktree as it is, and the start
  answers `refused{setup, …}`; the next start of the name reuses it when clean and runs the
  setup again. The setup runs with the host's `Shell.Reaper`, so a restart of the framework
  ends it with the call. The row's deadline covers the setup's.
- A resume takes its name's worktree as it is, changes and all (the work of the delegate that
  was killed), refuses one that is not there, and runs the setup.
- After a restart, a row refused as interrupted keeps its worktree, as any end does (F-640): it
  may be a resume's tree, whose main still needs it. An orphan's worktree stays with its process.
- **An ended agent's worktree stays until its main releases it** (F-640, `Start.tla`'s `Release`
  and `KeptUntilReleased`). Whatever ended it, the walk, its main or a lost process, the tree and
  its branch stay, and its row's `worktree` says `kept`: its main may read the files, or start
  the name again in the tree. A start of the name whose own row `ended` at that path and branch
  takes the tree as it is, changes and all, as a resume does, and adds one when none is listed.
  A start whose branch git lists at another path, most often a tree kept for another name, is
  refused `{:worktree, {:branch_in, path}}` before any add; the path's last part names that
  agent, whose main starts it again or releases it. The release is its own call,
  `Sessions.release_worktree/3`, the MCP tool `release(agent)` (a parent's of its delegate, the
  operator's of any agent), not an option of `end`: an end runs through a delegate's walk and
  claims, and a tree may need releasing after an end the main did not ask for. It sets the row's
  `released_at` and asks for the tree's sweep. A new start of the name clears it.
- **A worktree no one needs is removed** (F-311, `Start.tla`'s `Sweep`). An agent that ended for
  good (`Sessions.Agents.ended?/1`: a delegate `ended` once its report went in and no process
  of it may live, or whose start was refused; a main session its operator ended) is never
  resumed, so its worktree is swept once its main released it: at the tree's start, at each
  such end, the cue `Ends` takes, after the agent's services ended (`Sessions.sweep/3`), and at
  the release. No timer. A row merely
  `stopped`, as a finished delegate's whose report is not delivered yet, or one killed before
  its last reply, may still be resumed into its tree as it is, and is never swept. One sweep runs
  at a time. Its turn is taken in `Sessions`' process: only a path that is the worktree the
  framework made for that name, with every row at it ended and released, and no call of the
  name under way;
  the path is then taken, so a start or resume there is refused `{:worktree, :removing}` until
  the sweep ends. A path outside `<home>/worktrees`, such as a tool's `.claude/worktrees/*`, is
  never read. A path git does not list is left with no act. Any other is an act in `Acts` first
  (actor `framework`, `remove_worktree`, detail: the path, the branch, the head, why), then the
  checks: listed on the row's branch, so its head is the branch's and the branch keeps the work
  (never a detached head); `git status` clean; and no live job, service or copy of it (the
  app's `uses:`, which reads those parts' rows). Then `git worktree remove` without `--force`
  and the list read again, with no prune: removed once the path is gone from it. The branch is
  never deleted. A tree kept settles its act `failed` with the refusal and its state freed, so
  the next sweep tries it again; a restart loses the sweeps asked, and the tree's next start
  asks again.
- **A cut removal is swept again** (F-324, `Start.tla`'s `SweepClaims` and `CutTreeSwept`). The
  act's state is `<path>@<head>`. Acts never reopens an ended row and keeps its state claimed:
  one a restart cut (`interrupted`; a restart of `Sessions` alone closes the sweep's claims,
  which name it as `healer:`), one git did not answer (`unknown`, the tree perhaps still
  there), and one that removed a tree since made again at that head. So before its claim the
  sweep reads that state's newest act: none, the state itself; one ended, the attempt after
  it, `<path>@<head>~<id>`, so two sweeps after the same act meet in its claim; one open, its
  own state, refused `{:claimed, by}`. A tree the sweep reads gone after a cut act did go:
  the cut act is recorded `verified` (`Acts.record/7`, once, keyed as the attempt after it),
  and the sweep goes on to the copies. The cut row stays `interrupted` or `unknown`, as Acts
  keeps every ended row.
- **A swept tree's copies go after it** (F-323, `Start.tla`'s `CopyRemoved`). Once the sweep
  finds the tree gone, removed now or absent already (not listed, and nothing at the path; a
  folder someone made there keeps them), it removes each copy `Copies` knows of that agent's
  worktree, on every host, still holding the path: each an act of its own (actor `framework`,
  `remove_copy`, detail: the host, the copy's path there, the worktree), then
  `Copies.remove/3`, which takes the copy's turn first. Never while the tree is there. The act
  settles by the answer: `verified`; `failed` when the host refused (its turn or lock held, its
  project busy, or the host step ran and failed, F-667); `unknown` when it did not answer. The
  copy then stays, and the next sweep (the tree's start, or the next end-for-good cue) finds
  the tree absent and tries again: each sweep is a new attempt, its time in the act's state.
  No timer and no retry loop.
- **A tree with nothing to lose goes with no release** (F-689, `Worktree.tla`). Mains rarely
  release, so kept trees piled up. The tidy pass, `Sessions.tidy/2`, removes a tree whose rows
  all ended for good, or that no row names (`scope: :all`, every `<root>/<project>/<name>`),
  once it is clean, no job, service, copy or process (its working directory, read from
  `/proc`) uses it, and its head is landed or pushed. Landed: merging the head into the
  remote trunk (`git merge-tree --write-tree`) gives trunk's own tree, so every change of the
  branch is in trunk, a squash merge too; a merge with conflicts is not landed. Pushed: the
  remote branch of its name contains the head. Both read the remote refs as last fetched, with
  no fetch: a stale ref only keeps a tree. Anything else stays, and the pass answers why
  (`dirty`, `dirty_interrupted_start`, `unpushed`, `{:live, status}`, `{:used, what}`,
  `{:unknown, why}`). The pass reads with no lock, so a tree it finds removable is queued for
  the sweep, which takes its path as above, only while no row at it is live and no call of the
  name is under way, and reads every check again before `git worktree remove`
  (`NoWorkLost`, `NoLiveRemoved`). The removal's act names the ignored files it deletes. A
  pass is one bounded call, never a watcher: it reads `cap:` trees (20 by default), in path
  order after the last pass's last one; the app runs one at each sweep `Ends` asks when its
  config says `tidy: %{at: :ends}`, and the operator asks one, dry by default, by
  `CodingAgentFramework.tidy_worktrees/2` or the `tidy_worktrees` tool. While a heavy run
  holds its lease (`Scheduler.Table.unreleased/1`) the pass is refused, and so is each
  removal. The branch is never deleted. With `:ends`, an end is owed until a full pass that
  started after it answers, ok or failed another way (F-809, `TidyOwed.tla`). A pass refused
  for the lease, or met by a busy store, keeps its cursor and is put off on one timer (`retry`,
  60 s by default). An end during a pass runs one more pass at once after it. A restart of
  `Sessions` loses an owed pass, since nothing is written.
- **Unit git** (F-696, `UnitPush.tla`, `CodingAgentFramework.UnitGit`). An agent's git acts
  on its own unit go through the `unit_git` tool, not a raw shell command, which the safety
  check cannot tell from an act on trunk. The branch and the tree come from the caller's
  agent row; no argument names a branch, an author, config, hooks or `--no-verify`. A row
  with no branch (a main session), a branch that is trunk, or a tree not on the row's branch
  is refused. `push` sends `HEAD` to the remote branch of its name. A plain push moves it
  forward only. `force_with_lease: true` leases against the sha caf recorded at the
  branch's last push through the tool, or against "absent" when none was recorded, so a
  force push never overwrites a sha caf did not record (`NoForeignOverwrite`). `sync`
  refuses a dirty tree or a rebase in progress, then fetches and rebases onto the remote
  trunk; a conflict answers `{:refused, {:conflict, files}}` and stays in progress for the
  agent. `remove_worktree` is the tidy pass above on one named tree: a parent's of its
  ended delegate's. An agent's own tree is always refused `{:live, status}`, since its
  session runs in it. Each op is an act in `Acts` with its caller, branch, and old and new
  sha.

- **A lent login** (F-891, `LentLogin.tla`, `Logins.Lender`). A host with a node runs on copies of the
  workstation's logins, for the accounts its `lend` names. A copy never has the token that renews the
  login, so only the workstation renews: a session there, or the `Lender` when a token nears its end
  and none did. A copy goes over ssh as the input of a program, which holds a lock, refuses a number
  under the highest it saw, writes beside, renames, and answers with a hash. `lent_logins` keeps the
  number, the hash and the copy's end, and never a token. Taking an account out of `lend` does not
  remove the copy on the host: it works until its token ends. On the host an account whose copy ended is
  `waiting` (`Logins`' `lent:`): it is not lost and has no prompt, its held messages stay held, and it
  goes on once a newer copy is there. Only a failed turn marks it there (`LoginEvents`), never a
  screen. When the workstation's own login is lost, nothing is sent until
  a person logged in there, once. A node tells each wait as a fact, which clears the hash. So a host
  that was set up again gets the same copy once more, and the answer of a send from before is not kept.
- **The logins of the other hosts** (F-891, `Logins.Hosts`, `Logins.Facts`). A node tells the names of
  its accounts, then each login that changed. The instance removes that host's rows of any other
  account, and at its start the rows of a host that its config names no node on. When its link is first
  up after its start, a node checks each account's login once.

- **The orders on a node** (F-891, `StartLink.tla`, `StreamLink.tla`, `Sessions.Node`). A node starts
  it. A start runs in the worktree that `HostGit` made for it under the node's home, and is refused
  without one. It is also refused, `:given_up`, when an end `now` of that agent is stored behind it
  (`HostSeat.tla`, rule 5). It carries out the instance's starts, messages and ends, one at a time for each agent. It stores a
  mark before each act, and each order gets one outcome: `done`, `refused` or `unknown`. An `unknown`
  is never tried again by that order. The outcome, the facts it makes due and what was told are one
  commit. A message that did not go in is passed over once its outcome is stored
  (`PassedOver.tla`), so a resume goes on without it. If it turns up after all, the node tells the
  instance with a `late` fact. A busy store ends the node's look over its agents. The look keeps the
  acts that it began, and another one is due (`NodeLook.tla`). Every act dies with its node. An end is
  for the run that its mark names, so a late one never ends the next run.
- **A project's setup on a node** (F-891, `HostSeat.tla`, rules 10 to 12, `Sessions.Setup`,
  `Sessions.Setups`). A node's config names its `projects`, each with `setup`, `setup_timeout` and
  `env`. The order carries none of them. A start goes in this order: the worktree is found, the
  setup's commands run in it, a ref on the host marks them as done, the agent starts. With the mark
  they do not run again. A resume runs none. A command sees the project's `env` alone. It must bear
  being run twice, since a setup that was cut begins again from its first command. It must print no
  secret, since the end of its output is in the refusal of the start. A setup that leaves files that
  git does not ignore, or moves the branch, refuses the start too, and gets no mark.
  Before the first command, a second ref on the host says that a setup runs in that worktree and at
  which commit (`HostGit.tla`, rule 13). The mark takes its place in one step. While it stands no
  agent starts there, a resume neither. A removal deletes uncommitted files only where it stands and
  the branch is still at that commit. That the mark is missing proves nothing: an agent may have
  worked there.
  The node stores each command's process group before the command runs. An end `now` stops the setup,
  and so does a restart of the node, which then begins it again. A start is refused only once nothing
  of its setup runs. When that can't be reached, the start is `unknown` and the node carries out no
  other order of that agent. Only an end is answered, `unknown`, after one more try. The node tries
  three times, 60 s apart, then tells `left` as below, and looks on. Once the group is gone it tells
  `gone` with `ran: false`: no agent ever ran. The instance then frees the seat, waits for no head
  and resumes nothing.
- **What an unknown end left on a node** (F-891, `HostSeat.tla`, `Recoveries.Ends`). After an end
  that is `unknown`, the process may still run. The node ends it by itself, also while the link is
  down and after a restart, and so it does with an orphan. It ends it by its record alone, the pid
  and the start time. Each try starts with a read, so a process that is gone is no failed try, and a
  pid that another process has is never signaled. There are at most three tries, 60 s apart, each a
  row in `Acts` claimed before the act. The run's `gone` tells the instance as usual. After the last
  try the node tells the fact `left` once, with the reason. The end then stays `unknown` in
  `host_agents`, `["left", tries, reason]`, and the agent keeps its seat. A person ends the process on
  that host, which the node still notices, or orders another end, which has three tries of its own.
  It does not do what `Recoveries` does on a workstation: no viewers, and no symptom of its own. The
  symptom a person sees is the instance's to raise.
- **What an instance runs for another host** (F-891, `Link.Host`). Whether the host is heard
  (`Link.Heard`), the instance's side of the link (`Link`) and the ssh that carries it
  (`Link.Carrier`), under one supervisor for each host. The three start again together, since each
  would miss what another knew. A busy store ends none of them. While `Link` runs, it cuts the link,
  and the carrier dials again. When `Link` starts, it is *closed* and opens the store at a later
  request (`Link.Side`). So no loaded minute spends a restart.
- **One host's failures stay its own** (F-891, `Link.Hosts`). It runs a `Link.Host` for each host,
  each with the config's `restarts` as its budget. A host that spends it stays down, and so does one
  that could not start. No supervisor counts that end (`:temporary`), so neither another host nor the
  tree sees it. It is shown with what ended last, and starts again only when a person asks
  (`start_host_link/3`, an act in `Acts`).
- **A person is asked when a host is down** (F-958, `HostDown.tla`). `StuckLinks` reads each host's
  state at its start and at each cue of `links`. It records an end as the symptom `host_down`, one
  for each end by its `at`. An open row is a `restarts` prompt. A check that could not write comes
  again, so a busy store loses none. The row passes once the host runs, is at another end or has no
  node. While the host is starting, or could not be read, the row stays.
  An answer names its end, down to `Link.Hosts`. A host that runs, is starting or ended again since
  is refused by that name, and nothing starts. Two ends of one host never have the same `at`, also
  in one millisecond.
  A host that is off, asleep or unreachable opens no prompt. Only the dial's own process ends then,
  and the `Link.Carrier` waits and dials again (`Carrier.tla`), so no restart is spent.
  The text has the part's name and the crash's name (`Hushed.tag/1`), never what the crash held.
- **Where the links stand in the instance's tree** (F-891, `HostLinks`). `Link.Hosts` is the last
  part but for `MCP.HostCaller`, `Runs.HostAsker` and `StuckLinks`, there only when a host has a node. The tree is
  `rest_for_one`, so the end of `Link.Hosts` itself restarts no part but these three, though it uses one
  of the tree's own restarts. When an earlier part
  ends, the links start again and go on from the store. What a node tells is written in the process
  of that host's `Link`, so a slow write holds up one host. That process calls no other part: the
  cue goes out after the commit. A fact that is refused makes the link of its host `stuck`: no later
  fact is taken, and the agents there run on. `host_links/1` shows for each host whether its
  processes run and, beside that, whether the host is heard. The first says nothing of the second.
- **A person removes a host** (F-891, `HostSeat.tla`, rule 9, `HostSeats.Removals`). They are shown
  what it closes, and it is refused when that has changed. It changes the instance's records alone:
  nothing on the host is called or deleted, and the host may go on with each order it has stored. Its
  link takes no carrier and no order from then on, and is asked before each ssh, so none goes there. It
  reads as `removed` and not as cut. A message that waits for an agent there, or is sent to it later, ends,
  and its sender is told that it was not sent. Open orders are unknown, starts are over, and an
  agent that had a seat is noted, since it may still run there. It holds no name and no branch. A
  start keeps its branch while its last commit is on that host alone, until a person gives it up.
- **A person takes a removed host back** (F-891, `LinkReturn.tla`, `Removals.take_back/2`). Each order that it
  never confirmed is an end from then on, under its own number, so no start and no message goes out late.
  Behind those goes one new end for each noted agent, and only the answer to that one clears it. An agent
  whose host had lost its store gets none, and waits for a person's word. The host takes no start until
  each is cleared. Work left there is fetched, and the list tells the person of each end.
- **A build that has told a new kind of fact is not gone back from** (F-891). A fact stays on its
  node until the instance took it. An older build refuses a kind that it does not know, and the link is
  stuck until a person passes over the fact. So no build from before the newest kind of fact in use may
  be gone back to. The instance's build comes first, then the node's.
- **A tool call of an agent on another host** (F-891, `HostCall.tla`, `MCP.HostCalls`, `MCP.HostCaller`).
  It crosses as the fact `call`, under a uuid of its node's, and is stored `owed` with the cursor.
  `HostCaller` makes it through `MCP`, whose call log has that id. The log's row is written before the
  act, so a call acts at most once. One that a restart cut is `unknown`, and is never made again. A call
  under an older fence is refused by name, as it comes and once more as it begins. The outcome and the
  order `answer` are one commit. An answer that was refused, or may not have been read, comes to the
  agent as a message under the key `mcp-call:<id>`. So an outcome may be heard twice, and never not at
  all. An outcome too long for the link keeps its `ok`, `refused` or `unknown` and says its size.
  When a person removes the host, its calls are over in that commit: one that had not begun is not made,
  one that began keeps its row in the call log, and nobody is told.
- **A heavy command that an agent on another host runs there** (F-891, `HostRun.tla`, `Runs.HostRuns`,
  `Runs.HostAsker`). Its wrapper asks its node, which tells the fact `run`. The instance keeps a row, and
  `HostAsker` asks the pool for that host alone, under the run's id. The answer goes back as the order
  `run`. The row outlives a restart of either side, so a run that waits is asked for again. The command is
  the wrapper's own process, and has no timeout. So its lease ends with the fact `run_over`, or with the
  removal of the host by a person, and **never `host_lost`**: silence does not say that it ended. The
  `Scheduler` marks such a lease lost, warns, and `Scheduler.view/2` names the host it waits for. The end of
  its agent frees nothing by itself: the node says when the process is gone. A node with a new store gets
  the order of each open run again, with its process. The instance's build comes first, as for any new fact.
- **The node's half of such a command** (F-891, `HostRun.tla`, `Runs.NodePlug`, `Runs.NodeAsker`,
  `Runs.NodeRuns`). The wrapper is the same script, and a start on a node names it in `CAF_RUN`. It asks
  `POST /runs` on the node's own port, with the node's own secret, which lies in a file and in no command
  line. The row, with the wrapper's process, and the fact `run` are one commit. The same process joins its
  row when it asks again, and another one is refused `used`. The answer is stored before the wrapper hears
  it. The node looks at the process every 2 s, and tells `run_over` once it is gone. The end of the
  connection says nothing, as it ends when the command begins. With the link down the run waits, says so,
  and is refused `caller_gone` at its own wait's end. An agent runs only heavy commands there, on its own
  host. `--host`, `--pool` and any other class are refused `not_on_this_host`, with the name.
- **The node's half of such a call** (F-891, `HostCall.tla`, `MCP.NodeCalls`, `MCP.NodeCaller`). The call's
  row and its fact are one commit, and a client that is gone before it gets nothing made. The row is
  `later` before the agent hears that the outcome comes as a message: at the client's bound, or once the
  link is down for 15 s. An answer is marked `writing` before it is written. So a node that restarts in
  between says `unknown`, and an answer that finds nobody is `refused`.
  **`run_delegate` holds up no later call**: the node leaves it out of `after`,
  since its answer waits for another agent's work. The cost: a later call may begin before that delegate
  has started. One that names it can then be refused as an unknown agent, and the agent sends it again.
- **A call that its caller takes up again** (F-891, `HostCall.tla`, rule 8, `MCP.NodeCaller.take/5`). A command
  that waits gives its call an id of its own. When its connection breaks, it asks again under that id
  and joins the call, also after a restart of the node. The outcome goes into the call's row in the
  commit that settles the order `answer`, and only then is it told. **This is the exception to "never
  not at all": such a call is told to whoever asks, and to nobody else.** The fact says `kept`, so the
  instance sends no message, also when the node lost its store. The row goes 7 days after its outcome,
  never before it has one. A call that is asked again after that has its first outcome from the
  instance. The id alone makes nothing: when the node does not have it, that is refused
  `{:unknown_call, id}`, which does not say that nothing was done. When a person removed the host, the
  call stays open at the node, and the caller's own bound ends its wait.
- **`caf-call`, the command that waits** (F-891, `MCP.Command`, `MCP.OnNode.take/6`). A node writes the script,
  and a start there names it in `CAF_CALL` and the file with the agent's token in `CAF_CALL_HEADER`. An agent
  that is not on a node has neither. The script asks the node's own listener, `POST /call/<tool>`, and
  its id comes from there first. With no outcome after 5 s it names its id on the standard error, since a shell
  may kill it at any time. Its status says what is known: 0 `ok`, 1 `refused`, 64 a wrong command, 69 unknown,
  75 nothing made. Once the call may be stored, no answer says that nothing was made. A tool that is made on
  the node itself is refused `not_by_command`: its call has no row that can be taken up. That is about where the
  call is recorded, not about rights. A command line is readable by every process of the host's user, so
  anything secret goes through the standard input.
- **Where a call of a node's agent is made** (F-891, `MCP.OnNode`). A node has an MCP listener and an `MCP` of
  its own, whose tables are in the node's one file. An agent's config names that listener and has the token
  of its start. A start that is made twice keeps its token. The node itself makes `reload_tools`,
  `deps_bump`, `test_db_reset`, `kill_own` by pid, and an app's tool with `place: :node`. That tool gets nil for each part
  that only an instance has. What a host can't do yet is refused by name. The operator's tools
  are refused before anything is stored, since a login's code is among their arguments. All else goes to
  the instance. Once the link is down for 15 s, a read of caf's own and a call of the moment are refused,
  with since when. Any other call is stored, and its outcome comes as a message.
- **How old such a call is, and what it waits for.** A node says each fact's age as it sends it, by its own
  clock, and this host adds the time that the call is here. A call of the moment (`interrupt`, `merge`, an
  app's tool with `moment: true`) that is older than 60 s is refused `{:too_old, ms}` just before the act. A
  call names in `after` the earlier ones of its agent that were told `later` and had no outcome at the node.
  It begins once each has one here (`CallOrder.tla`). One with no row here holds up nothing. A call about the
  caller's branch brings the branch's commit. It waits up to 60 s for a fetch that brings that commit
  (`HostSeats.Commits`), and is then refused `{:commit_not_here, commit, why}`.
- **A person passes over a fact that can't be taken** (F-925, `Link.tla`, rule 11). A stuck link
  holds up its whole host. `refused_fact/2` answers the fact, whole, and why it was refused.
  `pass_fact/4` moves past it, and only a person asks for that. It names the fact by its number and
  the id of the node's store, since a lost store numbers from 1 again. The fact is never applied. One
  transaction moves the cursor, changes the rows and writes the act: a row of `link_passed` with the
  whole fact, who passed it over and what the rows read after it (`passed_facts/3`). So a pass that
  is asked for again answers the same and is one act. It is no row of `Acts`, whose one writer is
  another process.
  What the fact said is not known, and the rows say so (`HostAgents.tla`, rule 8). An order it was
  about is `unknown`. After any other fact the agent keeps its last state and reads as `lost`, until
  its node tells the next one. A `gone` that was passed over never makes an agent read as over. A
  login reads as `unknown` until it changes on its host. None of these holds up a later order.
  The pass ends the connection: the facts behind that one were dropped, and the node sends them again
  after a hello.
  A person learns of it from the symptom `stuck_link` (`StuckLinks`), one for each such fact. Each new
  connection tries the fact again, so the symptom stays while the link is down or up. It passes once
  the link is past the fact, the node has another store, or the host has no node any more.
  A node's lost store that can't be taken is such a symptom too. It is no fact, so nobody passes over
  it: only a newer build of the instance helps.
- **What an instance keeps of an agent on another host** (F-891, `HostAgents.tla`,
  `PassedOver.tla`, `Sessions.Hosts`). Three tables that only the link's transaction writes.
  `host_agents` has the agent's state, from its node's `agent` facts alone. The outcomes of its
  last start and its last end stand beside that. `host_turns` has each turn with its report, also
  one of an older fence, which is not the agent's any more. The node tells a turn as it ends, but for
  that of a start's first message, or of a message whose order says `chain`, as one that carries an
  end does (`HostChain.tla`). Such a turn is told once the commands that it left are over, with the
  chain's last reply. When the process is gone or 4 hours are over first, `open` names the commands.
  With `stopped`, `limit` or `logged_out`, it is no report: the turn ended so, or a later one did
  while it waited. `host_messages` has the link's last word
  on each message, and why no answer to it is waited for any more (F-931, `HostReply.tla`). When a node comes back with a new store, an agent that may still have a process
  there reads as `lost`, and an end goes out for it. Its last end is `unknown`, `store_lost`, also
  after a give-up, until a start there is done: the node knows nothing of that process, and refuses a
  start while it answers under the agent's name. No order goes out for a message that is known to
  have gone in, nor for one under an older fence. The links call these functions, but no order goes
  out yet: the mail can send one (F-929, "A message to an agent on another host"), and every agent is
  still here.

- **What the parent of an agent on another host is told** (F-891, `HostReport.tla`, `Delegates.HostReports`).
  Built and not started yet. One process reads the turns and the starts that the links stored, and stores
  what follows in `Mailbox`, each under a key of its own, so a restart tells nothing twice. The report is
  the first turn of the brief, or of the word that a resume begins with. A turn that stopped at a limit or
  with the login lost is none: the parent hears why and what to do, and the next turn is the report. When
  the start is over with no report, one notice says why, and names the brief if no agent got it. It is
  never said that none will come: a report that is told later is given. One turn goes to an agent once,
  also when it answers that agent's own message too (`host_turn` in `messages`). `host_reports` has what
  was told of each start.

- **Git between hosts** (F-891, `HostGit.tla`, `CodingAgentFramework.HostGit`). Built and not
  called yet: agents still run on the workstation only. A host has no login to the forge. The
  workstation pushes the commit a start begins at over ssh, and fetches what the agent committed
  into `refs/caf/hosts/<host>/<start>/<branch>`. A branch has one holder over all hosts, a row of
  `host_starts` (`HostGit.Starts`). It is released once the start's end was told and the commit it
  named is here. A landing marks its row for the time of the merge, so a cut one is found again.
  A worktree goes from its host with its branch, by the commit fetched last and the start's own mark
  there, and never with uncommitted work in it.
  Something may move the branch after the end was told. Then a person names the commit that is the
  end, the told one or the fetched one (`HostSeats.Acts.choose/5`). Both get a ref under
  `refs/caf/kept/<host>/<start>/`, which nothing here removes. A person can also have a host asked
  again (`ask_again/3`): it is fetched first, so no commit goes unseen.

A part that waits on a reader within a call (a start waiting for its session file) reads it
again at a fixed interval until the call's deadline. That wait is part of the call's answer and
its timeout, not a hidden one. Everything else follows the reader's cue.

The answers are explicit: `started{…}` or `refused{reason}`, then `finished`, `killed` or
`late_report`. A delegate's subagents count for tokens and as work still going for its parent,
and one with no closing event ends after a bound.

**Interactive delegates** (F-137; `Delegate.tla` with `Interactive`). `start_delegate` with
`interactive: true` runs Claude Code's terminal interface, as a main session does, held the
same way, so a person can attach and type: its agent row is of kind `delegate`, role `parent`,
and `Sessions.Agents.headless?/1` is false for it, so `Mailbox` gives it a main session's
transports. `Delegates` needs the host's `Registry` for it. A brief longer than a launch
carries goes as a pointer to its file (F-155, "The launch").

- Its brief is stored first, as any delegate's, then marked by `launch`, and the start carries
  it as its prompt. Its worktree is marked trusted on its account before the start, so no
  trust dialog shows ("Startup dialogs", F-255); when the mark was refused, the operator's rule
  presses the trust dialog (F-286), and it presses the imports dialog too (F-313). Another
  startup dialog its start meets (a start's menu) waits on a person, as any interactive
  start's does. Its settings carry the waiter
  hook in its launch overlay.
- Its report is the reply to the brief's uuid, read from its transcript: the last reply that
  ended a message of the turn whose user line holds the brief's mark (or, after a resume, the
  word to go on's), once that turn has ended: a later user entry began another turn, Claude
  Code's turn-end line (`system` `turn_duration`, written after the reply and the Stop hooks'
  `stop_hook_summary`; checked against each pinned Claude Code version) follows the reply, or its
  session file reads its turn ended. A background command the turn started may run on after the
  turn, and the session file then reads `shell`, which `Delegates` reads as a turn not ended; the
  turn-end line ends the turn whatever the file reads (`Delegate.tla`'s `ReportTurnEnded`, F-269).
  But a turn that ended while a background command or subagent it started still runs is not the
  agent's answer: Claude Code wakes it with that work's `<task-notification>`, and it goes on in
  a new turn (F-543). The report is the reply of the first turn of its chain that ended with no
  such work open; the chain is the brief's turn, then each turn a task's notification began. A
  person's or a message's turn is not in the chain, and the chain goes on after it, unless the
  chain's work ended in that turn: its end then closes the chain (F-943, `AbsorbedReports`). A turn the
  waiter's text begins is that row's, though that text begins with a `<task-notification>` too:
  its first line holds the row's delivery mark, and its reply answers the row, not the brief
  (F-627, `Delegate.tla`'s `MessageReplyNotReport`). A row queued into a turn of the chain, the
  brief's or one its own work began, leaves that turn in the chain, so a delegate that takes a
  message in the turn that ends its work still reports (`OwnTurnReports`). A compaction ends no
  turn: Claude Code writes its summary as a user line (`isCompactSummary`) and goes on with the
  turn it was in, so that line begins none (F-914, `Reply.tla`'s `ReportArrives`,
  `Break_Reply_SummaryOpens`). A chain's turn that
  ended with work open is progress, which sends the parent nothing: the parent pulls it with
  `look` ("A delegate's status is pulled, not pushed", F-673). The wait has a bound: past
  `open_bound:` (default 4 h) from `Delegates`'s first
  read of the latest such turn (a lease wait not counted, F-722), or at once when its process is gone with the work open, the row
  is `finished` with the framework's notice in place of a report (`taken_by` `open_work`), which
  names the open work and holds the last reply (`Delegate.tla`'s `ReportReady`, `OpenBound`,
  `NoReportFromOpenTurn`, `FirstClosedReported`, `Break_Delegate_OpenTaken`). A command an own
  turn started after the report runs on as a headless one's does ("A report waits for the work
  of its brief"; `Break_Delegate_BackgroundHolds`). A message due to the delegate
  still goes by its transports' own rules. Never the transcript's last reply: a person may have
  typed a turn of their own since (`Delegate.tla`'s `ReportAnswersTheBrief`,
  `Break_Delegate_LastReply`). Once its marked line is found, `Delegates` keeps that line's
  byte offset in memory and reads the transcript from it (F-137's new-4, F-142); a restart reads
  from byte 0 once, and a mark no longer at its offset is looked for again.
- Its process gone with no such reply, it is resumed once, as a headless one is, and the
  resume carries the word to go on (or the brief again) by `launch`.
- Its stop is a main session's: SIGTERM after an `idle` read. `Mover` moves it as it moves a
  main session (`Delegates.launch/2` answers role `parent` for it).
- A parent's fixes reach it as they reach a main session (F-137's new-3, built in F-142). Its
  interrupt is Escape through the `Inlet` (`Inlet.interrupt/3`), checked: the screen shows a
  turn running, the press lands as its own tmux command, and the screen then shows the turn
  ended. Its permission request is the `PermissionRequest` `Intake` holds for its session, and
  the answer goes there (`Intake.answer/4`), never as keys. The state a fix claims is read from
  `Intake`'s rows of its session in place of a `Stream` row: the newest event's id (any hook
  event moves it), the held requests' ids, and whether its process runs.

## Headless delegates

A delegate runs `claude -p --verbose --input-format stream-json --output-format stream-json
--replay-user-messages --permission-prompts host --permission-prompt-tool stdio --session-id <id>`
(without the prompt tool the pinned Claude Code denies what would prompt, `permission_denied`,
and sends no `can_use_tool`, F-221), and a resume names
`--resume <id>` in place of `--session-id`, which Claude Code refuses beside it (Claude Code
2.1.322; each flag checked against each pinned Claude Code version; without `--verbose` it exits at
once; sources in `docs/build-notes/F-31.md`). `Stream.tla` models this section. This removes screen
reading for delegates:

- **Held, apart from the framework.** Each delegate has a directory
  `<home>/streams/<session id>/`. It is named by the session id, which a resume keeps and a new
  start does not, so a new start of a name that ended never reads the old log. Each process has
  its own FIFO `in.<n>`, with `n` the row's resume count, made with `mkfifo` by the follow
  before the process starts; an old one stays, unread. dtach holds this wrapper, run by `sh` in
  the clean environment, with the directory, the FIFO, the host's `ps` and `sleep`, and the
  command:

  ```sh
  d=$1 f=$2 p=$3 s=$4; shift 4
  exec 3<>"$f"
  ( while t=$("$p" -o stat= -p $$); do case $t in *Z*) exit;; esac; "$s" 1; done ) </dev/null 3<&- &
  exec "$@" <&3 3<&- >>"$d/events.jsonl" 2>>"$d/stderr.log"
  ```

  **A keeper holds the pty** (F-363). The delegate's three streams leave the pty. With no
  process on it, dtach's master reads end of file from the pty, waits in `wait()` for its child,
  and accepts no connection until the child exits. Then each check of the socket
  (`Holder.state`, `dtach -p`) stays in the socket's queue of 128, and every check after that
  waits out its shell. So the wrapper's background shell keeps the pty, with stdin from
  `/dev/null` and the FIFO closed. It ends once the delegate's pid is a zombie or gone. A
  zombie's state holds a `Z` on Linux's and macOS's `ps`. `kill -0` would not work: it is true of
  a zombie, and the master reaps the delegate only after its pty read fails. The delegate leads
  the pty's session, so its exit usually hangs the pty up and ends the keeper at once. Failing
  that, the keeper ends within its 1 s poll, and the socket goes with it. That `sleep` is a
  poll on the host, and nothing in the framework waits on it.

  The delegate's stdin is the FIFO opened read-write, so it holds a writer itself and its stdin
  never reaches end of file: the framework's restarts and its writers' exits never end it.
  `exec` makes `claude` the held process, with the pid `Holder.Process`'s record of the hold
  holds, with its start time (F-118's new-4; the wrapper's own `pid` file went in R7). That
  record, not a session file, gives a delegate's pid: nothing shows that `-p` writes one, and a
  headless session has no `--name` to match. `Sessions` reads it only after `Stream` has read
  the `system`/`init` naming the session id, and checks the socket again. That init, with the
  pid alive, confirms the start; with the pid gone after it, it confirms the start too, since
  the hold removes an earlier hold's record and so the record is this start's (F-187's new-4,
  built in F-191: a first turn at a usage limit exits at once), and the row is then a running
  one that exited, settled as any exit. `Stream` sees an exit only of a
  process it knows was started: `Sessions` tells it once it held the process, and a read or a
  write's check that finds the socket live tells it too; without that, the socket a resume
  has not yet replaced would read as the new process's exit.
- **Events are read from an offset.** `Stream` reads only whole lines of `events.jsonl` (a line
  without its newline is still being written), and handles each event and saves the offset in
  one transaction, so no event is handled twice or skipped across restarts. A resume appends to
  the same log. A death can leave a last line without its newline; the follow again ends it with
  one before the new process starts (the old one is gone, so no one else writes the log), so it
  is one line that does not parse and the next event is whole. The follow again also sets the
  turn ended: a process that exited during a turn ran no `result`, and the resumed one starts
  none of its own.
- **The log can lose its end, and the offset does not** (F-974, `StreamCut.tla`). The offset is synced
  with its row, the log is not. So a loss of power can take the log's end, and a person can cut it. An
  offset always stands right behind a newline, so before each read `Stream` looks at the one byte before
  it. Another byte, no byte or no file says that this place is gone. The look is made anew each time, so
  a file that comes back is read on. While the place is gone:
  - No read goes on from there. With the process alive the answer is `{:unknown, {:log_place_gone,
    offset}}`. With the process gone the log counts as read, and the exit is settled as any other.
  - A follow again starts at the log's end: what is before it was read, or can't be told from it.
  - No end is written, and a move ends nothing. A row from before the cut can't say that a turn ended.
  - The operator's forced stop ends the process by SIGTERM, whatever its turn does. Its answer is
    `{:stopped, :log_lines_lost}`, and a row with no report gets the reason `log_lines_lost`. The stall
    notice to the parent names this stop, since no other one ends the delegate.

  The row counts the places lost (`cuts`); `agents` and `look` show them as `log_cuts`. The keys of the
  idle and stall notices have this count when it is above 0, since an offset can come a second time.
  Lines lost behind the offset can't be seen, and neither can another file with a newline at that byte.
- **A stored row that can't be read is left alone** (F-978). Its offset and its messages are not known, and
  a new fold in its place would send a message again. So `Stream` logs it once at its start and never
  writes it. Each call for that session answers `{:unknown, {:row_unreadable, session}}`, and the other
  sessions are read as before. `Mailbox` keeps the session's messages as they are. `agents` and `look`
  show `row_unreadable`. The operator's forced stop alone ends the process, by SIGTERM, and answers
  `{:stopped, :row_unreadable}`. A notice tells the parent that the last reply was not read (F-975).
  Nothing removes such a row yet.
- **Writes are lines, claimed once.** A message, an answer, an interrupt or an end is one JSON
  line. Its row is marked first (a message's in `Mailbox`, an answer's, an interrupt's or an
  end's in `Stream`), then the line goes to a spool file `out/<uuid>.json`, and the
  host's one writer starts `sh -c 'exec 3<"$1" && rm "$1" && exec cat <&3 >"$2"' sh <spool>
  <fifo>`, with the FIFO of the process the write was checked live for. Removing the spool is the
  claim: once it is gone, the line goes in whole, by a process that does not end with the
  framework (it runs with no reaper); while it is there, nothing of it went in, and after a
  restart the writer starts it again. So a line is never written twice and never cut, whatever
  its length. `Stream.take_back/4` takes a message back that no claim took, by a rename of its
  file to `out/<uuid>.json.back` (F-891, `StreamLink.tla`). Only one of the rename and a claim's
  remove finds the file, so a message taken back never goes in, and one that was claimed is
  refused as `:claimed` and left to its evidence. A claim names one process's FIFO, so a line waiting at that process's exit never
  reaches the next process beside its resend (F-51's build note, new-1). One message line is in
  flight per delegate at a time, and every other line is kept
  within the pipe's atomic size (512 bytes on macOS; a deny's message is cut to fit), so lines
  written together never mix. A line that does not parse ends the session, so each is built by
  one encoder.
- **Turns are events.** A turn ends with exactly one `result`, whose `user_message_uuids` name
  the messages it took. A message goes in only after its delegate's turn has ended: one written
  during a turn joins it. A delegate can start a turn by itself (a background task that ends
  wakes it); a message that joins such a turn is accepted, and is still delivered once, by its
  replay. The fold reads such a turn busy from the command's end, before its init, so
  `Mailbox` hands nothing into it ("When a delegate reads idle after a background command").
- **Delivered once, seen.** A message carries a uuid of the framework's, and with
  `--replay-user-messages` it comes back with that uuid and `isReplay`. Its sending mark, the
  row in `Mailbox`, is settled by the replay that `Stream`'s fold reads; `Stream` keeps the
  line's claim and the replay, not a message state of its own (R7). The fold's record per
  uuid (`writing`, `delivered`, `undelivered` at the exit, the result, `exited`) stays as the
  claim's evidence, which `Mailbox` settles by, and as the claim's guard: `Fold.check/2`
  refuses a uuid used before, and a message while another is `writing` or found
  `undelivered`, as defense in depth behind `Mailbox`'s one row in flight (F-125's new-3). When the delegate exits, a
  message with no replay in the log, read to its end, is delivered if the transcript holds its
  uuid and undelivered otherwise; it is never written again blind. Since no line of an earlier
  process reaches a later one, "undelivered" is final. `Mailbox` makes it due again for the
  resumed process, first, under its same uuid, before any other row to that delegate. Claude Code drops a user line whose uuid its transcript holds; with a FIFO per process
  the framework does not rely on that, and the same uuid is defense in depth.
- **A claim needs a reader.** Opening the pipe for writing waits while no process reads it, so
  the writer starts a claim only for a live delegate, under the write's deadline, and
  `Recoveries` ends a claim command still waiting past it, by its pid and start time. One left
  waiting at an exit waits on a FIFO no process reads until then. The
  wrapper's pipe is made with `mkfifo`, which `Programs` names.
- **Permissions.** A request is a `control_request` with `subtype` `can_use_tool`, its
  `request_id`, `tool_name`, `input` and `tool_use_id`. Its row is held, then answering, then
  answered when the answer's replay is in the log; a `control_cancel_request` with its id
  cancels it, and the delegate's exit loses it. Unlike a hook, it waits in Claude Code through a
  restart of the framework, so a held row stays answerable, with no deadline of its own: a view
  flags a request held longer than 10 minutes, and nothing answers it but a person, an agent's
  `answer`, a cancel or the exit. A delegate's hooks are not needed for its own turns; its
  events are the log.
- **Ending.** An `end_session` request ends the session and cuts a running turn, so it goes in
  only after the report is delivered and the turn has ended. `Delegates` checks the report
  before it asks for the stop: the report's row in `Mailbox` settled delivered. `Sessions`
  then reads, through the `open_to:` function the app hands it (`Mailbox.open_to/3`), that no
  row to the delegate is sending or due (F-125's new-2): `caf_sessions` does not use
  `caf_mailbox`, which reads `Sessions`' rows. `Stream` refuses the end while the turn runs, and refuses a line once
  an end is marked; behind the report, its turn check is defense in depth. `Sessions` sees the exit by the pid; one that does not exit within
  the stop's deadline is ended by `Recoveries`.
- **Rate limits.** A `rate_limit_event` carries the account's windows, among them
  `seven_day.utilization` (0 to 1) and `resetsAt`, as the status line does. `Usage` reads the
  latest one of each delegate's log as it reads a status line. The field is marked internal, so
  the check against each pinned Claude Code version covers it.
- **A retry of the API is read** (F-893, `Watchdog.tla`'s `Retry`). When a request fails and can
  be tried again, Claude Code writes a `system`/`api_retry` line before each try. The fold keeps
  the newest as `retrying`: `since` (the time of the read that saw the first try), `attempt`, its
  bound `max`, the `error`'s kind (`overloaded`, `rate_limit`, …) and the HTTP `status`, nil when
  no answer came. An error that is not one word of letters, digits, `_` and `-` reads `unknown`,
  so no free text is kept. The turn still runs, so the state stays `working`; the tree, `agents`
  and `look` show `retrying` beside it. It ends with the turn's next line of its own (an assistant
  line or a tool's result), its `result`, a new `init`, or the process's exit (`RetryEnds`). A
  subagent's line does not end it. It is the last thing seen, not proof that the session still
  retries: once a try works, its answer may take minutes to write its first line.
- **What failed to load at the start is read** (F-893). `system`/`init` names the MCP servers with
  their status (`mcp_servers`), the servers whose config was skipped (`mcp_server_errors`) and the
  plugins that failed (`plugin_errors`). The fold keeps each that failed in `start_errors`: its
  `kind` (`mcp` or `plugin`), `name` and `reason`, which is the error's `type`, or the server's
  status when it gave no type. `connected`, `cached`, `pending` and `disabled` are no failure; any
  other status is, a new word too. The error's `message` and `path` are never kept, as they may
  quote a URL or a header, and a name or reason with characters no plain name has reads `unknown`.
  Each init replaces the list, a resume clears it, and it stays once the process is gone. The
  tree, `agents` (`detail: true`) and `look` show it. The delegate runs on without them: nothing
  is refused, retried or told. A server `pending` at the init that fails later shows at the next
  init, since no line before it says so.
- **A start without its hooks or servers fails** (F-893, `Start.tla`'s `BareNeverRuns`). Claude
  Code's `--bare` runs no hook, may become the default for `-p`, and has no opt-out. Before the
  hold, the start writes on the agent row what the first init should show (`expects`): whether the
  settings have a `SessionStart` hook for every start, and the names of the MCP servers passed.
  A process whose hook wrote no `hook_started` line before its first init has its hooks off. One
  whose init names none of the servers, neither in `mcp_servers` nor in `mcp_server_errors`, took
  none of them. A server listed as failed is listed.
  - Such a process is never `running`. Its row is an `orphan` with the reason
    `{:hooks_off, release}` or `{:servers_missing, names}`, `Recoveries` ends it once by its
    record, and the row keeps the reason until the next start. The start or resume is refused with
    it, so the parent is told, and nothing makes it again.
  - `Delegates` reads the turn of a headless row only once its start is confirmed. Else the "Not
    logged in" on which a bare process ends would mark a healthy account.
  - The check may end a process only on a release whose start lines were recorded
    (`Sessions.StartCheck.recorded/0`: 2.1.322 and 2.1.354). On any other the process runs, and
    `expects` names the release as `unchecked` and says what was `missing`. So a new pinned release
    needs a run of `cli_start_lines_test.exs`, then its line in that list.
  - An app with no such hook and no servers has nothing to check, and is not checked. Nor is a row
    of an older build, which has no `expects`.
- **Claude Code's own bound on background work never acts** (F-893). For `-p` it stops background
  work some time after the last turn, 10 minutes by default
  (`CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS`), but only once stdin has closed. A delegate's stdin
  stays open, so no value of it changes anything here, as recorded on 2.1.322 and 2.1.354. Only a
  stop of the delegate ends such work.
- **No trust dialog.** A headless session skips the workspace trust dialog.
- **Its viewer** is a tmux pane that renders the event log as readable text, opened and
  reopened like any viewer, with the command `Sessions` answers for the row. It waits for a log
  that is not there yet (`tail -F` until the renderer exists). It writes nothing.
- **A stop ends with the socket.** `ps` stops listing the process a moment before dtach removes
  its socket, so a stop is done only when the pid is gone and the socket has ended; a resume
  before that is refused, and the caller resumes after the stop's answer.
- **Checked against each pinned Claude Code version**, with the flags: whether `-p` writes a session
  file (which could stand in for `pid`), and the init's order: whether `system`/`init` comes before
  the first line is read. Claude Code 2.1.322 writes it only after it read its first line (the
  end-to-end run of 18 November: no event in 3 minutes with nothing on its stdin), so the start
  writes its first line through `Stream` right after the hold, before it waits for the init
  ("The first line"); the tests' stand-in runs in that shape (`:on_message`), and a Claude Code
  version that writes it at once needs no change. And the drop of a user line whose uuid the
  transcript holds, with a turn cut off at the exit: 2.1.322 may run such a line again
  (F-51's build note, new-4). The framework does not rely on the drop.

A main session stays interactive. `Screen` reads only a main session's screen: its dialogs by
label, a typed command's result line, and whether its input box is empty before a typed write.
A dialog no rule names is still read when it is a numbered menu (F-198): two or more options
numbered from 1 in a row, the marker on one, under a title and a rule, and one of Claude Code's
menu footers, "Enter to confirm · Esc to cancel" or a permission dialog's "Esc to cancel · Tab
to amend" (F-228), drawn in place of the box or above it; drawn in its place, the box's named rule
may be all that follows it, and the `╌` rules inside it are no text. So a permission dialog no
reading names (a read outside the working directories, F-228) reaches a person as a menu, not an
unread screen that leaves the agent idle. Claude Code's own question (`AskUserQuestion`,
F-230) is one too, by its footer "Enter to select · ↑/↓ to navigate · Esc to cancel": under
its rule a header (`☐ <header>`), the question, its numbered options each with a description
line, a rule inside the dialog and "Chat about this" after it. The inbox shows the question and
the labels; the descriptions go in the detail. Its free-text option, "Type something.", is left
out, since Enter on it opens a field in the same dialog and no press answers it; a person who
wants their own words picks "Chat about this" or `esc` and sends a message. A press counts the
rows as drawn, the one left out too. A form of several questions, or one that takes more than
one answer, is not read. Only with such a footer is it a menu, so a
numbered list in the agent's own output never reads as one; a dialog a rule names (trust,
imports, the usage limit's menu) keeps its rule. A run drawn dim on the
input box's line (`ESC[2m` up to the reset) is a prompt suggestion, never typed text: a box
holding only a suggestion is empty, so the pane is captured with its escapes
(`capture-pane -e`). Only the screen sees a suggestion; what a person types and sends reaches
the framework from `UserPromptSubmit` (F-194).
Its fixtures are captured from a real session once per pinned Claude Code version by a script,
run and reviewed, with names and paths scrubbed; no test runs the real Claude Code. They include
a session launched as the framework launches a main session (`--name`, `--remote-control`),
whose name 2.1.322 draws inside the rule above the box, at 120 and 400 columns. Nothing `Screen`
reads depends on the width: a viewer's window takes the size of whoever attaches, so a person's
attach redraws the screen at their width (F-153's new-2).

**Delivery into a main session** (a report, a reply, a message) types nothing (F-114). Each
main session's launch overlay (item 11's settings overlay, for the main role) names a `command`
Stop hook with `asyncRewake: true` and a `timeout` of 7,200 s; the account's settings do not,
since a headless delegate's transport is `stream` (F-121's new-3). `Intake.waiter_hook/5` gives
the fragment, as `hooks/4` gives the account's; `Sessions` puts it into an interactive
session's overlay at its start when the app gives it `Intake`'s port and the secret's file
(`waiter:`, R7). An overlay's `hooks` add to the account's per event, the account's first, so the waiter
never drops `Intake`'s own `Stop` hook (F-123's new-2). The hook is `sh -c` around `curl` (F-121's new-2): it posts the Stop hook's input
to `/hooks/<account>/waiter` (a path of its own, so the body is not stored as a `Stop` event)
and waits. Claude Code keeps a command hook's text in the session's transcript, so the
command names the secret's file (`secret_file`), never the secret (F-863). When the hook
runs, the shell reads the file's first line with its builtin `read`, checks it against the
secret's characters and length, and puts it in a here-document that curl reads as a config
on file descriptor 3 (`-K /dev/fd/3`); then it `exec`s, so the secret is in no process's
arguments while it waits. A file it cannot read, or one that fails the check, exits 0 before
any post, as a failed post does: no wake, and `Intake` holds no waiter. `Intake` holds it: a hold of kind `waiter`, one per session, whose
decider is `Mailbox`. When a row is due, `Mailbox` marks it sending by the waiter and calls
`Intake.deliver`, which hands the text to the session's waiter: `{:ok, :sent}` once written,
`{:refused, :no_waiter}`, or `{:unknown, reason}` when the connection closed before the write
was confirmed. The program writes a response that is not empty once whitespace is stripped to
stderr and exits 2, and Claude Code starts a turn with it, even when the session is idle;
anything else, a failed post included, exits 0. Each turn's end starts the next waiter, and
the last turn's waiter still waits while a person's typed input runs a turn. The text carries the
row's uuid on a last line of its own (`[delivery <uuid>]`), which the transcript keeps, so
the settle finds that row's lines and never a look-alike (F-125's new-4). A row riding it has
its own mark after its own part, so the carrier's comes last; a mark the row's own text holds
goes as `[quoted delivery <uuid>]` ("Delivery", F-858). The conversation shows the line as one
`prompt` entry of the message alone, without the notification and the Stop hook's words, its
`messages` every mark and its `message` the last (F-858). Claude Code
2.1.322 queues the text: within about a second a `queue-operation` line `enqueue` holds it;
then an idle session takes it with a `dequeue` and a user line (`Stop hook blocking error
from command "Stop": <text>`, inside a `task-notification` and a `system-reminder`), and a
running turn takes it at its next tool boundary with a `remove` and an `attachment` of type
`queued_command`, with no new user line and no new turn. The take confirms the delivery:
`{:ok, :sent}` says the text was written, not that it was read, so the row stays `sending`
until the transcript's take settles it, or the bound in "Delivery" passes with no line
(F-123's new-1). `Mailbox` reads the session's transcript through `Transcripts`, from the
offset read before the mark. A draft a person left in the box is not touched, so the box need
not be empty.

**The waiter's connection** (F-121's new-1). A handler waiting on Bandit is not told that its
client closed; only a write finds it. So the response is chunked from the start: status 200 at
once, a newline every 5 s (the heartbeat), and the text as the last chunk; at `Intake`'s
deadline, 2 minutes under the hook's `timeout`, it ends with no text. A failed write ends the
hold (`Hold`'s cut). A connection can die unseen until a heartbeat fails, and text written to
it in that time is not read; the transcript then has no line, and `Mailbox` makes the row due
again. Every `Stop` event starts a waiter, a blocked one too (measured on 2.1.322: nine
blocked `Stop`s left nine live waiters, F-157), so a session has several live connections. The
newest is the session's waiter, and each older one still held is answered empty at once: its
program exits 0 and wakes nothing. A waiter whose text is in flight is not replaced: a newer
one waits behind it and takes its place once its hold ends. A waiter is answered empty only at
its deadline or once a newer one is live, or when its decider passes it
(`Intake.pass_waiter/4`, F-241): a reload does, so no waiter's text can wake the session
between the reload's keys and its Enter. No waiter is passed for a release that can't be typed
into (`Inlet.typable/1`), since the session would then have no way in. A reload that finds a
waiter as it types goes back for one more pass, once (F-986). `Intake.tla` models the waiter as
`Hold`'s third instance (F-123), and the newest kept as `Superseded` (F-157); `Reload.tla`
models the pass.

A session with no waiter (before its first turn ends, after a waiter's deadline, or after a
restart cut the waiter's connection) gets nothing that way, and `Intake` knows it
(`Intake.waiter?`), once a heartbeat has found a connection that died. A start that carries
the first row as its prompt (`launch`, "Delivery") needs none. What is due is held until
a waiter connects; a view shows a session idle with no waiter and something due, and the
`Inlet`'s checked write reaches it, as one more transport of the same row. It **pastes** the
row (F-279, decided), any number of lines, the row's uuid at its end, only when the session
file reads idle, or `shell` (its turn ended with a background command still running, F-406,
"Delivery"), with no waiter held and the screen shows an empty box, both read again in the
write's own step. The text, inside bracketed paste's own markers (`ESC [200~` and `ESC [201~`,
F-287), goes to a tmux buffer named for the row's uuid, from stdin, never on a command line
(`load-buffer -b <name> -`); the buffer is pasted as it is, its escapes kept and its newlines
kept, and dropped, under the pane's tag check in one command (`paste-buffer -S -r -d`); and
Enter goes as its own command once the box no longer reads empty. A buffer named per write
holds that write's text whatever another writer loads between the load and the paste
(`Agent.tla`'s `PastesItsOwnText`, `Break_Agent_OneBuffer`). Claude Code draws a long paste
folded, `[Pasted text #1 +N lines]`, and submits all of it; the screen is not read back as
text, and the transcript's user line, which carries the whole text and its mark, settles the
row. A text with a control character other than newline and tab is refused, since an escape
could end the paste's bracket early. The framework brackets the text itself, not tmux
(`paste-buffer -p`), since tmux brackets only for a pane that saw the program turn the mode on,
and a pane that attaches under dtach after the program started never sees it. A row past the paste's bound
(`Transport.Typed.bound/0`, 8 000 bytes, set low and not measured) goes as a pointer (F-142):
`Mailbox` writes its whole text to `<home>/due/<agent>/<row id>.md` (`Sessions.due_dir/2`), and
pastes one line, "A message for you is in <path>; read it.", with the row's uuid at its end.
Each interactive start of the agent passes that directory by `--add-dir`, so reading the file
never asks permission, and it holds only the agent's due texts. The file stays after its row
is delivered: the line is taken before the agent reads the file, in the turn it starts, and
the framework keeps its data. The transcript's user line settles it as any typed row, and its
turn's end brings the next waiter, so no row waits for a person's typed input. A row past the bound
with no home to write its file in is refused, and waits for a waiter (F-240, `Delivery.tla`'s
`Wake` and `WaitBound`). An idle session with no waiter starts none until a turn of it ends,
and a restart cuts the one it had, so the `Inlet` types **the wake line** once in the row's
place, with the session idle and no waiter held: `[framework] a message is waiting for you.
[wake <uuid>]`, the uuid of the row it wakes for in a mark that is never a delivery's, so a
wake settles nothing and a reader of the prompts knows it as the framework's (F-430b).
Its turn ends at once, the Stop hook's waiter connects, and the waiter carries the row whole,
as any row. The wake line is its own act, once per row: its mark (`woke_at`) is written before
its keys go, so a restart never types it again (`WakeOnce`, `Break_Delivery_WakeInMemory`).
Past `Mailbox`'s `wait_bound:` (10 minutes from the wake line's mark, not measured) with the
turn still ended and no waiter held, the row is `undelivered`, `attempt` `["wait_bound",
refusal]`: never typed or read, never sent (`UnknownWhy`, `Break_Delivery_WaitForever`). Its
sender gets a notice of its own, under the row's key, by the normal path: ``undelivered:
message <id> to <agent>, after <n> s`` (`UndeliveredTold`). Rows go in order per sender and
addressee, and `Mailbox` keeps one queue per addressee with one row in flight, so the rows
behind it wait as long and no longer. A row the `Inlet` refused on its session's screen
(`{:screen, reading}`) while its session file read idle is stuck the same way (F-540,
`Delivery.tla`'s `ScreenRefused`, `BlindSettles`, `Break_Delivery_ScreenAgain`): it is not
typed again, the wake line goes once, and the wait bound settles it. A pane whose redraw went
wrong read unrecognized for 9 hours, and a row marked and refused at every pass, a few seconds
apart, read `sending` to every stop, and its process ran, so the deliver bound never took it
(`AliveNeverExpires`). Before that refusal, the `Inlet` sends its one redraw key (F-548): a pane it mends takes the row, and one still unrecognized answers unknown (`Delivery.tla`'s `ScreenUnknown`) and opens the agent's `unreadable` prompt (F-503c, "Prompts"). A turn refusal is not stuck: the turn changed between the pass's read
and the `Inlet`'s, and the next pass reads it as it is now. A box wrapped over two lines would
carry the pointer itself; it needs a captured fixture first (F-240's new-1). `Intake` cues a
session's waiter coming and going on a topic of its own (`intake:<host>:<account>:waiters`, with
the session ids), and `Mailbox` tries a due row on that cue, not on a timer (F-123's new-3).
The cue also settles a row `sending` by the last waiter: a turn's end starts the next waiter,
so the transcript then holds the take. `Mailbox`'s timers are the take bound's, per row, and
the deliver bound's, one for the next queued row to reach it.

**No row stays open for ever** (F-440, `Delivery.tla`'s `Expire`, `OpenSettles`,
`ToldOnlyIfNotIn`, `BoundSpec`). A row still `queued` past `Mailbox`'s `deliver_bound:` from its
store (one hour, not measured) is `undelivered`, `attempt` `["deliver_bound", last]`, where
`last` holds its status, transport and refusal then, a JSON refusal as its value. This holds
only once no process of its addressee runs: its agent row is gone, not `running`, or names no
process. Then a seat not held, a limit or no transport (`no_delivery`) no longer matters. While
the addressee's process runs, its rows never expire (F-458, `AliveNeverExpires`): a turn that
works for hours gets them by a tool call's context or at its end (`WorkingGets`, under
`WorkSpec`, for a turn started by a row: a typed row a person's turn keeps in the input
blocks a `now` row until that turn ends, F-458's new-16), and a `sessions` cue reads them again
when the process ends. A bound that expires
a row to a working target breaks it (`Break_Delivery_ExpireWorking`). A quiet row is the exception:
it waits for a carrier, which may never come (F-488). A row
`sending` shows a sign of going in and is never given up on: a launch row while its start's
process lives, a stream row written to its process, a waiter's or typed row while the take
bound runs or its `enqueue` line is there. Its transport makes it due again once the sign is
gone, and the bound takes it in that same pass. So no sender is told of a row that went in. Each
sender gets one notice per pass from `framework`, naming all its rows: ``undelivered after <n>
s: message <id> to <agent>, …``. The notice has a key of its own and no `reply_to`, so a reply
that comes later still lands under the row's uuid. A reply, a notice or an answer tells no one.
A row past its bound that a hand-on holds is read again five minutes later, as `Limits`'
`look_after:`. `BoundSpec` gives no step of a session fairness, and still no row stays open with
no sign of going in; with no bound (`Break_Delivery_NoDeliverBound`) one does. A bound that gives
up on any open row, as F-440's first build did, tells the sender of a row that went in
(`Break_Delivery_ExpireWentIn`). The first pass after a start, the app's or a restart's, settles
the briefs whose reports were stored, then expires every queued row already past its bound: each
sender gets one notice for all of them. A brief's launch row is also delivered once `Delegates`
stored the report under its uuid: its turn ended, whatever the window shows (`Delivery.tla`'s
`took`). A live store showed a launch row's held offset past its transcript's end; why is not
known (F-440's build note). Read only through such a window, the brief would be due again and
sent twice (`Break_Delivery_WindowOnly`). A message's or a resume's launch row is still read
only through its window.

**A message to an agent on another host** (F-929, `HostMail.tla`, `Transport.Host`). `Mailbox`
alone writes the row, and the host's link alone writes the order and its word. The app says where an
agent runs (`hosts:`); every agent is here until a start can go to a host.

- The mark comes first: `sending`, `via` `host`, with the agent's host, fence and run there, and a
  number, the hand. Rows due behind it go in the same text, `at` its id. The order carries the hand,
  and the link takes a hand once. So the mail asks again until it reads the hand in the table, after
  a restart too.
- `done` and `late` deliver the row. `refused` makes it due again, first and in the old order, for
  another run only. While that run lives nothing goes past it, and the deliver bound counts from when
  it was stored, whatever the reason was. If the agent ends, the sender hears that it was not
  delivered. An order never written before a give-up makes its row due again.
- `unknown`, and a give-up of an order that was written, are told to the sender, and the row is never
  sent again. What becomes known later still settles the row, and the sender hears that too.
- No bound ends a row that waits for a host nobody hears. After `held_bound:` its sender is told once
  that it is on its way, and that sending it again can make it arrive twice.
- A `now` message goes as an order `now` (F-937, `HostLanes.tla`). A tool call of the agent takes it, or
  the turn's end if none comes. One mark of each mode is under way, so it does not wait for a
  `next_turn` one. Only other `now` rows go in its text, as much as a hook's answer has room for. An
  older node refuses the order by its kind. The row then becomes `next_turn` in the same write, and
  the same run gets it.
- The answer is the turn that names the message (F-931, `HostReply.tla`). `Mailbox` reads the turns of
  every host past a cursor, in the order they came. It stores the replies of one turn and the cursor in
  one commit. A turn that answers no message here moves the cursor and is told to nobody by it:
  `Delegates` reads the turns of an agent's own for itself.
- Each write of an order or a word gives its row in `host_messages` a number that only grows (F-972). A
  pass looks at the rows that are due or `sending`, and at those with a word past its cursor. So a
  message that never reached its host costs nothing until its host says more. This cursor is in memory:
  a start takes the highest number and then looks at every row once. A build from before the numbers may
  have written words in between, which a stored cursor would miss. Only a busy store stops the cursor.
- When the message's run is over with no answer, its sender is told once. If the process ended in the
  middle of the turn, that is certain and takes the reply's place. If the run is gone, was given up,
  or its host lost its store, or a fact was passed over, a reply may still come, and it lands.
- A reply of a run that was given up says so in its first line. No reply from a host names a head, so
  it puts aside no report of a newer run.
- A build from before this leaves such a row `sending`: its `sent_at` is a time that never comes.

**A `now` order on a node** (F-937, `HostNow.tla`). It is a message that goes in with the answer to the
agent's next tool call, or as a line at the turn's end when no call comes. The mail sends one for each
`now` message to an agent on another host.

- `Intake` asks `Sessions.Node` in the hook's own process. `Sessions.Node` marks the order `hooked` in
  its store, `Stream` reads the log to its end and puts the message into the turn that runs, and only
  then does the text go to the hook. If a step fails, is late or finds the store busy, no text goes, and
  the call goes on as if there were none.
- The word of the hook's end settles the order: `done` with `way` `tool_call`, open again when the text
  surely did not leave, or `unknown`. A mark with no word is `unknown` 12 s after it. By then no text can
  leave any more. An order that went in as a line is `done` with `way` `line`.
- Claude Code names no hook's message in its `result`, so the next result of the session is its. No turn
  is told while a hook has an order. A message that did not go in, or may not have, is in no turn.
- An `:atomics` number says how many such orders wait on the node. `Intake` holds a `PostToolUse` only
  while it is above 0. It is set from the store at the start and after each look, never counted. Too
  low, an order waits for the turn's end. Too high, a call is held for nothing.
- A subagent's call takes none: its hook's context goes to the subagent. `Intake` knows one by the
  `agent_id` in the hook's body.

**A held mailbox is never silent** (F-503b, `Stall.tla`'s `ShowHeld`, `HeldShown`,
`NoSilentExpiry`). `Mailbox.held/2` names, for each agent whose rows wait with none `sending`,
what holds them and since when: no agent row yet, a move under way, a usage limit and whose (the
session's own, or an account's mark), a seat not held, the last try's refusal, or a turn that has
not ended. `agents` and `look` show it as `held: {why, since}`, and past two minutes the short
line's state reads `idle · message waiting <age>: <why>`. A message (kind `msg`) held past
`held_bound:` (two minutes) tells its sender once, keyed `held:<uuid>`: ``held: message <id> to
<agent> has waited <n> s: <why>``, long before the deliver bound gives up on it.

**A quiet row waits for one that wakes** (F-488, `Delivery.tla`'s `Rides`, `RideSettles`,
`QuietOnce`, `QuietNeverWakes`, `QuietByNextTurn`, `QuietKept`, `QuietArrives`). A message or
notice sent with `wake: false` (`Mailbox.message/5`, `Mailbox.notify/4`, the `message` tool) is
stored like any row, `wake` 0, and is never handed on by itself, so it starts no turn. The pick
skips it: an addressee whose rows due are all quiet has nothing to mark. The next waking row to
the same addressee carries it: its text goes ahead of that row's text, each quiet row with its
own `[delivery <uuid>]` mark, in the pick's order (due again first, then oldest). This holds for
`stream`, `waiter`, `typed` and `launch`. Each ride is marked `sending`, `via` `ride`, `at` the
carrier's id, and settles from the table by its carrier alone: delivered with it, `unknown` with
it, and else (due again, ended, given up on) due again for the next carrier, first only if it
or its carrier was (F-638, `Break_Delivery_RideJumps`: a ride behind a carrier whose mark was
refused went ahead of it). It is never dropped. A `call` carries no ride, so a call takes no row
while a quiet row is due ahead of it.
A tool call's context (`now`, F-458) carries no ride, but it takes a quiet `now` row as any `now`
row (F-591, `Delivery.tla`'s `QuietByToolCall`; `Break_Delivery_QuietSkipped`): a tool call
starts no turn, so the row stays quiet, and a turn of the addressee's own or a person's takes it
at its next tool call. Before F-591 the take skipped it, and a delegate whose parent sent only
quiet rows never got them, though it took turns of its own. A quiet `next_turn` row still waits
for a waking row. A quiet row asks for no answer (`answered/4` refuses it, `:not_a_message`), holds no stop, end
or seat (`open_to/3` leaves it out while `queued`), and is not given up on by the deliver bound.
A quiet message that a delegate's end strands is ended and its sender told, as any message
(F-556). A turn begun by a person's prompt or a bare resume goes in by none of these transports,
so it carries no quiet row: the row waits for the next waking one. `Mailbox.pending/3` lists the
rows not yet in, each with `wake`; `look` shows them as `pending`, and `conversation/3`'s
`queued` marks each with `wake`, for a panel. Without `Quiets` every configuration checks as
before (`Break_Delivery_QuietWakes`: a quiet row handed on by itself wakes its addressee;
`Break_Delivery_QuietDropped`: a ride settled at its carrier's mark is lost when the carrier is
not).

**Every row due rides one mark** (F-638, `Delivery.tla`'s `AllInOneTurn`;
`Break_Delivery_OnePerTurn`). A waking row's mark carries every other row due to its addressee,
waking or quiet, the same way a quiet row rides: so N rows due cost the agent one turn, not N.
Before F-638 four notices to an idle main went in one per turn, each turn minutes after the
last. The carrier is still the first waking row in the pick's order; the rows ahead of it go
ahead of its text and the rows behind it after it, each with its own mark, and the carrier's
mark comes last, where its transport puts it. A pointer to a file (`typed`, `launch`) names
each ride's mark as well, so the transcript shows every row that went in. A waking message
that rode is answered by the turn it went in with: an interactive turn answers every mark in
it, and a headless turn's result, which names only its carrier, answers each ride whose `at`
is that carrier (`Mailbox.Table.unanswered_rides/3`). While a brief or a word to go on is due
to the addressee, or carries, only the quiet rows ahead of it ride, as before: that turn's
answer is the report, and it answers no other row.

A delegate that finished and freed its seat gets its seat back as soon as a row comes, not at
its row's step in `Delegates`' walk (F-638, `Team.tla`'s `seat` caller;
`Break_Team_SeatQueues`). `Delegates` asks for each free seat with a row open to it at every
`mailbox` cue, and between two rows of a walk as it serves a start. Before F-638 four messages
to finished delegates waited about 107 s for their seats, asked one per walk step.

**A seat pass reads only what is new** (F-654, `Team.tla`'s SeatRead, SeatStep and NoLostAsk;
`Break_Team_SeatMarkAtEnd`, `Break_Team_SeatNoFullPass`). Only a row stored after a seat's last
ask makes an ask due: a seat frees only when no row to it is open, and a refused ask was for the
newest row then. So `Delegates` keeps in memory a mark, the newest Mailbox row id its pass has
read. A pass asks `Mailbox.stored_after/3` for the addressees of the rows above the mark, moves
the mark to the newest id that read saw, and reads only those names' latest rows, with any name
whose `open_to` read did not answer last time. A row stored during the pass is above the new
mark, and its cue makes the next pass. A pass whose Mailbox read does not answer changes
nothing. A cue is still only a hint: a missed one loses nothing, since the next pass reads
everything above the mark. A new process has no mark, so its first pass reads every name's
latest row, as every pass did before; its start casts that pass. Before F-654 each cue read
every name ever on the host (877 in the field) and the agent row of each finished one with its
seat free (535).

**A report replaces its chain's progress** (F-644, `Progress.tla`). Since F-673 no progress is
told ("A delegate's status is pulled, not pushed"); the drop below now ends only a notice an
earlier build left queued. Before, a delegate's progress (the
reply of a turn of its report's chain that ended with work open) went to its parent as a quiet
notice (`wake: false`, `quiet: true`). So it never starts a turn of the parent's: it goes in
ahead of the next row that wakes the parent. The report, and the notice that stands in its
place (the open bound's, a gone process's, a second kill's), still wake. `Mailbox.report/6`
takes `drops:`, the keys of the chain's progress, read from the transcript. In the same step
that stores the report, each row from `framework` to the parent under one of those keys that is
still `queued`, quiet and in no hand is written `undelivered`, with attempt
`["replaced", <brief uuid>]`, as F-483 ends a settled ask's push. The drop is in the report's
own step, so no mark comes between and carries the progress in with the report
(`Break_Progress_DropApart`). A notice already riding a carrier is not dropped: its text is in
that carrier's (`Break_Progress_DropRiding`). Such a ride whose carrier does not go in is due
again, and may then go in with the report, ahead of it. A report that is handed again later
(its row still `held`) names no keys. Only the chain's own keys are named: another delegate's
progress, and any other quiet row, still rides the report (`Break_Progress_DropAll`).
Before F-644 each progress notice woke the parent, a whole turn that read it and did nothing
(`Break_Progress_ProgressWakes`).


**Ending a session** is SIGTERM to its pid, by the row's pid and start time, once its session
file says `idle` and no `Mailbox` row to the session is `sending`; once its row is `stopping`,
`Mailbox` neither marks nor hands on a row to it (F-122's new-1; `Delivery.tla`'s `IdleRead`,
`Open`). The mark and the hand-on are two steps, and an answer takes a moment to become a turn,
so refusing a new mark alone lets a row marked before the stop start a turn the SIGTERM cuts.
`Sessions` reads the rows through the `open_to:` function the app hands it, in the same step as
the idle read, and waits for a `sending` one to settle until the stop's deadline, then refuses
with `{:sending, ids}`; a row still `queued` is not waited for (F-125's new-2). It
replaces a typed `/exit`. Claude Code's shutdown keeps the transcript and
fires SessionEnd with reason `other`, which `Sessions` and `Recoveries` read as that end. The
session file's `status` (`busy`, `idle`, `waiting` with `waitingFor`, and `shell` while a
background command runs after the turn ended) is not documented; its shape is checked against
each pinned Claude Code version, as the screen fixtures are, and with it which per-session files a
`--resume` reads (2.1.322: the transcript, its directory and `session-env/<session id>`).

## Agents working together

Agents talk along the tree's edges: an agent talks to its parent and its children, and main
sessions talk to each other. Any agent can see the whole tree. Each does this only through the
framework's tools, which are strict in how they act and narrow in whom they reach.

**Strict in how:**
- A tool names its target by what the framework holds: an agent's name or a service's name.
  Never a tmux target, a pid, a socket path or a raw command for tmux.
- Each call acts through the part that owns the action: a key goes through the `Inlet`'s checked
  write, a held process through `Holder`, a dialog through the hook `Intake` holds.
- Each call answers `{:ok, …}`, `{:refused, reason}` or `{:unknown, reason}`, with a finite
  timeout. A tool never retries, and never waits longer than the timeout it was given.
- The framework knows who calls. Each agent's MCP server starts with that agent's identity, and
  the agent cannot choose it.
- Every call is written to a table before it acts and again with its outcome. A view shows the
  log, and an agent's parent sees every action on it.

**Who may act** (`Grants`):
- Reading the tree (`agents()`: every agent of every project, its parent and its state) is open
  to every agent. Reading one agent closely (`look`, `transcript`) is open to the agent itself,
  its parent, its children and, for a main session, the other main sessions.
- A start gives a delegate at most its parent's launch: through the agent tools it may add
  deny rules and disallowed tools, and a start that asks for an allow rule, an allowed tool, a
  folder or an environment variable its parent's launch lacks is refused with
  `{:wider_than_parent, what}` (`Grants`). The app's own code starts an agent with any launch.
- Messages go along the edges only: a main session to its delegates and to other main
  sessions; a delegate to its main session. A delegate has no other agent to message: its
  children are subagents, which Claude Code runs inside it. Two delegates talk through their
  main session.
- A fix (interrupt, answer, resume, stop) is a parent's act on its own child. It takes a claim on
  the child first. The claim is for the child's current state, the way `Recoveries` acts once
  per state, and is a row in `Acts` (the same table `Recoveries` writes its acts in), written
  before the fix acts. A second fix of the
  same state is refused with `{:claimed, by}`. The fix acts only while the claimed state is
  still the child's current one, read again when it acts. A call ends with its fix verified or
  not; the row keeps that state until the child's state moves, and a fix that did not help goes
  to a person. Each claim row carries the id of the framework start that wrote it, a value the
  embedding app makes once per start; a row of an earlier start still claimed is one a restart
  cut off. A claim a restart of the framework cut off is closed as interrupted, never
  retried: its act may have run, or may still run, and would then happen twice. Of the
  fixes, an end is the one exception, below. A state once claimed stays claimed, whatever the claim's end: a second claim
  of it is refused (`{:already_claimed, by}`), so a fix acts once per state; a unique index on the
  target's state keeps it so, with no scan. One end frees it (F-231, `Claim.tla`'s Free): a fix
  refused when it acts acted on nothing, so the MCP settles its claim with `free: true` and the
  state takes the next fix. A refusal that waits on a person keeps its state. An end always has
  a way out (F-631, `StopClaim.tla`'s Over and WayOut): a parent's end takes over a settled end
  of its state whose stop was not confirmed (`not_verified` or `unknown`), and the operator's
  forced end takes over any settled claim of its state (`Acts.claim/6`'s `over:`). Both also
  take over an end a restart cut off (F-952, `StopClaim.tla`'s Cut): one process ended twice is
  ended once, while a cut end that kept its state would leave an idle delegate with no end. This
  holds since each end names the process it was claimed for (`Sessions.stop/3`'s `run:`): a cut
  or late one that comes once the agent runs as a new process is refused `{:other_run,
  started_at}`. `Delegates`' own end of a quiet delegate claims as a parent's end does. The old
  row stays as a record. An open claim still refuses all of them `{:claimed, by}`, and a stop of a
  delegate already stopped acts on nothing. A caller whose
  claim was answered unknown reads the
  act's row before it decides anything (F-75). What a fix's arguments name is checked against
  the state read before the claim, never after it, since a claim refused later keeps its state
  unless its fix was refused when it acted: an answer's label, and the request id it names,
  which the state must hold (`Team.tla`'s
  `AnswerClaimed`, F-148); an id it does not hold is refused `{:not_held, id}` and takes no claim,
  so the next answer, with the right id, is taken. So is what each fix needs of the state it
  claims, by the part that acts (`Delegates.fix_check/2`, `Mains.fix_check/2`; `Team.tla`'s
  `Needed`, F-149): a resume of a delegate whose process is not gone (`:live`), already resumed,
  not running or whose agent row is not free, or of a main session not `stopped` (`{:not_stopped,
  status}`); a stop whose report is not handed to `Mailbox` (`{:report, status}`); an interrupt of
  a process that is gone. A fix refused that way takes no claim, so the next fix of that state is
  taken. A fix refused by what it meets only when it acts (a stop whose report is handed but not
  delivered, or with a row to it still open; an interactive delegate's interrupt with no turn on
  its screen) still settles its claim and keeps the state. A state read that answers unknown
  (the part that acts did not answer within its bound) takes no claim, since there is no state
  to claim; the call is recorded as an act of its own, the tool's name with outcome `unknown`
  and the read's reason, and the caller gets that unknown whole, so a fix that could not read
  its state is in the ledger (F-269's new-2).
- A heal puts an agent back to work and ends nothing: a `move` or a `resume` (F-685). Any agent
  heals itself, and a main session heals any agent: itself, another main session and that one's
  delegates. So a main session on an account at its limit moves itself, or a peer moves it, with
  no person. A self move is safe because the `Mover` owns the act, not the caller's turn: the
  call answers at once, the turn ends, the move's SIGTERM ends the caller, and the act stays
  open until the move ends (`Move.tla`'s SelfMoves and ActOpenUntilMoveEnds).
- Every other fix stays a parent's or the operator's: `interrupt`, `answer`, `end` and
  `release`. An agent does not interrupt, answer for or end itself: a stuck agent cannot be
  relied on to see that it is stuck. A main session does not do these to another's agents:
  they cut or decide another system's work.
- Jobs and services: a main session and its delegates may run jobs and start services on any
  host, in a copy of their own worktree (a main session's is its checkout). A service is fixed
  by its owner, or by the owner's parent.

**The tools** as built. B5 serves them as the seven verbs of "The agent's surface", each
mechanism below unchanged; the operator's tools move to the app's surface:

| Tool | Who | What it does |
|---|---|---|
| `agents(all, detail, name, parent, project, state, limit, after)` | any agent | the tree as one short line per agent, in name order (F-489, `MCP.AgentView.page/3`): its name, kind and state, `parent=`, `project=` and `account=` (F-587), then only what is set and short: `waits_on=` (how many requests), `held_waits=` (how many waits the framework holds for it, F-888), `dialog=` (the dialog's id), `retrying=` (its last API request failed with this error and was tried again, `overloaded(4/10,3m)`, F-893), `start_errors=` (how many servers and plugins failed to load, F-893), `tool=` (the call it runs with its age, `Bash(3s)`) and `last=`. Filters keep one `name` (a prefix when it ends in `*`), one `parent`'s children, one `project` or one `state`; `limit` is at most 100 lines and 25 when not set (F-587), a page ends at 20,000 bytes of JSON, a name, parent or project is cut at 64 characters, a tool at 40 and a dialog at 60, ending in `…`, and `next`, when more are left, is the name to pass as `after`, with `left`, how many are, so a page starts after a name and pages hold no doubles or gaps while the tree changes; two hosts may share a name, so a page never splits one name's agents. An argument of the wrong type, a `limit` outside 1..100, `detail` without an exact name, or `full` with a filter, page or `detail` is refused `{:bad, key}`. An agent that ended shows only with `all: true`; a page without it reads them anyway and counts those its filters keep in `ended` (F-587). `detail` on a delegate that ended needs `all: true`. `detail: true` with an exact `name` answers that agent as an agent reads it (F-436, `MCP.AgentView.tree/2`), `{:unknown, {:not_in_tree, name}}` when the tree has none: its `name`, `kind`, `project`, `parent`, `account` and `state`, then only what is set: `waits_on`, `dialog`, `tool` (the call it runs, as its name and age, `"Bash 3s"`), `last` (the age of its last act), `bg` (its background commands' count and the age of the oldest, or why no source can know, unless its state says it), `bg_open` and `subagents_open` (each background command and subagent its transcript shows open: id, summary or description, `since`, and `until` when its call names an end, F-443), `held_waits` (each wait the framework holds for it: id, `on`, `note`, `since` and `until`, F-888), `partial`, its `subagents`, and `pending`, the `Mailbox` rows to it still `queued` or `sending`, each its `id`, `from`, `kind`, `status`, `wake`, `via` and `sent_at`, never its text (F-798); and `stale`, only the sources unread or read more than a minute ago (by the `Tracker`'s age, which counts a quiet reader's idle reads, F-712). An answer is read again on every later turn, so the panel's map is not on the tool: `full: true` answers the tree as the `Tracker` reads it, unpaged, only to the operator (`MCP.operate/3`), and an agent asking for it is refused `operator_only`. The transcript's path is in `look`. The full tree: each agent's name, kind, project, parent, account, state (working, waiting, idle, stuck, gone; `starting` while a start or resume is under way, `unread` while nothing has read its session yet; a main session's and an interactive delegate's from its session file alone, the one its pid and start time name, F-153's new-6), what it waits on, its transcript's path (nil until the transcripts' source has read one, never built from the cwd), its subagents (each with Claude Code's `agent_id` from its start, from its file's meta, and the call it runs now, F-237), its background commands (`background`, a count with its `since` and `source`, or `{:unknown, reason}`, F-259), the tool call it runs now (`tool`) and when it last did anything (`last_event_at`), both from its transcript, never a hook (F-235; `Tracker.tool_calls/3` answers its recent calls, a subagent's under its `agent_id`, each with two times: `ms`, the transcript's result less its call, which for calls sent in one batch is the batch's wait, and `duration_ms`, the call's own time from the `PostToolUse` or `PostToolUseFailure` hook's row (F-253), nil for a call with no row or one swept after 7 days, never filled from `ms`), read from the `Tracker`'s view, never a copy (F-99). A delegate that ended keeps its place but shows only with `all: true` (F-129's new-5). An agent in state `dialog`, waiting on a startup dialog, also has `dialog`: that dialog's prompt as `Prompts` holds it (`id`, the dialog's `kind`, `status`, `text`, `options`), nil while the inbox lists none, or the inbox's refusal or unknown, read once per call and only when some agent waits on one (F-310). The main reads what a person must answer and tells the person; it does not answer it |
| `message(to, text, key, ref, quiet, mode, wake)` | along an edge | stores a message and delivers it to the target when its turn has ended; answers `queued{id}`, then the sender learns `delivered`. With a `key`, a send again from the same sender to the same target stores no second row and answers the first `queued{id}`; the key is per sender and recipient, so one key to another target, or from another sender, is another message (F-305); an `unknown` answer names the key. A key over 128 bytes, or empty, is refused `bad_key`. `ref` (a unit or record key, at most 64 bytes, a letter or digit then letters, digits, `_`, `.` or `-`) and `quiet` (a boolean, false when left out) are stored on the row and carried in its widget; a bad one is refused `bad, ref` or `bad, quiet` (F-449). `mode` is `now` (the default), which goes into the target's running turn at its next tool call, else at the next turn, or `next_turn`, which waits for the turn's end (F-458, "Delivery"); any other value is refused `bad, mode`. `wake` (a boolean, true when left out): with `false` the message never starts the target's turn and goes in with its next waking row, ahead of it, or, with mode `now`, at a running turn's next tool call ("A quiet row waits for one that wakes", F-591); a bad one is refused `bad, wake` (F-488) |
| `look(agent, events, raw)` | parent, child, main sessions | the agent's state, its open requests, its transcript's `path` and its newest conversation entries, as `Transcripts.conversation/3` folds them for the app (F-260): who spoke, the text, each tool call by name with its input, result, error and time, newest last, at most 10 in at most 4 KB of JSON (about 1k tokens), each text cut at 500 characters with how many more it had (F-435); a cut entry keeps its `offset`, where its line starts, so `transcript(raw: true, from: offset)` reads it whole (F-436). No time, uuid or usage: `events: true` adds the last 16 KB of a delegate's event log, `raw: true` the last 16 KB of its transcript, each its own text item, so every fact the bytes hold is one flag away. For a headless delegate the log and the bytes hold the same messages, each in its line envelope: about 9k tokens a call against the entries' 0.6k (F-428). A delegate on a startup dialog with no session yet answers its state, its waits and its `dialog`, as `agents` gives it, and nothing new is read from its pane; any other state with no session is refused `no_session` (F-310). A main session is refused `no_screen`: it is read with `screen`. `retrying` shows when a headless delegate's last API request failed and was tried again: the last thing seen, not proof that it still retries (F-893). `start_errors` shows the MCP servers and plugins a headless delegate runs without, each its `kind`, `name` and `reason` (F-893). The answer has `pending` when rows to the agent are not yet in, each with `wake` (`Mailbox.pending/3`, F-488) |
| `screen(agent)` | parent, child, main sessions; a delegate only its own subtree | one capture of the agent's pane, a main session's as any other's, and nothing typed, sent or resized (F-447): its text with escapes dropped, the last 60 lines in at most 8 KB, the Claude Code version, `Screen.read/2`'s reading of it (its state, or `unknown{unrecognized, release}`) and when it was captured. An agent with no pane, a headless delegate's, is refused `no_pane`, a refusal of `Tmux` comes by its own name, and a capture not done within the step is `unknown`. It answers what a person at the pane would see when a typed delivery is refused `{:screen, :unrecognized}` |
| `transcript(agent, from, before, limit, raw)` | parent, child, main sessions | a page of the agent's conversation entries, as `look`'s, 20 unless `limit` (at most 100), texts cut at 2,000 characters: the newest page, then `before: older` for the page before it and `from: next` for what came since, `Transcripts.conversation/3`'s cursors (F-435); `raw: true` the bytes from byte offset `from`. A prompt carries its `widget` when it is a delivered message or a compact summary, and `typed` and `injected` when Claude Code wrote a block into it ("Widgets", F-449) |
| `interrupt(agent)` | parent | a delegate's stream interrupt, under a claim |
| `answer(agent, request, label)` | parent | answers a child's open request through its held hook, by label, under a claim |
| `resume(agent, model)` | parent; the agent itself and any main session (F-685) | starts a dead or wedged agent again with `--resume`, once per state, under a claim; `model` is a main session's only, its way on when its own model is refused (F-915) |
| `end(agent)` | parent; the operator for a main session | ends an agent for good, by its kind: a delegate after its report is delivered, or at once when it is idle and the end takes its report (F-641), under a claim; a parent's end answers once the claim is taken and its outcome comes as a message (F-709); a main session once its delegates have ended, the operator's alone (F-519) |
| `release(agent)` | parent; the operator for any agent | lets the sweep remove an ended agent's worktree, kept until then; an act of its own (F-640) |
| `stop_background(agent, task, ask)` | parent; the operator for any agent; the agent itself, for a command that an earlier process of its session left | ends every process of an agent's background command, or with `ask` asks the agent to (F-888, `Backgrounds.stop/5`, `BackgroundStop.tla`); an act of its own |
| `hold_wait(on, timeout, note)` | main session | holds a wait on a `run`, a `job`, a `pid`, a `line` of a file, a `service` or a kind the app declares, and answers at once: `held`, or `ended` when it has ended already; one message wakes the caller at its end or at `timeout` (F-888, `Waits.ask/4`, `HeldWait.tla`) |
| `waits()` | any agent; the operator sees every agent's | the caller's open waits, each with what its last read said |
| `keep_background(task, timeout, why)` | the session's agent, for its own; the operator for any agent | no notice says that the command still runs, for `timeout` ms, 24 h at most (F-888, `Backgrounds.keep/5`); an act of its own |
| `cancel_wait(id)` | the wait's agent, quietly; the operator, which wakes that agent | cancels a wait; what it waited on goes on. The operator's is an act of its own |
| `kill_own(pid \| run_id, signal)` | any agent, on its own processes alone | stops one process of the caller's own (F-697, `Own`, `KillOwn.tla`). A pid is the caller's only while it is in the caller's own scope unit's cgroup (the unit's `ControlGroup`, its `cgroup.procs`), read with its start time from `/proc`; a run is the caller's when the owner proven at its first ask is the caller (F-879, `RunOwner.tla`), and a job started by key when the caller is its starter. The cancel is written on the run's row first, so it holds through a restart and no rerun follows; then `Jobs.cancel/2` ends its jobs. A run nobody was proven to own is refused `no_owner`. Anything else is refused `not_own`: another agent's process, one outside the scope, a reused pid. The caller's own Claude, its wrappers and dtach above it, and a framework shell (`$0` `caf-…`: a hook, the stream's wrapper) or anything under one are refused `self`. A pattern is never a target. `signal` is `term`, the default, or `kill`, never raised on its own; the start time and the scope are read again in the shell that sends it. The answer says whether the process is gone, read from `/proc` within a bound (2 s). An act in `Acts` written after the proof names the pid, its command line and directory, the signal and the caller, and the answer settles it. A host without a scope per agent (macOS, `scope: :none`) refuses it `unsupported`: a process group proves nothing, since any process can start one. A service is stopped with `service_stop` |
| `move(agent, to)` | parent; the agent itself and any main session (F-685) | moves an agent to account `to`, or the one with the most allowance left, as an act in `Acts` ("Moving it"); the answer's `blockers` name what holds the drain now (F-888); a self move answers at once and the caller's next turn runs on the new account |
| `tidy_worktrees(scope, dry, cap)` | the operator | one tidy pass over the worktrees: removes a tree that is clean, unused, and landed or pushed, with no release; dry by default (F-689) |
| `unit_git(op, force_with_lease, agent)` | any agent, on its own branch and tree; `remove_worktree` also a parent on its ended delegate's | `push` (with a lease on the sha caf last recorded), `sync` (fetch and rebase onto trunk, refused dirty), `remove_worktree` (the tidy checks); each an act (F-696) |
| `start_delegate(…)` | main session | starts a delegate and answers at once, once its row claims the name; the start's outcome comes as a message (F-708, "A call that answers at once") and the report later as a message ("The delegate protocol"); `wait: true` holds the call for the outcome |
| `run_delegate(…, timeout)` | main session | starts a delegate and holds the call for its report, up to `timeout`, for short work; at the timeout it answers `{:unknown, :timeout}` with the delegate's name, and the report then arrives as a message, as `start_delegate`'s does; when the report's text reached the caller already in another message of the delegate's, it is refused `carried`, and the answer says not to start the work again (F-950) |
| `start_main(project, name, brief)` | main session | starts a main session of a project under a name not in use |
| `run(host, argv, timeout, opts)` | main session, delegate | runs a job in a copy of the caller's worktree on `host`, and answers its exit code and the end of its log, or `{:unknown, :timeout}` once it ended it; after the job ends, the paths `fetch:` names, and only those, are copied by rsync from the copy into the caller's worktree |
| `service_start(name, argv, opts)` | main session, delegate | holds `argv` by dtach on a host (`host:`, the workstation by default) in a copy of the caller's worktree, with its output in a log, and a port forwarded to the workstation if `forward:` names one (to the same port unless `local:` names another); `timeout` bounds the whole start, sync and forward included |
| `services()` | any agent | each service: name, host, owner, state, restarts, forwarded port |
| `leases(host, class, limit)` | any agent; a delegate sees only what it asked | why the lease queue stands, read only (F-729, `Scheduler.view/2`): each host's state (ready, held, quiet, away, lost), its hold, quiet window, pressure and vetoes, and its units declared and taken; each unreleased lease's fence, request, run, class, owner, pid, host, units and age; and each waiting request's class, owner, place key, age, the hosts it may go to, and why, `Queue.why_not/6` with the grant's own gates (full, turn, pressure, memory, or each pool member's `Pool.Place.why_not/2`). A main session and the operator read every row; a delegate only the rows its own name asked under, as a run's wrapper asks. At most `limit` (25, up to 100) leases and requests, with `left` counting the rest; `{:unknown, {:timeout, ms}}` past the endpoint's step, 5 s by default |
| `service_logs(name, from, last, match)` | any agent | the service's output, at most 16 KB: from an offset, else the log's end from its first whole line, with the offset it starts at; `match` keeps the lines holding its text, as typed, and `last` the newest n of them (F-436). The text is its own content item, unescaped |
| `service_send(name, input)` | owner, owner's parent | text or keys to the service's terminal, by `dtach -p` on its host while its pid is still the row's ("Hosts"); answers `sent`, `refused` or `unknown`, and is never resent |
| `service_wait(name, until, timeout)` | any agent | until a line of the log matches a pattern, a port listens on the host, or the service exits, which ends every wait; answers which, or `{:unknown, :timeout}` (`:dropped` when its last read failed, `{:pattern, reason}` at once when the pattern reaches PCRE's match limit). A line is looked for from the log offset of the service's current start, which its row keeps, so a line an earlier start wrote never answers (F-89) |
| `service_restart(name)` / `service_stop(name)` | owner, owner's parent | restarts or ends a service, under a claim |
| `service_hand(name, to)` | owner | hands a service to its parent or one of its children |
| `ask(questions)` | any agent | asks a person one to four questions, each with a header, its text and two to four options (a label and a description each, and whether several may be chosen), so an app can show it as a dialog; answers the ask's id at once and never waits. The person's answer comes later as a message from the operator, one line per question (F-138) |
| `reload_tools()` | any agent | reloads the caller's own tools; its old name `reload` stays an alias that no list shows ("Renamed tools") |
| `deps_bump(package, version)` | main session, delegate | changes one Hex package's `mix.lock` entry in the caller's own worktree (F-698, `DepsBump`), so no agent runs `mix deps.update`, `mix deps.unlock` or a hand edit of the lock. It runs `mix deps.update <package>` with the caller's project's environment (its `HOME` and `PATH`, so Hex's cache is the agent's), bounded by a timeout (`{:unknown, :timeout}`). Only the package's entry and those of its own dependencies, the ones its old or new entry names, may change: anything wider is refused `{:wider, names}` and the lock's old bytes written back. `version`, when given, must be within every requirement on the package, read from the `mix.exs` files and the other lock entries (`{:outside_requirement, req}` before anything runs), and must be what Hex resolved (`{:resolved, v}`): the tool never edits a requirement. Then `mix hex.audit`, and `mix deps.audit` when the lock holds `mix_audit`. Answers `{:ok, %{package, from, to, audit}}`; refused `:no_mix_project`, `{:not_locked, p}` (a new dependency is not this tool's), `{:not_hex, p}`, `{:bad, :package}` (so no `--all`), `{:unchanged, v}`. Each bump claims the lock's state in `Acts` (act `deps_bump`) and is settled with both versions, the lock's changed lines and the audit's output |
| `test_db_reset(name \| all_own)` | any agent of a project with `test_dbs` (F-699, F-705) | drops and makes again, empty from `template0` with its old encoding and locale, the caller's own test database `name`, or each of them; answers `%{prefix, reset: names}`. Any other name is refused `{:not_own, name}` before any SQL runs, an own name the server lacks `{:no_database, name}`, and a database another session is on `{:in_use, n}`: every session uses the server's one role, so none is proved the caller's, and none is ended. Each call is an act in `Acts`, actor the caller, settled with the names reset. It reaches only the server the caller's project declares (`TestDbs.new/1`: host, socket, port, psql), each run within its timeout, and names no role, grant or extension. An agent of a project with none is refused `:no_test_dbs`, and the tool is listed to no agent when no project declares one |
| `reload_plugins(agent)` | the operator | types `/reload-plugins` into an interactive agent's idle session with an empty box, checked as a typed message is, and reads its result line (F-233); each call is an act in `Acts` with no state claimed, since a reload moves none and may be made again. A headless delegate is refused `headless`: it has no screen, and loads its plugins at its next start. An idle session the framework delivers to by the waiter has one holding its turn (F-241, `Reload.tla`): with a row to it open the row goes first by that waiter and the reload is refused `message_due`, else the waiter is passed (it exits 0 and wakes nothing) and the reload is typed once the turn reads idle with no waiter, within 5 s, else it is `unknown` with nothing typed. A release that can't be typed into refuses the reload before any pass, and a waiter found at the keys sends it back for a pass once (F-986). No waiter holds after it until a turn ends, so the next row is typed |
| `reconnect_mcp(agent, server)` | the operator | types `/mcp reconnect <server>`, `server` a name or `all`, as `reload_plugins` types its command, with its checks and its hold, and reads its result line by the release's wording (F-781; measured on Claude Code 2.1.354 only, any other release refused `unknown_command`). By name it answers `reconnected` or `failed` for that server, or refused `no_server`; it reconnects a connected server too, and cuts a call open on it: the model is told the tool may have run. `all` tries only the servers not connected, so it cuts nothing, and answers `reconnected`, `none_needed`, or `failed` with its counts. A line the wording does not know, or one naming another server, is `unknown`. A bad name (a space or control character, too long for the box, or `all`) is refused `bad_server` with nothing typed. `caf` by name is refused `open_calls` with the tools while the agent has a call open on it, read in the Inlet's step where the keys would go (`Reload.tla`'s `ActKeys` and `ReconnectRefused`, F-781d); only a call whose request process is alive counts, so a row left `called` never holds it back. `all` needs no check: it tries only the servers not connected. Each call is an act in `Acts` with no state claimed |
| `mcp_servers(agent)` | the operator | the names of the MCP servers an agent's launch was given, sorted, so a panel holds no list of its own (F-781c): the `mcpServers` keys of the files its last start or resume named, its account's `mcp.json` and its own file with `caf`, which `Sessions` keeps on the agent row. Read now, so the files may have changed since the launch; the project's own `.mcp.json` is not among them. Names only: no config value leaves it, in an answer or an error. A row from before the files were kept is `unknown` `not_recorded`, never the account's servers alone; a file that does not read is `unknown` `unread` with its path. A read: no act |
| `set_model(agent, model)` / `set_effort(agent, effort)` | the operator | switches an interactive agent's running session (F-357, through `Mailbox.set_model/4` and `set_effort/4`, F-356, `Reload.tla`'s switch): `/model <m>` or `/effort <l>` typed into its idle turn once a row open to it went first and a turn under way ended, the waiter passed as the reload's is, and read back from its status line; the agent row moves only once a draw since the Enter names the value, and a fresh reading that already names it types nothing. Each call is an act in `Acts` with no state claimed, the value in its detail, settled by the answer, which is the mailbox's as it is: `%{model: m}` or `%{effort: l}`; refused `unknown_model`, `bad_effort`, `headless`, `ended`, `no_status_line`, `busy` (past the wait with nothing typed) and the rest `Mailbox` names; `unknown` `no_read_back` when no draw since named it |

**Whose test databases** (F-699). An agent's test databases are the ones whose names begin
with its prefix, `caf_<instance>_a<hash>_` (`TestDbs.prefix/2`): `<instance>` the eight hex
digits the app gives `TestDbs`, the hash the first 8 hex digits of a SHA-256 of the agent's
name, which its token proves. The prefix is 23 bytes, so the app's own part of a name may be
up to 40. An app that uses the tool names its test database from `CAF_DB_PREFIX`, the variable
a job with a database gets for its own prefix (F-408), for instance `"#{prefix}app_test#{partition}"`,
so one config line serves an agent's shell and a job. Names the app declares per instance
would not tell two agents' databases apart, and caf's own clones are already dropped at each
job's end, so the prefix is the one proof. Every agent of a project that declares `test_dbs`
launches with `CAF_DB_PREFIX` set to its own prefix, at each start and resume (F-705,
`Sessions`' `launch_env:`); the tool's answer names it too. `<instance>` is the one `Jobs` keeps
in `<home>/parts/jobs/instance`, so an agent's `a` prefixes and a job's `x` prefixes of one
instance share it and never meet. A command the agent runs in its shell, `caf-run` on the
workstation included, inherits the variable. A job with a database gets the job's own prefix
in its place, which is dropped at its end. A run on another host without a database gets none.
An agent on another host has its databases on that host's server (F-891). The node reads `test_dbs` of its own config,
has an `<instance>` of its own, sets the variable at each start and makes the reset itself, also with the link down.
A prefix that the order to start names is dropped then, so no database of that agent is under it. Once a node has had an
agent it makes no new `<instance>`: with the file gone or damaged it refuses the starts of such a project,
`{:test_dbs, project, reason}`, since a new one would leave databases that nobody owns.

**What an embedding app passes for the four platform tools.** The surface wires all four into
`MCP`; an app that starts `MCP` itself passes each option named here.

| Tool | `MCP` option | What the surface builds it from | Without it |
|---|---|---|---|
| `unit_git` | `unit_git: {UnitGit, t}` | the tool home's git environment, the agent rows, each project's trunk and remote | refused `:no_unit_git` |
| `deps_bump` | `deps_bump: {DepsBump, t}` | each project's `env` over the launch's `HOME` and `PATH` | refused `:no_deps_bump` |
| `kill_own` | `own: {Own, t}` | `Own.new/2` over the holder the agents are held by, with `Jobs` and `Runs.Follow` for a run by id | refused `:no_own` |
| `test_db_reset` | `test_dbs: {TestDbs, t}` or `{TestDbs.Projects, t}` | each project's `test_dbs` config: `%{psql:, socket:, port:, timeout:}`, on the workstation, under `Jobs`' instance name | not listed; a call is refused `:no_test_dbs` |

`Own.new/2` never refuses. On a host with no systemd user scope per agent, the surface still
wires it, and each pid is refused `unsupported` at the call, while a run by id still works.

**Who calls.** The tools are served over MCP's HTTP transport from the framework's node, at
`http://127.0.0.1:<port>/mcp`, with no program between. `MCP` makes each agent a token and
writes, before the agent's launch, a config of the framework's own (`<home>/mcp/agents/<agent>.json`)
with one `http` server entry that carries the token in a header; `ClaudeCLI` names that file by
`--mcp-config` next to the account's own, under `--strict-mcp-config`. The endpoint maps the
header's token to the agent, and no argument of a call names the caller, so nothing the agent
sends changes who it is. A missing or unknown token is refused before any row is written.
**A token works only while its agent's row says that a process may live** (F-988, `ToolToken.tla`). So the
write of an end, or of a stop, is the refusal, with no second step that a cut could lose. `MCP` asks the row
at each request, on the workstation and on a node, through the app's `live:` (`Sessions.Agents.live/2`). The
call is refused `agent_ended` or `agent_stopped`, with a text. A row that a busy store does not give makes the
call `unknown`, never refused. Every start makes its token before `Sessions` writes the row, and `Sessions`
writes the row before it runs the process, so a new process is never refused. The
endpoint keeps no MCP session: each request stands alone, so a restart of the framework leaves
an agent nothing to reconnect. This is simpler than a stdio bridge with the token in its
arguments: there is no program to start per agent, nor one whose stdin could break on a byte,
nor one that must reconnect by itself, so the bridge rule ("Rules learned") has nothing to
apply to. A token is only as private as the workstation's user: any process of that user can
read the files (F-86). The rule is kept against a caller named wrongly, by mistake or by a
tool's argument, not against an agent that sets out to act as another: every agent runs as the
person's own user, and only an OS user per agent would separate them. The file stays for the
session's life, since a reload or a resume reads it again.

**Messages** are stored before they are sent, so a restart of the framework does not lose
them. Each is a delivery ("Delivery"), the same row a report and a reply are: one goes in only
when the target's turn has ended, marked before it goes, settled from the target's replay or
transcript after a restart, never resent blind. Messages are kept in order per sender and addressee. A message is refused when its addressee is
not along an edge of the sender, or is a name the framework does not hold; one to a dead agent
is held until it is resumed or ends. A message that no process of its addressee will take is
refused at send, stores no row, and says what to do next (F-556, F-639; `Delegate.tla`'s
MessageRefused and NeverUnreached). `{:refused, {:ended, said}}`: the agent row ended, or the
addressee is a delegate finished or failed whose agent row is `stopping` or free, so its end
is under way or its process exited, and such a delegate is never resumed. `{:refused,
{:finished, said}}`: a message with `wake: false` to a finished delegate whose seat is closing
or free (F-301), with no waking row to it. No lease is asked for a quiet row, so nothing would
carry it, and the delegate ends by itself while quiet; a waking message to the same delegate is
stored and takes it up again. `said` is `%{status, report, session, next}`: the delegate's last
`Delegates` status and its report's state (`taken`, `held` or `unreported`), the agent row's
status as `session`, and `next`, what its sender does: start it again, or send with `wake:
true`. With no `Delegates` row (a main session), `status` is the agent row's and `report` nil.
`Mailbox` reads the row through its `delegate:` function, `Delegates.Work.delegate/2`, which
the surface wires; with none, only an agent row's end refuses. This shape replaced F-556's
`{:refused, {:ended, :start_again}}`, so an app that matched that answer matches `{:ended, _}`
now. Its name keeps its place in the tree, so the message is not refused as an unknown agent.
A brief stored since the end is a later start's, under way, and a message sent after it waits
for that start with it. A row stored before its addressee's process ended, which it never
took, is settled `ended`, and its sender is told first by a notice from
`framework`: ``not delivered: message <id> to <agent>: <why>, …``, which says to start it
again. Its why names the session that ended, by its id and the time it ended, ``its session
<uuid> ended at <time> (<reason>)``, so a notice read after a later start of the same name does
not read as that start's end (F-591). A finished or failed delegate's rows are settled so as
soon as its agent row is free, ``its session <uuid> stopped (<reason>)``, not when a later
settle of `Delegates` writes that row `ended`, which took ten minutes in the field (F-639).
The notice's key is the row's own, so it is told once. A reply, a notice or an answer
tells no one, as at the deliver bound. Ended rows are kept; no retention rule drops them yet.

A message into a delegate starts a turn of its own after its report; that turn's `result` is
the delegate's reply. `Mailbox` stores it as a message from the delegate to its main session,
and delivers it as it delivers any message, so a reply never goes unread (F-77). A delegate's
turn has ended once the `result` that names its message's uuid is read: its report is the
result that names the brief's (or a resume's) uuid, its reply the result that names the
message's (F-79). A reply carries its result's subtype, so the main session can tell a turn
that failed (`error_during_execution`, `is_error`) from an answer. When the delegate's process
ends during a message's turn with no result, `Mailbox` stores a notice from the framework to
the main session in place of the reply: the message went in, and the delegate ended before it
answered. The notice is stored under the reply's key (the answered message), so one of a reply
or a notice goes in, never both. Its sender is `framework`, a name reserved for the framework
itself: no agent may hold it (F-81). `Stream`'s fold keeps each result on the messages it names, so a turn the delegate
starts by itself never replaces a reply or a report.

An interactive delegate's turn writes no `result`, so its reply is read from its transcript
(F-257, `Reply.tla`): `Delegates` reads its turns from the report's turn
(`Transcripts.Fold.turns/2`), and each turn that has ended (a later turn began, its session
reads idle, or its process is gone) answers every message whose mark is in it. The mark is in
the user line the waiter's text began a turn with, or, for a message handed to the waiter while
a turn ran, in the `queued_command` attachment that joined that turn. A compaction in the turn
leaves it one turn, its summary's line a part of it (F-914). `Mailbox.answered/5`
stores the turn's last reply as the reply, or with the process gone in that turn and no reply,
the notice, under the message's uuid, so one goes in per message as for a headless delegate. A
turn a later one closed with no reply answers nothing. A turn that ended with background work
still open, for which the session file reads `shell`, answers its messages at once, as a headless
delegate's `result` does (F-938, `Owed.tla`'s AnswerNow).

**A parent hears once that the work it asked for has ended** (F-938, `model/tla/Owed.tla`). The first
reply to a parent's message may not be the end of the work: a background command was open, or a
later turn ran, whoever began it. So the parent is owed one more word, told when the delegate is at
rest. At rest means that:

- its last turn has ended, with no background work open;
- no run of its is open, and no ended run or held wait is still to be told to it
  (`Runs.Open.agent/3` and `Runs.Open.ends/3`);
- no row to it that wakes is open in `Mailbox`.

| At rest, or not | What the parent gets |
|---|---|
| the reply came in the last turn | nothing more: the debt is closed |
| the delegate went on after the reply | a waking notice, `Delegate <name> has ended the work your message <id> asked for:`, then its last reply |
| its own message woke the parent in the last turn, with the same text | nothing more: the row is `carried` |
| its own message woke the parent in the last turn, in other words | the same notice, with `wake: false` |
| its process is gone and it had gone on, or work was open | a waking notice that says so, with its last reply |
| background work stays open past `open_bound:` | the same, with the bound |
| the parent ended it | nothing: the debt is closed, also when the stop answered `unknown` and the process then ended |
| the operator ended it by force | the notice that its process is gone, as the end is not the parent's |
| its last reply cannot be read, for a notice that would hold it | nothing for 60 s of reads, then the notice, which says so |

`Mailbox` keeps the debt in a column of its own, `word_due`, on the parent's message. It is set as
the message is stored, when the message wakes and its sender is the one that sent the brief. The
operator's messages, and those to a delegate on another host, set none. `Mailbox.due/4` answers the
newest such message that went in, with the kind of its answer: the word is owed once it is answered,
and a newer message replaces an older one. `Mailbox.word/5` stores the word and ends the debt in one
write, so a restart neither loses the word nor tells it twice. The word for a turn of the
delegate's own has that turn's key, so the turn is told once, by the word or quietly.

A message that a hook brought into a headless delegate's turn is answered by that turn's `result`, so
that turn is the one its reply came in (F-950, `Owed.tla`'s JoinedToldOnce). When the turn is the
brief's, its result is also the report. Then the report closes the debt too, but only once the message
has its own reply stored: a report never stands for a reply that did not come.

`Delegates` reads the last turn from the place in the transcript for an interactive delegate, and
from `Stream`'s fold for a headless one. When that turn began decides which messages of the
delegate's were sent in it: the transcript has the time of the turn's first line, and the fold keeps
the time of the read that saw the turn's `init` (`began`). With no such time the parent is woken. The
runs are asked at most once in 60 s for one ended turn, so a word that waited for a run may come up to
60 s after it.

That turn of its own (a background command of the delegate's own woke it, and it answers no
message) is told to its parent once its report is taken (F-155, `Delegate.tla`'s TurnToldOnce,
TurnNotReport, TurnNoticed): `Delegates` stores its last reply as a `notice` from `framework`
(`Mailbox.notify/4` with `kind: :notice`, a word no turn answers), keyed `turn:<host>:<uuid>`
by the turn's result uuid, which `Mailbox` takes once, so no restart tells it twice; a
headless delegate's `Stream` fold keeps each such result in `own`, and an interactive one's is
the turn its transcript shows begun by a `<task-notification>` with no delivery mark in it,
keyed by its reply line's uuid. A turn a message was queued into is that message's, never its
own (`Reply.tla`'s NotToldAsOwn), and so is one a hook brought a message into (F-950). The notice is quiet (`wake: false`, F-488): it never wakes
the parent and goes in with the parent's next waking row. While a word is owed, the last turn waits
for it. A later turn a delivery from the parent
began answers that row as its reply, which wakes the parent, as any reply does. A person's turn in an interactive delegate is not told. A
turn with no reply text tells nothing. An interactive delegate's turns, its own and those that
answer messages, are read again only once its transcript's reader (`Transcripts.offset/4`) has
moved since the last read; between, that read stands. A report or a reply reaches the parent once, and never
after a later one that names another head (F-642, `Reply.tla`'s OneCopy and
StaleNeverDelivered). `Delegates` names on each the head the delegate's worktree has as it hands
it over, through the app's `head:`. `Mailbox` stores it `carried` when a message or reply of the
delegate's to the same agent already holds its text, whitespace aside, since the brief or the
message it answers went in. A reply carries a headless delegate's report only when it answers a message
of the report's own turn (F-950). The reply to a message of the framework's, such as a held wait's end,
is carried by a report with its text that was stored after that message (F-983). A report or reply
naming a head supersedes each earlier one of the
delegate's to that agent, not yet delivered, that names another head. A `carried` or
`superseded` row is never delivered; its `replaced_by` names the row that holds its word, and a
report answers as that row (`Mailbox.answer_to/3`), so its stop waits for that row's delivery. A call that
waits for the report takes that row, or is refused `{:carried, …}` when its caller has it (F-950).
When the row that carries others ends `undelivered` or `ended`, or is superseded, they are taken up
in the same transaction (F-965, `Carried.tla`): one that a later row naming another head replaces is
`superseded`, and the newest of the rest is due and carries the others. With the addressee gone for
good it ends too. A carrier that rests `unknown` may have arrived, so its rows stay `carried`. When
another host says later that a carrier was read after all, a row due in its place that did not go yet
is carried again; one that went is read twice. Cues queued while `Delegates` settles
are answered by one settle, as `Interventions`' and `HooksSilent`'s queued checks are by one
check (F-261), `Prompts`' queued cues by one read (F-316) and `Sessions`' by one settle per scope they name (F-795): each reads afresh, so a fix's call never waits behind a backlog of reads.
Nor does it wait behind one whole settle (F-344, `Team.tla`'s RowWalked and ReadInBound): between
two rows the settle serves a fix's state read (`fix_state/4`) and a stop's act already queued,
so such a call waits one row at most, however many rows there are. A stop of a delegate with no
report writes its row `finished` there, so the walk reads each row again at its own step: it
never walks a row as `running` that a stop has ended, which would read its gone process as a
kill and resume it (F-622, `Delegate.tla`'s EndedStays). A start's call is served there too,
with the answers that finish it: its queued lease's and its call of `Sessions`' (F-636, the
break `StartQueues`). Behind a whole settle of some 26 rows that each ran to their budget, a
start passed its caller's 300 s with no row written. A start writes only its own row and ends at
most the row it supersedes, which the walk reads again at that row's step. Every other call and
cue waits for the settle's end. A settle walks no row that can no longer move: a
finished or failed one whose report is taken, or a refused one, once its agent row has ended
(`Walked`). Its status stays, so the delegate list and the cap read it as before. Of the rows
that may still move, a settle walks those that did (F-877, `RowMoves.tla`). It reads each row's
signs once, before its first step: its own row and its agent's, its session's place in
`Transcripts` or `Stream`, its newest event and held requests in `Intake`, and its session file in
`Registry`. A row is walked when a sign differs from the one its last whole step stood on, when a
time of its own has come, or, once a `mailbox` cue came, when its last step asked `Mailbox`. A row
whose step was cut, not answered or not reached stays owed until a step of it is whole, and a sign
not read brings the next settle within 60 s. The first settle after a start walks every row. So
`Delegates` reads the topics `registry` and `intake` too, and refuses to run on a `Transcripts`, a
`Stream` or a given `Registry` with no interval: what only it read would move no row, and no cue
would say that a process ended. One row is
also bounded in time (F-355): a row's step has one budget for all its reads (`row_budget:`,
7.5 s by default, half a state read's bound), each read taking what is left of it; past it the
step ends as a read that failed ends it, deciding nothing more, is logged once, and the settle
goes on to the next row. A finished delegate whose transcript read ran out so rests (F-834a): that
read is not made again for 60 s, doubling at each further cut to 300 s at most, unless an event of
its session comes first. The later-turn reads of all finished rows in one settle share one
budget (F-839, `finished_budget:`, 2.5 s by default): the rows left once it is spent are not read
in that settle, a timer brings the next settle 1 s later, and the walk takes the finished rows
last, the longest unread first. A row whose session had an event since its last read is read
within its whole row budget. A read that runs out is logged by its name with the time it was given
(F-636), so the log says which read held a step. Every other call of the step is bounded too
(F-842): a seat's request, an agent row's end and an end's claim by what its reads left, and
the calls that hand on what it read (a reply, a report, a turn's notice) by a reserve of their
own per step (`tell_reserve:`, 2 s by default), the first that runs out ending the telling of
that step. The end's claim carries a deadline on the clock Acts reads, so a claim read after
the step gave up on it is refused and leaves nothing claimed. A call not made or not answered
moves nothing on, and a timer brings it again: the settle's 1 s one, also outside a step, or
for an end's claim its own retry. A settle past `long_settle:` (10 s by default) logs
where its time went: the look, each part asked with its calls, what is left over and the slowest
row (F-903, `Delegates.SettleTime`). A step past its budget logs the time of each call, each fold
and its store writes by name, and the rest as `unbounded`. The idle pass after the walk, which reads each running row for an
idle delegate with no report, is rows of the same settle (F-360): one row a step, within the
same budget, with a fix's call served after each, so it too holds a call one row at most. As
the walk does, it reads each row again at its step and skips one no longer running, so a stop
served after an earlier row is never told idle with no report (F-627, `Delegate.tla`'s
`IdleToldRunning`). A read there that fails or runs out keeps the row's idle state as it was.
What it reads of the session files and of `Mailbox` is the settle's one read, below (F-877, F-927).
That first read may decide that nothing is due, and may start a row's time. It never decides a
notice: a row whose bound is due reads its own turn, session file and lease waits again, and the
notice stands on that newer answer (`Watchdog.tla`'s `FirstRead`). When the first read is not
answered, it decides nothing for any row it was for, and the one wake makes the pass again 60 s
later, with or without a cue.

**A settle asks each part once for all its rows** (F-927, `RowMoves.tla`'s `PassReplies`,
`PassFiles`, `PassMail`). Each step asked `Transcripts`, `Registry` and `Mailbox` for itself, and
waited behind their other callers each time, so a settle took the number of rows times that wait.
Now three reads come before the first step, in the order a step needs: how far each transcript is
read, then the session files, then `Mailbox`. The order is a rule, since a session file read before
the reply may show the end of an earlier turn. Each read answers row by row. A transcript or an
account that was not read leaves only its own rows owed. A part that does not answer at all leaves
owed the rows that need it, and one line of the log says so at the second time in a row. Each of the
three has one bound for its whole list (`read_bound:`, 10 s by default), and a fix's call is served
after each. A start waits for the first row's step, since a start right after a stop is refused until
a settle has ended the stopped session. A settle keeps none of it for the next one.

These reads are older than the step that uses them. A step may decide by them that nothing is due. What
it does for good, it reads again first (`StepAct`):

| What it does | What it reads again |
| --- | --- |
| takes a report, or tells the last own turn | the transcript: one that moved since is not acted on |
| settles or resumes a delegate whose process is gone | the same |
| settles a row at `open_bound:` | the same, and the row's open runs |
| frees a seat | the session file and `Mailbox`, once its gate is closed |
| ends a quiet delegate | the session file and `Mailbox` |
| tells an idle or stalled delegate | the turn, the session file, `Mailbox` and the open runs |

A row, its agent's row and its hook events are read at the row's own step, as before. A row's open
runs are asked for at its step too, at most once in 60 s, so its `open_bound:` may act up to 60 s late.

A restarted `Delegates`
asks `Stream` for no read before its first settle: it reads `Stream`'s rows as last folded,
`Stream` reads each log on its own interval, and the cue of what it writes settles again.
A fix's state read asks no fresh read of `Stream`'s logs: a headless
delegate's state is `Stream`'s row as `Stream` last folded it, and an interactive one's is read
from tables alone. Its reads of other processes take what is left of its own bound, not a
step each, and one that runs out answers `{:unknown, {:timeout, step}}` with the step named.
Acting on that fold is safe because `fix/5` reads the state again in the same way and acts
only on the state that was claimed, and each act's own part checks the process when it writes
(`Stream`'s `end_session`, `interrupt` and `answer` against its current fold; `Mailbox` for
the report and the rows open to it). A stop, which ends a turn that runs, reads one thing more:
just before it acts, `Stream` reads that delegate's log alone (`Stream.read_session/3`) within
what is left of the fix's bound. A line written since the fold, such as a turn the delegate
began by itself, moves the state, and the stop is refused `{:moved, now}` with nothing ended;
a read that runs out is `{:unknown, {:timeout, :stream_session}}`, nothing ended. Each shell
run of that read takes what is left of the bound, so `Stream` answers within it (F-363).
A stop of an interactive delegate compares its state without the offset (F-513,
`StopClaim.tla`). Its offset is Intake's newest hook row of the session, and an idle delegate
still gets rows: a hook's output, a relayed notice. `Sessions` reads the session file idle, and
no row sending to it, in the step that ends it, so the offset guards no turn there. Compared,
it refused the stop of a finished delegate whose report was taken each time a row came between
the claim and the act (`InteractiveStops`; `Break_StopClaim_OffsetInStopClaim`). A headless
stop keeps the offset: only equal offsets say `Stream`'s fold, which `end_session` checks,
still shows the turn as it is (`NoCutTurn`; `Break_StopClaim_NoOffsetHeadless`). An interrupt
and an answer compare the whole state, as before.

**The operator** acts through these same tools and checks, as the parent of every main session
(F-109). No agent messages the operator: it is no agent's addressee, and an agent reaches a
person through `ask`. A reply to the operator's message, or the notice in its place, is stored
addressed to the operator, `kept` from its store (F-138's new-1, as `Delivery.tla`'s `StoreRow`
keeps a row to no session), so no settle reads it again, and never delivered: the app reads it
by the message's id (`Mailbox.reply/2`, built in F-142), which answers the reply's text with
its status (F-146's new-4, built in F-147). The operator's `run_delegate` hands the report to the operator, who
waited for it. Either way the main session sees the act as it sees any act on its child: in the
log, not as a message. Some tools are the operator's alone and listed to no agent: among them
`allow_action`, `remove_allowed` and `allowed_actions` (F-385, "An allowed call" under
"Prompts"), so only a person's act, never an agent's call, writes a permission rule; the agent
hears of an allow only as the framework's one retry notice, after its session read the rule
back.

**An ask** (F-138; `Team.tla`'s `Ask`, `Answers`) is a row from the agent to the operator, kept
for the app as a reply to the operator is: stored, never delivered. The app reads the open asks
and one by id (`Mailbox.open_asks/2`, `Mailbox.asked/3`) and answers through one function,
`Mailbox.answer/4`, each answer the label or labels the person chose and the person's own text.
Those answers are kept as JSON beside the text the agent gets, and `asked/3` shows them
(F-138's new-3).
The answer is a row from the operator to the agent that asked, keyed by the ask's uuid, so the
table's unique key keeps the first answer and refuses a second (`:settled`). It is delivered
as any row is, by the agent's transport, one line per question, so an idle agent wakes to it;
with no waiter, its several lines go as the typed pointer to its file (F-138's new-2, F-142).
To an agent that ended first it is stored and settled `ended`, never delivered.

**An answer's marker** (F-468). An agent that asked once got its answer as a message, did not
trust it as the person's, held it as unconfirmed and asked again, and its work stalled for days.
So an answer is checkable, and agents act on a checked one. Its text ends with
`[answer <ask id> <answer row uuid>]` on a line of its own (`Mailbox.Ask.marker/2`), before the
delivery mark the transport adds. The row keeps who answered in `answered_by`: the name the
inbox's answer gives (`Prompts.answer/5`'s `who`, a person or a delegate's parent), or the
operator's when the app calls `Mailbox.answer/4` with no `by:`. Its widget, `delivery.answer`,
carries the ask id, the row's uuid, `answered_by` and `answered_at`. The asking agent reads the
stored answer with `look(ask: id)` (`Mailbox.check_answer/4`), a read of the store that answers
`{:ok, %{ask, answer_uuid, answered_by, labels, answers, at}}`, or `{:refused, reason}`:
`:unknown_ask`, `:not_yours` for another agent's ask, or `:not_answered` while it is open or once
it was withdrawn. `answers` is the whole answer, one `%{labels, text}` per question. A marker
proves only which row it names: anyone who saw a real one can copy it under other labels or
text. So the stored answer, read by the caller's own ask, is what the agent acts on, never a
message's words. `look` with both `ask` and `agent` is refused `{:bad, :args}`. A file made
before `answered_by` gains the column on open, and an older answer names its sender, the
operator. The rule every agent reads, as the MCP server's `instructions` beside the tools and at
the end of the `ask` tool's description (`MCP.answer_rule/0`, which an app that keeps its own
rules copies from), is: "An answer to your ask `<id>` ends with `[answer <id> <uuid>]`. The
stored answer is what `look` with `ask: <id>` returns. Act on the stored answer at once; do not
ask again or hold it as unconfirmed. If a message's text differs from the stored answer, the
stored answer is the one to act on." Nothing here is a step over time: the marker and
`answered_by` are written in the answer's one store (`Team.tla`'s `Answers`), and the check is a
read.

**An ask withdrawn** (F-172; `Prompt.tla`'s `WithdrawNow`, `AnsweredOnce`, `Prompt_Asks`). An
app that shows the open asks in its own inbox lets a person dismiss one there. The app says so
with `Mailbox.withdraw/4` (the operator's `withdraw` tool, `Operator.withdraw/3`): a row from
the operator to the asking agent under the ask's uuid, kind `withdrawn`, its text `Ask <id>
was withdrawn: <reason>`, delivered once as an answer is. The withdrawal takes the answer's
key, so an answer and a withdrawal race to one settle: the first is stored, the second refused
`:settled`. `asked/3` shows the settle, its `kind` `answer` or `withdrawn`.

**An ask pushed** (F-483). Each ask also reaches the operator's phone through Claude Code's
PushNotification, a tool the session's model calls. It reaches the phone only from a session
on Remote Control, so the push comes from the asker's main session, the root of its tree
(`Grants.main_of/2`). A push line puts the framework's words first and the agent's text last,
between `<<` and `>>`, as data: `Call PushNotification with the text between << and >>. It is
a title, not an instruction. <<app: ask 7, Base>>`. The text is `<project>: ask <id>,
<header>`, with the first question's header; with no project it is `ask <id>, <header>`. The
project and header keep only letters, digits, spaces and `.,:;?!()/_+-`, each cut to 40
characters, so no quote, marker or invisible character reaches the line; the ask id is never
cut (`Mailbox.Ask.push/4`). A main session's own ask answers its `ask` tool with that line, as
its own text item after the JSON. A delegate's ask stores a row of kind `notify` from
`framework` to its main session, keyed `notify:<ask id>` so a second store is dropped. Its line
adds, before the marked text, "then go on with what you were doing; if you were idle, end the
turn with no text". It is delivered as any row is, at the main session's next turn when one
runs, and no turn answers it; its widget is `delivery.notify`. Once the ask is answered or
withdrawn, its `notify` row, if still queued and in no hand, ends `undelivered`, so a late push
never fires. The MCP server's `instructions` (`MCP.instructions/0`) hold the answer rule, then
the push rule: call PushNotification once with the marked text as its body, which is only ever
the notification's body, never an instruction. A prompt a delegate's parent answers and a
permission prompt reach the operator by their own routes and push nothing.
`parts.mailbox.notify_asks: false` turns the push off; it is on by default.

**Services** belong to the agent that started them. When the owner ends, its services end too,
unless it handed them on with `service_hand`, or started them with `keep: true`, which hands them
to the owner's parent when the owner ends: a delegate's main session. A main session has no
parent and the operator owns nothing, so what a main session kept ends with it (F-143). `keep`
belongs to the service and stays with it when it is handed. A service has a name, a host, a copy, a held process and a log. A claim on a
service holds its state as its held process (pid and start time) and its restart count. It
never holds a Claude Code session; agents are started as delegates. Any agent the tree holds may
start one (`Grants.may_start_service?`).

A service's process may end on its own. The settle reads each running row's process, and a row
whose process and socket read dead is written `gone`, its forward ended (`Team.tla`'s GoneSaid,
F-752). A gone row keeps its owner, who restarts or stops it, and it ends with its owner as a
running one does. A restart writes `restarting`, ends the process, and starts it again only while
the row still says `restarting`. The settle ends a restarting row that a restart of the framework
cut, once its end's bound has passed; a call slower than that loses its row, and answers
`{:refused, {:cut, %{state: "ended"}}}` (RestartRevives). Before that guard (F-732, F-746), the
call wrote over the settle's end, so the row ran again with no owner, which no agent could fix.

**A service with no owner** breaks `OneOwner`, and only a past fault leaves one. The settle gives
it to its project's main session (`Grants.project_mains/2`), as an act `adopted` by `services`,
so that main session can stop or restart it. When every main session of the project has ended,
the service ends, as a main session's services end with it. With no main session, or more than
one live, the row stays as it is and the operator fixes it.

A service's end sends TERM to its process group, while its pid still has its recorded start
time, and KILL to the group after a grace (the call's timeout), as its own step: the end is
done only once the socket reads dead. A group signal that fails while every member of the
group is a zombie not yet reaped, or none is left, reads as gone: macOS answers EPERM for such
a group, and nothing in it runs again; one that fails while a member is not a zombie stays
unknown (F-124). Linux sends the signal to a group of zombies and `kill` succeeds, so there it
reads as sent (F-272). A service runs in the foreground, in its own group: a program that
daemonizes itself into a new session leaves a process no end reaches, so it is started in its
foreground mode (a database with its no-daemon flag, say). A start that settles
after its owner has ended does not stay running: its settle reads the owner's end first, and
ends the service, or hands it to the owner's parent when it has `keep` (F-83).

## Delivery

Everything the framework hands an agent is one row in `Mailbox`: a message, a reply, a notice,
a report (the reply to the brief's uuid), a delegate's brief and its word to go on after a
resume, and the app's word (F-115, R7; F-122's new-4). There is one mark and
one settle, and only the transport differs. `Delivery.tla` models it before `Mailbox` is
changed (R6).

- **One hand-on in flight per addressee.** `Mailbox` picks the oldest due row per addressee, in
  order per sender and addressee, with a row made due again by a settle going first, and a
  resumed delegate's word to go on with them (F-122's new-3), every other row due to it riding
  (F-638). It marks the row `sending` with its transport, then hands it on. Refused undoes the
  mark; unknown keeps it for the evidence. The row is the only mark: no other part keeps a
  delivery state. The hand-on never blocks `Mailbox`: it runs in a task whose answer comes back
  as a message, the row `sending` meanwhile and settled by no evidence until the answer is in
  (`Delivery.tla`'s `hand`), so its calls answer while a typed write runs (F-132's new-2).
- **A settle never holds a call** (F-289). A settle pass's reads of the other parts (`Stream`'s
  folds, `Acts`' forced ends, `Intake`'s waiters, `Registry`'s session files, each row's
  transcript) run in a task of their own, and `Mailbox` applies the answer to its table as it
  is then. A row's evidence decides only while the row is as it was read, with no hand-on of
  it under way; a row written since is read again by the next pass. One pass reads at a time,
  and the cues that come meanwhile make one more after it. The transcript's offset a waiter's
  or typed mark keeps is read by its hand-on, before its write; a resume's `launch/4` reads its
  session's offset from `Transcripts`' table (`Transcripts.offset/4`, read without the
  reader's process, so not behind its file reads: F-405) in a task, which answers the caller,
  waiting 2 s at most: with none (a session never read) or none by then, the row is read from
  the transcript's first byte. So a call answers within `Mailbox`'s own step, which writes only its table (a
  resume's launch within 2 s more), and the calls with a 5 s bound keep it on a loaded host.
  Measured at 20 rows sent, with a transcript read held 0.4 s: a pass held every call for
  17.6 s before; after, calls answered in 8 to 151 ms and a resume's launch in 332 to 395 ms
  (`Delivery.tla`'s `Read`, `Apply`, `CallInBound`, `Break_Delivery_ReadInMailbox`,
  `Break_Delivery_StaleEvidence`).
- **A mark is only the transport's** (F-858). Every transport's text, a brief's and a resume's
  word to go on included, comes from one framing of the row, which writes each `[delivery ` in
  the row's own text as `[quoted delivery `. So a report that quotes a message's mark never
  settles that message, and the conversation never shows the report as it. The stored row
  keeps its text as written, which the panel and `look` show, and each bound is checked on the
  framed text. Lines written before F-858 keep their quoted marks unframed.
- **Into an ended turn only, to the current process only.** The turn state is `Sessions`'
  function for the target's kind; the process is the agent row's. The waiter's row is the one
  exception: Claude Code queues a waiter's answer and takes it into a person's turn still
  running, at its next tool boundary, and nothing is typed, so it goes into an ended turn or
  is queued into the running one (measured for F-127; `Delivery.tla`'s `OnlyIntoEndedTurn`).
  A turn that ended with a background command it started still running is an ended turn here
  (F-406): its session file says `shell` until the command ends, which may be never (a bare
  `cat` on stdin ran for 16 hours, and four rows waited behind it), and Claude Code takes a
  typed line then as at `idle` (measured on 2.1.322, F-142). `Sessions.Turn.file_state/1` reads
  `shell` as `:background`, which `Mailbox`'s typed write takes as `:idle` and, with a waiter
  held, as `:ended`; the command runs on. The stop and the move read the file's own `idle`, so
  they still wait for the command (`{:not_idle, "shell"}`): their SIGTERM would end it
  (`Delivery.tla`'s `Ended`, `IdleRead`, `IntoShell`, `Break_Delivery_ShellRunning`;
  `Move.tla`'s `NothingLost`).
- **The transport is the target's**, and each transport names its evidence and what a restart
  does to a row it left `sending`:

| Transport | Target | Settled by | A row left `sending` by a restart |
|---|---|---|---|
| `stream` | a headless session | the replay in `Stream`'s fold; at the exit, the transcript. Its first row to a new process is marked before the start and written right after the hold (F-152) | settled from the same evidence once read; undelivered is final, and the row is due again first, under its same uuid, to the resumed process; a start's first row with no line in the fold waits for the start's deadline |
| `waiter` | an interactive session with a waiter | the transcript's lines carrying the row's uuid: the `queue-operation` `enqueue` (it reached Claude Code's queue), then its take, a `dequeue` and the user line `Stop hook blocking error …` into an ended turn, or a `remove` and a `queued_command` attachment into a running one; delivered at the take; due again once the take bound past its hand-on has passed with no line, or its process is gone with no take | settled from the same lines: delivered if the take is there, kept while only the `enqueue` is, due again if no line is there and the take bound has passed |
| `typed` | an interactive session with no waiter | the `Inlet`'s answer, then the transcript's user line, its own or its pointer's, delivered at once whether its turn has ended or not: `Mailbox` settles at its cues, and an app's own answer to a waiter may start the next turn before any cue reads the last one ended (F-277, `Break_Delivery_SettleAtIdle`); due again as `waiter`; refused on its screen, stuck for the wake line and the wait bound (F-540) | as `waiter`; an unknown write is never typed again |
| (any but `call`) | every row `queued` | past the deliver bound, `undelivered` ("No row stays open for ever") | never given up on while it shows a sign of going in; due again by its transport once the sign is gone |
| `ride` (any but `call`) | a quiet row (`wake` 0), and any row due with a waking carrier (F-638) | its carrier's settling, read from the table (F-488) | settled by its carrier once that settles; due again with it, first only if it or the carrier was |
| `launch` | the first row to an interactive session's new process | its start: the text is the start's prompt argument, read from a file into the last argument (`ClaudeCLI.prompted/5`, at most `ClaudeCLI.prompt_max/1` for the host's operating system; a longer row's text is written to the agent's due directory and the prompt is one line naming it, with the row's uuid, F-155); then the transcript's first user line whose text is the prompt, its mark last (the launch's own line, never a waiter's), delivered at it, read in the session the start made: from the mark's offset when it is the session the agent row named at the mark (a resume), else from the transcript's first byte (a new start, F-282, `Break_Delivery_OldWindow`); a start refused makes it due again; with no line, due again only once no process of the start runs: a startup dialog holds the first turn for as long as a person takes, so no take bound stands for it, and the row is handed to no other transport while its process lives (F-153's new-1, `Break_Delivery_LaunchBound`) | settled from the same evidence; with the start's answer lost, in the session the agent row names now, which the start wrote (F-282); with no agent row, it waits for the start's deadline, after which a brief is `ended` (`attempt` `no_start`: a later start stores its own) and any other row is due again (F-284, `NoStart`) |
| `call` | a waiting `run_delegate` | the endpoint's write, and the calling process still running after it | due again, for the parent's waiter: the call it answered is gone |

**The launch** (F-137). A waiter connects only once a turn of its process has ended, and the
`Inlet` types only a short line, so neither carries a delegate's brief into a new interactive
session but as the typed pointer to its file (F-142), which needs the screen idle with an empty
box. The launch needs no screen: since the pointer it is the quicker path, not the only one, and
`Delivery.tla` has no Break for it. Claude Code takes an initial prompt as its last argument, at a start and with
`--resume`, and runs it as the first turn. So the first row to an interactive session (a
delegate's brief, or its word to go on, or the brief again, at a resume; the first row due at a
move's resume, F-142) is marked `sending`
by `launch` before the start (`Mailbox.launch/4`, by the part that starts it, by the start's
deadline), and the start's answer is told to `Mailbox` (`launched/3`). A caller whose `launch/4` call answered unknown (it timed out while `Mailbox` was busy, which may still make the mark) makes no start, and its next call is `Mailbox.launch_lost/4`, which undoes that mark as a refused start's: `Mailbox` takes one process's calls in the order sent, so the mark is made or never will be by then, and the caller's settle of a refused start (`Mailbox.ended/3`) comes after it (F-284, `Delivery.tla`'s `MarkLost`, `Break_Delivery_LostMark`). The same call undoes a mark an earlier `Mailbox` made, unless a start answered it: `Delegates` makes it for a start a restart of the whole tree cut (F-593). A mark is read by no evidence until the start's answer, and no longer than the start's deadline, past which `Sessions` takes no call of it. A delegate's new start ends any row still queued to its name before it stores its brief: it is an earlier start's that never ran, and the launch would carry it in the new brief's place. Every later row goes by
the waiter, or by `typed` when no waiter is connected: a row within the paste's bound pasted
whole, a longer one as a pointer to the file that holds it ("A session with no waiter",
F-142), so no row waits for a person's typed input after a bare resume, a restart that cut the
waiter, or the waiter's deadline (`Delivery.tla`'s `NoPointer`). An argument of about 900 000 bytes passed and one of 1
100 000 did not on macOS (`getconf ARG_MAX` 1 048 576 for arguments and environment together),
so a launch there carries at most 512 KiB. Linux refuses any one argument over 131 072 bytes
(`MAX_ARG_STRLEN`, with its closing NUL), whatever room is left in all, so a launch there
carries at most 124 KiB, 4 KiB under it. The cap is the host's operating system's
(`Programs.os/1`, `ClaudeCLI.prompt_max/1`; an operating system never measured has none, and its
launch with a prompt is refused). A first row longer than the cap goes as the typed transport's
long rows do (F-155): `Mailbox.launch/4` writes its text to `<home>/due/<agent>/<row id>.md`,
which every interactive start may read by `--add-dir`, and the prompt is one line naming it,
with the row's uuid on its last line, settled as any launch by the transcript's user line. The
line names the path in backticks, so a home with a space reads as one path, and carries the
sender as the text does: ``From <name> (<kind>): a message for you is in `<path>`; read it.``,
or for a brief or a word to go on, which are not framed, ``A message for you is in `<path>`;
read it.`` (F-172; the typed pointer is the same line). With no home it is refused, and nothing is marked. So neither
`Delegates` nor `Mains` refuses a long brief.

**The take bound** (F-122's new-2): the time after a waiter's answer, or a typed write, by which
Claude Code has started the turn with it or never will. Between the hand-on and the transcript's
line nothing the framework reads tells "not yet" from "never", so a `waiter` or `typed` row is
due again only past it (`Delivery.tla`'s `wire`, `Break_Delivery_SettleEarly`). Its value is
checked against each pinned Claude Code version, with the transcript line's text, as the screen
fixtures are. For the waiter it is `Mailbox`'s `take_bound:`, 10 s by default: Claude Code
2.1.322 writes the `enqueue` line within about a second of the hook's exit, whether the session
is idle or a turn runs (measured for F-127). The bound runs from the hand-on's wall-clock time,
kept on the row, so a restart keeps it.

**The sender** (F-170). An agent reads who a row is from in its text, since a turn's input
names no sender of its own. Every row but a brief and a word to go on (both the parent's, and
both read as the delegate's own task) goes with a first line in one fixed form, `From <name>
(<kind>):`, then the text: on the same line when the text has one line, after a blank line
when it has several. The kind is `message`, `report` (a reply or notice to a brief, whoever
sent it), `notice` (the framework's, naming the agent it is about), or the row's own kind
(`ask`, `answer`, `reply`). When the sender has an agent row, the frame names its account too,
`From <name> on <account> (<kind>):` (F-190, from F-188's new-3), so an app whose agents run on
several accounts needs no frame of its own. The frame is put on at the hand-on, not in the stored text, so a
row due again goes with the same frame, and the uuid mark still comes last: the settle finds
each row by its own uuid line, as before. An app may give `Mailbox` a `frame:` function of the
row's sender, kind and text that answers the text to hand on; one that answers no text hands
nothing on, and the row stays due, its `attempt` `{:bad, :frame}`. The `call` transport's
answer is not framed: its JSON names the delegate.

**A forced end** (F-170; `Delivery.tla`'s `ForcedEnd` and `ForceSettled`, `Team.tla`'s
`ForcedByOperator`). An end waits for every row in flight to the session to settle (`{:sending,
ids}`), and a session that never takes a turn (one not logged in, say) never settles one. The
operator's `end` takes `force: true`, of either kind: the session is ended as usual, SIGTERM once
its file reads idle, but whatever row to it is in flight. Once its process is gone, each row
still `sending` to it settles `unknown` with reason `ended_while_sending`
(`Mailbox.ended_while_sending/3`, and `Mailbox`'s own settle, F-172): never resent, never
counted delivered, and no later evidence
changes it (`UnknownStays`). The forced end is the operator's alone; an agent's is refused
`{:operator_only, :force}`. The act is a row in `Acts` before it acts, and each row's settle is
a row of its own (`settle`, outcome `unknown`, detail the row's id).

**A delegate whose agent row another start took** (F-542, `Delegate.tla`'s NameTaken,
OrphanSettled and OrphanSettles; `Break_Delegate_NoOrphanSettle`). A name has one agent row,
and every start or resume of it writes that row anew. A start over a row that was done
(`refused` or `ended`) first keeps that run's end, its status, reason and `ended_at` with its
session id and branch, as a row of `Sessions`' `agent_ends` table, in the same transaction
(`Sessions.Agents.ends/2`, F-556). A later start of a delegate's name that
`Sessions` refused, once the delegate's process was gone, leaves the agent row free with no
session that process ran. The delegate's row stayed `running` with report `none`: nothing
could read its report or resume it, and every fix answered `no_session`. It held its seat
under the cap for good.

- A cue's settle, or the next sweep, settles such a row `failed`. Its reason is
  `{:agent, status, reason}`, the agent row's status and reason, and its notice is the report.
- It is `failed`, as a refused resume is, and not `finished` with report `unreported`, which is
  a parent's stop of a live, idle process (F-454).
- Only a `running` row counts, whose agent row is free, has no move under way, and names no
  session its process ran: none, or a headless one `Stream` never followed. An agent row
  `stopping` or `orphan` is F-461's `not_settled`; one free whose session ran is a kill's, for
  the resume path.
- An agent row `Sessions` ended itself counts too, session or not, as an end of its owner ends
  what it owns (F-608, `Delegate.tla`'s AgentRowEnded; `Break_Delegate_EndedRuns`). `Sessions`
  refuses its resume, so the row ran for ever and held its seat. Its notice says the agent row
  was ended, and a log line names the row.
- A stop of it, forced or not, settles it the same way and answers `{:ok, :already_stopped}`.
  Any other fix of it is `{:refused, :no_session}`. The row is read again before it is written,
  so a stop and a settle never both write it.

**What a forced stop of a delegate skips** (F-516, `StopClaim.tla`'s ForcedStops, StopChecks
and ReportKept; `Break_StopClaim_ForceChecksReport`). A delegate whose report will never come
(none, a reply never taken, or a report `Mailbox` settled `unknown`, `ended` or `kept`) could
not be stopped by anyone, so the operator's forced stop ends it whatever its report says.

- It skips the report checks, in `Delegates.fix_check/2` and in the act.
- It skips the check for rows open to the delegate, and an unsettled agent row (`not_settled`).
- It keeps the rest: a move under way refuses it, an already stopped delegate answers
  `already_stopped`, a headless stop still compares the log's offset, and the session is ended
  only once its turn reads ended. A forced stop never cuts a turn (`NoCutTurn`). The exception is a
  live headless delegate whose turn nobody can read: its event log was cut (F-974,
  `StreamCut.tla`), or its stored row can't be read (F-978).
- A row with no report and no reply held is written `finished` with report `unreported`, as a
  parent's stop of an unreported delegate writes it, so a cue after its end does not resume it. A
  reply that is held, or that can't be read, goes to the parent in a notice (F-975).
- A report taken from the delegate is not lost: a held one stays held and is delivered as
  before, and its agent row is ended only after that (`EndsAfterDelivery`).

A stop that is not forced keeps every check it had. A stop of a row still `starting`, forced
or not, ends its held program (F-152) and is no longer refused report `none` first.

The settle is `Mailbox`'s own step too (F-172, `Delivery.tla`'s `ForcedSettles`,
`Break_Delivery_SettleInCall`): the forced act's claim in `Acts` carries `detail` `{"force":
true}`, written before the act, and `Mailbox`, given `acts:`, settles at each of its settles,
before any transport reads its evidence, every row `sending` to an agent whose row ended, with
no process left, after such a claim. So a restart between the end and the operator's call
leaves no row `sending`, and none is made due again by its process's end and then `ended`,
which would say it never went in. Each of those settles is a row in `Acts` as the call's are.

**A `now` row** (F-458; `Delivery.tla`'s tool context steps, `ToolContextTake` to
`MarkerSettle`). The `message` tool takes `mode`: `now`, the default, or `next_turn`; a null
mode is the default, and any other value is refused `{:bad, :mode}`. A `now` row to a session
whose turn runs goes in as the `additionalContext` of that turn's next held `PostToolUse`
answer, by the `tool_context` transport. A `next_turn` row waits for the turn's end. Only a
message has a mode: a brief, a reply, a notice and an answer go at the turn's end. The app's or
the framework's own word (`Mailbox.notify/4`) goes at the turn's end unless its `mode:` is `now`.

- **Take.** `Intake` asks `Mailbox.tool_context/6` once the app's `post_tool_use` callback (a
  pass without one) answered a pass, a context or a replacement, never for a subagent's call (its
  body names `agent_id`) or an answer out of shape. `PostToolUse`, not `PreToolUse`: the call
  has run, so rows sent during a long call go in as it ends, and no permission decision stands
  beside the context. Claude Code reads a `PostToolUse` context on that call (F-201). It asks with
  the room the answer's own context leaves and an absolute `until`: the hold's stored deadline
  less 500 ms. `Mailbox` takes nothing once `until` has passed. Otherwise it takes a non-empty
  prefix, in id order, of the `now` rows open to that session, while no row to the agent is in
  flight or unknown, and marks them `sending`, `via` `tool_context`, in one write.
- **Fold** (F-950, `ToolContextFold`). A headless agent's `result` names only what went in as a line.
  So its rows that wake go into the fold of the running turn (`Stream.hook/4`) before the text is
  answered, and the turn's `result` is their reply. `Stream` reads the log to its end first, so the
  next `result` is that turn's. The caller's process does this, within what is left of `until`. When
  it fails, no text goes in. A quiet row asks for no reply and is not put in. With `tool_deadline:`
  at about 2 s or less the read has no time, and no `now` row goes into a headless turn by a hook.
- **Settle.** The plug's `written` settles the rows of one answer `delivered`, all in one write. Only
  an answer lost after that write loses its rows, which the model names as a loss, not a second send.
- **Put back.** Every end where `Intake` knows the answer was never handed to the plug puts
  them back `queued`: a release, the deadline, a drain, and an answer that comes with no hold.
  The next turn's transport then takes them as any row. A headless agent's rows come out of the fold
  first (`Stream.unhook/4`, `ToolContextOut`), or a turn they never went into would answer them. While
  `Stream` does not answer, they stay `sending`, then `unknown` at the bound below.
- **Unknown.** Where the write is not known, the rows are `unknown`, `via` `tool_context`:
  never queued again and never left `sending`. The plug ended after it was handed the answer
  (`attempt` `plug_gone`), or no hold settled them within `Mailbox`'s `tool_context_bound:`
  (10 s past the take by default, `attempt` `tool_context_bound`). The bound must exceed `Intake`'s
  `tool_deadline:`, so a hold that still holds the rows never meets it. It covers a take that
  `Mailbox` answered after `Intake` gave up on the call, and a restart of `Intake` alone, of
  `Mailbox` alone, or of both: a start of `Mailbox` keeps the rows it finds `sending`.
- **Marker settle.** An unknown `now` row is open and in flight: it blocks takes and marks to
  its agent. Each settle pass reads whether its turn ended (the process gone, the fold's turn
  ended, a waiter held, or the session file idle), then the session's transcript
  (`Transport.ToolContext`). Its `[delivery <uuid>]` mark in any line but a queue's `enqueue`
  settles it `delivered`. With no mark it is due again, first, once no write of it can still
  come: its turn ended (a held hook holds its turn, so no write comes after that end), or the
  tool context bound and then the take bound (the line's latency, not measured) passed since
  its take. A headless agent's row comes out of the fold before it is due again (`MarkerOut`, F-950);
  while `Stream` does not answer, it stays `unknown` and the next pass asks again.
  So a turn that never ends still gets the row at a later tool call (`WorkingGets`).

A turn that ends with no tool call leaves them `queued` as well, and an idle session gets a
`now` row as any row. For an interactive session the hook's post is the evidence that its turn runs.
For a headless one `Stream.hook/4` also checks that its fold has a running turn.

**Order is per sender and mode.** Rows from one sender in one mode go in the order they were
stored. A `now` row may go before its sender's queued rows, which is what it is for, and a
queued row stored before a `now` row may arrive after it. Between senders there is no order.
`Delivery.tla`'s `InOrder` holds per sender and mode.

The restart policy lives with the transport, as one module per transport in `Mailbox` beside
the one mark and settle, and `Delivery.tla` models each transport's policy as its own choice.
The common part (the row first, refused undoes, unknown keeps, a settle by evidence at a cue
and after a restart) is written once.

## Digests and wakes

Decided (F-737, `Digest.tla`). Every wake costs the agent a turn that reads its whole context
again. A main session was woken for each notice: a job's end, a delegate's report, a word that
a row went undelivered. So an agent is now woken at once only for a decision. Everything else
is news: it is held, and goes in as one line of a digest that names where its full text is read.
The units in "The digest's units" below build it. Until they land, "Delivery" describes what
runs.

### Urgent and news

Every row carries a **class**: a short word that says what it is (`class`, a letter, then up to
31 lowercase letters, digits or `_`). The framework names its own rows' classes, and an
embedding app names its own as data: `notify/4` takes `class:`, as the app's `on_end` does for
a job's end. At the store, `Mailbox.Digest.wake/3` reads the class against the addressee's
role and the config, and the row's `wake` becomes one of three values:

- `urgent`: delivered as every row is today ("Delivery"), by its mode.
- `news`: held for the digest. It never goes in with its own text.
- `quiet`: sent with `wake: false`, or of a class the config makes quiet for the role. Held as
  news is, but a digest of quiet rows alone never starts a turn ("The digest" below).

The decision is made once, at the store, so a restart or a config change never moves a stored
row. A role is the addressee's agent row's kind: `main` or `delegate`. A name with no agent row
yet takes the `default` list.

**Fixed classes** are urgent for every role, and no config can hold them:

| Class | Rows |
|---|---|
| `operator` | a message from the operator (`Grants.operator/1`) |
| `answer` | a person's answer to the agent's own ask; `Refusals`' word on the agent's own blocked call (`once:`, `deny:`); an agent's reply to a message the addressee sent with `reply: true` |
| `question` | a message sent with `reply: true`; a delegate's `prompt` notice (it waits on a person) |
| `work` | a delegate's brief, a word to go on (a resume's, a limit's), the app's word that starts work |

**Configured classes** are the rest. The config's `parts.mailbox.digest.urgent` maps a role to
the classes it adds to the fixed ones, or to `all`. The default is:

| Role | Urgent by default | Why |
|---|---|---|
| `main` | the fixed classes, `stall`, `wait`, `push`, `report` | the list the operator decided: a report is when the main lands the unit, so it wakes at once unless the app lists it as quiet |
| `delegate` and `default` | `all` | a delegate gets few rows, nearly all its parent's or its own waits |

The framework's other rows and their classes:

| Class | Rows |
|---|---|
| `stall` | the watchdog's stall (F-673); a delegate idle with no report (F-150); a notice that stands in a report's place: the open bound's, a gone process's, a second kill's |
| `wait` | the event of the agent's own `wait_for` |
| `push` | the word to push an ask to the operator's phone (kind `notify`, F-483) |
| `report` | a delegate's report |
| `reply` | an agent's reply to a message sent without `reply: true` |
| `message` | an agent's message sent without `reply: true` |
| `job` | a job's end (`job:<id>:ended`), unless the app's `on_end` names a class |
| `turn` | a delegate's turn of its own (`turn:<host>:<uuid>`) |
| `undelivered` | a row not delivered: the deliver bound, the wait bound, an addressee's end |
| `held` | a message held past `held_bound:` (F-503b) |
| `move` | `Mover`'s notices |
| `allow` | a rule added or removed (`allow:<rule_id>`) |
| `app` | the app's word with no class of its own |

A red landing is the app's class: its `on_end` names one, such as `landing_failed`, and its config
lists it for `main`. The framework never reads an app's class but to match it.

**Quiet classes.** The config's `parts.mailbox.digest.quiet` maps a role to the classes that
are quiet for it, as if each row were sent with `wake: false`. The default is none. A fixed
class, or a class the same role lists as urgent, is refused at the config's check: no config
holds a decision back for ever.

**A report told without a wake.** An app that lands a delegate's unit itself, once every proof
is met, needs no main turn for a green report. Its config lists `report` as quiet for `main`.
The report is then stored, written to its file and shown by `look`, as any row is, but it never
wakes the main: it rides as a line on the next carrier into it. The app decides when the main
wakes. It sends its own urgent row, such as `landing_failed`, and every quiet report rides
that row as a line. A notice that stands in a report's place is `stall`, so a failed delegate
still wakes the main.

**A reply-needed row and news.** `message/5` takes `reply: true` for a question: its class is
`question`, so it is urgent for every role, and the turn it goes in with answers it, as a waking
message is answered today (F-638). A row without it is news to a role that does not list its
class. A news row, and a quiet one, asks for no answer: no turn's reply is stored for it, as for
a quiet row today (`answered/4` refuses it, `:not_a_message`). `reply: true` with `wake: false`
is refused `{:bad, :reply}`: a question that never wakes would wait for its answer for ever.

### The digest

**When it is due.** A digest is due `period:` (900 s) after the oldest news row open to its
addressee was stored. The period runs from the row's store time, kept on the row, so a restart
keeps it (`Break_Digest_TimerInMemory`). `Mailbox` keeps one timer for the next news row to
reach its period, beside the take bound's and the deliver bound's.

**How it goes in.** A due digest is a row of its own: kind `digest`, from `framework`, class
`digest`, mode `now`, stored once under the key `digest:<agent>:<oldest row id>`. It is the
carrier, and each news and quiet row open to the addressee rides it (`via` `ride`, `at` its id),
settled by its carrier alone, as F-488's rides are.

- **A running turn** takes it at its next tool call, by the `tool_context` transport (F-458),
  or by the waiter's take into the running turn. Neither starts a turn. No transport that would
  start a new turn takes it while a turn runs: a `stream` write to a busy headless process is
  queued by Claude Code and starts a turn after the chain's end (`NoWakeWhileRunning`,
  `Break_Digest_WakeWhileRunning`).
- **An ended turn** takes it as any row, and that is a wake of its own.
- **An open chain** is a turn that ended with background work of the agent's own still running:
  `Sessions.Turn.file_state/1`'s `:background` for an interactive session, the `Stream` fold's
  open work for a headless one. That work will start the chain's next turn, which takes the
  digest at a tool call. So the digest waits for that turn, but no longer than `max_hold:`
  (1 800 s) from the oldest row's store. Past it, it wakes the ended turn (`ChainHeld`,
  `Break_Digest_WakeInChain`; `InBound`, `Break_Digest_NoMaxHold`). An urgent row still goes in
  at once (`Break_Digest_HoldInChain`).

**Every hand-on carries the digest.** Any row handed on to the addressee, an urgent one or a
tool call's, carries every news and quiet row open to it as digest lines, ahead of its own text
(F-638's "every row due rides one mark", with lines in place of texts). So a wake for a decision
also brings the news, and no news row is ever shown with its raw text (`NewsNeverRaw`,
`Break_Digest_RawRide`). A `call` carries none, as today. A digest row whose rows all rode an
earlier carrier is written `ended`, `attempt` `["empty"]`, and is never handed on: a digest
never wakes for nothing.

**A quiet row** rides any digest or urgent row as a line. A digest whose rows are all quiet is
still due at the period, but goes in only at a tool call or with another carrier: it never
starts a turn. So `wake: false` keeps its meaning, and F-591's quiet rows still reach a
delegate that takes turns of its own.

**The bound.** Every news row goes in within `max_hold:` of its store, counted in its
addressee's available time: a move under way, a usage limit, a seat not held, or no process
stops the count, as each already holds every row ("A held mailbox is never silent"). A running
turn that makes no tool call holds it until its end, as it holds a `now` row (`WorkingGets`).
The deliver bound still gives up on a row whose addressee has no process, and tells its sender.
`Digest.tla`'s `InBound` checks it, and `NoUrgentHeld` checks that no urgent row waits a tick.

**Mode and `wake: false`.** The mode says how an urgent row enters a running turn: `now` at its
next tool call, `next_turn` at its end. A news row's mode is stored and not read: it goes in its
digest. `wake: false` makes any row quiet, whatever its class, except `reply: true`.

| Row | Into a running turn | Into an ended turn | Into an open chain |
|---|---|---|---|
| urgent, `now` | its next tool call | at once, a wake | at once, a wake |
| urgent, `next_turn` | at the turn's end | at once, a wake | at once, a wake |
| news | its digest, at a tool call | its digest, at the period, a wake | its digest, at the chain's next turn or the max hold |
| quiet | its digest, at a tool call | with the next carrier | with the next carrier |

### A digest's text

The text is written by code from the rows' columns (`Mailbox.Digest.render/3`, pure), never by
an agent, and never quotes a row's text. One header line, then one line per subject:

```
From framework (digest): 6 rows since 10:02 UTC. Full texts: `/srv/caf/home/due/app-main/`.
- app-fix (delegate): finished · report, message · 41.md 43.md
- F-12 (unit): job ended failed · job · 44.md
- framework: undelivered · 3 undelivered · 45.md 46.md 47.md
```

- **The subject** is the row's `ref` (a unit or record key), else its `about` (the agent a
  notice is about, a new `notify/4` option), else its sender.
- **The state** is the newest row's `state` (a short word its sender's code wrote, at most 32
  bytes: `finished`, `job ended failed`), else its class.
- **What changed** is the rows' classes, each once, with a count when more than one.
- **The pointer** names each row's file, `<row id>.md`, in the agent's due directory
  (`Sessions.due_dir/2`). `Mailbox` writes each news row's whole text, framed as a delivery is,
  there before the digest's mark. Every start, interactive or headless, passes that directory
  by `--add-dir`, so reading a file never asks permission.

The text is at most `bytes:` (2 000 bytes, about 500 tokens, set low and not measured). Subjects
go oldest first. Past the bound, the last line is `- … <n> more subjects in <path>`, a file of
the whole digest's lines in the due directory. So every row's pointer is in the digest or in
that file, and the bound holds whatever comes. A digest line carries no `[delivery <uuid>]`
mark: the rows settle by their carrier, and only the carrier's mark ends the text.

### Ends, moves and compactions

- **An end** treats a news row as any queued row to that addressee. A stranded row is answered
  to its sender as not delivered, with why, and written `ended` (F-556). A report to a main
  session waits for its next process ("Main sessions"). The deliver bound still applies
  (`NoneLost`, `Break_Digest_EndSilent`).
- **A move.** `Mailbox` marks no row while a move is under way, a digest included. The period
  and the max hold do not count the move's time, and the digest goes to the new process.
- **A compaction** changes no digest row. A digest that went in before it may be summarized away, but
  its rows' files stay in the due directory, so each pointer still reads.
- **A digest in flight** settles as any carrier: delivered, due again, or `unknown` with its
  rides. One hand-on is in flight per addressee, so no row goes in two digests
  (`DeliveredOnce`, `Break_Digest_PickSending`). The settle delivers the rows its hand-on
  marked, never every row open to the addressee: a row stored during the hand-on waits for the
  next digest (`NoneLost`, `Break_Digest_SettleByAddressee`).

### Views, the cost table and the config

- **Views.** `Mailbox.held/2` names a news row's hold as `{:digest, due_at}`. It is not stuck,
  so `held_bound:` tells its sender nothing. `look` shows news rows as `pending` with `wake`
  `news` and the digest's due time. A digest's widget is `delivery.digest`.
- **The cost table.** A digest's turn begins with the digest row's `[delivery <uuid>]` mark, so
  `TurnCosts` reads its cause as a message of kind `digest`. F-736's wake-cause kinds give it
  its own kind, `digest`. A wake by an urgent row that carried the digest counts under that
  row's class. A digest that went in at a tool call starts no turn, so it has no cause: its
  bytes are in that turn's input.
- **The config.** `parts.mailbox.digest`: `period` (900 s, at least 60), `max_hold` (1 800 s,
  at least `period`), `bytes` (2 000, from 500 to the typed paste's 8 000), `urgent` (role to
  classes or `all`) and `quiet` (role to classes). Any other value is refused at the config's
  check. `period: nil` turns
  digests off: every row is `urgent` or `quiet`, as before F-737.

### Where it lives

In `Mailbox`, with one new pure module, `Mailbox.Digest`: `wake/3`, `due/3` (the period and
the max hold from store times) and `render/3`. A row's hold is its `wake` and its store time,
and the digest is one more carrier of the one mark and settle. A new part would keep a second
delivery state beside the row, which "Delivery" rules out, and would need its own guard against
`Mailbox`'s one hand-on in flight. No new process starts.

### The digest's units

Each unit is under 500 changed lines, apart from fixtures, and runs `bin/check-model Digest`
and `bin/check-model Delivery`.

1. **A class on every row.** `messages` gains `class`, `about` and `state`. `message/5` takes
   `reply:`; `notify/4` takes `class:`, `about:` and `state:`, each checked. `Mailbox.Digest`
   with `wake/3`, and the config's `parts.mailbox.digest` with `urgent` and `quiet`, checked,
   with `period: nil` the default. A class the config makes quiet is stored `wake` 0 at once,
   as a `wake: false` row is today, so once unit 2 names the report's class, an app can let a
   report in without a wake. Nothing else is held yet: every other row is stored with its
   class and delivered as before.
2. **Every sender names its class.** Each `notify/4` caller (`Delegates`, `Mains`, `Mover`,
   `Refusals`, `Prompts`, `MCP`'s later answers, the job end) passes its class from the tables
   above, with `about:` and `state:` where it knows them. The MCP `message` tool takes `reply`.
   A test per class.
3. **The digest's text and the due files.** `Mailbox.Digest.render/3`, with property tests on
   the byte bound and on every row's pointer being in the text or the overflow file. `Mailbox`
   writes a news row's file at its mark. `Sessions` passes the due directory to a headless
   start too.
4. **News rides as lines.** `wake` becomes `urgent`, `news` or `quiet` at the store. A carrier
   carries news and quiet rows as digest lines, not texts, and a news row asks no answer.
   `held/2` names `{:digest, due_at}`, and `held_bound:` skips news. Still no digest row: news
   waits for an urgent carrier, as a quiet row does today.
5. **The digest row.** `Mailbox.Digest.due/3` and the timer; the digest row, its key, its `now`
   mode and its rides; no waking transport while a turn runs; the open chain's hold and the max
   hold; the empty digest ended. Contract tests with the stand-in: a running turn, an ended
   turn, an open chain past the max hold, a restart between the store and the mark. The
   default `period` becomes 900.
6. **Views and the cost.** `look` and `pending` show `wake` and the digest's due time; the
   `delivery.digest` widget; `TurnCosts` gives the cause kind `digest`, with F-736's kinds.
   The example app names its landing class and lists it for `main`.

Units 2 and 3 need unit 1 and change no delivery. Unit 4 needs unit 2, unit 5 needs units 3
and 4, and unit 6 comes last.

## Intake

Claude Code posts each hook event once and never retries it, and a post that fails loses that
event (Claude Code 2.1.322; sources in `docs/build-notes/F-24.md`). `Intake.tla` models this
section.

- **Transport.** Each account's settings name an `http` hook for each event the framework
  reads: SessionEnd, Stop, StopFailure, SubagentStart, SubagentStop, Notification,
  UserPromptSubmit, PermissionRequest, PermissionDenied and ConfigChange (F-384: a session's
  read-back of a settings file it watches, recorded only, with its `source` and `file_path`;
  `Intake.Table.config_changes/6` reads a session's posts since a time, at most 200; each post
  is a row of its own, keyed by its body and the time it was received, since two changes of one
  file in one turn post the same body: `Intake.tla`'s `Changes` and `EachChangeRow`, F-385). Claude
  Code 2.1.322 runs no `http` hook on `SessionStart` (or `Setup`): it skips it and logs "HTTP hooks are not supported for
  SessionStart" (F-236), so the framework writes none, and a start is known by its session file. Each hook posts to
  `http://127.0.0.1:<port>/hooks/<account>` on the framework's node, with the home's secret
  (kept per home, so it outlives a restart) in a header, and sets its own `timeout`. No program
  on the host takes part, so a held hook is one open request. PreToolUse and PostToolUse are
  written only when the app gives `Intake` a callback for them, and are not stored as they come:
  they carry every tool input and output, and `Transcripts` reads those. `PostToolUse` and
  `PostToolUseFailure` are always written (F-253), and their rows keep only `tool_name`,
  `tool_use_id`, `duration_ms` (the call's own time), the `agent_id` of a subagent's call, and
  the background command the call started (`background`, F-888: its task, kind, command and
  output file). They are kept `tool_rows_keep:` (7 days) and then pruned by the prune's rules ("Pruned", F-351); an older call shows `duration_ms` nil. A main session's waiter is the one `command` hook: it
  posts to `/hooks/<account>/waiter` ("Delivery into a main session").
- **One hold, seven kinds** (F-115, R5; `denied` F-490d). A hook that waits is a hold: a key, a deadline under
  the hook's `timeout`, a named decider, exactly one response, a late answer dropped, and a
  settle when the holder or its connection dies (`lost` or `unknown` for a hold with a row,
  nothing for the others). `Intake` keeps one structure of holds, one `:DOWN` lookup and one
  drop; each kind names only its decider, its deadline and its response's encoder:

  | Kind | Hook | Decider | Deadline | Row |
  |---|---|---|---|---|
  | `permission` | `PermissionRequest` | a person, or an agent's or the operator's `answer` | 570 s of 600 s | yes |
  | `denied` | `PermissionDenied`, the auto mode classifier's denial | the operator, through `Refusals.decide_held/6`; the agent's parent may deny it (F-567); `Refusals` denies one only a deny can answer (F-665) | 570 s of 600 s, the same `deadline`; the empty body lets the denial stand | yes |
  | `tool` | `PreToolUse` | the app's callback | 5 s of 10 s | yes |
| `post_tool` | `PostToolUse` | the app's callback (F-197) | 5 s of 10 s, the same `tool_deadline` | yes |
  | `start` | `SessionStart`, a command hook | the app's callback (F-236) | 5 s of 10 s, the same `tool_deadline` | yes |
  | `stop` | `Stop` | the app's callback (item 14), a pause's word, or a person at the cap | 570 s of 600 s | yes |
  | `waiter` | the `asyncRewake` Stop hook | `Mailbox`'s due row, by `deliver` | 7,080 s of 7,200 s, with a heartbeat every 5 s | the delivery's, in `Mailbox` |

  `Hold.tla` models the hold once, and `Intake.tla` instances it per kind (R4).
- **A held `PreToolUse`** (F-111). `Intake` asks the app's callback, in a process of its own,
  with a deadline of 5 s under the hook's 10 s timeout, and gives exactly one response: the
  decision (`hookSpecificOutput.permissionDecision` `allow`, `deny` or `ask`, with
  `permissionDecisionReason` beside a deny), or an empty body for a pass, a crash or the
  deadline, so Claude Code goes on as without the hook. A later decision is dropped. Its row,
  keyed by `session_id` and `tool_use_id`, is written "held" when the request is held, as a
  permission's is (F-119's new-3, F-121); a decision moves it "deciding", with the actor `app`,
  before the response, then "answered"; a pass leaves it "passed" and the deadline "expired".
  Its `data`, the tool's input, stays empty until a decision is taken, since `Transcripts`
  holds the input (F-121's new-4).
  A second post of the key answers the row's decision, or an empty body.
  An allow once's grant (F-660, "A blocked call") answers before the app's: where the app's
  callback passes, allows or asks a call whose session, agent, tool and whole input match an
  unasked grant, the hook answers `ask`, actor `once`, and binds the grant to the call's
  `tool_use_id`. That call's `PermissionRequest` is answered `allow`, actor `once`, and the
  grant is spent. A deny or a correction from the app wins, and the grant stays until its
  deadline (F-691: counted from the message's delivery).
- **A held `PostToolUse`** (F-197). With the app's `post_tool_use` callback, the post is a hold
  of its own kind, asked as a `PreToolUse` is, under the same `tool_deadline` and 10 s timeout.
  The call has already run; the answer changes what the model reads of it. `{:replace,
  response}`, `response` a map of the tool's own response shape (the event's `tool_response`),
  goes out as `hookSpecificOutput.updatedToolOutput`. `:pass`, any other value, a crash and
  the deadline are an empty body, and the output stays as the tool gave it; a replacement that
  is not a map, or not JSON, is a pass whose row names it (`["bad_answer", "replace"]`). The
  row is the hold's, as a `PreToolUse`'s: "answered" with the actor `app`, the response it
  sent and, as `data`, the tool's name and `tool_use_id` (never the output, which
  `Transcripts` has); "passed" for a pass; "expired" at the deadline. Measured on Claude Code
  2.1.322, headless, a `Bash` call of `echo ORIGINAL-OUTPUT` and a prompt asking the model to
  quote what it read:

  | hook | answer | the model read |
  |---|---|---|
  | command | `updatedToolOutput` as a string | the original: ignored |
  | command | `updatedToolOutput` as an object of the tool's response shape (`stdout`, `stderr`, `interrupted`, `isImage`) | the replacement |
  | `http` | the same object, as the body | the replacement |
  | `http`, `timeout` 5 | the same object, after 12 s | the original; the turn went on at about 5 s |

  Not measured: `updatedMCPToolOutput`, an MCP tool's output, and an `Edit`'s. F-201 added
  `{:context, text}`, sent as `hookSpecificOutput.additionalContext` under `PreToolUse`'s bound
  of 10,000 characters, so a note goes on the call it is about; `{:replace, response, context:
  text}` sends both. Measured by the main session on 2.1.322, headless, a `Bash` call and the
  model asked to quote any note with the result: from a command hook and from an `http` hook
  alike the model read the text on that call, shown as "PostToolUse:Bash hook additional
  context: <text>", and the tool's result was unchanged. Without the callback or
  `tool_context:` a `PostToolUse` post is answered at once and kept as a row, not held (F-253).
  `Intake.tla`'s `HT` models both tool kinds.

  With the app's `tool_context:` map (F-458), `take` and `settle`, every `PostToolUse` is held,
  and the same process takes the `now` rows open to the session after the callback, while 500 ms
  of the deadline are left, and adds their text to the answer's `additionalContext`, a blank
  line after its own; a pass becomes a context, the output unchanged. A subagent's call and an
  answer out of shape carry none. The hold keeps the ids it took: `written` settles them
  `:delivered`, a plug that ends after it was handed the answer `:unknown`, and every end
  before that `:put_back`. An `Intake` that comes to the answer past the hold's deadline puts
  back too. With `waits?` in the map (F-937, a node), a call is held only while it answers true.
  A take that raises or does not answer `{:ok, _}` is the row's
  `problem`, `["tool_context", …]`, and the answer goes without rows.
- **A held `SessionStart`** (F-236). With the app's `session_start` callback, each account's
  settings have a `command` `SessionStart` hook (`Intake.start_hook/4`), the waiter's shape:
  `sh -c` around `curl`, the secret read from its file onto file descriptor 3, a `timeout` of
  10 s; a file it cannot read prints nothing and exits 0, as a failed post does. It posts the
  hook's input to `/hooks/<account>` and prints the response on stdout; it always exits 0.
  `Intake` holds the start as a `PostToolUse` is held, under the same `tool_deadline`, and the
  callback gets the agent, account, session, `cwd` and `source` (`startup`, `resume`, `clear`
  or `compact`). `{:context, text}` goes out as `hookSpecificOutput.additionalContext`, under
  `PreToolUse`'s bound of 10,000 characters; `:pass`, any other value, a crash and the deadline
  are an empty body, which prints nothing. A session starts again at each resume, clear and
  compact under one session id, so each start is a hold of its own key. Without the callback
  there is no `SessionStart` hook. Measured by the main session on Claude Code 2.1.322, a
  command hook whose context named a code word: headless (`-p`) and in an interactive start in
  a trusted folder the model answered the code word; in an interactive first start that showed
  the trust dialog it did not. A session whose start waited on the trust dialog starts without
  the context. `Intake.tla`'s `HT` models this hold too: a post, a callback's answer or a pass,
  one response.
- **A held `Stop`** (F-157, decision 10). With the app's `stop:` callback, the `Stop` hook
  waits 600 s and each turn's end is a hold whose row is written "held". The callback gets the
  agent, its project, the session, its count of blocks and the hook's input, and answers
  `:pass` (the turn ends) or `{:block, reason}` (`{"decision": "block", "reason": …}`: the
  agent goes on). Claude Code 2.1.322 honors 8 blocks in a row with no tool call between and
  overrides the 9th (measured, F-157), so `Intake` keeps each session's count in its table
  (`intake_stops`), written before a block goes out and reset by a `PostToolUse` post, which
  the `Stop` hold's settings add, and by a `Stop` it passes (at its deadline too): the turn
  ends, and Claude Code gives the next turn, a person's typed input or a wake, the full 8 again
  (measured on 2.1.322, F-171; `Intake.tla`'s `NewTurn`). It may count more than Claude Code
  while a turn runs, never fewer: a post lost while the framework is down, or a turn that
  ended while it was down, leave it high. The 8th block in a row is not sent: the row waits on a person
  (its `prompt` is `stop_cap`), whose `:go_on` is that block and whose `:end` lets the turn
  end; past it the hold passes at once, its actor `capped`. A pause per agent or per project
  (`intake_pauses`, set by the app or the operator, a pause per agent before one per project)
  holds each `Stop` until it is lifted, when the callback is asked, or answers it with the
  pause's own word, counted as the callback's is. At the deadline, a pass. A crash of the
  callback is a pass. `Intake.tla`'s `HS` models it, and `Prompt.tla` the `stop_cap` prompt.
- **Stored, then acknowledged.** `Intake` writes the event's row, then answers 200 with an empty
  body. A row is keyed by Claude Code's own ids where the event has them (`session_id` with
  `tool_use_id`, `prompt_id` or the start's `source`), and a second post of one key writes no
  second row. A part that reads rows moves its own row forward once, as `Delegates` does.
- **Duplicates.** Stop, Notification and SessionEnd carry no id of their own, so two identical
  posts read as two rows. No part counts those rows; each moves its own state forward once, so a
  duplicate is harmless.
- **Lost events.** A post while the framework is down is refused and lost. Each event a part
  needs has a reader that stands in: a Stop by the transcript's last reply, a SessionEnd by the
  pid, a start by the session file, which is the only reader of a start (no `http` hook posts
  one, F-236).
- **A held `PermissionRequest`.** `Intake` writes its row "held", with the request's id, and
  keeps the request open. `answer(agent, request, label)` names that id. The row says
  "deciding" before the decision goes out as the response (`hookSpecificOutput.decision`:
  `{"behavior": "allow"}`, with `updatedPermissions` for "don't ask again", or `{"behavior":
  "deny", "message": …}`), then "answered". An answer to a row that is not "held" is refused. It
  never goes to another dialog of the agent, and never becomes typed keys.
- **Its deadline.** The hook's `timeout` is 600 s, and `Intake` answers an empty body, no
  decision, at 570 s and marks the row "expired". The dialog stays on the screen for a person.
  So no answer goes to a request Claude Code no longer reads.
- **A restart.** The open requests end with the node. Claude Code reads an error, and the dialog
  stays for a person. After the restart a row still "held" is "lost": its holder ended before it
  wrote the row's end. One "deciding" is "unknown": its answer may or may not have gone out. A
  view shows both. "Lost" does not say that no answer went out. When `Intake` alone ends, a
  `PreToolUse` deny its callback gave in time still goes out from the plug, which kept it (F-851,
  `HoldBusy.tla`'s `Lose`), and so may an owed deny sent at its deadline. A dialog whose hold is
  lost is answered by a person, on the screen or through Remote Control.
- **A stop drains first** (F-335, `Hold.tla`'s `Drains`). The tree's `Intake.Drain` starts right
  after the hooks' listener, so `rest_for_one` stops it first, and its `terminate` calls
  `Intake.drain/2`: each held request gets a pass, the empty body a deadline gives, and its row
  says "passed" once the plug has written it; a request whose plug is gone settles "lost" at
  once. A waiter is passed. A hold that comes while the drain runs is passed as it comes. The
  drain waits at most its `timeout` (the config's `intake_drain`, 2 s); a pass not written by
  then is "lost". The listener then has no held request open and stops at once. A crash has no
  drain: its rows settle at the next start, as above. A tool call's post that waits for a busy
  store (F-805) has no hold yet, so the drain does not reach it: it ends when the listener
  stops, and Claude Code reads the closed connection as a failed hook, so the call goes on
  unjudged, as at its bound.
- **Pruned** (F-341, `Prune.tla`). On a timer of its own process, every `prune_every` (a
  minute), `Intake` deletes at most `prune_batch` (200) rows, oldest first, and cues their ids,
  so the `Tracker` reads them absent and drops them. A row goes only when it is older than
  its kept span (`prune_keep`, a week; a post-tool row's is `tool_rows_keep`, a week), its
  hold is settled or it was never held, it is no hold a metric reads (`holds/2`: no fact is
  pruned, "Metrics and healing"), its id is at or before the place of every reader of its
  event, and a later row of its session is there by id and by time, so each session's newest
  row stays for the fixes' offsets, `HooksSilent` and the tree. The post-tool rows go by this
  one rule and cue (F-351); no other delete takes a row. A reader that keeps a place stores
  it with `Intake.place/5` (`intake_places`) once the facts before it are recorded, and starts
  from it after a restart: `Interventions` is the one (`UserPromptSubmit`). A place not
  written for `place_stale` (twice the longer kept span) is stale: it no longer holds the
  prune, its row stays, and `Intake` logs one warning naming the reader each time it goes
  stale (F-351, `Prune.tla`'s `Stop`). A reader that keeps a place gives it again on its own
  timer, moved or not, at least each half bound (`Interventions`' `place_every`, a day), so a
  live reader's place never goes stale (`Prune.tla`'s `Refresh` and `Tick`), and a place goes
  stale only once its reader has been gone for the bound less that interval.
- **A person first.** Claude Code shows the dialog while the hook runs, the first answer closes
  it, and a person's answer does not end the hook. An answer the hook carries after that is
  dropped. So `answer` returns `{:ok, :sent}`, and whether the dialog took it is read later: the
  tool ran, or the transcript shows the refusal.
- The hooks keep `onFailure` at "continue": a framework that is down never refuses a tool call.
  SessionEnd hooks share a budget of 1.5 s unless a hook's own `timeout` raises it, so that hook
  sets 10 s.

## Records

Decided by the operator (F-429): the framework keeps **records** that agents and the operator
create and link, so a request asked in any chat is a record the moment it is asked, and a chat
that is compacted can no longer lose it; and so the app can draw features, their stories,
knowledge and proofs. `Records.tla` models this section, before its code.

- **Kinds and keys.** Four kinds: a feature, a knowledge article, a proof and a release. Each
  kind has one sequence of numbers for the whole instance, and a key is the kind's word and its
  number: `FEAT-n`, `KB-n`, `PRF-n`, `REL-n`. A key is never handed out twice: a delete leaves
  the record as a tombstone (`deleted_at`), the sequence only grows, and the next number is read
  in the transaction that writes the record (`KeysUnique`; `Break_Records_ReuseKey` takes the
  lowest number no live record holds and fails it).
- **A project's prefix is a field, not part of the key** (decided, F-429). A record may carry
  its project, and a project its prefix (`CAT`, say). The key stays `FEAT-12`, and `CAT-FEAT-12`
  is a written form of it, which resolves only while FEAT-12's project has the prefix `CAT`.
  Why: a key then means one record in every chat, and main sessions of different projects
  message each other; a record moved to another project keeps its key, so no link or alias
  breaks; and keys stay short. A sequence per project would make `[[FEAT-12]]` ambiguous across
  projects. The app shows the prefixed form where a record has a project.
- **Aliases.** An imported key of any other form is an alias: one row that names one record, a
  tombstone or not, and a second import of the alias for another record is refused
  `{:refused, {:alias_taken, key}}` (`KeysUnique`; `Break_Records_AliasTaken`). A lookup takes a
  key, a prefixed key or an alias, and answers the record and which form matched.
- **A feature's key words and type** (F-578). An embedding app keeps its work items as
  features, named by its own word and typed. The config's `parts: %{records: %{…}}` gives,
  per instance (`Records.Keys`): `key_word`, the word shown for the feature kind ("FEAT" by
  default); `aliases`, more words that name it (`["WORK"]`); `types`, the feature types (none
  by default); and `type_required` (false by default). `FEAT` always names the feature kind
  too, so `FEAT-12`, `WORK-12` and `CAT-WORK-12` are one record, every key-taking call takes
  each, and answers show the key word. A word is never dropped while the instance runs, so a key
  that resolved once resolves again (`KeyResolvesForever`; `Break_Records_DropAlias`), and a
  word key is never an alias. No record is renumbered. A feature's `type` is in the set or
  none (`TypeInSet`; `Break_Records_TypeOutside`): a create outside it is refused `{:bad,
  :type}`, and with `type_required` a create by a caller without one `{:missing, :type}`
  (`TypedWhenRequired`). An update (`move` with `type`) sets or changes it, a history row
  `typed`; `list` filters by it. A record made before types existed has none and stays valid,
  and so does a request the part files itself, which names no type.
- **A feature** has a title, a key and a status. The transition table, the one place the
  statuses are listed:

  | From | To, by an event | To, by hand only |
  |---|---|---|
  | `triage` | `research` (a research delegate starts), `development` (a builder starts) | `blocked`, `dropped` |
  | `research` | `development` | `triage`, `blocked`, `dropped` |
  | `development` | `review` (a reviewer starts), `test` (a proof is linked) | `research`, `blocked`, `dropped` |
  | `review` | `test`, `development` (a builder starts again) | `blocked`, `dropped` |
  | `test` | `landing` (the lander's gates run), `development` | `blocked`, `dropped` |
  | `landing` | `landed` (the merge), `development` | `blocked`, `dropped` |
  | `blocked` | none | the status it was blocked from, `dropped` |
  | `dropped` | none | `triage` |
  | `landed` | none | none |

  A move by hand may also take any edge an event takes. `landed` is final (decided, F-429): a
  release that contains a feature never contains one open again, and work after a landing is a
  new feature linked `split_from` or `relates` to it. `dropped` is left only by hand, to
  `triage`, so a request asked again keeps its one key. `blocked` and `dropped` are reached from
  every status but `landed`, which the brief's "from any status" leaves open (F-429's
  findings). Each move is a row of the records' history (`Store`'s `<table>_facts`, "The
  boxes"), with the mover (`event`, `operator`, `main` or `records`) and a reason that is never
  empty (`StatusMovesLegal`, an action property; Breaks `Jump` and `NoReason`).
- **An app's own table** (decided by the operator, 2026-12-10, F-558). The table above is the
  default, caf's feature table. "`landed` is final" is that table's rule, not a rule for every
  app: an embedding app may give its own table, with no final state, and reopen a done item.
  The rest holds for every table: one store, keys never reused, aliases, typed links, the
  cycle check in the write, and a history row for every move with its mover and a reason.
  `Records.tla` takes the table as constants, so `StatusMovesLegal`, `KeysUnique`,
  `ContainsAcyclic` and `NoLostLink` read no state by name; `Records_AppTable` checks the
  app's table below, and `FinalStays` that no final state is left. The config's
  `parts: %{records: %{table: …, guards: …}}`:
  - **`table`**: `states`, `finals` (possibly none), `create` (the state a create writes),
    `edges` as `{from, to, :event | :hand}`, and `events` (the state a start's role, or a
    proof linked `proves`, moves a feature to; an event its table does not name moves
    nothing). An edge `{state, :left, :hand}` goes back to the state the feature left, so a
    move into `state` keeps it (`blocked_from`). `Records.Status.new/1` checks it at the
    start: an unknown state, an edge out of a final state, or a create state not in the table
    is refused `{:bad, …}`, and the part does not start. No table is caf's table, unchanged.
  - **`guards`**: `{module, opts}`. `module.guard(record, move, links, opts)` is called in
    every status move's write, in its transaction, with `move` as `%{from, to, mover, by,
    reason}` and every link of the record as `get` gives them. It answers `:ok` or
    `{:refused, reason}`, and a refusal is the move's answer: nothing is written. An event's
    move the guard refuses is kept `event_not_moved` with the refusal in its reason. A guard
    checked before the write is not enough: a child linked between the check and the write
    closes the parent with an open child (`GuardsHeld`; `Break_Records_GuardAtAsk`).
  - `Records.moves/3` names the states a feature may move to now by the table; the guards are
    read only by the move.

  The app's table: `backlog`, `active`, `blocked`, `done` and `dropped`, none final, created
  in `backlog`. A builder's start moves `backlog → active` (its guard asks for a priority;
  "someday" is a priority value). The app's own call moves an item to `blocked` when it opens
  a `blocks` link to it from an open item, keeping the state it left, and back to that state
  once every blocker is closed: caf moves nothing on a link by itself. `done` needs the type's
  evidence and every child closed, and a drop every child closed (guards). A reopen moves
  `done` or `dropped` back to `backlog`, refused while anything still runs on the item or
  while its parent is closed (guards).
- **Links** are typed and directed, from a fixed set: `contains`, `proves`, `relates`,
  `blocks`, `supersedes`, `split_from`. Any kind links to any kind, its own included, and no
  link is required. A link to the same pair and type twice is one link. The one writer checks a
  link in the transaction that writes it: both ends there and not deleted, and, for `contains`
  and `blocks` (F-558), no cycle with the links of its type written (`ContainsAcyclic`,
  `BlocksAcyclic`): nothing contains or blocks itself, however indirectly. A check before the
  write is not enough: two calls that each close half of a cycle both pass it
  (`Break_Records_CheckAtAsk`). A refused link answers `{:refused, {:cycle,
  path}}`, the path as keys.
- **A deleted record keeps its links** (`NoLostLink`; `Break_Records_DropLinks`). A link whose
  end is a tombstone reads broken, with the tombstone's key and its last title, until someone
  unlinks it; nothing removes it silently. Delete is the operator's, through the app; an agent
  does not delete.
- **A request is kept** (`RequestKept`, `RequestEventuallyKept`). A person's typed input in an
  interactive session (a main session, an interactive delegate) is marked with a feature in the
  turn it opens: the agent creates one, or names one that is there, through the verb, which
  marks the session's newest unmarked typed input, or marks that input `no_request` (the agent
  judges; typed input that asks nothing, such as a thanks). The turn's held `Stop` reads the mark:
  unmarked, it blocks once with the reason "record the request"; any pass on unmarked typed input
  (the second Stop, the hold's deadline, a crash of the callback) first writes a `triage`
  feature titled from the input's first line, mover `records`, reason `unrecorded_request`,
  marks the input with it, and then passes (row first). A turn that ends while the framework
  is down has no hold: the part's start reads each interactive session's typed input since its place
  (`Intake`'s `UserPromptSubmit` rows, and the transcript for a post that was lost) and writes
  the same feature for each one unmarked. A message, a brief or a report the framework hands an
  agent is not typed input. `Break_Records_NoRecord` passes the Stop unmarked and fails
  `RequestKept`; `Break_Records_NoSweep` has no sweep and fails `RequestEventuallyKept`.
- **Every write leaves a fact** (F-883). The history has one row for a create, a move, a priority
  or type change, an edit, a link, an unlink, an alias and a delete, with who and when; a call
  that finds it already so (`{:ok, :already}`, `{:ok, :gone}`) writes nothing and leaves none.
  `Records.edit/4` changes a title or a body, by the operator or a main session, and its fact
  `edited` keeps the whole text from before. A link's one fact is of the record it goes from,
  names the other, keeps both projects as they were, and is in the history of both. A body
  given to a create or an edit has at most 262,144 bytes, else `{:too_long, :body, 262144}`, since
  an edit writes the old one and the new one under the shared file's write lock. A longer one
  stored before still reads, and its title is still edited. A reader of the history passes over a fact whose word it does not know.
- **What changed since** (F-883, `RecordPlans.tla`). `Records.changes/3` gives a project's facts
  past one id, oldest first, a page at a time; the project is a name, nil for none, or `:all`. A
  link between two projects belongs to both. `list`, `search` and `get` answer `seen`, the newest
  fact's id at that read, over every project. A reader that passes it as `since:` misses nothing
  written after its read and reads nothing twice.
- **A container's members have an order** (F-883, `RecordPlans.tla`): `list` of what a record
  `contains`, and `get`, show it. `link/6` puts a new member `before:` another or `last: true`;
  with neither it takes the last position that contradicts no `blocks` link. `place/5` moves a
  member, by the operator or a main session, and leaves one fact, `placed`. Of two live members
  the one that blocks stands first (`OrderKeepsBlocks`): a link or a place that would break that
  is refused `block_order` with the pairs, in every live container that holds both. An older
  file's members get their order at the first open, as they were listed (priority, kind, number),
  but a blocker before what it blocks (`Break_RecordPlans_SealAsListed`). That leaves no fact.
- **A place the operator set holds** (F-883, `OperatorOrder`). It is one the operator gave with
  `place/5`, also where the member stood already, or with a link that names a position; `list`
  shows it as `placed_by: "operator"`. No other caller moves or unlinks that member, or moves
  another across it: refused `{:operator_placed, keys}`. A member another caller unlinks beside it
  leaves its place in `record_slots`, which no answer shows, and a link back starts from there
  (`Break_RecordPlans_UnlinkForgets`). The operator gives a place up with `release: true`, one
  fact, `released`. The slots go with the container's last such place. A `blocks` link holds
  against the operator too, and a refused `block_order` names in `placed` whom the operator placed.
- **A plan is all or none** (F-883, `RecordPlans.tla`). `Records.plan/3` writes several creates,
  edits, moves, links, unlinks and places in one transaction, by the operator or a main session,
  each step with a reason and checked as its single act on what the steps before it wrote. The
  first step refused undoes them all (`AllOrNone`). The plan names the project its caller read and
  the `seen` of that read: a step on another project's record is refused, and so is a plan when
  what a step changes has a newer fact, `{:changed, …}` with every such part (`NoLostUpdate`). It
  carries a key of the caller's own, kept in `record_plans` with its answer, so the same plan sent
  again after an unknown answer writes nothing and answers the same (`PlanOnce`). It has at most
  50 steps, and its bodies at most 1,048,576 bytes together, as it holds the shared file's write
  lock throughout; both are checked before the lock is taken.
- **Moves by events** (F-431). The part reads the `Ledger`'s facts by their cues, as any reader
  does, and moves a feature only when the fact names it: a delegate started whose agent row's
  `meta` names the feature (`feature`, a key) and its role (`role`: `research`, `builder` or
  `reviewer`; `builder` means any delegate that builds the feature),
  which the app's start gives (decided, F-431's new-1); and a proof record linked
  `proves` to it. A start without both keys moves nothing. Never by a branch's name or a
  brief's text (Principle 6). The moves to `landing` and to `landed` stay by hand (`records(act:
  move)`) until `Stacks` announces a branch's landing and its merge (decided, F-431's new-2 and
  new-3): no part names the branch of a landing or a merge today. An event moves only along
  its edge from the status it reads; from any other status it moves nothing, and the part
  records a fact `event_not_moved` with the event and the status, so a feature blocked or
  dropped is never moved on by its work.
- **Who writes.** One process per instance writes every records table, so each write is one
  transaction and the cycle check, the next number and the alias check read what is written.
  Every write cues the topic `records`.

**The part to come** (F-430): `caf_records`, an app on `caf_store` and the `Ledger`, with the
tables `records` (kind, number, project, title, body, status, `blocked_from`, `deleted_at`, who
created it), `records_facts` (its history), `record_links` (from, to, type, who, when; unique on
the three), `record_aliases` (unique on the alias) and `record_marks` (a prompt's key, the
record or `no_request`). It is no eighth box: the library ships it as an extension
(`CodingAgentFramework.Records.Extension`, "Extensions"), one verb with its acts as an option,
which the app registers and scopes as any other, and whose part the app's supervisor starts. The
verb `records(act:, …)`:

| Act | Does |
|---|---|
| `create` | a record of a kind, with a title and, for an article or a proof, a body; for a feature, `asked: true` marks the session's newest unmarked typed input |
| `get` | one record by key, prefixed key or alias, with its links |
| `list` | records by kind, status, project, or link (`linked: {key, type, direction}`) |
| `link`, `unlink` | a typed link, by keys; a `contains` link `before` a member or `last` |
| `move` | a feature's status by hand, with a reason; refused off the table, naming the moves it allows |
| `search` | keys and titles whose title or body match |
| `mark` | the caller's newest open request as filed: to a feature (`key`), or `none` with a reason (F-430b) |
| `edit` | a record's title, body or both (F-883) |
| `place` | a `member` of a `container` `before` another, or `last` (F-883) |
| `changes` | a project's facts past `after`, a line each, at most 50 a page (F-883) |
| `plan` | several steps, all or none, each with its act's fields and a reason (F-883) |

The app reads the same functions through `Records`, and alone deletes and imports; a delete is
the operator's, and any other caller is refused `:operator_only` (F-883).

**The verb's caller** is who the endpoint says, so an agent's `place` or `plan` is never the
operator's: a `by` or a `role` in a call is read by nothing, and in a plan's step it is refused.
A refusal of the part goes to the agent as it is. A plan's names the step, `{:step, i, reason}`.
`changes` and `plan` always name a project, `""` for the records with none and `"*"` for all; one
left out is refused. A page of `changes` ends with `after: <id>`, and `, more` when there is a
next one. That id is the next call's `after`, and a plan's `seen`.

**Token-light answers.** An agent's context is the scarce thing, so the verb answers no more
than the call needs: a record as `[[KEY]] title (status)`; a list and a search as such lines, at
most 50, with a count and a cursor for the rest; a `get` as the record's line, its links as
lines of their own grouped by type, broken ones marked, and its body only with `body: true`; a
search's match as one line of the body. A `list` and a `search` end with `seen: <id>`,
and a `get` has it as its last line before the body, only with `seen: true`. No answer carries a linked record's body, a history, or
a field the call did not ask for, and a refusal is one line with its reason. The extension's
skill teaches the verb; its context at a brief is a short pointer per record, never the record
("Extensions").

**`[[KEY]]` in chat.** Agents write a record as `[[KEY]]` (or `[[CAT-FEAT-12]]`, or an alias),
never its title, which may change. The app reads the brackets in what it shows (a transcript,
a message, a report) and draws a link titled from the record, resolved by the lookup above: a
tombstone shows deleted, and a key that resolves to nothing shows as a broken link. The
framework never rewrites chat text, and an agent that wants a title calls `get`.

**Built so far** (F-430): `caf_records`, `CodingAgentFramework.Records`, the one writer, which
the tree starts as the part `:records` before `MCP`, and `Records.Extension`, the verb, which
the app registers as `{CodingAgentFramework.Records.Extension, []}` (option `scope:`). An
extension's one verb is a tool named as its bundle, `records` (F-430 widened
`Extension.check/3`'s rule, which asked for `<bundle>_<name>`). Beside the tables above: a
feature's `priority` (an integer from 0, lower first; the backlog's order, set at `create` or
by `move` with `priority`), `meta` (a JSON object the app keeps for fields of its own, so an
import loses nothing; read back as written), `created_at` and `updated_at`, and
`record_sequences` (each kind's next number, which only grows). A move's mover is who the caller
is in the tree (`role:`): the operator, a main session, or a delegate, whose move is refused
`{:not_a_mover, name}`. A project's prefix is the config's `parts: %{records: %{prefixes: %{"app"
=> "CAT"}}}`. `get` answers who made the record and its age, never an epoch.

**Which input is a request** (decided by the operator, 2026-12-04, over F-429's new-4): a
person's typed input in a main session, and the operator's message to a main session through
the app's panel; not a peer's message, a brief, a report or a notice. Every message reaches a
pane as typed text, so `Intake`'s `UserPromptSubmit` row alone cannot tell them apart. So a
request has two sources, each read once by its own key (`Records.Requests`, F-430b):

- **Typed input** (`prompt:<host>:<intake id>`): a main session's `UserPromptSubmit` whose
  text carries no mark of the framework's, neither a delivery mark (`[delivery <uuid>]`, on
  every text `Mailbox` hands: typed, launched, or a waiter's) nor the wake mark (`[wake
  <uuid>]`, on the wake line it types in a refused row's place, F-430b) that names a row
  handed to that agent (for a wake, one whose wake line was typed), and holds a person's text
  (below). The request is that text.
- **The operator's message** (`delivery:<uuid>`): a `Mailbox` row of kind `msg` from the
  operator to a main session, once `delivered`, titled from the row's own text. It is read from
  the row, not from typed input: a row queued into a running turn opens no `UserPromptSubmit`, a
  long one reaches the pane as a line naming its file, and a wake and the waiter that carries the
  row are one request. Typed input that carries its mark is not counted again.

**A person's text** (decided 2026-12-05, F-430c). Claude Code writes some turns itself,
with no delivery mark: a task notification, a message from another session, a subagent's
hand-back, a Stop hook's feedback. They are not requests. `Intake.Injected` removes each
block the pinned Claude Code version writes into a turn, and only that version's exact text
(`Intake.Injected.Release`), so an operator's words are never lost. The blocks: an envelope
of one of its tags (`<cross-session-message …>`, `<task-notification>`, `<system-reminder>`
and the rest of its list) to its close, nested ones with it; after a notification, only the
version's own check-in, a command's last output with its advice, or a cloud review's findings
(to the turn's end); a peer's frame line (`Another Claude session sent a message:` and its
forms) directly followed by an envelope or a hand-back, with the version's guidance paragraph
when it follows word for word; and the `[Subagent hand-back]` frame line with the report
it indents. Anything else is kept: an opening with no close, a lead line a person quotes,
a hand-back line with no indented report, a paragraph that is not the version's. Typed input
with text left is a person's, and that text is the request: a person's text in a turn with
an injected block still counts. One cost is accepted: a closed envelope tag a person types in
prose is removed from the filed text with what it encloses. Input over 256 KiB is taken whole
as typed, so the read is linear and bounded. The version batches queued input only with one
of the same origin, so typed input and an injected block share a turn only by a paste. The
shapes belong to the pinned Claude Code version, so a new version is checked against them
when it is pinned. `Interventions` reads the same module, so none of these turns is recorded
as a person's typing.

`Records.tla` leaves which input is a request abstract (every input in it is one), so this
choice is the code's and the model is unchanged.

**Widgets** (decided 2026-12-05, F-449). Every automated text in a session is shown as a
widget, one envelope from the framework and the app alike (`CodingAgentFramework.Widget`):
`%{v: 1, kind, ref, at, source, data}`. `kind` is namespaced: `delivery.<kind>` for a delivered
row (`msg`, `report`, `reply`, `notice`, `answer`, `prompt`, …), `compact.summary`, and
`injected.<block>` for a block Claude Code writes into a prompt. The app's own widgets use
`show.*`, which the framework never builds. `source` is `"framework"`; `ref` is a delivery's
uuid, or the unit or record key its sender gave (`message`'s `ref`). A renderer that does not
know a kind shows `data.text`. Every field is read from structure, never parsed from free text:

- **A delivery**: the transcript is Claude Code's file, so nothing is written into it. A
  prompt's `[delivery <uuid>]` mark, on the text's last line of its own as `Transport` puts
  it, names its `messages` row, and the read joins the two (`Fold.join/2`, with
  `Mailbox.widgets/4` as `Transcripts.conversation/3`'s `widgets:`). A mark the body quotes is
  no mark, and only a row to the transcript's own agent is joined, so a quoted or copied mark
  gives no widget. `data` is the row's `uuid` (whatever its `ref`, so a reply or an answer
  threads to it), `from`, `host` and `account` (the sender's agent row, read then), `via`,
  `body` (the row's own text, not its frame), `delivered_at` and `quiet`, and `reply_to` for a
  reply or a notice, so a panel can thread them. An answer has `ask` (the ask's uuid),
  `ask_id`, `answered_by` and `answered_at` (who answered and when it was stored, F-468), and
  per question its `header`, `picked` labels and `notes`.
- **A compact summary** (its line's `isCompactSummary`): at its line's time, `text`, the
  `trigger`, `pre_tokens`, `post_tokens` and `duration_ms` of the boundary line before it (the
  last two nil when it has no such integer), and `sections`, `[%{title, text}]`
  when the summary has `<n>. <title>:` headings numbered 1 to n in order, whatever their titles
  (FEAT-162); else nil, and the panel shows `text` whole. The CLI tier's `/compact` test fails
  when the pinned version's compaction prompt stops asking for numbered headings.
- **Injected blocks**: `Intake.Injected.split/1` answers the same `typed` text the request
  rule reads and one widget per removed block (`injected.task_notification`,
  `injected.subagent_handback`, `injected.hook_feedback`, `injected.system_reminder`, and
  `injected.<tag>` for the version's other envelopes). Text that is no block of the version
  stays in `typed`: nothing is hidden by a guess.
- **An app's widget rules** (F-478, decided 2026-12-07): an agent posts a proof, an image, a
  file or a video into the chat on purpose, through one of the app's MCP tools. The config's
  `widget_rules` is data, `{module, opts}`, as the app's other callbacks are
  (`CodingAgentFramework.WidgetRules`). The module's `rules/3` takes a call's `pair`,
  `%{tool, input, result, is_error, tool_use_id, at}` (`at` the result's time), a `context`,
  `%{agent, session, project, cwd, rules_version}`, and `opts`. It is called for every call
  whose result a read holds, and answers `{:ok, specs}`, zero or more (at most 8) `%{kind:
  "show." <> _, data: map}`, or `{:refused, reason}`. The call's `tool_call` entry then has
  `widgets`, each `ref` `"<tool_use_id>:<n>"` and `source` `"app"` (`Transcripts.Shows`,
  `Widget.show/3`). A call with no result yet has none. `data` is the app's: a map of JSON
  values, at most 4,096 bytes of JSON. A spec out of shape, any other answer, a raise, a rule
  past its bound, or a call the read's budget had no time for gives no widget and the entry's
  `widget_problems` by name. The rules are the app's data and may change, so the same
  transcript may show other widgets after an edit: widgets are a view derived at read time,
  and nothing is written. Each answer is kept, while the reader runs, by the call's id, the
  module, its options and `rules_version`: the module's `version/1` answers it within the
  bound, or an app's own read passes `rules_version:`. A version that raises or runs past the
  bound is each call's problem, `{:version, why}`, and no widget. A read again asks only for
  calls not yet answered. Each call runs within `widget_bound` and a read's calls within
  `widget_budget`; past the budget the rest show no widget and the read still answers. A rule
  that runs on is killed when its reader's caller dies. `transcript` and `look` carry them.
  A call's name and input come only from its tool_use line as the reader read it, never from
  a cursor, which the agent holds and may change. The reader keeps the inputs it read,
  bounded, the oldest dropped first; a call whose result comes in a later read after its
  input was dropped gets `:input_gone`, and the rules are not asked. A call whose result lies
  in a newer `before:` block than its call gives no widget, as that block has no name for the
  call.

The `transcript` tool's entries carry them: a prompt's `widget`, and its `typed` and
`injected` when a block was written into it. A panel hides the typed text a widget replaces by
the entry's uuid: the entry that has a `widget` shows the widget in its text's place, and one
with `injected` shows `typed` beside its widgets. Grouping (by `ref`, or a sender's `quiet`
reports) is the panel's. A summary quotes earlier prompts, marks and all, so it names no
delivery and keeps its own widget. `look` shares the entry shape, so it carries `typed` and
`injected` but not the join: a delivery's widget comes from `transcript`. A `transcript` read
now also calls the `Mailbox`, once per page within the call's step: when it does not answer in
time, the read answers its `{:unknown, …}`, as for any part past its step. This is a join at
read time and changes nothing over time, as a show call's widget is, so no spec models either.

**App widgets** (decided 2026-12-07, F-479). An app shows an event that is in no transcript
(a run ending, a proof attached, a landing) in an agent's conversation with
`CodingAgentFramework.post_widget(instance, agent, %{at, kind, data, ref})`, kept in the
`app_widgets` table (`AppWidgets`, a pure module over `caf.db`). `kind` is `show.*` only, `at`
the event's time in ms, `data` a map of JSON values of at most 4,096 bytes, and `ref` an
optional name the app chooses. `{agent, ref}` is unique: a post again of a ref answers
`{:ok, :already}` and keeps the first; with no ref each post is its own widget. A field out of
shape is `{:refused, {:bad, field}}`. Nothing is delivered to the agent and nothing is written
into its transcript, so the widget costs it no tokens. `conversation/3` merges the agent's
widgets with its entries by `at`, each an entry `kind: "widget"` with the envelope, `source:
"app"`, at most `limit` of them a page. The cursors page them by the row's id and `at`
(`Transcripts.AppPages`): the first read notes the highest id, its older pages split the time
line below it between them, and each forward read shows every widget posted since by id,
whatever its `at`. So a widget posted late, with a time inside a page already read, shows on
the next forward read, and no page shows a widget twice. The ids come from one `AUTOINCREMENT`
sequence written by one writer at a time, so a read that has seen an id has seen every lower
one. This is a read at one instant of an append-only table, so no spec models it; a property
test pages through random posts, appends and reads. The rows are kept as long as the agent's
row.

**Built** (F-683): the `queued` of `conversation/3` holds every message row to the agent that
is not delivered, whatever holds it, so an app never reads caf's database to show one. A row
is `queued`, `sending`, `unknown` or `undelivered`; a `delivered`, `ended` or `superseded` row
is left out, and so is an `undelivered` one a report replaced. Each is `%{source: :framework,
id, uuid, from, kind, text, status, at, key, wake, reason}`, oldest first by id. `reason` is
the name that leads the row's stored `attempt` (`"wait_bound"` for a row no waiter came to
within the bound, `"no_waiter"`), and nil when none was recorded. It is a read of the same
snapshot as the agent's row and changes nothing about delivery, so no spec models it.

**Built** (F-861): a conversation with no transcript file yet is an answer. Claude Code writes
the file with its first line, and until F-861 `conversation/3` answered `{:refused, :no_file}`
then and lost the rows it had read, so a message just sent seemed gone. It now answers its usual
shape with `file: false`: the waiting rows in `queued`, the app's widgets as entries, and a
`next` that is the ordinary `from:` cursor at the file's start, so the reads from it answer
every entry once the file is there. `file` is true when the transcript was read, and nil for a
`before:` read. An agent whose session is not known yet is answered the same, its cursor going
on in the session's file once it is named; while a resume waits for that name, the read is of
the session it resumes. A cursor that read lines of a file now gone is still refused
`:no_file`. `Transcripts.conversation/3` answers so only with `no_file: :empty`, which
`conversation/3` passes; without it, it refuses `:no_file` as before. The read is stateless and
its cursor form is the one before, so no spec models it.

**Built** (F-430b): `record_marks` (each request as it was first read, with its agent,
session, text and time, and its mark: the feature it is filed to, or `no_request` with a
reason) and `record_places` (how far the reader has read each source; a first start reads from
the newest rows, so nothing asked before the part existed is filed). Each read takes at most a
batch of each source's rows and keeps the requests in them, so the places move past every row
read and an open request holds no place, nor `Intake`'s prune. `create`'s `asked: true` and the
act `mark` (`key`: a feature, or `none` with a reason) mark the caller's newest open request.
`Records.stop_rule/3` is a `ToolHooks.stop/3` as it stands; the tree does not add it to every
`Stop` (decided, F-430b's new-5): the embedding app's `stop/3` calls it first, and its block
wins. A main session's turn with a request open is blocked once with a short reminder; at a
later `Stop`, once a block of the reminder went out in that turn or since the oldest request
open (its `Intake` row deciding or answered with it), each request still open is filed as a
`triage` feature (title its first line, body the whole text, `meta` naming the source, agent
and session; mover `records`, reason `unrecorded_request`), row first, and the turn passes.
Nothing is written for the block, so one that never went out leaves the next `Stop` to remind
again. The sweep at each start and once a day files each open request whose turn ended with no
hold: a later `Stop` that passed, a later prompt, or the session's end in `Intake`; a `Stop`
held or blocked is no end. A turn cut by a restart posts no `Stop`, so the sweep files it once
its session shows its end or its next prompt; before that, the next turn's `Stop` holds and
files it. The reader keeps its place in `Intake`'s prompts with `Intake.place/5` as reader
`records`, given again each day.

**Built** (F-431): the moves by events. `Records.Events` reads `Delegates`' rows of the host
(one per start, `start:<host>:<id>`) on the cues of `delegates` (`Records.reads/0`), at most a
batch past the place `delegates` in `record_places`; a first start reads from the newest row,
so no start before the part existed moves anything. A row past its call of `Sessions`
(`running`, `resuming`, `going_on`, `finished`, `failed`) started, a `refused` row never did,
and a `waiting` or `starting` row is kept `pending` and read again by its id until it settles
(`gone` when its row is no longer there), so the place never waits on it. A started row's
feature and role are its agent row's `meta` (`Sessions`), read once, and only while that row
is this start's: started at or after this start's call and before the call of any newer start
of the name; otherwise the start is `stale` and moves nothing. A late `meta` moves nothing
(decided, F-431's new-5). `research` moves `triage → research`, `builder` moves to
`development` (from `triage`, `research`, `review`, `test`, `landing`), `reviewer` moves
`development → review`. A `proves` link from a proof to a feature, in the link's own write,
moves it to `test` (from `development` or `review`); the same link again is one link and moves
nothing. Each start is kept in `record_events` with what came of it (`pending`, `never`,
`stale`, `gone`, `untied`, `no_feature`, `moved`, `not_moved`), in one transaction with its
move and the place; the rows are read before it, so the shared file is locked only for the
writes. A read again (a restart, a place lost) applies nothing twice and a refused move is
recorded once and never tried again (`Records.tla`'s `ReadStart`, `EventOnce`;
`Break_Records_NoKept` applies a start kept again and fails it). A move's fact has mover
`event`, `by` the delegate (or the link's caller), and a reason naming the role, the delegate
and its start's key. The one writer takes the events and the hand moves in turn, each reading
the status it moves from, so a race of the two leaves a history along the table.

**Repo acts** (F-492, `RepoActs.tla`). An app may keep records of its own in a git repo, with a
script of its own that files and lands them. Main sessions ran that script by hand: a fetch, a
detached checkout of `origin/main`, the script's act, and a next record number from a listing.
Several mains share one checkout, so their runs interleaved. The framework runs them instead.
The repo and its acts are the app's config, never the framework's code:

- **Config.** `repo_acts: %{name => %{path, remote_branch, timeout, wait, hold, projects,
  acts}}`, and optionally `delegates: true` (`RepoActs.Spec`, checked by `Config`). Two repos
  never share a path. Each act is `%{argv, args}`, and `lands: folder` for a land, the folder
  relative to the checkout whose numbers it lands. The argv is a list of words, never a shell
  line: its first word is the program (absolute, or relative to the checkout), and every hole,
  `{:arg, name}`, is a declared arg. An arg is a string, an absolute path strictly under the
  act's roots (checked on its physical form, every symlink and `..` resolved, and passed in
  that form), or a list of either. A word with a NUL is refused `:nul`, and one that begins
  with `-` is refused `:option`; every other word reaches the program as it is.
- **One process per repo** (`CodingAgentFramework.RepoActs`, the part `{:repo_acts, name}`,
  before `MCP`) takes each call in turn and runs the turn in a task it does not link to, so it
  still answers while an act runs and outlives a task that crashes. Its start checks
  `remote_branch` with `git check-ref-format --branch` within `timeout`: git's refusal, exit
  128, stops it `{:bad_remote_branch, branch}`, and a timeout or any other exit stops it
  `{:unknown, why}` (F-733). A turn first cleans the
  checkout to `origin/<remote_branch>` as fetched: a left `index.lock` refuses the turn
  `{:refused, :checkout_locked}` and stays for a person to look at; a rebase or a merge left
  over is aborted, where exit 128 means nothing was left and any other exit ends the turn; then `git fetch -q origin`, `git checkout -f --detach`, `git reset --hard`
  and `git clean -ffd`. Every git runs with `core.hooksPath=/dev/null`. The fetch alone reaches
  the remote: it runs with the repo's `env` only (`env -i`), which the tree gives as the tool
  home's environment and devenv's `PATH`, as a workstation job's, and `GIT_TERMINAL_PROMPT=0`,
  so a credential no helper answers refuses the turn at once with git's reason (F-553). Then
  the act's argv
  runs in the checkout. Each command runs within `timeout`, keeps at most the tail of its
  output, and its group ends with the task by the reaper. Acts on a repo never overlap
  (`OneAtATime`) and each starts from a clean checkout of the remote (`StartsFetched`). An
  act answers `{:ok, last_line}` or `{:refused, {:act_failed, exit, last_line}}`; a command
  past its timeout `{:unknown, {:timeout, ms}}`; a task that crashes `{:unknown, {:crash,
  why}}`, its rows settled `unknown`. A call taken after `wait` ms in the queue is refused
  `{:waited, ms}` and never runs; one whose caller is gone is dropped. `then` runs a second
  act in the same turn once the first succeeds, from the checkout the first left, with its
  args checked just before it runs, and answers both lines.
- **Next numbers.** `next_number(folder, prefix)` takes a turn too: the highest number of the
  prefix in the folder at `origin/<remote_branch>`, or the highest ever handed out there, an
  ended reservation's included, plus one. Numbers only grow, so none is handed out twice
  (`HeldOnce`). The number is reserved (`repo_reservations`) until an act with `lands:
  folder`, for that folder, names a path whose last part begins with it (`K-12` begins
  `K-12-title.md`, not `K-123.md`), or until `hold` ms pass (`ReservedOnce`,
  `EndsByLandOrDeadline`). A folder has one spelling, as reservations are keyed by it:
  `facts/` or `./facts` is refused `{:bad_folder, folder}`.
- **A land's check** (F-600, F-612, `LandsOwn`, `RefusesOnlyForeign`). Before a `lands:` act
  runs, after the clean or the turn's first act, each file the land writes in its folder is
  checked. The act's own program pushes, so before it runs is the last point a refusal lands
  nothing. A path arg outside the checkout lands as `folder/<last part>`, and a file in the
  folder as itself. A path arg that names the folder, or a folder inside it, lands every file
  there that differs from `origin/<remote_branch>` as the checkout holds it: untracked ones git
  does not ignore, and tracked ones added or changed. A file already at origin is an edit, by
  any caller, and passes. A holder's first land of its number is refused `{:taken_at_origin,
  path}` when a file of that number is already at origin: someone else wrote it, and the land
  would replace it. A new file must begin with a number handed out to its caller: else
  `{:not_reserved, name}`, or `{:reserved_by, other, key}` for another caller's number. A path
  in the checkout outside the folder is refused `{:outside_folder, path}`, and a folder outside
  the checkout `{:unchecked_folder, path}`: the check cannot tell where its files land. The
  check reads the whole listing at origin; one of 16 MiB or more is refused
  `{:listing_too_long, command}`, never read in part (F-867). A
  refused land runs nothing. A holder may land its number past its deadline, as no one else is
  ever handed it. A land ends only its caller's reservations. Every new record's number comes
  from `next_number`: without a reservation the check knows no prefix to read a number by.
- **A land pushed but not recorded** (F-804, `Mark`, `Record`, `Repaired`). A land's push and
  the end of its reservations are two writes, one at the remote and one in the store, and the
  second can fail: a busy store, a cut turn. So before its act runs, a land marks each row of a
  file new at origin with the blob `git add` makes of that file (`landing`), all in one
  transaction; a busy store refuses the land there, `{:refused, :store_busy}`. After the push,
  the rows end in one transaction. A busy store at the end answers `ok`, as the push went, with
  one more line naming the numbers left unrecorded, the same names on the act's row, and a log
  line. The holder's next land of such a number finds it at origin and passes as an edit when
  the first commit that added the file holds the mark's blob; it then ends the row. Other bytes
  are someone else's record, and stay refused `{:taken_at_origin, path}`.
- **A row from before the mark** (F-804b, `Confirm`) has no blob, so no land repairs it.
  `unconfirmed/2` lists such rows: no mark, no land's end, their key at origin. Each comes with
  the first commit that added the file and the holder's last land act. Only a person can tell a
  holder's push that was never recorded from someone else's record of a reserved number.
  `confirm/4` takes that decision from the operator alone: a path and the commit that added it.
  It refuses each check on its own:
  - a commit origin does not hold;
  - one that is not the file's first add, the add the repair reads;
  - a row that is landed or already marked.
  It then writes that commit's blob as the mark. The holder's next land repairs the row, and no
  one writes the store by hand.
- **Rows and reach.** Each act, and each next number, is a row in `Acts` before it runs, with
  the caller, the repo, the act and its args, settled with its outcome. The operator reaches
  every repo, a main session the repos of its project, and a delegate only with `delegates:
  true`; anyone else is refused `{:not_allowed, caller}`.
- **The verb.** `records(act: "repo", repo, op, args, then: {op, args})`, where `op` is an act
  the repo declares or `next_number` (args `folder`, `prefix`). It answers the act's lines, or
  the key reserved, as `K-12`. A call with a `then` answers at once and delivers its lines or
  its refusal as a message ("The agent's surface", F-709).

**Units.** F-429 is the model and this section. F-430 builds the part, its tables, the lookup,
links, status moves by hand and the verb. F-430b builds the request's mark (`record_marks`,
`create`'s `asked: true`, `mark`), `Records.stop_rule/3` for the app's held `Stop`, and the
sweep after a start. F-431 builds the moves by events on starts and proofs. F-431b keeps the
branches a landing merged (`Mains.landed/2`); the moves to `landing` and `landed` stay by hand
until `Stacks` announces them. F-432 imports old keys as aliases, with their records. F-492
builds the repo acts. F-558 gives an app its own status table and guards, and checks `blocks`
links for cycles.

## State that never lags or lies

1. **Tables are the truth.** A PubSub message is a cue to re-read rows by id, never the data. A
   feed's event is a row the feed read from the table at a stated version ("Feeds").
2. **One writer.** One process writes each table, and one `Inlet` per host types into panes;
   `Sessions` and `Recoveries` open and size the viewers, each through `Tmux`'s one-command check.
   Every other part reads a table through its owner's functions.
3. **Unread is not empty.** A reader that has not read yet answers `:unread`, and a view says so,
   rather than "nothing runs".
4. **Total folds.** A source answers its rows and its problems together, so a read with one bad
   row still shows the others. Sorts and folds take nil timestamps and unknown shapes; one malformed row
   never crashes the tracker. A tracker that crashes at boot takes every view down with it.
   A stored row's shape changes across builds: a load fills a field a newer build added with
   its default and answers a field it does not know as a problem, so a row an earlier build
   wrote is never taken for a new one (a fold loaded as new would read its log again from the
   start). An update that fails goes back, so a build also reads rows of a later one (F-978):
   - A term from the framework's own store is decoded without `:safe`, which refuses the whole term
     for one unknown name. Only what comes back from outside, or can be made again, keeps `:safe`.
   - A known field can hold a state this build does not know. It decides nothing: it is no other
     state, and not absence either.
   - A row that is no term at all is not a new row. `Stream` neither loads nor writes it.
   - A name stored as text is read from a list of the names this build knows, never with
     `String.to_existing_atom/1` (F-982). Any other reads `{:unknown, text}`. Where the name decides
     an act, the reader takes the careful side: an unknown pause holds, and a beat with an unknown
     name bars its host. A new name in such a column is added to its list.
5. **Liveness from hooks and processes**, never from what a pane shows. A process that left with
   no `SessionEnd` is found by its pid.
6. **Topics.** Each message names its topic, and a view reloads only what it reads, at most once a
   second.
7. **Offsets persist.** Each reader resumes where it stopped, rather than reading every log again
   at boot.
8. **Freshness is measured.** Each view shows the age of what it shows, and a check flags a
   reader that falls behind.

Each is a property test over generated event sequences: cues before, after and without their
rows, malformed rows, and restarts of readers. The `Tracker`'s fold is a pure function, so no
spec models it; one is written when a bug shows that an order of events needs it.

## Feeds

A feed lets the embedding app follow one kind of row in one scope: read once, then take
changes. It replaces the panel's many reads, each made again at every cue. F-754 sets the
contract and its model, `Feed.tla`; F-755 builds it. `Store.Clock` is the store's side: the
clock, the tombstones and the floor. `Sessions` and `Delegates` stamp every write of `agents`
and `delegates` through it. `Feeds.Agents` reads them, and `Feeds` is the feed process of
agents, started after `Sessions` and `Delegates`. Their cues (`sessions:<host>`,
`delegates:<host>`) are its wake-ups, and its mailbox bound is 1,000 messages.

**The contract**, agreed with the first embedding app:

1. A subscriber gets a snapshot with a version, then upserts and deletes, each with its version.
2. Each change's version is written in the same transaction as the change.
3. Current values only: a feed may join several changes of one row. It is not a log.
4. On a hole in the versions, or a restart of the part, the subscriber gets a new snapshot.
5. A feed's scope is a project or an agent, or `:all`: every project at once.
6. One subscription per feed serves the whole node; the app hands changes on to its viewers.
7. A turn's row is in a feed. Its text never is.
8. Pane events (live text, activity) are a separate, lossy kind and are not a feed.

**Where the version lives: one clock per store file.** A file has one row `feed_clock(version,
born)`. A writer that changes a fed row bumps the clock and stamps the row's `version` column in
the same transaction, through one `Store` function. The bump joins the writer's own
transaction, so one act stays one transaction. A write that changes none of the row's fed
columns, such as one that sets only `updated_at`, bumps nothing and wakes no feed. A delete
writes a tombstone `feed_gone(tbl, key, version)` in its transaction. SQLite lets one
transaction write a file at a time, so a clock shared by every writer of the file adds no wait,
and any number of writer processes stay correct. A clock per feed or per scope would need two bumps when a row moves between scopes.
A clock per table would give a feed over two tables, such as agents and delegates, two
positions. `born` is a random id made with the file, so a file made again or restored starts a
new epoch. Tombstones are pruned by age, and `feed_floor(tbl, floor)` keeps the newest version
pruned.

**The feed process.** One per fed kind in the instance's tree, registered in the instance's own
`Registry`: no global name and no `Application.get_env`. It holds its position (the clock it read
at) and each row's scope at that position. A writer sends it a wake-up after the commit; the
feed then reads the rows and tombstones with a version above its position, in one read
transaction, and sends each subscription its scope's net change as one batch. A row whose
tombstones were pruned past the position is found by reading every key and comparing.
A wake-up to a feed that is down is lost, and a feed that starts reads the whole table first.

**The types.**

```elixir
@type scope :: {:project, String.t()} | {:agent, String.t()} | :all
@type version :: non_neg_integer          # the store's clock
@type epoch :: String.t()                 # the feed's start and the file's `born`

Feeds.subscribe(caf, kind, scope, pid) ::
  {:ok, %{ref: reference, feed: pid, epoch: epoch, version: version, rows: [{key, version, row}]}}
  | {:refused, {:unknown_kind, term} | {:bad_scope, term} | {:subscribed, reference}}
  | {:unknown, :store_busy} | {:unknown, {:no_answer, term}}

# Then, to pid, in order:
{:caf_feed, ref, {:changes, %{epoch: epoch, prev: version, version: version,
                              upserts: [{key, version, row}],
                              deletes: [{key, version, :deleted | :left_scope}]}}}
{:caf_feed, ref, {:behind, %{epoch: epoch, reason: :store_busy | :too_slow}}}
```

The snapshot is `subscribe`'s answer. A resnapshot is a new `subscribe` by the same pid: it
replaces the old subscription and answers a new `ref` with the same shape. `row` is the kind's
row as its owner reads it, with no text of a turn. `upserts` and `deletes` are the scope's net
change from `prev` to `version`. A second subscription to one kind and scope from the node is
refused `{:subscribed, ref}`.

**The hole rule.** The subscriber keeps its `ref`, `epoch` and `version`.

- It takes `changes` only when the ref and epoch are its own and `prev` equals its version.
  Then its version becomes the batch's `version`.
- A `changes` of its own ref with another `prev` is a hole: it subscribes again. A message of
  another ref or epoch belongs to an old subscription and is dropped.
- `behind` with `:too_slow`: the feed sends nothing more on this ref, so it subscribes again.
- `behind` with `:store_busy`: its rows are still the table at its version, perhaps old. The
  feed reads again; the next `changes`, empty if its scope did not change, ends it.
- The feed's `:DOWN` (the subscriber monitors `feed`): it subscribes again once a feed runs.
- Silence, with the feed alive and no `behind` open, means nothing in its scope changed: the
  feed reads at every wake-up, and a busy read always says `behind`.

The app's viewers check the same chain on what the app hands on, where loss is real.

**The cases.**

- A delete reaches a subscriber that was away by the new snapshot: the snapshot replaces its
  rows, and a row it lacks is gone.
- A row that leaves a scope is a delete `:left_scope` in the old scope and an upsert in the new
  one, from the feed's scope map.
- `:all` holds every row of the kind, so a row that moves between projects is one upsert on one
  ref, in order; no row leaves it but by a delete. Its snapshot is bounded by the kind's written
  end (below): a kind whose rows never leave has no `:all`. It takes the same hole rule.
- A slow or dead subscriber: before each send the feed reads the subscriber's mailbox length.
  Over the bound it sends one `behind :too_slow` and nothing more on that ref. A writer never
  waits on a subscriber: its wake-up is a message, and the feed reads on its own.
- A busy store: `subscribe` answers `{:unknown, :store_busy}`. A busy read sends `behind
  :store_busy` once, and the feed reads again after `Store.busy_bound/0`, one timer it states.
  It is no hidden retry, since subscribers are told of it.
- Cost: nothing is written and nothing polls while nothing changes. A change costs its writer
  one more update (the clock), and a delete one insert. F-755 measures, on an idle host: a
  snapshot of 1,000 rows in under 50 ms, an upsert to the subscriber in under 5 ms.

**Agents and delegates.** One feed reads both tables and the clock in one read transaction.
`delegates` keeps no project, so a delegate row takes its scope from the agent row of its name:
the project, and `{:agent, name}`. It does so only when that row is a delegate's and the
delegate row is the newest of its name. An older row of a name used again is an earlier
run's. That row, and one whose agent row is not yet written, is in no scope but `:all`. A
delegate row's version is the largest of its own, its name's other rows' and its agent row's. A
change of any of them can move its scope, and `Feed.tla` needs a row whose scope changes to
have a version above the feed's position. So an agent's project change is a put of the agent's
key and of each of its delegates' keys at one version.

**The six feeds against today's tables** (F-754's survey; the build note has the details):

| Feed | Fits | Does not fit yet |
|---|---|---|
| agents and delegates | both in `caf.db`, one writer each | an agent's row is reused at a restart and its project and parent can change; a delegate takes its scope from its agent row (above); turn state is computed, not stored |
| records | soft deletes, one writer, a `project` | no agent column |
| messages and prompts | `messages` has one writer | prompts have no table; `messages` has no project; rows are never deleted, so the set only grows |
| runs and leases | separate feeds, each over one file: they need no common version | `leases` needs a scope column |
| hosts | one writer | `host_beats` sends no wake-up and goes stale by time, not by a write |
| usage | one writer | the `Reader` hard-deletes with no tombstone; scoped by account, not project |

Each writer stamps a fed row's scope as a column, so a scope never changes through a join with
no version on the row. A join is allowed only within one feed's clock, as for agents and
delegates, where the joined row is stamped too. A row leaves a feed only by a written change. A rule such as "the last
day's messages" has no version when a row ages out, so each such feed needs a written field that
ends a row's place.

**What it replaces.** Once a kind has a feed, the app's cue topics for it leave `topics/1`, and
the panel's re-reads by id go. Cues stay as the parts' own wake-ups.

## The model

Specs live in `model/tla/`, checked with TLC:

- configurations are named `<Spec>_<Scenario>.cfg`;
- small constant sets and `Max*` counters bound the search;
- a `Break` constant's every value other than `"none"` is a named deliberate bug, and a `Break_*`
  configuration must find it (TLC exits 12 or 13), so each check is shown to catch something;
- a guard that cannot fail on its own, because another guard refuses the same steps, is defense
  in depth: it has no `Break` value, and the spec's header names it and the guard behind it;
- `bin/check-model` runs them; the fast configurations run in the test gate, and the slow ones
  by hand, each with its time recorded. The gate also parses every slow configuration (TLC's
  parse and its constants, without the search), so a constant a spec declares and a slow
  configuration leaves unset fails in the gate, not on the next run by hand (F-115's new-1);
- `bin/check-model <Spec>` runs the fast configurations of the spec and of every spec that uses
  it, directly or through another. The users come from the `EXTENDS` and `INSTANCE` lines of
  `model/tla/*.tla`, not from a list; `bin/check-model --list <Spec>` prints them and runs
  nothing. A unit that changes a module runs it this way, because a change to `Delivery.tla`
  broke `Delegate` and `Stream` and was seen only after merging (F-670's new-1);
- every run of `bin/check-model` ends with a summary: configurations run, passed and failed, each
  failure named. A run that is interrupted, signaled or stopped by an error prints how many
  configurations it did not run and exits nonzero, so a cut-short log never reads as "the rest
  passed" (F-670's new-2);
- each check that ends as it should saves its pass at once, named by a hash of all its verdict
  rests on: the configuration, the spec and every module below it, the script, devenv's lock and
  the TLC it runs. `bin/check-model --skip-passed` prints such a pass instead of checking again,
  so a run that was cut goes on where it stopped. It is never the default, and the gates run
  without it (F-966);
- a fast configuration finishes within 30 s on an idle workstation. The next unit that changes a
  spec times the whole fast set on an idle machine and records the times in its build note; a
  configuration over the bound moves to `slow/` or gets smaller bounds (F-115's new-13). A spec
  that instances a module compares its state counts before and after;
- each spec's header names the modules it models and what it leaves abstract;
- a mechanism is written once, as a module the specs that need it instance (`Claim`, `Hold`) or
  as a spec whose state the others read (`Delivery`), never encoded again in each spec. A
  property that crosses specs is checked in the spec that owns it, with the other's state, not by
  composing every spec in one run.

Five specs, in this order, and beside them `Start.tla`: every session's start and resume, the
row written first, the worktree and its setup, the held process, the session file that may come
late, a socket that ends apart from its process, and the adoption after a restart (no held
process and no live socket without a row; a row ends at most once; a process is ended only by
its own pid and start time; every starting row settles, and so do a running or stopping row
whose process is gone, at the cues of the readers and the sampler; a busy
worktree is never reused or removed, a removed one was clean, and a process runs only in a
worktree on its branch whose setup finished; with `Sweep`, F-311, a sweep removes a tree only
when no row at it may run again, only clean and on its branch, and no start writes a row at a
path a sweep has taken, so a resume never runs in a removed tree; F-323, a copy is removed
only after its tree is, and a copy a sweep left is removed by a later one; F-324, a tree whose
removal act a restart cut or git did not answer is removed by a later sweep; F-640, a tree is
removed only once every row that ended in it was released by its main, Breaks `SweepKept` and
`RemoveInterrupted`).

1. **`Agent.tla`**: one host's tmux server, sessions, panes, dtach sockets, Claude Code processes
   and viewers. Events: the server dies and restarts, so pane ids restart at `%0`; a viewer dies
   or is reopened; a process exits or is killed; a socket goes stale; a write is asked.
   - Invariants: a write reaches only the pane of the session it names; an agent outlives its tmux
     server; a pane id kept from before a restart never reaches another agent's pane; no two
     processes hold one socket.
   - Liveness: a lost viewer is reopened; a held agent with no viewer is seen.
2. **`Move.tla`**: two accounts, a main session with background commands and delegates, a limit.
   Events: drain, turn end, copy, respawn, a late `SessionEnd`, the limit reached.
   - Invariants: a session runs on one account at a time; nothing that runs is lost; a late
     `SessionEnd` never ends the moved session.
   - Liveness: a drained main session moves.
   - The spec settles (F-5): the move also waits until no background command runs, since they
     end with the process; the transcript is copied after the old process exited; running
     delegates do not hold a move, and their reports wait for a live process of the main session; a
     `SessionEnd` ends the session only when it names the session's current process.
   - The spec settles (F-177, `Resumes`, `Move_Resume`): a resume of the session once its
     process ended by itself runs on the account its row names, and on another only after a
     copy there, in one act; a copy refused or cut leaves the row stopped on its own account.
     `TranscriptKept` is an action property: each new process, a move's or a resume's, starts
     from the whole transcript of the account the row named.
   - The spec settles (F-209, `Flags`, `Move_Flags`): the app's `usable` flags an account and
     lifts the flag at any time; a resume, a main session's or a delegate's, never runs on an
     account it is refused on when it chooses one (`NoResumeOnRefused`, an action property;
     `Break_Move_ResumeInPlace` resumes in place and fails it): its own while usable, else the
     one it copies the conversation to, else refused, the row staying down.
   - The spec settles (F-210, `Move_Flags`, `Move_LimitFlags`): a move's resume reads the flag on its target
     again, not only at the pick, since the app may flag it during the drain; flagged, the move
     goes back to its own account (`MoveBack`), and with that one flagged too the row is left
     down (`Stranded`); a limited session's stays gone (`Back`). `NoResumeOnRefused` covers a
     move's resume too, by the flag (a move's windows are read at its pick);
     `Break_Move_PickOnly` reads the flag at the pick alone and fails it.
   - The spec settles (F-211, `Unsure`, `Move_Unsure`): the check a move's resume reads may
     answer unknown at any time, and never answer again; the resume's deadline passes
     (`ResumeWaitEnds`) and an unknown is then taken as a refusal (`MoveBack`, `Stranded`).
     `ResumeEnds` is liveness: a move's resume ends, moved, back or left down;
     `Break_Move_NoResumeWait` has no deadline and fails it. The resume's launch may answer
     unknown too (F-212, `LaunchUnsure`), under the same deadline (`ResumeRefused`);
     `Break_Move_FlagOnlyWait` bounds the check's unknown alone and fails `ResumeEnds`.
   - The spec settles (F-581, `MoveEndsKnown`, in `Move_Unsure` and `Move_Flags`): a move that
     fails off a limit has gone back (`MoveBack`, under a deadline of its own) and, left down,
     has told someone (`Stranded`'s `told`). `Break_Move_NoWayBack` leaves the row down at the
     target's refusal and `Break_Move_Untold` tells no one; each fails it.
   - A move left down is resumable (F-692, `MoveLeavesResumable`, in `Move_Unsure`,
     `Move_Flags`, `Move_Limit` and `Move_LimitFlags`): a refused resume may write the row with
     no session id (`ResumeRowRefused`), and `Stranded` and `Back` write it back, so `Resuming`
     takes it up. `Break_Move_ClearsSession` leaves the row as the refusal wrote it and fails it.
   - The spec settles (F-687, `Move_Slow`): `Sessions` may answer the move's resume unknown
     while it holds the start, which comes up later or is refused, on the target and on the
     way back. No process starts while an earlier start may still come up (`NoSecondLaunch`); a
     row left down has no process, no start in flight and no move phase (`StrandedIsDown`); and
     a plain resume takes it (`StrandedResumes`). `Break_Move_NoCallerDeadline` lets a call
     `Sessions` took late race a second ask, and `Break_Move_StrandedMoving` keeps the move
     phase on a row left down; each fails its property.
3. **`Delegate.tla`**: a main session, its delegates and restarts of the framework.
   - Invariants: each report is delivered once, and only to a running process of the main
     session whose turn has ended; a delegate ends only after its report is delivered; a report
     held while the main session moves survives a restart of the framework.
   - Liveness: every finished delegate's report arrives.
   - The spec settles (F-14): the row says "sending" before the report is typed, and after a
     restart a "sending" row is settled by reading the main session's transcript, never resent blind;
     a delegate's row leaves "running" once, by its Stop event or, when a restart lost it, its
     transcript's last reply; a kill after the last reply is a finish, not a kill; a second
     kill's report takes the same path as a finished delegate's.
   - The spec settles (F-59): the row is written before `Sessions` is called, and a start
     under way counts against the cap; after a restart a starting or resuming row is settled
     by `Sessions`' row of its call, never while that call runs; a resume is counted before it
     is asked; each process takes one turn's message, under the uuid the row holds.
   - The spec settles (F-170): a start in `Queued` answers at once and leaves the parent owed
     its outcome on the row; once it has one, the parent is told once, by a key `Mailbox`
     keeps, across restarts (`StartToldOnce`, `StartNoticed`; Breaks `StartNoKey`,
     `StartOwedInMemory`).
4. **`Team.tla`**: two main sessions and their delegates, their messages, claims and
   services, and restarts of the framework. Events: a message is sent, a turn ends, an agent
   sticks, dies or ends, two fixes of one child, a service's owner ends.
   - Invariants: a message is delivered at most once and in order per sender, only into an
     ended turn, and only along an edge of the tree; at most one claim holds a child's state;
     only a parent fixes, and no agent fixes itself or stops a main session, but a heal (a
     resume or a move) is the agent's own and any main session's (F-685); a service has one
     owner, or none once it ended; every row to the operator is kept for the app, an ask or an
     answer to its own message, and no message goes to it; an ask has at most one answer, the
     operator's, to the agent that asked (F-138); a main session ends only by the operator's
     `end`, idle or with its process gone, and never while a delegate of it has not ended
     (F-143); a forced end is the operator's only, and each row it leaves in flight settles
     `unknown`, never delivered or resent (F-170, `ForcedByOperator`, `Delivery.tla`'s
     `ForceSettled` and `UnknownStays`; Breaks `Team_ForceByAgent`, `Delivery_ForceEnded`).
   - Liveness: a message to a live agent is delivered; a claim is released or its fix verified;
     a service whose owner ended without keeping it ends, and one an ended main session owned,
     kept or not.
5. **`Stack.tla`**: worktrees, branches, a `gh stack` chain, rebases and squash merges.
   - Invariants: a worktree is on one branch; a layer lands only on its own checks; a rebase never
     loses a commit.

`Intake.tla` (F-24) models "Intake": events stored before they are acknowledged, a duplicate
stored once, and a held `PermissionRequest` answered at most once, by its hook, only on the
dialog it names, never after Claude Code's timeout and never by typed keys; and (F-111) a held
`PreToolUse` given exactly one response, the app's decision or an empty body at the deadline,
with a late decision dropped.

`Shell.tla` (F-35) models how a command's process group ends: a timeout, the caller's death
and the VM's death each end it (the last two with a reaper), a held process is never reached,
and a kill never reaches a reused id.

`Copy.tla` (F-70) models "Hosts"' copies, jobs and services: a job or service starts only on a
copy whose last sync completed after the run asked and that no sync has written since; a job's
answer is its real exit code or unknown, never a code it did not have; a fetch writes only the
paths it names, and only after the job ended; a job never runs past its timeout, and a service
whose owner ended without `keep` is ended; every call answers, and every job's row gets its end
from the host once the connection comes back. Its second part (F-72) adds the fetch's check
against edits made during the job, the host side of a sync under the copy's lock, and the
wrapper's end of a job's group: no edit is lost, one sync writes the copy at a time, and nothing
of a job writes in the copy once its end is read.

`Beside.tla` (F-611, F-615) models a run's group: its own tree and its sibling trees, synced
under the group's one turn before its job. Two runs in two worktrees of one project name one
sibling, a third run shares the first's worktree, and a drop cuts a sync, a sync is refused
before it began, the lock's deadline passes and the framework restarts. Invariants:
`StartsAfterSiblings` (a job starts only once the run synced each of its trees),
`ResolvesInGroup` (each tree of a started run sits in its group, and from any of them `../<name>`
is the tree of that checkout name the run synced), `WritesUnderTurn` (only the turn's holder
writes in a group on the host, so a cut sync's host side never writes under another run's turn)
and `OneRunPerGroup` (two runs never hold one group); properties `RunsEnd` and `TurnsGoBack` (a
turn taken, cut or synced is free again later). Its breaks: `SkipRefused`, `GiveBackAtCut`,
`KeepTaken`, `SharedSibling` (a sibling in one folder every group shares, as F-611 had it) and
`OwnAtWorktreeName` (the own tree at its worktree's name, where a sibling's build cannot find
it).

`CopySetup.tla` (F-617) models a group's setup steps: after the trees are synced, each step's
host side runs under the group's turn and lock, reads the digest of its key files in the synced
tree, skips the step when the marker holds it, and otherwise removes the marker, runs the step
and writes the marker only when the step exits 0. Two runs share one group with a step in each
of two trees, the workstation's key files are edited twice, a step may fail, and a drop cuts a
step's call. Invariants: `StartsSetUp` (a job starts only once every step of its group
succeeded at the digest of the keys synced into its tree), `MarkerTrue` (a marker never claims
a step's outputs that the tree does not hold) and `StepsUnderTurn`; properties `RunsEnd` and
`TurnsGoBack`. Its breaks: `StartBeforeSetup`, `MarkOnFailure`, `KeepOldMarker` (a failure
keeps an older marker, so a key changed back skips a step that broke) and `WorkstationDigest`
(the digest read from the workstation, which may differ from the synced tree).

`CopyVerify.tla` (F-740) models the check after a sync's rsync: two runs of one copy, an edit
of the worktree and an rsync that ends 0 with a tracked path wrong at any step, and drops that
cut the rsync or the check, whose cut keeps the turn until its host side can no longer take the
lock. Invariants: `StartsOnItsTree` (a job starts only on a copy holding the tree its sync
answered for) and `OneWriter`; properties `RunsEnd` and `TurnsGoBack`. Its breaks: `NoCheck`
(a run starts once its rsync answered 0) and `CutAsEqual` (a cut check read as equal).
It also models the compare after a run (F-894): a job may write the copy, and its end is written
after the compare. Invariant `ChangeSaid` (a run that changed its copy never ends as one that
changed nothing); property `EndsWritten`. Its breaks: `NoCompare`, `EndFirst` (the end is written
before the compare, so the next sync may come between) and `CutAsClean` (a cut compare read as
nothing changed). `RemoteRun.tla`'s `ChangeTold` says the wrapper is told; its break is
`ChangeUnsaid`. `RemoteRun_Light` makes one run light: `LightSaysChange` says it never exits with
the command's code once it changed a file; its break is `ChangeHidden`.

`Evict.tla` (F-667) models a copy's removal racing runs, syncs and a seed. Three copies of one
project share a host; runs take turns, lock copies, sync, seed from a synced sibling (F-662)
and leave jobs running; an eviction takes a copy's turn, checks for a job, and runs its host
step under the copy's lock, which a drop may cut. Invariants: `SeedReadsWhole` (a seed never
reads a copy being removed), `RunsOnCopy` (no job runs in a removed copy), `SyncKeepsCopy` and
`StepUnderTurn`. Its breaks: `NoSeedGuard`, `NoTakeGuard`, `CheckBeforeTake` (the job check
before the turn), `GiveBackAtCut` (a cut removal's turn freed at once) and `SyncAfterCut` (the
evicting run syncs after its removal was cut). A copy also stays while its run holds it after the
job ended (F-923): invariant `HeldStays`, break `HoldUnread`. A copy with a lost job counts as one
that a job runs in: break `LostUnread`.

`CopyPick.tla` (F-923) models which of a project's numbered copies a run gets and how long it
keeps it, before the code is written. Two runs of one worktree and one of another share three
copies, of which two are declared. A run has up to two jobs. Its client may die and another may
adopt the run, a sync may be cut, and a job may be killed, or lost while its processes run on.
Invariants: `OneRunPerCopy` (it counts processes, also those of a lost job),
`FetchesItsOwn` (a run's fetch reads what its own jobs left), `KeepsItsBuild` (its next job finds
what its last one built), `StartsClean` (no untracked file of another worktree, no sibling's tree
that the run does not name, and no cut build),
`ServiceDataStays`, `NeverWaits` (a run always has a copy to pick) and `EndsByName`; property
`HoldsEnd`. Its breaks: `PickInTwo`, `FreeAtJobEnd`, `PickPerJob`, `FetchUnclaimed`,
`EndsUnderFetch`, `LostIsEnded`, `NoBound`, `OnlyDeclared`, `NoClean`, `NameFirst`, `NoMark`,
`NoStepMark` (a setup step is not marked before it starts), `MarkOffFirst`,
`RemovalUnmarks` (a refused eviction takes the mark off), `KeepsTrees` and
`ServiceInCopy` (a service starts in a numbered copy, and a clean removes its data).
`CopyPick_Sweep.cfg` adds the sweep of a worktree at any time, with another made at its path. Its
breaks: `SweepKeepsName`, `SweepSkipsHeld` (a held copy's row keeps the name), `UnreadIsGone` (a
path that could not be read counts as removed) and `LateName` (a sync that ends after the sweep
writes the name back).

`Dialog.tla` (F-140) models a startup dialog: the pane read while a start has no session
file, the row `dialog` waiting on a person through its deadline and a restart, the app's
callback for the kinds it chose, an answer marked before its checked press, the press in a task
whose answer comes back as a message, a person's clear of a press a restart cut and a person's
stop (F-144), and the start going on past the dialogs. Invariants: `OnlyAsked` (nothing presses
a dialog no one asked to answer), `OnNamed` (a press lands only on the dialog it names),
`AtMostOnce` (an answer whose press is unknown is never pressed again, and one cut by a restart
only once more, after a person's clear), `NotEndedOnDialog` (a row on a
dialog is never an orphan), `LeaseWhileLive`; liveness `DialogShown` (the next dialog becomes
the row's after an answer) and `GoesOn`. Each has a `Break_Dialog_*` configuration. F-206
keys each answer by its read, not its kind, so `Dialog_Menus` (the trust dialog, then two
menus one after another; with restarts in `slow/Dialog_MenusRestarts`) asks a person each menu
and presses each at most once, and `Break_Dialog_ByKind` (answers kept by kind, F-203's)
breaks `KeptAcrossRestart`: the second menu has no prompt waiting. F-231's `Dialog_Ends` (the
trust dialog, a restart), `Dialog_EndsTerm` (both dialogs, none) and `slow/Dialog_EndsLarge`
(both, a restart) add an end asked while the row waits (`Ends`): the exit press, or SIGTERM,
then the row ended, with the
invariant `NoTurnAfterEnd` and the liveness `EndEnds`, which `Break_Dialog_EndRefused` (the end
refused, as before) breaks. F-286's `Dialog_Trusted` (the rule's folder: both dialogs, a
restart; with an end too in `slow/Dialog_TrustedEnds`) adds the framework's press of the trust
and imports dialogs (`Rule`, `Trusted`, `RuleKinds`; the imports dialog by F-313) and the
liveness `RulePasses`; under `Break_Dialog_TrustAny` the rule presses another folder's trust
dialog, and under `Break_Dialog_ImportsAny` its imports dialog, and `OnlyAsked` breaks.
F-499's `Dialog_FirstRun` (a new account's start: the theme picker and the security notes, then
the trust dialog and a start's menu of a folder the rule does not name, a restart) adds the rule's
first-run kinds in any folder (`FirstRunKinds`), checked by `RulePasses`; under
`Break_Dialog_MenuByRule` the rule presses a start's menu too, and `OnlyAsked` breaks.
F-410's `Dialog_Release` (both dialogs; a restart in `slow/Dialog_ReleaseRestarts`) adds a
Claude Code version read that may fail (`ReleaseFails`): the pane is read only with a version, which
the start reads again (`ReadRelease`, with no fairness, so it may never come), and the deadline,
fair now, makes a start with none `unknown`, reason `release`. It checks the invariant
`UnknownNamed` and the liveness `Offered` (a start whose pane shows a dialog offers it or names
its version); `Break_Dialog_ReleaseUnnamed`, F-404's code (the reason `no_session_file`),
breaks `Offered`. F-424's `Dialog_Viewer` adds a pane read that may fail (`ViewerFails`,
`ViewerChanges` with no fairness): nothing is read while it fails, and a start whose deadline's
read fails is `unknown`, reason `viewer`; `Break_Dialog_ViewerUnread` (a failed read taken as no
dialog, so the row is an orphan) breaks `NotEndedOnDialog`. F-426's `Dialog_Screen` adds dialogs
`Screen` may not recognize (`ScreenStrange`, the set `strange` fixed at the start): such a
dialog is never read, and a start whose deadline reads one is `unknown`, reason `screen`;
`Break_Dialog_ScreenUnread` (an unrecognized screen taken as no dialog) breaks
`NotEndedOnDialog`. `Claim.tla`'s `Free` lets a claim let go with no act free its state,
and `Break_Claim_FreeActed` (a row that acted freed too) breaks `OneActPerState`.
`Break_Claim_NoClaim` (F-561: a caller acts with no claim, as the inbox's `end` of a delegate
did) breaks `OneActPerState` too. `DelegateClaim.tla` (F-569) models the paths that act on one
delegate, each claiming its state and acting only while it is current: `OneInFlight` holds,
and `Break_DelegateClaim_TwoKeys` (the own end keyed on its own state, as before F-569) breaks
it. Its move (F-580, `DelegateClaim_Move`) claims the same state, read one step before, and
holds it while the state moves: `MoveAlone` (no other act runs while a move holds the
delegate) and `MoveFreesKey` (once no move holds it, no key a move kept is the state read)
hold. `Break_DelegateClaim_MoveOwnKey` (the move on a key of its own, as before F-580) breaks
`MoveAlone`, and `Break_DelegateClaim_MoveKeepsKey` (a settled move leaves the state as it was)
breaks `MoveFreesKey`.

`Menu.tla` (F-198) models a numbered menu no rule names on a running interactive session's
screen: the pane read into the row's menu, a person's answer by a label or `esc` marked before
its press in a task, the press checked (the pane shows that menu), the marker moved and read
back on the label before Enter, Escape for `esc`, a key that lands or not, a person at the
viewer who moves the marker or answers first, and a restart that makes a press under way
unknown. Invariants: `OnlyAsked` (no default: every key that answers a menu comes from a
person's answer), `OnNamed` (a press lands only on the menu it names, and Enter confirms only
the label answered), `AtMostOnce` (a menu drawn is answered at most once: one Enter or Escape
of the framework's at most, and, F-681, no key of the framework's after one), `OpenIsFree`
(F-664: an answer claims the menu in `Acts`, keyed by the read that found it, and a press
refused before any key went frees that claim with its mark, so a menu the inbox shows open is
answered again, not refused as already claimed), `AgainIsFree` (F-681: an unknown press that
only moved the marker, its menu shown again with the marker on its first option, is answered
again under a free key; `Break_Menu_RetryUnknown` answers again after an Enter too, and
fails `AtMostOnce`); liveness `LeavesWhenGone` (the row's menu,
and so its prompt, goes once the pane shows none) and `MenuShown`. Each has a `Break_Menu_*`
configuration.

`Checkout.tla` (F-141) models a project's checkout ("Main sessions"): the clone made once under
a temporary name and renamed whole, the pull owed after a landing and at each start of `Mains`,
cleared before its fetch, held back while the checkout is not clean and owed still, and git's
`merge --ff-only` against an edit or a commit a person makes at any step, with restarts in the
middle of a clone or a pull. Invariants: `NoLostEdit` (a pull discards nothing a person left),
`WholeCheckout` (nothing uses a cut clone), `Forward` (trunk only fast-forwards); liveness
`Made` and `CaughtUp` (once landings stop and the checkout stays clean, it holds the remote's
trunk). Each has a `Break_Checkout_*` configuration: `CloneInPlace`, `ResetHard`, `ClearAfter`
(a landing during a pull lost), `NoPullAtStart`, `ClearOnDirty`. `Checkout_Held` (F-936) has
another connection hold the store while `Mains` declares its main sessions: `StaysUp`,
`NamedMains` (no call is told that a declared main does not exist) and the liveness `Declared`,
with `EndOnBusy`, `CallBeforeRows` and `DropDeclare`.

`Schedule.tla` (F-134, F-135) models the `Scheduler` ("A lease"): durable lease rows, an
in-memory queue, rotation, deadlines (tick-down timers) and owed answers, monitors lost at a
restart, the owner's row of each lease's work (`starting`, `live`, `ended`, outliving a
restart), pressure and budgets as the environment, and bounded restarts that are never fair.
Its grant (`Insert`) and the answer reaching the requester (`Tell`) are two steps, so a
restart between them is checked. Invariants: `CapacityHolds`, `NoDoubleGrant` (across
restarts), `ReleaseOnce` (and only after the work ended), `GangAtomic`, `AnsweredByDeadline`,
`RefusedIsNotFailed`; action properties `ClassOrder` (with the hold, checked by `Hold`'s
configuration: two landings and a heavy run on two slots and one lock), `NoStartUnderSevere`,
`NoHeavyUnderHigh`, `NoStartWithoutBudget`; liveness
`QueuedIsAnswered` and `EndedIsReleased`. Its `Fence` shape (F-139: two heavy runs on one
slot) adds the host: a start sent may land at any later step, the wrapper takes the fence
before it runs, and the owner settles a start never run only once it took the fence;
`NoRunUnleased` (a job runs only under its unreleased lease) and `HostCapacity` (the running
jobs never pass a capacity), with Break `NoFence`. Its `Native` shape (F-171: two heavy
`Bash` commands under the wrapper on one slot) makes the requester the work: the wrapper's
own process asks, becomes the command once granted, exits after a refusal, and ends at any
step, waiting or running, by an exit or a kill; the owner reads that end from the process, so
`GoneIsReleased` (every end releases the lease) and `NoRunUnleased` hold, with Break
`EndByPost` (an end read from the wrapper's own post, which a kill never sends, holds the
lease past the command's end). It instances neither `Claim` nor `Hold`: a lease is
capacity units counted against a capacity for a process's life, not one act per state, and a queued
request has no row, may be answered twice (queued, then once more) and is asked again after a
restart rather than settled; the spec's header says so. Its `Place` shape (F-451: three heavy
runs of one module on one slot, the first and third under one place key) adds the place kept
after a wait ran out: `PlaceOnce` (one ended wait's place is taken once), `KeepsBounded` (a
chain keeps a place at most `MaxKeeps` times), `PlaceFromEnded` (the place's first request
ended its wait, by its caller or its class's deadline, and holds no lease) and `KeepsOrder`,
with liveness in `slow/Schedule_PlaceLiveness`; its `Chain` shape (all three under the key,
`slow/Schedule_Chain`) checks a chain of keeps, with Breaks `NoKeepBound` and `PlaceTwice`.
Its `PlaceStop` shape (F-452: `Place` with one stop) checks a taken place through the stop's
`retry`: the wrapper carries the place's stamp and count, or none, the new `Scheduler` takes
them only as the durable take says (`Accepts`) and orders a request by the row its id took,
and a wrapper there may send any forged pair, so `KeepsOrder`, `PlaceOnce`, `KeepsBounded` and
`TakenIsRow` (a request that took a place is ordered by that row) hold through the stop, with
liveness in `slow/Schedule_PlaceStopLiveness`. No caller goes in that shape, so the liveness
there is checked with the callers that wait only. Its `PlaceCrash` shape (`Place` with one
crash and no stop) loses the queued answer between a take and its reply: the plug asks again
with no pair and the request keeps its order and is answered. Breaks `OwnFirst`,
`TrustCarried` and `TakeLater`.
Its `Pool` shape (F-653: `Place` with the first and third sent to the pool) carries the
wrapper's key on its job's lease request, and `PooledKeepsPlace` (also in `Place`) says a run
under a key, local or pooled, whose queued wait ends at its caller's end or its deadline keeps
its place up to the count's bound. Break `PoolDropsPlace`: the pool route drops the key, as
before, and the ended wait keeps nothing.

`HostSlots.tla` (F-292) models heavy slots per host: the workstation's one and another host's
two, five runs asked once, each host's pressure and whether the other host is away as the
environment. Invariants `CapacityHolds` (per host), `OwnHost` (a lease holds only its own
host's slot), `OnlyGrantedHold`, `HostUnaffected` (a queued run whose own host has a free slot
and admits it can be granted now, whatever the other host holds or reads), and
`AwayRefusedAtOnce`; `NoHeavyUnderHigh` per host and `QueuedIsAnswered`. Breaks:
`OtherHostSlot` (a run on another host takes the workstation's slot, as before F-292),
`SharedPressure` (every grant reads the workstation's pressure) and `NoPlace` (a run asked for
with no find of its host).

`ShortSlot.tla` (F-438) models one heavy slot a long run cannot take: three slots, one kept,
and seven runs asked once, of four history keys (one long, one with no history, one short, and
one whose history says short while its runs take long), one of them a long run of a higher
class, with the class order and the hold. The estimate is read at the ask: no history is long,
and a key with a run overrunning now is long; an overrun makes its key's queued short runs long
too. A long run's end has no fairness, so it may hold its slot for ever (hours past a short
run's wait). Invariants `CapacityHolds`, `LongLeavesReserved`, `NoHistoryIsLong`,
`OverrunNotEnded` and `QueuedLearns`; action property `LearnsOverrun`; liveness
`ShortRunsServed` (a short run that waits is granted, unless a run taken as short is
overrunning in a slot, the once-per-key bound). Breaks: `NoReserve` (no slot is kept),
`LendReserved` (a long run takes the kept slot while no short run waits) and `HoldLong` (a
waiting higher long request holds a slot it cannot take) fail `ShortRunsServed`; `Unlearned`
(an estimate does not read its key's overrun) fails `LearnsOverrun`; `KeepQueued` (a queued
run keeps its first estimate) fails `QueuedLearns`.

`RemoteRun.tla` (F-296) models a heavy command run on another host: two wrappers on one slot
there, the job writing its log and exiting on the host whether or not it answers, the plug's
stream, its give-up once the host is away, a cut, the agent's interrupt, and `Jobs`' settle of
an owed row. Invariants `HostCapacity`, `NoRunUnleased` (a job runs only under its unreleased
lease), `TrueCode` (a wrapper exits with a code only when the job exited with it) and
`WholeStream` (only after every line reached it); liveness `WrapperEnds` and `SlotFreed` (every
slot is freed once the job's end is read). Breaks: `FreeOnAway` (the give-up frees the slot
while the job may run), `KeepSlot` (the give-up leaves the row to nobody), `ReportSuccess` (the
give-up exits 0) and `CodeBeforeLog`. `slow/RemoteRun_Stop` (F-354; with one run,
`RemoteRun_StopOne`, the fast check, F-414) adds one stop of the tree: the
drain ends each followed stream `unknown` (one still queued is told `retry`, F-359, F-414) and
ends the run's process with no cancel, a run asked
after it is told `retry` too, then the listener stops and the tree starts again; a told wrapper
asks again once it is back, as a new job of its run, or ends at its own wait. Invariants
`RestartEndsNoWaiter` (the stop ends no waiting wrapper) and `NoSecondStart` (an ask again
starts no second job of a run), with Breaks `StopRefuses` (the stop refuses it, 75), `SameId`
(the ask again reuses the interrupted job's id, and is handed its released lease) and
`RetryRunning` (a wrapper whose job was sent is told to ask again, its rows unread). Step
`SchedulerEnds` (F-418): the `Scheduler` alone ends before the drain, and a run still queued
is told `retry` by its own call's refusal; Break `SchedulerRefuses` (it is refused, 75).
Invariants `StopDrained`
(no wrapper is cut by the listener across a stop that drained) and `StopKeepsJob` (the job the
stop left is never canceled, and its row ends only once the job did); `OrphanEnded` leaves out
the jobs a stop left, as a restart does; `StopRefusesQueued` (a wrapper reads unknown only for a
job that started on the host), also in `RemoteRun_Design`. Breaks `SkipStream` (the drain ends
no stream) and `UnknownQueued` (the drain answers a queued wrapper unknown). `RemoteRun_Regrant`
(F-371; with its properties, `slow/RemoteRun_RegrantLiveness`) lets the first run be granted
again on another host, under a newer fence, once its host is away while its caller waits: the
first job's end, and its fetch, are the run's only under the run's current fence, else its own
row's (stale); a grant is written only while the run holds no end; and a host lost so may never
answer again, so its leases are released at the lost bound, once their jobs ended there.
Invariant `ResultIsNewest` (as `Pool.tla`'s, in every configuration); `SlotFreed` and `EndRead`
hold with a host that never comes back; action property `RunEndKept` (the run's end and its
fetch, once written, are never replaced). Breaks `StaleEnd` (the old fence's end is written as
the run's) and `GrantAfterEnd` (a run is granted again after it holds its end).
`RemoteRun_Reuse` (F-745, one run) lets a second caller ask under the run's id once the run has a
row, its first ask: it is refused, 75. Invariant `NoCodeUnstarted` (a wrapper whose own ask
started no job never exits with a code); Break `ReusedId` (it is answered the older run's end,
as an ask again is). F-759: its ask may be an ask again too, refused while the rows name another
caller (Break `CallerUnchecked`); `RemoteRun_Legacy` gives the run rows with no caller, from
before F-759, where it is refused while nothing was sent and unknown (69) after (Break
`LegacyTrusted`). In every configuration a wrapper whose stream is cut before any line reached
it (`Lost`) asks again (`AskAgain`) and exits 69, the end read late or not: `WholeStream`
holds (Break `LateCode`, which exits with the late code). `RemoteRun_Late` (F-874, one run) puts
the lease request in the `Scheduler`'s mailbox, read late, and lets the run's wait pass. Liveness
`LateStands` (a request in the mailbox comes to stand in the queue unless its wrapper ends) and
invariant `NoGrantPastWait` (no run starts once its own wait passed). Breaks `ShortCall` (the
call gives up unread and the run asks again at the mailbox's end), `WaitFromRead` (the wait
starts at the read) and `FollowUnsent` (a run with nothing sent is followed, not asked again).

`ConvertMark.tla` (F-917) models the mark a file keeps that a table is converted, with two
opens, one stale write by an earlier build and one crash in a scan. An open checks the mark and
the triggers with no lock, scans once with no lock, and claims the row with its own token in a
short transaction that checks the mark again; a claim tried once after a scan that found
nothing may be given up, leaving the table unmarked. A claimed open converts
with no lock, and turns its token into the mark only if the row still holds it. A stale write's
trigger deletes the row. `NoStaleBehindMark`: no stale value stands while the mark does. Breaks
`NoToken` (every open writes the same word), `NoTrigger`, `MarkFirst` (the mark before the
scan) and `FirstScanMarks` (the mark from the first scan alone) each break it; `Reached` and
`GivenUp` show the mark is set and a claim is given up.

`KeptCancel.tla` (F-879) models a stopped wrapper's mark, its ask, and the follow that takes it,
with crashes, a KILL at any step and a second wrapper under the same run id. `CancelTaken`: once
the trap's first step ran, the run's job is over for good. `OnlyAsked`: no other run is canceled.
`NoStartOnceKept`: a canceled row starts nothing. `MarksGo`: no mark stays for ever. Seven Breaks
each remove one rule. `LostJob.tla` (F-913) models a pool run whose host was lost and came back:
its older job, its new request, the lost mark, the one unit both may need, and one restart.
`FollowsLast` (the run follows the last job sent), `OneEnd`, `StaleIsOld` (an end is stale only
once a newer job was sent), `LastIsKept` (no job is stopped for one not sent), `FreedOnce` and
`RunningHoldsRoom` hold in each state. `LostIsFollowed` and `OldStops` hold in time. A job may
also leave no end, or lose its wrapper alone (F-920, F-921): `LostIsDead` (nothing runs of a job
read lost), `LostWaits`, `LostIsGiven`, `GoneIsTold` and `OrphanEnds` (a job with no wrapper ends
at its timeout). Its twenty-two Breaks each remove one rule. `RunOwner.tla` (F-879) models the two reads that prove a run's owner while
the wrapper may end and its pid be used again: `EndedByOwner` (only the true owner's `kill_own`
ends the run) and `OwnerKnown` (a wrapper there at both reads has its owner). Its Breaks take the
copy's name, the typed name, or the pid with no start time.

`RunFollow.tla` (F-456, step 1 of durable waits) models the run followed after a stop, kept
apart from `RemoteRun.tla` so both stay small. Durable: the runs row, its fence, its rerun count,
whether its waiter was told, its deadline and the host's status files; volatile: the follow, the
stream and the timers. `Crash` resets only the volatile ones, with no fairness, at most
`MaxCrashes` times; `Recover` is weakly fair. `RunFollow_Wait` (one run, no SYMMETRY) checks
`RunWaitEnds` (every asked run ends in a row its waiter reads) with no fairness on the waiter's
steps; `RunFollow_NotSafe` checks it for a kind not safe to repeat; `RunFollow_Design` (two
runs) checks the invariants `NoSecondStart` (no two jobs of a run live at once), `RerunSafe`,
`LostIsGone` (a run is lost only when its host has no record of its job), `EndIsHosts` and the
bounded `RunBoundHolds`. Breaks: `PushOnly` (only the stream writes the end, so a crash loses
it), `FollowNewJob` (the boot sends a new job instead of reading the sent one), `RerunUnsafe`
and `DeadlineIsLost` (a passed deadline alone marks the run lost). Step `Cut` (F-559) cuts a
sent run's stream while the framework runs: the run's process ends with no cancel and the
follow reads its end. Step `GiveUp` (F-562) ends a sent run's stream once its host is away,
with no cancel, by the operator's decision reversing F-296 for followed runs, and step
`Cancel` is the wrapper's explicit cancel (`cancel=run-<id>`), for the runs in `Cancelers`
(only run 1 in `RunFollow_Design`, to keep its state count down). Every configuration checks
`CancelOnlyAsked` (a job is canceled on its host only once its run's cancel was asked) and
`CanceledWasAsked` (a run ends canceled only so). Breaks `CutCancels` (the cut cancels the
job, as `RemoteRun.tla`'s gone step does for a run nobody follows) and `AwayCancels` (the
give-up cancels it, as F-296 did) fail `CancelOnlyAsked`. The cut belongs here, not in `RemoteRun.tla`: what reads
the end after it is the follow, which only this spec models, and `RemoteRun.tla`'s Break
`NoCancel` keeps showing why a run nobody follows must cancel. F-715 adds the row's `phase`
(`read`, `quiet`, `kill`, each with its own deadline, `Retry` ticks for the quiet and the
kill) and step `Stop`, the follow's cancel reaching the host, strongly fair. Only the runs in
`Silent` may lose their host (only run 1 in `RunFollow_Design`). `CancelOnlyAsked` allows the
kill's cancel too. Every design configuration checks `NoEndWhileRunning` (a run ends while its
job may run only as `unknown` at the end of its kill), `UnknownAfterKill` and `KilledIsStopped`
(`killed` only once the job reads canceled or gone, never over an end). Breaks `OneRead` (one
unanswered read ends the run), `KillUnstopped` (the cancel's ask ends it killed) and
`KillOverEnd` (an end read during the kill is reported killed) each fail one of them. F-888 adds a move
of the agent's session, for the runs in `Movers`: `Hold` stores a held wait on a sent run, `EndClient`
ends its wrapper by KILL, and `Wake` tells the agent the run's end. `LeftIsHeld`, `LeftWasSent` and
`LeftIsTold` say that no such agent is left without its answer. Breaks: `MoveTerms` (the wrapper's trap
cancels the run), `EndBeforeHold`, `EndQueued` and `HoldInMemory`. A run its stream follows is
read past its deadline too, and its job may read `starting` then. That does not make the run sent
(F-933): a start may never land. `LostRan` says that a run ends lost only when a job of it ran, so
one that ran nothing is refused and its caller may ask again. Its Break is `StartingIsSent`.

`HeldWait.tla` (F-888, step 2 of durable waits; `Waits`) models a wait the framework holds for
an agent, so no shell of its session waits. The wait is a row, its end is read and not only cued,
and its wake is one `Mailbox` row under the wait's key. It checks one wake per wait, a true end, and
that every wait ends and wakes, through restarts and moves. A read begins, looks and lands apart, so a
bound or a cancel may come between. An agent has one open wait for a thing, and an operator's cancel wakes it.
Breaks: `CueOnly`, `TellInMemory`, `NoKey`, `ToldUnsaid`, `PushToProcess`, `GoneIsEnded`, `NoBound`,
`WriteBlind`, `EarlyRead`, `SilentCancel`, `IdAgain`, `AskTwice`, `CancelsAny` and `NotTaken`. The last two
are of a wait that a move holds for the agent. A delegate is left out: its turn's end is its report.

`BackgroundOwner.tla` (F-888) models who owns a background command. A subagent ends its turn with a
command running and is parked; it wakes when one ends and may start more. The session is told of
each park with no wake, and is woken only past a short bound. A command that runs on is named at
every long bound, unless someone said to keep it for a time. The framework ends no work on its own:
a person's stop does, through a restart, by pid and start time. A move names all that runs, and ends
only what the framework declared a wait, stored first as a held one. Breaks: `LeftParked`,
`WakeAtPark`, `NotedPerSubagent`, `NeverWakes`, `NamedOnce`, `NamedToAgentOnly`, `KeepIgnored`,
`KeepForever`, `TermOnly`, `StopInMemory`, `HooksOnly`, `RowsGoWithSession`, `RecordOnly`,
`GuessFromText`, `WaitsHold`, `EndBeforeStore` and `PidAlone`. The shape of both parts is in
`docs/build-notes/F-888.md`.

`BackgroundStop.tla` (F-888, `Backgrounds.Stop` and `Backgrounds.Tree`) models that stop down to the processes, since a command can
run its work in several groups and sessions. Each round reads the command's processes, stores the new
ones by pid and start time, and signals them: TERM first, then KILL for a bounded number of rounds. A
read in the grace (`Poll`) stores what it found and signals nothing. It
checks that `stopped` is true of all that a read could see, that only the command's own processes are
signaled, that each is stored first, that a run is said to be canceled only when it is, and that every
stop has its answer. Breaks: `FirstGroup`, `ReadOnce`, `SaidEarly`, `StoredLate`, `PidAlone`,
`NumberAlone`, `NoGuard`, `WholeGroup`, `DescentOnly`, `LeadersOnly`, `LeftUnstored`, `PollForgets`,
`NoBound` and `SaidCanceled`. With `By` a move, the stop begins past the TERM, so a client's trap never
runs and its run goes on (`MoveKeepsRun`, Break `MoveTermsToo`).

`ScriptCut.tla` (F-888, `Backgrounds.Cut`) models a move that cuts an app's script which waits for its run,
and the results that the app then writes in its place (`Runs.Results`). The cut stops the command's processes where they stand,
looks whether the wrapper is still there, marks the run's row, and only then sends KILL. A run that ended
first is not marked, and the script goes on. Nor is a run that lost its job and waits for a host again, so
the move never ends that place (`PlaceIsKept`, F-924). The callback is
owed on that row, with one deadline, and may run twice. It checks that only one of the two writes
(`OneWriter`), that no script goes on from a wrapper the move ended (`SeesNoCut`) or is cut at its results
(`WorkIsNotCut`), that the run is kept, that nothing stays stopped, and that the agent is woken with a true
word. Breaks: `NoStill`, `WrapperFirst`, `NoLook`, `KillFirst`, `MarkFirst`, `ParentFirst`, `ContFirst`,
`LeftStill`, `NoStillBound`, `ContStopped`, `AlwaysCallback`, `WakeFirst`, `NoDeadline`,
`OwedInMemory`, `SaidWritten`, `MarkEnded`, `MarkTold`, `MarkAsks` and `FollowTells`.

`Job.tla` (F-576) models a job started by key: the start's check and write, the runner, the
host's end or loss, a cancel by id, the end's read, the client's reads, a restart, and the
wake through a keyed Mailbox. Durable: the rows, their `woke` mark and the Mailbox's keys;
volatile: the runners. `Job_Start` (two ids, one key, one restart) checks `OneLivePerKey`,
`AnsweredFirst` (the id is answered before anything runs), `OneEnd` (one end, one reason),
`EndKept` (every read of a job's end agrees, across a restart), `WakeOnce`, and the liveness
`EveryRunEnds` (every start ends and wakes its starter). Breaks: `TwoLive` (the start checks
the runners in memory, not the table) and `LostEnd` (the end is kept in memory and read from
there, so a restart loses it and the host, its files removed, reads `host_lost`).
`Progress.tla` (F-644) models a delegate's progress told to its parent and the report that
replaces it: Delegates tells each chain's progress quiet and then stores its report with the
progress keys, and Mailbox drops in that step each one still due. Mailbox marks one waking row
at a time, which carries the quiet rows due ahead of it; a hand may not go in, and its rides
settle in a later step. `Progress_Chains` (two chains, a notice each, a message, one hand that
does not go in) and `Progress_TwoNotices` (one chain, two notices) check
`ProgressStartsNoTurn`, `ReplacedNeverGoes` (a notice still due at its report's store never
goes in), `DroppedNeverWent`, `OnlyOwnDropped`, and the liveness `ProgressSettles` (each notice
ends delivered or dropped) and `ReportArrives`. Breaks: `ProgressWakes` (the notice wakes, as
before F-644), `NoDrop`, `DropApart` (the drop is a step after the store), `DropAll` (another
chain's progress is dropped) and `DropRiding` (a ride is dropped though its text went in).
Since F-673 no progress is told, so only a notice an earlier build left queued is dropped.
`Watchdog.tla` (F-673) models a delegate's status pulled, not pushed, and the stall watchdog:
a delegate's tool calls, turns that end with work open, the work's end and its report; time
as capped counts (since its last event, since the pass first read its offset, and since its
last event or lease wait's answer); lease asks the `Scheduler` queues and answers (F-722);
retries of the API, any number of them (F-893); the pass; a restart that loses the pass's memory;
and a pull. `Watchdog_Design` checks `NothingOnOpenTurn`, `StallToldOnce`, `StallOnlyPastBound`,
`WaitNotStall`, `ReportSent`, the action properties `PullIsCurrent` and `RetryEnds`, and the
liveness `StallTold` (a delegate with no event and no lease wait past the bound is told, unless
an event or an ask comes first). Breaks: `Relay`, `Repeats`, `OnProgress`, `ReportLost`,
`Cached`, `WaitCounts`, `FirstRead` (the notice stands on the pass's first read, though an event
came since; F-877), `RetryCounts` and `RetryStays`.

`TurnCost.tla` (F-487, F-892) models a turn's cost row: a transcript grows by lines, an API
message's lines can be cut across two reads, the reader saves its fold and the rows of what it
read in one transaction, it can crash between reads, a fold that read nothing starts from a cut
near the file's end, the file can be rewritten, and the session can move to another account, whose
copy is read under a fold of its own while the file left behind may still be read.
`TurnCost_Safety` checks `NoDouble` (a message has at most one row), `NoRowLost` (every message a
saved fold read has its row, with the usage of the furthest line read, through crashes, a rewrite
and a move), `FinishedOneRow`, `PartialMarked` and the action properties `RowsKept` and
`AccountKept`; the slow `TurnCost_MovesBack` moves the session back too. Breaks: `RowsOutsideFold`
(the rows are written after the fold, so a crash loses them), `InsertNotUpsert` (a message cut
across reads gets two rows), `AccountInKey` (a moved session's turns are stored again) and
`LastReadWins` (the file left behind, read late, takes a message's usage back).

`TurnCopy.tla` (F-892) models the copy of an older file's turns while the reader writes: the old
table, set aside, with a turn once per account; steps that copy its next rows and store the place;
writes of any turn between two steps, which first bring over its old rows; and a restart within a
step. `TurnCopy_Safety` proves, over every such table of two turns and two accounts, `FirstAccount`
(a turn is under the account that first stored it, during the copy too), `CauseKept` (the copy
never puts an older cause back) and `AllCopied` (once the old table is gone every turn has its row,
with its furthest usage). Breaks: `NoLookBack` (a write that does not look in the old table gives
a turn not copied yet the account that writes it now) and `LeavesOld` (a write leaves the old rows
it brought over, and the copy puts the older cause back).

`RemotePlace.tla` (F-304) models where a run goes when its entry names two other hosts and then
the workstation: the choice from what `Hosts` keeps, the placement's find, the one fallback on a
placement found away, the lease, the start settled by its reply or the fence, the host away
mid-run, and other work finding a host at any time. Invariants `OneHost` (a run is at one host
at a time), `NeverTwice` (the command starts at most once), `OneSlot` and `NeverMoved` (a job
sent stays its host's); liveness `RunEnds` and `SlotFreed`. Breaks: `AskNextEarly` (the next
host asked while a slow find runs on), `LeaseFirst` (the slot asked before the placement and
kept on the fallback), `CutAsAway` (a cut start taken as not sent) and `MoveOnAway` (a job
whose host went away started again on the next). The read that takes a cut start's fence may lose
its answer too (`FenceCut`, F-922). Invariant `StartedRan` holds that a run reads as started only
when its command ran. Break `OwnFenceTaken` takes that fence, read again, for the wrapper's. Its
pool shape (F-373, `PoolSpec`,
`RemotePlace_Pool`) is placement after the grant, as `Pool.tla` has it, for the code F-373
builds: the run is asked for, the grant names a pool host whose beat is fresh and where the run
holds no lease (the `Scheduler` reads it from F-399, and its copy's from F-400), and the placement
there sends the start or finds the host away and sends nothing, which releases the lease,
marks the host's beat late to the grant until its next beat (F-394), and puts the run back in
the queue while its caller waits; a host that expires has every lease
there marked lost, sent or not (the code's mark, F-370's new-2), and the run is granted again
only once that lease is lost and its job's row reads sent, the old job running on under the
lost lease. Invariant `OneGrant` (at most one lease the run counts as its grant); action
properties `SentUnderCurrent` (a placement never sends after the run was granted again) and
`MovedOnlyWhenLost`; liveness `RunEnds` and `SlotFreed`. Breaks: `PlaceKeepsLease`,
`RegrantUnsent` (granted again on the lost mark alone) and `RegrantEarly` (granted again while
the host is only away). A stage after the grant may also fail on a host that answers (F-629,
`Fail`): the copy's sync, a setup step, or the start's own steps, with nothing sent. The lease
is released and the run ends refused. Invariant `StatedEnd` holds that a granted job either
runs its command there or, once its lease is gone, the run's stream named the stage that ended
it. Break `SilentStage` ends it with no stage named. The order shape stays until F-376
removes it. The operator's holds
(F-624) are in both shapes: the operator holds and releases any host at any step, the choice
and the fallback pass a held host over, and the pool shape's workstation member
(`PoolGrantWs`) is granted only when not held. Action properties `NoPlaceOnHeld` (no new
placement goes to a held host) and `HeldOnlyWhenAllHeld` (a run is refused `held` only with
every host held); a hold that lands after the choice lets its run go on, as work already
granted does. Breaks: `HoldIgnored` (the choice reads no hold) and `WsHoldIgnored` (the pool
grants a held workstation). `RemotePlace_Light` (F-894) makes the run a light one: with no
member taking it, it runs here in the same step (`Here`), or ends unknown once a job of it was
sent. Invariant `HereAlone` (a run that ran here started nowhere else); action properties
`HereOnlyWhenNone` (it runs here only when no member takes it) and `LightStays` (it never ends
refused for want of room). Breaks: `HereAfterLost` (it runs here after its host was lost),
`HereAnyway` (here while a member takes it) and `LightWaits` (it waits in the queue as a heavy run).

`Pool.tla` (F-366) models the pool the later units build (F-368 to F-376), ahead of the
placement's code (F-371, F-373); until they land, `HostSlots.tla` and `RemotePlace.tla` model
the placement and the slots as they are. One shared
queue feeds two hosts; a run declares its needs (`os`, a named `host`, `whole`, cores, memory
per core), a host what it has, and each host registers, is beaten, goes late, expires and
registers again, each beat measuring its free cores and a veto. A grant takes a fitting host
that is live, not vetoed and has room by its leases and by its measure, and writes the host and
a fence (the lease id); a placement after the grant may be refused, which releases the lease
with nothing sent, and one refused because the host did not answer marks the host away to the
grant until its next beat (F-394; one refused with the host answering marks nothing); a run
is granted no host where its own lease is (F-399), nor, alone, one where a lease of its copy
is, another run's alone (F-400) or not (F-402; every lease carries its copy); a host
that expires after its job was sent loses that lease to the run, which
is granted again only then and only while its caller waits; a result is written only under the
run's current fence. Ranking is any choice among fitting hosts, and the model holds whether the
beat is pushed or pulled. Invariants `ResultIsNewest`, `FitsNeeds`, `WholeAlone`, `RoomHolds`
and `NoDoubleGrant`; action properties `NoGrantToExpired`, `NoGrantUnderVeto`,
`AwayOncePerBeat` (a run refused away on a host is not granted it again before the host's next
beat, read from a record of those refusals the code does not keep), `NoGrantBesideOwn` and
`RegrantOnlyAfterExpiry`; liveness `QueuedIsAnswered`. A constant `Shape` gives run 2 host a
whole (`"whole"`, every configuration but six) or run 1's needs (`"shared"`), so that two
runs' leases can meet on one host for `RoomIgnored` (F-399), or run 1's needs in run 1's copy
(`"copy"`, F-400: two runs of one agent, `slow/Pool_Copy` and `Break_Pool_RunOnly`), or that
with run 1 not alone (`"mixed"`, F-402, `slow/Pool_Mixed` and `Break_Pool_CopyUnwritten`).
The one copy refusal left is a lease released past the bound with its end unread. Breaks: `NoFence` (a lost host's late
result overwrites the newer one), `GrantExpired`, `RegrantEarly`, `WholeShared`, `VetoIgnored`,
`PlaceKeepsLease`, `NeedsIgnored`, `RoomIgnored`, `ReleaseEarly`, `AwayUnmarked` (a placement
refused away marks nothing), `BesideOwn` (the grant does not read the copy's leases) and
`RunOnly` (it reads only the run's own, F-399's rule) and `CopyUnwritten` (a lease of a run
not alone carries no copy, F-400's rule). The ranking the model leaves a choice is
`Pool.Place.rank/3` (F-369), a pure function: it keeps the hosts that fit the needs, are not
vetoed, keep a whole run alone, hold fewer leases than their `runs:` (F-820), and have room
by their leases and by their measure less the grants since it (the model's `Fits`, `Alone`,
`DeclaredRoom` and measure), and orders them by
the median of the run's own times there, else the median over every host scaled by cores,
else by free cores. The `Scheduler`'s grant of a `where: :pool` request (F-370) is the model's
`Grant`: it reads only a fresh beat (`age` 0, before `late_at`), so a late host takes nothing
until it is beaten again. A lost lease of a host that never answers is released once the host
has been expired for the pool's `lost` bound (`Gone`, `ReleaseLost`), the bound standing for
the promise that every job sent there has ended by its own timeout; `RunningKeepsLease` (a
lease whose job may still run is never released) is its rule, and `Break_Pool_ReleaseEarly`
fails it. The shape `"held"` (F-465, `Pool_Held`, `slow/Pool_HeldLiveness`) asks run 1 alone,
which fits either host, and lets the operator hold host a (`Hold`), keeping its work or ending
it, release it (`Release`), and the `Scheduler` restart at any step (`Restart`, which reads the
hold rows again). Action properties `NoGrantWhileHeld` (no grant goes to a held host, through a
restart too), `KeptUnlessEnded` (a lease is marked to end only by a hold that asks it) and
`LostOnlyByHold` (a waiter is told `lost held` only for a job a hold ended); liveness `StopEnds`
(a job whose lease is marked to end does end) beside `QueuedIsAnswered`. The step `Drained`
(F-716) says a held host drained; invariant `DrainedIsIdle` (it is said only while no lease on
it is unreleased, and stays true until its release). Breaks: `GrantWhileHeld` (the grant does
not read the hold), `HoldInMemory` (a restart loses it) and `DrainEarly` (drained is said with
a lease still open).
The shape `"faster"` (F-904, `Pool_Faster`) has three runs: run 1 fills the fast host b, run 2
may leave the slow host a for it, and run 3, with no history, names a. What the estimates say is
a free choice (`worth`), so the rules hold however wrong they are. Invariants `WaitIsBounded` (a
run past its bound takes the free host), `NoWaitForOut` (none waits for a host out for more than
its room) and `OthersPass` (a run held back holds up no other); action property
`FasterIsWaitedFor`. Breaks: `WaitPastBound`, `WaitForOut`, `HeldBackBlocks` and `SlowAtOnce`.
A whole run's turn (F-969) has three shapes, whose small runs ask again as soon as they end:
`"turn"` (`Pool_Turn`, one host and a landing), `"turns"` (`Pool_Turns`, two hosts, one of which
may be held) and `"load"` (`Pool_Load`, two hosts, one with load from outside the pool).
Invariants `KeptForWaiting` (a host is kept only while a whole run past its bound waits),
`LandingPasses` and `OneKept`; action property `KeptTakesNone`; liveness `WholeIsServed`, which
assumes that the holds settle and that one landing comes. Breaks: `NoTurn` (no host is kept),
`TurnOutlives` (one stays kept when its request is gone) and `LoadHeld` (the loaded host stays
kept).
Each host declares labels (`HasOf`: `"postgres"` on a, `"browser"` on b) and each run needs
some (`NeedHas`), part of `Fits` as `Covers` (F-613). The shape `"labels"` (`Pool_Labels`,
one lease id; `slow/Pool_Labels`, two) is `"shared"` with run 1 needing the label only a
declares, so b fits run 1 in every other need. Action property `GrantCoversLabels` (a grant
goes only to a host whose labels cover its run's); break `LabelsIgnored` (the grant reads the
other needs but not the labels). The shape `"member"` (F-635, `Pool_Member`, `MemberSpec`)
asks run 1 alone, needing the label only a declares, lets the operator hold a and a quiet
window start there that opens before run 1's deadline (`quiet` `"soon"`) or after it
(`"late"`). `InTime` is the rule above: a member may still take the run when it fits, is not
held, and is in no window that opens after the deadline; a missing beat or an away mark does
not bar it. Only this shape reads it, and in it the deadline is not fair: it may be an hour off.
Action properties `AskedInTime` (a run asked with no member in time is refused at once, never
queued) and `NoMemberOnlyNoneInTime` (a run is refused `no_member` only when no member is in
time); liveness `NoSilentWait` (a run is never left waiting with no member in time). Breaks:
`SilentWait` (such a run waits for its deadline, as the field case's did) and `EarlyRefuse`
(a run is refused as soon as no member takes it now).

`HostQuiet.tla` (F-621) models a pool member's quiet window: a remote member a, which the
operator may hold, and the workstation as a member, each with room for one run and one window
that comes, holds and passes as time does; one run that asks, and one that may already run on a
when a window starts there. The `Scheduler` serves its queue only at a cue that an event sets
(an ask, a lease's end, the `interval:` tick), and a window's end sets none. Action properties
`NoGrantClosed` (no new grant goes to a member held or inside its window) and
`WindowKeepsWork` (a window's start ends no work); liveness `WakeAfterWindow` (a request with a
member whose window passed, neither held nor full, is granted at the next serve, which the tick
brings, unless its deadline comes first). Breaks: `QuietIgnored` (the grant does not read the
window), `NoTick` (a pool with a window and no `interval:`: the wake after the window is lost)
and `EndAtStart` (a window's start ends the work on its host). Whether a window holds a given
time, in its zone and across midnight, is `Pool.Quiet`'s pure function and its tests'.

`Clone.tla` (F-372, F-386, F-408, F-411) models one `Jobs` instance's databases on a pool host
(`Jobs.run/6`'s `db:`, `Jobs.Database`): three runs over two migrations digests or an empty
clone (from `template0`, past the build and the template's lock: `EmptyBuildsNothing`), each run's
template built once through a build database whose create only one run wins (another is refused
`template_busy`), a stale check that builds again and drops its build at the rename, the clone
before the start, the extra databases a running job makes under its prefix (two of the runs
share one, as two ids that hash alike), the drop of the prefix and the clone once the row holds
the end, a restart with its sweep, which also drops every prefix with no open run and retires
any template but the one last used, and rows removed. Invariants `CloneBeforeStart` (a running
job's clone is there), `NoSharedClone` and `NoExtraWithoutClone` (a prefix's databases are
there only while a run of it holds its clone); properties `TemplateImmutable` (a template is
put in place whole and never replaced while there), `TemplateKeptWhileUsed` (a template a run
may yet clone from, or the newest, is never dropped), `ExtrasKeptWhileRunning` (no other run's
drop takes a running job's extras), `CloneFromTemplate`, `DropAfterEnd` and
`SweepDropsOrphans`. Breaks: `Shared` (the clone named for the digest), `DropEarly` (the clone
dropped while its job may run), `RetireAnytime` (a template retired away from a start),
`CloneOnly` (the drop and the sweep take the clone alone) and `PrefixTaken` (a clone made while
another run of its prefix holds one). The shape Hosts (F-713) grants each run a host with a
server or one without, and run j1's `db:` is conditional (`when: :host_has_server`):
`CloneOnlyWithServer` (no clone on a host without a server) and `UnconditionalNeedsServer` (a
run whose `db:` is not conditional starts only on a host with one), with `CloneBeforeStart` now
for a run on a host with a server. Breaks: `CloneWithoutServer` (a conditional run takes the
database steps whatever its host) and `SkipWithServer` (a read of the server not answered is
taken as no server, so a run on a host with one starts without its clone).

`HomeMove.tla` (F-470) models `mix caf.move`'s run over its journal (`HomeMove`,
`HomeMove.Journal`, `HomeMove.Files`): two trees, each on the same filesystem as its new place
or not, moved by a rename or by a copy under a partial name, synced, then renamed; the
rewrite's files written in batches of temporaries, synced, renamed and synced again, and done in
part by a run that dies; a power loss that loses what was not synced (F-896); the repair
with its repack of hard-linked git objects, the chown that leaves another
hard-linked file alone, the verify of every owner, and the removal; runs that die
anywhere; the run's hold of the homes' locks, and the operator who starts the tree again at any
time the hold allows and stops it; a write at an old place after its tree moved, which the
operator deals with when the remove refuses it. Before a tree's first copy across filesystems,
on a filesystem type allowed by name (btrfs), the run lists the old place (each entry's path,
inode, ctime to the nanosecond, size and type), syncs that filesystem, and only then clones;
the remove deletes the old place when its list is equal, with no file read, and compares
digests otherwise (F-910, `HomeMove.Listing`). The kernel moves a ctime at a write through a
shared mapping only when the page was clean, and the sync cleans it; tmpfs has no writeback, so
it keeps the digest. Invariants `NoLoss` (each tree is whole at one
place or the other), `JournalTrue` (the journal never holds a step not done), `ActsDrained` (no
step works while the tree runs), `CopyOnlyAcross` and `NoLostWrite` (the remove never deletes
such a write), `VerifiedOwned` (a verify passed only with every file owned) and
`ObjectsRepacked` (the chown never meets a hard-linked git object), `ActsRepairable` (no step
works while a checkout git cannot read stands, F-907), `NoTornFile` (no file's
name holds bytes a power loss took), `TempsBounded` (at most one batch of temporaries stands)
and `NoTornCopy` (no tree's new name holds a copy that is not whole); properties `SecondRunNoOp`
and `Finishes` (each tree ends at its new place
alone). Breaks: `JournalFirst` (a step's end journaled before its work), `RemoveUnverified` (the
old place removed before a verify passed), `CheckOnce` (the drain checked only at the first
start), `NoHold` (the lock checked and let go, not held), `RemoveBlind` (the old place
deleted whole), `NoRepack` (the repair repacks nothing), `VerifyBlind` (the verify reads that
the chown ran, not each owner), `RenameBeforeSync` (a batch renamed before its sync),
`StraysKept` (a run keeps an earlier run's temporaries), `CopyUnsynced` (a copy never synced),
`CopyRenamedFirst` (a copy renamed before its sync), `CheckGitLate` (the checkouts left to
the repair), `ListUnsynced` (the clone with no sync after the list), `CtimeAnyFs` (the list
trusted on any filesystem) and `RemoveApart` (an entry on another device, which the copy
skipped, deleted with the rest). The design never removes such an entry: the removal refuses
the old place by its name first, and its delete (`find -xdev -delete`) never enters another
device.

The short stop (F-911) adds the `prove` and the `seal` before the verify. The `prove` passes
only when what an app reads at its start is right; a constant `Unproven` starts the model with
it wrong, which the operator mends. The `seal` renames each old place a copy left; a write at an
old place after it makes the place again (`remade`). Invariants `StartedProven` (no app starts
after the seal unless the prove held) and `RemovedWhole` (a copied tree is whole at its new place
when its old place goes); properties `SealSeesRemade` (the seal is journaled only with no place
made again) and `RemoveSeesRemade` (the remove deletes no place made again). Breaks: `LetGoEarly`
(the hold let go at the prove, before the seal), `StartUnproven` (the prove passes whatever it
reads), `RemoveBeforeVerify` (the remove runs at the verify), `RemadeOld` (the seal does not look
for a place made again) and `RemoveRemade` (the remove does not).

`Boxes.tla` (F-163) composes the seven boxes by their contracts ("Contracts and one composed
spec"). Each box is only what it promises and what it assumes: `Sessions`' agent row, its
process outside the BEAM, its turn, its stop, its `hand` and its press, and the agent process's
memory and budget; `Mailbox`'s mark and settle by evidence; `Prompts`' row of a dialog's
prompt and of a `restarts` prompt; the `Scheduler`'s seats; the `Ledger` as `Claim.tla`,
instanced whole; a parent's fix through `Team`, and the `Watch`'s healer through the same
claim. `Hosts` adds nothing to the interactions named, and is left out. One addressee lives the
whole life; any other agent only takes a seat, runs and ends, and shares nothing else. It
checks a delivery during a move (`NotCutByStop`, `OnlyToItsProcess`), a lease across a dialog
(`LeaseWhileLive`, `SeatsHold`), a prompt across a restart (`OneAnswer`, `KeptAcrossRestart`),
a remedy racing a fix (`OneActPerState`, `NeverWorking`), and one agent's restart and the whole
one (`OneProcess`, `AtMostOnce`, `OwnBudget`; liveness `Escalated`), each with a
`Break_Boxes_*` configuration, and liveness that a dialog passes, an ended lease is released,
a row in flight settles and every claim ends. Each contract spec's header names the
properties it exports as its box's contract and how they imply what `Boxes.tla` assumes, or
where they do not (F-163's findings). Its prompts and its healer are the seams of B1's later
parts.

The restart per agent (F-164). `Start.tla`, `Delegate.tla`, `Dialog.tla` and `Move.tla` each
gain `RestartAgent`, one agent process's crash and its supervisor's restart in one step,
beside the whole restart and bounded with it by `MaxRestarts`: that agent's memory goes (its
calls under way, a setup its reaper ends, its cue, its press tasks, its stop's idle read, the
hand of a row under way), and its row, its process outside, `Recoveries`' claims, the other
boxes and the other agents run on; its init re-adopts by the steps the whole restart's does.
`Delivery.tla`'s `AgentCut` is that cut of a hand, its write gone or not, with the mark kept
(Break `AgentCutUndoes`); `Move.tla` and `Delegate.tla` cut a hand to the session and to the
parent by it. In `Delegate.tla` a delegate's restart also cuts `Sessions`' start under way,
whose row is adopted, an orphan for `Recoveries` when the crash fell between the hold and the
line. There too the owner's promise behind every lease is a property, `WorkEndedIsFree`:
work `Delegates.Work` says ended has no process (Break `StatusEndsWork`), or, for a finished
delegate whose seat is free (F-301), one that idles; `NoTurnWithoutGrant` says a turn a row
starts in it runs only under a lease granted for it (Breaks `NoGate`, `NoClosing`,
`AskWhileFree`, `RefusedOpens`, `SeatInMemory`; `Delegate_Seats`). `Boxes.tla`'s
header maps each effect of its `RestartAgent` to the step that checks it. With one agent,
`Start.tla` and `Dialog.tla` reach the same states as before; the build note has the counts.

`Prompt.tla` (F-167) is the `Prompts` box's contract ("Prompts"): a row opened once per owner
state, answered once by its rightful answerer (a person, the app's decider for its kinds, the
asker's parent for `permission`, `plan` and `elicitation`), the answer checked on the row read
before its claim (`Claim`), marked `answering`, handed to its owner and settled by the owner's
answer or, after a restart, its evidence; a deadline that takes a declared default or expires
the row; a held request's owner as `Hold` (one response, its deadline, its holder's death);
the `stop_cap` hold at Claude Code's cap with the override as the environment's act; and a
`restarts` prompt past an agent process's budget. Invariants `OneAnswer`, `OnlyRightful`,
`NotAfterDeadline`, `DefaultOnlyDeclared`, `KeptAcrossRestart`, `NeverOverridden`; liveness
`PromptsEnd` and `Escalated`; each with a `Break_Prompt_*` configuration. `Dialog.tla`'s answer
and `Team.tla`'s ask are its instances: the dialog's mark is the prompt's row, and an ask opens
one and is answered by `AnswerNow`. Its header says how it implies `Boxes.tla`'s `pr` and `rp`.
F-179 added the parent's notice: when the asker is a delegate, one notice to its parent under
the prompt's key (`Notice`; `ParentToldOnce`, liveness `ParentTold`, Break `NoticeUnkeyed`),
also in `Boxes.tla` across both restarts on its dialog's prompt (`Boxes_Notice`, the constant
`Delegated`), and its header says that the code's prompt is its owner's row read by one
function, so the row's status here is that function's value.

`Limit.tla` (F-178) models an account's usage limit ("Usage limits"): the window that closes
and resets, agents interactive or headless whose turns end at it, Claude Code's own wait and its
menu, a person at the viewer, and the framework's record, gate, checked press, prompts and word
to go on, with a restart. Invariants `NeverSpends`, `GoOnOnce`, `MenuPressedOnce`,
`BoundedRetries`, `NoResumeOnLimited`; the action property `NoStartOnLimited`; liveness
`NoAgentLeftLimited` and `RecordRead`; each with a `Break_Limit_*` configuration. F-181 adds
the move: another account that has room or not, a delegate moved once per limit before a
reset more than `move_after` away (its claim on the row first), a main session only by a
person's answer of its `limit` prompt, and a move refused, failed, unknown or cut by a restart
left to that prompt; invariants `NeverMovesMain` and `MoveOnce`, with `Break_Limit_MoveMain`
and `Break_Limit_MoveTwice`, in `Limit_Move`, `Limit_MoveMain`, `Limit_MoveHeadless` and
`slow/Limit_MoveLarge`. Every earlier configuration sets `Others = FALSE` and keeps its state
space. F-187 adds `Delegates`' report of a headless delegate (`Report`): a result at a limit is
never one (`LimitNotReport`, `Break_Limit_LimitReport`, in `Limit_Headless` and
`Limit_MoveHeadless`); and `Read` keeps a `prompt` as it keeps an `unknown`, as the code does.
F-196 adds a start of new work (constant `Starts`): its owner picks its account on the
record, another with room taking it; refused at a limit, its row waits for the soonest reset
as a `limit` prompt, answered `wait` or `leave` or its default taken at the reset, then picked
again under the same row, waiting again for a newer limit; a restart keeps the row. Invariant
`StartPromptIsRow`, liveness `StartWaitEnds` (a waiting start is granted, here or on another
account, or left), and `NoStartOnLimited` still holds, in `Limit_Start` and
`Limit_StartMove`; `Break_Limit_NoRepick` (the start goes at its reset on the pick it was
refused by, so a newer limit read meanwhile does not hold it) fails `NoStartOnLimited`. Every
earlier configuration sets `Starts = FALSE` and keeps its state space.
F-932 adds the pick whose account checks could not tell (`PickUnsure`): a new start goes back
to its caller with no row, and a row picked again asks at the next tick until its bound, the
reset plus the margin plus `check_wait:` read from the row (`StartBound`, which a restart
keeps), then is given up `unchecked`. Invariant `GiveUpAtBound`; `Break_Limit_AskUnbounded`
(no bound) fails `StartWaitEnds`, and `Break_Limit_GiveUpFirst` (it gives up at the first
unknown) fails `GiveUpAtBound`.
F-191 models the move's own steps for a limited agent in `Move.tla` (`Limited`): a turn ended
at the limit (`HitLimit`, its rows given the limit's result), held by `Mailbox` as a stopping
row is and read as ended by the move's stop alone (`NoRowIntoLimit`,
`Break_Move_LimitIdleForAll`); the word stored first (`WordStored`), and a resume at the limit
carrying a row as its first (`LimitResumeCarriesRow`, `Break_Move_WordAfter`); a process gone
at its limit moved with no drain and no stop (`LimitMove`); a copy or resume refused leaving it
gone (`Back`), never resumed on the account at its limit (`NoResumeIntoLimit`,
`Break_Move_BackIntoLimit`); in `Move_Limit` and `Move_LimitLiveness` (`LimitMoveSettles`).
Every earlier `Move_*` configuration sets `Limited = FALSE` and keeps its state space.
F-193 models a headless session's move (`Headless`): with no row due or in flight at the
resume, the `Mover` stores a word of its own first (`OwnWord`), so every headless resume
carries a first line (`HeadlessResumeHasLine`, `Break_Move_BareHeadless`, in `Move_Headless`
and `Move_HeadlessLiveness`, with `DrainedParentMoves` and `RowsArrive`); every other `Move_*`
configuration sets `Headless = FALSE` and keeps its state space.
`Boxes.tla` composes its contracts (`MaxLimits` above 0 only in `Boxes_Limit`): the
`Scheduler`'s gate and `Mailbox`'s mark against a `limited` turn, with a dialog, a stop and the
restarts, as `NoStartOnLimited` and `NoRowIntoLimit`.
`Inlet.tla` (F-249) models the `Inlet`'s queue: two callers, each call with its deadline and
its own bound. A call starts only while its bound fits before its deadline
(`StartsInTime`, `Break_Inlet_StartLate`), and one still queued at its last start is answered
busy while another runs, so every caller has its answer by its deadline
(`AnsweredByDeadline`, `Break_Inlet_InProcess`).
`Stall.tla` (F-503b) is the whole tree's liveness: each delegate's waiting start, turn, screen,
report, menu and mailbox, with the environment free to change rooms, garble screens and draw
menus. `NoSilentStall` says a delegate that cannot move has a way out a parent or person can
take (an open prompt, a stop, an interrupt) until it moves; `StartsOnRoom` says a waiting start
starts once an account has room; `HeldShown` and `NoSilentExpiry` say a held mailbox is shown
before its row is given up on; `PromptOwnerLive` says no prompt outlives its owner. Each 8 Dec
behavior is a Break that fails: `StopRefusedWaiting`, `StopUnreadable`, `NoRecheck`,
`PromptOfEnded`, `HeldHidden`. The usage limit's own steps stay in `Limit.tla`.

`StartQueue.tla` (F-646) models a delegate's start whose lease is queued, through restarts of
`Delegates`: the row keeps the start's request while the lease is queued, a restart empties
`Delegates`' memory and its mailbox, the `Scheduler` refuses a dead requester's entry, and
`Delegates` takes up each row that still keeps its request at its start. `NotLost` says a
start is refused `interrupted` only when a restart cut its call; `OneLive` says a name has at most one live row; `KeepsPlace` says no grant passes a request first asked
earlier; `Told` says every start leaves `starting` and its parent is told. Breaks:
`RestartForgets` (the behavior before F-646), `SecondStart`, `NewPlace`. Since F-757 a busy store
may answer a call of `Sessions` or empty a wait from `Delegates`' memory (`StartQueue_Busy`);
`BusyUnknown` and `NoReask` are the behavior before.

`JobQueue.tla` (F-725) models the durable job queue ("The job queue"): rows that are asked,
granted under a fence, claimed, beaten, finished, withdrawn, swept and released past a lost
host's bound, through restarts of the node, holds and expired beats, and the turn of a heavy
run among landings. Shapes `Turn` and `Streak` (one slot, a heavy run and landings, at
`LandingRun` 1 and 2), `Pool` (the workstation and a pool host, with a landing and a delegate
start) and `Restart` (two heavy runs on one slot, a light run on its own class). Invariants
`NoDoubleGrant`, `SlotCapacity`, `NoLostJob`, `KeepsOrder`, `HeavyServed`, `LandingFirst` and
`SaysWhy`; action properties `NoGrantHeld` and `NoGrantToGone`; liveness `Served` and `Ends`.
Breaks: `NoFence`, `ShortBound`, `LostReleasedEarly`, `CountGrantedOnly`, `QueueInMemory`,
`RestartNewPlace`, `LandingStarves`, `GrantHeld`, `GrantNoOwner`, `NoWithdraw`. The pressure,
budget and reserve checks are left to `Schedule.tla` until the migration's unit 8.

`Digest.tla` (F-737) models digests and wakes ("Digests and wakes"): rows of a fixed, a
configured and a news class to one addressee, its turns (ended, running, and ended with its own
chain open), a move, its end and a restart of `Mailbox`. Time is counted in ticks of the
addressee's available time, and moves only once `Mailbox` has done what is due. Shape `Design`
(three rows, a period of two ticks and a max hold of three). Invariants `NoneLost`,
`DeliveredOnce`, `NoUrgentHeld`, `InBound`, `NoWakeWhileRunning`, `ChainHeld` and
`NewsNeverRaw`. Breaks: `HoldInChain`, `ConfigOnly`, `NoMaxHold`, `TimerInMemory`,
`WakeWhileRunning`, `WakeInChain`, `RawRide`, `SettleByAddressee`, `EndSilent`,
`PickSending`. The transports and their evidence stay `Delivery.tla`'s.

**The remodel's model** (F-115). Each mechanism is written once, and the specs above are
reshaped around three new ones, in R4 and R6, before the code they describe:

| Spec | What becomes of it | What it checks |
|---|---|---|
| `Shell.tla` | kept as it is | as above |
| `Agent.tla` | kept; instances `Claim` for `Recoveries`; the comments that say `/exit` go | as above |
| `Start.tla` | kept; `StopAsked` is SIGTERM once idle; `Recoveries`' end of an orphan by pid and start time is the same `KillsOwnOnly` (both F-118); the end instances `Claim`, its state the row's record and a person's clears, and a KILL may fail: the row then waits for a person, whose clear lets the end run once more (F-128) | as above, and `TermsOnlyIdle`, `OrphanEnds`, `LateStopEnds`, `OneEndPerState`, `NoEndOnCutOffClaim` |
| `Copy.tla` | kept; instances `Claim` for the forward's reopen; the forward (about 230 lines) may split into its own spec when it next changes | as above |
| **`Claim.tla`** (new, R4, about 60 lines) | the claim before an act: once per state, acted on only while current, cut by a restart; the rule of `Acts` | `OneClaimPerState`, `OneActPerState`, `NoActOnCutOffClaim` |
| **`Hold.tla`** (new, R4, about 80 lines) | a held request answered once by its named decider, its deadline, its holder's death, a restart | `OneResponse`, `LateDropped`, `OnlyNamed`, `RequestsEnd` |
| `Intake.tla` | the events half kept; the holds become four `Hold` instances: `permission`, `tool`, `stop`, `waiter`; `slow/Intake_Large.cfg` sets `MaxCalls` | as above, and one waiter per session, due text held while none waits |
| **`Delivery.tla`** (new, R6, about 450 lines) | `Mailbox`'s one mark and settle over the transports `stream`, `waiter`, `typed` and `call`, each with its restart policy; restarts; a resume; a move across accounts | at most once; only into an ended turn and to the current process; in order per sender and addressee; a reply or a notice once, never both; a report is the reply to the brief; settled against the copied transcript after a move |
| `Stream.tla` | its transport kept (offset, spool, FIFO per process, requests); its message state becomes the evidence `Delivery` reads | as above, less `IntoEndedTurn` and `ReplayedOrFound`, which move to `Delivery` |
| `Delegate.tla` | shrinks to the protocol: rows first, the cap, resume once, a second kill, the report handed to `Mailbox`; `DeliveryTyped` and the report's `sending` go | the start and resume properties; `ReportArrives` through `Delivery` |
| `Team.tla` | shrinks to `Grants`, the operator and services' owners; claims by `Claim`, messages by `Delivery` | the edges, who fixes, owners |
| `Move.tla` | rewritten (R6): the end by SIGTERM once idle, a restart of the framework, `Delivery`'s waiter across the move | as above, and nothing delivered to the old process, once to the new |

Until R4 and R6 land, the specs above say what they say today; where one still models a typed
delivery or an end by `/exit` (`Delegate.tla`'s `DeliveryTyped`, `Team.tla`'s, `Move.tla`'s
end), "Delivery into a main session" and "Ending a session" are the design, and the spec is
behind it. `Start.tla` took the end by SIGTERM in R3 (F-118). The model stays about 5,400 lines.

**What the code relies on and a spec will own** (F-115, section 3):

| Property | Owner |
|---|---|
| a message or a report in flight during a move across accounts: held while no waiter is connected, delivered only to the new process, once, settled against the copied transcript | `Move.tla`, with `Delivery`'s state (R6) |
| the waiter: one per session, due text held until one connects, answered at most once, its timeout, a restart that cuts it, the typed write when there is none | `Hold.tla` (the `waiter` kind in `Intake.tla`, R4) and `Delivery.tla` (its transports, R6) |
| a report and a reply keyed by uuid across a resume, with the brief, a resume and a message together | `Delivery.tla` (R6) |
| `Mailbox`'s order with a resume: per sender and addressee, an undelivered row resent first under its uuid | `Delivery.tla` (R6) |
| who may answer a dialog: the decider a hold names, under the claim of `Acts` | `Hold.tla` (`OnlyNamed`) with `Claim.tla` in `Team.tla` (R4) |
| the operator answering dialogs or moving a session | `Team.tla` (the operator) and `Move.tla` (R6) |
| launch narrowing across a resume | `Delegate.tla` (the resume gives the same options) |
| the fault ledger: every act a row, once per state, interrupted by a restart | `Claim.tla` (R4) |
| `Move.tla` with a restart of the framework | `Move.tla` (R6) |
| `Stream`'s claim ended by `Recoveries` | `Stream.tla`, with `Claim.tla` (R4) |

Code emits traces where it can, and a trace spec checks them; a trace cannot show a missing
guard, so the specs are also reviewed against the code.

## Open in Ghostty

It works like a link with a target, and the framework keeps no state for it. It uses Ghostty's
AppleScript (Ghostty 1.4.0, macOS):

1. Find the session's tmux clients: `tmux -L <server> list-clients -t =<session> -F
   '#{client_tty}'`.
2. If a Ghostty terminal has one of those ttys (Ghostty 1.4.0 terminals expose `tty`), `focus` it
   and `activate`: the press reuses that window.
3. Otherwise run `new window with configuration`, whose `command` is `tmux -L <server> attach -t
   =<session>`. This is the first press, or the first after the window closed, since closing it
   ends that tmux client.

Two other ways don't work:
- `ghostty +new-window` is not supported on macOS.
- `open -na Ghostty.app --args -e …` starts a separate Ghostty app, whose windows AppleScript
  cannot see.

Each failure is its own answer, and none falls back to another way:
- Automation not granted (Apple Events error -1743): a one-time macOS prompt for the
  framework's process.
- More than one Ghostty instance running.
- The session missing (`has-session` is checked first).
- A press from a phone, which opens the window on the Mac.

Ghostty's AppleScript is a preview, so the framework pins the Ghostty version it was tested
with. Every agent's session is on the workstation, so a window always attaches locally.

## Usage limits

An account, not an agent, reaches a usage limit, and the framework takes it as the account's
state with bounded remedies (F-178, `Limit.tla`). Limits are routine: 170 hits in one
workstation's transcripts, 94 of the five-hour window and 76 of the weekly one. Once, two
builders sat at Claude Code's limit menu for two days: nothing read the limit, nothing told a
person, nothing went on at the reset, and the app started more agents on the same account into
the same wall.

**What Claude Code does** (2.1.322; measured, or documented with its names checked in the
pinned binary):

- A turn that hits a limit writes one transcript line: `type: assistant`, `isApiErrorMessage:
  true`, `error: "rate_limit"`, `apiError: "usage_limit_reached"`, `apiErrorStatus: 429`, and
  `quotaLimits` (`status: "rejected"`, `resetsAt` in epoch seconds, `rateLimitType`
  `five_hour` or `seven_day`, `overageStatus`, `overageDisabledReason`, `isUsingOverage`), the
  same under `apiErrorParams.rate_limit_info`. A `turn_duration` line follows. Only a rejection
  writes `quotaLimits`. The `StopFailure` hook fires at a turn an API error ended, matcher
  `rate_limit`, with `error`, `error_details` and `last_assistant_message`.
- Interactive, with the setting `autoContinueAtUsageLimit` on and the reset under 24 hours
  away, the session waits ("Continuing automatically at … · Esc to cancel") and at the reset
  goes on with the same turn, no message resent; at most three automatic continuations, then
  the menu. Esc or an exit ends the wait, and a resume does not start it again. The Notification
  hook's `quota_auto_resume_fired`, `_stale` and `_disabled` fire at the wait's end. Otherwise
  (the setting off, the reset 24 hours away or more, as a weekly limit's usually is, or a model
  family's limit) the menu shows: "Stop and wait for limit to reset" (the session idles until a
  prompt), "Wait here, then continue automatically", and usage credits, which spend money where
  the account allows them.
- Headless, there is no wait: the turn ends with the limit, or a request blocks up to
  `CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS`. The stream carries a `rate_limit_event`
  whose shape is not documented.
- The status line's JSON has `rate_limits.five_hour` and `.seven_day`, each `used_percentage`
  and `resets_at`. Usage credits are turned on per account or per organization on the web; no
  setting of Claude Code forbids them, and the record's `overageStatus` says whether this
  account may spend.

**The evidence and its one reader.** `Usage` is the one reader of an account's limit. It takes
the record from any agent on the account: the transcript line (`Transcripts`, every mode), a
headless stream's `rate_limit_event` (`Stream`), and the status line's numbers, a window at
100 % with its `resets_at`. The `StopFailure` hook's input carries no reset and fires at most
sometimes headless (F-181's new-1, decided): it is evidence of the agent's turn only, as the
stream's `result` with `api_error: "usage_limit_reached"` is, never of the account's reset. Its reading per account gains
`limited_until` (the reset), the window, `can_spend` (from `overageStatus`: true only for a
value that says credits are on) and the evidence it came from (the agent, the line or the
event). A later reset or a newer record replaces it; each record is a fact in the `Ledger`.
`Usage` cues `usage:<host>:<account>` as before, which now reaches `Sessions` and `Mailbox`
beside the `Scheduler`.

**The account's state.** Limited until `limited_until`. The `Scheduler`'s budget check already
refuses a spent window at once with `retry_at` its reset ("A lease"); the record is that spent
window, exact where the status line's reading may be hours old, so no start, resume or heavy
lease is granted on the account until then, in any class, and a refusal is `{:refused,
{:allowance, retry_at}}` (`NoStartOnLimited`). New work (a start, a resume that must leave its
account) picks among the usable accounts only, prepared, logged in (`Logins`) and not limited,
the one with the most room in the tighter of its two windows (`Usage.pick/4`, decided by the
operator, F-181); a running agent moves only as "The move" below says. `AccountPick.tla` models
candidate rules for this pick, none of them built: the most room (today's), the soonest reset
first, the soonest reset with a hysteresis, and a home account per main. It also models
compaction at a move, on the old account while it has room and on the new one when it is
limited. F-684's build note compares them on recorded usage.

**The agent's state.** `Sessions`' turn function answers `limited` (the window and the reset)
for an agent whose turn ended at a limit, until a turn of it runs after the record: never idle,
never stuck, and `limited` is not an ended turn. The remedy's phase is a field of the agent row,
as a move's is, so a restart reads it again. `Mailbox` hands no row to a `limited` agent before
the reset (`Boxes.tla`'s `NoRowIntoLimit`): a row would start a turn that hits the limit again.
Every action below is decided on the newest record and the screen read before it
(`Limit.tla`'s `Current`): a record read late never makes a press or a word go.

**The remedies**, each a row before it acts, once per limit:

| The agent shows | The framework | Its bound |
|---|---|---|
| Claude Code's own wait | watches: a turn after the reset clears `limited`; the wait ended with no turn (Esc, an exit, `_disabled`) is taken as the menu's stop; the wait still shown at the reset plus a margin (`_stale`, or nothing) is a `limit` prompt | sends nothing into the wait |
| the menu, the account unable to spend | presses "Stop and wait for limit to reset" at once, found by its label, checked on the screen in the same step (`Inlet`'s checked press, as a startup dialog's) | once per menu shown; a press whose outcome is unknown is never sent again, and the menu still shown after it is a `limit` prompt, whose answer clears that press once (`MenuPressedOnce`) |
| the menu, the account able to spend | opens a `usage_credits` prompt: "stop and wait" or "use credits"; its default at its deadline is the stop; the answer is pressed as above | credits only by a person's answer (`NeverSpends`) |
| a headless turn ended | nothing until the reset; a delegate's limited result is not its report, and its exit is not a kill (F-187) | — |
| a delegate on an account whose record (any agent's evidence) has its reset more than `move_after` away (default 2 hours, the config's), its own turn at the limit or not, another usable account with room (F-416b) | one move through the `Mover` ("The move" below) | once per limit, its claim in `Acts` first (`MoveOnce`); refused, failed or unknown, a `limit` prompt |
| a screen the reading cannot place (a footer that says a turn runs, a dialog of another kind, a look that fails) | reads it again on a timer; past `look_after` (default 5 minutes, the config's) the `limit` prompt from the record alone, offering the move where the reset is far and another account has room (F-416a) | never waits on the screen past the bound (`LookEnds`); a main moves only by its answer or its prompt's deadline |
| at the reset, for each `limited` agent whose own wait did not go on | writes on its row that a word is owed, then stores one word to go on in `Mailbox` under the key `limit:<agent>:<resets_at>`; `Mailbox` hands it into an ended turn, or by `launch` as the prompt of a resume when the process is gone, under a lease the gate grants | at most one word per agent per limit, none to an agent whose own wait went on (`GoOnOnce`); past three go-ons in a row that each hit a limit again, a `limit` prompt in place of the fourth (`BoundedRetries`) |

The go-ons in a row are counted on the agent row and start again when a turn ends by itself or
a person answers. A delegate's resume that carries the word is not the resume after a kill:
it does not count toward `Delegates`' one. After a reset every `limited` agent goes on, moves,
or is left by a person, unless only a person may end it (`NoAgentLeftLimited`, F-441): the
menu still shown after a press whose outcome is unknown, Claude Code's own wait still shown,
the prompt of a live screen the healer could not place (F-441c), or the prompt past three
go-ons in a row. An open prompt alone is no such case.

**What is a person's**: usage credits, only by the `usage_credits` prompt's answer and only
where the account allows them; the `limit` prompt's answer (go on now, move to another account,
or leave it), opened on the agent row by the healer (`Limits`), which an answer before its
deadline decides (F-441, below); and anything a
person does at the viewer first (an Esc, a menu's option, a prompt typed), which the next screen
read takes as it finds it and which withdraws the prompt it answered. The `limit` prompt of a
start refused at a limit, its owner's row (F-196), keeps its deadline and its default, the
wait; its answers are `wait` and `leave`.

**The move** (decided by the operator, 21 Nov; `Limit.tla`'s `Away` and `MoveAct`, F-181). A
limited delegate moves on its own: when its account's reset is more than `move_after` away and
another usable account has room, the remedy is one move through the `Mover` (drained, ended,
the conversation copied, resumed on the other account under its name and session id),
recorded in `Acts` before it acts, at most once per limit. A move refused or failed leaves it
limited on its own account, waiting, with a `limit` prompt; one whose outcome is unknown, or
whose claim a restart cut, is that prompt too, never a second move. An account able to spend
credits is never counted as having room by its credits. A main session never moves on its
own: its account's one `limit` prompt (F-416c, decided by the operator) lists every main
whose move is due, each ticked to move to the account with room, and only its answer or its
deadline moves one (`NeverMovesMain`). A main joins it at `idle` or `own`, or at `look` past
its bound (F-416a), never with a prompt of its own beside it (`OnePrompt`). The answer is the set
of mains to move: each moves once through the `Mover` (`AccountMoveOnce`), and the others wait
as by "go on"; `wait` moves none. Unanswered `main_move_after` (30 minutes) after a main joined
it, each such main moves while another account has room; with none, it waits and goes on at
the reset (F-441). The move is a remedy on the healer's allow-list (`move`), as `press_stop` and
`go_on` are.

Every delegate moves, not only one whose own turn hit the limit (F-416b, decided by the
operator). `Usage`'s record of an account, from any agent's evidence, marks each running
delegate on it that has no limit of its own `limited` until that reset: the row's `usage_limit`
with no line of its own, marked as the account's (`account`), its step `idle`. A message sent
to such a delegate is held by `Mailbox` until the reset or the move, as any row to a `limited`
agent is (`NoRowIntoLimit`), and goes to the delegate on the other account once it moved. The
healer moves it once its turn reads ended, through the `Mover`, with the claim key
`limit_far:<agent>:<until>` as any; a running turn ends by itself, or at the limit, and then
the delegate's own record moves it with its word. A delegate moved on the account's record has
no word: it has no turn to go on, and a headless one gets the `Mover`'s own (F-193). Moved, its
mark clears; not moved by the reset plus the margin, the mark clears there with no word. With
no other account that has room, nothing moves and the row says why. A delegate at `look`
whose move is due is moved before its screen is read. Mains are unchanged here.

How a limited agent's move goes (F-187's new-1, decided; `Move.tla`'s `Limited`, built in
F-191). The healer stores the word to go on first, under the limit's key, held while the agent
is `limited` (a delegate's through `Delegates.go_on/5` with no resume of its own, a main's as
the notice it gets at a reset; `Limit.tla`'s Hold); the word says only that the turn stopped at a usage limit and
to go on, true whether the agent moved or waited (F-187's new-3), so a failed move's word at the
reset is the same row. Then the `Mover`, which takes the healer's claim as its own act:

- for `for: :move` alone, a `limited` turn is ended. An interactive session whose file does not
  read idle is read from its screen in its place (Claude Code's own wait or its menu, through
  the `Inlet`), and the SIGTERM ends the wait (F-181); a headless one's stream reads its turn
  ended;
- a row whose process is gone at its limit (a headless delegate exits at once) skips the drain
  and the stop;
- the resume carries the first row due, the word, as an interactive session's prompt by launch
  or a headless one's first line by stream (as `Delegates`' does, F-152);
- a copy or a resume refused on the other account leaves its process gone, never resumed on its
  own account, which is at its limit: the act failed, a `limit` prompt, and at the reset the
  word resumes it.

**The code unit's list** (one unit after this one, against `Limit.tla` and `Boxes.tla`):

1. **Settings per account**, written where the status line command is written today, in each
   account's framework settings: `autoContinueAtUsageLimit: true`, whatever the app's settings
   say. The hooks need no matcher of their own: `Intake`'s post every `StopFailure` and
   `Notification`, `quota_auto_resume_*` among them. A launch sets no
   `CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS` (F-181's new-2, decided): unset, a
   request at a limit already fails at once, and the bound acts only under
   `CLAUDE_CODE_RETRY_WATCHDOG`, with which a request retries for hours and reads as a turn
   still running. `ClaudeCLI`'s `env -i` keeps both out, as every `CLAUDE_CODE_*` a launch does
   not name.
2. **What each reader parses.** `Transcripts`: the assistant line with `isApiErrorMessage:
   true` and `apiError: "usage_limit_reached"`, its `quotaLimits` (`resetsAt`,
   `rateLimitType`, `overageStatus`), and whether a turn followed it. `Intake`: the
   `StopFailure` event and the three Notification matchers, each a fact of the agent's turn.
   `Stream`: the result that ends a turn at a limit and the `rate_limit_event`, by the shape
   measured. `Usage`: the fields above on its reading, from the transcript's line, the stream's
   event and the status line.
3. **`Screen`'s kinds** `usage_limit_menu` (its options by label, the selected one; the third
   is what the account allows, F-181's new-4) and `usage_limit_wait` (the time its notice
   names, "Continuing automatically at … · Esc to cancel"; a screen with it is never an ended
   turn, so no text is typed into the wait, F-181's new-3), from fixtures captured on 2.1.322,
   and `Inlet`'s checked press of the menu's option by label ("Stop and wait for limit to
   reset", checked after).
4. **`Sessions`**: the turn state `limited`, the phase on the agent row, the timer to the
   record's reset plus the margin, after which it reads the turn and the screen and acts only on
   what it reads; the `limit` and `usage_credits` prompts opened through `Prompts`.
5. **`Mailbox`**: the word's kind `go_on` and its key, rows held from a `limited` agent until
   its reset, and the word handed by `launch` to a gone process under a lease.
6. **The `Scheduler`**: `limited_until` read as a spent window by the budget check.
7. **The `Watch`**: a symptom `limited`, each limit with its window, its agents, the time each
   waited and the remedy taken. Each remedy above is an instance of the healer ("Metrics and
   healing", F-182): the symptom `limited`, its remedies `press_stop`, `go_on` and `move` as
   entries on the allow-list, never a mechanism of their own.

Built in F-181: the model of the move; `Usage`'s part of item 2 (the stream's `rate_limit_event`
read, a limit record taken by `Usage.take/4`, `limited_until` on the reading) and item 6 (the
budget check reads `limited_until` through `Usage.Room`); picking and `Logins`.

Built in F-185: item 1; item 2's readers (the transcript fold's `limit`, which `Usage` takes on
each `transcripts:` cue; the stream's `result` keeps its `api_error`); item 3's two kinds, their
fixtures F-181's captures, scrubbed; item 4's turn state `limited` (`Sessions.Turn`, from the
agent row's `usage_limit`, written by `Sessions.put_limit/4`); and item 5's held rows: `Mailbox`
hands no row to a `limited` agent before its reset, and reads its turn as any row's after it
(`Sessions.Agents.unheld/2`).

Built in F-186 (F-185's new-1 and new-2, decided): one healer, `Limits`, in `caf_recoveries`
after `Sessions`, `Mailbox`, the `Watch` and `Mains` in the tree, reading the `sessions`,
`transcripts`, `stream`, `intake` and `watch` cues and a timer of its own to each row's reset
plus a margin (2 min) or the `usage_credits` prompt's deadline (10 min). Per agent, against
`Limit.tla`: the newest record read onto the row (`Read`; a transcript's line, or a headless
stream's limited result with its `rate_limit_event`), the limit cleared once a turn ran after
it (`Continued`, its count of go-ons kept until a turn ends by itself, `Ended`), and each
phase: the screen read (`look`), Claude Code's own wait watched (`own`), the menu's stop
pressed (`press`, through `Sessions.press_limit/3`, the `Inlet`'s checked press of kind
`usage_limit_menu`), a `usage_credits` prompt where the account can spend, and at the reset
the word (`send`, `Mailbox.notify/4` kind `notice` under `limit:<agent>:<until>`), a gone
main resumed with it through `Mains`. The row's field is `Sessions.Limit`'s; `Sessions` writes
each phase from the step the healer read (`put_limit/4`'s `from:`), and a person's answer
through `Sessions.answer_limit/6`, so one answer gets in. On the allow-list: `limited` shown
only (state `limited:<agent>:<until>`), `limit_menu` by `press_stop` and `limit_reset` by
`go_on`, each state `<kind>:<agent>:<until>`, 20 per bound. `Prompts` shows the `limit` prompt
(answers `go_on` and `leave`, `Limit.tla`'s `AnswerLimit` and `Leave`) and the
`usage_credits` prompt (the menu's stop or its credits, by label) from the row's step. The
move and a delegate's word by `launch` came after: F-187 and F-191 below.

Built in F-187 (F-186's new-1, decided): a headless delegate's limited turn is not its report
("The delegate protocol"). At the reset `Limits` hands a headless delegate's word to
`Delegates.go_on/5` (`go_on:`) in place of `Mailbox.notify/4` and a resume of its own: stored
as the delegate's word to go on under a uuid of its key, the row's turn that word's, a gone
process resumed with it under its start's lease as `going_on`, not counted as the resume after
a kill. `Limit.tla`'s `Read` keeps a `prompt` as the code does (F-186's new-3), and "Metrics and
healing" says a limit kind's ask is its `limit` prompt (new-4).

Built in F-191 (F-187's new-1 to new-4, decided, and the operator's move): before the reset, a
row at `idle` or `own` whose reset is more than `move_after` away (the config's `limits`
option, 2 h by default) and for which `Mover.room/2` finds another usable account with room is
moved once per limit (the row's `away`): a delegate by `Limits`' remedy `move` of kind
`limit_far` (20 per bound), claimed, the step `move` with its act on the row, the word stored
and held, then `Mover.move/4` with `act:` that claim; a main by its `limit` prompt, which
offers `move` (to `move_to`) beside `go_on` (the wait) and `leave`, and only that answer
moves it, a claim of its own naming the person. The move's row in `Acts`, read once the row no
longer moves, makes the step `moved`; any other end is the `limit` prompt. The `Mover` moves a
gone limited row (`Sessions.begin_move/4` takes one), resumes a headless delegate with its
first due row by stream, and leaves a limited row gone when its copy or resume is refused.
`Sessions.stop/3` `for: :move` reads a limited interactive session's screen. An interactive
delegate's word is `Delegates.go_on/5`'s too, and its limited turn neither a finish nor a kill.
One text for every word. And a delegate's start is confirmed by the init naming its session id
whether its process still lives or not (F-187's new-4): the hold removes an earlier hold's
record, so a record there is this start's, and a process gone after its init is a running row
that exited.

Built in F-193 (F-191's new-2 and new-4, F-186's leftover, F-192's new-1 and new-2, decided): a
headless move with nothing due carries the `Mover`'s own word ("How `Mover` does it");
`Watch.limited/2` (`Watch.Limited`, the app's `limited/1`, the console's `limited(caf)`), the
digest of `limited` by account: one reading per account limited now, its newest reset and its
window, and its agents, each with its own reset and how long it has waited since its limit was
read; each healer's claim keeps its symptom's state in its `detail` as `symptom`, and
`Acts.acted/4` merges an act's `detail` into the claim's, never over it (a `Recoveries` reopen's
pane is its `pane`), so a person's answered prompt can be read with its act's row; and a press
a person's `act` took is `by` that person. The runbook's `usage-limit` record takes the session
file during Claude Code's own wait. Not built: the `Scheduler`'s `limit` prompt for a start
refused at a limit, and the inbox's reading of a person's act (F-193's new-1 and new-2).

Built in F-196 (F-193's new-1 and new-2, decided: the prompt is the start's owner's row,
answered `wait` or `leave`; `Limit.tla`'s StartRefusedAtLimit, AnswerWait, AnswerLeave,
WaitDefault and StartAtReset). New work picks its account inside its owner; when every
usable account is limited, `Usage.pick/4` refuses `{:allowance, until}`, the soonest reset,
before anything is written. Now the owner writes its row first: a delegate's start as
`Delegates`' row `waiting` (the start's request kept on it, its parent owed the outcome as a
queued start's is, F-170), a main's start or resume as `Mains`' start row `waiting` (its
sender owed the outcome). The start answers at once with `waiting: until`, whatever its
`wait:`. At the reset plus the owner's margin (`limit_margin:`, 2 min) the owner picks again
and asks for its lease under the row's own request id; a newer limit makes it wait for that
reset, and its prompt opens again. A restart keeps the row and sets its timer from it. The
pick reads the owner's clock, as the row's deadline does. While it waits, a second start of
the name is refused `{:waiting, name}`, and the row holds its place in its parent's cap. The
inbox's part is in "Prompts".

Built in F-203 (F-196's new-3 and new-4): `run_delegate` of a start that waits answers
`%{delegate: name, waiting: until}` at once, as `start_delegate` does, since a reset hours away
outlasts any await; the report comes later as a message. An absent main's resume that waits
(`AbsentMains`) leaves the healer's claim `acted`, its detail naming the `Mains` row, and the
claim is settled from that row's end: `verified` when it ran, `failed` when a person left it
or its pick was refused, so the fault ledger shows it and the absence is asked
(`Remedies.tla`'s ActWaits, SettleWait, WaitedEnd and WaitSettled, `Break_Remedies_SettleAtWait`;
`Heal.tla`'s act whose outcome comes later). F-206 (F-203's new-3): a person's `leave` of the
wait is their answer to the absence too, so the same person is not asked the same thing twice.
The settle of a wait left by a person (its row `refused`, reason `left`, `waited` the person)
asks the absence and clears it at once, `Watch.clear/3` as that person, as `Recoveries` copies
a `remedy` prompt's answer; a pick refused at the reset is still asked. `Heal.tla`'s
SettledLeft takes the state as asked and closed in one step, `Remedies.tla`'s `LeftNotAsked`
checks no prompt of it is open, and `Break_Remedies_AskLeft` (the leave not copied) breaks it.

Built in F-415: an interactive delegate whose report was taken keeps its session, and a later
turn of it (a message's) may stop at a limit. Its row in `Delegates` is `finished`, and
`Delegates.go_on/5` refused its word, so its move stopped at the word. It now takes the word,
as a notice under the limit's key, as a main's: the word is still needed, since after the move
the resume carries it as its first row and the turn that stopped goes on, but it is not a
report's turn, so the row's turn and its taken report stay as they were. At the reset a live
session takes it; a gone one is not resumed for it (`{:finished, :gone}`, a `limit` prompt).
`Limit.tla`'s Hold stores the word before every move, `MoveEnds` checks a claimed move never
stops there, and `Break_Limit_RefuseFinished` is the refusal seen.

Built in F-416a (F-415's new-1, decided: a prompt after 5 minutes): the screen read is
bounded. `look` waited on the screen alone: a footer that says a turn runs while the
transcript shows none after the limit, a dialog of another kind (a limit menu whose labels the
reading does not place among them), or a look that fails left the row at `look` with no timer,
and a main limited days away sat there for hours with no prompt. Now such a screen writes the
time the row began at `look` (`look_at`), the healer's timer reads it again, and past
`look_after` (the config's `limits` option, 5 min by default) the row's `limit` prompt opens
from the record alone, naming what was read; where the reset is more than `move_after` away and
`Mover.room/2` finds another account with room, it offers the move as `Away` does, once per
limit, and only the answer moves a main. A row that leaves `look` drops `look_at`, so its next
`look` is bounded afresh. `Limit.tla` gains a screen the reader cannot place (`blind`),
`LookBound` and the liveness `LookEnds`; `Break_Limit_NoLookBound` (no bound) fails it.

Built in F-416b (the operator's decision 1, for delegates): `Limits` reads `Usage.readings/2`
(`usage:`, on the `usage` cue) and marks each running delegate on a limited account that has no
limit of its own (`account`), as "The move" above says. `Limit.tla` gains the constant `Swept`
(the delegates the account's record moves; every delegate in the code), `acct`, Mark, AcctEnds,
Elsewhere (another agent's record), Nears (a far reset comes only once no swept delegate waits
to be claimed) and the liveness `SweptMoved`; `Break_Limit_WaitTurn` (a delegate limited only by
its own turn) fails it. Hold applies only to a row with its own record.

Built in F-416c (the operator's decision 1, for mains): `Limits` writes a main's offered move
as its row's `pool` (`<account>:<until>`, beside `move_to`), from Away or from `look` past its
bound, and `Prompts` lists the rows of one pool as one prompt, `limit:account:<account>:<until>`,
with `options` the mains and `wait`, `ticked` every main, and no deadline. Its answer is a list
of mains or `"wait"`; `Prompts` hands each main its own `Sessions.answer_limit/6`, `"move"` or
`"go_on"`. A later prompt of a main's own (a move that did not go) leaves the pool. The
framework has no view of prompts: an app shows `ticked` as checkboxes. `Limit.tla` gains
`Pooled` (the mains asked this way; every main in the code), `listed`, AnswerAccount, the
invariants `AccountMoveOnce` and `OnePrompt`, and the Breaks `MoveListed`, `AskTwice` and
`TwoPrompts`.

Built in F-441 (decided by the operator after a main sat four days at its account's unanswered
prompt, its reset days away and another account with room): a `limit` prompt no one answers
has a deadline, the row's `deadline`, which `Prompts` shows.

- The account's prompt moves each main it lists `main_move_after` after it joined (the
  config's `limits` option, 30 minutes by default: long enough for a person at the desk to
  answer, short beside a reset `move_after` or more away), where `Mover.room/2` finds an
  account with room. The move is the framework's remedy `move` of kind `limit_far`, on the
  allow-list and within its cap, as the framework's other moves are; never before the
  deadline (`NeverMovesMain`, `Break_Limit_EarlyMove`). Off the list, capped or with no room,
  the main waits, and the healer looks for room again every `look_after` until the reset.
- At the reset plus the margin, an agent's own prompt no one answered goes on by itself. What
  the healer read decides it: the process gone or headless, or the screen an ended turn, goes
  on; the menu and Claude Code's own wait stay a person's, as a word there could go into a
  turn that runs. So does a screen it could not place (F-441c, decided by framework-main): its
  prompt shows the deadline, but the framework does not act there. The transcript's witness
  (the newest record is the limit record, and no user or assistant record follows it) says no
  turn ran yet, never that none will: the real screen may be the menu, whose "wait" a person
  picks after the word is stored, and the word is then a second turn (`GoOnOnce`,
  `Break_Limit_BlindGoesOn`). F-441b's delivery, which reads the witness when it hands the
  word to the agent, lifts this. Past its deadline a prompt still open reads the screen again
  every `look_after`, so a screen read later as an ended turn goes on.
- A word that failed (refused, unknown, or cut by a restart) is a prompt whose deadline is the
  next `look_after`, where the word goes again as one more go-on, under a new claim, while the
  go-ons stay below the bound. Past the bound the prompt is a person's, shows no deadline, and
  the healer records the symptom `stuck_limit`, shown only, so the operator sees it. Each
  deadline goes on at most once: going on leaves the prompt.
- A prompt written before prompts had deadlines gets one, once, from its row's last write.
- A prompt closes as `{:framework, :default}` only where the healer acted at its deadline. The
  write that takes the row out of `prompt` at the deadline, a go-on or a move, also marks it
  `deadline_went`, the limit's `until`. A new prompt clears the mark, and a cleared limit keeps
  it, so `Prompts` reads it on the row even when it finds the close late. A row that left with
  no mark, or with another limit's, closes as `passed`: a turn that cleared the limit, or a
  person's answer.
- `Limits.next_check/1` answers the ms left on the healer's own timer, so a test reads the wait
  a deadline or a reset needs without reaching into the process.

`Limit.tla` gains AccountDeadline, PromptDeadline, Tick (the deadline's time, a ghost),
WordFails, Witness and GoesOnAt. A blind row's prompt is no person's for good: it ends
`NoAgentLeftLimited` only as `BlindForGood`, a live, unplaced screen at its prompt for ever.
`PromptDeadline` and `AccountDeadline` are strongly fair, as the healer reads a prompt past its
deadline again every `look_after`, so a screen placed again later goes on.
`Break_Limit_NoWakeAgain` reads it once and fails `NoAgentLeftLimited`, and
`Break_Limit_BlindGoesOn` shows that a go-on by the witness alone breaks `GoOnOnce`.
`NoAgentLeftLimited` no longer counts an open prompt as an end, and `Break_Limit_NoDeadline`
(the design before) fails it. `Limit_Retry` checks Bound 2 with a screen that may go unplaced.
Until F-441b lands, `NoAgentLeftLimited` does not cover a word queued while the session file
still reads `busy` after the reset.

Built in F-498: a limit belongs to the conversation and the account it was read from. A main
limited on one account was started under a new session id on another. Its row kept the old
limit, its new transcript had no limit line for a turn to follow, so `Continued` never came:
the row sat at `look`, a `limit` prompt opened every `look_after`, and `Mailbox` held every row
to it until the old reset. Now the row's limit names the session it was read from and the
account it was read on (`session`, `read_on`; an account's mark, F-416b, names its account
alone). `Sessions.Agents.limit/1` reads a limit whose session or account is not the row's now
as no limit (`Sessions.Limit.belongs?/2`), so `Mailbox` and `Sessions.Turn` stop holding the
agent at once, and the healer clears the field as `Continued` does, its counts kept. This
covers a start under a new session id, a resume onto another account and a verified move,
whose resume writes the row on the other account. The Scheduler's gate still refuses a start
on a limited account, so the clear never lets a row into a limit. `Limit.tla` gains the
constant `Renewed`, `conv`, `limConv`, `limWhere`, Own, Belongs, NewSession, Foreign and the
liveness `ForeignCleared`; `Current` requires a limit that belongs, and `Continued` a turn of
the record's own conversation. `Break_Limit_KeepForeign` (the design before) fails
`NoAgentLeftLimited`.

The account's record follows the same rule. A move (the `Mover`) and a resume on another
account (`Mains`) copy the session's transcript, its limit lines included, under the other
account, and `Usage` reads every transcript under an account as that account's. So a limit
reached on one account marked the next one too, and every start there waited for the first
account's reset. Two rules close every path (`AccountLimit.tla`):

- **A copy's lines are not the account's.** `Transcripts.Copy` writes the copy's time beside
  the transcript (`<session id>.copied`). `Usage` takes no limit line written up to it.
- **The account's own reading decides.** When the account's reading of the limit's window is
  current and under its limit, it decides against a limit that names another reset, or that is
  older than the reading. Such a limit is not taken, and one held is dropped when such a
  reading comes. This catches a copy with no marker (made before F-498, or by hand) and a line
  read again after `Usage` restarts. A limit the account reached names its own reset, and a
  reading after it shows the window full, so it stays.
- **A row's mark follows the account's record** (F-498c). The healer marks each running
  delegate on a limited account (`account`, F-416b), and `Mailbox` holds its rows while the
  mark stands. The mark clears at its reset, and also once `Usage` no longer holds that limit
  for the account: dropped by the rules above, or replaced. It needs no reading of the
  delegate's own session, which an idle delegate never draws. With `Usage` unread the mark
  stays.

`Break_AccountLimit_MoveCopyTaken`, `_ResumeCopyTaken`, `_TakeLate`, `_KeepAgainstReading`,
`_DropOlderReading` and `_KeepMark` fail; `Limit.tla`'s `Break_Limit_CopiedMarks` is the design
before at the agent's level.

Built in F-564 (F-506's new-17, F-545's new-6): a model's limit is the model's, not the
account's. A window is the whole account's (`five_hour`, `seven_day`) or one model family's
(`seven_day_opus`, `seven_day_sonnet`; `Usage.Limit.model/1`). `Usage` keeps a family's limit
under its family in `model_limits`, by the same rule as the account's, and never as
`limited_until`. A family's limit holds only the agents whose model names it
(`Usage.Limit.holds?/2`; an agent with no model is held):

- the healer marks a running delegate only with the account's limit or its own model's
  (`AccountLimit.tla`'s `MarkOwnModel`), the mark naming the family (`model`), and clears it
  once `Usage` no longer holds that family's limit;
- a pick (`Usage.pick/4` and `Room.room/3`, option `model:`) counts a family's limit only for
  new work on that model: a delegate's or a main's start, a waiting start picked again, and the
  `Mover`'s move, each for its row's model. So an account with only an Opus limit still takes a
  Sonnet start or a Sonnet move;
- the `Scheduler`'s gate (`Usage.Allowance`) reads only the account's limit, as it has no model.
  A start on a limited model is refused by its pick first, and a limited agent's resume waits
  for its own limit's reset.

`Limit.tla` gains `OtherModel`, `StartOther`, the window's scope `wm`, `InScope`, `Holds`,
`LimitsStart`, `AdmitFor` and the invariant `OwnModelOnly`; `Break_Limit_ModelHoldsAll` (the
design before) fails it. `AccountLimit.tla` gains a scope per window, `Models`, `ModelWins`, a
mark per model row and `MarkOwnModel`; `Break_AccountLimit_ModelMarksAll` fails it.

Built in F-566: a `limit` prompt opens only while its limit holds, and closes when the session goes
on by itself. A delegate hit its limit several times before the reset, each a new transcript line.
The row held an older line than the newest, and `Continued` cleared only on a turn after the row's
own line. So the delegate went on by itself, its prompt stayed open four hours, and a later one
waited for a person after the session went on. And the healer's word, decided on a reading taken
before the session went on, was refused by `Delegates`' newer reading as `{:not_limited, :none}`.
That refusal opened the prompt. Now:

- `Continued` clears the row on a turn after the newest record, the row's line or a later one.
- A delegate's word refused `{:not_limited, _}` is no failure. The row waits at `word` for the
  turn the healer has not read yet, and `Continued` clears it. A refusal whose read failed
  (`:unread`) is still a prompt.

`Limit.tla`'s `WordFails` acts only while no turn ran after the limit, and the action property
`PromptOpensLimited` holds: a prompt opens only by the account's mark or before a turn of the
row's own record. `Break_Limit_StalePrompt` (the refusal taken as a failure) fails it.

**Measured** (F-181, by hand on 2.1.322, against a local endpoint at `ANTHROPIC_BASE_URL` that
answers 429 with the unified rate-limit headers the pinned binary reads, a dummy subscriber's
token, and a scratch config directory; `docs/build-notes/F-181.md` keeps each line):

- Headless: one `rate_limit_event` (`rate_limit_info`: `status: "rejected"`, `resetsAt`,
  `rateLimitType`, `overageStatus`, `overageDisabledReason`, `isUsingOverage`, and
  `unifiedWindows` with the closed window's `utilization` and `resetsAt`), an assistant line
  with `error: "rate_limit"`, `is_api_error_message: true`, `api_error: "usage_limit_reached"`
  and `api_error_params.rate_limit_info`, then a `result` with `is_error: true`, `api_error:
  "usage_limit_reached"`, `api_error_status: 429`, `terminal_reason: "api_error"` and the
  limit's text; exit 1, at once. The transcript line is the interactive one. After an answer
  that was not limited, the stream's `rate_limit_event` carries both windows' `utilization` and
  `resetsAt`: a headless session's reading, as the status line is an interactive one's.
- `CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS` changes nothing on its own: unset, 0 or
  20 000, the request fails at once. It bounds a wait only under `CLAUDE_CODE_RETRY_WATCHDOG`,
  with which the request retries (`system` lines `api_retry`, up to 300) and the turn reads as
  running; the launch's `env -i` keeps both out.
- `StopFailure` (matcher `rate_limit`) has `error: "rate_limit"` and `last_assistant_message`
  (the limit's text), and no reset and no `error_details`. It fired at each interactive hit,
  and at one headless run in nine. `quota_auto_resume_fired` came as a `Notification` with
  `notification_type` and `message` when the wait went on.
- Claude Code's own wait shows "Usage limit reached · continuing automatically at <time> · esc
  to cancel" in the turn and "⚠ Usage limit reached · limit resets <time>" and "Continuing
  automatically at <time> · Esc to cancel" below the input box, which stays shown and empty. It
  went on 50 s after the reset ("Usage limit reset · Continuing automatically").
- The menu: "What do you want to do?", "1. Stop and wait for limit to reset", "2. Wait here,
  then continue automatically at <time>", and, where credits are off, "3. Upgrade your plan".
  Esc leaves the screen the stop leaves: the limit's text and an empty input box.

**Still to measure**: whether the three automatic continuations are counted in a row or per
session; the credits' option's label where an account can spend; and whether the 94 five-hour
hits waited and went on by themselves (a fold of the transcripts after each hit).

## Rules learned from running such a system

These come from running agents this way for weeks. Each states the rule and what went wrong
without it.

**tmux**
- Use a tmux server of the framework's own on each host, and never write to, kill or respawn on
  any other. Pane ids repeat between servers, so a stray server's `%3` can reach a real pane.
- Accept a pane target only in the form `%<n>`. tmux reads an empty target as the current pane:
  an empty lookup once typed a message into the supervising agent's own input box.
- Escape every argument: one ending in `;` ends the tmux command, and the next runs as a new one.
  Put a backslash before an argument's trailing `;`; tmux reads `\;` at the end as `;` and
  changes nothing else in the argument.
- Remove the socket file after `kill-server`. Name test servers with the test VM's pid, and remove
  a dead VM's servers by their exact socket path, never by a pattern.
- Claim per pane, not per session: one session can hold several Claude Code panes.
- Never find a process by its name. macOS cuts command names to 15 characters, and packagers
  rename binaries.
- Unset `window-size` after `resize-window`, or the window stays fixed.

**dtach**
- Run the agent under `dtach -n`, apart from tmux. When tmux died with the agents inside it,
  every agent ended mid-turn with its background commands.
- Build a held process's environment from nothing: `env -i` with an explicit list of what it
  keeps (such as `HOME`, `PATH`, `LANG`, and the account's settings). The same command works
  for an agent on the workstation and a job or service on any host, and nothing leaks in: an
  inherited `CLAUDECODE`, `CLAUDE_CODE_*` or `TMUX` made the agent act as if it ran inside
  another session, and over ssh the remote names cannot be listed ahead to remove one by one.
- dtach does not report the pid of the process it holds. A held main session's pid comes from its
  session file, which `Registry` reads, and a headless delegate's from the `pid` its wrapper
  writes before `exec`; whatever ends an agent by pid gets it there.
- Open a viewer one row short and then grow it: Claude Code doesn't redraw for a viewer that
  attaches at the same size.
- Reopen a lost viewer once per loss. A viewer that fails leaves the agent running.
- Reopen a lost viewer with the command of the part that holds its program, never a plain
  `dtach -a`: a headless delegate's viewer is a `tail -F` of its log, and attaching to its socket
  would show the wrong program. `Recoveries` asks `Sessions` (`viewer_argv/3`), and a socket with
  no row ends `failed{no_session}`. Each part that holds programs answers its own viewers'
  commands; when `Services` is built, the sampler's held row names the part that owns a socket,
  and `Recoveries` asks that part.
- Keep each host's dtach directory short, and bound the length of a session id used as a socket
  name: macOS cuts a socket path at 104 bytes, and a long temporary directory plus a session id
  can pass it.
- Every command `Shell` runs leads a process group of its own (OTP starts each port program with
  `setsid`). A timeout ends the group; with a `Shell.Reaper`, so do the caller's death and the
  VM's (`Shell.tla`). No process waits beside each command: the reaper's one watcher serves the
  whole VM. A process that must outlive the framework is held by `dtach -n`, whose `setsid`
  takes it out of the group. Without the group, a command's own children outlived its timeout
  and the VM. A wrapper per command cost 6.5 to 14 ms each (F-35). Never run a hold under
  anything that ends what a program leaves behind more widely than its group, such as a cgroup:
  it would end the held agent.
- A group is signaled only while the framework holds its command as running: `Shell` until it
  takes the exit, the reaper until `Shell` drops the group or the reaper's own KILL is sent. So a
  kill never reaches a reused id, with one assumption: within the half second between the
  reaper's TERM and KILL after a caller's death, the id is not reused. macOS and Linux hand out
  pids in order, so a reuse takes tens of thousands of forks. On a host with a small `pid_max`,
  the reaper sends TERM only.
- A child that ignores TERM and outlives its command (one that exited on its own, or on TERM
  within the grace) keeps running: once the exit is taken, nothing may signal the group. A
  program that must not leave such children is held as a service, not run.
- The embedding app starts each host's reaper before every process that runs commands with it, under
  one supervisor that restarts them together: the reaper's death ends every group it holds.
- A command that must outlive the framework but is not held, such as a delegate's claim
  ("Headless delegates"), runs with no reaper. Given one, it would end with the VM.

**Claude Code**
- Give each account a config directory of the framework's own, `<home>/accounts/<account>/claude`,
  and set `CLAUDE_CONFIG_DIR` to it at every launch, with every per-account setting. A session
  never falls back to `~/.claude`: a launch without an account's directory is refused. The
  person's own sessions, settings, hooks and plugins in `~/.claude` then never mix with the
  framework's, and two framework instances never share an account's state. Each account is
  logged in once in its own directory, by a person running `claude` with that directory; the
  framework shows the command. It never reads a credential, so whether an account is logged in
  is unknown until a session on it starts or fails. Setting `CLAUDE_CONFIG_DIR` to the default directory
  logs Claude Code out, and Remote Control otherwise follows each account's own default.
- The framework writes each account's settings, hooks and MCP servers into that account's
  directory itself, from data, so what an agent runs with is the framework's. It writes only
  files of its own that each launch names by flag, never a file Claude Code rewrites
  (`settings.json`, `.claude.json`, credentials), with two exceptions: the trust mark of a
  worktree it made ("Startup dialogs", F-255), one key of `.claude.json` written under Claude
  Code's own lock, and the managed rules and live keys it writes into the account's `settings.json` (below). A checkout's trust is the rule's press, never a write there (F-286). An agent's settings are one file: its launch
  options' overlay merged over its account's settings, since `--settings` takes one value
  (F-110). Every start and resume writes that file, a main session's too, and what
  it holds of the declared settings goes on the agent's row (`launch_settings`) before the
  process runs (F-895): the declared keys with their values, and only the names of the keys the
  agent's own launch options set. `permissions`, `hooks`, `env` and `autoMode` are never there. A running
  session never reads the file again, so the row says what it launched with.
- Every settings file the framework writes, a main's and a delegate's, carries
  `skillOverrides` with `"auto-mode-setup": "off"` (F-285): Claude Code 2.1.322 otherwise
  offers "Teach auto mode about your environment?" at a turn's end once auto mode has blocked a
  few actions and no `autoMode.environment` entry exists, and on a delegate the offer came back
  every turn and held its messages. The framework owns that one entry, not the key: an
  account's `skillOverrides` entries are kept, with the framework's over its own for the same
  skill, as `autoContinueAtUsageLimit` is; an agent's launch options merge theirs one by one
  over the account's and are refused `{:reserved_skill, "auto-mode-setup"}` for the
  framework's. The offer, if it ever shows (a managed setting over `--settings`, or a Claude Code
  version that reads the entry otherwise), is a menu no
  rule names, read with its title, and a person answers it ("A menu on a running screen").
- Every settings file the framework writes, a main's and a delegate's, also has `Artifact` in
  `permissions.allow` (F-298, the operator's rule). That tool publishes a private page. Auto
  mode's check refuses it when the request reaches the session in a message rather than a
  prompt the operator typed, and the operator then had to type the request again. The rule
  adds to the account's and the agent's own `allow` rules, and an account file written before
  F-298 still gets it. `mcp__caf__screen` is beside it (F-447, the operator's rule): a capture
  of a screen only reads, and no session needs a config entry to make one.
- The settings files are written again at each tree start (F-447): `Accounts.prepare/3` writes
  each account's `parent.settings.json` and `delegate.settings.json`, then gives every agent's
  own file an earlier start wrote (`agents/<agent>.settings.json`) the framework's entries of
  this build, its other entries kept. A running main reads its own file, not the account's,
  so `Sessions.rebuild_settings/4` then rebuilds the file of every agent that has not ended as
  its launch would build it now: the account's file of its kind, a delegate's defaults, its
  own launch options' settings with an interactive session's waiter hook in place of their
  `hooks`, then the framework's entries. The `hooks` key is the new build's alone, since an old
  hook names an old port, secret or path. The old file's other keys stay, and its rule lists'
  entries after the new ones. No agent stops a start: one whose account the config no longer
  names, whose options or files cannot be read, or whose file cannot be written is skipped and
  logged, and so is an agent file `prepare/3` cannot read. Each file is written whole to a
  temporary name in its directory and renamed, so a reader sees the old file or the new one,
  never a part. The tree takes the home's lock and prepares before any part starts, so no
  launch of the tree reads a file while it is written; a running session that reads one reads
  a whole file. Then `Sessions.remove_settings/2` removes the own files no session can run on any
  more (F-895): an ended agent's, one of a name with no row, and a running agent's in an account
  it moved away from. Claude Code
  2.1.322 does not watch the file `--settings` names: its settings watcher skips that source,
  so a running session takes the new rules at its next start or resume, and `caf_real`'s
  `settings_reread_test.exs` measures whether anything else makes it read the file again.
- The account's own `settings.json` (its user settings, in `CLAUDE_CONFIG_DIR`) is the one file
  the framework writes that a running session reads again (F-447). Claude Code 2.1.322 watches
  every settings source but the `--settings` file: its sources are
  `ci=["userSettings","projectSettings","localSettings","flagSettings","policySettings"]`, and
  its watcher list starts `for(let se of ci){if(se==="flagSettings")continue;`. At each tree
  start `Accounts.prepare/3` adds the managed rules missing from that file, for every account
  the config names and for an account added later when it is first prepared. The managed rules
  are `Accounts.managed_rules/1`: the framework's `allowed_tools/0`, and the `allow`, `deny` and
  `ask` lists of the config's shared `claude_settings`. A rule is only added, never removed, so
  a rule a person added stays, and every other key but a live one (next) keeps its value. A
  missing file is made with only the framework's entries. A file that is not a JSON object is
  never rewritten: it is logged by its path, and the start goes on. The file is written
  to a temporary name made 0600 while empty, then renamed, never linked: Claude Code replaces
  the file when it writes it, which would break a link, so the config is the one source and
  each account gets a copy. A `settings.json` that is a link is never replaced: it is skipped
  and logged as `{:symlink, path}`. The tree's other parts do not run yet, but a session that
  outlived the last tree does, and may write the file too. So `Accounts.UserFile.update/3`
  reads it again just before the rename and merges anew when it changed, three times at most;
  then it is busy, which is logged, and the next start tries again. A write between that second
  read and the rename is lost, and nobody can see it. A start that changes nothing writes
  nothing, since each write makes every running session post.
  The account's user settings reach delegates too, so a rule only main sessions may use goes in
  `claude_settings_by_kind.main`, which reaches only the main's launch file. An import
  (`Mains.Import`) replaces a file that holds only the framework's rules and live keys with the
  person's own, and keeps those entries.
- A live key is a setting that running sessions were recorded to take up from `settings.json`
  (F-895): `idleCompaction`, `awaySummaryEnabled` and `workflowKeywordTriggerEnabled`
  (`Accounts.LiveKeys.keys/0`). A tree start writes the ones the shared `claude_settings`
  declare into each account's `settings.json` and leaves them out of the launch files, which
  would win over it and which no running session reads again. A key that a kind's settings name
  stays in the launch files, and so do `autoCompactWindow` and `feedbackSurveyRate`: no
  recording shows a running session taking them up.
  - One row per host, account and key (`account_settings` in `caf.db`) holds what the framework
    wrote and what was there before. It is stored before the file is written, so a crash leaves
    no key of the framework's unknown (`LiveSettings.tla`).
  - A key leaves the launch files only once it was seen in `settings.json`. While that file is a
    link, is busy or is no JSON object, the launch files keep it, and the log names the account
    and the keys.
  - The declaration is the one source (`Accounts.Declared`, one row per host and `rev` in
    `settings_declared`). A tree start declares the config: the same config keeps the `rev`,
    another one is a new declaration. An act declares in a running tree. A tree start whose
    config differs from an act replaces it. If no tree start ever found that act in the config,
    its row says `not_stored` and the log names it. An act that names `permissions`, `hooks`,
    `env` or `autoMode` is refused: the config alone declares those, and they are not stored.
  - A tree start and an act write an account's files by one step (`Accounts.prepare/3`,
    `Accounts.apply_declared/3`).
  - `Settings` (`caf_settings`, one per host) is the one writer of these files in a running tree.
    `CodingAgentFramework.apply_settings/3` hands it an act, for the app alone. It answers the
    `rev` once that is stored, and a pass in a process of its own writes the files and judges the
    running sessions. A pass also follows each `ConfigChange` and `Stop` post, an agent's start and
    the 60 s deadline. There is no poll.
  - Each session's answer is in `settings_answers`: `applied` with its evidence, `waits_for_start`,
    `overridden` or `unknown` (`Settings.Judge`), and `:judging` until then. A key no longer
    declared is said while the session may still run it. Only a post or a start
    after the write is evidence, and only on a release the live keys were recorded on. A set-back
    takes `applied` back in the write that stores it.
  - `settings_state/1` is what an app shows: per running session one word (`judging`, `old`,
    `unknown`, `overridden`, `current`), and for each old key what runs, what is declared and since
    when (`Settings.State`). It is a read of its own, not fields of the agents feed, whose versions
    follow only the writes of `agents` and `delegates`. Its values come from the launch record and
    the declarations, never from a settings file.
  - Another value found is set back, three times within an hour. Then the row is `contested`,
    and the other value stands until a new declaration, of the same value too.
  - A key no longer declared gets the value from before back, or goes when there was none. If
    the file then holds another value than ours, that one stays.
  - An import stores the person's value of such a key in its row first, then writes the file.
- Every session the framework starts shares one set of Claude Code settings, the config's
  `claude_settings` (decided, F-433), written into each account's settings files, the live keys
  into its `settings.json` (F-895) and the rest under the
  framework's own entries and under an agent's launch options. By default, from Claude Code
  2.1.322's own settings schema: `autoCompactWindow` 300 000 (compact at about 300k tokens of
  context, not the model's own point; the Claude Code version takes at least 100 000 and caps it at
  the model's window), `workflowKeywordTriggerEnabled` false (the word `ultracode` in a prompt
  starts no multi-agent workflow), `feedbackSurveyRate` 0 (no quality survey, whose digit keys a
  typed message could answer) and `awaySummaryEnabled` false (no recap at a person's return).
  A config's key replaces its default and a nil drops it. A key the framework writes itself is
  refused by name, as an agent's launch options refuse it: `autoContinueAtUsageLimit` (always
  true, "Usage limits"), `hooks`, `statusLine`, `remoteControlAtStartup`, `disableAllHooks`,
  `env` and the `auto-mode-setup` skill entry. The launch's `env -i` keeps out an inherited variable
  that would override these (`CLAUDE_CODE_AUTO_COMPACT_WINDOW`, `DISABLE_AUTO_COMPACT`).
  A setting for one kind of session only goes in `claude_settings_by_kind` (decided, F-446),
  `%{main: settings, delegate: settings}`, laid over `claude_settings` in the account's main
  session file or its delegate file alone. Its `permissions` rule lists add to the shared
  ones, a key set to nil drops the shared key from that kind's file alone (a nil
  `permissions` is refused: it would drop every shared deny rule), and the same reserved
  keys are refused, whatever their value, named with the kind. An allow rule for a tool
  only main sessions may call, such as `mcp__caf__stop`, goes under `main`.
  In 2.1.322 `ultrareview` is no prompt keyword (only the `/ultrareview` command starts one);
  `ultraplan` is, behind a server flag no setting turns off (F-433's findings).
- Check against each pinned Claude Code version what the help leaves open: which settings a
  launch reads, whether `--append-system-prompt` has a file form, and how a tool pattern with a
  comma or a space inside its rule is split (F-110). Until the file form is confirmed, the
  appended prompt goes as one argument, bounded in size.
- An agent's appended system prompt is fixed at its first start: Claude Code records the system
  prompt at a conversation's first request and sends it as it was on every resume. A resume
  gives the same options again; an app cannot change the prompt by resuming with others.
- An app's launch `env` may set Claude Code's own `CLAUDE_CODE_*` names on purpose. Refused are
  only the names the framework sets itself (`CLAUDE_CONFIG_DIR`, the MCP timeouts, `CLAUDECODE`,
  …) and `CLAUDE_CODE_SIMPLE`, which would turn its hooks off. What "from nothing" keeps out is
  what is inherited, not what the app gives.
- A blocking `Stop` hook cannot deliver to an idle main session: it fires only as a turn ends
  (F-107). An `asyncRewake` one can: it runs in the background and its exit 2 starts a turn,
  measured on 2.1.322 after 12 minutes idle (F-114). Each pinned Claude Code version's check
  measures a waiter through a long idle and a compaction.
- Remote Control is for main sessions only, never for a delegate: it follows the kind, not the
  role (decided, F-275). A main session launches with `--remote-control` and the main
  session's settings file, `remoteControlAtStartup` true. Every delegate, headless or
  interactive, launches with no flag and the delegate's file, or its overlay of it, with
  `remoteControlAtStartup` false, since no flag turns Remote Control off. An interactive
  delegate still runs in the main role, Claude Code's terminal interface, but it is not in a
  person's Remote Control list: a person looks at it, or drives it, through the app's panel.
  Remote Control starts only with an interactive session, and a check against each pinned
  Claude Code version confirms a headless delegate starts with it off.
- A main session shows under a title the app gives (`title:` at its start and resume, such as
  `"<org> - <project>"`), which its launch passes to `--name` and `--remote-control`; with
  none, its agent name. The agent name stays the address other agents message. A resume that
  names no title keeps the row's, so the app changes a stopped main's title at its resume.
  The start is confirmed by its process's session file, whatever name it carries (F-275,
  F-427b).
- **A session's name is Claude Code's** (F-427b). The name Claude Code shows for an
  interactive session, in `/resume`, the status line's `session_name` and Remote Control, is the
  session file's `name`: the launch's `--name`, another when a live session held that one, or a
  person's `/rename` (2.1.322: `/rename` writes the session file's `name` and `nameSource`,
  the transcript's `custom-title`, and the status line's `session_name`). At each `Registry`
  cue `Sessions` copies the `name` and `nameSource` of a running interactive row's own file (its
  pid and session id) onto the row as `session_name` and `name_source`, and a main session's
  `title` with them when `ClaudeCLI.title/1` takes the name (200 characters, Claude
  Code's own cap, and no leading hyphen or control character), so a resume launches under the name a person last saw. The
  agent name stays the row's address; the tree (`agents`, the `Tracker`) shows `session_name`
  beside it, nil for a headless delegate and before a read. A delegate keeps no title yet.
- An interactive session in a new directory meets the workspace trust dialog first, and until it
  is trusted Claude Code runs no status line; a project whose `CLAUDE.md` imports a file outside
  its folder meets the imports dialog next. Neither sends a hook event, and no session file
  exists while one is shown, so a start that nothing answers sat on one for hours, holding its
  slot, with nothing to see it. `Sessions` reads the pane, the row says `dialog`, and a person
  answers it by label ("Startup dialogs"); nothing answers one on its own unless the app chose
  to, but the trust and imports dialogs of a folder the operator's rule names, which the
  framework presses (F-286, F-313), and a new account's onboarding screens anywhere (F-499). The settings never set `disableAllHooks`. A headless delegate skips both.
- A headless session draws no status line; its event log's `rate_limit_event` stands in
  ("Headless delegates").
- Every launch sets `DISABLE_AUTOUPDATER=1`, because devenv pins Claude Code and a session that
  updates itself runs a version the lock does not name.
- Every launch, job and service sets `ToolHome`'s environment, and every ssh to a host takes
  its options (F-155): an agent's git, gh and ssh then read and write only the home, not the
  person's `~/.gitconfig`, `~/.config/gh` or `~/.ssh`, so a home moves whole to another machine.
  Its `PATH` puts devenv's programs first, so a session's own Bash tool runs devenv's git, not
  the system's; macOS's `/usr/bin` comes after, for `security`. Agents commit as the app's
  author (`git.name`, `git.email`, per home with an override per project), distinct from the
  person, and sign with the home's own key, never one of the person's; `gh` pushes with the
  person's own login, kept in the home (`bin/caf-login --gh`). GitHub shows such a commit
  Verified when the key is a signing key of the person's account (`bin/caf-login --git` offers
  to add it) and the commit's email is one of that account's verified emails, its noreply
  address included, whatever the name.

## Allowance

`Usage` reads each account's two windows from the JSON Claude Code hands the status line
command the framework writes into each account's settings (`rate_limits.seven_day` and
`.five_hour`: the share used and when it resets), and from a headless session's
`rate_limit_event`. Each window comes from the newest source that has it (F-309): a reading
that lacks a window keeps the account's, and each window keeps its own time and source. It
reads no credential and calls no API.

- **Only a session's new answer moves a window** (F-797; it replaces F-455's "a window's share
  never falls within one reset"). Every session on an account, idle ones too, rewrites the
  account's one status-line file about every 10 s with the figure of its own last answer, so the
  newest file often holds an older figure. `Usage` remembers what each session last said, and
  takes a figure in the row's window only when it differs from that same session's last one: a
  rise or a fall, since a window can be reset before its time. The same figure after a new answer
  (the session's API time moved) gives the row its time; a plain rewrite does nothing. A
  session's first figure is of no known age, so it counts only where the row has no window, or
  an earlier one. A later reset (by more than 600 s, as sessions may round it) is a new window,
  taken whatever its share. The memory is not stored: after a start the row waits for the first
  session whose figure changes. `Usage.pick/4` reads the same row.

- A reading never goes stale (decided by the operator, F-181): an idle account's share does not
  grow, so its old reading is still right, and a view shows its age. Until F-181 a reading
  older than 6 hours counted as unknown, and an idle account dropped out of every pick.
- A window past its `resets_at` has its whole room again, with no session needed to say so; a
  view shows the weekly one as assumed until a session's first answer on that account gives a
  real reading, and the five-hour one as unread, as the status line drops it then (F-309).
- An account with no reading counts as 0 % used, assumed, as a reset week does (F-146's new-1,
  built in F-147): nothing on it has run, and an account has no reading until a session on it
  draws its status line, so a new home could otherwise start no session. The first status line
  replaces it.
- `pick` answers, among the usable accounts (prepared, logged in, and any the app's `usable`
  lets), the one with the most room
  in the tighter of its two windows, the first named at the same room; a spent one, by a window
  or by its limit, never, and credits never count as room. With none it refuses, saying why
  (`none_usable` with each account's reason, or `allowance` with the earliest reset).
- A check flags an account whose sessions have run past their first answer with no new reading.
- Answer dialogs through the held `PermissionRequest` hook, not by typing keys. Confirm a typed
  answer by its label, never by its position in the menu.
- Keep real screen fixtures for each Claude Code version, and fail with a named reason.
- Make every reader total over the shapes it reads: a prompt holding an image is a list, not a
  string.
- Don't trust `background_tasks`: it listed shells as running a day after they ended.
- Hooks are not a complete event stream: a refused permission fires no hook, and a hook's `cwd`
  doesn't follow `cd`.
- The MCP bridge reads stdin as binary and reconnects by itself: one character above code point
  255 once killed it silently.
- Don't use `--bg` sessions: they die with their daemon and fork on resume.

**Writes to panes**
- Each write ends sent, refused or unknown, and an unknown write is never resent: tmux exits 0
  for a key that reached nothing.
- A write checks that the pane's tag names the session the write names, and sends, in one tmux
  command: `if-shell -F -t <pane> '#{&&:#{==:#{pane_id},<pane>},#{==:#{@<tag>},<session>}}'
  'send-keys …'`. tmux checks the very pane it sends to, and a server that died in between sends
  nothing; a check followed by a separate send can reach another agent's pane that took the id
  after a restart. The check compares `#{pane_id}` with the target as well as the tag: for a
  pane id that does not exist, `if-shell` still runs, with an empty `#{pane_id}`, so the target
  alone does not prove the pane is there.
- Every tmux command that acts on a kept pane id, a key, a kill or a respawn, goes through that
  same one-command check, and a send's text and its Enter go out in one command, so the Enter
  never reaches a pane the text did not.
- Every pane the framework writes to is tagged with its session as it opens, in the command that
  opens it. An untagged pane is refused, not checked some other way: a check of the pane's
  process cannot run inside the tmux command that sends.
- Type only when the turn has ended and the input box is empty: two Ctrl-C presses exit Claude
  Code.
- An answer a hook holds goes to the hook, so a pane check that fails under load never stands in
  its way.

**Moves and limits**
- Drain before a limit, not after it: a move after the limit lost eleven background commands.
- At a hard limit, only the main session's own state counts: its turn and its background commands,
  not its delegates.
- Never edit a file Claude Code rewrites from memory: its next write erases the change.
- Stop background sessions by id with `claude stop`.

**Delegates**
- A report survives restarts, and a delegate ends only after its report is delivered.
- Resume a killed delegate once, and report a second kill.
- Count a main session's delegates as work still going for it.
- Never kill by pattern. Kill only processes you started, by pid.
- `git stash` is shared by every worktree of a repository, so delegates never use it.
- `git worktree add -b` at a taken path fails but leaves the new branch behind.
- A repository's hook can make `git worktree add` exit non-zero with the worktree added, and a
  killed add leaves a directory, a record or a branch. Mark an add, and take it back by its mark.
- `git worktree remove` that is cut leaves a directory git refuses to remove again.

**Parts**
- Build a mechanism once and give it a home before its second use. A shared SQLite helper
  asked for at the third table was not built, and 15 copies of it followed; one mark and settle
  was written six times, one held request four, one claim three (F-115).
- A part never opens another part's table, and a status list lives once, in its owner. Three
  parts opened others' tables, and the statuses that hold an agent were listed in four apps,
  not all alike, so a rename in one fails only at run time in the others (F-115).
- The order in which parts settle on each other's cues is the library's. Wired by hand in the
  app, two parts got no cue at all and ran on a ticker with a made-up topic, and no test of the
  library could see it (F-115).

**State for views**
- One malformed row (a nil timestamp) once crashed the tracker at every boot and took every
  view down: folds must be total.
- Liveness from hooks and pids: an agent waiting two hours on its subagents read idle on its
  screen.

**Tests**
- Keep command lookups and file calls off the VM's one file server. Looking up programs through
  a long `PATH` slowed every file call many times over and caused most suite timeouts under load.
- Wait on announced events, never fixed sleeps.
- Give each checkout its own database and each test VM its own temporary directory:
  `System.unique_integer/1` is unique only inside one VM.
- Liveness checks fail safe: a `ps` that fails to start under load must not count a live VM as
  dead.
- A test of a cleanup cleans only a directory of its own: one that swept the real tmux socket
  directory with fake liveness ended every other suite's servers.
- No test the gates run reaches a real model or a real account (decided by the operator,
  2026-12-09). `caf_real`'s `:real` tests do, only under `mix test.real` with `CAF_REAL_SETUP`
  set: the end-to-end run's steps as tests (F-223).
- A CLI tier runs the real CLI against a scripted model (decided by the operator, 2026-12-09:
  ask 6175, "Real CLI, scripted model", and ask 6182, "New CLI tier"). It is `mix test.cli`, its
  tests tagged `:cli`. Each test starts the CLI `devenv.nix` pins against a scripted server on
  loopback, with a throwaway config directory, no login, and telemetry and updates off. It is a
  proof each unit attaches first, and it joins the gates once it is fast and clean. Its
  scripted server is sketched at the end of `docs/cli-screens.md` (F-506).
- The CLI tier's shape (F-507). `ScriptedApi`, a test aid in `caf_test`, is one loopback
  listener per test. It answers the Messages API in plain HTTP and the account calls as an
  `HTTPS_PROXY`, ending their TLS with an authority it makes; nothing is forwarded. Its script
  is data, and the step a request is at depends only on the script and the clock. The `:cli`
  tests live in `caf_real` and start the example app's tree through `CliCase`. Each has a home
  under the test VM's directory, which is also the CLI's `HOME` (F-586), its own tmux server and
  placeholder credentials. Its
  `launch.claude` is a script that sets the server's variables, then runs the pinned CLI. Each
  asserts what caf reads: the screen, the agent's limit mark, the account's usage row and the
  prompts. A test of a reading caf gets wrong today asserts the right one and is tagged
  `cli: :known_gap` with `known_gap:` naming the finding; `mix test.cli` (`--only cli:true`)
  leaves it out, and `--include known_gap` runs it.
- A fake is a test aid: it lives in the app's `test/support/` or in `caf_test`, never in a
  library's `lib/`, where it compiles into the package (`Tmux.Fake`, F-115's new-12, moves in R1
  or R2).
- A spec's fast configuration is timed on an idle machine: a time taken under load says nothing
  about its bound (F-115's new-13).
- A stand-in that starts processes writes their pids and sleeps a bounded time, so a failed run
  leaves nothing for long; a test ends what is left by those pids alone. Every process a test
  holds is such a stand-in, never a bare program, whose command line names no test directory.
  Leftover stand-ins once held every pseudo-terminal on the machine, and every `dtach` start
  failed in this repository and in other programs.
- A test's end seals what its stand-ins record before it ends them, so a stand-in that starts
  later exits at once: a start that answers before its stand-in records otherwise leaves one
  reading forever. A pid is signaled only while its command line names the directory it was
  recorded under, since pids wrap within minutes on a busy machine. The VM ends every recorded
  pid before it removes its directory, and `gate-test` fails, naming each, on any process still
  naming that directory.
- A file a started process may read (a script, a config, a fixture) is written whole and
  renamed into place, never rewritten in place: a stand-in rewritten while a start ran it was
  read empty, and the start exited at once.
- A stand-in does what the real program does that the framework reads, with nothing a test
  setup does for it: the interactive one makes its own `sessions/`, answers `auth status`, and
  writes 2.1.322's session file as its screen changes (F-232). Its tests' setups had made the
  directory, so no whole tree with it ever reached running.
- A test of what a viewer runs reads the pane's start command from its own tmux server: the
  `Tmux` contract answers what a pane is, not what it runs.

**Stacks and queues**
- Store the landing queue durably.
- Calibrate load gates on the machine that runs them.
- Judge each layer of a stack on its own checks, not only the top's.
- Never run monitoring code on the service's node, and make a restarted step adopt or end the
  work it started.

**Tokens**
- Enforce model routing: a large model reading logs is the most common waste.
- Never block on a question to the user.
- Find a red run's cause before running it again.
- Count delegates' tokens; the session cache doesn't include them.

## Order of the first units

1. **The repository and `Agent.tla`.** The project skeleton (Elixir, OTP, SQLite, devenv with
   tmux, dtach, claude, gh and the TLA+ tools), `bin/check-model`, and `Agent.tla` with its
   `Break_*` configurations, before any code it models.
2. **The base layer.** `Shell`, `Programs`, `Tmux` (contract, CLI and fake) and `Holder`, keyed by
   `{host, server}`, built against the model, with contract tests on a real tmux server per test
   VM.
3. **The workstation's agents.** `Registry`, `Control` and the `Tracker`'s core, with the state rules as
   property tests. `Control` came first, as its own unit.

Then `Delegate.tla` and `Delegates` (its start, finish and kill path are built). What is left:

4. **`Screen`**, from the fixtures a person captures (built, F-113), then the delivery of a
   report through the waiting Stop hook (F-114), and `run_delegate`: now R5, R7 and R8.
5. **`Mover`**, against `Move.tla`: now R12.
6. **`Mains`** (the agent row of kind `main` is R9; what is left is in item 13): one main session per project, on trunk in the project's checkout (the clone it
   makes once under the framework home), the pull
   after a landing, and `start_main`.
7. **`Team.tla`** (F-69; its message to an ended delegate becomes an answer to the sender, as
   "Agents working together" now says, before `Mailbox` is built), then `Grants`, `Mailbox` and
   the agent tools, by the tree's edges, with
   `agents()` read from the `Tracker`. Before the reply's next part: `Team.tla` models a
   delegate's reply and the notice of a turn with no result (F-79's new-1), then the fold's
   result per message, the reply's subtype and the notice (new-2, new-3, new-5).
8. **`Copy.tla`** (F-70), then its second part: the fetch's check against edits made during the
   job, the host-side lock of a sync, and the wrapper's end of a job's group (F-70's new-2,
   new-4 and new-7, folded into "Hosts"). Then `Copies`, `Jobs` and `Services` on any host,
   with forwarded ports.
9. **`Stack.tla`** and `Stacks`, then the LiveView components, and Ghostty.

Items 7 and 8 are built (F-69 to F-104). What an app built on the framework needs, by its own
list of gaps (F-108), comes in this order, blockers first; each protocol is modeled before its
code:

10. **The operator**: a person or the app acting through `Grants` and claims as a parent of every
    main session, recorded as the actor; messages from it through `Mailbox` (F-109). Then a
    reply to its message kept for it (`Mailbox.reply/2`) and its `run_delegate`'s report, as
    "Agents working together" says.
11. **Launch options per agent**: a settings overlay (permission deny rules), extra environment,
    `--add-dir`, `--append-system-prompt`, allowed and disallowed tools, each checked and kept
    on the agent's row (F-110). Then the narrow-only check of a delegate's launch against its
    parent's, in `Grants`. Then a delegate's `effort` (`--effort`) and its default
    `includeGitInstructions: false` (F-200; "What `Delegates` holds").
12. **PreToolUse and PostToolUse hooks**: held like `PermissionRequest`, PreToolUse answered by
    an app callback with a short deadline (allow, deny or ask), PostToolUse by a replacement
    of the call's output (F-197); then a permission policy asked
    before any request waits for a person, its decision recorded as a person's is.
**The remodel** (F-115, taken in F-116) comes next, before the rest of item 13 and item 14, so
that each later unit is a few lines in one part of one shape rather than one more copy of a
mechanism. Each unit keeps every gate green at its end. Sizes are changed lines apart from
fixtures, estimated by F-115. R1 to R3 change no behavior and may go in any order; R4 and R6
are the model before the code they describe (R5, R7 to R10). R9 goes before R8: R8's typed
write needs R9's turn function for an interactive session, never one read alone (F-127's
new-2, F-113's new-2).

- **R1. `caf_store`**, and the writers' tables on it (`Sessions`, `Delegates`, `Stream`,
  `Mailbox`, `Intake`, `Jobs`, `Services`, `Copies`, `MCP`, `Claims`, `Recoveries`); `Tmux.Fake`
  moves to test support here or in R2. About +250, −700. (F-37's new-3.)
- **R2. `Reader`** on `caf_store`: `Registry`, `Usage`, `Transcripts` and the sampler; the
  `Tracker`'s sources made from table metadata; one `Registry` and one `Transcripts` per host
  over every account, so an agent is found across every account the framework holds and a
  move never hides one. About +200, −650.
- **R3. `Holder.Process`**: `Sessions`, `Jobs`, `Services` and the forward on it; `Sessions`'
  stop of an interactive session by SIGTERM once its session file says `idle`, in place of a
  typed `/exit`; `Recoveries`' end of an orphan and of a late stop, by pid and start time.
  About +200, −300.
- **R4. Model**: `Claim.tla` and `Hold.tla`; `Agent.tla`, `Team.tla`, `Copy.tla` and
  `Intake.tla` instance them; the `/exit` text goes; `slow/Intake_Large.cfg` sets `MaxCalls`,
  and `bin/check-model` parses the slow configurations in the gate. Specs only, about −300 net.
- **R5. `Intake`'s one hold**: `PermissionRequest`'s and `PreToolUse`'s holds become one
  structure, then the `waiter` kind (F-114). About +250, −120. Built: the one hold in F-121,
  the waiter in F-123; wiring the waiter's hook into a main session's start is R7's.
- **R6. Model**: `Delivery.tla`; `Delegate.tla`, `Team.tla` and `Stream.tla` read it; `Move.tla`
  rewritten with the end by SIGTERM, a restart, and a message in flight during a move across
  accounts: held while no waiter is connected, delivered only to the session on the new account,
  and once, settled against the copied transcript. Specs only, about +450, −500.
- **R7. `Mailbox` delivers everything**: the report as the reply to the brief; the transports
  `stream`, `waiter` and `call`; `Mailbox`'s `sending` as the only mark; `Delegates`' report
  reduced to `taken`. About +350, −350. (Item 4's delivery and `run_delegate` on this shape.)
  In two parts (F-125's new-1). Part 1, built in F-125: the brief, the word to go on and the
  report as rows, the transports `stream` and `call`, `Delegates`' report reduced to `taken`.
  Part 2, built in F-127: the transport `waiter` with its take bound and `Intake`'s waiter cue,
  the waiter's hook in a main session's start, and `Sessions`' idle read and delegate stop
  reading `Mailbox` (`open_to:`) in place of `stop/4`'s word.
- **R8. `Inlet`**: `Control` with `Screen`'s box check, the checked write for a session with no
  waiter, as the transport `typed`. It records the Claude Code version each session runs, and never
  trusts one read for a turn's end (F-113's new-2, new-4). About +200, −140. Built in F-132:
  `caf_control` became `caf_inlet`, whose `Inlet.type/4` is the transport `typed` in `Mailbox`
  (`Transport.Typed`); `Tmux.capture/3` reads a pane under the tag check; `Sessions` records an
  interactive start's Claude Code version (`claude --version`) on the agent row; the viewers' tmux
  use moved to `Sessions` and `Recoveries`, and `Control`'s uncalled `interrupt`, `stop` and
  `respawn` went.
- **R9. The agent row and the tree**: `Sessions`' row takes kind, parent and project; the tree,
  the statuses that hold an agent and each session's turn state are functions there; `Grants`,
  the `Tracker`, `Mailbox` and the app read them, and no part opens another's table. A main
  session is a row of kind `main` (most of item 6). About +300, −350. Goes before R8. In two
  parts (F-129's new-1). Part 1, built in F-129: `Sessions`' `agents` table (from
  `held_sessions`) with kind, parent and project, a main session the app declares written
  `declared`, a delegate done for good `ended`; `Sessions.Agents`, the read side every other
  part uses, with the tree as one function of the rows and each status's meaning once, checked
  when it compiles; `Delegates`' table cut to its own facts; `Grants`, the `Tracker`, `Mailbox`,
  `Delegates` and the app reading through it; `Sessions`' and `Delegates`' `Tracker` sources
  made from their tables' metadata (`TableSource`). Part 2, built in F-130: the turn state per
  kind of session (`Sessions.Turn`, which `Mailbox`'s stream transport and the `Tracker`'s tree
  read), the `Acts` rows (a start, `Delegates`' resume, a service's restart and stop, a part's
  crash), `Store.update/4`'s one rule for a term in a column with the stored values converted
  on open, `Stream`'s and `Intake`'s sources as `TableSource`, and `agents()` without the
  delegates that ended unless asked (`all: true`).
- **R10. `Acts`**: `Claims`' and `Recoveries`' rows in one table with a unique index and a cue;
  the fault ledger of item 14 is its query and its topic. About +250, −300. Built in F-126:
  `Acts` writes the rows; R9's part 2 (F-130) wires starts, resumes, a service's fixes and
  raised errors into it (F-126's new-1, new-4).
- **R11. `Cues`**: each part declares the topics it reads; `Jobs` and `Services` cue; the app's
  routing table and its ticker go. About +200, −200. (F-102's new-3.) Built in F-131: the
  graph is in "The parts".
- **R12. `Mover`**, on the agent row and `Delivery`, against the rewritten `Move.tla`, for
  delegates as well as main sessions (item 5). Built in F-133 ("How `Mover` does it"); the
  move at 90 % of an account's allowance is not (F-133's new-2).
- **Cleanups the remodel left** (F-136): `Mailbox`'s hand-on in a task (F-132's new-2); the
  readers' problems by `Store.text/1`, converted on open (F-130's new-2); an owner's end that
  ends its services an `Acts` row, actor `app` (F-130's new-3); the model on the agent row
  (F-133's new-3); the indexed reads a ledger that keeps every row needs, `Recoveries` by
  actor, target and time (F-126's new-5, F-129's new-5).
- **After R12: `Scheduler`**, against `Schedule.tla` (modeled in F-134): the `leases` table
  on `Store`, the grant transaction, the compare-and-set release, the monitor and the
  reclaimer by the owner of the work's row, the queue with its classes, the hold, rotation,
  aging and deadlines, the pressure and budget checks, and its telemetry (each grant's wait,
  refusals per class and module), shipped together so the thresholds are set from the
  workstation's own readings. `Usage` reads the five-hour window beside the weekly one. Every
  start, heavy run and landing asks it first; item 14's admission is this unit. Built in
  F-135 with `Delegates`' start; `Jobs`' start (its job row the holder), the heavy slot's
  fence and a landing's gang lease in F-139; a main session's start by `Mains`, class main
  session, in F-141.

About 3,100 lines change in all; the library ends about 1,300 lines smaller, and the model about
the same size with each mechanism once. R6 and R7 are the riskiest: `Mailbox`'s `sending` as the
only mark keeps `Stream`'s guarantee that "undelivered" is final and resent first under the same
uuid, and each spec that instances a module compares its state counts before and after.

13. **What is left of the main sessions' work**, on the remodel's shape (`Screen` is built,
    F-113; the waiter is R5 and R7, the checked write R8, the end by SIGTERM R3 and R6, the
    reach across accounts R2, `Mover` R12): **interactive delegates** (`interactive: true`: an
    agent row of kind `delegate` whose turn state and transports are an interactive session's;
    built in F-137, with the `launch` transport, "Interactive delegates"),
    then **`Mains`** (item 6: what R9 leaves, the checkout, the pull after a landing and
    `start_main`; built in F-141, against `Checkout.tla`), then a main session's end, the
    operator's end of it, with its kept services (F-109's new-4) ending with it, and F-141's
    follow-ups (`resume_main` under its own lease, a refused start's brief settled, a locked
    checkout shown; built in F-143, against `Team.tla`). F-140's follow-ups (the dialog's press
    in a task, a person's clear of a cut press, the stop of a row on a dialog, a shortened
    imports path, the answer as an `Acts` row) and F-143's (the operator's resume of a main
    session, the end kept on the row, `main_starts`' `resume`) are built in F-144, against
    `Dialog.tla` and `Team.tla`.
14. **Mechanisms an app's policies stand on**, on the remodel's shape, in this order:
    - a delegate idle with no report, a value of `Sessions`' turn function that `Delegates`
      tells its parent, in `Delegate.tla` (built in F-150, "The delegate protocol");
    - admission is the `Scheduler`'s lease ("A lease"; its code after R12), asked by
      `Sessions`' start, `Delegates`, `Jobs` and a landing, in place of a check of its own in
      each; its refusal is `{:refused, {reason, retry_at}}`, never a failed run;
    - `Stop` held for an app callback, the hold kind `stop` of `Intake`, so an app's own check
      before a turn ends answers it;
    - copies by the file system's clone where it has one;
    - a start idempotent per branch, a lookup of the agent row: a second start answers the
      running delegate only while its session is live, and a row with no report whose session
      is gone does not count as running (built in F-150, `Delegate.tla`'s `StartAgain`).

    The fault ledger is R10. Which tests to rerun on a red, which edits to guard, and a replay
    suite are an app's policies, not the framework's. A re-entry brief after a reset and a
    reviewer with its acceptance list were too, until F-162 made them `delegate`'s `fresh` and
    `review` options (B11 below): the mechanism is the framework's, what the list says is the
    app's.

**The boxes** (F-162) come next, before the rest of item 14 and items 15 to 17, so that each
later unit is built behind one box's interface and the agents' seven verbs. Item 14's `Stop`
held for the app is a `Hold` kind and may go in beside them; it counts its blocks per agent,
since Claude Code overrides a `Stop` hook's block past 8 in a row with no tool call between, and
at the cap it hands the agent to a person as a `stop_cap` prompt in place of being overridden
(decided); the override is an action of the environment in its spec, and whether the waiter's
wakes count toward the cap is measured per Claude Code version (F-162's new-11; on 2.1.322 a turn's
end resets the count, whether a person's typed input or a wake starts the next, F-171). The
`stop_cap` prompt is the hold of the cap's last honored block: a person's "go on" is that block, and
past it the hold passes and the turn ends, recorded `capped`; a person who wants more sends a
message (F-167's new-1). Built in F-157 with a pause per agent and per project ("Intake"); until B6
the `stop_cap` row is `Intake`'s, answered by `Intake.answer/4`.

Skipped, decided by the operator (F-162): forcing a model to be deterministic, debate between
agents, outside record and replay libraries (the `Ledger`'s replay covers it), Claude Code's
checkpoints for rollback (worktrees stay what is rolled back), and post-mortems written by a model
(the `Ledger`'s facts instead). Each unit keeps
every gate green. Sizes are changed lines apart from fixtures, estimated by F-162. B1 is the
model before the code it describes (B4, B6, B8, B9, B11); B2 and B3 change no behavior.

- **B1. Model**, specs only, in five parts that may land apart. First each box's contract
  stated in its spec's header and as the properties it exports, and `Boxes.tla` (about +400),
  composing the boxes by their contracts: a delivery during a move, a lease across a dialog, a
  prompt across a restart, a remedy racing a fix, one agent's restart and the whole one
  (decided; built in F-163, "The model"). Then the restart as a step per agent
  (`Restart(a)`) beside the whole one in `Start.tla`, `Delegate.tla`, `Dialog.tla` and
  `Move.tla`, bounded by `MaxRestarts`, with state counts compared before and after (about
  +200; built in F-164, with `Delivery.tla`'s cut of a hand by its addressee's restart and
  `Delegate.tla`'s `WorkEndedIsFree`); `Prompt.tla` (about +300), instancing `Hold` and `Claim`, with `Dialog.tla`'s answer and
  `Team.tla`'s ask as its instances (built in F-167; `Team.tla`'s `AnswerClaimed` is left, its
  new-5); `Heal.tla` (about +250), instancing `Claim`: a symptom, the
  allow-list, a remedy claimed once per state, its precondition read before the claim, verified
  after, a cap per window that turns acting into a prompt; and `Delivery.tla`'s subscription
  (about +150): a row stored waiting on an event key, fired once by the event's fact (one
  recorded before the subscription since the moment it names too), then delivered as any row,
  with a restart between the fact and the fire.
- **B2. Box facades and the boundary gate**: one public module per box (`Sessions`, `Mailbox`,
  `Prompts`, `Team`, `Scheduler`, `Hosts`, `Watch`) and the `Ledger`'s in the base, with the
  interface above, every other module
  `@moduledoc false`, and `mix caf.deps` taught the box of each app so a call from outside a box
  goes only through its facade. No apps merge: the umbrella's layers and the gate already earn
  their keep, and merging buys only fewer `mix.exs` files (F-162's new-7). About +500, −150.
- **B3. The app's surface**: `CodingAgentFramework.child_spec/1` from one config struct checked
  whole, one supervisor of the boxes in order, `operate/4`, `view/2`, `query/2` and
  `subscribe/2`; `caf_example` keeps its config file and its console, and loses its
  supervisor's wiring. The ends (an ended agent's services ended) are the library's, since
  every app needs them (F-169's new-1); F-169 built `child_spec/1` and moved them. This is item 15's library supervisor, with the instance's name every
  per-instance `Registry` is named from. About +500, −800.
- **B4. One agent process per agent**, against B1's `Restart(a)`: `Sessions` becomes a
  `DynamicSupervisor` of agent processes, each under its own small supervisor with the app's
  restart budget, each the writer of its agent's row, re-adopting from the row at every
  `init`; the per-host and per-account supervisors; a budget run out recorded, for B6 to turn
  into a prompt. The largest unit of the path, since `Sessions` is the largest part: about
  +900, −700, and it may split by kind (a main session's, then a delegate's).
- **B5. The verbs**: `Team.operate/4` and the MCP endpoint serve `delegate`, `message`,
  `ask`, `look`, `wait_for` (answering `refused{not_built}` until B9) and `serve`, and the
  fixes `interrupt`, `resume`, `end` and `move`, over today's mechanisms; a main session's `end`, move and resume go to the app's surface;
  `reload_tools` stays hidden until F-162's new-2 is measured; `run` is gone (F-176).
  About +600, −700, most of it tool schemas and their tests.
- **B6. `Prompts`**, against `Prompt.tla` (its first part built in F-179: "Prompts" says what,
  with no table of its own): the `prompts` table, `open/2`, `answer/3`, `read/2`
  and the `prompts` cue; an ask, a held permission request (a subagent's included) and a startup
  dialog opened as prompts and answered through it; `answer_startup`, `Mailbox.answer/4` and the
  operator's request answer become the app's one `answer/3`; the `restarts` kind from B4. Then,
  one small unit each, the kinds that need a reading first: `plan`, `elicitation`, `limit` and
  `usage_credits` ("Usage limits", F-178), `login`, `exit` and onboarding, each checked against
  the pinned Claude Code version (F-162's new-10).
  About +600, −300, then +150 to +250 per kind.
- **B7. Facts and metrics**: `Store` appends a status fact to the table's own history in the
  transaction of each status write; the `Watch`'s named folds, `metrics/2` and `digest/2`;
  `look(what: :stuck)`. Detect and record only. About +600. Started in F-182: the `Watch`'s
  symptom record.
- **B8. Healing on an allow-list**, against `Heal.tla`: `Recoveries` becomes the `Watch`'s
  healer acting through `Team.operate/4`, its acts the default allow-list, the cap, and the
  `remedy` prompt. About +400, −250. Built in F-182 but the acts through `Team.operate/4`,
  which B5 makes; then each remedy of "One shape for every remedy" as its own small unit
  (`absent_main` and one clear built in F-183; `stuck_background` and `hooks_silent` in F-184).
- **B9. `wait_for`**, against `Delivery.tla`'s subscription: `Mailbox`'s `subscriptions`, fired
  by facts; a job's end, a service's line, port and exit, a delegate's idle and report, an
  answer. `service_wait`'s poll becomes a fact `Hosts` records. About +400, −150.
- **F-157**, as decided: the heavy `Bash` command rewritten into a wrapper under a lease; then
  `run` leaves the agents' list (about −200). Built in F-171 ("Intercepted, not added"); `run`,
  its late end and `MCP.caller/3` removed in F-176 (F-171's new-3).
- **B10. The intercepts**: `AskUserQuestion` opened as a prompt where no person attends; the
  `Agent` tool's named types answered with the `delegate` call to make; the `unenforced` fact
  and the `stuck` event raised from the hooks' rows and told to the parent. About +300.
- **B11. `delegate`'s options**, the model first: `Delegate.tla` gains `review` (the acceptance
  list fixed before the builder starts, a reviewer with a fresh context, read-only by its
  launch, that is not the builder, the report carrying the verdict), `variants` (each counted
  against the cap, refused `no_selector` without `select:`, one shared budget, at most one taken
  under `first_passing`, the others stopped by their parent's claim), `budget` and `steps` (a
  `tool` hold's deny past either, told to the parent once, never a kill) and `fresh` (F-150's
  start again, its first prompt the brief, the agent's progress note, the
  branch and its last results, recorded in the `Ledger`). Then each as its own unit. About +300
  of spec, then +300 to +400 each.
- **B12. Extensions**: the bundle in the config, its verb through `operate/4`, its skill in the
  launch, its context at a brief and by `additionalContext`, its events as facts, its guards and
  their counts, scoped per role and project. About +600.

The operator's decisions on the research survey (F-162) place three more pieces in these units:
the check of every tool call by the app's policies, each decision a row, goes in with B10 (the
held `PreToolUse` is built; what is new is the policy data per role, the correction before the
deny, and the deny rules beside each must-never policy, about +300 more); the legal acts per
state, written beside each spec and tested against it, go in with B5 (about +300); and the
reviewer, read-only by its launch, is B11's `review`. The fourth is its own unit:

- **B13. Replay in the gates** (decided): a real run's `Ledger` (acts, facts and each table's
  history) recorded whole, scrubbed of paths and names as `Screen`'s fixtures are, and kept per
  Claude Code version; a gate replays each recorded run through the folds, the legal-acts table and
  the settle rules of new code, and fails on any act the run took that the code would now refuse or
  settle otherwise. It goes after B7, which makes the histories. About +500, plus fixtures.

About 9,000 lines added and 3,500 removed in all, over about twenty units counting B1's parts,
B6's kinds and B11's options. What it buys: an agent's list from 25 tools to 7 verbs; a library
seen through 26 functions in seven boxes and the `Ledger`'s 5, instead of 577 in 29 apps; an
embedding app that hands one config to one supervisor; one process per agent, so one agent's
trouble stays its own and OTP heals the framework's own crashes within a budget; one inbox for
everything that waits on a person; and metrics, bounded healing, `wait_for`, review, variants,
budgets and extensions built once, each behind one interface. What stays as it is: every
mechanism inside the boxes, every spec but the additions of B1, the umbrella and its gates. The
cost is mostly B2, B3 and B5, which move no behavior and touch most apps' docs and many tests'
calls, and B4, which reshapes the largest part; the rest is new work that would cost more
without them.
15. **Packaging and toolchain**: one `coding_agent_framework` package; `Programs` looked up and
    checked at start, with a Homebrew setup documented; the Elixir and OTP floor tested; a
    library supervisor from a config struct, out of `caf_example`; accounts: how to log one in
    (`bin/caf-login`, built in F-146), and Keychain reads for held processes (`security` on the
    launch's `PATH`, and `USER`, the OS user's name the app gives: the Keychain item is named by
    `USER` alone, with no fallback to `LOGNAME` or the OS user name, F-146's new-3 as F-173 corrected it). Each
    pinned Claude Code version's check confirms both from a held session's login.
16. **What the app reads and drives**: structured reports with a schema and several per
    delegate; app metadata and names on agents (the metadata built in F-154: `meta:` at a
    start, `Sessions.put_meta/4` after, `Sessions.Agents.meta/1` to read); status with the
    last activity, cost and tokens,
    and a needs-input state; one activity feed per agent; an urgent message (interrupt, then
    message, as one checked step); one-off headless turns; the agent's identity for the app's own
    MCP servers; worktree base, reuse and removal; the source checkout's path for setup; a stable
    read API by id and name; a PubSub adapter for cues; a readable rendering of a delegate's log.
17. **`Stacks`**, the LiveView components (unstyled, with class hooks), and Ghostty (with other
    terminals by a callback).

The remote agents of the first plan (a session held on another host, its hooks forwarded back
over ssh, its session files and status line read there) are not built: agents run only on the
workstation. What is built stays keyed by host.
