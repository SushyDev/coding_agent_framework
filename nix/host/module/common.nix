# What the NixOS and the nix-darwin module share: the options, the framework's programs, and
# the files written for the `caf` user. Each platform's module imports this and maps it onto its
# own options. Everything here is pure: it reads options and writes nothing.
#
# `fpkgs` is this flake's own nixpkgs (the revision devenv tests the framework with), never the
# host's, so a host runs the framework's programs at the versions the gates ran.
{ fpkgs, isDarwin }:
{ config, lib, ... }:

let
  inherit (lib) mkOption types;
  cfg = config.services.caf-host;

  # A file on the host, named by its absolute path and read only when a service runs. A Nix path
  # (`./key`) is refused by `str`, and a store path or a value that is not an absolute path is
  # refused here, so a key's content can never reach the store.
  hostPath = types.addCheck types.str (
    s: builtins.match "/[A-Za-z0-9._/@+-]+" s != null && !lib.hasPrefix builtins.storeDir s
  ) // {
    description = "absolute path of a file on the host, outside the Nix store";
  };

  peer = types.submodule {
    options = {
      publicKey = mkOption {
        type = types.strMatching "[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=";
        description = "The peer's public key (base64). A public key is not a secret.";
      };
      allowedIPs = mkOption {
        type = types.listOf types.str;
        description = "The addresses the peer may send from; wg-quick routes them to it.";
      };
      endpoint = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "`host:port` the host reaches the peer at, or null if the peer calls in.";
      };
      persistentKeepalive = mkOption {
        type = types.nullOr types.ints.u16;
        default = null;
        description = "Seconds between keepalives, so a peer behind NAT stays reachable.";
      };
      presharedKeyFile = mkOption {
        type = types.nullOr hostPath;
        default = null;
        description = "Path on the host of the preshared key, read when the interface starts.";
      };
    };
  };
  # The server's directories stay under the user's home: a path below it, with no `.` or `..`
  # step that could lead out. Its socket's path must fit a socket address (104 bytes on macOS,
  # with the NUL), with the longest port.
  pg = cfg.postgres;
  underHome =
    p:
    lib.hasPrefix "${cfg.home}/" p
    && !(lib.any (s: s == "" || s == "." || s == "..") (lib.drop 1 (lib.splitString "/" p)));
  refusedSettings = lib.intersectLists (import ./postgres.nix { inherit fpkgs lib cfg; }).fixedKeys (
    lib.attrNames pg.settings
  );
  postgresAssertions = lib.optionals pg.enable [
    {
      assertion = pg.package != null;
      message = "services.caf-host.postgres.package must name the server (the app picks the major).";
    }
    {
      assertion = underHome pg.dataDir && underHome pg.socketDir;
      message = "services.caf-host.postgres.dataDir and socketDir must be under ${cfg.home}.";
    }
    {
      assertion = lib.stringLength pg.socketDir + lib.stringLength "/.s.PGSQL.65535" <= 103;
      message = "services.caf-host.postgres.socketDir is too long for a Unix socket's path.";
    }
    {
      assertion = refusedSettings == [ ];
      message = "services.caf-host.postgres.settings may not set ${lib.concatStringsSep ", " refusedSettings}: the module does.";
    }
  ];
in
{
  options.services.caf-host = {
    enable = lib.mkEnableOption "the coding agent framework's pool host, run as its own user";

    role = mkOption {
      type = types.enum [ "pool" "workstation" ];
      default = "pool";
      description = ''
        What the host is to the framework. `pool`: a host the framework reaches over ssh, as
        `caf`, to run jobs and services. `workstation` (NixOS only): the host the framework and
        its agents run on, as `caf`, with the operator's own user reading through the `caf`
        group (`workstation.nix`, F-467).
      '';
    };

    uid = mkOption {
      type = types.int;
      default = 450;
      description = ''
        The user's uid. Fixed, since nix-darwin creates a user only with one and the user's
        systemd slice (`limits`) is named by it.
      '';
    };

    gid = mkOption {
      type = types.int;
      default = 450;
      description = "The gid of the user's own group.";
    };

    home = mkOption {
      type = types.strMatching "/.+";
      default = if isDarwin then "/Users/caf" else "/var/lib/caf";
      defaultText = lib.literalExpression ''"/var/lib/caf" on NixOS, "/Users/caf" on darwin'';
      description = "The user's home: the framework's copies, sockets, logs and config.";
    };

    authorizedKeyFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        The framework's ssh public key, the one key that may log in as the user. It is read when
        the configuration is evaluated and placed in the store, which is fine for a public key.
      '';
    };

    packages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = ''
        Extra packages in the user's own profile, beside the framework's programs: the app's
        toolchain goes here. No other user sees them.
      '';
    };

    node = {
      enable = lib.mkEnableOption "the framework's node, which runs agents on this host (F-891)";

      home = mkOption {
        type = types.strMatching "/[A-Za-z0-9._/@+-]+";
        example = "/var/lib/caf/node-home";
        description = ''
          The node's home, under the user's: the one its config and the instance's host entry name. Its
          releases are in `node/releases` there. A deploy puts them there, never this module.
        '';
      };

      command = mkOption {
        type = types.strMatching "[A-Za-z0-9._-][A-Za-z0-9._/-]*";
        example = "bin/app";
        description = "The program that runs the node, a path in the app's release.";
      };

      arguments = mkOption {
        type = types.listOf (types.strMatching "[A-Za-z0-9._/=:@+-]+");
        default = [ "start" ];
        description = "The program's arguments.";
      };

      environment = mkOption {
        type = types.attrsOf (types.strMatching "[^\n]*");
        default = { };
        example = { APP_ROLE = "node"; };
        description = ''
          The node's environment, by the app's own names, beside `PATH` (the user's profile alone), `LC_ALL`
          and `LANG`. It lands in a file in the world-readable Nix store, so it never holds a secret.
        '';
      };

      claudeCode = mkOption {
        type = types.package;
        default = import ../claude-code.nix {
          # The one unfree package here, so the host's own nixpkgs need not allow any.
          inherit (import fpkgs.path {
            inherit (fpkgs.stdenv.hostPlatform) system;
            config.allowUnfreePredicate = p: lib.getName p == "claude-code";
          }) claude-code;
        };
        defaultText = lib.literalMD "the release the framework is tested with";
        description = "Claude Code, in the user's profile as `claude`.";
      };
    };

    revision = mkOption {
      type = types.nullOr (types.strMatching "[^\n]+");
      default = null;
      example = lib.literalExpression "self.rev or self.dirtyRev";
      description = ''
        The revision of the flake the host runs, set by the composing flake and written to
        `/etc/caf-host/revision`, one line, world-readable.
      '';
    };

    postgres = {
      enable = lib.mkEnableOption "the user's own PostgreSQL server, on a Unix socket under its home";

      package = mkOption {
        type = types.nullOr types.package;
        default = null;
        example = lib.literalExpression "pkgs.postgresql_17";
        description = ''
          The server's package, required when the server is enabled: the app picks the major
          version its migrations run on. A data directory made by another major is refused by
          the server when it starts.
        '';
      };

      dataDir = mkOption {
        type = types.strMatching "/[^\n]+";
        default = "${cfg.home}/postgres/data";
        defaultText = lib.literalExpression ''"''${home}/postgres/data"'';
        description = "The server's data directory, under the user's home; initdb makes it.";
      };

      socketDir = mkOption {
        type = types.strMatching "/[^\n]+";
        default = "${cfg.home}/postgres/run";
        defaultText = lib.literalExpression ''"''${home}/postgres/run"'';
        description = ''
          The directory of the server's one socket, under the user's home: what a job's
          `PGHOST` names.
        '';
      };

      settings = mkOption {
        type = types.attrsOf (types.oneOf [ types.bool types.int types.float types.str ]);
        default = { };
        example = { shared_buffers = "512MB"; fsync = false; };
        description = ''
          Lines of `postgresql.conf`. The module sets the listen address (none), the socket's
          directory and mode, and the auth files; a setting that names one of those, the data
          directory or an include is refused.
        '';
      };
    };

    wireguard = {
      enable = lib.mkEnableOption "a WireGuard interface `caf0` for the pool's own network";

      privateKeyFile = mkOption {
        type = types.nullOr hostPath;
        default = null;
        description = "Path on the host of the interface's private key, read when it starts.";
      };

      address = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "10.70.0.2/24" ];
        description = "The interface's own addresses, with their prefix length.";
      };

      listenPort = mkOption {
        type = types.nullOr types.port;
        default = null;
        description = ''
          The UDP port the interface listens on. The module opens no firewall port: the operator
          does, or every peer reaches the host through a peer it calls out to.
        '';
      };

      peers = mkOption {
        type = types.listOf peer;
        default = [ ];
        description = "The interface's peers, with the names nixpkgs' WireGuard options use.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = postgresAssertions ++ [
      {
        assertion = cfg.role == "pool" -> cfg.authorizedKeyFile != null;
        message = "services.caf-host.authorizedKeyFile must name the framework's public key.";
      }
      {
        assertion = cfg.role == "pool" -> cfg.revision != null;
        message = "services.caf-host.revision must be set by the composing flake (self.rev).";
      }
      {
        assertion = cfg.wireguard.enable -> cfg.wireguard.privateKeyFile != null;
        message = "services.caf-host.wireguard.privateKeyFile must name the key's path on the host.";
      }
      {
        assertion = cfg.wireguard.enable -> cfg.wireguard.address != [ ];
        message = "services.caf-host.wireguard.address must name the interface's address.";
      }
      {
        # A copy compares times to the nanosecond with `--modify-window=-1` (Hosts' @rsync).
        assertion = lib.versionAtLeast fpkgs.rsync.version "3.1.3";
        message = "services.caf-host: the framework needs rsync 3.1.3 or later.";
      }
    ];
  };
}
