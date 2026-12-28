# F-891 unit 11a: an agent's conversation and files on a host

A person at the panel wants to read an agent that runs on another host, mostly after it ended. The instance now asks
that host's node over the link (unit 8f), and the node reads and answers. Neither side stores what was read.

## What was built

- **`HostReads`**, functions for both sides: what the instance may ask, what a node answers, and each reason why there is
  no answer. Its `text/2` has the words of each reason for a person. An app can write its own from the reason.
- **`conversation/3`** of an agent on a host asks for a page. The instance adds the messages that wait and the widgets that
  the app posted (`Transcripts.with_widgets/2`). It never asks for the transcript's raw bytes.
- **`read_file/4`** is new: a part of a file in an agent's worktree, for an agent here and for one on a host.
- **`WorktreeFile`** has the rules of a path.

Where an agent is comes from its seat (`HostSeats.home/2`), as for its mail. No start through the instance makes a seat
before 7f-7, so nothing changes on a running instance until then. The tests write the seat themselves.

| Kind | It asks for | Bounds |
|---|---|---|
| `transcript` | An agent, its fence, a cursor, `limit`, `max_bytes` | 4 at a time per host, 100 entries, 128 KiB of each file |
| `file` | An agent, its fence, a path, `offset`, `limit` | 2 at a time per host, 128 KiB |

A question waits at most 5 s, and an answer has at most 256 KiB. A larger one is refused, and never cut. The places and
the 5 s are not measured.

## How large a page is

A page crosses as base64. A test that is not kept made transcripts, and read them as a node does:

| Page | 128 KiB of each file | 64 KiB of each file |
|---|---|---|
| 100 calls with results of 1 KB | 157 KiB | 84 KiB |
| Results of 19 KB | 151 KiB | 76 KiB |
| One prompt that fills the read | **339 KiB** | 169 KiB |
| 3 subagents, results of 19 KB, `limit:` 100 | **452 KiB** | 227 KiB |
| 10 subagents, the same, `limit:` 100 | **1,506 KiB** | **756 KiB** |
| 10 subagents, the same, `limit:` 25 | **529 KiB** | **455 KiB** |
| 10 subagents, the same, `limit:` 12 | 253 KiB | 229 KiB |
| 10 subagents, the same, but each entry has its result, `limit:` 12 | not run | **277 KiB** |
| 10 subagents, results of 20,000 characters, `limit:` 8 | not run | 187 KiB |

The bold ones are over 256 KiB, so they are refused. A prompt counts twice, since its entry has `text` and `typed`.
So a page asks for 64 KiB of each file by default, and for 8 entries with `subagents: true`. The page of 8 had 7 results.
With 8 it comes to about 213 KiB by calculation. An app can ask for up to 100 entries and 128 KiB.

No default fits every page: a result may have 20,000 characters of up to 4 bytes. After `:too_large` an app asks again
with the same cursor and half the `limit:`. `HostReads`' doc says so.

## The rules

- **The row and the fence come first.** The node answers from its own row of the run that the instance names. It looks at
  the path only after that.
- **An ended agent is read as before**, as long as the node has its row and its files. Its transcript lies with the account,
  so it is there without the worktree. A file is then refused with `:no_worktree`.
- **A path** counts from the worktree, and every link is followed. One that leads outside is refused, and the refusal says
  only that. A worktree's `.git` can be read, and the folder that it names can't.
- **It is no wall against the agent**, which runs as the same user. It guards against a wrong path.
- **A host that is off costs no wait.** The refusal has the time since when. It comes from what the instance counts itself.

## Limits

- A line of the transcript over 64 KiB is an entry with no text (`unread_line`), unless the app asks with a larger
  `max_bytes:`. For an agent here that begins at 1 MB.
- A page from a host has no `show.*` widgets of the app's `widget_rules`: they need each call's whole input.
- A page crosses in Erlang's own form. When the node's release has a word that the instance's does not, the page is refused
  with `:other_release`.
- A proof's run log on a host can't be read: it lies outside the worktree. A later kind will name a run for it.
- The tools `look` and `transcript` come with 11b, and with it the node's raw bytes and events. `screen` comes with unit 12.

## What was run

- **Tests**: all of `caf_shell`, `app_pages_test`, `host_reads_test` and `node_test`, 102 tests, 0 failures. That was before the
  rebase onto main. After it, and with the sizes and texts changed: `host_reads_test` and `node_test`, 66 tests, 0 failures.
- **Model**: `bin/check-model LinkRead`, 13 of 13 configurations as expected. Only the header of the spec changed.

Each guard was taken out, and its test failed:

| Guard | What failed without it |
|---|---|
| The path must lie below the worktree, by its whole name | "a path that leads outside is refused, …": `../tree-2/a.txt` was read |
| A `..` is taken out after the link in front of it | The same test: `up/../tree/lib/a.txt` read as `:no_file` |
| A worktree that is gone has its own word | "only a regular file is opened, …" and a doctest: `:no_file` |
| Only the run with the asked fence is answered | "the conversation and the files of an agent on a node …": the older run's page came |
| No question waits for the link | "a host that is off is refused at once, …": 15 s in place of none |
| The time since when is in the refusal | The same test: `:host_cut` |
| A page has at most 100 entries and 128 KiB of a file | "a node's refusals come back …": 500 entries were asked for |
| A page asks for 64 KiB of a file by default | "… with one long prompt": 336 KiB |
| With subagents, a page asks for 8 entries by default | "… with the long results of ten subagents": 1,318 KiB |
| A late answer names its host | "a host that does not answer in time is named": `{:timeout, 5000}` |
| Each reason of the table has its text | "each reason in the module's table …": none for `:too_large` |
| No new word is taken from a node | "a page of another release is refused, …": the page was taken |
| The cursor goes on in the app's widgets | "posts added to a page after its read …": a widget came twice |

**Not tested**: a file that is exchanged between the open and the second look (`:changed`), a compaction that runs on a node, a
page with `subagents: true` over a real link, and a read that takes 5 s (a stand-in for the link says so). **Not run**: a real session, and two real hosts. The ssh
between the two homes is a stand-in.

## Findings

### new-1. A host with another protocol version reads as cut

- **What happens:** read in the code, not run. Two sides with different versions of the link's protocol exchange only their
  hellos. `Link.Reads` then takes the link as down, and `Link.Heard` counts the host as heard. So a read is refused with
  `:host_cut`, whose text says that a new connection is being made. That is not so.
- **Why:** `Link.Reads` is told only that the link carries lines or does not.
- **What I did:** nothing. The version has not changed yet, so it cannot happen between today's releases.
- **What the design should change:** the link tells `Link.Reads` why it carries nothing. A read is then refused with
  `:other_release`. It is due with the first change of `Link.Wire.version/0`.
