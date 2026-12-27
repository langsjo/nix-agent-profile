package main

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// thread holds the paths of an agent thread: <base>/<uid>/<thread>/profile.
type thread struct {
	profile string
	dir     string
	uidDir  string
}

func currentThread() (thread, error) {
	profile := os.Getenv(profileVar)
	if profile == "" {
		return thread{}, errNoProfile()
	}
	if !filepath.IsAbs(profile) {
		return thread{}, fmt.Errorf("%s must be an absolute path: %s", profileVar, profile)
	}
	profile = strings.TrimRight(profile, "/")
	if profile == "" {
		return thread{}, errors.New(profileVar + " must not be the root directory")
	}
	t := thread{profile: profile, dir: filepath.Dir(profile)}
	t.uidDir = filepath.Dir(t.dir)
	if t.dir == "/" || t.uidDir == "/" {
		return thread{}, fmt.Errorf("%s must have distinct UID and thread directories: %s", profileVar, profile)
	}

	// The base directory is world-writable, so another user may have created
	// these paths.
	for _, dir := range []string{t.uidDir, t.dir} {
		if err := checkOwnDir(dir); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return thread{}, err
		}
	}
	return t, nil
}

// errNoProfile explains why the shell hook has not selected a profile. The hook
// itself has to stay silent.
func errNoProfile() error {
	if os.Getenv("BASH_ENV") == "" {
		return errors.New(profileVar + " is not set, because the shell hook is not active: BASH_ENV is not set.\n" +
			"Shells have a thread profile only in services listed in services.nix-agent-profile.services.")
	}
	return errors.New(profileVar + " is not set, so this shell has no thread profile.\n" +
		"The thread ID command (services.nix-agent-profile.threadIdCommand) may have failed or printed nothing.")
}

func isOwn(info fs.FileInfo) bool {
	return int(info.Sys().(*syscall.Stat_t).Uid) == os.Geteuid()
}

func checkOwnDir(path string) error {
	info, err := os.Lstat(path)
	switch {
	case err != nil:
		return err
	case info.Mode()&fs.ModeSymlink != 0:
		return fmt.Errorf("%s is a symlink", path)
	case !info.IsDir() || !isOwn(info):
		return fmt.Errorf("%s is not a directory owned by the current user", path)
	}
	return nil
}

// createOwnDir accepts an existing directory of the current user, which a
// concurrent call may have created.
func createOwnDir(path string) error {
	if err := os.Mkdir(path, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	return checkOwnDir(path)
}

// create creates the missing directories of the thread.
func (t thread) create() error {
	base := filepath.Dir(t.uidDir)
	info, err := os.Lstat(base)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		if err := os.MkdirAll(base, 0o777); err != nil {
			return err
		}
	case err != nil:
		return err
	case !info.IsDir():
		return fmt.Errorf("%s is not a directory", base)
	}

	// Cleanup may remove an empty UID directory before the thread directory is
	// created in it, so this is tried twice.
	for range 2 {
		if err := createOwnDir(t.uidDir); err != nil {
			return err
		}
		if err = createOwnDir(t.dir); !errors.Is(err, fs.ErrNotExist) {
			return err
		}
	}
	return err
}

// lock waits for the exclusive lock of the thread. Child processes do not
// inherit it, so one that keeps running in the background does not hold it.
func (t thread) lock() (unlock func(), err error) {
	path := filepath.Join(t.dir, ".lock")
	file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW, 0o600)
	if errors.Is(err, syscall.ELOOP) {
		return nil, fmt.Errorf("%s is a symlink", path)
	}
	if err != nil {
		return nil, err
	}
	info, err := file.Stat()
	if err == nil && !isOwn(info) {
		err = fmt.Errorf("%s is not owned by the current user", path)
	}
	for err == nil {
		err = syscall.Flock(int(file.Fd()), syscall.LOCK_EX)
		if err == nil {
			return func() { file.Close() }, nil
		}
		if errors.Is(err, syscall.EINTR) {
			err = nil
		}
	}
	file.Close()
	return nil, err
}
