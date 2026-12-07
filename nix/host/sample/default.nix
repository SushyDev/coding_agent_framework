# A minimal host of each kind, used only by the checks. Each takes a module of changes, so a
# check can turn the pool host off or give it a bad option and compare. Every name and key here
# is a placeholder.
{ nixpkgs, nix-darwin, nixosModule, darwinModule }:

let
  revision = "0123456789abcdef0123456789abcdef01234567";

  pool = {
    enable = true;
    authorizedKeyFile = ./framework.pub;
    inherit revision;
    packages = [ ];
    wireguard = {
      enable = true;
      privateKeyFile = "/var/lib/caf-secrets/wireguard.key";
      address = [ "10.70.0.2/24" ];
      peers = [
        {
          publicKey = "PLACEHOLDERplaceholderPLACEHOLDERplacehold0=";
          allowedIPs = [ "10.70.0.1/32" ];
          endpoint = "workstation.example:51820";
          persistentKeepalive = 25;
          presharedKeyFile = "/var/lib/caf-secrets/wireguard.psk";
        }
      ];
    };
  };

  # The server at the major the app would pick, and a setting of each kind.
  postgres = pkgs: {
    enable = true;
    package = pkgs.postgresql_17;
    settings = { fsync = false; max_connections = 200; shared_buffers = "128MB"; };
  };
in
{
  inherit revision pool;

  nixos =
    change:
    nixpkgs.lib.nixosSystem {
      modules = [
        nixosModule
        {
          nixpkgs.hostPlatform = "x86_64-linux";
          # A container needs no kernel, boot loader or file systems, so the sample builds fast.
          boot.isContainer = true;
          networking.hostName = "pool-sample";
          services.openssh.enable = true;
          system.stateVersion = "26.05";
          services.caf-host = pool // {
            postgres = postgres nixpkgs.legacyPackages.x86_64-linux;
            limits.cpuWeight = 20;
            limits.memoryMax = "24G";
          };
        }
        change
      ];
    };

  # A workstation (F-467): the framework and its agents run here as `caf`, and the operator's
  # own user reads through the group. The app's command is a placeholder path.
  workstation =
    change:
    nixpkgs.lib.nixosSystem {
      modules = [
        nixosModule
        {
          nixpkgs.hostPlatform = "x86_64-linux";
          boot.isContainer = true;
          networking.hostName = "workstation-sample";
          system.stateVersion = "26.05";
          users.users.operator.isNormalUser = true;
          services.caf-host = {
            enable = true;
            role = "workstation";
            inherit revision;
            postgres = postgres nixpkgs.legacyPackages.x86_64-linux;
            workstation = {
              operator = "operator";
              app = {
                enable = true;
                execStart = "/var/lib/caf/app/bin/app start";
                environment.APP_ENV = "prod";
                serviceConfig.Restart = "on-failure";
              };
            };
          };
        }
        change
      ];
    };

  darwin =
    change:
    nix-darwin.lib.darwinSystem {
      modules = [
        darwinModule
        {
          nixpkgs.hostPlatform = "aarch64-darwin";
          networking.hostName = "pool-sample";
          system.stateVersion = 6;
          services.caf-host = pool // { postgres = postgres nixpkgs.legacyPackages.aarch64-darwin; };
        }
        change
      ];
    };
}
