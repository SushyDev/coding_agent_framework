# coding_agent_framework

Run many Claude Code agents on your own machines, and keep them reliable.

You work with one chat per project. That chat hands work to other Claude Code sessions, each in
its own git worktree, on whichever of your Claude accounts has the most room for the days until
its weekly reset. Their tests and dev
servers run on any host you own. The framework starts, watches and stops all of them, delivers
every message exactly once, and asks a person whenever it cannot decide. It is an Elixir and OTP
library with SQLite tables, and an embedding app adds its own policies and screens on top.

## Key features

- **Native Claude Code and its verbs.** An agent is a real Claude Code session, plus `delegate`,
  `message`, `ask`, `look`, `wait_for` and `serve`, and the fixes on its own subtree:
  `interrupt`, `resume`, `end` and `move`.
- **A tree of agents.** Main sessions start delegates, delegates use Claude Code's own subagents,
  and each agent talks to its parent and its children.
- **Every tool call is checked** by the app's policies before it runs.
- **Balanced across accounts.** A session starts on the usable account with the most room for the
  days until its weekly reset, and
  moves to another account with one press, keeping its name.
- **Jobs and services on any host**, run in an exact copy of the agent's worktree, with a pool of
  hosts placed by measured room.
- **One inbox for people.** Permissions, questions, dialogs, plans and limits wait in one place,
  answered once.
- **Every outcome is explicit**: ok, refused with a reason, or unknown. No hidden retry, wait or
  fallback.
- **Nothing global, and a crash stays local.** One config, one supervisor and one process per
  agent; a restart adopts what runs, and never relaunches it.
- **State for LiveView frontends** that follows what really runs, without lag or drift.

## Why it is different

- **The model comes first.** Every protocol over time (tmux, dtach, moves, delegates, delivery,
  leases) is written in TLA+ and checked with TLC before the code it describes. The specs are in
  [`model/tla/`](model/tla/).
- **Every act is a row before it acts.** The ledger in SQLite is the only truth. Views, metrics
  and the agents' own view of the tree are folds of those rows.
- **Exactly-once delivery into agents.** A brief, a report or a message is one row, delivered
  once and in order into an ended turn. A draft a person is typing is never touched.
- **Bounded self-healing.** OTP restarts the framework's own crashes within a budget. Outside
  that, only remedies a person approved act, once per state and capped; everything else is a
  prompt to a person.
- **Nothing by guesswork.** Work is placed by a lease, acted on by a claim, and ended by pid and
  start time.

The eight rules behind these points are in [docs/design.md](docs/design.md#principles).

## How it fits together

Seven boxes, each a small interface over a modeled inside, all writing to one ledger:

```mermaid
flowchart LR
  you([You, or your app])
  agents["Agents<br/>Claude Code and seven verbs"]
  team["Team<br/>the tree, the verbs, who may act"]
  sessions["Sessions<br/>one process per agent"]
  mailbox["Mailbox<br/>text in once, in order"]
  prompts["Prompts<br/>what waits on a person"]
  scheduler["Scheduler<br/>admits work"]
  hosts["Hosts<br/>jobs and services in a copy"]
  watch["Watch<br/>see, measure, heal as approved"]
  ledger[("Ledger<br/>every act and fact a row")]

  you --> team
  agents -->|verbs| team
  team --> sessions & mailbox & scheduler & hosts
  sessions --> agents
  mailbox --> sessions
  sessions & mailbox & watch --> prompts
  you -->|answer| prompts
  ledger --> watch
  watch --> you
```

The full picture, with every part and app, is in [docs/technical.md](docs/technical.md).

## Quick start

You need [Nix](https://nixos.org) and [devenv](https://devenv.sh) 2.x. Every other tool
(Erlang, Elixir, tmux, dtach, Claude Code, git, gh and the TLA+ tools) comes from devenv, pinned
by `devenv.lock`. The framework runs on macOS and Linux.

1. Clone the repository and enter its environment:

   ```sh
   git clone <repository URL> coding_agent_framework
   cd coding_agent_framework
   devenv shell
   ```

2. Run the gates: format, compile, the apps' declared dependencies, the tests and the model
   check.

   ```sh
   devenv test
   ```

   No gate starts the real Claude Code: a stand-in plays it.

3. Run the example app against the real Claude Code. Write a config file
   (`CodingAgentFramework.Example.ConfigFile` documents every key), log your accounts in, and
   start it:

   ```sh
   bin/caf-login --setup <config>
   bin/caf-example <config>
   ```

   This opens an IEx shell with the operator's console, such as `agents(caf)` and
   `start_main(caf, …)`. The steps are in
   [docs/technical.md](docs/technical.md#running-the-example-app), and
   [docs/e2e.md](docs/e2e.md) walks through a whole run.

## Status

The framework runs every part in one supervision tree, and each part is built from a checked
model. It is under active development, one reviewed unit at a time; what each unit added is in
[docs/technical.md](docs/technical.md#status).

## Documentation

- [docs/design.md](docs/design.md): the design, its terms, the rules learned from running agents
  this way, and the order of the units.
- [docs/technical.md](docs/technical.md): the parts, the apps, the status and development.
- [docs/e2e.md](docs/e2e.md): the end-to-end run against the real Claude Code.
- [docs/build-notes/](docs/build-notes/): what each unit built, measured and found.
- [model/tla/](model/tla/): the TLA+ specs.

## License

Apache-2.0; see [LICENSE](LICENSE).
