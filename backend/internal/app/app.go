// Package app assembles the complete HTTP handler from the domain modules. It
// is the single place where modules are wired together, shared by cmd/api and
// the end-to-end tests so that tests exercise exactly the production wiring.
package app

import (
	"log/slog"
	"net/http"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/accounts"
	"github.com/l-tting/moneta/backend/internal/auth"
	"github.com/l-tting/moneta/backend/internal/categories"
	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/dashboard"
	"github.com/l-tting/moneta/backend/internal/investments"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/recurring"
	"github.com/l-tting/moneta/backend/internal/server"
	"github.com/l-tting/moneta/backend/internal/transactions"
)

// NewHandler builds the API handler. Registration provisions each new user's
// default ledger accounts and categories in the same DB transaction
// (ledger.Provisioner implements auth.UserProvisioner).
func NewHandler(pool *pgxpool.Pool, authCfg config.AuthConfig, logger *slog.Logger) (http.Handler, error) {
	authMod, err := auth.NewModule(pool, authCfg, ledger.NewProvisioner(), logger)
	if err != nil {
		return nil, err
	}
	txh := transactions.New(pool, authMod.RequireAuth, logger)
	modules := []server.Module{
		authMod,
		accounts.New(pool, authMod.RequireAuth, logger),
		categories.New(pool, authMod.RequireAuth, logger),
		txh,
		investments.New(pool, authMod.RequireAuth, logger),
		recurring.New(pool, authMod.RequireAuth, logger),
		dashboard.New(pool, txh.Service(), authMod.RequireAuth, logger),
	}
	return server.NewHandler(server.Deps{Logger: logger, DB: pool, Modules: modules}), nil
}
