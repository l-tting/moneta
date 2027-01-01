# Roadmap

Moneta is built in **eight phases**, as approved in the master brief and [SRD.md §5](SRD.md#5-phases).
Order may change when dependencies require it, but the first release is not expanded without
agreement. Live progress is in [IMPLEMENTATION-STATUS.md](IMPLEMENTATION-STATUS.md).

**About acceptance criteria.** Phase 1 criteria were verified against the repository. Criteria for
Phases 2–8 are derived from the SRD and are *proposed*. Confirm or adjust them when each phase
starts.

| Phase | Name | Status |
|-------|------|--------|
| 1 | Backend Foundation | ✅ Complete |
| 2 | Financial Database and Ledger | 🟡 In progress: ERD drafted, awaiting review |
| 3 | iPhone Application Foundation | Planned |
| 4 | Dashboard and Transaction Management | Planned |
| 5 | Savings, Investments and Net Worth | 🟡 Manual investments and net worth delivered early (D30–D33); savings, assets and liabilities planned |
| 6 | Advanced Financial Management | 🟡 Monthly recurring expenses delivered early (D34–D37); budgets, debts, reports planned |
| 7 | Synchronization and Infrastructure Hardening | Planned |
| 8 | Intelligent Assistant and Extended Platforms | Planned |

---

## Phase 1: Backend Foundation ✅

**Scope:** repository setup, Go backend, PostgreSQL, Docker Compose, migrations, configuration,
logging, health endpoints, basic testing.

**Acceptance criteria** (all verified 2026-12-17):

- [x] Monorepo with `backend/`, `frontend/` and `docs/`; Go module inside `backend/`.
- [x] Local PostgreSQL through Docker Compose, loopback-only, with separate dev and test databases.
- [x] Configuration loaded from the environment and validated at startup.
- [x] Structured logging.
- [x] API connects to PostgreSQL and fails fast if it cannot.
- [x] Versioned, embedded migrations with a CLI; first migration applies and reverses cleanly.
- [x] `/healthz` and `/readyz` working; readiness reflects DB availability.
- [x] Unit, integration and end-to-end tests passing; `go vet` and gofmt clean.

**Deferred out of Phase 1** (never in its scope; tracked for later):

- Production Dockerfile for the api/migrate binaries (Phase 7, or earlier if CI needs it).
- GitHub Actions CI (A19). Recommended early, before Phase 2 code lands; see IMPLEMENTATION-STATUS.

## Phase 2: Financial Database and Ledger 🟡

**Scope:** financial accounts, categories, transactions (income and expense), double-entry ledger,
transfers, balance calculations, financial integrity tests. This is the "core financial engine" in
the SRD.

**Proposed acceptance criteria:**

- [ ] ERD for the ledger and core financial tables designed and reviewed ([ERD.md](ERD.md); drafted 2026-12-17, review pending).
- [ ] Migrations for core tables, each passing the up/down round-trip test.
- [ ] The database rejects unbalanced journal entries (constraint-level test).
- [ ] Ledger rows are append-only; corrections use reversals (test).
- [ ] Income, expense and transfer post correct balanced entries; transfers are not income or expense (tests).
- [ ] Split transactions and opening balances supported.
- [ ] Cached balances equal ledger-derived balances after every operation (reconciliation test).
- [ ] Multi-currency lines store original amount, currency and rate snapshot.
- [ ] Idempotent transaction creation.
- [ ] `/api/v1` endpoints for accounts, categories, transactions and transfers, documented in OpenAPI.
- [ ] sqlc in use for all queries.

## Phase 3: iPhone Application Foundation

**Scope:** SwiftUI project, navigation, design system, GRDB local database, API client,
authentication, basic account and transaction screens.

**Proposed acceptance criteria:** the app builds and runs on a device or simulator with the
tab layout (Dashboard, Transactions, Savings, Investments, Profile); light and dark mode; GRDB
schema with migrations; typed API client generated from or checked against OpenAPI; sign-in with
tokens in Keychain; accounts and transactions listed from the backend. Backend auth (A16) is a
prerequisite.

## Phase 4: Dashboard and Transaction Management

**Scope:** financial dashboard, income and expense recording, transaction history, account
balances, search and filtering, offline transaction recording.

**Proposed acceptance criteria:** dashboard shows liquid balance, monthly income and expenses,
recent transactions; recording works offline and is queued with idempotency keys; search and filter
by account, category and date.

## Phase 5: Savings, Investments and Net Worth

**Scope:** savings goals and contributions, investment records and valuations, assets, liabilities,
net worth.

**Proposed acceptance criteria:** contributions correspond to real ledger movements; reserved and
moved savings are distinguished; net worth = assets − liabilities with no double counting (FI-4);
lent money counted as a receivable (FI-5); manual valuations with history.

## Phase 6: Advanced Financial Management

**Scope:** budgets, recurring activities, debts, reports (including PDF), financial calendar,
multi-currency improvements (automatic rates, overrides, history).

**Proposed acceptance criteria:** budgets use confirmed transactions only; recurring items create
pending occurrences that post only on confirmation (FI-7); reports computed from the ledger;
daily rate refresh with source and timestamp.

## Phase 7: Synchronization and Infrastructure Hardening

**Scope:** background sync and conflict resolution, notifications (in-app, APNs, email), backups
with PITR, monitoring and alerts, production deployment (Droplet, Nginx, Cloudflare), CI/CD,
security hardening.

**Proposed acceptance criteria:** financial conflicts surfaced to the user and never overwritten
(FI-10); a restore from backup tested end to end; staging and production isolated; CI/CD pipeline
per A19; PostgreSQL not publicly reachable.

## Phase 8: Intelligent Assistant and Extended Platforms

**Scope:** insights, anomaly detection, forecasting, natural-language queries, approval-gated
changes, Mac app, web app, external integrations.

**Proposed acceptance criteria:** forecasts labelled as estimates; every assistant-proposed change
requires explicit approval; the assistant cannot execute transactions (A17).
