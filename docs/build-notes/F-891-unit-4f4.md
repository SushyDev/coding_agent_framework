# F-891 unit 4f4: the node's home, and where it listens

The fourth part of unit 4f. A host's entry in the instance's config names the home of the node there. The
node opens its socket in that home, and the instance knows the socket's path from the same name. Nothing dials
yet: the wiring is the next part.

## What was built

- **`node: %{home: "/…"}`** is the one form of the entry. The old form, `node: true`, is refused as `{:bad, :hosts,
  {name, :node}}`, and so is any other. No config used it.
- **`lend: ["work"]`** is the list of accounts. A copy of a login goes to the node's home, so `lend:` has no home
  of its own any more. The old form is refused as `{:bad, :hosts, {name, :lend}}`.
- **The home is absolute, and not longer than a node itself takes**: 69 bytes, since the sockets of its agents
  are under it too. A longer one is `{:bad, :hosts, {name, {:node, {:longer_than, 69}}}}` at the config. With such
  a home the link's socket has at most 84 bytes. macOS takes 103.
- **A build of the node goes to that home too.** `build_node/3` read the host's `dir` before.
- **`Link.Listener.path/1`** answers `<home>/link/node.sock`. The node and the instance both ask it.
- **`Link.Listener` is the node's last part.** The instance is let in once every other part has started.

These were there already, from unit 2, and the node now has them by starting the listener:

| Case | Answer |
|---|---|
| The folder `link` is not there | It is made with mode 0700, and the socket gets 0600 |
| Others may enter the folder | The node does not start: `{:folder_open, dir, mode}`. The mode is not changed |
| A dead node left its socket | It is replaced |
| A live node holds the socket | The node does not start: `{:in_use, path}` |

## The netcat

The instance's ssh runs this on the host, with the full path:

    /etc/profiles/per-user/caf/bin/nc -N -U <home>/link/node.sock

| | Linux | macOS |
|---|---|---|
| Program | LibreSSL's `nc`, the package `netcat` of nixpkgs, from the host module's profile | The same |
| `-U` | The path is a Unix socket | The same |
| `-N` | At the end of its input it shuts down its side of the connection | The same |
| Tried by hand over a real network, by framework-main (`F-891.md`, "Over a real network") | Yes | Yes |
| Tried with this unit's config and home | No | No |

The program and the flags are the same on both. What differs is the netcat that a system brings itself: macOS's
own takes `-N` for something else, and GNU's has no `-U`. So the bare name is never used, and `Hosts` refuses a
host whose profile has another netcat (`{:other_netcat, host, path}`).

## What was run

`bin/run --heavy -- mix test --warnings-as-errors` with `node_test.exs`, `config_test.exs` and `surface_test.exs` of
`caf_surface`, `hosts_test.exs` of `caf_hosts` and `link_listener_test.exs` of `caf_link`: 190 passed, 0 failed.

**Each rule taken out of the code**, in `node_test.exs`, together with rules of the next unit:

| Taken out | Failed |
|---|---|
| The listener is the node's last part | `a node opens its socket last, for its own user, and takes it away` |
| A home longer than 69 bytes is refused | `a host's entry names its node's home, in one form` |
| Another key in `node:` is refused | The same |

Not run: the declared gates and the whole suite.

## Findings

### new-1. A connection that says nothing takes the link over

What can happen: the node's own user opens the socket by hand, for example with `nc -U`. The node gives the link
to each new connection at once (`Carrier.tla`, rule 2), so the one that carried it is cut. The instance dials again
after half a second and takes the link back, and that ends the connection made by hand. No order and no fact is
lost. While the instance is away, nothing ends that connection: the node has no bound for a hello. I read this in
the code and did not try it.
Why: the node speaks first, and the rule was made for a host that slept and still holds a dead connection.
Only the node's own user reaches the socket.
What I did: nothing, as framework-main decided.
What the design should change: the node says its hello to a new connection and keeps the one it has. The new one
takes the place once its own hello came. With none in 10 s, or with a line that is no hello, it is closed. This
is a change of rule 2, so `Carrier.tla` goes first.
