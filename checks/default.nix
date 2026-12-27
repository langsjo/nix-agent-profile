{
  self,
  nixpkgs,
  pkgs,
  system,
}:
{
  hook = import ./hook.nix { inherit pkgs; };
  cli = import ./cli.nix {
    inherit pkgs system;
    package = self.packages.${system}.nix-agent-profile;
  };
  develop = import ./develop.nix {
    inherit pkgs system;
    package = self.packages.${system}.nix-agent-profile;
  };
  module = import ./module.nix {
    inherit nixpkgs pkgs;
    module = self.nixosModules.default;
  };
  format = import ./format.nix { inherit self pkgs; };
}
