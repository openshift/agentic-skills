package agenticskills

import "embed"

// Skills contains the skill payloads. Documentation corpora remain on disk for
// the docs command runner configured through DOCS_DIR.
//
//go:embed skills
var Skills embed.FS
