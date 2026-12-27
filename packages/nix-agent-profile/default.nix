{
  lib,
  stdenvNoCC,
  replaceVars,
  bash,
  coreutils,
  nix,
  shellcheck-minimal,
  util-linux,
}:

stdenvNoCC.mkDerivation {
  name = "nix-agent-profile";

  src = replaceVars ./nix-agent-profile.sh {
    inherit bash nix;
    chmod = lib.getExe' coreutils "chmod";
    dirname = lib.getExe' coreutils "dirname";
    ln = lib.getExe' coreutils "ln";
    mkdir = lib.getExe' coreutils "mkdir";
    mktemp = lib.getExe' coreutils "mktemp";
    mv = lib.getExe' coreutils "mv";
    readlink = lib.getExe' coreutils "readlink";
    rm = lib.getExe' coreutils "rm";
    flock = lib.getExe' util-linux "flock";
  };

  dontUnpack = true;
  strictDeps = true;

  doCheck = true;
  nativeCheckInputs = [ shellcheck-minimal ];
  checkPhase = ''
    runHook preCheck
    shellcheck "$src"
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 "$src" "$out/bin/nix-agent-profile"
    runHook postInstall
  '';

  meta = {
    description = "Wrapper around nix profile for per-thread agent profiles";
    mainProgram = "nix-agent-profile";
    platforms = lib.platforms.linux;
  };
}
