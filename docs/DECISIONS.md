# Architectural Decisions

The canonical record of approved decisions for Moneta. Other documents link here instead of
restating these decisions.

**Rules**

- An approved decision changes only by explicit agreement with the project owner. Never change one
  silently in code or docs.
- To change a decision, mark the old entry **Superseded by Xn**, add a new entry with its
  rationale, and log the change in [CHANGELOG.md](CHANGELOG.md).
- New decisions made during implementation are added under Part B with a status of **Accepted**
  and the commit that introduced them.

Status values: **Accepted** (approved, in force) · **Superseded** · **Proposed** (awaiting approval).

---

## Part A: Foundational decisions (from the master project brief)

These were set by the project owner before implementation began.

| ID | Decision | Status |
|----|----------|--------|
| A1 | **Monorepo.** Backend (`backend/`) and frontend (`frontend/Moneta/`) are separate applications in one Git repository; the Go module lives inside `backend/`. | Accepted (app directory renamed from `frontend/FinanceApp/` by D19) |
| A2 | **Go modular monolith.** One deployable backend with clearly separated internal modules, plus a worker process built from the same codebase. No microservices. | Accepted |
| A3 | **PostgreSQL is the single source of truth.** Driver: pgx. Queries: hand-written SQL compiled by sqlc. Migrations: golang-migrate, version-controlled. No ORM. | Accepted |
| A4 | **REST over HTTPS**, URL-versioned under `/api/v1`. The OpenAPI spec (`backend/api/openapi.yaml`) is the shared contract for all clients. | Accepted |
| A5 | **PostgreSQL-backed job queue** with Go workers for background processing. No Redis, Kafka or Kubernetes without a demonstrated requirement. | Accepted |
| A6 | **Double-entry ledger is authoritative.** Every financial event produces a balanced journal entry (debits = credits in base currency). Account balances are caches, updated atomically with ledger writes in the same DB transaction. | Accepted |
| A7 | **Money is integer minor units.** No floating point for money anywhere. Exchange rates use exact decimals. Foreign-currency entries keep the original amount, currency and rate snapshot. | Accepted |
| A8 | **Base currency KES.** Historical reports use the historical rate; current net worth uses the latest rate. Rates refresh daily, can be overridden manually, and record source and timestamp. | Accepted |
| A9 | **Reverse, never delete.** Posted accounting entries are corrected with reversal entries; ledger history is preserved. | Accepted |
| A10 | **Scheduled ≠ actual.** Recurring or scheduled items create pending occurrences; a transaction is recorded only after user confirmation. | Accepted |
| A11 | **iPhone app:** Swift, SwiftUI, MVVM with explicit domain and data layers, GRDB/SQLite, URLSession, Swift Concurrency (async/await, actors), Keychain, Face ID. | Accepted |
| A12 | **Offline-first with incremental sync.** Cursors, versions, idempotency keys, change tracking, tombstones and retries. The server is authoritative and validates everything; financial conflicts go to the user and are never silently overwritten. | Accepted |
| A13 | **Receipts in PostgreSQL BYTEA** behind a storage abstraction, so they can move to object storage later. No DigitalOcean Spaces initially. | Accepted |
| A14 | **Hosting:** DigitalOcean Droplet running Docker Compose (api, worker, PostgreSQL) behind Nginx and Cloudflare with HTTPS. PostgreSQL never publicly exposed. Separate dev/staging/prod databases, credentials and secrets. Low cost; no paid infrastructure without justification. | Accepted |
| A15 | **Backups:** scheduled backups with multiple versions, WAL-based point-in-time recovery, off-server storage, verification and periodic restore tests. | Accepted |
| A16 | **Authentication:** email/password, Sign in with Apple, Sign in with Google. Short-lived access tokens, rotating refresh tokens, server-side sessions with revocation and device management. | Accepted |
| A17 | **Assistant is advisory.** It may analyse, recommend and prepare changes, but needs user approval to apply them and never moves money or executes transactions. | Accepted |
| A18 | **Single user first.** Not multi-tenant SaaS initially; the architecture stays clean and extensible. | Accepted |
| A19 | **CI/CD** through GitHub Actions (or equivalent): test → lint → build → image → staging → smoke test → approved production deploy → health check → rollback support. | Accepted (not yet implemented) |

---

## Part B: Implementation decisions

Made while implementing, then reviewed and committed by the project owner.

| ID | Decision | Rationale | Introduced | Status |
|----|----------|-----------|------------|--------|
| D1 | Standard library `net/http` router (Go 1.22+ method/path patterns) | Built-in method and path-parameter routing; no framework dependency | `71bcf22` | Accepted |
| D2 | `log/slog` structured logging: text in development, JSON elsewhere | Standard library; structured; easy to ship to any log backend | `71bcf22` | Accepted |
| D3 | Environment-variable configuration, validated at startup, all errors reported at once | 12-factor; works with Compose secrets; no config framework | `71bcf22` | Accepted |
| D4 | golang-migrate used as a library with migrations **embedded** in the binary, run by `cmd/migrate` | A binary always carries the schema it was tested with; no CLI install | `71bcf22` | Accepted |
| D5 | Migrations never run implicitly on API startup | Schema changes to financial data must be deliberate, observable deployment steps | `71bcf22` | Accepted |
| D6 | PostgreSQL 18 | Native `uuidv7()`: time-ordered UUID keys keep B-tree indexes on append-heavy ledger tables compact | `71bcf22` | Accepted |
| D7 | Every DB session uses `timezone=UTC`; timestamps are `timestamptz` | Correctness never depends on server locale; clients localise for display | `71bcf22` | Accepted |
| D8 | Uniform error envelope `{"error":{"code","message","request_id"}}` | Clients branch on a stable `code`; `request_id` links user reports to server logs | `71bcf22` | Accepted |
| D9 | `/healthz` (liveness, no dependencies) and `/readyz` (DB check), unversioned | A DB outage must not restart a healthy process; ops endpoints are not part of the client API | `71bcf22` | Accepted |
| D10 | Honour a well-formed inbound `X-Request-ID` (≤64 chars, `[A-Za-z0-9._-]`), otherwise generate one | Correlates Nginx and app logs; validation prevents log injection | `71bcf22` | Accepted |
| D11 | Access logs record method, path, status and duration only; never query strings, headers or bodies | These may carry financial data or tokens | `71bcf22` | Accepted |
| D12 | Explicit HTTP server timeouts and graceful shutdown | Protects against slow-client exhaustion; lets in-flight DB transactions complete | `71bcf22` | Accepted |
| D13 | sqlc generates into a single `internal/store` package (pgx/v5) | Avoids cross-module duplication; domain repositories wrap it | `71bcf22` (config only; not yet exercised) | Accepted |
| D14 | Local dev ports: Postgres `127.0.0.1:15432`, API `127.0.0.1:8090` | Avoids collisions with other local projects (5433 and 8080 are taken on the dev machine); loopback-only | `71bcf22` | Accepted |
| D15 | Integration tests use a separate `finance_test` database and are opt-in through `TEST_DATABASE_URL` | `go test ./...` works anywhere; tests can't damage dev data | `71bcf22` | Superseded by D18 (database renamed; approach unchanged) |
| D16 | `internal/platform/` holds cross-cutting infrastructure (database, logging); `internal/server` holds HTTP transport. Domain module directories are created only when implemented, not as empty placeholders. | Keeps the module list in the brief honest; infrastructure is not a business module | `71bcf22` | Accepted |
| D17 | Go toolchain ≥ 1.25 (`go 1.25.11` in `go.mod`) | Required by golang-migrate v4.20.1; Go 1.24 no longer receives updates | `71bcf22` | Accepted |
| D18 | **Moneta naming for code identifiers.** Go module `github.com/l-tting/moneta/backend`; Compose project `moneta-dev`; dev database `moneta`, test database `moneta_test`, database user `moneta` (dev-only password `moneta_dev_password`); `application_name` `moneta-api` for the API, `moneta-test` and `moneta-e2e` for tests. Integration tests still use the separate test database and stay opt-in through `TEST_DATABASE_URL` (restates D15 with the new name). | Product and repository are named Moneta (resolves K1). Renamed before Phase 2 adds many imports, when it was cheapest. The module path matches the GitHub repository | Uncommitted (K1 rename, 2026-12-17) | Accepted |
| D19 | **iOS app directory is `frontend/Moneta/`** (was `frontend/FinanceApp/` in A1). Only the planned directory name changes; A1's monorepo structure, the SDD folder layout and the app architecture (A11) are unchanged. | Matches the product name and D18. No Xcode project existed yet (Phase 3), so this changed documentation only | Uncommitted (2026-12-17), approved by the project owner | Accepted |

D16 and D17 were already reflected in the code and in the SDD layout, but were not listed in the
original D1–D15 table. They are recorded here so the record matches the repository.
