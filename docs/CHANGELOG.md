# Changelog

Significant changes to Moneta, newest first. Format loosely follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Record changes to decisions
([DECISIONS.md](DECISIONS.md)), schema, API contract and phase status here.

## [Unreleased]

### App-wide UI polish; full-screen transaction forms (2026-12-29, D44)
- Design system: `Typography` roles (screen/section titles, labels, row/figure/hero amounts with
  tabular digits), `SecondaryButtonStyle`, `PressableStyle`, animated `AmountText` (numeric roll,
  off with Reduce Motion; optional `tint`), `EmptyStateView` `.featured` style (`.standard` kept
  for Activity), `MonthSummaryCard` and `MonthHeader` shared by Home and Cashflow, `SubmitBar`
  success state. Same palette; no new colours.
- Income/Expense/Transfer open full screen on the tab's stack (back arrow, tab bar hidden, no
  drag-to-dismiss). Home: account rows with type, bills with status badges. Wealth: gradient net
  worth card (assets, liabilities, invested) and an allocation bar by investment type. Recurring
  edit uses the compact category field + sheet. Account detail header card. ActivityView.swift
  untouched.

### Login and Register redesign (2026-12-29, D43)
- iOS: shared auth components (`Features/Auth/AuthComponents.swift`): brand mark and glow, labelled
  fields with icons and animated focus/error rings, cross-fading password visibility, live
  "At least 8 characters" requirement (flagged on submit), fixed-height submit button with
  loading → success states, staggered entrance, Reduce Motion fallbacks (fades only). Forgot
  password sheet (information only). Smooth auth → Home transition. `Motion` timing tokens.
- `SessionStore` split (authenticate, then sign in) for a 0.4 s success state; same requests,
  password rules and Keychain token storage. DEBUG-only `-MonetaIsolatedSession` for UI tests.

### Recurring default Paid from account; Home Transfer full width (2026-12-29, D42)
- Schema: migration `000011_recurring_default_account` (nullable `default_account_id` on
  `recurring_expenses`, FK to the user's everyday accounts). API 0.7.0: `default_account_id` on
  recurring create/PATCH/responses and on recurring payments. No ledger or posting change.
- iOS: Paid from is shown and required in both One-off and Recurring modes of Add Expense; saved as
  the schedule's default; shown on the bill card and editable; Mark as paid preselects it and allows
  another account for that payment. Home: Transfer spans the Income | Expense row's full width.

### Navigation: Home → Cashflow → Activity → Wealth; Paid from (2026-12-29, D41)
- iOS: tabs Home, Cashflow, Activity, Wealth. Accounts moved inside Home (My Accounts → See all →
  Accounts management, pushed on Home's stack). New Cashflow tab: + Income / + Expense (existing
  form), monthly money in/out/net, spending by category, recurring-expense status and management.
  Home: Income | Expense side by side, Transfer below; the spending chart moved to Cashflow.
  Wealth: investments grouped by type; Savings and Debts & receivables labelled "Not tracked yet";
  Assets & liabilities with net worth. Activity unchanged.
- Expense and Mark-as-paid: the "Paid from" account is no longer silently preselected when the
  user has several accounts. No API, schema or accounting changes.

### Colour system and Home header (2026-12-27)
- iOS: notifications and profile only on Home, side by side (bell with a subtle unread dot,
  then a circular avatar with the user's first initial). Central colour tokens in `Theme`
  (accent/accentSoft, background/surface/fill/separator, text levels, muted income/expense/
  transfer, pending/paid/overdue/disabled); investments use the brand teal; status badges use
  the status colours; shared radius tokens replace literal values; full-width actions use the
  primary button style.

### Four primary screens (2026-12-27)
- iOS: tabs Home, Activity, Accounts, Wealth. Shared design tokens (`DesignSystem/Layout.swift`:
  spacing scale, radii, `PrimaryHeader` with notifications above profile on every tab,
  `SectionHeader`, `RowGroup`, `PrimaryScroll`). Home: available to spend, net worth, quick
  actions, accounts, this month, 5 recent, upcoming bills (→ Recurring Expenses). Activity:
  search, All/Income/Expenses/Transfers, filter sheet (dates, account, category); no recurring
  entry point. Accounts grouped by type with Add account. Wealth: net worth breakdown and
  investments (replaces the Invest tab). No API or schema changes.
- Gaps: budgets, savings goals, debts/receivables and other assets don't exist in the backend.

### Navigation, profile and notifications (2026-12-27)
- iOS: four tabs (Home, Accounts, Invest, Activity); Home's top-right "+" replaced by a
  notifications bell above a profile button. Profile screen (avatar, name, email, Edit Profile,
  Change Password, plus the existing settings). Edit Profile saves name and time zone via
  `PATCH /me`. Notifications panel lists reminders delivered on the device, with read/unread.
- Gaps (no backend changes made): no password-change endpoint (the screen validates but can't
  submit), no email change/verification, no server-side notifications.
- New `MonetaUITests` target (real-tap UI tests for navigation and recurring expenses).

### Add Expense: One-off / Recurring (2026-12-26, decision D40)
- iOS: the Add Expense screen (Home → Expense) has a One-off / Recurring selector; Recurring
  creates a monthly schedule with due day and 7-/3-day reminder choices, posting nothing. The
  Recurring screen's Add opens the same screen; the extra Home shortcut was removed.
- Migration 000010 and API v0.6.0: `reminder_days` on recurring expenses (create, edit, upcoming).

### Recurring expenses: removal and reminders (2026-12-26, decisions D38–D39)
- Migration 000009: soft removal (`removed`, unpaid → `cancelled`), per-expense `reminders_enabled`.
- API v0.5.0: `POST /recurring-expenses/{id}/remove`, `GET /recurring-payments/upcoming`.
- iOS: local payment reminders 7 and 3 days before due dates (reconciled on launch, foreground
  and after changes; cancelled when paid); minimal Recurring Expenses screen; detail screen with
  mark as paid, reminders, history, edit, pause and remove.

### Recurring expenses (2026-12-26, decisions D34–D37)
- Migration 000008: `recurring_expenses` and per-month `recurring_payments` (unique per month,
  snapshots, guards). No ledger changes.
- API v0.4.0: `/api/v1/recurring-expenses` (list, create, get, edit, pause, resume) and
  `/api/v1/recurring-payments` (month overview with totals; mark as paid → one expense through the
  ledger, idempotent, `409 already_paid` on a second payment). Server-side generator every 6 h.
- iOS: Recurring section in the Activity tab (month overview, add/edit, detail and history,
  pause/resume, mark as paid); Home "Bills this month" card. The transaction form now uses
  account cards and category chips instead of dropdowns.

### Investments (2026-12-25, decisions D30–D33)
- Migration 000007: investment accounts (`account_class`), `valuation` transactions against a
  per-user "Investment gains and losses" account, append-only `investment_valuations`, DB leg
  rules (income/expense only on everyday accounts; valuations only on investments).
- API v0.3.0: `/api/v1/investments` (overview, create, get, rename, archive/unarchive,
  contributions, withdrawals, valuations); dashboard adds liquid money, available to spend,
  investments, total assets, liabilities and net worth; `/accounts` and `POST /transactions`
  are limited to everyday accounts; valuation gains excluded from monthly income.
- iOS: Invest tab, add-investment flow, investment detail with contribute/withdraw/update value
  and history; dashboard net-worth card.

### MVP (2026-12-25, decisions D20–D29)
- Strategy changed to MVP-first (D20); lean MVP schema extracted from ERD rev 2 (D21–D23).
- Migrations 000002–000006: users/auth/audit, ledger and financial accounts, categories, journal
  (DB-enforced balance, immutability, reversal mirror, balance cache), transactions (commit-time
  transaction↔journal consistency), idempotency keys.
- API v0.2.0-mvp (`backend/api/openapi.yaml`): auth, profile, accounts, categories,
  transactions (create, history, details, correct, reverse), dashboard.
- Server hardening (K7): JSON 405, `Cache-Control: no-store`, 64 KiB body cap, strict JSON.
- Wiring in `internal/app`; `cmd/migrate` reads only database config.
- SwiftUI app in `frontend/Moneta/` (D28: online-only MVP).
- iOS: simplified "Add account" screen (`AddAccountView`): visual M-Pesa / Bank / Cash choice,
  suggested names, account name and current balance only. Same `POST /api/v1/accounts` request;
  the old form is now edit-only. Auth password field no longer triggers the Strong Password cover.

### Design
- Drafted the Phase 2 financial database design in `docs/ERD.md` (§3–§16): chart of accounts,
  financial accounts, categories, double-entry journal with draft→posted posting, DB-enforced
  balance and immutability rules, reversals, transactions, multi-currency, balance cache,
  reconciliation, the future-capability foundation and the migration order. **Proposed,
  awaiting review**; no migrations were written.
- ERD revision 2 (2026-12-24): corrections C1–C28 (ERD §17) from an independent review, a
  financial-business-rules review and an API-contract review. Notable: transfers can no longer
  carry negative fee legs (FI-3), available spending no longer double-deducts reservations,
  recurring items never become pending transactions (A10), the journal has no `assistant` actor
  (A17), exchange-rate references are ownership- and value-checked, and the auth (§5.15) and
  receipt (§5.16) schemas are designed. New decisions E24–E26 and review points R12–R13.
  **Proposed, awaiting approval.**

### Changed
- Renamed code identifiers to Moneta (K1, decision D18, supersedes D15's database name):
  - Go module `personal-finance/backend` → `github.com/l-tting/moneta/backend`; all imports updated.
  - Compose project `finance-dev` → `moneta-dev`; databases `finance`/`finance_test` →
    `moneta`/`moneta_test`; database user `finance` → `moneta`; dev password
    `finance_dev_password` → `moneta_dev_password`.
  - `application_name` `finance-api`/`finance-test`/`finance-e2e` →
    `moneta-api`/`moneta-test`/`moneta-e2e`.
  - OpenAPI title `Personal Finance API` → `Moneta API` (spec version unchanged; no contract change).
  - Existing dev setups need a fresh database; see DEVELOPMENT-GUIDE → Migrations.
- Planned iOS app directory renamed `frontend/FinanceApp/` → `frontend/Moneta/` (D19, amends A1).
  Documentation only: no Xcode project existed yet.

### Fixed
- `backend/configs/.env.example` now links to `docs/DEVELOPMENT-GUIDE.md` instead of the removed
  `docs/DEVELOPMENT.md` (K2).

### Documentation
- Restructured project documentation (not yet committed):
  - Added `CLAUDE.md`, `docs/ARCHITECTURE.md`, `docs/DECISIONS.md`, `docs/ROADMAP.md`,
    `docs/IMPLEMENTATION-STATUS.md` and this changelog.
  - Renamed `docs/DEVELOPMENT.md` to `docs/DEVELOPMENT-GUIDE.md`.
  - Moved the decision table (D1–D15) from `SDD.md` to `DECISIONS.md`, added the brief's
    foundational decisions (A1–A19), and recorded two existing but unlisted decisions (D16
    `internal/platform` layout, D17 Go ≥ 1.25).
  - Moved the system overview from `SDD.md` to `ARCHITECTURE.md`.
  - Adopted the project name **Moneta** and the phase names "Backend Foundation" (Phase 1) and
    "Financial Database and Ledger" (Phase 2). The eight-phase plan is unchanged.
  - Marked Phase 1 complete and Phase 2 in progress (ERD design).
  - Added Phase 2 open design questions to `ERD.md`.

## [0.1.0] - 2026-12-17: Phase 1 Backend Foundation

Commit `71bcf22`.

### Added
- Monorepo layout: `backend/` (Go module), `frontend/` (placeholder), `docs/`.
- Environment-based configuration with startup validation.
- Structured logging with `log/slog`.
- PostgreSQL 18 connectivity through a pgx pool (UTC sessions, fail-fast ping).
- Embedded golang-migrate migrations and the `cmd/migrate` CLI. Migration `000001_init` adds the
  `set_updated_at()` trigger function.
- HTTP server with request IDs, access logging, panic recovery, a JSON error envelope, timeouts and
  graceful shutdown.
- `/healthz` (liveness) and `/readyz` (database readiness).
- Docker Compose dev database (`127.0.0.1:15432`) with a separate `finance_test` database.
- Makefile developer workflow; sqlc configuration (not yet exercised).
- OpenAPI spec v0.1.0 covering the ops endpoints and the error envelope.
- Unit, integration and end-to-end tests.
- SRD, SDD, ERD and development guide.
