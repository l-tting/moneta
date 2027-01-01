package recurring

import (
	"context"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// RunGenerator keeps payment records generated through next month for every
// user with active recurring expenses, so records exist even if no client
// asks (D36). It runs once at start and then every interval until ctx ends.
// Reads generate missing records too; this only makes it independent of
// clients. It never marks anything paid and never posts to the ledger.
func RunGenerator(ctx context.Context, pool *pgxpool.Pool, logger *slog.Logger, interval time.Duration) {
	repo := NewRepo(pool)
	run := func() {
		users, err := repo.UsersWithActive(ctx)
		if err != nil {
			if ctx.Err() == nil {
				logger.Error("recurring generator: list users", slog.Any("error", err))
			}
			return
		}
		for _, u := range users {
			if err := repo.EnsureUser(ctx, u, time.Now()); err != nil && ctx.Err() == nil {
				logger.Error("recurring generator", slog.String("user_id", u.String()), slog.Any("error", err))
			}
		}
	}
	run()
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			run()
		}
	}
}
