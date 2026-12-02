package server_test

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/modelcontextprotocol/go-sdk/extensions/skills"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/openshift/agentic-skills/pkg/docs"
	"github.com/openshift/agentic-skills/pkg/server"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func connect(t *testing.T) *mcp.ClientSession {
	t.Helper()
	directory := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(directory, "guide.txt"), []byte("OpenShift networking\n"), 0o600))
	t.Setenv(docs.DirectoryEnv, directory)
	s, err := server.New()
	require.NoError(t, err)
	handler := mcp.NewStreamableHTTPHandler(func(*http.Request) *mcp.Server {
		return s
	}, &mcp.StreamableHTTPOptions{Stateless: true})
	httpServer := httptest.NewServer(handler)
	t.Cleanup(httpServer.Close)
	client := mcp.NewClient(&mcp.Implementation{Name: "test", Version: "poc"}, nil)
	require.NoError(t, skills.AddMethods(client))
	session, err := client.Connect(t.Context(), &mcp.StreamableClientTransport{Endpoint: httpServer.URL}, nil)
	require.NoError(t, err)
	t.Cleanup(func() { assert.NoError(t, session.Close()) })
	return session
}

func TestEmbeddedSkillsOverHTTP(t *testing.T) {
	session := connect(t)
	var names []string
	for entry, err := range skills.List(t.Context(), session, nil, nil) {
		require.NoError(t, err)
		names = append(names, entry.Frontmatter.Name())
		resource, err := session.ReadResource(t.Context(), &mcp.ReadResourceParams{URI: entry.URI})
		require.NoError(t, err)
		require.Len(t, resource.Contents, 1)
		require.NoError(t, skills.VerifySkillMD(entry, []byte(resource.Contents[0].Text)))
		manifest, ok := entry.Resources.List()
		require.True(t, ok)
		for _, file := range manifest {
			assert.NotContains(t, file.URI, "/openshift-docs/docs/")
			assert.NotContains(t, file.URI, "/kubernetes-docs/docs/")
		}
	}
	assert.Subset(t, names, []string{
		"investigate-alert", "cluster-update-advisor", "product-lifecycle", "find-token",
		"openshift-docs", "kubernetes-docs", "argo-cluster-debug", "argo-knowledge",
		"argo-operations", "argo-performance-tuning", "argo-repo-audit", "argo-team-onboard",
	})

	entry, err := skills.Get(t.Context(), session, &skills.GetSkillParams{
		URI: "skill://cluster-troubleshoot/investigate-alert/SKILL.md",
	})
	require.NoError(t, err)
	uri := "skill://cluster-troubleshoot/investigate-alert/scripts/prometheus-query.sh"
	resource, err := session.ReadResource(t.Context(), &mcp.ReadResourceParams{URI: uri})
	require.NoError(t, err)
	require.Len(t, resource.Contents, 1)
	content := resource.Contents[0].Text
	require.NoError(t, skills.VerifyResource(entry.Skill, uri, []byte(content)))
	assert.Contains(t, content, "prometheus_get()")
	assert.NotContains(t, content, "common.sh")

	_, err = skills.Get(t.Context(), session, &skills.GetSkillParams{URI: "skill://missing/SKILL.md"})
	require.Error(t, err)
}

func TestDocsToolOverHTTP(t *testing.T) {
	session := connect(t)
	tools, err := session.ListTools(t.Context(), nil)
	require.NoError(t, err)
	require.Len(t, tools.Tools, 1)
	assert.Equal(t, "docs_command", tools.Tools[0].Name)

	for _, tt := range []struct {
		name       string
		command    string
		args       []string
		wantStdout string
		wantCode   int
		wantError  bool
	}{
		{name: "list", command: "ls", args: []string{"-1"}, wantStdout: "guide.txt\n"},
		{name: "search", command: "grep", args: []string{"-n", "OpenShift", "guide.txt"}, wantStdout: "1:OpenShift networking\n"},
		{name: "no matches", command: "grep", args: []string{"missing", "guide.txt"}, wantCode: 1},
		{name: "missing file", command: "grep", args: []string{"OpenShift", "missing.txt"}, wantCode: 2, wantError: true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			result, err := session.CallTool(t.Context(), &mcp.CallToolParams{
				Name: "docs_command", Arguments: map[string]any{"command": tt.command, "args": tt.args},
			})
			require.NoError(t, err)
			assert.Equal(t, tt.wantError, result.IsError)
			encoded, err := json.Marshal(result.StructuredContent)
			require.NoError(t, err)
			var output docs.Result
			require.NoError(t, json.Unmarshal(encoded, &output))
			assert.Equal(t, tt.wantStdout, output.Stdout)
			assert.Equal(t, tt.wantCode, output.ExitCode)
		})
	}
}
