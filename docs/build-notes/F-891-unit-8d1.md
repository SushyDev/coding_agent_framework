# F-891 unit 8d1: a call that its caller takes up again

A command that waits for an answer, such as `caf-call` (unit 8d2), can lose its connection. It then asks again under
the id of its call. For that the node must take an id from the caller and keep the outcome. It did neither.

## What was built

- **The model:** rule 8 of `HostCall.tla` in full. New are the age of a kept outcome, a take-up by the id alone, a removed
  host, the invariants `ToldIsKept`, `CommandNotMailed` and `UnmadeIsTrue`, and four breaks.
- **`NodeCaller.take/5`** makes a call under the caller's id, or joins the one that has it. The outcome goes into the row
  in the commit that settles its order, and only then is it told.
- **The exception:** such a call is told to whoever asks, and to nobody else. Its fact says `kept`, and `host_calls` has a
  column for it. The instance needs that when a node loses its store: the link itself then ends the order as `unknown`,
  and any other call would get a message. A fact that a person passed over keeps the mark too.
- **The age:** the row goes 7 days after its outcome (`kept_for:`), at the node's next look at its orders. A row with no
  outcome never goes by age.

## What a caller reads

| Answer | When |
|---|---|
| `{:outcome, json}` | The call is over |
| `{:open, id, since}` | It is stored and has no outcome yet. `since` says when the link went down |
| `{:refused, {:unknown_call, id}}` | The id came alone, and this node does not have it. It does not say that nothing was done |
| `{:refused, {:other_call, id}}` | The id is another agent's, or has another tool or other arguments |
| `{:refused, {:bad_id, id}}` | It is no uuid in small letters. The instance refuses such a fact, and the link would stand still |
| `{:refused, {:link_down, since}}` | A read or a call of the moment, while the link is down |
| `{:unknown, _}` | Nobody can say whether it is stored: `:no_caller` when the node's `NodeCaller` does not run |

Once a call is stored, no answer says that nothing was made. A script that reads so would call again under a new id, and
act twice.

- **A call asked again after 7 days, with its arguments,** is told to the instance again. The instance drops no row of
  `host_calls`, so it answers the first outcome and makes no second call.
- **A removed host:** no word of the removal comes to the node. The call stays `open`, and the caller's own bound ends its
  wait. Whether it was made is unknown to it.
- **The commit is not compared.** A branch may move between two asks. The call keeps the commit of the first one.
- **A tool that answers early** still sends its outcome as a message by itself, as rule 7 says. The kept outcome is the
  early answer.

## Which build may run where

An older instance does not read `kept`. It makes the call all the same. After a lost store of the node it also sends the
outcome as a message. So neither build has to come first.

## What is not there yet

Nothing calls `take/5` yet. The listener's path and the script are unit 8d2.

## Checked

- `bin/check-model HostCall`: 26 of 26 configurations as expected, each in at most 8 s. The largest has 29,711 states.

| New break | What fails |
|---|---|
| `ToldFirst` | `ToldIsKept` |
| `OpenAged` | `AllHeard` |
| `CommandMailed` | `CommandNotMailed` |
| `OpenIsUnmade` | `UnmadeIsTrue` |

- All 218 tests of `caf_mcp` passed. The test of a call that was passed over failed on the code before its fix. The others
  were not run on older code, which has no `take/5`. The other
  apps' tests were not run.
- `mix format`, the compile in both environments and `mix caf.deps` passed.

## Findings

None.
