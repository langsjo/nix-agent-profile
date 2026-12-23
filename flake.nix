{
  description = "Per-thread ephemeral Nix profiles for coding agents";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (
        _system: pkgs: rec {
          nix-agent-profile = pkgs.callPackage ./packages/nix-agent-profile { };
          default = nix-agent-profile;
        }
      );

      # Paths rather than imported functions, so that the module system
      # deduplicates the module when it is imported more than once.
      nixosModules = {
        default = ./nixosModules/default.nix;
        nix-agent-profile = ./nixosModules/default.nix;
      };

      checks = forAllSystems (
        system: pkgs:
        import ./checks {
          inherit
            self
            nixpkgs
            pkgs
            system
            ;
        }
      );

      formatter = forAllSystems (_system: pkgs: pkgs.nixfmt-tree);
    };
}
