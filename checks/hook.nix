{ pkgs }:
let
  inherit (pkgs) lib;

  # The hook embeds its base directory at evaluation time, so the test needs a
  # fixed path. /tmp is private to the build sandbox.
  baseDir = "/tmp/nix-agent-profile-hook-check";

  # Exists only while the check runs, unlike the store paths of the other commands.
  # The space also exercises shell quoting of the command path.
  runtimeCommand = "/tmp/nix-agent-profile hook command";

  mkHook =
    threadIdCommand:
    import ../lib/mkHook.nix {
      inherit
        pkgs
        lib
        baseDir
        threadIdCommand
        ;
    };

  threadIdCommands = {
    default = pkgs.writeShellScript "test-default-tid" ''
      printf '%s\n' "''${T3CODE_THREAD_ID:-}"
    '';
    # A directory whose executable is only known through meta.mainProgram.
    priority = pkgs.writeShellApplication {
      name = "test-priority-tid";
      text = ''
        printf '%s\n' "''${PRIMARY_TID:-''${SECONDARY_TID:-}}"
      '';
    };
    workdir = pkgs.writeShellScript "test-workdir-tid" ''
      printf '%s\n' "$PWD"
    '';
    multiline = pkgs.writeShellScript "test-multiline-tid" ''
      printf 'line1\nline2\n'
    '';
    trailingNewlines = pkgs.writeShellScript "test-trailing-newlines-tid" ''
      printf 'abc\n\n\n'
    '';
    onlyNewlines = pkgs.writeShellScript "test-only-newlines-tid" ''
      printf '\n\n'
    '';
    storeString = "${pkgs.writeShellScript "test-store-string-tid" ''
      printf 'store-string\n'
    ''}";
    runtimeString = runtimeCommand;
    bashEnvProbe = pkgs.writeShellScript "test-bash-env-tid" ''
      if [[ -z "''${BASH_ENV+x}" ]]; then
        printf 'bash-env-unset\n'
      else
        printf 'bash-env-set\n'
      fi
    '';
    failing = pkgs.writeShellScript "test-failing-tid" ''
      printf 'partial-id\n'
      printf 'failure noise\n' >&2
      exit 1
    '';
    noisy = pkgs.writeShellScript "test-noisy-tid" ''
      printf 'noise before\n' >&2
      printf 'noisy-thread\n'
      printf 'noise after\n' >&2
    '';
    stdinReader = pkgs.writeShellScript "test-stdin-tid" ''
      printf 'stdin:%s\n' "$(${pkgs.coreutils}/bin/cat)"
    '';
    missing = "/nonexistent/nix-agent-profile-missing-cmd";
  };
  hooks = lib.mapAttrs (_name: mkHook) threadIdCommands;

  # A build has a single UID and cannot create foreign-owned directories below
  # the base directory. This library makes $FOREIGN_PATH look like one.
  foreignOwnerShim = pkgs.writeText "foreign-owner.c" ''
    #define _GNU_SOURCE
    #include <fcntl.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/stat.h>

    int stat(const char *restrict path, struct stat *restrict buf) {
      int rc = fstatat(AT_FDCWD, path, buf, 0);
      const char *foreign = getenv("FOREIGN_PATH");
      if (rc == 0 && foreign != NULL && strcmp(path, foreign) == 0)
        buf->st_uid++;
      return rc;
    }
  '';
in
pkgs.runCommandCC "nix-agent-profile-hook-check"
  {
    nativeBuildInputs = [ pkgs.shellcheck-minimal ];
  }
  ''
    declare -A hooks=(
      ${lib.concatStringsSep "\n  " (lib.mapAttrsToList (name: hook: "[${name}]=${hook}") hooks)}
    )
    hook="''${hooks[default]}"
    base=${baseDir}
    bash=${pkgs.bash}/bin/bash
    env=${pkgs.coreutils}/bin/env
    uid_dir="$base/$(id -u)"
    orig_path=/orig/a:/orig/b
    work="$TMPDIR/work"
    mkdir -p "$work"

    fail() {
      echo "FAIL: $*" >&2
      exit 1
    }
    section() { echo "== $*"; }
    assert_eq() {
      [[ "$2" == "$3" ]] || fail "$1: expected '$3', got '$2'"
    }
    hash_of() { printf '%s' "$1" | sha256sum | cut -c1-32; }

    reset_base() {
      rm -rf "$base"
      mkdir -m 1777 "$base"
    }

    # Commands report their exported environment on fd 3, which leaves stdout and
    # stderr free to detect any output from the hook itself.
    dump="$env -0 >&3"
    declare -gA seen=()

    # check_silent LABEL COMMAND...: runs COMMAND in an environment holding only
    # what COMMAND sets, requires exit 0 and no output, and loads the reported
    # environment into `seen`.
    check_silent() {
      local label="$1" rc=0 entry
      shift
      "$env" -i "$@" >"$work/out" 2>"$work/err" 3>"$work/env" || rc=$?
      [[ "$rc" == 0 ]] || fail "$label: exit status $rc: $(cat "$work/err")"
      [[ ! -s "$work/out" ]] || fail "$label: unexpected stdout: $(cat "$work/out")"
      [[ ! -s "$work/err" ]] || fail "$label: unexpected stderr: $(cat "$work/err")"
      seen=()
      while IFS= read -r -d "" entry; do
        seen["''${entry%%=*}"]="''${entry#*=}"
      done <"$work/env"
      [[ -s "$work/env" ]] || fail "$label: command did not run"
    }

    # strict LABEL VAR=VALUE...: runs one strict-mode shell with the hook active.
    strict() {
      local label="$1"
      shift
      check_silent "$label" BASH_ENV="$hook" "$@" "$bash" -e -u -o pipefail -c "$dump"
    }

    # with_command NAME LABEL ARG...: runs one strict-mode shell with the hook for
    # threadIdCommands.NAME active. ARGs are env options or VAR=VALUE.
    with_command() {
      local command_hook="''${hooks[$1]}" label="$2"
      shift 2
      check_silent "$label" "$@" BASH_ENV="$command_hook" PATH="$orig_path" \
        "$bash" -e -u -o pipefail -c "$dump"
    }

    # assert_active LABEL HASH [REST]: the profile is exported, and PATH is the
    # bin directories of the dev shell and the profile followed by REST.
    assert_active() {
      local label="$1" profile="$uid_dir/$2/profile" rest="''${3-$orig_path}"
      assert_eq "$label: NIX_AGENT_PROFILE_PATH" "''${seen[NIX_AGENT_PROFILE_PATH]-<unset>}" "$profile"
      assert_eq "$label: PATH" "''${seen[PATH]-<unset>}" "$uid_dir/$2/devshell/bin:$profile/bin''${rest:+:$rest}"
    }

    assert_inactive() {
      local label="$1"
      assert_eq "$label: NIX_AGENT_PROFILE_PATH" "''${seen[NIX_AGENT_PROFILE_PATH]-<unset>}" "<unset>"
      assert_eq "$label: PATH" "''${seen[PATH]-<unset>}" "''${2-$orig_path}"
    }

    # assert_front_once LABEL HASH: the thread's bin directories are the first PATH
    # entries and each occurs exactly once.
    assert_front_once() {
      local label="$1" thread="$uid_dir/$2" bin count
      [[ "''${seen[PATH]}:" == "$thread/devshell/bin:$thread/profile/bin:"* ]] \
        || fail "$label: thread directories are not first in PATH: ''${seen[PATH]}"
      for bin in "$thread/devshell/bin" "$thread/profile/bin"; do
        count="$(tr ':' '\n' <<<"''${seen[PATH]}" | grep -cxF -- "$bin")"
        assert_eq "$label: occurrences of $bin in PATH" "$count" 1
      done
    }

    tid=thread-1
    hash="$(hash_of "$tid")"
    reset_base

    # Runs first because every other case hangs if the hook recurses. The wrapper
    # stops a recursing hook at the second load.
    section "BASH_ENV recursion"
    loads="$work/bash-env-loads"
    recursion_env="$work/recursion-env.sh"
    cat >"$recursion_env" <<EOF
    echo load >>"$loads"
    mapfile -t _loads <"$loads"
    (( \''${#_loads[@]} == 1 )) || exit 1
    . "''${hooks[bashEnvProbe]}"
    EOF
    check_silent "bounded recursion" BASH_ENV="$recursion_env" PATH="$orig_path" \
      "$bash" -e -u -o pipefail -c "$dump"
    assert_eq "bounded recursion: BASH_ENV loads" "$(wc -l <"$loads")" 1
    assert_active "bounded recursion" "$(hash_of bash-env-unset)"
    with_command bashEnvProbe "BASH_ENV in the command"
    assert_active "BASH_ENV in the command" "$(hash_of bash-env-unset)"
    assert_eq "BASH_ENV in the calling shell" "''${seen[BASH_ENV]-<unset>}" "''${hooks[bashEnvProbe]}"

    rm -f "$loads"
    check_silent "readonly BASH_ENV does not run command" BASH_ENV="$recursion_env" PATH="$orig_path" \
      "$bash" -e -u -o pipefail -c "readonly BASH_ENV; . \"''${hooks[bashEnvProbe]}\"; $dump"
    assert_eq "readonly BASH_ENV: recursion wrapper loads" "$(wc -l <"$loads")" 1
    assert_active "readonly BASH_ENV: initial load kept" "$(hash_of bash-env-unset)"
    rm -f "$loads"
    check_silent "readonly BASH_ENV stays inactive when uninitialized" PATH="$orig_path" \
      "$bash" -e -u -o pipefail -c "BASH_ENV=\"$recursion_env\"; readonly BASH_ENV; . \"''${hooks[bashEnvProbe]}\"; $dump"
    [[ ! -e "$loads" ]] || fail "readonly BASH_ENV executed the thread ID command"
    assert_inactive "readonly BASH_ENV stays inactive when uninitialized"

    section "bash -c"
    check_silent "bash -c" BASH_ENV="$hook" PATH="$orig_path" T3CODE_THREAD_ID="$tid" \
      "$bash" -c "$dump"
    assert_active "bash -c" "$hash"

    section "strict mode"
    strict "strict" PATH="$orig_path" T3CODE_THREAD_ID="$tid"
    assert_active "strict" "$hash"
    strict "empty PATH" PATH= T3CODE_THREAD_ID="$tid"
    assert_active "empty PATH" "$hash" ""
    strict "unset PATH" T3CODE_THREAD_ID="$tid"
    assert_front_once "unset PATH" "$hash"

    section "unset and empty thread ID"
    strict "unset thread ID" PATH="$orig_path"
    assert_inactive "unset thread ID"
    strict "empty thread ID" PATH="$orig_path" T3CODE_THREAD_ID=
    assert_inactive "empty thread ID"
    strict "unset thread ID and PATH"
    assert_inactive "unset thread ID and PATH" "<unset>"

    section "special thread IDs"
    long_tid="thread:delegated-task:command%3Amcp%3A$(printf 'abcdef0123%.0s' {1..30})"
    (( ''${#long_tid} > 200 )) || fail "long thread ID is too short"
    special_tids=(
      'mcp:launch:abc:def'
      'thread%3A123%2F456'
      'thread with  spaces '
      '../../escape'
      '-n'
      "quote'\"\$(exit 9)\`exit 9\`\\n*"
      "$long_tid"
    )
    for special in "''${special_tids[@]}"; do
      strict "thread ID '$special'" PATH="$orig_path" T3CODE_THREAD_ID="$special"
      special_hash="$(hash_of "$special")"
      [[ "$special_hash" =~ ^[0-9a-f]{32}$ ]] || fail "bad reference hash '$special_hash'"
      assert_active "thread ID '$special'" "$special_hash"
    done

    section "writeShellApplication command"
    priority() {
      local label="$1" expected="$2"
      shift 2
      with_command priority "$label" "$@"
      assert_active "$label" "$(hash_of "$expected")"
    }
    priority "first variable wins" one PRIMARY_TID=one SECONDARY_TID=two
    priority "first variable unset" two SECONDARY_TID=two
    priority "first variable empty" two PRIMARY_TID= SECONDARY_TID=two
    priority "second variable empty" one PRIMARY_TID=one SECONDARY_TID=
    with_command priority "both variables empty" PRIMARY_TID= SECONDARY_TID=
    assert_inactive "both variables empty"

    section "working directory command"
    dir1="$work/project one"
    dir2="$work/project-two"
    mkdir -p "$dir1" "$dir2"
    dir1_hash="$(hash_of "$dir1")"
    dir2_hash="$(hash_of "$dir2")"
    [[ "$dir1_hash" != "$dir2_hash" ]] || fail "both directories have the same hash"
    with_command workdir "first directory" -C "$dir1"
    assert_active "first directory" "$dir1_hash"
    with_command workdir "second directory" -C "$dir2"
    assert_active "second directory" "$dir2_hash"

    workdir_env=(-C "$dir1" BASH_ENV="''${hooks[workdir]}" PATH="$orig_path")
    check_silent "directory changed in subshell" "''${workdir_env[@]}" \
      "$bash" -e -u -o pipefail -c "(cd '$dir2'; $bash -e -u -o pipefail -c '$dump')"
    assert_active "directory changed in subshell" "$dir2_hash"
    assert_eq "directory changed in subshell: cached ID" "''${seen[_NIX_AGENT_PROFILE_TID]-<unset>}" "$dir2"
    assert_eq "directory changed in subshell: cached hash" "''${seen[_NIX_AGENT_PROFILE_HASH]-<unset>}" "$dir2_hash"
    check_silent "directory unchanged after subshell" "''${workdir_env[@]}" \
      "$bash" -e -u -o pipefail -c "(cd '$dir2'; $bash -c :); $bash -e -u -o pipefail -c '$dump'"
    assert_active "directory unchanged after subshell" "$dir1_hash"

    section "command output"
    with_command multiline "multiline output"
    assert_active "multiline output" "$(hash_of $'line1\nline2')"
    assert_eq "multiline output: cached ID" "''${seen[_NIX_AGENT_PROFILE_TID]-<unset>}" $'line1\nline2'
    with_command trailingNewlines "trailing newlines"
    assert_active "trailing newlines" "$(hash_of abc)"
    with_command onlyNewlines "only newlines"
    assert_inactive "only newlines"

    section "absolute path strings"
    with_command storeString "store path string"
    assert_active "store path string" "$(hash_of store-string)"
    with_command runtimeString "runtime path before the command exists"
    assert_inactive "runtime path before the command exists"
    printf '%s\n' "#!$bash" "echo runtime-string" >${lib.escapeShellArg runtimeCommand}
    chmod +x ${lib.escapeShellArg runtimeCommand}
    with_command runtimeString "runtime path string"
    assert_active "runtime path string" "$(hash_of runtime-string)"

    section "command stdin"
    check_silent "command stdin" BASH_ENV="''${hooks[stdinReader]}" PATH="$orig_path" \
      "$bash" -e -u -o pipefail -c "IFS= read -r line; [[ \"\$line\" == input ]]; $dump" <<<input
    assert_active "command stdin" "$(hash_of stdin:)"

    section "failing and noisy commands"
    with_command failing "failing command"
    assert_inactive "failing command"
    with_command noisy "noisy command"
    assert_active "noisy command" "$(hash_of noisy-thread)"
    with_command missing "missing command"
    assert_inactive "missing command"

    section "nested shells"
    check_silent "three nested shells" BASH_ENV="$hook" PATH="$orig_path" T3CODE_THREAD_ID="$tid" \
      "$bash" -e -u -o pipefail -c "$bash -e -u -o pipefail -c '$bash -e -u -o pipefail -c \"$dump\"'"
    assert_active "three nested shells" "$hash"

    section "login shells"
    mkdir -p "$work/home-reset" "$work/home-prepend"
    # Equivalent of the module's programs.bash.loginShellInit.
    bridge='if [ -n "''${BASH_ENV:-}" ] && [ -r "$BASH_ENV" ]; then . "$BASH_ENV"; fi'
    printf '%s\n' 'export PATH=/system/bin' "$bridge" >"$work/home-reset/.bash_profile"
    printf '%s\n' 'export PATH="/system/bin:$PATH"' "$bridge" >"$work/home-prepend/.bash_profile"

    for mode in reset prepend; do
      rest=/system/bin
      [[ "$mode" == reset ]] || rest="/system/bin:$orig_path"
      login_env=(BASH_ENV="$hook" HOME="$work/home-$mode" PATH="$orig_path" T3CODE_THREAD_ID="$tid")

      check_silent "login shell ($mode)" "''${login_env[@]}" "$bash" -lc "$dump"
      assert_active "login shell ($mode)" "$hash" "$rest"
      check_silent "strict login shell ($mode)" "''${login_env[@]}" \
        "$bash" -e -u -o pipefail -lc "$dump"
      assert_active "strict login shell ($mode)" "$hash" "$rest"

      # The inherited PATH already holds the profile here, and the login files
      # push it away from the front.
      check_silent "nested login shell ($mode)" "''${login_env[@]}" "$bash" -c "$bash -lc '$dump'"
      assert_front_once "nested login shell ($mode)" "$hash"
    done

    section "hash cache"
    strict "cache export" PATH="$orig_path" T3CODE_THREAD_ID="$tid"
    assert_eq "cached thread ID" "''${seen[_NIX_AGENT_PROFILE_TID]-<unset>}" "$tid"
    assert_eq "cached hash" "''${seen[_NIX_AGENT_PROFILE_HASH]-<unset>}" "$hash"

    # A well-formed hash that does not belong to the thread ID can only survive if
    # the hook reuses the cache without running sha256sum.
    sentinel=0123456789abcdef0123456789abcdef
    strict "cache hit" PATH="$orig_path" T3CODE_THREAD_ID="$tid" \
      _NIX_AGENT_PROFILE_TID="$tid" _NIX_AGENT_PROFILE_HASH="$sentinel"
    assert_active "cache hit" "$sentinel"
    assert_eq "cache hit: hash" "''${seen[_NIX_AGENT_PROFILE_HASH]}" "$sentinel"

    strict "cache for another thread" PATH="$orig_path" T3CODE_THREAD_ID="$tid" \
      _NIX_AGENT_PROFILE_TID=other _NIX_AGENT_PROFILE_HASH="$sentinel"
    assert_active "cache for another thread" "$hash"

    check_silent "thread ID changed in subshell" BASH_ENV="$hook" PATH="$orig_path" \
      T3CODE_THREAD_ID="$tid" "$bash" -c "T3CODE_THREAD_ID=thread-2 $bash -c '$dump'"
    hash2="$(hash_of thread-2)"
    assert_active "changed thread ID" "$hash2"
    assert_eq "changed thread ID: cached ID" "''${seen[_NIX_AGENT_PROFILE_TID]}" thread-2
    assert_eq "changed thread ID: cached hash" "''${seen[_NIX_AGENT_PROFILE_HASH]}" "$hash2"

    # Switching from thread A to a thread B whose directory fails the guard must
    # not leave thread A's profile active in B.
    reset_base
    mkdir -m 700 "$uid_dir"
    touch "$uid_dir/$hash2"
    check_silent "thread A to unsafe thread B" BASH_ENV="$hook" PATH="$orig_path" \
      T3CODE_THREAD_ID="$tid" "$bash" -c "T3CODE_THREAD_ID=thread-2 $bash -c '$dump'"
    assert_inactive "thread A to unsafe thread B"
    assert_eq "thread A to unsafe thread B: cached ID" "''${seen[_NIX_AGENT_PROFILE_TID]-<unset>}" "<unset>"
    assert_eq "thread A to unsafe thread B: cached hash" "''${seen[_NIX_AGENT_PROFILE_HASH]-<unset>}" "<unset>"
    reset_base

    bad_hashes=(
      ../../evil
      ""
      0123456789abcdef
      "''${sentinel}00"
      "''${sentinel^^}"
      "''${sentinel:0:29}/.."
      "á''${sentinel:1}"
      "$sentinel"$'\n'
    )
    for bad in "''${bad_hashes[@]}"; do
      strict "tampered hash '$bad'" PATH="$orig_path" T3CODE_THREAD_ID="$tid" \
        _NIX_AGENT_PROFILE_TID="$tid" _NIX_AGENT_PROFILE_HASH="$bad"
      assert_active "tampered hash '$bad'" "$hash"
      assert_eq "tampered hash '$bad': cache" "''${seen[_NIX_AGENT_PROFILE_HASH]}" "$hash"
    done

    section "missing directories are not created"
    [[ -z "$(ls -A "$base")" ]] || fail "hook created $(ls -A "$base") in the base directory"
    mkdir -m 700 "$uid_dir"
    strict "missing thread directory" PATH="$orig_path" T3CODE_THREAD_ID="$tid"
    assert_active "missing thread directory" "$hash"
    [[ -z "$(ls -A "$uid_dir")" ]] || fail "hook created a thread directory"
    rm -rf "$base"
    strict "missing base directory" PATH="$orig_path" T3CODE_THREAD_ID="$tid"
    assert_active "missing base directory" "$hash"
    [[ ! -e "$base" ]] || fail "hook created the base directory"

    section "activity mtime"
    reset_base
    mkdir -m 700 "$uid_dir" "$uid_dir/$hash" "$uid_dir/$hash2"
    touch -d "2 days ago" "$uid_dir/$hash" "$uid_dir/$hash2"
    before="$(date +%s)"
    other_mtime="$(stat -c %Y "$uid_dir/$hash2")"
    strict "mtime bump" PATH="$orig_path" T3CODE_THREAD_ID="$tid"
    assert_active "mtime bump" "$hash"
    (( $(stat -c %Y "$uid_dir/$hash") >= before )) || fail "mtime was not bumped"
    assert_eq "mtime of another thread" "$(stat -c %Y "$uid_dir/$hash2")" "$other_mtime"
    [[ -z "$(ls -A "$uid_dir/$hash")" ]] || fail "hook created files in the thread directory"

    section "path safety guard"
    # guard LABEL: the hook must ignore the layout currently under $base.
    guard() {
      strict "$1" PATH="$orig_path" T3CODE_THREAD_ID="$tid"
      assert_inactive "$1"
    }
    target="$work/target"
    mkdir -p -m 700 "$target/$hash"

    reset_base
    ln -s "$target" "$uid_dir"
    touch -d "2 days ago" "$target/$hash"
    target_mtime="$(stat -c %Y "$target/$hash")"
    guard "uid directory is a symlink to an owned directory"
    assert_eq "symlinked uid directory: target mtime" "$(stat -c %Y "$target/$hash")" "$target_mtime"

    reset_base
    ln -s "$work/missing" "$uid_dir"
    guard "uid directory is a dangling symlink"

    reset_base
    touch "$uid_dir"
    guard "uid directory is a regular file"

    reset_base
    mkdir -m 700 "$uid_dir"
    ln -s "$target/$hash" "$uid_dir/$hash"
    guard "thread directory is a symlink to an owned directory"
    assert_eq "symlinked thread directory: target mtime" "$(stat -c %Y "$target/$hash")" "$target_mtime"

    reset_base
    mkdir -m 700 "$uid_dir"
    ln -s "$work/missing" "$uid_dir/$hash"
    guard "thread directory is a dangling symlink"

    reset_base
    mkdir -m 700 "$uid_dir"
    touch "$uid_dir/$hash"
    guard "thread directory is a regular file"

    reset_base
    shim="$work/foreign-owner.so"
    $CC -shared -fPIC -o "$shim" ${foreignOwnerShim}
    mkdir -m 700 "$uid_dir" "$uid_dir/$hash"
    LD_PRELOAD="$shim" FOREIGN_PATH="$uid_dir" "$bash" -c '[[ ! -O "$FOREIGN_PATH" ]]' \
      || fail "the stat shim has no effect"
    foreign() {
      touch -d "2 days ago" "$uid_dir/$hash"
      strict "$1" PATH="$orig_path" T3CODE_THREAD_ID="$tid" LD_PRELOAD="$shim" FOREIGN_PATH="$2"
    }
    foreign "stat shim without a foreign directory" "$work/unrelated"
    assert_active "stat shim without a foreign directory" "$hash"
    for dir in "$uid_dir" "$uid_dir/$hash"; do
      foreign "foreign-owned $dir" "$dir"
      assert_inactive "foreign-owned $dir"
      (( $(stat -c %Y "$uid_dir/$hash") < $(date +%s) - 3600 )) \
        || fail "foreign-owned $dir: mtime was bumped"
    done

    section "PATH deduplication and nocasematch"
    bin="$uid_dir/$hash/profile/bin"
    strict "front and trailing duplicate" PATH="$bin:$orig_path:$bin" T3CODE_THREAD_ID="$tid"
    assert_active "front and trailing duplicate" "$hash"
    strict "adjacent buried duplicates" PATH="/orig/a:$bin:$bin:/orig/b" T3CODE_THREAD_ID="$tid"
    assert_active "adjacent buried duplicates" "$hash"
    strict "leading colon with only profile" PATH=":$bin" T3CODE_THREAD_ID="$tid"
    assert_active "leading colon with only profile" "$hash" ""
    devshell_bin="$uid_dir/$hash/devshell/bin"
    strict "reversed order" PATH="$bin:$devshell_bin:$orig_path" T3CODE_THREAD_ID="$tid"
    assert_active "reversed order" "$hash"
    strict "buried dev shell" PATH="$devshell_bin:$bin:/orig/a:$devshell_bin:/orig/b" T3CODE_THREAD_ID="$tid"
    assert_active "buried dev shell" "$hash"

    upper_bin="''${bin^^}"
    check_silent "nocasematch guards and restoration" \
      PATH="$upper_bin:$orig_path" T3CODE_THREAD_ID="$tid" \
      _NIX_AGENT_PROFILE_TID="$tid" _NIX_AGENT_PROFILE_HASH="''${sentinel^^}" \
      "$bash" -e -u -o pipefail -c \
      "shopt -s nocasematch; . '$hook'; shopt -q nocasematch || exit 9; $dump"
    assert_active "nocasematch guards and restoration" "$hash" "$upper_bin:$orig_path"

    section "no leaked variables or functions"
    "$env" -i LC_ALL=C PATH="$orig_path" T3CODE_THREAD_ID="$tid" \
      "$bash" -e -u -o pipefail -c "
        before_vars=\"\$(compgen -v | ${pkgs.coreutils}/bin/sort)\"
        before_funcs=\"\$(declare -F | ${pkgs.coreutils}/bin/sort)\"
        . '$hook'
        after_vars=\"\$(compgen -v | ${pkgs.coreutils}/bin/sort)\"
        after_funcs=\"\$(declare -F | ${pkgs.coreutils}/bin/sort)\"
        [[ \"\$before_funcs\" == \"\$after_funcs\" ]] || { echo \"leaked functions: \$after_funcs\" >&2; exit 1; }
        added_vars=\"\$(${pkgs.coreutils}/bin/comm -13 <(printf '%s\n' \"\$before_vars\") <(printf '%s\n' \"\$after_vars\") | ${pkgs.gnugrep}/bin/grep -vxE 'PIPESTATUS|before_funcs|before_vars')\"
        expected_vars=\$'NIX_AGENT_PROFILE_PATH\n_NIX_AGENT_PROFILE_HASH\n_NIX_AGENT_PROFILE_TID'
        [[ \"\$added_vars\" == \"\$expected_vars\" ]] || { echo \"unexpected vars: \$added_vars\" >&2; exit 1; }
      " || fail "hook leaked variables or functions"

    section "script contents"
    code="$work/hook-code"
    for script in "''${hooks[@]}"; do
      [[ -f "$script" && "$script" == ${builtins.storeDir}/* ]] || fail "$script is not a store file"
      shellcheck --shell=bash "$script"
      grep -vE '^[[:space:]]*#' "$script" >"$code"
      for tool in sha256sum touch; do
        grep -qE "${builtins.storeDir}/[^/ ]+/bin/$tool" "$code" || fail "$tool has no store path"
        if grep -E "(^|[^/[:alnum:]_-])$tool([^[:alnum:]_-]|$)" "$code"; then
          fail "$tool is looked up in PATH"
        fi
      done
    done

    touch "$out"
  ''
