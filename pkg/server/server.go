// Package server constructs the MCP server with its tools and embedded skills.
package server

import (
	"io/fs"

	"github.com/modelcontextprotocol/go-sdk/extensions/skills"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	agenticskills "github.com/openshift/agentic-skills"
	"github.com/openshift/agentic-skills/pkg/docs"
)

// New registers all tools and skills before the server accepts requests.
func New() (*mcp.Server, error) {
	runner, err := docs.New()
	if err != nil {
		return nil, err
	}
	files, err := fs.Sub(agenticskills.Skills, "skills")
	if err != nil {
		return nil, err
	}
	capabilities := &mcp.ServerCapabilities{}
	capabilities.AddExtension(skills.ExtensionID, nil)
	server := mcp.NewServer(&mcp.Implementation{Name: "openshift-agentic-skills", Version: "poc"}, &mcp.ServerOptions{
		Capabilities: capabilities,
		Instructions: "Discover skills with skills/list and read instructions and supporting files through resources/read. Use docs_command to run ls or grep against the documentation directory. Bash scripts are provided as resource content for execution in the agent's environment.",
	})
	if err := registerSkills(server, files); err != nil {
		return nil, err
	}
	registerDocsTool(server, runner)
	return server, nil
}
