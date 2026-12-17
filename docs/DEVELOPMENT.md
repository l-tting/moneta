# Development Guide

## Prerequisites

- **Go ≥ 1.25.** `go.mod` declares the toolchain; an older local Go downloads it automatically.
- **Docker** with Compose v2.
- No local installs of PostgreSQL, sqlc or the migrate CLI are needed. Migrations run through
  `cmd/migrate`, and sqlc runs in Docker (`make sqlc`).

## First-time setup

```sh
cd backend
make env          # backend/.env from configs/.env.example (git-ignored)
make db-up        # PostgreSQL 18 (dev db `finance` + test db `finance_test`)
make migrate-up
make run
```

Local ports were chosen to avoid clashing with other projects on this machine:

| Service | Address |
|---------|---------|
| PostgreSQL (dev) | `127.0.0.1:15432` (loopback only) |
| API | `127.0.0.1:8090` |

## Make targets

Run `make help` for the full list. The most common ones:

| Target | Purpose |
|--------|---------|
| `make test` | Unit tests only; no database needed |
| `make test-integration` | All tests including PostgreSQL integration tests (`-p 1`, uncached) |
| `make lint` | gofmt check + `go vet` |
| `make migrate-new NAME=create_accounts` | New sequential migration pair |
| `make migrate-up` / `migrate-down` / `migrate-version` | Schema management |
| `make db-psql` | psql shell on the dev database |
| `make db-reset` | Destroy and recreate local data |

## Configuration

All configuration comes from environment variables, validated at startup. An invalid value stops
the process, and all problems are reported at once.

| Variable | Default | Notes |
|----------|---------|-------|
| `APP_ENV` | `development` | `development` \| `staging` \| `production` |
| `HTTP_ADDR` | `:8080` | Listen address. Local `.env` uses `127.0.0.1:8090` |
| `HTTP_SHUTDOWN_TIMEOUT` | `15s` | Grace period for in-flight requests on SIGTERM |
| `DATABASE_URL` | *required* | PostgreSQL URL. Contains credentials and is never logged |
| `DB_MAX_CONNS` | `10` | Pool size (1–1000) |
| `DB_CONNECT_TIMEOUT` | `5s` | Startup ping / dial timeout |
| `LOG_LEVEL` | `info` | `debug` \| `info` \| `warn` \| `error` |
| `LOG_FORMAT` | `text` in development, else `json` | |
| `TEST_DATABASE_URL` | — | Enables integration tests |

## Migrations

- Files live in `backend/db/migrations/` as `NNNNNN_name.up.sql` / `.down.sql` and are **embedded
  in the binary**.
- Every migration must have a working down migration. `TestMigrationsRoundTrip` enforces this by
  running up → down to zero → up.
- Never edit a migration once it has been applied anywhere shared. Add a new one instead.
- Migrations are an explicit deployment step (`migrate up`). The API never migrates on startup.

## Testing strategy

- **Unit tests** sit next to the code and need no external services (`make test`).
- **Integration tests** skip unless `TEST_DATABASE_URL` is set. They run against the separate
  `finance_test` database, so they never touch dev data. Packages run serially (`-p 1`) because
  they share that database.
- **End-to-end tests** (`backend/tests/`) drive the real HTTP stack against real PostgreSQL.
- From Phase 2 onward, financial integrity rules (balanced journals, no float money, and so on)
  get dedicated tests at both the database constraint level and the service level.

## Health endpoints

- `GET /healthz`: liveness. 200 whenever the process is serving. Does not check dependencies.
- `GET /readyz`: readiness. 200 if PostgreSQL is reachable, 503 otherwise. Failure details are
  logged, never returned.
