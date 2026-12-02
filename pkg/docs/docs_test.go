package docs_test

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/openshift/agentic-skills/pkg/docs"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestNew(t *testing.T) {
	directory := t.TempDir()
	file := filepath.Join(directory, "guide.txt")
	require.NoError(t, os.WriteFile(file, []byte("OpenShift\n"), 0o600))
	t.Chdir(directory)

	for _, tt := range []struct {
		name      string
		directory string
		wantError string
	}{
		{name: "absolute directory", directory: directory},
		{name: "relative directory", directory: "."},
		{name: "missing configuration", wantError: "DOCS_DIR must be set"},
		{name: "nonexistent directory", directory: filepath.Join(directory, "missing"), wantError: "open docs directory"},
		{name: "file instead of directory", directory: file, wantError: "is not a directory"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			t.Setenv(docs.DirectoryEnv, tt.directory)
			runner, err := docs.New()
			if tt.wantError != "" {
				require.ErrorContains(t, err, tt.wantError)
				assert.Nil(t, runner)
				return
			}
			require.NoError(t, err)
			assert.NotNil(t, runner)
		})
	}
}

func TestRun(t *testing.T) {
	directory := t.TempDir()
	content := "OpenShift networking\nKubernetes networking\nliteral $(touch injected)\nliteral `touch injected`\nliteral ; touch injected\nliteral | touch injected\nliteral > injected\n"
	require.NoError(t, os.WriteFile(filepath.Join(directory, "guide.txt"), []byte(content), 0o600))
	t.Setenv(docs.DirectoryEnv, directory)
	runner, err := docs.New()
	require.NoError(t, err)

	// Execute from a different cwd to verify that relative arguments use DOCS_DIR.
	t.Chdir(t.TempDir())
	for _, tt := range []struct {
		name       string
		command    string
		args       []string
		wantStdout string
		wantCode   int
		wantStderr bool
		wantError  string
	}{
		{name: "list docs directory", command: "ls", args: []string{"-1"}, wantStdout: "guide.txt\n"},
		{name: "list relative file", command: "ls", args: []string{"--", "guide.txt"}, wantStdout: "guide.txt\n"},
		{name: "grep options", command: "grep", args: []string{"-ni", "openshift", "guide.txt"}, wantStdout: "1:OpenShift networking\n"},
		{name: "recursive grep", command: "grep", args: []string{"-rl", "Kubernetes", "."}, wantStdout: "./guide.txt\n"},
		{name: "no matches", command: "grep", args: []string{"missing", "guide.txt"}, wantCode: 1},
		{name: "missing file", command: "grep", args: []string{"networking", "missing.txt"}, wantCode: 2, wantStderr: true},
		{name: "invalid regex", command: "grep", args: []string{"[", "guide.txt"}, wantCode: 2, wantStderr: true},
		{name: "command substitution is literal", command: "grep", args: []string{"-F", "$(touch injected)", "guide.txt"}, wantStdout: "literal $(touch injected)\n"},
		{name: "backticks are literal", command: "grep", args: []string{"-F", "`touch injected`", "guide.txt"}, wantStdout: "literal `touch injected`\n"},
		{name: "command separator is literal", command: "grep", args: []string{"-F", "; touch injected", "guide.txt"}, wantStdout: "literal ; touch injected\n"},
		{name: "pipe is literal", command: "grep", args: []string{"-F", "| touch injected", "guide.txt"}, wantStdout: "literal | touch injected\n"},
		{name: "redirection is literal", command: "grep", args: []string{"-F", "> injected", "guide.txt"}, wantStdout: "literal > injected\n"},
		{name: "reject shell", command: "sh", args: []string{"-c", "touch injected"}, wantError: "unsupported docs command"},
		{name: "reject command chaining", command: "ls; touch injected", wantError: "unsupported docs command"},
		{name: "reject executable path", command: "/bin/ls", wantError: "unsupported docs command"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			result, err := runner.Run(t.Context(), tt.command, tt.args)
			if tt.wantError != "" {
				require.ErrorContains(t, err, tt.wantError)
			} else {
				require.NoError(t, err)
				assert.Equal(t, tt.wantStdout, result.Stdout)
				assert.Equal(t, tt.wantCode, result.ExitCode)
				if tt.wantStderr {
					assert.NotEmpty(t, result.Stderr)
				} else {
					assert.Empty(t, result.Stderr)
				}
			}
			assert.NoFileExists(t, filepath.Join(directory, "injected"))
			assert.NoFileExists(t, "injected")
		})
	}
}

func TestRunCanceled(t *testing.T) {
	t.Setenv(docs.DirectoryEnv, t.TempDir())
	runner, err := docs.New()
	require.NoError(t, err)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	_, err = runner.Run(ctx, "ls", nil)
	require.ErrorIs(t, err, context.Canceled)
}
