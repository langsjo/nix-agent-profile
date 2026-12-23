{ self, pkgs }:
pkgs.runCommand "nix-agent-profile-format-check"
  {
    nativeBuildInputs = [
      pkgs.nixfmt
      pkgs.shellcheck-minimal
    ];
    src = self;
  }
  ''
    mapfile -d "" nix_files < <(find "$src" -type f -name '*.nix' -print0)
    mapfile -d "" shell_files < <(find "$src" -type f -name '*.sh' -print0)
    (( ''${#nix_files[@]} > 0 )) || { echo "no .nix files found" >&2; exit 1; }
    (( ''${#shell_files[@]} > 0 )) || { echo "no .sh files found" >&2; exit 1; }

    nixfmt --check "''${nix_files[@]}"
    # Scripts wrapped by Nix may have no shebang, so the dialect is explicit.
    # SC2239 rejects the @placeholder@ in the shebang of a template.
    shellcheck --shell=bash --exclude=SC2239 "''${shell_files[@]}"

    touch "$out"
  ''
