package server

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"io/fs"
	"mime"
	"net/http"
	"path"
	"unicode/utf8"

	"github.com/modelcontextprotocol/go-sdk/extensions/skills"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"go.yaml.in/yaml/v3"
)

func registerSkills(server *mcp.Server, files fs.FS) error {
	var entries []*skills.Skill
	err := fs.WalkDir(files, ".", func(name string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || d.Name() != "SKILL.md" {
			return nil
		}
		entry, err := registerSkill(server, files, path.Dir(name))
		if err != nil {
			return fmt.Errorf("load %s: %w", name, err)
		}
		entries = append(entries, entry)
		return nil
	})
	if err != nil {
		return err
	}
	return skills.Add(server, entries, &skills.ServerOptions{Limits: skills.BaselineLimits()})
}

func registerSkill(server *mcp.Server, files fs.FS, directory string) (*skills.Skill, error) {
	contents, err := loadSkillFiles(files, directory)
	if err != nil {
		return nil, err
	}
	entry, err := buildSkillEntry(directory, contents)
	if err != nil {
		return nil, err
	}
	for _, file := range contents {
		registerSkillResource(server, entry, file)
	}
	return entry, nil
}

type skillFile struct {
	name string
	data []byte
}

func loadSkillFiles(files fs.FS, directory string) ([]skillFile, error) {
	var contents []skillFile
	err := fs.WalkDir(files, directory, func(name string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		data, err := fs.ReadFile(files, name)
		if err != nil {
			return err
		}
		contents = append(contents, skillFile{name: name, data: data})
		return nil
	})
	return contents, err
}

func parseFrontmatter(content []byte) (skills.Frontmatter, error) {
	if !bytes.HasPrefix(content, []byte("---\n")) {
		return nil, fmt.Errorf("missing YAML frontmatter")
	}
	header, _, ok := bytes.Cut(content[4:], []byte("\n---\n"))
	if !ok {
		return nil, fmt.Errorf("unterminated YAML frontmatter")
	}
	var frontmatter skills.Frontmatter
	if err := yaml.Unmarshal(header, &frontmatter); err != nil {
		return nil, err
	}
	return frontmatter, nil
}

func buildSkillEntry(directory string, files []skillFile) (*skills.Skill, error) {
	skillPath := path.Join(directory, "SKILL.md")
	var content []byte
	var manifest []*skills.Resource
	for _, file := range files {
		if file.name == skillPath {
			content = file.data
		}
		manifest = append(manifest, &skills.Resource{
			URI:    "skill://" + file.name,
			Digest: fmt.Sprintf("sha256:%x", sha256.Sum256(file.data)),
			Size:   int64(len(file.data)),
		})
	}
	frontmatter, err := parseFrontmatter(content)
	if err != nil {
		return nil, err
	}
	entry := &skills.Skill{
		URI:         "skill://" + skillPath,
		Frontmatter: frontmatter,
		Resources:   skills.StaticResources(manifest...),
	}
	if err := skills.VerifySkillMD(entry, content); err != nil {
		return nil, err
	}
	return entry, nil
}

func registerSkillResource(server *mcp.Server, entry *skills.Skill, file skillFile) {
	uri := "skill://" + file.name
	mimeType := mime.TypeByExtension(path.Ext(file.name))
	if mimeType == "" {
		mimeType = http.DetectContentType(file.data)
	}
	resource := &mcp.Resource{URI: uri, Name: path.Base(file.name), MIMEType: mimeType}
	if uri == entry.URI {
		resource.Name = entry.Frontmatter.Name()
		resource.Description = entry.Frontmatter.Description()
	}
	server.AddResource(resource, func(context.Context, *mcp.ReadResourceRequest) (*mcp.ReadResourceResult, error) {
		contents := &mcp.ResourceContents{URI: uri, MIMEType: mimeType}
		if utf8.Valid(file.data) {
			contents.Text = string(file.data)
		} else {
			contents.Blob = file.data
		}
		return &mcp.ReadResourceResult{Contents: []*mcp.ResourceContents{contents}}, nil
	})
}
