# System Architecture

How Moneta's components fit together and interact. The rationale for each choice is in
[DECISIONS.md](DECISIONS.md), detailed module design is in [SDD.md](SDD.md), and the schema is in
[ERD.md](ERD.md).

Each component is tagged with its state: **[Implemented]**, **[Partial]** or **[Planned]**.
[IMPLEMENTATION-STATUS.md](IMPLEMENTATION-STATUS.md) is the authoritative progress record.

## 1. System context

```
┌──────────────────────┐   ┌──────────────┐   ┌──────────────┐
│ iPhone app [Planned] │   │ Mac [Planned]│   │ Web [Planned]│
│ SwiftUI · GRDB/SQLite│   └──────┬───────┘   └──────┬───────┘
│ offline-first        │          │                  │
└──────────┬───────────┘          │                  │
           │ HTTPS · REST /api/v1 · OpenAPI contract  │
           ▼                                          ▼
     ┌─────────────────────────────────────────────────────┐
     │ Cloudflare → Nginx (TLS, reverse proxy)  [Planned]  │
     └──────────────────────────┬──────────────────────────┘
                                ▼
     ┌──────────────────────┐        ┌──────────────────────┐
     │ api  (Go)            │        │ worker (Go) [Planned]│
     │ [Partial: health,    │        │ jobs, rates, recurring│
     │  middleware only]    │        │ notifications         │
     └──────────┬───────────┘        └──────────┬───────────┘
                │          pgx pool             │
                ▼                               ▼
     ┌─────────────────────────────────────────────────────┐
     │ PostgreSQL 18 [Implemented: local dev]              │
     │ ledger · domain data · job queue · receipts (BYTEA) │
     │ private network only                                │
     └─────────────────────────────────────────────────────┘
          External [Planned]: exchange-rate provider, APNs, email,
          Apple/Google identity, off-server backup storage
```

All clients share one backend and one set of financial rules (A4). The backend has no
client-specific logic.

## 2. Components

| Component | Responsibility | State |
|-----------|----------------|-------|
| `cmd/api` | HTTP server: config → DB pool → handler → graceful shutdown | **Implemented** (only health routes are served) |
| `cmd/migrate` | Applies the embedded SQL migrations (`up`, `down N`, `version`, `force V`) | **Implemented** |
| `cmd/worker` | Polls the PostgreSQL job queue: exchange rates, recurring occurrences, notifications, reports | **Planned** (Phase 6/7) |
| PostgreSQL | Source of truth for all financial data, the job queue and receipts | **Implemented** for local dev (Compose); production **Planned** |
| Nginx + Cloudflare | TLS termination, reverse proxy, edge protection | **Planned** (Phase 7) |
| iPhone app | UI, local SQLite store, offline recording, sync client | **Planned** (Phase 3+) |

## 3. Backend internal structure

```
HTTP request
   │
   ▼
internal/server         requestID → accessLog → recoverer → mux        [Implemented]
   │                    error envelope, /healthz, /readyz
   ▼
internal/<domain>       handler (decode/validate) → service (rules,    [Planned, Phase 2+]
                        DB transactions) → repository
   │
   ▼
internal/store          sqlc-generated, type-safe SQL (pgx/v5)          [Planned, Phase 2]
   │
   ▼
internal/platform/      database: pgx pool (UTC sessions), migrator     [Implemented]
                        logging: slog
```

**Dependency rules**

- `cmd/*` wires dependencies and contains no logic.
- `server` depends on domain services, never on SQL.
- Domain services own business rules and transaction boundaries. They never import `net/http`.
- Only repositories touch `internal/store`.
- *Proposed, to be confirmed in the Phase 2 design review:* `internal/ledger` is the only module
  that writes journal entries and ledger lines. Other modules (transactions, transfers, savings and
  so on) post through its service API, so balancing rules are enforced in one place.
- Modules communicate through Go interfaces and function calls inside one process. There is no
  internal network hop.

## 4. Key interactions

### 4.1 Request lifecycle [Implemented]

1. `requestID` takes the inbound `X-Request-ID` if it is well-formed; otherwise it generates one.
   The ID is echoed in the response header.
2. `accessLog` records method, path, status and duration, with no query strings or bodies (D11).
3. `recoverer` turns a panic into a 500 response in the standard error envelope.
4. The mux routes the request. Unknown paths return a 404 envelope.

### 4.2 Readiness [Implemented]

`/readyz` pings PostgreSQL with a 2 s timeout and returns 200 or 503. The cause is logged, never
returned. `/healthz` never touches the database (D9). This was verified on 2026-12-17: stopping
PostgreSQL gave 503, and readiness recovered automatically once it restarted.

### 4.3 Financial write path [Planned, Phase 2; design in ERD review]

```
POST /api/v1/transactions
  handler: validate (integer minor units, currency, account ownership, idempotency key)
  service: BEGIN
             insert transaction record
             ledger.Post(journal entry + lines)   ── debits = credits, base currency
             update cached account balances        ── same DB transaction (A6, FI-13)
           COMMIT  (any failure → full rollback)
```

*Proposed, pending review:* the database enforces the balance invariant when an entry moves from
`draft` to `posted`, and the posting trigger updates the balance cache. Deferred constraint
triggers check transaction ↔ journal consistency at `COMMIT`. See
[ERD.md §7](ERD.md#7-integrity-enforcement).

### 4.4 Offline sync [Planned, Phase 7; groundwork in Phase 4]

The client records locally in GRDB and queues each change with an idempotency key. On
reconnection it pushes the queue, then pulls changes since its cursor. The server validates every
change and re-derives ledger effects itself. Financial conflicts are returned to the user for
resolution, never auto-overwritten (A12).

### 4.5 Background jobs [Planned]

Jobs are rows in a PostgreSQL queue table (A5). The proposed claim mechanism is
`FOR UPDATE SKIP LOCKED`; it gets confirmed when the worker is designed. Uses include
the daily exchange-rate refresh, recurring-occurrence generation (pending only, A10), reminders,
notifications and report generation.

## 5. Environments

| Environment | Database | State |
|-------------|----------|-------|
| Development | Compose `moneta-dev`: databases `moneta` and `moneta_test` on `127.0.0.1:15432` | **Implemented** |
| Staging | Separate database and secrets on a Droplet | **Planned** (Phase 7) |
| Production | Separate database and secrets on a Droplet; WAL archiving; off-server backups | **Planned** (Phase 7) |
