# The pool host and the workstation on NixOS: the `caf` system user with its own profile, home files, linger, slice
# limits, and an optional WireGuard interface and PostgreSQL server. It changes nothing of any other user or of any
# service the host runs, and adds nothing to environment.systemPackages.
{ nixpkgs }:
{ config, lib, pkgs, ... }:

let
  fpkgs = nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  cfg = config.services.caf-host;
  # The framework's user: fixed, since the framework reaches a pool host as `caf` (F-380).
  user = "caf";
  # `systemd-run` and `systemctl` are the host's own, the ones the running systemd ships: they
  # talk to that manager. They need no setuid wrapper, so `/run/wrappers/bin` stays off the
  # user's PATH.
  files = import ./files.nix {
    inherit fpkgs lib cfg;
    isDarwin = false;
    systemPrograms = {
      systemd-run = "${config.systemd.package}/bin/systemd-run";
      systemctl = "${config.systemd.package}/bin/systemctl";
    };
  };
  postgres = import ./postgres.nix { inherit fpkgs lib cfg; };
  node = import ./node.nix { inherit fpkgs lib cfg; inherit (files) path utf8Locale; };
  inherit (lib) mkIf mkOption types;
  # On a workstation the operator's user reads every file of caf's through the group (F-467).
  dirMode = if cfg.role == "workstation" then "0750" else "0700";
in
{
  imports = [
    (import ./common.nix { inherit fpkgs; isDarwin = false; })
    (import ./workstation.nix { inherit files; })
  ];

  options.services.caf-host.limits = {
    cpuWeight = mkOption {
      type = types.nullOr (types.ints.between 1 10000);
      default = null;
      description = "CPUWeight of the user's slice, below the default 100 to yield to the host.";
    };
    memoryMax = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "24G";
      description = "MemoryMax of the user's slice: the most every framework program may hold.";
    };
  };

  config = mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [
        {
          # The framework reaches the user only over ssh. The module does not start sshd: a
          # host that runs none has not joined.
          assertion = cfg.role == "pool" -> config.services.openssh.enable;
          message = "services.caf-host needs the host's sshd (services.openssh.enable).";
        }
      ]
      ++ node.assertions;

      users.groups.${user}.gid = cfg.gid;
      users.users.${user} = {
        isSystemUser = true;
        uid = cfg.uid;
        group = user;
        home = cfg.home;
        createHome = true;
        # A path, not a package: a package shell joins environment.systemPackages.
        shell = files.shell;
        linger = true;
        packages = files.paths;
        openssh.authorizedKeys.keyFiles = lib.optional (cfg.authorizedKeyFile != null) cfg.authorizedKeyFile;
      };

      # The user's own files, owned by root and linked to the store, so the user cannot change
      # what its next activation would undo.
      systemd.tmpfiles.rules = [
        "d ${cfg.home}/.config ${dirMode} ${user} ${user} -"
        "d ${cfg.home}/.config/git ${dirMode} ${user} ${user} -"
        "L+ ${cfg.home}/.config/git/config - - - - ${files.gitconfig}"
        "d ${cfg.home}/.config/environment.d ${dirMode} ${user} ${user} -"
        "L+ ${cfg.home}/.config/environment.d/99-caf-host.conf - - - - ${files.environmentd}"
        "L+ ${cfg.home}/.bashrc - - - - ${files.bashrc}"
        "L+ ${cfg.home}/.profile - - - - ${files.bashrc}"
      ];

      environment.etc."caf-host/revision".text = "${toString cfg.revision}\n";
      # What placement reads instead of finding them (F-375).
      environment.etc."caf-host/programs".source = files.programsFile;
      environment.etc."caf-host/locale".text = files.localeFile;
    }

    # A link that stays would start the node at the next boot. A node that runs goes on until it is stopped.
    (mkIf (!cfg.node.enable) {
      systemd.tmpfiles.rules =
        map (dir: "r ${cfg.home}/.config/systemd/user/${dir}caf-node.service - - - - -") [ "" "default.target.wants/" ];
    })

    (mkIf cfg.node.enable {
      # In the user's own folder and not `systemd.user.services`, which gives every user the unit. The
      # link in `default.target.wants` starts it at boot, as the user lingers.
      systemd.tmpfiles.rules =
        map (dir: "d ${cfg.home}/.config/systemd${dir} ${dirMode} ${user} ${user} -") [ "" "/user" "/user/default.target.wants" ]
        ++ map (dir: "L+ ${cfg.home}/.config/systemd/user/${dir}caf-node.service - - - - ${node.unit}") [ "" "default.target.wants/" ];
    })

    (mkIf cfg.postgres.enable {
      environment.etc."caf-host/postgres".text = postgres.published;

      # The user's own server (postgres.nix), not services.postgresql, which is the host's. It
      # has no network of its own, so no setting can make it listen on TCP, and the home is all
      # it may write.
      systemd.services.caf-postgres = {
        description = "PostgreSQL of the coding agent framework's caf user";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "notify";
          User = user;
          Group = user;
          ExecStart = "${postgres.start}";
          KillMode = "mixed";
          # A fast shutdown: open sessions are ended rather than waited for.
          KillSignal = "SIGINT";
          TimeoutSec = 120;
          PrivateNetwork = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ReadWritePaths = [ cfg.home ];
          NoNewPrivileges = true;
        };
      };
    })

    (mkIf (cfg.limits.cpuWeight != null || cfg.limits.memoryMax != null) {
      # A drop-in on the slice logind makes for the user, so its sessions, its linger units and
      # every program they start share the limits.
      systemd.slices."user-${toString cfg.uid}" = {
        overrideStrategy = "asDropin";
        sliceConfig =
          lib.optionalAttrs (cfg.limits.cpuWeight != null) { CPUWeight = cfg.limits.cpuWeight; }
          // lib.optionalAttrs (cfg.limits.memoryMax != null) { MemoryMax = cfg.limits.memoryMax; };
      };
    })

    (mkIf cfg.wireguard.enable {
      # Its own unit rather than networking.wireguard, which adds wireguard-tools to every
      # user's PATH. wg-quick reads the keys from their paths when it brings the interface up.
      systemd.services.caf-wireguard = {
        description = "WireGuard interface caf0 of the coding agent framework's pool";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        path = [ fpkgs.wireguard-tools fpkgs.iproute2 fpkgs.coreutils fpkgs.gnugrep fpkgs.gnused ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe' fpkgs.wireguard-tools "wg-quick"} up ${files.wgConf}/caf0.conf";
          ExecStop = "${lib.getExe' fpkgs.wireguard-tools "wg-quick"} down ${files.wgConf}/caf0.conf";
        };
      };
    })
  ]);
}
