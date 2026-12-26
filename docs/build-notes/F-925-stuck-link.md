# F-925, second part: a stuck link is a symptom

A link that is stuck at a fact takes nothing more from its host, so a person must hear of it. This part shows it as
a symptom in the `Watch`. `F-925.md` has the first part, with what a person can do then.

## What was built

- **`StuckLinks`**, a detector in `caf_recoveries`, beside `HooksSilent`. It reads each host's link and records
  one symptom of the kind `stuck_link` for each fact that can't be taken.
- **The state** is `stuck_link:<host>:<node>:<n>`. Its evidence has the host, the node's id, the number and the reason.
  It does not have the fact: `refused_fact/2` answers that.
- **No remedy.** Passing over a fact loses what it said, so only a person does it.
- **It is the last part of the instance's tree**, right after `links`, and only there when a host has a node.
- It checks at its start and at each cue of `links`.

## When the symptom passes

Each new connection tries the fact again, so a stuck link reads as down, greeting and up in between. `Watch` never
opens a state again once it passed. A symptom that passed too soon would be hidden for good. So it stays through all
of these, also when the link did not answer or its processes are down.

It passes when one of these is so:

- the link took that fact, or a person passed over it;
- the node has another store, so its facts have other numbers;
- the config names no node on that host any more.

No cue says that a link took a fact. After an update of the instance, the last cue comes when the link is up, and
the fact is taken after that. So a check that leaves such a symptom comes again after five seconds.

What it compares is in the symptom's evidence, so a restart of the detector forgets nothing.

**A lost store that can't be taken** has `lost` in its state where a fact has its number. It is no fact, so
`refused_fact/2` answers `{:ok, nil}` and nobody can pass over it. Only a newer build of the instance helps there.
The sentence of the symptom names both ways out, since it is made from the target alone.

There is no model for this part. It changes nothing in the link, and it reads two values of one status.

## What was run

- `mix test --warnings-as-errors` with `stuck_links_test.exs`, the tests of `caf_watch`, `node_test.exs` and
  `surface_test.exs`: 168 passed, 0 failed.
- A run before that had 2 failures of 168. The new kind had no sentence for a target with no `host:`, and the new
  wait in `node_test.exs` never ended, since its check did not answer `{:ok, _}`.
- `mix format --check-formatted`, both forced compiles with `--warnings-as-errors`, and `mix caf.deps`: no fault.

Each rule was broken once, and a test failed:

| Broken | The test that failed |
|---|---|
| It passes while the link is down | `it stays while a new connection tries the fact again, also over a restart` |
| It stays when the node has another store | `it passes once the node has another store`, `a lost store that can't be taken is one too` |
| It stays when the host has no node any more | `it passes once the host has no node any more` |
| The fact that was taken last does not count as taken | The doctest of `over?/2` |
| A symptom that waits is not checked again | `a symptom whose link is up passes with no other cue` |
| A link that did not answer reads as one that did | `a link that did not answer leaves its symptom` |
| It does not hear `links` | `an app that wires only the parts' declarations hands each part every cue it needs` |

Not run: the declared gates and the whole suite.

## Findings

None.
