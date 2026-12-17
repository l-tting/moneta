// Package server is the HTTP transport layer: routing, middleware, and
// response conventions. It contains no business logic; domain modules will
// register their /api/v1 routes here and delegate to their services.
package server

import (
	"log/slog"
	"net/http"
	"time"

	"github.com/l-tting/moneta/backend/internal/config"
)

// Deps are the collaborators the HTTP layer needs. It grows as domain modules
// are added (e.g. Accounts *accounts.Service).
type Deps struct {
	Logger *slog.Logger
	DB     Pinger
}

// NewHandler builds the complete HTTP handler with middleware applied.
func NewHandler(d Deps) http.Handler {
	mux := http.NewServeMux()

	// Operational endpoints are unversioned: they are an infrastructure
	// contract (load balancer, Docker healthcheck), not part of the client API.
	mux.HandleFunc("GET /healthz", liveness)
	mux.HandleFunc("GET /readyz", readiness(d.Logger, d.DB))

	// Client API routes live under /api/v1 (registered in later phases).

	// Catch-all so unknown paths get the standard JSON error envelope.
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		writeError(w, r, http.StatusNotFound, "not_found", "The requested resource does not exist.")
	})

	// Outermost first: request ID → access log → panic recovery → routes.
	var h http.Handler = mux
	h = recoverer(d.Logger)(h)
	h = accessLog(d.Logger)(h)
	h = requestID(h)
	return h
}

// New returns an http.Server with conservative timeouts. Explicit timeouts
// protect against slow-client resource exhaustion (Slowloris and similar).
func New(cfg config.HTTPConfig, h http.Handler, logger *slog.Logger) *http.Server {
	return &http.Server{
		Addr:              cfg.Addr,
		Handler:           h,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    1 << 20,
		ErrorLog:          slog.NewLogLogger(logger.Handler(), slog.LevelWarn),
	}
}
