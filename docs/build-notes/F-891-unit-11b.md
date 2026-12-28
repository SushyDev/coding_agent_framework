# F-891 unit 11b: `look` and `transcript` of an agent on a host

A main agent reads its delegates with the tools `look` and `transcript`. For one on another host both were refused
`{:on_host, host}`. Now the instance asks that host's node over the link, as `conversation/3` does since unit 11a.

## What was built

- **A new kind of question, `bytes`**: a part of an agent's transcript, or the end of its event log. The entries come
  from 11a's kind `transcript`, which did not change.
- **`HostReads.all/4`** asks several questions about one run, one after the other. `HostReads.words/2` has the words of a
  reason for the tools.
- **`MCP`** takes `host_reads:`, a function that the surface gives it. Without it both tools refuse as before. `MCP.Plug`
  takes `words:`, and puts them after the answer, on the instance and on a node.
- **`look`** of an agent on a host has `host` and `host_state` (`why`, `since` and `last`). Its `requests` are those that
  `answer` takes by their id. It has no `path`, since that would name a file on another host.
- **A test of `node_test.exs`** waits for the end of the agent's first turn before it stops the agent (finding new-4 of
  the edges, part b). It is a commit of its own.

| Kind | It asks for | Bounds |
|---|---|---|
| `bytes` | An agent, its fence, `transcript` from an offset or its last n bytes, `events` its last n bytes | 2 at a time per host, 16 KiB and one byte |
| `transcript`, for `look` | The newest 10 entries | 64 KiB of the file |
| `transcript`, for the tool | `limit`, 20 by default and at most 100 | 64 KiB of the file |

`screen` and every other tool refuse such an agent as before.

## The rules

- **One run.** All that one `look` asks has the fence that the agent's seat had when it began. When the node has another
  run at a later question, that part is `{:refused, {:old_run, host}}`.
- **5 s for the whole `look`.** Each question gets what the ones before it left. With nothing left it is not asked, and
  its part is `{:unknown, {:late, host}}`.
- **One reason of the host is enough.** After off, cut, removed, busy or late, the rest are not asked and show the same.
- **`from` is the offset that was read at.** Past the end of the file there are no bytes, and `from` stays the offset
  asked for. A read from there later gets what was written since. From inside a character, its rest comes first.
- **A host that is off costs no wait, and `look` still answers**: the state, the requests and the messages are in the
  instance's store. The entries have the reason in their place.
- **What was read is stored nowhere.** The tools' call log has the host, the state and `(not kept)`. A call that comes
  again under its id gets `{:refused, :not_kept}`, whose words say to ask again as a new call.
- **An older node** has no kind `bytes`. It is not asked, and the part is `{:refused, {:other_release, host}}`. So neither
  side has to run first.

## What was run

- **Tests** of the changed parts, `mcp_host_reads_test`, `mcp_test`, `mcp_host_calls_test`, `host_reads_test` and
  `node_test`: 165 tests, 0 failures. The run before it had 4 failures, all of them wrong tests of this unit.
- **`node_test`** has both tools over a real link between two homes, with the node's own transcript and event log.
- **Model**: `bin/check-model LinkRead`, 13 of 13 configurations as expected. Only the header of the spec changed.
- **Light gates**: the formatter, both forced compiles without a warning, and `mix caf.deps`.

Each guard was taken out, and its test failed. There were three runs, with five, six and one break. In the second run the
break of the event log's offset was hidden by another one, so it was run alone.

| Guard taken out | What failed without it |
|---|---|
| Each question gets what is left of the 5 s | "… have 5 s together, and each what is left of it" |
| After a reason of the host nothing more is asked | "… end with the first one that the host itself does not answer" |
| The node looks at the fence before it reads bytes | "… are never of two runs" |
| The node cuts the event log | "the end of an event log is cut, …": 20,000 bytes |
| No offset into the event log | The same test, alone: the bytes came |
| `from` is that of the read | "the bytes of a transcript …", three tests |
| The call log keeps nothing that was read | "the call log says that a host was read, and not what" |
| A call asked again is told that nothing is kept | "a call that is asked again by its id …" |
| An agent with no session yet is shown by its state | "an agent whose start still waits …": `no_session` |
| Without `host_reads:` both tools refuse | "every tool on an agent on another host is refused …" |
| Only these two tools get the host's words | "the words for an answer that a host did not give …" |

**Not tested**: an agent that is on this host again between the tree's read and the seat's, a resume whose row has no
session yet, and the words on a node's own endpoint. A host that is off is a stand-in in the tools' tests; over the real
link the host was cut. **Not run**: a real session, two real hosts, and, when this was written, the four gates.

## Findings

### new-1. A node's call stores what it read on a host

- **What happens:** read in the code, not run. An agent on a node calls `look` or `transcript` of an agent on a host. The
  outcome of its call goes back as an order (`HostCall.tla`), so the store of the instance and that of the node both keep
  it.
- **Why:** a call's outcome is stored until the node has it, and a read over the link is never stored. The first rule wins
  here.
- **What I did:** nothing. The instance's own call log does not have it.
- **What the design should change:** it is due before an agent on a node may read others. Then either a node's `look` is a
  question of the link, which stores nothing, or it is refused by name.

### new-2. `Stream.log/4` has no upper bound

- **What happens:** it reads the event log from the offset to its end, in one answer.
- **Why:** each caller asks for the last bytes, so its answer has been small.
- **What I did:** the node cuts the answer, and an offset into the event log is refused `{:bad, :from}`.
- **What the design should change:** nothing now. A tool that pages through an event log needs a `max:`, as
  `Transcripts.text/5` has.
