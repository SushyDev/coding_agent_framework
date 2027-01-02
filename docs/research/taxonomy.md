# Taxonomy: the framework's terms and verbs, and how to reduce them

This note lists every name the framework exposes, shows where one concept has several names or
one name means several things, and proposes one name per concept. It is research for F-515 and
changes no code. The embedding app writes its own half of the same review; the two halves
merge section by section, so this note keeps the agreed order:

1. Owners
2. Inventory
3. Synonyms
4. Homonyms
5. Clashes with the app's names
6. One state set per subject
7. Renames
8. Deletions
9. Questions

The embedding app's draft raised six points about the framework (a to f). Each is answered where
it belongs: **a** in 8.1, **b** in 4.1, **c** in 5.2, **d** in 5.3, **e** in 6.3, **f** in 5.4.

All paths are relative to the repository root, at the commit this note was written on (the
parent of its own commit). Each mark in the tables is one of **keep**, **rename**, **merge** or
**drop**.

## 1. Owners

The framework owns every name below that a library app under `apps/` defines: the MCP tools and
their options, the `CodingAgentFramework` functions, the part names, the row statuses, the
refusal and unknown reasons, and the record kinds, statuses and link types. The embedding app
owns its config values (project names, account names, host names, heavy-command classes beyond
the framework's own), its extensions' tools, and every word its own views show.

Two rules follow from `docs/design.md` and are not changed here:

- The words in `docs/design.md` "Concepts" (lines 35 to 227) are the framework's vocabulary. An
  embedding app "may use other words for these things" and "adopts these words by reading this
  list" (`docs/design.md:39-42`). So where the two halves disagree on a framework concept, this
  note proposes the framework's word, unless the framework's word is itself the problem.
- A name an extension registers may not clash with a framework tool:
  `MCP.extensions/3` refuses `{:extension, name, :clashes}`
  (`apps/caf_mcp/lib/coding_agent_framework/mcp.ex:1004-1008`). So a framework rename can break an
  app's extension only by taking a name the app already uses; section 5 lists those risks.

## 2. Inventory

### 2.0 How it was collected

Every list below comes from one of these commands, run from the repository root, and can be
run again:

```sh
# MCP tools (the framework's own) and the operator-only list
grep -n '      name: "' apps/caf_mcp/lib/coding_agent_framework/mcp.ex
grep -n '@operator ~w\|@fixes' apps/caf_mcp/lib/coding_agent_framework/mcp.ex
# The records extension's acts
grep -n '@acts ~w' apps/caf_records/lib/coding_agent_framework/records/extension.ex
# CodingAgentFramework's public functions, and the Operator's
grep -n '^  def ' apps/caf_surface/lib/coding_agent_framework.ex
grep -n '^  def ' apps/caf_mcp/lib/coding_agent_framework/operator.ex
# Parts: one app per directory, its main module and the first line of its moduledoc
for d in apps/*/; do grep -m1 -h '^defmodule' $d/lib/coding_agent_framework/*.ex; done
# Row statuses: the compile-checked lists, then each table's moduledoc
grep -rnE '@[a-z_]*(status|state)[a-z_]* +(~w|\[)' apps/*/lib
grep -rnE '`(status|state|hold|outcome|move)` (is|:)' apps/*/lib
# Reasons: the head atom of every refused and unknown tuple
grep -rhoE '\{:(refused|unknown), *\{?:[a-z_]+' apps/*/lib \
  | sed -E 's/\{:(refused|unknown), *\{?:/\1 /' | sort | uniq -c | sort -rn
# Record kinds, statuses and link types
grep -n '@kinds\|@types' apps/caf_records/lib/coding_agent_framework/records.ex
grep -n '@active\|@statuses' apps/caf_records/lib/coding_agent_framework/records/status.ex
# Design nouns
awk 'NR>=35 && NR<=227 && /^- \*\*/ {print NR": "$0}' docs/design.md
```

Counts of a name's uses (the cost columns in section 7) are `grep -rE '<name>' apps/*/lib | wc
-l` and the same over `apps/*/test`, with the pattern shown in the table.

### 2.1 MCP tools and their acts

The framework serves 39 tools from one list, `@tools`
(`apps/caf_mcp/lib/coding_agent_framework/mcp.ex:367-888`). An agent sees 24 of them, a main
session 25 (`merge` is a main session's alone, `mcp.ex:991-993`), and the operator 38 (all but
`merge`): 14 are the operator's alone (`@operator`, `mcp.ex:348`). The app adds its
extensions' tools after them; the library ships one extension, `records`.

| Name | Kind | Defined at | Seen by | Meaning |
|---|---|---|---|---|
| `message` | verb | `mcp.ex:369` | every agent | Sends text along an edge; `mode` `steer` (default) or `next_turn`; `key`, `ref`, `quiet`. |
| `start_delegate` | verb | `mcp.ex:396` | every agent | Starts a delegate; answers its name or its place in the queue. |
| `run_delegate` | verb | `mcp.ex:408` | every agent | Starts a delegate and holds the call for its report, up to `timeout`. |
| `start_main` | verb | `mcp.ex:424` | every agent | Starts a main session of a project, the brief as its first message. |
| `service_start` | verb | `mcp.ex:436` | every agent | Holds a program as a service on a host, in a copy of the worktree. |
| `services` | noun reader | `mcp.ex:464` | every agent | Lists every service. |
| `service_logs` | noun reader | `mcp.ex:469` | every agent | Reads a service's output from an offset. |
| `service_send` | verb | `mcp.ex:485` | every agent | Types text into a service's terminal. |
| `service_wait` | verb | `mcp.ex:494` | every agent | Waits for a log line, a port, or the service's exit. |
| `service_restart` | verb | `mcp.ex:522` | every agent | Restarts a service the caller or its child owns. |
| `service_stop` | verb | `mcp.ex:527` | every agent | Ends a service the caller or its child owns. |
| `service_hand` | verb | `mcp.ex:532` | every agent | Hands a service to the parent or a child. |
| `agents` | noun reader | `mcp.ex:541` | every agent | The tree, one line per agent, with filters and pages. |
| `cost` | noun reader | `mcp.ex:566` | every agent (a delegate is refused) | Tokens per turn, grouped or listed. |
| `look` | noun reader | `mcp.ex:596` | every agent | One agent's state and newest entries; or an ask's stored answer. |
| `screen` | noun reader | `mcp.ex:614` | every agent | One capture of an agent's terminal. |
| `transcript` | noun reader | `mcp.ex:622` | every agent | An agent's conversation entries by page, or raw bytes. |
| `interrupt` | verb | `mcp.ex:639` | every agent | Ends a delegate's running turn, under a claim. |
| `answer` | verb | `mcp.ex:644` | every agent | Allows or denies a delegate's open permission request (`dialog:` is the request id). |
| `resume` | verb | `mcp.ex:658` | every agent | Resumes a delegate whose process died. |
| `stop` | verb | `mcp.ex:663` | every agent | Ends a delegate for good once its report is delivered. |
| `move` | verb | `mcp.ex:676` | every agent | Moves a delegate to another account. |
| `ask` | verb | `mcp.ex:712` | every agent | Asks a person one to four questions; the answer comes as a message. |
| `merge` | verb | `mcp.ex:848` | main sessions | Squash-merges a pull request of the project's repository. |
| `reload` | verb | `mcp.ex:885` | every agent | Reloads the caller's own tools. |
| `answer_startup` | verb | `mcp.ex:686` | operator | Answers a startup dialog (`trust` or `imports`). |
| `end_main` | verb | `mcp.ex:701` | operator | Ends a main session for good. |
| `withdraw` | verb | `mcp.ex:749` | operator | Withdraws an open ask a person dismissed. |
| `reload_plugins` | verb | `mcp.ex:760` | operator | Types `/reload-plugins` into an idle interactive session. |
| `set_model` | verb | `mcp.ex:767` | operator | Types `/model` into an idle interactive session. |
| `set_effort` | verb | `mcp.ex:779` | operator | Types `/effort` into an idle interactive session. |
| `allow_action` | verb | `mcp.ex:791` | operator | Writes the narrowest permission rule for one refused call. |
| `remove_allowed` | verb | `mcp.ex:803` | operator | Takes such a rule out again. |
| `allowed_actions` | noun reader | `mcp.ex:813` | operator | Lists those rules. |
| `hold_host` | verb | `mcp.ex:823` | operator | Stops new grants to a pool host; `end: true` ends its work. |
| `release_host` | verb | `mcp.ex:839` | operator | Lets grants go to a pool host again. |
| `login_start` | verb | `mcp.ex:859` | operator | Starts `claude auth login` on an account. |
| `login_screen` | noun reader | `mcp.ex:866` | operator | A login's screen and state. |
| `login_send` | verb | `mcp.ex:873` | operator | Types the browser's code into a running login. |

The `records` extension is one tool whose acts are an option, `act`
(`apps/caf_records/lib/coding_agent_framework/records/extension.ex:27-28`):

| Act | Kind | Defined at | Meaning |
|---|---|---|---|
| `create` | verb | `extension.ex:27` | Creates a record of a kind; `asked: true` marks the newest typed input. |
| `get` | noun reader | `extension.ex:27` | One record with its links. |
| `list` | noun reader | `extension.ex:27` | Records by kind, status, project or link. |
| `link`, `unlink` | verb | `extension.ex:27` | Adds or removes a typed link. |
| `move` | verb | `extension.ex:27` | Changes a feature's status by hand, with a reason. |
| `search` | noun reader | `extension.ex:27` | Records whose title or body match. |
| `mark` | verb | `extension.ex:27` | Files the caller's newest open request to a feature, or to none. |
| `repo` | verb | `extension.ex:29` | Runs an act a records repository declares (`op`, `args`, `then`). |

Inside the server, four tools are grouped as **fixes** (`@fixes ~w(interrupt answer resume
stop)`, `mcp.ex:339`): a parent's acts on a child under a claim.

### 2.2 The app's surface

`CodingAgentFramework` (`apps/caf_surface/lib/coding_agent_framework.ex`, written `M` below)
has 34 public functions; `CodingAgentFramework.Operator`
(`apps/caf_mcp/lib/coding_agent_framework/operator.ex`, written `O`) has 25, each one MCP tool
called as the operator.

| Name/arity | Kind | Defined at | Meaning |
|---|---|---|---|
| `child_spec/1`, `start_link/1` | verb | M:155, M:218 | Starts the tree from one checked config. |
| `server/1` | noun reader | M:294 | The framework's tmux server. |
| `processes/1` | noun reader | M:308 | The process holder over `<home>/d`. |
| `agent_rows/1`, `agent_rows/2` | noun reader | M:337, M:738 | Agent rows (delegates included), by instance or key. |
| `post_widget/3` | verb | M:382 | Posts an app widget into an agent's conversation. |
| `conversation/3` | noun reader | M:449 | An agent's conversation in a running instance. |
| `holds/2` | noun reader | M:603 | The leases, their jobs, the copies and the pressure. |
| `home_kind/1` | noun reader | M:775 | Whether the home holds agents. |
| `metrics/2` | noun reader | M:796 | Named metrics over a window. |
| `costs/2` | noun reader | M:813 | Token costs per turn. |
| `parts/1` | noun reader | M:863 | Each part's process by key. |
| `subscribe/2`, `unsubscribe/2`, `topics/1` | verb, verb, reader | M:940, M:952, M:965 | Cues by topic. |
| `prompts/2`, `answered/2` | noun reader | M:996, M:1092 | Open prompts; prompts that closed. |
| `answer/4` | verb | M:1016 | Answers a prompt by id, once. |
| `hide/3`, `unhide/3` | verb | M:1139, M:1151 | Sets a prompt aside for a person, and back. |
| `start_login/2`, `login_screen/2`, `login_send/3` | verb, reader, verb | M:1034, M:1045, M:1058 | An account's login. |
| `check_ask/1` | verb (check) | M:1076 | Checks an ask's questions. |
| `refusals/2`, `allowed_actions/2` | noun reader | M:1109, M:1125 | Refused calls; the rules allows wrote. |
| `symptoms/2`, `remedies/2` | reader, reader and verb | M:1167, M:1195 | The `Watch`'s record and allow-list (and its approve and revoke). |
| `limited/1` | noun reader | M:1182 | Accounts at a usage limit now. |
| `reads/0`, `writes/0` | noun reader | M:1266, M:1294 | What each part reads and writes. |
| `resources/1`, `job_units/3` | noun reader | M:2344, M:2362 | What the `Scheduler` leases, and a job's units. |
| O: `start_delegate`, `start_main`, `end_main`, `message`, `interrupt`, `reload_plugins`, `set_model`, `set_effort`, `answer`, `withdraw`, `answer_startup`, `allow_action`, `remove_allowed`, `allowed_actions`, `hold_host`, `release_host`, `resume`, `stop`, `move`, `service_send`, `service_restart`, `service_stop`, `login_start`, `login_screen`, `login_send` | as the tool | O:44 to O:337 | Each the MCP tool of the same name, as the operator. |

Also public in `caf_surface`: `Config` (`new/1`, `extensions/2`, `dialog/3`, `nice/2`, …,
`apps/caf_surface/lib/coding_agent_framework/config.ex:637-1319`), `Home`, `Home.Lock`
(`take/1`, `release/1`), `Home.Owner`, `ToolHooks`, `Usable`, `Ends` and `Endpoint`.

### 2.3 Parts

One app per part (`apps/`, 47 directories). `caf_example`, `caf_real` and `caf_test` are not
library parts.

| App | Main module | Box (`docs/design.md:274-280`) | One-line meaning (moduledoc) |
|---|---|---|---|
| `caf_accounts` | `Accounts` | Sessions | The Claude accounts, each with its config directory. |
| `caf_acts` | `Acts` | base ("Ledger") | The ledger of acts: written before, settled after. |
| `caf_app_widgets` | `AppWidgets` | — | Widgets an app posts into an agent's conversation. |
| `caf_backgrounds` | `Backgrounds` | Sessions | Who started each background command, what still runs, and the stop of one. |
| `caf_cli` | `ClaudeCLI` | Sessions | One session's command line and environment. |
| `caf_copies` | `Copies` | Hosts | A host's copy of each worktree. |
| `caf_cues` | `Cues` | base ("Ledger") | Hands each cue to the parts that read its topic. |
| `caf_delegates` | `Delegates` | Team | The delegate protocol. |
| `caf_grants` | `Grants`, `Extension` | Team | Who may act on whom, by the tree's edges; the extensions. |
| `caf_holder` | `Holder` | base | dtach on one host: holds a process on a socket. |
| `caf_home_move` | `HomeMove` | — | Moves a home's data to the `caf` user. |
| `caf_hosts` | `Hosts` | — (shares the `Hosts` box's name) | What the framework knows of each remote host. |
| `caf_inlet` | `Inlet` | Sessions | The checked typed write into an interactive session. |
| `caf_intake` | `Intake` | Sessions | Hook events in; the holds. |
| `caf_jobs` | `Jobs` | Hosts | One-off commands on a host, in a copy. |
| `caf_logins` | `Logins` | — | Each account's login. |
| `caf_mailbox` | `Mailbox` | Mailbox | Every delivery. |
| `caf_mains` | `Mains` | Team | Each project's main sessions and its checkout. |
| `caf_mcp` | `MCP`, `Operator` | Team | The agents' tools; the operator's acts. |
| `caf_merge` | `Merge` | — | Squash-merges a pull request once the app's check passes. |
| `caf_mover` | `Mover` | Sessions | Moves a session between accounts. |
| `caf_prompts` | `Prompts` | — (the `Prompts` box lists mechanisms, no app) | One inbox of prompts. |
| `caf_records` | `Records` | — (an extension, "Records") | Features, knowledge, proofs, releases and links. |
| `caf_recoveries` | `AbsentMains`, `HooksSilent`, `StuckBackgrounds`, `Limits`, `Recoveries` | Watch | Healers and detectors of symptoms. |
| `caf_refusals` | `Refusals` | — | Each refused tool call, and the operator's allows. |
| `caf_registry` | `Registry` | Sessions | Reads Claude Code's session files. |
| `caf_repo_acts` | `RepoActs` | — (an extension) | One records repository's acts. |
| `caf_runs` | `Runs` | Hosts | Heavy commands, taken transparently. |
| `caf_sampler` | `TmuxSampler` | Sessions | Samples one host's tmux server and sockets. |
| `caf_scheduler` | `Scheduler` | Scheduler | The lease ledger. |
| `caf_screen` | `Screen` | Sessions | Reads a pane's screen. |
| `caf_services` | `Services` | Hosts | Programs kept on a host. |
| `caf_sessions` | `Sessions` | Sessions | One host's session lifecycle. |
| `caf_shell` | `Shell`, `Host`, `PhysicalPath`, `Programs` | base | Runs programs on a host. |
| `caf_store` | `Store`, `Reader` | base | The SQLite table code; the readers' loop. |
| `caf_stream` | `Stream` | Sessions | The one writer for headless delegates. |
| `caf_surface` | `CodingAgentFramework` | the app's surface | The config, the tree, the calls. |
| `caf_tmux` | `Tmux` | Sessions | Sessions, panes and writes on one tmux server. |
| `caf_tool_home` | `ToolHome` | base | Where every program keeps its state. |
| `caf_tracker` | `Tracker` | Watch | The fold every view reads. |
| `caf_transcripts` | `Transcripts`, `WidgetRules` | Sessions | Reads transcripts; the app's widget rules. |
| `caf_turn_costs` | `TurnCosts` | — | The token cost of each turn. |
| `caf_usage` | `Usage` | Scheduler | Each account's allowance and usage limit. |
| `caf_waits` | `Waits` | Sessions | What agents wait for, held by the framework, and the wake at its end. |
| `caf_watch` | `Watch` | — (shares the `Watch` box's name) | The symptom record and the remedies' allow-list. |
| `caf_widgets` | `Widget` | — | The one envelope every automated text is shown as. |

Twelve library apps (`caf_app_widgets`, `caf_home_move`, `caf_logins`, `caf_merge`,
`caf_refusals`, `caf_records`, `caf_repo_acts`, `caf_turn_costs`, `caf_watch`, `caf_widgets`,
`caf_hosts`, `caf_prompts`) are in no box's "Holds today's apps" column; three of them
share a box's name.

### 2.4 Row statuses

No table has a SQL `CHECK` on its status; only `agents` and `delegates` keep their list in a
compile-checked attribute. The rest are in the table's moduledoc.

| Table (column) | Values | Defined at |
|---|---|---|
| `agents` (`status`) | declared, starting, dialog, running, stopping, stopped, refused, unknown, orphan, ended | `apps/caf_sessions/lib/coding_agent_framework/sessions/table.ex:174` |
| `agents` (`move`, a move's phase) | draining, stopping, copying, resuming | `sessions/table.ex:57` |
| `delegates` (`status`) | waiting, starting, resuming, going_on, running, finished, failed, refused | `apps/caf_delegates/lib/coding_agent_framework/delegates/table.ex:82` |
| `delegates` (`report`, `seat`) | none, held, taken; closing, free, asking | `delegates/table.ex:18`, `:28-30` |
| `messages` (`status`) | queued, sending, delivered, ended, withdrawn, unknown, undelivered, kept, carried, superseded | `apps/caf_mailbox/lib/coding_agent_framework/mailbox/table.ex:13-22` |
| `messages` (`kind`) | msg, brief, resume, reply, report, notice, notify, ask, answer, withdrawn | `mailbox.ex:981`, `:420`, `:448`, `:1640`, `mailbox/table.ex:183` |
| `main_starts` (`status`) | waiting, starting, running, refused | `apps/caf_mains/lib/coding_agent_framework/mains/starts.ex:9-21` |
| `checkouts` (`state`) | absent, cloning, failed, ready, behind, dirty, ahead, off_trunk | `apps/caf_mains/lib/coding_agent_framework/mains/table.ex:8-10` |
| `services` (`state`) | asked, starting, running, ending, ended, restarting, refused | `apps/caf_services/lib/coding_agent_framework/services/table.ex:7-10` |
| `jobs` (`state`) | asked, starting, running, exited, timedout, canceled, lost, refused, interrupted | `apps/caf_jobs/lib/coding_agent_framework/jobs/table.ex:6-10` |
| `runs` (`state`) | queued, sent, ended, lost, refused, unknown | `apps/caf_runs/lib/coding_agent_framework/runs/table.ex:8-9` |
| `leases` (`outcome`) | granted, refused | `apps/caf_scheduler/lib/coding_agent_framework/scheduler/table.ex:8` |
| prompts (derived) | open, answering, cut, unknown | `apps/caf_prompts/lib/coding_agent_framework/prompts.ex:40-43` |
| `acts` (`status`; `outcome`) | skipped, claimed, acted, settled, interrupted; recovered, failed, unknown, verified, not_verified | `apps/caf_acts/lib/coding_agent_framework/acts.ex:14-18`, `:55` |
| `records` (`status`, features) | triage, research, development, review, test, landing, landed, blocked, dropped | `apps/caf_records/lib/coding_agent_framework/records/status.ex:22-23` |
| `copies` (`state`) | free, taken, syncing, synced, starting, cut | `apps/caf_copies/lib/coding_agent_framework/copies/table.ex:7-9` |
| `logins` (`state`) | logged_in, logged_out, expired, unknown | `apps/caf_logins/lib/coding_agent_framework/logins/table.ex:8-9` |
| `intake_events` (`hold`) | held, deciding, answered, expired, passed, lost, unknown | `apps/caf_intake/lib/coding_agent_framework/intake/table.ex:11-13` |
| `symptoms` (`status`) | open, asked, answered, passed | `apps/caf_watch/lib/coding_agent_framework/watch/table.ex:12-13` |
| `allowed` (`state`) | waiting, ok, unknown | `apps/caf_refusals/lib/coding_agent_framework/refusals.ex:445`, `:457`, `:728` |
| `mcp_calls` (`state`) | called, answered, cut | `apps/caf_mcp/lib/coding_agent_framework/mcp/table.ex:7-9` |

The column is `status` in seven tables, `state` in eight, `outcome` in `leases`, `hold` in
`intake_events` and `move` for a move. A move has no table of its own: it is a phase on the
agent row and an `acts` row with act `move` (`apps/caf_mover/lib/coding_agent_framework/mover.ex:230`).

### 2.5 Refusal and unknown reasons

The library builds 615 distinct refusal reasons (171 of them `{:bad, X}`) in 1,337 places
across 43 apps, and 130 distinct unknown reasons in 319 places. The full list, with counts,
first places, meanings and the scanner that counts them, is the appendix
`docs/research/taxonomy-reasons.md`. The ones an agent or the app meets most:

| Reason | Kind | Places | First defined at | Meaning |
|---|---|---|---|---|
| `{:bad, field}` | refusal | 345 (171 fields) | `apps/caf_mcp/lib/coding_agent_framework/mcp.ex:1193` (`:args`) | An argument is missing or out of shape. |
| `:no_session` | refusal | 21 | `apps/caf_mains/lib/coding_agent_framework/mains.ex:756` | No agent row by that name. |
| `:settled` | refusal | 18 | `apps/caf_delegates/lib/coding_agent_framework/delegates.ex:761` | The row already ended; nothing is left to act on. |
| `:operator_only` | refusal | 11 | `mcp.ex:1206` | Only the operator may call this. |
| `:not_running` | refusal | 10 | `apps/caf_logins/lib/coding_agent_framework/logins.ex:249` | The target is not running. |
| `:not_held` | refusal | 9 | `delegates.ex:2577` | The request named is not held. |
| `:ended` | refusal | 7 | `apps/caf_jobs/lib/coding_agent_framework/jobs.ex:1467` | The target already ended. |
| `:moving`, `:moved` | refusal | 6, 6 | `delegates.ex:442`, `:2662` | A move is under way; the work moved. |
| `{:claimed, by}`, `{:already_claimed, by}` | refusal | 2 | `apps/caf_acts/lib/coding_agent_framework/acts.ex:423`, `:503` | Another actor holds the claim (open, or acted). |
| `{:not_legal, state, act}` | refusal | design only | `docs/design.md:403` | Not built: the seven verbs' monitor. |
| `{:timeout, ms}` | unknown | 42 | `acts.ex:306` | A call to a process timed out; the work may have happened. |
| `{:exit, reason}` | unknown | 34 | `acts.ex:307` | A call to a process exited; effect unknown. |
| `:store_busy` | unknown | 7 | `logins.ex:321` | The store was busy; the write may not have happened. |

### 2.6 Record kinds and link types

| Name | Kind | Defined at | Meaning |
|---|---|---|---|
| `feature` (`FEAT-n`) | record kind | `apps/caf_records/lib/coding_agent_framework/records.ex:51` | A piece of work a person asked for, with a status. |
| `knowledge` (`KB-n`) | record kind | `records.ex:51` | An article that states something learned. |
| `proof` (`PRF-n`) | record kind | `records.ex:51` | Evidence that a feature works: a title and a body. |
| `release` (`REL-n`) | record kind | `records.ex:51` | A record that contains the features shipped together. |
| `contains` | link type | `records.ex:53` | Holds another record; never in a cycle. |
| `proves` | link type | `records.ex:53` | A proof proves a feature; moves it to `test`. |
| `relates` | link type | `records.ex:53` | Is related. |
| `blocks` | link type | `records.ex:53` | Blocks the other. |
| `supersedes` | link type | `records.ex:53` | Replaces the other. |
| `split_from` | link type | `records.ex:53` | New work split from a landed feature. |
| `operator`, `main`, `event`, `records` | mover of a status | `records/status.ex:49` | Who moved a feature's status. |

### 2.7 Nouns `docs/design.md` defines

"Concepts" (`docs/design.md:35-227`) defines 63 terms. All are nouns, except `Move` (an act).

| Group | Terms (line) |
|---|---|
| Agents | Agent (45), Main session (47), Delegate (53), Builder and reviewer (60), Operator (66), Subagent (69), Parent and child (71), The tree (73), Brief and report (75), Message (77), Notice (79), Ask (81), Widget (84) |
| Machines and work | Workstation (90), Host (92), Job (94), Service (96), Copy (98), Pool host (102), Resource and lease (105), Slot and seat (108), Heavy command (110), Landing (113), Gate, budget check, pressure check (115) |
| Accounts | Account (121), Allowance (122), Move (125) |
| Code | Project (129), Trunk (130), Checkout (131), Worktree (144), Stack (146), Unit, capacity unit, systemd unit (147) |
| Records | Record (154), Feature (156), Knowledge (158), Proof (159), Release (160) |
| Holding and viewing | Embedding app (165), Framework home (168), Server (177), Viewer (179), Claim (182), Delivery and transport (185), Hold (191) |
| Boxes and verbs | Box (196), Verb (200), Intercept (203), Fact (206), Act (208), Prompt and typed input (212), Agent process (216), Subscription (218), Symptom (220), Remedy (222), Extension (224) |

Terms the design uses often but does not define there: `Ledger` (the base of `caf_acts` and
`caf_cues`, `docs/design.md:285-288`), cue, topic, fix, healer, run (of a heavy command),
dialog, waiter, request, turn, idle, limit.

### 2.8 Where the docs and the code disagree

| # | The docs say | The code does | Evidence |
|---|---|---|---|
| D1 | An agent sees "seven verbs": `delegate`, `message`, `ask`, `look`, `steer`, `wait_for`, `serve` ("Concepts" and Principle 1). | 39 tools; 24 for a delegate. `delegate`, `steer`, `wait_for` and `serve` do not exist. | `docs/design.md:200-202`, `:234`, `:383-393`; `mcp.ex:367-888` |
| D2 | `steer` is a verb that acts on a subtree (interrupt, resume, stop, move, a service's send). | `steer` is a `message` mode: put the text into the running turn. | `docs/design.md:391`; `mcp.ex:379-381`, `apps/caf_mailbox/lib/coding_agent_framework/mailbox.ex:83` |
| D3 | `Sessions.steer/3`, `Team.operate/4`, `Hosts.serve/3`, `Mailbox.subscribe/3`, `Watch.view/2` are the box interfaces. | None of these exist (the view is `Tracker.view/2`). No `Team` module, no `Ledger` module. `Hosts` (`caf_hosts`) keeps host readings only. | `docs/design.md:274-341`; `grep -rn 'defmodule CodingAgentFramework.Team\b' apps` is empty |
| D4 | The `Scheduler`'s class is `builders`. | The class is `:builder`. | `docs/design.md:63`, `:1881`; `apps/caf_scheduler/lib/coding_agent_framework/scheduler.ex:8` |
| D5 | A builder is "a delegate started with `review: true`"; two lines on, `role: builder` is "any delegate that builds". | No `review:` option exists. `builder` is the lease class of every delegate. | `docs/design.md:60-65`; `grep -rn 'review:' apps/caf_delegates/lib` finds none |
| D6 | "Subscription: an agent's `wait_for` on an event, one row in `Mailbox`". | No such row. `subscribe` is the app's subscription to cues. | `docs/design.md:218`; `apps/caf_surface/lib/coding_agent_framework.ex:940`, `apps/caf_cues/lib/coding_agent_framework/cues.ex:87` |
| D7 | "A version of Claude Code is written 'Claude Code version', never 'release'". | The `screen` tool tells agents "the Claude Code release"; `Inlet` refuses `:no_release` and `{:unknown_release, r}`. | `docs/design.md:160-161`; `mcp.ex:617`, `:918`; `apps/caf_inlet/lib/coding_agent_framework/inlet.ex:186`, `:236` |
| D8 | "Move: ending a main session on one account and resuming it on another." | `move` moves a delegate (the tool) or any session (`Mover`). | `docs/design.md:125`; `mcp.ex:676-679`; `apps/caf_mover/lib/coding_agent_framework/mover.ex:3` |
| D9 | "No agent ever runs on a host other than the workstation." | `Host`'s moduledoc: "A machine agents run on". | `docs/design.md:92-93`; `apps/caf_shell/lib/coding_agent_framework/host.ex:3` |
| D10 | `Mailbox` kinds are "message, reply, report, notice". | The stored kind is `msg`; `notify` is a tenth kind, a push for an ask. | `mailbox.ex:256`, `:981`, `:2529`, `:1640` |
| D11 | "Off the agents' list: … `reload`". | `reload` is on every agent's list. | `docs/design.md:676-681`; `mcp.ex:885` |
| D12 | "From 25 tools to 7". | 39 tools, 14 of them operator-only. | `docs/design.md:681`; `mcp.ex:348` |
| D13 | "`Intake` keeps six kinds" of hold. | Seven: `denied` was added (F-490d), and section "Intake" says seven. | `docs/design.md:192`, `:1605`, `:1726` against `:4350`; `apps/caf_intake/lib/coding_agent_framework/intake.ex:826` |

## 3. Synonyms

One concept, two or more names. "Uses" counts the lines in `apps/*/lib` that hold the name.

| # | Concept | Names in use | Evidence | Proposal |
|---|---|---|---|---|
| S1 | A delegate | delegate, builder, child | `docs/design.md:53`, `:60-65`; class `:builder` (`apps/caf_delegates/lib/coding_agent_framework/delegates.ex:965`, `:1977`); "child" for any lower edge (`docs/design.md:71`) | **delegate** for the agent; **child** only for the edge; **builder** only as a record's `role` (section 4, H9). |
| S2 | A main session | main session, main, top agent, parent, root | `docs/design.md:47`, `:73`; agent row kind `main` (`sessions/agents.ex:95`) | **main session** in prose, `main` as the row kind; **parent** only for the edge. |
| S3 | Ending an agent for good | `stop` (tool), `end_main` (tool), `end_session` (a headless line), "ended" (row), "finished" (delegate row) | `mcp.ex:663`, `:701`; `apps/caf_stream/lib/coding_agent_framework/stream.ex:159`; `sessions/table.ex:174`; `delegates/table.ex:82` | One verb, **end**, for every agent kind; see R4. |
| S4 | Ending a turn | `interrupt`, "a pause", `urgent` (design), `steer` mode | `mcp.ex:639`; `docs/design.md:161`, `:391` | **interrupt**. |
| S5 | Starting a delegate | `start_delegate`, `run_delegate`, design's `delegate` | `mcp.ex:396`, `:408`; `docs/design.md:387` | One tool with a `wait` option; see M2. |
| S6 | Reading an agent | `look`, `agents`, `screen`, `transcript`, `conversation/3`, `agent_rows/1` | `mcp.ex:541`, `:596`, `:614`, `:622`; `M:337`, `M:449` | **look** with `what:`; see M1. |
| S7 | Text the framework sends an agent about another | notice, notify, tell (`:tell`), widget | `mailbox.ex:448`, `:1640`; `docs/design.md:607`; `docs/design.md:84` | **notice** for the row kind; `notify` becomes `notice` with its own `ref`. |
| S8 | A person's question | ask, prompt, dialog, request, `AskUserQuestion` | `mcp.ex:712`; `docs/design.md:81`, `:212`; `mcp.ex:648` | See H4: **ask** for the agent's act, **prompt** for the inbox row. |
| S9 | Answering a prompt | `answer` (tool), `answer_startup`, `answer/4`, `withdraw`, `hide` | `mcp.ex:644`, `:686`, `:749`; `M:1016`, `M:1139` | **answer** for every prompt, by prompt id; `withdraw` stays the act that closes without an answer. |
| S10 | A lease's capacity unit | slot, seat, capacity unit, units, resource | `docs/design.md:105-109`; `M:2362` | Keep: the design already says slot is a host's and seat an agent's. |
| S11 | Pausing a pool host | `hold_host`/`release_host`, "held away" (`Hosts.held/2`), `host_holds` | `mcp.ex:823`, `:839`; `apps/caf_hosts/lib/coding_agent_framework/hosts.ex:174` | **pause_host**/**resume_host** (see 4.1, "hold"). |
| S12 | Starting a login | `start_login/2` (surface), `login_start` (tool and `Operator`) | `M:1034`; `mcp.ex:859`; `O:329` | **login_start** everywhere, so the three login calls share a prefix. |
| S13 | Token cost | `cost` (tool), `costs/2` (surface), `TurnCosts`, `turn_costs` | `mcp.ex:566`; `M:813` | Keep both: the tool and the function read the same rows, and the plural fits a list. |
| S14 | Healing | fix, recovery, remedy, heal, healer, `Recoveries` | `mcp.ex:339`; `docs/design.md:222`; `apps/caf_recoveries` | **fix** for a parent's or operator's act on a child; **remedy** for the healer's approved act; drop "recovery" (R10). |
| S15 | Done, per table | ended, finished, settled, exited, delivered, landed | section 2.4 | See section 6. |
| S16 | Wanted, nothing sent | queued, asked, claimed, waiting, starting | section 2.4 | See section 6. |
| S17 | Status column name | `status`, `state`, `outcome`, `hold`, `move` | section 2.4 | **status** for every table's lifecycle column (section 6). |
| S18 | A delivery's text kind | `msg` (stored), `message` (frame and docs) | `mailbox.ex:981`, `:2529` | **message** in both. |

### 3.1 Near-duplicate reasons

From the appendix's sections 3 and 4 (`docs/research/taxonomy-reasons.md`); paths there are
`<app>/<file>:<line>` under `apps/<app>/lib/coding_agent_framework/`.

| # | One fact | Reasons in use | Evidence | Proposal |
|---|---|---|---|---|
| N1 | A named thing is not there | `:no_session`, `:unknown_session`, `:no_session_id`, `{:no_delegate, n}`, `{:unknown_agent, n}`, `{:no_job, id}`, `{:no_run, id}`, `{:no_record, id}`, `:no_message`, `:no_ask`, `:unknown_act`, `{:unknown_project, p}`, `{:unknown_account, n}`, `:no_account`, `:not_found` | `delegates.ex:778`, `grants.ex:321`, `mains.ex:756`, `transcripts.ex:245`, `accounts.ex:106`, `usage.ex:125`, `refusals.ex:400` | One shape, `{:no, noun, name}`, or at least one prefix (`no_`). A mistyped agent name reads `:no_delegate` or `:unknown_agent` by which part answered. |
| N2 | A part is not started | `:no_inlet`, `:no_mover`, `:no_prompts`, `:no_scheduler`, `:no_transcripts`, … (refusals); `{:exit, reason}` (unknown) for the same dead process elsewhere | `delegates.ex:2562`, `mcp.ex:1219`; `acts.ex:307` | `{:no_part, name}`. |
| N3 | A call did not answer in time | `{:timeout, ms}`, `{:exit, reason}`, `{:no_answer, reason}` (`cues.ex:103`), the same `catch :exit` in about 25 apps | appendix 3.4 | One `{:unknown, {:no_answer, why}}`; `:no_answer` in `mailbox.ex:1410` (no stored answer yet) becomes `:not_answered`. |
| N4 | Ended or gone | `:ended`, `{:ended, s}`, `:gone`, `:settled`, `:stopped`, `:scheduler_ended`, `:agent_gone`, `:group_gone`, `:caller_gone` | appendix 3.6 | `:ended` for a row that ended; `:gone` for a process seen dead; `:settled` dropped for `:ended`. `jobs.ex:1074` turns `{:ended, s}` into `{:unknown, {:settled, s}}` for one row. |
| N5 | Busy or taken | `:busy`, `{:claimed, by}`, `{:already_claimed, by}`, `:turn_running`, `{:turn_held, h}`, `:session_running`, `{:running, n}`, `:login_running`, `{:not_free, s}` | appendix 3.3 | Keep `claimed` (a claim); the rest `{:busy, what}`. |
| N6 | Live against not live | `:live` (refused because alive) and `{:not_live, s}`, `:not_running` (refused because not alive) | appendix 3.7 | `:already_live` and `:not_running`. |
| N7 | Two conventions for a bad argument | `{:bad, :name}` and `:bad_name`, `:bad_session`, `:bad_text`, … | appendix 3.8 | `{:bad, field}` only. |
| N8 | One fact refused in one layer, unknown in another | `:sqlite`, `:db`, `:forward`, `:settled`, `:no_stream`, `:no_session`, `:not_followed`, `:usage` | appendix 4 | Keep both classes (a read that failed is unknown, a write refused is refused), but one head atom per fact. |
| N9 | Same atom, two facts | `:no_exit` (a dialog with no exit key; a job with no exit file; a process alive at its deadline); `:not_found` (no refusal row; a program not installed) | appendix 4 | Split: `:no_exit_key`, `:no_exit_file`; `:no_program` for the second `:not_found` (`hosts.ex:333` already rewrites it so). |

## 4. Homonyms

One name, two or more things.

### 4.1 The embedding app's point b: waiting, hold, steer, dialog and move

**waiting** (seven meanings)

| Meaning | Where | Proposed name |
|---|---|---|
| A start refused at a usage limit, waiting for the reset | `delegates/table.ex:82`, `apps/caf_mains/lib/coding_agent_framework/mains/starts.ex:70-78` | **limited** (the word `agents` and `Usage` already use, `M:1182`) |
| A headless turn not ended yet | `apps/caf_delegates/lib/coding_agent_framework/delegates/turn.ex:150-162` | **running** |
| A turn waiting on a person (a held permission request) | `apps/caf_sessions/lib/coding_agent_framework/sessions/turn.ex:27`, `:109` | **asking** |
| An allow rule not yet read back | `apps/caf_refusals/lib/coding_agent_framework/refusals.ex:445` | **writing** |
| A held hook request | `apps/caf_intake/lib/coding_agent_framework/intake/plug.ex:129` | **held** (the hold's own word) |
| A main session's held Stop hook that takes due text ("waiter") | `docs/design.md:1605`, `mailbox.ex:2504` | **waiter** (keep; it is a transport) |
| What an agent waits on, `waits_on=` | `apps/caf_mcp/lib/coding_agent_framework/mcp/agent_view.ex:11` | **waits_on** (keep; it is a list, not a status) |

**hold** (nine meanings)

| Meaning | Where | Proposed name |
|---|---|---|
| dtach keeping a process on a socket | `Holder`, `apps/caf_holder/lib/coding_agent_framework/holder.ex:3` | **hold** (keep: the original meaning) |
| A hook request held open with a deadline | `Intake` holds, `docs/design.md:191`, `intake/table.ex:11-13` | **hold** (keep; design term) |
| The operator stopping grants to a pool host | `hold_host`, `mcp.ex:823`; `host_holds` table | **pause_host** |
| A host not answering, so no new work goes there | `Hosts.held/2`, `hosts.ex:165-174` | **away** (its own refusal already says `host_away`) |
| What uses the machine now (leases, jobs, copies) | `CodingAgentFramework.holds/2`, `M:603` | **usage** or **leases**; see Q6 |
| A lease's taken units | `resources … held: 2` in `holds/2`'s answer, `M:598` | **taken** |
| Whether a row is an agent of the tree | `Sessions.Agents.holds?/1`, `apps/caf_sessions/lib/coding_agent_framework/sessions/agents.ex:95` | **in_tree?** |
| Sessions told Stream the process is held | `Stream.held/3`, `stream.ex:108` | keep (it is the first meaning) |
| A delegate's report kept for its parent | `delegates.report = held`, `delegates/table.ex:18` | **kept** |

**steer** (four meanings)

| Meaning | Where | Proposed name |
|---|---|---|
| A message mode: into the running turn at its next tool call | `mcp.ex:379-381`, `mailbox.ex:83`, `:299` | **now** (paired with `next_turn`); see Q2 |
| The transport that carries that row (`via: "steer"`) | `apps/caf_mailbox/lib/coding_agent_framework/mailbox/transport.ex:31` | **tool_context** |
| The design's verb for acts on a subtree | `docs/design.md:391` | **fix** (the code's word, `mcp.ex:339`), or drop with the seven-verb plan |
| The design's `Sessions.steer/3` | `docs/design.md:301-311` | drop from the design (not built) |

**dialog** (four meanings)

| Meaning | Where | Proposed name |
|---|---|---|
| Claude Code's startup dialog (trust, imports), an agent row status | `apps/caf_sessions/lib/coding_agent_framework/sessions/dialog.ex:3`, `sessions/table.ex:174` | **dialog** (keep) |
| A permission request's id, the `answer` tool's `dialog:` argument | `mcp.ex:644-656` | **request** |
| `AskUserQuestion`'s drawn menu, read off the screen | `docs/design.md:634-639` | **menu** (the design's own word there) |
| A prompt shown "as a dialog" by an app | `apps/caf_mailbox/lib/coding_agent_framework/mailbox/ask.ex:6-8` | **prompt** |

**move** (five meanings)

| Meaning | Where | Proposed name |
|---|---|---|
| A session from one account to another | `Mover`, `mover.ex:3`, `:131`; tool `move`, `mcp.ex:676` | **move** (keep; design term) |
| The phase column of that move | `agents.move`, `sessions/table.ex:57` | **move** (keep) |
| A feature's status change | `records(act: move)`, `extension.ex:27`; `Records.move/4`, `records.ex:171`; `Status.moves/3` | **set_status** |
| A home's data to another user | `HomeMove`, `apps/caf_home_move/lib/coding_agent_framework/home_move.ex:3` | **home transfer** (`HomeTransfer`) |
| An agent row "moving" (refused while a move runs) | `stop` tool's text, `mcp.ex:665-668` | keep (it is the first meaning) |

### 4.2 Other homonyms

| # | Name | Meanings | Evidence | Proposal |
|---|---|---|---|---|
| H1 | **act** | an `Acts` row; a verb's `act:` option; the records tool's `act`; a person's answer `"act"` to a remedy prompt; a records repo's acts (`RepoActs`) | `docs/design.md:208-211`; `extension.ex:27`; `apps/caf_watch/lib/coding_agent_framework/watch.ex:256`; `apps/caf_repo_acts` | Keep **act** for the `Acts` row. The records option becomes **op** (the repo act already uses `op`). The remedy answer becomes **apply**. |
| H2 | **grant** | `Grants` (who may act on whom, by edges); a pool lease's grant to a host | `apps/caf_grants/lib/coding_agent_framework/grants.ex:3`; `docs/design.md:102-104`, `mcp.ex:823-829` | Keep **grant** for the lease; rename the part `Grants` to **Edges** (Q5). |
| H3 | **run** | `run_delegate`; `Runs` (heavy commands); a `runs` row (one heavy command's life, many jobs); `Hosts.run/3` in the design; `caf_real`'s "end-to-end run"; `bin/run` logs | `mcp.ex:408`; `apps/caf_runs/lib/coding_agent_framework/runs.ex:3`; `runs/table.ex:8`; `apps/caf_real/lib/caf_real.ex:3` | Keep **run** for one heavy command's execution (section 5.3); drop `run_delegate` (M2). |
| H4 | **ask / prompt / request** | ask: an agent's question (tool, row kind `ask`); prompt: any row waiting on a person; request: a permission request, a lease request, a person's typed request kept as a feature | `mcp.ex:712`; `prompts.ex:40`; `docs/design.md:4566-4583` | Keep **ask** and **prompt**. "request" alone stays a lease request; a permission request is a **permission prompt**; a person's typed request is **typed input** (the design's term, `:212-215`). |
| H5 | **ended** | an agent done for good; a message closed undelivered; a turn that ended; a service, a run | `sessions/table.ex:174`; `mailbox/table.ex:16`; `docs/design.md:1705` | Keep for agents, services and runs. A message closed undelivered becomes **dropped**; a turn's end stays "ended" only as a turn state (it is never a row status). |
| H6 | **stopped** / `stop` | `stopped`: the process is gone, the row may start again; tool `stop`: ends a delegate for good (row `ended`); hold kind `stop` (the `Stop` hook) | `sessions/table.ex:174`; `mcp.ex:663`; `docs/design.md:1605` | The tool becomes **end** (R4), so `stopped` keeps one meaning. |
| H7 | **reload** | `reload` (an agent's own tools); `reload_plugins` (types `/reload-plugins`) | `mcp.ex:885`, `:760` | Keep both; rename `reload` to **reload_tools** (R8). |
| H8 | **subscribe** | the app's cue subscription; the design's agent subscription (`wait_for`) | D6 | Keep for cues; the design's agent one is **wait** when built. |
| H9 | **builder** | lease class of every delegate; a delegate with `review: true`; a record's role | D4, D5 | **delegate** as the class; **builder** only as a record's `role`. |
| H10 | **Hosts** / **host** | the design's `Hosts` box (jobs, services, copies); `caf_hosts` (readings of remote hosts); `Host` struct (a machine agents run on) | D3, D9 | Keep **host**; fix `Host`'s moduledoc; the box name stays a design grouping. |
| H11 | **Watch** | the design's box (tracker, recoveries); the `caf_watch` app (symptoms, allow-list) | `docs/design.md:280`; `watch.ex:3` | Keep; the design's box table lists `caf_watch`. |
| H12 | **cut** | an MCP call a restart ended; a cut sync; a dialog press cut by a restart; a mark cut | `mcp/table.ex:9`; `copies/table.ex:9`; `prompts.ex:42` | Keep: one meaning, a step a restart or a deadline broke. |
| H13 | **passed** | a hook let through without a decision; a symptom no longer read | `intake/table.ex:12`; `watch/table.ex:13` | Symptom's becomes **cleared** (the surface's `clear` already says so, `docs/design.md:341`). |
| H14 | **asked** | jobs and services: wanted, nothing sent; symptoms: a remedy prompt open | `jobs/table.ex:6`; `watch/table.ex:12` | Jobs and services become **queued** (section 6); symptoms keep **asked**. |
| H15 | **release** | a lease's release; `release_host`; `Home.Lock.release/1`; the record kind `release`; a Claude Code version (D7) | `scheduler/table.ex:13`; `mcp.ex:839`; `records.ex:51` | Keep for the lease and the record; `release_host` goes with H2's rename (S11); D7 becomes "version". |

## 5. Clashes with the app's names

This half names no app tool, so it lists the framework names an embedding app is likely to
reuse for something else, and answers the app's points c, d and f.

### 5.1 Framework words an app is told it may replace

`docs/design.md:39-42` lets an app say "a machine for a host, a builder for any delegate, a slot
for a lease, a run for a job". Three of those four are names the framework itself uses for
another thing: `builder` is the lease class of every delegate (H9), `slot` is one capacity unit,
not a lease (`docs/design.md:108`), and `run` is a heavy command's whole life (H3). An app that
takes these words gives each two meanings at the seam. **Proposal**: drop that sentence's list,
and keep only "an app shows its own words; across the seam it uses these".

### 5.2 Point c: one proof concept

A framework proof is a record of kind `proof` (`PRF-n`, `records.ex:51`): a title, a body, a
project, who made it and when, and links (`proves` to a feature). It has no status, no kind of
evidence, no commit, no claim text and no attachment; its evidence is the body's text. A
`proves` link moves its feature from `development` to `test` (`docs/design.md:4538`, `:4810`).

It could be the only proof concept if the app keeps the evidence's typed fields (kind, claim,
commit, files) as its own data keyed by the `PRF-n` key, and writes the `proves` link when the
evidence is attached. Then one key names the proof in every chat, and the feature moves by the
framework's event. What the record cannot do today is check the evidence: a body is free text.
Adding typed fields to the record would be a new mechanism; this note does not propose it (see
Q7).

### 5.3 Point d: job and heavy command

In the framework these are three things, each with its own row:

- a **heavy command** is the agent's `Bash` command the app's list names heavy
  (`docs/design.md:110`);
- a **run** is one heavy command's whole life, from its first ask to its end, one row in `runs`
  (`runs/table.ex:8`), named `run-<id>`; on a pool it may send several jobs;
- a **job** is one command on one host, in a copy, with an exit code and a log, one row in
  `jobs` (`apps/caf_jobs/lib/coding_agent_framework/jobs.ex:3`), named `run-<id>-<n>` when a run
  sends it. A landing is a job the app runs with no run.

So renaming "job" to "run" would give two rows one name. **The framework's view**: keep
**job** (one command on one host) and **run** (one heavy command's execution); "heavy run" is a
fine name for a run in the app's views, since every run is of a heavy command. The term to drop
is the `run_delegate` tool (M2), the only "run" that is neither.

### 5.4 Point f: one ask

The framework's `ask` (`mcp.ex:712`, `apps/caf_mailbox/lib/coding_agent_framework/mailbox/ask.ex`)
supports:

- one to four questions, each with a header, a text, two to four options (label and
  description, labels distinct) and `multiSelect`;
- an answer per question of the labels chosen and the person's own text, at least one of the
  two (`ask.ex:10-13`), so a free-text answer is supported;
- an id at once, and the answer later as one message ending with the marker `[answer <id>
  <uuid>]`; the stored answer read again with `look(ask: id)` (`mcp.ex:596-605`);
- a push to the person's phone through the main session (`mailbox.ex:1630-1643`, F-483);
- the operator's `withdraw` with a reason the agent reads in the answer's place (`mcp.ex:749`),
  and `hide`/`unhide` in the app's inbox (`M:1139`);
- one inbox for every prompt (`prompts/2`, `answer/4`), so an ask, a permission request and a
  startup dialog are answered from one place.

What an app-side ask tool would lose by moving to it: any field the framework does not store
(a deadline with a default answer for an ask: the `Prompts` kinds declare those per kind, and
`ask`'s kind has none today; more than four questions or options; attachments or images in a
question; a question addressed to a named person). **The framework's view**: one ask is right;
an app that needs one of those fields should report it as a finding rather than keep a second
tool.

## 6. One state set per subject

### 6.1 The same lifecycle under different words

Most tables follow one lifecycle: wanted, being sent, running, ended, with three ways to fail.
Today each names the steps its own way (section 2.4):

| Step | `agents` | `delegates` | `main_starts` | `services` | `jobs` | `runs` | `messages` | Proposed |
|---|---|---|---|---|---|---|---|---|
| wanted, nothing sent | declared | waiting | waiting | asked | asked | queued | queued | **queued** |
| being sent | starting | starting, resuming, going_on | starting | starting | starting | — | sending | **starting** (`sending` for a message) |
| live | running | running | running | running | running | sent | — | **running** |
| ended well | stopped, ended | finished | — | ended | exited | ended | delivered | **ended** (`delivered` for a message) |
| refused, nothing ran | refused | refused | refused | refused | refused | refused | — | **refused** |
| end not read | unknown, orphan | failed | — | — | lost | lost, unknown | unknown | **lost** when the evidence says gone, **unknown** when nothing answered |
| cut by a restart | — | — | — | — | interrupted | — | — | **interrupted** (as `acts`) |

The clearest case: one delegate is `finished` in `delegates` and `ended` in `agents`
(`delegates/table.ex:82`, `sessions/table.ex:174`). **Proposal**: `delegates.finished` becomes
`ended`, and its `failed` stays (a notice is its report).

### 6.2 Column names

`status` in seven tables, `state` in eight (`checkouts`, `services`, `jobs`, `runs`, `copies`,
`logins`, `allowed`, `mcp_calls`), `outcome` in `leases`, `hold` in `intake_events`. Worse,
`acts.state` is not a status at all (the target's state, `acts/table.ex:32`) and
`symptoms.state` is a detector key. **Proposal**: every lifecycle column is `status`; `state`
stays only where it names the target's state (`acts`, `symptoms`). `checkouts.state` is a
reading, not a lifecycle, and may stay `state`.

### 6.3 Point e: the record statuses as an app's feature states

A feature's statuses are `triage`, `research`, `development`, `review`, `test`, `landing`,
`landed`, `blocked` and `dropped` (`records/status.ex:22-23`), with the transition table at
`docs/design.md:4534-4544`: events move a feature forward (a research delegate, a builder, a
reviewer starts; a proof is linked), hand moves take any edge, `blocked` returns only to where
it came from, `landed` is final, and `dropped` goes back only to `triage`.

They cover a unit's path from a request to trunk. They do not cover:

- **waiting on the operator**: a feature whose next step is a person's decision is `blocked`,
  with its reason; there is no separate state;
- **planned or approved** before work: `triage` covers both "new" and "accepted";
- **released**: a release is a record that `contains` features, not a status;
- **reopened** after landing: never; new work is a new feature linked `split_from`.

**The framework's view**: the set is complete for the lifecycle the framework can see events
for. An app that needs "approved" or "waiting on the operator" as a state of its own should ask
for it as a status here, not keep a second set.

## 7. Renames

### 7.1 Glossary: one name per concept

| Concept | Name | Replaces | Mark |
|---|---|---|---|
| A Claude Code session the framework holds | agent | session (for the agent) | keep |
| An agent at the top of a project | main session (row kind `main`) | top agent, root | keep |
| An agent a main session starts | delegate | builder (as an agent), `:builder` class | keep; rename class |
| The edge between levels | parent, child | — | keep |
| Text along an edge | message (stored kind `message`) | `msg` | rename (kind) |
| Text from the framework about another agent | notice | notify, tell | merge |
| Into the running turn | `mode: now` | `mode: steer` | rename (Q2) |
| An agent's question to a person | ask | — | keep |
| Anything waiting on a person | prompt | dialog (for a permission request), request | keep |
| A permission request | permission prompt (`answer(request:)`) | `answer(dialog:)` | rename |
| Claude Code's trust or imports screen | startup dialog | — | keep |
| End a turn | interrupt | pause, urgent | keep |
| End an agent for good | end | `stop`, `end_main` | merge (R4) |
| Process gone, may start again | stopped | — | keep |
| Start a delegate | start_delegate (with `wait`) | `run_delegate` | merge (M2) |
| Read an agent or the tree | look (`what:`) | `agents`, `screen`, `transcript` | merge (M1) |
| A parent's or operator's act on a child | fix | steer (design verb) | keep |
| The healer's approved act | remedy | recovery | rename part |
| A row of the ledger | act | — | keep |
| The records tool's option | op | act | rename |
| A feature's status change | set_status | move | rename |
| A session between accounts | move | — | keep |
| A home's data to another user | home transfer | home move | rename |
| dtach keeping a process; a held hook request | hold | — | keep |
| The operator's pause of a pool host | pause_host, resume_host | `hold_host`, `release_host` | rename |
| A host that does not answer | away | held | rename (`Hosts.held/2`) |
| Who may act on whom | edges (`Edges`) | `Grants` | rename (Q5) |
| One command on one host | job | — | keep |
| One heavy command's execution | run | — | keep |
| A Claude Code version | version | release (D7) | rename (text) |
| Lifecycle column | status | state, outcome, hold | rename |
| Wanted, nothing sent | queued | asked, waiting | rename |
| Ended well | ended | finished, exited | rename |
| Start a login | login_start | `start_login/2` | rename |
| Reload the caller's own tools | reload_tools | reload | rename |

### 7.2 Each rename's cost

"lib" and "test" are lines in `apps/*/lib` and `apps/*/test` that hold the pattern; "files" is
the files under `apps/`; "design" is the lines in `docs/design.md`. **API** means the
`CodingAgentFramework` or `Operator` functions an app calls change. **MCP** means the tools,
options or values an agent sees change, so every running agent needs `reload` and every skill
or prompt that names the old word needs an edit.

| # | Rename | Pattern | lib | test | files | design | API | MCP |
|---|---|---|---|---|---|---|---|---|
| R1 | "Claude Code release" to "version" in the `screen` text and `Screen`'s doc | `Claude Code release` | 2 | 0 | 1 | 0 | no | text only |
| R2 | `Host`'s moduledoc: "a machine that runs jobs and services" | — | 1 | 0 | 1 | 0 | no | no |
| R3 | `start_login/2` to `login_start/2` | `start_login` | 16 | 19 | 5 | 1 | yes | no |
| R4 | `stop` and `end_main` to one `end` (a delegate or a main session, by target) | `"stop"`, `end_main` | 60 | 71 | 41 | 14 | yes (`Operator.stop`, `end_main`) | yes |
| R5 | Scheduler class `:builder` to `:delegate`; design `builders` to `delegate` | `:builder\b\|"builder"` | 25 | 69 | 19 | 2 | config (`classes`) | no |
| R6 | Mailbox kind `msg` to `message`, `notify` to `notice` | `"msg"\|'msg'`, `kind: "notify"` | 10 | 13 | 11 | 0 | rows (`agent_rows`, `conversation/3`) | no |
| R7 | message `mode: steer` to `mode: now` | `steer` | 148 | 96 | 9 | 38 | yes (`Mailbox` options) | yes |
| R8 | `reload` to `reload_tools` | `"reload"` | ~5 | ~10 | 4 | 1 | no | yes |
| R9 | `hold_host`/`release_host` to `pause_host`/`resume_host`; `Hosts.held/2` to `away/2` | `hold_host\|release_host` | 34 | 37 | 8 | 2 | yes | yes (operator only) |
| R10 | `caf_recoveries` to `caf_healers` (`Recoveries` to `Healers`) | `Recoveries` | 41 | 70 | 22 | 41 | no (internal part) | no |
| R11 | records `act` to `op`; act `move` to `set_status` | `"move"`, `"act"` in records | 22 | 35 | 15 | 1 | yes (`Records.move/4`) | yes |
| R12 | `answer(dialog:)` to `answer(request:)` | `dialog` in `mcp.ex:644-656` | ~10 | ~15 | 4 | 3 | yes (`Operator.answer/4`) | yes |
| R13 | `delegates.finished` to `ended`; jobs and services `asked` to `queued`; `exited` to `ended` with its code | each value | ~40 | ~120 | ~20 | ~20 | rows | text of answers |
| R14 | `state` columns to `status` | `state` in the eight tables | many | many | ~30 | ~30 | rows | no |
| R15 | `Grants` to `Edges` | `Grants` | ~60 | ~80 | ~25 | 27 | no (internal) | no |
| R16 | `HomeMove` to `HomeTransfer` | `HomeMove` | ~20 | ~30 | ~8 | ~5 | yes | no |

A table rename (R13, R14) needs a migration of the SQLite files. The design's rule is breaking
changes over compatibility, so each would be a reset of the table, written in its unit's note.

### 7.3 Order, cheapest and most confusing first

1. **Unit 1, text only** (R1, R2, D7, D9, D10, D11, D12 and 5.1's sentence): the docs and two
   moduledocs, no behavior. Under 50 lines.
2. **Unit 2, `steer`** (R7, then the design's `steer` verb dropped or renamed): the most
   confusing name, since the design teaches one meaning and the tool another. Needs Q2 first.
3. **Unit 3, end** (R4): the tool `stop` that writes `ended` while `stopped` means resumable is
   the second most confusing. Needs Q3.
4. **Unit 4, small API names** (R3, R8, R12): three renames with few callers.
5. **Unit 5, the lease class** (R5) and the design's builder entry (D5).
6. **Unit 6, Mailbox kinds** (R6).
7. **Unit 7, records** (R11), with the app's skills that name `act: move`.
8. **Unit 8, host pause** (R9).
9. **Unit 9 and later, statuses** (R13, R14), one table per unit, each with its reset.
10. **Part names** (R10, R15, R16) last: internal, many lines, little confusion for agents.

## 8. Deletions

### 8.1 Point a: the seven verbs against the served tools

The design names seven verbs; the server has 39 tools (D1, D12). The gap is not drift: the
seven-verb surface was decided in F-162 and never built, while each unit since added the tool it
needed. **The framework's view**: the design must say which surface is true today, and the set
should shrink, but not to seven in one step.

- The design's "Concepts" and Principle 1 should name the served set and mark the seven verbs
  as the target ("decided, not built"), so no agent reads a tool that does not exist.
- The set shrinks by merges whose callers are few and whose answers already overlap. M1 to M4
  below take the 24 tools a delegate sees to 15, with no new mechanism: each is one tool's
  options over existing calls.

### 8.2 Merges and drops

| # | Item | Mark | Into | Cost | Why |
|---|---|---|---|---|---|
| M1 | `agents`, `screen`, `transcript` | merge | `look(what: tree \| state \| screen \| transcript)` | MCP; 3 tools; their tests | Four tools read one agent or the tree; the design decided this (`docs/design.md:390`). |
| M2 | `run_delegate` | merge | `start_delegate(wait: seconds)` | MCP; `run_delegate` 25 lib, 38 test lines | One start with a wait; the name `run` is taken (5.3). |
| M3 | `services`, `service_logs` | merge | `look(what: services \| logs)` | MCP | Readers, like M1. |
| M4 | `service_send`, `service_restart`, `service_stop`, `service_hand` | merge | `service(name, act: send \| restart \| end \| hand)` | MCP; 4 tools | One target, four fixes. |
| M5 | `stop`, `end_main` | merge | `end` (R4) | MCP and API | One act, split by target kind. |
| M6 | `set_model`, `set_effort`, `reload_plugins` | merge | `switch(agent, model:, effort:)` and `reload_plugins` kept | operator MCP | `set_model` and `set_effort` are one act typed into one session. |
| M7 | `allow_action`, `remove_allowed`, `allowed_actions` | keep | — | — | Three acts on one table; the names already share a stem. |
| M8 | `answer_startup` | merge | `answer/4` by prompt id | operator MCP | The design already says so (`docs/design.md:1366`). |
| M9 | `mode: next_turn` | keep | — | — | Needed beside `now`. |
| M10 | `notify` kind | drop | `notice` (R6) | rows | One kind for framework text. |
| M11 | `Sessions.steer/3`, `Team.operate/4`, `Hosts.serve/3`, `wait_for` in the design | drop from the design, or mark "target" | — | docs | Not built (D3). |
| M12 | The design's `builder` meaning "`review: true`" | drop | — | docs | Not built (D5). |
| M13 | `cost` | keep | — | — | Its own reader, scoped by role. |

## 9. Questions

Each is a taste or product choice; the recommendation comes first.

- **Q1. The seven verbs.** Shrink the served set in steps (M1 to M5, 24 to 15 for a delegate)
  and mark the seven as the target, or rewrite the design to the 39 served tools and drop the
  seven? **Recommend**: shrink in steps and mark the target; reuse the existing calls, no new
  mechanism. Doing nothing keeps agents reading a design whose verbs do not exist.
- **Q2. `steer`.** The message mode `steer` (built, F-458) or the design's `steer` verb (not
  built) keeps the word. **Recommend**: neither; the mode becomes `now` beside `next_turn`, and
  the design's verb becomes the fixes it already lists. Cost: R7, 9 files, and every agent
  prompt that says `mode: steer`.
- **Q3. One end.** Merge `stop` and `end_main` into `end`? **Recommend**: yes; who may end a main
  session (the operator alone) stays a grant, not a tool name.
- **Q4. Status words.** Adopt one lifecycle set (`queued`, `starting`, `running`, `ended`,
  `refused`, `lost`, `unknown`, `interrupted`) across tables, one table per unit? **Recommend**:
  yes, starting with `delegates.finished` to `ended`, the one a person sees twice for one
  delegate.
- **Q5. `Grants`.** Rename the part to `Edges`, so "grant" means only a pool lease's grant?
  **Recommend**: yes but last; it is internal and no agent sees it.
- **Q6. `holds/2`.** Rename the surface's `holds/2` to `usage/2` (what uses the machine now)?
  **Recommend**: `leases/2`; it reads the leases first and the rest by them.
- **Q7. Proof.** Keep the `PRF-n` record as the one proof, with the app's typed evidence keyed by
  it, or add typed fields to the record? **Recommend**: key the app's evidence by `PRF-n`; adding
  fields is a new mechanism and needs its own decision.
- **Q8. Feature statuses.** Add an `approved` or `waiting_on_operator` status for an app, or keep
  `triage` and `blocked` with a reason? **Recommend**: keep; a reason already says why.
