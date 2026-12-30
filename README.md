<img src="assets/icon.svg" width="64" height="64" alt="">

# nix-agent-profile

Per-thread ephemeral Nix profiles for coding agents. A shell hook gives every agent thread its own
profile path and puts the profile's `bin` directory at the front of `PATH`. Packages an agent
installs are available to later commands in the same thread, do not affect other threads or the
user's own profile, and are deleted when the thread has been idle for a while. A project's dev shell
can be loaded into the thread in the same way.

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

### Dev shells

`nix-agent-profile develop [installable]` loads a dev shell into the thread. The arguments are those
of `nix print-dev-env`; without any, it uses the default dev shell of the flake in the current
directory.

```console
$ nix-agent-profile develop
$ nix-agent-profile develop .#ci
$ nix-agent-profile develop --clear
```

- A thread has one dev shell at a time. Running `develop` again replaces it, and `--clear` removes
  it. If it belongs to another Git working tree or flake, `develop` fails unless `--replace` is
  given, because other agents that share the thread ID may be using it.
- If the dev shell cannot be built or loaded, the active one stays in place.
- Its commands are available immediately. Its variables apply to shells started afterwards, so in
  `nix-agent-profile develop && make`, `make` does not see them.
- Its commands take precedence over packages installed with `add`.
- It applies to the whole thread, not only to the project directory.
- `shellHook` runs once, during `develop`, and the variables it exports are saved. Functions,
  aliases and shell options are not. `SHELL`, temporary directories and variables that only matter
  to a Nix build, such as `buildPhase`, are left out.
- Changes to the dev shell definition, and new commands in project directories that it adds to
  `PATH`, take effect when `develop` runs again.

### Forks

Subagents often share the thread ID, and with it the profile and dev shell, of the agent that
started them. `nix-agent-profile fork` gives one its own copy. It prints the path of a script that
activates the copy in the bash shell that sources it:

```console
$ nix-agent-profile fork
/run/nix-agent-profile/1000/5c0f…/activate
$ . /run/nix-agent-profile/1000/5c0f…/activate || exit
$ nix-agent-profile develop
```

- The fork starts with the packages and dev shell that are active when it is created. After that,
  changes to the fork and to the thread do not affect each other.
- An agent that runs each command in its own shell has to activate the fork in every command.
  Commands without it use the thread's profile. Nested shells inherit the fork.
- `|| exit` ends the shell if activation fails. After `&&`, only the next command would be skipped,
  and the others would use the thread's profile.
- `develop` replaces the copied dev shell without `--replace`, whichever project it is from.
- Running `fork` while a fork is active copies that fork.
- The profile's earlier generations are not copied, so `rollback` cannot go back past the fork.
- Activation fails if the shell's thread ID is not the one the fork was created with.
- Idle forks are deleted by the same [cleanup](#cleanup) as threads. Using a fork counts as activity
  for it.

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

The hook is installed as `/etc/nix-agent-profile/env.sh`, so a changed hook applies to running
services without restarting them. Non-interactive bash shells read it through `BASH_ENV`.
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
- Moves the `bin` directories of the dev shell and the profile, in that order, to the front of
  `PATH`, without duplicates. They are added even if they do not exist, because some agents restore
  a `PATH` saved when their session started.
- Loads the variables of the thread's dev shell. Nested shells keep the values they inherit until
  the thread or its dev shell changes.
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
