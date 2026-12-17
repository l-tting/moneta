# CLAUDE.md

Instructions for Claude Code sessions working on **Moneta**, a personal finance system built as a
Go modular monolith and a SwiftUI iPhone app in one monorepo. This is a financial application:
correctness, data integrity and security come before speed.

## Start of every session

1. **Read the docs before changing anything.** At minimum read
   [docs/IMPLEMENTATION-STATUS.md](docs/IMPLEMENTATION-STATUS.md) (current phase, current task,
   known issues) and [docs/DECISIONS.md](docs/DECISIONS.md). Read the others as the task requires:
   [SRD](docs/SRD.md), [ARCHITECTURE](docs/ARCHITECTURE.md), [SDD](docs/SDD.md),
   [ERD](docs/ERD.md), [ROADMAP](docs/ROADMAP.md), [DEVELOPMENT-GUIDE](docs/DEVELOPMENT-GUIDE.md).
2. **Find the current task** in `IMPLEMENTATION-STATUS.md` → "Current position". Continue from
   there unless the user asks for something else.
3. **Inspect the actual state:** `git status`, `git log --oneline -10`, and the source code relevant
   to the task. The repository is the evidence; docs can lag.
4. **Don't redo completed work.** If something is marked implemented, verify it and build on it.

## Rules

- **Respect approved decisions** in `DECISIONS.md` (A1–A19, D1–D17). Never change one silently. If a
  change seems necessary, explain why and get explicit agreement, then record it as a new or
  superseding entry.
- **Don't ask questions the docs already answer.** Make sensible minor decisions yourself and
  record notable ones in `DECISIONS.md` Part B. Ask only when a wrong guess would be a significant
  mistake.
- **Financial integrity rules (SRD §2, FI-1…FI-15) are non-negotiable.** In particular: never use
  floats for money (integer minor units); every journal entry balances; transfers are neither
  income nor expense; reverse, never delete, posted entries; scheduled items aren't transactions
  until confirmed; update balance caches in the same DB transaction as the ledger.
- **Work in small, tested increments.** Design schema changes in `ERD.md` before writing
  migrations. Every migration needs a working down migration (the round-trip test enforces this).
- **Layering:** handlers have no business logic; services have no SQL; only repositories use sqlc
  output. Don't add technologies (Redis, Kafka, ORMs, frameworks) without a demonstrated need.
- **Explain briefly** what you are implementing, why, where it belongs and how to test it. The user
  is a software engineer who wants to understand the system.
- **Don't commit or push** unless the user asks.

## After meaningful work

1. Run the relevant checks and **report actual results**, including failures:
   - `cd backend && make lint`
   - `make test` (unit) and, with the dev DB up (`make db-up`), `make test-integration`
   - Integration tests *skip silently* without `TEST_DATABASE_URL`. Confirm they ran with the
     verbose command in DEVELOPMENT-GUIDE → Testing strategy.
2. **Update `docs/IMPLEMENTATION-STATUS.md`:** status, evidence, verification date and the next task.
3. Update the other affected docs in the same change: ERD (schema), SDD/ARCHITECTURE (design),
   `backend/api/openapi.yaml` (API), DECISIONS (new decisions), CHANGELOG (significant changes),
   ROADMAP (phase completion).
4. **Never claim something is implemented without verifying it** in code and with a test or run.
   Mark untested items as unverified.

## Environment notes

- Go ≥ 1.25 (auto-downloaded toolchain). Docker Desktop must be running (`open -a Docker`).
- Dev PostgreSQL 18: `127.0.0.1:15432` (DBs `moneta`, `moneta_test`; Compose project `moneta-dev`).
  API: `127.0.0.1:8090`.  Ports 5433 and 8080 are used by other projects on this machine; don't use them.
- `backend/.env` (git-ignored) is created with `make env`. Never commit secrets.
- Code identifiers use the Moneta naming in D18 (Go module `github.com/l-tting/moneta/backend`,
  database user `moneta`). The iOS app will live in `frontend/Moneta/` (D19).
