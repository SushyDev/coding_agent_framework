# The pool host on NixOS: the `caf` system user with its own profile, home files, linger, slice
# limits, and an optional WireGuard interface. It changes nothing of any other user or of any
# service the host runs, and adds nothing to environment.systemPackages.
{ nixpkgs }:
{ config, lib, pkgs, ... }:

let
  fpkgs = nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  cfg = config.services.caf-host;
  files = import ./files.nix { inherit fpkgs lib cfg; isDarwin = false; };
  inherit (lib) mkIf mkOption types;
in
{
  imports = [ (import ./common.nix { inherit fpkgs; isDarwin = false; }) ];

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
          assertion = config.services.openssh.enable;
          message = "services.caf-host needs the host's sshd (services.openssh.enable).";
        }
      ];

      users.groups.${cfg.user}.gid = cfg.gid;
      users.users.${cfg.user} = {
        isSystemUser = true;
        uid = cfg.uid;
        group = cfg.user;
        home = cfg.home;
        createHome = true;
        # A path, not a package: a package shell joins environment.systemPackages.
        shell = files.shell;
        linger = true;
        packages = files.programs ++ cfg.packages;
        openssh.authorizedKeys.keyFiles = lib.optional (cfg.authorizedKeyFile != null) cfg.authorizedKeyFile;
      };

      # The user's own files, owned by root and linked to the store, so the user cannot change
      # what its next activation would undo.
      systemd.tmpfiles.rules = [
        "d ${cfg.home}/.config 0700 ${cfg.user} ${cfg.user} -"
        "d ${cfg.home}/.config/git 0700 ${cfg.user} ${cfg.user} -"
        "L+ ${cfg.home}/.config/git/config - - - - ${files.gitconfig}"
        "L+ ${cfg.home}/.bashrc - - - - ${files.bashrc}"
        "L+ ${cfg.home}/.profile - - - - ${files.bashrc}"
      ];

      environment.etc."caf-host/revision".text = "${toString cfg.revision}\n";

      # PostgreSQL (F-378): the user's own server, on a Unix socket under its home and run as
      # the user, comes here. It is not services.postgresql, which is the host's.
    }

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
