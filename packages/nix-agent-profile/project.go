package main

import (
	"errors"
	"fmt"
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"strings"
)

// checkProject refuses to replace the dev shell of another project, which other
// agents that share the thread may be using.
func (t thread) checkProject(project string) error {
	current, err := os.ReadFile(filepath.Join(t.dir, "devshell", "project"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if string(current) == project {
		return nil
	}
	return fmt.Errorf("this thread's dev shell belongs to %s\n"+
		"Run a command in this project's dev shell:  nix develop -c <command>\n"+
		"Get a separate profile, as a subagent:      nix-agent-profile fork\n"+
		"Or replace it for the whole thread:         nix-agent-profile develop --replace", current)
}

// projectDir returns the root of the project that the installable in args is
// from: its Git working tree, or else its flake. Remote flakes count as part of
// the project in the current directory, in which their shellHook runs.
func projectDir(args []string) (string, error) {
	dir, err := os.Getwd()
	if err != nil {
		return "", err
	}
	for _, arg := range args {
		if local, ok := localFlake(arg); ok {
			dir = local
			break
		}
	}
	if dir, err = filepath.Abs(dir); err != nil {
		return "", err
	}
	if dir, err = filepath.EvalSymlinks(dir); err != nil {
		return "", err
	}
	for _, marker := range []string{".git", "flake.nix"} {
		for root := dir; ; root = filepath.Dir(root) {
			if _, err := os.Lstat(filepath.Join(root, marker)); err == nil {
				return root, nil
			}
			if root == "/" {
				break
			}
		}
	}
	return dir, nil
}

// localFlake returns the directory of a flake reference such as ../other#shell.
func localFlake(arg string) (string, bool) {
	ref, _, _ := strings.Cut(arg, "#")
	ref, _, _ = strings.Cut(ref, "?")
	for _, scheme := range []string{"path:", "git+file:"} {
		if path, ok := strings.CutPrefix(ref, scheme); ok {
			ref = strings.TrimPrefix(path, "//")
			if unescaped, err := url.PathUnescape(ref); err == nil {
				ref = unescaped
			}
		}
	}
	// Nix treats other words as names in the flake registry.
	if !strings.HasPrefix(ref, "/") && !strings.HasPrefix(ref, ".") {
		return "", false
	}
	return ref, isDir(ref)
}
