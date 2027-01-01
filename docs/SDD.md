# Software Design Document

Detailed design of Moneta's modules and conventions. System context and component interactions
are in [ARCHITECTURE.md](ARCHITECTURE.md). Approved decisions and their rationale are in
[DECISIONS.md](DECISIONS.md), cited here by ID. The schema is in [ERD.md](ERD.md).

## 1. Backend layout

```
backend/
├── cmd/api          HTTP server entry point (wiring only)                  [Implemented]
├── cmd/migrate      Schema migration CLI, embedded migrations (D4, D5)     [Implemented]
├── cmd/worker       Background jobs (A5)                                   [Planned]
├── internal/
│   ├── config       Env-based configuration and validation (D3)           [Implemented]
│   ├── server       HTTP transport: routing, middleware, errors, health   [Implemented]
│   ├── platform/    Cross-cutting infrastructure (D16)
│   │   ├── database   pgx pool, migrator                                   [Implemented]
│   │   └── logging    slog setup (D2)                                      [Implemented]
│   ├── store        sqlc-generated queries (D13)                           [Planned, Phase 2]
│   └── <domain>/    accounts, ledger, transactions, categories, …         [Planned]
├── db/migrations    Versioned SQL: schema source of truth and sqlc input
├── db/queries       Hand-written SQL for sqlc                              [Empty]
├── api/openapi.yaml API contract (A4)
├── deployments/     Compose files, Postgres init scripts
├── configs/         Environment templates
└── tests/           End-to-end tests (real HTTP stack + real PostgreSQL)
```

The domain modules planned in the brief are auth, users, accounts, transactions, ledger,
categories, budgets, savings, investments, debts, assets, liabilities, recurring, currencies,
reports, notifications, sync and audit. Each directory is created only when its module is
implemented (D16).

## 2. Layering inside a domain module (from Phase 2)

`HTTP handler → service → repository`

| Layer | Does | Does not |
|-------|------|----------|
| Handler | Decode and validate input, call the service, encode the response or error envelope | Contain business rules or SQL |
| Service | Business rules, authorization, DB transaction boundaries, posting to the ledger | Import `net/http`, write SQL |
| Repository | Run sqlc queries and map rows to domain types | Make business decisions |

Dependencies are passed through constructors. Interfaces are defined by the consumer, and only
where there is a second implementation or a test fake (for example, `server.Pinger`).

## 3. HTTP conventions [Implemented]

- **Routing:** `net/http` mux with method patterns (D1). Client routes go under `/api/v1/…`; ops
  routes are unversioned (D9).
- **Middleware order** (outermost first): request ID (D10) → access log (D11) → panic recovery → mux.
- **Errors:** every error uses `{"error":{"code","message","request_id"}}` (D8). `code` is stable,
  `message` is not, and internal details never reach clients.
- **Timeouts:** ReadHeader 5 s, Read 15 s, Write 30 s, Idle 60 s, MaxHeaderBytes 1 MiB, and a
  graceful shutdown window (`HTTP_SHUTDOWN_TIMEOUT`, default 15 s) (D12).
- **Health:** `GET /healthz` always returns 200 while the process serves. `GET /readyz` pings the
  DB within 2 s and returns 200 or 503 (D9).

Planned for Phase 2+: request-body size limits, JSON decoding that rejects unknown fields, a
validation error format with per-field details, and idempotency-key handling on financial writes.

## 4. Configuration and logging [Implemented]

- `config.Load()` reads environment variables, applies defaults, validates them, and returns every
  error at once (D3). Variables are listed in
  [DEVELOPMENT-GUIDE.md](DEVELOPMENT-GUIDE.md#configuration).
- `DATABASE_URL` holds credentials and is never logged. pgx redacts passwords in parse errors.
- Logging uses `slog`: text format in development, JSON elsewhere (D2).

## 5. Database access [Implemented: connectivity; Planned: queries]

- `database.Connect` builds a pgx pool with `MaxConns`, connect timeout, `timezone=UTC` (D7) and
  `application_name`, then pings so startup fails fast.
- `database.NewMigrator` / `MigrateUp` run the migrations embedded via `db/migrations/embed.go`
  (D4). Closing the migrator also closes its `*sql.DB`.
- Queries will be written in `db/queries/*.sql` and generated into `internal/store` with sqlc
  (D13, `make sqlc`). This is not yet exercised.

## 6. Financial core design (Phase 2: design in progress)

Fixed by approved decisions:

- Amounts are `bigint` minor units plus a currency code, never floats (A7).
- Every journal entry has ≥ 2 ledger lines with debits = credits in base currency KES (A6, A8).
- Ledger rows are append-only. Corrections are reversal entries (A9).
- Cached account balances are updated in the same DB transaction as the ledger lines (A6).
- Foreign-currency lines keep the original amount, currency and rate snapshot (A7).
- Transfers are not income or expense; fees are separate expenses (SRD FI-3).
- Scheduled items are not posted until confirmed (A10).

The proposed schema, integrity triggers and posting flows are in [ERD.md](ERD.md) §3–§16 (awaiting
review; review points in [§15](ERD.md#15-issues-for-review)).

## 7. Testing design [Implemented]

| Level | Location | Needs DB | Run with |
|-------|----------|----------|----------|
| Unit | next to code (`*_test.go`) | No | `make test` |
| Integration | `internal/platform/database` | Yes (`moneta_test`) | `make test-integration` |
| End-to-end | `backend/tests/` | Yes | `make test-integration` |

Integration tests skip unless `TEST_DATABASE_URL` is set (D15) and run serially (`-p 1`) because
they share one database. Every migration must pass `TestMigrationsRoundTrip` (up → down to zero →
up). From Phase 2, financial integrity rules get tests at both the DB-constraint and service level.

## 8. iPhone app design [Planned, Phase 3]

SwiftUI + MVVM with separate Views, ViewModels, domain models, use cases, repository protocols
and implementations, local (GRDB) and remote (URLSession) data sources, and a sync engine (A11, A12).
Target folder layout: `frontend/Moneta/{App,Core,Domain,Data,Features,Shared,Resources}`.
