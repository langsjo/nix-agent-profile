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
| `threadIdEnvVars` | `[ "T3CODE_THREAD_ID" ]` | Variables that may hold the thread ID. The first non-empty one is used. |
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

For each shell with a thread ID in its environment, the hook:

- Sets `NIX_AGENT_PROFILE_PATH` to `<baseDir>/<uid>/<hash>/profile`, where `<hash>` is the first 32
  hexadecimal characters of the thread ID's SHA-256 hash. The hash is cached in the environment for
  nested shells.
- Moves the profile's `bin` directory to the front of `PATH`, without duplicates.
- Updates the thread directory's modification time if the directory exists. The hook never creates
  directories.

The hook prints nothing and does not change the exit status. Without a thread ID, or if the UID or
thread directory is a symlink, not a directory, or owned by another user, it leaves the environment
unchanged.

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
