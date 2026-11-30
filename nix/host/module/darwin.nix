# The pool host on nix-darwin: the `caf` user with its own profile and home files, and an
# optional WireGuard interface. It changes nothing of any other user or of any service the host
# runs, and adds nothing to environment.systemPackages. macOS has no per-user slice: its limits
# (niceness and the memory-pressure veto) are the framework's own, not this module's.
{ nixpkgs }:
{ config, lib, pkgs, ... }:

let
  fpkgs = nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  cfg = config.services.caf-host;
  files = import ./files.nix { inherit fpkgs lib cfg; isDarwin = true; };
  inherit (lib) escapeShellArg mkIf;
  home = escapeShellArg cfg.home;
  owner = escapeShellArg "${cfg.user}:${cfg.user}";
in
{
  imports = [ (import ./common.nix { inherit fpkgs; isDarwin = true; }) ];

  config = mkIf cfg.enable (lib.mkMerge [
    {
      # nix-darwin creates and keeps only the users and groups named here.
      users.knownGroups = [ cfg.user ];
      users.knownUsers = [ cfg.user ];
      users.groups.${cfg.user}.gid = cfg.gid;
      users.users.${cfg.user} = {
        uid = cfg.uid;
        gid = cfg.gid;
        home = cfg.home;
        createHome = true;
        isHidden = true;
        # A path, not a package: a package shell joins environment.systemPackages.
        shell = files.shell;
        openssh.authorizedKeys.keyFiles = lib.optional (cfg.authorizedKeyFile != null) cfg.authorizedKeyFile;
      };

      # The profile at the path NixOS gives it. users.users.<name>.packages would also put
      # /etc/profiles/per-user/$USER on every user's PATH; the user's own ~/.bashrc names it.
      environment.etc."profiles/per-user/${cfg.user}".source = files.profile;
      environment.etc."caf-host/revision".text = "${toString cfg.revision}\n";

      # The user's own files, linked to the store as on NixOS. nix-darwin runs only its named
      # activation scripts; postActivation runs after the users are made.
      system.activationScripts.postActivation.text = ''
        echo "setting up the caf-host user's files..." >&2
        install -d -m 0700 -o ${escapeShellArg cfg.user} -g ${escapeShellArg cfg.user} ${home}/.config ${home}/.config/git
        ln -sfn ${files.gitconfig} ${home}/.config/git/config
        ln -sfn ${files.bashrc} ${home}/.bashrc
        ln -sfn ${files.bashrc} ${home}/.profile
        chown -h ${owner} ${home}/.config/git/config ${home}/.bashrc ${home}/.profile
      '';

      # PostgreSQL (F-378): the user's own server, on a Unix socket under its home and run as
      # the user, comes here. It is not services.postgresql, which is the host's.
    }

    (mkIf cfg.wireguard.enable {
      # wg-quick brings the interface up (wireguard-go makes the utun) and exits; it reads the
      # keys from their paths on the host.
      launchd.daemons.caf-wireguard.serviceConfig = {
        ProgramArguments = [ (lib.getExe' fpkgs.wireguard-tools "wg-quick") "up" "${files.wgConf}/caf0.conf" ];
        EnvironmentVariables.PATH = lib.concatStringsSep ":" [
          (lib.makeBinPath [ fpkgs.wireguard-go fpkgs.wireguard-tools fpkgs.bash ])
          "/usr/bin:/bin:/usr/sbin:/sbin"
        ];
        RunAtLoad = true;
        StandardErrorPath = "/var/log/caf-wireguard.log";
      };
    })
  ]);
}
