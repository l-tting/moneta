# Moneta

A personal financial management system: accounts, income and expenses on a double-entry ledger,
savings, investments, debts, budgets, net worth, and (eventually) an analytical assistant. Built
for one person first, with a clean, extensible architecture. Base currency is KES.

## Repository layout

A monorepo of independent applications:

| Path | What |
|------|------|
| `backend/` | Go modular monolith: REST API (`cmd/api`), migrations (`cmd/migrate`); worker (`cmd/worker`) planned |
| `frontend/` | SwiftUI iPhone app (Phase 3; not yet created) |
| `docs/` | Project documentation (see below) |
| `CLAUDE.md` | Working instructions for Claude Code sessions |

## Quick start (backend)

Requires Go ≥ 1.25 (older toolchains auto-download it) and Docker.

```sh
cd backend
make env            # create .env from configs/.env.example
make db-up          # start PostgreSQL 18 on 127.0.0.1:15432
make migrate-up     # apply schema migrations
make run            # API on http://127.0.0.1:8090
curl localhost:8090/readyz
```

Full instructions: [docs/DEVELOPMENT-GUIDE.md](docs/DEVELOPMENT-GUIDE.md).

## Status

**Phase 1 (Backend Foundation) is complete. Phase 2 (Financial Database and Ledger) is in
progress:** the current task is designing the ledger ERD before any migration is written.

| Phase | Name | State |
|-------|------|-------|
| 1 | Backend Foundation | ✅ Complete |
| 2 | Financial Database and Ledger | 🟡 In progress (ERD design) |
| 3 | iPhone Application Foundation | Planned |
| 4 | Dashboard and Transaction Management | Planned |
| 5 | Savings, Investments and Net Worth | Planned |
| 6 | Advanced Financial Management | Planned |
| 7 | Synchronization and Infrastructure Hardening | Planned |
| 8 | Intelligent Assistant and Extended Platforms | Planned |

Details: [ROADMAP.md](docs/ROADMAP.md) · [IMPLEMENTATION-STATUS.md](docs/IMPLEMENTATION-STATUS.md)

## Documentation

| Document | Purpose |
|----------|---------|
| [SRD](docs/SRD.md) | Software requirements, including the non-negotiable financial integrity rules |
| [Architecture](docs/ARCHITECTURE.md) | System components and how they interact |
| [SDD](docs/SDD.md) | Detailed module design and conventions |
| [ERD](docs/ERD.md) | Database schema, conventions and Phase 2 design questions |
| [Decisions](docs/DECISIONS.md) | Approved architectural decisions (canonical) |
| [Roadmap](docs/ROADMAP.md) | The eight phases and their acceptance criteria |
| [Implementation status](docs/IMPLEMENTATION-STATUS.md) | What actually exists, and the current task |
| [Development guide](docs/DEVELOPMENT-GUIDE.md) | Setup, commands, testing, migrations |
| [Changelog](docs/CHANGELOG.md) | Significant changes |
