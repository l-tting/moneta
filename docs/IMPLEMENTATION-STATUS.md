# Implementation Status

The authoritative record of what actually exists in the repository. Update it after every
meaningful piece of work. Claims here must be backed by code and by a verification run.

**Last verified:** 2026-12-17, against commit `71bcf22` plus the uncommitted documentation
restructure and the K1 Moneta rename / K2 link fix.

Legend: ✅ Implemented and verified · 🟡 Partial · ⚪ Planned / not started · ❔ Present but unverified

---

## Current position

| | |
|---|---|
| **Current phase** | Phase 2: Financial Database and Ledger (in progress) |
| **Current task** | Design and review the financial database ERD and double-entry ledger **before** writing any Phase 2 migration |
| **Task status** | Not started: no ledger design exists yet |
| **Where** | [ERD.md §3](ERD.md#3-phase-2-design-open-questions) lists the open questions the design must answer |
| **Blocked on** | Nothing |

### Next steps

1. Draft the ledger and core-table design in `docs/ERD.md`: users/ownership, chart of accounts,
   categories, journal entries and lines, balance invariant enforcement, reversals,
   multi-currency, transfers and fees, splits, opening balances, balance cache, idempotency.
2. Review the design with the project owner, then record any new approved decisions in
   [DECISIONS.md](DECISIONS.md).
3. Only then write migrations, sqlc queries and constraint tests, in small increments.

---

## Phase 1: Backend Foundation ✅ Complete

| Item | Status | Evidence |
|------|--------|----------|
| Monorepo layout | ✅ | `backend/`, `frontend/`, `docs/`; Go module `github.com/l-tting/moneta/backend` in `backend/go.mod` (D18) |
| Configuration | ✅ | `internal/config/config.go`; tests in `config_test.go` (defaults, overrides, aggregated errors, invalid duration) |
| Structured logging | ✅ | `internal/platform/logging/logging.go` (slog, text or JSON) |
| PostgreSQL connection | ✅ | `internal/platform/database/postgres.go`; `TestConnect` checks UTC session and `application_name`; `TestConnectFailsFastOnUnreachableServer` |
| Migrations | ✅ | `db/migrations/000001_init.*`, embedded via `embed.go`; `cmd/migrate`; `TestMigrationsRoundTrip`; dev DB at version 1, not dirty |
| Local PostgreSQL (Compose) | ✅ | `deployments/compose.dev.yaml` (postgres:18-alpine, `127.0.0.1:15432`); Compose project `moneta-dev`; init script creates `moneta_test` owned by `moneta` |
| HTTP server and middleware | ✅ | `internal/server/*`: request ID, access log, panic recovery, JSON 404, timeouts; tests in `server_test.go` |
| Health endpoints | ✅ | `/healthz`, `/readyz`; unit tests plus e2e `tests/health_test.go` against real PostgreSQL |
| Graceful shutdown | ✅ | `cmd/api/main.go`; verified manually 2026-12-17 (SIGINT → "shutdown complete"). No automated test |
| OpenAPI spec | ✅ | `api/openapi.yaml` documents `/healthz`, `/readyz` and the error envelope |
| Developer tooling | ✅ | `Makefile` (`help`, `env`, `db-*`, `migrate-*`, `run`, `build`, `test`, `test-integration`, `lint`) |

### Verification run (2026-12-17)

| Command | Result |
|---------|--------|
| `make lint` (gofmt + `go vet`) | Pass |
| `make test` (unit; integration tests skip) | 4 packages ok |
| `make test-integration` | 4 packages ok |
| Verbose integration run | `TestConnect`, `TestConnectFailsFastOnUnreachableServer`, `TestMigrationsRoundTrip`, `TestReadinessAgainstRealDatabase`: all PASS (ran, not skipped) |
| `make migrate-version` | `schema version: 1 (dirty: false)` |

### Verification run after the K1 rename (2026-12-17)

| Command | Result |
|---------|--------|
| `go build ./...`, `go mod verify` | Pass; all modules verified |
| `make lint` | Pass |
| `make test` | 4 packages ok (module `github.com/l-tting/moneta/backend`) |
| `make db-reset` | Fresh `moneta-dev` volume; databases `moneta`, `moneta_test`; role `moneta` |
| `make migrate-up`, `make migrate-version` | `schema version: 1 (dirty: false)` |
| `make test-integration` | 4 packages ok |
| Verbose integration run | `TestConnect` (asserts `application_name` = `moneta-test`), `TestConnectFailsFastOnUnreachableServer`, `TestMigrationsRoundTrip`, `TestReadinessAgainstRealDatabase`: all PASS, no SKIP |
| `bin/api` + `curl /readyz` | `200 {"status":"ok","checks":{"database":"ok"}}`; `pg_stat_activity` shows `moneta-api` on `moneta`; SIGINT → "shutdown complete" |

### Present but unverified ❔

| Item | Notes |
|------|-------|
| `make sqlc` / `sqlc.yaml` | Config exists; never run because there are no queries yet. Docker image tag `sqlc/sqlc:1.30.0` not yet pulled or verified |
| `migrate force V` | Implemented in `cmd/migrate`; never exercised |
| `make migrate-new` | Target exists; not yet used |
| `make db-psql` | Not exercised (`make db-reset` and `make build` were run 2026-12-17 during the K1 rename) |

### Deferred (outside Phase 1 scope) ⚪

- Production Dockerfile.
- GitHub Actions CI (A19). Recommendation: add a minimal CI workflow (lint plus unit and
  integration tests with a PostgreSQL service) early in Phase 2, so ledger work is gated by tests.

---

## Phase 2: Financial Database and Ledger 🟡 In progress

| Item | Status |
|------|--------|
| ERD and ledger design | ⚪ Not started (current task) |
| Core migrations (accounts, ledger, categories, transactions) | ⚪ |
| sqlc queries / `internal/store` | ⚪ (`db/queries/` is empty) |
| Domain modules (`internal/accounts`, `ledger`, …) | ⚪ (no directories exist) |
| `/api/v1` financial endpoints | ⚪ (no `/api/v1` routes registered) |
| Financial integrity tests | ⚪ |

## Phases 3–8 ⚪ Not started

- No Xcode project exists (`frontend/` contains only `README.md`).
- No `cmd/worker`, auth, sync, notifications, backups, monitoring or deployment configuration.

---

## Known issues and inconsistencies

| # | Issue | Proposed resolution |
|---|-------|---------------------|
| K3 | The local working directory is named `PEx-Tracker`, while the brief's tree shows `personal-finance/` and the remote is `moneta`. | Cosmetic; no action needed unless desired |
| K4 | The local toolchain is Go 1.24.4, while `go.mod` requires 1.25.11 (auto-downloaded). | Upgrade local Go (`brew upgrade go`) |

### Resolved

| # | Issue | Resolution |
|---|-------|------------|
| K1 | Code identifiers used `personal-finance`/`finance` instead of Moneta | **Closed 2026-12-17.** Renamed per D18: module `github.com/l-tting/moneta/backend`, Compose `moneta-dev`, databases `moneta`/`moneta_test`, user `moneta`, `application_name` `moneta-api`/`moneta-test`/`moneta-e2e`. Verified by the run above. Intentionally not renamed: the historical `0.1.0` CHANGELOG entry. The planned iOS directory `frontend/FinanceApp/` was later renamed to `frontend/Moneta/` (D19; docs only, since no Xcode project exists yet) |
| K2 | `.env.example` linked to the removed `docs/DEVELOPMENT.md` | **Closed 2026-12-17.** Now links to `docs/DEVELOPMENT-GUIDE.md` |
