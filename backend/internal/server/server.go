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

// Module is implemented by each domain module's HTTP handler. It registers
// the module's /api/v1 routes (with Go 1.22 method patterns) on mux, wrapping
// protected routes with the auth middleware it was constructed with.
type Module interface {
	RegisterRoutes(mux *http.ServeMux)
}

// Deps are the collaborators the HTTP layer needs.
type Deps struct {
	Logger  *slog.Logger
	DB      Pinger
	Modules []Module
}

// NewHandler builds the complete HTTP handler with middleware applied.
func NewHandler(d Deps) http.Handler {
	mux := http.NewServeMux()

	// Operational endpoints are unversioned: they are an infrastructure
	// contract (load balancer, Docker healthcheck), not part of the client API.
	mux.HandleFunc("GET /healthz", liveness)
	mux.HandleFunc("GET /readyz", readiness(d.Logger, d.DB))

	// Client API routes live under /api/v1; each module registers its own.
	for _, m := range d.Modules {
		m.RegisterRoutes(mux)
	}

	// Catch-all so unknown paths and wrong methods get the standard JSON
	// error envelope (404 or 405) instead of net/http's plain text.
	mux.HandleFunc("/", notFoundOrMethodNotAllowed(mux))

	// Outermost first: request ID → access log → panic recovery → no-store →
	// body limit → routes.
	var h http.Handler = mux
	h = limitBody(h)
	h = noStore(h)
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
