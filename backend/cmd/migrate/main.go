// Command migrate applies or rolls back the embedded database migrations.
//
// Usage:
//
//	migrate up            apply all pending migrations
//	migrate down [N]      roll back N migrations (default 1)
//	migrate version       print the current schema version
//	migrate force V       mark the schema as version V without running SQL
//	                      (recovery from a failed, "dirty" migration only)
//
// Migrations are run explicitly as a deployment step, never implicitly on API
// startup, so a schema change is always a deliberate, observable action.
package main

import (
	"errors"
	"fmt"
	"os"
	"strconv"

	"github.com/golang-migrate/migrate/v4"

	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/platform/database"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "migrate:", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: migrate up | down [N] | version | force V")
	}

	dbCfg, err := config.LoadDatabase()
	if err != nil {
		return err
	}

	m, err := database.NewMigrator(dbCfg.URL)
	if err != nil {
		return err
	}
	defer m.Close()

	switch args[0] {
	case "up":
		err = m.Up()
	case "down":
		n := 1
		if len(args) > 1 {
			if n, err = strconv.Atoi(args[1]); err != nil || n < 1 {
				return fmt.Errorf("down: N must be a positive integer, got %q", args[1])
			}
		}
		err = m.Steps(-n)
	case "force":
		if len(args) < 2 {
			return errors.New("force: version required")
		}
		v, convErr := strconv.Atoi(args[1])
		if convErr != nil {
			return fmt.Errorf("force: invalid version %q", args[1])
		}
		err = m.Force(v)
	case "version":
	default:
		return fmt.Errorf("unknown command %q", args[0])
	}

	if errors.Is(err, migrate.ErrNoChange) {
		fmt.Println("no change")
		err = nil
	}
	if err != nil {
		return err
	}

	version, dirty, err := m.Version()
	switch {
	case errors.Is(err, migrate.ErrNilVersion):
		fmt.Println("schema version: none")
	case err != nil:
		return err
	default:
		fmt.Printf("schema version: %d (dirty: %t)\n", version, dirty)
	}
	return nil
}
