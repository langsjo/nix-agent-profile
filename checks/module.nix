{
  nixpkgs,
  pkgs,
  module,
}:
let
  inherit (pkgs) lib;

  evalConfig =
    extraModule:
    (import "${nixpkgs}/nixos/lib/eval-config.nix" {
      system = null;
      modules = [
        module
        {
          nixpkgs.pkgs = pkgs;
          fileSystems."/" = {
            device = "/dev/null";
            fsType = "tmpfs";
          };
          boot.loader.grub.enable = false;
          system.stateVersion = "25.05";
        }
        extraModule
      ];
    }).config;

  # Evaluates the module with a declared `my-agent` service.
  evalAgent =
    settings: extraModule:
    evalConfig {
      imports = [ extraModule ];
      systemd.services.my-agent.script = "true";
      services.nix-agent-profile = {
        enable = true;
        services = [ "my-agent" ];
      }
      // settings;
    };

  failedAssertions = config: lib.filter (entry: !entry.assertion) config.assertions;
  passes = config: failedAssertions config == [ ];
  hasPackage =
    config: lib.any (p: lib.getName p == "nix-agent-profile") config.environment.systemPackages;
  hookPath = "/etc/nix-agent-profile/env.sh";
  hookOf = config: "${config.environment.etc."nix-agent-profile/env.sh".source}";
  isHook =
    path: lib.hasPrefix "${builtins.storeDir}/" path && lib.hasSuffix "-nix-agent-profile-env.sh" path;
  acceptsMaxIdleAge =
    maxIdleAge:
    (builtins.tryEval (
      builtins.deepSeq (evalAgent { inherit maxIdleAge; } { }).services.nix-agent-profile.maxIdleAge true
    )).success;
  acceptsBaseDir =
    baseDir:
    (builtins.tryEval (
      builtins.deepSeq (evalAgent { inherit baseDir; } { }).services.nix-agent-profile.baseDir true
    )).success;
  # seq rather than deepSeq, which would recurse through a derivation's attributes.
  acceptsThreadIdSettings =
    settings:
    (builtins.tryEval (
      builtins.seq (evalAgent settings { }).services.nix-agent-profile.threadIdCommand true
    )).success;
  acceptsThreadIdCommand = threadIdCommand: acceptsThreadIdSettings { inherit threadIdCommand; };
  acceptsReadOnlyOverride =
    (builtins.tryEval (
      builtins.deepSeq
        (evalAgent {
          serviceEnvironment = {
            SHELL = "/bin/sh";
          };
        } { }).services.nix-agent-profile.serviceEnvironment
        true
    )).success;
  packageProvidedService = evalConfig {
    systemd.services.pkg-agent.wantedBy = [ "multi-user.target" ];
    services.nix-agent-profile = {
      enable = true;
      services = [ "pkg-agent" ];
    };
  };

  default = evalAgent { } { };
  defaultEnvironment = default.systemd.services.my-agent.environment;
  cleanupService = default.systemd.services.nix-agent-profile-cleanup;
  cleanupTimer = default.systemd.timers.nix-agent-profile-cleanup;

  disabled = evalConfig { };
  manual = evalAgent { injectIntoServices = false; } (
    { config, ... }:
    {
      systemd.services.my-agent.environment = config.services.nix-agent-profile.serviceEnvironment;
    }
  );
  unwired = evalAgent { injectIntoServices = false; } { };
  missingService =
    injectIntoServices:
    evalAgent {
      inherit injectIntoServices;
      services = [ "does-not-exist" ];
    } { };

  evalChecks = {
    "disabled: assertions pass" = passes disabled;
    "disabled: package is not installed" = !hasPackage disabled;
    "disabled: no cleanup units" =
      !(disabled.systemd.services ? nix-agent-profile-cleanup)
      && !(disabled.systemd.timers ? nix-agent-profile-cleanup);

    "default: assertions pass" = passes default;
    "default: SHELL is bashInteractive" =
      defaultEnvironment.SHELL or null == "${pkgs.bashInteractive}/bin/bash";
    "default: BASH_ENV is the hook in /etc" = defaultEnvironment.BASH_ENV or null == hookPath;
    "default: the hook in /etc is a store file" = isHook (hookOf default);
    "default: unit does not depend on the hook" =
      (evalAgent { baseDir = "/run/other"; } { }).systemd.services.my-agent.environment
      == defaultEnvironment;
    "disabled: no hook in /etc" = !(disabled.environment.etc ? "nix-agent-profile/env.sh");
    "default: package is installed" = hasPackage default;
    "default: tmpfiles rule" =
      lib.elem "d /run/nix-agent-profile 1777 root root -" default.systemd.tmpfiles.rules;
    "default: login shells source BASH_ENV" =
      lib.hasInfix "BASH_ENV" default.programs.bash.loginShellInit;
    "default: interactive shells are untouched" =
      !lib.hasInfix "BASH_ENV" default.programs.bash.interactiveShellInit
      && !lib.hasInfix "nix-agent-profile" default.programs.bash.interactiveShellInit;
    "default: cleanup service is a root oneshot" =
      cleanupService.serviceConfig.Type == "oneshot" && cleanupService.serviceConfig.User == "root";
    "default: cleanup timer" =
      lib.toList cleanupTimer.timerConfig.OnCalendar == [ "00/8:00" ]
      && cleanupTimer.timerConfig.Persistent == true
      && lib.elem "timers.target" cleanupTimer.wantedBy;

    "manual: assertions pass" = passes manual;
    "manual: environment is wired" =
      manual.systemd.services.my-agent.environment.SHELL == defaultEnvironment.SHELL
      && manual.systemd.services.my-agent.environment.BASH_ENV == hookPath
      && isHook (hookOf manual);

    "unwired: assertions fail" = !passes unwired;
    "missing service: assertions fail with injection" =
      builtins.length (failedAssertions (missingService true)) == 1;
    "missing service: assertions fail without injection" =
      builtins.length (failedAssertions (missingService false)) == 1;

    "installPackage = false: package is not installed" =
      !hasPackage (evalAgent { installPackage = false; } { });
    "package-provided service with wantedBy: assertions pass" = passes packageProvidedService;
    "serviceEnvironment is read-only" = !acceptsReadOnlyOverride;

    "threadIdCommand default is accepted" = acceptsThreadIdSettings { };
    "threadIdCommand writeShellScript is accepted" = acceptsThreadIdCommand scriptCommand;
    "threadIdCommand writeShellApplication is accepted" = acceptsThreadIdCommand applicationCommand;
    "threadIdCommand Nix path is accepted" = acceptsThreadIdCommand ./module.nix;
    "threadIdCommand store path string is accepted" = acceptsThreadIdCommand "${scriptCommand}";
    "threadIdCommand contextless store path string evaluates in pure mode" = isHook (
      customHook (builtins.unsafeDiscardStringContext "${scriptCommand}")
    );
    "threadIdCommand absolute path string is accepted" =
      acceptsThreadIdCommand "/run/current-system/sw/bin/pwd";
  }
  // lib.listToAttrs (
    map (age: lib.nameValuePair "maxIdleAge ${age} is rejected" (!acceptsMaxIdleAge age)) [
      "3w"
      "abc"
      "0d"
      "-1h"
      ""
      "3"
      "3d; true"
    ]
    # Guards against rejecting everything for an unrelated reason.
    ++ map (age: lib.nameValuePair "maxIdleAge ${age} is accepted" (acceptsMaxIdleAge age)) [
      "3d"
      "12h"
    ]
    ++ map (dir: lib.nameValuePair "baseDir ${dir} is rejected" (!acceptsBaseDir dir)) [
      "relative"
      "/"
      "/run/foo/"
      "/run/foo:bar"
      "/run/../etc"
    ]
    ++
      map
        (
          command:
          lib.nameValuePair "threadIdCommand ${builtins.toJSON command} is rejected" (
            !acceptsThreadIdCommand command
          )
        )
        [
          ""
          "relative/cmd"
          "/"
          "/dir/"
          "echo hi"
          "/foo\nbar"
        ]
  );
  failedEvalChecks = lib.attrNames (lib.filterAttrs (_name: ok: !ok) evalChecks);

  # The hook embeds the base directory, so the login shell test needs a
  # writable one that is known at evaluation time.
  loginBaseDir = "/tmp/nix-agent-profile-module-check";
  login = evalAgent { baseDir = loginBaseDir; } { };
  loginEnvironment = login.services.nix-agent-profile.serviceEnvironment;

  scriptCommand = pkgs.writeShellScript "script-thread-id" ''
    printf 'script:%s\n' "$CUSTOM_ID"
  '';
  applicationCommand = pkgs.writeShellApplication {
    name = "application-thread-id";
    text = ''
      printf 'application:%s\n' "$CUSTOM_ID"
    '';
  };
  customHook =
    threadIdCommand:
    hookOf (
      evalAgent {
        baseDir = loginBaseDir;
        inherit threadIdCommand;
      } { }
    );

  # Runs a command with a UNIX socket on stdin to exercise bash's rshd mode.
  socketStdinRunner = pkgs.writeText "socket-stdin.c" ''
    #include <stdio.h>
    #include <sys/socket.h>
    #include <unistd.h>

    int main(int argc, char **argv) {
      int sv[2];
      if (argc < 2 || socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        return 1;
      }
      if (dup2(sv[0], STDIN_FILENO) < 0) {
        return 1;
      }
      close(sv[0]);
      close(sv[1]);
      execv(argv[1], argv + 1);
      perror("execv");
      return 127;
    }
  '';
in
pkgs.runCommandCC "nix-agent-profile-module-check"
  {
    nativeBuildInputs = [
      pkgs.dash
      pkgs.shellcheck-minimal
    ];
    failedEvalChecks = lib.concatLines failedEvalChecks;
    cleanup = cleanupService.serviceConfig.ExecStart;
    loginProfile = login.environment.etc.profile.source;
    defaultThreadIdCommand = default.services.nix-agent-profile.threadIdCommand;
  }
  ''
    fail() {
      echo "FAIL: $*" >&2
      exit 1
    }
    section() { echo "== $*"; }

    if [[ -n "$failedEvalChecks" ]]; then
      fail "module evaluation:"$'\n'"$failedEvalChecks"
    fi

    section "cleanup script shellcheck"
    shellcheck "$cleanup"

    section "default thread ID command"
    [[ "$defaultThreadIdCommand" == ${builtins.storeDir}/* ]] \
      || fail "$defaultThreadIdCommand is not a store path"
    [[ -f "$defaultThreadIdCommand" && -x "$defaultThreadIdCommand" ]] \
      || fail "$defaultThreadIdCommand is not an executable file"
    shellcheck "$defaultThreadIdCommand"
    [[ "$(T3CODE_THREAD_ID=thread-1 "$defaultThreadIdCommand")" == thread-1 ]] \
      || fail "the default command does not print T3CODE_THREAD_ID"
    [[ -z "$(env -u T3CODE_THREAD_ID "$defaultThreadIdCommand")" ]] \
      || fail "the default command prints an ID without T3CODE_THREAD_ID"

    section "custom thread ID commands"
    # check_custom EXPECTED_ID HOOK
    check_custom() {
      local id_hash custom_profile
      id_hash="$(printf '%s' "$1" | sha256sum | cut -c1-32)"
      custom_profile="${loginBaseDir}/$(id -u)/$id_hash/profile"
      env -i PATH=/orig/bin CUSTOM_ID=thread-1 SHELL=${loginEnvironment.SHELL} BASH_ENV="$2" \
        ${loginEnvironment.SHELL} -c 'printf "%s\n" "$NIX_AGENT_PROFILE_PATH" "$PATH"' >"$TMPDIR/custom"
      printf '%s\n' "$custom_profile" "''${custom_profile%/profile}/devshell/bin:$custom_profile/bin:/orig/bin" \
        | diff - "$TMPDIR/custom" || fail "wrong environment for thread ID '$1'"
    }
    check_custom script:thread-1 ${customHook scriptCommand}
    check_custom application:thread-1 ${customHook applicationCommand}

    section "login shell with the generated /etc/profile"
    mkdir -p "$TMPDIR/home"
    # The sandbox's /etc is read-only; ~/.bash_profile runs at the same point.
    # The hook's path in /etc is replaced with one that the test can create.
    hook="$TMPDIR/env.sh"
    ln -s ${hookOf login} "$hook"
    grep -qF ${hookPath} "$loginProfile" || fail "/etc/profile does not use ${hookPath}"
    sed "s|${hookPath}|$hook|g" "$loginProfile" >"$TMPDIR/profile"
    loginProfile="$TMPDIR/profile"
    echo ". $loginProfile" >"$TMPDIR/home/.bash_profile"
    hash="$(printf '%s' thread-1 | sha256sum | cut -c1-32)"
    profile="${loginBaseDir}/$(id -u)/$hash/profile"
    # Interactive login shells do not read BASH_ENV, so -lic only works if
    # loginShellInit sources the hook.
    for mode in -lc -lic; do
      env -i HOME="$TMPDIR/home" USER=builder PATH="$PATH" T3CODE_THREAD_ID=thread-1 \
        BASH_ENV="$hook" SHELL=${loginEnvironment.SHELL} \
        ${loginEnvironment.SHELL} "$mode" 'printf "%s\n" "$NIX_AGENT_PROFILE_PATH" "$PATH"' \
        >"$TMPDIR/login"
      { read -r login_profile; read -r login_path; } <"$TMPDIR/login"
      [[ "$login_profile" == "$profile" ]] || fail "bash $mode: profile is '$login_profile'"
      [[ "$login_path" == "''${profile%/profile}/devshell/bin:$profile/bin:"* ]] || fail "bash $mode: PATH is '$login_path'"
      [[ "$login_path" == *:/run/current-system/sw/bin* ]] \
        || fail "bash $mode: /etc/profile did not set PATH: '$login_path'"
      [[ "$(tr ':' '\n' <<<"$login_path" | grep -cxF "$profile/bin")" == 1 ]] \
        || fail "bash $mode: duplicate PATH entries: '$login_path'"
    done

    section "POSIX non-bash login shell and unrelated BASH_ENV"
    env -i HOME="$TMPDIR/home" USER=builder PATH="$PATH" T3CODE_THREAD_ID=thread-1 \
      BASH_ENV="$hook" \
      dash -lc ". '$loginProfile'" || fail "dash -l failed on /etc/profile with BASH_ENV set"

    unrelated_env="$TMPDIR/unrelated-bash-env.sh"
    echo 'export UNRELATED_RAN=1' >"$unrelated_env"
    unrelated_out="$(
      env -i HOME="$TMPDIR/home" USER=builder PATH="$PATH" T3CODE_THREAD_ID=thread-1 \
        BASH_ENV="$unrelated_env" SHELL=${loginEnvironment.SHELL} \
        ${loginEnvironment.SHELL} -lic 'printf "%s" "''${UNRELATED_RAN:-}"'
    )"
    [[ -z "$unrelated_out" ]] || fail "loginShellInit sourced an unrelated BASH_ENV file"

    section "socket stdin under systemd service environment"
    $CC -o "$TMPDIR/socket-stdin" ${socketStdinRunner}
    # Under bash's rshd heuristic (socket stdin, SHLVL < 2), bash -c reads
    # ~/.bashrc instead of BASH_ENV; on NixOS /etc/bashrc sources /etc/profile
    # when __ETC_PROFILE_DONE is unset, which runs the loginShellInit bridge.
    echo ". $loginProfile" >"$TMPDIR/home/.bashrc"
    env -i HOME="$TMPDIR/home" USER=builder PATH="$PATH" T3CODE_THREAD_ID=thread-1 \
      BASH_ENV="$hook" SHELL=${loginEnvironment.SHELL} \
      "$TMPDIR/socket-stdin" ${loginEnvironment.SHELL} -c \
      'printf "%s\n" "$NIX_AGENT_PROFILE_PATH" "$PATH"' >"$TMPDIR/socket-out"
    { read -r sock_profile; read -r sock_path; } <"$TMPDIR/socket-out"
    [[ "$sock_profile" == "$profile" ]] || fail "socket stdin: profile is '$sock_profile'"
    [[ "$sock_path" == "''${profile%/profile}/devshell/bin:$profile/bin:"* ]] || fail "socket stdin: PATH is '$sock_path'"

    section "cleanup"
    base="$TMPDIR/base"
    external="$TMPDIR/external"
    mkdir -m 1777 "$base"
    mkdir -p "$external/child/grandchild"
    touch "$external/file" "$external/child/file"

    make_thread() {
      mkdir -p "$1/profile-1-link/bin" "$1/nested/deep"
      touch "$1/.lock" "$1/nested/deep/file"
      ln -s "$external" "$1/profile"
      ln -s "$external/file" "$1/nested/link"
    }
    snapshot() { find "$1" -printf '%P %y %l %T@\n' | sort; }

    # 1000 holds a stale and a fresh thread, 1001 only a stale one, and 1002 a
    # thread that is idle but still within maxIdleAge.
    make_thread "$base/1000/stale"
    make_thread "$base/1000/fresh"
    make_thread "$base/1001/stale"
    make_thread "$base/1002/recent"
    ln -s "$external" "$base/link"
    ln -s "$external" "$base/1000/link"

    find "$external" -exec touch -h -d "10 days ago" {} +
    find "$base/1000/fresh" "$base/1002/recent" -mindepth 1 -exec touch -h -d "10 days ago" {} +
    touch -d "2 days ago" "$base/1002/recent"
    touch -h -d "10 days ago" "$base/link" "$base/1000/link"
    touch -d "4 days ago" "$base/1000/stale" "$base/1001/stale" "$base/1000" "$base/1001" "$base/1002"
    touch -d "10 days ago" "$base"

    snapshot "$external" >"$TMPDIR/external.before"
    snapshot "$base/1000/fresh" >"$TMPDIR/fresh.before"
    snapshot "$base/1002/recent" >"$TMPDIR/recent.before"

    "$cleanup" "$base" || fail "cleanup exited with status $?"

    [[ ! -e "$base/1000/stale" ]] || fail "stale thread directory was kept"
    [[ ! -e "$base/1001" ]] || fail "empty uid directory was kept"
    [[ -d "$base" ]] || fail "base directory was deleted"
    [[ -d "$base/1000" ]] || fail "non-empty uid directory was deleted"
    [[ -d "$base/1000/fresh" ]] || fail "fresh thread directory was deleted"
    [[ -d "$base/1002/recent" ]] || fail "recent thread directory was deleted"
    snapshot "$base/1000/fresh" | diff "$TMPDIR/fresh.before" - \
      || fail "fresh thread directory was modified"
    snapshot "$base/1002/recent" | diff "$TMPDIR/recent.before" - \
      || fail "recent thread directory was modified"
    snapshot "$external" | diff "$TMPDIR/external.before" - \
      || fail "cleanup followed a symlink"

    section "repeated cleanup"
    "$cleanup" "$base"
    snapshot "$base/1000/fresh" | diff "$TMPDIR/fresh.before" - \
      || fail "repeated cleanup modified a fresh thread directory"

    touch "$out"
  ''
