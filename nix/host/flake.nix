# The coding agent framework's pool host: one module for NixOS and one for nix-darwin. A host
# joins the pool by importing it through the embedding app's own flake, which adds the app's
# toolchain (`services.caf-host.packages`) and sets the revision. See README.md.
#
# The sample configurations exist only for the checks: `nix flake check ./nix/host`.
{
  description = "The coding agent framework's pool host, run as its own user";

  inputs = {
    # Locked to the revision devenv.lock pins, so a host runs the programs the gates ran.
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin.url = "github:nix-darwin/nix-darwin";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, nix-darwin }:
    let
      nixosModule = import ./module/nixos.nix { inherit nixpkgs; };
      darwinModule = import ./module/darwin.nix { inherit nixpkgs; };
      samples = import ./sample { inherit nixpkgs nix-darwin nixosModule darwinModule; };

      # The leak check (leak-check/), which the operator runs as a host's own user around an
      # apply, and the VM test that runs it around a join and a run.
      systems = [ "x86_64-linux" "aarch64-darwin" ];
      forSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      leakCheck = pkgs: import ./leak-check { inherit pkgs; inherit (pkgs) lib; };
      leakChecks = pkgs: {
        leak-check-runs = import ./leak-check/runs.nix { inherit pkgs; leakCheck = leakCheck pkgs; };
        leak-check-lint = pkgs.runCommand "caf-leak-check-lint" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
          shellcheck -s sh ${./leak-check/caf-leak-check.sh}
          shellcheck -s sh ${./node/caf-node-keeper.sh}
          shellcheck -s sh ${./node/caf-hook-gap.sh}
          touch $out
        '';
      };
      leakTest =
        pkgs: break:
        import ./leak-check/test.nix {
          inherit pkgs nixpkgs nixosModule break;
          inherit (pkgs) lib;
          leakCheck = leakCheck pkgs;
        };
    in
    {
      packages = forSystems (pkgs: rec {
        caf-leak-check = leakCheck pkgs;
        default = caf-leak-check;
      });
      apps = forSystems (pkgs: rec {
        caf-leak-check = {
          type = "app";
          program = "${leakCheck pkgs}/bin/caf-leak-check";
          meta.description = "Shows a pool host's own user unchanged by joining the pool and by a run";
        };
        default = caf-leak-check;
      });

      # The break: the VM test with a leak in each of two configurations, where compare must
      # fail. Not a check, so `nix flake check` does not run it; `bin/check-leak-break` does.
      legacyPackages.x86_64-linux.leak-break = leakTest nixpkgs.legacyPackages.x86_64-linux true;

      nixosModules.caf-host = nixosModule;
      nixosModules.default = nixosModule;
      darwinModules.caf-host = darwinModule;
      darwinModules.default = darwinModule;

      nixosConfigurations.sample = samples.nixos { };
      nixosConfigurations.workstation-sample = samples.workstation { };
      darwinConfigurations.sample = samples.darwin { };

      checks = {
        x86_64-linux = import ./checks.nix {
          inherit nixpkgs samples;
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          linux = true;
        }
        // leakChecks nixpkgs.legacyPackages.x86_64-linux
        // {
          # A NixOS VM, so it needs KVM: a join and a run leave a user of the host unchanged.
          leak = leakTest nixpkgs.legacyPackages.x86_64-linux false;
          # A NixOS VM too: the workstation role runs the app as caf, and the operator reads and
          # attaches through the group but writes nothing (F-467).
          workstation = import ./leak-check/workstation-test.nix {
            pkgs = nixpkgs.legacyPackages.x86_64-linux;
            inherit (nixpkgs) lib;
            inherit nixosModule;
            leakCheck = leakCheck nixpkgs.legacyPackages.x86_64-linux;
          };
        };
        # On a Mac the darwin sample builds; the NixOS one would need a Linux builder.
        aarch64-darwin = import ./checks.nix {
          inherit nixpkgs samples;
          pkgs = nixpkgs.legacyPackages.aarch64-darwin;
          linux = false;
        }
        // leakChecks nixpkgs.legacyPackages.aarch64-darwin;
      };
    };
}
