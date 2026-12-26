# F-891 unit 4f5: an instance runs its links

The last part of unit 4f. An instance whose config names a node on a host dials that host, takes its facts, and
shows how the link stands. No order goes out yet: nothing in the instance starts an agent on another host.

## What was built

- **`Link.Hosts` is the last part of the instance's tree**, after `reconnects`, and only there when a host has a
  node. The tree is `rest_for_one`, so its own end restarts no other part. When an earlier part ends, the links
  start again and go on from the store.
- **`HostLinks`**, a pure module, has what the tree hands to it:
  - `options/3`: each host's ssh, netcat, socket and store, from the config.
  - `apply_fact/4`: `login` and `accounts` facts go to `Logins.Hosts`, every other to `Sessions.Hosts`, which
    refuses a kind that it does not know.
  - `lost/3`: a node's new store, for the logins and for the agents.
  - `cue/1`: what a person reads changed.
- **`host_links/1`** reads each host: its processes, whether the host is heard, the link's state, and why the last
  dial ended. **`start_host_link/3`** starts an ended host again, for a person, as an act in `Acts`.
- **The cue `links`** has the hosts' names as `ids`. `host_agents:<host>` is declared too.
- **A config with a node on a host needs a `commit`**, as a node does: the hello must have one, and the node lets a
  connection go whose hello has none. Without it the start is refused, `{:bad, :commit}`.

The two callbacks run in the process of that host's `Link`. They write to the store and call no other process. The
parts that act on a change hear of it by the cue, after the commit.

## Which events there are, and who hears them

`HostLinks.cue/1` makes a cue of an event, and `Cues` hands it to every app that subscribed to its topic.

| Event | Says | Who hears it |
|---|---|---|
| `:running`, `:ended`, of `Link.Hosts` | A host's processes started, or ended for good | `links` |
| `:state`, of `Link` | A hello came and what it led to, or a fact was refused | `links`, and `Link.Heard` |
| `:cut`, of `Link.Carrier` | A dial or a connection ended, and why | `links` |
| `:heard`, `:unheard` and `:notice`, of `Link.Heard` | The host is heard, or not for so long | `links` |
| `:cue`, of `Link` | A fact, or a lost store, changed a table | That cue's own topic: `logins:<host>`, which `Prompts` takes, or `host_agents:<host>` |
| `:cut`, of `Link` | The link let its carrier go | `Link.Heard`. An app hears the carrier's own `:cut` |
| `:took` and `:said`, of `Link` | A row was taken, or the node has ours | Nobody: no row that a person reads changed |
| `:hello`, of `Link.Carrier` | The link answered the node's hello | Nobody: the link's `:state` says it |

The tests, all in `node_test.exs`:

| What is cued | Test |
|---|---|
| A connection that ends, a dial to a node that is stopped, and the next hello, over the stand-in ssh | `the end of a connection is cued, and so are a dial that fails and the next hello` |
| A host that ended for good, and its start | `a host whose link ends for good leaves every other process, until a person starts it` |
| A fact that changed a table, and one that was refused | `a node's facts reach the instance's tables over its ssh, and one it refuses is in sight` |
| Each event of the table above, `:notice` aside, given to `cue/1` by hand | `what a person reads of a link is cued, and a row on its way is not` |

No test here waits until a host is unheard. That `Link.Heard` sends its events is tested in `caf_link`.

The first build of this unit told only `:running` and `:ended`. The options of each host had no `notify:`, so the events
of its three processes reached no app. Two tests waited for a cue that never came, and so found it.

## What a person sees

| Case | `state` | `heard` | Beside it |
|---|---|---|---|
| All is well | `:running` | `:heard` | `link` is `:up` |
| The host is away | `:running` | `:unheard`, since | `dial` says why the last ssh ended |
| The first 15 s after a start, with the host away | `:running` | `:heard` | `dial` says why already |
| The store is busy, so the `Link` is closed | `:running` | `:unheard`, since | `link` is `{:refused, {:sqlite, :busy}}`, and `dial` says `:store_busy` |
| A fact was refused | `:running` | `:heard` | `link` is `{:stuck, n, reason}` |
| The processes ended too often | `{:ended, last, at}` | Nothing | Up again by `start_host_link/3` alone |

So a page must show `state` and `heard` side by side. `{:ok, :running}` from `start_host_link/3` says nothing of the
host. When the store is busy at that moment, the start still succeeds, the `Link` is closed, and it opens the
store at a later dial.

**A page must not call `host_links/1` in its own process.** It asks three processes for each host, one after the other,
and waits up to 5 s for each. With slow hosts the page would stand still for that long. Read it in a task, at a cue.

## A link that is stuck

A fact that is refused changes nothing and is not passed over. The node keeps it and all later ones. The
instance's orders still go out, so an end reaches the host. The agents there run on.

**A person sees** a host that is `:running` and `:heard`, with the link's state `{:stuck, n, reason}`: the fact's number,
and why it was refused. It is shown only where an app shows `host_links/1`. No prompt and no symptom comes.

**What gets it going today** is a new release that takes the fact, or work by hand in the store. Nothing else does. A
start of the instance, of the node or of the host's link only tries the same fact again.

Which facts can lead there, as I read the code:

| Fact | How it comes to that | What gets it going |
|---|---|---|
| A kind, or a login's state, that the instance does not know | The node has a newer build than the instance, and the link's version is the same | The instance's newer build. The next connection tries the fact again |
| A fact of an agent or a fence that no order was written for | The agent's row was removed too early, or an order went past `Sessions.Hosts.orders/3` | Nothing: see new-1 |
| An outcome with no order | The row in `link_orders` was removed | Nothing: see new-1 |
| A body out of shape | A fault in the node's code | A node with the fault corrected still has the old fact in its store. See new-1 |

An instance that was put back from an older copy reads `:ahead` first, since the node holds more than the copy can
explain. Then nothing goes either way. That is planned as unit 16 (`LinkRestore.tla`). It can lead to a stuck link
once the two number on: the copy has no row of an agent that was started after it.

## What was run

`bin/run --heavy -- mix test --warnings-as-errors` with `node_test.exs`, `config_test.exs`, `surface_test.exs` and
`watch_pane_test.exs` of `caf_surface`, `hosts_test.exs` of `caf_hosts`, and `link_listener_test.exs` and
`link_hosts_test.exs` of `caf_link`: 207 of 208 passed. The one failure was in the test of the cues, which gave
`unsubscribe` a wrong argument. With that corrected, `node_test.exs` ran again: 33 passed, 0 failed.

**Each rule taken out of the code.** `node_test.exs` ran with several rules out at once. For each rule, a test that failed
without it and passes with it:

| Taken out | Failed |
|---|---|
| The links come last, after `reconnects` | `an instance that lends a login has two parts more` |
| No part when no host has a node | `an instance's parts start in the order they did before the split` |
| `login` facts go to `Logins.Hosts` | `a fact goes to the tables of its kind` |
| A lost store reaches the logins | The same |
| A lost store reaches the agents | The same |
| The tables are opened before a link writes | `a node's facts reach the instance's tables over its ssh` |
| A node on a host needs a `commit` | `a host's entry names its node's home, in one form` |
| A start by a person is an act | `a host whose link ends for good leaves every other process` |
| `{:refused, :no_node}` | The same |
| A hello is cued | `a node's facts reach the instance's tables over its ssh`, `what a person reads of a link is cued` |
| The end of a dial is cued | `the end of a connection is cued, and so are a dial that fails and the next hello` |

Not run: the declared gates and the whole suite. No real host was dialed.

## What is not here yet

- The rows that `host_agents:<host>` names have no public read and no page. When one shows an end that is
  `unknown`, its text must say that the process may still run on that host.
- The page's button for `start_host_link/3`, and the `restarts` prompt.
- `Mailbox` and `Delegates` read none of this.

## Findings

### new-1. Nothing gets a stuck link going again when its fact can't be taken

What can happen: one fact is refused for good, such as one of an agent whose row is gone. The link takes no later
fact of that host. So no report, no login and no end of any agent there reaches the instance, until somebody
edits the store.
Why: the rule is that nothing is lost without a word, and it was made for a fault nobody foresaw. It has no way out.
What I did: `host_links/1` shows the state with the fact's number and the reason, and each change is cued. Nothing
opens a prompt or a symptom for it. I built nothing more.
What the design should change:

- A person passes over that one fact, by its number: `pass_fact(instance, host, n, who)`. The fact goes whole into a
  table of its own, with the reason, and the link's cursor moves past it, in one transaction. It is refused when
  the link is not stuck at `n`. It is an act in `Acts`.
- `Watch` makes a stuck link a symptom, so a person is asked and does not have to look.
- It is a step of the protocol, so it goes into `Link.tla` first. It fits into unit 16, whose `ahead` also waits
  for a person's word.
