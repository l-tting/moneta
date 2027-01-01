# MVP Execution Plan

Owner directive (2026-12-25): ship a usable personal-finance MVP first. The long-term roadmap
([ROADMAP.md](ROADMAP.md)) and vision stay; the MVP is a focused first release cutting across the
relevant phases, not a new phase structure. Decisions: D20–D29 in [DECISIONS.md](DECISIONS.md).

## Existing implementation (verified 2026-12-25)

- Phase 1 backend foundation: config, logging, pgx pool, embedded migrations, HTTP server,
  middleware, health endpoints, Compose PostgreSQL 18, Makefile. Tests pass.
- Migration `000001_init` (`set_updated_at()`).
- ERD revision 2: a full future design, used as reference only (D21).
- No `/api/v1` routes, no domain modules, no iOS project.

## Contracts established first (orchestrator, 2026-12-25)

| Contract | Location |
|----------|----------|
| API | `backend/api/openapi.yaml` (v0.2.0-mvp, 21 paths) |
| Users/auth/audit schema | `backend/db/migrations/000002_users_auth.*` |
| Shared HTTP conventions | `backend/internal/httpx` (envelope, strict JSON decoding, 64 KiB limit) |
| Auth context | `backend/internal/auth/context.go` (`auth.UserIDFrom`, `auth.WithIdentity`) |
| Route registration | `server.Deps.Modules []server.Module` (`RegisterRoutes(*http.ServeMux)`) |
| sqlc typing | `backend/sqlc.yaml`: `uuid.UUID`, `time.Time`, pointers for NULLs |

## Remaining MVP work and ownership

| Workstream | Owner | Files owned |
|------------|-------|-------------|
| Ledger schema (migrations 000003+), ledger posting engine, accounts / categories / transactions / dashboard services and handlers, idempotency, integrity tests | Agent **ledger** | `db/migrations/000003+`, `db/queries/{ledger,accounts,categories,transactions,dashboard,idempotency}.sql`, `internal/{ledger,accounts,categories,transactions,dashboard,idempotency}`, ERD MVP section |
| Server hardening (405 JSON, `no-store`, body limits), auth (argon2id, JWT access tokens, rotating refresh tokens, sessions, logout, profile), config | Agent **auth** | `internal/server`, `internal/config`, `internal/auth`, `db/queries/auth.sql`, `configs/.env.example` |
| SwiftUI app: auth, dashboard, accounts, history, add income/expense/transfer, categories, profile | Agent **ios** | `frontend/` |
| End-to-end API tests, iOS integration test run, defect reports | Agent **qa** (after backend lands) | `backend/tests/`, `scripts/` |
| Wiring (`cmd/api/main.go`), `go.mod`, docs, final verification | Orchestrator | `cmd/`, `go.mod`, `docs/`, `Makefile` |

## Dependencies

1. Contracts above → all agents (done).
2. Agents **ledger**, **auth** and **ios** run in parallel. `register` calls the ledger's user
   provisioning (default categories + ledger accounts) through an interface in the same DB
   transaction.
3. Orchestrator wires modules into `cmd/api`, then **qa** runs the end-to-end suite against the
   real stack and the iOS app against the local API.
4. Physical iPhone: needs the owner's Apple developer team for signing, and the API reachable from
   the phone (LAN address).

## Definition of done

See the owner directive's 12 criteria; tracked in [IMPLEMENTATION-STATUS.md](IMPLEMENTATION-STATUS.md).
