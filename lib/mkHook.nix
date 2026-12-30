# Builds the bash snippet that maps the current agent thread to its own Nix
# profile. It is meant to be used as BASH_ENV, so it must stay silent, return 0
# and tolerate any shell options set by the shell that sources it.
{
  pkgs,
  lib,
  baseDir,
  threadIdCommand,
}:
let
  mainProgram = threadIdCommand.meta.mainProgram or null;
  threadIdExe =
    if lib.isDerivation threadIdCommand && lib.isString mainProgram && mainProgram != "" then
      lib.getExe threadIdCommand
    else
      "${threadIdCommand}";
in
pkgs.writeText "nix-agent-profile-env.sh" ''
  _nix_agent_profile_strip_path() {
    local _rest=":''${PATH:-}:"
    # Adjacent duplicates share a colon, so one substitution pass can miss some.
    while [[ "$_rest" == *":$1:"* ]]; do
      _rest="''${_rest//":$1:"/:}"
    done
    _rest="''${_rest#:}"
    export PATH="''${_rest%:}"
  }
  # Called by the env file of a dev shell. Records how to undo each assignment,
  # so that shells nested in this one can unload the dev shell.
  # shellcheck disable=SC2329
  _nix_agent_profile_set() {
    local _undo="unset $1"
    if [[ -n "''${!1+x}" ]]; then
      printf -v _undo 'export %s=%q' "$1" "''${!1}"
    fi
    _NIX_AGENT_PROFILE_DEVSHELL_RESTORE+="$_undo;"
    declare -gx "$1=$2"
  }
  _nix_agent_profile_unload() {
    eval "''${_NIX_AGENT_PROFILE_DEVSHELL_RESTORE:-}"
    unset _NIX_AGENT_PROFILE_DEVSHELL _NIX_AGENT_PROFILE_DEVSHELL_RESTORE
  }
  _nix_agent_profile_run() {
    local _tid="" _hash="" _hash_line _dir
    local _base_dir=${lib.escapeShellArg baseDir}

    if [[ -z "''${EUID:-}" ]]; then
      return 0
    fi

    # The command may itself be a bash script, which would source this hook
    # recursively if it inherited BASH_ENV, so it must not run if the unset
    # fails. Its stdin is empty because the real one belongs to the shell that
    # sources the hook.
    _tid="$({ unset BASH_ENV && ${lib.escapeShellArg threadIdExe}; } </dev/null 2>/dev/null)" || return 0
    if [[ -z "$_tid" ]]; then
      return 0
    fi

    # The activation script of a fork sets these variables to select its directory.
    if [[ "$_tid" == "''${_NIX_AGENT_PROFILE_TID:-}" ]]; then
      _hash="''${_NIX_AGENT_PROFILE_HASH:-}"
    fi
    if [[ ''${#_hash} -ne 32 || "$_hash" == *[!0123456789abcdef]* ]]; then
      _hash_line="$(printf '%s' "$_tid" | ${pkgs.coreutils}/bin/sha256sum 2>/dev/null)" || return 0
      _hash="''${_hash_line%% *}"
      _hash="''${_hash:0:32}"
      if [[ ''${#_hash} -ne 32 || "$_hash" == *[!0123456789abcdef]* ]]; then
        return 0
      fi
    fi

    local _uid_dir="''${_base_dir}/''${EUID}"
    local _thread_dir="''${_uid_dir}/''${_hash}"
    local _profile_path="''${_thread_dir}/profile"
    local _profile_bin="''${_profile_path}/bin"
    local _devshell_bin="''${_thread_dir}/devshell/bin"

    # When switching to a different thread, strip the previous thread's profile
    # before running the guard so it cannot leak into the target thread.
    local _prev_profile="''${NIX_AGENT_PROFILE_PATH:-}"
    if [[ -n "$_prev_profile" && "$_prev_profile" != "$_profile_path" && "$_prev_profile" == "''${_uid_dir}/"*/profile ]]; then
      if [[ -n "''${PATH:-}" ]]; then
        _nix_agent_profile_strip_path "''${_prev_profile}/bin"
        _nix_agent_profile_strip_path "''${_prev_profile%/profile}/devshell/bin"
      fi
      _nix_agent_profile_unload
      unset NIX_AGENT_PROFILE_PATH _NIX_AGENT_PROFILE_TID _NIX_AGENT_PROFILE_HASH
    fi

    # The base directory is world-writable, so another user may have created
    # these paths first.
    for _dir in "$_uid_dir" "$_thread_dir"; do
      if [[ -L "$_dir" || ( -e "$_dir" && ( ! -d "$_dir" || ! -O "$_dir" ) ) ]]; then
        return 0
      fi
    done

    export NIX_AGENT_PROFILE_PATH="$_profile_path"
    export _NIX_AGENT_PROFILE_TID="$_tid"
    export _NIX_AGENT_PROFILE_HASH="$_hash"

    # Agents may restore a PATH saved by an earlier shell after this hook has
    # run. Both entries have a fixed location and are present even while the
    # directories are missing, so that such a PATH stays valid.
    local _bins="''${_devshell_bin}:''${_profile_bin}"
    local _rest=":''${PATH:-}:"
    if [[ "$_rest" == ":''${_bins}:"* ]]; then
      _rest=":''${_rest#":''${_bins}:"}"
    else
      _rest=""
    fi
    if [[ -z "$_rest" || "$_rest" == *":''${_devshell_bin}:"* || "$_rest" == *":''${_profile_bin}:"* ]]; then
      _nix_agent_profile_strip_path "$_devshell_bin"
      _nix_agent_profile_strip_path "$_profile_bin"
      export PATH="''${_bins}''${PATH:+:''${PATH}}"
    fi

    # The first line of the env file identifies the dev shell. Shells nested in
    # one that has loaded it keep their inherited variables, including overrides.
    local _env_file="''${_thread_dir}/devshell/env" _devshell=""
    if [[ -r "$_env_file" ]]; then
      IFS= read -r _devshell <"$_env_file" || true
    fi
    if [[ "$_devshell" != "''${_NIX_AGENT_PROFILE_DEVSHELL:-}" ]]; then
      _nix_agent_profile_unload
      if [[ -n "$_devshell" ]]; then
        # shellcheck disable=SC1090
        . "$_env_file"
        export _NIX_AGENT_PROFILE_DEVSHELL="$_devshell" _NIX_AGENT_PROFILE_DEVSHELL_RESTORE
      fi
    fi

    # The cleanup service uses the directory's mtime as the last-activity time.
    if [[ ! -L "$_thread_dir" && -d "$_thread_dir" && -O "$_thread_dir" ]]; then
      ${pkgs.coreutils}/bin/touch -ch -- "$_thread_dir" 2>/dev/null || true
    fi
    return 0
  }
  _nix_agent_profile_init() {
    local _had_nocasematch=0
    if shopt -q nocasematch; then
      _had_nocasematch=1
      shopt -u nocasematch
    fi
    _nix_agent_profile_run || true
    if [[ "$_had_nocasematch" == 1 ]]; then
      shopt -s nocasematch
    fi
    return 0
  }
  _nix_agent_profile_init 2>/dev/null || true
  unset -f _nix_agent_profile_init _nix_agent_profile_run _nix_agent_profile_strip_path \
    _nix_agent_profile_set _nix_agent_profile_unload
''
