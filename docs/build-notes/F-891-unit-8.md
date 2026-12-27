# F-891 unit 8: caf's tools and the app's tools for an agent on another host

An agent on a host calls tools through its node. This note holds the shape and the model. Units 8a and 8b are built,
each with a note of its own.

## The shape

**One way for a call that the instance answers** (`HostCall.tla`):

1. The agent calls the node's own MCP listener. The node looks whether the client still waits
   (`LateCall.tla`). It then writes the call's row and the fact `call` in one commit. The call has a
   random id of its own.
2. The instance applies the fact: a row in `host_calls`, `owed`, in the commit that moves the cursor.
   An id that it has already makes no second call. A call under an older fence is refused there.
3. A process of the instance makes the call through `MCP`, under the same id. The call log's row is written
   before the act. A row that is there already is answered from, and nothing acts again.
4. The outcome goes to the call log. Then `host_calls` and the order `answer` are written in one commit.
5. The node marks the call `writing`, writes the answer to the open connection, and settles the order.

**When the agent does not wait that long**, the node marks its row `later`, then answers
`{call: id, outcome: message}`. That is so at two times:

- the client's tool timeout, less the margin, as today;
- the link has been down for 15 s, the time after which a cut is shown. A call made after that is told so at once.

The answer's order then finds no open call and is refused. The instance puts the outcome into the mail,
under the key `mcp-call:<id>`. The mail brings it to the agent as any message (`HostMail.tla`).

**What a restart does.**

| Restarted | Between | What follows |
|---|---|---|
| The node | the row and the answer | The connection breaks. The row is `later`, and the outcome is a message |
| The node | the write and its settling | Not known whether it was read. The outcome is a message too |
| The instance | the fact and the call log's row | The call is made. Nothing had acted |
| The instance | the call log's row and the outcome | `unknown`. It is never made again |
| The instance | the outcome and the order | The order is written from the call log |
| The node's store is lost | any | What the instance had is answered by message. A call that never crossed never acted |

**An outcome may be told twice, and never not at all.** When a write was cut, nobody knows whether the
agent read it. The message names the call's id, so the second one reads as the same. The act itself was once.

**The node does not see that an agent repeats a call.** A call whose connection broke reads as an error. If
the agent makes it again, that is a new call with a new id. It is the same today when the app restarts.

**An answer that is too long** for the link (1 MiB) keeps its `ok`, `refused` or `unknown`. Its value is
`too_large` with the size and the call's id. The act was done, so it must not read as a failure.

## `place:` on the app's tools

Each tool says `place: :node` or `place: :instance`. `Extension.check` refuses a tool with neither:
`{:extension, "kb", {:place, "kb_find"}}`.

**An app can't add the key before the release that knows it.** Today's check refuses an unknown key. If the
same release required the key, both changes would have to be one step. So there are two releases:

1. *8a* takes `place:` and checks its value. A tool without it goes on as today for agents on the
   workstation. An agent on a host can't call it: `{:refused, {:no_place, name}}`.
2. The app takes that release and gives every tool a place. Nothing changes for its agents here.
3. *8e* refuses a tool with no place, at the start.

How an app chooses:

| The tool | Its place |
|---|---|
| Reads or writes the caller's worktree, or runs a program there | `:node` |
| Reads the app's tables, the tree or the mail, lands, or pushes | `:instance` |
| Does both | Two tools, or `:instance` with the content as an argument. A path of the caller's means nothing at the instance |

A tool on the node gets nil for each part that only the instance has. `later` with `place: :node` is refused
by the check: a node has no mail. For an agent on the workstation both places run where they run today.

**A tool on the node** runs in the node, with the caller's name, within its own `timeout`. The node knows
the worktree, the project and the parent from the start's order. The instance is not asked. The call is a row of the
node's call log, written before it acts. A node that restarts in the middle marks it `cut`, and it does not
run again.

## caf's own tools

| Tool | Where | Why |
|---|---|---|
| `reload_tools`, `tools/list` | Node | The list is the build's, the role's and the project's. All are there |
| `kill_own` by pid | Node | The process and its scope are there |
| `kill_own` by run | Node, with unit 10 | The run is there. Refused until then |
| `keep_background`, an agent's own `stop_background` | Node, once `Backgrounds` runs there | The commands are there. Refused until then |
| `deps_bump` | Node | It changes the lock file in the worktree |
| `test_db_reset` | Node, with unit 10 | The databases are those that the tests there use. Refused until then |
| `unit_git` `push` | Refused | A host has no forge login. The commits are fetched, and the workstation pushes |
| `unit_git` `sync` | Refused for now | Trunk comes from the workstation, so it is an order and a rebase: new-1 |
| `unit_git` `remove_worktree` | Instance | It owns the start's row, and removes by the host's git |
| `message`, `ask`, `agents`, `waits`, `cancel_wait`, `leases`, `cost` | Instance | The mail, the prompts, the tree and the leases are there |
| `start_delegate`, `run_delegate`, `start_main` | Instance | The tree and the seats |
| `interrupt`, `answer`, `resume`, `end`, `release`, `move`, another's `stop_background` | Instance | Claims on another agent's state |
| `merge` | Instance | The forge login |
| `hold_wait` | Instance | A main session's alone. A pid or a file there needs unit 17 |
| `look`, `transcript`, `screen` | Instance | It knows who may read whom. An agent on a host reads `no_reader` until unit 11 |
| `services`, `service_logs`, `service_wait`, `service_send`, `service_stop`, `service_restart`, `service_hand` | Instance | One table of services |
| `service_start` | Refused for now | It copies a worktree of the workstation |

The operator's tools are not offered to an agent, as today.

## While the link is down

| Call | What the agent gets |
|---|---|
| A tool on the node | Its answer. The link is not used |
| `agents`, `look`, `transcript`, `screen`, `waits`, `leases`, `cost`, `services`, `service_logs` | Refused, `link_down`, with since when: "This host has no link to caf since `<time>`. Nothing was read. Ask again later." Nothing is stored |
| A tool of the moment, caf's or the app's | Refused, `link_down`, as above. Nothing is stored |
| Any other caf tool, and each of the app's with `place: :instance` | Stored, then `later`: "This host has no link to caf since `<time>`. Your call `<id>` is stored and is made once the link is back. Its outcome comes as a message. Do not make it again." |
| A command that waits | It waits on, up to its own bound |
| A call that can't be stored | Refused, with the store's reason. Nothing crosses |

caf can't see whether an app's tool only reads, so it is stored as an act is.

`run_delegate` is stored too. Its time begins when the instance makes the call.

## The small command

`caf-call <tool> <json>` is a script that the node writes, as `caf-run` is. It posts to the node's listener with
the agent's own token, from a file. The call's id is the command's own, made at its start.

When its connection breaks, it asks again under that id and joins the call. So it waits over a restart of the
node, of the instance and of the link, and the call is made once. The answer stays in the node's row, so no
message follows. Past its `--timeout` it prints the id and exits with `unknown`. `--id` takes the call up
again.

## A call of the moment

The link can be down for hours. A stored `interrupt` would then hit a turn that it was not meant for. So each of
caf's tools is one of two: it may come late, or it is of the moment.

A claim does not help. Each act claims the state that it finds as it acts, not the one that its caller saw.

| Tool | | Why |
|---|---|---|
| `message`, `ask` | Late | Their text is what the agent has to say, whenever it is read |
| `start_delegate`, `run_delegate`, `start_main` | Late | A start is wanted until it is made. The time of `run_delegate` begins then |
| `cancel_wait`, `withdraw` | Late | Each names its own wait or question by an id that is never used again. A late one finds that or nothing |
| `interrupt` | Moment | It names an agent only, and hits whatever turn runs |
| `answer` | Moment | It names the request, so a late one can't answer another. But an allow given hours ago would still let the call run |
| `stop_background` | Moment | It names the task, so it can't end another. But the agent may have come to need it |
| `resume` | Moment | It names an agent only, which may have been stopped again on purpose |
| `end`, `release`, `unit_git remove_worktree` | Moment | They name an agent only. Its name may have been started again, and its new work would be ended or removed |
| `move` | Moment | The room of an account is what it was then |
| `merge` | Moment | It names the pull request and no commit, so it would merge what was pushed since |
| `hold_wait` | Moment | It holds the wait of the turn that asks. That turn is over |
| `service_stop`, `service_restart`, `service_send`, `service_hand` | Moment | They name a service by a name that another may have by then. What is sent goes to whatever its terminal shows |
| `service_wait` | Moment | It waits for a line from now on |

An app's tool says `moment: true` beside `place:` (8a). Without it a call may come late.

**What happens to one of the moment:**

- While the link is known to be down it is refused `link_down`, and not stored: "This host has no link to caf since
  `<time>`. Nothing was done, and nothing will be. Look at how things are before you ask again."
- At the instance it is refused `{:too_old, ms}` when it is older than 60 s. That is read as the fact is
  applied, and again just before the act.

**Its age compares no two clocks.** `node_facts` has the time that a fact was stored at. The node reads each row
as it sends it, and adds `age`: its own clock now, less that time. A row that is sent again after a cut gets a
new age. The instance adds the time since it received the row, by its own clock, also over a restart. A clock
that was set back gives a negative age, on either side, and then the call is too old.

The time on the wire is not counted. A line is given up with its connection, at most about 24 s after the last word. So a
call can act at 84 s at the latest, not at 60 s.

## A call about the caller's branch

A tool that lands or proves reads the caller's branch here. The agent's newest commits are on its host.

**What is there already does not serve.** The `head` fact comes after a run, once no process of it is left. A
call to land comes in the middle of one. `Moves.look/2` begins a pass, and a pass fetches only after a turn, an
end or a person's word.

So the call names the commit itself:

1. An app's tool says `commit: true` (8a). caf can't see which tools need it, and a fetch before each call would cost a
   connection to the host each time.
2. The node reads what the agent's branch is at when the call comes, and puts the commit into the fact.
3. The instance stores the call `owed` and asks for a fetch: `asked` of the seat's row says so, as for a
   person's word, and `Moves.look/2` begins the pass.
4. The call acts once that commit is here: it is what was fetched, or what was fetched contains it. An agent that was
   told "later" may have committed more meanwhile. The tool gets the call's commit as the argument `caller_commit`,
   so it acts on that one and not on what the branch is at a moment later.
5. When 60 s pass without it, the call is refused `{:commit_not_here, commit, why}`. Nothing acted.
   `why` is what holds the fetch up. When the branch was rewritten and no longer has the commit, it is `{:rewritten, now}`.

This differs from the proposal to refuse at once and let the agent repeat. The call is stored and has not acted, so
it can wait here at no risk. An agent that is told to repeat would ask again until the fetch is done. Each
such call is a turn of the model.

On the workstation the same tool gets `caller_commit` too, read from the caller's worktree. So an app writes one way.

**`merge` needs another rule.** It names a pull request, whose head is at the forge, and its caller may be an agent of
this machine. The older head is then the one that was pushed. Before it merges, caf looks whether the
pull request's branch is that of a start on a host. If that start's newest commit is another one, it refuses
`{:not_pushed, commit}`. That belongs to 8g.

## A rule that reads the instance

Unit 5 denies a call for which `reads_instance/2` is true, "until unit 8". A stored call does not fit it. A hook
holds a call for 10 s and a rule has 5 s, and a word that comes later is of no use.

It needs a read: a question on the open connection, stored on neither side. It has an answer within the rule's 5 s,
or none. No answer is a deny, as `closed: true` has it. The link has no such frame today: it carries rows only.
Unit 11 needs the same read for transcripts and screens. So I propose it as a part of its own, 8f, which unit 11 then
uses. Until 8f such a call stays denied. It is not modeled yet.

With the link up, the read-only tools of the table above go as stored calls. They could use 8f's read later.

## The units

| | What | Lines | Needs |
|---|---|---|---|
| 8a | `place:` and `moment:` taken and checked. Built | 120 | Nothing |
| 8b | Built. The instance: `host_calls`, the fact, the call under an id, the order `answer`, the message, the refusal of a tool with no place. The node's side is played by the test | 450 | 8a |
| 8b2 | The age on the link's rows, `moment`, `after`, and `commit: true` with its fetch. Built | 300 | 8b |
| 8c | The node's calls: their rows, `later`, the answer to the connection, a restart. Built | 730 | 8b, 8b2 |
| 8c2 | The node's listener, a token at each start, tools with `place: :node`, the refusals and their texts. Built | 580 | 8c |
| 8d | `caf-call` | 250 | 8c2 |
| 8e | `place:` is required | 60 | 8a in use at the app |
| 8g | Git for an agent on a host: `sync` (new-1), the push of fetched commits from here, and `merge`'s refusal `{:not_pushed, commit}` | – | 8d |
| 8f | A read over the link, and `reads_instance/2` asks with it. Its model first | 350 | Nothing of 8a to 8e |

The lines are guesses. The instance comes before the node: a fact of a kind it does not know would leave its link
stuck. Unit 5's new-5 says the same of `allow_unknown`, which nothing on the instance applies yet.
In 8b, `Sessions.Node` leaves an order `answer` to its owner, so it never waits in the agent's line.

**What the others need from it:**

- *7f*, a start with a host: 8c2, for the token and the MCP file at the launch. 8b needs from 7f the row that
  says whose child the agent is and of which project, since `Grants` decides by it. 8b takes it as a function.
- *Unit 9*, permission requests: from 8b, the order beside the agent's line. Its own rules are
  `HostPrompt.tla`'s. It can start once 8b stands.
- *Unit 10*, heavy runs: from 8d, a call that a command makes under its own id and joins again. The wrapper
  asks for its lease so. It can start once 8c2 stands, with 8d beside it.

## The model

`Link.tla` has a call too: the fact, the order, the bound, the older fence. There the instance acts in the step
that applies the fact. So it can't say what a restart of the instance does in the middle of the act, or what
happens to an answer for a call that is over. `Later.tla` has the act and its message, on one machine.
`HostCall.tla` is what lies between. It uses both and changes neither.

Checked with one worker, all 18 as they should be:

| Configuration | States | Distinct | Depth |
|---|---|---|---|
| `HostCall_Plain` | 14,922 | 4,829 | 18 |
| `HostCall_Early` | 17,682 | 5,417 | 17 |
| `HostCall_Command` | 47,019 | 12,516 | 21 |
| `HostCall_Moment`, of the moment and about a commit | 49,650 | 14,217 | 20 |
| `HostCall_Late`, early and about a commit | 22,256 | 6,833 | 18 |

Each took 1 to 3 s. Each has two restarts on either side, a lost store, a person's pass and a give-up.

| Break | What fails |
|---|---|
| `ActsAgain`, `AskIsNew`, `IdPerStore` | `OnceActed` |
| `StaleActs` | `NoStaleAct` |
| `LateActs` (the age is read as the fact is applied, and not again before the act), `OldHead` | `NoLateAct` |
| `LaterFirst` | `LaterIsStored` |
| `NoKey` | `OneMessage` |
| `EarlyMailed` | `OutcomeMailed` |
| `CutIsSilent`, `StaysOpen`, `RefusedDropped`, `UnknownDropped` | `AllHeard` |

Two rules came from writing it:

- The early answer of a tool that answers at once must not go into the mail when it comes too late. It would take the
  outcome's key, and the outcome would be dropped.
- A node whose store was lost must keep no row for an answer it does not know. A command would wait on that row
  for ever.

The look at the fence and the call log's row are one step in the model. They are two files in the code, so a
give-up can fall between them. That call counts as begun before the give-up.

## Findings

### new-1. `unit_git sync` on a host needs trunk to be sent first

The instance pushes trunk to a host. An agent there can't fetch it from the forge. A `sync` is then two steps on two
sides: trunk goes to the host, and the node rebases. I built nothing. Until 8g the tool is refused by name.

### new-2. An app that goes back to an older build may leave a link stuck

A node may hold a fact `call` when the instance goes back to a build from before 8b. That build refuses the kind, and
the link is stuck until a person passes over it. It is so for each new kind of fact. The design could say that no
build before the newest kind of fact in use may be gone back to.
