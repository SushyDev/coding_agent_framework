# The workstation role on NixOS (F-467): the host the framework and its agents run on. All of
# the framework's data there belongs to the `caf` user: the Claude account homes, the checkouts
# and their worktrees, caf.db, the agents' database and the app with its tmux and dtach sockets.
# The embedding app's service and the agents' database run as `caf`. The operator's own user
# joins the `caf` group, so it reads every file the app writes and reaches what the app opens to
# the group; only `caf` writes.
#
# The module names no app: the app's flake gives its service's command, environment and the
# rest of its unit through `workstation.app`.
{ files }:
{ config, lib, ... }:

let
  inherit (lib) mkIf mkOption types;
  cfg = config.services.caf-host;
  w = cfg.workstation;
  # The framework's user: fixed, as on a pool host (F-380).
  user = "caf";
  uid = toString cfg.uid;

  # The `[Service]` settings the app may give: how it restarts, stops and is bounded. Anything
  # else could change who it runs as or what it may do, so it is refused: the user and group,
  # the mask, the working directory, the environment and its files, capabilities, `*Directory`
  # and `*DirectoryMode`, and every command, an `ExecStartPre` run as root by `+` included.
  allowedService = [
    "Type" "Restart" "RestartSec" "RestartSteps" "RestartMaxDelaySec"
    "RestartPreventExitStatus" "SuccessExitStatus"
    "TimeoutSec" "TimeoutStartSec" "TimeoutStopSec" "TimeoutAbortSec" "RuntimeMaxSec" "WatchdogSec"
    "KillMode" "KillSignal" "FinalKillSignal" "SendSIGKILL"
    "Nice" "CPUWeight" "IOWeight" "MemoryHigh" "MemoryMax" "TasksMax"
    "LimitNOFILE" "LimitNPROC" "LimitCORE"
  ];
  refusedService = lib.subtractLists allowedService (lib.attrNames w.app.serviceConfig);
  # What the module sets in the app's environment: caf's profile is its whole PATH (F-383), and
  # the user manager's runtime directory is how the app reaches `systemd-run --user`.
  # systemd sets HOME, USER and LOGNAME from `User`.
  fixedEnv = [
    "PATH" "HOME" "USER" "LOGNAME" "LC_ALL" "LANG" "XDG_RUNTIME_DIR" "DBUS_SESSION_BUS_ADDRESS"
  ];
  refusedEnv = lib.intersectLists fixedEnv (lib.attrNames w.app.environment);

  # The user's own manager (linger keeps it running) and its server, when there is one, start
  # first.
  needs = [ "user@${uid}.service" ] ++ lib.optional cfg.postgres.enable "caf-postgres.service";
in
{
  options.services.caf-host.workstation = {
    operator = mkOption {
      type = types.nullOr (types.strMatching "[a-z_][a-z0-9_-]*");
      default = null;
      example = "alice";
      description = ''
        The operator's own user, a normal user the host declares. It joins the `caf` group: it
        reads every file of caf's home and reaches the sockets the framework opens to the group.
        Only `caf` writes. Required with `role = "workstation"`.
      '';
    };

    app = {
      enable = lib.mkEnableOption "the embedding app's service, `caf-app.service`, run as caf";

      description = mkOption {
        type = types.str;
        default = "The coding agent framework's app, run as caf";
        description = "The unit's description.";
      };

      execStart = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/var/lib/caf/app/bin/app start";
        description = ''
          The app's command, run as caf in caf's home. Required when the app is enabled. It lands
          in the unit file in the world-readable Nix store, so it never holds a secret.
        '';
      };

      environment = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = ''
          The app's environment, beside what the module sets: `PATH` (caf's profile alone),
          `LC_ALL` and `LANG`, `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS` (caf's own
          systemd manager). `HOME`, `USER` and `LOGNAME` come from systemd. A name the module or
          systemd sets is refused. The values land in the unit file in the world-readable Nix
          store, so they never hold a secret: `secretsFile` does.
        '';
      };

      serviceConfig = mkOption {
        type = types.attrsOf (
          types.oneOf [ types.bool types.int types.str (types.listOf types.str) ]
        );
        default = { };
        example = { Restart = "on-failure"; TimeoutStopSec = 60; };
        description = ''
          The rest of the app's `[Service]` section, from an allowlist: `Type`, how it restarts
          (`Restart`, `RestartSec`, …), its timeouts (`TimeoutStopSec`, …), how it is killed
          (`KillMode`, …), and its bounds (`Nice`, `MemoryMax`, `LimitNOFILE`, …). Any other
          name is refused: the module sets `User`, `Group`, `UMask`, `WorkingDirectory` and
          `ExecStart`, and the rest (an `ExecStartPre` run as root, capabilities, `Environment`,
          `EnvironmentFile`, a `*DirectoryMode`) could widen what the app may do.
        '';
      };

      secretsFile = mkOption {
        type = types.nullOr (types.strMatching "/.*");
        default = null;
        example = "/run/secrets/caf-app.env";
        description = ''
          A file of `NAME=value` lines outside the Nix store that systemd reads at each start
          and adds to the app's environment (`EnvironmentFile`): where the app's secrets go.
          The host provides it, readable by root alone; a path in the store is refused.
        '';
      };
    };
  };

  config = mkIf (cfg.enable && cfg.role == "workstation") {
    assertions = [
      {
        assertion = w.operator != null && w.operator != user;
        message = "services.caf-host.workstation.operator must name the operator's own user.";
      }
      {
        assertion = w.operator != null -> (config.users.users.${w.operator}.isNormalUser or false);
        message = "services.caf-host.workstation.operator must be a normal user the host declares.";
      }
      {
        assertion = w.app.enable -> w.app.execStart != null;
        message = "services.caf-host.workstation.app.execStart must name the app's command.";
      }
      {
        assertion = w.app.secretsFile == null || !(lib.hasPrefix builtins.storeDir w.app.secretsFile);
        message = "services.caf-host.workstation.app.secretsFile must be outside the Nix store.";
      }
      {
        assertion = refusedService == [ ] && refusedEnv == [ ];
        message = "services.caf-host.workstation.app may not set ${lib.concatStringsSep ", " (refusedService ++ refusedEnv)}: the module or systemd sets it, or it is outside the allowed [Service] settings.";
      }
    ];

    # The home is the group's to read and enter, never to write.
    users.users = {
      ${user}.homeMode = "750";
    }
    // lib.optionalAttrs (w.operator != null) { ${w.operator}.extraGroups = [ user ]; };

    systemd.services.caf-app = mkIf w.app.enable {
      inherit (w.app) description;
      wantedBy = [ "multi-user.target" ];
      wants = needs;
      after = needs;
      environment = w.app.environment // {
        # NixOS gives every unit a PATH of its own; caf's profile replaces it.
        PATH = lib.mkForce files.path;
        LC_ALL = files.utf8Locale;
        LANG = files.utf8Locale;
        XDG_RUNTIME_DIR = "/run/user/${uid}";
        DBUS_SESSION_BUS_ADDRESS = "unix:path=/run/user/${uid}/bus";
      };
      serviceConfig = w.app.serviceConfig // {
        User = user;
        Group = user;
        # Files 0640 and directories 0750: the group reads, only caf writes. The tmux server and
        # dtach holders start in `systemd-run --user --scope` units, which run their command in
        # the caller's own process and so keep this mask. The tree's tmux server opens its socket
        # to the group and admits the operator (the config's `operator_user`).
        UMask = "0027";
        WorkingDirectory = cfg.home;
        ExecStart = w.app.execStart;
      }
      // lib.optionalAttrs (w.app.secretsFile != null) {
        EnvironmentFile = w.app.secretsFile;
      };
    };
  };
}
