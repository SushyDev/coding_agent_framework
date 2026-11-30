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
in
{
  options.services.caf-host = {
    enable = lib.mkEnableOption "the coding agent framework's pool host, run as its own user";

    user = mkOption {
      type = types.strMatching "[a-z_][a-z0-9_-]*";
      default = "caf";
      description = "The system user and group every framework program on the host runs as.";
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
      default = if isDarwin then "/Users/${cfg.user}" else "/var/lib/${cfg.user}";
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

    revision = mkOption {
      type = types.nullOr (types.strMatching "[^\n]+");
      default = null;
      example = lib.literalExpression "self.rev or self.dirtyRev";
      description = ''
        The revision of the flake the host runs, set by the composing flake and written to
        `/etc/caf-host/revision`, one line, world-readable.
      '';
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
    assertions = [
      {
        assertion = cfg.authorizedKeyFile != null;
        message = "services.caf-host.authorizedKeyFile must name the framework's public key.";
      }
      {
        assertion = cfg.revision != null;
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
