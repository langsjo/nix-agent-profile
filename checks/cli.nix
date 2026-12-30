{
  pkgs,
  system,
  package,
}:
let
  tools = [
    "tool-a"
    "tool-b"
    "tool-c"
    "tool-d"
  ];

  # Uses only `derivation` and store paths that exist in the build sandbox, so
  # evaluating and building it needs neither nixpkgs nor the network.
  testFlake = pkgs.writeText "flake.nix" ''
    {
      outputs =
        { self }:
        let
          mkTool =
            name:
            derivation {
              inherit name;
              system = "${system}";
              builder = "${pkgs.bash}/bin/bash";
              # Nix kills the builder once its output is closed, and coreutils close
              # theirs before exiting. Ending on a builtin keeps bash, which holds
              # its output open until it exits, as the last process.
              args = [
                "-c"
                "set -e; ${pkgs.coreutils}/bin/mkdir -p $out/bin; printf '#!${pkgs.bash}/bin/bash\necho %s-output\n' $name > $out/bin/$name; ${pkgs.coreutils}/bin/chmod +x $out/bin/$name; :"
              ];
            };
        in
        {
          packages.${system} = {
            ${pkgs.lib.concatMapStringsSep "\n        " (name: "${name} = mkTool \"${name}\";") tools}
          };
        };
    }
  '';
in
pkgs.runCommand "nix-agent-profile-cli-check"
  {
    nativeBuildInputs = [
      package
      pkgs.nix
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME" "$TMPDIR/store" "$TMPDIR/state" "$TMPDIR/log" "$TMPDIR/test-flake"
    # A local store in the build directory makes `nix profile`
    # fully functional offline.
    export NIX_CONFIG="experimental-features = nix-command flakes
    store = local?store=$TMPDIR/store&state=$TMPDIR/state&log=$TMPDIR/log
    substituters =
    flake-registry =
    sandbox = false"
    cp ${testFlake} "$TMPDIR/test-flake/flake.nix"
    flake="path:$TMPDIR/test-flake"

    unset NIX_AGENT_PROFILE_PATH
    uid="$(id -u)"
    out_file="$TMPDIR/stdout"
    err_file="$TMPDIR/stderr"

    fail() {
      echo "FAIL: $*" >&2
      exit 1
    }
    section() { echo "== $*"; }

    # capture COMMAND...: stores the exit status in `rc` and the output in
    # $out_file and $err_file.
    capture() {
      rc=0
      "$@" >"$out_file" 2>"$err_file" || rc=$?
    }
    expect_ok() {
      local label="$1"
      shift
      capture "$@"
      [[ "$rc" == 0 ]] || fail "$label: exit status $rc: $(cat "$err_file")"
    }
    # The command itself has to reject the call: a diagnostic on stderr, nothing
    # on stdout, and no shell-level failure such as "command not found".
    expect_error() {
      local label="$1"
      shift
      capture "$@"
      [[ "$rc" != 0 ]] || fail "$label: unexpectedly succeeded"
      (( rc < 126 )) || fail "$label: exit status $rc"
      [[ -s "$err_file" ]] || fail "$label: no message on stderr"
      [[ ! -s "$out_file" ]] || fail "$label: unexpected stdout: $(cat "$out_file")"
      if grep -E 'line [0-9]+:|unbound variable' "$err_file"; then
        fail "$label: unhandled shell error"
      fi
    }
    assert_mode() {
      local mode
      mode="$(stat -c '%a' "$1")"
      [[ "$mode" == 700 ]] || fail "$1 has mode $mode instead of 700"
    }
    assert_tool() {
      local output
      output="$("$NIX_AGENT_PROFILE_PATH/bin/$1")" || fail "$1 does not run"
      [[ "$output" == "$1-output" ]] || fail "$1 printed '$output'"
      nix-agent-profile list >"$TMPDIR/list" || fail "list failed"
      grep -qF "$1" "$TMPDIR/list" || fail "$1 is not listed: $(cat "$TMPDIR/list")"
    }
    # use_profile NAME: selects an unused profile below a fresh base directory.
    use_profile() {
      base="$TMPDIR/base-$1"
      mkdir -m 1777 "$base"
      uid_dir="$base/$uid"
      thread_dir="$uid_dir/0123456789abcdef0123456789abcdef"
      export NIX_AGENT_PROFILE_PATH="$thread_dir/profile"
    }

    section "usage"
    expect_ok "fork --help without a profile" nix-agent-profile fork --help
    grep -q "activation script" "$out_file" || fail "fork --help: no usage on stdout"
    for flag in --help -h; do
      expect_ok "$flag without a profile" nix-agent-profile "$flag"
      grep -qi usage "$out_file" || fail "$flag: no usage on stdout"
      [[ ! -s "$err_file" ]] || fail "$flag: unexpected stderr"
    done
    expect_error "no arguments" nix-agent-profile
    grep -qi usage "$err_file" || fail "no arguments: no usage on stderr"

    section "missing and invalid profile path"
    for args in "list" "add $flake#tool-a" "remove tool-a"; do
      # shellcheck disable=SC2086
      expect_error "$args with an unset path" nix-agent-profile $args
      grep -q NIX_AGENT_PROFILE_PATH "$err_file" || fail "$args: error does not name the variable"
      # shellcheck disable=SC2086
      expect_error "$args with an empty path" env NIX_AGENT_PROFILE_PATH= nix-agent-profile $args
      grep -q NIX_AGENT_PROFILE_PATH "$err_file" || fail "$args: error does not name the variable"
    done
    expect_error "no hook" env -u BASH_ENV nix-agent-profile list
    grep -q 'BASH_ENV is not set' "$err_file" || fail "no hook: wrong cause: $(cat "$err_file")"
    expect_error "no thread ID" env BASH_ENV=/dev/null nix-agent-profile list
    grep -q threadIdCommand "$err_file" || fail "no thread ID: wrong cause: $(cat "$err_file")"
    for bad_path in "relative/profile" "/" "///" "/profile" "/a/profile" "/a/profile///"; do
      expect_error "invalid path '$bad_path'" env NIX_AGENT_PROFILE_PATH="$bad_path" nix-agent-profile list
      grep -q NIX_AGENT_PROFILE_PATH "$err_file" || fail "invalid path '$bad_path': missing var name"
    done
    expect_error "--option foo --help does not bypass NIX_AGENT_PROFILE_PATH" \
      nix-agent-profile list --option foo --help
    grep -q NIX_AGENT_PROFILE_PATH "$err_file" || fail "--option foo --help: bypassed profile check"

    section "--profile override and subcommand help"
    use_profile override
    other="$TMPDIR/other-profile"
    expect_error "add --profile" nix-agent-profile add --profile "$other" "$flake#tool-a"
    expect_error "add --profile=" nix-agent-profile add --profile="$other" "$flake#tool-a"
    expect_error "trailing --profile" nix-agent-profile add "$flake#tool-a" --profile "$other"
    expect_error "list --profile" nix-agent-profile list --profile "$other"
    expect_error "--profile after --" nix-agent-profile list --option foo -- --profile "$other"
    [[ ! -e "$other" && ! -L "$other" ]] || fail "--profile override was used"
    expect_ok "add --help does not create directories" nix-agent-profile add --help
    expect_ok "add -h translates to --help" nix-agent-profile add -h
    [[ ! -e "$uid_dir" && ! -e "$thread_dir" ]] || fail "add --help/-h created profile directories"

    section "list and mutating subcommands on a missing profile"
    use_profile list
    expect_ok "list" nix-agent-profile list
    [[ ! -s "$out_file" ]] || fail "list: unexpected stdout: $(cat "$out_file")"
    [[ ! -e "$uid_dir" ]] || fail "list created $uid_dir"
    for cmd in "remove tool-a" "upgrade" "rollback" "wipe-history"; do
      # shellcheck disable=SC2086
      capture nix-agent-profile $cmd
      [[ ! -e "$uid_dir" && ! -e "$thread_dir" ]] || fail "$cmd created directories on missing profile"
    done
    mkdir -m 700 "$uid_dir"
    expect_ok "list with a uid directory" nix-agent-profile list
    [[ ! -s "$out_file" ]] || fail "list: unexpected stdout: $(cat "$out_file")"
    [[ ! -e "$thread_dir" ]] || fail "list created $thread_dir"

    section "add"
    use_profile add
    umask 0022
    expect_ok "add" nix-agent-profile add "$flake#tool-a"
    assert_mode "$uid_dir"
    assert_mode "$thread_dir"
    assert_tool tool-a
    expect_ok "repeated add" nix-agent-profile add "$flake#tool-a"
    assert_tool tool-a
    assert_mode "$uid_dir"
    assert_mode "$thread_dir"

    section "add with umask 0000"
    use_profile umask
    umask 0000
    expect_ok "add with umask 0000" nix-agent-profile add "$flake#tool-a"
    umask 0022
    assert_mode "$uid_dir"
    assert_mode "$thread_dir"
    assert_tool tool-a

    section "concurrent add"
    for round in 1 2 3; do
      use_profile "concurrent-$round"
      pids=()
      for tool in ${toString tools}; do
        nix-agent-profile add "$flake#$tool" >"$TMPDIR/add-$tool.log" 2>&1 &
        pids+=("$!")
      done
      status=0
      for pid in "''${pids[@]}"; do
        wait "$pid" || status=1
      done
      if [[ "$status" != 0 ]]; then
        cat "$TMPDIR"/add-*.log >&2
        fail "round $round: a concurrent add failed"
      fi
      for tool in ${toString tools}; do
        assert_tool "$tool"
      done
      assert_mode "$uid_dir"
      assert_mode "$thread_dir"
    done

    section "remove, rollback, wipe-history, and flock -o"
    expect_ok "remove" nix-agent-profile remove tool-b
    [[ ! -e "$NIX_AGENT_PROFILE_PATH/bin/tool-b" ]] || fail "tool-b is still installed"
    expect_ok "list after remove" nix-agent-profile list
    if grep -F tool-b "$out_file"; then
      fail "tool-b is still listed"
    fi
    for tool in tool-a tool-c tool-d; do
      assert_tool "$tool"
    done

    expect_ok "rollback restores tool-b" nix-agent-profile rollback
    assert_tool tool-b
    expect_ok "wipe-history removes older generations" nix-agent-profile wipe-history
    assert_tool tool-b

    # flock -o closes the lock fd before execing nix, so a lingering background
    # child cannot keep the lock held after nix exits.
    stub_dir="$TMPDIR/stub-bin"
    mkdir -p "$stub_dir"
    printf '#!%s\n%s 30 >/dev/null 2>&1 &\necho "$!" >"$TMPDIR/sleeper.pid"\nexit 0\n' \
      "${pkgs.bash}/bin/bash" "${pkgs.coreutils}/bin/sleep" >"$stub_dir/nix"
    chmod +x "$stub_dir/nix"
    expect_ok "stub add with background child" env PATH="$stub_dir:$PATH" nix-agent-profile add "$flake#tool-a"
    sleeper_pid="$(cat "$TMPDIR/sleeper.pid")"
    if ! ${pkgs.util-linux}/bin/flock -n "$thread_dir/.lock" true; then
      kill "$sleeper_pid" 2>/dev/null || true
      fail "background child kept .lock held after nix exited"
    fi
    kill "$sleeper_pid" 2>/dev/null || true

    section "install alias and nix lookup"
    use_profile install-alias
    expect_ok "install alias" nix-agent-profile install "$flake#tool-a"
    assert_mode "$uid_dir"
    assert_mode "$thread_dir"
    assert_tool tool-a

    cli_bin="$(type -P nix-agent-profile)"
    expect_ok "store nix fallback with empty PATH" \
      env -i HOME="$HOME" NIX_CONFIG="$NIX_CONFIG" NIX_AGENT_PROFILE_PATH="$NIX_AGENT_PROFILE_PATH" \
      "$cli_bin" list
    grep -qF tool-a "$out_file" || fail "store nix fallback did not list tool-a"

    expect_ok "exported nix function is ignored" \
      bash -c 'nix() { echo "bad-fn" >&2; return 99; }; export -f nix; nix-agent-profile list'
    grep -qF tool-a "$out_file" || fail "exported nix function interfered with list"

    section "path safety guard"
    # Every subcommand that touches the profile has to refuse the path.
    expect_guard() {
      expect_error "$1: add" nix-agent-profile add "$flake#tool-a"
      expect_error "$1: list" nix-agent-profile list
      expect_error "$1: remove" nix-agent-profile remove tool-a
    }

    # The store belongs to a different user than the builder.
    [[ ! -O ${builtins.storeDir} ]] || fail "${builtins.storeDir} is owned by the builder"
    export NIX_AGENT_PROFILE_PATH=${builtins.storeDir}/some-thread/profile
    expect_guard "foreign uid directory"
    export NIX_AGENT_PROFILE_PATH=${builtins.storeDir}/profile
    expect_guard "foreign thread directory"

    target="$TMPDIR/target"
    mkdir -p -m 700 "$target/0123456789abcdef0123456789abcdef"

    use_profile uid-symlink
    ln -s "$target" "$uid_dir"
    expect_guard "symlinked uid directory"

    use_profile uid-file
    touch "$uid_dir"
    expect_guard "regular file as uid directory"

    use_profile thread-symlink
    mkdir -m 700 "$uid_dir"
    ln -s "$target/0123456789abcdef0123456789abcdef" "$thread_dir"
    expect_guard "symlinked thread directory"

    use_profile thread-file
    mkdir -m 700 "$uid_dir"
    touch "$thread_dir"
    expect_guard "regular file as thread directory"

    use_profile lock-symlink
    mkdir -m 700 "$uid_dir" "$thread_dir"
    ln -s "$target/lock-target" "$thread_dir/.lock"
    expect_error "symlinked .lock: add" nix-agent-profile add "$flake#tool-a"
    expect_error "symlinked .lock: remove" nix-agent-profile remove tool-a
    [[ ! -e "$target/lock-target" ]] || fail "symlinked .lock was followed"

    [[ -z "$(find "$target" -mindepth 2)" ]] || fail "a symlink was followed"

    touch "$out"
  ''
