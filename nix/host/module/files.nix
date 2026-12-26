# The store files the two modules place: the user's profile, its shell init, its git config, the
# programs and locale it publishes under /etc/caf-host, and the WireGuard interface's wg-quick
# config. None holds a secret: keys are read from their paths on the host when the interface
# starts.
{ fpkgs, lib, cfg, isDarwin, systemPrograms }:

let
  # The framework's user: fixed, since the framework reaches a pool host as `caf` (F-380).
  user = "caf";
  # Every program `Hosts.needs/1` lists (apps/caf_hosts/lib/coding_agent_framework/hosts.ex),
  # plus tmux and curl: the copy's sync (rsync, git, flock, mkdir, sh), the hold (dtach, env,
  # rm), the records (ps, kill, sleep), the logs (tail, head, wc), a service's port wait (nc),
  # the locale check (locale) and the git config write (head, mv). coreutils brings env, mv,
  # head, mkdir, rm, kill, sleep, tail, wc, cat, mkfifo, nice, df and uname. The programs that must be
  # the system's own (`systemd-run` and `systemctl` on NixOS, `sysctl` and `caffeinate` on macOS) are linked in by `systemPrograms`,
  # and the server's tools and wg join when their options are on, so the profile is all the
  # user's `PATH` holds (F-383).
  programs = [
    fpkgs.bashInteractive
    fpkgs.coreutils
    fpkgs.tmux
    fpkgs.dtach
    fpkgs.git
    fpkgs.rsync
    fpkgs.flock
    fpkgs.ps
    fpkgs.netcat
    fpkgs.curl
    locale
    systemLinks
  ]
  ++ lib.optional (cfg.postgres.enable && cfg.postgres.package != null) cfg.postgres.package
  ++ lib.optional cfg.wireguard.enable fpkgs.wireguard-tools
  # An agent's own program, and what the build of a release runs beside coreutils and git (`Deploy.Build`).
  # nix and the app's toolchain come with `packages`.
  ++ lib.optionals cfg.node.enable [ cfg.node.claudeCode fpkgs.gnugrep fpkgs.findutils hookGap ];

  # What a person measures a switch with.
  hookGap = fpkgs.writeScriptBin "caf-hook-gap" (
    "#!${fpkgs.bash}/bin/bash\n" + builtins.readFile ../node/caf-hook-gap.sh
  );

  # `locale` alone: glibc's on Linux, macOS's from its adv_cmds, as in devenv.nix. The whole
  # package would also bring ldd, iconv and the rest.
  locale =
    let
      from = if isDarwin then fpkgs.darwin.adv_cmds else fpkgs.glibc.bin;
    in
    fpkgs.runCommand "caf-host-locale" { } ''
      mkdir -p $out/bin
      ln -s ${lib.getExe' from "locale"} $out/bin/locale
    '';

  # The system's own programs, each one alone, by its path on the host: `systemd-run` must talk
  # to the systemd the host runs, and macOS's `sysctl` and `caffeinate` are part of the OS. A
  # name to a path.
  systemLinks = fpkgs.runCommand "caf-host-system-programs" { } (
    "mkdir -p $out/bin\n"
    + lib.concatStrings (
      lib.mapAttrsToList (n: p: "ln -s ${lib.escapeShellArg p} $out/bin/${lib.escapeShellArg n}\n") systemPrograms
    )
  );

  profileDir = "/etc/profiles/per-user/${user}";

  # The user's whole `PATH`, for its ssh commands and its own units alike: its profile and
  # nothing of the host's, so a program missing there is missing, never the host's version.
  path = "${profileDir}/bin";

  # What the profile holds. A package the app also names in `packages` is listed once.
  paths = lib.unique (programs ++ cfg.packages);

  profile = fpkgs.buildEnv {
    name = "caf-host-profile";
    inherit paths;
  };

  # The UTF-8 locale the user's programs run in, which glibc (2.35 and later) and macOS both have.
  utf8Locale = "C.UTF-8";

  # The programs the framework reads from /etc/caf-host/programs (F-375): every one
  # `Hosts.needs/1` lists, systemd-run or sysctl and caffeinate, and the profile's other programs
  # the framework knows (tmux, curl, cat, mkfifo, nice, and df, which a copy eviction reads; F-667).
  published = [
    "sh" "mkdir" "rm" "flock" "rsync" "git" "dtach" "env" "ps" "kill" "sleep" "tail" "head"
    "wc" "nc" "locale" "mv" "tmux" "curl" "cat" "mkfifo" "nice" "df"
  ]
  ++ lib.attrNames systemPrograms;
in
{
  inherit profileDir path paths profile utf8Locale;

  shell = "${fpkgs.bashInteractive}/bin/bash";

  # `/etc/caf-host/programs`, in the lines `Programs.read/3` reads: the kernel as `uname -s`
  # names it, then each program and its path in the profile, split by a tab. A path in the profile,
  # not the store, so a later revision of the module moves none. The build fails on a program the
  # profile lacks, so the file never names one that is not there.
  programsFile = fpkgs.runCommand "caf-host-programs" { } (
    "{\n"
    + "printf 'os\\t%s\\n' ${if isDarwin then "Darwin" else "Linux"}\n"
    + lib.concatMapStrings (n: ''
      [ -L ${profile}/bin/${n} ] || { echo "caf-host: the profile has no ${n}" >&2; exit 1; }
      printf '%s\t%s\n' ${n} ${path}/${n}
    '') published
    + "} > $out\n"
  );

  # `/etc/caf-host/locale`: the locale above, one line.
  localeFile = "${utf8Locale}\n";

  # Read by the user's bash on every ssh command (nixpkgs' bash sources ~/.bashrc when sshd runs
  # it) and by a login shell through ~/.profile. The locale is F-332's; the framework still sets
  # it on each command itself. `PATH` replaces what the host's shell init set (F-383).
  bashrc = fpkgs.writeText "caf-host-bashrc" ''
    # Written by the caf-host module; edits are replaced on the next activation.
    export LC_ALL=${utf8Locale} LANG=${utf8Locale}
    export PATH=${path}
  '';

  # The same for the user's own systemd manager (NixOS), read by its environment generator from
  # ~/.config/environment.d, so a unit it starts sees the same `PATH` as an ssh command. The
  # generator reads every environment.d file in the order of their names, the later winning, and
  # NixOS's /etc/environment.d/50-systemd-path.conf sets the host's PATH: this one is 99-.
  environmentd = fpkgs.writeText "caf-host-environment.conf" ''
    # Written by the caf-host module; edits are replaced on the next activation.
    LC_ALL=${utf8Locale}
    LANG=${utf8Locale}
    PATH=${path}
  '';

  # The user's own git config, so a git it runs reads nothing of another user's. Every git and job
  # the framework runs here reads it (F-380). It holds a fixed identity alone, so a test that
  # commits in a repository of its own succeeds: without one, git stops on a host whose name has
  # no domain. The copies are the user's own, so no safe.directory is needed.
  gitconfig = fpkgs.writeText "caf-host-gitconfig" ''
    # Written by the caf-host module: the caf user's git config, an identity alone.
    [user]
      name = caf
      email = caf@localhost
  '';

  # wg-quick's config for `caf0`. It names no key: PostUp sets the private key, and each
  # preshared key, from its path on the host.
  wgConf =
    let
      wg = lib.getExe' fpkgs.wireguard-tools "wg";
      w = cfg.wireguard;
      peerBlock = p: ''

        [Peer]
        PublicKey = ${p.publicKey}
        AllowedIPs = ${lib.concatStringsSep ", " p.allowedIPs}
      ''
      + lib.optionalString (p.endpoint != null) "Endpoint = ${p.endpoint}\n"
      + lib.optionalString (p.persistentKeepalive != null) (
        "PersistentKeepalive = ${toString p.persistentKeepalive}\n"
      );
      presharedUp = p: "PostUp = ${wg} set %i peer ${p.publicKey} preshared-key ${p.presharedKeyFile}\n";
    in
    fpkgs.writeTextDir "caf0.conf" (
      ''
        # Written by the caf-host module. It holds no key: each is read from its path on the host.
        [Interface]
        Address = ${lib.concatStringsSep ", " w.address}
      ''
      + lib.optionalString (w.listenPort != null) "ListenPort = ${toString w.listenPort}\n"
      + "PostUp = ${wg} set %i private-key ${w.privateKeyFile}\n"
      + lib.concatMapStrings presharedUp (lib.filter (p: p.presharedKeyFile != null) w.peers)
      + lib.concatMapStrings peerBlock w.peers
    );
}
