# F-891 unit 12: the plan for interactive delegates on a host

**It waits.** The first agents on hosts are headless, and nobody needs an interactive one there now. The plan
is agreed. The operator is asked before unit 12 starts, once headless agents have worked on a host.

The plan comes from reading the code and the models. Nothing was run or measured for it.

## What a node has and lacks

- It has `Intake` with its listener and drain, `Registry`, `Transcripts`, `Sessions` and the holder.
- It lacks `Inlet` and the `Sampler` (`Config.node_parts/0`). Its `Sessions` gets no `inlet:`, `waiter:`, `dialog:` or
  `press:`.
- `Sessions.Node` knows a session only by its event log. Messages, turns, reports, interrupts and `gone` all come from
  `Stream`. An interactive session has no such log. So each needs its evidence from the transcript, the hooks and
  the session file. That is most of the work.
- The rules of a waiter's and a typed row are pure, but lie in `caf_mailbox`, which depends on `caf_sessions`. So the
  node can't use them there.
- A start with `interactive:` is refused by name, `:not_on_a_host`. That stays until the last slice, so each slice can
  land alone.

## The rule

The instance's half stays as it is. `Mailbox` stays the only writer of `messages`. It marks a row, hands it on and
follows the word (`HostMail.tla`). The node picks the waiter, typed text or a tool call, and answers with the words it has
today: done, refused or unknown. Nothing is typed over the link.

## The model

A new spec, `HostTyped.tla`, and no node in `Delivery.tla`. That one has one actor, which holds the row and sees the
evidence. On a host those are two, with a link between them.

`HostTyped.tla` has one node, one interactive session and the orders of messages. It has the claim before the hand-on, the
waiter, typed text, the wake line, a restart of the node, and a person who types in between. The instance's side is
`HostMail.tla`'s, and the link is `Link.tla`'s. Its rules:

- A text goes in at most once.
- `refused` means that it surely did not go in.
- Nothing is typed into a running turn.
- Every order gets a word.

The header of `Delivery.tla` then points to it.

## The slices, in order

| | What | Model |
|---|---|---|
| 12-1 | The pure rules of `Mailbox.Transport` (waiter, typed, launch) move to an app below `caf_sessions`. No behavior changes | none |
| 12-2 | `HostTyped.tla` with its breaks, and the design's text | new |
| 12-3 | A node starts and ends an interactive session: `Inlet` and `Sampler` on the node, the waiter hook, the brief as the launch prompt. A startup dialog that the config does not answer is a fact, and the parent hears of it | `Dialog.tla`, changed only if the fact needs it |
| 12-4 | Messages to it: the waiter, typed text, the wake line, the wait bound. `now` goes by the tool call's hook, as today | `HostTyped.tla` |
| 12-5 | What it tells: turns and the report from the transcript, idle, `gone`, a usage limit and a lost login. Then the interrupt, by `Inlet.interrupt/3` | `HostChain.tla` and `HostInterrupt.tla`: the evidence changes |
| 12-6 | Its permission requests: the held `PermissionRequest` hook as a request at the instance. It shows "sent", "stale" only when the call's own line contradicts, and "answer it on the agent's screen" after a restart of the node | `HostPrompt.tla` |
| 12-7 | The tool `screen` as a read kind of its own, `{:refused, :no_pane}` for a headless agent | `LinkRead.tla` as it is |
| 12-8 | A person's viewer. Then `interactive:` is allowed | none |

Units 12-4 and 12-5 are the largest, and may split. All of it is several times the 350 lines that the first plan had.

## What is decided

- **An older node** must refuse such a start, so `interactive` is a word of its hello, as `interrupt` is.
- **The viewer** goes over the person's own ssh to the host. The framework gives the command and opens no window.
- **macOS** stays out until the question of its Keychain is settled. The tests use stand-ins.
