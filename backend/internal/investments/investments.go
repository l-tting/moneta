// Package investments tracks manually valued investments: money market
// funds, treasury bills and bonds, stocks, ETFs and others (D30–D33).
//
// An investment is a financial account of class "investment" with its own
// asset ledger account, so its ledger balance is its current value and every
// figure here is derived from the ledger:
//
//   - a contribution is a transfer from an everyday account (never an expense);
//   - a withdrawal is a transfer back to an everyday account (never income);
//   - a valuation update posts the change in value against the user's system
//     "valuation_gain_loss" account, and is also kept in investment_valuations;
//   - gain/loss = current value - (contributions - withdrawals), which equals
//     the sum of posted valuation changes.
//
// Corrections and reversals use the transactions module's rules (D27).
package investments

import (
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/ledger"
)

// Kinds are the supported investment types.
var Kinds = map[string]bool{
	"mmf": true, "treasury_bill": true, "treasury_bond": true, "stock": true, "etf": true, "other_investment": true,
}

// LastValuation is the most recent recorded (not reversed) valuation.
type LastValuation struct {
	Date  string `json:"date"`
	Value int64  `json:"value"`
}

// Investment is the API representation (openapi: Investment).
type Investment struct {
	ID               uuid.UUID      `json:"id"`
	Name             string         `json:"name"`
	Kind             string         `json:"kind"`
	Institution      *string        `json:"institution"`
	Currency         string         `json:"currency"`
	CurrentValue     int64          `json:"current_value"`
	Contributions    int64          `json:"contributions"`
	Withdrawals      int64          `json:"withdrawals"`
	NetContributions int64          `json:"net_contributions"`
	GainLoss         int64          `json:"gain_loss"`
	LastValuation    *LastValuation `json:"last_valuation"`
	Status           string         `json:"status"`
	ArchivedAt       *time.Time     `json:"archived_at"`
	SortOrder        int32          `json:"sort_order"`
	CreatedAt        time.Time      `json:"created_at"`
	UpdatedAt        time.Time      `json:"updated_at"`
	Version          int64          `json:"version"`
}

// Overview is the body of GET /investments (openapi: InvestmentOverview).
// Totals cover all of the user's investments, including archived ones.
type Overview struct {
	Currency              string       `json:"currency"`
	TotalValue            int64        `json:"total_value"`
	TotalContributions    int64        `json:"total_contributions"`
	TotalWithdrawals      int64        `json:"total_withdrawals"`
	TotalNetContributions int64        `json:"total_net_contributions"`
	TotalGainLoss         int64        `json:"total_gain_loss"`
	Investments           []Investment `json:"investments"`
}

// Valuation is a recorded valuation (openapi: InvestmentValuation).
type Valuation struct {
	ID            uuid.UUID  `json:"id"`
	InvestmentID  uuid.UUID  `json:"investment_id"`
	ValuationDate string     `json:"valuation_date"`
	Value         int64      `json:"value"`
	PreviousValue int64      `json:"previous_value"`
	Change        int64      `json:"change"`
	TransactionID *uuid.UUID `json:"transaction_id"`
	// Status is "active", or "reversed" when its transaction was reversed.
	Status    string    `json:"status"`
	Notes     *string   `json:"notes"`
	CreatedAt time.Time `json:"created_at"`
}

// ---------------------------------------------------------------- requests

// CreateRequest is the body of POST /investments.
type CreateRequest struct {
	Name                string     `json:"name"`
	Kind                string     `json:"kind"`
	Institution         *string    `json:"institution,omitempty"`
	Currency            *string    `json:"currency,omitempty"`
	InitialContribution *int64     `json:"initial_contribution,omitempty"`
	CurrentValue        *int64     `json:"current_value,omitempty"`
	InvestmentDate      *string    `json:"investment_date,omitempty"`
	FundingAccountID    *uuid.UUID `json:"funding_account_id,omitempty"`
	SortOrder           *int32     `json:"sort_order,omitempty"`
}

// UpdateRequest is the body of PATCH /investments/{id}.
type UpdateRequest struct {
	Name        *string              `json:"name"`
	Institution ledger.Patch[string] `json:"institution"`
	SortOrder   *int32               `json:"sort_order"`
	Version     *int64               `json:"version"`
}

// VersionRequest is the body of archive/unarchive.
type VersionRequest struct {
	Version *int64 `json:"version"`
}

// MoveRequest is the body of POST /investments/{id}/contributions and
// /withdrawals. AccountID is the everyday account the money comes from
// (contribution) or goes to (withdrawal).
type MoveRequest struct {
	Amount          *int64     `json:"amount"`
	FromAccountID   *uuid.UUID `json:"from_account_id,omitempty"`
	ToAccountID     *uuid.UUID `json:"to_account_id,omitempty"`
	TransactionDate *string    `json:"transaction_date,omitempty"`
	Description     *string    `json:"description,omitempty"`
	Notes           *string    `json:"notes,omitempty"`
}

// ValuationRequest is the body of POST /investments/{id}/valuations.
type ValuationRequest struct {
	Value         *int64  `json:"value"`
	ValuationDate *string `json:"valuation_date,omitempty"`
	Notes         *string `json:"notes,omitempty"`
}

// ---------------------------------------------------------------- validated input

// NewInvestment is a validated creation request.
type NewInvestment struct {
	Name             string
	Kind             string
	Institution      *string
	Contribution     int64
	CurrentValue     *int64 // nil = same as the contribution, no valuation recorded
	Date             *time.Time
	FundingAccountID *uuid.UUID // nil = money already invested before tracking (opening balance)
	SortOrder        int32
}

// Changes is a validated update.
type Changes struct {
	Name           *string
	SetInstitution bool
	Institution    *string
	SortOrder      *int32
	Version        int64
}

// Move is a validated contribution or withdrawal.
type Move struct {
	Amount      int64
	AccountID   uuid.UUID // the everyday account on the other side
	Date        *time.Time
	Description string
	Notes       *string
}

// NewValuation is a validated valuation.
type NewValuation struct {
	Value int64
	Date  *time.Time
	Notes *string
}

type errs []httpx.FieldError

func (e *errs) add(field, msg string) { *e = append(*e, httpx.FieldError{Field: field, Message: msg}) }

func (e errs) err() error {
	if len(e) == 0 {
		return nil
	}
	return httpx.Validation(e...)
}

func amountField(e *errs, field string, v *int64, min int64) int64 {
	if v == nil {
		return 0
	}
	if *v < min || *v > ledger.MaxAmount {
		if min == 0 {
			e.add(field, "must be between 0 and 10^15 minor units")
		} else {
			e.add(field, "must be between 1 and 10^15 minor units")
		}
	}
	return *v
}

func dateField(e *errs, field string, v *string) *time.Time {
	if v == nil {
		return nil
	}
	d, err := ledger.ParseDate(*v)
	if err != nil {
		e.add(field, "must be a date (YYYY-MM-DD)")
		return nil
	}
	return &d
}

func textField(e *errs, field string, v *string, max int) *string {
	if v == nil {
		return nil
	}
	t := strings.TrimSpace(*v)
	if utf8.RuneCountInString(t) > max {
		e.add(field, "is too long")
	}
	if t == "" {
		return nil
	}
	return &t
}

func nameField(e *errs, v string) string {
	n := strings.TrimSpace(v)
	if l := utf8.RuneCountInString(n); l < 1 || l > 100 {
		e.add("name", "must be 1–100 characters")
	}
	return n
}

// ValidateCreate checks a creation request.
func ValidateCreate(req CreateRequest) (NewInvestment, error) {
	var e errs
	out := NewInvestment{Name: nameField(&e, req.Name), Kind: req.Kind}
	if !Kinds[req.Kind] {
		e.add("kind", "must be mmf, treasury_bill, treasury_bond, stock, etf or other_investment")
	}
	out.Institution = textField(&e, "institution", req.Institution, 100)
	out.Contribution = amountField(&e, "initial_contribution", req.InitialContribution, 0)
	if req.CurrentValue != nil {
		v := amountField(&e, "current_value", req.CurrentValue, 0)
		out.CurrentValue = &v
	}
	out.Date = dateField(&e, "investment_date", req.InvestmentDate)
	out.FundingAccountID = req.FundingAccountID
	if req.SortOrder != nil {
		out.SortOrder = *req.SortOrder
	}
	if len(e) == 0 {
		if out.FundingAccountID != nil && out.Contribution == 0 {
			e.add("funding_account_id", "needs an initial_contribution greater than zero")
		}
		if out.Contribution == 0 && out.CurrentValue != nil && *out.CurrentValue > 0 {
			e.add("current_value", "needs an initial_contribution: record what you put in, then its current value")
		}
	}
	if err := e.err(); err != nil {
		return NewInvestment{}, err
	}
	if req.Currency != nil && *req.Currency != ledger.Currency {
		return NewInvestment{}, httpx.NewError(http.StatusUnprocessableEntity, "unsupported_currency", "Only KES is supported.")
	}
	return out, nil
}

// ValidateUpdate checks an update request.
func ValidateUpdate(req UpdateRequest) (Changes, error) {
	var e errs
	c := Changes{SetInstitution: req.Institution.Set, SortOrder: req.SortOrder}
	if req.Version == nil {
		e.add("version", "is required")
	} else {
		c.Version = *req.Version
	}
	if req.Name != nil {
		n := nameField(&e, *req.Name)
		c.Name = &n
	}
	c.Institution = textField(&e, "institution", req.Institution.Value, 100)
	return c, e.err()
}

// ValidateMove checks a contribution (contribution=true) or withdrawal.
func ValidateMove(req MoveRequest, contribution bool) (Move, error) {
	var e errs
	var m Move
	if req.Amount == nil {
		e.add("amount", "is required")
	} else {
		m.Amount = amountField(&e, "amount", req.Amount, 1)
	}
	account, other := req.FromAccountID, req.ToAccountID
	field, otherField := "from_account_id", "to_account_id"
	if !contribution {
		account, other = req.ToAccountID, req.FromAccountID
		field, otherField = "to_account_id", "from_account_id"
	}
	if account == nil {
		e.add(field, "is required")
	} else {
		m.AccountID = *account
	}
	if other != nil {
		e.add(otherField, "is not allowed here")
	}
	m.Date = dateField(&e, "transaction_date", req.TransactionDate)
	if d := textField(&e, "description", req.Description, 500); d != nil {
		m.Description = *d
	}
	m.Notes = textField(&e, "notes", req.Notes, 5000)
	return m, e.err()
}

// ValidateValuation checks a valuation request.
func ValidateValuation(req ValuationRequest) (NewValuation, error) {
	var e errs
	var v NewValuation
	if req.Value == nil {
		e.add("value", "is required")
	} else {
		v.Value = amountField(&e, "value", req.Value, 0)
	}
	v.Date = dateField(&e, "valuation_date", req.ValuationDate)
	v.Notes = textField(&e, "notes", req.Notes, 5000)
	return v, e.err()
}

// summarize computes the derived figures of one investment.
func summarize(inv *Investment) {
	inv.NetContributions = inv.Contributions - inv.Withdrawals
	inv.GainLoss = inv.CurrentValue - inv.NetContributions
}

// overview totals a list of investments.
func overview(all []Investment, status string) Overview {
	o := Overview{Currency: ledger.Currency, Investments: make([]Investment, 0, len(all))}
	for _, inv := range all {
		o.TotalValue += inv.CurrentValue
		o.TotalContributions += inv.Contributions
		o.TotalWithdrawals += inv.Withdrawals
		o.TotalGainLoss += inv.GainLoss
		if status == "all" || inv.Status == status {
			o.Investments = append(o.Investments, inv)
		}
	}
	o.TotalNetContributions = o.TotalContributions - o.TotalWithdrawals
	return o
}
