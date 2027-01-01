// Command api runs the HTTP API server.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/l-tting/moneta/backend/internal/app"
	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/platform/database"
	"github.com/l-tting/moneta/backend/internal/platform/logging"
	"github.com/l-tting/moneta/backend/internal/recurring"
	"github.com/l-tting/moneta/backend/internal/server"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "api:", err)
		os.Exit(1)
	}
}

func run() error {
	// Cancelled on SIGINT/SIGTERM (Ctrl-C locally, `docker stop` in production).
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	cfg, err := config.Load()
	if err != nil {
		return err
	}
	logger := logging.New(os.Stdout, cfg.Log.Level, cfg.Log.Format)
	slog.SetDefault(logger)

	pool, err := database.Connect(ctx, cfg.Database, "moneta-api")
	if err != nil {
		return err
	}
	defer pool.Close()
	logger.Info("connected to database")

	handler, err := app.NewHandler(pool, cfg.Auth, logger)
	if err != nil {
		return err
	}
	srv := server.New(cfg.HTTP, handler, logger)

	// Keeps recurring payment records generated server-side (D36).
	go recurring.RunGenerator(ctx, pool, logger, 6*time.Hour)

	serveErr := make(chan error, 1)
	go func() {
		logger.Info("http server listening", slog.String("addr", cfg.HTTP.Addr), slog.String("env", string(cfg.Env)))
		serveErr <- srv.ListenAndServe()
	}()

	select {
	case err := <-serveErr:
		return fmt.Errorf("http server: %w", err)
	case <-ctx.Done():
	}

	// Graceful shutdown: stop accepting connections and let in-flight requests
	// (which may be mid database transaction) finish before closing the pool.
	logger.Info("shutting down")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.HTTP.ShutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("graceful shutdown: %w", err)
	}
	if err := <-serveErr; err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	logger.Info("shutdown complete")
	return nil
}
