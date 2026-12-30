package main

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
)

// Set by the shell hook. It uses the directory named by hashVar for as long as
// the thread ID is that in tidVar, which is how a fork is selected.
const (
	tidVar  = "_NIX_AGENT_PROFILE_TID"
	hashVar = "_NIX_AGENT_PROFILE_HASH"
)

// fork copies the active profile and dev shell to a new directory next to that
// of the thread, and prints the path of the script that activates the copy.
func (t thread) fork(args []string) error {
	if len(args) > 0 {
		return errors.New("fork takes no arguments")
	}
	tid, hook := os.Getenv(tidVar), os.Getenv("BASH_ENV")
	if tid == "" || hook == "" {
		return errors.New("fork needs the shell hook, but it is not active in this shell")
	}

	random := make([]byte, 16)
	if _, err := rand.Read(random); err != nil {
		return err
	}
	id := hex.EncodeToString(random)
	dir := filepath.Join(t.uidDir, id)
	f := thread{profile: filepath.Join(dir, filepath.Base(t.profile)), dir: dir, uidDir: t.uidDir}

	if isDir(t.dir) {
		unlock, err := t.lock()
		if err != nil {
			return err
		}
		defer unlock()
	}
	if err := f.create(); err != nil {
		return err
	}
	activate := filepath.Join(f.dir, "activate")
	err := t.copyTo(f)
	if err == nil {
		err = os.WriteFile(activate, []byte(activateScript(f, id, tid, hook)), 0o600)
	}
	if err != nil {
		return errors.Join(err, os.RemoveAll(f.dir))
	}
	fmt.Fprintf(os.Stderr, "nix-agent-profile: created a separate copy of the active packages and dev shell. "+
		"Make this the first line of every command that uses it:\n  . %s || exit\n", quote(activate))
	fmt.Println(activate)
	return nil
}

// copyTo copies the current generation of the profile and the dev shell to f.
func (t thread) copyTo(f thread) error {
	r := newRunner()
	if err := copyRoot(r, t.profile, f.profile); err != nil {
		return err
	}

	name, err := os.Readlink(filepath.Join(t.dir, "devshell"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	from, to := filepath.Join(t.dir, name), filepath.Join(f.dir, name)
	if err := os.Mkdir(to, 0o700); err != nil {
		return err
	}
	if err := copyRoot(r, filepath.Join(from, "gcroot"), filepath.Join(to, "gcroot")); err != nil {
		return err
	}
	// The project is left out, because no other agent depends on the dev shell
	// of a fork, so any project may replace it.
	if err := copyFile(filepath.Join(from, "env"), filepath.Join(to, "env")); err != nil {
		return err
	}
	if err := copyCommands(filepath.Join(from, "bin"), filepath.Join(to, "bin")); err != nil {
		return err
	}
	return f.activateDevshell(to)
}

// copyRoot makes a Nix profile at to with the current generation of the one at
// from, if that exists. Nix has to do this, because it only keeps store paths
// alive for links that it has registered.
func copyRoot(r runner, from, to string) error {
	store, err := filepath.EvalSymlinks(from)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	cmd := exec.Command(findNix(), nixArgs("build", "--no-link", "--profile", to, store)...)
	cmd.Stdout, cmd.Stderr = os.Stderr, os.Stderr
	err = r.run(cmd)
	if err != nil && !errors.Is(err, errInterrupted) {
		return fmt.Errorf("cannot copy %s: %v", from, err)
	}
	return err
}

// copyCommands copies a directory made by collectCommands.
func copyCommands(from, to string) error {
	if err := os.Mkdir(to, 0o700); err != nil {
		return err
	}
	entries, err := os.ReadDir(from)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		source, target := filepath.Join(from, entry.Name()), filepath.Join(to, entry.Name())
		if entry.Type()&fs.ModeSymlink == 0 {
			err = copyFile(source, target)
		} else if source, err = os.Readlink(source); err == nil {
			err = os.Symlink(source, target)
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func copyFile(from, to string) error {
	source, err := os.Open(from)
	if err != nil {
		return err
	}
	defer source.Close()
	info, err := source.Stat()
	if err != nil {
		return err
	}
	return writeFile(to, info.Mode().Perm(), func(w io.Writer) error {
		_, err := io.Copy(w, source)
		return err
	})
}

// activateScript returns bash code that switches a shell to f. It fails if the
// hook did not select f, so that 'activate || exit' keeps the commands after it from
// running with the profile of the thread.
func activateScript(f thread, id, tid, hook string) string {
	return fmt.Sprintf(`export %s=%s %s=%s
. %s
if [[ "${%s:-}" != %s ]]; then
  echo "nix-agent-profile: error: cannot activate this fork, because it belongs to another thread or its directory is unsafe" >&2
  return 1
fi
`, tidVar, quote(tid), hashVar, id, quote(hook), profileVar, quote(f.profile))
}
