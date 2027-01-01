package accounts

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Repo is the accounts repository.
type Repo struct{ db *pgxpool.Pool }

// NewRepo returns a Repo.
func NewRepo(db *pgxpool.Pool) *Repo { return &Repo{db: db} }

func fromRow(r store.AcctGetRow) Account {
	return Account{
		ID: r.ID, Name: r.Name, Kind: r.Kind, Institution: r.Institution, Currency: r.Currency,
		Balance: r.Balance, Status: string(r.Status), ArchivedAt: r.ArchivedAt, SortOrder: r.SortOrder,
		CreatedAt: r.CreatedAt, UpdatedAt: r.UpdatedAt, Version: r.Version,
	}
}

func get(ctx context.Context, q *store.Queries, userID, id uuid.UUID) (Account, error) {
	row, err := q.AcctGet(ctx, store.AcctGetParams{UserID: userID, ID: id})
	if err != nil {
		return Account{}, ledger.MapError(err)
	}
	return fromRow(row), nil
}

// Get returns one account.
func (r *Repo) Get(ctx context.Context, userID, id uuid.UUID) (Account, error) {
	return get(ctx, store.New(r.db), userID, id)
}

// List returns accounts; status "" means all.
func (r *Repo) List(ctx context.Context, userID uuid.UUID, status string) ([]Account, error) {
	p := store.AcctListParams{UserID: userID}
	if status != "" {
		p.Status = store.NullRecordStatus{RecordStatus: store.RecordStatus(status), Valid: true}
	}
	rows, err := store.New(r.db).AcctList(ctx, p)
	if err != nil {
		return nil, err
	}
	out := make([]Account, 0, len(rows))
	for _, row := range rows {
		out = append(out, fromRow(store.AcctGetRow(row)))
	}
	return out, nil
}

// Create inserts the ledger account, the financial account and, for a
// non-zero opening balance, an opening_balance transaction against the
// user's opening balance equity account; all in one DB transaction guarded
// by the idempotency key.
func (r *Repo) Create(ctx context.Context, userID uuid.UUID, idem idempotency.Request, in NewAccount, now time.Time, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		today, err := ledger.UserToday(ctx, q, userID, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		date := today
		if in.OpeningDate != nil {
			if in.OpeningDate.After(today) {
				return idempotency.Result{}, httpx.NewError(http.StatusUnprocessableEntity, "future_date",
					"The opening date can't be in the future.")
			}
			date = *in.OpeningDate
		}
		cur := ledger.Currency
		ledgerID, err := q.LedgerInsertAccount(ctx, store.LedgerInsertAccountParams{
			UserID: userID, Name: in.Name, Type: store.AccountTypeAsset, Currency: &cur,
		})
		if err != nil {
			return idempotency.Result{}, err
		}
		id, err := q.AcctInsert(ctx, store.AcctInsertParams{
			UserID: userID, LedgerAccountID: ledgerID, Kind: in.Kind, Name: in.Name,
			Institution: in.Institution, Currency: ledger.Currency, SortOrder: in.SortOrder,
		})
		if err != nil {
			return idempotency.Result{}, err
		}
		if in.OpeningBalance > 0 {
			if _, err := ledger.Post(ctx, q, ledger.Record{
				UserID:      userID,
				Type:        ledger.TypeOpeningBalance,
				Date:        date,
				Description: "Opening balance",
				RequestID:   requestID,
				Legs: []ledger.Leg{
					{FinancialAccountID: &id, Amount: in.OpeningBalance, Field: "opening_balance"},
					{SystemRole: ledger.RoleOpeningBalanceEquity, Amount: -in.OpeningBalance},
				},
			}); err != nil {
				return idempotency.Result{}, err
			}
		}
		if err := ledger.Audit(ctx, q, userID, "financial_account.created", "financial_account", id, requestID,
			map[string]any{"after": map[string]any{"name": in.Name, "kind": in.Kind, "opening_balance": in.OpeningBalance}}); err != nil {
			return idempotency.Result{}, err
		}
		acct, err := get(ctx, q, userID, id)
		if err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusCreated, Value: acct, ResourceType: "financial_account", ResourceID: id}, nil
	})
}

// conflictOrNotFound explains why a versioned UPDATE matched no row.
func conflictOrNotFound(ctx context.Context, q *store.Queries, userID, id uuid.UUID) error {
	if _, err := q.AcctGet(ctx, store.AcctGetParams{UserID: userID, ID: id}); err != nil {
		return ledger.MapError(err)
	}
	return ledger.VersionConflict
}

// Update edits descriptive fields with an optimistic version check.
func (r *Repo) Update(ctx context.Context, userID, id uuid.UUID, c Changes, requestID string) (Account, error) {
	var out Account
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		before, err := get(ctx, q, userID, id)
		if err != nil {
			return err
		}
		_, err = q.AcctUpdate(ctx, store.AcctUpdateParams{
			Name: c.Name, SetInstitution: c.SetInstitution, Institution: c.Institution, SortOrder: c.SortOrder,
			UserID: userID, ID: id, Version: c.Version, AccountClass: ledger.ClassLiquid,
		})
		if errors.Is(err, pgx.ErrNoRows) {
			return conflictOrNotFound(ctx, q, userID, id)
		}
		if err != nil {
			return err
		}
		out, err = get(ctx, q, userID, id)
		if err != nil {
			return err
		}
		return ledger.Audit(ctx, q, userID, "financial_account.updated", "financial_account", id, requestID,
			map[string]any{"before": before, "after": out})
	})
	return out, err
}

// SetStatus archives or unarchives. Archiving a non-empty account fails in
// the database (MN007 → 409 account_not_empty).
func (r *Repo) SetStatus(ctx context.Context, userID, id uuid.UUID, version int64, status, requestID string) (Account, error) {
	var out Account
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		cur, err := get(ctx, q, userID, id)
		if err != nil {
			return err
		}
		if cur.Version != version {
			return ledger.VersionConflict
		}
		if cur.Status == status {
			out = cur
			return nil
		}
		if _, err := q.AcctSetStatus(ctx, store.AcctSetStatusParams{
			Status: store.RecordStatus(status), UserID: userID, ID: id, Version: version, AccountClass: ledger.ClassLiquid,
		}); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return conflictOrNotFound(ctx, q, userID, id)
			}
			return err
		}
		if out, err = get(ctx, q, userID, id); err != nil {
			return err
		}
		action := "financial_account.archived"
		if status == "active" {
			action = "financial_account.unarchived"
		}
		return ledger.Audit(ctx, q, userID, action, "financial_account", id, requestID, nil)
	})
	return out, err
}
