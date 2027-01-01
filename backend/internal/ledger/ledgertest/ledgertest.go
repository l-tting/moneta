// Package ledgertest provides integration-test helpers for the financial
// modules: a migrated test database and provisioned users. Tests using it
// skip unless TEST_DATABASE_URL is set (see `make test-integration`).
package ledgertest

import (
	"context"
	"os"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/platform/database"
)

// Pool migrates the test database to the latest schema and returns a pool.
func Pool(t *testing.T) *pgxpool.Pool {
	t.Helper()
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL not set; skipping integration test")
	}
	if err := database.MigrateUp(url); err != nil {
		t.Fatalf("migrate up: %v", err)
	}
	pool, err := database.Connect(context.Background(),
		config.DatabaseConfig{URL: url, MaxConns: 10, ConnectTimeout: 5 * time.Second}, "moneta-test")
	if err != nil {
		t.Fatalf("connect: %v", err)
	}
	t.Cleanup(pool.Close)
	return pool
}

// User creates a user with the default financial setup, as registration does.
func User(t *testing.T, pool *pgxpool.Pool) uuid.UUID {
	t.Helper()
	ctx := context.Background()
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var id uuid.UUID
	email := "ledger-" + uuid.NewString() + "@example.test"
	if err := tx.QueryRow(ctx, `INSERT INTO users (email) VALUES ($1) RETURNING id`, email).Scan(&id); err != nil {
		t.Fatalf("insert user: %v", err)
	}
	if err := ledger.NewProvisioner().ProvisionUser(ctx, tx, id); err != nil {
		t.Fatalf("provision: %v", err)
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatalf("commit: %v", err)
	}
	return id
}

// AssertLedgerInvariants fails the test if any posted entry is unbalanced or
// any cached balance differs from the sum of its posted lines (FI-2, FI-13).
func AssertLedgerInvariants(t *testing.T, pool *pgxpool.Pool) {
	t.Helper()
	ctx := context.Background()
	var unbalanced, drifted int
	if err := pool.QueryRow(ctx, `
		SELECT count(*) FROM (
		  SELECT e.id FROM journal_entries e JOIN journal_lines l ON l.journal_entry_id = e.id
		   WHERE e.status = 'posted' GROUP BY e.id HAVING sum(l.amount) <> 0) x`).Scan(&unbalanced); err != nil {
		t.Fatal(err)
	}
	if err := pool.QueryRow(ctx, `
		SELECT count(*) FROM account_balances ab
		 WHERE ab.balance <> coalesce((
		   SELECT sum(l.amount) FROM journal_lines l JOIN journal_entries e ON e.id = l.journal_entry_id
		    WHERE e.status = 'posted' AND l.ledger_account_id = ab.ledger_account_id), 0)
		    OR ab.posted_line_count <> (
		   SELECT count(*) FROM journal_lines l JOIN journal_entries e ON e.id = l.journal_entry_id
		    WHERE e.status = 'posted' AND l.ledger_account_id = ab.ledger_account_id)`).Scan(&drifted); err != nil {
		t.Fatal(err)
	}
	if unbalanced != 0 || drifted != 0 {
		t.Fatalf("ledger invariants violated: %d unbalanced posted entries, %d drifted balances", unbalanced, drifted)
	}
}
