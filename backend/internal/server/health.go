package server

import (
	"context"
	"log/slog"
	"net/http"
	"time"
)

// Pinger is the narrow dependency the readiness check needs; *pgxpool.Pool
// satisfies it, and tests can substitute a fake.
type Pinger interface {
	Ping(ctx context.Context) error
}

const readinessTimeout = 2 * time.Second

type healthResponse struct {
	Status string            `json:"status"`
	Checks map[string]string `json:"checks,omitempty"`
}

// liveness reports that the process is running and serving HTTP. It must not
// touch dependencies: a database outage should not cause the orchestrator to
// restart a healthy API process.
func liveness(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, healthResponse{Status: "ok"})
}

// readiness reports whether the API can serve real traffic, i.e. whether
// PostgreSQL is reachable. Failure details are logged, never returned, so the
// endpoint leaks nothing about internal infrastructure.
func readiness(logger *slog.Logger, db Pinger) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), readinessTimeout)
		defer cancel()

		if err := db.Ping(ctx); err != nil {
			logger.WarnContext(r.Context(), "readiness check failed",
				slog.String("request_id", RequestIDFrom(r.Context())),
				slog.String("check", "database"),
				slog.Any("error", err),
			)
			writeJSON(w, http.StatusServiceUnavailable, healthResponse{
				Status: "unavailable",
				Checks: map[string]string{"database": "unavailable"},
			})
			return
		}
		writeJSON(w, http.StatusOK, healthResponse{
			Status: "ok",
			Checks: map[string]string{"database": "ok"},
		})
	}
}
