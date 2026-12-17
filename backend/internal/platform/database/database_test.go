package database

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/golang-migrate/migrate/v4"

	"github.com/l-tting/moneta/backend/internal/config"
)

// testDatabaseURL returns the integration-test database or skips the test.
// Integration tests are opt-in so `go test ./...` works without Docker.
func testDatabaseURL(t *testing.T) string {
	t.Helper()
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL not set; skipping integration test")
	}
	return url
}

func TestConnect(t *testing.T) {
	url := testDatabaseURL(t)
	ctx := context.Background()

	pool, err := Connect(ctx, config.DatabaseConfig{URL: url, MaxConns: 2, ConnectTimeout: 5 * time.Second}, "moneta-test")
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	defer pool.Close()

	var tz, app string
	if err := pool.QueryRow(ctx, "SELECT current_setting('TimeZone'), current_setting('application_name')").Scan(&tz, &app); err != nil {
		t.Fatalf("query session settings: %v", err)
	}
	if tz != "UTC" {
		t.Errorf("session TimeZone = %q, want UTC", tz)
	}
	if app != "moneta-test" {
		t.Errorf("application_name = %q, want moneta-test", app)
	}
}

func TestConnectFailsFastOnUnreachableServer(t *testing.T) {
	// Port 1 on localhost is reliably closed; no Docker needed for this test.
	_, err := Connect(context.Background(), config.DatabaseConfig{
		URL:            "postgres://user:secret@127.0.0.1:1/db?sslmode=disable",
		MaxConns:       1,
		ConnectTimeout: time.Second,
	}, "")
	if err == nil {
		t.Fatal("expected error connecting to closed port")
	}
}

// TestMigrationsRoundTrip proves every migration applies cleanly and that its
// down migration fully reverses it: up → down to zero → up again.
func TestMigrationsRoundTrip(t *testing.T) {
	url := testDatabaseURL(t)

	if err := MigrateUp(url); err != nil {
		t.Fatalf("first up: %v", err)
	}

	m, err := NewMigrator(url)
	if err != nil {
		t.Fatalf("NewMigrator: %v", err)
	}
	if err := m.Down(); err != nil && !errors.Is(err, migrate.ErrNoChange) {
		m.Close()
		t.Fatalf("down: %v", err)
	}
	if _, _, err := m.Version(); !errors.Is(err, migrate.ErrNilVersion) {
		t.Errorf("after down, Version err = %v, want ErrNilVersion", err)
	}
	m.Close()

	if err := MigrateUp(url); err != nil {
		t.Fatalf("second up: %v", err)
	}

	// Spot-check that the foundation objects exist.
	pool, err := Connect(context.Background(), config.DatabaseConfig{URL: url, MaxConns: 1, ConnectTimeout: 5 * time.Second}, "")
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	defer pool.Close()
	var exists bool
	if err := pool.QueryRow(context.Background(),
		"SELECT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'set_updated_at')").Scan(&exists); err != nil {
		t.Fatalf("query: %v", err)
	}
	if !exists {
		t.Error("set_updated_at() function missing after migrations")
	}
}
