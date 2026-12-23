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

    # When switching to a different thread, strip the previous thread's profile
    # before running the guard so it cannot leak into the target thread.
    local _prev_profile="''${NIX_AGENT_PROFILE_PATH:-}"
    if [[ -n "$_prev_profile" && "$_prev_profile" != "$_profile_path" && "$_prev_profile" == "''${_uid_dir}/"*/profile ]]; then
      local _prev_bin="''${_prev_profile}/bin"
      if [[ -n "''${PATH:-}" ]]; then
        local _cleaned=":''${PATH}:"
        while [[ "$_cleaned" == *":''${_prev_bin}:"* ]]; do
          _cleaned="''${_cleaned//":''${_prev_bin}:"/:}"
        done
        _cleaned="''${_cleaned#:}"
        _cleaned="''${_cleaned%:}"
        export PATH="$_cleaned"
      fi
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

    if [[ -z "''${PATH:-}" ]]; then
      export PATH="$_profile_bin"
    elif [[ "$PATH" != "$_profile_bin" ]] && {
      [[ "$PATH" != "$_profile_bin:"* ]] || [[ ":''${PATH#*:}:" == *":''${_profile_bin}:"* ]]
    }; then
      # Login shells prepend system paths, which can push the entry back.
      local _rest=":''${PATH}:"
      # Adjacent duplicates share a colon, so one substitution pass can miss some.
      while [[ "$_rest" == *":''${_profile_bin}:"* ]]; do
        _rest="''${_rest//":''${_profile_bin}:"/:}"
      done
      _rest="''${_rest#:}"
      _rest="''${_rest%:}"
      export PATH="''${_profile_bin}''${_rest:+:''${_rest}}"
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
  unset -f _nix_agent_profile_init _nix_agent_profile_run
''
