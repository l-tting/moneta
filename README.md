# Personal Finance

A personal financial management system: accounts, income and expenses on a
double-entry ledger, savings, investments, debts, budgets, net worth, and
(eventually) an analytical assistant. Built for one person first, with a clean,
extensible architecture.

## Repository layout

This is a monorepo containing independent applications:

| Path | What |
|------|------|
| `backend/` | Go modular monolith: REST API (`cmd/api`), migrations (`cmd/migrate`), worker (`cmd/worker`, later) |
| `frontend/FinanceApp/` | SwiftUI iPhone app (Phase 3) |
| `docs/` | Requirements (SRD), design (SDD), schema (ERD), developer guide |

## Quick start (backend)

Requires Go ≥ 1.25 (older toolchains auto-download it) and Docker.

```sh
cd backend
make env            # create .env from configs/.env.example
make db-up          # start PostgreSQL 18 on 127.0.0.1:15432
make migrate-up     # apply schema migrations
make run            # API on http://127.0.0.1:8090
curl localhost:8090/readyz
```

Full instructions: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Status

| Phase | Scope | State |
|-------|-------|-------|
| 1 | Foundation: Go backend, PostgreSQL, migrations, config, logging, health, tests | **In progress**: backend core done; Dockerfile and CI pending |
| 2 | Core financial engine: accounts, categories, transactions, double-entry ledger, transfers | Next |
| 3–8 | iPhone app, dashboard, savings/investments, budgets/recurring, sync/infra, assistant | Planned |

See [docs/SRD.md](docs/SRD.md) for the full phase plan.
