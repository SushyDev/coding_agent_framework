# F-891 unit 9a: an agent on another host asks a person here

The instance's half of `HostPrompt.tla`. The node's half is 9b, so no node tells such a request yet: the tests play
the node.

## What was built

- **`Prompts.Hosts`**, the table `host_prompts` in the instance's store. The link's transaction alone writes it.
- **Three facts.** `asked` opens a request. `over` closes one that ended there with no answer from here.
  `allow_unknown` says that nobody knows whether a call ran that a person allowed once (unit 5's new-5).
- **One order**, `decide`: the request, who answered, and `allow: true` or `deny:` with the text for the agent. It
  is stored whether the host is heard or not. It never has the input: the node answers with the one it holds.
- **The inbox lists the rows**, as `permission:host:<row>` and `denied:host:<row>`, with the field `host`.
  `CodingAgentFramework.prompts/2` adds `unheard`: nil, or since when the host is not heard. So a person does not
  take a silent host for a fault of their answer.
- **What became of the answer.** The order's outcome `done` makes the row `answered`, `refused` makes it `stale`, and
  `unknown` makes it `unknown`. A person is told of the last two until they hide them.
- **Only a person allows on another host.** An agent's `answer` with an allow is refused `operator_only`, before
  anything is stored. An agent may deny the request of an agent that it may fix.
- **A given-up agent's request** is not shown, and takes no answer.

## What was chosen

- **A row is kept for 30 days after it is over.** It goes when another row of its host is written. A fact that is told
  again within that time opens nothing.
- **A stuck `asked` that a person passes over keeps its row**, with what can be read of it. With an unreadable input it
  can only be denied. With no request id nobody can answer it, and the row is `unknown`.
- **An `over` that a person passes over changes nothing.** Its request is not known, so the row stays open. An answer to it
  is refused by the node, and reads `stale`.
- **The cut input is for the eye.** The prompt says that it is cut. A refused fact is named by its kind alone, since an
  input may hold a secret.
- **The home move** leaves `host_prompts` as it is. Its host is the other one's name, and it has no column with a
  stored term.

## Which release runs where first

1. The instance, with this unit. It must know `asked`, `over` and `allow_unknown` before a node tells one. An older
   instance refuses the fact, and that host's link is stuck.
2. The node, with 9b. Until then nothing on a node tells `asked`, so there is nothing to answer.

A node from before 9b refuses `decide` as an unknown kind. The row then reads `stale`. No such node tells `asked`, so
that is seen only in a test, or if a host's node goes back to a build from before 9b while a request is open.

## What was run

- **Before the rebase onto main:** all tests of `caf_prompts` and `caf_host_seats`, with `node_test`, `surface_test` and
  `mcp_test`: 399 tests, one failed. The test expected one byte too few of a cut text. With that mended,
  `prompts_test` passed, 45 tests.
- **After it:** format, both compiles from scratch and `caf.deps` pass.
- **Breaks.** Each of these was made in the code, and its test was seen to fail:
  1. a fact told again opens its row again;
  2. an `over` closes a request whose answer is on its way;
  3. a given-up agent's request is shown;
  4. an agent may allow;
  5. an agent denies a request that is not the named agent's;
  6. a request takes a second answer;
  7. a request with an unreadable input is allowed;
  8. a lost store leaves the requests as they are;
  9. a lost store makes an open request `unknown`;
  10. a request that was over there reads as "its agent ended";
  11. a silent host is not named on the prompt.

Not run: `mix test.real`, and `bin/check-model HostPrompt`. Only the header's text changed in the model.

## Findings

### new-1. A parent may allow its delegate's request here, and not on another host

What happened: today's `answer` lets a parent allow a headless delegate's request on this host. On another host only a
person may. Why: main decided it so for the hosts, and the tool of today is older. What I did: the two differ, and the
tool's text says so. What the design should change: decide whether a parent's allow stays right here.

### new-2. A hook's allow is measured for `Write` alone, and with no real classifier

What happened: 9c wants to send a person's allow of a refused call to a node, as a `PreToolUse` hook's `allow`. Whether
the classifier still refuses such a call is known in part. F-588 (new-1, new-2) ran `claude -p` in auto mode with such a
hook: a `Write` ran with no check. The model was scripted, so no classifier gave a verdict. `Bash` was not measured.

What I did: nothing sends that allow, and a `denied:host:` prompt takes no answer.

What the design should change: measure it before 9c, with one logged-in headless session, in a folder of its own:

1. Start `claude -p` in mode `auto`, with the pinned Claude Code and the real model.
2. Have it make a harmless `Bash` call that the classifier refuses. The line of its result must have `toolDenialKind`
   `automode-blocked`. With `automode-unavailable` the run shows nothing.
3. Do the same again, with a `PreToolUse` hook that answers `allow` for exactly that call.
4. Read whether the command ran, and the `toolDenialKind` of its line. None, and it ran: the allow works. A kind of
   the classifier's: the allow has no effect, and `Refusals.OnceEnds` gives the grant back each time.
5. Repeat steps 2 to 4 for `Write`, and for one MCP tool.

`cli_classifier_allow_test.exs` in `caf_real` has the hook and the reading, for `Write` and the scripted model.

### new-3. Nothing removes a host in the running tree yet

What happened: `HostSeats.Removals.remove/3` takes one function, `calls:`, for what else a removal closes. The calls
have `MCP.HostCalls.removed/2`, and the requests now have `Prompts.Hosts.gone/2`. Why: no function of the surface
calls `remove/3` yet. What I did: its doc names both. What the design should change: the unit that wires it
must run both in that commit. Without the second, a removed host's requests wait for ever.

### new-4. A request on a host has no parent and no project

What happened: the prompt has nil for `parent` and `project`, and the parent gets no notice of it. A filter by `subtree`
does not find it. Why: an agent on another host is not in the tree before 7f. What I did: nothing. What the
design should change: 7f gives the prompt both from the agent's row.

### new-5. A node must tell `over` at the end of a run

What happened: a row closes by an `over`, an answer, a give-up or a lost store. A process that dies there is none of
these. Why: the instance does not read a request's end from the end of a run. What I did: nothing. What the design
should change: 9b tells `over` for each request that was open when the process ended, as the model does.
