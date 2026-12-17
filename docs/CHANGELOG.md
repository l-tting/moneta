# Changelog

Significant changes to Moneta, newest first. Format loosely follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Record changes to decisions
([DECISIONS.md](DECISIONS.md)), schema, API contract and phase status here.

## [Unreleased]

### Changed
- Renamed code identifiers to Moneta (K1, decision D18, supersedes D15's database name):
  - Go module `personal-finance/backend` → `github.com/l-tting/moneta/backend`; all imports updated.
  - Compose project `finance-dev` → `moneta-dev`; databases `finance`/`finance_test` →
    `moneta`/`moneta_test`; database user `finance` → `moneta`; dev password
    `finance_dev_password` → `moneta_dev_password`.
  - `application_name` `finance-api`/`finance-test`/`finance-e2e` →
    `moneta-api`/`moneta-test`/`moneta-e2e`.
  - OpenAPI title `Personal Finance API` → `Moneta API` (spec version unchanged; no contract change).
  - Existing dev setups need a fresh database; see DEVELOPMENT-GUIDE → Migrations.
- Planned iOS app directory renamed `frontend/FinanceApp/` → `frontend/Moneta/` (D19, amends A1).
  Documentation only: no Xcode project existed yet.

### Fixed
- `backend/configs/.env.example` now links to `docs/DEVELOPMENT-GUIDE.md` instead of the removed
  `docs/DEVELOPMENT.md` (K2).

### Documentation
- Restructured project documentation (not yet committed):
  - Added `CLAUDE.md`, `docs/ARCHITECTURE.md`, `docs/DECISIONS.md`, `docs/ROADMAP.md`,
    `docs/IMPLEMENTATION-STATUS.md` and this changelog.
  - Renamed `docs/DEVELOPMENT.md` to `docs/DEVELOPMENT-GUIDE.md`.
  - Moved the decision table (D1–D15) from `SDD.md` to `DECISIONS.md`, added the brief's
    foundational decisions (A1–A19), and recorded two existing but unlisted decisions (D16
    `internal/platform` layout, D17 Go ≥ 1.25).
  - Moved the system overview from `SDD.md` to `ARCHITECTURE.md`.
  - Adopted the project name **Moneta** and the phase names "Backend Foundation" (Phase 1) and
    "Financial Database and Ledger" (Phase 2). The eight-phase plan is unchanged.
  - Marked Phase 1 complete and Phase 2 in progress (ERD design).
  - Added Phase 2 open design questions to `ERD.md`.

## [0.1.0] - 2026-12-17: Phase 1 Backend Foundation

Commit `71bcf22`.

### Added
- Monorepo layout: `backend/` (Go module), `frontend/` (placeholder), `docs/`.
- Environment-based configuration with startup validation.
- Structured logging with `log/slog`.
- PostgreSQL 18 connectivity through a pgx pool (UTC sessions, fail-fast ping).
- Embedded golang-migrate migrations and the `cmd/migrate` CLI. Migration `000001_init` adds the
  `set_updated_at()` trigger function.
- HTTP server with request IDs, access logging, panic recovery, a JSON error envelope, timeouts and
  graceful shutdown.
- `/healthz` (liveness) and `/readyz` (database readiness).
- Docker Compose dev database (`127.0.0.1:15432`) with a separate `finance_test` database.
- Makefile developer workflow; sqlc configuration (not yet exercised).
- OpenAPI spec v0.1.0 covering the ops endpoints and the error envelope.
- Unit, integration and end-to-end tests.
- SRD, SDD, ERD and development guide.
