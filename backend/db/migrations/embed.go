// Package migrations embeds the versioned SQL schema migrations.
//
// Files follow golang-migrate naming: NNNNNN_description.up.sql and
// NNNNNN_description.down.sql. Never edit a migration that has been applied
// to a shared environment; add a new one instead.
package migrations

import "embed"

//go:embed *.sql
var FS embed.FS
