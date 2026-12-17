# Database Design (ERD)

The source of truth for the schema is `backend/db/migrations/`. This document explains the schema
and must be updated in the same change as any migration.

## 1. Current schema (version 1) [Implemented]

| Migration | Objects |
|-----------|---------|
| `000001_init` | `set_updated_at()` trigger function (keeps `updated_at` current on mutable tables) |

No domain tables exist yet. Verified on 2026-12-17: `migrate version` reports `1 (dirty: false)`.

## 2. Conventions (apply to all future tables)

| Concern | Convention |
|---------|------------|
| Primary keys | `id uuid PRIMARY KEY DEFAULT uuidv7()` (D6) |
| Money | `bigint` minor units plus a `currency char(3)` column. Never `numeric` or float for stored amounts (A7) |
| Exchange rates | `numeric` (exact decimal), with source and timestamp recorded (A8) |
| Timestamps | `timestamptz`; `created_at` and `updated_at` default `now()`; sessions run in UTC (D7) |
| `updated_at` | Maintained by the `set_updated_at()` trigger on mutable tables only |
| Append-only tables | Journal entries, ledger lines and audit log: no `updated_at`, no UPDATE/DELETE in application code (A9) |
| Soft state | Archival via status columns. Financial rows are never hard-deleted |
| Integrity | Foreign keys, `CHECK` constraints and unique constraints in the DB, not only in Go |
| Naming | `snake_case`, plural table names, `<table>_<cols>_key/_idx/_check` constraint names |

## 3. Phase 2 design: open questions

**Status: not started.** This is the current task (see
[IMPLEMENTATION-STATUS.md](IMPLEMENTATION-STATUS.md)). The design must answer these questions and be
reviewed before any Phase 2 migration is written.

1. **Users and ownership.** Is a minimal `users` table needed now for ownership and foreign keys,
   even though auth comes later (A16, A18)?
2. **Chart of accounts.** How do user-facing financial accounts (M-Pesa, bank, cash, MMF…) map to
   ledger accounts? Which ledger account types are needed (asset, liability, income, expense,
   equity) and what is their normal balance?
3. **Categories.** How do income and expense categories map to income and expense ledger accounts?
   Are they hierarchical?
4. **Journal entries and lines.** Columns, sign convention (separate debit/credit columns versus a
   signed amount plus direction), and line-to-entry relationships.
5. **Balance invariant enforcement.** How does the DB guarantee debits = credits per entry (for
   example, a deferred constraint trigger checked at commit), in addition to the service-level
   check (A6)?
6. **Multi-currency lines.** Where to store original amount, currency, base-currency amount and the
   rate snapshot (A7). How rounding to minor units is handled.
7. **Reversals.** How a reversal entry links to the original and how double reversal is prevented
   (A9).
8. **Transfers and fees.** Representation of a transfer, including a cross-currency transfer and a
   separate fee expense (FI-3).
9. **Split transactions.** One transaction spread across several categories.
10. **Opening balances.** Posting an account's opening balance (for example, against an equity
    account).
11. **Balance cache.** Table or column, how it updates atomically, and how it is reconciled against
    the ledger (FI-13).
12. **Idempotency.** Idempotency keys on transaction creation, ahead of offline sync (A12).
13. **Archival rules.** What happens to ledger accounts when a financial account is
    archived (history retained, ACC).

## 4. Planned domains

Per the SRD: users and auth, currencies and exchange rates, financial accounts, ledger accounts,
categories, transactions, journal entries, ledger lines, budgets, savings goals and contributions,
investments and valuations, debts and receivables, assets and liabilities, recurring rules and
occurrences, receipts (BYTEA, A13), notifications, audit log, sync changes, and the job queue.

Each domain is designed in this document before its migration is written.
