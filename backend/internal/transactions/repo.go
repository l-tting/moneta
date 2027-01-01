package transactions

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

// Repo is the transactions repository.
type Repo struct{ db *pgxpool.Pool }

// NewRepo returns a Repo.
func NewRepo(db *pgxpool.Pool) *Repo { return &Repo{db: db} }

var errFutureDate = httpx.NewError(http.StatusUnprocessableEntity, "future_date",
	"The transaction date can't be in the future. Scheduled items aren't recorded until they happen.")

// ResolveDate applies the default (today) and the no-future rule (FI-7, C19).
// Exported for the investments module, which posts transactions too.
func ResolveDate(ctx context.Context, q *store.Queries, userID uuid.UUID, d *time.Time, now time.Time) (time.Time, error) {
	return resolveDate(ctx, q, userID, d, now)
}

func resolveDate(ctx context.Context, q *store.Queries, userID uuid.UUID, d *time.Time, now time.Time) (time.Time, error) {
	today, err := ledger.UserToday(ctx, q, userID, now)
	if err != nil {
		return time.Time{}, err
	}
	if d == nil {
		return today, nil
	}
	if d.After(today) {
		return time.Time{}, errFutureDate
	}
	return *d, nil
}

// defaultFee fills in the user's "Fees and charges" category for a fee.
func defaultFee(ctx context.Context, q *store.Queries, userID uuid.UUID, s *Shape) error {
	if s.FeeAmount <= 0 || s.FeeCategoryID != nil {
		return nil
	}
	id, err := q.CatDefaultFeeCategory(ctx, userID)
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Validation(httpx.FieldError{Field: "fee_category_id", Message: "is required: no default fees category exists"})
	}
	if err != nil {
		return err
	}
	s.FeeCategoryID = &id
	return nil
}

// Fetch returns a transaction in its API form, using q (which may be bound
// to the caller's DB transaction).
func Fetch(ctx context.Context, q *store.Queries, userID, id uuid.UUID) (Transaction, error) {
	t, err := q.TxnGet(ctx, store.TxnGetParams{UserID: userID, ID: id})
	if err != nil {
		return Transaction{}, ledger.MapError(err)
	}
	return load(ctx, q, t)
}

// accountClass returns the class of one of the user's financial accounts.
func accountClass(ctx context.Context, q *store.Queries, userID uuid.UUID, id *uuid.UUID) (string, error) {
	if id == nil {
		return "", nil
	}
	ref, err := q.LedgerFinancialAccountRef(ctx, store.LedgerFinancialAccountRefParams{UserID: userID, ID: *id})
	if err != nil {
		return "", ledger.MapError(err)
	}
	return ref.AccountClass, nil
}

func load(ctx context.Context, q *store.Queries, t store.Transaction) (Transaction, error) {
	lines, err := q.TxnLines(ctx, store.TxnLinesParams{UserID: t.UserID, TransactionIds: []uuid.UUID{t.ID}})
	if err != nil {
		return Transaction{}, err
	}
	return toAPI(t, lines), nil
}

// Create posts a new transaction idempotently.
func (r *Repo) Create(ctx context.Context, userID uuid.UUID, idem idempotency.Request, spec Spec, now time.Time, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		date, err := resolveDate(ctx, q, userID, spec.Date, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		if err := defaultFee(ctx, q, userID, &spec.Shape); err != nil {
			return idempotency.Result{}, err
		}
		id, err := ledger.Post(ctx, q, ledger.Record{
			UserID: userID, Type: spec.Type, Date: date, Description: spec.Description,
			Payee: spec.Payee, Notes: spec.Notes, Legs: Legs(spec.Type, spec.Shape), RequestID: requestID,
		})
		if err != nil {
			return idempotency.Result{}, err
		}
		t, err := q.TxnGet(ctx, store.TxnGetParams{UserID: userID, ID: id})
		if err != nil {
			return idempotency.Result{}, err
		}
		out, err := load(ctx, q, t)
		if err != nil {
			return idempotency.Result{}, err
		}
		if err := ledger.Audit(ctx, q, userID, "transaction.posted", "transaction", id, requestID, map[string]any{"after": out}); err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusCreated, Value: out, ResourceType: "transaction", ResourceID: id}, nil
	})
}

// lockForChange locks the transaction and checks ownership and version.
func lockForChange(ctx context.Context, q *store.Queries, userID, id uuid.UUID, version int64) (store.Transaction, error) {
	cur, err := q.TxnGetForUpdate(ctx, store.TxnGetForUpdateParams{UserID: userID, ID: id})
	if err != nil {
		return store.Transaction{}, ledger.MapError(err)
	}
	if cur.Version != version {
		return store.Transaction{}, ledger.VersionConflict
	}
	return cur, nil
}

// Correct applies a correction (D27). validateFn validates the request
// against the locked transaction's type.
func (r *Repo) Correct(ctx context.Context, userID, id uuid.UUID, idem idempotency.Request, version int64,
	validateFn func(typ string) (Spec, error), now time.Time, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		cur, err := lockForChange(ctx, q, userID, id, version)
		if err != nil {
			return idempotency.Result{}, err
		}
		if cur.Status == store.TransactionStatusReversed {
			return idempotency.Result{}, httpx.NewError(http.StatusConflict, "transaction_reversed",
				"A reversed transaction can't be corrected. Record a new one instead.")
		}
		spec, err := validateFn(string(cur.Type))
		if err != nil {
			return idempotency.Result{}, err
		}
		before, err := load(ctx, q, cur)
		if err != nil {
			return idempotency.Result{}, err
		}
		date, err := resolveDate(ctx, q, userID, spec.Date, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		curLines, err := q.TxnLines(ctx, store.TxnLinesParams{UserID: userID, TransactionIds: []uuid.UUID{id}})
		if err != nil {
			return idempotency.Result{}, err
		}
		curShape := shapeOf(string(cur.Type), curLines)
		if cur.Type == store.TransactionTypeOpeningBalance {
			spec.Shape.AccountID = curShape.AccountID
		}
		if cur.Type == store.TransactionTypeTransfer {
			// A contribution stays a contribution: each side keeps its class.
			if spec.Shape.FromClass, err = accountClass(ctx, q, userID, curShape.FromAccountID); err != nil {
				return idempotency.Result{}, err
			}
			if spec.Shape.ToClass, err = accountClass(ctx, q, userID, curShape.ToAccountID); err != nil {
				return idempotency.Result{}, err
			}
		}
		if err := defaultFee(ctx, q, userID, &spec.Shape); err != nil {
			return idempotency.Result{}, err
		}

		var updated store.Transaction
		if sameMoney(curShape, spec.Shape) && date.Equal(cur.TransactionDate) {
			// Text-only edit: no ledger effect.
			updated, err = q.TxnUpdateText(ctx, store.TxnUpdateTextParams{
				Description: spec.Description, Payee: spec.Payee, Notes: spec.Notes, UserID: userID, ID: id,
			})
		} else {
			updated, err = ledger.Correct(ctx, q, cur, ledger.Record{
				UserID: userID, Type: string(cur.Type), Date: date, Description: spec.Description,
				Payee: spec.Payee, Notes: spec.Notes, Legs: Legs(string(cur.Type), spec.Shape), RequestID: requestID,
			})
		}
		if err != nil {
			return idempotency.Result{}, err
		}
		out, err := load(ctx, q, updated)
		if err != nil {
			return idempotency.Result{}, err
		}
		if err := ledger.Audit(ctx, q, userID, "transaction.corrected", "transaction", id, requestID,
			map[string]any{"before": before, "after": out}); err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusOK, Value: out, ResourceType: "transaction", ResourceID: id}, nil
	})
}

// Reverse voids a posted transaction.
func (r *Repo) Reverse(ctx context.Context, userID, id uuid.UUID, idem idempotency.Request, version int64, reason *string, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		cur, err := q.TxnGetForUpdate(ctx, store.TxnGetForUpdateParams{UserID: userID, ID: id})
		if err != nil {
			return idempotency.Result{}, ledger.MapError(err)
		}
		if cur.Status == store.TransactionStatusReversed {
			return idempotency.Result{}, httpx.NewError(http.StatusConflict, "already_reversed", "This transaction is already reversed.")
		}
		if cur.Version != version {
			return idempotency.Result{}, ledger.VersionConflict
		}
		updated, err := ledger.Void(ctx, q, cur, requestID)
		if err != nil {
			return idempotency.Result{}, err
		}
		out, err := load(ctx, q, updated)
		if err != nil {
			return idempotency.Result{}, err
		}
		changes := map[string]any{"reason": reason}
		if err := ledger.Audit(ctx, q, userID, "transaction.reversed", "transaction", id, requestID, changes); err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusOK, Value: out, ResourceType: "transaction", ResourceID: id}, nil
	})
}

// Filter selects transactions for List.
type Filter struct {
	Type       string
	Status     string
	AccountID  *uuid.UUID
	CategoryID *uuid.UUID
	From, To   *time.Time
	Pattern    *string // ILIKE pattern, already escaped
	CursorDate *time.Time
	CursorID   *uuid.UUID
	Limit      int32
}

// List returns one page, newest first.
func (r *Repo) List(ctx context.Context, userID uuid.UUID, f Filter) ([]Transaction, error) {
	q := store.New(r.db)
	p := store.TxnListParams{
		UserID: userID, FromDate: f.From, ToDate: f.To, AccountID: f.AccountID, CategoryID: f.CategoryID,
		Pattern: f.Pattern, CursorDate: f.CursorDate, CursorID: f.CursorID, RowLimit: f.Limit,
	}
	if f.Type != "" {
		p.Type = store.NullTransactionType{TransactionType: store.TransactionType(f.Type), Valid: true}
	}
	if f.Status != "" {
		p.Status = store.NullTransactionStatus{TransactionStatus: store.TransactionStatus(f.Status), Valid: true}
	}
	rows, err := q.TxnList(ctx, p)
	if err != nil {
		return nil, err
	}
	ids := make([]uuid.UUID, len(rows))
	for i, t := range rows {
		ids[i] = t.ID
	}
	lines, err := q.TxnLines(ctx, store.TxnLinesParams{UserID: userID, TransactionIds: ids})
	if err != nil {
		return nil, err
	}
	byTx := map[uuid.UUID][]store.TransactionLine{}
	for _, l := range lines {
		byTx[l.TransactionID] = append(byTx[l.TransactionID], l)
	}
	out := make([]Transaction, 0, len(rows))
	for _, t := range rows {
		out = append(out, toAPI(t, byTx[t.ID]))
	}
	return out, nil
}

// Get returns a transaction with its journal history.
func (r *Repo) Get(ctx context.Context, userID, id uuid.UUID) (Detail, error) {
	var out Detail
	// One REPEATABLE READ snapshot so the transaction and its entries agree.
	tx, err := r.db.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly})
	if err != nil {
		return out, err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	q := store.New(tx)
	t, err := q.TxnGet(ctx, store.TxnGetParams{UserID: userID, ID: id})
	if err != nil {
		return out, ledger.MapError(err)
	}
	if out.Transaction, err = load(ctx, q, t); err != nil {
		return out, err
	}
	entries, err := q.TxnEntries(ctx, store.TxnEntriesParams{UserID: userID, TransactionID: &id})
	if err != nil {
		return out, err
	}
	ids := make([]uuid.UUID, len(entries))
	for i, e := range entries {
		ids[i] = e.ID
	}
	lines, err := q.TxnEntryLines(ctx, store.TxnEntryLinesParams{UserID: userID, EntryIds: ids})
	if err != nil {
		return out, err
	}
	byEntry := map[uuid.UUID][]JournalLine{}
	for _, l := range lines {
		byEntry[l.JournalEntryID] = append(byEntry[l.JournalEntryID], JournalLine{
			LineNo: l.LineNo, LedgerAccountID: l.LedgerAccountID, LedgerAccountName: l.LedgerAccountName,
			AccountID: l.FinancialAccountID, CategoryID: l.CategoryID, Amount: l.Amount, Currency: l.Currency,
		})
	}
	out.JournalEntries = make([]JournalEntry, 0, len(entries))
	for _, e := range entries {
		je := JournalEntry{ID: e.ID, Kind: string(e.Kind), EntryDate: ledger.FormatDate(e.EntryDate),
			ReversesEntryID: e.ReversesEntryID, Lines: byEntry[e.ID]}
		if e.EntryNo != nil {
			je.EntryNo = *e.EntryNo
		}
		if e.PostedAt != nil {
			je.PostedAt = *e.PostedAt
		}
		if je.Lines == nil {
			je.Lines = []JournalLine{}
		}
		out.JournalEntries = append(out.JournalEntries, je)
	}
	return out, nil
}
