# The store files the two modules place: the user's profile, its shell init, its git config and
# the WireGuard interface's wg-quick config. None holds a secret: keys are read from their paths
# on the host when the interface starts.
{ fpkgs, lib, cfg, isDarwin }:

let
  # Every program `Hosts.needs/1` lists (apps/caf_hosts/lib/coding_agent_framework/hosts.ex),
  # plus tmux and curl: the copy's sync (rsync, git, flock, mkdir, sh), the hold (dtach, env,
  # rm), the records (ps, kill, sleep), the logs (tail, head, wc), a service's port wait (nc),
  # the locale check (locale) and the git config write (head, mv). coreutils brings env, mv,
  # head, mkdir, rm, kill, sleep, tail and wc. `systemd-run` (a `:systemd_user` host) is the
  # system's own, in /run/current-system/sw/bin on NixOS.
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
  ];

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

  profileDir = "/etc/profiles/per-user/${cfg.user}";
in
{
  inherit programs profileDir;

  profile = fpkgs.buildEnv {
    name = "caf-host-profile";
    paths = programs ++ cfg.packages;
  };

  shell = "${fpkgs.bashInteractive}/bin/bash";

  # Read by the user's bash on every ssh command (nixpkgs' bash sources ~/.bashrc when sshd runs
  # it) and by a login shell through ~/.profile. The locale is F-332's; the framework still sets
  # it on each command itself.
  bashrc = fpkgs.writeText "caf-host-bashrc" ''
    # Written by the caf-host module; edits are replaced on the next activation.
    export LC_ALL=C.UTF-8 LANG=C.UTF-8
    export PATH=${profileDir}/bin''${PATH:+:$PATH}
  '';

  # The user's own git config, so a git it runs reads nothing of another user's. The framework's
  # jobs set GIT_CONFIG_GLOBAL to their own file (F-358); this is what any other git it runs reads.
  # The copies are the user's own, so no safe.directory is needed.
  gitconfig = fpkgs.writeText "caf-host-gitconfig" ''
    # Written by the caf-host module: the caf user's git config, empty on purpose.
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
