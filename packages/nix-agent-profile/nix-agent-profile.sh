#!@bash@/bin/bash
set -euo pipefail

usage() {
  printf '%s\n' \
    'Usage: nix-agent-profile <subcommand> [args...]' \
    '' \
    "Runs 'nix profile <subcommand>' on the profile at \$NIX_AGENT_PROFILE_PATH." \
    "Subcommands and arguments are those of 'nix profile', except --profile." \
    '' \
    'Examples:' \
    '  nix-agent-profile add nixpkgs#ripgrep' \
    '  nix-agent-profile list' \
    '  nix-agent-profile remove ripgrep'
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
NIX_BIN="$(type -P nix || true)"
NIX_BIN="${NIX_BIN:-@nix@/bin/nix}"

if [[ $# -eq 1 && ( "$1" == --help || "$1" == -h ) ]]; then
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

case "$subcmd" in
  add | install)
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
    ;;
esac

nix_cmd=(
  "$NIX_BIN" --extra-experimental-features "nix-command flakes"
  profile "$subcmd" --profile "$profile_path" "$@"
)

case "$subcmd" in
  add | install | remove | upgrade | rollback | wipe-history)
    if [[ -d "$thread_dir" ]]; then
      lock_file="$thread_dir/.lock"
      if [[ -L "$lock_file" ]]; then
        die "$lock_file is a symlink"
      fi
      if [[ -e "$lock_file" && ! -O "$lock_file" ]]; then
        die "$lock_file is not owned by the current user"
      fi
      exec "@flock@" -o -- "$lock_file" "${nix_cmd[@]}"
    fi
    ;;
esac

exec "${nix_cmd[@]}"
