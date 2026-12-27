#!@bash@/bin/bash
set -euo pipefail

usage() {
  printf '%s\n' \
    'Usage: nix-agent-profile <subcommand> [args...]' \
    '' \
    '       nix-agent-profile develop [installable] | develop --clear' \
    '' \
    "Runs 'nix profile <subcommand>' on the profile at \$NIX_AGENT_PROFILE_PATH." \
    "Subcommands and arguments are those of 'nix profile', except --profile." \
    '' \
    "'develop' loads a flake's dev shell, by default that of the current directory, into" \
    'the thread. Its commands are available immediately and its variables in shells' \
    'started afterwards. Run it again when the dev shell definition changes.' \
    "'develop --clear' removes it." \
    '' \
    'Examples:' \
    '  nix-agent-profile add nixpkgs#ripgrep' \
    '  nix-agent-profile list' \
    '  nix-agent-profile remove ripgrep' \
    '  nix-agent-profile develop'
}

die() {
  printf 'nix-agent-profile: error: %s\n' "$1" >&2
  exit 1
}

# -O and -d follow symlinks, so symlinks are rejected separately.
is_own_dir() {
  [[ ! -L "$1" && -d "$1" && -O "$1" ]]
}

check_existing_dir() {
  if [[ -L "$1" ]]; then
    die "$1 is a symlink"
  fi
  if [[ -e "$1" ]] && ! is_own_dir "$1"; then
    die "$1 is not a directory owned by the current user"
  fi
}

create_private_dir() {
  local err
  if [[ ! -e "$1" ]]; then
    # A concurrent call may create the directory first; that is fine if it is ours.
    if ! err="$(@mkdir@ -m 0700 -- "$1" 2>&1)" && ! is_own_dir "$1"; then
      die "cannot create $1: $err"
    fi
  fi
  is_own_dir "$1" || die "$1 is not a directory owned by the current user"
}

create_base_dir() {
  local err
  [[ ! -L "$1" && -d "$1" ]] && return
  if [[ -e "$1" || -L "$1" ]]; then
    die "$1 is not a directory"
  fi
  err="$(@mkdir@ -p -- "$1" 2>&1)" || die "cannot create $1: $err"
}

create_thread_dir() {
  local base_dir err
  base_dir="$(@dirname@ -- "$uid_dir")"
  create_base_dir "$base_dir"
  create_private_dir "$uid_dir"
  if [[ ! -e "$thread_dir" ]]; then
    # Cleanup may remove an empty UID directory between the two mkdir calls; retry once.
    if ! err="$(@mkdir@ -m 0700 -- "$thread_dir" 2>&1)" && ! is_own_dir "$thread_dir"; then
      if [[ ! -d "$uid_dir" ]]; then
        create_private_dir "$uid_dir"
        create_private_dir "$thread_dir"
      else
        die "cannot create $thread_dir: $err"
      fi
    fi
  fi
  is_own_dir "$thread_dir" || die "$thread_dir is not a directory owned by the current user"
}

check_lock_file() {
  if [[ -L "$lock_file" ]]; then
    die "$lock_file is a symlink"
  fi
  if [[ -e "$lock_file" && ! -O "$lock_file" ]]; then
    die "$lock_file is not owned by the current user"
  fi
}

# Prints PATH without the thread's dev shell.
path_without_devshell() {
  local path=":$PATH:" bin="${NIX_AGENT_PROFILE_PATH:-}"
  bin="${bin%/profile}/devshell/bin"
  while [[ "$path" == *":$bin:"* ]]; do
    path="${path//":$bin:"/:}"
  done
  path="${path#:}"
  printf '%s' "${path%:}"
}

# Variables that only matter to the shell or build that set them.
is_transient_var() {
  case "$1" in
    PATH | SHELL | SHLVL | SHELLOPTS | BASH* | _ | PWD | OLDPWD | IFS | UID | EUID | PPID) ;;
    NIX_AGENT_PROFILE_* | _NIX_AGENT_PROFILE_*) ;;
    NIX_BUILD_TOP | HOST_PATH | CONFIG_SHELL | __structuredAttrs | allowSubstitutes) ;;
    builder | name | out | outputs | phases | preferLocalBuild | shell | shellHook | stdenv | system) ;;
    buildCommand | buildPhase | installPhase | passAsFile | patches | strictDeps) ;;
    buildInputs | nativeBuildInputs | propagatedBuildInputs | propagatedNativeBuildInputs) ;;
    depsBuildBuild | depsBuildBuildPropagated | depsBuildTarget | depsBuildTargetPropagated) ;;
    depsHostHost | depsHostHostPropagated | depsTargetTarget | depsTargetTargetPropagated) ;;
    configureFlags | cmakeFlags | mesonFlags | doCheck | doInstallCheck | dontAddDisableDepTrack) ;;
    *) return 1 ;;
  esac
}

# Fills $1 with the commands found in the directories of the PATH value $2.
collect_commands() {
  local bin_dir="$1" store_dir dir file name i
  local -a dirs links=()
  local -A seen=()
  store_dir="$(@readlink@ -f -- "$new_dir/gcroot")"
  store_dir="$(@dirname@ -- "$store_dir")"
  @mkdir@ -- "$bin_dir"
  shopt -s nullglob dotglob
  IFS=: read -r -d '' -a dirs < <(printf '%s:\0' "$2") || true
  for dir in "${dirs[@]}"; do
    [[ -n "$dir" ]] || continue
    [[ "$dir" == /* ]] || dir="$PWD/$dir"
    for file in "$dir"/*; do
      name="${file##*/}"
      [[ -z "${seen["x$name"]:-}" && -f "$file" && -x "$file" ]] || continue
      seen["x$name"]=1
      if [[ "$file" == "$store_dir"/* ]]; then
        links+=("$file")
      else
        # Commands such as the python of a virtual environment locate their files
        # relative to the path they are run from, so a symlink would break them.
        printf "#!/bin/sh\nexec '%s' \"\$@\"\n" "${file//\'/\'\\\'\'}" >"$bin_dir/$name"
        @chmod@ 0700 -- "$bin_dir/$name"
      fi
    done
  done
  shopt -u nullglob dotglob
  for ((i = 0; i < ${#links[@]}; i += 500)); do
    @ln@ -s -t "$bin_dir" -- "${links[@]:i:500}"
  done
  command_count="${#seen[@]}"
}

remove_devshells() {
  local keep="$1" dir
  for dir in "$thread_dir"/devshell.*; do
    if [[ "$dir" != "$keep" && ( -e "$dir" || -L "$dir" ) ]]; then
      @rm@ -rf -- "$dir"
    fi
  done
}

develop() {
  local arg rc_file capture_dir script entry name value quoted dev_path
  local begin=/nix-agent-profile-path-begin end=/nix-agent-profile-path-end
  local -A base_env=()

  if [[ $# -eq 1 && "$1" == --clear ]]; then
    [[ -d "$thread_dir" ]] || return 0
    check_lock_file
    exec 9>>"$lock_file"
    @flock@ 9
    @rm@ -f -- "$thread_dir/devshell"
    remove_devshells ""
    return 0
  fi
  for arg in "$@"; do
    case "$arg" in
      --clear) die "--clear cannot be combined with other arguments" ;;
      --json | --redirect) die "$arg is not supported by develop" ;;
      -c | --command | --command=*)
        die "develop does not run commands; use 'nix develop' for that, or run the command afterwards"
        ;;
    esac
  done

  create_thread_dir
  check_lock_file
  exec 9>>"$lock_file"
  @flock@ 9

  # Undo the dev shell loaded into this process, or variables that are the same
  # in the one being built would look like part of the original environment.
  eval "${_NIX_AGENT_PROFILE_DEVSHELL_RESTORE:-}"
  unset _NIX_AGENT_PROFILE_DEVSHELL _NIX_AGENT_PROFILE_DEVSHELL_RESTORE BASH_ENV
  PATH="$(path_without_devshell)"

  while IFS= read -r name; do
    if [[ -n "${!name+x}" ]]; then
      base_env["$name"]="${!name}"
    fi
  done < <(compgen -e)

  new_dir="$(@mktemp@ -d -- "$thread_dir/devshell.XXXXXX")"
  trap '@rm@ -rf -- "$new_dir"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  capture_dir="$new_dir/capture"
  rc_file="$capture_dir/rc"
  @mkdir@ -- "$capture_dir" "$capture_dir/tmp"

  # Background processes started by nix or shellHook must not hold the lock.
  "$NIX_BIN" --extra-experimental-features "nix-command flakes" \
    print-dev-env --profile "$new_dir/gcroot" "$@" >"$rc_file" 9>&- \
    || die "cannot build the dev shell; the active one is unchanged"

  # Uses only builtins after loading the dev shell, which may define functions
  # or library paths that break other commands.
  # shellcheck disable=SC2016
  printf -v script '%s\n' \
    "builtin source ${rc_file@Q} >&2" \
    'builtin set +eu' \
    'while IFS= builtin read -r _nap_name; do' \
    '  if [[ -n "${!_nap_name+x}" ]]; then' \
    '    builtin printf "%s=%s\0" "$_nap_name" "${!_nap_name}"' \
    '  fi' \
    "done < <(builtin compgen -e) >${capture_dir@Q}/env" \
    "builtin printf done >${capture_dir@Q}/done"
  # shellHook commonly ends in a failing test, so the exit status is not an error.
  # The markers around PATH separate the entries that the dev shell adds.
  PATH="$begin:$PATH:$end" TMPDIR="$capture_dir/tmp" \
    @bash@/bin/bash --noprofile --norc -c "$script" </dev/null >&2 9>&- || true
  [[ -e "$capture_dir/done" ]] \
    || die "shellHook ended the shell before it was loaded; the active dev shell is unchanged"

  printf '# %s\n' "${new_dir##*/}" >"$new_dir/env"
  dev_path=""
  while IFS= read -r -d '' entry; do
    name="${entry%%=*}"
    value="${entry#*=}"
    if [[ "$name" == PATH ]]; then
      dev_path=":$value:"
    fi
    if is_transient_var "$name" || [[ "$value" == "$capture_dir"* ]]; then
      continue
    fi
    if [[ -n "${base_env["$name"]+x}" && "${base_env["$name"]}" == "$value" ]]; then
      continue
    fi
    printf -v quoted '%q' "$value"
    printf '_nix_agent_profile_set %s %s\n' "$name" "$quoted" >>"$new_dir/env"
  done <"$capture_dir/env"

  if [[ "$dev_path" == *":$begin:"*":$end:"* ]]; then
    dev_path="${dev_path%%":$begin:"*}:${dev_path#*":$end:"}"
  fi
  collect_commands "$new_dir/bin" "$dev_path"
  @rm@ -rf -- "$capture_dir"

  # A rename replaces the previous link atomically.
  @ln@ -s -- "${new_dir##*/}" "$new_dir/link"
  @mv@ -T -- "$new_dir/link" "$thread_dir/devshell"
  trap - EXIT
  remove_devshells "$new_dir"
  printf 'nix-agent-profile: dev shell loaded: %s commands are available now; variables apply to shells started from now on\n' \
    "$command_count" >&2
}

if [[ $# -eq 0 ]]; then
  usage >&2
  exit 1
fi

case "$1" in
  -h | --help)
    usage
    exit 0
    ;;
  -*)
    printf 'nix-agent-profile: error: expected a subcommand, got %s\n\n' "$1" >&2
    usage >&2
    exit 1
    ;;
esac

subcmd="$1"
shift

for arg in "$@"; do
  case "$arg" in
    --profile | --profile=*)
      die "--profile is not allowed; the profile is set by NIX_AGENT_PROFILE_PATH"
      ;;
  esac
done

# The host's nix takes precedence so that the client matches its daemon and settings.
NIX_BIN="$(PATH="$(path_without_devshell)"; type -P nix || true)"
NIX_BIN="${NIX_BIN:-@nix@/bin/nix}"

if [[ $# -eq 1 && ( "$1" == --help || "$1" == -h ) ]]; then
  if [[ "$subcmd" == develop ]]; then
    usage
    exit 0
  fi
  exec "$NIX_BIN" --extra-experimental-features "nix-command flakes" profile "$subcmd" --help
fi

profile_path="${NIX_AGENT_PROFILE_PATH:-}"
[[ -n "$profile_path" ]] || die "NIX_AGENT_PROFILE_PATH is not set"
[[ "$profile_path" == /* ]] || die "NIX_AGENT_PROFILE_PATH must be an absolute path: $profile_path"
while [[ "$profile_path" == */ ]]; do
  profile_path="${profile_path%/}"
done
[[ -n "$profile_path" ]] || die "NIX_AGENT_PROFILE_PATH must not be the root directory"

thread_dir="$(@dirname@ -- "$profile_path")"
uid_dir="$(@dirname@ -- "$thread_dir")"
if [[ "$thread_dir" == "/" || "$uid_dir" == "/" ]]; then
  die "NIX_AGENT_PROFILE_PATH must have distinct UID and thread directories: $profile_path"
fi

# The base directory is world-writable, so another user may have created these paths.
check_existing_dir "$uid_dir"
check_existing_dir "$thread_dir"

lock_file="$thread_dir/.lock"

case "$subcmd" in
  develop)
    develop "$@"
    exit 0
    ;;
  add | install)
    create_thread_dir
    ;;
esac

nix_cmd=(
  "$NIX_BIN" --extra-experimental-features "nix-command flakes"
  profile "$subcmd" --profile "$profile_path" "$@"
)

case "$subcmd" in
  add | install | remove | upgrade | rollback | wipe-history)
    if [[ -d "$thread_dir" ]]; then
      check_lock_file
      exec "@flock@" -o -- "$lock_file" "${nix_cmd[@]}"
    fi
    ;;
esac

exec "${nix_cmd[@]}"
