# Development Guide

How to set up, run, test and change Moneta locally. Architecture is in
[ARCHITECTURE.md](ARCHITECTURE.md); decisions are in [DECISIONS.md](DECISIONS.md).

## Prerequisites

- **Go ≥ 1.25** (D17). `go.mod` declares the toolchain; an older local Go downloads it automatically.
- **Docker** with Compose v2. On macOS, start Docker Desktop first (`open -a Docker`).
- No local installs of PostgreSQL, sqlc or the migrate CLI are needed. Migrations run through
  `cmd/migrate`, and sqlc runs in Docker (`make sqlc`).

## First-time setup

```sh
cd backend
make env          # backend/.env from configs/.env.example (git-ignored)
make db-up        # PostgreSQL 18 (dev db `moneta` + test db `moneta_test`)
make migrate-up
make run
```

Check it works:

```sh
curl -s localhost:8090/healthz   # {"status":"ok"}
curl -s localhost:8090/readyz    # {"status":"ok","checks":{"database":"ok"}}
```

Local ports were chosen to avoid clashing with other projects on this machine (D14):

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
| `AUTH_TOKEN_SECRET` | *required* | ≥32 bytes; signs access tokens. The `.env.example` placeholder is refused outside development. Generate with `openssl rand -base64 48`. Not needed by `cmd/migrate` |
| `AUTH_ACCESS_TOKEN_TTL` | `15m` | Access-token lifetime |
| `AUTH_REFRESH_TOKEN_TTL` | `720h` | Refresh-token lifetime; ≤ session TTL |
| `AUTH_SESSION_TTL` | `2160h` | Absolute session lifetime (refresh never extends it) |
| `AUTH_RATE_LIMIT_PER_IP` / `AUTH_RATE_LIMIT_PER_EMAIL` / `AUTH_RATE_LIMIT_WINDOW` | `100` / `10` / `15m` | In-memory login/register throttling (single process) |
| `HTTP_TRUST_PROXY` | `false` | Use the last `X-Forwarded-For` entry as client IP (only behind Nginx) |
| `TEST_DATABASE_URL` | — | Enables integration tests |

## Migrations

- Files live in `backend/db/migrations/` as `NNNNNN_name.up.sql` / `.down.sql` and are **embedded
  in the binary**.
- Every migration must have a working down migration. `TestMigrationsRoundTrip` enforces this by
  running up → down to zero → up.
- Never edit a migration once it has been applied anywhere shared. Add a new one instead.
- Migrations are an explicit deployment step (`migrate up`). The API never migrates on startup (D5).

### Adding a migration

1. Design the change in [ERD.md](ERD.md) first.
2. `make migrate-new NAME=create_accounts` creates the numbered `.up.sql` / `.down.sql` pair.
3. Write both directions. Add constraints in SQL, not only in Go.
4. `make migrate-up`, then `make test-integration`. The round-trip test must pass.
5. Update ERD.md, IMPLEMENTATION-STATUS.md and CHANGELOG.md in the same change.

**Dirty migration:** if a migration fails halfway, `migrate version` reports `dirty: true`. Fix the
database by hand, then `go run ./cmd/migrate force <version>`. Use this only after understanding
what was applied. (`force` exists but has not been exercised yet.)

**Upgrading from the pre-rename `finance-dev` setup (D18):** the Compose project, database names
and credentials changed, so a checkout from before the rename needs a fresh dev database.
Regenerate `backend/.env` from `configs/.env.example` (check it for local edits first), stop the
old container without deleting its data (`docker compose -p finance-dev -f
deployments/compose.dev.yaml down`, no `-v`), then `make db-up && make migrate-up`. The old
`finance-dev_pgdata` volume is left in place; remove it with `docker volume rm finance-dev_pgdata`
only once you know it holds nothing you need.

## Testing strategy

- **Unit tests** sit next to the code and need no external services (`make test`).
- **Integration tests** skip unless `TEST_DATABASE_URL` is set. They run against the separate
  `moneta_test` database, so they never touch dev data. Packages run serially (`-p 1`) because
  they share that database.
- **End-to-end tests** (`backend/tests/`) drive the real HTTP stack against real PostgreSQL.
- From Phase 2 onward, financial integrity rules (balanced journals, no float money, and so on)
  get dedicated tests at both the database constraint level and the service level.

`make test-integration` prints only package results. To confirm the integration tests actually
ran rather than skipped:

```sh
cd backend && set -a && . ./.env && set +a
go test -p 1 -count=1 -v ./internal/platform/database ./tests | grep -E '^--- '
```

## Health endpoints

- `GET /healthz`: liveness. 200 whenever the process is serving. Does not check dependencies.
- `GET /readyz`: readiness. 200 if PostgreSQL is reachable, 503 otherwise. Failure details are
  logged, never returned.

## Before committing

1. `make lint` and `make test-integration` pass.
2. Documentation updated: [IMPLEMENTATION-STATUS.md](IMPLEMENTATION-STATUS.md) always; ERD, SDD,
   ARCHITECTURE, `api/openapi.yaml` and DECISIONS as relevant; a line in
   [CHANGELOG.md](CHANGELOG.md) for significant changes.
3. No secrets staged (`backend/.env` is git-ignored).

## Documentation map

| Document | Purpose |
|----------|---------|
| [SRD.md](SRD.md) | Requirements (what and why) |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Components and how they interact |
| [SDD.md](SDD.md) | Detailed module design and conventions |
| [ERD.md](ERD.md) | Database schema and design |
| [DECISIONS.md](DECISIONS.md) | Approved decisions (canonical) |
| [ROADMAP.md](ROADMAP.md) | Phases and acceptance criteria |
| [IMPLEMENTATION-STATUS.md](IMPLEMENTATION-STATUS.md) | Actual progress and the current task |
| [CHANGELOG.md](CHANGELOG.md) | Significant changes |
