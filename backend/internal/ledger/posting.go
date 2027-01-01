package ledger

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Transaction types.
const (
	TypeIncome         = "income"
	TypeExpense        = "expense"
	TypeTransfer       = "transfer"
	TypeOpeningBalance = "opening_balance"
	// TypeValuation records a manual change in an investment's value (D32).
	TypeValuation = "valuation"
)

// System ledger account roles.
const (
	// RoleOpeningBalanceEquity is the account opening balances post against.
	RoleOpeningBalanceEquity = "opening_balance_equity"
	// RoleValuationGainLoss receives investment valuation changes (D32). It
	// is income-type but excluded from operating income.
	RoleValuationGainLoss = "valuation_gain_loss"
)

// Financial account classes (D30).
const (
	ClassLiquid     = "liquid"     // M-Pesa, bank, cash: everyday money
	ClassInvestment = "investment" // MMFs, bills, bonds, stocks, ETFs, other
)

// Leg is one line of a transaction, in the user-friendly sign convention
// (ERD §5.11): for a financial account, positive = money into the account;
// for a category, positive = income earned or expense incurred; for a system
// account, positive = debit. Exactly one target is set.
type Leg struct {
	FinancialAccountID *uuid.UUID
	CategoryID         *uuid.UUID
	SystemRole         string
	Amount             int64

	// Field names the request field the target came from, for error details.
	Field string
	// ExpectKind, when set, requires the category to be of this kind.
	ExpectKind string
	// Class, when set, requires the financial account to be of this class
	// (ClassLiquid or ClassInvestment).
	Class string
}

// Record describes a transaction to post.
type Record struct {
	UserID      uuid.UUID
	Type        string
	Date        time.Time
	Description string
	Payee       *string
	Notes       *string
	Legs        []Leg
	RequestID   string
}

type resolvedLeg struct {
	Leg
	ledgerAccountID uuid.UUID
	systemAccountID *uuid.UUID
	categoryKind    string
	journalAmount   int64
}

// resolve checks every leg's target belongs to the user, is active and fits,
// and computes its journal line (ERD §5.11 mapping). The database re-checks
// all of this; doing it here gives the client precise errors.
func resolve(ctx context.Context, q *store.Queries, userID uuid.UUID, legs []Leg) ([]resolvedLeg, error) {
	out := make([]resolvedLeg, 0, len(legs))
	for _, l := range legs {
		r := resolvedLeg{Leg: l, journalAmount: l.Amount}
		switch {
		case l.FinancialAccountID != nil:
			ref, err := q.LedgerFinancialAccountRef(ctx, store.LedgerFinancialAccountRefParams{UserID: userID, ID: *l.FinancialAccountID})
			if errors.Is(MapError(err), ErrNotFound) {
				return nil, httpx.Validation(httpx.FieldError{Field: l.Field, Message: "account not found"})
			}
			if err != nil {
				return nil, err
			}
			if ref.Status != store.RecordStatusActive {
				return nil, httpx.NewError(http.StatusUnprocessableEntity, "inactive_account", "The account is archived.")
			}
			if ref.Currency != Currency {
				return nil, httpx.NewError(http.StatusUnprocessableEntity, "unsupported_currency", "Only KES is supported.")
			}
			if l.Class != "" && ref.AccountClass != l.Class {
				msg := "must be an everyday account (M-Pesa, bank or cash)"
				if l.Class == ClassInvestment {
					msg = "must be an investment"
				}
				return nil, httpx.Validation(httpx.FieldError{Field: l.Field, Message: msg})
			}
			r.ledgerAccountID = ref.LedgerAccountID
		case l.CategoryID != nil:
			ref, err := q.LedgerCategoryRef(ctx, store.LedgerCategoryRefParams{UserID: userID, ID: *l.CategoryID})
			if errors.Is(MapError(err), ErrNotFound) {
				return nil, httpx.Validation(httpx.FieldError{Field: l.Field, Message: "category not found"})
			}
			if err != nil {
				return nil, err
			}
			if ref.Status != store.RecordStatusActive {
				return nil, httpx.NewError(http.StatusUnprocessableEntity, "inactive_category", "The category is archived.")
			}
			if l.ExpectKind != "" && string(ref.Kind) != l.ExpectKind {
				return nil, httpx.NewError(http.StatusUnprocessableEntity, "category_kind_mismatch",
					fmt.Sprintf("The category must be an %s category.", l.ExpectKind))
			}
			r.ledgerAccountID = ref.LedgerAccountID
			r.categoryKind = string(ref.Kind)
			if ref.Kind == store.AccountTypeIncome {
				r.journalAmount = -l.Amount // income is a credit
			}
		case l.SystemRole != "":
			id, err := q.LedgerSystemAccount(ctx, store.LedgerSystemAccountParams{UserID: userID, SystemRole: &l.SystemRole})
			if err != nil {
				return nil, fmt.Errorf("system account %s: %w", l.SystemRole, err)
			}
			r.ledgerAccountID = id
			r.systemAccountID = &id
		default:
			return nil, errors.New("ledger: leg without a target")
		}
		out = append(out, r)
	}
	return out, nil
}

// postEntry writes and posts a standard journal entry for the legs.
func postEntry(ctx context.Context, q *store.Queries, rec Record, txID uuid.UUID, legs []resolvedLeg) (uuid.UUID, error) {
	entryID, err := q.LedgerInsertEntry(ctx, store.LedgerInsertEntryParams{
		UserID:        rec.UserID,
		Kind:          store.JournalEntryKindStandard,
		EntryDate:     Date(rec.Date),
		Description:   truncate(rec.Description, 500),
		TransactionID: &txID,
		Actor:         "user",
		RequestID:     optional(rec.RequestID),
	})
	if err != nil {
		return uuid.Nil, err
	}
	for i, l := range legs {
		if err := q.LedgerInsertLine(ctx, store.LedgerInsertLineParams{
			UserID:          rec.UserID,
			JournalEntryID:  entryID,
			LineNo:          int16(i + 1),
			LedgerAccountID: l.ledgerAccountID,
			CategoryID:      l.CategoryID,
			Amount:          l.journalAmount,
			Currency:        Currency,
		}); err != nil {
			return uuid.Nil, err
		}
	}
	if err := q.LedgerPostEntry(ctx, store.LedgerPostEntryParams{UserID: rec.UserID, ID: entryID}); err != nil {
		return uuid.Nil, err
	}
	return entryID, nil
}

func insertLegs(ctx context.Context, q *store.Queries, userID, txID uuid.UUID, legs []resolvedLeg) error {
	for i, l := range legs {
		if err := q.TxnInsertLine(ctx, store.TxnInsertLineParams{
			UserID:             userID,
			TransactionID:      txID,
			LineNo:             int16(i + 1),
			FinancialAccountID: l.FinancialAccountID,
			CategoryID:         l.CategoryID,
			LedgerAccountID:    l.systemAccountID,
			Amount:             l.Amount,
			Currency:           Currency,
		}); err != nil {
			return err
		}
	}
	return nil
}

// Post records a new posted transaction and its journal entry, returning the
// transaction ID. Must run inside a DB transaction (q bound to a pgx.Tx).
func Post(ctx context.Context, q *store.Queries, rec Record) (uuid.UUID, error) {
	legs, err := resolve(ctx, q, rec.UserID, rec.Legs)
	if err != nil {
		return uuid.Nil, err
	}
	txID, err := uuid.NewV7()
	if err != nil {
		return uuid.Nil, err
	}
	// The entry is written first and references the not-yet-inserted
	// transaction through a deferred FK, so current_entry_id can be NOT NULL.
	entryID, err := postEntry(ctx, q, rec, txID, legs)
	if err != nil {
		return uuid.Nil, err
	}
	if err := q.TxnInsert(ctx, store.TxnInsertParams{
		ID:              txID,
		UserID:          rec.UserID,
		Type:            store.TransactionType(rec.Type),
		TransactionDate: Date(rec.Date),
		Description:     rec.Description,
		Payee:           rec.Payee,
		Notes:           rec.Notes,
		CurrentEntryID:  entryID,
	}); err != nil {
		return uuid.Nil, err
	}
	if err := insertLegs(ctx, q, rec.UserID, txID, legs); err != nil {
		return uuid.Nil, err
	}
	return txID, nil
}

// reverseEntry posts the mirror of entryID, dated like the original (D27).
func reverseEntry(ctx context.Context, q *store.Queries, userID, txID, entryID uuid.UUID, requestID string) error {
	origDate, err := q.LedgerEntryDate(ctx, store.LedgerEntryDateParams{UserID: userID, ID: entryID})
	if err != nil {
		return err
	}
	revID, err := q.LedgerInsertEntry(ctx, store.LedgerInsertEntryParams{
		UserID:          userID,
		Kind:            store.JournalEntryKindReversal,
		EntryDate:       origDate,
		Description:     "Reversal",
		TransactionID:   &txID,
		ReversesEntryID: &entryID,
		Actor:           "user",
		RequestID:       optional(requestID),
	})
	if err != nil {
		return err
	}
	if err := q.LedgerInsertMirrorLines(ctx, store.LedgerInsertMirrorLinesParams{
		ReversalEntryID: revID, OriginalEntryID: entryID, OwnerID: userID,
	}); err != nil {
		return err
	}
	return q.LedgerPostEntry(ctx, store.LedgerPostEntryParams{UserID: userID, ID: revID})
}

// Correct replaces a posted transaction's values (D27): it reverses the
// current entry, posts a new one for rec, replaces the legs and repoints
// current_entry_id. The caller has locked the transaction and checked its
// version and type.
func Correct(ctx context.Context, q *store.Queries, cur store.Transaction, rec Record) (store.Transaction, error) {
	legs, err := resolve(ctx, q, rec.UserID, rec.Legs)
	if err != nil {
		return store.Transaction{}, err
	}
	if err := reverseEntry(ctx, q, rec.UserID, cur.ID, cur.CurrentEntryID, rec.RequestID); err != nil {
		return store.Transaction{}, err
	}
	entryID, err := postEntry(ctx, q, rec, cur.ID, legs)
	if err != nil {
		return store.Transaction{}, err
	}
	if err := q.TxnDeleteLines(ctx, store.TxnDeleteLinesParams{UserID: rec.UserID, TransactionID: cur.ID}); err != nil {
		return store.Transaction{}, err
	}
	if err := insertLegs(ctx, q, rec.UserID, cur.ID, legs); err != nil {
		return store.Transaction{}, err
	}
	return q.TxnUpdateCorrected(ctx, store.TxnUpdateCorrectedParams{
		TransactionDate: Date(rec.Date),
		Description:     rec.Description,
		Payee:           rec.Payee,
		Notes:           rec.Notes,
		CurrentEntryID:  entryID,
		UserID:          rec.UserID,
		ID:              cur.ID,
	})
}

// Void reverses a posted transaction's current entry and marks it reversed.
func Void(ctx context.Context, q *store.Queries, cur store.Transaction, requestID string) (store.Transaction, error) {
	if err := reverseEntry(ctx, q, cur.UserID, cur.ID, cur.CurrentEntryID, requestID); err != nil {
		return store.Transaction{}, err
	}
	return q.TxnMarkReversed(ctx, store.TxnMarkReversedParams{UserID: cur.UserID, ID: cur.ID})
}

func optional(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

func truncate(s string, n int) string {
	r := []rune(s)
	if len(r) > n {
		return string(r[:n])
	}
	return s
}
