{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config.services.nix-agent-profile;

  hookScript = import ../lib/mkHook.nix {
    inherit pkgs lib;
    inherit (cfg) baseDir threadIdCommand;
  };

  # A process keeps its environment until it restarts. A fixed path that leads to
  # the current hook lets running services pick up a different hook.
  hookEtcName = "nix-agent-profile/env.sh";
  hookPath = "/etc/${hookEtcName}";

  # The path is interpolated into PATH, a tmpfiles rule and a shell script, so
  # characters special to any of them are rejected.
  baseDirType =
    types.addCheck types.str (
      path:
      builtins.match "(/[A-Za-z0-9._+@-]+)+" path != null
      && lib.all (part: part != "." && part != "..") (lib.splitString "/" path)
    )
    // {
      description = "absolute path other than / without trailing slash, whitespace or special characters";
    };

  # types.package also accepts store path strings and passes those without
  # context to builtins.storePath, which pure evaluation forbids. The check
  # leaves all strings to the path type.
  threadIdCommandType =
    types.either (types.addCheck types.package lib.isDerivation) (
      types.addCheck types.path (path: builtins.match "/([^\n]*[^/\n])" (toString path) != null)
    )
    // {
      description = "package or absolute path other than / without trailing slash or newlines";
    };

  defaultThreadIdCommand = pkgs.writeShellScript "nix-agent-profile-thread-id" ''
    printf '%s\n' "''${T3CODE_THREAD_ID:-}"
  '';

  # Returns null unless the input is an integer followed by m, h or d.
  durationToMinutes =
    duration:
    let
      parts = builtins.match "([0-9]+)([mhd])" duration;
      minutesPerUnit = {
        m = 1;
        h = 60;
        d = 1440;
      };
    in
    if parts == null then
      null
    else
      lib.toIntBase10 (builtins.elemAt parts 0) * minutesPerUnit.${builtins.elemAt parts 1};

  durationType =
    types.addCheck types.str (
      duration:
      let
        minutes = durationToMinutes duration;
      in
      minutes != null && minutes > 0
    )
    // {
      description = "positive duration such as 30m, 12h or 3d";
    };

  maxIdleMinutes = durationToMinutes cfg.maxIdleAge;

  cleanupScript = pkgs.writeShellScript "nix-agent-profile-cleanup" ''
    set -euo pipefail

    # find -execdir refuses to run when PATH has relative entries.
    export PATH=${pkgs.coreutils}/bin

    base_dir="''${1:-${cfg.baseDir}}"
    if [[ ! -d "$base_dir" || -L "$base_dir" ]]; then
      exit 0
    fi

    status=0

    # Users own their UID directory and can swap it for a symlink at any time.
    # -execdir runs rm from the parent directory find has already opened, so a
    # swap cannot redirect the deletion to another location.
    ${pkgs.findutils}/bin/find "$base_dir" -ignore_readdir_race \
      -mindepth 2 -maxdepth 2 -type d -mmin "+${toString maxIdleMinutes}" \
      -execdir ${pkgs.coreutils}/bin/rm -rf --one-file-system -- {} + || status=$?

    # rmdir leaves a directory alone if a profile is created in it meanwhile.
    while IFS= read -r -d "" uid_dir; do
      if [[ ! -L "$uid_dir" && -d "$uid_dir" ]]; then
        ${pkgs.coreutils}/bin/rmdir --ignore-fail-on-non-empty -- "$uid_dir" 2>/dev/null || true
      fi
    done < <(
      ${pkgs.findutils}/bin/find "$base_dir" -ignore_readdir_race \
        -mindepth 1 -maxdepth 1 -type d -empty -print0
    )

    exit "$status"
  '';

  serviceAssertions =
    name:
    let
      svc = config.systemd.services.${name} or null;
      # Injecting the environment creates the unit's attribute, so its existence
      # alone does not show that the service is defined elsewhere.
      serviceDefined =
        svc != null
        && (
          (svc.serviceConfig or { }) != { }
          || (svc.script or "") != ""
          || (svc.unitConfig or { }) != { }
          || (svc.description or "") != ""
          || (svc.wantedBy or [ ]) != [ ]
          || (svc.requiredBy or [ ]) != [ ]
        );
      env = if svc != null then (svc.environment or { }) else { };
    in
    [
      {
        assertion = serviceDefined;
        message = ''
          services.nix-agent-profile.services contains "${name}", but systemd.services."${name}" is not defined. Use the unit name without the .service suffix. If the unit comes only from systemd.packages, set a NixOS service attribute such as description or wantedBy on systemd.services."${name}".
        '';
      }
      {
        assertion = !serviceDefined || ((env.SHELL or null) != null && env.SHELL != "");
        message = ''
          systemd.services."${name}".environment.SHELL must be set for services.nix-agent-profile. Merge config.services.nix-agent-profile.serviceEnvironment into the service's environment or enable injectIntoServices.
        '';
      }
      {
        assertion = !serviceDefined || ((env.BASH_ENV or null) == hookPath);
        message = ''
          systemd.services."${name}".environment.BASH_ENV must be the nix-agent-profile hook. Merge config.services.nix-agent-profile.serviceEnvironment into the service's environment or enable injectIntoServices.
        '';
      }
    ];
in
{
  options.services.nix-agent-profile = {
    enable = lib.mkEnableOption "per-thread ephemeral Nix profiles for coding agents";

    installPackage = mkOption {
      type = types.bool;
      default = true;
      description = "Whether to add {option}`services.nix-agent-profile.package` to the system packages.";
    };

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ../packages/nix-agent-profile { };
      defaultText = lib.literalExpression "pkgs.callPackage ../packages/nix-agent-profile { }";
      description = "The nix-agent-profile package to use.";
    };

    services = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "t3" ];
      description = ''
        Names of the systemd services that run agents, without the `.service`
        suffix. Units supplied only via `systemd.packages` must declare at least
        one NixOS attribute (such as `description` or `wantedBy`) under
        `systemd.services.<name>` so existence checks can recognize them.
      '';
    };

    injectIntoServices = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to set `SHELL` and `BASH_ENV` in the environment of every
        service in {option}`services.nix-agent-profile.services`. When disabled,
        merge {option}`services.nix-agent-profile.serviceEnvironment` into those
        services yourself.
      '';
    };

    serviceEnvironment = mkOption {
      type = types.attrsOf types.str;
      readOnly = true;
      default = {
        SHELL = "${pkgs.bashInteractive}/bin/bash";
        BASH_ENV = hookPath;
      };
      defaultText = lib.literalExpression ''
        {
          SHELL = "''${pkgs.bashInteractive}/bin/bash";
          BASH_ENV = "/etc/nix-agent-profile/env.sh";
        }
      '';
      description = "Environment variables that activate the thread profile hook in a service.";
    };

    baseDir = mkOption {
      type = baseDirType;
      default = "/run/nix-agent-profile";
      description = ''
        Directory that holds the thread profiles, laid out as
        `<uid>/<thread hash>/profile`. It is made world-writable with the sticky
        bit, and idle directories two levels below it are deleted, so it must
        not be used for anything else.
      '';
    };

    threadIdCommand = mkOption {
      type = threadIdCommandType;
      default = defaultThreadIdCommand;
      defaultText = lib.literalExpression ''
        pkgs.writeShellScript "nix-agent-profile-thread-id" '''
          printf '%s\n' "'''''${T3CODE_THREAD_ID:-}"
        '''
      '';
      description = ''
        Command that prints the ID of the current thread to stdout. Either a
        package with `meta.mainProgram`, a derivation whose output is a single
        executable file, or an absolute path to an executable.

        The command runs without arguments each time a bash shell starts in a
        configured service, with that shell's environment except `BASH_ENV`. If
        it fails or prints nothing, no thread profile is activated. Its stderr
        is discarded.
      '';
    };

    maxIdleAge = mkOption {
      type = durationType;
      default = "3d";
      example = "12h";
      description = ''
        How long a thread may be idle before its profile is deleted, as a
        positive integer followed by `m`, `h` or `d`. Starting a bash shell in
        the thread counts as activity.
      '';
    };

    cleanupSchedule = mkOption {
      type = types.str;
      default = "00/8:00";
      description = "When to delete idle profiles, in {manpage}`systemd.time(7)` calendar format.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = lib.concatMap serviceAssertions cfg.services;

    environment.systemPackages = lib.mkIf cfg.installPackage [ cfg.package ];
    environment.etc.${hookEtcName}.source = hookScript;

    # /etc/profile runs in any POSIX login shell and resets PATH after BASH_ENV
    # may already have been applied; interactive bash login shells do not read
    # BASH_ENV at all.
    programs.bash.loginShellInit = lib.mkAfter ''
      if [ -n "''${BASH_VERSION:-}" ] && [ "''${BASH_ENV:-}" = "${hookPath}" ] && [ -r "''${BASH_ENV}" ]; then
        . "''${BASH_ENV}"
      fi
    '';

    systemd = {
      tmpfiles.rules = [ "d ${cfg.baseDir} 1777 root root -" ];

      services = lib.mkMerge [
        {
          nix-agent-profile-cleanup = {
            description = "Delete idle nix-agent-profile thread profiles";
            serviceConfig = {
              Type = "oneshot";
              User = "root";
              ExecStart = "${cleanupScript}";
            };
          };
        }
        (lib.mkIf cfg.injectIntoServices (
          lib.genAttrs cfg.services (_: {
            environment = cfg.serviceEnvironment;
          })
        ))
      ];

      timers.nix-agent-profile-cleanup = {
        description = "Delete idle nix-agent-profile thread profiles";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.cleanupSchedule;
          Persistent = true;
        };
      };
    };
  };
}
