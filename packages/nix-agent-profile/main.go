// Command nix-agent-profile manages the Nix profile and dev shell of an agent
// thread.
package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
)

// Set at link time to store paths.
var (
	fallbackNix = "nix"
	bash        = "bash"
)

const profileVar = "NIX_AGENT_PROFILE_PATH"

const usage = `Usage: nix-agent-profile <subcommand> [args...]
       nix-agent-profile develop [--replace] [installable] | develop --clear
       nix-agent-profile fork

Runs 'nix profile <subcommand>' on the profile at $NIX_AGENT_PROFILE_PATH.
Subcommands and arguments are those of 'nix profile', except --profile.

'develop' loads a flake's dev shell, by default that of the current directory, into
the thread. Its commands are available immediately and its variables in shells
started afterwards. Run it again when the dev shell definition changes.
A dev shell of another project is only replaced with --replace. 'develop --clear'
removes it.

'fork' copies the active packages and dev shell to a separate profile and prints the
path of its activation script. Changes to the copy do not affect the thread. Use it in
a subagent that shares the thread. Start each command with '. <path> || exit'.

Examples:
  nix-agent-profile add nixpkgs#ripgrep
  nix-agent-profile list
  nix-agent-profile remove ripgrep
  nix-agent-profile develop
  nix-agent-profile fork
`

// exitError ends the program with a status and no message of its own.
type exitError int

func (e exitError) Error() string { return fmt.Sprintf("exit status %d", int(e)) }

func main() {
	err := run(os.Args[1:])
	var status exitError
	switch {
	case err == nil:
	case errors.As(err, &status):
		os.Exit(int(status))
	default:
		fmt.Fprintf(os.Stderr, "nix-agent-profile: error: %v\n", err)
		os.Exit(1)
	}
}

func isHelp(arg string) bool { return arg == "-h" || arg == "--help" }

func run(args []string) error {
	if len(args) == 0 {
		fmt.Fprint(os.Stderr, usage)
		return exitError(1)
	}
	subcommand, args := args[0], args[1:]
	if isHelp(subcommand) {
		fmt.Print(usage)
		return nil
	}
	if strings.HasPrefix(subcommand, "-") {
		return fmt.Errorf("expected a subcommand, got %s\n\n%s", subcommand, strings.TrimSuffix(usage, "\n"))
	}
	for _, arg := range args {
		if arg == "--profile" || strings.HasPrefix(arg, "--profile=") {
			return errors.New("--profile is not allowed; the profile is set by " + profileVar)
		}
	}
	if len(args) == 1 && isHelp(args[0]) {
		if subcommand == "develop" || subcommand == "fork" {
			fmt.Print(usage)
			return nil
		}
		return execNix(nixArgs("profile", subcommand, "--help"))
	}

	t, err := currentThread()
	if err != nil {
		return err
	}
	switch subcommand {
	case "develop":
		return t.develop(args)
	case "fork":
		return t.fork(args)
	case "add", "install":
		if err := t.create(); err != nil {
			return err
		}
	}

	nix := nixArgs(append([]string{"profile", subcommand, "--profile", t.profile}, args...)...)
	switch subcommand {
	case "add", "install", "remove", "upgrade", "rollback", "wipe-history":
		if isDir(t.dir) {
			unlock, err := t.lock()
			if err != nil {
				return err
			}
			defer unlock()
			cmd := exec.Command(findNix(), nix...)
			cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
			return newRunner().run(cmd)
		}
	}
	return execNix(nix)
}

func nixArgs(args ...string) []string {
	return append([]string{"--extra-experimental-features", "nix-command flakes"}, args...)
}

func execNix(args []string) error {
	nix := findNix()
	return fmt.Errorf("cannot run %s: %w", nix, syscall.Exec(nix, append([]string{"nix"}, args...), os.Environ()))
}

// findNix prefers the host's nix, so that the client matches its daemon and
// settings. A nix that comes from the thread's dev shell is not the host's.
func findNix() string {
	for _, dir := range filepath.SplitList(pathWithoutDevshell(os.Getenv("PATH"))) {
		if file := filepath.Join(dir, "nix"); filepath.IsAbs(file) && isCommand(file) {
			return file
		}
	}
	return fallbackNix
}

func pathWithoutDevshell(path string) string {
	profile := strings.TrimRight(os.Getenv(profileVar), "/")
	bin := filepath.Join(filepath.Dir(profile), "devshell", "bin")
	dirs := slices.DeleteFunc(strings.Split(path, ":"), func(dir string) bool { return dir == bin })
	return strings.Join(dirs, ":")
}

func isDir(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.IsDir()
}

// isCommand reports whether path is a file that the current user can execute.
func isCommand(path string) bool {
	const executable = 1
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular() && syscall.Access(path, executable) == nil
}

// runner runs child processes and passes on the signals that would otherwise end
// this process before it has cleaned up and released its lock.
type runner struct{ signals chan os.Signal }

func newRunner() runner {
	r := runner{make(chan os.Signal, 8)}
	for _, sig := range []os.Signal{syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP} {
		if !signal.Ignored(sig) {
			signal.Notify(r.signals, sig)
		}
	}
	return r
}

// run returns an exitError if the command fails or a signal arrives.
func (r runner) run(cmd *exec.Cmd) error {
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	var received syscall.Signal
	for {
		select {
		case sig := <-r.signals:
			received = sig.(syscall.Signal)
			// Fails only if the process has already ended.
			_ = cmd.Process.Signal(sig)
		case err := <-done:
			if received != 0 {
				return interrupted(received)
			}
			var exit *exec.ExitError
			if !errors.As(err, &exit) {
				return err
			}
			if status := exit.Sys().(syscall.WaitStatus); status.Signaled() {
				return exitError(128 + int(status.Signal()))
			}
			return exitError(exit.ExitCode())
		}
	}
}

// interrupted is the error for a signal sent to this process.
func interrupted(sig syscall.Signal) error {
	return fmt.Errorf("%w: %w", errInterrupted, exitError(128+int(sig)))
}

var errInterrupted = errors.New("interrupted")

// writeFile creates a file that must not exist yet.
func writeFile(path string, mode os.FileMode, write func(io.Writer) error) error {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	return errors.Join(write(file), file.Close())
}
