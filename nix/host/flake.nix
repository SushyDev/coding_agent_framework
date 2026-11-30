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
    in
    {
      nixosModules.caf-host = nixosModule;
      nixosModules.default = nixosModule;
      darwinModules.caf-host = darwinModule;
      darwinModules.default = darwinModule;

      nixosConfigurations.sample = samples.nixos { };
      darwinConfigurations.sample = samples.darwin { };

      checks = {
        x86_64-linux = import ./checks.nix {
          inherit nixpkgs samples;
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          linux = true;
        };
        # On a Mac the darwin sample builds; the NixOS one would need a Linux builder.
        aarch64-darwin = import ./checks.nix {
          inherit nixpkgs samples;
          pkgs = nixpkgs.legacyPackages.aarch64-darwin;
          linux = false;
        };
      };
    };
}
