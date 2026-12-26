# The pool host on nix-darwin: the `caf` user with its own profile and home files, and an
# optional WireGuard interface and PostgreSQL server. It changes nothing of any other user or of any service the host
# runs, and adds nothing to environment.systemPackages. macOS has no per-user slice: its limits
# (niceness and the memory-pressure veto) are the framework's own, not this module's.
{ nixpkgs }:
{ config, lib, pkgs, ... }:

let
  fpkgs = nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  cfg = config.services.caf-host;
  # The framework's user: fixed, since the framework reaches a pool host as `caf` (F-380).
  user = "caf";
  # `sysctl` (the memory-pressure level) and `caffeinate` (an `awake` host's work, F-663) are
  # part of macOS, so the profile links the OS's own.
  files = import ./files.nix {
    inherit fpkgs lib cfg;
    isDarwin = true;
    systemPrograms = {
      sysctl = "/usr/sbin/sysctl";
      caffeinate = "/usr/bin/caffeinate";
    };
  };
  postgres = import ./postgres.nix { inherit fpkgs lib cfg; };
  node = import ./node.nix { inherit fpkgs lib cfg; inherit (files) path utf8Locale; };
  inherit (lib) escapeShellArg mkIf;
  home = escapeShellArg cfg.home;
  owner = escapeShellArg "${user}:${user}";

  # At boot launchd may start a daemon before the store's volume is mounted. A program that lies
  # there fails then, and launchd does not try again, so a program of the system waits for the
  # volume and then becomes the daemon's own (F-961).
  afterStore = command: [ "/bin/sh" "-c" ''/bin/wait4path /nix/store && exec "$0" "$@"'' ] ++ command;
in
{
  imports = [ (import ./common.nix { inherit fpkgs; isDarwin = true; }) ];

  config = mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.role == "pool";
          message = "services.caf-host.role = \"workstation\" is NixOS only.";
        }
      ];

      # nix-darwin creates and keeps only the users and groups named here.
      users.knownGroups = [ user ];
      users.knownUsers = [ user ];
      users.groups.${user}.gid = cfg.gid;
      users.users.${user} = {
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
      environment.etc."profiles/per-user/${user}".source = files.profile;
      environment.etc."caf-host/revision".text = "${toString cfg.revision}\n";
      # What placement reads instead of finding them (F-375).
      environment.etc."caf-host/programs".source = files.programsFile;
      environment.etc."caf-host/locale".text = files.localeFile;

      # The user's own files, linked to the store as on NixOS. nix-darwin runs only its named
      # activation scripts; postActivation runs after the users are made.
      system.activationScripts.postActivation.text = ''
        echo "setting up the caf-host user's files..." >&2
        install -d -m 0700 -o ${escapeShellArg user} -g ${escapeShellArg user} ${home}/.config ${home}/.config/git
        ln -sfn ${files.gitconfig} ${home}/.config/git/config
        ln -sfn ${files.bashrc} ${home}/.bashrc
        ln -sfn ${files.bashrc} ${home}/.profile
        chown -h ${owner} ${home}/.config/git/config ${home}/.bashrc ${home}/.profile
      '';
    }

    { inherit (node) assertions; }

    (mkIf cfg.node.enable {
      launchd.daemons.caf-node.serviceConfig = {
        Label = "org.caf.node";
        ProgramArguments = afterStore node.command;
        EnvironmentVariables = node.environment // {
          HOME = cfg.home;
          USER = user;
          LOGNAME = user;
        };
        UserName = user;
        GroupName = user;
        WorkingDirectory = cfg.home;
        Umask = 63; # 0077, which a property list writes in decimal
        RunAtLoad = true;
        KeepAlive = true;
        # An agent is never the node's to end. The keeper kills a node that does not stop.
        AbandonProcessGroup = true;
        ExitTimeOut = 60;
        StandardOutPath = "${cfg.home}/caf-node.log";
        StandardErrorPath = "${cfg.home}/caf-node.log";
      };
    })

    (mkIf cfg.postgres.enable {
      environment.etc."caf-host/postgres".text = postgres.published;

      # The user's own server (postgres.nix), not services.postgresql, which is the host's. It
      # starts at boot and is not restarted when it stops. Its log is in the home, which exists
      # before launchd loads the daemon.
      launchd.daemons.caf-postgres.serviceConfig = {
        Label = "org.caf.postgres";
        ProgramArguments = afterStore [ "${postgres.start}" ];
        UserName = user;
        GroupName = user;
        RunAtLoad = true;
        StandardOutPath = "${cfg.home}/caf-postgres.log";
        StandardErrorPath = "${cfg.home}/caf-postgres.log";
      };
    })

    (mkIf cfg.wireguard.enable {
      # wg-quick brings the interface up (wireguard-go makes the utun) and exits; it reads the
      # keys from their paths on the host.
      launchd.daemons.caf-wireguard.serviceConfig = {
        ProgramArguments = afterStore [ (lib.getExe' fpkgs.wireguard-tools "wg-quick") "up" "${files.wgConf}/caf0.conf" ];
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
