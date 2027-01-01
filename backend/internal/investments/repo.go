package investments

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
	"github.com/l-tting/moneta/backend/internal/transactions"
)

// Repo is the investments repository. Every write runs in one DB transaction
// guarded by an Idempotency-Key and posts through internal/ledger.
type Repo struct{ db *pgxpool.Pool }

// NewRepo returns a Repo.
func NewRepo(db *pgxpool.Pool) *Repo { return &Repo{db: db} }

var errArchived = httpx.NewError(http.StatusUnprocessableEntity, "inactive_account", "The investment is archived.")

func fromRow(r store.InvListRow) Investment {
	inv := Investment{
		ID: r.ID, Name: r.Name, Kind: r.Kind, Institution: r.Institution, Currency: r.Currency,
		CurrentValue: r.Balance, Contributions: r.Contributions, Withdrawals: r.Withdrawals,
		Status: string(r.Status), ArchivedAt: r.ArchivedAt, SortOrder: r.SortOrder,
		CreatedAt: r.CreatedAt, UpdatedAt: r.UpdatedAt, Version: r.Version,
	}
	if r.HasValuation {
		inv.LastValuation = &LastValuation{Date: ledger.FormatDate(r.LastValuationDate), Value: r.LastValuationValue}
	}
	summarize(&inv)
	return inv
}

func list(ctx context.Context, q *store.Queries, userID uuid.UUID, id *uuid.UUID) ([]Investment, error) {
	rows, err := q.InvList(ctx, store.InvListParams{UserID: userID, ID: id})
	if err != nil {
		return nil, err
	}
	out := make([]Investment, 0, len(rows))
	for _, r := range rows {
		out = append(out, fromRow(r))
	}
	return out, nil
}

func get(ctx context.Context, q *store.Queries, userID, id uuid.UUID) (Investment, error) {
	all, err := list(ctx, q, userID, &id)
	if err != nil {
		return Investment{}, err
	}
	if len(all) == 0 {
		return Investment{}, ledger.ErrNotFound
	}
	return all[0], nil
}

// List returns all of the user's investments.
func (r *Repo) List(ctx context.Context, userID uuid.UUID) ([]Investment, error) {
	return list(ctx, store.New(r.db), userID, nil)
}

// Get returns one investment.
func (r *Repo) Get(ctx context.Context, userID, id uuid.UUID) (Investment, error) {
	return get(ctx, store.New(r.db), userID, id)
}

func toValuation(v store.InvValuationsRow) Valuation {
	status := "active"
	if v.TransactionStatus.Valid && v.TransactionStatus.TransactionStatus == store.TransactionStatusReversed {
		status = "reversed"
	}
	return Valuation{
		ID: v.ID, InvestmentID: v.FinancialAccountID, ValuationDate: ledger.FormatDate(v.ValuationDate),
		Value: v.Value, PreviousValue: v.PreviousValue, Change: v.Change, TransactionID: v.TransactionID,
		Status: status, Notes: v.Notes, CreatedAt: v.CreatedAt,
	}
}

// Valuations returns an investment's valuation history, newest first.
func (r *Repo) Valuations(ctx context.Context, userID, id uuid.UUID) ([]Valuation, error) {
	q := store.New(r.db)
	if _, err := get(ctx, q, userID, id); err != nil {
		return nil, err
	}
	rows, err := q.InvValuations(ctx, store.InvValuationsParams{UserID: userID, FinancialAccountID: id})
	if err != nil {
		return nil, err
	}
	out := make([]Valuation, 0, len(rows))
	for _, v := range rows {
		out = append(out, toValuation(v))
	}
	return out, nil
}

// postValuation posts a change in value against valuation gains/losses.
func postValuation(ctx context.Context, q *store.Queries, userID, invID uuid.UUID, change int64, date time.Time, name, requestID string) (uuid.UUID, error) {
	return ledger.Post(ctx, q, ledger.Record{
		UserID: userID, Type: ledger.TypeValuation, Date: date,
		Description: "Valuation update: " + name, RequestID: requestID,
		Legs: []ledger.Leg{
			{FinancialAccountID: &invID, Amount: change, Field: "value", Class: ledger.ClassInvestment},
			{SystemRole: ledger.RoleValuationGainLoss, Amount: -change},
		},
	})
}

// recordValuation posts the change (if any) and appends the history row.
func recordValuation(ctx context.Context, q *store.Queries, userID, invID uuid.UUID, name string, date time.Time,
	value, previous int64, notes *string, requestID string) (uuid.UUID, error) {
	change := value - previous
	var txID *uuid.UUID
	if change != 0 {
		id, err := postValuation(ctx, q, userID, invID, change, date, name, requestID)
		if err != nil {
			return uuid.Nil, err
		}
		txID = &id
	}
	var rid *string
	if requestID != "" {
		rid = &requestID
	}
	return q.InvInsertValuation(ctx, store.InvInsertValuationParams{
		UserID: userID, FinancialAccountID: invID, ValuationDate: date, Value: value,
		PreviousValue: previous, Change: change, TransactionID: txID, Notes: notes, RequestID: rid,
	})
}

func contributionLegs(from, inv uuid.UUID, amount int64) []ledger.Leg {
	return []ledger.Leg{
		{FinancialAccountID: &from, Amount: -amount, Field: "from_account_id", Class: ledger.ClassLiquid},
		{FinancialAccountID: &inv, Amount: amount, Field: "investment", Class: ledger.ClassInvestment},
	}
}

func withdrawalLegs(inv, to uuid.UUID, amount int64) []ledger.Leg {
	return []ledger.Leg{
		{FinancialAccountID: &inv, Amount: -amount, Field: "investment", Class: ledger.ClassInvestment},
		{FinancialAccountID: &to, Amount: amount, Field: "to_account_id", Class: ledger.ClassLiquid},
	}
}

// Create adds an investment with its ledger account, its initial
// contribution (a transfer from funding_account_id, or an opening balance for
// money invested before tracking) and, if given, its current value.
func (r *Repo) Create(ctx context.Context, userID uuid.UUID, idem idempotency.Request, in NewInvestment, now time.Time, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		date, err := transactions.ResolveDate(ctx, q, userID, in.Date, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		cur := ledger.Currency
		ledgerID, err := q.LedgerInsertAccount(ctx, store.LedgerInsertAccountParams{
			UserID: userID, Name: in.Name, Type: store.AccountTypeAsset, Currency: &cur,
		})
		if err != nil {
			return idempotency.Result{}, err
		}
		id, err := q.InvInsert(ctx, store.InvInsertParams{
			UserID: userID, LedgerAccountID: ledgerID, Kind: in.Kind, Name: in.Name,
			Institution: in.Institution, Currency: ledger.Currency, SortOrder: in.SortOrder,
		})
		if err != nil {
			return idempotency.Result{}, err
		}
		if in.Contribution > 0 {
			rec := ledger.Record{UserID: userID, Date: date, RequestID: requestID}
			if in.FundingAccountID != nil {
				rec.Type, rec.Description = ledger.TypeTransfer, "Contribution to "+in.Name
				rec.Legs = contributionLegs(*in.FundingAccountID, id, in.Contribution)
				rec.Legs[0].Field = "funding_account_id"
			} else {
				rec.Type, rec.Description = ledger.TypeOpeningBalance, "Initial contribution: "+in.Name
				rec.Legs = []ledger.Leg{
					{FinancialAccountID: &id, Amount: in.Contribution, Field: "initial_contribution"},
					{SystemRole: ledger.RoleOpeningBalanceEquity, Amount: -in.Contribution},
				}
			}
			if _, err := ledger.Post(ctx, q, rec); err != nil {
				return idempotency.Result{}, err
			}
		}
		if in.CurrentValue != nil {
			if _, err := recordValuation(ctx, q, userID, id, in.Name, date, *in.CurrentValue, in.Contribution, nil, requestID); err != nil {
				return idempotency.Result{}, err
			}
		}
		if err := ledger.Audit(ctx, q, userID, "investment.created", "financial_account", id, requestID,
			map[string]any{"after": map[string]any{"name": in.Name, "kind": in.Kind,
				"initial_contribution": in.Contribution, "current_value": in.CurrentValue,
				"funding_account_id": in.FundingAccountID}}); err != nil {
			return idempotency.Result{}, err
		}
		inv, err := get(ctx, q, userID, id)
		if err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusCreated, Value: inv, ResourceType: "investment", ResourceID: id}, nil
	})
}

// lock locks the investment's balance and checks it is active.
func lock(ctx context.Context, q *store.Queries, userID, id uuid.UUID) (store.InvLockBalanceRow, error) {
	row, err := q.InvLockBalance(ctx, store.InvLockBalanceParams{UserID: userID, ID: id})
	if err != nil {
		return row, ledger.MapError(err)
	}
	if row.Status != store.RecordStatusActive {
		return row, errArchived
	}
	return row, nil
}

// Move records a contribution or a withdrawal as a transfer.
func (r *Repo) Move(ctx context.Context, userID, invID uuid.UUID, idem idempotency.Request, m Move, contribution bool, now time.Time, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		inv, err := lock(ctx, q, userID, invID)
		if err != nil {
			return idempotency.Result{}, err
		}
		date, err := transactions.ResolveDate(ctx, q, userID, m.Date, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		rec := ledger.Record{UserID: userID, Type: ledger.TypeTransfer, Date: date, Notes: m.Notes, RequestID: requestID}
		action := "investment.contribution"
		if contribution {
			rec.Description = "Contribution to " + inv.Name
			rec.Legs = contributionLegs(m.AccountID, invID, m.Amount)
		} else {
			if m.Amount > inv.Balance {
				return idempotency.Result{}, httpx.NewError(http.StatusUnprocessableEntity, "insufficient_value",
					fmt.Sprintf("You can't withdraw more than the investment's current value (KES %s).", ledger.FormatMinor(inv.Balance)))
			}
			action = "investment.withdrawal"
			rec.Description = "Withdrawal from " + inv.Name
			rec.Legs = withdrawalLegs(invID, m.AccountID, m.Amount)
		}
		if m.Description != "" {
			rec.Description = m.Description
		}
		txID, err := ledger.Post(ctx, q, rec)
		if err != nil {
			return idempotency.Result{}, err
		}
		out, err := transactions.Fetch(ctx, q, userID, txID)
		if err != nil {
			return idempotency.Result{}, err
		}
		if err := ledger.Audit(ctx, q, userID, action, "transaction", txID, requestID,
			map[string]any{"investment_id": invID, "after": out}); err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusCreated, Value: out, ResourceType: "transaction", ResourceID: txID}, nil
	})
}

// Value records a valuation. The change is computed against the locked
// ledger balance, so it accounts for every recorded transaction. A valuation
// can't be dated before the investment's latest recorded activity, so the
// history reads in order.
func (r *Repo) Value(ctx context.Context, userID, invID uuid.UUID, idem idempotency.Request, v NewValuation, now time.Time, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		inv, err := lock(ctx, q, userID, invID)
		if err != nil {
			return idempotency.Result{}, err
		}
		date, err := transactions.ResolveDate(ctx, q, userID, v.Date, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		latest, err := q.InvLatestActivityDate(ctx, store.InvLatestActivityDateParams{UserID: userID, ID: &invID})
		if err != nil {
			return idempotency.Result{}, err
		}
		if date.Before(latest) {
			return idempotency.Result{}, httpx.NewError(http.StatusUnprocessableEntity, "valuation_date_too_early",
				fmt.Sprintf("A valuation can't be dated before the investment's latest recorded activity (%s).", ledger.FormatDate(latest)))
		}
		id, err := recordValuation(ctx, q, userID, invID, inv.Name, date, v.Value, inv.Balance, v.Notes, requestID)
		if err != nil {
			return idempotency.Result{}, err
		}
		rows, err := q.InvValuations(ctx, store.InvValuationsParams{UserID: userID, FinancialAccountID: invID, ID: &id})
		if err != nil {
			return idempotency.Result{}, err
		}
		if len(rows) != 1 {
			return idempotency.Result{}, errors.New("investments: valuation not found after insert")
		}
		out := toValuation(rows[0])
		if err := ledger.Audit(ctx, q, userID, "investment.valued", "investment_valuation", id, requestID,
			map[string]any{"investment_id": invID, "after": out}); err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusCreated, Value: out, ResourceType: "investment_valuation", ResourceID: id}, nil
	})
}

// conflictOrNotFound explains why a versioned UPDATE matched no row.
func conflictOrNotFound(ctx context.Context, q *store.Queries, userID, id uuid.UUID) error {
	if _, err := get(ctx, q, userID, id); err != nil {
		return err
	}
	return ledger.VersionConflict
}

// Update edits descriptive fields with an optimistic version check.
func (r *Repo) Update(ctx context.Context, userID, id uuid.UUID, c Changes, requestID string) (Investment, error) {
	var out Investment
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		before, err := get(ctx, q, userID, id)
		if err != nil {
			return err
		}
		_, err = q.AcctUpdate(ctx, store.AcctUpdateParams{
			Name: c.Name, SetInstitution: c.SetInstitution, Institution: c.Institution, SortOrder: c.SortOrder,
			UserID: userID, ID: id, Version: c.Version, AccountClass: ledger.ClassInvestment,
		})
		if errors.Is(err, pgx.ErrNoRows) {
			return conflictOrNotFound(ctx, q, userID, id)
		}
		if err != nil {
			return err
		}
		if out, err = get(ctx, q, userID, id); err != nil {
			return err
		}
		return ledger.Audit(ctx, q, userID, "investment.updated", "financial_account", id, requestID,
			map[string]any{"before": before, "after": out})
	})
	return out, err
}

// SetStatus archives or unarchives. Archiving needs a zero value (MN007).
func (r *Repo) SetStatus(ctx context.Context, userID, id uuid.UUID, version int64, status, requestID string) (Investment, error) {
	var out Investment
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
			Status: store.RecordStatus(status), UserID: userID, ID: id, Version: version, AccountClass: ledger.ClassInvestment,
		}); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return conflictOrNotFound(ctx, q, userID, id)
			}
			return err
		}
		if out, err = get(ctx, q, userID, id); err != nil {
			return err
		}
		action := "investment.archived"
		if status == "active" {
			action = "investment.unarchived"
		}
		return ledger.Audit(ctx, q, userID, action, "financial_account", id, requestID, nil)
	})
	return out, err
}
