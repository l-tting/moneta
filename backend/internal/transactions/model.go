// Package transactions records income, expenses and transfers, lists and
// searches history, and corrects or reverses posted transactions. Every
// write posts balanced journal entries through internal/ledger in one DB
// transaction guarded by an Idempotency-Key (D26); corrections reverse and
// re-post, never modify, the ledger (D27).
package transactions

import (
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Line is one leg (openapi: TransactionLine).
type Line struct {
	LineNo     int16      `json:"line_no"`
	AccountID  *uuid.UUID `json:"account_id"`
	CategoryID *uuid.UUID `json:"category_id"`
	Amount     int64      `json:"amount"`
	Currency   string     `json:"currency"`
}

// Transaction is the API representation (openapi: Transaction).
type Transaction struct {
	ID              uuid.UUID  `json:"id"`
	Type            string     `json:"type"`
	Status          string     `json:"status"`
	TransactionDate string     `json:"transaction_date"`
	Amount          int64      `json:"amount"`
	Currency        string     `json:"currency"`
	AccountID       *uuid.UUID `json:"account_id"`
	CategoryID      *uuid.UUID `json:"category_id"`
	FromAccountID   *uuid.UUID `json:"from_account_id"`
	ToAccountID     *uuid.UUID `json:"to_account_id"`
	FeeAmount       *int64     `json:"fee_amount"`
	FeeCategoryID   *uuid.UUID `json:"fee_category_id"`
	Description     string     `json:"description"`
	Payee           *string    `json:"payee"`
	Notes           *string    `json:"notes"`
	Lines           []Line     `json:"lines"`
	PostedAt        *time.Time `json:"posted_at"`
	ReversedAt      *time.Time `json:"reversed_at"`
	CreatedAt       time.Time  `json:"created_at"`
	UpdatedAt       time.Time  `json:"updated_at"`
	Version         int64      `json:"version"`
}

// JournalLine is a posted ledger line (openapi: JournalLine).
type JournalLine struct {
	LineNo            int16      `json:"line_no"`
	LedgerAccountID   uuid.UUID  `json:"ledger_account_id"`
	LedgerAccountName string     `json:"ledger_account_name"`
	AccountID         *uuid.UUID `json:"account_id"`
	CategoryID        *uuid.UUID `json:"category_id"`
	Amount            int64      `json:"amount"`
	Currency          string     `json:"currency"`
}

// JournalEntry is a posted entry (openapi: JournalEntry).
type JournalEntry struct {
	ID              uuid.UUID     `json:"id"`
	EntryNo         int64         `json:"entry_no"`
	Kind            string        `json:"kind"`
	EntryDate       string        `json:"entry_date"`
	PostedAt        time.Time     `json:"posted_at"`
	ReversesEntryID *uuid.UUID    `json:"reverses_entry_id"`
	Lines           []JournalLine `json:"lines"`
}

// Detail is a transaction with its journal history (openapi: TransactionDetail).
type Detail struct {
	Transaction
	JournalEntries []JournalEntry `json:"journal_entries"`
}

// Shape is the type-specific view of a transaction's legs.
type Shape struct {
	Amount        int64
	AccountID     *uuid.UUID
	CategoryID    *uuid.UUID
	FromAccountID *uuid.UUID
	ToAccountID   *uuid.UUID
	FeeAmount     int64
	FeeCategoryID *uuid.UUID
	// FromClass and ToClass are the required account classes of a transfer's
	// sides ("" = liquid). Contributions and withdrawals are transfers with an
	// investment on one side; a correction keeps each side's class (D31).
	FromClass, ToClass string
}

// shapeOf derives the convenience fields from the stored legs, which the
// service always writes in the layout of ERD §0 ("Leg layout").
func shapeOf(typ string, lines []store.TransactionLine) Shape {
	var s Shape
	for _, l := range lines {
		switch {
		case l.FinancialAccountID != nil:
			switch typ {
			case ledger.TypeTransfer:
				if l.Amount > 0 && s.ToAccountID == nil {
					s.ToAccountID, s.Amount = l.FinancialAccountID, l.Amount
				} else if l.Amount < 0 && s.FromAccountID == nil {
					s.FromAccountID = l.FinancialAccountID
				}
			default:
				if s.AccountID == nil {
					s.AccountID = l.FinancialAccountID
					// Opening balances: the amount. Valuations: the signed
					// change in value.
					if typ == ledger.TypeOpeningBalance || typ == ledger.TypeValuation {
						s.Amount = l.Amount
					}
				}
			}
		case l.CategoryID != nil:
			if typ == ledger.TypeTransfer {
				s.FeeAmount, s.FeeCategoryID = l.Amount, l.CategoryID
			} else if s.CategoryID == nil {
				s.CategoryID, s.Amount = l.CategoryID, l.Amount
			}
		}
	}
	return s
}

func toAPI(t store.Transaction, lines []store.TransactionLine) Transaction {
	s := shapeOf(string(t.Type), lines)
	out := Transaction{
		ID: t.ID, Type: string(t.Type), Status: string(t.Status), TransactionDate: ledger.FormatDate(t.TransactionDate),
		Amount: s.Amount, Currency: ledger.Currency, AccountID: s.AccountID, CategoryID: s.CategoryID,
		FromAccountID: s.FromAccountID, ToAccountID: s.ToAccountID, FeeCategoryID: s.FeeCategoryID,
		Description: t.Description, Payee: t.Payee, Notes: t.Notes, Lines: make([]Line, 0, len(lines)),
		ReversedAt: t.ReversedAt, CreatedAt: t.CreatedAt, UpdatedAt: t.UpdatedAt, Version: t.Version,
	}
	posted := t.PostedAt
	out.PostedAt = &posted
	if t.Type == store.TransactionTypeTransfer {
		fee := s.FeeAmount
		out.FeeAmount = &fee
	}
	for _, l := range lines {
		out.Lines = append(out.Lines, Line{LineNo: l.LineNo, AccountID: l.FinancialAccountID, CategoryID: l.CategoryID, Amount: l.Amount, Currency: l.Currency})
	}
	return out
}

// ---------------------------------------------------------------- requests

// CreateRequest is the body of POST /transactions.
type CreateRequest struct {
	Type            string     `json:"type"`
	Amount          *int64     `json:"amount"`
	Currency        *string    `json:"currency"`
	TransactionDate *string    `json:"transaction_date"`
	AccountID       *uuid.UUID `json:"account_id"`
	CategoryID      *uuid.UUID `json:"category_id"`
	FromAccountID   *uuid.UUID `json:"from_account_id"`
	ToAccountID     *uuid.UUID `json:"to_account_id"`
	FeeAmount       *int64     `json:"fee_amount"`
	FeeCategoryID   *uuid.UUID `json:"fee_category_id"`
	Description     *string    `json:"description"`
	Payee           *string    `json:"payee"`
	Notes           *string    `json:"notes"`
}

// CorrectRequest is the body of PUT /transactions/{id}.
type CorrectRequest struct {
	Amount          *int64     `json:"amount"`
	TransactionDate *string    `json:"transaction_date"`
	AccountID       *uuid.UUID `json:"account_id"`
	CategoryID      *uuid.UUID `json:"category_id"`
	FromAccountID   *uuid.UUID `json:"from_account_id"`
	ToAccountID     *uuid.UUID `json:"to_account_id"`
	FeeAmount       *int64     `json:"fee_amount"`
	FeeCategoryID   *uuid.UUID `json:"fee_category_id"`
	Description     *string    `json:"description"`
	Payee           *string    `json:"payee"`
	Notes           *string    `json:"notes"`
	Version         *int64     `json:"version"`
}

// ReverseRequest is the body of POST /transactions/{id}/reverse.
type ReverseRequest struct {
	Version *int64  `json:"version"`
	Reason  *string `json:"reason"`
}

// Spec is a validated, type-checked transaction.
type Spec struct {
	Type        string
	Date        *time.Time // nil = the user's today
	Description string
	Payee       *string
	Notes       *string
	Shape       Shape
}

type fields struct {
	Amount          *int64
	TransactionDate *string
	AccountID       *uuid.UUID
	CategoryID      *uuid.UUID
	FromAccountID   *uuid.UUID
	ToAccountID     *uuid.UUID
	FeeAmount       *int64
	FeeCategoryID   *uuid.UUID
	Description     *string
	Payee           *string
	Notes           *string
}

// ValidateCreate checks a creation request and returns its Spec.
func ValidateCreate(req CreateRequest) (Spec, error) {
	switch req.Type {
	case ledger.TypeIncome, ledger.TypeExpense, ledger.TypeTransfer:
	default:
		return Spec{}, httpx.Validation(httpx.FieldError{Field: "type", Message: "must be income, expense or transfer"})
	}
	if req.Currency != nil && *req.Currency != ledger.Currency {
		return Spec{}, httpx.NewError(http.StatusUnprocessableEntity, "unsupported_currency", "Only KES is supported.")
	}
	return validate(req.Type, fields{
		req.Amount, req.TransactionDate, req.AccountID, req.CategoryID, req.FromAccountID, req.ToAccountID,
		req.FeeAmount, req.FeeCategoryID, req.Description, req.Payee, req.Notes,
	}, false)
}

// ErrValuationNotCorrectable is returned for PUT on a valuation: its amount is
// derived from the investment's balance at the time, so it is reversed or
// superseded by a new valuation instead (D32).
var ErrValuationNotCorrectable = httpx.NewError(http.StatusConflict, "not_correctable",
	"A valuation can't be edited. Reverse it or record a new valuation.")

// ValidateCorrect checks a correction for a transaction of type typ.
func ValidateCorrect(typ string, req CorrectRequest) (Spec, error) {
	if typ == ledger.TypeValuation {
		return Spec{}, ErrValuationNotCorrectable
	}
	if req.Version == nil {
		return Spec{}, httpx.Validation(httpx.FieldError{Field: "version", Message: "is required"})
	}
	if req.TransactionDate == nil {
		return Spec{}, httpx.Validation(httpx.FieldError{Field: "transaction_date", Message: "is required"})
	}
	return validate(typ, fields{
		req.Amount, req.TransactionDate, req.AccountID, req.CategoryID, req.FromAccountID, req.ToAccountID,
		req.FeeAmount, req.FeeCategoryID, req.Description, req.Payee, req.Notes,
	}, true)
}

func validate(typ string, f fields, correction bool) (Spec, error) {
	var errs []httpx.FieldError
	add := func(field, msg string) { errs = append(errs, httpx.FieldError{Field: field, Message: msg}) }
	need := func(field string, v *uuid.UUID) {
		if v == nil {
			add(field, "is required for "+typ)
		}
	}
	forbid := func(field string, set bool) {
		if set {
			add(field, "is not allowed for "+typ)
		}
	}

	spec := Spec{Type: typ}
	if f.Amount == nil {
		add("amount", "is required")
	} else if *f.Amount < 1 || *f.Amount > ledger.MaxAmount {
		add("amount", "must be between 1 and 10^15 minor units")
	} else {
		spec.Shape.Amount = *f.Amount
	}
	if f.TransactionDate != nil {
		d, err := ledger.ParseDate(*f.TransactionDate)
		if err != nil {
			add("transaction_date", "must be a date (YYYY-MM-DD)")
		} else {
			spec.Date = &d
		}
	}
	if f.Description != nil {
		if utf8.RuneCountInString(*f.Description) > 500 {
			add("description", "must be at most 500 characters")
		}
		spec.Description = strings.TrimSpace(*f.Description)
	}
	spec.Payee = optionalText(f.Payee, "payee", 200, add)
	spec.Notes = optionalText(f.Notes, "notes", 5000, add)

	switch typ {
	case ledger.TypeIncome, ledger.TypeExpense:
		need("account_id", f.AccountID)
		need("category_id", f.CategoryID)
		forbid("from_account_id", f.FromAccountID != nil)
		forbid("to_account_id", f.ToAccountID != nil)
		forbid("fee_amount", f.FeeAmount != nil)
		forbid("fee_category_id", f.FeeCategoryID != nil)
		spec.Shape.AccountID, spec.Shape.CategoryID = f.AccountID, f.CategoryID
	case ledger.TypeTransfer:
		need("from_account_id", f.FromAccountID)
		need("to_account_id", f.ToAccountID)
		forbid("account_id", f.AccountID != nil)
		forbid("category_id", f.CategoryID != nil)
		spec.Shape.FromAccountID, spec.Shape.ToAccountID = f.FromAccountID, f.ToAccountID
		if f.FeeAmount != nil {
			if *f.FeeAmount < 0 || *f.FeeAmount > ledger.MaxAmount {
				add("fee_amount", "must be between 0 and 10^15 minor units")
			}
			spec.Shape.FeeAmount = *f.FeeAmount
		}
		if spec.Shape.FeeAmount > 0 {
			spec.Shape.FeeCategoryID = f.FeeCategoryID
		}
	case ledger.TypeOpeningBalance:
		if !correction {
			add("type", "opening balances are created with the account")
		}
		forbid("account_id", f.AccountID != nil)
		forbid("category_id", f.CategoryID != nil)
		forbid("from_account_id", f.FromAccountID != nil)
		forbid("to_account_id", f.ToAccountID != nil)
		forbid("fee_amount", f.FeeAmount != nil)
		forbid("fee_category_id", f.FeeCategoryID != nil)
	}
	if len(errs) > 0 {
		return Spec{}, httpx.Validation(errs...)
	}
	if typ == ledger.TypeTransfer && *f.FromAccountID == *f.ToAccountID {
		return Spec{}, httpx.NewError(http.StatusUnprocessableEntity, "same_account", "A transfer needs two different accounts.")
	}
	return spec, nil
}

func optionalText(v *string, field string, max int, add func(string, string)) *string {
	if v == nil {
		return nil
	}
	if utf8.RuneCountInString(*v) > max {
		add(field, "is too long")
	}
	t := strings.TrimSpace(*v)
	if t == "" {
		return nil
	}
	return &t
}

// Legs returns the ledger legs for a complete shape (ERD §0 "Leg layout").
// For opening balances the shape's AccountID must be set by the caller.
// Income and expenses use everyday accounts only; a transfer's sides use the
// shape's classes (default: everyday accounts).
func Legs(typ string, s Shape) []ledger.Leg {
	a := s.Amount
	switch typ {
	case ledger.TypeIncome:
		return []ledger.Leg{
			{FinancialAccountID: s.AccountID, Amount: a, Field: "account_id", Class: ledger.ClassLiquid},
			{CategoryID: s.CategoryID, Amount: a, Field: "category_id", ExpectKind: "income"},
		}
	case ledger.TypeExpense:
		return []ledger.Leg{
			{FinancialAccountID: s.AccountID, Amount: -a, Field: "account_id", Class: ledger.ClassLiquid},
			{CategoryID: s.CategoryID, Amount: a, Field: "category_id", ExpectKind: "expense"},
		}
	case ledger.TypeTransfer:
		from, to := classOrLiquid(s.FromClass), classOrLiquid(s.ToClass)
		legs := []ledger.Leg{
			{FinancialAccountID: s.FromAccountID, Amount: -a, Field: "from_account_id", Class: from},
			{FinancialAccountID: s.ToAccountID, Amount: a, Field: "to_account_id", Class: to},
		}
		if s.FeeAmount > 0 {
			legs = append(legs,
				ledger.Leg{FinancialAccountID: s.FromAccountID, Amount: -s.FeeAmount, Field: "from_account_id", Class: from},
				ledger.Leg{CategoryID: s.FeeCategoryID, Amount: s.FeeAmount, Field: "fee_category_id", ExpectKind: "expense"},
			)
		}
		return legs
	case ledger.TypeOpeningBalance:
		return []ledger.Leg{
			{FinancialAccountID: s.AccountID, Amount: a, Field: "amount"},
			{SystemRole: ledger.RoleOpeningBalanceEquity, Amount: -a},
		}
	}
	return nil
}

func classOrLiquid(c string) string {
	if c == "" {
		return ledger.ClassLiquid
	}
	return c
}

func sameID(a, b *uuid.UUID) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

// sameMoney reports whether two shapes have identical ledger effect.
func sameMoney(a, b Shape) bool {
	if a.FeeAmount == 0 {
		a.FeeCategoryID = nil
	}
	if b.FeeAmount == 0 {
		b.FeeCategoryID = nil
	}
	return a.Amount == b.Amount && a.FeeAmount == b.FeeAmount &&
		sameID(a.AccountID, b.AccountID) && sameID(a.CategoryID, b.CategoryID) &&
		sameID(a.FromAccountID, b.FromAccountID) && sameID(a.ToAccountID, b.ToAccountID) &&
		sameID(a.FeeCategoryID, b.FeeCategoryID)
}
