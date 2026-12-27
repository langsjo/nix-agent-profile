{
  lib,
  buildGoModule,
  bash,
  nix,
}:

buildGoModule {
  name = "nix-agent-profile";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      (lib.fileset.fileFilter (file: file.hasExt "go") ./.)
    ];
  };

  vendorHash = null;

  # A static binary is not affected by library paths that a dev shell sets.
  env.CGO_ENABLED = 0;

  ldflags = [
    "-s"
    "-w"
    "-X main.fallbackNix=${lib.getExe nix}"
    "-X main.bash=${bash}/bin/bash"
  ];

  preCheck = ''
    unformatted="$(gofmt -l .)"
    if [ -n "$unformatted" ]; then
      echo "not formatted with gofmt: $unformatted" >&2
      exit 1
    fi
    go vet ./...
  '';

  meta = {
    description = "Per-thread Nix profiles and dev shells for agents";
    mainProgram = "nix-agent-profile";
    platforms = lib.platforms.linux;
  };
}
