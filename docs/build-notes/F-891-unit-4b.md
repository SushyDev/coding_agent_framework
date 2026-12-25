# F-891 unit 4b: the end of a program with input left

`F-891.md`, new-18: a program that ended with input queued never told its exit status, so a caller that
waited for one waited for ever.

## What was built

- `Shell.ended/2` reads a message to the owner of a program that `Shell.start/4` started. It answers
  `{:exited, status}`, `{:exited, :input_left}` or `:no`.
- The doc of `Shell.start/4` names both ends, and says that a caller that writes to the program traps
  exits.
- `Link.Dial` uses it. Its reason for such an end is `{:ended, :input_left, text}`; the status was nil.

`Jobs.Forwards` starts programs too. It writes nothing to them, so it keeps its match on the status.

## Findings

None.
