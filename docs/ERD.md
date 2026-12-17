# Database Design (ERD)

Source of truth: `backend/db/migrations/`. This document explains the schema and
must be updated in the same change as any migration.

## Current schema (version 1)

| Migration | Objects |
|-----------|---------|
| `000001_init` | `set_updated_at()` trigger function |

No domain tables exist yet. They arrive in Phase 2.

## Conventions (apply to all future tables)

| Concern | Convention |
|---------|------------|
| Primary keys | `id uuid PRIMARY KEY DEFAULT uuidv7()` |
| Money | `bigint` minor units plus a `currency char(3)` column. Never `numeric` or float for stored amounts |
| Exchange rates | `numeric` (exact decimal), with source and timestamp recorded |
| Timestamps | `timestamptz`; `created_at` and `updated_at` default `now()` |
| `updated_at` | Maintained by the `set_updated_at()` trigger on mutable tables only |
| Append-only tables | Journal entries, ledger lines and audit log: no `updated_at`, no UPDATE/DELETE in application code |
| Soft state | Archival via status columns. Financial rows are never hard-deleted |
| Integrity | Foreign keys, `CHECK` constraints and unique constraints in the DB, not only in Go |
| Naming | `snake_case`, plural table names, `<table>_<cols>_key/_idx/_check` constraint names |

## Planned domains

Per the SRD: users and auth, currencies and exchange rates, financial accounts, ledger accounts,
categories, transactions, journal entries, ledger lines, budgets, savings goals and contributions,
investments and valuations, debts and receivables, assets and liabilities, recurring rules and
occurrences, receipts (BYTEA), notifications, audit log, sync changes, jobs.

Each domain is designed here before its migration is written.
