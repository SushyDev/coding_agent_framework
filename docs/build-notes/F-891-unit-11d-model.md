# F-891 unit 11d, the model: an interrupt of an agent on another host

An interrupt is a line that names no turn. On this host the caller looks at the turn and writes the line at once. On
another host the order takes time, and the turn may end meanwhile. So the order names the turn, and the node looks.
This unit is the model and the design's text. The node's half and the instance's half with the tool are units of their
own.

## What was built

- **`model/tla/HostInterrupt.tla`**, with 3 configurations that hold, 14 breaks, and one that shows the gap that stays.
  `slow/HostInterrupt_AgainLarge` is run by hand.
- **The design's text**, behind the `now` order on a node.

## What it rests on

What Claude Code does with an interrupt was recorded first, on 2.1.354 and 2.1.322, against the scripted API. That
recording does not land. The rules rest on these facts:

- Every interrupt is answered with `success`, also when no turn runs. Lines are taken in order. A message behind an
  interrupt had its whole turn.
- The results of seven runs, by what the log has with each:

| The turn's command | user line `[Request interrupted by user]` | `terminal_reason` | results |
|---|---|---|---|
| canceled | yes, or with ` for tool use` behind it | `aborted_streaming`, `aborted_tools` or `stop_hook_prevented` | 213 |
| canceled | no | none (a typed `/compact`) | 3 |
| completed | no | `completed` or `stop_hook_prevented` | 576 |
| none, a turn of its own | yes | `aborted_streaming` or `stop_hook_prevented` | 17 |
| none, a turn of its own | no | `completed` | 32 |

- Of the 384 answers, 240 came with a turn open whose `init` was in the log. None of the other 144 had the user line
  before the next result. The three typed `/compact` are among those: their `init` and their replay came after the
  answer. So the look refuses one, since its message still waits, and the user line alone tells for every other turn.
- An interrupt ended the background subagent of an earlier turn, also when no turn ran. `task_notification` says
  `stopped`, before the answer. No turn began in the 15 s after it. A background command lived on, and its end began a
  turn.

## What was measured

`bin/check-model HostInterrupt`: 18 of 18 configurations as intended.

| Holds | distinct states | time with 4 workers |
|---|---|---|
| `Turns` | 192,827 | 10 s at a load of 31 |
| `Again` | 154,378 | 10 s at a load of 47 |
| `Lost` | 530,380 | 29 s at a load of 44 |
| `slow/HostInterrupt_AgainLarge` | 1,751,587 | 391 s at a load of 77 |

The slow one ran as `Again`, before it was moved. No run was on a quiet host. Each break fails, in at most 1 s:

| Break | fails |
|---|---|
| `NoLook`, `OldLook`, `LateLine` | `LooksFirst` |
| `NoName` | `InItsConnection` |
| `NoCommands`, `NoWaiting` | `OnlyTheGap` |
| `SecondLine` | `OneLine` |
| `AnswerIsDone`, `ReasonAlone`, `NoSettle`, `HitRefused`, `SubsRefused` | `WordIsTrue` |
| `AnyNote` | `NamesAreTrue` |
| `KeepsClaim` | `ClaimIsFreed` |
| `NoGap` | `NoGap`: it shows the gap |

## What it ran into

- **The first check was red twice.** After an `unknown`, a second order's word was `turn`, though the first line had
  stopped the turn. The word is true of the turn, so the rule and the invariant say that now. And no invariant caught
  `OldLook`: `LooksFirst` was added.
- **A refusal was told though a subagent had ended.** The first version left subagents out. The word `subagents`, the
  names, and the breaks `SubsRefused` and `AnyNote` came with them.
- **The code could write a line late.** The first version said `unknown` after a restart of the node. But `Stream` claims
  a marked line again after a failure or a restart, and another turn may run by then. So such a line is taken back now,
  or found written, and a restart leaves no `unknown`. The breaks are `LateLine` and `NoSettle`.
- **The command's state is not needed.** The first version told a stopped turn by it. The user line alone tells, so the
  break `LineAlone` is gone.

Not run: the four gates, since no code changed.

## Findings

### new-1. After an interrupt that only ended subagents, a node waits for a turn that does not come

What happened: this is read from the code, not from a run. A `task_notification` while no turn runs makes the fold
`waking`, since the end of a command begins a turn. The end of a stopped subagent began none in the recording.

Why: the fold does not look at the notification's `status`.

What I did: nothing. `Stream`'s `wake:` (30 s) ends the wait at its own read, which saves the row and cues the node.
A message that waits goes in then. `Fold.unwake/3` also closes each chain that has nothing open.

What the design should change: nothing now. A `stopped` status could end the wait at once, if 30 s prove too long.
