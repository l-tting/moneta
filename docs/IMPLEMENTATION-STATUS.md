# Implementation Status

The authoritative record of what actually exists in the repository. Update it after every
meaningful piece of work. Claims here must be backed by code and by a verification run.

**Last verified:** 2026-12-17, against commit `71bcf22` plus the uncommitted documentation
restructure and the K1 Moneta rename / K2 link fix.

Legend: ✅ Implemented and verified · 🟡 Partial · ⚪ Planned / not started · ❔ Present but unverified

---

## Current position

| | |
|---|---|
| **Strategy** | **MVP-first** (D20, owner directive 2026-12-25). Plan: [MVP-PLAN.md](MVP-PLAN.md) |
| **Current task** | Owner review of the D41 navigation (Home → Cashflow → Activity → Wealth, Paid from) on the simulator/iPhone, then review and commit; physical-device run still pending |
| **Task status** | 🟡 MVP criteria 1–11 verified 2026-12-25 (backend + iOS tests pass against the live API); criterion 12 (physical iPhone) pending |
| **Blocked on** | Nothing. ERD rev 2 is reference material only (D21), so its approval is no longer a gate |

### Contracts in place (2026-12-25)

| Item | Status | Evidence |
|------|--------|----------|
| OpenAPI MVP contract | ✅ | `backend/api/openapi.yaml` v0.2.0-mvp (21 paths); parses |
| Migration `000002_users_auth` | ✅ | users, user_credentials, sessions, refresh_tokens, audit_events; dev DB at version 2; `TestMigrationsRoundTrip` PASS against `moneta_test` |
| `internal/httpx` | ✅ | Envelope, strict decoding, 64 KiB cap; used by `internal/server`; `httpx_test.go` (decoding cases, 413, 415, error mapping) pass |
| `internal/auth/context.go` | ✅ | Identity context contract; builds |
| sqlc | ✅ | `make sqlc` runs (sqlc/sqlc:1.30.0 image); `db/queries/audit.sql` generates `uuid.UUID`/pointer types per D25 |
| Per-agent test databases | ✅ | `moneta_test_auth`, `moneta_test_ledger`, `moneta_test_qa` created manually in the dev volume (not in the init script) |

---

## MVP backend (2026-12-25) ✅ Implemented and verified

| Item | Status | Evidence |
|------|--------|----------|
| Schema 000002–000006 | ✅ | users/auth/audit; ledger_accounts, financial_accounts, categories, account_balances; journal_entries/lines with posting, immutability, reversal-mirror and balance-cache triggers; transactions/lines with deferred consistency trigger; idempotency_keys. Dev DB at version 6. `TestMigrationsRoundTrip` PASS. ERD §0 documents it |
| Ledger integrity (DB level) | ✅ | `internal/ledger` integration tests: unbalanced/single-line rejected, posted rows immutable, reversal mirror + single reversal, cross-user FKs, archive needs zero balance, no future dates, 20 concurrent postings exact |
| Auth (D24) | ✅ | `internal/auth`: register/login/refresh rotation + reuse detection/logout/sessions/me; rate limiting; 19 tests incl. DB |
| Accounts, categories, transactions, dashboard | ✅ | `internal/{accounts,categories,transactions,dashboard}` HTTP flow tests; idempotency incl. 8 concurrent duplicates |
| Server hardening (K7) | ✅ | `internal/server/hardening.go`: JSON 405 + Allow, no-store, 64 KiB cap; tests |
| Wiring | ✅ | `internal/app.NewHandler`, used by `cmd/api` |
| Live smoke run | ✅ | `bin/api` on 127.0.0.1:8090: register → 3 accounts → income → expense → transfer+fee → transfer → dashboard figures hand-checked (transfers/opening balances excluded; fee is an expense) → reverse restores balances → logout gives 401 immediately |

### Verification run (2026-12-25)

| Command | Result |
|---------|--------|
| `make lint` | Pass |
| `make test` | 10 packages ok |
| `go test -p 1 -count=1 -v ./...` with `TEST_DATABASE_URL` (moneta_test), after QA's e2e suite | 96 PASS, 0 SKIP, 0 FAIL |
| `backend/tests/e2e_*_test.go` (QA, over `app.NewHandler`) | 11 journeys PASS incl. 200-op randomized ledger cross-check vs DB, two-user isolation, concurrent idempotency |
| `bash backend/scripts/smoke.sh` against live `bin/api` | Pass |

**Known gaps:** no purge job for expired idempotency keys and auth rows; the default transfer-fee
category is found by name ("Fees and charges"); in-memory rate limiting is per process; no
password change/reset or email verification yet.

## App-wide UI polish and full-screen transaction forms (2026-12-29, D44) ✅ Implemented and verified; Reduce Motion run pending

| Item | Status | Evidence |
|------|--------|----------|
| Design system | ✅ | `Typography`, `SecondaryButtonStyle`, `PressableStyle`, animated/tintable `AmountText`, `EmptyStateView(.featured)`, `MonthSummaryCard`, `MonthHeader`, `SubmitBar` success state |
| Full-screen forms | ✅ | `ComposeRoute` + `.transactionComposerDestination()`; `TransactionNavigationUITests` (2): Income/Expense/Transfer from Home and Expense from Cashflow push full screen, tab bar hidden, no Cancel, a downward drag does not dismiss, back arrow returns, Cashflow keeps the browsed month; category bottom sheet; One-off/Recurring in the same form |
| Screens | ✅ | Home, Cashflow, Wealth (net worth card, allocation bar), recurring edit (category field), account detail. `ActivityView.swift` unmodified |
| Dark mode | ✅ | `AppearanceUITests` with `-MonetaAppearance dark` (DEBUG, app-only; the simulator setting is untouched) |
| Reduce Motion | 🟡 | All new motion has Reduce Motion fallbacks in code; not re-run with the setting on (needs a simulator setting change) |

Verification run 2026-12-29: iOS build succeeded; `MonetaTests` 96 pass; `MonetaIntegrationTests` 10 pass; `MonetaUITests`
12 pass (all suites incl. normal-session navigation, accounts, recurring, auth, transaction navigation, dark appearance).

## Login and Register redesign (2026-12-29, D43) ✅ Implemented and verified; keyboard on-screen check pending

| Item | Status | Evidence |
|------|--------|----------|
| Auth UI | ✅ | `Features/Auth/AuthView.swift`, `AuthComponents.swift`; screenshots light and dark |
| Success / failure states | ✅ | `AuthViewModelTests` (7): validation messages, live requirement, invalid registration sends nothing, failed login never succeeds and stores no tokens, server field errors, success shown before tokens are stored then sign-in, duplicate taps → one request |
| Real flows | ✅ | `AuthUITests` (4, isolated session) against the live API: forgot-password sheet, Login ↔ Register, requirement turns Met at 8, show/hide password, invalid login message (cleared on edit), invalid registration, register → Home, relaunch → login → Home. Run in light mode and again in dark mode with Reduce Motion on |
| Keyboard | 🟡 | Scroll-to-field/button logic in place; the simulator would not show its on-screen keyboard to XCUITest, so the "button above keyboard" assertion was skipped (logged) |
| Success state on screen | 🟡 | Unit-tested; the 0.4 s state is too brief for XCUITest polling to catch |

Verification run 2026-12-29: iOS build succeeded; `MonetaTests` 96 pass; `MonetaIntegrationTests` 10 pass; `AuthUITests`
4 pass. The four normal-session UI tests failed at launch because the simulator app had been signed out by a manual
Log out at 07:54 (before these tests); they need the owner to sign in again.

## Recurring default Paid from account (2026-12-29, D42) ✅ Implemented and verified; device run pending

| Item | Status | Evidence |
|------|--------|----------|
| Migration `000011_recurring_default_account` | ✅ | Dev DB migrated 10 → 11; `TestMigrationsRoundTrip` PASS (down drops the FK and columns) |
| API 0.7.0 | ✅ | `default_account_id` on create/PATCH (null clears; checked only on change) and in `RecurringExpense`/`RecurringPayment`; `tests/e2e_recurring_default_account_test.go`: stored and returned, nothing posted on create, paying from another account moves only that account and keeps the default, change/keep/clear, investment / archived / other user's account rejected, ledger sums to zero |
| iOS Add Expense | ✅ | Paid from in One-off and Recurring (shared selection, required); UI test opens Recurring → Add, sees Paid from, picks a real account by name |
| iOS Mark as paid / edit / card | ✅ | Default preselected when active, changeable per payment (`testMarkAsPaidPreselectsTheSavedDefault`); edit sends the default only when changed; card shows "Paid from" |
| Live flow | ✅ | `testPaidFromPostsAgainstTheChosenAccount`: schedule saved with bank default and no deduction; month 1 paid with preselected bank (bank only reduced), month 2 switched to cash (cash only reduced, default stays bank); two posted 3,000 expenses from bank and cash; available to spend = sum of balances |

Verification run 2026-12-29: backend `go test -p 1 -count=1 -v ./...` with `TEST_DATABASE_URL` → 126 PASS, 0 SKIP, 0 FAIL;
`make lint` clean. iOS build succeeded; `MonetaTests` 89 pass; `MonetaIntegrationTests` 10 pass against the rebuilt
API on :8090; `MonetaUITests` 5 pass (Transfer edges aligned with Income/Expense, equal heights).

## Navigation restructure and Paid from (2026-12-29, D41) ✅ Implemented and verified; device run pending

| Item | Status | Evidence |
|------|--------|----------|
| Tabs Home → Cashflow → Activity → Wealth | ✅ | `App/MonetaApp.swift`; `NavigationUITests.testFourTabsAndHeaderActions` asserts the exact order and no Accounts tab |
| Accounts via Home → My Accounts → See all | ✅ | `AccountsScreen` pushed on Home's stack (and from Wealth). `AccountsNavigationUITests` (real taps): visible back bar, tab bar kept, Add account sheet, row → detail, Edit sheet, Archive offered, back twice to Home; Home's own rows still open the detail. Run first with the old Accounts tab still present, then again after removing it |
| Cashflow | ✅ | `Features/Cashflow/CashflowView.swift`; UI test opens + Income (Received in), + Expense (One-off/Recurring, Paid from), Recurring Expenses management |
| Home actions | ✅ | Income \| Expense equal width and height on one line; Transfer below at the row's full width (left/right edges asserted in the UI test; corrected 2026-12-29) |
| Paid from | ✅ | Preselected only with exactly one account (`defaultPaidFrom`); `CashflowAndPaidFromTests` (6 unit tests); live `testPaidFromPostsAgainstTheChosenAccount`: one-off expenses from M-Pesa, bank and cash each reduce only that account; a schedule deducts nothing; paying without an account is refused; paying from the bank reduces only the bank |
| Wealth sections | 🟡 | Investments by type, Savings / Debts & receivables "Not tracked yet", Assets & liabilities. UI-tested on a user with no investments, so the by-type grouping hasn't been seen with data yet |
| Activity | ✅ | `ActivityView.swift` not modified (file mtime 2026-12-27 01:25, before this work); Activity UI assertions unchanged and passing |

Verification run 2026-12-29: iOS build succeeded; `MonetaTests` 86 pass; `MonetaIntegrationTests` 10 pass against the
live API; `MonetaUITests` 5 pass (light mode), `NavigationUITests` 2 pass again in dark mode; backend `make lint`
clean and `make test` 12 packages ok.

## Navigation, profile and notifications (2026-12-27) ✅ iOS implemented; backend gaps open

| Item | Status | Evidence |
|------|--------|----------|
| Four tabs; Home header bell + profile | ✅ | `NavigationUITests.testFourTabsAndHeaderActions` (real taps) |
| Profile, Edit Profile (name, time zone) | ✅ | `ProfileAndInboxTests`, UI test; saves via existing `PATCH /api/v1/me` |
| Change Password | ⚪ | Screen and validation done; **no backend endpoint** (`internal/auth` has no credential update) |
| Email change | ⚪ | Not supported by the backend (no change/verification flow); shown read-only |
| Notifications panel | 🟡 | Lists Moneta notifications delivered on the device (payment reminders) with local read state; **no server-side notification store/API** |

## Add Expense One-off / Recurring (2026-12-26, D40) ✅ Implemented and verified; visual check pending

| Item | Status | Evidence |
|------|--------|----------|
| Migration `000010_recurring_reminder_days` + API v0.6.0 | ✅ | Dev/test DBs at version 10; backend 125 PASS on two consecutive runs; `TestReminderChoice`, `TestE2ERecurringReminderDays` |
| iOS Add Expense modes | ✅ | Unit tests (mode defaults, shared fields → schedule, reminder choices, validation, planner honours chosen days); live `testAddExpenseOneOffAndRecurring` (one-off posts and reduces M-Pesa; recurring posts nothing, saves `[7]`, a month is then paid) |

## Recurring expenses: removal, reminders, simpler screens (2026-12-26, D38–D39) ✅ Implemented and verified; device run pending

| Item | Status | Evidence |
|------|--------|----------|
| Migration `000009_recurring_removal_reminders` | ✅ | Dev and test DBs at version 9; down migration verified on a populated test DB; round-trip passes on two consecutive full runs (123 PASS) |
| Remove + reminder data API | ✅ | `POST /recurring-expenses/{id}/remove`, `GET /recurring-payments/upcoming`, `reminders_enabled` on create/PATCH; OpenAPI v0.5.0 (36 paths). `tests/e2e_recurring_removal_test.go` (3 tests) |
| iOS reminders | ✅ | `Core/Reminders/ReminderScheduler.swift` (planner, reconcile, cancel); 9 unit tests with a fake notification centre; live `testRecurringRemovalAndReminders` |
| iOS screens | 🟡 | Minimal "Recurring Expenses" month list with one Add button; detail with this month's status, Mark as paid, reminders, history, edit, pause, remove. Not yet reviewed visually on a device |

**Known gaps (reminders):** reminders are cancelled on this device when paid here, and reconciled on
launch/foreground everywhere else, so a bill paid on another device can still remind until this
device next opens the app (no background refresh or push yet); reminders cover the next 45 days
and are refreshed when the app is opened.

## Recurring expenses (2026-12-26, D34–D37) ✅ Implemented and verified; device run pending

| Item | Status | Evidence |
|------|--------|----------|
| Migration `000008_recurring_expenses` | ✅ | `recurring_expenses`, `recurring_payments` with unique period key, paid-consistency CHECK, immutability/link guard trigger. Dev DB at version 8; round-trip test passes with data on two consecutive runs |
| `internal/recurring` + API | ✅ | `/api/v1/recurring-expenses` (list, create, get, edit, pause, resume), `/api/v1/recurring-payments` (month overview, pay); OpenAPI v0.4.0 (34 paths). Generator goroutine in `cmd/api` (every 6 h) |
| Backend tests | ✅ | `internal/recurring` unit tests (month-end and leap-year due dates incl. 2000/2100, first period, periods across year end, derived statuses, totals, validation); `tests/e2e_recurring_test.go` (4 tests: no ledger effect until paid, idempotent + concurrent generation, overdue/pending, pay with adjusted amount, replay, `409 already_paid`, 6 concurrent taps → 1 payment, correction/reversal reflected and re-pay, DB guards, edit preserves history, pause/skip/resume, isolation, duplicate create) |
| iOS | 🟡 | Activity tab → Recurring: month overview with totals and navigation, add/edit form, detail with history, pause/resume, mark-as-paid sheet; Home "Bills this month" card. 6 unit tests + live `testRecurringExpensesLiveFlow` pass. Not yet reviewed visually on a device |

**Known gaps (recurring):** monthly only (the schema and schedule functions are where weekly,
quarterly and yearly would go); no reminders/notifications; a recurring expense can't be deleted
(pause it); records more than 12 months ahead aren't generated; paying always posts a new expense
(an existing expense can't be linked to a bill); bill payments aren't marked as such in the
transaction screens.

## Investments (2026-12-25, D30–D33) ✅ Implemented and verified; device run pending

| Item | Status | Evidence |
|------|--------|----------|
| Migration `000007_investments` | ✅ | account class + investment kinds, `valuation` type, `valuation_gain_loss` system accounts (backfilled), investment leg rules in the consistency trigger, append-only `investment_valuations`. Dev and test DBs at version 7. Down migration verified on a populated test DB (24 investment transactions removed, every ledger sums to 0, cache = journal) and by `TestMigrationsRoundTrip` on two consecutive full runs |
| `internal/investments` + API | ✅ | `/api/v1/investments` (10 operations, OpenAPI v0.3.0); contributions/withdrawals as transfers, valuations, archive, rename; idempotent writes; ownership 404/422 |
| Dashboard balance sheet | ✅ | `liquid_balance`, `available_to_spend`, `investment_value`, `total_assets`, `total_liabilities`, `net_worth`; valuation gains excluded from monthly income |
| Backend tests | ✅ | `tests/e2e_investments_test.go` (5 tests: every type, flows + net worth + available to spend, corrections/reversals/history, isolation + duplicates, DB-level leg rules and append-only history); `internal/investments` unit tests |
| iOS | 🟡 | Invest tab (overview, add, detail with activity + value history, add money, withdraw, update value, edit, archive); dashboard net-worth card; 10 new unit tests + live `testInvestmentsLiveFlow` pass. Screens not yet reviewed visually on a device |

**Known gaps (investments):** no units/prices (value-only tracking); no fees on contributions or
withdrawals (record them as separate expenses); contributions/withdrawals are corrected in the app
by reversing and re-recording (the API also supports `PUT /transactions/{id}`); reversing a
contribution after a withdrawal can leave an investment's value negative (not blocked); the
withdrawal limit is checked at creation, not on later corrections.

## MVP iPhone app (2026-12-25) 🟡 Implemented; physical-device run pending

| Item | Status | Evidence |
|------|--------|----------|
| Xcode project `frontend/Moneta/` | ✅ | Hand-written Xcode 16+ synchronized-folder project; targets Moneta, MonetaTests, MonetaIntegrationTests; iOS 17; no third-party deps |
| Screens: auth, dashboard, accounts, activity/history + detail, add income/expense/transfer, correct, reverse, categories, profile/sessions/logout | ✅ | All wired to the real API (no fake data outside `#Preview`) |
| Unit tests | ✅ | 24 pass (API client incl. single-flight refresh, decoding, money parsing) |
| Live integration tests | ✅ | 4 pass against `bin/api` on 127.0.0.1:8090 (`TEST_RUNNER_MONETA_API_URL=… xcodebuild … test`), 2026-12-25 |
| Device build | ✅ | `generic/platform=iOS`, `CODE_SIGNING_ALLOWED=NO`: BUILD SUCCEEDED |
| Runs on a physical iPhone | ⚪ | Needs the owner's signing team; see `frontend/README.md` |

**Known gaps:** `Info.plist` allows arbitrary HTTP loads so a phone can reach the Mac's LAN IP;
development-only, must be removed before TestFlight (HTTPS). Placeholder app icon. No UI tests.

## Phase 1: Backend Foundation ✅ Complete

| Item | Status | Evidence |
|------|--------|----------|
| Monorepo layout | ✅ | `backend/`, `frontend/`, `docs/`; Go module `github.com/l-tting/moneta/backend` in `backend/go.mod` (D18) |
| Configuration | ✅ | `internal/config/config.go`; tests in `config_test.go` (defaults, overrides, aggregated errors, invalid duration) |
| Structured logging | ✅ | `internal/platform/logging/logging.go` (slog, text or JSON) |
| PostgreSQL connection | ✅ | `internal/platform/database/postgres.go`; `TestConnect` checks UTC session and `application_name`; `TestConnectFailsFastOnUnreachableServer` |
| Migrations | ✅ | `db/migrations/000001_init.*`, embedded via `embed.go`; `cmd/migrate`; `TestMigrationsRoundTrip`; dev DB at version 1, not dirty |
| Local PostgreSQL (Compose) | ✅ | `deployments/compose.dev.yaml` (postgres:18-alpine, `127.0.0.1:15432`); Compose project `moneta-dev`; init script creates `moneta_test` owned by `moneta` |
| HTTP server and middleware | ✅ | `internal/server/*`: request ID, access log, panic recovery, JSON 404, timeouts; tests in `server_test.go` |
| Health endpoints | ✅ | `/healthz`, `/readyz`; unit tests plus e2e `tests/health_test.go` against real PostgreSQL |
| Graceful shutdown | ✅ | `cmd/api/main.go`; verified manually 2026-12-17 (SIGINT → "shutdown complete"). No automated test |
| OpenAPI spec | ✅ | `api/openapi.yaml` documents `/healthz`, `/readyz` and the error envelope |
| Developer tooling | ✅ | `Makefile` (`help`, `env`, `db-*`, `migrate-*`, `run`, `build`, `test`, `test-integration`, `lint`) |

### Verification run (2026-12-17)

| Command | Result |
|---------|--------|
| `make lint` (gofmt + `go vet`) | Pass |
| `make test` (unit; integration tests skip) | 4 packages ok |
| `make test-integration` | 4 packages ok |
| Verbose integration run | `TestConnect`, `TestConnectFailsFastOnUnreachableServer`, `TestMigrationsRoundTrip`, `TestReadinessAgainstRealDatabase`: all PASS (ran, not skipped) |
| `make migrate-version` | `schema version: 1 (dirty: false)` |

### Verification run after the K1 rename (2026-12-17)

| Command | Result |
|---------|--------|
| `go build ./...`, `go mod verify` | Pass; all modules verified |
| `make lint` | Pass |
| `make test` | 4 packages ok (module `github.com/l-tting/moneta/backend`) |
| `make db-reset` | Fresh `moneta-dev` volume; databases `moneta`, `moneta_test`; role `moneta` |
| `make migrate-up`, `make migrate-version` | `schema version: 1 (dirty: false)` |
| `make test-integration` | 4 packages ok |
| Verbose integration run | `TestConnect` (asserts `application_name` = `moneta-test`), `TestConnectFailsFastOnUnreachableServer`, `TestMigrationsRoundTrip`, `TestReadinessAgainstRealDatabase`: all PASS, no SKIP |
| `bin/api` + `curl /readyz` | `200 {"status":"ok","checks":{"database":"ok"}}`; `pg_stat_activity` shows `moneta-api` on `moneta`; SIGINT → "shutdown complete" |

### Present but unverified ❔

| Item | Notes |
|------|-------|
| `make sqlc` / `sqlc.yaml` | Config exists; never run because there are no queries yet. Docker image tag `sqlc/sqlc:1.30.0` not yet pulled or verified |
| `migrate force V` | Implemented in `cmd/migrate`; never exercised |
| `make migrate-new` | Target exists; not yet used |
| `make db-psql` | Not exercised (`make db-reset` and `make build` were run 2026-12-17 during the K1 rename) |

### Deferred (outside Phase 1 scope) ⚪

- Production Dockerfile.
- GitHub Actions CI (A19). Recommendation: add a minimal CI workflow (lint plus unit and
  integration tests with a PostgreSQL service) early in Phase 2, so ledger work is gated by tests.

---

## Phase 2: Financial Database and Ledger 🟡 In progress

| Item | Status |
|------|--------|
| ERD and ledger design | 🟡 Drafted 2026-12-17, awaiting review (current task). Not approved, not implemented |
| Core migrations (accounts, ledger, categories, transactions) | ⚪ |
| sqlc queries / `internal/store` | ⚪ (`db/queries/` is empty) |
| Domain modules (`internal/accounts`, `ledger`, …) | ⚪ (no directories exist) |
| `/api/v1` financial endpoints | ⚪ (no `/api/v1` routes registered) |
| Financial integrity tests | ⚪ |

## Phases 3–8 ⚪ Not started

- No Xcode project exists (`frontend/` contains only `README.md`).
- No `cmd/worker`, auth, sync, notifications, backups, monitoring or deployment configuration.

---

## Known issues and inconsistencies

| # | Issue | Proposed resolution |
|---|-------|---------------------|
| K3 | The local working directory is named `PEx-Tracker`, while the brief's tree shows `personal-finance/` and the remote is `moneta`. | Cosmetic; no action needed unless desired |
| K4 | The local toolchain is Go 1.24.4, while `go.mod` requires 1.25.11 (auto-downloaded). | Upgrade local Go (`brew upgrade go`) |
| K5 (still open: the 2026-12-25 MVP directive says "seven-phase roadmap"; ROADMAP has eight, which the owner confirmed on 2026-12-17) | A 2026-12-24 execution plan lists **7** phases (Backend Foundation; Financial Database and Ledger; Go API and Business Logic; iPhone Application; Full Finance Capabilities; Sync, Reports and Production Readiness; Intelligence and Extended Platforms) delivered in 4 waves. ROADMAP, SRD and README list **8** differently named phases. | Owner to decide; phase tables untouched until then |
| K6 | DECISIONS D18/D19 say "Uncommitted", but both are in commit `c660aef`. | Update the labels when the doc changes are committed |
| K7 (being fixed, D29) | Server gaps found in the API review: Go's mux returns a plain-text 405 outside the D8 envelope; no `Cache-Control: no-store` on API responses; no body-size limit or unknown-field rejection yet (SDD §3 "Planned"). | Fix in the API wave before the first `/api/v1` route |

### Resolved

| # | Issue | Resolution |
|---|-------|------------|
| K1 | Code identifiers used `personal-finance`/`finance` instead of Moneta | **Closed 2026-12-17.** Renamed per D18: module `github.com/l-tting/moneta/backend`, Compose `moneta-dev`, databases `moneta`/`moneta_test`, user `moneta`, `application_name` `moneta-api`/`moneta-test`/`moneta-e2e`. Verified by the run above. Intentionally not renamed: the historical `0.1.0` CHANGELOG entry. The planned iOS directory `frontend/FinanceApp/` was later renamed to `frontend/Moneta/` (D19; docs only, since no Xcode project exists yet) |
| K2 | `.env.example` linked to the removed `docs/DEVELOPMENT.md` | **Closed 2026-12-17.** Now links to `docs/DEVELOPMENT-GUIDE.md` |
