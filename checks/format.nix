{ self, pkgs }:
pkgs.runCommand "nix-agent-profile-format-check"
  {
    nativeBuildInputs = [ pkgs.nixfmt ];
    src = self;
  }
  ''
    mapfile -d "" nix_files < <(find "$src" -type f -name '*.nix' -print0)
    (( ''${#nix_files[@]} > 0 )) || { echo "no .nix files found" >&2; exit 1; }

    nixfmt --check "''${nix_files[@]}"

    touch "$out"
  ''
