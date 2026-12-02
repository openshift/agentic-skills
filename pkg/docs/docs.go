// Package docs runs basic read-only commands against a documentation directory.
package docs

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"time"
)

// DirectoryEnv configures the working directory for documentation commands.
const DirectoryEnv = "DOCS_DIR"

// Runner executes ls and grep with the configured documentation directory as cwd.
type Runner struct {
	directory string
}

// Result includes command output and its exit code. In particular, grep returns
// exit code 1 when no lines match; this is a command result, not a runner error.
type Result struct {
	Stdout   string `json:"stdout"`
	Stderr   string `json:"stderr"`
	ExitCode int    `json:"exitCode"`
}

// New reads DOCS_DIR and checks that it points to an existing directory.
func New() (*Runner, error) {
	directory := os.Getenv(DirectoryEnv)
	if directory == "" {
		return nil, fmt.Errorf("%s must be set", DirectoryEnv)
	}
	directory, err := filepath.Abs(directory)
	if err != nil {
		return nil, fmt.Errorf("resolve %s: %w", DirectoryEnv, err)
	}
	info, err := os.Stat(directory)
	if err != nil {
		return nil, fmt.Errorf("open docs directory: %w", err)
	}
	if !info.IsDir() {
		return nil, fmt.Errorf("docs path %q is not a directory", directory)
	}
	return &Runner{directory: directory}, nil
}

// Run accepts only the exact command names ls and grep. Arguments are passed
// directly to the executable, never through a shell: substitutions, redirections,
// and command chaining are not interpreted. Arguments retain the command's normal
// path semantics; setting cwd does not provide filesystem confinement.
func (r *Runner) Run(ctx context.Context, command string, args []string) (Result, error) {
	if command != "ls" && command != "grep" {
		return Result{}, fmt.Errorf("unsupported docs command %q: use ls or grep", command)
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()

	cmd := exec.CommandContext(ctx, command, args...)
	cmd.Dir = r.directory
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	result := Result{Stdout: stdout.String(), Stderr: stderr.String()}
	if cmd.ProcessState != nil {
		result.ExitCode = cmd.ProcessState.ExitCode()
	}
	if ctx.Err() != nil {
		return result, ctx.Err()
	}
	var exitError *exec.ExitError
	if err != nil && !errors.As(err, &exitError) {
		return result, fmt.Errorf("run %s: %w", command, err)
	}
	return result, nil
}
