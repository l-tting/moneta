// Package tests holds end-to-end tests that exercise the real HTTP stack
// against a real PostgreSQL database. They run only when TEST_DATABASE_URL is
// set (see `make test-integration`).
package tests

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
	"time"

	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/platform/database"
	"github.com/l-tting/moneta/backend/internal/server"
)

func TestReadinessAgainstRealDatabase(t *testing.T) {
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL not set; skipping integration test")
	}

	ctx := context.Background()
	pool, err := database.Connect(ctx, config.DatabaseConfig{URL: url, MaxConns: 2, ConnectTimeout: 5 * time.Second}, "moneta-e2e")
	if err != nil {
		t.Fatalf("connect: %v", err)
	}

	srv := httptest.NewServer(server.NewHandler(server.Deps{
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		DB:     pool,
	}))
	defer srv.Close()

	check := func(wantCode int, wantStatus string) {
		t.Helper()
		resp, err := http.Get(srv.URL + "/readyz")
		if err != nil {
			t.Fatalf("GET /readyz: %v", err)
		}
		defer resp.Body.Close()
		var body struct {
			Status string `json:"status"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
			t.Fatalf("decode: %v", err)
		}
		if resp.StatusCode != wantCode || body.Status != wantStatus {
			t.Errorf("got %d %q, want %d %q", resp.StatusCode, body.Status, wantCode, wantStatus)
		}
	}

	check(http.StatusOK, "ok")

	// Once the pool is closed the API must report itself not ready.
	pool.Close()
	check(http.StatusServiceUnavailable, "unavailable")
}
