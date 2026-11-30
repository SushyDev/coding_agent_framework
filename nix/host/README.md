# The pool host flake

A pool host runs the framework's jobs and services. It is set up by this flake: a NixOS or
nix-darwin host imports `nixosModules.caf-host` or `darwinModules.caf-host`. The module makes a
system user of the framework's own, `caf`, and everything the framework runs there runs as that
user. It changes nothing of the host's other users and none of the services the host runs.

**Agents never apply it.** An agent may evaluate and build it (`bin/check-host-flake`); only the
operator runs `nixos-rebuild` or `darwin-rebuild` on a host.

## What the embedding app's flake sets

The app's own flake composes this base with its toolchain:

```nix
{
  inputs.caf.url = "github:<owner>/coding_agent_framework?dir=nix/host";

  outputs = { self, caf, ... }: {
    nixosModules.pool-host = { pkgs, ... }: {
      imports = [ caf.nixosModules.caf-host ];
      services.caf-host = {
        enable = true;
        revision = self.rev or self.dirtyRev;
        authorizedKeyFile = ./keys/framework.pub;
        packages = [ pkgs.elixir pkgs.nodejs ];
      };
    };
  };
}
```

The options, all under `services.caf-host`:

| Option | Default | What it is |
|---|---|---|
| `enable` | `false` | Sets up the host. |
| `user` | `"caf"` | The user and group the framework runs as. |
| `uid`, `gid` | `450` | Fixed: nix-darwin needs them, and the NixOS slice is named by the uid. |
| `home` | `/var/lib/caf` (NixOS), `/Users/caf` (darwin) | The user's home: copies, sockets, logs. |
| `authorizedKeyFile` | none, required | The framework's ssh public key, the one key that logs in as the user. |
| `packages` | `[ ]` | The app's toolchain, in the user's profile only. |
| `revision` | none, required | The flake's revision, written to `/etc/caf-host/revision`. |
| `postgres.enable` | `false` | The user's own PostgreSQL server, on a Unix socket only. |
| `postgres.package` | none, required when enabled | The server, e.g. `pkgs.postgresql_17`: the app picks the major. |
| `postgres.dataDir` | `<home>/postgres/data` | Its data directory, under the home; initdb makes it on the first start. |
| `postgres.socketDir` | `<home>/postgres/run` | The directory of its one socket, under the home: what a job's `PGHOST` names. |
| `postgres.settings` | `{ }` | Lines of `postgresql.conf`; one that names the listen address, the socket, the auth files, the data directory or an include is refused. |
| `wireguard.enable` | `false` | A WireGuard interface `caf0`, brought up by wg-quick. |
| `wireguard.privateKeyFile` | none | The private key's path on the host. |
| `wireguard.address` | `[ ]` | The interface's addresses, with prefix length. |
| `wireguard.listenPort` | `null` | Its UDP port. No firewall port is opened. |
| `wireguard.peers` | `[ ]` | `publicKey`, `allowedIPs`, `endpoint`, `persistentKeepalive`, `presharedKeyFile`. |
| `limits.cpuWeight`, `limits.memoryMax` | `null` | NixOS only: the user's systemd slice. |

## What the module does

- makes the user and group, with the home, a login shell (this flake's bash), linger on NixOS,
  and `authorizedKeyFile` as its one ssh key;
- puts the framework's programs (what `Hosts.needs/1` lists, plus tmux and curl) and `packages`
  in `/etc/profiles/per-user/caf`, the user's own profile. Nothing joins
  `environment.systemPackages`, and the programs come from this flake's nixpkgs, the revision
  devenv tests with, not the host's;
- links the user's `~/.bashrc` and `~/.profile` (the `C.UTF-8` locale and the profile on
  `PATH`) and `~/.config/git/config` (empty) to the store;
- writes `/etc/caf-host/revision`;
- with `wireguard.enable`, runs its own unit (systemd on NixOS, launchd on darwin) that brings
  `caf0` up and reads every key from its path when it does;
- with `postgres.enable`, runs the user's own PostgreSQL server: `caf-postgres.service` on NixOS
  (a system unit with `User=caf`, no network of its own, writing only under the home) and the
  launchd daemon `org.caf.postgres` on darwin (`UserName=caf`, logging to
  `<home>/caf-postgres.log`). The first start runs initdb into `dataDir`; a `dataDir` that
  exists without `PG_VERSION` is refused, not written over. The server listens on no TCP address
  (`listen_addresses = ''`), only on its socket in `socketDir` with mode `0700`, and its one
  role is the user, by peer authentication. It is not the host's `services.postgresql`, which
  stays the host's own. It is not restarted when it stops.

Every secret is a path on the host, outside the Nix store: a Nix path, a store path or a value
that is not an absolute path is refused when the configuration is evaluated, and no option
takes a key's value. The public key in `authorizedKeyFile` is read into the store, as a public
key may be.

The host must run sshd (on NixOS, `services.openssh.enable`; on macOS, Remote Login). The module
does not turn it on.

## Checks

`bin/check-host-flake` runs `nix flake check ./nix/host` at nice 19. On Linux it builds the
sample NixOS host (a container, so no kernel) and evaluates the sample darwin host; on a Mac it
builds the darwin one. The checks are in `checks.nix`: the module adds nothing to the system's
packages, adds only its own users, `/etc` files and units and changes no other, writes the
revision it is given, refuses every key that is not a path on the host, and runs its
PostgreSQL server only with its option, on its socket alone, with its directories under the
home.
