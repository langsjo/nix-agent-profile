# Runs `nix-agent-profile develop` against an offline store and loads the result
# through the hook, as an agent's shells do.
{
  pkgs,
  system,
  package,
}:
let
  inherit (pkgs) lib;

  # The hook embeds its base directory at evaluation time, so the test needs a
  # fixed path. /tmp is private to the build sandbox.
  baseDir = "/tmp/nix-agent-profile-develop-check";

  hook = import ../lib/mkHook.nix {
    inherit pkgs lib baseDir;
    threadIdCommand = pkgs.writeShellScript "test-tid" ''
      printf '%s\n' "''${T3CODE_THREAD_ID:-}"
    '';
  };

  # `variant.nix` holds the part of the dev shell that a test changes.
  testFlake = pkgs.writeText "flake.nix" ''
    {
      outputs =
        { self }:
        let
          mkTool =
            name: text:
            derivation {
              inherit name text;
              system = "${system}";
              builder = "${pkgs.bash}/bin/bash";
              # Ending on a builtin keeps bash, which holds its output open until
              # it exits, as the last process.
              args = [
                "-c"
                "set -e; ${pkgs.coreutils}/bin/mkdir -p $out/bin; printf '#!${pkgs.bash}/bin/bash\necho %s\n' $text > $out/bin/$name; ${pkgs.coreutils}/bin/chmod +x $out/bin/$name; :"
              ];
            };
          tool = mkTool "tool" "tool-from-devshell";
          mkShell =
            attrs:
            derivation (
              {
                name = "test-shell";
                # print-dev-env reads the output names from the environment.
                outputs = [ "out" ];
                system = "${system}";
                builder = "${pkgs.bash}/bin/bash";
                PATH = "''${tool}/bin:${pkgs.coreutils}/bin";
                buildPhase = "build only";
              }
              // attrs
            );
        in
        {
          packages.${system}.tool = mkTool "tool" "tool-from-profile";
          devShells.${system} = {
            default = mkShell (import ./variant.nix);
            other = mkShell { OTHER = "1"; };
            broken = throw "broken shell";
            exits = mkShell { shellHook = "exit 0"; };
            execs = mkShell { shellHook = "exec ${pkgs.coreutils}/bin/true"; };
            failing-test = mkShell {
              AFTER = "1";
              shellHook = "set -eu; set -- a b; export FROM_HOOK=1; set +e; false";
            };
            slow = mkShell {
              shellHook = "echo $$ >slow.pid; exec ${pkgs.coreutils}/bin/sleep 60";
            };
            background = mkShell {
              shellHook = "${pkgs.coreutils}/bin/sleep 60 >/dev/null 2>&1 & echo $! >sleeper.pid";
            };
          };
        };
    }
  '';
in
pkgs.runCommand "nix-agent-profile-develop-check"
  {
    nativeBuildInputs = [
      package
      pkgs.nix
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME" "$TMPDIR/store" "$TMPDIR/state" "$TMPDIR/log" "$TMPDIR/project"
    export NIX_CONFIG="experimental-features = nix-command flakes
    store = local?store=$TMPDIR/store&state=$TMPDIR/state&log=$TMPDIR/log
    substituters =
    flake-registry =
    sandbox = false"
    project="$TMPDIR/project"
    flake="path:$project"
    cp ${testFlake} "$project/flake.nix"
    cd "$project"

    mkdir -m 1777 ${baseDir}
    bash=${pkgs.bash}/bin/bash
    err_file="$TMPDIR/stderr"
    base_path="$PATH"

    fail() {
      echo "FAIL: $*" >&2
      exit 1
    }
    section() { echo "== $*"; }
    assert_eq() {
      [[ "$2" == "$3" ]] || fail "$1: expected '$3', got '$2'"
    }
    use_thread() {
      tid="$1"
      thread_dir="${baseDir}/$(id -u)/$(printf '%s' "$tid" | sha256sum | cut -c1-32)"
    }
    # in_shell SCRIPT [ENV_ARG...]: runs SCRIPT as an agent's tool call does.
    in_shell() {
      local script="$1"
      shift
      env "$@" BASH_ENV=${hook} T3CODE_THREAD_ID="$tid" PATH="$base_path" \
        KEEP=original XDG_DATA_DIRS=/base/share "$bash" -c "$script"
    }
    expect_ok() {
      local label="$1"
      shift
      in_shell "$@" >"$TMPDIR/stdout" 2>"$err_file" || fail "$label: $(cat "$err_file")"
      [[ ! -s "$TMPDIR/stdout" ]] || fail "$label: unexpected stdout: $(cat "$TMPDIR/stdout")"
    }
    expect_error() {
      local label="$1"
      shift
      if in_shell "$@" >/dev/null 2>"$err_file"; then
        fail "$label: unexpectedly succeeded"
      fi
      grep -q '^nix-agent-profile: error:' "$err_file" || fail "$label: no error: $(cat "$err_file")"
    }
    # The live dev shell is the only one on disk.
    assert_no_leftovers() {
      local dirs=("$thread_dir"/devshell.*)
      assert_eq "$1: dev shell directories" "''${dirs[*]}" "$(readlink -f "$thread_dir/devshell")"
    }

    mkdir "$TMPDIR/bad-lib"
    echo "not a library" >"$TMPDIR/bad-lib/libc.so.6"

    use_thread main
    cat >variant.nix <<'EOF'
    {
      MY_VAR = "one two\n\"three\" $HOME `x`";
      KEEP = "from-devshell";
      REMOVED_LATER = "1";
      XDG_DATA_DIRS = "/drv/share";
      shellHook = '''
        echo hook-output
        echo run >>hook-runs
        export FROM_HOOK=1 SHELL=/bad/shell PROJECT="$PWD"
        export XDG_DATA_DIRS="/dev/share:$XDG_DATA_DIRS"
        export PATH="$PWD/scripts:$PATH:/after/bin"
        hook_function() { :; }
      ''';
    }
    EOF
    mkdir "scripts"
    printf '#!%s\nprintf "%%s|" "$0" "$@"\n' "$bash" >"scripts/it's local"
    chmod +x "scripts/it's local"
    echo data >scripts/not-executable

    section "develop"
    expect_ok "develop" 'nix-agent-profile develop'
    grep -q hook-output "$err_file" || fail "shellHook output is not on stderr"
    assert_no_leftovers "develop"
    assert_eq "mode" "$(stat -c %a "$(readlink -f "$thread_dir/devshell")")" 700
    [[ ! -e "$thread_dir/devshell/capture" ]] || fail "capture directory was kept"

    section "variables"
    assert_eq "special characters" "$(in_shell 'printf %s "$MY_VAR"')" $'one two\n"three" $HOME `x`'
    assert_eq "replaced variable" "$(in_shell 'echo "$KEEP"')" from-devshell
    assert_eq "shellHook variable" "$(in_shell 'echo "$FROM_HOOK"')" 1
    assert_eq "shellHook working directory" "$(in_shell 'echo "$PROJECT"')" "$project"
    assert_eq "extended variable" "$(in_shell 'echo "$XDG_DATA_DIRS"')" /dev/share:/drv/share:/base/share
    assert_eq "SHELL" "$(in_shell 'echo "$SHELL"' SHELL=/my/shell)" /my/shell
    assert_eq "TMPDIR" "$(in_shell 'echo "$TMPDIR"')" "$TMPDIR"
    assert_eq "build variables" \
      "$(in_shell 'echo "''${buildPhase-unset} ''${NIX_BUILD_TOP-unset} ''${out-unset}"' -u NIX_BUILD_TOP -u out)" \
      "unset unset unset"
    in_shell : >/dev/null
    assert_eq "shellHook runs" "$(wc -l <hook-runs)" 1
    assert_eq "hook output" "$(in_shell : 2>&1)" ""

    section "commands"
    assert_eq "tool" "$(in_shell tool)" tool-from-devshell
    [[ -L "$thread_dir/devshell/bin/tool" ]] || fail "store command is not a symlink"
    assert_eq "project command" "$(in_shell "\"it's local\" 'a b' c")" "$project/scripts/it's local|a b|c|"
    [[ ! -e "$thread_dir/devshell/bin/not-executable" ]] || fail "non-executable file was collected"
    [[ ! -e "$thread_dir/devshell/bin/nix" ]] || fail "command from outside the dev shell was collected"
    expect_ok "add" "nix-agent-profile add '$flake#tool'"
    assert_eq "profile tool" "$("$thread_dir/profile/bin/tool")" tool-from-profile
    assert_eq "dev shell wins over the profile" "$(in_shell tool)" tool-from-devshell

    # Claude Code restores a PATH that was saved when its session started.
    saved_path="$(T3CODE_THREAD_ID=unused; use_thread saved; in_shell 'echo "$PATH"')"
    use_thread saved
    expect_ok "develop after PATH was saved" 'nix-agent-profile develop'
    assert_eq "restored PATH" "$(in_shell "PATH='$saved_path'; tool")" tool-from-devshell
    use_thread main

    section "garbage collection"
    nix-store --gc >/dev/null 2>&1
    assert_eq "tool after garbage collection" "$(in_shell tool)" tool-from-devshell

    section "nested shells"
    assert_eq "override" "$(in_shell "MY_VAR=mine $bash -c 'echo \"\$MY_VAR\"'")" mine
    assert_eq "another thread" \
      "$(in_shell "T3CODE_THREAD_ID=empty $bash -c 'echo \"\''${MY_VAR-unset} \$KEEP \$XDG_DATA_DIRS\"; type -P tool || echo none'")" \
      $'unset original /base/share\nnone'

    section "refresh"
    cat >variant.nix <<'EOF'
    { MY_VAR = "changed"; KEEP = "from-devshell"; XDG_DATA_DIRS = "/drv/share"; }
    EOF
    expect_ok "refresh" 'nix-agent-profile develop'
    assert_no_leftovers "refresh"
    assert_eq "refreshed variables" \
      "$(in_shell 'echo "$MY_VAR $KEEP ''${REMOVED_LATER-unset} ''${FROM_HOOK-unset} $XDG_DATA_DIRS"')" \
      "changed from-devshell unset unset /drv/share:/base/share"
    assert_eq "refresh seen by a nested shell" \
      "$(in_shell "nix-agent-profile develop .#other 2>/dev/null; $bash -c 'echo \"\$OTHER \''${MY_VAR-unset} \$KEEP\"'")" \
      "1 unset original"
    assert_eq "commands available in the same shell" \
      "$(use_thread same; in_shell 'nix-agent-profile develop 2>/dev/null; tool')" tool-from-devshell

    section "dev shells of other projects"
    other="$TMPDIR/other project"
    mkdir -p "$other/sub" sub
    cp flake.nix "$other"
    echo '{ MY_VAR = "other"; }' >"$other/variant.nix"
    active="$(readlink "$thread_dir/devshell")"
    for command in "cd '$other'; nix-agent-profile develop" \
      "cd '$other/sub'; nix-agent-profile develop ..#other" \
      "nix-agent-profile develop 'path:$other'"; do
      expect_error "$command" "$command"
      grep -qF "belongs to $project" "$err_file" || fail "$command: $(cat "$err_file")"
      grep -q -- '--replace' "$err_file" || fail "$command: no hint: $(cat "$err_file")"
      assert_eq "$command: active dev shell" "$(readlink "$thread_dir/devshell")" "$active"
      assert_no_leftovers "$command"
    done
    expect_ok "subdirectory of the same project" 'cd sub; nix-agent-profile develop ..'
    expect_ok "replace" "cd '$other'; nix-agent-profile develop --replace"
    assert_eq "replaced" "$(in_shell 'echo "$MY_VAR"')" other
    expect_ok "clear before switching" 'nix-agent-profile develop --clear'
    expect_ok "develop after clear" 'nix-agent-profile develop'
    assert_eq "after clear" "$(in_shell 'echo "$MY_VAR"')" changed
    # Like a Git worktree, whose .git is a file.
    mkdir "$project/worktree"
    cp flake.nix variant.nix "$project/worktree"
    echo "gitdir: elsewhere" >"$project/worktree/.git"
    expect_error "worktree inside the project" 'cd worktree; nix-agent-profile develop path:.'
    rm -r "$project/worktree"

    section "failures keep the active dev shell"
    active="$(readlink "$thread_dir/devshell")"
    for shell in broken exits execs missing; do
      expect_error "$shell" "nix-agent-profile develop .#$shell"
      assert_eq "$shell: active dev shell" "$(readlink "$thread_dir/devshell")" "$active"
      assert_no_leftovers "$shell"
    done
    for args in "--profile $TMPDIR/p" "--json" "-c true" "--clear .#other" "--clear --replace"; do
      expect_error "develop $args" "nix-agent-profile develop $args"
      assert_eq "develop $args: active dev shell" "$(readlink "$thread_dir/devshell")" "$active"
    done

    section "termination during shellHook"
    in_shell 'echo $$ >develop.pid; exec nix-agent-profile develop .#slow' >/dev/null 2>"$err_file" &
    job="$!"
    for _ in {1..300}; do
      [[ ! -s slow.pid ]] || break
      sleep 0.1
    done
    [[ -s slow.pid ]] || fail "shellHook did not start: $(cat "$err_file")"
    kill -TERM "$(cat develop.pid)"
    rc=0
    wait "$job" || rc=$?
    assert_eq "terminated: exit status" "$rc" 143
    assert_eq "terminated: active dev shell" "$(readlink "$thread_dir/devshell")" "$active"
    assert_no_leftovers "terminated"
    if kill -0 "$(cat slow.pid)" 2>/dev/null; then
      fail "shellHook outlived develop"
    fi
    ${pkgs.util-linux}/bin/flock -n "$thread_dir/.lock" true || fail "terminated: the lock is still held"

    section "library paths of a dev shell"
    in_shell "LD_LIBRARY_PATH='$TMPDIR/bad-lib' nix-agent-profile --help" >/dev/null \
      || fail "library path broke the command"

    section "shellHook that changes shell options and ends in a failure"
    expect_ok "failing-test" 'nix-agent-profile develop .#failing-test'
    assert_eq "failing-test" "$(in_shell 'echo "$AFTER $FROM_HOOK"')" "1 1"

    section "background process does not hold the lock"
    expect_ok "background" 'nix-agent-profile develop .#background'
    kill -0 "$(cat sleeper.pid)" || fail "background process is not running"
    ${pkgs.util-linux}/bin/flock -n "$thread_dir/.lock" true || fail "the lock is still held"
    kill "$(cat sleeper.pid)"

    section "concurrent develop"
    pids=()
    for shell in default other default other; do
      in_shell "nix-agent-profile develop .#$shell" >/dev/null 2>&1 &
      pids+=("$!")
    done
    for pid in "''${pids[@]}"; do
      wait "$pid" || fail "a concurrent develop failed"
    done
    assert_no_leftovers "concurrent develop"

    section "clear"
    expect_ok "clear" 'nix-agent-profile develop --clear'
    [[ -z "$(find "$thread_dir" -name 'devshell*')" ]] || fail "clear left files behind"
    assert_eq "cleared" "$(in_shell 'echo "''${MY_VAR-unset} ''${OTHER-unset} $KEEP"; tool')" \
      $'unset unset original\ntool-from-profile'
    use_thread never-used
    expect_ok "clear without a dev shell" 'nix-agent-profile develop --clear'
    [[ ! -e "$thread_dir" ]] || fail "clear created the thread directory"

    section "path safety guard"
    use_thread unsafe
    ln -s "$TMPDIR/target" "$thread_dir"
    mkdir "$TMPDIR/target"
    expect_error "symlinked thread directory" \
      "NIX_AGENT_PROFILE_PATH='$thread_dir/profile' nix-agent-profile develop"
    [[ -z "$(ls -A "$TMPDIR/target")" ]] || fail "a symlink was followed"

    touch "$out"
  ''
