# Software Design Document

## 1. Architecture overview

One deployable Go **modular monolith** backed by **PostgreSQL**, serving a REST API under
`/api/v1` to an offline-first SwiftUI iPhone app (Mac and web clients later). Background work
runs in a separate worker process from the same codebase, using a PostgreSQL-backed job queue
(Phase 6/7). There is no Redis, Kafka or Kubernetes until a demonstrated need justifies one.

```
iPhone (SwiftUI + GRDB) ──HTTPS──▶ Cloudflare ─▶ Nginx ─▶ api (Go) ─┐
                                                          worker (Go)┴─▶ PostgreSQL
```

## 2. Backend layout

```
backend/
├── cmd/api          HTTP server entry point (wiring only)
├── cmd/migrate      Schema migration CLI (embedded migrations)
├── cmd/worker       Background jobs (later)
├── internal/
│   ├── config       Env-based configuration + validation
│   ├── server       HTTP transport: routing, middleware, error envelope, health
│   ├── platform/    Cross-cutting infrastructure
│   │   ├── database   pgx pool, migrations
│   │   └── logging    slog setup
│   ├── store        sqlc-generated queries (Phase 2+)
│   └── <domain>/    accounts, ledger, transactions, … (added as implemented)
├── db/migrations    Versioned SQL (source of truth for schema; also sqlc's schema input)
├── db/queries       Hand-written SQL for sqlc
├── api/openapi.yaml API contract
├── deployments/     Compose files, Postgres init scripts
├── configs/         Environment templates
└── tests/           End-to-end tests
```

**Layering inside a domain module** (from Phase 2):
`HTTP handler (decode/validate/encode) → service (business rules, transactions) → repository (SQL via sqlc)`.
Handlers contain no business logic, and services contain no SQL. Dependencies are passed in through
constructors, and interfaces are defined only where a second implementation or a test fake exists.

Domain module directories are created as each module is implemented, not as empty placeholders.

## 3. Design decisions

Decisions made during implementation. They change only by explicit agreement.

| # | Decision | Rationale |
|---|----------|-----------|
| D1 | Standard library `net/http` router (Go 1.22+ patterns) | Method and path-parameter routing are built in, so no framework dependency is needed |
| D2 | `log/slog` for structured logging; text in dev, JSON elsewhere | Standard library, structured, and easy to ship to any log backend later |
| D3 | Environment-variable config, validated at startup, all errors reported at once | 12-factor; works with Docker Compose secrets; no config framework |
| D4 | golang-migrate as a library with **embedded** migrations, run by `cmd/migrate` | A binary always carries the schema it was tested with; one toolchain; no CLI install |
| D5 | Migrations never run implicitly on API startup | Schema changes on financial data must be deliberate, observable deployment steps |
| D6 | PostgreSQL 18 | Native `uuidv7()`: time-ordered UUID keys keep B-tree indexes on append-heavy ledger tables compact |
| D7 | Every DB session uses `timezone=UTC`; timestamps are `timestamptz` | Correctness never depends on server locale; clients localise for display |
| D8 | Uniform error envelope `{"error":{"code","message","request_id"}}` | Clients branch on stable `code`; `request_id` links a user report to server logs |
| D9 | `/healthz` (liveness, no deps) and `/readyz` (DB check), unversioned | A DB outage must not cause restarts of a healthy process; ops endpoints are not part of the client API |
| D10 | Request IDs: honour well-formed inbound `X-Request-ID`, else generate | Correlates Nginx and app logs; validation prevents log injection |
| D11 | Access logs record method, path, status and duration only; never query strings, headers or bodies | These may carry financial data or tokens |
| D12 | Explicit HTTP server timeouts + graceful shutdown | Protects against slow-client exhaustion; lets in-flight DB transactions complete |
| D13 | sqlc generates into a single `internal/store` package (pgx/v5) | One generated package avoids cross-module duplication; domain repositories wrap it |
| D14 | Local dev ports: Postgres `127.0.0.1:15432`, API `127.0.0.1:8090` | Avoids collisions with other local projects; loopback-only binding |
| D15 | Integration tests use a separate `finance_test` database and are opt-in via `TEST_DATABASE_URL` | `go test ./...` works anywhere; tests can't damage dev data |

## 4. Financial core design (Phase 2, to be detailed)

Principles already fixed by the requirements:

- Money is stored as `bigint` minor units, with a currency code on every amount. Floats are never used.
- Double-entry ledger: journal entries with ≥2 ledger lines; debits = credits in base currency
  (KES), enforced by the database as well as the service.
- Ledger rows are append-only. Corrections are reversal entries.
- Cached account balances are updated in the same DB transaction as the ledger lines.
- Foreign-currency lines keep the original amount + currency + exchange-rate snapshot.

The schema design for this goes into [ERD.md](ERD.md) before any code is written.
