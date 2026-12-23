<img src="assets/icon.svg" width="64" height="64" alt="">

# nix-agent-profile

Per-thread ephemeral Nix profiles for coding agents. A shell hook gives every agent thread its own
profile path and puts the profile's `bin` directory first in `PATH`. Packages an agent installs are
available to later commands in the same thread, do not affect other threads or the user's own
profile, and are deleted when the thread has been idle for a while.

## CLI

`nix-agent-profile <subcommand> [args...]` runs `nix profile <subcommand>` on the profile at
`$NIX_AGENT_PROFILE_PATH`:

```console
$ nix-agent-profile add nixpkgs#ripgrep
$ nix-agent-profile list
$ nix-agent-profile remove ripgrep
```

- Requires Nix 2.35+ (`nix profile add`). Packages are given as explicit flake references, as with
  `nix profile`. `--profile` is rejected.
- `add` (and its alias `install`) creates the missing profile directories with mode `0700`. Other
  subcommands do not create them.
- Subcommands that modify the profile hold a lock (`flock`), so parallel calls in one thread are
  safe.
- The command fails if `NIX_AGENT_PROFILE_PATH` is unset, or if the UID or thread directory is a
  symlink, not a directory, or owned by another user.

## NixOS module

```nix
{
  inputs.nix-agent-profile.url = "github:langsjo/nix-agent-profile";

  outputs =
    { nixpkgs, nix-agent-profile, ... }:
    {
      nixosConfigurations.host = nixpkgs.lib.nixosSystem {
        modules = [
          ./configuration.nix
          nix-agent-profile.nixosModules.default
          {
            services.nix-agent-profile = {
              enable = true;
              services = [ "my-agent" ];
            };
          }
        ];
      };
    };
}
```

`services` lists the systemd services that run agents. The module sets `SHELL` and `BASH_ENV` in
their environment. To set them yourself, disable the injection and merge `serviceEnvironment`:

```nix
{ config, ... }:
{
  services.nix-agent-profile = {
    enable = true;
    services = [ "my-agent" ];
    injectIntoServices = false;
  };

  systemd.services.my-agent.environment = config.services.nix-agent-profile.serviceEnvironment // {
    MY_VARIABLE = "value";
  };
}
```

Evaluation fails if a listed service is not defined or lacks these variables.

`threadIdCommand` is the executable that prints the thread ID. For example, to use `MY_AGENT_ID` and
fall back to one profile per working directory:

```nix
{ pkgs, ... }:
{
  services.nix-agent-profile.threadIdCommand = pkgs.writeShellScript "thread-id" ''
    printf '%s\n' "''${MY_AGENT_ID:-$PWD}"
  '';
}
```

The command runs without arguments each time a shell loads the hook, so it should be fast. Use
absolute store paths for the tools it calls, or `pkgs.writeShellApplication` with `runtimeInputs`.

Options under `services.nix-agent-profile`:

| Option | Default | Description |
| --- | --- | --- |
| `enable` | `false` | Enable the module. |
| `installPackage` | `true` | Add the CLI to `environment.systemPackages`. |
| `package` | this flake's package | CLI package to install. |
| `services` | `[ ]` | Services that run agents, without the `.service` suffix. |
| `injectIntoServices` | `true` | Set `serviceEnvironment` on the listed services. |
| `serviceEnvironment` | read-only | The `SHELL` and `BASH_ENV` values that activate the hook. |
| `baseDir` | `"/run/nix-agent-profile"` | Directory that holds all thread profiles. |
| `threadIdCommand` | script that prints `$T3CODE_THREAD_ID` | Executable that prints the thread ID: a package with `meta.mainProgram`, a single-file derivation, or an absolute path. Arguments are not supported. |
| `maxIdleAge` | `"3d"` | Idle time before a thread's profile is deleted: a positive integer followed by `m`, `h` or `d`. |
| `cleanupSchedule` | `"00/8:00"` | When to run the cleanup, as a systemd calendar expression. |

## Thread environment

The hook is a script in the Nix store. Non-interactive bash shells read it through `BASH_ENV`.
Interactive login shells do not read `BASH_ENV`, so `programs.bash.loginShellInit` sources it for
them. Interactive non-login shells run it on NixOS only when no parent shell has already loaded
`/etc/profile`; otherwise they inherit the parent's environment. `SHELL` is set to bash so that
agents start a shell that supports this.

Note: bash skips `BASH_ENV` when stdin is a socket and `SHLVL < 2`, reading `/etc/bashrc` instead.
Under normal systemd services this still activates the hook via `/etc/bashrc` and `/etc/profile`,
but if a service starts through a login shell that `exec`s the agent (leaving `__ETC_PROFILE_DONE=1`
with `SHLVL=0`), launch the agent directly from systemd or set `SHLVL=1` in the service environment.

In each of these shells, the hook runs `threadIdCommand` with `BASH_ENV` unset and stderr discarded.
Its stdout, without trailing newlines, is the thread ID. If the command succeeds and the ID is not
empty, the hook:

- Sets `NIX_AGENT_PROFILE_PATH` to `<baseDir>/<uid>/<hash>/profile`, where `<hash>` is the first 32
  hexadecimal characters of the thread ID's SHA-256 hash. The ID and hash are cached in the
  environment, so nested shells with the same ID do not compute the hash again.
- Moves the profile's `bin` directory to the front of `PATH`, without duplicates.
- Updates the thread directory's modification time if the directory exists. The hook never creates
  directories.

The hook prints nothing and does not change the exit status. If `threadIdCommand` fails or prints
nothing, the hook leaves the environment unchanged. It does not activate a profile whose UID or
thread directory is a symlink, not a directory, or owned by another user. If another thread's profile
is active in that case, the hook removes it from the environment.

## Cleanup

The `nix-agent-profile-cleanup` timer deletes thread directories whose modification time is older
than `maxIdleAge`, then removes empty UID directories. Starting a bash shell in a thread counts as
activity; a command that keeps running does not. The Nix garbage collector can remove the installed
packages from the store once their profile is deleted.

## Development

```console
$ nix flake check
$ nix fmt
```
