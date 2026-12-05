# The pool host flake

A pool host runs the framework's jobs and services. It is set up by this flake: a NixOS or
nix-darwin host imports `nixosModules.caf-host` or `darwinModules.caf-host`. The module makes a
system user of the framework's own, always named `caf`, and everything the framework runs there
runs as that user. The app marks the host `pool: true` in its `hosts:`, and the framework reaches
it as `caf` with this profile as its `PATH`, unless the entry names another user. The module
changes nothing of the host's other users and none of the services the host runs.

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
| `uid`, `gid` | `450` | Fixed: nix-darwin needs them, and the NixOS slice is named by the uid. |
| `home` | `/var/lib/caf` (NixOS), `/Users/caf` (darwin) | The user's home: copies, sockets, logs. The framework's `Config` takes a pool entry's `dir` only in one of these two defaults. |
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
- puts the framework's programs (what `Hosts.needs/1` lists, plus tmux, curl, cat, mkfifo, nice
  and uname) and `packages` in `/etc/profiles/per-user/caf`, the user's own profile, with the
  server's package when `postgres.enable` is on (psql, postgres, initdb, pg_ctl) and
  wireguard-tools when `wireguard.enable` is. Nothing joins `environment.systemPackages`, and the
  programs come from this flake's nixpkgs, the revision devenv tests with, not the host's. The
  two that must be the system's own are linked in alone: on NixOS `systemd-run`, from the
  `systemd.package` the host runs, and on macOS `/usr/sbin/sysctl`;
- sets the user's `PATH` to that profile and nothing else, so a program missing from it is
  missing, never found at the host's version: `~/.bashrc` and `~/.profile` (with the `C.UTF-8`
  locale) for every ssh command, and on NixOS `~/.config/environment.d/99-caf-host.conf` for
  every unit the user's own systemd manager starts (it is read after NixOS's
  `/etc/environment.d/50-systemd-path.conf`, so it wins). No setuid wrapper is needed, so
  `/run/wrappers/bin` is not on it. A `systemd-run --scope` runs in the caller's own
  environment, so a scope sees the ssh `PATH`. The system units that run as the user
  (`caf-postgres`) set their own `PATH` to store paths;
- links `~/.config/git/config` to the store: a fixed identity alone, `user.name` `caf` and
  `user.email` `caf@localhost`, so a test that commits in a repository of its own succeeds there;
  every git and job the framework runs as the user reads it;
- writes `/etc/caf-host/revision`, and what the framework reads to place work on the host
  instead of probing it, in one ssh (F-375), both world-readable:
  - `/etc/caf-host/programs`: a line `os` and the kernel's name (`Linux` or `Darwin`), then a
    line for each program the framework runs there (sh, mkdir, rm, flock, rsync, git, dtach, env,
    ps, kill, sleep, tail, head, wc, nc, locale, mv, tmux, curl, cat, mkfifo, nice, and
    `systemd-run` on NixOS or `sysctl` on macOS) and its path in the profile,
    `/etc/profiles/per-user/caf/bin/<name>`, separated by a tab. The file is built from the
    profile, and its build fails on a program the profile lacks;
  - `/etc/caf-host/locale`: `C.UTF-8`, the locale the user's shell init sets and every program
    there runs in;
- with `wireguard.enable`, runs its own unit (systemd on NixOS, launchd on darwin) that brings
  `caf0` up and reads every key from its path when it does;
- with `postgres.enable`, runs the user's own PostgreSQL server: `caf-postgres.service` on NixOS
  (a system unit with `User=caf`, no network of its own, writing only under the home) and the
  launchd daemon `org.caf.postgres` on darwin (`UserName=caf`, logging to
  `<home>/caf-postgres.log`). The first start runs initdb into `dataDir`; a `dataDir` that
  exists without `PG_VERSION` is refused, not written over. The server listens on no TCP address
  (`listen_addresses = ''`), only on its socket in `socketDir` with mode `0700`, and its one
  role is the user, by peer authentication. It is not the host's `services.postgresql`, which
  stays the host's own. It is not restarted when it stops. It writes `/etc/caf-host/postgres`,
  one world-readable line: `socketDir`, the port (the `port` setting, 5432 unless set) and the
  server's own `psql`, separated by tabs. That is how a job's run finds the server (F-372).

Every secret is a path on the host, outside the Nix store: a Nix path, a store path or a value
that is not an absolute path is refused when the configuration is evaluated, and no option
takes a key's value. The public key in `authorizedKeyFile` is read into the store, as a public
key may be.

The host must run sshd (on NixOS, `services.openssh.enable`; on macOS, Remote Login). The module
does not turn it on.

## The leak check

`caf-leak-check` (this flake's package and app) shows that joining the pool, and a run there,
leave a host's own user as they were. Run it as each of the host's own users, unprivileged,
around every apply of the flake:

```sh
nix run github:<owner>/coding_agent_framework?dir=nix/host#caf-leak-check -- snapshot ~/before.txt
# the operator applies the flake: nixos-rebuild switch, or darwin-rebuild switch
caf-leak-check snapshot ~/joined.txt
caf-leak-check compare ~/before.txt ~/joined.txt
# after the first run the framework sends there (mark its start with `touch ~/run-mark` first)
caf-leak-check snapshot ~/ran.txt
caf-leak-check after-run ~/joined.txt ~/ran.txt ~/run-mark
```

`compare` prints each line only in the first snapshot (`-`) or only in the second (`+`), and
exits 0 when there is none and 1 when there is any; a bad call exits 2. `after-run` also lists
the files in the home newer than the mark (the snapshots and the mark left out) and the user's
processes whose command names `/etc/profiles/per-user/caf/` or caf's home, with their
descendants (`CAF_LEAK_USER` names another user than `caf`).

A snapshot records, for the user who runs it: the login shell from the account and the
environment of a fresh login (`env -i` and `$SHELL -lc env`, sorted, without `PWD`, `OLDPWD`,
`SHLVL`, `_` and the shell's clocks), its `PATH` entry by entry, every program name on that
`PATH` and where it resolves, where the framework's own programs resolve (what `Hosts.needs/1`
lists, tmux, curl, bash, `psql`, `postgres`, `initdb`, `pg_ctl`, `wg`, `wg-quick`), a hash of
each shell rc, git, ssh and editor config file in the home and of the system's shell init
(`/etc/profile`, `/etc/bashrc`, `/etc/zshenv`, …), `git config --global --list`, `crontab -l`,
the user's systemd units (`list-unit-files`, and `list-units` without the system's devices and
mounts) on Linux or launchd's labels and `~/Library/LaunchAgents` on macOS, and the TCP
addresses that listen. It holds no time and no pid, so two snapshots of an unchanged user are
the same file.

What changes by itself still shows: a port another program opened between the snapshots, a
unit the user started, a file the user wrote after the mark. Read each line; the check names
differences, it does not judge them. On macOS `lsof` sees only the user's own listening
sockets, and the launchd and `lsof` parts have not run on a Mac yet.

## Checks

`bin/check-host-flake` runs `nix flake check ./nix/host` at nice 19. On Linux it builds the
sample NixOS host (a container, so no kernel) and evaluates the sample darwin host; on a Mac it
builds the darwin one. The checks are in `checks.nix`: the module adds nothing to the system's
packages, adds only its own users, `/etc` files and units and changes no other, writes the
revision it is given, refuses every key that is not a path on the host, and runs its
PostgreSQL server only with its option, on its socket alone, with its directories under the
home.

The leak check has three checks of its own. `leak-check-lint` runs shellcheck on it as POSIX
sh, and `leak-check-runs` runs it in the build sandbox (on a Mac too): two snapshots of an
unchanged home are the same file, and a changed, a new and a removed file are each named.
`leak` (Linux, with KVM) is a NixOS VM test. A user of the host, alice, has a shell rc, a git
config, a vim config and a user service of her own that listens on TCP. The test snapshots her,
switches the VM to the same configuration with the pool host and its PostgreSQL server on,
snapshots again, runs a stand-in job as `caf` over ssh, and snapshots after it; `compare` and
`after-run` must find nothing. It also checks what the evaluation checks cannot: that sshd runs
the job as `caf` with the profile as its whole `PATH` and `C.UTF-8`, in `user-450.slice` with
its `CPUWeight` and `MemoryMax`; that a scope and a unit it starts with `systemd-run --user`
see the same `PATH`; that every program the framework runs there is in the profile; that
`hello`, on the host's `PATH` alone, is found by alice and not by the job; that linger is on; that `caf-postgres` runs as `caf` in a
network namespace of its own, with no TCP listener, the root read-only and the home writable,
and answers `psql` on its `0700` socket as role `caf`; that `caf-wireguard` brings `caf0` up
with its key read from its path; and that alice's service ran through it all with the same pid.

`bin/check-leak-break` runs the break, the same VM with two configurations that each leak (a
package in `environment.systemPackages`, a line in `/etc/profile`): it passes when `compare`
fails on both and names the leak. It is not one of the flake's checks.
