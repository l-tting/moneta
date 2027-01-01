# Database Design (ERD)

The source of truth for the schema is `backend/db/migrations/`. This document explains the schema
and must be updated in the same change as any migration.

> **The implemented schema is the MVP schema in [§0](#0-mvp-schema-implemented-d21d23)** (owner
> directive 2026-12-25, D20–D23). **§3 onwards (revision 2) is reference material for future
> phases**: not approved wholesale and not implemented beyond what §0 extracts.

Contents

0. [MVP schema (implemented)](#0-mvp-schema-implemented-d21d23)
1. [Current schema](#1-current-schema-version-1-implemented)
2. [Conventions](#2-conventions-apply-to-all-future-tables)
3. [Design overview](#3-design-overview)
4. [Enumerated types](#4-enumerated-types)
5. [Tables (Phase 2)](#5-tables-phase-2)
6. [Relationships and cardinalities](#6-relationships-and-cardinalities)
7. [Integrity enforcement](#7-integrity-enforcement)
8. [ER diagram](#8-er-diagram)
9. [Double-entry examples](#9-double-entry-examples)
10. [Multi-currency examples](#10-multi-currency-examples)
11. [Transaction lifecycle](#11-transaction-lifecycle)
12. [Balances and reconciliation](#12-balances-and-reconciliation)
13. [Future capabilities (foundation only)](#13-future-capabilities-foundation-only)
14. [Design decisions and rationale](#14-design-decisions-and-rationale)
15. [Issues for review](#15-issues-for-review)
16. [Migration implementation order](#16-migration-implementation-order)
17. [Revision log](#17-revision-log)

---

## 0. MVP schema (implemented, D21–D23)

A lean extract of revision 2 (§3–§7). Single currency KES (D22), flat chart of accounts (D23).
Conventions of §2 apply (uuidv7 keys, `bigint` minor units, composite `(user_id, id)` FKs, `version`
+ `updated_at` triggers on mutable tables, SQLSTATE class `MN` for trigger errors, §7.6).

| Migration | Objects |
|-----------|---------|
| `000002_users_auth` | `users`, `user_credentials`, `sessions`, `refresh_tokens`, `audit_events`; `bump_version()`, `reject_change()` |
| `000003_ledger_accounts` | enums `account_type`, `record_status`; `currencies` (KES); `ledger_accounts`; `account_balances`; `financial_accounts`; `categories` |
| `000004_journal` | enums `journal_entry_kind`, `journal_entry_status`; `journal_entries`; `journal_lines`; posting, immutability, line-validation, reversal and balance-cache triggers |
| `000005_transactions` | enums `transaction_type`, `transaction_status`; `transactions`; `transaction_lines`; deferred transaction↔journal consistency trigger |
| `000006_idempotency` | `idempotency_keys` |
| `000010_recurring_reminder_days` | `recurring_expenses.reminder_days smallint[]` ⊆ {7,3}; CHECK `reminders_enabled = (cardinality > 0)` (D40) |
| `000011_recurring_default_account` | `recurring_expenses.default_account_id uuid NULL` + `default_account_class text NOT NULL DEFAULT 'liquid'` (CHECK = 'liquid'); FK `(user_id, default_account_id, default_account_class)` → `financial_accounts (user_id, id, account_class)`, so only the owner's everyday account (never an investment) can be the default. Preference only: no ledger effect; paying still names its account (D42) |
| `000009_recurring_removal_reminders` | `recurring_expenses.reminders_enabled`, `removed_at`, status `removed` (terminal); payment status `cancelled` (D38–D39) |
| `000008_recurring_expenses` | `recurring_expenses`, `recurring_payments` (D34–D37); no ledger changes |
| `000007_investments` | `financial_accounts.account_class` (`liquid`/`investment`) with investment kinds; system role `valuation_gain_loss`; `transaction_type` value `valuation`; leg rules for investments; `investment_valuations` (D30–D33) |

**Tables (key columns and rules).**

| Table | Purpose and rules |
|-------|-------------------|
| `currencies` | `code` PK, `minor_units`. Only `KES` (2) is seeded |
| `ledger_accounts` | Flat chart: `type` (asset/liability/equity/income/expense), `currency` required exactly for asset/liability, `system_role` (`opening_balance_equity`, unique per user), `status`. `type`, `currency`, `user_id` immutable (MN002). Archiving an asset/liability needs a zero cached balance (MN007, C2); an income/expense account needs no active category mapped to it. Insert trigger creates its `account_balances` row |
| `account_balances` | Cache: `balance` = Σ posted `journal_lines.amount`, `posted_line_count`. Written **only** by triggers (a guard rejects direct writes, MN002) |
| `financial_accounts` | `kind` ∈ `mpesa`, `bank`, `cash` (asset). 1:1 `ledger_account_id`; FK `(user_id, ledger_account_id, ledger_account_type, currency)` → ledger account. Active names unique per user (case-insensitive). Status changes cascade to the ledger account (so archive inherits the zero-balance rule). `kind`, `currency`, `ledger_account_id` immutable |
| `categories` | `kind` income/expense, 1:1 own ledger account via FK `(user_id, ledger_account_id, kind)` → `(user_id, id, type)`; the account must have no `system_role` (C17, MN003). Names unique per `(user, kind)` case-insensitive. `is_default`, `icon`, `color`. No hierarchy in the MVP |
| `journal_entries` | `entry_no` identity, `kind` standard/reversal, `status` draft→posted once (insert must be draft). Posted rows: no `UPDATE`/`DELETE` (MN002). `reverses_entry_id` `UNIQUE` (second reversal → 23505). `transaction_id` → `transactions` (deferrable FK) |
| `journal_lines` | Signed, debit-positive `amount` (≠ 0, \|amount\| ≤ 10^15 integer literal, C10), `currency`, `category_id` snapshot. Insert/update/delete only while the entry is a draft (MN002). The account must be active and match the currency, except reversal lines may hit archived income/expense/equity accounts (C3); category kind = account type; archived categories only on reversals (MN003) |
| `transactions` | User-facing record: `type` income/expense/transfer/opening_balance (immutable, C27), `status` posted/reversed, `transaction_date`, text fields, `current_entry_id` (`NOT NULL`, `UNIQUE`), `version`. No `DELETE`; reversed rows frozen except `notes`. DB backstop: posted date ≤ `current_date + 1` (C19) |
| `transaction_lines` | Legs: exactly one of `financial_account_id` (FK includes currency), `category_id`, `ledger_account_id` (system leg). Signed amounts: account + = money in; category + = income earned / expense incurred |
| `idempotency_keys` | PK `(user_id, key)`, `request_hash` (SHA-256), stored response; written in the write's DB transaction (§7.8) |
| `investment_valuations` | Append-only (no `UPDATE`/`DELETE`). `financial_account_id` must be an investment (FK `(user_id, financial_account_id, account_class)`), `valuation_date`, `value` ≥ 0, `previous_value` (ledger balance before), `change` = value − previous (CHECK), `transaction_id` → the `valuation` transaction, NULL exactly when `change` = 0. A row's effective status follows its transaction (reversed or not) |

**Recurring expenses (migration 8, D34–D37).** `recurring_expenses`: definition (`name`, `amount`,
`currency`, `category_id` → an expense category via FK `(user_id, category_id, category_kind)`,
`frequency` ∈ {`monthly`}, `due_day` 1–31, `start_month`, `generate_from`, `status` active/paused,
`notes`, `version`); user, frequency, currency and start are immutable; no `DELETE`.
`recurring_payments`: one row per `(recurring_expense_id, period_start)` (UNIQUE), snapshot of
`name`, `expected_amount`, `category_id`, `due_date`; `status` pending/paid/skipped; when paid,
`paid_amount`, `payment_date`, `financial_account_id`, `transaction_id` (UNIQUE, FK, must be an
expense) and `paid_recorded_at` are all set (CHECK). A trigger keeps identity immutable and forbids
changing a record whose linked transaction is posted (re-linking is allowed after a reversal); no
`DELETE`. Neither table is referenced by the ledger; the payment transaction is an ordinary expense.

**Investments (migration 7, D30–D33).** `financial_accounts.account_class` is `liquid` (kinds
`mpesa`, `bank`, `cash`) or `investment` (kinds `mmf`, `treasury_bill`, `treasury_bond`, `stock`,
`etf`, `other_investment`); class is immutable. An investment's asset ledger balance is its current
value. Each user has one system income-type ledger account with role `valuation_gain_loss`
(created at registration; backfilled by the migration), excluded from operating income. Leg rules
add: income/expense legs must be liquid accounts; `valuation` = exactly one investment-account leg +
one `valuation_gain_loss` leg. Contributions/withdrawals are ordinary transfers. Per investment:
contributions = Σ positive legs of posted transfers/opening balances, withdrawals = Σ negative legs
of posted transfers, gains = Σ legs of posted valuations; value = contributions − withdrawals +
gains. The down migration deletes every transaction touching an investment with its journal
entries and recomputes the balance cache, so the remaining ledger stays balanced.

**Posting (§7.2).** Insert a draft entry and its lines, then `UPDATE … SET status = 'posted'`. The
`BEFORE UPDATE` trigger checks ≥ 2 lines and Σ `amount` = 0 per currency (MN001, FI-2), and for a
reversal that it mirrors a posted standard entry of the same transaction line-for-line with negated
amounts and `entry_date` ≥ the original's (MN004). The `AFTER UPDATE` trigger adds the line sums to
`account_balances` in `ledger_account_id` order (no deadlocks; FI-13).

**Consistency at COMMIT (§7.5, simplified).** Deferred constraint triggers on `transactions`,
`transaction_lines` and `journal_entries` check (MN005): a posted transaction's current entry is a
posted, unreversed standard entry of it, dated `transaction_date`, whose lines match the legs
one-for-one (account leg ↔ the account's ledger account; category leg ↔ same `category_id`,
income negated; system leg ↔ same account); every other standard entry is reversed; leg rules per
type hold (income: account + income legs; expense: account + expense legs; transfer: ≥ 2 distinct
accounts and only positive expense (fee) legs, C11; opening balance: one account + the
`opening_balance_equity` leg, at most one non-reversed per account, C24). A reversed transaction has
every standard entry reversed.

**Leg layout written by the service.** income: `[account +a, income category +a]`; expense:
`[account −a, expense category +a]`; transfer: `[from −a, to +a]` plus `[from −fee, fee category
+fee]` when there is a fee; opening balance: `[account +a, opening_balance_equity −a]`; valuation:
`[investment +change, valuation_gain_loss −change]` (change signed). A contribution is a transfer
`[everyday −a, investment +a]`; a withdrawal `[investment −a, everyday +a]`.

Corrections (D27): reverse the current entry (dated like the original), replace the legs, post a
new standard entry, repoint `current_entry_id`. Void: reverse and set `status = 'reversed'`.

---

## 1. Current schema (version 1) [Implemented]

| Migration | Objects |
|-----------|---------|
| `000001_init` | `set_updated_at()` trigger function (keeps `updated_at` current on mutable tables) |

No domain tables exist yet. Verified on 2026-12-17: `migrate version` reports `1 (dirty: false)`.

## 2. Conventions (apply to all future tables)

| Concern | Convention |
|---------|------------|
| Primary keys | `id uuid PRIMARY KEY DEFAULT uuidv7()` (D6) |
| Money | `bigint` minor units plus a `currency char(3)` column. Never `numeric` or float for stored amounts (A7). Per-line magnitude is capped at 10^15 minor units (written as the integer literal `1000000000000000`, never `1e15`, which is a `numeric`). `sum()` over `bigint` returns `numeric`, so report sums can't overflow; an additive cache update that would exceed `bigint` raises an error and rolls back, never wraps |
| Exchange rates | `numeric(24,12)` (exact decimal), with source and timestamp recorded (A8) |
| Timestamps | `timestamptz`; `created_at` and `updated_at` default `now()`; sessions run in UTC (D7) |
| Calendar dates | `date` in the user's time zone (`users.timezone`) for business dates such as transaction and entry dates. Timestamps stay UTC |
| `updated_at` | Maintained by the `set_updated_at()` trigger on mutable tables only |
| `version` | `bigint NOT NULL DEFAULT 1` on mutable, user-editable tables. A `BEFORE UPDATE` trigger increments it; writes use `WHERE id = $1 AND version = $2` for optimistic concurrency (FI-10, A12) |
| Ledger immutability | **Posted** journal entries and their lines are immutable, and so are audit events. Journal entries are born `draft` and change state once (`draft → posted`). That transition is the only update a journal entry ever gets, and DB triggers enforce this (A9, §7.3). *Refines the earlier "append-only" wording; see §15 R9* |
| Soft state | Archival via status columns. Financial rows are never hard-deleted |
| Integrity | Foreign keys, `CHECK` constraints, unique constraints and triggers in the DB, not only in Go |
| Ownership | Every user-owned table has `user_id`. Cross-table references include `user_id` (composite FKs), so a row can never reference another user's row (§7.1) |
| Naming | `snake_case`, plural table names, `<table>_<cols>_key/_idx/_check/_fkey` constraint names |
| Custom errors | Trigger errors use SQLSTATE class `MN` (§7.6) so Go can map them to API error codes |

---

## 3. Design overview

### 3.1 Layers

The design separates four concepts that the requirements insist must not be confused:

```
 User-facing layer (mutable, editable, synced)          Accounting layer (authoritative, immutable once posted)
 ─────────────────────────────────────────────          ────────────────────────────────────────────────────────
 financial_accounts  (M-Pesa, Equity Bank, MMF…)  1:1 ──▶ ledger_accounts (chart of accounts: asset/liability/…)
 categories          (Food, Salary, Fees…)        N:1 ──▶ ledger_accounts (income/expense)
 transactions + transaction_lines ── post ──▶ journal_entries + journal_lines ── trigger ──▶ account_balances (cache)
```

- **Ledger accounts** (the chart of accounts) are the accounting buckets: assets, liabilities,
  equity, income and expenses, arranged in a tree.
- **Financial accounts** are the real-world places money lives, such as an M-Pesa wallet, a bank
  account, cash, an MMF, a loan to a friend or a Fuliza overdraft. Each one maps to exactly one
  postable asset or liability ledger account.
- **Categories** are the user-facing labels for income and spending. Each maps to one income or
  expense ledger account (many categories may share one). Budgets and category reports use
  categories; the balance sheet and income statement use ledger accounts.
- **Transactions** are what the user records and edits. **Journal entries** are the immutable
  accounting record. A posted transaction always points to exactly one *current* posted journal
  entry; edits and voids add reversal entries and never change posted rows.

### 3.2 Core rules this schema guarantees

| Rule | How (section) |
|------|---------------|
| Every posted entry balances in base currency (FI-2, A6) | Posting trigger (§7.2) |
| Posted entries and lines can't change or be deleted (FI-11, FI-12, A9) | Guard triggers (§7.3) |
| Corrections are auditable reversals | `reverses_entry_id` + mirror check (§7.4) |
| A transaction and its journal entry never disagree | Deferred constraint trigger at commit (§7.5) |
| Balance cache equals the ledger (FI-13) | Maintained by the posting trigger in the same DB transaction (§7.2, §12) |
| No row references another user's data | Composite `(user_id, id)` FKs (§7.1) |
| No floats for money; rates are exact (FI-1) | `bigint` amounts, `numeric(24,12)` rates |
| Original currency, amount and rate are preserved (FI-15) | Per-line `amount`, `currency`, `base_amount`, `fx_rate`, `fx_rate_kind` (§5.8) |
| Transfers are neither income nor expense (FI-3) | Transfer legs hit only balance-sheet accounts, plus explicit fee legs (§5.10, §9) |
| Money lent is a receivable, not cash (FI-5) | Receivables are asset financial accounts that aren't liquid (§9 E) |
| Nothing is counted twice (FI-4) | Each financial account maps to exactly one ledger account; goals only earmark money (§13) |

### 3.3 Sign convention

All ledger amounts are **signed, debit-positive**: a debit is `> 0` and a credit is `< 0`. An
entry balances when `SUM(base_amount) = 0`. Balances are plain sums. For display, accounts with a
credit normal balance (liability, equity, income) are shown negated.

| Account type | Normal balance | Increase is | Displayed as |
|--------------|----------------|-------------|--------------|
| asset | debit | `+` | `balance` |
| expense | debit | `+` | `balance` |
| liability | credit | `−` | `−balance` |
| equity | credit | `−` | `−balance` |
| income | credit | `−` | `−balance` |

A consequence used throughout: **net worth = Σ balances of asset and liability accounts** (a
liability's balance is already negative).

### 3.4 Scope: Phase 2 vs foundation only

| Implemented in Phase 2 (§5) | Designed now, built later (§13) |
|------------------------------|----------------------------------|
| `currencies`, `exchange_rates`, `users`, `ledger_accounts`, `financial_accounts`, `categories`, `journal_entries`, `journal_lines`, `account_balances`, `transactions`, `transaction_lines`, `idempotency_keys`, `audit_events`, `account_reconciliations`; and, designed now so the API work isn't blocked by a second schema review, `user_credentials`, `user_identities`, `devices`, `sessions`, `refresh_tokens` (§5.15), `receipts`, `receipt_contents` (§5.16) | savings goals and allocations, investment holdings and valuations, debt terms and counterparties, asset details, budgets, recurring rules and occurrences, FX revaluation, sync change feed, job queue |

### 3.5 Answers to the earlier open questions

| # | Question (previous §3) | Answer |
|---|------------------------|--------|
| 1 | Users and ownership | A minimal `users` table now; every table carries `user_id` with composite FKs (§5.3, §7.1). Auth tables are designed in §5.15 |
| 2 | Chart of accounts | `ledger_accounts` tree with five types and normal balances (§3.3, §5.4); default chart in §5.4.1 |
| 3 | Categories | Separate `categories` table, two levels deep, N:1 onto income/expense ledger accounts (§5.6) |
| 4 | Journal entries and lines | Signed debit-positive amounts; one `base_amount` per line (§5.7, §5.8) |
| 5 | Balance invariant | Checked by the posting trigger; cross-table consistency by a deferred constraint trigger (§7.2, §7.5) |
| 6 | Multi-currency lines | `amount`/`currency` (original) + `base_amount` (KES) + `fx_rate` snapshot + provenance (§5.8, §10) |
| 7 | Reversals | `reverses_entry_id UNIQUE`, exact mirror check, no reversal of a reversal (§7.4) |
| 8 | Transfers and fees | One transaction with two or more account legs plus optional expense legs for fees (§5.10, §9 D) |
| 9 | Split transactions | Several category legs in one transaction (§9 C) |
| 10 | Opening balances | `opening_balance` transaction against the system *Opening balance equity* account (§9 A) |
| 11 | Balance cache | `account_balances` table, updated only by the posting trigger (§5.9, §12) |
| 12 | Idempotency | `idempotency_keys` written in the same DB transaction as the write (§5.12) |
| 13 | Archival | Status columns; archiving requires a zero balance; history is never deleted (§7.7) |

---

## 4. Enumerated types

Closed accounting vocabularies are PostgreSQL enums, so sqlc generates typed Go constants.
Product taxonomies that will grow (financial account kinds, system roles) are `text` with a
`CHECK`, which is easier to extend in a migration.

| Type | Values | Notes |
|------|--------|-------|
| `account_type` | `asset`, `liability`, `equity`, `income`, `expense` | Ledger account type; also used for `categories.kind` (restricted to income/expense) so composite FKs can compare them |
| `record_status` | `active`, `archived` | Ledger accounts, financial accounts, categories |
| `journal_entry_status` | `draft`, `posted` | Posting state (§7.3) |
| `journal_entry_kind` | `standard`, `reversal`, `valuation`, `fx_revaluation` | Phase 2 uses `standard` and `reversal`. The other two are reserved for Phase 5/6 (§13, §15 R1/R4) |
| `transaction_type` | `income`, `expense`, `transfer`, `opening_balance`, `adjustment` | Leg rules in §5.10.1 |
| `transaction_status` | `pending`, `posted`, `reversed`, `discarded` | Lifecycle in §11 |
| `transaction_source` | `manual`, `import`, `recurring`, `sync`, `system`, `assistant` | Where the record came from. `assistant` = prepared by the assistant; it is created `pending` and posts only when the user confirms it (A17, §11) |
| `fx_rate_kind` | `base`, `reference`, `implied`, `manual` | Provenance of a line's rate (§5.8) |

---

## 5. Tables (Phase 2)

Column tables list *type*, *null* (✓ = nullable), *default* and *notes*. Every table with
`updated_at` has the `set_updated_at()` trigger, and every table with `version` has the version
trigger (§2).

### 5.1 `currencies` (reference data)

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `code` | `char(3)` | | | **PK**. `CHECK (code ~ '^[A-Z]{3}$')` (ISO 4217) |
| `name` | `text` | | | `CHECK (length(name) BETWEEN 1 AND 60)` |
| `minor_units` | `smallint` | | | ISO exponent, `CHECK (minor_units BETWEEN 0 AND 4)`. Immutable (trigger): changing it would reinterpret every stored amount |
| `is_active` | `boolean` | | `true` | Inactive currencies can't be used for new accounts |
| `created_at` | `timestamptz` | | `now()` | |

Seeded by the migration: `KES` 2, `USD` 2, `EUR` 2, `GBP` 2, `UGX` 0, `TZS` 2. More can be added by
later migrations.

### 5.2 `exchange_rates` (append-only)

One row = "1 unit of `currency` is worth `rate` units of KES on `rate_date`".

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | ✓ | | FK → `users`. `NULL` = shared provider rate; set = the user's manual override |
| `currency` | `char(3)` | | | FK → `currencies`. `CHECK (currency <> 'KES')` |
| `quote_currency` | `char(3)` | | `'KES'` | FK → `currencies`. `CHECK (quote_currency = 'KES')`. Explicit so the direction is never ambiguous |
| `rate` | `numeric(24,12)` | | | `CHECK (rate > 0)`. KES per one major unit of `currency` |
| `rate_date` | `date` | | | Business date the rate applies to |
| `observed_at` | `timestamptz` | | | When the source published or the user entered it |
| `source` | `text` | | | `CHECK (source IN ('provider','manual'))` |
| `provider` | `text` | ✓ | | Provider name, required for `provider`. `CHECK ((source = 'provider') = (provider IS NOT NULL))` |
| `created_at` | `timestamptz` | | `now()` | |

- `CHECK ((source = 'manual') = (user_id IS NOT NULL))`.
- Index `exchange_rates_lookup_idx (currency, rate_date DESC, observed_at DESC)`.
- Append-only: a trigger rejects `UPDATE` and `DELETE`. Corrections are new rows; journal lines keep
  their own snapshot anyway.
- Superkey `UNIQUE (id, currency, rate)` so lines can reference a rate *with* its currency and
  value (§5.8).
- **Who may reference a rate** (trigger on `journal_lines` and `transaction_lines`, MN003): a line
  may reference a provider rate (`user_id IS NULL`) or a manual rate of the **same** user, whose
  `rate_date` is on or before the entry date and at most 7 days earlier. A plain FK can't express
  this because `user_id` is nullable here.
- **Lookup rule** for user U, currency C, date D: take the row with the greatest `rate_date ≤ D`.
  Within that date, U's `manual` rows win over `provider` rows, then the latest `observed_at` wins.
  If there's no rate within 7 days of D, the service rejects the posting and asks for a manual rate
  (it never silently uses a stale rate).

### 5.3 `users`

Profile and ownership only; authentication lives in separate tables (§5.15, A16).

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `email` | `text` | ✓ | | `CHECK (email = lower(email) AND length(email) BETWEEN 3 AND 254)`; unique index `WHERE email IS NOT NULL`. Nullable because Sign in with Apple may share no email; a password login requires one (service + `user_credentials` trigger) |
| `email_verified_at` | `timestamptz` | ✓ | | Set by verification or by a provider that asserts a verified email |
| `display_name` | `text` | | `''` | `CHECK (length(display_name) <= 100)`. May be empty when a provider sends no name |
| `base_currency` | `char(3)` | | `'KES'` | FK → `currencies`. `CHECK (base_currency = 'KES')` (A8). Stored explicitly so a later multi-base change is a migration, not a redesign |
| `timezone` | `text` | | `'Africa/Nairobi'` | IANA name, validated in Go (`time.LoadLocation`). Defines the user's "today" and date boundaries |
| `status` | `text` | | `'active'` | `CHECK (status IN ('active','disabled'))` |
| `created_at`, `updated_at` | `timestamptz` | | `now()` | |
| `version` | `bigint` | | `1` | Optimistic concurrency for profile edits (§2) |

Creating a user also creates their default chart of accounts (§5.4.1) and default categories
(§5.6.1). The Go service does this in the same DB transaction.

### 5.4 `ledger_accounts` (chart of accounts)

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | FK → `users` |
| `parent_id` | `uuid` | ✓ | | Parent in the tree. Composite FK `(user_id, parent_id, type)` → `ledger_accounts (user_id, id, type)`: the parent belongs to the same user **and has the same type** |
| `code` | `text` | ✓ | | Display/sort code such as `1100`. `CHECK (code ~ '^[0-9]{3,6}$')` |
| `name` | `text` | | | `CHECK (length(name) BETWEEN 1 AND 100)` |
| `type` | `account_type` | | | Immutable (trigger) |
| `currency` | `char(3)` | ✓ | | FK → `currencies`. Immutable (trigger). **Required exactly for postable asset/liability accounts**; `NULL` for placeholders and for equity/income/expense accounts, which accept lines in any currency and report in KES |
| `is_placeholder` | `boolean` | | `false` | Grouping node: may have children, may **not** receive journal lines |
| `system_role` | `text` | ✓ | | Marks accounts the system relies on (list below) |
| `description` | `text` | ✓ | | `CHECK (length(description) <= 1000)` |
| `status` | `record_status` | | `'active'` | |
| `created_at`, `updated_at` | `timestamptz` | | `now()` | |
| `version` | `bigint` | | `1` | |

Constraints:

- `ledger_accounts_currency_check`: `CHECK ((type IN ('asset','liability') AND NOT is_placeholder) = (currency IS NOT NULL))`.
- `ledger_accounts_system_role_check`: `system_role IN ('root_asset','root_liability','root_equity','root_income','root_expense','group_cash','group_savings','group_investments','group_receivables','group_property','group_loans','group_credit','group_other_liabilities','group_gains','opening_balance_equity','fx_gain_loss','valuation_gain_loss','reconciliation_adjustment')`.
- Superkeys for composite FKs: `UNIQUE (user_id, id)`, `UNIQUE (user_id, id, type)`,
  `UNIQUE (user_id, id, type, currency)`.
- `UNIQUE NULLS NOT DISTINCT (user_id, parent_id, name)`: sibling names are unique.
- Partial unique indexes: `(user_id, code) WHERE code IS NOT NULL`;
  `(user_id, system_role) WHERE system_role IS NOT NULL`.
- Index `(user_id, parent_id)`.

Triggers (§7.7): the parent must be a placeholder of the same type, with no cycles (walk the
ancestors; the tree is shallow). `is_placeholder` can't become `true` once the account has lines,
nor `false` while it has children. Archiving requires a zero balance and no active children. An
`AFTER INSERT` trigger creates the `account_balances` row.

#### 5.4.1 Default chart (created per user by the service)

`[P]` = placeholder, `role` = `system_role`.

| Code | Name | Type | Notes |
|------|------|------|-------|
| 1000 | Assets [P] | asset | role `root_asset` |
| 1100 | Cash and bank [P] | asset | role `group_cash`. M-Pesa, bank, mobile money, cash |
| 1200 | Savings [P] | asset | role `group_savings` |
| 1300 | Investments [P] | asset | role `group_investments`. MMFs, stocks, fixed deposits… |
| 1400 | Receivables [P] | asset | role `group_receivables`. Money lent (FI-5) |
| 1500 | Property and other assets [P] | asset | role `group_property` |
| 2000 | Liabilities [P] | liability | role `root_liability` |
| 2100 | Loans payable [P] | liability | role `group_loans` |
| 2200 | Credit lines [P] | liability | role `group_credit`. Fuliza, credit cards, overdrafts |
| 2900 | Other liabilities [P] | liability | role `group_other_liabilities` |
| 3000 | Equity [P] | equity | role `root_equity` |
| 3100 | Opening balance equity | equity | role `opening_balance_equity` |
| 4000 | Income [P] | income | role `root_income` |
| 4100–4800 | Salary, Freelance, Business, Gifts, Allowances, Interest, Investment income, Other income | income | One account per default income category |
| 4900 | Gains and losses [P] | income | role `group_gains`. Excluded from "monthly income" (§12.3) |
| 4920 | Valuation gains/losses | income | role `valuation_gain_loss` (used from Phase 5) |
| 4930 | Currency gains/losses | income | role `fx_gain_loss` (used only if §15 R1 adopts posting) |
| 5000 | Expenses [P] | expense | role `root_expense` |
| 5100–5800 | Food, Transport, Housing, Bills and utilities, Subscriptions, Entertainment, Shopping, Healthcare | expense | One account per default expense category |
| 5900 | Fees and charges | expense | Transfer fees, M-Pesa charges, bank charges |
| 5950 | Interest expense | expense | |
| 5980 | Reconciliation adjustments | expense | role `reconciliation_adjustment` (§12.4, §15 R7) |
| 5990 | Other expenses | expense | |

Creating a financial account auto-creates its ledger account under the group for its kind (§5.5),
with the next free code in the group (for example `1101 M-Pesa`).

### 5.5 `financial_accounts`

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | FK → `users` |
| `ledger_account_id` | `uuid` | | | `UNIQUE` (1:1). Immutable |
| `ledger_account_type` | `account_type` | | | `CHECK (ledger_account_type IN ('asset','liability'))`. Copied so the composite FK below can enforce it |
| `kind` | `text` | | | See the kind table below |
| `name` | `text` | | | `CHECK (length(name) BETWEEN 1 AND 100)` |
| `institution` | `text` | ✓ | | e.g. Safaricom, Equity Bank. `length ≤ 100` |
| `currency` | `char(3)` | | | FK → `currencies`. Immutable |
| `is_liquid` | `boolean` | | per kind | Counts towards liquid balance / available spending (DSH). `CHECK (NOT is_liquid OR ledger_account_type = 'asset')` |
| `account_ref_last4` | `text` | ✓ | | Last characters of an account or phone number, for recognition only. `CHECK (account_ref_last4 ~ '^[0-9A-Za-z]{1,4}$')`. Full numbers are never stored |
| `description` | `text` | ✓ | | `length ≤ 1000` |
| `opened_on` | `date` | ✓ | | |
| `status` | `record_status` | | `'active'` | Changing it cascades to the ledger account (trigger, same transaction) |
| `archived_at` | `timestamptz` | ✓ | | `CHECK ((status = 'archived') = (archived_at IS NOT NULL))` |
| `sort_order` | `integer` | | `0` | |
| `created_at`, `updated_at` | `timestamptz` | | `now()` | |
| `version` | `bigint` | | `1` | |

Kinds (`CHECK (kind IN (...))`), their ledger type, the group they're created under and their
`is_liquid` default:

| `kind` | Ledger type | Group | Liquid by default |
|--------|-------------|-------|-------------------|
| `mpesa`, `mobile_money`, `bank`, `cash` | asset | `group_cash` | yes |
| `savings` | asset | `group_savings` | no |
| `mmf`, `investment` | asset | `group_investments` | no |
| `receivable` | asset | `group_receivables` | no (FI-5) |
| `property`, `vehicle`, `other_asset` | asset | `group_property` | no |
| `loan` | liability | `group_loans` | no |
| `credit_line` | liability | `group_credit` | no |
| `other_liability` | liability | `group_other_liabilities` | no |

The user may move an MMF to `group_savings` or mark it liquid. It still has exactly one ledger
account, so it's counted once (FI-4, §15 R10).

Constraints:

- `financial_accounts_kind_type_check`: `CHECK ((kind IN ('loan','credit_line','other_liability')) = (ledger_account_type = 'liability'))`.
- FK `(user_id, ledger_account_id, ledger_account_type, currency)` →
  `ledger_accounts (user_id, id, type, currency)`. The ledger account belongs to the same user,
  has the right type and **has the same currency**, all enforced declaratively.
- Superkeys: `UNIQUE (user_id, id)`, `UNIQUE (user_id, id, currency)`.
- Unique index `(user_id, lower(name)) WHERE status = 'active'`.

### 5.6 `categories`

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | FK → `users` |
| `parent_id` | `uuid` | ✓ | | FK `(user_id, parent_id, kind)` → `categories (user_id, id, kind)`: same user, same kind |
| `kind` | `account_type` | | | `CHECK (kind IN ('income','expense'))`. Immutable |
| `name` | `text` | | | `CHECK (length(name) BETWEEN 1 AND 60)` |
| `ledger_account_id` | `uuid` | | | FK `(user_id, ledger_account_id, kind)` → `ledger_accounts (user_id, id, type)`: an income category maps to an income account, and so on. Must be non-placeholder and have `system_role IS NULL` (trigger), so no category can post to the gains, currency or reconciliation accounts. May be remapped; history is unaffected (§7.5) |
| `icon` | `text` | ✓ | | `length ≤ 50` |
| `color` | `text` | ✓ | | `CHECK (color ~ '^#[0-9A-Fa-f]{6}$')` |
| `sort_order` | `integer` | | `0` | |
| `status` | `record_status` | | `'active'` | |
| `created_at`, `updated_at` | `timestamptz` | | `now()` | |
| `version` | `bigint` | | `1` | |

- Superkeys: `UNIQUE (user_id, id)`, `UNIQUE (user_id, id, kind)`.
- Unique index `NULLS NOT DISTINCT (user_id, kind, parent_id, lower(name))`.
- Index `(ledger_account_id)`.
- **Two levels only** (trigger): a parent must itself have no parent, and a category with children
  can't get a parent. This also makes cycles impossible.

#### 5.6.1 Default categories

Income: Salary, Freelance, Business, Gifts, Allowances, Interest, Investment income, Other income.
Expense: Food, Transport, Housing, Bills and utilities, Subscriptions, Entertainment, Shopping,
Healthcare, Fees and charges, Other. Each default top-level category maps to its own ledger
account (§5.4.1). A new user-created top-level category gets a new ledger account under the
income or expense root. A new subcategory maps to its parent's ledger account by default.

### 5.7 `journal_entries`

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | FK → `users` |
| `entry_no` | `bigint` | | identity | `GENERATED ALWAYS AS IDENTITY`, `UNIQUE`. Human-readable reference; gaps are allowed (§15 R11) |
| `kind` | `journal_entry_kind` | | `'standard'` | |
| `status` | `journal_entry_status` | | `'draft'` | Inserts must be `draft` (trigger) |
| `entry_date` | `date` | | | Accounting date (= transaction date). Backdating allowed |
| `description` | `text` | | `''` | Snapshot of the transaction description. `length ≤ 500` |
| `transaction_id` | `uuid` | ✓ | | FK `(user_id, transaction_id)` → `transactions (user_id, id)`, added in the transactions migration (circular reference) |
| `reverses_entry_id` | `uuid` | ✓ | | `UNIQUE`. FK `(user_id, reverses_entry_id)` → `journal_entries (user_id, id)` |
| `actor` | `text` | | | `CHECK (actor IN ('user','system','import','recurring','sync'))`. There is deliberately no `assistant` value: an assistant-prepared transaction is posted by the user who approves it, so the ledger can never record the assistant as the author of a posting (A17) |
| `request_id` | `text` | ✓ | | Request ID of the API call that created it (D10), for tracing |
| `created_at` | `timestamptz` | | `now()` | |
| `posted_at` | `timestamptz` | ✓ | | Set by the posting trigger |

Constraints:

- `CHECK ((status = 'posted') = (posted_at IS NOT NULL))`.
- `CHECK ((kind = 'reversal') = (reverses_entry_id IS NOT NULL))`.
- `CHECK (kind IN ('standard','reversal') OR transaction_id IS NULL)`: valuation and revaluation
  entries aren't user transactions.
- Superkey `UNIQUE (user_id, id)`.
- Indexes: `(user_id, entry_date, entry_no)`, `(transaction_id)`, and the unique index on
  `reverses_entry_id`.

### 5.8 `journal_lines`

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | |
| `journal_entry_id` | `uuid` | | | FK `(user_id, journal_entry_id)` → `journal_entries (user_id, id)` `ON DELETE CASCADE` (only drafts can be deleted, §7.3) |
| `line_no` | `smallint` | | | `CHECK (line_no >= 1)`; `UNIQUE (journal_entry_id, line_no)` |
| `ledger_account_id` | `uuid` | | | FK `(user_id, ledger_account_id)` → `ledger_accounts (user_id, id)` |
| `category_id` | `uuid` | ✓ | | FK `(user_id, category_id)` → `categories (user_id, id)`. Snapshot of the classification at posting time |
| `amount` | `bigint` | | | Signed, debit-positive, in **minor units of `currency`** (the original amount) |
| `currency` | `char(3)` | | | FK → `currencies` |
| `base_amount` | `bigint` | | | Signed, debit-positive, KES minor units. **The balancing amount** |
| `fx_rate` | `numeric(24,12)` | | | `CHECK (fx_rate > 0)`. KES per one major unit of `currency`, as applied |
| `fx_rate_kind` | `fx_rate_kind` | | | Provenance (§10) |
| `exchange_rate_id` | `uuid` | ✓ | | Set exactly when `fx_rate_kind = 'reference'`. FK `(exchange_rate_id, currency, fx_rate)` → `exchange_rates (id, currency, rate)`: the referenced rate is for **this line's currency** and **equals** the applied rate. Ownership by trigger (§5.2) |
| `original_amount` | `bigint` | ✓ | | Copied from the transaction line (FI-15), so the foreign amount survives edits of the mutable transaction. `> 0` |
| `original_currency` | `char(3)` | ✓ | | FK → `currencies`. Same pairing and `<> currency` checks as `transaction_lines` |
| `memo` | `text` | ✓ | | `length ≤ 500` |
| `created_at` | `timestamptz` | | `now()` | |

Constraints:

- `journal_lines_bounds_check`: `CHECK (amount BETWEEN -1000000000000000 AND 1000000000000000 AND base_amount BETWEEN -1000000000000000 AND 1000000000000000)`.
- `journal_lines_nonzero_check`: `CHECK (amount <> 0 OR base_amount <> 0)`. A line with
  `amount = 0` is allowed only in `fx_revaluation` entries (posting trigger).
- `journal_lines_sign_check`: `CHECK (amount = 0 OR base_amount = 0 OR sign(amount) = sign(base_amount))`.
- `journal_lines_base_check`: `CHECK ((currency = 'KES') = (fx_rate_kind = 'base'))` and
  `CHECK (currency <> 'KES' OR (fx_rate = 1 AND base_amount = amount))`.
- `CHECK ((fx_rate_kind = 'reference') = (exchange_rate_id IS NOT NULL))`.
- Indexes: `(ledger_account_id, journal_entry_id)` (account register, as-of balances);
  `(category_id) WHERE category_id IS NOT NULL` (category reports).

Validation triggers (§7.3): the ledger account is not a placeholder, and its currency (if any)
equals the line currency. It must be active, except that a **reversal** line may hit an archived
income or expense account (an archived asset or liability account never accepts a line, §7.7). If
`category_id` is set, the account type equals the category kind. Archived categories are allowed
only on reversal lines.

### 5.9 `account_balances` (cache)

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `ledger_account_id` | `uuid` | | | **PK**. FK `(user_id, ledger_account_id)` → `ledger_accounts (user_id, id)` |
| `user_id` | `uuid` | | | |
| `native_balance` | `bigint` | ✓ | | Σ `amount` of posted lines. `NULL` for multi-currency accounts (currency `NULL`), where a native sum would mix currencies |
| `base_balance` | `bigint` | | `0` | Σ `base_amount` of posted lines (KES at historical rates) |
| `posted_line_count` | `bigint` | | `0` | Cheap drift check |
| `last_posted_entry_id` | `uuid` | ✓ | | |
| `updated_at` | `timestamptz` | | `now()` | |

The row is created by the `ledger_accounts` insert trigger (`native_balance = 0` when the account
has a currency, otherwise `NULL`). **Only the posting trigger writes this table.** No application
query updates it (§12.1).

### 5.10 `transactions`

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | FK → `users` |
| `type` | `transaction_type` | | | Immutable once posted (trigger, MN002). Changing an expense into a transfer is a void plus a new transaction |
| `status` | `transaction_status` | | | |
| `transaction_date` | `date` | | | User's local date. Backdating allowed |
| `occurred_at` | `timestamptz` | ✓ | | Exact time when known (e.g. from an M-Pesa SMS) |
| `description` | `text` | | `''` | `length ≤ 500` |
| `payee` | `text` | ✓ | | Merchant or counterparty label. `length ≤ 200` |
| `notes` | `text` | ✓ | | `length ≤ 5000` |
| `source` | `transaction_source` | | `'manual'` | |
| `external_ref` | `text` | ✓ | | Upstream reference such as an M-Pesa receipt code. `length ≤ 200` |
| `external_ref_scope` | `text` | ✓ | | Namespace of the reference, e.g. `mpesa`, `equity_bank`, derived by the service from the account. `CHECK ((external_ref IS NULL) = (external_ref_scope IS NULL))` |
| `current_entry_id` | `uuid` | ✓ | | `UNIQUE`. FK `(user_id, current_entry_id)` → `journal_entries (user_id, id)` |
| `posted_at` | `timestamptz` | ✓ | | First posting time |
| `created_at`, `updated_at` | `timestamptz` | | `now()` | |
| `version` | `bigint` | | `1` | |

Constraints:

- `CHECK ((status IN ('posted','reversed')) = (current_entry_id IS NOT NULL))`.
- `CHECK ((status IN ('posted','reversed')) = (posted_at IS NOT NULL))`.
- Superkey `UNIQUE (user_id, id)`.
- Duplicate guard (FI-9): unique index `(user_id, external_ref_scope, external_ref) WHERE external_ref IS NOT NULL`,
  across **all** sources and statuses. Scoping stops two banks' generic references colliding. The same M-Pesa code recorded manually and later imported is
  caught; a discarded import still blocks re-importing it. Looser matches (same account, amount and
  date, no reference) are a service-level *warning* on the pending item, not a constraint.
- Indexes: `(user_id, transaction_date DESC, id DESC)` (history pagination);
  `(user_id) WHERE status = 'pending'` (review queue).
- Triggers: `DELETE` is always rejected (pending items are discarded, not deleted). Rows in
  `reversed` are frozen except `notes`; `discarded` rows are frozen except `notes` and the
  `discarded → pending` restore. Consistency is checked at commit (§7.5).

#### 5.10.1 Leg rules per type

Each transaction line ("leg") targets exactly one of a financial account, a category or (for
system types only) a system ledger account.

| `type` | Account legs | Category legs | System legs |
|--------|--------------|---------------|-------------|
| `income` | ≥ 1 | ≥ 1 `income`, Σ income legs > 0; optional **positive** `expense` legs for deductions withheld at source (PAYE, NSSF, SHIF, withholding tax) | none |
| `expense` | ≥ 1 | ≥ 1, all `expense` | none |
| `transfer` | ≥ 2, on ≥ 2 distinct financial accounts | ≥ 0, all `expense` with `amount > 0` (charges: fees, interest) | none |
| `opening_balance` | exactly 1 | none | exactly 1, role `opening_balance_equity` |
| `adjustment` | exactly 1 | none | exactly 1, role `reconciliation_adjustment` |

A transfer can never carry an income leg or a negative expense leg, so it can never create income
(FI-3). A refund is an `expense` whose category leg is negative (money back into the account,
expense reduced); a refunded transfer fee is such a separate expense refund.

**Leg currencies.** All legs of an `income`, `expense`, `opening_balance` or `adjustment`
transaction share one currency (a foreign purchase on a KES card is recorded in KES with the
`original_amount`, §10.5). Only transfers mix currencies, and every category leg of a transfer uses
the currency of one of its account legs; a fee leg uses the currency of the account that pays it. A financial account has at
most one non-reversed `opening_balance` transaction (consistency trigger, §7.5).

**Dates.** A posted transaction's `transaction_date` is not after the user's local today (FI-7:
future items are scheduled, not recorded). The service enforces this in the user's time zone; the
database backstops it with `CHECK (status <> 'posted' OR transaction_date <= current_date + 1)`
(UTC date plus one day covers every time zone).

### 5.11 `transaction_lines`

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | |
| `transaction_id` | `uuid` | | | FK `(user_id, transaction_id)` → `transactions (user_id, id)` `ON DELETE CASCADE` (transactions are never deleted; the cascade is for tidiness only) |
| `line_no` | `smallint` | | | `CHECK (line_no >= 1)`; `UNIQUE (transaction_id, line_no)` |
| `financial_account_id` | `uuid` | ✓ | | FK `(user_id, financial_account_id, currency)` → `financial_accounts (user_id, id, currency)`: **the leg currency must equal the account currency** |
| `category_id` | `uuid` | ✓ | | FK `(user_id, category_id)` → `categories (user_id, id)` |
| `ledger_account_id` | `uuid` | ✓ | | FK `(user_id, ledger_account_id)` → `ledger_accounts (user_id, id)`. System legs only (§5.10.1) |
| `amount` | `bigint` | | | Signed, minor units of `currency`, `≠ 0`, `abs ≤ 10^15` (integer literal, as in §5.8). Leg sign convention below |
| `currency` | `char(3)` | | | FK → `currencies` |
| `base_amount` | `bigint` | ✓ | | KES minor units. Required once posted |
| `fx_rate` | `numeric(24,12)` | ✓ | | Required once posted |
| `fx_rate_kind` | `fx_rate_kind` | ✓ | | Required once posted |
| `exchange_rate_id` | `uuid` | ✓ | | Same composite FK and ownership trigger as `journal_lines` |
| `original_amount` | `bigint` | ✓ | | Informational foreign amount, e.g. USD 20.00 charged to a KES card (FI-15). `> 0` |
| `original_currency` | `char(3)` | ✓ | | FK → `currencies`. `CHECK ((original_amount IS NULL) = (original_currency IS NULL))`, `CHECK (original_currency <> currency)` |
| `memo` | `text` | ✓ | | `length ≤ 500` |
| `created_at`, `updated_at` | `timestamptz` | | `now()` | |

- `CHECK (num_nonnulls(financial_account_id, category_id, ledger_account_id) = 1)`.
- `CHECK (num_nonnulls(base_amount, fx_rate, fx_rate_kind) IN (0, 3))`, plus the same KES and
  `reference` rules as `journal_lines`.
- Indexes: `(financial_account_id)`, `(category_id)`.

**Leg sign convention (user-friendly) and its mapping to the ledger.** One leg becomes one journal
line, with the same `line_no`:

| Leg target | `amount > 0` means | Journal line account | Journal `amount` |
|------------|--------------------|----------------------|------------------|
| Financial account | Money **into** the account (for a liability: debt paid down) | The account's ledger account | `+amount` |
| Expense category | Expense incurred (negative = refund) | The category's ledger account | `+amount` |
| Income category | Income earned (negative = clawback) | The category's ledger account | `−amount` |
| System ledger account | Debit | That account | `+amount` |

So a transaction balances exactly when its journal entry balances. The same applies to
`base_amount`.

### 5.12 `idempotency_keys`

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `user_id` | `uuid` | | | **PK part**. FK → `users` |
| `key` | `text` | | | **PK part**. Client-supplied `Idempotency-Key`. `length 1–255` |
| `request_method` | `text` | | | |
| `request_path` | `text` | | | |
| `request_hash` | `bytea` | | | SHA-256 of the canonical request body. `CHECK (length(request_hash) = 32)` |
| `response_status` | `smallint` | | | |
| `response_body` | `jsonb` | | | The response as first returned |
| `resource_type` | `text` | ✓ | | e.g. `transaction` |
| `resource_id` | `uuid` | ✓ | | |
| `created_at` | `timestamptz` | | `now()` | |
| `expires_at` | `timestamptz` | | `now() + interval '90 days'` | Long enough for offline clients; purged by a later job |

PK `(user_id, key)`. Index `(expires_at)`. Protocol in §7.8.

### 5.13 `audit_events` (append-only)

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | ✓ | | FK → `users` |
| `occurred_at` | `timestamptz` | | `now()` | |
| `actor` | `text` | | | `CHECK (actor IN ('user','system','import','recurring','sync','assistant'))`. Unlike the journal, `assistant` is valid here: it records proposals the assistant prepared |
| `action` | `text` | | | e.g. `transaction.posted`, `transaction.edited`, `transaction.reversed`, `financial_account.archived`, `category.remapped` |
| `entity_type` | `text` | | | |
| `entity_id` | `uuid` | | | |
| `request_id` | `text` | ✓ | | |
| `changes` | `jsonb` | ✓ | | `{"before": {...}, "after": {...}}` for mutable records |

Indexes: `(user_id, occurred_at DESC)`, `(entity_type, entity_id)`. A trigger rejects `UPDATE` and
`DELETE`. Services write an event in the same DB transaction as every financial change. The
journal is the audit trail of money; this table records who did what to the mutable records.

### 5.14 `account_reconciliations`

Records a user's check of a ledger balance against a real statement or balance (for example, the
balance in an M-Pesa SMS).

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | |
| `financial_account_id` | `uuid` | | | FK `(user_id, financial_account_id)` → `financial_accounts (user_id, id)` |
| `statement_date` | `date` | | | |
| `statement_balance` | `bigint` | | | Native minor units, in the user's sign convention (a liability is positive as "amount owed") |
| `ledger_balance` | `bigint` | | | Ledger balance as of `statement_date` at reconciliation time, same convention |
| `difference` | `bigint` | | generated | `GENERATED ALWAYS AS (statement_balance - ledger_balance) STORED` |
| `adjustment_transaction_id` | `uuid` | ✓ | | FK `(user_id, adjustment_transaction_id)` → `transactions (user_id, id)` |
| `note` | `text` | ✓ | | |
| `created_at` | `timestamptz` | | `now()` | |

Index `(financial_account_id, statement_date DESC)`. Append-only (trigger).

### 5.15 Authentication and sessions (A16)

Designed now so the API wave can build auth on an approved schema. None of these tables holds
financial data. Expired and revoked auth rows *may* be hard-deleted by a purge job (they are not
financial records, FI-11 doesn't apply); revocations are audited in `audit_events` first.

**`user_credentials`** (email/password; 0..1 per user)

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `user_id` | `uuid` | | | **PK**, FK → `users` |
| `password_hash` | `text` | | | PHC string. `CHECK (password_hash LIKE '$argon2id$%')`: argon2id only |
| `password_changed_at` | `timestamptz` | | `now()` | Changing the password revokes every other session (service) |
| `created_at`, `updated_at` | `timestamptz` | | `now()` | |

The login email is `users.email`. Sign in with Apple/Google users may have no credentials row.

**`user_identities`** (Sign in with Apple / Google)

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | FK → `users` |
| `provider` | `text` | | | `CHECK (provider IN ('apple','google'))` |
| `provider_subject` | `text` | | | The provider's stable `sub` claim. `length 1–255` |
| `email_at_link` | `text` | ✓ | | Informational; never used to match accounts automatically |
| `created_at` | `timestamptz` | | `now()` | |

`UNIQUE (provider, provider_subject)`; `UNIQUE (user_id, provider)`.

**`devices`**

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `installation_id` | `uuid` | | | Generated by the app once per install and kept in the Keychain. `UNIQUE (user_id, installation_id)`: signing in again on the same install reuses the device |
| `user_id` | `uuid` | | | FK → `users` |
| `name` | `text` | | | e.g. "Brian's iPhone". `length 1–100` |
| `platform` | `text` | | | `CHECK (platform IN ('ios','macos','web','other'))` |
| `push_token` | `text` | ✓ | | APNs token (notifications wave) |
| `first_seen_at`, `last_seen_at` | `timestamptz` | | `now()` | A first login from a new device raises a new-device alert (SEC) |
| `revoked_at` | `timestamptz` | ✓ | | Remote logout of a device revokes its sessions |

Superkey `UNIQUE (user_id, id)`.

**`sessions`** (one per sign-in; one refresh-token family)

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK**. Carried in the access token as `sid` |
| `user_id` | `uuid` | | | FK → `users` |
| `device_id` | `uuid` | | | FK `(user_id, device_id)` → `devices (user_id, id)` |
| `auth_method` | `text` | | | `CHECK (auth_method IN ('password','apple','google'))` |
| `created_at`, `last_used_at` | `timestamptz` | | `now()` | |
| `expires_at` | `timestamptz` | | | Absolute lifetime (default 90 days); refresh never extends it |
| `revoked_at` | `timestamptz` | ✓ | | |
| `revoke_reason` | `text` | ✓ | | `CHECK (revoke_reason IN ('logout','remote_logout','reuse_detected','password_changed','device_revoked'))`; `CHECK ((revoked_at IS NULL) = (revoke_reason IS NULL))` |

Superkey `UNIQUE (user_id, id)`. Index `(user_id) WHERE revoked_at IS NULL`.

**`refresh_tokens`** (rotating, with reuse detection)

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | |
| `session_id` | `uuid` | | | FK `(user_id, session_id)` → `sessions (user_id, id)` |
| `token_hash` | `bytea` | | | SHA-256 of a 256-bit random token; the token itself is never stored. `UNIQUE`; `CHECK (length(token_hash) = 32)` |
| `issued_at` | `timestamptz` | | `now()` | |
| `expires_at` | `timestamptz` | | | Default 30 days, never after the session's `expires_at` |
| `used_at` | `timestamptz` | ✓ | | Set when rotated |
| `replaced_by_id` | `uuid` | ✓ | | FK → `refresh_tokens (id)`. `CHECK ((used_at IS NULL) = (replaced_by_id IS NULL))` |

Rotation protocol (one DB transaction): look up by `token_hash` `FOR UPDATE`. If the session is
revoked or expired → 401. If `used_at` is already set, the token was **reused**: revoke the whole
session (`reuse_detected`), audit it, return 401. Otherwise set `used_at`, insert the successor,
link `replaced_by_id`, and issue a new access token.

**Access tokens** (proposed E24): short-lived (15 min) signed tokens carrying `sub` (user) and
`sid` (session). The auth middleware verifies the signature **and** checks that the session isn't
revoked (one primary-key lookup), so logout and remote logout take effect immediately rather than
when the token expires.

### 5.16 Receipts (A13)

Metadata and bytes are split so listing receipts never reads the blobs, and so moving content to
object storage later replaces only `receipt_contents` (behind the Go `ReceiptStore` interface).

**`receipts`**

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `id` | `uuid` | | `uuidv7()` | **PK** |
| `user_id` | `uuid` | | | FK → `users` |
| `transaction_id` | `uuid` | | | FK `(user_id, transaction_id)` → `transactions (user_id, id)` |
| `file_name` | `text` | | | `length 1–255` |
| `mime_type` | `text` | | | `CHECK (mime_type IN ('image/jpeg','image/png','image/heic','application/pdf'))`. The service sniffs the content; the client's claim isn't trusted |
| `size_bytes` | `integer` | | | `CHECK (size_bytes BETWEEN 1 AND 10485760)` (10 MiB) |
| `sha256` | `bytea` | | | `CHECK (length(sha256) = 32)` |
| `storage_backend` | `text` | | `'postgres'` | `CHECK (storage_backend IN ('postgres'))`; widened when object storage arrives |
| `deleted_at` | `timestamptz` | ✓ | | Soft delete (tombstone for sync). Receipts are evidence, not ledger rows, so removal is allowed but recorded |
| `created_at`, `updated_at` | `timestamptz` | | `now()` | |
| `version` | `bigint` | | `1` | |

Superkey `UNIQUE (user_id, id)`. Unique index `(transaction_id, sha256) WHERE deleted_at IS NULL`
(no duplicate upload). Index `(user_id, transaction_id)`.

**`receipt_contents`**

| Column | Type | Null | Default | Notes |
|--------|------|------|---------|-------|
| `receipt_id` | `uuid` | | | **PK**. FK `(user_id, receipt_id)` → `receipts (user_id, id)` `ON DELETE CASCADE` |
| `user_id` | `uuid` | | | |
| `content` | `bytea` | | | |

A trigger checks `octet_length(content) = receipts.size_bytes` and `sha256(content) = receipts.sha256`
(built-in `sha256()`), so stored bytes always match their metadata. Content is immutable once
written. A purge job deletes the content of receipts soft-deleted more than 30 days ago.

---

## 6. Relationships and cardinalities

| From | To | Cardinality | Enforced by |
|------|----|-------------|-------------|
| `users` | every owned table | 1 : N | FK `user_id`, `ON DELETE RESTRICT` |
| `ledger_accounts` (parent) | `ledger_accounts` (child) | 1 : N, same type | Composite FK incl. `type` |
| `financial_accounts` | `ledger_accounts` | 1 : 1 | `UNIQUE (ledger_account_id)` + composite FK incl. type and currency |
| `categories` | `ledger_accounts` | N : 1 | Composite FK incl. kind = type |
| `categories` (parent) | `categories` (child) | 1 : N, depth ≤ 2 | Composite FK incl. kind + trigger |
| `ledger_accounts` | `account_balances` | 1 : 1 | PK = FK; created by trigger |
| `journal_entries` | `journal_lines` | 1 : N (≥ 2 when posted) | FK + posting trigger |
| `journal_entries` | `journal_entries` (reversal) | 1 : 0..1 | `UNIQUE (reverses_entry_id)` |
| `ledger_accounts` | `journal_lines` | 1 : N | FK |
| `categories` | `journal_lines` | 1 : N (optional) | FK |
| `transactions` | `transaction_lines` | 1 : N | FK |
| `transactions` | `journal_entries` | 1 : N (original, reversals, re-posts) | FK `journal_entries.transaction_id` |
| `transactions` | `journal_entries` (current) | 1 : 0..1 | `UNIQUE (current_entry_id)` |
| `financial_accounts` / `categories` | `transaction_lines` | 1 : N (optional) | FK |
| `currencies` | accounts, lines, rates | 1 : N | FK |
| `exchange_rates` | `journal_lines`, `transaction_lines` | 1 : N (optional) | FK |
| `financial_accounts` | `account_reconciliations` | 1 : N | FK |
| `users` | `user_credentials` | 1 : 0..1 | PK = FK |
| `users` | `user_identities` | 1 : N (≤ 1 per provider) | FK + `UNIQUE (user_id, provider)` |
| `devices` | `sessions` | 1 : N | Composite FK |
| `sessions` | `refresh_tokens` | 1 : N (a rotation chain) | Composite FK; `replaced_by_id` links the chain |
| `transactions` | `receipts` | 1 : N | Composite FK |
| `receipts` | `receipt_contents` | 1 : 1 | PK = FK |

---

## 7. Integrity enforcement

Go services validate everything first and return friendly errors. The database is the last line of
defence: no bug, script or future module can store an unbalanced, mutated or cross-user ledger.

### 7.1 Ownership

Every parent table has a superkey `UNIQUE (user_id, id)`, and every reference is a composite FK
`(user_id, x_id) → parent (user_id, id)`. A row can therefore never point at another user's
account, category, entry or transaction, even if a service forgets an authorization check.
Including `type`, `kind` or `currency` in the composite FK (ledger parents, categories, financial
accounts, account legs) enforces type and currency agreement declaratively. Row-level security is
not used now; it's an option for Phase 7 hardening.

### 7.2 Posting and the balance invariant

Posting protocol, always inside one DB transaction:

1. `INSERT INTO journal_entries (..., status) VALUES (..., 'draft')`.
2. `INSERT INTO journal_lines ...` (all lines).
3. `UPDATE journal_entries SET status = 'posted' WHERE id = $1`.

`BEFORE UPDATE` trigger `journal_entries_post` (sketch):

```sql
IF OLD.status = 'posted' THEN
  RAISE EXCEPTION 'journal entry % is posted and immutable', OLD.id USING ERRCODE = 'MN002';
END IF;
-- Draft: only status/entry_date/description may change; id, user_id, kind,
-- transaction_id and reverses_entry_id are immutable (MN002 otherwise).
IF NEW.status = 'posted' THEN
  SELECT count(*), coalesce(sum(base_amount), 0), count(*) FILTER (WHERE amount = 0),
         bool_or(fx_rate_kind = 'implied'), count(*) FILTER (WHERE currency <> 'KES')
    INTO n_lines, base_sum, n_zero, has_implied, n_converted
    FROM journal_lines WHERE journal_entry_id = NEW.id;
  IF n_lines < 2                         THEN RAISE ... USING ERRCODE = 'MN001'; END IF;
  IF base_sum <> 0                       THEN RAISE ... USING ERRCODE = 'MN001'; END IF; -- FI-2
  -- Without an implied-rate line, every currency nets to zero on its own (B-3);
  -- implied-rate entries (cross-currency transfers) balance in base only.
  IF NOT has_implied AND EXISTS (SELECT 1 FROM journal_lines WHERE journal_entry_id = NEW.id
        GROUP BY currency HAVING sum(amount) <> 0) AND NEW.kind <> 'fx_revaluation'
                                         THEN RAISE ... USING ERRCODE = 'MN001'; END IF;
  -- base_amount agrees with amount × fx_rate (exact numeric) within the residual
  -- tolerance: at most n_converted minor units per line (B-6).
  IF EXISTS (SELECT 1 FROM journal_lines l JOIN currencies c ON c.code = l.currency
              WHERE l.journal_entry_id = NEW.id AND l.currency <> 'KES' AND l.amount <> 0
                AND abs(l.base_amount - l.amount * l.fx_rate * 10::numeric ^ (2 - c.minor_units)) > n_converted)
                                         THEN RAISE ... USING ERRCODE = 'MN001'; END IF;
  IF n_zero > 0 AND NEW.kind <> 'fx_revaluation' THEN RAISE ... USING ERRCODE = 'MN001'; END IF;
  IF NEW.kind = 'reversal' THEN PERFORM journal_check_reversal(NEW); END IF;      -- §7.4
  NEW.posted_at := now();
END IF;
RETURN NEW;
```

`AFTER UPDATE` trigger `journal_entries_apply_balances`, `WHEN (OLD.status = 'draft' AND NEW.status = 'posted')`:

```sql
FOR r IN SELECT ledger_account_id, sum(amount) AS native, sum(base_amount) AS base, count(*) AS n
           FROM journal_lines WHERE journal_entry_id = NEW.id
          GROUP BY ledger_account_id
          ORDER BY ledger_account_id            -- fixed lock order: no deadlocks between postings
LOOP
  UPDATE account_balances
     SET native_balance      = native_balance + r.native,   -- stays NULL for multi-currency accounts
         base_balance        = base_balance + r.base,
         posted_line_count   = posted_line_count + r.n,
         last_posted_entry_id = NEW.id,
         updated_at          = now()
   WHERE ledger_account_id = r.ledger_account_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'missing balance row' USING ERRCODE = 'MN008'; END IF;
END LOOP;
```

**Why not a deferred trigger for the balance check?** Lines can only be added while the entry is a
draft (§7.3), and all of them exist before the posting `UPDATE`. So the check is complete at that
moment. Checking immediately reports the error at the statement that caused it. A deferred check
would add nothing and fail later, at `COMMIT`, with less context. Deferred constraint triggers are
used where a rule spans several tables and statements whose order varies (§7.5).

Invariant summary for a posted entry: ≥ 2 lines; `Σ base_amount = 0`; unless a line uses an
`implied` rate, `Σ amount = 0` per currency; every converted `base_amount` within tolerance of
`amount × fx_rate`; zero-amount lines only in `fx_revaluation`; reversals mirror their
original exactly.

### 7.3 Immutability and posting states

| Object | Draft | Posted |
|--------|-------|--------|
| `journal_entries` row | Update `entry_date`, `description`, `status → posted`; delete allowed | No `UPDATE`, no `DELETE` (MN002) |
| `journal_lines` rows | Insert, update, delete | No insert, update or delete (MN002) |

- `BEFORE INSERT` on `journal_entries`: `status` must be `draft`, so posting always goes through
  the checked transition.
- `BEFORE INSERT/UPDATE/DELETE` on `journal_lines`: `SELECT status FROM journal_entries WHERE id = … FOR SHARE`.
  If the entry is `posted`, raise MN002. If the entry no longer exists (draft deleted, lines
  removed by cascade), allow it. `FOR SHARE` conflicts with the posting `UPDATE`'s row lock, so a
  line can't slip in while another session posts the entry.
- `BEFORE INSERT/UPDATE` on `journal_lines`: the ledger account must not be a placeholder, its
  currency (if set) must equal the line currency, and it must be `active`, except for reversal
  lines on archived income, expense or equity accounts (§7.7) (MN003). It locks the
  account row `FOR SHARE` so it can't be archived concurrently. If `category_id` is set, the
  category's kind must equal the account type, and an archived category is allowed only on a
  `reversal` entry.
- Phase 2 services never leave drafts behind: they create, fill and post in one DB transaction.
  Persistent drafts are allowed by the schema for future import review, but they never affect
  balances or reports, because everything reads posted rows only.
- Defence in depth (Phase 7): the application role gets no `UPDATE`, `DELETE` or `TRUNCATE` on
  `journal_lines`, `audit_events` and `exchange_rates`, and only `INSERT` and
  `UPDATE (status, entry_date, description)` on `journal_entries`. The triggers already confine
  those updates to drafts. Migrations run as the owner role.

### 7.4 Reversals

- A reversal is a `journal_entries` row with `kind = 'reversal'` and
  `reverses_entry_id = <original>`. `UNIQUE (reverses_entry_id)` makes a second reversal of the
  same entry impossible; with concurrent attempts, one fails with a unique violation and the API
  returns 409.
- `journal_check_reversal` (run at posting, MN004): the original is `posted`, is not itself a
  reversal (to undo a reversal, post a new entry), and belongs to the same transaction, compared
  with `IS NOT DISTINCT FROM` so that entries without a transaction (valuations, Phase 5) can be
  reversed too. The
  reversal's `entry_date ≥` the original's. Its lines match the original's one-for-one by
  `line_no`, with the same `ledger_account_id`, `category_id`, `currency`, `fx_rate`,
  `fx_rate_kind`, `exchange_rate_id`, `original_amount`, `original_currency`, and negated `amount` and `base_amount`.
- The original's base-currency values are mirrored exactly. Re-converting at today's rate would
  leave residues.
- Reversal dating: see §11.3 and §15 R2.

### 7.5 Transaction ↔ journal consistency (deferred constraint triggers)

An edit spans several statements in an order that varies (lock the transaction, reverse, change
the lines, post a new entry, repoint `current_entry_id`), so consistency can only be judged at
`COMMIT`. These triggers use `CREATE CONSTRAINT TRIGGER ... DEFERRABLE INITIALLY DEFERRED FOR EACH ROW`:

- on `transactions` `AFTER INSERT OR UPDATE`;
- on `transaction_lines` `AFTER INSERT OR UPDATE OR DELETE` (checks the parent transaction);
- on `journal_entries` `AFTER UPDATE` when it becomes posted with a `transaction_id` (so reversing
  a transaction's entry without updating the transaction is caught).

They all call `transaction_check_consistency(transaction_id)`, which raises MN005 unless:

| Status | Must hold |
|--------|-----------|
| `pending`, `discarded` | No journal entry references the transaction |
| `posted` | `current_entry_id` is a posted `standard` entry of this transaction with no reversal. Every *other* `standard` entry of this transaction is reversed. The current entry's `entry_date = transaction_date`. Its lines match the transaction lines one-for-one by `line_no`: an account leg ↔ the financial account's ledger account; a category leg ↔ same `category_id` with the mapped sign; a system leg ↔ the same ledger account; equal `amount` and `base_amount` (mapped sign), `currency`, `fx_rate`, `fx_rate_kind`, `exchange_rate_id`, `original_amount`, `original_currency`. The leg rules for the type (§5.10.1) hold |
| `reversed` | Every `standard` entry of this transaction (including the current one) has a posted reversal |

Category legs are compared by `category_id`, not by the category's *current* ledger account, so
remapping a category later never invalidates history.

### 7.6 Error codes

| SQLSTATE | Meaning | API mapping (proposed) |
|----------|---------|------------------------|
| `MN001` | Unbalanced or malformed entry | 422 `ledger_unbalanced` (it indicates a server bug if it ever reaches the DB) |
| `MN002` | Change to a posted / append-only row | 409 `immutable_record` |
| `MN003` | Invalid line account (placeholder, archived, currency mismatch, kind mismatch) | 422 `invalid_account` |
| `MN004` | Invalid reversal | 409 `invalid_reversal` |
| `MN005` | Transaction ↔ journal inconsistency | 500 (bug) |
| `MN006` | Hierarchy violation (account or category tree) | 422 `invalid_hierarchy` |
| `MN007` | Archive refused (non-zero balance or active children) | 409 `account_not_empty` |
| `MN008` | Missing balance row | 500 (bug) |
| `23505` on `reverses_entry_id` | Already reversed | 409 `already_reversed` |
| `23505` on `external_ref` | Duplicate import | 409 `duplicate_import` |

### 7.7 Hierarchy and archival triggers

- Ledger accounts: the parent must be a placeholder of the same type (the type match is declarative
  via the composite FK), and walking the ancestors must not reach the row itself (MN006).
- Categories: depth ≤ 2 (MN006).
- Archiving an **asset or liability** ledger account (and, by cascade, its financial account)
  requires `account_balances.native_balance = 0` and no active children (MN007). The trigger reads
  the balance after taking the row lock, and under `READ COMMITTED` it sees any posting that
  committed first. Archived balance-sheet accounts reject every new line, reversals included, so
  they stay at zero. To edit or void a past transaction that touched one, unarchive it first.
- Archiving an **income, expense or equity** account needs no balance check (their balances are
  cumulative history and are almost never zero). It requires no active children and no active
  category mapped to it (MN007). It then rejects new standard lines but accepts reversal lines, so
  old transactions can still be corrected.
- Unarchiving is allowed.
- `type`, `currency` and `user_id` of ledger accounts, and `currency` and `ledger_account_id` of
  financial accounts, are immutable (MN002).

### 7.8 Idempotency protocol

Inside the write's DB transaction, the service runs
`INSERT INTO idempotency_keys ... ON CONFLICT (user_id, key) DO NOTHING RETURNING ...` first:

- **Inserted:** perform the write, then store the response in the same row before `COMMIT`. If
  the write fails, the rollback removes the key too.
- **Conflict:** a concurrent duplicate blocks on the uncommitted key row until the first
  transaction finishes, then sees the committed row. If `request_hash` matches, return the stored
  response. If it differs, return 422 `idempotency_key_reused`.

### 7.9 Concurrency model

- Isolation is `READ COMMITTED` (the PostgreSQL default) plus explicit row locks. There are no
  `SERIALIZABLE` retry loops.
- Balance updates are additive `UPDATE`s on `account_balances` rows. PostgreSQL re-reads the latest
  committed row after waiting for a lock, so concurrent postings to the same account serialize and
  never lose an update. Locks are taken in `ledger_account_id` order, so two postings can't
  deadlock each other.
- Edits and reversals start with `SELECT ... FROM transactions WHERE id = $1 FOR UPDATE` and check
  `version`. A stale version returns 409 (FI-10), and the client must resolve it; nothing is
  silently overwritten.
- Line inserts lock the target ledger accounts `FOR SHARE`, so archiving and posting can't race.
- Reads of balances and reports see a consistent committed snapshot per statement. Multi-query
  reports that must agree with each other run in one `REPEATABLE READ` read-only transaction.

---

## 8. ER diagram

Phase 2 tables (key columns only; full definitions in §5):

```mermaid
erDiagram
    users ||--o{ ledger_accounts : owns
    users ||--o{ financial_accounts : owns
    users ||--o{ categories : owns
    users ||--o{ transactions : owns
    users ||--o{ journal_entries : owns
    users ||--o{ idempotency_keys : owns
    users ||--o{ audit_events : "acts in"
    currencies ||--o{ exchange_rates : "priced by"
    currencies ||--o{ financial_accounts : denominates
    currencies ||--o{ journal_lines : denominates
    ledger_accounts ||--o{ ledger_accounts : "parent of"
    ledger_accounts ||--|| account_balances : "cached in"
    ledger_accounts ||--o| financial_accounts : "backs"
    ledger_accounts ||--o{ categories : "classifies"
    ledger_accounts ||--o{ journal_lines : "posted to"
    categories ||--o{ categories : "parent of"
    categories ||--o{ journal_lines : "tags"
    categories ||--o{ transaction_lines : "tags"
    financial_accounts ||--o{ transaction_lines : "moves"
    financial_accounts ||--o{ account_reconciliations : "checked by"
    transactions ||--|{ transaction_lines : has
    transactions ||--o{ journal_entries : "posted as"
    transactions |o--o| journal_entries : "current entry"
    journal_entries ||--|{ journal_lines : has
    journal_entries |o--o| journal_entries : "reversed by"
    exchange_rates ||--o{ journal_lines : "rate for"

    users {
        uuid id PK
        text email UK
        char base_currency "KES"
        text timezone
    }
    currencies {
        char code PK
        smallint minor_units
    }
    exchange_rates {
        uuid id PK
        uuid user_id FK "null = provider"
        char currency FK
        numeric rate "KES per unit"
        date rate_date
        text source
    }
    ledger_accounts {
        uuid id PK
        uuid user_id FK
        uuid parent_id FK
        text code
        account_type type
        char currency "asset/liability only"
        bool is_placeholder
        text system_role
        record_status status
    }
    financial_accounts {
        uuid id PK
        uuid user_id FK
        uuid ledger_account_id FK "unique, 1:1"
        text kind
        char currency
        bool is_liquid
        record_status status
    }
    categories {
        uuid id PK
        uuid user_id FK
        uuid parent_id FK
        account_type kind "income or expense"
        uuid ledger_account_id FK
    }
    account_balances {
        uuid ledger_account_id PK
        bigint native_balance
        bigint base_balance
    }
    transactions {
        uuid id PK
        uuid user_id FK
        transaction_type type
        transaction_status status
        date transaction_date
        uuid current_entry_id FK
        text external_ref
        bigint version
    }
    transaction_lines {
        uuid id PK
        uuid transaction_id FK
        smallint line_no
        uuid financial_account_id FK
        uuid category_id FK
        uuid ledger_account_id FK
        bigint amount
        char currency
        bigint base_amount
        numeric fx_rate
    }
    journal_entries {
        uuid id PK
        uuid user_id FK
        bigint entry_no UK
        journal_entry_kind kind
        journal_entry_status status
        date entry_date
        uuid transaction_id FK
        uuid reverses_entry_id FK "unique"
    }
    journal_lines {
        uuid id PK
        uuid journal_entry_id FK
        smallint line_no
        uuid ledger_account_id FK
        uuid category_id FK
        bigint amount "signed, original ccy"
        char currency
        bigint base_amount "signed, KES"
        numeric fx_rate
        fx_rate_kind fx_rate_kind
    }
    account_reconciliations {
        uuid id PK
        uuid financial_account_id FK
        date statement_date
        bigint statement_balance
        bigint difference
    }
    idempotency_keys {
        uuid user_id PK
        text key PK
        bytea request_hash
    }
    audit_events {
        uuid id PK
        text action
        text entity_type
        uuid entity_id
    }
```

Future tables (§13) and how they attach to the core:

```mermaid
erDiagram
    financial_accounts ||--o{ goal_allocations : "earmarked in"
    savings_goals ||--o{ goal_allocations : has
    savings_goals ||--o{ goal_contributions : has
    transactions ||--o{ goal_contributions : "funds"
    financial_accounts ||--o{ investment_holdings : holds
    instruments ||--o{ investment_holdings : "of"
    investment_holdings ||--o{ investment_valuations : "valued by"
    journal_entries ||--o| investment_valuations : "posted as"
    financial_accounts ||--o| debt_terms : "terms of"
    counterparties ||--o{ debt_terms : "owes / is owed"
    financial_accounts ||--o| asset_details : "details of"
    budgets ||--o{ budget_periods : has
    budget_periods ||--o{ budget_lines : has
    categories ||--o{ budget_lines : "limits"
    recurring_rules ||--o{ recurring_occurrences : generates
    recurring_occurrences |o--o| transactions : "confirmed as"
    transactions ||--o{ receipts : "evidenced by"
```

---

## 9. Double-entry examples

Amounts are shown in major units for readability; they are stored in minor units (KES 5,000.00 is
`500000`). Dr = positive, Cr = negative. All KES, so `base_amount = amount` and `fx_rate = 1`.
Account codes follow §5.4.1, and new financial accounts get codes such as `1101`.

**A. Opening balances (2026-12-01).** M-Pesa holds 5,000, Equity Bank holds 120,000 and Fuliza is
owed 500. These are three `opening_balance` transactions, each one account leg plus one system leg.

| Entry | Account | Dr / Cr | Amount |
|-------|---------|---------|-------:|
| 1 | 1101 M-Pesa | Dr | +5,000.00 |
| 1 | 3100 Opening balance equity | Cr | −5,000.00 |
| 2 | 1102 Equity Bank | Dr | +120,000.00 |
| 2 | 3100 Opening balance equity | Cr | −120,000.00 |
| 3 | 3100 Opening balance equity | Dr | +500.00 |
| 3 | 2201 Fuliza | Cr | −500.00 |

Net worth = 5,000 + 120,000 − 500 = **124,500**, which is exactly −(balance of 3100).

**B. Income: salary of 85,000 into Equity Bank.** Legs: `[1102: +85,000] [Salary: +85,000]`.

| Account | Dr / Cr | Amount |
|---------|---------|-------:|
| 1102 Equity Bank | Dr | +85,000.00 |
| 4100 Salary | Cr | −85,000.00 |

**C. Split expense: a 3,000 supermarket bill paid by M-Pesa** (food 2,200, household 800).
Legs: `[1101: −3,000] [Food: +2,200] [Shopping: +800]`.

| Account | Category | Dr / Cr | Amount |
|---------|----------|---------|-------:|
| 1101 M-Pesa | | Cr | −3,000.00 |
| 5100 Food | Food | Dr | +2,200.00 |
| 5700 Shopping | Shopping | Dr | +800.00 |

**D. Transfer with a fee: 10,000 from M-Pesa to Equity Bank, with a 57 transaction charge** (FI-3).
Legs: `[1101: −10,057] [1102: +10,000] [Fees: +57]`.

| Account | Dr / Cr | Amount |
|---------|---------|-------:|
| 1101 M-Pesa | Cr | −10,057.00 |
| 1102 Equity Bank | Dr | +10,000.00 |
| 5900 Fees and charges | Dr | +57.00 |

Income is unchanged and expenses rise by only the 57 fee. The 10,000 moved between the user's own
accounts and appears in no income or expense report.

**E. Lending money: 2,000 lent to a friend, 1,500 repaid, 500 written off** (FI-5). The
receivable is a financial account of kind `receivable`, ledger `1401`, and is not liquid.

| Step | Type | Account | Dr / Cr | Amount |
|------|------|---------|---------|-------:|
| Lend | transfer | 1401 Loan to a friend | Dr | +2,000.00 |
| | | 1101 M-Pesa | Cr | −2,000.00 |
| Repay | transfer | 1101 M-Pesa | Dr | +1,500.00 |
| | | 1401 Loan to a friend | Cr | −1,500.00 |
| Write off | expense | 5990 Other expenses (or a "Bad debts" category) | Dr | +500.00 |
| | | 1401 Loan to a friend | Cr | −500.00 |

Lending leaves net worth unchanged but lowers the liquid balance by 2,000. Only the write-off is an
expense.

**F. Saving into an MMF and earning interest** (FI-4). Transfer 20,000 from the bank to the MMF
(ledger `1301`, kind `mmf`), then 180 of interest is credited.

| Step | Account | Dr / Cr | Amount |
|------|---------|---------|-------:|
| Transfer | 1301 MMF | Dr | +20,000.00 |
| | 1102 Equity Bank | Cr | −20,000.00 |
| Interest (income) | 1301 MMF | Dr | +180.00 |
| | 4600 Interest | Cr | −180.00 |

The MMF exists once in the ledger. A savings goal that "uses" it only earmarks part of its balance
(§13) and creates no ledger lines, so it can't be counted twice.

**G. Borrowing on a credit line: Fuliza covers 500 of a purchase, repaid later.**

| Step | Type | Account | Dr / Cr | Amount |
|------|------|---------|---------|-------:|
| Draw | transfer | 1101 M-Pesa | Dr | +500.00 |
| | | 2201 Fuliza | Cr | −500.00 |
| Repay + fee | transfer | 2201 Fuliza | Dr | +500.00 |
| | | 5900 Fees and charges | Dr | +5.00 |
| | | 1101 M-Pesa | Cr | −505.00 |

Outstanding Fuliza debt reduces net worth while it exists (FI-6).

**H. Correction by reversal.** Example C should have been 3,200 (food 2,400). The transaction's
current entry E1 is reversed by R1, and a new entry E2 is posted, all in one DB transaction.
`transactions.current_entry_id` moves from E1 to E2 (§11.3).

| Entry | Kind | Account | Amount |
|-------|------|---------|-------:|
| E1 | standard | 1101 M-Pesa / 5100 Food / 5700 Shopping | −3,000.00 / +2,200.00 / +800.00 |
| R1 (reverses E1) | reversal | 1101 M-Pesa / 5100 Food / 5700 Shopping | +3,000.00 / −2,200.00 / −800.00 |
| E2 | standard | 1101 M-Pesa / 5100 Food / 5700 Shopping | −3,200.00 / +2,400.00 / +800.00 |

The net effect equals E2 alone, and all three entries remain for audit. **Voiding** a transaction
is R1 alone, and the transaction moves to `reversed`.

---

## 10. Multi-currency examples

### 10.1 Rules

- **Rate direction:** `fx_rate` = KES per one *major* unit of the line currency.
- **Conversion:** `base_amount = round_half_even(amount × fx_rate × 10^(2 − minor_units(currency)))`,
  where 2 is KES's exponent. It's computed with exact rational arithmetic in Go (`math/big.Rat`),
  never with floats.
- **Rounding residual:** after converting every line, if `Σ base_amount ≠ 0`, the residual (at most
  one minor unit per converted line; larger means a bug and the posting is refused) is added to the
  converted line with the largest absolute base amount (lowest `line_no` on ties). The entry then
  balances exactly. If applying the residual would make that line zero or flip its sign, the
  posting is refused.
- **Rate choice (`fx_rate_kind`):**
  - `base`: KES lines, rate 1.
  - `reference`: the rate from `exchange_rates` for the transaction date (§5.2 lookup), with
    `exchange_rate_id` set.
  - `manual`: the user typed the rate for this transaction.
  - `implied`: derived from the transaction itself. Foreign → KES: rate = `KES received ÷ foreign
    principal sent`, applied to every line in the foreign currency. KES → foreign: rate = `KES
    principal sent ÷ foreign received`. Foreign → other foreign (e.g. USD → EUR): the source side
    uses its `reference` rate, and the destination gets the implied rate `|source principal base| ÷
    destination amount`. An implied rate is rounded half-even to 12 decimal places, stored, and
    every base amount is computed from the stored rate.
- **Valuation basis:** lines are valued at the spot rate of their date (historical cost).
  `account_balances.base_balance` is therefore a historical KES amount. **Current** values use
  `native_balance × latest rate` (A8). The difference is the cumulative currency gain or loss
  (§10.6), which is computed rather than posted in Phase 2 (§15 R1).

Rates used below: USD 129.00 on 2026-12-05, 128.50 on 2026-12-10, latest 130.00 on 2026-12-17. A
financial account "Payoneer USD" has currency USD (ledger `1103`).

### 10.2 Foreign income into a foreign account

$500.00 of freelance income on 12-05 at the reference rate 129.00:

| Account | `amount` (USD minor) | `currency` | `fx_rate` | `base_amount` (KES minor) |
|---------|----------------------:|-----------|----------:|--------------------------:|
| 1103 Payoneer USD | +50000 | USD | 129.00 | +6450000 |
| 4200 Freelance | −50000 | USD | 129.00 | −6450000 |

All lines are USD, so both `Σ amount = 0` and `Σ base_amount = 0` are enforced.

### 10.3 Split foreign expense with a rounding residual

$10.01 subscription on 12-10 at 128.50, split into Subscriptions $6.67 and Entertainment $3.34:

| Line | `amount` | Exact KES minor | Rounded (half-even) | After residual |
|------|---------:|----------------:|--------------------:|---------------:|
| 1103 Payoneer USD | −1001 | −128628.5 | −128628 | **−128629** |
| 5500 Subscriptions | +667 | +85709.5 | +85710 | +85710 |
| 5600 Entertainment | +334 | +42919.0 | +42919 | +42919 |
| Σ | 0 | | +1 | **0** |

The residual of −1 goes to the largest line (Payoneer). The stored `fx_rate` stays 128.50.

### 10.4 Cross-currency transfer with a fee (implied rate)

On 12-10, $300.00 is sent from Payoneer, $3.00 Payoneer fee, and KES 38,250.00 arrives in Equity Bank.
The implied rate is 38,250.00 ÷ 300.00 = **127.50**; the reference rate that day was 128.50.
Legs: `[1103: −303.00 USD] [1102: +38,250.00 KES] [Fees: +3.00 USD]`.

| Account | `amount` | `currency` | `fx_rate` | `fx_rate_kind` | `base_amount` |
|---------|---------:|-----------|----------:|----------------|--------------:|
| 1103 Payoneer USD | −30300 | USD | 127.50 | implied | −3863250 |
| 1102 Equity Bank | +3825000 | KES | 1 | base | +3825000 |
| 5900 Fees and charges | +300 | USD | 127.50 | implied | +38250 |
| Σ | (mixed) | | | | **0** |

The only expense is the KES 382.50 fee. The spread against the reference rate (KES 300) is **not**
booked as a loss (see §15 R8).

### 10.5 Foreign purchase charged to a KES account

A USD 20.00 purchase is charged KES 2,600.00 on the Equity Bank card. The money that moved is KES,
so the journal is KES-only. The transaction line keeps `original_amount = 2000`,
`original_currency = USD` (FI-15).

| Account | `amount` | `currency` | `base_amount` |
|---------|---------:|-----------|--------------:|
| 1102 Equity Bank | −260000 | KES | −260000 |
| 5700 Shopping | +260000 | KES | +260000 |

### 10.6 Current value and currency difference (12-17, latest rate 130.00)

Payoneer USD after 10.2–10.4:

| | Native (USD) | Base (KES, historical) |
|-|-------------:|-----------------------:|
| 10.2 income | +500.00 | +64,500.00 |
| 10.3 expense | −10.01 | −1,286.29 |
| 10.4 transfer | −303.00 | −38,632.50 |
| **Balance** | **186.99** | **24,581.21** |

- Current value = 186.99 × 130.00 = **KES 24,308.70**. This is what net worth uses (A8).
- Cumulative currency difference = 24,308.70 − 24,581.21 = **−272.51** (a loss), shown in reports.
- If §15 R1 later adopts posting, a Phase 6 `fx_revaluation` entry would record it: Payoneer
  `amount 0, base −27251`; 4930 Currency gains/losses `KES +27251`. Payoneer's base balance would
  then equal its current value.

---

## 11. Transaction lifecycle

```mermaid
stateDiagram-v2
    [*] --> pending: import / assistant draft
    [*] --> posted: record (manual) / confirm occurrence
    pending --> posted: confirm
    pending --> discarded: reject
    discarded --> pending: restore
    posted --> posted: edit (reverse + re-post)
    posted --> reversed: void (reverse)
    reversed --> [*]
    discarded --> [*]
```

`pending` covers FI-8 (imports awaiting review) and assistant-prepared drafts awaiting the user's
approval (A17). It has no journal entry, so it never affects balances, budgets or reports.
Scheduled and recurring items (FI-7, A10) are **not** transactions at all: they live in
`recurring_occurrences` (§13), and confirming an occurrence creates the transaction directly as
`posted`.

Every flow below runs in **one** DB transaction. Each one also writes an `audit_events` row and,
for API calls with an `Idempotency-Key`, an `idempotency_keys` row.

### 11.1 Record (manual) or confirm (pending → posted)

1. Validate: ownership, active accounts and categories, the type's leg rules, rates available.
2. Compute `base_amount`, `fx_rate` and `fx_rate_kind` for every leg (§10.1).
3. Insert the transaction with `status = 'posted'` (or lock the pending one `FOR UPDATE` and check
   its `version`), and insert or update the lines.
4. Insert a draft journal entry (`kind = standard`, `entry_date = transaction_date`) with one line
   per leg (§5.11 mapping), then `UPDATE ... SET status = 'posted'`. The balance check and
   balance cache update run here.
5. Set `current_entry_id` and `posted_at`.
6. `COMMIT`. The deferred consistency check (§7.5) runs here.

### 11.2 Discard (pending → discarded)

Lock and check the version, then set `status = 'discarded'`. There's no ledger effect. A discarded
item can be restored to `pending` (a mistaken rejection would otherwise block its re-import forever). The row is
kept for audit and so that `external_ref` still blocks re-imports.

### 11.3 Edit a posted transaction

1. `SELECT ... FOR UPDATE` and check `version`.
2. If only non-financial fields change (`description`, `payee`, `notes`), update them and stop.
   There's no ledger effect. The current entry keeps its old description snapshot.
3. Otherwise, post a reversal of `current_entry_id` (kind `reversal`, `entry_date` = **the
   original entry's date**, §15 R2), replace the lines, post a new standard entry, and repoint
   `current_entry_id`.
4. `COMMIT` → deferred consistency check.

### 11.4 Void a posted transaction

Lock and check the version. Post a reversal of the current entry and set `status = 'reversed'`
(terminal). To record it again, create a new transaction.

### 11.5 What the user sees

The transaction list shows `transactions` (posted and pending). An account register shows posted
`journal_lines` for that ledger account, including reversals, so the running balance always
reconciles with the cache. Reports read posted journal lines only.

---

## 12. Balances and reconciliation

### 12.1 Balance sources

| Need | Source |
|------|--------|
| Current balance of an account | `account_balances.native_balance` (KES or the account's currency) |
| Balance as of date D | `SELECT sum(l.amount) FROM journal_lines l JOIN journal_entries e ON e.id = l.journal_entry_id WHERE l.ledger_account_id = $1 AND e.status = 'posted' AND e.entry_date <= $2` |
| Balance of a group (e.g. all savings) | Sum of descendant accounts (recursive CTE over `parent_id`), not cached |
| Value in KES now | `native_balance × latest rate` (KES accounts: as is) |
| Value in KES on date D | `native balance as of D × rate for D` |

At personal scale (thousands of lines a year) the as-of query is fast with the
`(ledger_account_id, journal_entry_id)` index. If reports ever need it, daily balance snapshots can
be added later without changing the ledger.

### 12.2 Why the cache can't drift

Only the posting trigger writes `account_balances`, and it runs in the same DB transaction as the
lines it sums (FI-13). Posted lines can never change, so nothing can make a cached sum stale. The
remaining risks are a bug in the trigger itself or manual SQL, and §12.4 catches both.

### 12.3 Dashboard and report figures (base currency)

- **Net worth** = Σ current KES value of all active and archived asset and liability ledger
  accounts. Liabilities are already negative (FI-6). Each account is counted once (FI-4).
- **Liquid balance** = Σ current KES value of financial accounts with `is_liquid`. Receivables are
  excluded (FI-5).
- **Available spending** = liquid balance − Σ over liquid accounts of min(Σ reservations on that
  account, max(balance, 0)) − upcoming outflows due by the end of the current month, with each
  item deducted once. An upcoming occurrence is deducted only by its net outflow from liquid
  accounts (a scheduled transfer between two liquid accounts deducts nothing). A scheduled goal
  contribution deducts only the part above that goal's capped reservation on the source account. Reservations on non-liquid accounts (a savings account, an MMF the user
  left non-liquid) are **not** subtracted, because that money was never in the liquid balance.
  A bill already recorded as a transaction is no longer "upcoming", so it isn't deducted again.
- **Monthly income** = −Σ `base_amount` of posted lines on income accounts *outside* the
  `group_gains` subtree, for entries dated in the month. **Monthly expenses** = Σ `base_amount` on
  expense accounts, excluding 5980 *Reconciliation adjustments*, which is reported on its own line. Transfers never touch these accounts, so they're excluded automatically (FI-3).
- **By category**: group the same lines by `journal_lines.category_id`.

### 12.4 Reconciliation

1. **Cache vs ledger (internal).** This query must return no rows:

   ```sql
   SELECT b.ledger_account_id
     FROM account_balances b
     LEFT JOIN (SELECT l.ledger_account_id, sum(l.amount) AS native, sum(l.base_amount) AS base, count(*) AS n
                  FROM journal_lines l JOIN journal_entries e ON e.id = l.journal_entry_id
                 WHERE e.status = 'posted' GROUP BY 1) s USING (ledger_account_id)
    WHERE b.base_balance <> coalesce(s.base, 0)
       OR b.posted_line_count <> coalesce(s.n, 0)
       OR (b.native_balance IS NOT NULL AND b.native_balance <> coalesce(s.native, 0));
   ```

   It runs after every operation in the integration tests (ROADMAP acceptance criterion) and later
   as a scheduled worker job that alerts on drift. `rebuild_account_balances(user_id)` (SQL
   function) recomputes the cache under row locks for repair. Its use is audited.
2. **Global invariants**, also tested: every posted entry balances, and Σ `base_amount` of all
   posted lines per user = 0.
3. **Against reality (external).** The user enters a statement balance for an account and date. The
   service records an `account_reconciliations` row with the ledger balance as of that date. If
   there's a difference, the user either finds the missing transactions or accepts an `adjustment`
   transaction (account leg ± difference, system leg on 5980 *Reconciliation adjustments*), linked
   from the reconciliation row.

---

## 13. Future capabilities (foundation only)

None of these tables is created in Phase 2. Each attaches to the core without changing it.

| Capability | Tables (outline) | Ledger interaction |
|------------|------------------|--------------------|
| **Savings goals** (Phase 5) | `savings_goals` (target_amount, currency, target_date, status, priority); `goal_allocations` (goal → financial account, reserved amount: a *virtual* reservation); `goal_contributions` (goal → transaction: a *real* movement) | Reservations create no ledger lines; they're earmarks against an account's balance. Real contributions and withdrawals are ordinary transfers that adjust the goal's allocation in the same DB transaction. **Progress = Σ allocations** (contributions are not added again; FI-4) |
| **Investments** (Phase 5) | `instruments` (symbol, name, class: mmf/stock/etf/crypto/fixed_deposit/custom, currency); `investment_holdings` (financial account × instrument, units `numeric(28,10)`); `investment_valuations` (holding, valued_on, unit_price `numeric`, market_value minor units, source, journal_entry_id) | Buying is a transfer into the investment account (cost). A valuation change posts a `valuation` entry: investment account vs 4920 *Valuation gains/losses* (§15 R4). Dividends and interest are income. Realized gains on a sale are computed from the holding's cost basis; whether they get their own account (e.g. 4910) is decided with the Phase 5 design |
| **Debts and receivables** (Phase 6) | `counterparties` (name, kind person/organisation, contact); `debt_terms` (financial_account_id PK, counterparty, principal, interest rate `numeric`, schedule, due dates) | The debt *is* a financial account of kind `loan` (liability) or `receivable` (asset), so borrowing, lending and repaying are transfers (§9 E, G). Interest is an income or expense leg |
| **Assets** (Phase 5) | `asset_details` (financial_account_id PK, asset kind property/vehicle/other, acquisition info) | Kinds `property`, `vehicle`, `other_asset`. Purchase is a transfer; value changes are `valuation` entries |
| **Budgets** (Phase 6) | `budgets` (name, period weekly/monthly, currency KES); `budget_periods` (start, end); `budget_lines` (category or overall, amount) | Actuals = posted journal lines by `category_id` in the period (confirmed transactions only) |
| **Recurring** (Phase 6) | `recurring_rules` (template legs, frequency, interval, next_due, end); `recurring_occurrences` (rule, due_date, expected amount, status pending/confirmed/skipped, transaction_id) | An occurrence is **not** a transaction (FI-7). Confirming it creates and posts a transaction (§11.1) and links it |
| **Reports and net worth history** (Phase 6) | Optional `balance_snapshots` (account, date, native, base) for speed | Always derived from posted lines plus rates; never a source of truth |
| **Multi-currency improvements** (Phase 6) | Rate provider job writes `exchange_rates` | Optional `fx_revaluation` entries (§15 R1) |
| **Receipts** (A13) | Now fully designed in §5.16 | None |
| **Auth** (A16) | Now fully designed in §5.15 | None |
| **Sync** (Phase 7) | Change feed or cursor table; client-generated UUIDs accepted for new records; tombstones via status columns and `deleted_at` | Server re-derives every ledger effect itself (A12) |

---

## 14. Design decisions and rationale

**All proposed. They need owner approval, after which they're recorded in DECISIONS.md as D-entries.**

| ID | Decision | Rationale |
|----|----------|-----------|
| E1 | Financial accounts and ledger accounts are separate tables, linked 1:1 | Different concepts (real-world container vs accounting bucket). Keeps user-facing attributes out of the ledger, and lets loans, receivables and assets reuse the same posting model |
| E2 | Categories are separate from the chart and map N:1 onto income/expense ledger accounts. Journal lines store a `category_id` snapshot | Users reorganise categories freely without rewriting accounting history; budgets and category reports come straight from the immutable ledger |
| E3 | Signed, debit-positive `bigint` amounts. Each line has original `amount`/`currency` and a balancing `base_amount` in KES | Balancing is `SUM = 0`, balances are plain sums, and FI-1 and FI-15 are met on every line |
| E4 | Journal entries are born `draft` and posted by a single checked `draft → posted` transition. Posted entries and lines are immutable, enforced by triggers | Gives a clear posting state, one enforcement point and no reliance on application discipline (A9) |
| E5 | The balance check runs immediately at posting. Cross-table transaction ↔ journal consistency uses deferred constraint triggers at `COMMIT` | Immediate checks give precise errors. Deferral is used only where multi-statement order genuinely varies |
| E6 | `account_balances` is maintained by the posting trigger only, with additive updates in account-ID order | FI-13 is guaranteed by construction; concurrent postings serialize per account without deadlocks |
| E7 | Ownership is enforced by composite `(user_id, id)` foreign keys, which also enforce type and currency agreement | The database itself prevents cross-user and wrong-type references (A18 stays extensible to many users) |
| E8 | User-facing `transactions`/`transaction_lines` are mutable; edits post reversal + new entry; `current_entry_id` points at the live entry | Users can correct mistakes while the ledger keeps a complete, immutable history |
| E9 | Reversals mirror the original exactly, at most one per entry, never a reversal of a reversal, dated at the original entry date | Exact, auditable undo; reports for the original period show corrected figures (§15 R2) |
| E10 | A transfer fee is an expense leg inside the same transfer transaction | One real-world event is one atomic record and one reversal; the fee is still a separate expense line (FI-3, SRD TXN) (§15 R3) |
| E11 | FX: rate = KES per major unit, `numeric(24,12)`, half-even rounding with `math/big`, residual to the largest line. Spot (historical) valuation. Implied rates for cross-currency transfers. Currency differences computed for reports rather than posted | Exact and deterministic. Transfers stay free of P&L. Matches A8 (current values use the latest rate) (§15 R1, R8) |
| E12 | Base currency is fixed to KES by `CHECK` constraints | A8. Making it configurable later is a deliberate migration |
| E13 | Debts, receivables, property and vehicles are financial accounts of liability/asset kinds, with extension tables for terms and details | Borrowing, lending and repaying are ordinary transfers. FI-5 and FI-6 hold without special cases |
| E14 | Investment valuations are posted as `valuation` entries against a gains account (Phase 5) | Net worth stays a pure ledger sum; gains are reported separately from operating income (§15 R4) |
| E15 | Idempotency keys are stored in the same DB transaction as the write, with a request hash | Retries are safe; concurrent duplicates serialize on the key row |
| E16 | PostgreSQL enums for closed accounting vocabularies; `text` + `CHECK` for growing product taxonomies | Typed Go constants from sqlc where values are stable; cheap evolution elsewhere |
| E17 | Trigger errors use SQLSTATE class `MN` | Go maps them to stable API error codes (D8) |
| E18 | A minimal `users` table now. The default chart and categories are created by the Go user service in the same DB transaction | Ownership from day one; defaults are code, so they're testable and versionable (§15 R5) |
| E19 | Financial rows are never hard-deleted. Accounts and categories are archived; pending transactions are discarded | FI-11, ACC archival requirement |
| E20 | Archiving an account requires a zero balance and no active children | Prevents money disappearing from views while it still counts in net worth (§15 R6) |
| E21 | Duplicate imports are blocked by `UNIQUE (user_id, source, external_ref)` | FI-9 (M-Pesa receipt codes are unique) |
| E22 | Optimistic concurrency via a trigger-maintained `version` on mutable tables | FI-10 and offline sync (A12): stale writes are rejected, never merged silently |
| E23 | `READ COMMITTED` + explicit row locks; no `SERIALIZABLE` | Sufficient given the additive balance updates and locking order; avoids retry complexity |
| E24 | Auth: argon2id password hashes; sessions as refresh-token families with rotation and reuse detection (reuse revokes the session); 15-minute signed access tokens carrying `sid`, checked against the session on every request | A16 and SEC: revocation is immediate, a stolen refresh token is detected on first reuse, and no token is stored in plaintext (§5.15) |
| E25 | Receipts: metadata in `receipts`, bytes in `receipt_contents` (BYTEA), integrity-checked by trigger, soft-deleted | A13: one table to replace when moving to object storage; listing never reads blobs; deletions are visible to sync (§5.16) |
| E26 | Pending transactions are only imports and assistant drafts. Recurring items stay in `recurring_occurrences` until confirmed. The journal has no `assistant` actor | A10/FI-7 ("not a transaction until confirmed") and A17 (the assistant never posts) hold by construction |

Relation to approved decisions: consistent with A6, A7, A8, A9, A10, A12, A13, A18, D6, D7, D8,
D13 and D16. Nothing approved is changed. ERD §2's "append-only" wording for journal entries is
refined by E4 (§15 R9). The ARCHITECTURE proposal that `internal/ledger` is the only module that
writes journal tables is assumed, and the DB enforces the ledger rules regardless.

---

## 15. Issues for review

These are the points where a reasonable accountant could choose differently. Each has a
recommendation; please confirm or redirect.

| # | Issue | Options | Recommendation |
|---|-------|---------|----------------|
| R1 | **Currency gains/losses.** With spot valuation, a foreign account's KES base balance drifts from its current value (§10.6) | (a) Compute the difference in reports, post nothing. (b) Post `fx_revaluation` entries periodically or on demand to 4930 | (a) for Phase 2; revisit (b) in Phase 6. Net worth is correct either way |
| R2 | **Reversal date for edits.** Date reversals at the original entry date (corrected figures appear in the original month), or at the edit date (past months frozen, correction shows in the current month) | Original date / edit date / user choice | Original date. There are no closed periods in a personal system; `posted_at` keeps the audit chronology. Add period locks later if wanted |
| R3 | **Transfer fees.** The SRD says a fee is "recorded as a separate expense" | (a) Expense leg in the same transaction (E10). (b) A separate linked expense transaction | (a). It's still a distinct expense line and category, and it's atomic with the transfer |
| R4 | **Investment and asset valuations** | (a) Post `valuation` entries (E14). (b) Keep valuations outside the ledger and add them at report time | (a). Net worth stays a ledger sum, and gains get their own report line |
| R5 | **Who is the user before auth?** Financial endpoints need an authenticated `user_id` | (a) A bootstrap command creates the single owner; the API uses a configured owner ID in development only. (b) Build auth (§5.15) before any financial endpoint | **(b)** (revised). The auth schema is now in this design, so no temporary owner-ID shortcut is needed. Database and service tests create users directly and need no auth |
| R6 | **Archiving with a non-zero balance** | Require zero (E20) / allow and keep counting it | Require zero; an `adjustment` or transfer settles it first |
| R7 | **Reconciliation differences** go to one expense account (5980) that can go negative | One expense account / separate income + expense accounts / equity | One expense account, shown as "Unreconciled differences" |
| R8 | **Cross-currency transfer spread.** The implied rate means no FX loss is booked against the reference rate (§10.4) | Implied rate (no P&L) / reference rate + book the spread as an FX loss | Implied rate. Keeps FI-3 strict; explicit fees are still expenses |
| R9 | **Convention change.** ERD §2 said journal entries are "append-only, no UPDATE". E4 needs one `UPDATE` (`draft → posted`) | Accept the refinement / insert-only design with deferred FKs (more obscure) | Accept: posted rows remain fully immutable |
| R10 | **MMF classification.** Savings or investment group, liquid or not | Fixed / user's choice | User's choice per account; defaults to investments and non-liquid. Either way it's counted once |
| R12 | **Account deletion.** Apple App Store guideline 5.1.1(v) requires in-app account deletion, but financial rows are never hard-deleted (FI-11, E19) | (a) Deletion erases the whole user: every row, ledger included, after an export and a grace period; the single-user ledger has no other stakeholder. (b) Anonymise and disable only. (c) Defer until App Store submission | (c) now, leaning (a): FI-11 protects history *within* a live account, not data the owner has chosen to erase. Needs a decision before App Store submission |
| R13 | **Refresh-token reuse grace.** A client that loses the response to a refresh retries with the old token, which looks like theft | (a) Strict: any reuse revokes the session. (b) Within 30 s of rotation, from the same device, the old token returns the *same* successor instead of revoking | (b). It prevents spurious logouts on mobile networks; reuse outside the window, or from another device, still revokes |
| R11 | **Entry numbering.** `entry_no` is an identity column with possible gaps after rollbacks | Gaps allowed / gapless per-user counter (adds a hot row lock) | Gaps allowed; gapless numbering isn't a legal requirement here |

---

## 16. Migration implementation order

Each migration is one reviewed increment with a working down migration, passes
`TestMigrationsRoundTrip`, and ships with constraint-level integration tests. Numbers continue from
`000001_init`. Seeding of per-user defaults happens in Go (§5.3), not in migrations.

| # | Migration | Contents | Constraint tests (examples) |
|---|-----------|----------|-----------------------------|
| 000002 | `create_enums_currencies_rates` | All enums (§4); `currencies` + seed; `exchange_rates` + append-only trigger | Bad code rejected; `minor_units` immutable; rate ≤ 0 rejected; rate rows can't be updated |
| 000003 | `create_users` | `users` | Base currency ≠ KES rejected; duplicate email rejected |
| 000004 | `create_ledger_accounts` | `ledger_accounts`, `account_balances`, hierarchy/immutability/placeholder triggers, balance-row trigger, `version` trigger function | Parent of a different type rejected; cycle rejected; currency rule; balance row created; type immutable |
| 000005 | `create_financial_accounts_categories` | `financial_accounts` (with status cascade), `categories` (depth trigger) | Currency mismatch with ledger account rejected; liability kind on an asset ledger rejected; cross-user FK rejected; third category level rejected |
| 000006 | `create_journal` | `journal_entries`, `journal_lines`, the guard, posting, reversal and balance-cache triggers | Unbalanced entry rejected; single-line entry rejected; posted line update/delete/insert rejected; posted entry delete rejected; placeholder and archived accounts rejected; double reversal rejected; reversal mismatch rejected; cache equals ledger after posting |
| 000007 | `create_transactions` | `transactions`, `transaction_lines`, FK `journal_entries.transaction_id`, deferred consistency triggers, delete/terminal guards | Posted transaction without entry rejected at commit; lines diverging from entry rejected; reversed entry with `posted` status rejected; transfer with an income leg rejected; duplicate `external_ref` rejected |
| 000008 | `create_archival_rules` | Archive triggers on ledger accounts and financial accounts (needs balances and journal) | Archive with balance rejected; posting to an archived account rejected |
| 000009 | `create_idempotency_audit` | `idempotency_keys`, `audit_events` (append-only) | Audit rows immutable; key PK per user |
| 000010 | `create_account_reconciliations` | `account_reconciliations` | `difference` computed; append-only |
| 000011 | `create_auth` | `user_credentials`, `user_identities`, `devices`, `sessions`, `refresh_tokens` (§5.15) | Non-argon2id hash rejected; duplicate provider subject rejected; session on another user's device rejected; `used_at` without `replaced_by_id` rejected |
| 000012 | `create_receipts` | `receipts`, `receipt_contents`, integrity trigger (§5.16) | Disallowed MIME type rejected; over-size rejected; content whose hash or size differs from the metadata rejected; receipt on another user's transaction rejected |

After the migrations come, in order: sqlc queries in `internal/store`; the `ledger` service (the
only writer of journal tables); `accounts`, `categories` and `transactions` services with
service-level tests for every example in §9 and §10; the reconciliation query from §12.4 as a test
helper run after every integration test step; then the `/api/v1` endpoints and OpenAPI.

---

## 17. Revision log

### Revision 2 (2026-12-24): corrections from the design review

No repository record of the owner's review findings existed, so the design was re-reviewed
independently. These corrections are applied above; each is part of what is being approved.

| # | Problem in revision 1 | Correction | Where |
|---|-----------------------|------------|-------|
| C1 | `exchange_rate_id` was a plain FK: a line could cite another user's manual rate, or a rate for a different currency or with a different value than the one applied | Composite FK `(exchange_rate_id, currency, fx_rate)` → `exchange_rates (id, currency, rate)` plus an ownership trigger (provider rate or the same user's manual rate) | §5.2, §5.8, §5.11 |
| C2 | Archiving required a zero balance for every ledger account. Income and expense balances are cumulative and almost never zero, so P&L accounts could never be archived | The zero-balance rule applies to asset and liability accounts only. P&L accounts need no active children and no active mapped category | §7.7 |
| C3 | Archived accounts rejected all lines, so editing or voiding an old transaction on an archived P&L account was impossible | Reversal lines may hit archived income, expense or equity accounts. Archived balance-sheet accounts still reject everything (they must stay at zero) | §5.8, §7.3, §7.7 |
| C4 | Reversal check "belongs to the same transaction" fails for entries with no transaction (`NULL = NULL`), so valuation entries couldn't be reversed | Compare with `IS NOT DISTINCT FROM` | §7.4 |
| C5 | Duplicate-import key included `source`, so a code entered manually and then imported was not detected (FI-9) | `UNIQUE (user_id, external_ref)` across all sources and statuses; fuzzy matches are service warnings | §5.10 |
| C6 | Available spending subtracted *all* goal reservations, including ones on non-liquid accounts that were never in the liquid balance: a double deduction | Subtract only reservations on liquid accounts, capped per account at its balance; recorded bills are not "upcoming" | §12.3 |
| C7 | The lifecycle let recurring items become `pending` transactions, contradicting A10/FI-7. The journal allowed `actor = 'assistant'`, contradicting A17 | `pending` is for imports and assistant drafts only. Recurring occurrences stay outside `transactions`. No `assistant` actor in the journal; `transaction_source` gains `assistant` | §4, §5.7, §5.13, §11, E26 |
| C8 | No auth schema, yet the API needs auth before any financial endpoint (and R5 proposed a dev-only shortcut) | Auth tables designed (§5.15, E24); R5 changes to "build auth first" | §5.15, §15 R5, §16 |
| C9 | Receipts were only outlined, but are needed in the API work | Receipts designed (§5.16, E25) | §5.16, §16 |
| C10 | `1e15` in the bounds `CHECK` is a `numeric` literal, and the convention claimed sums "can't overflow" | Integer literal; overflow behaviour stated precisely | §2, §5.8 |

Corrections from the financial-business-rules review (full analysis kept by the orchestrator):

| # | Problem | Correction | Where |
|---|---------|------------|-------|
| C11 | **Blocker.** A transfer could carry a negative expense leg, netting to income (breaks FI-3) | Transfer category legs must be positive expenses | §5.10.1 |
| C12 | The consistency check didn't compare `amount`, `exchange_rate_id` or the original-amount fields | Listed explicitly; reversals mirror them too | §7.4, §7.5 |
| C13 | Category and system leg currencies were unconstrained, and only single-currency entries had to net natively | Legs use an account leg's currency; Σ `amount` = 0 per currency unless an `implied` line exists | §5.10.1, §7.2 |
| C14 | Gross-to-net income (PAYE, NSSF, SHIF, withholding tax) couldn't be recorded | Income transactions may carry positive expense (deduction) legs | §5.10.1 |
| C15 | Implied rates were defined only for foreign→KES | KES→foreign and foreign→foreign rules; implied rate rounded to 12 dp and stored | §10.1 |
| C16 | The DB never checked `base_amount` against `amount × fx_rate` | Posting trigger enforces it within the residual tolerance | §7.2 |
| C17 | Categories could map to system accounts (gains, FX, reconciliation) | Category accounts must have no `system_role` | §5.6 |
| C18 | Savings progress double counted contributions and ignored withdrawals | Progress = Σ allocations; contributions and withdrawals move the allocation | §13 |
| C19 | Future-dated posted transactions weren't forbidden (FI-7) | `transaction_date` ≤ the user's today; DB backstop | §5.10.1 |
| C20 | Monthly expenses included reconciliation adjustments | Excluded, reported separately | §12.3 |
| C21 | C6's per-reservation cap could still over-deduct; scheduled transfers counted as outflows | Cap the sum per account; deduct net liquid outflows only | §12.3 |
| C22 | The original foreign amount lived only on mutable transaction lines and was lost on edit (FI-15) | Copied to `journal_lines` | §5.8 |
| C23 | Generic bank references could collide; a discarded import blocked re-import forever | `external_ref_scope` in the unique key; `discarded → pending` restore | §5.10, §11 |
| C24 | Reference rates had no date check; a residual could zero or flip a line; multiple opening balances per account | Rate within 7 days on or before the entry date; such residuals refused; one opening balance per account | §5.2, §10.1, §5.10.1 |

Not adopted as schema changes (service behaviour or later design): reconciliations made stale by a
backdated edit are flagged on read; confirmations post with `actor = 'user'` (already implied by
E26); realized-gain accounting is left to the Phase 5 design.

Corrections from the API contract review:

| # | Problem | Correction | Where |
|---|---------|------------|-------|
| C25 | `users.email` was required, which breaks Sign in with Apple without a shared email; `display_name` was required; no `email_verified_at`; no `version` for profile edits | Email nullable (unique when present); `display_name` defaults to empty; `email_verified_at` and `version` added | §5.3 |
| C26 | Devices had no stable per-install identity, so every sign-in would create a new device | `installation_id`, unique per user | §5.15 |
| C27 | Nothing said whether a transaction's `type` may change | Immutable once posted; change = void + new | §5.10 |
| C28 | Mixed-currency income and expense transactions made validation and reports ambiguous | Only transfers mix currencies | §5.10.1 |

Not changed, but still open for the owner: R1–R13 in §15 (R5's recommendation changed; R12 and R13
are new).
