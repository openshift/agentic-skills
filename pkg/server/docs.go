package server

import (
	"context"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/openshift/agentic-skills/pkg/docs"
)

type docsInput struct {
	Command string   `json:"command" jsonschema:"Command to run: ls or grep"`
	Args    []string `json:"args,omitempty" jsonschema:"Separate command arguments, without shell expansion or pipelines; paths are relative to DOCS_DIR"`
}

func registerDocsTool(server *mcp.Server, runner *docs.Runner) {
	mcp.AddTool(server, &mcp.Tool{
		Name:        "docs_command",
		Description: "Run ls or grep in the configured documentation directory. Pass arguments as an array. Use ls to discover files, grep -r to search, and grep -n '^' FILE to read a file. No shell expansion or pipelines. Returns stdout, stderr, and exitCode.",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
	}, func(ctx context.Context, _ *mcp.CallToolRequest, input docsInput) (*mcp.CallToolResult, docs.Result, error) {
		output, err := runner.Run(ctx, input.Command, input.Args)
		if err != nil {
			return nil, output, err
		}
		failed := output.ExitCode != 0 && !(input.Command == "grep" && output.ExitCode == 1)
		result := &mcp.CallToolResult{IsError: failed}
		if failed {
			result.StructuredContent = output
			result.Content = []mcp.Content{&mcp.TextContent{Text: output.Stdout + output.Stderr}}
		}
		return result, output, nil
	})
}
