package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// Set by the shell hook while a dev shell is loaded. The second one holds bash
// code that restores the variables the dev shell replaced.
const (
	devshellVar = "_NIX_AGENT_PROFILE_DEVSHELL"
	restoreVar  = "_NIX_AGENT_PROFILE_DEVSHELL_RESTORE"
)

// These mark the original PATH, to separate it from what a dev shell adds.
const (
	pathBegin = "/nix-agent-profile-path-begin"
	pathEnd   = "/nix-agent-profile-path-end"
)

// dumpEnv is bash code that writes the exported variables as NAME=VALUE entries,
// each followed by a NUL. It uses only builtins, because a dev shell may define
// functions or library paths that break other commands.
const dumpEnv = `
builtin set +eu
while IFS= builtin read -r _nap_name; do
  if [[ -n "${!_nap_name+x}" ]]; then
    builtin printf '%s=%s\0' "$_nap_name" "${!_nap_name}"
  fi
done < <(builtin compgen -e)`

var identifier = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

// transientVars only matter to the shell or build that sets them.
var transientVars = map[string]bool{}

func init() {
	for name := range strings.FieldsSeq(`
		PATH SHELL SHLVL SHELLOPTS _ PWD OLDPWD IFS UID EUID PPID
		NIX_BUILD_TOP HOST_PATH CONFIG_SHELL __structuredAttrs allowSubstitutes
		builder name out outputs phases preferLocalBuild shell shellHook stdenv system
		buildCommand buildPhase installPhase passAsFile patches strictDeps
		buildInputs nativeBuildInputs propagatedBuildInputs propagatedNativeBuildInputs
		depsBuildBuild depsBuildBuildPropagated depsBuildTarget depsBuildTargetPropagated
		depsHostHost depsHostHostPropagated depsTargetTarget depsTargetTargetPropagated
		configureFlags cmakeFlags mesonFlags doCheck doInstallCheck dontAddDisableDepTrack
	`) {
		transientVars[name] = true
	}
}

func isTransient(name string) bool {
	return transientVars[name] ||
		strings.HasPrefix(name, "BASH") ||
		strings.HasPrefix(name, "NIX_AGENT_PROFILE_") ||
		strings.HasPrefix(name, "_NIX_AGENT_PROFILE_")
}

type environment map[string]string

func parseEnv(entries []string) environment {
	env := environment{}
	for _, entry := range entries {
		if name, value, ok := strings.Cut(entry, "="); ok {
			env[name] = value
		}
	}
	return env
}

func (env environment) entries() []string {
	var entries []string
	for name, value := range env {
		entries = append(entries, name+"="+value)
	}
	return entries
}

// quote returns s as a single word for POSIX shells.
func quote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func (t thread) develop(args []string) error {
	if len(args) == 1 && args[0] == "--clear" {
		return t.clearDevshell()
	}
	nixArguments := slices.DeleteFunc(slices.Clone(args), func(arg string) bool { return arg == "--replace" })
	replace := len(nixArguments) < len(args)
	args = nixArguments
	for _, arg := range args {
		switch {
		case arg == "--clear":
			return errors.New("--clear cannot be combined with other arguments")
		case arg == "--json" || arg == "--redirect":
			return fmt.Errorf("%s is not supported by develop", arg)
		case arg == "-c" || arg == "--command" || strings.HasPrefix(arg, "--command="):
			return errors.New("develop does not run commands; use 'nix develop' for that, or run the command afterwards")
		}
	}

	if err := t.create(); err != nil {
		return err
	}
	unlock, err := t.lock()
	if err != nil {
		return err
	}
	defer unlock()

	project, err := projectDir(args)
	if err != nil {
		return err
	}
	if !replace {
		if err := t.checkProject(project); err != nil {
			return err
		}
	}

	r := newRunner()
	base, err := originalEnv(r)
	if err != nil {
		return err
	}
	dir, err := os.MkdirTemp(t.dir, "devshell.")
	if err != nil {
		return err
	}
	count, err := buildDevshell(r, base, dir, args)
	if err == nil {
		err = os.WriteFile(filepath.Join(dir, "project"), []byte(project), 0o600)
	}
	if err == nil {
		err = t.activateDevshell(dir)
	}
	if err != nil {
		return errors.Join(err, os.RemoveAll(dir))
	}
	fmt.Fprintf(os.Stderr, "nix-agent-profile: dev shell loaded: %d commands are available now; "+
		"variables apply to shells started from now on\n", count)
	return t.removeDevshells(dir)
}

func (t thread) clearDevshell() error {
	if !isDir(t.dir) {
		return nil
	}
	unlock, err := t.lock()
	if err != nil {
		return err
	}
	defer unlock()
	if err := os.Remove(filepath.Join(t.dir, "devshell")); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return t.removeDevshells("")
}

// activateDevshell replaces the link to the active dev shell atomically.
func (t thread) activateDevshell(dir string) error {
	link := filepath.Join(dir, "link")
	if err := os.Symlink(filepath.Base(dir), link); err != nil {
		return err
	}
	return os.Rename(link, filepath.Join(t.dir, "devshell"))
}

// removeDevshells removes all dev shells except keep, including those left by
// calls that were killed.
func (t thread) removeDevshells(keep string) error {
	entries, err := os.ReadDir(t.dir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		path := filepath.Join(t.dir, entry.Name())
		if strings.HasPrefix(entry.Name(), "devshell.") && path != keep {
			err = errors.Join(err, os.RemoveAll(path))
		}
	}
	return err
}

// originalEnv returns the environment without the dev shell that is loaded into
// it. Otherwise, variables that are the same in the next dev shell would look
// like part of the original environment.
func originalEnv(r runner) (environment, error) {
	env := parseEnv(os.Environ())
	env["PATH"] = pathWithoutDevshell(env["PATH"])
	restore := env[restoreVar]
	for _, name := range []string{"BASH_ENV", devshellVar, restoreVar} {
		delete(env, name)
	}
	if restore == "" {
		return env, nil
	}

	var out bytes.Buffer
	cmd := bashCommand(env, restore+dumpEnv)
	cmd.Stdout = &out
	if err := r.run(cmd); err != nil {
		return nil, fmt.Errorf("cannot unload the active dev shell: %w", err)
	}
	restored := parseEnv(strings.Split(out.String(), "\x00"))
	// Bash cannot represent other names, so they are missing from its output.
	maps.DeleteFunc(env, func(name, _ string) bool { return identifier.MatchString(name) })
	maps.Copy(restored, env)
	return restored, nil
}

func bashCommand(env environment, script string) *exec.Cmd {
	cmd := exec.Command(bash, "--noprofile", "--norc", "-c", script)
	cmd.Env = env.entries()
	cmd.Stderr = os.Stderr
	return cmd
}

// buildDevshell fills dir with the dev shell selected by args and returns the
// number of its commands.
func buildDevshell(r runner, base environment, dir string, args []string) (int, error) {
	capture := filepath.Join(dir, "capture")
	tmp := filepath.Join(capture, "tmp")
	if err := os.MkdirAll(tmp, 0o700); err != nil {
		return 0, err
	}
	rcFile := filepath.Join(capture, "rc")
	gcroot := filepath.Join(dir, "gcroot")

	err := writeFile(rcFile, 0o600, func(rc io.Writer) error {
		cmd := exec.Command(findNix(), nixArgs(append([]string{"print-dev-env", "--profile", gcroot}, args...)...)...)
		cmd.Env = base.entries()
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, rc, os.Stderr
		return r.run(cmd)
	})
	if errors.Is(err, errInterrupted) {
		return 0, err
	}
	if err != nil {
		return 0, errors.New("cannot build the dev shell; the active one is unchanged")
	}

	env, err := loadDevshell(r, base, capture, rcFile, tmp)
	if err != nil {
		return 0, err
	}
	err = writeFile(filepath.Join(dir, "env"), 0o600, func(w io.Writer) error {
		_, err := io.WriteString(w, envFile(filepath.Base(dir), base, env, capture))
		return err
	})
	if err != nil {
		return 0, err
	}

	store, err := filepath.EvalSymlinks(gcroot)
	if err != nil {
		return 0, err
	}
	count, err := collectCommands(filepath.Join(dir, "bin"), filepath.Dir(store), addedPath(env["PATH"]))
	if err != nil {
		return 0, err
	}
	return count, os.RemoveAll(capture)
}

// loadDevshell returns the environment after running the script that sets up the
// dev shell, including its shellHook.
func loadDevshell(r runner, base environment, capture, rcFile, tmp string) (environment, error) {
	envFile, doneFile := filepath.Join(capture, "env"), filepath.Join(capture, "done")
	env := maps.Clone(base)
	env["PATH"] = pathBegin + ":" + base["PATH"] + ":" + pathEnd
	env["TMPDIR"] = tmp
	cmd := bashCommand(env, "builtin source "+quote(rcFile)+
		dumpEnv+" >"+quote(envFile)+
		"\nbuiltin printf done >"+quote(doneFile))
	cmd.Stdout = os.Stderr

	// The exit status says nothing about whether the dev shell was loaded.
	var status exitError
	if err := r.run(cmd); errors.Is(err, errInterrupted) || err != nil && !errors.As(err, &status) {
		return nil, err
	}
	if _, err := os.Stat(doneFile); err != nil {
		return nil, errors.New("shellHook ended the shell before it was loaded; the active dev shell is unchanged")
	}
	dump, err := os.ReadFile(envFile)
	if err != nil {
		return nil, err
	}
	return parseEnv(strings.Split(string(dump), "\x00")), nil
}

// envFile returns the script with which the shell hook loads the variables that
// differ from base. Its first line identifies the dev shell.
func envFile(id string, base, env environment, capture string) string {
	var script strings.Builder
	fmt.Fprintf(&script, "# %s\n", id)
	for _, name := range slices.Sorted(maps.Keys(env)) {
		value := env[name]
		original, exists := base[name]
		if isTransient(name) || strings.HasPrefix(value, capture) || exists && value == original {
			continue
		}
		fmt.Fprintf(&script, "_nix_agent_profile_set %s %s\n", name, quote(value))
	}
	return script.String()
}

// addedPath returns the directories of path outside the marked original PATH. If
// the dev shell removed the markers, it has replaced PATH, and all of it counts.
func addedPath(path string) []string {
	dirs := strings.Split(path, ":")
	begin, end := slices.Index(dirs, pathBegin), slices.Index(dirs, pathEnd)
	if begin >= 0 && end > begin {
		dirs = slices.Delete(dirs, begin, end+1)
	}
	return dirs
}

// collectCommands fills binDir with the commands found in dirs, of which earlier
// ones take precedence, and returns their number.
func collectCommands(binDir, store string, dirs []string) (int, error) {
	if err := os.Mkdir(binDir, 0o700); err != nil {
		return 0, err
	}
	cwd, err := os.Getwd()
	if err != nil {
		return 0, err
	}
	seen := map[string]bool{}
	for _, dir := range dirs {
		if dir == "" {
			continue
		}
		if !filepath.IsAbs(dir) {
			dir = filepath.Join(cwd, dir)
		}
		// PATH may name directories that are missing or unreadable.
		entries, _ := os.ReadDir(dir)
		for _, entry := range entries {
			name := entry.Name()
			file := strings.TrimRight(dir, "/") + "/" + name
			if seen[name] || !isCommand(file) {
				continue
			}
			seen[name] = true
			if err := addCommand(filepath.Join(binDir, name), store, file); err != nil {
				return 0, err
			}
		}
	}
	return len(seen), nil
}

func addCommand(path, store, file string) error {
	if strings.HasPrefix(filepath.Clean(file), store+"/") {
		return os.Symlink(file, path)
	}
	// Commands such as the python of a virtual environment locate their files
	// relative to the path they are run from, so a symlink would break them.
	return writeFile(path, 0o700, func(w io.Writer) error {
		_, err := fmt.Fprintf(w, "#!/bin/sh\nexec %s \"$@\"\n", quote(file))
		return err
	})
}
