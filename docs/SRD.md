# Software Requirements Document: Moneta

Condensed from the master project brief. Requirement IDs are cited in code, tests and reviews.

## 1. Scope

A single-user personal finance system with a centralised, accurate view of accounts, income,
expenses, savings, investments, debts, assets, liabilities, budgets, recurring activity and goals.
It covers an iPhone app first, then Mac and web, all on one backend API. It is not multi-tenant
SaaS initially, but the architecture stays extensible. The base currency is **KES**.

## 2. Financial integrity (non-negotiable)

| ID | Requirement |
|----|-------------|
| FI-1 | Never use floating point for money. Amounts are integer minor units; exchange rates are exact decimals |
| FI-2 | Every journal entry balances: total debits = total credits in base currency |
| FI-3 | Transfers are neither income nor expense |
| FI-4 | No asset is counted twice (e.g. an MMF appearing in both savings and investments) |
| FI-5 | Money lent is a receivable asset, not available cash |
| FI-6 | Outstanding debts reduce net worth |
| FI-7 | Scheduled or recurring items are not transactions until the user confirms them |
| FI-8 | Imported transactions are reviewed before official records change |
| FI-9 | Potential duplicate imports are detected |
| FI-10 | Conflicting financial records are never silently overwritten |
| FI-11 | Transaction and ledger history is preserved |
| FI-12 | Posted entries are reversed, never deleted |
| FI-13 | Balance caches stay consistent with the ledger and are updated in the same DB transaction |
| FI-14 | Database transactions protect every multi-row financial change |
| FI-15 | Foreign-currency transactions keep the original currency, amount and rate snapshot |

## 3. Functional requirements

**Accounts (ACC).** Types: M-Pesa, bank, other mobile money, cash, savings, MMF, investment,
custom. Fields: name, type, institution, currency, opening balance, current balance, status,
created date, description. Operations: create, edit, archive (history retained), view balances
and history, transfer between own accounts, filter by account.

**Transactions (TXN).** Income sources: salary, freelance, business, gifts, allowances, interest,
investment income, custom. Expense categories: food, transport, housing, bills, subscriptions,
entertainment, shopping, healthcare, custom. Fields: id, type, amount, currency, account,
category, date, description, notes, receipt, timestamps. Operations: record, edit, reverse,
search and filter, split across categories, attach receipts, backdate.
Transfers move money from a source account to a destination account, with any fee recorded
as a separate expense.

**Ledger (LED).** Double-entry journal entries and ledger lines are the authoritative record.
Cached balances are derived from them. The ledger supports reversals, auditability and
reconciliation.

**Savings (SAV).** Multiple goals with target, current amount, date, currency, progress and
status. Operations: contribute, withdraw with a reason, recurring schedules, interest, pause,
edit, archive. Contributions must match real movements. Reservations (virtual) are distinct
from money moved to a separate account (real).

**Investments (INV).** MMF, stocks, ETFs, crypto, fixed deposits, custom. Tracks contributions,
units, purchase price, valuation history (manual at first), P&L and return %.

**Debts, assets and liabilities (DAL).** Borrowed: creditor, principal, outstanding amount,
interest, schedule, due dates, repayments. Lent: borrower, amount, dates, repaid, outstanding
receivable. Assets also include property and vehicles. Net worth = assets − liabilities.

**Budgets (BUD).** Monthly and weekly budgets, by category or overall, varying per month. Shows
plan vs actual, remaining amount, warnings and history. Budgets use confirmed transactions only.

**Dashboard (DSH).** Assets, liabilities, net worth, liquid balance, available spending, monthly
income and expenses, savings, investments, upcoming bills, recent transactions, budget and goal
progress, charts.
Available spending = liquid balances − reserved savings − upcoming bills, with nothing
deducted twice.

**Multi-currency (CUR).** KES base; USD, EUR and others. Daily automatic rates plus manual
refresh and override. Rate history records source and timestamp. Historical reports use the
historical rate; current net worth uses the latest rate.

**Recurring (REC).** Covers expenses, income, contributions, bills, subscriptions and renewals.
Generates pending occurrences and reminders, and records a transaction only after the user
confirms (FI-7).

**Reports (RPT).** Daily, weekly, monthly, yearly and custom ranges. Trends, category breakdowns,
comparisons, savings rate, net worth history, investment and budget performance, PDF export.
All reports are computed from authoritative records.

**Calendar and goals (CAL).** Shows bills, recurring items, renewals, expected income,
contributions, repayments and deadlines. Includes general goals, with an emergency fund that
defaults to 6 months of essential expenses (configurable).

**Assistant (AI).** Answers questions, detects anomalies and patterns, and forecasts with
historical and conservative scenarios, labelled as estimates. It may only *propose* changes and
needs user approval to apply any. It never moves money.

**Notifications (NOT).** In-app (history, read/unread), APNs push and selected email. Covers bills,
renewals, budget warnings, milestones, summaries and new-device logins. Preferences include
whether amounts appear in notifications.

**Offline and sync (SYN).** The iPhone app works offline on GRDB/SQLite. Incremental sync uses
cursors, versions, idempotency keys, change tracking, tombstones, retries and conflict detection.
Financial conflicts are resolved by the user. The server validates everything it receives.

**Receipts (RCP).** Stored in PostgreSQL BYTEA with metadata (name, MIME type, size, hash,
transaction, owner, created). Size and MIME limits, private access only, and a storage
abstraction so files can move to object storage later.

## 4. Non-functional requirements

**Security (SEC).** HTTPS; email/password, Apple and Google sign-in; Face ID locally; strong
password hashing; encryption at rest; Keychain storage; short-lived access tokens with rotating
refresh tokens; server-side sessions with revocation, device management and remote logout;
rate limiting; strict authorization; audit logs; secret management; new-device alerts; balances
hidden behind Face ID.

**Backups (BAK).** Scheduled backups, multiple versions, WAL-based point-in-time recovery,
off-server copies, manual backups, documented restore, verification and periodic restore tests.
Receipts are included because they live in the DB.

**Observability (OBS).** Structured logs, metrics, tracing where useful, error tracking, job, DB
and sync monitoring, health checks and alerts, all kept proportionate.

**Deployment (DEP).** DigitalOcean Droplet, Docker Compose (api, worker, PostgreSQL), Nginx,
Cloudflare. PostgreSQL is never public. Development, staging and production are isolated. CI/CD
covers test, lint, build, image, staging deploy, smoke test, approved production deploy, health
verification and rollback. Costs stay low.

## 5. Phases

Acceptance criteria and live status are in [ROADMAP.md](ROADMAP.md) and
[IMPLEMENTATION-STATUS.md](IMPLEMENTATION-STATUS.md).

1. **Backend Foundation:** repo, Go backend, PostgreSQL, Compose, migrations, config, logging, health, tests.
2. **Financial Database and Ledger** (core financial engine): accounts, categories, transactions, ledger, transfers, balances, integrity tests.
3. **iPhone foundation:** SwiftUI project, navigation, design system, GRDB, API client, auth, basic screens.
4. **Dashboard and transactions:** dashboard, recording, history, search, offline recording.
5. **Savings, investments and net worth.**
6. **Advanced:** budgets, recurring, debts, reports, calendar, multi-currency.
7. **Hardening:** sync and conflicts, notifications, backups, monitoring, production deploy, security.
8. **Assistant and extended platforms:** insights, forecasting, NL queries, Mac, web, integrations.
